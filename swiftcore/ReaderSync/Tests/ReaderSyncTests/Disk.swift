import XCTest
@testable import ReaderSync

// 文件测试共用的东西：临时目录、假的下载状态、带真实文件的设备。

/// 用完即删的临时目录
final class TempFolder {
    let url: URL
    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("ReaderSyncTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: url) }
}

/// 假的下载状态：没列出的都在本机
final class Cloud: SyncDownloads {
    var states: [String: SyncDownload] = [:]        // 键是路径的最后两段
    private(set) var requested: [String] = []
    private func name(_ u: URL) -> String { u.pathComponents.suffix(2).joined(separator: "/") }
    var onAsk: () -> Void = {}                      // 问状态的时候插进来做一件事，扮成同时在改的另一个线程
    func state(of u: URL) -> SyncDownload { onAsk(); return states[name(u)] ?? .ready }
    func request(_ u: URL) { requested.append(name(u)) }
}

/// 一台设备和它本机的同步目录。`root` 可以几台共用，也可以各有一份、再互相拷贝，扮成经过云盘
final class Disk {
    let d: Device, root: URL, cloud = Cloud()
    var store: SyncMemoryStore      // 可以换成备份，扮成库被还原
    init(_ d: Device, _ root: URL) { self.d = d; self.root = root; store = d.store }

    var log: SyncLog { SyncLog(root: root, store: store, device: d.id, downloads: cloud) }
    var w: SyncRecorder { SyncRecorder(store, device: d.id) }
    var home: URL { root.appendingPathComponent("devices/" + d.id) }
    var info: SyncDeviceInfo { SyncDeviceInfo(d: d.id, kind: String(d.id.prefix(3)), name: "测试用的 \(d.id)", app: "2.0 (1)") }
    @discardableResult func start(_ now: Int64) throws -> SyncLog.WriteResult { try log.start(info, now: now) }
    @discardableResult func write(_ now: Int64, all: Bool = true, closing: Bool = false) throws -> SyncLog.WriteResult { try log.write(info, now: now, all: all, closing: closing) }
    /// 读一轮并收下
    @discardableResult func read() throws -> SyncLog.ReadResult {
        let r = try log.read()
        try store.receive(r.records)
        try r.savePositions(to: store)
        return r
    }

    func file(_ name: String) -> URL { home.appendingPathComponent(name) }
    func bytes(_ name: String) throws -> [UInt8] { [UInt8](try Data(contentsOf: file(name))) }
    func put(_ name: String, _ b: [UInt8]) throws { try Data(b).write(to: file(name)) }
    var names: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? []).sorted() }
    /// 文件里的行数，坏行也算
    func lines(_ name: String) throws -> Int { try bytes(name).split(separator: 0x0A).count }
    func snapshotBody() throws -> SyncObject { try XCTUnwrap(SyncJSONReader.read(bytes("snapshot.json"))?.object) }
}
