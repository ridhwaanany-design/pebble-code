import SwiftUI
import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Shows an image file from the project: PNG, JPEG, GIF (animated), WebP, HEIC, TIFF, BMP, ICO,
/// ICNS, SVG and PDF, anything macOS can decode. Bitmaps stay pixel-sharp when zoomed, since watch
/// images are small and their exact pixels are the point; transparency shows as a checkerboard.
struct ImageViewer: View {
    @ObservedObject var document: EditorDocument
    @State private var loaded: LoadedImage?
    @State private var failed = false
    /// nil = fit the view (but only whole-number upscaling for bitmaps, so pixels stay square).
    @State private var zoom: CGFloat?

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
                ZStack {
                    Color(nsColor: .textBackgroundColor).opacity(0.5)
                    if let loaded {
                        let scale = effectiveScale(loaded, in: geo.size)
                        let size = CGSize(width: loaded.size.width * scale, height: loaded.size.height * scale)
                        ScrollView([.horizontal, .vertical]) {
                            ZStack {
                                Checkerboard().frame(width: size.width, height: size.height)
                                CrispImage(image: loaded.image, smooth: loaded.isVector)
                                    .frame(width: size.width, height: size.height)
                            }
                            .overlay(Rectangle().strokeBorder(Color.primary.opacity(0.15), lineWidth: 1))
                            .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
                            .padding(24)
                            .frame(minWidth: geo.size.width, minHeight: geo.size.height)
                        }
                    } else if failed {
                        ContentUnavailableView("Can't show this image", systemImage: "photo.badge.exclamationmark",
                                               description: Text("macOS couldn't decode \(document.name)."))
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
            }
            Divider()
            footer
        }
        .task(id: "\(document.url.path)#\(document.diskRevision)") { load() }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let loaded {
                Text(loaded.summary).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button { step(-1) } label: { Image(systemName: "minus.magnifyingglass") }
                .help("Zoom out (⌘-)")
                .keyboardShortcut("-", modifiers: .command)
            Button("Fit") { zoom = nil }
                .help("Fit the image to the view")
                .foregroundStyle(zoom == nil ? Color.accentColor : .primary)
            Button("1×") { zoom = 1 }
                .help("Actual size: one screen point per pixel")
                .foregroundStyle(zoom == 1 ? Color.accentColor : .primary)
            Button { step(1) } label: { Image(systemName: "plus.magnifyingglass") }
                .help("Zoom in (⌘+)")
                .keyboardShortcut("=", modifiers: .command)
            if let z = zoom {
                Text("\(Int((z * 100).rounded()))%").monospacedDigit().foregroundStyle(.secondary).frame(width: 52, alignment: .trailing)
            }
        }
        .buttonStyle(.borderless)
        .font(.system(size: 11))
        .padding(.horizontal, 12)
        .frame(height: 26)
        .chrome(.panel, fallback: .bar)
    }

    private static let steps: [CGFloat] = [0.125, 0.25, 0.5, 1, 2, 3, 4, 6, 8, 12, 16, 24, 32]

    private func step(_ dir: Int) {
        let current = zoom ?? lastFit
        if dir > 0 { zoom = Self.steps.first { $0 > current + 0.001 } ?? Self.steps.last! }
        else { zoom = Self.steps.last { $0 < current - 0.001 } ?? Self.steps.first! }
    }

    @State private var lastFit: CGFloat = 1

    private func effectiveScale(_ img: LoadedImage, in view: CGSize) -> CGFloat {
        if let zoom { return zoom }
        let room = CGSize(width: max(1, view.width - 48), height: max(1, view.height - 48))
        var fit = min(room.width / img.size.width, room.height / img.size.height)
        if !img.isVector, fit >= 1 { fit = max(1, min(fit.rounded(.down), 16)) }   // whole pixels only
        if img.isVector { fit = min(fit, 4) }
        DispatchQueue.main.async { if lastFit != fit { lastFit = fit } }
        return fit
    }

    private func load() {
        let url = document.url
        let ext = url.pathExtension.lowercased()
        guard let image = NSImage(contentsOf: url), image.isValid else { failed = true; loaded = nil; return }
        failed = false
        var size = image.size
        var pixels: CGSize?
        var frames = 1
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil) {
            frames = CGImageSourceGetCount(src)
            if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
               let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int {
                pixels = CGSize(width: w, height: h)
            }
        }
        let isVector = ["pdf", "svg"].contains(ext)
        // Bitmaps are shown at one point per pixel at 1×, whatever DPI the file claims.
        if let pixels, !isVector { size = pixels }
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        let kind = UTType(filenameExtension: ext)?.localizedDescription ?? ext.uppercased()
        var parts = [kind]
        parts.append(isVector ? "\(Int(size.width)) × \(Int(size.height)) pt" : "\(Int(size.width)) × \(Int(size.height)) px")
        if frames > 1 { parts.append("\(frames) frames") }
        parts.append(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
        loaded = LoadedImage(image: image, size: CGSize(width: max(1, size.width), height: max(1, size.height)),
                             isVector: isVector, summary: parts.joined(separator: " · "))
    }

    struct LoadedImage {
        let image: NSImage
        let size: CGSize
        let isVector: Bool
        let summary: String
    }
}

/// NSImageView so animated GIFs play, with nearest-neighbour scaling for bitmaps.
private struct CrispImage: NSViewRepresentable {
    let image: NSImage
    let smooth: Bool

    func makeNSView(context: Context) -> NSImageView {
        let v = PixelImageView()
        v.imageScaling = .scaleAxesIndependently
        v.animates = true
        v.isEditable = false
        v.wantsLayer = true
        return v
    }

    func updateNSView(_ v: NSImageView, context: Context) {
        if v.image !== image { v.image = image }
        (v as? PixelImageView)?.smooth = smooth
        v.layer?.magnificationFilter = smooth ? .linear : .nearest
        v.layer?.minificationFilter = .linear
    }
}

private final class PixelImageView: NSImageView {
    var smooth = false { didSet { if smooth != oldValue { needsDisplay = true } } }
    override func draw(_ dirtyRect: NSRect) {
        NSGraphicsContext.current?.imageInterpolation = smooth ? .high : .none
        super.draw(dirtyRect)
    }
}

/// Grey and white squares behind transparent pixels, like Preview and Photoshop.
private struct Checkerboard: View {
    var body: some View {
        Canvas { ctx, size in
            let s: CGFloat = 8
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(white: 0.96)))
            var y: CGFloat = 0, row = 0
            while y < size.height {
                var x: CGFloat = row % 2 == 0 ? 0 : s
                while x < size.width {
                    ctx.fill(Path(CGRect(x: x, y: y, width: s, height: s)), with: .color(Color(white: 0.84)))
                    x += s * 2
                }
                y += s; row += 1
            }
        }
    }
}
