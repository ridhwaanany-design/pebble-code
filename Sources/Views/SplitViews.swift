import SwiftUI
import AppKit

/// Editor above, debug area below, with a draggable divider. (VSplitView misreports its
/// ideal width inside NavigationSplitView, which pushed the sidebar and inspector off screen.)
struct VerticalSplit<Top: View, Bottom: View>: View {
    var showBottom: Bool
    @AppStorage("debugAreaHeight") private var bottomHeight: Double = 260
    @ViewBuilder var top: Top
    @ViewBuilder var bottom: Bottom
    @State private var dragStart: Double?

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                top.frame(maxWidth: .infinity, maxHeight: .infinity)
                if showBottom {
                    SplitHandle(axis: .vertical)
                        .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { v in
                                let start = dragStart ?? bottomHeight
                                if dragStart == nil { dragStart = start }
                                bottomHeight = min(max(start - v.translation.height, 120), geo.size.height - 200)
                            }
                            .onEnded { _ in dragStart = nil })
                    bottom
                        .frame(height: min(max(bottomHeight, 120), max(120, geo.size.height - 200)))
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
    }
}

/// A row of panes with draggable dividers; each pane but the last has a stored width.
struct HorizontalPanes: View {
    struct Pane: Identifiable {
        let id: String
        let minWidth: CGFloat
        let view: AnyView
    }
    let panes: [Pane]
    @State private var widths: [String: CGFloat] = [:]
    @State private var dragStart: CGFloat?

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(panes.enumerated()), id: \.element.id) { idx, pane in
                if idx < panes.count - 1 {
                    pane.view
                        .frame(width: widths[pane.id] ?? defaultWidth(pane))
                    SplitHandle(axis: .horizontal)
                        .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { v in
                                let start = dragStart ?? (widths[pane.id] ?? defaultWidth(pane))
                                if dragStart == nil { dragStart = start }
                                widths[pane.id] = min(max(start + v.translation.width, pane.minWidth), 560)
                            }
                            .onEnded { _ in
                                dragStart = nil
                                UserDefaults.standard.set(Double(widths[pane.id] ?? 0), forKey: "pane:\(pane.id)")
                            })
                } else {
                    pane.view.frame(minWidth: pane.minWidth, maxWidth: .infinity)
                }
            }
        }
    }

    private func defaultWidth(_ pane: Pane) -> CGFloat {
        let saved = UserDefaults.standard.double(forKey: "pane:\(pane.id)")
        return saved > 0 ? saved : max(pane.minWidth, pane.id == "stack" ? 230 : 340)
    }
}

struct SplitHandle: View {
    enum Axis { case horizontal, vertical }
    let axis: Axis
    @State private var hovering = false
    @Environment(\.idePalette) private var palette

    var body: some View {
        ZStack {
            Rectangle()
                .fill(palette?.separator ?? Color(nsColor: .separatorColor))
                .frame(width: axis == .horizontal ? 1 : nil, height: axis == .vertical ? 1 : nil)
        }
        .frame(width: axis == .horizontal ? 7 : nil, height: axis == .vertical ? 7 : nil)
        .frame(maxWidth: axis == .vertical ? .infinity : nil, maxHeight: axis == .horizontal ? .infinity : nil)
        .contentShape(Rectangle())
        .padding(axis == .horizontal ? .horizontal : .vertical, -3)
        .zIndex(1)
        .onHover { inside in
            guard inside != hovering else { return }
            hovering = inside
            if inside { (axis == .horizontal ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push() } else { NSCursor.pop() }
        }
    }
}
