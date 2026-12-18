import XCTest
import Foundation
@testable import ReaderCore

final class SyncIsolationTests: XCTestCase {
    func testReplayDoesNotDiscardLocalParagraphHistory() {
        let old = #"{"b":44,"b0":42,"t":"original selection","moved":"changed"}"#
        let lost = #"{"b":44,"t":"original selection","moved":"lost"}"#
        XCTAssertEqual(CoreSync.preserveLocalRemap(previous: old, proposed: lost), old)
        for next in [
            #"{"b":44,"t":"original selection"}"#,
            #"{"b":43,"t":"original selection","moved":"lost"}"#,
            #"{"b":44,"t":"new quotation","moved":"lost"}"#,
            #"{"b":44,"t":"original selection","s":"another","moved":"lost"}"#
        ] {
            XCTAssertEqual(CoreSync.preserveLocalRemap(previous: old, proposed: next), next)
        }
        let unverified = #"{"b":44,"t":"original selection","moved":"changed"}"#
        XCTAssertEqual(CoreSync.preserveLocalRemap(previous: unverified, proposed: lost), lost)
        XCTAssertNil(CoreSync.preserveLocalRemap(previous: old, proposed: nil))
    }

    func testLocalProbe() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at:base,withIntermediateDirectories:false)
        defer { try? fm.removeItem(at:base) }
        try Data("reserved".utf8).write(to:base.appendingPathComponent("format.json"))
        try SyncProbe.run(in:base)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath:base.path), ["format.json"])
        XCTAssertEqual(try String(contentsOf: base.appendingPathComponent("format.json"), encoding: .utf8), "reserved")
    }

    func testPrivateICloudProbe() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["READER_RUN_ICLOUD_PROBE"] == "1")
        try SyncProbe.run()
    }
}

extension SyncIsolationTests {
    private func withTempFolder(_ body: (URL) throws -> Void) throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString, isDirectory:true)
        try fm.createDirectory(at:base, withIntermediateDirectories:false)
        defer { try? fm.removeItem(at:base) }
        try body(base)
    }

    func testNextDirectoryIsolationAndRevalidation() throws {
        try withTempFolder { base in
            let folder = NextSyncDestination.child(of:base)
            let target = try NextSyncDestination.inspect(folder,allowNew:true)
            XCTAssertNil(target.token)
            XCTAssertFalse(target.cloud)
            XCTAssertFalse(FileManager.default.fileExists(atPath:folder.path))
            XCTAssertThrowsError(try target.authorize(confirmation: base.path, expected: "new", previous:nil))
            try target.authorize(confirmation:folder.path, expected:"new", previous:nil)
            let id = try target.prepare()
            let db = try CoreDB(path:":memory:")
            try SyncTables.create(db)
            try SyncTables.setCtl(db,"folder",folder.path)
            XCTAssertThrowsError(try NextSyncDestination.verify(folder,db:db))
            try SyncTables.setCtl(db, NextSyncDestination.consentKey, id)
            try NextSyncDestination.verify(folder,db:db)
            let same = try NextSyncDestination.inspect(folder,allowNew:true)
            XCTAssertEqual(id, same.identity)
            XCTAssertThrowsError(try same.authorize(confirmation:folder.path,expected:"new",previous:nil))
            try same.authorize(confirmation:nil,expected:nil,previous:id)
            try same.authorize(confirmation:folder.path,expected:same.token,previous:nil)
            let saved = base.appendingPathComponent("saved")
            try FileManager.default.moveItem(at:folder,to:saved)
            XCTAssertThrowsError(try NextSyncDestination.verify(folder,db:db))
            let replacement = try NextSyncDestination.inspect(folder,allowNew:true)
            let id2 = try replacement.prepare()
            XCTAssertNotEqual(id2,id)
            XCTAssertThrowsError(try NextSyncDestination.verify(folder,db:db))
            XCTAssertThrowsError(try same.prepare())
        }
    }

    func testNextNeverUsesExistingReaderTargets() throws {
        try withTempFolder { base in
            let fm = FileManager.default
            let legacy = PreviewSync.child(of:base)
            try PreviewSync.prepare(legacy)
            XCTAssertThrowsError(try NextSyncDestination.inspect(legacy,allowNew:true))
            XCTAssertThrowsError(try NextSyncDestination.inspect(NextSyncDestination.child(of:legacy),allowNew:true))
            for file in ["reader.db","format.json",".format.json.icloud","papers"] {
                let original = base.appendingPathComponent(file)
                try Data("reserved".utf8).write(to:original)
                XCTAssertThrowsError(try NextSyncDestination.inspect(NextSyncDestination.child(of:base),allowNew:true))
                XCTAssertEqual(try Data(contentsOf:original),Data("reserved".utf8))
                try fm.removeItem(at:original)
            }
            let folder = NextSyncDestination.child(of:base)
            try fm.createSymbolicLink(at:folder,withDestinationURL:legacy)
            XCTAssertThrowsError(try NextSyncDestination.inspect(folder,allowNew:true))
            try fm.removeItem(at:folder)
            try fm.createDirectory(at:folder,withIntermediateDirectories:false)
            XCTAssertThrowsError(try NextSyncDestination.inspect(folder,allowNew:true))
            try PreviewSync.check(legacy)
        }
    }

    func testNextRejectsLinksAndUnverifiedCloud() throws {
        try withTempFolder { base in
            let fm = FileManager.default
            let cloud = base.appendingPathComponent("Mobile Documents")
            try fm.createDirectory(at: cloud, withIntermediateDirectories:false)
            XCTAssertThrowsError(try NextSyncDestination.inspect(NextSyncDestination.child(of:cloud),allowNew:true))
            let folder = NextSyncDestination.child(of:base)
            _ = try NextSyncDestination.inspect(folder,allowNew:true).prepare()
            for node in ["devices","audio","format.json",".format.json.nosync"] {
                let path = folder.appendingPathComponent(node)
                try fm.createSymbolicLink(at:path,withDestinationURL:cloud)
                XCTAssertThrowsError(try NextSyncDestination.inspect(folder,allowNew:false))
                try fm.removeItem(at:path)
            }
            let devices = folder.appendingPathComponent("devices")
            let device = devices.appendingPathComponent("mac00000000000b")
            try fm.createDirectory(at: devices, withIntermediateDirectories:false)
            try fm.createSymbolicLink(at:device,withDestinationURL:cloud)
            XCTAssertThrowsError(try NextSyncDestination.inspect(folder,allowNew:false))
            try fm.removeItem(at:device)
            try fm.createDirectory(at: device, withIntermediateDirectories:false)
            try fm.createSymbolicLink(at:device.appendingPathComponent("snapshot.json"),withDestinationURL:cloud)
            XCTAssertThrowsError(try NextSyncDestination.inspect(folder,allowNew:false))
            try fm.removeItem(at:devices)
            let marker = folder.appendingPathComponent(NextSyncDestination.marker)
            let moved = base.appendingPathComponent("moved")
            try fm.moveItem(at:marker,to:moved)
            try fm.createSymbolicLink(at:marker,withDestinationURL:moved)
            XCTAssertThrowsError(try NextSyncDestination.inspect(folder,allowNew:false))
        }
    }
}
