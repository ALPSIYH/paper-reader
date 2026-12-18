import XCTest
@testable import ReaderCore

final class LibraryGroupTests: XCTestCase {
    private func filters(_ json: String) throws -> PLFilters {
        var filter = PLFilters()
        filter.raw = try XCTUnwrap(PLJSONParser.parse(json)?.object)
        return filter
    }

    func testSixGroupsAndModeSwitches() throws {
        for any in [false, true] {
            for all in [false, true] {
                let raw = """
                {"type":["book","journal"],"years":["1990","2024"],"tags":["A","B"],
                 "methods":["M"],"projects":["P"],"flags":["pdf","no_summary"],
                 "all":\(all ? "[\"tags\"]" : "[]"),"any":\(any)}
                """
                let match = PaperLib.matcher(try filters(raw))
                for mask in 0..<256 {
                    var p = PLPaper()
                    p.type = mask & 1 != 0 ? "book" : "chapter"
                    p.year = mask & 2 != 0 ? 2024 : 1988
                    if mask & 4 != 0 { p.tags.append("A") }
                    if mask & 8 != 0 { p.tags.append("B") }
                    if mask & 16 != 0 { p.methodTags = ["M"] }
                    if mask & 32 != 0 { p.projects = ["P"] }
                    p.hasPdf = mask & 64 != 0
                    p.hasSummary = mask & 128 != 0
                    let tag = all ? mask & 12 == 12 : mask & 12 != 0
                    let expected = any ? (mask & 51 != 0 || tag || mask & 192 == 64)
                                       : (mask & 51 == 51 && tag && mask & 192 == 64)
                    XCTAssertEqual(match(p), expected, "mask \(mask), any \(any), all \(all)")
                }
            }
        }
    }

    func testScopeAndLegacyModes() throws {
        var p = PLPaper()
        p.id = "A"; p.year = 1987; p.tags = ["T"]; p.projects = ["P"]
        XCTAssertFalse(PaperLib.matches(p, try filters(#"{"tags":["T"],"years":["1999"]}"#)))
        XCTAssertFalse(PaperLib.matches(p, try filters(#"{"tags":["T"],"years":["1999"],"any":"false"}"#)))
        XCTAssertTrue(PaperLib.matches(p, try filters(#"{"any":true,"tags":[]}"#)))
        XCTAssertFalse(PaperLib.matches(p, try filters(#"{"any":true,"projects":["P"],"role":"lead","years":["1999"]}"#)))
        XCTAssertFalse(PaperLib.matches(p, try filters(#"{"any":true,"years":["1999"],"flags":["unknown"]}"#)))
        var f = try filters(#"{"tags":["T"],"years":["1999"],"any":true}"#)
        XCTAssertTrue(PaperLib.matches(p, f))
        f.ids = ["B"]
        XCTAssertFalse(PaperLib.matches(p, f))
        f.ids = ["A"]; f.notIds = ["A"]
        XCTAssertFalse(PaperLib.matches(p, f))
    }
    func testRuleExplainsScopeAndCombinations() throws {
        let data = Data(#"{"q":"election","filters":{"tags":["A","B"],"all":["tags"],"years":[2020,2024],"flags":["pdf","no_bilingual"],"any":true,"projects":["P"],"role":"lead"}}"#.utf8)
        let result = try JSONDecoder().decode(LibraryRuleSummary.self, from: data)
        XCTAssertEqual(result.lines, ["检索「election」", "在「P」担任「lead」", "满足任一组",
                                      "标签 · A 且 B", "年份 · 2020 或 2024", "已有内容 · 有 PDF 且 没有阅读稿"])
    }
}
