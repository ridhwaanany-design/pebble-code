import AppKit
import XCTest

/// Drives a real, offscreen CodeTextView with synthesized key events, one at a time,
/// the way AppKit delivers them in the app (each key is its own event-loop pass, so
/// the undo manager groups exactly as it does for a person typing).
@MainActor
final class VimHarness {
    let window: NSWindow
    let scroll: NSScrollView
    let tv: CodeTextView
    static let pasteboard = NSPasteboard.withUniqueName()

    init(text: String) {
        _ = NSApplication.shared
        (scroll, tv) = CodeTextView.make()
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                          styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        scroll.frame = window.contentView!.bounds
        scroll.autoresizingMask = [.width, .height]
        window.contentView!.addSubview(scroll)
        tv.frame = NSRect(x: 0, y: 0, width: scroll.contentSize.width, height: 600)
        tv.vim.pasteboard = Self.pasteboard
        tv.vim.beepsEnabled = false
        tv.autoPairsOverride = false   // real Vim doesn't close brackets
        Self.pasteboard.clearContents()
        window.makeFirstResponder(tv)
        tv.setText(text)
        tv.vim.reset()
    }

    deinit {
        MainActor.assumeIsolated { window.close() }
    }

    var text: String { tv.string }
    var mode: VimEngine.Mode { tv.vim.mode }

    /// 1-based line and column of the caret (the selection start).
    var cursor: (line: Int, col: Int) {
        let loc = tv.selectedRange().location
        let line = tv.line(at: loc)
        return (line, loc - tv.lineStarts[line - 1] + 1)
    }

    func place(line: Int, col: Int) {
        let r = tv.rangeOfLine(line)
        tv.setSelectedRange(NSRange(location: r.location + max(0, min(col - 1, r.length - 1)), length: 0))
        tv.vim.didClick()
    }

    // MARK: Keys

    /// Splits vim-style key notation ("ciwfoo<Esc>", "<C-r>", "d<lt>") into single keys.
    static func tokenize(_ keys: String) -> [String] {
        var out: [String] = []
        let chars = Array(keys)
        var i = 0
        while i < chars.count {
            if chars[i] == "<", let close = chars[i...].firstIndex(of: ">") {
                let name = String(chars[(i + 1)..<close])
                if Self.special(name) != nil {
                    out.append("<\(name)>")
                    i = close + 1
                    continue
                }
            }
            out.append(String(chars[i]))
            i += 1
        }
        return out
    }

    private static func special(_ name: String) -> (keyCode: UInt16, chars: String, ignoring: String, mods: NSEvent.ModifierFlags)? {
        switch name {
        case "Esc": return (53, "\u{1b}", "\u{1b}", [])
        case "CR": return (36, "\r", "\r", [])
        case "BS": return (51, "\u{7f}", "\u{7f}", [])
        case "Tab": return (48, "\t", "\t", [])
        case "Space": return (49, " ", " ", [])
        case "lt": return (50, "<", "<", [])
        case "Left": return (123, "\u{F702}", "\u{F702}", [.function, .numericPad])
        case "Right": return (124, "\u{F703}", "\u{F703}", [.function, .numericPad])
        case "Down": return (125, "\u{F701}", "\u{F701}", [.function, .numericPad])
        case "Up": return (126, "\u{F700}", "\u{F700}", [.function, .numericPad])
        default:
            if name.hasPrefix("C-"), name.count == 3, let c = name.last, let a = c.asciiValue {
                let ctrl = Character(UnicodeScalar(a & 0x1f))
                return (0x7f, String(ctrl), String(c), [.control])
            }
            return nil
        }
    }

    func event(_ token: String) -> NSEvent {
        var keyCode: UInt16 = 0x7f   // not a key VimEngine treats specially
        var chars = token, ignoring = token
        var mods: NSEvent.ModifierFlags = []
        if token.count > 1, token.hasPrefix("<"), let s = Self.special(String(token.dropFirst().dropLast())) {
            (keyCode, chars, ignoring, mods) = s
        } else if let c = token.first, c.isUppercase {
            mods = [.shift]
        }
        return NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0,
                                windowNumber: window.windowNumber, context: nil, characters: chars,
                                charactersIgnoringModifiers: ignoring, isARepeat: false, keyCode: keyCode)!
    }

    func type(_ keys: String) {
        for token in Self.tokenize(keys) {
            tv.keyDown(with: event(token))
            // Let the run loop turn over, so the undo manager closes its per-event group.
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.0005))
        }
    }
}

/// Expected state, recorded from real Vim by Tests/vim/gen_ground_truth.py.
struct VimExpectation {
    let text: String
    let line: Int
    let col: Int
    let register: String?
    let registerLinewise: Bool
}

class VimTestCase: XCTestCase {
    /// Every failing case is also appended here, one line each, for quick triage.
    static let failureLog: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().appendingPathComponent("../../build/vimtest/vim-failures.txt").standardized

    /// Runs `keys` against `text` with the caret at (line, col) and compares with Vim.
    func check(_ name: String, text: String, line: Int, col: Int, keys: String, expect e: VimExpectation,
               file: StaticString = #filePath, fileLine: UInt = #line) {
        MainActor.assumeIsolated {
            let h = VimHarness(text: text)
            h.place(line: line, col: col)
            h.type(keys)
            var diffs: [String] = []
            if h.text != e.text { diffs.append("text \(h.text.debugDescription) want \(e.text.debugDescription)") }
            let c = h.cursor
            if (c.line, c.col) != (e.line, e.col) { diffs.append("cursor \(c.line):\(c.col) want \(e.line):\(e.col)") }
            if h.mode != .normal { diffs.append("mode \(h.mode.label) want NORMAL") }
            if let cl = h.tv.vim.commandLine { diffs.append("command line \(cl.debugDescription) still open") }
            if h.tv.selectedRange().length != 0 { diffs.append("selection length \(h.tv.selectedRange().length) want 0") }
            if let reg = e.register {
                let got = h.tv.vim.register
                if got.text != reg || (!reg.isEmpty && got.linewise != e.registerLinewise) {
                    diffs.append("register \(got.text.debugDescription)\(got.linewise ? "(V)" : "") want \(reg.debugDescription)\(e.registerLinewise ? "(V)" : "")")
                }
            }
            guard !diffs.isEmpty else { return }
            let msg = "[\(name)] at \(line):\(col) keys \(keys.debugDescription) — " + diffs.joined(separator: "; ")
            XCTFail(msg, file: file, line: fileLine)
            Self.log(msg + " — buffer \(text.debugDescription)")
        }
    }

    static func log(_ line: String) {
        let data = Data((line + "\n").utf8)
        if let h = try? FileHandle(forWritingTo: failureLog) {
            h.seekToEndOfFile(); h.write(data); try? h.close()
        } else {
            try? data.write(to: failureLog)
        }
    }
}
