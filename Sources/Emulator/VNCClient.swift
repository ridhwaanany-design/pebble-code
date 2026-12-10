import Foundation
import Network
import CoreGraphics
import Combine

/// A small RFB (VNC) client for QEMU's display: raw encoding, 32-bit BGRX pixels.
/// Publishes the watch screen as a CGImage and sends button presses as key events.
@MainActor
final class VNCClient: ObservableObject {
    enum Status: Equatable { case idle, connecting, connected }

    @Published private(set) var image: CGImage?
    @Published private(set) var status: Status = .idle
    /// Timestamps of frames whose pixels actually changed (for the redraw-rate stat).
    private(set) var changeTimes: [Date] = []

    var cropSize: CGSize?
    /// The emulator renders the panel unlit; this maps unlit channel values back to lit ones
    /// (exact, per platform, taken from pebble-tool's screenshot correction).
    var unlitToLit: [UInt8: UInt8] = [33: 85, 66: 170, 100: 255]

    /// How each of the 64 panel colours actually looks on the Pebble's reflective LCD
    /// (pebble-tool's screenshot colour correction). Index: (r/85)*16 + (g/85)*4 + b/85.
    static let panelColors: [(UInt8, UInt8, UInt8)] = {
        var t = [(UInt8, UInt8, UInt8)](repeating: (0, 0, 0), count: 64)
        t[0] = (0, 0, 0)
        t[1] = (0, 30, 65)
        t[2] = (0, 67, 135)
        t[3] = (0, 104, 202)
        t[4] = (43, 74, 44)
        t[5] = (39, 81, 79)
        t[6] = (22, 99, 141)
        t[7] = (0, 125, 206)
        t[8] = (94, 152, 96)
        t[9] = (92, 155, 114)
        t[10] = (87, 165, 162)
        t[11] = (76, 180, 219)
        t[12] = (142, 227, 145)
        t[13] = (142, 230, 158)
        t[14] = (138, 235, 192)
        t[15] = (132, 245, 241)
        t[16] = (74, 22, 27)
        t[17] = (72, 39, 72)
        t[18] = (64, 72, 138)
        t[19] = (47, 107, 204)
        t[20] = (86, 78, 54)
        t[21] = (84, 84, 84)
        t[22] = (79, 103, 144)
        t[23] = (65, 128, 208)
        t[24] = (117, 154, 100)
        t[25] = (117, 157, 118)
        t[26] = (113, 166, 164)
        t[27] = (105, 181, 221)
        t[28] = (158, 229, 148)
        t[29] = (157, 231, 160)
        t[30] = (155, 236, 194)
        t[31] = (149, 246, 242)
        t[32] = (153, 53, 63)
        t[33] = (152, 62, 90)
        t[34] = (149, 86, 148)
        t[35] = (143, 116, 210)
        t[36] = (157, 91, 77)
        t[37] = (157, 96, 100)
        t[38] = (154, 112, 153)
        t[39] = (149, 135, 213)
        t[40] = (175, 160, 114)
        t[41] = (174, 163, 130)
        t[42] = (171, 171, 171)
        t[43] = (167, 186, 226)
        t[44] = (201, 232, 157)
        t[45] = (201, 234, 167)
        t[46] = (199, 240, 200)
        t[47] = (195, 249, 247)
        t[48] = (227, 84, 98)
        t[49] = (226, 88, 116)
        t[50] = (225, 106, 163)
        t[51] = (222, 131, 220)
        t[52] = (230, 110, 107)
        t[53] = (230, 114, 124)
        t[54] = (227, 127, 167)
        t[55] = (225, 148, 223)
        t[56] = (241, 170, 134)
        t[57] = (241, 173, 147)
        t[58] = (239, 181, 184)
        t[59] = (236, 195, 235)
        t[60] = (255, 238, 171)
        t[61] = (255, 241, 181)
        t[62] = (255, 246, 211)
        t[63] = (255, 255, 255)
        return t
    }()

    /// Show colours as the real panel renders them (muted), instead of the raw palette.
    var panelAccurate: Bool { UserDefaults.standard.object(forKey: "panelAccurateColors") as? Bool ?? true }

    static func backlightTable(for platform: String) -> [UInt8: UInt8] {
        switch platform {
        case "emery": [33: 85, 66: 170, 100: 255]
        case "gabbro": [60: 85, 120: 170, 180: 255]
        case "flint": [180: 255]
        case "aplite": [170: 254]
        case "diorite": [170: 226]
        default: [:]
        }
    }
    private var connection: NWConnection?
    private var buffer = Data()
    private var width = 0, height = 0
    private var pixels: [UInt8] = []
    private var wanted = false
    private var generation = 0
    private var publishScheduled = false

    nonisolated static let port: UInt16 = 5901

    enum Button: UInt32 { case back = 0xff51, up = 0xff52, select = 0xff53, down = 0xff54 }

    func start() {
        wanted = true
        if connection == nil { connect() }
    }

    func stop() {
        wanted = false
        teardown()
        status = .idle
    }

    private func teardown() {
        generation += 1
        connection?.cancel()
        connection = nil
        buffer.removeAll()
    }

    private func connect() {
        guard wanted else { return }
        teardown()
        status = .connecting
        let gen = generation
        let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: Self.port)!, using: .tcp)
        connection = conn
        conn.stateUpdateHandler = { [weak self] state in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, gen == self.generation else { return }
                    switch state {
                    case .ready: Task { await self.handshake(gen) }
                    case .failed, .cancelled, .waiting: self.retry(gen)
                    default: break
                    }
                }
            }
        }
        conn.start(queue: .global(qos: .userInitiated))
    }

    private func retry(_ gen: Int) {
        guard gen == generation, wanted else { return }
        connection?.cancel()
        connection = nil
        status = .connecting
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, self.wanted, self.connection == nil else { return }
            self.connect()
        }
    }

    /// Reconnects, e.g. after the emulator was restarted.
    func reconnect() { if wanted { connect() } }

    func press(_ button: Button) {
        sendKey(button.rawValue, down: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            self?.sendKey(button.rawValue, down: false)
        }
    }

    func sendKey(_ keysym: UInt32, down: Bool) {
        var msg = Data([4, down ? 1 : 0, 0, 0])
        msg.append(be32(keysym))
        connection?.send(content: msg, completion: .idempotent)
    }

    // MARK: - Protocol

    private func handshake(_ gen: Int) async {
        do {
            _ = try await read(12, gen)
            send(Data("RFB 003.008\n".utf8))
            let n = Int(try await read(1, gen)[0])
            let types = try await read(n, gen)
            guard types.contains(1) else { throw VNCError.protocolError }
            send(Data([1]))                            // security: None
            let result = try await read(4, gen)
            guard result.allSatisfy({ $0 == 0 }) else { throw VNCError.protocolError }
            send(Data([1]))                            // ClientInit: shared
            let header = try await read(24, gen)
            width = Int(header[0]) << 8 | Int(header[1])
            height = Int(header[2]) << 8 | Int(header[3])
            let nameLen = Int(be32(header, 20))
            _ = try await read(nameLen, gen)
            pixels = [UInt8](repeating: 0, count: width * height * 4)

            // SetPixelFormat: 32bpp, depth 24, little endian, true colour, R<<16 G<<8 B
            var pf = Data([0, 0, 0, 0, 32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0])
            pf[0] = 0
            send(pf)
            // SetEncodings: Raw, DesktopSize
            var enc = Data([2, 0, 0, 2])
            enc.append(be32(0)); enc.append(be32(UInt32(bitPattern: -223)))
            send(enc)
            status = .connected
            if connectedAt == nil { connectedAt = Date() }
            requestUpdate(incremental: false)
            try await messageLoop(gen)
        } catch {
            retry(gen)
        }
    }

    private func messageLoop(_ gen: Int) async throws {
        while gen == generation {
            let type = try await read(1, gen)[0]
            switch type {
            case 0:   // FramebufferUpdate
                let hdr = try await read(3, gen)
                let rects = Int(hdr[1]) << 8 | Int(hdr[2])
                var changed = false
                for _ in 0..<rects {
                    let r = try await read(12, gen)
                    let x = Int(r[0]) << 8 | Int(r[1]), y = Int(r[2]) << 8 | Int(r[3])
                    let w = Int(r[4]) << 8 | Int(r[5]), h = Int(r[6]) << 8 | Int(r[7])
                    let encoding = Int32(bitPattern: be32(r, 8))
                    if encoding == 0 {
                        let data = try await read(w * h * 4, gen)
                        blit(data, x: x, y: y, w: w, h: h)
                        changed = true
                    } else if encoding == -223 {
                        width = w; height = h
                        pixels = [UInt8](repeating: 0, count: w * h * 4)
                    }
                }
                if changed { recordChange(); schedulePublish() }
                requestUpdate(incremental: true)
            case 1:   // SetColourMapEntries
                let hdr = try await read(5, gen)
                let n = Int(hdr[3]) << 8 | Int(hdr[4])
                _ = try await read(n * 6, gen)
            case 2:   // Bell
                break
            case 3:   // ServerCutText
                let hdr = try await read(7, gen)
                _ = try await read(Int(be32(hdr, 3)), gen)
            default:
                throw VNCError.protocolError
            }
        }
    }

    private func blit(_ data: [UInt8], x: Int, y: Int, w: Int, h: Int) {
        guard x + w <= width, y + h <= height else { return }
        data.withUnsafeBytes { src in
            pixels.withUnsafeMutableBytes { dst in
                for row in 0..<h {
                    let from = row * w * 4
                    let to = ((y + row) * width + x) * 4
                    dst.baseAddress!.advanced(by: to).copyMemory(from: src.baseAddress!.advanced(by: from), byteCount: w * 4)
                }
            }
        }
    }

    private func recordChange() {
        let now = Date()
        changeTimes.append(now)
        changeTimes.removeAll { now.timeIntervalSince($0) > 60 }
    }

    /// Redraws in the last `window` seconds, scaled to a per-minute rate.
    /// Averaged over up to the last minute (and at least 15 s) so a launch animation doesn't dominate.
    func redrawsPerMinute() -> Double {
        let now = Date()
        let window = max(15, min(60, now.timeIntervalSince(connectedAt ?? now)))
        let n = changeTimes.filter { now.timeIntervalSince($0) <= window }.count
        return Double(n) * 60 / window
    }

    private var connectedAt: Date?

    /// Forget redraw history, e.g. after the app was reinstalled.
    func resetRedrawStats() {
        changeTimes.removeAll()
        connectedAt = Date()
    }

    private func schedulePublish() {
        guard !publishScheduled else { return }
        publishScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 60) { [weak self] in
            guard let self else { return }
            self.publishScheduled = false
            self.image = self.makeImage()
        }
    }

    private func makeImage() -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        let cw = min(width, Int(cropSize?.width ?? CGFloat(width)))
        let ch = min(height, Int(cropSize?.height ?? CGFloat(height)))
        var out = [UInt8](repeating: 0, count: cw * ch * 4)
        for row in 0..<ch {
            let from = row * width * 4
            out.replaceSubrange((row * cw * 4)..<((row + 1) * cw * 4), with: pixels[from..<(from + cw * 4)])
        }
        if !unlitToLit.isEmpty {
            var lut = [UInt8](0...255)
            for (k, v) in unlitToLit { lut[Int(k)] = v }
            for i in 0..<out.count where i & 3 != 3 { out[i] = lut[Int(out[i])] }
        }
        if panelAccurate {
            // Pixels are B,G,R,X. Map each 2-bit-per-channel palette colour to its on-panel appearance;
            // anything off-palette (e.g. anti-aliasing on other platforms) is left as is.
            let table = Self.panelColors
            var i = 0
            while i + 3 < out.count {
                let b = out[i], g = out[i + 1], r = out[i + 2]
                if r % 85 == 0, g % 85 == 0, b % 85 == 0 {
                    let c = table[Int(r / 85) * 16 + Int(g / 85) * 4 + Int(b / 85)]
                    out[i] = c.2; out[i + 1] = c.1; out[i + 2] = c.0
                }
                i += 4
            }
        }
        guard let provider = CGDataProvider(data: Data(out) as CFData) else { return nil }
        return CGImage(width: cw, height: ch, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: cw * 4,
                       space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    private func requestUpdate(incremental: Bool) {
        var msg = Data([3, incremental ? 1 : 0])
        msg.append(be16(0)); msg.append(be16(0))
        msg.append(be16(UInt16(width))); msg.append(be16(UInt16(height)))
        send(msg)
    }

    // MARK: - IO

    private func send(_ data: Data) {
        connection?.send(content: data, completion: .idempotent)
    }

    private func read(_ count: Int, _ gen: Int) async throws -> [UInt8] {
        while buffer.count < count {
            guard gen == generation, let conn = connection else { throw VNCError.closed }
            let chunk: Data = try await withCheckedThrowingContinuation { cont in
                conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, isComplete, error in
                    if let error { cont.resume(throwing: error) }
                    else if let data, !data.isEmpty { cont.resume(returning: data) }
                    else if isComplete { cont.resume(throwing: VNCError.closed) }
                    else { cont.resume(returning: Data()) }
                }
            }
            buffer.append(chunk)
        }
        let out = [UInt8](buffer.prefix(count))
        buffer.removeFirst(count)
        return out
    }

    enum VNCError: Error { case closed, protocolError }

    private func be16(_ v: UInt16) -> Data { Data([UInt8(v >> 8), UInt8(v & 0xff)]) }
    private func be32(_ v: UInt32) -> Data { Data([UInt8(v >> 24), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)]) }
    private func be32(_ b: [UInt8], _ o: Int) -> UInt32 {
        return UInt32(b[o]) << 24 | UInt32(b[o + 1]) << 16 | UInt32(b[o + 2]) << 8 | UInt32(b[o + 3])
    }
}
