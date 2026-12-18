import Foundation

/// 登记项的标识：类、键、字段
public struct SyncKey: Hashable, Comparable, Sendable, CustomStringConvertible {
    public let c: String
    public let k: String
    public let f: String
    public init(_ c: String, _ k: String, _ f: String) { self.c = c; self.k = k; self.f = f }

    public static func == (a: SyncKey, b: SyncKey) -> Bool { SyncBytes.same(a.k, b.k) && SyncBytes.same(a.f, b.f) && SyncBytes.same(a.c, b.c) }
    public static func < (a: SyncKey, b: SyncKey) -> Bool {
        for (x, y) in [(a.c, b.c), (a.k, b.k), (a.f, b.f)] {
            let r = SyncBytes.compare(x, y)
            if r != 0 { return r < 0 }
        }
        return false
    }
    public func hash(into h: inout Hasher) { SyncBytes.hash(c, into: &h); SyncBytes.hash(k, into: &h); SyncBytes.hash(f, into: &h) }
    public var description: String { "\(c)/\(k)/\(f)" }

    /// 字段名与参数：只切第一个点（条文 4.1），例如 `at.9c41…` 切成 `at` 与 `9c41…`
    public var field: String { SyncKey.cut(f, ".").0 }
    public var param: String? { SyncKey.cut(f, ".").1 }
    /// `member`、`log`、`col` 的键：清单编号与后一半
    public var listID: String { SyncKey.cut(k, "/").0 }
    public var tail: String { SyncKey.cut(k, "/").1 ?? "" }

    static func cut(_ s: String, _ ch: Unicode.Scalar) -> (String, String?) {
        guard let i = s.unicodeScalars.firstIndex(of: ch) else { return (s, nil) }
        return (String(s.unicodeScalars[..<i]), String(s.unicodeScalars[s.unicodeScalars.index(after: i)...]))
    }
    public static func member(_ list: String, _ uid: String, _ f: String) -> SyncKey { SyncKey("member", list + "/" + uid, f) }
}

/// 修改的先后：先比毫秒，再按字节比设备编号
public struct SyncStamp: Hashable, Comparable, Sendable {
    public let t: Int64
    public let d: String
    public init(_ t: Int64, _ d: String) { self.t = t; self.d = d }
    /// 「没有」的写法 `[0,""]`，比任何真实的记录都早
    public static let zero = SyncStamp(0, "")

    public static func == (a: SyncStamp, b: SyncStamp) -> Bool { a.t == b.t && SyncBytes.same(a.d, b.d) }
    public static func < (a: SyncStamp, b: SyncStamp) -> Bool { a.t != b.t ? a.t < b.t : SyncBytes.less(a.d, b.d) }
    public func hash(into h: inout Hasher) { h.combine(t); SyncBytes.hash(d, into: &h) }

    public var json: SyncJSON { .arr([.int(t), .str(d)]) }
    public init?(_ v: SyncJSON?) {
        guard let a = v?.array, a.count == 2, let t = a[0].int, let d = a[1].string else { return nil }
        self.init(t, d)
    }
}

/// 一条记录，也用来装合并结果。不含写出序号 `n`：条文 4.1 规定它不参与合并，放进来会使内容相同的两条变得不相等。
public struct SyncRecord: Equatable, Sendable {
    public var key: SyncKey
    public var t: Int64
    public var d: String
    /// 长文字动笔时看到的别台设备那一条（条文 5.8）
    public var b: SyncStamp?
    /// 原文，含不认得的子字段
    public var val: SyncObject
    public init(_ key: SyncKey, t: Int64, d: String, b: SyncStamp? = nil, val: SyncObject) {
        self.key = key; self.t = t; self.d = d; self.b = b; self.val = val
    }
    public var stamp: SyncStamp { SyncStamp(t, d) }
    public static func == (a: SyncRecord, b: SyncRecord) -> Bool {
        a.t == b.t && SyncBytes.same(a.d, b.d) && a.key == b.key && a.b == b.b && a.val == b.val
    }
}

/// 文件里的一行：记录加上这台设备的写出序号
public struct SyncLine: Equatable, Sendable {
    public var n: Int64
    public var record: SyncRecord
    public init(n: Int64, _ record: SyncRecord) { self.n = n; self.record = record }
}
