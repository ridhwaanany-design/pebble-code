import AppKit
import SwiftUI

/// IntelliJ-style code completion: a native list (NSTableView, only visible rows exist) with each
/// item's full signature, and a documentation pane for the selected item. Filtering is local and
/// instant on every keystroke; clangd's fresh results replace the list as they arrive.
@MainActor
final class CompletionController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    weak var textView: CodeTextView?
    private var panel: NSPanel?
    private let table = NSTableView()
    private let docModel = CompletionDocModel()
    private var docHost: NSHostingController<CompletionDocView>?
    private var docPanel: NSPanel?
    private var all: [CompletionItem] = []
    private(set) var items: [CompletionItem] = []
    private(set) var selectedIndex = 0
    private var prefix = ""
    /// The list is up and takes the navigation keys (its panel is only on screen while the editor's window is).
    private(set) var isVisible = false

    private let rowHeight: CGFloat = 22
    private let maxRows = 9
    private let listWidth: CGFloat = 470
    private let docWidth: CGFloat = 310
    /// Where the name being completed starts; the list closes once the caret leaves that name.
    private var anchor = 0
    /// Opened with nothing typed yet (after "." / "->", or asked for): an empty name keeps it open.
    private var openedEmpty = false

    // MARK: - Showing and filtering

    /// `anchor` is where the name the items complete starts.
    func show(items: [CompletionItem], anchor: Int) {
        let typed = textView.map { ($0.string as NSString).substring(with: $0.wordRangeBeforeCursor()) }
        // A fresh reply for what's already listed keeps the row the user moved to.
        let keep = isVisible && anchor == self.anchor && typed == prefix && self.items.indices.contains(selectedIndex)
            ? self.items[selectedIndex].insertText : nil
        let sameName = isVisible && anchor == self.anchor
        all = items
        self.anchor = anchor
        openedEmpty = (typed?.isEmpty ?? false) || (sameName && openedEmpty)
        refilter(keeping: keep)
    }

    func refilter(keeping keep: String? = nil) {
        guard let tv = textView else { return }
        let word = tv.wordRangeBeforeCursor()
        // The caret left the name (or deleted the "." before it), text got selected, or Vim left insert mode.
        guard word.location == anchor, tv.selectedRange().length == 0, !tv.vimEnabled || tv.vim.mode == .insert else {
            hide(); return
        }
        let typed = (tv.string as NSString).substring(with: word)
        guard !typed.isEmpty || openedEmpty else { hide(); return }
        let filtered = Self.rank(all, typed: typed)
        guard !filtered.isEmpty, !(filtered.count == 1 && filtered[0].filterText == typed) else { hide(); return }
        prefix = typed
        items = Array(filtered.prefix(200))
        selectedIndex = keep.flatMap { k in items.firstIndex { $0.insertText == k } } ?? 0
        present()
    }

    static func rank(_ items: [CompletionItem], typed: String) -> [CompletionItem] {
        guard !typed.isEmpty else { return items }
        let q = typed.lowercased()
        // Word-start matches (whole name or a part of it, "te" → s_text_layer) keep the server's order,
        // which already weighs scope and match quality; scattered fuzzy matches go last.
        var strong: [CompletionItem] = [], weak: [CompletionItem] = []
        for item in items {
            let name = item.filterText
            let lower = name.lowercased()
            if lower.hasPrefix(q) || partStarts(name, with: q) { strong.append(item) }
            else if fuzzy(lower, q) { weak.append(item) }
        }
        return strong + weak
    }

    private static func partStarts(_ name: String, with q: String) -> Bool {
        let chars = Array(name)
        for i in chars.indices where i > 0 {
            let boundary = chars[i - 1] == "_" || (chars[i].isUppercase && chars[i - 1].isLowercase)
            if boundary, String(chars[i...]).lowercased().hasPrefix(q) { return true }
        }
        return false
    }

    private static func fuzzy(_ text: String, _ query: String) -> Bool {
        var it = text.makeIterator()
        outer: for q in query {
            while let c = it.next() { if c == q { continue outer } }
            return false
        }
        return true
    }

    // MARK: - Panel

    private func present() {
        guard let tv = textView, let window = tv.window else { return }
        isVisible = true
        guard window.isVisible else { return }
        let panel = self.panel ?? makePanel()
        self.panel = panel
        table.reloadData()
        select(selectedIndex)

        let range = tv.wordRangeBeforeCursor()
        var rect = tv.firstRect(forCharacterRange: NSRange(location: range.location, length: 0), actualRange: nil)
        rect.origin.x -= 30
        let listHeight = CGFloat(min(maxRows, items.count)) * rowHeight + 10
        var frame = NSRect(x: rect.minX, y: rect.minY - listHeight - 4, width: listWidth, height: listHeight)
        var above = false
        if let screen = window.screen?.visibleFrame {
            if frame.maxX + docWidth + 6 > screen.maxX - 8 { frame.origin.x = screen.maxX - 8 - docWidth - 6 - frame.width }
            if frame.minY < screen.minY + 8 { frame.origin.y = rect.maxY + 4; above = true }   // no room below: open above
        }
        panel.setFrame(frame, display: false)
        listScroll?.frame = NSRect(x: 0, y: 0, width: listWidth, height: listHeight)
        if panel.parent == nil { window.addChildWindow(panel, ordered: .above) }
        panel.orderFront(nil)
        placeDocPanel(besides: frame, above: above)
    }

    private var listScroll: NSScrollView?
    private var listFrame = NSRect.zero
    private var listAbove = false

    /// The documentation sits in its own panel to the right of the list, as tall as its content.
    private func placeDocPanel(besides list: NSRect, above: Bool) {
        listFrame = list
        listAbove = above
        guard let docPanel, let docHost, let window = textView?.window else { return }
        docHost.rootView = CompletionDocView(item: docModel.item, width: docWidth)
        let height = min(max(docHost.sizeThatFits(in: CGSize(width: docWidth, height: 2000)).height, 40), 460)
        var frame = NSRect(x: list.maxX + 6, y: above ? list.minY : list.maxY - height, width: docWidth, height: height)
        if let screen = window.screen?.visibleFrame, frame.minY < screen.minY + 8 { frame.origin.y = screen.minY + 8 }
        docPanel.setFrame(frame, display: true)
        docHost.view.frame = NSRect(origin: .zero, size: frame.size)
        if docPanel.parent == nil { window.addChildWindow(docPanel, ordered: .above) }
        docPanel.orderFront(nil)
    }

    private func roundedBackground() -> NSVisualEffectView {
        let background = NSVisualEffectView()
        background.material = .popover
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 9
        background.layer?.masksToBounds = true
        background.layer?.borderWidth = 0.5
        background.layer?.borderColor = NSColor.white.withAlphaComponent(0.1).cgColor
        return background
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu

        let background = roundedBackground()
        panel.contentView = background

        let column = NSTableColumn(identifier: .init("item"))
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = rowHeight
        table.intercellSpacing = .zero
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(doubleClicked)
        table.action = #selector(clicked)
        table.style = .plain

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.contentInsets = NSEdgeInsets(top: 5, left: 0, bottom: 5, right: 0)
        background.addSubview(scroll)
        listScroll = scroll

        let doc = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        doc.isOpaque = false
        doc.backgroundColor = .clear
        doc.hasShadow = true
        doc.level = .popUpMenu
        let docBackground = roundedBackground()
        doc.contentView = docBackground
        let host = NSHostingController(rootView: CompletionDocView(item: nil, width: docWidth))
        host.sizingOptions = []
        host.view.autoresizingMask = [.width, .height]
        docBackground.addSubview(host.view)
        docHost = host
        docPanel = doc
        return panel
    }

    func hide() {
        isVisible = false
        for p in [panel, docPanel].compactMap({ $0 }) {
            p.parent?.removeChildWindow(p)
            p.orderOut(nil)
        }
    }

    private func select(_ index: Int) {
        guard items.indices.contains(index) else { return }
        let previous = selectedIndex
        selectedIndex = index
        if previous != index, items.indices.contains(previous) { table.reloadData(forRowIndexes: [previous], columnIndexes: [0]) }
        table.reloadData(forRowIndexes: [index], columnIndexes: [0])
        table.scrollRowToVisible(index)
        let item = items[index]
        if docModel.item?.id != item.id {
            docModel.item = item
            if isVisible, panel?.isVisible == true { placeDocPanel(besides: listFrame, above: listAbove) }
        }
    }

    @objc private func clicked() { if table.clickedRow >= 0 { select(table.clickedRow) } }
    @objc private func doubleClicked() { if items.indices.contains(table.clickedRow) { accept(items[table.clickedRow]) } }

    private func accept(_ item: CompletionItem) {
        hide()
        textView?.acceptCompletion(item)
    }

    /// Returns true if the key was used by the completion list.
    func handle(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let ctrl = mods.contains(.control)
        let key = event.charactersIgnoringModifiers ?? ""
        let vim = textView?.vimEnabled ?? false
        if event.keyCode == 125 || (ctrl && key == "n") { select(max(0, min(items.count - 1, selectedIndex + 1))); return true }
        if event.keyCode == 126 || (ctrl && key == "p") { select(max(0, selectedIndex - 1)); return true }
        if event.keyCode == 121 { select(min(items.count - 1, selectedIndex + maxRows)); return true }   // page down
        if event.keyCode == 116 { select(max(0, selectedIndex - maxRows)); return true }                // page up
        if [36, 48, 76].contains(event.keyCode) {   // return, tab, enter
            guard items.indices.contains(selectedIndex) else { hide(); return false }
            let item = items[selectedIndex]
            // Return after a name that's already typed out in full starts a new line.
            if event.keyCode != 48, item.insertText == prefix, !item.isCallable { hide(); return false }
            accept(item)
            return true
        }
        // Escape (and Vim's CTRL-[ / CTRL-C) closes the list; in Vim it also leaves insert mode.
        if event.keyCode == 53 || (vim && ctrl && (key == "[" || key == "c")) { hide(); return !vim }
        return false
    }

    // MARK: - Table

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("row")
        let view = tableView.makeView(withIdentifier: id, owner: nil) as? CompletionRowView ?? {
            let v = CompletionRowView(); v.identifier = id; return v
        }()
        view.configure(items[row], typed: prefix, selected: row == selectedIndex)
        return view
    }
}

// MARK: - Row (drawn by hand: no Auto Layout, no SwiftUI)

final class CompletionRowView: NSView {
    private var item: CompletionItem?
    private var typed = ""
    private var selected = false
    private static let nameFont = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
    private static let boldFont = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .bold)
    private static let detailFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    private static let badgeFont = NSFont.systemFont(ofSize: 10.5, weight: .bold)

    func configure(_ item: CompletionItem, typed: String, selected: Bool) {
        self.item = item
        self.typed = typed
        self.selected = selected
        needsDisplay = true
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let item else { return }
        let b = bounds.insetBy(dx: 5, dy: 1)
        let accent = Self.accent
        if selected {
            accent.setFill()
            NSBezierPath(roundedRect: b, xRadius: 5, yRadius: 5).fill()
        }
        // kind badge
        let badge = NSRect(x: b.minX + 4, y: b.midY - 8, width: 16, height: 16)
        Self.badgeColor(item.kind).setFill()
        NSBezierPath(roundedRect: badge, xRadius: 4, yRadius: 4).fill()
        let letter = Self.badgeLetter(item.kind) as NSString
        let la: [NSAttributedString.Key: Any] = [.font: Self.badgeFont, .foregroundColor: NSColor.white]
        let ls = letter.size(withAttributes: la)
        letter.draw(at: NSPoint(x: badge.midX - ls.width / 2, y: badge.midY - ls.height / 2), withAttributes: la)

        // return type, right-aligned
        let fg: NSColor = selected ? .white : .labelColor
        let dim: NSColor = selected ? NSColor.white.withAlphaComponent(0.72) : .secondaryLabelColor
        let detail = item.detail as NSString
        let da: [NSAttributedString.Key: Any] = [.font: Self.detailFont, .foregroundColor: dim]
        let dw = min(detail.size(withAttributes: da).width, 120)
        let detailRect = NSRect(x: b.maxX - dw - 6, y: b.midY - 7, width: dw, height: 15)
        detail.draw(with: detailRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: da)

        // name (typed part bold) + parameters (dimmed)
        let text = NSMutableAttributedString()
        let name = item.filterText
        let typedCount = name.lowercased().hasPrefix(typed.lowercased()) ? (typed as NSString).length : 0
        let nsName = name as NSString
        text.append(NSAttributedString(string: nsName.substring(to: min(typedCount, nsName.length)),
                                       attributes: [.font: Self.boldFont, .foregroundColor: fg]))
        text.append(NSAttributedString(string: nsName.substring(from: min(typedCount, nsName.length)),
                                       attributes: [.font: Self.nameFont, .foregroundColor: fg]))
        if item.label.hasPrefix(name), item.label.count > name.count {
            text.append(NSAttributedString(string: String(item.label.dropFirst(name.count)),
                                           attributes: [.font: Self.nameFont, .foregroundColor: dim]))
        }
        let textRect = NSRect(x: badge.maxX + 7, y: b.midY - 8, width: detailRect.minX - badge.maxX - 14, height: 17)
        text.draw(with: textRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    static var accent: NSColor {
        IDEPalette.current(theme: EditorTheme.preference).map { NSColor($0.accent) } ?? .controlAccentColor
    }

    static func badgeColor(_ kind: CompletionItem.Kind) -> NSColor {
        switch kind {
        case .function: NSColor(srgbRed: 0.36, green: 0.67, blue: 0.47, alpha: 1)
        case .type: NSColor(srgbRed: 0.62, green: 0.45, blue: 0.86, alpha: 1)
        case .variable: NSColor(srgbRed: 0.35, green: 0.56, blue: 0.86, alpha: 1)
        case .field: NSColor(srgbRed: 0.36, green: 0.62, blue: 0.80, alpha: 1)
        case .macro: NSColor(srgbRed: 0.89, green: 0.55, blue: 0.25, alpha: 1)
        case .constant, .enumMember: NSColor(srgbRed: 0.55, green: 0.45, blue: 0.80, alpha: 1)
        case .keyword: NSColor(srgbRed: 0.84, green: 0.38, blue: 0.62, alpha: 1)
        case .snippet, .word: .gray
        }
    }

    static func badgeLetter(_ kind: CompletionItem.Kind) -> String {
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
}

// MARK: - Documentation pane

@MainActor
final class CompletionDocModel: ObservableObject {
    @Published var item: CompletionItem?
}

struct CompletionDocView: View {
    let item: CompletionItem?
    var width: CGFloat = 310

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let item {
                let doc = DocsStore.shared.doc(for: item.filterText)
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        KindBadge(kind: item.kind)
                        Text(Self.kindName(item.kind)).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.secondary)
                        Spacer()
                        if let doc, !doc.group.isEmpty {
                            Text(doc.group.components(separatedBy: " / ").last ?? "").font(.system(size: 10.5)).foregroundStyle(.tertiary)
                        }
                    }
                    Text(Self.signature(item, doc: doc))
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if let summary = doc?.summary, !summary.isEmpty {
                        Text(summary).font(.system(size: 11.5)).fixedSize(horizontal: false, vertical: true)
                    }
                    if let params = doc?.parameters, !params.isEmpty {
                        Text("PARAMETERS").font(.system(size: 9.5, weight: .bold)).foregroundStyle(.secondary).padding(.top, 2)
                        ForEach(params, id: \.name) { p in
                            VStack(alignment: .leading, spacing: 1) {
                                Text(p.name).font(.system(size: 11.5, weight: .semibold, design: .monospaced)).foregroundStyle(Color(nsColor: CompletionRowView.accent))
                                if !p.text.isEmpty {
                                    Text(p.text).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }
                    if let returns = doc?.returns, !returns.isEmpty {
                        Text("RETURNS").font(.system(size: 9.5, weight: .bold)).foregroundStyle(.secondary).padding(.top, 2)
                        Text(returns).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    if let note = doc?.note, !note.isEmpty {
                        Text(note).font(.system(size: 11)).foregroundStyle(.secondary)
                            .padding(6).background(RoundedRectangle(cornerRadius: 5).fill(Color(nsColor: CompletionRowView.accent).opacity(0.12)))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let platforms = doc?.platforms, !platforms.isEmpty {
                        HStack(spacing: 4) {
                            ForEach(platforms, id: \.self) { p in
                                Text(p).font(.system(size: 9.5, weight: .medium))
                                    .padding(.horizontal, 5).padding(.vertical, 1)
                                    .background(Capsule().fill(.quaternary))
                            }
                        }
                    }
                    if doc == nil {
                        Text(Self.localDescription(item)).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                .padding(10)
            }
        }
        .frame(width: width, alignment: .topLeading)
    }

    static func signature(_ item: CompletionItem, doc: SymbolDoc?) -> AttributedString {
        var sig = doc?.signature.isEmpty == false ? doc!.signature
            : (item.detail.isEmpty ? item.label : "\(item.detail) \(item.label)")
        sig = formatSignature(sig)
        var out = AttributedString(sig)
        if let r = out.range(of: item.filterText) {
            out[r].font = .system(size: 12, weight: .bold, design: .monospaced)
        }
        return out
    }

    /// Long declarations get the return type on its own line and one parameter per line.
    static func formatSignature(_ sig: String) -> String {
        guard sig.count > 34, let open = sig.firstIndex(of: "("), let close = sig.lastIndex(of: ")"), open < close else { return sig }
        let head = String(sig[..<open])
        let params = sig[sig.index(after: open)..<close].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        let words = head.split(separator: " ")
        let name = words.last.map(String.init) ?? head
        let ret = words.dropLast().joined(separator: " ")
        let tail = String(sig[sig.index(after: close)...])
        let body = params.count <= 1 && sig.count < 50 ? "(\(params.joined()))"
            : "(\n" + params.map { "    " + $0 }.joined(separator: ",\n") + ")"
        return (ret.isEmpty ? "" : ret + "\n") + name + body + tail
    }

    static func kindName(_ kind: CompletionItem.Kind) -> String {
        switch kind {
        case .function: "FUNCTION"
        case .type: "TYPE"
        case .variable: "VARIABLE"
        case .field: "FIELD"
        case .macro: "MACRO"
        case .constant: "CONSTANT"
        case .enumMember: "ENUM CONSTANT"
        case .keyword: "KEYWORD"
        case .snippet: "SNIPPET"
        case .word: "WORD"
        }
    }

    static func localDescription(_ item: CompletionItem) -> String {
        switch item.kind {
        case .variable: item.detail.isEmpty ? "A variable in scope." : "Variable of type \(item.detail)."
        case .field: item.detail.isEmpty ? "A struct field." : "Field of type \(item.detail)."
        case .function: item.detail.isEmpty ? "A function in your project." : "Returns \(item.detail)."
        case .keyword: "C keyword."
        default: item.detail
        }
    }
}

struct KindBadge: View {
    let kind: CompletionItem.Kind
    var body: some View {
        Text(CompletionRowView.badgeLetter(kind))
            .font(.system(size: 10.5, weight: .bold, design: .rounded))
            .foregroundStyle(.white)
            .frame(width: 17, height: 17)
            .background(RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: CompletionRowView.badgeColor(kind)).gradient))
    }
}
