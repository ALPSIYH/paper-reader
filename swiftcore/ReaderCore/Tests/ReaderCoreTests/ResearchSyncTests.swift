import XCTest
import ReaderSync
@testable import ReaderCore

final class ResearchSyncTests: XCTestCase {
    func testResearchRoundTrip() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: path) }
        let app = try CoreApp(dataDir: path, dev: true), db = app.db
        let s = CoreSync(app), id = SyncID.newList(), now = "2026-12-01T10:00:00"
        try SyncTables.create(db)
        try SyncTables.setCtl(db, "state", "on")
        try SyncTables.setCtl(db, "device", SyncID.newDevice(.mac))
        let r = try s.recorder(), ios = SyncID.newDevice(.ios)
        try db.run("INSERT INTO playlists(id,name,created_at,updated_at,active,pos) VALUES(?,?,?,?,0,1)", [id,"工作",now,now])
        try db.run("INSERT INTO collections(playlist_id, kind, attrs, note, updated_at) VALUES(?, 'project', ?, '说明', ?)",
                   [id,#"{"status":"active","log":[{"date":"2026-12-01","text":"开题"}]}"#,now])
        try db.run("INSERT INTO collection_reviews(playlist_id,generated_at,paper_ids,text,sources) VALUES(?,?, '[]', '综述', '[]')",[id,now])
        try db.run("INSERT INTO collection_columns VALUES(?, '方法', '研究方法', ?, ?, ?)",[id,#"{"p1":{"value":"OLS"}}"#,now,now])
        let feed = try XCTUnwrap(ResearchCatalog.source(kind:"keyword",value:"politics",label:"政治"))
        try db.run("INSERT INTO feed_sources(id,kind,value,label,created_at) VALUES(?,?,?,?,?)",[feed.id,feed.kind,feed.value,feed.label,now])
        try r.adopt(SyncKey("list",id,"made"), ["created": 1], t: 1)
        try r.adopt(SyncKey("list",id,"name"), ["name": "工作"], t: 1)
        try s.seedResearch(r)
        try s.seedResearch(r)
        try SyncTables.addTriggers(db)
        func state() throws -> SyncListState { try SyncMerge.listState(id, in: SyncView(s.store)) }
        XCTAssertEqual(try state().field("kind")?["v"]?.string, "project")
        XCTAssertEqual(try state().field("review")?["text"]?.string, "综述")
        XCTAssertEqual(try state().logs().count, 1)
        XCTAssertEqual(try state().columns().first?.cells.count, 1)
        XCTAssertEqual(try s.store.get(SyncKey("feed",feed.id,"made"))?.val["label"]?.string, "政治")
        var t = SyncTime.now()
        func remote(_ key: SyncKey, _ val: SyncObject) throws {
            t += 100
            let changes = try s.store.receive([SyncRecord(key,t:t,d:ios,val:val)])
            try s.land(docs:changes.docs, lists:changes.lists, keys:changes.keys, CoreSync.Landing())
        }
        try remote(SyncKey("list", id, "name"), ["name":"修改"])
        XCTAssertEqual(try db.val("SELECT kind FROM collections") as? String, "project")
        try remote(SyncKey("list", id, "note"), ["text":"手机说明","at":.int(t)])
        XCTAssertEqual(try db.val("SELECT note FROM collections") as? String, "手机说明")
        try remote(SyncKey("list",id,"attr.status"), ["j":"\"writing\""])
        XCTAssertEqual(try CoreCollections.project(db.val("SELECT attrs FROM collections") as? String).status, "writing")
        try remote(SyncKey("log",id + "/" + SyncID.newLog(),"made"), ["text":"已写","date":"2026-12-02"])
        XCTAssertEqual(try CoreCollections.project(db.val("SELECT attrs FROM collections") as? String).log.count, 2)
        try remote(SyncKey("col", id + "/" + SyncID.column("方法"),"is"), ["on":0])
        XCTAssertNil(try db.val("SELECT name FROM collection_columns"))
        try remote(SyncKey("feed", feed.id, "is"), ["on":0])
        XCTAssertNil(try db.val("SELECT id FROM feed_sources"))
        XCTAssertNil(try db.val("SELECT 1 FROM sync_dirty"))
        try db.run("UPDATE collections SET note='电脑修改', note_updated_at=?", [now])
        _ = try s.processDirty(flush:false)
        XCTAssertEqual(try state().field("note")?["text"]?.string, "电脑修改")
        XCTAssertEqual(try state().field("review")?["text"]?.string,"综述")
        XCTAssertEqual(try state().logs().count, 2)
    }

    func testFirstMergePreservesLocalResearchAndSeedsOnResume() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let previous = CoreSync.autoRun
        CoreSync.autoRun = false
        defer { CoreSync.autoRun = previous }
        let app = try CoreApp(dataDir:folder,dev:true), db = app.db
        let s = CoreSync(app), phone = SyncID.newDevice(.ios), id = SyncID.newList()
        let local = SyncID.newList(), other = SyncID.newList(), date = "2026-12-01T10:00:00"
        try SyncTables.create(db)
        try SyncTables.setCtl(db,"device",SyncID.newDevice(.mac))
        try SyncTables.setCtl(db,"state","paused")
        // Stop at the normal recheck boundary, with no cloud destination.
        try SyncTables.setCtl(db,"recheck","ask")
        for (key,name) in [(id,"项目一"),(local,"同名")] {
            try db.run("INSERT INTO playlists(id,name,created_at,updated_at,active,pos) VALUES(?,?,?,?,0,1)",[key,name,date,date])
            try db.run("INSERT INTO collections(playlist_id,kind,note,note_updated_at,updated_at) VALUES(?,'project','本机笔记',?,?)",[key,date,date])
        }
        try db.run("INSERT INTO collection_reviews(playlist_id,generated_at,paper_ids,text,sources) VALUES(?,?,'[]','本机综述','[]')",[id,date])
        let changes = try s.store.receive([
            SyncRecord(SyncKey("list",id,"made"),t:1,d:phone,val:["created":1]),
            SyncRecord(SyncKey("list",id,"name"),t:1,d:phone,val:["name":"项目一"]),
            SyncRecord(SyncKey("list",id,"note"),t:2,d:phone,val:["text":"旧的手机笔记","at":2]),
            SyncRecord(SyncKey("list",id,"review"),t:2,d:phone,val:["text":"旧的手机综述","generated_at":2]),
            SyncRecord(SyncKey("list",other,"made"),t:1,d:phone,val:["created":1]),
            SyncRecord(SyncKey("list",other,"name"),t:1,d:phone,val:["name":"同名"])
        ])
        try s.joinSameLists()
        XCTAssertEqual(try db.val("SELECT id FROM playlists WHERE name='同名'") as? String,local)
        try s.resume()
        XCTAssertEqual(try SyncTables.ctl(db,"research_v1"),"1")
        XCTAssertEqual(try s.store.get(SyncKey("list",local,"kind"))?.val["v"]?.string,"project")
        try s.land(docs:changes.docs,lists:changes.lists,keys:changes.keys,CoreSync.Landing())
        XCTAssertEqual(try db.val("SELECT note FROM collections WHERE playlist_id=?",[id]) as? String,"本机笔记")
        XCTAssertEqual(try db.val("SELECT text FROM collection_reviews WHERE playlist_id=?",[id]) as? String,"本机综述")
        XCTAssertEqual(try s.store.get(SyncKey("list",id,"note"))?.val["text"]?.string,"本机笔记")
        XCTAssertEqual(try s.store.get(SyncKey("list",id,"review"))?.val["text"]?.string,"本机综述")
    }
}
