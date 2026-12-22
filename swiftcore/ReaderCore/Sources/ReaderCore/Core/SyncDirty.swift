import Foundation
import ReaderSync

// 脏行 → 记录（条文 7.5）。触发器只记了哪一行的哪一组字段、什么时候改的；这里读出现在的值，与「已落下的」投影比，不同才写。
// 比的是已落下的而不是最新的合并结果：读入而还没落库的新值不是用户在本机改的，拿它比会把没改过的旧值当成改动写回去。
extension CoreSync {
    struct Dirty: Hashable {
        let c: String, a: String, b: String, t: Int64, base: String?
        // 同一行又改过的算另一条：时间变了，用新的再处理
        static func == (x: Dirty, y: Dirty) -> Bool { x.t == y.t && DocsPy.same(x.c, y.c) && DocsPy.same(x.a, y.a) && DocsPy.same(x.b, y.b) }
        func hash(into h: inout Hasher) { h.combine(t); for s in [c, a, b] { h.combine(CoreSync.key(s)) } }
    }
    static let batchRows = 500, batchDocs = 60

    /// 把现有的脏行都变成记录。回没能处理、留着等下一轮的行数与还没登记的文档：它们要的正文、PDF 或批注文件现在读不到。
    /// `flush`：节流中的播放位置、听过的范围先落库，触发器才记得到。后台线程平时几秒看一次脏行，不必每次都写。
    /// `check`：批与批之间看一次，抛错就停下（后台线程被叫停时）
    @discardableResult
    func processDirty(flush: Bool = true, check: () throws -> Void = {}) throws -> (rows: Int, docs: [String]) {
        work.lock(); defer { work.unlock() }
        // 暂停、移除、moved 时脏行留着，时间是改的时候；再开启时才变成记录，moved 的就记在新编号名下
        guard let st = try state(), st == .on || st == .enabling else { return (0, []) }
        if flush { docs.throttleFlush() }
        let waiting = try register(adopting: true)
        var tries: [Dirty: Int] = [:], wantBodies: Set<String> = [], wantMarks: [String] = [], why: [Dirty: Wait] = [:]
        // 上次等文件而放下的：文件没变、也没到重试的时候，这次不再试。正文在云端的一篇会一直等到用户打开它，不能每几秒就为它开一次交易
        let now = Date(), before = waitStamps()
        for (r, s) in stalled where now < s.at + Self.every.retry && before(s.why) == s.seen { tries[r] = 3 }
        let kept = Set(tries.keys)
        while true {
            try check()
            let all = try dirtyRows().filter { tries[$0, default: 0] < 3 }
            var batch: [Dirty] = [], involved: Set<String> = []
            for r in all {
                let d = try bodyDocs(r)
                if batch.count >= Self.batchRows || (!batch.isEmpty && involved.union(d).count > Self.batchDocs) { break }
                batch.append(r); involved.formUnion(d)
            }
            if batch.isEmpty { break }
            try prepare(bodies: involved.union(wantBodies))
            try prepare(marks: Array(Set(try batch.compactMap { r -> [UInt8]? in
                if r.c == "pdfnote" { return try resolveOwner(r.a).map(Self.key) }
                return r.c == "docs" && r.b == "id" ? try uid(r.a).map(Self.key) : nil
            })).map { String(decoding: $0, as: UTF8.self) } + wantMarks)
            wantBodies = []; wantMarks = []
            let pass = SyncPass(self)
            try docs.sync { try db.tx { try pass.run(batch) } }
            try docs.sync {
                try settleFiles(Array(pass.markUIDs.values))
                // 同一篇在本机的其余各行跟着换朗读语言与阅读范围
                if !pass.scopes.isEmpty { try applyScopes(Array(pass.scopes.values), Landing()) }
            }
            for (r, w) in pass.left {
                tries[r, default: 0] += 1
                why[r] = w
                switch w { case .body(let id): wantBodies.insert(id); case .marks(let u): wantMarks.append(u); case .unregistered: tries[r] = 3 }
            }
            if pass.listsChanged { try docs.sync { try docs.playlistsChanged(docs.playlistsSyncQueue()) } }
            forgetBodies(keep: involved)
        }
        var next: [Dirty: (why: Wait, seen: String, at: Date)] = [:]
        let after = waitStamps()
        for r in try dirtyRows() where tries[r, default: 0] >= 3 {
            if kept.contains(r), let s = stalled[r] { next[r] = s } else if let w = why[r] { next[r] = (w, after(w), now) }
        }
        stalled = next
        SyncReport.shared(app).waitingRows = next.count
        return (next.count, waiting)
    }
    /// 后台线程要不要处理脏行：有没放下的，或放下的那一行等的文件变了、到了重试的时候。只看文件的样子，不读内容
    func dirtyDue() -> Bool {
        work.lock(); defer { work.unlock() }
        let now = Date(), stamp = waitStamps()
        return ((try? dirtyRows(sorted: false)) ?? []).contains { r in stalled[r].map { now >= $0.at + Self.every.retry || stamp($0.why) != $0.seen } ?? true }
    }
    /// `waitStamp`，同一次里等同一样东西的只看一次：一篇在云端的正文，名下可能有很多行在等它
    private func waitStamps() -> (Wait) -> String {
        var seen: [String: String] = [:]
        return { w in
            let k = "\(w)"
            if let s = seen[k] { return s }
            let s = self.waitStamp(w)
            seen[k] = s
            return s
        }
    }
    /// 一行在等的文件现在的样子。变了就再试
    private func waitStamp(_ w: Wait) -> String {
        switch w {
        case .body(let id): return ((try? docs.get(id)) ?? nil).map { bodyPath($0) + "|" + (Self.stamp(bodyPath($0)) ?? "-") } ?? "gone"
        case .marks(let u): return ((try? markFiles(u)) ?? []).map { $0 + "|" + (Self.stamp($0) ?? (DocsPy.exists($0) ? "?" : "-")) }.joined(separator: "\n")
        // 还没登记的：登记了一篇就都再看一遍
        case .unregistered: return String(((try? db.val("SELECT COUNT(*) FROM sync_docs")) ?? nil) as? Int64 ?? 0)
        }
    }

    /// 在调用的一方的交易里处理现有的脏行（至多一批）。读入时每一批先做这一步，批与批之间用户的改动就有了记录；
    /// 要等正文、批注文件的留着，下一轮在锁外准备好再做
    func passDirty() throws -> SyncPass {
        let pass = SyncPass(self)
        try pass.run(Array(try dirtyRows().prefix(Self.batchRows)))
        return pass
    }

    // 先处理归档、移除与清单的删除：成员随之消失，就不会另写移出。标识的改动更在前面，后面各行才记在对的 uid 上
    private static let order = ["meta paperdoc", "meta colldoc", "docs gone", "docs new", "docs id", "docs adopt", "docs arch", "playlists gone", "playlists new", "playlists name", "playlists pos",
                                "meta plname", "docs draft", "docs read", "docs view", "docs voice", "docs lang", "docs mode", "meta sections", "playlist_items", "collection_papers", "playlist_pos",
                                "flags", "ratings", "positions", "heard", "notes new", "notes text", "notes at", "notes is", "ask_turns new", "ask_turns is", "pdfnote", "prefs", "usage"]
    private static let rank = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
    private static func rank(_ r: Dirty) -> Int {
        let sub = r.c == "meta" ? String(r.a.prefix { $0 != ":" }) : ["docs", "notes", "ask_turns", "playlists"].contains(r.c) ? r.b : ""
        return rank[sub.isEmpty ? r.c : r.c + " " + sub] ?? order.count
    }
    private func dirtyRows(sorted: Bool = true) throws -> [Dirty] {
        let all = try db.all("SELECT c,a,b,t,base FROM sync_dirty").map { r in
            Dirty(c: r.str("c") ?? "", a: r.str("a") ?? "", b: r.str("b") ?? "", t: r["t"] as? Int64 ?? 0, base: r.str("base"))
        }
        if !sorted { return all }
        // 一次加进清单的几篇时间可能一样，照它们在清单里的次序写，新次序才和库里的相同
        var place: [Dirty: Double] = [:]
        for r in all where r.c == "playlist_items" { place[r] = try db.val("SELECT pos FROM playlist_items WHERE playlist_id=? AND doc_id=?", [r.a, r.b]) as? Double ?? 0 }
        return all.sorted { x, y in
            let i = Self.rank(x), j = Self.rank(y)
            if i != j { return i < j }
            if x.c == "playlist_items", !DocsPy.same(x.a, y.a) { return DocsPy.less(x.a, y.a) }
            if let p = place[x], let q = place[y], p != q { return p < q }
            if x.t != y.t { return x.t < y.t }
            return (x.a + "\u{0}" + x.b).utf8.lexicographicallyPrecedes((y.a + "\u{0}" + y.b).utf8)
        }
    }
    // 这一行要用到哪几篇的正文。同一个 uid 的别的几行也在内：写回去时要换算成各自的序号
    func bodyDocs(_ r: Dirty) throws -> [String] {
        var id: String?
        switch r.c {
        case "docs": if ["new", "gone", "id", "adopt", "draft", "view"].contains(r.b) { id = r.a }
        case "positions", "heard": id = r.a
        case "notes", "ask_turns": id = try db.val("SELECT doc_id FROM \(r.c) WHERE id=?", [r.a]) as? String
        case "meta": if let i = r.a.firstIndex(of: ":"), !r.a.hasPrefix("plname:") { id = String(r.a[r.a.index(after: i)...]) }
        default: break
        }
        guard let id else { return [] }
        guard r.c != "notes", r.c != "ask_turns", let u = try uid(id) else { return [id] }
        return try rows(SyncView(store).alias.group(of: u)).compactMap { $0.str("id") } + [id]
    }
    /// 批注的脏行里记的是 uid，或当时还没登记的 `doc:<文档编号>`
    func resolveOwner(_ a: String) throws -> String? { a.hasPrefix("doc:") ? try uid(String(a.dropFirst(4))) : a }
}

/// 处理一批脏行。一批用一个，在一个交易里用完
final class SyncPass {
    typealias Dirty = CoreSync.Dirty
    let s: CoreSync
    private var made: SyncRecorder?, seen: SyncView?
    private(set) var left: [(row: Dirty, why: CoreSync.Wait)] = []
    /// 处理过的文献，各有哪几项要写回同一个 uid 的其余各行
    private var touched: [[UInt8]: CoreSync.Part] = [:], lists: [[UInt8]: String] = [:]
    /// 批注文件要跟着写的
    private(set) var markUIDs: [[UInt8]: String] = [:]
    private(set) var listsChanged = false
    /// 改了朗读语言或阅读范围的文献，同一 uid 的其余各行要经 scriptsApply 跟着换
    private(set) var scopes: [[UInt8]: String] = [:]
    /// 删掉又加回来、而同一篇另有别的行一直在的：它的朗读位置、成员是随旧行消失的，不是用户清掉、移出的，从别的行写回来
    private var rejoined: Set<[UInt8]> = []
    init(_ s: CoreSync) { self.s = s }
    private var db: CoreDB { s.db }

    private func r() throws -> SyncRecorder { if made == nil { made = try s.recorder() }; return made! }
    // 别名有变就重建；平时一批只读一次别名
    private func view() throws -> SyncView { if seen == nil { seen = try s.landed() }; return seen! }
    private func state(_ uid: String) throws -> SyncDocState { try SyncMerge.docState(uid, in: view()) }
    /// 合并结果，含收下而还没落下的
    private func merged(_ uid: String) throws -> SyncDocState { try SyncMerge.docState(uid, in: SyncView(s.store)) }
    private func touch(_ uid: String, _ p: CoreSync.Part) { touched[CoreSync.key(uid), default: []].formUnion(p) }
    private func write(_ key: SyncKey, _ v: SyncObject, _ d: Dirty) throws {
        var base: SyncStamp?
        if let b = d.base.flatMap({ PJ.parse($0) })?.array, b.count == 2, let t = b[0].pureInt, let who = b[1].string { base = SyncStamp(Int64(t), who) }
        try r().write(key, v, base: base, at: d.t)
    }

    func run(_ rows: [Dirty]) throws {
        var i = 0
        while i < rows.count {
            // 同一份清单的成员一起处理：一篇篇来，每篇都要读一遍整份清单
            var n = 1
            if rows[i].c == "playlist_items" { while i + n < rows.count, rows[i + n].c == rows[i].c, DocsPy.same(rows[i + n].a, rows[i].a) { n += 1 } }
            let group = Array(rows[i..<(i + n)]), before = (touched, lists, markUIDs)
            do {
                try db.tx {
                    if rows[i].c == "playlist_items" { try members(group) } else { try one(rows[i]) }
                    for d in group where !left.contains(where: { $0.row == d }) { try done(d) }
                }
            } catch let why as CoreSync.Wait {
                // 写到一半要等文件的，这一行写下的全部退回
                (touched, lists, markUIDs) = before
                made = nil; seen = nil
                left += group.map { ($0, why) }
            }
            i += n
        }
        for (u, part) in touched { if try s.settle(String(decoding: u, as: UTF8.self), part, merged: false) { listsChanged = true } }
        for l in lists.values { try s.settleOrder(l) }
    }
    private func done(_ d: Dirty) throws { try db.run("DELETE FROM sync_dirty WHERE c=? AND a=? AND b=? AND t=?", [d.c, d.a, d.b, d.t]) }

    private func one(_ d: Dirty) throws {
        switch d.c {
        case "meta": try meta(d)
        case "docs", "positions", "heard": try doc(d)
        case "playlists": try list(d)
        case "collection_papers": try members([d])
        case "playlist_pos": try order(d)
        case "flags": try key(d, "flag", "color")
        case "ratings": try key(d, "rating", "level")
        case "notes", "ask_turns": try piece(d)
        case "pdfnote": try mark(d)
        case "prefs": try pref(d)
        case "usage": try usage(d)
        case "inbox_events", "collections", "collection_reviews", "collection_columns", "feed_sources", "feed_items":
            try s.recordResearch(d.c, id: d.a, name: d.b, recorder: r(), at: d.t, seed: false)
        default: break
        }
    }

    // ---------- 文献 ----------
    private func doc(_ d: Dirty) throws {
        let row = try s.docs.get(d.a)
        guard let uid = try s.uid(d.a) else {
            if row != nil { throw CoreSync.Wait.unregistered }
            return                                  // 登记之前就又删掉了
        }
        guard let row else { if d.c == "docs", d.b == "gone" { try gone(d, uid) }; return }
        let now = try state(uid)
        switch d.c == "docs" ? d.b : d.c {
        case "gone":
            // 删掉之后又加了回来：先照移除写，「新增」那一行接着写恢复。这一篇另有别的行一直在的，没有移除过
            if try db.val("SELECT 1 FROM sync_dirty WHERE c='docs' AND a=? AND b='new'", [d.a]) != nil {
                if try s.rows(view().alias.group(of: uid)).allSatisfy({ DocsPy.same($0.str("id") ?? "", d.a) }) { try r().remove(uid, at: d.t) } else { rejoined.insert(CoreSync.key(d.a)) }
                touch(uid, .all)
            }
        case "new":
            if try s.store.get(SyncKey("doc", uid, "info")) == nil { try write(SyncKey("doc", uid, "info"), s.docInfo(row, uid), d) }
            try r().restore(uid, at: d.t)
            touch(uid, .all)
        case "id": try renamed(d, uid, row)
        case "adopt":
            // 首次开启时正文读不到的一篇，现在照首次开启的时间表补编要正文的几项。同一 uid 几行的值不同时有等着落的，与登记时补编的一样落一次
            try s.adopt(doc: d.a, r(), bodyOnly: true)
            seen = nil
            try s.settle(uid, .all, merged: true)
        case "read":
            try r().read(uid, state: row.str("read_state") ?? "unread", progress: Int64(row.int("progress") ?? 0), resetAt: SyncTime.ms(row["progress_reset_at"]), at: d.t)
            touch(uid, [.read, .spots])
        case "view":
            let want = try s.lastSpot(row)
            // 本机没有上次停的地方：投影里还有 `last` 才是刚清掉的，连同两种视图的位置一起清；`last` 已清空而视图位置还在的
            // （别处清 `last` 时还不知道这一个位置）落库时本来就不用，再写清空会在每次全量核对时多出记录
            if want.isEmpty, now.spot(.last) != nil { for k in [SyncSpotKind.last, .text, .pdf] where now.spot(k) != nil { try write(SyncKey("pos", uid, k.rawValue), .cleared, d) } }
            for w in want where try !sameSpot(now.spot(w.kind)?.val, w.val, row) { try write(SyncKey("pos", uid, w.kind.rawValue), w.val, d) }
            touch(uid, .spots)
        case "arch":
            let on = CoreDocs.nonEmpty(row, "archived_at") != nil
            if try now.archived() != on { try r().archive(uid, on, at: d.t) }
            touch(uid, [.archive, .members])
        case "voice":
            // 本机引擎的声音没有记录，也就不写回去：那会把用户刚选的换回以前选的云端声音
            guard let v = CoreSync.voice(row.str("voice")) else { break }
            if now.field(s.voiceField)?["voice"] != .str(v) { try write(SyncKey("doc", uid, s.voiceField), ["voice": .str(v)], d) }
            touch(uid, .voice)
        // 朗读语言与阅读范围可能只落到同一篇的一部分行（跳过实证而另一行没有章节标注，条文 7.6），这时已落下的还是旧值。
        // 行里的值与合并结果相同的是落库落下的，不再写
        case "lang":
            if let v = row.str("lang"), now.field("lang")?["v"] != .str(v), try merged(uid).field("lang")?["v"] != .str(v) { try write(SyncKey("doc", uid, "lang"), ["v": .str(v)], d) }
            scopes[CoreSync.key(uid)] = uid
        case "mode":
            // 没有章节标注的一行跟不了跳过实证，停在 all 是落不下，不是用户改回来
            let v = row.str("read_mode") ?? "all", stuck = v == "all" ? try s.docs.sections(d.a) == nil : false
            if !stuck, (now.field("mode")?["v"] ?? "all") != .str(v), try (merged(uid).field("mode")?["v"] ?? "all") != .str(v) { try write(SyncKey("doc", uid, "mode"), ["v": .str(v)], d) }
            scopes[CoreSync.key(uid)] = uid
        case "draft":
            // 内容变了是机器做的，不写记录，只更新这一版的指纹
            let b = try s.body(row)
            try db.run("UPDATE sync_docs SET draft=?, draft_stamp=? WHERE doc_id=?", [b.draft, b.stamp, d.a])
        case "positions":
            let p = try db.one("SELECT * FROM positions WHERE doc_id=?", [d.a]), old = now.spot(.speech)
            if let p, let v = try s.speechSpot(p, row) { if try !sameSpot(old?.val, v, row) { try write(SyncKey("pos", uid, "speech"), v, d) } }
            else if old != nil, !rejoined.contains(CoreSync.key(d.a)) { try write(SyncKey("pos", uid, "speech"), .cleared, d) }
            touch(uid, .speech)
        case "heard":
            let have = CoreSync.ranges(try db.val("SELECT ranges FROM heard WHERE doc_id=?", [d.a]))
            if have.isEmpty { break }               // 听过的范围只增不减，行没了不写
            let draft = try s.body(row).draft, old = now.heard.first { DocsPy.same($0.draft, draft) }?.ranges ?? []
            if SyncMerge.mergeRanges(old + have) != old { try write(SyncKey("heard", uid, "r." + draft), ["ranges": .arr(have.map { .arr($0.map { .int($0) }) })], d) }
            touch(uid, .heard)
        default: break
        }
    }
    // `q` 只是帮别台找位置的，位置没变就不因为它写。记录来自另一版阅读稿（同一篇的另一行、别的设备）时，先换算成这一行的序号再比
    private func sameSpot(_ a: SyncObject?, _ b: SyncObject, _ row: CoreDB.Row) throws -> Bool {
        guard let a else { return false }
        if a["draft"] != b["draft"] { return try s.body(row).anchor.spot(a).map { .int(Int64($0)) } == b["b"] }
        return ["view", "b", "page", "total"].allSatisfy { a[$0] == b[$0] }
    }

    private func gone(_ d: Dirty, _ uid: String) throws {
        try db.run("DELETE FROM sync_docs WHERE doc_id=?", [d.a])
        if try s.rows(view().alias.group(of: uid)).isEmpty { try r().remove(uid, at: d.t) }
        else { try s.chooseMain(uid); touch(uid, .all) }       // 这一篇在本机还有别的一行：没有移除
    }

    /// 文档换了编号。旗标、等级、批注的文件还记在旧编号下（开着同步时 `adoptLinked` 不搬它们，留给这里连改动的时间一起记成记录），不在这里接过来就跟丢了
    private func renamed(_ d: Dirty, _ uid: String, _ row: CoreDB.Row) throws {
        try s.chooseMain(uid)
        if let old = d.base {
            for (table, c, col) in [("flags", "flag", "color"), ("ratings", "rating", "level")] {
                let t = try db.val("SELECT t FROM sync_dirty WHERE c=? AND a=?", [table, "doc:" + old]) as? Int64, have = try db.val("SELECT \(col) FROM \(table) WHERE key=?", ["doc:" + old])
                if t == nil && have == nil { continue }
                if let t { try value(c, uid, SyncPass.mark(have, col), Dirty(c: table, a: "", b: "", t: t, base: nil)) }
                try SyncTables.applying(db) { try db.run("DELETE FROM \(table) WHERE key=?", ["doc:" + old]) }
                try db.run("DELETE FROM sync_dirty WHERE c=? AND a=?", [table, "doc:" + old])
            }
            let marks = try s.marks(of: uid), file = s.files.docAnnotationsFile(old), mine = made
            // 新编号的文件里还没有这几条，交易之后 `settleFiles` 才写进去。先记成没落下，免得文件里找不到当成用户删的
            made = SyncRecorder(s.store, device: try CoreSync.device(db), landsLater: true)
            defer { made = mine }
            for m in marks.files.first(where: { DocsPy.same($0.path, file) })?.marks ?? [] { if let id = m.get("id").string, !id.isEmpty { try mark(id, uid, marks, d) } }
            markUIDs[CoreSync.key(uid)] = uid
        }
        touch(uid, .all)
    }

    // ---------- meta 里的对应 ----------
    private func meta(_ d: Dirty) throws {
        let i = d.a.firstIndex(of: ":") ?? d.a.startIndex, name = d.a[..<i], id = String(d.a[d.a.index(after: i)...])
        switch name {
        case "plname": try listName(id, d)
        case "sections": try sections(id, d)
        default:
            // 文档与书库条目、说明页的对应变了。对应没了的不算：并进书库时会先删旧的、再另写新的，中间那一刻不是标识改变
            guard let old = try s.uid(id), let new = try s.mapped(id), !DocsPy.same(old, new), try s.exists(id) else { return }
            try write(SyncKey("alias", old, "to"), ["to": .str(new)], d)
            seen = nil
            try db.run("UPDATE sync_docs SET uid=?, kind=? WHERE doc_id=?", [new, SyncID.kind(new)?.rawValue ?? "", id])
            try s.chooseMain(old); try s.chooseMain(new)
            markUIDs[CoreSync.key(new)] = new
            touch(new, .all)
        }
    }
    private func sections(_ id: String, _ d: Dirty) throws {
        guard let row = try s.docs.get(id) else { return }
        guard let uid = try s.uid(id) else { throw CoreSync.Wait.unregistered }
        let draft = try s.body(row).draft, now = try state(uid), sect = now.field("sect." + draft), edit = now.field("sedit." + draft)
        func put(_ f: String, _ v: SyncObject) throws { try write(SyncKey("doc", uid, f + "." + draft), v, d) }
        if let v = try s.docs.sections(id) {
            let new = CoreSync.sections(v, landed: sect)
            // 手改一节时整份标注重新存，`at` 跟着变；标注本身没变就不写
            if sect?.without(["at"]) != new.sect.without(["at"]) { try put("sect", new.sect) }
            if let e = new.edit { if edit != e { try put("sedit", e) } } else if edit != nil { try put("sedit", .cleared) }
        } else {
            if sect != nil { try put("sect", .cleared) }
            if edit != nil { try put("sedit", .cleared) }
        }
        touch(uid, .sections)
    }

    // ---------- 旗标、等级 ----------
    private static func mark(_ v: Any?, _ col: String) -> SyncObject? { (v as? Int64).map { [(col, .int($0))] }.map(SyncObject.init) ?? (v as? String).map { SyncObject([(col, .str($0))]) } }
    private func key(_ d: Dirty, _ c: String, _ col: String) throws {
        var uid: String?
        if d.a.hasPrefix("paper:") { uid = SyncID.paper(String(d.a.dropFirst(6))) }
        else if d.a.hasPrefix("doc:") {
            let id = String(d.a.dropFirst(4))
            uid = try s.uid(id)
            if uid == nil, try s.exists(id) { throw CoreSync.Wait.unregistered }
            // 这一篇换了编号而那一行还没处理完（例如在等批注文件）：留给它接过去，改动的时间才不丢
            if uid == nil, try db.val("SELECT 1 FROM sync_dirty WHERE c='docs' AND b='id' AND base=?", [id]) != nil { throw CoreSync.Wait.unregistered }
        }
        guard let uid else { return }
        try value(c, uid, SyncPass.mark(try db.val("SELECT \(col) FROM \(d.c) WHERE key=?", [d.a]), col), d)
        touch(uid, .keys)
    }
    private func value(_ c: String, _ uid: String, _ want: SyncObject?, _ d: Dirty) throws {
        let now = try state(uid), old: SyncJSON? = c == "flag" ? now.flag.map { .str($0) } : now.rating.map { .int($0) }
        if want?.fields.first?.value != old { try write(SyncKey(c, uid, "v"), want ?? .cleared, d) }
    }

    // ---------- 清单 ----------
    private func list(_ d: Dirty) throws {
        let known = try !s.store.items(c: "list", k: d.a).isEmpty
        guard let row = try db.one("SELECT * FROM playlists WHERE id=?", [d.a]) else {
            if d.b == "gone", known, try SyncMerge.listState(d.a, in: view()).exists { try write(SyncKey("list", d.a, "is"), ["on": 0], d) }
            return
        }
        switch d.b {
        case "new":
            if try s.store.landed(SyncKey("list", d.a, "made")) == nil { try write(SyncKey("list", d.a, "made"), ["created": .int(SyncTime.ms(row["created_at"]) ?? d.t)], d) }
            try listName(d.a, d); try listPos(row, d)
        case "name": try listName(d.a, d)
        case "pos": try listPos(row, d)
        default: break
        }
    }
    private func listPos(_ row: CoreDB.Row, _ d: Dirty) throws {
        if let p = CoreSync.pos(row["pos"]), try SyncMerge.listState(d.a, in: view()).p != p { try write(SyncKey("list", d.a, "pos"), ["p": .int(p)], d) }
    }
    private func listName(_ id: String, _ d: Dirty) throws {
        guard let row = try db.one("SELECT * FROM playlists WHERE id=?", [id]) else { return }
        let v = try s.listName(row)
        if try SyncMerge.listState(id, in: view()).field("name") != v { try write(SyncKey("list", id, "name"), v, d) }
    }

    /// 同一份清单的几篇。一篇在不在清单里，看这个 uid 的任一行在不在 `playlist_items`、或它的书库编号在不在 `collection_papers`
    private func members(_ rows: [Dirty]) throws {
        let id = rows[0].a
        // 清单也不在了：它自己的删除已经写过，成员随之消失
        guard try db.val("SELECT 1 FROM playlists WHERE id=?", [id]) != nil else { return }
        // 移出又马上加回来的，成员没有变，次序变了；那是删一行再加一行，记次序的触发器看不到
        if rows[0].c == "playlist_items" { try order(rows.max { $0.t < $1.t }!) }
        let v = try view()
        func canon(_ u: String) -> [UInt8] { CoreSync.key(v.alias.canon(u)) }
        var here: [[UInt8]: (uid: String, added: Int64?, placed: Bool)] = [:]
        for r in try db.all("SELECT paper_id, added_at FROM collection_papers WHERE playlist_id=?", [id]) { let u = SyncID.paper(r.str("paper_id") ?? ""); here[canon(u)] = (u, SyncTime.ms(r["added_at"]), false) }
        for r in try db.all("SELECT s.uid, i.added_at FROM playlist_items i JOIN sync_docs s ON s.doc_id=i.doc_id WHERE i.playlist_id=? ORDER BY i.pos DESC", [id]) { let u = r.str("uid") ?? ""; here[canon(u)] = (u, SyncTime.ms(r["added_at"]), true) }
        let known = Set(try SyncMerge.listState(id, in: v).members().map { CoreSync.key($0.uid) })
        var seen: Set<[UInt8]> = [], run: [(uid: String, added: Int64, t: Int64)] = []
        // 一次加进来的几篇一起写，每篇各写一次要读很多遍整份清单
        func flush() throws {
            if let f = run.first { try r().addMembers(id, run.map(\.uid), added: f.added, at: run.map(\.t).max()!) }
            run = []
        }
        for d in rows {
            var u: String? = SyncID.paper(d.b)
            if d.c == "playlist_items" {
                u = try s.uid(d.b)
                if u == nil, try s.exists(d.b) { left.append((d, .unregistered)); continue }
            }
            guard let u, seen.insert(canon(u)).inserted else { continue }
            if let h = here[canon(u)] {
                if known.contains(canon(u)) { continue }
                let added = h.added ?? d.t
                // 只在 collection_papers 里的没有次序，不写 `member.pos`
                if h.placed { if run.first.map({ $0.added != added }) ?? false { try flush() }; run.append((h.uid, added, d.t)) }
                else { try write(.member(id, u, "in"), ["on": 1, "added": .int(added)], d) }
            } else if known.contains(canon(u)), !(d.c == "playlist_items" && rejoined.contains(CoreSync.key(d.b))) { try r().removeMember(id, u, at: d.t) }
            touch(u, [.members, .archive])
        }
        try flush()
        lists[CoreSync.key(id)] = id
    }

    /// 清单里的次序。与投影落下来的相同就不写：记录里有几篇数值相同时，落下来的已经是分开的。
    /// 库里有相同的数值时，在它们之间交换看不出变化，先照现在的先后重编成 1、2、3……。同一篇的几行算一个
    private func order(_ d: Dirty) throws {
        let v = try view(), all = try SyncMerge.listState(d.a, in: v).members()
        let now = Dictionary(zip(all, SyncOrder.landing(all.map(\.p))).map { (CoreSync.key($0.uid), (p: $0.p, shown: SyncOrder.encode($1))) }, uniquingKeysWith: { a, _ in a })
        var rows: [(key: [UInt8], uid: String, pos: Int64?)] = [], seen: Set<[UInt8]> = []
        for r in try db.all("SELECT i.pos, s.uid FROM playlist_items i JOIN sync_docs s ON s.doc_id=i.doc_id WHERE i.playlist_id=? ORDER BY i.pos, i.added_at, i.doc_id", [d.a]) {
            if let u = r.str("uid"), case let k = CoreSync.key(v.alias.canon(u)), seen.insert(k).inserted { rows.append((k, u, CoreSync.pos(r["pos"]))) }
        }
        if rows.allSatisfy({ r in now[r.key].map { $0.shown == r.pos } ?? true }) { return }
        if Set(rows.map(\.pos)).count != rows.count { for i in rows.indices { rows[i].pos = Int64(i + 1) * SyncOrder.unit } }
        for r in rows { if let p = r.pos, let old = now[r.key], old.p != p { try write(.member(d.a, r.uid, "pos"), ["p": .int(p)], d) } }
        lists[CoreSync.key(d.a)] = d.a
    }

    // ---------- 笔记、对话 ----------
    private func piece(_ d: Dirty) throws {
        let c = d.c == "notes" ? "note" : "ask", madeKey = SyncKey(c, d.a, "made")
        let row = try db.one("SELECT * FROM \(d.c) WHERE id=?", [d.a])
        if row?.str("role") == "assistant" { return }       // 回答跟着提问那一行走
        func shown(_ m: SyncObject?) throws -> SyncPiece? {
            guard let u = m?["doc"]?.string else { return nil }
            let s = try state(u)
            return (c == "note" ? s.notes : s.turns).first { DocsPy.same($0.id, d.a) }
        }
        guard let row else {
            // 行删掉了。从没写过记录的（加了马上又删的）什么都不写
            if try shown(s.store.landed(madeKey)?.val) != nil { try r().delete(c, d.a, at: d.t) }
            try forgetHeld(c, d.a)
            return
        }
        guard let id = row.str("doc_id"), let doc = try s.docs.get(id) else { return }
        guard let uid = try s.uid(id) else { throw CoreSync.Wait.unregistered }
        if try s.store.landed(madeKey) == nil { try write(madeKey, c == "note" ? s.noteMade(row, doc, uid) : s.askMade(row, doc, uid), d) }
        let made = try s.store.landed(madeKey)?.val, piece = try shown(made)
        if let gone = CoreDocs.nonEmpty(row, "deleted_at") {
            if piece != nil { try r().delete(c, d.a, del: SyncTime.ms(gone), at: d.t) }
            try forgetHeld(c, d.a)
            return
        }
        let revived = piece == nil && made != nil
        if revived { try write(SyncKey(c, d.a, "is"), ["on": 1], d) }
        guard c == "note", made != nil else { return }
        // 高亮的文字就是引文，只有机器对位会改，不写。恢复的也看一遍：删掉时去掉了写不出去的标记，这时要重新判断
        if d.b == "text" || revived, row.str("model") != "highlight", let t = row.str("text"), !DocsPy.same(try shown(made)?.shownText ?? "", t) { try write(SyncKey("note", d.a, "text"), ["text": .str(t)], d) }
        if d.b == "at", let at = try s.noteAt(row, doc, made: made), try s.store.landed(SyncKey("note", d.a, "at." + at.draft))?.val != at.val { try write(SyncKey("note", d.a, "at." + at.draft), at.val, d) }
    }

    // ---------- PDF 批注 ----------
    private func mark(_ d: Dirty) throws {
        guard let uid = try s.resolveOwner(d.a) else {
            if try s.exists(String(d.a.dropFirst(4))) { throw CoreSync.Wait.unregistered }
            return
        }
        try mark(d.b, uid, s.marks(of: uid), d)
        markUIDs[CoreSync.key(uid)] = uid
    }
    private func mark(_ id: String, _ uid: String, _ marks: CoreSync.Marks, _ d: Dirty) throws {
        let key = SyncKey("pdfnote", id, "made"), old = try s.store.landed(key)?.val
        let shown = try old.flatMap { $0["doc"]?.string }.flatMap { u in try state(u).pdfSpots.flatMap { $0.shown + $0.hidden }.first { DocsPy.same($0.id, id) } }
        guard let m = marks.byID[CoreSync.key(id)] else {
            // 换编号接过来、文件还没写的，文件里本来就没有，不是用户删的
            if shown != nil, let i = try s.store.item(key), !i.applied, i.landed == i.record { return }
            if shown != nil { try r().delete("pdfnote", id, at: d.t) }
            try forgetHeld("pdfnote", id)
            return
        }
        var new = CoreSync.pdfMark(m.mark, uid, updated: m.updated)
        // 建立时间与所属照第一次的
        if let old { new["created"] = old["created"]; new["doc"] = old["doc"] }
        if old == nil || ["page", "rects", "color", "text"].contains(where: { old![$0] != new[$0] }) { try write(key, new, d) }
        if old != nil, shown == nil { try write(SyncKey("pdfnote", id, "is"), ["on": 1], d) }
        let note = CoreSync.pdfMarkNote(m.mark)
        if !DocsPy.same(shown?.shownText ?? "", note) { try write(SyncKey("pdfnote", id, "note"), ["text": .str(note)], d) }
    }

    /// 本机删掉的条目，它写不出去的标记跟着去掉（条文 4.6）：留着会一直列在同步页上，所属的文献也一直不做全量核对
    private func forgetHeld(_ c: String, _ id: String) throws { try db.run("DELETE FROM sync_held WHERE c=? AND k=?", [c, id]) }

    // ---------- 偏好、用量 ----------
    private func pref(_ d: Dirty) throws {
        for (k, want) in s.prefs(d.a, try db.val("SELECT value FROM prefs WHERE key=?", [d.a])) {
            let key = SyncKey("pref", k, "v")
            if try SyncMerge.value(key, in: view())?["v"] != want { try write(key, want.map { ["v": $0] } ?? .cleared, d) }
        }
    }
    private func usage(_ d: Dirty) throws {
        guard let local = try db.val("SELECT amount FROM usage WHERE day=? AND kind=?", [d.a, d.b]) as? Int64 else { return }
        let n = SyncUsage.outgoing(local: local, base: try db.val("SELECT amount FROM sync_usage_base WHERE day=? AND kind=?", [d.a, d.b]) as? Int64 ?? 0)
        let key = SyncUsage.key(device: try CoreSync.device(db), day: d.a, kind: d.b)
        if n > 0, try s.store.landed(key)?.val["n"] != .int(n) { try write(key, ["n": .int(n)], d) }
    }
}
