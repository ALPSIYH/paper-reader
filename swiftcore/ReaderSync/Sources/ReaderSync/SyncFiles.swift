import Foundation

/// 一个文件或目录现在取不取得到（条文 6.5）
public enum SyncDownload: Sendable {
    case ready      // 在本机，是最新的
    case stale      // 有副本但不是最新：可以先读，同时要请求下载
    case absent     // 没有下载
}

/// 下载状态由调用的一方给：电脑看 `st_flags`，手机看 `ubiquitousItemDownloadingStatus`。这个包只认目录与字节，不认 iCloud。
/// 两个方法都不得阻塞，也不得打开文件：打开一个没有下载的文件会一直等到下载完。
public protocol SyncDownloads {
    func state(of url: URL) -> SyncDownload
    /// 请求下载，不等待
    func request(_ url: URL)
}

// 目录与字节的操作。打开任何文件之前都先过 `list` 给出的状态
struct SyncFiles {
    struct Entry {
        let name: String
        let url: URL
        let state: SyncDownload
    }
    let downloads: SyncDownloads

    /// 列一个目录，按名字的字节排。目录不存在、或它其实不是目录，回 nil；其余错误照抛，不当成空的。
    /// `.名字.icloud` 是没有下载的占位文件，还原成原名；其余点开头的（系统的、写到一半的临时文件）跳过。
    func list(_ dir: URL) throws -> [Entry]? {
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: dir.path) } catch {
            var isDir: ObjCBool = false
            if !FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir) || !isDir.boolValue { return nil }
            throw error
        }
        var out: [ByteKey: Entry] = [:]
        for n in names {
            let mark = ".icloud", hidden = n.utf8.first == 0x2E
            if hidden && !(n.hasSuffix(mark) && n.utf8.count > mark.utf8.count + 1) { continue }
            let name = hidden ? String(n.dropFirst().dropLast(mark.count)) : n
            let url = dir.appendingPathComponent(name)
            if hidden && out[ByteKey(name)] != nil { continue }       // 原文件也在，以它为准
            out[ByteKey(name)] = Entry(name: name, url: url, state: hidden ? .absent : downloads.state(of: url))
        }
        return out.sorted { $0.key < $1.key }.map(\.value)
    }

    /// 文件标识、大小、修改时间。只看目录里的记载，没有下载的也不会引起下载；占位文件没有原名的那一份，回 nil
    func measure(_ url: URL) -> SyncFilePosition? {
        var s = stat()
        return fstatat(AT_FDCWD, url.path, &s, 0) == 0 ? SyncFilePosition(s) : nil
    }

    /// 打开之后再量一次标识与大小：从列目录到打开之间文件可能被换掉，量到的要与读到的是同一份。
    /// `from` 看过现状后给出从哪里读起
    func read(_ url: URL, from: (SyncFilePosition, FileHandle) throws -> Int64) throws -> (bytes: [UInt8], start: Int64, now: SyncFilePosition) {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var s = stat()
        guard fstat(h.fileDescriptor, &s) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var now = SyncFilePosition(s)
        let start = try from(now, h)
        try h.seek(toOffset: UInt64(start))
        let bytes = [UInt8](try h.readToEnd() ?? Data())
        now.size = start + Int64(bytes.count)       // 记实际读到的：读的途中变长或变短，下次都会发现不同
        return (bytes, start, now)
    }
    func read(_ url: URL) throws -> (bytes: [UInt8], now: SyncFilePosition) {
        let r = try read(url) { _, _ in 0 }
        return (r.bytes, r.now)
    }

    /// 追加到末尾并 `fsync`。末尾不是换行，说明上次写到一半断了：先补一个换行，把半行隔开（条文 6.3 第 3 条）
    func append(_ bytes: [UInt8], to url: URL) throws -> SyncFilePosition {
        if !FileManager.default.fileExists(atPath: url.path) { try Data().write(to: url, options: .withoutOverwriting) }
        let h = try FileHandle(forUpdating: url)
        defer { try? h.close() }
        let end = try h.seekToEnd()
        var out = Data()
        if end > 0 {
            try h.seek(toOffset: end - 1)
            if try h.read(upToCount: 1) != Data([0x0A]) { out.append(0x0A) }
            try h.seek(toOffset: end)
        }
        out.append(contentsOf: bytes)
        try h.write(contentsOf: out)
        return try finish(h)
    }

    /// 整份换掉：写进临时文件再改名，读的一方看到的不是旧的就是新的。
    /// 临时文件点开头，读的一方跳过；`.nosync` 结尾，iCloud 不上传；名字固定，中途退出留下的下次会被盖掉
    func replace(_ url: URL, with bytes: [UInt8]) throws -> SyncFilePosition {
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).nosync")
        try Data().write(to: temp)
        let h = try FileHandle(forUpdating: temp)
        defer { try? h.close() }
        try h.write(contentsOf: Data(bytes))
        let p = try finish(h)
        guard rename(temp.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return p
    }
    private func finish(_ h: FileHandle) throws -> SyncFilePosition {
        try h.synchronize()
        var s = stat()
        guard fstat(h.fileDescriptor, &s) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var p = SyncFilePosition(s)
        p.pos = p.size
        return p
    }
}

extension SyncFilePosition {
    init(_ s: stat) {
        self.init(ino: UInt64(s.st_ino), size: Int64(s.st_size), mtime: Double(s.st_mtimespec.tv_sec) + Double(s.st_mtimespec.tv_nsec) / 1e9)
    }
    /// 还是上次读过的那一份，没有变过
    func unchanged(_ now: SyncFilePosition) -> Bool { ino == now.ino && size == now.size && mtime == now.mtime }
}
