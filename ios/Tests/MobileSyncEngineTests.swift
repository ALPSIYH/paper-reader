// 独立运行，只使用新的临时目录。Mac 一侧走 ReaderSync 的公开 SyncRecorder/SyncLog 接口。
import Foundation
import CryptoKit
import ReaderSync
#if READER_MAC_SYNC
@testable import ReaderCore
#endif

@main
struct MobileSyncEngineTests {
    private struct Stop: Error {}
    private static func check(_ test: @autoclosure () throws -> Bool, line: Int = #line) throws {
        if try !test() { fatalError("MobileSyncEngineTests 第 \(line) 行检查失败") }
    }

    static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("ReaderSync-" + UUID().uuidString)
        let db = root.appendingPathComponent("phone.sqlite3")
        let folder = root.appendingPathComponent("PaperReader-Open-Sync")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let marker = folder.appendingPathComponent("reader-next-v1.txt")
        let prefix = "io.github.alpsiyh.paperreader.mac/"
        #if READER_MAC_SYNC
        try SyncProbe.run(in: root)
        let first = try NextSyncDestination.inspect(folder, allowNew: true)
        let token = try first.prepare()
        let identity = try Data(contentsOf: marker)
        let dbMac = try CoreDB(path: ":memory:")
        try SyncTables.create(dbMac)
        try SyncTables.setCtl(dbMac, "folder", folder.path)
        try SyncTables.setCtl(dbMac, NextSyncDestination.consentKey, token)
        try NextSyncDestination.verify(folder, db: dbMac)
        let mac = SyncTableStore(dbMac)
        let disk = SyncDisk()
        #else
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let identity = Data((prefix + UUID().uuidString).utf8)
        try identity.write(to: marker)
        let mac = try MobileSyncEngineStore(root.appendingPathComponent("mac.sqlite3"))
        let disk = MobileSyncDisk()
        #endif
        let macID = SyncID.newDevice(.mac)
        let info = SyncDeviceInfo(d: macID, kind: "mac", name: "Mac 1.3", app: "1.3")
        let log = SyncLog(root: folder, store: mac, device: macID, downloads: disk)
        let doc = SyncID.paper("test")
        let flag = SyncKey("flag", doc, "v")
        let note = SyncKey("note", "n_a", "text")
        let stamp: Int64 = 1_797_328_800_000
        try mac.transaction {
            let recorder = SyncRecorder(mac, device: macID)
            try recorder.adopt(SyncKey("doc", doc, "info"), ["title": "测试文献", "kind": "paper", "created": .int(stamp)], t: stamp)
            try recorder.adopt(SyncKey("read", doc, "st"), ["s": "reading", "p": 40, "r": 0], t: stamp)
            try recorder.write(flag, ["color": "blue"], at: stamp)
            try recorder.write(SyncKey("note", "n_a", "made"), ["doc": .str(doc), "kind": "me", "created": .int(stamp), "text": "引文"], at: stamp)
            try recorder.write(note, ["text": "第一版"], at: stamp)
            for i in 0..<205 {
                try recorder.write(SyncKey("flag", "paper:其他\(i)", "v"), ["color": "red"], at: stamp)
            }
        }
        try log.start(info, now: stamp)
        var phone = try MobileSyncEngine(url: db)
        let ios = phone.device
        let devices = folder.appendingPathComponent("devices")
        let home = devices.appendingPathComponent(ios)
        func reject(_ expected: MobileSyncFolderError, readOnly: Bool = false) async throws {
            do {
                _ = try await phone.exchange(folder: folder, name: "Phone", readOnly: readOnly)
                fatalError("应拒绝 \(expected)")
            } catch let e as MobileSyncFolderError { try check(e == expected) }
        }
        try await reject(.notSeeded)
        let format = folder.appendingPathComponent("format.json")
        let original = try Data(contentsOf: format)
        try Data(#"{"format":1,"min_reader":2}"#.utf8).write(to: format)
        try await reject(.newer, readOnly: true)
        try original.write(to: format)
        let fake = devices.appendingPathComponent(macID).appendingPathComponent(".changes-1.jsonl.icloud")
        try Data().write(to: fake)
        try await reject(.downloading, readOnly: true)
        try fm.removeItem(at: fake)
        let snapshot = devices.appendingPathComponent(macID).appendingPathComponent("snapshot.json")
        let validSnapshot = try Data(contentsOf: snapshot)
        try Data("{".utf8).write(to: snapshot)
        try await reject(.incomplete, readOnly: true)
        try check(phone.pending().isEmpty)
        try Data(#"{"v":2}"#.utf8).write(to: snapshot)
        try await reject(.newer, readOnly: true)
        try validSnapshot.write(to: snapshot)
        let initial = try await phone.exchange(folder: folder, name: "Phone", readOnly: true)
        try check(initial.devices.first?.d == macID)
        try check(initial.pending == 210)
        try check(phone.transaction { store, _ in try SyncMerge.docState(doc, in: SyncView(store)).read.p == 40 })
        try check(!fm.fileExists(atPath: home.path))
        do {
            try phone.seed { _, recorder in
                try recorder.adopt(flag, ["color": "red"], t: 1)
                throw Stop()
            }
            fatalError("应当回滚")
        } catch is Stop {}
        try check(!phone.seeded)
        try check(phone.status().outgoing == 0)
        try phone.seed { _, recorder in try recorder.adopt(flag, ["color": "red"], t: 1) }
        try phone.seed { _, _ in fatalError("不能重复导入") }
        try check(phone.transaction { store, _ in try store.get(flag)?.val == ["color": "blue"] })
        try phone.land(phone.pending().map(\.record))
        try check(phone.pending().isEmpty)
        _ = try await phone.exchange(folder: folder, name: "Phone")
        try check(fm.fileExists(atPath: home.appendingPathComponent("device.json").path))

        // 双方离线修改同一条文字，手机还没写业务文件或输出到同步目录就退出。
        try phone.transaction { store, recorder in
            try recorder.read(doc, state: "reading", progress: 64, at: stamp + 100)
            try recorder.write(flag, ["color": "red"], at: stamp + 100)
            try recorder.write(note, ["text": "手机修改"], base: store.landed(note)?.stamp, at: stamp + 100)
            try recorder.write(SyncUsage.key(device: ios, day: "2026-12-18", kind: "ds_in"), ["n": 12], at: stamp + 100)
        }
        _ = try mac.transaction {
            try SyncRecorder(mac, device: macID).write(note, ["text": "电脑修改"], base: mac.landed(note)?.stamp, at: stamp + 200)
        }
        try log.write(info, now: stamp + 200, all: true)
        phone = try MobileSyncEngine(url: db)
        try check(phone.device == ios)
        try check(phone.seeded)
        try check(phone.status().deviceTimes[macID] == stamp)
        try check(phone.status().outgoing == 4)
        try check(phone.pending().count == 4)
        try check(phone.transaction { store, _ in try store.landed(note)?.b != nil })
        try Data((prefix + UUID().uuidString).utf8).write(to: marker)
        try await reject(.changed)
        try check(phone.status().outgoing == 4)
        try identity.write(to: marker)
        let deviceInfo = home.appendingPathComponent("device.json")
        let validDevice = try Data(contentsOf: deviceInfo)
        try Data(#"{"d":"ios123456789abc","kind":"ios","at":1,"last_n":1}"#.utf8).write(to: deviceInfo)
        try await reject(.missingDevice)
        try check(phone.status().outgoing == 4)
        try validDevice.write(to: deviceInfo)
        let link = home.appendingPathComponent(".snapshot.json.nosync")
        try fm.createSymbolicLink(at: link, withDestinationURL: marker)
        try await reject(.wrongFolder)
        try fm.removeItem(at: link)
        let report = try await phone.exchange(folder: folder, name: "Phone", closing: true)
        try check(report.lost == 1)
        try check(phone.lostItems().first?.text == "手机修改")
        try check(phone.lostItems().first?.key == note)
        try check(report.outgoing == 0)
        try check(report.lastExchange != nil)
        try check(phone.transaction { store, _ in try store.get(note)?.val == ["text": "电脑修改"] })
        try phone.land(phone.pending().map(\.record))
        let back = try log.read()
        try check(back.devices.contains { $0.d == ios && $0.kind == "ios" })
        try check(back.tally.broken + back.tally.invalid + back.tally.unknown + back.tally.newer == 0)
        try check(back.damaged.isEmpty && back.failed.isEmpty && back.waiting.isEmpty && back.stale.isEmpty)
        try mac.transaction {
            _ = try mac.receive(back.records)
            for row in try mac.pending() { try mac.land(row.record) }
        }
        try back.savePositions(to: mac)
        try check(mac.get(flag)?.val == ["color": "red"])
        try check(mac.get(note)?.val == ["text": "电脑修改"])
        _ = try await phone.exchange(folder: folder, name: "Phone")
        try check(phone.pending().isEmpty)
        try check(log.read().records.isEmpty)
        let projected = try SyncMerge.docState(doc, in: SyncView(mac))
        try check(projected.present && projected.read.p == 64 && projected.flag == "red")
        try check(projected.notes.first?.shownText == "电脑修改")
        _ = try mac.transaction { try SyncRecorder(mac, device: macID).read(doc, state: "reading", progress: 83, at: stamp + 300) }
        try log.write(info, now: stamp + 300, all: true)
        _ = try await phone.exchange(folder: folder, name: "Phone")
        try check(phone.transaction { store, _ in try SyncMerge.docState(doc, in: SyncView(store)).read.p == 83 })
        try phone.land(phone.pending().map(\.record))
        let changes = try fm.contentsOfDirectory(at: home, includingPropertiesForKeys: nil).filter { $0.pathExtension == "jsonl" }
        let originalFiles = try changes.map { try Data(contentsOf: $0) }
        try check(!originalFiles.isEmpty)
        let silent = try await phone.exchange(folder: folder, name: "Phone")
        try check(silent.outgoing == 0 && silent.pending == 0)
        try check(try changes.map { try Data(contentsOf: $0) } == originalFiles)
        try check(log.read().records.isEmpty)
        #if READER_MAC_SYNC
        try NextSyncDestination.verify(folder, db: dbMac)
        let other = root.appendingPathComponent("other")
        try fm.createDirectory(at: other, withIntermediateDirectories: false)
        let otherFolder = NextSyncDestination.child(of: other)
        let otherDestination = try NextSyncDestination.inspect(otherFolder, allowNew: true)
        _ = try otherDestination.prepare()
        let otherLog = SyncLog(root: otherFolder, store: mac, device: macID, downloads: SyncDisk())
        try otherLog.start(info, now: stamp + 400)
        do {
            _ = try await phone.exchange(folder: otherFolder, name: "Phone")
            fatalError("必须拒绝另一份由 Mac 建立的同步目录")
        } catch MobileSyncFolderError.changed {}
        try check(!fm.fileExists(atPath: otherFolder.appendingPathComponent("devices").appendingPathComponent(ios).path))
        print("ReaderCore SyncProbe + NextSyncDestination + SyncTableStore PASS, Mac 40 → iOS 64 → Mac 83 → iOS 83, silent replay & isolation PASS")
        #endif
        // 备份落后于自己的日志。保留设备号时，应补回未恢复到 SQLite 的修改，并续用正确序号。
        let old = root.appendingPathComponent("older.sqlite")
        try fm.copyItem(at: db.appendingPathExtension("device"), to: old.appendingPathExtension("device"))
        let restored = try MobileSyncEngine(url: old)
        _ = try await restored.exchange(folder: folder, name: "Phone", readOnly: true)
        try check(restored.transaction { store, _ in try store.counter(.nextN) > 1 })
        try check(restored.transaction { store, _ in try store.get(flag)?.val == ["color": "red"] })
        try check(restored.transaction { store, _ in try store.get(note)?.val == ["text": "电脑修改"] })
        try check(restored.transaction { store, _ in try store.counter(.restored) == 0 })
        try check(!restored.pending().isEmpty)
        try check(restored.status().outgoing == 0)
        let removed = root.appendingPathComponent("removed")
        try fm.moveItem(at: home, to: removed)
        try await reject(.missingDevice)
        try check(!fm.fileExists(atPath: home.path))
        try fm.moveItem(at: removed, to: home)

        // 备份移机。只缺少不随备份传递的 device 文件，旧编号不再用于写出。
        try fm.removeItem(at: db.appendingPathExtension("device"))
        phone = try MobileSyncEngine(url: db)
        try check(phone.device != ios)
        try check(phone.usageBase(month: "2026-12", kind: "ds_in") == 12)
        try check(phone.transaction { store, _ in try store.own(flag)?.record.d == ios })
        _ = try await phone.exchange(folder: folder, name: "New phone")
        try check(fm.fileExists(atPath: devices.appendingPathComponent(phone.device).path))
        try check(phone.status().outgoing == 0)
        _ = try phone.transaction { _, recorder in
            try recorder.write(flag, ["color": .real(0.5)], at: stamp + 500)
        }
        try check(phone.status().held == 1)
        try check(phone.status().outgoing == 0)
        _ = try phone.transaction { _, recorder in
            try recorder.write(flag, ["color": "blue"], at: stamp + 600)
        }
        try check(phone.status().held == 0)
        try check(phone.status().outgoing == 1)
        try await verifyMacResearchDelivery(root)
        print("MobileSyncEngineTests PASS")
    }

    private static func verifyMacResearchDelivery(_ root: URL) async throws {
        let fm = FileManager.default, folder = root.appendingPathComponent("research/PaperReader-Open-Sync")
        try fm.createDirectory(at:folder,withIntermediateDirectories:true)
        let identity = "io.github.alpsiyh.paperreader.mac/" + UUID().uuidString
        try Data(identity.utf8).write(to:folder.appendingPathComponent("reader-next-v1.txt"))
        let db = try MobileSyncEngineStore(root.appendingPathComponent("research/mac.sqlite"))
        let mac = SyncID.newDevice(.mac), list = SyncID.newList()
        let info = SyncDeviceInfo(d:mac,kind:"mac",name:"Mac",app:"1.3.1")
        let log = SyncLog(root:folder,store:db,device:mac,downloads:MobileSyncDisk())
        let writer = SyncRecorder(db,device:mac)
        let time: Int64 = 1_797_328_800_000
        try writer.adopt(SyncKey("list",list,"made"),["created":.int(time)],t:1)
        try log.start(info,now:time)
        let e = try MobileSyncEngine(url:root.appendingPathComponent("research/phone.sqlite"))
        let snapshot = try await e.exchange(folder:folder,name:"Phone",readOnly:true)
        try check(snapshot.macDelivery == .snapshot)
        try e.seed { _,_ in }
        try e.land(e.pending().map(\.record))
        _ = try await e.exchange(folder:folder,name:"Phone")
        for i in 0..<74 {
            let k = SyncKey("list",list,i == 0 ? "kind" : "attr.x\(i)")
            try writer.adopt(k,i == 0 ? ["v":"project"] : ["j":.str("\(i)")],t:2)
        }
        let output = try log.write(info,now:time+1,all:true,closing:true)
        try check(output.lines == 74)
        let home = folder.appendingPathComponent("devices").appendingPathComponent(mac)
        let changes = try fm.contentsOfDirectory(at:home,includingPropertiesForKeys:nil).first { $0.pathExtension == "jsonl" }!
        let delayed = root.appendingPathComponent("delayed")
        try fm.moveItem(at:changes,to:delayed)
        let gap = try await e.exchange(folder:folder,name:"Phone")
        try check(gap.pending == 0 && gap.waiting == 0 && gap.macDelivery == .waiting)
        let second = try MobileSyncEngine(url: root.appendingPathComponent("research/paired.sqlite"))
        _ = try await second.exchange(folder: folder, name: "Paired", readOnly: true)
        try second.seed { _,_ in }
        try second.land(second.pending().map(\.record))
        let body = try Data(contentsOf: delayed)
        let bound = try second.mediaDestination!
        let hash = SHA256.hash(data: Data("\(bound)\n\(second.device)\n".utf8) + body)
            .map { String(format:"%02x",$0) }.joined()
        let cache = root.appendingPathComponent("reader-research-\(hash).jsonl")
        try body.write(to: cache)
        do {
            try e.receivePairedResearch(from: root, digest: hash)
            fatalError("不接受发给另一设备的补送文件")
        } catch MobileSyncFolderError.changed {}
        try check(e.pending().isEmpty)
        try second.receivePairedResearch(from: root, digest: hash)
        try check(second.pending().count == 74)
        try second.land(second.pending().map(\.record))
        try fm.moveItem(at:delayed,to:changes)
        let merged = try await second.exchange(folder: folder, name:"Paired", readOnly:true)
        try check(merged.pending == 0 && merged.macDelivery == .incremental)
        let loaded = try await e.exchange(folder:folder,name:"Phone")
        try check(loaded.macDelivery == .incremental && loaded.pending == 74)
        try e.land(e.pending().map(\.record))
        let replay = try await e.exchange(folder:folder,name:"Phone")
        try check(replay.pending == 0 && replay.macDelivery == .incremental)
        print("PASS Mac snapshot → missing changes → 74 research fields → silent replay")
    }
}
