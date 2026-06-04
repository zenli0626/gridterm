// GridTerm — a menu-bar tiler for Terminal.app
//
// Snaps the frontmost Terminal windows into a perfect 2×2 / 3×3 / 4×4 grid on the
// primary screen, labels each zone in its title bar ("Z3 · art-UI"), and flashes a
// translucent overlay showing the zone map. Global hotkeys: ⌃⌥4 / ⌃⌥9 / ⌃⌥G.
//
// Build with ./build.sh  →  GridTerm.app

import AppKit
import Carbon.HIToolbox

// MARK: - Geometry

/// A grid cell, in both Cocoa coords (overlay windows, origin = bottom-left of the
/// primary screen) and Terminal AppleScript `bounds` coords.
///
/// Terminal's `set bounds` measures Y from the TOP of the whole multi-display
/// desktop (the union bounding box), not from the primary screen's top. When a
/// display sits above the primary, the two disagree by that display's height —
/// which is why a single-screen `primaryHeight − y` flip pushed every window onto
/// the upper monitor. The correct, arrangement-independent transform is
/// `y_set = unionTop − cocoaY`, where unionTop = max(frame.maxY) over all screens.
struct Cell {
    let cocoa: NSRect
    let asBounds: (left: Int, top: Int, right: Int, bottom: Int)
}

/// The screen under the mouse, so tiling lands where you're looking (falls back
/// to the focused / primary screen).
func targetScreen() -> NSScreen {
    let mouse = NSEvent.mouseLocation
    return NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
        ?? NSScreen.main ?? NSScreen.screens.first!
}

func gridCells(rows: Int, cols: Int, on screen: NSScreen) -> [Cell] {
    let vis = screen.visibleFrame          // excludes menu bar + Dock (Cocoa, origin bottom-left)
    let unionTop = NSScreen.screens.map { $0.frame.maxY }.max() ?? screen.frame.maxY
    let cw = vis.width / CGFloat(cols)
    let ch = vis.height / CGFloat(rows)

    var cells: [Cell] = []
    for r in 0..<rows {
        for c in 0..<cols {
            let x = vis.minX + CGFloat(c) * cw
            let yBottom = vis.maxY - CGFloat(r + 1) * ch       // Cocoa bottom edge of cell
            let yTop = yBottom + ch                            // Cocoa top edge of cell
            let cocoa = NSRect(x: x, y: yBottom, width: cw, height: ch).insetBy(dx: 4, dy: 4)
            let bounds = (
                left:   Int(x.rounded()),
                top:    Int((unionTop - yTop).rounded()),
                right:  Int((x + cw).rounded()),
                bottom: Int((unionTop - yBottom).rounded())
            )
            cells.append(Cell(cocoa: cocoa, asBounds: bounds))
        }
    }
    return cells
}

// MARK: - AppleScript helpers

@discardableResult
func runAppleScript(_ source: String) -> NSAppleEventDescriptor? {
    var err: NSDictionary?
    let result = NSAppleScript(source: source)?.executeAndReturnError(&err)
    if let err = err { NSLog("GridTerm AppleScript error: \(err)") }
    return result
}

/// Front-to-back window ids of Terminal.app (frontmost first). Skips windows that
/// report `missing value` (closing / id-less windows show up as id 0).
func terminalWindowIDs() -> [Int] {
    guard let desc = runAppleScript("tell application \"Terminal\" to get id of every window"),
          desc.descriptorType == typeAEList, desc.numberOfItems > 0 else { return [] }
    var ids: [Int] = []
    for i in 1...desc.numberOfItems {
        guard let item = desc.atIndex(i) else { continue }
        let v = Int(item.int32Value)
        if v != 0 { ids.append(v) }
    }
    return ids
}

/// Whether this app is allowed to send Apple Events to Terminal. Passing
/// prompt = true triggers the macOS Automation consent dialog on first use.
/// Returns noErr when permitted.
func canControlTerminal(prompt: Bool) -> OSStatus {
    let target = NSAppleEventDescriptor(bundleIdentifier: "com.apple.Terminal")
    return OSStatus(AEDeterminePermissionToAutomateTarget(
        target.aeDesc, typeWildCard, typeWildCard, prompt))
}

// MARK: - Zone status

/// A terminal's live state, color-coded per Zen's convention:
/// green = working, orange = needs input, blue = done.
enum Status {
    case working, needInput, done

    var color: NSColor {
        switch self {
        case .working:   return NSColor(srgbRed: 0.20, green: 0.78, blue: 0.35, alpha: 1) // green
        case .needInput: return NSColor(srgbRed: 1.00, green: 0.62, blue: 0.04, alpha: 1) // orange
        case .done:      return NSColor(srgbRed: 0.04, green: 0.52, blue: 1.00, alpha: 1) // blue
        }
    }
    var emoji: String {
        switch self {
        case .working: return "🟢"; case .needInput: return "🟠"; case .done: return "🔵"
        }
    }
    var word: String {
        switch self {
        case .working: return "working"; case .needInput: return "needs input"; case .done: return "done"
        }
    }
}

/// Detects a Terminal window's status from its foreground process + visible text.
/// Tuned for Claude Code sessions (the "esc to interrupt" spinner, permission
/// prompts), but `busy` makes it work for any long-running command too.
func windowStatus(id: Int) -> Status {
    // NOTE: reference `contents` inline with `get`, never via a stored tab
    // variable — `contents of <var>` collides with AppleScript's built-in
    // dereference operator and returns the tab object instead of the text.
    let sep = "\u{1}"
    let script = """
    tell application "Terminal"
        return (busy of selected tab of window id \(id) as string) & "\(sep)" & (get contents of selected tab of window id \(id))
    end tell
    """
    guard let s = runAppleScript(script)?.stringValue else { return .done }
    let parts = s.components(separatedBy: sep)
    let busy = parts.first == "true"
    let body = (parts.count > 1 ? parts[1] : "").lowercased()

    // A blocking prompt wins — Claude pauses its spinner while it waits on you.
    let inputNeedles = ["do you want", "❯ 1", "1. yes", "(y/n)", "[y/n]",
                        "allow this", "approve", "would you like to proceed"]
    if inputNeedles.contains(where: { body.contains($0) }) { return .needInput }
    if body.contains("esc to interrupt") || busy { return .working }
    return .done
}

// MARK: - App controller

final class AppController: NSObject {
    static let shared = AppController()

    private var statusItem: NSStatusItem!
    private var overlayWindows: [NSWindow] = []
    private var editorWindow: NSWindow?
    private var lastGrid = (rows: 3, cols: 3)
    private var hotKeyRefs: [EventHotKeyRef?] = []

    // The most recent tile, so status refreshes know which window sits in which cell.
    private var lastCells: [Cell] = []
    private var zoneWindowIDs: [Int] = []
    private var liveTimer: Timer?
    private var liveItem: NSMenuItem!

    /// Up to 16 zone names, persisted. labels[i] belongs to zone Z(i+1).
    private var labels: [String] = {
        let stored = UserDefaults.standard.stringArray(forKey: "zoneLabels") ?? []
        return (0..<16).map { i in i < stored.count ? stored[i] : "" }
    }()

    private func saveLabels() {
        UserDefaults.standard.set(labels, forKey: "zoneLabels")
    }

    // MARK: Setup

    func start() {
        setupStatusItem()
        registerHotKeys()
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let img = NSImage(systemSymbolName: "square.grid.3x3.fill", accessibilityDescription: "GridTerm") {
            statusItem.button?.image = img
        } else {
            statusItem.button?.title = "▦"
        }

        let menu = NSMenu()
        menu.addItem(makeItem("Tile 2×2", key: "4", action: #selector(tile2x2)))
        menu.addItem(makeItem("Tile 3×3", key: "9", action: #selector(tile3x3)))
        menu.addItem(makeItem("Tile 4×4", key: "g", action: #selector(tile4x4)))
        menu.addItem(.separator())
        menu.addItem(makeItem("Re-tile last", key: "", action: #selector(retileLast)))
        menu.addItem(makeItem("Refresh status", key: "s", action: #selector(refreshStatus)))
        liveItem = makeItem("Live status overlay", key: "", action: #selector(toggleLive))
        menu.addItem(liveItem)
        menu.addItem(makeItem("Label zones…", key: "", action: #selector(openLabelEditor)))
        menu.addItem(.separator())

        // Legend so the colors are self-documenting.
        let legend = NSMenuItem(title: "🟢 working   🟠 needs input   🔵 done", action: nil, keyEquivalent: "")
        legend.isEnabled = false
        menu.addItem(legend)
        menu.addItem(.separator())

        menu.addItem(makeItem("Quit GridTerm", key: "q", action: #selector(quit)))
        statusItem.menu = menu
    }

    private func makeItem(_ title: String, key: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        if !key.isEmpty && key != "q" {
            item.keyEquivalentModifierMask = [.control, .option]
        }
        return item
    }

    // MARK: Menu / hotkey actions

    @objc private func tile2x2() { tile(rows: 2, cols: 2) }
    @objc private func tile3x3() { tile(rows: 3, cols: 3) }
    @objc private func tile4x4() { tile(rows: 4, cols: 4) }
    @objc private func retileLast() { tile(rows: lastGrid.rows, cols: lastGrid.cols) }
    @objc private func quit() { NSApp.terminate(nil) }

    func handleHotKey(_ id: UInt32) {
        switch id {
        case 1: tile2x2()
        case 2: tile3x3()
        case 3: tile4x4()
        case 4: refreshStatus()
        default: break
        }
    }

    // MARK: Tiling

    private func tile(rows: Int, cols: Int) {
        lastGrid = (rows, cols)

        // Gate on Automation permission so a denial is visible, not silent.
        let perm = canControlTerminal(prompt: true)
        if perm != noErr {
            showPermissionAlert(code: perm)
            return
        }

        let cells = gridCells(rows: rows, cols: cols, on: targetScreen())
        let ids = terminalWindowIDs()
        let n = min(ids.count, cells.count)

        lastCells = cells
        zoneWindowIDs = Array(ids.prefix(n))

        var statuses: [Status?] = Array(repeating: nil, count: cells.count)
        for i in 0..<n {
            let st = windowStatus(id: ids[i])      // read state before moving
            statuses[i] = st
            let b = cells[i].asBounds
            let title = "\(st.emoji) \(zoneTitle(i))"
            let script = """
            tell application "Terminal"
                try
                    set bounds of window id \(ids[i]) to {\(b.left), \(b.top), \(b.right), \(b.bottom)}
                end try
                try
                    set custom title of selected tab of window id \(ids[i]) to "\(escape(title))"
                end try
            end tell
            """
            runAppleScript(script)
        }

        showOverlay(cells: cells, statuses: statuses, persist: liveTimer != nil)
    }

    // MARK: Status overlay

    @objc private func refreshStatus() { renderStatus(persist: liveTimer != nil) }

    /// Re-reads the status of every window in the last tile, recolors the overlay,
    /// and updates each title-bar emoji — without moving anything.
    private func renderStatus(persist: Bool) {
        guard !lastCells.isEmpty else { return }
        guard canControlTerminal(prompt: true) == noErr else { return }

        var statuses: [Status?] = Array(repeating: nil, count: lastCells.count)
        for (i, wid) in zoneWindowIDs.enumerated() where i < lastCells.count {
            let st = windowStatus(id: wid)
            statuses[i] = st
            let title = "\(st.emoji) \(zoneTitle(i))"
            runAppleScript("""
            tell application "Terminal"
                try
                    set custom title of selected tab of window id \(wid) to "\(escape(title))"
                end try
            end tell
            """)
        }
        showOverlay(cells: lastCells, statuses: statuses, persist: persist)
    }

    @objc private func toggleLive() {
        if liveTimer == nil {
            liveItem.state = .on
            renderStatus(persist: true)
            let t = Timer(timeInterval: 3.0, repeats: true) { [weak self] _ in
                self?.renderStatus(persist: true)
            }
            RunLoop.main.add(t, forMode: .common)
            liveTimer = t
        } else {
            liveTimer?.invalidate()
            liveTimer = nil
            liveItem.state = .off
            hideOverlay()
        }
    }

    private func showPermissionAlert(code: OSStatus) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "GridTerm can’t control Terminal yet"
        alert.informativeText = """
        macOS hasn’t granted GridTerm permission to automate Terminal (code \(code)).

        Open System Settings → Privacy & Security → Automation, then enable
        “Terminal” under GridTerm. Click a Tile action again afterwards.
        """
        alert.addButton(withTitle: "Open Automation Settings")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!
            NSWorkspace.shared.open(url)
        }
    }

    private func zoneTitle(_ i: Int) -> String {
        let name = i < labels.count ? labels[i] : ""
        return name.isEmpty ? "Z\(i + 1)" : "Z\(i + 1) · \(name)"
    }

    private func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
         .replacingOccurrences(of: "\"", with: "\\\"")
    }

    // MARK: Overlay

    /// Shows the zone overlay, each cell tinted by its status. `persist = true`
    /// (live mode) keeps it up and updates existing windows in place to avoid
    /// flicker; `persist = false` flashes it for ~1.6s then fades.
    private func showOverlay(cells: [Cell], statuses: [Status?], persist: Bool) {
        // Live refresh: update the existing overlay rather than rebuild it.
        if persist, overlayWindows.count == cells.count {
            for (i, w) in overlayWindows.enumerated() {
                w.setFrame(cells[i].cocoa, display: false)
                (w.contentView as? OverlayView)?.update(status: i < statuses.count ? statuses[i] : nil)
                w.alphaValue = 1
            }
            return
        }

        overlayWindows.forEach { $0.orderOut(nil) }
        overlayWindows.removeAll()

        for (i, cell) in cells.enumerated() {
            let view = OverlayView(zone: i + 1,
                                   name: i < labels.count ? labels[i] : "",
                                   status: i < statuses.count ? statuses[i] : nil)
            let w = NSWindow(contentRect: cell.cocoa, styleMask: .borderless,
                             backing: .buffered, defer: false)
            w.isOpaque = false
            w.backgroundColor = .clear
            w.level = .screenSaver
            w.ignoresMouseEvents = true
            w.hasShadow = false
            w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
            w.contentView = view
            w.alphaValue = persist ? 1 : 0
            w.orderFrontRegardless()
            overlayWindows.append(w)

            if !persist {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.12
                    w.animator().alphaValue = 1
                }
            }
        }

        guard !persist else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            guard let self = self, self.liveTimer == nil else { return }
            self.hideOverlay()
        }
    }

    private func hideOverlay() {
        for w in overlayWindows {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.45
                w.animator().alphaValue = 0
            }, completionHandler: { w.orderOut(nil) })
        }
        overlayWindows.removeAll()
    }

    // MARK: Label editor

    @objc private func openLabelEditor() {
        let (rows, cols) = lastGrid
        let n = rows * cols

        let rowH: CGFloat = 30, pad: CGFloat = 16, width: CGFloat = 320
        let height = CGFloat(n) * rowH + pad * 2 + 44
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                           styleMask: [.titled, .closable], backing: .buffered, defer: false)
        win.title = "Label \(rows)×\(cols) zones"
        win.center()
        win.isReleasedWhenClosed = false

        let content = NSView(frame: win.contentLayoutRect)
        var fields: [NSTextField] = []
        for i in 0..<n {
            let y = height - pad - rowH * CGFloat(i + 1)
            let tag = NSTextField(labelWithString: "Z\(i + 1)")
            tag.frame = NSRect(x: pad, y: y, width: 34, height: 22)
            tag.alignment = .right
            content.addSubview(tag)

            let tf = NSTextField(frame: NSRect(x: pad + 42, y: y, width: width - pad * 2 - 42, height: 24))
            tf.stringValue = i < labels.count ? labels[i] : ""
            tf.placeholderString = "zone \(i + 1) label"
            tf.tag = i
            content.addSubview(tf)
            fields.append(tf)
        }

        let save = NSButton(title: "Save & re-tile", target: self, action: #selector(saveLabels(_:)))
        save.frame = NSRect(x: width - pad - 140, y: pad, width: 140, height: 28)
        save.bezelStyle = .rounded
        save.keyEquivalent = "\r"
        content.addSubview(save)

        win.contentView = content
        editorFields = fields
        editorWindow = win
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    private var editorFields: [NSTextField] = []

    @objc private func saveLabels(_ sender: NSButton) {
        for tf in editorFields where tf.tag < labels.count {
            labels[tf.tag] = tf.stringValue.trimmingCharacters(in: .whitespaces)
        }
        saveLabels()
        editorWindow?.close()
        tile(rows: lastGrid.rows, cols: lastGrid.cols)   // apply new titles immediately
    }

    // MARK: Hotkeys

    private func registerHotKeys() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: OSType(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), hotKeyCallback, 1, &spec, nil, nil)

        let mods = UInt32(controlKey | optionKey)
        register(id: 1, keyCode: UInt32(kVK_ANSI_4), mods: mods)
        register(id: 2, keyCode: UInt32(kVK_ANSI_9), mods: mods)
        register(id: 3, keyCode: UInt32(kVK_ANSI_G), mods: mods)
        register(id: 4, keyCode: UInt32(kVK_ANSI_S), mods: mods)
    }

    private func register(id: UInt32, keyCode: UInt32, mods: UInt32) {
        var ref: EventHotKeyRef?
        let hkID = EventHotKeyID(signature: OSType(0x4754524D /* 'GTRM' */), id: id)
        RegisterEventHotKey(keyCode, mods, hkID, GetApplicationEventTarget(), 0, &ref)
        hotKeyRefs.append(ref)
    }
}

/// Top-level C callback (no captures) for Carbon hotkeys.
private func hotKeyCallback(_ next: EventHandlerCallRef?, _ event: EventRef?, _ ud: UnsafeMutableRawPointer?) -> OSStatus {
    var hkID = EventHotKeyID()
    GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                      nil, MemoryLayout<EventHotKeyID>.size, nil, &hkID)
    let id = hkID.id
    DispatchQueue.main.async { AppController.shared.handleHotKey(id) }
    return noErr
}

// MARK: - Overlay view

final class OverlayView: NSView {
    private let zone: Int
    private let name: String
    private var status: Status?

    init(zone: Int, name: String, status: Status?) {
        self.zone = zone
        self.name = name
        self.status = status
        super.init(frame: .zero)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Recolor in place (used by live refresh).
    func update(status: Status?) {
        self.status = status
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 2, dy: 2)
        let path = NSBezierPath(roundedRect: r, xRadius: 14, yRadius: 14)

        // Tint the cell by status; empty cells stay neutral dark.
        let base = status?.color ?? NSColor(calibratedRed: 0.12, green: 0.12, blue: 0.16, alpha: 1)
        base.withAlphaComponent(status == nil ? 0.72 : 0.82).setFill()
        path.fill()
        NSColor(calibratedWhite: 1, alpha: 0.30).setStroke()
        path.lineWidth = 2
        path.stroke()

        let zStr = "Z\(zone)" as NSString
        let zAttr: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: min(bounds.height * 0.26, 64), weight: .bold),
            .foregroundColor: NSColor.white
        ]
        let zSize = zStr.size(withAttributes: zAttr)
        let nameH: CGFloat = name.isEmpty ? 0 : 24
        let statusH: CGFloat = status == nil ? 0 : 22
        let zOrigin = NSPoint(x: (bounds.width - zSize.width) / 2,
                              y: (bounds.height - zSize.height + nameH + statusH) / 2)
        zStr.draw(at: zOrigin, withAttributes: zAttr)

        if !name.isEmpty {
            let nStr = name as NSString
            let nAttr: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 16, weight: .semibold),
                .foregroundColor: NSColor(calibratedWhite: 1, alpha: 0.92)
            ]
            let nSize = nStr.size(withAttributes: nAttr)
            nStr.draw(at: NSPoint(x: (bounds.width - nSize.width) / 2, y: zOrigin.y - nameH),
                      withAttributes: nAttr)
        }

        if let status = status {
            let sStr = status.word as NSString
            let sAttr: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                .foregroundColor: NSColor(calibratedWhite: 1, alpha: 0.85)
            ]
            let sSize = sStr.size(withAttributes: sAttr)
            sStr.draw(at: NSPoint(x: (bounds.width - sSize.width) / 2, y: zOrigin.y - nameH - statusH),
                      withAttributes: sAttr)
        }
    }
}

// MARK: - Entry

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
AppController.shared.start()
app.run()
