import SwiftUI
import Charts

struct StatsPanel: View {
    @EnvironmentObject var workspace: Workspace
    @ObservedObject var stats: EmulatorStats

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Live Stats").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                if stats.isPaused {
                    Label("Paused by debugger", systemImage: "pause.circle.fill")
                        .font(.system(size: 10.5)).foregroundStyle(.orange)
                } else if stats.isLive {
                    HStack(spacing: 4) {
                        Circle().fill(.green).frame(width: 6, height: 6)
                            .modifier(Pulse())
                        Text("Sampling").font(.system(size: 10.5)).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 2)

            HStack(spacing: 10) {
                CPUCard(stats: stats)
                MemoryCard(stats: stats)
            }
            EnergyCard(stats: stats)
            DisplayCard(stats: stats)
            if !stats.hotFunctions.isEmpty { HotFunctionsCard(stats: stats) }
            BinaryCard(stats: stats)
            BatteryCard(stats: stats)
        }
    }
}

struct Pulse: ViewModifier {
    @State private var on = false
    func body(content: Content) -> some View {
        content
            .opacity(on ? 0.35 : 1)
            .onAppear { withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { on = true } }
    }
}

/// The shared card chrome: title row, content, subtle filled background.
struct StatCard<Content: View>: View {
    let title: String
    let symbol: String
    var tint: Color = .accentColor
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(tint)
                Text(title.uppercased())
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(0.4)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            content
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .chrome(.card, fallback: .background.secondary, cornerRadius: 12)
    }
}

struct BigNumber: View {
    let value: String
    let unit: String
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 2) {
            Text(value)
                .font(.system(size: 26, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .contentTransition(.numericText())
            Text(unit)
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
        }
    }
}

func formatBytes(_ b: Int) -> String {
    if b < 1024 { return "\(b) B" }
    return String(format: b < 10 * 1024 ? "%.1f KB" : "%.0f KB", Double(b) / 1024)
}

// MARK: - CPU

struct CPUCard: View {
    @ObservedObject var stats: EmulatorStats

    var body: some View {
        StatCard(title: "CPU", symbol: "cpu", tint: .blue) {
            HStack(alignment: .center, spacing: 10) {
                BigNumber(value: stats.isLive ? "\(Int((stats.cpuBusy * 100).rounded()))" : "–", unit: "%")
                Spacer(minLength: 0)
                Gauge(value: stats.cpuBusy) { EmptyView() }
                    .gaugeStyle(.accessoryCircularCapacity)
                    .tint(.blue)
                    .scaleEffect(0.62)
                    .frame(width: 36, height: 36)
            }
            Sparkline(values: stats.history.map(\.cpuBusy), color: .blue, maxValue: max(0.1, stats.history.map(\.cpuBusy).max() ?? 0.1))
                .frame(height: 30)
            HStack(spacing: 8) {
                LegendDot(color: .blue, text: "App \(Int((stats.appCPU * 100).rounded()))%")
                LegendDot(color: .cyan.opacity(0.6), text: "OS \(Int((stats.systemCPU * 100).rounded()))%")
            }
        }
        .help("Share of samples where the watch CPU was awake (not in the idle loop). The emulator runs faster than the real chip, so compare runs against each other rather than treating this as an absolute figure.")
    }
}

// MARK: - Memory

struct MemoryCard: View {
    @ObservedObject var stats: EmulatorStats

    var body: some View {
        StatCard(title: "Heap", symbol: "memorychip", tint: .green) {
            HStack(alignment: .firstTextBaseline) {
                if let used = stats.heapUsed {
                    let parts = formatBytes(used).split(separator: " ")
                    BigNumber(value: String(parts[0]), unit: parts.count > 1 ? String(parts[1]) : "")
                } else {
                    BigNumber(value: "–", unit: "KB")
                }
                Spacer(minLength: 0)
            }
            Sparkline(values: stats.history.compactMap(\.heapUsed).map(Double.init), color: .green,
                      maxValue: Double(max(1, stats.history.compactMap(\.heapUsed).max() ?? 1)), autoRange: true)
                .frame(height: 30)
            if let size = stats.heapSize, let used = stats.heapUsed {
                CapacityBar(used: Double(used), peak: Double(stats.heapPeak ?? used), total: Double(size), color: .green)
                Text("Peak \(formatBytes(stats.heapPeak ?? used)) of \(formatBytes(size))")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            } else {
                Text("Not running").font(.system(size: 10.5)).foregroundStyle(.tertiary)
            }
        }
        .help("Bytes your app has allocated with malloc and *_create calls, read live from the app heap in the emulator's RAM.")
    }
}

struct CapacityBar: View {
    let used: Double, peak: Double, total: Double
    let color: Color
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule().fill(color.gradient)
                    .frame(width: max(3, geo.size.width * min(1, used / max(1, total))))
                Rectangle().fill(color.opacity(0.9))
                    .frame(width: 1.5)
                    .offset(x: geo.size.width * min(1, peak / max(1, total)))
            }
        }
        .frame(height: 5)
        .animation(.easeOut(duration: 0.4), value: used)
    }
}

// MARK: - Energy

struct EnergyCard: View {
    @ObservedObject var stats: EmulatorStats

    var body: some View {
        StatCard(title: "Energy Impact", symbol: "bolt.fill", tint: .orange) {
            HStack(alignment: .firstTextBaseline) {
                Text(stats.energyImpact.rawValue)
                    .font(.system(size: 20, weight: .semibold, design: .rounded))
                    .foregroundStyle(color)
                    .contentTransition(.opacity)
                Spacer()
            }
            EnergyMeter(level: level)
            Text(stats.energyExplanation)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if stats.isLive {
                HStack(spacing: 14) {
                    Driver(symbol: "rectangle.on.rectangle", label: "Redraws", value: redrawText)
                    Driver(symbol: "cpu", label: "CPU awake", value: "\(Int((stats.cpuBusy * 100).rounded()))%")
                }
            }
        }
        .help("Estimated from what drains a Pebble's battery: how often the screen redraws and how long the CPU stays awake.")
    }

    private var redrawText: String {
        let r = stats.redrawsPerMinute
        if r >= 120 { return String(format: "%.0f/s", r / 60) }
        return String(format: r < 10 ? "%.1f/min" : "%.0f/min", r)
    }

    private var level: Int {
        switch stats.energyImpact {
        case .none, .measuring: 0
        case .low: 1
        case .moderate: 2
        case .high: 3
        }
    }

    private var color: Color {
        switch stats.energyImpact {
        case .none, .measuring: .secondary
        case .low: .green
        case .moderate: .orange
        case .high: .red
        }
    }
}

struct EnergyMeter: View {
    let level: Int
    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<12, id: \.self) { i in
                let active = i < level * 4
                RoundedRectangle(cornerRadius: 2)
                    .fill(active ? segmentColor(i) : Color.secondary.opacity(0.15))
                    .frame(height: 8)
            }
        }
        .animation(.easeOut(duration: 0.3), value: level)
    }
    private func segmentColor(_ i: Int) -> Color {
        i < 4 ? .green : (i < 8 ? .orange : .red)
    }
}

struct Driver: View {
    let symbol: String, label: String, value: String
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 10)).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 0) {
                Text(label).font(.system(size: 9.5)).foregroundStyle(.secondary)
                Text(value).font(.system(size: 12, weight: .semibold, design: .rounded)).monospacedDigit()
            }
        }
    }
}

// MARK: - Display

struct DisplayCard: View {
    @ObservedObject var stats: EmulatorStats

    var body: some View {
        StatCard(title: "Display", symbol: "rectangle.inset.filled", tint: .purple) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                BigNumber(value: stats.isLive ? String(format: "%.0f", stats.redrawsPerMinute) : "–", unit: "redraws/min")
                Spacer()
            }
            Chart(Array(stats.history.suffix(60))) { s in
                BarMark(x: .value("t", s.date), y: .value("redraws", s.redrawsPerMinute))
                    .foregroundStyle(Color.purple.gradient)
            }
            .chartXAxis(.hidden)
            .chartYAxis(.hidden)
            .frame(height: 30)
        }
        .help("How often the screen contents changed, measured from the emulator's display.")
    }
}

// MARK: - Hot functions

struct HotFunctionsCard: View {
    @ObservedObject var stats: EmulatorStats

    var body: some View {
        StatCard(title: "Where the App's CPU Time Goes", symbol: "flame.fill", tint: .red) {
            VStack(spacing: 6) {
                ForEach(stats.hotFunctions) { f in
                    HStack(spacing: 8) {
                        Image(systemName: f.isApp ? "person.crop.square.fill" : "gearshape.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(f.isApp ? Color.accentColor : .secondary)
                        Text(f.name)
                            .font(.system(size: 11, weight: f.isApp ? .semibold : .regular, design: .monospaced))
                            .lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 4)
                        GeometryReader { geo in
                            Capsule().fill(.quaternary)
                                .overlay(alignment: .leading) {
                                    Capsule().fill((f.isApp ? Color.accentColor : .gray).gradient)
                                        .frame(width: max(3, geo.size.width * f.share))
                                }
                        }
                        .frame(width: 54, height: 5)
                        Text("\(Int((f.share * 100).rounded()))%")
                            .font(.system(size: 10.5, design: .rounded)).monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 30, alignment: .trailing)
                    }
                }
            }
        }
        .help("Sampled program counter while your app's task is running. Your functions are blue; PebbleOS functions (drawing, text rendering) are grey.")
    }
}

// MARK: - Binary size

struct BinaryCard: View {
    @ObservedObject var stats: EmulatorStats

    var body: some View {
        StatCard(title: "App Size", symbol: "shippingbox.fill", tint: .brown) {
            if let r = stats.buildReport {
                SizeRow(label: "Code + data in RAM", used: r.ramFootprint, total: r.ramLimit, color: .brown)
                SizeRow(label: "Resources", used: r.resources, total: r.resourcesLimit, color: .teal)
                HStack {
                    Text("Heap available at launch").foregroundStyle(.secondary)
                    Spacer()
                    Text(formatBytes(r.freeHeap)).monospacedDigit()
                }
                .font(.system(size: 11))
            } else {
                Text("Build the app to see its size.").font(.system(size: 11)).foregroundStyle(.tertiary)
            }
        }
    }
}

struct SizeRow: View {
    let label: String, used: Int, total: Int, color: Color
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(label).foregroundStyle(.secondary)
                Spacer()
                Text("\(formatBytes(used)) of \(formatBytes(total))").monospacedDigit()
            }
            .font(.system(size: 11))
            CapacityBar(used: Double(used), peak: Double(used), total: Double(max(1, total)), color: color)
        }
    }
}

// MARK: - Battery (simulated)

struct BatteryCard: View {
    @EnvironmentObject var workspace: Workspace
    @ObservedObject var stats: EmulatorStats

    var body: some View {
        StatCard(title: "Simulated Battery & Connection", symbol: batterySymbol, tint: .green) {
            HStack(spacing: 10) {
                Image(systemName: batterySymbol)
                    .font(.system(size: 18))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(stats.batteryLevel <= 20 ? .red : .green)
                Slider(value: $stats.batteryLevel, in: 0...100, step: 10) { editing in
                    if !editing { workspace.setBattery(Int(stats.batteryLevel), charging: stats.charging) }
                }
                .controlSize(.small)
                Text("\(Int(stats.batteryLevel))%")
                    .font(.system(size: 12, weight: .semibold, design: .rounded)).monospacedDigit()
                    .frame(width: 38, alignment: .trailing)
            }
            HStack {
                Toggle("Charging", isOn: $stats.charging)
                    .onChange(of: stats.charging) { _, c in workspace.setBattery(Int(stats.batteryLevel), charging: c) }
                Spacer()
                Toggle("Phone connected", isOn: $stats.bluetoothConnected)
                    .onChange(of: stats.bluetoothConnected) { _, on in
                        workspace.emulatorCommand(["emu-bt-connection", "--connected", on ? "yes" : "no"])
                    }
            }
            .toggleStyle(.switch)
            .controlSize(.mini)
            .font(.system(size: 11))
            Text("Test how your watchface reacts to a low battery or a lost phone connection.")
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
        }
        .disabled(!stats.isLive)
    }

    private var batterySymbol: String {
        if stats.charging { return "battery.100percent.bolt" }
        switch stats.batteryLevel {
        case ..<13: return "battery.0percent"
        case ..<38: return "battery.25percent"
        case ..<63: return "battery.50percent"
        case ..<88: return "battery.75percent"
        default: return "battery.100percent"
        }
    }
}

struct LegendDot: View {
    let color: Color, text: String
    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text).font(.system(size: 10.5)).foregroundStyle(.secondary).monospacedDigit()
        }
    }
}

struct Sparkline: View {
    let values: [Double]
    let color: Color
    let maxValue: Double
    /// Fit the y-axis to the data (min…max with padding) instead of 0…max, so a steady
    /// large value draws as a line, not a solid block.
    var autoRange = false

    private var domain: ClosedRange<Double> {
        let recent = values.suffix(60)
        guard autoRange, let lo = recent.min(), let hi = recent.max() else { return 0...max(maxValue, 0.0001) }
        let pad = max((hi - lo) * 0.3, max(hi * 0.05, 1))
        return max(0, lo - pad)...(hi + pad)
    }

    var body: some View {
        let points = Array(values.suffix(60).enumerated())
        Chart(points, id: \.offset) { p in
            AreaMark(x: .value("t", p.offset), yStart: .value("base", domain.lowerBound), yEnd: .value("v", p.element))
                .foregroundStyle(LinearGradient(colors: [color.opacity(0.28), color.opacity(0.0)], startPoint: .top, endPoint: .bottom))
                .interpolationMethod(.monotone)
            LineMark(x: .value("t", p.offset), y: .value("v", p.element))
                .foregroundStyle(color)
                .lineStyle(StrokeStyle(lineWidth: 1.5))
                .interpolationMethod(.monotone)
        }
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartXScale(domain: 0...59)
        .chartYScale(domain: domain)
    }
}
