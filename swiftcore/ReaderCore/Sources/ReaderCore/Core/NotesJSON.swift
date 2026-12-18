import Foundation

// 照 Python 的 json.loads 读 JSON。不用 JSONSerialization 的原因（它和 Python 不一样的地方）：
//   字符串开头的 U+FEFF 会被它丢掉；超过 UInt64 的整数变成小数；它接受 UTF-16／UTF-32 的内容；不认 NaN、Infinity。
// 读出来的值：NSNull、NSNumber（真假值、Int64、UInt64、Double）、NotesBigInt（更大的整数，留着原来的数字）、String、
// NotesLoneString（带落单代理码位的字符串）、[Any]、[String: Any]。
// 带落单代理码位的字符串（JSON 里写成 \ud800 这样）。Python 的字符串放得下，Swift 的放不下；留着每个码位，
// 等到要写进数据库时照 Python 的话报错（它在那里才发现编不成 UTF-8）
final class NotesLoneString: NSObject {
    let units: [UInt32]
    init(units: [UInt32]) { self.units = units }
    static func isSurrogate(_ u: UInt32) -> Bool { (0xD800...0xDFFF).contains(u) }
    var replaced: String { var v = String.UnicodeScalarView(); for u in units { v.append(Unicode.Scalar(u) ?? "\u{FFFD}") }; return String(v) }
    // sqlite3 绑参数时的 UnicodeEncodeError；before＝这个字符串前面还有几个码位（锚点是整段 JSON 一起写的）
    static func encodeError(_ units: [UInt32], before: Int = 0) -> ApiError? {
        guard let a = units.firstIndex(where: isSurrogate) else { return nil }
        var b = a + 1
        while b < units.count, isSurrogate(units[b]) { b += 1 }
        let what = b - a == 1 ? "character '\\u\(String(format: "%04x", units[a]))' in position \(before + a)" : "characters in position \(before + a)-\(before + b - 1)"
        return ApiError(500, "服务器错误：'utf-8' codec can't encode \(what): surrogates not allowed")
    }
}

final class NotesBigInt: NSObject {
    let digits: String, negative: Bool
    init(digits: String, negative: Bool) { self.digits = digits; self.negative = negative }
}

enum NotesJSON {
    // Req.json()：没有内容是空对象；不是有效的 UTF-8 JSON、不是对象，各有各的话
    static func object(_ req: BackendRequest) throws -> [String: Any] {
        guard let b = req.body, !b.isEmpty else { return [:] }
        guard let v = parse(b, keep: 4) else { throw ApiError(400, "请求内容不是有效的 JSON") }
        guard let o = v as? [String: Any] else { throw ApiError(400, "请求内容必须是 JSON 对象") }
        return o
    }
    // 回应的 JSON 自己写，不经过 JSONSerialization：很大的整数要一位不差，NaN、Infinity 照 Python 的写法（JSONSerialization 两样都写不出来）。
    // 键照字母顺序（和 BackendResponse.json 一样；Python 是照放进去的顺序，比对时不看顺序）
    static func response(_ status: Int, _ object: Any) -> BackendResponse {
        var out = String.UnicodeScalarView()
        write(object, &out)
        return BackendResponse(status: status, headers: ["content-type": "application/json; charset=utf-8"], body: Data(String(out).utf8))
    }
    static func write(_ v: Any, _ out: inout String.UnicodeScalarView) {
        func add(_ t: String) { out.append(contentsOf: t.unicodeScalars) }
        if let s = v as? String { add(NotesPy.jstr(s)) }
        else if let s = v as? NotesLoneString { add(NotesPy.jstr(s.replaced)) }
        else if let n = v as? NotesBigInt { add((n.negative ? "-" : "") + n.digits) }
        else if v is NSNull { add("null") }
        else if let a = v as? [Any] {
            add("[")
            for (i, x) in a.enumerated() { if i > 0 { add(",") }; write(x, &out) }
            add("]")
        } else if let o = v as? [String: Any] {
            add("{")
            for (i, k) in o.keys.sorted(by: { $0.unicodeScalars.lexicographicallyPrecedes($1.unicodeScalars) }).enumerated() {
                if i > 0 { add(",") }
                add(NotesPy.jstr(k)); add(":"); write(o[k] ?? NSNull(), &out)
            }
            add("}")
        } else if let n = v as? NSNumber {
            if JSONKind.isBool(n) { add(n.boolValue ? "true" : "false") }
            else if CFNumberIsFloatType(n) {
                let d = n.doubleValue
                add(d.isNaN ? "NaN" : d.isInfinite ? (d < 0 ? "-Infinity" : "Infinity") : "\(d)")
            } else { add(n.stringValue) }
        } else { add("null") }
    }

    // keep：只留这么多层的容器，更深的验过格式后换成空值（这一组的接口最多看到第二层；留着很深的值，释放时会把栈用完）
    static func parse(_ data: Data, keep: Int = .max) -> Any? {
        guard String(data: data, encoding: .utf8) != nil else { return nil }       // b.decode("utf-8")
        let bytes = [UInt8](data)
        func run() -> Any? {
            var p = Parser(b: bytes, keep: keep)
            p.space()
            guard let v = p.value(0) else { return nil }
            p.space()
            return p.i == p.b.count ? v : nil
        }
        // Python 一层套一层可以套到一万层上下。套得深的内容放到栈够大的线程上读，免得把处理请求的线程的栈用完
        guard bytes.reduce(0, { $0 + (($1 == 0x5B || $1 == 0x7B) ? 1 : 0) }) > 64 else { return run() }
        final class Box: @unchecked Sendable { var v: Any? }
        let box = Box(), done = DispatchSemaphore(value: 0)
        let t = Thread { box.v = run(); done.signal() }
        t.stackSize = 64 << 20
        t.start(); done.wait()
        return box.v
    }

    struct Parser {
        let b: [UInt8]
        let keep: Int
        var i = 0
        static let maxDepth = 9997, maxDigits = 4300         // Python 3.12：容器最多套这么多层（实测，上下差几层）、整数位数上限；超过就当成无效的 JSON

        var c: UInt8? { i < b.count ? b[i] : nil }
        mutating func space() { while let x = c, x == 0x20 || x == 0x09 || x == 0x0A || x == 0x0D { i += 1 } }
        mutating func eat(_ word: String) -> Bool {
            let w = Array(word.utf8)
            guard i + w.count <= b.count, Array(b[i..<(i + w.count)]) == w else { return false }
            i += w.count; return true
        }

        mutating func value(_ depth: Int) -> Any? {
            guard let x = c else { return nil }
            if x == 0x7B || x == 0x5B { guard depth < Self.maxDepth else { return nil } }
            switch x {
            case 0x22: return string()
            case 0x7B: return object(depth)
            case 0x5B: return array(depth)
            case 0x6E: return eat("null") ? NSNull() : nil
            case 0x74: return eat("true") ? NSNumber(value: true) : nil
            case 0x66: return eat("false") ? NSNumber(value: false) : nil
            case 0x4E: return eat("NaN") ? NSNumber(value: Double.nan) : nil
            case 0x49: return eat("Infinity") ? NSNumber(value: Double.infinity) : nil
            case 0x2D: if eat("-Infinity") { return NSNumber(value: -Double.infinity) }; return number()
            case 0x30...0x39: return number()
            default: return nil
            }
        }

        mutating func object(_ depth: Int) -> Any? {
            i += 1
            var out: [String: Any] = [:]
            space()
            if c == 0x7D { i += 1; return depth < keep ? out : NSNull() }
            while true {
                guard c == 0x22, let key = string() else { return nil }
                let k = (key as? String) ?? (key as? NotesLoneString)?.replaced ?? ""
                space()
                guard c == 0x3A else { return nil }
                i += 1; space()
                guard let v = value(depth + 1) else { return nil }
                if depth < keep { out[k] = v }                                        // 同名的键：后面的盖掉前面的
                space()
                if c == 0x2C { i += 1; space(); continue }
                if c == 0x7D { i += 1; return depth < keep ? out : NSNull() }
                return nil
            }
        }
        mutating func array(_ depth: Int) -> Any? {
            i += 1
            var out: [Any] = []
            space()
            if c == 0x5D { i += 1; return depth < keep ? out : NSNull() }
            while true {
                guard let v = value(depth + 1) else { return nil }
                if depth < keep { out.append(v) }
                space()
                if c == 0x2C { i += 1; space(); continue }
                if c == 0x5D { i += 1; return depth < keep ? out : NSNull() }
                return nil
            }
        }

        mutating func hex4() -> UInt32? {
            guard i + 4 <= b.count else { return nil }
            var v: UInt32 = 0
            for x in b[i..<(i + 4)] {
                switch x {
                case 0x30...0x39: v = v * 16 + UInt32(x - 0x30)
                case 0x41...0x46: v = v * 16 + UInt32(x - 0x41 + 10)
                case 0x61...0x66: v = v * 16 + UInt32(x - 0x61 + 10)
                default: return nil
                }
            }
            i += 4; return v
        }

        mutating func string() -> Any? {
            i += 1
            var out = [UInt8](), units: [UInt32]? = nil       // units：遇到落单的代理码位之后改成逐个码位记
            func flush() -> [UInt32] { String(decoding: out, as: UTF8.self).unicodeScalars.map { $0.value } }
            while let x = c {
                if x == 0x22 {
                    i += 1
                    if let u = units { return NotesLoneString(units: u + flush()) }
                    return String(decoding: out, as: UTF8.self)
                }
                if x < 0x20 { return nil }                                   // 字符串里不能直接放控制字符
                if x != 0x5C { out.append(x); i += 1; continue }
                i += 1
                guard let e = c else { return nil }
                i += 1
                switch e {
                case 0x22: out.append(0x22)
                case 0x5C: out.append(0x5C)
                case 0x2F: out.append(0x2F)
                case 0x62: out.append(0x08)
                case 0x66: out.append(0x0C)
                case 0x6E: out.append(0x0A)
                case 0x72: out.append(0x0D)
                case 0x74: out.append(0x09)
                case 0x75:
                    guard var u = hex4() else { return nil }
                    if (0xD800...0xDBFF).contains(u), i + 6 <= b.count, b[i] == 0x5C, b[i + 1] == 0x75 {
                        let back = i
                        i += 2
                        if let lo = hex4(), (0xDC00...0xDFFF).contains(lo) { u = 0x10000 + ((u - 0xD800) << 10) + (lo - 0xDC00) } else { i = back }
                    }
                    if let sc = Unicode.Scalar(u) { out.append(contentsOf: Array(String(Character(sc)).utf8)) }
                    else { units = (units ?? []) + flush() + [u]; out.removeAll() }
                default: return nil
                }
            }
            return nil
        }

        mutating func number() -> Any? {
            let start = i
            var neg = false
            if c == 0x2D { neg = true; i += 1 }
            guard let d = c, (0x30...0x39).contains(d) else { return nil }
            let intStart = i
            if d == 0x30 { i += 1 } else { while let x = c, (0x30...0x39).contains(x) { i += 1 } }
            let intEnd = i
            var float = false
            if c == 0x2E, i + 1 < b.count, (0x30...0x39).contains(b[i + 1]) {
                float = true; i += 1
                while let x = c, (0x30...0x39).contains(x) { i += 1 }
            }
            if c == 0x65 || c == 0x45 {
                var j = i + 1
                if j < b.count, b[j] == 0x2B || b[j] == 0x2D { j += 1 }
                if j < b.count, (0x30...0x39).contains(b[j]) {
                    float = true
                    while j < b.count, (0x30...0x39).contains(b[j]) { j += 1 }
                    i = j
                }
            }
            if float { return Double(String(decoding: b[start..<i], as: UTF8.self)).map { NSNumber(value: $0) } }
            let digits = String(decoding: b[intStart..<intEnd], as: UTF8.self)
            guard digits.utf8.count <= Self.maxDigits else { return nil }
            if let v = Int64((neg ? "-" : "") + digits) { return NSNumber(value: v) }
            if !neg, let v = UInt64(digits) { return NSNumber(value: v) }
            return NotesBigInt(digits: digits, negative: neg)
        }
    }
}
