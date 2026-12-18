import Foundation
import XCTest
@testable import ReaderCore

final class D48EquivalenceTests: XCTestCase {
    private func validated(_ en: String, _ zh: String) throws {
        let b = ReadingBlock(id: "b", page: 1, original: en)
        let data = try JSONEncoder().encode(NativePDF.Response(translations: [.init(id: b.id, zh: zh)]))
        _ = try NativePDF.validated(data, blocks: [b])
    }

    func testEquivalenceWithoutChangingOCR() throws {
        for (source, target) in [
            ("For 70 years, the KMT", "七十年來，國民黨"),
            ("Ma’s 1992 Consensus", "馬的九二共識"),
            ("answer 4.9 out of 12 questions", "十二題中答對 4.9 題"),
            ("In chapter 2, Study 1", "在第二章，研究一"),
            ("cost $30 billion and $1 million", "耗費 300 億美元與一百萬美元"),
            ("about 3,500 people", "約三千五百人"),
            ("a group", "一组"), ("a year", "一年"), ("a group of 70 people", "一组七十人"),
            ("12.5 million", "1250 万"), ("70%", "百分之七十"), ("-70%", "负70%")
        ] {
            XCTAssertTrue(ReadingReviewRules.missingNumbers(source, target).isEmpty, source)
            XCTAssertNoThrow(try validated(source, target), source)
        }
        XCTAssertNotEqual(NativePDF.checkedNumbers("70"), NativePDF.checkedNumbers("七十年"))
    }

    func testRejectsCountMagnitudeAndSignErrors() throws {
        for (source,target) in [
            ("Study 1 shows", "研究顯示一致"), ("Study 1", "研究一致"), ("1", "統一"),
            ("70 years and 70 people", "七十年"), ("1992 and 1992", "九二共識"),
            ("30 billion", "30 億"), ("3 million", "3千万"), ("-70", "七十人"),
            ("70", "負70"), ("70%", "七十人"), ("70", "百分之七十"), ("-70%", "70%")
        ] {
            XCTAssertFalse(ReadingReviewRules.missingNumbers(source, target).isEmpty, source)
            XCTAssertThrowsError(try validated(source, target), source)
        }
        XCTAssertThrowsError(try validated("70 years", "七十年又 4 天"))
        XCTAssertFalse(ReadingReviewRules.missingNumbers("3/4 over 4 years", "3年中为四分之三").isEmpty)
        XCTAssertTrue(ReadingReviewRules.missingNumbers("3/4 over 4 years", "4年中为四分之三").isEmpty)
    }
}
