import XCTest
import ReaderSync

/// 只用公开的接口与真正的 SQLite，照两端接入时的用法走一遍。这里不用 @testable：编译得过，就说明公开的部分够用
final class PublicTests: XCTestCase {
    private let ten: Int64 = 1_797_328_800_000, minute: Int64 = 60_000, hour: Int64 = 3_600_000
    private let pdf = "pdf:" + String(repeating: "1", count: 32), L = "pl_aaaaaaaaaa"
    private let mac = "mac00000000000a", ios = "ios00000000000b"
    private var temp: URL!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("ReaderSyncTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: temp) }

    private struct AllHere: SyncDownloads {
        func state(of url: URL) -> SyncDownload { .ready }
        func request(_ url: URL) {}
    }
    private func log(_ s: SQLiteStore, _ d: String) -> SyncLog { SyncLog(root: temp.appendingPathComponent("同步"), store: s, device: d, downloads: AllHere()) }
    private func info(_ d: String) -> SyncDeviceInfo { SyncDeviceInfo(d: d, kind: String(d.prefix(3)), name: "测试", app: "1") }

    /// 业务表：这里只放几样，够看出落库对不对
    private final class Business {
        var docs: [String: String] = [:], lists: [String: [String]] = [:]
        /// 照 README 的次序落库：重算受影响的文献与清单，写业务表，再逐条 land
        func apply(_ c: SyncChanges, _ s: SQLiteStore) throws {
            let v = try SyncView(s)
            for u in c.docs {
                let d = try SyncMerge.docState(u, in: v)
                docs[u] = d.present ? "\(d.read.shown) \(d.read.p) \(d.flag ?? "-") \(d.notes.map(\.shownText)) \(try d.archived())" : nil
                for i in try s.pending(owners: d.group) { try s.land(i.record) }
            }
            for l in c.lists {
                let x = try SyncMerge.listState(l, in: v)
                lists[l] = x.exists ? try x.members().map(\.uid) : nil
                for i in try s.pending(owners: [l]) { try s.land(i.record) }
            }
        }
    }

    func test首次开启_读入_落库_写出_两端一致() throws {
        let a = try SQLiteStore(), b = try SQLiteStore(), phone = Business(), desk = Business()
        // 电脑首次开启：把现有的编成记录，写快照
        try a.transaction {
            let w = SyncRecorder(a, device: mac)
            try w.adopt(SyncKey("doc", pdf, "info"), ["title": "题名", "kind": "pdf", "created": .int(ten - hour)], t: ten - hour)
            try w.adopt(SyncKey("read", pdf, "st"), ["s": "reading", "p": 40, "r": 0], t: ten - hour)
            try w.adopt(SyncKey("note", "n_1", "made"), ["doc": .str(pdf), "kind": "me", "created": .int(ten), "text": "原文", "anchor": ["b": 3, "q": "引文", "t": "段首", "draft": "9c41d07be2aa5f10"]], t: ten)
            try w.adopt(SyncKey("list", L, "made"), ["created": 1], t: ten - hour)
            try w.adopt(SyncKey("list", L, "name"), ["name": "清单"], t: ten - hour)
            try w.adopt(.member(L, pdf, "in"), ["on": 1, "added": .int(ten - hour)], t: ten - hour)
        }
        XCTAssertEqual(try a.pending(), []); XCTAssertEqual(try a.allHeld(), [])
        XCTAssertTrue(try log(a, mac).start(info(mac), now: ten).snapshot)
        XCTAssertEqual(try a.unwritten(), [])
        // 手机读入
        try log(b, ios).start(info(ios), now: ten)
        func read(_ s: SQLiteStore, _ d: String, _ t: Business) throws {
            let r = try log(s, d).read()
            XCTAssertEqual(r.folder, .ready); XCTAssertFalse(r.own.restored); XCTAssertEqual(r.tally.broken + r.tally.invalid + r.tally.newer + r.tally.unknown, 0)
            for from in stride(from: 0, to: r.records.count, by: 3) {           // 分批，各批一个交易
                try s.transaction { try t.apply(s.receive(Array(r.records[from..<min(from + 3, r.records.count)])), s) }
            }
            try r.savePositions(to: s)
            XCTAssertEqual(try s.pending(), [])
        }
        try read(b, ios, phone)
        XCTAssertEqual(phone.docs, [pdf: "reading 40 - [\"原文\"] false"]); XCTAssertEqual(phone.lists, [L: [pdf]])
        // 手机改：先写记录，提交后写业务文件，再 land
        let w = SyncRecorder(b, device: ios, landsLater: true), key = SyncKey("note", "n_1", "text")
        let changed = try b.transaction { [try w.write(key, ["text": "手机改的"], base: b.landed(key)?.stamp, at: ten + minute), try w.write(SyncKey("flag", pdf, "v"), ["color": "red"], at: ten + minute)] }
        XCTAssertEqual(try b.pending().count, 2)
        for r in changed { try b.land(XCTUnwrap(r)) }
        XCTAssertEqual(try b.pending(), [])
        XCTAssertEqual(try log(b, ios).write(info(ios), now: ten + 2 * minute).lines, 2)
        try read(a, mac, desk)
        XCTAssertEqual(desk.docs[pdf], "reading 40 red [\"手机改的\"] false")
        XCTAssertEqual(try a.lost(), [])
    }

    /// 手机写完登记项就退出，业务文件没写：重新打开后照 `pending` 补落
    func test重新打开后补落() throws {
        let path = temp.appendingPathComponent("sync.sqlite3").path, key = SyncKey("flag", pdf, "v")
        do { let s = try SQLiteStore(path); try SyncRecorder(s, device: ios, landsLater: true).write(key, ["color": "red"], at: ten) }
        let s = try SQLiteStore(path), wait = try s.pending()
        XCTAssertEqual(wait.map(\.record.val), [["color": "red"]]); XCTAssertEqual(try s.landed(key)?.t, ten)
        XCTAssertEqual(try SyncRecorder(s, device: ios, landsLater: true).write(key, ["color": "blue"], at: ten)?.t, ten + 1)
        for i in try s.pending() { try s.land(i.record) }
        XCTAssertEqual(try s.pending(), []); XCTAssertEqual(try s.get(key)?.val, ["color": "blue"])
    }
    func test交易出错整个退回() throws {
        let s = try SQLiteStore()
        struct Stop: Error {}
        XCTAssertThrowsError(try s.transaction { try SyncRecorder(s, device: mac).write(SyncKey("flag", pdf, "v"), ["color": "red"], at: ten); throw Stop() })
        XCTAssertEqual(try s.unwritten(), []); XCTAssertNil(try s.item(SyncKey("flag", pdf, "v")))
    }
    func test值与文字互换() throws {
        let v: SyncObject = ["b": [1, "é"], "a": ["x": "换行\n"]], text = try SyncCodec.text(v)
        XCTAssertEqual(text, "{\"a\":{\"x\":\"换行\\n\"},\"b\":[1,\"é\"]}"); XCTAssertEqual(try SyncCodec.object(text), v)
        for bad in ["", "[]", "{", "{}x"] { XCTAssertThrowsError(try SyncCodec.object(bad), bad) { XCTAssertEqual($0 as? SyncCodecError, .unreadable) } }
    }

    // ---------- 一千篇的清单 ----------
    private func time(_ what: String, _ s: SQLiteStore, _ body: () throws -> Void) rethrows -> (queries: Int, ms: Double) {
        s.reset()
        let from = DispatchTime.now().uptimeNanoseconds
        try body()
        let ms = Double(DispatchTime.now().uptimeNanoseconds - from) / 1e6
        print("[一千篇] \(what)：\(s.count) 句，\(String(format: "%.1f", ms)) 毫秒，最长的交易 \(String(format: "%.1f", s.longest * 1000)) 毫秒")
        return (s.count, ms)
    }
    /// 查询句数不随篇数增加，时间另打印出来。时间随机器与编译方式变，只设一个宽的上限防止退回逐篇整读
    func test一千篇的清单_查询句数与耗时() throws {
        let s = try SQLiteStore(temp.appendingPathComponent("big.sqlite3").path), all = (0..<1000).map { "paper:p\($0)" }
        try s.transaction {
            let w = SyncRecorder(s, device: mac)
            try w.write(SyncKey("list", L, "made"), ["created": 1], at: ten)
            for u in all {
                try w.write(SyncKey("doc", u, "info"), ["title": .str("题名 " + u), "kind": "paper", "created": 1], at: ten)
                for i in 0..<5 { try w.write(SyncKey("note", "n_\(u)_\(i)", "made"), ["doc": .str(u), "kind": "me", "created": .int(ten), "text": "原文", "anchor": ["b": 3, "q": "引文", "t": "段首", "draft": "9c41d07be2aa5f10"]], at: ten) }
            }
            try w.addMembers(L, all, added: ten, at: ten)
            for u in all.prefix(20) { try w.archive("other:" + u, true, at: ten) }
        }
        XCTAssertEqual(try s.allHeld(), [])
        let read = try time("读成员", s) { XCTAssertEqual(try SyncMerge.order(L, in: SyncView(s)).count, 1000) }
        XCTAssertLessThan(read.queries, 12); XCTAssertLessThan(read.ms, 1000)
        let w = { SyncRecorder(s, device: self.mac) }
        let one = try time("再加一篇", s) { try s.transaction { _ = try w().addMember(L, "paper:new", added: ten, at: ten + 1) } }
        XCTAssertLessThan(one.queries, 60); XCTAssertLessThan(one.ms, 1000)
        let many = try time("一次再加一百篇", s) { try s.transaction { try w().addMembers(L, (0..<100).map { "paper:q\($0)" }, added: ten, at: ten + 2) } }
        XCTAssertLessThan(many.queries, 5000); XCTAssertLessThan(many.ms, 5000)
        let out = try time("移出一篇", s) { try s.transaction { try w().removeMember(L, "paper:p500", at: ten + 3) } }
        XCTAssertLessThan(out.queries, 60); XCTAssertLessThan(out.ms, 1000)
        let name = try time("改名", s) { try s.transaction { _ = try w().write(SyncKey("list", L, "name"), ["name": "新名"], at: ten + 4) } }
        XCTAssertLessThan(name.queries, 40); XCTAssertLessThan(name.ms, 1000)
        let lists = try time("列出清单", s) { XCTAssertEqual(try SyncMerge.lists(in: SyncView(s)).count, 1) }
        XCTAssertLessThan(lists.queries, 30); XCTAssertLessThan(lists.ms, 1000)
        XCTAssertEqual(try SyncMerge.order(L, in: SyncView(s)).suffix(2), ["paper:q98", "paper:q99"])
        // 首次写出：快照分批处理，一个交易不长
        _ = try time("首次写出", s) { try log(s, mac).start(info(mac), now: ten + 5) }
        XCTAssertEqual(try s.unwritten(), [])
        // 另一台读入这些，分批收
        let b = try SQLiteStore()
        _ = try time("另一台收下", b) {
            let r = try log(b, ios).read()
            for from in stride(from: 0, to: r.records.count, by: 200) { try b.transaction { _ = try b.receive(Array(r.records[from..<min(from + 200, r.records.count)])) } }
        }
        XCTAssertEqual(try SyncMerge.order(L, in: SyncView(b)), try SyncMerge.order(L, in: SyncView(s)))
        // 库还原：从自己的文件读回全部
        let back = try SQLiteStore()
        var taken: SyncLog.OwnResult?
        _ = try time("还原后读回自己的", back) { taken = try log(back, mac).readOwn() }
        let own = try XCTUnwrap(taken)
        XCTAssertTrue(own.restored); XCTAssertEqual(own.changed.docs.count, 1121)
        XCTAssertEqual(try SyncMerge.order(L, in: SyncView(back)), try SyncMerge.order(L, in: SyncView(s)))
        try log(back, mac).doneRestoring()
        XCTAssertFalse(try log(back, mac).readOwn().restored)
    }
}
