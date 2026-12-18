import XCTest
@testable import ReaderSync

/// 条文 5.7、5.8：没被看过就不见了的文字都在 sync_lost 里
final class LostTextTests: XCTestCase {
    let mac = Device("mac00000000000a"), ios = Device("ios00000000000b")
    let pdf = "pdf:" + String(repeating: "1", count: 32), L = "pl_aaaaaaaaaa"
    private func lost(_ s: SyncMemoryStore) -> [String] { s.lost.map { $0.record.val["text"]!.string! }.sorted() }

    func test清单说明写得比删除早而没被看见_也另存() throws {
        try mac.w.write(SyncKey("list", L, "made"), ["created": 1], at: ten - hour)
        try exchange(mac, ios)
        try ios.w.write(SyncKey("list", L, "note"), ["text": "离线写的说明"], at: ten)
        try mac.w.write(SyncKey("list", L, "is"), ["on": 0], at: ten + 10 * minute)
        try exchange(mac, ios)
        for d in [mac, ios] { XCTAssertFalse(try d.list(L).exists); XCTAssertEqual(lost(d.store), ["离线写的说明"], d.id) }
    }
    /// 说明已经收下、还没落到界面上时删掉清单：删的人没看见
    func test清单说明收下了还没落下就删清单_也另存() throws {
        try mac.w.write(SyncKey("list", L, "made"), ["created": 1], at: ten - hour)
        try ios.w.write(SyncKey("list", L, "note"), ["text": "还没落下的"], at: ten)
        try mac.take(ios.records, land: false)
        try mac.w.write(SyncKey("list", L, "is"), ["on": 0], at: ten + minute)
        XCTAssertEqual(lost(mac.store), ["还没落下的"])
    }
    /// 没看见删除的第三台移出最后一篇，清单才不见：说明同样另存
    func test成员变化引起清单不见_说明另存() throws {
        let third = Device("mac00000000000c")
        try mac.w.write(SyncKey("list", L, "made"), ["created": 1], at: ten - hour)
        try exchange(mac, ios, third)
        try ios.w.addMember(L, "paper:p", added: ten + minute, at: ten + minute)
        try ios.w.write(SyncKey("list", L, "note"), ["text": "说明"], at: ten + minute)
        try third.take(ios.records)
        try mac.w.write(SyncKey("list", L, "is"), ["on": 0], at: ten)
        try third.w.removeMember(L, "paper:p", at: ten + 2 * minute)
        let late = Device("ios000000000011")
        for r in ios.records.reversed() + mac.records + third.records { try late.take([r]) }       // 说明先到，那时清单还在
        XCTAssertFalse(try late.list(L).exists)
        XCTAssertEqual(lost(late.store), ["说明"])
    }

    func test没看见就删掉的笔记与批注文字_另存() throws {
        for (c, f) in [("note", "text"), ("pdfnote", "note")] {
            let a = Device("mac000000000021"), b = Device("ios000000000022"), key = SyncKey(c, "x_1", f)
            try a.w.write(SyncKey(c, "x_1", "made"), c == "note" ? noteMade(pdf, "原文", ten) : pdfMade(pdf, 1, [1, 2, 3, 4], ten), at: ten)
            try exchange(a, b)
            try b.w.write(key, ["text": "离线改的"], at: ten + minute)
            try a.w.delete(c, "x_1", at: ten + 5 * minute)
            try exchange(a, b)
            for d in [a, b] { XCTAssertEqual(lost(d.store), ["离线改的"], "\(c) \(d.id)") }
        }
    }
    /// 删的人看过的不存：他自己那台上没有这一条
    func test看过再删的_删的那台不存() throws {
        let key = SyncKey("note", "n_1", "text")
        try mac.w.write(SyncKey("note", "n_1", "made"), noteMade(pdf, "原文", ten), at: ten)
        try exchange(mac, ios)
        try ios.w.write(key, ["text": "手机写的"], at: ten + 1)
        try exchange(mac, ios)
        try mac.w.delete("note", "n_1", at: ten + 2)
        try exchange(mac, ios)
        XCTAssertEqual(lost(mac.store), [])
    }
    /// 同一处：甲删自己看见的那条，连带删掉并进去的一条，而那一条上有乙补写、甲没见过的文字
    func test连带删掉的批注上别人补写的文字_另存() throws {
        func mark(_ d: Device, _ id: String, _ text: String, at: Int64) throws {
            try d.w.write(SyncKey("pdfnote", id, "made"), pdfMade(pdf, 2, [1, 2, 3, 4], at), at: at)
            if !text.isEmpty { try d.w.write(SyncKey("pdfnote", id, "note"), ["text": .str(text)], at: at) }
        }
        try mark(ios, "p_b", "", at: ten)
        try exchange(mac, ios)
        try mark(mac, "p_a", "甲", at: ten + minute)
        try ios.w.write(SyncKey("pdfnote", "p_b", "note"), ["text": "乙的长批注"], at: ten + 2 * minute)
        try mac.w.delete("pdfnote", "p_a", at: ten + 3 * minute)
        try exchange(mac, ios)
        for d in [mac, ios] { XCTAssertTrue(lost(d.store).contains("乙的长批注"), d.id) }
    }

    /// 库还原后，从自己文件里读回的文字还没落到界面上，用户就改了同一段：两份文字落败的一份要另存（条文 6.5 第 6 条、5.8）
    func test库还原后改同一段文字_落败的一份另存() throws {
        for fast in [false, true] {
            let temp = try TempFolder(), key = SyncKey("note", "n_1", "text")
            let w = Disk(Device("mac00000000000a"), temp.url.appendingPathComponent("同步")), phone = Device("ios00000000000b", skew: 11 * day)
            try w.start(ten)
            try w.w.write(SyncKey("note", "n_1", "made"), noteMade(pdf, "摘录", ten), at: ten)
            try w.w.write(key, ["text": "原文"], at: ten + 1)
            try w.write(ten + 1)
            let backup = SyncMemoryStore(copy: w.store)
            if fast {           // 手机改过，它的钟快 11 天，电脑之后写的都被抬到那时候
                try phone.w.write(key, ["text": "手机写的"], at: phone.clock(ten + 2))
                try w.store.receive(phone.records); for i in w.store.pending() { try w.store.land(i.record) }
            }
            try w.w.write(key, ["text": "备份之后写的长文字"], base: w.store.item(key)?.landed?.stamp, at: ten + minute)
            try w.write(ten + minute)
            w.store = backup
            XCTAssertTrue(try w.log.readOwn().restored)
            try w.w.write(key, ["text": "还原之后新写的"], base: w.store.item(key)?.landed?.stamp, at: ten + hour)
            XCTAssertEqual(lost(w.store), [fast ? "还原之后新写的" : "备份之后写的长文字"])
            // 接着再改一次：看得见的是自己刚写的，不再多存
            if !fast {
                try w.w.write(key, ["text": "又改"], base: w.store.item(key)?.landed?.stamp, at: ten + 2 * hour)
                XCTAssertEqual(lost(w.store).count, 1)
            }
        }
    }
    /// 还原之后、读回文件之前就有的改动：读回来的那一条与它文字不同，落败的也另存
    func test库还原后先有了没写出的改动再读回_落败的另存() throws {
        let temp = try TempFolder(), key = SyncKey("note", "n_1", "text"), w = Disk(Device("mac00000000000a"), temp.url.appendingPathComponent("同步"))
        try w.start(ten)
        let backup = SyncMemoryStore(copy: w.store)
        try w.w.write(key, ["text": "备份之后写的"], at: ten + 1); try w.write(ten + 1)
        w.store = backup
        try w.w.write(key, ["text": "还原之后写的"], at: ten + hour)
        XCTAssertTrue(try w.log.readOwn().restored)
        XCTAssertEqual(lost(w.store), ["备份之后写的"])
    }

    /// 还原掉的那一版看过手机的文字，还原后新写的这一版没看过：不能沿用它的 `b`，否则手机的那段不另存
    func test库还原后改文字_不沿用没落下那一条的b() throws {
        let temp = try TempFolder(), key = SyncKey("note", "n_1", "text"), phone = Device("ios00000000000b")
        let w = Disk(Device("mac00000000000a"), temp.url.appendingPathComponent("同步"))
        try w.start(ten)
        try w.w.write(SyncKey("note", "n_1", "made"), noteMade(pdf, "摘录", ten), at: ten)
        try w.w.write(key, ["text": "原文"], at: ten + 1)
        try w.write(ten + 1)
        let backup = SyncMemoryStore(copy: w.store)
        try phone.w.write(key, ["text": "手机写的"], at: ten + minute)
        try w.d.take(phone.records)
        let mine = try w.w.write(key, ["text": "看过手机之后写的"], base: w.store.item(key)?.landed?.stamp, at: ten + 2 * minute)
        XCTAssertEqual(mine?.b, SyncStamp(ten + minute, phone.id))
        try w.write(ten + 2 * minute)
        w.store = backup
        XCTAssertTrue(try w.log.readOwn().restored)
        XCTAssertNil(try w.w.write(key, ["text": "还原之后新写的"], base: w.store.item(key)?.landed?.stamp, at: ten + hour)?.b)
        try w.store.receive(phone.records)
        XCTAssertEqual(lost(w.store), ["手机写的", "看过手机之后写的"])
    }

    /// 随机收发、随机操作：每段写过的文字，收齐后要么还看得见，要么被看过它的人换掉或删掉，要么在 sync_lost 里
    func test文字不悄悄消失() {
        seeds("文字不丢", 1500) { _, g in
            var world = World(World.devices(2 + g.upTo(2), &g), &g)
            var written: [String: SyncRecord] = [:], dropped: Set<String> = []
            // 两台把同一条改成一样的文字，留下哪一条都一样，所以按文字认，不按时间
            func name(_ r: SyncRecord) -> String { "\(r.key) \(r.val["text"]!)" }
            // 这台设备上现在看得见的文字
            func visible(_ d: Device) throws -> [String: SyncRecord] {
                let v = try d.view(landed: true)
                var out: [String: SyncRecord] = [:]
                for u in World.uids {
                    let s = try SyncMerge.docState(u, in: v)
                    for p in s.notes + s.pdfSpots.flatMap({ $0.shown + $0.hidden }) { if let t = p.text, t.val["text"] != "" { out[name(t)] = t } }
                }
                for l in try SyncMerge.lists(in: v) { if let t = l.record("note"), t.val["text"] != "" { out[name(t)] = t } }
                return out
            }
            for _ in 0..<60 {
                let i = g.upTo(world.devices.count), d = world.devices[i]
                if g.chance(25) { let o = g.pick(world.devices); if o !== d { try d.pull(o) }; continue }
                let before = try visible(d)
                _ = try world.step(i, &g)
                let after = try visible(d)
                for k in before.keys where after[k] == nil { dropped.insert(k) }          // 看着它去掉的
                for r in d.records where ["list.note", "note.text", "pdfnote.note"].contains(r.key.c + "." + r.key.f) && r.val["text"] != "" && written[name(r)] == nil {
                    written[name(r)] = r
                }
            }
            for _ in 0..<2 { for a in world.devices { for b in world.devices where a !== b { try a.pull(b) } } }
            for d in world.devices {
                let here = try visible(d)
                for (k, r) in written where here[k] == nil && !dropped.contains(k) {
                    let saved = world.devices.contains { $0.store.lost.contains { name($0.record) == k } }
                    try need(saved, "\(k) \(r.t) \(r.d) 不见了，也没有另存")
                }
            }
        }
    }
}
