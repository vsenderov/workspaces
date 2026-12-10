// Workspaces: a native overview panel for AeroSpace workspaces, bound to ctrl+d / ctrl+shift+d.
//   Workspaces go      pick a workspace and jump there (aerospace workspace N)
//   Workspaces send    pick a workspace and move the focused window there (stays here)
//   Workspaces windows pick a window (current workspace until you type, then all) and focus it (ctrl+s)
//   Workspaces rename  rename the current workspace (moves its windows to the new name, keeping the layout)
//   Workspaces replay OLD NEW   what rename runs detached: rebuild OLD's exact tree under the name NEW
//   Workspaces --dump  print the parsed workspace model and exit
//   Workspaces --snapshot out.png [send|rename|windows] [type=17] [enter] [fake=name]   render the panel to a PNG and exit
// Data comes from three parallel aerospace CLI calls (JSON output, so titles survive intact).
import AppKit
import UniformTypeIdentifiers

// MARK: - Model

struct Win { let id: Int; let app: String; let bundle: String; let title: String }
struct WinWS { let win: Win; let ws: String }
struct Space { let name: String; let monitor: String; var windows: [Win] }
struct Model { var spaces: [Space] = []; var current: String?; var currentMonitor: String?; var focused: Win?; var allNames: [String] = []; var flat: [WinWS] = [] }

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
func aerospaceRun(_ args: [String]) -> (status: Int32, out: Data) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: aerospacePath)
    p.arguments = args
    let out = Pipe(), err = Pipe()
    p.standardOutput = out
    p.standardError = err
    let t0 = Date()
    do { try p.run() } catch { log("aerospace \(args.joined(separator: " ")) -> launch failed: \(error)"); return (-1, Data()) }
    let d = out.fileHandleForReading.readDataToEndOfFile()
    let e = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    p.waitUntilExit()
    let shown = args.first?.hasPrefix("list-") == true ? Array(args.prefix(3)) : args   // keep read calls short
    let call = String(shown.joined(separator: " ").prefix(2000))
    log("aerospace \(call) -> exit \(p.terminationStatus), \(d.count) B out, \(Int(Date().timeIntervalSince(t0) * 1000)) ms" + (e.isEmpty ? "" : ", stderr: \(e.prefix(600))"))
    if p.terminationStatus != 0 && !e.isEmpty { FileHandle.standardError.write(Data("aerospace: \(e)\n".utf8)) }
    return (p.terminationStatus, d)
}

@discardableResult
func aerospace(_ args: [String]) -> Data { aerospaceRun(args).out }

/// Rename = rebuild the old workspace under the new name (same monitor, same tree, sizes and focus order).
/// The work is done by `Workspaces replay`, a separate headless process of this same binary. It is
/// detached so the panel can close at once (synchronous aerospace calls while the panel lives stall
/// AeroSpace for ~1.6 s) and a new panel (which force-terminates older panel instances) cannot cut it short.
func renameDetached(old: String, name: String, focus: String, monitor: String, ids: [String]) {
    var argv = ["replay", old, name, "--monitor", monitor, "--ids", ids.joined(separator: ",")]
    if !focus.isEmpty { argv += ["--focus", focus] }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
    p.arguments = argv
    p.standardInput = FileHandle.nullDevice
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run(); log("rename handed to replay pid \(p.processIdentifier)") }
    catch { log("rename: could not start replay: \(error)") }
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
    var flat: [WinWS] = []   // every window in list-windows order (the window picker)
    for o in jsonList(res[0]) {
        let ws = str(o, "workspace")
        if ws.isEmpty { continue }
        byName[ws, default: Space(name: ws, monitor: str(o, "monitor-name"), windows: [])].windows.append(win(o))
        flat.append(WinWS(win: win(o), ws: ws))
    }
    var m = Model()
    m.flat = flat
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
    var cards: [NSRect] = []            // card rect per workspace index (.zero while hidden by the filter)
    var slots: [NSRect] = []            // the grid positions; visible cards fill them from the first one
    var visible: [Int] = []             // workspace indices shown, in order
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
        slots = cards; visible = Array(spaces.indices)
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
    /// True when every search term is part of the workspace name (a name match beats a window-title match).
    func nameMatches(_ s: Space) -> Bool {
        let opts: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        return !search.isEmpty && search.split(separator: " ").allSatisfy { s.name.range(of: $0, options: opts) != nil }
    }
    /// Windows of `s` for display: while a text search is active, the ones whose app or title match come first.
    func shownWindows(_ s: Space) -> [Win] {
        let terms = search.split(separator: " ")
        if terms.isEmpty { return s.windows }
        let opts: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        func hit(_ w: Win) -> Bool { terms.contains { w.app.range(of: $0, options: opts) != nil || w.title.range(of: $0, options: opts) != nil } }
        return s.windows.filter(hit) + s.windows.filter { !hit($0) }
    }
    func refilter() {
        // Typing hides workspaces that do not match; the rest reflow into the first grid slots.
        visible = filtering ? spaces.indices.filter { matches(spaces[$0]) } : Array(spaces.indices)
        cards = [NSRect](repeating: .zero, count: spaces.count)
        for (k, i) in visible.enumerated() where k < slots.count { cards[i] = slots[k] }
        if !filtering { sel = currentIndex ?? (spaces.isEmpty ? nil : 0) }
        else {
            let m = visible
            sel = m.first { spaces[$0].name == typed }          // exact number beats prefix
                ?? m.first { nameMatches(spaces[$0]) }         // then a workspace whose name matches the search
                ?? m.first                                     // then one that matches only through a window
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
        guard !visible.isEmpty else { return }
        guard let cur = sel, let p = visible.firstIndex(of: cur) else { sel = visible[0]; needsDisplay = true; return }
        if d == 1 || d == -1 {
            sel = visible[min(max(p + d, 0), visible.count - 1)]
        } else if p + d >= 0 && p + d < visible.count {
            sel = visible[p + d]
        } else if d > 0 && p / cols < (visible.count - 1) / cols {
            sel = visible[visible.count - 1]   // down into a shorter last row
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
        for i in visible where cards[i].intersects(dirty) { drawCard(i) }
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
        let selected = sel == i   // while filtering only matching cards are drawn, so no match tint or dimming
        NSGraphicsContext.saveGraphicsState()
        if selected {
            stroke(r.insetBy(dx: -3, dy: -3), 16, accent.withAlphaComponent(0.22), 4)
            fill(r, 13, accent.withAlphaComponent(0.24))
            stroke(r.insetBy(dx: 1, dy: 1), 12, accent, 2)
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
        let wins = shownWindows(s)
        let over = wins.count > rowsPerCard
        let shown = over ? (rowsPerCard > 1 ? Array(wins.prefix(rowsPerCard - 1)) : [wins[0]]) : wins
        var y = r.minY + cardHead
        let tx = r.minX + 43, tw = r.width - 55
        for (k, w) in shown.enumerated() {
            drawIcon(w.bundle, NSRect(x: r.minX + 12, y: y + 1, width: 22, height: 22))
            var app = w.app
            if over && rowsPerCard == 1 && k == 0 { app += "  +\(wins.count - 1)" }
            put(app, .systemFont(ofSize: 12.5, weight: .semibold), primary, NSRect(x: tx, y: y, width: tw, height: 17))
            let title = w.title == w.app ? "" : w.title   // "Beeper — Beeper" says nothing twice
            if title.isEmpty { y += 30; continue }      // compact row when there is no title
            put(title, .systemFont(ofSize: 11.5), secondary, NSRect(x: tx, y: y + 17, width: tw, height: 29), lines: 2)
            y += rowH
        }
        if over && rowsPerCard > 1 {
            let rest = wins.dropFirst(rowsPerCard - 1)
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
        renameDetached(old: old, name: name, focus: focus, monitor: model.currentMonitor ?? "", ids: ws.map { String($0.id) })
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

// MARK: - Window picker (ctrl+s)
//
// `Workspaces windows`: before any typing it lists only the current workspace's windows; typing searches
// every window on every workspace. Order is most recently focused first, from the history file that
// record-focus.sh writes (same order as ordered_windows in ~/.config/aerospace/scripts/lib.sh); windows
// never seen follow in list-windows order. Enter / click focuses the window (aerospace focus --window-id),
// exactly what focus-window.sh did.

func bootTime() -> Int? {
    var tv = timeval(), size = MemoryLayout<timeval>.size
    guard sysctlbyname("kern.boottime", &tv, &size, nil, 0) == 0 else { return nil }
    return Int(tv.tv_sec)
}

/// Window ids from the focus history, newest first. Read-only. Ignored when its .boot marker is from an
/// earlier boot (window ids restart after a reboot), like lib.sh does.
func focusHistory() -> [Int] {
    let path = ProcessInfo.processInfo.environment["AEROSPACE_FOCUS_HISTORY"] ?? (NSHomeDirectory() + "/.cache/aerospace/focus-history")
    if let mark = try? String(contentsOfFile: path + ".boot", encoding: .utf8), let b = bootTime(),
       let m = Int(mark.trimmingCharacters(in: .whitespacesAndNewlines)), m != b { return [] }
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
    var seen = Set<Int>(), ids: [Int] = []
    for l in text.split(separator: "\n") { if let id = Int(l.trimmingCharacters(in: .whitespaces)), seen.insert(id).inserted { ids.append(id) } }
    return ids
}

/// History windows first (newest first), then the rest in list-windows order.
func mruOrder(_ flat: [WinWS], _ hist: [Int]) -> [WinWS] {
    var first: [Int: Int] = [:]
    for (i, w) in flat.enumerated() where first[w.win.id] == nil { first[w.win.id] = i }
    var out: [WinWS] = [], placed = Set<Int>()
    for id in hist { if let i = first[id] { out.append(flat[i]); placed.insert(i) } }
    for i in flat.indices where !placed.contains(i) { out.append(flat[i]) }
    return out
}

func fold(_ s: String) -> String { s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }
/// Shortest stretch of `h` that holds the characters of `n` in order, or nil.
func fuzzySpan(_ n: [Character], _ h: [Character]) -> Int? {
    guard let c0 = n.first else { return 0 }
    var best: Int?
    for s in h.indices where h[s] == c0 {
        var k = 1, e = s
        while k < n.count, e + 1 < h.count { e += 1; if h[e] == n[k] { k += 1 } }
        if k == n.count { let span = (n.count == 1 ? s : e) - s + 1; if best == nil || span < best! { best = span } } else { break }
    }
    return best
}
/// nil = no match. 0 = every term starts a word, 1 = every term is a substring,
/// 2 = some term only matches fuzzily but tightly (e.g. "sbl" in "Sublime"), 3 = loose fuzzy match.
func matchScore(_ hay: String, _ terms: [String]) -> Int? {
    var worst = 0
    for t in terms {
        if let r = hay.range(of: t) {
            let startsWord = r.lowerBound == hay.startIndex || { let p = hay[hay.index(before: r.lowerBound)]; return !(p.isLetter || p.isNumber) }()
            worst = max(worst, startsWord ? 0 : 1)
        } else if let span = fuzzySpan(Array(t), Array(hay)) { worst = max(worst, span <= 2 * t.count ? 2 : 3) } else { return nil }
    }
    return worst
}

let pickRowH: CGFloat = 44

final class WindowPicker: NSView {
    let model: Model, all: [WinWS], local: [WinWS], rows: Int
    var search = "", sel: Int?, top = 0, shown: [WinWS] = [], scrollAcc: CGFloat = 0
    var snapshotBackground = false
    var listTop: CGFloat { pad + headerH + 36 }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }

    init(model: Model, area: NSSize) {
        self.model = model
        all = mruOrder(model.flat, focusHistory())
        local = all.filter { $0.ws == model.current }
        let chrome = pad + headerH + 36 + 14 + footerH + 14
        rows = max(4, min(12, Int((area.height * 0.8 - chrome) / pickRowH)))
        super.init(frame: NSRect(x: 0, y: 0, width: min(780, area.width * 0.94), height: chrome + CGFloat(rows) * pickRowH))
        refilter()
    }
    required init?(coder: NSCoder) { fatalError() }

    func refilter() {
        let terms = fold(search).split(separator: " ").map(String.init)
        if terms.isEmpty { shown = local }
        else {
            var hits: [(score: Int, i: Int)] = []
            for (i, w) in all.enumerated() { if let s = matchScore(fold("\(w.win.app) \(w.win.title) \(w.ws)"), terms) { hits.append((s, i)) } }
            shown = hits.sorted { ($0.score, $0.i) < ($1.score, $1.i) }.map { all[$0.i] }
        }
        sel = shown.isEmpty ? nil : 0; top = 0
        needsDisplay = true
    }
    func insert(_ chars: String) {
        for ch in chars {
            let bad = ch.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || (0xF700...0xF8FF).contains($0.value) }
            if bad || (ch == " " && search.isEmpty) { continue }
            search.append(ch)
        }
        refilter()
    }

    func quit() { window?.orderOut(nil); exit(0) }
    func commit() {
        guard let s = sel, s < shown.count else { NSSound.beep(); return }
        acting = true
        aerospaceDetached(["focus", "--window-id", String(shown[s].win.id)])
        exit(0)
    }
    func move(_ d: Int) {
        guard !shown.isEmpty else { return }
        let s = min(max((sel ?? -1) + d, 0), shown.count - 1)
        sel = s
        if s < top { top = s } else if s >= top + rows { top = s - rows + 1 }
        needsDisplay = true
    }

    override func keyDown(with e: NSEvent) {
        let f = e.modifierFlags.intersection(.deviceIndependentFlagsMask), ch = e.charactersIgnoringModifiers ?? ""
        if f.contains(.command) {
            if ["q", "w", "."].contains(ch) { quit() }
            if ch == "v", let p = NSPasteboard.general.string(forType: .string) { insert(p) }
            return
        }
        if f.contains(.control) {
            switch ch {
            case "n": move(1)
            case "p": move(-1)
            case "u": search = ""; refilter()
            case "c", "g", "[": quit()
            default: break
            }
            return
        }
        switch e.keyCode {
        case 53: quit()
        case 36, 76: commit()
        case 125: move(1)
        case 126: move(-1)
        case 121: move(rows)
        case 116: move(-rows)
        case 115: move(-shown.count)
        case 119: move(shown.count)
        case 51, 117:
            if f.contains(.option) { search = "" } else if !search.isEmpty { search.removeLast() }
            refilter()
        case 123, 124, 48: break
        default: insert(e.characters ?? "")
        }
    }
    func rowRect(_ k: Int) -> NSRect { NSRect(x: pad - 6, y: listTop + CGFloat(k) * pickRowH, width: bounds.width - 2 * pad + 12, height: pickRowH - 4) }
    override func mouseDown(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        for k in 0..<rows where top + k < shown.count && rowRect(k).contains(p) { sel = top + k; display(); commit() }
    }
    override func scrollWheel(with e: NSEvent) {
        scrollAcc += e.hasPreciseScrollingDeltas ? e.scrollingDeltaY : e.scrollingDeltaY * 20
        let maxTop = max(0, shown.count - rows)
        while scrollAcc >= 20 { scrollAcc -= 20; top = max(top - 1, 0) }
        while scrollAcc <= -20 { scrollAcc += 20; top = min(top + 1, maxTop) }
        needsDisplay = true
    }

    override func draw(_ dirty: NSRect) {
        if snapshotBackground { fill(bounds, 18, rgb(40, 40, 46)) }
        stroke(bounds.insetBy(dx: 0.5, dy: 0.5), 18, NSColor(white: 1, alpha: 0.16), 1)
        drawHeader(); drawList(); drawFooter()
    }

    func drawHeader() {
        let mid = pad + headerH / 2
        var x = pad
        x += put("Go to window", .systemFont(ofSize: 15, weight: .semibold), primary, x: x, midY: mid) + 8
        x += put("ctrl+s", .systemFont(ofSize: 13), tertiary, x: x, midY: mid) + 22
        let sr = NSRect(x: x, y: pad, width: bounds.width - pad - x, height: headerH)
        stroke(sr.insetBy(dx: -2, dy: -2), 11, accent.withAlphaComponent(0.25), 3)
        fill(sr, 9, NSColor(white: 0, alpha: 0.3))
        stroke(sr.insetBy(dx: 0.75, dy: 0.75), 9, accent, 1.5)
        if let glass = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .medium).applying(.init(paletteColors: [tertiary]))) {
            glass.draw(in: NSRect(x: sr.minX + 11, y: sr.midY - glass.size.height / 2, width: glass.size.width, height: glass.size.height),
                       from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        let sf = NSFont.systemFont(ofSize: 14)
        var cx = sr.minX + 31
        if search.isEmpty { put("Type to search all workspaces…", sf, NSColor(white: 1, alpha: 0.38), x: sr.minX + 32, midY: sr.midY) }
        else { cx = sr.minX + 33 + put(search, sf, primary, x: sr.minX + 32, midY: sr.midY, maxW: sr.width - 44) }
        accent.setFill(); NSRect(x: cx, y: sr.minY + 8, width: 2, height: 18).fill()

        let y = pad + headerH + 18
        let bf = NSFont.systemFont(ofSize: 12.5, weight: .semibold), lf = NSFont.systemFont(ofSize: 12.5)
        var sx = pad
        if search.isEmpty {
            sx += put("Workspace \(model.current ?? "?")", bf, secondary, x: sx, midY: y) + 6
            put("· \(local.count) window\(local.count == 1 ? "" : "s") · type to search all \(all.count)", lf, tertiary, x: sx, midY: y)
        } else {
            sx += put("All workspaces", bf, secondary, x: sx, midY: y) + 6
            put("· \(shown.count) of \(all.count) match", lf, tertiary, x: sx, midY: y)
        }
    }

    func drawList() {
        if shown.isEmpty {
            let msg = search.isEmpty ? "No windows on workspace \(model.current ?? "?") — type to search all \(all.count)" : "No window matches “\(search)”"
            put(msg, .systemFont(ofSize: 13), tertiary, x: pad + 4, midY: listTop + pickRowH / 2)
            return
        }
        for k in 0..<rows {
            let i = top + k
            guard i < shown.count else { break }
            let w = shown[i], r = rowRect(k)
            if sel == i {
                fill(r, 10, accent.withAlphaComponent(0.24))
                stroke(r.insetBy(dx: 0.75, dy: 0.75), 10, accent, 1.5)
            } else {
                fill(r, 10, NSColor(white: 1, alpha: 0.045))
            }
            drawIcon(w.win.bundle, NSRect(x: r.minX + 10, y: r.midY - 12, width: 24, height: 24))
            var right = r.maxX - 10
            let by = r.midY - 8.5
            if !search.isEmpty {
                let cur = w.ws == model.current
                right = badge(cur ? "● \(w.ws)" : w.ws, right: right, y: by, fg: cur ? green : NSColor(white: 1, alpha: 0.7),
                              bg: cur ? greenBG : NSColor(white: 1, alpha: 0.1), maxW: 140).minX - 6
            }
            if w.win.id == model.focused?.id {
                right = badge("focused", right: right, y: by, fg: accentText, bg: accent.withAlphaComponent(0.18), maxW: 80).minX - 6
            }
            let tx = r.minX + 44
            let aw = put(w.win.app, .systemFont(ofSize: 13, weight: .semibold), primary, x: tx, midY: r.midY, maxW: 200)
            let title = w.win.title == w.win.app ? "" : w.win.title
            if !title.isEmpty, right - 8 - (tx + aw + 10) > 20 {
                put(title, .systemFont(ofSize: 12.5), secondary, x: tx + aw + 10, midY: r.midY, maxW: right - 8 - (tx + aw + 10))
            }
        }
        if shown.count > rows {   // scroll indicator
            let h = CGFloat(rows) * pickRowH - 4
            let th = max(24, h * CGFloat(rows) / CGFloat(shown.count))
            let ty = listTop + (h - th) * CGFloat(top) / CGFloat(max(1, shown.count - rows))
            fill(NSRect(x: bounds.width - 9, y: ty, width: 3, height: th), 1.5, NSColor(white: 1, alpha: 0.25))
        }
    }

    func drawFooter() {
        let mid = bounds.height - 14 - footerH / 2
        let kf = NSFont.systemFont(ofSize: 11), lf = NSFont.systemFont(ofSize: 12)
        var x = pad
        for (k, label) in [("a–z", "search all"), ("↑ ↓", "move"), ("↵", "focus"), ("click", "focus"), ("esc", "cancel")] {
            let kw = ceil(NSAttributedString(string: k, attributes: attrs(kf, primary)).size().width)
            fill(NSRect(x: x, y: mid - 8, width: kw + 12, height: 16), 5, NSColor(white: 1, alpha: 0.12))
            put(k, kf, NSColor(white: 1, alpha: 0.8), x: x + 6, midY: mid)
            x += kw + 17
            x += put(label, lf, tertiary, x: x, midY: mid) + 20
        }
        let status = sel.map { "\($0 + 1) / \(shown.count)" } ?? ""
        let sw = ceil(NSAttributedString(string: status, attributes: attrs(lf, tertiary)).size().width)
        put(status, lf, tertiary, x: max(x, bounds.width - pad - sw), midY: mid, maxW: sw)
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

// MARK: - Replay: rename that keeps the layout
//
// `Workspaces replay OLD NEW [--monitor NAME] [--focus ID] [--ids 1,2,3] [--dry-run]` is what Enter in the
// rename panel hands off to (detached, so the panel can exit at once; synchronous aerospace calls while the
// panel lives would stall AeroSpace). It reads the exact tree of OLD with the patched `aerospace dump-tree`,
// moves the windows to NEW in depth-first order, rebuilds the nesting with join-with/move, restores
// layouts, sizes and focus order, and pins NEW to the monitor OLD was on. Without dump-tree (stock
// AeroSpace) it falls back to the plain move of earlier versions.
// Test hooks that need no AeroSpace: `replay --plan dump.json NEW` and `replay --plan-sizes old.json cur.json`.

final class DNode {
    let isWindow: Bool
    var id = 0
    var layout = "tiles", orientation = "h"
    var weight: Double?, permille: Int?
    var mru: [Int] = []
    var children: [DNode] = []
    var fullscreen = false
    init(isWindow: Bool) { self.isWindow = isWindow }
    var leaves: [Int] { isWindow ? [id] : children.flatMap { $0.leaves } }
    var kind: String { "\(orientation)_\(layout)" }
    /// Compact structural signature, for example h_tiles[1,v_accordion[2,3],4].
    var sig: String { isWindow ? String(id) : kind + "[" + children.map { $0.sig }.joined(separator: ",") + "]" }
}

struct Dump {
    var workspace = ""
    var monitorId: Int?
    var monitorName = ""
    var root: DNode?
    var floating: [Int] = [], macosFullscreen: [Int] = [], hidden: [Int] = []
}

func parseNode(_ o: [String: Any]) -> DNode? {
    let type = o["type"] as? String
    let n = DNode(isWindow: type == "window")
    if let w = o["weight"] as? NSNumber { n.weight = w.doubleValue }
    if let p = o["weightPermille"] as? NSNumber { n.permille = p.intValue }
    if n.isWindow {
        guard let id = (o["windowId"] as? NSNumber)?.intValue else { return nil }
        n.id = id
        n.fullscreen = (o["isFullscreen"] as? Bool) ?? false
    } else {
        guard type == "container" else { return nil }
        n.layout = o["layout"] as? String ?? "tiles"
        n.orientation = o["orientation"] as? String ?? "h"
        n.mru = (o["mruChildIndices"] as? [NSNumber])?.map { $0.intValue } ?? []
        for c in (o["children"] as? [[String: Any]]) ?? [] {
            guard let k = parseNode(c) else { return nil }
            n.children.append(k)
        }
    }
    return n
}

func parseDump(_ data: Data) -> Dump? {
    guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
    var d = Dump()
    d.workspace = o["workspace"] as? String ?? ""
    if let m = o["monitor"] as? [String: Any] {
        d.monitorId = (m["monitorId"] as? NSNumber)?.intValue
        d.monitorName = m["name"] as? String ?? ""
    }
    if let t = o["tiling"] as? [String: Any] {
        guard let r = parseNode(t) else { return nil }
        d.root = r
    }
    func ids(_ k: String) -> [Int] { ((o[k] as? [[String: Any]]) ?? []).compactMap { ($0["windowId"] as? NSNumber)?.intValue } }
    d.floating = ids("floating"); d.macosFullscreen = ids("macosFullscreen"); d.hidden = ids("macosHiddenApps")
    return d
}

struct ReplayPlan {
    var moves: [[String]] = []       // every window to NEW (tiling ones depth-first, then the rest)
    var structure: [[String]] = []   // root layout, nesting, layouts, focus order, fullscreen
}

func opposite(_ o: String) -> String { o == "h" ? "v" : "h" }

/// Nested containers are built top-down. After the depth-first move, the leaves of a container are
/// consecutive flat children of its parent: `join-with` pairs the first two (the new container gets
/// the opposite orientation of the parent, as in a normalized tree), `move` pulls the rest in,
/// then the container is rebuilt the same way inside itself.
func planNesting(_ node: DNode, _ cmds: inout [[String]]) {
    let fwd = node.orientation == "h" ? "right" : "down"
    let back = node.orientation == "h" ? "left" : "up"
    for child in node.children where !child.isWindow {
        let l = child.leaves
        guard l.count >= 2 else { continue }
        cmds.append(["join-with", "--window-id", String(l[0]), fwd])
        if l.count > 2 {
            cmds.append(["focus", "--window-id", String(l[1])])   // the pulled-in window lands after the most recent child
            for k in 2..<l.count { cmds.append(["move", "--window-id", String(l[k]), back]) }
        }
        if child.orientation != opposite(node.orientation) {
            cmds.append(["layout", "--window-id", String(l[0]), child.kind])
        } else if child.layout == "accordion" {
            cmds.append(["layout", "--window-id", String(l[0]), "accordion"])
        }
        planNesting(child, &cmds)
    }
}

/// Leaves in the order that, focused one after the other, reproduces the most-recently-used order
/// of every container (least recent child subtree first).
func mruSequence(_ n: DNode) -> [Int] {
    if n.isWindow { return [n.id] }
    var order = n.mru.filter { $0 >= 0 && $0 < n.children.count }
    for i in n.children.indices where !order.contains(i) { order.append(i) }
    return order.reversed().flatMap { mruSequence(n.children[$0]) }
}

func fullscreenIds(_ n: DNode) -> [Int] {
    n.isWindow ? (n.fullscreen ? [n.id] : []) : n.children.flatMap { fullscreenIds($0) }
}

func planReplay(_ d: Dump, new: String, extraIds: [Int]) -> ReplayPlan {
    var p = ReplayPlan()
    var seen = Set<Int>()
    var order: [Int] = []
    for id in (d.root?.leaves ?? []) + d.floating + d.macosFullscreen + d.hidden + extraIds where seen.insert(id).inserted { order.append(id) }
    p.moves = order.map { ["move-node-to-workspace", "--window-id", String($0), new] }
    if let root = d.root {
        p.structure.append(["layout", "--workspace", new, "--root", root.kind])
        planNesting(root, &p.structure)
        for id in mruSequence(root) { p.structure.append(["focus", "--window-id", String(id)]) }
        for id in fullscreenIds(root) { p.structure.append(["fullscreen", "on", "--window-id", String(id)]) }
    }
    return p
}

/// Number of container levels below the root (0 when the root holds only windows).
func containerDepth(_ n: DNode) -> Int { n.isWindow ? -1 : 1 + (n.children.map { containerDepth($0) }.max() ?? -1) }

/// Size commands for the containers at one `depth` (root = 0) that turn the weights of `cur` (the rebuilt
/// workspace) into the shares of `old`. One level per call: the weights of the inner containers are only
/// meaningful (pixels) after the outer levels have been resized and AeroSpace has laid the tree out again.
func planSizes(old: DNode, cur: DNode, depth: Int) -> [[String]] {
    var cmds: [[String]] = []
    func walk(_ o: DNode, _ c: DNode, _ level: Int) {
        guard !o.isWindow, !c.isWindow, o.children.count == c.children.count, level <= depth else { return }
        let n = o.children.count
        if level == depth, o.layout == "tiles", n >= 2 {
            let pOld = o.children.map { $0.permille }, pCur = c.children.map { $0.permille }, wCur = c.children.map { $0.weight }
            if !pOld.contains(where: { $0 == nil }), !wCur.contains(where: { $0 == nil }), !pCur.contains(where: { $0 == nil }) {
                let differs = zip(pOld, pCur).contains { abs($0!  - $1!) > 3 }
                // The window whose resize hits this very child: the child itself, or a window directly inside it.
                // For a container child any window inside works as long as every container on the way down is
                // an accordion or runs the other way (resize climbs to the first tiles parent that has the
                // asked orientation, so a tiles container along `o` in between would catch the resize).
                func usable(_ k: DNode) -> Bool { k.layout == "accordion" || k.orientation != o.orientation }
                func handle(_ c: DNode) -> Int? {
                    if let w = c.children.first(where: { $0.isWindow }) { return w.id }
                    for k in c.children where usable(k) { if let h = handle(k) { return h } }
                    return nil
                }
                let handles: [Int?] = o.children.map { k in k.isWindow ? k.id : (usable(k) ? handle(k) : nil) }
                let lacking = handles.indices.filter { handles[$0] == nil }
                if differs, lacking.count <= 1 {
                    let free = lacking.first ?? n - 1
                    // `resize +d` adds d to the child and takes d/(n-1) from every sibling, whatever the order,
                    // so with the `free` child left alone each other child needs d = (n-1)(e - e_free)/n,
                    // where e is how far its weight is from the wanted share.
                    let cw = wCur.map { $0! }
                    let sum = cw.reduce(0, +)
                    let psum = Double(pOld.map { $0! }.reduce(0, +))
                    let e = (0..<n).map { Double(pOld[$0]!) / psum * sum - cw[$0] }
                    let dim = o.orientation == "h" ? "width" : "height"
                    for i in 0..<n where i != free {
                        let d = Int((Double(n - 1) * (e[i] - e[free]) / Double(n)).rounded())
                        if d != 0 { cmds.append(["resize", "--window-id", String(handles[i]!), dim, d > 0 ? "+\(d)" : "\(d)"]) }
                    }
                }
            }
        }
        for i in 0..<n { walk(o.children[i], c.children[i], level + 1) }
    }
    walk(old, cur, 0)
    return cmds
}

/// A word of AeroSpace's shell syntax, or nil when the text cannot be quoted (it holds both quote kinds).
func evalWord(_ s: String) -> String? {
    if !s.isEmpty, s.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "_.+-".contains($0)) }) { return s }
    if !s.contains("'") { return "'\(s)'" }
    if !s.contains("\"") { return "\"\(s)\"" }
    return nil
}

/// One `aerospace eval` for the whole list: a single round trip and a single refresh instead of one per command.
func runBatch(_ cmds: [[String]], _ label: String) {
    guard !cmds.isEmpty else { return }
    var parts: [String] = []
    for c in cmds {
        let words = c.compactMap(evalWord)
        if words.count != c.count {
            log("replay: \(label): a name cannot be quoted for eval, running \(cmds.count) command(s) one by one")
            for c in cmds { aerospaceRun(c) }
            return
        }
        parts.append(words.joined(separator: " "))
    }
    log("replay: \(label): \(cmds.count) command(s)")
    aerospaceRun(["eval", "--", parts.joined(separator: "; ")])
}

func monitorId(named name: String) -> String? {
    guard !name.isEmpty else { return nil }
    let out = String(decoding: aerospace(["list-monitors", "--format", "%{monitor-id}|%{monitor-name}"]), as: UTF8.self)
    for line in out.split(separator: "\n") {
        let p = line.split(separator: "|", maxSplits: 1).map(String.init)
        if p.count == 2 && p[1] == name { return p[0] }
    }
    return nil
}

func readFile(_ path: String) -> Data { (try? Data(contentsOf: URL(fileURLWithPath: path))) ?? Data() }

func printPlan(_ p: ReplayPlan) {
    print("# moves"); p.moves.forEach { print($0.joined(separator: " ")) }
    print("# structure"); p.structure.forEach { print($0.joined(separator: " ")) }
}

func runReplay(_ a: [String]) -> Never {
    func opt(_ f: String) -> String? { a.firstIndex(of: f).flatMap { $0 + 1 < a.count ? a[$0 + 1] : nil } }
    // Offline test hooks.
    if a.first == "--plan", a.count >= 3 {
        guard let d = parseDump(readFile(a[1])) else { print("cannot parse \(a[1])"); exit(1) }
        printPlan(planReplay(d, new: a[2], extraIds: [])); exit(0)
    }
    if a.first == "--plan-sizes", a.count >= 4 {
        guard let o = parseDump(readFile(a[1]))?.root, let c = parseDump(readFile(a[2]))?.root, let depth = Int(a[3]) else { print("cannot parse dumps"); exit(1) }
        print(containerDepth(o))
        planSizes(old: o, cur: c, depth: depth).forEach { print($0.joined(separator: " ")) }; exit(0)
    }
    guard a.count >= 2 else { FileHandle.standardError.write(Data("usage: Workspaces replay OLD NEW [--monitor NAME] [--focus ID] [--ids 1,2,3] [--dry-run]\n".utf8)); exit(2) }
    let old = a[0], new = a[1]
    let monitorName = opt("--monitor") ?? "", focusId = opt("--focus") ?? ""
    let ids = (opt("--ids") ?? "").split(separator: ",").compactMap { Int($0) }
    let dry = a.contains("--dry-run")
    log("replay \(old) -> \(new): \(ids.count) window(s), monitor '\(monitorName)', focus '\(focusId)'\(dry ? ", dry run" : "")")

    let (st, data) = aerospaceRun(["dump-tree", "--workspace", old])
    guard st == 0, let dump = parseDump(data), let root = dump.root else {
        log("replay: dump-tree unavailable (exit \(st)); moving the windows without the layout")
        if dry { print("dump-tree unavailable"); exit(1) }
        aerospaceRun(["workspace", new])
        for id in ids { aerospaceRun(["move-node-to-workspace", "--window-id", String(id), new]) }
        if let m = monitorId(named: monitorName) { aerospaceRun(["move-workspace-to-monitor", "--workspace", new, m]) }
        aerospaceRun(["workspace", new])
        if !focusId.isEmpty { aerospaceRun(["focus", "--window-id", focusId]) }
        exit(0)
    }
    let plan = planReplay(dump, new: new, extraIds: ids)
    log("replay: tree \(root.sig)")
    if dry { printPlan(plan); exit(0) }

    aerospaceRun(["workspace", new])
    if let m = dump.monitorId.map(String.init) ?? monitorId(named: monitorName) {
        aerospaceRun(["move-workspace-to-monitor", "--workspace", new, m])   // `workspace NEW` may create it on another monitor
        aerospaceRun(["workspace", new])
    }
    runBatch(plan.moves, "move")
    runBatch(plan.structure, "structure")

    // Sizes, one container level at a time (outermost first), each time from the weights AeroSpace
    // computed for the rebuilt tree.
    for level in 0...max(0, containerDepth(root)) {
        var cur: DNode?
        for _ in 0..<5 {
            usleep(150_000)
            let (s2, d2) = aerospaceRun(["dump-tree", "--workspace", new])
            if s2 == 0, let r = parseDump(d2)?.root { cur = r; if r.children.allSatisfy({ $0.weight != nil }) { break } }
        }
        guard let c = cur, c.sig == root.sig else {
            log("replay: rebuilt tree differs or cannot be read, sizes skipped. wanted \(root.sig) got \(cur?.sig ?? "-")")
            break
        }
        runBatch(planSizes(old: root, cur: c, depth: level), "sizes level \(level)")
    }
    aerospaceRun(["workspace", new])
    if !focusId.isEmpty { aerospaceRun(["focus", "--window-id", focusId]) }
    if let r = parseDump(aerospaceRun(["dump-tree", "--workspace", new]).out)?.root {
        log(r.sig == root.sig ? "replay: verified, tree matches" : "replay: MISMATCH wanted \(root.sig) got \(r.sig)")
    }
    exit(0)
}

// MARK: - Main

let args = Array(CommandLine.arguments.dropFirst())
if args.first == "replay" { runReplay(Array(args.dropFirst())) }   // headless: never touches NSApplication
let sendMode = args.contains("send"), renameMode = args.contains("rename"), windowsMode = args.contains("windows")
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
let picker = windowsMode ? WindowPicker(model: model, area: screen.visibleFrame.size) : nil
let overview = renameMode || windowsMode ? nil : Overview(model: model, send: sendMode, area: screen.visibleFrame.size)
let renamer = renameMode && !windowsMode ? RenameView(model: model) : nil
let view: NSView = picker ?? overview ?? renamer!

if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
    _ = NSApplication.shared
    overview?.snapshotBackground = true
    renamer?.snapshotBackground = true
    picker?.snapshotBackground = true
    for a in args where a.hasPrefix("type=") { overview?.insert(String(a.dropFirst(5))); picker?.insert(String(a.dropFirst(5))); renamer?.insert(String(a.dropFirst(5))) }
    if args.contains("enter"), let r = renamer { r.message = r.problem().map { $0.isEmpty ? "(unchanged: would just close)" : $0 } ?? "(valid: would rename)"; print("rename check: \(r.message!)") }
    let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
    view.cacheDisplay(in: view.bounds, to: rep)
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[i + 1]))
    print("snapshot \(Int(view.bounds.width))x\(Int(view.bounds.height)) cols=\(overview?.cols ?? 0) rowsPerCard=\(overview?.rowsPerCard ?? 0) screen=\(screen.localizedName) \(Int(screen.visibleFrame.width))x\(Int(screen.visibleFrame.height))")
    if let pk = picker {
        print("picker: current=\(model.current ?? "-") focused=\(model.focused.map { String($0.id) } ?? "-") local=\(pk.local.count) all=\(pk.all.count) shown=\(pk.shown.count) rows=\(pk.rows)")
        for w in pk.shown.prefix(15) { print("  \(w.win.id)\t\(w.ws)\t\(w.win.app) — \(w.win.title.prefix(50))") }
    }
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
