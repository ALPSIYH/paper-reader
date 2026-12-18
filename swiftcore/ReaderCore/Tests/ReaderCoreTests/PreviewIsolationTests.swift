import XCTest
import Foundation
@testable import ReaderCore

final class PreviewIsolationTests: XCTestCase {
    let fm = FileManager.default
    var base: URL!
    override func setUpWithError() throws {
        base = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: base, withIntermediateDirectories: false)
    }
    override func tearDownWithError() throws { try fm.removeItem(at: base) }

    func testNewPreviewSyncAndResume() throws {
        let child = PreviewSync.child(of: base)
        XCTAssertThrowsError(try PreviewSync.check(child))
        try PreviewSync.prepare(child)
        try PreviewSync.check(child)
        try PreviewSync.prepare(child)
        let moved = base.appendingPathComponent("renamed")
        try fm.moveItem(at: child, to: moved)
        try fm.createSymbolicLink(at: child, withDestinationURL: moved)
        XCTAssertThrowsError(try PreviewSync.check(child))
        XCTAssertThrowsError(try PreviewSync.prepare(child))
    }

    func testRejectsRealAndUntaggedFolders() throws {
        let child = PreviewSync.child(of: base)
        try Data().write(to: base.appendingPathComponent("format.json"))
        XCTAssertThrowsError(try PreviewSync.prepare(child))
        XCTAssertFalse(fm.fileExists(atPath: child.path))
        try fm.removeItem(at: base.appendingPathComponent("format.json"))
        try fm.createDirectory(at: child, withIntermediateDirectories: false)
        XCTAssertThrowsError(try PreviewSync.prepare(child))
        XCTAssertThrowsError(try PreviewSync.check(child))
        XCTAssertThrowsError(try PreviewSync.prepare(PreviewSync.child(of: base.appendingPathComponent("Mobile Documents"))))
    }

    func testShadowLibraryOnly() throws {
        let pdf = base.appendingPathComponent("bookdir")
        let data = base.appendingPathComponent("local")
        let root = FolderLibrary.shadowRoot(data, pdf.path)
        XCTAssertTrue(FolderLibrary.localIndex(root, data: data, folder: pdf.path))
        XCTAssertFalse(FolderLibrary.localIndex(pdf.path, data: data, folder: nil))
        XCTAssertFalse(FolderLibrary.localIndex(pdf.path, data: data, folder: pdf.path))
        try fm.createDirectory(at: pdf, withIntermediateDirectories: false)
        try fm.createDirectory(at: data, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: data.appendingPathComponent("folder-library"), withDestinationURL: pdf)
        XCTAssertFalse(FolderLibrary.localIndex(root, data: data, folder: pdf.path))
    }
}
