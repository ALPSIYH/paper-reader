import XCTest
@testable import ReaderSync

/// 条文第三部分。期望的摘要值由 Python 的 hashlib 另算
final class IDTests: XCTestCase {
    func test文献的uid() throws {
        XCTAssertEqual(SyncID.paper("smith_2019_example"), "paper:smith_2019_example")
        // 同一个名字的两种写法得到同一个 uid；拿它找得到文件夹，回的是书库里的原样
        let nfc = "garc\u{ED}a_2019", nfd = "garci\u{301}a_2019"
        XCTAssertEqual(Array(SyncID.paper(nfd).utf8), Array(("paper:" + nfc).utf8)); XCTAssertEqual(Array(SyncID.paper(nfc).utf8), Array(("paper:" + nfc).utf8))
        let found = SyncAlias().libraryFolder(of: SyncID.paper(nfc)) { u in [nfd].first { SyncID.paper($0).utf8.elementsEqual(u.utf8) } }
        XCTAssertEqual(found.map { Array($0.utf8) }, Array(nfd.utf8))
        XCTAssertEqual(SyncID.directoryName("paper:smith_2019_example"), "paper-smith_2019_example")
        XCTAssertEqual(SyncID.collection("pl_0011223344"), "coll:pl_0011223344")
        for s in ["a\nb\nc\n", "a\r\nb\r\nc\r\n", "a\rb\rc\r", "a\r\nb\rc\n"] { XCTAssertEqual(SyncID.text(s), "text:880553fca8fcea94e325ee2cfb48e5a9") }
        XCTAssertNotEqual(SyncID.text("a\n\nb"), SyncID.text("a\nb")); XCTAssertEqual(SyncID.text("a\r\r\nb"), SyncID.text("a\n\nb"))
        XCTAssertEqual(SyncID.kind("paper:a"), .paper); XCTAssertEqual(SyncID.kind("coll:pl_1"), .coll); XCTAssertNil(SyncID.kind("paper")); XCTAssertNil(SyncID.kind("x:1"))

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ReaderSync-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("%PDF-1.7 test".utf8).write(to: file)
        let all = try SyncID.sha256(of: file)
        XCTAssertEqual(all, "eddc31937fbdaf708e866af0d20b9fb8c79dd001881c8a11e4c617f2882e779f")
        XCTAssertEqual(SyncID.pdf(sha256: all.uppercased()), "pdf:eddc31937fbdaf708e866af0d20b9fb8")
        XCTAssertThrowsError(try SyncID.sha256(of: file.appendingPathExtension("none")))
    }
    func test条目编号() {
        let u = "3F2504E0-4F89-41D3-9A0C-0305E82C3301"
        for s in [u, u.lowercased()] {
            XCTAssertEqual(SyncID.note(uuid: s), "n_117a6b4fa4e2a46d"); XCTAssertEqual(SyncID.list(uuid: s), "pl_2a33f89354"); XCTAssertEqual(SyncID.turn(uuid: s), "t_d47f8a25b39b24cc")
        }
        XCTAssertEqual(SyncID.column("样本"), "c_6661c42b523f"); XCTAssertEqual(SyncID.question("样本量多少"), "07752e6d5b289828")
        XCTAssertEqual(SyncID.oldLog(list: "pl_aaaaaaaaaa", date: "2026-12-15", text: "投稿", same: 0), "lg_46f13325b297")
        for (id, pattern) in [(SyncID.newNote(), "^n_[0-9a-f]{16}$"), (SyncID.newList(), "^pl_[0-9a-f]{10}$"), (SyncID.newTurn(), "^t_[0-9a-f]{16}$"), (SyncID.newLog(), "^lg_[0-9a-f]{12}$"),
                              (SyncID.newDevice(.mac), "^mac[0-9a-f]{12}$"), (SyncID.newDevice(.ios), "^ios[0-9a-f]{12}$")] {
            XCTAssertNotNil(id.range(of: pattern, options: .regularExpression), id)
        }
        XCTAssertNotEqual(SyncID.newDevice(.mac), SyncID.newDevice(.mac))
    }
    func test阅读稿版本() {
        let trad = [("h1", "A Title"), ("p", "繁體 中文\u{3000}字"), ("p", "emoji 😀 x"), ("code", "a\n b\t")].map { (kind: $0.0, text: $0.1) }
        XCTAssertEqual(SyncID.draft(trad), "7828a4399f1f284d")
        var simp = trad; simp[1].text = "繁体中文 字\u{FEFF}"
        XCTAssertEqual(SyncID.draft(simp), SyncID.draft(trad))          // 繁简、空白不同，仍是同一版
        simp[1].text += "多"
        XCTAssertNotEqual(SyncID.draft(simp), SyncID.draft(trad))
        XCTAssertNotEqual(SyncID.draft(Array(trad.reversed())), SyncID.draft(trad))
    }
    func test书库里找同一份PDF_恰有一个才算() {
        let h = String(repeating: "ab", count: 32), other = String(repeating: "cd", count: 32)
        XCTAssertEqual(SyncAlias.onlyMatch(h, in: [("b", [other, h]), ("c", [other])]), "b")
        XCTAssertEqual(SyncAlias.onlyMatch(String(h.prefix(32)), in: [("b", [h.uppercased()])]), "b")
        XCTAssertNil(SyncAlias.onlyMatch(h, in: [("b", [h]), ("c", [h])])); XCTAssertNil(SyncAlias.onlyMatch(h, in: [("c", [other])])); XCTAssertNil(SyncAlias.onlyMatch("ab", in: [("b", [h])]))
    }
}
