import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            EditorSettings()
                .tabItem { Label("Editor", systemImage: "pencil.and.list.clipboard") }
            BuildSettings()
                .tabItem { Label("Build & Run", systemImage: "hammer") }
            SDKSettings()
                .tabItem { Label("SDK", systemImage: "shippingbox") }
        }
        .frame(width: 600)
        .scenePadding()
    }
}

struct EditorSettings: View {
    @AppStorage("editorTheme") private var theme = ThemeLibrary.defaultID
    @AppStorage("editorFontSize") private var fontSize = 13.0
    @AppStorage("vimMode") private var vimMode = true
    @AppStorage("autocomplete") private var autocomplete = true
    @AppStorage("autoCloseBrackets") private var autoClose = true
    @AppStorage("showWarnings") private var showWarnings = false
    @AppStorage("panelAccurateColors") private var panelAccurate = true

    var body: some View {
        Form {
            Section("Theme") {
                ThemeGallery(selection: $theme)
            }
            LabeledContent("Font Size") {
                Stepper("\(Int(fontSize)) pt", value: $fontSize, in: 10...22)
            }
            Toggle("Vim key bindings", isOn: $vimMode)
            Toggle("Suggest completions while typing", isOn: $autocomplete)
            Toggle("Close brackets and quotes automatically", isOn: $autoClose)
            Toggle("Show compiler warnings", isOn: $showWarnings)
            Toggle("Watch preview: show colours as the real Pebble screen does", isOn: $panelAccurate)
            Text("Off: only errors that stop the build are shown in the editor, issue list and build log.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
    }
}

struct BuildSettings: View {
    @EnvironmentObject var workspace: Workspace
    var body: some View {
        Form {
            Toggle("Live preview: rebuild as you type", isOn: $workspace.liveReload)
            Toggle("Debug builds (no optimisation, better stepping)", isOn: $workspace.debugBuild)
            Text("Live preview waits until clangd reports no errors, saves, builds and reinstalls about a second after you stop typing.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
    }
}

struct SDKSettings: View {
    var body: some View {
        let tc = Toolchain.shared
        Form {
            LabeledContent("pebble tool", value: tc.pebble?.path ?? "Not found")
            LabeledContent("SDK version", value: tc.sdkVersion ?? "Not installed")
            LabeledContent("SDK path", value: tc.sdkRoot?.path.replacingOccurrences(of: NSHomeDirectory(), with: "~") ?? "–")
            LabeledContent("Debugger", value: tc.gdb.map { FileManager.default.fileExists(atPath: $0.path) ? "arm-none-eabi-gdb" : "Missing" } ?? "Missing")
        }
        .formStyle(.grouped)
        .textSelection(.enabled)
    }
}

/// Every theme as a card with a few lines of C in its own colours and font.
struct ThemeGallery: View {
    @Binding var selection: String

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(IDETheme.Family.allCases, id: \.self) { family in
                VStack(alignment: .leading, spacing: 8) {
                    Text(family.rawValue).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 12)], spacing: 12) {
                        ForEach(ThemeLibrary.all.filter { $0.family == family }) { t in
                            ThemeCard(theme: t, selected: selection == t.id)
                                .onTapGesture { selection = t.id }
                        }
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }
}

struct ThemeCard: View {
    let theme: IDETheme
    let selected: Bool
    @Environment(\.colorScheme) private var scheme

    private var shown: IDETheme {
        theme.followsSystem ? ThemeLibrary.theme(scheme == .dark ? "dark" : "light") : theme
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ThemeSample(theme: shown)
                .frame(height: 74)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.12), lineWidth: selected ? 2.5 : 1))
            VStack(alignment: .leading, spacing: 1) {
                Text(theme.name).font(.callout.weight(.medium))
                Text(theme.blurb).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .contentShape(Rectangle())
        .help(theme.blurb)
    }
}

/// A few tokens of a watchface in the theme's colours, drawn the way the editor draws them.
struct ThemeSample: View {
    let theme: IDETheme

    var body: some View {
        let e = theme.editor
        let font = Font(theme.font.font(size: 10.5, bold: false))
        let lines: [[(String, NSColor)]] = [
            [("// tick every minute", e.comment)],
            [("static ", e.keyword), ("Layer ", e.otherType), ("*", e.text), ("s_face", e.text), (";", e.text)],
            [("text_layer_set_text", e.otherFunction), ("(t, ", e.text), ("\"12:30\"", e.string), (");", e.text)],
            [("#define ", e.preprocessor), ("GAP ", e.text), ("4", e.number)],
        ]
        ZStack(alignment: .topLeading) {
            Color(nsColor: e.background)
            VStack(alignment: .leading, spacing: 2) {
                ForEach(lines.indices, id: \.self) { i in
                    lines[i].reduce(Text("")) { acc, tok in acc + Text(tok.0).foregroundColor(Color(nsColor: tok.1)) }
                        .font(font)
                        .lineLimit(1)
                        .shadow(color: e.glow.map { Color(nsColor: $0) } ?? .clear, radius: e.glow == nil ? 0 : 3)
                }
            }
            .padding(9)
        }
    }
}
