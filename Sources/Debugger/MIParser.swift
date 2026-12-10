import Foundation

/// A value in GDB/MI output: a C string, a tuple `{a=..}` or a list `[..]`.
indirect enum MIValue: CustomStringConvertible {
    case string(String)
    case tuple([(String, MIValue)])
    case list([MIValue])

    subscript(key: String) -> MIValue? {
        if case .tuple(let pairs) = self { return pairs.first { $0.0 == key }?.1 }
        return nil
    }
    var string: String? { if case .string(let s) = self { return s }; return nil }
    var int: Int? { string.flatMap { Int($0) } }
    var list: [MIValue] {
        switch self {
        case .list(let l): return l
        case .tuple(let pairs): return pairs.map(\.1)   // a "list" written as {frame=..,frame=..}
        case .string: return []
        }
    }
    var description: String {
        switch self {
        case .string(let s): return "\"\(s)\""
        case .tuple(let p): return "{" + p.map { "\($0.0)=\($0.1)" }.joined(separator: ",") + "}"
        case .list(let l): return "[" + l.map(\.description).joined(separator: ",") + "]"
        }
    }
}

struct MIRecord {
    enum Kind: Character {
        case result = "^", exec = "*", status = "+", notify = "=", console = "~", target = "@", log = "&"
    }
    var token: Int?
    var kind: Kind
    var className: String       // "done", "stopped", "running", "error"...
    var results: MIValue        // tuple of the record's results
    var text: String = ""       // stream records

    subscript(key: String) -> MIValue? { results[key] }
}

enum MIParser {
    static func parse(_ line: String) -> MIRecord? {
        var chars = Array(line.utf8)
        if chars.last == 13 { chars.removeLast() }   // \r
        var i = 0
        var token: Int?
        var digits = 0
        while i < chars.count, chars[i] >= 48, chars[i] <= 57 { digits = digits * 10 + Int(chars[i] - 48); i += 1 }
        if i > 0 { token = digits }
        guard i < chars.count, let kind = MIRecord.Kind(rawValue: Character(UnicodeScalar(chars[i]))) else { return nil }
        i += 1
        switch kind {
        case .console, .target, .log:
            let text = parseCString(chars, &i) ?? ""
            return MIRecord(token: token, kind: kind, className: "", results: .tuple([]), text: text)
        default:
            let start = i
            while i < chars.count, chars[i] != 44 { i += 1 }    // ','
            let cls = String(decoding: chars[start..<i], as: UTF8.self)
            var pairs: [(String, MIValue)] = []
            while i < chars.count, chars[i] == 44 {
                i += 1
                guard let (k, v) = parseResult(chars, &i) else { break }
                pairs.append((k, v))
            }
            return MIRecord(token: token, kind: kind, className: cls, results: .tuple(pairs))
        }
    }

    private static func parseResult(_ c: [UInt8], _ i: inout Int) -> (String, MIValue)? {
        let start = i
        while i < c.count, c[i] != 61 { i += 1 }   // '='
        guard i < c.count else { return nil }
        let key = String(decoding: c[start..<i], as: UTF8.self)
        i += 1
        guard let v = parseValue(c, &i) else { return nil }
        return (key, v)
    }

    private static func parseValue(_ c: [UInt8], _ i: inout Int) -> MIValue? {
        guard i < c.count else { return nil }
        switch c[i] {
        case 34: return parseCString(c, &i).map { .string($0) }   // "
        case 123:                                                // {
            i += 1
            var pairs: [(String, MIValue)] = []
            while i < c.count, c[i] != 125 {
                if c[i] == 44 { i += 1; continue }
                guard let p = parseResult(c, &i) else { return nil }
                pairs.append(p)
            }
            i += 1
            return .tuple(pairs)
        case 91:                                                 // [
            i += 1
            var items: [MIValue] = []
            while i < c.count, c[i] != 93 {
                if c[i] == 44 { i += 1; continue }
                if c[i] == 34 || c[i] == 123 || c[i] == 91 {
                    guard let v = parseValue(c, &i) else { return nil }
                    items.append(v)
                } else {
                    guard let (_, v) = parseResult(c, &i) else { return nil }
                    items.append(v)
                }
            }
            i += 1
            return .list(items)
        default:
            return nil
        }
    }

    private static func parseCString(_ c: [UInt8], _ i: inout Int) -> String? {
        guard i < c.count, c[i] == 34 else { return nil }
        i += 1
        var bytes: [UInt8] = []
        while i < c.count, c[i] != 34 {
            if c[i] == 92, i + 1 < c.count {   // backslash
                i += 1
                switch c[i] {
                case 110: bytes.append(10)
                case 116: bytes.append(9)
                case 114: bytes.append(13)
                case 34: bytes.append(34)
                case 92: bytes.append(92)
                case 48...55:  // octal \ooo
                    var v = 0, n = 0
                    while n < 3, i < c.count, c[i] >= 48, c[i] <= 55 { v = v * 8 + Int(c[i] - 48); i += 1; n += 1 }
                    bytes.append(UInt8(v & 0xFF))
                    continue
                default: bytes.append(c[i])
                }
                i += 1
            } else {
                bytes.append(c[i]); i += 1
            }
        }
        i += 1
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Quotes a string for use as an MI command argument.
    static func quote(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}
