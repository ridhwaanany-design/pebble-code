import Foundation

/// Minimal JSON-RPC 2.0 client for a language server over stdio (Content-Length framing).
@MainActor
final class LSPClient {
    private let process: Subprocess
    private var buffer = Data()
    private var nextID = 1
    private var pending: [Int: (Any?) -> Void] = [:]
    var onNotification: ((String, [String: Any]) -> Void)?
    var onExit: (() -> Void)?

    init(executable: URL, arguments: [String], cwd: URL) {
        process = Subprocess(executable, arguments, cwd: cwd)
    }

    func start() throws {
        process.onStdout = { [weak self] data in self?.receive(data) }
        process.onStderr = { _ in }
        process.onExit = { [weak self] _ in
            self?.failPending()
            self?.onExit?()
        }
        try process.start()
        // A write that races the server's exit must fail with EPIPE, not kill the app with SIGPIPE.
        if let stdin = process.process.standardInput as? Pipe {
            _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        }
    }

    var processIdentifier: Int32 { process.process.processIdentifier }

    func stop() {
        failPending()
        process.terminate()
    }

    /// Answers every outstanding request with nil: the server is gone and never will.
    private func failPending() {
        let waiting = pending
        pending.removeAll()
        waiting.values.forEach { $0(nil) }
    }

    func request(_ method: String, _ params: [String: Any], completion: @escaping (Any?) -> Void) {
        let id = nextID
        nextID += 1
        pending[id] = completion
        send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
    }

    /// Cancelling the calling task answers nil at once and tells the server to drop the request.
    func request(_ method: String, _ params: [String: Any]) async -> Any? {
        let id = nextID
        nextID += 1
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                guard !Task.isCancelled else { cont.resume(returning: nil); return }
                pending[id] = { cont.resume(returning: $0) }
                send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
            }
        } onCancel: { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.cancel(id) } }
        }
    }

    private func cancel(_ id: Int) {
        guard let reply = pending.removeValue(forKey: id) else { return }
        reply(nil)
        notify("$/cancelRequest", ["id": id])
    }

    func notify(_ method: String, _ params: [String: Any]) {
        send(["jsonrpc": "2.0", "method": method, "params": params])
    }

    private func send(_ message: [String: Any]) {
        guard let body = try? JSONSerialization.data(withJSONObject: message) else { return }
        var packet = "Content-Length: \(body.count)\r\n\r\n".data(using: .utf8)!
        packet.append(body)
        process.write(packet)
    }

    private func receive(_ data: Data) {
        buffer.append(data)
        while true {
            guard let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else { return }
            let header = String(data: buffer[buffer.startIndex..<headerEnd.lowerBound], encoding: .utf8) ?? ""
            var length = 0
            for line in header.split(separator: "\r\n") where line.lowercased().hasPrefix("content-length") {
                length = Int(line.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) ?? 0
            }
            let bodyStart = headerEnd.upperBound
            guard buffer.count - (bodyStart - buffer.startIndex) >= length else { return }
            let body = buffer[bodyStart..<(bodyStart + length)]
            buffer = Data(buffer[(bodyStart + length)...])
            guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { continue }
            dispatch(json)
        }
    }

    private func dispatch(_ json: [String: Any]) {
        if let id = json["id"] as? Int, json["method"] == nil {
            pending.removeValue(forKey: id)?(json["result"])
        } else if let method = json["method"] as? String {
            if let id = json["id"] {
                // Server -> client request (e.g. workspace/configuration): answer with null.
                send(["jsonrpc": "2.0", "id": id, "result": NSNull()])
            } else {
                onNotification?(method, json["params"] as? [String: Any] ?? [:])
            }
        }
    }
}
