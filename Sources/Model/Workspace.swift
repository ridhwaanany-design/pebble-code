import Foundation
import UniformTypeIdentifiers
import Combine
import AppKit
import QuartzCore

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
    /// Bumped when the file is reloaded from disk, so the editor replaces its text.
    @Published private(set) var diskRevision = 0
    private(set) var savedText: String
    private(set) var diskDate: Date?
    /// The live text, owned by the editor once it has been shown.
    var textProvider: (() -> String)?
    var text: String { textProvider?() ?? savedText }
    var id: URL { url }
    var name: String { url.lastPathComponent }

    /// The file's encoding; non-UTF-8 files are read as Windows-1252/Latin-1 and saved back the same way.
    private(set) var encoding: String.Encoding = .utf8

    /// Images open in the image viewer: never decoded as text, never written.
    let isImage: Bool

    static func isImage(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ["pdf", "svg", "ico", "icns", "webp", "heic", "heif", "avif"].contains(ext) { return true }
        return UTType(filenameExtension: ext)?.conforms(to: .image) ?? false
    }

    init(url: URL, readOnly: Bool = false) {
        self.url = url
        self.language = Language(url: url)
        self.isImage = Self.isImage(url)
        var readOnly = readOnly
        if isImage {
            self.savedText = ""
            readOnly = true
        } else if let text = try? String(contentsOf: url, encoding: .utf8) {
            self.savedText = text
        } else if let data = try? Data(contentsOf: url),
                  let text = String(data: data, encoding: .windowsCP1252) ?? String(data: data, encoding: .isoLatin1) {
            self.savedText = text
            self.encoding = String(data: data, encoding: .windowsCP1252) != nil ? .windowsCP1252 : .isoLatin1
        } else {
            // Unreadable: show nothing and never write, so the file can't be wiped by an auto-save.
            self.savedText = ""
            readOnly = true
        }
        self.isReadOnly = readOnly
        self.diskDate = Self.modificationDate(url)
    }

    static func modificationDate(_ url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    /// True when another program (e.g. terminal Vim) has saved the file since we last read or wrote it.
    var changedOnDisk: Bool {
        guard let d = Self.modificationDate(url) else { return false }
        return diskDate.map { d > $0 } ?? true
    }

    func markDiskSeen() { diskDate = Self.modificationDate(url) }

    /// Takes the file's current contents from disk.
    func reloadFromDisk() {
        if isImage {
            diskDate = Self.modificationDate(url)
            diskRevision += 1
            return
        }
        guard let text = try? String(contentsOf: url, encoding: encoding) else { return }
        diskDate = Self.modificationDate(url)
        guard text != self.text else { savedText = text; isDirty = false; return }
        savedText = text
        isDirty = false
        diskRevision += 1
    }

    func save() throws {
        guard !isReadOnly, isDirty else { return }
        let t = text
        try t.write(to: url, atomically: true, encoding: encoding)
        savedText = t
        isDirty = false
        diskDate = Self.modificationDate(url)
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
    @Published private(set) var buildDiagnostics: [URL: [Diagnostic]] = [:] { didSet { diagCache.removeAll() } }
    @Published private(set) var liveDiagnostics: [URL: [Diagnostic]] = [:] { didSet { diagCache.removeAll() } }

    /// Merged diagnostics per file and the totals, computed once per change instead of on every redraw:
    /// the toolbar and every sidebar row read them, and a file can have thousands of warnings.
    private struct DiagCache {
        var perFile: [URL: [Diagnostic]] = [:]
        var all: [Diagnostic]?
        var errors = 0, warnings = 0
        var showWarnings = false
        mutating func removeAll() { perFile = [:]; all = nil }
    }
    private var diagCache = DiagCache()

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
        // Pick up edits made in other editors: check when the app becomes active and every 1.5 s.
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.checkForExternalChanges() }
            .store(in: &cancellables)
        Timer.publish(every: 1.5, on: .main, in: .common).autoconnect()
            .sink { [weak self] _ in self?.checkForExternalChanges() }
            .store(in: &cancellables)
    }

    /// Reloads files another program saved. Unsaved edits here win, with a note in the console.
    func checkForExternalChanges() {
        for doc in openDocuments where !doc.isReadOnly && doc.changedOnDisk {
            if doc.isDirty {
                doc.markDiskSeen()
                appendConsole("\(doc.name) changed on disk, but it has unsaved edits here; keeping the editor's version.\n",
                              source: .ide, level: .warning)
                continue
            }
            doc.reloadFromDisk()
            buildDiagnostics[doc.url] = nil
            clangd.change(doc.url, text: doc.savedText)
            appendConsole("Reloaded \(doc.name): it was changed in another editor.\n", source: .ide)
            scheduleLiveReload()
        }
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
        // Test instances (PEBBLECODE_NO_AUTORUN) never touch the emulator another instance is using.
        let autorun = ProcessInfo.processInfo.environment["PEBBLECODE_NO_AUTORUN"] == nil
        if autorun && emulatorUp {
            stats.ensureRunning(platform: platform.rawValue, appElf: appElf)
            startLogs()
        }
        // compile-commands runs `waf configure`, which must not overlap a build (both write build/c4che).
        if FileManager.default.fileExists(atPath: root.appendingPathComponent("src/c").path) {
            await clangd.start(projectRoot: root, platform: platform.rawValue)
            for doc in openDocuments { clangd.open(doc.url, text: doc.text) }
        }
        if autorun && liveReload && Toolchain.shared.isReady && projectURL == root { run(userInitiated: false) }
    }

    func closeProject() async {
        saveAll()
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
        if !doc.isImage { clangd.open(url, text: doc.text) }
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

    /// Called on every keystroke, so only cheap work happens here; comparing the whole file with the
    /// saved copy and sending it to clangd wait for a pause in typing (completion and parameter-hint
    /// requests send clangd the current text themselves, so they never see a stale copy).
    func documentDidChange(_ doc: EditorDocument) {
        if !doc.isDirty { doc.isDirty = true }
        // Build errors for this file are stale once it's edited.
        if buildDiagnostics[doc.url] != nil { buildDiagnostics[doc.url] = nil }
        pendingChanges[doc.url] = doc
        changeFlush?.invalidate()
        changeFlush = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.flushPendingChanges() }
        }
        scheduleLiveReload()
    }

    private var pendingChanges: [URL: EditorDocument] = [:]
    private var changeFlush: Timer?

    func flushPendingChanges() {
        changeFlush?.invalidate()
        changeFlush = nil
        let docs = pendingChanges.values
        pendingChanges.removeAll()
        for doc in docs {
            let text = doc.text
            let dirty = text != doc.savedText
            if doc.isDirty != dirty { doc.isDirty = dirty }
            clangd.change(doc.url, text: text)
        }
    }

    func saveAll() {
        flushPendingChanges()
        for doc in openDocuments where doc.isDirty {
            do { try doc.save() } catch { appendConsole("Couldn't save \(doc.name): \(error.localizedDescription)\n", source: .ide, level: .error) }
        }
    }

    func save() {
        saveAll()
        if liveReload, phase != .idle || emulatorUp { scheduleLiveReload(delay: 0.1) }
    }

    /// Warnings are hidden unless turned on in Settings: only errors that break the build are shown.
    static var showWarnings: Bool { UserDefaults.standard.bool(forKey: "showWarnings") }

    private func checkWarningSetting() {
        let show = Self.showWarnings
        if diagCache.showWarnings != show { diagCache.removeAll(); diagCache.showWarnings = show }
    }

    func diagnostics(for url: URL) -> [Diagnostic] {
        checkWarningSetting()
        if let cached = diagCache.perFile[url] { return cached }
        let build = buildDiagnostics[url] ?? []
        let buildLines = Set(build.map(\.line))
        var all = build + (liveDiagnostics[url] ?? []).filter { !buildLines.contains($0.line) }
        if !diagCache.showWarnings { all.removeAll { $0.severity != .error } }
        diagCache.perFile[url] = all
        return all
    }

    var errorCount: Int { _ = allDiagnostics; return diagCache.errors }
    var warningCount: Int { _ = allDiagnostics; return diagCache.warnings }
    var allDiagnostics: [Diagnostic] {
        checkWarningSetting()
        if let all = diagCache.all { return all }
        let all = Set(buildDiagnostics.keys).union(liveDiagnostics.keys).flatMap { diagnostics(for: $0) }
        diagCache.all = all
        diagCache.errors = all.reduce(0) { $0 + ($1.severity == .error ? 1 : 0) }
        diagCache.warnings = all.reduce(0) { $0 + ($1.severity == .warning ? 1 : 0) }
        return all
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

    private var breakpointSync: Task<Void, Never>?

    func moveBreakpoints(in url: URL, from line: Int, delta: Int) {
        guard delta != 0, let set = breakpoints[url], !set.isEmpty else { return }
        let moved = Set(set.compactMap { $0 >= line ? ($0 + delta >= line ? $0 + delta : nil) : $0 })
        guard moved != set else { return }
        breakpoints[url] = moved.isEmpty ? nil : moved
        persistBreakpoints()
        // The debugger has them by line number: move them there too, once typing pauses.
        breakpointSync?.cancel()
        breakpointSync = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, !Task.isCancelled, self.debugger.isAttached else { return }
            await self.debugger.setBreakpoints(self.allBreakpoints)
        }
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
        guard liveReload, ProcessInfo.processInfo.environment["PEBBLECODE_NO_AUTORUN"] == nil, projectURL != nil, phase != .idle || lastBuild != nil else { return }
        liveReloadTask?.cancel()
        liveReloadTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            self.flushPendingChanges()
            // Wait until clangd has checked the latest text, so we never build a half-typed line.
            let t0 = CACurrentMediaTime()
            await self.clangd.waitUntilCurrent(self.openDocuments.map(\.url))
            guard !Task.isCancelled else { return }
            // clangd sometimes never reports on the very latest text; then the compiler decides instead
            // (a failed build shows its errors and leaves the running app alone) rather than live
            // preview silently stopping.
            let current = self.clangd.isCurrent(self.openDocuments.map(\.url))
            if !current {
                PerfLog.note("live: clangd behind (\(self.clangd.staleness(self.openDocuments.map(\.url)))), building anyway", since: t0)
                self.clangd.resyncStale(self.openDocuments.map(\.url))
            }
            // Don't rebuild while the code has errors clangd knows about for the text it has checked.
            let liveErrors = self.liveDiagnostics.filter { $0.value.contains { $0.severity == .error } }
            if current, !liveErrors.isEmpty { PerfLog.note("live: errors in \(liveErrors.keys.map(\.lastPathComponent))", since: t0); return }
            if self.debugger.state == .paused { return }
            PerfLog.note("live: rebuilding", since: t0)
            self.saveAll()
            self.run(userInitiated: false)
        }
    }

    /// `userInitiated`: ⌘R / the Run button. Background live-preview builds never move the cursor.
    func run(userInitiated: Bool = true) {
        guard projectURL != nil else { return }
        if isBusy { runAgain = true; return }
        Task { await runPipeline(reveal: userInitiated) }
    }

    func buildOnly() {
        guard projectURL != nil, !isBusy else { return }
        Task {
            saveAll()
            _ = await build(reveal: true)
            if phase == .building { phase = lastBuild?.succeeded == true ? .idle : .failed }
        }
    }

    private func runPipeline(reveal: Bool) async {
        saveAll()
        guard await build(reveal: reveal) else {
            phase = .failed
            runAgain = false
            return
        }
        await install()
        if runAgain {
            runAgain = false
            run(userInitiated: false)
        }
    }

    private func build(reveal: Bool) async -> Bool {
        guard let root = projectURL, let pebble = Toolchain.shared.pebble else {
            alert("Pebble SDK not found", "Install it with: uv tool install pebble-tool && pebble sdk install latest")
            return false
        }
        phase = .building
        let textAtStart = Dictionary(uniqueKeysWithValues: openDocuments.map { ($0.url, $0.text) })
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
                self.lastDiagnosticWasHiddenWarning = d.severity != .error && !Self.showWarnings
                if !(diags[d.file] ?? []).contains(where: { $0.line == d.line && $0.message == d.message }) {
                    diags[d.file, default: []].append(d)
                }
                if d.severity == .error || Self.showWarnings {
                    self.appendConsole(line + "\n", source: .build, level: d.severity == .error ? .error : .warning)
                }
            } else if !Self.isBuildNoise(line), !self.isHiddenWarningContext(line) {
                self.appendConsole(line + "\n", source: .build)
            }
        }
        // Drop results for files edited while this build ran: their line numbers no longer match.
        for (url, text) in textAtStart where openDocuments.first(where: { $0.url == url })?.text != text {
            diags[url] = nil
        }
        buildDiagnostics = diags
        let all = diags.values.joined()
        let ok = status == 0
        lastBuild = BuildResult(succeeded: ok, duration: Date().timeIntervalSince(started),
                                errors: all.filter { $0.severity == .error }.count,
                                warnings: all.filter { $0.severity == .warning }.count)
        // A clean build of text clangd hasn't reported on yet proves its old errors are gone.
        if ok {
            for (url, text) in textAtStart where openDocuments.first(where: { $0.url == url })?.text == text
                && !clangd.isCurrent([url]) && liveDiagnostics[url]?.contains(where: { $0.severity == .error }) == true {
                liveDiagnostics[url] = liveDiagnostics[url]?.filter { $0.severity != .error }
            }
        }
        if let report = BuildMemoryReport.parse(buildLog, platform: platform.rawValue) { stats.buildReport = report }
        statusText = ok ? "Build Succeeded" : "Build Failed"
        appendConsole(ok ? "Build succeeded in \(String(format: "%.1f", lastBuild!.duration))s\n" : "Build failed\n",
                      source: .build, level: ok ? .success : .error)
        if reveal && !ok && !all.isEmpty { revealFirstIssue() }
        return ok
    }

    /// Source excerpts gcc prints under a diagnostic ("  11 |  code", "     |  ^~~"); dropped after hidden warnings.
    private var lastDiagnosticWasHiddenWarning = false
    private func isHiddenWarningContext(_ line: String) -> Bool {
        guard lastDiagnosticWasHiddenWarning else { return false }
        if line.range(of: #"^\s*\d*\s*\|"#, options: .regularExpression) != nil || line.contains("note:") { return true }
        lastDiagnosticWasHiddenWarning = false
        return false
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
        } else { source = .system; text = message }   // the firmware truncates its own file names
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
