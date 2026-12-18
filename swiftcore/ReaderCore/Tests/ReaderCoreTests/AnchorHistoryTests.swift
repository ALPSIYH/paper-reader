import XCTest
import Foundation
@testable import ReaderCore

final class AnchorHistoryTests: XCTestCase {
    private let english = "A unique English paragraph remains exactly the same in both versions."
    private let oldQuote = "这是旧版译文的一段原话。"
    private let changed = "重新翻译后，先前选取的字句已不存在。"
    private let intro = "A separate introductory paragraph appears before the original passage.\n\n增补的导言。"
    private func draft(_ body: String, id: String = "same") -> String {
        "---\nlibrary_id: \"\(id)\"\nlibrary_source: \"bilingual\"\n---\n\n" + body
    }

    func testRequiresUniqueVerbatimParagraphAndOriginalQuote() {
        let old = ReaderDraft(english + "\n\n" + oldQuote)
        let new = ReaderDraft(intro + "\n\n" + english + "\n\n" + changed)
        let h = AnchorHistory(current: new, earlier: [old])
        XCTAssertEqual(h.locate(1, quote: oldQuote), 3)
        XCTAssertNil(h.locate(3, quote: oldQuote))
        XCTAssertNil(h.locate(1, quote: "只有大致相同的两个字句"))
        XCTAssertNil(AnchorHistory(current: old, earlier: [old]).locate(1,quote:oldQuote))
        let other = "This other source paragraph must not be confused with the first one."
        for body in [
            english + " Edited.\n\n" + changed,
            english + "\n\n" + changed + "\n\n" + english + "\n\n" + changed,
            english + "\n\n" + other + "\n\n" + changed,
            intro + "\n\n" + english + "\n\n" + changed + "\n\n" + oldQuote
        ] {
            XCTAssertNil(AnchorHistory(current: ReaderDraft(body), earlier: [old]).locate(1,quote:oldQuote))
        }
        let conflict = ReaderDraft(other + "\n\n" + oldQuote)
        let both = ReaderDraft(intro + "\n\n" + english + "\n\n" + changed + "\n\n" + other + "\n\n" + changed)
        XCTAssertNil(AnchorHistory(current:both,earlier:[old,conflict]).locate(1,quote:oldQuote))
        let duplicate = ReaderDraft(english + "\n\n" + oldQuote + "\n\n" + other + "\n\n" + oldQuote)
        XCTAssertNil(AnchorHistory(current:new,earlier:[duplicate]).locate(1,quote:oldQuote))
    }

    func testFinishedUpgradeRepairsOnlyPreviouslyUnmatchedAndIsReversible() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at:root) }
        let dir = root.appendingPathComponent("imports")
        try fm.createDirectory(at:dir,withIntermediateDirectories:true)
        let md = draft(intro + "\n\n" + english + "\n\n" + changed)
        let source = dir.appendingPathComponent("i_test.md")
        try md.write(to:source,atomically:true,encoding:.utf8)
        let db = try CoreDB(path:root.appendingPathComponent("reader.db").path)
        try db.run("INSERT INTO docs(id,content_hash,voice,source,prepare,lang,created_at,updated_at) VALUES('i_test',?,'v','s','p','zh','1','1')",[DocsPy.sha1Hex(md)])
        let raw = "{\"b\": 1, \"t\": \"\(oldQuote)\"}"
        func add(_ id:String, _ quote:String, _ deleted:String? = nil) throws {
            try db.run("INSERT INTO notes(id,doc_id,kind,model,text,anchor,created_at,deleted_at) VALUES(?,'i_test','me','highlight',?,?,'1',?)",[id,quote,raw,deleted])
        }
        func anchor(_ id:String) throws -> String? { try db.val("SELECT anchor FROM notes WHERE id=?",[id]) as? String }
        try add("old",oldQuote)
        try add("deleted",oldQuote,"2")
        try add("edit",oldQuote)
        try add("correct","增补的导言。")
        try db.run("INSERT INTO ask_turns(id,doc_id,seq,role,content,anchor,created_at) VALUES('q','i_test',1,'user','问题',?,'1')",[raw])
        let first = try BlocksConvert.run(db,dataRoot:root.path)
        XCTAssertEqual(first.report.how[.none],4)
        XCTAssertEqual(try anchor("old"),raw)
        try add("new",oldQuote)
        try db.run("UPDATE notes SET text='修改后的原话' WHERE id='edit'")
        let earlier = dir.appendingPathComponent("i_test.md.reader-backup-1796309699767")
        try draft(english + "\n\n" + oldQuote,id:"different").write(to:earlier,atomically:true,encoding:.utf8)
        _ = try BlocksConvert.run(db,dataRoot:root.path)
        XCTAssertEqual(try anchor("old"),raw)
        try draft(english + "\n\n" + oldQuote).write(to:earlier,atomically:true,encoding:.utf8)
        let fixed = try BlocksConvert.run(db,dataRoot:root.path)
        XCTAssertEqual(fixed.report.how[.history],3)
        let old = try XCTUnwrap(try anchor("old"))
        let a = try XCTUnwrap(PJ.parse(old))
        XCTAssertEqual(a.get("b").pureInt,3)
        XCTAssertEqual(a.get("b0").pureInt,1)
        XCTAssertEqual(a.get("moved").string,"changed")
        XCTAssertEqual(a.get("t").string,oldQuote)
        XCTAssertEqual(try db.val("SELECT anchor FROM ask_turns WHERE id='q'") as? String,old)
        XCTAssertEqual(try db.val("SELECT deleted_at FROM notes WHERE id='deleted'") as? String,"2")
        XCTAssertEqual(try db.val("SELECT text FROM notes WHERE id='old'") as? String,oldQuote)
        for key in ["correct","new","edit"] { XCTAssertEqual(try anchor(key),raw) }
        XCTAssertEqual(try BlocksConvert.run(db,dataRoot:root.path).report.anchors,0)
        try db.run("UPDATE ask_turns SET anchor='{}' WHERE id='q'")
        XCTAssertThrowsError(try BlocksConvert.undoHistory(db))
        XCTAssertEqual(try anchor("old"),old)
        try db.run("UPDATE ask_turns SET anchor=? WHERE id='q'",[old])
        try BlocksConvert.undoHistory(db)
        _ = try BlocksConvert.run(db,dataRoot:root.path)
        XCTAssertEqual(try anchor("old"),raw)
        XCTAssertEqual(try db.val("SELECT anchor FROM ask_turns WHERE id='q'") as? String,raw)
    }
}
