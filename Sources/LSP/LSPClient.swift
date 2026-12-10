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
        process.onExit = { [weak self] _ in self?.onExit?() }
        try process.start()
    }

    func stop() { process.terminate() }

    func request(_ method: String, _ params: [String: Any], completion: @escaping (Any?) -> Void) {
        let id = nextID
        nextID += 1
        pending[id] = completion
        send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
    }

    func request(_ method: String, _ params: [String: Any]) async -> Any? {
        await withCheckedContinuation { cont in
            request(method, params) { cont.resume(returning: $0) }
        }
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
