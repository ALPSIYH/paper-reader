import Foundation
import ReaderSync

// 共用包要的存储，存在内核的数据库里（条文 7.1 的 sync_items、sync_own 等表）。查询的写法与小包测试目录里的 SQLiteStore 相同。
// 交易就是内核的交易：记录与业务表在同一个交易里改，要么都成要么都退回。
final class SyncTableStore: SyncStore {
    let db: CoreDB
    init(_ db: CoreDB) { self.db = db }
    func transaction<T>(_ body: () throws -> T) throws -> T { try db.tx(body) }

    // ---------- 值 ----------
    private struct Broken: LocalizedError { let key: String; var errorDescription: String? { "同步的表里有读不懂的一行：" + key } }
    private static func text(_ b: SyncStamp?) throws -> String? { try b.map { String(decoding: try SyncCodec.canonical($0.json), as: UTF8.self) } }
    private static func stamp(_ v: Any?) throws -> SyncStamp? { try (v as? String).flatMap { SyncStamp(try SyncCodec.object("{\"b\":\($0)}")["b"]) } }
    private static func key(_ r: CoreDB.Row) -> SyncKey { SyncKey(r.str("c") ?? "", r.str("k") ?? "", r.str("f") ?? "") }
    private static func record(_ r: CoreDB.Row) throws -> SyncRecord {
        let k = key(r)
        guard let t = r["t"] as? Int64, let d = r.str("d"), let v = r.str("val") else { throw Broken(key: "\(k)") }
        return SyncRecord(k, t: t, d: d, b: try stamp(r["base"]), val: try SyncCodec.object(v))
    }

    // ---------- 登记项 ----------
    private static let columns = "c,k,f,t,d,base,val,owner,owner2,applied,lt,ld,lval"
    private func items(_ rest: String, _ args: [Any?]) throws -> [SyncItem] { try read("SELECT \(Self.columns) FROM sync_items WHERE \(rest)", args) }
    private func read(_ sql: String, _ args: [Any?]) throws -> [SyncItem] {
        try db.all(sql, args).map { r in
            let now = try Self.record(r)
            let last = try (r["lt"] as? Int64).map { SyncRecord(now.key, t: $0, d: r.str("ld") ?? "", val: try SyncCodec.object(r.str("lval") ?? "")) }
            return SyncItem(record: now, applied: r.int("applied") == 1, previous: last, owner: r.str("owner") ?? "", owner2: r.str("owner2"))
        }
    }
    func item(_ key: SyncKey) throws -> SyncItem? { try items("c=? AND k=? AND f=?", [key.c, key.k, key.f]).first }
    func put(_ i: SyncItem) throws {
        let r = i.record
        try db.run("INSERT OR REPLACE INTO sync_items(\(Self.columns)) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)",
                   [r.key.c, r.key.k, r.key.f, r.t, r.d, try Self.text(r.b), try SyncCodec.text(r.val), i.owner, i.owner2, i.applied ? 1 : 0,
                    i.previous?.t, i.previous?.d, try i.previous.map { try SyncCodec.text($0.val) }])
    }
    // 分成两句合起来，各用各的索引；用 OR 的话两个索引都可能用不上
    func items(owner: String) throws -> [SyncItem] {
        try read("SELECT \(Self.columns) FROM sync_items WHERE owner=?1 UNION ALL SELECT \(Self.columns) FROM sync_items WHERE owner2=?1 AND owner<>?1", [owner])
    }
    func items(owner: String, c: String) throws -> [SyncItem] {
        try read("SELECT \(Self.columns) FROM sync_items WHERE owner=?1 AND c=?2 UNION ALL SELECT \(Self.columns) FROM sync_items WHERE owner2=?1 AND c=?2 AND owner<>?1", [owner, c])
    }
    func items(c: String, k: String) throws -> [SyncItem] { try items("c=? AND k=?", [c, k]) }
    func items(c: String, f: String?) throws -> [SyncItem] { try f.map { try items("c=? AND f=?", [c, $0]) } ?? items("c=?", [c]) }
    func pending() throws -> [SyncItem] {
        try items("applied=0 AND NOT EXISTS (SELECT 1 FROM sync_held h WHERE h.c=sync_items.c AND h.k=sync_items.k AND h.f=sync_items.f)", [])
    }

    // ---------- 本机写出的 ----------
    private func owns(_ rest: String, _ args: [Any?]) throws -> [SyncOwn] {
        try db.all("SELECT c,k,f,t,d,base,val,n,out,slow,wrote FROM sync_own WHERE \(rest)", args).map { r in
            SyncOwn(record: try Self.record(r), n: r["n"] as? Int64, written: r.int("out") == 1, slow: r.int("slow") == 1, wrote: r["wrote"] as? Int64)
        }
    }
    func own(_ key: SyncKey) throws -> SyncOwn? { try owns("c=? AND k=? AND f=?", [key.c, key.k, key.f]).first }
    func putOwn(_ o: SyncOwn) throws {
        let r = o.record
        try db.run("INSERT OR REPLACE INTO sync_own(c,k,f,t,d,base,val,n,out,slow,wrote) VALUES(?,?,?,?,?,?,?,?,?,?,?)",
                   [r.key.c, r.key.k, r.key.f, r.t, r.d, try Self.text(r.b), try SyncCodec.text(r.val), o.n, o.written ? 1 : 0, o.slow ? 1 : 0, o.wrote])
    }
    func unwritten() throws -> [SyncOwn] { try owns("out=0", []) }
    func own(after: SyncKey?, limit: Int) throws -> [SyncOwn] {
        try owns("(c,k,f) > (?,?,?) ORDER BY c,k,f LIMIT ?", [after?.c ?? "", after?.k ?? "", after?.f ?? "", limit])
    }

    func held(_ key: SyncKey) throws -> Bool { try db.val("SELECT 1 FROM sync_held WHERE c=? AND k=? AND f=?", [key.c, key.k, key.f]) != nil }
    func setHeld(_ key: SyncKey, _ on: Bool) throws {
        try db.run(on ? "INSERT OR IGNORE INTO sync_held(c,k,f) VALUES(?,?,?)" : "DELETE FROM sync_held WHERE c=? AND k=? AND f=?", [key.c, key.k, key.f])
    }
    func allHeld() throws -> [SyncKey] { try db.all("SELECT c,k,f FROM sync_held").map(Self.key) }

    // ---------- 其余 ----------
    func addLost(_ r: SyncRecord, _ why: SyncLostReason) throws {
        try db.run("INSERT OR IGNORE INTO sync_lost(c,k,f,t,d,val,why,at) VALUES(?,?,?,?,?,?,?,?)",
                   [r.key.c, r.key.k, r.key.f, r.t, r.d, try SyncCodec.text(r.val), why.rawValue, SyncTime.now()])
    }
    func filePosition(device: String, name: String) throws -> SyncFilePosition? {
        try db.one("SELECT ino,size,mtime,pos,bad,newer FROM sync_files WHERE d=? AND name=?", [device, name]).map { r in
            SyncFilePosition(ino: UInt64(bitPattern: r["ino"] as? Int64 ?? 0), size: r["size"] as? Int64 ?? 0, mtime: r.num("mtime") ?? 0, pos: r["pos"] as? Int64 ?? 0,
                             bad: r.int("bad") ?? 0, newer: r.int("newer") ?? 0)
        }
    }
    func setFilePosition(device: String, name: String, _ p: SyncFilePosition?) throws {
        guard let p else { try db.run("DELETE FROM sync_files WHERE d=? AND name=?", [device, name]); return }
        try db.run("INSERT OR REPLACE INTO sync_files(d,name,ino,size,mtime,pos,bad,newer) VALUES(?,?,?,?,?,?,?,?)",
                   [device, name, Int64(bitPattern: p.ino), p.size, p.mtime, p.pos, p.bad, p.newer])
    }
    func counter(_ c: SyncCounter) throws -> Int64 { try SyncTables.ctl(db, c.rawValue).flatMap(Int64.init) ?? 0 }
    func setCounter(_ c: SyncCounter, _ v: Int64) throws { try SyncTables.setCtl(db, c.rawValue, String(v)) }
}

// 记录里的时间是毫秒，业务表里是带时区、到秒的文字
enum SyncTime {
    static func now() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
    static func iso(_ ms: Int64) -> String { CoreTime.nowISO(Date(timeIntervalSince1970: Double(ms / 1000))) }
    private static let plain = ISO8601DateFormatter()
    private static let fraction: ISO8601DateFormatter = { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f }()
    // 没有时区的旧写法当本地时间
    private static let bare: DateFormatter = { let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"; return f }()
    /// 读不成时间的（空的、坏的、早于 1970 年的）回 nil
    static func ms(_ v: Any?) -> Int64? {
        guard let s = v as? String, let d = plain.date(from: s) ?? fraction.date(from: s) ?? bare.date(from: String(s.replacingOccurrences(of: " ", with: "T").prefix(19))) else { return nil }
        let t = Int64((d.timeIntervalSince1970 * 1000).rounded())
        return t > 0 ? t : nil
    }
}
