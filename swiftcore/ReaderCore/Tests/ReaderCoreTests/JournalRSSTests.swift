import Foundation
import XCTest

@testable import ReaderCore

final class JournalRSSTests: XCTestCase {
    private let doi = "10.1234/work.42"
    private let title = "Local information & participation"
    private let xmlTitle = "Local information &amp; participation"
    private let body = """
        How does early access to information affect participation in local government? \
        We randomly assigned residents to receive a town newsletter either before or after the application deadline. \
        The study found that the earlier invitation was associated with more applications in smaller towns, but the estimate was imprecise in larger communities.
        """

    private func rss(_ item: String) -> Data {
        Data(
            """
            <rss xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:content="http://purl.org/rss/1.0/modules/content/">
              <channel><item><title>\(xmlTitle)</title>\(item)</item></channel>
            </rss>
            """.utf8)
    }

    private func parsed(_ xml: Data) throws -> JournalRSS.Article {
        let rows = try XCTUnwrap(JournalRSS.articles(xml))
        XCTAssertEqual(rows.count, 1)
        return try XCTUnwrap(rows.first)
    }

    func testSpringerRSSPreservesTextAndStatistics() throws {
        let stats = "Our estimates met the threshold (<i>p</i> &lt; .05)."
        let row = try parsed(
            rss(
                """
                <link>https://link.springer.com/article/10.1234/Work.42?source=rss</link>
                <guid>10.1234/Work.42</guid>
                <description><p>\(body)</p><p>\(stats)</p></description>
                """))
        XCTAssertEqual(row.doi, doi)
        XCTAssertEqual(row.title, title)
        XCTAssertEqual(row.abstract, body + " Our estimates met the threshold (p < .05).")
        XCTAssertEqual(
            JournalRSS.verifiedAbstracts([row], titles: [doi: "Local Information &amp; Participation."]),
            [doi: row.abstract])
    }

    func testCambridgeRDFStripsRelatedContentAndComparesIdentifiers() throws {
        let feed = Data(
            """
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"
                     xmlns:prism="http://prismstandard.org/namespaces/basic/2.0/">
            <item rdf:about="https://dx.doi.org/10.1234/WORK.42?rft_dat=source%3Ddrss">
                <title>\(xmlTitle)</title><prism:doi>\(doi)</prism:doi>
                <description><![CDATA[
                    <div class="abstract" data-abstract-type="normal"><p>\(body)</p></div>
                    <p>Other studies worth exploring.</p>
                ]]></description>
            </item></rdf:RDF>
            """.utf8)
        let row = try parsed(feed)
        XCTAssertEqual(row.doi, doi)
        XCTAssertEqual(row.abstract, body)
    }

    func testAtomIgnoresRelatedLinksAndPreservesInlineMarkup() throws {
        let feed = Data(
            """
            <feed xmlns="http://www.w3.org/2005/Atom"><entry>
              <title>\(xmlTitle)</title>
              <id>urn:uuid:some-id</id>
              <link rel="alternate" href="https://example.org/doi/abs/10.1234%2FWork.42"/>
              <link rel="related" href="https://doi.org/10.1234/another"/>
              <summary type="xhtml"><div xmlns="http://www.w3.org/1999/xhtml">
                <p>\(body)</p><p><b>Results</b> remained stable.</p>
              </div></summary>
            </entry></feed>
            """.utf8)
        let row = try parsed(feed)
        XCTAssertEqual(row.doi, doi)
        XCTAssertEqual(row.abstract, body + " Results remained stable.")
    }

    func testWileyMultipleTranslationsAndHyphens() throws {
        let english = body + " Follow-up work is needed."
        let row = try parsed(
            rss(
                """
                <guid>\(doi)</guid>
                <description>Public Administration, EarlyView.</description>
                <dc:description>
                ABSTRACT
                \(body)
                Follow‐up work is needed.

                摘要
                这是译文。

                RESUMEN
                Texto en español.
                </dc:description>
                <content:encoded>&lt;h2&gt;ABSTRACT&lt;/h2&gt;&lt;p&gt;\(english)&lt;/p&gt;&lt;h2&gt;摘要&lt;/h2&gt;&lt;p&gt;这是译文。&lt;/p&gt;</content:encoded>
                """))
        XCTAssertEqual(row.abstract, english)
    }

    func testAPACopyrightRemovedOnlyWhenComplete() throws {
        let payload = "(PsycInfo Database Record (c) 2026 APA, all rights reserved)"
        let row = try parsed(
            rss("<dc:identifier>\(doi)</dc:identifier><description>\(body) \(payload)</description>"))
        XCTAssertEqual(row.abstract, body)
        let truncated = try parsed(rss("<description>\(body.dropLast()) \(payload)</description>"))
        XCTAssertEqual(truncated.abstract, "")
    }

    func testWileyHeadingAttachedToFirstWordAndInlineSampleSize() throws {
        let row = try parsed(
            rss(
                """
                <guid>\(doi)</guid>
                <dc:description>ABSTRACT\(body) We enrolled N1 = 124 residents.
                JEL Classification: K23, K32, Q58, I0</dc:description>
                <content:encoded><![CDATA[<h2>ABSTRACT</h2><p>\(body) We enrolled <i>N</i>
                <sub>1</sub> = 124 residents.</p><p><b>JEL Classification:</b> K23, K32, Q58, I0</p>]]></content:encoded>
                """))
        XCTAssertEqual(row.abstract, body + " We enrolled N1 = 124 residents.")
    }

    func testOUPDistinguishesAbstractsFromOtherParagraphs() throws {
        for label in ["Abstract", "Abstracts", ""] {
            let row = try parsed(
                rss(
                    """
                    <guid>\(doi)</guid><description><![CDATA[
                    <span class="paragraphSection"><div class="boxTitle">\(label)</div>\(body)</span>
                    ]]></description>
                    """))
            XCTAssertEqual(row.abstract, label.isEmpty ? "" : body)
        }
    }

    func testDuplicateStatisticsDoNotAlterCurrencyOrDistinctNumbers() throws {
        let stat =
            #"The estimated gain was US$1000 or US$25.9 (N=31,254$N=31,254$), a ∼$\sim$14 percent increase."#
        let row = try parsed(rss("<guid>\(doi)</guid><description>\(body) \(stat)</description>"))
        XCTAssertEqual(
            row.abstract, body + " The estimated gain was US$1000 or US$25.9 (N=31,254), a ∼14 percent increase.")
        let distinct = "The total was N=1$N=2$."
        let other = try parsed(rss("<guid>\(doi)</guid><description>\(body) \(distinct)</description>"))
        XCTAssertEqual(other.abstract, body + " " + distinct)
    }

    func testMissingOrConflictingDOIExcludedEvenWhenTitleMatches() throws {
        for id in [
            "", "<link>https://example.org/work?doi=\(doi)</link>",
            "<guid>\(doi)</guid><dc:identifier>10.1234/other</dc:identifier>",
        ] {
            let row = try parsed(
                rss("\(id)<description>\(body) We built upon work at https://doi.org/\(doi).</description>"))
            XCTAssertEqual(row.doi, "")
            XCTAssertTrue(JournalRSS.verifiedAbstracts([row], titles: [doi: title]).isEmpty)
        }
        let row = try parsed(rss("<description>\(body)</description>"))
        XCTAssertEqual(row.abstract, body)
    }

    func testTitleAndDuplicateConflictsAreOrderIndependent() {
        let a = JournalRSS.Article(doi: doi, title: title, abstract: body)
        let b = JournalRSS.Article(doi: doi, title: title, abstract: body + " A conflicting version.")
        let c = JournalRSS.Article(doi: doi, title: "An unrelated work", abstract: body)
        for rows in [[a, b], [b, a], [a, c], [c, a], [c]] {
            XCTAssertTrue(JournalRSS.verifiedAbstracts(rows, titles: [doi: title]).isEmpty)
        }
        XCTAssertEqual(JournalRSS.verifiedAbstracts([a, a], titles: [doi: title]), [doi: body])
        XCTAssertTrue(JournalRSS.verifiedAbstracts([a], titles: ["10.1234/other": title]).isEmpty)
    }

    func testRejectsMetadataTruncationNonResearchAndAmbiguity() throws {
        let examples = [
            "<description>Publication date: April 2026. Source: Journal. Author(s): \(body)</description>",
            "<description>Subscribe to get full access. \(body)</description>",
            "<description>\(body.dropLast())…</description>",
            "<description>\(body) [Read more]</description>",
            "<dc:description>About the authors. \(body)</dc:description>",
            "<description xml:lang=\"fr\">\(body)</description>",
            "<description>\(body)</description><dc:description>\(body) Different.</dc:description>",
            "<description>\(body)</description><dc:type>Book Review</dc:type>",
            "<content:encoded><![CDATA[<p>\(body)</p>]]></content:encoded>",
            "<description><![CDATA[<script>bad()</script><p>\(body)</p>]]></description>",
            "<description><![CDATA[<p class=\"author-bio\">\(body)</p>]]></description>",
            "<description>"
                + String(repeating: "La política de la ciudad es importante para sus habitantes. ", count: 8)
                + "</description>",
        ]
        for example in examples {
            let row = try parsed(rss("<guid>\(doi)</guid>\(example)"))
            XCTAssertTrue(row.abstract.isEmpty, String(example.prefix(60)))
        }
        let issue = String(decoding: rss("<description>\(body)</description>"), as: UTF8.self)
            .replacingOccurrences(of: xmlTitle, with: "Table of Contents")
        XCTAssertEqual(try parsed(Data(issue.utf8)).abstract, "")
    }

    func testDistinguishesValidEmptyFeedFromInvalidInput() {
        XCTAssertEqual(JournalRSS.articles(Data("<rss><channel/></rss>".utf8)), [])
        for bad in [
            "", "<rss/>", "<html><body>Access denied.</body></html>",
            "<rss><channel><item/></channel>",
            "<!DOCTYPE rss [<!ENTITY ex SYSTEM 'file:///no-file'>]><rss><channel/></rss>",
        ] {
            XCTAssertNil(JournalRSS.articles(Data(bad.utf8)))
        }
        XCTAssertNil(JournalRSS.articles(Data(repeating: 65, count: 4_000_001)))
        XCTAssertNil(JournalRSS.articles(Data([0, 1, 2])))
    }
}
