import Foundation
import ReaderSync

// 别的设备写来的记录落进业务表（条文 7.6）。收下之后、平时启动补落、首次开启的第 6 步都走这里。
//
// 一篇文献的读写状态、位置、归档、声音、章节标注、旗标、成员照 SyncSettle 写；这里另管笔记与对话、清单本身、偏好与用量，
// 以及整篇移除与清单删除的「先收起来」。要在交易之外做的（批注文件、换朗读稿、发事件）记在 `Landing` 里，提交之后由调用的一方做。
//
// 规定与 SyncSettle 相同：有脏行没处理的、标为 held 的不落；写入都在 `applying` 之内。
extension CoreSync {
    /// 一次落库在交易之外还要做的事
    final class Landing {
        /// 批注文件要照投影写的 uid；`refresh` 是放回来的，没有等着落的也照投影重写一遍（收起期间收下的批注不在备份里）
        var marks: [[UInt8]: String] = [:], refresh: [[UInt8]: String] = [:]
        /// 朗读语言、跳过实证要经 scriptsApply 换的文献（uid）
        var scope: [[UInt8]: String] = [:]
        /// 朗读规则变了，要经 scriptsApply 换
        var rules = false
        /// 落过的文献在本机的行、清单
        var docs: Set<String> = [], lists: Set<String> = []
        var resets: Set<String> = []
        /// 预先合成的次序变了
        var queue = false
        /// 业务表里值真的变了的偏好（界面据此重读语速等，不必等下次启动）
        var prefs: Set<String> = []
        /// 收起来的文献：提交之后删原来的文件、忘掉播放位置
        var parked: [String] = [], unlink: [String] = []
        /// 放回来的文献与清单：提交之后删 sync-removed 里的那一份
        var restored: [String] = []
        /// sync-removed 里各篇的 uid，用到才读
        var removedIndex: [[UInt8]: [String]]?
        /// 全量核对数不同之处时用：整个交易随后退回，所以不写 sync-removed 与批注文件
        var dry = false
        var any: Bool { !docs.isEmpty || !lists.isEmpty || !marks.isEmpty || !scope.isEmpty || rules || !prefs.isEmpty || !parked.isEmpty || !restored.isEmpty }
    }

    /// 在交易里：落这几份清单、这几篇文献与这几项偏好、用量。清单在先，文献在后，成员随文献落
    func land(docs uids: [String], lists: [String], keys: [SyncKey], _ out: Landing) throws {
        try SyncTables.applying(db) {
            var more: [String] = []
            for l in lists { more += try landList(l, out) }
            var seen: Set<[UInt8]> = []
            let alias = try SyncView(store).alias
            for u in uids + more where seen.insert(Self.key(alias.canon(u))).inserted { try landDoc(u, out) }
            // 成员的次序在各篇落下之后照投影写回；本机没有这份清单的不写
            for l in lists where try db.val("SELECT 1 FROM playlists WHERE id=?", [l]) != nil { try settleOrder(l) }
            try landPrefs(keys.filter { $0.c == "pref" }, out)
            try landUsage(keys.filter { $0.c == "usage" })
            try landFeeds(keys)
        }
        // Materialize incoming project candidates as ordinary members outside
        // the remote-apply suppression window so membership can sync back.
        if !lists.isEmpty || keys.contains(where:{$0.c=="feeditem" && $0.field=="action"}) {
            _ = try FeedsCore(app).resolvePending()
        }
    }

    /// 本机不显示、收下就算落下的
    static func quiet(_ k: SyncKey) -> Bool {
        switch k.c {
        case "alias", "svc": return true
        case "doc": return ["info", "is", "hide", "opened", "num"].contains(k.field)
        default: return false
        }
    }
    /// 本机有没有还没变成记录的改动。`b` 不给的不论哪一栏
    func busy(_ c: String, _ a: String, _ b: String? = nil) throws -> Bool {
        if let b { return try db.val("SELECT 1 FROM sync_dirty WHERE c=? AND a=? AND b=?", [c, a, b]) != nil }
        return try db.val("SELECT 1 FROM sync_dirty WHERE c=? AND a=?", [c, a]) != nil
    }

    // ---------- 文献 ----------
    private func landDoc(_ uid: String, _ out: Landing) throws {
        var state = try SyncMerge.docState(uid, in: SyncView(store))
        var rows = try rows(state.group)
        let ids = rows.compactMap { $0.str("id") }
        if !state.present {
            // 整篇移除：书库文献与说明页没有移除这回事，只有 pdf:、text: 的会走到这里。
            // 本机还有没变成记录的改动的先不收：变成记录之后它可能使这一篇恢复（条文 5.7），收起来就丢了
            if try edited(state.group, ids) { return }
            for r in rows { try park(r, out) }
            // 批注文件已随行收进 sync-removed，没有地方可写；收下就算落下，放回来时照投影重写
            for i in try store.pending(owners: state.group) { try store.land(i.record) }
            return
        }
        if rows.isEmpty, try unpark(state, out) { rows = try self.rows(state.group); state = try SyncMerge.docState(uid, in: SyncView(store)) }
        // 别处的未知 PDF 在本机书库里有同一份：写出别名，落到书库那一篇（条文 3.3）
        if rows.isEmpty, let paper = try libraryMatch(state.group) {
            _ = try recorder().write(SyncKey("alias", state.uid, "to"), ["to": .str(paper)], at: SyncTime.now())
            try landDoc(paper, out)
            return
        }
        let playing = rows.contains { docs.playing($0.str("id") ?? "") }
        // 正在朗读的那一篇不动朗读位置与上次停的地方，停下之后再落
        if try settle(state.uid, playing ? Part.all.subtracting([.speech, .spots]) : .all, merged: true) { out.queue = true }
        if !rows.isEmpty {
            // 只让真正落库的远端重置作废旧进度，不让同步笔记等无关事件打断阅读。
            if state.read.r > 0 {
                for row in rows where SyncTime.ms(row["progress_reset_at"]).map({ $0 / 1000 != state.read.r / 1000 }) ?? true {
                    guard let id = row.str("id") else { continue }
                    let value = try db.val("SELECT progress_reset_at FROM docs WHERE id=?", [id])
                    if let reset = SyncTime.ms(value), reset / 1000 == state.read.r / 1000 { out.resets.insert(id) }
                }
            }
            try landPieces(state, rows, out)
            if try scopeWanted(state, rows) { out.scope[Self.key(state.uid)] = state.uid }
        }
        for i in try store.pending(owners: state.group) {
            let k = i.record.key
            if k.c == "pdfnote" { out.marks[Self.key(state.uid)] = state.uid }
            else if Self.quiet(k) || (k.c == "doc" && k.field == "voice" && !DocsPy.same(k.f, voiceField)) { try store.land(i.record) }
        }
        out.docs.formUnion(rows.compactMap { $0.str("id") })
    }

    /// 这一篇在本机还有没变成记录的改动：文档的各栏、位置、听过的、章节标注、旗标、等级、批注、笔记、对话、加进清单
    private func edited(_ group: [String], _ ids: [String]) throws -> Bool {
        if ids.isEmpty { return false }
        func list(_ a: [String]) -> String { a.map { _ in "?" }.joined(separator: ",") }
        let docKeys = ids.map { "doc:" + $0 }
        return try db.val("""
            SELECT 1 FROM sync_dirty WHERE (c IN ('docs','positions','heard') AND a IN (\(list(ids)))) OR (c='meta' AND a IN (\(list(ids))))
              OR (c IN ('flags','ratings') AND a IN (\(list(ids)))) OR (c='pdfnote' AND a IN (\(list(group + docKeys)))) OR (c='playlist_items' AND b IN (\(list(ids))))
              OR (c='notes' AND a IN (SELECT id FROM notes WHERE doc_id IN (\(list(ids))))) OR (c='ask_turns' AND a IN (SELECT id FROM ask_turns WHERE doc_id IN (\(list(ids)))))
            LIMIT 1
            """, ids + ids.map { "sections:" + $0 } + docKeys + group + docKeys + ids + ids + ids) != nil
    }

    /// 一组里只有 `pdf:`、本机没有行的：先与本机登记过的 PDF 指纹比（本机那一份连到了书库），再用锁外在书库里找到的
    func libraryMatch(_ group: [String]) throws -> String? {
        guard group.allSatisfy({ SyncID.kind($0) == .pdf }) else { return nil }
        for u in group {
            // `pdf:` 里是指纹的前一段，`pdf_hash` 存的是完整的
            if let p = try db.val("SELECT uid FROM sync_docs WHERE substr(pdf_hash, 1, ?)=? AND uid LIKE 'paper:%' ORDER BY uid LIMIT 1", [u.count - 4, String(u.dropFirst(4))]) as? String { return p }
            if let p = libraryCopies[u] { return p }
        }
        return nil
    }

    // ---------- 笔记与对话 ----------
    /// 看得见的都核对一遍（放回来的文献的笔记早已落下，不在等着落的里面）；看不见的只看等着落的，有行的写删除
    private func landPieces(_ s: SyncDocState, _ rows: [Row], _ out: Landing) throws {
        let ids = rows.compactMap { $0.str("id") }, holes = ids.map { _ in "?" }.joined(separator: ",")
        let waiting = try store.pending(owners: s.group).filter { $0.record.key.c == "note" || $0.record.key.c == "ask" }
        func done(_ c: String, _ id: String) throws { for i in waiting where i.record.key.c == c && DocsPy.same(i.record.key.k, id) { try store.land(i.record) } }
        func held(_ c: String, _ id: String) throws -> Bool { try store.items(c: c, k: id).contains { try store.held($0.record.key) } }
        // 锚点放在哪里要用那一行的正文；读不到的这一条留着，以后补落时在锁外先读正文
        func anchor(_ p: SyncPiece, _ doc: Row) -> (ok: Bool, json: String?) {
            let made = p.made?.val, a = (p.c == "ask" ? made?["q"]?.object : made)?["anchor"]?.object
            guard let a else { return (true, nil) }
            guard let b = try? body(doc) else { return (false, nil) }
            return (true, Self.kernelAnchor(a, b.anchor.place(p)))
        }
        // 笔记
        var notes: [[UInt8]: Row] = [:]
        for r in try db.all("SELECT * FROM notes WHERE doc_id IN (\(holes))", ids) { notes[Self.key(r.str("id") ?? "")] = r }
        for p in s.notes {
            guard let made = p.made?.val, try !busy("notes", p.id), try !held("note", p.id) else { continue }
            let have = notes[Self.key(p.id)], doc = have.flatMap { h in rows.first { DocsPy.same($0.str("id") ?? "", h.str("doc_id") ?? "") } } ?? rows[0]
            let (ok, proposed) = anchor(p, doc)
            if !ok { continue }
            let a = Self.preserveLocalRemap(previous: have?.str("anchor"), proposed: proposed)
            if let have {
                var sets: [(String, Any?)] = []
                if !DocsPy.same(have.str("text") ?? "", p.shownText) { sets.append(("text", p.shownText)) }
                if !(have["deleted_at"] is NSNull) { sets.append(("deleted_at", nil)) }
                if !Self.sameAnchor(have.str("anchor"), a) { sets.append(("anchor", a)) }
                if !sets.isEmpty { try db.run("UPDATE notes SET \(sets.map { $0.0 + "=?" }.joined(separator: ", ")) WHERE id=?", sets.map(\.1) + [p.id]) }
            } else {
                try db.run("INSERT INTO notes(id, doc_id, kind, text, anchor, sec, model, origin, created_at, deleted_at) VALUES(?,?,?,?,?,?,?,NULL,?,NULL)",
                           [p.id, doc.str("id"), made["kind"]?.string ?? "", p.shownText, a, made["sec"]?.string, made["model"]?.string, SyncTime.iso(made["created"]?.int ?? 0)])
            }
            // 放进本机的稿里与原来的锚点不同时写 `at.<本机 draft>`（条文 3.5）。这是机器对位，不使笔记恢复；落库时就写，全量核对才不会再写
            if a != nil, let at = try noteAt(["anchor": a as Any], doc, made: p.made?.val), try store.landed(SyncKey("note", p.id, "at." + at.draft))?.val != at.val {
                _ = try recorder().write(SyncKey("note", p.id, "at." + at.draft), at.val, at: SyncTime.now())
            }
            try done("note", p.id)
        }
        // 对话：一轮两行
        var turns: [[UInt8]: Row] = [:], added: Set<String> = []
        for r in try db.all("SELECT * FROM ask_turns WHERE doc_id IN (\(holes))", ids) { turns[Self.key(r.str("id") ?? "")] = r }
        for p in s.turns {
            guard let made = p.made?.val, let q = made["q"]?.object, try !busy("ask_turns", p.id), try !held("ask", p.id) else { continue }
            let have = turns[Self.key(p.id)], doc = have.flatMap { h in rows.first { DocsPy.same($0.str("id") ?? "", h.str("doc_id") ?? "") } } ?? rows[0]
            let (ok, a) = anchor(p, doc)
            if !ok { continue }
            let answer = made["a"]?.object, aid = answer?["id"]?.string
            if let have {
                if !(have["deleted_at"] is NSNull) { try db.run("UPDATE ask_turns SET deleted_at=NULL WHERE id IN (?, ?)", [p.id, aid ?? p.id]) }
            } else {
                let at = SyncTime.iso(made["created"]?.int ?? 0), did = doc.str("id") ?? ""
                let seq = (try db.val("SELECT MAX(seq) FROM ask_turns WHERE doc_id=?", [did]) as? Int64) ?? 0
                let head = "INSERT INTO ask_turns(id, doc_id, seq, role, content, prefix, anchor, stopped, usage, sent, created_at) VALUES(?,?,?,?,?,?,?,?,?,?,?)"
                try db.run(head, [p.id, did, seq + 1, "user", q["text"]?.string ?? "", q["prefix"]?.string, a, 0, nil, q["sent"]?.string, at])
                if let answer, let aid {
                    try db.run(head, [aid, did, seq + 2, "assistant", answer["text"]?.string ?? "", nil, a, answer["stopped"] == .int(1) ? 1 : 0, answer["usage"]?.string, nil, at])
                }
                added.insert(did)
            }
            try done("ask", p.id)
        }
        // 看不见了的：本机有行的写删除时间。删掉之后才到的改字、对位也在这里收下，否则一直等着落
        var seen: Set<[UInt8]> = []
        for i in waiting where seen.insert(Self.key(i.record.key.c + "/" + i.record.key.k)).inserted {
            let c = i.record.key.c, id = i.record.key.k
            if (c == "note" ? s.notes : s.turns).contains(where: { DocsPy.same($0.id, id) }) { continue }
            guard try !busy(c == "note" ? "notes" : "ask_turns", id), try !held(c, id) else { continue }
            let gone = try store.get(SyncKey(c, id, "is")), at = SyncTime.iso(gone?.val["del"]?.int ?? gone?.t ?? SyncTime.now())
            if c == "note" { try db.run("UPDATE notes SET deleted_at=? WHERE id=? AND deleted_at IS NULL", [at, id]) }
            else {
                let aid = try store.get(SyncKey("ask", id, "made"))?.val["a"]?.object?["id"]?.string ?? id
                try db.run("UPDATE ask_turns SET deleted_at=? WHERE id IN (?, ?) AND deleted_at IS NULL", [at, id, aid])
            }
            try done(c, id)
        }
        // 新加的轮按（建立时间，轮编号）重排，回答紧跟在提问后面
        for did in added { try resequence(did) }
    }
    private func resequence(_ doc: String) throws {
        var rounds: [(at: Int64, id: String, rows: [String])] = []
        for r in try db.all("SELECT id, role, created_at FROM ask_turns WHERE doc_id=? ORDER BY seq, id", [doc]) {
            let id = r.str("id") ?? ""
            if r.str("role") == "assistant", !rounds.isEmpty, rounds[rounds.count - 1].rows.count == 1 { rounds[rounds.count - 1].rows.append(id); continue }
            rounds.append((SyncTime.ms(r["created_at"]) ?? 0, id, [id]))
        }
        rounds.sort { $0.at != $1.at ? $0.at < $1.at : DocsPy.less($0.id, $1.id) }
        var n = 0
        for r in rounds { for id in r.rows { n += 1; try db.run("UPDATE ask_turns SET seq=? WHERE id=? AND seq IS NOT ?", [n, id, n]) } }
    }
    /// 记录里的锚点 → 内核的 {b, h, t, s}。对不上的留在原来那一段，标 `moved: lost`，界面列出来让用户处理
    static func kernelAnchor(_ a: SyncObject, _ at: SyncAnchor.Place?) -> String {
        var o: [(String, PJ)] = [("b", .int(Int(at?.b ?? Int(a["b"]?.int ?? 0))))]
        if let h = a["h"]?.string { o.append(("h", .str(h))) }
        let t = a["t"]?.string ?? "", q = a["q"]?.string ?? t
        o.append(("t", .str(t)))
        if !DocsPy.same(q, t) { o.append(("s", .str(q))) }
        if at == nil { o.append(("moved", .str("lost"))) }
        return PJ.obj(o).dumps(compact: true)
    }
    // A local draft migration can identify the paragraph from its paired original
    // even after a translation has changed. A replay only has the old quotation.
    // Its failure to find it adds no evidence against that specific local mapping.
    static func preserveLocalRemap(previous: String?, proposed: String?) -> String? {
        guard let previous, let proposed, let old = PJ.parse(previous), let new = PJ.parse(proposed),
              old.get("moved").string == "changed", new.get("moved").string == "lost",
              let b = old.get("b").pureInt, b >= 0, b == new.get("b").pureInt,
              let original = old.get("b0").pureInt, original >= 0,
              old.get("t").string != nil,
              ["t", "s", "h"].allSatisfy({ DocsPy.same(old.get($0).dumps(), new.get($0).dumps()) })
        else { return proposed }
        return previous
    }
    private static func sameAnchor(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        let x = PJ.parse(a), y = PJ.parse(b)
        return ["b", "h", "t", "s", "moved"].allSatisfy { k in (x?.get(k) ?? .null).dumps() == (y?.get(k) ?? .null).dumps() }
    }

    // ---------- 朗读语言与跳过实证 ----------
    /// 这一篇各行的朗读语言、阅读范围与合并结果不同而能换的。在交易外经 scriptsApply 换（`applyScopes`）
    func scopeWanted(_ s: SyncDocState, _ rows: [Row]) throws -> Bool {
        try !scopeChanges(s, rows).isEmpty || store.pending(owners: s.group).contains { ["lang", "mode"].contains($0.record.key.f) && $0.record.key.c == "doc" }
    }
    private func scopeChanges(_ s: SyncDocState, _ rows: [Row]) throws -> [(id: String, lang: String?, mode: String?)] {
        let lang = s.field("lang")?["v"]?.string, mode = s.field("mode")?["v"]?.string ?? "all"
        var out: [(id: String, lang: String?, mode: String?)] = []
        for r in rows {
            let id = r.str("id") ?? ""
            // 用户刚改、还没变成记录的不动
            var l = lang, m: String? = mode
            if let x = l, try busy("docs", id, "lang") || DocsPy.same(r.str("lang") ?? "", x) { l = nil }
            if try busy("docs", id, "mode") || DocsPy.same(CoreDocs.nonEmpty(r, "read_mode") ?? "all", mode) { m = nil }
            if l != nil || m != nil { out.append((id, l, m)) }
        }
        return out
    }
    /// 交易外、在 `docs.sync` 里：照合并结果给各行换朗读语言与阅读范围，换好的记为已落下。
    /// 正在朗读的等停下；跳过实证而本机没有章节标注的留着，标注到了再换。只登记朗读稿，不引起合成
    func applyScopes(_ uids: [String], _ out: Landing) throws {
        for uid in uids {
            let s = try SyncMerge.docState(uid, in: SyncView(store)), rows = try rows(s.group)
            if rows.contains(where: { docs.playing($0.str("id") ?? "") }) { continue }
            var ok = true
            for c in try scopeChanges(s, rows) {
                if let m = c.mode, m != "all", try docs.sections(c.id) == nil { ok = false; continue }
                var body: [(String, PJ)] = []
                if let l = c.lang { body.append(("lang", .str(l))) }
                if let m = c.mode { body.append(("mode", .str(m))) }
                do { _ = try CoreSpeech.shared(app).applyScope(c.id, .obj(body), synced: true); out.docs.insert(c.id) } catch { ok = false }
            }
            guard ok else { continue }
            try db.tx { for i in try store.pending(owners: s.group) where i.record.key.c == "doc" && ["lang", "mode"].contains(i.record.key.f) { try store.land(i.record) } }
        }
    }

    // ---------- 清单 ----------
    /// 回放回来或新建的清单里的各篇：它们的成员早已收下，要另外落一次
    private func landList(_ id: String, _ out: Landing) throws -> [String] {
        if try busy("playlists", id, "gone") || busy("playlists", id, "new") || busy("collections", id)
            || busy("collection_reviews", id) || busy("collection_columns", id) { return [] }
        let view = try SyncView(store), state = try SyncMerge.listState(id, in: view)
        var row = try db.one("SELECT * FROM playlists WHERE id=?", [id]), members: [String] = []
        let waiting = try store.pending(owners: [id]).filter { $0.record.key.c != "member" }
        if !state.exists {
            // 刚加进来、还没变成记录的成员会使清单恢复（条文 5.7）：先不收，等它变成记录（例如文档登记之后）
            if row != nil, try busy("playlist_items", id) || busy("collection_papers", id) { return [] }
            if let row { try parkList(row, out) }
            for i in waiting { try store.land(i.record) }
            out.lists.insert(id)
            return []
        }
        if row == nil {
            if try unparkList(id, out) { row = try db.one("SELECT * FROM playlists WHERE id=?", [id]) }
            else {
                let now = CoreTime.nowISO()
                try db.run("INSERT INTO playlists(id, name, created_at, updated_at, active, origin, pos) VALUES(?,?,?,?,0,NULL,NULL)",
                           [id, state.field("name")?["name"]?.string ?? "", SyncTime.iso(state.created), now])
                row = try db.one("SELECT * FROM playlists WHERE id=?", [id])
            }
            members = try state.members().map(\.uid)
        }
        guard let row else { return members }
        var skip: Set<String> = []
        if let want = state.field("name"), let name = want["name"]?.string {
            if try busy("playlists", id, "name") || busy("meta", "plname:" + id) { skip.insert("name") }
            else if try listName(row) != want {
                if !DocsPy.same(row.str("name") ?? "", name) { try db.run("UPDATE playlists SET name=? WHERE id=?", [name, id]) }
                var renamed = row; renamed["name"] = name
                try db.run("DELETE FROM meta WHERE key=?", ["plname:" + id])
                if try listName(renamed) != want, let title = want["title"]?.string {
                    let v = PJ.obj([("of", .str(name)), ("group", .str(want["group"]?.string ?? "")), ("title", .str(title)), ("en", .str(want["en"]?.string ?? ""))])
                    try db.run("INSERT INTO meta(key, value) VALUES(?, ?)", ["plname:" + id, v.dumps(compact: true)])
                }
            }
        }
        if let p = state.p {
            if try busy("playlists", id, "pos") { skip.insert("pos") }
            else if Self.pos(row["pos"]) != p { try db.run("UPDATE playlists SET pos=? WHERE id=?", [Double(p) / Double(SyncOrder.unit), id]) }
        }
        try landResearch(state, waiting, view.alias)
        for i in waiting where !skip.contains(i.record.key.f) { try store.land(i.record) }
        out.lists.insert(id)
        return members
    }

    // ---------- 偏好与用量 ----------
    private func landPrefs(_ keys: [SyncKey], _ out: Landing) throws {
        let view = try SyncView(store)
        for key in keys {
            guard let item = try store.item(key), !item.applied, try !store.held(key) else { continue }
            let name = key.k, want = try SyncMerge.value(key, in: view)?["v"]
            if name.hasPrefix("rules.") { out.rules = true; continue }          // 一起经 scriptsApply 换
            var col = name, text: String?, ok = true
            switch name {
            case "rate": text = want?.int.map { SettingsPy.floatText(SettingsPy.round2(Double($0) / 100)) }
            case "new_lang": text = want?.string.flatMap { SettingsPrefs.langModes.contains($0) ? SettingsPy.jsonString($0) : nil }; ok = want == nil || text != nil
            case _ where name.hasPrefix("new_voice."):
                // 只用本机现用语音服务的，而且要在它的声音清单里、与新文献的默认来源合得来；别的服务的只转存
                guard DocsPy.same(name, "new_voice." + service.provider.id) else { try store.land(item.record); continue }
                col = "new_voice"
                guard let v = want?.string else { try store.land(item.record); continue }
                let prefs = SettingsPrefs(app: app), source = try prefs.all()["new_source"] as? String ?? ""
                ok = service.voices.contains { DocsPy.same($0, v) } && prefs.familySources("plus").contains(source)
                text = SettingsPy.jsonString("plus:" + v)
            case _ where Self.switches.contains(name): text = want?.int.map { $0 != 0 ? "true" : "false" }
            case _ where Self.prices.contains(name): text = want?.string.flatMap { SettingsPy.Num(literal: $0)?.text }
            default: try store.land(item.record); continue          // 本机没有的偏好
            }
            guard ok, try !busy("prefs", col) else { continue }
            let have = try db.one("SELECT value FROM prefs WHERE key=?", [col])
            if let text { if have?.str("value") != text { try db.run("INSERT INTO prefs(key, value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", [col, text]); out.prefs.insert(col) } }
            else if have != nil { try db.run("DELETE FROM prefs WHERE key=?", [col]); out.prefs.insert(col) }
            try store.land(item.record)
        }
    }
    /// 朗读规则的五项合成一份，经 scriptsApply 换（交易外、`docs.sync` 里）。没有记录或已清空的用默认值
    func applyRules() throws {
        let view = try SyncView(store), now = try docs.rules()
        var want: [(String, PJ)] = [], waiting: [SyncRecord] = []
        for k in CoreDocs.ruleKeys {
            let key = SyncKey("pref", "rules." + k, "v")
            if try busy("prefs", "rules") || store.held(key) { return }
            if let i = try store.item(key), !i.applied { waiting.append(i.record) }
            let v = try SyncMerge.value(key, in: view)?["v"], d = CoreDocs.defaultRules[k] ?? .null
            if Self.ruleSwitches.contains(k) { want.append((k, v?.int.map { .bool($0 != 0) } ?? d)) } else { want.append((k, v?.string.map { .str($0) } ?? d)) }
        }
        if !CoreDocs.ruleKeys.allSatisfy({ k in now[k].map { $0.dumps() } == want.first { $0.0 == k }?.1.dumps() }) {
            _ = try CoreSpeech.shared(app).scriptsApply(.obj([("prefs", .obj([("rules", .obj(want))]))]), synced: true)
        }
        try db.tx { for r in waiting { try store.land(r) } }
    }
    /// 别的设备（含本机以前的编号）的用量存进 sync_usage，不进 usage（条文 5.6）。本机现在的编号写的读回来，本机已有，只记为落下
    private func landUsage(_ keys: [SyncKey]) throws {
        let me = try Self.device(db)
        for key in keys {
            guard let item = try store.item(key), !item.applied, let u = SyncUsage.Key(key.k) else { continue }
            if !DocsPy.same(u.device, me) {
                try db.run("INSERT INTO sync_usage(d, day, kind, amount) VALUES(?,?,?,?) ON CONFLICT(d, day, kind) DO UPDATE SET amount=excluded.amount",
                           [u.device, u.day, u.kind, item.record.val["n"]?.int ?? 0])
            }
            try store.land(item.record)
        }
    }
    /// 显示用的当月合计要加上的：别的设备的减去换编号时由旧编号写出的基数（条文 5.6）。`rows` 是本机 usage 的（kind, n）
    func usageRows(_ month: String, _ rows: [Row]) throws -> [Row] {
        var sum: [(String, Int64)] = rows.map { ($0.str("kind") ?? "", ($0["n"] as? Int64) ?? 0) }
        func add(_ k: String, _ n: Int64) { if let i = sum.firstIndex(where: { DocsPy.same($0.0, k) }) { sum[i].1 += n } else { sum.append((k, n)) } }
        for r in try db.all("SELECT kind, SUM(amount) AS n FROM sync_usage WHERE day=? OR day LIKE ? GROUP BY kind", [month, month + "-%"]) { add(r.str("kind") ?? "", (r["n"] as? Int64) ?? 0) }
        for r in try db.all("SELECT kind, SUM(amount) AS n FROM sync_usage_base WHERE day=? OR day LIKE ? GROUP BY kind", [month, month + "-%"]) { add(r.str("kind") ?? "", -((r["n"] as? Int64) ?? 0)) }
        return sum.map { ["kind": $0.0, "n": $0.1] }
    }
    /// 读用量的接口另给的按设备分列：本机现在的编号与别的各台，各种类当月的数
    func usageByDevice(_ month: String) throws -> [[String: Any]] {
        let me = try Self.device(db)
        var out: [(String, [String: Int64])] = [(me, [:])]
        func add(_ d: String, _ k: String, _ n: Int64) {
            if let i = out.firstIndex(where: { DocsPy.same($0.0, d) }) { out[i].1[k, default: 0] += n } else { out.append((d, [k: n])) }
        }
        for r in try db.all("SELECT kind, SUM(amount) AS n FROM usage WHERE day LIKE ? GROUP BY kind", [month + "-%"]) { add(me, r.str("kind") ?? "", (r["n"] as? Int64) ?? 0) }
        for r in try db.all("SELECT kind, SUM(amount) AS n FROM sync_usage_base WHERE day=? OR day LIKE ? GROUP BY kind", [month, month + "-%"]) { add(me, r.str("kind") ?? "", -((r["n"] as? Int64) ?? 0)) }
        for r in try db.all("SELECT d, kind, SUM(amount) AS n FROM sync_usage WHERE day=? OR day LIKE ? GROUP BY d, kind ORDER BY d", [month, month + "-%"]) { add(r.str("d") ?? "", r.str("kind") ?? "", (r["n"] as? Int64) ?? 0) }
        return out.map { ["device": $0.0, "this": DocsPy.same($0.0, me), "amounts": $0.1] }
    }

    // ---------- 收起来与放回来（远端的整篇移除与清单删除）----------
    // 「先读到删除、后读到恢复」是正常的到达次序，所以不调 removeDoc：行与文件收进 <数据目录>/sync-removed/<编号>/，恢复时放回。
    // 收：先写好那一份再删行，提交之后才删原来的文件；放：先放回文件再插行，提交之后才删那一份。哪一步中途退出，重来结果都相同
    private func removedDir(_ id: String) -> String { docs.dataPath("sync-removed", id) }
    private static let keptFiles = [("imports", ".md", "imports.md"), ("annotations", ".json", "annotations.json"), ("digests", ".json", "digest.json")]

    /// 一篇文档的行（docs、meta 里的对应、登记）写成一份 JSON，连同文件抄进去。本机移除时（`keepRemoved`）也写这一份
    func keepRow(_ id: String) throws -> [String] {
        guard let row = try docs.get(id) else { return [] }
        let dir = removedDir(id)
        var meta: [String: Any] = [:]
        for k in ["paperdoc:", "colldoc:", "sections:"] { if let v = try db.val("SELECT value FROM meta WHERE key=?", [k + id]) { meta[k + id] = v } }
        let sd = try db.one("SELECT * FROM sync_docs WHERE doc_id=?", [id])?.jsonReady
        let doc: [String: Any] = ["doc": row.jsonReady, "meta": meta, "sync": sd ?? NSNull()]
        try CoreFiles.mkdirs(dir)
        try CoreFiles.atomicWrite(dir + "/doc.json", JSONSerialization.data(withJSONObject: doc, options: [.sortedKeys]))
        var moved: [String] = []
        for (sub, ext, name) in Self.keptFiles {
            let from = docs.dataPath(sub, id + ext)
            // 书库文献的批注随书库条目留着
            if sub == "annotations", try docs.paperMapping(id) != nil { continue }
            if DocsPy.isFile(from) { try CoreFiles.atomicWrite(dir + "/" + name, DocsPy.readBytes(from)); moved.append(from) }
        }
        return moved
    }
    private func park(_ row: Row, _ out: Landing) throws {
        let id = row.str("id") ?? ""
        if !out.dry { out.unlink += try keepRow(id) }
        for table in ["playlist_items", "notes", "ask_turns", "positions", "heard", "scripts"] { try db.run("DELETE FROM \(table) WHERE doc_id=?", [id]) }
        for k in ["paperdoc:", "colldoc:", "sections:"] { try db.run("DELETE FROM meta WHERE key=?", [k + id]) }
        try db.run("DELETE FROM docs WHERE id=?", [id])
        try db.run("DELETE FROM sync_docs WHERE doc_id=?", [id])
        if (row.int("queued") ?? 0) != 0 { out.queue = true }
        out.parked.append(id)
    }
    /// 收起来的各篇是哪个 uid。一次落库只看一次
    private func removedIndex(_ out: Landing) -> [[UInt8]: [String]] {
        if let i = out.removedIndex { return i }
        let all = removedIndex()
        out.removedIndex = all
        return all
    }
    /// sync-removed 里各篇的 uid。第一版不清理这个目录，篇数只增不减：读过的 doc.json 记住，文件没变就不再读
    func removedIndex() -> [[UInt8]: [String]] {
        let root = docs.dataPath("sync-removed")
        var all: [[UInt8]: [String]] = [:], seen: [String: (stamp: String, uid: String?)] = [:]
        for id in DocsPy.sorted(DocsPy.listDir(root) ?? []) {
            let path = root + "/" + id + "/doc.json", stamp = Self.stamp(path) ?? "-"
            let u = removedSeen[id].flatMap { $0.stamp == stamp ? $0 : nil }?.uid ?? CoreFiles.readJSON(path)?.get("sync").get("uid").string
            seen[id] = (stamp, u)
            if let u { all[Self.key(u), default: []].append(id) }
        }
        removedSeen = seen
        return all
    }
    /// 这一篇在本机没有行而收起来过的，放回来。回放回了没有
    private func unpark(_ s: SyncDocState, _ out: Landing) throws -> Bool {
        // 书库文献在本机移除只是不再打开，没有移除这回事，不因为别处的改动放回来；说明页随清单收、随清单放
        if s.group.contains(where: { SyncID.kind($0) == .paper }) { return false }
        if let l = s.group.first(where: { SyncID.kind($0) == .coll }), try db.val("SELECT 1 FROM playlists WHERE id=?", [String(l.dropFirst(5))]) == nil { return false }
        var done = false
        for u in s.group {
            for id in removedIndex(out)[Self.key(u)] ?? [] { if try !exists(id), try restoreDoc(id, out) { done = true } }
        }
        return done
    }
    private func restoreDoc(_ id: String, _ out: Landing) throws -> Bool {
        let dir = removedDir(id)
        guard let data = try? DocsPy.readBytes(dir + "/doc.json"), let v = try JSONSerialization.jsonObject(with: data) as? [String: Any], let row = v["doc"] as? [String: Any] else { return false }
        for (sub, ext, name) in Self.keptFiles where !out.dry && DocsPy.isFile(dir + "/" + name) && !DocsPy.exists(docs.dataPath(sub, id + ext)) {
            try CoreFiles.mkdirs(docs.dataPath(sub))
            if sub == "annotations", let file = CoreFiles.readJSON(dir + "/" + name), let all = file.get("highlights").array, let u = (v["sync"] as? [String: Any])?["uid"] as? String {
                // 只放回合并结果里仍显示的：移除时写了删除的，以及从没写过记录的（加了还没写出就整篇移除了，与「加了马上又删的不写」相同），
                // 留下来就只有这一台有。合并结果里有、文件里没有的，随后照等着落的写进去
                let shown = Set(try SyncMerge.docState(u, in: SyncView(store)).pdfSpots.flatMap(\.shown).map { Self.key($0.id) })
                try files.putMarks(docs.dataPath(sub, id + ext), all.filter { m in m.get("id").string.map { shown.contains(Self.key($0)) } ?? true })
            } else { try CoreFiles.atomicWrite(docs.dataPath(sub, id + ext), DocsPy.readBytes(dir + "/" + name)) }
        }
        try insert("docs", row)
        if let sd = v["sync"] as? [String: Any] { try insert("sync_docs", sd, replace: true); if let u = sd["uid"] as? String { try chooseMain(u) } }
        for (k, val) in (v["meta"] as? [String: Any]) ?? [:] { try db.run("INSERT OR REPLACE INTO meta(key, value) VALUES(?,?)", [k, val]) }
        try db.run("UPDATE docs SET version=version+1 WHERE id=?", [id])
        // 移除之前改了、还没变成记录的声音、语言、阅读范围（脏行跟着行一起没了），合并结果里又没有的：放回后补编，否则只有这一台是这个值。
        // 补编的时间是放回的时间，合并结果里没有这一项，所以不会盖掉别处的
        if let u = (v["sync"] as? [String: Any])?["uid"] as? String {
            let s = try SyncMerge.docState(u, in: SyncView(store)), now = SyncTime.now()
            var redo: [String] = []
            if s.field(voiceField) == nil, CoreSync.voice(row["voice"] as? String) != nil { redo.append("voice") }
            if s.field("lang") == nil, let l = row["lang"] as? String, l != "all" { redo.append("lang") }
            if s.field("mode") == nil, let m = row["read_mode"] as? String, m != "all" { redo.append("mode") }
            for b in redo { try db.run("INSERT OR IGNORE INTO sync_dirty(c,a,b,t) VALUES('docs',?,?,?)", [id, b, now]) }
            // 章节标注同理：跳过实证要靠它，别处没有就落不了
            if let draft = (v["sync"] as? [String: Any])?["draft"] as? String, (v["meta"] as? [String: Any])?["sections:" + id] != nil, s.field("sect." + draft) == nil {
                try db.run("INSERT OR IGNORE INTO sync_dirty(c,a,b,t) VALUES('meta',?,'',?)", ["sections:" + id, now])
            }
            out.refresh[Self.key(u)] = u
        }
        out.restored.append(dir)
        out.docs.insert(id)
        return true
    }
    /// 照表现有的栏写一行；收起来之后程序升级多了栏的，新栏用默认值
    private func insert(_ table: String, _ row: [String: Any], replace: Bool = false) throws {
        let cols = Set(try db.all("PRAGMA table_info(\(table))").compactMap { $0.str("name") })
        let keys = row.keys.filter(cols.contains).sorted()
        try db.run("INSERT \(replace ? "OR REPLACE " : "")INTO \(table)(\(keys.joined(separator: ", "))) VALUES(\(keys.map { _ in "?" }.joined(separator: ",")))", keys.map { row[$0] is NSNull ? nil : row[$0] })
    }

    private static let listTables = [("playlists", "id"), ("playlist_items", "playlist_id"), ("collections", "playlist_id"), ("collection_papers", "playlist_id"),
                                     ("collection_reviews", "playlist_id"), ("collection_columns", "playlist_id")]
    /// 清单：七处的行写成一份，再照 `CorePlaylists.delete` 的范围删。说明页那一篇一起收
    private func parkList(_ row: Row, _ out: Landing) throws {
        let id = row.str("id") ?? "", dir = removedDir(id)
        var all: [String: Any] = [:]
        for (table, col) in Self.listTables { all[table] = try db.all("SELECT * FROM \(table) WHERE \(col)=?", [id]).map(\.jsonReady) }
        all["plname"] = try db.val("SELECT value FROM meta WHERE key=?", ["plname:" + id]) ?? NSNull()
        if !out.dry {
            try CoreFiles.mkdirs(dir)
            try CoreFiles.atomicWrite(dir + "/list.json", JSONSerialization.data(withJSONObject: all, options: [.sortedKeys]))
        }
        for (table, col) in Self.listTables.reversed() { try db.run("DELETE FROM \(table) WHERE \(col)=?", [id]) }
        try db.run("DELETE FROM meta WHERE key=?", ["plname:" + id])
        if (row.int("active") ?? 0) != 0 { _ = try docs.setQueue([]); out.queue = true }
        let colldoc = CoreCollections.docId(for: id)
        if let r = try docs.get(colldoc) { try park(r, out) }
    }
    /// 先放回种类、条件、说明、属性、综述、列这些还没有记录的内容；成员与名称、次序照投影。预先合成不放回
    private func unparkList(_ id: String, _ out: Landing) throws -> Bool {
        let dir = removedDir(id)
        guard let data = try? DocsPy.readBytes(dir + "/list.json"), let v = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              var row = (v["playlists"] as? [[String: Any]])?.first else { return false }
        row["active"] = 0
        try insert("playlists", row)
        for table in ["collections", "collection_reviews", "collection_columns"] { for r in (v[table] as? [[String: Any]]) ?? [] { try insert(table, r, replace: true) } }
        if let p = v["plname"] as? String { try db.run("INSERT OR REPLACE INTO meta(key, value) VALUES(?,?)", ["plname:" + id, p]) }
        out.restored.append(dir)
        let colldoc = CoreCollections.docId(for: id)
        if try !exists(colldoc) { _ = try restoreDoc(colldoc, out) }
        return true
    }
}
