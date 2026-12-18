import XCTest
@testable import ReaderCore

final class SummaryEvidenceTests: XCTestCase {
    func testContributionFeedbackDoesNotRejectFirstTimeVoters() throws {
        func summary(_ contribution: String) -> PJ {
            .obj([("synthesis", .arr(JobsSummary.labels.map {
                .obj([("label", .str($0)), ("items", .arr([.str(contribution)]))])
            }))])
        }
        func overview(_ contribution: String) -> PJ {
            .obj([("question", .str("路线？")), ("argument", .str("比较路线")),
                  ("findings", .arr([.str("差异")])), ("contribution", .str(contribution))])
        }
        let concrete = "比较首次投票者在两种情境中的选择。"
        for phrase in ["首次以模拟实验检验", "首次在配对路线中观察到", "填补了既有研究空白"] {
            XCTAssertFalse(JobsSummary.checkSynthesis(summary(phrase)).0)
            XCTAssertFalse(JobsSummary.checkOverview(overview(phrase)).0)
        }
        XCTAssertTrue(JobsSummary.checkSynthesis(summary(concrete)).0)
        XCTAssertTrue(JobsSummary.checkOverview(overview(concrete)).0)
        var count = 0
        let retried = try JobsSummary.attempt({ _, prompt, _ in
            count += 1
            if count == 2 { XCTAssertTrue(prompt.contains("优先权")) }
            return overview(count == 1 ? "首次以模拟实验检验" : concrete).dumps(compact: true)
        }, "", "", JobsSummary.checkOverview, 100, { false })
        XCTAssertEqual(retried.tries, 2)
        XCTAssertEqual(retried.good?.get("contribution").string, concrete)
    }
}
