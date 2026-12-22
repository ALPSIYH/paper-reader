import XCTest
import ReaderSync
@testable import ReaderCore

final class AutomaticBackfillSyncTests: XCTestCase {
    private let doi = "10.5555/article"
    private var id: String { FeedsCore.itemID(.init(doi:doi)) }
    private let title = "An example article"
    private let abstract = "The authors examined a sample of 153 participants. A follow-up survey found no change in the reported outcome."
    private let key = "hit." + DocsPy.sha1Hex("backfill|run")
    private let stamp: Int64 = 1_760_000_000_000

    private func peer(_ platform: SyncID.Platform) throws -> CoreSync {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        addTeardownBlock { try FileManager.default.removeItem(at:dir) }
        let app = try CoreApp(dataDir:dir,dev:true)
        try SyncTables.create(app.db)
        try SyncTables.setCtl(app.db,"state","on")
        try SyncTables.setCtl(app.db,"device",SyncID.newDevice(platform))
        try SyncTables.addTriggers(app.db)
        return CoreSync(app)
    }

    private func deliver(_ batch: [SyncRecord], to target: CoreSync) throws {
        let change = try target.store.receive(batch)
        try target.land(docs:change.docs,lists:change.lists,keys:change.keys,CoreSync.Landing())
    }

    private func archive(extra:String = "", abstract:String = "") -> InboxEvent {
        InboxEvent(kind:"archive",at:stamp,value:extra,days:["2025-10-09"],fields:[
            "doi":doi,"title":title,"title_zh":"示例","default":"archived","abstract":abstract])
    }

    private func backfill(_ feed: ResearchCatalog.Feed? = nil) -> InboxEvent {
        InboxEvent(kind:"backfill",at:stamp+3000,fields:[
            "mode":"automatic","doi":doi,"title":title,"abstract":abstract,"provider":"OpenAlex",
            "run":"run","source":feed?.id ?? "","created":feed.map{ String($0.created) } ?? "","choice":"1"])
    }

    private func cached(_ event: InboxEvent, feed: ResearchCatalog.Feed? = nil) -> ResearchCatalog.Candidate {
        var c = ResearchCatalog.Candidate(id:id,value:["title":.str(title),"doi":.str(doi),"state":"archived"],
                                          seen:stamp,matches:feed.map { [$0.id:$0.created] } ?? [:])
        c.inbox = InboxProjection([key:event],seen:stamp,abstract:"",title:title,legacy:"archived")
        return c
    }

    private func record(_ event: InboxEvent, field: String? = nil) throws -> SyncRecord {
        SyncRecord(SyncKey("feeditem",id,field ?? key),t:event.at,d:SyncID.newDevice(.ios),
                   val:["j":.str(try InboxEvent.text(event))])
    }

    func testArchiveOnlyMobileToMacDoesNotMakeDecisionOrMoveDates() throws {
        let phone = try peer(.ios), mac = try peer(.mac)
        try InboxEvent.write(id,key:"archive",event:archive(),store:phone.store,recorder:phone.recorder())
        try deliver(try phone.store.items(c:"feeditem",k:id).map(\.record),to:mac)
        // A legacy archive often has no state stamp. Receiving metadata must not synthesize one.
        try mac.db.run("UPDATE feed_items SET state_at=NULL WHERE id=?",[id])
        _ = try mac.processDirty(flush:false)
        let before = try XCTUnwrap(mac.db.one("SELECT * FROM feed_items WHERE id=?",[id]))
        for _ in 0..<2 {
            try ResearchCatalog.publishBackfills([cached(backfill())],sourceIDs:[],store:phone.store,recorder:phone.recorder())
        }
        let batch = try phone.store.items(c:"feeditem",k:id).map(\.record)
        XCTAssertEqual(Set(batch.map{ $0.key.f }),Set(["archive",key]))
        let phoneRow = try XCTUnwrap(ResearchCatalog.candidate(id,store:phone.store,feeds:[],cached:nil))
        XCTAssertEqual(phoneRow.abstract,abstract)
        XCTAssertEqual(phoneRow.value["state"]?.string,"archived")
        XCTAssertEqual(phoneRow.seen,stamp)
        try deliver(batch,to:mac)
        try deliver(batch,to:mac)
        let after = try XCTUnwrap(mac.db.one("SELECT * FROM feed_items WHERE id=?",[id]))
        XCTAssertEqual(after.str("abstract"),abstract)
        for column in ["state","state_at","sources","first_seen","title","title_zh","doi"] {
            XCTAssertEqual(before.str(column),after.str(column),column)
        }
        XCTAssertEqual(try InboxEvent.read(mac.db,id:id)[id]?[key]?.fields["provider"],"OpenAlex")
        XCTAssertNil(try mac.db.val("SELECT 1 FROM sync_dirty"))
    }

    func testStandaloneRetryIgnoresCachedDiscoveriesAndStaleSubscriptions() throws {
        let phone = try peer(.ios)
        let feed = try XCTUnwrap(ResearchCatalog.source(kind:"journal",value:"0032-2687",label:"Example"))
        let r = try phone.recorder(), store = phone.store
        let made = try XCTUnwrap(r.write(SyncKey("feed",feed.id,"made"),feed.payload,at:feed.created))
        try store.land(made)
        var cache = cached(backfill(feed),feed:feed)
        cache.inbox.events["hit.news"] = InboxEvent(kind:"hit",at:stamp,fields:["source":feed.id])
        try ResearchCatalog.publishBackfills([cache],sourceIDs:[feed.id],store:store,recorder:r)
        XCTAssertTrue(try store.items(c:"feeditem",k:id).isEmpty)
        try ResearchCatalog.publish(cache,source:feed.id,created:feed.created,store:store,recorder:r,at:stamp)
        var outdated = backfill(feed)
        outdated.fields["created"] = String(feed.created-1000)
        try ResearchCatalog.publishBackfills([cached(outdated)],sourceIDs:[feed.id],store:store,recorder:r)
        try ResearchCatalog.publishBackfills([cache],sourceIDs:[],store:store,recorder:r)
        XCTAssertNil(try store.get(SyncKey("feeditem",id,key)))
        try ResearchCatalog.publishBackfills([cache],sourceIDs:[feed.id],store:store,recorder:r)
        XCTAssertEqual(Set(try store.items(c:"feeditem",k:id).map { $0.record.key.f }),Set(["discovery."+feed.id,key]))
    }

    func testWaitingRequestChecksExactActionWhenMacStateIsRoundedToSeconds() throws {
        let phone = try peer(.ios), store = phone.store, writer = try phone.recorder()
        let time = stamp+543
        let state = SyncRecord(SyncKey("feeditem",id,"state"),t:time,d:SyncID.newDevice(.mac),
                               val:["state":"waiting","at":.int(stamp),"doi":.str(doi),"title":.str(title)])
        let choice = InboxEvent(kind:"choice",at:time,value:"waiting")
        try store.receive([state,record(choice,field:"action."+UUID().uuidString)])
        let item = try XCTUnwrap(ResearchCatalog.candidate(id,store:store,feeds:[],cached:nil))
        XCTAssertEqual(item.value["at"]?.int,time)
        var event = backfill()
        event.fields["mode"] = "waiting"
        event.fields["choice"] = String(stamp) // An older request within the same second.
        try ResearchCatalog.publishBackfills([cached(event)],sourceIDs:[],store:store,recorder:writer)
        XCTAssertNil(try store.get(SyncKey("feeditem",id,key)))
        event.fields["choice"] = String(time)
        try ResearchCatalog.publishBackfills([cached(event)],sourceIDs:[],store:store,recorder:writer)
        XCTAssertEqual(try ResearchCatalog.candidate(id,store:store,feeds:[],cached:nil)?.abstract,abstract)
    }

    func testSameRefreshCanPublishDiscoveryThenAutomaticAbstract() throws {
        let phone = try peer(.ios), mac = try peer(.mac)
        let feed = try XCTUnwrap(ResearchCatalog.source(kind:"journal",value:"0032-2687",label:"Example"))
        let r = try phone.recorder()
        let made = try XCTUnwrap(r.write(SyncKey("feed",feed.id,"made"),feed.payload,at:feed.created))
        try phone.store.land(made)
        try ResearchCatalog.publish([cached(backfill(feed),feed:feed)],sourceIDs:[feed.id],store:phone.store,recorder:r)
        let records = try phone.store.items(c:"feeditem",k:id).map(\.record)
        XCTAssertEqual(Set(records.map{ $0.key.f }),Set(["discovery."+feed.id,key]))
        let row = try XCTUnwrap(ResearchCatalog.candidate(id,store:phone.store,feeds:[feed],cached:nil))
        XCTAssertEqual(row.abstract,abstract)
        XCTAssertEqual(row.value["state"]?.string,"new")
        XCTAssertEqual(row.sources,[feed.id])
        // Split snapshots may carry the supplement before the discovery.
        try deliver(records.filter{ $0.key.f == key },to:mac)
        XCTAssertNil(try mac.db.val("SELECT 1 FROM feed_items"))
        try deliver([made]+records,to:mac)
        XCTAssertEqual(try mac.db.val("SELECT abstract FROM feed_items") as? String,abstract)
        XCTAssertEqual(try mac.db.val("SELECT state FROM feed_items") as? String,"new")
        XCTAssertEqual(try InboxEvent.read(mac.db,id:id)[id]?[key]?.kind,"backfill")
    }

    func testProjectionRefusesDeletedUnavailableConflictedAndMismatchedItems() throws {
        let phone = try peer(.ios)
        let r = try phone.recorder()
        func publish(_ event: InboxEvent) throws {
            try ResearchCatalog.publish([cached(event)],sourceIDs:[],store:phone.store,recorder:r)
            XCTAssertNil(try phone.store.get(SyncKey("feeditem",id,key)))
        }
        try publish(backfill())
        try InboxEvent.write(id,key:"archive",event:archive(extra:"unavailable"),store:phone.store,recorder:r)
        try publish(backfill())
        try InboxEvent.write(id,key:"archive",event:archive(abstract:"Already verified"),store:phone.store,recorder:r)
        try publish(backfill())
        try InboxEvent.write(id,key:"archive",event:archive(),store:phone.store,recorder:r)
        for (field,value) in [("doi","10.5555/other"),("title","Wrong title"),("abstract",""),("source","missing")] {
            var bad = backfill()
            bad.fields[field] = value
            try publish(bad)
        }
        for state in ["wanted","ignored"] {
            try InboxEvent.write(id,key:"action."+UUID().uuidString,
                                 event:InboxEvent(kind:"choice",at:stamp+2000,value:state),
                                 store:phone.store,recorder:r)
        }
        try publish(backfill())
        _ = try phone.store.receive([record(backfill())])
        let locked = try XCTUnwrap(ResearchCatalog.candidate(id,store:phone.store,feeds:[],cached:nil))
        XCTAssertTrue(locked.conflict)
        XCTAssertEqual(locked.abstract,"")
    }

    func testIncomingEventCannotOverwriteOrRecreateAndRespectsNewChoices() throws {
        let mac = try peer(.mac)
        try deliver([record(archive(),field:"archive")],to:mac)
        let f = FeedsCore(mac.app)
        _ = try f.mark(.obj([("ids",.arr([.str(id)])),("state",.str("wanted"))]))
        _ = try mac.processDirty(flush:false)
        let before = try mac.db.val("SELECT state_at FROM feed_items") as? String
        var incorrect = backfill()
        incorrect.fields["title"] = "An unrelated article"
        try deliver([record(incorrect,field:"hit.bad")],to:mac)
        XCTAssertEqual(try mac.db.val("SELECT abstract FROM feed_items") as? String,"")
        try deliver([record(backfill())],to:mac)
        XCTAssertEqual(try mac.db.val("SELECT abstract FROM feed_items") as? String,abstract)
        XCTAssertEqual(try mac.db.val("SELECT state FROM feed_items") as? String,"wanted")
        XCTAssertEqual(try mac.db.val("SELECT state_at FROM feed_items") as? String,before)
        var different = backfill()
        different.fields["abstract"] = String(repeating:"Different text. ",count:10)
        try deliver([record(different,field:"hit.other")],to:mac)
        XCTAssertEqual(try mac.db.val("SELECT abstract FROM feed_items") as? String,abstract)
        try SyncTables.applying(mac.db) { _ = try mac.db.run("DELETE FROM feed_items WHERE id=?",[id]) }
        try deliver([record(backfill(),field:"hit.repeat")],to:mac)
        XCTAssertNil(try mac.db.val("SELECT 1 FROM feed_items"))
    }
}
