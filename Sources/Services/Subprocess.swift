import Foundation

/// A child process with streamed stdout/stderr. All callbacks arrive on the main actor,
/// and `onExit` is only called after every byte of output has been delivered.
@MainActor
final class Subprocess {
    let process = Process()
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()

    var onStdout: ((Data) -> Void)?
    var onStderr: ((Data) -> Void)?
    var onExit: ((Int32) -> Void)?

    private var stdoutDone = false
    private var stderrDone = false
    private var exited = false
    private(set) var isRunning = false

    init(_ executable: URL, _ arguments: [String], cwd: URL? = nil,
         environment: [String: String] = Toolchain.shared.environment) {
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        if let cwd { process.currentDirectoryURL = cwd }
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
    }

    func start() throws {
        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.received(data, isStderr: false) } }
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.received(data, isStderr: true) } }
        }
        process.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.exited = true
                    self?.finishIfDone()
                }
            }
        }
        try process.run()
        isRunning = true
    }

    private func received(_ data: Data, isStderr: Bool) {
        if data.isEmpty {
            if isStderr {
                stderrPipe.fileHandleForReading.readabilityHandler = nil
                stderrDone = true
            } else {
                stdoutPipe.fileHandleForReading.readabilityHandler = nil
                stdoutDone = true
            }
            finishIfDone()
            return
        }
        if isStderr { onStderr?(data) } else { onStdout?(data) }
    }

    private func finishIfDone() {
        guard exited, stdoutDone, stderrDone, isRunning else { return }
        isRunning = false
        onExit?(process.terminationStatus)
        onExit = nil
    }

    func write(_ string: String) {
        guard isRunning, let data = string.data(using: .utf8) else { return }
        try? stdinPipe.fileHandleForWriting.write(contentsOf: data)
    }

    func write(_ data: Data) {
        guard isRunning else { return }
        try? stdinPipe.fileHandleForWriting.write(contentsOf: data)
    }

    func interrupt() { if process.isRunning { process.interrupt() } }
    func terminate() { if process.isRunning { process.terminate() } }
}

/// Splits a byte stream into lines.
struct LineSplitter {
    private var buffer = Data()

    mutating func feed(_ data: Data) -> [String] {
        buffer.append(data)
        var lines: [String] = []
        while let idx = buffer.firstIndex(of: 0x0A) {
            let lineData = Data(buffer[buffer.startIndex..<idx])
            buffer.removeSubrange(buffer.startIndex...idx)
            guard var line = String(data: lineData, encoding: .utf8) ?? String(data: lineData, encoding: .isoLatin1)
            else { continue }
            // Progress bars redraw with \r: keep only what was drawn last.
            if line.hasSuffix("\r") { line.removeLast() }
            if let lastCR = line.lastIndex(of: "\r") { line = String(line[line.index(after: lastCR)...]) }
            lines.append(line)
        }
        return lines
    }

    mutating func flush() -> String? {
        defer { buffer.removeAll() }
        guard !buffer.isEmpty else { return nil }
        return String(data: buffer, encoding: .utf8)
    }
}

enum ProcessRunner {
    /// Runs a command to completion, streaming each output line (stdout and stderr merged).
    @MainActor
    @discardableResult
    static func run(_ executable: URL, _ arguments: [String], cwd: URL? = nil,
                    onLine: ((String) -> Void)? = nil) async -> (status: Int32, output: String) {
        await withCheckedContinuation { continuation in
            let proc = Subprocess(executable, arguments, cwd: cwd)
            var out = LineSplitter(), err = LineSplitter()
            var all: [String] = []
            proc.onStdout = { data in
                for line in out.feed(data) { all.append(line); onLine?(line) }
            }
            proc.onStderr = { data in
                for line in err.feed(data) { all.append(line); onLine?(line) }
            }
            proc.onExit = { status in
                for rest in [out.flush(), err.flush()].compactMap({ $0 }) { all.append(rest); onLine?(rest) }
                _ = proc  // keep alive until exit
                continuation.resume(returning: (status, all.joined(separator: "\n")))
            }
            do { try proc.start() } catch {
                continuation.resume(returning: (-1, "Failed to launch \(executable.path): \(error.localizedDescription)"))
            }
        }
    }
}
