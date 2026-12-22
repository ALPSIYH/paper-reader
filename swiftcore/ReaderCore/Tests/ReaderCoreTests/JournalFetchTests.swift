import XCTest
@testable import ReaderCore

final class JournalFetchTests: XCTestCase {
    typealias Reply = FeedsCore.Outcome
    private let start = "2026-12-14", end = "2026-12-21"
    private let ids = ["0032-2687", "1573-0891"]
    private let first = #"{"DOI":"https://doi.org/10.1234/ONE","title":["Public <i>policy</i>"],"issued":{"date-parts":[[2026,12]]}}"#
    private let other = #"{"DOI":"10.1234/other","title":["Public policy"],"abstract":"truncated..."}"#
    private let complete = #"{"DOI":"doi: 10.1234/one","title":["Public policy"],"issued":{"date-parts":[[2026,12,17]]},"abstract":"<jats:p>Results: p &lt; .05.</jats:p>"}"#

    private func page(_ entries: [String] = [], total: Int? = nil, cursor: String = "") -> Reply {
        let message = """
        {"status":"ok","message-type":"work-list","message":{"total-results":\(total ?? entries.count),"items":[\(entries.joined(separator: ","))],"next-cursor":"\(cursor)"}}
        """
        return .ok(200, Data(message.utf8))
    }

    func testUnionNormalizesDOIAndSupplementsIncompleteMetadataAcrossISSNs() throws {
        var urls = [String]()
        let fetch = JournalFetch(request: { url in
            urls.append(url)
            if url.contains("0032-2687/works?filter=from-pub-date") { return self.page([self.first]) }
            if url.contains("1573-0891/works?filter=from-created-date") { return self.page([self.complete]) }
            if url.contains("from-online-pub-date") { return self.page([self.other]) }
            return self.page()
        })
        let result = try fetch.items(issns: ids + [ids[0]], from: start, through: end)
        XCTAssertEqual(urls.count, 6)
        for id in ids {
            for field in ["pub", "online-pub", "created"] {
                let expected = "/journals/\(id)/works?filter=from-\(field)-date:\(start),until-\(field)-date:\(end),type:journal-article"
                XCTAssertEqual(urls.filter { $0.contains(expected) }.count, 1)
            }
        }
        XCTAssertEqual(result.map(\.doi), ["10.1234/one", "10.1234/other"])
        XCTAssertEqual(result.first?.title, "Public policy")
        XCTAssertEqual(result.first?.published, "2026-12-17")
        XCTAssertEqual(result.first?.abstract, "Results: p < .05.")
        XCTAssertEqual(result.last?.abstract, "")
    }

    func testTrueZeroRequiresAllSixQueries() throws {
        var count = 0
        let fetch = JournalFetch(request: { _ in count += 1; return self.page() })
        XCTAssertTrue(try fetch.items(issns: ids, from: end, through: end).isEmpty)
        XCTAssertEqual(count, 6)
    }

    func testNoDOIRequiresExactEvidenceAndPreservesNotation() throws {
        let record = #"{"title":["Workers&#x2019; <i>rights</i>?"],"author":[{"family":"Smith"}],"container-title":["Journal"],"URL":"https://example.org/a","abstract":"<jats:p><jats:italic>p</jats:italic> &lt; .05.</jats:p><jats:p>A &amp; B</jats:p>"}"#
        let variant = record.replacingOccurrences(of: "Smith", with: "Jones")
        let fetch = JournalFetch(request: { _ in self.page([record, variant]) })
        let items = try fetch.items(issns: ids, from: start, through: end)
        XCTAssertEqual(items.map(\.authors), ["Smith", "Jones"])
        XCTAssertEqual(items.first?.title, "Workers’ rights?")
        XCTAssertEqual(items.first?.abstract, "p < .05. A & B")
        let incomplete = JournalFetch(request: { _ in self.page([record.replacingOccurrences(of: "https://example.org/a", with: "")]) })
        XCTAssertThrowsError(try incomplete.items(issns: ids, from: start, through: end))
    }

    func testPaginationUsesRawCountEscapesCursorAndFiltersNonArticles() throws {
        let cover = #"{"DOI":"10.1234/cover","title":["Front Cover"]}"#
        let invalid = #"{"DOI":"10.1234/empty","title":["�"]}"#
        var urls = [String]()
        let fetch = JournalFetch(request: { url in
            urls.append(url)
            if !url.contains("from-pub-date:") { return self.page() }
            if url.hasSuffix("cursor=*") { return self.page([cover, invalid], total: 3, cursor: "A+/=") }
            return self.page([self.first], total: 3)
        }, pageSize: 2)
        let result = try fetch.items(issns: [ids[0]], from: start, through: end)
        XCTAssertEqual(urls.count, 4)
        XCTAssertTrue(urls.contains { $0.hasSuffix("cursor=A%2B%2F%3D") })
        XCTAssertEqual(result.map(\.doi), ["10.1234/one"])
        XCTAssertEqual(result.first?.published, "")
        XCTAssertEqual(result.first?.year, 2026)
    }

    func testFailedLastQueryNeverReturnsPartialResult() {
        let invalid: [Reply] = [
            .ok(200, Data("{}".utf8)), .ok(200, Data(#"{"status":"failed","message":{"total-results":0,"items":[]}}"#.utf8)),
            .ok(200, Data(#"{"status":"ok","message":{"items":[]}}"#.utf8)),
            page([first], total: 2), page([first, complete]), page([first], total: 0), page(["null"])
        ]
        for broken in invalid {
            var count = 0
            let fetch = JournalFetch(request: { _ in count += 1; return count == 6 ? broken : self.page([self.other]) })
            XCTAssertThrowsError(try fetch.items(issns: ids, from: start, through: end)) {
                XCTAssertEqual(($0 as? ApiError)?.status, 502)
            }
            XCTAssertEqual(count, 6)
        }
    }

    func testRejectsTruncatedOverlappingOrInconsistentPages() {
        for broken in [page([first], total: 2), page([other], total: 3), page([], total: 2)] {
            let fetch = JournalFetch(request: { url in
                url.hasSuffix("cursor=*") ? self.page([self.first], total: 2, cursor: "next") : broken
            }, pageSize: 1)
            XCTAssertThrowsError(try fetch.items(issns: ids, from: start, through: end))
        }
    }

    func testRateLimitDropsPartialPagesAndRetriesOnlyFailedDimension() throws {
        var urls = [String](), delays = [TimeInterval]()
        let fetch = JournalFetch(request: { url in
            urls.append(url)
            switch urls.count {
            case 2: return self.page([self.first], total: 2, cursor: "next")
            case 3: return .ok(429, Data())
            case 4: return self.page([self.other])
            default: return self.page()
            }
        }, delay: { delays.append($0) }, pageSize: 1)
        let result = try fetch.items(issns: [ids[0]], from: start, through: end)
        XCTAssertEqual(result.map(\.doi), ["10.1234/other"])
        XCTAssertEqual(urls.count, 5)
        XCTAssertEqual(urls[1], urls[3])
        XCTAssertEqual(delays, [5])
    }

    func testPersistentFailureIsBoundedAndClassified() {
        let failures: [(Reply, Int, Int)] = [
            (.failed("offline"), 503, 2), (.ok(500, Data()), 503, 2), (.ok(429, Data()), 429, 2),
            (.ok(403, Data()), 403, 1), (.ok(404, Data()), 502, 1)
        ]
        for (response, status, expected) in failures {
            var calls = 0
            let fetch = JournalFetch(request: { _ in calls += 1; return response }, delay: { _ in })
            XCTAssertThrowsError(try fetch.items(issns: ids, from: start, through: end)) {
                XCTAssertEqual(($0 as? ApiError)?.status, status)
            }
            XCTAssertEqual(calls, expected)
        }
    }

    func testInvalidInputDoesNotCallNetwork() {
        let fetch = JournalFetch(request: { _ in XCTFail("invalid request"); return self.page() })
        for (ids, from, through) in [([], start, end), (["0032-2687", "bad"], start, end),
                                    (ids, end, start), (ids, "2026-02-29", end), (ids, start, "2026-12-21&rows=0")] {
            XCTAssertThrowsError(try fetch.items(issns: ids, from: from, through: through))
        }
    }
}
