import AppKit
import SwiftUI

/// Every theme the IDE offers, in one place. A theme is the editor's colours plus everything around
/// them: the window's colours (or the native macOS look), the code font and the CRT effects.
/// Adding a theme means adding one entry to `all`; the Settings gallery and the Theme menu list it.
struct IDETheme: Identifiable {
    enum Family: String, CaseIterable {
        case xcode = "Xcode"
        case modern = "Modern"
        case vintage = "Retro & Vintage"
    }

    enum Font {
        case system      // SF Mono, like Xcode
        case monaco      // the classic Mac monospace font
        case terminal    // VT323, a DEC VT320 terminal font (bundled, SIL OFL)

        func font(size: CGFloat, bold: Bool) -> NSFont {
            switch self {
            case .system:
                return NSFont.monospacedSystemFont(ofSize: size, weight: bold ? .semibold : .regular)
            case .monaco:
                guard let f = NSFont(name: "Monaco", size: size) else { return Font.system.font(size: size, bold: bold) }
                return bold ? NSFontManager.shared.convert(f, toHaveTrait: .boldFontMask) : f
            case .terminal:
                // VT323 is drawn small for its point size, so it's scaled up to match the chosen size.
                return NSFont(name: "VT323", size: (size * 1.42).rounded()) ?? Font.system.font(size: size, bold: bold)
            }
        }
    }

    let id: String
    let name: String
    let blurb: String
    let family: Family
    let editor: EditorTheme
    /// Colours for the window, sidebar and panels. nil keeps the native macOS look (the Xcode themes).
    let palette: IDEPalette?
    var font: Font = .system
    var isDark: Bool = true
    /// "Match System": resolved to Xcode Dark or Light from the appearance.
    var followsSystem: Bool = false
}

enum ThemeLibrary {
    static let defaultID = "system"

    private static func c(_ v: UInt32) -> Color { Color(nsColor: EditorTheme.hex(v)) }
    private static func palette(window: UInt32, panel: UInt32, card: UInt32, separator: UInt32,
                                text: UInt32, accent: UInt32, dark: Bool = true) -> IDEPalette {
        IDEPalette(window: c(window), sidebar: c(window), panel: c(panel), surface: c(panel), card: c(card),
                   separator: c(separator), text: c(text), accent: c(accent),
                   nsWindow: EditorTheme.hex(window), isDark: dark)
    }

    static let all: [IDETheme] = [
        // Xcode
        IDETheme(id: "system", name: "Xcode", blurb: "Default (Dark) or (Light), following macOS",
                 family: .xcode, editor: .dark, palette: nil, followsSystem: true),
        IDETheme(id: "dark", name: "Xcode Dark", blurb: "Xcode's Default (Dark)",
                 family: .xcode, editor: .dark, palette: nil),
        IDETheme(id: "light", name: "Xcode Light", blurb: "Xcode's Default (Light)",
                 family: .xcode, editor: .light, palette: nil, isDark: false),

        // Modern
        IDETheme(id: "midnight", name: "Midnight", blurb: "Deep navy with soft pastels",
                 family: .modern, editor: .midnight,
                 palette: palette(window: 0x10141D, panel: 0x131824, card: 0x1D2433, separator: 0x262F42,
                                  text: 0xD6DEEB, accent: 0x82AAFF)),
        IDETheme(id: "paper", name: "Paper", blurb: "Warm paper and ink, for daylight",
                 family: .modern, editor: .paper,
                 palette: palette(window: 0xEEE8DB, panel: 0xF2EDE2, card: 0xFBF8F1, separator: 0xD9D1C0,
                                  text: 0x2B2A27, accent: 0xA0336B, dark: false),
                 isDark: false),

        // Retro & vintage
        IDETheme(id: "retro", name: "Retro", blurb: "Warm and soft, earthy colours, Monaco",
                 family: .vintage, editor: .retro,
                 palette: palette(window: 0x282828, panel: 0x2C2A29, card: 0x3C3836, separator: 0x504945,
                                  text: 0xEBDBB2, accent: 0xD65D0E),
                 font: .monaco),
        IDETheme(id: "phosphor", name: "Phosphor", blurb: "Green CRT terminal with glow and scanlines",
                 family: .vintage, editor: .phosphor,
                 palette: palette(window: 0x030703, panel: 0x061008, card: 0x0C1F10, separator: 0x14401E,
                                  text: 0x39FF6A, accent: 0x2FBF5A),
                 font: .terminal),
        IDETheme(id: "amber", name: "Amber", blurb: "Monochrome amber monitor",
                 family: .vintage, editor: .amber,
                 palette: palette(window: 0x080501, panel: 0x120B03, card: 0x22160A, separator: 0x3A2806,
                                  text: 0xFFB000, accent: 0xD98A00),
                 font: .terminal),
        IDETheme(id: "turbo", name: "Turbo", blurb: "Blue DOS IDE, 16 CGA colours",
                 family: .vintage, editor: .turbo,
                 palette: palette(window: 0x00007A, panel: 0x000090, card: 0x0000C0, separator: 0x5555FF,
                                  text: 0xFFFFFF, accent: 0x00AAAA),
                 font: .terminal),
        IDETheme(id: "classic", name: "Classic Mac", blurb: "1‑bit black and white, Monaco",
                 family: .vintage, editor: .classicMac,
                 palette: palette(window: 0xFFFFFF, panel: 0xFFFFFF, card: 0xF4F4F4, separator: 0x000000,
                                  text: 0x000000, accent: 0x000000, dark: false),
                 font: .monaco, isDark: false),
    ]

    private static let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })

    static func theme(_ id: String) -> IDETheme { byID[id] ?? byID[defaultID]! }
    static var current: IDETheme { theme(EditorTheme.preference) }

    /// "Match System" becomes Xcode Dark or Xcode Light for the given appearance.
    static func resolved(_ t: IDETheme, appearance: NSAppearance?) -> IDETheme {
        guard t.followsSystem else { return t }
        let isDark = (appearance ?? NSApp.effectiveAppearance).bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return theme(isDark ? "dark" : "light")
    }

    static func select(_ id: String) { UserDefaults.standard.set(id, forKey: "editorTheme") }
}
