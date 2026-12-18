import Foundation

// 已有数据的段落序号换成标准序号（条文 3.4，7.9 表第 1 项）。
// 原来电脑界面送来的序号是它自己按空行数的：列表、引用、连写的脚注算一块，以 <!-- 开头的块不算。这样记下的有高亮、笔记、问答的锚点，
// 和上次读到的地方（docs.last_pos 与 last_total，last_view 为 text 时）。朗读位置（positions）与听过的范围（heard）由朗读稿来，本来就是标准序号，不动。
// 内核升级后第一次打开库时做一次，在建好数据库之后、同步与各组接口之前：先整库备份，再一篇一篇换，每篇一个交易，换完从待办里划掉，
// 中途退出下次接着做，换过的不会再换。正文读不到的（还在云端、文件不在）留在待办里，下次启动或这篇的正文第一次被读到时（CoreDocs.text）再换。
// 退回：用备份；或 undo，锚点的旧序号存在锚点的 b0（序号变了的才有），上次读到的地方的旧值存在进度记录里。
enum BlocksConvert {
    /// meta 里的进度：{"state": "running" 或 "done", "backup": 备份文件名, "left": [没换的文档], "old": {文档: [旧 last_pos, 旧 last_total]}, "n": {各种结果的条数}}
    static let key = "blocks_standard"

    /// 一处锚点怎样对上的
    enum How: String, CaseIterable {
        case chunk          // 引文在旧序号那一块（或与它成对的英文块）里
        case std            // 引文在同号的标准块里：本来就是标准序号写的（问 AI、网页版、问 AI 加的高亮与笔记）
        case both           // 两处都有而不是同一块，照写的一方取：问答与问 AI 的笔记取标准块，其余取旧序号那一块
        case near           // 两处都没有，取全文里含引文、离旧序号那一块最近的
        case history        // 旧稿引文与现稿英文逐段核验，中文原引文已变化
        case none           // 哪里都没有引文：取旧序号那一块的第一个标准序号
    }
    struct Report {
        var docs = 0, waiting = 0, positions = 0, kept = 0
        var how: [How: Int] = [:]
        var backup: String?
        var anchors: Int { how.values.reduce(0, +) }
    }

    // ---------- 启动 ----------
    /// 内核启动时调用。出错只记日志：这一次照旧打开，没换完的下次接着换
    static func run(_ app: CoreApp) {
        let docs = CoreDocs.shared(app)
        do {
            let r = try run(app.db, dataRoot: docs.dataRoot)
            docs.blocksLeft = r.left
            if r.report.docs > 0 || r.report.waiting > 0 {
                NSLog("ReaderCore：段落序号换成标准序号，%d 篇、锚点 %d 处、上次读到的地方 %d 处，正文读不到而留待以后的 %d 篇", r.report.docs, r.report.anchors, r.report.positions, r.report.waiting)
            }
        } catch { NSLog("ReaderCore：段落序号没有换成标准序号：%@", "\(error)") }
    }

    /// 回这一次的结果与还没换的几篇。`backup` 为假时不备份（只给检查用）
    static func run(_ db: CoreDB, dataRoot: String, backup: Bool = true) throws -> (report: Report, left: Set<String>) {
        var st = try state(db)
        var rep = Report()
        if st == nil {
            // 第一次：要换的是有锚点的文档，与上次读到的地方在正文视图的文档。没有要换的就直接记为做完，不备份
            let ids = try db.all("""
                SELECT id FROM docs WHERE id IN (SELECT doc_id FROM notes WHERE anchor IS NOT NULL UNION SELECT doc_id FROM ask_turns WHERE anchor IS NOT NULL)
                   OR (last_view='text' AND last_pos IS NOT NULL) ORDER BY id
                """).compactMap { $0.str("id") }
            var s: PJ = .obj([("state", .str(ids.isEmpty ? "done" : "running")), ("backup", .str("")), ("left", .arr(ids.map { .str($0) })), ("old", .obj([])), ("n", .obj([]))])
            if !ids.isEmpty, backup {
                let name = try copy(db, dataRoot)
                s = s.setting("backup", .str(name)); rep.backup = name
            }
            try save(db, s)
            st = s
        }
        guard var s = st, let left = s.get("left").array?.compactMap(\.string) else { return (rep, []) }
        var still = Set<String>()
        for id in left {
            guard let row = try db.one("SELECT * FROM docs WHERE id=?", [id]) else { s = try done(db, s, id); continue }          // 文档已经删了
            let path = CoreDocs.nonEmpty(row, "path") ?? dataRoot + "/imports/" + id + ".md"
            // 还在云端的不读：读它会引起下载，而且要等下载完
            guard CoreSync.stamp(path) != nil, let text = try? DocsPy.readTextFile(path) else { still.insert(id); rep.waiting += 1; continue }
            s = try convert(db, s, id, text, &rep)
        }
        if still.isEmpty {
            try recover(db, root: dataRoot, freshTest: !backup && !left.isEmpty, report: &rep)
        }
        return (rep, still)
    }

    /// 正文第一次被读到的时候：启动时还读不到的那几篇在这里换。由 CoreDocs.text 调用
    static func late(_ db: CoreDB, _ id: String, _ text: String) throws {
        try db.tx {
            guard let s = try state(db), s.get("left").array?.contains(where: { $0.string == id }) == true else { return }
            var rep = Report()
            let next = try convert(db, s, id, text, &rep)
            if next.get("state").string == "done" {
                try recover(db, root: DocsPy.parent(db.path), freshTest: false, report: &rep)
            }
        }
    }

    // ---------- 一篇 ----------
    @discardableResult
    private static func convert(_ db: CoreDB, _ s0: PJ, _ id: String, _ text: String, _ rep: inout Report) throws -> PJ {
        let d = ReaderDraft(text)
        var tally: [How: Int] = [:], positions = 0, kept = 0
        let s: PJ = try db.tx {
            for table in ["notes", "ask_turns"] {
                let sql = table == "notes" ? "SELECT id, anchor, text, kind, model FROM notes WHERE doc_id=? AND anchor IS NOT NULL"
                                           : "SELECT id, anchor, NULL AS text, 'ask' AS kind, NULL AS model FROM ask_turns WHERE doc_id=? AND anchor IS NOT NULL"
                for r in try db.all(sql, [id]) {
                    guard let raw = r.str("anchor"), let a = PJ.parse(raw), case .obj(var o) = a, let b = a.get("b").pureInt, b >= 0, !a.has("b0") else { continue }
                    let quote = r.str("model") == "highlight" ? r.str("text") : (a.get("s").string.flatMap { DocsPy.strip($0).isEmpty ? nil : $0 } ?? a.get("t").string)
                    let (nb, how) = place(b, quote, preferStd: r.str("kind") == "ask" || r.str("kind") == "ai", d)
                    tally[how, default: 0] += 1
                    guard nb != b else { kept += 1; continue }
                    o = o.map { $0.0 == "b" ? ("b", .int(nb)) : $0 } + [("b0", .int(b))]
                    try db.run("UPDATE \(table) SET anchor=? WHERE id=?", [PJ.obj(o).dumps(compact: true), r.str("id")])
                }
            }
            var old: PJ?
            if let row = try db.one("SELECT last_pos, last_total FROM docs WHERE id=? AND last_view='text' AND last_pos IS NOT NULL", [id]), let p = row.int("last_pos") {
                let np = spot(p, d), nt = max(1, d.total)
                old = .arr([.int(p), row.int("last_total").map { .int($0) } ?? .null])
                if np != p || row.int("last_total") != nt { try db.run("UPDATE docs SET last_pos=?, last_total=? WHERE id=?", [np, nt, id]) }
                positions += 1
            }
            var s = try state(db) ?? s0
            if let old { s = s.setting("old", s.get("old").setting(id, old)) }
            var n = s.get("n")
            for (h, c) in tally { n = n.setting(h.rawValue, .int((n.get(h.rawValue).pureInt ?? 0) + c)) }
            n = n.setting("kept", .int((n.get("kept").pureInt ?? 0) + kept)).setting("positions", .int((n.get("positions").pureInt ?? 0) + positions))
            s = s.setting("n", n)
            return try done(db, s, id)
        }
        rep.docs += 1; rep.positions += positions; rep.kept += kept
        for (h, c) in tally { rep.how[h, default: 0] += c }
        return s
    }

    /// 一处锚点的新序号。`b` 是旧的界面序号，`quote` 是它指的文字（高亮的字、问 AI 时那一句、笔记锚点开头的 40 字）
    static func place(_ b: Int, _ quote: String?, preferStd: Bool, _ d: ReaderDraft) -> (Int, How) {
        guard d.total > 0 else { return (b, .none) }
        let k = b < d.legacy.count ? d.legacy[b] : nil
        let hint = min(k.map { d.chunks[$0].blocks.lowerBound } ?? b, d.total - 1)
        guard let q = quote, !DocsPy.strip(q).isEmpty else { return (hint, .none) }
        let inChunk = k.flatMap { d.block(of: q, in: d.chunks[$0].blocks) }
        let asStd = b < d.total ? d.block(of: q, in: b..<(b + 1)) : nil
        switch (inChunk, asStd) {
        case let (x?, y?): return x == y ? (x, .chunk) : (preferStd ? y : x, .both)
        case let (x?, nil): return (x, .chunk)
        case let (nil, y?): return (y, .std)
        default: break
        }
        // 成对段落：界面原来把锚点记在中文那一块，划选的却可能是英文，英文那一块是旧序号的前一块
        if k != nil, b > 0, let x = d.block(of: q, in: d.chunks[d.legacy[b - 1]].blocks) { return (x, .chunk) }
        if let x = d.nearest(q, to: hint) { return (x, .near) }
        return (hint, .none)
    }
    /// 上次读到的地方：旧序号那一块的第一个标准序号；超出的取最后一块
    static func spot(_ p: Int, _ d: ReaderDraft) -> Int {
        guard p >= 0 else { return 0 }
        guard d.total > 0 else { return p }
        guard p < d.legacy.count else { return d.total - 1 }
        return min(d.chunks[d.legacy[p]].blocks.lowerBound, d.total - 1)
    }

    // ---------- 只补旧稿中有明确证据的漏项 ----------
    // 1.1 的 blocks_standard 已经是 done 也会进入这里。只处理与换算前备份完全相同的
    // 锚点、文档哈希与记录，不回退后来写入的锚点。换算全部完成后在单一交易里写入。
    private static func recover(_ db: CoreDB, root: String, freshTest: Bool, report: inout Report) throws {
        guard let s = try state(db), s.get("state").string == "done", !s.has("historyPass"),
              let missing = s.get("n").get("none").pureInt, missing > 0 else { return }
        let base = URL(fileURLWithPath: root, isDirectory: true)
        guard let names = DocsPy.listDir(base.appendingPathComponent("imports").path),
              names.contains(where: { $0.contains(".md.reader-backup-") }) else { return }
        let snapshot: CoreDB
        if freshTest {
            // corecheck 退回后重放，调用者明确要求不备份。只查当次换算、未改变序号的记录。
            snapshot = db
        } else {
            guard let name = s.get("backup").string, !name.contains("/"),
                  name.hasPrefix("reader_标准序号换算前_"), name.hasSuffix(".db") else { return }
            let file = base.appendingPathComponent("backup").appendingPathComponent(name)
            guard AnchorHistory.localFile(file, within: base),
                  let copy = try? CoreDB(path: file.path, readOnly: true), try state(copy) == nil else { return }
            snapshot = copy
        }
        let ids = try snapshot.all("""
            SELECT id, content_hash FROM docs WHERE (path IS NULL OR path='') AND
            id IN (SELECT doc_id FROM notes WHERE anchor IS NOT NULL UNION SELECT doc_id FROM ask_turns WHERE anchor IS NOT NULL)
            """)
        var changes: [PJ] = []
        for doc in ids {
            guard let id = doc.str("id"), let hash = doc.str("content_hash"),
                  try db.val("SELECT content_hash FROM docs WHERE id=? AND (path IS NULL OR path='')", [id]) as? String == hash,
                  let history = AnchorHistory.load(base, doc: id, names: names, hash: hash) else { continue }
            for table in ["notes", "ask_turns"] {
                let fields = table == "notes" ? "text, model, kind" : "content AS text, NULL AS model, role AS kind"
                let sql = "SELECT id, anchor, created_at, deleted_at, \(fields) FROM \(table) WHERE doc_id=? AND anchor IS NOT NULL"
                for row in try snapshot.all(sql, [id]) {
                    guard let key = row.str("id"), let raw = row.str("anchor"), let a = PJ.parse(raw),
                          let b = a.get("b").pureInt, b >= 0, !a.has("b0"), !a.has("moved"),
                          let live = try db.one(sql + " AND id=?", [id,key]),
                          ["anchor","created_at","deleted_at","kind","model","text"].allSatisfy({ row.str($0) == live.str($0) })
                    else { continue }
                    let quote = row.str("model") == "highlight" ? row.str("text")
                        : (a.get("s").string.flatMap { DocsPy.strip($0).isEmpty ? nil : $0 } ?? a.get("t").string)
                    guard let q = quote, let nb = history.locate(b, quote: q), nb != b else { continue }
                    let after = a.setting("b", .int(nb)).setting("b0", .int(b)).setting("moved", .str("changed"))
                    changes.append(.arr([.str(table),.str(key),.str(raw),.str(after.dumps(compact:true))]))
                }
            }
        }
        guard !changes.isEmpty, changes.count <= missing else { return }
        try db.tx {
            guard try state(db)?.dumps(compact:true) == s.dumps(compact:true) else { return }
            try applyHistory(changes, db, undo: false)
            let old = s.get("n")
            let n = old.setting("none", .int(missing - changes.count))
                .setting("history", .int(changes.count))
                .setting("kept", .int(max(0,(old.get("kept").pureInt ?? 0) - changes.count)))
            let pass = PJ.obj([("before",old),("rows",.arr(changes))])
            try save(db, s.setting("n",n).setting("historyPass",pass))
            report.how[.history] = changes.count
            report.how[.none] = max(0,(report.how[.none] ?? 0) - changes.count)
            report.kept = max(0,report.kept - changes.count)
        }
    }

    private static func applyHistory(_ changes: [PJ], _ db: CoreDB, undo: Bool) throws {
        for row in changes {
            guard let v = row.array, v.count == 4, let t = v[0].string, ["notes","ask_turns"].contains(t),
                  let id = v[1].string, let before = v[2].string, let after = v[3].string,
                  try db.run("UPDATE \(t) SET anchor=? WHERE id=? AND anchor=?", [undo ? before : after,id,undo ? after : before]) == 1
            else { throw CoreDB.Failure(message:"锚点已变化，停止批量调整，保留已有记录。") }
        }
    }

    /// 只撤销依据旧稿恢复的定位，不撤销 1.1 的标准序号、不改原引文或删除状态。
    static func undoHistory(_ db: CoreDB) throws {
        try db.tx {
            guard let s = try state(db), let rows = s.get("historyPass").get("rows").array else { return }
            try applyHistory(rows, db, undo: true)
            try save(db, s.setting("n",s.get("historyPass").get("before")).setting("historyPass",.str("undone")))
        }
    }

    // ---------- 退回 ----------
    /// 锚点换回 b0、上次读到的地方换回旧值，去掉进度记录。换算之后新加的锚点没有 b0，照原样留着
    static func undo(_ db: CoreDB) throws {
        try db.tx {
            try undoHistory(db)
            for table in ["notes", "ask_turns"] {
                for r in try db.all("SELECT id, anchor FROM \(table) WHERE anchor LIKE '%\"b0\"%'") {
                    guard let a = r.str("anchor").flatMap({ PJ.parse($0) }), case .obj(let o) = a, let b0 = a.get("b0").pureInt else { continue }
                    let back = o.filter { $0.0 != "b0" }.map { $0.0 == "b" ? ("b", PJ.int(b0)) : $0 }
                    try db.run("UPDATE \(table) SET anchor=? WHERE id=?", [PJ.obj(back).dumps(compact: true), r.str("id")])
                }
            }
            if case .obj(let old)? = try state(db)?.get("old") {
                for (id, v) in old {
                    guard let p = v.array, p.count == 2, let pos = p[0].pureInt else { continue }
                    try db.run("UPDATE docs SET last_pos=?, last_total=? WHERE id=? AND last_view='text'", [pos, p[1].pureInt, id])
                }
            }
            try db.run("DELETE FROM meta WHERE key=?", [key])
        }
    }

    // ---------- 进度与备份 ----------
    static func state(_ db: CoreDB) throws -> PJ? { (try db.val("SELECT value FROM meta WHERE key=?", [key]) as? String).flatMap { PJ.parse($0) } }
    private static func save(_ db: CoreDB, _ s: PJ) throws { try db.run("INSERT OR REPLACE INTO meta(key, value) VALUES(?,?)", [key, s.dumps(compact: true)]) }
    /// 从待办里划掉一篇；都划掉了就记为做完
    private static func done(_ db: CoreDB, _ s0: PJ, _ id: String) throws -> PJ {
        let left = (s0.get("left").array ?? []).filter { $0.string != id }
        let s = s0.setting("left", .arr(left)).setting("state", .str(left.isEmpty ? "done" : "running"))
        try save(db, s)
        return s
    }
    /// 换算之前的整库备份：另开一个只读连接做 VACUUM INTO（不能在交易里做），核对过再用正式的名字
    private static func copy(_ db: CoreDB, _ dataRoot: String) throws -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyyMMdd-HHmmss"
        let dir = dataRoot + "/backup", name = "reader_标准序号换算前_\(f.string(from: Date())).db", tmp = dir + "/." + name + ".tmp"
        try CoreFiles.mkdirs(dir)
        try? FileManager.default.removeItem(atPath: tmp)
        try CoreDB(path: db.path, readOnly: true).run("VACUUM INTO ?", [tmp])
        let ok: Bool = try {
            let c = try CoreDB(path: tmp, readOnly: true)
            return try c.val("PRAGMA quick_check") as? String == "ok"
                && ["docs", "notes", "ask_turns"].allSatisfy { t in (try? c.val("SELECT COUNT(*) FROM \(t)") as? Int64) == (try? db.val("SELECT COUNT(*) FROM \(t)") as? Int64) }
        }()
        guard ok else { try? FileManager.default.removeItem(atPath: tmp); throw CoreDB.Failure(message: "换算前的备份核对不过") }
        let final = dir + "/" + (DocsPy.exists(dir + "/" + name) ? name.replacingOccurrences(of: ".db", with: "-2.db") : name)
        try FileManager.default.moveItem(atPath: tmp, toPath: final)
        return DocsPy.name(final)
    }
}

private extension PJ {
    /// 对象里设一个键：有就原地换，没有加在末尾
    func setting(_ k: String, _ v: PJ) -> PJ {
        guard case .obj(var o) = self else { return .obj([(k, v)]) }
        if let i = o.firstIndex(where: { $0.0 == k }) { o[i].1 = v } else { o.append((k, v)) }
        return .obj(o)
    }
}
