import XCTest
@testable import ReaderSync

/// 本机写记录的几种入口：首次开启编现有的值、先写记录后写业务文件（条文 7.7、8.2、8.5）
final class RecorderTests: XCTestCase {
    let pdf = "pdf:" + String(repeating: "1", count: 32)
    private func own(_ s: SyncMemoryStore) throws -> String {
        try s.allOwn.sorted { $0.record.key < $1.record.key }.map { "\($0.record.key) \($0.record.t) \(try SyncCodec.text($0.record.val))" }.joined(separator: "\n")
    }

    // ---------- 首次开启 ----------
    /// 业务表里同一篇的两行各编一次，外加重复、次序打乱：存下的记录与投影都相同，时间与给定的一样
    func test首次开启_次序与重复不影响结果_时间照给定的() throws {
        let e = SyncStamp(ten - 5 * day, "mac00000000000a").json
        let all: [(SyncKey, SyncObject, Int64)] = [
            (SyncKey("doc", pdf, "info"), ["title": "题名", "kind": "pdf", "created": .int(ten - 9 * day)], ten - 9 * day),
            (SyncKey("doc", pdf, "arch"), ["on": 1], ten - 8 * day),
            (SyncKey("read", pdf, "st"), ["s": "reading", "p": 40, "r": 0, "e": e, "z": .int(ten - 5 * day)], ten - 2 * day),
            (SyncKey("read", pdf, "st"), ["s": "done", "p": 100, "r": 0, "e": e, "z": .int(ten - 5 * day)], ten - 3 * day),
            (SyncKey("pos", pdf, "text"), ["b": 3, "total": 100, "draft": "d1", "q": "开头"], ten - 4 * day),
            (SyncKey("pos", pdf, "text"), ["b": 9, "total": 100, "draft": "d1", "q": "开头"], ten - day),
            (SyncKey("note", "n_1", "made"), noteMade(pdf, "原文", ten - 7 * day), ten - 7 * day),
            (SyncKey("note", "n_1", "text"), ["text": "改过"], ten - 6 * day),
            (SyncKey("note", "n_2", "is"), ["on": 0, "del": .int(ten - 6 * day)], ten - 6 * day),
            (.member("pl_aaaaaaaaaa", pdf, "in"), ["on": 1, "added": .int(ten - 9 * day)], ten - 9 * day),
            (SyncKey("heard", pdf, "r.d1"), ["ranges": [[1, 3]]], ten - 2 * day), (SyncKey("heard", pdf, "r.d1"), ["ranges": [[5, 8]]], ten - 3 * day),
            (SyncKey("pref", "rate", "v"), ["v": 120], 0)]
        var first: (String, String)?
        seeds("首次开启", 300) { _, g in
            let d = Device("mac00000000000a")
            for x in (all + all).shuffled(using: &g) { try need(d.w.adopt(x.0, x.1, t: x.2) != nil, "编不出 \(x.0)") }
            try need(d.store.allHeld().isEmpty && d.store.lost.isEmpty, "不该有写不出去的与落败的")
            for o in d.store.allOwn { try need(all.contains { $0.0 == o.record.key && $0.2 == o.record.t }, "时间不是给定的：\(o.record)") }
            let now = try (self.own(d.store), dump(d.store))
            Self.lock.lock(); defer { Self.lock.unlock() }
            if first == nil { first = now }
            try need(now == first!, "结果随次序变了")
        }
        let d = Device("mac00000000000a")
        for x in all { try d.w.adopt(x.0, x.1, t: x.2) }
        // 较晚的在读与较早的读完同属一个纪元：两行合起来是读完，没有一行正好是这个值，所以要落一次
        XCTAssertEqual(try d.doc(pdf).read.shown, "done")
        XCTAssertTrue(d.store.pending().contains { $0.record.key == SyncKey("read", pdf, "st") })
        XCTAssertFalse(d.store.pending().contains { $0.record.key == SyncKey("doc", pdf, "info") }, "只有一个值的已在业务表里")
        XCTAssertTrue(try d.doc(pdf).archived(), "没给 cut 的归档，界限是它自己的时间：更早的加入作废")
        XCTAssertEqual(d.store.unwritten().count, d.store.allOwn.count)
    }
    private static let lock = NSLock()
    /// 编出来的值写不出去：标 held，其余照编；业务表改短之后正常写，held 随之清掉
    func test首次开启_编不出的标held() throws {
        let d = Device("mac00000000000a"), key = SyncKey("note", "n_1", "text")
        XCTAssertNil(try d.w.adopt(key, ["text": .str(String(repeating: "长", count: 400_000))], t: ten))
        XCTAssertNil(d.store.item(key)); XCTAssertEqual(d.store.allHeld(), [key])
        try d.w.write(key, ["text": "短"], at: ten)
        XCTAssertEqual(d.store.allHeld(), [])
    }
    /// 开启之后接着正常写：时间晚于编进来的
    func test首次开启之后再写_晚于编的那一条() throws {
        let d = Device("mac00000000000a"), key = SyncKey("flag", "paper:a", "v")
        try d.w.adopt(key, ["color": "red"], t: ten + hour)
        let r = try d.w.write(key, ["color": "blue"], at: ten)
        XCTAssertEqual(r?.t, ten + hour + 1)
    }

    // ---------- 先写记录、后写业务文件 ----------
    func test延后落下_连改两次时间递增_补落后算落下() throws {
        let s = SyncMemoryStore(), w = SyncRecorder(s, device: "ios00000000000b", landsLater: true), key = SyncKey("flag", "paper:a", "v")
        let a = try XCTUnwrap(try w.write(key, ["color": "red"], at: ten)), b = try XCTUnwrap(try w.write(key, ["color": "blue"], at: ten))
        XCTAssertGreaterThan(b.t, a.t)
        XCTAssertEqual(s.pending().map(\.record), [b]); XCTAssertEqual(try s.landed(key), b)
        // 业务文件写进去的是前一条：仍算没落下，补落时再写后一条
        try s.land(a)
        XCTAssertEqual(s.pending().map(\.record), [b]); XCTAssertEqual(try s.landed(key), b)
        try s.land(b)
        XCTAssertEqual(s.pending(), []); XCTAssertEqual(try s.landed(key), b)
    }
    /// 写业务文件的途中收到了别台较新的：写进去的那一条算看见了，较新的仍挂着
    func test落下的途中合并结果变了_不算落下() throws {
        let s = SyncMemoryStore(), w = SyncRecorder(s, device: "ios00000000000b", landsLater: true), key = SyncKey("flag", "paper:a", "v")
        let mine = try XCTUnwrap(try w.write(key, ["color": "red"], at: ten))
        let other = SyncRecord(key, t: ten + minute, d: "mac00000000000a", val: ["color": "green"])
        try s.receive([other])
        try s.land(mine)
        XCTAssertEqual(s.pending().map(\.record), [other]); XCTAssertEqual(try s.landed(key), mine)
        // 用户照他看见的改：时间接在看见的那一条后面，压不过还没看见的
        try w.write(key, ["color": "blue"], at: ten + 1)
        XCTAssertEqual(try s.get(key), other)
    }
    /// 手机上的一连串操作：全部没落下时，结果与立即落下的一样
    func test延后落下_与立即落下结果相同() throws {
        func run(_ later: Bool) throws -> String {
            let s = SyncMemoryStore(), w = SyncRecorder(s, device: "ios00000000000b", landsLater: later), L = "pl_aaaaaaaaaa"
            try w.write(SyncKey("doc", pdf, "info"), ["title": "题名", "kind": "pdf", "created": 1], at: ten)
            try w.write(SyncKey("list", L, "made"), ["created": 1], at: ten)
            try w.archive(pdf, true, at: ten); try w.addMember(L, pdf, added: ten, at: ten); try w.removeMember(L, pdf, at: ten)
            try w.read(pdf, state: "done", progress: 100, at: ten); try w.read(pdf, state: "unread", progress: 0, resetAt: ten, at: ten)
            try w.write(SyncKey("note", "n_1", "made"), noteMade(pdf, "原文", ten), at: ten); try w.delete("note", "n_1", at: ten)
            try w.remove(pdf, at: ten); try w.restore(pdf, at: ten)
            XCTAssertEqual(s.pending().isEmpty, !later)
            return try dump(s)
        }
        XCTAssertEqual(try run(true), try run(false))
    }

    /// 同一批里先写别名、再写那一篇：取时间时已照新的一组算
    func test同一批里写了别名_随后的写照新的一组取时间() throws {
        let d = Device("mac00000000000a"), key = SyncKey("flag", "paper:a", "v"), w = d.w
        try d.take([SyncRecord(key, t: ten + day, d: "ios00000000000b", val: ["color": "red"])])
        try w.write(SyncKey("rating", pdf, "v"), ["level": 1], at: ten)
        try w.write(SyncKey("alias", pdf, "to"), ["to": "paper:a"], at: ten)
        XCTAssertEqual(try w.write(SyncKey("flag", pdf, "v"), ["color": "blue"], at: ten)?.t, ten + day + 1)
        XCTAssertEqual(try d.doc(pdf).flag, "blue")
    }

    // ---------- 一次加多篇 ----------
    func test一次加多篇_与逐篇加次序相同() throws {
        let a = Device("mac00000000000a"), b = Device("mac00000000000a"), L = "pl_aaaaaaaaaa", uids = (0..<9).map { "paper:p\(8 - $0)" }
        for d in [a, b] { try d.w.write(SyncKey("list", L, "made"), ["created": 1], at: ten); try d.w.addMember(L, "paper:z", added: ten, at: ten) }
        try a.w.addMembers(L, uids, added: ten, at: ten + 1)
        for u in uids { try b.w.addMember(L, u, added: ten, at: ten + 1) }
        XCTAssertEqual(try a.order(L), ["paper:z"] + uids)
        XCTAssertEqual(try dumpItems(a.store), try dumpItems(b.store))
    }
    /// 写不出去的类不算 held：新版程序留在库里的，旧版跳过它，照常写别的
    func test库里有不认得的类_跳过而不标held() throws {
        let temp = try TempFolder(), w = Disk(Device("mac00000000000a"), temp.url.appendingPathComponent("同步")), key = SyncKey("prod", "x", "made")
        try w.start(ten)
        w.store.putOwn(SyncOwn(record: SyncRecord(key, t: ten, d: w.d.id, val: ["x": 1])))
        XCTAssertNil(try w.log.delay(now: ten + 1))
        try w.w.write(SyncKey("flag", "paper:a", "v"), ["color": "red"], at: ten + 1)
        XCTAssertEqual(try w.write(ten + 40 * day).lines, 1)         // 这一次也重写快照
        XCTAssertEqual(w.store.allHeld(), []); XCTAssertEqual(w.store.own(key)?.written, false)
    }
}
