import SwiftUI

struct NavigatorView: View {
    enum Tab: String, CaseIterable { case project, issues, breakpoints
        var symbol: String {
            switch self {
            case .project: "folder"
            case .issues: "exclamationmark.triangle"
            case .breakpoints: "arrowtriangle.right"
            }
        }
        var title: String {
            switch self {
            case .project: "Project"
            case .issues: "Issues"
            case .breakpoints: "Breakpoints"
            }
        }
    }

    @EnvironmentObject var workspace: Workspace
    @State private var tab: Tab = .project

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                ForEach(Tab.allCases, id: \.self) { t in
                    Button { tab = t } label: {
                        Group {
                            if t == .breakpoints {
                                BreakpointGlyph()
                                    .fill(tab == t ? Color.accentColor : Color.secondary)
                                    .frame(width: 15, height: 10)
                            } else {
                                Image(systemName: tab == t ? t.symbol + ".fill" : t.symbol)
                                    .font(.system(size: 13))
                                    .foregroundStyle(tab == t ? Color.accentColor : .secondary)
                            }
                        }
                        .frame(width: 30, height: 24)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(t.title)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
            PaneLine()
            switch tab {
            case .project: ProjectNavigator()
            case .issues: IssueNavigator()
            case .breakpoints: BreakpointNavigator()
            }
        }
        // No fill of our own: on macOS 26 the sidebar is a floating glass panel inset from the window
        // edges, and painting the column hid the panel and left only fragments of its outline.
        .scrollContentBackground(palette == nil ? .automatic : .hidden)
    }

    @Environment(\.idePalette) private var palette
}

struct ProjectNavigator: View {
    @EnvironmentObject var workspace: Workspace

    var body: some View {
        List(selection: Binding(get: { workspace.currentDocument?.url },
                                set: { if let u = $0 { workspace.open(u) } })) {
            Section {
                ForEach(workspace.fileTree) { node in FileTreeNode(node: node) }
            } header: {
                HStack(spacing: 6) {
                    Image(systemName: "applewatch.watchface").foregroundStyle(.secondary)
                    Text(workspace.projectName)
                }
            }
        }
        .listStyle(.sidebar)
        .contextMenu(forSelectionType: URL.self) { urls in
            if let url = urls.first {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                Button("Open with External Editor") { NSWorkspace.shared.open(url) }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            workspace.refreshFileTree()
        }
    }
}

struct FileTreeNode: View {
    let node: FileNode
    @State private var expanded = true

    var body: some View {
        if let children = node.children {
            DisclosureGroup(isExpanded: $expanded) {
                ForEach(children) { FileTreeNode(node: $0) }
            } label: {
                FileRow(node: node)
            }
        } else {
            FileRow(node: node).tag(node.url)
        }
    }
}

struct FileRow: View {
    @EnvironmentObject var workspace: Workspace
    let node: FileNode

    var body: some View {
        HStack(spacing: 6) {
            FileIcon(url: node.url, isDirectory: node.isDirectory)
            Text(node.name)
                .lineLimit(1)
            Spacer(minLength: 4)
            let diags = workspace.diagnostics(for: node.url)
            if diags.contains(where: { $0.severity == .error }) {
                Circle().fill(.red).frame(width: 6, height: 6)
            } else if !diags.isEmpty {
                Circle().fill(.yellow).frame(width: 6, height: 6)
            }
            if workspace.openDocuments.first(where: { $0.url == node.url })?.isDirty == true {
                Circle().fill(.secondary).frame(width: 6, height: 6).help("Unsaved changes")
            }
        }
    }
}

struct FileIcon: View {
    let url: URL
    let isDirectory: Bool

    var body: some View {
        let (name, color) = style
        Image(systemName: name)
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(color)
            .frame(width: 16)
    }

    private var style: (String, Color) {
        if isDirectory {
            switch url.lastPathComponent {
            case "resources": return ("photo.on.rectangle", .teal)
            default: return ("folder.fill", .accentColor)
            }
        }
        switch url.pathExtension.lowercased() {
        case "c": return ("c.square.fill", .blue)
        case "h": return ("h.square.fill", .purple)
        case "js", "mjs": return ("curlybraces.square.fill", .yellow)
        case "json": return ("curlybraces", .gray)
        case "pdc": return ("photo", .teal)
        case "md": return ("doc.richtext", .gray)
        case "ttf", "otf": return ("textformat", .pink)
        default:
            if EditorDocument.isImage(url) { return ("photo", .teal) }
            return url.lastPathComponent == "wscript" ? ("hammer.fill", .gray) : ("doc", .gray)
        }
    }
}

struct IssueNavigator: View {
    @EnvironmentObject var workspace: Workspace

    var body: some View {
        let grouped = Dictionary(grouping: workspace.allDiagnostics, by: \.file)
        Group {
            if grouped.isEmpty {
                ContentUnavailableView("No Issues", systemImage: "checkmark.circle",
                                       description: Text("Errors and warnings from clangd and the build appear here."))
            } else {
                List {
                    ForEach(grouped.keys.sorted { $0.path < $1.path }, id: \.self) { file in
                        Section {
                            ForEach(grouped[file]!.sorted { $0.line < $1.line }) { d in
                                Button { workspace.reveal(d.file, line: d.line) } label: {
                                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                                        Image(systemName: d.severity == .error ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                                            .foregroundStyle(d.severity == .error ? .red : .yellow)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(d.message).lineLimit(3)
                                            Text("Line \(d.line)").font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        } header: {
                            Label(file.lastPathComponent, systemImage: "doc")
                        }
                    }
                }
                .listStyle(.sidebar)
            }
        }
    }
}

struct BreakpointNavigator: View {
    @EnvironmentObject var workspace: Workspace

    var body: some View {
        let files = workspace.breakpoints.keys.sorted { $0.path < $1.path }
        Group {
            if files.isEmpty {
                ContentUnavailableView("No Breakpoints", systemImage: "arrowtriangle.right",
                                       description: Text("Click a line number in a C file to pause there while the app runs."))
            } else {
                List {
                    ForEach(files, id: \.self) { file in
                        Section(file.lastPathComponent) {
                            ForEach(workspace.breakpoints[file]!.sorted(), id: \.self) { line in
                                HStack {
                                    Image(systemName: "arrowtriangle.right.fill")
                                        .foregroundStyle(workspace.breakpointsActive ? Color.accentColor : .secondary)
                                    Text(lineText(file, line)).font(.system(size: 11, design: .monospaced)).lineLimit(1)
                                    Spacer()
                                    Text("\(line)").foregroundStyle(.secondary).monospacedDigit()
                                }
                                .contentShape(Rectangle())
                                .onTapGesture { workspace.reveal(file, line: line) }
                                .contextMenu {
                                    Button("Delete Breakpoint") { workspace.toggleBreakpoint(file, line: line) }
                                }
                            }
                        }
                    }
                }
                .listStyle(.sidebar)
            }
        }
    }

    private func lineText(_ file: URL, _ line: Int) -> String {
        let text = workspace.openDocuments.first { $0.url == file }?.text
            ?? (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        let lines = text.components(separatedBy: "\n")
        return lines.indices.contains(line - 1) ? lines[line - 1].trimmingCharacters(in: .whitespaces) : ""
    }
}
