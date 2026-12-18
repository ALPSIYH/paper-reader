import Foundation

/// 记录里的值。规范写法只收整数、文字、数组、对象（条文 4.4）；后三种留着，是为了读得出别的版本写的行、
/// 也让「含小数的值」能走到编码那一步被拒绝并标为写不出去，而不是在更早的地方悄悄丢掉。
public enum SyncJSON: Equatable, Sendable {
    case int(Int64)
    case str(String)
    case arr([SyncJSON])
    case obj(SyncObject)
    case real(Double)
    case bool(Bool)
    case null

    public static func == (a: SyncJSON, b: SyncJSON) -> Bool {
        switch (a, b) {
        case let (.int(x), .int(y)): return x == y
        case let (.str(x), .str(y)): return SyncBytes.same(x, y)
        case let (.arr(x), .arr(y)): return x == y
        case let (.obj(x), .obj(y)): return x == y
        case let (.real(x), .real(y)): return x == y
        case let (.bool(x), .bool(y)): return x == y
        case (.null, .null): return true
        default: return false
        }
    }

    public var int: Int64? { if case .int(let v) = self { return v }; return nil }
    public var string: String? { if case .str(let v) = self { return v }; return nil }
    public var array: [SyncJSON]? { if case .arr(let v) = self { return v }; return nil }
    public var object: SyncObject? { if case .obj(let v) = self { return v }; return nil }
}

extension SyncJSON: ExpressibleByIntegerLiteral, ExpressibleByStringLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
    public init(integerLiteral v: Int64) { self = .int(v) }
    public init(stringLiteral v: String) { self = .str(v) }
    public init(arrayLiteral v: SyncJSON...) { self = .arr(v) }
    public init(dictionaryLiteral v: (String, SyncJSON)...) { self = .obj(SyncObject(v)) }
}

/// JSON 对象。字段始终按键的字节（即码位）升序存放，所以写出时不必再排，两个内容相同的对象也一定相等。
public struct SyncObject: Equatable, Sendable, ExpressibleByDictionaryLiteral {
    public private(set) var fields: [(key: String, value: SyncJSON)] = []

    public init() {}
    /// 键重复时后面的盖前面的
    public init(_ list: [(String, SyncJSON)]) { for (k, v) in list { self[k] = v } }
    public init(dictionaryLiteral v: (String, SyncJSON)...) { self.init(v) }

    public static func == (a: SyncObject, b: SyncObject) -> Bool {
        guard a.fields.count == b.fields.count else { return false }
        for i in a.fields.indices where !SyncBytes.same(a.fields[i].key, b.fields[i].key) || a.fields[i].value != b.fields[i].value { return false }
        return true
    }

    public subscript(key: String) -> SyncJSON? {
        get { for f in fields where SyncBytes.same(f.key, key) { return f.value }; return nil }
        set {
            for i in fields.indices {
                let c = SyncBytes.compare(fields[i].key, key)
                if c < 0 { continue }
                if c == 0 { if let newValue { fields[i].value = newValue } else { fields.remove(at: i) } }
                else if let newValue { fields.insert((key, newValue), at: i) }
                return
            }
            if let newValue { fields.append((key, newValue)) }
        }
    }
    public func without(_ names: [String]) -> SyncObject {
        var o = self
        o.fields.removeAll { f in names.contains { SyncBytes.same($0, f.key) } }
        return o
    }

    /// 全文件只有这一种清空的写法（条文 2.1）
    public static let cleared: SyncObject = ["clear": 1]
    public var isCleared: Bool { self["clear"] == .int(1) }
}
