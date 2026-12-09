// Workspaces: a native overview panel for AeroSpace workspaces, bound to ctrl+d / ctrl+shift+d.
//   Workspaces go      pick a workspace and jump there (aerospace workspace N)
//   Workspaces send    pick a workspace and move the focused window there (stays here)
//   Workspaces rename  rename the current workspace (moves its windows to the new name)
//   Workspaces --dump  print the parsed workspace model and exit
//   Workspaces --snapshot out.png [send|rename] [type=17] [enter] [fake=name]   render the panel to a PNG and exit
// Data comes from three parallel aerospace CLI calls (JSON output, so titles survive intact).
import AppKit
import UniformTypeIdentifiers

// MARK: - Model

struct Win { let id: Int; let app: String; let bundle: String; let title: String }
struct Space { let name: String; let monitor: String; var windows: [Win] }
struct Model { var spaces: [Space] = []; var current: String?; var currentMonitor: String?; var focused: Win?; var allNames: [String] = [] }

let aerospacePath: String = {
    let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
    let cands = ["/opt/homebrew/bin/aerospace", "/usr/local/bin/aerospace"] + path.split(separator: ":").map { "\($0)/aerospace" }
    return cands.first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/opt/homebrew/bin/aerospace"
}()

/// Every aerospace call is logged (args, exit code, stderr) to ~/Library/Logs/Workspaces.log.
let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Workspaces.log")
let logLock = NSLock()
func log(_ line: String) {
    let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withInternetDateTime, .withFractionalSeconds])
    let data = Data("\(stamp) [\(ProcessInfo.processInfo.processIdentifier)] \(line)\n".utf8)
    logLock.lock(); defer { logLock.unlock() }
    if let h = try? FileHandle(forWritingTo: logURL) { h.seekToEndOfFile(); h.write(data); try? h.close() }
    else { try? data.write(to: logURL) }
}

@discardableResult
func aerospace(_ args: [String]) -> Data {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: aerospacePath)
    p.arguments = args
    let out = Pipe(), err = Pipe()
    p.standardOutput = out
    p.standardError = err
    let t0 = Date()
    do { try p.run() } catch { log("aerospace \(args.joined(separator: " ")) -> launch failed: \(error)"); return Data() }
    let d = out.fileHandleForReading.readDataToEndOfFile()
    let e = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    p.waitUntilExit()
    let shown = args.first?.hasPrefix("list-") == true ? Array(args.prefix(3)) : args   // keep read calls short
    log("aerospace \(shown.joined(separator: " ")) -> exit \(p.terminationStatus), \(d.count) B out, \(Int(Date().timeIntervalSince(t0) * 1000)) ms" + (e.isEmpty ? "" : ", stderr: \(e.prefix(300))"))
    if p.terminationStatus != 0 && !e.isEmpty { FileHandle.standardError.write(Data("aerospace: \(e)\n".utf8)) }
    return d
}

/// Rename = create the new name on the current monitor first (`workspace NAME` makes it there),
/// then move the windows in; the old workspace empties and disappears.
/// Runs in a detached shell so the panel can close at once and a new panel
/// (which force-terminates older instances) cannot cut the rename short.
func renameDetached(name: String, focus: String, ids: [String]) {
    let script = """
    A="$1"; L="$2"; N="$3"; F="$4"; shift 4
    run() { s=$(date +%s); "$A" "$@" 2>>"$L"; c=$?; printf '%s [rename-sh] aerospace %s -> exit %s (%ss)\\n' "$(date +%Y-%m-%dT%H:%M:%S)" "$*" "$c" "$(( $(date +%s) - s ))" >> "$L"; }
    run workspace "$N"
    for id in "$@"; do run move-node-to-workspace --window-id "$id" "$N"; done
    [ -n "$F" ] && run focus --window-id "$F"
    """
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", script, "sh", aerospacePath, logURL.path, name, focus] + ids
    p.standardInput = FileHandle.nullDevice
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run(); log("rename handed to sh pid \(p.processIdentifier)") }
    catch { log("rename: could not start sh: \(error)") }
}

/// Fire an aerospace command and return at once. The panel must quit before AeroSpace
/// handles it: while our main thread blocks waiting, AeroSpace's accessibility queries to
/// this (frontmost) app stall for ~1.6 s, which was the ctrl+d lag.
func aerospaceDetached(_ args: [String]) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: aerospacePath)
    p.arguments = args
    p.standardInput = FileHandle.nullDevice
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run(); log("aerospace \(args.joined(separator: " ")) -> detached pid \(p.processIdentifier)") }
    catch { log("aerospace \(args.joined(separator: " ")) -> launch failed: \(error)") }
}

/// Set before acting: hiding the panel resigns key, and the resign handlers must not quit mid-action.
var acting = false

func goTo(_ target: String) { aerospace(["workspace", target]) }
func sendTo(_ target: String, _ focused: Win?) -> Bool {
    guard let f = focused else { log("send: no focused window"); return false }
    aerospace(["move-node-to-workspace", "--window-id", String(f.id), target])
    return true
}

func jsonList(_ d: Data) -> [[String: Any]] { ((try? JSONSerialization.jsonObject(with: d)) as? [[String: Any]]) ?? [] }
func str(_ o: [String: Any], _ k: String) -> String {
    if let s = o[k] as? String { return s }
    if let n = o[k] as? NSNumber { return n.stringValue }
    return ""
}
func win(_ o: [String: Any]) -> Win {
    Win(id: Int(str(o, "window-id")) ?? 0, app: str(o, "app-name"), bundle: str(o, "app-bundle-id"), title: str(o, "window-title"))
}

func loadModel(names: Bool = false) -> Model {
    var calls: [[String]] = [
        ["list-windows", "--all", "--json", "--format", "%{workspace}%{monitor-name}%{app-bundle-id}%{app-name}%{window-title}%{window-id}"],
        ["list-workspaces", "--focused", "--json", "--format", "%{workspace}%{monitor-name}"],
        ["list-windows", "--focused", "--json", "--format", "%{window-id}%{app-name}%{app-bundle-id}%{window-title}"],
    ]
    if names { calls.append(["list-workspaces", "--all", "--json", "--format", "%{workspace}"]) }   // rename: every name, empty ones too
    var res = [Data](repeating: Data(), count: calls.count)
    let lock = NSLock()
    DispatchQueue.concurrentPerform(iterations: calls.count) { i in
        let d = aerospace(calls[i]); lock.lock(); res[i] = d; lock.unlock()
    }
    var byName: [String: Space] = [:]
    for o in jsonList(res[0]) {
        let ws = str(o, "workspace")
        if ws.isEmpty { continue }
        byName[ws, default: Space(name: ws, monitor: str(o, "monitor-name"), windows: [])].windows.append(win(o))
    }
    var m = Model()
    m.spaces = byName.values.sorted { a, b in   // numeric order, non-numeric names after
        switch (Int(a.name), Int(b.name)) {
        case let (x?, y?): return x < y
        case (_?, nil): return true
        case (nil, _?): return false
        default: return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }
    if let c = jsonList(res[1]).first { m.current = str(c, "workspace"); m.currentMonitor = str(c, "monitor-name") }
    m.focused = jsonList(res[2]).first.map(win)
    if names { m.allNames = jsonList(res[3]).map { str($0, "workspace") } }
    return m
}

// MARK: - Drawing helpers

func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor { NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a) }
let accent = rgb(76, 141, 255), accentText = rgb(127, 176, 255)
let primary = rgb(242, 242, 245), secondary = NSColor(white: 1, alpha: 0.6), tertiary = NSColor(white: 1, alpha: 0.5)
let green = rgb(111, 224, 143), greenBG = rgb(52, 199, 89, 0.22)

func attrs(_ f: NSFont, _ c: NSColor, lines: Int = 1) -> [NSAttributedString.Key: Any] {
    let p = NSMutableParagraphStyle()
    p.lineBreakMode = lines == 1 ? .byTruncatingTail : .byWordWrapping
    return [.font: f, .foregroundColor: c, .paragraphStyle: p]
}
/// Draws text in `r` (flipped coordinates), truncating with an ellipsis after `lines` lines.
func put(_ s: String, _ f: NSFont, _ c: NSColor, _ r: NSRect, lines: Int = 1) {
    NSAttributedString(string: s, attributes: attrs(f, c, lines: lines))
        .draw(with: r, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
}
/// Single line vertically centred on midY; returns the width used.
@discardableResult
func put(_ s: String, _ f: NSFont, _ c: NSColor, x: CGFloat, midY: CGFloat, maxW: CGFloat = 4000) -> CGFloat {
    let w = min(ceil(NSAttributedString(string: s, attributes: attrs(f, c)).size().width), maxW)
    let h = ceil(f.ascender - f.descender + f.leading)
    put(s, f, c, NSRect(x: x, y: midY - h / 2, width: w, height: h))
    return w
}
func rounded(_ r: NSRect, _ radius: CGFloat) -> NSBezierPath { NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius) }
func fill(_ r: NSRect, _ radius: CGFloat, _ c: NSColor) { c.setFill(); rounded(r, radius).fill() }
func stroke(_ r: NSRect, _ radius: CGFloat, _ c: NSColor, _ w: CGFloat) { c.setStroke(); let p = rounded(r, radius); p.lineWidth = w; p.stroke() }
/// Pill badge right-aligned at `right`; returns its rect.
@discardableResult
func badge(_ s: String, right: CGFloat, y: CGFloat, fg: NSColor, bg: NSColor, maxW: CGFloat) -> NSRect {
    let f = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
    let tw = min(ceil(NSAttributedString(string: s, attributes: attrs(f, fg)).size().width), maxW)
    let r = NSRect(x: right - tw - 14, y: y, width: tw + 14, height: 17)
    fill(r, 6, bg)
    put(s, f, fg, x: r.minX + 7, midY: r.midY, maxW: tw)
    return r
}

var iconCache: [String: NSImage] = [:]
func icon(_ bundle: String) -> NSImage {
    if let i = iconCache[bundle] { return i }
    let i = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle).map { NSWorkspace.shared.icon(forFile: $0.path) }
        ?? NSWorkspace.shared.icon(for: .applicationBundle)
    iconCache[bundle] = i
    return i
}
func drawIcon(_ bundle: String, _ r: NSRect) {
    icon(bundle).draw(in: r, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
}
func shortMonitor(_ m: String) -> String { m.hasPrefix("Built-in") ? "Built-in" : m }

// MARK: - Panel view (everything is drawn by hand in one view: fast, no Auto Layout)

let pad: CGFloat = 20, headerH: CGFloat = 34, footerH: CGFloat = 18
let cardW: CGFloat = 232, gap: CGFloat = 12, cardHead: CGFloat = 52, rowH: CGFloat = 48, cardFoot: CGFloat = 8

final class Overview: NSView {
    let model: Model, send: Bool
    var typed = "", search = "", numActive = true
    var sel: Int?
    var cols = 1, rowsPerCard = 3
    var cards: [NSRect] = []
    var snapshotBackground = false
    var subH: CGFloat { send ? 26 : 0 }
    var gridTop: CGFloat { pad + headerH + subH + 16 }
    var spaces: [Space] { model.spaces }
    var currentIndex: Int? { spaces.firstIndex { $0.name == model.current } }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }

    init(model: Model, send: Bool, area: NSSize) {
        self.model = model; self.send = send
        super.init(frame: .zero)
        let n = max(spaces.count, 1)
        let chrome = gridTop + 14 + footerH + 14
        let availW = area.width * 0.94 - 2 * pad, availH = area.height * 0.9 - chrome
        let maxCols = max(1, Int((availW + gap) / (cardW + gap)))
        let most = max(1, spaces.map(\.windows.count).max() ?? 1)
        func cardH(_ r: Int) -> CGFloat { cardHead + CGFloat(r) * rowH + cardFoot }
        var c = min(n, maxCols, 6), r = min(most, 4), gridRows = 1
        while true {   // fit the screen: fewer rows per card first, then more columns
            gridRows = (n + c - 1) / c
            if CGFloat(gridRows) * cardH(r) + CGFloat(gridRows - 1) * gap <= availH || (r == 1 && c >= maxCols) { break }
            if r > 1 { r -= 1 } else { c += 1 }
        }
        cols = (n + gridRows - 1) / gridRows   // balance the last row
        rowsPerCard = r
        let gridW = CGFloat(cols) * cardW + CGFloat(cols - 1) * gap
        let gridH = CGFloat(gridRows) * cardH(r) + CGFloat(gridRows - 1) * gap
        let w = max(gridW + 2 * pad, 680)
        frame = NSRect(x: 0, y: 0, width: w, height: chrome + gridH)
        let x0 = (w - gridW) / 2
        cards = spaces.indices.map { i in
            NSRect(x: x0 + CGFloat(i % cols) * (cardW + gap), y: gridTop + CGFloat(i / cols) * (cardH(r) + gap), width: cardW, height: cardH(r))
        }
        sel = currentIndex ?? (spaces.isEmpty ? nil : 0)
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: filtering

    var filtering: Bool { !typed.isEmpty || !search.isEmpty }
    func matches(_ s: Space) -> Bool {
        if !typed.isEmpty && !s.name.hasPrefix(typed) { return false }
        let opts: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        return search.split(separator: " ").allSatisfy { term in
            s.name.range(of: term, options: opts) != nil ||
                s.windows.contains { $0.app.range(of: term, options: opts) != nil || $0.title.range(of: term, options: opts) != nil }
        }
    }
    func refilter() {
        if !filtering { sel = currentIndex ?? (spaces.isEmpty ? nil : 0) }
        else {
            let m = spaces.indices.filter { matches(spaces[$0]) }
            sel = m.first { spaces[$0].name == typed } ?? m.first   // exact number beats prefix
        }
        needsDisplay = true
    }
    func insert(_ chars: String) {
        for ch in chars {
            if ch.isASCII && ch.isNumber { typed.append(ch); numActive = true; continue }
            let bad = ch.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || (0xF700...0xF8FF).contains($0.value) }
            if bad || (ch == " " && search.isEmpty) { continue }
            search.append(ch); numActive = false
        }
        refilter()
    }

    // MARK: actions

    func quit() { window?.orderOut(nil); exit(0) }
    func commit() {
        let target: String
        if let s = sel { target = spaces[s].name } else if !typed.isEmpty { target = typed } else { NSSound.beep(); return }
        if send && model.focused == nil { NSSound.beep(); return }
        acting = true
        if send { aerospaceDetached(["move-node-to-workspace", "--window-id", String(model.focused!.id), target]) }
        else { aerospaceDetached(["workspace", target]) }
        exit(0)
    }
    func move(_ d: Int) {
        guard !spaces.isEmpty else { return }
        guard let s = sel else { sel = 0; needsDisplay = true; return }
        if d == 1 || d == -1 {
            sel = min(max(s + d, 0), spaces.count - 1)
        } else if s + d >= 0 && s + d < spaces.count {
            sel = s + d
        } else if d > 0 && s / cols < (spaces.count - 1) / cols {
            sel = spaces.count - 1   // down into a shorter last row
        }
        needsDisplay = true
    }

    override func keyDown(with e: NSEvent) {
        let f = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if f.contains(.command) { if ["q", "w", "."].contains(e.charactersIgnoringModifiers ?? "") { quit() }; return }
        switch e.keyCode {
        case 53: quit()
        case 36, 76: commit()
        case 48: numActive.toggle(); needsDisplay = true
        case 51, 117:
            if f.contains(.option) { if numActive { typed = "" } else { search = "" } }
            else if numActive && !typed.isEmpty { typed.removeLast() }
            else if !search.isEmpty { search.removeLast() }
            else if !typed.isEmpty { typed.removeLast() }
            if typed.isEmpty && !search.isEmpty { numActive = false }
            if search.isEmpty { numActive = true }
            refilter()
        case 123: move(-1)
        case 124: move(1)
        case 125: move(cols)
        case 126: move(-cols)
        default:
            if f.contains(.control) { return }
            insert(e.characters ?? "")
        }
    }
    override func mouseDown(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        guard let i = cards.firstIndex(where: { $0.contains(p) }) else { return }
        sel = i; display(); commit()
    }

    // MARK: drawing

    override func draw(_ dirty: NSRect) {
        if snapshotBackground { fill(bounds, 18, rgb(40, 40, 46)) }
        stroke(bounds.insetBy(dx: 0.5, dy: 0.5), 18, NSColor(white: 1, alpha: 0.16), 1)
        drawHeader()
        for i in spaces.indices where cards[i].intersects(dirty) { drawCard(i) }
        drawFooter()
    }

    func field(_ r: NSRect, active: Bool) {
        if active {
            stroke(r.insetBy(dx: -2, dy: -2), 11, accent.withAlphaComponent(0.25), 3)
            fill(r, 9, NSColor(white: 0, alpha: 0.3))
            stroke(r.insetBy(dx: 0.75, dy: 0.75), 9, accent, 1.5)
        } else {
            fill(r, 9, NSColor(white: 1, alpha: 0.07))
            stroke(r.insetBy(dx: 0.5, dy: 0.5), 9, NSColor(white: 1, alpha: 0.08), 1)
        }
    }

    func drawHeader() {
        let mid = pad + headerH / 2
        var x = pad
        x += put(send ? "Send window to…" : "Go to workspace", .systemFont(ofSize: 15, weight: .semibold), primary, x: x, midY: mid) + 8
        x += put(send ? "ctrl+shift+d" : "ctrl+d", .systemFont(ofSize: 13), tertiary, x: x, midY: mid) + 22
        x += put("No.", .systemFont(ofSize: 12), tertiary, x: x, midY: mid) + 8
        let nf = NSFont.monospacedDigitSystemFont(ofSize: 20, weight: .semibold)
        let tw = typed.isEmpty ? 0 : ceil(NSAttributedString(string: typed, attributes: attrs(nf, primary)).size().width)
        let box = NSRect(x: x, y: pad, width: max(64, tw + 30), height: headerH)
        field(box, active: numActive)
        if !typed.isEmpty { put(typed, nf, primary, x: box.minX + 12, midY: box.midY) }
        if numActive { accent.setFill(); NSRect(x: box.minX + 12 + tw + 1, y: box.minY + 7, width: 2, height: 20).fill() }
        let sr = NSRect(x: box.maxX + 14, y: pad, width: bounds.width - pad - box.maxX - 14, height: headerH)
        field(sr, active: !numActive)
        if let glass = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .medium).applying(.init(paletteColors: [tertiary]))) {
            glass.draw(in: NSRect(x: sr.minX + 11, y: sr.midY - glass.size.height / 2, width: glass.size.width, height: glass.size.height),
                       from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        let sf = NSFont.systemFont(ofSize: 14)
        if search.isEmpty {
            put("Filter by app or title…", sf, NSColor(white: 1, alpha: 0.38), x: sr.minX + 32, midY: sr.midY)
            if !numActive { accent.setFill(); NSRect(x: sr.minX + 31, y: sr.minY + 8, width: 2, height: 18).fill() }
        } else {
            let w = put(search, sf, primary, x: sr.minX + 32, midY: sr.midY, maxW: sr.width - 44)
            if !numActive { accent.setFill(); NSRect(x: sr.minX + 33 + w, y: sr.minY + 8, width: 2, height: 18).fill() }
        }
        if send {
            let y = pad + headerH + 8
            if let f = model.focused {
                var x = pad + put("Window:", .systemFont(ofSize: 12), tertiary, x: pad, midY: y + 9) + 8
                drawIcon(f.bundle, NSRect(x: x, y: y, width: 18, height: 18)); x += 24
                let t = f.title.isEmpty || f.title == f.app ? f.app : "\(f.app) — \(f.title)"
                put(t, .systemFont(ofSize: 12.5, weight: .medium), secondary, x: x, midY: y + 9, maxW: bounds.width - pad - x)
            } else {
                put("No focused window to send", .systemFont(ofSize: 12.5, weight: .medium), rgb(255, 120, 110), x: pad, midY: y + 9)
            }
        }
    }

    func drawCard(_ i: Int) {
        let s = spaces[i], r = cards[i]
        let selected = sel == i, hit = filtering && matches(s)
        let dim = filtering && !hit && !selected
        NSGraphicsContext.saveGraphicsState()
        if dim { NSGraphicsContext.current?.cgContext.setAlpha(0.38) }
        if selected {
            stroke(r.insetBy(dx: -3, dy: -3), 16, accent.withAlphaComponent(0.22), 4)
            fill(r, 13, accent.withAlphaComponent(0.24))
            stroke(r.insetBy(dx: 1, dy: 1), 12, accent, 2)
        } else if hit {
            fill(r, 13, accent.withAlphaComponent(0.10))
            stroke(r.insetBy(dx: 0.5, dy: 0.5), 13, accent.withAlphaComponent(0.45), 1)
        } else {
            fill(r, 13, NSColor(white: 1, alpha: 0.055))
            stroke(r.insetBy(dx: 0.5, dy: 0.5), 13, NSColor(white: 1, alpha: 0.07), 1)
        }
        // badges (right) first, so the number can use the rest of the width
        let mon = badge(shortMonitor(s.monitor), right: r.maxX - 12, y: r.minY + 12, fg: NSColor(white: 1, alpha: 0.7),
                        bg: NSColor(white: 1, alpha: 0.1), maxW: 110)
        if s.name == model.current { badge("● current", right: r.maxX - 12, y: mon.maxY + 4, fg: green, bg: greenBG, maxW: 100) }
        let nf = NSFont.monospacedDigitSystemFont(ofSize: s.name.count > 3 ? 24 : 36, weight: .bold)   // named workspaces get a smaller title
        let num = NSMutableAttributedString(string: s.name, attributes: attrs(nf, primary))
        if !typed.isEmpty && s.name.hasPrefix(typed) { num.addAttribute(.foregroundColor, value: accentText, range: NSRange(location: 0, length: typed.utf16.count)) }
        num.draw(with: NSRect(x: r.minX + 12, y: r.minY + (s.name.count > 3 ? 12 : 6), width: mon.minX - r.minX - 18, height: 44), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        // window rows
        let over = s.windows.count > rowsPerCard
        let shown = over ? (rowsPerCard > 1 ? Array(s.windows.prefix(rowsPerCard - 1)) : [s.windows[0]]) : s.windows
        var y = r.minY + cardHead
        let tx = r.minX + 43, tw = r.width - 55
        for (k, w) in shown.enumerated() {
            drawIcon(w.bundle, NSRect(x: r.minX + 12, y: y + 1, width: 22, height: 22))
            var app = w.app
            if over && rowsPerCard == 1 && k == 0 { app += "  +\(s.windows.count - 1)" }
            put(app, .systemFont(ofSize: 12.5, weight: .semibold), primary, NSRect(x: tx, y: y, width: tw, height: 17))
            let title = w.title == w.app ? "" : w.title   // "Beeper — Beeper" says nothing twice
            if title.isEmpty { y += 30; continue }      // compact row when there is no title
            put(title, .systemFont(ofSize: 11.5), secondary, NSRect(x: tx, y: y + 17, width: tw, height: 29), lines: 2)
            y += rowH
        }
        if over && rowsPerCard > 1 {
            let rest = s.windows.dropFirst(rowsPerCard - 1)
            var apps: [String] = []
            for w in rest where !apps.contains(w.app) { apps.append(w.app) }
            put("+\(rest.count) more", .systemFont(ofSize: 12, weight: .semibold), tertiary, NSRect(x: r.minX + 12, y: y + 2, width: r.width - 24, height: 16))
            put(apps.joined(separator: ", "), .systemFont(ofSize: 11.5), tertiary, NSRect(x: r.minX + 12, y: y + 19, width: r.width - 24, height: 16))
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    func drawFooter() {
        let mid = bounds.height - 14 - footerH / 2
        let kf = NSFont.systemFont(ofSize: 11), lf = NSFont.systemFont(ofSize: 12)
        let verb = send ? "send" : "go"
        var x = pad
        for (k, label) in [("0–9", "number"), ("a–z", "filter"), ("↵", verb), ("← → ↑ ↓", "move"), ("click", verb), ("esc", "cancel")] {
            let kw = ceil(NSAttributedString(string: k, attributes: attrs(kf, primary)).size().width)
            fill(NSRect(x: x, y: mid - 8, width: kw + 12, height: 16), 5, NSColor(white: 1, alpha: 0.12))
            put(k, kf, NSColor(white: 1, alpha: 0.8), x: x + 6, midY: mid)
            x += kw + 17
            x += put(label, lf, tertiary, x: x, midY: mid) + 20
        }
        let status: String
        if !filtering { status = "\(spaces.count) workspaces" }
        else {
            let n = spaces.filter(matches).count
            let q = [typed, search].filter { !$0.isEmpty }.joined(separator: " ")
            status = n == 0 && !typed.isEmpty ? "↵ \(verb) to new workspace \(typed)" : "\(n) of \(spaces.count) match “\(q)”"
        }
        let sw = ceil(NSAttributedString(string: status, attributes: attrs(lf, tertiary)).size().width)
        put(status, lf, tertiary, x: max(x, bounds.width - pad - sw), midY: mid, maxW: sw)
    }
}

// MARK: - Rename panel

/// One-field panel: the text starts as the current name, fully selected, so typing replaces it.
final class RenameView: NSView {
    let model: Model, old: String
    var text: String, allSelected = true
    var message: String?
    var windows: [Win] { model.spaces.first { $0.name == old }?.windows ?? [] }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }
    var snapshotBackground = false

    init(model: Model) {
        self.model = model; old = model.current ?? ""; text = old
        super.init(frame: NSRect(x: 0, y: 0, width: 540, height: 206))
    }
    required init?(coder: NSCoder) { fatalError() }

    func quit() { window?.orderOut(nil); exit(0) }
    func insert(_ chars: String) {
        for ch in chars where !ch.isNewline {
            if ch.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || (0xF700...0xF8FF).contains($0.value) }) { continue }
            if allSelected { text = ""; allSelected = false }
            text.append(ch)
        }
        message = nil; needsDisplay = true
    }
    /// nil = fine to apply, "" = nothing to do (unchanged), otherwise the message to show.
    func problem() -> String? {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return "Type a name" }
        if name == old { return "" }
        if old.isEmpty { return "Could not read the current workspace" }
        if ["next", "prev", "focused"].contains(name.lowercased()) { return "“\(name)” is reserved by AeroSpace" }
        if name.hasPrefix("-") { return "A name can't start with “-”" }
        if model.allNames.contains(where: { $0 != old && $0.caseInsensitiveCompare(name) == .orderedSame }) {
            return "Workspace “\(name)” already exists. Pick another name."
        }
        return nil
    }
    func commit() {
        switch problem() {
        case ""?: quit()
        case let m?: message = m; NSSound.beep(); needsDisplay = true; return
        case nil: break
        }
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        acting = true
        window?.orderOut(nil)
        let ws = windows
        log("rename \(old) -> \(name): \(ws.count) window(s) \(ws.map { String($0.id) }.joined(separator: ","))")
        let focus = model.focused.flatMap { f in ws.contains(where: { $0.id == f.id }) ? String(f.id) : nil } ?? ""
        renameDetached(name: name, focus: focus, ids: ws.map { String($0.id) })
        exit(0)
    }

    override func keyDown(with e: NSEvent) {
        let f = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if f.contains(.command) {
            switch e.charactersIgnoringModifiers ?? "" {
            case "q", "w", ".": quit()
            case "a": allSelected = true; needsDisplay = true
            case "v": if let p = NSPasteboard.general.string(forType: .string) { insert(p) }
            default: break
            }
            return
        }
        switch e.keyCode {
        case 53: quit()
        case 36, 76: commit()
        case 51, 117:
            if allSelected || f.contains(.option) { text = "" } else if !text.isEmpty { text.removeLast() }
            allSelected = false; message = nil; needsDisplay = true
        case 123, 124, 125, 126: allSelected = false; needsDisplay = true
        default:
            if f.contains(.control) { return }
            insert(e.characters ?? "")
        }
    }

    override func draw(_ dirty: NSRect) {
        if snapshotBackground { fill(bounds, 18, rgb(40, 40, 46)) }
        stroke(bounds.insetBy(dx: 0.5, dy: 0.5), 18, NSColor(white: 1, alpha: 0.16), 1)
        var x = pad
        let mid = pad + headerH / 2
        x += put("Rename workspace", .systemFont(ofSize: 15, weight: .semibold), primary, x: x, midY: mid) + 8
        put("ctrl+shift+r", .systemFont(ofSize: 13), tertiary, x: x, midY: mid)
        let n = windows.count
        let mon = model.currentMonitor.map { " · " + shortMonitor($0) } ?? ""
        put("Workspace \(old.isEmpty ? "?" : old) · \(n) window\(n == 1 ? "" : "s")\(mon)", .systemFont(ofSize: 12.5), secondary,
            x: pad, midY: pad + headerH + 4)
        let fr = NSRect(x: pad, y: pad + headerH + 22, width: bounds.width - 2 * pad, height: 42)
        stroke(fr.insetBy(dx: -2, dy: -2), 11, accent.withAlphaComponent(0.25), 3)
        fill(fr, 9, NSColor(white: 0, alpha: 0.3))
        stroke(fr.insetBy(dx: 0.75, dy: 0.75), 9, accent, 1.5)
        let tf = NSFont.systemFont(ofSize: 20, weight: .semibold)
        let tw = min(ceil(NSAttributedString(string: text, attributes: attrs(tf, primary)).size().width), fr.width - 30)
        if allSelected && !text.isEmpty { fill(NSRect(x: fr.minX + 12, y: fr.minY + 8, width: tw + 2, height: 26), 4, accent.withAlphaComponent(0.45)) }
        if !text.isEmpty { put(text, tf, primary, x: fr.minX + 13, midY: fr.midY, maxW: tw) }
        if !allSelected || text.isEmpty { accent.setFill(); NSRect(x: fr.minX + 14 + tw, y: fr.minY + 10, width: 2, height: 22).fill() }
        let my = fr.maxY + 16
        if let m = message, !m.isEmpty { put(m, .systemFont(ofSize: 12.5, weight: .medium), rgb(255, 120, 110), x: pad, midY: my) }
        else { put("Its windows move to the new name; the old workspace disappears once empty.", .systemFont(ofSize: 12), tertiary, x: pad, midY: my) }
        let fm = bounds.height - 14 - footerH / 2
        let kf = NSFont.systemFont(ofSize: 11), lf = NSFont.systemFont(ofSize: 12)
        x = pad
        for (k, label) in [("↵", "rename"), ("esc", "cancel"), ("⌘A", "select all")] {
            let kw = ceil(NSAttributedString(string: k, attributes: attrs(kf, primary)).size().width)
            fill(NSRect(x: x, y: fm - 8, width: kw + 12, height: 16), 5, NSColor(white: 1, alpha: 0.12))
            put(k, kf, NSColor(white: 1, alpha: 0.8), x: x + 6, midY: fm)
            x += kw + 17
            x += put(label, lf, tertiary, x: x, midY: fm) + 20
        }
    }
}

// MARK: - Window and app

final class Panel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class Delegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var panel: Panel!
    func applicationDidFinishLaunching(_ n: Notification) {
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationDidResignActive(_ n: Notification) { if !acting { exit(0) } }
    func windowDidResignKey(_ n: Notification) { if !acting { exit(0) } }
}

func pickScreen(_ name: String?) -> NSScreen {
    if let n = name, let s = NSScreen.screens.first(where: { $0.localizedName == n }) { return s }
    let m = NSEvent.mouseLocation
    return NSScreen.screens.first { NSMouseInRect(m, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens[0]
}

func roundedMask(_ radius: CGFloat) -> NSImage {
    let e = radius * 2 + 1
    let img = NSImage(size: NSSize(width: e, height: e), flipped: false) { r in
        NSColor.black.setFill(); rounded(r, radius).fill(); return true
    }
    img.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
    img.resizingMode = .stretch
    return img
}

// MARK: - Main

let args = Array(CommandLine.arguments.dropFirst())
let sendMode = args.contains("send"), renameMode = args.contains("rename")
let t0 = Date()
var model = loadModel(names: renameMode || args.contains("--dump") || args.contains("--rename-to"))

// Non-interactive test hooks that run the same action code as Enter.
func flagValue(_ f: String) -> String? { args.firstIndex(of: f).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
if let name = flagValue("--rename-to") {
    if model.allNames.isEmpty { model = loadModel(names: true) }
    let r = RenameView(model: model)
    r.text = name; r.allSelected = false
    if let p = r.problem(), !p.isEmpty { print("rename refused: \(p)"); exit(1) }
    print("rename \(r.old) -> \(name.trimmingCharacters(in: .whitespaces)) (\(r.windows.count) windows)")
    r.commit()
}
if let t = flagValue("--go-to") { goTo(t); exit(0) }
if let t = flagValue("--send-to") { exit(sendTo(t, model.focused) ? 0 : 1) }

if args.contains("--dump") {
    let ms = Int(Date().timeIntervalSince(t0) * 1000)
    func cut(_ s: String) -> String { s.count > 32 ? String(s.prefix(31)) + "…" : s }
    print("aerospace: \(aerospacePath)  load: \(ms) ms  workspaces: \(model.spaces.count)  windows: \(model.spaces.reduce(0) { $0 + $1.windows.count })")
    print("current: \(model.current ?? "-") on \(model.currentMonitor ?? "-")")
    print("focused: \(model.focused.map { "#\($0.id) \($0.app) — \(cut($0.title))" } ?? "-")")
    print("all workspace names: " + model.allNames.joined(separator: " "))
    print("screens: " + NSScreen.screens.map(\.localizedName).joined(separator: " | "))
    for s in model.spaces {
        let ws = s.windows.map { w in "\(w.app)\(w.bundle.isEmpty ? "(no id)" : "")" + (w.title.isEmpty ? "" : " «\(cut(w.title))»") }
        print("\(s.name)\t[\(shortMonitor(s.monitor))]\(s.name == model.current ? " *" : "")\t" + ws.joined(separator: "; "))
    }
    exit(0)
}

// Snapshot-only test data: fake=name adds a named workspace with the first workspace's windows.
if args.contains("--snapshot") {
    for a in args where a.hasPrefix("fake=") {
        model.spaces.append(Space(name: String(a.dropFirst(5)), monitor: model.spaces.first?.monitor ?? "", windows: model.spaces.first?.windows ?? []))
        model.allNames.append(String(a.dropFirst(5)))
    }
    model.spaces.sort { a, b in
        switch (Int(a.name), Int(b.name)) {
        case let (x?, y?): return x < y
        case (_?, nil): return true
        case (nil, _?): return false
        default: return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }
}

let screen = pickScreen(model.currentMonitor)
let overview = renameMode ? nil : Overview(model: model, send: sendMode, area: screen.visibleFrame.size)
let renamer = renameMode ? RenameView(model: model) : nil
let view: NSView = overview ?? renamer!

if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
    _ = NSApplication.shared
    overview?.snapshotBackground = true
    renamer?.snapshotBackground = true
    for a in args where a.hasPrefix("type=") { overview?.insert(String(a.dropFirst(5))); renamer?.insert(String(a.dropFirst(5))) }
    if args.contains("enter"), let r = renamer { r.message = r.problem().map { $0.isEmpty ? "(unchanged: would just close)" : $0 } ?? "(valid: would rename)"; print("rename check: \(r.message!)") }
    let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
    view.cacheDisplay(in: view.bounds, to: rep)
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[i + 1]))
    print("snapshot \(Int(view.bounds.width))x\(Int(view.bounds.height)) cols=\(overview?.cols ?? 0) rowsPerCard=\(overview?.rowsPerCard ?? 0) screen=\(screen.localizedName) \(Int(screen.visibleFrame.width))x\(Int(screen.visibleFrame.height))")
    exit(0)
}

// One panel at a time: a new launch replaces any older instance.
let me = ProcessInfo.processInfo.processIdentifier
for a in NSRunningApplication.runningApplications(withBundleIdentifier: "com.vsenderov.workspaces") where a.processIdentifier != me { a.forceTerminate() }

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = Delegate()
let panel = Panel(contentRect: NSRect(origin: .zero, size: view.frame.size), styleMask: [.borderless], backing: .buffered, defer: false)
panel.isOpaque = false
panel.backgroundColor = .clear
panel.hasShadow = true
panel.level = .floating
panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
panel.appearance = NSAppearance(named: .darkAqua)
panel.title = "Workspaces"
let fx = NSVisualEffectView(frame: view.bounds)
fx.material = .hudWindow
fx.blendingMode = .behindWindow
fx.state = .active
fx.maskImage = roundedMask(18)
fx.addSubview(view)
panel.contentView = fx
let vf = screen.visibleFrame
panel.setFrameOrigin(NSPoint(x: (vf.midX - view.frame.width / 2).rounded(), y: (vf.midY - view.frame.height / 2).rounded()))
panel.delegate = delegate
panel.makeFirstResponder(view)
delegate.panel = panel
app.delegate = delegate
app.run()
