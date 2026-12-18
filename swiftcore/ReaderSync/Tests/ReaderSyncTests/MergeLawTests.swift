import XCTest
@testable import ReaderSync

/// A4：每个合并函数满足交换、结合、重复无影响；另用手写的例子核对五种规则各自的结果
final class MergeLawTests: XCTestCase {
    // 时间、设备、内容都从很小的范围里取，使「时间相同」「设备也相同」经常出现
    private func stamp(_ g: inout SeededRandom) -> SyncStamp { g.chance(20) ? .zero : SyncStamp(Int64(g.upTo(3)), g.pick(["mac1", "ios1", "mac2"])) }
    private func value(_ key: SyncKey, _ g: inout SeededRandom) -> SyncObject {
        var v: SyncObject
        switch SyncCatalog.current.field(key)!.rule {
        case .newest: v = g.chance(20) ? .cleared : ["text": .str(g.pick(["甲", "乙", "é", "e\u{301}", ""]))]
        case .bounded: v = ["on": .int(Int64(g.upTo(2))), "cut": stamp(&g).json]
        case .epoch:
            v = ["e": stamp(&g).json, "s": .str(g.pick(["unread", "reading", "done"])), "p": .int(Int64(g.upTo(4))), "r": .int(Int64(g.upTo(3))), "z": .int(Int64(g.upTo(3)))]
        case .union:
            let r = (0..<g.upTo(4)).map { _ -> [Int64] in let a = Int64(g.upTo(12)); return [a, a + Int64(g.upTo(4))] }
            v = ["ranges": SyncMerge.json(SyncMerge.mergeRanges(r))]
        case .largest: v = ["n": .int(Int64(g.upTo(4)))]
        }
        if g.chance(30) { v["later"] = .int(Int64(g.upTo(3))) }      // 不认得的子字段
        return v
    }

    func testA4_交换结合重复() {
        let keys = [SyncKey("flag", "u", "v"), SyncKey("note", "n", "text"), SyncKey("doc", "u", "is"), SyncKey("doc", "u", "arch"), SyncKey("read", "u", "st"),
                    SyncKey("heard", "u", "r.d1"), SyncKey("usage", "mac1/2026-12-15/ds_in", "n"), SyncKey("doc", "u", "opened")]
        seeds("A4", 3000) { _, g in
            for key in keys {
                func one() -> SyncRecord {
                    SyncRecord(key, t: Int64(g.upTo(3)), d: g.pick(["mac1", "ios1"]), b: key.f == "text" && g.chance(50) ? self.stamp(&g) : nil, val: self.value(key, &g))
                }
                for _ in 0..<8 {
                    let a = one(), b = one(), c = one()
                    let ab = SyncMerge.join(a, b)
                    try need(ab == SyncMerge.join(b, a), "\(key) 交换不成立")
                    try need(SyncMerge.join(ab, c) == SyncMerge.join(a, SyncMerge.join(b, c)), "\(key) 结合不成立")
                    try need(SyncMerge.join(a, a) == a, "\(key) 自己并自己变了")
                    try need(SyncMerge.join(ab, a) == ab && SyncMerge.join(ab, b) == ab, "\(key) 重复收到变了")
                }
            }
        }
    }

    private func rec(_ c: String, _ f: String, _ t: Int64, _ d: String, _ v: SyncObject) -> SyncRecord { SyncRecord(SyncKey(c, "u", f), t: t, d: d, val: v) }

    func testA4_取新依次比时间_设备_字节() {
        let red = rec("flag", "v", 5, "ios1", ["color": "red"]), blue = rec("flag", "v", 6, "ios1", ["color": "blue"])
        XCTAssertEqual(SyncMerge.join(red, blue), blue)
        XCTAssertEqual(SyncMerge.join(rec("flag", "v", 6, "mac1", ["color": "red"]), blue).d, "mac1")
        XCTAssertEqual(SyncMerge.join(rec("flag", "v", 6, "ios1", ["color": "red"]), blue).val, ["color": "red"])
    }
    func testA4_带界恢复后仍留着较大的界限() {
        let gone = rec("doc", "is", 50, "mac1", ["on": 0, "cut": [50, "mac1"]]), back = rec("doc", "is", 60, "ios1", ["on": 1, "cut": [0, ""]])
        XCTAssertEqual(SyncMerge.join(gone, back).val, ["on": 1, "cut": [50, "mac1"]])
        XCTAssertEqual(SyncMerge.join(gone, back).stamp, SyncStamp(60, "ios1"))
    }
    func testA4_纪元() {
        func st(_ t: Int64, _ d: String, _ e: SyncStamp, _ s: String, _ p: Int64, _ r: Int64 = 0, _ z: Int64 = 0) -> SyncRecord {
            rec("read", "st", t, d, ["e": e.json, "s": .str(s), "p": .int(p), "r": .int(r), "z": .int(z)])
        }
        // 纪元不同：状态与进度取纪元较大的一条，r、z 不分纪元取大，外层取较大的
        let x = SyncMerge.join(st(10, "mac1", SyncStamp(10, "mac1"), "done", 100), st(20, "ios1", .zero, "reading", 40, 7, 8))
        XCTAssertEqual(x, st(20, "ios1", SyncStamp(10, "mac1"), "done", 100, 7, 8))
        // 纪元相同：状态取较高，进度取较大
        XCTAssertEqual(SyncMerge.join(st(10, "mac1", .zero, "reading", 30), st(20, "ios1", .zero, "unread", 50)), st(20, "ios1", .zero, "reading", 50))
        // 毫秒相同时比设备编号
        XCTAssertEqual(SyncMerge.join(st(10, "mac1", SyncStamp(10, "mac1"), "done", 100), st(10, "ios1", SyncStamp(10, "ios1"), "unread", 0)).val["s"], "done")
    }
    func testA4_取大() {
        XCTAssertEqual(SyncMerge.join(rec("usage", "n", 9, "mac1", ["n": 5]), rec("usage", "n", 3, "mac1", ["n": 8])).val, ["n": 8])
    }
}
