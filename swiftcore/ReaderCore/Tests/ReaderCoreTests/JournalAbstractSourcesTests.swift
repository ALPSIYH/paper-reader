import XCTest
@testable import ReaderCore

final class JournalAbstractSourcesTests: XCTestCase {
    private let doi = "10.1234/topic"
    private let title = "Justice & public policy"
    private let abstract = """
    We studied the connection between access to local information and the use of public services. \
    In two survey experiments we varied both timing and the type of information supplied. \
    Earlier access increased expressed interest in the service in one experiment, but this finding was not replicated in the other.
    """

    private func work(_ value: String, changing: [String: Any] = [:]) -> [String: Any] {
        var index = [String: [Int]]()
        for (pos, word) in value.split(separator: " ").enumerated() { index[String(word), default: []].append(pos) }
        let item: [String: Any] = ["doi":"https://doi.org/10.1234/TOPIC", "title":"Justice &amp; public <i>policy</i>",
                                   "type":"article", "abstract_inverted_index":index]
        return item.merging(changing) { _, new in new }
    }
    private func readWork(_ record: [String: Any]) throws -> String? {
        JournalFetch.verifiedOpenAlexAbstract(try JSONSerialization.data(withJSONObject: record), doi: doi, title: title)
    }

    func testWorkRequiresDOIAndTitleAndMatchesRepeatedWords() throws {
        XCTAssertEqual(try readWork(work(abstract)), abstract)
        XCTAssertEqual(try readWork(work(abstract, changing: ["type":"review"])), abstract)
        for change: [String: Any] in [["doi":"10.1234/wrong"], ["title":"A different title"], ["is_retracted":true], ["type":"book"]] {
            XCTAssertNil(try readWork(work(abstract, changing: change)))
        }
    }

    func testRegularDiscoveryAndBackfillUseIdenticalIndexChecks() throws {
        for input in [abstract, abstract + " and…", String(repeating: abstract + " ", count: 24)] {
            let record = work(input)
            let index = try XCTUnwrap(PJ.parse(JSONSerialization.data(withJSONObject: record))).get("abstract_inverted_index")
            let found = JournalFetch.openAlexAbstract(index)
            XCTAssertEqual(found, try readWork(record))
            XCTAssertEqual(found, input == abstract ? abstract : nil)
        }
        XCTAssertNil(JournalFetch.openAlexAbstract(.obj([(abstract, .arr([.bool(false)]))])))
        XCTAssertNil(JournalFetch.openAlexAbstract(.obj([(abstract, .arr([.int(1)]))])))
    }

    func testBatchUsesDOIInsteadOfOrderAndRejectsDuplicates() throws {
        let other = work(abstract, changing: ["doi":"10.1234/second"])
        let data = try JSONSerialization.data(withJSONObject: ["results":[other, work(abstract), other]])
        XCTAssertEqual(JournalFetch.verifiedOpenAlexAbstracts(data, titles: [doi:title, "10.1234/second":title]), [doi:abstract])
    }

    func testMalformedPositionsCanNeverBeCollapsedIntoAnAbstract() throws {
        for indices in [[1], [-1], [0,0], [0,2], [Int.max]] {
            XCTAssertNil(try readWork(work(abstract, changing: ["abstract_inverted_index":[abstract:indices]])))
        }
        XCTAssertNil(try readWork(work(abstract, changing: ["abstract_inverted_index":[abstract:[false]]])))
        XCTAssertNil(try readWork(work(abstract, changing: ["abstract_inverted_index":[abstract:[0.5]]])))
    }

    func testRejectsFootnotesAndBodyText() throws {
        for value in ["A footnote about a rate rather than an abstract about the study.",
                      String(repeating: abstract + " ", count: 20), abstract + " As shown in the following section",
                      abstract + " (Kim, 1991; Wu, 1993; Lin, 2000; Tan, 2019)."] {
            XCTAssertNil(try readWork(work(value)))
        }
    }

    func testShortSourceMetadataStillRejectsNotices() {
        let item = "<jats:p>Results: p &lt; .05.</jats:p>"
        XCTAssertNil(JournalFetch.cleanedAbstract(item))
        XCTAssertEqual(JournalFetch.cleanedAbstract(item, minimumLength: 1), "Results: p < .05.")
        XCTAssertNil(JournalFetch.cleanedAbstract("No abstract available.", minimumLength: 1))
        XCTAssertNil(JournalFetch.cleanedAbstract("Cut off...", minimumLength: 1))
        XCTAssertNil(JournalFetch.cleanedAbstract("<jats:p>Cut off...</jats:p>", minimumLength: 1))
        XCTAssertEqual(JournalFetch.cleanedAbstract("<jats:p>A &amp; B</jats:p>", minimumLength: 1), "A & B")
    }

    func testCommonChecksRejectAccessPromptsAndDeclarations() {
        for value in ["No abstract available.", "Abstract not available.", "Abstract: no abstract is available.",
                      "Please sign in to your account.", "This work was supported by an award.",
                      "Sponsorship: the work was funded by an award.", "Data sharing is not applicable to this article.",
                      "The data that support the findings of this study are available on request."] {
            XCTAssertNil(JournalFetch.cleanedAbstract(value + " " + abstract))
        }
        for tail in [" and…", " and...", " and . . .", " �.", " and…]", " but;", " and"] {
            XCTAssertNil(JournalFetch.cleanedAbstract(abstract + tail))
        }
    }

    private var head: String {
        """
        <meta CONTENT="doi: 10.1234/TOPIC" name='citation_doi'>
        <meta name="DC.Title" content="Justice &amp; public policy">
        """
    }
    private func page(_ html: String) -> String? {
        JournalFetch.verifiedPublisherAbstract(Data(html.utf8), doi: doi, title: title)
    }

    func testPublisherRequiresExplicitIdentityAndAbstract() {
        let field = "<meta name=citation_abstract content='\(abstract)'>"
        XCTAssertEqual(page(head + field), abstract)
        XCTAssertEqual(page(head + "<meta name='DCTERMS.abstract' content='\(abstract)'>"), abstract)
        XCTAssertNil(page(field))
        XCTAssertNil(page(head + "<meta name=citation_doi content=10.1234/wrong>" + field))
        XCTAssertNil(page(head.replacingOccurrences(of: "Justice", with: "Health") + field))
        XCTAssertNil(page(head + "<meta name='description' content='\(abstract)'>"))
        XCTAssertNil(page(head + "<meta name='DC.description' content='\(abstract)'>"))
        XCTAssertNil(page(head + "<!--\(field)--><aside><div class=abstract>\(abstract)</div></aside>"))
        XCTAssertNil(page(head + "<script>const example = \"\(field)\";</script>"))
    }

    func testAbstractSectionKeepsParagraphsAndInlineStatistics() {
        let content = """
        <section class="article-section__abstract"><h2>Abstract</h2>
        <p>Study 1 showed a difference (<i>p</i> &lt; .05).</p><p>Study 2 showed no difference.</p>
        <button>View full article</button></section><p>Outside this section.</p>
        """
        XCTAssertEqual(page(head + content), "Study 1 showed a difference (p < .05). Study 2 showed no difference.")
        XCTAssertNil(page(head + content + "<div class='abstractSection'>\(abstract)</div>"))
        XCTAssertNil(page(head + "<section id='abstract'><p>Sign in to read the complete article and its abstract.</p></section>"))
    }

    func testJSONLDMustIdentifyTheSameArticleWithinOneNode() {
        let script = """
        <script type="application/ld+json">{"@graph":[{"@type":"ScholarlyArticle","headline":"\(title)",
        "identifier":{"@type":"PropertyValue","propertyID":"DOI","value":"\(doi)"},"abstract":"\(abstract)"}]}</script>
        """
        XCTAssertEqual(page(script), abstract)
        XCTAssertNil(page(head + script + "<meta name='citation_abstract' content='An entirely different report has been linked to this landing page.'>"))
        XCTAssertNil(page(head + script.replacingOccurrences(of: doi, with: "10.1234/wrong")))
        XCTAssertNil(page(head + script.replacingOccurrences(of: title, with: "Other title")))
        XCTAssertNil(page(script.replacingOccurrences(of: "ScholarlyArticle", with: "Person")))
        XCTAssertNil(page(script.replacingOccurrences(of: "\"abstract\"", with: "\"description\"")))
    }
}
