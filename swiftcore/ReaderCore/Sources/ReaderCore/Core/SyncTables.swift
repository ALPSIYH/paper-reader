import Foundation

// 两端同步在数据库里的表、记变更的触发器、sync_ctl 的读写（条文 7.1、7.2；条文指 _设计_20261215_G8a两端同步/数据格式与合并规则.md）。
// 没有开启过同步的库里没有这些表，也不建触发器。
enum SyncTables {
    static func exists(_ db: CoreDB) throws -> Bool { try db.val("SELECT 1 FROM sqlite_master WHERE type='table' AND name='sync_ctl'") != nil }
    static func create(_ db: CoreDB) throws {
        for s in schema.components(separatedBy: ";") where !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { try db.run(s) }
    }

    // 照条文 7.1 原样
    private static let schema = """
CREATE TABLE IF NOT EXISTS sync_ctl(k TEXT PRIMARY KEY, v TEXT);
CREATE TABLE IF NOT EXISTS sync_docs(
  doc_id TEXT PRIMARY KEY, uid TEXT NOT NULL, kind TEXT NOT NULL, main INTEGER NOT NULL DEFAULT 1,
  pdf_path TEXT, pdf_size INTEGER, pdf_mtime REAL, pdf_hash TEXT, draft TEXT, draft_stamp TEXT, made_at INTEGER NOT NULL);
CREATE INDEX IF NOT EXISTS sync_docs_uid ON sync_docs(uid);
CREATE INDEX IF NOT EXISTS sync_docs_hash ON sync_docs(pdf_hash);
CREATE TABLE IF NOT EXISTS sync_dirty(
  c TEXT NOT NULL, a TEXT NOT NULL, b TEXT NOT NULL, t INTEGER NOT NULL, base TEXT, PRIMARY KEY(c, a, b)) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS sync_items(
  c TEXT NOT NULL, k TEXT NOT NULL, f TEXT NOT NULL, t INTEGER NOT NULL, d TEXT NOT NULL, base TEXT, val TEXT NOT NULL,
  owner TEXT NOT NULL, owner2 TEXT, applied INTEGER NOT NULL DEFAULT 0,
  lt INTEGER, ld TEXT, lval TEXT, PRIMARY KEY(c, k, f)) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS sync_items_owner ON sync_items(owner);
CREATE INDEX IF NOT EXISTS sync_items_owner2 ON sync_items(owner2) WHERE owner2 IS NOT NULL;
CREATE INDEX IF NOT EXISTS sync_items_wait ON sync_items(applied) WHERE applied=0;
CREATE TABLE IF NOT EXISTS sync_held(
  c TEXT NOT NULL, k TEXT NOT NULL, f TEXT NOT NULL, PRIMARY KEY(c, k, f)) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS sync_own(
  c TEXT NOT NULL, k TEXT NOT NULL, f TEXT NOT NULL, t INTEGER NOT NULL, d TEXT NOT NULL, n INTEGER,
  base TEXT, val TEXT NOT NULL, slow INTEGER NOT NULL DEFAULT 0, out INTEGER NOT NULL DEFAULT 0, wrote INTEGER,
  PRIMARY KEY(c, k, f)) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS sync_own_out ON sync_own(out) WHERE out=0;
CREATE TABLE IF NOT EXISTS sync_files(
  d TEXT NOT NULL, name TEXT NOT NULL, ino INTEGER, size INTEGER, mtime REAL, pos INTEGER NOT NULL DEFAULT 0,
  bad INTEGER NOT NULL DEFAULT 0, newer INTEGER NOT NULL DEFAULT 0, state TEXT, PRIMARY KEY(d, name));
CREATE TABLE IF NOT EXISTS sync_devices(
  d TEXT PRIMARY KEY, name TEXT, kind TEXT, app TEXT, wrote INTEGER, seen INTEGER, hidden INTEGER NOT NULL DEFAULT 0);
CREATE TABLE IF NOT EXISTS sync_usage(
  d TEXT NOT NULL, day TEXT NOT NULL, kind TEXT NOT NULL, amount INTEGER NOT NULL, PRIMARY KEY(d, day, kind));
CREATE TABLE IF NOT EXISTS sync_usage_base(
  day TEXT NOT NULL, kind TEXT NOT NULL, amount INTEGER NOT NULL, PRIMARY KEY(day, kind));
CREATE TABLE IF NOT EXISTS sync_lost(
  c TEXT NOT NULL, k TEXT NOT NULL, f TEXT NOT NULL, t INTEGER NOT NULL, d TEXT NOT NULL, val TEXT NOT NULL,
  why TEXT NOT NULL, at INTEGER NOT NULL, PRIMARY KEY(c, k, f, t, d)) WITHOUT ROWID;
"""

    // ---------- sync_ctl ----------
    static func ctl(_ db: CoreDB, _ k: String) throws -> String? { try db.val("SELECT v FROM sync_ctl WHERE k=?", [k]) as? String }
    static func setCtl(_ db: CoreDB, _ k: String, _ v: String?) throws {
        if let v { try db.run("INSERT OR REPLACE INTO sync_ctl(k,v) VALUES(?,?)", [k, v]) } else { try db.run("DELETE FROM sync_ctl WHERE k=?", [k]) }
    }
    /// 这一段写入不是用户在本机改的（落库、换语音服务时整批改声音）：触发器不记。要在交易里调用，中途出错时 `applying` 跟着交易一起退回，不会残留
    static func applying<T>(_ db: CoreDB, _ body: () throws -> T) throws -> T {
        try db.tx {
            if try ctl(db, "applying") != nil { return try body() }         // 已经在里面了，由外层清掉
            try setCtl(db, "applying", "1")
            let out = try body()
            try setCtl(db, "applying", nil)
            return out
        }
    }

    // ---------- 触发器 ----------
    // 只在这个连接上有，连接关闭就没了：数据库文件里不留触发器，别的程序打开这个库不受影响。
    // 触发器只记「哪一行的哪一组字段、什么时候」，变成记录在 SyncDirty.swift
    static func addTriggers(_ db: CoreDB) throws { for s in triggers { try db.run(s) } }

    private static let now = "CAST((julianday('now')-2440587.5)*86400000 AS INTEGER)"
    private static func mark(_ c: String, _ a: String, _ b: String, base: String? = nil) -> String {
        "INSERT INTO sync_dirty(c,a,b,t\(base == nil ? "" : ",base")) VALUES('\(c)',\(a),\(b),\(now)\(base.map { "," + $0 } ?? "")) ON CONFLICT(c,a,b) DO UPDATE SET t=excluded.t;"
    }
    private static func make(_ name: String, _ event: String, _ table: String, when: String? = nil, _ body: String) -> String {
        "CREATE TEMP TRIGGER IF NOT EXISTS sy_\(name) AFTER \(event) ON main.\(table) WHEN (SELECT v FROM sync_ctl WHERE k='applying') IS NULL"
            + (when.map { " AND (\($0))" } ?? "") + " BEGIN \(body) END"
    }
    // 值真的变了才记：不少语句把没变的列也一起写
    private static func changed(_ cols: [String]) -> String { cols.map { "OLD.\($0) IS NOT NEW.\($0)" }.joined(separator: " OR ") }
    // 一行就是一个登记项的表：新增、删除、值的改动都记同一条脏行。`a`、`b` 里的 ROW 换成 NEW 或 OLD
    private static func whole(_ table: String, _ cols: [String], _ a: String, _ b: String = "''", removed: Bool = true, when: String? = nil) -> [String] {
        func at(_ s: String, _ row: String) -> String { s.replacingOccurrences(of: "ROW", with: row) }
        func one(_ kind: String, _ event: String, _ row: String, _ cond: String?) -> String {
            let w = [cond, when.map { at($0, row) }].compactMap { $0.map { "(\($0))" } }
            return make("\(table)_\(kind)", event, table, when: w.isEmpty ? nil : w.joined(separator: " AND "), mark(table, at(a, row), at(b, row)))
        }
        var out = [one("add", "INSERT", "NEW", nil)]
        if !cols.isEmpty { out.append(one("set", "UPDATE OF " + cols.joined(separator: ","), "NEW", changed(cols))) }
        if removed { out.append(one("del", "DELETE", "OLD", nil)) }
        return out
    }
    private static func fields(_ table: String, _ name: String, _ cols: [String], b: String? = nil) -> String {
        make("\(table)_\(name)", "UPDATE OF " + cols.joined(separator: ","), table, when: changed(cols), mark(table, "NEW.id", "'\(b ?? name)'"))
    }
    private static func row(_ table: String, _ name: String, _ event: String) -> String {
        make("\(table)_\(name)_\(event.lowercased())", event, table, mark(table, event == "INSERT" ? "NEW.id" : "OLD.id", "'\(name)'"))
    }

    private static let metaKeys = ["plname:", "sections:", "paperdoc:", "colldoc:"].map { "ROW.key GLOB '\($0)*'" }.joined(separator: " OR ")
    private static let discovery = ["title","doi","authors","year","journal","published","url","abstract","title_zh","abstract_zh","sources"]
    private static let research =
        [make("inbox_new", "INSERT", "inbox_events", mark("inbox_events","NEW.item","NEW.field")),
         make("inbox_updated", "UPDATE", "inbox_events", when:"NEW.payload IS NOT OLD.payload",mark("inbox_events","NEW.item","NEW.field"))] +
        whole("collections", ["kind", "attrs", "rule", "note", "note_updated_at"], "ROW.playlist_id")
        + whole("collection_reviews", ["text", "model", "options", "paper_ids", "sources", "stats", "generated_at"], "ROW.playlist_id")
        + whole("collection_columns", ["question", "cells"], "ROW.playlist_id", "ROW.name")
        + whole("feed_sources", ["value", "kind", "label"], "ROW.id")
        + whole("feed_items", ["state", "state_at"], "ROW.id", when: "ROW.state <> 'new' OR ROW.state_at IS NOT NULL")
        + [make("feeditem_discover", "INSERT", "feed_items", mark("feed_items","NEW.id","'discovery'")),
           fields("feed_items", "discovery", discovery)]
    static let triggers: [String] = research +
        [row("docs", "new", "INSERT"), row("docs", "gone", "DELETE"),
         fields("docs", "read", ["read_state", "progress", "progress_reset_at"]), fields("docs", "view", ["last_view", "last_pos", "last_total"]),
         fields("docs", "arch", ["archived_at"]), fields("docs", "voice", ["voice"]), fields("docs", "lang", ["lang"]),
         fields("docs", "mode", ["read_mode"]), fields("docs", "draft", ["content_hash"]),
         // 文档换编号：对照与还没处理的脏行跟着换。旧编号存进 base，处理时要用它找还记在旧编号下的旗标与批注。
         // 新编号的残行不先删掉，会违反主键而使换编号的整个交易退回
         make("docs_id", "UPDATE OF id", "docs", when: "OLD.id IS NOT NEW.id", """
              DELETE FROM sync_docs WHERE doc_id=NEW.id; UPDATE sync_docs SET doc_id=NEW.id WHERE doc_id=OLD.id;
              UPDATE OR REPLACE sync_dirty SET a=NEW.id WHERE c IN ('docs','positions','heard') AND a=OLD.id;
              UPDATE OR REPLACE sync_dirty SET b=NEW.id WHERE c='playlist_items' AND b=OLD.id;
              UPDATE OR REPLACE sync_dirty SET a='sections:'||NEW.id WHERE c='meta' AND a='sections:'||OLD.id;
              \(mark("docs", "NEW.id", "'id'", base: "OLD.id"))
              """),
         row("notes", "new", "INSERT"), row("notes", "is", "DELETE"), fields("notes", "is", ["deleted_at"]), fields("notes", "text", ["text"]), fields("notes", "at", ["anchor"]),
         row("ask_turns", "new", "INSERT"), row("ask_turns", "is", "DELETE"), fields("ask_turns", "is", ["deleted_at"]),
         row("playlists", "new", "INSERT"), row("playlists", "gone", "DELETE"), fields("playlists", "name", ["name"]), fields("playlists", "pos", ["pos"]),
         make("playlist_items_pos", "UPDATE OF pos", "playlist_items", when: "OLD.pos IS NOT NEW.pos", mark("playlist_pos", "NEW.playlist_id", "''"))]
        + whole("positions", ["b", "h", "t"], "ROW.doc_id") + whole("heard", ["ranges"], "ROW.doc_id")
        + whole("flags", ["color"], "ROW.key") + whole("ratings", ["level"], "ROW.key") + whole("prefs", ["value"], "ROW.key")
        + whole("playlist_items", [], "ROW.playlist_id", "ROW.doc_id") + whole("collection_papers", [], "ROW.playlist_id", "ROW.paper_id")
        + whole("usage", ["amount"], "ROW.day", "ROW.kind", removed: false) + whole("meta", ["value"], "ROW.key", when: metaKeys)
}
