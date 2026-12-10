import SwiftUI

struct WelcomeView: View {
    @EnvironmentObject var workspace: Workspace
    @Binding var showNewProject: Bool

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                Spacer()
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 140, height: 140)
                    .padding(.bottom, 12)
                Text("Pebble Code")
                    .font(.system(size: 38, weight: .bold))
                Text("Pebble watchface studio · SDK \(Toolchain.shared.sdkVersion ?? "not installed")")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)
                VStack(spacing: 8) {
                    WelcomeAction(symbol: "plus.square", title: "Create New Watchface…", subtitle: "Start from a C or JavaScript template") {
                        showNewProject = true
                    }
                    WelcomeAction(symbol: "folder", title: "Open Existing Project…", subtitle: "Any folder with a Pebble package.json") {
                        openPanel()
                    }
                }
                .padding(.top, 34)
                .frame(width: 330)
                if !Toolchain.shared.isReady {
                    Label("Pebble SDK not found. Run: uv tool install pebble-tool && pebble sdk install latest", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                        .padding(.top, 20)
                        .frame(width: 330)
                }
                Spacer()
            }
            .frame(maxWidth: .infinity)

            Divider()

            VStack(alignment: .leading, spacing: 0) {
                Text("Recent Projects")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 18)
                    .padding(.top, 20)
                    .padding(.bottom, 8)
                if workspace.recentProjects.isEmpty {
                    Spacer()
                    Text("No recent projects")
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity)
                    Spacer()
                } else {
                    List(workspace.recentProjects, id: \.self) { url in
                        Button { workspace.openProject(url) } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "applewatch.watchface")
                                    .font(.system(size: 20))
                                    .foregroundStyle(Color.accentColor)
                                    .frame(width: 30)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(url.lastPathComponent).font(.system(size: 13, weight: .semibold))
                                    Text(url.deletingLastPathComponent().path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1).truncationMode(.middle)
                                }
                            }
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    .listStyle(.sidebar)
                    .scrollContentBackground(.hidden)
                }
            }
            .frame(width: 320)
            .background(.background.secondary, ignoresSafeAreaEdges: .all)
        }
    }

    private func openPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Open"
        if panel.runModal() == .OK, let url = panel.url { workspace.openProject(url) }
    }
}

struct WelcomeAction: View {
    let symbol: String, title: String, subtitle: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 20, weight: .regular))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 13, weight: .semibold))
                    Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(hovering ? Color.primary.opacity(0.07) : Color.primary.opacity(0.035)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

struct NewProjectSheet: View {
    @EnvironmentObject var workspace: Workspace
    @Environment(\.dismiss) private var dismiss
    @State private var template: ProjectTemplate = .cWatchface
    @State private var name = "My Watchface"
    @State private var location = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pebble")
    @State private var creating = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Choose a template for your new watchface")
                .font(.system(size: 15, weight: .semibold))
            HStack(spacing: 12) {
                ForEach(ProjectTemplate.allCases) { t in
                    TemplateCard(template: t, selected: template == t)
                        .onTapGesture { template = t }
                }
            }
            Form {
                TextField("Name", text: $name)
                LabeledContent("Location") {
                    HStack {
                        Text(location.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                            .foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Choose…") { chooseLocation() }
                    }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .frame(height: 110)
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11)).foregroundStyle(.red)
                    .lineLimit(3)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button {
                    create()
                } label: {
                    if creating { ProgressView().controlSize(.small).frame(width: 50) } else { Text("Create") .frame(width: 50) }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(creating || name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(22)
        .frame(width: 640)
    }

    private func chooseLocation() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url { location = url }
    }

    private func create() {
        creating = true
        error = nil
        Task {
            switch await template.create(named: name, in: location) {
            case .success(let url):
                dismiss()
                workspace.openProject(url)
            case .failure(let e):
                error = e.message
            }
            creating = false
        }
    }
}

struct TemplateCard: View {
    let template: ProjectTemplate
    let selected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: template.symbol)
                .font(.system(size: 26, weight: .regular))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(selected ? Color.white : Color.accentColor)
            Text(template.title)
                .font(.system(size: 13, weight: .semibold))
            Text(template.subtitle)
                .font(.system(size: 11))
                .foregroundStyle(selected ? Color.white.opacity(0.85) : .secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .foregroundStyle(selected ? Color.white : .primary)
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 150, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(selected ? AnyShapeStyle(Color.accentColor.gradient) : AnyShapeStyle(Color.primary.opacity(0.05))))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(selected ? 0 : 0.08)))
        .contentShape(Rectangle())
        .animation(.snappy(duration: 0.15), value: selected)
    }
}
