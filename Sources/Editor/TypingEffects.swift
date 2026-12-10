import AppKit
import QuartzCore

/// Playful editing effects, drawn in a layer above the text:
///   • typed characters drop into place
///   • deleted characters burst into fragments and sparks
/// Everything is short (≤ 0.3 s), capped in size, and off when "Reduce motion" is on.
@MainActor
final class TypingEffects {
    private weak var textView: NSTextView?
    private let overlay = CALayer()
    private var pendingBurst: [(rect: NSRect, glyph: NSAttributedString, color: NSColor)] = []
    private var pendingInsert: (location: Int, length: Int)?
    private var inFlight = 0
    /// Characters hidden while their animated copy is in flight, kept in step with later edits.
    private var hidden: [Int: NSRange] = [:]
    private var nextToken = 0

    static var enabled: Bool {
        (UserDefaults.standard.object(forKey: "typingEffects") as? Bool ?? true)
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// PEBBLECODE_EFFECTS_SLOW=n stretches every animation n× (for screenshot tests).
    private static let slow: Double = Double(ProcessInfo.processInfo.environment["PEBBLECODE_EFFECTS_SLOW"] ?? "") ?? 1

    private static let maxBurstGlyphs = 60
    private static let maxAnimatedInsert = 3

    init(textView: NSTextView) {
        self.textView = textView
        textView.wantsLayer = true
        overlay.zPosition = 100
        overlay.masksToBounds = false
        // No extra flip: AppKit already flips the backing layer of a flipped view (NSTextView),
        // so sublayers use the same top-left coordinates as the text.
        textView.layer?.addSublayer(overlay)
    }

    /// Call from `shouldChangeText(in:replacementString:)`, before the text changes.
    func willChange(range: NSRange, replacement: String?) {
        let replacementLength = (replacement as NSString?)?.length ?? 0
        shiftHidden(for: range, replacementLength: replacementLength)
        guard Self.enabled, let tv = textView, tv.window != nil else { pendingBurst = []; pendingInsert = nil; return }
        pendingBurst = range.length > 0 ? capture(range) : []
        // Only animate short insertions (typing), not pastes, completions or whole-file loads.
        pendingInsert = replacementLength > 0 && replacementLength <= Self.maxAnimatedInsert
            ? (range.location, replacementLength) : nil
    }

    /// Call from `didChangeText()`, after the change.
    func didChange() {
        guard Self.enabled, let tv = textView, tv.window != nil else { pendingBurst = []; pendingInsert = nil; return }
        overlay.frame = tv.bounds
        if !pendingBurst.isEmpty { burst(pendingBurst) }
        if let ins = pendingInsert { dropIn(NSRange(location: ins.location, length: ins.length)) }
        pendingBurst = []
        pendingInsert = nil
    }

    // MARK: - Capture

    private func capture(_ range: NSRange) -> [(rect: NSRect, glyph: NSAttributedString, color: NSColor)] {
        guard let tv = textView, let lm = tv.layoutManager, let tc = tv.textContainer, let storage = tv.textStorage else { return [] }
        let visible = tv.visibleRect.insetBy(dx: -20, dy: -20)
        var out: [(NSRect, NSAttributedString, NSColor)] = []
        let ns = storage.string as NSString
        var i = range.location
        while i < NSMaxRange(range), i < ns.length, out.count < Self.maxBurstGlyphs {
            let ch = ns.character(at: i)
            if ch != 10, ch != 32, ch != 9 {
                let glyphs = lm.glyphRange(forCharacterRange: NSRange(location: i, length: 1), actualCharacterRange: nil)
                let r = lm.boundingRect(forGlyphRange: glyphs, in: tc)
                    .offsetBy(dx: tv.textContainerOrigin.x, dy: tv.textContainerOrigin.y)
                if visible.intersects(r) {
                    let attrs = storage.attributes(at: i, effectiveRange: nil)
                    let color = (attrs[.foregroundColor] as? NSColor) ?? .textColor
                    out.append((r, NSAttributedString(string: ns.substring(with: NSRange(location: i, length: 1)), attributes: attrs), color))
                }
            }
            i += 1
        }
        return out
    }

    // MARK: - Typing: slam into place

    private func dropIn(_ range: NSRange) {
        guard let tv = textView, let lm = tv.layoutManager, let tc = tv.textContainer, let storage = tv.textStorage,
              NSMaxRange(range) <= storage.length else { return }
        let ns = storage.string as NSString
        let scale = tv.window?.backingScaleFactor ?? 2
        for i in range.location..<NSMaxRange(range) {
            let ch = ns.character(at: i)
            guard ch != 10, ch != 32, ch != 9 else { continue }
            let glyphs = lm.glyphRange(forCharacterRange: NSRange(location: i, length: 1), actualCharacterRange: nil)
            let rect = lm.boundingRect(forGlyphRange: glyphs, in: tc)
                .offsetBy(dx: tv.textContainerOrigin.x, dy: tv.textContainerOrigin.y)
            let attrs = storage.attributes(at: i, effectiveRange: nil)
            let color = (attrs[.foregroundColor] as? NSColor) ?? .textColor
            let layer = glyphLayer(NSAttributedString(string: ns.substring(with: NSRange(location: i, length: 1)), attributes: attrs),
                                   rect: rect, scale: scale)
            layer.shadowColor = color.cgColor
            layer.shadowRadius = 6
            layer.shadowOpacity = 0.9
            layer.shadowOffset = .zero
            // Hide the real glyph until its copy lands, then reveal exactly that glyph.
            lm.addTemporaryAttribute(.foregroundColor, value: NSColor.clear, forCharacterRange: NSRange(location: i, length: 1))
            let token = nextToken
            nextToken += 1
            hidden[token] = NSRange(location: i, length: 1)
            overlay.addSublayer(layer)
            inFlight += 1

            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self, weak layer] in
                layer?.removeFromSuperlayer()
                self?.reveal(token)
                self?.finishedOne()
            }
            let slam = CASpringAnimation(keyPath: "transform")
            slam.fromValue = CATransform3DConcat(CATransform3DMakeScale(2.6, 2.6, 1), CATransform3DMakeTranslation(0, -18, 0))
            slam.toValue = CATransform3DIdentity
            slam.mass = 0.55; slam.stiffness = 320; slam.damping = 12
            slam.duration = 0.28 * Self.slow
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0; fade.toValue = 1; fade.duration = 0.05 * Self.slow
            let glowOff = CABasicAnimation(keyPath: "shadowOpacity")
            glowOff.fromValue = 0.9; glowOff.toValue = 0; glowOff.duration = 0.28 * Self.slow
            layer.shadowOpacity = 0
            layer.add(slam, forKey: "slam")
            layer.add(fade, forKey: "fade")
            layer.add(glowOff, forKey: "glow")
            CATransaction.commit()

            // landing: a colour shockwave and a few sparks, timed to the impact
            let center = CGPoint(x: rect.midX, y: rect.midY)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.07 * Self.slow) { [weak self] in
                guard let self else { return }
                self.shockwave(at: center, color: color, maxRadius: 14, width: 2, duration: 0.28)
                for _ in 0..<4 { self.spark(from: center, color: color, distance: 8...18, size: 1.5...2.5, gravity: 4, duration: 0.18...0.3) }
            }
        }
    }

    /// Keep hidden ranges pointing at the same characters as text is inserted or deleted before them.
    private func shiftHidden(for edit: NSRange, replacementLength: Int) {
        guard !hidden.isEmpty else { return }
        let delta = replacementLength - edit.length
        for (token, r) in hidden {
            if NSMaxRange(edit) <= r.location {
                hidden[token] = NSRange(location: r.location + delta, length: r.length)
            } else if edit.location < NSMaxRange(r) {
                // The hidden character itself is being edited: show it now.
                reveal(token)
            }
        }
    }

    private func reveal(_ token: Int) {
        guard let r = hidden.removeValue(forKey: token), let tv = textView, let lm = tv.layoutManager,
              let storage = tv.textStorage, NSMaxRange(r) <= storage.length else { return }
        lm.removeTemporaryAttribute(.foregroundColor, forCharacterRange: r)
    }

    private func finishedOne() {
        inFlight -= 1
        guard inFlight <= 0, let tv = textView, let lm = tv.layoutManager, let storage = tv.textStorage else { return }
        inFlight = 0
        hidden.removeAll()
        // Safety net: nothing is animating, so nothing should stay hidden.
        lm.removeTemporaryAttribute(.foregroundColor, forCharacterRange: NSRange(location: 0, length: storage.length))
    }

    // MARK: - Deleting: explode

    private static let fire: [NSColor] = [EditorTheme.hex(0xFE8019), EditorTheme.hex(0xFABD2F), EditorTheme.hex(0xFB4934), .white]

    private func burst(_ glyphs: [(rect: NSRect, glyph: NSAttributedString, color: NSColor)]) {
        guard let tv = textView else { return }
        let scale = tv.window?.backingScaleFactor ?? 2
        let many = glyphs.count > 10
        var budget = 260   // total sparks for this burst
        CATransaction.begin()
        for (n, g) in glyphs.enumerated() {
            // the character itself: launched up, spun hard, falls away
            let shard = glyphLayer(g.glyph, rect: g.rect, scale: scale)
            shard.shadowColor = g.color.cgColor; shard.shadowRadius = 5; shard.shadowOpacity = 0.8; shard.shadowOffset = .zero
            overlay.addSublayer(shard)
            let start = shard.position
            let dx = CGFloat.random(in: -55...55)
            let peak = CGFloat.random(in: -60 ... -25)
            let end = CGPoint(x: start.x + dx, y: start.y + CGFloat.random(in: 40...100))
            arc(shard, from: start, apexOffset: CGPoint(x: dx * 0.5, y: peak), to: end,
                spin: CGFloat.random(in: -7...7), scale: (1.5, 0.15), duration: 0.5 + Double(n % 6) * 0.015)
            // glowing sparks in the glyph's colour mixed with fire
            let count = many ? 2 : 7
            for k in 0..<count where budget > 0 {
                budget -= 1
                let color = k % 2 == 0 ? g.color : Self.fire.randomElement()!
                spark(from: CGPoint(x: g.rect.midX, y: g.rect.midY), color: color, distance: 25...75,
                      size: 2...5, gravity: 45, duration: 0.35...0.6)
            }
        }
        CATransaction.commit()

        // shockwave from the blast centre, scaled to the size of the deletion
        let xs = glyphs.map(\.rect.midX), ys = glyphs.map(\.rect.midY)
        let center = CGPoint(x: (xs.min()! + xs.max()!) / 2, y: (ys.min()! + ys.max()!) / 2)
        shockwave(at: center, color: Self.fire[0], maxRadius: min(110, 26 + CGFloat(glyphs.count) * 4), width: 3, duration: 0.38)
        if glyphs.count >= 3 { shake(intensity: min(6, 2 + CGFloat(glyphs.count) / 6)) }
    }

    /// Parabolic flight: up to an apex, then down with gravity, spinning and shrinking, fading at the end.
    private func arc(_ layer: CALayer, from start: CGPoint, apexOffset: CGPoint, to end: CGPoint,
                     spin: CGFloat, scale: (CGFloat, CGFloat), duration: Double) {
        let path = CGMutablePath()
        path.move(to: start)
        path.addQuadCurve(to: end, control: CGPoint(x: start.x + apexOffset.x, y: start.y + apexOffset.y * 2))
        let move = CAKeyframeAnimation(keyPath: "position")
        move.path = path
        move.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.6, 0.6, 1)
        let rotate = CABasicAnimation(keyPath: "transform.rotation.z")
        rotate.fromValue = 0; rotate.toValue = spin
        let size = CAKeyframeAnimation(keyPath: "transform.scale")
        size.values = [1, scale.0, scale.1]; size.keyTimes = [0, 0.15, 1]
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [1, 1, 0]; fade.keyTimes = [0, 0.55, 1]
        let group = CAAnimationGroup()
        group.animations = [move, rotate, size, fade]
        group.duration = duration * Self.slow
        group.isRemovedOnCompletion = false
        group.fillMode = .forwards
        layer.opacity = 0
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak layer] in layer?.removeFromSuperlayer() }
        layer.add(group, forKey: "arc")
        CATransaction.commit()
    }

    private func spark(from center: CGPoint, color: NSColor, distance: ClosedRange<CGFloat>, size: ClosedRange<CGFloat>,
                       gravity: CGFloat, duration: ClosedRange<Double>) {
        let dot = CALayer()
        let d = CGFloat.random(in: size)
        dot.bounds = CGRect(x: 0, y: 0, width: d, height: d)
        dot.cornerRadius = d / 2
        dot.backgroundColor = color.cgColor
        dot.shadowColor = color.cgColor; dot.shadowRadius = 3; dot.shadowOpacity = 1; dot.shadowOffset = .zero
        dot.position = center
        overlay.addSublayer(dot)
        let angle = CGFloat.random(in: 0...(2 * .pi)), dist = CGFloat.random(in: distance)
        let end = CGPoint(x: center.x + cos(angle) * dist, y: center.y + sin(angle) * dist + gravity)
        let apex = CGPoint(x: cos(angle) * dist * 0.5, y: sin(angle) * dist * 0.5 - gravity * 0.4)
        arc(dot, from: center, apexOffset: apex, to: end, spin: 0, scale: (1.2, 0.2), duration: Double.random(in: duration))
    }

    private func shockwave(at center: CGPoint, color: NSColor, maxRadius: CGFloat, width: CGFloat, duration: Double) {
        let ring = CAShapeLayer()
        ring.path = CGPath(ellipseIn: CGRect(x: -maxRadius, y: -maxRadius, width: maxRadius * 2, height: maxRadius * 2), transform: nil)
        ring.position = center
        ring.fillColor = nil
        ring.strokeColor = color.cgColor
        ring.lineWidth = width
        ring.shadowColor = color.cgColor; ring.shadowRadius = 4; ring.shadowOpacity = 0.9; ring.shadowOffset = .zero
        ring.opacity = 0
        overlay.addSublayer(ring)
        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = 0.1; grow.toValue = 1
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.9; fade.toValue = 0
        let thin = CABasicAnimation(keyPath: "lineWidth")
        thin.fromValue = width; thin.toValue = 0.3
        let group = CAAnimationGroup()
        group.animations = [grow, fade, thin]
        group.duration = duration * Self.slow
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak ring] in ring?.removeFromSuperlayer() }
        ring.add(group, forKey: "wave")
        CATransaction.commit()
    }

    /// A quick horizontal shake of the editor for bigger deletions.
    private func shake(intensity: CGFloat) {
        guard let layer = textView?.layer else { return }
        let shake = CAKeyframeAnimation(keyPath: "transform.translation.x")
        shake.values = [0, -intensity, intensity * 0.8, -intensity * 0.5, intensity * 0.3, 0]
        shake.duration = 0.2 * Self.slow
        layer.add(shake, forKey: "shake")
    }

    private func glyphLayer(_ glyph: NSAttributedString, rect: NSRect, scale: CGFloat) -> CATextLayer {
        let layer = CATextLayer()
        let clean = NSMutableAttributedString(attributedString: glyph)
        clean.removeAttribute(.backgroundColor, range: NSRange(location: 0, length: clean.length))
        layer.string = clean
        layer.contentsScale = scale
        layer.frame = rect.insetBy(dx: -1, dy: 0)
        layer.alignmentMode = .center
        layer.isWrapped = false
        layer.actions = ["position": NSNull(), "bounds": NSNull(), "contents": NSNull()]
        return layer
    }
}
