import Foundation
import ReaderSync

// 不接收 CoreApp、用户选定的同步目录、数据库路径或业务记录。两个模拟设备均只用内存数据库。
enum SyncProbe {
    static let prefix = "PaperReader-Check-"
    private static let deviceA = "mac00000000000a", deviceB = "mac00000000000b"
    private static let time: Int64 = 1_797_328_800_000   // 测试文件固定在 2026 年 12 月
    private static let mismatch = ApiError(409, "测试记录未能完整读回，请检查 iCloud 云盘的下载状态和可用空间。")
    private static let unavailable = ApiError(409, "找不到可用的个人 iCloud 云盘。请检查登录和云盘设置，确认访达中能打开后重试。")

    // iOS receives a security-scoped child folder. It never has a grant to
    // the user's entire iCloud Drive, so the macOS root probe is unavailable.
    static var drive: URL? {
        #if os(macOS)
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        #else
        nil
        #endif
    }
    private static func privateCloudDirectory(_ folder: URL) throws {
        let v = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isUbiquitousItemKey, .ubiquitousItemIsSharedKey])
        guard v.isDirectory == true, v.isSymbolicLink != true, v.isUbiquitousItem == true,
              v.ubiquitousItemIsShared == false, folder.resolvingSymlinksInPath().path == folder.path else { throw unavailable }
    }

    static func run() throws {
        guard let drive, FileManager.default.ubiquityIdentityToken != nil else { throw unavailable }
        try privateCloudDirectory(drive)
        try run(in: drive)
    }

    static func run(in parent: URL) throws {
        let name = prefix + UUID().uuidString
        let root = parent.appendingPathComponent(name, isDirectory: true)
        let cloud = CoreSync.inICloud(parent.path)
        if cloud {
            guard let drive, parent.path == drive.path else { throw unavailable }
            try privateCloudDirectory(parent)
        }
        // mkdir 不允许复用同名目录，清理时核对原目录身份。陌生文件一律保留。
        guard mkdir(root.path, 0o700) == 0 else { throw ApiError(409, "无法创建临时检查目录，请检查云盘权限和空间。") }
        var identity = stat()
        guard lstat(root.path, &identity) == 0 else { throw unavailable }
        let outcome = Result {
            if cloud { try privateCloudDirectory(root) }
            try exchange(root)
        }
        do { try clean(root, identity) }
        catch { throw ApiError(409, "检查目录未能完整清理。请在访达中检查本次创建的 \(name)。") }
        try outcome.get()
    }

    private static func clean(_ root: URL, _ expected: stat) throws {
        var s = stat()
        guard lstat(root.path, &s) == 0, s.st_ino == expected.st_ino, s.st_dev == expected.st_dev,
              (s.st_mode & S_IFMT) == S_IFDIR else { throw mismatch }
        let devices = root.appendingPathComponent("devices")
        func clear(_ dir: URL, _ files: [String]) throws {
            guard let info = DocsPy.lst(dir.path) else { return }
            guard !info.isLink, info.isDir else { throw mismatch }
            for file in files {
                let path = dir.appendingPathComponent(file).path
                guard let item = DocsPy.lst(path) else { continue }
                guard !item.isLink, !item.isDir, unlink(path) == 0 else { throw mismatch }
            }
            guard rmdir(dir.path) == 0 else { throw mismatch }
        }
        if let info = DocsPy.lst(devices.path) {
            guard !info.isLink, info.isDir else { throw mismatch }
            for device in [deviceA, deviceB] {
                try clear(devices.appendingPathComponent(device), ["snapshot.json", "device.json", ".snapshot.json.nosync",
                      ".device.json.nosync"] + (device == deviceB ? ["changes-202612.jsonl"] : []))
            }
            try clear(devices, [])
        }
        try clear(root, ["format.json", ".format.json.nosync"])
    }

    private static func exchange(_ root: URL) throws {
        func store() throws -> SyncTableStore {
            let db = try CoreDB(path: ":memory:")
            try SyncTables.create(db)
            return SyncTableStore(db)
        }
        let a = try store(), b = try store()
        let from = SyncLog(root: root, store: a, device: deviceA, downloads: SyncDisk())
        let to = SyncLog(root: root, store: b, device: deviceB, downloads: SyncDisk())
        let infoA = SyncDeviceInfo(d: deviceA, kind: "mac", name: "Probe A", app: "1")
        let infoB = SyncDeviceInfo(d: deviceB, kind: "mac", name: "Probe B", app: "1")
        let pdf = "pdf:" + String(repeating: "1", count: 32)
        let progress = SyncKey("read", pdf, "st")
        let w = SyncRecorder(a, device: deviceA)
        try a.transaction {
            try w.adopt(SyncKey("doc", pdf, "info"), ["title":"Example","kind":"pdf","created":.int(time)], t: time)
            try w.adopt(progress, ["s":"reading","p":40,"r":0], t: time)
        }
        guard try from.start(infoA, now: time).snapshot, try to.start(infoB, now: time).snapshot else { throw mismatch }
        func read(_ log: SyncLog, into store: SyncTableStore, expected: Int) throws {
            let r = try log.read()
            guard r.folder == .ready, r.own.missing.isEmpty, !r.own.restored, r.waiting.isEmpty,
                  r.failed.isEmpty, r.damaged.isEmpty, r.tally.broken + r.tally.invalid + r.tally.newer + r.tally.unknown == 0 else { throw mismatch }
            try store.transaction {
                _ = try store.receive(r.records)
                for item in try store.pending() { try store.land(item.record) }
            }
            try r.savePositions(to: store)
            let doc = try SyncMerge.docState(pdf, in: SyncView(store))
            guard doc.present, doc.read.p == expected else { throw mismatch }
        }
        try read(to, into: b, expected: 40)
        try b.transaction {
            _ = try SyncRecorder(b, device: deviceB).write(progress, ["s":"reading","p":80,"r":0], at: time + 60_000)
        }
        guard try to.write(infoB, now: time + 120_000, all: true).lines == 1 else { throw mismatch }
        try read(from, into: a, expected: 80)
    }
}
