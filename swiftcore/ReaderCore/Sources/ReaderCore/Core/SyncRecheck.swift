import Foundation
import ReaderSync

// 全量核对（条文 7.8）：抓住没有触发器时的改动（别的程序写过这个库、用户点「重新核对」）。
// 业务表的每一行照平时的脏行再看一遍：与合并结果不同的变成本机的记录；之后已落下的全部照合并结果再落一次，
// 本机缺的由此补回，合并结果已删除的由此删除。整个过程不记删除。
// 不同的超过 50 处时停下，sync_ctl.recheck 记成 ask，不写出、不落库，等用户选以本机为准（`resolve(local: true)`）还是以合并结果为准。
// 以合并结果为准时，本机新加而合并结果里从没有过的笔记、对话、清单、批注照常编成记录，其余照合并结果落库：选哪一种都不丢本机新加的东西。
// 要做而还没做完的存在 sync_ctl.recheck（local 或 ask），中途退出的下次接着做；
// 做完的存在 sync_ctl.rechecked：「新写的记录数 落库改动的业务行数 其中补回的行数 时间」，停下的是「ask 三者 时间」，以合并结果为准的是「merged 新写的记录数 时间」。
extension CoreSync {
    static let recheckLimit = 50

    /// 用户点「重新核对」：交给后台线程去做
    func recheckSoon() throws {
        if try SyncTables.ctl(db, "recheck") == nil { try SyncTables.setCtl(db, "recheck", "local") }
        readSoon()
    }

    /// 核对一次。回不同之处的数目；超过上限而停下的回 nil。`limit` 为 nil：用户已选以本机为准，不再数
    @discardableResult
    func recheck(_ check: () throws -> Void = {}, limit: Int? = CoreSync.recheckLimit) throws -> Int? {
        work.lock(); defer { work.unlock() }
        try processDirty(check: check)
        // 没落的先落：等着落的不算不同
        try landPending { _ in try check() }
        let rows = try recheckRows()
        var n: Int?, counts = ""
        if let limit {
            let k = try countDiff(rows, check)
            counts = "\(k.records) \(k.rows) \(k.restored)"
            if k.records + k.rows > limit { try db.tx { try SyncTables.setCtl(db, "recheck", "ask"); try SyncTables.setCtl(db, "rechecked", "ask \(counts) \(SyncTime.now())") }; return nil }
            n = k.records + k.rows
        }
        try check()
        try apply(rows, check)
        try db.tx { try done(); try SyncTables.setCtl(db, "rechecked", "\(n == nil ? "local" : counts) \(SyncTime.now())") }
        return n
    }
    /// 要比的各行记成脏行变成记录（与合并结果相同的不写），再按合并结果全部落一次
    private func apply(_ rows: [Dirty], _ check: () throws -> Void = {}) throws {
        try db.tx { for d in rows { try db.run("INSERT OR IGNORE INTO sync_dirty(c,a,b,t) VALUES(?,?,?,?)", [d.c, d.a, d.b, d.t]) } }
        try processDirty(check: check)
        try db.tx { try relandAll(); try SyncTables.setCtl(db, "app", Self.version) }
        try landPending { _ in try check() }
    }
    /// 停下等用户选之后：`local` 以本机为准（不再数，照上面做完）；否则以合并结果为准，全部重新落库，本机不同的不写
    func resolve(local: Bool) throws {
        work.lock(); defer { work.unlock() }
        guard try SyncTables.ctl(db, "recheck") == "ask" else { return }
        if local { try recheck(limit: nil) }
        else {
            let rows = try recheckRows(onlyNew: true)
            try apply(rows)
            try db.tx { try done(); try SyncTables.setCtl(db, "rechecked", "merged \(rows.count) \(SyncTime.now())") }
        }
        readSoon()
    }
    private func done() throws { try SyncTables.setCtl(db, "recheck", nil); try SyncTables.setCtl(db, "foreign", nil) }

    // ---------- 要比的各行 ----------
    /// 照平时的脏行列出业务表的每一行。不比的（条文 7.8 第 1 条）：声音与朗读语言（没有记录的就是新文献的默认）、锚点、`doc.info`；
    /// 还有等着落、标为 held、还有脏行的，按所属的文献或清单整组跳过；读不出的批注文件整篇不比。
    /// 合并结果已删除的文献、清单、笔记、对话、批注不列：照合并结果删，不能当成本机又加了回来。
    /// 时间用现在；业务表里有可靠时间的（旗标、等级、朗读位置、成员）用那个时间，新加的笔记、对话、清单用建立的时间（条文 7.7）
    /// `onlyNew`：只列本机新加、合并结果里从没有过的笔记、对话、清单、批注
    func recheckRows(onlyNew: Bool = false) throws -> [Dirty] {
        let now = SyncTime.now(), view = try SyncView(store), alias = view.alias
        var busy: Set<[UInt8]> = []
        for r in try db.all("SELECT owner, owner2 FROM sync_items WHERE applied=0 UNION SELECT i.owner, i.owner2 FROM sync_items i JOIN sync_held h ON h.c=i.c AND h.k=i.k AND h.f=i.f") {
            for o in [r.str("owner"), r.str("owner2")].compactMap({ $0 }) { busy.insert(Self.key(alias.canon(o))) }
        }
        for r in try db.all("SELECT c, a, b FROM sync_dirty") {
            let a = r.str("a") ?? ""
            if let u = try ["docs", "positions", "heard"].contains(r.str("c") ?? "") ? uid(a) : nil { busy.insert(Self.key(alias.canon(u))) } else { busy.insert(Self.key(a)) }
        }
        var states: [[UInt8]: SyncDocState] = [:], gone: [[UInt8]: Bool] = [:]
        func state(_ u: String) throws -> SyncDocState {
            let k = Self.key(alias.canon(u))
            if let s = states[k] { return s }
            let s = try SyncMerge.docState(u, in: view)
            states[k] = s
            return s
        }
        func removed(_ u: String) throws -> Bool {
            let k = Self.key(alias.canon(u))
            if let g = gone[k] { return g }
            let g = try !store.items(owner: u).isEmpty && !state(u).present
            gone[k] = g
            return g
        }
        // 文档：只看主文档那一行（条文 3.2 第 3 条）
        var docUID: [String: String] = [:]
        for r in try db.all("SELECT doc_id, uid FROM sync_docs") { docUID[r.str("doc_id") ?? ""] = r.str("uid") }
        func docOK(_ id: String) throws -> Bool {
            guard let u = docUID[id] else { return true }                 // 还没登记的由处理脏行时登记
            return try !busy.contains(Self.key(alias.canon(u))) && !removed(u)
        }
        var out: [Dirty] = []
        func add(_ c: String, _ a: String, _ b: String, _ t: Int64?) { out.append(Dirty(c: c, a: a, b: b, t: t ?? now, base: nil)) }
        let main = "(SELECT doc_id FROM sync_docs WHERE main=0)"
        for r in try onlyNew ? [] : db.all("SELECT id FROM docs WHERE id NOT IN \(main)") {
            let id = r.str("id") ?? ""
            if try docOK(id) { for b in ["read", "view", "arch", "mode", "draft"] { add("docs", id, b, nil) } }
        }
        let every = onlyNew ? " AND 0" : ""
        for r in try db.all("SELECT doc_id, updated_at FROM positions WHERE doc_id NOT IN \(main)\(every)") where try docOK(r.str("doc_id") ?? "") { add("positions", r.str("doc_id") ?? "", "", SyncTime.ms(r["updated_at"])) }
        for r in try db.all("SELECT doc_id FROM heard WHERE doc_id NOT IN \(main)\(every)") where try docOK(r.str("doc_id") ?? "") { add("heard", r.str("doc_id") ?? "", "", nil) }
        // 旗标、等级的键是 doc:<编号> 或 paper:<书库编号>
        func keyOK(_ k: String) throws -> Bool {
            if k.hasPrefix("doc:") { return try docOK(String(k.dropFirst(4))) }
            if k.hasPrefix("paper:") { let u = SyncID.paper(String(k.dropFirst(6))); return try !busy.contains(Self.key(alias.canon(u))) && !removed(u) }
            return true
        }
        for (table, c) in [("flags", "flags"), ("ratings", "ratings")] {
            for r in try db.all("SELECT key, updated_at FROM \(table) WHERE 1\(every)") where try keyOK(r.str("key") ?? "") { add(c, r.str("key") ?? "", "", SyncTime.ms(r["updated_at"])) }
        }
        // 笔记与对话
        for (table, c) in [("notes", "note"), ("ask_turns", "ask")] {
            for r in try db.all("SELECT id, doc_id, created_at, deleted_at FROM \(table)") {
                let id = r.str("id") ?? ""
                guard try docOK(r.str("doc_id") ?? ""), try !onlyNew || store.landed(SyncKey(c, id, "made")) == nil else { continue }
                // 本机还显示、合并结果已删除的：照合并结果删
                if CoreDocs.nonEmpty(r, "deleted_at") == nil, try store.landed(SyncKey(c, id, "made")) != nil, let u = docUID[r.str("doc_id") ?? ""],
                   try !(c == "note" ? state(u).notes : state(u).turns).contains(where: { DocsPy.same($0.id, id) }) { continue }
                add(table, id, "new", SyncTime.ms(r["created_at"]))
                add(table, id, "is", nil)
                if table == "notes" { add(table, id, "text", nil) }
            }
        }
        // 清单与成员
        for r in try db.all("SELECT id, created_at FROM playlists") {
            let id = r.str("id") ?? ""
            if busy.contains(Self.key(id)) { continue }
            if onlyNew, try store.landed(SyncKey("list", id, "made")) != nil { continue }
            if try store.landed(SyncKey("list", id, "made")) != nil, try !SyncMerge.listState(id, in: view).exists { continue }
            add("playlists", id, "new", SyncTime.ms(r["created_at"])); add("playlists", id, "name", nil); add("playlists", id, "pos", nil); add("playlist_pos", id, "", nil)
            for m in try db.all("SELECT doc_id, added_at FROM playlist_items WHERE playlist_id=?", [id]) where try docOK(m.str("doc_id") ?? "") { add("playlist_items", id, m.str("doc_id") ?? "", SyncTime.ms(m["added_at"])) }
            for m in try db.all("SELECT paper_id, added_at FROM collection_papers WHERE playlist_id=?", [id]) { add("collection_papers", id, m.str("paper_id") ?? "", SyncTime.ms(m["added_at"])) }
        }
        for r in try db.all("SELECT key FROM meta WHERE (key GLOB 'sections:*' OR key GLOB 'plname:*' OR key GLOB 'paperdoc:*')\(every)") {
            let k = r.str("key") ?? ""
            if k.hasPrefix("plname:") ? !busy.contains(Self.key(String(k.dropFirst(7)))) : try docOK(String(k[k.index(after: k.firstIndex(of: ":")!)...])) { add("meta", k, "", nil) }
        }
        // 新文献的默认声音不比
        for r in try db.all("SELECT key FROM prefs WHERE key<>'new_voice'\(every)") { add("prefs", r.str("key") ?? "", "", nil) }
        for r in try db.all("SELECT day, kind FROM usage WHERE 1\(every)") { add("usage", r.str("day") ?? "", r.str("kind") ?? "", nil) }
        // PDF 批注：读得出的文件里的每一条
        var owners: [String] = []
        func names(_ dir: String) -> [String] { (DocsPy.listDir(dir) ?? []).filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.map { String($0.dropLast(5)) } }
        owners += names(docs.dataPath("paperlib", "annotations")).map(SyncID.paper)
        owners += names(docs.dataPath("annotations")).compactMap { docUID[$0] }
        var seen: Set<[UInt8]> = []
        for u in owners where seen.insert(Self.key(alias.canon(u))).inserted && !busy.contains(Self.key(alias.canon(u))) {
            if try removed(u) { continue }
            try prepare(marks: [u])
            guard let m = try? marks(of: u) else { continue }
            let shown = Set(try state(u).pdfSpots.flatMap(\.shown).map { Self.key($0.id) })
            for id in m.byID.keys.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
                let s = String(decoding: id, as: UTF8.self)
                if try store.landed(SyncKey("pdfnote", s, "made")) != nil, onlyNew || !shown.contains(id) { continue }
                add("pdfnote", u, s, nil)
            }
        }
        forgetBodies(keep: [])
        return out
    }
    // ---------- 数不同之处 ----------
    private struct Undo: Error {}
    /// 业务表里会被落库改动的各表
    private static let landedTables = ["docs", "notes", "ask_turns", "positions", "heard", "flags", "ratings", "prefs", "usage", "meta",
                                       "playlists", "playlist_items", "collection_papers", "collections", "collection_reviews", "collection_columns"]
    /// 在一个最后整个退回的交易里照真的做一遍：数新写的记录，加上随后按合并结果落库时改动的业务行，其中另数补回的行
    /// （按主键原来没有的：别的程序或旧版程序删掉、合并结果里还在的，用户要知道它们回来了）。
    /// 要在同一个交易里才能整个退回，所以持锁做完；sync-removed 与批注文件不写。`check` 抛错（后台线程被叫停）时整个退回
    private func countDiff(_ rows: [Dirty], _ check: () throws -> Void) throws -> (records: Int, rows: Int, restored: Int) {
        var n = 0, changed = 0, restored = 0
        do {
            try docs.sync {
                docs.throttleFlush()
                try db.tx {
                    for t in Self.landedTables { try db.run("CREATE TEMP TABLE sync_was_\(t) AS SELECT rowid AS rid, * FROM main.\(t)") }
                    func pending() throws -> [String: String] {
                        Dictionary(uniqueKeysWithValues: try db.all("SELECT c,k,f,t,d FROM sync_own WHERE out=0").map { r in
                            ([r.str("c"), r.str("k"), r.str("f")].map { $0 ?? "" }.joined(separator: "\u{0}"), "\(r["t"] as? Int64 ?? 0)|\(r.str("d") ?? "")")
                        })
                    }
                    let before = try pending()
                    for at in stride(from: 0, to: rows.count, by: Self.batchRows) {
                        try check()
                        let part = Array(rows[at..<min(at + Self.batchRows, rows.count)])
                        try prepare(bodies: Set(try part.flatMap(bodyDocs)))
                        try prepare(marks: Array(Set(part.filter { $0.c == "pdfnote" }.map(\.a))))
                        try SyncPass(self).run(part)
                        forgetBodies(keep: [])
                    }
                    changed = try pending().filter { before[$0.key] != $0.value }.count
                    try relandAll()
                    let want = try pendingWant(), alias = try SyncView(store).alias
                    for at in stride(from: 0, to: max(1, want.docs.count), by: Self.batchDocs) {
                        try check()
                        let part = Array(want.docs[min(at, want.docs.count)..<min(at + Self.batchDocs, want.docs.count)])
                        try prepare(bodies: Set(try self.rows(part.flatMap { alias.group(of: $0) }).compactMap { $0.str("id") }))
                        let out = Landing()
                        out.dry = true
                        try land(docs: part, lists: at == 0 ? want.lists : [], keys: at == 0 ? want.keys : [], out)
                        forgetBodies(keep: [])
                    }
                    for t in Self.landedTables {
                        // 改了的行在前后两边各出现一次，按行号算一处
                        n += Int(try db.val("""
                            SELECT COUNT(*) FROM (SELECT rid FROM (SELECT rowid AS rid, * FROM main.\(t) EXCEPT SELECT * FROM temp.sync_was_\(t))
                            UNION SELECT rid FROM (SELECT * FROM temp.sync_was_\(t) EXCEPT SELECT rowid AS rid, * FROM main.\(t)))
                            """) as? Int64 ?? 0)
                        let pk = try db.all("SELECT name FROM pragma_table_info(?) WHERE pk>0 ORDER BY pk", [t]).compactMap { $0.str("name") }
                        let same = pk.isEmpty ? "w.rid=m.rowid" : pk.map { "w.\($0) IS m.\($0)" }.joined(separator: " AND ")
                        restored += Int(try db.val("SELECT COUNT(*) FROM main.\(t) m WHERE NOT EXISTS (SELECT 1 FROM temp.sync_was_\(t) w WHERE \(same))") as? Int64 ?? 0)
                    }
                    throw Undo()
                }
            }
        } catch is Undo {}
        forgetBodies(keep: [])
        return (changed, n, restored)
    }
}
