import Foundation

// 收（S1 至 S5）：来源、抓取、查重、候选、待取。
//   GET    feeds/sources                     来源及各自上次抓取的情况
//   POST   feeds/sources                     {kind, value, label?}；kind＝journal（期刊名或 ISSN）、keyword（检索词）、author（作者名或 ORCID）、cites（DOI 或库 id：引用了这篇的新文献）
//   DELETE feeds/sources/{id}                只属于这个来源、还没处理过的候选一并删掉；?purge=1 时处理过的也删
//   POST   feeds/refresh                     {source?, wait?}；不带 wait 时在后台做
//   GET    feeds/status                      是否在抓、上次什么时候抓的、各状态的条数
//   GET    feeds/items                       ?state=new|later|wanted|ignored|fetched|library|all &source= &since=2026-01-31 &q= &limit= &offset=
//   POST   feeds/items                       {ids, state}；state＝new、later、wanted、ignored
//   POST   feeds/items/{id}/fetch            取回（S5）：下载这条的开放获取 PDF，作为「加入 PDF」的文献放进阅读器（不写书库），状态改为 fetched
//   GET    feeds/wanted/export               待取列表里书库还没有的：DOI 一行一个，没有 DOI 的列题名（交给现有的下载工具）
// 按刊号逐维查询 Crossref，其他来源用 OpenAlex。只响应主动请求。发出去的只有检索词、期刊名、作者名、DOI。
// 查重在读列表时现算（DOI，其次题名加年份），所以书库后来有了的文献自动从候选和待取里退出。
final class FeedsCore: @unchecked Sendable {
    static let kinds = ["journal", "keyword", "author", "cites"]
    static let states = ["new", "later", "wanted", "ignored", "waiting", "archived"]
    static let valueMax = 300, perFetch = 25, windowDays = 120, sourcesMax = 200
    let app: CoreApp, core: CoreDocs, pd: PaperDocs
    var db: CoreDB { app.db }
    var lib: PaperLib { pd.lib }
    init(_ app: CoreApp) { self.app = app; core = CoreDocs.shared(app); pd = PaperDocs(app: app) }

    // ---------- 联网 ----------
    enum Outcome { case ok(Int, Data), failed(String) }
    // 替身：自检时不联网，按网址给固定的内容。READER_FEEDS_LIVE=1 时即使是开发实例也真的去取（只用来手工验证接口）
    var fake: Bool { JobsLLM.fake(app) && ProcessInfo.processInfo.environment["READER_FEEDS_LIVE"] != "1" }
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.requestCachePolicy = .reloadIgnoringLocalCacheData; c.urlCache = nil
        c.httpCookieStorage = nil; c.httpShouldSetCookies = false
        return URLSession(configuration: c)
    }()
    func http(_ url: String) -> Outcome {
        if fake { return FeedsFake.get(url) }
        guard let u = URL(string: url) else { return .failed("网址不对") }
        var req = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("PaperReader/" + (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.4"), forHTTPHeaderField: "User-Agent")
        let sem = DispatchSemaphore(value: 0)
        var out = Outcome.failed("没有回应")
        Self.session.dataTask(with: req) { data, resp, err in
            if let err { out = .failed(err.localizedDescription) }
            else if let h = resp as? HTTPURLResponse {
                if h.statusCode == 429 || h.statusCode == 503 {
                    JournalRequestGate.forHost(u.host?.lowercased()).backOff(h.value(forHTTPHeaderField:"Retry-After"))
                }
                out = .ok(h.statusCode, data ?? Data())
            }
            sem.signal()
        }.resume()
        sem.wait()
        return out
    }
    // 取一份 JSON；失败时抛出一句给人看的话
    func json(_ url: String, _ what: String) throws -> PJ {
        switch http(url) {
        case .failed(let m): throw ApiError(502, what + "连接失败：" + m)
        case .ok(let code, let data):
            guard code == 200 else { throw ApiError(502, what + "返回 \(code)") }
            guard let v = PJ.parse(String(decoding: data, as: UTF8.self)) else { throw ApiError(502, what + "返回的内容无法解析") }
            return v
        }
    }
    static func enc(_ s: String) -> String {
        var ok = CharacterSet.alphanumerics; ok.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: ok) ?? s
    }

    // ---------- 来源 ----------
    private static let issnRe = PLRe("^\\d{4}-\\d{3}[\\dXx]$")
    private static let orcidRe = PLRe("^\\d{4}-\\d{4}-\\d{4}-\\d{3}[\\dXx]$")
    private static func hit(_ re: PLRe, _ s: String) -> Bool { re.re.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil }
    static func doiOf(_ s: String) -> String {
        var t = PLPy.lower(DocsPy.strip(s))
        for p in ["https://doi.org/", "http://doi.org/", "https://dx.doi.org/", "doi:"] where t.hasPrefix(p) { t = String(t.dropFirst(p.count)) }
        return DocsPy.strip(t)
    }
    // One subscription may span a journal's print, online and historic ISSNs.
    static func journalIDs(_ value: String) -> [String] {
        let parts = value.components(separatedBy: CharacterSet(charactersIn: ",，;；、 ")).map { DocsPy.strip($0).uppercased() }.filter { !$0.isEmpty }
        guard !parts.isEmpty, parts.count <= 12, parts.allSatisfy({ hit(issnRe, $0) }) else { return [] }
        return Array(Set(parts)).sorted()
    }
    static let kindNames = ["journal": "期刊", "keyword": "检索词", "author": "作者", "cites": "引用了某篇"]
    func sourceView(_ r: CoreDB.Row) -> [String: Any] {
        ["id": r.str("id") ?? "", "kind": r.str("kind") ?? "", "kind_label": Self.kindNames[r.str("kind") ?? ""] ?? "", "value": r.str("value") ?? "", "label": r.str("label") ?? "",
         "resolved": r.str("resolved") as Any? ?? NSNull(), "created_at": r.str("created_at") ?? "", "last_fetch_at": r.str("last_fetch_at") as Any? ?? NSNull(),
         "last_error": r.str("last_error") as Any? ?? NSNull(), "last_new": r.int("last_new") ?? 0]
    }
    func sources() throws -> [[String: Any]] { try db.all("SELECT * FROM feed_sources ORDER BY rowid").map(sourceView) }
    func addSource(_ body: PJ) throws -> [String: Any] {
        guard let kind = body.get("kind").string, Self.kinds.contains(kind) else { throw ApiError(400, "kind 只能是 " + Self.kinds.joined(separator: "、")) }
        var value = DocsPy.strip(body.get("value").string ?? "")
        guard !value.isEmpty, DocsPy.len(value) <= Self.valueMax else { throw ApiError(400, value.isEmpty ? "来源不能为空" : "来源太长") }
        var label = DocsPy.strip(body.get("label").string ?? "")
        if kind == "journal" {
            let codes = Self.journalIDs(value)
            if !codes.isEmpty { value = codes.joined(separator: ",") }
        }
        if kind == "cites" {
            // 给的是库 id 时换成它的 DOI，名称用它的题名
            if PaperLib.idOK(value), lib.available(), let p = lib.index().byId[value] {
                guard !p.doi.isEmpty else { throw ApiError(400, "这篇文献没有 DOI，无法追踪引用") }
                if label.isEmpty { label = p.title }
                value = p.doi
            }
            value = Self.doiOf(value)
            guard value.hasPrefix("10."), value.contains("/") else { throw ApiError(400, "请给出 DOI，或书库里有 DOI 的文献") }
        }
        guard try db.one("SELECT id FROM feed_sources WHERE kind=? AND lower(value)=lower(?)", [kind, value]) == nil else { throw ApiError(409, "已有这个来源") }
        guard (try db.one("SELECT count(*) AS n FROM feed_sources")?.int("n") ?? 0) < Self.sourcesMax else { throw ApiError(400, "来源太多，最多 \(Self.sourcesMax) 个") }
        let id = "fs_" + String(DocsPy.sha1Hex(kind + "|" + PLPy.lower(value)).prefix(10))
        try db.run("INSERT INTO feed_sources(id, kind, value, label, created_at, last_new) VALUES(?,?,?,?,?,0)", [id, kind, value, label.isEmpty ? value : label, CoreTime.nowISO()])
        return sourceView(try db.one("SELECT * FROM feed_sources WHERE id=?", [id])!)
    }
    // A deliberate unsubscribe keeps even undecided papers in history.
    // Raw sync reconciliation still needs deleteSource's reset semantics.
    func unsubscribe(_ id: String, purge: Bool) throws {
        try db.tx {
            if !purge {
                let ids = try db.all("SELECT id,sources FROM feed_items WHERE state='new'")
                    .filter { Self.ids($0.str("sources")) == [id] }.compactMap { $0.str("id") }
                for i in stride(from:0,to:ids.count,by:500) {
                    let rows=ids[i..<min(i+500,ids.count)].map { PJ.str($0) }
                    _ = try mark(.obj([("ids",.arr(rows)),("state",.str("archived"))]))
                }
            }
            try deleteSource(id, purge:purge)
        }
    }
    func deleteSource(_ id: String, purge: Bool = false) throws {
        guard try db.one("SELECT id FROM feed_sources WHERE id=?", [id]) != nil else { throw ApiError(404, "没有这个来源") }
        try db.tx {
            for r in try db.all("SELECT id, sources, state FROM feed_items WHERE sources LIKE ?", ["%\"" + id + "\"%"]) {
                let rest = Self.ids(r.str("sources")).filter { $0 != id }
                if rest.isEmpty && (purge || r.str("state") == "new") { try db.run("DELETE FROM feed_items WHERE id=?", [r.str("id")]) }
                else { try db.run("UPDATE feed_items SET sources=? WHERE id=?", [Self.dump(rest), r.str("id")]) }
            }
            try db.run("DELETE FROM feed_sources WHERE id=?", [id])
            try db.run("DELETE FROM meta WHERE key IN (?,?)", ["feeds:covered:" + id, "feeds:matches:" + id])
        }
    }
    static func ids(_ s: String?) -> [String] { (s.flatMap { PJ.parse($0) }?.array ?? []).compactMap { $0.string } }
    static func dump(_ a: [String]) -> String { PJ.arr(a.map { .str($0) }).dumps(compact: true) }

    // ---------- 抓取 ----------
    struct Item: Codable { var doi = "", title = "", authors = "", journal = "", year = 0, published = "", abstract = "", url = "", oa = "", titleZh = "", abstractZh = "" }
    static let base = "https://api.openalex.org"
    static let fields = "id,doi,display_name,publication_year,publication_date,authorships,primary_location,open_access,best_oa_location,abstract_inverted_index"
    static func day(_ back: Int) -> String { CoreCollections.localDay(Date().addingTimeInterval(-Double(back) * 86_400)) }
    // 把名称认成接口里的编号（期刊、作者、被引的那篇），只认一次，存在来源上
    func resolve(_ kind: String, _ value: String) throws -> String {
        switch kind {
        case "journal":
            if Self.hit(Self.issnRe, value) { return "issn:" + value.uppercased() }
            let v = try json(Self.base + "/sources?search=" + Self.enc(value) + "&per-page=1&select=id,display_name", "期刊检索")
            guard let id = v.get("results").array?.first?.get("id").string else { throw ApiError(404, "未找到这本期刊：" + value) }
            return "id:" + (id.components(separatedBy: "/").last ?? id)
        case "author":
            if Self.hit(Self.orcidRe, value) {
                let v = try json(Self.base + "/authors/orcid:" + value + "?select=id,display_name", "作者检索")
                guard let id = v.get("id").string else { throw ApiError(404, "未找到这位作者：" + value) }
                return id.components(separatedBy: "/").last ?? id
            }
            let v = try json(Self.base + "/authors?search=" + Self.enc(value) + "&per-page=1&select=id,display_name", "作者检索")
            guard let id = v.get("results").array?.first?.get("id").string else { throw ApiError(404, "未找到这位作者：" + value) }
            return id.components(separatedBy: "/").last ?? id
        case "cites":
            let v = try json(Self.base + "/works/doi:" + value + "?select=id,display_name", "文献检索")
            guard let id = v.get("id").string else { throw ApiError(404, "未找到这篇文献：" + value) }
            // 来源只给了 DOI 时，名称换成题名
            if let t = v.get("display_name").string, !t.isEmpty { try core.sync { _ = try db.run("UPDATE feed_sources SET label=? WHERE kind='cites' AND value=? AND label=value", [t, value]) } }
            return id.components(separatedBy: "/").last ?? id
        default: return ""
        }
    }
    static func worksURL(_ kind: String, _ value: String, _ resolved: String) -> String {
        var filter: String
        switch kind {
        case "journal": filter = resolved.hasPrefix("issn:") ? "primary_location.source.issn:" + resolved.dropFirst(5) : "primary_location.source.id:" + resolved.dropFirst(3)
        case "author": filter = "authorships.author.id:" + resolved
        case "cites": filter = "cites:" + resolved
        // 检索词按整个短语找（不加引号时接口把每个词分开匹配，结果里尽是不相干的）；自己写了引号的照原样
        default: filter = "title_and_abstract.search:" + enc(value.contains("\"") ? value : "\"" + value + "\"")
        }
        if kind != "cites" { filter += ",from_publication_date:" + day(windowDays) }
        filter += ",to_publication_date:" + day(0)          // 目录里有日期填在将来的条目，不取
        return base + "/works?filter=" + filter + "&sort=publication_date:desc&per-page=\(perFetch)&select=" + fields
    }
    static func abstract(_ inv: PJ) -> String {
        JournalFetch.openAlexAbstract(inv) ?? ""
    }
    static func parseOpenAlex(_ v: PJ) -> [Item] {
        (v.get("results").array ?? []).compactMap { w in
            var it = Item()
            it.title = DocsPy.strip(w.get("display_name").string ?? "")
            guard !it.title.isEmpty else { return nil }
            it.doi = doiOf(w.get("doi").string ?? "")
            it.year = w.get("publication_year").pureInt ?? 0
            it.published = w.get("publication_date").string ?? ""
            let names = (w.get("authorships").array ?? []).compactMap { $0.get("author").get("display_name").string }
            it.authors = names.prefix(12).joined(separator: ", ") + (names.count > 12 ? " 等" : "")
            it.journal = w.get("primary_location").get("source").get("display_name").string ?? ""
            it.url = w.get("primary_location").get("landing_page_url").string ?? (it.doi.isEmpty ? (w.get("id").string ?? "") : "https://doi.org/" + it.doi)
            it.oa = w.get("best_oa_location").get("pdf_url").string ?? w.get("open_access").get("oa_url").string ?? ""
            it.abstract = abstract(w.get("abstract_inverted_index"))
            return it
        }
    }
    static func parseCrossref(_ v: PJ) -> [Item] {
        (v.get("message").get("items").array ?? []).compactMap { w in
            var it = Item()
            it.title = DocsPy.strip(w.get("title").array?.first?.string ?? "")
            guard !it.title.isEmpty else { return nil }
            it.doi = doiOf(w.get("DOI").string ?? "")
            let parts = (w.get("issued").get("date-parts").array?.first?.array ?? []).compactMap { $0.pureInt }
            it.year = parts.first ?? 0
            if parts.count >= 3 { it.published = String(format: "%04d-%02d-%02d", parts[0], parts[1], parts[2]) }
            else if parts.count == 2 { it.published = String(format: "%04d-%02d-01", parts[0], parts[1]) }
            let names = (w.get("author").array ?? []).map { [$0.get("given").string ?? "", $0.get("family").string ?? ""].filter { !$0.isEmpty }.joined(separator: " ") }.filter { !$0.isEmpty }
            it.authors = names.prefix(12).joined(separator: ", ") + (names.count > 12 ? " 等" : "")
            it.journal = w.get("container-title").array?.first?.string ?? ""
            it.url = it.doi.isEmpty ? (w.get("URL").string ?? "") : "https://doi.org/" + it.doi
            // Crossref 的摘要带 JATS 标签
            it.abstract = DocsPy.prefix(DocsPy.strip((w.get("abstract").string ?? "").replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
                .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)), 6_000)
            return it
        }
    }
    static func itemID(_ it: Item) -> String {
        let key = !it.doi.isEmpty ? "d:" + doiOf(it.doi)
            : "m:" + dump([it.journal, it.title, it.authors, it.url, String(it.year)])
        return "fi_" + String(DocsPy.sha1Hex(key).prefix(12))
    }
    // Reserve the run before dispatch so two quick clicks cannot enqueue two scans.
    let runLock = NSLock()
    var running = false, stage = "", stopping = false
    var busy: (Bool, String) { runLock.lock(); defer { runLock.unlock() }; return (running, stage) }

    // ---------- 候选 ----------
    // 书库里已有的：DOI 对得上，或题名加年份对得上
    func libraryMatcher() -> (PJ?, String, Int) -> String? {
        guard lib.available() else { return { _, _, _ in nil } }
        var byDOI: [String: String] = [:], byTitle: [String: String] = [:]
        for (id, p) in lib.index().byId {
            if !p.doi.isEmpty { byDOI[Self.doiOf(p.doi)] = id }
            if let k = PLCiteGraph.titleKey(p.title, p.year), byTitle[k] == nil || PLPy.less(id, byTitle[k] ?? "") { byTitle[k] = id }
        }
        return { doi, title, year in
            if let d = doi?.string, !d.isEmpty { return byDOI[Self.doiOf(d)] }
            return PLCiteGraph.titleKey(title, year).flatMap { byTitle[$0] }
        }
    }
    func items(state: String, source: String, since: String, q rawQ: String, limit: Int, offset: Int, options:[String:String] = [:]) throws -> [String: Any] {
        guard state == "all" || state == "library" || state == "fetched" || Self.states.contains(state) else { throw ApiError(400, "state 不对") }
        let match = libraryMatcher()
        let names = Dictionary(try db.all("SELECT id, label FROM feed_sources").map { ($0.str("id") ?? "", $0.str("label") ?? "") }, uniquingKeysWith: { a, _ in a })
        var text = PLPy.lower(DocsPy.strip(rawQ))
        if text.contains("doi.org/") || text.hasPrefix("doi:") {text=Self.doiOf(text)}
        let q=ZhFold.fold(text)
        let day=options["day"] ?? "", month=options["month"] ?? "",quality=options["quality"] ?? "",project=options["project"] ?? ""
        var counts=["new":0,"later":0,"waiting":0,"wanted":0,"ignored":0,"fetched":0,"library":0,"archived":0]
        var filters=[String](), args=[Any?]()
        func filter(_ clause:String,_ arg:String) { filters.append(clause);args.append(arg) }
        if !source.isEmpty {filter("EXISTS (SELECT 1 FROM json_each(i.sources) WHERE value=?)",source)}
        if !since.isEmpty {filter("published>=?",since)}
        if !project.isEmpty { _ = try resolvePending(project:project) }
        if !project.isEmpty {filter("EXISTS (SELECT 1 FROM inbox_links WHERE item=i.id AND project=?)",project)}
        if !day.isEmpty || !month.isEmpty {
            let prefix=day.isEmpty ? month : day
            filters.append("(substr(first_seen,1,?)=? OR EXISTS (SELECT 1 FROM inbox_dates WHERE item=i.id AND substr(day,1,?)=?))")
            args += [prefix.count,prefix,prefix.count,prefix]
        }
        switch quality {
        case "none":filters.append("coalesce(abstract,'')='' AND coalesce(extra,'')<>'unavailable'")
        case "full":filters.append("coalesce(abstract,'')<>''")
        case "both":filters.append("coalesce(abstract,'')<>'' AND coalesce(abstract_zh,'')<>''")
        case "multi":filters.append("EXISTS(SELECT 1 FROM inbox_dates WHERE item=i.id AND day<>substr(first_seen,1,10))")
        case "check":filters.append("(extra='check' OR lower(i.title) IN ('index','cover','front matter','back matter','table of contents'))")
        case "filled":filters.append("""
            coalesce(abstract,'')<>'' AND (extra IN ('filled','unavailable') OR i.state='waiting' OR
                EXISTS(SELECT 1 FROM inbox_events WHERE item=i.id AND field LIKE 'hit.%' AND json_valid(payload)
                       AND json_extract(payload,'$.kind')='backfill' AND json_extract(payload,'$.fields.abstract')=i.abstract))
            """)
        case "unavailable":filters.append("extra='unavailable' AND coalesce(abstract,'')=''")
        default:break
        }
        let suffix=filters.isEmpty ? "" : " WHERE "+filters.joined(separator:" AND ")
        let byJournal = options["order"] == "journal"
        let order = byJournal ? "trim(coalesce(journal,''))='',lower(trim(coalesce(journal,''))),trim(coalesce(journal,''))," : ""
        var journals = [String:Int]()
        let fields=q.isEmpty ? (byJournal ? ",journal" : "") : ",authors,journal,abstract,abstract_zh,title_zh"
        let rows=try db.all("""
            SELECT i.id,title,doi,year,state,first_seen,coalesce(abstract,'')<>'' AS has_abstract,
                 max(substr(first_seen,1,10),coalesce((SELECT max(day) FROM inbox_dates WHERE item=i.id),'')) latest\(fields)
            FROM feed_items i LEFT JOIN inbox_flags x ON i.id=x.item \(suffix)
            ORDER BY \(order)latest DESC,first_seen DESC,i.id
            """,args)
        var matches=[(id:String,library:String?,decision:String)]()
        for row in rows {
            if !q.isEmpty {
                let fields=["title","title_zh","authors","journal","abstract","abstract_zh","doi"].compactMap{row.str($0)}
                if !PLPy.contains(ZhFold.fold(PLPy.lower(fields.joined(separator:" "))),q){continue}
            }
            let st=row.str("state") ?? "new", bucket = st=="waiting" && row.int("has_abstract")==1 ? "new":st
            let paper=match(.str(row.str("doi") ?? ""),row.str("title") ?? "",row.int("year") ?? 0)
            let label=paper != nil && !["ignored","fetched"].contains(bucket) ? "library":bucket
            counts[label,default:0]+=1
            if state=="all" || state==label {
                if byJournal { journals[(row.str("journal") ?? "").trimmingCharacters(in:.whitespacesAndNewlines),default:0] += 1 }
                matches.append((row.str("id") ?? "",paper,bucket))
            }
        }
        let start:Int
        if limit>0,let id=options["anchor"],let i=matches.firstIndex(where:{$0.id==id}) {start=(i/limit)*limit}
        else {start=offset}
        var out=[[String:Any]]()
        for item in matches.dropFirst(start).prefix(limit) {
            guard let r=try db.one("SELECT * FROM feed_items WHERE id=?",[item.id]) else {continue}
            let p=try projection(r)
            var obj:[String:Any]=["id":item.id,"title":r.str("title") ?? "","year":r.int("year") ?? 0,"state":item.decision,
                                "sources":Self.ids(r.str("sources")).map{["id":$0,"label":names[$0] ?? ""]},
                                "state_at":r.str("state_at") as Any? ?? NSNull(),"library_id":item.library as Any? ?? NSNull(),
                                "days":p.days,"note":p.note,"extra":p.extra,"projects":p.projects,"conflict":p.conflict]
            if (r.str("abstract") ?? "").isEmpty {
                obj["checked"] = try db.val("SELECT 1 FROM meta WHERE key=?",["feeds:abstract:"+item.id]) != nil
            }
            for name in ["doi","title_zh","abstract_zh","authors","journal","published","abstract","url","oa_url","first_seen"] {obj[name]=r.str(name) ?? ""}
            out.append(obj)
        }
        var result: [String:Any] = ["state":state,"total":matches.count,"offset":start,"items":out,"counts":counts]
        if byJournal { result["journal_counts"] = journals }
        return result
    }
    func mark(_ body:PJ) throws -> Int {
        var changes=[(String,String)]()
        if case .obj(let states)=body.get("states") {
            for (id,v) in states {changes.append((id,v.string ?? ""))}
        } else if let state=body.get("state").string,let ids=body.get("ids").array {
            for v in ids {changes.append((v.string ?? "",state))}
        }
        guard !changes.isEmpty,changes.count<=500,Set(changes.map{$0.0}).count==changes.count else {throw ApiError(400,"请选择 1 至 500 篇不同文献")}
        return try db.tx {
            for (id,to) in changes {
                guard Self.states.contains(to) || to=="fetched",let row=try db.one("SELECT * FROM feed_items WHERE id=?",[id]) else {throw ApiError(400,"文献或状态无效")}
                let p=try projection(row)
                let stored = row.str("state") ?? "new"
                let current = stored=="waiting" && !(row.str("abstract") ?? "").isEmpty ? "new" : stored
                if let expected=body.get("expected").get(id).string,expected != current {throw ApiError(409,"选择已在其他设备变更，请刷新后重试")}
                if to=="waiting",p.extra=="unavailable" || !(row.str("abstract") ?? "").isEmpty {throw ApiError(409,"这篇文章无需等摘要")}
                let at=SyncTime.now()
                let e=InboxEvent(kind:"choice",at:at,value:to,parents:p.heads("choice"))
                try InboxEvent.save(db,id:id,key:"action."+UUID().uuidString,event:e)
                try db.run("UPDATE feed_items SET state=?,state_at=? WHERE id=?",[to,SyncTime.iso(at),id])
            }
            return changes.count
        }
    }
    func status(progressOnly: Bool = false) throws -> [String: Any] {
        let b = busy
        let c: Any = progressOnly ? NSNull() : try items(state: "new", source: "", since: "", q: "", limit: 0, offset: 0)["counts"] ?? [:]
        let report = try db.one("SELECT value FROM meta WHERE key='feeds:report'")?.str("value")
        return ["report": report.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) } ?? NSNull(), "running": b.0, "stage": b.1, "last_refresh": try db.one("SELECT value FROM meta WHERE key='feeds:last_refresh'")?.str("value") as Any? ?? NSNull(),
                "sources": try db.one("SELECT count(*) AS n FROM feed_sources")?.int("n") ?? 0, "counts": c]
    }
    // 取回（S5）：下载开放获取的 PDF。只发一个网址请求，不带任何个人信息；不是 PDF（多半是出版社的网页）就如实报告
    static let pdfMax = 128 * 1024 * 1024
    // 开放获取地址常是文章的网页而不是 PDF：网页里按学术出版的通行做法会写明 PDF 的地址（citation_pdf_url），照它再取一次，只跟一步
    static func pdfLink(in html: Data, base: String) -> String? {
        let text = String(decoding: html.prefix(400_000), as: UTF8.self)
        for pat in ["<meta[^>]*name=[\"']citation_pdf_url[\"'][^>]*content=[\"']([^\"']+)[\"']", "<meta[^>]*content=[\"']([^\"']+)[\"'][^>]*name=[\"']citation_pdf_url[\"']"] {
            guard let re = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]),
                  let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)), let r = Range(m.range(at: 1), in: text) else { continue }
            let link = String(text[r]).replacingOccurrences(of: "&amp;", with: "&")
            if let u = URL(string: link, relativeTo: URL(string: base)), u.scheme == "https" || u.scheme == "http" { return u.absoluteString }
        }
        return nil
    }
    func download(_ url: String, hop: Bool = true) throws -> Data {
        let out: Outcome
        if fake { out = FeedsFake.get(url) } else {
            guard let u = URL(string: url), u.scheme == "https" || u.scheme == "http" else { throw ApiError(400, "开放获取地址无效") }
            var req = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 90)
            req.setValue("application/pdf,*/*;q=0.8", forHTTPHeaderField: "Accept")
            req.setValue("PaperReader/1.1", forHTTPHeaderField: "User-Agent")
            let sem = DispatchSemaphore(value: 0)
            var o = Outcome.failed("没有回应")
            Self.session.dataTask(with: req) { data, resp, err in
                if let err { o = .failed(err.localizedDescription) }
                else if let h = resp as? HTTPURLResponse { o = .ok(h.statusCode, data ?? Data()) }
                sem.signal()
            }.resume()
            sem.wait()
            out = o
        }
        switch out {
        case .failed(let m): throw ApiError(502, "下载失败：" + m)
        case .ok(let code, let data):
            guard code == 200 else { throw ApiError(502, "下载失败：对方返回 \(code)，请在浏览器中打开") }
            if !data.starts(with: Array("%PDF".utf8)), hop, let next = Self.pdfLink(in: data, base: url), next != url { return try download(next, hop: false) }
            guard data.starts(with: Array("%PDF".utf8)) else { throw ApiError(502, "该地址提供的不是 PDF 文件，请在浏览器中打开") }
            guard data.count <= Self.pdfMax else { throw ApiError(413, "PDF 超过 128 MB，未取回") }
            return data
        }
    }
    struct Fetching { var url = "", name = "" }
    func fetching(_ id: String) throws -> Fetching {
        guard let r = try db.one("SELECT * FROM feed_items WHERE id=?", [id]) else { throw ApiError(404, "未找到该条目") }
        guard let url = r.str("oa_url"), !url.isEmpty else { throw ApiError(409, "该条目没有开放获取的地址") }
        let first = (r.str("authors") ?? "").components(separatedBy: ",").first.map { DocsPy.strip($0) } ?? ""
        let last = first.components(separatedBy: " ").last ?? ""
        let year = r.int("year") ?? 0
        let stem = [last, year > 0 ? String(year) : "", DocsPy.prefix(r.str("title") ?? "", 60)].filter { !$0.isEmpty }.joined(separator: " ")
        // 加入 PDF 的流程只留文件名的最后 80 个字符，过长会把开头的作者姓氏截掉，所以这里先收到 70 个以内
        return Fetching(url: url, name: (stem.isEmpty ? "document" : DocsPy.strip(DocsPy.prefix(stem, 70))) + ".pdf")
    }
    func fetched(_ id: String) throws {
        _ = try mark(.obj([("ids",.arr([.str(id)])),("state",.str("fetched"))]))
    }

    // 待取（S5）：想要的里面书库还没有的
    func wantedExport() throws -> [String: Any] {
        let rows = (try items(state: "wanted", source: "", since: "", q: "", limit: 10_000, offset: 0)["items"] as? [[String: Any]]) ?? []
        var lines: [String] = [], oa = 0
        for r in rows {
            let doi = r["doi"] as? String ?? ""
            lines.append(doi.isEmpty ? "# 无 DOI：" + (r["title"] as? String ?? "") : doi)
            if !((r["oa_url"] as? String ?? "").isEmpty) { oa += 1 }
        }
        return ["count": rows.count, "open_access": oa, "text": lines.joined(separator: "\n")]
    }


}

// 自检用的固定内容：不联网
enum FeedsFake {
    static func work(_ n: Int, doi: String, title: String, year: Int, date: String, oa: Bool = false) -> String {
        """
        {"id":"https://openalex.org/W\(n)","doi":\(doi.isEmpty ? "null" : "\"https://doi.org/\(doi)\""),"display_name":"\(title)","publication_year":\(year),"publication_date":"\(date)",
         "authorships":[{"author":{"display_name":"Ada Tester"}},{"author":{"display_name":"Bo Sample"}}],
         "primary_location":{"landing_page_url":"https://example.org/w\(n)","source":{"display_name":"Journal of Fixtures"}},
         "open_access":{"oa_url":\(oa ? "\"https://example.org/w\(n).pdf\"" : "null")},"best_oa_location":null,
         "abstract_inverted_index":{"This":[0],"is":[1],"abstract":[2],"number":[3],"\(n)":[4]}}
        """
    }
    static func get(_ url: String) -> FeedsCore.Outcome {
        func ok(_ s: String) -> FeedsCore.Outcome { .ok(200, Data(s.utf8)) }
        if url.hasSuffix(".pdf") { return url.contains("w1.pdf") ? ok("<html><head><meta name=\"citation_pdf_url\" content=\"/files/real1.pdf\"></head></html>") : url.contains("real1.pdf") ? .ok(200, Data("%PDF-1.4 fixture".utf8)) : ok("<html>landing page</html>") }
        if url.contains("/sources?search=") { return url.contains("Nowhere") ? ok("{\"results\":[]}") : ok("{\"results\":[{\"id\":\"https://openalex.org/S111\",\"display_name\":\"Journal of Fixtures\"}]}") }
        if url.contains("/authors?search=") { return ok("{\"results\":[{\"id\":\"https://openalex.org/A222\",\"display_name\":\"Ada Tester\"}]}") }
        if url.contains("/works/doi:") { return ok("{\"id\":\"https://openalex.org/W333\",\"display_name\":\"Cited work\"}") }
        if url.contains("api.crossref.org") {
            return ok("{\"status\":\"ok\",\"message\":{\"total-results\":1,\"items\":[{\"type\":\"journal-article\",\"DOI\":\"10.5555/crossref.1\",\"title\":[\"A Crossref fallback record for fixtures\"],\"author\":[{\"given\":\"Cy\",\"family\":\"Backup\"}],\"container-title\":[\"Journal of Fallbacks\"],\"issued\":{\"date-parts\":[[2026,11,5]]},\"abstract\":\"<jats:p>Fallback <jats:italic>abstract</jats:italic>.</jats:p>\",\"URL\":\"https://doi.org/10.5555/crossref.1\"}]}}")
        }
        if url.contains("issn:9999-0000") { return .ok(503, Data()) }                                   // 这本期刊 OpenAlex 出错，退到 Crossref
        if url.contains("title_and_abstract.search:%22offline%22") { return .failed("The Internet connection appears to be offline.") }
        if url.contains("primary_location.source.id:S111") {
            // 第二篇是测试书库里已有的（Vallone 1985，按 DOI 对上）；第三篇没有 DOI
            return ok("{\"results\":[" + [work(1, doi: "10.5555/fix.1", title: "A new article about fixtures and testing", year: 2026, date: "2026-12-01", oa: true),
                                           work(2, doi: "10.1037/0022-3514.49.3.577", title: "The hostile media phenomenon", year: 1985, date: "2026-11-20"),
                                           work(3, doi: "", title: "An article without any identifier at all", year: 2026, date: "2026-11-10")].joined(separator: ",") + "]}")
        }
        if url.contains("authorships.author.id:A222") {
            // 第一篇和期刊来源的第一篇是同一篇
            return ok("{\"results\":[" + [work(1, doi: "10.5555/fix.1", title: "A new article about fixtures and testing", year: 2026, date: "2026-12-01", oa: true),
                                           work(4, doi: "10.5555/fix.4", title: "Another piece by the same author on samples", year: 2026, date: "2026-10-02")].joined(separator: ",") + "]}")
        }
        if url.contains("cites:W333") { return ok("{\"results\":[" + work(5, doi: "10.5555/fix.5", title: "A study citing the tracked work in question", year: 2026, date: "2026-09-15") + "]}") }
        return ok("{\"results\":[" + work(6, doi: "10.5555/fix.6", title: "A keyword match about polarization and media", year: 2026, date: "2026-12-05") + "]}")
    }
}

public extension CoreRoutes {
    static func registerFeeds(_ b: LocalBackend, _ app: CoreApp) {
        let core = CoreDocs.shared(app)
        let feeds = FeedsCore(app)
        registerInboxRefresh(b, app, feeds)
        registerInboxHistory(b, feeds)
        @Sendable func json(_ o: Any) -> BackendResponse {
            var r = BackendResponse.json(200, o)
            r.headers["cache-control"] = "no-store"
            return r
        }
        b.register("GET", "feeds/sources") { _, _ in try core.sync { json(["sources": try feeds.sources()]) } }
        b.register("POST", "feeds/sources") { req, _ in
            let body = try req.docsJSON()
            return try core.sync { json(["source": try feeds.addSource(body)]) }
        }
        b.register("DELETE", "feeds/sources/{id}") { req, args in
            let id = args["id"] ?? "", purge = req.query["purge"] == "1"
            return try core.sync { try feeds.unsubscribe(id, purge: purge); return json(["deleted": id]) }
        }
        b.register("POST", "feeds/refresh") { req, _ in
            let body = try req.docsJSON(), only = body.get("source").string
            let retry = body.get("retry").isTrue, abstracts = body.get("abstractOnly").isTrue
            guard !abstracts || (!retry && only==nil) else { throw ApiError(400,"补查摘要请单独运行") }
            if body.get("wait").isTrue { return json(try feeds.refresh(only: only, retry: retry, run:body.get("run").string, abstractOnly:abstracts)) }
            try feeds.start(only: only, retry: retry, run:body.get("run").string, abstractOnly:abstracts)
            return json(["started": true])
        }
        b.register("POST", "feeds/stop") { _, _ in
            feeds.stop()
            return json(["stopping": true])
        }
        b.register("GET", "feeds/status") { req, _ in try core.sync { json(try feeds.status(progressOnly: req.query["progress"] == "1")) } }
        b.register("GET", "feeds/items") { req, _ in
            let q = req.query
            let since = q["since"] ?? ""
            guard since.isEmpty || since.range(of: "^\\d{4}-\\d{2}-\\d{2}$", options: .regularExpression) != nil else { throw ApiError(400, "since 的格式应为 2026-01-31") }
            let limit = min(200, max(0, Int(q["limit"] ?? "") ?? 50)), offset = max(0, Int(q["offset"] ?? "") ?? 0)
            return try core.sync { json(try feeds.items(state: q["state"] ?? "new", source: q["source"] ?? "", since: since, q: q["q"] ?? "", limit: limit, offset: offset, options: q)) }
        }
        b.register("POST", "feeds/items") { req, _ in
            let body = try req.docsJSON()
            return try core.sync { json(["changed": try feeds.mark(body)]) }
        }
        b.register("POST", "feeds/items/{id}/fetch") { _, args in
            let id = args["id"] ?? ""
            let f = try core.sync { try feeds.fetching(id) }
            let data = try await importsOffload { try feeds.download(f.url) }
            // 替身引擎下不交给转换（转换是真实的流程），只验证下载与状态
            var out: [String: Any] = ["fetched": id, "name": f.name, "bytes": data.count]
            if !JobsLLM.fake(app) {
                let imports = ImportsCore.shared(app)
                let (job, dup) = try await importsOffload { try imports.upload(data, filename: f.name, playlistId: nil, position: nil, force: false) }
                out["job"] = job.map { imports.view($0) as Any } ?? NSNull()
                out["duplicate"] = dup.map { $0 as Any } ?? NSNull()
            }
            try core.sync { try feeds.fetched(id); _ = try feeds.resolvePending(item:id) }
            return json(out)
        }
        b.register("GET", "feeds/wanted/export") { _, _ in try core.sync { json(try feeds.wantedExport()) } }
    }
}
