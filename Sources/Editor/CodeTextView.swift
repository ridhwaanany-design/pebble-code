import AppKit

@MainActor
protocol CodeTextViewHost: AnyObject {
    func textViewDidChange(_ view: CodeTextView)
    func textView(_ view: CodeTextView, toggleBreakpointAt line: Int)
    func textViewSave(_ view: CodeTextView)
    func textView(_ view: CodeTextView, completionsFor prefix: String, line: Int, character: Int) async -> [CompletionItem]
    func textViewJumpToDefinition(_ view: CodeTextView, line: Int, character: Int)
    func textView(_ view: CodeTextView, evaluate expression: String) async -> String?
    func textViewVimStatusChanged(_ view: CodeTextView)
    func textView(_ view: CodeTextView, quickHelpFor word: String, at rect: NSRect)
    func textView(_ view: CodeTextView, signatureHelpAt line: Int, character: Int) async -> SignatureHelp?
    func textView(_ view: CodeTextView, hoverFor word: String, line: Int, character: Int) async -> HoverInfo?
    /// Lines were added (delta > 0) or removed at `line`: breakpoints from there on move with the code.
    func textView(_ view: CodeTextView, linesMovedFrom line: Int, delta: Int)
}

final class CodeTextView: NSTextView {
    weak var host: CodeTextViewHost?
    var language: Language = .c
    var theme = EditorTheme.dark { didSet { applyTheme() } }
    let vim = VimEngine()
    private lazy var effects = TypingEffects(textView: self)
    /// Tests set this instead of the shared "vimMode" setting, which other test processes also read.
    var vimEnabledOverride: Bool?
    var vimEnabled: Bool { vimEnabledOverride ?? (UserDefaults.standard.object(forKey: "vimMode") as? Bool ?? true) }

    /// Each file keeps its own undo history (the window's would mix every open file's edits).
    private let ownUndoManager: UndoManager = {
        let um = UndoManager()
        um.levelsOfUndo = 2000
        return um
    }()
    override var undoManager: UndoManager? { ownUndoManager }

    // Decorations, set by the editor coordinator.
    var breakpointLines: Set<Int> = [] { didSet { if oldValue != breakpointLines { refreshDecorations() } } }
    var breakpointsActive = true { didSet { if oldValue != breakpointsActive { refreshDecorations() } } }
    var debugLine: Int? { didSet { if oldValue != debugLine { refreshDecorations() } } }
    var diagnostics: [Diagnostic] = [] { didSet { if oldValue != diagnostics { refreshDecorations() } } }

    private(set) var lineStarts: [Int] = [0]
    /// The indent most recently inserted automatically (Enter, Vim's o/O/cc), for Vim's 'autoindent'.
    var autoIndentRange: NSRange?
    let completion = CompletionController()
    let signatureHelp = SignatureHelpController()
    let hover = HoverController()
    private var hoverTask: Task<Void, Never>?
    private var hoverCache: [String: HoverInfo] = [:]
    /// The word the pointer is resting on and whether a lookup for it is running or done.
    private var hoverWord: NSRange?
    private var signatureTask: Task<Void, Never>?
    private var lastSignature: SignatureHelp?
    private var completionTask: Task<Void, Never>?
    /// Counts edits, so a completion reply that arrives after the text changed is dropped.
    private var editCount = 0
    private var highlightPending = false
    private var dataTip: NSPopover?
    private var hoverTimer: Timer?

    static func make() -> (NSScrollView, CodeTextView) {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 6
        layout.addTextContainer(container)
        let tv = CodeTextView(frame: .zero, textContainer: container)
        tv.setup()
        let scroll = NSScrollView()
        scroll.contentView = VerticalOnlyClipView()
        scroll.documentView = tv
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.scrollerStyle = .overlay
        tv.minSize = NSSize(width: 0, height: 0)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        let gutter = GutterView(scrollView: scroll, textView: tv)
        scroll.verticalRulerView = gutter
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true
        return (scroll, tv)
    }

    private func setup() {
        isRichText = false
        importsGraphics = false
        allowsUndo = true
        usesFindBar = true
        isIncrementalSearchingEnabled = true
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        smartInsertDeleteEnabled = false
        isAutomaticLinkDetectionEnabled = false
        textContainerInset = NSSize(width: 4, height: 8)
        vim.textView = self
        completion.textView = self
        signatureHelp.textView = self
        layoutManager?.allowsNonContiguousLayout = false
        let tracking = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(tracking)
    }

    func applyTheme() {
        let t0 = CACurrentMediaTime()
        defer { PerfLog.note("applyTheme \(lineStarts.count) lines", since: t0) }
        backgroundColor = theme.background
        insertionPointColor = theme.cursor
        selectedTextAttributes = [.backgroundColor: theme.selection]
        typingAttributes = [.font: EditorTheme.font, .foregroundColor: theme.text, .paragraphStyle: paragraphStyle]
        defaultParagraphStyle = paragraphStyle
        enclosingScrollView?.backgroundColor = theme.background
        let font = EditorTheme.font
        if font == styledFont {
            // Same font: only colours change, so keep the fonts, paragraph style and project symbols.
            guard let storage = textStorage else { return }
            SyntaxHighlighter(language: language, project: projectSymbols).apply(to: storage, theme: theme, fonts: false)
        } else {
            styledFont = font
            highlightNow()
        }
        enclosingScrollView?.verticalRulerView?.needsDisplay = true
    }

    /// The font the text was last laid out with.
    private var styledFont: NSFont?

    /// Paragraph styles by indent width in columns: a wrapped line's continuation rows start one indent
    /// level deeper than the line itself, like Xcode, instead of at the left margin.
    private var hangingStyles: (NSFont, [Int: NSParagraphStyle])?

    private func lineStyle(indentColumns n: Int) -> NSParagraphStyle {
        let font = EditorTheme.font
        if hangingStyles?.0 != font { hangingStyles = (font, [:]) }
        if let s = hangingStyles?.1[n] { return s }
        let p = (paragraphStyle.mutableCopy() as! NSMutableParagraphStyle)
        p.headIndent = CGFloat(n + 2) * charWidth
        hangingStyles?.1[n] = p
        return p
    }

    /// Gives every line in `range` the style for its leading white space (a tab counts as 2 columns),
    /// touching only lines whose style differs so unchanged lines keep their layout.
    func applyLineStyles(in range: NSRange) {
        guard let storage = textStorage, storage.length > 0 else { return }
        let ns = storage.string as NSString
        var loc = min(range.location, ns.length)
        let end = min(NSMaxRange(range), ns.length)
        storage.beginEditing()
        repeat {
            let line = ns.lineRange(for: NSRange(location: loc, length: 0))
            var cols = 0, k = line.location
            while k < NSMaxRange(line) {
                let c = ns.character(at: k)
                if c == 32 { cols += 1 } else if c == 9 { cols += 2 } else { break }
                k += 1
            }
            let style = lineStyle(indentColumns: min(cols, 80))
            if line.length > 0 {
                var eff = NSRange()
                let current = storage.attribute(.paragraphStyle, at: line.location, longestEffectiveRange: &eff, in: line) as? NSParagraphStyle
                if current !== style || NSMaxRange(eff) < NSMaxRange(line) {
                    storage.addAttribute(.paragraphStyle, value: style, range: line)
                }
            }
            loc = NSMaxRange(line)
        } while loc < end
        storage.endEditing()
    }

    private var cachedParagraphStyle: (NSFont, NSParagraphStyle)?
    private var paragraphStyle: NSParagraphStyle {
        if let c = cachedParagraphStyle, c.0 == EditorTheme.font { return c.1 }
        let p = makeParagraphStyle()
        cachedParagraphStyle = (EditorTheme.font, p)
        return p
    }
    private func makeParagraphStyle() -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.lineHeightMultiple = 1.18
        let tab = (" " as NSString).size(withAttributes: [.font: EditorTheme.font]).width * 2
        p.defaultTabInterval = tab
        p.tabStops = []
        return p
    }

    var charWidth: CGFloat { ("M" as NSString).size(withAttributes: [.font: EditorTheme.font]).width }

    func setText(_ text: String) {
        indentUnit = Self.detectIndent(text as NSString)
        string = text
        pendingEdit = nil
        recomputeLineStarts()
        highlightNow()
        setSelectedRange(NSRange(location: 0, length: 0))
        scrollRangeToVisible(NSRange(location: 0, length: 0))
        // Clearing the history inside an open undo group (a reload during an edit) leaves the run
        // loop's automatic group end with nothing to close, which raises: clear once it has closed.
        if let um = undoManager {
            if um.groupingLevel == 0 { um.removeAllActions() }
            else { DispatchQueue.main.async { [weak um] in if um?.groupingLevel == 0 { um?.removeAllActions() } } }
        }
    }

    // MARK: - Highlighting

    /// The file's own functions and types (they get their own colours). Recomputed when typing pauses,
    /// not per keystroke: finding them means scanning the whole file.
    private var projectSymbols: SyntaxHighlighter.ProjectSymbols?
    private var symbolsTimer: Timer?

    private func scheduleSymbolRefresh() {
        guard language == .c else { return }
        symbolsTimer?.invalidate()
        symbolsTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let storage = self.textStorage else { return }
                let fresh = SyntaxHighlighter.projectSymbols(storage.string)
                guard let old = self.projectSymbols, fresh.functions != old.functions || fresh.types != old.types else {
                    self.projectSymbols = fresh; return
                }
                self.projectSymbols = fresh
                // Only characters whose colour changes are touched.
                SyntaxHighlighter(language: self.language, project: fresh).update(storage, theme: self.theme, from: 0, editEnd: nil)
            }
        }
    }

    /// Full re-colour (load, theme or language change).
    func highlightNow() {
        guard let storage = textStorage else { return }
        styledFont = EditorTheme.font
        projectSymbols = language == .c ? SyntaxHighlighter.projectSymbols(storage.string) : nil
        SyntaxHighlighter(language: language, project: projectSymbols).apply(to: storage, theme: theme)
        applyLineStyles(in: NSRange(location: 0, length: storage.length))
    }

    /// The span the edits since the last didChangeText touched, in the new text's coordinates.
    private var pendingEdit: (start: Int, end: Int, count: Int)?

    override func shouldChangeText(in affectedCharRange: NSRange, replacementString: String?) -> Bool {
        let ok = super.shouldChangeText(in: affectedCharRange, replacementString: replacementString)
        if ok, affectedCharRange.location != NSNotFound {
            // Breakpoints follow the code: count the line breaks removed and added.
            let ns = string as NSString
            var removed = 0
            if affectedCharRange.length > 0 {
                let end = min(NSMaxRange(affectedCharRange), ns.length)
                for i in affectedCharRange.location..<end where ns.character(at: i) == 10 { removed += 1 }
            }
            let added = replacementString.map { $0.reduce(0) { $1 == "\n" ? $0 + 1 : $0 } } ?? 0
            if added != removed {
                let l = line(at: affectedCharRange.location)
                let atLineStart = affectedCharRange.location == rangeOfLine(l).location
                // Lines inserted at the very start of a line push that line down too.
                let from = (added > removed && atLineStart) ? l : l + 1
                host?.textView(self, linesMovedFrom: from, delta: added - removed)
            }
        }
        if ok {
            effects.willChange(range: affectedCharRange, replacement: replacementString)
            let replaced = (replacementString as NSString?)?.length ?? 0
            let delta = replaced - affectedCharRange.length
            if let p = pendingEdit {
                let start = min(p.start, affectedCharRange.location)
                let oldEnd = p.end >= NSMaxRange(affectedCharRange) ? p.end + delta : affectedCharRange.location + replaced
                pendingEdit = (start, max(oldEnd, affectedCharRange.location + replaced), p.count + 1)
            } else {
                pendingEdit = (affectedCharRange.location, affectedCharRange.location + replaced, 1)
            }
        }
        return ok
    }

    /// Re-colours only what the last edits changed.
    private func highlightEdit() {
        guard let storage = textStorage else { return }
        guard let edit = pendingEdit else { highlightNow(); return }
        pendingEdit = nil
        let ns = storage.string as NSString
        let start = ns.lineRange(for: NSRange(location: min(edit.start, ns.length), length: 0)).location
        // Pasted or replaced text may carry other attributes: give it the editor's paragraph style.
        // Each edited line gets the paragraph style for its indent (wrapped rows hang under it).
        let endLine = ns.lineRange(for: NSRange(location: min(edit.end, ns.length), length: 0))
        applyLineStyles(in: NSRange(location: start, length: NSMaxRange(endLine) - start))
        SyntaxHighlighter(language: language, project: projectSymbols).update(storage, theme: theme, from: start, editEnd: min(edit.end, ns.length))
        scheduleSymbolRefresh()
    }

    override func didChangeText() {
        super.didChangeText()
        editCount += 1
        recomputeLineStarts()
        highlightEdit()
        host?.textViewDidChange(self)
        refreshDecorations()
        if vimEnabled { vim.textDidChange() }
        effects.didChange()
        if signatureHelp.isVisible { updateSignatureHelp(request: true) }
    }

    func recomputeLineStarts() {
        let ns = (textStorage?.string ?? string) as NSString
        let n = ns.length
        var starts = [0]
        starts.reserveCapacity(max(16, lineStarts.count + 8))
        var buffer = [unichar](repeating: 0, count: 8192)
        var base = 0
        while base < n {
            let len = min(8192, n - base)
            buffer.withUnsafeMutableBufferPointer { b in
                ns.getCharacters(b.baseAddress!, range: NSRange(location: base, length: len))
                for i in 0..<len where b[i] == 10 { starts.append(base + i + 1) }
            }
            base += len
        }
        lineStarts = starts
    }

    /// 1-based line for a character index.
    func line(at index: Int) -> Int {
        var lo = 0, hi = lineStarts.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if lineStarts[mid] <= index { lo = mid } else { hi = mid - 1 }
        }
        return lo + 1
    }

    func rangeOfLine(_ line: Int) -> NSRange {
        let ns = string as NSString
        guard line >= 1, line <= lineStarts.count else { return NSRange(location: ns.length, length: 0) }
        let start = lineStarts[line - 1]
        let end = line < lineStarts.count ? lineStarts[line] - 1 : ns.length
        return NSRange(location: start, length: max(0, end - start))
    }

    /// The rect of a whole logical line, including every wrapped row.
    func rectForLine(_ line: Int) -> NSRect? {
        guard let lm = layoutManager, line >= 1, line <= lineStarts.count else { return nil }
        let length = (string as NSString).length
        let r = rangeOfLine(line)
        var rect: NSRect
        if r.location >= length {
            rect = lm.extraLineFragmentRect
            if rect == .zero, length > 0 {
                rect = lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: length - 1), effectiveRange: nil)
            }
        } else {
            let glyphs = lm.glyphRange(forCharacterRange: NSRange(location: r.location, length: max(1, r.length)), actualCharacterRange: nil)
            rect = lm.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: nil)
            if r.length > 0 {
                lm.enumerateLineFragments(forGlyphRange: glyphs) { frag, _, _, _, _ in rect = rect.union(frag) }
            }
        }
        rect.origin.y += textContainerOrigin.y
        return rect
    }

    /// Height of the first visual row of a line (for gutter markers on wrapped lines).
    func firstRowHeight(_ line: Int) -> CGFloat {
        guard let lm = layoutManager, line >= 1, line <= lineStarts.count, lineStarts[line - 1] < (string as NSString).length
        else { return rectForLine(line)?.height ?? 16 }
        return lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: lineStarts[line - 1]), effectiveRange: nil).height
    }

    var currentLine: Int { line(at: selectedRange().location) }

    func refreshDecorations() {
        needsDisplay = true
        enclosingScrollView?.verticalRulerView?.needsDisplay = true
    }

    // MARK: - Drawing

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        let width = max(bounds.width, enclosingScrollView?.contentSize.width ?? 0)
        func fill(_ line: Int, _ color: NSColor) {
            guard let r = rectForLine(line), r.intersects(rect) else { return }
            color.setFill()
            NSRect(x: 0, y: r.minY, width: width, height: r.height).fill()
        }
        if selectedRange().length == 0, window?.firstResponder === self { fill(currentLine, theme.currentLine) }
        for d in diagnostics where d.severity != .note {
            fill(d.line, d.severity == .error ? theme.errorLine : theme.warningLine)
        }
        if let debugLine { fill(debugLine, theme.debugLine) }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        drawDiagnosticBanners(dirtyRect)
    }

    /// Xcode-style inline issue banners at the right edge of the line.
    private func drawDiagnosticBanners(_ dirty: NSRect) {
        let visible = visibleRect
        let font = NSFont.systemFont(ofSize: max(10, EditorTheme.fontSize - 2), weight: .medium)
        var seen = Set<Int>()
        for d in diagnostics.sorted(by: { $0.severity < $1.severity }) where d.severity != .note && seen.insert(d.line).inserted {
            guard var r = rectForLine(d.line), r.intersects(dirty) else { continue }
            r.size.height = firstRowHeight(d.line)
            let isError = d.severity == .error
            let accent = isError ? NSColor.systemRed : NSColor.systemYellow
            let symbol = NSImage(systemSymbolName: isError ? "xmark.octagon.fill" : "exclamationmark.triangle.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: font.pointSize, weight: .semibold))
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: theme.text]
            var message = d.message
            let lineEndX: CGFloat = {
                let lr = rangeOfLine(d.line)
                guard let lm = layoutManager, lr.length > 0 else { return r.minX + 40 }
                let g = lm.glyphRange(forCharacterRange: lr, actualCharacterRange: nil)
                return lm.boundingRect(forGlyphRange: g, in: textContainer!).maxX + textContainerOrigin.x
            }()
            let maxWidth = max(120, min(520, visible.maxX - lineEndX - 40))
            var textWidth = (message as NSString).size(withAttributes: attrs).width
            while textWidth > maxWidth - 30, message.count > 8 {
                message = String(message.prefix(message.count - 4)) + "…"
                textWidth = (message as NSString).size(withAttributes: attrs).width
            }
            let bannerWidth = textWidth + 30
            let x = max(lineEndX + 24, visible.maxX - bannerWidth - 10)
            let banner = NSRect(x: x, y: r.minY + 1, width: bannerWidth, height: r.height - 2)
            let path = NSBezierPath(roundedRect: banner, xRadius: 4, yRadius: 4)
            accent.withAlphaComponent(theme.background.brightnessComponent < 0.5 ? 0.22 : 0.16).setFill()
            path.fill()
            if let symbol {
                let tinted = symbol.tinted(accent)
                let s = tinted.size
                tinted.draw(in: NSRect(x: banner.minX + 7, y: banner.midY - s.height / 2, width: s.width, height: s.height))
            }
            let th = (message as NSString).size(withAttributes: attrs).height
            (message as NSString).draw(at: NSPoint(x: banner.minX + 24, y: banner.midY - th / 2), withAttributes: attrs)
        }
    }

    override func drawInsertionPoint(in rect: NSRect, color: NSColor, turnedOn flag: Bool) {
        if vimEnabled, vim.mode.usesBlockCursor {
            var r = rect
            r.size.width = charWidth
            if flag {
                color.withAlphaComponent(0.45).setFill()
                r.fill()
            } else {
                setNeedsDisplay(r, avoidAdditionalLayout: true)
            }
        } else {
            var r = rect
            r.size.width = 2
            super.drawInsertionPoint(in: r, color: color, turnedOn: flag)
        }
    }

    override func setNeedsDisplay(_ invalidRect: NSRect, avoidAdditionalLayout flag: Bool) {
        var r = invalidRect
        r.size.width += charWidth + 2
        super.setNeedsDisplay(r, avoidAdditionalLayout: flag)
    }

    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        let old = currentLine
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        _ = old
        needsDisplay = true
        enclosingScrollView?.verticalRulerView?.needsDisplay = true
        if !stillSelecting { host?.textViewVimStatusChanged(self) }
        if !stillSelecting, completion.isVisible, !isInsertingCompletion { completion.refilter() }
        if !stillSelecting, signatureHelp.isVisible { updateSignatureHelp(request: false) }
    }

    override func becomeFirstResponder() -> Bool { needsDisplay = true; return super.becomeFirstResponder() }

    // Edit ▸ Undo/Redo reach the window's undo manager through here, so a Vim insert session's
    // undo group can be closed first (undoing with nested groups open raises).
    @objc func undo(_ sender: Any?) {
        vim.suspendInsertUndoGroup()
        guard let um = undoManager, um.canUndo else { return }
        while um.groupingLevel > 1 { um.endUndoGrouping() }
        um.undo()
    }

    @objc func redo(_ sender: Any?) {
        vim.suspendInsertUndoGroup()
        guard let um = undoManager, um.canRedo else { return }
        while um.groupingLevel > 1 { um.endUndoGrouping() }
        um.redo()
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        guard let um = undoManager else { return super.validateUserInterfaceItem(item) }
        if item.action == #selector(undo(_:)) {
            (item as? NSMenuItem)?.title = um.undoMenuItemTitle
            return um.canUndo
        }
        if item.action == #selector(redo(_:)) {
            (item as? NSMenuItem)?.title = um.redoMenuItemTitle
            return um.canRedo
        }
        return super.validateUserInterfaceItem(item)
    }
    override func resignFirstResponder() -> Bool {
        cancelCompletion()
        hideSignatureHelp()
        vim.suspendInsertUndoGroup()
        needsDisplay = true
        return super.resignFirstResponder()
    }

    // MARK: - Keys

    override func keyDown(with event: NSEvent) {
        hideSymbolHover()
        hideDataTip()
        if completion.isVisible {
            let used = completion.handle(event)
            // Closed by this key (accepted, Escape): a reply still on its way mustn't reopen it.
            if !completion.isVisible { completionTask?.cancel() }
            if used { return }
        }
        if signatureHelp.isVisible, event.keyCode == 53, !vimEnabled { hideSignatureHelp(); return }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods.contains(.control), event.charactersIgnoringModifiers == " " {
            triggerCompletion(force: true); return
        }
        // Vim's insert-mode CTRL-N / CTRL-P complete: they open the list (which they then move through).
        if vimEnabled, vim.mode == .insert, mods.contains(.control), ["n", "p"].contains(event.charactersIgnoringModifiers ?? "") {
            triggerCompletion(force: true); return
        }
        if vimEnabled, vim.handle(event) { return }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        if mods == .command, event.charactersIgnoringModifiers == "]" { shiftLines(right: true); return true }
        if mods == .command, event.charactersIgnoringModifiers == "[" { shiftLines(right: false); return true }
        return super.performKeyEquivalent(with: event)
    }

    private var isInsertingCompletion = false

    override func insertText(_ string: Any, replacementRange: NSRange) {
        let s = (string as? String) ?? (string as? NSAttributedString)?.string ?? ""
        if s.count == 1, !isInsertingCompletion, autoPairs, handlePair(Character(s)) { return }
        // A closing brace typed at the start of a line (only white space before it) lines up with the
        // line that opened the block, whatever the indent (tabs or spaces).
        if s == "}" || s == ")" || s == "]", selectedRange().length == 0 {
            let ns = self.string as NSString
            let caret = selectedRange().location
            let lr = rangeOfLine(currentLine)
            let before = ns.substring(with: NSRange(location: lr.location, length: caret - lr.location))
            if before.allSatisfy({ $0 == " " || $0 == "\t" }), let open = openerIndent(before: lr.location, closing: Character(s)) {
                let target = NSRange(location: lr.location, length: caret - lr.location)
                if open != before, shouldChangeText(in: target, replacementString: open + s) {
                    textStorage?.replaceCharacters(in: target, with: open + s)
                    setSelectedRange(NSRange(location: target.location + (open as NSString).length + 1, length: 0))
                    didChangeText()
                    return
                }
            }
        }
        super.insertText(string, replacementRange: replacementRange)
        if isInsertingCompletion { return }
        if s == "(" || s == "," { updateSignatureHelp(request: true, open: true) }
        if let last = s.unicodeScalars.last, s.count == 1 {
            // A name character, or the "." / "->" of a member access, asks for completions.
            if CharacterSet.alphanumerics.contains(last) || last == "_" || (language == .javascript && last == "$")
                || last == "." || (last == ">" && previousChar(offset: 2) == "-") {
                triggerCompletion(force: false)
            } else {
                cancelCompletion()
            }
        }
    }

    private func previousChar(offset: Int) -> Character? {
        let loc = selectedRange().location - offset
        guard loc >= 0, loc < (string as NSString).length else { return nil }
        return Character(UnicodeScalar((string as NSString).character(at: loc)) ?? " ")
    }

    override func insertNewline(_ sender: Any?) {
        cancelCompletion()
        let ns = string as NSString
        let lr = rangeOfLine(currentLine)
        let before = ns.substring(with: NSRange(location: lr.location, length: selectedRange().location - lr.location))
        let baseIndent = String(before.prefix { $0 == " " || $0 == "\t" })
        var indent = baseIndent
        let trimmed = before.trimmingCharacters(in: .whitespaces)
        let opensBlock = trimmed.hasSuffix("{") || trimmed.hasSuffix("(") || trimmed.hasSuffix("[")
        if opensBlock { indent += indentUnit }
        // Enter between a pair, `{|}`: the closer goes on its own line at the opener's indent and the
        // caret lands on an indented line between them.
        if opensBlock, selectedRange().length == 0 {
            let caret = selectedRange().location
            var k = caret
            while k < NSMaxRange(lr), ns.character(at: k) == 32 || ns.character(at: k) == 9 { k += 1 }
            let pairs: [Character: unichar] = ["{": 125, "(": 41, "[": 93]
            if k < NSMaxRange(lr), let last = trimmed.last, let closer = pairs[last], ns.character(at: k) == closer {
                let insert = "\n" + indent + "\n" + baseIndent
                let target = NSRange(location: caret, length: k - caret)
                if shouldChangeText(in: target, replacementString: insert) {
                    textStorage?.replaceCharacters(in: target, with: insert)
                    setSelectedRange(NSRange(location: caret + 1 + (indent as NSString).length, length: 0))
                    didChangeText()
                }
                autoIndentRange = NSRange(location: caret + 1, length: (indent as NSString).length)
                return
            }
        }
        if vimEnabled, selectedRange().length == 0 {
            // Vim's 'autoindent': an auto-inserted indent nothing was typed after is removed, and
            // the text that moves to the new line loses its leading white space.
            let caret = selectedRange().location
            var after = caret
            while after < NSMaxRange(lr), ns.character(at: after) == 32 || ns.character(at: after) == 9 { after += 1 }
            let unusedIndent = autoIndentRange == lr && caret == NSMaxRange(lr) && lr.length > 0
            let start = unusedIndent ? lr.location : caret
            if after > start {
                replace(NSRange(location: start, length: after - start), with: "")
                setSelectedRange(NSRange(location: start, length: 0))
            }
        }
        super.insertNewline(sender)
        if !indent.isEmpty { insertText(indent, replacementRange: selectedRange()) }
        let caret = selectedRange().location
        autoIndentRange = NSRange(location: caret - (indent as NSString).length, length: (indent as NSString).length)
    }

    /// Esc / ⌥Esc: show completions, like Xcode (instead of AppKit's word list).
    override func complete(_ sender: Any?) { triggerCompletion(force: true) }

    /// Tab: with several lines selected, indents them all; otherwise inserts one indent (spaces up to
    /// the next indent stop, or a tab character in tab-indented files).
    override func insertTab(_ sender: Any?) {
        let sel = selectedRange()
        if sel.length > 0, line(at: sel.location) != line(at: NSMaxRange(sel) - 1) {
            shiftLines(right: true); return
        }
        if indentUnit == "\t" { insertText("\t", replacementRange: sel); return }
        let lineStart = rangeOfLine(currentLine).location
        let col = sel.location - lineStart
        let width = indentUnit.count
        insertText(String(repeating: " ", count: width - col % width), replacementRange: sel)
    }

    /// ⇧Tab: outdents the selected lines (or the current line).
    override func insertBacktab(_ sender: Any?) { shiftLines(right: false) }

    // MARK: - Brackets and quotes

    /// Opening character → closing character, as UTF-16 units.
    static let pairs: [unichar: unichar] = [40: 41, 91: 93, 123: 125, 34: 34, 39: 39]

    /// Close brackets and quotes as you type (Settings; on by default). The Vim tests turn it off
    /// because they compare against real Vim, which doesn't.
    var autoPairsOverride: Bool?
    var autoPairs: Bool {
        autoPairsOverride ?? (UserDefaults.standard.object(forKey: "autoCloseBrackets") as? Bool ?? true)
    }

    /// Typing an opener inserts its closer; typing a closer that's already next steps over it; typing
    /// an opener with text selected wraps the selection. Returns true when it handled the key.
    private func handlePair(_ ch: Character) -> Bool {
        guard let c = ch.utf16.first, ch.utf16.count == 1 else { return false }
        let ns = string as NSString
        let sel = selectedRange()
        let next: unichar = NSMaxRange(sel) < ns.length ? ns.character(at: NSMaxRange(sel)) : 10
        let prev: unichar = sel.location > 0 ? ns.character(at: sel.location - 1) : 10
        let isQuote = c == 34 || c == 39
        let isCloser = c == 41 || c == 93 || c == 125 || isQuote
        let lr = rangeOfLine(line(at: sel.location))
        let lineText = ns.substring(with: lr) as NSString
        let caretInLine = sel.location - lr.location
        func isWord(_ u: unichar) -> Bool { (u >= 48 && u <= 57) || (u >= 65 && u <= 90) || (u >= 97 && u <= 122) || u == 95 }
        func count(_ u: unichar, in t: NSString) -> Int { (0..<t.length).reduce(0) { t.character(at: $1) == u ? $0 + 1 : $0 } }
        let beforeCaret = lineText.substring(to: min(caretInLine, lineText.length)) as NSString
        let inComment = beforeCaret.range(of: "//").location != NSNotFound || language == .c && beforeCaret.range(of: "/*").location != NSNotFound && beforeCaret.range(of: "*/").location == NSNotFound

        // 1. Step over a closer that's already there, when the line's pairs balance (so a missing
        //    closer is still typed, not skipped).
        if sel.length == 0, isCloser, next == c {
            let balanced: Bool
            if isQuote {
                balanced = count(c, in: lineText) % 2 == 0
            } else {
                let open: unichar = c == 41 ? 40 : (c == 93 ? 91 : 123)
                balanced = count(open, in: lineText) <= count(c, in: lineText)
            }
            if balanced {
                setSelectedRange(NSRange(location: sel.location + 1, length: 0))
                // Leaving a call by stepping over its ")" must update the parameter hint, as typing it does.
                if signatureHelp.isVisible || c == 41 { updateSignatureHelp(request: true) }
                return true
            }
        }
        guard let close = Self.pairs[c] else { return false }

        // 2. Wrap a selection (within one line) in the pair.
        if sel.length > 0 {
            let inner = ns.substring(with: sel)
            guard !inner.contains("\n") else { return false }
            let text = String(utf16CodeUnits: [c], count: 1) + inner + String(utf16CodeUnits: [close], count: 1)
            if shouldChangeText(in: sel, replacementString: text) {
                textStorage?.replaceCharacters(in: sel, with: text)
                setSelectedRange(NSRange(location: sel.location + 1, length: sel.length))
                didChangeText()
            }
            return true
        }

        // 3. Insert the closer too, only where it can't get in the way: before white space, the end of
        //    the line or another closer; never before a word. Quotes also not after a word (it's), a
        //    backslash or inside a comment, and not when the line already has an odd number of them.
        let nextOK = next == 10 || next == 32 || next == 9 || next == 41 || next == 93 || next == 125 || next == 59 || next == 44
        guard nextOK, !inComment || !isQuote else { return false }
        if isQuote {
            if isWord(prev) || prev == 92 || prev == c { return false }
            if count(c, in: beforeCaret) % 2 == 1 { return false }
        }
        let text = String(utf16CodeUnits: [c, close], count: 2)
        if shouldChangeText(in: sel, replacementString: text) {
            textStorage?.replaceCharacters(in: sel, with: text)
            setSelectedRange(NSRange(location: sel.location + 1, length: 0))
            didChangeText()
        }
        if c == 40 { updateSignatureHelp(request: true, open: true) }
        cancelCompletion()
        return true
    }

    /// The file's indent, worked out from its lines when it's loaded: a tab, or 2, 4 or 8 spaces.
    private(set) var indentUnit = "  "

    static func detectIndent(_ ns: NSString) -> String {
        var tabs = 0, spaced = 0
        var deltas: [Int: Int] = [:]
        var previous = 0
        var start = 0, lines = 0
        let n = ns.length
        while start < n, lines < 3000 {
            var end = start
            while end < n, ns.character(at: end) != 10 { end += 1 }
            var k = start, width = 0
            let first = start < end ? ns.character(at: start) : 0
            while k < end, ns.character(at: k) == 32 { k += 1; width += 1 }
            let blank = k >= end || ns.character(at: k) == 10
            if !blank {
                if first == 9 { tabs += 1 }
                else if width > 0 {
                    spaced += 1
                    let d = width - previous
                    if d > 0, d <= 8 { deltas[d, default: 0] += 1 }
                }
                if first != 9 { previous = width }
            }
            start = end + 1; lines += 1
        }
        if tabs > spaced { return "\t" }
        let best = [2, 4, 8, 3].max { (deltas[$0] ?? 0) < (deltas[$1] ?? 0) } ?? 2
        return (deltas[best] ?? 0) > 0 ? String(repeating: " ", count: best) : "  "
    }

    /// The indent of the line holding the bracket that a closer at `location` would close: scans back,
    /// counting brackets and skipping strings and comments line by line. nil if there's none nearby.
    func openerIndent(before location: Int, closing: Character) -> String? {
        let open: unichar = closing == "}" ? 123 : (closing == ")" ? 40 : 91)
        let close: unichar = closing == "}" ? 125 : (closing == ")" ? 41 : 93)
        let ns = string as NSString
        var depth = 0
        var l = line(at: max(0, location - 1))
        if location == 0 { return nil }
        var scanned = 0
        while l >= 1, scanned < 4000 {
            let lr = rangeOfLine(l)
            let limit = min(NSMaxRange(lr), location)
            // Brackets on this line outside strings and // comments, left to right.
            var marks: [(Int, Bool)] = []
            var i = lr.location
            var quote: unichar = 0
            while i < limit {
                let c = ns.character(at: i)
                if quote != 0 {
                    if c == 92 { i += 2; continue }
                    if c == quote { quote = 0 }
                } else if c == 34 || c == 39 {
                    quote = c
                } else if c == 47, i + 1 < limit, ns.character(at: i + 1) == 47 {
                    break
                } else if c == open {
                    marks.append((i, true))
                } else if c == close {
                    marks.append((i, false))
                }
                i += 1
            }
            for (_, isOpen) in marks.reversed() {
                if isOpen {
                    if depth == 0 {
                        let text = ns.substring(with: lr)
                        return String(text.prefix { $0 == " " || $0 == "\t" })
                    }
                    depth -= 1
                } else {
                    depth += 1
                }
            }
            l -= 1; scanned += 1
        }
        return nil
    }

    override func deleteBackward(_ sender: Any?) {
        let wasOpen = completion.isVisible
        // Backspace inside an empty pair, (|), deletes both halves.
        let sel = selectedRange(), ns = string as NSString
        if autoPairs, sel.length == 0, sel.location > 0, sel.location < ns.length,
           let close = Self.pairs[ns.character(at: sel.location - 1)], close == ns.character(at: sel.location) {
            let r = NSRange(location: sel.location - 1, length: 2)
            if shouldChangeText(in: r, replacementString: "") {
                textStorage?.replaceCharacters(in: r, with: "")
                setSelectedRange(NSRange(location: r.location, length: 0))
                didChangeText()
            }
            if wasOpen { triggerCompletion(force: false) }
            return
        }
        super.deleteBackward(sender)
        // The shorter name can match things the list didn't have: ask again.
        if wasOpen { triggerCompletion(force: false) } else { completionTask?.cancel() }
    }

    func toggleComment() {
        let marker = language == .c || language == .javascript ? "//" : nil
        guard let marker else { return }
        let ns = string as NSString
        let sel = selectedRange()
        let first = line(at: sel.location), last = line(at: max(sel.location, NSMaxRange(sel) - (sel.length > 0 ? 1 : 0)))
        let lines = (first...last).map { ns.substring(with: rangeOfLine($0)) }
        let allCommented = lines.allSatisfy { $0.trimmingCharacters(in: .whitespaces).hasPrefix(marker) || $0.trimmingCharacters(in: .whitespaces).isEmpty }
        let minIndent = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.map { $0.prefix { $0 == " " }.count }.min() ?? 0
        let newLines = lines.map { l -> String in
            if l.trimmingCharacters(in: .whitespaces).isEmpty { return l }
            if allCommented {
                guard let r = l.range(of: marker) else { return l }
                var out = l
                out.removeSubrange(r)
                if out[r.lowerBound...].hasPrefix(" ") { out.remove(at: r.lowerBound) }
                return out
            }
            let idx = l.index(l.startIndex, offsetBy: minIndent)
            return String(l[..<idx]) + marker + " " + l[idx...]
        }
        let full = NSRange(location: lineStarts[first - 1], length: NSMaxRange(rangeOfLine(last)) - lineStarts[first - 1])
        replace(full, with: newLines.joined(separator: "\n"))
        setSelectedRange(NSRange(location: full.location, length: (newLines.joined(separator: "\n") as NSString).length))
    }

    func shiftLines(right: Bool) {
        let ns = string as NSString
        let sel = selectedRange()
        let first = line(at: sel.location), last = line(at: max(sel.location, NSMaxRange(sel) - (sel.length > 0 ? 1 : 0)))
        let lines = (first...last).map { ns.substring(with: rangeOfLine($0)) }
        let unit = indentUnit
        let out = lines.map { l -> String in
            if right { return l.isEmpty ? l : unit + l }
            if l.hasPrefix("\t") { return String(l.dropFirst()) }
            let n = min(unit == "\t" ? 4 : unit.count, l.prefix { $0 == " " }.count)
            return String(l.dropFirst(n))
        }
        let full = NSRange(location: lineStarts[first - 1], length: NSMaxRange(rangeOfLine(last)) - lineStarts[first - 1])
        replace(full, with: out.joined(separator: "\n"))
        setSelectedRange(NSRange(location: full.location, length: (out.joined(separator: "\n") as NSString).length))
    }

    /// Undoable replacement.
    func replace(_ range: NSRange, with text: String) {
        guard shouldChangeText(in: range, replacementString: text) else { return }
        textStorage?.replaceCharacters(in: range, with: text)
        didChangeText()
    }

    // MARK: - Completion

    /// A character of an identifier ("$" too, in JavaScript).
    func isNameCharacter(_ c: unichar) -> Bool {
        guard let u = UnicodeScalar(c) else { return false }
        return CharacterSet.alphanumerics.contains(u) || c == 95 || (language == .javascript && c == 36)
    }

    func wordRangeBeforeCursor() -> NSRange {
        let ns = string as NSString
        var start = selectedRange().location
        while start > 0, isNameCharacter(ns.character(at: start - 1)) { start -= 1 }
        return NSRange(location: start, length: selectedRange().location - start)
    }

    /// True right after a "." or "->".
    private func isMemberAccess(before location: Int) -> Bool {
        let ns = string as NSString
        guard location >= 1 else { return false }
        let c = ns.character(at: location - 1)
        return c == 46 || (c == 62 && location >= 2 && ns.character(at: location - 2) == 45)
    }

    /// For JS, the dotted expression before the cursor ("render.dr").
    func dottedPrefixBeforeCursor() -> String {
        let ns = string as NSString
        var start = selectedRange().location
        while start > 0 {
            let c = ns.character(at: start - 1)
            guard let u = UnicodeScalar(c), CharacterSet.alphanumerics.contains(u) || c == 95 || c == 36 || c == 46 else { break }
            start -= 1
        }
        return ns.substring(with: NSRange(location: start, length: selectedRange().location - start))
    }

    func triggerCompletion(force: Bool) {
        guard UserDefaults.standard.object(forKey: "autocomplete") as? Bool ?? true || force else { return }
        let word = wordRangeBeforeCursor()
        let ns = string as NSString
        if !force {
            // Suggest from the first letter of a name, or right after "." / "->"; never inside a number.
            let inNumber = word.length > 0 && (48...57).contains(ns.character(at: word.location))
            if inNumber || (word.length == 0 && !isMemberAccess(before: word.location)) { cancelCompletion(); return }
        }
        completionTask?.cancel()
        let loc = selectedRange().location
        let line = self.line(at: loc)
        let character = loc - lineStarts[line - 1]
        let prefix = language == .javascript ? dottedPrefixBeforeCursor() : ns.substring(with: word)
        let edits = editCount
        completionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(force ? 0 : 60))
            guard let self, !Task.isCancelled, let host = self.host else { return }
            let items = await host.textView(self, completionsFor: prefix, line: line - 1, character: character)
            // Drop a reply that's no longer about what's on screen: the text changed, the caret moved,
            // the editor lost focus, or Vim left insert mode.
            guard !Task.isCancelled, self.editCount == edits, self.selectedRange() == NSRange(location: loc, length: 0),
                  self.window?.firstResponder === self, !self.vimEnabled || self.vim.mode == .insert else { return }
            self.completion.show(items: items, anchor: word.location)
        }
    }

    /// Closes the list and drops any reply still on its way.
    func cancelCompletion() {
        completionTask?.cancel()
        completion.hide()
    }

    /// The text a completion replaces: the whole name around the caret (mid-word too), plus whatever
    /// before it the server's edit covers (the "." that becomes "->").
    func completionRange(for item: CompletionItem) -> NSRange {
        let ns = string as NSString
        let word = wordRangeBeforeCursor()
        var end = NSMaxRange(word)
        while end < ns.length, isNameCharacter(ns.character(at: end)) { end += 1 }
        var start = word.location
        if let p = item.editStart, p.line >= 0, p.line < lineStarts.count {
            let s = lineStarts[p.line] + p.character
            if s < start, start - s <= 2 { start = s }
        }
        return NSRange(location: start, length: end - start)
    }

    func acceptCompletion(_ item: CompletionItem) {
        completionTask?.cancel()
        isInsertingCompletion = true
        defer { isInsertingCompletion = false }
        let range = completionRange(for: item)
        var text = item.insertText
        var caretBack = 0
        let ns = string as NSString
        let nextIsParen = NSMaxRange(range) < ns.length && ns.character(at: NSMaxRange(range)) == 40
        if item.isCallable, !nextIsParen, language == .c || language == .javascript {
            // The caret goes between the parentheses, or after them when there's nothing to pass.
            text += "()"; caretBack = item.takesNoArguments ? 0 : 1
        }
        if shouldChangeText(in: range, replacementString: text) {
            textStorage?.replaceCharacters(in: range, with: text)
            setSelectedRange(NSRange(location: range.location + (text as NSString).length - caretBack, length: 0))
            didChangeText()
        }
        if item.isCallable, caretBack == 1 || nextIsParen { updateSignatureHelp(request: true, open: true) }
    }

    // MARK: - Parameter hints

    /// The "(" of the innermost call the caret is inside, and which argument it's on (top-level commas
    /// before the caret). Strings, chars and comments on the way are skipped; nil outside any call.
    func enclosingCall() -> (open: Int, argument: Int)? {
        let ns = string as NSString
        let caret = selectedRange().location
        guard selectedRange().length == 0, caret <= ns.length else { return nil }
        let lowest = max(0, caret - 4000)
        var depth = 0, commas = 0, i = caret - 1
        while i >= lowest {
            let c = ns.character(at: i)
            switch c {
            case 34, 39:   // skip back over a string or char literal (they never span lines)
                var j = i - 1
                while j >= lowest, ns.character(at: j) != 10, !(ns.character(at: j) == c && (j == 0 || ns.character(at: j - 1) != 92)) { j -= 1 }
                // No opening quote on this line: this one opens a string still being typed; carry on past it.
                if j >= lowest, ns.character(at: j) == c { i = j }
            case 41, 93, 125: depth += 1                                  // ) ] }
            case 40, 91:                                                  // ( [
                if depth == 0 { return c == 40 ? (i, commas) : nil }
                depth -= 1
            case 123:                                                     // {
                if depth == 0 { return nil }
                depth -= 1
            case 59: if depth == 0 { return nil }                         // ;
            case 44: if depth == 0 { commas += 1 }                        // ,
            default: break
            }
            i -= 1
        }
        return nil
    }

    /// Shows or refreshes the hint. The argument highlight moves locally at once; clangd's answer
    /// (exact overloads and types) follows. `open` lets it appear when it isn't already up.
    func updateSignatureHelp(request: Bool, open: Bool = false) {
        guard language == .c, !vimEnabled || vim.mode == .insert, let call = enclosingCall() else { hideSignatureHelp(); return }
        guard open || signatureHelp.isVisible else { return }
        if var help = lastSignature, signatureHelp.isVisible || open, signatureHelp.callStart == call.open {
            help.activeParameter = call.argument
            lastSignature = help
            signatureHelp.show(help, callStart: call.open)
        }
        guard request else { return }
        let loc = selectedRange().location
        let l = line(at: loc)
        let character = loc - lineStarts[l - 1]
        signatureTask?.cancel()
        signatureTask = Task { @MainActor [weak self] in
            guard let self, let host = self.host else { return }
            let help = await host.textView(self, signatureHelpAt: l - 1, character: character)
            guard !Task.isCancelled, self.window?.firstResponder === self,
                  let now = self.enclosingCall(), now.open == call.open else { return }
            guard var help else { self.hideSignatureHelp(); return }
            help.activeParameter = now.argument
            self.lastSignature = help
            self.signatureHelp.show(help, callStart: now.open)
        }
    }

    func hideSignatureHelp() {
        signatureTask?.cancel()
        lastSignature = nil
        signatureHelp.hide()
    }

    // MARK: - Mouse

    override func mouseDown(with event: NSEvent) {
        hideDataTip()
        hideSymbolHover()
        cancelCompletion()
        hideSignatureHelp()
        if event.modifierFlags.contains(.option) {
            let point = convert(event.locationInWindow, from: nil)
            let idx = characterIndexForInsertion(at: point)
            let ns = string as NSString
            var s = idx, e = idx
            func isWord(_ c: unichar) -> Bool { (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c == 46 }
            while s > 0, isWord(ns.character(at: s - 1)) { s -= 1 }
            while e < ns.length, isWord(ns.character(at: e)) { e += 1 }
            guard e > s, let lm = layoutManager, let tc = textContainer else { return }
            var word = ns.substring(with: NSRange(location: s, length: e - s))
            // "Pebble.sendAppMessage" stays dotted for JS; C member access falls back to the last part.
            if language == .c, let last = word.split(separator: ".").last { word = String(last) }
            let rect = lm.boundingRect(forGlyphRange: lm.glyphRange(forCharacterRange: NSRange(location: s, length: e - s), actualCharacterRange: nil), in: tc)
                .offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
            host?.textView(self, quickHelpFor: word, at: rect)
            return
        }
        if event.modifierFlags.contains(.command) {
            let point = convert(event.locationInWindow, from: nil)
            let idx = characterIndexForInsertion(at: point)
            setSelectedRange(NSRange(location: idx, length: 0))
            jumpToDefinition()
            return
        }
        super.mouseDown(with: event)
        if vimEnabled { vim.didClick() }
    }

    // MARK: - Symbol hover

    /// The identifier under a point in this view, if the point is really on it (not past a line's end).
    private func identifier(at point: NSPoint) -> NSRange? {
        guard let lm = layoutManager, let tc = textContainer, (string as NSString).length > 0 else { return nil }
        let p = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        var fraction: CGFloat = 0
        let glyph = lm.glyphIndex(for: p, in: tc, fractionOfDistanceThroughGlyph: &fraction)
        guard lm.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: tc).insetBy(dx: -1, dy: -1).contains(p) else { return nil }
        let ns = string as NSString
        let idx = lm.characterIndexForGlyph(at: glyph)
        func isWord(_ c: unichar) -> Bool { (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 }
        guard idx < ns.length, isWord(ns.character(at: idx)) else { return nil }
        var s = idx, e = idx
        while s > 0, isWord(ns.character(at: s - 1)) { s -= 1 }
        while e < ns.length, isWord(ns.character(at: e)) { e += 1 }
        let first = ns.character(at: s)
        guard !(first >= 48 && first <= 57) else { return nil }   // a number
        return NSRange(location: s, length: e - s)
    }

    private func symbolHover(_ event: NSEvent) {
        guard language == .c, window?.isKeyWindow == true, !completion.isVisible else { hideSymbolHover(); return }
        let point = convert(event.locationInWindow, from: nil)
        guard let word = identifier(at: point) else { hideSymbolHover(); return }
        hoverOver(word)
    }

    /// Starts the hover for an identifier (the mouse path, and the automation's "hover" check).
    func hoverOver(_ word: NSRange) {
        if word == hoverWord { return }            // still on the same word: leave the card (or the wait) alone
        hideSymbolHover()
        hoverWord = word
        let name = (string as NSString).substring(with: word)
        let l = line(at: word.location)
        let character = word.location - lineStarts[l - 1]
        hoverTask = Task { [weak self] in
            // A short rest first, so sweeping the pointer across code doesn't flash cards.
            try? await Task.sleep(for: .milliseconds(name.count > 2 ? 220 : 400))
            guard let self, !Task.isCancelled, self.hoverWord == word else { return }
            var info = self.hoverCache[name]
            if info == nil {
                info = await self.host?.textView(self, hoverFor: name, line: l - 1, character: character)
                if let info, info.fromSDK { self.hoverCache[name] = info }
            }
            PerfLog.note("hover \(name) -> \(info?.kind ?? "nil") \(info?.location ?? "")", since: CACurrentMediaTime())
            guard !Task.isCancelled, self.hoverWord == word, let info, let lm = self.layoutManager, let tc = self.textContainer else { return }
            let rect = lm.boundingRect(forGlyphRange: lm.glyphRange(forCharacterRange: word, actualCharacterRange: nil), in: tc)
                .offsetBy(dx: self.textContainerOrigin.x, dy: self.textContainerOrigin.y)
            self.hover.textView = self
            self.hover.show(info, wordRange: word, wordRect: rect, theme: self.theme)
        }
    }

    func hideSymbolHover() {
        hoverTask?.cancel()
        hoverTask = nil
        hoverWord = nil
        hover.hide()
    }

    /// The project's own declarations can change as you type, so they're looked up again.
    func forgetHoverCache() { hoverCache.removeAll() }

    override func scrollWheel(with event: NSEvent) {
        hideSymbolHover()
        super.scrollWheel(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        hideSymbolHover()
    }

    func jumpToDefinition() {
        let loc = selectedRange().location
        let l = line(at: loc)
        host?.textViewJumpToDefinition(self, line: l - 1, character: loc - lineStarts[l - 1])
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        hoverTimer?.invalidate()
        if debugLine == nil { hideDataTip(); symbolHover(event); return }
        hideSymbolHover()
        guard language == .c else { hideDataTip(); return }
        let point = convert(event.locationInWindow, from: nil)
        hoverTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.showDataTip(at: point) }
        }
    }

    /// While paused, hovering a variable shows its value (like Xcode's data tips).
    private func showDataTip(at point: NSPoint) {
        guard let lm = layoutManager, let tc = textContainer else { return }
        var fraction: CGFloat = 0
        let p = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        let glyph = lm.glyphIndex(for: p, in: tc, fractionOfDistanceThroughGlyph: &fraction)
        let idx = lm.characterIndexForGlyph(at: glyph)
        let ns = string as NSString
        guard idx < ns.length else { return }
        let glyphRect = lm.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: tc)
        guard glyphRect.insetBy(dx: -2, dy: -2).contains(p) else { return }
        // Expand to an expression like s_layer, tick_time->tm_hour, bounds.size.w
        var start = idx, end = idx
        func isExprChar(_ c: unichar) -> Bool {
            guard let u = UnicodeScalar(c) else { return false }
            return CharacterSet.alphanumerics.contains(u) || c == 95
        }
        while start > 0, isExprChar(ns.character(at: start - 1)) || ns.character(at: start - 1) == 46
                || (ns.character(at: start - 1) == 62 && start > 1 && ns.character(at: start - 2) == 45) {
            start -= ns.character(at: start - 1) == 62 ? 2 : 1
        }
        while end < ns.length, isExprChar(ns.character(at: end)) { end += 1 }
        guard end > start else { return }
        let expr = ns.substring(with: NSRange(location: start, length: end - start))
        guard let first = expr.unicodeScalars.first, !CharacterSet.decimalDigits.contains(first),
              !SyntaxHighlighter.cKeywords.contains(expr) else { return }
        Task { @MainActor [weak self] in
            guard let self, let value = await self.host?.textView(self, evaluate: expr) else { return }
            let rect = lm.boundingRect(forGlyphRange: lm.glyphRange(forCharacterRange: NSRange(location: start, length: end - start), actualCharacterRange: nil), in: tc)
                .offsetBy(dx: self.textContainerOrigin.x, dy: self.textContainerOrigin.y)
            self.presentDataTip(expr: expr, value: value, rect: rect)
        }
    }

    private func presentDataTip(expr: String, value: String, rect: NSRect) {
        hideDataTip()
        let pop = NSPopover()
        pop.behavior = .transient
        pop.animates = true
        pop.contentViewController = DataTipController(expression: expr, value: value)
        pop.show(relativeTo: rect, of: self, preferredEdge: .maxY)
        dataTip = pop
    }

    func hideDataTip() {
        hoverTimer?.invalidate()
        dataTip?.close()
        dataTip = nil
    }
}

final class DataTipController: NSViewController {
    let expression: String, value: String
    init(expression: String, value: String) { self.expression = expression; self.value = value; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError() }
    override func loadView() {
        let name = NSTextField(labelWithString: expression)
        name.font = .monospacedSystemFont(ofSize: 12, weight: .semibold)
        name.textColor = .secondaryLabelColor
        let val = NSTextField(labelWithString: value)
        val.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        val.textColor = .labelColor
        val.isSelectable = true
        val.lineBreakMode = .byTruncatingTail
        val.preferredMaxLayoutWidth = 420
        let stack = NSStackView(views: [name, val])
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        view = stack
    }
}

extension NSImage {
    func tinted(_ color: NSColor) -> NSImage {
        let img = self.copy() as! NSImage
        img.lockFocus()
        color.set()
        NSRect(origin: .zero, size: img.size).fill(using: .sourceAtop)
        img.unlockFocus()
        img.isTemplate = false
        return img
    }
}

/// Lines wrap, so the editor never scrolls sideways. On macOS 26 the line-number gutter floats over the
/// clip view instead of beside it, and the text only clears it because the clip's x origin sits at minus
/// the gutter's width; scrollRangeToVisible and the find indicator could reset that to 0 and hide the
/// start of every line under the gutter. The x origin is pinned to whatever clears the gutter.
final class VerticalOnlyClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var r = super.constrainBoundsRect(proposedBounds)
        r.origin.x = -gutterOverlap
        return r
    }

    override func setBoundsOrigin(_ newOrigin: NSPoint) {
        super.setBoundsOrigin(NSPoint(x: -gutterOverlap, y: newOrigin.y))
    }

    override func scroll(to newOrigin: NSPoint) {
        super.scroll(to: NSPoint(x: -gutterOverlap, y: newOrigin.y))
    }

    /// The text view itself always starts at x = 0. Resizes while a restored project opens at launch
    /// could leave it at a large negative x: the whole file drawn off to the left, an apparently
    /// empty editor.
    override func viewFrameChanged(_ notification: Notification) {
        if let doc = documentView, doc.frame.minX != 0 {
            doc.setFrameOrigin(NSPoint(x: 0, y: doc.frame.minY))
        }
        super.viewFrameChanged(notification)
    }

    override func layout() {
        super.layout()
        if let doc = documentView, doc.frame.minX != 0 { doc.setFrameOrigin(NSPoint(x: 0, y: doc.frame.minY)) }
    }

    private var gutterOverlap: CGFloat {
        guard let ruler = enclosingScrollView?.verticalRulerView, enclosingScrollView?.rulersVisible == true else { return 0 }
        return max(0, ruler.frame.maxX - frame.minX)
    }
}
