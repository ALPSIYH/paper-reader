import XCTest
@testable import ReaderSync

/// 条文 3.5 的对位，各步各一条；3.4 末段的位置换算
final class AnchorTests: XCTestCase {
    private let table: [Character: Character] = ["體": "体", "製": "制", "國": "国", "學": "学", "論": "论", "術": "术", "與": "与", "對": "对"]
    private func simple(_ s: String) -> String { String(s.map { table[$0] ?? $0 }) }
    private func page(_ draft: String, _ blocks: [SyncAnchor.Block]) -> SyncAnchor { SyncAnchor(draft: draft, blocks: blocks, simplify: simple) }
    private func anchor(_ b: Int64, _ q: String, _ draft: String, s: Int64? = nil) -> SyncObject {
        var o: SyncObject = ["b": .int(b), "q": .str(q), "t": "段首", "draft": .str(draft)]
        if let s { o["s"] = .int(s) }
        return o
    }
    private func cut(_ text: String, _ p: SyncAnchor.Place?) -> String? {
        guard let p, let s = p.s, let e = p.e else { return nil }
        return (text as NSString).substring(with: NSRange(location: s, length: e - s))
    }

    func test第1步_这一版对过而且引文仍在那一段() {
        let x = page("d2", [.init("民主制度"), .init("引文在这里"), .init("引文也在这里")])
        let at: SyncObject = ["b": 2, "q": "引文", "s": 0, "e": 2, "state": "moved"]
        // 锚点自己指第 1 段，也找得到；对过的结果优先，`state` 照它的
        XCTAssertEqual(x.place(anchor(1, "引文", "d1"), at: at), .init(b: 2, s: 0, e: 2, q: "引文", state: .moved))
        // 对过的那一段里已经没有了：往下一步走
        XCTAssertEqual(x.place(anchor(1, "引文", "d1"), at: ["b": 0, "q": "引文", "state": "exact"])?.b, 1)
        XCTAssertEqual(x.place(anchor(1, "引文", "d1"), at: ["b": 99, "q": "引文", "state": "exact"])?.b, 1)
    }
    func test第2步_版本相同而且引文在那一段() {
        let x = page("d1", [.init("引文"), .init("前面 引文 中间 引文 后面"), .init("引文")])
        XCTAssertEqual(x.place(anchor(1, "引文", "d1"), at: nil), .init(b: 1, s: 3, e: 5, q: "引文", state: .exact))
        // 同一段里出现几次：照原来的起止取最近的
        XCTAssertEqual(x.place(anchor(1, "引文", "d1", s: 9), at: nil)?.s, 9)
        // 结构相同而文字不同的稿，draft 也相同：不在那一段就不能直接用
        XCTAssertEqual(page("d1", [.init("引文"), .init("别的")]).place(anchor(1, "引文", "d1"), at: nil), .init(b: 0, s: 0, e: 2, q: "引文", state: .moved))
    }
    func test第3步_在那一段或它的中英对照段() {
        let blocks: [SyncAnchor.Block] = [.init("quoted words"), .init("The quoted words are here.", pair: 2), .init("引文在中文这一边", pair: 1), .init("引文")]
        let x = page("d2", blocks)
        XCTAssertEqual(x.place(anchor(1, "quoted words", "d1"), at: nil), .init(b: 1, s: 4, e: 16, q: "quoted words", state: .exact))
        // 远处也有，先看对照段；不记为 moved
        XCTAssertEqual(x.place(anchor(1, "引文", "d1"), at: nil), .init(b: 2, s: 0, e: 2, q: "引文", state: .exact))
        XCTAssertEqual(x.place(anchor(2, "quoted words", "d1"), at: nil)?.b, 1)
    }
    func test第4步_全文里找_多段时取最近的_记为moved() {
        let blocks = ["引文", "甲", "乙", "丙", "丁", "引文", "戊"].map { SyncAnchor.Block($0) }
        XCTAssertEqual(page("d2", blocks).place(anchor(3, "引文", "d1"), at: nil), .init(b: 5, s: 0, e: 2, q: "引文", state: .moved))
        XCTAssertEqual(page("d2", blocks).place(anchor(1, "引文", "d1"), at: nil)?.b, 0)
        XCTAssertEqual(page("d2", blocks).place(anchor(400, "引文", "d1"), at: nil)?.b, 5)          // 原来的序号已经超出
        XCTAssertEqual(page("d2", ["引文", "甲", "引文"].map { .init($0) }).place(anchor(1, "引文", "d1"), at: nil)?.b, 0)      // 一样近取前面的
        XCTAssertEqual(page("d2", ["甲", "乙", "丙引文丁"].map { .init($0) }).place(anchor(0, "引文", "d1"), at: nil)?.value, ["b": 2, "q": "引文", "s": 1, "e": 3, "state": "moved"])
    }
    func test第5步_都不成立_没对上() {
        let x = page("d1", [.init("甲"), .init("")])
        XCTAssertNil(x.place(anchor(0, "引文", "d1"), at: ["b": 0, "q": "引文", "state": "exact"]))
        for q in ["", "  \n"] { XCTAssertNil(x.place(anchor(0, q, "d1"), at: nil)) }        // 空引文不算在哪里都找得到
        XCTAssertNil(page("d1", []).place(anchor(0, "引文", "d1"), at: nil))
    }
    func test比较前统一写法_起止仍是原文的位置() {
        // 空白、全角、合字、分解写法、繁体，起止按 UTF-16 指回原文
        let text = "😀 國家與 學術ＡＢＣ ﬁne e\u{301}tat 結尾"
        let x = page("d1", [.init(text)])
        for (q, want) in [("国家与学术", "國家與 學術"), ("術abc", nil), ("术ABC", "術ＡＢＣ"), ("fine\u{3000}état", "ﬁne e\u{301}tat"), ("學術ABC", "學術ＡＢＣ"), ("😀国", "😀 國")] as [(String, String?)] {
            XCTAssertEqual(cut(text, x.place(anchor(0, q, "d1"), at: nil)), want, q)
        }
        // 转换后字数变了的：仍找得到那一段，只是给不出起止
        let y = SyncAnchor(draft: "d1", blocks: [.init("甲乙丙丁")], simplify: { $0.replacingOccurrences(of: "甲乙", with: "甲") })
        XCTAssertEqual(y.place(anchor(0, "丙丁", "d1"), at: nil), .init(b: 0, s: nil, e: nil, q: "丙丁", state: .exact))
    }
    func test跨过Markdown记号的引文_在显示的文字里找() {
        let x = page("d1", [.init("这是**粗体**的字[^1]，接着", shown: "这是粗体的字，接着"), .init("粗体的字")])
        XCTAssertEqual(x.place(anchor(0, "粗体的字，接", "d1"), at: nil), .init(b: 0, s: nil, e: nil, q: "粗体的字，接", state: .exact))
        XCTAssertEqual(x.place(anchor(0, "粗体的字", "d1"), at: nil)?.b, 0)
    }
    func test从合并结果取锚点_笔记与对话() throws {
        let d = Device("mac00000000000a"), uid = "pdf:" + String(repeating: "1", count: 32)
        try d.w.write(SyncKey("note", "n_1", "made"), noteMade(uid, "原文", ten), at: ten)
        try d.w.write(SyncKey("note", "n_1", "at.d2"), ["b": 1, "q": "引文", "s": 0, "e": 2, "state": "moved"], at: ten)
        try d.w.write(SyncKey("note", "n_1", "at.d3"), ["b": 0, "q": "引文", "state": "moved"], at: ten)
        try d.w.write(SyncKey("ask", "t_1", "made"), ["doc": .str(uid), "created": 1, "q": ["id": "t_1", "text": "问", "anchor": .obj(anchor(1, "引文", "d1"))]], at: ten)
        let doc = try d.doc(uid), x = page("d2", [.init("引文"), .init("引文"), .init("甲"), .init("引文")])
        XCTAssertEqual(x.place(doc.notes[0]), .init(b: 1, s: 0, e: 2, q: "引文", state: .moved))        // 用的是 at.d2，不是别的版本的
        XCTAssertEqual(x.place(doc.turns[0]), .init(b: 1, s: 0, e: 2, q: "引文", state: .exact))
        // 写出去的值合乎登记表
        XCTAssertNotNil(try d.w.write(SyncKey("note", "n_1", "at.d9"), x.place(doc.notes[0])!.value, at: ten + 1))
    }

    func test位置换算_版本相同直接用_不同先找段首再按比例() {
        let long = String(repeating: "學", count: 50)
        let x = page("d2", [.init("摘要"), .init("摘要：" + long), .init("重复"), .init("重复"), .init(" 國 家" + long), .init("末段")])
        func at(_ b: Int64, _ q: String?, _ draft: String, total: Int64? = nil) -> Int? {
            var o: SyncObject = ["b": .int(b), "draft": .str(draft)]
            if let q { o["q"] = .str(q) }
            if let total { o["total"] = .int(total) }
            return x.spot(o)
        }
        XCTAssertEqual(SyncAnchor.head(" 國 家" + long), "國家" + String(repeating: "學", count: 38))
        XCTAssertEqual(at(3, "末段", "d2", total: 6), 3)                         // 版本相同
        XCTAssertEqual(at(0, "国家" + String(repeating: "学", count: 38), "d1", total: 9), 4)
        XCTAssertEqual(at(5, "摘要", "d1", total: 6), 0)                         // 整段就是这两个字的，不是以它开头的
        XCTAssertEqual(at(50, "重复", "d1", total: 100), 3)                      // 不止一段：按比例
        XCTAssertEqual(at(99, nil, "d1", total: 100), 5); XCTAssertEqual(at(500, "没有", "d1", total: 100), 5)
        XCTAssertEqual(at(2, "没有", "d1"), 2); XCTAssertEqual(at(77, "没有", "d1"), 5)     // 朗读位置没有总数
        XCTAssertEqual(at(77, "没有", "d2"), 5)
        XCTAssertNil(x.spot(.cleared)); XCTAssertNil(page("d", []).spot(["b": 1]))
    }
}
