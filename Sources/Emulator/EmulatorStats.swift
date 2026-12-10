import Foundation
import Combine

struct BuildMemoryReport: Equatable {
    var platform: String
    var ramFootprint: Int        // bytes the app binary occupies in RAM
    var ramLimit: Int
    var freeHeap: Int
    var resources: Int
    var resourcesLimit: Int

    /// Parses the "EMERY APP MEMORY USAGE" block that `pebble build` prints.
    static func parse(_ log: [String], platform: String) -> BuildMemoryReport? {
        guard let start = log.lastIndex(where: { $0.contains("\(platform.uppercased()) APP MEMORY USAGE") }) else { return nil }
        var r = BuildMemoryReport(platform: platform, ramFootprint: 0, ramLimit: 0, freeHeap: 0, resources: 0, resourcesLimit: 0)
        for line in log[start...].prefix(8) {
            let nums = line.split(whereSeparator: { !"0123456789.".contains($0) }).compactMap { Double($0) }
            if line.contains("Total footprint in RAM"), nums.count >= 2 {
                r.ramFootprint = Int(nums[0]); r.ramLimit = Int(nums[1] * 1024)
            } else if line.contains("Free RAM available"), let n = nums.first {
                r.freeHeap = Int(n)
            } else if line.contains("Total size of resources"), nums.count >= 2 {
                r.resources = Int(nums[0]); r.resourcesLimit = Int(nums[1] * 1024)
            }
        }
        return r.ramLimit > 0 ? r : nil
    }
}

struct HotFunction: Identifiable, Hashable {
    var id: String { name }
    var name: String
    var share: Double      // fraction of the app task's samples
    var isApp: Bool
}

struct StatsSample: Identifiable {
    let id = UUID()
    let date: Date
    let heapUsed: Int?
    let cpuBusy: Double
    let appCPU: Double
    let redrawsPerMinute: Double
}

enum EnergyImpact: String { case none = "None", measuring = "Measuring…", low = "Low", moderate = "Moderate", high = "High" }

/// Live performance numbers for the app in the emulator, read through QEMU's monitor:
/// heap usage from the app's Heap struct, CPU load by sampling the running thread and PC.
@MainActor
final class EmulatorStats: ObservableObject {
    @Published private(set) var isLive = false
    @Published private(set) var heapUsed: Int?
    @Published private(set) var heapPeak: Int?
    @Published private(set) var heapSize: Int?
    @Published private(set) var cpuBusy: Double = 0
    @Published private(set) var appCPU: Double = 0
    @Published private(set) var systemCPU: Double = 0
    @Published private(set) var redrawsPerMinute: Double = 0
    @Published private(set) var hotFunctions: [HotFunction] = []
    @Published private(set) var history: [StatsSample] = []
    @Published var buildReport: BuildMemoryReport?
    /// The debugger has stopped the CPU: freeze the numbers instead of measuring a halted core.
    @Published var isPaused = false {
        didSet { sampler?.setPaused(isPaused) }
    }
    @Published var batteryLevel: Double = 80
    @Published var charging = false
    @Published var bluetoothConnected = true

    private var sampler: MonitorSampler?
    private var timer: Timer?
    weak var vnc: VNCClient?

    /// When the current build started running; ratings need ~20 s of data to mean anything.
    @Published private(set) var measuringSince = Date()

    var energyImpact: EnergyImpact {
        guard isLive else { return .none }
        if Date().timeIntervalSince(measuringSince) < 20 { return .measuring }
        if redrawsPerMinute > 90 || cpuBusy > 0.15 { return .high }
        if redrawsPerMinute > 3 || cpuBusy > 0.04 { return .moderate }
        return .low
    }

    var energyExplanation: String {
        switch energyImpact {
        case .none: return "Run the app to measure."
        case .measuring: return "Collecting about 20 seconds of samples before rating this build."
        case .high where redrawsPerMinute > 90: return "The screen redraws more than once a second. Animations drain the battery fastest."
        case .high: return "The CPU is busy a lot of the time. Look at the hot functions below."
        case .moderate where redrawsPerMinute > 3: return "The screen updates about every second. Minute updates use far less power."
        case .moderate: return "Moderate CPU use between redraws."
        case .low: return "Few redraws and an idle CPU. This is what a watchface should look like."
        case .none: return ""
        }
    }

    func start(platform: String, appElf: URL?) {
        stop()
        guard let fw = Toolchain.shared.firmwareElf(platform: platform) else { return }
        guard let monitorPort = Self.monitorPort(platform: platform) else { return }
        let s = MonitorSampler(port: monitorPort, firmwareElf: fw, appElf: appElf)
        sampler = s
        samplerPlatform = platform
        s.start()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.publish() }
        }
    }

    func updateAppElf(_ url: URL?) { sampler?.setAppElf(url) }

    private var samplerPlatform: String?

    /// Starts sampling, or keeps the running sampler (and its history) and just reloads app symbols.
    func ensureRunning(platform: String, appElf: URL?) {
        measuringSince = Date()
        if sampler != nil, samplerPlatform == platform {
            sampler?.setAppElf(appElf)
        } else {
            start(platform: platform, appElf: appElf)
        }
    }

    func stop() {
        timer?.invalidate(); timer = nil
        sampler?.cancel(); sampler = nil
        samplerPlatform = nil
        isLive = false
        heapUsed = nil; heapPeak = nil; heapSize = nil
        cpuBusy = 0; appCPU = 0; systemCPU = 0
        hotFunctions = []
    }

    private func publish() {
        guard !isPaused, let snap = sampler?.snapshot() else { return }
        isLive = snap.connected
        guard snap.connected else { return }
        heapUsed = snap.heapUsed; heapPeak = snap.heapPeak; heapSize = snap.heapSize
        let total = max(1, snap.samples)
        cpuBusy = Double(snap.busy) / Double(total)
        appCPU = Double(snap.app) / Double(total)
        systemCPU = max(0, cpuBusy - appCPU)
        redrawsPerMinute = vnc?.redrawsPerMinute() ?? 0
        let appTotal = max(1, snap.functions.values.reduce(0) { $0 + $1.count })
        hotFunctions = snap.functions.map { HotFunction(name: $0.key, share: Double($0.value.count) / Double(appTotal), isApp: $0.value.isApp) }
            .sorted { $0.share > $1.share }.prefix(6).map { $0 }
        history.append(StatsSample(date: Date(), heapUsed: heapUsed, cpuBusy: cpuBusy, appCPU: appCPU, redrawsPerMinute: redrawsPerMinute))
        if history.count > 90 { history.removeFirst(history.count - 90) }
    }

    static func monitorPort(platform: String) -> Int? {
        let tc = Toolchain.shared
        guard let data = try? Data(contentsOf: tc.emulatorInfoFile),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let byVersion = json[platform] as? [String: Any] else { return nil }
        let entry = (tc.sdkVersion.flatMap { byVersion[$0] } ?? byVersion.values.first) as? [String: Any]
        return (entry?["qemu"] as? [String: Any])?["monitor"] as? Int
    }
}

/// Runs on its own thread with a blocking socket to the QEMU monitor (HMP).
final class MonitorSampler: @unchecked Sendable {
    struct Snapshot {
        var connected = false
        var heapUsed: Int?, heapPeak: Int?, heapSize: Int?
        var samples = 0, busy = 0, app = 0
        var functions: [String: (count: Int, isApp: Bool)] = [:]
    }

    private let port: Int
    private let firmwareElf: URL
    private var appElf: URL?
    private let lock = NSLock()
    private var cancelled = false
    private var fd: Int32 = -1
    private var recvBuffer = [UInt8]()

    // Rolling window of the last ~5 s of samples.
    private var window: [(busy: Bool, app: Bool, symbol: String?, isAppSymbol: Bool)] = []
    private var heap: (used: Int, peak: Int, size: Int)?
    private var connected = false
    private var appSymbolsDirty = true

    private var taskTable: UInt32 = 0, currentThreadPtr: UInt32 = 0, appStatePtr: UInt32 = 0, appLoadAddrPtr: UInt32 = 0
    private var fwSymbols = Symbolizer(), appSymbols = Symbolizer()
    private var appLoadAddress: UInt32 = 0

    init(port: Int, firmwareElf: URL, appElf: URL?) {
        self.port = port; self.firmwareElf = firmwareElf; self.appElf = appElf
    }

    func start() {
        let t = Thread { [weak self] in self?.run() }
        t.name = "PebbleCode.MonitorSampler"
        t.qualityOfService = .utility
        t.start()
    }

    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    private var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

    func setAppElf(_ url: URL?) { lock.lock(); appElf = url; appSymbolsDirty = true; lock.unlock() }

    private var paused = false
    func setPaused(_ p: Bool) { lock.lock(); paused = p; window.removeAll(); lock.unlock() }
    private var isPausedNow: Bool { lock.lock(); defer { lock.unlock() }; return paused }

    func snapshot() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        var s = Snapshot()
        s.connected = connected
        if let heap { s.heapUsed = heap.used; s.heapPeak = heap.peak; s.heapSize = heap.size }
        s.samples = window.count
        for w in window {
            if w.busy { s.busy += 1 }
            if w.app {
                s.app += 1
                if let sym = w.symbol {
                    let prev = s.functions[sym]?.count ?? 0
                    s.functions[sym] = (prev + 1, w.isAppSymbol)
                }
            }
        }
        return s
    }

    private func run() {
        resolveFirmwareAddresses()
        var lastHeap = Date.distantPast
        while !isCancelled {
            if fd < 0 {
                if !openSocket() { Thread.sleep(forTimeInterval: 1); continue }
            }
            lock.lock(); let dirty = appSymbolsDirty; let elf = appElf; appSymbolsDirty = false; lock.unlock()
            if dirty {
                appSymbols = elf.map { Symbolizer(elf: $0) } ?? Symbolizer()
                appLoadAddress = 0
            }
            if isPausedNow { Thread.sleep(forTimeInterval: 0.2); continue }
            guard sampleCPU() else { closeSocket(); Thread.sleep(forTimeInterval: 1); continue }
            if Date().timeIntervalSince(lastHeap) > 0.5 {
                lastHeap = Date()
                readHeap()
            }
            Thread.sleep(forTimeInterval: 0.025)
        }
        closeSocket()
    }

    private func sampleCPU() -> Bool {
        guard let tasks = readWords(taskTable, count: 9) else { return false }
        guard let current = readWords(currentThreadPtr, count: 1)?.first else { return false }
        guard let regs = command("info registers") else { return false }
        var pc: UInt32 = 0
        if let r = regs.range(of: "R15=") {
            pc = UInt32(regs[r.upperBound...].prefix(8), radix: 16) ?? 0
        }
        let appThread = tasks.count > 3 ? tasks[3] : 0
        // The FreeRTOS idle thread isn't in Pebble's task table, and a task can also be
        // "current" while the core sleeps in an idle routine (WFI): both count as idle.
        let fwSymbol = fwSymbols.lookup(pc & ~1) ?? ""
        let sleeping = fwSymbol.localizedCaseInsensitiveContains("idle") || fwSymbol == "__ISB" || fwSymbol == "__WFI"
        let isApp = current != 0 && current == appThread && !sleeping
        let busy = current != 0 && tasks.contains(current) && !sleeping
        var symbol: String?
        var isAppSymbol = false
        if isApp {
            if appLoadAddress == 0, appLoadAddrPtr != 0 { appLoadAddress = readWords(appLoadAddrPtr, count: 1)?.first ?? 0 }
            if appLoadAddress != 0, pc >= appLoadAddress, let s = appSymbols.lookup(pc - appLoadAddress) {
                symbol = s; isAppSymbol = true
            } else {
                symbol = fwSymbol
            }
        }
        lock.lock()
        connected = true
        window.append((busy, isApp, symbol, isAppSymbol))
        if window.count > 200 { window.removeFirst(window.count - 200) }
        lock.unlock()
        return true
    }

    private func readHeap() {
        guard let statePtr = readWords(appStatePtr, count: 1)?.first, statePtr >= 0x2000_0000,
              let h = readWords(statePtr, count: 4) else { return }
        let size = Int(h[1]) - Int(h[0])
        lock.lock()
        if size > 0 && size < 4_000_000 { heap = (Int(h[2]), Int(h[3]), size) } else { heap = nil }
        lock.unlock()
    }

    // MARK: Firmware layout

    private func resolveFirmwareAddresses() {
        fwSymbols = Symbolizer(elf: firmwareElf)
        taskTable = fwSymbols.address(of: "g_task_threads") ?? 0x2000_1000
        appLoadAddrPtr = fwSymbols.address(of: "g_app_load_address") ?? 0
        // These globals are static, so read their addresses from the literal pools of tiny accessors.
        currentThreadPtr = literal(in: "pbl_thread_current") ?? 0x2000_1648
        appStatePtr = literal(in: "app_state_get_heap") ?? 0x2000_1024
    }

    private func literal(in function: String) -> UInt32? {
        guard let start = fwSymbols.address(of: function), let objdump = Toolchain.shared.objdump else { return nil }
        let out = runSync(objdump, ["-d", "--start-address=0x\(String(start, radix: 16))",
                                    "--stop-address=0x\(String(start + 16, radix: 16))", firmwareElf.path])
        for line in out.split(separator: "\n") where line.contains(".word") {
            if let r = line.range(of: "0x") { return UInt32(line[r.upperBound...].prefix(8), radix: 16) }
        }
        return nil
    }

    // MARK: Monitor IO

    private func openSocket() -> Bool {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        guard s >= 0 else { return false }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard ok == 0 else { close(s); return false }
        fd = s
        recvBuffer.removeAll()
        return readUntilPrompt() != nil
    }

    private func closeSocket() {
        if fd >= 0 { close(fd) }
        fd = -1
        lock.lock(); connected = false; heap = nil; window.removeAll(); lock.unlock()
    }

    private func command(_ cmd: String) -> String? {
        guard fd >= 0 else { return nil }
        let bytes = Array((cmd + "\n").utf8)
        guard write(fd, bytes, bytes.count) == bytes.count else { return nil }
        return readUntilPrompt()
    }

    private func readUntilPrompt() -> String? {
        let prompt = Array("(qemu) ".utf8)
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            if let r = findSubsequence(recvBuffer, prompt) {
                let out = Array(recvBuffer[..<r])
                recvBuffer.removeSubrange(..<(r + prompt.count))
                return String(decoding: out, as: UTF8.self)
            }
            let n = read(fd, &chunk, chunk.count)
            guard n > 0 else { return nil }
            recvBuffer.append(contentsOf: chunk[..<n])
        }
    }

    private func findSubsequence(_ hay: [UInt8], _ needle: [UInt8]) -> Int? {
        guard hay.count >= needle.count else { return nil }
        outer: for i in 0...(hay.count - needle.count) {
            for j in 0..<needle.count where hay[i + j] != needle[j] { continue outer }
            return i
        }
        return nil
    }

    /// `xp /Nwx addr` → words. The monitor echoes the command with terminal escapes, so parse after the last newline-delimited address.
    private func readWords(_ addr: UInt32, count: Int) -> [UInt32]? {
        guard let out = command("xp /\(count)wx 0x\(String(addr, radix: 16))") else { return nil }
        var words: [UInt32] = []
        for line in out.split(whereSeparator: \.isNewline) {   // "\r\n" is one Character in Swift
            guard let colon = line.firstIndex(of: ":"), line.hasPrefix("0000") else { continue }
            for tok in line[line.index(after: colon)...].split(separator: " ") where tok.hasPrefix("0x") {
                if let v = UInt32(tok.dropFirst(2), radix: 16) { words.append(v) }
            }
        }
        return words.count == count ? words : nil
    }
}

/// Address → function name, from `nm -n`.
struct Symbolizer {
    private var addrs: [UInt32] = []
    private var names: [String] = []
    private var byName: [String: UInt32] = [:]

    init() {}

    init(elf: URL) {
        guard let nm = Toolchain.shared.armBin?.appendingPathComponent("arm-none-eabi-nm") else { return }
        let out = runSync(nm, ["-n", elf.path])
        for line in out.split(separator: "\n") {
            let parts = line.split(separator: " ")
            guard parts.count == 3, let a = UInt32(parts[0], radix: 16) else { continue }
            let name = String(parts[2])
            byName[name] = a
            if "TtWw".contains(parts[1]) {
                addrs.append(a & ~1); names.append(name)
            }
        }
    }

    func address(of name: String) -> UInt32? { byName[name] }

    func lookup(_ addr: UInt32) -> String? {
        var lo = 0, hi = addrs.count - 1, best = -1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if addrs[mid] <= addr { best = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        return best >= 0 ? names[best] : nil
    }
}

/// Synchronous helper for background threads.
func runSync(_ exe: URL, _ args: [String]) -> String {
    let p = Process()
    p.executableURL = exe
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return "" }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}

