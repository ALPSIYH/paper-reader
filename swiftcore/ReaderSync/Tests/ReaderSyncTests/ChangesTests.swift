import XCTest
@testable import ReaderSync

/// 收下一批之后只重算 `receive` 指出的文献与清单，与全部重算的结果相同（条文 3.3、7.6）
final class ChangesTests: XCTestCase {
    private func docText(_ u: String, _ v: SyncView) throws -> String? {
        let d = try SyncMerge.docState(u, in: v), r = d.read
        return try [d.group.joined(separator: " "), "\(d.present) \(d.archived()) \(d.lists())", "\(r.shown) \(r.p) \(r.r) \(d.flag ?? "-") \(d.rating ?? -1)",
                    SyncSpotKind.allCases.map { try d.spot($0).map { try SyncCodec.text($0.val) } ?? "-" }.joined(separator: " "), d.heard.map { "\($0.draft) \($0.ranges)" }.joined(),
                    ["info", "voice.deepseek"].map { try d.field($0).map(SyncCodec.text) ?? "-" }.joined(separator: " "),
                    (d.notes + d.turns).map { "\($0.id) \($0.shownText)" }.joined(separator: " "), d.pdfSpots.map { "\($0.shown.map { $0.id + $0.shownText }) \($0.hidden.map(\.id))" }.joined()].joined(separator: "\n")
    }
    private func listText(_ l: String, _ v: SyncView) throws -> String {
        let s = try SyncMerge.listState(l, in: v)
        return try "\(s.exists) \(s.field("name").map(SyncCodec.text) ?? "-") \(s.field("note").map(SyncCodec.text) ?? "-") \(s.members().map { "\($0.uid) \($0.added) \($0.p ?? -1)" }) \(s.logs().map(\.id)) \(s.columns().map(\.id))"
    }
    func test只重算指出的_与全部重算相同() {
        seeds("受影响的", 600) { _, g in
            var world = World(World.devices(3, &g), &g)
            let base = Device("mac0000000000ff")
            var docs: [ByteKey: String] = [:], lists: [ByteKey: String] = [:], seen: [String: Int] = [:]
            for _ in 0..<12 {
                for _ in 0..<(1 + g.upTo(8)) { _ = try world.step(g.upTo(3), &g) }
                if g.chance(40) { let a = g.pick(world.devices), b = g.pick(world.devices); if a !== b { try a.pull(b) } }
                var batch: [SyncRecord] = []
                for d in world.devices where g.chance(70) { let r = d.records; batch += r[(seen[d.id] ?? 0)...]; seen[d.id] = r.count }
                // 有时分两批收，再把指出的合起来
                let cut = g.upTo(batch.count + 1)
                var c = try base.store.receive(Array(batch[..<cut]))
                c.add(try base.store.receive(Array(batch[cut...])))
                let v = try base.view()
                for u in c.docs { docs[ByteKey(v.alias.canon(u))] = try self.docText(u, v) }
                for l in c.lists { lists[ByteKey(l)] = try self.listText(l, v) }
                for u in World.uids {
                    let k = ByteKey(v.alias.canon(u)), now = try self.docText(u, v)
                    let had = docs[k]
                    // 从没收到过它的任何内容的，业务表里没有这一行
                    if had == nil, try v.alias.group(of: u).allSatisfy({ try v.records(owner: $0).isEmpty }) { continue }
                    try need(had == now, "\(u) 该重算而没有指出：\n\(had ?? "无")\n应为\n\(now ?? "无")")
                }
                for l in try SyncMerge.lists(in: v).map(\.id) + lists.keys.map(\.s) { try need(lists[ByteKey(l)] == self.listText(l, v), "\(l) 该重算而没有指出") }
            }
        }
    }
    func test没有变化的不指出() throws {
        let a = Device("mac00000000000a"), b = Device("ios00000000000b")
        try a.w.write(SyncKey("flag", "paper:a", "v"), ["color": "red"], at: ten)
        XCTAssertEqual(try b.store.receive(a.records), SyncChanges(keys: [SyncKey("flag", "paper:a", "v")], docs: ["paper:a"], lists: []))
        XCTAssertEqual(try b.store.receive(a.records), SyncChanges())
    }
}
