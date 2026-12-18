import Foundation

// 项目（U1、U3）：状态、目标期刊、带日期的记录、挂上的主题。都存在集合的 attrs 里（status、journal、topics、log），不另建表。
//   GET    collections/projects              所有项目按状态分列，各带最近一条记录（项目总览）
//   POST   collections/{id}/project          {status?, journal?, topics?, log_add?: {date?, text}, log_remove?: 序号}；给了哪样改哪样，attrs 里别的键不动
// 集合详情多两样：项目带 project（状态、期刊、主题、记录）；主题带 projects（挂了它的项目）。
extension CoreCollections {
    static let statuses: [(key: String, label: String)] = [("idea", "构思"), ("active", "进行中"), ("writing", "撰写"), ("submitted", "已投稿"),
                                                            ("revision", "返修"), ("accepted", "已接受"), ("published", "已发表"), ("paused", "搁置")]
    static let journalMax = 200, logTextMax = 2_000, logMax = 500, topicsMax = 50
    private static let dateRe = PLRe("^\\d{4}-(0[1-9]|1[0-2])-(0[1-9]|[12]\\d|3[01])$")
    static func statusLabel(_ key: String) -> String { statuses.first { $0.key == key }?.label ?? statuses[0].label }
    static func localDay(_ now: Date = Date()) -> String {
        var t = time_t(now.timeIntervalSince1970), tm = tm()
        localtime_r(&t, &tm)
        return String(format: "%04d-%02d-%02d", Int(tm.tm_year) + 1900, Int(tm.tm_mon) + 1, Int(tm.tm_mday))
    }

    struct Project { var status = "idea", journal = "", topics: [String] = [], log: [(date: String, text: String)] = [] }
    static func project(_ attrs: String?) -> Project {
        let a = attrs.flatMap { PJ.parse($0) } ?? .null
        var p = Project()
        if let s = a.get("status").string, statuses.contains(where: { $0.key == s }) { p.status = s }
        p.journal = DocsPy.strip(a.get("journal").string ?? "")
        p.topics = (a.get("topics").array ?? []).compactMap { $0.string }
        p.log = (a.get("log").array ?? []).compactMap { e in
            guard let d = e.get("date").string, let t = e.get("text").string else { return nil }
            return (d, t)
        }
        return p
    }
    // 记录按日期从新到旧排，同一天的后加的在前；index 是存的顺序里的位置，删的时候用
    static func logView(_ p: Project) -> [[String: Any]] {
        p.log.enumerated().sorted { $0.element.date != $1.element.date ? $0.element.date > $1.element.date : $0.offset > $1.offset }
            .map { ["index": $0.offset, "date": $0.element.date, "text": $0.element.text] }
    }
    func projectView(_ m: Meta, _ all: [Info]) throws -> [String: Any] {
        let p = Self.project(m.attrs)
        let topics: [[String: Any]] = try p.topics.map { tid in
            guard let o = all.first(where: { $0.id == tid }) else { return ["id": tid, "name": "", "missing": true] }
            return ["id": o.id, "name": o.name, "kind": o.meta.kind, "total": try members(o.id, o.meta).items.count]
        }
        return ["status": p.status, "status_label": Self.statusLabel(p.status), "journal": p.journal, "topics": topics, "log": Self.logView(p),
                "statuses": Self.statuses.map { ["key": $0.key, "label": $0.label] }]
    }
    // 挂了这个主题的项目
    func projects(holding id: String, _ all: [Info]) -> [[String: Any]] {
        all.filter { $0.meta.kind == "project" && Self.project($0.meta.attrs).topics.contains(id) }.map { o in
            let p = Self.project(o.meta.attrs)
            return ["id": o.id, "name": o.name, "status": p.status, "status_label": Self.statusLabel(p.status)]
        }
    }
    func updateProject(_ id: String, _ body: PJ) throws {
        _ = try row(id)
        var m = try meta(id)
        guard m.kind == "project" else { throw ApiError(400, "只有项目可以设置状态、期刊和记录") }
        var p = Self.project(m.attrs)
        if let v = body["status"] {
            guard let s = v.string, Self.statuses.contains(where: { $0.key == s }) else { throw ApiError(400, "status 只能是 " + Self.statuses.map { $0.key }.joined(separator: "、")) }
            p.status = s
        }
        if let v = body["journal"] {
            guard v.isNull || v.string != nil else { throw ApiError(400, "journal 必须是文字或 null") }
            let s = DocsPy.strip(v.string ?? "")
            guard DocsPy.len(s) <= Self.journalMax else { throw ApiError(400, "期刊名太长") }
            p.journal = s
        }
        if let v = body["topics"] {
            guard let a = v.array, a.count <= Self.topicsMax else { throw ApiError(400, "topics 必须是列表，最多 \(Self.topicsMax) 个") }
            let all = try infos(), had = Set(p.topics)
            var out: [String] = []
            for x in a {
                // 以前挂着、后来被删掉的主题：界面会把它原样带回来，这里顺手拿掉，不因此拒绝整次修改
                if let t = x.string, had.contains(t), !all.contains(where: { $0.id == t }) { continue }
                guard let t = x.string, let o = all.first(where: { $0.id == t }) else { throw ApiError(400, "topics 里有不存在的主题") }
                guard o.meta.kind == "topic" else { throw ApiError(400, "只能挂主题：" + o.name) }
                if !out.contains(t) { out.append(t) }
            }
            p.topics = out
        }
        if let v = body["log_remove"] {
            guard let i = v.pureInt, i >= 0, i < p.log.count else { throw ApiError(400, "没有这条记录") }
            p.log.remove(at: i)
        }
        if let v = body["log_add"] {
            guard case .obj = v else { throw ApiError(400, "log_add 必须是对象") }
            let text = DocsPy.strip(v.get("text").string ?? "")
            guard !text.isEmpty else { throw ApiError(400, "记录不能为空") }
            guard DocsPy.len(text) <= Self.logTextMax else { throw ApiError(400, "记录太长，最多 \(Self.logTextMax) 字") }
            let date = v.get("date").isNull ? Self.localDay() : (v.get("date").string ?? "")
            guard Self.dateRe.re.firstMatch(in: date, range: NSRange(location: 0, length: (date as NSString).length)) != nil else { throw ApiError(400, "日期格式应为 2026-01-31") }
            guard p.log.count < Self.logMax else { throw ApiError(400, "记录太多，最多 \(Self.logMax) 条") }
            p.log.append((date, text))
        }
        // 写回 attrs：只换这四个键，别的键（别名、分组）原样留着
        var pairs: [(String, PJ)] = []
        if case .obj(let o)? = m.attrs.flatMap({ PJ.parse($0) }) { pairs = o.filter { !["status", "journal", "topics", "log"].contains($0.0) } }
        pairs.append(("status", .str(p.status)))
        pairs.append(("journal", .str(p.journal)))
        pairs.append(("topics", .arr(p.topics.map { .str($0) })))
        pairs.append(("log", .arr(p.log.map { .obj([("date", .str($0.date)), ("text", .str($0.text))]) })))
        let text = PJ.obj(pairs).dumps(compact: true)
        guard text.utf8.count <= Self.attrsMax else { throw ApiError(400, "项目的记录过多，无法保存") }
        m.attrs = text
        try store(id, m)
    }
    // 项目总览（U3）
    func projectsOverview() throws -> [String: Any] {
        let all = try infos()
        var rows: [[String: Any]] = []
        for o in all where o.meta.kind == "project" {
            let mem = try members(o.id, o.meta)
            var r = summary(try row(o.id), o.meta, counts: (mem.manual, mem.matched, mem.items.count, mem.others.count), missing: mem.missing)
            let view = try projectView(o.meta, all)
            for k in ["status", "status_label", "journal", "topics"] { r[k] = view[k] }
            let log = view["log"] as? [[String: Any]] ?? []
            r["log_count"] = log.count
            r["last_log"] = log.first as Any? ?? NSNull()
            rows.append(r)
        }
        // 同一状态里按最近一条记录的日期从新到旧，没有记录的排后面，再按名称
        func day(_ r: [String: Any]) -> String { (r["last_log"] as? [String: Any])?["date"] as? String ?? "" }
        rows.sort { day($0) != day($1) ? day($0) > day($1) : PLPy.less($0["name"] as? String ?? "", $1["name"] as? String ?? "") }
        return ["statuses": Self.statuses.map { s in ["key": s.key, "label": s.label, "count": rows.filter { ($0["status"] as? String) == s.key }.count] }, "projects": rows]
    }
}

extension CoreRoutes {
    static func registerProject(_ b: LocalBackend, _ app: CoreApp) {
        let core = CoreDocs.shared(app)
        let col = CoreCollections(app)
        @Sendable func json(_ o: Any) -> BackendResponse {
            var r = BackendResponse.json(200, o)
            r.headers["cache-control"] = "no-store"
            return r
        }
        b.register("GET", "collections/projects") { _, _ in try core.sync { json(try col.projectsOverview()) } }
        b.register("POST", "collections/{id}/project") { req, args in
            let id = args["id"] ?? ""
            guard CorePlaylists.rePlaylistID.match(id) != nil else { throw ApiError(404, "没有这个端点") }
            let body = try req.docsJSON()
            return try core.sync { try col.updateProject(id, body); return json(["collection": try col.detail(id)]) }
        }
    }
}
