import Foundation

struct CompletionItem: Identifiable, Hashable {
    enum Kind: String { case function = "f", type = "T", variable = "V", field = "P", macro = "#", constant = "K", keyword = "k", enumMember = "E", snippet = "S", word = "w" }
    /// An LSP position: 0-based line, UTF-16 character.
    struct Position: Hashable { var line: Int; var character: Int }
    let id = UUID()
    var label: String          // name plus signature, for the footer
    var insertText: String     // what's inserted
    var filterText: String     // the bare name: matched against what's typed, shown in the list
    var detail: String         // return type / signature hint
    var kind: Kind
    /// Where the server's edit starts when it also rewrites text before the name (clangd turns "." into "->").
    var editStart: Position?
    var isCallable: Bool { kind == .function }
    var takesNoArguments: Bool { label.hasSuffix("()") || detail.hasPrefix("()") }

    init(label: String, insertText: String, filterText: String? = nil, detail: String, kind: Kind, editStart: Position? = nil) {
        self.label = label
        self.insertText = insertText
        self.filterText = filterText ?? insertText
        self.detail = detail
        self.kind = kind
        self.editStart = editStart
    }
}

/// Parameter hints for the call around the caret (LSP signatureHelp).
struct SignatureHelp: Equatable {
    struct Signature: Equatable {
        var label: String              // "text_layer_set_text(TextLayer *text_layer, const char *text) -> void"
        var parameters: [NSRange]      // where each parameter sits inside `label` (UTF-16)
        var documentation: String
        /// The function's name (text before the first "(").
        var name: String { String(label.prefix { $0 != "(" }).trimmingCharacters(in: .whitespaces) }
        func parameterText(_ i: Int) -> String? {
            guard parameters.indices.contains(i), NSMaxRange(parameters[i]) <= (label as NSString).length else { return nil }
            return (label as NSString).substring(with: parameters[i])
        }
    }
    var signatures: [Signature]
    var activeSignature: Int
    var activeParameter: Int
    var current: Signature? { signatures.indices.contains(activeSignature) ? signatures[activeSignature] : signatures.first }
}

/// Talks to clangd for C/H files: completion, diagnostics, go-to-definition.
@MainActor
final class ClangdService {
    private var client: LSPClient?
    private var root: URL?
    private var versions: [URL: Int] = [:]
    /// The latest text of every file, so a restarted clangd can be given them again.
    private var texts: [URL: String] = [:]
    /// Set while clangd is being (re)started, so a completion request waits for it instead of coming back empty.
    private var starting = false
    /// Bumped by every start and stop: a start that has been superseded stands down.
    private var launches = 0
    private var crashes: [Date] = []
    /// The document version each file's latest diagnostics describe (clangd echoes it back).
    private var diagnosedVersions: [URL: Int] = [:]
    private var ready = false
    private var queued: [() -> Void] = []

    var onDiagnostics: ((URL, [Diagnostic]) -> Void)?

    static func handles(_ url: URL) -> Bool { ["c", "h"].contains(url.pathExtension.lowercased()) }

    /// One spelling per file: clangd reports real paths (/private/tmp/…) while the app may hold a
    /// symlinked one (/tmp/…), and comparing them as-is meant live preview waited forever.
    static func key(_ url: URL) -> URL { url.resolvingSymlinksInPath().standardizedFileURL }

    func start(projectRoot: URL, platform: String) async {
        stop()
        root = projectRoot
        starting = true
        let launch = launches
        // compile_commands.json gives clangd the Pebble SDK include paths and defines.
        if let pebble = Toolchain.shared.pebble {
            await ProcessRunner.run(pebble, ["compile-commands", "--platform", platform], cwd: projectRoot)
            guard launch == launches else { return }
            Self.relaxForClang(projectRoot.appendingPathComponent("compile_commands.json"))
        }
        await self.launch(in: projectRoot, launch)
    }

    /// Runs clangd and hands it every file it should have.
    private func launch(in projectRoot: URL, _ launch: Int) async {
        var args = ["clangd", "--enable-config=false", "--log=error", "--header-insertion=never", "--completion-style=detailed",
                    "--function-arg-placeholders=0", "--background-index=false", "--limit-results=200"]
        if let gcc = Toolchain.shared.armBin?.appendingPathComponent("arm-none-eabi-*").path {
            args.append("--query-driver=\(gcc)")
        }
        let client = LSPClient(executable: URL(fileURLWithPath: "/usr/bin/xcrun"), arguments: args, cwd: projectRoot)
        client.onNotification = { [weak self] method, params in self?.handle(method, params) }
        client.onExit = { [weak self, weak client] in
            if let self, let client { self.serverExited(client) }
        }
        do { try client.start() } catch { starting = false; return }
        self.client = client
        let params: [String: Any] = [
            "processId": ProcessInfo.processInfo.processIdentifier,
            "rootUri": projectRoot.absoluteString,
            "capabilities": [
                "textDocument": [
                    "completion": [
                        "completionItem": ["snippetSupport": false],
                        "completionItemKind": ["valueSet": Array(1...25)],
                        // Lets clangd turn "." on a pointer into "->" (and "->" on a struct into ".") as it completes.
                        "editsNearCursor": true,
                    ] as [String: Any],
                    "signatureHelp": [
                        "signatureInformation": [
                            "documentationFormat": ["plaintext"],
                            "parameterInformation": ["labelOffsetSupport": true],
                            "activeParameterSupport": true,
                        ] as [String: Any],
                    ],
                    "publishDiagnostics": ["relatedInformation": false, "versionSupport": true],
                    "synchronization": ["didSave": true],
                ],
            ],
        ]
        _ = await client.request("initialize", params)
        guard launch == launches, self.client === client else { client.stop(); return }
        client.notify("initialized", [:])
        ready = true
        starting = false
        queued.forEach { $0() }
        queued.removeAll()
        // After a restart, clangd has none of the files it had: give them back.
        for (url, text) in texts where versions[url] == nil {
            versions[url] = 1
            client.notify("textDocument/didOpen", ["textDocument": [
                "uri": url.absoluteString, "languageId": "c", "version": 1, "text": text]])
        }
    }

    /// clangd quit on its own (it crashed): start it again with the open files, unless it keeps crashing.
    private func serverExited(_ exited: LSPClient) {
        guard exited === client, let root else { return }
        client = nil
        ready = false
        versions.removeAll()
        diagnosedVersions.removeAll()
        crashes = crashes.filter { $0.timeIntervalSinceNow > -60 } + [Date()]
        starting = crashes.count <= 3
        guard starting else { return }
        let launch = launches
        Task { await self.launch(in: root, launch) }
    }

    /// clangd's process, while it runs.
    var serverProcessIdentifier: Int32? { ready ? client?.processIdentifier : nil }

    /// The Pebble build runs GCC with -Werror; clang reports GCC-isms in the SDK headers (binary literals,
    /// empty variadic args) as C23 extensions, which -Werror turns into errors the real build never has.
    static func relaxForClang(_ url: URL) {
        guard let data = try? Data(contentsOf: url),
              var entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
        let extra = ["-Wno-c23-extensions", "-Wno-gnu-binary-literal", "-Wno-gnu-zero-variadic-macro-arguments",
                     "-Wno-unknown-warning-option", "-Wno-unused-parameter"]
        for i in entries.indices {
            if var args = entries[i]["arguments"] as? [String] {
                args.removeAll { $0 == "-Werror" }
                if !args.contains(extra[0]) { args.insert(contentsOf: extra, at: min(1, args.count)) }
                entries[i]["arguments"] = args
            } else if let cmd = entries[i]["command"] as? String {
                entries[i]["command"] = cmd.replacingOccurrences(of: " -Werror", with: "") + " " + extra.joined(separator: " ")
            }
        }
        if let out = try? JSONSerialization.data(withJSONObject: entries, options: [.prettyPrinted]) { try? out.write(to: url) }
    }

    func stop() {
        launches += 1
        let old = client
        client = nil   // first, so its exit isn't taken for a crash
        old?.stop()
        ready = false
        starting = false
        versions.removeAll()
        texts.removeAll()
        diagnosedVersions.removeAll()
        queued.removeAll()
    }

    /// Work for clangd runs now, or once it's up. Without one starting it's dropped: `texts` keeps every
    /// file's latest text for the next launch, and nothing piles up meanwhile.
    private func whenReady(_ work: @escaping () -> Void) {
        if ready { work() } else if starting { queued.append(work) }
    }

    func open(_ url: URL, text: String) {
        guard Self.handles(url) else { return }
        if texts[url] == nil { texts[url] = text }
        whenReady { [weak self] in
            guard let self, let client, versions[url] == nil else { return }
            versions[url] = 1
            client.notify("textDocument/didOpen", ["textDocument": [
                "uri": url.absoluteString, "languageId": "c", "version": 1, "text": text]])
        }
    }

    func change(_ url: URL, text: String) {
        guard Self.handles(url) else { return }
        texts[url] = text
        whenReady { [weak self] in
            guard let self, let client else { return }
            guard let v = versions[url] else { open(url, text: text); return }
            versions[url] = v + 1
            client.notify("textDocument/didChange", [
                "textDocument": ["uri": url.absoluteString, "version": v + 1],
                "contentChanges": [["text": text]]])
        }
    }

    /// True once clangd has published diagnostics for the latest text of every given file.
    func isCurrent(_ urls: [URL]) -> Bool {
        guard ready else { return true }
        return urls.filter(Self.handles).allSatisfy { url in
            guard let sent = versions[url] else { return true }
            return (diagnosedVersions[Self.key(url)] ?? 0) >= sent
        }
    }

    /// Sends the latest text again under a new version, for files clangd hasn't reported on since
    /// their last edit: it then checks them and publishes, so stale errors don't linger.
    func resyncStale(_ urls: [URL]) {
        guard ready else { return }
        for url in urls.filter(Self.handles) {
            guard let sent = versions[url], (diagnosedVersions[Self.key(url)] ?? 0) < sent, let text = texts[url] else { continue }
            change(url, text: text)
        }
    }

    /// For the automation's timing log: each file's sent and diagnosed version.
    func staleness(_ urls: [URL]) -> String {
        urls.filter(Self.handles).map { u in
            "\(u.path) sent=\(versions[u].map(String.init) ?? "-") seen=\(diagnosedVersions[Self.key(u)].map(String.init) ?? "-")"
        }.joined(separator: "; ") + " | known: " + diagnosedVersions.keys.map(\.path).joined(separator: ",")
    }

    /// Waits (up to `timeout`) for clangd to catch up with the latest edits.
    func waitUntilCurrent(_ urls: [URL], timeout: TimeInterval = 2) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !isCurrent(urls), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// `text` is the editor's current text: clangd completes against its own copy, so that copy is
    /// brought up to date (or the file opened) first if it differs. Cancelling the task cancels the request.
    func completions(_ url: URL, text: String? = nil, line: Int, character: Int) async -> [CompletionItem] {
        guard Self.handles(url) else { return [] }
        // Starting, or restarting after a crash: wait for clangd rather than coming back empty.
        let deadline = Date().addingTimeInterval(20)
        while starting, !ready, !Task.isCancelled, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard ready, let client, !Task.isCancelled else { return [] }
        if let text, versions[url] == nil || texts[url] != text { change(url, text: text) }
        let result = await client.request("textDocument/completion", [
            "textDocument": ["uri": url.absoluteString],
            "position": ["line": line, "character": character]])
        let items: [[String: Any]]
        if let dict = result as? [String: Any] { items = dict["items"] as? [[String: Any]] ?? [] }
        else { items = result as? [[String: Any]] ?? [] }
        var seen = Set<String>()
        // clangd sends them best first (locals and parameters lead); the order is kept.
        return items.compactMap { item in
            let label = (item["label"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            let edit = item["textEdit"] as? [String: Any]
            let insert = edit?["newText"] as? String ?? item["insertText"] as? String ?? item["filterText"] as? String ?? label
            // A typedef and the struct tag it names ("TextLayer") would be two identical rows.
            guard seen.insert(insert).inserted else { return nil }
            let start = (edit?["range"] as? [String: Any])?["start"] as? [String: Any]
            var editStart: CompletionItem.Position?
            if let l = start?["line"] as? Int, let c = start?["character"] as? Int { editStart = .init(line: l, character: c) }
            let kind: CompletionItem.Kind = switch item["kind"] as? Int ?? 0 {
            case 1, 21: .macro   // clangd's object-like macros (Constant; Text for clients without the full kind set)
            case 2, 3, 4: .function   // function-like macros too
            case 5, 10: .field
            case 6: .variable
            case 7, 8, 9, 13, 22, 25: .type
            case 20: .enumMember
            case 14: .keyword
            case 12: .constant
            case 15: .snippet
            default: .variable
            }
            return CompletionItem(label: label, insertText: insert, filterText: item["filterText"] as? String,
                                  detail: item["detail"] as? String ?? "", kind: kind, editStart: editStart)
        }
    }

    /// Parameter hints at a position inside a call's parentheses; nil when the caret isn't in a call.
    func signatureHelp(_ url: URL, text: String? = nil, line: Int, character: Int) async -> SignatureHelp? {
        guard Self.handles(url), ready, let client, !Task.isCancelled else { return nil }
        if let text, versions[url] == nil || texts[url] != text { change(url, text: text) }
        let result = await client.request("textDocument/signatureHelp", [
            "textDocument": ["uri": url.absoluteString],
            "position": ["line": line, "character": character]])
        guard let dict = result as? [String: Any], let sigs = dict["signatures"] as? [[String: Any]], !sigs.isEmpty else { return nil }
        let signatures: [SignatureHelp.Signature] = sigs.map { sig in
            let label = sig["label"] as? String ?? ""
            let ns = label as NSString
            var cursor = 0
            let params: [NSRange] = (sig["parameters"] as? [[String: Any]] ?? []).compactMap { p in
                if let offs = p["label"] as? [Int], offs.count == 2 { return NSRange(location: offs[0], length: offs[1] - offs[0]) }
                if let text = p["label"] as? String {
                    let r = ns.range(of: text, options: [], range: NSRange(location: cursor, length: ns.length - cursor))
                    if r.location != NSNotFound { cursor = NSMaxRange(r); return r }
                }
                return nil
            }
            let doc = (sig["documentation"] as? String) ?? ((sig["documentation"] as? [String: Any])?["value"] as? String) ?? ""
            return .init(label: label, parameters: params, documentation: doc)
        }
        let active = dict["activeSignature"] as? Int ?? 0
        let activeParam = (sigs.indices.contains(active) ? sigs[active]["activeParameter"] as? Int : nil)
            ?? dict["activeParameter"] as? Int ?? 0
        return SignatureHelp(signatures: signatures, activeSignature: active, activeParameter: activeParam)
    }

    func definition(_ url: URL, line: Int, character: Int) async -> (URL, Int)? {
        guard Self.handles(url), ready, let client else { return nil }
        let result = await client.request("textDocument/definition", [
            "textDocument": ["uri": url.absoluteString],
            "position": ["line": line, "character": character]])
        let loc = (result as? [[String: Any]])?.first ?? result as? [String: Any]
        guard let loc, let uri = loc["uri"] as? String, let target = URL(string: uri),
              let range = loc["range"] as? [String: Any], let start = range["start"] as? [String: Any],
              let l = start["line"] as? Int else { return nil }
        return (target, l + 1)
    }

    private func handle(_ method: String, _ params: [String: Any]) {
        guard method == "textDocument/publishDiagnostics",
              let uri = params["uri"] as? String, let url = URL(string: uri) else { return }
        if let v = params["version"] as? Int {
            let key = Self.key(url)
            // Ignore results for text that has since changed; a newer publish is on its way.
            if let latest = versions.first(where: { Self.key($0.key) == key })?.value, v < latest { return }
            diagnosedVersions[key] = v
        }
        let raw = params["diagnostics"] as? [[String: Any]] ?? []
        let diags: [Diagnostic] = raw.compactMap { d in
            let message = d["message"] as? String ?? ""
            let severity = d["severity"] as? Int ?? 1
            // Pebble's build disables these; clangd reports them anyway.
            if message.hasPrefix("Unused parameter") || severity >= 3 { return nil }
            guard let range = d["range"] as? [String: Any], let start = range["start"] as? [String: Any],
                  let line = start["line"] as? Int, let ch = start["character"] as? Int else { return nil }
            return Diagnostic(file: url.standardizedFileURL, line: line + 1, column: ch + 1,
                              severity: severity == 1 ? .error : .warning,
                              message: message.components(separatedBy: "\n").first ?? message, source: .live)
        }
        onDiagnostics?(url.standardizedFileURL, diags)
    }
}
