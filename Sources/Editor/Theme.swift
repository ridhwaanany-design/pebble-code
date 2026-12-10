import AppKit

/// Xcode's "Default (Dark)" and "Default (Light)" source editor themes.
struct EditorTheme {
    var background: NSColor
    var text: NSColor
    var currentLine: NSColor
    var selection: NSColor
    var cursor: NSColor
    var gutterText: NSColor
    var gutterCurrentText: NSColor
    var comment: NSColor
    var docComment: NSColor
    var string: NSColor
    var character: NSColor
    var number: NSColor
    var keyword: NSColor
    var preprocessor: NSColor
    var url: NSColor
    var attribute: NSColor
    var typeDeclaration: NSColor
    var otherDeclaration: NSColor
    var projectType: NSColor
    var projectFunction: NSColor
    var otherType: NSColor
    var otherFunction: NSColor
    var otherConstant: NSColor
    var debugLine: NSColor
    var breakpoint: NSColor
    var breakpointInactive: NSColor
    var errorLine: NSColor
    var warningLine: NSColor
    var invisibles: NSColor

    static func hex(_ v: UInt32, _ a: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((v >> 16) & 0xff) / 255, green: CGFloat((v >> 8) & 0xff) / 255,
                blue: CGFloat(v & 0xff) / 255, alpha: a)
    }

    static let dark = EditorTheme(
        background: hex(0x292A30), text: hex(0xDFDFE0), currentLine: hex(0x2F3239), selection: hex(0x646F83),
        cursor: hex(0xFFFFFF), gutterText: hex(0x747478), gutterCurrentText: hex(0xDFDFE0),
        comment: hex(0x7F8C98), docComment: hex(0x7F8C98), string: hex(0xFF8170), character: hex(0xD9C97C),
        number: hex(0xD9C97C), keyword: hex(0xFF7AB2), preprocessor: hex(0xFFA14F), url: hex(0x6699FF),
        attribute: hex(0xCC9768), typeDeclaration: hex(0x6BDFFF), otherDeclaration: hex(0x4EB0CC),
        projectType: hex(0xACF2E4), projectFunction: hex(0x78C2B3), otherType: hex(0xDABAFF),
        otherFunction: hex(0xB281EB), otherConstant: hex(0xB281EB),
        debugLine: hex(0x3E5C3C, 0.75), breakpoint: hex(0x3478F6), breakpointInactive: hex(0x3478F6, 0.35),
        errorLine: hex(0xFF453A, 0.14), warningLine: hex(0xFFD60A, 0.10), invisibles: hex(0x53606E))

    static let light = EditorTheme(
        background: hex(0xFFFFFF), text: hex(0x000000, 0.85), currentLine: hex(0xE8F2FF), selection: hex(0xA4CDFF),
        cursor: hex(0x000000), gutterText: hex(0xA6A6A6), gutterCurrentText: hex(0x000000, 0.85),
        comment: hex(0x5D6C79), docComment: hex(0x5D6C79), string: hex(0xC41A16), character: hex(0x1C00CF),
        number: hex(0x1C00CF), keyword: hex(0x9B2393), preprocessor: hex(0x643820), url: hex(0x0E0EFF),
        attribute: hex(0x815F03), typeDeclaration: hex(0x0B4F79), otherDeclaration: hex(0x0F68A0),
        projectType: hex(0x1C464A), projectFunction: hex(0x326D74), otherType: hex(0x3900A0),
        otherFunction: hex(0x6C36A9), otherConstant: hex(0x6C36A9),
        debugLine: hex(0xD6F5D6), breakpoint: hex(0x3478F6), breakpointInactive: hex(0x3478F6, 0.35),
        errorLine: hex(0xFF3B30, 0.10), warningLine: hex(0xFFCC00, 0.14), invisibles: hex(0xC0C0C0))

    static func current(for appearance: NSAppearance?) -> EditorTheme {
        let pref = UserDefaults.standard.string(forKey: "editorTheme") ?? "system"
        if pref == "dark" { return .dark }
        if pref == "light" { return .light }
        let isDark = (appearance ?? NSApp.effectiveAppearance).bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark ? .dark : .light
    }

    static var fontSize: CGFloat {
        let v = UserDefaults.standard.double(forKey: "editorFontSize")
        return v > 0 ? v : 13
    }

    static var font: NSFont { NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular) }
    static var boldFont: NSFont { NSFont.monospacedSystemFont(ofSize: fontSize, weight: .semibold) }
}
