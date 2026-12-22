import Foundation

// 集合（L1、L3、U2）：清单的推广。一个集合＝一张清单 ＋ 用法（list 清单｜topic 主题｜project 项目）＋ 圈定条件 ＋ 属性 ＋ 一页说明。
// 清单本身（名字、里面的文档、朗读顺序、预先合成）照旧走 playlists 的接口，这里只管多出来的几样；没有在这里登记过的清单就是 list 用法。
//   GET    collections                       全部集合：用法、条件、属性、有没有说明页、手工几篇、按条件几篇、合计
//   POST   collections                       {name, kind?, rule?, attrs?, note?, paper_ids?}
//   GET    collections/{id}                  这一个：上面各栏 ＋ note ＋ items（每篇带 via＝manual｜rule｜both）＋ others（不在书库里的文档）
//   PATCH  collections/{id}                  {name?, kind?, rule?, attrs?, note?}；给了哪样改哪样，rule、note 给 null 是清掉
//   DELETE collections/{id}                  连清单一起删
//   POST   collections/{id}/papers           {paper_ids: [...]}：按库 id 手工加入（不需要先打开成文档）
//   DELETE collections/{id}/papers/{pid}
//   GET    collections/{id}/export           整批引文（format=apa｜bibtex），U2
//   POST   paperlib/export                   {ids: [...], format}：多选的整批引文，U2
//   GET    paperlib/papers/{pid}/collections 这篇在哪些集合里
//   GET    collections/overview?q=           主题总览（L9）：各集合的分组、别名、说明的开头；q 搜名称、别名和说明正文
//   GET    collections/{id}/related          和这个集合里的文献相关、但不在里面的（L6）
//   GET    collections/{id}/table            对照表（L8）；format=csv 时回 {text}
//   GET    paperlib/papers/{pid}/cited-by    库里谁引了这篇、这篇引了库里的谁（L5）
//   GET    paperlib/papers/{pid}/related     相关文献（L6）
// 成员从三处来：清单里的文档（对得上书库的那些）、按库 id 手工加入的、圈定条件现在圈到的（L3：每次读的时候现算，书库新增符合的自动出现）。
// 圈定条件 rule＝{"q": 检索词?, "filters": 和 paperlib/papers 的 filters 同一套（type、years、tags、methods、projects、all、flags）}。
final class CoreCollections: @unchecked Sendable {
    static let kinds = ["list", "topic", "project"]
    static let noteMax = 600_000, attrsMax = 20_000, ruleMax = 4_000, addMax = 5_000
    let app: CoreApp, core: CoreDocs, pl: CorePlaylists, pd: PaperDocs
    var db: CoreDB { app.db }
    var lib: PaperLib { pd.lib }
    init(_ app: CoreApp) { self.app = app; core = CoreDocs.shared(app); pl = CorePlaylists.shared(app); pd = PaperDocs(app: app) }

    struct Meta { var kind = "list", rule: String?, attrs: String?, note: String?, noteAt: String? }
    func meta(_ id: String) throws -> Meta {
        guard let r = try db.all("SELECT kind, rule, attrs, note, note_updated_at FROM collections WHERE playlist_id=?", [id]).first else { return Meta() }
        return Meta(kind: r.str("kind") ?? "list", rule: r.str("rule"), attrs: r.str("attrs"), note: r.str("note"), noteAt: r.str("note_updated_at"))
    }
    func store(_ id: String, _ m: Meta) throws { try save(id, m) }       // 给综述的生成用（CollectionReview）
    private func save(_ id: String, _ m: Meta) throws {
        try db.run("INSERT INTO collections(playlist_id, kind, rule, attrs, note, note_updated_at, updated_at) VALUES(?,?,?,?,?,?,?) "
                   + "ON CONFLICT(playlist_id) DO UPDATE SET kind=excluded.kind, rule=excluded.rule, attrs=excluded.attrs, note=excluded.note, note_updated_at=excluded.note_updated_at, updated_at=excluded.updated_at",
                   [id, m.kind, m.rule as Any? ?? NSNull(), m.attrs as Any? ?? NSNull(), m.note as Any? ?? NSNull(), m.noteAt as Any? ?? NSNull(), CoreTime.nowISO()])
    }
    // 请求里给的几栏：检查之后并进 m。changed＝说明页有没有动
    private func apply(_ body: PJ, to m: inout Meta) throws {
        if let v = body["kind"] {
            guard case .str(let k) = v, Self.kinds.contains(k) else { throw ApiError(400, "kind 只能是 list、topic 或 project") }
            m.kind = k
        }
        if let v = body["rule"] {
            if v.isNull { m.rule = nil } else {
                guard case .obj = v else { throw ApiError(400, "rule 必须是对象或 null") }
                let q = v.get("q"), f = v.get("filters")
                if !q.isNull { guard case .str(let s) = q, DocsPy.len(s) <= 300 else { throw ApiError(400, "rule.q 必须是 300 字以内的文字") } }
                if !f.isNull { guard case .obj = f else { throw ApiError(400, "rule.filters 必须是对象") } }
                var qs = ""; if case .str(let s) = q { qs = DocsPy.strip(s) }
                var hasF = false; if case .obj(let o) = f { hasF = !o.isEmpty }
                guard !qs.isEmpty || hasF else { throw ApiError(400, "rule 至少要有检索词或一项筛选条件") }
                let text = PJ.obj([("q", .str(qs)), ("filters", f.isNull ? .obj([]) : f)]).dumps(compact: true)
                guard text.utf8.count <= Self.ruleMax else { throw ApiError(400, "rule 太长") }
                m.rule = text
            }
        }
        if let v = body["attrs"] {
            if v.isNull { m.attrs = nil } else {
                guard case .obj = v else { throw ApiError(400, "attrs 必须是对象或 null") }
                let text = v.dumps(compact: true)
                guard text.utf8.count <= Self.attrsMax else { throw ApiError(400, "attrs 太长") }
                m.attrs = text
            }
        }
        if let v = body["note"] {
            if v.isNull { m.note = nil; m.noteAt = nil } else {
                guard case .str(let s) = v, s.utf8.count <= Self.noteMax else { throw ApiError(400, "note 必须是文字（不超过 \(Self.noteMax) 字节）或 null") }
                if s != m.note { m.noteAt = CoreTime.nowISO() }
                m.note = s
            }
        }
    }
    private static func ids(in body: PJ, _ key: String) throws -> [String] {
        guard case .arr(let a) = body.get(key) else { throw ApiError(400, "\(key) 必须是库 id 的数组") }
        guard a.count <= addMax else { throw ApiError(400, "一次最多 \(addMax) 篇") }
        var out: [String] = [], seen = Set<String>()
        for v in a {
            guard case .str(let s) = v, PaperLib.idOK(s) else { throw ApiError(400, "\(key) 里有不是库 id 的东西") }
            if seen.insert(s).inserted { out.append(s) }
        }
        return out
    }

    // 圈定条件现在圈到的（按列表的默认次序）。条件坏了、书库不在：空
    func matched(_ rule: String?) -> [String] {
        guard let rule, let v = PLJSONParser.parse(rule), v.isDict, lib.available() else { return [] }
        var f = PLFilters()
        if let o = v["filters"].object { for k in o.keys where !k.hasPrefix("_") { f.raw.set(k, o.map[k] ?? .null) } }
        let q = v["q"].string ?? ""
        // A stored mode without values must never auto-enrol the entire library.
        if PLPy.isBlank(q) && !["tags","methods","type","years","projects","flags","book","role"]
            .contains(where: { !PaperLib.strList(f.raw.map[$0] ?? .null).isEmpty }) { return [] }
        guard let byBook = try? lib.applyBrowse(v["filters"], to: &f) else { return [] }
        let out = lib.list(q: q, filters: f, limit: 0, offset: 0, sort: byBook && q.isEmpty ? "chapter" : "", brief: true, snippets: false)
        return (out["items"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
    }
    // 手工的：清单里的文档对得上书库的（按清单里的次序）＋ 按库 id 加入的（按加入时间与书库编号）。others＝清单里不在书库的文档
    private func paperMap() throws -> [String: String] {
        var byDoc: [String: String] = [:]
        for x in try pd.map() where !x.linked { byDoc[x.docId] = x.paperId }
        return byDoc
    }
    func manual(_ id: String, using map: [String: String]? = nil) throws -> (papers: [String], docs: [String: String], others: [String]) {
        let byDoc = try map ?? paperMap()
        var papers: [String] = [], seen = Set<String>(), docs: [String: String] = [:], others: [String] = []
        for r in try db.all("SELECT doc_id FROM playlist_items WHERE playlist_id=? ORDER BY pos, doc_id", [id]) {
            guard let d = r.str("doc_id") else { continue }
            if let p = byDoc[d] { docs[p] = d; if seen.insert(p).inserted { papers.append(p) } } else { others.append(d) }
        }
        // 按加入时间、再按书库编号排，不按 rowid：两台设备插入的先后不同，同步落库之后次序仍要相同（条文 5.9）
        for r in try db.all("SELECT paper_id FROM collection_papers WHERE playlist_id=? ORDER BY added_at, paper_id", [id]) {
            if let p = r.str("paper_id"), seen.insert(p).inserted { papers.append(p) }
        }
        return (papers, docs, others)
    }
    // 成员：手工的在前，条件圈到而手工里没有的接在后面
    // 只算现在这个书库里有的（用户 2026-12-11 定）：换过书库、或书库里已经没有的那些篇不列也不计数，记录留着，换回原来的书库就又出现。
    // 书库不在（比如云盘没挂上）时不筛，免得整个主题看起来是空的。missing＝被筛掉的篇数
    func members(_ id: String, _ m: Meta, using map: [String: String]? = nil) throws -> (items: [(id: String, via: String)], docs: [String: String], others: [String], manual: Int, matched: Int, missing: Int) {
        var man = try manual(id, using: map)
        var missing = 0
        if lib.available() {
            let have = lib.index().byId
            let kept = man.papers.filter { have[$0] != nil }
            missing = man.papers.count - kept.count
            man.papers = kept
        }
        let hit = matched(m.rule), hitSet = Set(hit), manSet = Set(man.papers)
        var out: [(String, String)] = man.papers.map { ($0, hitSet.contains($0) ? "both" : "manual") }
        out += hit.filter { !manSet.contains($0) }.map { ($0, "rule") }
        return (out, man.docs, man.others, man.papers.count, hit.count, missing)
    }
    private static func parsed(_ s: String?) -> Any { s.flatMap { PJ.parse($0) }.map { $0.any } ?? NSNull() }
    func summary(_ row: CoreDocs.Row, _ m: Meta, counts: (manual: Int, matched: Int, total: Int, others: Int), missing: Int = 0) -> [String: Any] {
        var d: [String: Any] = ["id": row.str("id") ?? "", "name": row.str("name") ?? "", "kind": m.kind, "rule": Self.parsed(m.rule), "attrs": Self.parsed(m.attrs),
         "has_note": !(m.note ?? "").isEmpty, "note_updated_at": m.noteAt as Any? ?? NSNull(),
         "manual": counts.manual, "matched": counts.matched, "total": counts.total, "others": counts.others, "not_in_library": missing,
         "created_at": row.str("created_at") ?? "", "updated_at": row.str("updated_at") ?? ""]
        if m.kind == "project" { d["status_label"] = Self.statusLabel(Self.project(m.attrs).status) }     // 左栏项目名下面显示的状态
        return d
    }
    func row(_ id: String) throws -> CoreDocs.Row {
        guard let r = try db.all("SELECT id, name, created_at, updated_at FROM playlists WHERE id=?", [id]).first else { throw ApiError(404, "未找到该主题、项目或清单") }
        return r
    }
    func list() throws -> [[String: Any]] {
        let map = try paperMap()
        return try db.all("SELECT id, name, created_at, updated_at FROM playlists ORDER BY pos IS NULL, pos, created_at, rowid").map { r in
            let id = r.str("id") ?? "", m = try meta(id), mem = try members(id, m, using: map)
            return summary(r, m, counts: (mem.manual, mem.matched, mem.items.count, mem.others.count), missing: mem.missing)
        }
    }
    // One consistent list of direct memberships. Do not count linked topics
    // as project members or silently report an unavailable library as empty.
    func deskMembers() throws -> [[String: Any]] {
        let groups = try db.all("""
            SELECT p.id, p.name FROM playlists p JOIN collections c ON p.id=c.playlist_id
            WHERE c.kind IN ('topic','project') ORDER BY p.id
            """)
        guard !groups.isEmpty else { return [] }
        guard lib.available() else { throw ApiError(503, "书库暂不可用，无法读取文献分类。") }
        let map = try paperMap()
        return try groups.map { row in
            let id = row.str("id") ?? "", m = try meta(id)
            let ids = try members(id, m, using: map).items.map(\.id)
            return ["id": id, "name": row.str("name") ?? "", "kind": m.kind, "paperIDs": ids]
        }
    }
    // 只在用户打开项目时检查新入库的候选。移除、改名等操作也会返回详情，
    // 这些操作不应顺便把未处理的候选加入项目。
    func openDetail(_ id: String) throws -> [String: Any] {
        if try meta(id).kind == "project", try FeedsCore(app).resolvePending(project: id, collections: self) > 0 {
            try core.playlistsChanged(false)
        }
        return try detail(id)
    }
    func detail(_ id: String) throws -> [String: Any] {
        let r = try row(id), m = try meta(id), mem = try members(id, m)
        var out = summary(r, m, counts: (mem.manual, mem.matched, mem.items.count, mem.others.count), missing: mem.missing)
        let byId = lib.available() ? lib.index().byId : [:]
        out["note"] = m.note ?? ""
        out["items"] = mem.items.map { x -> [String: Any] in
            var it: [String: Any] = byId[x.id].map { PaperLib.item($0, snippet: nil) } ?? ["id": x.id, "title": x.id, "missing": true]
            it["via"] = x.via
            it["doc_id"] = mem.docs[x.id] as Any? ?? NSNull()
            return it
        }
        out["others"] = mem.others
        // 互链（L9）：说明里的 [[名称]] 认成另一个集合（名称或别名）或某篇文献（库 id）；按共有文献列出相关的集合；谁的说明链到了这里
        let all = try infos()
        out["links"] = Self.linkTexts(m.note ?? "").map { resolve($0, all, byId) }
        let mine = Set(mem.items.map { $0.id })
        var related: [[String: Any]] = [], back: [[String: Any]] = []
        for o in all where o.id != id {
            let shared = mine.isEmpty ? 0 : Set(try members(o.id, o.meta).items.map { $0.id }).intersection(mine).count
            if shared > 0 { related.append(["id": o.id, "name": o.name, "kind": o.meta.kind, "shared": shared]) }
            if Self.linkTexts(o.meta.note ?? "").contains(where: { (resolve($0, all, byId)["id"] as? String) == id }) { back.append(["id": o.id, "name": o.name, "kind": o.meta.kind]) }
        }
        out["related"] = related.sorted { ($0["shared"] as? Int ?? 0) != ($1["shared"] as? Int ?? 0) ? ($0["shared"] as? Int ?? 0) > ($1["shared"] as? Int ?? 0) : PLPy.less($0["name"] as? String ?? "", $1["name"] as? String ?? "") }
        out["backlinks"] = back
        // 项目（U1）：项目带状态、期刊、挂的主题、记录；主题带挂了它的项目
        out["project"] = m.kind == "project" ? try projectView(m, all) : NSNull() as Any
        let holding = projects(holding: id, all)
        out["projects"] = holding
        // 主题页与项目页（2026-12-15）：有综述时把说明分成综述正文、出处、我写的三段；三处关联合成一张表
        if try hasReview(id) {
            let p = Self.noteParts(m.note ?? "")
            out["note_parts"] = ["review": p.review, "sources": p.sources, "own": p.own]
        } else { out["note_parts"] = NSNull() }
        out["relations"] = relations(of: id, kind: m.kind, all: all, holding: holding, topics: m.kind == "project" ? Self.project(m.attrs).topics : [],
                                     related: related, back: back, links: out["links"] as? [[String: Any]] ?? [])
        return out
    }
    struct Info { let id: String, name: String, meta: Meta, aliases: [String], group: String }
    func infos() throws -> [Info] {
        try db.all("SELECT id, name FROM playlists ORDER BY pos IS NULL, pos, created_at, rowid").map { r in
            let id = r.str("id") ?? "", m = try meta(id)
            let attrs = m.attrs.flatMap { PJ.parse($0) } ?? .null
            var aliases: [String] = []
            if case .arr(let a) = attrs.get("aliases") { aliases = a.compactMap { $0.string }.map { DocsPy.strip($0) }.filter { !$0.isEmpty } }
            return Info(id: id, name: r.str("name") ?? "", meta: m, aliases: aliases, group: DocsPy.strip(attrs.get("group").string ?? ""))
        }
    }
    // ---------- 说明拆成几段、关联合成一张表（主题页与项目页，2026-12-15） ----------
    static let keptHeading = "## 保留的手写内容", sourcesHeading = "## 出处"       // 与 CollectionReview 写进说明的两个标题行相同
    func hasReview(_ id: String) throws -> Bool { try !db.all("SELECT 1 FROM collection_reviews WHERE playlist_id=? LIMIT 1", [id]).isEmpty }
    private static func isLine(_ line: Substring, _ heading: String) -> Bool {
        var l = line; while let c = l.last, c == " " || c == "\t" || c == "\r" { l = l.dropLast() }
        return l == heading
    }
    private static func trimEnd(_ t: String) -> String { var t = Substring(t); while let c = t.last, c.isNewline || c == " " || c == "\t" { t = t.dropLast() }; return String(t) }
    private static func trimStart(_ t: String) -> String { var t = Substring(t); while let c = t.first, c.isNewline { t = t.dropFirst() }; return String(t) }
    // 第一处独占一行的标题：之前的原文、之后的原文。没有这一行：nil
    private static func cut(_ note: String, at heading: String) -> (before: String, after: String)? {
        var before: [Substring] = []
        let lines = note.split(separator: "\n", omittingEmptySubsequences: false)
        for (i, l) in lines.enumerated() {
            if isLine(l, heading) { return (before.joined(separator: "\n"), lines[(i + 1)...].joined(separator: "\n")) }
            before.append(l)
        }
        return nil
    }
    // head＝「保留的手写内容」标题行之前的原文（只去掉末尾的空白）；review、sources 是 head 再按「出处」标题行分的两段；own＝手写的
    static func noteParts(_ note: String) -> (head: String, review: String, sources: String, own: String) {
        let two = cut(note, at: keptHeading)
        let head = trimEnd(two?.before ?? note), own = trimEnd(trimStart(two?.after ?? ""))
        if let r = cut(head, at: sourcesHeading) { return (head, trimEnd(r.before), trimEnd(trimStart(r.after)), own) }
        return (head, head, "", own)
    }
    static func ownNote(_ note: String, _ raw: String, hasReview: Bool) -> String {
        guard hasReview else { return raw }
        let head = noteParts(note).head, own = trimEnd(trimStart(raw))
        if own.isEmpty { return head }
        return (head.isEmpty ? "" : head + "\n\n") + keptHeading + "\n\n" + own
    }
    // 关联：挂了这个主题的项目、这个项目挂的主题、说明链到这里的、有共有文献的，每个名称一行。清单不算。
    // 本页说明链出去的只用来写「互相链接」，不单独成行（原来的三处列表里也没有这一类）
    func relations(of id: String, kind: String, all: [Info], holding: [[String: Any]], topics: [String], related: [[String: Any]], back: [[String: Any]], links: [[String: Any]]) -> [[String: Any]] {
        struct R { var holds = false, topic = false, linkedIn = false, shared = 0 }
        var rows: [String: R] = [:], order: [String] = []
        func touch(_ x: String, _ f: (inout R) -> Void) {
            guard x != id, let o = all.first(where: { $0.id == x }), o.meta.kind != "list" else { return }
            if rows[x] == nil { rows[x] = R(); order.append(x) }
            f(&rows[x]!)
        }
        for h in holding { if let x = h["id"] as? String { touch(x) { $0.holds = true } } }
        if kind == "project" { for t in topics { touch(t) { $0.topic = true } } }
        for b in back { if let x = b["id"] as? String { touch(x) { $0.linkedIn = true } } }
        for r in related { if let x = r["id"] as? String, let n = r["shared"] as? Int, n > 0 { touch(x) { $0.shared = n } } }
        let out = Set(links.compactMap { ($0["type"] as? String) == "collection" ? $0["id"] as? String : nil })
        let made: [(rank: Int, shared: Int, name: String, row: [String: Any])] = order.compactMap { x in
            guard let r = rows[x], let o = all.first(where: { $0.id == x }) else { return nil }
            var roles: [String] = [], words: [String] = []
            if r.holds { roles.append("project"); words.append("所属项目") }
            if r.topic { roles.append("topic"); words.append("关联主题") }
            if r.linkedIn { roles.append("linked_from"); words.append(out.contains(x) ? "说明中互相链接" : "其说明链接至此") }
            if out.contains(x) { roles.append("links_to") }
            if r.shared > 0 { roles.append("shared") }
            if words.isEmpty { words.append("共有文献") }
            var row: [String: Any] = ["id": x, "name": o.name, "kind": o.meta.kind, "roles": roles, "relation": words.joined(separator: " · "), "shared": r.shared]
            if o.meta.kind == "project" { row["status_label"] = Self.statusLabel(Self.project(o.meta.attrs).status) }
            return (r.holds ? 0 : r.topic ? 1 : 2, r.shared, o.name, row)
        }
        return made.sorted { $0.rank != $1.rank ? $0.rank < $1.rank : $0.shared != $1.shared ? $0.shared > $1.shared : PLPy.less($0.name, $1.name) }.map { $0.row }
    }
    private static let linkRe = PLRe("\\[\\[([^\\[\\]\\n]{1,160})\\]\\]")
    static func linkTexts(_ note: String) -> [String] {
        var out: [String] = [], seen = Set<String>()
        let ns = note as NSString
        for r in linkRe.re.matches(in: note, range: NSRange(location: 0, length: ns.length)) {
            let t = PLPy.strip(ns.substring(with: r.range(at: 1)))
            if !t.isEmpty, seen.insert(t).inserted { out.append(t) }
        }
        return out
    }
    private func resolve(_ text: String, _ all: [Info], _ byId: [String: PLPaper]) -> [String: Any] {
        let key = PLPy.lower(text)
        if let c = all.first(where: { PLPy.lower($0.name) == key }) ?? all.first(where: { $0.aliases.contains { PLPy.lower($0) == key } }) {
            return ["text": text, "type": "collection", "id": c.id, "name": c.name, "kind": c.meta.kind]
        }
        if let p = byId[text] { return ["text": text, "type": "paper", "id": p.id, "name": p.title] }
        return ["text": text, "type": "missing"]
    }
    // 主题总览（L9）。q 搜名称、别名、说明正文（不分大小写，简繁互通）；说明里命中时带一小段上下文
    func overview(_ rawQ: String) throws -> [[String: Any]] {
        let q = ZhFold.fold(PLPy.lower(PLPy.strip(rawQ)))
        var out: [[String: Any]] = []
        for o in try infos() {
            let note = o.meta.note ?? ""
            var snippet: Any = NSNull()
            if !q.isEmpty {
                let inName = ([o.name] + o.aliases).contains { PLPy.contains(ZhFold.fold(PLPy.lower($0)), q) }
                let folded = Array(ZhFold.fold(PLPy.lower(note))), chars = Array(note), needle = Array(q)
                var at: Int?
                if folded.count == chars.count, needle.count <= folded.count {
                    for i in 0...(folded.count - needle.count) where Array(folded[i..<(i + needle.count)]) == needle { at = i; break }
                }
                if !inName && at == nil { continue }
                if let at { snippet = String(chars[max(0, at - 40)..<min(chars.count, at + needle.count + 80)]).replacingOccurrences(of: "\n", with: " ") }
            }
            let mem = try members(o.id, o.meta)
            var row = summary(try row(o.id), o.meta, counts: (mem.manual, mem.matched, mem.items.count, mem.others.count), missing: mem.missing)
            row["aliases"] = o.aliases; row["group"] = o.group; row["snippet"] = snippet
            row["excerpt"] = DocsPy.prefix(DocsPy.strip(note).replacingOccurrences(of: "\n", with: " "), 160)
            out.append(row)
        }
        return out
    }
    func create(_ body: PJ) throws -> [String: Any] {
        var m = Meta()
        try apply(body, to: &m)
        let add = body["paper_ids"] == nil ? [] : try Self.ids(in: body, "paper_ids")
        let made = try pl.create(.obj([("name", body.get("name"))]))
        guard let id = (made["playlist"] as? [String: Any])?["id"] as? String else { throw ApiError(500, "创建失败") }
        if try db.tx({ try save(id, m); return try insert(id, add) }) { try core.playlistsChanged(false) }
        return try detail(id)
    }
    func patch(_ id: String, _ body: PJ) throws -> [String: Any] {
        _ = try row(id)
        var m = try meta(id)
        try apply(body, to: &m)
        // own_note：只改「我写的说明」。有综述时综述与出处原样留着（一个字符都不动，「生成后有没有手改」才判得准），手写的接在文末那一节；没有综述时整份说明就是手写的
        if let v = body["own_note"] {
            guard body["note"] == nil else { throw ApiError(400, "note 与 own_note 只能给一个") }
            guard case .str(let raw) = v else { throw ApiError(400, "own_note 必须是文字") }
            let text = Self.ownNote(m.note ?? "", raw, hasReview: try hasReview(id))
            guard text.utf8.count <= Self.noteMax else { throw ApiError(400, "说明太长（不超过 \(Self.noteMax) 字节）") }
            if text != (m.note ?? "") { m.noteAt = CoreTime.nowISO() }
            m.note = text.isEmpty ? nil : text
            if m.note == nil { m.noteAt = nil }
        }
        if body["name"] != nil { _ = try pl.rename(id, .obj([("name", body.get("name"))])) }
        try save(id, m)
        return try detail(id)
    }
    // 回有没有取消归档：手工加入主题与加进清单相同，这一篇归档过的拿回来（条文 7.9 第 6 项）
    private func insert(_ id: String, _ papers: [String]) throws -> Bool {
        try insertPapers(id, papers).unarchived
    }
    func insertPapers(_ id: String, _ papers: [String]) throws -> (added: Int, unarchived: Bool) {
        let now = CoreTime.nowISO()
        var added: [String] = []
        for p in papers where try db.run("INSERT OR IGNORE INTO collection_papers(playlist_id, paper_id, added_at) VALUES(?,?,?)", [id, p, now]) > 0 { added.append(p) }
        return (added.count, added.isEmpty ? false : try core.unarchive(core.samePaper(papers: added)))
    }
    func add(_ id: String, _ body: PJ) throws -> [String: Any] {
        _ = try row(id)
        let want = try Self.ids(in: body, "paper_ids")
        let known = lib.available() ? lib.index().byId : [:]
        let unknown = want.filter { known[$0] == nil }
        let had = Set(try manual(id).papers)
        let fresh = want.filter { known[$0] != nil && !had.contains($0) }
        if try db.tx({ try insert(id, fresh) }) { try core.playlistsChanged(false) }
        var out = try detail(id)
        out["added"] = fresh; out["unknown"] = unknown
        return out
    }
    func remove(_ id: String, _ paper: String) throws -> [String: Any] {
        _ = try row(id)
        // 手工加入的拿掉；它要是作为文档在清单里，也从清单里拿掉，连到书库的那一行也算（条文 3.2）。条件圈到的拿不掉（改条件）
        let doc = try core.samePaper(papers: [paper]).docs.first { try db.val("SELECT 1 FROM playlist_items WHERE playlist_id=? AND doc_id=?", [id, $0]) != nil }
        try db.run("DELETE FROM collection_papers WHERE playlist_id=? AND paper_id=?", [id, paper])
        if let doc { _ = try pl.removeItem(id, doc) }
        var out = try detail(id)
        out["still_matched"] = (out["items"] as? [[String: Any]] ?? []).contains { $0["id"] as? String == paper }
        return out
    }
    // 整批引文（U2）。读不出的那几篇列在 failed 里，其余照出
    func export(_ ids: [String], format raw: String) throws -> [String: Any] {
        let format = PLPy.lower(raw.isEmpty ? "apa" : raw)
        guard format == "apa" || format == "bibtex" else { throw ApiError(400, "格式只能是 apa 或 bibtex") }
        var parts: [String] = [], failed: [String] = []
        for id in ids {
            if let t = (try? PaperLibExport.export(id, format: format, lib: lib))?["text"] as? String, !PLPy.isBlank(t) { parts.append(PLPy.strip(t)) } else { failed.append(id) }
        }
        // APA 的参考文献表按字母排；BibTeX 照给的次序
        if format == "apa" { parts.sort { $0.localizedStandardCompare($1) == .orderedAscending } }
        return ["format": format, "count": parts.count, "failed": failed, "text": parts.joined(separator: format == "apa" ? "\n\n" : "\n\n") + (parts.isEmpty ? "" : "\n")]
    }
    func collections(of paper: String) throws -> [[String: Any]] {
        try db.all("SELECT id, name FROM playlists ORDER BY pos IS NULL, pos, created_at, rowid").compactMap { r in
            let id = r.str("id") ?? "", m = try meta(id)
            guard let hit = try members(id, m).items.first(where: { $0.id == paper }) else { return nil }
            return ["id": id, "name": r.str("name") ?? "", "kind": m.kind, "via": hit.via]
        }
    }
}

public extension CoreRoutes {
    static func registerCollections(_ b: LocalBackend, _ app: CoreApp) {
        let core = CoreDocs.shared(app)
        let col = CoreCollections(app)
        @Sendable func pid(_ args: [String: String]) throws -> String {
            let id = args["id"] ?? ""
            guard CorePlaylists.rePlaylistID.match(id) != nil else { throw ApiError(404, "没有这个端点") }
            return id
        }
        @Sendable func json(_ o: Any) -> BackendResponse {
            var r = BackendResponse.json(200, o)
            r.headers["cache-control"] = "no-store"
            return r
        }
        b.register("GET", "collections") { _, _ in try core.sync { json(["collections": try col.list()]) } }
        b.register("GET", "collections/desk-members") { _, _ in
            try core.sync { json(["groups": try col.deskMembers()]) }
        }
        b.register("POST", "collections") { req, _ in
            let body = try req.docsJSON()
            return try core.sync { json(["collection": try col.create(body)]) }
        }
        b.register("GET", "collections/overview") { req, _ in
            let q = req.query["q"] ?? ""
            return try core.sync { json(["query": q, "collections": try col.overview(q)]) }
        }
        b.register("GET", "collections/{id}") { _, args in
            let id = try pid(args)
            return try core.sync { json(["collection": try col.openDetail(id)]) }
        }
        b.register("PATCH", "collections/{id}") { req, args in
            let id = try pid(args), body = try req.docsJSON()
            return try core.sync { json(["collection": try col.patch(id, body)]) }
        }
        b.register("DELETE", "collections/{id}") { _, args in
            let id = try pid(args)
            return try core.sync { _ = try col.row(id); return json(try CorePlaylists.shared(app).delete(id)) }
        }
        b.register("POST", "collections/{id}/papers") { req, args in
            let id = try pid(args), body = try req.docsJSON()
            return try core.sync { json(["collection": try col.add(id, body)]) }
        }
        b.register("DELETE", "collections/{id}/papers/{pid}") { _, args in
            let id = try pid(args)
            guard let p = args["pid"], PaperLib.idOK(p) else { throw ApiError(404, "没有这个端点") }
            return try core.sync { json(["collection": try col.remove(id, p)]) }
        }
        b.register("GET", "collections/{id}/export") { req, args in
            let id = try pid(args), f = req.query["format"] ?? ""
            return try core.sync {
                let ids = try col.members(id, try col.meta({ _ = try col.row(id); return id }())).items.map { $0.id }
                return json(try col.export(ids, format: f))
            }
        }
        @Sendable func limit(_ req: BackendRequest) -> Int { min(100, max(1, Int(req.query["limit"] ?? "") ?? 20)) }
        @Sendable func memberIds(_ id: String) throws -> [String] { _ = try col.row(id); return try col.members(id, try col.meta(id)).items.map { $0.id } }
        b.register("GET", "collections/{id}/related") { req, args in
            let id = try pid(args), n = limit(req)
            return try core.sync { json(["items": col.lib.related(try memberIds(id), limit: n)]) }
        }
        b.register("GET", "collections/{id}/table") { req, args in
            let id = try pid(args), f = req.query["format"] ?? ""
            guard f.isEmpty || f == "csv" else { throw ApiError(400, "format 只能是 csv") }
            return try core.sync {
                let rows = col.lib.compare(try memberIds(id))
                let custom = try CollectionReview(app).columnsView(id)
                let out: [String: Any] = f == "csv" ? ["count": rows.count as Int, "text": PaperLib.compareCSV(rows, custom: custom)] : ["rows": rows, "columns": custom]
                return json(out)
            }
        }
        b.register("GET", "paperlib/papers/{pid}/cited-by") { _, args in
            guard let p = args["pid"], PaperLib.idOK(p) else { throw ApiError(404, "没有这个端点") }
            _ = try col.lib.paperDir(p)
            return json(col.lib.citedBy(p))
        }
        b.register("GET", "paperlib/papers/{pid}/related") { req, args in
            guard let p = args["pid"], PaperLib.idOK(p) else { throw ApiError(404, "没有这个端点") }
            _ = try col.lib.paperDir(p)
            return json(["paper_id": p, "items": col.lib.related([p], limit: limit(req))])
        }
        b.register("POST", "paperlib/export") { req, _ in
            let body = try req.docsJSON()
            guard case .arr(let a) = body.get("ids"), a.count <= CoreCollections.addMax else { throw ApiError(400, "ids 必须是库 id 的数组（最多 \(CoreCollections.addMax) 篇）") }
            var ids: [String] = []
            for v in a { guard case .str(let s) = v, PaperLib.idOK(s) else { throw ApiError(400, "ids 里有不是库 id 的东西") }; ids.append(s) }
            var f = ""; if case .str(let s) = body.get("format") { f = s }
            return json(try col.export(ids, format: f))
        }
        b.register("GET", "paperlib/papers/{pid}/collections") { _, args in
            guard let p = args["pid"], PaperLib.idOK(p) else { throw ApiError(404, "没有这个端点") }
            return try core.sync { json(["paper_id": p, "collections": try col.collections(of: p)]) }
        }
    }
}
