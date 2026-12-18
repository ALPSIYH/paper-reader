import Foundation

/// 前三种是写不出去（条文 4.6：这样的值留在本机，登记项标为 held）
public enum SyncCodecError: Error, Equatable {
    case notAllowed         // 小数、真假、空值
    case wrongShape         // 类、字段或子字段不合登记表
    case tooLong(Int)       // 一行超过 1 MiB，附实际字节数
    case unreadable         // 存着的文字不是一个 JSON 对象
}

/// 读一行的结果。四种读不进来的分开，同步页要分别计数（条文 4.5、6.5）
public enum SyncParsed: Equatable, Sendable {
    case record(SyncLine)
    case newer(Int64)                       // v 大于 1：需要更新程序才能读
    case unknown(c: String, f: String)      // 不认得的类或字段
    case invalid                            // 认得，但外层或子字段不合规定：无法识别的记录
    case broken                             // 不是一个完整的 JSON 对象：坏行
}

/// 规范写法、一行的编码与解析（条文第四部分）
public enum SyncCodec {
    public static let version: Int64 = 1
    public static let lineLimit = 1 << 20
    public static let maxInteger: Int64 = (1 << 53) - 1

    // ---------- 规范写法 ----------
    public static func canonical(_ v: SyncJSON) throws -> [UInt8] {
        var out: [UInt8] = []
        try write(v, &out)
        return out
    }
    public static func canonical(_ o: SyncObject) throws -> [UInt8] { try canonical(.obj(o)) }
    /// 值与文字互换，给把值存成文字的存储用（sync_items.val、lval，sync_own.val）。读不懂时抛错，不能当成空的
    public static func text(_ o: SyncObject) throws -> String { String(decoding: try canonical(o), as: UTF8.self) }
    public static func object(_ text: String) throws -> SyncObject {
        guard let o = SyncJSONReader.read(Array(text.utf8))?.object else { throw SyncCodecError.unreadable }
        return o
    }

    private static func write(_ v: SyncJSON, _ out: inout [UInt8]) throws {
        switch v {
        case .int(let n): out.append(contentsOf: String(n).utf8)
        case .str(let s): write(s, &out)
        case .arr(let a):
            out.append(0x5B)
            for (i, x) in a.enumerated() { if i > 0 { out.append(0x2C) }; try write(x, &out) }
            out.append(0x5D)
        case .obj(let o):
            out.append(0x7B)
            for (i, f) in o.fields.enumerated() {
                if i > 0 { out.append(0x2C) }
                write(f.key, &out); out.append(0x3A)
                try write(f.value, &out)
            }
            out.append(0x7D)
        case .real, .bool, .null: throw SyncCodecError.notAllowed
        }
    }
    // 控制字符有短写法的用短写法，其余 \u00xx 小写（条文 4.4）：比较先后时要比字节，只能有一种写法
    private static let short: [UInt8: UInt8] = [0x08: 0x62, 0x09: 0x74, 0x0A: 0x6E, 0x0C: 0x66, 0x0D: 0x72]
    private static let hex = Array("0123456789abcdef".utf8)
    private static func write(_ s: String, _ out: inout [UInt8]) {
        out.append(0x22)
        var s = s
        s.withUTF8 { u in
            var from = 0
            for i in 0..<u.count {
                let c = u[i]
                if c >= 0x20 && c != 0x22 && c != 0x5C { continue }
                out.append(contentsOf: u[from..<i])
                from = i + 1
                out.append(0x5C)
                if c >= 0x20 { out.append(c) }
                else if let l = short[c] { out.append(l) }
                else { out.append(contentsOf: [0x75, 0x30, 0x30, hex[Int(c >> 4)], hex[Int(c & 15)]]) }
            }
            out.append(contentsOf: u[from..<u.count])
        }
        out.append(0x22)
    }

    // ---------- 一行 ----------
    /// 编码一行，含行尾。值不合规定或太长就抛错，调用的一方据此标 held
    public static func encode(_ line: SyncLine, catalog: SyncCatalog = .current) throws -> [UInt8] {
        let r = line.record
        var o: SyncObject = ["c": .str(r.key.c), "d": .str(r.d), "f": .str(r.key.f), "k": .str(r.key.k), "n": .int(line.n), "t": .int(r.t), "v": .int(version),
                             "val": .obj(r.val)]
        if let b = r.b { o["b"] = b.json }
        var out = try canonical(o)
        out.append(0x0A)
        guard out.count <= lineLimit else { throw SyncCodecError.tooLong(out.count) }
        guard outerOK(line), catalog.accepts(r.key, r.val) else { throw SyncCodecError.wrongShape }
        return out
    }

    /// 解析一行（含不含行尾都行）。宽松：空白、键的次序、转义的写法不限
    public static func parse<B: Sequence>(_ bytes: B, catalog: SyncCatalog = .current) -> SyncParsed where B.Element == UInt8 {
        SyncJSONReader.read(Array(bytes)).map { parse($0, catalog: catalog) } ?? .broken
    }
    /// 已经解析成 JSON 的一条，快照的 `items` 用
    static func parse(_ json: SyncJSON, catalog: SyncCatalog = .current) -> SyncParsed {
        guard case .obj(let o) = json else { return .broken }
        guard let v = o["v"]?.int, v >= 1 else { return .invalid }
        if v > version { return .newer(v) }
        guard let c = o["c"]?.string, let k = o["k"]?.string, let f = o["f"]?.string, let d = o["d"]?.string,
              let n = o["n"]?.int, let t = o["t"]?.int, let val = o["val"]?.object else { return .invalid }
        var b: SyncStamp?
        if let raw = o["b"] { guard let s = SyncStamp(raw) else { return .invalid }; b = s }
        let key = SyncKey(c, k, f)
        let line = SyncLine(n: n, SyncRecord(key, t: t, d: d, b: b, val: val))
        guard outerOK(line) else { return .invalid }
        guard catalog.field(key) != nil else { return .unknown(c: c, f: f) }
        // 能写成规范写法才收：归并时要比规范写法的字节
        guard catalog.accepts(key, val), (try? canonical(val)) != nil else { return .invalid }
        return .record(line)
    }

    private static func outerOK(_ l: SyncLine) -> Bool {
        let r = l.record
        func name(_ s: String, _ limit: Int) -> Bool {
            let n = s.utf8.count
            return n >= 1 && n <= limit && !s.unicodeScalars.contains { $0.value < 0x20 || (0x7F...0x9F).contains($0.value) }
        }
        return (2...16).contains(r.key.c.utf8.count) && r.key.c.utf8.allSatisfy { (0x61...0x7A).contains($0) }
            && name(r.key.k, 400) && name(r.key.f, 200) && name(r.d, 64)
            && l.n >= 1 && l.n <= maxInteger && r.t >= 0 && r.t <= maxInteger
            && (r.b.map { $0.t >= 0 && $0.t <= maxInteger } ?? true)
    }
}

// 自带的 JSON 解析。不用 JSONSerialization：它把整数、小数、真假都变成 NSNumber，重复的键又悄悄留一个，分不出哪些该拒收。
struct SyncJSONReader {
    private let a: [UInt8]
    private var i = 0
    private init(_ a: [UInt8]) { self.a = a }

    static func read(_ bytes: [UInt8]) -> SyncJSON? {
        var r = SyncJSONReader(bytes)
        guard let v = r.value(0) else { return nil }
        r.space()
        return r.i == r.a.count ? v : nil
    }

    /// 一个对象里某个数组的各个元素，连同它们在原文里的字节：不认得的记录要照原样抄，解析了再写会写不出（里面可能有小数）。
    /// 没有这个数组、或读不懂，回 nil
    static func elements(_ bytes: [UInt8], of name: String) -> [(raw: [UInt8], value: SyncJSON)]? {
        var r = SyncJSONReader(bytes)
        guard r.eat(0x7B) else { return nil }
        repeat {
            r.space()
            guard r.c == 0x22, let k = r.string(), r.eat(0x3A) else { return nil }
            guard SyncBytes.same(k, name) else { if r.value(1) == nil { return nil }; continue }
            guard r.eat(0x5B) else { return nil }
            var out: [(raw: [UInt8], value: SyncJSON)] = []
            if r.eat(0x5D) { return out }
            repeat {
                r.space()
                let from = r.i
                guard let v = r.value(2) else { return nil }
                out.append((Array(bytes[from..<r.i]), v))
            } while r.eat(0x2C)
            return r.eat(0x5D) ? out : nil
        } while r.eat(0x2C)
        return nil
    }

    private var c: UInt8? { i < a.count ? a[i] : nil }
    private mutating func space() { while let x = c, x == 0x20 || (x >= 0x09 && x <= 0x0D) { i += 1 } }
    private mutating func eat(_ x: UInt8) -> Bool { space(); if c == x { i += 1; return true }; return false }
    private mutating func word(_ s: StaticString, _ v: SyncJSON) -> SyncJSON? {
        let n = s.utf8CodeUnitCount
        guard i + n <= a.count else { return nil }
        for j in 0..<n where a[i + j] != s.utf8Start[j] { return nil }
        i += n
        return v
    }

    // 深度封顶：损坏的文件里一长串 [ 会把调用栈用完
    private mutating func value(_ depth: Int) -> SyncJSON? {
        guard depth < 64 else { return nil }
        space()
        switch c {
        case 0x7B:
            i += 1
            var list: [(String, SyncJSON)] = []
            if eat(0x7D) { return .obj(SyncObject()) }
            repeat {
                space()
                guard c == 0x22, let k = string(), eat(0x3A), let v = value(depth + 1) else { return nil }
                list.append((k, v))
            } while eat(0x2C)
            guard eat(0x7D) else { return nil }
            let o = SyncObject(list)
            return o.fields.count == list.count ? .obj(o) : nil        // 重复的键不收（条文 4.4）
        case 0x5B:
            i += 1
            var list: [SyncJSON] = []
            if eat(0x5D) { return .arr([]) }
            repeat { guard let v = value(depth + 1) else { return nil }; list.append(v) } while eat(0x2C)
            return eat(0x5D) ? .arr(list) : nil
        case 0x22: return string().map { .str($0) }
        case 0x74: return word("true", .bool(true))
        case 0x66: return word("false", .bool(false))
        case 0x6E: return word("null", .null)
        default: return number()
        }
    }
    private mutating func number() -> SyncJSON? {
        let from = i
        if c == 0x2D { i += 1 }
        let digits = i
        while let x = c, x >= 0x30 && x <= 0x39 { i += 1 }
        guard i > digits, i == digits + 1 || a[digits] != 0x30 else { return nil }
        let whole = i
        while let x = c, (x >= 0x30 && x <= 0x39) || x == 0x2E || x == 0x65 || x == 0x45 || x == 0x2B || x == 0x2D { i += 1 }
        let s = String(decoding: a[from..<i], as: UTF8.self)
        if i == whole, let n = Int64(s) { return .int(n) }
        return Double(s).map { .real($0) }       // 放不进 64 位的整数也归这里，随后一律不收
    }
    private mutating func string() -> String? {
        i += 1
        var buf: [UInt8] = []
        var from = i
        while let x = c {
            if x == 0x22 {
                buf.append(contentsOf: a[from..<i]); i += 1
                return String(validatingUTF8Bytes: buf)
            }
            if x != 0x5C { i += 1; continue }
            buf.append(contentsOf: a[from..<i]); i += 1
            guard let e = c else { return nil }
            i += 1
            switch e {
            case 0x22, 0x5C, 0x2F: buf.append(e)
            case 0x62: buf.append(0x08)
            case 0x66: buf.append(0x0C)
            case 0x6E: buf.append(0x0A)
            case 0x72: buf.append(0x0D)
            case 0x74: buf.append(0x09)
            case 0x75:
                guard var u = hex4() else { return nil }
                if u >= 0xD800 && u < 0xDC00 {
                    guard c == 0x5C, i + 1 < a.count, a[i + 1] == 0x75 else { return nil }
                    i += 2
                    guard let low = hex4(), low >= 0xDC00, low < 0xE000 else { return nil }
                    u = 0x10000 + ((u - 0xD800) << 10) + (low - 0xDC00)
                }
                guard let s = Unicode.Scalar(u) else { return nil }
                buf.append(contentsOf: String(Character(s)).utf8)
            default: return nil
            }
            from = i
        }
        return nil
    }
    private mutating func hex4() -> UInt32? {
        guard i + 4 <= a.count else { return nil }
        var v: UInt32 = 0
        for _ in 0..<4 {
            let x = a[i]
            switch x {
            case 0x30...0x39: v = v << 4 + UInt32(x - 0x30)
            case 0x61...0x66: v = v << 4 + UInt32(x - 0x57)
            case 0x41...0x46: v = v << 4 + UInt32(x - 0x37)
            default: return nil
            }
            i += 1
        }
        return v
    }
}
private extension String {
    // 系统自带的 String(validating:as:) 要 macOS 15 与 iOS 18
    init?(validatingUTF8Bytes b: [UInt8]) {
        let s = String(decoding: b, as: UTF8.self)
        guard s.utf8.elementsEqual(b) else { return nil }
        self = s
    }
}
