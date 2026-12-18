import XCTest
import PDFKit
import CoreText
import Foundation
@testable import ReaderCore

final class NativePDFTests: XCTestCase {
    var root: URL!
    var pdf: URL!
    var app: CoreApp!
    let fm = FileManager.default
    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        setenv("TWIN_FAKE_ENGINES", "deepseek,cloud", 1)
        setenv("READER_PAPER_LIBRARY", root.appendingPathComponent("testlibrary").path, 1)
        app = try CoreApp(dataDir: root, dev: true)
        pdf = root.appendingPathComponent("Research.pdf")
        var page = CGRect(x: 0, y: 0, width: 600, height: 800)
        let context = try XCTUnwrap(CGContext(pdf as CFURL, mediaBox: &page, nil))
        for p in 1...3 {
            context.beginPDFPage(nil)
            func draw(_ text: String, _ x: Int, _ y: Int, _ size: CGFloat) {
                let line = NSAttributedString(string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Times-Roman" as CFString, size, nil)])
                context.textPosition = CGPoint(x: x, y: y)
                CTLineDraw(CTLineCreateWithAttributedString(line), context)
            }
            draw(p == 1 ? "Research design and inferences" : "Analysis and conclusions", 48, 706, 18)
            for i in 0..<28 {
                draw("The result for group \(p) was 12.4 percent. This is the evidence in the original sample.", 48, 658-i*20, 11)
            }
            context.endPDFPage()
        }
        context.closePDF()
    }
    override func tearDownWithError() throws {
        if let app { CoreShell.shared(app).shutdown() }
        if let root { try fm.removeItem(at: root) }
    }
    func engine() throws -> NativePDF { try NativePDF(app, pdf.path) { _,_,_,_ in } }

    func testFirstSyncReportsReadyBeforeWorkerRuns() throws {
        let previous = CoreSync.autoRun
        CoreSync.autoRun = false
        defer { CoreSync.autoRun = previous }
        let folder = root.appendingPathComponent("sync-fixture", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let sync = try CoreSync.enable(app, folder: folder)
        defer { try? sync.remove() }
        let status = try CoreSync.status(app)
        XCTAssertEqual(status["state"] as? String, "on")
        XCTAssertEqual(status["folder_state"] as? String, "ready")
    }

    func testEmptyInstallAndRepeatedOpen() throws {
        let count = try app.db.val("SELECT count(*) FROM docs") as? Int64
        XCTAssertEqual(count, 0)
        let again = try CoreApp(dataDir: root, dev: true)
        XCTAssertEqual(try again.db.val("PRAGMA quick_check") as? String, "ok")
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("venv").path))
    }
    func testNativePipelineAndResume() throws {
        let converter = try engine()
        XCTAssertEqual(try converter.raw().count, 3)
        let output = root.appendingPathComponent("first")
        let result = try converter.convert(in: output)
        let draft = try String(contentsOfFile: result.get("md_path").pyStr, encoding: .utf8)
        XCTAssertTrue(draft.contains("<!-- p:2 -->"))
        XCTAssertTrue(draft.contains("12.4"))
        XCTAssertTrue(draft.contains("离线验证"))
        let x = try converter.source(output.appendingPathComponent(PaperDocs.preparedJSON).path)
        XCTAssertEqual(x.pages, 3)
        XCTAssertTrue(x.blocks.allSatisfy { $0.page > 0 && $0.page <= x.pages })
        let before = try fm.contentsOfDirectory(atPath: converter.cache.path)
        _ = try converter.convert(in: root.appendingPathComponent("resume"), existing: output.appendingPathComponent(PaperDocs.preparedJSON).path)
        XCTAssertEqual(before.sorted(), try fm.contentsOfDirectory(atPath: converter.cache.path).sorted())
        let page = try XCTUnwrap(try converter.document().page(at: 0))
        XCTAssertTrue(try NativePDF.snapshot(page).starts(with: [137,80,78,71]))
    }
    func testSameSizeDifferentBytesRejected() throws {
        let converter = try engine()
        let out = root.appendingPathComponent("prepared")
        _ = try converter.prepare(in: out)
        var bytes = try Data(contentsOf: pdf)
        bytes[8] ^= 1
        try bytes.write(to: pdf)
        XCTAssertThrowsError(try converter.verifySource())
        XCTAssertThrowsError(try engine().source(out.appendingPathComponent(PaperDocs.preparedJSON).path))
    }
    func testInterruptedConversionPreservesOldDraftAndFiles() throws {
        let old = root.appendingPathComponent("previous.md")
        let sibling = root.appendingPathComponent("other.txt")
        for f in [old, sibling] { try "保留".write(to: f, atomically: true, encoding: .utf8) }
        let converter = try NativePDF(app, pdf.path) { stage,_,_,_ in if stage == "write" { throw CancellationError() } }
        XCTAssertThrowsError(try converter.publish(root: root, replacing: old))
        for f in [old, sibling] { XCTAssertEqual(try String(contentsOf: f, encoding: .utf8), "保留") }
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: converter.cache.path).contains { $0.hasPrefix("batch-") })
        _ = try engine().publish(root: root, replacing: old)
        XCTAssertTrue(try String(contentsOf: old, encoding: .utf8).contains("离线验证"))
        XCTAssertEqual(try String(contentsOf: sibling, encoding: .utf8), "保留")
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: root.path).contains { $0.hasSuffix(".bak") })
    }
    func testCorruptInput() throws {
        try Data("broken".utf8).write(to: pdf)
        XCTAssertThrowsError(try engine().raw())
        XCTAssertThrowsError(try engine().source(nil))
    }
    func testLegacy() throws {
        let src = try NativePDF.legacy("---\nsource_pdf: example\n---\n\n# Title\n\n<!-- p:4 -->\n\nEvidence.\n\n![Graph](assets/f.png)", 5)
        XCTAssertEqual(src.pages, 5)
        XCTAssertEqual(src.blocks.map(\.page), [1,4,4])
        XCTAssertTrue(try engine().markdown(src, [:]).contains("![Graph](assets/f.png)"))
    }
    func testColumnOrder() {
        var lines: [ReadingDocument.Line] = []
        for n in 0...3 {
            for col in 0...1 {
                let x: Double = col == 0 ? 40 : 315
                lines.append(ReadingDocument.Line(id: "\(col)\(n)", page: 2, text: "Text", x: x, y: Double(650-25*n), width: 230, height: 12, pageWidth: 600, pageHeight: 800, fontSize: 11))
            }
        }
        XCTAssertEqual(ReadingDocument.orderedLines(lines).map(\.id), ["00","01","02","03","10","11","12","13"])
    }
    func testNumericAndStatisticalSymbols() throws {
        XCTAssertTrue(NativePDF.suspicious("The result was 1(57) = 3.2"))
        XCTAssertTrue(NativePDF.suspicious("The result was i(57) = 5.39"))
        XCTAssertFalse(NativePDF.suspicious("The result was t(57) = 3.2"))
        XCTAssertTrue(NativePDF.suspicious("t, (57) = 16.21"))
        XCTAssertFalse(NativePDF.validNumbers("2.4 2.4", "2.4 2.4", "2.4"))
        let block = ReadingBlock(id: "a", page: 1, original: "The result was 12.4 percent.")
        for wrong in [#"{"translations":[{"id":"x","zh":"结果为12.4%。"}]}"#, #"{"translations":[{"id":"a","zh":"结果为12.6%。"}]}"#, #"{"translations":[{"id":"a","zh":"结果为12.4%和3%。"}]}"#] {
            XCTAssertThrowsError(try NativePDF.validated(Data(wrong.utf8), blocks: [block]))
        }
    }
    func testCoverDoesNotStartReferences() {
        let blocks = [ReadingBlock(id:"1", page:1, original:"REFERENCES", kind:"heading"), ReadingBlock(id:"2", page:2, original:"Evidence", kind:"reference")]
        XCTAssertEqual(NativePDF.contextualize(blocks, pages:14).last?.kind, "paragraph")
    }
}

extension NativePDFTests {
    func testCollectionKeepsIdentityAndNote() throws {
        let store = CoreCollections(app)
        let row = try store.create(.from(["name":"示例","kind":"list","note":"保留我的说明"]))
        let id = try XCTUnwrap(row["id"] as? String)
        for kind in ["topic","project","list"] {
            let patched = try store.patch(id, .from(["kind":kind]))
            XCTAssertEqual(patched["id"] as? String, id)
            XCTAssertEqual(patched["kind"] as? String, kind)
            XCTAssertEqual(patched["note"] as? String, "保留我的说明")
        }
        XCTAssertEqual(try store.list().filter { $0["id"] as? String == id }.count, 1)
    }

    func testReadOnlySamplesIfProvided() throws {
        guard let files = ProcessInfo.processInfo.environment["READER_TEST_SAMPLES"] else { return }
        for (i, spec) in files.split(separator: "\n").enumerated() {
            let pair = spec.split(separator: "|", maxSplits: 1)
            let page = try XCTUnwrap(Int(pair[0]))
            let engine = try NativePDF(app, String(pair[1])) { _,_,_,_ in }
            let doc = try engine.document()
            if page == 0 {
                let src = try engine.source(nil)
                XCTAssertTrue(!src.blocks.isEmpty)
                print("SAMPLE \(i) pages=\(src.pages) blocks=\(src.blocks.count) warnings=\(src.warnings.count)")
            } else {
                let original = try XCTUnwrap(doc.page(at: page-1))
                _ = try NativePDF.snapshot(original)
                let lines: [ReadingDocument.Line]
                do { let reading = try NativePDF.local(original, page); lines = reading.lines; print("SAMPLE \(i) engine=\(reading.engine)") }
                catch { XCTFail("SAMPLE \(i) Local engine failed: \(error)"); continue }
                XCTAssertFalse(lines.isEmpty)
                let text = lines.map(\.text).joined(separator: " ")
                let stats = lines.prefix(5).map { "\(Int($0.x)),\(Int($0.y)),\(Int($0.width)),\(Int($0.pageWidth)),\(Int($0.pageHeight))" }
                print("SAMPLE \(i) bounds=\(stats)")
                let sides = lines.filter { $0.width > $0.pageWidth*0.24 && $0.width < $0.pageWidth*0.49 && $0.y > $0.pageHeight*0.1 && $0.y < $0.pageHeight*0.9 }.map { $0.x < $0.pageWidth * 0.45 }
                let changes = zip(sides, sides.dropFirst()).filter { $0 != $1 }.count
                if !sides.isEmpty { XCTAssertLessThanOrEqual(changes, 1) }
                print("SAMPLE \(i) columns=\(changes) left=\(sides.filter{$0}.count) right=\(sides.filter{!$0}.count)")
                if let r = text.range(of: #"\(\s*57\s*\)"#, options:.regularExpression) {
                    print("SAMPLE STAT " + text[..<r.lowerBound].suffix(3) + text[r.lowerBound...].prefix(13))
                }
                print("SAMPLE \(i) lines=\(lines.count) statWarning=\(NativePDF.suspicious(text)) correctT=\(text.contains("t(57)"))")
            }
            try engine.verifySource()
        }
    }
}

extension NativePDFTests {
    func testSharedAACRoundTripAndPause() throws {
        let original = SynthAudio.fakeWav("An audio sample. A second sentence.")
        let name = CoreSpeech.fileName(recipe:"deadbeef",text:"An audio sample. A second sentence.")
        let src = root.appendingPathComponent("local.wav")
        try original.write(to: src)
        let file = try XCTUnwrap(SharedAudio.target(root, name:name))
        XCTAssertNil(SharedAudio.target(root, name:"../x.wav"))
        XCTAssertNotEqual(file, SharedAudio.target(root, name:CoreSpeech.fileName(recipe:"deadbeef",text:"Changed")))
        XCTAssertNil(try app.sharedAudio.read(app, name:name))
        try SharedAudio.encode(src, to:file)
        let first = try Data(contentsOf:file)
        XCTAssertLessThan(first.count, original.count)
        try SharedAudio.encode(src, to:file)
        XCTAssertEqual(first, try Data(contentsOf:file))
        let restored = try SharedAudio.decode(file)
        let left = try XCTUnwrap(SynthAudio.samples(original)), right = try XCTUnwrap(SynthAudio.samples(restored))
        XCTAssertEqual(Double(left.count), Double(right.count), accuracy:4096)
        XCTAssertEqual(try Data(contentsOf:src), original)
        try SyncTables.create(app.db)
        app.sync = CoreSync(app)
        try SyncTables.setCtl(app.db, "state", "on")
        try SyncTables.setCtl(app.db, "folder", root.path)
        XCTAssertNil(try app.sharedAudio.read(app, name:name))
        try SyncTables.setCtl(app.db, "audio_enabled", "1")
        XCTAssertNotNil(try app.sharedAudio.read(app, name:name))
        XCTAssertEqual(app.sharedAudio.stats()["hits"], 1)
        try app.sync?.pause()
        XCTAssertNil(try app.sharedAudio.read(app, name:name))
        try SyncTables.setCtl(app.db, "state", "on")
        try Data("broken".utf8).write(to:file)
        XCTAssertThrowsError(try app.sharedAudio.read(app, name:name))
        try app.sync?.pause()
        try app.sync?.remove()
        XCTAssertNil(try SyncTables.ctl(app.db, "audio_enabled"))
        XCTAssertTrue(fm.fileExists(atPath: file.path))
    }
}

extension NativePDFTests {
    func testOfflineSchedulerUsesSharedBeforeCloudAndDoesNotSynthesizeMisses() throws {
        let scheduler = CoreSynth.shared(app)
        defer { scheduler.stop() }
        let voice = try XCTUnwrap(SpeechCatalog.service(app).voices.first)
        let text = "An audio sample. A second sentence."
        let rid = try scheduler.speech.currentRecipe("plus",voice,"cloud")
        let name = CoreSpeech.fileName(recipe:rid,text:text)
        let src = root.appendingPathComponent("local.wav")
        try SynthAudio.fakeWav(text).write(to:src)
        let file = try XCTUnwrap(SharedAudio.target(root,name:name))
        try SharedAudio.encode(src,to:file)
        try SyncTables.create(app.db)
        app.sync = CoreSync(app)
        try SyncTables.setCtl(app.db,"state","on")
        try SyncTables.setCtl(app.db,"folder",root.path)
        let absent = try scheduler.docs.sync { try scheduler.request("Different content","plus",voice,"cloud",prio:0,origin:"test") }
        let hit = try scheduler.docs.sync { try scheduler.request(text,"plus",voice,"cloud",prio:0,origin:"test") }
        XCTAssertFalse(try scheduler.restoreSharedOnly())
        try SyncTables.setCtl(app.db,"audio_enabled","1")
        XCTAssertTrue(try scheduler.restoreSharedOnly())
        XCTAssertTrue(hit.wait(1))
        XCTAssertEqual(hit.state,"done")
        XCTAssertEqual(hit.name,name)
        XCTAssertTrue(try scheduler.speech.playable(text,"plus",voice,"cloud").usable)
        let forced = try scheduler.docs.sync { try scheduler.request(text,"plus",voice,"cloud",prio:0,origin:"redo",force:true) }
        XCTAssertFalse(try scheduler.restoreSharedOnly())
        XCTAssertNil(forced.state)
        XCTAssertNil(absent.state)
        XCTAssertEqual(app.sharedAudio.stats()["hits"],1)
        try app.sync?.pause()
    }

    func testBookRangeValidationAndIdempotence() throws {
        XCTAssertThrowsError(try BookIntake.parse("1-2 A\n2-3 B", pages:3))
        XCTAssertThrowsError(try BookIntake.parse("1-5 A", pages:3))
        let ch = try BookIntake.parse("1-1 A\n2-3 B", pages:3)
        let parent = root.appendingPathComponent("papers/f_test")
        try fm.createDirectory(at:parent, withIntermediateDirectories:true)
        try Data(#"{"title":"Title"}"#.utf8).write(to:parent.appendingPathComponent("meta.json"))
        let dir = parent.deletingLastPathComponent()
        for _ in 0...1 { XCTAssertEqual(try BookIntake.install(dir:dir, book:"f_test", chapters:ch, digest:"abc"), 2) }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath:dir.path).filter { $0.hasPrefix("ch_") }.count, 2)
        XCTAssertThrowsError(try BookIntake.install(dir:dir, book:"f_test", chapters:ch, digest:"def"))
    }
}

extension NativePDFTests {
    func testBookEndpoint() async throws {
        let home = root.appendingPathComponent("library-data")
        let folder = root.appendingPathComponent("folder")
        for url in [home,folder] { try fm.createDirectory(at:url,withIntermediateDirectories:true) }
        let book = folder.appendingPathComponent("Book.pdf")
        try fm.copyItem(at:pdf,to:book)
        let original = try NativePDF.hash(book)
        let cfg = ["library_kind":"folder","pdf_folder_root":folder.path]
        try JSONEncoder().encode(cfg).write(to:home.appendingPathComponent("tts_config.json"))
        unsetenv("READER_PAPER_LIBRARY")
        let a = try CoreApp(dataDir:home,dev:true)
        defer { CoreShell.shared(a).shutdown() }
        let backend = LocalBackend()
        CoreRoutes.registerLibrary(backend,a)
        func post(_ data: [String:String]) async throws -> [String:Any] {
            var q = BackendRequest("POST","library/chapters")
            q.body = try JSONEncoder().encode(data)
            q.contentType = "application/json"
            let r = try await backend.send(q)
            let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with:r.body) as? [String:Any])
            XCTAssertEqual(r.status,200, obj["error"] as? String ?? "")
            return obj
        }
        let plan = try await post(["path":book.path])
        XCTAssertEqual(plan["pages"] as? Int,3)
        let result = try await post(["path":book.path,"sha256":original,"chapters":"1-1 Introduction\n2-3 Evidence"])
        XCTAssertEqual(result["chapters"] as? Int,2)
        let lib = PaperDocs(app:a).lib
        let rows = lib.index(force:true).papers.filter { $0.type == "book_chapter" }.sorted { $0.chapterIdx < $1.chapterIdx }
        XCTAssertEqual(rows.map { $0.chapterIdx }, [0,1])
        XCTAssertTrue(rows.first?.source.contains("第 1 章") == true)
        let chapter = try XCTUnwrap(lib.index(force:true).papers.first { $0.type == "book_chapter" })
        let file = try XCTUnwrap(try lib.pdfPath(chapter.id))
        XCTAssertTrue([1,2].contains(PDFDocument(url:URL(fileURLWithPath:file))?.pageCount ?? -1))
        XCTAssertEqual(try NativePDF.hash(book), original)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath:folder.path),["Book.pdf"])
    }
}

extension NativePDFTests {
    func testPartialOCRCannotEnterTextCache() throws {
        let partial = ["pages": [["text": "The first half", "finish_reason": "length"]]]
        let legacy = ["pages": [["text": "Legacy"]]]
        let full = ["pages": [["text": "Complete", "finish_reason": "stop"]]]
        XCTAssertThrowsError(try NativePDF.completePage(partial, number: 2, deepSeek: true))
        XCTAssertThrowsError(try NativePDF.completePage(partial, number: 2, deepSeek: false))
        XCTAssertThrowsError(try NativePDF.completePage(legacy, number: 2, deepSeek: true))
        XCTAssertEqual(try NativePDF.completePage(legacy, number: 2, deepSeek: false), "Legacy")
        XCTAssertEqual(try NativePDF.completePage(full, number: 2, deepSeek: true), "Complete")
    }

    func testTeXDisplayRequiresAnIntactSecondReading() {
        let local = "t(57) = 5.39\n63.2% to 71.6%"
        let remote = "\\[\n\\mathrm{t} (5 7) = 5. 3 9\n\\]\n" + #"\(63.2\%\) to \(71.6\%\)"#
        let plain = NativePDF.comparableReading(remote, local: local)
        XCTAssertEqual(plain, "t(57)=5.39\n63.2% to 71.6%")
        XCTAssertTrue(NativePDF.validNumbers(local, plain, local))
        for (old, new) in [("5 7","5 8"), ("3 9","3 8"), ("= 5","= -5"), (#"63.2\%"#, "63.2")] {
            let bad = remote.replacingOccurrences(of: old, with: new)
            XCTAssertFalse(NativePDF.validNumbers(local, NativePDF.comparableReading(bad, local: local), local))
        }
        let table = #"5 7 5. 3 9 \[5 7\]"#
        XCTAssertEqual(NativePDF.comparableReading(table, local: local), table)
        for ambiguous in ["t(5 7) = 5.39", "1(57) = 5.39", "t(57) = 5.3 9", "t(57) = 5.39%"] {
            XCTAssertTrue(NativePDF.comparableReading(remote, local: ambiguous).contains(#"\mathrm{t}"#))
        }
    }

    func testNumbersRequireBothReadings() throws {
        for result in ["", "5.39", "6.39", "5.39 6.39"] {
            XCTAssertFalse(NativePDF.validNumbers("5.39", "6.39", result))
        }
        XCTAssertFalse(NativePDF.validNumbers("−5.39%", "−5.39%", "5.39%"))
        XCTAssertFalse(NativePDF.validNumbers("- 5.39%", "- 5.39%", "5.39%"))
        XCTAssertFalse(NativePDF.validNumbers("共15%", "共15%", "共15"))
        XCTAssertTrue(NativePDF.validNumbers("共１５％", "共15%", "共15%"))
        XCTAssertTrue(NativePDF.validNumbers("1(57) = 5.39", "t(57) = 5.39", "t(57) = 5.39"))
        let b = ReadingBlock(id:"a",page:1,original:"The result was 12.4 percent.")
        for target in ["结果为12.4%。","结果为百分之12.4。"] {
            let data = try JSONEncoder().encode(NativePDF.Response(translations: [.init(id:"a",zh:target)]))
            XCTAssertEqual(try NativePDF.validated(data,blocks:[b])["a"],target)
        }
        XCTAssertFalse(NativePDF.acceptsProof("a", original: "A longer line of text", remote: "a"))
    }

    func testPageNumberIsNotBody() throws {
        let original = try XCTUnwrap(PDFDocument(url:pdf))
        let pageNumber = root.appendingPathComponent("p2.pdf")
        var box = CGRect(x:0,y:0,width:600,height:800)
        let ctx = try XCTUnwrap(CGContext(pageNumber as CFURL, mediaBox:&box,nil))
        ctx.beginPDFPage(nil)
        let font = CTFontCreateWithName("Times-Roman" as CFString, 11, nil)
        ctx.textPosition = CGPoint(x:300,y:20)
        CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string:"2",attributes:[NSAttributedString.Key(kCTFontAttributeName as String):font])), ctx)
        ctx.endPDFPage()
        ctx.closePDF()
        let second = try XCTUnwrap(PDFDocument(url:pageNumber)?.page(at:0))
        original.removePage(at:1)
        original.insert(second, at:1)
        let mixed = root.appendingPathComponent("mixed.pdf")
        XCTAssertTrue(original.write(to:mixed))
        let converter = try NativePDF(app,mixed.path) { stage,_,_,_ in XCTAssertNotEqual(stage,"ocr") }
        let result = try converter.prepare(in:root.appendingPathComponent("mixed"))
        XCTAssertEqual(result.images[2],"p2.png")
        XCTAssertTrue(result.warnings.contains { $0.contains("第 2 页") })
        XCTAssertEqual(Set(result.blocks.map(\.page)),[1,2,3])
    }
}

extension NativePDFTests {
    func testSparseUnreadablePageProtectsDraft() throws {
        let scan = root.appendingPathComponent("unreadable.pdf")
        var box = CGRect(x:0,y:0,width:600,height:800)
        let ctx = try XCTUnwrap(CGContext(scan as CFURL,mediaBox:&box,nil))
        ctx.beginPDFPage(nil)
        ctx.setFillColor(gray: 0.1,alpha:1)
        ctx.fill(CGRect(x:50,y:250,width:450,height:220))
        ctx.endPDFPage()
        ctx.closePDF()
        let original = root.appendingPathComponent("previous.md")
        try "保留".write(to:original,atomically:true,encoding:.utf8)
        let converter = try NativePDF(app,scan.path) { stage,_,_,_ in XCTAssertNotEqual(stage,"ocr") }
        XCTAssertThrowsError(try converter.publish(root:root,replacing:original)) { error in
            XCTAssertTrue((error as? ApiError)?.message.contains("第 1 页") == true)
        }
        XCTAssertEqual(try String(contentsOf:original,encoding:.utf8),"保留")
    }
}
