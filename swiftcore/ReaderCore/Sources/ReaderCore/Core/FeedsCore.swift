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
// 接口用 OpenAlex（不需要密钥）；期刊来源在 OpenAlex 失败且有 ISSN 时退到 Crossref。发出去的只有检索词、期刊名、作者名、DOI。
// 查重在读列表时现算（DOI，其次题名加年份），所以书库后来有了的文献自动从候选和待取里退出。
final class FeedsCore: @unchecked Sendable {
    static let kinds = ["journal", "keyword", "author", "cites"]
    static let states = ["new", "later", "wanted", "ignored"]
    static let valueMax = 300, perFetch = 25, windowDays = 120, sourcesMax = 100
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
        req.setValue("PaperReader/1.1", forHTTPHeaderField: "User-Agent")
        let sem = DispatchSemaphore(value: 0)
        var out = Outcome.failed("没有回应")
        Self.session.dataTask(with: req) { data, resp, err in
            if let err { out = .failed(err.localizedDescription) }
            else if let h = resp as? HTTPURLResponse { out = .ok(h.statusCode, data ?? Data()) }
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
        return t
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
    func deleteSource(_ id: String, purge: Bool = false) throws {
        guard try db.one("SELECT id FROM feed_sources WHERE id=?", [id]) != nil else { throw ApiError(404, "没有这个来源") }
        try db.tx {
            for r in try db.all("SELECT id, sources, state FROM feed_items WHERE sources LIKE ?", ["%\"" + id + "\"%"]) {
                let rest = Self.ids(r.str("sources")).filter { $0 != id }
                if rest.isEmpty && (purge || r.str("state") == "new") { try db.run("DELETE FROM feed_items WHERE id=?", [r.str("id")]) }
                else { try db.run("UPDATE feed_items SET sources=? WHERE id=?", [Self.dump(rest), r.str("id")]) }
            }
            try db.run("DELETE FROM feed_sources WHERE id=?", [id])
        }
    }
    static func ids(_ s: String?) -> [String] { (s.flatMap { PJ.parse($0) }?.array ?? []).compactMap { $0.string } }
    static func dump(_ a: [String]) -> String { PJ.arr(a.map { .str($0) }).dumps(compact: true) }

    // ---------- 抓取 ----------
    struct Item { var doi = "", title = "", authors = "", journal = "", year = 0, published = "", abstract = "", url = "", oa = "" }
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
        guard case .obj(let o) = inv else { return "" }
        var words: [(Int, String)] = []
        for (w, pos) in o { for p in pos.array ?? [] { if let i = p.pureInt { words.append((i, w)) } } }
        return DocsPy.prefix(words.sorted { $0.0 < $1.0 }.map { $0.1 }.joined(separator: " "), 6_000)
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
        let key = !it.doi.isEmpty ? "d:" + it.doi : (PLCiteGraph.titleKey(it.title, it.year) ?? "x:" + PLPy.lower(it.title) + "|\(it.year)")
        return "fi_" + String(DocsPy.sha1Hex(key).prefix(12))
    }
    // 抓一个来源（联网，不占内核的锁）；回新增的条数
    func fetch(_ src: [String: Any]) throws -> Int {
        let sid = src["id"] as? String ?? "", kind = src["kind"] as? String ?? "", value = src["value"] as? String ?? ""
        var resolved = src["resolved"] as? String ?? ""
        if resolved.isEmpty && kind != "keyword" {
            resolved = try resolve(kind, value)
            try core.sync { try db.run("UPDATE feed_sources SET resolved=? WHERE id=?", [resolved, sid]) }
        }
        var items: [Item]
        do { items = Self.parseOpenAlex(try json(Self.worksURL(kind, value, resolved), "OpenAlex ")) }
        catch {
            // 期刊有 ISSN 时退到 Crossref
            guard kind == "journal", resolved.hasPrefix("issn:") else { throw error }
            let u = "https://api.crossref.org/journals/" + resolved.dropFirst(5) + "/works?sort=published&order=desc&rows=\(Self.perFetch)&select=DOI,title,author,container-title,issued,abstract,URL"
            items = Self.parseCrossref(try json(u, "Crossref "))
        }
        return try core.sync {
            try db.tx {
                var added = 0
                let now = CoreTime.nowISO()
                for it in items {
                    let id = Self.itemID(it)
                    if let old = try db.one("SELECT sources FROM feed_items WHERE id=?", [id]) {
                        var s = Self.ids(old.str("sources"))
                        if !s.contains(sid) { s.append(sid); try db.run("UPDATE feed_items SET sources=? WHERE id=?", [Self.dump(s), id]) }
                    } else {
                        try db.run("INSERT INTO feed_items(id, doi, title, authors, journal, year, published, abstract, url, oa_url, sources, first_seen, state) VALUES(?,?,?,?,?,?,?,?,?,?,?,?, 'new')",
                                   [id, it.doi, it.title, it.authors, it.journal, it.year, it.published, it.abstract, it.url, it.oa, Self.dump([sid]), now])
                        added += 1
                    }
                }
                return added
            }
        }
    }
    // 抓全部或一个来源。一个来源失败不影响别的；错误记在来源上
    private let runLock = NSLock()
    private var running = false, stage = ""
    var busy: (Bool, String) { runLock.lock(); defer { runLock.unlock() }; return (running, stage) }
    func refresh(only: String?) throws -> [String: Any] {
        runLock.lock()
        if running { runLock.unlock(); throw ApiError(409, "正在更新，请稍候") }
        running = true; stage = ""; runLock.unlock()
        defer { runLock.lock(); running = false; stage = ""; runLock.unlock() }
        let list = try core.sync { try sources() }.filter { only == nil || ($0["id"] as? String) == only }
        if let only, list.isEmpty { throw ApiError(404, "没有这个来源：" + only) }
        var added = 0, failed = 0
        for (i, s) in list.enumerated() {
            runLock.lock(); stage = "\(i + 1)／\(list.count) " + (s["label"] as? String ?? ""); runLock.unlock()
            var err: String?, n = 0
            do { n = try fetch(s) } catch let e as ApiError { err = e.message } catch { err = error.localizedDescription }
            added += n; if err != nil { failed += 1 }
            try core.sync { try db.run("UPDATE feed_sources SET last_fetch_at=?, last_error=?, last_new=? WHERE id=?", [CoreTime.nowISO(), err as Any? ?? NSNull(), n, s["id"] as? String ?? ""]) }
        }
        try core.sync { try db.run("INSERT INTO meta(key, value) VALUES('feeds:last_refresh', ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", [CoreTime.nowISO()]) }
        return ["sources": list.count, "added": added, "failed": failed]
    }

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
            if let d = doi?.string, !d.isEmpty, let id = byDOI[d] { return id }
            return PLCiteGraph.titleKey(title, year).flatMap { byTitle[$0] }
        }
    }
    func items(state: String, source: String, since: String, q rawQ: String, limit: Int, offset: Int) throws -> [String: Any] {
        guard state == "all" || state == "library" || state == "fetched" || Self.states.contains(state) else { throw ApiError(400, "state 不对") }
        let match = libraryMatcher()
        let names = Dictionary(try db.all("SELECT id, label FROM feed_sources").map { ($0.str("id") ?? "", $0.str("label") ?? "") }, uniquingKeysWith: { a, _ in a })
        let q = ZhFold.fold(PLPy.lower(DocsPy.strip(rawQ)))
        var counts: [String: Int] = ["new": 0, "later": 0, "wanted": 0, "ignored": 0, "fetched": 0, "library": 0]
        var out: [[String: Any]] = []
        for r in try db.all("SELECT * FROM feed_items ORDER BY published DESC, first_seen DESC, id") {
            let sids = Self.ids(r.str("sources"))
            if !source.isEmpty && !sids.contains(source) { continue }
            if !since.isEmpty && PLPy.less(r.str("published") ?? "", since) { continue }
            let title = r.str("title") ?? ""
            if !q.isEmpty, !PLPy.contains(ZhFold.fold(PLPy.lower(title + " " + (r.str("authors") ?? "") + " " + (r.str("journal") ?? "") + " " + (r.str("abstract") ?? ""))), q) { continue }
            let inLib = match(.str(r.str("doi") ?? ""), title, r.int("year") ?? 0)
            let st = r.str("state") ?? "new"
            // 书库已有的不算候选，也不算待取；忽略的仍算忽略
            let bucket = inLib != nil && st != "ignored" && st != "fetched" ? "library" : st
            counts[bucket, default: 0] += 1
            guard state == "all" || state == bucket else { continue }
            out.append(["id": r.str("id") ?? "", "doi": r.str("doi") ?? "", "title": title, "authors": r.str("authors") ?? "", "journal": r.str("journal") ?? "",
                        "year": r.int("year") ?? 0, "published": r.str("published") ?? "", "abstract": r.str("abstract") ?? "", "url": r.str("url") ?? "", "oa_url": r.str("oa_url") ?? "",
                        "sources": sids.map { ["id": $0, "label": names[$0] ?? ""] }, "first_seen": r.str("first_seen") ?? "", "state": st, "state_at": r.str("state_at") as Any? ?? NSNull(),
                        "library_id": inLib as Any? ?? NSNull()])
        }
        let page = Array(out.dropFirst(offset).prefix(limit))
        return ["state": state, "total": out.count, "offset": offset, "items": page, "counts": counts]
    }
    func mark(_ body: PJ) throws -> Int {
        guard let st = body.get("state").string, Self.states.contains(st) else { throw ApiError(400, "state 只能是 " + Self.states.joined(separator: "、")) }
        guard let a = body.get("ids").array, !a.isEmpty, a.count <= 500 else { throw ApiError(400, "ids 必须是列表，1 到 500 个") }
        let ids = a.compactMap { $0.string }
        guard ids.count == a.count else { throw ApiError(400, "ids 里必须都是文字") }
        return try db.tx {
            var n = 0
            for id in ids { n += try db.run("UPDATE feed_items SET state=?, state_at=? WHERE id=?", [st, CoreTime.nowISO(), id]) }
            return n
        }
    }
    func status() throws -> [String: Any] {
        let b = busy
        let c = try items(state: "new", source: "", since: "", q: "", limit: 0, offset: 0)["counts"] ?? [:]
        return ["running": b.0, "stage": b.1, "last_refresh": try db.one("SELECT value FROM meta WHERE key='feeds:last_refresh'")?.str("value") as Any? ?? NSNull(),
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
    func fetched(_ id: String) throws { _ = try db.run("UPDATE feed_items SET state='fetched', state_at=? WHERE id=?", [CoreTime.nowISO(), id]) }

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

    // ---------- 定时（S2）：启动后过一会儿抓一次，之后每 20 小时一次；替身和开发实例不自动抓 ----------
    func startTimer() {
        guard !fake, !core.dev || PreviewServices.runningNext else { return }
        let t = Thread { [weak self] in
            Thread.sleep(forTimeInterval: 45)
            while let me = self {
                let due: Bool = (try? me.core.sync {
                    guard (try me.db.one("SELECT count(*) AS n FROM feed_sources")?.int("n") ?? 0) > 0 else { return false }
                    guard let last = try me.db.one("SELECT value FROM meta WHERE key='feeds:last_refresh'")?.str("value"), let d = ISO8601DateFormatter().date(from: last) else { return true }
                    return Date().timeIntervalSince(d) > 20 * 3_600
                }) ?? false
                if due { _ = try? me.refresh(only: nil) }
                Thread.sleep(forTimeInterval: 1_800)
            }
        }
        t.name = "feeds-timer"; t.stackSize = 1 << 20; t.start()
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
            return ok("{\"message\":{\"items\":[{\"DOI\":\"10.5555/crossref.1\",\"title\":[\"A Crossref fallback record for fixtures\"],\"author\":[{\"given\":\"Cy\",\"family\":\"Backup\"}],\"container-title\":[\"Journal of Fallbacks\"],\"issued\":{\"date-parts\":[[2026,11,5]]},\"abstract\":\"<jats:p>Fallback <jats:italic>abstract</jats:italic>.</jats:p>\",\"URL\":\"https://doi.org/10.5555/crossref.1\"}]}}")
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
        feeds.startTimer()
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
            return try core.sync { try feeds.deleteSource(id, purge: purge); return json(["deleted": id]) }
        }
        b.register("POST", "feeds/refresh") { req, _ in
            let body = try req.docsJSON(), only = body.get("source").string
            if body.get("wait").isTrue { return json(try feeds.refresh(only: only)) }
            if feeds.busy.0 { throw ApiError(409, "正在更新，请稍候") }
            Thread.detachNewThread { _ = try? feeds.refresh(only: only) }
            return json(["started": true])
        }
        b.register("GET", "feeds/status") { _, _ in try core.sync { json(try feeds.status()) } }
        b.register("GET", "feeds/items") { req, _ in
            let q = req.query
            let since = q["since"] ?? ""
            guard since.isEmpty || since.range(of: "^\\d{4}-\\d{2}-\\d{2}$", options: .regularExpression) != nil else { throw ApiError(400, "since 的格式应为 2026-01-31") }
            let limit = min(200, max(0, Int(q["limit"] ?? "") ?? 50)), offset = max(0, Int(q["offset"] ?? "") ?? 0)
            return try core.sync { json(try feeds.items(state: q["state"] ?? "new", source: q["source"] ?? "", since: since, q: q["q"] ?? "", limit: limit, offset: offset)) }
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
            try core.sync { try feeds.fetched(id) }
            return json(out)
        }
        b.register("GET", "feeds/wanted/export") { _, _ in try core.sync { json(try feeds.wantedExport()) } }
    }
}
