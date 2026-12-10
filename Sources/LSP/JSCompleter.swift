import Foundation

/// JavaScript completion without a language server: Pebble/Alloy APIs plus words from the project.
enum JSCompleter {
    static func handles(_ url: URL) -> Bool { ["js", "mjs", "json"].contains(url.pathExtension.lowercased()) }

    private static let api: [(String, String, CompletionItem.Kind)] = [
        // PebbleKit JS (phone)
        ("Pebble.addEventListener", "('ready' | 'appmessage' | 'showConfiguration' | 'webviewclosed', fn)", .function),
        ("Pebble.sendAppMessage", "(dict, onSuccess, onFailure)", .function),
        ("Pebble.showSimpleNotificationOnPebble", "(title, text)", .function),
        ("Pebble.openURL", "(url)", .function),
        ("Pebble.getAccountToken", "() -> string", .function),
        ("Pebble.getWatchToken", "() -> string", .function),
        ("Pebble.getActiveWatchInfo", "() -> { platform, model, language, firmware }", .function),
        ("Pebble.timelineSubscribe", "(topic, onSuccess, onFailure)", .function),
        ("localStorage.getItem", "(key)", .function),
        ("localStorage.setItem", "(key, value)", .function),
        ("navigator.geolocation.getCurrentPosition", "(success, error, options)", .function),
        ("XMLHttpRequest", "class", .type),
        ("console.log", "(...args)", .function),
        ("console.error", "(...args)", .function),
        ("JSON.parse", "(text)", .function),
        ("JSON.stringify", "(value)", .function),
        // Alloy (Moddable, on the watch)
        ("watch.addEventListener", "('secondchange' | 'minutechange' | 'hourchange' | 'daychange' | 'connected', fn)", .function),
        ("watch.removeEventListener", "(event, fn)", .function),
        ("screen", "global display", .variable),
        ("Poco", "import Poco from \"commodetto/Poco\"", .type),
        ("render.begin", "(x?, y?, w?, h?)", .function),
        ("render.end", "()", .function),
        ("render.makeColor", "(r, g, b) -> color", .function),
        ("render.fillRectangle", "(color, x, y, w, h)", .function),
        ("render.blendRectangle", "(color, blend, x, y, w, h)", .function),
        ("render.drawText", "(text, font, color, x, y, width?)", .function),
        ("render.getTextWidth", "(text, font) -> number", .function),
        ("render.drawBitmap", "(bitmap, x, y, sx?, sy?, sw?, sh?)", .function),
        ("render.drawPixel", "(color, x, y)", .function),
        ("render.clip", "(x, y, w, h)", .function),
        ("render.origin", "(x, y)", .function),
        ("render.width", "number", .field),
        ("render.height", "number", .field),
        ("render.Font", "new render.Font(name, size)", .type),
        ("font.height", "number", .field),
        ("Timer.set", "(callback, delay, repeat?)", .function),
        ("Timer.repeat", "(callback, interval)", .function),
        ("Timer.clear", "(id)", .function),
        ("Date", "class", .type),
        ("Math.floor", "(x)", .function), ("Math.round", "(x)", .function), ("Math.sin", "(x)", .function),
        ("Math.cos", "(x)", .function), ("Math.PI", "number", .constant), ("Math.min", "(...)", .function),
        ("Math.max", "(...)", .function),
    ]

    private static let keywords = ["function", "const", "let", "var", "return", "if", "else", "for", "while",
                                   "import", "export", "default", "class", "new", "this", "true", "false",
                                   "null", "undefined", "async", "await", "switch", "case", "break", "typeof"]

    /// `prefix` may contain dots ("render.dr") so member APIs complete too.
    static func completions(prefix: String, documentText: String, projectTexts: [String]) -> [CompletionItem] {
        guard !prefix.isEmpty else { return [] }
        let lower = prefix.lowercased()
        var seen = Set<String>()
        var items: [CompletionItem] = []

        for (name, detail, kind) in api {
            // Match the full dotted name, or just the member part ("drawText" matches "render.drawText").
            let member = name.split(separator: ".").last.map(String.init) ?? name
            let matchesFull = name.lowercased().hasPrefix(lower)
            let matchesMember = !prefix.contains(".") && member.lowercased().hasPrefix(lower)
            guard matchesFull || matchesMember else { continue }
            let insert = matchesFull ? String(name.dropFirst(prefix.count - (prefix.split(separator: ".", omittingEmptySubsequences: false).last?.count ?? 0)))
                                     : member
            let key = insert
            if seen.insert(key).inserted {
                items.append(CompletionItem(label: matchesFull ? name : member, insertText: insert,
                                            detail: detail, kind: kind))
            }
        }
        let lastPart = String(prefix.split(separator: ".", omittingEmptySubsequences: false).last ?? "")
        guard !lastPart.isEmpty else { return items }
        for kw in keywords where kw.hasPrefix(lastPart) && kw != lastPart && seen.insert(kw).inserted {
            items.append(CompletionItem(label: kw, insertText: kw, detail: "keyword", kind: .keyword))
        }
        let words = Self.words(in: [documentText] + projectTexts)
        for w in words where w.count > lastPart.count && w.lowercased().hasPrefix(lastPart.lowercased()) && seen.insert(w).inserted {
            items.append(CompletionItem(label: w, insertText: w, detail: "", kind: .word))
        }
        return items
    }

    /// Names of two or more characters ("id", "el" are variables too).
    private static let wordRegex = try! NSRegularExpression(pattern: #"[A-Za-z_$][A-Za-z0-9_$]+"#)

    static func words(in texts: [String]) -> [String] {
        var set = Set<String>()
        for text in texts {
            let ns = text as NSString
            for m in wordRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                set.insert(ns.substring(with: m.range))
            }
        }
        return set.sorted()
    }
}
