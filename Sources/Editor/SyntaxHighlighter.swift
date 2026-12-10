import AppKit

/// Symbols declared by the Pebble SDK headers, so SDK calls/types/constants get Xcode's "other" colors.
final class SDKSymbols: @unchecked Sendable {
    static let shared = SDKSymbols()
    private(set) var functions: Set<String> = []
    private(set) var types: Set<String> = []
    private(set) var constants: Set<String> = []
    private(set) var macros: Set<String> = []
    private var loaded = false
    private let lock = NSLock()

    func load(platform: String = "emery") {
        lock.lock(); defer { lock.unlock() }
        guard !loaded, let inc = Toolchain.shared.includeDirectory(platform: platform) else { return }
        loaded = true
        for name in ["pebble.h", "gcolor_definitions.h", "pebble_fonts.h"] {
            guard let text = try? String(contentsOf: inc.appendingPathComponent(name), encoding: .utf8) else { continue }
            scan(text)
        }
        types.formUnion(["uint8_t", "uint16_t", "uint32_t", "uint64_t", "int8_t", "int16_t", "int32_t", "int64_t",
                         "size_t", "time_t", "bool", "tm"])
    }

    private func matches(_ pattern: String, _ text: String, group: Int = 1) -> [String] {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]) else { return [] }
        let ns = text as NSString
        return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap {
            $0.range(at: group).location == NSNotFound ? nil : ns.substring(with: $0.range(at: group))
        }
    }

    private func scan(_ text: String) {
        macros.formUnion(matches(#"^\s*#define\s+([A-Za-z_]\w*)"#, text))
        types.formUnion(matches(#"typedef\s+[^;{]*?\b([A-Za-z_]\w*)\s*;"#, text))
        types.formUnion(matches(#"^\}\s*([A-Za-z_]\w*)\s*;"#, text))
        types.formUnion(matches(#"typedef\s+[\w\s\*]+\(\s*\*\s*([A-Za-z_]\w*)\s*\)"#, text))
        functions.formUnion(matches(#"^[A-Za-z_][\w\s\*]*?\b([a-z_][A-Za-z0-9_]*)\s*\([^;]*\)\s*;"#, text))
        constants.formUnion(matches(#"^\s+([A-Z][A-Za-z0-9_]*)\s*(?:=[^,\n]*)?,?\s*(?://.*)?$"#, text))
        functions.subtract(SyntaxHighlighter.cKeywords)
    }
}

enum TokenKind {
    case comment, docComment, string, character, number, keyword, preprocessor, url,
         projectType, projectFunction, otherType, otherFunction, otherConstant, macro, attribute
}

struct SyntaxHighlighter {
    static let cKeywords: Set<String> = [
        "auto", "break", "case", "char", "const", "continue", "default", "do", "double", "else", "enum", "extern",
        "float", "for", "goto", "if", "inline", "int", "long", "register", "restrict", "return", "short", "signed",
        "sizeof", "static", "struct", "switch", "typedef", "union", "unsigned", "void", "volatile", "while",
        "_Bool", "bool", "true", "false", "NULL", "_Static_assert", "__attribute__",
    ]
    static let jsKeywords: Set<String> = [
        "break", "case", "catch", "class", "const", "continue", "debugger", "default", "delete", "do", "else",
        "export", "extends", "finally", "for", "function", "if", "import", "in", "instanceof", "let", "new",
        "return", "super", "switch", "this", "throw", "try", "typeof", "var", "void", "while", "with", "yield",
        "async", "await", "of", "static", "get", "set", "true", "false", "null", "undefined", "from", "as",
    ]
    /// Keywords after which a "/" starts a regex literal rather than a division.
    static let jsRegexPrefixKeywords: Set<String> = [
        "return", "typeof", "case", "do", "else", "in", "of", "new", "delete", "void", "throw", "instanceof",
        "yield", "await",
    ]
    static let jsGlobals: Set<String> = ["Pebble", "console", "localStorage", "watch", "screen", "JSON", "Math",
                                         "Date", "Promise", "Object", "Array", "String", "Number", "Timer", "Poco",
                                         "XMLHttpRequest", "navigator"]

    typealias ProjectSymbols = (functions: Set<String>, types: Set<String>)
    let language: Language
    /// The file's own functions and types; computed from the text when not given.
    var project: ProjectSymbols? = nil

    func tokens(in text: String) -> [(NSRange, TokenKind)] {
        let ns = text as NSString
        return tokens(in: ns, range: NSRange(location: 0, length: ns.length))
    }

    /// Lexes `range` of `text` (which should start at a line start, outside any comment); ranges are absolute.
    func tokens(in text: NSString, range: NSRange) -> [(NSRange, TokenKind)] {
        let n = range.length
        var s = [UInt16](repeating: 0, count: n)
        if n > 0 { s.withUnsafeMutableBufferPointer { text.getCharacters($0.baseAddress!, range: range) } }
        let base = range.location
        var out: [(NSRange, TokenKind)] = []
        out.reserveCapacity(n / 4)
        let isJS = language == .javascript
        let isJSON = language == .json
        let keywords = isJS ? Self.jsKeywords : Self.cKeywords
        let sdk = SDKSymbols.shared
        let project = language == .c ? (self.project ?? Self.projectSymbols(text as String)) : (functions: Set<String>(), types: Set<String>())
        var i = 0
        var lineStart = true
        // JS: whether a "/" here would start a regex literal (the previous significant token is not
        // a value). Reset at each line start so every line start stays a safe place to restart lexing.
        var regexAllowed = true
        func NSRange(location: Int, length: Int) -> Foundation.NSRange { Foundation.NSRange(location: base + location, length: length) }

        @inline(__always) func isIdentStart(_ c: UInt16) -> Bool { (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || (isJS && c == 36) }
        @inline(__always) func isIdent(_ c: UInt16) -> Bool { isIdentStart(c) || (c >= 48 && c <= 57) }

        while i < n {
            let c = s[i]
            if c == 10 { lineStart = true; regexAllowed = true; i += 1; continue }
            if c == 32 || c == 9 { i += 1; continue }

            // Comments
            if c == 47, i + 1 < n, s[i + 1] == 47, !isJSON {
                let start = i
                while i < n, s[i] != 10 { i += 1 }
                let doc = start + 2 < n && s[start + 2] == 47
                out.append((NSRange(location: start, length: i - start), doc ? .docComment : .comment))
                continue
            }
            if c == 47, i + 1 < n, s[i + 1] == 42, !isJSON {
                let start = i
                i += 2
                while i < n, !(s[i] == 42 && i + 1 < n && s[i + 1] == 47) { i += 1 }
                i = min(n, i + 2)
                let doc = start + 2 < n && s[start + 2] == 42
                out.append((NSRange(location: start, length: i - start), doc ? .docComment : .comment))
                lineStart = false
                continue
            }
            // Preprocessor directive
            if c == 35, lineStart, language == .c {
                let start = i
                i += 1
                while i < n, s[i] == 32 { i += 1 }
                while i < n, isIdent(s[i]) { i += 1 }
                let directive = String(utf16CodeUnits: Array(s[(start)..<i]), count: i - start)
                out.append((NSRange(location: start, length: i - start), .preprocessor))
                while i < n, s[i] == 32 { i += 1 }
                if directive.hasSuffix("include"), i < n, s[i] == 60 {   // <header.h>
                    let hs = i
                    while i < n, s[i] != 62, s[i] != 10 { i += 1 }
                    i = min(n, i + 1)
                    out.append((NSRange(location: hs, length: i - hs), .string))
                } else if directive.hasSuffix("define") {
                    let ms = i
                    while i < n, isIdent(s[i]) { i += 1 }
                    if i > ms { out.append((NSRange(location: ms, length: i - ms), .preprocessor)) }
                }
                lineStart = false
                continue
            }
            lineStart = false

            // JS regex literal: a "/" where a value is expected (not after an identifier, number, string,
            // ")" "]" "}"). It must close on its own line, else the "/" is plain division.
            if isJS, c == 47, regexAllowed {
                var j = i + 1
                var inClass = false
                var closed = false
                while j < n {
                    let d = s[j]
                    if d == 10 || d == 13 { break }
                    if d == 92 {                                  // "\" escapes the next character
                        if j + 1 < n, s[j + 1] != 10, s[j + 1] != 13 { j += 2; continue }
                        break
                    }
                    if d == 91 { inClass = true }                 // [
                    else if d == 93 { inClass = false }           // ]
                    else if d == 47, !inClass { closed = true; j += 1; break }
                    j += 1
                }
                if closed {
                    while j < n, s[j] >= 97, s[j] <= 122 { j += 1 }   // flags
                    out.append((NSRange(location: i, length: j - i), .string))
                    i = j
                    regexAllowed = false
                    continue
                }
            }

            // Strings. Only JS template literals span lines; '…' and "…" end at the end of their
            // line when unclosed (unless the newline is escaped), so the next line lexes normally.
            if c == 34 || c == 39 || (isJS && c == 96) {
                let quote = c
                let start = i
                i += 1
                while i < n, s[i] != quote {
                    if s[i] == 92 {                               // escape; "\" + CRLF continues too
                        i += (i + 2 < n && s[i + 1] == 13 && s[i + 2] == 10) ? 3 : 2
                        continue
                    }
                    if (s[i] == 10 || s[i] == 13) && quote != 96 { break }
                    i += 1
                }
                if i < n, s[i] == quote { i += 1 }
                i = min(n, i)
                regexAllowed = false
                var kind: TokenKind = (quote == 39 && language == .c) ? .character : .string
                if isJSON {
                    var j = i
                    while j < n, s[j] == 32 { j += 1 }
                    if j < n, s[j] == 58 { kind = .attribute }   // object key
                }
                out.append((NSRange(location: start, length: i - start), kind))
                continue
            }
            // Numbers
            if (c >= 48 && c <= 57) || (c == 46 && i + 1 < n && s[i + 1] >= 48 && s[i + 1] <= 57) {
                let start = i
                i += 1
                while i < n, isIdent(s[i]) || s[i] == 46 { i += 1 }
                out.append((NSRange(location: start, length: i - start), .number))
                regexAllowed = false
                continue
            }
            // Identifiers
            if isIdentStart(c) {
                let start = i
                while i < n, isIdent(s[i]) { i += 1 }
                let word = String(utf16CodeUnits: Array(s[start..<i]), count: i - start)
                let range = NSRange(location: start, length: i - start)
                if isJSON {
                    if ["true", "false", "null"].contains(word) { out.append((range, .keyword)) }
                    continue
                }
                if keywords.contains(word) {
                    out.append((range, .keyword))
                    regexAllowed = isJS && Self.jsRegexPrefixKeywords.contains(word)
                    continue
                }
                regexAllowed = false
                var j = i
                while j < n, s[j] == 32 { j += 1 }
                let isCall = j < n && s[j] == 40
                let afterDot = start > 0 && s[start - 1] == 46
                if language == .c {
                    if isCall {
                        if project.functions.contains(word) { out.append((range, .projectFunction)) }
                        else if sdk.macros.contains(word) { out.append((range, .macro)) }
                        else { out.append((range, .otherFunction)) }
                    } else if project.types.contains(word) {
                        out.append((range, .projectType))
                    } else if sdk.types.contains(word) {
                        out.append((range, .otherType))
                    } else if sdk.macros.contains(word) {
                        out.append((range, .macro))
                    } else if sdk.constants.contains(word) || (word.count > 2 && word == word.uppercased() && word.contains("_")) {
                        out.append((range, .otherConstant))
                    } else if project.functions.contains(word) {
                        out.append((range, .projectFunction))
                    }
                } else {
                    if isCall { out.append((range, afterDot ? .otherFunction : .projectFunction)) }
                    else if Self.jsGlobals.contains(word) { out.append((range, .otherType)) }
                    else if let f = word.unicodeScalars.first, CharacterSet.uppercaseLetters.contains(f), !afterDot {
                        out.append((range, .otherType))
                    } else if afterDot { out.append((range, .otherConstant)) }
                }
                continue
            }
            // Punctuation: a value can follow anything but a closing bracket. Other characters
            // (non-ASCII identifier letters) count as part of a value.
            regexAllowed = c < 128 && c != 41 && c != 93 && c != 125
            i += 1
        }
        return out
    }

    private static let fnDef = try! NSRegularExpression(
        pattern: #"^[A-Za-z_][\w \t\*]*?\b([A-Za-z_]\w*)\s*\([^;{)]*\)\s*\{"#, options: [.anchorsMatchLines])
    private static let typeDef = try! NSRegularExpression(
        pattern: #"(?:typedef\s+[^;{]*?\b([A-Za-z_]\w*)\s*;|^\}\s*([A-Za-z_]\w*)\s*;|\b(?:struct|enum|union)\s+([A-Za-z_]\w*))"#,
        options: [.anchorsMatchLines])

    static func projectSymbols(_ text: String) -> ProjectSymbols {
        let ns = text as NSString
        let all = NSRange(location: 0, length: ns.length)
        var fns = Set<String>(), types = Set<String>()
        for m in Self.fnDef.matches(in: text, range: all) { fns.insert(ns.substring(with: m.range(at: 1))) }
        for m in Self.typeDef.matches(in: text, range: all) {
            for g in 1...3 where m.range(at: g).location != NSNotFound { types.insert(ns.substring(with: m.range(at: g))) }
        }
        fns.subtract(Self.cKeywords)
        return (fns, types)
    }

    func color(_ kind: TokenKind, _ t: EditorTheme) -> NSColor {
        switch kind {
        case .comment: t.comment
        case .docComment: t.docComment
        case .string: t.string
        case .character: t.character
        case .number: t.number
        case .keyword: t.keyword
        case .preprocessor, .macro: t.preprocessor
        case .url: t.url
        case .projectType: t.projectType
        case .projectFunction: t.projectFunction
        case .otherType: t.otherType
        case .otherFunction: t.otherFunction
        case .otherConstant: t.otherConstant
        case .attribute: t.attribute
        }
    }

    /// Re-colours after an edit, touching only characters whose colour or font actually changes, so
    /// the text system re-lays out just those lines (setting attributes on the whole file, even to
    /// the same values, makes it lay out every line again). Starts at `from`; once past `editEnd`, it
    /// stops at the first line that already matches (the edit's effect, e.g. an opened comment, ended).
    func update(_ storage: NSTextStorage, theme: EditorTheme, from: Int, editEnd: Int?) {
        let length = storage.length
        guard length > 0 else { return }
        let ns = storage.string as NSString
        // Start lexing at the line start, or at the "/*" of a block comment that line is inside.
        var lexStart = ns.lineRange(for: Foundation.NSRange(location: min(from, length), length: 0)).location
        // A line continued with a trailing "\" (e.g. inside a string) is lexed from where it began.
        while lexStart >= 2, ns.character(at: lexStart - 1) == 10, ns.character(at: lexStart - 2) == 92 {
            lexStart = ns.lineRange(for: Foundation.NSRange(location: lexStart - 2, length: 0)).location
        }
        if language != .json, lexStart > 0 {
            let open = ns.range(of: "/*", options: [.literal, .backwards], range: Foundation.NSRange(location: 0, length: lexStart))
            if open.location != NSNotFound {
                let close = ns.range(of: "*/", options: .literal, range: Foundation.NSRange(location: open.location + 2, length: lexStart - open.location - 2))
                if close.location == NSNotFound { lexStart = ns.lineRange(for: Foundation.NSRange(location: open.location, length: 0)).location }
            }
        }
        // A window past the edit is usually enough; if the change runs on past it, lex the rest.
        if let editEnd {
            let windowEnd = min(length, ns.lineRange(for: Foundation.NSRange(location: min(editEnd, length), length: 0)).location + 6000)
            if windowEnd < length {
                let end = NSMaxRange(ns.lineRange(for: Foundation.NSRange(location: windowEnd, length: 0)))
                if recolor(storage, ns, theme, from: from, editEnd: editEnd, upTo: end,
                           tokens: tokens(in: ns, range: Foundation.NSRange(location: lexStart, length: end - lexStart))) { return }
            }
        }
        _ = recolor(storage, ns, theme, from: from, editEnd: editEnd, upTo: length,
                    tokens: tokens(in: ns, range: Foundation.NSRange(location: lexStart, length: length - lexStart)))
    }

    /// Applies `all` from `from` on; returns true if it stopped early because the rest already matched.
    private func recolor(_ storage: NSTextStorage, _ ns: NSString, _ theme: EditorTheme, from: Int, editEnd: Int?,
                         upTo limit: Int, tokens all: [(NSRange, TokenKind)]) -> Bool {
        let length = min(limit, storage.length)
        let font = EditorTheme.font, bold = EditorTheme.boldFont
        // first token that ends after `from`
        var lo = 0, hi = all.count
        while lo < hi { let mid = (lo + hi) / 2; if NSMaxRange(all[mid].0) <= from { lo = mid + 1 } else { hi = mid } }
        var pos = max(0, min(from, length))
        if lo < all.count, all[lo].0.location < pos { pos = all[lo].0.location }
        var idx = lo
        var changed = false
        var lineDirty = false
        var lineHasText = false
        storage.beginEditing()
        defer { storage.endEditing() }
        /// Makes `r` have this colour/font; returns whether anything had to change.
        func ensure(_ r: NSRange, _ color: NSColor, _ f: NSFont) {
            var loc = r.location
            let end = NSMaxRange(r)
            while loc < end {
                var eff = NSRange()
                let attrs = storage.attributes(at: loc, effectiveRange: &eff)
                let runEnd = min(NSMaxRange(eff), end)
                if (attrs[.foregroundColor] as? NSColor) !== color || (attrs[.font] as? NSFont) !== f {
                    if (attrs[.foregroundColor] as? NSColor) != color || (attrs[.font] as? NSFont) != f {
                        storage.addAttributes([.foregroundColor: color, .font: f], range: NSRange(location: loc, length: runEnd - loc))
                        lineDirty = true
                    }
                }
                loc = runEnd
            }
        }
        /// Walks plain text between tokens line by line, checking the stop condition at each line end.
        func plain(_ r: NSRange) -> Bool {
            var loc = r.location
            let end = NSMaxRange(r)
            while loc < end {
                let nl = ns.range(of: "\n", options: .literal, range: NSRange(location: loc, length: end - loc))
                let stop = nl.location == NSNotFound ? end : nl.location + 1
                let piece = NSRange(location: loc, length: stop - loc)
                ensure(piece, theme.text, font)
                if !lineHasText, ns.substring(with: piece).contains(where: { !$0.isWhitespace }) { lineHasText = true }
                if nl.location != NSNotFound {
                    if lineDirty { changed = true }
                    // A whole line past the edit that needed nothing: the rest is already right.
                    if let editEnd, loc > editEnd || nl.location >= editEnd, !lineDirty, lineHasText, nl.location > max(from, editEnd) { return true }
                    lineDirty = false
                    lineHasText = false
                }
                loc = stop
            }
            return false
        }
        while idx < all.count {
            let (r, kind) = all[idx]
            guard NSMaxRange(r) <= length else { break }
            if r.location > pos, plain(NSRange(location: pos, length: r.location - pos)) { return true }
            let start = max(r.location, pos)
            if NSMaxRange(r) > start {
                ensure(NSRange(location: start, length: NSMaxRange(r) - start), color(kind, theme), kind == .keyword ? bold : font)
                lineHasText = true
            }
            pos = max(pos, NSMaxRange(r))
            idx += 1
        }
        // Plain text after the last token: only up to where this lexing reached.
        if pos < length, plain(NSRange(location: pos, length: length - pos)) { return true }
        _ = changed
        return false
    }

    /// Colours everything. `fonts: false` leaves the fonts alone (a theme switch that keeps the font),
    /// which spares the layout manager from measuring every glyph again.
    func apply(to storage: NSTextStorage, theme: EditorTheme, fonts: Bool = true) {
        let full = NSRange(location: 0, length: storage.length)
        let font = EditorTheme.font
        let bold = EditorTheme.boldFont
        storage.beginEditing()
        storage.addAttribute(.foregroundColor, value: theme.text, range: full)
        if fonts { storage.addAttribute(.font, value: font, range: full) }
        if let glow = theme.glow {
            let shadow = NSShadow()
            shadow.shadowColor = glow
            shadow.shadowBlurRadius = 3.5
            shadow.shadowOffset = .zero
            storage.addAttribute(.shadow, value: shadow, range: full)
        } else {
            storage.removeAttribute(.shadow, range: full)
        }
        for (range, kind) in tokens(in: storage.string) where NSMaxRange(range) <= storage.length {
            storage.addAttribute(.foregroundColor, value: color(kind, theme), range: range)
            if fonts, kind == .keyword { storage.addAttribute(.font, value: bold, range: range) }
        }
        storage.endEditing()
    }
}
