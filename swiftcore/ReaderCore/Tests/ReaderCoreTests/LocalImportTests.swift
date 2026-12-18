import XCTest
import Foundation
@testable import ReaderCore

extension NativePDFTests {
    func testOriginalPDFImportsWithoutOnlineServices() throws {
        let imports = ImportsCore.shared(app)
        let data = try Data(contentsOf: pdf)
        let before = try app.db.val("SELECT count(*) FROM usage") as? Int64
        let result = try imports.localPDF(data, filename:"原件 2026.pdf", playlist:nil)
        let id = try XCTUnwrap(result["doc_id"] as? String)
        let second = try imports.localPDF(data, filename:"copy.pdf", playlist:nil)
        XCTAssertEqual(id, second["doc_id"] as? String)
        XCTAssertEqual(try app.db.val("SELECT count(*) FROM docs") as? Int64,1)
        XCTAssertEqual(result["pages"] as? Int,3)
        let docs = CoreDocs.shared(app)
        let r = try docs.require(id)
        let path = try XCTUnwrap(docs.sourcePDF(r))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath:path)),data)
        let view = try docs.view(r)
        XCTAssertTrue((view["pdf"] as? [String:Bool])?["original_only"] == true)
        XCTAssertEqual(r.str("title"),"原件 2026")
        XCTAssertFalse(imports.busy)
        XCTAssertThrowsError(try imports.localPDF(Data("%PDF invalid".utf8), filename:"not valid.pdf", playlist:nil))
        XCTAssertEqual(try app.db.val("SELECT count(*) FROM usage") as? Int64,before)
        let md = URL(fileURLWithPath:try XCTUnwrap(r.str("path")))
        _ = try engine().publish(root:root, replacing:md)
        XCTAssertEqual(try imports.localPDF(data, filename:"again.pdf", playlist:nil)["doc_id"] as? String,id)
        XCTAssertTrue(try String(contentsOf:md, encoding:.utf8).contains("离线验证译文"))
        XCTAssertNil((try docs.view(docs.require(id))["pdf"] as? [String:Bool])?["original_only"])
        XCTAssertEqual(try Data(contentsOf:pdf), data)
    }

    func testHistoryDoesNotRemovePendingImports() {
        let list = (0..<120).map { i in
            ImportsCore.Job(["id":.str(String(i)), "state":.str(i<60 ? "done" : i==119 ? "running" : "queued")])
        }
        let kept = ImportsCore.retained(list)
        XCTAssertEqual(kept.count,110)
        XCTAssertEqual(kept.suffix(60).map(\.id),list.suffix(60).map(\.id))
        XCTAssertEqual(BlocksConvert.spot(-1, ReaderDraft("Title")),0)
    }

    func testAudioTargetInTemporaryDirectories() throws {
        let base = URL(fileURLWithPath:"/private/tmp").appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at:base, withIntermediateDirectories:false)
        defer { try? fm.removeItem(at:base) }
        let name = CoreSpeech.fileName(recipe:"deadbeef", text:"New recording.")
        XCTAssertNotNil(SharedAudio.target(base, name:name))
        try fm.createSymbolicLink(at:base.appendingPathComponent("audio"), withDestinationURL:root)
        XCTAssertNil(SharedAudio.target(base, name:name))
    }
}
