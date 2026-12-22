import Foundation
import XCTest
import ReaderSync
@testable import ReaderCore

final class InboxHistoryTests: XCTestCase {
    private func peer(_ platform: SyncID.Platform) throws -> CoreSync {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        let app = try CoreApp(dataDir: dir, dev: true)
        try SyncTables.create(app.db)
        try SyncTables.setCtl(app.db,"state","on")
        try SyncTables.setCtl(app.db,"device",SyncID.newDevice(platform))
        try SyncTables.addTriggers(app.db)
        return CoreSync(app)
    }

    private func deliver(_ source: CoreSync, _ target: CoreSync) throws {
        let batch = try source.store.items(c:"feeditem",f:nil).map(\.record)
        let change = try target.store.receive(batch)
        try target.land(docs:change.docs,lists:change.lists,keys:change.keys,CoreSync.Landing())
    }

    private func archive(_ ids:[String]) throws -> Data {
        let rows = ids.map { id in
            ["title":"Sample","zh":"测试","authors":"A","abstract":"English","az":"摘要","doi":"10.5555/"+id,
             "sourceID":id,"journal":"Example","pub":"2026-01-01","days":["2026-01-01"],"details":["Initial"],"extra":""] as [String:Any]
        }
        return try JSONSerialization.data(withJSONObject:["schema":1,"articles":rows,"days":["2026-01-01":ids.count,"2026-01-02":0]])
    }

    func testRestoreRollsBackOnDuplicateAndPreservesLiveDecision() throws {
        let mac = try peer(.mac), db = mac.db, f = FeedsCore(mac.app)
        XCTAssertThrowsError(try InboxArchive.restore(archive(["a","a"]),into:db))
        XCTAssertTrue(try db.all("SELECT id FROM feed_items").isEmpty)
        let row = FeedsCore.Item(doi:"10.5555/b",title:"Sample",abstract:"A different version")
        let id = FeedsCore.itemID(row)
        _ = try f.merge([row],source:"s",seen:"2026-01-03T12:00:00")
        _ = try f.mark(.obj([("ids",.arr([.str(id)])),("state",.str("wanted"))]))
        let payload = try archive(["a","b"])
        XCTAssertEqual(try InboxArchive.restore(payload,into:db),1)
        XCTAssertEqual(try InboxArchive.restore(payload,into:db),0)
        let stored = try XCTUnwrap(db.one("SELECT * FROM feed_items WHERE id=?",[id]))
        XCTAssertEqual(stored.str("state"),"wanted")
        XCTAssertEqual(stored.str("abstract_zh") ?? "","")
        XCTAssertEqual(try db.all("SELECT * FROM inbox_dates").count,3)
        let days = try XCTUnwrap(f.historySummary()["days"] as? [String:Int])
        XCTAssertEqual(days["2026-01-01"],2)
        XCTAssertEqual(days["2026-01-02"],0)
        XCTAssertEqual(days["2026-01-03"],1)
    }

    func testMobileChoiceNoteCursorAndIdempotentDelivery() throws {
        let mac = try peer(.mac), phone = try peer(.ios)
        _ = try InboxArchive.restore(archive(["a"]),into:mac.db)
        _ = try mac.processDirty(flush:false)
        try deliver(mac,phone)
        let item = try XCTUnwrap(ResearchCatalog.candidates(phone.store,feeds:[],cached:[]).first)
        XCTAssertEqual(item.value["state"]?.string,"archived")
        let writer = try phone.recorder(), now = SyncTime.now()
        try ResearchCatalog.decide(item,state:"wanted",store:phone.store,recorder:writer,at:now)
        try ResearchCatalog.annotate(item,note:"Read methods",store:phone.store,recorder:writer,at:now)
        try ResearchCatalog.resume(item.id,store:phone.store,recorder:writer,at:now)
        try deliver(phone,mac)
        try deliver(phone,mac)
        let f = FeedsCore(mac.app)
        let saved = try XCTUnwrap(mac.db.one("SELECT * FROM feed_items WHERE id=?",[item.id]))
        XCTAssertEqual(saved.str("state"),"wanted")
        XCTAssertEqual(try f.projection(saved).note,"Read methods")
        XCTAssertEqual(try f.historySummary()["cursor"] as? String,item.id)
        XCTAssertEqual(try mac.db.all("SELECT * FROM inbox_events WHERE field LIKE 'action.%'").count,2)
    }

    func testFetchAndUnsubscribeDoNotStrandSelections() throws {
        let mac = try peer(.mac), f = FeedsCore(mac.app)
        let feed = try XCTUnwrap(ResearchCatalog.source(kind:"keyword",value:"test",label:"Test"))
        let rows = ["a","b"].map { FeedsCore.Item(doi:"10.5555/"+$0,title:$0) }
        let id = FeedsCore.itemID(rows[0])
        try mac.db.run("INSERT INTO feed_sources(id,kind,value,label,created_at) VALUES(?,?,?,?,?)",
                       [feed.id,feed.kind,feed.value,feed.label,SyncTime.iso(feed.created)])
        _ = try f.merge(rows,source:feed.id,seen:SyncTime.iso(feed.created))
        _ = try f.mark(.obj([("ids",.arr([.str(id)])),("state",.str("wanted"))]))
        try f.fetched(id)
        _ = try f.mark(.obj([("ids",.arr([.str(id)])),("state",.str("later")),("expected",.obj([(id,.str("fetched"))]))]))
        try f.unsubscribe(feed.id,purge:false)
        let states = try mac.db.all("SELECT state FROM feed_items").compactMap{$0.str("state")}.sorted()
        XCTAssertEqual(states,["archived","later"])
    }

    func testConcurrentDecisionsCanBeResolvedWithoutErasingHistory() {
        var events = ["A":InboxEvent(kind:"choice",at:2,value:"wanted"),"B":InboxEvent(kind:"choice",at:3,value:"ignored")]
        let before = InboxProjection(events,seen:1,abstract:"",title:"Paper",legacy:"new")
        XCTAssertTrue(before.conflict)
        events["C"] = InboxEvent(kind:"choice",at:4,value:"later",parents:before.heads("choice"))
        let after = InboxProjection(events,seen:1,abstract:"",title:"Paper",legacy:"new")
        XCTAssertFalse(after.conflict)
        XCTAssertEqual(after.choice,"later")
        XCTAssertEqual(after.history.count,3)
    }

    func testJournalOrderAndCountsUseAllPagesOfTheFilteredResult() throws {
        let mac = try peer(.mac), f = FeedsCore(mac.app)
        for (i,journal) in ["", "Z", " A", "A", "Z", "B"].enumerated() {
            try mac.db.run("INSERT INTO feed_items(id,title,journal,first_seen,sources,state) VALUES(?,?,?,'2026-01-03','[]',?)",
                           [String(i),"Example",journal,i == 4 ? "ignored" : "new"])
        }
        let response = try f.items(state:"new",source:"",since:"",q:"",limit:2,offset:2,options:["order":"journal"])
        XCTAssertEqual(response["journal_counts"] as? [String:Int],["A":2,"B":1,"Z":1,"":1])
        let page = try XCTUnwrap(response["items"] as? [[String:Any]])
        XCTAssertEqual(page.compactMap { $0["journal"] as? String },["B","Z"])
        let end = try f.items(state:"all",source:"",since:"",q:"",limit:2,offset:0,options:["order":"journal","anchor":"0"])
        XCTAssertEqual(end["offset"] as? Int,4)
    }

    func testCachedPhoneHitKeepsArchiveUntilExplicitlyReopened() throws {
        let mac = try peer(.mac), phone = try peer(.ios)
        _ = try InboxArchive.restore(archive(["a"]),into:mac.db)
        _ = try mac.processDirty(flush:false)
        try deliver(mac,phone)
        let feed = try XCTUnwrap(ResearchCatalog.source(kind:"keyword",value:"example",label:"Test"))
        let id = FeedsCore.itemID(.init(doi:"10.5555/a"))
        let fresh = ResearchCatalog.Candidate(id:id,value:["title":"Sample","state":"new"],matches:[feed.id:feed.created])
        let list = try ResearchCatalog.candidates(phone.store,feeds:[feed],cached:[fresh])
        let row = try XCTUnwrap(ResearchCatalog.candidate(id,store:phone.store,feeds:[feed],cached:fresh))
        XCTAssertEqual(list.first?.value["state"]?.string,"archived")
        XCTAssertEqual(row.value["state"]?.string,"archived")
        try ResearchCatalog.decide(row,state:"new",store:phone.store,recorder:phone.recorder(),at:SyncTime.now())
        XCTAssertEqual(try ResearchCatalog.candidate(id,store:phone.store,feeds:[feed],cached:fresh)?.value["state"]?.string,"new")
    }
}
