import Foundation
import AppKit

/// Converts the Pebble docs' Markdown to HTML styled like Apple's developer documentation.
/// Handles headings, fenced code (highlighted with the editor's tokenizer), tables, lists,
/// quotes, inline code/links/emphasis, and turns C declarations into anchored signature blocks.
enum MarkdownHTML {
    static func render(_ page: DocPage, anchor: String? = nil) -> String {
        let body = convert(page.markdown, isCReference: page.collection == .c)
        let crumbs = ([page.collection.title] + page.path.dropLast()).map(escape).joined(separator: " <span class=\"sep\">›</span> ")
        return """
        <!DOCTYPE html><html><head><meta charset="utf-8"><style>\(css)</style></head>
        <body><main>
        <div class="crumbs">\(crumbs)</div>
        <h1 class="title">\(escape(page.title))</h1>
        \(body)
        </main>
        <script>
        function pcScrollTo(name) {
          if (!name) return;
          var el = document.getElementById(name);
          if (!el) { var all = document.querySelectorAll('.sig b');
            for (var i = 0; i < all.length; i++) { if (all[i].textContent === name) { el = all[i].closest('.sig'); break; } } }
          if (el) { el.scrollIntoView({block: 'start'}); el.classList.remove('flash'); void el.offsetWidth; el.classList.add('flash'); }
        }
        var pcAnchor = \(anchor.map { "\"" + $0.replacingOccurrences(of: "\"", with: "") + "\"" } ?? "null");
        document.addEventListener('DOMContentLoaded', function () { pcScrollTo(pcAnchor); });
        window.addEventListener('load', function () { pcScrollTo(pcAnchor); });
        </script>
        </body></html>
        """
    }

    // MARK: Blocks

    static func convert(_ md: String, isCReference: Bool) -> String {
        let lines = md.components(separatedBy: "\n")
        var out = ""
        var i = 0
        var paragraph: [String] = []

        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            let text = paragraph.joined(separator: " ").trimmingCharacters(in: .whitespaces)
            paragraph.removeAll()
            guard !text.isEmpty else { return }
            if isCReference, let sig = signatureBlock(text) { out += sig; return }
            // Enumerator / parameter / member names stand alone as one-identifier paragraphs.
            if isCReference, plain(text).range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil {
                out += "<p class=\"ident\" id=\"\(escape(plain(text)))\"><code>\(escape(plain(text)))</code></p>\n"
                return
            }
            if text.hasPrefix("!["), !text.contains(" ") || text.components(separatedBy: "![").count > 1 && !text.replacingOccurrences(of: #"!\[[^\]]*\]\([^)]*\)"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces).contains(where: { $0.isLetter }) {
                var seen = Set<String>()
                let unique = text.components(separatedBy: " ").filter { seen.insert($0).inserted }.joined(separator: " ")
                out += "<div class=\"shots\">\(inline(unique))</div>\n"
                return
            }
            out += "<p>\(inline(text))</p>\n"
        }

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("```") {
                flushParagraph()
                let lang = trimmed.dropFirst(3).trimmingCharacters(in: .whitespaces).lowercased()
                var code: [String] = []
                i += 1
                while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") { code.append(lines[i]); i += 1 }
                i += 1
                out += codeBlock(code.joined(separator: "\n"), lang: lang)
                continue
            }
            if trimmed.isEmpty { flushParagraph(); i += 1; continue }

            if let level = headingLevel(trimmed) {
                flushParagraph()
                let text = String(trimmed.dropFirst(level)).trimmingCharacters(in: .whitespaces)
                let lvl = min(6, level + 1)   // page title is the h1
                out += "<h\(lvl) id=\"\(slug(plain(text)))\">\(inline(text))</h\(lvl)>\n"
                i += 1; continue
            }
            if trimmed.hasPrefix("|"), i + 1 < lines.count, lines[i + 1].contains("---") {
                flushParagraph()
                var rows: [String] = []
                while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("|") { rows.append(lines[i]); i += 1 }
                out += table(rows)
                continue
            }
            if trimmed.hasPrefix("> ") || trimmed == ">" {
                flushParagraph()
                var quote: [String] = []
                while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(">") {
                    quote.append(String(lines[i].trimmingCharacters(in: .whitespaces).dropFirst()).trimmingCharacters(in: .whitespaces))
                    i += 1
                }
                let text = quote.joined(separator: " ")
                let isWarning = text.lowercased().hasPrefix("**warning") || text.lowercased().hasPrefix("warning")
                out += "<aside class=\"\(isWarning ? "warning" : "note")\">\(inline(text))</aside>\n"
                continue
            }
            if isListItem(trimmed) {
                flushParagraph()
                let ordered = trimmed.first?.isNumber ?? false
                var items: [String] = []
                while i < lines.count {
                    let t = lines[i].trimmingCharacters(in: .whitespaces)
                    if isListItem(t) {
                        items.append(stripListMarker(t))
                    } else if !t.isEmpty, !items.isEmpty, lines[i].hasPrefix("  ") {
                        items[items.count - 1] += " " + t
                    } else { break }
                    i += 1
                }
                // Drop the website's platform tab switchers ("[SDK 3](javascript:void(0);)").
                items.removeAll { $0.contains("(javascript:") }
                guard !items.isEmpty else { continue }
                let tag = ordered ? "ol" : "ul"
                out += "<\(tag)>" + items.map { "<li>\(inline($0))</li>" }.joined() + "</\(tag)>\n"
                continue
            }
            paragraph.append(trimmed)
            i += 1
        }
        flushParagraph()
        return out
    }

    private static func headingLevel(_ s: String) -> Int? {
        var n = 0
        for c in s { if c == "#" { n += 1 } else { break } }
        guard n > 0, n <= 6, s.count > n, s[s.index(s.startIndex, offsetBy: n)] == " " else { return nil }
        return n
    }

    private static func isListItem(_ s: String) -> Bool {
        if s.hasPrefix("- ") || s.hasPrefix("* ") || s.hasPrefix("+ ") { return true }
        guard let dot = s.firstIndex(of: ".") else { return false }
        return !s[..<dot].isEmpty && s[..<dot].allSatisfy(\.isNumber) && s[s.index(after: dot)...].hasPrefix(" ")
    }

    private static func stripListMarker(_ s: String) -> String {
        if s.hasPrefix("- ") || s.hasPrefix("* ") || s.hasPrefix("+ ") { return String(s.dropFirst(2)) }
        if let dot = s.firstIndex(of: ".") { return String(s[s.index(after: dot)...]).trimmingCharacters(in: .whitespaces) }
        return s
    }

    private static func table(_ rows: [String]) -> String {
        func cells(_ r: String) -> [String] {
            var t = r.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("|") { t.removeFirst() }
            if t.hasSuffix("|") { t.removeLast() }
            return t.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
        }
        guard let header = rows.first else { return "" }
        var html = "<div class=\"table\"><table><thead><tr>" + cells(header).map { "<th>\(inline($0))</th>" }.joined() + "</tr></thead><tbody>"
        for r in rows.dropFirst(2) { html += "<tr>" + cells(r).map { "<td>\(inline($0))</td>" }.joined() + "</tr>" }
        return html + "</tbody></table></div>\n"
    }

    /// C reference pages list each declaration as its own paragraph; render those as signature cards.
    private static let declRegex = try! NSRegularExpression(
        pattern: #"^(?:enum|struct|union)\s+([A-Za-z_]\w*)\s*$|^(?:(?:static|const|struct|enum|unsigned|signed|inline)\s+)*[A-Za-z_][\w]*[\s\*]+\**\s*([A-Za-z_]\w*)\s*\(.*\)\s*;?$|^(?:typedef|#define)\s+.*?([A-Za-z_]\w*)(?:\s*\(.*\))?\s*(?:\S.*)?$"#)

    private static func signatureBlock(_ text: String) -> String? {
        let p = plain(text)
        guard p.count < 320, !p.hasSuffix("."), !p.contains(". ") else { return nil }
        let ns = p as NSString
        guard let m = declRegex.firstMatch(in: p, range: NSRange(location: 0, length: ns.length)) else { return nil }
        var name = ""
        for g in 1..<m.numberOfRanges where m.range(at: g).location != NSNotFound { name = ns.substring(with: m.range(at: g)); break }
        if p.hasPrefix("typedef") || p.hasPrefix("#define") {
            // the declared name is the identifier right after "#define", or the last one in a typedef
            if p.hasPrefix("#define"), let first = p.dropFirst(7).split(separator: " ").first { name = String(first.prefix { $0.isLetter || $0.isNumber || $0 == "_" }) }
        }
        return "<div class=\"sig\" id=\"\(escape(name))\"><code>\(inline(text, boldName: name))</code></div>\n"
    }

    // MARK: Inline

    static func inline(_ s: String, boldName: String? = nil) -> String {
        var out = ""
        var codeSpans: [String] = []
        // 1. pull out code spans so nothing inside them is interpreted
        var text = ""
        var idx = s.startIndex
        while idx < s.endIndex {
            if s[idx] == "`", let close = s[s.index(after: idx)...].firstIndex(of: "`") {
                codeSpans.append(String(s[s.index(after: idx)..<close]))
                text += "\u{1}\(codeSpans.count - 1)\u{2}"
                idx = s.index(after: close)
            } else {
                text.append(s[idx]); idx = s.index(after: idx)
            }
        }
        // 2. unescape markdown backslash escapes and HTML entities, then escape HTML
        text = decodeEntities(unescapeMarkdown(text))
        text = escape(text)
        // 3. images (shown as captions: images need the network), links, emphasis
        // Images load from the web when online and quietly disappear offline.
        text = replace(text, #"!\[([^\]]*)\]\(([^)\s]+)[^)]*\)"#) { m in "<img class=\"shot\" src=\"\(m[2])\" alt=\"\(m[1])\" onerror=\"this.remove()\">" }
        text = replace(text, #"\[([^\]]+)\]\(([^)\s]+)[^)]*\)"#) { m in "<a href=\"\(m[2])\">\(m[1])</a>" }
        text = replace(text, #"\*\*([^*]+)\*\*"#) { m in "<strong>\(m[1])</strong>" }
        text = replace(text, #"(?<![\w*])\*([^*\s][^*]*)\*(?![\w*])"#) { m in "<em>\(m[1])</em>" }
        if let boldName, !boldName.isEmpty {
            text = replace(text, "(?<![\\w>/])\(NSRegularExpression.escapedPattern(for: boldName))(?=\\s*\\(|\\s*$|\\s)") { m in "<b>\(m[0])</b>" }
        }
        // 4. restore code spans
        out = replace(text, "\u{1}(\\d+)\u{2}") { m in "<code>\(escape(unescapeMarkdown(codeSpans[Int(m[1])!])))</code>" }
        return out
    }

    private static func decodeEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        return s.replacingOccurrences(of: "&nbsp;", with: "\u{a0}").replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'").replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">").replacingOccurrences(of: "&amp;", with: "&")
    }

    private static func unescapeMarkdown(_ s: String) -> String {
        var out = ""
        var it = s.makeIterator()
        while let c = it.next() {
            if c == "\\", let n = it.next() {
                if "\\`*_{}[]()#+-.!<>|".contains(n) { out.append(n) } else { out.append(c); out.append(n) }
            } else { out.append(c) }
        }
        return out
    }

    private static func replace(_ s: String, _ pattern: String, _ f: ([String]) -> String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return s }
        let ns = s as NSString
        var out = ""
        var last = 0
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            let groups = (0..<m.numberOfRanges).map { m.range(at: $0).location == NSNotFound ? "" : ns.substring(with: m.range(at: $0)) }
            out += f(groups)
            last = NSMaxRange(m.range)
        }
        return out + ns.substring(from: last)
    }

    static func plain(_ s: String) -> String {
        var t = unescapeMarkdown(s)
        t = replace(t, #"\[([^\]]+)\]\([^)]*\)"#) { $0[1] }
        return t.replacingOccurrences(of: "`", with: "").replacingOccurrences(of: "**", with: "")
    }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func slug(_ s: String) -> String {
        s.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }.reduce(into: "") { r, c in
            if c != "-" || r.last != "-" { r.append(c) }
        }.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    // MARK: Code

    private static func codeBlock(_ code: String, lang: String) -> String {
        let language: Language = ["js", "javascript", "json"].contains(lang) ? (lang == "json" ? .json : .javascript)
            : (["", "c", "h", "cpp"].contains(lang) ? .c : .plain)
        guard language != .plain else { return "<pre><code>\(escape(code))</code></pre>\n" }
        let tokens = SyntaxHighlighter(language: language).tokens(in: code)
        let ns = code as NSString
        var html = ""
        var pos = 0
        for (r, kind) in tokens.sorted(by: { $0.0.location < $1.0.location }) where r.location >= pos {
            html += escape(ns.substring(with: NSRange(location: pos, length: r.location - pos)))
            html += "<span class=\"t-\(kind)\">\(escape(ns.substring(with: r)))</span>"
            pos = NSMaxRange(r)
        }
        html += escape(ns.substring(from: pos))
        return "<pre><code>\(html)</code></pre>\n"
    }

    private static func hex(_ c: NSColor) -> String {
        let s = c.usingColorSpace(.sRGB) ?? c
        return String(format: "#%02X%02X%02X", Int(s.redComponent * 255), Int(s.greenComponent * 255), Int(s.blueComponent * 255))
    }

    private static func tokenCSS(_ t: EditorTheme) -> String {
        let hl = SyntaxHighlighter(language: .c)
        let kinds: [TokenKind] = [.comment, .docComment, .string, .character, .number, .keyword, .preprocessor, .url,
                                  .projectType, .projectFunction, .otherType, .otherFunction, .otherConstant, .macro, .attribute]
        return kinds.map { ".t-\($0) { color: \(hex(hl.color($0, t)))\($0 == .keyword ? "; font-weight: 600" : "") }" }.joined(separator: "\n")
    }

    static var css: String { """
    :root { color-scheme: light dark; --bg: #FFFFFF; --text: #1D1D1F; --secondary: #6E6E73; --rule: rgba(0,0,0,.1);
            --code-bg: #F5F5F7; --sig-bg: #F5F5F7; --link: #0066CC; --note: rgba(0,113,227,.08); --warn: rgba(255,159,10,.12); }
    @media (prefers-color-scheme: dark) {
      :root { --bg: #1E1E20; --text: #F5F5F7; --secondary: #98989D; --rule: rgba(255,255,255,.12);
              --code-bg: #292A30; --sig-bg: #26272C; --link: #2997FF; --note: rgba(41,151,255,.12); --warn: rgba(255,159,10,.14); }
    }
    html { background: var(--bg); }
    body { margin: 0; font: 15px/1.6 -apple-system, "SF Pro Text", sans-serif; color: var(--text); -webkit-font-smoothing: antialiased; }
    main { max-width: 760px; margin: 0 auto; padding: 34px 44px 80px; }
    .crumbs { font-size: 12px; color: var(--secondary); letter-spacing: .01em; margin-bottom: 6px; }
    .crumbs .sep { opacity: .6; padding: 0 2px; }
    h1.title { font: 700 34px/1.15 -apple-system, "SF Pro Display", sans-serif; letter-spacing: -.02em; margin: 0 0 22px; }
    h2 { font: 650 24px/1.25 -apple-system, "SF Pro Display", sans-serif; letter-spacing: -.01em; margin: 38px 0 12px; padding-top: 18px; border-top: 1px solid var(--rule); }
    h3 { font: 600 19px/1.3 -apple-system, "SF Pro Display", sans-serif; margin: 28px 0 8px; }
    h4, h5, h6 { font: 600 14px/1.4 -apple-system, sans-serif; margin: 18px 0 6px; color: var(--secondary); text-transform: uppercase; letter-spacing: .04em; }
    p { margin: 0 0 14px; }
    a { color: var(--link); text-decoration: none; } a:hover { text-decoration: underline; }
    code { font: 13px/1.5 "SF Mono", ui-monospace, Menlo, monospace; background: var(--code-bg); padding: 1px 5px; border-radius: 5px; }
    pre { background: var(--code-bg); border-radius: 12px; padding: 16px 18px; overflow-x: auto; margin: 0 0 18px; }
    pre code { background: none; padding: 0; font-size: 12.5px; line-height: 1.55; }
    .sig { background: var(--sig-bg); border-radius: 10px; padding: 12px 16px; margin: 26px 0 10px; border: 1px solid var(--rule); scroll-margin-top: 20px; }
    .sig code { background: none; padding: 0; font-size: 13px; white-space: pre-wrap; }
    .sig b { font-weight: 700; }
    .sig.flash { animation: flash 1.6s ease-out; }
    @keyframes flash { 0% { box-shadow: 0 0 0 3px var(--link); } 100% { box-shadow: 0 0 0 0 transparent; } }
    p.ident { margin: 14px 0 2px; scroll-margin-top: 20px; }
    p.ident code { font-weight: 600; font-size: 13px; }
    ul, ol { padding-left: 22px; margin: 0 0 14px; } li { margin: 4px 0; }
    aside { border-radius: 10px; padding: 12px 16px; margin: 0 0 16px; background: var(--note); }
    aside.warning { background: var(--warn); }
    .table { overflow-x: auto; margin: 0 0 18px; }
    table { border-collapse: collapse; font-size: 13.5px; width: 100%; }
    th, td { text-align: left; padding: 7px 10px; border-bottom: 1px solid var(--rule); vertical-align: top; }
    th { font-weight: 600; color: var(--secondary); font-size: 12px; text-transform: uppercase; letter-spacing: .03em; }
    .shots { display: flex; gap: 14px; flex-wrap: wrap; align-items: flex-end; margin: 4px 0 20px; }
    img.shot { height: 150px; width: auto; border-radius: 6px; }
    p img.shot { max-width: 100%; }
    .img { display: inline-block; font-size: 12px; color: var(--secondary); border: 1px dashed var(--rule); border-radius: 6px; padding: 2px 8px; }
    \(tokenCSS(.light))
    @media (prefers-color-scheme: dark) { \(tokenCSS(.dark)) }
    """ }
}
