import Foundation
import SQLite3

// 照 Python 服务的 DB 类：一个连接、一把可重入的锁、每个写入是一个交易（嵌套时用 SAVEPOINT），外层交易提交后依次调用 onCommit。
// 直接读写服务现在用的那个 reader.db，表结构不变。
public final class CoreDB: @unchecked Sendable {
    public static let schemaVersion: Int64 = 18
    // 完整的最新结构（新数据库直接创建）。照 Python 的 SCHEMA_SQL，一字不改
    static let schemaSQL = """
CREATE TABLE IF NOT EXISTS docs(
  id TEXT PRIMARY KEY,
  path TEXT, content_hash TEXT, mtime REAL, size INTEGER,
  title TEXT, root TEXT, bilingual INTEGER NOT NULL DEFAULT 0,
  voice TEXT NOT NULL, source TEXT NOT NULL, prepare TEXT NOT NULL, lang TEXT NOT NULL, read_mode TEXT NOT NULL DEFAULT 'all',
  read_state TEXT NOT NULL DEFAULT 'unread',
  progress INTEGER NOT NULL DEFAULT 0, last_view TEXT, last_pos INTEGER, progress_reset_at TEXT, last_total INTEGER,
  queued INTEGER NOT NULL DEFAULT 0, queue_pos REAL,
  version INTEGER NOT NULL DEFAULT 1, created_at TEXT NOT NULL, updated_at TEXT NOT NULL, archived_at TEXT);
CREATE UNIQUE INDEX IF NOT EXISTS docs_path ON docs(path) WHERE path IS NOT NULL;
CREATE INDEX IF NOT EXISTS docs_queue ON docs(queued, queue_pos);
CREATE TABLE IF NOT EXISTS positions(doc_id TEXT PRIMARY KEY, b INTEGER, h TEXT, t TEXT, updated_at TEXT);
CREATE TABLE IF NOT EXISTS flags(key TEXT PRIMARY KEY, color TEXT NOT NULL, updated_at TEXT);
CREATE TABLE IF NOT EXISTS ratings(key TEXT PRIMARY KEY, level INTEGER NOT NULL, updated_at TEXT);
CREATE TABLE IF NOT EXISTS heard(doc_id TEXT PRIMARY KEY, ranges TEXT NOT NULL DEFAULT '[]');
CREATE TABLE IF NOT EXISTS notes(id TEXT PRIMARY KEY, doc_id TEXT, kind TEXT NOT NULL, text TEXT NOT NULL, anchor TEXT, sec TEXT,
  model TEXT, origin TEXT, created_at TEXT NOT NULL, deleted_at TEXT);
CREATE INDEX IF NOT EXISTS notes_doc ON notes(doc_id);
CREATE TABLE IF NOT EXISTS ask_turns(id TEXT PRIMARY KEY, doc_id TEXT, seq INTEGER NOT NULL, role TEXT NOT NULL, content TEXT NOT NULL,
  prefix TEXT, anchor TEXT, stopped INTEGER NOT NULL DEFAULT 0, usage TEXT, origin TEXT, created_at TEXT NOT NULL, deleted_at TEXT, sent TEXT);
CREATE INDEX IF NOT EXISTS ask_doc ON ask_turns(doc_id, seq);
CREATE TABLE IF NOT EXISTS scripts(doc_id TEXT, family TEXT, script_version TEXT, content_hash TEXT, segments TEXT, registered_at TEXT,
  mtime REAL, params TEXT, PRIMARY KEY(doc_id, family, script_version));
CREATE TABLE IF NOT EXISTS recipes(id TEXT PRIMARY KEY, family TEXT, params TEXT);
CREATE TABLE IF NOT EXISTS files(name TEXT PRIMARY KEY, bytes INTEGER, mtime REAL, recipe_id TEXT, text_hash TEXT, seconds REAL,
  offsets TEXT, machine TEXT, created_at TEXT, last_played TEXT);
CREATE INDEX IF NOT EXISTS files_recipe ON files(recipe_id);
CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT);
CREATE TABLE IF NOT EXISTS prefs(key TEXT PRIMARY KEY, value TEXT);
CREATE TABLE IF NOT EXISTS usage(day TEXT, kind TEXT, amount INTEGER, PRIMARY KEY(day, kind));
CREATE TABLE IF NOT EXISTS events(ts TEXT, kind TEXT, text TEXT);
CREATE INDEX IF NOT EXISTS events_ts ON events(ts);
CREATE TABLE IF NOT EXISTS lib_index(path TEXT PRIMARY KEY, root TEXT, rel TEXT, mtime REAL, size INTEGER, content_hash TEXT,
  title TEXT, bilingual INTEGER, scanned_at TEXT);
CREATE INDEX IF NOT EXISTS lib_hash ON lib_index(content_hash);
CREATE TABLE IF NOT EXISTS playlists(id TEXT PRIMARY KEY, name TEXT NOT NULL, created_at TEXT NOT NULL, updated_at TEXT NOT NULL,
  active INTEGER NOT NULL DEFAULT 0, origin TEXT, pos REAL);
CREATE TABLE IF NOT EXISTS playlist_items(playlist_id TEXT NOT NULL, doc_id TEXT NOT NULL, pos REAL NOT NULL, added_at TEXT NOT NULL,
  PRIMARY KEY(playlist_id, doc_id));
CREATE INDEX IF NOT EXISTS playlist_items_doc ON playlist_items(doc_id);
CREATE TABLE IF NOT EXISTS collections(playlist_id TEXT PRIMARY KEY, kind TEXT NOT NULL DEFAULT 'list', rule TEXT, attrs TEXT, note TEXT,
  note_updated_at TEXT, updated_at TEXT);
CREATE TABLE IF NOT EXISTS collection_papers(playlist_id TEXT NOT NULL, paper_id TEXT NOT NULL, added_at TEXT NOT NULL,
  PRIMARY KEY(playlist_id, paper_id));
CREATE INDEX IF NOT EXISTS collection_papers_paper ON collection_papers(paper_id);
CREATE TABLE IF NOT EXISTS collection_reviews(playlist_id TEXT PRIMARY KEY, generated_at TEXT NOT NULL, model TEXT, options TEXT, paper_ids TEXT NOT NULL,
  text TEXT NOT NULL, sources TEXT NOT NULL, stats TEXT);
CREATE TABLE IF NOT EXISTS collection_columns(playlist_id TEXT NOT NULL, name TEXT NOT NULL, question TEXT NOT NULL, cells TEXT NOT NULL,
  created_at TEXT NOT NULL, updated_at TEXT NOT NULL, PRIMARY KEY(playlist_id, name));
CREATE TABLE IF NOT EXISTS feed_sources(id TEXT PRIMARY KEY, kind TEXT NOT NULL, value TEXT NOT NULL, label TEXT NOT NULL, resolved TEXT,
  created_at TEXT NOT NULL, last_fetch_at TEXT, last_error TEXT, last_new INTEGER NOT NULL DEFAULT 0);
CREATE TABLE IF NOT EXISTS feed_items(id TEXT PRIMARY KEY, doi TEXT, title TEXT NOT NULL, authors TEXT, journal TEXT, year INTEGER, published TEXT,
  abstract TEXT, url TEXT, oa_url TEXT, sources TEXT NOT NULL, first_seen TEXT NOT NULL, state TEXT NOT NULL DEFAULT 'new', state_at TEXT,
  title_zh TEXT, abstract_zh TEXT);
"""
    // 版本 n → 从 n-1 升到 n 的步骤（照 Python 的 SCHEMA_STEPS）。add：已经有这个字段就略过；drop：没有这个字段就略过；sql：数据的转换
    enum Step { case add(String, String), drop(String, String), sql(String) }
    static let schemaSteps: [Int64: [Step]] = [
        2: [.add("ask_turns", "deleted_at TEXT")],
        3: [.add("scripts", "mtime REAL"), .add("scripts", "params TEXT"), .add("files", "kind TEXT")],
        4: [.add("ask_turns", "sent TEXT")],
        5: [.add("docs", "done_at TEXT")],
        6: [.drop("docs", "parser"),
            .sql("DELETE FROM positions WHERE b IS NULL AND h IS NULL"),
            .drop("positions", "v1_idx"), .drop("positions", "v1_rules"),
            .sql("UPDATE files SET recipe_id=NULL, text_hash=NULL WHERE kind IS NOT 'new'"),
            .drop("files", "kind"),
            .sql("DROP TABLE IF EXISTS audio_sets"),
            .sql("DROP TABLE IF EXISTS migrations"),
            .sql("DELETE FROM meta WHERE key IN ('legacy', 'current', 'audio_model', 'v2_since', 'playlists_migrated', 'playlist_hint')"),
            .sql("DELETE FROM prefs WHERE key IN ('ui_version', 'intro_seen')"),
            .sql("UPDATE docs SET done_at=updated_at WHERE read_state='done' AND done_at IS NULL"),
            .sql("DELETE FROM notes WHERE doc_id IS NULL"),
            .sql("DELETE FROM ask_turns WHERE doc_id IS NULL")],
        7: [.add("docs", "archived_at TEXT")],
        8: [.drop("docs", "cloud_ok")],
        9: [.sql("DELETE FROM prefs WHERE key='auto_next'"), .drop("docs", "done_at")],
        10: [.add("docs", "read_mode TEXT NOT NULL DEFAULT 'all'")],
        11: [.add("docs", "progress INTEGER NOT NULL DEFAULT 0"), .add("docs", "last_view TEXT"), .add("docs", "last_pos INTEGER"), .add("docs", "progress_reset_at TEXT")],
        12: [.add("docs", "last_total INTEGER")],
        13: [.sql("CREATE TABLE IF NOT EXISTS flags(key TEXT PRIMARY KEY, color TEXT NOT NULL, updated_at TEXT)")],
        14: [.add("playlists", "pos REAL")],
        15: [.sql("CREATE TABLE IF NOT EXISTS ratings(key TEXT PRIMARY KEY, level INTEGER NOT NULL, updated_at TEXT)")],
    ]
    public typealias Row = [String: Any]
    private var db: OpaquePointer?
    private let lock = NSRecursiveLock()
    private var depth = 0
    public var onCommit: [() -> Void] = []
    public let path: String

    public struct Failure: LocalizedError { public let message: String; public var errorDescription: String? { message } }

    public init(path: String, readOnly: Bool = false) throws {
        self.path = path
        // 可写时：文件不存在就新建（连同文件夹）
        if !readOnly { try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true) }
        let flags = (readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK else {
            let m = db.map { String(cString: sqlite3_errmsg($0)) } ?? "打不开"
            sqlite3_close(db); throw Failure(message: "打不开数据库：\(m)")
        }
        sqlite3_busy_timeout(db, 10000)
        if !readOnly { try run("PRAGMA journal_mode=WAL"); try run("PRAGMA synchronous=NORMAL") }
        // DB._migrate。新数据库：照 schemaSQL 创建最新结构。旧数据库：先补上缺少的表与索引（全部是 IF NOT EXISTS），再逐版升级。都在一个交易里，失败就维持原状
        let v = try val("PRAGMA user_version") as? Int64 ?? 0
        if v > Self.schemaVersion { sqlite3_close(db); db = nil; throw Failure(message: "reader.db 的表结构版本 \(v) 比这个程序（\(Self.schemaVersion)）新，请更新程序") }
        if v < Self.schemaVersion {
            if readOnly { sqlite3_close(db); db = nil; throw Failure(message: "reader.db 的表结构版本是 \(v)，这个内核只认 \(Self.schemaVersion)") }
            try tx {
                for stmt in Self.schemaSQL.components(separatedBy: ";").map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) where !stmt.isEmpty { try run(stmt) }
                if v > 0 {
                    for n in (v + 1)...Self.schemaVersion { for op in Self.schemaSteps[n] ?? [] { try step(op) } }
                }
                try run("PRAGMA user_version=\(Self.schemaVersion)")
            }
        }
        if !readOnly {
            try run("CREATE TABLE IF NOT EXISTS inbox_events(item TEXT NOT NULL, field TEXT NOT NULL, payload TEXT NOT NULL, at INTEGER NOT NULL, PRIMARY KEY(item,field)) WITHOUT ROWID")
            try run("CREATE TABLE IF NOT EXISTS inbox_dates(item TEXT NOT NULL,day TEXT NOT NULL,PRIMARY KEY(item,day)) WITHOUT ROWID")
            try run("CREATE INDEX IF NOT EXISTS inbox_dates_by_day ON inbox_dates(day,item)")
            try run("CREATE TABLE IF NOT EXISTS inbox_flags(item TEXT PRIMARY KEY,extra TEXT NOT NULL) WITHOUT ROWID")
            try run("CREATE TABLE IF NOT EXISTS inbox_links(item TEXT NOT NULL,project TEXT NOT NULL,paper TEXT,PRIMARY KEY(item,project)) WITHOUT ROWID")
        }
        // Optional inbox metadata. v18 clients name their columns explicitly and
        // can still open this database after rolling back the application.
        if !readOnly && v > 0 {
            let columns = Set(try all("PRAGMA table_info(feed_items)").compactMap { $0.str("name") })
            if !columns.isEmpty && !columns.isSuperset(of: ["title_zh", "abstract_zh"]) {
                try tx {
                    try step(.add("feed_items", "title_zh TEXT"))
                    try step(.add("feed_items", "abstract_zh TEXT"))
                }
            }
        }
    }
    // DB._step
    private func step(_ op: Step) throws {
        func columns(_ table: String) throws -> Set<String> { Set(try all("PRAGMA table_info(\(table))").compactMap { $0["name"] as? String }) }
        switch op {
        case .add(let table, let def):
            let name = String(def.split(separator: " ").first ?? "")
            let cols = try columns(table)
            if !cols.isEmpty, !cols.contains(name) { try run("ALTER TABLE \(table) ADD COLUMN \(def)") }
        case .drop(let table, let col):
            if (try columns(table)).contains(col) { try run("ALTER TABLE \(table) DROP COLUMN \(col)") }
        case .sql(let sql): try run(sql)
        }
    }
    deinit { sqlite3_close(db) }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private func prepare(_ sql: String, _ args: [Any?]) throws -> OpaquePointer {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK, let st else { throw Failure(message: String(cString: sqlite3_errmsg(db)) + "：" + sql) }
        for (i, a) in args.enumerated() {
            let n = Int32(i + 1)
            switch a {
            case nil, is NSNull: sqlite3_bind_null(st, n)
            case let v as String: let u = Array(v.utf8); _ = u.withUnsafeBufferPointer { sqlite3_bind_text(st, n, UnsafeRawPointer($0.baseAddress)?.assumingMemoryBound(to: CChar.self), Int32(u.count), Self.transient) }      // 带长度：文字里有 NUL 也整段写进去
            case let v as Bool: sqlite3_bind_int64(st, n, v ? 1 : 0)
            case let v as Int: sqlite3_bind_int64(st, n, Int64(v))
            case let v as Int64: sqlite3_bind_int64(st, n, v)
            case let v as Double: sqlite3_bind_double(st, n, v)
            case let v as Data: _ = v.withUnsafeBytes { sqlite3_bind_blob(st, n, $0.baseAddress, Int32(v.count), Self.transient) }
            case let v as NSNumber: if CFNumberIsFloatType(v) { sqlite3_bind_double(st, n, v.doubleValue) } else { sqlite3_bind_int64(st, n, v.int64Value) }
            default: sqlite3_finalize(st); throw Failure(message: "不能写进数据库的值：\(String(describing: a))")
            }
        }
        return st
    }
    private func read(_ st: OpaquePointer) -> Row {
        var row: Row = [:]
        for i in 0..<sqlite3_column_count(st) {
            let name = String(cString: sqlite3_column_name(st, i))
            switch sqlite3_column_type(st, i) {
            case SQLITE_INTEGER: row[name] = sqlite3_column_int64(st, i)
            case SQLITE_FLOAT: row[name] = sqlite3_column_double(st, i)
            case SQLITE_NULL: row[name] = NSNull()
            case SQLITE_BLOB:
                let n = Int(sqlite3_column_bytes(st, i)); row[name] = sqlite3_column_blob(st, i).map { Data(bytes: $0, count: n) } ?? Data()
            default:
                // 文字按原样的字节读，不经过系统的字符串规范化
                let n = Int(sqlite3_column_bytes(st, i))
                row[name] = String(decoding: sqlite3_column_blob(st, i).map { Data(bytes: $0, count: n) } ?? Data(), as: UTF8.self)
            }
        }
        return row
    }

    public func all(_ sql: String, _ args: [Any?] = []) throws -> [Row] {
        lock.lock(); defer { lock.unlock() }
        let st = try prepare(sql, args); defer { sqlite3_finalize(st) }
        var rows: [Row] = []
        while true {
            let rc = sqlite3_step(st)
            if rc == SQLITE_ROW { rows.append(read(st)) } else if rc == SQLITE_DONE { break } else { throw Failure(message: String(cString: sqlite3_errmsg(db)) + "：" + sql) }
        }
        return rows
    }
    public func one(_ sql: String, _ args: [Any?] = []) throws -> Row? { try all(sql, args).first }
    // 第一行第一列；没有行或是空值时为 nil
    public func val(_ sql: String, _ args: [Any?] = []) throws -> Any? {
        lock.lock(); defer { lock.unlock() }
        let st = try prepare(sql, args); defer { sqlite3_finalize(st) }
        switch sqlite3_step(st) {
        case SQLITE_DONE: return nil
        case SQLITE_ROW: if sqlite3_column_type(st, 0) == SQLITE_NULL { return nil }
        default: throw Failure(message: String(cString: sqlite3_errmsg(db)) + "：" + sql)
        }
        let name = String(cString: sqlite3_column_name(st, 0))
        return read(st)[name]
    }
    // 写入；返回改动的行数。lastRowID 另取
    @discardableResult public func run(_ sql: String, _ args: [Any?] = []) throws -> Int {
        lock.lock(); defer { lock.unlock() }
        _ = try all(sql, args)
        return Int(sqlite3_changes(db))
    }
    public var lastRowID: Int64 { lock.lock(); defer { lock.unlock() }; return sqlite3_last_insert_rowid(db) }

    // BEGIN IMMEDIATE … COMMIT；嵌套时用 SAVEPOINT。出错整个退回并把错误原样抛出
    public func tx<T>(_ body: () throws -> T) throws -> T {
        try transaction(readOnly: false, body)
    }

    // WAL 下从单独的只读连接取得同一时间点的各表，不阻塞应用写入，也不触发提交回调。
    func snapshot<T>(_ body: (CoreDB) throws -> T) throws -> T {
        let source = path == ":memory:" || path.isEmpty ? self : try CoreDB(path: path, readOnly: true)
        return try source.transaction(readOnly: true) { try body(source) }
    }

    private func transaction<T>(readOnly: Bool, _ body: () throws -> T) throws -> T {
        lock.lock(); defer { lock.unlock() }
        let d = depth
        try run(d == 0 ? (readOnly ? "BEGIN" : "BEGIN IMMEDIATE") : "SAVEPOINT sp\(d)")
        depth += 1
        let out: T
        do {
            out = try body()
            try run(d == 0 ? "COMMIT" : "RELEASE sp\(d)")
        } catch {
            depth = d
            // COMMIT 失败时 SQLite 可能仍处在原来的交易里，也可能已经自动回滚。
            if sqlite3_get_autocommit(db) == 0 {
                if d == 0 { try? run("ROLLBACK") }
                else { try? run("ROLLBACK TO sp\(d)"); try? run("RELEASE sp\(d)") }
            }
            throw error
        }
        depth = d
        if d == 0 && !readOnly { onCommit.forEach { $0() } }
        return out
    }
}

public extension Dictionary where Key == String, Value == Any {
    func str(_ k: String) -> String? { self[k] as? String }
    func int(_ k: String) -> Int? { (self[k] as? Int64).map(Int.init) ?? (self[k] as? Int) ?? (self[k] as? NSNumber)?.intValue }
    func num(_ k: String) -> Double? { (self[k] as? Double) ?? (self[k] as? Int64).map(Double.init) ?? (self[k] as? NSNumber)?.doubleValue }
    var jsonReady: [String: Any] { mapValues { $0 is Data ? NSNull() : $0 } }
}
