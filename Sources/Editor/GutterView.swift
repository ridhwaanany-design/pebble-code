import AppKit

/// Line numbers, Xcode-style breakpoint tags, the debugger's instruction pointer and issue icons.
final class GutterView: NSRulerView {
    private weak var textView: CodeTextView?
    private var hoverLine: Int?

    init(scrollView: NSScrollView, textView: CodeTextView) {
        self.textView = textView
        super.init(scrollView: scrollView, orientation: .verticalRuler)
        clientView = textView
        ruleThickness = 52
        // Since macOS 14 views don't clip their drawing by default: without this, the number of a
        // line scrolled half out of view is drawn over the jump bar above the editor.
        clipsToBounds = true
        NotificationCenter.default.addObserver(self, selector: #selector(redraw), name: NSView.boundsDidChangeNotification,
                                               object: scrollView.contentView)
        scrollView.contentView.postsBoundsChangedNotifications = true
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
    }

    required init(coder: NSCoder) { fatalError() }

    @objc private func redraw() { needsDisplay = true }

    override var isFlipped: Bool { true }
    override var requiredThickness: CGFloat {
        guard let tv = textView else { return 52 }
        let digits = max(3, String(tv.lineStarts.count).count)
        return CGFloat(digits) * numberFont.pointSize * 0.62 + 34
    }

    private var numberFont: NSFont { NSFont.monospacedDigitSystemFont(ofSize: max(10, EditorTheme.fontSize - 2), weight: .regular) }

    override func draw(_ dirtyRect: NSRect) {
        guard let tv = textView else { return }
        if ruleThickness != requiredThickness {
            ruleThickness = requiredThickness
            // Re-tile, or the text keeps its old position and slides under the wider gutter.
            DispatchQueue.main.async { [weak self] in
                guard let sv = self?.scrollView else { return }
                sv.tile()
                sv.contentView.scroll(to: sv.contentView.bounds.origin)
            }
        }
        tv.theme.background.setFill()
        bounds.fill()

        let visible = tv.visibleRect
        let offset = convert(NSPoint.zero, from: tv).y
        let current = tv.currentLine
        let diagLines = Dictionary(grouping: tv.diagnostics, by: \.line)
        guard let lm = tv.layoutManager, let tc = tv.textContainer else { return }
        let glyphs = lm.glyphRange(forBoundingRect: visible, in: tc)
        let chars = lm.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let firstLine = tv.line(at: chars.location)
        let lastLine = tv.line(at: NSMaxRange(chars))

        for line in firstLine...max(firstLine, min(lastLine + 1, tv.lineStarts.count)) {
            guard var r = tv.rectForLine(line) else { continue }
            r.size.height = tv.firstRowHeight(line)   // markers sit on the first row of a wrapped line
            let y = r.minY + offset
            let rowRect = NSRect(x: 0, y: y, width: bounds.width, height: r.height)
            guard rowRect.intersects(dirtyRect) else { continue }

            // Breakpoint tag
            let hasBP = tv.breakpointLines.contains(line)
            if hasBP || hoverLine == line {
                let tag = NSRect(x: 4, y: y + 1, width: bounds.width - 6, height: r.height - 2)
                let color = hasBP ? (tv.breakpointsActive ? tv.theme.breakpoint : tv.theme.breakpointInactive)
                                  : NSColor.secondaryLabelColor.withAlphaComponent(0.12)
                color.setFill()
                breakpointPath(tag).fill()
            }
            // Instruction pointer (green, like Xcode)
            if tv.debugLine == line {
                let ip = NSRect(x: 2, y: y + 1, width: bounds.width - 2, height: r.height - 2)
                NSColor.systemGreen.withAlphaComponent(0.9).setFill()
                breakpointPath(ip).fill()
            }
            // Issue icon
            if let ds = diagLines[line], !hasBP, tv.debugLine != line {
                let isError = ds.contains { $0.severity == .error }
                let name = isError ? "xmark.octagon.fill" : "exclamationmark.triangle.fill"
                if let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(pointSize: numberFont.pointSize - 1, weight: .semibold))?
                    .tinted(isError ? .systemRed : .systemYellow) {
                    img.draw(in: NSRect(x: 5, y: y + (r.height - img.size.height) / 2, width: img.size.width, height: img.size.height))
                }
            }
            // Number
            let onTag = hasBP || tv.debugLine == line
            let color: NSColor = onTag ? .white : (line == current ? tv.theme.gutterCurrentText : tv.theme.gutterText)
            let attrs: [NSAttributedString.Key: Any] = [.font: numberFont, .foregroundColor: color]
            let s = "\(line)" as NSString
            let size = s.size(withAttributes: attrs)
            s.draw(at: NSPoint(x: bounds.width - size.width - 14, y: y + (r.height - size.height) / 2), withAttributes: attrs)
        }
    }

    /// Rounded rect with an arrow point on the right, like Xcode's breakpoint marker.
    private func breakpointPath(_ r: NSRect) -> NSBezierPath {
        let p = NSBezierPath()
        let tip: CGFloat = min(7, r.height / 2)
        let radius: CGFloat = 3
        p.move(to: NSPoint(x: r.minX + radius, y: r.minY))
        p.line(to: NSPoint(x: r.maxX - tip, y: r.minY))
        p.line(to: NSPoint(x: r.maxX, y: r.midY))
        p.line(to: NSPoint(x: r.maxX - tip, y: r.maxY))
        p.line(to: NSPoint(x: r.minX + radius, y: r.maxY))
        p.appendArc(withCenter: NSPoint(x: r.minX + radius, y: r.maxY - radius), radius: radius, startAngle: 90, endAngle: 180)
        p.line(to: NSPoint(x: r.minX, y: r.minY + radius))
        p.appendArc(withCenter: NSPoint(x: r.minX + radius, y: r.minY + radius), radius: radius, startAngle: 180, endAngle: 270)
        p.close()
        return p
    }

    private func line(at point: NSPoint) -> Int? {
        guard let tv = textView, let lm = tv.layoutManager, let tc = tv.textContainer else { return nil }
        let p = convert(point, to: tv)
        let local = NSPoint(x: 0, y: p.y - tv.textContainerOrigin.y)
        if tv.string.isEmpty { return 1 }
        let glyph = lm.glyphIndex(for: local, in: tc)
        let rect = lm.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        if local.y > rect.maxY { return tv.lineStarts.count }
        return tv.line(at: lm.characterIndexForGlyph(at: glyph))
    }

    override func mouseDown(with event: NSEvent) {
        guard let tv = textView, let l = line(at: convert(event.locationInWindow, from: nil)) else { return }
        tv.host?.textView(tv, toggleBreakpointAt: l)
    }

    override func mouseMoved(with event: NSEvent) {
        let l = line(at: convert(event.locationInWindow, from: nil))
        if l != hoverLine { hoverLine = l; needsDisplay = true }
    }

    override func mouseExited(with event: NSEvent) {
        hoverLine = nil
        needsDisplay = true
    }
}
