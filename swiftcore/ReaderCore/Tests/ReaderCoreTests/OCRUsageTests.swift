import Foundation
import PDFKit
import XCTest
@testable import ReaderCore

final class OCRUsageTests: XCTestCase {
    private var root: URL!
    private var app: CoreApp!
    private var usage: SettingsUsage { SettingsUsage(db: app.db) }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        app = try CoreApp(dataDir: root, dev: true)
    }

    override func tearDownWithError() throws {
        if let app { CoreShell.shared(app).shutdown() }
        if let root { try FileManager.default.removeItem(at: root) }
    }

    func testDeepSeekPagesSeparateFromChatAndOtherProviders() throws {
        let before = try usage.months(1)[0]
        XCTAssertEqual(Set(before.keys), ["month", "cloud_chars", "ds_in", "ds_hit", "ds_out", "providers"])
        LLMUsage.add(app.db, provider: "deepseek", prompt: 80, cached: 12, completion: 23)
        let sample: [String: Any] = ["page_count": 1, "pages": [["text": "A", "finish_reason": "length"]],
                                     "usage": ["input_tokens": 350, "output_tokens": 50, "prompt_tokens": 350,
                                               "prompt_cache_hit_tokens": 30, "completion_tokens": 50]]
        usage.recordOCR(sample, provider: "deepseek", simulated: false)
        usage.recordOCR(["page_count": 2, "pages": [["text": "B"], ["text": "C"]]], provider: "deepseek", simulated: false)
        usage.recordOCR(sample, provider: "other", simulated: false)
        let m = try usage.months(1)[0]
        XCTAssertEqual((m["ds_ocr_pages"] as? NSNumber)?.intValue, 3)
        XCTAssertEqual((m["ds_in"] as? NSNumber)?.intValue, 80)
        XCTAssertEqual((m["ds_hit"] as? NSNumber)?.intValue, 12)
        XCTAssertEqual((m["ds_out"] as? NSNumber)?.intValue, 23)
        let other = try XCTUnwrap((m["providers"] as? [String: [String: Any]])?["other"])
        XCTAssertEqual((other["in"] as? NSNumber)?.intValue, 350)
        XCTAssertEqual((other["hit"] as? NSNumber)?.intValue, 30)
        XCTAssertEqual((other["out"] as? NSNumber)?.intValue, 50)
        XCTAssertEqual(LLMUsage.month(app.db).get("ds_ocr_pages").pureInt, 3)
        XCTAssertNil(try usage.month("2000-01")["ds_ocr_pages"])
    }

    func testErrorAndSimulatedResponsesNeverChargeDeepSeek() throws {
        usage.recordOCR(["page_count": 1], provider: "deepseek", simulated: true)
        for bad: [String: Any] in [["error": ["message": "timeout"], "page_count": 1],
                                    ["usage": ["prompt_tokens": 999]], ["page_count": 0],
                                    ["page_count": -1], ["page_count": true], ["page_count": 1.5]] {
            usage.recordOCR(bad, provider: "deepseek", simulated: false)
        }
        XCTAssertEqual(try app.db.val("SELECT count(*) FROM usage") as? Int64, 0)
        XCTAssertNil(try usage.months(1)[0]["ds_ocr_pages"])
    }

    func testCacheHitBypassesRemoteAndDoesNotChargeAgain() throws {
        let previous = ProcessInfo.processInfo.environment["TWIN_FAKE_ENGINES"]
        setenv("TWIN_FAKE_ENGINES", "", 1)
        defer {
            if let previous { setenv("TWIN_FAKE_ENGINES", previous, 1) }
            else { unsetenv("TWIN_FAKE_ENGINES") }
        }
        let pdf = root.appendingPathComponent("test.pdf")
        var box = CGRect(x: 0, y: 0, width: 300, height: 300)
        let context = try XCTUnwrap(CGContext(pdf as CFURL, mediaBox: &box, nil))
        context.beginPDFPage(nil)
        context.endPDFPage()
        context.closePDF()
        let worker = try NativePDF(app, pdf.path) { _, _, _, _ in
            XCTFail("A cached page should not begin a remote request")
            throw CancellationError()
        }
        XCTAssertFalse(worker.fake)
        let doc = try worker.document()
        let page = try XCTUnwrap(doc.page(at: 0))
        let line = ReadingDocument.Line(id: "1", page: 1, text: "The result was unchanged.",
            x: 0, y: 0, width: 100, height: 10, pageWidth: 300, pageHeight: 300, fontSize: 10)
        try FileManager.default.createDirectory(at: worker.cache, withIntermediateDirectories: true)
        try line.text.write(to: worker.cache.appendingPathComponent("reading-1.txt"), atomically: true, encoding: .utf8)
        usage.recordOCR(["page_count": 1], provider: "deepseek", simulated: false)
        let result = try worker.onePage(page, 1, detected: ([line], "fixture"))
        XCTAssertEqual(result.lines, [line])
        XCTAssertEqual((try usage.months(1)[0]["ds_ocr_pages"] as? NSNumber)?.intValue, 1)
    }

    func testOCRPriceIsOptionalValidatedAndPersistent() throws {
        let prefs = SettingsPrefs(app: app)
        XCTAssertNil(try prefs.all()["price_ocr"])
        func set(_ value: Any) throws {
            _ = try prefs.setMany(["price_ocr": value], order: ["price_ocr"], raw: [:])
        }
        try set(1.75)
        XCTAssertEqual(try SettingsPrefs(app: app).all()["price_ocr"] as? Double, 1.75)
        XCTAssertThrowsError(try set(-1))
        XCTAssertThrowsError(try set(true))
        XCTAssertThrowsError(try set(100001))
        XCTAssertEqual(try prefs.all()["price_ocr"] as? Double, 1.75)
        try set(NSNull())
        XCTAssertTrue(try prefs.all()["price_ocr"] is NSNull)
    }
}
