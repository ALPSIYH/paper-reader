import Foundation

/// `device.json`（条文 6.2）：这台设备是谁、上次写出到哪里。不参与合并
public struct SyncDeviceInfo: Equatable, Sendable {
    public var d: String
    public var kind: String
    /// 设备名，用户可改
    public var name: String
    public var app: String
    /// 硬件编号加数据目录的指纹（条文 4.3），手机不写
    public var host: String?
    /// 上次写出的时间与已写进文件的最大序号，由 SyncLog 填
    public internal(set) var at: Int64 = 0
    public internal(set) var lastN: Int64 = 0
    public init(d: String, kind: String, name: String, app: String, host: String? = nil) { self.d = d; self.kind = kind; self.name = name; self.app = app; self.host = host }

    func encode() throws -> [UInt8] {
        var o: SyncObject = ["app": .str(app), "at": .int(at), "d": .str(d), "kind": .str(kind), "last_n": .int(lastN), "name": .str(name), "v": 1]
        if let host { o["host"] = .str(host) }
        return try SyncCodec.canonical(o)
    }
    /// 损坏的回 nil。名称等只供显示，缺了当空的
    init?(_ bytes: [UInt8]) {
        guard let o = SyncJSONReader.read(bytes)?.object, let d = o["d"]?.string, let at = o["at"]?.int, let n = o["last_n"]?.int else { return nil }
        self.init(d: d, kind: o["kind"]?.string ?? "", name: o["name"]?.string ?? "", app: o["app"]?.string ?? "", host: o["host"]?.string)
        self.at = at; lastN = n
    }
}

/// `snapshot.json` 的编码与核对（条文 6.4）
enum SyncSnapshot {
    case items([SyncParsed], through: Int64)
    case newer          // 要更新程序才能读
    case damaged        // 半份、损坏，或条数与 `count` 不符

    /// `items` 是各条记录编码好的样子，不含行尾。一条一条拼，不先在内存里搭出整棵树
    static func encode(device: String, at: Int64, through: Int64, items: [[UInt8]]) throws -> [UInt8] {
        var out = try SyncCodec.canonical(["at": .int(at), "count": .int(Int64(items.count)), "d": .str(device)] as SyncObject)
        out.removeLast()
        out += Array(",\"items\":[".utf8)
        for (i, x) in items.enumerated() {
            if i > 0 { out.append(0x2C) }
            out += x
        }
        out += Array("],".utf8)
        return out + (try SyncCodec.canonical(["through": .int(through), "v": .int(SyncCodec.version)] as SyncObject)).dropFirst()
    }
    static func isNewer(_ bytes: [UInt8]) -> Bool { if case .newer = parse(bytes) { return true }; return false }
    static func parse(_ bytes: [UInt8]) -> SyncSnapshot {
        guard let o = SyncJSONReader.read(bytes)?.object, let v = o["v"]?.int, v >= 1 else { return .damaged }
        if v > SyncCodec.version { return .newer }
        guard let count = o["count"]?.int, let through = o["through"]?.int, let items = o["items"]?.array, items.count == count else { return .damaged }
        return .items(items.map { SyncCodec.parse($0) }, through: through)
    }
}
