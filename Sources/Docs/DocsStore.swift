import Foundation
import Combine

struct DocSymbol: Identifiable, Hashable {
    var id: String { "\(kind):\(name):\(group)" }
    let name: String
    let kind: String          // function, macro, typedef, enum, enumerator, struct, group…
    let signature: String
    let brief: String
    let platforms: [String]
    let group: String
    let pageURL: String       // canonical page URL (matches DocPage.url)
}

/// Everything the docs say about one function/type, for completion previews and parameter hints.
struct SymbolDoc: Equatable {
    var name: String
    var signature: String
    var summary: String
    var parameters: [(name: String, text: String)]
    var returns: String
    var note: String
    var platforms: [String]
    var group: String

    static func == (a: SymbolDoc, b: SymbolDoc) -> Bool { a.name == b.name && a.signature == b.signature }

    func parameterText(named name: String) -> String? {
        parameters.first { $0.name == name }?.text
    }
}

struct DocPage: Identifiable, Hashable {
    var id: String { url }
    let url: String           // canonical https URL, ending in "/"
    let title: String
    let collection: DocCollection
    let path: [String]        // e.g. ["User Interface", "Layers", "TextLayer"]
    let markdown: String
}

enum DocCollection: String, CaseIterable, Identifiable {
    case guides, c, alloy, pkjs
    var id: String { rawValue }
    var title: String {
        switch self {
        case .guides: "Guides"
        case .c: "C API Reference"
        case .alloy: "Alloy (JavaScript)"
        case .pkjs: "PebbleKit JS"
        }
    }
    var symbol: String {
        switch self {
        case .guides: "book"
        case .c: "c.square"
        case .alloy: "curlybraces.square"
        case .pkjs: "iphone"
        }
    }
    var remote: URL {
        switch self {
        case .guides: URL(string: "https://developer.repebble.com/guides/llms-full.txt")!
        case .c: URL(string: "https://developer.repebble.com/docs/c/llms-full.txt")!
        case .alloy: URL(string: "https://developer.repebble.com/guides/alloy/llms-full.txt")!
        case .pkjs: URL(string: "https://developer.repebble.com/docs/pebblekit-js/llms-full.txt")!
        }
    }
    var fileName: String { "\(rawValue).md" }
}

/// A node in a collection's navigation tree.
struct DocNode: Identifiable, Hashable {
    let id: String
    let title: String
    var page: DocPage?
    var children: [DocNode]?
}

/// The Pebble SDK documentation, downloaded once and kept on disk for offline use.
@MainActor
final class DocsStore: ObservableObject {
    static let shared = DocsStore()

    enum State: Equatable { case notDownloaded, downloading(Double), ready, failed(String) }

    @Published private(set) var state: State = .notDownloaded
    @Published private(set) var pages: [DocPage] = []
    @Published private(set) var symbols: [DocSymbol] = []
    @Published private(set) var trees: [DocCollection: [DocNode]] = [:]
    @Published private(set) var sdkVersion = ""
    @Published private(set) var downloadedAt: Date?
    private var pagesByURL: [String: DocPage] = [:]
    private(set) var symbolsByName: [String: [DocSymbol]] = [:]

    static let indexURL = URL(string: "https://developer.repebble.com/api-index.json")!

    var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Pebble Code/Docs", isDirectory: true)
    }

    var isReady: Bool { state == .ready }

    func loadIfAvailable() {
        guard pages.isEmpty else { return }
        let index = directory.appendingPathComponent("api-index.json")
        guard FileManager.default.fileExists(atPath: index.path) else { state = .notDownloaded; return }
        load()
    }

    /// Downloads every collection and the symbol index, then switches to the new copy.
    func download() {
        guard state != .downloading(0) else { return }
        state = .downloading(0)
        Task {
            let staging = directory.appendingPathComponent(".staging", isDirectory: true)
            try? FileManager.default.removeItem(at: staging)
            try? FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            let items: [(URL, String)] = [(Self.indexURL, "api-index.json")] + DocCollection.allCases.map { ($0.remote, $0.fileName) }
            do {
                for (i, (remote, name)) in items.enumerated() {
                    let (data, response) = try await URLSession.shared.data(from: remote)
                    guard (response as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty else {
                        throw URLError(.badServerResponse)
                    }
                    try data.write(to: staging.appendingPathComponent(name))
                    state = .downloading(Double(i + 1) / Double(items.count))
                }
                for (_, name) in items {
                    let dest = directory.appendingPathComponent(name)
                    try? FileManager.default.removeItem(at: dest)
                    try FileManager.default.moveItem(at: staging.appendingPathComponent(name), to: dest)
                }
                try? FileManager.default.removeItem(at: staging)
                pages = []
                load()
            } catch {
                state = pages.isEmpty ? .failed("Couldn't download the documentation: \(error.localizedDescription)") : .ready
            }
        }
    }

    private func load() {
        let dir = directory
        // Parsing ~3 MB of Markdown is quick, but keep it off the main thread.
        Task.detached(priority: .userInitiated) {
            let parsed = Self.parse(directory: dir)
            await MainActor.run {
                self.pages = parsed.pages
                self.symbols = parsed.symbols
                self.sdkVersion = parsed.version
                self.pagesByURL = Dictionary(parsed.pages.map { ($0.url, $0) }, uniquingKeysWith: { a, _ in a })
                self.symbolsByName = Dictionary(grouping: parsed.symbols, by: \.name)
                self.trees = Dictionary(uniqueKeysWithValues: DocCollection.allCases.map { c in
                    (c, Self.buildTree(parsed.pages.filter { $0.collection == c }))
                })
                self.downloadedAt = (try? dir.appendingPathComponent("api-index.json").resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                self.state = parsed.pages.isEmpty ? .failed("The downloaded documentation couldn't be read.") : .ready
            }
        }
    }

    nonisolated private static func parse(directory: URL) -> (pages: [DocPage], symbols: [DocSymbol], version: String) {
        var pages: [DocPage] = []
        for c in DocCollection.allCases {
            guard let text = try? String(contentsOf: directory.appendingPathComponent(c.fileName), encoding: .utf8) else { continue }
            // The guides bundle also contains the Alloy guides; keep those only in their own section.
            pages += splitPages(text, collection: c).filter { c != .guides || !$0.url.contains("/guides/alloy/") }
        }
        var symbols: [DocSymbol] = []
        var version = ""
        if let data = try? Data(contentsOf: directory.appendingPathComponent("api-index.json")),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            version = json["sdk_version"] as? String ?? ""
            for s in json["symbols"] as? [[String: Any]] ?? [] {
                guard let name = s["name"] as? String else { continue }
                symbols.append(DocSymbol(name: name, kind: s["kind"] as? String ?? "", signature: s["signature"] as? String ?? name,
                                         brief: (s["brief"] as? String ?? "").replacingOccurrences(of: "\u{a0}", with: " "),
                                         platforms: s["platforms"] as? [String] ?? [], group: s["group"] as? String ?? "",
                                         pageURL: s["url"] as? String ?? ""))
            }
        }
        return (pages, symbols, version)
    }

    /// Each page in an llms-full file starts with "# Title" followed by "Source: <url>".
    nonisolated private static func splitPages(_ text: String, collection: DocCollection) -> [DocPage] {
        let lines = text.components(separatedBy: "\n")
        var pages: [DocPage] = []
        var i = 0
        while i < lines.count {
            if lines[i].hasPrefix("# "), let srcIdx = (i + 1..<min(i + 4, lines.count)).first(where: { lines[$0].hasPrefix("Source: ") }) {
                let title = String(lines[i].dropFirst(2)).trimmingCharacters(in: .whitespaces)
                let url = String(lines[srcIdx].dropFirst(8)).trimmingCharacters(in: .whitespaces)
                var j = srcIdx + 1
                while j < lines.count {
                    if lines[j].hasPrefix("# "), (j + 1..<min(j + 4, lines.count)).contains(where: { lines[$0].hasPrefix("Source: ") }) { break }
                    j += 1
                }
                let body = lines[(srcIdx + 1)..<j].joined(separator: "\n")
                pages.append(DocPage(url: url, title: title, collection: collection, path: pathComponents(url, collection), markdown: body))
                i = j
            } else {
                i += 1
            }
        }
        return pages
    }

    nonisolated private static func pathComponents(_ url: String, _ c: DocCollection) -> [String] {
        let prefix: String = switch c {
        case .c: "/docs/c/"
        case .pkjs: "/docs/pebblekit-js/"
        case .alloy: "/guides/alloy/"
        case .guides: "/guides/"
        }
        guard let r = url.range(of: prefix) else { return [] }
        return url[r.upperBound...].split(separator: "/").map {
            $0.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
                .split(separator: " ").map { w in w.first!.uppercased() + w.dropFirst() }.joined(separator: " ")
        }
    }

    nonisolated private static func buildTree(_ pages: [DocPage]) -> [DocNode] {
        final class Box { var title: String; var page: DocPage?; var children: [String: Box] = [:]; var order: [String] = []
            init(_ t: String) { title = t } }
        let root = Box("")
        for p in pages {
            var node = root
            let path = p.path.isEmpty ? [p.title] : p.path
            for (idx, comp) in path.enumerated() {
                if node.children[comp] == nil { node.children[comp] = Box(comp); node.order.append(comp) }
                node = node.children[comp]!
                if idx == path.count - 1 { node.page = p; node.title = p.title }
            }
        }
        func convert(_ b: Box, _ prefix: String) -> [DocNode] {
            b.order.map { key in
                let child = b.children[key]!
                let id = prefix + "/" + key
                let kids = convert(child, id)
                return DocNode(id: id, title: child.title, page: child.page, children: kids.isEmpty ? nil : kids)
            }
            .sorted { ($0.children == nil ? 1 : 0, $0.title) < ($1.children == nil ? 1 : 0, $1.title) }
        }
        return convert(root, "")
    }

    // MARK: - Lookup & search

    func page(for url: String) -> DocPage? {
        if let p = pagesByURL[url] { return p }
        // Links inside the docs use the .md form, with optional #anchor.
        var u = url.components(separatedBy: "#")[0]
        if u.hasSuffix(".md") { u = String(u.dropLast(3)) + "/" }
        if !u.hasSuffix("/") { u += "/" }
        return pagesByURL[u]
    }

    func symbols(named name: String) -> [DocSymbol] { symbolsByName[name] ?? [] }

    private var docCache: [String: SymbolDoc] = [:]

    /// The full entry for a symbol: summary, each parameter's description, return value and notes,
    /// parsed from its reference page. Falls back to the index's signature and brief.
    func doc(for name: String) -> SymbolDoc? {
        if let cached = docCache[name] { return cached }
        let candidates = symbols(named: name)
        guard let sym = candidates.first(where: { $0.kind != "group" }) ?? candidates.first else { return nil }
        var doc = SymbolDoc(name: name, signature: sym.signature, summary: sym.brief, parameters: [], returns: "",
                            note: "", platforms: sym.platforms, group: sym.group)
        if let page = page(for: sym.pageURL) { Self.fill(&doc, from: page.markdown) }
        docCache[name] = doc
        return doc
    }

    /// Finds the symbol's declaration paragraph in a reference page and reads the block under it.
    private static func fill(_ doc: inout SymbolDoc, from markdown: String) {
        let lines = markdown.components(separatedBy: "\n")
        let escapedName = NSRegularExpression.escapedPattern(for: doc.name)
        guard let declRe = try? NSRegularExpression(pattern: "\\b\(escapedName)\\s*\\("),
              let anyDecl = try? NSRegularExpression(pattern: #"^(?:[A-Za-z_]\w*[\s\*]+){1,6}[A-Za-z_]\w*\(.*\)\s*$"#) else { return }
        func plain(_ s: String) -> String { MarkdownHTML.plain(s).trimmingCharacters(in: .whitespaces) }
        func isDecl(_ p: String) -> Bool {
            !p.hasSuffix(".") && !p.contains(". ") && anyDecl.firstMatch(in: p, range: NSRange(location: 0, length: (p as NSString).length)) != nil
        }
        let starts = lines.indices.filter { idx in
            let p = plain(lines[idx])
            return isDecl(p) && declRe.firstMatch(in: p, range: NSRange(location: 0, length: (p as NSString).length)) != nil
        }
        guard !starts.isEmpty else { return }
        // Some functions are listed more than once on a page; keep the most complete entry.
        var best: SymbolDoc?
        for start in starts {
            var candidate = doc
            read(&candidate, lines: lines, from: start, plain: plain, isDecl: isDecl)
            let score = candidate.parameters.count * 1000 + candidate.summary.count + candidate.returns.count
            let bestScore = best.map { $0.parameters.count * 1000 + $0.summary.count + $0.returns.count } ?? -1
            if score > bestScore { best = candidate }
        }
        if let best { doc = best }
    }

    private static func read(_ doc: inout SymbolDoc, lines: [String], from start: Int,
                             plain: (String) -> String, isDecl: (String) -> Bool) {
        doc.signature = plain(lines[start])
        var section = "summary"
        var summary: [String] = [], returns: [String] = [], note: [String] = []
        var params: [(String, String)] = []
        var pendingAppendTo: Int?
        for raw in lines[(start + 1)...] {
            let p = plain(raw)
            if raw.hasPrefix("## ") || raw.hasPrefix("# ") || isDecl(p) { break }
            if raw.hasPrefix("#") {
                let h = p.trimmingCharacters(in: CharacterSet(charactersIn: "# ")).lowercased()
                section = h.hasPrefix("param") ? "params" : h.hasPrefix("return") ? "returns" : h.hasPrefix("note") ? "note" : "other"
                continue
            }
            guard !p.isEmpty else { continue }
            switch section {
            case "summary": summary.append(p)
            case "returns": returns.append(p)
            case "note": note.append(p)
            case "params":
                // A parameter name sits alone on an indented line ("  data (out)"), its description follows.
                let words = p.split(separator: " ")
                if raw.hasPrefix(" "), let first = words.first, words.count <= 2, first.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) {
                    // "rect (in)" then "rect (out)": one parameter, both directions described.
                    let direction = words.count == 2 ? words[1].trimmingCharacters(in: CharacterSet(charactersIn: "()")) : ""
                    if let existing = params.lastIndex(where: { $0.0 == String(first) }) {
                        params[existing].1 += direction.isEmpty ? " " : " \(direction.capitalized): "
                        pendingAppendTo = existing
                    } else {
                        params.append((String(first), direction.isEmpty ? "" : "\(direction.capitalized): "))
                        pendingAppendTo = params.count - 1
                    }
                } else if let target = pendingAppendTo {
                    let current = params[target].1
                    params[target].1 += (current.isEmpty || current.hasSuffix(" ") ? "" : " ") + p
                } else if !params.isEmpty {
                    params[params.count - 1].1 += (params[params.count - 1].1.isEmpty ? "" : " ") + p
                }
            default: break
            }
        }
        if !summary.isEmpty { doc.summary = summary.joined(separator: " ") }
        doc.returns = returns.joined(separator: " ")
        doc.note = note.joined(separator: " ")
        doc.parameters = params.map { (name: $0.0, text: $0.1) }
    }

    struct SearchResults {
        var symbols: [DocSymbol] = []
        var pages: [DocPage] = []
        var textHits: [(page: DocPage, snippet: String)] = []
    }

    func search(_ query: String) -> SearchResults {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return SearchResults() }
        var r = SearchResults()
        r.symbols = symbols
            .filter { $0.kind != "group" && $0.name.lowercased().contains(q) }
            .sorted { a, b in
                let ap = a.name.lowercased().hasPrefix(q), bp = b.name.lowercased().hasPrefix(q)
                if ap != bp { return ap }
                if (a.name.lowercased() == q) != (b.name.lowercased() == q) { return a.name.lowercased() == q }
                return a.name.count < b.name.count
            }
            .prefix(40).map { $0 }
        r.pages = pages.filter { $0.title.lowercased().contains(q) }.prefix(15).map { $0 }
        var hits: [(DocPage, String)] = []
        for p in pages where !r.pages.contains(p) {
            guard let range = p.markdown.range(of: q, options: .caseInsensitive) else { continue }
            let start = p.markdown.index(range.lowerBound, offsetBy: -60, limitedBy: p.markdown.startIndex) ?? p.markdown.startIndex
            let end = p.markdown.index(range.upperBound, offsetBy: 90, limitedBy: p.markdown.endIndex) ?? p.markdown.endIndex
            let snippet = p.markdown[start..<end].replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\\_", with: "_").replacingOccurrences(of: "\\*", with: "*")
            hits.append((p, "…" + snippet.trimmingCharacters(in: .whitespaces) + "…"))
            if hits.count >= 25 { break }
        }
        r.textHits = hits
        return r
    }
}
