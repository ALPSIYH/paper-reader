import XCTest
@testable import ReaderCore

final class OCRParagraphTests: XCTestCase {
    typealias Line = ReadingDocument.Line
    private func row(_ text: String, _ y: Double, _ h: Double, right: Bool = false, width: Double = 221) -> Line {
        Line(id: "\(right)-\(y)", page: 2, text: text, x: right ? 326 : 44, y: y, width: width,
             height: h, pageWidth: 612, pageHeight: 792, fontSize: h)
    }

    func testVariableInkBoundsDoNotBreakProseOrCreateHeadings() throws {
        // Bounds from Vision on an image-only, two-column synthetic page.
        let left = [
            row("Results", 712, 13, width: 57),
            row("At Coppergate, readers recalled the", 683.7, 15.1),
            row("correct turn more often when the label", 665.3, 11.7),
            row("appeared beside the fork. The paired", 642.3, 13.8),
            row("test gave the following result.", 620.3, 14),
            row("t(57) = 5.39", 599, 14.1, width: 74),
            row("The mean gain was 8.4 percentage", 577, 15),
            row("points across both routes.", 556, 14),
            row("Confidence showed a different pattern.", 523, 16.3),
            row("Most walkers gave a cautious rating.", 502, 12)
        ]
        let right = [
            row("Discussion", 712, 14, right: true, width: 85),
            row("At Silverbrook, the printed name and", 684.9, 13.8, right: true),
            row("the shape of the path occupied the", 663, 14, right: true),
            row("same patch of the map. A walker could", 639.3, 19.8, right: true),
            row("remember both features.", 622.7, 11.7, right: true)
        ]
        let ordered = ReadingDocument.orderedLines(right + left)
        let result = try NativePDF.ocrResult(lines: ordered, pages: 2, scanned: [2])
        XCTAssertEqual(result.blocks.flatMap { $0.sourceIDs ?? [] }, (left + right).map(\.id))
        XCTAssertEqual(result.blocks.filter { $0.kind == "heading" }.map(\.original), ["Results", "Discussion"])
        XCTAssertEqual(result.blocks.map(\.original), [
            "Results",
            "At Coppergate, readers recalled the correct turn more often when the label appeared beside the fork. The paired test gave the following result.",
            "t(57) = 5.39",
            "The mean gain was 8.4 percentage points across both routes.",
            "Confidence showed a different pattern. Most walkers gave a cautious rating.",
            "Discussion",
            "At Silverbrook, the printed name and the shape of the path occupied the same patch of the map. A walker could remember both features."
        ])
    }

    func testKeepVisualTitleAndDoNotJoinAcrossGutter() throws {
        let rows = [
            row("Recall of Landmarks", 703, 19),
            row("The participants made their choices", 670, 14),
            row("after the map was removed.", 648, 14),
            row("The original response was", 614, 14),
            row("recorded on a separate sheet.", 592, 14, right: true),
            row("Readers saw the second map", 559, 14, right: true),
            row("after a short break.", 538, 14, right: true)
        ]
        let result = try NativePDF.ocrResult(lines: rows, pages: 2, scanned: [2])
        XCTAssertEqual(result.blocks.first?.kind, "heading")
        XCTAssertEqual(result.blocks.compactMap { $0.sourceIDs?.count }, [1, 2, 1, 1, 2])
        let native = try ReadingDocument.nativeResult(lines: rows, pageCount: 2)
        let unchanged = try NativePDF.ocrResult(lines: rows, pages: 2, scanned: [1])
        XCTAssertEqual(unchanged.blocks.map(\.original), native.blocks.map(\.original))
        XCTAssertEqual(unchanged.blocks.map(\.kind), native.blocks.map(\.kind))
    }

    func testDuplicateIDsFailClosedAndMixedPagesKeepOriginalNativeBlocks() throws {
        var title = row("A Native Text Page", 705, 20)
        title.page = 1
        var intro = row("The route starts beside the river.", 670, 13)
        intro.page = 1
        let scan = [
            row("The first route passed an old", 680, 14),
            row("bridge beside the main road.", 658, 14),
            row("The second passed a pond.", 636, 14)
        ]
        let mixed = [title, intro] + scan
        let baseline = try ReadingDocument.nativeResult(lines: mixed, pageCount: 2)
        let fixed = try NativePDF.ocrResult(lines: mixed, pages: 2, scanned: [2])
        XCTAssertEqual(fixed.blocks.filter { $0.page == 1 }, baseline.blocks.filter { $0.page == 1 })
        var duplicate = scan[0]
        duplicate.id = title.id
        XCTAssertThrowsError(try NativePDF.ocrResult(lines: mixed + [duplicate], pages: 2, scanned: [2]))
    }
}
