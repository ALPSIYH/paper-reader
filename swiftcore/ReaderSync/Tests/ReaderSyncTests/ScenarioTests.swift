import XCTest
@testable import ReaderSync

/// 条文 9.1 的 A5 至 A20。期望值写自条文
final class ScenarioTests: XCTestCase {
    let mac = Device("mac00000000000a"), ios = Device("ios00000000000b"), mac2 = Device("mac00000000000c")
    let pdf = "pdf:" + String(repeating: "1", count: 32)
    let L = "pl_aaaaaaaaaa"

    private func makeList(_ d: Device, _ id: String, _ uids: [String], at: Int64) throws {
        try d.w.write(SyncKey("list", id, "made"), ["created": .int(at)], at: at)
        try d.w.write(SyncKey("list", id, "name"), ["name": "原名"], at: at)
        for u in uids { try d.w.addMember(id, u, added: at, at: at) }
    }
    private func addNote(_ d: Device, _ id: String, _ uid: String, _ text: String, at: Int64) throws { try d.w.write(SyncKey("note", id, "made"), noteMade(uid, text, at), at: at) }
    private func setText(_ d: Device, _ id: String, _ text: String, base: SyncStamp? = nil, at: Int64) throws {
        try d.w.write(SyncKey("note", id, "text"), ["text": .str(text)], base: base, at: at)
    }
    private func seen(_ d: Device, _ id: String) -> SyncStamp? { d.store.item(SyncKey("note", id, "text"))?.landed?.stamp }
    private func lost(_ d: Device) -> [String] { d.store.lost.map { $0.record.val["text"]!.string! }.sorted() }

    // ---------- 时钟 ----------
    func testA5_慢90秒的设备看见后修改_后改的胜() throws {
        ios.skew = -90_000
        try mac.w.write(SyncKey("flag", pdf, "v"), ["color": "red"], at: mac.clock(ten))
        try addNote(mac, "n_1", pdf, "原文", at: mac.clock(ten))
        try setText(mac, "n_1", "电脑改的", at: mac.clock(ten))
        try makeList(mac, L, [pdf], at: mac.clock(ten))
        try exchange(mac, ios)
        let now = ten + 1000
        try ios.w.write(SyncKey("flag", pdf, "v"), ["color": "blue"], at: ios.clock(now))
        try setText(ios, "n_1", "手机改的", base: seen(ios, "n_1"), at: ios.clock(now))
        try ios.w.write(SyncKey("list", L, "name"), ["name": "手机起的名"], at: ios.clock(now))
        try exchange(mac, ios)
        for d in [mac, ios] {
            XCTAssertEqual(try d.doc(pdf).flag, "blue")
            XCTAssertEqual(try d.doc(pdf).notes.map(\.shownText), ["手机改的"])
            XCTAssertEqual(try d.list(L).field("name"), ["name": "手机起的名"])
        }
    }

    func testA6_快10天的设备_看见后每一步都生效_没看见就改的按时间() throws {
        ios.skew = 10 * day
        try makeList(ios, L, [pdf], at: ios.clock(ten))
        try addNote(ios, "n_1", pdf, "原文", at: ios.clock(ten))
        try setText(ios, "n_1", "手机改的", at: ios.clock(ten))
        try ios.w.read(pdf, state: "done", progress: 100, at: ios.clock(ten))
        try ios.w.write(SyncKey("pos", pdf, "text"), ["b": 9, "total": 10, "draft": "d", "q": "x"], at: ios.clock(ten))
        // 没看见就改：按时间，快的那台胜
        try mac.w.write(SyncKey("flag", pdf, "v"), ["color": "red"], at: mac.clock(ten + 1000))
        try ios.w.write(SyncKey("flag", pdf, "v"), ["color": "blue"], at: ios.clock(ten))
        try exchange(mac, ios)
        XCTAssertEqual(try mac.doc(pdf).flag, "blue")
        // 看见后依次改，每一步两端都生效
        var now = ten + minute
        func step(_ what: String, _ act: (Int64) throws -> Void, _ holds: (Device) throws -> Bool) throws {
            now += 1000
            try act(mac.clock(now))
            try exchange(mac, ios)
            for d in [mac, ios] { XCTAssertTrue(try holds(d), "\(what)，在 \(d.id)") }
        }
        try step("改文字", { try self.setText(self.mac, "n_1", "电脑改的", base: self.seen(self.mac, "n_1"), at: $0) }) { try $0.doc(self.pdf).notes.map(\.shownText) == ["电脑改的"] }
        try step("删除", { try self.mac.w.delete("note", "n_1", at: $0) }) { try $0.doc(self.pdf).notes.isEmpty }
        try step("归档", { try self.mac.w.archive(self.pdf, true, at: $0) }) { try $0.doc(self.pdf).archived() && $0.order(self.L).isEmpty }
        try step("标为未读", { try self.mac.w.read(self.pdf, state: "unread", progress: 0, resetAt: $0, at: $0) }) {
            let d = try $0.doc(self.pdf)
            return d.read.shown == "unread" && d.read.p == 0 && d.spot(.text) == nil
        }
        try step("重新加入清单", { try self.mac.w.addMember(self.L, self.pdf, added: $0, at: $0) }) { try $0.order(self.L) == [self.pdf] && !$0.doc(self.pdf).archived() }
        try step("移出清单", { try self.mac.w.removeMember(self.L, self.pdf, at: $0) }) { try $0.order(self.L).isEmpty }
    }

    func testA7_时间相同设备不同_各台取同一条() throws {
        try mac.w.write(SyncKey("flag", pdf, "v"), ["color": "red"], at: ten)
        try ios.w.write(SyncKey("flag", pdf, "v"), ["color": "blue"], at: ten)
        try exchange(mac, ios)
        // 设备编号按字节排，mac 大于 ios
        for d in [mac, ios] { XCTAssertEqual(try d.doc(pdf).flag, "red") }
    }

    func testA8_慢钟的设备看见清单删除后重新加入_清单恢复() throws {
        ios.skew = -90_000
        try makeList(mac, L, ["paper:a", "paper:b"], at: ten - hour)
        try exchange(mac, ios)
        try mac.w.write(SyncKey("list", L, "is"), ["on": 0], at: ten)
        try exchange(mac, ios)
        XCTAssertFalse(try ios.list(L).exists)
        try ios.w.addMember(L, "paper:c", added: ios.clock(ten + 1000), at: ios.clock(ten + 1000))
        try exchange(mac, ios)
        for d in [mac, ios] { XCTAssertTrue(try d.list(L).exists); XCTAssertEqual(try d.order(L), ["paper:c"]) }
    }

    // ---------- A9：条文 5.10 的各例 ----------
    func testA9_1_读完后另一端离线卷动_仍是读完() throws {
        try mac.w.read(pdf, state: "done", progress: 100, at: ten)
        try ios.w.read(pdf, state: "reading", progress: 40, at: ten + 5 * minute)
        try exchange(mac, ios)
        for d in [mac, ios] { XCTAssertEqual(try d.doc(pdf).read.shown, "done"); XCTAssertEqual(try d.doc(pdf).read.p, 100) }
    }
    func testA9_2_标为未读后另一端离线读到96_是读完() throws {
        try mac.w.read(pdf, state: "reading", progress: 40, at: ten - hour)
        try exchange(mac, ios)
        try mac.w.read(pdf, state: "unread", progress: 0, resetAt: ten, at: ten)
        try ios.w.read(pdf, state: "done", progress: 96, at: ten + 5 * minute)
        try exchange(mac, ios)
        for d in [mac, ios] {
            let r = try d.doc(pdf).read
            XCTAssertEqual(r.shown, "done"); XCTAssertEqual(r.p, 96); XCTAssertEqual(r.e, SyncStamp(ten + 5 * minute, ios.id))
        }
    }
    func testA9_3与4_删清单后另一端加文献则恢复_只改名不恢复() throws {
        let other = "pl_bbbbbbbbbb"
        for l in [L, other] { try makeList(mac, l, ["paper:a", "paper:b"], at: ten - hour) }
        try exchange(mac, ios)
        for l in [L, other] { try ios.w.write(SyncKey("list", l, "is"), ["on": 0], at: ten) }
        for u in ["paper:c", "paper:d"] { try mac.w.addMember(L, u, added: ten + 10 * minute, at: ten + 10 * minute) }
        try mac.w.write(SyncKey("list", other, "name"), ["name": "改名"], at: ten + 10 * minute)
        try exchange(mac, ios)
        for d in [mac, ios] {
            XCTAssertEqual(try d.order(L), ["paper:c", "paper:d"])
            XCTAssertEqual(try d.list(L).field("name"), ["name": "原名"])
            XCTAssertFalse(try d.list(other).exists)
        }
    }
    func testA9_5_三份清单里的文献归档后加进一份_只在这一份() throws {
        let ls = [L, "pl_bbbbbbbbbb", "pl_cccccccccc"]
        for l in ls { try makeList(mac, l, [pdf], at: ten) }
        try mac.w.archive(pdf, true, at: ten + hour)
        XCTAssertTrue(try mac.doc(pdf).archived())
        try mac.w.addMember(ls[1], pdf, added: ten + 3 * day, at: ten + 3 * day)
        try exchange(mac, ios)
        for d in [mac, ios] { XCTAssertFalse(try d.doc(pdf).archived()); XCTAssertEqual(try d.doc(pdf).lists(), [ls[1]]) }
    }
    func testA9_6_手机快3分钟_电脑看见后删除生效_时间比那条大1() throws {
        ios.skew = 3 * minute
        try addNote(mac, "n_1", pdf, "原文", at: ten - hour)
        try exchange(mac, ios)
        try setText(ios, "n_1", "改过", at: ios.clock(ten))
        try exchange(mac, ios)
        try mac.w.delete("note", "n_1", at: ten + 2 * minute)
        XCTAssertEqual(mac.store.get0("note", "n_1", "is")?.t, ten + 3 * minute + 1)
        try exchange(mac, ios)
        for d in [mac, ios] { XCTAssertTrue(try d.doc(pdf).notes.isEmpty) }
    }
    func testA9_7_移除文献_另一端较早加的笔记使它恢复_旧笔记不回来() throws {
        try addNote(mac, "n_old", pdf, "旧笔记", at: ten - day)
        try exchange(mac, ios)
        try addNote(ios, "n_new", pdf, "新笔记", at: ten - 10 * minute)
        try mac.w.remove(pdf, at: ten)
        XCTAssertFalse(try mac.doc(pdf).present)
        try exchange(mac, ios)
        for d in [mac, ios] { XCTAssertTrue(try d.doc(pdf).present); XCTAssertEqual(try d.doc(pdf).notes.map(\.id), ["n_new"]) }
    }

    // ---------- 笔记、归档、次序 ----------
    func testA10_同一条笔记的删与改() throws {
        for (i, first) in ["删", "改", "同时删"].enumerated() {
            let id = "n_\(i)"
            try addNote(mac, id, pdf, "原文", at: ten - hour)
            try exchange(mac, ios)
            switch first {
            case "删": try mac.w.delete("note", id, at: ten); try setText(ios, id, "后改", at: ten + 1000)
            case "改": try setText(ios, id, "先改", at: ten); try mac.w.delete("note", id, at: ten + 1000)
            default: try mac.w.delete("note", id, at: ten); try ios.w.delete("note", id, at: ten)
            }
            try exchange(mac, ios)
            for d in [mac, ios] { XCTAssertEqual(try d.doc(pdf).notes.filter { $0.id == id }.map(\.shownText), first == "删" ? ["后改"] : [], first) }
        }
    }

    func testA11_归档与加入清单() throws {
        // 归档后另一端加入清单：取消归档
        try mac.w.archive("paper:a", true, at: ten)
        try makeList(ios, L, ["paper:a"], at: ten + 1000)
        // 加入清单后另一端归档：归档
        try ios.w.addMember(L, "paper:b", added: ten, at: ten)
        try mac.w.archive("paper:b", true, at: ten + 1000)
        // 归档、取消归档，旧的成员记录晚到：旧成员不回来
        try ios.w.addMember(L, "paper:c", added: ten - hour, at: ten - hour)
        try mac.w.archive("paper:c", true, at: ten)
        try mac.w.archive("paper:c", false, at: ten + 1000)
        try exchange(mac, ios)
        for d in [mac, ios] {
            XCTAssertFalse(try d.doc("paper:a").archived())
            XCTAssertTrue(try d.doc("paper:b").archived())
            XCTAssertFalse(try d.doc("paper:c").archived())
            XCTAssertEqual(try d.order(L), ["paper:a"])
        }
    }

    func testA12_次序() throws {
        let five = ["paper:1", "paper:2", "paper:3", "paper:4", "paper:5"]
        try makeList(mac, L, five, at: ten)
        try exchange(mac, ios)
        XCTAssertEqual(try ios.order(L), five)
        try mac.w.reorder(L, ["paper:5", "paper:4", "paper:3", "paper:2", "paper:1"], at: ten + 1000)
        try ios.w.reorder(L, ["paper:2", "paper:1", "paper:3", "paper:4", "paper:5"], at: ten + 2000)
        try exchange(mac, ios)
        // 逐篇取新：1、2 两篇取手机后改的，4、5 取电脑的；1 在第 2 位、2 在第 1 位、5 在第 1 位、4 在第 2 位、3 不动
        XCTAssertEqual(try mac.list(L).members().map(\.p), [1_000_000, 1_000_000, 2_000_000, 2_000_000, 3_000_000])
        XCTAssertEqual(try mac.order(L), ["paper:2", "paper:5", "paper:1", "paper:4", "paper:3"])
        // 落库后再编码等于原值，且次序唯一
        let ps = try mac.list(L).members().map(\.p), db = SyncOrder.landing(ps)
        XCTAssertEqual(db.map(SyncOrder.encode), ps.map { $0! })
        XCTAssertEqual(db, db.sorted()); XCTAssertEqual(Set(db).count, 5)
        // 在 p 相同的两篇之间交换：生效，而且写得出去
        let before = mac.records.count
        try mac.w.reorder(L, ["paper:5", "paper:2", "paper:1", "paper:4", "paper:3"], at: ten + 3000)
        XCTAssertGreaterThan(mac.records.count, before)
        try exchange(mac, ios)
        for d in [mac, ios] {
            XCTAssertEqual(try d.order(L), ["paper:5", "paper:2", "paper:1", "paper:4", "paper:3"])
            XCTAssertEqual(try d.list(L).members().map(\.p), [1, 2, 3, 4, 5].map { $0 * 1_000_000 })
        }
        // 只对数值变了的写
        XCTAssertEqual(SyncOrder.changes(from: [("a", 1), ("b", 5), ("c", 9)], to: ["a", "c", "b"]).map { "\($0.uid)\($0.p)" }, ["c5", "b9"])
    }
    func testA12_两端各加一篇得到相同的次序值() throws {
        try makeList(mac, L, ["paper:1"], at: ten)
        try exchange(mac, ios)
        try mac.w.addMember(L, "paper:m", added: ten + 2000, at: ten + 2000)
        try ios.w.addMember(L, "paper:z", added: ten + 1000, at: ten + 1000)
        try exchange(mac, ios)
        // p 相同时按加入时间
        for d in [mac, ios] {
            XCTAssertEqual(try d.order(L), ["paper:1", "paper:z", "paper:m"])
            XCTAssertEqual(try d.list(L).members().map(\.p), [1_000_000, 2_000_000, 2_000_000])
        }
    }
    func testA12_落库的数值往返() {
        for p in [Int64(1), 333_333, 1_000_001, 2_500_000, 999_999_999_999] { XCTAssertEqual(SyncOrder.landing([p, p, p]).map(SyncOrder.encode), [p, p, p]) }
        XCTAssertEqual(SyncOrder.landing([1_000_000, nil, nil]), [1, 2, 3])
        XCTAssertEqual(SyncOrder.next(after: [1_000_000, nil, 4_500_000]), 5_500_000)
        XCTAssertEqual(SyncOrder.next(after: []), 1_000_000)
    }

    // ---------- 听过、用量 ----------
    func testA13_听过的范围() throws {
        func hear(_ d: Device, _ draft: String, _ r: [[Int64]], _ at: Int64) throws { try d.w.write(SyncKey("heard", pdf, "r." + draft), ["ranges": SyncMerge.json(r)], at: at) }
        try hear(mac, "d1", [[0, 3], [10, 20], [40, 41]], ten)
        try hear(ios, "d1", [[4, 6], [12, 15], [19, 25], [43, 44]], ten)       // 相邻、含于对方、重叠、隔一个
        try hear(ios, "d2", [[100, 101]], ten)
        try exchange(mac, ios)
        for d in [mac, ios] {
            let h = try d.doc(pdf).heard
            XCTAssertEqual(h.map(\.draft), ["d1", "d2"])
            XCTAssertEqual(h.map(\.ranges), [[[0, 6], [10, 25], [40, 41], [43, 44]], [[100, 101]]])
        }
    }

    func testA14_用量() throws {
        let kind = "ds_in", d1 = "2026-12-15"
        func put(_ d: Device, _ n: Int64) throws { try d.w.write(SyncUsage.key(device: d.id, day: d1, kind: kind), ["n": .int(n)], at: 1); d.flush() }
        func others(_ d: Device) throws -> [Int64] { try SyncMerge.usage(in: d.view()).filter { $0.key.device != d.id && $0.key.kind == kind }.map(\.n) }
        // 旧记录晚到、重复
        try put(mac, 100); try put(mac, 150)
        try ios.take([mac.records[1]]); try ios.take([mac.records[0]]); try ios.take(mac.records + mac.records)
        XCTAssertEqual(SyncUsage.shown(local: 30, base: 0, others: try others(ios)), 180)
        // 换设备编号：基数 150 已由旧编号写出，再用 20，新编号只写 20
        let renamed = Device("mac00000000000e")
        try renamed.take(mac.records)
        var local: Int64 = 150
        let base: Int64 = 150
        local += 20
        XCTAssertEqual(SyncUsage.outgoing(local: local, base: base), 20)
        try put(renamed, SyncUsage.outgoing(local: local, base: base))
        try ios.take(renamed.records)
        XCTAssertEqual(try others(ios).reduce(0, +), 170)
        XCTAssertEqual(SyncUsage.shown(local: local, base: base, others: try others(renamed)), 170)
        // 库还原到 155（换编号之后用了 5 的时候）：补回再接着用 7
        local = SyncUsage.restored(local: 155, written: 20, base: base)
        XCTAssertEqual(local, 170)
        local += 7
        try put(renamed, SyncUsage.outgoing(local: local, base: base))
        try ios.take(renamed.records)
        XCTAssertEqual(try others(ios).reduce(0, +), 177)
        // 手机的历史只有月合计
        XCTAssertTrue(SyncUsage.covers(day: "2026-12", month: "2026-12")); XCTAssertTrue(SyncUsage.covers(day: "2026-12-15", month: "2026-12"))
        XCTAssertFalse(SyncUsage.covers(day: "2026-11-30", month: "2026-12"))
    }

    // ---------- 别名 ----------
    func testA15_成链成环_先到后到_指错再改正() throws {
        let A = "paper:a", B = "paper:b", text = "text:" + String(repeating: "2", count: 32)
        try mac.w.write(SyncKey("flag", pdf, "v"), ["color": "red"], at: ten)
        try addNote(mac, "n_pdf", pdf, "pdf 名下", at: ten)
        try addNote(ios, "n_text", text, "text 名下", at: ten)
        try addNote(ios, "n_b", B, "另一篇", at: ten)
        // 成链：text 到 pdf 到 A
        try ios.w.write(SyncKey("alias", text, "to"), ["to": .str(pdf)], at: ten + 1000)
        try mac.w.write(SyncKey("alias", pdf, "to"), ["to": .str(A)], at: ten + 1000)
        let all = mac.records + ios.records, alias = all.filter { $0.key.c == "alias" }, rest = all.filter { $0.key.c != "alias" }
        let first = Device("mac000000000011"), last = Device("mac000000000012")
        for r in alias + rest { try first.take([r]) }
        for r in rest.reversed() + alias.reversed() { try last.take([r]) }
        XCTAssertEqual(try dump(first.store), try dump(last.store))
        for u in [A, pdf, text] {
            XCTAssertEqual(try first.doc(u).notes.map(\.id), ["n_pdf", "n_text"])
            XCTAssertEqual(try first.doc(u).flag, "red")
            XCTAssertEqual(try first.doc(u).uid, A)
        }
        // 成环：书库把 A 改名为 B 又改回来
        func aliases(_ l: [(String, String)]) -> SyncAlias { SyncAlias(l.map { SyncRecord(SyncKey("alias", $0.0, "to"), t: 1, d: "mac1", val: ["to": .str($0.1)]) }) }
        let ring = aliases([(pdf, B), (B, A), (A, B)])
        for u in [A, B, pdf] { XCTAssertEqual(ring.canon(u), A); XCTAssertEqual(ring.group(of: u), [A, B, pdf]) }
        func find(_ folders: String...) -> String? { ring.libraryFolder(of: pdf) { u in folders.first { SyncID.paper($0) == u } } }
        XCTAssertEqual(find("b"), "b")          // 归一结果是 a，而书库现有的是 b
        XCTAssertEqual(find("b", "a"), "a")
        XCTAssertNil(find("c"))
        // 指错：把 B 那篇指成了 A，再改正。改正可以另指，也可以指回自己
        try mac.take(ios.records); try ios.take(mac.records)
        try mac.w.write(SyncKey("alias", B, "to"), ["to": .str(A)], at: ten + 2000)
        try exchange(mac, ios)
        XCTAssertEqual(try ios.doc(A).notes.map(\.id), ["n_b", "n_pdf", "n_text"])
        try ios.w.write(SyncKey("alias", B, "to"), ["to": .str(B)], at: ten + 3000)
        try exchange(mac, ios)
        for d in [mac, ios] { XCTAssertEqual(try d.doc(A).notes.map(\.id), ["n_pdf", "n_text"]); XCTAssertEqual(try d.doc(B).notes.map(\.id), ["n_b"]) }
    }

    /// 指错期间本机写的仍记在自己的 uid 名下，改正后跟着它走（条文 3.3：归一只在算投影时做，不改键）
    func testA15_指错期间写的_改正后归回原处() throws {
        let A = "paper:a", B = "paper:b"
        try mac.w.write(SyncKey("alias", B, "to"), ["to": .str(A)], at: ten)
        try mac.w.write(SyncKey("flag", B, "v"), ["color": "red"], at: ten + 1)
        try mac.w.write(SyncKey("pos", B, "text"), ["b": 7], at: ten + 1)
        try mac.w.read(B, state: "reading", progress: 30, at: ten + 1)
        try mac.w.addMember(L, B, added: ten + 1, at: ten + 1)
        try mac.w.write(SyncKey("list", L, "made"), ["created": 1], at: ten + 1)
        try addNote(mac, "n_1", B, "写在 B 上", at: ten + 1)
        try exchange(mac, ios)
        for d in [mac, ios] { XCTAssertEqual(try d.doc(A).flag, "red"); XCTAssertEqual(try d.order(L), [A]) }
        try ios.w.write(SyncKey("alias", B, "to"), ["to": .str(B)], at: ten + 2)
        try exchange(mac, ios)
        for d in [mac, ios] {
            let a = try d.doc(A), b = try d.doc(B)
            XCTAssertNil(a.flag); XCTAssertNil(a.spot(.text)); XCTAssertEqual(a.read.p, 0); XCTAssertTrue(a.notes.isEmpty)
            XCTAssertEqual(b.flag, "red"); XCTAssertEqual(b.spot(.text)?.val["b"], 7); XCTAssertEqual(b.read.p, 30); XCTAssertEqual(b.notes.count, 1)
            XCTAssertEqual(try d.order(L), [B])
        }
    }

    // ---------- 长文字 ----------
    func testA16_两端离线改同一条_取新_落败的另存() throws {
        try addNote(mac, "n_1", pdf, "原文", at: ten - hour)
        try exchange(mac, ios)
        try setText(mac, "n_1", "电脑的", at: ten); try setText(ios, "n_1", "手机的", at: ten + 1000)
        try exchange(mac, ios)
        for d in [mac, ios] { XCTAssertEqual(try d.doc(pdf).notes.map(\.shownText), ["手机的"]); XCTAssertEqual(lost(d), ["电脑的"]) }
    }
    func testA16_连存两次后被取代_只存最后一次_看过再改的不存() throws {
        try addNote(mac, "n_1", pdf, "原文", at: ten - hour)
        try setText(mac, "n_1", "第一版", at: ten - hour)
        try exchange(mac, ios)
        // 手机看过第一版后连存两次
        let base = seen(ios, "n_1")
        try setText(ios, "n_1", "手机一", base: base, at: ten)
        try setText(ios, "n_1", "手机二", base: seen(ios, "n_1"), at: ten + 1000)
        XCTAssertEqual(ios.store.own(SyncKey("note", "n_1", "text"))?.record.b, base)     // 连续保存，b 不变
        try exchange(mac, ios)
        for d in [mac, ios] { XCTAssertEqual(lost(d), []) }
        // 两端各自再改，手机先连存两次，被没看过它的电脑取代
        try setText(ios, "n_1", "手机三", base: seen(ios, "n_1"), at: ten + 2000)
        try setText(ios, "n_1", "手机四", base: seen(ios, "n_1"), at: ten + 3000)
        try setText(mac, "n_1", "电脑终", base: seen(mac, "n_1"), at: ten + 4000)
        try exchange(mac, ios)
        for d in [mac, ios] { XCTAssertEqual(try d.doc(pdf).notes.map(\.shownText), ["电脑终"]); XCTAssertEqual(lost(d), ["手机四"]) }
    }
    func testA16_编辑途中读入对方的新文字再保存() throws {
        try addNote(mac, "n_1", pdf, "原文", at: ten - hour)
        try setText(ios, "n_1", "手机早的", at: ten - hour)
        try exchange(mac, ios)
        let loaded = seen(mac, "n_1")                       // 电脑打开编辑
        try setText(ios, "n_1", "手机新的", base: nil, at: ten)
        try exchange(mac, ios)                              // 编辑途中读入
        try setText(mac, "n_1", "电脑保存的", base: loaded, at: ten + 1000)
        XCTAssertEqual(lost(mac), ["手机新的"])
        try exchange(mac, ios)
        XCTAssertEqual(lost(ios), ["手机新的"])
        XCTAssertEqual(try ios.doc(pdf).notes.map(\.shownText), ["电脑保存的"])
    }
    func testA16_三台接力修改_谁都不存() throws {
        try addNote(mac, "n_1", pdf, "原文", at: ten - hour)
        let order = [mac, ios, mac2]
        for (i, d) in order.enumerated() {
            try exchange(mac, ios, mac2)
            try setText(d, "n_1", "第\(i)棒", base: seen(d, "n_1"), at: ten + Int64(i) * 1000)
        }
        try exchange(mac, ios, mac2)
        let late = Device("ios000000000011")
        try late.take(mac2.records + ios.records + mac.records)
        for d in order + [late] { XCTAssertEqual(lost(d), []); XCTAssertEqual(try d.doc(pdf).notes.map(\.shownText), ["第2棒"]) }
    }
    func testA16_清单已删_另一端改过的说明另存_清单不恢复() throws {
        for late in [false, true] {
            let a = Device("mac000000000021"), b = Device("ios000000000022")
            try makeList(a, L, ["paper:a"], at: ten - hour)
            try exchange(a, b)
            try a.w.write(SyncKey("list", L, "is"), ["on": 0], at: ten)
            try b.w.write(SyncKey("list", L, "note"), ["text": "新说明", "at": .int(ten)], at: ten + 1000)
            let new = a.records + b.records
            let c = Device("mac000000000023")
            for r in late ? new.reversed() : new { try c.take([r]) }
            XCTAssertFalse(try c.list(L).exists)
            XCTAssertEqual(c.store.lost.map { "\($0.record.val["text"]!.string!) \($0.why.rawValue)" }, ["新说明 listgone"])
        }
    }

    // ---------- 朗读、移除、批注、自定列 ----------
    func testA17_标为未读后晚收到朗读位置_仍是未读_再朗读变在读() throws {
        try mac.w.write(SyncKey("pos", pdf, "speech"), ["b": 30, "q": "x", "draft": "d"], at: ten)
        XCTAssertEqual(try mac.doc(pdf).read.shown, "reading")
        try mac.w.read(pdf, state: "unread", progress: 0, resetAt: ten + 1000, at: ten + 1000)
        let (speech, rest) = (mac.records.filter { $0.key.f == "speech" }, mac.records.filter { $0.key.f != "speech" })
        try ios.take(rest); try ios.take(speech)
        for d in [mac, ios] {
            XCTAssertEqual(try d.doc(pdf).read.shown, "unread")
            XCTAssertEqual(try d.doc(pdf).spot(.speech)?.val["b"], 30)                        // 位置还在
            XCTAssertLessThanOrEqual(try d.doc(pdf).speechTime(now: ten + hour)!, ten + 1000)  // 挡在 progress_reset_at 之前
        }
        try ios.w.write(SyncKey("pos", pdf, "speech"), ["b": 31, "q": "y", "draft": "d"], at: ten + 2000)
        try exchange(mac, ios)
        for d in [mac, ios] { XCTAssertEqual(try d.doc(pdf).read.shown, "reading") }
    }

    /// 落到 positions.updated_at 的时间（条文 5.4 末段）：位置来自快 10 天的设备时，不晚于本机现在；标为未读之前的再不晚于 `r`
    func testA17_朗读位置落库的时间() throws {
        ios.skew = 10 * day
        try ios.w.write(SyncKey("pos", pdf, "speech"), ["b": 30], at: ios.clock(ten))
        try exchange(mac, ios)
        XCTAssertEqual(try mac.doc(pdf).speechTime(now: ten + 5), ten + 5)
        XCTAssertEqual(try mac.doc(pdf).speechTime(now: ten + 11 * day), ten + 10 * day)
        try mac.w.read(pdf, state: "unread", progress: 0, resetAt: ten + minute, at: ten + minute)
        XCTAssertEqual(try mac.doc(pdf).speechTime(now: ten + hour), ten + minute)
    }

    /// 进度本来就是 0、本机的钟又比上次标未读的那台慢：只看进度与 `r` 看不出是新的一次标为未读（条文 5.4）
    func testA17_慢钟的设备朗读后再标为未读_也开新纪元() throws {
        ios.skew = 10 * day
        try ios.w.read(pdf, state: "done", progress: 100, at: ios.clock(ten))
        try ios.w.read(pdf, state: "unread", progress: 0, resetAt: ios.clock(ten + 1), at: ios.clock(ten + 1))
        try exchange(mac, ios)
        try mac.w.write(SyncKey("pos", pdf, "speech"), ["b": 1], at: ten + minute)
        XCTAssertEqual(try mac.doc(pdf).read.shown, "reading")
        try mac.w.read(pdf, state: "unread", progress: 0, resetAt: ten + 2 * minute, at: ten + 2 * minute)
        try exchange(mac, ios)
        for d in [mac, ios] { XCTAssertEqual(try d.doc(pdf).read.shown, "unread") }
    }
    /// 标为未读时把写过的三种位置清空，朗读位置不动，没写过的不写（条文 5.4、7.5）
    func testA17_标为未读时清空位置() throws {
        try mac.w.write(SyncKey("pos", pdf, "text"), ["b": 9], at: ten); try mac.w.write(SyncKey("pos", pdf, "last"), ["view": "text"], at: ten)
        try mac.w.write(SyncKey("pos", pdf, "speech"), ["b": 9], at: ten)
        try mac.w.read(pdf, state: "unread", progress: 0, resetAt: ten + 1, at: ten + 1)
        for (f, val) in [("text", .cleared), ("last", .cleared), ("speech", ["b": 9])] as [(String, SyncObject)] { XCTAssertEqual(mac.store.get0("pos", pdf, f)?.val, val, f) }
        XCTAssertNil(mac.store.get0("pos", pdf, "pdf"))
    }

    /// 快钟设备的位置已收下而没落下时标为未读：压过它们，落下之后不带回在读，停的地方也不重新出现（条文 4.2 第 3 条的例外）
    func testA17_位置收下而没落下时标为未读() throws {
        for (f, val) in [("speech", ["b": 30]), ("last", ["view": "text"]), ("text", ["b": 9, "total": 10]), ("pdf", ["page": 2])] as [(String, SyncObject)] {
            let a = Device("mac000000000021"), b = Device("ios000000000022", skew: 10 * day)
            try a.w.read(pdf, state: "done", progress: 100, at: ten - hour)
            try exchange(a, b)
            try b.w.write(SyncKey("pos", pdf, f), val, at: b.clock(ten))
            try a.take(b.records, land: false)
            try a.w.read(pdf, state: "unread", progress: 0, resetAt: ten + minute, at: ten + minute)
            try a.landAll()
            try exchange(a, b)
            for d in [a, b] {
                let s = try d.doc(pdf)
                XCTAssertEqual(s.read.shown, "unread", f); XCTAssertEqual(s.read.r, ten + minute, f)
                for k in [SyncSpotKind.last, .text, .pdf] { XCTAssertNil(s.spot(k), f) }
            }
            // 之后在任一台朗读，照常变为在读
            try a.w.write(SyncKey("pos", pdf, "speech"), ["b": 31], at: ten + hour)
            try exchange(a, b)
            for d in [a, b] { XCTAssertEqual(try d.doc(pdf).read.shown, "reading", f) }
        }
    }

    /// 上次停的地方也一样：另一端较早、没被看见的位置晚到，不晚于 `z` 的作废；之后的才算
    func testA17_标为未读后晚收到上次停的地方_作废() throws {
        try mac.w.read(pdf, state: "done", progress: 100, at: ten - hour)
        try ios.w.write(SyncKey("pos", pdf, "text"), ["b": 9, "total": 10], at: ten - minute)
        try mac.w.read(pdf, state: "unread", progress: 0, resetAt: ten, at: ten)
        try exchange(mac, ios)
        for d in [mac, ios] { XCTAssertNil(try d.doc(pdf).spot(.text)); XCTAssertEqual(try d.doc(pdf).read.p, 0) }
        try ios.w.write(SyncKey("pos", pdf, "text"), ["b": 2, "total": 10], at: ten + minute)
        try exchange(mac, ios)
        for d in [mac, ios] { XCTAssertEqual(try d.doc(pdf).spot(.text)?.val["b"], 2) }
    }

    func testA18_甲移除_乙离线加笔记_丙先收到移除后收到笔记() throws {
        try addNote(mac, "n_old", pdf, "甲看见的", at: ten - day)
        try exchange(mac, ios, mac2)
        let before = mac.records.count
        try mac.w.remove(pdf, at: ten)
        try addNote(ios, "n_new", pdf, "乙加的", at: ten - minute)
        try mac2.take(Array(mac.records[before...]))
        XCTAssertFalse(try mac2.doc(pdf).present)
        try mac2.take(ios.records)
        XCTAssertTrue(try mac2.doc(pdf).present)
        XCTAssertEqual(try mac2.doc(pdf).notes.map(\.id), ["n_new"])
        try exchange(mac, ios, mac2)
    }

    func testA19_同一处矩形两端各写不同文字_再删一条() throws {
        func mark(_ d: Device, _ id: String, _ x: Int64, _ text: String, _ at: Int64) throws {
            try d.w.write(SyncKey("pdfnote", id, "made"), pdfMade(pdf, 2, [x, 200_000, 300_000, 10_000], at), at: at)
            if !text.isEmpty { try d.w.write(SyncKey("pdfnote", id, "note"), ["text": .str(text)], at: at) }
        }
        try mark(mac, "p_1", 100_000, "", ten)              // 没写字的并进去
        try mark(mac, "p_2", 100_000, "电脑写的", ten + 1)
        try mark(ios, "p_3", 101_000, "手机写的", ten + 2)    // 差正好千分之一，仍是同一处
        try mark(ios, "p_4", 100_000, "手机写的", ten + 3)    // 文字相同的取 (created, 编号) 最小的
        try mark(ios, "p_5", 110_000, "", ten + 4)           // 另一处
        try exchange(mac, ios)
        for d in [mac, ios] {
            XCTAssertEqual(try d.doc(pdf).pdfSpots.map { $0.shown.map(\.id) }, [["p_2", "p_3"], ["p_5"]])
            XCTAssertEqual(try d.doc(pdf).pdfSpots.map { $0.hidden.map(\.id) }, [["p_1", "p_4"], []])
        }
        try mac.w.delete("pdfnote", "p_2", at: ten + minute)
        try exchange(mac, ios)
        for d in [mac, ios] { XCTAssertEqual(try d.doc(pdf).pdfSpots.map { $0.shown.map(\.id) }, [["p_3"], ["p_5"]]) }
        try mac.w.delete("pdfnote", "p_3", at: ten + 2 * minute)
        try exchange(mac, ios)
        for d in [mac, ios] { XCTAssertEqual(try d.doc(pdf).pdfSpots.map { $0.shown.map(\.id) }, [["p_5"]]) }       // 没有别的冒出来
    }
    func testA19_文字都为空时只显示最小的一条() throws {
        for (id, at) in [("p_b", ten), ("p_a", ten), ("p_0", ten + 1)] { try mac.w.write(SyncKey("pdfnote", id, "made"), pdfMade(pdf, 1, [1, 2, 3, 4], at), at: at) }
        XCTAssertEqual(try mac.doc(pdf).pdfSpots.map { $0.shown.map(\.id) }, [["p_a"]])
    }

    func testA20_自定列删除后重建() throws {
        let col = L + "/" + SyncID.column("样本"), q = SyncID.question("样本量多少")
        func cells(_ d: Device) throws -> [String] { try d.list(L).columns().flatMap { $0.cells.map { $0.val["j"]!.string! } } }
        func fill(_ d: Device, _ uid: String, _ qh: String, _ j: String, _ at: Int64) throws { try d.w.write(SyncKey("col", col, "cell." + uid), ["qh": .str(qh), "j": .str(j)], at: at) }
        try makeList(mac, L, ["paper:a"], at: ten - hour)
        try mac.w.addColumn(L, name: "样本", question: "样本量多少", created: ten - hour, at: ten - hour)
        try fill(mac, "paper:a", q, "旧", ten - hour + 1)
        try exchange(mac, ios)
        XCTAssertEqual(try cells(ios), ["旧"])
        try fill(ios, "paper:b", q, "晚到的旧格子", ten - minute)           // 手机没看见删除，较早填的
        try mac.w.write(SyncKey("col", col, "is"), ["on": 0], at: ten)
        XCTAssertEqual(try mac.list(L).columns().count, 0)
        try mac.w.addColumn(L, name: "样本", question: "样本量多少", created: ten + 1000, at: ten + 1000)
        try exchange(mac, ios)
        for d in [mac, ios] { XCTAssertEqual(try d.list(L).columns().count, 1); XCTAssertEqual(try cells(d), []) }
        // 同名而问题不同：照别的问题抽的格子不显示
        try fill(mac, "paper:a", q, "新", ten + 2000)
        XCTAssertEqual(try cells(mac), ["新"])
        try ios.w.write(SyncKey("col", col, "made"), ["name": "样本", "question": "怎样抽样", "created": .int(ten)], at: ten + 3000)
        try exchange(mac, ios)
        for d in [mac, ios] { XCTAssertEqual(try cells(d), []) }
    }

    // ---------- 写法与取时间里容易漏的 ----------
    /// 条文 4.2 的表，逐行：先决项已落下且在很远的将来，新写的要比它晚 1；先决项没落下的不算
    func test取时间_先决项逐行() throws {
        let far = ten + 1000 * day
        let doc = SyncKey("doc", pdf, "is"), arch = SyncKey("doc", pdf, "arch"), list = SyncKey("list", L, "is"), col = L + "/c_1"
        let gone: SyncObject = ["on": 0, "cut": [1, "x"]], made = noteMade(pdf, "x", 1)
        let st: SyncObject = ["e": [0, ""], "s": "reading", "p": 1, "r": 0, "z": 0], fresh: SyncObject = ["s": "done", "p": 100, "r": 0]
        let memberIn = SyncKey.member(L, pdf, "in"), on: SyncObject = ["on": 1], off: SyncObject = ["on": 0], added: SyncObject = ["on": 1, "added": 1]
        let colMade: SyncObject = ["name": "a", "question": "b", "created": 1], cell: SyncObject = ["qh": "1", "j": "1"]
        let rows: [(write: SyncKey, SyncObject, sees: [(SyncKey, SyncObject)])] = [
            (SyncKey("note", "n", "text"), ["text": "x"], [(SyncKey("note", "n", "is"), off), (doc, gone)]),
            (SyncKey("pdfnote", "n", "note"), ["text": "x"], [(SyncKey("pdfnote", "n", "is"), off), (doc, gone)]),
            (SyncKey("note", "n", "is"), off, [(SyncKey("note", "n", "text"), ["text": "x"]), (SyncKey("note", "n", "made"), made)]),
            (SyncKey("pdfnote", "n", "is"), off, [(SyncKey("pdfnote", "n", "note"), ["text": "x"]), (SyncKey("pdfnote", "n", "made"), pdfMade(pdf, 1, [1, 2, 3, 4], 1))]),
            (SyncKey("ask", "n", "is"), off, [(SyncKey("ask", "n", "made"), ["doc": .str(pdf), "created": 1, "q": ["id": "n", "text": "q"]])]),
            (SyncKey("note", "n2", "made"), made, [(doc, gone)]),
            (SyncKey("pdfnote", "n2", "made"), pdfMade(pdf, 1, [1, 2, 3, 4], 1), [(doc, gone)]),
            (SyncKey("ask", "n2", "made"), ["doc": .str(pdf), "created": 1, "q": ["id": "n2", "text": "q"]], [(doc, gone)]),
            (SyncKey("flag", pdf, "v"), ["color": "red"], [(doc, gone)]),
            (SyncKey("rating", pdf, "v"), ["level": 1], [(doc, gone)]),
            (SyncKey("heard", pdf, "r.d"), ["ranges": []], [(doc, gone)]),
            (SyncKey("pos", pdf, "text"), ["b": 1], [(doc, gone), (SyncKey("read", pdf, "st"), st)]),
            (SyncKey("read", pdf, "st"), fresh, [(doc, gone), (SyncKey("pos", pdf, "speech"), ["b": 1]), (SyncKey("pos", pdf, "last"), ["view": "pdf"]),
                                                  (SyncKey("pos", pdf, "text"), ["b": 1]), (SyncKey("pos", pdf, "pdf"), ["page": 1])]),
            (memberIn, added, [(list, gone), (doc, gone), (arch, ["on": 1, "cut": [1, "x"]])]),
            (SyncKey("list", L, "name"), ["name": "a"], [(list, gone)]),
            (SyncKey("list", L, "pos"), ["p": 1], [(list, gone)]),
            (SyncKey("list", L, "note"), ["text": "a"], [(list, gone)]),
            (SyncKey("log", L + "/lg_1", "made"), ["date": "d", "text": "t"], [(list, gone)]),
            (SyncKey("col", col, "made"), colMade, [(list, gone), (SyncKey("col", col, "is"), gone)]),
            (SyncKey("col", col, "cell." + pdf), cell, [(SyncKey("col", col, "is"), gone), (SyncKey("col", col, "made"), colMade)]),
            (list, off, [(SyncKey("list", L, "name"), ["name": "a"]), (memberIn, added), (SyncKey("log", L + "/lg_1", "made"), ["date": "d", "text": "t"])]),
            (SyncKey("col", col, "is"), off, [(SyncKey("col", col, "made"), colMade), (SyncKey("col", col, "cell." + pdf), cell)]),
            (arch, on, [(memberIn, added), (doc, gone)]),
            (doc, off, [(SyncKey("flag", pdf, "v"), ["color": "red"]), (memberIn, added), (SyncKey("pos", pdf, "pdf"), ["page": 1]), (arch, ["on": 0, "cut": [0, ""]])]),
        ]
        for row in rows {
            for (key, val) in row.sees {
                for landed in [true, false] {
                    let d = Device("mac00000000000a")
                    if key.f != "made" || key.c != "note" && key.c != "pdfnote" { try d.take([SyncRecord(SyncKey("note", "n", "made"), t: 1, d: "ios1", val: made), SyncRecord(SyncKey("pdfnote", "n", "made"), t: 1, d: "ios1", val: pdfMade(pdf, 1, [1, 2, 3, 4], 1))]) }
                    try d.take([SyncRecord(key, t: far, d: "ios1", val: val)], land: landed)
                    XCTAssertEqual(try d.w.write(row.write, row.1, at: ten)?.t, landed ? far + 1 : ten, "写 \(row.write)，先决项 \(key)，落下 \(landed)")
                }
            }
        }
        // 值里带的 cut、e、z 一并算
        let st0 = SyncKey("read", pdf, "st")
        let carried: [(SyncKey, SyncObject)] = [(doc, ["on": 1, "cut": [.int(far), "x"]]), (st0, ["e": [.int(far), "x"], "s": "done", "p": 1, "r": 0, "z": 0]),
                                                (st0, ["e": [0, ""], "s": "done", "p": 1, "r": 0, "z": .int(far)])]
        for val in carried {
            let d = Device("mac00000000000a")
            try d.take([SyncRecord(val.0, t: 5, d: "ios1", val: val.1)])
            XCTAssertEqual(try d.w.write(SyncKey("pos", pdf, "text"), ["b": 1], at: ten)?.t, far + 1)
        }
    }

    /// 恢复与取消归档照抄已落下的界限，包括别台写的（条文 5.3）。合并结果取大，看不出漏抄；要看写出的那一条本身
    func test恢复的记录自己带着界限() throws {
        let col = SyncKey("col", L + "/c_1", "is")
        for (key, off, on) in [(SyncKey("doc", pdf, "is"), 0, 1), (SyncKey("doc", pdf, "arch"), 1, 0), (SyncKey("list", L, "is"), 0, 1), (col, 0, 1)] as [(SyncKey, Int64, Int64)] {
            let gone = try XCTUnwrap(try mac.w.write(key, ["on": .int(off)], at: ten))
            XCTAssertEqual(SyncStamp(gone.val["cut"]), gone.stamp, "\(key)")
            try ios.take([gone])
            XCTAssertEqual(try ios.w.write(key, ["on": .int(on)], at: ten + 1)?.val, ["on": .int(on), "cut": gone.stamp.json], "\(key)")
        }
    }
    // ---------- 5.7 的表逐行。各台相同不等于算得对，所以收敛测试之外另核 ----------
    private func record(_ key: SyncKey, _ t: Int64, _ val: SyncObject) -> SyncRecord { SyncRecord(key, t: t, d: "ios1", val: val) }
    private func gone(_ key: SyncKey) -> SyncRecord { record(key, ten, ["on": 0, "cut": [.int(ten), "ios1"]]) }
    private let colMade: SyncObject = ["name": "a", "question": "b", "created": 1]

    func test移除之后哪些记录使文献恢复() throws {
        let key = { SyncKey("doc", self.pdf, $0) }, here: SyncObject = ["on": 1, "cut": [0, ""]]
        let rows: [(SyncKey, SyncObject, back: Bool)] = [
            (SyncKey("flag", pdf, "v"), ["color": "red"], true), (SyncKey("rating", pdf, "v"), ["level": 1], true),
            (SyncKey("read", pdf, "st"), ["e": [0, ""], "s": "reading", "p": 1, "r": 0, "z": 0], true),
            (SyncKey("pos", pdf, "pdf"), ["page": 1], true), (SyncKey("heard", pdf, "r.d"), ["ranges": [[1, 2]]], true),
            (key("arch"), here, true), (key("sedit.d"), ["e": [["a", "b"]]], true), (key("mode"), ["v": "skip"], true), (key("voice.deepseek"), ["voice": "stella"], true),
            (key("lang"), ["v": "en"], true), (.member(L, pdf, "in"), ["on": 1], true),
            (SyncKey("note", "n", "made"), noteMade(pdf, "x", 1), true), (SyncKey("pdfnote", "n", "made"), pdfMade(pdf, 1, [1, 2, 3, 4], 1), true),
            (SyncKey("ask", "n", "made"), ["doc": .str(pdf), "created": 1, "q": ["id": "n", "text": "q"]], true),
            (key("info"), ["title": "a", "kind": "pdf", "created": 1], false), (key("sect.d"), ["by": "model"], false),
            (.member(L, pdf, "in"), ["on": 0], false), (.member(L, pdf, "pos"), ["p": 1], false),
        ]
        for (k, val, back) in rows {
            for (t, want) in [(ten + 1, back), (ten - 1, back && ["note", "pdfnote", "ask"].contains(k.c))] {       // 没看见的笔记较早也使它恢复
                let d = Device("mac00000000000a")
                try d.take([gone(key("is")), record(k, t, val)])
                XCTAssertEqual(try d.doc(pdf).present, want, "\(k)，\(t - ten)")
            }
        }
    }
    func test删除之后哪些记录使清单恢复() throws {
        let key = { SyncKey("list", self.L, $0) }
        let rows: [(SyncKey, SyncObject, back: Bool)] = [
            (.member(L, pdf, "in"), ["on": 1], true), (SyncKey("log", L + "/lg_1", "made"), ["date": "d", "text": "t"], true), (SyncKey("col", L + "/c_1", "made"), colMade, true),
            (.member(L, pdf, "in"), ["on": 0], false), (.member(L, pdf, "pos"), ["p": 1], false), (SyncKey("col", L + "/c_1", "cell." + pdf), ["qh": "1", "j": "1"], false),
            (key("name"), ["name": "a"], false), (key("pos"), ["p": 1], false), (key("note"), ["text": "a"], false), (key("rule"), ["j": "1"], false),
            (key("attr.status"), ["j": "1"], false), (key("review"), ["text": "a"], false), (key("kind"), ["v": "a"], false),
        ]
        for (k, val, back) in rows {
            for (t, want) in [(ten + 1, back), (ten - 1, false)] {
                let d = Device("mac00000000000a")
                try d.take([gone(key("is")), record(k, t, val)])
                XCTAssertEqual(try d.list(L).exists, want, "\(k)，\(t - ten)")
                XCTAssertEqual(try SyncMerge.lists(in: d.view()).count, want ? 1 : 0, "\(k)，\(t - ten)")
            }
        }
    }
    /// 移除之前的状态、旗标、位置、听过的范围、成员都不回来；声音、语言这些照旧（条文 5.7 的第二张表）
    func test文献恢复之后_移除之前的哪些回来() throws {
        let old: [(SyncKey, SyncObject)] = [(SyncKey("flag", pdf, "v"), ["color": "red"]), (SyncKey("rating", pdf, "v"), ["level": 2]), (SyncKey("heard", pdf, "r.d"), ["ranges": [[1, 2]]]),
                                            (SyncKey("pos", pdf, "text"), ["b": 1]), (SyncKey("pos", pdf, "speech"), ["b": 1]), (.member(L, pdf, "in"), ["on": 1]),
                                            (SyncKey("read", pdf, "st"), ["e": [5, "ios1"], "s": "done", "p": 100, "r": 0, "z": 0]), (SyncKey("doc", pdf, "lang"), ["v": "en"])]
        func check(_ d: Device, _ there: Bool) throws {
            let x = try d.doc(pdf)
            XCTAssertTrue(x.present)
            XCTAssertEqual(x.flag, there ? "red" : nil); XCTAssertEqual(x.rating, there ? 2 : nil); XCTAssertEqual(x.heard.count, there ? 1 : 0)
            XCTAssertEqual(x.spot(.text) != nil, there); XCTAssertEqual(x.spot(.speech) != nil, there); XCTAssertEqual(x.read.s, there ? "done" : "unread")
            XCTAssertEqual(try x.lists(), there ? [L] : []); XCTAssertEqual(try d.order(L), there ? [pdf] : [])
            XCTAssertEqual(x.field("lang"), ["v": "en"])
        }
        try mac.take([record(SyncKey("list", L, "made"), 1, ["created": 1])] + old.map { record($0.0, ten - 1, $0.1) })
        try check(mac, true)
        try mac.take([gone(SyncKey("doc", pdf, "is")), record(SyncKey("note", "n", "made"), ten + 1, noteMade(pdf, "x", 1))])
        try check(mac, false)
        // 另一个 uid 的移除不带到这一个来（条文 5.7：先按原始 uid 算）
        try mac.take([record(SyncKey("flag", "paper:a", "v"), ten - 1, ["color": "blue"]), record(SyncKey("alias", pdf, "to"), ten, ["to": "paper:a"])])
        XCTAssertEqual(try mac.doc(pdf).flag, "blue")
    }
    /// 因后来加入内容而恢复的清单：较早的研究记录与列不回来
    func test清单恢复之后_删除之前的记录与列不回来() throws {
        try mac.take([record(SyncKey("log", L + "/lg_1", "made"), ten - 1, ["date": "d", "text": "旧"]), record(SyncKey("col", L + "/c_1", "made"), ten - 1, colMade)])
        XCTAssertEqual(try mac.list(L).logs().count, 1); XCTAssertEqual(try mac.list(L).columns().count, 1)
        try mac.take([gone(SyncKey("list", L, "is")), record(SyncKey("log", L + "/lg_2", "made"), ten + 1, ["date": "d", "text": "新"]), record(SyncKey("col", L + "/c_2", "made"), ten + 1, colMade)])
        XCTAssertEqual(try mac.list(L).logs().map(\.id), ["lg_2"]); XCTAssertEqual(try mac.list(L).columns().map(\.id), ["c_2"])
    }
    /// 机器对位不使删掉的笔记恢复，文字修改才使
    func test删掉的笔记_机器对位不使它恢复() throws {
        try mac.take([record(SyncKey("note", "n", "made"), 1, noteMade(pdf, "x", 1)), record(SyncKey("note", "n", "is"), ten, ["on": 0, "del": .int(ten)]),
                      record(SyncKey("note", "n", "at.d"), ten + 1, ["b": 1, "q": "x"])])
        XCTAssertEqual(try mac.doc(pdf).notes.count, 0)
        try mac.take([record(SyncKey("note", "n", "text"), ten + 1, ["text": "y"])])
        XCTAssertEqual(try mac.doc(pdf).notes.count, 1)
    }

    /// 移除过又加回来：之前的「读完」不算了，从头读时要看得出是在读（条文 5.4）
    func test重新加入后从头读_不带回移除之前的读完() throws {
        try mac.w.read(pdf, state: "done", progress: 100, at: ten)
        try mac.w.remove(pdf, at: ten + 1000)
        try mac.w.restore(pdf, at: ten + 2000)
        XCTAssertEqual(try mac.doc(pdf).read.shown, "unread")
        try mac.w.read(pdf, state: "reading", progress: 20, at: ten + 3000)
        try exchange(mac, ios)
        for d in [mac, ios] { XCTAssertEqual(try d.doc(pdf).read.shown, "reading"); XCTAssertEqual(try d.doc(pdf).read.p, 20) }
    }
    /// 归档过、移除、又加回来：不是归档的；再归档、再加入清单都照常（条文 5.7 的第二张表）
    func test归档过的文献移除后重新加入_不是归档() throws {
        try makeList(mac, L, [], at: ten - hour)
        try mac.w.archive(pdf, true, at: ten)
        try mac.w.remove(pdf, at: ten + 1000)
        try exchange(mac, ios)
        try ios.w.restore(pdf, at: ten + 2000)
        try exchange(mac, ios)
        for d in [mac, ios] { XCTAssertTrue(try d.doc(pdf).present); XCTAssertFalse(try d.doc(pdf).archived(), d.id) }
        try ios.w.archive(pdf, true, at: ten + 3000)
        try exchange(mac, ios)
        for d in [mac, ios] { XCTAssertTrue(try d.doc(pdf).archived(), d.id) }
        try mac.w.addMember(L, pdf, added: ten + 4000, at: ten + 4000)
        try mac.w.removeMember(L, pdf, at: ten + 5000)
        try exchange(mac, ios)
        for d in [mac, ios] { XCTAssertFalse(try d.doc(pdf).archived(), d.id) }
    }
    /// 归档只与自己那个 uid 的移除界限比：另一个 uid 的移除不影响它；因笔记而恢复的同样不带回归档
    func test归档照各自的移除界限去掉() throws {
        let other = "paper:a", arch: (String) -> SyncKey = { SyncKey("doc", $0, "arch") }, on: SyncObject = ["on": 1, "cut": [.int(ten - 1), "ios1"]]
        try mac.take([record(arch(pdf), ten - 1, on), gone(SyncKey("doc", pdf, "is")), record(SyncKey("note", "n", "made"), ten + 1, noteMade(pdf, "x", 1))])
        XCTAssertTrue(try mac.doc(pdf).present); XCTAssertFalse(try mac.doc(pdf).archived())
        try mac.take([record(arch(other), ten - 1, on), record(SyncKey("alias", pdf, "to"), ten, ["to": .str(other)])])
        XCTAssertTrue(try mac.doc(pdf).archived())
    }
    /// 移除过、没有恢复的那个 uid，归档与加入清单都不去动它：写了会使它恢复，别名改正之后多出一篇
    func test归档与加入清单_不使组内移除过的uid恢复() throws {
        let other = "text:" + String(repeating: "3", count: 32)
        try makeList(mac, L, [], at: ten - hour)
        try mac.w.archive(other, true, at: ten - 1)
        try mac.w.remove(other, at: ten)
        try mac.w.write(SyncKey("doc", pdf, "info"), ["title": "题名", "kind": "pdf", "created": 1], at: ten)
        try mac.w.write(SyncKey("alias", pdf, "to"), ["to": .str(other)], at: ten + 1)
        try mac.w.archive(pdf, true, at: ten + 2)
        XCTAssertTrue(try mac.doc(pdf).archived())
        try mac.w.addMember(L, pdf, added: ten + 3, at: ten + 3)
        XCTAssertFalse(try mac.doc(pdf).archived())
        try mac.w.write(SyncKey("alias", pdf, "to"), ["to": .str(pdf)], at: ten + 4)
        XCTAssertTrue(try mac.doc(pdf).present); XCTAssertFalse(try mac.doc(other).present)
    }
    /// 听过的范围是并集：移除后再加入，再听一段，移除之前的一并回来（条文 5.5）
    func test重新加入后再听一段_以前听过的一并回来() throws {
        func hear(_ r: [Int64], _ at: Int64) throws { try mac.w.write(SyncKey("heard", pdf, "r.d1"), ["ranges": SyncMerge.json([r])], at: at) }
        try hear([0, 3], ten)
        try mac.w.remove(pdf, at: ten + 1000)
        try mac.w.restore(pdf, at: ten + 2000)
        XCTAssertEqual(try mac.doc(pdf).heard.count, 0)
        try hear([10, 12], ten + 3000)
        try exchange(mac, ios)
        for d in [mac, ios] { XCTAssertEqual(try d.doc(pdf).heard.map(\.ranges), [[[0, 3], [10, 12]]]) }
    }
    /// 本机没有这一篇，别台的移除挂着没落下；慢钟的本机加入这一篇，不能随即又被移掉
    func test加入一篇别台移除过的文献() throws {
        ios.skew = -hour
        try mac.w.write(SyncKey("doc", pdf, "info"), ["title": "题名", "kind": "pdf", "created": 1], at: ten - day)
        try mac.w.remove(pdf, at: ten)
        try ios.take(mac.records, land: false)
        try ios.w.restore(pdf, at: ios.clock(ten + minute))
        try exchange(mac, ios)
        for d in [mac, ios] { XCTAssertTrue(try d.doc(pdf).present) }
    }
    /// 两台把同一篇登记成不同的 uid：用自己的 uid 写次序、移出、移除，都对这一篇生效
    func test一组uid_删除归档移出对每个都写_次序用自己的uid也生效() throws {
        let other = "text:" + String(repeating: "3", count: 32)
        try makeList(ios, L, [other, "paper:x"], at: ten)
        try mac.w.write(SyncKey("alias", pdf, "to"), ["to": .str(other)], at: ten)
        try exchange(mac, ios)
        try mac.w.write(SyncKey("flag", pdf, "v"), ["color": "red"], at: ten + 1)
        try mac.w.reorder(L, ["paper:x", pdf], at: ten + 1000)
        try exchange(mac, ios)
        XCTAssertEqual(try ios.order(L), ["paper:x", other])
        try mac.w.removeMember(L, pdf, at: ten + 2000)
        try exchange(mac, ios)
        XCTAssertEqual(try ios.order(L), ["paper:x"])
        try mac.w.remove(pdf, at: ten + 3000)
        try exchange(mac, ios)
        for d in [mac, ios] { XCTAssertFalse(try d.doc(other).present) }
    }
    /// 书库文献的移除不写 doc.is，批注不动
    func test移除书库文献() throws {
        try makeList(mac, L, ["paper:a"], at: ten)
        try addNote(mac, "n_1", "paper:a", "x", at: ten)
        try mac.w.write(SyncKey("pdfnote", "p_1", "made"), pdfMade("paper:a", 1, [1, 2, 3, 4], ten), at: ten)
        try mac.w.write(SyncKey("pos", "paper:a", "speech"), ["b": 1], at: ten)
        try mac.w.remove("paper:a", at: ten + 1000)
        let d = try mac.doc("paper:a")
        XCTAssertNil(mac.store.item(SyncKey("doc", "paper:a", "is")))
        XCTAssertTrue(d.present); XCTAssertTrue(d.notes.isEmpty); XCTAssertEqual(d.pdfSpots.count, 1); XCTAssertNil(d.spot(.speech)); XCTAssertEqual(try d.lists(), [])
    }
    /// 本机写时手上还有没落下的更新的值：归并后它胜出，仍记为没落下，本机看得见的是自己写的
    func test没落下的更新的值不被当成看过() throws {
        try ios.w.write(SyncKey("flag", pdf, "v"), ["color": "blue"], at: ten + hour)
        try mac.take(ios.records, land: false)
        try mac.w.write(SyncKey("flag", pdf, "v"), ["color": "red"], at: ten)
        let i = mac.store.item(SyncKey("flag", pdf, "v"))!
        XCTAssertEqual(i.record.val, ["color": "blue"]); XCTAssertFalse(i.applied); XCTAssertEqual(i.landed?.val, ["color": "red"])
        XCTAssertEqual(mac.store.pending().count, 1)
    }
    /// 笔记的所属文献写在 made 里，文字与删除先到也要归得对
    func test笔记的各条记录乱序到达_归属正确() throws {
        try addNote(ios, "n_1", pdf, "x", at: ten); try setText(ios, "n_1", "y", at: ten + 1)
        let text = ios.records.filter { $0.key.f == "text" }, made = ios.records.filter { $0.key.f == "made" }
        try mac.take(text)
        XCTAssertEqual(try mac.doc(pdf).notes.count, 0)
        try mac.take(made)
        XCTAssertEqual(try mac.doc(pdf).notes.map(\.shownText), ["y"])
    }
    func test第二批的条目() throws {
        try mac.w.write(SyncKey("feed", "fs_1", "made"), ["kind": "journal", "value": "0003-0554", "label": "APSR", "created": 1], at: ten)
        try mac.w.write(SyncKey("svc", "ask_provider", "v"), ["j": "\"deepseek\""], at: ten)
        try mac.w.write(SyncKey("list", L, "attr.status"), ["j": "\"idea\""], at: ten)
        try exchange(mac, ios)
        XCTAssertTrue(try SyncMerge.exists("feed", "fs_1", in: ios.view()))
        XCTAssertEqual(try SyncMerge.value(SyncKey("svc", "ask_provider", "v"), in: ios.view()), ["j": "\"deepseek\""])
        XCTAssertEqual(try ios.list(L).attrs, ["status"])
        try ios.w.write(SyncKey("feed", "fs_1", "is"), ["on": 0], at: ten + 1)
        try ios.w.write(SyncKey("svc", "ask_provider", "v"), .cleared, at: ten + 1)
        try exchange(mac, ios)
        XCTAssertFalse(try SyncMerge.exists("feed", "fs_1", in: mac.view()))
        XCTAssertNil(try SyncMerge.value(SyncKey("svc", "ask_provider", "v"), in: mac.view()))
    }
}
private extension SyncMemoryStore {
    func get0(_ c: String, _ k: String, _ f: String) -> SyncRecord? { item(SyncKey(c, k, f))?.record }
}
