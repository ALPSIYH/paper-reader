import Foundation
import XCTest
import ReaderSync
@testable import ReaderCore

final class InboxProjectTests: XCTestCase {
    private var root: URL!
    private var app: CoreApp!
    private var db: CoreDB { app.db }
    private var project = SyncID.newList()
    private var second = SyncID.newList()
    private let now = "2026-12-20T11:00:00"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let config = try JSONSerialization.data(withJSONObject: ["paper_library_root": root.path])
        try config.write(to: root.appendingPathComponent("tts_config.json"))
        app = try CoreApp(dataDir: root, dev: true)
        guard PaperDocs.root(app) == root.path else { throw XCTSkip("Test requires an isolated paper library") }
        for id in [project, second] {
            try db.run("INSERT INTO playlists(id,name,created_at,updated_at) VALUES(?,?,?,?)", [id,id,now,now])
            try db.run("INSERT INTO collections(playlist_id,kind) VALUES(?,'project')", [id])
        }
        for (id, doi) in [("one","https://doi.org/10.001/EXAMPLE"), ("two","10.001/other"), ("none","")] {
            try db.run("INSERT INTO feed_items(id,doi,title,sources,first_seen) VALUES(?,?,'Article','[]',?)", [id,doi,now])
        }
    }

    override func tearDownWithError() throws {
        app = nil
        if let root { try FileManager.default.removeItem(at: root) }
    }

    private func paper(_ id: String = "p1", doi: String = "10.001/example") throws {
        let dir = root.appendingPathComponent("papers/" + id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["title":"Article", "doi":doi]).write(to: dir.appendingPathComponent("meta.json"))
    }

    private func assign(_ ids: [String], to target: String? = nil) throws -> [String:Int] {
        let body = PJ.obj([("project",.str(target ?? project)),("ids",.arr(ids.map(PJ.str)))])
        let response = try FeedsCore(app).assign(body)
        return try XCTUnwrap(response as? [String:Int])
    }

    private func manual(_ id: String) throws -> [String] { try CoreCollections(app).manual(id).papers }

    func testExplicitRejoinAfterRemovalDoesNotReinstateOtherPapers() throws {
        try paper()
        try paper("p2", doi: "10.001/other")
        let col = CoreCollections(app)
        XCTAssertEqual(try assign(["one","two"])["linked"], 2)
        XCTAssertEqual(try assign(["one"])["existing"], 1)
        _ = try col.remove(project,"p1")
        _ = try col.remove(project,"p2")
        XCTAssertEqual(try FeedsCore(app).resolvePending(), 0)
        XCTAssertEqual(try col.openDetail(project)["manual"] as? Int, 0)
        XCTAssertEqual(try assign(["one"]), ["linked":1,"existing":0,"pending":0])
        XCTAssertEqual(try manual(project), ["p1"])
        XCTAssertEqual(try db.val("SELECT COUNT(*) FROM inbox_events WHERE item='one'") as? Int64, 2)
        XCTAssertEqual(try assign(["one"])["existing"], 1)
        XCTAssertEqual(try db.val("SELECT COUNT(*) FROM inbox_events WHERE item='one'") as? Int64, 2)
    }

    func testOpeningProjectAndFetchingItemRetryOnlyTheirOwnCandidates() throws {
        XCTAssertEqual(try assign(["one","two","none"])["pending"], 3)
        XCTAssertEqual(try assign(["one","two"],to:second)["pending"], 2)
        try paper()
        try paper("p2", doi:"10.001/other")
        let col = CoreCollections(app)
        XCTAssertEqual(try col.openDetail(project)["manual"] as? Int, 2)
        XCTAssertEqual(try manual(second), [])
        XCTAssertEqual(try FeedsCore(app).resolvePending(item:"one"), 1)
        XCTAssertEqual(try manual(second), ["p1"])
        XCTAssertEqual(try FeedsCore(app).resolvePending(item:"one"), 0)
        XCTAssertEqual(try assign(["none"])["pending"], 1)
    }

    func testDuplicatesMissingDOIAndFailedBatchNeverCreateFalseMembership() throws {
        try paper()
        try paper("duplicate", doi:"DOI:10.001/EXAMPLE")
        XCTAssertThrowsError(try assign(["one","missing"])) { error in
            XCTAssertEqual((error as? ApiError)?.status, 409)
        }
        XCTAssertNil(try db.val("SELECT 1 FROM inbox_events"))
        XCTAssertNil(try db.val("SELECT 1 FROM inbox_links"))
        XCTAssertEqual(try assign(["one","none"]), ["linked":0,"existing":0,"pending":2])
        XCTAssertEqual(try manual(project), [])
    }

    func testImmediateProjectReopenFindsNewLibraryPaper() throws {
        try paper()
        let col = CoreCollections(app)
        XCTAssertEqual(try assign(["two"])["pending"], 1)
        XCTAssertEqual(try col.openDetail(project)["manual"] as? Int, 0)
        try paper("p2", doi:"10.001/other")
        XCTAssertEqual(try col.openDetail(project)["manual"] as? Int, 1)
        XCTAssertEqual(try manual(project), ["p2"])
    }

    func testSyncedRemovalSuppressesAutomaticMaterializationUntilRequested() throws {
        XCTAssertEqual(try assign(["one"])["pending"], 1)
        try SyncTables.create(db)
        let key = SyncKey.member(project,SyncID.paper("p1"),"in")
        _ = try SyncTableStore(db).receive([SyncRecord(key,t:SyncTime.now(),d:SyncID.newDevice(.ios),val:["on":0])])
        try paper()
        XCTAssertEqual(try FeedsCore(app).resolvePending(), 0)
        XCTAssertEqual(try manual(project), [])
        XCTAssertEqual(try assign(["one"])["linked"], 1)
        XCTAssertEqual(try manual(project), ["p1"])
    }

    func testRestoresArchivedDocumentAndAcceptsExistingPlaylistMembership() throws {
        try paper()
        try db.run("INSERT INTO docs(id,voice,source,prepare,lang,created_at,updated_at,archived_at) VALUES('i_doc','v','cloud','all','en',?,?,?)", [now,now,now])
        try db.run("INSERT INTO meta(key,value) VALUES('paperdoc:i_doc',?)", [#"{"paper_id":"p1"}"#])
        XCTAssertEqual(try assign(["one"])["linked"], 1)
        XCTAssertNil(try db.val("SELECT archived_at FROM docs WHERE id='i_doc'"))
        try db.run("DELETE FROM collection_papers")
        try db.run("INSERT INTO playlist_items(playlist_id,doc_id,pos,added_at) VALUES(?,'i_doc',1,?)", [project,now])
        XCTAssertEqual(try assign(["one"]), ["linked":1,"existing":1,"pending":0])
        XCTAssertNil(try db.val("SELECT 1 FROM collection_papers"))
    }
}
