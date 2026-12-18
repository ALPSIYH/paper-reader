import Foundation
import ReaderSync

// 投影 → 业务表。本机改了一篇的其中一行，同一个 uid 的其余各行要跟着变（条文 7.5 第 4 条）；第一次开启时几行的值不同，归并后落一次（7.7 第 6 步）；
// 别的设备写来的（7.6）也从这里落一篇文献的状态、位置、归档、声音、章节标注、旗标与成员。笔记、对话、清单、偏好在 SyncLand。
//
// 规定：还有脏行没处理的、标为写不出去（held）的字段不写，那是用户刚改的。写入都在 `applying` 之内，不会又变成脏行。
extension CoreSync {
    struct Part: OptionSet {
        let rawValue: Int
        static let read = Part(rawValue: 1), spots = Part(rawValue: 2), archive = Part(rawValue: 4), voice = Part(rawValue: 8), sections = Part(rawValue: 16),
                   speech = Part(rawValue: 32), heard = Part(rawValue: 64), keys = Part(rawValue: 128), members = Part(rawValue: 256)
        static let all = Part(rawValue: 511)
    }

    /// 把一篇的投影写到它在本机的每一行。`merged`：照最新的合并结果写，写完把等着落库的记为已落下；否则照已落下的写。
    /// 回归档、状态或清单的成员有没有因此改变（预先合成的次序要跟着变）。在交易里调用
    @discardableResult
    func settle(_ uid: String, _ parts: Part, merged: Bool) throws -> Bool {
        let view = try SyncView(store, landed: !merged), state = try SyncMerge.docState(uid, in: view), rows = try rows(state.group)
        var skipped: Part = []
        let changed = try SyncTables.applying(db) {
            var queue = false
            for row in rows { if try settle(row, state, parts, &skipped) { queue = true } }
            if parts.contains(.keys) { try settleKeys(state, rows, &skipped) }
            if parts.contains(.members), try settleMembers(state, rows, view, &skipped) { queue = true }
            return queue
        }
        // 有一行没写成的不算落下，留着下次再落
        if merged { for i in try store.pending(owners: state.group) { if let p = part(of: i.record.key), p.isEmpty || (parts.contains(p) && skipped.isDisjoint(with: p)) { try store.land(i.record) } } }
        return changed
    }
    /// 这个登记项由哪一部分写回。空的：业务表里没有对应的值，或本机不显示，收下就算落下。
    /// nil：不在这里落。朗读语言与跳过实证会改变朗读稿，要连同新朗读稿一起换（7.6）；批注在文件里；清单、笔记、对话在 SyncLand
    private func part(of key: SyncKey) -> Part? {
        switch key.c {
        case "read": return .read
        case "pos": return key.f == "speech" ? .speech : .spots
        case "heard": return .heard
        case "flag", "rating": return .keys
        case "member": return .members
        case "doc":
            switch key.field {
            case "arch": return .archive
            case "sect", "sedit": return .sections
            case "voice": return DocsPy.same(key.f, voiceField) ? .voice : []
            case "info", "is": return []
            default: return nil
            }
        default: return nil
        }
    }

    private func settle(_ row: Row, _ s: SyncDocState, _ parts: Part, _ skipped: inout Part) throws -> Bool {
        let id = row.str("id") ?? ""
        // 用户刚改过、还没变成记录的不写
        func free(_ p: Part, _ c: String, _ a: String, _ b: String = "") throws -> Bool {
            guard parts.contains(p) else { return false }
            if try busy(c, a, b) { skipped.formUnion(p); return false }
            return true
        }
        // 写回用的正文：没有准备好的不等，跳过那一项
        func usable(_ p: Part) -> Body? {
            if let b = try? body(row) { return b }
            skipped.formUnion(p); return nil
        }
        var sets: [(String, Any?)] = [], queue = false
        func put(_ col: String, _ v: Any?) { if !CoreDocs.pyEq(row[col], v ?? NSNull()) { sets.append((col, v)) } }
        if try free(.read, "docs", id, "read") {
            let r = s.read
            put("read_state", r.shown); put("progress", Int(r.p))
            if r.r > 0, SyncTime.ms(row["progress_reset_at"]).map({ $0 / 1000 != r.r / 1000 }) ?? true { sets.append(("progress_reset_at", SyncTime.iso(r.r))) }
            // 整篇移除再恢复的，移除之前的重置时间已经不算（条文 5.4）；留在行里，编码时会当成刚标为未读
            else if r.r == 0, CoreDocs.nonEmpty(row, "progress_reset_at") != nil { sets.append(("progress_reset_at", nil)) }
            if sets.contains(where: { $0.0 == "read_state" }) { queue = true; if r.shown == "done" { put("queued", 0); put("queue_pos", nil) } }
        }
        if try free(.spots, "docs", id, "view") {
            let view = s.spot(.last)?.val["view"]?.string
            var pos: Int?, total: Int?, known = true
            if view == "pdf", let v = s.spot(.pdf)?.val { pos = v["page"]?.int.map(Int.init); total = v["total"]?.int.map(Int.init) }
            if view == "text", let v = s.spot(.text)?.val {
                if let b = usable(.spots) { pos = b.anchor.spot(v); total = v["draft"] == .str(b.draft) ? v["total"]?.int.map(Int.init) : b.blocks.count } else { known = false }
            }
            if known { put("last_view", view); put("last_pos", pos); put("last_total", total) }
        }
        if try free(.archive, "docs", id, "arch") {
            let on = try s.archived()
            if (CoreDocs.nonEmpty(row, "archived_at") != nil) != on {
                sets.append(("archived_at", on ? SyncTime.iso(SyncStamp(s.field("arch")?["cut"])?.t ?? SyncTime.now()) : nil)); queue = true
                if on { put("queued", 0); put("queue_pos", nil) }
            }
        }
        if try free(.voice, "docs", id, "voice"), let v = s.field(voiceField)?["voice"]?.string {
            if service.voices.contains(where: { DocsPy.same($0, v) }) { put("voice", "plus:" + v) } else { skipped.formUnion(.voice) }
        }
        if !sets.isEmpty { try db.run("UPDATE docs SET \(sets.map { $0.0 + "=?" }.joined(separator: ", ")), version=version+1 WHERE id=?", sets.map(\.1) + [id]) }

        if try free(.speech, "positions", id) {
            let old = try db.one("SELECT * FROM positions WHERE doc_id=?", [id])
            if let v = s.spot(.speech)?.val {
                // 正文读不到就换算不了序号，留着原来的
                if let b = usable(.speech), let at = b.anchor.spot(v), old?.int("b") != at {
                    let time = SyncTime.iso(s.speechTime(now: SyncTime.now()) ?? SyncTime.now())
                    try db.run("INSERT OR REPLACE INTO positions(doc_id, b, h, t, updated_at) VALUES(?,?,NULL,?,?)", [id, at, b.head(at), time])
                }
            } else if old != nil { try db.run("DELETE FROM positions WHERE doc_id=?", [id]) }
        }
        // 听过的范围平时与本机的取并集；整篇移除过的，移除之前听的已经作废（条文 5.7），照合并结果换掉
        let removed = SyncStamp(s.field("is")?["cut"]).map { $0.t > 0 } ?? false
        if !s.heard.isEmpty || removed, try free(.heard, "heard", id), let b = usable(.heard) {
            let want = s.heard.first(where: { DocsPy.same($0.draft, b.draft) })?.ranges, have = Self.ranges(try db.val("SELECT ranges FROM heard WHERE doc_id=?", [id]))
            let all = removed ? want ?? [] : SyncMerge.mergeRanges((want ?? []) + have)
            if all.isEmpty, !have.isEmpty { try db.run("DELETE FROM heard WHERE doc_id=?", [id]) }
            else if all != have { try db.run("INSERT OR REPLACE INTO heard(doc_id, ranges) VALUES(?,?)", [id, PJ.arr(all.map { .arr($0.map { .int(Int($0)) }) }).dumps(compact: true)]) }
        }
        // 这一版阅读稿没有标注的记录时不动：阅读稿改过之后，库里的还是照旧稿标的，另一端没有说过要清掉它
        if !s.fields("sect").isEmpty, try free(.sections, "meta", "sections:" + id), let b = usable(.sections), s.fields("sect").contains(where: { DocsPy.same($0, b.draft) }),
           try !s.group.contains(where: { try store.held(SyncKey("doc", $0, "sect." + b.draft)) || store.held(SyncKey("doc", $0, "sedit." + b.draft)) }) { try settleSections(id, s.field("sect." + b.draft), s.field("sedit." + b.draft)) }
        return queue
    }

    private func settleSections(_ id: String, _ sect: SyncObject?, _ edit: SyncObject?) throws {
        let old = try docs.sections(id)
        guard let sect else { if old != nil, edit == nil { try db.run("DELETE FROM meta WHERE key=?", ["sections:" + id]) }; return }
        func texts(_ k: String) -> [String] { sect[k]?.array?.compactMap(\.string) ?? [] }
        let edits = (edit?["e"]?.array ?? []).compactMap { e -> (String, String)? in e.array.flatMap { a in a.count == 2 ? a[0].string.flatMap { t in a[1].string.map { (t, $0) } } : nil } }
        if let old { let now = Self.sections(old, landed: sect); if now.sect.without(["at"]) == sect.without(["at"]), now.edit == edit { return } }
        let heads = texts("headings")
        var parts = texts("parts")
        let data: PJ
        if parts.isEmpty {
            // 旧的标注只有实证章节的清单，没有分部分
            data = .obj([("empirical", .arr(texts("empirical").map { .str($0) })), ("headings", .arr(heads.map { .str($0) })), ("by", .str(sect["by"]?.string ?? "")), ("at", .str(SyncTime.iso(sect["at"]?.int ?? 0)))])
        } else {
            for (i, h) in heads.enumerated() where i < parts.count { if let e = edits.first(where: { DocsPy.same($0.0, h) }) { parts[i] = e.1 } }
            data = CoreDocs.sectionsData(texts: heads, levels: sect["levels"]?.array?.compactMap { $0.int.map(Int.init) } ?? [], parts: parts, edited: edits.map { ($0.0, .str($0.1)) }, by: sect["by"]?.string ?? "")
        }
        try docs.setSections(id, data)
    }

    /// 旗标、等级的键有两种写法，界面看哪一种要看这一篇连没连到书库：连到书库的两种都写，书库直接生成的只用书库编号。
    /// 书库直接生成的一篇若另有 `doc:<编号>` 的一条（例如用文档编号调过接口），也照投影改或删，否则它停在旧值，各台不一致
    private func settleKeys(_ s: SyncDocState, _ rows: [Row], _ skipped: inout Part) throws {
        let papers = s.group.filter { SyncID.kind($0) == .paper }.map { "paper:" + Self.folder($0) }
        for (table, c, col, want) in [("flags", "flag", "color", s.flag as Any?), ("ratings", "rating", "level", s.rating as Any?)] {
            var keys = papers
            for r in rows {
                guard let id = r.str("id") else { continue }
                if try docs.paperOf(id) == nil || db.val("SELECT 1 FROM \(table) WHERE key=?", ["doc:" + id]) != nil { keys.append("doc:" + id) }
            }
            let at = SyncTime.iso(try s.group.compactMap { try store.landed(SyncKey(c, $0, "v"))?.t }.max() ?? 0)
            for k in keys {
                if try busy(table, k) { skipped.formUnion(.keys); continue }
                let have = try db.val("SELECT \(col) FROM \(table) WHERE key=?", [k])
                if CoreDocs.pyEq(have ?? NSNull(), want ?? NSNull()) { continue }
                if let want { try db.run("INSERT INTO \(table)(key, \(col), updated_at) VALUES(?,?,?) ON CONFLICT(key) DO UPDATE SET \(col)=excluded.\(col), updated_at=excluded.updated_at", [k, want, at]) }
                else { try db.run("DELETE FROM \(table) WHERE key=?", [k]) }
            }
        }
    }

    // ---------- 清单的成员 ----------
    private func settleMembers(_ s: SyncDocState, _ rows: [Row], _ view: SyncView, _ skipped: inout Part) throws -> Bool {
        let ids = rows.compactMap { $0.str("id") }, folders = s.group.filter { SyncID.kind($0) == .paper }.map { Self.folder($0) }
        let want = try s.lists()
        var have: [String] = [], changed = false
        func touched(_ table: String, _ l: String, _ k: String) throws -> Bool { if try busy(table, l, k) { skipped.formUnion(.members); return true }; return false }
        for (table, col, keys) in [("playlist_items", "doc_id", ids), ("collection_papers", "paper_id", folders)] {
            for k in keys {
                for r in try db.all("SELECT playlist_id FROM \(table) WHERE \(col)=?", [k]) {
                    guard let l = r.str("playlist_id") else { continue }
                    if try want.contains(where: { DocsPy.same($0, l) }) || touched(table, l, k) { have.append(l) }
                    else { try db.run("DELETE FROM \(table) WHERE playlist_id=? AND \(col)=?", [l, k]); changed = true }
                }
            }
        }
        for l in want where !have.contains(where: { DocsPy.same($0, l) }) {
            // 刚移出、还没变成记录的不加回去
            guard try db.val("SELECT 1 FROM playlists WHERE id=?", [l]) != nil, try !ids.contains(where: { try touched("playlist_items", l, $0) }), try !folders.contains(where: { try touched("collection_papers", l, $0) }) else { continue }
            let m = try SyncMerge.memberState(l, s.uid, in: view), added = SyncTime.iso(m?.added ?? SyncTime.now())
            if let id = ids.first {
                try db.run("INSERT INTO playlist_items(playlist_id, doc_id, pos, added_at) VALUES(?,?,?,?)", [l, id, Double(m?.p ?? 0) / Double(SyncOrder.unit), added]); changed = true
                try settleOrder(l)
            } else if let f = folders.first { try db.run("INSERT INTO collection_papers(playlist_id, paper_id, added_at) VALUES(?,?,?)", [l, f, added]) }
        }
        return changed
    }
    /// 一份清单里各篇的次序照投影写回
    func settleOrder(_ list: String) throws {
        if try busy("playlist_pos", list) { return }
        let view = try landed(), all = try SyncMerge.listState(list, in: view).members()
        let want = Dictionary(zip(all, SyncOrder.landing(all.map(\.p))).map { (Self.key($0.uid), $1) }, uniquingKeysWith: { a, _ in a })
        try SyncTables.applying(db) {
            for r in try db.all("SELECT i.doc_id, i.pos, s.uid FROM playlist_items i JOIN sync_docs s ON s.doc_id=i.doc_id WHERE i.playlist_id=?", [list]) {
                guard let u = r.str("uid"), let p = want[Self.key(view.alias.canon(u))], Self.pos(r["pos"]) != SyncOrder.encode(p) else { continue }
                try db.run("UPDATE playlist_items SET pos=? WHERE playlist_id=? AND doc_id=?", [p, list, r.str("doc_id")])
            }
        }
    }

    // ---------- PDF 批注的文件 ----------
    /// 一个 uid 的批注在两处都有文件，或文件该换地方了：两处都照投影写。只有一处而且就在该在的地方的，用户刚存的就是它，不重写。
    /// `force`：放回来的文献，不论有没有等着落的都照投影重写。
    /// 文件不受数据库交易保护：先写文件，写成了再记为已落下，中途退出的下次照做。要在 `docs.sync` 里、交易之外调用
    func settleFiles(_ uids: [String], force: Bool = false, progress: (ReceiveStep) throws -> Void = { _ in }) throws {
        for uid in uids {
            // 等着落的按整组找：别名晚到时，批注还记在组里另一个 uid 名下
            let group = try SyncView(store).alias.group(of: uid)
            let waiting = try store.pending(owners: group).filter { $0.record.key.c == "pdfnote" }
            let paths = try markFiles(uid), there = paths.filter(DocsPy.exists)
            guard let home = paths.first, force || there.count > 1 || !waiting.isEmpty || (there.count == 1 && !DocsPy.same(there[0], home)) else { continue }
            // 界面读的那几处：没有连到书库的行读自己的文件（这台机器上这一篇可能还没有连到书库，别处已经连上了），所以文件不在也要写
            var wanted = [home]
            let ids = try rows(group).compactMap { $0.str("id") }
            for id in ids where try docs.paperMapping(id) == nil { wanted.append(files.docAnnotationsFile(id)) }
            // 用户刚存、还没变成记录的批注：脏行记在本机登记的 uid（不归一，可能是组里另一个）或还没登记时的 doc:<编号> 名下
            let owners = group + ids.map { "doc:" + $0 }
            if try db.val("SELECT 1 FROM sync_dirty WHERE c='pdfnote' AND a IN (\(owners.map { _ in "?" }.joined(separator: ",")))", owners) != nil { continue }
            try prepare(marks: [uid])
            guard let now = try? marks(of: uid) else { continue }          // 有一处读不出来：不写，免得用另一处盖掉它
            let shown = try SyncMerge.docState(uid, in: SyncView(store)).pdfSpots.flatMap(\.shown)
            for f in now.files where f.stamp != nil || wanted.contains(where: { DocsPy.same(f.path, $0) }) {
                var out: [PJ] = []
                for m in f.marks {
                    guard let id = m.get("id").string, !id.isEmpty else { out.append(m); continue }
                    if let p = shown.first(where: { DocsPy.same($0.id, id) }) { out.append(try store.held(SyncKey("pdfnote", id, "note")) ? m : Self.withNote(m, p.shownText)) }
                    else if try store.get(SyncKey("pdfnote", id, "made")) == nil { out.append(m) }          // 没有记录的（例如太长写不出去的）只有这里有一份
                }
                for p in shown where !f.marks.contains(where: { $0.get("id").equals(p.id) }) {
                    out.append(now.byID[Self.key(p.id)].map { Self.withNote($0.mark, p.shownText) } ?? Self.mark(p))
                }
                if out.map({ $0.dumps() }) == f.marks.map({ $0.dumps() }) { continue }
                try progress(.file(f.path, written: false))
                try files.putMarks(f.path, out, expected: f.revision)
                try progress(.file(f.path, written: true))
            }
            try db.tx { for i in waiting { try store.land(i.record) } }
        }
    }
    private static func withNote(_ m: PJ, _ note: String) -> PJ {
        guard case .obj(var o) = m, !DocsPy.same(pdfMarkNote(m), note) else { return m }
        if let i = o.firstIndex(where: { DocsPy.same($0.0, "note") }) { o[i].1 = .str(note) } else { o.append(("note", .str(note))) }
        return .obj(o)
    }
    private static func mark(_ p: SyncPiece) -> PJ {
        let v = p.made?.val
        func real(_ j: SyncJSON) -> PJ { .float(Double(j.int ?? 0) / Double(SyncOrder.unit)) }
        let rects = (v?["rects"]?.array ?? []).compactMap { r -> PJ? in r.array.flatMap { $0.count == 4 ? .obj(zip(["x", "y", "w", "h"], $0).map { ($0, real($1)) }) : nil } }
        return .obj([("id", .str(p.id)), ("page", .int(Int(v?["page"]?.int ?? 1))), ("rects", .arr(rects)), ("color", .str(v?["color"]?.string ?? "#ffd54f")),
                     ("text", .str(v?["text"]?.string ?? "")), ("note", .str(p.shownText)), ("createdAt", .str(SyncTime.iso(v?["created"]?.int ?? 0)))])
    }
}
