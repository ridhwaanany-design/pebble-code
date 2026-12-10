import SwiftUI
import WebKit

/// Where the reader is: a page, optionally scrolled to a symbol's signature.
struct DocLocation: Equatable {
    var pageURL: String
    var anchor: String?
}

@MainActor
final class DocsNavigator: ObservableObject {
    static let shared = DocsNavigator()
    @Published var current: DocLocation?
    @Published private(set) var back: [DocLocation] = []
    @Published private(set) var forward: [DocLocation] = []

    func go(_ loc: DocLocation) {
        guard loc != current else { return }
        if let current { back.append(current) }
        forward.removeAll()
        current = loc
    }

    func goBack() {
        guard let prev = back.popLast() else { return }
        if let current { forward.append(current) }
        current = prev
    }

    func goForward() {
        guard let next = forward.popLast() else { return }
        if let current { back.append(current) }
        current = next
    }

    func show(symbol: DocSymbol) {
        go(DocLocation(pageURL: symbol.pageURL, anchor: symbol.kind == "group" ? nil : symbol.name))
    }
}

struct DocsWindow: View {
    @ObservedObject var store = DocsStore.shared
    @ObservedObject var nav = DocsNavigator.shared
    @State private var query = ""

    var body: some View {
        Group {
            switch store.state {
            case .ready:
                browser
            case .notDownloaded, .failed:
                DocsDownloadView(store: store)
            case .downloading(let p):
                VStack(spacing: 14) {
                    ProgressView(value: p).frame(width: 260)
                    Text("Downloading the Pebble SDK documentation…").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 900, minHeight: 560)
        .onAppear { store.loadIfAvailable() }
    }

    private var browser: some View {
        NavigationSplitView {
            DocsSidebar(query: $query)
                .navigationSplitViewColumnWidth(min: 240, ideal: 290, max: 420)
        } detail: {
            if let loc = nav.current, let page = store.page(for: loc.pageURL) {
                DocReader(page: page, anchor: loc.anchor)
                    .id(page.url)
            } else {
                DocsHome()
            }
        }
        .searchable(text: $query, placement: .sidebar, prompt: "Search symbols and guides")
        .navigationTitle(nav.current.flatMap { store.page(for: $0.pageURL)?.title } ?? "Developer Documentation")
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button { nav.goBack() } label: { Label("Back", systemImage: "chevron.left") }
                    .disabled(nav.back.isEmpty)
                    .keyboardShortcut("[", modifiers: .command)
                Button { nav.goForward() } label: { Label("Forward", systemImage: "chevron.right") }
                    .disabled(nav.forward.isEmpty)
                    .keyboardShortcut("]", modifiers: .command)
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Text("SDK \(store.sdkVersion) · \(store.pages.count) pages · \(store.symbols.count) symbols")
                    if let d = store.downloadedAt { Text("Downloaded \(d.formatted(date: .abbreviated, time: .shortened))") }
                    Divider()
                    Button("Check for Updated Docs") { store.download() }
                    if let loc = nav.current, let url = URL(string: loc.pageURL) {
                        Button("Open Page on the Web") { NSWorkspace.shared.open(url) }
                    }
                } label: { Label("Info", systemImage: "info.circle") }
            }
        }
    }
}

struct DocsDownloadView: View {
    @ObservedObject var store: DocsStore
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "books.vertical.fill")
                .font(.system(size: 52, weight: .light))
                .foregroundStyle(.tint)
                .symbolRenderingMode(.hierarchical)
            Text("Pebble SDK Documentation").font(.system(size: 22, weight: .bold))
            Text("Download the complete C API reference, guides, Alloy and PebbleKit JS docs once (about 3 MB). After that they work offline.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(width: 420)
            if case .failed(let msg) = store.state {
                Label(msg, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.callout)
            }
            Button("Download Documentation") { store.download() }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Sidebar

struct DocsSidebar: View {
    @Binding var query: String
    @ObservedObject var store = DocsStore.shared
    @ObservedObject var nav = DocsNavigator.shared
    @State private var results = DocsStore.SearchResults()

    var body: some View {
        Group {
            if query.trimmingCharacters(in: .whitespaces).isEmpty {
                List(selection: Binding(get: { nav.current?.pageURL }, set: { if let u = $0 { nav.go(DocLocation(pageURL: u)) } })) {
                    ForEach([DocCollection.guides, .c, .alloy, .pkjs]) { c in
                        Section {
                            ForEach(store.trees[c] ?? []) { DocTreeRow(node: $0) }
                        } header: {
                            Label(c.title, systemImage: c.symbol)
                        }
                    }
                }
                .listStyle(.sidebar)
            } else {
                List {
                    if !results.symbols.isEmpty {
                        Section("Symbols") {
                            ForEach(results.symbols) { s in
                                Button { nav.show(symbol: s) } label: { SymbolRow(symbol: s) }
                                    .buttonStyle(.plain)
                            }
                        }
                    }
                    if !results.pages.isEmpty {
                        Section("Pages") {
                            ForEach(results.pages) { p in
                                Button { nav.go(DocLocation(pageURL: p.url)) } label: {
                                    Label(p.title, systemImage: p.collection.symbol)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    if !results.textHits.isEmpty {
                        Section("Mentions") {
                            ForEach(results.textHits, id: \.page.url) { hit in
                                Button { nav.go(DocLocation(pageURL: hit.page.url)) } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(hit.page.title).fontWeight(.medium)
                                        Text(hit.snippet).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    if results.symbols.isEmpty && results.pages.isEmpty && results.textHits.isEmpty {
                        Text("No results").foregroundStyle(.secondary)
                    }
                }
                .listStyle(.sidebar)
            }
        }
        .onChange(of: query) { _, q in results = store.search(q) }
    }
}

struct DocTreeRow: View {
    let node: DocNode
    @State private var expanded = false
    var body: some View {
        if let children = node.children {
            DisclosureGroup(isExpanded: $expanded) {
                ForEach(children) { DocTreeRow(node: $0) }
            } label: {
                Text(node.title).lineLimit(1)
                    .tag(node.page?.url)
            }
        } else {
            Text(node.title).lineLimit(1).tag(node.page?.url)
        }
    }
}

struct SymbolRow: View {
    let symbol: DocSymbol
    var body: some View {
        HStack(spacing: 8) {
            DocKindBadge(kind: symbol.kind)
            VStack(alignment: .leading, spacing: 1) {
                Text(symbol.name).font(.system(size: 12.5, weight: .medium, design: .monospaced)).lineLimit(1)
                Text(symbol.brief.isEmpty ? symbol.group : symbol.brief)
                    .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 1)
    }
}

struct DocKindBadge: View {
    let kind: String
    var body: some View {
        let (letter, color): (String, Color) = switch kind {
        case "function": ("f", Color(red: 0.36, green: 0.67, blue: 0.47))
        case "macro": ("#", Color(red: 0.89, green: 0.55, blue: 0.25))
        case "typedef", "struct", "union": ("T", Color(red: 0.62, green: 0.45, blue: 0.86))
        case "enum": ("E", Color(red: 0.55, green: 0.45, blue: 0.80))
        case "enumerator": ("K", Color(red: 0.55, green: 0.45, blue: 0.80))
        case "group": ("M", Color(red: 0.35, green: 0.56, blue: 0.86))
        default: ("·", .gray)
        }
        return Text(letter)
            .font(.system(size: 10.5, weight: .bold, design: .rounded))
            .foregroundStyle(.white)
            .frame(width: 17, height: 17)
            .background(RoundedRectangle(cornerRadius: 4).fill(color.gradient))
    }
}

// MARK: - Home

struct DocsHome: View {
    @ObservedObject var store = DocsStore.shared
    @ObservedObject var nav = DocsNavigator.shared
    private let starts: [(String, String, String)] = [
        ("Your first watchface", "https://developer.repebble.com/tutorials/watchface-tutorial/part1/", "applewatch.watchface"),
        ("TextLayer", "https://developer.repebble.com/docs/c/User_Interface/Layers/TextLayer/", "textformat"),
        ("Drawing graphics", "https://developer.repebble.com/docs/c/Graphics/Drawing_Primitives/", "paintbrush.pointed"),
        ("TickTimerService", "https://developer.repebble.com/docs/c/Foundation/Event_Service/TickTimerService/", "clock"),
        ("Buttons", "https://developer.repebble.com/guides/events-and-services/buttons/", "button.horizontal.top.press"),
        ("Battery", "https://developer.repebble.com/docs/c/Foundation/Event_Service/BatteryStateService/", "battery.75percent"),
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Pebble SDK").font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
                    Text("Developer Documentation").font(.system(size: 34, weight: .bold))
                    Text("SDK \(store.sdkVersion) · \(store.symbols.count) symbols · available offline")
                        .foregroundStyle(.secondary)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 12)], spacing: 12) {
                    ForEach(starts.filter { store.page(for: $0.1) != nil }, id: \.1) { item in
                        Button { nav.go(DocLocation(pageURL: item.1)) } label: {
                            HStack(spacing: 12) {
                                Image(systemName: item.2).font(.system(size: 20)).foregroundStyle(.tint).frame(width: 28)
                                Text(item.0).font(.system(size: 14, weight: .semibold))
                                Spacer()
                                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                            }
                            .padding(16)
                            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.background.secondary))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                ForEach([DocCollection.guides, .c, .alloy, .pkjs]) { c in
                    VStack(alignment: .leading, spacing: 8) {
                        Label(c.title, systemImage: c.symbol).font(.system(size: 17, weight: .semibold))
                        Text(subtitle(c)).foregroundStyle(.secondary).font(.callout)
                    }
                }
            }
            .padding(40)
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    private func subtitle(_ c: DocCollection) -> String {
        let n = store.pages.filter { $0.collection == c }.count
        switch c {
        case .guides: return "\(n) guides on events, graphics, communication, health, timeline and best practices."
        case .c: return "\(n) reference pages covering every function, type and constant in pebble.h."
        case .alloy: return "\(n) pages on writing watchfaces in modern JavaScript with Alloy."
        case .pkjs: return "The phone-side JavaScript API for web requests, settings and AppMessage."
        }
    }
}

// MARK: - Reader

struct DocReader: NSViewRepresentable {
    let page: DocPage
    let anchor: String?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let web = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        web.navigationDelegate = context.coordinator
        web.setValue(false, forKey: "drawsBackground")
        context.coordinator.anchor = anchor
        web.loadHTMLString(MarkdownHTML.render(page, anchor: anchor), baseURL: URL(string: page.url))
        context.coordinator.loadedURL = page.url
        return web
    }

    func updateNSView(_ web: WKWebView, context: Context) {
        if context.coordinator.anchor != anchor {
            context.coordinator.anchor = anchor
            context.coordinator.scroll(web)
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var anchor: String?
        var loadedURL: String?

        func scroll(_ web: WKWebView) {
            web.evaluateJavaScript(anchor.map { "pcScrollTo(\(jsString($0)))" } ?? "window.scrollTo(0,0)")
        }

        private func jsString(_ s: String) -> String {
            "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            guard action.navigationType == .linkActivated, let url = action.request.url else { decisionHandler(.allow); return }
            decisionHandler(.cancel)
            let s = url.absoluteString
            let fragment = url.fragment
            MainActor.assumeIsolated {
                if let page = DocsStore.shared.page(for: s) {
                    DocsNavigator.shared.go(DocLocation(pageURL: page.url, anchor: fragment.map { $0.replacingOccurrences(of: "-", with: "_") }))
                } else if url.scheme?.hasPrefix("http") == true {
                    NSWorkspace.shared.open(url)
                }
            }
        }
    }
}

// MARK: - Quick Help (⌥-click in the editor)

struct QuickHelpView: View {
    let symbols: [DocSymbol]
    var onOpen: (DocSymbol) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(symbols.prefix(2)) { s in
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        DocKindBadge(kind: s.kind)
                        Text(s.name).font(.system(size: 14, weight: .semibold, design: .monospaced))
                    }
                    Text(s.signature)
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.6)))
                    if !s.brief.isEmpty {
                        Text(s.brief).font(.system(size: 12.5)).fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 6) {
                        Text(s.group).font(.system(size: 11)).foregroundStyle(.secondary)
                        Spacer()
                        ForEach(s.platforms, id: \.self) { p in
                            Text(p).font(.system(size: 10, weight: .medium))
                                .padding(.horizontal, 6).padding(.vertical, 1)
                                .background(Capsule().fill(.quaternary))
                        }
                    }
                    Button("Open in Documentation") { onOpen(s) }
                        .buttonStyle(.link)
                        .font(.system(size: 12))
                }
            }
        }
        .padding(14)
        .frame(width: 440)
    }
}
