import Foundation
import Combine

struct SourceLocation: Hashable {
    var file: URL
    var line: Int
}

struct StackFrame: Identifiable, Hashable {
    var id: Int { level }
    var level: Int
    var function: String
    var file: URL?
    var line: Int?
    var address: String
    var isApp: Bool
}

@MainActor
final class VariableNode: ObservableObject, Identifiable {
    enum Kind { case argument, local, watch }
    let id: String          // gdb varobj name
    let name: String
    let kind: Kind
    @Published var type: String
    @Published var value: String
    @Published var changed: Bool
    let childCount: Int
    @Published var children: [VariableNode]?
    @Published var isExpanded = false

    init(id: String, name: String, kind: Kind, type: String, value: String, changed: Bool, childCount: Int) {
        self.id = id; self.name = name; self.kind = kind; self.type = type
        self.value = value; self.changed = changed; self.childCount = childCount
    }
}

enum ConsoleSource: String { case app = "C", watchJS = "Watch JS", phoneJS = "Phone JS", system = "System", build = "Build", gdb = "GDB", ide = "IDE" }

/// Drives arm-none-eabi-gdb over GDB/MI against the emulator's gdbstub.
@MainActor
final class GDBSession: ObservableObject {
    enum State: Equatable { case detached, attaching, running, paused }

    @Published private(set) var state: State = .detached
    @Published private(set) var frames: [StackFrame] = []
    @Published private(set) var selectedFrame: Int = 0
    @Published private(set) var variables: [VariableNode] = []
    @Published private(set) var watchNodes: [VariableNode] = []
    @Published var watchExpressions: [String] = []
    @Published private(set) var stopReason: String = ""
    @Published private(set) var crashed = false
    @Published private(set) var location: SourceLocation?

    var onConsole: ((String, ConsoleSource) -> Void)?

    private var proc: Subprocess?
    private var splitter = LineSplitter()
    private var nextToken = 1
    private var pending: [Int: (MIRecord) -> Void] = [:]
    private var internalStopWaiters: [() -> Void] = []
    private var bpNumbers: [SourceLocation: Int] = [:]
    private var crashBreakpoint: Int?
    private var projectRoot: URL?
    private var appElf: URL?
    private var previousValues: [String: String] = [:]
    private var varRoots: [String] = []
    /// Tokens of commands the user typed; only their errors are shown in the console.
    private var consoleTokens: Set<Int> = []

    var isAttached: Bool { state != .detached }

    // MARK: - Lifecycle

    func attach(projectRoot: URL, appElf: URL, platform: String, breakpoints: [SourceLocation]) async -> String? {
        guard state == .detached else { return nil }
        let tc = Toolchain.shared
        guard let gdb = tc.gdb, let fw = tc.firmwareElf(platform: platform),
              FileManager.default.fileExists(atPath: fw.path) else { return "The SDK has no debug firmware for \(platform)." }
        guard let ports = tc.emulatorPorts(platform: platform) else { return "The emulator isn't running." }
        self.projectRoot = projectRoot.canonical
        self.appElf = appElf
        state = .attaching

        let p = Subprocess(gdb, ["-q", "-nx", "--interpreter=mi3", fw.path], cwd: projectRoot)
        p.onStdout = { [weak self] data in self?.receive(data) }
        p.onStderr = { [weak self] data in
            if let s = String(data: data, encoding: .utf8) { self?.onConsole?(s, .gdb) }
        }
        p.onExit = { [weak self] _ in self?.didExit() }
        do { try p.start() } catch { state = .detached; return "Couldn't start gdb: \(error.localizedDescription)" }
        proc = p

        // The target halts when gdb connects; treat that stop as internal.
        _ = await send("-gdb-set mi-async on")
        _ = await send("-gdb-set charset US-ASCII")
        _ = await send("-gdb-set confirm off")
        _ = await send("-gdb-set pagination off")
        _ = await send("-gdb-set print elements 64")
        let connectStop = waitForInternalStop()
        let connected = await send("-target-select remote :\(ports.gdb)")
        guard connected.className == "connected" else {
            detachNow()
            return "gdb couldn't connect: \(connected["msg"]?.string ?? "unknown error")"
        }
        await connectStop.wait()
        guard await loadAppSymbols() else { detachNow(); return "Couldn't load the app's symbols." }
        let crash = await send("-break-insert app_crashed")
        crashBreakpoint = crash["bkpt"]?["number"]?.int
        for bp in breakpoints { await insertBreakpoint(bp) }
        _ = await send("-exec-continue")
        state = .running
        onConsole?("Debugger attached.\n", .ide)
        return nil
    }

    func detach() async {
        guard proc != nil else { return }
        if state == .running || state == .paused {
            _ = await send("-target-detach")
        }
        detachNow()
    }

    private func detachNow() {
        proc?.write("-gdb-exit\n")
        let p = proc
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { p?.terminate() }
        proc = nil
        didExit()
    }

    private func didExit() {
        guard state != .detached || proc != nil else { return }
        proc = nil
        state = .detached
        frames = []; variables = []; watchNodes = []
        location = nil; stopReason = ""; crashed = false
        bpNumbers = [:]; pending = [:]; varRoots = []
        internalStopWaiters.forEach { $0() }
        internalStopWaiters = []
    }

    /// Reloads app symbols after a reinstall so breakpoints track the new binary.
    func reloadSymbols(appElf: URL, breakpoints: [SourceLocation]) async {
        guard isAttached else { return }
        self.appElf = appElf
        await withTargetStopped {
            for (_, n) in bpNumbers { _ = await send("-break-delete \(n)") }
            bpNumbers = [:]
            _ = await send("-interpreter-exec console \(MIParser.quote("remove-symbol-file \(appElf.path)"))")
            _ = await loadAppSymbols()
            for bp in breakpoints { await insertBreakpoint(bp) }
        }
    }

    private func loadAppSymbols() async -> Bool {
        guard let appElf, let objdump = Toolchain.shared.objdump else { return false }
        let (status, output) = await ProcessRunner.run(objdump, ["--headers", "--wide", appElf.path])
        guard status == 0 else { return false }
        var offsets: [(String, Int)] = []
        for line in output.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 7, omittingEmptySubsequences: true)
            guard parts.count == 8, Int(parts[0]) != nil, parts[7].contains("ALLOC"),
                  let vma = Int(parts[3], radix: 16) else { continue }
            offsets.append((String(parts[1]), vma))
        }
        guard let text = offsets.first(where: { $0.0 == ".text" }) else { return false }
        let base = "*(void**)&g_app_load_address"
        var cmd = "add-symbol-file \"\(appElf.path)\" \(base)+\(String(format: "0x%x", text.1))"
        for (name, off) in offsets where name != ".text" {
            cmd += " -s \(name) \(base)+\(String(format: "0x%x", off))"
        }
        let r = await send(cmd)
        return r.className == "done"
    }

    // MARK: - Execution control

    func resume() { guard state == .paused else { return }; clearStop(); Task { _ = await send("-exec-continue") } }
    func pause() { guard state == .running else { return }; Task { _ = await send("-exec-interrupt") } }
    func stepOver() { step("-exec-next") }
    func stepInto() { step("-exec-step") }
    func stepOut() { step(selectedFrame == 0 && frames.count > 1 ? "-exec-finish" : "-exec-next") }

    private func step(_ cmd: String) {
        guard state == .paused else { return }
        clearStop()
        Task { _ = await send(cmd) }
    }

    private func clearStop() {
        stopReason = ""
        crashed = false
    }

    // MARK: - Breakpoints

    func setBreakpoints(_ all: [SourceLocation]) async {
        guard isAttached else { return }
        let wanted = Set(all)
        let current = Set(bpNumbers.keys)
        guard wanted != current else { return }
        await withTargetStopped {
            for bp in current.subtracting(wanted) {
                if let n = bpNumbers.removeValue(forKey: bp) { _ = await send("-break-delete \(n)") }
            }
            for bp in wanted.subtracting(current) { await insertBreakpoint(bp) }
        }
    }

    private func insertBreakpoint(_ bp: SourceLocation) async {
        let rel = projectRoot.map { bp.file.canonical.path.replacingOccurrences(of: $0.path + "/", with: "") } ?? bp.file.lastPathComponent
        let r = await send("-break-insert \(MIParser.quote("\(rel):\(bp.line)"))")
        if let n = r["bkpt"]?["number"]?.int { bpNumbers[bp] = n }
    }

    /// Interrupts the target if it's running, performs `body`, then resumes.
    private func withTargetStopped(_ body: () async -> Void) async {
        if state == .running {
            let stopped = waitForInternalStop()
            _ = await send("-exec-interrupt")
            await stopped.wait()
            await body()
            _ = await send("-exec-continue")
        } else {
            await body()
        }
    }

    private func waitForInternalStop() -> OneShot {
        let shot = OneShot()
        internalStopWaiters.append { shot.fire() }
        return shot
    }

    // MARK: - Frames & variables

    func selectFrame(_ level: Int) {
        guard state == .paused, let f = frames.first(where: { $0.level == level }) else { return }
        selectedFrame = level
        if let file = f.file, let line = f.line { location = SourceLocation(file: file, line: line) } else { location = nil }
        Task { await loadVariables() }
    }

    func addWatch(_ expr: String) {
        let e = expr.trimmingCharacters(in: .whitespaces)
        guard !e.isEmpty, !watchExpressions.contains(e) else { return }
        watchExpressions.append(e)
        if state == .paused { Task { await loadVariables() } }
    }

    func removeWatch(_ expr: String) {
        watchExpressions.removeAll { $0 == expr }
        if state == .paused { Task { await loadVariables() } }
    }

    func expand(_ node: VariableNode) {
        guard node.children == nil, node.childCount > 0 else { return }
        Task {
            let r = await send("-var-list-children --all-values \(node.id)")
            node.children = r["children"]?.list.compactMap { makeNode($0, kind: node.kind, pathPrefix: node.id) } ?? []
        }
    }

    func evaluate(_ expr: String) async -> String? {
        guard state == .paused else { return nil }
        let r = await send("-data-evaluate-expression --frame \(selectedFrame) --thread 1 \(MIParser.quote(expr))")
        return r.className == "done" ? r["value"]?.string : nil
    }

    func runConsoleCommand(_ cmd: String) {
        guard isAttached else { onConsole?("Debugger isn't attached.\n", .ide); return }
        onConsole?("(gdb) \(cmd)\n", .gdb)
        consoleTokens.insert(nextToken)
        Task { _ = await send("-interpreter-exec console \(MIParser.quote(cmd))") }
    }

    private func loadFramesAndVariables(preferApp: Bool) async {
        let r = await send("-stack-list-frames 0 40")
        frames = r["stack"]?.list.compactMap { f -> StackFrame? in
            guard let level = f["level"]?.int else { return nil }
            let full = f["fullname"]?.string.map { URL(fileURLWithPath: $0).canonical }
            let isApp = full.map { u in projectRoot.map { u.path.hasPrefix($0.path + "/") } ?? false } ?? false
            let fn = f["func"]?.string ?? "??"
            return StackFrame(level: level, function: fn, file: isApp ? full : nil,
                              line: f["line"]?.int, address: f["addr"]?.string ?? "", isApp: isApp)
        } ?? []
        let pick = preferApp ? (frames.first(where: \.isApp)?.level ?? 0) : 0
        selectedFrame = pick
        if let f = frames.first(where: { $0.level == pick }), let file = f.file, let line = f.line {
            location = SourceLocation(file: file, line: line)
        } else {
            location = nil
        }
        await loadVariables()
    }

    private func loadVariables() async {
        for name in varRoots { _ = await send("-var-delete \(name)") }
        varRoots = []
        _ = await send("-stack-select-frame \(selectedFrame)")
        var nodes: [VariableNode] = []
        let list = await send("-stack-list-variables --simple-values")
        for v in list["variables"]?.list ?? [] {
            guard let name = v["name"]?.string else { continue }
            let isArg = v["arg"]?.string == "1"
            let r = await send("-var-create - * \(MIParser.quote(name))")
            guard r.className == "done", let node = makeNode(r.results, kind: isArg ? .argument : .local, displayName: name) else { continue }
            varRoots.append(node.id)
            nodes.append(node)
        }
        // Show char arrays as strings, like Xcode does.
        for node in nodes where node.type.hasPrefix("char [") {
            let r = await send("-data-evaluate-expression \(MIParser.quote(node.name))")
            if let v = r["value"]?.string { node.value = v }
        }
        variables = nodes.sorted { ($0.kind == .argument ? 0 : 1) < ($1.kind == .argument ? 0 : 1) }
        var watches: [VariableNode] = []
        for expr in watchExpressions {
            let r = await send("-var-create - * \(MIParser.quote(expr))")
            if r.className == "done", let node = makeNode(r.results, kind: .watch, displayName: expr) {
                varRoots.append(node.id)
                watches.append(node)
            } else {
                watches.append(VariableNode(id: "err-\(expr)", name: expr, kind: .watch, type: "",
                                            value: r["msg"]?.string ?? "unavailable", changed: false, childCount: 0))
            }
        }
        watchNodes = watches
    }

    private func makeNode(_ v: MIValue, kind: VariableNode.Kind, displayName: String? = nil, pathPrefix: String = "") -> VariableNode? {
        guard let id = v["name"]?.string else { return nil }
        let name = displayName ?? v["exp"]?.string ?? id
        let value = v["value"]?.string ?? ""
        let key = "\(frames.first(where: { $0.level == selectedFrame })?.function ?? "")/\(pathPrefix)/\(name)"
        let changed = previousValues[key].map { $0 != value } ?? false
        previousValues[key] = value
        return VariableNode(id: id, name: name, kind: kind, type: v["type"]?.string ?? "",
                            value: value, changed: changed, childCount: v["numchild"]?.int ?? 0)
    }

    // MARK: - MI plumbing

    @discardableResult
    func send(_ command: String) async -> MIRecord {
        guard let proc else { return MIRecord(token: nil, kind: .result, className: "error", results: .tuple([("msg", .string("gdb isn't running"))])) }
        let token = nextToken
        nextToken += 1
        return await withCheckedContinuation { cont in
            pending[token] = { cont.resume(returning: $0) }
            proc.write("\(token)\(command)\n")
        }
    }

    private func receive(_ data: Data) {
        for line in splitter.feed(data) {
            guard line != "(gdb) ", line != "(gdb)", let rec = MIParser.parse(line) else { continue }
            switch rec.kind {
            case .result:
                if let t = rec.token, let cb = pending.removeValue(forKey: t) {
                    if rec.className == "error", consoleTokens.remove(t) != nil, let msg = rec["msg"]?.string {
                        onConsole?(msg + "\n", .gdb)
                    }
                    cb(rec)
                }
            case .exec:
                if rec.className == "running" {
                    if internalStopWaiters.isEmpty { state = .running; location = nil }
                } else if rec.className == "stopped" {
                    handleStopped(rec)
                }
            case .console, .target:
                onConsole?(rec.text, .gdb)
            case .log, .notify, .status:
                break
            }
        }
    }

    private func handleStopped(_ rec: MIRecord) {
        if !internalStopWaiters.isEmpty {
            let w = internalStopWaiters.removeFirst()
            w()
            return
        }
        let reason = rec["reason"]?.string ?? ""
        if reason.hasPrefix("exited") { detachNow(); return }
        state = .paused
        crashed = rec["bkptno"]?.int != nil && rec["bkptno"]?.int == crashBreakpoint
        let fn = rec["frame"]?["func"]?.string ?? "?"
        stopReason = switch reason {
        case _ where crashed: "App crashed"
        case "breakpoint-hit": "Breakpoint \(rec["bkptno"]?.string ?? "")"
        case "end-stepping-range": "Step"
        case "function-finished": "Returned from \(fn)"
        case "signal-received": "Paused"
        default: reason.isEmpty ? "Paused" : reason
        }
        Task { await loadFramesAndVariables(preferApp: true) }
    }
}

extension URL {
    /// Absolute path with symlinks resolved (/tmp vs /private/tmp etc.) for reliable comparisons.
    var canonical: URL { resolvingSymlinksInPath().standardizedFileURL }
}

/// A signal that can fire before or after someone waits on it.
@MainActor
final class OneShot {
    private var fired = false
    private var continuation: CheckedContinuation<Void, Never>?
    func fire() {
        guard !fired else { return }
        fired = true
        continuation?.resume()
        continuation = nil
    }
    func wait() async {
        if fired { return }
        await withCheckedContinuation { continuation = $0 }
    }
}
