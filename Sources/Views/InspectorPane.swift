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
        .chrome(.surface, fallback: Color.clear)
        .paneEdge(.leading)
    }
}

// MARK: - Watch

struct WatchCanvas: View {
    @EnvironmentObject var workspace: Workspace
    @ObservedObject var vnc: VNCClient
    @State private var pressed: VNCClient.Button?
    @FocusState private var focused: Bool
    @Environment(\.openWindow) private var openWindow
    /// Everything (case, screen, buttons) is laid out this many times bigger: the full-screen preview.
    var zoom: CGFloat = 1

    private var platform: PebblePlatform { workspace.platform }
    private var scale: CGFloat { (platform.isRound ? (platform == .gabbro ? 0.92 : 1.25) : 1.2) * zoom }

    /// The watch's size at a zoom, so the full-screen view can pick the zoom that fills the screen.
    static func bodySize(_ platform: PebblePlatform, zoom: CGFloat = 1) -> CGSize {
        let scale = (platform.isRound ? (platform == .gabbro ? 0.92 : 1.25) : 1.2) * zoom
        let bezel: CGFloat = (platform.isRound ? 22 : 18) * zoom
        return CGSize(width: platform.screenSize.width * scale + bezel * 2 + 14 * zoom,
                      height: platform.screenSize.height * scale + bezel * 2 + (platform.isRound ? 0 : 26 * zoom))
    }

    var body: some View {
        if zoom > 1 { fullScreenBody } else { cardBody }
    }

    private var fullScreenBody: some View {
        watchBody
            .focusable()
            .focused($focused)
            .focusEffectDisabled()
            .onKeyPress(.upArrow) { press(.up); return .handled }
            .onKeyPress(.downArrow) { press(.down); return .handled }
            .onKeyPress(.rightArrow) { press(.select); return .handled }
            .onKeyPress(.leftArrow) { press(.back); return .handled }
            .onAppear { focused = true }
    }

    private var cardBody: some View {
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
                .onReceive(NotificationCenter.default.publisher(for: .pressWatchButton)) { note in
                    let map: [String: VNCClient.Button] = ["back": .back, "up": .up, "select": .select, "down": .down]
                    if let name = note.object as? String, let b = map[name] { press(b) }
                }
            controls
        }
        .padding(12)
        .chrome(.card, fallback: .background.secondary, cornerRadius: 12)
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
        let bezel: CGFloat = (platform.isRound ? 22 : 18) * zoom
        let bodySize = CGSize(width: screen.width + bezel * 2, height: screen.height + bezel * 2 + (platform.isRound ? 0 : 26 * zoom))
        let corner = 34 * zoom
        return ZStack {
            // Case
            Group {
                if platform.isRound {
                    Circle().fill(caseGradient)
                } else {
                    RoundedRectangle(cornerRadius: corner, style: .continuous).fill(caseGradient)
                }
            }
            .frame(width: bodySize.width, height: bodySize.height)
            .shadow(color: .black.opacity(0.35), radius: 14 * zoom, y: 8 * zoom)
            .overlay {
                Group {
                    if platform.isRound {
                        Circle().strokeBorder(LinearGradient(colors: [.white.opacity(0.22), .clear, .white.opacity(0.06)], startPoint: .top, endPoint: .bottom), lineWidth: 1)
                    } else {
                        RoundedRectangle(cornerRadius: corner, style: .continuous)
                            .strokeBorder(LinearGradient(colors: [.white.opacity(0.22), .clear, .white.opacity(0.06)], startPoint: .top, endPoint: .bottom), lineWidth: 1)
                    }
                }
            }

            // Screen
            screenView
                .frame(width: screen.width, height: screen.height)
                .clipShape(screenShape)
                .overlay(screenShape.stroke(.black.opacity(0.6), lineWidth: 1))
                .offset(y: platform.isRound ? 0 : -6 * zoom)

            // Buttons
            if platform.isRound {
                // On a round case the buttons sit on the circle, fanned around 3 o'clock like the real
                // watch, each turned to follow the edge, so none of them floats off the case.
                let r = bodySize.width / 2 + 0.5 * zoom
                ZStack {
                    roundButton(.back, angle: 180, radius: r)
                    roundButton(.up, angle: -36, radius: r)
                    roundButton(.select, angle: 0, radius: r)
                    roundButton(.down, angle: 36, radius: r)
                }
            } else {
            HStack {
                sideButton(.back).scaleEffect(zoom).offset(x: -4 * zoom)
                Spacer()
                VStack(spacing: (platform.isRound ? 30 : 34) * zoom) {
                    sideButton(.up).scaleEffect(zoom)
                    sideButton(.select).scaleEffect(zoom)
                    sideButton(.down).scaleEffect(zoom)
                }
                .offset(x: 4 * zoom)
            }
            .frame(width: bodySize.width + 8 * zoom)
            .offset(y: -6 * zoom)
            }
        }
        .frame(width: bodySize.width + 14 * zoom, height: bodySize.height)
    }

    /// A button on a round case, `angle` degrees clockwise from 3 o'clock.
    private func roundButton(_ b: VNCClient.Button, angle: Double, radius: CGFloat) -> some View {
        let rad = angle * .pi / 180
        return sideButton(b)
            .scaleEffect(zoom)
            .rotationEffect(.degrees(b == .back ? 0 : angle))
            .offset(x: radius * cos(rad), y: radius * sin(rad))
    }

    private var screenShape: AnyShape {
        platform.isRound ? AnyShape(Circle()) : AnyShape(RoundedRectangle(cornerRadius: 3 * zoom))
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
                Button("Full Screen  ⌥⌘F") { openWindow(id: "watch-fullscreen") }
                Divider()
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


/// The live preview filling the screen, pixel-sharp, to see a face's details. Esc leaves.
struct FullScreenWatchView: View {
    @EnvironmentObject var workspace: Workspace
    @Environment(\.dismiss) private var dismiss
    @State private var window: NSWindow?

    var body: some View {
        GeometryReader { geo in
            let base = WatchCanvas.bodySize(workspace.platform)
            let fit = min((geo.size.width - 80) / base.width, (geo.size.height - 110) / base.height)
            VStack(spacing: 18) {
                Spacer(minLength: 0)
                WatchCanvas(vnc: workspace.vnc, zoom: max(1.01, fit))
                Spacer(minLength: 0)
                HStack(spacing: 14) {
                    Text("\(workspace.platform.watchName) · \(Int(workspace.platform.screenSize.width))×\(Int(workspace.platform.screenSize.height))")
                    Text("← → ↑ ↓ press the buttons").foregroundStyle(.tertiary)
                    Text("esc to exit").foregroundStyle(.tertiary)
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.bottom, 18)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .background(Color(white: 0.06))
        .background(WindowAccessor { w in
            guard window == nil else { return }
            window = w
            w.backgroundColor = NSColor(white: 0.06, alpha: 1)
            w.collectionBehavior.insert(.fullScreenPrimary)
            guard ProcessInfo.processInfo.environment["PEBBLECODE_NO_FULLSCREEN"] == nil else { return }   // tests
            DispatchQueue.main.async { if !w.styleMask.contains(.fullScreen) { w.toggleFullScreen(nil) } }
        })
        .onExitCommand { close() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { note in
            if (note.object as? NSWindow) === window { dismiss() }
        }
    }

    private func close() {
        if let window, window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) } else { dismiss() }
    }
}
