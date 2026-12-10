import AppKit
import SwiftUI

@MainActor
final class SignatureHelpModel: ObservableObject {
    @Published var help: SignatureHelp?
}

/// IntelliJ-style parameter hints: a small panel above the caret while it's inside a call's parentheses,
/// showing the function's signature with the current parameter highlighted, plus that parameter's docs.
@MainActor
final class SignatureHelpController {
    weak var textView: CodeTextView?
    private var panel: NSPanel?
    private let model = SignatureHelpModel()
    private var host: NSHostingView<SignatureHelpView>?
    private(set) var isVisible = false
    /// Where the call's "(" is: the panel stays put while typing arguments.
    private var anchorLocation: Int?
    var callStart: Int? { isVisible ? anchorLocation : nil }

    /// What's shown (or would be, for an editor whose window isn't on screen).
    var help: SignatureHelp? { isVisible ? model.help : nil }

    func show(_ help: SignatureHelp, callStart: Int) {
        guard let tv = textView, let window = tv.window, help.current != nil else { hide(); return }
        model.help = help
        anchorLocation = callStart
        isVisible = true
        guard window.isVisible else { return }
        let panel = self.panel ?? makePanel()
        self.panel = panel
        // Re-set the root view so SwiftUI lays out the new content now, not on the next pass.
        host?.rootView = SignatureHelpView(model: model)
        host?.layoutSubtreeIfNeeded()
        let size = host?.fittingSize ?? NSSize(width: 420, height: 60)
        let width = min(max(size.width, 260), 640)
        let height = min(size.height, 220)
        var rect = tv.firstRect(forCharacterRange: NSRange(location: anchorLocation ?? callStart, length: 0), actualRange: nil)
        rect.origin.x -= 12
        var frame = NSRect(x: rect.minX, y: rect.maxY + 4, width: width, height: height)
        if let screen = window.screen?.visibleFrame {
            if frame.maxX > screen.maxX - 8 { frame.origin.x = screen.maxX - 8 - width }
            if frame.maxY > screen.maxY - 8 { frame.origin.y = rect.minY - height - 4 }   // no room above: go below
        }
        panel.setFrame(frame, display: true)
        if panel.parent == nil { window.addChildWindow(panel, ordered: .above) }
        panel.orderFront(nil)
    }

    func hide() {
        isVisible = false
        anchorLocation = nil
        guard let panel else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.ignoresMouseEvents = true
        let host = NSHostingView(rootView: SignatureHelpView(model: model))
        host.wantsLayer = true
        host.layer?.cornerRadius = 8
        host.layer?.masksToBounds = true
        panel.contentView = host
        self.host = host
        return panel
    }
}

struct SignatureHelpView: View {
    @ObservedObject var model: SignatureHelpModel

    var body: some View {
        if let help = model.help, let sig = help.current {
            let doc = DocsStore.shared.doc(for: sig.name)
            let paramName = sig.parameterText(help.activeParameter).map(Self.parameterName)
            VStack(alignment: .leading, spacing: 6) {
                Text(Self.highlighted(sig, active: help.activeParameter))
                    .font(.system(size: 12.5, design: .monospaced))
                    .fixedSize(horizontal: false, vertical: true)
                if let paramName, let text = doc?.parameterText(named: paramName), !text.isEmpty {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(paramName).font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Color(nsColor: CompletionRowView.accent))
                        Text(text).font(.system(size: 11.5)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else if let summary = doc?.summary, !summary.isEmpty {
                    Text(summary).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if help.signatures.count > 1 {
                    Text("\(help.activeSignature + 1) of \(help.signatures.count) overloads")
                        .font(.system(size: 10.5)).foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .frame(minWidth: 260, maxWidth: 640, alignment: .leading)
            .background(.regularMaterial)
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.white.opacity(0.08)))
        }
    }

    /// "const char *text" → "text"
    static func parameterName(_ declaration: String) -> String {
        let trimmed = declaration.trimmingCharacters(in: .whitespaces)
        let ident = trimmed.reversed().prefix { $0.isLetter || $0.isNumber || $0 == "_" }
        return String(ident.reversed())
    }

    static func highlighted(_ sig: SignatureHelp.Signature, active: Int) -> AttributedString {
        let ns = sig.label as NSString
        var out = AttributedString()
        var pos = 0
        func plain(_ r: NSRange, _ dim: Bool) {
            guard r.length > 0 else { return }
            var piece = AttributedString(ns.substring(with: r))
            if dim { piece.foregroundColor = .secondary }
            out += piece
        }
        // Function name in bold
        let nameEnd = ns.range(of: "(").location
        if nameEnd != NSNotFound {
            var name = AttributedString(ns.substring(to: nameEnd))
            name.font = .system(size: 12.5, weight: .bold, design: .monospaced)
            out += name
            pos = nameEnd
        }
        for (i, r) in sig.parameters.enumerated() where r.location >= pos && NSMaxRange(r) <= ns.length {
            plain(NSRange(location: pos, length: r.location - pos), true)
            var param = AttributedString(ns.substring(with: r))
            if i == active {
                param.font = .system(size: 12.5, weight: .bold, design: .monospaced)
                param.foregroundColor = Color(nsColor: CompletionRowView.accent)
                param.underlineStyle = .single
            }
            out += param
            pos = NSMaxRange(r)
        }
        plain(NSRange(location: pos, length: ns.length - pos), true)
        return out
    }
}
