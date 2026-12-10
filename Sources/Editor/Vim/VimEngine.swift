import AppKit

/// Modal Vim editing on top of NSTextView.
///
/// Normal-mode commands are parsed as ["x] [count] operator [count] motion | ["x] [count] command.
/// Motions, operators and text objects follow Vim's own algorithms (normal.c, ops.c, search.c,
/// textobject.c) closely; Tests/vim runs the same keys through real Vim and compares the results.
///
/// Positions are UTF-16 offsets. Vim lets the cursor sit one past the last character of a line
/// (its "NUL"); here that is the index of the line's newline, or the end of the text.
@MainActor
final class VimEngine {
    enum Mode: Equatable {
        case normal, insert, visual, visualLine
        var usesBlockCursor: Bool { self != .insert }
        var label: String {
            switch self {
            case .normal: "NORMAL"
            case .insert: "INSERT"
            case .visual: "VISUAL"
            case .visualLine: "VISUAL LINE"
            }
        }
    }

    struct KeyInput {
        let characters: String
        let charactersIgnoringModifiers: String
        let keyCode: UInt16
        let modifiers: NSEvent.ModifierFlags
        init(_ e: NSEvent) {
            characters = e.characters ?? ""
            charactersIgnoringModifiers = e.charactersIgnoringModifiers ?? ""
            keyCode = e.keyCode
            modifiers = e.modifierFlags
        }
        init(characters: String, keyCode: UInt16 = 0x7f, modifiers: NSEvent.ModifierFlags = []) {
            self.characters = characters
            charactersIgnoringModifiers = characters
            self.keyCode = keyCode
            self.modifiers = modifiers
        }
        static let enter = KeyInput(characters: "\r", keyCode: 36)
    }

    weak var textView: CodeTextView?
    private(set) var mode: Mode = .normal
    private(set) var commandLine: String?
    private(set) var message: String?
    private(set) var register = (text: "", linewise: false)
    /// The system clipboard; tests swap in a private pasteboard.
    var pasteboard: NSPasteboard = .general
    /// Tests turn the error beep off.
    var beepsEnabled = true

    private var pending: [String] = []
    private var pendingInputs: [KeyInput] = []
    private var lastSearch: (pattern: String, forward: Bool)?
    private var lastFind: (char: unichar, forward: Bool, till: Bool)?
    private var lastSubstitute: (pattern: String, replacement: String, flags: String)?
    /// Vim's "curswant": the column j/k aim for. Int.max means end of line.
    private var curswant = 0
    private var visualAnchor = 0
    private var visualHead = 0
    private var lastVisual: (anchor: Int, head: Int, mode: Mode)?
    /// Line numbers of the '< and '> marks.
    private var visualMarks: (first: Int, last: Int)?
    private var lastPasteboardChange = -1

    // Repeat (".") state.
    private struct VisualExtent { var mode: Mode; var lines: Int; var col: Int }
    private struct Change { var keys: [KeyInput]; var count: Int?; var visual: VisualExtent? }
    private var lastChange: Change?
    private var recording: Change?          // a change that continues in insert mode
    private var countRanges: [Range<Int>] = []
    private var parsedCount: Int?
    private var replaying = false

    // Insert session state.
    private var insertTyped: [KeyInput] = []
    private var insertRepeat = 1
    private var insertOpensLines = false
    private var feedingInsert = false
    private var autoIndented = false
    private var lastInsert: (line: Int, col: Int)?

    // Undo state.
    private var undoGroupOpen = false
    private var hintRegistered = false
    private var commandStart = (line: 1, col: 0)
    private var undoHint: (line: Int, col: Int)?
    private var executing = false

    // An operator waiting for a "/" or "?" search to finish.
    private struct PendingOperator { var op: String; var blackHole: Bool; var keys: [KeyInput]; var count: Int? }
    private var pendingOperator: PendingOperator?
    private var searchCount = 1

    var statusText: String {
        if let commandLine { return commandLine }
        if let message { return message }
        switch mode {
        case .insert: return "-- INSERT --"
        case .visual: return "-- VISUAL --"
        case .visualLine: return "-- VISUAL LINE --"
        case .normal: return ""
        }
    }
    var pendingText: String { pending.joined() }

    private var tv: CodeTextView { textView! }
    /// The live text (no copy).
    private var ns: NSString { tv.textStorage?.mutableString ?? (tv.string as NSString) }
    private var length: Int { ns.length }
    private var isVisual: Bool { mode == .visual || mode == .visualLine }
    private var cursor: Int { isVisual ? visualHead : tv.selectedRange().location }
    private var lineCount: Int { tv.lineStarts.count }

    // MARK: - Entry point

    func handle(_ event: NSEvent) -> Bool {
        guard textView != nil else { return false }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods.contains(.command) { return false }
        message = nil

        if commandLine != nil {
            executing = true
            handleCommandLine(event)
            executing = false
            notify()
            return true
        }

        if mode == .insert {
            let isEscape = event.keyCode == 53 || (mods.contains(.control) && ["[", "c"].contains(event.charactersIgnoringModifiers ?? ""))
            if isEscape {
                executing = true
                leaveInsert(esc: KeyInput(event))
                executing = false
                notify()
                return true
            }
            if !feedingInsert {
                // (Re)open the insert's undo group if it isn't open, e.g. after a click or ⌘Z closed it.
                if !undoGroupOpen || tv.undoManager?.groupingLevel == 0 {
                    endInsertUndoGroup()
                    commandStart = position(tv.selectedRange().location)
                    hintRegistered = false
                    beginInsertUndoGroup()
                }
                insertTyped.append(KeyInput(event))
                if event.keyCode == 36 || event.keyCode == 76 { autoIndented = true }
            }
            return false
        }

        let key = keyName(event)
        if key.isEmpty { return true }
        if pending.isEmpty {
            commandStart = position(cursor)
            hintRegistered = false
        }
        pending.append(key)
        pendingInputs.append(KeyInput(event))
        executing = true
        let result = mode == .normal ? executeNormal() : executeVisual()
        executing = false
        if result != .incomplete {
            pending.removeAll()
            pendingInputs.removeAll()
            if result == .invalid { beep() }
        }
        notify()
        return true
    }

    func didClick() {
        if mode == .insert {
            endInsertUndoGroup()
            recording = nil
        } else {
            let sel = tv.selectedRange()
            if sel.length > 0 {
                // A mouse selection becomes a Visual selection.
                if mode != .visualLine { mode = .visual }
                visualAnchor = sel.location
                visualHead = max(sel.location, NSMaxRange(sel) - 1)
                updateVisualSelection()
            } else {
                mode = .normal
                clampCursor()
            }
            curswant = vcol(cursor)
        }
        pending.removeAll()
        pendingInputs.removeAll()
        notify()
    }

    func reset() {
        endInsertUndoGroup()
        mode = .normal
        pending.removeAll()
        pendingInputs.removeAll()
        commandLine = nil
        pendingOperator = nil
        recording = nil
        notify()
    }

    /// CodeTextView calls this whenever its text changes.
    func textDidChange() {
        guard textView != nil, let um = tv.undoManager, !um.isUndoing, !um.isRedoing else { return }
        guard executing || mode == .insert else { return }
        noteEdit()
    }

    /// The text view lost focus: don't hold the window's undo manager in a group meanwhile.
    func suspendInsertUndoGroup() {
        endInsertUndoGroup()
    }

    private func notify() {
        tv.needsDisplay = true
        tv.host?.textViewVimStatusChanged(tv)
    }

    private func beep() {
        if beepsEnabled { NSSound.beep() }
    }

    private func keyName(_ e: NSEvent) -> String {
        let mods = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        switch e.keyCode {
        case 123: return "<Left>"
        case 124: return "<Right>"
        case 125: return "<Down>"
        case 126: return "<Up>"
        case 36, 76: return "<CR>"
        case 51: return "<BS>"
        case 53: return "<Esc>"
        case 48: return "<Tab>"
        case 117: return "<Del>"
        case 115: return "<Home>"
        case 119: return "<End>"
        case 116: return "<PageUp>"
        case 121: return "<PageDown>"
        default: break
        }
        if mods.contains(.control), let c = e.charactersIgnoringModifiers?.lowercased(), !c.isEmpty { return "<C-\(c)>" }
        return e.characters ?? ""
    }

    // MARK: - Text helpers

    private func char(_ i: Int) -> unichar { i >= 0 && i < length ? ns.character(at: i) : 0 }
    private func lineNumber(_ pos: Int) -> Int { tv.line(at: pos) }
    private func startOfLine(_ line: Int) -> Int { tv.lineStarts[max(1, min(line, lineCount)) - 1] }
    private func endOfLine(_ line: Int) -> Int {   // the line's NUL: its newline, or the end of the text
        let l = max(1, min(line, lineCount))
        return l < lineCount ? tv.lineStarts[l] - 1 : length
    }
    private func lineLength(_ line: Int) -> Int { endOfLine(line) - startOfLine(line) }
    private func lineStart(_ pos: Int) -> Int { startOfLine(lineNumber(pos)) }
    private func lineEnd(_ pos: Int) -> Int { endOfLine(lineNumber(pos)) }
    private func column(_ pos: Int) -> Int { pos - lineStart(pos) }
    private func isLineEmpty(_ pos: Int) -> Bool { lineStart(pos) == lineEnd(pos) }
    private func lineText(_ line: Int) -> String {
        ns.substring(with: NSRange(location: startOfLine(line), length: lineLength(line)))
    }
    private func position(_ pos: Int) -> (line: Int, col: Int) { (lineNumber(pos), column(pos)) }
    private func isBlank(_ c: unichar) -> Bool { c == 32 || c == 9 }
    private func isWordChar(_ c: unichar) -> Bool {
        if c == 95 { return true }
        guard let u = UnicodeScalar(c) else { return false }
        return CharacterSet.alphanumerics.contains(u)
    }

    private func firstNonBlank(line: Int) -> Int {
        var i = startOfLine(line)
        let e = endOfLine(line)
        while i < e, isBlank(char(i)) { i += 1 }
        return i
    }
    private func firstNonBlank(_ pos: Int) -> Int { firstNonBlank(line: lineNumber(pos)) }

    /// Tab stops every two columns, as the editor draws them.
    static let tabStop = 2

    /// The screen column of `pos` on its line (tabs advance to the next tab stop).
    private func vcol(_ pos: Int) -> Int {
        var v = 0
        var i = lineStart(pos)
        while i < pos {
            v += char(i) == 9 ? Self.tabStop - v % Self.tabStop : 1
            i += 1
        }
        return v
    }

    /// Vim's coladvance(): the position at screen column `want` on `line`, clamped to the last
    /// character (or to the NUL when `oneMore`, as in Visual mode).
    private func coladvance(_ line: Int, _ want: Int, oneMore: Bool) -> Int {
        let s = startOfLine(line), e = endOfLine(line)
        let last = oneMore ? e : max(s, e - 1)
        var v = 0
        var i = s
        while i < last {
            v += char(i) == 9 ? Self.tabStop - v % Self.tabStop : 1
            if v > want { return i }
            i += 1
        }
        return last
    }

    /// True when everything before `pos` (and `extra` characters from it) on its line is white space.
    private func inIndent(_ pos: Int, extra: Int) -> Bool {
        let s = lineStart(pos), e = lineEnd(pos)
        var i = s
        while i < e, isBlank(char(i)) { i += 1 }
        return i - s >= pos - s + extra
    }

    /// Vim's character classes for word motions: 0 blank (and line ends), 1 punctuation, 2 word.
    private func cls(_ p: Int, _ big: Bool) -> Int {
        if p >= length || p == lineEnd(p) { return 0 }
        let c = char(p)
        if isBlank(c) { return 0 }
        if big { return 1 }
        return isWordChar(c) ? 2 : 1
    }

    /// Vim's inc(): 0 moved within the line, 2 moved onto the line's NUL, 1 moved to the next line, -1 at the end.
    private func inc(_ p: inout Int) -> Int {
        let e = lineEnd(p)
        if p < e { p += 1; return p == e ? 2 : 0 }
        if p < length { p += 1; return 1 }
        return -1
    }
    /// Vim's dec(): 0 moved within the line, 1 moved to the previous line's NUL, -1 at the start.
    private func dec(_ p: inout Int) -> Int {
        if p > lineStart(p) { p -= 1; return 0 }
        if p > 0 { p -= 1; return 1 }
        return -1
    }
    /// Like inc() but skips over line ends.
    @discardableResult private func incl(_ p: inout Int) -> Int {
        var r = inc(&p)
        if r >= 1, column(p) > 0 { r = inc(&p) }
        return r
    }
    /// Like dec() but skips over line ends.
    @discardableResult private func decl(_ p: inout Int) -> Int {
        var r = dec(&p)
        if r == 1, column(p) > 0 { r = dec(&p) }
        return r
    }

    // MARK: - Cursor

    /// Moves the cursor (the Visual head in Visual mode). In Normal mode the cursor can't rest
    /// on the NUL of a non-empty line.
    private func setCursor(_ pos: Int) {
        var p = max(0, min(pos, length))
        if isVisual {
            visualHead = p
            updateVisualSelection()
        } else {
            if mode == .normal, p == lineEnd(p), p > lineStart(p) { p -= 1 }
            tv.setSelectedRange(NSRange(location: p, length: 0))
        }
        tv.scrollRangeToVisible(NSRange(location: p, length: 0))
    }

    private func clampCursor() {
        let p = tv.selectedRange().location
        if p == lineEnd(p), p > lineStart(p) { tv.setSelectedRange(NSRange(location: p - 1, length: 0)) }
    }

    private func edit(_ range: NSRange, _ text: String) {
        bufferEmptiedByDelete = false
        tv.breakUndoCoalescing()
        tv.replace(range, with: text)
    }

    // MARK: - Undo

    /// Records, inside the current undo group, where the cursor was before the change, so that
    /// "u" and CTRL-R can put it back the way Vim does.
    private func noteEdit() {
        guard !hintRegistered, let um = tv.undoManager, um.isUndoRegistrationEnabled else { return }
        hintRegistered = true
        let hint = commandStart
        um.registerUndo(withTarget: self) { engine in
            MainActor.assumeIsolated { engine.restoreHint(hint) }
        }
    }

    private func restoreHint(_ hint: (line: Int, col: Int)) {
        undoHint = hint
        tv.undoManager?.registerUndo(withTarget: self) { engine in
            MainActor.assumeIsolated { engine.restoreHint(hint) }
        }
    }

    /// An insert session (and the command that started it) is one undo step.
    private func beginInsertUndoGroup() {
        guard !undoGroupOpen, let um = tv.undoManager, um.groupingLevel == 0 else { return }
        um.groupsByEvent = false
        um.beginUndoGrouping()
        undoGroupOpen = true
    }

    private func endInsertUndoGroup() {
        guard undoGroupOpen else { return }
        undoGroupOpen = false
        tv.breakUndoCoalescing()
        guard let um = tv.undoManager else { return }
        if um.groupingLevel > 0 { um.endUndoGrouping() }
        um.groupsByEvent = true
    }

    private func undoRedo(redo: Bool, count: Int) -> Bool {
        guard let um = tv.undoManager else { return false }
        for _ in 0..<count {
            guard redo ? um.canRedo : um.canUndo else {
                message = redo ? "Already at newest change" : "Already at oldest change"
                return false
            }
            let before = ns.copy() as! NSString   // a snapshot: tv.string bridges to the live storage
            undoHint = nil
            // NSUndoManager raises (and the app aborts) if undo runs with a nested group still open,
            // e.g. keys arriving faster than the run loop closes the typing group. Close them first.
            while um.groupingLevel > 1 { um.endUndoGrouping() }
            if redo { um.redo() } else { um.undo() }
            // The cursor goes to the first changed line, at the column it had before the change
            // when that was on this line (Vim's u_undoredo()).
            let after = ns
            var first = 0
            let n = min(before.length, after.length)
            while first < n, before.character(at: first) == after.character(at: first) { first += 1 }
            var line = lineNumber(min(first, length))
            if first == n, before.length == after.length, let h = undoHint { line = min(h.line, lineCount) }   // no visible change
            if let h = undoHint, h.line + 1 == line, line > 1 { line -= 1 }
            if let h = undoHint, h.line == line {
                tv.setSelectedRange(NSRange(location: min(startOfLine(line) + h.col, endOfLine(line)), length: 0))
                clampCursor()
            } else {
                tv.setSelectedRange(NSRange(location: firstNonBlank(line: line), length: 0))
            }
        }
        tv.scrollRangeToVisible(tv.selectedRange())
        curswant = vcol(cursor)
        return true
    }

    // MARK: - Motions

    struct Target {
        var pos: Int
        var linewise = false
        var inclusive = false
        var keepCurswant = false   // j/k: keep aiming for the remembered column
        var toEOL = false          // $: remember "end of line"
        var noAdjust = false       // <BS> over a line break with d/c: no exclusive adjustment
        var failed = false         // moved, but Vim beeps and cancels an operator
    }

    struct Region { var start: Int; var end: Int; var linewise: Bool; var inclusive: Bool }

    enum ParseResult { case incomplete, done, invalid }

    private func readCount(_ keys: [String], _ i: inout Int) -> Int? {
        var s = ""
        while i < keys.count, keys[i].count == 1, let d = keys[i].first, d.isASCII, d.isNumber, !(s.isEmpty && d == "0") {
            s.append(d); i += 1
        }
        return s.isEmpty ? nil : Int(s.prefix(9))
    }

    /// Parses the motion at keys[i...]. `op` is the pending operator, if any.
    private func parseMotion(_ keys: [String], _ i: inout Int, count: Int, hasCount: Bool, op: String?) -> (ParseResult, Target?) {
        guard i < keys.count else { return (.incomplete, nil) }
        let k = keys[i]
        i += 1
        let pos = cursor
        let visual = isVisual
        let line = lineNumber(pos)
        switch k {
        case "h", "<BS>", "<C-h>", "<Left>":
            var p = pos, noAdjust = false, n = count
            let wraps = k == "<BS>" || k == "<C-h>"   // 'whichwrap' "b,s"
            while n > 0 {
                if column(p) == 0 {
                    let l = lineNumber(p)
                    if wraps, l > 1 {
                        p = coladvance(l - 1, Int.max, oneMore: visual)
                        if op == "d" || op == "c", lineLength(l - 1) > 0 { p = endOfLine(l - 1); noAdjust = true }
                        n -= 1
                        continue
                    }
                    if op == nil, n == count { return (.invalid, nil) }
                    break
                }
                p -= 1
                n -= 1
            }
            return (.done, Target(pos: p, noAdjust: noAdjust))
        case "l", " ", "<Right>":
            var p = pos, inclusive = false, n = count
            while n > 0 {
                let e = lineEnd(p)
                if visual ? p >= e : p + 1 >= e {
                    if k == " ", lineNumber(p) < lineCount {
                        if op != nil, !inclusive, e > lineStart(p) { inclusive = true } else { p = e + 1; inclusive = false }
                        n -= 1
                        continue
                    }
                    if op == nil {
                        if n == count { return (.invalid, nil) }
                    } else if e > lineStart(p) {
                        inclusive = true
                    }
                    break
                }
                p += 1
                n -= 1
            }
            return (.done, Target(pos: p, inclusive: inclusive))
        case "j", "<C-n>", "<C-j>", "<Down>":
            guard line < lineCount else { return (.invalid, nil) }
            let target = min(lineCount, line + count)
            return (.done, Target(pos: coladvance(target, curswant, oneMore: visual), linewise: true, keepCurswant: true))
        case "k", "<C-p>", "<Up>":
            guard line > 1 else { return (.invalid, nil) }
            let target = max(1, line - count)
            return (.done, Target(pos: coladvance(target, curswant, oneMore: visual), linewise: true, keepCurswant: true))
        case "<CR>", "+", "<C-m>":
            guard line < lineCount else { return (.invalid, nil) }
            return (.done, Target(pos: firstNonBlank(line: min(lineCount, line + count)), linewise: true))
        case "-":
            guard line > 1 else { return (.invalid, nil) }
            return (.done, Target(pos: firstNonBlank(line: max(1, line - count)), linewise: true))
        case "_":
            if count > 1, line >= lineCount { return (.invalid, nil) }
            let target = min(lineCount, line + count - 1)
            // With "y" the cursor doesn't go to the first non-blank (Vim's nv_lineop()).
            let p = op == "y" ? coladvance(target, curswant, oneMore: false) : firstNonBlank(line: target)
            return (.done, Target(pos: p, linewise: true))
        case "0", "<Home>":
            return (.done, Target(pos: lineStart(pos)))
        case "^":
            return (.done, Target(pos: firstNonBlank(pos)))
        case "$", "<End>":
            if count > 1, line >= lineCount { return (.invalid, nil) }
            let target = min(lineCount, line + count - 1)
            return (.done, Target(pos: coladvance(target, Int.max, oneMore: visual), inclusive: true, toEOL: true))
        case "G":
            let target = hasCount ? min(max(count, 1), lineCount) : lineCount
            return (.done, Target(pos: firstNonBlank(line: target), linewise: true))
        case "w", "W", "e", "E":
            let big = k == "W" || k == "E"
            var wordEnd = k == "e" || k == "E"
            var inclusive = wordEnd
            var stop = false
            if !wordEnd, op == "c", pos < lineEnd(pos) {
                // "cw" is "ce" unless on white space (Vi compatible).
                if !isBlank(char(pos)) { wordEnd = true; inclusive = true }
                stop = true
            }
            var (p, ok) = wordEnd ? endWord(pos, count: count, big: big, stop: stop, empty: false)
                                  : fwdWord(pos, count: count, big: big, eol: op != nil)
            // Don't leave the cursor on the NUL past the end of a line (unless it didn't move).
            if pos < p, !visual, p == lineEnd(p), column(p) > 0 {
                p -= 1
                inclusive = true
            }
            return (.done, Target(pos: p, inclusive: inclusive, failed: !ok && op == nil))
        case "b", "B":
            let (p, ok) = bckWord(pos, count: count, big: k == "B", stop: false)
            return (.done, Target(pos: p, failed: !ok))
        case "}", "{":
            guard let (p, inclusive) = findParagraph(from: pos, forward: k == "}", count: count) else { return (.invalid, nil) }
            return (.done, Target(pos: p, inclusive: inclusive))
        case "%":
            if hasCount {
                guard count <= 100 else { return (.invalid, nil) }
                return (.done, Target(pos: firstNonBlank(line: max(1, (count * lineCount + 99) / 100)), linewise: true))
            }
            guard let m = matchPair(from: pos) else { return (.invalid, nil) }
            return (.done, Target(pos: m, inclusive: true))
        case "f", "F", "t", "T":
            guard i < keys.count else { return (.incomplete, nil) }
            let c = keys[i]
            i += 1
            guard c.count == 1 || c == "<Tab>", let target = (c == "<Tab>" ? "\t" : c).utf16.first else { return (.invalid, nil) }
            lastFind = (target, k == "f" || k == "t", k == "t" || k == "T")
            guard let p = findChar(target, forward: k == "f" || k == "t", till: k == "t" || k == "T", from: pos, count: count, repeating: false)
            else { return (.invalid, nil) }
            return (.done, Target(pos: p, inclusive: k == "f" || k == "t"))
        case ";", ",":
            guard let lf = lastFind else { return (.invalid, nil) }
            let forward = k == ";" ? lf.forward : !lf.forward
            guard let p = findChar(lf.char, forward: forward, till: lf.till, from: pos, count: count, repeating: true)
            else { return (.invalid, nil) }
            return (.done, Target(pos: p, inclusive: forward))
        case "H", "M", "L":
            let visible = tv.visibleRect
            guard let lm = tv.layoutManager, let tc = tv.textContainer else { return (.invalid, nil) }
            let glyphs = lm.glyphRange(forBoundingRect: visible, in: tc)
            let chars = lm.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            let top = min(lineCount, lineNumber(chars.location) + (chars.location > lineStart(chars.location) ? 1 : 0))
            let bottom = max(top, min(lineCount, lineNumber(NSMaxRange(chars))))
            let target = k == "H" ? min(bottom, top + count - 1) : (k == "L" ? max(top, bottom - count + 1) : (top + bottom) / 2)
            return (.done, Target(pos: firstNonBlank(line: target), linewise: true))
        case "n", "N":
            guard let s = lastSearch else { message = "E35: No previous regular expression"; return (.invalid, nil) }
            guard let p = search(s.pattern, forward: k == "n" ? s.forward : !s.forward, from: pos, count: count) else { return (.invalid, nil) }
            return (.done, Target(pos: p))
        case "*", "#":
            return starSearch(forward: k == "*", whole: true, count: count)
        case "[", "]":
            guard i < keys.count else { return (.incomplete, nil) }
            let c = keys[i]
            i += 1
            let pairs: [String: (unichar, unichar, Bool)] = ["[(": (40, 41, false), "[{": (123, 125, false), "])": (40, 41, true), "]}": (123, 125, true)]
            guard let (open, close, forward) = pairs[k + c] else { return (.invalid, nil) }
            var p = pos
            for _ in 0..<count {
                guard let m = findUnmatched(from: p, open: open, close: close, forward: forward) else { return (.invalid, nil) }
                p = m
            }
            return (.done, Target(pos: p, inclusive: forward))
        case "g":
            guard i < keys.count else { return (.incomplete, nil) }
            let k2 = keys[i]
            i += 1
            switch k2 {
            case "g":
                return (.done, Target(pos: firstNonBlank(line: hasCount ? min(max(count, 1), lineCount) : 1), linewise: true))
            case "e", "E":
                let (p, ok) = bckendWord(pos, count: count, big: k2 == "E", eol: false)
                guard ok else { return (.invalid, nil) }
                return (.done, Target(pos: p, inclusive: true))
            case "_":
                if count > 1, line >= lineCount { return (.invalid, nil) }
                let l = min(lineCount, line + count - 1)
                var p = endOfLine(l)
                while p > startOfLine(l), isBlank(char(p - 1)) { p -= 1 }
                return (.done, Target(pos: max(startOfLine(l), p - 1), inclusive: true))
            case "0":
                return (.done, Target(pos: lineStart(pos)))
            case "*", "#":
                return starSearch(forward: k2 == "*", whole: false, count: count)
            default:
                i -= 2
                return (.invalid, nil)
            }
        default:
            i -= 1
            return (.invalid, nil)
        }
    }

    /// Vim's fwd_word(). With `eol` (an operator is pending) the last word stops at the end of its line.
    private func fwdWord(_ start: Int, count: Int, big: Bool, eol: Bool) -> (Int, Bool) {
        var p = start
        for n in (0..<count).reversed() {
            let sclass = cls(p, big)
            let lastLine = lineNumber(p) == lineCount
            var i = inc(&p)
            if i == -1 || (i >= 1 && lastLine) { return (p, false) }
            if i >= 1, eol, n == 0 { return (p, true) }
            if sclass != 0 {
                while cls(p, big) == sclass {
                    i = inc(&p)
                    if i == -1 || (i >= 1 && eol && n == 0) { return (p, true) }
                }
            }
            while cls(p, big) == 0 {
                if column(p) == 0, isLineEmpty(p) { break }   // an empty line is a word
                i = inc(&p)
                if i == -1 || (i >= 1 && eol && n == 0) { return (p, true) }
            }
        }
        return (p, true)
    }

    /// Vim's end_word().
    private func endWord(_ start: Int, count: Int, big: Bool, stop: Bool, empty: Bool) -> (Int, Bool) {
        var p = start
        var stop = stop
        for _ in 0..<count {
            let sclass = cls(p, big)
            if inc(&p) == -1 { return (p, false) }
            var finished = false
            if cls(p, big) == sclass, sclass != 0 {
                while cls(p, big) == sclass { if inc(&p) == -1 { return (p, false) } }
            } else if !stop || sclass == 0 {
                while cls(p, big) == 0 {
                    if column(p) == 0, isLineEmpty(p), empty { finished = true; break }
                    if inc(&p) == -1 { return (p, false) }
                }
                if !finished {
                    let c = cls(p, big)
                    while cls(p, big) == c { if inc(&p) == -1 { return (p, false) } }
                }
            }
            if !finished { _ = dec(&p) }
            stop = false
        }
        return (p, true)
    }

    /// Vim's bck_word().
    private func bckWord(_ start: Int, count: Int, big: Bool, stop: Bool) -> (Int, Bool) {
        var p = start
        var stop = stop
        for _ in 0..<count {
            let sclass = cls(p, big)
            if dec(&p) == -1 { return (p, false) }
            var finished = false
            if !stop || sclass == cls(p, big) || sclass == 0 {
                while cls(p, big) == 0 {
                    if column(p) == 0, isLineEmpty(p) { finished = true; break }
                    if dec(&p) == -1 { return (p, true) }
                }
                if !finished {
                    let c = cls(p, big)
                    while cls(p, big) == c { if dec(&p) == -1 { return (p, true) } }
                }
            }
            if !finished { _ = inc(&p) }
            stop = false
        }
        return (p, true)
    }

    /// Vim's bckend_word() ("ge").
    private func bckendWord(_ start: Int, count: Int, big: Bool, eol: Bool) -> (Int, Bool) {
        var p = start
        for _ in 0..<count {
            let sclass = cls(p, big)
            var i = dec(&p)
            if i == -1 { return (p, false) }
            if eol, i == 1 { return (p, true) }
            if sclass != 0 {
                while cls(p, big) == sclass {
                    i = dec(&p)
                    if i == -1 || (eol && i == 1) { return (p, true) }
                }
            }
            while cls(p, big) == 0 {
                if column(p) == 0, isLineEmpty(p) { break }
                i = dec(&p)
                if i == -1 || (eol && i == 1) { return (p, true) }
            }
        }
        return (p, true)
    }

    /// Vim's findpar(): only truly empty lines separate paragraphs.
    private func findParagraph(from pos: Int, forward: Bool, count: Int) -> (Int, Bool)? {
        var curr = lineNumber(pos)
        var n = count
        while n > 0 {
            n -= 1
            var didSkip = false
            var first = true
            while true {
                if lineLength(curr) > 0 { didSkip = true }
                if !first, didSkip, lineLength(curr) == 0 { break }
                let next = curr + (forward ? 1 : -1)
                if next < 1 || next > lineCount {
                    if n > 0 { return nil }
                    break
                }
                curr = next
                first = false
            }
        }
        if forward, curr == lineCount, lineLength(curr) > 0 {
            return (endOfLine(curr) - 1, true)   // last character of the last line, inclusive
        }
        return (startOfLine(curr), false)
    }

    /// "%": the bracket (or C comment end) under or after the cursor on its line, and its match.
    private func matchPair(from pos: Int) -> Int? {
        if (char(pos) == 47 && char(pos + 1) == 42) || (char(pos) == 42 && pos > 0 && char(pos - 1) == 47) {   // on "/*"
            let from = char(pos) == 47 ? pos + 2 : pos + 1
            let r = ns.range(of: "*/", range: NSRange(location: from, length: max(0, length - from)))
            return r.location == NSNotFound ? nil : r.location + 1
        }
        if char(pos) == 47, pos > 0, char(pos - 1) == 42 {   // on the "/" of "*/"
            let r = ns.range(of: "/*", options: .backwards, range: NSRange(location: 0, length: pos - 1))
            return r.location == NSNotFound ? nil : r.location
        }
        if char(pos) == 42, char(pos + 1) == 47 {   // on the "*" of "*/"
            let r = ns.range(of: "/*", options: .backwards, range: NSRange(location: 0, length: pos))
            return r.location == NSNotFound ? nil : r.location
        }
        let pairs: [unichar: (unichar, Bool)] = [40: (41, true), 91: (93, true), 123: (125, true), 41: (40, false), 93: (91, false), 125: (123, false)]
        let e = lineEnd(pos)
        var p = pos
        while p < e, pairs[char(p)] == nil { p += 1 }
        guard p < e, let (other, forward) = pairs[char(p)] else { return nil }
        let me = char(p)
        let startInString = inString(p)
        var depth = 0
        var i = p
        while i >= 0, i < length {
            let c = char(i)
            if c == me || c == other, startInString || !inString(i) {
                if c == me { depth += 1 } else { depth -= 1; if depth == 0 { return i } }
            }
            i += forward ? 1 : -1
        }
        return nil
    }

    /// Whether `pos` is inside a "string" or a 'c'haracter literal on its line (for "%").
    private func inString(_ pos: Int) -> Bool {
        var i = lineStart(pos)
        var quote: unichar = 0
        while i < pos {
            let c = char(i)
            if quote != 0 {
                if c == 92 { i += 1 } else if c == quote { quote = 0 }
            } else if c == 34 || c == 39 {
                quote = c
            }
            i += 1
        }
        return quote != 0
    }

    /// The unmatched bracket before (or after) `pos`, not looking at `pos` itself.
    private func findUnmatched(from pos: Int, open: unichar, close: unichar, forward: Bool) -> Int? {
        var depth = 0
        var i = pos
        while true {
            i += forward ? 1 : -1
            guard i >= 0, i < length else { return nil }
            let c = char(i)
            if c == (forward ? open : close) {
                depth += 1
            } else if c == (forward ? close : open) {
                if depth == 0 { return i }
                depth -= 1
            }
        }
    }

    /// Vim's searchc() for f, F, t, T, ; and ,.
    private func findChar(_ c: unichar, forward: Bool, till: Bool, from pos: Int, count: Int, repeating: Bool) -> Int? {
        let s = lineStart(pos), e = lineEnd(pos)
        var col = pos
        // ";" after "t" doesn't stop on the character right next to the cursor.
        var stop = !(repeating && till && count == 1)
        for _ in 0..<count {
            while true {
                col += forward ? 1 : -1
                guard col >= s, col < e else { return nil }
                if char(col) == c, stop { break }
                stop = true
            }
        }
        return till ? col + (forward ? -1 : 1) : col
    }

    // MARK: - Search

    /// "*", "#", "g*", "g#": search for the keyword under or after the cursor.
    private func starSearch(forward: Bool, whole: Bool, count: Int) -> (ParseResult, Target?) {
        let pos = cursor
        let e = lineEnd(pos)
        var s = pos
        var keyword = true
        if isWordChar(char(pos)) {
            while s > lineStart(pos), isWordChar(char(s - 1)) { s -= 1 }
        } else {
            while s < e, !isWordChar(char(s)) { s += 1 }
            if s >= e {
                // No keyword: use the non-blank WORD under or after the cursor.
                keyword = false
                s = pos
                while s < e, isBlank(char(s)) { s += 1 }
                guard s < e else { message = "E348: No string under cursor"; return (.invalid, nil) }
            }
        }
        var end = s
        while end < e, keyword ? isWordChar(char(end)) : !isBlank(char(end)) { end += 1 }
        let word = ns.substring(with: NSRange(location: s, length: end - s))
            .map { "\\/.*$^~[]".contains($0) ? "\\\($0)" : String($0) }.joined()
        let pattern = keyword && whole ? "\\<\(word)\\>" : word
        lastSearch = (pattern, forward)
        // The search starts at the start of the word, so "#" doesn't find the word itself.
        guard let p = search(pattern, forward: forward, from: s, count: count) else { return (.invalid, nil) }
        return (.done, Target(pos: p))
    }

    /// Finds the count'th match of a Vim pattern after (or before) `pos`, wrapping around.
    private func search(_ pattern: String, forward: Bool, from pos: Int, count: Int = 1) -> Int? {
        guard let re = Self.regex(fromVim: pattern) else { message = "E486: Pattern not found: \(pattern)"; return nil }
        let str = tv.string
        let len = (str as NSString).length
        var p = pos
        for _ in 0..<max(1, count) {
            var found: Int?
            if forward {
                // Searching continues after the end of a match at the cursor (Vim's 'cpo' c flag).
                var from = p + 1
                if p < len, let m = re.firstMatch(in: str, options: [.anchored, .withTransparentBounds, .withoutAnchoringBounds],
                                                   range: NSRange(location: p, length: len - p)), m.range.length > 0 {
                    from = max(from, NSMaxRange(m.range))
                }
                if from <= len {
                    found = re.firstMatch(in: str, options: [.withTransparentBounds, .withoutAnchoringBounds],
                                          range: NSRange(location: from, length: len - from))?.range.location
                }
                if found == nil {
                    found = re.firstMatch(in: str, range: NSRange(location: 0, length: len))?.range.location
                    if found != nil { message = "search hit BOTTOM, continuing at TOP" }
                }
            } else {
                let all = re.matches(in: str, range: NSRange(location: 0, length: len)).map(\.range.location)
                found = all.last { $0 < p }
                if found == nil, let last = all.last { found = last; message = "search hit TOP, continuing at BOTTOM" }
            }
            guard let f = found else { message = "E486: Pattern not found: \(pattern)"; return nil }
            p = f
        }
        return p
    }

    // MARK: - Text objects

    /// Text objects. In Visual mode the result's `end` is the new Visual head.
    private func textObject(_ kind: String, _ obj: String, count: Int) -> Region? {
        let include = kind == "a"
        switch obj {
        case "w": return wordObject(include: include, big: false, count: count)
        case "W": return wordObject(include: include, big: true, count: count)
        case "\"", "'", "`": return quoteObject(obj.utf16.first!, include: include, count: count)
        case "(", ")", "b": return blockObject(open: 40, close: 41, include: include, count: count)
        case "{", "}", "B": return blockObject(open: 123, close: 125, include: include, count: count)
        case "[", "]": return blockObject(open: 91, close: 93, include: include, count: count)
        case "<", ">": return blockObject(open: 60, close: 62, include: include, count: count)
        case "p": return paragraphObject(include: include, count: count)
        default: return nil
        }
    }

    private func backInLine(_ pos: Int, _ big: Bool) -> Int {
        let sclass = cls(pos, big)
        var p = pos
        while column(p) > 0 {
            p -= 1
            if cls(p, big) != sclass { p += 1; break }
        }
        return p
    }

    /// Vim's current_word().
    private func wordObject(include: Bool, big: Bool, count: Int) -> Region? {
        let visual = isVisual
        var cur = cursor
        var anchor = visualAnchor
        var startPos = cur
        var inclusive = true
        var includeWhite = false
        var count = count
        if !visual || visualAnchor == visualHead {
            cur = backInLine(cur, big)
            startPos = cur
            if (cls(cur, big) == 0) == include {
                let (p, ok) = endWord(cur, count: 1, big: big, stop: true, empty: true)
                guard ok else {
                    if !visual { setCursor(p) }   // Vim fails but leaves the cursor where it got to
                    return nil
                }
                cur = p
            } else {
                cur = fwdWord(cur, count: 1, big: big, eol: true).0
                if column(cur) == 0 { decl(&cur) } else { cur -= 1 }
                if include { includeWhite = true }
            }
            anchor = startPos
            count -= 1
        }
        while count > 0 {
            inclusive = true
            if visual, cur < anchor {
                if decl(&cur) == -1 { return nil }
                if include != (cls(cur, big) != 0) {
                    let (p, ok) = bckWord(cur, count: 1, big: big, stop: true)
                    guard ok else { return nil }
                    cur = p
                } else {
                    let (p, ok) = bckendWord(cur, count: 1, big: big, eol: true)
                    guard ok else { return nil }
                    cur = p
                    incl(&cur)
                }
            } else {
                if incl(&cur) == -1 { return nil }
                if include != (cls(cur, big) == 0) {
                    let (p, ok) = fwdWord(cur, count: 1, big: big, eol: true)
                    cur = p
                    if !ok, count > 1 { return nil }
                    if column(cur) == 0 { inclusive = false } else { cur -= 1 }
                } else {
                    let (p, ok) = endWord(cur, count: 1, big: big, stop: true, empty: true)
                    guard ok else { return nil }
                    cur = p
                }
            }
            count -= 1
        }
        if includeWhite, cls(cur, big) != 0 || (column(cur) == 0 && !inclusive) {
            // No white space after the word: take the white space before it instead (not indent).
            if column(startPos) > 0 {
                let p = backInLine(startPos - 1, big)
                if cls(p, big) == 0, column(p) > 0 { anchor = p }
            }
        }
        if visual { return Region(start: anchor, end: cur, linewise: false, inclusive: true) }
        return Region(start: anchor, end: cur, linewise: false, inclusive: inclusive)
    }

    /// Vim's current_quote(); only works within one line. Backslash escapes quotes.
    private func quoteObject(_ q: unichar, include: Bool, count: Int) -> Region? {
        let pos = cursor
        let ls = lineStart(pos)
        let line = Array(lineText(lineNumber(pos)).utf16)
        func at(_ c: Int) -> unichar { c >= 0 && c < line.count ? line[c] : 0 }
        func findNext(_ from: Int, escape: Bool) -> Int {
            var col = from
            while true {
                let c = at(col)
                if c == 0 { return -1 }
                if escape, c == 92 {
                    col += 1
                    if at(col) == 0 { return -1 }
                } else if c == q {
                    return col
                }
                col += 1
            }
        }
        func findPrev(_ from: Int) -> Int {
            var col = from
            while col > 0 {
                col -= 1
                var n = 0
                while col - n > 0, at(col - n - 1) == 92 { n += 1 }
                if n & 1 == 1 { col -= n } else if at(col) == q { break }
            }
            return col
        }
        let cur = pos - ls
        var colStart: Int, colEnd: Int
        if at(cur) == q {
            // On a quote: find out from the start of the line whether it opens or closes a string.
            colStart = 0
            while true {
                colStart = findNext(colStart, escape: false)
                if colStart < 0 || colStart > cur { return nil }
                colEnd = findNext(colStart + 1, escape: true)
                if colEnd < 0 { return nil }
                if colStart <= cur, cur <= colEnd { break }
                colStart = colEnd + 1
            }
        } else {
            colStart = findPrev(cur)
            if at(colStart) != q {
                colStart = findNext(colStart, escape: false)   // no quote before the cursor: look after it
                if colStart < 0 { return nil }
            }
            colEnd = findNext(colStart + 1, escape: true)
            if colEnd < 0 { return nil }
        }
        if include {
            if isBlank(at(colEnd + 1)) {
                while isBlank(at(colEnd + 1)) { colEnd += 1 }
            } else {
                while colStart > 0, isBlank(at(colStart - 1)) { colStart -= 1 }
            }
        }
        if !include, count < 2 { colStart += 1 }
        let end = include || count > 1 ? colEnd + 1 : colEnd
        if isVisual { return Region(start: ls + colStart, end: ls + max(colStart, end - 1), linewise: false, inclusive: true) }
        return Region(start: ls + colStart, end: ls + end, linewise: false, inclusive: false)
    }

    /// Vim's current_block(): from the count'th unclosed `open` before the cursor (or, when the
    /// cursor isn't in a block, the next one after it) to its match.
    private func blockObject(open: unichar, close: unichar, include: Bool, count: Int) -> Region? {
        let visual = isVisual
        var cur = cursor
        var oldStart = cur, oldEnd = cur
        if !visual || visualAnchor == visualHead {
            if open == 123 { while inIndent(cur, extra: 1) { if inc(&cur) != 0 { break } } }
            if char(cur) == open, cur < lineEnd(cur) { cur += 1 }
        } else if visualAnchor < visualHead {
            oldStart = visualAnchor
            cur = visualAnchor
        } else {
            oldEnd = visualAnchor
        }
        var start: Int?
        if findUnmatched(from: cur, open: open, close: close, forward: false) != nil {
            var p = cur
            for _ in 0..<count {
                guard let m = findUnmatched(from: p, open: open, close: close, forward: false) else { return nil }
                p = m
                start = m
            }
        } else {
            // Not inside a block: use the next one (an unmatched `open` after the cursor).
            var p = cur
            for _ in 0..<count {
                guard let m = findUnmatched(from: p, open: close, close: open, forward: true) else { return nil }
                p = m
                start = m
            }
        }
        guard var start, var end = findUnmatched(from: start, open: open, close: close, forward: true) else { return nil }
        var sol = false
        var attempts = 0
        while !include {
            incl(&start)
            sol = column(end) == 0
            decl(&end)
            while inIndent(end, extra: 1) {
                sol = true
                if decl(&end) != 0 { break }
            }
            // In Visual mode, when the area didn't grow, take the next enclosing block.
            attempts += 1
            if visual, visualAnchor != visualHead, attempts < 100, start >= oldStart, end <= oldEnd {
                var p = oldStart
                decl(&p)
                guard let s = findUnmatched(from: p, open: open, close: close, forward: false),
                      let e = findUnmatched(from: s, open: open, close: close, forward: true) else { return nil }
                start = s
                end = e
                oldStart = s
                continue
            }
            break
        }
        if visual {
            if sol, end < lineEnd(end) { _ = inc(&end) }   // include the line break
            return Region(start: start, end: end, linewise: false, inclusive: true)
        }
        if sol {
            incl(&end)
            return Region(start: start, end: end, linewise: false, inclusive: false)
        }
        if start <= end { return Region(start: start, end: end, linewise: false, inclusive: true) }
        return Region(start: start, end: start, linewise: false, inclusive: false)   // "()": nothing inside
    }

    private func isWhiteLine(_ line: Int) -> Bool { lineText(line).allSatisfy { $0 == " " || $0 == "\t" } }

    /// Vim's current_par(): "ip" and "ap" (white-space-only lines also separate paragraphs here).
    private func paragraphObject(include: Bool, count: Int) -> Region? {
        var startLine = lineNumber(cursor)
        if isVisual, startLine != lineNumber(visualAnchor) {
            // Extend a multi-line Visual selection by paragraphs.
            let dir = startLine < lineNumber(visualAnchor) ? -1 : 1
            let limit = dir < 0 ? 1 : lineCount
            for _ in 0..<count {
                if startLine == limit { return nil }
                var prevWhite: Bool?
                for _ in 0..<2 {
                    startLine += dir
                    let white = isWhiteLine(startLine)
                    if prevWhite == white { startLine -= dir; break }
                    while startLine != limit, white == isWhiteLine(startLine + dir) { startLine += dir }
                    if !include || startLine == limit { break }
                    prevWhite = white
                }
            }
            return Region(start: visualAnchor, end: startOfLine(startLine), linewise: true, inclusive: false)
        }
        let whiteInFront = isWhiteLine(startLine)
        while startLine > 1 {
            if whiteInFront {
                if !isWhiteLine(startLine - 1) { break }
            } else if isWhiteLine(startLine - 1) {
                break
            }
            startLine -= 1
        }
        var endLine = startLine
        while endLine <= lineCount, isWhiteLine(endLine) { endLine += 1 }
        endLine -= 1
        var i = count
        if !include, whiteInFront { i -= 1 }
        while i > 0 {
            i -= 1
            if endLine == lineCount { return nil }
            let doWhite = !include && isWhiteLine(endLine + 1)
            if include || !doWhite {
                endLine += 1
                while endLine < lineCount, !isWhiteLine(endLine + 1) { endLine += 1 }
            }
            if i == 0, whiteInFront, include { break }
            if include || doWhite {
                while endLine < lineCount, isWhiteLine(endLine + 1) { endLine += 1 }
            }
        }
        // No white lines at the end: take the ones before the paragraph instead.
        if !whiteInFront, !isWhiteLine(endLine), include {
            while startLine > 1, isWhiteLine(startLine - 1) { startLine -= 1 }
        }
        return Region(start: startOfLine(startLine), end: startOfLine(endLine), linewise: true, inclusive: false)
    }

    // MARK: - Normal mode

    private func executeNormal() -> ParseResult {
        let keys = pending
        var i = 0
        var blackHole = false
        if keys[0] == "\"" {
            guard keys.count > 2 else { return .incomplete }
            blackHole = keys[1] == "_"
            i = 2
        }
        let c1Start = i
        let count1 = readCount(keys, &i)
        countRanges = count1 != nil ? [c1Start..<i] : []
        guard i < keys.count else { return .incomplete }
        let count = count1 ?? 1
        let hasCount = count1 != nil
        parsedCount = count1
        let k = keys[i]

        // x X D C s S Y are short for operator + motion.
        let abbreviations = ["x": ["d", "l"], "<Del>": ["d", "l"], "X": ["d", "h"], "D": ["d", "$"], "C": ["c", "$"],
                             "s": ["c", "l"], "S": ["c", "c"], "Y": ["y", "y"]]
        var seq = Array(keys[i...])
        let offset = i
        var abbreviated = false
        if let a = abbreviations[k] { seq = a + seq.dropFirst(); abbreviated = true }

        // Operators.
        var j = 0
        var op: String?
        if ["d", "c", "y", ">", "<", "="].contains(seq[0]) {
            op = seq[0]
            j = 1
        } else if seq[0] == "g" {
            guard seq.count > 1 else { return .incomplete }
            if ["~", "u", "U", "?"].contains(seq[1]) { op = "g" + seq[1]; j = 2 }
        }
        if let op {
            let c2Start = j
            let count2 = readCount(seq, &j)
            if count2 != nil, !abbreviated { countRanges.append((offset + c2Start)..<(offset + j)) }
            guard j < seq.count else { return .incomplete }
            let total = count * (count2 ?? 1)
            let hasTotal = hasCount || count2 != nil
            parsedCount = hasTotal ? total : nil
            let m = seq[j]
            if m == "<Esc>" || m == "<C-c>" { return .done }
            // Doubled operator: dd, cc, yy, >>, <<, g~~, g~g~, guu, gUU...
            let opChar = String(op.last!)
            if m == opChar || (op.count == 2 && m == "g" && j + 1 < seq.count && seq[j + 1] == opChar) {
                let line = lineNumber(cursor)
                if total > 1, line >= lineCount { return .invalid }
                let last = min(lineCount, line + total - 1)
                let start = op == "y" || total > 1 ? cursor : min(cursor, firstNonBlank(line: line))
                applyOperator(op, Region(start: start, end: startOfLine(last), linewise: true, inclusive: false), blackHole: blackHole)
                if op != "y", op != "c" { commitChange() }
                return .done
            }
            if op.count == 2, m == "g", j + 1 >= seq.count { return .incomplete }
            if m == "i" || m == "a" {
                guard j + 1 < seq.count else { return .incomplete }
                guard let r = textObject(m, seq[j + 1], count: total) else { return .invalid }
                applyOperator(op, adjustExclusive(r), blackHole: blackHole)
                if op != "y", op != "c" { commitChange() }
                return .done
            }
            if m == "/" || m == "?" {
                pendingOperator = PendingOperator(op: op, blackHole: blackHole, keys: recordedKeys(), count: parsedCount)
                searchCount = total
                commandLine = m
                return .done
            }
            let (res, t) = parseMotion(seq, &j, count: total, hasCount: hasTotal, op: op)
            guard res == .done, let t else { return res }
            if t.failed { return .invalid }
            applyOperator(op, motionRegion(t, from: cursor), blackHole: blackHole)
            if op != "y", op != "c" { commitChange() }
            return .done
        }

        switch k {
        case "i", "a", "I", "A":
            beginChange()
            let p = cursor
            let at = switch k {
            case "i": p
            case "a": isLineEmpty(p) ? p : p + 1
            case "I": firstNonBlank(p)
            default: lineEnd(p)
            }
            enterInsert(at: at, repeat: count)
        case "o", "O":
            beginChange()
            let caret = openLine(below: k == "o", from: cursor)
            enterInsert(at: caret, repeat: count, opensLines: true)
        case "v", "V":
            let start = cursor
            mode = k == "v" ? .visual : .visualLine
            visualAnchor = start
            visualHead = start
            if count > 1 {
                visualHead = k == "v" ? min(lineEnd(start), start + count - 1)
                                      : startOfLine(min(lineCount, lineNumber(start) + count - 1))
            }
            updateVisualSelection()
        case "p", "P":
            guard put(after: k == "p", count: count, cursorAfter: false) else { return .invalid }
            commitChange()
        case "r":
            guard seq.count > 1 else { return .incomplete }
            let c = seq[1]
            if c == "<Esc>" || c == "<C-c>" { return .done }
            guard replaceChars(with: c, count: count) else { return .invalid }
            commitChange()
        case "J":
            guard joinLines(lineNumber(cursor), count: count, spaces: true) else { return .invalid }
            commitChange()
        case "~":
            let p = cursor
            guard !isLineEmpty(p) else { return .invalid }
            let n = min(count, lineEnd(p) - p)
            let r = NSRange(location: p, length: n)
            edit(r, toggledCase(ns.substring(with: r)))
            setCursor(p + n)
            curswant = vcol(cursor)
            commitChange()
        case "u":
            guard undoRedo(redo: false, count: count) else { return .invalid }
        case "<C-r>":
            guard undoRedo(redo: true, count: count) else { return .invalid }
        case ".":
            pending.removeAll()
            pendingInputs.removeAll()
            replay(count: count1)
        case ":":
            commandLine = hasCount ? (count == 1 ? ":." : ":.,.+\(count - 1)") : ":"
        case "/", "?":
            searchCount = count
            commandLine = k
        case "&":
            guard let s = lastSubstitute else { message = "E35: No previous regular expression"; return .invalid }
            let line = lineNumber(cursor)
            substitute(pattern: s.pattern, replacement: s.replacement, flags: "", lines: (line, line))
        case "<C-a>", "<C-x>":
            guard increment(by: (k == "<C-a>" ? 1 : -1) * count) else { return .invalid }
            commitChange()
        case "z":
            guard seq.count > 1 else { return .incomplete }
            scrollCursor(seq[1])
            if ["<CR>", ".", "-"].contains(seq[1]) {
                setCursor(firstNonBlank(cursor))
                curswant = vcol(cursor)
            }
        case "Z":
            guard seq.count > 1 else { return .incomplete }
            if seq[1] == "Z" { tv.host?.textViewSave(tv) } else if seq[1] != "Q" { return .invalid }
        case "<C-d>", "<C-u>", "<C-f>", "<C-b>", "<PageDown>", "<PageUp>":
            let lineHeight = (tv.layoutManager?.defaultLineHeight(for: EditorTheme.font) ?? 16) * 1.18
            let visibleLines = max(1, Int(tv.visibleRect.height / lineHeight))
            let half = k == "<C-d>" || k == "<C-u>"
            let down = k == "<C-d>" || k == "<C-f>" || k == "<PageDown>"
            let delta = half ? max(1, visibleLines / 2) : max(1, visibleLines - 2)
            let line = max(1, min(lineCount, lineNumber(cursor) + (down ? delta : -delta)))
            setCursor(firstNonBlank(line: line))
            curswant = vcol(cursor)
        case "<C-g>":
            message = "line \(lineNumber(cursor)) of \(lineCount)"
        case "<Esc>", "<C-c>", "<C-[>":
            break
        case "g" where seq.count > 1:
            switch seq[1] {
            case "d":
                tv.jumpToDefinition()
            case "J":
                guard joinLines(lineNumber(cursor), count: count, spaces: false) else { return .invalid }
                commitChange()
            case "I", "i":
                beginChange()
                let at = seq[1] == "I" ? lineStart(cursor)
                    : lastInsert.map { min(startOfLine($0.line) + $0.col, endOfLine($0.line)) } ?? cursor
                enterInsert(at: at, repeat: count)
            case "v":
                guard let lv = lastVisual else { return .invalid }
                mode = lv.mode
                visualAnchor = min(lv.anchor, length)
                visualHead = min(lv.head, length)
                updateVisualSelection()
            case "p", "P":
                guard put(after: seq[1] == "p", count: count, cursorAfter: true) else { return .invalid }
                commitChange()
            default:
                return normalMotion(seq, count: count, hasCount: hasCount)
            }
        default:
            return normalMotion(seq, count: count, hasCount: hasCount)
        }
        return .done
    }

    private func normalMotion(_ seq: [String], count: Int, hasCount: Bool) -> ParseResult {
        var j = 0
        let (res, t) = parseMotion(seq, &j, count: count, hasCount: hasCount, op: nil)
        guard res == .done, let t else { return res }
        setCursor(t.pos)
        if t.toEOL { curswant = Int.max } else if !t.keepCurswant { curswant = vcol(cursor) }
        return t.failed ? .invalid : .done
    }

    private func motionRegion(_ t: Target, from pos: Int) -> Region {
        let r = Region(start: min(pos, t.pos), end: max(pos, t.pos), linewise: t.linewise, inclusive: t.inclusive)
        return t.noAdjust ? r : adjustExclusive(r)
    }

    /// Vim's do_pending_operator() rule: an exclusive motion that ends in column 0 ends at the end
    /// of the line before instead, and becomes linewise when it started in the indent.
    private func adjustExclusive(_ r: Region) -> Region {
        var r = r
        guard !r.linewise, !r.inclusive, column(r.end) == 0, lineNumber(r.end) > lineNumber(r.start) else { return r }
        let prev = lineNumber(r.end) - 1
        if inIndent(r.start, extra: 0) {
            r.linewise = true
            r.end = startOfLine(prev)
        } else {
            r.end = endOfLine(prev)
            if lineLength(prev) > 0 { r.end -= 1; r.inclusive = true }
        }
        return r
    }

    private func linesRange(_ first: Int, _ last: Int) -> NSRange {
        let start = startOfLine(first)
        var end = endOfLine(last)
        if end < length { end += 1 }   // include the newline
        return NSRange(location: start, length: end - start)
    }

    private func charRange(_ r: Region) -> NSRange {
        var e = r.end
        if r.inclusive, e < lineEnd(e) { e += 1 }
        return NSRange(location: r.start, length: max(0, e - r.start))
    }

    private func applyOperator(_ op: String, _ region: Region, blackHole: Bool, times: Int = 1, fromVisual: Bool = false) {
        var r = region
        // A multi-line characterwise delete from the indent to the end of a line deletes lines.
        if op == "d", !r.linewise, !fromVisual, lineNumber(r.end) > lineNumber(r.start) {
            var p = r.end
            if p < lineEnd(p), r.inclusive { p += 1 }
            while p < lineEnd(p), isBlank(char(p)) { p += 1 }
            if p == lineEnd(p), inIndent(r.start, extra: 0) { r.linewise = true }
        }
        let firstLine = lineNumber(r.start), lastLine = lineNumber(r.end)
        let range = r.linewise ? linesRange(firstLine, lastLine) : charRange(r)
        // Like Vim, undo brings the cursor back to where the operator started.
        if !hintRegistered { commandStart = position(r.start) }
        switch op {
        case "y":
            if r.linewise { yankLines(firstLine, lastLine) } else { yank(range, linewise: false) }
            setCursor(r.start)
            if r.linewise, lastLine - firstLine + 1 > 2 { message = "\(lastLine - firstLine + 1) lines yanked" }
        case "d":
            if !r.linewise, range.length == 0 { setCursor(r.start); return }
            if length == 0, bufferEmptiedByDelete { return }   // like Vim's "empty buffer": nothing to delete
            if !blackHole { if r.linewise { yankLines(firstLine, lastLine) } else { yank(range, linewise: false) } }
            if r.linewise {
                deleteLines(firstLine, lastLine)
                setCursor(firstNonBlank(line: min(firstLine, lineCount)))
            } else {
                edit(range, "")
                setCursor(range.location)
            }
        case "c":
            beginChange()
            if r.linewise {
                changeLines(firstLine, lastLine, blackHole: blackHole)
            } else {
                if range.length > 0 {
                    if !blackHole { yank(range, linewise: false) }
                    edit(range, "")
                }
                enterInsert(at: range.location)
            }
            return
        case ">", "<":
            shiftLines(firstLine, lastLine, right: op == ">", times: times)
            setCursor(firstNonBlank(line: firstLine))
        case "g~", "gu", "gU", "g?":
            let s = ns.substring(with: range)
            let out = switch op {
            case "gu": s.lowercased()
            case "gU": s.uppercased()
            case "g?": rot13(s)
            default: toggledCase(s)
            }
            if out != s { edit(range, out) }
            setCursor(r.start)
        default:   // "=": no reindenting; just move like Vim does
            setCursor(firstNonBlank(line: firstLine))
        }
        curswant = vcol(cursor)
    }

    private var bufferEmptiedByDelete = false

    private func deleteLines(_ first: Int, _ last: Int) {
        var r = linesRange(first, last)
        // Deleting the last line: take the newline before it instead of the (missing) one after it.
        if last >= lineCount, first > 1 {
            let s = endOfLine(first - 1)
            r = NSRange(location: s, length: length - s)
        }
        edit(r, "")
        bufferEmptiedByDelete = length == 0
    }

    /// Yanks whole lines; the register holds each line followed by a newline, like Vim's.
    private func yankLines(_ first: Int, _ last: Int) {
        let s = startOfLine(first)
        store(ns.substring(with: NSRange(location: s, length: endOfLine(last) - s)) + "\n", linewise: true)
    }

    /// cc, S and linewise c: replace the lines with one line holding the first one's indent.
    private func changeLines(_ first: Int, _ last: Int, blackHole: Bool) {
        let start = startOfLine(first)
        let indent = ns.substring(with: NSRange(location: start, length: firstNonBlank(line: first) - start))
        if !blackHole { yankLines(first, last) }
        edit(NSRange(location: start, length: endOfLine(last) - start), indent)
        autoIndented = !indent.isEmpty
        tv.autoIndentRange = NSRange(location: start, length: (indent as NSString).length)
        enterInsert(at: start + (indent as NSString).length)
    }

    private func shiftLines(_ first: Int, _ last: Int, right: Bool, times: Int) {
        let start = startOfLine(first)
        let range = NSRange(location: start, length: endOfLine(last) - start)
        let amount = 2 * max(1, times)
        let old = ns.substring(with: range)
        // The indent is rebuilt with spaces ('expandtab'); empty lines are left alone.
        let out = old.components(separatedBy: "\n").map { l -> String in
            guard !l.isEmpty else { return l }
            let lead = l.prefix { $0 == " " || $0 == "\t" }
            var width = 0
            for c in lead { width += c == "\t" ? Self.tabStop - width % Self.tabStop : 1 }
            let newWidth = max(0, width + (right ? amount : -amount))
            if !right, width == 0 { return l }
            return String(repeating: " ", count: newWidth) + l.dropFirst(lead.count)
        }.joined(separator: "\n")
        if out != old { edit(range, out) }
    }

    private func yank(_ range: NSRange, linewise: Bool) {
        if linewise {
            yankLines(lineNumber(range.location), lineNumber(max(range.location, NSMaxRange(range) - 1)))
        } else {
            store(ns.substring(with: range), linewise: false)
        }
    }

    private func store(_ text: String, linewise: Bool) {
        register = (text, linewise)
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        lastPasteboardChange = pasteboard.changeCount
    }

    private func syncRegisterFromPasteboard() {
        // Text copied in another app wins over the internal register.
        if pasteboard.changeCount != lastPasteboardChange, let s = pasteboard.string(forType: .string) {
            register = (s, s.hasSuffix("\n"))
            lastPasteboardChange = pasteboard.changeCount
        }
    }

    private func put(after: Bool, count: Int, cursorAfter: Bool) -> Bool {
        syncRegisterFromPasteboard()
        guard !register.text.isEmpty else { message = "E353: Nothing in register"; return false }
        let p = cursor
        let block = String(repeating: register.text, count: count)
        if register.linewise {
            let line = lineNumber(p)
            let at: Int
            if after {
                let e = endOfLine(line)
                at = e + 1
                if e >= length {
                    edit(NSRange(location: length, length: 0), "\n" + String(block.dropLast()))
                } else {
                    edit(NSRange(location: at, length: 0), block)
                }
            } else {
                at = startOfLine(line)
                edit(NSRange(location: at, length: 0), block)
            }
            let first = lineNumber(at)
            let added = block.filter { $0 == "\n" }.count
            setCursor(cursorAfter ? startOfLine(min(lineCount, first + added)) : firstNonBlank(line: first))
        } else {
            let at = after && !isLineEmpty(p) ? p + 1 : p
            edit(NSRange(location: at, length: 0), block)
            let len = (block as NSString).length
            if cursorAfter {
                setCursor(at + len)
            } else {
                setCursor(register.text.contains("\n") ? at : at + len - 1)
            }
        }
        curswant = vcol(cursor)
        return true
    }

    private func replaceChars(with c: String, count: Int) -> Bool {
        let p = cursor
        guard lineEnd(p) - p >= count else { return false }
        if c == "<CR>" {
            // The characters become one line break; the new line gets the indent (Vim's r<CR>).
            let line = lineNumber(p)
            let ls = startOfLine(line)
            let indent = ns.substring(with: NSRange(location: ls, length: min(p, firstNonBlank(line: line)) - ls))
            var e = p + count
            while e < lineEnd(p), isBlank(char(e)) { e += 1 }
            edit(NSRange(location: p, length: e - p), "\n" + indent)
            setCursor(p + 1 + max(0, (indent as NSString).length - 1))
        } else {
            let s = c == "<Tab>" ? "\t" : c
            guard (s as NSString).length == 1 else { return false }
            edit(NSRange(location: p, length: count), String(repeating: s, count: count))
            setCursor(p + count - 1)
        }
        curswant = vcol(cursor)
        return true
    }

    /// Vim's do_join().
    private func joinLines(_ line: Int, count: Int, spaces: Bool) -> Bool {
        var n = max(2, count)
        if line + n - 1 > lineCount {
            if n <= 2 { return false }
            n = lineCount - line + 1
        }
        var result = lineText(line)
        var col = 0
        for t in 1..<n {
            var next = lineText(line + t)
            var add = ""
            if spaces {
                next = String(next.drop { $0 == " " || $0 == "\t" })
                let endc = result.utf16.last
                if !next.isEmpty, !next.hasPrefix(")"), !result.isEmpty, endc != 9, endc != 32 { add = " " }
            }
            col = (result as NSString).length
            result += add + next
        }
        let start = startOfLine(line)
        edit(NSRange(location: start, length: endOfLine(line + n - 1) - start), result)
        setCursor(start + min(col, max(0, (result as NSString).length - 1)))
        curswant = vcol(cursor)
        return true
    }

    private func toggledCase(_ s: String) -> String {
        String(s.map { c in c.isUppercase ? Character(c.lowercased()) : Character(c.uppercased()) })
    }

    private func rot13(_ s: String) -> String {
        String(String.UnicodeScalarView(s.unicodeScalars.map { u -> UnicodeScalar in
            switch u.value {
            case 65...90: UnicodeScalar((u.value - 65 + 13) % 26 + 65)!
            case 97...122: UnicodeScalar((u.value - 97 + 13) % 26 + 97)!
            default: u
            }
        }))
    }

    /// CTRL-A / CTRL-X on the decimal, hex (0x) or binary (0b) number under or after the cursor.
    private func increment(by delta: Int) -> Bool {
        let p = cursor
        let ls = lineStart(p), le = lineEnd(p)
        let line = ns.substring(with: NSRange(location: ls, length: le - ls)) as NSString
        guard let re = try? NSRegularExpression(pattern: "0[xX][0-9a-fA-F]+|0[bB][01]+|[0-9]+") else { return false }
        let col = p - ls
        for m in re.matches(in: line as String, range: NSRange(location: 0, length: line.length)) where NSMaxRange(m.range) > col {
            var r = m.range
            let text = line.substring(with: r)
            var out: String
            let prefix = String(text.prefix(2)).lowercased()
            if text.count > 2, prefix == "0x" || prefix == "0b" {
                let radix = prefix == "0x" ? 16 : 2
                let digits = String(text.dropFirst(2))
                let value = UInt64(digits, radix: radix) ?? 0
                let next = delta >= 0 ? value &+ UInt64(delta) : value &- UInt64(-delta)
                var s = String(next, radix: radix)
                if digits.contains(where: { $0.isUppercase }) { s = s.uppercased() }
                if s.count < digits.count { s = String(repeating: "0", count: digits.count - s.count) + s }
                out = String(text.prefix(2)) + s
            } else {
                var value = Int(text.prefix(18)) ?? 0
                if r.location > 0, line.character(at: r.location - 1) == 45 {
                    value = -value
                    r = NSRange(location: r.location - 1, length: r.length + 1)
                }
                out = String(value + delta)
            }
            edit(NSRange(location: ls + r.location, length: r.length), out)
            setCursor(ls + r.location + (out as NSString).length - 1)
            curswant = vcol(cursor)
            return true
        }
        return false
    }

    private func scrollCursor(_ how: String) {
        guard let rect = tv.rectForLine(lineNumber(cursor)), let clip = tv.enclosingScrollView?.contentView else { return }
        let h = clip.bounds.height
        let y: CGFloat = switch how {
        case "t", "<CR>": rect.minY
        case "b", "-": rect.maxY - h
        default: rect.midY - h / 2
        }
        clip.setBoundsOrigin(NSPoint(x: clip.bounds.minX, y: max(0, y)))
        tv.enclosingScrollView?.reflectScrolledClipView(clip)
    }

    // MARK: - Visual mode

    private func updateVisualSelection() {
        let a = min(visualAnchor, visualHead), b = max(visualAnchor, visualHead)
        let r: NSRange
        if mode == .visualLine {
            r = linesRange(lineNumber(a), lineNumber(b))
        } else {
            r = NSRange(location: a, length: min(length, b + 1) - a)
        }
        tv.setSelectedRange(r)
    }

    private func exitVisual(to pos: Int? = nil) {
        lastVisual = (visualAnchor, visualHead, mode)
        visualMarks = (lineNumber(min(visualAnchor, visualHead)), lineNumber(max(visualAnchor, visualHead)))
        let p = pos ?? visualHead
        mode = .normal
        setCursor(p)
    }

    private func visualExtent() -> VisualExtent {
        let a = min(visualAnchor, visualHead), b = max(visualAnchor, visualHead)
        let lines = lineNumber(b) - lineNumber(a) + 1
        let col = mode == .visualLine ? Int.max : (lines == 1 ? vcol(b) - vcol(a) + 1 : vcol(b))
        return VisualExtent(mode: mode, lines: lines, col: col)
    }

    private func executeVisual() -> ParseResult {
        let keys = pending
        var i = 0
        var blackHole = false
        if keys[0] == "\"" {
            guard keys.count > 2 else { return .incomplete }
            blackHole = keys[1] == "_"
            i = 2
        }
        let c1Start = i
        let count1 = readCount(keys, &i)
        countRanges = count1 != nil ? [c1Start..<i] : []
        parsedCount = count1
        guard i < keys.count else { return .incomplete }
        let count = count1 ?? 1
        let k = keys[i]
        if ["g", "r", "i", "a"].contains(k), i + 1 >= keys.count { return .incomplete }
        let k2 = i + 1 < keys.count ? keys[i + 1] : ""
        let cmd = k == "g" && ["J", "v", "~", "u", "U", "?"].contains(k2) ? "g" + k2 : k
        switch cmd {
        case "<Esc>", "<C-[>", "<C-c>":
            exitVisual()
        case "v":
            if mode == .visual { exitVisual() } else { mode = .visual; updateVisualSelection() }
        case "V":
            if mode == .visualLine { exitVisual() } else { mode = .visualLine; updateVisualSelection() }
        case "o", "O":
            swap(&visualAnchor, &visualHead)
            updateVisualSelection()
            curswant = vcol(visualHead)
        case "gv":
            guard let lv = lastVisual else { return .invalid }
            lastVisual = (visualAnchor, visualHead, mode)
            mode = lv.mode
            visualAnchor = min(lv.anchor, length)
            visualHead = min(lv.head, length)
            updateVisualSelection()
        case "y", "Y", "d", "x", "<Del>", "X", "D", "c", "s", "C", "S", "R", "r", "J", "gJ",
             "~", "u", "U", "g~", "gu", "gU", "g?", ">", "<", "=", "p", "P":
            return visualOperator(cmd, count: count, arg: k2, blackHole: blackHole)
        case ":":
            // Like an operator, ":" leaves the cursor at the start of the area.
            let a = min(visualAnchor, visualHead)
            exitVisual(to: mode == .visualLine ? lineStart(a) : a)
            commandLine = ":'<,'>"
        case "/", "?":
            searchCount = count
            commandLine = k
        case "i", "a":
            guard let r = textObject(k, k2, count: count) else { return .invalid }
            mode = r.linewise ? .visualLine : .visual
            visualAnchor = r.start
            visualHead = r.end
            updateVisualSelection()
            curswant = vcol(visualHead)
        default:
            var j = i
            let (res, t) = parseMotion(keys, &j, count: count, hasCount: count1 != nil, op: nil)
            guard res == .done, let t else { return res }
            visualHead = max(0, min(t.pos, length))
            updateVisualSelection()
            tv.scrollRangeToVisible(NSRange(location: visualHead, length: 0))
            if t.toEOL { curswant = Int.max } else if !t.keepCurswant { curswant = vcol(visualHead) }
            return t.failed ? .invalid : .done
        }
        return .done
    }

    private func visualOperator(_ cmd: String, count: Int, arg: String, blackHole: Bool) -> ParseResult {
        if cmd == "r", arg == "<Esc>" || arg == "<C-c>" { exitVisual(); return .done }
        let a = min(visualAnchor, visualHead), b = max(visualAnchor, visualHead)
        let extent = visualExtent()
        let linewiseSel = mode == .visualLine
        let firstLine = lineNumber(a), lastLine = lineNumber(b)
        // Linewise, the operated area starts in column 0 (where y, ~ etc. leave the cursor).
        // (column 0 unless the cursor is the start, as in Vim's do_pending_operator()).
        let lines = Region(start: visualHead < visualAnchor ? visualHead : startOfLine(firstLine), end: b, linewise: true, inclusive: false)
        let region: Region
        if linewiseSel {
            region = lines
        } else if b >= lineEnd(b) {
            // Ending on a line's NUL selects its line break.
            region = Region(start: a, end: b < length ? b + 1 : b, linewise: false, inclusive: false)
        } else {
            region = Region(start: a, end: b, linewise: false, inclusive: true)
        }
        lastVisual = (visualAnchor, visualHead, mode)
        visualMarks = (firstLine, lastLine)
        if !hintRegistered { commandStart = position(region.start) }
        mode = .normal
        tv.setSelectedRange(NSRange(location: a, length: 0))
        switch cmd {
        case "y":
            applyOperator("y", region, blackHole: blackHole, fromVisual: true)
            return .done
        case "Y":
            applyOperator("y", lines, blackHole: blackHole, fromVisual: true)
            return .done
        case "d", "x", "<Del>":
            applyOperator("d", region, blackHole: blackHole, fromVisual: true)
        case "X", "D":
            applyOperator("d", lines, blackHole: blackHole, fromVisual: true)
        case "c", "s":
            beginChange(visual: extent)
            applyOperator("c", region, blackHole: blackHole, fromVisual: true)
            return .done
        case "C", "S", "R":
            beginChange(visual: extent)
            applyOperator("c", lines, blackHole: blackHole, fromVisual: true)
            return .done
        case "r":
            let s = arg == "<Tab>" ? "\t" : arg
            guard (s as NSString).length == 1 else { return .invalid }
            let range = linewiseSel ? linesRange(firstLine, lastLine) : charRange(region)
            let out = ns.substring(with: range).map { $0 == "\n" ? "\n" : s }.joined()
            edit(range, out)
            setCursor(range.location)
        case "J", "gJ":
            _ = joinLines(firstLine, count: max(2, lastLine - firstLine + 1), spaces: cmd == "J")
        case "~", "u", "U", "g~", "gu", "gU", "g?":
            let op = ["~": "g~", "u": "gu", "U": "gU"][cmd] ?? cmd
            applyOperator(op, region, blackHole: blackHole, fromVisual: true)
        case ">", "<":
            applyOperator(cmd, lines, blackHole: blackHole, times: count, fromVisual: true)
        case "=":
            applyOperator("=", lines, blackHole: blackHole, fromVisual: true)
        case "p", "P":
            guard visualPut(region, keepRegister: cmd == "P") else { return .invalid }
        default:
            return .invalid
        }
        curswant = vcol(cursor)
        commitChange(visual: extent)
        return .done
    }

    /// p/P in Visual mode: the selection is replaced by the register (p also yanks what it replaced).
    private func visualPut(_ region: Region, keepRegister: Bool) -> Bool {
        syncRegisterFromPasteboard()
        let saved = register
        guard !saved.text.isEmpty else { message = "E353: Nothing in register"; return false }
        let firstLine = lineNumber(region.start), lastLine = lineNumber(region.end)
        if region.linewise {
            let deleted = linesRange(firstLine, lastLine)
            if !keepRegister { yankLines(firstLine, lastLine) }
            var text = saved.text
            if !saved.linewise { text += "\n" }
            if lastLine >= lineCount {
                text = String(text.dropLast())   // replacing the last line: no newline after it
            }
            edit(deleted, text)
            setCursor(firstNonBlank(line: firstLine))
        } else {
            let range = charRange(region)
            if !keepRegister, range.length > 0 { yank(range, linewise: false) }
            if saved.linewise {
                edit(range, "\n" + saved.text)
                setCursor(firstNonBlank(line: firstLine + 1))
            } else {
                edit(range, saved.text)
                let len = (saved.text as NSString).length
                setCursor(saved.text.contains("\n") ? range.location : range.location + len - 1)
            }
        }
        return true
    }

    // MARK: - Insert mode

    private func enterInsert(at pos: Int, repeat count: Int = 1, opensLines: Bool = false) {
        beginInsertUndoGroup()
        if !hintRegistered { commandStart = position(max(0, min(pos, length))) }
        mode = .insert
        insertTyped = []
        insertRepeat = max(1, count)
        insertOpensLines = opensLines
        tv.setSelectedRange(NSRange(location: max(0, min(pos, length)), length: 0))
        tv.scrollRangeToVisible(tv.selectedRange())
    }

    /// o / O: opens a line with the current line's indent, one level deeper after a line ending
    /// in "{" (or starting with if/for/while...), or when opening above a "}".
    private func openLine(below: Bool, from pos: Int) -> Int {
        let line = lineNumber(pos)
        let start = startOfLine(line)
        var indent = ns.substring(with: NSRange(location: start, length: firstNonBlank(line: line) - start))
        let trimmed = lineText(line).trimmingCharacters(in: .whitespaces)
        if below {
            let cinwords: Set<String> = ["if", "else", "while", "do", "for", "switch", "case", "default"]
            let first = String(trimmed.prefix { $0.isLetter })
            if trimmed.hasSuffix("{") || trimmed.hasSuffix("(") || trimmed.hasSuffix("[")
                || (cinwords.contains(first) && !trimmed.hasSuffix(";") && !trimmed.hasSuffix("}")) {
                indent += "  "
            }
            let e = endOfLine(line)
            edit(NSRange(location: e, length: 0), "\n" + indent)
            autoIndented = !indent.isEmpty
            tv.autoIndentRange = NSRange(location: e + 1, length: (indent as NSString).length)
            return e + 1 + (indent as NSString).length
        }
        if trimmed.hasPrefix("}") { indent += "  " }
        edit(NSRange(location: start, length: 0), indent + "\n")
        autoIndented = !indent.isEmpty
        tv.autoIndentRange = NSRange(location: start, length: (indent as NSString).length)
        return start + (indent as NSString).length
    }

    private func leaveInsert(esc: KeyInput) {
        // A count repeats what was typed ("3ifoo<Esc>", "2ofoo<Esc>").
        if insertRepeat > 1, !insertTyped.isEmpty {
            let typed = insertTyped
            feedingInsert = true
            for _ in 1..<insertRepeat {
                if insertOpensLines {
                    let caret = openLine(below: true, from: tv.selectedRange().location)
                    tv.setSelectedRange(NSRange(location: caret, length: 0))
                }
                for k in typed { feed(k) }
            }
            feedingInsert = false
        }
        insertRepeat = 1
        var p = tv.selectedRange().location
        // An auto-indent that nothing was typed after is removed again.
        let ls = lineStart(p), le = lineEnd(p)
        if autoIndented, le > ls, p == le,
           ns.substring(with: NSRange(location: ls, length: le - ls)).allSatisfy({ $0 == " " || $0 == "\t" }) {
            edit(NSRange(location: ls, length: le - ls), "")
            p = ls
        }
        autoIndented = false
        lastInsert = position(p)
        if p > lineStart(p) { p -= 1 }
        mode = .normal
        tv.setSelectedRange(NSRange(location: p, length: 0))
        if var r = recording {
            r.keys += insertTyped + [esc]
            lastChange = r
        }
        recording = nil
        endInsertUndoGroup()
        curswant = vcol(p)
    }

    // MARK: - Repeat

    /// The keys of the command being executed, without its counts.
    private func recordedKeys() -> [KeyInput] {
        pendingInputs.enumerated().filter { idx, _ in !countRanges.contains { $0.contains(idx) } }.map(\.element)
    }

    private func commitChange(visual: VisualExtent? = nil) {
        guard !replaying else { return }
        lastChange = Change(keys: recordedKeys(), count: parsedCount, visual: visual)
    }

    /// Starts a change that continues in insert mode; it's committed when insert mode ends.
    private func beginChange(visual: VisualExtent? = nil) {
        beginInsertUndoGroup()
        guard !replaying, recording == nil else { return }
        recording = Change(keys: recordedKeys(), count: parsedCount, visual: visual)
    }

    private func replay(count: Int?) {
        guard let change = lastChange else { return }
        replaying = true
        defer { replaying = false }
        if let v = change.visual {
            // Redo a Visual operation on an area of the same size at the cursor.
            let p = cursor
            let line = min(lineCount, lineNumber(p) + v.lines - 1)
            mode = v.mode
            visualAnchor = p
            if v.mode == .visual {
                visualHead = coladvance(line, v.lines <= 1 ? vcol(p) + v.col - 1 : v.col, oneMore: true)
            } else {
                visualHead = startOfLine(line)
            }
            updateVisualSelection()
        }
        var keys = change.keys
        if let n = count ?? change.count {
            keys = String(n).map { KeyInput(characters: String($0)) } + keys
        }
        for k in keys { feed(k) }
        if isVisual { exitVisual() }
    }

    private func feed(_ k: KeyInput) {
        guard let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: k.modifiers, timestamp: 0,
                                       windowNumber: tv.window?.windowNumber ?? 0, context: nil, characters: k.characters,
                                       charactersIgnoringModifiers: k.charactersIgnoringModifiers, isARepeat: false,
                                       keyCode: k.keyCode) else { return }
        tv.keyDown(with: e)
    }

    // MARK: - Command line

    private func handleCommandLine(_ event: NSEvent) {
        guard let line = commandLine else { return }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let chars = event.charactersIgnoringModifiers ?? ""
        if event.keyCode == 53 || (mods.contains(.control) && (chars == "[" || chars == "c")) {
            cancelCommandLine()
            return
        }
        switch event.keyCode {
        case 51:
            if line.count <= 1 { cancelCommandLine(); return }
            commandLine = String(line.dropLast())
        case 36, 76:
            commandLine = nil
            run(line)
        default:
            if mods.contains(.control) {
                if chars == "u" { commandLine = String(line.prefix(1)) }
                if chars == "w" {
                    var body = String(line.dropFirst())
                    while body.last == " " { body.removeLast() }
                    while let c = body.last, c != " " { body.removeLast() }
                    commandLine = String(line.prefix(1)) + body
                }
                return
            }
            if let c = event.characters, !c.isEmpty, mods.subtracting([.shift, .option, .capsLock]).isEmpty {
                commandLine = line + c
            }
        }
    }

    private func cancelCommandLine() {
        commandLine = nil
        pendingOperator = nil
        searchCount = 1
        if isVisual { updateVisualSelection() }
    }

    private func run(_ line: String) {
        if line.hasPrefix("/") || line.hasPrefix("?") {
            let forward = line.hasPrefix("/")
            var pattern = String(line.dropFirst())
            let count = searchCount
            searchCount = 1
            if pattern.isEmpty {
                guard let ls = lastSearch else { message = "E35: No previous regular expression"; pendingOperator = nil; beep(); return }
                pattern = ls.pattern
            }
            lastSearch = (pattern, forward)
            guard let p = search(pattern, forward: forward, from: cursor, count: count) else {
                pendingOperator = nil
                beep()
                return
            }
            if let po = pendingOperator {
                pendingOperator = nil
                let typed = line.dropFirst().map { KeyInput(characters: String($0)) } + [KeyInput.enter]
                if po.op == "c", !replaying {
                    recording = Change(keys: po.keys + typed, count: po.count, visual: nil)
                }
                applyOperator(po.op, motionRegion(Target(pos: p), from: cursor), blackHole: po.blackHole)
                if po.op != "y", po.op != "c", !replaying {
                    lastChange = Change(keys: po.keys + typed, count: po.count, visual: nil)
                }
                return
            }
            setCursor(p)
            curswant = vcol(cursor)
            return
        }
        exCommand(String(line.dropFirst()))
    }

    /// Parses an Ex line address: N . $ '< '> with +N / -N offsets.
    private func parseAddress(_ s: inout Substring) -> Int? {
        var base: Int?
        if let d = s.first, d.isASCII, d.isNumber {
            let digits = s.prefix { $0.isASCII && $0.isNumber }
            base = Int(digits.prefix(9))
            s = s.dropFirst(digits.count)
        } else if s.first == "." {
            base = lineNumber(cursor)
            s = s.dropFirst()
        } else if s.first == "$" {
            base = lineCount
            s = s.dropFirst()
        } else if s.hasPrefix("'<") || s.hasPrefix("'>") {
            guard let marks = visualMarks else { return nil }
            base = s.hasPrefix("'<") ? marks.first : marks.last
            s = s.dropFirst(2)
        } else if s.first == "+" || s.first == "-" {
            base = lineNumber(cursor)
        }
        guard var value = base else { return nil }
        while let sign = s.first, sign == "+" || sign == "-" {
            s = s.dropFirst()
            let digits = s.prefix { $0.isASCII && $0.isNumber }
            let n = digits.isEmpty ? 1 : (Int(digits.prefix(9)) ?? 1)
            s = s.dropFirst(digits.count)
            value += sign == "+" ? n : -n
        }
        return value
    }

    private func exCommand(_ text: String) {
        var s = Substring(text.trimmingCharacters(in: .whitespaces))
        var range: (Int, Int)?
        if s.first == "%" {
            range = (1, lineCount)
            s = s.dropFirst()
        } else if let a = parseAddress(&s) {
            range = (a, a)
            if s.first == "," || s.first == ";" {
                s = s.dropFirst()
                if let b = parseAddress(&s) { range = (a, b) }
            }
        }
        let cmd = s.trimmingCharacters(in: .whitespaces)
        if let r = range, r.0 > r.1 { range = (r.1, r.0) }
        if let r = range, cmd.isEmpty {
            // ":N" goes to line N (past the end: the last line).
            setCursor(firstNonBlank(line: max(1, min(r.1, lineCount))))
            curswant = vcol(cursor)
            return
        }
        let lines = range.map { (max(1, min($0.0, lineCount)), max(1, min($0.1, lineCount))) }
        let current = (lineNumber(cursor), lineNumber(cursor))
        switch cmd {
        case "w", "w!", "up", "update":
            tv.host?.textViewSave(tv)
            message = "\"\(tv.window?.title ?? "file")\" written"
        case "wq", "wq!", "x", "x!", "xit", "wa", "wqa", "xa":
            tv.host?.textViewSave(tv)
        case "q", "q!", "qa", "qa!", "quit":
            break
        case "noh", "nohl", "nohlsearch":
            break
        case "d", "de", "del", "delete":
            let (a, b) = lines ?? current
            yankLines(a, b)
            deleteLines(a, b)
            setCursor(firstNonBlank(line: min(a, lineCount)))
        case "y", "ya", "yank":
            let (a, b) = lines ?? current
            yankLines(a, b)
        case "j", "join":
            let (a, b) = lines ?? current
            if joinLines(a, count: max(2, b - a + 1), spaces: true) {
                setCursor(firstNonBlank(line: a))
                curswant = vcol(cursor)
            }
        case ">", "<":
            let (a, b) = lines ?? current
            shiftLines(a, b, right: cmd == ">", times: 1)
            setCursor(firstNonBlank(line: b))
        case "&", "&&", "s":
            guard let ls = lastSubstitute else { message = "E35: No previous regular expression"; return }
            let (a, b) = lines ?? current
            substitute(pattern: ls.pattern, replacement: ls.replacement, flags: cmd == "&&" ? ls.flags : "", lines: (a, b))
        default:
            if let name = ["substitute", "s"].first(where: { cmd.hasPrefix($0) }) {
                let body = cmd.dropFirst(name.count)
                if let sep = body.first, !sep.isLetter, !sep.isNumber, sep != " ", sep != "\"", sep != "|", sep != "\\" {
                    substituteCommand(body, lines: lines ?? current)
                    return
                }
            }
            message = "E492: Not an editor command: \(cmd)"
        }
    }

    /// :s/pattern/replacement/flags
    private func substituteCommand(_ body: Substring, lines: (Int, Int)) {
        let sep = body.first!
        var parts: [String] = [""]
        var escaped = false
        for c in body.dropFirst() {
            if escaped {
                if c != sep { parts[parts.count - 1].append("\\") }
                parts[parts.count - 1].append(c)
                escaped = false
            } else if c == "\\" {
                escaped = true
            } else if c == sep, parts.count < 3 {
                parts.append("")
            } else {
                parts[parts.count - 1].append(c)
            }
        }
        if escaped { parts[parts.count - 1].append("\\") }
        var pattern = parts[0]
        let replacement = parts.count > 1 ? parts[1] : ""
        let flags = parts.count > 2 ? parts[2].trimmingCharacters(in: .whitespaces) : ""
        if pattern.isEmpty {
            guard let ls = lastSearch else { message = "E35: No previous regular expression"; return }
            pattern = ls.pattern
        }
        lastSearch = (pattern, true)
        lastSubstitute = (pattern, replacement, flags)
        substitute(pattern: pattern, replacement: replacement, flags: flags, lines: lines)
    }

    private func substitute(pattern: String, replacement: String, flags: String, lines: (Int, Int)) {
        let ignoreCase: Bool? = flags.contains("i") ? true : (flags.contains("I") ? false : nil)
        guard let re = Self.regex(fromVim: pattern, ignoreCase: ignoreCase) else { message = "E486: Pattern not found: \(pattern)"; beep(); return }
        let global = flags.contains("g")
        let template = Self.template(fromVim: replacement)
        var changed = 0
        var firstChanged = 0, lastChanged = 0
        var out: [String] = []
        for l in lines.0...lines.1 {
            let text = lineText(l)
            let full = NSRange(location: 0, length: (text as NSString).length)
            var replaced: String?
            if global {
                let n = re.numberOfMatches(in: text, range: full)
                if n > 0 {
                    changed += n
                    replaced = re.stringByReplacingMatches(in: text, range: full, withTemplate: template)
                }
            } else if let m = re.firstMatch(in: text, range: full) {
                changed += 1
                let rep = re.replacementString(for: m, in: text, offset: 0, template: template)
                replaced = (text as NSString).replacingCharacters(in: m.range, with: rep)
            }
            if let replaced {
                if firstChanged == 0 { firstChanged = l }
                lastChanged = l
                out.append(replaced)
            } else {
                out.append(text)
            }
        }
        if !hintRegistered { commandStart = (lines.0, 0) }
        guard changed > 0 else {
            if !flags.contains("e") { message = "E486: Pattern not found: \(pattern)"; beep() }
            return
        }
        if flags.contains("n") { message = "\(changed) match\(changed == 1 ? "" : "es")"; return }
        let start = startOfLine(firstChanged)
        let region = NSRange(location: start, length: endOfLine(lastChanged) - start)
        let newText = out[(firstChanged - lines.0)...(lastChanged - lines.0)].joined(separator: "\n")
        edit(region, newText)
        let added = newText.filter { $0 == "\n" }.count - (lastChanged - firstChanged)
        setCursor(firstNonBlank(line: lastChanged + added))
        curswant = vcol(cursor)
        if changed > 2 { message = "\(changed) substitutions on \(lastChanged - firstChanged + 1) lines" }
    }

    // MARK: - Vim regular expressions

    /// Compiles a Vim pattern (magic, \v, \V, \c ...) as an ICU regular expression.
    static func regex(fromVim pattern: String, ignoreCase: Bool? = nil) -> NSRegularExpression? {
        var (icu, ic) = icuPattern(fromVim: pattern)
        if ic == nil { ic = ignoreCase }
        var options: NSRegularExpression.Options = [.anchorsMatchLines]
        if ic == true { options.insert(.caseInsensitive) }
        return try? NSRegularExpression(pattern: icu, options: options)
    }

    static func icuPattern(fromVim p: String) -> (String, Bool?) {
        let chars = Array(p)
        var out = ""
        var ignoreCase: Bool?
        var magic = 1   // 2 very magic (\v), 1 magic, 0 nomagic (\M), -1 very nomagic (\V)
        var i = 0
        func atBranchStart() -> Bool { out.isEmpty || out.hasSuffix("(") || out.hasSuffix("|") || out.hasSuffix("(?:") }
        func literal(_ c: Character) -> String { "\\^$.|?*+()[]{}".contains(c) ? "\\\(c)" : String(c) }
        func brace(_ from: Int) -> Int {   // a {n,m} quantifier; returns the index after it
            var j = from
            var body = ""
            while j < chars.count, chars[j] != "}" {
                if chars[j] != "\\" { body.append(chars[j]) }
                j += 1
            }
            let lazy = body.hasPrefix("-")
            if lazy { body.removeFirst() }
            if body.isEmpty {
                out += lazy ? "*?" : "*"
            } else {
                if body.hasPrefix(",") { body = "0" + body }
                out += "{\(body)}" + (lazy ? "?" : "")
            }
            return j + 1
        }
        func bracket(_ from: Int) -> Int? {   // copies a [...] collection; returns the index after it
            var j = from + 1
            if j < chars.count, chars[j] == "^" { j += 1 }
            if j < chars.count, chars[j] == "]" { j += 1 }
            while j < chars.count, chars[j] != "]" {
                if chars[j] == "[", j + 1 < chars.count, chars[j + 1] == ":",
                   let close = chars[(j + 2)...].firstIndex(of: "]") { j = close + 1; continue }
                if chars[j] == "\\" { j += 1 }
                j += 1
            }
            guard j < chars.count else { return nil }
            var body = ""
            var k = from + 1
            while k < j {
                let c = chars[k]
                if c == "[", k + 1 < j, chars[k + 1] == ":", let close = chars[(k + 2)..<j].firstIndex(of: "]") {
                    body += String(chars[k...close])
                    k = close + 1
                    continue
                }
                if c == "\\", k + 1 < j {
                    let n = chars[k + 1]
                    body += n == "e" ? "\\x{1b}" : "\\\(n)"
                    k += 2
                    continue
                }
                body += c == "[" || c == "&" ? "\\\(c)" : String(c)
                k += 1
            }
            out += "[" + body + "]"
            return j + 1
        }
        while i < chars.count {
            let c = chars[i]
            if c == "\\", i + 1 < chars.count {
                let n = chars[i + 1]
                i += 2
                switch n {
                case "c": ignoreCase = true
                case "C": ignoreCase = false
                case "v": magic = 2
                case "m": magic = 1
                case "M": magic = 0
                case "V": magic = -1
                case "<", ">": out += magic == 2 ? literal(n) : "\\b"
                case "(", ")", "|": out += magic == 2 ? literal(n) : String(n)
                case "+", "?": out += magic == 2 ? literal(n) : String(n)
                case "=": out += magic == 2 ? "=" : "?"
                case "{":
                    if magic == 2 { out += "\\{" } else { i = brace(i) }
                case "%":
                    if i < chars.count, chars[i] == "(" { out += "(?:"; i += 1 } else { out += "%" }
                case "s", "S", "d", "D", "w", "W": out += "\\\(n)"
                case "a": out += "[A-Za-z]"
                case "A": out += "[^A-Za-z]"
                case "l": out += "[a-z]"
                case "L": out += "[^a-z]"
                case "u": out += "[A-Z]"
                case "U": out += "[^A-Z]"
                case "x": out += "[0-9A-Fa-f]"
                case "X": out += "[^0-9A-Fa-f]"
                case "o": out += "[0-7]"
                case "O": out += "[^0-7]"
                case "h": out += "[A-Za-z_]"
                case "H": out += "[^A-Za-z_]"
                case "k", "i", "f", "p", "K", "I", "F", "P": out += "\\w"
                case "n": out += "\\n"
                case "t": out += "\\t"
                case "e": out += "\\x{1b}"
                case "r": out += "\\r"
                case "_":
                    if i < chars.count {
                        let m = chars[i]
                        i += 1
                        out += m == "." ? "[\\s\\S]" : (m == "s" ? "\\s" : "\\\(m)")
                    }
                case "z":
                    i += 1   // \zs \ze: not supported, ignored
                case "1", "2", "3", "4", "5", "6", "7", "8", "9":
                    out += "\\\(n)"
                case ".", "*":
                    out += magic >= 1 ? literal(n) : String(n)
                case "[":
                    if magic < 1, let next = bracket(i - 1) { i = next } else { out += "\\[" }
                case "~":
                    out += "~"
                default:
                    out += literal(n)
                }
                continue
            }
            switch c {
            case "^":
                out += magic >= 0 && atBranchStart() ? "^" : "\\^"
            case "$":
                let rest = String(chars[(i + 1)...])
                let atEnd = rest.isEmpty || rest.hasPrefix("\\|") || rest.hasPrefix("\\)")
                    || (magic == 2 && (rest.hasPrefix("|") || rest.hasPrefix(")")))
                out += magic >= 0 && atEnd ? "$" : "\\$"
            case ".", "*":
                out += magic >= 1 ? String(c) : literal(c)
            case "[":
                if magic >= 1, let next = bracket(i) { i = next; continue }
                out += "\\["
            case "(", ")", "|", "+", "?":
                out += magic == 2 ? String(c) : literal(c)
            case "=":
                out += magic == 2 ? "?" : "="
            case "{":
                if magic == 2 { i = brace(i + 1); continue }
                out += "\\{"
            case "<", ">":
                out += magic == 2 ? "\\b" : String(c)
            default:
                out += literal(c)
            }
            i += 1
        }
        return (out, ignoreCase)
    }

    /// Translates a Vim :s replacement (& \0-\9 \r \n \t) to an ICU template.
    static func template(fromVim r: String) -> String {
        let chars = Array(r)
        var out = ""
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "\\", i + 1 < chars.count {
                let d = chars[i + 1]
                i += 2
                switch d {
                case "0"..."9": out += "$\(d)"
                case "n", "r": out += "\n"
                case "t": out += "\t"
                case "\\": out += "\\\\"
                case "$": out += "\\$"
                case "u", "U", "l", "L", "e", "E": break   // case modifiers: not supported
                default: out.append(d)
                }
                continue
            }
            switch c {
            case "&": out += "$0"
            case "$": out += "\\$"
            default: out.append(c)
            }
            i += 1
        }
        return out
    }
}
