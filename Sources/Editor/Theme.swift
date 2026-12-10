import AppKit

/// The colours of the source editor. Each theme in `ThemeLibrary` has one.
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
    /// CRT-style glow around text (retro themes).
    var glow: NSColor? = nil
    /// Faint horizontal scanlines over the editor (retro themes).
    var scanlines: Bool = false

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

    // MARK: Retro themes

    /// Warm, soft retro (Gruvbox-style): cream text on soft charcoal, muted earthy accents.
    static let retro = EditorTheme(
        background: hex(0x32302F), text: hex(0xEBDBB2), currentLine: hex(0x3C3836), selection: hex(0x504945),
        cursor: hex(0xEBDBB2), gutterText: hex(0x7C6F64), gutterCurrentText: hex(0xD5C4A1),
        comment: hex(0x928374), docComment: hex(0xA89984), string: hex(0xB8BB26), character: hex(0xB8BB26),
        number: hex(0xD3869B), keyword: hex(0xFB4934), preprocessor: hex(0xFE8019), url: hex(0x83A598),
        attribute: hex(0x8EC07C), typeDeclaration: hex(0xFABD2F), otherDeclaration: hex(0x83A598),
        projectType: hex(0xFABD2F), projectFunction: hex(0x8EC07C), otherType: hex(0xFABD2F),
        otherFunction: hex(0x83A598), otherConstant: hex(0xD3869B),
        debugLine: hex(0x3E4A2E), breakpoint: hex(0x458588), breakpointInactive: hex(0x458588, 0.4),
        errorLine: hex(0xFB4934, 0.14), warningLine: hex(0xFABD2F, 0.10), invisibles: hex(0x504945))

    /// Green P1-phosphor CRT terminal.
    static let phosphor = EditorTheme(
        background: hex(0x050B06), text: hex(0x39FF6A), currentLine: hex(0x0C1F10), selection: hex(0x1D5A2A),
        cursor: hex(0x7CFF9E), gutterText: hex(0x1F7A38), gutterCurrentText: hex(0x7CFF9E),
        comment: hex(0x1E8A40), docComment: hex(0x1E8A40), string: hex(0xB6FF8C), character: hex(0xB6FF8C),
        number: hex(0xD8FF9C), keyword: hex(0x9CFFB8), preprocessor: hex(0x4FD98A), url: hex(0x7CFFC8),
        attribute: hex(0x4FD98A), typeDeclaration: hex(0xA8FFCF), otherDeclaration: hex(0x5CFF8C),
        projectType: hex(0xA8FFCF), projectFunction: hex(0x6CFFA0), otherType: hex(0x8CFFC0),
        otherFunction: hex(0x5CEF8C), otherConstant: hex(0xC8FFAA),
        debugLine: hex(0x1A4A22), breakpoint: hex(0x2FBF5A), breakpointInactive: hex(0x2FBF5A, 0.35),
        errorLine: hex(0xFF3B30, 0.16), warningLine: hex(0xFFD60A, 0.10), invisibles: hex(0x14401E),
        glow: hex(0x39FF6A, 0.55), scanlines: true)

    /// Amber P3 monochrome monitor.
    static let amber = EditorTheme(
        background: hex(0x0D0802), text: hex(0xFFB000), currentLine: hex(0x22160A), selection: hex(0x5C3D0A),
        cursor: hex(0xFFD27A), gutterText: hex(0x8A5C00), gutterCurrentText: hex(0xFFD27A),
        comment: hex(0x9C6A10), docComment: hex(0x9C6A10), string: hex(0xFFD98A), character: hex(0xFFD98A),
        number: hex(0xFFE7AE), keyword: hex(0xFFC95C), preprocessor: hex(0xFF9420), url: hex(0xFFD27A),
        attribute: hex(0xFF9420), typeDeclaration: hex(0xFFDC8C), otherDeclaration: hex(0xFFBE3C),
        projectType: hex(0xFFDC8C), projectFunction: hex(0xFFC24A), otherType: hex(0xFFD07A),
        otherFunction: hex(0xFFBA30), otherConstant: hex(0xFFE7AE),
        debugLine: hex(0x3A2A08), breakpoint: hex(0xD98A00), breakpointInactive: hex(0xD98A00, 0.35),
        errorLine: hex(0xFF3B30, 0.18), warningLine: hex(0xFFD60A, 0.10), invisibles: hex(0x3A2806),
        glow: hex(0xFFB000, 0.5), scanlines: true)

    /// Borland Turbo C on DOS: the 16-colour CGA palette.
    static let turbo = EditorTheme(
        background: hex(0x0000AA), text: hex(0xFFFF55), currentLine: hex(0x0000C8), selection: hex(0x00AAAA),
        cursor: hex(0xFFFFFF), gutterText: hex(0x5555FF), gutterCurrentText: hex(0xFFFFFF),
        comment: hex(0xAAAAAA), docComment: hex(0xAAAAAA), string: hex(0x55FFFF), character: hex(0x55FFFF),
        number: hex(0x55FFFF), keyword: hex(0xFFFFFF), preprocessor: hex(0x55FF55), url: hex(0x55FFFF),
        attribute: hex(0x55FF55), typeDeclaration: hex(0xFFFFFF), otherDeclaration: hex(0xFFFF55),
        projectType: hex(0xFFFFFF), projectFunction: hex(0xFFFF55), otherType: hex(0xFFFFFF),
        otherFunction: hex(0xFFFF55), otherConstant: hex(0xFF55FF),
        debugLine: hex(0x00AA00), breakpoint: hex(0xAA0000), breakpointInactive: hex(0xAA0000, 0.4),
        errorLine: hex(0xAA0000, 0.5), warningLine: hex(0xAA5500, 0.5), invisibles: hex(0x5555FF))

    // MARK: Modern themes

    /// Deep navy with soft pastel syntax, easy on the eyes at night.
    static let midnight = EditorTheme(
        background: hex(0x161B26), text: hex(0xD6DEEB), currentLine: hex(0x1D2433), selection: hex(0x2E3A52),
        cursor: hex(0x82AAFF), gutterText: hex(0x4B5670), gutterCurrentText: hex(0xC5CEE0),
        comment: hex(0x637394), docComment: hex(0x7085A8), string: hex(0xC3E88D), character: hex(0xF7C77E),
        number: hex(0xF78C6C), keyword: hex(0xC792EA), preprocessor: hex(0xFFCB6B), url: hex(0x82AAFF),
        attribute: hex(0xFFCB6B), typeDeclaration: hex(0xFFCB6B), otherDeclaration: hex(0x82AAFF),
        projectType: hex(0xFFCB6B), projectFunction: hex(0x82AAFF), otherType: hex(0xF4D58D),
        otherFunction: hex(0x89DDFF), otherConstant: hex(0xF78C6C),
        debugLine: hex(0x24412F), breakpoint: hex(0x5A8DEE), breakpointInactive: hex(0x5A8DEE, 0.35),
        errorLine: hex(0xFF5370, 0.14), warningLine: hex(0xFFCB6B, 0.10), invisibles: hex(0x2E3850))

    /// Warm paper and ink: a light theme with muted, printed-looking colours.
    static let paper = EditorTheme(
        background: hex(0xF7F3EA), text: hex(0x2B2A27), currentLine: hex(0xEFE9DC), selection: hex(0xD9E4F0),
        cursor: hex(0x2B2A27), gutterText: hex(0xB2AA9A), gutterCurrentText: hex(0x4A463F),
        comment: hex(0x948B7A), docComment: hex(0x8A8170), string: hex(0x3F7A3A), character: hex(0x9A5B12),
        number: hex(0x9A5B12), keyword: hex(0xA0336B), preprocessor: hex(0x8A4B1D), url: hex(0x2F5F9E),
        attribute: hex(0x7A5A12), typeDeclaration: hex(0x23638A), otherDeclaration: hex(0x2F5F9E),
        projectType: hex(0x1F6A6A), projectFunction: hex(0x2F6F5C), otherType: hex(0x5A3D99),
        otherFunction: hex(0x6B4AA6), otherConstant: hex(0x6B4AA6),
        debugLine: hex(0xDCEFD6), breakpoint: hex(0x3478F6), breakpointInactive: hex(0x3478F6, 0.35),
        errorLine: hex(0xD9332B, 0.10), warningLine: hex(0xE0A800, 0.14), invisibles: hex(0xD8D0C0))

    /// Classic 1-bit Macintosh: black ink on white, structure shown with weight and grey instead of colour.
    static let classicMac = EditorTheme(
        background: hex(0xFFFFFF), text: hex(0x000000), currentLine: hex(0xF0F0F0), selection: hex(0x000000, 0.18),
        cursor: hex(0x000000), gutterText: hex(0x9A9A9A), gutterCurrentText: hex(0x000000),
        comment: hex(0x808080), docComment: hex(0x808080), string: hex(0x404040), character: hex(0x404040),
        number: hex(0x000000), keyword: hex(0x000000), preprocessor: hex(0x555555), url: hex(0x000000),
        attribute: hex(0x555555), typeDeclaration: hex(0x000000), otherDeclaration: hex(0x000000),
        projectType: hex(0x000000), projectFunction: hex(0x000000), otherType: hex(0x000000),
        otherFunction: hex(0x000000), otherConstant: hex(0x000000),
        debugLine: hex(0x000000, 0.10), breakpoint: hex(0x000000), breakpointInactive: hex(0x000000, 0.3),
        errorLine: hex(0x000000, 0.08), warningLine: hex(0x000000, 0.05), invisibles: hex(0xC8C8C8))

    // MARK: Choosing

    static var preference: String { UserDefaults.standard.string(forKey: "editorTheme") ?? ThemeLibrary.defaultID }

    static func current(for appearance: NSAppearance?) -> EditorTheme {
        ThemeLibrary.resolved(ThemeLibrary.current, appearance: appearance).editor
    }

    static var fontSize: CGFloat {
        let v = UserDefaults.standard.double(forKey: "editorFontSize")
        return v > 0 ? v : 13
    }

    static var font: NSFont { ThemeLibrary.current.font.font(size: fontSize, bold: false) }
    static var boldFont: NSFont { ThemeLibrary.current.font.font(size: fontSize, bold: true) }
}
