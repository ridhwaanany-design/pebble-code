import AppKit
import QuartzCore

/// Test hook: drives the IDE through distributed notifications so it can be exercised and screenshotted
/// from a script. Only active when launched with PEBBLECODE_AUTOMATION=1.
///   post "dev.pebblecode.automation" with object "action|argument"
@MainActor
enum Automation {
    static func install() {
        guard ProcessInfo.processInfo.environment["PEBBLECODE_AUTOMATION"] == "1" else { return }
        // Each instance can listen on its own channel, so a test copy never receives commands meant for another.
        let channel = ProcessInfo.processInfo.environment["PEBBLECODE_AUTOMATION_CHANNEL"].map { "dev.pebblecode.automation." + $0 }
            ?? "dev.pebblecode.automation"
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name(channel), object: nil, queue: .main) { note in
            guard let raw = note.object as? String else { return }
            MainActor.assumeIsolated { handle(raw) }
        }
    }

    private static var ws: Workspace { .shared }

    private static func handle(_ raw: String) {
        let parts = raw.split(separator: "|", maxSplits: 1).map(String.init)
        let action = parts[0]
        let arg = parts.count > 1 ? parts[1] : ""
        // The editor window, not e.g. the documentation window that macOS restored on launch.
        let window = NSApp.windows.first { $0.isVisible && $0.canBecomeMain && focusedEditor($0) != nil }
            ?? NSApp.windows.first { $0.isVisible && $0.canBecomeMain }
        switch action {
        case "time":
            // time|<action>|<arg>: runs the action, waits until the window has redrawn, and appends
            // "<action> <ms>" to $TMPDIR/pebblecode-timing.txt.
            let start = CACurrentMediaTime()
            handle(arg)
            DispatchQueue.main.async {
                DispatchQueue.main.async {
                    window?.contentView?.layoutSubtreeIfNeeded()
                    window?.displayIfNeeded()
                    let ms = (CACurrentMediaTime() - start) * 1000
                    let line = String(format: "%@ %.1f\n", arg, ms)
                    let url = FileManager.default.temporaryDirectory.appendingPathComponent("pebblecode-timing.txt")
                    if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close() }
                    else { try? line.write(to: url, atomically: true, encoding: .utf8) }
                }
            }
        case "open": ws.openProject(URL(fileURLWithPath: arg))
        case "close": Task { await ws.closeProject() }
        case "openfile": ws.open(URL(fileURLWithPath: arg))
        case "run": ws.run()
        case "build": ws.buildOnly()
        case "stop": ws.stop()
        case "live": ws.liveReload = arg == "on"
        case "breakpoint":
            let p = arg.split(separator: ":")
            if p.count == 2, let line = Int(p[1]) { ws.toggleBreakpoint(URL(fileURLWithPath: String(p[0])).canonical, line: line) }
        case "goto":
            let p = arg.split(separator: ":")
            if p.count == 2, let line = Int(p[1]) { ws.reveal(URL(fileURLWithPath: String(p[0])).canonical, line: line) }
        case "continue": ws.debugger.resume()
        case "pause": ws.debugger.pause()
        case "stepover": ws.debugger.stepOver()
        case "stepinto": ws.debugger.stepInto()
        case "stepout": ws.debugger.stepOut()
        case "frame": ws.debugger.selectFrame(Int(arg) ?? 0)
        case "expandvar":
            if let v = ws.debugger.variables.first(where: { $0.name == arg }) { v.isExpanded = true; ws.debugger.expand(v) }
        case "watch": ws.debugger.addWatch(arg)
        case "relaunch": ws.relaunch()
        case "button":
            let map: [String: VNCClient.Button] = ["back": .back, "up": .up, "select": .select, "down": .down]
            // Through the watch view, so the button on screen animates as if clicked.
            if map[arg] != nil { NotificationCenter.default.post(name: .pressWatchButton, object: arg) }
        case "panel":
            switch arg {
            case "debug-on": ws.showDebugArea = true
            case "debug-off": ws.showDebugArea = false
            case "inspector-on": ws.showInspector = true
            case "inspector-off": ws.showInspector = false
            case "nav-on": ws.showNavigator = true
            case "nav-off": ws.showNavigator = false
            default: break
            }
        case "theme":
            UserDefaults.standard.set(arg, forKey: "editorTheme")
            NSApp.appearance = arg == "light" ? NSAppearance(named: .aqua) : (arg == "dark" ? NSAppearance(named: .darkAqua) : nil)
        case "vim": UserDefaults.standard.set(arg == "on", forKey: "vimMode")
        case "keys": sendKeys(arg, to: window)
        case "menu":   // performs the menu item with this title
            func find(_ menu: NSMenu) -> (NSMenu, Int)? {
                for (i, item) in menu.items.enumerated() {
                    if item.title == arg { return (menu, i) }
                    if let sub = item.submenu, let hit = find(sub) { return hit }
                }
                return nil
            }
            if let main = NSApp.mainMenu, let (menu, i) = find(main) { menu.performActionForItem(at: i) }
        case "type": focusedEditor(window)?.insertText(arg, replacementRange: focusedEditor(window)!.selectedRange())
        case "hover":   // line:column (1-based), as if the pointer rested on that character
            let p = arg.split(separator: ":").compactMap { Int($0) }
            if p.count == 2, let tv = focusedEditor(window), tv.lineStarts.indices.contains(p[0] - 1) {
                let idx = tv.lineStarts[p[0] - 1] + p[1] - 1
                let ns = tv.string as NSString
                var s = idx, e = idx
                func isWord(_ c: unichar) -> Bool { (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 }
                while s > 0, isWord(ns.character(at: s - 1)) { s -= 1 }
                while e < ns.length, isWord(ns.character(at: e)) { e += 1 }
                if e > s { tv.hoverOver(NSRange(location: s, length: e - s)) }
            }
        case "geometry":   // writes the editor's layout to the timing log, for layout bugs
            if let tv = focusedEditor(window), let sv = tv.enclosingScrollView {
                let ruler = sv.verticalRulerView
                PerfLog.note("geometry scroll=\(sv.frame) clip=\(sv.contentView.frame) clipBounds=\(sv.contentView.bounds) insets=\(sv.contentInsets) auto=\(sv.automaticallyAdjustsContentInsets) ruler=\(ruler?.frame ?? .zero) rulerThickness=\(ruler?.ruleThickness ?? 0) tv=\(tv.frame) origin=\(tv.textContainerOrigin)", since: CACurrentMediaTime())
            }
        case "complete": focusedEditor(window)?.triggerCompletion(force: true)
        case "consolefilter": ws.consoleFilter = arg
        case "clearconsole": ws.clearConsole()
        case "docs": NotificationCenter.default.post(name: .openDocs, object: nil)
        case "docsymbol":
            if let sym = DocsStore.shared.symbols(named: arg).first(where: { $0.kind != "group" }) ?? DocsStore.shared.symbols(named: arg).first {
                DocsNavigator.shared.show(symbol: sym)
            }
            NotificationCenter.default.post(name: .openDocs, object: nil)
        case "quickhelp": NotificationCenter.default.post(name: .showQuickHelp, object: nil)
        case "newproject": NotificationCenter.default.post(name: .showNewProject, object: nil)
        case "create":   // template|name|parentDir
            let p = arg.split(separator: "|").map(String.init)
            if p.count == 3, let t = ProjectTemplate(rawValue: p[0]) {
                Task {
                    if case .success(let url) = await t.create(named: p[1], in: URL(fileURLWithPath: p[2])) { ws.openProject(url) }
                }
            }
        case "settings": NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
        case "resize":
            let n = arg.split(separator: ",").compactMap { Double($0) }
            if n.count == 4 { window?.setFrame(NSRect(x: n[0], y: n[1], width: n[2], height: n[3]), display: true, animate: false) }
        case "snapshot":
            // Renders the whole window (title bar and toolbar included) from its own view tree.
            guard let window, let frameView = window.contentView?.superview,
                  let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else { return }
            frameView.cacheDisplay(in: frameView.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: arg))
        case "resizewin":   // title-substring|x,y,w,h
            let p = arg.split(separator: "|").map(String.init)
            let n = p.count == 2 ? p[1].split(separator: ",").compactMap { Double($0) } : []
            if n.count == 4, let w = NSApp.windows.first(where: { $0.isVisible && $0.title.contains(p[0]) }) {
                w.setFrame(NSRect(x: n[0], y: n[1], width: n[2], height: n[3]), display: true, animate: false)
                w.makeKeyAndOrderFront(nil)
            }
        case "windowid":
            let ids = NSApp.windows.filter(\.isVisible).map { "\($0.windowNumber) \($0.title.isEmpty ? "-" : $0.title)" }
            try? ids.joined(separator: "\n").write(toFile: arg, atomically: true, encoding: .utf8)
        case "state":
            let s = """
            doc=\(ws.currentDocument?.name ?? "-") open=\(ws.openDocuments.map(\.name))
            phase=\(ws.phase) status=\(ws.statusText) debugger=\(ws.debugger.state) stop=\(ws.debugger.stopReason)
            location=\(ws.debugger.location.map { "\($0.file.lastPathComponent):\($0.line)" } ?? "-") frames=\(ws.debugger.frames.count) vars=\(ws.debugger.variables.map { "\($0.name)=\($0.value)" })
            vnc=\(ws.vnc.status) image=\(ws.vnc.image.map { "\($0.width)x\($0.height)" } ?? "-")
            stats live=\(ws.stats.isLive) cpu=\(ws.stats.cpuBusy) heap=\(ws.stats.heapUsed ?? -1)/\(ws.stats.heapSize ?? -1) peak=\(ws.stats.heapPeak ?? -1) redraws=\(ws.stats.redrawsPerMinute) hot=\(ws.stats.hotFunctions.map(\.name))
            diags=\(ws.allDiagnostics.map { "\($0.file.lastPathComponent):\($0.line) \($0.message)" })
            errors=\(ws.errorCount) warnings=\(ws.warningCount) console=\(ws.console.count) last=\(ws.console.suffix(6).map { "[\($0.source.rawValue)] \($0.text)" })
            """
            try? s.write(toFile: arg, atomically: true, encoding: .utf8)
        default:
            NSLog("Pebble Code automation: unknown action \(action)")
        }
    }

    private static func focusedEditor(_ window: NSWindow?) -> CodeTextView? {
        if let tv = window?.firstResponder as? CodeTextView { return tv }
        func find(_ v: NSView) -> CodeTextView? {
            if let tv = v as? CodeTextView, tv.window != nil, !tv.isHiddenOrHasHiddenAncestor { return tv }
            for s in v.subviews { if let f = find(s) { return f } }
            return nil
        }
        return window?.contentView.flatMap(find)
    }

    /// Feeds keys to the editor as real key events. Tokens: <Esc> <CR> <BS> <C-x>.
    private static func sendKeys(_ keys: String, to window: NSWindow?) {
        guard let window, let tv = focusedEditor(window) else { return }
        window.makeFirstResponder(tv)
        var tokens: [String] = []
        var i = keys.startIndex
        while i < keys.endIndex {
            if keys[i] == "<", let close = keys[i...].firstIndex(of: ">") {
                tokens.append(String(keys[i...close])); i = keys.index(after: close)
            } else {
                tokens.append(String(keys[i])); i = keys.index(after: i)
            }
        }
        for t in tokens {
            var chars = t, code: UInt16 = 0, mods: NSEvent.ModifierFlags = []
            switch t {
            case "<Esc>": chars = "\u{1b}"; code = 53
            case "<CR>": chars = "\r"; code = 36
            case "<BS>": chars = "\u{7f}"; code = 51
            case "<Tab>": chars = "\t"; code = 48
            default:
                if t.hasPrefix("<C-"), t.count == 5 { chars = String(t[t.index(t.startIndex, offsetBy: 3)]); mods = .control }
            }
            guard let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, characters: chars,
                                           charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) else { continue }
            tv.keyDown(with: e)
        }
    }
}

/// Timings for the automation's performance checks; a no-op unless PEBBLECODE_AUTOMATION=1.
enum PerfLog {
    static let enabled = ProcessInfo.processInfo.environment["PEBBLECODE_AUTOMATION"] == "1"
    static func note(_ what: String, since start: CFTimeInterval) {
        guard enabled else { return }
        let line = String(format: "  %@ %.1f\n", what, (CACurrentMediaTime() - start) * 1000)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pebblecode-timing.txt")
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close() }
    }
}
