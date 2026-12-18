import Foundation
import SQLite3
import ReaderSync

// ReaderSync 的 SQLite 适配。字段与索引对齐共用包的公开接口测试，
// 额外保留本机最后可见文本的编辑依据，重启后也能辨认同一笔未落库记录。
final class MobileSyncEngineStore: SyncStore {
    private var db: OpaquePointer?
    private let lock = NSRecursiveLock()
    private var depth = 0
    private static var now: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    enum Failure: LocalizedError {
        case unavailable, damaged, tooNew
        var errorDescription: String? {
            switch self {
            case .unavailable: return "无法读写本机同步记录，请检查可用空间和文件权限。"
            case .damaged: return "本机同步记录无法读取，原记录已保留。"
            case .tooNew: return "本机同步记录来自更高版本，请先更新阅读器。"
            }
        }
    }
    init(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK
        else { throw Failure.unavailable }
        sqlite3_busy_timeout(db, 2_000)
        let version = try scalar("PRAGMA user_version")
        guard version <= 1 else { throw Failure.tooNew }
        try run("PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL")
        try transaction {
            try run("""
        CREATE TABLE IF NOT EXISTS sync_ctl(k TEXT PRIMARY KEY, v TEXT);
        CREATE TABLE IF NOT EXISTS sync_items(
          c TEXT NOT NULL, k TEXT NOT NULL, f TEXT NOT NULL, t INTEGER NOT NULL, d TEXT NOT NULL, base TEXT, val TEXT NOT NULL,
          owner TEXT NOT NULL, owner2 TEXT, applied INTEGER NOT NULL DEFAULT 0,
          lt INTEGER, ld TEXT, lval TEXT, lbase TEXT, PRIMARY KEY(c, k, f)) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS sync_items_owner ON sync_items(owner);
        CREATE INDEX IF NOT EXISTS sync_items_owner2 ON sync_items(owner2) WHERE owner2 IS NOT NULL;
        CREATE INDEX IF NOT EXISTS sync_items_wait ON sync_items(applied) WHERE applied=0;
        CREATE TABLE IF NOT EXISTS sync_held(c TEXT NOT NULL, k TEXT NOT NULL, f TEXT NOT NULL, PRIMARY KEY(c, k, f)) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS sync_own(
          c TEXT NOT NULL, k TEXT NOT NULL, f TEXT NOT NULL, t INTEGER NOT NULL, d TEXT NOT NULL, n INTEGER,
          base TEXT, val TEXT NOT NULL, slow INTEGER NOT NULL DEFAULT 0, out INTEGER NOT NULL DEFAULT 0, wrote INTEGER,
          PRIMARY KEY(c, k, f)) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS sync_own_out ON sync_own(out) WHERE out=0;
        CREATE TABLE IF NOT EXISTS sync_files(
          d TEXT NOT NULL, name TEXT NOT NULL, ino INTEGER, size INTEGER, mtime REAL, pos INTEGER NOT NULL DEFAULT 0,
          bad INTEGER NOT NULL DEFAULT 0, newer INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(d, name));
        CREATE TABLE IF NOT EXISTS sync_lost(
          c TEXT NOT NULL, k TEXT NOT NULL, f TEXT NOT NULL, t INTEGER NOT NULL, d TEXT NOT NULL, val TEXT NOT NULL,
          why TEXT NOT NULL, at INTEGER NOT NULL, PRIMARY KEY(c, k, f, t, d)) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS sync_devices(d TEXT PRIMARY KEY, kind TEXT NOT NULL, name TEXT NOT NULL, app TEXT NOT NULL, wrote INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS sync_usage_base(day TEXT NOT NULL, kind TEXT NOT NULL, n INTEGER NOT NULL, PRIMARY KEY(day, kind));
        PRAGMA user_version=1;
        """)
            let known = SyncCatalog.current.known.joined(separator: "\n")
            if try control("known") != known {
                try run("DELETE FROM sync_files")
                try setControl("known", known)
            }
        }
    }
    deinit { sqlite3_close_v2(db) }

    private func run(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Failure.unavailable }
    }

    private struct Row {
        let s: OpaquePointer
        func int(_ i: Int32) -> Int64? { sqlite3_column_type(s, i) == SQLITE_NULL ? nil : sqlite3_column_int64(s, i) }
        func number(_ i: Int32) throws -> Int64 {
            guard let v = int(i) else { throw Failure.damaged }
            return v
        }
        func real(_ i: Int32) -> Double { sqlite3_column_double(s, i) }
        func text(_ i: Int32) -> String? {
            sqlite3_column_text(s, i).flatMap {
                String(bytes: UnsafeBufferPointer(start: $0, count: Int(sqlite3_column_bytes(s, i))), encoding: .utf8)
            }
        }
        func required(_ i: Int32) throws -> String {
            guard let v = text(i) else { throw Failure.damaged }
            return v
        }
    }

    private func query<T>(_ sql: String, _ args: [Any?], _ read: (Row) throws -> T) throws -> [T] {
        lock.lock(); defer { lock.unlock() }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let s = statement else { throw Failure.unavailable }
        defer { sqlite3_finalize(s) }
        guard sqlite3_bind_parameter_count(s) == args.count else { throw Failure.damaged }
        for (i, a) in args.enumerated() {
            let n = Int32(i + 1), rc: Int32
            switch a {
            case let v as String:
                guard let count = Int32(exactly: v.utf8.count) else { throw Failure.unavailable }
                rc = sqlite3_bind_text(s, n, v, count, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            case let v as Int64: rc = sqlite3_bind_int64(s, n, v)
            case let v as Double: rc = sqlite3_bind_double(s, n, v)
            case nil: rc = sqlite3_bind_null(s, n)
            default: throw Failure.damaged
            }
            guard rc == SQLITE_OK else { throw Failure.unavailable }
        }
        var out: [T] = []
        while true {
            switch sqlite3_step(s) {
            case SQLITE_ROW: out.append(try read(Row(s:s)))
            case SQLITE_DONE: return out
            default: throw Failure.unavailable
            }
        }
    }
    private func exec(_ sql: String, _ args: [Any?]) throws { _ = try query(sql, args) { _ in } }
    private func scalar(_ sql: String, _ args: [Any?] = []) throws -> Int64 {
        try query(sql, args) { $0.int(0) ?? 0 }.first ?? 0
    }

    // SyncLog 的游标读写有些不在交易内，因此每条单独语句也必须经同一把锁。
    func transaction<T>(_ body: () throws -> T) throws -> T {
        lock.lock(); defer { lock.unlock() }
        let name = "s\(depth)", outer = depth == 0
        try run(outer ? "BEGIN IMMEDIATE" : "SAVEPOINT \(name)")
        depth += 1
        defer { depth -= 1 }
        do {
            let value = try body()
            try run(outer ? "COMMIT" : "RELEASE \(name)")
            return value
        } catch {
            _ = try? run(outer ? "ROLLBACK" : "ROLLBACK TO \(name); RELEASE \(name)")
            throw error
        }
    }

    // ---------- 登记项 ----------
    private static func stamp(_ b: SyncStamp?) throws -> String? { try b.map { String(decoding: try SyncCodec.canonical($0.json), as: UTF8.self) } }
    private static func base(_ s: String?) throws -> SyncStamp? { try s.flatMap { SyncStamp(try SyncCodec.object("{\"b\":\($0)}")["b"]) } }
    private let columns = "c,k,f,t,d,base,val,owner,owner2,applied,lt,ld,lval,lbase"
    private func item(_ r: Row) throws -> SyncItem {
        let key = try SyncKey(r.required(0), r.required(1), r.required(2))
        let last = try r.int(10).map { SyncRecord(key, t: $0, d: try r.required(11), b: try Self.base(r.text(13)), val: try SyncCodec.object(r.required(12))) }
        return try SyncItem(record: SyncRecord(key, t: r.number(3), d: r.required(4), b: try MobileSyncEngineStore.base(r.text(5)), val: try SyncCodec.object(r.required(6))),
                        applied: r.int(9) == 1, previous: last, owner: r.required(7), owner2: r.text(8))
    }
    private func items(_ rest: String, _ args: [Any?]) throws -> [SyncItem] { try query("SELECT \(columns) FROM sync_items WHERE \(rest)", args, item) }

    func item(_ key: SyncKey) throws -> SyncItem? { try items("c=? AND k=? AND f=?", [key.c, key.k, key.f]).first }
    func put(_ i: SyncItem) throws {
        let r = i.record
        try exec("INSERT OR REPLACE INTO sync_items(\(columns)) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                 [r.key.c, r.key.k, r.key.f, r.t, r.d, try MobileSyncEngineStore.stamp(r.b), try SyncCodec.text(r.val), i.owner, i.owner2, Int64(i.applied ? 1 : 0),
                  i.previous?.t, i.previous?.d, try i.previous.map { try SyncCodec.text($0.val) }, try Self.stamp(i.previous?.b)])
    }
    // 分成两句合起来，各用各的索引；用 OR 的话两个索引都可能用不上
    func items(owner: String) throws -> [SyncItem] {
        try query("SELECT \(columns) FROM sync_items WHERE owner=?1 UNION ALL SELECT \(columns) FROM sync_items WHERE owner2=?1 AND owner<>?1", [owner], item)
    }
    func items(owner: String, c: String) throws -> [SyncItem] {
        try query("SELECT \(columns) FROM sync_items WHERE owner=?1 AND c=?2 UNION ALL SELECT \(columns) FROM sync_items WHERE owner2=?1 AND c=?2 AND owner<>?1", [owner, c], item)
    }
    func items(c: String, k: String) throws -> [SyncItem] { try items("c=? AND k=?", [c, k]) }
    func items(c: String, f: String?) throws -> [SyncItem] { try f.map { try items("c=? AND f=?", [c, $0]) } ?? items("c=?", [c]) }
    func pending() throws -> [SyncItem] {
        try items("applied=0 AND NOT EXISTS (SELECT 1 FROM sync_held h WHERE h.c=sync_items.c AND h.k=sync_items.k AND h.f=sync_items.f)", [])
    }

    // ---------- 本机写出的 ----------
    private func owns(_ rest: String, _ args: [Any?]) throws -> [SyncOwn] {
        try query("SELECT c,k,f,t,d,base,val,n,out,slow,wrote FROM sync_own WHERE \(rest)", args) { r in
            try SyncOwn(record: SyncRecord(SyncKey(r.required(0), r.required(1), r.required(2)), t: r.number(3), d: r.required(4), b: try MobileSyncEngineStore.base(r.text(5)), val: try SyncCodec.object(r.required(6))),
                    n: r.int(7), written: r.int(8) == 1, slow: r.int(9) == 1, wrote: r.int(10))
        }
    }
    func own(_ key: SyncKey) throws -> SyncOwn? { try owns("c=? AND k=? AND f=?", [key.c, key.k, key.f]).first }
    func putOwn(_ o: SyncOwn) throws {
        let r = o.record
        try exec("INSERT OR REPLACE INTO sync_own(c,k,f,t,d,base,val,n,out,slow,wrote) VALUES(?,?,?,?,?,?,?,?,?,?,?)",
                 [r.key.c, r.key.k, r.key.f, r.t, r.d, try MobileSyncEngineStore.stamp(r.b), try SyncCodec.text(r.val), o.n, Int64(o.written ? 1 : 0), Int64(o.slow ? 1 : 0), o.wrote])
    }
    func unwritten() throws -> [SyncOwn] { try owns("out=0", []) }
    func own(after: SyncKey?, limit: Int) throws -> [SyncOwn] {
        try owns("(c,k,f) > (?,?,?) ORDER BY c,k,f LIMIT ?", [after?.c ?? "", after?.k ?? "", after?.f ?? "", Int64(limit)])
    }

    func held(_ key: SyncKey) throws -> Bool { try !query("SELECT 1 FROM sync_held WHERE c=? AND k=? AND f=?", [key.c, key.k, key.f]) { _ in true }.isEmpty }
    func setHeld(_ key: SyncKey, _ on: Bool) throws {
        try exec(on ? "INSERT OR IGNORE INTO sync_held(c,k,f) VALUES(?,?,?)" : "DELETE FROM sync_held WHERE c=? AND k=? AND f=?", [key.c, key.k, key.f])
    }
    func allHeld() throws -> [SyncKey] { try query("SELECT c,k,f FROM sync_held", []) { try SyncKey($0.required(0), $0.required(1), $0.required(2)) } }

    // ---------- 其余 ----------
    func addLost(_ r: SyncRecord, _ why: SyncLostReason) throws {
        try exec("INSERT OR IGNORE INTO sync_lost(c,k,f,t,d,val,why,at) VALUES(?,?,?,?,?,?,?,?)", [r.key.c, r.key.k, r.key.f, r.t, r.d, try SyncCodec.text(r.val), why.rawValue, Self.now])
    }
    func filePosition(device: String, name: String) throws -> SyncFilePosition? {
        try query("SELECT ino,size,mtime,pos,bad,newer FROM sync_files WHERE d=? AND name=?", [device, name]) {
            try SyncFilePosition(ino: UInt64(bitPattern: $0.number(0)), size: $0.number(1), mtime: $0.real(2), pos: $0.number(3), bad: Int($0.number(4)), newer: Int($0.number(5)))
        }.first
    }
    func setFilePosition(device: String, name: String, _ p: SyncFilePosition?) throws {
        guard let p else { try exec("DELETE FROM sync_files WHERE d=? AND name=?", [device, name]); return }
        try exec("INSERT OR REPLACE INTO sync_files(d,name,ino,size,mtime,pos,bad,newer) VALUES(?,?,?,?,?,?,?,?)",
                 [device, name, Int64(bitPattern: p.ino), p.size, p.mtime, p.pos, Int64(p.bad), Int64(p.newer)])
    }
    func counter(_ c: SyncCounter) throws -> Int64 {
        guard let text = try control(c.rawValue) else { return 0 }
        guard let n = Int64(text), n >= 0, n <= SyncCodec.maxInteger else { throw Failure.damaged }
        return n
    }
    func setCounter(_ c: SyncCounter, _ v: Int64) throws { try setControl(c.rawValue, String(v)) }
    func control(_ name: String) throws -> String? {
        try query("SELECT v FROM sync_ctl WHERE k=?", [name]) { try $0.required(0) }.first
    }
    func setControl(_ name: String, _ value: String) throws {
        try exec("INSERT INTO sync_ctl(k,v) VALUES(?,?) ON CONFLICT(k) DO UPDATE SET v=excluded.v WHERE v IS NOT excluded.v", [name, value])
    }
    func device(for local: String) throws -> String {
        try transaction {
            let current = try control("device")
            if current == local { return local }
            if let old = current {
                // 恢复到另一台手机，不能继续写旧手机的目录，也不能给旧记录换时间和署名。
                let usage = try owns("c='usage'", [])
                for x in usage {
                    guard let k = SyncUsage.Key(x.record.key.k), k.device == old, let n = x.record.val["n"]?.int else { continue }
                    try exec("""
                    INSERT INTO sync_usage_base(day,kind,n) VALUES(?,?,?)
                    ON CONFLICT(day,kind) DO UPDATE SET n=n+excluded.n
                    """, [k.day,k.kind,n])
                }
                try run("""
                UPDATE sync_own SET n=NULL,out=0,wrote=NULL;
                DELETE FROM sync_files;
                DELETE FROM sync_ctl WHERE k IN ('next_n','restored','snap_at','snap_bytes','started');
                """)
            }
            try setControl("device", local)
            return local
        }
    }
    func count(_ key: String) throws -> Int {
        guard let value = try control(key) else { return 0 }
        guard let result = Int(value), result >= 0 else { throw Failure.damaged }
        return result
    }
    func lostItems(local: String) throws -> [MobileSyncLostItem] {
        try query("""
        SELECT l.c,l.k,l.f,l.t,l.d,l.val,l.at,s.name
        FROM sync_lost l LEFT JOIN sync_devices s ON l.d=s.d
        ORDER BY l.at DESC,l.c,l.k,l.f,l.t,l.d
        """, []) { row in
            let key = try SyncKey(row.required(0), row.required(1), row.required(2))
            let source = try row.required(4)
            let id = try SyncCodec.canonical(.arr([.str(key.c), .str(key.k), .str(key.f), .int(row.number(3)), .str(source)]))
            let text = try SyncCodec.object(row.required(5))["text"]?.string ?? ""
            let date = try Date(timeIntervalSince1970: Double(row.number(6)) / 1000)
            return MobileSyncLostItem(id: Data(id).base64EncodedString(), key: key, text: text,
                                      device: source == local ? "本机" : row.text(7) ?? source, date: date)
        }
    }
    func usageBase(month: String, kind: String) throws -> Int64 {
        try scalar("SELECT SUM(n) FROM sync_usage_base WHERE kind=? AND (day=? OR day LIKE ?)", [kind, month, month + "-%"])
    }
    func remember(_ devices: [SyncDeviceInfo]) throws {
        for d in devices {
            try exec("""
                     INSERT INTO sync_devices(d,kind,name,app,wrote) VALUES(?,?,?,?,?)
                     ON CONFLICT(d) DO UPDATE SET kind=excluded.kind,name=excluded.name,app=excluded.app,wrote=excluded.wrote
                     WHERE (kind,name,app,wrote) != (excluded.kind,excluded.name,excluded.app,excluded.wrote)
                     """,
                     [d.d, d.kind, d.name, d.app, d.at])
        }
    }
    func knownDevices() throws -> [(SyncDeviceInfo, Int64)] {
        try query("SELECT d,kind,name,app,wrote FROM sync_devices ORDER BY wrote DESC,d", []) { row in
            try (SyncDeviceInfo(d: row.required(0),kind: row.required(1),name: row.required(2),app: row.required(3)),row.number(4))
        }
    }
    func replayIfRestored() throws {
        guard try counter(.restored) != 0 else { return }
        // 所有本地修改均已在同步日志中。将已完成的投影重新排队，哪怕在这里终止也能靠 pending 补落。
        try run("UPDATE sync_items SET lt=t,ld=d,lval=val,lbase=base,applied=0 WHERE applied=1")
        try setCounter(.restored, 0)
    }
    func statistics() throws -> (pending: Int, outgoing: Int, held: Int, lost: Int, invalid: Int, newer: Int) {
        let pending = try scalar("SELECT COUNT(*) FROM sync_items i WHERE i.applied=0 AND NOT EXISTS (SELECT 1 FROM sync_held h WHERE h.c=i.c AND h.k=i.k AND h.f=i.f)")
        let outgoing = try scalar("SELECT COUNT(*) FROM sync_own o WHERE o.out=0 AND NOT EXISTS (SELECT 1 FROM sync_held h WHERE h.c=o.c AND h.k=o.k AND h.f=o.f)")
        return try (Int(pending), Int(outgoing), Int(scalar("SELECT COUNT(*) FROM sync_held")),
                    Int(scalar("SELECT COUNT(*) FROM sync_lost")), Int(scalar("SELECT sum(bad) FROM sync_files")),
                    Int(scalar("SELECT sum(newer) FROM sync_files")))
    }
}
