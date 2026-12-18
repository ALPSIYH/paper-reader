import XCTest
@testable import ReaderSync

/// 条文 9.3 的 C1 至 C3、C5 至 C7，以及第四部分的规范写法与解析
final class FormatTests: XCTestCase {
    private func bytes(_ s: String) -> [UInt8] { Array(s.utf8) }
    private func parse(_ s: String, _ c: SyncCatalog = .current) -> SyncParsed { SyncCodec.parse(bytes(s), catalog: c) }
    private func line(_ c: String, _ k: String, _ f: String, _ val: String, v: Int = 1, t: String = "5", extra: String = "") -> String {
        "{\"c\":\"\(c)\",\"d\":\"mac1\",\"f\":\"\(f)\",\"k\":\"\(k)\",\"n\":1,\"t\":\(t),\"v\":\(v),\"val\":\(val)\(extra)}"
    }
    private func fixture() throws -> [String] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "every-field", withExtension: "jsonl", subdirectory: "Fixtures"))
        return try String(contentsOf: url, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }
    /// 扮成旧版：拿掉几个类或字段
    private func older(without names: [String]) -> SyncCatalog {
        var c = SyncCatalog.current
        for n in names {
            let (cls, f) = SyncKey.cut(n, ".")
            if let f { c.classes[cls]?[f] = nil } else { c.classes[cls] = nil }
        }
        return c
    }

    // ---------- C1 至 C3：新旧版本 ----------
    func testC1_旧版读到新类新字段与新的行格式_不崩不丢有计数() throws {
        let old = older(without: ["rating", "doc.mode"])
        let lines = [line("rating", "paper:a", "v", "{\"level\":3}"), line("doc", "paper:a", "mode", "{\"v\":\"skip\"}"), line("flag", "paper:a", "v", "{\"color\":\"red\"}"),
                     "{\"v\":2,\"whole\":[true,null,1.5]}", line("prod", "x", "made", "{\"x\":1}"), line("flag", "paper:a", "v", "{\"color\":7}"), "{\"c\":\"fl", "", "[]",
                     line("flag", "paper:b", "v", "{\"color\":\"blue\"}")]
        var got = 0, newer = 0, unknown = 0, invalid = 0, broken = 0
        let store = SyncMemoryStore()
        for l in lines {
            switch parse(l, old) {
            case .record(let r): got += 1; try store.receive([r.record])
            case .newer(let v): newer += 1; XCTAssertEqual(v, 2)
            case .unknown: unknown += 1
            case .invalid: invalid += 1
            case .broken: broken += 1
            }
        }
        XCTAssertEqual([got, newer, unknown, invalid, broken], [2, 1, 3, 1, 3])
        XCTAssertEqual(store.all.count, 2)
    }
    func testC2_旧版改一个含未知子字段的登记项_该子字段还在() throws {
        let d = Device("mac00000000000a")
        for (c, f, val, new) in [("list", "name", "{\"name\":\"旧\",\"group\":\"g\",\"icon\":{\"z\":1,\"a\":[2]}}", ["name": "新"] as SyncObject),
                                 ("list", "is", "{\"on\":1,\"cut\":[0,\"\"],\"icon\":{\"z\":1,\"a\":[2]}}", ["on": 0])] {
            guard case .record(let l) = parse(line(c, "pl_1", f, val)) else { return XCTFail("读不进来") }
            try d.take([l.record])
            let r = try XCTUnwrap(try d.w.write(SyncKey(c, "pl_1", f), new, at: ten))
            XCTAssertEqual(r.val["icon"], ["a": [2], "z": 1])
            XCTAssertNil(r.val["group"])        // 认得的子字段全部换成新的，没有就是没有
        }
        // 归并也留着。删清单要压过已经看见的改名，所以比它晚 1
        XCTAssertEqual(d.store.item(SyncKey("list", "pl_1", "is"))?.record.val, ["on": 0, "cut": [.int(ten + 1), "mac00000000000a"], "icon": ["a": [2], "z": 1]])
        // 清空只有一种写法
        try d.take([SyncRecord(SyncKey("flag", "paper:a", "v"), t: 1, d: "ios1", val: ["color": "red", "later": 1])])
        XCTAssertEqual(try d.w.write(SyncKey("flag", "paper:a", "v"), .cleared, at: ten)?.val, ["clear": 1])
        XCTAssertEqual(try d.w.write(SyncKey("flag", "paper:a", "v"), ["color": "blue"], at: ten)?.val, ["color": "blue"])
    }
    func testC3_升级后认得新类_从头重读后数据出现() throws {
        let file = bytes([line("rating", "paper:a", "v", "{\"level\":3}"), line("flag", "paper:a", "v", "{\"color\":\"red\"}")].joined(separator: "\n") + "\n")
        let store = SyncMemoryStore()
        func read(_ c: SyncCatalog) throws {
            let from = store.filePosition(device: "mac1", name: "changes-202612.jsonl")?.pos ?? 0
            for l in file[Int(from)...].split(separator: 0x0A) { if case .record(let r) = SyncCodec.parse(l, catalog: c) { try store.receive([r.record]) } }
            store.setFilePosition(device: "mac1", name: "changes-202612.jsonl", SyncFilePosition(size: Int64(file.count), pos: Int64(file.count)))
        }
        let old = older(without: ["rating"])
        try read(old)
        XCTAssertNil(try SyncMerge.docState("paper:a", in: SyncView(store)).rating)
        try read(.current)                                          // 位置还在，读不到
        XCTAssertNil(try SyncMerge.docState("paper:a", in: SyncView(store)).rating)
        XCTAssertNotEqual(old.known, SyncCatalog.current.known)     // 据此发现变化，清掉读取位置
        store.setFilePosition(device: "mac1", name: "changes-202612.jsonl", nil)
        try read(.current)
        XCTAssertEqual(try SyncMerge.docState("paper:a", in: SyncView(store)).rating, 3)
        XCTAssertEqual(try SyncMerge.docState("paper:a", in: SyncView(store)).flag, "red")
    }

    // ---------- C5 至 C7 ----------
    func testC5_固定测试文件_再编码逐字节相同_且盖全每一类每一字段() throws {
        var valued: Set<String> = [], cleared: Set<String> = []
        for s in try fixture() {
            guard case .record(let l) = parse(s) else { XCTFail("读不进来：\(s)"); continue }
            XCTAssertEqual(try SyncCodec.encode(l), bytes(s + "\n"), s)
            let name = l.record.key.c + "." + l.record.key.field
            if l.record.val.isCleared { cleared.insert(name) } else { valued.insert(name) }
        }
        XCTAssertEqual(valued.sorted(), SyncCatalog.current.known)
        let clearable = SyncCatalog.current.classes.flatMap { c, fs in fs.filter { $0.value.clearable }.map { c + "." + $0.key } }
        XCTAssertEqual(cleared.sorted(), clearable.sorted())
        // 条文 2.1「删除」一栏写「清空」的
        XCTAssertEqual(cleared, ["doc.sect", "doc.sedit", "pos.last", "pos.text", "pos.pdf", "pos.speech", "flag.v", "rating.v", "pref.v", "svc.v",
                                 "list.kind", "list.rule", "list.note", "list.attr", "list.review"])
        XCTAssertEqual(parse(line("usage", "mac1/2026-12-15/ds_in", "n", "{\"clear\":1}")), .invalid)
    }
    func testC6_携带的JSON原样往返() throws {
        let j = "{\"z\": 1.0, \"a\": true, \"n\": null, \"e\": 1e-7, \"a b\": [0.10, \"\\u4e2d\\/\"],  \"z\": 2}"     // 重复的键、空格、转义都不动
        let key = SyncKey("list", "pl_1", "rule"), a = Device("mac00000000000a"), b = Device("ios00000000000b")
        try a.w.write(key, ["j": .str(j)], at: ten)
        for l in try a.snapshot.map({ try SyncCodec.encode($0) }) { guard case .record(let r) = SyncCodec.parse(l) else { return XCTFail() }; try b.take([r.record]) }
        XCTAssertEqual(try b.list("pl_1").field("rule")!["j"]!.string!.utf8.map { $0 }, bytes(j))
    }
    func testC7_太长的与含小数的写不出去_标为held_不落库() throws {
        let d = Device("mac00000000000a"), other = Device("ios00000000000b")
        let note = SyncKey("note", "n_1", "text"), pref = SyncKey("pref", "rate", "v")
        for key in [note, pref] { try other.w.write(key, key == note ? ["text": "另一端的旧文字"] : ["v": 100], at: ten) }
        XCTAssertNil(try d.w.write(note, ["text": .str(String(repeating: "长", count: 400_000))], at: ten + 1))
        XCTAssertNil(try d.w.write(pref, ["v": .real(1.25)], at: ten + 1))
        XCTAssertEqual(d.store.unwritten().count, 0)
        XCTAssertEqual(Set(d.store.allHeld()), [note, pref])
        // 写出去别台也不收的（类型不符、类或字段不认得、键太长）同样不写
        let bad: [(SyncKey, SyncObject)] = [(SyncKey("flag", "paper:a", "v"), ["color": 7]), (SyncKey("flag", "paper:a", "x"), ["color": "red"]),
                                            (SyncKey("flag", String(repeating: "k", count: 401), "v"), ["color": "red"])]
        for (key, val) in bad {
            XCTAssertNil(try d.w.write(key, val, at: ten)); XCTAssertTrue(d.store.held(key)); XCTAssertNil(d.store.item(key))
            d.store.setHeld(key, false)
        }
        // 另一端的旧值照常归并，但不在待落库之列，所以不会盖掉本机写不出去的新值
        try d.store.receive(other.records)
        XCTAssertNotNil(d.store.item(note))
        XCTAssertEqual(d.store.pending().count, 0)
        // 改成写得出去的就恢复正常
        XCTAssertNotNil(try d.w.write(note, ["text": "短了"], at: ten + 2))
        XCTAssertEqual(d.store.allHeld(), [pref])
        XCTAssertEqual(d.store.item(note)?.record.val, ["text": "短了"])
        // 正好到上限的写得出去
        let empty = try SyncCodec.encode(SyncLine(n: 1, SyncRecord(note, t: ten, d: "mac1", val: ["text": ""]))).count
        func size(_ n: Int) throws -> Int { try SyncCodec.encode(SyncLine(n: 1, SyncRecord(note, t: ten, d: "mac1", val: ["text": .str(String(repeating: "a", count: n))]))).count }
        XCTAssertEqual(try size(1_048_576 - empty), 1_048_576)
        XCTAssertThrowsError(try size(1_048_577 - empty)) { XCTAssertEqual($0 as? SyncCodecError, .tooLong(1_048_577)) }
        for bad in [SyncJSON.real(0.5), .bool(true), .null] { XCTAssertThrowsError(try SyncCodec.text(["v": bad])) { XCTAssertEqual($0 as? SyncCodecError, .notAllowed) } }
    }

    // ---------- 第四部分 ----------
    func test条文4_7的两个例子() throws {
        let first = """
        {"c":"note","d":"mac3f9c21d07a4e","f":"made","k":"n_5b1e0c9a77d2f384","n":1287,
         "t":1797350261497,"v":1,
         "val":{"anchor":{"b":41,"draft":"9c41d07be2aa5f10","e":18,"q":"被划选的文字",
                          "s":12,"side":"zh","t":"这一段开头的四十个字"},
                "created":1797350261000,"doc":"paper:smith_2019_example","kind":"me",
                "model":"highlight","sec":"2 理论","text":"被划选的文字"}}
        """
        let second = "{\"c\":\"note\",\"d\":\"ios0b77e1c2f943\",\"f\":\"is\",\"k\":\"n_5b1e0c9a77d2f384\",\"n\":310,\"t\":1797353900120,\"v\":1,\"val\":{\"del\":1797353900120,\"on\":0}}"
        guard case .record(let a) = parse(first), case .record(let b) = parse(second) else { return XCTFail() }
        XCTAssertEqual(a.n, 1287); XCTAssertEqual(a.record.val["anchor"]?.object?["side"], "zh")
        XCTAssertEqual(try SyncCodec.encode(b), bytes(second + "\n"))
        XCTAssertEqual(String(decoding: try SyncCodec.encode(a), as: UTF8.self), first.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.joined() + "\n")
        let store = SyncMemoryStore()
        try store.receive([a.record]); XCTAssertEqual(try SyncMerge.docState("paper:smith_2019_example", in: SyncView(store)).notes.count, 1)
        try store.receive([b.record]); XCTAssertEqual(try SyncMerge.docState("paper:smith_2019_example", in: SyncView(store)).notes.count, 0)
    }
    func test规范写法() throws {
        XCTAssertEqual(try SyncCodec.text(["b": 1, "a": ["\u{1F600}": -3, "\u{FF5E}": "x/y\"\\\u{7F}"], "B": []]), "{\"B\":[],\"a\":{\"～\":\"x/y\\\"\\\\\u{7F}\",\"😀\":-3},\"b\":1}")
        XCTAssertEqual(try SyncCodec.text(["a": "\u{0}\u{8}\t\n\u{B}\u{C}\r\u{1F}"]), "{\"a\":\"\\u0000\\b\\t\\n\\u000b\\f\\r\\u001f\"}")
        // 不做归一化：é 的两种写法是两个不同的值，也是两个不同的键
        let a: SyncObject = ["x": "é"], b: SyncObject = ["x": "e\u{301}"]
        XCTAssertNotEqual(a, b); XCTAssertEqual((["é": 1, "e\u{301}": 2] as SyncObject).fields.count, 2)
        XCTAssertNotEqual(SyncKey("flag", "paper:é", "v"), SyncKey("flag", "paper:e\u{301}", "v"))
        let s = SyncMemoryStore()
        try s.receive([SyncRecord(SyncKey("flag", "paper:é", "v"), t: 1, d: "a", val: ["color": "red"]), SyncRecord(SyncKey("flag", "paper:e\u{301}", "v"), t: 1, d: "a", val: ["color": "blue"])])
        XCTAssertEqual(try SyncMerge.docState("paper:é", in: SyncView(s)).flag, "red")
    }
    func test解析宽松但该拒的拒() {
        guard case .record(let l) = parse(" {\"val\" : {\"color\":\"\\u7ea2\\ud83d\\ude00\\/\"}, \"v\":1,\"t\":5,\"n\":1,\"k\":\"paper:a\",\"f\":\"v\",\"d\":\"mac1\",\"c\":\"flag\",\"zz\":1}\r\n") else { return XCTFail() }
        XCTAssertEqual(l.record.val, ["color": "红😀/"])
        for bad in ["{\"a\":1,\"a\":2}", "{\"a\":1}x", "{\"a\":01}", "{\"a\":\"\\ud800\"}", "{\"a\":\"", "{\"a\":tru}", "{,}", String(repeating: "[", count: 100_000)] { XCTAssertEqual(parse(bad), .broken, String(bad.prefix(20))) }
        XCTAssertEqual(SyncCodec.parse([0x7B, 0x22, 0xE4, 0xB8, 0x22, 0x3A, 0x31, 0x7D]), .broken)       // 断在汉字中间
        let ok = "{\"color\":\"red\"}"
        for bad in [line("flag", "paper:a", "v", ok, t: "-1"), line("flag", "paper:a", "v", ok, t: "9007199254740992"), line("flag", "paper:a", "v", ok, t: "1.5"),
                    line("flag", "", "v", ok), line("flag", String(repeating: "k", count: 401), "v", ok), line("flag", "a\\u0007", "v", ok), line("flag", "a", "v", "\"red\""),
                    line("flag", "a", "v", ok, extra: ",\"b\":5"), line("flag", "a", "v", "{\"color\":\"red\",\"x\":0.5}"), line("FLAG", "a", "v", ok), line("flag", "a", "v", ok, v: 0),
                    line("heard", "a", "r.d", "{\"ranges\":[[5,9],[1,2]]}"), line("heard", "a", "r.d", "{\"ranges\":[[1,2],[3,4]]}"), line("member", "pl_1", "in", "{\"on\":1}"),
                    line("read", "a", "st", "{\"e\":[0,\"\"],\"s\":\"finished\",\"p\":1,\"r\":0,\"z\":0}"), line("usage", "mac1/2026-12-15", "n", "{\"n\":1}")] {
            XCTAssertEqual(parse(bad), .invalid, bad)
        }
        XCTAssertEqual(parse(line("flag", "a", "v.x", ok)), .unknown(c: "flag", f: "v.x"))
        XCTAssertEqual(parse(line("note", "a", "at", "{}")), .unknown(c: "note", f: "at"))
        // 参数里可以再有点号，只切第一个
        guard case .record(let x) = parse(line("col", "pl_1/c_1", "cell.paper:a.b", "{\"qh\":\"1\",\"j\":\"1\"}")) else { return XCTFail() }
        XCTAssertEqual(x.record.key.param, "paper:a.b")
    }
    func test随机的值_编码再解析不变() {
        seeds("规范写法", 2000) { _, g in
            func random(_ depth: Int) -> SyncJSON {
                switch g.upTo(depth > 3 ? 2 : 4) {
                case 0: return .int(Int64.random(in: -(1 << 53)...(1 << 53), using: &g))
                case 1: return .str(String((0..<g.upTo(6)).map { _ in g.pick(["a", "\"", "\\", "\n", "\u{0}", "中", "😀", "e\u{301}", "/", "\u{2028}"] as [String]) }.joined()))
                case 2: return .arr((0..<g.upTo(4)).map { _ in random(depth + 1) })
                default: return .obj(SyncObject((0..<g.upTo(4)).map { _ in (g.pick(["a", "é", "e\u{301}", "😀", "\u{FFFD}", ""]), random(depth + 1)) }))
                }
            }
            let v = random(0), b = try SyncCodec.canonical(v)
            try need(SyncJSONReader.read(b) == v, "读回来不同：\(String(decoding: b, as: UTF8.self))")
            // 系统的解析器也认得，内容相同
            _ = try JSONSerialization.jsonObject(with: Data(b), options: .fragmentsAllowed)
        }
    }
}
