import Darwin
import Foundation
import ReaderSync

enum MobileSyncFolderError: LocalizedError, Equatable {
    case unavailable, wrongFolder, shared, changed, noMac, downloading, incomplete, newer, notSeeded, missingDevice
    var errorDescription: String? {
        switch self {
        case .unavailable: return "无法访问同步文件夹，请在「文件」中检查它是否可用。"
        case .wrongFolder: return "请选择 Mac 版阅读器建立的 PaperReader-Open-Sync 文件夹。"
        case .shared: return "请使用个人 iCloud 云盘中未共享的同步文件夹。"
        case .changed: return "这与已连接的同步文件夹不同。请重新选择原来的文件夹。"
        case .noMac: return "还没找到 Mac 的同步记录。请在 Mac 上完成首次同步，等文件下载后重试。"
        case .downloading: return "同步文件还在下载，稍后再试。"
        case .incomplete: return "部分同步文件无法完整读取，请在 Mac 上检查后重试。"
        case .newer: return "同步文件来自更高版本，请先更新阅读器。"
        case .notSeeded: return "请先完成首次导入，再同步这台手机上的记录。"
        case .missingDevice: return "未找到这台手机上次写入的记录，请确认原同步文件夹已下载。"
        }
    }
}

struct MobileSyncDisk: SyncDownloads {
    private let fm = FileManager.default
    private static let owner = "io.github.alpsiyh.paperreader.mac/"

    func state(of url: URL) -> SyncDownload {
        var st = stat()
        guard lstat(url.path, &st) == 0, st.st_flags & 0x40000000 == 0 else { return .absent }
        let v = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
        if v?.isUbiquitousItem == true {
            if v?.ubiquitousItemDownloadingStatus == .notDownloaded { return .absent }
            if v?.ubiquitousItemDownloadingStatus == .downloaded { return .stale }
        }
        return .ready
    }

    func request(_ url: URL) { try? fm.startDownloadingUbiquitousItem(at: url) }

    func requireReady(_ folder: SyncLog.Folder) throws {
        switch folder {
        case .ready: return
        case .waiting: throw MobileSyncFolderError.downloading
        case .newer: throw MobileSyncFolderError.newer
        case .noFolder: throw MobileSyncFolderError.unavailable
        case .notStarted: throw MobileSyncFolderError.noMac
        case .damaged: throw MobileSyncFolderError.incomplete
        }
    }

    // 不解析链接，不读设备文件的内容。连临时文件也检查，避免经替换或追加写到目录外。
    private func checked(_ url: URL) throws -> stat {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { throw MobileSyncFolderError.unavailable }
        let kind = st.st_mode & S_IFMT
        guard kind == S_IFDIR || (kind == S_IFREG && st.st_nlink == 1) else { throw MobileSyncFolderError.wrongFolder }
        return st
    }

    private func required(_ url: URL, directory: Bool = false) throws -> stat {
        let placeholder = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).icloud")
        if !fm.fileExists(atPath: url.path), fm.fileExists(atPath: placeholder.path) {
            request(url)
            throw MobileSyncFolderError.downloading
        }
        let st = try checked(url)
        guard (st.st_mode & S_IFMT == S_IFDIR) == directory else { throw MobileSyncFolderError.wrongFolder }
        guard state(of: url) == .ready else {
            request(url)
            throw MobileSyncFolderError.downloading
        }
        return st
    }

    func hasSnapshot(_ root: URL, device: String) -> Bool {
        let folder = root.appendingPathComponent("devices").appendingPathComponent(device)
        return fm.fileExists(atPath: folder.appendingPathComponent("device.json").path)
            && fm.fileExists(atPath: folder.appendingPathComponent("snapshot.json").path)
    }

    // 身份规则与 Mac NextSyncDestination 一致。手机只连接已有目录，任何情况下都不创建标记。
    func inspect(_ root: URL, device local: String, checkLogs: Bool = true) throws -> String {
        guard root.isFileURL, root.lastPathComponent == "PaperReader-Open-Sync" else { throw MobileSyncFolderError.wrongFolder }
        var folder = root
        folder.removeAllCachedResourceValues()
        _ = try required(folder, directory: true)
        let attrs = try folder.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemIsSharedKey])
        let cloud = attrs.isUbiquitousItem == true
        guard attrs.ubiquitousItemIsShared != true, !cloud || attrs.ubiquitousItemIsShared == false else {
            throw MobileSyncFolderError.shared
        }
        let marker = folder.appendingPathComponent("reader-next-v1.txt")
        guard try required(marker).st_size == Self.owner.utf8.count + 36,
              let text = try? String(contentsOf: marker, encoding: .utf8), text.hasPrefix(Self.owner),
              let id = UUID(uuidString: String(text.dropFirst(Self.owner.count))) else {
            throw MobileSyncFolderError.wrongFolder
        }
        // A media transfer already follows a full exchange. Recheck the grant and
        // marker for each file without rescanning every device log for each utterance.
        if !checkLogs { return (cloud ? "icloud/" : "local/") + id.uuidString }
        let format = folder.appendingPathComponent("format.json")
        guard try required(format).st_size <= 65536,
              let bytes = try? String(contentsOf: format, encoding: .utf8),
              let data = try? SyncCodec.object(bytes),
              let version = data["format"]?.int, let minimum = data["min_reader"]?.int,
              version > 0, minimum > 0 else { throw MobileSyncFolderError.incomplete }
        guard version == SyncLog.format, minimum <= SyncLog.format else { throw MobileSyncFolderError.newer }
        let devices = folder.appendingPathComponent("devices")
        _ = try required(devices, directory: true)
        for entry in try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            _ = try checked(entry)
        }
        for device in try fm.contentsOfDirectory(at: devices, includingPropertiesForKeys: nil) {
            guard try checked(device).st_mode & S_IFMT == S_IFDIR, state(of: device) != .absent else { continue }
            for file in try fm.contentsOfDirectory(at: device, includingPropertiesForKeys: nil) {
                let st = try checked(file)
                guard st.st_mode & S_IFMT == S_IFREG else { throw MobileSyncFolderError.wrongFolder }
                // 不接管别台设备的目录。读到旧副本或占位时，由 SyncLog 负责下载与重试。
                if device.lastPathComponent == local, file.lastPathComponent == "device.json", state(of: file) == .ready {
                    guard st.st_size <= 65536,
                          let raw = try? String(contentsOf: file, encoding: .utf8),
                          let info = try? SyncCodec.object(raw), info["d"]?.string == local,
                          info["kind"]?.string == "ios", let n = info["last_n"]?.int,
                          (0..<SyncCodec.maxInteger).contains(n), let at = info["at"]?.int,
                          (0...SyncCodec.maxInteger).contains(at) else {
                        throw MobileSyncFolderError.missingDevice
                    }
                }
            }
        }
        return (cloud ? "icloud/" : "local/") + id.uuidString
    }
}

/// "Snapshot only" is possible for a brand-new Mac, even if all its records
/// have arrived. Only an observed sequence gap proves the phone is behind.
enum MobileMacDelivery: String, Sendable {
    case unknown, snapshot, waiting, incremental
    var retry: Bool { self == .snapshot || self == .waiting }
}

extension MobileSyncDisk {
    /// Inspect only bytes already accepted by SyncLog. Never advance a cursor
    /// here. Files that have not yet appeared in the provider listing are not
    /// counted in SyncLog.waiting, so a successful exchange alone is insufficient.
    func macDelivery(_ root: URL, devices: [SyncDeviceInfo], store: SyncStore,
                     cloud: Bool, refresh: Bool) throws -> MobileMacDelivery {
        let peers = root.appendingPathComponent("devices",isDirectory:true)
        let macs = devices.filter { $0.kind == "mac" && $0.d.hasPrefix("mac") && $0.d.count == 15
            && $0.d.dropFirst(3).allSatisfy { "0123456789abcdef".contains($0) } }
        guard let mac = macs.max(by: { $0.at < $1.at }) else {
            if cloud && refresh { request(peers) }
            return .unknown
        }
        let dir = peers.appendingPathComponent(mac.d,isDirectory:true)
        guard let dirStat = try? checked(dir), dirStat.st_mode & S_IFMT == S_IFDIR else { return .waiting }
        let contents = (try? fm.contentsOfDirectory(at:dir,includingPropertiesForKeys:nil)) ?? []
        let logs = contents.filter { $0.lastPathComponent.hasPrefix("changes-") && $0.pathExtension == "jsonl" }
        let snapshot = dir.appendingPathComponent("snapshot.json")
        var through: Int64 = 0
        for file in [snapshot] + logs.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }) {
            if through >= mac.lastN { break }
            guard let cursor = try store.filePosition(device:mac.d,name:file.lastPathComponent),
                  cursor.pos > 0, cursor.bad == 0, cursor.newer == 0,
                  let st = try? checked(file), st.st_mode & S_IFMT == S_IFREG,
                  st.st_size == cursor.size, state(of:file) != .absent else { continue }
            if let n = try? readEnd(file, through:cursor.pos, snapshot:file == snapshot) { through = max(n,through) }
        }
        let result: MobileMacDelivery = through < mac.lastN ? .waiting : (logs.isEmpty ? .snapshot : .incremental)
        if cloud && result.retry && refresh {
            // A coordinated folder listing can be older than iCloud's directory.
            // Ask the provider for the directory, its device header and the expected
            // UTC monthly log. These are download requests only, never file creation.
            request(peers); request(dir)
            let header = dir.appendingPathComponent("device.json")
            if (try? checked(header)) != nil { request(header) }
            var calendar = Calendar(identifier:.gregorian)
            calendar.timeZone = TimeZone(secondsFromGMT:0)!
            for date in [Date(),Date(timeIntervalSince1970:Double(mac.at)/1000)] {
                let month = String(format:"%04d%02d",calendar.component(.year,from:date),calendar.component(.month,from:date))
                let url = dir.appendingPathComponent("changes-" + month + ".jsonl")
                if !fm.fileExists(atPath:url.path) || (try? checked(url)) != nil { request(url) }
            }
        }
        return result
    }

    private func readEnd(_ url: URL, through: Int64, snapshot: Bool) throws -> Int64? {
        let file = try FileHandle(forReadingFrom:url)
        defer { try? file.close() }
        // Snapshot v1 ends in ],"through":N,"v":1}. Read no paper content
        // beyond the short tail needed for the last sequence number.
        for count in [1024, (1 << 20) + 1] {
            let start = max(0,through-Int64(count))
            try file.seek(toOffset:UInt64(start))
            guard let bytes = try file.read(upToCount:Int(through-start)) else { return nil }
            if snapshot {
                guard let close = bytes.lastIndex(of:93) else { return nil }
                let suffix = bytes.suffix(from:close+1).drop(while:{ $0 == 44 || $0 == 32 })
                return try SyncCodec.object("{" + String(decoding:suffix,as:UTF8.self))["through"]?.int
            }
            guard bytes.last == 10 else { return nil }
            let prior = bytes.dropLast().lastIndex(of:10)
            if prior == nil && start > 0 { continue }
            let last = bytes.dropLast().dropFirst((prior ?? -1)+1)
            if case .record(let line) = SyncCodec.parse(last) { return line.n }
            return nil
        }
        return nil
    }
}
