import Foundation
#if canImport(Darwin)
import Darwin
#endif

// 每日备份（tts_server.py 的 DailyBackup）：把 BACKUP_TABLES 导出成 <数据文件夹>/backup/reader-YYYYMMDD.json，保留最近 14 份。
// Python 挂在数据库的 on_commit 上：每天第一次写入之后做一次。这里两种用法都有：
//   CoreBackup.shared(app).attach()     挂到 CoreDB.onCommit（registerShell 里已经挂了），和 Python 一样
//   CoreBackup.shared(app).request()    应用启动时请求一次，以后由数据库提交触发
// 写法与 Python 的相同（json.dumps(ensure_ascii=False, indent=1)，栏位照表的顺序）；表比 Python 的 BACKUP_TABLES 多六张，见 tables。
public final class CoreBackup: NSObject, @unchecked Sendable {
    public static let keep = 14                 // BACKUP_KEEP
    // 订阅条目可以重新抓取，整库备份里也有。每日备份只保留订阅来源。
    public static let tables = ["docs", "positions", "heard", "notes", "ask_turns", "prefs", "playlists", "playlist_items", "recipes", "meta", "flags", "ratings",
                                "collections", "collection_papers", "collection_reviews", "collection_columns", "feed_sources", "usage"]

    let db: CoreDB
    public let folder: String
    private let lock = NSLock()
    private var day: String?
    private var attached = false
    private let queue = DispatchQueue(label: "ReaderCore.dailyBackup", qos: .utility)
    private var queued = false
    private var failure: String?
    private var retryAfter = Date.distantPast
    private var retryCount = 0

    private static let regLock = NSLock()
    private static var instances: [ObjectIdentifier: CoreBackup] = [:]
    public static func shared(_ app: CoreApp) -> CoreBackup {
        regLock.lock(); defer { regLock.unlock() }
        if let c = instances[ObjectIdentifier(app)] { return c }
        let c = CoreBackup(db: app.db, folder: CoreDocs.shared(app).dataPath("backup"))
        instances[ObjectIdentifier(app)] = c
        return c
    }
    public init(db: CoreDB, folder: String) { self.db = db; self.folder = folder }

    // 挂到数据库的提交之后（只挂一次）。备份失败不影响那一次写入
    public func attach() {
        lock.lock()
        if attached { lock.unlock(); return }
        attached = true
        lock.unlock()
        db.onCommit.append { [weak self] in self?.enqueue(manual: false) }
    }

    // time.strftime("%Y%m%d")：本地时间的日期
    static func today(_ now: Date = Date()) -> String {
        var t = time_t(now.timeIntervalSince1970), tm = tm()
        localtime_r(&t, &tm)
        return String(format: "%04d%02d%02d", Int(tm.tm_year) + 1900, Int(tm.tm_mon) + 1, Int(tm.tm_mday))
    }

    /// 始终在数据库提交回调之外生成快照及写文件。显式重试可以跳过自动退避。
    public func request() { enqueue(manual: true) }

    private func enqueue(manual: Bool) {
        let now = Date()
        lock.lock()
        guard day != Self.today(now), !queued, manual || now >= retryAfter else { lock.unlock(); return }
        queued = true
        queue.async { [self] in
            lock.lock(); queued = false; lock.unlock()
            _ = try? attempt(Date())
        }
        lock.unlock()
    }

    /// 等当前队列落盘，不等待未来的退避计时器。
    @discardableResult
    public func flush(timeout: TimeInterval = 3) -> Bool {
        let done = DispatchSemaphore(value: 0)
        queue.async { done.signal() }
        return done.wait(timeout: .now() + max(0, timeout)) == .success && lastError == nil
    }

    public static let statusChanged = Notification.Name("ReaderCore.dailyBackupStatusChanged")
    public var lastError: String? { lock.lock(); defer { lock.unlock() }; return failure }

    @discardableResult
    public func runIfDue(now: Date = Date()) throws -> String? { try queue.sync { try attempt(now) } }

    private func status(_ message: String?) {
        lock.lock()
        let changed = failure != message
        failure = message
        retryAfter = message == nil ? .distantPast : Date().addingTimeInterval(60)
        lock.unlock()
        if changed {
            DispatchQueue.main.async { [weak self] in
                if let self { NotificationCenter.default.post(name: Self.statusChanged, object: self) }
            }
        }
    }

    private func attempt(_ now: Date) throws -> String? {
        do {
            let saved = try run(now)
            status(nil)
            retryCount = 0
            return saved
        } catch {
            status("今天的自动备份未完成，请检查备份目录和可用空间。")
            if retryCount < 3 {
                retryCount += 1
                queue.asyncAfter(deadline: .now() + 60) { [weak self] in
                    if let self, self.lastError != nil { self.enqueue(manual: false) }
                }
            }
            throw error
        }
    }

    private func run(_ now: Date) throws -> String? {
        let d = Self.today(now)
        lock.lock(); let complete = day == d; lock.unlock()
        guard !complete else { return nil }
        let target = folder + "/reader-\(d).json"
        if DocsPy.exists(target) {
            // 已有文件损坏时不覆盖，保留给用户恢复。
            guard let bytes = try? DocsPy.readBytes(target),
                  let json = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                  json["tables"] is [String: Any] else { throw ApiError(409, "原有备份无法读取") }
            setDay(d)
            return nil
        }
        var dumped: [(String, [String], [CoreDB.Row])] = []
        try db.snapshot { db in
            guard try db.val("SELECT EXISTS(SELECT 1 FROM docs UNION ALL SELECT 1 FROM positions UNION ALL SELECT 1 FROM notes UNION ALL SELECT 1 FROM ask_turns)") as? Int64 == 1 else { return }
            let synced = try SyncTables.exists(db) && SyncTables.ctl(db, "state") == "on"
            for t in CoreBackup.tables + (synced ? ["sync_docs"] : []) {
                let cols = try db.all("PRAGMA table_info(\(t))").sorted { ($0.int("cid") ?? 0) < ($1.int("cid") ?? 0) }.compactMap { $0.str("name") }
                dumped.append((t, cols, try db.all("SELECT * FROM \(t)")))
            }
        }
        guard !dumped.isEmpty else { return nil }
        try CoreShell.mkdirs(folder)
        let text = CoreBackup.render(dumped, generatedAt: CoreTime.nowISO(now))
        try CoreBackup.atomicWrite(target, Data(text.utf8))
        setDay(d)
        // sorted(folder.glob("reader-????????.json"))[:-BACKUP_KEEP]
        let names = DocsPy.sorted((DocsPy.listDir(folder) ?? []).filter { n in
            let u = DocsPy.sc(n)
            return u.count == 20 && DocsPy.hasPrefix(n, "reader-") && DocsPy.hasSuffix(n, ".json")
        })
        for n in names.dropLast(CoreBackup.keep) { unlink(folder + "/" + n) }
        return target
    }
    private func setDay(_ d: String) { lock.lock(); day = d; lock.unlock() }

    // json.dumps({"app", "kind", "generated_at", "schema", "tables"}, ensure_ascii=False, indent=1)
    static func render(_ tables: [(String, [String], [CoreDB.Row])], generatedAt: String) -> String {
        var out = "{\n \"app\": \"論文朗讀器\",\n \"kind\": \"每日備份\",\n \"generated_at\": " + PJ.str(generatedAt).dumps() + ",\n \"schema\": \(CoreDB.schemaVersion),\n \"tables\": {"
        for (i, (name, cols, rows)) in tables.enumerated() {
            out += (i > 0 ? "," : "") + "\n  " + PJ.str(name).dumps() + ": "
            if rows.isEmpty { out += "[]"; continue }
            out += "["
            for (k, r) in rows.enumerated() {
                out += (k > 0 ? "," : "") + "\n   "
                if cols.isEmpty { out += "{}"; continue }
                out += "{"
                for (j, c) in cols.enumerated() {
                    out += (j > 0 ? "," : "") + "\n    " + PJ.str(c).dumps() + ": " + value(r[c])
                }
                out += "\n   }"
            }
            out += "\n  ]"
        }
        out += (tables.isEmpty ? "" : "\n ") + "}\n}"
        return out
    }
    private static func value(_ v: Any?) -> String {
        switch v {
        case let s as String: return PJ.str(s).dumps()
        case let i as Int64: return String(i)
        case let i as Int: return String(i)
        case let d as Double: return PJ.float(d).dumps()
        default: return "null"                  // NULL；BLOB 在这些表里没有（Python 遇到会报错，整份备份不写）
        }
    }

    // _atomic_write：先写暂存名再改名
    static func atomicWrite(_ path: String, _ data: Data) throws {
        let name = DocsPy.name(path)
        let tmp = DocsPy.parent(path) + "/.\(name).\(getpid())-\(String(format: "%08x", UInt32.random(in: 0...UInt32.max))).tmp"
        defer { if DocsPy.exists(tmp) { unlink(tmp) } }
        try data.write(to: URL(fileURLWithPath: tmp))
        if rename(tmp, path) != 0 { throw docsServerError(DocsOSError(code: errno, path: path).pythonText) }
    }
}
