import Foundation
import ReaderSync
#if DEBUG || !os(iOS)
import CryptoKit
#endif

struct MobileSyncLostItem: Identifiable, Sendable {
    let id: String
    let key: SyncKey
    let text: String
    let device: String
    let date: Date
}

struct MobileSyncReport: Sendable {
    var device: String
    var devices: [SyncDeviceInfo] = []
    var deviceTimes: [String: Int64] = [:]
    var pending = 0, outgoing = 0, held = 0, lost = 0
    var waiting = 0, stale = 0, invalid = 0, newer = 0
    var macDelivery: MobileMacDelivery = .unknown
    var lastExchange: Date?
    var delayMS: Int64?
}

// 每个书库一个实例。同步记录先在本机提交，文件读写另排串行队列，不能占着数据库等 iCloud。
final class MobileSyncEngine: @unchecked Sendable {
    let device: String
    private let store: MobileSyncEngineStore
    private let url: URL
    private static let files = DispatchQueue(label: "reader.mobile.sync.files", qos: .utility)
    private static let identityLock = NSLock()
    // Access is serialized on files. Avoid repeatedly requesting the same
    // remote metadata on every local reading-position update.
    private var lastDirectoryRequest: Date?
    private var lastMacProbe: Date?
    private static var now: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    init(url: URL) throws {
        self.url = url
        Self.identityLock.lock()
        defer { Self.identityLock.unlock() }
        store = try MobileSyncEngineStore(url)
        // 本机标识不随备份移到另一台手机。备份中的历史记录仍保留原署名。
        var local = url.appendingPathExtension("device")
        let id: String
        if FileManager.default.fileExists(atPath: local.path) {
            id = try String(contentsOf: local, encoding: .utf8)
            guard id.hasPrefix("ios"), id.utf8.count == 15,
                  id.dropFirst(3).allSatisfy({ "0123456789abcdef".contains($0) })
            else { throw MobileSyncEngineStore.Failure.damaged }
        } else {
            id = SyncID.newDevice(.ios)
            try Data(id.utf8).write(to: local, options: .withoutOverwriting)
        }
        var attrs = URLResourceValues()
        attrs.isExcludedFromBackup = true
        try local.setResourceValues(attrs)
        device = try store.device(for: id)
    }

    func transaction<T>(_ body: (SyncStore, SyncRecorder) throws -> T) throws -> T {
        try store.transaction { try body(store, SyncRecorder(store, device: device, landsLater: true)) }
    }

    var seeded: Bool { get throws { try store.control("seeded") == "1" } }
    var mediaDestination: String? { get throws { try store.control("destination") } }

    func seed(_ body: (SyncStore, SyncRecorder) throws -> Void) throws {
        try transaction { store, recorder in
            if try seeded { return }
            try body(store, recorder)
            try finishSeeding()
        }
    }

    func finishSeeding() throws { try store.setControl("seeded", "1") }
    func pending() throws -> [SyncItem] { try store.pending() }
    func land(_ records: [SyncRecord]) throws {
        try store.transaction { for record in records { try store.land(record) } }
    }

    func lostItems() throws -> [MobileSyncLostItem] { try store.lostItems(local: device) }

    func usageBase(month: String, kind: String) throws -> Int64 {
        try store.usageBase(month: month, kind: kind)
    }

    func status() throws -> MobileSyncReport {
        try store.transaction {
            let counts = try store.statistics()
            var report = MobileSyncReport(device: device)
            report.pending = counts.pending
            report.outgoing = counts.outgoing
            report.held = counts.held
            report.lost = counts.lost
            report.invalid = counts.invalid + (try store.count("damaged"))
            report.waiting = try store.count("waiting")
            report.stale = try store.count("stale")
            report.newer = counts.newer
            report.macDelivery = MobileMacDelivery(rawValue:try store.control("mac_delivery") ?? "") ?? .unknown
            if let value = try store.control("last_exchange"), let ms = Int64(value) {
                report.lastExchange = Date(timeIntervalSince1970: Double(ms) / 1000)
            }
            for (info, at) in try store.knownDevices() {
                report.devices.append(info)
                report.deviceTimes[info.d] = at
            }
            // delay 只查未写记录；不需要访问已授权的外部目录。
            report.delayMS = try SyncLog(root: url.deletingLastPathComponent(), store: store, device: device,
                                         downloads: MobileSyncDisk()).delay(now: Self.now)
            return report
        }
    }

    // 调用方持有文件夹的安全作用域，直到 await 返回。
    func exchange(folder: URL, name: String, closing: Bool = false,
                  readOnly: Bool = false, all: Bool = true) async throws -> MobileSyncReport {
        try Task.checkCancellation()
        let progress = Progress(totalUnitCount: 1)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Self.files.async {
                    continuation.resume(with: Result {
                        try self.coordinate(folder, readOnly: readOnly, progress: progress) { root in
                            try self.transfer(root, name: name, closing: closing, readOnly: readOnly, all: all, progress: progress)
                        }
                    })
                }
            }
        } onCancel: {
            progress.cancel()
        }
    }

    // NSFileCoordinator 只在 files 队列使用。系统明确允许从任意线程调用 cancel()。
    private struct FileCancellation: @unchecked Sendable {
        let coordinator: NSFileCoordinator
        func cancel() { coordinator.cancel() }
    }

    // 被取消的排队任务不再读写。若协调器已经交付文件，等当前原子操作完成再归还授权。
    private func coordinate(_ folder: URL, readOnly: Bool, progress: Progress,
                            action: (URL) throws -> MobileSyncReport) throws -> MobileSyncReport {
        let coordinator = NSFileCoordinator(filePresenter: nil)
        let cancellation = FileCancellation(coordinator: coordinator)
        progress.cancellationHandler = { cancellation.cancel() }
        defer { progress.cancellationHandler = nil }
        guard !progress.isCancelled else { throw CancellationError() }
        var error: NSError?
        var result: Result<MobileSyncReport, Error>?
        func access(_ root: URL) {
            result = Result {
                guard !progress.isCancelled else { throw CancellationError() }
                return try action(root)
            }
        }
        if readOnly {
            coordinator.coordinate(readingItemAt: folder, options: .withoutChanges, error: &error, byAccessor: access)
        } else {
            coordinator.coordinate(writingItemAt: folder, options: [], error: &error, byAccessor: access)
        }
        if let result { return try result.get() }
        if progress.isCancelled { throw CancellationError() }
        if let error { throw error }
        throw MobileSyncFolderError.unavailable
    }

    private static func validMac(_ id: String) -> Bool {
        id.hasPrefix("mac") && id.utf8.count == 15 &&
        id.dropFirst(3).allSatisfy { "0123456789abcdef".contains($0) }
    }

    // Both the header and monthly file may be locally consistent but obsolete.
    // Already inside the coordinated and inspected security-scoped directory.
    // Request fresh copies only, leaving all log cursors to SyncLog.
    #if os(iOS)
    private func probeMacJournals(_ root: URL, disk: MobileSyncDisk) throws {
        let now = Date()
        guard lastMacProbe.map({ now.timeIntervalSince($0) >= 120 }) ?? true else { return }
        let macs = try store.knownDevices().filter { $0.0.kind == "mac" && Self.validMac($0.0.d) }
        guard !macs.isEmpty else { return }
        lastMacProbe = now
        var utc = Calendar(identifier:.gregorian)
        utc.timeZone = TimeZone(secondsFromGMT:0)!
        let name = String(format:"changes-%04d%02d.jsonl",utc.component(.year,from:now),utc.component(.month,from:now))
        let peers = root.appendingPathComponent("devices", isDirectory:true)
        disk.request(peers)
        for (mac,_) in macs.prefix(4) {
            let dir = peers.appendingPathComponent(mac.d, isDirectory:true)
            var st = stat()
            guard lstat(dir.path,&st) == 0, st.st_mode & S_IFMT == S_IFDIR else { continue }
            disk.request(dir)
            for file in ["device.json",name] {
                let url = dir.appendingPathComponent(file)
                if lstat(url.path,&st) == 0 {
                    guard st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1 else { continue }
                } else if errno != ENOENT { continue }
                disk.request(url)
            }
        }
    }
    #endif

    // Must run in the same transaction as the import. The receipt is cumulative.
    // A later partial iCloud exchange cannot prove that paired rows reached us
    // through iCloud. Keep their provenance until all archives arrive together.
    private func receipt(paired: Bool, cloudArchives: Set<String> = []) throws {
        let key = SyncKey("feeditem","_inbox","receipt."+device)
        let prior = try store.get(key)?.val
        let archives = try store.items(c:"feeditem",f:"archive")
        let rows = Int64(archives.count)
        let actions = Int64(try store.items(c:"feeditem",f:nil).lazy.filter { $0.record.key.field == "action" }.count)
        let retained = prior?["via"]?.string == "paired" && !archives.allSatisfy { cloudArchives.contains($0.record.key.k) }
        let via = paired || retained ? "paired" : "icloud"
        guard paired || prior?["rows"]?.int != rows || prior?["actions"]?.int != actions ||
                prior?["via"]?.string != via else { return }
        let now = Self.now
        let val:SyncObject = ["rows":.int(rows),"actions":.int(actions),"at":.int(now),"via":.str(via)]
        let writer = SyncRecorder(store,device:device,landsLater:true)
        guard let record = try writer.write(key,val,at:now) else { throw MobileSyncFolderError.incomplete }
        try store.land(record)
    }

    private func transfer(_ root: URL, name: String, closing: Bool, readOnly: Bool, all: Bool,
                          progress: Progress) throws -> MobileSyncReport {
        let disk = MobileSyncDisk()
        let destination = try disk.inspect(root, device: device)
        let bound = try store.control("destination")
        if let bound, bound != destination { throw MobileSyncFolderError.changed }
        if !readOnly {
            guard bound != nil, try seeded else { throw MobileSyncFolderError.notSeeded }
        }
        let log = SyncLog(root: root, store: store, device: device, downloads: disk)
        let read = try log.read()
        try disk.requireReady(read.folder)
        guard read.own.missing.isEmpty else { throw MobileSyncFolderError.downloading }
        if try store.control("started") == "1", !read.own.started || !disk.hasSnapshot(root, device: device) {
            throw MobileSyncFolderError.missingDevice
        }

        // 首次连接不能把未下载的 Mac 资料当作空库，然后用手机上的旧值覆盖。
        if try bound == nil || !seeded {
            guard read.waiting.isEmpty, read.stale.isEmpty else { throw MobileSyncFolderError.downloading }
            guard read.tally.newer == 0 else { throw MobileSyncFolderError.newer }
            guard read.failed.isEmpty, read.damaged.isEmpty else { throw MobileSyncFolderError.incomplete }
            guard read.devices.contains(where: { mac in
                mac.kind == "mac" && mac.d.hasPrefix("mac") && mac.d.utf8.count == 15 &&
                mac.d.dropFirst(3).allSatisfy { "0123456789abcdef".contains($0) } &&
                disk.hasSnapshot(root, device: mac.d)
            }) else { throw MobileSyncFolderError.noMac }
        }
        try store.transaction {
            if bound == nil { try store.setControl("destination", destination) }
            try store.remember(read.devices)
            try store.setControl("damaged", String(read.failed.count + read.damaged.count))
            try store.setControl("waiting", String(read.waiting.count))
            try store.setControl("stale", String(read.stale.count))
            try store.replayIfRestored()
        }
        // 游标只在最后一个批次提交之后推进。中途终止最多重读，不会跳过记录。
        for start in stride(from: 0, to: read.records.count, by: 200) {
            guard !progress.isCancelled else { throw CancellationError() }
            let batch = Array(read.records[start..<min(read.records.count, start + 200)])
            try store.transaction { _ = try store.receive(batch) }
        }
        // A device receipt is issued only after all input batches commit. No
        // titles, text or decisions are echoed. It describes this journal only.
        if read.records.contains(where: { $0.key.c=="feeditem" && $0.key.field != "receipt" && $0.d != device }) {
            let archives = Set(read.records.lazy.filter { $0.key.c=="feeditem" && $0.key.f=="archive" && $0.d != self.device }.map { $0.key.k })
            try store.transaction { try receipt(paired:false,cloudArchives:archives) }
        }
        try read.savePositions(to: store)
        #if os(iOS)
        // File Provider grants do not always advertise isUbiquitousItem.
        // A local-only provider simply declines a download request.
        let mayDownload = true
        #else
        let mayDownload = destination.hasPrefix("icloud/")
        #endif
        let refresh = closing || lastDirectoryRequest.map { Date().timeIntervalSince($0) >= 2 } ?? true
        let delivery = try disk.macDelivery(root,devices:read.devices,store:store,cloud:mayDownload,refresh:refresh)
        if refresh && delivery.retry { lastDirectoryRequest = Date() }
        #if os(iOS)
        if !readOnly, bound == destination, delivery == .incremental {
            try probeMacJournals(root,disk:disk)
        }
        #endif
        try store.transaction {
            let value = delivery == .unknown && (try? store.knownDevices().contains { $0.0.kind == "mac" }) == true
                ? MobileMacDelivery.waiting : delivery
            if try store.control("mac_delivery") != value.rawValue { try store.setControl("mac_delivery",value.rawValue) }
        }
        if !readOnly {
            guard !progress.isCancelled else { throw CancellationError() }
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "iOS"
            let info = SyncDeviceInfo(d: device, kind: "ios", name: name, app: version)
            let output = read.own.started
                ? try log.write(info, now: Self.now, all: all, closing: closing)
                : try log.start(info, now: Self.now)
            try disk.requireReady(output.folder)
            guard output.own.missing.isEmpty else { throw MobileSyncFolderError.downloading }
            guard !read.own.started || output.own.started else { throw MobileSyncFolderError.missingDevice }
            try store.transaction {
                try store.setControl("started", "1")
                try store.setControl("last_exchange", String(Self.now))
            }
        }
        var report = try status()
        for info in read.devices {
            if let index = report.devices.firstIndex(where: { $0.d == info.d }) { report.devices[index] = info }
        }
        return report
    }
}

#if DEBUG || !os(iOS)
extension MobileSyncEngine {
    func receivePairedResearchIfRequested() async throws {
        guard let flag = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("--paired-research=") }),
              try store.control("started") == "1", try mediaDestination?.hasPrefix("icloud/") == true else { return }
        let digest = String(flag.dropFirst("--paired-research=".count))
        if try store.control("paired_research") == digest { return }
        try await Task.detached(priority: .utility) {
            try self.receivePairedResearch(from: URL.cachesDirectory, digest: digest)
        }.value
    }

    // Restricted to a hash supplied at launch, our existing folder and phone,
    // a known Mac, and research fields on lists already present on this device.
    // No database replacement, no settings, removals or new lists.
    func receivePairedResearch(from directory: URL, digest: String) throws {
        guard digest.utf8.count == 64, digest.allSatisfy({ "0123456789abcdef".contains($0) }),
              try seeded, let bound = try mediaDestination else { throw MobileSyncFolderError.changed }
        let file = directory.appendingPathComponent("reader-research-\(digest).jsonl")
        var st = stat()
        guard lstat(file.path, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1,
              st.st_size > 0, st.st_size <= 16 * 1024 * 1024 else { throw MobileSyncFolderError.incomplete }
        let bytes = try Data(contentsOf: file)
        let actual = SHA256.hash(data: Data("\(bound)\n\(device)\n".utf8) + bytes)
            .map { String(format: "%02x", $0) }.joined()
        guard actual == digest, bytes.last == 10 else { throw MobileSyncFolderError.changed }
        let allowed = Set(try store.knownDevices().filter { $0.0.kind == "mac" }.map { $0.0.d })
        var batch: [SyncRecord] = []
        for raw in bytes.split(separator: UInt8(10)) {
            guard case .record(let line) = SyncCodec.parse(raw),
                  allowed.contains(line.record.d), batch.count < 4096 else { throw MobileSyncFolderError.incomplete }
            let key = line.record.key
            guard (key.c == "list" && ["kind","note","review","attr","rule"].contains(key.field)
                   || key.c == "log" && key.f == "made"),
                  try store.get(SyncKey("list", key.listID, "made")) != nil,
                  line.record.val != .cleared else { throw MobileSyncFolderError.incomplete }
            batch.append(line.record)
        }
        guard !batch.isEmpty else { throw MobileSyncFolderError.incomplete }
        try store.transaction {
            _ = try store.receive(batch)
            try store.setControl("paired_research", digest)
        }
    }
}
#endif
