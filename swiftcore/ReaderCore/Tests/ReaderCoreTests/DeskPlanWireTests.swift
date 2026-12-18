import XCTest
import ReaderSync
@testable import ReaderCore

final class DeskPlanWireTests: XCTestCase {
    func testPlanIsSeparateAndMergesOfflineEdits() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func app(_ name: String) throws -> CoreApp {
            let url = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let core = try CoreApp(dataDir: url, dev: true)
            try SyncTables.create(core.db)
            return core
        }
        let mac = try app("desktop"), phone = try app("phone")
        let plan = CorePlaylists.deskPlanID
        let api = CorePlaylists.shared(mac)
        let parts: [(String,PJ)] = [("group",.str("阅读桌")), ("title",.str("待读")), ("en",.str(""))]
        _ = try api.create(.obj(parts))
        _ = try api.create(.obj(parts + [("reading_desk", .bool(true))]))
        XCTAssertEqual(try mac.db.all("SELECT * FROM playlists").count, 2)
        XCTAssertNotNil(try mac.db.one("SELECT id FROM playlists WHERE id=?", [plan]))
        let left = SyncTableStore(mac.db), right = SyncTableStore(phone.db)
        let d1 = SyncID.newDevice(.mac), d2 = SyncID.newDevice(.ios)
        let a = SyncID.paper("A"), b = SyncID.paper("B"), c = SyncID.paper("C")
        func send(_ from: SyncTableStore, _ to: SyncTableStore) throws {
            _ = try to.receive(from.unwritten().map(\.record))
            for item in try to.pending() { try to.land(item.record) }
        }
        for (store, device, member) in [(left,d1,a),(right,d2,b)] {
            let writer = SyncRecorder(store, device: device)
            try writer.write(SyncKey("list",plan,"made"), ["created":1], at: 1)
            try writer.write(SyncKey("list",plan,"name"), ["name":"阅读桌｜待读"], at: 1)
            try writer.addMember(plan, member, added: 2, at: 2)
        }
        try send(left,right); try send(right,left)
        XCTAssertEqual(Set(try SyncMerge.order(plan,in:SyncView(left))),Set([a,b]))
        try SyncRecorder(left,device:d1).addMember(plan,c,added:3,at:3)
        try send(left,right)
        try SyncRecorder(right,device:d2).reorder(plan,[c,b,a],at:4)
        try send(right,left)
        XCTAssertEqual(try SyncMerge.order(plan,in:SyncView(left)),[c,b,a])
        try SyncRecorder(left,device:d1).removeMember(plan,b,at:5)
        try send(left,right); try send(right,left)
        XCTAssertEqual(try SyncMerge.order(plan,in:SyncView(right)),[c,a])
        XCTAssertEqual(try SyncMerge.order(plan,in:SyncView(left)),[c,a])
    }
}
