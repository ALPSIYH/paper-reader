import Foundation
import SQLite3

// Paper Library 这一组用的底层工具：照 Python 行为的 JSON 值、字符串操作、正则、只读的 SQLite。
// Python 的 json、str、re 和 Foundation 的对应物在边角上不一样，这里把用到的那些逐个照 Python 写。

// MARK: - JSON 值（照 Python 的 json.loads：整数和小数分开、对象保留键的顺序、重复的键后面的值盖掉前面的）
indirect enum PLJSON {
    case null, bool(Bool), int(Int64), big(String), float(Double), str(String), arr([PLJSON]), obj(PLJSONObj)

    var isDict: Bool { if case .obj = self { return true }; return false }
    var isList: Bool { if case .arr = self { return true }; return false }
    var string: String? { if case .str(let s) = self { return s }; return nil }
    var array: [PLJSON]? { if case .arr(let a) = self { return a }; return nil }
    var object: PLJSONObj? { if case .obj(let o) = self { return o }; return nil }
    var isNull: Bool { if case .null = self { return true }; return false }
    // dict.get(key)：不是对象、没有这个键都回 .null
    subscript(_ key: String) -> PLJSON { object?.map[key] ?? .null }
    func has(_ key: String) -> Bool { object?.map[key] != nil }
    // Python 的真假值
    var truthy: Bool {
        switch self {
        case .null: return false
        case .bool(let b): return b
        case .int(let i): return i != 0
        case .big: return true
        case .float(let d): return d != 0
        case .str(let s): return !s.isEmpty
        case .arr(let a): return !a.isEmpty
        case .obj(let o): return !o.keys.isEmpty
        }
    }
    // isinstance(v, (int, float)) and not isinstance(v, bool) 时的 str(v)
    var numberText: String? {
        switch self {
        case .int(let i): return String(i)
        case .big(let s): return s
        case .float(let d): return PLPy.floatRepr(d)
        default: return nil
        }
    }
    // str(v)
    var pyStr: String {
        switch self {
        case .str(let s): return s
        default: return pyRepr
        }
    }
    var pyRepr: String {
        switch self {
        case .null: return "None"
        case .bool(let b): return b ? "True" : "False"
        case .int(let i): return String(i)
        case .big(let s): return s
        case .float(let d): return PLPy.floatRepr(d)
        case .str(let s): return PLPy.strRepr(s)
        case .arr(let a): return "[" + a.map { $0.pyRepr }.joined(separator: ", ") + "]"
        case .obj(let o): return "{" + o.keys.map { PLPy.strRepr($0) + ": " + (o.map[$0] ?? .null).pyRepr }.joined(separator: ", ") + "}"
        }
    }
    // 交给 JSONSerialization 的值
    var any: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let b): return b
        case .int(let i): return NSNumber(value: i)
        case .big(let s): return NSDecimalNumber(string: s)
        case .float(let d): return d
        case .str(let s): return s
        case .arr(let a): return a.map { $0.any }
        case .obj(let o): return o.map.mapValues { $0.any }
        }
    }
}

struct PLJSONObj {
    var keys: [String] = []
    var map: [String: PLJSON] = [:]
    mutating func set(_ k: String, _ v: PLJSON) { if map[k] == nil { keys.append(k) }; map[k] = v }
    var values: [PLJSON] { keys.map { map[$0] ?? .null } }
}

struct PLJSONParser {
    struct Bad: Error {}
    private let s: [UInt8]
    private var i = 0
    private init(_ bytes: [UInt8]) { s = bytes }

    // json.loads(text)：出错回 nil（Python 是 ValueError）。开头的 BOM 也是错
    static func parse(_ text: String) -> PLJSON? {
        var p = PLJSONParser(Array(text.utf8))
        do {
            p.ws()
            let v = try p.value()
            p.ws()
            guard p.i == p.s.count else { return nil }
            return v
        } catch { return nil }
    }
    private mutating func ws() { while i < s.count, s[i] == 0x20 || s[i] == 0x09 || s[i] == 0x0A || s[i] == 0x0D { i += 1 } }
    private func starts(_ lit: String) -> Bool {
        let b = Array(lit.utf8)
        return i + b.count <= s.count && Array(s[i..<i + b.count]) == b
    }
    private mutating func value() throws -> PLJSON {
        guard i < s.count else { throw Bad() }
        switch s[i] {
        case UInt8(ascii: "\""): return .str(try string())
        case UInt8(ascii: "{"):
            i += 1
            var o = PLJSONObj()
            ws()
            if i < s.count, s[i] == UInt8(ascii: "}") { i += 1; return .obj(o) }
            while true {
                ws()
                guard i < s.count, s[i] == UInt8(ascii: "\"") else { throw Bad() }
                let k = try string()
                ws()
                guard i < s.count, s[i] == UInt8(ascii: ":") else { throw Bad() }
                i += 1
                ws()
                o.set(k, try value())
                ws()
                guard i < s.count else { throw Bad() }
                if s[i] == UInt8(ascii: "}") { i += 1; return .obj(o) }
                guard s[i] == UInt8(ascii: ",") else { throw Bad() }
                i += 1
            }
        case UInt8(ascii: "["):
            i += 1
            var a: [PLJSON] = []
            ws()
            if i < s.count, s[i] == UInt8(ascii: "]") { i += 1; return .arr(a) }
            while true {
                ws()
                a.append(try value())
                ws()
                guard i < s.count else { throw Bad() }
                if s[i] == UInt8(ascii: "]") { i += 1; return .arr(a) }
                guard s[i] == UInt8(ascii: ",") else { throw Bad() }
                i += 1
            }
        default:
            if starts("null") { i += 4; return .null }
            if starts("true") { i += 4; return .bool(true) }
            if starts("false") { i += 5; return .bool(false) }
            if starts("NaN") { i += 3; return .float(.nan) }
            if starts("Infinity") { i += 8; return .float(.infinity) }
            if starts("-Infinity") { i += 9; return .float(-.infinity) }
            return try number()
        }
    }
    private mutating func number() throws -> PLJSON {
        let start = i
        func digit(_ k: Int) -> Bool { k < s.count && s[k] >= 0x30 && s[k] <= 0x39 }
        if i < s.count, s[i] == UInt8(ascii: "-") { i += 1 }
        guard digit(i) else { throw Bad() }
        if s[i] == 0x30 { i += 1 } else { while digit(i) { i += 1 } }
        var isFloat = false
        if i < s.count, s[i] == UInt8(ascii: "."), digit(i + 1) { isFloat = true; i += 1; while digit(i) { i += 1 } }
        if i < s.count, s[i] == UInt8(ascii: "e") || s[i] == UInt8(ascii: "E") {
            var k = i + 1
            if k < s.count, s[k] == UInt8(ascii: "+") || s[k] == UInt8(ascii: "-") { k += 1 }
            if digit(k) { isFloat = true; i = k; while digit(i) { i += 1 } }
        }
        let text = String(decoding: s[start..<i], as: UTF8.self)
        if isFloat { return .float(Double(text) ?? 0) }
        if let v = Int64(text) { return .int(v) }
        return .big(text)
    }
    private mutating func hex4() throws -> UInt32 {
        guard i + 4 <= s.count, let v = UInt32(String(decoding: s[i..<i + 4], as: UTF8.self), radix: 16), !s[i..<i + 4].contains(where: { $0 == UInt8(ascii: "+") || $0 == UInt8(ascii: "-") }) else { throw Bad() }
        i += 4
        return v
    }
    private mutating func string() throws -> String {
        i += 1
        var out: [UInt8] = []
        while true {
            guard i < s.count else { throw Bad() }
            let c = s[i]
            if c == UInt8(ascii: "\"") { i += 1; break }
            if c < 0x20 { throw Bad() }
            if c != UInt8(ascii: "\\") { out.append(c); i += 1; continue }
            i += 1
            guard i < s.count else { throw Bad() }
            let e = s[i]
            i += 1
            switch e {
            case UInt8(ascii: "\""): out.append(0x22)
            case UInt8(ascii: "\\"): out.append(0x5C)
            case UInt8(ascii: "/"): out.append(0x2F)
            case UInt8(ascii: "b"): out.append(0x08)
            case UInt8(ascii: "f"): out.append(0x0C)
            case UInt8(ascii: "n"): out.append(0x0A)
            case UInt8(ascii: "r"): out.append(0x0D)
            case UInt8(ascii: "t"): out.append(0x09)
            case UInt8(ascii: "u"):
                var u = try hex4()
                if u >= 0xD800, u <= 0xDBFF, i + 6 <= s.count, s[i] == UInt8(ascii: "\\"), s[i + 1] == UInt8(ascii: "u") {
                    let save = i
                    i += 2
                    let lo = try hex4()
                    if lo >= 0xDC00, lo <= 0xDFFF { u = 0x10000 + ((u - 0xD800) << 10) + (lo - 0xDC00) } else { i = save }
                }
                // 落单的代理码位 Python 照留，Swift 的字符串放不下：换成 U+FFFD
                let sc = Unicode.Scalar(u) ?? "\u{FFFD}"
                out.append(contentsOf: Array(String(sc).utf8))
            default: throw Bad()
            }
        }
        return String(decoding: out, as: UTF8.self)
    }
}

// MARK: - Python 的字符串行为
enum PLPy {
    // str.isspace() 为真的码位（也是 re 的 \s）
    static func isSpace(_ u: Unicode.Scalar) -> Bool {
        switch u.value {
        case 0x09...0x0D, 0x1C...0x1F, 0x20, 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000: return true
        default: return false
        }
    }
    static func str(_ u: [Unicode.Scalar]) -> String { var v = String.UnicodeScalarView(); v.append(contentsOf: u); return String(v) }
    static func str(_ u: ArraySlice<Unicode.Scalar>) -> String { var v = String.UnicodeScalarView(); v.append(contentsOf: u); return String(v) }
    static func strip(_ s: String) -> String { strip(s) { isSpace($0) } }
    static func strip(_ s: String, chars: String) -> String { let set = Set(chars.unicodeScalars); return strip(s) { set.contains($0) } }
    static func strip(_ s: String, left: Bool = true, right: Bool = true, _ drop: (Unicode.Scalar) -> Bool) -> String {
        let u = Array(s.unicodeScalars)
        var a = 0, b = u.count
        if left { while a < b, drop(u[a]) { a += 1 } }
        if right { while b > a, drop(u[b - 1]) { b -= 1 } }
        return a == 0 && b == u.count ? s : str(u[a..<b])
    }
    static func lstrip(_ s: String) -> String { strip(s, right: false) { isSpace($0) } }
    static func rstrip(_ s: String) -> String { strip(s, left: false) { isSpace($0) } }
    static func isBlank(_ s: String) -> Bool { s.unicodeScalars.allSatisfy { isSpace($0) } }
    // str.split()：按空白分，不留空的
    static func words(_ s: String) -> [String] {
        var out: [String] = [], cur = String.UnicodeScalarView()
        for u in s.unicodeScalars {
            if isSpace(u) { if !cur.isEmpty { out.append(String(cur)); cur = String.UnicodeScalarView() } } else { cur.append(u) }
        }
        if !cur.isEmpty { out.append(String(cur)) }
        return out
    }
    // " ".join(s.split())
    static func squeeze(_ s: String) -> String { words(s).joined(separator: " ") }
    // re.sub(r"\s+", "", s)
    static func noSpace(_ s: String) -> String { var v = String.UnicodeScalarView(); for u in s.unicodeScalars where !isSpace(u) { v.append(u) }; return String(v) }
    // re.sub(r"\s+", " ", s)
    static func oneSpace(_ s: String) -> String {
        var v = String.UnicodeScalarView(), inSpace = false
        for u in s.unicodeScalars {
            if isSpace(u) { if !inSpace { v.append(" "); inSpace = true } } else { v.append(u); inSpace = false }
        }
        return String(v)
    }
    static func len(_ s: String) -> Int { s.unicodeScalars.count }
    // s[:n]
    static func prefix(_ s: String, _ n: Int) -> String {
        let u = s.unicodeScalars
        guard u.count > n else { return s }
        return String(String.UnicodeScalarView(u.prefix(n)))
    }
    // 按码位比大小（Python 的 str 比较）
    static func less(_ a: String, _ b: String) -> Bool { a.unicodeScalars.lexicographicallyPrecedes(b.unicodeScalars) }
    static func cmp(_ a: String, _ b: String) -> Int { a == b && a.unicodeScalars.elementsEqual(b.unicodeScalars) ? 0 : (less(a, b) ? -1 : 1) }
    // 码位完全相同（Swift 的 == 把规范等价的也算相同）
    static func same(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }
    static func contains(_ hay: String, _ needle: String) -> Bool { needle.isEmpty || (hay as NSString).range(of: needle, options: .literal).location != NSNotFound }
    static func hasPrefix(_ s: String, _ p: String) -> Bool { s.utf8.starts(with: p.utf8) }
    static func hasSuffix(_ s: String, _ p: String) -> Bool { s.utf8.reversed().starts(with: p.utf8.reversed()) }
    static func lower(_ s: String) -> String { s.lowercased() }
    // str.split(sep)
    static func split(_ s: String, _ sep: String) -> [String] { s.components(separatedBy: sep) }
    // str.splitlines()
    static func splitLines(_ s: String) -> [String] {
        var out: [String] = [], cur = String.UnicodeScalarView()
        let u = Array(s.unicodeScalars)
        var i = 0
        while i < u.count {
            let c = u[i].value
            if c == 0x0D { out.append(String(cur)); cur = String.UnicodeScalarView(); if i + 1 < u.count, u[i + 1].value == 0x0A { i += 1 } }
            else if c == 0x0A || c == 0x0B || c == 0x0C || (c >= 0x1C && c <= 0x1E) || c == 0x85 || c == 0x2028 || c == 0x2029 { out.append(String(cur)); cur = String.UnicodeScalarView() }
            else { cur.append(u[i]) }
            i += 1
        }
        if !cur.isEmpty { out.append(String(cur)) }
        return out
    }
    // 文本模式读文件时的换行统一（\r\n、\r → \n）
    static func universalNewlines(_ s: String) -> String { s.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n") }
    static func isCJK(_ u: Unicode.Scalar) -> Bool { (u.value >= 0x3400 && u.value <= 0x9FFF) || (u.value >= 0xF900 && u.value <= 0xFAFF) }   // CJK_RE
    static func hasCJK(_ s: String) -> Bool { s.unicodeScalars.contains { isCJK($0) } }
    static func isAsciiLetter(_ u: Unicode.Scalar) -> Bool { (u.value >= 0x41 && u.value <= 0x5A) || (u.value >= 0x61 && u.value <= 0x7A) }
    static func isAsciiDigit(_ u: Unicode.Scalar) -> Bool { u.value >= 0x30 && u.value <= 0x39 }
    static func isDecimal(_ u: Unicode.Scalar) -> Bool { u.properties.generalCategory == .decimalNumber }
    static func digitValue(_ u: Unicode.Scalar) -> Int? { isDecimal(u) ? u.properties.numericValue.map { Int($0) } : nil }

    // int(text)：前后可以有空白、正负号、数字之间的单个下划线；不是整数回 nil（Python 是 ValueError）。太大的收在 Int 的范围里
    static func int(_ text: String) -> Int? {
        var u = Array(strip(text).unicodeScalars)
        var neg = false
        if let f = u.first, f == "+" || f == "-" { neg = f == "-"; u.removeFirst() }
        guard !u.isEmpty else { return nil }
        var v = 0, lastUnderscore = true, over = false
        for c in u {
            if c == "_" { if lastUnderscore { return nil }; lastUnderscore = true; continue }
            guard let d = digitValue(c) else { return nil }
            lastUnderscore = false
            if v > (Int.max - d) / 10 { over = true } else { v = v * 10 + d }
        }
        if lastUnderscore { return nil }
        if over { v = Int.max / 2 }
        return neg ? -v : v
    }
    // (1[5-9]\d{2}|20\d{2}) 的第一个匹配
    static func yearMatch(_ s: String) -> String? {
        let u = Array(s.unicodeScalars)
        guard u.count >= 4 else { return nil }
        for i in 0...(u.count - 4) where isDecimal(u[i + 2]) && isDecimal(u[i + 3]) {
            if (u[i] == "1" && u[i + 1].value >= 0x35 && u[i + 1].value <= 0x39) || (u[i] == "2" && u[i + 1] == "0") { return str(u[i..<i + 4]) }
        }
        return nil
    }
    static func yearInt(_ s: String) -> Int {
        guard let m = yearMatch(s) else { return 0 }
        return m.unicodeScalars.reduce(0) { $0 * 10 + (digitValue($1) ?? 0) }
    }
    // repr(float)
    static func floatRepr(_ d: Double) -> String {
        if d.isNaN { return "nan" }
        if d.isInfinite { return d < 0 ? "-inf" : "inf" }
        if d == 0 { return d.sign == .minus ? "-0.0" : "0.0" }
        // Swift 的 description 也是最短的可还原写法：拿它的数字和指数，照 Python 的规则重新排
        var t = "\(abs(d))".lowercased()
        var exp = 0
        if let e = t.firstIndex(of: "e") { exp = Int(t[t.index(after: e)...]) ?? 0; t = String(t[..<e]) }
        var intPart = t, frac = ""
        if let dot = t.firstIndex(of: ".") { intPart = String(t[..<dot]); frac = String(t[t.index(after: dot)...]) }
        var digits = intPart + frac
        var point = intPart.count + exp                 // 小数点在 digits 里的位置
        let lead = digits.prefix { $0 == "0" }.count
        digits.removeFirst(lead); point -= lead
        while digits.count > 1, digits.last == "0" { digits.removeLast() }
        let e10 = point - 1
        let sign = d < 0 ? "-" : ""
        if e10 < -4 || e10 >= 16 {
            let m = digits.count > 1 ? String(digits.prefix(1)) + "." + digits.dropFirst() : digits
            return sign + m + "e" + (e10 < 0 ? "-" : "+") + (abs(e10) < 10 ? "0" : "") + String(abs(e10))
        }
        if point <= 0 { return sign + "0." + String(repeating: "0", count: -point) + digits }
        if point >= digits.count { return sign + digits + String(repeating: "0", count: point - digits.count) + ".0" }
        return sign + digits.prefix(point) + "." + digits.dropFirst(point)
    }
    // repr(str)（够用的版本：引号的选法、反斜线、常见的控制字符）
    static func strRepr(_ s: String) -> String {
        let q: Character = s.contains("'") && !s.contains("\"") ? "\"" : "'"
        var out = String(q)
        for u in s.unicodeScalars {
            switch u {
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if Character(u) == q { out += "\\" + String(q) }
                else if u.value < 0x20 || u.value == 0x7F { out += String(format: "\\x%02x", u.value) }
                else { out.unicodeScalars.append(u) }
            }
        }
        return out + String(q)
    }
    // json.dumps(str, ensure_ascii=False)
    static func jsonString(_ s: String) -> String {
        var out = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if u.value < 0x20 { out += String(format: "\\u%04x", u.value) } else { out.unicodeScalars.append(u) }
            }
        }
        return out + "\""
    }
    // 稳定排序（Python 的 sorted／list.sort）
    static func sorted<T>(_ a: [T], _ less: (T, T) -> Bool) -> [T] {
        a.enumerated().sorted { less($0.element, $1.element) || (!less($1.element, $0.element) && $0.offset < $1.offset) }.map { $0.element }
    }
}

// MARK: - 正则（写法照 Python；\s 换成 Python 的空白集合；只有 \n 算换行）
final class PLRe: @unchecked Sendable {
    static let ws = "\\t\\n\\x0B\\f\\r\\x1C-\\x1F\\x20\\x85\\xA0\\u1680\\u2000-\\u200A\\u2028\\u2029\\u202F\\u205F\\u3000"
    let re: NSRegularExpression
    init(_ pattern: String, i: Bool = false, m: Bool = false, s: Bool = false) {
        var out = "", inClass = false
        let c = Array(pattern)
        var k = 0
        while k < c.count {
            let ch = c[k]
            if ch == "\\", k + 1 < c.count {
                let n = c[k + 1]
                if n == "s" { out += inClass ? Self.ws : "[" + Self.ws + "]" }
                else if n == "S" { out += inClass ? "\\S" : "[^" + Self.ws + "]" }
                else { out += "\\" + String(n) }
                k += 2
                continue
            }
            if ch == "[", !inClass {
                // [\s\S]：什么都算
                if k + 5 < c.count, String(c[k...k + 5]) == "[\\s\\S]" { out += "[\\s\\S]"; k += 6; continue }
                inClass = true; out.append(ch); k += 1
                if k < c.count, c[k] == "^" { out.append("^"); k += 1 }
                if k < c.count, c[k] == "]" { out += "\\]"; k += 1 }
                continue
            }
            if ch == "]", inClass { inClass = false }
            out.append(ch); k += 1
        }
        var opt: NSRegularExpression.Options = [.useUnixLineSeparators]
        if i { opt.insert(.caseInsensitive) }
        if m { opt.insert(.anchorsMatchLines) }
        if s { opt.insert(.dotMatchesLineSeparators) }
        re = try! NSRegularExpression(pattern: out, options: opt)
    }
    struct Match {
        let result: NSTextCheckingResult, source: NSString
        func group(_ n: Int) -> String? { let r = result.range(at: n); return r.location == NSNotFound ? nil : source.substring(with: r) }
        var end: Int { result.range.location + result.range.length }
        var start: Int { result.range.location }
    }
    // re.search
    func search(_ s: String) -> Match? {
        let ns = s as NSString
        return re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)).map { Match(result: $0, source: ns) }
    }
    // re.match：从开头
    func match(_ s: String) -> Match? {
        let ns = s as NSString
        return re.firstMatch(in: s, options: .anchored, range: NSRange(location: 0, length: ns.length)).map { Match(result: $0, source: ns) }
    }
    // re.fullmatch
    func fullmatch(_ s: String) -> Match? {
        guard let m = match(s), m.end == (s as NSString).length else { return nil }
        return m
    }
    func test(_ s: String) -> Bool { search(s) != nil }
    func findall(_ s: String) -> [String] {
        let ns = s as NSString
        return re.matches(in: s, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }
    }
    func count(_ s: String) -> Int { re.numberOfMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length)) }
    // re.sub（repl 是普通文字）
    func sub(_ s: String, _ repl: String, count: Int = 0) -> String {
        let ns = s as NSString
        var ms = re.matches(in: s, range: NSRange(location: 0, length: ns.length))
        if count > 0, ms.count > count { ms = Array(ms.prefix(count)) }
        guard !ms.isEmpty else { return s }
        var out = "", last = 0
        for m in ms { out += ns.substring(with: NSRange(location: last, length: m.range.location - last)); out += repl; last = m.range.location + m.range.length }
        return out + ns.substring(from: last)
    }
    // re.split（样式里的捕获组也放进结果，和 Python 一样）
    func split(_ s: String) -> [String] {
        let ns = s as NSString
        var out: [String] = [], last = 0
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out.append(ns.substring(with: NSRange(location: last, length: m.range.location - last)))
            if m.numberOfRanges > 1 { for g in 1..<m.numberOfRanges { let r = m.range(at: g); out.append(r.location == NSNotFound ? "" : ns.substring(with: r)) } }
            last = m.range.location + m.range.length
        }
        out.append(ns.substring(from: last))
        return out
    }
}

// MARK: - 文件
private func plStat(_ path: String) -> stat? { var st = stat(); return stat(path, &st) == 0 ? st : nil }
private func plLstatIsDir(_ path: String) -> Bool { var st = stat(); return lstat(path, &st) == 0 && st.st_mode & S_IFMT == S_IFDIR }
enum PLFile {
    static let dataless: UInt32 = 0x4000_0000          // iCloud 尚未下载（st_flags）
    static func stat(_ path: String) -> Darwin.stat? { plStat(path) }
    static func isDir(_ path: String) -> Bool { stat(path).map { $0.st_mode & S_IFMT == S_IFDIR } ?? false }
    static func isFile(_ path: String) -> Bool { stat(path).map { $0.st_mode & S_IFMT == S_IFREG } ?? false }
    static func exists(_ path: String) -> Bool { stat(path) != nil }
    static func mtime(_ st: Darwin.stat) -> Double { Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) * 1e-9 }
    struct Entry { let name: String; let isDir: Bool; let isDirNoFollow: Bool; let isFile: Bool; let path: String }
    // os.scandir：照磁盘给的顺序，名字照磁盘上的字节。读不到回 nil（Python 是 OSError）
    static func scan(_ dir: String) -> [Entry]? {
        guard let d = opendir(dir) else { return nil }
        defer { closedir(d) }
        var out: [Entry] = []
        while let e = readdir(d) {
            let name = withUnsafePointer(to: &e.pointee.d_name) { $0.withMemoryRebound(to: CChar.self, capacity: Int(e.pointee.d_namlen) + 1) { String(cString: $0) } }
            if name == "." || name == ".." { continue }
            let path = dir + "/" + name
            let noFollowDir = plLstatIsDir(path)
            let st = Self.stat(path)
            out.append(Entry(name: name, isDir: st.map { $0.st_mode & S_IFMT == S_IFDIR } ?? false, isDirNoFollow: noFollowDir, isFile: st.map { $0.st_mode & S_IFMT == S_IFREG } ?? false, path: path))
        }
        return out
    }
    static func names(_ dir: String) -> Set<String>? { scan(dir).map { Set($0.map { $0.name }) } }
    static func bytes(_ path: String) -> Data? { FileManager.default.contents(atPath: path) }
    // Path.read_text("utf-8", errors="replace")：坏的字节换成 U+FFFD，换行统一
    static func textReplace(_ path: String) -> String? { bytes(path).map { PLPy.universalNewlines(String(decoding: $0, as: UTF8.self)) } }
    // paperlib._read_json：不存在、读不到、坏掉、在 iCloud 尚未下载都回 nil；只认对象和数组
    static func json(_ path: String) -> PLJSON? {
        guard let st = stat(path), st.st_flags & dataless == 0, let d = bytes(path), let v = PLJSONParser.parse(String(decoding: d, as: UTF8.self)) else { return nil }
        return v.isDict || v.isList ? v : nil
    }
    // 辅助脚本的 read_json：不是有效的 UTF-8 也回 nil
    static func jsonStrict(_ path: String) -> PLJSON? {
        guard let d = bytes(path) else { return nil }
        let text = String(decoding: d, as: UTF8.self)          // 坏的字节会被换成 U+FFFD：换过的话字节就和原来不一样
        guard text.utf8.elementsEqual(d), let v = PLJSONParser.parse(text) else { return nil }
        return v.isDict || v.isList ? v : nil
    }
    static func basename(_ p: String) -> String { p.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? p }
}

// MARK: - 只读的 SQLite（library.db 不是 reader.db，不走 CoreDB）
final class PLSQLite {
    struct Failure: Error { let message: String }
    private var db: OpaquePointer?
    // 照 Python 的 file:…?mode=ro。数据库是 WAL 而旁边还没有 -shm 时，只读打开也会建 -shm：这种情况改用 immutable=1，保证不在书库里写任何东西
    init?(path: String) {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "_.-~/:")
        guard let quoted = path.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        var uri = "file:" + quoted + "?mode=ro"
        if let h = FileHandle(forReadingAtPath: path) {
            let head = h.readData(ofLength: 20)
            try? h.close()
            if head.count >= 20, head[18] == 2 || head[19] == 2, !PLFile.exists(path + "-shm") { uri += "&immutable=1" }
        }
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else { sqlite3_close(db); db = nil; return nil }
        sqlite3_busy_timeout(db, 5000)
    }
    deinit { sqlite3_close(db) }
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    // 每一行是 [(列名, 值)]；文字 → .str，整数 → .int，小数 → .float，其余 → .null
    func all(_ sql: String, _ args: [Any] = []) throws -> [[String: PLJSON]] {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK, let st else { throw Failure(message: String(cString: sqlite3_errmsg(db))) }
        defer { sqlite3_finalize(st) }
        for (i, a) in args.enumerated() {
            if let s = a as? String { sqlite3_bind_text(st, Int32(i + 1), s, -1, Self.transient) } else if let n = a as? Int { sqlite3_bind_int64(st, Int32(i + 1), Int64(n)) } else { sqlite3_bind_null(st, Int32(i + 1)) }
        }
        var rows: [[String: PLJSON]] = []
        while true {
            let rc = sqlite3_step(st)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw Failure(message: String(cString: sqlite3_errmsg(db))) }
            var row: [String: PLJSON] = [:]
            for i in 0..<sqlite3_column_count(st) {
                let name = String(cString: sqlite3_column_name(st, i))
                switch sqlite3_column_type(st, i) {
                case SQLITE_INTEGER: row[name] = .int(sqlite3_column_int64(st, i))
                case SQLITE_FLOAT: row[name] = .float(sqlite3_column_double(st, i))
                case SQLITE_TEXT:
                    let n = Int(sqlite3_column_bytes(st, i))
                    row[name] = .str(String(decoding: sqlite3_column_blob(st, i).map { Data(bytes: $0, count: n) } ?? Data(), as: UTF8.self))
                default: row[name] = .null
                }
            }
            rows.append(row)
        }
        return rows
    }
}
