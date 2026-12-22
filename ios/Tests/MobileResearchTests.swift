// Real Mac database ⇄ iOS transaction adapter, disconnected from both real devices.
// Only UI scheduling, provider selection and the unrelated audio parser are stubbed.
import Foundation
import ReaderSync
@testable import ReaderCore

@MainActor enum MobileSyncController {
    static let shared = MobileSyncControllerProxy()
    struct MobileSyncControllerProxy {
        func scheduleLocalWrite() {}
        func recordFailure(_ error: Error) { fatalError("Journal failure: \(error)") }
    }
}
enum MobileIntelligence {
    static var offline: MobileSyncEngine?
    static var researchEngine: MobileSyncEngine? { MobileSyncLink.engine ?? offline }
    @MainActor static var fixture: MobileReaderCore?
    @MainActor static var holdFetch = false
    @MainActor static func kernel() async throws -> MobileReaderCore {
        while holdFetch { await Task.yield() }
        guard let fixture else { fatalError("No live kernel in fixture") }
        return fixture
    }
}
// The trim helper normally comes from MobileResearchView.swift.
extension String { var researchTrim: String { trimmingCharacters(in:.whitespacesAndNewlines) } }
enum ReaderDigest {
    static func sha256(_ text: String) -> String { String(PositionStore.key(text).dropFirst("position.".count)) }
}
enum MobileSyncText {
    struct Body {
        let draft = String(repeating:"a", count:16)
        let blocks = [SyncAnchor.Block("One")]
        func resolver() -> SyncAnchor { SyncAnchor(draft:draft,blocks:blocks,simplify:{$0}) }
    }
    static func body(_ id:String) -> Body? { Body() }
    static func local(_ id:String) async -> Body? { Body() }
    static func draft(_ id:String) -> String? { Body().draft }
    static func blocks(_ id:String) -> [SyncAnchor.Block]? { Body().blocks }
}

@main struct MobileResearchTests {
    @MainActor static func checkInbox(_ root: URL) async throws {
        let phone = try MobileSyncEngine(url:root.appendingPathComponent("inbox.sqlite3"))
        let reader = try MobileReaderCore(directory:root.appendingPathComponent("inbox"),development:true)
        guard FeedsCore(reader.app).fake else { fatalError("No live feed requests in tests") }
        MobileSyncLink.bind(phone,papers:[])
        MobileIntelligence.fixture = reader
        defer {
            MobileSyncLink.bind(nil,papers:[])
            MobileIntelligence.fixture = nil
        }
        let inbox = MobileResearchStore()
        let keyword = ResearchCatalog.source(kind:"keyword",value:"test",label:"测试")!
        let offline = ResearchCatalog.source(kind:"keyword",value:"offline",label:"断网")!
        try inbox.subscribe(keyword)
        try inbox.subscribe(offline)
        await inbox.recent()
        precondition(inbox.inboxUpdate == nil && inbox.data.candidates.isEmpty)

        MobileIntelligence.holdFetch = true
        let first = Task { await inbox.fetch([keyword]) }
        while !inbox.fetching { await Task.yield() }
        await inbox.fetch([offline])
        precondition(inbox.inboxUpdate?.sources.map(\.id) == [keyword.id])
        inbox.stopUpdating()
        MobileIntelligence.holdFetch = false
        await first.value
        precondition(!inbox.fetching && inbox.inboxUpdate?.remainingIDs == [keyword.id])
        precondition(inbox.data.candidates.isEmpty)

        await inbox.fetch([keyword,keyword,offline])
        precondition(inbox.inboxUpdate?.completed == 2 && inbox.inboxUpdate?.saved == [keyword.id])
        precondition(inbox.inboxUpdate?.failures.map(\.id) == [offline.id])
        precondition(inbox.inboxUpdate?.added == 1 && inbox.data.candidates.count == 1)
        let item = inbox.data.candidates[0]
        let renamed = ResearchCatalog.source(kind:"keyword",value:"test",label:"新名称")!
        try inbox.subscribe(renamed,editing:keyword)
        precondition(inbox.data.feeds.first { $0.id == keyword.id }?.payload["created"] == keyword.payload["created"])
        let synced = MobileResearchStore()
        try synced.load()
        precondition(synced.data.candidates.first?.id == item.id && synced.data.candidates.first?.decision == "new")
        inbox.choose(item,"wanted")
        await inbox.retryRemaining()
        precondition(inbox.inboxUpdate?.sources.map(\.id) == [offline.id])
        precondition(inbox.inboxUpdate?.added == 0 && inbox.inboxUpdate?.saved.isEmpty == true)
        await inbox.fetch([keyword])
        precondition(inbox.inboxUpdate?.added == 0 && inbox.inboxUpdate?.remainingIDs.isEmpty == true)
        precondition(inbox.data.candidates.count == 1 && inbox.data.candidates.first?.decision == "wanted")
        await inbox.fetch(inbox.data.feeds,abstractOnly:true)
        precondition(inbox.inboxUpdate?.abstractOnly == true && inbox.inboxUpdate?.remainingIDs.isEmpty == true)
        precondition(inbox.reports.first?.abstractOnly == true && inbox.reports.first?.details.isEmpty == true)
        precondition(inbox.data.candidates.count == 1 && inbox.data.candidates.first?.decision == "wanted")
        let afterRestart = MobileResearchStore()
        try afterRestart.load()
        precondition(afterRestart.data.candidates.first?.decision == "wanted")

        MobileIntelligence.holdFetch = true
        let stale = Task { await inbox.fetch([keyword]) }
        while !inbox.fetching { await Task.yield() }
        MobileSyncLink.bind(nil,papers:[])
        MobileIntelligence.holdFetch = false
        await stale.value
        precondition(!inbox.fetching && inbox.inboxUpdate == nil)
        print("PASS on-demand inbox · no auto fetch / single-flight / stop / partial / retry / retained decisions / switched library")
    }

    @MainActor static func checkScreening(_ root: URL) throws {
        let phone = try MobileSyncEngine(url:root.appendingPathComponent("screening.sqlite"))
        let store = MobileResearchStore(), experience = LibraryExperienceStore(url:root.appendingPathComponent("screening.json"))
        var libraryItem = LibraryPaper(id:"paper-1",title:"One paper",directory:root)
        libraryItem.doi = "10.5555/199"
        MobileSyncLink.bind(phone,papers:[libraryItem])
        defer { MobileSyncLink.bind(nil,papers:[]) }
        let source = ResearchCatalog.source(kind:"keyword",value:"screening",label:"A")!
        try store.subscribe(source)
        try phone.transaction { ledger, recorder in
            for i in 0..<2218 {
                let id = "fi_" + String(format:"%010x",i)
                let t = Int64(1_771_501_200_000) - Int64(i)*1000
                let v: SyncObject = ["created":source.payload["created"]!, "seen":.int(t),
                                    "title":.str("One paper \(i)"),"authors":"A", "doi":.str("10.5555/\(i)"),"journal":"Test"]
                let rec = try recorder.write(SyncKey("feeditem",id,"discovery."+source.id),v,at:t)!
                try ledger.land(rec)
            }
        }
        try store.load()
        let rows = InboxFilter().results(in:store.data)
        precondition(rows.count == 2218 && store.data.daily.values.reduce(0,+) == 2218)
        let item = rows[199], queue = InboxQueue(item,rows:rows)
        let next = queue.next(item.id,forward:true,in:store.data,filter:InboxFilter())!
        precondition(next == rows[200].id)
        store.resume(item.id)
        let beforeChoice = Date()
        try store.decide(item,"waiting",next:next)
        print("Single decision + cursor (ms)",Date().timeIntervalSince(beforeChoice) * 1000)
        try store.load()
        precondition(store.data.cursor == next && store.data.candidate(item.id)?.decision == "waiting")
        precondition(InboxFilter(folder:.waiting).results(in:store.data).count == 1)
        let restored = try store.undoInbox()
        precondition(restored == item.id && store.data.cursor == item.id && store.data.candidate(item.id)?.decision == "new")
        try store.annotate(store.data.candidate(item.id)!,note:"Method check")
        let rebound = MobileResearchStore()
        try rebound.load()
        precondition(rebound.data.candidate(item.id)?.note == "Method check")
        precondition(InboxFilter(folder:.history,search:"https://doi.org/10.5555/199").results(in:rebound.data).map(\.id) == [item.id])
        let library = InboxLibrary([libraryItem])
        precondition(library.match(item)?.id == libraryItem.id)
        var another = libraryItem
        another.id = "paper-2"
        precondition(InboxLibrary([libraryItem,another]).match(item) == nil)
        another.isLocal = true
        precondition(InboxLibrary([another]).match(item) == nil)
        let project = try experience.create(group:"", title:"Study", english:"")
        try store.update(project,base:ResearchItem(),changes:["kind":["v":"project"]])
        let batch = [store.data.candidate(item.id)!,store.data.candidate(next)!]
        try store.assign(batch,to:project,library:library,experience:experience)
        try store.assign(batch,to:project,library:library,experience:experience)
        try rebound.load()
        precondition(experience.collection(project.id)?.items == [libraryItem.id])
        precondition(rebound.data.candidates.filter { $0.projects.contains(project.id) }.count == 2)
        precondition(rebound.data.candidate(item.id)?.note == "Method check")
        try rebound.decide(rebound.data.candidate(item.id)!,"wanted")
        try store.load()
        do {
            try store.undoInbox()
            fatalError("A stale undo replaced another decision")
        } catch {}
        precondition(store.data.candidate(item.id)?.decision == "wanted")
        try store.unsubscribe(source)
        try rebound.load()
        precondition(rebound.data.feeds.isEmpty)
        precondition(rebound.data.candidates.count == 2218)
        precondition(rebound.data.candidate(item.id)?.decision == "wanted")
        precondition(rebound.data.candidate(next)?.decision == "archived")
        precondition(rebound.data.candidate(next)?.projects.contains(project.id) == true)
        print("PASS inbox · unsubscribe with retained history / 2218 papers / cursor / wait / undo / stale decision / note / duplicate DOI / project + candidate")
    }

    static func checkRules(_ root: URL) {
        let book = LibraryPaper(id:"B", title:"Book", year:"2020", directory:root, pdf:root.appendingPathComponent("a.pdf"),
                                type:"book", tags:["one","two"], methodTags:["M"], collections:["P","Q"])
        var chapter = book
        chapter.id = "C"; chapter.parentBookID = book.id; chapter.type = "chapter"
        chapter.tags = ["one"]; chapter.collections = ["P"]
        chapter.markdowns = [root.appendingPathComponent("bilingual.md")]
        var other = book
        other.id = "X"; other.pdf = nil; other.tags = ["two"]; other.methodTags = []
        let library = [book, chapter, other]
        for filters in [
            #"{"tags":["one","two"],"all":["tags"]}"#,
            #"{"tags":["one","two"],"methods":["M"],"years":[2020]}"#,
            #"{"projects":["P","Q"],"all":["projects"]}"#,
            #"{"flags":["pdf","no_bilingual"]}"#,
            #"{"flags":["bilingual"]}"#,
            #"{"flags":["bilingual","no_bilingual"]}"#,
            #"{"any":true,"tags":["one","two"],"all":["tags"],"flags":["pdf","bilingual"]}"#,
            #"{"any":true,"tags":["two"],"projects":["P","Q"],"all":["projects"]}"#,
            #"{"any":false,"tags":["two"],"methods":["M"]}"#,
            #"{"any":true,"methods":["N"],"years":[2018]}"#
        ] {
            var mac = PLFilters()
            mac.raw = PLJSONParser.parse(filters)!.object!
            let mobile = ResearchRule("{\"filters\":" + filters + "}")
            precondition(mobile.limitation == nil)
            for p in library {
                var desktop = PLPaper()
                desktop.id = p.id; desktop.tags = p.tags; desktop.methodTags = p.methodTags
                desktop.year = Int(p.year)!; desktop.projects = p.collections
                desktop.hasPdf = p.pdf != nil; desktop.hasBilingual = !p.markdowns.isEmpty
                precondition(mobile.matches(p) == PaperLib.matches(desktop, mac), filters + " " + p.id)
            }
        }
        let list = ReaderCollection(id:"L",group:"",title:"读书",english:"",items:["X","B"])
        var item = ResearchItem()
        item.attrs["rule"] = ["j":.str(#"{"filters":{"book":"B"}}"#)]
        var local = chapter
        local.id = "private"; local.isLocal = true
        precondition(item.papers(in:list,library:library + [local]).map(\.id) == ["X","B","C"])
        let scoped = ResearchRule(#"{"q":"Book","filters":{"any":true,"book":"B","tags":["two"],"flags":["bilingual"]}}"#)
        precondition(scoped.matches(book) && scoped.matches(chapter) && !scoped.matches(other))
        var unrelated = chapter; unrelated.title = "Other"
        precondition(!scoped.matches(unrelated))
        precondition(ResearchRule(#"{"filters":{"any":1,"tags":["two"]}}"#).limitation != nil)
        var lead = library[0]
        lead.collections = ["P"]
        let role = ResearchRule(#"{"filters":{"role":"primary","projects":["P"]}}"#)
        precondition(!role.matches(lead) && role.scopeNotice(in:[lead]) != nil)
        lead.projectRoles = ["P":"primary"]
        precondition(role.matches(lead) && role.scopeNotice(in:[lead]) == nil)
        lead.projectRoles = ["P":"other"]
        precondition(!role.matches(lead))
        var offline = book
        offline.hasOfflineManuscript = true
        let auto = ReaderCollection(id:"auto",group:"",title:"Automatic",english:"",items:[])
        item.attrs["rule"] = ["j":.str(#"{"filters":{"flags":["bilingual"]}}"#)]
        precondition(item.papers(in:auto,library:[offline,chapter,other]).map(\.id) == [book.id,chapter.id])
        item.attrs["rule"] = ["j":.str(#"{"filters":{"flags":["no_bilingual"]}}"#)]
        precondition(item.papers(in:auto,library:[offline,chapter,other]).map(\.id) == [other.id])
        precondition(item.papers(in:auto,library:library).map(\.id) == [book.id,other.id])
        for bad in [#"{"filters":{"role":"primary","projects":["P","Q"]}}"#,
                    #"{"filters":{"flags":["notes","pdf"]}}"#, #"{"filters":{"future":["x"]}}"#, "{"] {
            item.attrs["rule"] = ["j":.str(bad)]
            precondition(item.selectionRule.limitation != nil)
            precondition(item.papers(in:list,library:library).map(\.id) == list.items)
        }
        precondition(!ResearchRule(#"{"filters":{},"q":""}"#).active)
        print("PASS Mac/iOS filter parity · ALL / ANY, years, projects, PDF, bilingual, books, unsupported conditions")
    }

    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer {
            MobileSyncLink.bind(nil,papers:[])
            try? FileManager.default.removeItem(at:root)
        }
        checkRules(root)
        try await checkInbox(root)
        try checkScreening(root)
        let phone = try MobileSyncEngine(url:root.appendingPathComponent("phone.sqlite3"))
        let mac = try CoreApp(dataDir:root,dev:true), db = mac.db
        try SyncTables.create(db)
        try SyncTables.setCtl(db,"state","on")
        try SyncTables.setCtl(db,"device",SyncID.newDevice(.mac))
        let s = CoreSync(mac)
        let id = SyncID.newList(), now = "2026-12-01T10:00:00", p = LibraryPaper(id:"A-1",title:"Paper",directory:root)
        MobileSyncLink.bind(phone,papers:[p])
        let experience = LibraryExperienceStore(url:root.appendingPathComponent("reader.json"))
        let model = MobileResearchStore()
        let list = ReaderCollection(id:id,group:"",title:"项目一",english:"",items:[p.id])
        try db.run("INSERT INTO playlists(id,name,created_at,updated_at,active,pos) VALUES(?,?,?,?,0,1)",[id,list.name,now,now])
        try db.run("INSERT INTO collections(playlist_id,kind,note,note_updated_at,updated_at) VALUES(?,'project','研究笔记',?,?)",[id,now,now])
        let writer = try s.recorder()
        try writer.adopt(SyncKey("list",id,"made"),["created":1],t:1)
        try writer.adopt(SyncKey("list",id,"name"),MobileSyncReadingLog.name(list),t:1)
        try writer.adopt(.member(id,SyncID.paper(p.id),"in"),["on":1,"added":1],t:1)
        try s.seedResearch(writer)
        try SyncTables.addTriggers(db)
        func toMac() throws {
            let records = try phone.transaction { store,_ in try store.own(after:nil,limit:100).map(\.record) }
            let changes = try s.store.receive(records)
            try s.land(docs:changes.docs,lists:changes.lists,keys:changes.keys,CoreSync.Landing())
        }
        @MainActor func toPhone() async throws {
            let records = try s.store.own(after:nil,limit:100).map(\.record)
            _ = try phone.transaction { store,_ in try store.receive(records) }
            try await MobileSyncReading.apply(phone,experience:experience)
            try phone.land(phone.pending().map(\.record))
            try model.load()
        }
        try await toPhone()
        precondition(experience.collection(id)?.items == [p.id])
        let old = model.item(id)
        precondition(old.kind == .project && old.own == "研究笔记")
        try model.update(list,base:old,changes:["attr.status":["j":"\"writing\""]])
        try model.addEntry(list,text:"第一稿",date:Date())
        try model.column(list,name:"方法",question:"研究方法？")
        let col = model.item(id).columns[0]
        let cell = try ResearchCatalog.checkedCell(#"{"value":"OLS","page":999,"quote":"made up"}"#,source:"OLS only")
        try model.edit(list) { try $0.saveCell(list,col:col,id:p.id,json:cell) }
        let feed = ResearchCatalog.source(kind:"keyword",value:"test",label:"测试")!
        try model.subscribe(feed)
        let candidate = ResearchCandidate(id:"fi_1234567890",value:["title":"title","sources":.arr([.str(feed.id)])])
        model.choose(candidate,"wanted")
        precondition(model.data.candidates.first?.decision == "wanted")
        try toMac()
        let project = CoreCollections.project(try db.val("SELECT attrs FROM collections") as? String)
        precondition(project.status == "writing" && project.log.first?.text == "第一稿")
        let cols = try CollectionReview(mac).columns(id)
        precondition(cols.first?.cells.first?.1.get("value").string == "OLS")
        let state = try db.val("SELECT state FROM feed_items") as? String
        precondition(state == "wanted")
        let label = try db.val("SELECT label FROM feed_sources") as? String
        precondition(label == "测试")
        try db.run("UPDATE collections SET note='电脑写入' WHERE playlist_id=?",[id])
        try db.run("UPDATE feed_items SET state='later',state_at=?",[now])
        try db.run("DELETE FROM collection_columns WHERE playlist_id=?",[id])
        _ = try s.processDirty(flush:false)
        try await toPhone()
        precondition(model.item(id).columns.isEmpty)
        precondition(model.item(id).own == "电脑写入")
        precondition(model.data.candidates.first?.decision == "later")
        do {
            try model.update(list,base:old,changes:["note":["text":"过时版本"]])
            fatalError("A stale editor overwrote the Mac note")
        } catch is ReaderError {}
        let oldLocal = ReaderCollection(id:SyncID.newList(),group:"",title:"旧清单",english:"",items:[])
        try model.update(oldLocal,base:ResearchItem(),changes:["kind":["v":"topic"]])
        try toMac()
        let name = try db.val("SELECT name FROM playlists WHERE id=?",[oldLocal.id]) as? String
        precondition(name == oldLocal.name)
        try model.column(list,name:"方法",question:"研究方法？")
        precondition(model.item(id).columns.first?.cells.isEmpty == true)
        guard JobsLLM.fake(mac), FeedsCore(mac).fake else { fatalError("Only fixture engines are allowed in this test") }
        let journal = ResearchCatalog.source(kind:"journal",value:"Journal of Fixtures",label:"Fixture")!
        _ = try ResearchCatalog.fetch(journal,using:mac)
        let incoming = try ResearchCatalog.cached(mac)
        let article = incoming.first { $0.doi == "10.5555/fix.1" }!
        let pdf = try ResearchCatalog.retrieve(article.id, using:mac)
        precondition(pdf.name.hasSuffix(".pdf") && !pdf.name.contains("/") && pdf.pdf.starts(with:Data("%PDF".utf8)))
        do { _ = try ResearchCatalog.retrieve(candidate.id, using:mac); fatalError("Untrusted remote item had no local OA URL") } catch {}
        let excerpt = ResearchCatalog.Excerpt(id:p.id,title:p.title,byline:"Tester 2026",text:"This is a synthetic passage used for a fixture.")
        let base = model.item(id)
        let generated = try ResearchCatalog.review(mac,excerpts:[excerpt],note:base.note,previous:nil,length:"short",focus:"")
        try model.update(list,base:base,changes:["review":generated.review,"note":["text":.str(generated.note),"at":.int(MobileSyncReadingLog.time())]])
        try toMac()
        let review = try CollectionReview(mac).stored(id)
        precondition(review?.papers == [p.id] && review?.sources.first?.paper == p.id && model.item(id).own == "电脑写入")
        let local = try MobileSyncEngine(url:root.appendingPathComponent("not-connected.sqlite3"))
        MobileSyncLink.bind(nil,papers:[])
        MobileIntelligence.offline = local
        let personal = LibraryExperienceStore(url:root.appendingPathComponent("local.json"))
        let keep = try personal.create(group:"",title:"离线项目",english:"")
        let drop = try personal.create(group:"",title:"离线主题",english:"")
        try model.update(keep,base:ResearchItem(),changes:["kind":["v":"project"]])
        try model.update(drop,base:ResearchItem(),changes:["kind":["v":"topic"]])
        try personal.rename(keep.id,group:"",title:"更名",english:"")
        personal.delete(drop.id)
        MobileIntelligence.offline = nil
        MobileSyncLink.bind(local,papers:[p])
        try await MobileSyncReading.seed(local,experience:personal)
        let visible = try local.transaction { store,_ in try SyncMerge.lists(in:SyncView(store)) }
        precondition(visible.count == 1 && visible[0].id == keep.id && visible[0].field("name")?["name"]?.string == "更名")
        precondition(visible[0].field("kind")?["v"]?.string == "project")
        let papers = root.appendingPathComponent("papers",isDirectory:true)
        let folder = papers.appendingPathComponent("Source",isDirectory:true)
        let cache = root.appendingPathComponent("Offline")
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        let draft = folder.appendingPathComponent("bilingual.1.md")
        try Data("Original fixture".utf8).write(to:draft)
        var source = LibraryPaper(id:"Source",title:"Source",directory:folder,markdowns:[draft])
        let loaded = await ResearchManuscript.excerpt(source,library:papers,cache:cache,limit:8)
        precondition(loaded?.text == "Original")
        let outside = root.appendingPathComponent("outside.md")
        try Data("Private".utf8).write(to:outside)
        let link = folder.appendingPathComponent("bilingual.9.md")
        try FileManager.default.createSymbolicLink(at:link,withDestinationURL:outside)
        source.markdowns = [link]
        let rejected = await ResearchManuscript.excerpt(source,library:papers,cache:cache,limit:100)
        precondition(rejected == nil)
        source.markdowns = [draft]
        source.isLocal = true
        let localOnly = await ResearchManuscript.excerpt(source,library:papers,cache:cache,limit:100)
        precondition(localOnly == nil)
        print("PASS bounded manuscript reading · escaped links and local imports excluded")
        print("PASS offline rename and removal before pairing")
        print("PASS synthetic subscriptions · PDF retrieval · generated review source IDs · retained personal notes")
        print("PASS research · Mac → iPhone → Mac → iPhone · membership / project / logs / columns / feeds / conflict / legacy list")
    }
}
