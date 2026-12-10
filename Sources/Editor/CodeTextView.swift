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
}

final class CodeTextView: NSTextView {
    weak var host: CodeTextViewHost?
    var language: Language = .c
    var theme = EditorTheme.dark { didSet { applyTheme() } }
    let vim = VimEngine()
    var vimEnabled: Bool { UserDefaults.standard.object(forKey: "vimMode") as? Bool ?? true }

    // Decorations, set by the editor coordinator.
    var breakpointLines: Set<Int> = [] { didSet { if oldValue != breakpointLines { refreshDecorations() } } }
    var breakpointsActive = true { didSet { if oldValue != breakpointsActive { refreshDecorations() } } }
    var debugLine: Int? { didSet { if oldValue != debugLine { refreshDecorations() } } }
    var diagnostics: [Diagnostic] = [] { didSet { if oldValue != diagnostics { refreshDecorations() } } }

    private(set) var lineStarts: [Int] = [0]
    private let completion = CompletionController()
    private var completionTask: Task<Void, Never>?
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
        layoutManager?.allowsNonContiguousLayout = false
        let tracking = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(tracking)
    }

    func applyTheme() {
        backgroundColor = theme.background
        insertionPointColor = theme.cursor
        selectedTextAttributes = [.backgroundColor: theme.selection]
        typingAttributes = [.font: EditorTheme.font, .foregroundColor: theme.text, .paragraphStyle: paragraphStyle]
        defaultParagraphStyle = paragraphStyle
        enclosingScrollView?.backgroundColor = theme.background
        highlightNow()
        enclosingScrollView?.verticalRulerView?.needsDisplay = true
    }

    private var paragraphStyle: NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.lineHeightMultiple = 1.18
        let tab = (" " as NSString).size(withAttributes: [.font: EditorTheme.font]).width * 2
        p.defaultTabInterval = tab
        p.tabStops = []
        return p
    }

    var charWidth: CGFloat { ("M" as NSString).size(withAttributes: [.font: EditorTheme.font]).width }

    func setText(_ text: String) {
        string = text
        recomputeLineStarts()
        textStorage?.addAttribute(.paragraphStyle, value: paragraphStyle, range: NSRange(location: 0, length: (string as NSString).length))
        highlightNow()
        setSelectedRange(NSRange(location: 0, length: 0))
        scrollRangeToVisible(NSRange(location: 0, length: 0))
        undoManager?.removeAllActions()
    }

    // MARK: - Highlighting

    func highlightNow() {
        guard let storage = textStorage else { return }
        SyntaxHighlighter(language: language).apply(to: storage, theme: theme)
        storage.addAttribute(.paragraphStyle, value: paragraphStyle, range: NSRange(location: 0, length: storage.length))
    }

    override func didChangeText() {
        super.didChangeText()
        recomputeLineStarts()
        highlightNow()
        host?.textViewDidChange(self)
        refreshDecorations()
    }

    func recomputeLineStarts() {
        var starts = [0]
        let units = Array(string.utf16)
        for (i, c) in units.enumerated() where c == 10 { starts.append(i + 1) }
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
    }

    override func becomeFirstResponder() -> Bool { needsDisplay = true; return super.becomeFirstResponder() }
    override func resignFirstResponder() -> Bool {
        completion.hide()
        needsDisplay = true
        return super.resignFirstResponder()
    }

    // MARK: - Keys

    override func keyDown(with event: NSEvent) {
        hideDataTip()
        if completion.isVisible, completion.handle(event) { return }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods.contains(.control), event.charactersIgnoringModifiers == " " {
            triggerCompletion(force: true); return
        }
        if vimEnabled, vim.handle(event) { return }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        if mods == .command, event.charactersIgnoringModifiers == "/" { toggleComment(); return true }
        if mods == .command, event.charactersIgnoringModifiers == "]" { shiftLines(right: true); return true }
        if mods == .command, event.charactersIgnoringModifiers == "[" { shiftLines(right: false); return true }
        return super.performKeyEquivalent(with: event)
    }

    private var isInsertingCompletion = false

    override func insertText(_ string: Any, replacementRange: NSRange) {
        let s = (string as? String) ?? (string as? NSAttributedString)?.string ?? ""
        // Typing a closing brace on a blank line outdents it to match its opening line.
        if s == "}" {
            let lr = rangeOfLine(currentLine)
            let lineText = (self.string as NSString).substring(with: lr)
            if lineText.trimmingCharacters(in: .whitespaces).isEmpty, lineText.count >= 2,
               selectedRange().location == NSMaxRange(lr) {
                let target = NSRange(location: lr.location, length: lr.length)
                let indent = String(lineText.dropLast(2))
                if shouldChangeText(in: target, replacementString: indent + "}") {
                    textStorage?.replaceCharacters(in: target, with: indent + "}")
                    setSelectedRange(NSRange(location: target.location + indent.count + 1, length: 0))
                    didChangeText()
                }
                return
            }
        }
        super.insertText(string, replacementRange: replacementRange)
        if isInsertingCompletion { return }
        if let last = s.unicodeScalars.last, s.count == 1 {
            if CharacterSet.alphanumerics.contains(last) || last == "_" { triggerCompletion(force: false) }
            else if last == "." || (last == ">" && previousChar(offset: 2) == "-") { triggerCompletion(force: true) }
            else { completion.hide() }
        }
    }

    private func previousChar(offset: Int) -> Character? {
        let loc = selectedRange().location - offset
        guard loc >= 0, loc < (string as NSString).length else { return nil }
        return Character(UnicodeScalar((string as NSString).character(at: loc)) ?? " ")
    }

    override func insertNewline(_ sender: Any?) {
        completion.hide()
        let ns = string as NSString
        let lr = rangeOfLine(currentLine)
        let before = ns.substring(with: NSRange(location: lr.location, length: selectedRange().location - lr.location))
        var indent = String(before.prefix { $0 == " " || $0 == "\t" })
        let trimmed = before.trimmingCharacters(in: .whitespaces)
        if trimmed.hasSuffix("{") || trimmed.hasSuffix("(") || trimmed.hasSuffix("[") { indent += "  " }
        super.insertNewline(sender)
        if !indent.isEmpty { insertText(indent, replacementRange: selectedRange()) }
    }

    /// Esc / ⌥Esc: show completions, like Xcode (instead of AppKit's word list).
    override func complete(_ sender: Any?) { triggerCompletion(force: true) }

    override func insertTab(_ sender: Any?) {
        insertText("  ", replacementRange: selectedRange())
    }

    override func deleteBackward(_ sender: Any?) {
        super.deleteBackward(sender)
        if completion.isVisible { completion.refilter() }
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
        let out = lines.map { l -> String in
            if right { return l.isEmpty ? l : "  " + l }
            let n = min(2, l.prefix { $0 == " " }.count)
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

    func wordRangeBeforeCursor() -> NSRange {
        let ns = string as NSString
        var start = selectedRange().location
        while start > 0 {
            let c = ns.character(at: start - 1)
            guard let u = UnicodeScalar(c), CharacterSet.alphanumerics.contains(u) || c == 95 || (language == .javascript && c == 36) else { break }
            start -= 1
        }
        return NSRange(location: start, length: selectedRange().location - start)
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
        if !force && word.length < 2 { completion.hide(); return }
        completionTask?.cancel()
        let loc = selectedRange().location
        let line = self.line(at: loc)
        let character = loc - lineStarts[line - 1]
        let prefix = language == .javascript ? dottedPrefixBeforeCursor() : (string as NSString).substring(with: word)
        completionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(force ? 0 : 60))
            guard let self, !Task.isCancelled, let host = self.host else { return }
            let items = await host.textView(self, completionsFor: prefix, line: line - 1, character: character)
            guard !Task.isCancelled, self.selectedRange().location == loc else { return }
            self.completion.show(items: items)
        }
    }

    func acceptCompletion(_ item: CompletionItem) {
        isInsertingCompletion = true
        defer { isInsertingCompletion = false }
        let range = wordRangeBeforeCursor()
        var text = item.insertText
        var caretBack = 0
        let ns = string as NSString
        let nextIsParen = NSMaxRange(range) < ns.length && ns.character(at: NSMaxRange(range)) == 40
        if item.isCallable, !nextIsParen, language == .c || language == .javascript {
            text += "()"; caretBack = 1
        }
        if shouldChangeText(in: range, replacementString: text) {
            textStorage?.replaceCharacters(in: range, with: text)
            setSelectedRange(NSRange(location: range.location + (text as NSString).length - caretBack, length: 0))
            didChangeText()
        }
    }

    // MARK: - Mouse

    override func mouseDown(with event: NSEvent) {
        hideDataTip()
        completion.hide()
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

    func jumpToDefinition() {
        let loc = selectedRange().location
        let l = line(at: loc)
        host?.textViewJumpToDefinition(self, line: l - 1, character: loc - lineStarts[l - 1])
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        hoverTimer?.invalidate()
        guard language == .c, debugLine != nil else { hideDataTip(); return }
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
