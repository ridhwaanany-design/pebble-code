import SwiftUI
import AppKit
import Combine

/// Hosts one CodeTextView per open document (each keeps its own undo stack, selection and scroll).
struct EditorView: NSViewRepresentable {
    @ObservedObject var workspace: Workspace
    @ObservedObject var debugger: GDBSession
    let document: EditorDocument
    @Environment(\.colorScheme) private var colorScheme
    // Read so SwiftUI updates the editor the moment the theme or font size changes, not on the next
    // unrelated redraw.
    @AppStorage("editorTheme") private var themeID = ThemeLibrary.defaultID
    @AppStorage("editorFontSize") private var fontSize = 13.0
    var onStatus: (EditorStatus) -> Void

    func makeCoordinator() -> EditorCoordinator { EditorCoordinator(workspace: workspace) }

    /// Take whatever space is offered; never report the text view's (unbounded) natural width.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? {
        let w = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 400
        let h = proposal.height.flatMap { $0.isFinite ? $0 : nil } ?? 300
        return CGSize(width: w, height: h)
    }

    func makeNSView(context: Context) -> NSView {
        let container = EditorContainerView()
        context.coordinator.container = container
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        let c = context.coordinator
        c.onStatus = onStatus
        c.show(document)
        guard let tv = c.textView(for: document) else { return }
        let resolved = ThemeLibrary.resolved(ThemeLibrary.current, appearance: nsView.effectiveAppearance)
        let theme = resolved.editor
        (nsView as? EditorContainerView)?.scanlines = theme.scanlines
        // By id, not colour: Xcode Light and Classic Mac share a white background.
        let look = "\(resolved.id)@\(EditorTheme.fontSize)"
        if c.themeIDs[document.url] != look {
            c.themeIDs[document.url] = look
            tv.theme = theme
        }
        if c.appliedRevision[document.url, default: 0] != document.diskRevision {
            c.appliedRevision[document.url] = document.diskRevision
            let caret = tv.selectedRange().location
            tv.setText(document.savedText)
            let p = min(caret, (tv.string as NSString).length)
            tv.setSelectedRange(NSRange(location: p, length: 0))
            tv.scrollRangeToVisible(NSRange(location: p, length: 0))
        }
        tv.breakpointLines = workspace.breakpoints[document.url] ?? []
        tv.breakpointsActive = workspace.breakpointsActive
        tv.diagnostics = workspace.diagnostics(for: document.url)
        if let loc = debugger.location, loc.file == document.url, debugger.state == .paused {
            tv.debugLine = loc.line
        } else {
            tv.debugLine = nil
        }
        if let nav = workspace.navigationRequest, nav.url == document.url, nav.token != c.lastNavigation {
            c.lastNavigation = nav.token
            DispatchQueue.main.async { c.go(to: nav.line, in: tv) }
        }
        _ = (colorScheme, themeID, fontSize)
    }
}

struct EditorStatus: Equatable {
    var mode: VimEngine.Mode = .normal
    var message = ""
    var pending = ""
    var line = 1
    var column = 1
    var vimEnabled = true
}

final class EditorContainerView: NSView {
    override var isFlipped: Bool { true }
    override init(frame: NSRect) { super.init(frame: frame); clipsToBounds = true }
    /// The scroll view lays the gutter and text out side by side in tile(); doing it on every resize
    /// keeps the text from ending up under the gutter when the window changes size while opening.
    override func layout() {
        super.layout()
        guard let sv = current as? NSScrollView else { return }
        sv.tile()
        sv.contentView.scroll(to: sv.contentView.bounds.origin)   // re-applies the gutter offset
        sv.reflectScrolledClipView(sv.contentView)
    }
    required init?(coder: NSCoder) { super.init(coder: coder); clipsToBounds = true }
    private let scanlineView = ScanlineView()
    var current: NSView? {
        didSet {
            oldValue?.removeFromSuperview()
            if let current {
                current.frame = bounds
                current.autoresizingMask = [.width, .height]
                addSubview(current, positioned: .below, relativeTo: scanlineView.superview == nil ? nil : scanlineView)
            }
        }
    }
    /// CRT scanlines drawn over the editor (retro themes only).
    var scanlines = false {
        didSet {
            guard scanlines != oldValue else { return }
            if scanlines {
                scanlineView.frame = bounds
                scanlineView.autoresizingMask = [.width, .height]
                addSubview(scanlineView, positioned: .above, relativeTo: nil)
            } else {
                scanlineView.removeFromSuperview()
            }
        }
    }
}

/// Faint horizontal lines every 3 px, like a CRT. Ignores the mouse.
final class ScanlineView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.22).setFill()
        var y = (dirtyRect.minY / 3).rounded(.down) * 3
        while y < dirtyRect.maxY {
            NSRect(x: dirtyRect.minX, y: y, width: dirtyRect.width, height: 1).fill()
            y += 3
        }
    }
}

@MainActor
final class EditorCoordinator: NSObject, CodeTextViewHost {
    let workspace: Workspace
    weak var container: EditorContainerView?
    private var views: [URL: (NSScrollView, CodeTextView)] = [:]
    private var shown: URL?
    var lastNavigation: UUID?
    var appliedRevision: [URL: Int] = [:]
    /// The theme and font size each file's text view was last styled with.
    var themeIDs: [URL: String] = [:]
    var onStatus: ((EditorStatus) -> Void)?

    init(workspace: Workspace) {
        self.workspace = workspace
        super.init()
        let nc = NotificationCenter.default
        nc.addObserver(forName: .toggleBreakpointAtCursor, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let (url, tv) = self.visible else { return }
                self.workspace.toggleBreakpoint(url, line: tv.currentLine)
            }
        }
        nc.addObserver(forName: .jumpToDefinition, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.visible?.1.jumpToDefinition() }
        }
        nc.addObserver(forName: .toggleComment, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let tv = self?.visible?.1 else { return }
                tv.toggleComment()
                if tv.vimEnabled { tv.vim.textDidChange() }
            }
        }
        nc.addObserver(forName: .showQuickHelp, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.showQuickHelpAtCursor() }
        }
        nc.addObserver(forName: .showCompletions, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.visible?.1.triggerCompletion(force: true) }
        }
    }

    /// The document currently on screen.
    var visible: (URL, CodeTextView)? {
        guard let shown, let tv = views[shown]?.1 else { return nil }
        return (shown, tv)
    }

    func textView(for doc: EditorDocument) -> CodeTextView? { views[doc.url]?.1 }

    func show(_ doc: EditorDocument) {
        // Drop views of closed documents.
        let open = Set(workspace.openDocuments.map(\.url))
        for url in views.keys where !open.contains(url) { views[url] = nil }

        let pair: (NSScrollView, CodeTextView)
        if let existing = views[doc.url] {
            pair = existing
        } else {
            let (scroll, tv) = CodeTextView.make()
            tv.language = doc.language
            tv.host = self
            tv.isEditable = !doc.isReadOnly
            let resolved = ThemeLibrary.resolved(ThemeLibrary.current, appearance: container?.effectiveAppearance)
            tv.theme = resolved.editor
            themeIDs[doc.url] = "\(resolved.id)@\(EditorTheme.fontSize)"   // so updateNSView doesn't colour it twice
            tv.setText(doc.savedText)
            doc.textProvider = { [weak tv] in tv?.string ?? "" }
            pair = (scroll, tv)
            views[doc.url] = pair
        }
        guard shown != doc.url else { return }
        shown = doc.url
        container?.current = pair.0
        DispatchQueue.main.async { [weak self] in
            pair.1.window?.makeFirstResponder(pair.1)
            self?.reportVim(pair.1)
        }
    }

    func go(to line: Int, in tv: CodeTextView) {
        let r = tv.rangeOfLine(line)
        let ns = tv.string as NSString
        var p = r.location
        while p < NSMaxRange(r), ns.character(at: p) == 32 || ns.character(at: p) == 9 { p += 1 }
        tv.setSelectedRange(NSRange(location: p, length: 0))
        if let rect = tv.rectForLine(line), let clip = tv.enclosingScrollView?.contentView {
            let visible = clip.documentVisibleRect
            if !visible.insetBy(dx: 0, dy: visible.height * 0.15).contains(NSPoint(x: visible.midX, y: rect.midY)) {
                clip.scroll(to: NSPoint(x: 0, y: max(0, rect.midY - visible.height / 2)))
                tv.enclosingScrollView?.reflectScrolledClipView(clip)
            }
        }
        tv.window?.makeFirstResponder(tv)
        tv.showFindIndicator(for: NSRange(location: p, length: max(1, NSMaxRange(r) - p)))
    }

    // MARK: CodeTextViewHost

    func textViewDidChange(_ view: CodeTextView) {
        guard let doc = workspace.openDocuments.first(where: { views[$0.url]?.1 === view }) else { return }
        workspace.documentDidChange(doc)
    }

    func textView(_ view: CodeTextView, toggleBreakpointAt line: Int) {
        guard let url = views.first(where: { $0.value.1 === view })?.key else { return }
        workspace.toggleBreakpoint(url, line: line)
    }

    func textViewSave(_ view: CodeTextView) { workspace.save() }

    func textView(_ view: CodeTextView, completionsFor prefix: String, line: Int, character: Int) async -> [CompletionItem] {
        guard let url = views.first(where: { $0.value.1 === view })?.key else { return [] }
        switch view.language {
        case .c:
            return await workspace.clangd.completions(url, text: view.string, line: line, character: character)
        case .javascript, .json:
            let others = workspace.openDocuments.filter { $0.url != url && $0.language == .javascript }.map(\.text)
            return JSCompleter.completions(prefix: prefix, documentText: view.string, projectTexts: others)
        case .plain:
            return []
        }
    }

    func textView(_ view: CodeTextView, signatureHelpAt line: Int, character: Int) async -> SignatureHelp? {
        guard let url = views.first(where: { $0.value.1 === view })?.key, view.language == .c else { return nil }
        return await workspace.clangd.signatureHelp(url, text: view.string, line: line, character: character)
    }

    func textViewJumpToDefinition(_ view: CodeTextView, line: Int, character: Int) {
        guard let url = views.first(where: { $0.value.1 === view })?.key else { return }
        Task {
            if let (target, l) = await workspace.clangd.definition(url, line: line, character: character) {
                workspace.reveal(target, line: l)
            } else {
                NSSound.beep()
            }
        }
    }

    func textView(_ view: CodeTextView, linesMovedFrom line: Int, delta: Int) {
        guard let url = views.first(where: { $0.value.1 === view })?.key else { return }
        workspace.moveBreakpoints(in: url, from: line, delta: delta)
    }

    func textView(_ view: CodeTextView, hoverFor word: String, line: Int, character: Int) async -> HoverInfo? {
        guard let url = views.first(where: { $0.value.1 === view })?.key else { return nil }
        let docs = DocsStore.shared
        let symbol = docs.symbols(named: word).first { $0.kind != "group" }
        var info = HoverInfo(name: word, kind: symbol?.kind ?? "", brief: symbol?.brief ?? "",
                             platforms: symbol?.platforms ?? [], fromSDK: symbol != nil)
        if let (target, l) = await workspace.clangd.definition(url, line: line, character: character),
           let decl = HoverController.declaration(in: target, line: l) {
            info.declaration = decl
            info.location = "\(target.lastPathComponent):\(l)"
            // GRect, GPoint, GSize… are macros and types; in a declaration you mean the type.
            if decl.hasPrefix("#define"), docs.symbols(named: word).contains(where: { ["struct", "typedef"].contains($0.kind) }),
               let (def, defLine) = HoverController.structDefinition(named: word, in: target) {
                info.declaration = def
                info.location = "\(target.lastPathComponent):\(defLine)"
                info.kind = "struct"
                if let s = docs.symbols(named: word).first(where: { ["struct", "typedef"].contains($0.kind) }), !s.brief.isEmpty {
                    info.brief = s.brief
                }
            }
            let inProject = workspace.projectURL.map { target.path.hasPrefix($0.path + "/") } ?? false
            info.fromSDK = !inProject
            if info.kind.isEmpty { info.kind = Self.kind(of: decl) }
        } else if let symbol {
            info.declaration = symbol.signature
        }
        // Keywords, locals and the like: nothing worth a card.
        guard !info.declaration.isEmpty || !info.brief.isEmpty else { return nil }
        if info.declaration == word { return nil }
        return info
    }

    private static func kind(of decl: String) -> String {
        let d = decl.trimmingCharacters(in: .whitespaces)
        if d.hasPrefix("#define") { return "macro" }
        if d.hasPrefix("typedef") { return d.contains("enum") ? "enum" : (d.contains("struct") ? "struct" : "typedef") }
        if d.hasPrefix("struct") { return "struct" }
        if d.hasPrefix("enum") { return "enum" }
        if d.contains("(") { return "function" }
        return "variable"
    }

    func textView(_ view: CodeTextView, evaluate expression: String) async -> String? {
        await workspace.debugger.evaluate(expression)
    }

    func textViewVimStatusChanged(_ view: CodeTextView) { reportVim(view) }

    private var quickHelp: NSPopover?

    func textView(_ view: CodeTextView, quickHelpFor word: String, at rect: NSRect) {
        let docs = DocsStore.shared
        var found = docs.symbols(named: word).filter { $0.kind != "group" }
        if found.isEmpty { found = docs.symbols(named: word) }
        guard !found.isEmpty else { NSSound.beep(); return }
        quickHelp?.close()
        let pop = NSPopover()
        pop.behavior = .transient
        pop.contentViewController = NSHostingController(rootView: QuickHelpView(symbols: found) { [weak pop] s in
            pop?.close()
            DocsNavigator.shared.show(symbol: s)
            NotificationCenter.default.post(name: .openDocs, object: nil)
        })
        pop.show(relativeTo: rect, of: view, preferredEdge: .maxY)
        quickHelp = pop
    }

    func showQuickHelpAtCursor() {
        guard let (_, tv) = visible, let lm = tv.layoutManager, let tc = tv.textContainer else { return }
        let range = tv.wordRangeBeforeCursor()
        let ns = tv.string as NSString
        var e = NSMaxRange(range)
        while e < ns.length, let u = UnicodeScalar(ns.character(at: e)), CharacterSet.alphanumerics.contains(u) || u == "_" { e += 1 }
        let word = NSRange(location: range.location, length: e - range.location)
        guard word.length > 0 else { return }
        let rect = lm.boundingRect(forGlyphRange: lm.glyphRange(forCharacterRange: word, actualCharacterRange: nil), in: tc)
            .offsetBy(dx: tv.textContainerOrigin.x, dy: tv.textContainerOrigin.y)
        textView(tv, quickHelpFor: ns.substring(with: word), at: rect)
    }

    private func reportVim(_ tv: CodeTextView) {
        let loc = tv.selectedRange().location
        let line = tv.line(at: loc)
        let col = loc - (tv.lineStarts.indices.contains(line - 1) ? tv.lineStarts[line - 1] : 0) + 1
        onStatus?(EditorStatus(mode: tv.vim.mode, message: tv.vim.statusText, pending: tv.vim.pendingText,
                               line: line, column: col, vimEnabled: tv.vimEnabled))
    }
}
