import SwiftUI

struct EditorArea: View {
    @EnvironmentObject var workspace: Workspace
    @State private var status = EditorStatus()

    var body: some View {
        VStack(spacing: 0) {
            if workspace.openDocuments.count > 1 {
                TabBar()
                Divider()
            }
            if let doc = workspace.currentDocument, doc.isImage {
                JumpBar(document: doc)
                Divider()
                ImageViewer(document: doc)
                    .id(doc.url)   // a fresh viewer (image, zoom) per file
            } else if let doc = workspace.currentDocument {
                JumpBar(document: doc)
                Divider()
                EditorView(workspace: workspace, debugger: workspace.debugger, document: doc) { s in
                    if s != status { status = s }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .id("editor")
                Divider()
                EditorStatusBar(status: status, document: doc)
            } else {
                ContentUnavailableView("No Editor", systemImage: "doc.text",
                                       description: Text("Select a file in the navigator."))
            }
        }
    }
}

struct TabBar: View {
    @EnvironmentObject var workspace: Workspace
    @State private var hovered: URL?

    var body: some View {
        HStack(spacing: 0) {
            ForEach(workspace.openDocuments) { doc in
                let selected = workspace.currentDocument === doc
                HStack(spacing: 6) {
                    Button { workspace.close(doc) } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 8, weight: .bold))
                            .frame(width: 14, height: 14)
                            .background(Circle().fill(.quaternary).opacity(hovered == doc.url ? 1 : 0))
                    }
                    .buttonStyle(.plain)
                    .opacity(hovered == doc.url || selected ? 1 : 0)
                    FileIcon(url: doc.url, isDirectory: false)
                    Text(doc.name)
                        .foregroundStyle(selected ? .primary : .secondary)
                    if doc.isDirty { Circle().fill(.secondary).frame(width: 5, height: 5) }
                }
                .font(.system(size: 12))
                .padding(.horizontal, 10)
                .frame(maxWidth: 220, maxHeight: .infinity)
                .background(selected ? Color(nsColor: .controlBackgroundColor) : .clear)
                .contentShape(Rectangle())
                .onTapGesture { workspace.currentDocument = doc }
                .onHover { hovered = $0 ? doc.url : nil }
                Divider()
            }
            Spacer(minLength: 0)
        }
        .frame(height: 28)
        .chrome(.panel, fallback: .bar)
    }
}

struct JumpBar: View {
    @EnvironmentObject var workspace: Workspace
    @ObservedObject var document: EditorDocument

    var body: some View {
        HStack(spacing: 4) {
            let parts = pathComponents
            ForEach(Array(parts.enumerated()), id: \.offset) { idx, part in
                if idx > 0 {
                    Image(systemName: "chevron.compact.right").foregroundStyle(.tertiary).font(.system(size: 11))
                }
                if idx == parts.count - 1 {
                    FileIcon(url: document.url, isDirectory: false).scaleEffect(0.85)
                } else if idx == 0 {
                    Image(systemName: "applewatch.watchface").foregroundStyle(.secondary).font(.system(size: 11))
                } else {
                    Image(systemName: "folder.fill").foregroundStyle(Color.accentColor.opacity(0.8)).font(.system(size: 10))
                }
                Text(part).foregroundStyle(idx == parts.count - 1 ? .primary : .secondary)
            }
            if document.isReadOnly {
                Label("Read Only", systemImage: "lock.fill")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(Capsule().fill(.quaternary))
                    .padding(.leading, 6)
            }
            Spacer()
            breakpointHint
        }
        .font(.system(size: 11.5))
        .lineLimit(1)
        .padding(.horizontal, 10)
        .frame(height: 26)
        .chrome(.panel, fallback: .bar)
    }

    @ViewBuilder private var breakpointHint: some View {
        if document.language == .javascript {
            Label(document.url.path.contains("pkjs") ? "Runs on the phone" : "Runs on the watch", systemImage: document.url.path.contains("pkjs") ? "iphone" : "applewatch")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
        }
    }

    private var pathComponents: [String] {
        guard let root = workspace.projectURL else { return [document.name] }
        if document.url.path.hasPrefix(root.path + "/") {
            let rel = document.url.path.dropFirst(root.path.count + 1).split(separator: "/").map(String.init)
            return [workspace.projectName] + rel
        }
        return ["Pebble SDK", document.name]
    }
}

struct EditorStatusBar: View {
    let status: EditorStatus
    @ObservedObject var document: EditorDocument
    @AppStorage("vimMode") private var vimMode = true

    var body: some View {
        HStack(spacing: 10) {
            if vimMode {
                Text(status.mode.label)
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(modeColor.gradient))
                    .animation(.snappy(duration: 0.15), value: status.mode)
                if !status.message.isEmpty && status.mode != .insert && !status.message.hasPrefix("--") {
                    Text(status.message)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(status.message.hasPrefix(":") || status.message.hasPrefix("/") || status.message.hasPrefix("?") ? .primary : .secondary)
                }
                if !status.pending.isEmpty {
                    Text(status.pending).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(.orange)
                }
            } else {
                Text("Vim off").font(.system(size: 11)).foregroundStyle(.tertiary)
            }
            Spacer()
            Text("Line \(status.line), Col \(status.column)")
                .monospacedDigit()
            Text(languageName)
            Text("UTF-8 · LF")
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .frame(height: 22)
        .chrome(.panel, fallback: .bar)
    }

    private var modeColor: Color {
        switch status.mode {
        case .normal: .blue
        case .insert: .green
        case .visual, .visualLine: .orange
        }
    }

    private var languageName: String {
        switch document.language {
        case .c: "C"
        case .javascript: "JavaScript"
        case .json: "JSON"
        case .plain: "Plain Text"
        }
    }
}
