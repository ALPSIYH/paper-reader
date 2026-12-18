import Foundation
import XCTest
@testable import ReaderCore

final class LocalProductsTests: XCTestCase {
    let fm = FileManager.default
    private func fixture() throws -> (URL, PaperLib, URL) {
        let data = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = data.appendingPathComponent("source/papers/example")
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        try Data(#"{"title":"Original"}"#.utf8).write(to: source.appendingPathComponent("meta.json"))
        let lib = PaperLib(root: data.appendingPathComponent("source").path, cacheDir: nil, localData: data)
        return (data, lib, source)
    }
    func testNewProductsShadowOnlyGeneratedFiles() throws {
        let (data, lib, source) = try fixture()
        defer { try? fm.removeItem(at: data) }
        let id = "example", name = "bilingual_en_zh_20260101.md"
        try Data("original".utf8).write(to: source.appendingPathComponent(name))
        XCTAssertEqual(try lib.bilingualFile(id), source.appendingPathComponent(name).path)
        XCTAssertFalse(try lib.detail(id).hasSummary)
        let generated = try lib.writeDir(id)
        XCTAssertNotEqual(generated, source.path)
        try Data("local".utf8).write(to: URL(fileURLWithPath: generated + "/" + name))
        try Data("题名".utf8).write(to: URL(fileURLWithPath: generated + "/title-zh.txt"))
        try Data("{}".utf8).write(to: URL(fileURLWithPath: generated + "/summary.json"))
        XCTAssertEqual(try lib.summaryPath(id), generated + "/summary.json")
        XCTAssertEqual(try lib.bilingualFile(id), generated + "/" + name)
        XCTAssertTrue(try lib.detail(id).hasSummary)
        XCTAssertEqual(lib.index(force: true).byId[id]?.titleZh, "题名")
        XCTAssertTrue(lib.index().byId[id]?.hasBilingual == true)
        XCTAssertEqual(try String(contentsOf:source.appendingPathComponent(name),encoding:.utf8), "original")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath:source.path).sorted(), [name, "meta.json"])
        XCTAssertNotEqual(LocalProducts(data: data, library: "other").root, lib.products?.root)
        let plain = PaperLib(root: lib.root, cacheDir: nil)
        XCTAssertFalse(try plain.detail(id).hasSummary)
        XCTAssertEqual(try plain.writeDir(id),source.path)
    }
    func testLinksAndUnknownPapersCannotCreateOutput() throws {
        let (data, lib, source) = try fixture()
        defer { try? fm.removeItem(at: data) }
        XCTAssertThrowsError(try lib.writeDir("../other"))
        XCTAssertThrowsError(try lib.writeDir("missing"))
        let dir = try lib.writeDir("example")
        try fm.removeItem(atPath:dir)
        try fm.createSymbolicLink(atPath:dir,withDestinationPath:source.path)
        XCTAssertThrowsError(try lib.writeDir("example"))
        XCTAssertNil(lib.products?.existing("example"))
    }
    func testLockedDraftSurvivesDatabaseFailure() throws {
        let (data, _, _) = try fixture()
        defer { try? fm.removeItem(at:data) }
        let path = data.appendingPathComponent("reader.md").path
        try Data("before".utf8).write(to:URL(fileURLWithPath:path))
        XCTAssertThrowsError(try DraftReplacement.commit(path:path,previous:"before",text:"after") { throw CocoaError(.fileWriteUnknown) })
        XCTAssertEqual(try String(contentsOfFile:path,encoding:.utf8),"before")
        XCTAssertThrowsError(try DraftReplacement.commit(path:path,previous:"outdated",text:"lost") { XCTFail() })
        XCTAssertTrue(DraftReplacement.keepCurrent(previous:"bilingual",proposed:"none",force:true,contents:"before",recordedHash:nil))
        XCTAssertTrue(DraftReplacement.keepCurrent(previous:"bilingual",proposed:"bilingual",force:false,contents:"before",recordedHash:"edited"))
        XCTAssertFalse(DraftReplacement.keepCurrent(previous:"bilingual",proposed:"bilingual",force:true,contents:"before",recordedHash:"edited"))
    }
}
