#!/usr/bin/env python3
"""Offline check of `Workspaces replay`: a model of the AeroSpace 0.21.3 tree commands the replay uses
(join-with, move, focus, layout, resize, move-node-to-workspace, normalization, layout pass) is fed the
plan the Swift planner prints for random trees; the rebuilt tree must equal the original.
Usage: replay_sim.py /path/to/Workspaces [iterations] [seed]
"""
import json, os, random, subprocess, sys, tempfile

SCREEN = {"h": 3000.0, "v": 2000.0}
H, V = "h", "v"
opp = lambda o: V if o == H else H
DIRS = {"left": (H, -1), "right": (H, 1), "up": (V, -1), "down": (V, 1)}


class Node:
    def __init__(self):
        self.parent = None
        self.w = {H: 1.0, V: 1.0}

    def path_up(self):
        n = self
        while n is not None:
            yield n
            n = n.parent if isinstance(n.parent, Cont) else None


class Win(Node):
    def __init__(self, wid):
        super().__init__()
        self.id = wid


class Cont(Node):
    def __init__(self, orientation, layout="tiles"):
        super().__init__()
        self.orientation, self.layout = orientation, layout
        self.children, self.mru = [], []


class Fail(Exception):
    pass


def unbind(n):
    p = n.parent
    if p is None:
        return None
    i = p.children.index(n)
    p.children.remove(n)
    p.mru.remove(n)
    n.parent = None
    return p, n.w[p.orientation], i


def mark(n):
    p = n.parent
    if isinstance(p, Cont):
        p.mru.remove(n)
        p.mru.insert(0, n)
        mark(p)


def bind(n, parent, weight, index):
    unbind(n)
    if weight is None:  # WEIGHT_AUTO
        cs = parent.children
        weight = (sum(c.w[parent.orientation] for c in cs) / len(cs)) if cs else 1.0
    n.w[parent.orientation] = weight
    parent.children.insert(len(parent.children) if index is None else index, n)
    n.parent = parent
    parent.mru.append(n)
    mark(n)  # markAsMostRecentChild


class Ws:
    def __init__(self, name):
        self.name = name
        self.root = Cont(V)  # default root orientation differs on purpose
        self.root.parent = None


class Sim:
    def __init__(self):
        self.ws = {}
        self.focused = None
        self.wins = {}
        self.errors = []

    def get(self, name):
        if name not in self.ws:
            self.ws[name] = Ws(name)
        return self.ws[name]

    def ws_of(self, n):
        while n.parent is not None:
            n = n.parent
        for w in self.ws.values():
            if w.root is n:
                return w

    # ---- commands
    def run(self, argv):
        cmd, a = argv[0], argv[1:]
        wid = None
        if "--window-id" in a:
            i = a.index("--window-id")
            wid = int(a[i + 1])
            a = a[:i] + a[i + 2:]
        getattr(self, "c_" + cmd.replace("-", "_"))(wid, a)

    def c_workspace(self, wid, a):
        self.focused = self.get(a[0])

    def c_move_node_to_workspace(self, wid, a):
        w = self.wins[wid]
        tgt = self.get(a[0])
        if self.ws_of(w) is tgt:
            return
        bind(w, tgt.root, None, None)

    def c_layout(self, wid, a):
        if "--workspace" in a:
            i = a.index("--workspace")
            ws = self.get(a[i + 1])
            a = a[:i] + a[i + 2:]
            root = "--root" in a
            a = [x for x in a if x != "--root"]
            node = ws.root
        else:
            node = self.wins[wid].parent
        d = a[0]
        if d in ("accordion", "tiles"):
            node.layout, orient = d, None
        else:
            o, l = d.split("_")
            node.layout, orient = l, o
        if orient and orient != node.orientation:
            o = orient
            n = node
            while n is not None:  # normalization: flip the whole chain of containers
                n.orientation = o
                o = opp(o)
                n = n.parent if isinstance(n.parent, Cont) else None

    def closest_parent(self, win, dirn):
        orient, off = DIRS[dirn]
        n = win
        while True:
            p = n.parent
            if not isinstance(p, Cont):
                return None
            if p.orientation == orient and 0 <= p.children.index(n) + off < len(p.children):
                return p, p.children.index(n)
            n = p

    def c_join_with(self, wid, a):
        w = self.wins[wid]
        cp = self.closest_parent(w, a[0])
        if cp is None:
            raise Fail("join-with: No windows in the specified direction")
        parent, own = cp
        orient, off = DIRS[a[0]]
        target = parent.children[own + off]
        _, tw, ti = unbind(target)
        newp = Cont(opp(parent.orientation))
        bind(newp, parent, tw, ti)
        unbind(w)
        bind(target, newp, None, 0)
        bind(w, newp, None, 0 if off > 0 else None)

    def c_move(self, wid, a):
        w = self.wins[wid]
        orient, off = DIRS[a[0]]
        p = w.parent
        i = p.children.index(w)
        j = i + off
        if p.orientation == orient and 0 <= j < len(p.children):
            sib = p.children[j]
            if isinstance(sib, Cont):
                t = sib
                while isinstance(t, Cont) and t.orientation != orient:
                    t = t.mru[0]
                if isinstance(t, Cont):
                    bind(w, t, None, 0)
                else:
                    bind(w, t.parent, None, t.parent.children.index(t) + 1)
            else:
                _, ww, _ = unbind(w)
                bind(w, p, ww, j)
        else:
            raise Fail("move: would move out (unsupported in sim)")

    def c_focus(self, wid, a):
        mark(self.wins[wid])
        self.focused = self.ws_of(self.wins[wid])

    def c_fullscreen(self, wid, a):
        pass

    def c_resize(self, wid, a):
        w = self.wins[wid]
        dim, val = a[0], a[1]
        orient = H if dim == "width" else V
        cands = [n for n in w.path_up() if isinstance(n.parent, Cont) and n.parent.layout == "tiles"]
        node = next((n for n in cands if n.parent.orientation == orient), None)
        if node is None:
            raise Fail("resize: no node")
        parent = node.parent
        if val[0] in "+-":
            diff = float(val)
        else:
            diff = float(val) - node.w[orient]
        cd = diff / (len(parent.children) - 1)
        for c in parent.children:
            if c is not node:
                c.w[parent.orientation] -= cd
        node.w[orient] += diff

    # ---- end of a server command: normalization and layout
    def refresh(self):
        for ws in self.ws.values():
            self.normalize(ws)
            self.layout(ws.root, SCREEN[H], SCREEN[V])

    def normalize(self, ws):
        def flatten(c):
            for ch in list(c.children):
                if isinstance(ch, Cont):
                    flatten(ch)
            if c.parent is not None:
                if len(c.children) == 1:
                    child = c.children[0]
                    par, wgt, idx = unbind(c)
                    unbind(child)
                    bind(child, par, wgt, idx)
                elif not c.children:
                    unbind(c)

        flatten(ws.root)

        def opposite_norm(c):
            if isinstance(c.parent, Cont) and c.orientation == c.parent.orientation:
                c.orientation = opp(c.orientation)
            for ch in c.children:
                if isinstance(ch, Cont):
                    opposite_norm(ch)

        opposite_norm(ws.root)

    def layout(self, c, width, height):
        o = c.orientation
        size = width if o == H else height
        cross = height if o == H else width
        tot = sum(ch.w[o] for ch in c.children) or 1
        for ch in c.children:
            px = size * ch.w[o] / tot if c.layout == "tiles" else size
            ch.w[o] = px
            if isinstance(ch, Cont):
                self.layout(ch, px if o == H else cross, cross if o == H else px)


# ---- dumps
def node_json(n, with_w=True):
    d = {}
    if isinstance(n, Win):
        d = {"type": "window", "windowId": n.id, "appName": "A", "appBundleId": "a", "title": "t", "isFloating": False, "isFullscreen": False}
    else:
        d = {"type": "container", "layout": n.layout, "orientation": n.orientation,
             "mostRecentChildIndex": n.children.index(n.mru[0]) if n.children else None,
             "mruChildIndices": [n.children.index(c) for c in n.mru],
             "children": [node_json(c) for c in n.children]}
    if n.parent is not None and with_w:
        o = n.parent.orientation
        s = sum(c.w[o] for c in n.parent.children)
        d["weight"] = int(round(n.w[o]))
        d["weightPermille"] = int(round(n.w[o] / s * 1000))
    return d


def dump_json(ws):
    return {"workspace": ws.name, "isFocused": True, "isVisible": True, "monitor": {"monitorId": 2, "name": "DELL"},
            "tiling": node_json(ws.root), "floating": [], "macosFullscreen": [], "macosHiddenApps": []}


def sig(n):
    if isinstance(n, Win):
        return str(n.id)
    return f"{n.orientation}_{n.layout}[" + ",".join(sig(c) for c in n.children) + "]"


def mru_sig(n):
    if isinstance(n, Win):
        return None
    return ([n.children.index(c) for c in n.mru], [mru_sig(c) for c in n.children])


def random_tree(rng, sim, leaves, orient, next_id):
    """A normalized tree with `leaves` windows: every container has 2+ children, orientations alternate."""
    c = Cont(orient, rng.choice(["tiles", "tiles", "accordion"]))
    if leaves == 1:
        parts = [1]
    else:
        k = rng.randint(2, min(4, leaves))
        cuts = sorted(rng.sample(range(1, leaves), k - 1))
        parts = [b - a for a, b in zip([0] + cuts, cuts + [leaves])]
    for p in parts:
        if p == 1:
            w = Win(next(next_id))
            sim.wins[w.id] = w
            k = w
        else:
            k = random_tree(rng, sim, p, opp(orient), next_id)
        k.w[orient] = rng.choice([1.0, 1.0, 2.0, 3.0, 0.5]) * 500
        c.children.append(k)
        k.parent = c
    c.mru = rng.sample(c.children, len(c.children))
    return c


def shares(n):
    """(signature, permille shares) of every tiles container, depth first."""
    out = []
    if isinstance(n, Cont):
        if n.layout == "tiles" and len(n.children) >= 2:
            o = n.orientation
            t = sum(c.w[o] for c in n.children)
            out.append((sig(n), [c.w[o] / t * 1000 for c in n.children]))
        for c in n.children:
            out += shares(c)
    return out


def parse_plan(text):
    sections, cur = {}, None
    for line in text.splitlines():
        if line.startswith("# "):
            cur = line[2:]
            sections[cur] = []
        elif line.strip():
            sections[cur].append(line.split())
    return sections


def one(binary, rng, it, verbose=False):
    sim = Sim()
    ws = sim.get("old")
    import itertools
    orient = rng.choice([H, V])
    ws.root = random_tree(rng, sim, rng.randint(1, 16), orient, itertools.count(1))
    ws.root.parent = None
    sim.refresh()
    sim.focused = ws
    want_sig, want_mru, want_shares = sig(ws.root), mru_sig(ws.root), shares(ws.root)
    # make the dump a normalized live tree
    d = dump_json(ws)
    with tempfile.TemporaryDirectory() as td:
        f = os.path.join(td, "old.json")
        json.dump(d, open(f, "w"))
        plan = parse_plan(subprocess.run([binary, "replay", "--plan", f, "new"], capture_output=True, text=True, check=True).stdout)
        sim.run(["workspace", "new"])
        for phase in ("moves", "structure"):
            for argv in plan[phase]:
                try:
                    sim.run(argv)
                except Fail as e:
                    sim.errors.append(f"{' '.join(argv)}: {e}")
            sim.refresh()
        new = sim.ws["new"]
        cur = os.path.join(td, "cur.json")
        depth, level = 0, 0
        while level <= depth:
            json.dump(dump_json(sim.ws["new"]), open(cur, "w"))
            out = subprocess.run([binary, "replay", "--plan-sizes", f, cur, str(level)], capture_output=True, text=True, check=True).stdout.splitlines()
            depth = int(out[0])
            for line in out[1:]:
                try:
                    sim.run(line.split())
                except Fail as e:
                    sim.errors.append(f"{line}: {e}")
            sim.refresh()
            level += 1
        new = sim.ws["new"]
    ok = True
    msgs = []
    if want_sig != sig(new.root):
        ok = False
        msgs.append(f"structure: want {want_sig} got {sig(new.root)}")
    elif want_mru != mru_sig(new.root):
        ok = False
        msgs.append(f"mru: want {want_mru} got {mru_sig(new.root)}")
    else:
        got = shares(new.root)
        for (s1, ps), (s2, pg) in zip(want_shares, got):
            for pa, pb in zip(ps, pg):
                if abs(pa - pb) > 6:
                    ok = False
                    msgs.append(f"size {s1}: {ps} vs {pg}")
                    break
    if sim.errors:
        ok = False
        msgs.append("errors: " + "; ".join(sim.errors[:3]))
    return ok, msgs, want_sig


if __name__ == "__main__":
    binary = sys.argv[1]
    n = int(sys.argv[2]) if len(sys.argv) > 2 else 300
    seed = int(sys.argv[3]) if len(sys.argv) > 3 else 1
    bad = 0
    nested = 0
    for i in range(n):
        rng = random.Random(seed * 100000 + i)
        ok, msgs, s = one(binary, rng, i)
        nested += s.count("[") > 1
        if not ok:
            bad += 1
            if bad <= 5:
                print(f"FAIL #{i}: {s}\n   " + "\n   ".join(msgs))
    print(f"{n - bad}/{n} trees rebuilt exactly ({nested} with nesting)")
    sys.exit(1 if bad else 0)
