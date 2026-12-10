import AppKit
import XCTest

/// The syntax highlighter's lexer: string ends, JS regex literals, and division.
final class HighlighterTests: XCTestCase {
    private func lex(_ src: String, _ language: Language) -> [(text: String, kind: TokenKind)] {
        let ns = src as NSString
        return SyntaxHighlighter(language: language).tokens(in: src).map { (ns.substring(with: $0.0), $0.1) }
    }

    private func kind(of text: String, in tokens: [(text: String, kind: TokenKind)],
                      file: StaticString = #filePath, line: UInt = #line) -> TokenKind? {
        let found = tokens.first { $0.text == text }
        XCTAssertNotNil(found, "no token \"\(text)\" in \(tokens.map(\.text))", file: file, line: line)
        return found?.kind
    }

    // MARK: Strings end at the end of their line

    func testUnclosedCStringEndsAtNewline() {
        let t = lex("char *s = \"hello\nint x = 1;\n", .c)
        XCTAssertEqual(kind(of: "\"hello", in: t), .string)
        XCTAssertEqual(kind(of: "int", in: t), .keyword)
        XCTAssertEqual(kind(of: "1", in: t), .number)
    }

    func testUnclosedCStringDoesNotHidePreprocessorOnNextLine() {
        let t = lex("char *s = \"hello\n#include <pebble.h>\n", .c)
        XCTAssertEqual(kind(of: "#include", in: t), .preprocessor)
        XCTAssertEqual(kind(of: "<pebble.h>", in: t), .string)
    }

    func testUnclosedCCharEndsAtNewline() {
        let t = lex("char c = 'a\nreturn 0;", .c)
        XCTAssertEqual(kind(of: "'a", in: t), .character)
        XCTAssertEqual(kind(of: "return", in: t), .keyword)
    }

    func testEscapedNewlineContinuesString() {
        let t = lex("char *s = \"a\\\nb\"; int y;", .c)
        XCTAssertEqual(kind(of: "\"a\\\nb\"", in: t), .string)
        XCTAssertEqual(kind(of: "int", in: t), .keyword)
    }

    func testUnclosedJSStringsEndAtNewline() {
        for q in ["'", "\""] {
            let t = lex("var s = \(q)abc\nlet t = 1;", .javascript)
            XCTAssertEqual(kind(of: "\(q)abc", in: t), .string)
            XCTAssertEqual(kind(of: "let", in: t), .keyword)
        }
    }

    func testJSTemplateLiteralSpansLines() {
        let t = lex("var s = `a\nb`; let t;", .javascript)
        XCTAssertEqual(kind(of: "`a\nb`", in: t), .string)
        XCTAssertEqual(kind(of: "let", in: t), .keyword)
    }

    // MARK: JS regex literals

    func testRegexWithEscapedSlashAndFlags() {
        let t = lex("const r = /ab+c\\/d/gi; let q;", .javascript)
        XCTAssertEqual(kind(of: "/ab+c\\/d/gi", in: t), .string)
        XCTAssertEqual(kind(of: "let", in: t), .keyword)
    }

    func testRegexSlashInsideClass() {
        let t = lex("str.replace(/[/]/g, \"\"); var z;", .javascript)
        XCTAssertEqual(kind(of: "/[/]/g", in: t), .string)
        XCTAssertEqual(kind(of: "\"\"", in: t), .string)
        XCTAssertEqual(kind(of: "var", in: t), .keyword)
    }

    func testRegexAfterParen() {
        let t = lex("if (/^\\d+$/.test(x)) return;", .javascript)
        XCTAssertEqual(kind(of: "/^\\d+$/", in: t), .string)
        XCTAssertEqual(kind(of: "test", in: t), .otherFunction)
        XCTAssertEqual(kind(of: "return", in: t), .keyword)
    }

    func testRegexAfterKeyword() {
        let t = lex("return /x/.test(s);", .javascript)
        XCTAssertEqual(kind(of: "/x/", in: t), .string)
        XCTAssertEqual(kind(of: "test", in: t), .otherFunction)
    }

    func testQuoteInsideRegexDoesNotStartString() {
        let t = lex("var a = /\"/; let b = 1;", .javascript)
        XCTAssertEqual(kind(of: "/\"/", in: t), .string)
        XCTAssertEqual(kind(of: "let", in: t), .keyword)
        XCTAssertEqual(kind(of: "1", in: t), .number)
    }

    func testDoubleSlashInsideRegexIsNotComment() {
        let t = lex("var u = /https?:\\/\\//; let b;", .javascript)
        XCTAssertEqual(kind(of: "/https?:\\/\\//", in: t), .string)
        XCTAssertEqual(kind(of: "let", in: t), .keyword)
        XCTAssertFalse(t.contains { $0.kind == .comment })
    }

    func testUnclosedRegexStaysOnItsLine() {
        let t = lex("x = /abc\nlet z;", .javascript)
        XCTAssertFalse(t.contains { $0.kind == .string })
        XCTAssertEqual(kind(of: "let", in: t), .keyword)
    }

    // MARK: Division is still division

    func testDivisionBetweenIdentifiers() {
        let t = lex("x = a / b / c; let d;", .javascript)
        XCTAssertFalse(t.contains { $0.kind == .string })
        XCTAssertEqual(kind(of: "let", in: t), .keyword)
    }

    func testDivisionThenLineComment() {
        let t = lex("x = y / 2; // c", .javascript)
        XCTAssertEqual(kind(of: "2", in: t), .number)
        XCTAssertEqual(kind(of: "// c", in: t), .comment)
        XCTAssertFalse(t.contains { $0.kind == .string })
    }

    func testDivisionAfterClosingBrackets() {
        let t = lex("a[0] / 2 / x; f() / 3 / y; this / 2 / z;", .javascript)
        XCTAssertFalse(t.contains { $0.kind == .string })
    }

    func testCHasNoRegexLiterals() {
        let t = lex("x = (a) / b; y = (/ 2 /); int z;", .c)
        XCTAssertFalse(t.contains { $0.kind == .string })
        XCTAssertEqual(kind(of: "int", in: t), .keyword)
    }

    // MARK: Incremental colouring matches a full colouring

    func testIncrementalUpdateMatchesFullColouring() {
        let theme = EditorTheme.dark
        for (language, typed) in [(Language.c, "char *s = \"hello"), (.javascript, "var a = /\"/; x = y / 2; // c")] {
            let storage = NSTextStorage(string: (0..<20).map { "int v\($0) = 1; // c \"q\"\n" }.joined())
            let hl = SyntaxHighlighter(language: language)
            hl.apply(to: storage, theme: theme)
            var pos = (storage.string as NSString).range(of: "int v5").location
            for ch in typed + "\n" {
                storage.replaceCharacters(in: NSRange(location: pos, length: 0), with: String(ch))
                let start = (storage.string as NSString).lineRange(for: NSRange(location: pos, length: 0)).location
                hl.update(storage, theme: theme, from: start, editEnd: pos + 1)
                pos += 1
            }
            let fresh = NSTextStorage(string: storage.string)
            hl.apply(to: fresh, theme: theme)
            for i in 0..<storage.length {
                let a = storage.attribute(.foregroundColor, at: i, effectiveRange: nil) as? NSColor
                let b = fresh.attribute(.foregroundColor, at: i, effectiveRange: nil) as? NSColor
                if a != b { XCTFail("\(language): colour differs at \(i)"); break }
            }
        }
    }
}
