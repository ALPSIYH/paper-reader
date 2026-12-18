import XCTest
@testable import ReaderSync

// 测试共用的东西：可重放的随机数、虚拟设备、把合并结果与投影写成文字来比对。

struct SeededRandom: RandomNumberGenerator {
    private var s: UInt64
    init(_ seed: UInt64) { s = seed &* 0x9E37_79B9_7F4A_7C15 ^ 0xD1B5_4A32_D192_ED03 }
    mutating func next() -> UInt64 {
        s &+= 0x9E37_79B9_7F4A_7C15
        var z = s
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func upTo(_ n: Int) -> Int { Int.random(in: 0..<n, using: &self) }
    mutating func pick<T>(_ a: [T]) -> T { a[upTo(a.count)] }
    mutating func chance(_ percent: Int) -> Bool { upTo(100) < percent }
}

struct Wrong: Error, CustomStringConvertible { let description: String; init(_ s: String) { description = s } }
func need(_ ok: Bool, _ what: @autoclosure () -> String) throws { if !ok { throw Wrong(what()) } }

extension XCTestCase {
    /// 跑一批种子并打印。重放一个：SYNC_SEED=<种子> swift test --filter <测试名>
    func seeds(_ name: String, _ count: Int, _ body: @escaping (UInt64, inout SeededRandom) throws -> Void) {
        let env = ProcessInfo.processInfo.environment
        let one = env["SYNC_SEED"].flatMap(UInt64.init)
        let base = one ?? UInt64.random(in: 1...1_000_000_000_000)
        let total = one == nil ? count : 1
        print("[\(name)] 种子 \(base) 起，共 \(total) 个")
        let lock = NSLock()
        var bad: [String] = []
        DispatchQueue.concurrentPerform(iterations: total) { i in
            let seed = base + UInt64(i)
            var g = SeededRandom(seed)
            do { try autoreleasepool { try body(seed, &g) } }
            catch { lock.lock(); bad.append("SYNC_SEED=\(seed) \(error)"); lock.unlock() }
        }
        if !bad.isEmpty { XCTFail("[\(name)] \(bad.count) 个种子不对。前几个：\n" + bad.sorted().prefix(5).joined(separator: "\n")) }
    }
}

let hour: Int64 = 3_600_000, minute: Int64 = 60_000, day: Int64 = 86_400_000
/// 2026-12-15 10:00 UTC
let ten: Int64 = 1_797_328_800_000

/// 一台虚拟设备：自己的时钟、存储与变更文件（放在内存里的若干行）
final class Device {
    let id: String
    var skew: Int64
    let store = SyncMemoryStore()
    var w: SyncRecorder { SyncRecorder(store, device: id) }
    private(set) var log: [SyncLine] = []
    private var nextN: Int64 = 1

    init(_ id: String, skew: Int64 = 0) { self.id = id; self.skew = skew }
    /// 这台设备的钟在真实时刻 `now` 显示的时间
    func clock(_ now: Int64) -> Int64 { max(1, now + skew) }

    /// 写变更文件：先取号存好，再写，写成了才标已写
    func flush() {
        for var o in store.unwritten().sorted(by: { $0.record.key < $1.record.key }) {
            o.n = nextN; nextN += 1
            store.putOwn(o)
            log.append(SyncLine(n: o.n!, o.record))
            o.written = true
            store.putOwn(o)
        }
    }
    var snapshot: [SyncLine] { flush(); return store.allOwn.map { SyncLine(n: $0.n!, $0.record) } }
    var records: [SyncRecord] { flush(); return log.map(\.record) }

    // 别台的文件各读到第几行。照条文 6.5 只读新增的行
    private var readTo: [String: Int] = [:]
    func pull(_ other: Device) throws {
        let all = other.records, from = readTo[other.id] ?? 0
        readTo[other.id] = all.count
        try take(Array(all[from...]))
    }

    func take(_ r: [SyncRecord], land: Bool = true) throws { try store.receive(r); if land { try landAll() } }
    func landAll() throws { for i in store.pending() { try store.land(i.record) } }
    func view(landed: Bool = false) throws -> SyncView { try SyncView(store, landed: landed) }

    func doc(_ uid: String) throws -> SyncDocState { try SyncMerge.docState(uid, in: view()) }
    func list(_ id: String) throws -> SyncListState { try SyncMerge.listState(id, in: view()) }
    func order(_ id: String) throws -> [String] { try SyncMerge.order(id, in: view()) }
}
/// 几台设备互相收齐
func exchange(_ all: Device...) throws {
    for d in all { for o in all where o !== d { try d.pull(o) } }
    let texts = try all.map { try dump($0.store) }
    for t in texts.dropFirst() { try need(t == texts[0], "收齐后各台不同") }
}

// ---------- 比对用的文字 ----------
func dumpItems(_ s: SyncMemoryStore) throws -> String {
    try s.all.map(\.record).sorted { $0.key < $1.key }.map { r in
        "\(r.key) \(r.t) \(r.d) \(r.b.map { "\($0.t),\($0.d)" } ?? "-") \(try SyncCodec.text(r.val))"
    }.joined(separator: "\n")
}
func dumpProjection(_ v: SyncView, _ s: SyncMemoryStore) throws -> String {
    var out: [String] = []
    func t(_ o: SyncObject?) throws -> String { try o.map(SyncCodec.text) ?? "-" }
    var uids: Set<ByteKey> = []
    for i in s.all {
        switch i.record.key.c {
        case "doc", "read", "pos", "heard", "flag", "rating", "member", "note", "ask", "pdfnote": uids.insert(ByteKey(i.owner))
        case "alias": uids.insert(ByteKey(i.record.key.k)); uids.insert(ByteKey(i.record.val["to"]!.string!))
        default: break
        }
    }
    for u in Set(uids.map { ByteKey(v.alias.canon($0.s)) }).sorted() {
        let d = try SyncMerge.docState(u.s, in: v), r = d.read
        out.append("文献 \(d.uid) 组 \(d.group) 在 \(d.present) 归档 \(try d.archived()) 清单 \(try d.lists())")
        out.append(" 状态 \(r.shown) \(r.s) \(r.p) \(r.r) \(r.z) \(r.e) 旗 \(d.flag ?? "-") 级 \(d.rating ?? -1) 朗读时间 \(d.speechTime(now: ten) ?? -1)")
        for k in SyncSpotKind.allCases { out.append(" \(k) \(try t(d.spot(k)?.val))") }
        for h in d.heard { out.append(" 听过 \(h.draft) \(h.ranges)") }
        for f in ["info", "lang", "mode"] + ["voice", "sect", "sedit"].flatMap({ n in d.fields(n).map { n + "." + $0 } }) { out.append(" \(f) \(try t(d.field(f)))") }
        for p in d.notes + d.turns { out.append(" \(p.c) \(p.id) \(p.shownText) \(try p.places.sorted { $0.key < $1.key }.map { try t($0.val) })") }
        for p in d.pdfSpots { out.append(" 批注 显示 \(p.shown.map { $0.id + "=" + $0.shownText }) 并入 \(p.hidden.map(\.id))") }
    }
    for l in try SyncMerge.lists(in: v) {
        out.append("清单 \(l.id) \(try t(l.field("name"))) \(l.p ?? -1) 说明 \(try t(l.field("note"))) 条件 \(try t(l.field("rule"))) 属性 \(l.attrs)")
        out.append(" 成员 \(try l.members().map { "\($0.uid) \($0.added) \($0.p ?? -1)" })")
        for x in try l.logs() { out.append(" 记录 \(x.id) \(try t(x.val))") }
        for c in try l.columns() { out.append(" 列 \(c.id) \(try t(c.made)) \(try c.cells.map { "\($0.uid) \(try t($0.val))" })") }
    }
    for r in try v.records(c: "pref", f: nil).sorted(by: { $0.key < $1.key }) { out.append("偏好 \(r.key.k) \(try t(SyncMerge.value(r.key, in: v)))") }
    for u in try SyncMerge.usage(in: v).sorted(by: { ($0.key.device, $0.key.day, $0.key.kind) < ($1.key.device, $1.key.day, $1.key.kind) }) { out.append("用量 \(u.key) \(u.n)") }
    return out.joined(separator: "\n")
}
func dump(_ s: SyncMemoryStore) throws -> String { try dumpItems(s) + "\n====\n" + dumpProjection(SyncView(s), s) }
func firstDifference(_ a: String, _ b: String) -> String {
    let x = a.components(separatedBy: "\n"), y = b.components(separatedBy: "\n")
    for i in 0..<max(x.count, y.count) where i >= x.count || i >= y.count || x[i] != y[i] { return "第 \(i) 行\n  \(i < x.count ? x[i] : "（无）")\n  \(i < y.count ? y[i] : "（无）")" }
    return "相同"
}

// ---------- 常用的值 ----------
func noteMade(_ doc: String, _ text: String, _ created: Int64, kind: String = "me") -> SyncObject {
    ["doc": .str(doc), "kind": .str(kind), "created": .int(created), "text": .str(text), "anchor": ["b": 3, "q": "引文", "t": "段首", "draft": "9c41d07be2aa5f10"]]
}
func pdfMade(_ doc: String, _ page: Int64, _ rect: [Int64], _ created: Int64) -> SyncObject {
    ["doc": .str(doc), "page": .int(page), "rects": [.arr(rect.map { .int($0) })], "color": "yellow", "text": "标的原文", "created": .int(created)]
}
