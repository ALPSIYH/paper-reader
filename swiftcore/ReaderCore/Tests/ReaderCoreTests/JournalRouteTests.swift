import Foundation
import XCTest
import ReaderSync
@testable import ReaderCore

final class JournalRouteTests:XCTestCase {
    let original = """
    This study compares local elections across regions with different levels of educational spending. \
    We use a survey collected during the campaign and compare participation among eligible voters. \
    Participation increased in smaller communities, but the confidence intervals were wide. The difference was 2.3 points.
    """
    let doi = "10.1007/s11077-026-01234-1"
    let title = "Research in local communities"

    private func feed(_ text:String) -> Data {
        Data("<rss><channel><item><title>\(title)</title><guid>\(doi)</guid><description>\(text)</description></item></channel></rss>".utf8)
    }

    func testResolveByEitherISSNOrArchivedName() throws {
        let routes = JournalAbstractRoutes.catalog
        XCTAssertFalse(routes.isEmpty)
        XCTAssertTrue(routes.allSatisfy { !$0.codes.isEmpty && !$0.feeds.isEmpty })
        XCTAssertEqual(Set(routes.flatMap(\.codes)).count,routes.flatMap(\.codes).count)
        XCTAssertTrue(JournalAbstractRoutes.feedURLs.allSatisfy { $0.hasPrefix("https://") })
        for route in routes {
            for code in route.codes {
                XCTAssertEqual(JournalAbstractRoutes.resolve(issns:[code],journal:""),route)
            }
            XCTAssertEqual(JournalAbstractRoutes.resolve(issns:[],journal:route.journal),route)
        }
        XCTAssertNil(JournalAbstractRoutes.resolve(issns:["0032-2687","0190-9320"],journal:"Policy Sciences"))
        XCTAssertNil(JournalAbstractRoutes.resolve(issns:["0032-2687"],journal:"Political Behavior"))
        XCTAssertNil(JournalAbstractRoutes.resolve(issns:["0000-0000"],journal:"Africa"))
        XCTAssertNil(ResearchCatalog.abstractPreference(kind:"keyword",value:"Africa"))
        XCTAssertEqual(JournalAbstractRoutes.resolve(issns:[],journal:"Policy &amp; Internet")?.journal,"Policy & Internet")
        XCTAssertEqual(JournalAbstractRoutes.resolve(issns:[],journal:"The World Economy")?.journal,"World Economy")
    }

    func testUnlistedJournalsUseMetadataWithoutGuessingFeedURLs() throws {
        func candidate(_ doi:String) -> ResearchCatalog.Candidate {
            .init(id:FeedsCore.itemID(.init(doi:doi)),
                  value:["title":.str(title),"doi":.str(doi),"journal":.str("Example Quarterly")])
        }
        let defaultRow = candidate("10.5555/example")
        let alternate = candidate("10.1016/example")
        var plan = JournalSupplement([defaultRow,alternate],journals:[:])
        XCTAssertEqual(plan.preferred(defaultRow),.crossref)
        XCTAssertEqual(plan.preferred(alternate),.openAlex)
        for row in [defaultRow,alternate] {
            let answer = try plan.rss(row,fetch:{ _ in XCTFail("Unknown feed"); return nil },
                                      invalid:{ XCTFail("Unexpected feed parser") })
            XCTAssertNil(answer)
        }
    }

    func testRedirectStaysOnOriginalJournalAndArticle() throws {
        let url = try XCTUnwrap(URL(string:try XCTUnwrap(JournalAbstractRoutes.resolve(issns:[],journal:"Policy Sciences")?.rss)))
        let article = URL(string:"https://link.springer.com/article/"+doi)!
        for start in [url,article] {
            let login = URL(string:"https://idp.springer.com/authorize?redirect_uri="+FeedsCore.enc(start.absoluteString))!
            XCTAssertTrue(AbstractPage.allowsRedirect(from:start,to:login,step:0))
            XCTAssertTrue(AbstractPage.allowsRedirect(from:start,to:start,step:1))
            XCTAssertFalse(AbstractPage.allowsRedirect(from:start,to:URL(string:"https://idp.springer.com/authorize?redirect_uri=https://example.com")!,step:0))
            XCTAssertFalse(AbstractPage.allowsRedirect(from:start,to:URL(string:"https://example.com")!,step:1))
            XCTAssertFalse(AbstractPage.allowsRedirect(from:start,to:URL(string:start.absoluteString+"&facet-journal-id=11109")!,step:1))
            XCTAssertFalse(AbstractPage.allowsRedirect(from:start,to:start,step:3))
        }
        let head = "<meta name='citation_title' content='\(title)'><meta name='citation_doi' content='\(doi)'><meta name='dc.description' content='\u{200b}\(original)'>"
        XCTAssertNil(JournalFetch.verifiedPublisherAbstract(Data(head.utf8),doi:doi,title:title))
        XCTAssertEqual(JournalFetch.verifiedPublisherAbstract(Data((head+"<meta property='og:description' content='\(original)'>").utf8),doi:doi,title:title),original)
    }

    private func response(_ keys:[String], total:Int? = nil) -> Data {
        let works:[[String:Any]] = keys.map {["DOI":$0,"title":[title],"type":"journal-article","abstract":original]}
        let obj:[String:Any] = ["status":"ok","message-type":"work-list","message":["total-results":total ?? works.count,"items":works] as [String:Any]]
        return try! JSONSerialization.data(withJSONObject:obj)
    }

    func testRejectPartialCrossrefDuplicateAndUnrequestedWork() throws {
        let other = "10.5555/abc"
        let keys:Set<String> = [doi,other]
        XCTAssertNil(JournalFetch.crossrefWorks(response([doi,doi]),requested:keys))
        XCTAssertNil(JournalFetch.crossrefWorks(response([doi],total:2),requested:keys))
        XCTAssertNil(JournalFetch.crossrefWorks(response([other]),requested:[doi]))
        let works = try XCTUnwrap(JournalFetch.crossrefWorks(response([other,doi]),requested:keys))
        let work = try XCTUnwrap(works[doi])
        XCTAssertEqual(JournalFetch.verifiedAbstract(work,doi:doi,title:title),original)
        XCTAssertNil(JournalFetch.verifiedAbstract(work,doi:doi,title:"Another article"))
        XCTAssertFalse(JournalFetch.sameAbstract("2.3","23"))
    }

    private func fixture(_ body:(FeedsCore,[String:Any])->Void) throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("Routes-"+UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:path)}
        let f = FeedsCore(try CoreApp(dataDir:path,dev:true))
        let s = try f.addSource(.obj([("kind",.str("journal")),("value",.str("0032-2687")),("label",.str("My title"))]))
        body(f,s)
    }

    func testWaitForTwoMatchingOriginalsToRevisitUnavailable() throws {
        for matches in [true,false] {
            try fixture { f,_ in
                do {
                    let id = FeedsCore.itemID(.init(doi:doi))
                    _ = try f.merge([.init(doi:doi,title:title,journal:"Policy Sciences")],source:"prior",seen:"2025-10-09")
                    try f.db.run("UPDATE feed_items SET sources='[]',state='archived'")
                    try InboxEvent.save(f.db,id:id,key:"archive",event:InboxEvent(kind:"archive",at:1,value:"unavailable",fields:["title":title,"doi":doi]))
                    let client = JournalFetch(request:{ url in
                        if url.contains("api.crossref.org/works?") {return .ok(200,self.response([self.doi]))}
                        XCTAssertTrue(url.contains("facet-journal-id=11077"))
                        return .ok(200,self.feed(matches ? self.original : self.original.replacingOccurrences(of:"2.3",with:"23")))
                    })
                    let r = try f.runRefresh([],includeArchived:true,abstractOnly:true,client:client)
                    XCTAssertEqual(r.filled,matches ? 1:0)
                    XCTAssertEqual(try f.db.val("SELECT coalesce(abstract,'') FROM feed_items") as? String,matches ? original:"")
                } catch {XCTFail("\(error)")}
            }
        }
    }

    func testRediscoveredArchiveStillRequiresTwoSources() throws {
        try fixture { f,s in
            do {
                let id = FeedsCore.itemID(.init(doi:doi))
                _ = try f.merge([.init(doi:doi,title:title,journal:"Policy Sciences")],source:"prior",seen:"2025-10-09")
                try f.db.run("UPDATE feed_items SET sources='[]',state='archived'")
                try InboxEvent.save(f.db,id:id,key:"archive",event:InboxEvent(kind:"archive",at:1,value:"unavailable",fields:["title":title,"doi":doi]))
                let deposit = FeedsCore.Item(doi:doi,title:title,journal:"Policy Sciences",abstract:original)
                _ = try f.merge([deposit],source:s.str("id")!,seen:"2026-12-21")
                XCTAssertEqual(try f.db.val("SELECT coalesce(abstract,'') FROM feed_items") as? String,"")
                let r = try f.runRefresh([s],includeArchived:true,abstractOnly:true,client:JournalFetch(request:{ url in
                    if url.contains("api.crossref.org/works?") {return .ok(200,self.response([self.doi]))}
                    return .ok(200,self.feed(self.original))
                }))
                XCTAssertEqual(r.waitingFilled,1)
                XCTAssertEqual(try f.db.val("SELECT abstract FROM feed_items") as? String,original)
                let corrected = try ResearchCatalog.confirmedReport(r,candidates:[],using:f.app)
                XCTAssertEqual(corrected.waitingFilled,0)
                XCTAssertNil(corrected.providerSummary)
                XCTAssertEqual(try f.reports().first?.filled,0)
            } catch {XCTFail("\(error)")}
        }
    }

    func testCorruptResponseDoesNotDisableFollowingJournalBatch() throws {
        try fixture { f,_ in
            do {
                for n in 0..<25 {
                    _ = try f.merge([.init(doi:"10.1017/test\(n)",title:title,journal:"Africa")],source:"old",seen:"2025-10-09")
                }
                try f.db.run("UPDATE feed_items SET sources='[]',state='archived'")
                var batches = 0
                let r = try f.runRefresh([],includeArchived:true,abstractOnly:true,client:JournalFetch(request:{ url in
                    if url.contains("api.crossref.org/works?") {
                        batches += 1
                        if batches == 1 {return .ok(200,self.response([],total:1))}
                        let filter = URLComponents(string:url)?.queryItems?.first(where:{$0.name=="filter"})?.value ?? ""
                        return .ok(200,self.response([String(filter.dropFirst(4))]))
                    }
                    return .ok(404,Data())
                }))
                XCTAssertEqual(batches,2)
                XCTAssertEqual(r.abstractProviders,["Crossref":1])
                XCTAssertNotNil(r.waitingIssue)
            } catch {XCTFail("\(error)")}
        }
    }

    func testFetchFeedOnceOverMultipleBatchesEvenAfterOpenAlexLimit() throws {
        try fixture { f,s in
            do {
                for n in 0..<32 {
                    let key = n == 31 ? doi : "10.1007/s11077-026-00\(n)"
                    _ = try f.merge([.init(doi:key,title:title)],source:s.str("id")!,seen:n==31 ? "2025-01-01":"2026-01-01")
                }
                var feedRequests = 0, alex = 0
                let r = try f.runRefresh([s],abstractOnly:true,client:JournalFetch(request:{ url in
                    if url.contains("facet-journal-id=11077") {feedRequests+=1;return .ok(200,self.feed(self.original))}
                    if url.contains("api.openalex.org") {alex+=1}
                    return .ok(429,Data())
                }))
                XCTAssertEqual(feedRequests,1)
                XCTAssertEqual(alex,1)
                XCTAssertEqual(r.abstractProviders,["期刊 RSS":1])
                XCTAssertEqual(r.waitingChecked,1)
                XCTAssertEqual(try f.reports().first?.providerSummary,"期刊 RSS 1 篇")
                XCTAssertEqual(try f.db.val("SELECT COUNT(*) FROM feed_items WHERE length(abstract)>0") as? Int64,1)
            } catch {XCTFail("\(error)")}
        }
    }
}
