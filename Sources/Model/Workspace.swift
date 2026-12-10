import Foundation
import Combine
import AppKit

enum Language {
    case c, javascript, json, plain
    init(url: URL) {
        switch url.pathExtension.lowercased() {
        case "c", "h": self = .c
        case "js", "mjs": self = .javascript
        case "json": self = .json
        default: self = .plain
        }
    }
}

@MainActor
final class EditorDocument: ObservableObject, Identifiable, Equatable {
    nonisolated static func == (a: EditorDocument, b: EditorDocument) -> Bool { a === b }
    let url: URL
    let language: Language
    let isReadOnly: Bool
    @Published var isDirty = false
    private(set) var savedText: String
    /// The live text, owned by the editor once it has been shown.
    var textProvider: (() -> String)?
    var text: String { textProvider?() ?? savedText }
    var id: URL { url }
    var name: String { url.lastPathComponent }

    init(url: URL, readOnly: Bool = false) {
        self.url = url
        self.language = Language(url: url)
        self.isReadOnly = readOnly
        self.savedText = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    func save() throws {
        guard !isReadOnly, isDirty else { return }
        let t = text
        try t.write(to: url, atomically: true, encoding: .utf8)
        savedText = t
        isDirty = false
    }
}

struct FileNode: Identifiable, Hashable {
    var id: URL { url }
    let url: URL
    let isDirectory: Bool
    var children: [FileNode]?
    var name: String { url.lastPathComponent }
}

struct ConsoleLine: Identifiable {
    enum Level { case info, warning, error, success }
    let id = UUID()
    let date = Date()
    let source: ConsoleSource
    let text: String
    var level: Level = .info
}

enum RunPhase: Equatable {
    case idle, building, installing, attaching, running, failed
}

struct BuildResult {
    var succeeded: Bool
    var duration: TimeInterval
    var errors: Int
    var warnings: Int
    var date = Date()
}

enum ProjectKind: String { case c = "C", alloy = "Alloy" }

@MainActor
final class Workspace: ObservableObject {
    static let shared = Workspace()

    // Project
    @Published private(set) var projectURL: URL?
    @Published private(set) var projectName = ""
    @Published private(set) var projectKind: ProjectKind = .c
    @Published private(set) var fileTree: [FileNode] = []
    @Published private(set) var targetPlatforms: [PebblePlatform] = [.emery]
    @Published var platform: PebblePlatform = .emery

    // Editor
    @Published private(set) var openDocuments: [EditorDocument] = []
    @Published var currentDocument: EditorDocument?
    @Published var navigationRequest: (url: URL, line: Int, token: UUID)?
    @Published var breakpoints: [URL: Set<Int>] = [:]
    @Published var breakpointsActive = true
    @Published private(set) var buildDiagnostics: [URL: [Diagnostic]] = [:]
    @Published private(set) var liveDiagnostics: [URL: [Diagnostic]] = [:]

    // Run
    @Published private(set) var phase: RunPhase = .idle
    @Published private(set) var lastBuild: BuildResult?
    @Published private(set) var statusText = "Ready"
    @Published private(set) var console: [ConsoleLine] = []
    @Published var liveReload = true
    @Published var debugBuild = true
    @Published var consoleFilter = "All Output"

    // Layout
    @Published var showNavigator = true
    @Published var showDebugArea = true
    @Published var showInspector = true

    @Published var recentProjects: [URL] = []

    let debugger = GDBSession()
    let vnc = VNCClient()
    let stats = EmulatorStats()
    let clangd = ClangdService()

    private var logProcess: Subprocess?
    private var logSplitter = LineSplitter()
    private var liveReloadTask: Task<Void, Never>?
    private var runAgain = false
    private var buildLog: [String] = []
    private var cancellables: Set<AnyCancellable> = []

    var isBusy: Bool { [.building, .installing, .attaching].contains(phase) }
    var emulatorUp: Bool { Toolchain.shared.emulatorPorts(platform: platform.rawValue) != nil }

    init() {
        recentProjects = (UserDefaults.standard.stringArray(forKey: "recentProjects") ?? [])
            .map { URL(fileURLWithPath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("package.json").path) }
        liveReload = UserDefaults.standard.object(forKey: "liveReload") as? Bool ?? true
        stats.vnc = vnc
        debugger.onConsole = { [weak self] text, source in self?.appendConsole(text, source: source) }
        clangd.onDiagnostics = { [weak self] url, diags in self?.liveDiagnostics[url] = diags }
        debugger.$state
            .map { $0 == .paused }
            .removeDuplicates()
            .sink { [weak self] paused in self?.stats.isPaused = paused }
            .store(in: &cancellables)
        debugger.$location
            .compactMap { $0 }
            .sink { [weak self] loc in self?.reveal(loc.file, line: loc.line) }
            .store(in: &cancellables)
        // Forward nested objects' changes so views that read through the workspace refresh.
        debugger.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &cancellables)
        $liveReload.dropFirst().sink { UserDefaults.standard.set($0, forKey: "liveReload") }.store(in: &cancellables)
    }

    // MARK: - Project

    func openProject(_ url: URL) {
        let root = url.canonical
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("package.json").path) else {
            alert("Not a Pebble project", "Choose a folder that contains package.json.")
            return
        }
        Task { await closeProject() ; await loadProject(root) }
    }

    private func loadProject(_ root: URL) async {
        projectURL = root
        readPackageJSON()
        refreshFileTree()
        breakpoints = (UserDefaults.standard.dictionary(forKey: "bp:\(root.path)") as? [String: [Int]] ?? [:])
            .reduce(into: [:]) { $0[URL(fileURLWithPath: $1.key)] = Set($1.value) }
        recentProjects.removeAll { $0 == root }
        recentProjects.insert(root, at: 0)
        recentProjects = Array(recentProjects.prefix(8))
        UserDefaults.standard.set(recentProjects.map(\.path), forKey: "recentProjects")
        UserDefaults.standard.set(root.path, forKey: "lastProject")

        if let main = mainSourceFile() { open(main) }
        vnc.cropSize = platform.screenSize
        vnc.unlitToLit = VNCClient.backlightTable(for: platform.rawValue)
        vnc.start()
        if emulatorUp {
            stats.ensureRunning(platform: platform.rawValue, appElf: appElf)
            startLogs()
        }
        // compile-commands runs `waf configure`, which must not overlap a build (both write build/c4che).
        if FileManager.default.fileExists(atPath: root.appendingPathComponent("src/c").path) {
            await clangd.start(projectRoot: root, platform: platform.rawValue)
            for doc in openDocuments { clangd.open(doc.url, text: doc.text) }
        }
        if liveReload && Toolchain.shared.isReady && projectURL == root { run() }
    }

    func closeProject() async {
        await debugger.detach()
        stopLogs()
        stats.stop()
        clangd.stop()
        openDocuments = []
        currentDocument = nil
        fileTree = []
        projectURL = nil
        buildDiagnostics = [:]
        liveDiagnostics = [:]
        console = []
        phase = .idle
        lastBuild = nil
    }

    private func readPackageJSON() {
        guard let root = projectURL,
              let data = try? Data(contentsOf: root.appendingPathComponent("package.json")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        let pebble = json["pebble"] as? [String: Any] ?? [:]
        projectName = pebble["displayName"] as? String ?? json["name"] as? String ?? root.lastPathComponent
        projectKind = (pebble["projectType"] as? String) == "moddable" ? .alloy : .c
        let targets = (pebble["targetPlatforms"] as? [String] ?? ["emery"]).compactMap(PebblePlatform.init(rawValue:))
        targetPlatforms = targets.isEmpty ? [.emery] : targets
        platform = targetPlatforms.contains(.emery) ? .emery : targetPlatforms[0]
    }

    func refreshFileTree() {
        guard let root = projectURL else { return }
        fileTree = scan(root)
    }

    private static let hidden: Set<String> = ["build", "node_modules", ".git", ".DS_Store", "compile_commands.json",
                                              ".lock-waf_darwin_build", ".cache", ".claude", ".cursor", "package-lock.json"]

    private func scan(_ dir: URL) -> [FileNode] {
        let items = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        return items
            .filter { !Self.hidden.contains($0.lastPathComponent) && !$0.lastPathComponent.hasPrefix(".lock-waf") && !$0.lastPathComponent.hasPrefix(".") }
            .map { url -> FileNode in
                let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                return FileNode(url: url.canonical, isDirectory: isDir, children: isDir ? scan(url) : nil)
            }
            .sorted { ($0.isDirectory ? 0 : 1, $0.name.lowercased()) < ($1.isDirectory ? 0 : 1, $1.name.lowercased()) }
    }

    private func mainSourceFile() -> URL? {
        guard let root = projectURL else { return nil }
        let candidates = [root.appendingPathComponent("src/embeddedjs/main.js")]
            + ((try? FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("src/c"), includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "c" }.sorted { $0.path < $1.path }
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }?.canonical
    }

    var appElf: URL? {
        projectURL?.appendingPathComponent("build/\(platform.rawValue)/pebble-app.elf")
    }

    // MARK: - Documents

    func open(_ url: URL) {
        let url = url.canonical
        if let doc = openDocuments.first(where: { $0.url == url }) {
            currentDocument = doc
            return
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else { return }
        let readOnly = projectURL.map { !url.path.hasPrefix($0.path + "/") } ?? true
        let doc = EditorDocument(url: url, readOnly: readOnly)
        openDocuments.append(doc)
        currentDocument = doc
        clangd.open(url, text: doc.text)
    }

    func close(_ doc: EditorDocument) {
        if doc.isDirty { try? doc.save() }
        openDocuments.removeAll { $0 === doc }
        if currentDocument === doc { currentDocument = openDocuments.last }
    }

    func reveal(_ url: URL, line: Int) {
        open(url)
        navigationRequest = (url.canonical, line, UUID())
    }

    func documentDidChange(_ doc: EditorDocument) {
        doc.isDirty = doc.text != doc.savedText
        clangd.change(doc.url, text: doc.text)
        // Build errors for this file are stale once it's edited.
        if buildDiagnostics[doc.url] != nil { buildDiagnostics[doc.url] = nil }
        scheduleLiveReload()
    }

    func saveAll() {
        for doc in openDocuments where doc.isDirty {
            do { try doc.save() } catch { appendConsole("Couldn't save \(doc.name): \(error.localizedDescription)\n", source: .ide, level: .error) }
        }
    }

    func save() {
        saveAll()
        if liveReload, phase != .idle || emulatorUp { scheduleLiveReload(delay: 0.1) }
    }

    func diagnostics(for url: URL) -> [Diagnostic] {
        (buildDiagnostics[url] ?? []) + (liveDiagnostics[url] ?? []).filter { live in
            !(buildDiagnostics[url] ?? []).contains { $0.line == live.line }
        }
    }

    var errorCount: Int { allDiagnostics.filter { $0.severity == .error }.count }
    var warningCount: Int { allDiagnostics.filter { $0.severity == .warning }.count }
    var allDiagnostics: [Diagnostic] {
        Set(buildDiagnostics.keys).union(liveDiagnostics.keys).flatMap { diagnostics(for: $0) }
    }

    func revealFirstIssue() {
        guard let d = allDiagnostics.sorted(by: { ($0.severity, $0.file.path, $0.line) < ($1.severity, $1.file.path, $1.line) }).first else { return }
        reveal(d.file, line: d.line)
    }

    // MARK: - Breakpoints

    func toggleBreakpoint(_ url: URL, line: Int) {
        guard Language(url: url) == .c else {
            appendConsole("Breakpoints work in C files. JavaScript runs in a separate engine; use console.log and the Logs tab.\n", source: .ide)
            return
        }
        var set = breakpoints[url] ?? []
        if set.contains(line) { set.remove(line) } else { set.insert(line) }
        breakpoints[url] = set.isEmpty ? nil : set
        persistBreakpoints()
        syncBreakpoints()
    }

    func moveBreakpoints(in url: URL, from line: Int, delta: Int) {
        guard delta != 0, let set = breakpoints[url], !set.isEmpty else { return }
        let moved = Set(set.compactMap { $0 >= line ? ($0 + delta >= line ? $0 + delta : nil) : $0 })
        if moved != set { breakpoints[url] = moved.isEmpty ? nil : moved; persistBreakpoints() }
    }

    var allBreakpoints: [SourceLocation] {
        breakpoints.flatMap { url, lines in lines.map { SourceLocation(file: url, line: $0) } }
    }

    private func persistBreakpoints() {
        guard let root = projectURL else { return }
        let dict = breakpoints.reduce(into: [String: [Int]]()) { $0[$1.key.path] = Array($1.value) }
        UserDefaults.standard.set(dict, forKey: "bp:\(root.path)")
    }

    func setBreakpointsActive(_ on: Bool) {
        breakpointsActive = on
        syncBreakpoints()
    }

    private func syncBreakpoints() {
        Task {
            if !breakpointsActive {
                await debugger.detach()
            } else if debugger.isAttached {
                await debugger.setBreakpoints(allBreakpoints)
            } else if phase == .running, projectKind == .c, !allBreakpoints.isEmpty {
                await attachDebugger()
            }
        }
    }

    // MARK: - Build & run

    func scheduleLiveReload(delay: TimeInterval = 1.0) {
        guard liveReload, projectURL != nil, phase != .idle || lastBuild != nil else { return }
        liveReloadTask?.cancel()
        liveReloadTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            // Don't rebuild while the code has errors clangd already knows about.
            let liveErrors = self.liveDiagnostics.values.joined().contains { $0.severity == .error }
            if liveErrors || self.debugger.state == .paused { return }
            self.saveAll()
            self.run()
        }
    }

    func run() {
        guard projectURL != nil else { return }
        if isBusy { runAgain = true; return }
        Task { await runPipeline() }
    }

    func buildOnly() {
        guard projectURL != nil, !isBusy else { return }
        Task {
            saveAll()
            _ = await build()
            if phase == .building { phase = lastBuild?.succeeded == true ? .idle : .failed }
        }
    }

    private func runPipeline() async {
        saveAll()
        guard await build() else { phase = .failed; return }
        await install()
        if runAgain {
            runAgain = false
            run()
        }
    }

    private func build() async -> Bool {
        guard let root = projectURL, let pebble = Toolchain.shared.pebble else {
            alert("Pebble SDK not found", "Install it with: uv tool install pebble-tool && pebble sdk install latest")
            return false
        }
        phase = .building
        statusText = "Building \(projectName)…"
        buildLog = []
        appendConsole("▸ pebble build\(debugBuild && projectKind == .c ? " --debug" : "")\n", source: .build)
        let started = Date()
        var diags: [URL: [Diagnostic]] = [:]
        var args = ["build"]
        if debugBuild && projectKind == .c { args.append("--debug") }
        let (status, _) = await ProcessRunner.run(pebble, args, cwd: root) { [weak self] line in
            guard let self else { return }
            self.buildLog.append(line)
            if let d = BuildOutputParser.parse(line, projectRoot: root) {
                if !(diags[d.file] ?? []).contains(where: { $0.line == d.line && $0.message == d.message }) {
                    diags[d.file, default: []].append(d)
                }
                self.appendConsole(line + "\n", source: .build, level: d.severity == .error ? .error : .warning)
            } else if !Self.isBuildNoise(line) {
                self.appendConsole(line + "\n", source: .build)
            }
        }
        buildDiagnostics = diags
        let all = diags.values.joined()
        let ok = status == 0
        lastBuild = BuildResult(succeeded: ok, duration: Date().timeIntervalSince(started),
                                errors: all.filter { $0.severity == .error }.count,
                                warnings: all.filter { $0.severity == .warning }.count)
        if let report = BuildMemoryReport.parse(buildLog, platform: platform.rawValue) { stats.buildReport = report }
        statusText = ok ? "Build Succeeded" : "Build Failed"
        appendConsole(ok ? "Build succeeded in \(String(format: "%.1f", lastBuild!.duration))s\n" : "Build failed\n",
                      source: .build, level: ok ? .success : .error)
        if !ok && !all.isEmpty { revealFirstIssue() }
        return ok
    }

    /// waf's configure chatter and progress lines; the console keeps errors, memory reports and results.
    private static let noise = try! NSRegularExpression(pattern: #"^(Checking for |Setting top to|Setting out to|'configure' finished|Waf: (Entering|Leaving) directory|\[\s*\d+/\d+\]|Found Pebble SDK|Running mcrun|Moddable prebuild|Copied Moddable|Auto-injected MOD|.*has a LOAD segment with RWX permissions|-{10,}|$)"#)
    static func isBuildNoise(_ line: String) -> Bool {
        noise.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)) != nil
    }

    private func newestPBW() -> URL? {
        guard let build = projectURL?.appendingPathComponent("build"),
              let items = try? FileManager.default.contentsOfDirectory(at: build, includingPropertiesForKeys: [.contentModificationDateKey]) else { return nil }
        return items.filter { $0.pathExtension == "pbw" }.max {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a < b
        }
    }

    private func install() async {
        guard let root = projectURL, let pebble = Toolchain.shared.pebble, let pbw = newestPBW() else { return }
        phase = .installing
        let firstBoot = !emulatorUp
        statusText = firstBoot ? "Starting \(platform.watchName) emulator…" : "Installing on \(platform.watchName)…"
        if debugger.state == .paused { debugger.resume() }
        if debugger.isAttached, let elf = appElf {
            await debugger.reloadSymbols(appElf: elf, breakpoints: allBreakpoints)
        }
        var ok = false
        for attempt in 1...4 where !ok {
            let (status, output) = await ProcessRunner.run(pebble, ["install", "--emulator", platform.rawValue, "--vnc", pbw.path], cwd: root)
            ok = status == 0 && output.contains("succeeded")
            if !ok {
                if attempt == 4 { appendConsole(output + "\n", source: .system, level: .error) }
                statusText = "Waiting for the emulator…"
                try? await Task.sleep(for: .seconds(2))
            }
        }
        guard ok else {
            phase = .failed
            statusText = "Install failed"
            return
        }
        vnc.cropSize = platform.screenSize
        if vnc.status != .connected { vnc.reconnect() }
        if logProcess == nil { startLogs() }
        stats.ensureRunning(platform: platform.rawValue, appElf: appElf)
        // Let the launch animation finish before counting redraws for the new build.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.vnc.resetRedrawStats() }
        statusText = "Running \(projectName) on \(platform.watchName)"
        phase = .running
        if breakpointsActive, projectKind == .c, !debugger.isAttached, !allBreakpoints.isEmpty {
            await attachDebugger()
        }
    }

    func attachDebugger() async {
        guard let root = projectURL, let elf = appElf, projectKind == .c else { return }
        let previous = phase
        phase = .attaching
        statusText = "Attaching debugger…"
        if let error = await debugger.attach(projectRoot: root, appElf: elf, platform: platform.rawValue, breakpoints: allBreakpoints) {
            appendConsole(error + "\n", source: .ide, level: .error)
        }
        phase = previous == .attaching ? .running : (previous == .idle ? .running : previous)
        statusText = "Running \(projectName) on \(platform.watchName)"
    }

    /// Reinstalls the app so it starts from main() again, with breakpoints set (to debug init code).
    func relaunch() {
        guard projectURL != nil, !isBusy else { return }
        Task {
            if breakpointsActive, projectKind == .c, !debugger.isAttached { await attachDebugger() }
            await install()
        }
    }

    func stop() {
        Task {
            liveReloadTask?.cancel()
            await debugger.detach()
            stopLogs()
            stats.stop()
            if let pebble = Toolchain.shared.pebble {
                await ProcessRunner.run(pebble, ["kill"])
            }
            vnc.reconnect()
            phase = .idle
            statusText = "Stopped"
        }
    }

    func switchPlatform(_ p: PebblePlatform) {
        guard p != platform else { return }
        platform = p
        vnc.cropSize = p.screenSize
        vnc.unlitToLit = VNCClient.backlightTable(for: p.rawValue)
        Task {
            await debugger.detach()
            stats.stop()
            stopLogs()
            if FileManager.default.fileExists(atPath: projectURL?.appendingPathComponent("src/c").path ?? "") {
                await clangd.start(projectRoot: projectURL!, platform: p.rawValue)
                for doc in openDocuments { clangd.open(doc.url, text: doc.text) }
            }
            run()
        }
    }

    func clean() {
        guard let root = projectURL, let pebble = Toolchain.shared.pebble else { return }
        Task {
            await ProcessRunner.run(pebble, ["clean"], cwd: root)
            buildDiagnostics = [:]
            appendConsole("Cleaned build folder\n", source: .build, level: .success)
        }
    }

    // MARK: - Emulator controls

    func emulatorCommand(_ args: [String]) {
        guard let pebble = Toolchain.shared.pebble, emulatorUp else { return }
        Task {
            let (status, out) = await ProcessRunner.run(pebble, args + ["--emulator", platform.rawValue, "--vnc"], cwd: projectURL)
            if status != 0 { appendConsole(out + "\n", source: .system, level: .error) }
        }
    }

    func setBattery(_ percent: Int, charging: Bool) {
        emulatorCommand(["emu-battery", "--percent", "\(percent)"] + (charging ? ["--charging"] : []))
    }

    func saveScreenshot() {
        guard let image = vnc.image else { return }
        let rep = NSBitmapImageRep(cgImage: image)
        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        let dir = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0]
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let url = dir.appendingPathComponent("\(projectName) \(df.string(from: Date())).png")
        try? png.write(to: url)
        appendConsole("Saved screenshot to \(url.path)\n", source: .ide, level: .success)
    }

    // MARK: - Logs

    private func startLogs() {
        guard let pebble = Toolchain.shared.pebble, logProcess == nil else { return }
        let p = Subprocess(pebble, ["logs", "--emulator", platform.rawValue, "--vnc"], cwd: projectURL)
        logSplitter = LineSplitter()
        p.onStdout = { [weak self] data in
            guard let self else { return }
            for line in self.logSplitter.feed(data) { self.ingestLog(line) }
        }
        p.onStderr = { _ in }
        p.onExit = { [weak self] _ in
            guard let self else { return }
            self.logProcess = nil
            if self.phase == .running {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.startLogs() }
            }
        }
        try? p.start()
        logProcess = p
    }

    private func stopLogs() {
        logProcess?.onExit = nil
        logProcess?.terminate()
        logProcess = nil
    }

    private static let logRegex = try! NSRegularExpression(pattern: #"^\[(\d\d:\d\d:\d\d)\]\s+([^>]+)>\s?(.*)$"#)

    private func ingestLog(_ line: String) {
        let ns = line as NSString
        guard let m = Self.logRegex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else {
            if !line.trimmingCharacters(in: .whitespaces).isEmpty { appendConsole(line + "\n", source: .system) }
            return
        }
        let origin = ns.substring(with: m.range(at: 2))
        let message = ns.substring(with: m.range(at: 3))
        let source: ConsoleSource
        var text = message
        if origin == "pkjs" { source = .phoneJS }
        else if origin.hasPrefix("xsHost") || origin.hasPrefix("xs") { source = .watchJS }
        else if let file = origin.split(separator: ":").first, projectHasFile(named: String(file)) {
            source = .app
            text = "\(origin)  \(message)"
        } else { source = .system; text = "\(origin)  \(message)" }
        let lower = message.lowercased()
        let level: ConsoleLine.Level = lower.contains("error") || lower.contains("exception") || lower.contains("crash") ? .error
            : (lower.contains("warn") ? .warning : .info)
        appendConsole(text + "\n", source: source, level: level)
    }

    private func projectHasFile(named name: String) -> Bool {
        func walk(_ nodes: [FileNode]) -> Bool {
            nodes.contains { $0.name == name || walk($0.children ?? []) }
        }
        return walk(fileTree)
    }

    func appendConsole(_ text: String, source: ConsoleSource, level: ConsoleLine.Level = .info) {
        for piece in text.split(separator: "\n", omittingEmptySubsequences: true) {
            console.append(ConsoleLine(source: source, text: String(piece), level: level))
        }
        if console.count > 4000 { console.removeFirst(console.count - 4000) }
    }

    func clearConsole() { console.removeAll() }

    // MARK: - Helpers

    func alert(_ title: String, _ message: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = message
        a.runModal()
    }

    func shutdown() {
        debugger.onConsole = nil
        stopLogs()
        stats.stop()
        clangd.stop()
        saveAll()
        if let pebble = Toolchain.shared.pebble, emulatorUp {
            let p = Process()
            p.executableURL = pebble
            p.arguments = ["kill"]
            p.environment = Toolchain.shared.environment
            try? p.run()
            p.waitUntilExit()
        }
    }
}
