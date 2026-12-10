import XCTest
import AppKit

/// Typing niceties: closing brackets and quotes, automatic indent, Tab on selections, breakpoints
/// that follow the code. Each test types through the same NSTextView entry points a keypress uses
/// (insertText, insertNewline, deleteBackward, insertTab) and checks the exact text and caret.
@MainActor
final class EditingTests: XCTestCase {
    private var tv: CodeTextView!
    private var host: MovesRecorder!

    override func setUp() async throws {
        let (_, view) = CodeTextView.make()
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        view.autoPairsOverride = true
        view.vimEnabledOverride = false   // plain Mac editing
        host = MovesRecorder()
        view.host = host
        tv = view
    }

    /// Loads text with `|` marking the caret (or `[...]` a selection).
    private func load(_ marked: String) {
        var text = marked
        var sel = NSRange(location: 0, length: 0)
        if let a = text.firstIndex(of: "["), let b = text.firstIndex(of: "]"), a < b, marked.contains("[") && marked.contains("]") && !marked.contains("|") {
            let start = text.distance(from: text.startIndex, to: a)
            text.remove(at: a)
            let b2 = text.firstIndex(of: "]")!
            let end = text.distance(from: text.startIndex, to: b2)
            text.remove(at: b2)
            sel = NSRange(location: (String(text.prefix(start)) as NSString).length,
                          length: (String(text.prefix(end)) as NSString).length - (String(text.prefix(start)) as NSString).length)
        } else if let i = text.firstIndex(of: "|") {
            let off = (String(text[..<i]) as NSString).length
            text.remove(at: i)
            sel = NSRange(location: off, length: 0)
        }
        tv.setText(text)
        tv.setSelectedRange(sel)
    }

    /// The text with `|` at the caret.
    private var marked: String {
        let ns = tv.string as NSString
        let sel = tv.selectedRange()
        if sel.length > 0 {
            return ns.substring(to: sel.location) + "[" + ns.substring(with: sel) + "]" + ns.substring(from: NSMaxRange(sel))
        }
        return ns.substring(to: sel.location) + "|" + ns.substring(from: sel.location)
    }

    private func type(_ s: String) {
        for ch in s {
            switch ch {
            case "\n": tv.insertNewline(nil)
            case "\u{8}": tv.deleteBackward(nil)
            case "\t": tv.insertTab(nil)
            default: tv.insertText(String(ch), replacementRange: tv.selectedRange())
            }
        }
    }

    // MARK: Closing pairs

    func testOpenersInsertTheirCloser() {
        for (open, close) in [("(", ")"), ("[", "]"), ("{", "}"), ("\"", "\""), ("'", "'")] {
            load("x = |")
            type(open)
            XCTAssertEqual(marked, "x = \(open)|\(close)", "typing \(open)")
        }
    }

    func testTypingInsideAndThroughAPair() {
        load("|")
        type("foo(bar, \"baz\")")
        XCTAssertEqual(marked, "foo(bar, \"baz\")|", "typing the closers steps over the auto-inserted ones")
        load("|")
        type("a[i] = f(g(x));")
        XCTAssertEqual(marked, "a[i] = f(g(x));|")
    }

    func testNoCloserBeforeAWord() {
        load("|value")
        type("(")
        XCTAssertEqual(marked, "(|value")
    }

    func testCloserBeforeSemicolonCommaAndCloser() {
        load("f(|);")
        type("(")
        XCTAssertEqual(marked, "f((|));")
        load("x = |;")
        type("\"")
        XCTAssertEqual(marked, "x = \"|\";")
    }

    func testMissingCloserIsTypedNotSkipped() {
        // One "(" is unclosed: typing ")" must add one, not step over the existing ")".
        load("f(g(x|)")
        type(")")
        XCTAssertEqual(marked, "f(g(x)|)")
    }

    func testApostropheInWordsAndEscapes() {
        load("// don|")
        type("'")
        XCTAssertEqual(marked, "// don'|", "apostrophe after a letter")
        load("s = \"a\\|")
        type("\"")
        XCTAssertEqual(marked, "s = \"a\\\"|", "escaped quote")
        load("// it is |")
        type("'")
        XCTAssertEqual(marked, "// it is '|", "no quote pairs in a comment")
    }

    func testClosingQuoteOfAnOpenString() {
        load("s = \"abc|")
        type("\"")
        XCTAssertEqual(marked, "s = \"abc\"|", "an odd quote count means this one closes the string")
    }

    func testBackspaceDeletesAnEmptyPair() {
        load("x = |")
        type("(")
        type("\u{8}")
        XCTAssertEqual(marked, "x = |")
        load("x = (|y)")
        type("\u{8}")
        XCTAssertEqual(marked, "x = |y)", "not empty: only the opener goes")
    }

    func testWrapsASelection() {
        load("x = [a + b];")
        type("(")
        XCTAssertEqual(marked, "x = ([a + b]);")
        load("puts([hello]);")
        type("\"")
        XCTAssertEqual(marked, "puts(\"[hello]\");")
    }

    func testOffSwitch() {
        tv.autoPairsOverride = false
        load("x = |")
        type("(")
        XCTAssertEqual(marked, "x = (|")
    }

    func testOneUndoRemovesTheWholePair() throws {
        load("x = |")
        type("(")
        XCTAssertEqual(marked, "x = (|)")
        let um = try XCTUnwrap(tv.undoManager)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))   // the typing group closes at the end of the event
        um.undo()
        XCTAssertEqual(tv.string, "x = ")
    }

    // MARK: Automatic indent

    func testEnterKeepsTheIndent() {
        load("  int x = 1;|")
        type("\n")
        XCTAssertEqual(marked, "  int x = 1;\n  |")
    }

    func testEnterAfterABraceIndentsOneLevel() {
        load("void f(void) {|")
        type("\n")
        XCTAssertEqual(marked, "void f(void) {\n  |")
    }

    func testEnterBetweenBracesOpensABlock() {
        load("void f(void) {|}")
        type("\n")
        XCTAssertEqual(marked, "void f(void) {\n  |\n}")
        load("  if (x) {|}")
        type("\n")
        XCTAssertEqual(marked, "  if (x) {\n    |\n  }")
    }

    func testTypingABlockEndToEnd() {
        // Typing a function the usual way: the closers appear by themselves, indented right.
        load("|")
        type("void f(void) {\nint x = 0;\nif (x) {\nx++;")
        XCTAssertEqual(marked, "void f(void) {\n  int x = 0;\n  if (x) {\n    x++;|\n  }\n}")
    }

    func testClosingBraceLinesUpWithItsOpener() {
        load("void f(void) {\n  if (x) {\n    y();\n      |")
        type("}")
        XCTAssertEqual(marked, "void f(void) {\n  if (x) {\n    y();\n  }|")
    }

    func testClosingBraceWithTabs() {
        load("void f(void) {\n\tif (x) {\n\t\ty();\n\t\t|")
        type("}")
        XCTAssertEqual(marked, "void f(void) {\n\tif (x) {\n\t\ty();\n\t}|")
    }

    func testBracesInStringsAndCommentsDontCount() {
        load("void f(void) {\n  puts(\"}\"); // }\n    |")
        type("}")
        XCTAssertEqual(marked, "void f(void) {\n  puts(\"}\"); // }\n}|")
    }

    func testIndentUnitIsDetected() {
        XCTAssertEqual(CodeTextView.detectIndent("a {\n    b;\n    c {\n        d;\n    }\n}" as NSString), "    ")
        XCTAssertEqual(CodeTextView.detectIndent("a {\n\tb;\n\tc;\n}" as NSString), "\t")
        XCTAssertEqual(CodeTextView.detectIndent("a {\n  b;\n}" as NSString), "  ")
        XCTAssertEqual(CodeTextView.detectIndent("plain\ntext" as NSString), "  ")
    }

    func testEnterUsesTheFilesIndent() {
        load("void f(void) {\n    int a;\n}\nvoid g(void) {|")
        type("\n")
        XCTAssertEqual(marked, "void f(void) {\n    int a;\n}\nvoid g(void) {\n    |")
        load("void f(void) {\n\tint a;\n}\nvoid g(void) {|")
        type("\n")
        XCTAssertEqual(marked, "void f(void) {\n\tint a;\n}\nvoid g(void) {\n\t|")
    }

    // MARK: Tab and ⇧Tab

    func testTabInsertsToTheNextIndentStop() {
        load("x|")
        type("\t")
        XCTAssertEqual(marked, "x |", "column 1 to 2 with a 2-space indent")
        load("|")
        type("\t")
        XCTAssertEqual(marked, "  |")
    }

    func testTabIndentsSelectedLines() {
        load("[a;\nb;\nc;]")
        tv.insertTab(nil)
        XCTAssertEqual(tv.string, "  a;\n  b;\n  c;")
        tv.insertBacktab(nil)
        XCTAssertEqual(tv.string, "a;\nb;\nc;")
    }

    func testBacktabOnTabIndentedLines() {
        load("\t\t[a;\n\t\tb;]")
        tv.insertBacktab(nil)
        XCTAssertEqual(tv.string, "\ta;\n\tb;")
    }

    // MARK: Wrapped lines

    func testWrappedLinesHangUnderTheirIndent() throws {
        load("a;\n    b;\n\tc;|")
        let storage = try XCTUnwrap(tv.textStorage)
        let ns = tv.string as NSString
        func head(_ line: Int) -> CGFloat {
            let p = storage.attribute(.paragraphStyle, at: tv.lineStarts[line - 1], effectiveRange: nil) as? NSParagraphStyle
            return p?.headIndent ?? -1
        }
        let w = tv.charWidth
        XCTAssertEqual(head(1), 2 * w, accuracy: 0.01, "top level: continuation one level in")
        XCTAssertEqual(head(2), 6 * w, accuracy: 0.01, "4 spaces + one level")
        XCTAssertEqual(head(3), 4 * w, accuracy: 0.01, "a tab counts as 2 columns")
        // Editing a line's indent updates its style.
        tv.setSelectedRange(NSRange(location: 0, length: 0))
        type("  ")
        XCTAssertEqual(head(1), 4 * w, accuracy: 0.01)
        _ = ns
    }

    // MARK: Breakpoints follow the code

    func testLinesMoveWithInsertsAndDeletes() {
        load("a\nb|\nc\nd")
        type("\n")
        XCTAssertEqual(host.moves.last?.from, 3, "a line added after line 2: line 3 onwards moves")
        XCTAssertEqual(host.moves.last?.delta, 1)
        load("a\n|b\nc")
        type("\n")
        XCTAssertEqual(host.moves.last?.from, 2, "a line break at a line's start moves that line too")
        load("a\nb\nc\nd")
        tv.setSelectedRange(NSRange(location: 2, length: 4))   // "b\nc\n"
        tv.insertText("", replacementRange: tv.selectedRange())
        XCTAssertEqual(host.moves.last?.from, 3)
        XCTAssertEqual(host.moves.last?.delta, -2)
    }

    func testWorkspaceMovesAndDropsBreakpoints() {
        let ws = Workspace.shared
        let url = URL(fileURLWithPath: "/tmp/editing-test.c")
        ws.breakpoints[url] = [2, 5, 9]
        ws.moveBreakpoints(in: url, from: 4, delta: 2)
        XCTAssertEqual(ws.breakpoints[url], [2, 7, 11])
        ws.moveBreakpoints(in: url, from: 6, delta: -2)   // lines 6 and 7 deleted
        XCTAssertEqual(ws.breakpoints[url], [2, 9], "the breakpoint on a deleted line goes")
        ws.breakpoints[url] = nil
    }
}

/// Records the line moves an editor reports (for breakpoints).
@MainActor
private final class MovesRecorder: CodeTextViewHost {
    var moves: [(from: Int, delta: Int)] = []
    func textViewDidChange(_ view: CodeTextView) {}
    func textView(_ view: CodeTextView, toggleBreakpointAt line: Int) {}
    func textViewSave(_ view: CodeTextView) {}
    func textView(_ view: CodeTextView, completionsFor prefix: String, line: Int, character: Int) async -> [CompletionItem] { [] }
    func textViewJumpToDefinition(_ view: CodeTextView, line: Int, character: Int) {}
    func textView(_ view: CodeTextView, evaluate expression: String) async -> String? { nil }
    func textViewVimStatusChanged(_ view: CodeTextView) {}
    func textView(_ view: CodeTextView, quickHelpFor word: String, at rect: NSRect) {}
    func textView(_ view: CodeTextView, signatureHelpAt line: Int, character: Int) async -> SignatureHelp? { nil }
    func textView(_ view: CodeTextView, hoverFor word: String, line: Int, character: Int) async -> HoverInfo? { nil }
    func textView(_ view: CodeTextView, linesMovedFrom line: Int, delta: Int) { moves.append((line, delta)) }
}

@MainActor
final class UndoPerFileTests: XCTestCase {
    func testEachEditorHasItsOwnUndo() throws {
        let (_, a) = CodeTextView.make(), (_, b) = CodeTextView.make()
        a.vimEnabledOverride = false; b.vimEnabledOverride = false
        a.setText(""); b.setText("")
        a.insertText("one", replacementRange: a.selectedRange())
        b.insertText("two", replacementRange: b.selectedRange())
        let ua = try XCTUnwrap(a.undoManager), ub = try XCTUnwrap(b.undoManager)
        XCTAssertFalse(ua === ub, "separate histories")
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        ua.undo()
        XCTAssertEqual(a.string, "")
        XCTAssertEqual(b.string, "two", "undo in one file leaves the other alone")
    }
}
