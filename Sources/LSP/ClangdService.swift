import Foundation

struct CompletionItem: Identifiable, Hashable {
    enum Kind: String { case function = "f", type = "T", variable = "V", field = "P", macro = "#", constant = "K", keyword = "k", enumMember = "E", snippet = "S", word = "w" }
    let id = UUID()
    var label: String          // what's shown
    var insertText: String     // what's inserted
    var detail: String         // return type / signature hint
    var kind: Kind
    var isCallable: Bool { kind == .function }
}

/// Talks to clangd for C/H files: completion, diagnostics, go-to-definition.
@MainActor
final class ClangdService {
    private var client: LSPClient?
    private var root: URL?
    private var versions: [URL: Int] = [:]
    private var ready = false
    private var queued: [() -> Void] = []

    var onDiagnostics: ((URL, [Diagnostic]) -> Void)?

    static func handles(_ url: URL) -> Bool { ["c", "h"].contains(url.pathExtension.lowercased()) }

    func start(projectRoot: URL, platform: String) async {
        stop()
        root = projectRoot
        // compile_commands.json gives clangd the Pebble SDK include paths and defines.
        if let pebble = Toolchain.shared.pebble {
            await ProcessRunner.run(pebble, ["compile-commands", "--platform", platform], cwd: projectRoot)
            Self.relaxForClang(projectRoot.appendingPathComponent("compile_commands.json"))
        }
        var args = ["clangd", "--enable-config=false", "--log=error", "--header-insertion=never", "--completion-style=detailed",
                    "--function-arg-placeholders=0", "--background-index=false", "--limit-results=200"]
        if let gcc = Toolchain.shared.armBin?.appendingPathComponent("arm-none-eabi-*").path {
            args.append("--query-driver=\(gcc)")
        }
        let client = LSPClient(executable: URL(fileURLWithPath: "/usr/bin/xcrun"), arguments: args, cwd: projectRoot)
        client.onNotification = { [weak self] method, params in self?.handle(method, params) }
        do { try client.start() } catch { return }
        self.client = client
        let params: [String: Any] = [
            "processId": ProcessInfo.processInfo.processIdentifier,
            "rootUri": projectRoot.absoluteString,
            "capabilities": [
                "textDocument": [
                    "completion": ["completionItem": ["snippetSupport": false]],
                    "publishDiagnostics": ["relatedInformation": false],
                    "synchronization": ["didSave": true],
                ],
            ],
        ]
        _ = await client.request("initialize", params)
        client.notify("initialized", [:])
        ready = true
        queued.forEach { $0() }
        queued.removeAll()
    }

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
        client?.stop()
        client = nil
        ready = false
        versions.removeAll()
        queued.removeAll()
    }

    private func whenReady(_ work: @escaping () -> Void) {
        if ready { work() } else { queued.append(work) }
    }

    func open(_ url: URL, text: String) {
        guard Self.handles(url) else { return }
        whenReady { [weak self] in
            guard let self, let client, versions[url] == nil else { return }
            versions[url] = 1
            client.notify("textDocument/didOpen", ["textDocument": [
                "uri": url.absoluteString, "languageId": "c", "version": 1, "text": text]])
        }
    }

    func change(_ url: URL, text: String) {
        guard Self.handles(url) else { return }
        whenReady { [weak self] in
            guard let self, let client else { return }
            guard let v = versions[url] else { open(url, text: text); return }
            versions[url] = v + 1
            client.notify("textDocument/didChange", [
                "textDocument": ["uri": url.absoluteString, "version": v + 1],
                "contentChanges": [["text": text]]])
        }
    }

    func completions(_ url: URL, line: Int, character: Int) async -> [CompletionItem] {
        guard Self.handles(url), ready, let client else { return [] }
        let result = await client.request("textDocument/completion", [
            "textDocument": ["uri": url.absoluteString],
            "position": ["line": line, "character": character]])
        let items: [[String: Any]]
        if let dict = result as? [String: Any] { items = dict["items"] as? [[String: Any]] ?? [] }
        else { items = result as? [[String: Any]] ?? [] }
        return items.compactMap { item in
            let label = (item["label"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            let edit = (item["textEdit"] as? [String: Any])?["newText"] as? String
            let insert = edit ?? item["insertText"] as? String ?? item["filterText"] as? String ?? label
            let kind: CompletionItem.Kind = switch item["kind"] as? Int ?? 0 {
            case 2, 3, 4: .function
            case 5, 10: .field
            case 6: .variable
            case 7, 22, 25: .type
            case 13, 20: .enumMember
            case 14: .keyword
            case 21: .constant
            case 15: .snippet
            default: label.uppercased() == label ? .macro : .variable
            }
            return CompletionItem(label: label, insertText: insert,
                                  detail: item["detail"] as? String ?? "", kind: kind)
        }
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
