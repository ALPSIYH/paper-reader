import XCTest
@testable import ReaderSync

/// 条文 9.2 的 B1 至 B11、9.3 的 C4，以及 6.5 的还原与取不到自己的目录
final class FileTests: XCTestCase {
    private let log = "changes-202612.jsonl"
    private let a = "pdf:" + String(repeating: "1", count: 32)
    private var temp: TempFolder!
    private var made = 0
    override func setUpWithError() throws { temp = try TempFolder() }
    override func tearDown() { temp = nil }

    private func disk(_ id: String, root: URL? = nil) -> Disk { Disk(Device(id), root ?? temp.url.appendingPathComponent("同步")) }
    /// 一台写的、一台读的，共用一个目录
    private func pair() throws -> (Disk, Disk) {
        let w = disk("mac00000000000a"), r = disk("ios00000000000b")
        try w.start(ten); try r.start(ten)
        return (w, r)
    }
    private func flag(_ d: Disk, _ uid: String, _ color: String, at: Int64) throws { try d.w.write(SyncKey("flag", uid, "v"), ["color": .str(color)], at: at) }
    private func note(_ d: Disk, _ id: String, _ text: String, at: Int64) throws { try d.w.write(SyncKey("note", id, "text"), ["text": .str(text)], at: at) }
    /// 归并结果里与文件收发无关的部分
    private func dump(_ d: Disk) throws -> String { try dumpItems(d.store) }
    /// 只读一次、从没读过的设备，给出收齐时应有的结果
    private func fresh(_ root: URL) throws -> (String, SyncLog.ReadResult) {
        let d = disk("ios0000000000ff", root: root)
        made += 1
        let r = try d.read()
        return (try dump(d), r)
    }
    private func keys(_ r: SyncLog.ReadResult) -> [String] { r.records.map(\.key.k) }

    func testMigrationRefreshReachesPhoneBeforeNewMonthlyFile() throws {
        let (mac, phone) = try pair()
        _ = try phone.read()
        try note(mac, "n_1", "review", at: ten + 1)
        XCTAssertEqual(try mac.log.write(mac.info, now: ten + 2, all: true).lines, 1)
        let refresh = try mac.log.write(mac.info, now: ten + 3, refreshSnapshot: true)
        XCTAssertTrue(refresh.snapshot)
        XCTAssertEqual(refresh.lines, 0)
        let changes = mac.file(log)
        let pending = temp.url.appendingPathComponent("pending")
        try FileManager.default.moveItem(at: changes, to: pending)
        XCTAssertEqual(keys(try phone.read()), ["n_1"])
        let before = try dump(phone)
        try FileManager.default.moveItem(at: pending, to: changes)
        _ = try phone.read()
        XCTAssertEqual(try dump(phone), before)
        XCTAssertFalse(try mac.log.write(mac.info, now: ten + 4).snapshot)
    }

    // 一个只有变更文件的设备目录，内容由测试逐字节给
    private func bare(_ lines: [SyncLine]) throws -> (Disk, [UInt8]) {
        let w = disk("mac00000000000a")
        try w.start(ten)
        try FileManager.default.removeItem(at: w.file("snapshot.json"))
        return (w, try lines.flatMap { try SyncCodec.encode($0) })
    }
    private func samples() -> [SyncLine] {
        [SyncLine(n: 1, SyncRecord(SyncKey("note", "n_1", "text"), t: 1, d: "mac00000000000a", val: ["text": "第一句😀"])),
         SyncLine(n: 2, SyncRecord(SyncKey("flag", a, "v"), t: 2, d: "mac00000000000a", val: ["color": "red"])),
         SyncLine(n: 3, SyncRecord(SyncKey("note", "n_2", "text"), t: 3, d: "mac00000000000a", val: ["text": "第二句\n换行"]))]
    }

    // 在每个给定的字节处截断，读一次；补上其余，再读一次
    private func cutEverywhere(_ cuts: (([UInt8]) -> [Int])) throws {
        let (w, all) = try bare(samples())
        try w.put(log, all)
        let whole = try fresh(w.root).0
        for cut in cuts(all) {
            try w.put(log, Array(all[..<cut]))
            let r = disk("ios00000000000b", root: w.root)
            let first = try r.read()
            XCTAssertEqual(first.records.count, all[..<cut].filter { $0 == 0x0A }.count, "断在 \(cut)")
            XCTAssertEqual(first.tally, SyncLog.Tally(), "断在 \(cut)：半行不算坏行")
            let h = try FileHandle(forWritingTo: w.file(log))
            try h.seekToEnd(); try h.write(contentsOf: Data(all[cut...])); try h.close()
            let second = try r.read()
            XCTAssertEqual(first.records.count + second.records.count, 3, "断在 \(cut)：没读漏也没重读")
            XCTAssertEqual(second.tally, SyncLog.Tally())
            XCTAssertEqual(try dump(r), whole)
            XCTAssertTrue(try r.read().records.isEmpty)
        }
    }
    func testB1_在每个字节处截断_第一次不读半行_补上后读全() throws {
        try cutEverywhere { Array(0...$0.count) }
    }
    func testB3_断在汉字的字节中间() throws {
        try cutEverywhere { b in b.indices.filter { b[$0] & 0xC0 == 0x80 } }        // 后续字节之前，即一个字的中间
        // 断在字中间后又追加：半行被隔开，后面的照读
        let (w, all) = try bare(samples())
        let cut = all.indices.first { all[$0] & 0xC0 == 0x80 }!
        try w.put(log, Array(all[..<cut]) + [0x0A] + all)
        let r = disk("ios00000000000b", root: w.root), got = try r.read()
        XCTAssertEqual(got.tally.broken, 1); XCTAssertEqual(got.records.count, 3)
    }

    func testB2_断在半行后又追加_坏行计数_其余都读到_重写的补回() throws {
        let (w, r) = try pair()
        try flag(w, a, "red", at: ten + 1); try w.write(ten + 1)
        let good = try w.bytes(log), before = SyncMemoryStore(copy: w.store)
        try note(w, "n_1", "要补回的一句", at: ten + 2); try flag(w, "paper:b", "blue", at: ten + 2)
        // 写到一半断电：文件里是半行，库里还没标 out=1
        let halfway = SyncMemoryStore(copy: w.store)
        try w.write(ten + 2)
        let full = try w.bytes(log)
        // 最后一种只断掉了行尾的换行：补上换行之后它本来就是完整的一行，不算坏行
        for (cut, bad) in [(good.count + 1, 1), (good.count + 60, 1), (full.count - 1, 0)] {
            try w.put(log, Array(full[..<cut]))
            w.store = SyncMemoryStore(copy: halfway)
            w.store.setFilePosition(device: w.d.id, name: log, before.filePosition(device: w.d.id, name: log))
            w.store.setCounter(.nextN, 100)
            let out = try w.write(ten + 3)
            XCTAssertFalse(out.own.restored)
            let late = disk("ios00000000000c", root: w.root), got = try late.read()
            XCTAssertEqual(got.tally.broken, bad, "断在 \(cut)")
            XCTAssertEqual(Set(keys(got)), [a, "n_1", "paper:b"])
            XCTAssertEqual(late.store.filePosition(device: w.d.id, name: log)?.bad, bad)
            try flag(w, "paper:c", "red", at: ten + 4); try w.write(ten + 4)
            XCTAssertEqual(keys(try late.read()), ["paper:c"])                              // 坏行不挡住后面的增量
            XCTAssertEqual(late.store.filePosition(device: w.d.id, name: log)?.bad, bad)
        }
        try r.read()
        XCTAssertEqual(r.store.item(SyncKey("note", "n_1", "text"))?.record.val, ["text": "要补回的一句"])
    }

    func testB4_文件变小_被换掉_出现冲突副本_结果不变() throws {
        let (w, r) = try pair()
        for i in 0..<5 { try flag(w, "paper:\(i)", "red", at: ten + Int64(i)); try w.write(ten + Int64(i)) }
        try r.read()
        let all = try w.bytes(log), whole = try dump(r)
        // 变小：从头读
        let two = all.split(separator: 0x0A).prefix(2).flatMap { $0 + [0x0A] }
        try w.put(log, two)
        XCTAssertEqual(keys(try r.read()).sorted(), ["paper:0", "paper:1"])
        XCTAssertEqual(try dump(r), whole)
        // 换成另一份（文件标识变了），比原来大：也从头读，不是从上次的位置接着读
        _ = try SyncFiles(downloads: w.cloud).replace(w.file(log), with: all)
        XCTAssertEqual(try r.read().records.count, 5)
        XCTAssertEqual(try dump(r), whole)
        // 同一个文件、大小不变而内容换了
        let i = try XCTUnwrap(String(decoding: all, as: UTF8.self).range(of: "paper:4")).upperBound
        var other = String(decoding: all, as: UTF8.self); other.replaceSubrange(other.index(before: i)..<i, with: "9")
        try w.put(log, Array(other.utf8))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 5)], ofItemAtPath: w.file(log).path)
        XCTAssertTrue(keys(try r.read()).contains("paper:9"))
        // 同一个文件变大了，但上次读到的地方不再是行尾
        try w.put(log, Array("{\"坏\":".utf8) + [0x0A] + all)
        XCTAssertEqual(try r.read().records.count, 5)
        // 冲突副本照读，只读不改，也不会往里写
        let copy = "changes-202612 2.jsonl"
        try w.put(copy, try SyncCodec.encode(SyncLine(n: 90, SyncRecord(SyncKey("flag", "paper:x", "v"), t: ten, d: w.d.id, val: ["color": "blue"]))))
        let kept = try w.bytes(copy)
        XCTAssertEqual(keys(try r.read()), ["paper:x"])
        try flag(w, "paper:y", "red", at: ten + 9)
        XCTAssertEqual(try w.write(ten + 9).lines, 1)
        XCTAssertEqual(try w.bytes(copy), kept)
        XCTAssertEqual(keys(try r.read()), ["paper:y"])
    }

    func testB5_没有下载_列出并请求_其他设备照常_下载后补上_没有阻塞的打开() throws {
        let (w, r) = try pair(), third = disk("mac00000000000c")
        try third.start(ten)
        for (d, u) in [(w, "paper:a"), (third, "paper:c")] { try flag(d, u, "red", at: ten + 1); try d.write(ten + 1) }
        // 一个是占位文件，一个是系统说没有下载的：把它设成打不开，真去打开就会报错
        try FileManager.default.moveItem(at: w.file(log), to: w.file(".\(log).icloud"))
        w.cloud.states = [:]
        r.cloud.states["\(w.d.id)/snapshot.json"] = .absent
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: w.file("snapshot.json").path)
        let first = try r.read()
        XCTAssertEqual(first.waiting, [SyncLog.FileName(device: w.d.id, name: log), SyncLog.FileName(device: w.d.id, name: "snapshot.json")])
        XCTAssertEqual(Set(r.cloud.requested), ["\(w.d.id)/\(log)", "\(w.d.id)/snapshot.json"])
        XCTAssertEqual(first.failed, []); XCTAssertEqual(first.tally, SyncLog.Tally())
        XCTAssertEqual(keys(first), ["paper:c", "paper:c"].prefix(keys(first).count).map { $0 })
        XCTAssertNotNil(r.store.item(SyncKey("flag", "paper:c", "v"))); XCTAssertNil(r.store.item(SyncKey("flag", "paper:a", "v")))
        XCTAssertEqual(Set(first.devices.map(\.d)), [w.d.id, third.d.id])       // device.json 在，设备照列
        // 下载好了
        try FileManager.default.moveItem(at: w.file(".\(log).icloud"), to: w.file(log))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: w.file("snapshot.json").path)
        r.cloud.states = [:]
        let second = try r.read()
        XCTAssertEqual(second.waiting, [])
        XCTAssertEqual(try dump(r), try fresh(r.root).0)
        // 有副本但不是最新：先读，同时请求，另外计数
        try flag(w, "paper:d", "red", at: ten + 2); try w.write(ten + 2)
        r.cloud.states["\(w.d.id)/\(log)"] = .stale
        let third3 = try r.read()
        XCTAssertEqual(keys(third3), ["paper:d"]); XCTAssertEqual(third3.stale, [SyncLog.FileName(device: w.d.id, name: log)])
        // 读完之后被系统移出本机的，没有变化就不再要求下载
        r.cloud.states["\(w.d.id)/\(log)"] = .absent
        let asked = r.cloud.requested.count
        XCTAssertEqual(try r.read().waiting, []); XCTAssertEqual(r.cloud.requested.count, asked)
        // 整个设备目录没有下载；device.json 没有下载的仍算开启过
        r.cloud.states = ["devices/\(third.d.id)": .absent, "\(w.d.id)/device.json": .absent]
        let last = try r.read()
        XCTAssertEqual(last.waiting, [SyncLog.FileName(device: w.d.id, name: "device.json"), SyncLog.FileName(device: third.d.id, name: "")].sorted { $0.device < $1.device })
        XCTAssertEqual(last.devices, [])
    }

    func testB6_写出后标已写之前退出_再写结果不变() throws {
        let (w, r) = try pair()
        try flag(w, a, "red", at: ten + 1); try note(w, "n_1", "一句", at: ten + 1)
        let before = SyncMemoryStore(copy: w.store)
        try w.write(ten + 1)
        let once = try fresh(w.root).0, size = try w.bytes(log).count
        // 退出发生在存好序号之后、标 out=1 之前
        before.setCounter(.nextN, w.store.counter(.nextN))
        w.store = before
        XCTAssertEqual(w.store.unwritten().count, 2)
        let out = try w.write(ten + 2)
        XCTAssertFalse(out.own.restored)
        XCTAssertEqual(w.store.unwritten().count, 0)
        XCTAssertEqual(try w.bytes(log).count, size)            // 从自己的文件里认出已经写成了，不必重写
        XCTAssertEqual(try fresh(w.root).0, once)
        // 同一批真的重写了一遍，结果也不变
        try w.put(log, try w.bytes(log) + w.bytes(log))
        XCTAssertEqual(try fresh(w.root).0, once)
        try r.read(); try r.read()
        XCTAssertEqual(try dump(r), once)
    }

    func testB7_快照条数不符或半份_不用它_变更文件照读() throws {
        let (w, _) = try pair()
        try flag(w, a, "red", at: ten + 1); try w.write(ten + 1)
        try flag(w, "paper:b", "blue", at: ten + 2); try w.write(ten + 2)
        try w.log.writeSnapshot(ten + 2)
        let ok = try w.bytes("snapshot.json"), whole = try fresh(w.root).0
        XCTAssertEqual(try w.snapshotBody()["count"], 2)
        let wrong = Array(String(decoding: ok, as: UTF8.self).replacingOccurrences(of: "\"count\":2", with: "\"count\":3").utf8)
        for bad in [wrong, Array(ok[..<(ok.count / 2)]), []] {
            try w.put("snapshot.json", bad)
            let (text, r) = try fresh(w.root)
            XCTAssertEqual(text, whole)
            XCTAssertEqual(r.damaged, [SyncLog.FileName(device: w.d.id, name: "snapshot.json")])
        }
        // 上次读进来的还在；换成好的之后不再报
        let r = disk("ios00000000000d", root: w.root)
        try r.read()
        XCTAssertEqual(try r.read().damaged.count, 1)
        try w.put("snapshot.json", ok)
        XCTAssertEqual(try r.read().damaged.count, 0)
        // 变更文件不在时，单靠快照也收齐
        try FileManager.default.removeItem(at: w.file(log))
        XCTAssertEqual(try fresh(w.root).0, whole)
        // 快照里一条不认得、一条不合规定的，其余照用；新版的快照留着等更新
        let mixed = String(decoding: ok, as: UTF8.self).replacingOccurrences(of: "\"color\":\"blue\"", with: "\"color\":5")
        try w.put("snapshot.json", Array(mixed.utf8))
        let (_, m) = try fresh(w.root)
        XCTAssertEqual(m.records.count, 1); XCTAssertEqual(m.tally.invalid, 1)
        try w.put("snapshot.json", Array("{\"v\":2,\"rows\":[]}".utf8))
        XCTAssertEqual(try fresh(w.root).1.tally.newer, 1)
    }

    func testB8_换月与超过8MiB换号_都读到_旧文件都在() throws {
        let (w, _) = try pair()
        try flag(w, a, "red", at: ten); try w.write(ten)
        let old = try w.bytes(log)
        // 一批 12 MB，超过一个文件装得下的
        let long = String(repeating: "长", count: 100_000), next = ten + 20 * day     // 2027-01-04
        for i in 0..<40 { try note(w, "n_\(i)", long + "\(i)", at: next) }
        XCTAssertEqual(try w.write(next).lines, 40)
        XCTAssertEqual(w.names, [log, "changes-202701-2.jsonl", "changes-202701.jsonl", "device.json", "snapshot.json"])
        for n in w.names where n.hasSuffix(".jsonl") { XCTAssertLessThanOrEqual(try w.bytes(n).count, 8 << 20) }
        XCTAssertGreaterThan(try w.bytes("changes-202701.jsonl").count, 7 << 20)
        XCTAssertEqual(try w.bytes(log), old)
        // 只看变更文件，也收得齐
        try FileManager.default.removeItem(at: w.file("snapshot.json"))
        let d = disk("ios0000000000ff", root: w.root)
        XCTAssertEqual(try d.read().records.count, 41)
        // 之后接着写最大的号；已满的小号不动
        try flag(w, a, "blue", at: next + 1); try w.write(next + 1)
        XCTAssertEqual(keys(try d.read()), [a])
        XCTAssertEqual(try w.lines("changes-202701.jsonl") + w.lines("changes-202701-2.jsonl"), 41)
        // 月份照 UTC，取写出的时间，与记录的 t 无关
        XCTAssertEqual(SyncLog.month(1_798_761_599_999), "202612"); XCTAssertEqual(SyncLog.month(1_798_761_600_000), "202701")
        try flag(w, a, "red", at: 5); try w.write(1_801_440_000_000)
        XCTAssertTrue(w.names.contains("changes-202702.jsonl"))
    }
    func testB8_自己的文件被移出本机_改写下一个号() throws {
        let (w, r) = try pair()
        try flag(w, a, "red", at: ten); try w.write(ten)
        let first = try w.bytes(log)
        for n in [log, "device.json"] { w.cloud.states["\(w.d.id)/\(n)"] = .absent }       // 内容是读过的，只是副本不在了
        try flag(w, "paper:b", "red", at: ten + 1)
        XCTAssertEqual(try w.write(ten + 1).lines, 1)
        XCTAssertEqual(w.cloud.requested, ["\(w.d.id)/\(log)"])           // device.json 不必下载，整份换掉
        XCTAssertEqual(try w.bytes(log), first); XCTAssertEqual(try w.lines("changes-202612-2.jsonl"), 1)
        w.cloud.states = [:]                                  // 回来之后仍写最大的号
        try flag(w, "paper:c", "red", at: ten + 2); try w.write(ten + 2)
        XCTAssertEqual(try w.lines("changes-202612-2.jsonl"), 2)
        XCTAssertEqual(Set(keys(try r.read())), [a, "paper:b", "paper:c"])
    }

    func testB9_累计过2MiB后连续写一百批_当天只重写一次快照() throws {
        let (w, _) = try pair()
        let tomorrow = ten + day
        var snaps = 0
        func batch(_ i: Int, _ now: Int64, _ size: Int) throws {
            try note(w, "n_\(i % 7)", String(repeating: "a", count: size) + "\(i)", at: now)
            if try w.write(now).snapshot { snaps += 1 }
        }
        // 开启当天已经写过一次，累计过了也不再写
        for i in 0..<4 { try batch(i, ten + Int64(i), 700_000) }
        XCTAssertEqual(snaps, 0); XCTAssertGreaterThan(w.store.counter(.snapBytes), 2 << 20)
        for i in 0..<100 { try batch(i, tomorrow + Int64(i) * minute, 60_000) }
        XCTAssertEqual(snaps, 1)
        XCTAssertGreaterThan(w.store.counter(.snapBytes), 2 << 20)
        // 再过一天又一次；没过 2 MiB 的日子不写；新的月份第一次写出时写
        try batch(0, tomorrow + day, 10); XCTAssertEqual(snaps, 2)
        try batch(1, tomorrow + 2 * day, 10); XCTAssertEqual(snaps, 2)
        try batch(2, ten + 20 * day, 10); XCTAssertEqual(snaps, 3)
        // 没有东西要写时不写
        XCTAssertFalse(try w.write(ten + 60 * day).snapshot)
        // through 盖住此前的全部序号，items 是每个登记项的最后一条
        let body = try w.snapshotBody(), items = try XCTUnwrap(body["items"]?.array)
        XCTAssertEqual(body["through"], .int(w.store.counter(.nextN) - 1)); XCTAssertEqual(body["count"], 7); XCTAssertEqual(items.count, 7)
        XCTAssertEqual(Set(items.map { $0.object!["k"]!.string! }), Set((0..<7).map { "n_\($0)" }))
    }

    func testB10_快慢混写() throws {
        let (w, r) = try pair()
        let p = SyncKey("read", a, "st"), key = SyncKey("flag", a, "v"), speech = SyncKey("pos", a, "speech")
        func saw(_ k: SyncKey) throws -> SyncObject? { try r.read(); return r.store.item(k)?.record.val }
        XCTAssertNil(try w.log.delay(now: ten))
        // 由未读变在读是快的
        try w.w.read(a, state: "reading", progress: 10, at: ten + 1000)
        XCTAssertEqual(try w.log.delay(now: ten + 1000), 3000)
        let t0 = ten + 4000
        XCTAssertEqual(try w.write(t0, all: false).lines, 1)
        // 只有进度增加：等满 5 分钟
        try w.w.read(a, state: "reading", progress: 20, at: t0 + minute)
        XCTAssertEqual(try w.log.delay(now: t0 + minute), 4 * minute)
        XCTAssertEqual(try w.write(t0 + minute, all: false).lines, 0)
        // 期间标旗标：旗标先走，进度留下
        try flag(w, a, "red", at: t0 + 2 * minute)
        XCTAssertEqual(try w.log.delay(now: t0 + 2 * minute), 3000)
        XCTAssertEqual(try w.write(t0 + 2 * minute + 3000, all: false).lines, 1)
        XCTAssertEqual(try saw(key), ["color": "red"]); XCTAssertEqual(try saw(p)?["p"], 10)
        // 到期：期间改了几次，写出的仍是一条
        try w.w.read(a, state: "reading", progress: 30, at: t0 + 3 * minute)
        XCTAssertEqual(try w.write(t0 + 5 * minute - 1, all: false).lines, 0)
        XCTAssertEqual(try w.log.delay(now: t0 + 5 * minute), 0)
        XCTAssertEqual(try w.write(t0 + 5 * minute, all: false).lines, 1)
        XCTAssertEqual(try saw(p)?["p"], 30)
        // 「立即写出」：两者都在
        let t1 = t0 + 6 * minute
        try w.w.read(a, state: "reading", progress: 40, at: t1); try w.w.write(speech, ["b": 1], at: t1); try flag(w, a, "blue", at: t1)
        XCTAssertEqual(try w.write(t1, all: false).lines, 2)            // 旗标，与从没写过的朗读位置
        XCTAssertEqual(try w.write(t1, all: true).lines, 1)
        XCTAssertEqual(try saw(p)?["p"], 40); XCTAssertEqual(try saw(key), ["color": "blue"])
        // 先慢后快按快的算；先快后慢、快的还没写出去，也按快的算
        try w.w.read(a, state: "reading", progress: 50, at: t1 + 1); try w.w.read(a, state: "done", progress: 100, at: t1 + 2)
        XCTAssertFalse(w.store.own(p)!.slow)
        XCTAssertEqual(try w.write(t1 + 3, all: false).lines, 1)
        try w.w.read(a, state: "unread", progress: 0, at: t1 + 4); try w.w.read(a, state: "reading", progress: 1, at: t1 + 5); try w.w.read(a, state: "reading", progress: 2, at: t1 + 6)
        XCTAssertFalse(w.store.own(p)!.slow)
        XCTAssertEqual(try w.write(t1 + 7, all: false).lines, 1)
        XCTAssertEqual(try saw(p)?["p"], 2)
        // 本机的钟往回改过：不等它走回来
        try w.w.write(speech, ["b": 2], at: t1 + 8)
        XCTAssertEqual(try w.write(ten - day, all: false).lines, 1)
    }

    func testB11_没有device_json的目录不采用() throws {
        let (w, r) = try pair()
        try flag(w, a, "red", at: ten + 1); try w.write(ten + 1)
        let info = try w.bytes("device.json")
        try FileManager.default.removeItem(at: w.file("device.json"))
        try Data().write(to: w.root.appendingPathComponent("devices/不是目录"))
        let got = try r.read()
        XCTAssertTrue(got.records.isEmpty); XCTAssertEqual(got.devices, []); XCTAssertEqual(got.damaged, []); XCTAssertEqual(got.failed, []); XCTAssertEqual(got.waiting, [])
        // 有了就读到，之前没有记下位置
        try w.put("device.json", info)
        XCTAssertEqual(keys(try r.read()), [a])
        // 损坏的：设备开启过，数据照读，另外列出
        try w.put("device.json", [0x7B]); try flag(w, "paper:b", "red", at: ten + 2)
        _ = try w.log.start(w.info, now: ten + 2)
        try w.put("device.json", [0x7B])
        let bad = try r.read()
        XCTAssertEqual(Set(keys(bad)), [a, "paper:b"]); XCTAssertEqual(bad.damaged, [SyncLog.FileName(device: w.d.id, name: "device.json")])
    }

    func testC4_min_reader高于本程序_不读不写() throws {
        let (w, r) = try pair(), format = w.root.appendingPathComponent("format.json")
        XCTAssertEqual(try String(contentsOf: format, encoding: .utf8), "{\"format\":1,\"min_reader\":1}")
        try flag(w, a, "red", at: ten + 1); try w.write(ten + 1)
        try flag(w, a, "blue", at: ten + 2)
        func tree() throws -> [String] { try FileManager.default.subpathsOfDirectory(atPath: w.root.path).sorted().map { "\($0) \(SyncFiles(downloads: w.cloud).measure(w.root.appendingPathComponent($0))!)" } }
        try Data("{\"format\":2,\"min_reader\":2}".utf8).write(to: format)
        let before = try tree()
        XCTAssertEqual(try w.write(ten + 2).folder, .newer(2)); XCTAssertEqual(try w.start(ten + 2).folder, .newer(2))
        let got = try r.read()
        XCTAssertEqual(got.folder, .newer(2)); XCTAssertTrue(got.records.isEmpty)
        XCTAssertEqual(try tree(), before)
        XCTAssertEqual(w.store.unwritten().count, 1)            // 记录留着
        // 读不懂、没有下载、不在，分得开，也都不读不写
        try Data("{".utf8).write(to: format); XCTAssertEqual(try w.write(ten + 2).folder, .damaged)
        w.cloud.states["\(w.root.lastPathComponent)/format.json"] = .absent
        XCTAssertEqual(try w.write(ten + 2).folder, .waiting); XCTAssertEqual(w.cloud.requested, ["\(w.root.lastPathComponent)/format.json"])
        w.cloud.states = [:]
        try FileManager.default.removeItem(at: format); XCTAssertEqual(try w.write(ten + 2).folder, .notStarted)
        XCTAssertEqual(try disk("mac00000000000a", root: temp.url.appendingPathComponent("没有")).log.folder(), .noFolder)
        // 能读了就接着来
        try Data("{\"format\":2,\"min_reader\":1}".utf8).write(to: format)
        XCTAssertEqual(try w.write(ten + 3).lines, 1)
        XCTAssertEqual(try String(contentsOf: format, encoding: .utf8), "{\"format\":2,\"min_reader\":1}")       // 已存在就不改
        try r.read(); XCTAssertEqual(try r.store.get(SyncKey("flag", a, "v"))?.val, ["color": "blue"])
    }

    // ---------- 6.5 第 6、7 条 ----------
    func test库被还原_序号不重用_没写出的改动与文件里的都在() throws {
        let (w, r) = try pair()
        let heard = SyncKey("heard", a, "r.d1")
        try flag(w, a, "red", at: ten + 1); try note(w, "n_1", "旧", at: ten + 1); try w.w.write(heard, ["ranges": [[1, 3]]], at: ten + 1)
        try w.write(ten + 1)
        let backup = SyncMemoryStore(copy: w.store)
        try flag(w, a, "blue", at: ten + 10); try note(w, "n_1", "新", at: ten + 10); try w.w.write(heard, ["ranges": [[1, 5]]], at: ten + 10); try flag(w, "paper:b", "red", at: ten + 10)
        try w.write(ten + 10)
        let top = w.store.counter(.nextN)
        // 还原到旧备份；还原后、启动前库里又有一处较早的改动没写出，一处听过的范围
        w.store = backup
        try flag(w, a, "green", at: ten + 1); try w.w.write(heard, ["ranges": [[9, 9]]], at: ten + 3)
        let own = try w.log.readOwn()
        XCTAssertTrue(own.restored); XCTAssertEqual(w.store.counter(.nextN), top)
        XCTAssertEqual(Set(own.changed.keys), [SyncKey("flag", a, "v"), SyncKey("note", "n_1", "text"), heard, SyncKey("flag", "paper:b", "v")])
        for k in own.changed.keys { XCTAssertFalse(w.store.item(k)!.applied) }                          // 等着重新落库
        XCTAssertEqual(w.store.item(SyncKey("flag", a, "v"))?.record.val, ["color": "blue"])       // 旧值不盖新值
        XCTAssertEqual(w.store.item(heard)?.record.val, ["ranges": [[1, 5], [9, 9]]])              // 归并，不是替换
        XCTAssertEqual(w.store.unwritten().map(\.record.key), [heard])                             // 与文件相同的不再写
        // 后续处理没做完就退出的，下次启动仍然知道；写一轮也不清掉它
        XCTAssertTrue(try w.log.readOwn().restored); XCTAssertEqual(try w.log.readOwn().changed, SyncChanges())
        XCTAssertEqual(try w.write(ten + 11).lines, 1)
        XCTAssertTrue(try w.log.readOwn().restored)
        try w.log.doneRestoring()
        XCTAssertFalse(try w.log.readOwn().restored)
        let ns = try w.bytes(log).split(separator: 0x0A).map { l -> Int64 in guard case .record(let x) = SyncCodec.parse(l) else { return 0 }; return x.n }
        XCTAssertEqual(Set(ns).count, ns.count); XCTAssertEqual(ns, ns.sorted())
        try r.read()
        XCTAssertEqual(try dump(r), try dump(w))
    }
    /// 并回分几个交易做。在任何一个之前退出，下次启动接着做，结果与一次做完相同，`restored` 仍为真
    func test库被还原_并回到一半退出_下次接着做完() throws {
        struct Stop: Error {}
        let temp = try TempFolder(), w = Disk(Device("mac00000000000a"), temp.url.appendingPathComponent("同步"))
        try w.start(ten)
        let backup = SyncMemoryStore(copy: w.store)
        for i in 0..<(2 * SyncLog.batch + 1) { try w.w.write(SyncKey("flag", "paper:p\(i)", "v"), ["color": "red"], at: ten + 1) }
        try w.write(ten + 1)
        let want = try dumpItems(w.store)
        var stops = 0
        for k in 1...100 {
            let s = SyncMemoryStore(copy: backup)
            var n = 0
            w.store = s
            s.onTransaction = { n += 1; if n == k { throw Stop() } }
            let done = (try? w.log.readOwn()) != nil
            s.onTransaction = {}
            if done { break }
            stops += 1
            let again = try w.log.readOwn()
            XCTAssertTrue(again.restored, "第 \(k) 个交易"); XCTAssertEqual(try dumpItems(s), want, "第 \(k) 个交易")
            XCTAssertEqual(s.unwritten(), [])
        }
        XCTAssertGreaterThanOrEqual(stops, 5)       // 判断还原、三批、记位置
    }
    func test库被还原_只有device_json知道最大的序号() throws {
        let (w, _) = try pair()
        try flag(w, a, "red", at: ten + 1); try w.write(ten + 1, closing: true)
        let old = SyncMemoryStore(copy: w.store)
        old.setCounter(.nextN, 1)
        for n in [log, "snapshot.json"] { try FileManager.default.removeItem(at: w.file(n)) }
        old.setFilePosition(device: w.d.id, name: "device.json", nil)
        w.store = old
        XCTAssertTrue(try w.log.readOwn().restored); XCTAssertEqual(w.store.counter(.nextN), 2)
    }
    func test写文件的时候又改了一次_留到下一次写() throws {
        let (w, r) = try pair(), key = SyncKey("flag", a, "v")
        try flag(w, a, "red", at: ten + 1)
        w.cloud.onAsk = { [unowned w] in
            guard let o = w.store.own(key), o.n != nil, !o.written else { return }      // 已经取了号，还没写进文件
            try! w.w.write(key, ["color": "blue"], at: ten + 2)
        }
        XCTAssertEqual(try w.write(ten + 3).lines, 1)
        w.cloud.onAsk = {}
        try r.read(); XCTAssertEqual(try r.store.get(key)?.val, ["color": "red"])
        XCTAssertEqual(w.store.unwritten().count, 1)
        XCTAssertEqual(try w.write(ten + 4).lines, 1)
        try r.read(); XCTAssertEqual(try r.store.get(key)?.val, ["color": "blue"])
    }
    func test断电只断掉行尾的换行_那一行本机也认() throws {
        let (w, r) = try pair(), old = SyncMemoryStore(copy: w.store)
        try flag(w, a, "red", at: ten + 1); try w.write(ten + 1)
        try w.put(log, Array(try w.bytes(log).dropLast()))
        XCTAssertTrue(try r.read().records.isEmpty)
        // 没有别的改动，也会把它补全
        let kept = try w.bytes(log)
        XCTAssertEqual(try w.write(ten + 2).lines, 1)
        XCTAssertEqual(try fresh(w.root).0, try dump(w))
        XCTAssertEqual(try w.write(ten + 2).lines, 0)
        try w.put(log, kept)
        // 又还原到写之前的备份：库里完全不知道有过这一条
        w.store = old
        try flag(w, "paper:b", "blue", at: ten + 2)
        let out = try w.write(ten + 2)
        XCTAssertTrue(out.own.restored); XCTAssertEqual(w.store.counter(.nextN), 4)      // 断掉的那行占 1，重写它占 2，新的占 3
        XCTAssertEqual(try w.store.get(SyncKey("flag", a, "v"))?.val, ["color": "red"])
        XCTAssertEqual(Set(keys(try r.read())), [a, "paper:b"])
        XCTAssertEqual(try dump(r), try dump(w))
    }
    /// 随机地改、写、写到一半断电、还原到某个旧备份：写进过文件的都不丢，序号不给两条不同的记录用，别台随时读都与它相同
    func test随机断电与还原_写进文件的不丢() {
        seeds("还原", 400) { _, g in
            let temp = try TempFolder(), w = Disk(Device("mac00000000000a"), temp.url.appendingPathComponent("同步")), r = Disk(Device("ios00000000000b"), w.root)
            try w.start(ten); try r.start(ten)
            let reads = [SyncKey("flag", "paper:a", "v"), SyncKey("flag", "paper:b", "v"), SyncKey("heard", "paper:a", "r.d")]
            var now = ten, backups = [SyncMemoryStore(copy: w.store)], saved: [SyncKey: SyncObject] = [:], model = saved
            for _ in 0..<(10 + g.upTo(30)) {
                now += Int64(1 + g.upTo(1000))
                switch g.upTo(10) {
                case 0...4:
                    let k = g.pick(reads), x = Int64(g.upTo(9)) * 2
                    let v: SyncObject = k.c == "flag" ? ["color": .str("色\(now)")] : ["ranges": [[.int(x), .int(x)]]]
                    model[k] = try w.w.write(k, v, at: now).map { _ in w.store.item(k)!.record.val }
                case 5, 6:
                    try need(!w.write(now).own.restored, "没有还原却判为还原")
                    saved = model
                case 7:
                    // 写到一半断电：库停在写之前（序号已经存好），文件只多了一部分
                    let log = w.names.last { $0.hasSuffix(".jsonl") }, from = try log.map(w.bytes) ?? [], before = SyncMemoryStore(copy: w.store)
                    try w.write(now)
                    guard let name = w.names.last(where: { $0.hasSuffix(".jsonl") }) else { break }
                    let to = try w.bytes(name)
                    before.setCounter(.nextN, w.store.counter(.nextN))
                    w.store = before
                    let h = try FileHandle(forWritingTo: w.file(name))
                    try h.truncate(atOffset: UInt64(from.count + g.upTo(to.count - from.count + 1))); try h.close()
                    try need(!w.log.readOwn().restored, "断电被当成还原")
                case 8: backups.append(SyncMemoryStore(copy: w.store))
                default:
                    // 还原到旧备份，没写出的改动本来就没有了。判断还原之后才许有新的改动
                    w.store = SyncMemoryStore(copy: g.pick(backups))
                    let next = w.store.counter(.nextN), own = try w.log.readOwn()
                    try need(own.restored || w.store.counter(.nextN) == next, "序号变了却没报还原")
                    try w.log.doneRestoring()
                    if try w.write(now).lines >= 0 { saved = saved.merging(w.store.allOwn.map { ($0.record.key, $0.record.val) }) { _, b in b } }
                    for (k, v) in saved where k.c == "flag" { try need(w.store.item(k)?.record.val == v, "\(k) 丢了") }
                    model = saved
                }
                if g.chance(30) { try r.read() }
            }
            try w.write(now + 1); try r.read()
            for (k, v) in model { try need(r.store.item(k)?.record.val == v, "\(k)：\(String(describing: r.store.item(k)?.record.val)) 应为 \(v)") }
            try need(dumpItems(r.store) == dumpItems(w.store), "两端不同")
            var used: [Int64: SyncRecord] = [:]
            for n in w.names where n.hasSuffix(".jsonl") {
                for l in try w.bytes(n).split(separator: 0x0A) {
                    guard case .record(let x) = SyncCodec.parse(l) else { continue }
                    try need(used[x.n] == nil || used[x.n] == x.record, "序号 \(x.n) 用了两次")
                    used[x.n] = x.record
                }
            }
        }
    }
    func test还原到开启同步之前的备份_按host找回编号_沿用() throws {
        let w = disk("mac00000000000a")
        var info = w.info; info.host = "5f0c"
        try w.log.start(info, now: ten)
        try flag(w, a, "red", at: ten + 1); try w.log.write(info, now: ten + 1, closing: true)
        let all = try SyncLog.devices(in: w.root, downloads: w.cloud)
        XCTAssertEqual(all.map(\.host), ["5f0c"]); XCTAssertEqual(all[0].d, w.d.id); XCTAssertEqual(all[0].lastN, 1); XCTAssertEqual(all[0].at, ten + 1)
        w.store = SyncMemoryStore()
        let own = try w.log.readOwn()
        XCTAssertTrue(own.restored && own.started)
        XCTAssertEqual(w.store.allOwn.count, 1); XCTAssertEqual(try w.store.get(SyncKey("flag", a, "v"))?.val, ["color": "red"])
    }
    func test自己的目录读不到_这一轮不写_下一轮再写() throws {
        let (w, _) = try pair()
        try flag(w, a, "red", at: ten + 1); try w.write(ten + 1)
        try flag(w, a, "blue", at: ten + 2)
        // 文件里有本机没读过的内容，却没有下载：可能是还原过，序号说不准
        let more = try SyncCodec.encode(SyncLine(n: 50, SyncRecord(SyncKey("flag", "paper:z", "v"), t: ten, d: w.d.id, val: ["color": "red"])))
        try w.put(log, try w.bytes(log) + more)
        for s in [SyncDownload.absent, .stale] {
            w.cloud.states["\(w.d.id)/\(log)"] = s
            let out = try w.write(ten + 2), size = try w.bytes(log).count
            XCTAssertEqual(out.own.missing, [log]); XCTAssertEqual(out.lines, 0)
            XCTAssertEqual(try w.bytes(log).count, size); XCTAssertFalse(w.names.contains("changes-202612-2.jsonl"))
            XCTAssertEqual(w.store.unwritten().count, 1); XCTAssertEqual(w.store.counter(.nextN), 2)
        }
        w.cloud.states = ["devices/\(w.d.id)": .absent]
        XCTAssertEqual(try w.write(ten + 2).own.missing, [w.d.id])
        w.cloud.states = [:]
        let out = try w.write(ten + 3)
        XCTAssertTrue(out.own.restored); XCTAssertEqual(out.lines, 1); XCTAssertEqual(w.store.counter(.nextN), 52)
        // 没有开始过的目录，普通的写出不动它
        let other = Disk(w.d, temp.url.appendingPathComponent("另一个"))
        _ = try disk("ios0000000000ee", root: other.root).start(ten)
        try flag(other, "paper:q", "red", at: ten + 4)
        XCTAssertFalse(try other.write(ten + 4).own.started); XCTAssertEqual(other.names, [])
    }
    func test换目录后重新开始_快照含全部登记项() throws {
        let (w, _) = try pair()
        for i in 0..<5 { try flag(w, "paper:\(i)", "red", at: ten + 1) }
        try w.write(ten + 1)
        let moved = Disk(w.d, temp.url.appendingPathComponent("新目录"))
        try flag(moved, "paper:6", "red", at: ten + 2)
        XCTAssertTrue(try moved.start(ten + 2).snapshot)
        XCTAssertEqual(moved.store.unwritten().count, 0)
        XCTAssertEqual(try fresh(moved.root).0, try dump(moved))
        // 再来一次，结果相同
        let items = try moved.snapshotBody()["items"]
        try moved.start(ten + 3)
        XCTAssertEqual(try moved.snapshotBody()["items"], items)
    }
    /// 快照来自本机写过的，不是合并结果：别台的值不能冒充成自己的（条文 6.4）
    func test快照只有本机写过的() throws {
        let (w, r) = try pair(), key = SyncKey("flag", a, "v")
        try flag(w, a, "red", at: ten + 1); try w.write(ten + 1)
        try flag(r, a, "blue", at: ten + 2); try flag(r, "paper:b", "blue", at: ten + 2); try r.write(ten + 2)
        try w.read()
        XCTAssertEqual(w.store.item(key)?.record.val, ["color": "blue"])
        try w.log.writeSnapshot(ten + 3)
        guard case .items(let items, _) = SyncSnapshot.parse(try w.bytes("snapshot.json")) else { return XCTFail() }
        XCTAssertEqual(items, [.record(SyncLine(n: 1, SyncRecord(key, t: ten + 1, d: w.d.id, val: ["color": "red"])))])
    }
    func test一条写不出去的不挡住其余的() throws {
        let (w, r) = try pair()
        let bad = SyncKey("heard", a, "r.d")
        w.store.putOwn(SyncOwn(record: SyncRecord(bad, t: ten, d: w.d.id, val: ["ranges": .arr((0..<90_000).map { [.int($0 * 3), .int($0 * 3)] })])))
        try flag(w, a, "red", at: ten + 1)
        XCTAssertEqual(try w.write(ten + 1).lines, 1)
        XCTAssertEqual(w.store.allHeld(), [bad])
        XCTAssertNil(try w.log.delay(now: ten + 1))
        XCTAssertEqual(keys(try r.read()), [a])
        // 先存了一句没写出的，接着改成太长的：等用户处理，不把已经不是现在这个值的旧句子写出去
        try note(w, "n_1", "旧句子", at: ten + 2)
        XCTAssertNil(try w.w.write(SyncKey("note", "n_1", "text"), ["text": .str(String(repeating: "长", count: 400_000))], at: ten + 3))
        XCTAssertEqual(try w.write(ten + 4).lines, 0)
        // 快照例外：它是整份换掉的，漏掉这一项，只写在上一份快照里的值就没有别处可找了
        try w.log.writeSnapshot(ten + 4)
        XCTAssertEqual(try w.snapshotBody()["items"]?.array?.compactMap { $0.object?["val"]?.object?["text"]?.string }, ["旧句子"])
        try note(w, "n_1", "改短了", at: ten + 5)
        XCTAssertEqual(try w.write(ten + 5).lines, 1)
    }
    func testdevice_json每10分钟一次_退出时再写() throws {
        let (w, r) = try pair()
        func lastAt() throws -> Int64 { try XCTUnwrap(try r.log.read().devices.first).at }
        XCTAssertEqual(try lastAt(), ten)
        try flag(w, a, "red", at: ten + minute); try w.write(ten + minute); XCTAssertEqual(try lastAt(), ten)
        try flag(w, a, "blue", at: ten + 10 * minute); try w.write(ten + 10 * minute); XCTAssertEqual(try lastAt(), ten + 10 * minute)
        try w.write(ten + 30 * minute); XCTAssertEqual(try lastAt(), ten + 10 * minute)         // 没有写出东西就不动
        try w.write(ten + 31 * minute, closing: true); XCTAssertEqual(try lastAt(), ten + 31 * minute)
        XCTAssertEqual(try String(contentsOf: w.file("device.json"), encoding: .utf8),
                       "{\"app\":\"2.0 (1)\",\"at\":\(ten + 31 * minute),\"d\":\"mac00000000000a\",\"kind\":\"mac\",\"last_n\":2,\"name\":\"测试用的 mac00000000000a\",\"v\":1}")
        XCTAssertFalse(w.names.contains { $0.hasPrefix(".") })
    }
}
