import Foundation
import XCTest
@testable import ReaderCore

final class ManualInboxTests: XCTestCase {
    private func fixture(_ body: (FeedsCore) throws -> Void) throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let feeds = FeedsCore(try CoreApp(dataDir: home, dev: true))
        feeds.core.fakeEngines.insert("deepseek")
        guard feeds.fake else { throw XCTSkip("Local fixtures disabled") }
        try body(feeds)
    }

    func testReplayAndBackfillNeverEraseStateOrTranslations() throws {
        try fixture { f in
            let db = f.db
            var item = FeedsCore.Item(doi: "10.1234/a", title:"English", year:2026, titleZh:"已确认的题名")
            XCTAssertEqual(try f.merge([item],source:"a",seen:"first"),1)
            let id = FeedsCore.itemID(item)
            try db.run("UPDATE feed_items SET state='wanted',state_at='choice' WHERE id=?", [id])
            item.doi = "https://doi.org/10.1234/A"; item.titleZh = ""; item.abstract = "Metadata"
            for _ in 1...2 { XCTAssertEqual(try f.merge([item],source:"b",seen:"later"),0) }
            let r = try XCTUnwrap(db.one("SELECT * FROM feed_items"))
            XCTAssertEqual(r.str("state"),"wanted"); XCTAssertEqual(r.str("state_at"),"choice")
            XCTAssertEqual(r.str("abstract"),"Metadata"); XCTAssertEqual(r.str("title_zh"),"已确认的题名")
            XCTAssertEqual(r.str("first_seen"),"first")
            XCTAssertEqual(FeedsCore.ids(r.str("sources")),["a","b"])
            XCTAssertEqual(try f.items(state:"wanted",source:"",since:"",q:"已确认",limit:10,offset:0)["total"] as? Int,1)
            item.doi = ""; item.authors = "Smith"; let first = FeedsCore.itemID(item)
            item.authors = "Jones"; XCTAssertNotEqual(FeedsCore.itemID(item),first)
        }
    }

    func testManualRefreshRetryAndFailedCheckpoints() throws {
        try fixture { f in
            let good = try f.addSource(.obj([("kind",.str("journal")),("value",.str("1573-0891，0032-2687"))]))
            let bad = try f.addSource(.obj([("kind",.str("keyword")),("value",.str("offline"))]))
            XCTAssertEqual(good["value"] as? String, "0032-2687,1573-0891")
            let gid = try XCTUnwrap(good["id"] as? String), bid = try XCTUnwrap(bad["id"] as? String)
            XCTAssertNil(try f.db.val("SELECT 1 FROM feed_items"))
            XCTAssertFalse(f.busy.0)
            let partial = try f.refresh(only:nil)
            XCTAssertEqual(partial["added"] as? Int,1)
            XCTAssertEqual(partial["pending"] as? [String],[bid])
            XCTAssertNil(try f.db.val("SELECT value FROM meta WHERE key='feeds:last_refresh'"))
            XCTAssertNotNil(try f.db.val("SELECT value FROM meta WHERE key=?", ["feeds:covered:"+gid]))
            XCTAssertNil(try f.db.val("SELECT last_fetch_at FROM feed_sources WHERE id=?", [bid]))
            let retry = try f.refresh(only:nil,retry:true)
            XCTAssertEqual(retry["sources"] as? Int,1)
            XCTAssertEqual(retry["failed"] as? Int,1)
            XCTAssertTrue(JSONSerialization.isValidJSONObject(try f.status(progressOnly:true)))
            try f.deleteSource(bid)
            XCTAssertEqual(try f.refresh(only:nil)["added"] as? Int,0)
            XCTAssertNotNil(try f.db.val("SELECT value FROM meta WHERE key='feeds:last_refresh'"))
            try f.deleteSource(gid)
            XCTAssertNil(try f.db.val("SELECT value FROM meta WHERE key=?", ["feeds:covered:"+gid]))
            XCTAssertThrowsError(try f.fetch(good))
            XCTAssertNil(try f.db.val("SELECT 1 FROM feed_items"))
        }
    }

    func testTaipeiDateRollAndLongGap() {
        let cutoff = ISO8601DateFormatter().date(from:"2026-12-20T16:01:00Z")!
        let w = FeedsCore.window(cutoff:cutoff,checkpoint:"2026-10-03",created:nil)
        XCTAssertEqual(w.0,"2026-10-02"); XCTAssertEqual(w.1,"2026-12-21")
        XCTAssertEqual(FeedsCore.window(cutoff:cutoff,checkpoint:nil,created:nil).0,"2026-12-14")
    }

    func testOldDatabaseCanReopenWithBilingualInbox() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:file) }
        do {
            let db = try CoreDB(path:file.path)
            try db.run("ALTER TABLE feed_items DROP COLUMN title_zh")
            try db.run("ALTER TABLE feed_items DROP COLUMN abstract_zh")
            try db.run("INSERT INTO feed_items(id,title,sources,first_seen,state) VALUES('x','paper','[]','t','later')")
        }
        let reopened = try CoreDB(path:file.path)
        XCTAssertEqual(try reopened.val("PRAGMA user_version") as? Int64,18)
        try reopened.run("UPDATE feed_items SET title_zh='文献',abstract_zh='摘要'")
        XCTAssertEqual(try reopened.val("SELECT state FROM feed_items") as? String,"later")
    }
}
