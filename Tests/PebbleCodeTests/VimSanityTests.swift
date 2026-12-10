import AppKit
import XCTest

/// Hand-written checks for things headless Vim can't be the reference for: screen-relative
/// motions, scrolling, mode transitions and the command line.
final class VimSanityTests: XCTestCase {
    @MainActor private func harness(_ text: String, _ line: Int = 1, _ col: Int = 1) -> VimHarness {
        let h = VimHarness(text: text)
        h.place(line: line, col: col)
        return h
    }

    private var longText: String { (1...200).map { "line \($0) text" }.joined(separator: "\n") }

    func testScreenMotionsAndScrollingDoNotCrash() {
        MainActor.assumeIsolated {
            let h = harness(longText, 50, 3)
            for keys in ["H", "M", "L", "3H", "2L", "zz", "zt", "zb", "z<CR>", "z.", "z-", "<C-d>", "<C-u>", "<C-f>", "<C-b>",
                         "<C-d><C-d>", "G<C-u>", "gg<C-u>", "dL", "yH"] {
                h.type(keys)
                XCTAssertEqual(h.mode, .normal, keys)
                XCTAssertEqual(h.tv.selectedRange().length, 0, keys)
                XCTAssertLessThanOrEqual(h.tv.selectedRange().location, (h.text as NSString).length, keys)
            }
        }
    }

    func testCtrlDMovesDownAndCtrlUBack() {
        MainActor.assumeIsolated {
            let h = harness(longText, 1, 1)
            h.type("<C-d>")
            let down = h.cursor.line
            XCTAssertGreaterThan(down, 1)
            h.type("<C-u>")
            XCTAssertEqual(h.cursor.line, 1)
        }
    }

    func testGotoLinePastEndGoesToLastLine() {
        MainActor.assumeIsolated {
            let h = harness("a\nb\n  c", 1, 1)
            h.type(":99<CR>")
            XCTAssertEqual(h.cursor.line, 3)
            XCTAssertEqual(h.cursor.col, 3)
        }
    }

    func testWriteAndQuitWithoutHostAreHarmless() {
        MainActor.assumeIsolated {
            let h = harness("abc", 1, 2)
            for keys in [":w<CR>", ":q<CR>", ":wq<CR>", ":x<CR>", ":q!<CR>", ":noh<CR>", ":bogus<CR>", "ZZ", "ZQ"] {
                h.type(keys)
                XCTAssertEqual(h.text, "abc", keys)
                XCTAssertNil(h.tv.vim.commandLine, keys)
                XCTAssertEqual(h.mode, .normal, keys)
            }
        }
    }

    func testCommandLineTypingAndCancel() {
        MainActor.assumeIsolated {
            let h = harness("abc\ndef", 1, 1)
            h.type(":2")
            XCTAssertEqual(h.tv.vim.commandLine, ":2")
            h.type("<BS>")
            XCTAssertEqual(h.tv.vim.commandLine, ":")
            h.type("<BS>")
            XCTAssertNil(h.tv.vim.commandLine)
            h.type("/de<Esc>")
            XCTAssertNil(h.tv.vim.commandLine)
            XCTAssertEqual(h.cursor.line, 1)
            h.type("x")   // keys after a cancelled command line are normal commands again
            XCTAssertEqual(h.text, "bc\ndef")
        }
    }

    func testVisualModeSwitchingKeepsSelection() {
        MainActor.assumeIsolated {
            let h = harness("one two\nthree four\nfive", 1, 5)
            h.type("v")
            XCTAssertEqual(h.mode, .visual)
            XCTAssertEqual(h.tv.selectedRange(), NSRange(location: 4, length: 1))
            h.type("j")
            XCTAssertEqual(h.tv.selectedRange(), NSRange(location: 4, length: 9))
            h.type("V")
            XCTAssertEqual(h.mode, .visualLine)
            XCTAssertEqual(h.tv.selectedRange(), NSRange(location: 0, length: 19))
            h.type("v")
            XCTAssertEqual(h.mode, .visual)
            XCTAssertEqual(h.tv.selectedRange(), NSRange(location: 4, length: 9))
            h.type("o")
            XCTAssertEqual(h.tv.selectedRange(), NSRange(location: 4, length: 9))
            h.type("<Esc>")
            XCTAssertEqual(h.mode, .normal)
            XCTAssertEqual(h.cursor.line, 1)
            XCTAssertEqual(h.cursor.col, 5)
        }
    }

    /// The original bug: V jumped to the top of the file.
    func testShiftVSelectsTheCurrentLine() {
        MainActor.assumeIsolated {
            let h = harness("a\nb\nc\nd", 3, 1)
            h.type("V")
            XCTAssertEqual(h.mode, .visualLine)
            XCTAssertEqual(h.tv.selectedRange(), NSRange(location: 4, length: 2))
            h.type("j")
            XCTAssertEqual(h.tv.selectedRange(), NSRange(location: 4, length: 3))
        }
    }

    func testGvReselects() {
        MainActor.assumeIsolated {
            let h = harness("one two three", 1, 5)
            h.type("vee<Esc>0gv")
            XCTAssertEqual(h.mode, .visual)
            XCTAssertEqual(h.tv.selectedRange(), NSRange(location: 4, length: 9))
        }
    }

    func testMouseSelectionBecomesVisual() {
        MainActor.assumeIsolated {
            let h = harness("one two three", 1, 1)
            h.tv.setSelectedRange(NSRange(location: 4, length: 3))
            h.tv.vim.didClick()
            XCTAssertEqual(h.mode, .visual)
            h.type("d")
            XCTAssertEqual(h.text, "one  three")
        }
    }

    func testInsertModeUndoIsOneStepAcrossKeys() {
        MainActor.assumeIsolated {
            let h = harness("abc", 1, 1)
            h.type("ofoo<CR>bar<Esc>")
            XCTAssertEqual(h.text, "abc\nfoo\nbar")
            h.type("u")
            XCTAssertEqual(h.text, "abc")
            h.type("<C-r>")
            XCTAssertEqual(h.text, "abc\nfoo\nbar")
            XCTAssertTrue(h.tv.undoManager?.groupsByEvent ?? false, "insert session must hand event grouping back")
        }
    }

    func testFocusLossDuringInsertClosesTheUndoGroup() {
        MainActor.assumeIsolated {
            let h = harness("abc", 1, 1)
            h.type("ix")
            XCTAssertEqual(h.mode, .insert)
            h.tv.vim.suspendInsertUndoGroup()
            XCTAssertEqual(h.tv.undoManager?.groupingLevel, 0)
            XCTAssertTrue(h.tv.undoManager?.groupsByEvent ?? false)
            h.type("y<Esc>")
            XCTAssertEqual(h.text, "xyabc")
            h.type("u")
            XCTAssertEqual(h.text, "xabc")
        }
    }

    func testStatusText() {
        MainActor.assumeIsolated {
            let h = harness("abc", 1, 1)
            h.type("i")
            XCTAssertEqual(h.tv.vim.statusText, "-- INSERT --")
            h.type("<Esc>v")
            XCTAssertEqual(h.tv.vim.statusText, "-- VISUAL --")
            h.type("V")
            XCTAssertEqual(h.tv.vim.statusText, "-- VISUAL LINE --")
            h.type("<Esc>d")
            XCTAssertEqual(h.tv.vim.pendingText, "d")
            h.type("<Esc>")
            XCTAssertEqual(h.tv.vim.pendingText, "")
        }
    }

    func testRegexTranslation() {
        MainActor.assumeIsolated {
            let cases: [(String, String, Bool)] = [
                ("\\<foo\\>", "a foo b", true), ("\\<foo\\>", "afoob", false), ("f(x)", "call f(x)", true),
                ("a\\+b", "aaab", true), ("x\\{2,3}", "xx", true), ("x\\{2,3}", "x", false),
                ("\\(ab\\)\\1", "abab", true), ("foo\\|bar", "bar", true), ("^ab", "xab", false),
                ("a$b", "a$b", true), ("[[:digit:]]\\+", "a12", true), ("\\vfoo(bar)+", "foobarbar", true),
                ("\\cFOO", "foo", true), ("a.c", "abc", true), ("a\\.c", "abc", false), ("\\d\\d", "x42", true),
            ]
            for (pattern, text, matches) in cases {
                let re = VimEngine.regex(fromVim: pattern)
                XCTAssertNotNil(re, pattern)
                let found = re?.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
                XCTAssertEqual(found, matches, "\(pattern) on \(text)")
            }
        }
    }

    /// ⌘Z while still in insert mode closes the insert's undo group behind the engine's back.
    func testMenuUndoDuringInsert() {
        MainActor.assumeIsolated {
            let h = harness("abc", 1, 1)
            h.type("ixy")
            h.tv.undo(nil)   // Edit ▸ Undo
            XCTAssertEqual(h.text, "abc")
            h.type("z<Esc>")
            XCTAssertEqual(h.text, "zabc")
            XCTAssertEqual(h.tv.undoManager?.groupingLevel, 0)
            XCTAssertTrue(h.tv.undoManager?.groupsByEvent ?? false)
            h.type("u")
            XCTAssertEqual(h.text, "abc")
        }
    }

    /// Typing with Vim mode off is plain NSTextView editing.
    func testVimDisabledLeavesKeysToTheTextView() {
        MainActor.assumeIsolated {
            UserDefaults.standard.set(false, forKey: "vimMode")
            defer { UserDefaults.standard.removeObject(forKey: "vimMode") }
            let h = harness("abc", 1, 1)
            h.type("dd")
            XCTAssertEqual(h.text, "ddabc")
        }
    }
}
