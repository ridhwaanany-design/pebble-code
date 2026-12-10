import SwiftUI

struct DebugArea: View {
    @EnvironmentObject var workspace: Workspace
    @ObservedObject var debugger = Workspace.shared.debugger

    var body: some View {
        VStack(spacing: 0) {
            DebugBar()
            Divider()
            if debugger.state == .paused {
                HorizontalPanes(panes: [
                    .init(id: "stack", minWidth: 170, view: AnyView(CallStackView())),
                    .init(id: "variables", minWidth: 240, view: AnyView(VariablesView())),
                    .init(id: "console", minWidth: 280, view: AnyView(ConsoleView())),
                ])
            } else {
                ConsoleView()
            }
        }
        .chrome(.surface, fallback: Color(nsColor: .textBackgroundColor).opacity(0.4))
    }
}

struct DebugBar: View {
    @EnvironmentObject var workspace: Workspace
    @ObservedObject var debugger = Workspace.shared.debugger

    var body: some View {
        HStack(spacing: 2) {
            Button { withAnimation { workspace.showDebugArea = false } } label: {
                Image(systemName: "rectangle.bottomthird.inset.filled")
            }
            .help("Hide the debug area (⇧⌘Y)")
            Divider().frame(height: 14).padding(.horizontal, 4)
            Button { workspace.setBreakpointsActive(!workspace.breakpointsActive) } label: {
                BreakpointGlyph()
                    .fill(workspace.breakpointsActive ? Color.accentColor : Color.secondary.opacity(0.6))
                    .frame(width: 15, height: 10)
            }
            .help(workspace.breakpointsActive ? "Deactivate breakpoints (⌘Y)" : "Activate breakpoints (⌘Y)")
            Button { debugger.state == .paused ? debugger.resume() : debugger.pause() } label: {
                Image(systemName: debugger.state == .paused ? "play.fill" : "pause.fill")
            }
            .disabled(!debugger.isAttached || debugger.state == .attaching)
            .help(debugger.state == .paused ? "Continue (⌃⌘Y)" : "Pause (⌃⌘Y)")
            Button { debugger.stepOver() } label: { Image(systemName: "arrow.turn.down.right") }
                .disabled(debugger.state != .paused).help("Step over (F6)")
            Button { debugger.stepInto() } label: { Image(systemName: "arrow.down.to.line") }
                .disabled(debugger.state != .paused).help("Step into (F7)")
            Button { debugger.stepOut() } label: { Image(systemName: "arrow.up.to.line") }
                .disabled(debugger.state != .paused).help("Step out (F8)")
            Divider().frame(height: 14).padding(.horizontal, 4)
            Button { workspace.relaunch() } label: { Image(systemName: "arrow.clockwise") }
                .disabled(workspace.projectURL == nil || workspace.isBusy)
                .help("Relaunch the app so breakpoints in init and main are hit (⇧⌘R)")

            if debugger.state == .paused {
                HStack(spacing: 6) {
                    Image(systemName: debugger.crashed ? "exclamationmark.octagon.fill" : "pause.circle.fill")
                        .foregroundStyle(debugger.crashed ? .red : .orange)
                    Text(debugger.stopReason).fontWeight(.medium)
                    if let f = debugger.frames.first(where: { $0.level == debugger.selectedFrame }) {
                        Text("in \(f.function)")
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.leading, 10)
                .transition(.opacity)
            } else if debugger.isAttached {
                Label("Debugger attached", systemImage: "ant.fill")
                    .foregroundStyle(.secondary)
                    .padding(.leading, 10)
            } else if workspace.projectKind == .alloy {
                Label("JavaScript: use console.log, output appears in the console", systemImage: "info.circle")
                    .foregroundStyle(.secondary).padding(.leading, 10)
            }
            Spacer()
        }
        .buttonStyle(DebugBarButtonStyle())
        .font(.system(size: 12))
        .padding(.horizontal, 6)
        .frame(height: 28)
        .chrome(.panel, fallback: .bar)
        .animation(.easeInOut(duration: 0.15), value: debugger.state)
    }
}

struct DebugBarButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(isEnabled ? Color.primary.opacity(0.85) : Color.secondary.opacity(0.45))
            .frame(width: 26, height: 22)
            .background(RoundedRectangle(cornerRadius: 5)
                .fill(configuration.isPressed ? Color.primary.opacity(0.14) : (hovering && isEnabled ? Color.primary.opacity(0.07) : .clear)))
            .onHover { hovering = $0 }
    }
}

// MARK: - Call stack

struct CallStackView: View {
    @ObservedObject var debugger = Workspace.shared.debugger

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader(title: "Call Stack", symbol: "list.bullet.indent")
            if debugger.state == .paused {
                List(selection: Binding(get: { debugger.selectedFrame }, set: { if let l = $0 { debugger.selectFrame(l) } })) {
                    ForEach(debugger.frames) { f in
                        HStack(spacing: 6) {
                            Text("\(f.level)")
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(.tertiary)
                                .frame(width: 14, alignment: .trailing)
                            Image(systemName: f.isApp ? "person.crop.square.fill" : "gearshape.fill")
                                .foregroundStyle(f.isApp ? Color.accentColor : .secondary)
                                .font(.system(size: 11))
                            VStack(alignment: .leading, spacing: 1) {
                                Text(f.function)
                                    .font(.system(size: 11.5, weight: f.isApp ? .semibold : .regular, design: .monospaced))
                                    .foregroundStyle(f.isApp ? .primary : .secondary)
                                if let file = f.file, let line = f.line {
                                    Text("\(file.lastPathComponent):\(line)")
                                        .font(.system(size: 10))
                                        .foregroundStyle(.secondary)
                                } else {
                                    Text("PebbleOS").font(.system(size: 10)).foregroundStyle(.tertiary)
                                }
                            }
                        }
                        .tag(f.level)
                        .opacity(f.isApp ? 1 : 0.75)
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
            } else {
                Spacer()
                Text(debugger.state == .running ? "Running" : "Not paused")
                    .font(.system(size: 12)).foregroundStyle(.tertiary)
                Spacer()
            }
        }
    }
}

// MARK: - Variables

struct VariablesView: View {
    @ObservedObject var debugger = Workspace.shared.debugger
    @State private var newWatch = ""

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader(title: "Variables", symbol: "square.stack.3d.up")
            if debugger.state == .paused {
                List {
                    if !debugger.variables.isEmpty {
                        ForEach(debugger.variables) { v in VariableRow(node: v, debugger: debugger, depth: 0) }
                    } else {
                        Text("No locals in this frame").foregroundStyle(.tertiary).font(.system(size: 11.5))
                    }
                    Section {
                        ForEach(debugger.watchNodes) { v in
                            VariableRow(node: v, debugger: debugger, depth: 0)
                                .contextMenu { Button("Remove Watch") { debugger.removeWatch(v.name) } }
                        }
                        HStack(spacing: 6) {
                            Image(systemName: "plus.circle").foregroundStyle(.secondary)
                            TextField("Add expression", text: $newWatch)
                                .textFieldStyle(.plain)
                                .font(.system(size: 11.5, design: .monospaced))
                                .onSubmit { debugger.addWatch(newWatch); newWatch = "" }
                        }
                    } header: {
                        Text("Watch").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.secondary)
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
                .environment(\.defaultMinListRowHeight, 20)
            } else {
                Spacer()
                VStack(spacing: 6) {
                    Image(systemName: "pause.circle").font(.system(size: 22)).foregroundStyle(.tertiary)
                    Text("Variables appear when the app is paused").font(.system(size: 12)).foregroundStyle(.tertiary)
                }
                Spacer()
            }
        }
    }
}

struct VariableRow: View {
    @ObservedObject var node: VariableNode
    let debugger: GDBSession
    let depth: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 5) {
                if node.childCount > 0 {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(node.isExpanded ? 90 : 0))
                        .frame(width: 10)
                } else {
                    Color.clear.frame(width: 10)
                }
                badge
                Text(node.name)
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                Text("(\(node.type))")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                Text("=").foregroundStyle(.tertiary).font(.system(size: 11))
                Text(node.value)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(node.changed ? Color.orange : .primary)
                    .lineLimit(1)
                    .textSelection(.enabled)
                Spacer(minLength: 0)
            }
            .padding(.leading, CGFloat(depth) * 14)
            .contentShape(Rectangle())
            .onTapGesture {
                guard node.childCount > 0 else { return }
                withAnimation(.snappy(duration: 0.18)) { node.isExpanded.toggle() }
                if node.isExpanded { debugger.expand(node) }
            }
            if node.isExpanded, let children = node.children {
                ForEach(children) { child in VariableRow(node: child, debugger: debugger, depth: depth + 1) }
            }
        }
    }

    private var badge: some View {
        let (letter, color): (String, Color) = switch node.kind {
        case .argument: ("A", .blue)
        case .local: ("L", .green)
        case .watch: ("W", .purple)
        }
        return Text(letter)
            .font(.system(size: 9, weight: .bold, design: .rounded))
            .foregroundStyle(.white)
            .frame(width: 14, height: 14)
            .background(RoundedRectangle(cornerRadius: 3.5).fill(color.gradient))
    }
}

// MARK: - Console

struct ConsoleView: View {
    enum Filter: String, CaseIterable, Identifiable {
        case all = "All Output", app = "App", js = "JavaScript", build = "Build", gdb = "Debugger"
        var id: String { rawValue }
        func includes(_ s: ConsoleSource) -> Bool {
            switch self {
            case .all: true
            case .app: s == .app || s == .system || s == .watchJS || s == .phoneJS
            case .js: s == .watchJS || s == .phoneJS
            case .build: s == .build
            case .gdb: s == .gdb || s == .ide
            }
        }
    }

    @EnvironmentObject var workspace: Workspace
    private var filter: Filter { Filter(rawValue: workspace.consoleFilter) ?? .all }
    @State private var search = ""
    @State private var gdbInput = ""
    @ObservedObject var debugger = Workspace.shared.debugger

    var body: some View {
        let lines = workspace.console.filter { filter.includes($0.source) && (search.isEmpty || $0.text.localizedCaseInsensitiveContains(search)) }
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("", selection: Binding(get: { filter }, set: { workspace.consoleFilter = $0.rawValue })) {
                    ForEach(Filter.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
                Spacer()
                HStack(spacing: 4) {
                    Image(systemName: "line.3.horizontal.decrease").foregroundStyle(.secondary)
                    TextField("Filter", text: $search).textFieldStyle(.plain).frame(width: 110)
                }
                .font(.system(size: 11.5))
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary.opacity(0.7)))
                Button { workspace.clearConsole() } label: { Image(systemName: "trash") }
                    .buttonStyle(DebugBarButtonStyle())
                    .help("Clear the console")
            }
            .padding(.horizontal, 8)
            .frame(height: 30)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(lines) { line in ConsoleRow(line: line).id(line.id) }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .textSelection(.enabled)
                }
                .overlay {
                    if lines.isEmpty {
                        Text(emptyText).font(.system(size: 12)).foregroundStyle(.tertiary)
                    }
                }
                .onChange(of: workspace.console.count) { _, _ in
                    if let last = lines.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
            if filter == .gdb || (filter == .all && debugger.isAttached) {
                Divider()
                HStack(spacing: 6) {
                    Text("(gdb)").font(.system(size: 11.5, weight: .semibold, design: .monospaced)).foregroundStyle(.secondary)
                    TextField(debugger.isAttached ? "Enter a debugger command, e.g. p s_time_layer" : "Attach the debugger to run commands",
                              text: $gdbInput)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11.5, design: .monospaced))
                        .disabled(!debugger.isAttached)
                        .onSubmit {
                            guard !gdbInput.isEmpty else { return }
                            debugger.runConsoleCommand(gdbInput)
                            gdbInput = ""
                        }
                }
                .padding(.horizontal, 10)
                .frame(height: 26)
            }
        }
    }

    private var emptyText: String {
        switch filter {
        case .js: "console.log output from watch and phone JavaScript appears here"
        case .build: "Build output appears here"
        case .gdb: "Debugger output appears here"
        default: "APP_LOG and console.log output appears here"
        }
    }
}

struct ConsoleRow: View {
    let line: ConsoleLine

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(Self.time.string(from: line.date))
                .foregroundStyle(.tertiary)
            Text(line.source.rawValue)
                .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                .foregroundStyle(sourceColor)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Capsule().fill(sourceColor.opacity(0.14)))
                .frame(width: 62, alignment: .leading)
            Text(line.text)
                .foregroundStyle(textColor)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 11.5, design: .monospaced))
    }

    private var sourceColor: Color {
        switch line.source {
        case .app: .blue
        case .watchJS: .orange
        case .phoneJS: .teal
        case .system: .gray
        case .build: .purple
        case .gdb: .green
        case .ide: .indigo
        }
    }

    private var textColor: Color {
        switch line.level {
        case .error: .red
        case .warning: .orange
        case .success: .green
        case .info: .primary
        }
    }

    static let time: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
}

struct PaneHeader: View {
    let title: String
    let symbol: String
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).foregroundStyle(.secondary)
            Text(title).fontWeight(.semibold)
            Spacer()
        }
        .font(.system(size: 11))
        .padding(.horizontal, 10)
        .frame(height: 24)
    }
}
