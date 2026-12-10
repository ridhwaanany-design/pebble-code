import AppKit
import XCTest

/// Measures what one keystroke costs in a large file: the edit, re-highlighting and the redraw.
final class TypingPerformanceTests: XCTestCase {
    @MainActor
    func testKeystrokeCostInLargeFile() {
        let (scroll, tv) = CodeTextView.make()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        scroll.frame = window.contentView!.bounds
        window.contentView!.addSubview(scroll)
        var lines: [String] = []
        for i in 0..<3000 {
            lines.append(i % 10 == 0 ? "/* block \(i) */ static int value_\(i) = 0x\(String(i, radix: 16)); // note"
                                     : "  text_layer_set_text(s_layer_\(i), \"hello \(i)\"); if (x > \(i)) { y += \(i); }")
        }
        tv.setText(lines.joined(separator: "\n"))
        let mid = (tv.string as NSString).length / 2
        tv.setSelectedRange(NSRange(location: mid, length: 0))
        tv.scrollRangeToVisible(NSRange(location: mid, length: 0))
        window.displayIfNeeded()

        var times: [Double] = []
        for k in 0..<60 {
            let t0 = CACurrentMediaTime()
            if k % 3 == 2 { tv.deleteBackward(nil) } else { tv.insertText("a", replacementRange: tv.selectedRange()) }
            window.displayIfNeeded()
            times.append((CACurrentMediaTime() - t0) * 1000)
        }
        func time(_ f: () -> Void) -> Double { let t = CACurrentMediaTime(); for _ in 0..<10 { f() }; return (CACurrentMediaTime() - t) * 100 }
        let tok = time { _ = SyntaxHighlighter(language: .c).tokens(in: tv.string) }
        let ls = time { tv.recomputeLineStarts() }
        let edit = time { tv.textStorage!.replaceCharacters(in: NSRange(location: mid, length: 0), with: "b") }
        let disp = time { tv.needsDisplay = true; window.displayIfNeeded() }
        let parts = String(format: "PARTS tokens %.2f, lineStarts %.2f, rawEdit %.2f, redraw %.2f ms", tok, ls, edit, disp)
        times.sort()
        let median = times[times.count / 2], p95 = times[Int(Double(times.count) * 0.95)]
        let line = String(format: "KEYSTROKE 3000 lines: median %.2f ms, p95 %.2f ms\n", median, p95) + parts
        print(line)
        try? line.write(toFile: NSTemporaryDirectory() + "keystroke-perf.txt", atomically: true, encoding: .utf8)
    }
}
