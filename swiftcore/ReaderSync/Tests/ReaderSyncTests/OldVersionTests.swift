import XCTest
@testable import ReaderSync

/// 条文 4.5：旧版程序不认得的记录留在原设备的文件里，重写快照也不抹掉
final class OldVersionTests: XCTestCase {
    func test旧版重写快照_新版写在里面的类还在() throws {
        let temp = try TempFolder(), w = Disk(Device("mac00000000000a"), temp.url.appendingPathComponent("同步")), id = w.d.id
        try w.start(ten)
        try w.w.write(SyncKey("flag", "paper:a", "v"), ["color": "red"], at: ten + 1); try w.write(ten + 1)
        // 新版写的快照：多一个不认得的类、一个不认得的字段、一条新格式的行（含小数与真假）。只在快照里，变更文件里没有
        let extra = ["{\"c\":\"prod\",\"d\":\"\(id)\",\"f\":\"made\",\"k\":\"x\",\"n\":2,\"t\":5,\"v\":1,\"val\":{\"x\":1}}",
                     "{\"c\":\"doc\",\"d\":\"\(id)\",\"f\":\"later\",\"k\":\"paper:a\",\"n\":3,\"t\":5,\"v\":1,\"val\":{\"x\":1}}",
                     "{\"c\":\"flag\",\"k\":\"paper:b\",\"f\":\"v\",\"v\":2,\"whole\":[true,1.50,null,\"]}\"]}"]
        let flag = "{\"c\":\"flag\",\"d\":\"\(id)\",\"f\":\"v\",\"k\":\"paper:a\",\"n\":1,\"t\":\(ten + 1),\"v\":1,\"val\":{\"color\":\"red\"}}"
        try w.put("snapshot.json", Array("{\"at\":1,\"count\":4,\"d\":\"\(id)\",\"items\":[\(([flag] + extra).joined(separator: " , "))],\"through\":3,\"v\":1}".utf8))
        for (i, now) in [ten + 20 * day, ten + 50 * day].enumerated() {           // 换月后第一次写出，快照重写
            try w.w.write(SyncKey("flag", "paper:a", "v"), ["color": .str("色\(i)")], at: now)
            XCTAssertTrue(try w.write(now).snapshot)
            let text = String(decoding: try w.bytes("snapshot.json"), as: UTF8.self)
            for e in extra { XCTAssertEqual(text.components(separatedBy: e).count, 2, "第 \(i) 次：\(e)") }
            XCTAssertEqual(try w.snapshotBody()["count"], 4)
        }
        XCTAssertEqual(w.store.allHeld(), [])
    }
    /// 快照整份是新版的格式：不动它，已标为写出的也全部写进变更文件；平时写出照常
    func test自己的快照是较新的格式_不重写_全部写进变更文件() throws {
        let temp = try TempFolder(), w = Disk(Device("mac00000000000a"), temp.url.appendingPathComponent("同步")), key = SyncKey("flag", "paper:a", "v")
        try w.w.write(key, ["color": "red"], at: ten); try w.start(ten)
        let newer = Array("{\"v\":2,\"rest\":[1.5]}".utf8)
        try w.put("snapshot.json", newer)
        let out = try w.start(ten + 1)
        XCTAssertFalse(out.snapshot); XCTAssertEqual(out.lines, 1); XCTAssertEqual(try w.bytes("snapshot.json"), newer)
        try w.w.write(key, ["color": "blue"], at: ten + 40 * day)
        let next = try w.write(ten + 40 * day)
        XCTAssertEqual(next.lines, 1); XCTAssertFalse(next.snapshot); XCTAssertEqual(try w.bytes("snapshot.json"), newer)
        let other = Disk(Device("ios00000000000b"), w.root)
        try other.read()
        XCTAssertEqual(other.store.item(key)?.record.val, ["color": "blue"])
    }
    /// 自己的快照被系统移出本机：看不到里面有没有不认得的，不重写，但要请求下载；回来之后照写
    func test自己的快照没有下载_不重写而请求下载_回来后照写() throws {
        let temp = try TempFolder(), w = Disk(Device("mac00000000000a"), temp.url.appendingPathComponent("同步")), key = SyncKey("flag", "paper:a", "v")
        try w.start(ten)
        let name = w.d.id + "/snapshot.json", old = try w.bytes("snapshot.json")
        w.cloud.states[name] = .absent
        try w.w.write(key, ["color": "red"], at: ten + 40 * day)
        let out = try w.write(ten + 40 * day)
        XCTAssertEqual(out.lines, 1); XCTAssertFalse(out.snapshot); XCTAssertEqual(try w.bytes("snapshot.json"), old)
        XCTAssertTrue(w.cloud.requested.contains(name))
        w.cloud.states[name] = nil
        try w.w.write(key, ["color": "blue"], at: ten + 80 * day)
        XCTAssertTrue(try w.write(ten + 80 * day).snapshot)
        XCTAssertEqual(try w.snapshotBody()["count"], 1)
    }
}
