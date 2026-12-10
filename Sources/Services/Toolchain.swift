import Foundation

/// Finds the Pebble CLI, the installed SDK and its ARM toolchain.
/// GUI apps don't inherit the shell's PATH, so everything is resolved to absolute paths here.
struct Toolchain {
    static let shared = Toolchain()

    let home = FileManager.default.homeDirectoryForCurrentUser

    var sdksDirectory: URL {
        home.appendingPathComponent("Library/Application Support/Pebble SDK/SDKs", isDirectory: true)
    }

    /// The active SDK (the `current` symlink, resolved).
    var sdkRoot: URL? {
        let current = sdksDirectory.appendingPathComponent("current")
        let resolved = current.resolvingSymlinksInPath()
        return FileManager.default.fileExists(atPath: resolved.path) ? resolved : nil
    }

    var sdkVersion: String? { sdkRoot?.lastPathComponent }

    var pebble: URL? {
        let candidates = [
            home.appendingPathComponent(".local/bin/pebble"),
            URL(fileURLWithPath: "/opt/homebrew/bin/pebble"),
            URL(fileURLWithPath: "/usr/local/bin/pebble"),
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    var armBin: URL? { sdkRoot?.appendingPathComponent("toolchain/arm-none-eabi/bin") }
    var gdb: URL? { armBin?.appendingPathComponent("arm-none-eabi-gdb") }
    var objdump: URL? { armBin?.appendingPathComponent("arm-none-eabi-objdump") }
    var gcc: URL? { armBin?.appendingPathComponent("arm-none-eabi-gcc") }

    func firmwareElf(platform: String) -> URL? {
        sdkRoot?.appendingPathComponent("sdk-core/pebble/\(platform)/qemu/\(platform)_sdk_debug.elf")
    }

    func includeDirectory(platform: String) -> URL? {
        sdkRoot?.appendingPathComponent("sdk-core/pebble/\(platform)/include")
    }

    /// Where pebble-tool records the running emulators (ports, pids).
    var emulatorInfoFile: URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("pb-emulator.json")
    }

    var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        var path = [
            home.appendingPathComponent(".local/bin").path,
            "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin",
        ]
        if let armBin { path.append(armBin.path) }
        if let existing = env["PATH"] { path.append(existing) }
        env["PATH"] = path.joined(separator: ":")
        env["PYTHONWARNINGS"] = "ignore"
        env["PYTHONUNBUFFERED"] = "1"
        env["TERM"] = "dumb"
        env["NO_COLOR"] = "1"
        return env
    }

    var isReady: Bool { pebble != nil && sdkRoot != nil }

    /// Ports of the running emulator for a platform, as pebble-tool saved them.
    func emulatorPorts(platform: String) -> (gdb: Int, qemu: Int)? {
        guard let data = try? Data(contentsOf: emulatorInfoFile),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let byVersion = json[platform] as? [String: Any] else { return nil }
        let entry = (sdkVersion.flatMap { byVersion[$0] } ?? byVersion.values.first) as? [String: Any]
        guard let qemu = entry?["qemu"] as? [String: Any],
              let gdb = qemu["gdb"] as? Int, let port = qemu["port"] as? Int,
              let pid = qemu["pid"] as? Int32, kill(pid, 0) == 0 else { return nil }
        return (gdb, port)
    }
}

enum PebblePlatform: String, CaseIterable, Identifiable {
    case emery, gabbro, basalt, chalk, diorite, flint, aplite
    var id: String { rawValue }

    var watchName: String {
        switch self {
        case .emery: "Pebble Time 2"
        case .gabbro: "Pebble Round 2"
        case .basalt: "Pebble Time"
        case .chalk: "Pebble Time Round"
        case .diorite: "Pebble 2"
        case .flint: "Pebble 2 Duo"
        case .aplite: "Pebble Classic"
        }
    }

    var screenSize: CGSize {
        switch self {
        case .emery: CGSize(width: 200, height: 228)
        case .gabbro: CGSize(width: 260, height: 260)
        case .chalk: CGSize(width: 180, height: 180)
        default: CGSize(width: 144, height: 168)
        }
    }

    var isRound: Bool { self == .chalk || self == .gabbro }
}
