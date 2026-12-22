import Foundation
import XCTest
import ReaderSync
@testable import ReaderCore

final class InboxRefreshTests: XCTestCase {
    private let fixed = ISO8601DateFormatter().date(from:"2026-12-21T05:30:00Z")!
    private let ids = "0032-2687,1573-0891"
    private func fixture(live: Bool = false, _ body: (FeedsCore, [String:Any]) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ReaderRefresh-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let feeds = FeedsCore(try CoreApp(dataDir:root,dev:true))
        if !live { feeds.core.fakeEngines.insert("deepseek") }
        guard live != feeds.fake else { throw XCTSkip("Unexpected fixture configuration") }
        let source = try feeds.addSource(.obj([("kind",.str("journal")),("value",.str(ids)),("label",.str("Policy Sciences"))]))
        try body(feeds,source)
    }
    private func page(_ doi: String = "", abstract: String = "", total: Int? = nil) -> FeedsCore.Outcome {
        let rows:[[String:Any]] = doi.isEmpty ? [] : [["DOI":doi,"title":["Policy in practice"],"abstract":abstract]]
        let json:[String:Any] = ["status":"ok","message":["total-results":total ?? rows.count,"items":rows] as [String:Any]]
        return .ok(200,try! JSONSerialization.data(withJSONObject:json))
    }
    func testPartialAndExplicitReplaySurviveLaterUnrelatedReportAndReopen() throws {
        try fixture { feeds,source in
            let sid = try XCTUnwrap(source.str("id"))
            var calls = [String]()
            let interrupted = JournalFetch(request: { url in
                calls.append(url)
                if calls.count == 6 { return self.page(total:1) }
                return self.page("10.1234/ONE")
            })
            let first = try feeds.runRefresh([source],cutoff:fixed,client:interrupted)
            XCTAssertEqual(first.failed,1)
            XCTAssertEqual(first.pending,[sid])
            XCTAssertEqual(first.details[0].probes.map(\.status),Array(repeating:"complete",count:5)+["failed"])
            XCTAssertEqual(first.details[0].probes.last?.received,0)
            XCTAssertEqual(first.details[0].probes.last?.total,1)
            XCTAssertNil(try feeds.db.val("SELECT 1 FROM feed_items"))
            XCTAssertNil(try feeds.db.val("SELECT value FROM meta WHERE key=?",["feeds:covered:"+sid]))
            let second = try feeds.addSource(.obj([("kind",.str("journal")),("value",.str("0032-2687"))]))
            _ = try feeds.runRefresh([second],cutoff:fixed,client:JournalFetch(request:{ _ in self.page() }))
            let reopened = FeedsCore(try CoreApp(dataDir:feeds.app.dataDir,dev:true))
            let replay = try reopened.runRefresh([source,second],retry:true,run:first.id,
                                                 cutoff:fixed.addingTimeInterval(5*86400),client:JournalFetch(request:{ url in
                calls.append(url)
                return self.page("10.1234/one",abstract:"A complete abstract.")
            }))
            XCTAssertEqual(calls.count,7)
            XCTAssertEqual(calls[5],calls[6])
            XCTAssertEqual(replay.retryOf,first.id)
            XCTAssertEqual(replay.cutoff,first.cutoff)
            XCTAssertEqual(replay.completed,1)
            XCTAssertEqual(replay.added,1)
            XCTAssertEqual(replay.filled,0)
            XCTAssertEqual(replay.details[0].probes.filter(\.reused).count,5)
            XCTAssertEqual(try reopened.db.val("SELECT count(*) FROM inbox_refresh_hits") as? Int64,6)
            XCTAssertEqual(try reopened.db.val("SELECT count(*) FROM inbox_events WHERE field LIKE 'hit.%'") as? Int64,1)
            XCTAssertEqual(try reopened.db.val("SELECT count(*) FROM inbox_refresh_stage") as? Int64,0)
            XCTAssertEqual(try reopened.db.val("SELECT abstract FROM feed_items") as? String,"A complete abstract.")
            XCTAssertEqual(try reopened.db.val("SELECT value FROM meta WHERE key=?",["feeds:covered:"+sid]) as? String,"2026-12-21")
            let reports = try reopened.reports()
            XCTAssertEqual(reports.count,3)
            XCTAssertEqual(reports.last?.failed,1)
            XCTAssertEqual(try reopened.reports(limit:1,offset:2).first?.id,first.id)
            XCTAssertThrowsError(try reopened.runRefresh([source],retry:true,run:first.id,client:interrupted))
            XCTAssertEqual(calls.count,7)
        }
    }

    func testCancelBetweenAxesPreservesProofAndAllZeroResume() throws {
        try fixture { feeds,source in
            var requests = 0
            let client = JournalFetch(request:{ _ in requests += 1;return self.page() })
            let partial = try feeds.runRefresh([source],cutoff:fixed,cancelled:{requests==2},client:client)
            XCTAssertTrue(partial.stopped)
            XCTAssertEqual(partial.failed,0)
            XCTAssertEqual(partial.pending.count,1)
            XCTAssertEqual(requests,2)
            XCTAssertNil(try feeds.db.val("SELECT last_fetch_at FROM feed_sources"))
            let zero = try feeds.runRefresh([source],retry:true,run:partial.id,client:client)
            XCTAssertEqual(requests,6)
            XCTAssertEqual(zero.added,0)
            XCTAssertEqual(zero.completed,1)
            XCTAssertTrue(zero.details[0].probes.allSatisfy{$0.total==0 && $0.received==0 && $0.pages==1})
            XCTAssertEqual(try feeds.db.val("SELECT value FROM meta WHERE key='feeds:last_refresh'") as? String,partial.cutoff)
            XCTAssertNotNil(try feeds.db.val("SELECT last_fetch_at FROM feed_sources"))
        }
    }

    func testTransactionRollbackOnHitFailureDoesNotAdvance() throws {
        try fixture { feeds,source in
            let client = JournalFetch(request:{ _ in self.page("10.1234/one") })
            try feeds.setupRefresh()
            try feeds.db.run("CREATE TRIGGER simulate_full_disk BEFORE INSERT ON inbox_refresh_hits BEGIN SELECT RAISE(ABORT,'no disk'); END")
            let first = try feeds.runRefresh([source],cutoff:fixed,client:client)
            XCTAssertEqual(first.failed,1)
            XCTAssertEqual(first.added,0)
            XCTAssertNil(try feeds.db.val("SELECT 1 FROM feed_items"))
            XCTAssertNil(try feeds.db.val("SELECT 1 FROM inbox_events"))
            XCTAssertNil(try feeds.db.val("SELECT 1 FROM meta WHERE key LIKE 'feeds:covered:%'"))
            try feeds.db.run("DROP TRIGGER simulate_full_disk")
            let retry = try feeds.runRefresh([source],retry:true,run:first.id,client:JournalFetch(request:{ _ in
                XCTFail("network repeated despite complete downloaded axes");return self.page()
            }))
            XCTAssertEqual(retry.added,1)
            XCTAssertEqual(retry.completed,1)
        }
    }

    func testBackfillDoesNotCountAsNewOrChangeDecision() throws {
        try fixture { feeds,source in
            let fresh = JournalFetch(request:{ _ in self.page("10.1234/one") })
            let full = JournalFetch(request:{ _ in self.page("10.1234/one",abstract:"New metadata.") })
            let first = try feeds.runRefresh([source],cutoff:fixed,client:fresh)
            XCTAssertEqual(first.added,1)
            try feeds.db.run("UPDATE feed_items SET state='wanted', state_at='choice'")
            let second = try feeds.runRefresh([source],cutoff:fixed,client:full)
            XCTAssertEqual(second.added,0)
            XCTAssertEqual(second.filled,1)
            let replay = try feeds.runRefresh([source],cutoff:fixed,client:full)
            XCTAssertEqual(replay.added,0)
            XCTAssertEqual(replay.filled,0)
            XCTAssertEqual(try feeds.db.val("SELECT state FROM feed_items") as? String,"wanted")
            XCTAssertEqual(try feeds.db.val("SELECT state_at FROM feed_items") as? String,"choice")
            XCTAssertEqual(try feeds.db.val("SELECT count(*) FROM inbox_events WHERE field LIKE 'hit.%'") as? Int64,3)
        }
    }

    func testPhoneCancellationReopenAndResubscribe() throws {
        try fixture { feeds,_ in
            let source = try XCTUnwrap(ResearchCatalog.source(kind:"journal",value:ids,label:"Policy Sciences"))
            let stopped = try ResearchCatalog.refreshInbox([source],using:feeds.app,cancelled:{true})
            XCTAssertTrue(stopped.stopped)
            let recreated = try XCTUnwrap(ResearchCatalog.Feed(id:source.id,payload:
                ["value":.str(source.value),"kind":"journal","created":.int(source.created+12000)]))
            XCTAssertThrowsError(try ResearchCatalog.refreshInbox([recreated],using:feeds.app,retry:true,run:stopped.id))
            let retry = try ResearchCatalog.refreshInbox([source],using:feeds.app,retry:true,run:stopped.id)
            XCTAssertEqual(retry.completed,1)
            let hit = try XCTUnwrap(ResearchCatalog.cached(feeds.app).first)
            XCTAssertEqual(hit.matches[source.id],source.created)
            XCTAssertEqual(try ResearchCatalog.inboxReports(using:feeds.app).map(\.id),[retry.id,stopped.id])
        }
    }


    private func single(_ doi:String = "10.1234/held", title:String="Original title", abstract:String?=nil) -> Data {
        let message:[String:Any] = ["DOI":doi,"title":[title],"type":"journal-article","abstract":abstract ?? "This synthetic abstract is long enough for testing historical metadata recovery."]
        let result:[String:Any] = ["message-type":"work","status":"ok","message":message]
        return try! JSONSerialization.data(withJSONObject:result)
    }
    func testBackfillRequiresDOIAndOriginalTitleAndCompleteAbstract() throws {
        for bad in [single("10.1234/another"),single(title:"A different title"),
                    single(abstract:"An incomplete abstract that ends with an ellipsis..."),
                    single(abstract:"No abstract available for this article in this journal.")] {
            XCTAssertNil(JournalFetch.verifiedAbstract(bad,doi:"10.1234/held",title:"Original title"))
        }
        XCTAssertNotNil(JournalFetch.verifiedAbstract(single(),doi:"10.1234/held",title:"Original title"))
    }
    func testOldWaitingArticleIsOnlyBackfilledOnceForItsSource() throws {
        try fixture { feeds,source in
            let sid=try XCTUnwrap(source.str("id"))
            let item=FeedsCore.Item(doi:"10.1234/held",title:"Original title")
            let key=FeedsCore.itemID(item)
            _ = try feeds.merge([item],source:sid,seen:"2023-01-11T07:30:00Z")
            try feeds.db.run("UPDATE feed_items SET state='waiting' WHERE id=?",[key])
            var singles=0
            let client=JournalFetch(request:{ url in
                if url.contains("/journals/") {return self.page()}
                XCTAssertEqual(url,"https://api.crossref.org/works/10.1234%2Fheld")
                singles+=1
                return .ok(200,self.single())
            })
            let other=try feeds.addSource(.obj([("kind",.str("journal")),("value",.str("0032-2687"))]))
            _ = try feeds.runRefresh([other],cutoff:fixed,client:client)
            XCTAssertEqual(singles,0)
            let report=try feeds.runRefresh([source],cutoff:fixed,client:client)
            XCTAssertEqual(report.waitingChecked,1)
            XCTAssertEqual(report.filled,1)
            XCTAssertEqual(report.added,0)
            XCTAssertEqual(singles,1)
            let result=try feeds.items(state:"new",source:"",since:"",q:"",limit:20,offset:0)
            XCTAssertEqual(result["total"] as? Int,1)
            XCTAssertTrue((try feeds.db.val("SELECT abstract FROM feed_items WHERE id=?",[key]) as? String ?? "").contains("synthetic"))
            XCTAssertEqual(try feeds.db.val("SELECT first_seen FROM feed_items WHERE id=?",[key]) as? String,"2023-01-11T07:30:00Z")
            _ = try feeds.runRefresh([source],cutoff:fixed,client:client)
            XCTAssertEqual(singles,1)
        }
    }
    func testMobileArchivedBackfillIsScopedToTheOriginalChoice() throws {
        try fixture { feeds,source in
            let db=feeds.db
            try SyncTables.create(db)
            try SyncTables.setCtl(db,"state","on")
            try SyncTables.setCtl(db,"device",SyncID.newDevice(.ios))
            let engine=CoreSync(feeds.app),recorder=try engine.recorder()
            let doi="10.1234/held"
            let itemID=FeedsCore.itemID(.init(doi:doi))
            let at=SyncTime.now()
            let article=ResearchCatalog.Candidate(id:itemID,value:["doi":.str(doi),"title":"Original title","state":"waiting","at":.int(at)],seen:at)
            var hits=0
            let client=JournalFetch(request:{ url in
                if url.contains("/journals/") {return self.page()}
                hits+=1;return .ok(200,self.single())
            })
            _ = try feeds.runRefresh([source],cutoff:fixed,waiting:[article],includeArchived:false,client:client)
            XCTAssertEqual(hits,0)
            let report=try feeds.runRefresh([source],cutoff:fixed,waiting:[article],includeArchived:true,client:client)
            XCTAssertEqual(hits,1)
            XCTAssertEqual(report.filled,1)
            XCTAssertEqual(report.added,0)
            let records=try ResearchCatalog.cached(feeds.app)
            try ResearchCatalog.publish(records,sourceIDs:[],store:engine.store,recorder:recorder)
            XCTAssertTrue(try engine.store.items(c:"feeditem",k:itemID).isEmpty)
            let state=try XCTUnwrap(recorder.write(SyncKey("feeditem",itemID,"state"),article.value,at:at))
            try engine.store.land(state)
            try ResearchCatalog.publish(records,sourceIDs:[],store:engine.store,recorder:recorder)
            let projected=try XCTUnwrap(ResearchCatalog.candidates(engine.store,feeds:[],cached:[]).first)
            XCTAssertTrue(projected.abstract.contains("synthetic"))
            XCTAssertEqual(projected.value["state"]?.string,"new")
            XCTAssertEqual(projected.extra,"filled")
        }
    }

    private func openAlexPage(_ articles: [(String,String)]) -> FeedsCore.Outcome {
        let text = String(repeating:"We examine how published records change over time using a series of independently archived observations. ", count:3)
        var index = [String:[Int]]()
        for (i,word) in text.split(separator:" ").enumerated() { index[String(word),default:[]].append(i) }
        let rows:[[String:Any]] = articles.reversed().map { ["doi":"https://doi.org/"+$0.0,"title":$0.1,"type":"article","abstract_inverted_index":index] }
        return .ok(200,try! JSONSerialization.data(withJSONObject:["results":rows,"meta":["count":rows.count]]))
    }

    func testRefreshAutomaticallyCompletesNewHitAndScopesExistingDecisions() throws {
        try fixture { feeds,source in
            let sid = try XCTUnwrap(source.str("id"))
            _ = try feeds.merge([.init(doi:"10.1234/wanted",title:"Already selected")],source:sid,seen:"2023-01-01")
            try feeds.db.run("UPDATE feed_items SET state='wanted',state_at='choice'")
            _ = try feeds.merge([.init(doi:"10.1234/other",title:"Unrelated journal")],source:"other",seen:"2023-02-01")
            var batches = 0
            let client = JournalFetch(request:{ url in
                if url.contains("/journals/") { return self.page("10.1234/new") }
                XCTAssertTrue(url.hasPrefix("https://api.openalex.org/works?filter=doi:"))
                XCTAssertFalse(url.contains("other"))
                XCTAssertFalse(url.contains("selected"))
                batches += 1
                return self.openAlexPage([("10.1234/new","Policy in practice"),("10.1234/wanted","Already selected")])
            })
            let report = try feeds.runRefresh([source],client:client)
            XCTAssertEqual(report.added,1)
            XCTAssertEqual(report.waitingChecked,2)
            XCTAssertEqual(report.filled,2)
            XCTAssertEqual(try feeds.db.val("SELECT count(*) FROM feed_items WHERE state_at='choice' AND state='wanted' AND length(abstract)>0") as? Int64,1)
            XCTAssertEqual(try feeds.db.val("SELECT count(*) FROM feed_items WHERE coalesce(abstract,'')=''") as? Int64,1)
            let second = try feeds.runRefresh([source],client:client)
            XCTAssertEqual(second.filled,0)
            XCTAssertEqual(batches,1)
        }
    }

    func testStandaloneHandlesNoSubscriptionCooldownAndRotationWithoutCoverage() throws {
        try fixture { feeds,_ in
            for n in 0..<28 {
                _ = try feeds.merge([.init(doi:"10.1234/archive\(n)",title:"Article \(n)")],source:"old",seen:"2024-01-01")
            }
            try feeds.db.run("UPDATE feed_items SET state='archived',sources='[]'")
            let one = try XCTUnwrap(feeds.db.val("SELECT id FROM feed_items LIMIT 1") as? String)
            try feeds.db.run("INSERT INTO inbox_flags VALUES(?,'unavailable')",[one])
            var queries = [String](), batches = 0
            let client = JournalFetch(request:{ url in
                if url.contains("openalex") {batches += 1;return self.openAlexPage([])}
                queries.append(url)
                return .ok(404,Data())
            })
            let first = try feeds.runRefresh([],includeArchived:true,abstractOnly:true,client:client)
            XCTAssertEqual(first.waitingChecked,27)
            XCTAssertTrue(first.details.isEmpty)
            XCTAssertEqual(batches,2)
            XCTAssertEqual(queries.count,12)
            let next = try feeds.runRefresh([],includeArchived:true,abstractOnly:true,client:client)
            XCTAssertEqual(next.waitingChecked,0)
            XCTAssertEqual(batches,2)
            try feeds.db.run("UPDATE meta SET value='0' WHERE key LIKE 'feeds:abstract:%'")
            _ = try feeds.runRefresh([],includeArchived:true,abstractOnly:true,client:client)
            XCTAssertEqual(Set(queries).count,24)
            XCTAssertNil(try feeds.db.val("SELECT 1 FROM meta WHERE key LIKE 'feeds:covered:%' OR key='feeds:last_refresh'"))
            XCTAssertEqual(try feeds.db.val("SELECT count(*) FROM feed_items WHERE state='archived'") as? Int64,28)
        }
    }

    func testLimitsDoNotAdvanceUnqueriedAttemptsAndStandalonePreservesRetry() throws {
        try fixture { feeds,source in
            let sid = try XCTUnwrap(source.str("id"))
            _ = try feeds.merge([.init(doi:"10.1234/held",title:"Original title")],source:sid,seen:"2024-01-03")
            let failed = try feeds.runRefresh([source],client:JournalFetch(request:{ _ in .ok(403,Data()) }))
            XCTAssertEqual(failed.failed,1)
            let blocked = try feeds.runRefresh([source],abstractOnly:true,client:JournalFetch(request:{ _ in .ok(429,Data()) }))
            XCTAssertNotNil(blocked.waitingIssue)
            XCTAssertEqual(blocked.waitingChecked,0)
            XCTAssertTrue(try feeds.abstractAttempts().isEmpty)
            let retry = try feeds.runRefresh([source],retry:true,client:JournalFetch(request:{ _ in self.page() }))
            XCTAssertEqual(retry.retryOf,failed.id)
            XCTAssertEqual(retry.completed,1)
            let recovered = try feeds.runRefresh([source],abstractOnly:true,client:JournalFetch(request:{ url in
                if url.contains("openalex") {return .ok(429,Data())}
                return .ok(200,self.single())
            }))
            XCTAssertEqual(recovered.filled,1)
            XCTAssertEqual(recovered.added,0)
        }
    }

    func testStopBetweenBatchesLeavesVerifiedResultsAndResumesUnattempted() throws {
        try fixture { feeds,source in
            let sid=try XCTUnwrap(source.str("id"))
            let works=(0..<25).map { ("10.1234/test\($0)","Study \($0)") }
            _ = try feeds.merge(works.map { FeedsCore.Item(doi:$0.0,title:$0.1) },source:sid,seen:"2024-01-01")
            var n=0
            let client = JournalFetch(request:{ url in
                n += 1
                let list = url.removingPercentEncoding!.components(separatedBy:"doi:")[1].components(separatedBy:"&")[0].components(separatedBy:"|")
                if n==2 {feeds.stop()}
                return self.openAlexPage(works.filter {list.contains($0.0)})
            })
            let stopped = try feeds.runRefresh([source],abstractOnly:true,client:client)
            XCTAssertTrue(stopped.stopped)
            XCTAssertEqual(stopped.filled,24)
            let resumed = try feeds.runRefresh([source],abstractOnly:true,client:client)
            XCTAssertEqual(resumed.filled,1)
            XCTAssertEqual(n,3)
            XCTAssertEqual(try feeds.db.val("SELECT count(*) FROM inbox_events WHERE json_extract(payload,'$.kind')='backfill'") as? Int64,25)
        }
    }

    func testStandaloneNeverReplacesConcurrentAbstractOrStaleSubscription() throws {
        try fixture { feeds,source in
            let sid=try XCTUnwrap(source.str("id"))
            _ = try feeds.merge([.init(doi:"10.1234/a",title:"Alpha"),.init(doi:"10.1234/b",title:"Beta")],source:sid,seen:"2024-01-01")
            let client=JournalFetch(request:{ _ in
                _ = try! feeds.db.run("UPDATE feed_items SET abstract='Verified by other device' WHERE title='Alpha'")
                _ = try! feeds.db.run("UPDATE feed_sources SET created_at='2000-01-01T00:00:00Z'")
                return self.openAlexPage([("10.1234/a","Alpha"),("10.1234/b","Beta")])
            })
            let report=try feeds.runRefresh([source],abstractOnly:true,client:client)
            XCTAssertEqual(report.filled,0)
            XCTAssertEqual(try feeds.db.val("SELECT abstract FROM feed_items WHERE title='Alpha'") as? String,"Verified by other device")
            XCTAssertTrue(try feeds.abstractAttempts().isEmpty)
        }
    }

    func testPublisherFallbackUsesVerifiedPIIAndOnlyRequestsAbstract() throws {
        try fixture { feeds,source in
            let doi="10.1016/j.example.2026.012345"
            let sid=try XCTUnwrap(source.str("id"))
            _ = try feeds.merge([.init(doi:doi,title:"Example study")],source:sid,seen:"2024-01-01")
            let resource="https://linkinghub.elsevier.com/retrieve/pii/S1234567X2600360X"
            func metadata(_ link:String) -> Data {
                let work:[String:Any]=["DOI":doi,"type":"journal-article","title":["Example study"],"resource":["primary":["URL":link]]]
                let envelope:[String:Any]=["message":work,"message-type":"work","status":"ok"]
                return try! JSONSerialization.data(withJSONObject:envelope)
            }
            XCTAssertNil(JournalFetch.scienceDirectAbstractPage(metadata(resource),doi:"10.1016/different"))
            XCTAssertNil(JournalFetch.scienceDirectAbstractPage(metadata(resource+".pdf"),doi:doi))
            XCTAssertNil(JournalFetch.scienceDirectAbstractPage(metadata(resource.replacingOccurrences(of:"elsevier.com",with:"example.com")),doi:doi))
            let text="We evaluated the findings using three independently collected data sets."
            let html="<meta name='citation_doi' content='\(doi)'><meta name='citation_title' content='Example study'><meta name='citation_abstract' content='\(text)'>"
            let client=JournalFetch(request:{ url in
                if url.contains("openalex") {return self.openAlexPage([])}
                if url.contains("crossref") {return .ok(200,metadata(resource))}
                XCTAssertEqual(url,"https://www.sciencedirect.com/science/article/abs/pii/S1234567X2600360X")
                return .ok(200,Data(html.utf8))
            })
            let report=try feeds.runRefresh([source],abstractOnly:true,client:client)
            XCTAssertEqual(report.filled,1)
            XCTAssertEqual(try feeds.db.val("SELECT abstract FROM feed_items") as? String,text)
        }
    }

    func testLivePolicySciencesReplay() throws {
        guard ProcessInfo.processInfo.environment["READER_INBOX_E2E"] == "1" else { throw XCTSkip("Explicit public metadata smoke test") }
        try fixture(live:true) { feeds,source in
            func liveRun() throws -> InboxRefreshReport {
                var receipt = try feeds.runRefresh([source],cutoff:fixed)
                for seconds in [35,70,105] where receipt.failed > 0 && receipt.details.first?.errorCode == 429 {
                    print("LIVE Crossref rate limited, verified",receipt.details[0].probes.filter {$0.status == "complete"}.count,
                          "waiting",seconds,"seconds before replaying gaps")
                    Thread.sleep(forTimeInterval:Double(seconds))
                    let old = receipt
                    receipt = try feeds.runRefresh([source],retry:true,run:old.id,cutoff:fixed)
                    XCTAssertEqual(receipt.cutoff,old.cutoff)
                    XCTAssertEqual(receipt.retryOf,old.id)
                }
                return receipt
            }
            let first = try liveRun()
            guard first.completed == 1 else { return XCTFail("Live Crossref first pass: \(first.reason ?? "unknown")") }
            let ids1 = try feeds.db.all("SELECT id FROM feed_items ORDER BY id").compactMap { $0.str("id") }
            XCTAssertFalse(ids1.isEmpty)
            XCTAssertEqual(first.added,ids1.count)
            XCTAssertEqual(first.details[0].probes.count,6)
            XCTAssertTrue(first.details[0].probes.allSatisfy {$0.total == $0.received && $0.pages>0})
            try feeds.db.run("UPDATE feed_items SET state='wanted' WHERE id=?",[ids1.first])
            // Separate the two manual operations on the public pool.
            Thread.sleep(forTimeInterval:35)
            let replay = try liveRun()
            XCTAssertEqual(replay.completed,1,replay.reason ?? "")
            XCTAssertEqual(replay.added,0)
            XCTAssertEqual(try feeds.db.all("SELECT id FROM feed_items ORDER BY id").compactMap { $0.str("id") },ids1)
            XCTAssertEqual(try feeds.db.val("SELECT count(*) FROM feed_items WHERE state='wanted'") as? Int64,1)
            let stored = try feeds.reports()
            XCTAssertGreaterThanOrEqual(stored.count,2)
            print("LIVE Crossref",first.details[0].from,first.details[0].through,first.details[0].probes.map(\.received),
                  "unique",ids1.count,"replay",replay.details[0].probes.map(\.received),"added",replay.added,
                  "receipts",stored.count)
        }
    }
}
