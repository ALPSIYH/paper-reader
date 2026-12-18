import Foundation
import SQLite3
import ReaderSync

/// 照条文 7.1 的表写的存储，用系统的 SQLite。只给测试用，两端接入时各自实现。
final class SQLiteStore: SyncStore {
    struct Failure: Error { let message: String }
    private var db: OpaquePointer?
    private var depth = 0
    /// 执行过的语句数，量查询次数用
    private(set) var count = 0
    /// 最近一次最外层交易持续的秒数里最长的
    private(set) var longest: Double = 0

    init(_ path: String = ":memory:") throws {
        guard sqlite3_open(path, &db) == SQLITE_OK else { throw Failure(message: "打不开") }
        try run("""
        CREATE TABLE IF NOT EXISTS sync_ctl(k TEXT PRIMARY KEY, v TEXT);
        CREATE TABLE IF NOT EXISTS sync_items(
          c TEXT NOT NULL, k TEXT NOT NULL, f TEXT NOT NULL, t INTEGER NOT NULL, d TEXT NOT NULL, base TEXT, val TEXT NOT NULL,
          owner TEXT NOT NULL, owner2 TEXT, applied INTEGER NOT NULL DEFAULT 0,
          lt INTEGER, ld TEXT, lval TEXT, PRIMARY KEY(c, k, f)) WITHOUT ROWID;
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
        """)
    }
    deinit { sqlite3_close(db) }
    func reset() { count = 0; longest = 0 }

    // ---------- 语句 ----------
    private func run(_ sql: String) throws {
        if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK { throw Failure(message: String(cString: sqlite3_errmsg(db))) }
    }
    struct Row {
        let s: OpaquePointer
        func int(_ i: Int32) -> Int64? { sqlite3_column_type(s, i) == SQLITE_NULL ? nil : sqlite3_column_int64(s, i) }
        func real(_ i: Int32) -> Double { sqlite3_column_double(s, i) }
        func text(_ i: Int32) -> String? { sqlite3_column_text(s, i).map { String(decoding: UnsafeBufferPointer(start: $0, count: Int(sqlite3_column_bytes(s, i))), as: UTF8.self) } }
    }
    private func query<T>(_ sql: String, _ args: [Any?], _ read: (Row) throws -> T) throws -> [T] {
        count += 1
        var s: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK, let s else { throw Failure(message: String(cString: sqlite3_errmsg(db))) }
        defer { sqlite3_finalize(s) }
        for (i, a) in args.enumerated() {
            let n = Int32(i + 1)
            switch a {
            case let v as String: sqlite3_bind_text(s, n, v, Int32(v.utf8.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            case let v as Int64: sqlite3_bind_int64(s, n, v)
            case let v as Double: sqlite3_bind_double(s, n, v)
            default: sqlite3_bind_null(s, n)
            }
        }
        var out: [T] = []
        while true {
            switch sqlite3_step(s) {
            case SQLITE_ROW: out.append(try read(Row(s: s)))
            case SQLITE_DONE: return out
            default: throw Failure(message: String(cString: sqlite3_errmsg(db)))
            }
        }
    }
    private func exec(_ sql: String, _ args: [Any?]) throws { _ = try query(sql, args) { _ in } }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        let name = "s\(depth)", from = DispatchTime.now().uptimeNanoseconds
        try run("SAVEPOINT \(name)")
        depth += 1
        defer {
            depth -= 1
            if depth == 0 { longest = max(longest, Double(DispatchTime.now().uptimeNanoseconds - from) / 1e9) }
        }
        do { let r = try body(); try run("RELEASE \(name)"); return r } catch { try? run("ROLLBACK TO \(name)"); try? run("RELEASE \(name)"); throw error }
    }

    // ---------- 登记项 ----------
    private static func stamp(_ b: SyncStamp?) throws -> String? { try b.map { String(decoding: try SyncCodec.canonical($0.json), as: UTF8.self) } }
    private static func base(_ s: String?) throws -> SyncStamp? { try s.flatMap { SyncStamp(try SyncCodec.object("{\"b\":\($0)}")["b"]) } }
    private let columns = "c,k,f,t,d,base,val,owner,owner2,applied,lt,ld,lval"
    private func item(_ r: Row) throws -> SyncItem {
        let key = SyncKey(r.text(0)!, r.text(1)!, r.text(2)!)
        let last = try r.int(10).map { SyncRecord(key, t: $0, d: r.text(11)!, val: try SyncCodec.object(r.text(12)!)) }
        return SyncItem(record: SyncRecord(key, t: r.int(3)!, d: r.text(4)!, b: try SQLiteStore.base(r.text(5)), val: try SyncCodec.object(r.text(6)!)),
                        applied: r.int(9) == 1, previous: last, owner: r.text(7)!, owner2: r.text(8))
    }
    private func items(_ rest: String, _ args: [Any?]) throws -> [SyncItem] { try query("SELECT \(columns) FROM sync_items WHERE \(rest)", args, item) }

    func item(_ key: SyncKey) throws -> SyncItem? { try items("c=? AND k=? AND f=?", [key.c, key.k, key.f]).first }
    func put(_ i: SyncItem) throws {
        let r = i.record
        try exec("INSERT OR REPLACE INTO sync_items(\(columns)) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)",
                 [r.key.c, r.key.k, r.key.f, r.t, r.d, try SQLiteStore.stamp(r.b), try SyncCodec.text(r.val), i.owner, i.owner2, Int64(i.applied ? 1 : 0),
                  i.previous?.t, i.previous?.d, try i.previous.map { try SyncCodec.text($0.val) }])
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
            SyncOwn(record: SyncRecord(SyncKey(r.text(0)!, r.text(1)!, r.text(2)!), t: r.int(3)!, d: r.text(4)!, b: try SQLiteStore.base(r.text(5)), val: try SyncCodec.object(r.text(6)!)),
                    n: r.int(7), written: r.int(8) == 1, slow: r.int(9) == 1, wrote: r.int(10))
        }
    }
    func own(_ key: SyncKey) throws -> SyncOwn? { try owns("c=? AND k=? AND f=?", [key.c, key.k, key.f]).first }
    func putOwn(_ o: SyncOwn) throws {
        let r = o.record
        try exec("INSERT OR REPLACE INTO sync_own(c,k,f,t,d,base,val,n,out,slow,wrote) VALUES(?,?,?,?,?,?,?,?,?,?,?)",
                 [r.key.c, r.key.k, r.key.f, r.t, r.d, try SQLiteStore.stamp(r.b), try SyncCodec.text(r.val), o.n, Int64(o.written ? 1 : 0), Int64(o.slow ? 1 : 0), o.wrote])
    }
    func unwritten() throws -> [SyncOwn] { try owns("out=0", []) }
    func own(after: SyncKey?, limit: Int) throws -> [SyncOwn] {
        try owns("(c,k,f) > (?,?,?) ORDER BY c,k,f LIMIT ?", [after?.c ?? "", after?.k ?? "", after?.f ?? "", Int64(limit)])
    }

    func held(_ key: SyncKey) throws -> Bool { try !query("SELECT 1 FROM sync_held WHERE c=? AND k=? AND f=?", [key.c, key.k, key.f]) { _ in true }.isEmpty }
    func setHeld(_ key: SyncKey, _ on: Bool) throws {
        try exec(on ? "INSERT OR IGNORE INTO sync_held(c,k,f) VALUES(?,?,?)" : "DELETE FROM sync_held WHERE c=? AND k=? AND f=?", [key.c, key.k, key.f])
    }
    func allHeld() throws -> [SyncKey] { try query("SELECT c,k,f FROM sync_held", []) { SyncKey($0.text(0)!, $0.text(1)!, $0.text(2)!) } }

    // ---------- 其余 ----------
    func addLost(_ r: SyncRecord, _ why: SyncLostReason) throws {
        try exec("INSERT OR IGNORE INTO sync_lost(c,k,f,t,d,val,why,at) VALUES(?,?,?,?,?,?,?,0)", [r.key.c, r.key.k, r.key.f, r.t, r.d, try SyncCodec.text(r.val), why.rawValue])
    }
    func lost() throws -> [String] { try query("SELECT val,why FROM sync_lost", []) { $0.text(1)! + " " + $0.text(0)! } }
    func filePosition(device: String, name: String) throws -> SyncFilePosition? {
        try query("SELECT ino,size,mtime,pos,bad,newer FROM sync_files WHERE d=? AND name=?", [device, name]) {
            SyncFilePosition(ino: UInt64(bitPattern: $0.int(0)!), size: $0.int(1)!, mtime: $0.real(2), pos: $0.int(3)!, bad: Int($0.int(4)!), newer: Int($0.int(5)!))
        }.first
    }
    func setFilePosition(device: String, name: String, _ p: SyncFilePosition?) throws {
        guard let p else { try exec("DELETE FROM sync_files WHERE d=? AND name=?", [device, name]); return }
        try exec("INSERT OR REPLACE INTO sync_files(d,name,ino,size,mtime,pos,bad,newer) VALUES(?,?,?,?,?,?,?,?)",
                 [device, name, Int64(bitPattern: p.ino), p.size, p.mtime, p.pos, Int64(p.bad), Int64(p.newer)])
    }
    func counter(_ c: SyncCounter) throws -> Int64 { try query("SELECT CAST(v AS INTEGER) FROM sync_ctl WHERE k=?", [c.rawValue]) { $0.int(0) ?? 0 }.first ?? 0 }
    func setCounter(_ c: SyncCounter, _ v: Int64) throws { try exec("INSERT OR REPLACE INTO sync_ctl(k,v) VALUES(?,?)", [c.rawValue, String(v)]) }
}
