import SwiftUI
import AppKit

/// Colours for the whole IDE (window, sidebar, panels, cards, text), matched to the editor theme.
/// The Xcode themes return nil and keep the native system look.
struct IDEPalette: Equatable {
    var window: Color       // toolbar / window background
    var sidebar: Color      // navigator
    var panel: Color        // bars: tabs, jump bar, debug bar, status bar
    var surface: Color      // debug area, console, inspector
    var card: Color         // stat cards, watch card
    var separator: Color
    var text: Color
    var accent: Color
    var nsWindow: NSColor

    private static func c(_ v: UInt32) -> Color { Color(nsColor: EditorTheme.hex(v)) }

    static func current(theme: String) -> IDEPalette? {
        switch theme {
        case "retro":
            return IDEPalette(window: c(0x282828), sidebar: c(0x282828), panel: c(0x2C2A29), surface: c(0x2C2A29),
                              card: c(0x3C3836), separator: c(0x504945), text: c(0xEBDBB2), accent: c(0xD65D0E),
                              nsWindow: EditorTheme.hex(0x282828))
        case "phosphor":
            return IDEPalette(window: c(0x030703), sidebar: c(0x030703), panel: c(0x061008), surface: c(0x061008),
                              card: c(0x0C1F10), separator: c(0x14401E), text: c(0x39FF6A), accent: c(0x2FBF5A),
                              nsWindow: EditorTheme.hex(0x030703))
        case "amber":
            return IDEPalette(window: c(0x080501), sidebar: c(0x080501), panel: c(0x120B03), surface: c(0x120B03),
                              card: c(0x22160A), separator: c(0x3A2806), text: c(0xFFB000), accent: c(0xD98A00),
                              nsWindow: EditorTheme.hex(0x080501))
        case "turbo":
            return IDEPalette(window: c(0x00007A), sidebar: c(0x00007A), panel: c(0x000090), surface: c(0x000090),
                              card: c(0x0000C0), separator: c(0x5555FF), text: c(0xFFFFFF), accent: c(0x00AAAA),
                              nsWindow: EditorTheme.hex(0x00007A))
        default:
            return nil
        }
    }
}

private struct IDEPaletteKey: EnvironmentKey { static let defaultValue: IDEPalette? = nil }

extension EnvironmentValues {
    var idePalette: IDEPalette? {
        get { self[IDEPaletteKey.self] }
        set { self[IDEPaletteKey.self] = newValue }
    }
}

enum ChromeRole { case panel, surface, card, sidebar }

/// Background for a chrome area: the palette colour when a themed palette is active,
/// otherwise the native material/colour the view used before.
struct ChromeBackground<Fallback: ShapeStyle>: ViewModifier {
    @Environment(\.idePalette) private var palette
    let role: ChromeRole
    let fallback: Fallback
    var cornerRadius: CGFloat = 0

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if let palette {
            let color: Color = switch role {
            case .panel: palette.panel
            case .surface: palette.surface
            case .card: palette.card
            case .sidebar: palette.sidebar
            }
            content.background(shape.fill(color))
        } else {
            content.background(shape.fill(fallback))
        }
    }
}

extension View {
    func chrome<S: ShapeStyle>(_ role: ChromeRole, fallback: S, cornerRadius: CGFloat = 0) -> some View {
        modifier(ChromeBackground(role: role, fallback: fallback, cornerRadius: cornerRadius))
    }

    /// Applies the IDE palette at the root: tint, text colour, dark appearance and the window colour.
    func idePalette(_ palette: IDEPalette?) -> some View {
        self.environment(\.idePalette, palette)
            .tint(palette?.accent)
            .foregroundStyle(palette.map { AnyShapeStyle($0.text) } ?? AnyShapeStyle(.primary))
            .preferredColorScheme(palette == nil ? nil : .dark)
            .background(WindowAccessor { window in
                window.backgroundColor = palette?.nsWindow ?? .windowBackgroundColor
            })
    }
}
