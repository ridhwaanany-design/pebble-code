import AppKit

/// Modal Vim editing on top of NSTextView.
/// Normal-mode commands are parsed as [count] operator [count] motion | [count] command.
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
    }

    weak var textView: CodeTextView?
    private(set) var mode: Mode = .normal
    private(set) var commandLine: String?
    private(set) var message: String?
    private var pending: [String] = []
    private var pendingInputs: [KeyInput] = []
    private var register = (text: "", linewise: false)
    private var lastSearch: (pattern: String, forward: Bool)?
    private var lastFind: (char: String, kind: String)?
    private var desiredColumn: Int?
    private var visualAnchor = 0
    private var visualHead = 0
    private var insertRecording: [KeyInput]?
    private var lastChange: [KeyInput] = []
    private var replaying = false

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
    private var ns: NSString { tv.string as NSString }
    private var length: Int { ns.length }
    private var cursor: Int {
        get { mode == .visual || mode == .visualLine ? visualHead : tv.selectedRange().location }
    }

    // MARK: - Entry point

    func handle(_ event: NSEvent) -> Bool {
        guard textView != nil else { return false }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods.contains(.command) { return false }
        message = nil

        if commandLine != nil { handleCommandLine(event); notify(); return true }

        if mode == .insert {
            if event.keyCode == 53 || (mods.contains(.control) && event.charactersIgnoringModifiers == "[") {
                insertRecording?.append(KeyInput(event))
                leaveInsert()
                notify()
                return true
            }
            insertRecording?.append(KeyInput(event))
            return false
        }

        let key = keyName(event)
        if key.isEmpty { return true }
        pending.append(key)
        pendingInputs.append(KeyInput(event))
        let result = mode == .normal ? executeNormal() : executeVisual()
        if result != .incomplete {
            pending.removeAll()
            if result == .invalid { NSSound.beep() }
            pendingInputs.removeAll()
        }
        notify()
        return true
    }

    func didClick() {
        if mode == .visual || mode == .visualLine { mode = .normal }
        if mode == .normal { clampCursor() }
        pending.removeAll()
        notify()
    }

    func reset() {
        mode = .normal
        pending.removeAll()
        commandLine = nil
        notify()
    }

    private func notify() {
        tv.needsDisplay = true
        tv.host?.textViewVimStatusChanged(tv)
    }

    private func keyName(_ e: NSEvent) -> String {
        let mods = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        switch e.keyCode {
        case 123: return "h"
        case 124: return "l"
        case 125: return "j"
        case 126: return "k"
        case 36, 76: return "<CR>"
        case 51: return "<BS>"
        case 53: return "<Esc>"
        case 48: return "<Tab>"
        case 117: return "x"
        default: break
        }
        if mods.contains(.control), let c = e.charactersIgnoringModifiers?.lowercased(), !c.isEmpty { return "<C-\(c)>" }
        return e.characters ?? ""
    }

    // MARK: - Text helpers

    private func lineStart(_ pos: Int) -> Int { ns.lineRange(for: NSRange(location: min(pos, length), length: 0)).location }
    private func lineEnd(_ pos: Int) -> Int {   // index of the newline (or length)
        var end = 0, contentsEnd = 0
        ns.getLineStart(nil, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: min(pos, length), length: 0))
        return contentsEnd
    }
    private func lastCharOfLine(_ pos: Int) -> Int { max(lineStart(pos), lineEnd(pos) - 1) }
    private func firstNonBlank(_ pos: Int) -> Int {
        var i = lineStart(pos)
        let e = lineEnd(pos)
        while i < e, isBlank(char(i)) { i += 1 }
        return i
    }
    private func char(_ i: Int) -> unichar { i >= 0 && i < length ? ns.character(at: i) : 0 }
    private func isBlank(_ c: unichar) -> Bool { c == 32 || c == 9 }
    private func isNewline(_ c: unichar) -> Bool { c == 10 }
    private func charClass(_ c: unichar, bigWord: Bool) -> Int {
        if c == 32 || c == 9 || c == 10 || c == 0 { return 0 }
        if bigWord { return 1 }
        if let u = UnicodeScalar(c), CharacterSet.alphanumerics.contains(u) || c == 95 { return 1 }
        return 2
    }
    private func lineNumber(_ pos: Int) -> Int { tv.line(at: pos) }
    private func posForLine(_ line: Int, column: Int?) -> Int {
        let l = max(1, min(line, tv.lineStarts.count))
        let r = tv.rangeOfLine(l)
        guard let column else { return firstNonBlank(r.location) }
        return min(r.location + column, max(r.location, NSMaxRange(r) - 1))
    }
    private func column(_ pos: Int) -> Int { pos - lineStart(pos) }

    private func setCursor(_ pos: Int, keepColumn: Bool = false) {
        let p = max(0, min(pos, length))
        if mode == .visual || mode == .visualLine {
            visualHead = p
            updateVisualSelection()
        } else {
            tv.setSelectedRange(NSRange(location: p, length: 0))
            clampCursor()
        }
        if !keepColumn { desiredColumn = column(p) }
        tv.scrollRangeToVisible(NSRange(location: p, length: 0))
    }

    private func clampCursor() {
        let p = tv.selectedRange().location
        let end = lineEnd(p)
        if p >= end, end > lineStart(p) {
            tv.setSelectedRange(NSRange(location: end - 1, length: 0))
        }
    }

    private func edit(_ range: NSRange, _ text: String) {
        tv.breakUndoCoalescing()
        tv.replace(range, with: text)
    }

    // MARK: - Motions

    struct Target { var pos: Int; var linewise: Bool; var inclusive: Bool }

    enum ParseResult { case incomplete, done, invalid }

    private func readCount(_ keys: [String], _ i: inout Int) -> Int? {
        var s = ""
        while i < keys.count, let d = keys[i].first, d.isNumber, keys[i].count == 1, !(s.isEmpty && d == "0") {
            s.append(d); i += 1
        }
        return s.isEmpty ? nil : Int(s)
    }

    /// Parses a motion at keys[i...]; returns nil target when incomplete, or .invalid.
    private func parseMotion(_ keys: [String], _ i: inout Int, count: Int, forOperator op: String?) -> (ParseResult, Target?) {
        guard i < keys.count else { return (.incomplete, nil) }
        let k = keys[i]
        i += 1
        let pos = cursor
        switch k {
        case "h", "<BS>":
            return (.done, Target(pos: max(lineStart(pos), pos - count), linewise: false, inclusive: false))
        case "l", " ":
            let limit = op == nil ? lastCharOfLine(pos) : lineEnd(pos)
            return (.done, Target(pos: min(limit, pos + count), linewise: false, inclusive: false))
        case "j", "<C-n>", "<CR>", "+":
            let line = min(tv.lineStarts.count, lineNumber(pos) + count)
            let col = (k == "<CR>" || k == "+") ? nil : (desiredColumn ?? column(pos))
            return (.done, Target(pos: posForLine(line, column: col), linewise: true, inclusive: false))
        case "k", "<C-p>", "-":
            let line = max(1, lineNumber(pos) - count)
            let col = k == "-" ? nil : (desiredColumn ?? column(pos))
            return (.done, Target(pos: posForLine(line, column: col), linewise: true, inclusive: false))
        case "w", "W":
            var p = pos
            let big = k == "W"
            for n in 0..<count {
                let cls = charClass(char(p), bigWord: big)
                // cw behaves like ce
                if op == "c", cls != 0 {
                    p = wordEnd(from: p, big: big, skipCurrent: false)
                    if n == count - 1 { return (.done, Target(pos: p, linewise: false, inclusive: true)) }
                    p += 1
                    continue
                }
                while p < length, charClass(char(p), bigWord: big) == cls, cls != 0 { p += 1 }
                while p < length, charClass(char(p), bigWord: big) == 0 {
                    if op != nil, n == count - 1, isNewline(char(p)) { break }
                    p += 1
                }
            }
            return (.done, Target(pos: min(p, length), linewise: false, inclusive: false))
        case "b", "B":
            var p = pos
            for _ in 0..<count { p = wordStartBackward(from: p, big: k == "B") }
            return (.done, Target(pos: p, linewise: false, inclusive: false))
        case "e", "E":
            var p = pos
            for _ in 0..<count { p = wordEnd(from: p, big: k == "E", skipCurrent: true) }
            return (.done, Target(pos: p, linewise: false, inclusive: true))
        case "0":
            return (.done, Target(pos: lineStart(pos), linewise: false, inclusive: false))
        case "^", "_":
            return (.done, Target(pos: firstNonBlank(pos), linewise: false, inclusive: false))
        case "$":
            let line = min(tv.lineStarts.count, lineNumber(pos) + count - 1)
            let r = tv.rangeOfLine(line)
            let end = op == nil ? max(r.location, NSMaxRange(r) - 1) : max(r.location, NSMaxRange(r) - 1)
            desiredColumn = Int.max / 2
            return (.done, Target(pos: end, linewise: false, inclusive: r.length > 0))
        case "G":
            let line = count == 1 && !hasExplicitCount ? tv.lineStarts.count : count
            return (.done, Target(pos: posForLine(line, column: nil), linewise: true, inclusive: false))
        case "g":
            guard i < keys.count else { return (.incomplete, nil) }
            let k2 = keys[i]; i += 1
            if k2 == "g" {
                let line = hasExplicitCount ? count : 1
                return (.done, Target(pos: posForLine(line, column: nil), linewise: true, inclusive: false))
            }
            if k2 == "e" {
                var p = pos
                for _ in 0..<count { p = wordEndBackward(from: p) }
                return (.done, Target(pos: p, linewise: false, inclusive: true))
            }
            return (.invalid, nil)
        case "}":
            var line = lineNumber(pos)
            for _ in 0..<count {
                line += 1
                while line < tv.lineStarts.count, !isBlankLine(line) { line += 1 }
            }
            let p = line >= tv.lineStarts.count ? length : tv.lineStarts[line - 1]
            return (.done, Target(pos: p, linewise: false, inclusive: false))
        case "{":
            var line = lineNumber(pos)
            for _ in 0..<count {
                line -= 1
                while line > 1, !isBlankLine(line) { line -= 1 }
            }
            return (.done, Target(pos: tv.lineStarts[max(0, line - 1)], linewise: false, inclusive: false))
        case "%":
            guard let m = matchingBracket(from: pos) else { return (.invalid, nil) }
            return (.done, Target(pos: m, linewise: false, inclusive: true))
        case "f", "F", "t", "T":
            guard i < keys.count else { return (.incomplete, nil) }
            let c = keys[i]; i += 1
            lastFind = (c, k)
            guard let p = find(c, kind: k, from: pos, count: count) else { return (.invalid, nil) }
            return (.done, Target(pos: p, linewise: false, inclusive: k == "f" || k == "t"))
        case ";", ",":
            guard let lf = lastFind else { return (.invalid, nil) }
            var kind = lf.kind
            if k == "," { kind = ["f": "F", "F": "f", "t": "T", "T": "t"][kind]! }
            guard let p = find(lf.char, kind: kind, from: pos, count: count, repeating: true) else { return (.invalid, nil) }
            return (.done, Target(pos: p, linewise: false, inclusive: kind == "f" || kind == "t"))
        case "H", "M", "L":
            let visible = tv.visibleRect
            guard let lm = tv.layoutManager, let tc = tv.textContainer else { return (.invalid, nil) }
            let glyphs = lm.glyphRange(forBoundingRect: visible, in: tc)
            let chars = lm.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            let top = lineNumber(chars.location) + (chars.location > 0 ? 1 : 0)
            let bottom = max(top, lineNumber(NSMaxRange(chars)) - 1)
            let line = k == "H" ? top : (k == "L" ? bottom : (top + bottom) / 2)
            return (.done, Target(pos: posForLine(line, column: nil), linewise: true, inclusive: false))
        case "n", "N":
            guard let s = lastSearch, let p = search(s.pattern, forward: k == "n" ? s.forward : !s.forward, from: pos) else {
                message = "Pattern not found"; return (.invalid, nil)
            }
            return (.done, Target(pos: p, linewise: false, inclusive: false))
        case "*", "#":
            let w = wordUnderCursor()
            guard !w.isEmpty else { return (.invalid, nil) }
            let pattern = "\\b" + NSRegularExpression.escapedPattern(for: w) + "\\b"
            lastSearch = (pattern, k == "*")
            guard let p = search(pattern, forward: k == "*", from: pos) else { return (.invalid, nil) }
            return (.done, Target(pos: p, linewise: false, inclusive: false))
        default:
            i -= 1
            return (.invalid, nil)
        }
    }

    private var hasExplicitCount = false

    private func isBlankLine(_ line: Int) -> Bool {
        (ns.substring(with: tv.rangeOfLine(line))).trimmingCharacters(in: .whitespaces).isEmpty
    }

    private func wordEnd(from pos: Int, big: Bool, skipCurrent: Bool) -> Int {
        var p = pos
        if skipCurrent { p += 1 }
        while p < length, charClass(char(p), bigWord: big) == 0 { p += 1 }
        let cls = charClass(char(p), bigWord: big)
        while p + 1 < length, charClass(char(p + 1), bigWord: big) == cls { p += 1 }
        return min(p, max(0, length - 1))
    }

    private func wordStartBackward(from pos: Int, big: Bool) -> Int {
        var p = pos - 1
        while p > 0, charClass(char(p), bigWord: big) == 0 { p -= 1 }
        let cls = charClass(char(p), bigWord: big)
        while p > 0, charClass(char(p - 1), bigWord: big) == cls { p -= 1 }
        return max(0, p)
    }

    private func wordEndBackward(from pos: Int) -> Int {
        var p = pos
        let cls = charClass(char(p), bigWord: false)
        while p > 0, charClass(char(p), bigWord: false) == cls { p -= 1 }
        while p > 0, charClass(char(p), bigWord: false) == 0 { p -= 1 }
        return p
    }

    private func matchingBracket(from pos: Int) -> Int? {
        let pairs: [unichar: (unichar, Int)] = [40: (41, 1), 91: (93, 1), 123: (125, 1), 41: (40, -1), 93: (91, -1), 125: (123, -1)]
        var p = pos
        let e = lineEnd(pos)
        while p < e, pairs[char(p)] == nil { p += 1 }
        guard let (other, dir) = pairs[char(p)] else { return nil }
        let me = char(p)
        var depth = 0
        var i = p
        while i >= 0 && i < length {
            let c = char(i)
            if c == me { depth += 1 } else if c == other { depth -= 1; if depth == 0 { return i } }
            i += dir
        }
        return nil
    }

    private func find(_ c: String, kind: String, from pos: Int, count: Int, repeating: Bool = false) -> Int? {
        guard let target = c.utf16.first else { return nil }
        let start = lineStart(pos), end = lineEnd(pos)
        var p = pos
        var found = 0
        let forward = kind == "f" || kind == "t"
        if repeating && (kind == "t") { p += 1 }
        if repeating && (kind == "T") { p -= 1 }
        while true {
            p += forward ? 1 : -1
            guard p >= start, p < end else { return nil }
            if char(p) == target { found += 1; if found == count { break } }
        }
        switch kind {
        case "t": return p - 1
        case "T": return p + 1
        default: return p
        }
    }

    private func search(_ pattern: String, forward: Bool, from pos: Int) -> Int? {
        let re = (try? NSRegularExpression(pattern: pattern)) ?? (try? NSRegularExpression(pattern: NSRegularExpression.escapedPattern(for: pattern)))
        guard let re else { return nil }
        let all = re.matches(in: tv.string, range: NSRange(location: 0, length: length)).map(\.range.location)
        guard !all.isEmpty else { return nil }
        if forward { return all.first { $0 > pos } ?? all.first }
        return all.last { $0 < pos } ?? all.last
    }

    private func wordUnderCursor() -> String {
        var s = cursor, e = cursor
        while s > 0, charClass(char(s - 1), bigWord: false) == 1 { s -= 1 }
        while e < length, charClass(char(e), bigWord: false) == 1 { e += 1 }
        return e > s ? ns.substring(with: NSRange(location: s, length: e - s)) : ""
    }

    // MARK: - Text objects

    private func textObject(_ kind: String, _ obj: String, count: Int) -> NSRange? {
        let pos = cursor
        let inner = kind == "i"
        switch obj {
        case "w", "W":
            let big = obj == "W"
            var s = pos, e = pos
            let cls = charClass(char(pos), bigWord: big)
            while s > lineStart(pos), charClass(char(s - 1), bigWord: big) == cls { s -= 1 }
            while e < lineEnd(pos), charClass(char(e), bigWord: big) == cls { e += 1 }
            if !inner { while e < lineEnd(pos), charClass(char(e), bigWord: big) == 0 { e += 1 } }
            return NSRange(location: s, length: e - s)
        case "\"", "'", "`":
            let q = obj.utf16.first!
            let ls = lineStart(pos), le = lineEnd(pos)
            var s = pos
            while s >= ls, char(s) != q { s -= 1 }
            var e = (s >= ls ? s : pos) + 1
            if s < ls {   // cursor before the first quote: find the next pair on the line
                s = pos
                while s < le, char(s) != q { s += 1 }
                e = s + 1
            }
            while e < le, char(e) != q { e += 1 }
            guard s >= ls, e < le, char(s) == q, char(e) == q else { return nil }
            return inner ? NSRange(location: s + 1, length: e - s - 1) : NSRange(location: s, length: e - s + 1)
        case "(", ")", "b", "{", "}", "B", "[", "]", "<", ">":
            let open: unichar = ["(": 40, ")": 40, "b": 40, "{": 123, "}": 123, "B": 123, "[": 91, "]": 91, "<": 60, ">": 60][obj]!
            let close: unichar = ["(": 41, ")": 41, "b": 41, "{": 125, "}": 125, "B": 125, "[": 93, "]": 93, "<": 62, ">": 62][obj]!
            var depth = 0
            var s = pos
            if char(s) == close { s -= 1 }
            if char(pos) == open { depth = 0 } else {
                while s >= 0 {
                    let c = char(s)
                    if c == close { depth += 1 } else if c == open { if depth == 0 { break }; depth -= 1 }
                    s -= 1
                }
            }
            if char(pos) == open { s = pos }
            guard s >= 0 else { return nil }
            var e = s + 1
            depth = 0
            while e < length {
                let c = char(e)
                if c == open { depth += 1 } else if c == close { if depth == 0 { break }; depth -= 1 }
                e += 1
            }
            guard e < length else { return nil }
            if inner {
                var innerStart = s + 1, innerEnd = e
                // For a multi-line block, "inner" spans whole lines between the braces.
                if char(innerStart) == 10 { innerStart += 1 }
                let closingLineStart = lineStart(innerEnd)
                let beforeClose = ns.substring(with: NSRange(location: closingLineStart, length: innerEnd - closingLineStart))
                if closingLineStart > innerStart, beforeClose.trimmingCharacters(in: .whitespaces).isEmpty {
                    innerEnd = closingLineStart
                }
                return NSRange(location: innerStart, length: max(0, innerEnd - innerStart))
            }
            return NSRange(location: s, length: e - s + 1)
        default:
            return nil
        }
    }

    // MARK: - Normal mode

    private func executeNormal() -> ParseResult {
        let keys = pending
        var i = 0
        let count1 = readCount(keys, &i)
        guard i < keys.count else { return .incomplete }
        let k = keys[i]
        let count = count1 ?? 1
        hasExplicitCount = count1 != nil

        // Operators
        if ["d", "c", "y", ">", "<", "="].contains(k) {
            i += 1
            let count2 = readCount(keys, &i)
            guard i < keys.count else { return .incomplete }
            let total = count * (count2 ?? 1)
            hasExplicitCount = count1 != nil || count2 != nil
            if keys[i] == k {   // dd, cc, yy, >>, <<
                let line = lineNumber(cursor)
                let last = min(tv.lineStarts.count, line + total - 1)
                applyOperator(k, range: linesRange(line, last), linewise: true)
                recordChange(k != "y")
                return .done
            }
            if keys[i] == "i" || keys[i] == "a" {
                guard i + 1 < keys.count else { return .incomplete }
                guard let r = textObject(keys[i], keys[i + 1], count: total) else { return .invalid }
                applyOperator(k, range: r, linewise: false)
                recordChange(k != "y")
                return .done
            }
            let (res, target) = parseMotion(keys, &i, count: total, forOperator: k)
            guard res == .done, let target else { return res }
            applyMotionOperator(k, target)
            recordChange(k != "y")
            return .done
        }

        switch k {
        case "i": beginChange(); enterInsert(at: cursor)
        case "a": beginChange(); enterInsert(at: min(lineEnd(cursor), cursor + (lineEnd(cursor) > lineStart(cursor) ? 1 : 0)))
        case "I": beginChange(); enterInsert(at: firstNonBlank(cursor))
        case "A": beginChange(); enterInsert(at: lineEnd(cursor))
        case "o", "O":
            beginChange()
            let indent = ns.substring(with: NSRange(location: lineStart(cursor), length: firstNonBlank(cursor) - lineStart(cursor)))
            if k == "o" {
                let e = lineEnd(cursor)
                edit(NSRange(location: e, length: 0), "\n" + indent)
                enterInsert(at: e + 1 + (indent as NSString).length)
            } else {
                let s = lineStart(cursor)
                edit(NSRange(location: s, length: 0), indent + "\n")
                enterInsert(at: s + (indent as NSString).length)
            }
        case "v", "V":
            mode = k == "v" ? .visual : .visualLine
            visualAnchor = cursor
            visualHead = cursor
            updateVisualSelection()
        case "x", "X":
            guard lineEnd(cursor) > lineStart(cursor) else { return .done }
            let p = cursor
            let r = k == "x" ? NSRange(location: p, length: min(count, lineEnd(p) - p))
                             : NSRange(location: max(lineStart(p), p - count), length: p - max(lineStart(p), p - count))
            guard r.length > 0 else { return .done }
            yank(r, linewise: false)
            edit(r, "")
            setCursor(r.location)
            recordChange(true)
        case "D", "C":
            let p = cursor
            let r = NSRange(location: p, length: lineEnd(p) - p)
            yank(r, linewise: false)
            edit(r, "")
            if k == "C" { beginChange(); enterInsert(at: p) } else { setCursor(p); recordChange(true) }
        case "s":
            beginChange()
            let p = cursor
            let r = NSRange(location: p, length: min(count, lineEnd(p) - p))
            yank(r, linewise: false)
            edit(r, "")
            enterInsert(at: p)
        case "S":
            beginChange()
            changeLines(lineNumber(cursor), min(tv.lineStarts.count, lineNumber(cursor) + count - 1))
        case "Y":
            let line = lineNumber(cursor)
            yank(linesRange(line, min(tv.lineStarts.count, line + count - 1)), linewise: true)
        case "p", "P":
            paste(after: k == "p", count: count)
            recordChange(true)
        case "r":
            guard i + 1 < keys.count else { return .incomplete }
            let c = keys[i + 1] == "<CR>" ? "\n" : keys[i + 1]
            let p = cursor
            guard p + count <= lineEnd(p) else { return .invalid }
            edit(NSRange(location: p, length: count), String(repeating: c, count: count))
            setCursor(p + count - 1)
            recordChange(true)
        case "J":
            joinLines(lineNumber(cursor), count: max(2, count))
            recordChange(true)
        case "~":
            let p = cursor
            let n = min(count, lineEnd(p) - p)
            guard n > 0 else { return .done }
            let r = NSRange(location: p, length: n)
            edit(r, toggledCase(ns.substring(with: r)))
            setCursor(min(lastCharOfLine(p), p + n))
            recordChange(true)
        case "u":
            for _ in 0..<count { tv.undoManager?.undo() }
            mode = .normal; clampCursor()
        case "<C-r>":
            for _ in 0..<count { tv.undoManager?.redo() }
            clampCursor()
        case ".":
            replay()
        case ":":
            commandLine = ":"
        case "/", "?":
            commandLine = k
        case "<C-d>", "<C-u>", "<C-f>", "<C-b>":
            let visibleLines = max(1, Int(tv.visibleRect.height / ((tv.layoutManager?.defaultLineHeight(for: EditorTheme.font) ?? 16) * 1.18)))
            let delta = (k == "<C-d>" || k == "<C-u>") ? visibleLines / 2 : visibleLines
            let down = k == "<C-d>" || k == "<C-f>"
            let line = max(1, min(tv.lineStarts.count, lineNumber(cursor) + (down ? delta : -delta)))
            setCursor(posForLine(line, column: nil))
            tv.scrollRangeToVisible(NSRange(location: cursor, length: 0))
        case "<C-a>", "<C-x>":
            incrementNumber(by: (k == "<C-a>" ? 1 : -1) * count)
            recordChange(true)
        case "z":
            guard i + 1 < keys.count else { return .incomplete }
            scrollCursor(keys[i + 1])
        case "g" where i + 1 < keys.count && keys[i + 1] == "d":
            tv.jumpToDefinition()
        case "g" where i + 1 < keys.count && keys[i + 1] == "J":
            joinLines(lineNumber(cursor), count: max(2, count), spaces: false)
        case "<Esc>":
            break
        default:
            // Plain motion
            let (res, target) = parseMotion(keys, &i, count: count, forOperator: nil)
            guard res == .done, let target else { return res }
            let keepColumn = ["j", "k", "<C-n>", "<C-p>"].contains(k)
            setCursor(target.pos, keepColumn: keepColumn)
            if k == "$" { desiredColumn = Int.max / 2 }
        }
        return .done
    }

    private func linesRange(_ first: Int, _ last: Int) -> NSRange {
        let start = tv.lineStarts[first - 1]
        let endLine = tv.rangeOfLine(last)
        var end = NSMaxRange(endLine)
        if end < length { end += 1 }   // include newline
        return NSRange(location: start, length: end - start)
    }

    private func applyMotionOperator(_ op: String, _ t: Target) {
        let pos = cursor
        if t.linewise {
            let a = lineNumber(min(pos, t.pos)), b = lineNumber(max(pos, t.pos))
            applyOperator(op, range: linesRange(a, b), linewise: true)
        } else {
            var s = min(pos, t.pos), e = max(pos, t.pos)
            if t.inclusive { e = min(length, e + 1) }
            if s == e { return }
            if s > length { s = length }
            applyOperator(op, range: NSRange(location: s, length: e - s), linewise: false)
        }
    }

    private func applyOperator(_ op: String, range: NSRange, linewise: Bool) {
        switch op {
        case "y":
            yank(range, linewise: linewise)
            if !linewise {
                setCursor(min(cursor, range.location))
            } else if range.location < lineStart(cursor) {
                setCursor(posForLine(lineNumber(range.location), column: column(cursor)))
            }
            if linewise {
                let n = (ns.substring(with: range) as NSString).components(separatedBy: "\n").count - (range.length > 0 && char(NSMaxRange(range) - 1) == 10 ? 1 : 0)
                if n > 2 { message = "\(n) lines yanked" }
            }
        case "d":
            yank(range, linewise: linewise)
            if linewise {
                var r = range
                // Deleting the last line: take the preceding newline instead of the (missing) trailing one.
                if NSMaxRange(r) == length, r.location > 0, char(NSMaxRange(r) - 1) != 10 {
                    r = NSRange(location: r.location - 1, length: r.length + 1)
                }
                edit(r, "")
                setCursor(firstNonBlank(min(r.location == range.location ? r.location : r.location + 1, length)))
            } else {
                edit(range, "")
                setCursor(range.location)
            }
        case "c":
            beginChange()
            if linewise {
                changeLines(lineNumber(range.location), lineNumber(max(range.location, NSMaxRange(range) - 1)))
            } else {
                yank(range, linewise: false)
                edit(range, "")
                enterInsert(at: range.location)
            }
        case ">", "<", "=":
            let first = lineNumber(range.location)
            let last = lineNumber(max(range.location, NSMaxRange(range) - 1))
            tv.setSelectedRange(NSRange(location: tv.lineStarts[first - 1], length: max(0, NSMaxRange(tv.rangeOfLine(last)) - tv.lineStarts[first - 1])))
            if op != "=" { tv.shiftLines(right: op == ">") }
            setCursor(firstNonBlank(tv.lineStarts[first - 1]))
        default: break
        }
    }

    private func changeLines(_ first: Int, _ last: Int) {
        let indentEnd = firstNonBlank(tv.lineStarts[first - 1])
        let indent = ns.substring(with: NSRange(location: tv.lineStarts[first - 1], length: indentEnd - tv.lineStarts[first - 1]))
        let full = linesRange(first, last)
        yank(full, linewise: true)
        let hadNewline = NSMaxRange(full) > 0 && char(NSMaxRange(full) - 1) == 10
        edit(full, indent + (hadNewline ? "\n" : ""))
        enterInsert(at: full.location + (indent as NSString).length)
    }

    private func yank(_ range: NSRange, linewise: Bool) {
        var text = ns.substring(with: range)
        if linewise, !text.hasSuffix("\n") { text += "\n" }
        register = (text, linewise)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        lastPasteboardChange = NSPasteboard.general.changeCount
    }

    private var lastPasteboardChange = -1

    private func paste(after: Bool, count: Int) {
        // Text copied in another app wins over the internal register.
        if NSPasteboard.general.changeCount != lastPasteboardChange, let s = NSPasteboard.general.string(forType: .string) {
            register = (s, s.hasSuffix("\n"))
            lastPasteboardChange = NSPasteboard.general.changeCount
        }
        let text = String(repeating: register.text, count: count)
        guard !text.isEmpty else { return }
        let p = cursor
        if register.linewise {
            if after {
                let e = lineEnd(p)
                if e >= length {
                    edit(NSRange(location: e, length: 0), "\n" + String(text.dropLast()))
                    setCursor(firstNonBlank(e + 1))
                } else {
                    edit(NSRange(location: e + 1, length: 0), text)
                    setCursor(firstNonBlank(e + 1))
                }
            } else {
                let s = lineStart(p)
                edit(NSRange(location: s, length: 0), text)
                setCursor(firstNonBlank(s))
            }
        } else {
            let at = after && lineEnd(p) > lineStart(p) ? p + 1 : p
            edit(NSRange(location: at, length: 0), text)
            setCursor(at + (text as NSString).length - 1)
        }
    }

    private func joinLines(_ line: Int, count: Int, spaces: Bool = true) {
        let last = min(tv.lineStarts.count, line + count - 1)
        guard last > line else { return }
        for _ in line..<last {
            let e = lineEnd(tv.lineStarts[line - 1])
            guard e < length else { break }
            var next = e + 1
            while next < length, isBlank(char(next)) { next += 1 }
            let sep = (!spaces || next >= length || char(next) == 41 || char(next) == 10) ? "" : " "
            edit(NSRange(location: e, length: next - e), sep)
            setCursor(e)
        }
    }

    private func toggledCase(_ s: String) -> String {
        String(s.map { c in c.isUppercase ? Character(c.lowercased()) : Character(c.uppercased()) })
    }

    private func incrementNumber(by delta: Int) {
        let p = cursor
        let ls = lineStart(p), le = lineEnd(p)
        let line = ns.substring(with: NSRange(location: ls, length: le - ls))
        guard let re = try? NSRegularExpression(pattern: "-?\\d+") else { return }
        let col = p - ls
        let lns = line as NSString
        for m in re.matches(in: line, range: NSRange(location: 0, length: lns.length)) where NSMaxRange(m.range) > col {
            let n = (Int(lns.substring(with: m.range)) ?? 0) + delta
            edit(NSRange(location: ls + m.range.location, length: m.range.length), "\(n)")
            setCursor(ls + m.range.location + ("\(n)" as NSString).length - 1)
            return
        }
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
        var r: NSRange
        if mode == .visualLine {
            let a = lineNumber(min(visualAnchor, visualHead)), b = lineNumber(max(visualAnchor, visualHead))
            r = NSRange(location: tv.lineStarts[a - 1], length: NSMaxRange(tv.rangeOfLine(b)) - tv.lineStarts[a - 1])
            if NSMaxRange(r) < length { r.length += 1 }
        } else {
            let s = min(visualAnchor, visualHead), e = min(length, max(visualAnchor, visualHead) + 1)
            r = NSRange(location: s, length: e - s)
        }
        tv.setSelectedRange(r)
    }

    private func executeVisual() -> ParseResult {
        let keys = pending
        var i = 0
        let count = readCount(keys, &i) ?? 1
        guard i < keys.count else { return .incomplete }
        let k = keys[i]
        let sel = tv.selectedRange()
        let linewise = mode == .visualLine
        func exitVisual(to pos: Int) {
            mode = .normal
            tv.setSelectedRange(NSRange(location: min(pos, length), length: 0))
            clampCursor()
        }
        switch k {
        case "<Esc>", "<C-[>":
            exitVisual(to: visualHead)
        case "v":
            if mode == .visual { exitVisual(to: visualHead) } else { mode = .visual; updateVisualSelection() }
        case "V":
            if mode == .visualLine { exitVisual(to: visualHead) } else { mode = .visualLine; updateVisualSelection() }
        case "o":
            swap(&visualAnchor, &visualHead)
            updateVisualSelection()
        case "y":
            yank(sel, linewise: linewise)
            exitVisual(to: sel.location)
        case "d", "x", "X", "D":
            yank(sel, linewise: linewise)
            var r = sel
            if linewise, NSMaxRange(r) == length, r.location > 0, char(NSMaxRange(r) - 1) != 10 {
                r = NSRange(location: r.location - 1, length: r.length + 1)
            }
            mode = .normal
            edit(r, "")
            setCursor(linewise ? firstNonBlank(min(sel.location, length)) : sel.location)
        case "c", "s":
            beginChange()
            mode = .normal
            if linewise {
                changeLines(lineNumber(sel.location), lineNumber(max(sel.location, NSMaxRange(sel) - 1)))
            } else {
                yank(sel, linewise: false)
                edit(sel, "")
                enterInsert(at: sel.location)
            }
        case ">", "<":
            mode = .normal
            tv.setSelectedRange(sel)
            for _ in 0..<count { tv.shiftLines(right: k == ">") }
            setCursor(firstNonBlank(sel.location))
        case "~", "u", "U":
            let s = ns.substring(with: sel)
            let out = k == "~" ? toggledCase(s) : (k == "u" ? s.lowercased() : s.uppercased())
            mode = .normal
            edit(sel, out)
            setCursor(sel.location)
        case "J":
            mode = .normal
            let a = lineNumber(sel.location), b = lineNumber(max(sel.location, NSMaxRange(sel) - 1))
            joinLines(a, count: max(2, b - a + 1))
        case "p", "P":
            let reg = register
            mode = .normal
            edit(sel, reg.linewise && !linewise ? "\n" + reg.text : reg.text)
            setCursor(sel.location)
        case ":":
            commandLine = ":'<,'>"
            visualRangeForCommand = sel
        case "i", "a":
            guard i + 1 < keys.count else { return .incomplete }
            guard let r = textObject(k, keys[i + 1], count: count) else { return .invalid }
            visualAnchor = r.location
            visualHead = max(r.location, NSMaxRange(r) - 1)
            updateVisualSelection()
        default:
            hasExplicitCount = false
            let (res, target) = parseMotion(keys, &i, count: count, forOperator: nil)
            guard res == .done, let target else { return res }
            visualHead = target.pos
            updateVisualSelection()
            tv.scrollRangeToVisible(NSRange(location: visualHead, length: 0))
        }
        return .done
    }

    private var visualRangeForCommand: NSRange?

    // MARK: - Insert mode & dot-repeat

    private func enterInsert(at pos: Int) {
        mode = .insert
        tv.setSelectedRange(NSRange(location: min(pos, length), length: 0))
        tv.breakUndoCoalescing()
    }

    private func leaveInsert() {
        mode = .normal
        tv.breakUndoCoalescing()
        let p = tv.selectedRange().location
        if p > lineStart(p) { tv.setSelectedRange(NSRange(location: p - 1, length: 0)) }
        if let rec = insertRecording, !replaying { lastChange = rec }
        insertRecording = nil
        desiredColumn = column(tv.selectedRange().location)
    }

    /// Starts recording a change that continues into insert mode.
    private func beginChange() {
        guard !replaying else { insertRecording = nil; return }
        insertRecording = pendingInputs
    }

    private func recordChange(_ isChange: Bool) {
        guard isChange, !replaying, mode != .insert else { return }
        lastChange = pendingInputs
    }

    private func replay() {
        guard !lastChange.isEmpty, let window = tv.window else { return }
        replaying = true
        let keys = lastChange
        pending.removeAll()
        for k in keys {
            guard let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: k.modifiers, timestamp: 0,
                                           windowNumber: window.windowNumber, context: nil, characters: k.characters,
                                           charactersIgnoringModifiers: k.charactersIgnoringModifiers, isARepeat: false,
                                           keyCode: k.keyCode) else { continue }
            tv.keyDown(with: e)
        }
        replaying = false
    }

    // MARK: - Command line

    private func handleCommandLine(_ event: NSEvent) {
        guard var line = commandLine else { return }
        switch event.keyCode {
        case 53:
            commandLine = nil
            if mode == .visual || mode == .visualLine { updateVisualSelection() }
            return
        case 51:
            line.removeLast()
            commandLine = line.isEmpty ? nil : line
            return
        case 36, 76:
            commandLine = nil
            run(line)
            return
        default:
            if let c = event.characters, !c.isEmpty, event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.shift).isEmpty {
                line += c
                commandLine = line
            }
        }
    }

    private func run(_ line: String) {
        if line.hasPrefix("/") || line.hasPrefix("?") {
            let pattern = String(line.dropFirst())
            let forward = line.hasPrefix("/")
            if !pattern.isEmpty { lastSearch = (pattern, forward) }
            guard let s = lastSearch, let p = search(s.pattern, forward: forward, from: cursor) else {
                message = "Pattern not found"; return
            }
            if mode == .visual || mode == .visualLine { visualHead = p; updateVisualSelection() } else { setCursor(p) }
            return
        }
        var cmd = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
        var range: (Int, Int)?
        if cmd.hasPrefix("'<,'>"), let sel = visualRangeForCommand {
            range = (lineNumber(sel.location), lineNumber(max(sel.location, NSMaxRange(sel) - 1)))
            cmd.removeFirst(5)
            mode = .normal
        } else if cmd.hasPrefix("%") {
            range = (1, tv.lineStarts.count)
            cmd.removeFirst()
        }
        visualRangeForCommand = nil
        if let n = Int(cmd) { setCursor(posForLine(n, column: nil)); return }
        switch cmd {
        case "w", "w!": tv.host?.textViewSave(tv); message = "\"\(tv.window?.title ?? "file")\" written"
        case "wq", "x", "wq!": tv.host?.textViewSave(tv)
        case "q", "q!", "qa": break
        case "noh", "nohlsearch": lastSearch = nil
        case "$": setCursor(posForLine(tv.lineStarts.count, column: nil))
        default:
            if cmd.hasPrefix("s") && cmd.count > 1 {
                substitute(cmd, lines: range ?? (lineNumber(cursor), lineNumber(cursor)))
            } else {
                message = "Not an editor command: \(cmd)"
            }
        }
    }

    /// :s/pattern/replacement/flags
    private func substitute(_ cmd: String, lines: (Int, Int)) {
        let body = cmd.dropFirst()
        guard let sep = body.first else { return }
        let parts = body.dropFirst().split(separator: sep, maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, let re = try? NSRegularExpression(pattern: parts[0]) else { message = "Invalid pattern"; return }
        let global = parts.count > 2 && parts[2].contains("g")
        let template = parts[1].replacingOccurrences(of: "\\0", with: "$0").replacingOccurrences(of: "&", with: "$0")
            .replacingOccurrences(of: "\\(\\d)", with: "$$$1", options: .regularExpression)
        let start = tv.lineStarts[lines.0 - 1]
        let end = NSMaxRange(tv.rangeOfLine(lines.1))
        let region = NSRange(location: start, length: end - start)
        let text = ns.substring(with: region)
        var changed = 0
        let out = text.components(separatedBy: "\n").map { line -> String in
            let lns = line as NSString
            let full = NSRange(location: 0, length: lns.length)
            if global {
                let n = re.numberOfMatches(in: line, range: full)
                changed += n
                return re.stringByReplacingMatches(in: line, range: full, withTemplate: template)
            }
            guard let m = re.firstMatch(in: line, range: full) else { return line }
            changed += 1
            let rep = re.replacementString(for: m, in: line, offset: 0, template: template)
            return lns.replacingCharacters(in: m.range, with: rep)
        }.joined(separator: "\n")
        guard changed > 0 else { message = "Pattern not found: \(parts[0])"; return }
        edit(region, out)
        setCursor(firstNonBlank(start))
        message = "\(changed) substitution\(changed == 1 ? "" : "s")"
    }
}
