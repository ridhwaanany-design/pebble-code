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
        .frame(width: 480)
        .scenePadding()
    }
}

struct EditorSettings: View {
    @AppStorage("editorTheme") private var theme = "system"
    @AppStorage("editorFontSize") private var fontSize = 13.0
    @AppStorage("vimMode") private var vimMode = true
    @AppStorage("autocomplete") private var autocomplete = true
    @AppStorage("showWarnings") private var showWarnings = false
    @AppStorage("panelAccurateColors") private var panelAccurate = true

    var body: some View {
        Form {
            Picker("Theme", selection: $theme) {
                Text("Match System").tag("system")
                Text("Xcode Default (Dark)").tag("dark")
                Text("Xcode Default (Light)").tag("light")
                Divider()
                Text("Retro — warm & soft").tag("retro")
                Text("Phosphor — green CRT").tag("phosphor")
                Text("Amber — monochrome terminal").tag("amber")
                Text("Turbo — Borland DOS").tag("turbo")
            }
            LabeledContent("Font Size") {
                Stepper("\(Int(fontSize)) pt", value: $fontSize, in: 10...22)
            }
            Toggle("Vim key bindings", isOn: $vimMode)
            Toggle("Suggest completions while typing", isOn: $autocomplete)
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
