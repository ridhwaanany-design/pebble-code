import SwiftUI
import AppKit

/// Colours for the whole IDE (window, sidebar, panels, cards, text), matched to the editor theme.
/// The Xcode themes have none and keep the native system look.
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

    var isDark: Bool = true

    /// The window colours of a theme, or nil for the native look. Themes live in `ThemeLibrary`.
    static func current(theme: String) -> IDEPalette? { ThemeLibrary.theme(theme).palette }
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

/// A one-pixel line in the theme's separator colour that runs into the safe area, so it meets the
/// window edge and the lines of the panes next to it instead of stopping short.
struct PaneLine: View {
    enum Axis { case horizontal, vertical }
    var axis: Axis = .horizontal
    @Environment(\.idePalette) private var palette

    var body: some View {
        Rectangle()
            .fill(palette?.separator ?? Color(nsColor: .separatorColor))
            .frame(width: axis == .vertical ? 1 : nil, height: axis == .horizontal ? 1 : nil)
            .ignoresSafeArea()
    }
}

extension View {
    /// Draws the pane's edge on one side, full height, so the horizontal lines of the panes beside it
    /// end at a line rather than in empty space.
    func paneEdge(_ edge: HorizontalEdge) -> some View {
        overlay(alignment: edge == .leading ? .leading : .trailing) {
            PaneLine(axis: .vertical).allowsHitTesting(false)
        }
    }

    func chrome<S: ShapeStyle>(_ role: ChromeRole, fallback: S, cornerRadius: CGFloat = 0) -> some View {
        modifier(ChromeBackground(role: role, fallback: fallback, cornerRadius: cornerRadius))
    }

    /// Applies the IDE palette at the root: tint, text colour, dark appearance and the window colour.
    func idePalette(_ palette: IDEPalette?) -> some View {
        self.environment(\.idePalette, palette)
            .tint(palette?.accent)
            .foregroundStyle(palette.map { AnyShapeStyle($0.text) } ?? AnyShapeStyle(.primary))
            .preferredColorScheme(palette.map { $0.isDark ? .dark : .light })
            .background(WindowAccessor { window in
                window.backgroundColor = palette?.nsWindow ?? .windowBackgroundColor
            })
    }
}
