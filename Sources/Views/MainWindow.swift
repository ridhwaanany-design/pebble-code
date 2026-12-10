import SwiftUI

struct MainWindow: View {
    @EnvironmentObject var workspace: Workspace
    @State private var showNewProject = false
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @Environment(\.openWindow) private var openWindow
    @State private var hostWindow: NSWindow?
    @AppStorage("editorTheme") private var themeName = "system"
    private var palette: IDEPalette? { IDEPalette.current(theme: themeName) }

    /// The welcome screen is a compact, centred window (like Xcode's); projects get the full editor size.
    private func fitWindow(animated: Bool) {
        guard let window = hostWindow, let screen = window.screen ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        if workspace.projectURL == nil {
            if window.frame.width > 900 { UserDefaults.standard.set(NSStringFromRect(window.frame), forKey: "editorFrame") }
            window.minSize = NSSize(width: 760, height: 460)
            let size = NSSize(width: 860, height: 520)
            let frame = NSRect(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2, width: size.width, height: size.height)
            resize(window, to: frame, animated: animated)
        } else {
            window.minSize = NSSize(width: 1100, height: 680)
            var frame = NSRectFromString(UserDefaults.standard.string(forKey: "editorFrame") ?? "")
            if frame.width < 1100 || !visible.intersects(frame) {
                let size = NSSize(width: min(1480, visible.width - 40), height: min(920, visible.height - 40))
                frame = NSRect(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2, width: size.width, height: size.height)
            }
            if window.frame.width < 1000 { resize(window, to: frame, animated: animated) }
        }
    }

    /// NSWindow's own animated setFrame blocks the app until the animation ends (up to a second for
    /// the welcome-to-editor resize); the animator proxy runs it in the background, and briefly.
    private func resize(_ window: NSWindow, to frame: NSRect, animated: Bool) {
        guard animated else { window.setFrame(frame, display: true); return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            window.animator().setFrame(frame, display: true)
        }
    }

    var body: some View {
        Group {
            if workspace.projectURL == nil {
                WelcomeView(showNewProject: $showNewProject)
                    .navigationTitle("")
            } else {
                projectWindow
            }
        }
        .background(WindowAccessor { window in
            hostWindow = window
            fitWindow(animated: false)
        })
        .onChange(of: workspace.projectURL) { _, _ in fitWindow(animated: true) }
        .idePalette(palette)
        .sheet(isPresented: $showNewProject) { NewProjectSheet().idePalette(palette) }
        .onReceive(NotificationCenter.default.publisher(for: .showNewProject)) { _ in showNewProject = true }
        .onReceive(NotificationCenter.default.publisher(for: .openDocs)) { _ in openWindow(id: "docs") }
    }

    private var projectWindow: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            NavigatorView()
                .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 360)
        } detail: {
            VerticalSplit(showBottom: workspace.showDebugArea) {
                EditorArea()
            } bottom: {
                DebugArea()
            }
            .animation(.snappy(duration: 0.22), value: workspace.showDebugArea)
            .inspector(isPresented: $workspace.showInspector) {
                InspectorPane()
                    .inspectorColumnWidth(min: 300, ideal: 340, max: 460)
            }
        }
        .navigationTitle(workspace.projectName)
        .navigationSubtitle(workspace.currentDocument?.name ?? "")
        .toolbar { MainToolbar() }
        .toolbarBackground(palette.map { AnyShapeStyle($0.window) } ?? AnyShapeStyle(.bar), for: .windowToolbar)
        .toolbarBackgroundVisibility(palette == nil ? .automatic : .visible, for: .windowToolbar)
        .onChange(of: workspace.showNavigator) { _, show in
            withAnimation { columnVisibility = show ? .all : .detailOnly }
        }
        .onChange(of: columnVisibility) { _, v in
            let shown = v != .detailOnly
            if workspace.showNavigator != shown { workspace.showNavigator = shown }
        }
    }
}

// MARK: - Toolbar

struct MainToolbar: ToolbarContent {
    @EnvironmentObject var workspace: Workspace

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button { workspace.run() } label: { Label("Run", systemImage: "play.fill") }
                .help("Build and run on the emulator (⌘R)")
                .disabled(workspace.isBusy)
            Button { workspace.stop() } label: { Label("Stop", systemImage: "stop.fill") }
                .help("Stop the app and shut down the emulator (⌘.)")
                .disabled(workspace.phase == .idle && !workspace.debugger.isAttached)
            Button { workspace.liveReload.toggle() } label: {
                Label("Live Preview", systemImage: workspace.liveReload ? "bolt.fill" : "bolt.slash")
                    .foregroundStyle(workspace.liveReload ? Color.accentColor : .secondary)
            }
            .help(workspace.liveReload ? "Live preview is on: the watch updates as you type (⌥⌘L)" : "Live preview is off (⌥⌘L)")
            Button { workspace.setBreakpointsActive(!workspace.breakpointsActive) } label: {
                Label { Text("Breakpoints") } icon: {
                    BreakpointGlyph()
                        .fill(workspace.breakpointsActive ? Color.accentColor : Color.secondary.opacity(0.6))
                        .frame(width: 17, height: 11)
                }
            }
            .help(workspace.breakpointsActive ? "Breakpoints are active (⌘Y)" : "Breakpoints are off (⌘Y)")
        }
        ToolbarItem(placement: .principal) {
            ActivityView()
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button { NotificationCenter.default.post(name: .openDocs, object: nil) } label: {
                Label("Documentation", systemImage: "book")
            }
            .help("Pebble SDK documentation (⇧⌘0). ⌥-click a symbol in the editor for Quick Help.")
            Button { withAnimation { workspace.showDebugArea.toggle() } } label: {
                Label("Debug Area", systemImage: "rectangle.bottomthird.inset.filled")
            }
            .help("Show or hide the debug area (⇧⌘Y)")
            Button { workspace.showInspector.toggle() } label: {
                Label("Watch & Stats", systemImage: "sidebar.right")
            }
            .help("Show or hide the watch and live stats (⌥⌘↩)")
        }
    }
}

/// Xcode's centre "activity viewer": scheme › destination, then status, progress and issue counts.
struct ActivityView: View {
    @EnvironmentObject var workspace: Workspace
    @ObservedObject var debugger = Workspace.shared.debugger

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: workspace.projectKind == .alloy ? "curlybraces" : "applewatch.watchface")
                    .foregroundStyle(.secondary)
                Text(workspace.projectName).fontWeight(.medium)
                Image(systemName: "chevron.compact.right").foregroundStyle(.tertiary)
                Menu {
                    ForEach(workspace.targetPlatforms) { p in
                        Button {
                            workspace.switchPlatform(p)
                        } label: {
                            if p == workspace.platform { Label(p.watchName, systemImage: "checkmark") } else { Text(p.watchName) }
                        }
                    }
                } label: {
                    Label(workspace.platform.watchName, systemImage: workspace.platform.isRound ? "applewatch.radiowaves.left.and.right" : "applewatch")
                        .labelStyle(.titleAndIcon)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            }
            .padding(.horizontal, 12)
            .frame(maxHeight: .infinity)

            Divider().padding(.vertical, 7)

            HStack(spacing: 8) {
                statusIcon
                Text(statusLine)
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
                    .contentTransition(.opacity)
                Spacer(minLength: 8)
                if workspace.errorCount > 0 {
                    Button { workspace.revealFirstIssue() } label: {
                        Label("\(workspace.errorCount)", systemImage: "xmark.octagon.fill")
                            .foregroundStyle(.red)
                    }
                    .buttonStyle(.plain)
                    .help("Jump to the first error (⌘')")
                }
                if workspace.warningCount > 0 {
                    Button { workspace.revealFirstIssue() } label: {
                        Label("\(workspace.warningCount)", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.yellow)
                    }
                    .buttonStyle(.plain)
                }
            }
            .labelStyle(.titleAndIcon)
            .padding(.horizontal, 12)
            .frame(width: 330)
        }
        .font(.system(size: 12))
        .frame(height: 26)
        // No background of our own: the toolbar already draws the capsule (two shapes = double edges).
        .overlay(alignment: .bottom) {
            if workspace.isBusy {
                // A thin line along the bottom edge of the toolbar's capsule (which is taller than this
                // view), kept clear of its rounded ends, like Xcode's activity viewer.
                ActivityBar()
                    .padding(.horizontal, 18)
                    .offset(y: 3.5)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: workspace.phase)
    }

    private var statusLine: String {
        if debugger.state == .paused { return "Paused · \(debugger.stopReason)" }
        if let b = workspace.lastBuild, workspace.phase == .failed, !b.succeeded {
            return "Build Failed · \(Self.timeFormatter.string(from: b.date))"
        }
        if workspace.phase == .running, let b = workspace.lastBuild {
            return "Running · Built in \(String(format: "%.1f", b.duration))s"
        }
        return workspace.statusText
    }

    @ViewBuilder private var statusIcon: some View {
        if debugger.state == .paused {
            Image(systemName: debugger.crashed ? "exclamationmark.octagon.fill" : "pause.circle.fill")
                .foregroundStyle(debugger.crashed ? .red : .orange)
        } else {
            switch workspace.phase {
            case .building, .installing, .attaching:
                ProgressView().controlSize(.small).scaleEffect(0.7).frame(width: 14, height: 14)
            case .running:
                Image(systemName: "circle.fill").foregroundStyle(.green).font(.system(size: 8))
            case .failed:
                Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
            case .idle:
                Image(systemName: workspace.lastBuild?.succeeded == true ? "checkmark.circle.fill" : "circle.dotted")
                    .foregroundStyle(workspace.lastBuild?.succeeded == true ? .green : .secondary)
            }
        }
    }

    static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.timeStyle = .short
        return f
    }()
}

/// Xcode's breakpoint tag: a rounded rectangle with a pointed right edge.
struct BreakpointGlyph: Shape {
    func path(in r: CGRect) -> Path {
        let tip = min(r.height / 2, r.width * 0.3)
        let radius: CGFloat = 2
        var p = Path()
        p.move(to: CGPoint(x: r.minX + radius, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX - tip, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.midY))
        p.addLine(to: CGPoint(x: r.maxX - tip, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX + radius, y: r.maxY))
        p.addQuadCurve(to: CGPoint(x: r.minX, y: r.maxY - radius), control: CGPoint(x: r.minX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX, y: r.minY + radius))
        p.addQuadCurve(to: CGPoint(x: r.minX + radius, y: r.minY), control: CGPoint(x: r.minX, y: r.minY))
        p.closeSubpath()
        return p
    }
}

/// Hands the hosting NSWindow to SwiftUI code once the view is in a window.
struct WindowAccessor: NSViewRepresentable {
    var onWindow: (NSWindow) -> Void
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async { if let w = v.window { onWindow(w) } }
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Indeterminate progress: a short accent segment sliding along a faint 2 pt track.
struct ActivityBar: View {
    var body: some View {
        TimelineView(.animation) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            GeometryReader { g in
                let w = g.size.width
                let seg = max(40, w * 0.28)
                let p = t.truncatingRemainder(dividingBy: 1.3) / 1.3
                let x = -seg + (w + seg) * (0.5 - cos(p * .pi) / 2)
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    Capsule().fill(Color.accentColor).frame(width: seg).offset(x: x)
                }
                .clipShape(Capsule())
            }
        }
        .frame(height: 2)
        .allowsHitTesting(false)
    }
}
