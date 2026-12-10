import Foundation

struct Diagnostic: Identifiable, Hashable {
    enum Severity: Int, Comparable {
        case error = 1, warning = 2, note = 3
        static func < (a: Severity, b: Severity) -> Bool { a.rawValue < b.rawValue }
    }
    enum Source { case build, live }

    let id = UUID()
    var file: URL
    var line: Int        // 1-based
    var column: Int      // 1-based
    var severity: Severity
    var message: String
    var source: Source
}

enum BuildOutputParser {
    // gcc: ../src/c/main.c:12:5: error: message
    private static let gccRegex = try! NSRegularExpression(
        pattern: #"^(.+?):(\d+):(?:(\d+):)?\s*(fatal error|error|warning|note):\s*(.*)$"#)
    // Moddable xsc / mcrun: /path/main.js(12): error: message
    private static let xsRegex = try! NSRegularExpression(
        pattern: #"^(.+?)\((\d+)\):\s*(error|warning):\s*(.*)$"#)

    static func parse(_ line: String, projectRoot: URL) -> Diagnostic? {
        let ns = line as NSString
        let range = NSRange(location: 0, length: ns.length)
        if let m = gccRegex.firstMatch(in: line, range: range) {
            let path = ns.substring(with: m.range(at: 1))
            let lineNo = Int(ns.substring(with: m.range(at: 2))) ?? 1
            let col = m.range(at: 3).location != NSNotFound ? Int(ns.substring(with: m.range(at: 3))) ?? 1 : 1
            let kind = ns.substring(with: m.range(at: 4))
            let msg = ns.substring(with: m.range(at: 5))
            return Diagnostic(file: resolve(path, projectRoot: projectRoot), line: lineNo, column: col,
                              severity: kind.contains("error") ? .error : (kind == "warning" ? .warning : .note),
                              message: msg, source: .build)
        }
        if let m = xsRegex.firstMatch(in: line, range: range) {
            let path = ns.substring(with: m.range(at: 1))
            let lineNo = Int(ns.substring(with: m.range(at: 2))) ?? 1
            let kind = ns.substring(with: m.range(at: 3))
            return Diagnostic(file: resolve(path, projectRoot: projectRoot), line: lineNo, column: 1,
                              severity: kind == "error" ? .error : .warning,
                              message: ns.substring(with: m.range(at: 4)), source: .build)
        }
        return nil
    }

    /// gcc runs inside build/, so paths look like ../src/c/main.c.
    static func resolve(_ path: String, projectRoot: URL) -> URL {
        if path.hasPrefix("/") { return URL(fileURLWithPath: path).standardizedFileURL }
        let fromBuild = projectRoot.appendingPathComponent("build").appendingPathComponent(path).standardizedFileURL
        if FileManager.default.fileExists(atPath: fromBuild.path) { return fromBuild }
        return projectRoot.appendingPathComponent(path).standardizedFileURL
    }
}
