import SwiftUI

struct InspectorPane: View {
    @EnvironmentObject var workspace: Workspace

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                WatchCanvas(vnc: workspace.vnc)
                StatsPanel(stats: workspace.stats)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
        .scrollIndicators(.automatic)
    }
}

// MARK: - Watch

struct WatchCanvas: View {
    @EnvironmentObject var workspace: Workspace
    @ObservedObject var vnc: VNCClient
    @State private var pressed: VNCClient.Button?
    @FocusState private var focused: Bool

    private var platform: PebblePlatform { workspace.platform }
    private var scale: CGFloat { platform.isRound ? (platform == .gabbro ? 0.92 : 1.25) : 1.2 }

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Live Preview").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                connectionBadge
            }
            watchBody
                .padding(.vertical, 4)
                .focusable()
                .focused($focused)
                .focusEffectDisabled()
                .onKeyPress(.upArrow) { press(.up); return .handled }
                .onKeyPress(.downArrow) { press(.down); return .handled }
                .onKeyPress(.rightArrow) { press(.select); return .handled }
                .onKeyPress(.leftArrow) { press(.back); return .handled }
                .onTapGesture { focused = true }
            controls
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.background.secondary))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(focused ? Color.accentColor.opacity(0.5) : .clear, lineWidth: 1.5))
    }

    private var connectionBadge: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(vnc.status == .connected ? Color.green : (workspace.isBusy ? .orange : .secondary.opacity(0.5)))
                .frame(width: 6, height: 6)
            Text(vnc.status == .connected ? platform.rawValue : (workspace.isBusy ? "Starting" : "Offline"))
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(Capsule().fill(.quaternary.opacity(0.6)))
    }

    private var screenSize: CGSize {
        CGSize(width: platform.screenSize.width * scale, height: platform.screenSize.height * scale)
    }

    private var watchBody: some View {
        let screen = screenSize
        let bezel: CGFloat = platform.isRound ? 22 : 18
        let bodySize = CGSize(width: screen.width + bezel * 2, height: screen.height + bezel * 2 + (platform.isRound ? 0 : 26))
        return ZStack {
            // Case
            Group {
                if platform.isRound {
                    Circle().fill(caseGradient)
                } else {
                    RoundedRectangle(cornerRadius: 34, style: .continuous).fill(caseGradient)
                }
            }
            .frame(width: bodySize.width, height: bodySize.height)
            .shadow(color: .black.opacity(0.35), radius: 14, y: 8)
            .overlay {
                Group {
                    if platform.isRound {
                        Circle().strokeBorder(LinearGradient(colors: [.white.opacity(0.22), .clear, .white.opacity(0.06)], startPoint: .top, endPoint: .bottom), lineWidth: 1)
                    } else {
                        RoundedRectangle(cornerRadius: 34, style: .continuous)
                            .strokeBorder(LinearGradient(colors: [.white.opacity(0.22), .clear, .white.opacity(0.06)], startPoint: .top, endPoint: .bottom), lineWidth: 1)
                    }
                }
            }

            // Screen
            screenView
                .frame(width: screen.width, height: screen.height)
                .clipShape(screenShape)
                .overlay(screenShape.stroke(.black.opacity(0.6), lineWidth: 1))
                .offset(y: platform.isRound ? 0 : -6)

            // Buttons
            HStack {
                sideButton(.back).offset(x: -4)
                Spacer()
                VStack(spacing: platform.isRound ? 30 : 34) {
                    sideButton(.up)
                    sideButton(.select)
                    sideButton(.down)
                }
                .offset(x: 4)
            }
            .frame(width: bodySize.width + 8)
            .offset(y: platform.isRound ? 0 : -6)
        }
        .frame(width: bodySize.width + 14, height: bodySize.height)
    }

    private var screenShape: AnyShape {
        platform.isRound ? AnyShape(Circle()) : AnyShape(RoundedRectangle(cornerRadius: 3))
    }

    private var caseGradient: LinearGradient {
        LinearGradient(colors: [Color(white: 0.20), Color(white: 0.09)], startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    @ViewBuilder private var screenView: some View {
        ZStack {
            Color.black
            if let image = vnc.image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.none)
                    .aspectRatio(contentMode: .fill)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "applewatch.slash").font(.system(size: 30, weight: .light))
                    Text(workspace.isBusy ? "Starting emulator…" : "Not running")
                        .font(.system(size: 12, weight: .medium))
                    if !workspace.isBusy {
                        Button("Run") { workspace.run() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    }
                }
                .foregroundStyle(.white.opacity(0.6))
            }
            if workspace.debugger.state == .paused && vnc.image != nil {
                Color.black.opacity(0.45)
                VStack(spacing: 6) {
                    Image(systemName: workspace.debugger.crashed ? "exclamationmark.octagon.fill" : "pause.circle.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(workspace.debugger.crashed ? .red : .orange)
                    Text(workspace.debugger.crashed ? "Crashed" : "Paused")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
            if workspace.isBusy && vnc.image != nil {
                Color.black.opacity(0.35)
                ProgressView().controlSize(.regular).tint(.white)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: workspace.isBusy)
    }

    private func sideButton(_ b: VNCClient.Button) -> some View {
        WatchSideButton(button: b, isPressed: pressed == b, label: shortName(b), onLeft: b == .back) { press(b) }
    }

    private func shortName(_ b: VNCClient.Button) -> String {
        switch b {
        case .back: "Back"
        case .up: "Up"
        case .select: "Select"
        case .down: "Down"
        }
    }

    private func name(_ b: VNCClient.Button) -> String {
        switch b {
        case .back: "Back (←)"
        case .up: "Up (↑)"
        case .select: "Select (→)"
        case .down: "Down (↓)"
        }
    }

    private func press(_ b: VNCClient.Button) {
        vnc.press(b)
        withAnimation(.snappy(duration: 0.08)) { pressed = b }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { withAnimation(.snappy(duration: 0.12)) { pressed = nil } }
    }

    private var controls: some View {
        HStack(spacing: 6) {
            Text(platform.watchName)
                .font(.system(size: 11.5, weight: .medium))
            Text("\(Int(platform.screenSize.width))×\(Int(platform.screenSize.height))")
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
            Spacer()
            Button { workspace.saveScreenshot() } label: { Image(systemName: "camera") }
                .help("Save a screenshot to the Desktop (⌃⌘S)")
                .disabled(vnc.image == nil)
            Button { workspace.emulatorCommand(["emu-tap"]) } label: { Image(systemName: "hand.tap") }
                .help("Shake the watch (accelerometer tap)")
                .disabled(vnc.status != .connected)
            Menu {
                Button("Use 24-Hour Time") { workspace.emulatorCommand(["emu-time-format", "--format", "24h"]) }
                Button("Use 12-Hour Time") { workspace.emulatorCommand(["emu-time-format", "--format", "12h"]) }
                Divider()
                Button("Open App Settings Page") { workspace.emulatorCommand(["emu-app-config"]) }
                Button("Relaunch App") { workspace.relaunch() }
                Divider()
                Button("Shut Down Emulator", role: .destructive) { workspace.stop() }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .buttonStyle(DebugBarButtonStyle())
    }
}

/// A physical side button: brightens, grows and slides out on hover; pushes in when pressed.
struct WatchSideButton: View {
    let button: VNCClient.Button
    let isPressed: Bool
    let label: String
    let onLeft: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let outward: CGFloat = onLeft ? -1 : 1
        Capsule(style: .continuous)
            .fill(LinearGradient(colors: [Color(white: isPressed ? 0.30 : (hovering ? 0.58 : 0.42)),
                                          Color(white: isPressed ? 0.18 : (hovering ? 0.32 : 0.24))],
                                 startPoint: .top, endPoint: .bottom))
            .overlay(Capsule().strokeBorder(.black.opacity(0.4), lineWidth: 0.5))
            .overlay(Capsule().strokeBorder(Color.accentColor.opacity(hovering && !isPressed ? 0.7 : 0), lineWidth: 1))
            .frame(width: hovering ? 8.5 : 7, height: (button == .select ? 34 : 28) * (hovering ? 1.08 : 1))
            .shadow(color: Color.accentColor.opacity(hovering ? 0.45 : 0), radius: 5)
            .offset(x: isPressed ? -outward * 2.5 : (hovering ? outward * 1.5 : 0))
            .overlay(alignment: onLeft ? .trailing : .leading) {
                if hovering {
                    Text(label)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(.black.opacity(0.75)))
                        .fixedSize()
                        .offset(x: -outward * 26)   // inward, over the case edge, so the window never clips it
                        .transition(.opacity.combined(with: .scale(scale: 0.9)))
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle().inset(by: -10))
            .onHover { inside in
                withAnimation(.spring(response: 0.25, dampingFraction: 0.7)) { hovering = inside }
                if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
            }
            .onTapGesture(perform: action)
            .animation(.spring(response: 0.18, dampingFraction: 0.6), value: isPressed)
            .help("\(label) button")
    }
}
