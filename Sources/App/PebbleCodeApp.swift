import SwiftUI
import AppKit

@main
struct PebbleCodeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var workspace = Workspace.shared

    var body: some Scene {
        Window("Pebble Code", id: "main") {
            MainWindow()
                .environmentObject(workspace)
                .frame(minWidth: 760, minHeight: 460)
        }
        .windowToolbarStyle(.unified(showsTitle: true))
        .defaultSize(width: 1480, height: 920)
        .commands { PebbleCodeCommands(workspace: workspace) }

        Window("Watch Preview", id: "watch-fullscreen") {
            FullScreenWatchView()
                .environmentObject(workspace)
                .frame(minWidth: 500, minHeight: 500)
        }
        .defaultSize(width: 1100, height: 900)

        Window("Developer Documentation", id: "docs") {
            DocsWindow()
        }
        .defaultSize(width: 1180, height: 820)
        .keyboardShortcut("0", modifiers: [.command, .shift])

        Settings {
            SettingsView()
                .environmentObject(workspace)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Writing to a child process that just died (clangd, gdb) must not kill the app.
        signal(SIGPIPE, SIG_IGN)
        if let url = Bundle.main.url(forResource: "VT323-Regular", withExtension: "ttf") {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
        SDKSymbols.shared.load()
        Task { @MainActor in
            let docs = DocsStore.shared
            docs.loadIfAvailable()
            // One-time download so the reference works offline from then on.
            if docs.state == .notDownloaded { docs.download() }
        }
        Automation.install()
        if let last = UserDefaults.standard.string(forKey: "lastProject"),
           FileManager.default.fileExists(atPath: last + "/package.json"),
           ProcessInfo.processInfo.environment["PEBBLECODE_NO_RESTORE"] == nil {
            // A folder handed over at launch (`open -a "Pebble Code" <folder>`, Finder) arrives just after
            // this; give it a moment, and let it win over reopening the last project.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self, !self.openedRequestedProject else { return }
                MainActor.assumeIsolated { Workspace.shared.openProject(URL(fileURLWithPath: last)) }
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// `open -a "Pebble Code" <folder>`, a folder dropped on the Dock icon, or a file inside a project:
    /// opens the enclosing Pebble project (the folder with package.json), then the file.
    /// Set when a project folder was handed to the app, so the launch-time restore stands aside.
    private var openedRequestedProject = false

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first?.standardizedFileURL else { return }
        var dir = url
        var isDir: ObjCBool = false
        if !(FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue) {
            dir = url.deletingLastPathComponent()
        }
        while dir.path != "/" && !FileManager.default.fileExists(atPath: dir.appendingPathComponent("package.json").path) {
            dir = dir.deletingLastPathComponent()
        }
        guard dir.path != "/" else { return }
        openedRequestedProject = true
        MainActor.assumeIsolated {
            let ws = Workspace.shared
            if ws.projectURL?.standardizedFileURL != dir { ws.openProject(dir) }
            if url != dir, !isDir.boolValue { ws.open(url) }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Like Xcode: quitting keeps your edits instead of dropping unsaved files.
        MainActor.assumeIsolated {
            Workspace.shared.saveAll()
            Workspace.shared.shutdown()
        }
    }
}

struct PebbleCodeCommands: Commands {
    @ObservedObject var workspace: Workspace
    @AppStorage("vimMode") private var vimMode = true
    @AppStorage("editorTheme") private var themeID = ThemeLibrary.defaultID
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Watchface…") { NotificationCenter.default.post(name: .showNewProject, object: nil) }
                .keyboardShortcut("n", modifiers: [.command, .shift])
            Button("Open Project…") { openPanel() }
                .keyboardShortcut("o")
            Menu("Open Recent") {
                ForEach(workspace.recentProjects, id: \.self) { url in
                    Button(url.lastPathComponent) { workspace.openProject(url) }
                }
            }
        }
        CommandGroup(replacing: .saveItem) {
            Button("Save") { workspace.save() }.keyboardShortcut("s")
            Button("Save Screenshot of Watch") { workspace.saveScreenshot() }
                .keyboardShortcut("s", modifiers: [.command, .control])
                .disabled(workspace.vnc.image == nil)
        }
        CommandMenu("Product") {
            Button("Run") { workspace.run() }.keyboardShortcut("r")
                .disabled(workspace.projectURL == nil)
            Button("Build") { workspace.buildOnly() }.keyboardShortcut("b")
                .disabled(workspace.projectURL == nil)
            Button("Stop") { workspace.stop() }.keyboardShortcut(".")
            Divider()
            Button("Clean Build Folder") { workspace.clean() }.keyboardShortcut("k", modifiers: [.command, .shift])
            Divider()
            Toggle("Live Preview", isOn: $workspace.liveReload)
                .keyboardShortcut("l", modifiers: [.command, .option])
            Toggle("Debug Build (no optimisation)", isOn: $workspace.debugBuild)
            Divider()
            Menu("Destination") {
                ForEach(workspace.targetPlatforms) { p in
                    Button("\(p.watchName) (\(p.rawValue))") { workspace.switchPlatform(p) }
                }
            }
        }
        CommandMenu("Debug") {
            Button(workspace.debugger.state == .paused ? "Continue" : "Pause") {
                workspace.debugger.state == .paused ? workspace.debugger.resume() : workspace.debugger.pause()
            }
            .keyboardShortcut("y", modifiers: [.command, .control])
            .disabled(!workspace.debugger.isAttached)
            Button("Step Over") { workspace.debugger.stepOver() }
                .keyboardShortcut(KeyEquivalent(Character(UnicodeScalar(NSF6FunctionKey)!)), modifiers: [])
                .disabled(workspace.debugger.state != .paused)
            Button("Step Into") { workspace.debugger.stepInto() }
                .keyboardShortcut(KeyEquivalent(Character(UnicodeScalar(NSF7FunctionKey)!)), modifiers: [])
                .disabled(workspace.debugger.state != .paused)
            Button("Step Out") { workspace.debugger.stepOut() }
                .keyboardShortcut(KeyEquivalent(Character(UnicodeScalar(NSF8FunctionKey)!)), modifiers: [])
                .disabled(workspace.debugger.state != .paused)
            Divider()
            Button("Relaunch App (Debug from main)") { workspace.relaunch() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            Button("Attach Debugger") { Task { await workspace.attachDebugger() } }
                .disabled(workspace.debugger.isAttached || workspace.projectKind != .c)
            Button("Detach Debugger") { Task { await workspace.debugger.detach() } }
                .disabled(!workspace.debugger.isAttached)
            Divider()
            Button(workspace.breakpointsActive ? "Deactivate Breakpoints" : "Activate Breakpoints") {
                workspace.setBreakpointsActive(!workspace.breakpointsActive)
            }
            .keyboardShortcut("y")
            Button("Toggle Breakpoint at Current Line") {
                NotificationCenter.default.post(name: .toggleBreakpointAtCursor, object: nil)
            }
            .keyboardShortcut("\\")
        }
        CommandMenu("Watch") {
            Button("Back") { workspace.vnc.press(.back) }.keyboardShortcut(.leftArrow, modifiers: [.control, .option])
            Button("Up") { workspace.vnc.press(.up) }.keyboardShortcut(.upArrow, modifiers: [.control, .option])
            Button("Select") { workspace.vnc.press(.select) }.keyboardShortcut(.rightArrow, modifiers: [.control, .option])
            Button("Down") { workspace.vnc.press(.down) }.keyboardShortcut(.downArrow, modifiers: [.control, .option])
            Divider()
            Button("Full-Screen Preview") { openWindow(id: "watch-fullscreen") }
                .keyboardShortcut("f", modifiers: [.command, .option])
            Divider()
            Button("Shake (Tap)") { workspace.emulatorCommand(["emu-tap"]) }
            Button("Open App Settings Page") { workspace.emulatorCommand(["emu-app-config"]) }
            Divider()
            Button("Shut Down Emulator") { workspace.stop() }
        }
        CommandGroup(after: .sidebar) {
            Button(workspace.showNavigator ? "Hide Navigator" : "Show Navigator") { workspace.showNavigator.toggle() }
                .keyboardShortcut("0")
            Button(workspace.showDebugArea ? "Hide Debug Area" : "Show Debug Area") { workspace.showDebugArea.toggle() }
                .keyboardShortcut("y", modifiers: [.command, .shift])
            Button(workspace.showInspector ? "Hide Watch & Stats" : "Show Watch & Stats") { workspace.showInspector.toggle() }
                .keyboardShortcut(.return, modifiers: [.command, .option])
        }
        CommandMenu("Editor") {
            Toggle("Vim Mode", isOn: $vimMode)
                .keyboardShortcut("v", modifiers: [.command, .option, .shift])
            Picker("Theme", selection: $themeID) {
                ForEach(IDETheme.Family.allCases, id: \.self) { family in
                    Section(family.rawValue) {
                        ForEach(ThemeLibrary.all.filter { $0.family == family }) { t in
                            Text(t.followsSystem ? "Xcode (Match System)" : t.name).tag(t.id)
                        }
                    }
                }
            }
            Divider()
            Button("Toggle Comment") { NotificationCenter.default.post(name: .toggleComment, object: nil) }
                .keyboardShortcut("/", modifiers: [.command])
            Divider()
            Button("Jump to Definition") { NotificationCenter.default.post(name: .jumpToDefinition, object: nil) }
                .keyboardShortcut("j", modifiers: [.command, .control])
            Button("Show Completions") { NotificationCenter.default.post(name: .showCompletions, object: nil) }
                .keyboardShortcut(.space, modifiers: [.control])
            Button("Quick Help for Symbol at Cursor") { NotificationCenter.default.post(name: .showQuickHelp, object: nil) }
                .keyboardShortcut("/", modifiers: [.command, .control])
            Button("Developer Documentation") { NotificationCenter.default.post(name: .openDocs, object: nil) }
            Button("Jump to First Issue") { workspace.revealFirstIssue() }
                .keyboardShortcut("'", modifiers: [.command])
        }
    }

    private func openPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Open"
        panel.message = "Choose a Pebble project folder (it contains package.json)."
        if panel.runModal() == .OK, let url = panel.url { workspace.openProject(url) }
    }
}

extension Notification.Name {
    static let openDocs = Notification.Name("PebbleCodeOpenDocs")
    static let showQuickHelp = Notification.Name("PebbleCodeShowQuickHelp")
    static let showNewProject = Notification.Name("PebbleCodeShowNewProject")
    static let toggleBreakpointAtCursor = Notification.Name("PebbleCodeToggleBreakpoint")
    static let jumpToDefinition = Notification.Name("PebbleCodeJumpToDefinition")
    static let showCompletions = Notification.Name("PebbleCodeShowCompletions")
    /// Presses a watch button through the preview (object: "up", "down", "select" or "back").
    static let pressWatchButton = Notification.Name("PebbleCodePressWatchButton")
    /// Comments or uncomments the selected lines in the visible editor (⌘/), in any Vim mode.
    static let toggleComment = Notification.Name("PebbleCodeToggleComment")
}
