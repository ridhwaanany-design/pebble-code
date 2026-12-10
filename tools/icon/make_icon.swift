// Pebble Code app icon generator.
// Renders a macOS 26 "Liquid Glass"-style icon procedurally with CoreGraphics + CoreImage,
// then writes every macOS AppIcon size plus a 1024 master.
//
// Usage:  swift make_icon.swift [outputRepoRoot] [--palette A|B|C] [--preview]
//   palettes: D = shipped (space-gray glass, raised glass glyph, no glow); C = previous (glowing cyan glyph); A = ocean/teal; B = graphite + bright cyan screen.
//   --preview writes preview_<palette>_*.png here only, without touching the repo.
//   default repo root: /Users/ridhwaaany/coding/PebbleCode

import Foundation
import CoreGraphics
import CoreImage
import ImageIO
import UniformTypeIdentifiers

let S: CGFloat = 1024
let cs = CGColorSpace(name: CGColorSpace.displayP3)!
let ciContext = CIContext(options: [.workingColorSpace: cs, .outputColorSpace: cs])

// MARK: - Helpers

func rgba(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    let r = CGFloat((hex >> 16) & 0xff) / 255
    let g = CGFloat((hex >> 8) & 0xff) / 255
    let b = CGFloat(hex & 0xff) / 255
    return CGColor(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, components: [r, g, b, a])!
}
func white(_ a: CGFloat) -> CGColor { CGColor(gray: 1, alpha: a) }
func black(_ a: CGFloat) -> CGColor { CGColor(gray: 0, alpha: a) }

func newContext(_ w: Int = Int(S), _ h: Int = Int(S)) -> CGContext {
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    // Work in a top-left origin coordinate system.
    ctx.translateBy(x: 0, y: CGFloat(h))
    ctx.scaleBy(x: 1, y: -1)
    ctx.setShouldAntialias(true)
    ctx.setAllowsAntialiasing(true)
    ctx.interpolationQuality = .high
    return ctx
}

func layer(_ draw: (CGContext) -> Void) -> CGImage {
    let ctx = newContext()
    draw(ctx)
    return ctx.makeImage()!
}

func blur(_ img: CGImage, _ radius: CGFloat) -> CGImage {
    let ci = CIImage(cgImage: img).clampedToExtent()
    let out = ci.applyingGaussianBlur(sigma: Double(radius)).cropped(to: CGRect(x: 0, y: 0, width: img.width, height: img.height))
    return ciContext.createCGImage(out, from: out.extent, format: .RGBA8, colorSpace: cs)!
}

/// Blur that does not clamp to edges (so transparent surroundings fade out, for shadows/glows).
func softBlur(_ img: CGImage, _ radius: CGFloat) -> CGImage {
    let ci = CIImage(cgImage: img)
    let out = ci.applyingGaussianBlur(sigma: Double(radius)).cropped(to: CGRect(x: 0, y: 0, width: img.width, height: img.height))
    return ciContext.createCGImage(out, from: CGRect(x: 0, y: 0, width: img.width, height: img.height), format: .RGBA8, colorSpace: cs)!
}

/// Draw a full-canvas image into a top-left-origin context.
func put(_ ctx: CGContext, _ img: CGImage, alpha: CGFloat = 1, blend: CGBlendMode = .normal) {
    ctx.saveGState()
    ctx.setAlpha(alpha)
    ctx.setBlendMode(blend)
    // undo the flip for image drawing
    ctx.translateBy(x: 0, y: S)
    ctx.scaleBy(x: 1, y: -1)
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: S, height: S))
    ctx.restoreGState()
}

func linear(_ ctx: CGContext, _ stops: [(CGFloat, CGColor)], from: CGPoint, to: CGPoint) {
    let g = CGGradient(colorsSpace: cs, colors: stops.map { $0.1 } as CFArray, locations: stops.map { $0.0 })!
    ctx.drawLinearGradient(g, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}
func radial(_ ctx: CGContext, _ stops: [(CGFloat, CGColor)], center: CGPoint, radius: CGFloat) {
    let g = CGGradient(colorsSpace: cs, colors: stops.map { $0.1 } as CFArray, locations: stops.map { $0.0 })!
    ctx.drawRadialGradient(g, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [.drawsAfterEndLocation])
}

/// Continuous-curvature rounded rect (Apple "continuous" corner style).
/// Each corner uses the well-known 3-cubic approximation of Apple's squircle corner,
/// whose curvature ramps up gradually from the straight edge (extent = 1.52866 x radius).
func squircle(_ r: CGRect, radius: CGFloat) -> CGPath {
    let rad = min(radius, min(r.width, r.height) / 2 / 1.52866483)
    // Corner profile in local coordinates (a, b) = (distance from corner along the incoming
    // edge, distance along the outgoing edge), traversed from the incoming edge to the outgoing one.
    let segs: [((CGFloat, CGFloat), (CGFloat, CGFloat), (CGFloat, CGFloat))] = [
        ((1.08849323, 0.00000000), (0.86840689, 0.00000000), (0.63149399, 0.07491100)),
        ((0.37282392, 0.16905899), (0.16906013, 0.37282401), (0.07491100, 0.63149399)),
        ((0.00000000, 0.86840701), (0.00000000, 1.08849299), (0.00000000, 1.52866483)),
    ]
    let p = CGMutablePath()
    // corners in clockwise order (top-left origin, y down): TR, BR, BL, TL
    // map(a, b): a measured back along the incoming edge, b along the outgoing edge.
    let corners: [(CGPoint, CGVector, CGVector)] = [
        (CGPoint(x: r.maxX, y: r.minY), CGVector(dx: -1, dy: 0), CGVector(dx: 0, dy: 1)),
        (CGPoint(x: r.maxX, y: r.maxY), CGVector(dx: 0, dy: -1), CGVector(dx: -1, dy: 0)),
        (CGPoint(x: r.minX, y: r.maxY), CGVector(dx: 1, dy: 0), CGVector(dx: 0, dy: -1)),
        (CGPoint(x: r.minX, y: r.minY), CGVector(dx: 0, dy: 1), CGVector(dx: 1, dy: 0)),
    ]
    func pt(_ c: (CGPoint, CGVector, CGVector), _ a: CGFloat, _ b: CGFloat) -> CGPoint {
        CGPoint(x: c.0.x + c.1.dx * a * rad + c.2.dx * b * rad,
                y: c.0.y + c.1.dy * a * rad + c.2.dy * b * rad)
    }
    for (i, c) in corners.enumerated() {
        let start = pt(c, 1.52866483, 0)
        if i == 0 { p.move(to: start) } else { p.addLine(to: start) }
        for s in segs {
            p.addCurve(to: pt(c, s.2.0, s.2.1), control1: pt(c, s.0.0, s.0.1), control2: pt(c, s.1.0, s.1.1))
        }
    }
    p.closeSubpath()
    return p
}

func roundRect(_ r: CGRect, _ radius: CGFloat) -> CGPath {
    squircle(r, radius: radius)
}

// MARK: - Palettes

struct Palette {
    var bg: [UInt32]            // tile gradient top, mid, bottom
    var bloomA: (UInt32, CGFloat)   // top-left light
    var bloomB: (UInt32, CGFloat)   // bottom-right light
    var strap: [UInt32]         // strap smoked-glass stops (left edge, highlight, mid, right edge)
    var shadow: UInt32          // tint of shadows cast inside the tile
    var bodyTint: UInt32        // frost tint on the watch glass
    var bodyFrost: [CGFloat]    // frost opacity top, middle, bottom
    var button: [UInt32]
    var screen: [UInt32]        // screen gradient top-left, mid, bottom-right
    var screenHot: UInt32       // hot spot on the screen
    var screenLight: UInt32     // glow the screen casts on tile + glass
    var screenShade: UInt32     // recess shadow + glyph shadow
    var glyph: UInt32 = 0xFFFFFF
    var glyphGlow: CGFloat = 0  // >0: the glyph emits a soft glow of its own colour
    var castLight: CGFloat = 1  // how much the screen lights up the slab and bezel (0 = none)
    var glyph3D: Bool = false   // raised glass glyph with its own shadow, instead of a flat stroke
    var glyphBottom: UInt32 = 0xFFFFFF
}

let palettes: [String: Palette] = [
    // A: deep ocean blue -> teal tile, aqua -> mint screen
    "A": Palette(bg: [0x2A7BE6, 0x0F4C9E, 0x053049],
                 bloomA: (0x6CC8FF, 0.45), bloomB: (0x14D1B8, 0.38),
                 strap: [0x021228, 0x0B3F86, 0x062A5A, 0x010C1E],
                 shadow: 0x011026, bodyTint: 0xE9F8FF, bodyFrost: [0.40, 0.22, 0.14],
                 button: [0xF0FAFF, 0xA9D8F5, 0x6FB2DE],
                 screen: [0x2FD3F5, 0x14D6BE, 0x55E890], screenHot: 0xC8FFF6,
                 screenLight: 0x2CE0D0, screenShade: 0x00424F),
    // B: dark space-gray -> near-black tile, graphite glass watch, bright icy cyan screen
    "B": Palette(bg: [0x4A4F57, 0x25282D, 0x0B0C0E],
                 bloomA: (0xC4CCD6, 0.20), bloomB: (0x5FD8F0, 0.07),
                 strap: [0x020203, 0x2A2D33, 0x141619, 0x010101],
                 shadow: 0x000000, bodyTint: 0xC9D2DC, bodyFrost: [0.26, 0.13, 0.08],
                 button: [0xE6EBF0, 0x9AA3AD, 0x5E6670],
                 screen: [0x8CE6F8, 0x3FCFE4, 0x3AD6BE], screenHot: 0xE6FCFF,
                 screenLight: 0x3CCFE6, screenShade: 0x003844),
    // C (default, shipped): space-gray -> near-black tile, graphite glass watch,
    // dark always-on display with an icy-cyan glowing glyph as the single accent
    "C": Palette(bg: [0x4A4F57, 0x25282D, 0x0B0C0E],
                 bloomA: (0xC4CCD6, 0.20), bloomB: (0x5FD8F0, 0.06),
                 strap: [0x020203, 0x2A2D33, 0x141619, 0x010101],
                 shadow: 0x000000, bodyTint: 0xC9D2DC, bodyFrost: [0.26, 0.13, 0.08],
                 button: [0xE6EBF0, 0x9AA3AD, 0x5E6670],
                 screen: [0x1C2C36, 0x0D161C, 0x070B0E], screenHot: 0x5FD8F0,
                 screenLight: 0x2DB9D8, screenShade: 0x000000,
                 glyph: 0x9BEFFF, glyphGlow: 1),
    // D (shipped): same space-gray glass, no glow. The screen is a deep ink-blue display and
    // the `</>` is a raised frosted-glass shape with a soft shadow, like macOS 26 system icons.
    "D": Palette(bg: [0x5A5F68, 0x2B2E34, 0x121316],
                 bloomA: (0xD6DCE4, 0.22), bloomB: (0x8FA4BC, 0.06),
                 strap: [0x020203, 0x2E3238, 0x15171A, 0x010101],
                 shadow: 0x000000, bodyTint: 0xD3DAE2, bodyFrost: [0.30, 0.15, 0.09],
                 button: [0xEEF2F6, 0xA3ACB6, 0x636B75],
                 screen: [0x2C4A66, 0x162838, 0x0B141D], screenHot: 0xA9C8E6,
                 screenLight: 0x5F7F9E, screenShade: 0x000000,
                 glyph: 0xFFFFFF, glyphGlow: 0, castLight: 0, glyph3D: true, glyphBottom: 0xB9D4EC),
]

let argv = CommandLine.arguments
let paletteName: String = {
    if let i = argv.firstIndex(of: "--palette"), i + 1 < argv.count { return argv[i + 1] }
    return "D"
}()
let P = palettes[paletteName]!

// MARK: - Geometry (Apple macOS icon grid: 824pt artwork centred on a 1024 canvas)

let iconRect = CGRect(x: 100, y: 100, width: 824, height: 824)
let iconPath = squircle(iconRect, radius: 185)

let cx: CGFloat = 512
let bodyW: CGFloat = 476, bodyH: CGFloat = 548
let bodyRect = CGRect(x: cx - bodyW / 2, y: 512 - bodyH / 2 + 6, width: bodyW, height: bodyH)
let bodyPath = roundRect(bodyRect, 96)

let screenInset: CGFloat = 56
let screenRect = CGRect(x: bodyRect.minX + screenInset, y: bodyRect.minY + screenInset - 4,
                        width: bodyW - screenInset * 2, height: bodyH - screenInset * 2 + 8)
let screenPath = roundRect(screenRect, 46)

let strapW: CGFloat = 316
let strapTop = CGRect(x: cx - strapW / 2, y: 40, width: strapW, height: bodyRect.minY - 40 + 80)
let strapBot = CGRect(x: cx - strapW / 2, y: bodyRect.maxY - 80, width: strapW, height: 1024 - bodyRect.maxY + 40)

// Pebble-style side buttons: one on the left, three on the right.
let btnW: CGFloat = 26
let leftButtons = [CGRect(x: bodyRect.minX - btnW + 8, y: bodyRect.midY - 50, width: btnW, height: 100)]
let rightButtons = [-1, 0, 1].map { i -> CGRect in
    CGRect(x: bodyRect.maxX - 8, y: bodyRect.midY - 40 + CGFloat(i) * 118 - 0, width: btnW, height: 80)
}

// MARK: - Layers

// 1. Background glass slab.
let background = layer { ctx in
    ctx.addPath(iconPath); ctx.clip()
    linear(ctx, [(0, rgba(P.bg[0])), (0.45, rgba(P.bg[1])), (1, rgba(P.bg[2]))],
           from: CGPoint(x: 512, y: 100), to: CGPoint(x: 512, y: 924))
    // Soft violet bloom from top-left and cyan from bottom-right for depth.
    ctx.setBlendMode(.screen)
    radial(ctx, [(0, rgba(P.bloomA.0, P.bloomA.1)), (1, rgba(P.bloomA.0, 0))], center: CGPoint(x: 260, y: 220), radius: 520)
    radial(ctx, [(0, rgba(P.bloomB.0, P.bloomB.1)), (1, rgba(P.bloomB.0, 0))], center: CGPoint(x: 880, y: 920), radius: 420)
    ctx.setBlendMode(.normal)
}

// Glow cast by the bright screen onto the slab.
let screenGlow = softBlur(layer { ctx in
    ctx.addPath(roundRect(screenRect.insetBy(dx: -10, dy: -10), 70))
    ctx.setFillColor(rgba(P.screenLight, 0.9)); ctx.fillPath()
}, 70)

// Straps: darker smoked glass, fading toward the slab edge.
func strapLayer(_ r: CGRect, fadeUp: Bool) -> CGImage {
    layer { ctx in
        ctx.addPath(iconPath); ctx.clip()
        let path = roundRect(r, 70)
        ctx.saveGState()
        ctx.addPath(path); ctx.clip()
        // smoked glass with cylindrical shading across the strap's width
        linear(ctx, [(0, rgba(P.strap[0], 0.62)), (0.22, rgba(P.strap[1], 0.40)), (0.55, rgba(P.strap[2], 0.42)), (1, rgba(P.strap[3], 0.66))],
               from: CGPoint(x: r.minX, y: r.midY), to: CGPoint(x: r.maxX, y: r.midY))
        linear(ctx, [(0, white(0)), (0.12, white(0.0)), (0.24, white(0.16)), (0.38, white(0.0)), (1, white(0))],
               from: CGPoint(x: r.minX, y: r.midY), to: CGPoint(x: r.maxX, y: r.midY))
        ctx.restoreGState()
        // crisp glass edges, brighter on the lit (left) side
        ctx.saveGState()
        ctx.addPath(path); ctx.clip()
        ctx.addPath(path); ctx.setLineWidth(6)
        ctx.replacePathWithStrokedPath(); ctx.clip()
        linear(ctx, [(0, white(0.42)), (1, white(0.14))],
               from: CGPoint(x: r.minX, y: r.midY), to: CGPoint(x: r.maxX, y: r.midY))
        ctx.restoreGState()
    }
}

// Mask that fades straps out toward the slab edge.
func fadeMask(_ img: CGImage) -> CGImage {
    let m = layer { ctx in
        linear(ctx, [(0, white(0)), (0.13, white(1)), (0.87, white(1)), (1, white(0))],
               from: CGPoint(x: 0, y: 100), to: CGPoint(x: 0, y: 924))
    }
    return layer { ctx in
        put(ctx, img)
        put(ctx, m, blend: .destinationIn)
    }
}

let straps = fadeMask(layer { ctx in
    put(ctx, strapLayer(strapTop, fadeUp: true))
    put(ctx, strapLayer(strapBot, fadeUp: false))
})

// Watch shadow.
let watchShadow = softBlur(layer { ctx in
    ctx.translateBy(x: 0, y: 26)
    ctx.addPath(bodyPath); ctx.setFillColor(rgba(P.shadow, 0.75)); ctx.fillPath()
}, 34)

// Tight contact shadow right under the watch, so it reads as raised off the slab.
let watchContact = softBlur(layer { ctx in
    ctx.translateBy(x: 0, y: 10)
    ctx.addPath(bodyPath); ctx.setFillColor(black(0.45)); ctx.fillPath()
}, 9)

// Frosted body: blurred background + glow, tinted white.
let behindBody = layer { ctx in
    put(ctx, background)
    put(ctx, straps)
    put(ctx, screenGlow, alpha: 0.6 * P.castLight, blend: .screen)
}
let frosted = blur(behindBody, 28)

let body = layer { ctx in
    ctx.saveGState()
    ctx.addPath(bodyPath); ctx.clip()
    put(ctx, frosted)
    // milky glass tint, stronger at the top
    linear(ctx, [(0, rgba(P.bodyTint, P.bodyFrost[0])), (0.5, rgba(P.bodyTint, P.bodyFrost[1])), (1, rgba(P.bodyTint, P.bodyFrost[2]))],
           from: CGPoint(x: 0, y: bodyRect.minY), to: CGPoint(x: 0, y: bodyRect.maxY))
    // diagonal specular wash
    linear(ctx, [(0, white(0.30)), (0.35, white(0.0)), (1, white(0))],
           from: CGPoint(x: bodyRect.minX, y: bodyRect.minY), to: CGPoint(x: bodyRect.maxX, y: bodyRect.maxY))
    ctx.restoreGState()
}

// Edge lighting for a glass shape: bright top-left rim, faint bottom-right rim, inner refraction band.
func rimLight(_ path: CGPath, _ r: CGRect, width: CGFloat, top: CGFloat, bottom: CGFloat) -> CGImage {
    let strokeMask = layer { ctx in
        ctx.addPath(path); ctx.clip()
        ctx.addPath(path); ctx.setLineWidth(width * 2); ctx.setStrokeColor(white(1)); ctx.strokePath()
    }
    let grad = layer { ctx in
        linear(ctx, [(0, white(top)), (0.45, white(top * 0.25)), (0.6, white(bottom * 0.4)), (1, white(bottom))],
               from: CGPoint(x: r.minX + r.width * 0.15, y: r.minY), to: CGPoint(x: r.maxX - r.width * 0.15, y: r.maxY))
    }
    return layer { ctx in
        put(ctx, grad)
        put(ctx, strokeMask, blend: .destinationIn)
    }
}

let bodyRim = rimLight(bodyPath, bodyRect, width: 5, top: 0.95, bottom: 0.45)

// Crisp specular glints where the light catches the glass corners.
func glint(_ path: CGPath, width: CGFloat, at c: CGPoint, radius: CGFloat, alpha: CGFloat) -> CGImage {
    layer { ctx in
        ctx.addPath(path); ctx.clip()
        ctx.addPath(path); ctx.setLineWidth(width * 2)
        ctx.replacePathWithStrokedPath(); ctx.clip()
        radial(ctx, [(0, white(alpha)), (0.5, white(alpha * 0.5)), (1, white(0))], center: c, radius: radius)
    }
}
let bodyGlint = layer { ctx in
    put(ctx, glint(bodyPath, width: 7, at: CGPoint(x: bodyRect.minX + 40, y: bodyRect.minY + 40), radius: 260, alpha: 1))
    put(ctx, glint(bodyPath, width: 5, at: CGPoint(x: bodyRect.maxX - 30, y: bodyRect.maxY - 30), radius: 170, alpha: 0.6))
}
// Darker lower bevel to give the bezel thickness.
let bodyBevelShade = layer { ctx in
    ctx.addPath(bodyPath); ctx.clip()
    let sh = softBlur(layer { c in
        let outer = CGMutablePath()
        outer.addRect(CGRect(x: 0, y: 0, width: S, height: S))
        outer.addPath(bodyPath)
        var t = CGAffineTransform(translationX: 0, y: -16)
        c.addPath(outer.copy(using: &t)!); c.setFillColor(rgba(P.shadow, 0.35)); c.fillPath(using: .evenOdd)
    }, 14)
    put(ctx, sh)
}
let bodyInnerGlow = layer { ctx in
    ctx.addPath(bodyPath); ctx.clip()
    put(ctx, softBlur(rimLight(bodyPath, bodyRect, width: 18, top: 0.55, bottom: 0.25), 10))
}

let bezelWarmth = layer { ctx in
    ctx.addPath(bodyPath); ctx.clip()
    put(ctx, softBlur(layer { c in
        c.addPath(screenPath); c.setLineWidth(22); c.setStrokeColor(rgba(P.screenLight, 0.9)); c.strokePath()
    }, 16))
}

// Buttons.
let buttons = layer { ctx in
    for b in leftButtons + rightButtons {
        let p = roundRect(b, b.width / 2)
        ctx.saveGState()
        ctx.addPath(p); ctx.clip()
        linear(ctx, [(0, rgba(P.button[0], 0.85)), (0.5, rgba(P.button[1], 0.65)), (1, rgba(P.button[2], 0.55))],
               from: CGPoint(x: b.minX, y: 0), to: CGPoint(x: b.maxX, y: 0))
        ctx.restoreGState()
        ctx.addPath(p); ctx.setLineWidth(2); ctx.setStrokeColor(white(0.6)); ctx.strokePath()
    }
}
let buttonShadow = softBlur(layer { ctx in
    ctx.translateBy(x: 0, y: 8)
    for b in leftButtons + rightButtons { ctx.addPath(roundRect(b, b.width / 2)) }
    ctx.setFillColor(black(0.45)); ctx.fillPath()
}, 8)

// Screen.
let screen = layer { ctx in
    ctx.saveGState()
    ctx.addPath(screenPath); ctx.clip()
    linear(ctx, [(0, rgba(P.screen[0])), (0.5, rgba(P.screen[1])), (1, rgba(P.screen[2]))],
           from: CGPoint(x: screenRect.minX + 60, y: screenRect.minY), to: CGPoint(x: screenRect.maxX - 60, y: screenRect.maxY))
    // hot spot
    ctx.setBlendMode(.screen)
    radial(ctx, [(0, rgba(P.screenHot, 0.16)), (1, rgba(P.screenHot, 0))],
           center: CGPoint(x: screenRect.minX + 90, y: screenRect.minY + 70), radius: 260)
    ctx.restoreGState()
}

// Inner shadow at the top of the screen (recessed under the bezel glass).
let screenInnerShadow = layer { ctx in
    let sh = softBlur(layer { c in
        let outer = CGMutablePath()
        outer.addRect(CGRect(x: 0, y: 0, width: S, height: S))
        outer.addPath(screenPath.copy(using: nil)!)
        var t = CGAffineTransform(translationX: 0, y: 10)
        let shifted = outer.copy(using: &t)!
        c.addPath(shifted); c.setFillColor(rgba(P.screenShade, 0.55)); c.fillPath(using: .evenOdd)
    }, 12)
    ctx.addPath(screenPath); ctx.clip()
    put(ctx, sh)
}

// `</>` glyph drawn as strokes (no font).
func codeGlyph(_ ctx: CGContext, color: CGColor, lineWidth: CGFloat, offset: CGPoint = .zero) {
    let c = CGPoint(x: screenRect.midX + offset.x, y: screenRect.midY + offset.y)
    let h: CGFloat = 124          // chevron height
    let w: CGFloat = 62           // chevron depth
    let gap: CGFloat = 128        // centre to chevron tip
    let p = CGMutablePath()
    // <
    p.move(to: CGPoint(x: c.x - gap + w, y: c.y - h / 2))
    p.addLine(to: CGPoint(x: c.x - gap, y: c.y))
    p.addLine(to: CGPoint(x: c.x - gap + w, y: c.y + h / 2))
    // >
    p.move(to: CGPoint(x: c.x + gap - w, y: c.y - h / 2))
    p.addLine(to: CGPoint(x: c.x + gap, y: c.y))
    p.addLine(to: CGPoint(x: c.x + gap - w, y: c.y + h / 2))
    // /
    p.move(to: CGPoint(x: c.x + 22, y: c.y - h / 2 - 6))
    p.addLine(to: CGPoint(x: c.x - 22, y: c.y + h / 2 + 6))
    ctx.addPath(p)
    ctx.setLineWidth(lineWidth)
    ctx.setLineCap(.round); ctx.setLineJoin(.round)
    ctx.setStrokeColor(color)
    ctx.strokePath()
}

func glyphShadow(_ lw: CGFloat) -> CGImage {
    softBlur(layer { ctx in
        codeGlyph(ctx, color: rgba(P.screenShade, 0.55), lineWidth: lw, offset: CGPoint(x: 0, y: 8))
    }, 9)
}
/// Raised glass glyph: gradient-filled stroke outline, bright top edge, darker bottom edge,
/// a tight contact shadow and a softer one further down.
func glyph3D(_ lw: CGFloat) -> CGImage {
    func shape(_ c: CGContext, dy: CGFloat = 0) {
        codeGlyph(c, color: white(1), lineWidth: lw, offset: CGPoint(x: 0, y: dy))
    }
    let mask = layer { c in shape(c) }
    let fill = layer { c in
        linear(c, [(0, rgba(P.glyph)), (1, rgba(P.glyphBottom))],
               from: CGPoint(x: 0, y: screenRect.midY - 80), to: CGPoint(x: 0, y: screenRect.midY + 80))
    }
    let body = layer { c in put(c, fill); put(c, mask, blend: .destinationIn) }
    // bottom edge: the shape minus itself shifted up, darkened
    let lower = layer { c in
        put(c, layer { d in shape(d) })
        put(c, layer { d in shape(d, dy: -5) }, blend: .destinationOut)
    }
    let upper = layer { c in
        put(c, layer { d in shape(d) })
        put(c, layer { d in shape(d, dy: 4) }, blend: .destinationOut)
    }
    let contact = softBlur(layer { c in
        codeGlyph(c, color: black(0.55), lineWidth: lw, offset: CGPoint(x: 0, y: 6))
    }, 4)
    let drop = softBlur(layer { c in
        codeGlyph(c, color: black(0.5), lineWidth: lw * 1.1, offset: CGPoint(x: 0, y: 20))
    }, 14)
    return layer { ctx in
        ctx.addPath(screenPath); ctx.clip()
        put(ctx, drop)
        put(ctx, contact)
        put(ctx, body)
        put(ctx, lower, alpha: 0.28, blend: .multiply)
        put(ctx, upper, alpha: 0.9)
    }
}

func glyph(_ lw: CGFloat) -> CGImage {
    if P.glyph3D { return glyph3D(lw) }
    let core = layer { ctx in codeGlyph(ctx, color: rgba(P.glyph), lineWidth: lw) }
    guard P.glyphGlow > 0 else { return core }
    let halo = softBlur(layer { ctx in codeGlyph(ctx, color: rgba(P.glyph, 0.9), lineWidth: lw * 1.6) }, 18)
    return layer { ctx in
        ctx.addPath(screenPath); ctx.clip()
        put(ctx, halo, alpha: P.glyphGlow, blend: .screen)
        put(ctx, core)
    }
}

// Glass cover over the screen: top gloss + rim.
let screenGloss = layer { ctx in
    ctx.addPath(screenPath); ctx.clip()
    let gloss = CGMutablePath()
    gloss.move(to: CGPoint(x: screenRect.minX - 20, y: screenRect.minY - 20))
    gloss.addLine(to: CGPoint(x: screenRect.maxX + 20, y: screenRect.minY - 20))
    gloss.addLine(to: CGPoint(x: screenRect.maxX + 20, y: screenRect.minY + 70))
    gloss.addQuadCurve(to: CGPoint(x: screenRect.minX - 20, y: screenRect.minY + 210),
                       control: CGPoint(x: screenRect.midX, y: screenRect.minY + 110))
    gloss.closeSubpath()
    ctx.addPath(gloss); ctx.clip()
    linear(ctx, [(0, white(0.17)), (1, white(0.02))],
           from: CGPoint(x: 0, y: screenRect.minY), to: CGPoint(x: 0, y: screenRect.minY + 200))
}
let screenRim = rimLight(screenPath, screenRect, width: 3, top: 0.55, bottom: 0.30)

// Slab edge lighting (Liquid Glass bevel).
let slabRim = rimLight(iconPath, iconRect, width: 5, top: 0.85, bottom: 0.35)
let slabInner = layer { ctx in
    ctx.addPath(iconPath); ctx.clip()
    put(ctx, softBlur(rimLight(iconPath, iconRect, width: 26, top: 0.35, bottom: 0.18), 14))
}
let slabTopSheen = layer { ctx in
    ctx.addPath(iconPath); ctx.clip()
    radial(ctx, [(0, white(0.22)), (1, white(0))], center: CGPoint(x: 512, y: 60), radius: 520)
}

// Icon drop shadow (Big Sur+ template: soft, slightly offset down).
let iconShadow = layer { ctx in
    put(ctx, softBlur(layer { c in
        c.translateBy(x: 0, y: 4); c.addPath(iconPath); c.setFillColor(black(0.22)); c.fillPath()
    }, 4))
    put(ctx, softBlur(layer { c in
        c.translateBy(x: 0, y: 14); c.addPath(iconPath); c.setFillColor(black(0.30)); c.fillPath()
    }, 16))
}

// MARK: - Composite

/// glyphWidth: stroke of the `</>` glyph. Small sizes use a heavier stroke so it survives downscaling.
func composite(glyphWidth: CGFloat) -> CGImage { layer { ctx in
    put(ctx, iconShadow)
    put(ctx, background)
    put(ctx, slabTopSheen)
    put(ctx, straps)
    put(ctx, screenGlow, alpha: 0.45 * P.castLight, blend: .screen)
    ctx.saveGState(); ctx.addPath(iconPath); ctx.clip()
    put(ctx, watchShadow)
    if P.glyph3D { put(ctx, watchContact) }
    put(ctx, buttonShadow)
    ctx.restoreGState()
    put(ctx, buttons)
    put(ctx, body)
    put(ctx, bodyBevelShade)
    put(ctx, bezelWarmth, alpha: 0.45 * P.castLight, blend: .screen)
    put(ctx, bodyInnerGlow, alpha: 0.8)
    put(ctx, bodyRim)
    put(ctx, bodyGlint)
    put(ctx, screen)
    put(ctx, screenInnerShadow)
    if !P.glyph3D { put(ctx, glyphShadow(glyphWidth)) }
    put(ctx, glyph(glyphWidth))
    put(ctx, screenGloss)
    put(ctx, screenRim)
    put(ctx, slabInner)
    put(ctx, slabRim)
} }

let master = composite(glyphWidth: 30)
let masterSmall = composite(glyphWidth: 46)   // used for 16/32/64 px renditions

// MARK: - Output

func writePNG(_ img: CGImage, _ url: URL) {
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, img, nil)
    precondition(CGImageDestinationFinalize(dest), "failed to write \(url.path)")
}

func rendition(_ px: Int) -> CGImage { resized(px <= 64 ? masterSmall : master, px) }

func resized(_ img: CGImage, _ px: Int) -> CGImage {
    if px == img.width { return img }
    // Progressive halving with high-quality interpolation, then Lanczos to the exact size.
    var cur = CIImage(cgImage: img)
    var w = CGFloat(img.width)
    while w / 2 >= CGFloat(px) * 2 {
        cur = cur.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: 0.5, kCIInputAspectRatioKey: 1.0])
        w /= 2
    }
    let scale = CGFloat(px) / w
    cur = cur.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1.0])
    if px <= 64 {
        cur = cur.applyingFilter("CISharpenLuminance", parameters: [kCIInputSharpnessKey: 0.12])
    }
    let rect = CGRect(x: 0, y: 0, width: px, height: px)
    return ciContext.createCGImage(cur.cropped(to: rect), from: rect, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)!
}

let args = argv
let positional = args.dropFirst().filter { !$0.hasPrefix("--") && $0 != paletteName }
let repo = URL(fileURLWithPath: positional.first ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path)
let xcassets = repo.appendingPathComponent("Resources/Assets.xcassets")
let appicon = xcassets.appendingPathComponent("AppIcon.appiconset")
let scratch = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)

// Master in sRGB for broad compatibility.
let masterSRGB = resized(master, 1024)
writePNG(masterSRGB, scratch.appendingPathComponent("preview_\(paletteName)_1024.png"))
for px in [16, 32, 64, 128] {
    writePNG(rendition(px), scratch.appendingPathComponent("preview_\(paletteName)_\(px).png"))
}

if !args.contains("--preview") {
    var images: [[String: String]] = []
    for base in [16, 32, 128, 256, 512] {
        for scale in [1, 2] {
            let px = base * scale
            let name = "icon_\(base)x\(base)\(scale == 2 ? "@2x" : "").png"
            writePNG(rendition(px), appicon.appendingPathComponent(name))
            images.append(["filename": name, "idiom": "mac", "scale": "\(scale)x", "size": "\(base)x\(base)"])
        }
    }
    let contents: [String: Any] = ["images": images, "info": ["author": "xcode", "version": 1]]
    let data = try! JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
    try! data.write(to: appicon.appendingPathComponent("Contents.json"))
    let root = try! JSONSerialization.data(withJSONObject: ["info": ["author": "xcode", "version": 1]], options: [.prettyPrinted, .sortedKeys])
    try! root.write(to: xcassets.appendingPathComponent("Contents.json"))
    writePNG(masterSRGB, repo.appendingPathComponent("docs/icon.png"))
    print("wrote AppIcon set + docs/icon.png")
}
print("previews in \(scratch.path)")
