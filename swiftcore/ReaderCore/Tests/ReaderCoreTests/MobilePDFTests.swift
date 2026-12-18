import Foundation
import XCTest
@testable import ReaderCore

extension NativePDFTests {
    func testPhoneRecognizesFromCheckedPagesAndRestoresLayoutWithoutBilling() async throws {
        let mobile = try MobileReaderCore(directory: root.appendingPathComponent("phone"), development: true)
        defer { CoreShell.shared(mobile.app).shutdown() }
        let native = try NativePDF(mobile.app, pdf.path) { _,_,_,_ in }
        let fixture = try ReadingDocument.extractNative(pdfURL: pdf)
        let lines = Dictionary(grouping: fixture.contentLines, by: \.page)
        try fm.createDirectory(at: native.cache, withIntermediateDirectories: true)
        for (number, page) in lines {
            let cached = NativePDF.OCRPage(lines: page, warning: number == 1 ? "verify page 1" : nil, engine: "fixture")
            try JSONEncoder().encode(cached).write(to: native.cache.appendingPathComponent("checked-v3-page-\(number).json"))
        }
        let noCharge: MobileReaderCore.PDFUsageHandler = { _ in XCTFail("A cached or simulated response must not be charged") }
        let sidecar = root.appendingPathComponent("checked.json")
        let data = try await mobile.recognize(pdf, expectedHash: native.digest, usage: noCharge) { _,_,_ in }
        try data.write(to: sidecar)
        let parsed = try XCTUnwrap(ReadingDocument.recognizedInput(from: sidecar, sourceHash: native.digest))
        XCTAssertEqual(parsed.pageCount, 3)
        XCTAssertTrue(parsed.warnings.contains("verify page 1"))
        XCTAssertThrowsError(try ReadingDocument.recognizedInput(from: sidecar, sourceHash: "stale"))
        let folder = root.appendingPathComponent("result")
        for _ in 0..<2 {
            let result = try await mobile.convert(pdf, workFolder: folder, translate: true, expectedHash: native.digest,
                                                  recognizedFile: sidecar, usage: noCharge) { _,_,_ in }
            XCTAssertEqual(try JSONDecoder().decode([ReadingBlock].self, from: result.blocks), parsed.blocks)
            XCTAssertFalse(result.translations.isEmpty)
            XCTAssertTrue(result.markdown.contains("12.4"))
        }
        XCTAssertEqual(try mobile.app.db.val("SELECT count(*) FROM usage") as? Int64, 0)
    }

    func testPhoneRestoresV1OCRAndExportsTableWithoutChangingSource() async throws {
        let mobile = try MobileReaderCore(directory: root.appendingPathComponent("phone"), development: true)
        defer { CoreShell.shared(mobile.app).shutdown() }
        let hash = try NativePDF.hash(pdf)
        let sidecar = root.appendingPathComponent("prior.json")
        let old: [String:Any] = ["version": 1, "complete": true, "sourceHash": hash, "pageCount": 3,
            "pages": [["page":"1", "text":"Prior text."], ["page":"2", "text":"|Group|N|\n|---|---|\n|A|25|"], ["page":"3", "text":"End."]]]
        try JSONSerialization.data(withJSONObject: old).write(to: sidecar)
        let folder = root.appendingPathComponent("stage")
        let converted = try await mobile.convert(pdf, workFolder: folder, translate: false, expectedHash: hash,
                                                 recognizedFile: sidecar, usage: { _ in XCTFail("Unexpected invoice") }) { _,_,_ in }
        XCTAssertEqual(converted.images[2], "p2.png")
        XCTAssertTrue(converted.markdown.contains("Prior text."))
        XCTAssertTrue(converted.markdown.contains("](assets/p2.png)"))
        XCTAssertTrue(try Data(contentsOf: folder.appendingPathComponent("assets/p2.png")).starts(with: [137,80,78,71]))
        XCTAssertEqual(try NativePDF.hash(pdf), hash)
    }

    func testPhoneRejectsBadCacheRatherThanGeneratingOrRebilling() async throws {
        let mobile = try MobileReaderCore(directory: root.appendingPathComponent("bad"), development: true)
        defer { CoreShell.shared(mobile.app).shutdown() }
        let digest = try NativePDF.hash(pdf), sidecar = root.appendingPathComponent("corrupt.json")
        let original = ReadingBlock(id: "duplicated", page: 1, original: "Synthetic")
        let checked = ReadingDocument.CheckedOCR(sourceHash: digest, pageCount: 1,
            pages: [["page":"1", "text":"Synthetic"]], blocks: [original, original], warnings: [])
        try JSONEncoder().encode(checked).write(to: sidecar)
        XCTAssertThrowsError(try ReadingDocument.recognizedInput(from: sidecar, sourceHash: digest))
        do {
            _ = try await mobile.convert(pdf, workFolder: root, translate: true, expectedHash: digest,
                                         recognizedFile: sidecar, usage: { _ in XCTFail("Unexpected invoice") }) { _,_,_ in }
            XCTFail("Invalid OCR must stop conversion")
        } catch is ReadingDocument.StructureError {}
    }

    func testPhoneBillsPagesAndTokensSeparately() throws {
        let usage = SettingsUsage(db: app.db)
        let sample: [String:Any] = ["page_count": 2, "usage": ["prompt_tokens": 18, "prompt_cache_hit_tokens": 5, "completion_tokens": 12]]
        XCTAssertEqual(usage.recordOCR(sample, provider: "deepseek", simulated: false), .init(service: "deepseek", ocrPages: 2))
        XCTAssertNil(usage.recordOCR(sample, provider: "deepseek", simulated: true))
        XCTAssertEqual(usage.recordOCR(sample, provider: "other", simulated: false),
                       .init(service: "other", input: 18, cached: 5, output: 12))
    }
}

extension NativePDFTests {
    func testCancellationStillDrainsExactlyTheSuccessfulResponses() async throws {
        actor Receipts {
            var events: [ReaderPDFUsage] = []
            func add(_ event: ReaderPDFUsage) { events.append(event) }
        }
        let receipts = Receipts()
        let pages = ReaderPDFUsage(service: "deepseek", ocrPages: 1)
        let tokens = ReaderPDFUsage(service: "deepseek", input: 55, cached: 6, output: 21)
        let job = Task<Void, Error> {
            try await ReaderPDFUsage.recording(to: { await receipts.add($0) }) { record in
                record(pages)
                record(tokens)
                withUnsafeCurrentTask { $0?.cancel() }
                try Task.checkCancellation()
            }
        }
        do { try await job.value; XCTFail("Job was not cancelled") }
        catch is CancellationError {}
        let saved = await receipts.events
        XCTAssertEqual(saved, [pages, tokens])
    }
}
