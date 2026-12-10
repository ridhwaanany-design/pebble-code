import AppKit
import SwiftUI

@MainActor
final class CompletionModel: ObservableObject {
    @Published var items: [CompletionItem] = []
    @Published var selected = 0
    @Published var prefix = ""
    var onAccept: ((CompletionItem) -> Void)?
}

/// Xcode-like code completion: a borderless vibrant panel anchored under the caret.
@MainActor
final class CompletionController {
    weak var textView: CodeTextView?
    private var panel: NSPanel?
    private let model = CompletionModel()
    private var all: [CompletionItem] = []
    var isVisible: Bool { panel?.isVisible ?? false }

    private let rowHeight: CGFloat = 24
    private let maxRows = 8

    func show(items: [CompletionItem]) {
        all = items
        refilter()
    }

    func refilter() {
        guard let tv = textView else { return }
        let prefix = (tv.string as NSString).substring(with: tv.wordRangeBeforeCursor())
        model.prefix = prefix
        let lower = prefix.lowercased()
        let filtered: [CompletionItem]
        if lower.isEmpty {
            filtered = all
        } else {
            filtered = all.filter { fuzzyMatch($0.insertText.lowercased(), lower) || fuzzyMatch($0.label.lowercased(), lower) }
                .sorted { a, b in
                    let ap = a.insertText.lowercased().hasPrefix(lower), bp = b.insertText.lowercased().hasPrefix(lower)
                    if ap != bp { return ap }
                    return a.insertText.count < b.insertText.count
                }
        }
        guard !filtered.isEmpty, !(filtered.count == 1 && filtered[0].insertText == prefix) else { hide(); return }
        model.items = Array(filtered.prefix(60))
        model.selected = 0
        present()
    }

    private func fuzzyMatch(_ text: String, _ query: String) -> Bool {
        var it = text.makeIterator()
        outer: for q in query {
            while let c = it.next() { if c == q { continue outer } }
            return false
        }
        return true
    }

    private func present() {
        guard let tv = textView, let window = tv.window else { return }
        let panel = self.panel ?? makePanel()
        self.panel = panel
        let range = tv.wordRangeBeforeCursor()
        var rect = tv.firstRect(forCharacterRange: NSRange(location: range.location, length: 0), actualRange: nil)
        rect.origin.x -= 30
        let rows = min(maxRows, model.items.count)
        let height = CGFloat(rows) * rowHeight + 12 + 52
        let width: CGFloat = 520
        let frame = NSRect(x: rect.minX, y: rect.minY - height - 4, width: width, height: height)
        panel.setFrame(frame, display: true)
        if panel.parent == nil { window.addChildWindow(panel, ordered: .above) }
        panel.orderFront(nil)
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        model.onAccept = { [weak self] item in self?.accept(item) }
        let host = NSHostingView(rootView: CompletionListView(model: model, rowHeight: rowHeight))
        host.wantsLayer = true
        host.layer?.cornerRadius = 9
        host.layer?.masksToBounds = true
        panel.contentView = host
        return panel
    }

    func hide() {
        guard let panel else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    private func accept(_ item: CompletionItem) {
        hide()
        textView?.acceptCompletion(item)
    }

    /// Returns true if the key was used by the completion list.
    func handle(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let ctrl = mods.contains(.control)
        let key = event.charactersIgnoringModifiers ?? ""
        if event.keyCode == 125 || (ctrl && key == "n") {
            model.selected = min(model.items.count - 1, model.selected + 1); return true
        }
        if event.keyCode == 126 || (ctrl && key == "p") {
            model.selected = max(0, model.selected - 1); return true
        }
        if [36, 48, 76].contains(event.keyCode) {   // return, tab, enter
            if model.items.indices.contains(model.selected) { accept(model.items[model.selected]) }
            return true
        }
        if event.keyCode == 53 { hide(); return !(textView?.vimEnabled ?? false) }   // escape (vim also leaves insert mode)
        return false
    }
}

struct CompletionListView: View {
    @ObservedObject var model: CompletionModel
    let rowHeight: CGFloat

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(model.items.enumerated()), id: \.element.id) { idx, item in
                            row(item, selected: idx == model.selected)
                                .id(idx)
                                .contentShape(Rectangle())
                                .onTapGesture(count: 2) { model.onAccept?(item) }
                                .onTapGesture { model.selected = idx }
                        }
                    }
                    .padding(6)
                }
                .scrollIndicators(.never)
                .onChange(of: model.selected) { _, new in proxy.scrollTo(new) }
            }
            Divider().opacity(0.6)
            footer
        }
        .background(.regularMaterial)
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(.white.opacity(0.08)))
    }

    /// Signature plus the one-line description from the offline docs, like Xcode's completion footer.
    private var footer: some View {
        VStack(alignment: .leading, spacing: 2) {
            if model.items.indices.contains(model.selected) {
                let item = model.items[model.selected]
                let brief = DocsStore.shared.symbols(named: item.insertText).first { $0.kind != "group" }?.brief ?? ""
                HStack(spacing: 8) {
                    Text(item.label)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(item.detail)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                if !brief.isEmpty {
                    Text(brief).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .frame(minHeight: 30)
    }

    private func row(_ item: CompletionItem, selected: Bool) -> some View {
        HStack(spacing: 8) {
            KindBadge(kind: item.kind)
            Text(highlighted(item.insertText))
                .font(.system(size: 12.5, design: .monospaced))
                .lineLimit(1)
            Spacer(minLength: 12)
            Text(item.kind == .function ? item.detail : item.detail)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(selected ? Color.white.opacity(0.75) : .secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 6)
        .frame(height: rowHeight)
        .foregroundStyle(selected ? Color.white : .primary)
        .background(RoundedRectangle(cornerRadius: 5).fill(selected ? Color.accentColor : .clear))
    }

    private func highlighted(_ text: String) -> AttributedString {
        var a = AttributedString(text)
        if !model.prefix.isEmpty, let r = a.range(of: model.prefix, options: .caseInsensitive), r.lowerBound == a.startIndex {
            a[r].font = .system(size: 12.5, weight: .bold, design: .monospaced)
        }
        return a
    }
}

struct KindBadge: View {
    let kind: CompletionItem.Kind
    var color: Color {
        switch kind {
        case .function: Color(red: 0.36, green: 0.67, blue: 0.47)
        case .type: Color(red: 0.62, green: 0.45, blue: 0.86)
        case .variable: Color(red: 0.35, green: 0.56, blue: 0.86)
        case .field: Color(red: 0.36, green: 0.62, blue: 0.80)
        case .macro: Color(red: 0.89, green: 0.55, blue: 0.25)
        case .constant, .enumMember: Color(red: 0.55, green: 0.45, blue: 0.80)
        case .keyword: Color(red: 0.84, green: 0.38, blue: 0.62)
        case .snippet: Color.gray
        case .word: Color.gray.opacity(0.7)
        }
    }
    var letter: String {
        switch kind {
        case .function: "f"
        case .type: "T"
        case .variable: "V"
        case .field: "P"
        case .macro: "#"
        case .constant: "K"
        case .enumMember: "E"
        case .keyword: "k"
        case .snippet: "S"
        case .word: "w"
        }
    }
    var body: some View {
        Text(letter)
            .font(.system(size: 10.5, weight: .bold, design: .rounded))
            .foregroundStyle(.white)
            .frame(width: 17, height: 17)
            .background(RoundedRectangle(cornerRadius: 4).fill(color.gradient))
    }
}
