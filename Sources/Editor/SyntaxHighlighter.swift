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
    static let jsGlobals: Set<String> = ["Pebble", "console", "localStorage", "watch", "screen", "JSON", "Math",
                                         "Date", "Promise", "Object", "Array", "String", "Number", "Timer", "Poco",
                                         "XMLHttpRequest", "navigator"]

    let language: Language

    func tokens(in text: String) -> [(NSRange, TokenKind)] {
        let s = Array(text.utf16)
        let n = s.count
        var out: [(NSRange, TokenKind)] = []
        out.reserveCapacity(n / 4)
        let isJS = language == .javascript
        let isJSON = language == .json
        let keywords = isJS ? Self.jsKeywords : Self.cKeywords
        let sdk = SDKSymbols.shared
        let project = language == .c ? projectSymbols(text) : (functions: Set<String>(), types: Set<String>())
        var i = 0
        var lineStart = true

        @inline(__always) func isIdentStart(_ c: UInt16) -> Bool { (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || (isJS && c == 36) }
        @inline(__always) func isIdent(_ c: UInt16) -> Bool { isIdentStart(c) || (c >= 48 && c <= 57) }

        while i < n {
            let c = s[i]
            if c == 10 { lineStart = true; i += 1; continue }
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

            // Strings
            if c == 34 || c == 39 || (isJS && c == 96) {
                let quote = c
                let start = i
                i += 1
                while i < n, s[i] != quote {
                    if s[i] == 92 { i += 2; continue }
                    if s[i] == 10 && quote != 96 { break }
                    i += 1
                }
                i = min(n, i + 1)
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
                if keywords.contains(word) { out.append((range, .keyword)); continue }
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
            i += 1
        }
        return out
    }

    private static let fnDef = try! NSRegularExpression(
        pattern: #"^[A-Za-z_][\w \t\*]*?\b([A-Za-z_]\w*)\s*\([^;{)]*\)\s*\{"#, options: [.anchorsMatchLines])
    private static let typeDef = try! NSRegularExpression(
        pattern: #"(?:typedef\s+[^;{]*?\b([A-Za-z_]\w*)\s*;|^\}\s*([A-Za-z_]\w*)\s*;|\b(?:struct|enum|union)\s+([A-Za-z_]\w*))"#,
        options: [.anchorsMatchLines])

    private func projectSymbols(_ text: String) -> (functions: Set<String>, types: Set<String>) {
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

    func apply(to storage: NSTextStorage, theme: EditorTheme) {
        let full = NSRange(location: 0, length: storage.length)
        let font = EditorTheme.font
        let bold = EditorTheme.boldFont
        storage.beginEditing()
        storage.addAttributes([.foregroundColor: theme.text, .font: font], range: full)
        for (range, kind) in tokens(in: storage.string) where NSMaxRange(range) <= storage.length {
            storage.addAttribute(.foregroundColor, value: color(kind, theme), range: range)
            if kind == .keyword { storage.addAttribute(.font, value: bold, range: range) }
        }
        storage.endEditing()
    }
}
