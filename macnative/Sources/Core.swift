import Foundation
import ReaderCore
import SQLite3

// Mac 版始终使用进程内 Swift 内核。候选包与正式包分开保存所有本地状态。
enum Core {
    private static let env = ProcessInfo.processInfo.environment
    nonisolated(unsafe) static var failure: String?
    static let production = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/論文朗讀器").standardizedFileURL
    private static let official = Bundle.main.bundleIdentifier == "local.paperreader.macnative" && env["READER_CORE_DATA"] == nil && env["READER_BASE"] == nil
    private static let dataDir: URL = {
        if let path = env["READER_CORE_DATA"] { return URL(fileURLWithPath: path.expandingTildeInPath).standardizedFileURL }
        if official { return production }
        return production.deletingLastPathComponent().appendingPathComponent(next ? "PaperReader-Open" : "PaperReader-Open-Preview", isDirectory: true)
    }()
    static var dev: Bool { !official }
    static var deskScope: String { dataDir.path }
    static var next: Bool { PreviewServices.nextBundle }
    static var isolatedBundle: Bool { PreviewServices.previewBundle }
    static var candidate: Bool { PreviewServices.active }
    static let currentSnapshot = Data("1.3.1".utf8)
    static var paid: Bool {
        get { PreviewServices.enabled }
        set {
            PreviewServices.enabled = newValue
            if let instance = box { CoreSynth.shared(instance.app).resetCloud() }
        }
    }
    private static func openSafely(_ dir: URL) throws {
        let fm = FileManager.default
        let dest = dir.resolvingSymlinksInPath().standardizedFileURL.path
        let prod = production.resolvingSymlinksInPath().standardizedFileURL.path
        let db = dir.appendingPathComponent("reader.db")
        if next {
            let oldPreview = production.deletingLastPathComponent().appendingPathComponent("PaperReader-Open-Preview").resolvingSymlinksInPath().path
            guard dest != oldPreview, !dest.hasPrefix(oldPreview + "/"),
                  (try? dir.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else {
                throw ApiError(403, "新版必须使用独立的本机资料目录。")
            }
            for item in ["reader.db", "reader.db-wal", "reader.db-shm", "imports", "paperlib", "backup", "tts_cache", "tts_config.json", "local-pdf", "PDF 转换"] {
                let file = dir.appendingPathComponent(item)
                var info = stat()
                if lstat(file.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFLNK || ((info.st_mode & S_IFMT) == S_IFREG && info.st_nlink > 1) {
                    throw ApiError(409, "资料目录中的文件链接不安全，启动已停止。")
                }
            }
        }
        var sourceStat = stat(), targetStat = stat()
        let same = stat(production.appendingPathComponent("reader.db").path, &sourceStat) == 0 &&
            stat(db.path, &targetStat) == 0 && sourceStat.st_dev == targetStat.st_dev && sourceStat.st_ino == targetStat.st_ino
        if !official && (same || dest == prod || dest.hasPrefix(prod + "/") ||
            db.resolvingSymlinksInPath().path.hasPrefix(prod + "/")) {
            throw ApiError(403, "测试副本不能使用正式资料库。")
        }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if (try? db.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            throw ApiError(409, "资料库是符号链接，请检查资料目录。")
        }
        if !fm.fileExists(atPath: db.path) {
            // 空白新安装允许建库，有旧数据痕迹时避免静默建空库。
            let files = try fm.contentsOfDirectory(atPath: dir.path)
            if files.contains(where: { ["reader.db-shm", "reader.db-wal", "imports", "backup", "backups"].contains($0) }) {
                throw ApiError(409, "找不到原资料库，但检测到旧数据。请先从备份恢复，已停止创建空库。")
            }
        }
    }

    private struct Box { let app: CoreApp; let backend: LocalBackend }
    private static let openLock = NSLock()
    nonisolated(unsafe) private static var opened: Box?
    private static var box: Box? {
        openLock.lock(); defer { openLock.unlock() }
        return opened
    }

    // 在第一次使用新版本迁移表结构前，连同 WAL 中已提交的记录一起备份并复核。
    static func snapshot(_ dir: URL) throws {
        let source = dir.appendingPathComponent("reader.db")
        let folder = dir.appendingPathComponent("backup", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let dst = folder.appendingPathComponent("reader_1.3前_\(UUID().uuidString).db")
        let failure = ApiError(500, "未能完整备份或校验旧资料库。请检查磁盘空间并退出旧版后重试。")
        var src: OpaquePointer?, out: OpaquePointer?
        defer { sqlite3_close(src); sqlite3_close(out) }
        guard sqlite3_open_v2(source.path, &src, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_open_v2(dst.path, &out, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
              let copy = sqlite3_backup_init(out, "main", src, "main") else { throw failure }
        let rc = sqlite3_backup_step(copy, -1)
        guard sqlite3_backup_finish(copy) == SQLITE_OK, rc == SQLITE_DONE else { throw failure }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(out, "PRAGMA quick_check", -1, &stmt, nil) == SQLITE_OK,
              sqlite3_step(stmt) == SQLITE_ROW, let value = sqlite3_column_text(stmt, 0),
              String(cString: value) == "ok" else { throw failure }
    }

    static var ready: Bool {
        openLock.lock(); defer { openLock.unlock() }
        if opened != nil { return true }
        failure = nil
        let dir = dataDir
        do {
            try openSafely(dir)
            let marker = dir.appendingPathComponent(".upgrade-complete")
            let version = currentSnapshot
            let migrating = (official || next) && FileManager.default.fileExists(atPath: dir.appendingPathComponent("reader.db").path)
                && (try? Data(contentsOf: marker)) != version
            if migrating { try snapshot(dir) }
            if dev { setenv("READER_DEV", "1", 1) }
            let app = try CoreApp(dataDir: dir, dev: dev)
            let b = LocalBackend()
            CoreRoutes.registerAll(b, app)
            CoreBackup.shared(app).attach()
            CoreBackup.shared(app).request()
            opened = Box(app: app, backend: b)
            if official || next, (try? Data(contentsOf: marker)) != version {
                try? version.write(to: marker, options: .atomic)
            }
            return true
        } catch let error as ApiError { failure = error.message; return false }
        catch { failure = "内核启动失败：\(error.localizedDescription)"; return false }
    }

    // 界面拼好的 URLRequest（地址在 API.base 底下）→ 内核的请求
    private static func request(_ r: URLRequest, body: Data? = nil) -> BackendRequest {
        let url = r.url ?? API.base
        var path = url.path
        let root = API.base.path
        if !root.isEmpty, root != "/", path.hasPrefix(root) { path = String(path.dropFirst(root.count)) }
        var query: [String: String] = [:]
        for q in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [] { query[q.name] = q.value ?? "" }
        var out = BackendRequest(r.httpMethod ?? "GET", path, query: query, body: body ?? r.httpBody, contentType: r.value(forHTTPHeaderField: "Content-Type"))
        for (k, v) in r.allHTTPHeaderFields ?? [:] { out.headers[k] = v }
        return out
    }
    private static func missing() -> Error { APIError.http(0, #"{"error":"\#(failure ?? "内核启动失败")"}"#) }

    static func send(_ r: URLRequest, body: Data? = nil) async throws -> (Data, URLResponse) {
        guard let b = box?.backend else { throw missing() }
        let res = try await b.send(request(r, body: body))
        let h = HTTPURLResponse(url: r.url ?? API.base, statusCode: res.status, httpVersion: "HTTP/1.1", headerFields: res.headers)!
        return (res.body, h)
    }
    static func lines(_ r: URLRequest) -> AsyncThrowingStream<String, Error> {
        guard let b = box?.backend else { return AsyncThrowingStream { $0.finish(throwing: missing()) } }
        return b.lines(request(r))
    }
    // 交给系统控件直接读的文件（音频、PDF、图）
    static func resource(_ path: String, _ query: [String: String] = [:]) -> URL? { box?.backend.resourceURL(path.hasPrefix("/") ? String(path.dropFirst()) : path, query: query) }

    // 应用退出时停止转换和语音合成。
    static func shutdown() {
        guard let app = box?.app else { return }
        CoreShell.shared(app).shutdown()
    }
    // 有没有在做的事：合成、转换、文献处理
    static var busy: Bool { guard let app = box?.app else { return false }; let b = CoreShell.shared(app).busy; return b.synth || b.imports || b.builds }

    // 后台工作期间向系统登记，完成后解除。
    nonisolated(unsafe) private static var awake: NSObjectProtocol?
    nonisolated(unsafe) private static var awakeTimer: Timer?
    @MainActor static func keepAwakeWhileBusy() {
        guard awakeTimer == nil else { return }
        awakeTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { _ in
            let b = busy
            if b, awake == nil { awake = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .suddenTerminationDisabled], reason: "文献阅读器：正在合成或处理文献") }
            else if !b, let a = awake { ProcessInfo.processInfo.endActivity(a); awake = nil }
        }
    }
    static let backupStatusChanged = CoreBackup.statusChanged
    static var backupFailure: String? { box.flatMap { CoreBackup.shared($0.app).lastError } }
    static func retryBackup() async {
        guard let app = box?.app else { return }
        let backup = CoreBackup.shared(app)
        await Task.detached(priority: .utility) {
            backup.request()
            _ = backup.flush(timeout: 10)
        }.value
    }

    static var registered: [String] { (box?.backend.registered ?? []) + (box?.backend.registeredLines ?? []).map { "lines " + $0 } }
}

private extension String {
    var expandingTildeInPath: String { (self as NSString).expandingTildeInPath }
}

/// 阅读稿按界面的块切开，每块含哪几个标准序号（条文 3.4）。切法与对齐都在内核（ReaderDraft），界面只读结果，不另写一份
final class DraftChunks: @unchecked Sendable {
    struct Chunk { let text: String; let blocks: Range<Int>; let comment: Bool }
    private let draft: ReaderDraft
    let chunks: [Chunk]
    /// 标准切段的块数（上报阅读进度时的总数）
    var total: Int { draft.total }
    init(_ md: String) {
        draft = ReaderDraft(md)
        chunks = draft.chunks.map { Chunk(text: $0.text, blocks: $0.blocks, comment: $0.comment) }
    }
    /// 引文在 `range` 的哪一个标准块里（比较时不计空白、全半角与繁简）；都没有回 nil
    func block(of quote: String, in range: Range<Int>) -> Int? { draft.block(of: quote, in: range) }
}
