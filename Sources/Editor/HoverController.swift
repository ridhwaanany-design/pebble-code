import AppKit
import SwiftUI

/// What hovering a symbol shows: what the SDK docs say about it and its declaration from the header
/// (or from your own code).
struct HoverInfo: Equatable {
    var name: String
    var kind: String            // function, struct, enum, typedef, macro… ("" if unknown)
    var brief: String = ""
    var platforms: [String] = []
    var declaration: String = ""
    var location: String = ""   // "pebble.h:212" or "tally.c:14"
    /// From the SDK (never changes, so it can be cached) rather than the project.
    var fromSDK = false
}

/// The hover card: appears at the pointer after a short rest on a symbol, fades and slides in, and goes
/// away as soon as the pointer leaves the word, a key is pressed or the view scrolls.
@MainActor
final class HoverController {
    weak var textView: CodeTextView?
    private var panel: NSPanel?
    private var host: NSHostingController<HoverCard>?
    private(set) var shownRange: NSRange?
    var isVisible: Bool { shownRange != nil }

    func show(_ info: HoverInfo, wordRange: NSRange, wordRect: NSRect, theme: EditorTheme) {
        guard let tv = textView, let window = tv.window, window.isVisible else { return }
        let card = HoverCard(info: info, theme: theme)
        let host = self.host ?? NSHostingController(rootView: card)
        host.rootView = card
        self.host = host
        let size = host.sizeThatFits(in: CGSize(width: 460, height: 600))
        let width = min(max(size.width, 220), 460), height = min(size.height, 420)

        // Below the word, left-aligned with it; above it if there's no room below.
        let onScreen = window.convertToScreen(tv.convert(wordRect, to: nil))
        var frame = NSRect(x: onScreen.minX - 10, y: onScreen.minY - height - 6, width: width, height: height)
        if let screen = window.screen?.visibleFrame {
            if frame.minY < screen.minY + 8 { frame.origin.y = onScreen.maxY + 6 }
            frame.origin.x = min(max(frame.minX, screen.minX + 8), screen.maxX - 8 - width)
        }
        let panel = self.panel ?? makePanel(host)
        self.panel = panel
        let wasVisible = isVisible
        shownRange = wordRange
        if panel.parent == nil { window.addChildWindow(panel, ordered: .above) }
        if wasVisible {
            panel.setFrame(frame, display: true)
            panel.alphaValue = 1
        } else {
            // Fade in while sliding 4 pt toward its place.
            panel.alphaValue = 0
            panel.setFrame(frame.offsetBy(dx: 0, dy: 4), display: true)
            panel.orderFront(nil)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
                panel.animator().setFrame(frame, display: true)
            }
        }
    }

    func hide() {
        guard let panel, shownRange != nil else { return }
        shownRange = nil
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.08
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.shownRange == nil else { return }
                panel.parent?.removeChildWindow(panel)
                panel.orderOut(nil)
            }
        })
    }

    private func makePanel(_ host: NSHostingController<HoverCard>) -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.ignoresMouseEvents = true
        panel.contentViewController = host
        host.view.wantsLayer = true
        host.view.layer?.cornerRadius = 10
        host.view.layer?.masksToBounds = true
        return panel
    }

    // MARK: Finding the declaration

    private static var fileLines: [URL: [String]] = [:]

    /// The declaration starting at `line` (1-based): a prototype or macro up to its end, a struct or
    /// enum with its body, a function's signature without its body. At most 24 lines.
    /// A struct's full definition (`typedef struct Name { … } Name;`) from the same header, for names
    /// that are also macros (GRect, GPoint, GSize…), where clangd points at the macro.
    static func structDefinition(named name: String, in url: URL) -> (String, Int)? {
        _ = declaration(in: url, line: 1)   // fills the cache
        guard let lines = fileLines[url] else { return nil }
        guard let end = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "} \(name);" }) else { return nil }
        var start = end
        while start > 0, start > end - 40 {
            let t = lines[start].trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("typedef struct") || t.hasPrefix("struct \(name)") || t.hasPrefix("typedef union") { break }
            start -= 1
        }
        return declaration(in: url, line: start + 1).map { ($0, start + 1) }
    }

    static func declaration(in url: URL, line: Int) -> String? {
        let lines: [String]
        if let cached = fileLines[url] { lines = cached } else {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            lines = text.components(separatedBy: "\n")
            fileLines[url] = lines
        }
        guard lines.indices.contains(line - 1) else { return nil }
        var out: [String] = []
        var depth = 0, sawBrace = false
        var i = line - 1
        while i < lines.count, out.count < 24 {
            let l = lines[i]
            if !sawBrace, !l.trimmingCharacters(in: .whitespaces).hasPrefix("#"), let brace = l.firstIndex(of: "{") {
                let soFar = (out + [String(l[..<brace])]).joined(separator: " ")
                let isAggregate = ["struct", "enum", "union", "typedef"].contains { soFar.contains($0) }
                if soFar.contains("("), !isAggregate {
                    // A function definition: its signature, not its body.
                    let head = String(l[..<brace]).trimmingCharacters(in: .whitespaces)
                    if !head.isEmpty { out.append(head) }
                    break
                }
            }
            out.append(l)
            for c in l { if c == "{" { depth += 1; sawBrace = true } else if c == "}" { depth -= 1 } }
            let trimmed = l.trimmingCharacters(in: .whitespaces)
            if sawBrace && depth <= 0 && (trimmed.hasSuffix(";") || trimmed.hasSuffix("}")) { break }
            if !sawBrace && (trimmed.hasSuffix(";") || (trimmed.hasPrefix("#define") && !trimmed.hasSuffix("\\"))) { break }
            i += 1
        }
        // Drop the common indent.
        let indent = out.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .map { $0.prefix { $0 == " " || $0 == "\t" }.count }.min() ?? 0
        let text = out.map { String($0.dropFirst(min(indent, $0.count))) }.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}

struct HoverCard: View {
    let info: HoverInfo
    let theme: EditorTheme

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                if !info.kind.isEmpty {
                    Text(info.kind.uppercased())
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5).padding(.vertical, 1.5)
                        .background(Capsule().fill(Color.primary.opacity(0.08)))
                }
                Text(info.name).font(.system(size: 13, weight: .semibold, design: .monospaced))
                Spacer(minLength: 12)
                if !info.location.isEmpty {
                    Text(info.location).font(.system(size: 10.5)).foregroundStyle(.tertiary)
                }
            }
            if !info.declaration.isEmpty {
                Text(highlighted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10).padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color(nsColor: theme.background)))
            }
            if !info.brief.isEmpty {
                Text(info.brief).font(.system(size: 12)).foregroundStyle(.primary.opacity(0.85))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !info.platforms.isEmpty {
                HStack(spacing: 4) {
                    ForEach(info.platforms, id: \.self) { p in
                        Text(p).font(.system(size: 9.5, weight: .medium)).foregroundStyle(.secondary)
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Capsule().fill(Color.primary.opacity(0.07)))
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: 460, alignment: .leading)
        .background(.regularMaterial)
    }

    /// The declaration in the editor's own colours.
    private var highlighted: AttributedString {
        let storage = NSTextStorage(string: info.declaration)
        SyntaxHighlighter(language: .c).apply(to: storage, theme: theme)
        let font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        storage.addAttribute(.font, value: font, range: NSRange(location: 0, length: storage.length))
        storage.removeAttribute(.shadow, range: NSRange(location: 0, length: storage.length))
        return (try? AttributedString(storage, including: \.appKit)) ?? AttributedString(info.declaration)
    }
}
