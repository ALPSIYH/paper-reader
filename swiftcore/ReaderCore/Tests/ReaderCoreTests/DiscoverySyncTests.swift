import XCTest
import ReaderSync
@testable import ReaderCore

final class DiscoverySyncTests: XCTestCase {
    private func setupEngine(_ kind: SyncID.Platform) throws -> CoreSync {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: path) }
        let app = try CoreApp(dataDir:path,dev:true), db = app.db
        try SyncTables.create(db)
        try SyncTables.setCtl(db,"state","on")
        try SyncTables.setCtl(db,"device",SyncID.newDevice(kind))
        try SyncTables.addTriggers(db)
        return CoreSync(app)
    }

    private func deliver(_ records: [SyncRecord], _ target: CoreSync) throws {
        let changes = try target.store.receive(records)
        try target.land(docs:changes.docs,lists:changes.lists,keys:changes.keys,CoreSync.Landing())
    }

    func testNewAndBackfillKeepDecisionAndLocalDownloadBoundary() throws {
        let mac = try setupEngine(.mac), phone = try setupEngine(.ios)
        let feed = try XCTUnwrap(ResearchCatalog.source(kind:"keyword", value:"climate", label:"Climate"))
        let created = SyncTime.iso(feed.created)
        try mac.db.run("INSERT INTO feed_sources(id,kind,value,label,created_at) VALUES(?,?,?,?,?)",
                       [feed.id,feed.kind,feed.value,feed.label,created])
        let feeds = FeedsCore(mac.app)
        var paper = FeedsCore.Item(doi:"10.5555/1",title:"A new article",url:"https://example.org/article",oa:"https://example.org/private.pdf")
        let id = FeedsCore.itemID(paper)
        XCTAssertEqual(try feeds.merge([paper],source:feed.id,seen:created),1)
        _ = try mac.processDirty(flush:false)
        let key = SyncKey("feeditem",id,"discovery." + feed.id)
        let discovery = try XCTUnwrap(mac.store.get(key))
        let source = try XCTUnwrap(mac.store.get(SyncKey("feed",feed.id,"made")))
        let state = SyncKey("feeditem",id,"state")
        XCTAssertNil(try mac.store.get(state))
        XCTAssertNil(discovery.val["oa_url"])
        try deliver([discovery],phone)
        XCTAssertNil(try phone.db.val("SELECT id FROM feed_items"))
        try deliver([source],phone)
        let first = try XCTUnwrap(ResearchCatalog.cached(phone.app).first)
        XCTAssertEqual(first.value["state"]?.string,"new")
        XCTAssertEqual(first.oa,"")
        XCTAssertThrowsError(try ResearchCatalog.retrieve(id,using:phone.app))
        let saved = try XCTUnwrap(ResearchCatalog.Feed(id:feed.id,payload:source.val))
        let unseen = try ResearchCatalog.candidates(phone.store,feeds:[saved],cached:[])
        XCTAssertEqual(unseen.map(\.id),[id])
        XCTAssertEqual(unseen.first?.value["state"]?.string,"new")
        try phone.db.run("UPDATE feed_items SET state='wanted',state_at=? WHERE id=?",[created,id])
        _ = try phone.processDirty(flush:false)
        let decision = try XCTUnwrap(phone.store.get(state))
        paper.abstract = "Verified abstract."
        paper.titleZh = "新论文"
        paper.abstractZh = "摘要。"
        XCTAssertEqual(try feeds.merge([paper],source:feed.id,seen:created),0)
        _ = try mac.processDirty(flush:false)
        let updated = try XCTUnwrap(mac.store.get(key))
        XCTAssertNotEqual(discovery.stamp,updated.stamp)
        try deliver([updated,updated],phone)
        try deliver([decision],mac)
        let visible = try ResearchCatalog.candidates(phone.store,feeds:[saved],cached:[])
        XCTAssertEqual(visible.count,1)
        XCTAssertEqual(visible.first?.titleZh,paper.titleZh)
        XCTAssertEqual(visible.first?.value["state"]?.string,"wanted")
        for engine in [mac,phone] {
            let row = try XCTUnwrap(ResearchCatalog.cached(engine.app).first)
            XCTAssertEqual(row.value["state"]?.string,"wanted")
            XCTAssertEqual(row.abstractZh,paper.abstractZh)
            XCTAssertEqual(row.abstract,paper.abstract)
            XCTAssertNil(try engine.db.val("SELECT c FROM sync_dirty"))
        }
        XCTAssertEqual(try ResearchCatalog.cached(mac.app).first?.oa,paper.oa)
        try phone.db.run("UPDATE feed_items SET state='new', state_at=? WHERE id=?",[created,id])
        _ = try phone.processDirty(flush:false)
        let reset = try XCTUnwrap(phone.store.get(SyncKey("feeditem",id,"is")))
        try deliver([reset],mac)
        XCTAssertEqual(try ResearchCatalog.cached(mac.app).first?.value["state"]?.string,"new")
        XCTAssertEqual(try ResearchCatalog.candidates(phone.store,feeds:[saved],cached:[]).first?.value["state"]?.string,"new")
        try feeds.deleteSource(feed.id)
        _ = try mac.processDirty(flush:false)
        let removed = try XCTUnwrap(mac.store.get(SyncKey("feed",feed.id,"is")))
        try deliver([removed],phone)
        var delayed = updated
        delayed.t += 1000
        try deliver([delayed],phone)
        XCTAssertTrue(try ResearchCatalog.cached(phone.app).isEmpty)
        XCTAssertTrue(try ResearchCatalog.candidates(phone.store,feeds:[],cached:[]).isEmpty)
        let recreated = try XCTUnwrap(ResearchCatalog.Feed(id:feed.id,payload:
                ["value":.str(feed.value),"kind":"keyword","created":.int(saved.created+3000)]))
        XCTAssertTrue(try ResearchCatalog.candidates(phone.store,feeds:[recreated],cached:[]).isEmpty)
    }

    func testJournalIDsMatchDesktop() throws {
        let phone = try XCTUnwrap(ResearchCatalog.source(kind:"journal",value:"1573-0891，0032-2687, 1573-0891",label:"Policy Sciences"))
        let mac = try setupEngine(.mac)
        let source = try FeedsCore(mac.app).addSource(.obj([("kind",.str("journal")),("value",.str("0032-2687,1573-0891"))]))
        XCTAssertEqual(phone.value,"0032-2687,1573-0891")
        XCTAssertEqual(source["id"] as? String,phone.id)
    }

    func testPhonePublishesOnlyCurrentHitsAndMacRetainsLater() throws {
        let phone = try setupEngine(.ios), mac = try setupEngine(.mac)
        let feed = try XCTUnwrap(ResearchCatalog.source(kind:"keyword",value:"polarization",label:"Polarization"))
        let recorder = try phone.recorder()
        let source = try XCTUnwrap(recorder.write(SyncKey("feed",feed.id,"made"),feed.payload,at:feed.created))
        CoreDocs.shared(phone.app).fakeEngines.insert("deepseek")
        guard FeedsCore(phone.app).fake else { throw XCTSkip("Only offline fixtures") }
        _ = try ResearchCatalog.fetch(feed,using:phone.app)
        let cached = try ResearchCatalog.cached(phone.app)
        let hit = try XCTUnwrap(cached.first)
        XCTAssertEqual(hit.matches[feed.id],feed.created)
        let stale = ResearchCatalog.Candidate(id:"fi_legacy",value:["title":"Old","sources":.arr([.str(feed.id)])],
                                             matches:[feed.id:feed.created-5000])
        try ResearchCatalog.publish(cached + [stale],sourceIDs:[feed.id],store:phone.store,recorder:recorder)
        let k = SyncKey("feeditem",hit.id,"discovery." + feed.id)
        let record = try XCTUnwrap(phone.store.get(k))
        XCTAssertNil(try phone.store.get(SyncKey("feeditem",stale.id,"discovery." + feed.id)))
        try ResearchCatalog.publish(cached,sourceIDs:[feed.id],store:phone.store,recorder:recorder)
        XCTAssertEqual(try phone.store.get(k),record)
        var unsafe = record
        unsafe.val["oa_url"] = "https://example.org/from-remote.pdf"
        unsafe.val["url"] = "file:///invalid"
        try deliver([source,unsafe],mac)
        let first = try XCTUnwrap(ResearchCatalog.cached(mac.app).first)
        XCTAssertEqual(first.abstract,hit.abstract)
        XCTAssertEqual(first.url,"")
        XCTAssertEqual(first.oa,"")
        XCTAssertEqual(first.value["state"]?.string,"new")
        try mac.db.run("UPDATE feed_items SET state='later',state_at=? WHERE id=?",[CoreTime.nowISO(),hit.id])
        _ = try mac.processDirty(flush:false)
        var late = record
        late.t += 1000
        late.val["title_zh"] = "补译"
        try deliver([late],mac)
        let result = try XCTUnwrap(ResearchCatalog.cached(mac.app).first)
        XCTAssertEqual(result.value["state"]?.string,"later")
        XCTAssertEqual(result.titleZh,"补译")
        XCTAssertNil(try mac.store.own(k))
    }
}
