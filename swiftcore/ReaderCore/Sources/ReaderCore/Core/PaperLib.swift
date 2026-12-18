import Foundation

// 照 v2dev/paperlib.py 的 PaperLib：只读书库。索引、分面、列表与搜索、单篇详情、找引用。
// 书库的错误照 PaperLibError → ApiError（状态码、话、附加字段都一样）。

struct PLPaper {
    var id = "", title = "", titleZh = "", authors = "", journal = ""
    var source = ""               // 列表里那一行「出处」，按类型给（PaperLib.sourceLine）
    var year = 0
    var type = "", typeLabel = ""
    var tags: [String] = [], methodTags: [String] = [], projects: [String] = []
    var doi = ""
    var added = ""                // 进书库的时间（library.db 的 created_at，ISO 写法）；没有就是空（A8）
    var parent = ""               // 章节所属的书的库 id（K4）
    var chapterIdx = -1           // 在书里是第几章，从 0 起；-1＝不知道
    var hasPdf = false, hasFulltext = false, hasSummary = false, hasNotes = false, hasClaims = false, hasCitations = false, hasBilingual = false, anon = false

    func has(_ flag: String) -> Bool {
        switch flag {
        case "pdf": return hasPdf
        case "fulltext": return hasFulltext
        case "summary": return hasSummary
        case "notes": return hasNotes
        case "claims": return hasClaims
        case "bilingual": return hasBilingual
        default: return false
        }
    }
    var json: [String: Any] {
        ["id": id, "title": title, "title_zh": titleZh, "authors": authors, "journal": journal, "source_line": source, "year": year, "type": type, "type_label": typeLabel, "tags": tags,
         "method_tags": methodTags, "projects": projects, "doi": doi, "has_pdf": hasPdf, "has_fulltext": hasFulltext, "has_summary": hasSummary, "has_notes": hasNotes,
         "has_claims": hasClaims, "has_citations": hasCitations, "has_bilingual": hasBilingual, "anon": anon, "parent": parent, "chapter_idx": chapterIdx, "added": added]
    }
    init() {}
    // 磁盘上那份索引里的一篇（Python 写的也认）
    init?(json o: [String: Any]) {
        guard let i = o["id"] as? String else { return nil }
        func s(_ k: String) -> String { o[k] as? String ?? "" }
        func b(_ k: String) -> Bool { (o[k] as? NSNumber)?.boolValue ?? false }
        func l(_ k: String) -> [String] { (o[k] as? [Any])?.compactMap { $0 as? String } ?? [] }
        id = i; title = s("title"); titleZh = s("title_zh"); authors = s("authors"); journal = s("journal"); source = s("source_line"); year = (o["year"] as? NSNumber)?.intValue ?? 0
        type = s("type"); typeLabel = s("type_label"); tags = l("tags"); methodTags = l("method_tags"); projects = l("projects"); doi = s("doi")
        hasPdf = b("has_pdf"); hasFulltext = b("has_fulltext"); hasSummary = b("has_summary"); hasNotes = b("has_notes"); hasClaims = b("has_claims")
        hasCitations = b("has_citations"); hasBilingual = b("has_bilingual"); anon = b("anon")
        parent = s("parent"); chapterIdx = (o["chapter_idx"] as? NSNumber)?.intValue ?? -1; added = s("added")
    }
}

// 列表的筛选条件（请求里的 filters，加上服务按阅读状态算好的库 id 集合）
struct PLFilters {
    var raw = PLJSONObj()
    var ids: Set<String>?
    var notIds: Set<String>?
    var isEmpty: Bool { raw.keys.isEmpty && ids == nil && notIds == nil }
}

// 记数并保留第一次出现的顺序（collections.Counter）
struct PLCounter {
    var keys: [String] = []
    var counts: [String: Int] = [:]
    mutating func add(_ k: String) { if counts[k] == nil { keys.append(k) }; counts[k, default: 0] += 1 }
    var dict: [String: Int] { counts }
}

final class PaperLib: @unchecked Sendable {
    static let defaultRoot = "~/Library/Mobile Documents/com~apple~CloudDocs/Paper_Library"
    static let indexTTL: Double = 600
    static let indexVersion = 6
    // 按类型给出列表里那一行「出处」：期刊论文＝期刊名；书＝出版社，没有就写「书」；书的章节＝《书名》第 N 章。
    // chapterIdx 是拆书时从 0 起的次序；题名是「Part …」的不是章，不写第几章。
    static func sourceLine(type: String, journal: String, publisher: String, bookTitle: String, chapterIdx: Int?, title: String) -> String {
        switch type {
        case "book": return !publisher.isEmpty ? publisher : (!journal.isEmpty ? journal : "书")
        case "book_chapter":
            var b = PLPy.strip(bookTitle.isEmpty ? journal : bookTitle)
            for lead in ["收於", "收于", "載於", "载于", "In: ", "In "] where b.hasPrefix(lead) { b = PLPy.strip(String(b.dropFirst(lead.count))); break }
            guard !b.isEmpty else { return "书的章节" }
            let part = title.lowercased().hasPrefix("part ")
            return "《" + b + "》" + (chapterIdx.map { part ? "" : "第 \($0 + 1) 章" } ?? "")
        default: return journal
        }
    }
    static func chapterIdx(_ v: PLJSON) -> Int? { if case .int(let n) = v, n >= 0, n < 2000 { return Int(n) }; return nil }
    static let typeLabel: [String: String] = ["journal_article": "期刊论文", "article": "论文", "book_chapter": "书章", "book": "专著", "fragment": "片段", "supplement": "补充材料",
                                              "expression-of-concern": "关注声明", "working_paper": "工作论文", "thesis": "学位论文", "report": "报告", "untyped": "未分类"]

    let root: String              // 已经展开 ~
    let cacheDir: String?
    let products: LocalProducts?
    private let lock = NSRecursiveLock()
    private var cached: Index?
    private var rebuilding = false
    let zhLock = NSLock()               // 中文检索那份索引的状态（PaperLibZh.swift）
    let zhState = ZhIndexState()

    final class Index {
        var builtAt: Double, signature: Signature, papers: [PLPaper], byId: [String: PLPaper], checkedAt: Double = 0
        init(builtAt: Double, signature: Signature, papers: [PLPaper]) {
            self.builtAt = builtAt; self.signature = signature; self.papers = papers
            var m: [String: PLPaper] = [:]
            for p in papers { m[p.id] = p }
            byId = m
        }
    }
    struct Signature: Equatable {
        var root: String, dirs: Int, db: [Int]?
        var json: [String: Any] { ["v": PaperLib.indexVersion, "root": root, "dirs": dirs, "db": db.map { $0 as Any } ?? NSNull()] }
        init(root: String, dirs: Int, db: [Int]?) { self.root = root; self.dirs = dirs; self.db = db }
        init?(json o: [String: Any]) {
            guard (o["v"] as? NSNumber)?.intValue == PaperLib.indexVersion, let r = o["root"] as? String, let d = (o["dirs"] as? NSNumber)?.intValue else { return nil }
            root = r; dirs = d; db = (o["db"] as? [NSNumber])?.map { $0.intValue }
        }
    }

    init(root: String, cacheDir: String?, localData: URL? = nil) {
        products = localData.map { LocalProducts(data: $0, library: root) }
        self.root = (root as NSString).expandingTildeInPath
        self.cacheDir = cacheDir
    }

    // MARK: 基本
    var papersDir: String { root + "/papers" }
    var dbPath: String { root + "/library.db" }
    func available() -> Bool { PLFile.isDir(papersDir) }
    func status() -> [String: Any] {
        let ok = available()
        return ["available": ok, "root": root, "has_db": ok && PLFile.isFile(dbPath), "reason": ok ? NSNull() as Any : "找不到 Paper Library 的 papers 文件夹" as Any]
    }
    // ID_RE.match：^[A-Za-z0-9][A-Za-z0-9_.-]{0,159}$（Python 的 $ 也认结尾的一个换行）
    static func idOK(_ s: String) -> Bool {
        var u = Array(s.unicodeScalars)
        if u.last == "\n" { u.removeLast() }
        guard let f = u.first, u.count <= 160, PLPy.isAsciiLetter(f) || PLPy.isAsciiDigit(f) else { return false }
        return u.dropFirst().allSatisfy { PLPy.isAsciiLetter($0) || PLPy.isAsciiDigit($0) || $0 == "_" || $0 == "." || $0 == "-" }
    }
    func paperDir(_ id: String) throws -> String {
        guard Self.idOK(id), !id.contains("..") else { throw ApiError(400, "库 id 的格式不对") }
        let d = papersDir + "/" + id
        guard PLFile.isDir(d) else { throw ApiError(404, "书库里没有这篇文献", ["paper_id": id]) }
        return d
    }
    // 只读打开 library.db；没有或打不开回 nil
    func db() -> PLSQLite? {
        guard PLFile.isFile(dbPath), let c = PLSQLite(path: dbPath), (try? c.all("SELECT 1 FROM papers LIMIT 1")) != nil else { return nil }
        return c
    }

    // MARK: 书目栏位的整理
    static func str(_ v: PLJSON) -> String {
        switch v {
        case .str(let s): return PLPy.strip(s)
        case .int, .big, .float: return v.numberText ?? ""
        case .arr(let a): return a.map { str($0) }.filter { !$0.isEmpty }.joined(separator: ", ")
        default: return ""
        }
    }
    static func strList(_ v: PLJSON) -> [String] {
        if case .arr(let a) = v { return a.filter { !$0.isDict && !$0.isList }.map { str($0) }.filter { !$0.isEmpty } }
        if case .str(let raw) = v, !PLPy.isBlank(raw) {
            let s = PLPy.strip(raw)
            if s.hasPrefix("["), let parsed = PLJSONParser.parse(s) { return strList(parsed) }
            return [s]
        }
        return []
    }
    static func authors(_ v: PLJSON) -> String {
        if case .arr(let a) = v { return a.map { str($0) }.filter { !$0.isEmpty }.joined(separator: ", ") }
        var s = str(v)
        if s.contains("|") || s.contains(";") || s.contains("；") {
            var parts: [String] = [], cur = String.UnicodeScalarView()
            for u in s.unicodeScalars { if u == "|" || u == ";" || u == "；" { parts.append(String(cur)); cur = String.UnicodeScalarView() } else { cur.append(u) } }
            parts.append(String(cur))
            s = parts.map { PLPy.strip($0) }.filter { !$0.isEmpty }.joined(separator: ", ")
        }
        return s
    }
    static func year(_ v: PLJSON) -> Int { PLPy.yearInt(v.truthy ? v.pyStr : "") }

    // MARK: 索引
    func signature() -> Signature {
        let n = PLFile.scan(papersDir).map { $0.filter { $0.isDirNoFollow && !$0.name.hasPrefix(".") }.count } ?? -1
        var db = PLFile.stat(dbPath).map { [Int(PLFile.mtime($0)), Int($0.st_size)] }
        // 普通文件夹作书库（G5）没有 library.db：用 papers 文件夹自己的修改时间，改名换了一篇（数目不变）也能看出来
        if db == nil, root.contains("/folder-library/") { db = PLFile.stat(papersDir).map { [Int(PLFile.mtime($0) * 1000), 0] } }
        if let products, let st = PLFile.stat(products.root.path) { db = (db ?? []) + [Int(PLFile.mtime(st) * 1000)] }
        return Signature(root: root, dirs: n, db: db)
    }
    private func cacheFile() -> String? {
        cacheDir.map { $0 + "/index-" + String(PLSHA1.hex(Array(root.utf8)).prefix(12)) + ".json" }
    }
    private func build() -> Index {
        var rows: [String: [String: PLJSON]] = [:], projects: [String: [String]] = [:]
        if let conn = db() {
            do {
                let cols = Set(try conn.all("PRAGMA table_info(papers)").compactMap { $0["name"]?.string })
                let want = ["paper_id", "doi", "title", "authors", "journal", "year", "tags", "pdf_count", "has_full_text", "has_summary", "has_notes", "created_at"].filter { cols.contains($0) }
                for r in try conn.all("SELECT \(want.joined(separator: ", ")) FROM papers") { if let id = r["paper_id"]?.string { rows[id] = r } }
                if let pp = try? conn.all("SELECT paper_id, project_name FROM paper_projects") {
                    for r in pp { if let id = r["paper_id"]?.string, let name = r["project_name"]?.string { projects[id, default: []].append(name) } }
                }
            } catch { rows = [:] }
        }
        var papers: [PLPaper] = []
        var borrow: [Int] = []          // 自己没有 PDF、记了在书里起止页的章节：书有 PDF 就算有（K3）
        var chapters: [(at: Int, parent: String, book: String, publisher: String, idx: Int?)] = []
        let names = (PLFile.scan(papersDir) ?? []).filter { $0.isDirNoFollow && !$0.name.hasPrefix(".") }.map { $0.name }.sorted { PLPy.less($0, $1) }
        let generated = Set(products.flatMap { PLFile.names($0.root.path) } ?? [])
        for name in names where Self.idOK(name) {
            let folder = papersDir + "/" + name
            let files = (PLFile.names(folder) ?? []).union(generated.contains(name) ? localNames(name) : [])
            var meta = files.contains("meta.json") ? PLFile.json(folder + "/meta.json") ?? .null : .null
            if !meta.isDict { meta = .obj(PLJSONObj()) }
            let row = rows[name] ?? rows[Self.str(meta["paper_id"])] ?? [:]
            func r(_ k: String) -> PLJSON { row[k] ?? .null }
            let kind = Self.str(meta["type"])
            var hasPdf = row.isEmpty ? false : r("pdf_count").truthy
            if !hasPdf, files.contains("pdfs") { hasPdf = Self.hasPDFFile(in: folder) }
            func or(_ a: String...) -> String { a.first { !$0.isEmpty } ?? "" }
            var p = PLPaper()
            p.id = name
            p.title = or(Self.str(meta["title"]), Self.str(meta["title_en"]), Self.str(r("title")), name)
            p.titleZh = or(Self.str(meta["title_zh"]), generated.contains(name) ? localTitle(name) : "")
            p.authors = or(Self.authors(meta["authors"]), Self.authors(r("authors")))
            p.journal = or(Self.str(meta["journal"]), Self.str(meta["venue"]), Self.str(r("journal")))
            let y = Self.year(meta["year"])
            p.year = y != 0 ? y : Self.year(r("year"))
            p.type = kind.isEmpty ? "untyped" : kind
            p.typeLabel = Self.typeLabel[p.type] ?? (kind.isEmpty ? "未分类" : kind.replacingOccurrences(of: "_", with: " "))
            let t = Self.strList(meta["tags"])
            p.tags = t.isEmpty ? Self.strList(r("tags")) : t
            p.methodTags = Self.strList(meta["method_tags"])
            p.projects = projects[name] ?? []
            p.doi = or(Self.str(meta["doi"]), Self.str(r("doi")))
            p.added = Self.str(r("created_at"))
            p.hasPdf = hasPdf
            p.hasFulltext = files.contains("papers_full.json"); p.hasSummary = files.contains("summary.json"); p.hasNotes = files.contains("notes.md")
            p.hasClaims = files.contains("claims.json"); p.hasCitations = files.contains("citations.json")
            p.hasBilingual = files.contains { PLPy.hasPrefix($0, "bilingual") && PLPy.hasSuffix($0, ".md") }
            p.anon = name.hasPrefix("0000_")
            p.parent = Self.str(meta["parent_book_id"]); p.chapterIdx = Self.chapterIdx(meta["chapter_idx"]) ?? -1
            if !hasPdf, !p.parent.isEmpty, case .int = meta["page_start_in_book"], case .int = meta["page_end_in_book"] { borrow.append(papers.count) }
            chapters.append((papers.count, Self.str(meta["parent_book_id"]), Self.str(meta["book_title"]), Self.str(meta["publisher"]), Self.chapterIdx(meta["chapter_idx"])))
            papers.append(p)
        }
        var titles: [String: String] = [:]
        for p in papers where p.type == "book" { titles[p.id] = p.title }
        let withPdf = Set(papers.filter { $0.hasPdf }.map { $0.id })
        for i in borrow where withPdf.contains(papers[i].parent) { papers[i].hasPdf = true }
        for c in chapters {
            let p = papers[c.at]
            let parent = c.parent.isEmpty ? nil : titles[c.parent]
            papers[c.at].source = Self.sourceLine(type: p.type, journal: p.journal, publisher: c.publisher, bookTitle: parent ?? c.book,
                                                  chapterIdx: parent == nil ? nil : c.idx, title: p.title)
        }
        return Index(builtAt: Date().timeIntervalSince1970, signature: signature(), papers: papers)
    }
    static let indexFormat = 4      // 磁盘上那份索引的格式：2＝每篇带所属的书和第几章；3＝带进书库的时间；4＝章节可以借书的 PDF。旧的一份不认，重建
    // 一本书的各章，按书里的次序（K4）
    func chapters(of bookId: String) -> [PLPaper] {
        index().papers.filter { $0.parent == bookId }.sorted { a, b in
            a.chapterIdx != b.chapterIdx ? (a.chapterIdx < 0 ? Int.max : a.chapterIdx) < (b.chapterIdx < 0 ? Int.max : b.chapterIdx) : PLPy.less(a.id, b.id)
        }
    }
    private func save(_ idx: Index) {
        guard let cf = cacheFile(), let dir = cacheDir else { return }
        let obj: [String: Any] = ["v": Self.indexFormat, "built_at": idx.builtAt, "signature": idx.signature.json, "papers": idx.papers.map { $0.json }]
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let tmp = cf + ".\(getpid()).tmp"
        guard FileManager.default.createFile(atPath: tmp, contents: data) else { return }
        if rename(tmp, cf) != 0 { try? FileManager.default.removeItem(atPath: tmp) }
    }
    private func rebuildAsync() {
        lock.lock()
        let skip = rebuilding || !available()
        if !skip { rebuilding = true }
        lock.unlock()
        if skip { return }
        Thread.detachNewThread { [self] in
            let idx = build()
            idx.checkedAt = Date().timeIntervalSince1970
            lock.lock(); cached = idx; rebuilding = false; lock.unlock()
            save(idx)
        }
    }
    // 全库的列表数据（内存里一份、磁盘上一份）。书库变了（签名不同）或 force：当场重建；只是到期：先回旧的，后台重建
    func index(force: Bool = false) -> Index {
        var now = Date().timeIntervalSince1970
        lock.lock()
        let first = cached
        lock.unlock()
        if let idx = first, !force {
            if now - idx.checkedAt < 20 { return idx }
            if idx.signature == signature() {
                idx.checkedAt = now
                if now - idx.builtAt >= Self.indexTTL { rebuildAsync() }
                return idx
            }
        }
        lock.lock(); defer { lock.unlock() }
        now = Date().timeIntervalSince1970
        let sig = signature()
        if let idx = cached, !force, idx.signature == sig { return idx }
        var idx: Index?
        if !force, cached == nil, let cf = cacheFile(), let st = PLFile.stat(cf), st.st_flags & PLFile.dataless == 0, let d = PLFile.bytes(cf),
           let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any], let s = (o["signature"] as? [String: Any]).flatMap({ Signature(json: $0) }), s == sig,
           (o["v"] as? NSNumber)?.intValue == Self.indexFormat,
           let ps = o["papers"] as? [[String: Any]] {
            idx = Index(builtAt: (o["built_at"] as? NSNumber)?.doubleValue ?? 0, signature: s, papers: ps.compactMap { PLPaper(json: $0) })
        }
        if idx == nil {
            idx = available() ? build() : Index(builtAt: now, signature: sig, papers: [])
            save(idx!)
        }
        idx!.checkedAt = now
        cached = idx
        return idx!
    }

    // MARK: 分面
    static func ranked(_ c: PLCounter, limit: Int? = nil) -> [[String: Any]] {
        let rows = c.keys.filter { !$0.isEmpty }.map { (value: $0, count: c.counts[$0] ?? 0, low: PLPy.lower($0)) }
        let sorted = PLPy.sorted(rows) { $0.count != $1.count ? $0.count > $1.count : PLPy.less($0.low, $1.low) }
        let out = sorted.map { ["value": $0.value, "count": $0.count] as [String: Any] }
        if let n = limit, n > 0 { return Array(out.prefix(n)) }
        return out
    }
    func facets(complete: Bool = false) -> [String: Any] {
        let papers = index().papers
        var types = PLCounter(), years = PLCounter(), tags = PLCounter(), methods = PLCounter(), projects = PLCounter(), flags: [String: Int] = [:]
        var labels: [String: String] = [:]
        for p in papers {
            types.add(p.type)
            labels[p.type] = p.typeLabel
            if p.year != 0 { years.add(String(p.year)) }
            p.tags.forEach { tags.add($0) }
            p.methodTags.forEach { methods.add($0) }
            p.projects.forEach { projects.add($0) }
            for k in ["pdf", "fulltext", "summary", "notes", "claims", "bilingual"] where p.has(k) { flags[k, default: 0] += 1 }
            for k in ["bilingual", "summary"] where !p.has(k) { flags["no_" + k, default: 0] += 1 }
        }
        let typeRows = Self.ranked(types).map { r -> [String: Any] in
            var r = r
            let v = r["value"] as? String ?? ""
            r["label"] = labels[v] ?? v
            return r
        }
        let yearRows = PLPy.sorted(Self.ranked(years)) { (Int($0["value"] as? String ?? "") ?? 0) > (Int($1["value"] as? String ?? "") ?? 0) }
        return ["total": papers.count, "types": typeRows, "years": yearRows, "tags": Self.ranked(tags, limit: complete ? nil : 120), "tag_total": tags.keys.count,
                "methods": Self.ranked(methods, limit: complete ? nil : 80), "projects": Self.ranked(projects, limit: complete ? nil : 60), "flags": flags]
    }

    // MARK: 列表、搜索
    static func matches(_ p: PLPaper, _ f: PLFilters) -> Bool {
        matcher(f)(p)
    }
    // Decode each group once per query. Scope, exclusion and search never enter the OR.
    static func matcher(_ f: PLFilters) -> (PLPaper) -> Bool {
        if f.isEmpty { return { _ in true } }
        func get(_ k: String) -> [String] { strList(f.raw.map[k] ?? .null) }
        var groups: [(PLPaper) -> Bool] = []
        let any: Bool
        if case .bool(true)? = f.raw.map["any"] { any = true } else { any = false }
        let t = get("type")
        if !t.isEmpty { groups.append { p in t.contains { PLPy.same($0, p.type) } } }
        let y = Set(get("years"))
        if !y.isEmpty { groups.append { y.contains(String($0.year)) } }
        let all = get("all")
        // applyBrowse already restricts to the one project when a role is selected.
        // Counting it as an alternative would cause every paper in that scope to pass.
        let role = !(f.raw.map["role"]?.string ?? "").isEmpty
        let fields: [(String, KeyPath<PLPaper, [String]>)] = [("tags", \.tags), ("methods", \.methodTags), ("projects", \.projects)]
        for (fk, path) in fields {
            let w = get(fk)
            if w.isEmpty { continue }
            if fk == "projects", role, any { continue }
            let requireAll = all.contains(fk)
            groups.append { p in
                let have = p[keyPath: path]
                let hit: (String) -> Bool = { x in have.contains { PLPy.same($0, x) } }
                return requireAll ? w.allSatisfy(hit) : w.contains(where: hit)
            }
        }
        let flags = get("flags").filter { ["pdf","fulltext","summary","notes","claims","bilingual","no_bilingual","no_summary"].contains($0) }
        if !flags.isEmpty {
            groups.append { p in flags.allSatisfy { flag in
                flag.hasPrefix("no_") ? !p.has(String(flag.dropFirst(3))) : p.has(flag)
            } }
        }
        return { [groups] p in
            if let ids = f.ids, !ids.contains(p.id) { return false }
            if let not = f.notIds, not.contains(p.id) { return false }
            if groups.isEmpty { return true }
            return any ? groups.contains { $0(p) } : groups.allSatisfy { $0(p) }
        }
    }
    static func flagCounts(_ papers: [PLPaper]) -> [String: Int] {
        var flags: [String: Int] = [:]
        for p in papers {
            for k in ["pdf", "fulltext", "summary", "notes", "claims", "bilingual"] where p.has(k) { flags[k, default: 0] += 1 }
            for k in ["bilingual", "summary"] where !p.has(k) { flags["no_" + k, default: 0] += 1 }
        }
        return flags
    }
    static func item(_ p: PLPaper, snippet: String?) -> [String: Any] {
        var out: [String: Any] = ["id": p.id, "title": p.title, "title_zh": p.titleZh, "authors": p.authors, "journal": p.journal, "source_line": p.source, "year": p.year, "type": p.type,
                                  "type_label": p.typeLabel, "doi": p.doi, "anon": p.anon, "has_pdf": p.hasPdf, "has_fulltext": p.hasFulltext, "has_summary": p.hasSummary,
                                  "has_notes": p.hasNotes, "has_claims": p.hasClaims, "has_bilingual": p.hasBilingual]
        out["tags"] = Array(p.tags.prefix(6)); out["projects"] = Array(p.projects.prefix(3))
        if !p.added.isEmpty { out["added"] = String(p.added.prefix(10)) }
        if let s = snippet, !s.isEmpty { out["snippet"] = s }
        return out
    }
    static func sortRows(_ rows: [PLPaper], _ sort: String) -> [PLPaper] {
        let keyed = rows.map { (p: $0, low: PLPy.lower($0.title)) }
        let out: [(p: PLPaper, low: String)]
        switch sort {
        case "year_asc":
            out = PLPy.sorted(keyed) { a, b in
                let ya = a.p.year == 0 ? 9999 : a.p.year, yb = b.p.year == 0 ? 9999 : b.p.year
                return ya != yb ? ya < yb : PLPy.less(a.low, b.low)
            }
        case "chapter":     // 书在前，各章按书里的次序（A6：按书浏览时用）
            out = PLPy.sorted(keyed) { a, b in
                let ia = a.p.parent.isEmpty ? -1 : (a.p.chapterIdx < 0 ? Int.max : a.p.chapterIdx), ib = b.p.parent.isEmpty ? -1 : (b.p.chapterIdx < 0 ? Int.max : b.p.chapterIdx)
                return ia != ib ? ia < ib : PLPy.less(a.p.id, b.p.id)
            }
        case "added":       // 新进书库的在前；没有时间的排最后
            out = PLPy.sorted(keyed) { a, b in a.p.added != b.p.added ? a.p.added > b.p.added : PLPy.less(a.low, b.low) }
        case "title":
            out = PLPy.sorted(keyed) { a, b in
                if !PLPy.same(a.low, b.low) { return PLPy.less(a.low, b.low) }
                return -a.p.year < -b.p.year
            }
        default:
            out = PLPy.sorted(keyed) { a, b in a.p.year != b.p.year ? a.p.year > b.p.year : PLPy.less(a.low, b.low) }
        }
        return out.map { $0.p }
    }
    // re.findall(r"[^\s\"'()*:^{}\[\]~+\-]+", q)
    static func ftsTerms(_ q: String) -> [String] {
        let stop = Set("\"'()*:^{}[]~+-".unicodeScalars)
        var out: [String] = [], cur = String.UnicodeScalarView()
        for u in q.unicodeScalars {
            if PLPy.isSpace(u) || stop.contains(u) { if !cur.isEmpty { out.append(String(cur)); cur = String.UnicodeScalarView() } } else { cur.append(u) }
        }
        if !cur.isEmpty { out.append(String(cur)) }
        return out
    }
    static func ftsQuote(_ t: String) -> String { "\"" + t.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
    // library.db 的 papers_fts：[(库 id, 摘录)]（依相关度）；数据库不能用回 nil
    func fts(_ q: String, limit: Int, snippets: Bool) -> [(String, String?)]? {
        let terms = Self.ftsTerms(q)
        if terms.isEmpty { return [] }
        guard let conn = db() else { return nil }
        var out: [(String, String?)] = []
        for joiner in [" AND ", " OR "] {
            var parts = terms.prefix(16).map { Self.ftsQuote($0) }
            if !PLPy.hasCJK(parts[parts.count - 1]) { parts[parts.count - 1] += "*" }
            let match = parts.joined(separator: joiner)
            let col = snippets ? "snippet(papers_fts, -1, '[[', ']]', '…', 14)" : "NULL"
            let rows = (try? conn.all("SELECT paper_id, \(col) AS snip FROM papers_fts WHERE papers_fts MATCH ? ORDER BY rank LIMIT ?", [match, limit])) ?? []
            out = rows.map { ($0["paper_id"]?.string ?? "", $0["snip"]?.string) }
            if !out.isEmpty || terms.count == 1 { break }
        }
        return out
    }
    func list(q rawQ: String, filters: PLFilters, limit rawLimit: Int, offset rawOffset: Int, sort: String, brief: Bool, snippets: Bool) -> [String: Any] {
        let idx = index()
        let limit = max(1, min(rawLimit == 0 ? 60 : rawLimit, 200)), offset = max(0, rawOffset)
        let q = PLPy.prefix(PLPy.strip(rawQ).precomposedStringWithCanonicalMapping, 300)
        var rows: [PLPaper] = [], snips: [String: String] = [:], mode = "list"
        let matches = Self.matcher(filters)
        if q.isEmpty {
            rows = Self.sortRows(idx.papers.filter(matches), sort)
        } else {
            var seen = Set<String>()
            // 搜索词里有汉字：走阅读器自己的中文索引（简繁互通、汉字逐字对）；它还不能用时照旧
            let zhIds = PLPy.hasCJK(q) ? zhSearch(q, limit: 400) : nil
            let hits = zhIds.map { $0.map { ($0, String?.none) } } ?? fts(q, limit: 400, snippets: snippets)
            mode = zhIds != nil ? "zh" : hits != nil ? "fts" : "substring"
            for (pid, snip) in hits ?? [] {
                if let p = idx.byId[pid], !seen.contains(pid), matches(p) {
                    seen.insert(pid)
                    rows.append(p)
                    if let s = snip { snips[pid] = s }
                }
            }
            // 题名、作者、库 id 的子字符串
            let zh = zhIds != nil
            let words = PLPy.words(zh ? ZhFold.fold(PLPy.lower(q)) : PLPy.lower(q))
            for p in idx.papers {
                if seen.contains(p.id) || !matches(p) { continue }
                var hay = PLPy.lower([p.title, p.titleZh, p.authors, p.id, p.journal].joined(separator: " "))
                if zh { hay = ZhFold.fold(hay) }
                if words.allSatisfy({ PLPy.contains(hay, $0) }) { seen.insert(p.id); rows.append(p) }
            }
            if ["year_asc", "title", "year_desc", "added"].contains(sort) { rows = Self.sortRows(rows, sort == "year_desc" ? "" : sort) }
        }
        var out: [String: Any] = ["total": rows.count, "query": q, "mode": mode, "flags": Self.flagCounts(rows)]
        if brief {
            out["items"] = rows.map { ["id": $0.id, "has_pdf": $0.hasPdf, "has_bilingual": $0.hasBilingual, "has_summary": $0.hasSummary] as [String: Any] }
        } else {
            let page = offset < rows.count ? Array(rows[offset..<min(rows.count, offset + limit)]) : []
            if snippets, mode == "zh" { snips = zhSnippets(page.map { $0.id }, q) }
            out["items"] = page.map { Self.item($0, snippet: snips[$0.id]) }
        }
        return out
    }

    // MARK: 书的章节（K3）
    // 拆出来的章节条目自己不带 PDF，PDF 在整本书的条目下，章节只记了在书里的起止页（从 1 数的 PDF 页）。
    // 这里回 (书的 PDF, 起, 止)；条目不是这种章节、书没有 PDF、页码不对的回 nil。
    func chapterSource(_ id: String, dir: String? = nil) -> (pdf: String, from: Int, to: Int)? {
        guard let d = dir ?? (try? paperDir(id)), let meta = PLFile.json(d + "/meta.json"), meta.isDict else { return nil }
        let book = Self.str(meta["parent_book_id"])
        guard !book.isEmpty, book != id, case .int(let a) = meta["page_start_in_book"], case .int(let b) = meta["page_end_in_book"], a >= 1, b >= a, b - a < 400,
              let bd = try? paperDir(book), PLFile.isDir(bd + "/pdfs"), let pdf = try? pdfPath(book) else { return nil }
        return (pdf, Int(a), Int(b))
    }
    // 这一章的 PDF：从书的 PDF 里取出那几页另存一份，放在阅读器的缓存目录（不写书库）。书的 PDF 换了、页码改了会重做。
    // 书的 PDF 还在 iCloud 没下载时不做，回书的 PDF 的路径（调用的地方会照「在 iCloud」处理）。
    func chapterPDF(_ id: String, dir: String? = nil) -> String? {
        guard let src = chapterSource(id, dir: dir), let cache = cacheDir, let st = PLFile.stat(src.pdf) else { return nil }
        if st.st_flags & PLFile.dataless != 0 { return src.pdf }
        let folder = cache + "/chapter-pdf"
        let out = folder + "/" + id + "-p\(src.from)-\(src.to)-\(Int(PLFile.mtime(st)))-\(Int(st.st_size)).pdf"
        if PLFile.isFile(out) { return out }
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        guard PLChapterPDF.slice(src.pdf, from: src.from, to: src.to, out: out) else { return nil }
        // 同一章旧的几份（书的 PDF 换过、页码改过）清掉
        for n in (PLFile.names(folder) ?? []) where n.hasPrefix(id + "-p") && folder + "/" + n != out { try? FileManager.default.removeItem(atPath: folder + "/" + n) }
        return out
    }

    // MARK: 多份 PDF（R4）
    // 这篇 pdfs/ 里不同的几份。指向别的文件的链接不算（书库的 latest.pdf 多是指向某一份的链接）；内容大小与另一份相同的 latest.pdf 也不算。
    // 每份：name、size、current（现在默认用的那份）、label／source／date（meta.versions 里对得上的那条）。只有一份或没有时也照样回。
    func pdfVersions(_ id: String) throws -> [[String: Any]] {
        let d = try paperDir(id)
        let all = (PLFile.scan(d + "/pdfs") ?? []).filter { $0.isFile && PLPy.hasSuffix($0.name.lowercased(), ".pdf") && !$0.name.hasPrefix(".") }
        var real: [(name: String, path: String, size: Int64, mtime: Double)] = []
        var links: [String: String] = [:]          // 链接的名字 → 指向的文件名
        for e in all {
            var ls = stat()
            guard lstat(e.path, &ls) == 0 else { continue }
            if ls.st_mode & S_IFMT == S_IFLNK {
                let t = try? FileManager.default.destinationOfSymbolicLink(atPath: e.path)
                // 指向 pdfs 文件夹外面的链接（普通文件夹作书库，G5）是一份真正的 PDF；文件夹里面互指的（latest.pdf）只是别名
                if let t, t.hasPrefix("/"), (t as NSString).deletingLastPathComponent != d + "/pdfs", let st = PLFile.stat(e.path) {
                    real.append((e.name, e.path, Int64(st.st_size), PLFile.mtime(st)))
                    continue
                }
                if let t { links[e.name] = PLFile.basename(t) }
                continue
            }
            real.append((e.name, e.path, Int64(ls.st_size), PLFile.mtime(ls)))
        }
        let sizes = Dictionary(grouping: real, by: { $0.size })
        real.removeAll { $0.name.lowercased() == "latest.pdf" && (sizes[$0.size]?.count ?? 0) > 1 }
        var current = try pdfPath(id).map { PLFile.basename($0) } ?? ""
        if let t = links[current] { current = t }
        var notes: [String: PLJSON] = [:]
        if let meta = PLFile.json(d + "/meta.json"), meta.isDict, let versions = meta["versions"].array {
            for v in versions where v.isDict { let label = Self.str(v["label"]); if !label.isEmpty { notes[label + ".pdf"] = v } }
        }
        real.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return real.map { r in
            let v = notes[r.name]
            func s(_ keys: String...) -> Any { for k in keys { let t = v.map { Self.str($0[k]) } ?? ""; if !t.isEmpty { return t } }; return NSNull() }
            return ["name": r.name, "size": NSNumber(value: r.size), "current": r.name == current,
                    "label": s("label"), "source": s("source_url", "source"), "date": s("downloaded_at", "imported_at")]
        }
    }
    // 指定的那一份的路径；名字不在 pdfVersions 里的回 nil（不让路径带出别的文件）
    func pdfVersionPath(_ id: String, _ name: String) throws -> String? {
        guard try pdfVersions(id).contains(where: { $0["name"] as? String == name }) else { return nil }
        return try paperDir(id) + "/pdfs/" + name
    }

    // MARK: 单篇
    // A book or article may already have a PDF before the catalog's pdf_count catches up.
    private static func pdfEntry(_ entry: PLFile.Entry) -> Bool {
        entry.isFile && !entry.name.hasPrefix(".") && PLPy.hasSuffix(entry.name.lowercased(), ".pdf")
    }
    static func hasPDFFile(in folder: String) -> Bool {
        PLFile.scan(folder + "/pdfs")?.contains(where: pdfEntry) ?? false
    }
    // 这篇的 PDF（全文是从哪个抽的就用哪个；否则 meta.versions 最后一个有文件的；否则修改时间最新的）。没有回 nil
    func pdfPath(_ id: String) throws -> String? {
        let d = try paperDir(id)
        let all = PLFile.scan(d + "/pdfs") ?? []
        let pdfs = all.filter(Self.pdfEntry)
        if pdfs.isEmpty { return chapterPDF(id, dir: d) }
        if pdfs.count == 1 { return pdfs[0].path }
        let full = PLFile.json(d + "/papers_full.json")
        let src = full.map { $0.isDict ? Self.str($0["source_pdf"]) : "" } ?? ""
        let versions = PLFile.json(d + "/meta.json").flatMap { $0.isDict ? $0["versions"].array : nil } ?? []
        let choices = versions.filter(\.isDict).map { (label: Self.str($0["label"]), file: Self.str($0["file"])) }
        return ReaderSharedMedia.preferredPDF(pdfs.map { URL(fileURLWithPath: $0.path) }, source: src, versions: choices)?.path
    }
    static let bilingualMd = PLRe("bilingual.*\\.md", i: true)
    static let bilingualHtml = PLRe("bilingual.*\\.html", i: true)
    // 最新的 bilingual*.md（照名字排序取最后一个）
    func bilingualFile(_ id: String) throws -> String? {
        let d = try paperDir(id)
        for path in [products?.existing(id), d].compactMap({ $0 }) {
            guard let all = PLFile.scan(path) else { continue }
            let names = all.filter { $0.isFile && Self.bilingualMd.fullmatch($0.name) != nil }.map { $0.name }
            for name in names.sorted(by: PLPy.less).reversed() {
                let file = path + "/" + name
                if path == d || compatibleProduct(file, id: id) { return file }
            }
        }
        return nil
    }
    struct Detail {
        var json: [String: Any]
        var title: String, authors: String, journal: String, year: Int, doi: String
        var pdfName: String?, bilingualMd: String?, hasSummary: Bool
    }
    func detail(_ id: String) throws -> Detail {
        let d = try paperDir(id)
        let files = (PLFile.names(d) ?? []).union(localNames(id))
        let p = index().byId[id]
        var meta = PLFile.json(d + "/meta.json") ?? .null
        if !meta.isDict { meta = .obj(PLJSONObj()) }
        let pdf = try pdfPath(id).map { PLFile.basename($0) }
        let bil = try bilingualFile(id).map { PLFile.basename($0) }
        func or(_ a: String?...) -> String { a.compactMap { $0 }.first { !$0.isEmpty } ?? "" }
        let kind = or(Self.str(meta["type"]), p?.type, "untyped")
        let title = or(Self.str(meta["title"]), Self.str(meta["title_en"]), p?.title, id)
        let authors = or(Self.authors(meta["authors"]), p?.authors)
        let journal = or(Self.str(meta["journal"]), Self.str(meta["venue"]), p?.journal)
        let y = Self.year(meta["year"])
        let year = y != 0 ? y : (p?.year ?? 0)
        let doi = or(Self.str(meta["doi"]), p?.doi)
        let parentId = Self.str(meta["parent_book_id"])
        let parent = parentId.isEmpty ? nil : index().byId[parentId]?.title
        let source = Self.sourceLine(type: kind, journal: journal, publisher: Self.str(meta["publisher"]), bookTitle: parent ?? Self.str(meta["book_title"]),
                                     chapterIdx: parent == nil ? nil : Self.chapterIdx(meta["chapter_idx"]), title: title)
        let html = files.sorted { PLPy.less($0, $1) }.first { Self.bilingualHtml.fullmatch($0) != nil }
        let fileInfo: [String: Any] = [
            "pdf": pdf ?? NSNull() as Any, "fulltext": files.contains("papers_full.json"), "summary": files.contains("summary.json"), "summary_html": files.contains("summary.html"),
            "claims": files.contains("claims.json"), "citations": files.contains("citations.json"), "notes": files.contains("notes.md"),
            "bilingual_md": bil ?? NSNull() as Any, "bilingual_html": html ?? NSNull() as Any]
        let json: [String: Any] = [
            "id": id, "title": title, "title_zh": or(Self.str(meta["title_zh"]), localTitle(id), p?.titleZh), "authors": authors, "journal": journal, "source_line": source, "year": year,
            "parent_book_id": parentId,
            "volume": Self.str(meta["volume"]), "issue": Self.str(meta["issue"]), "pages": Self.str(meta["pages"]), "doi": doi,
            "type": kind, "type_label": Self.typeLabel[kind] ?? kind.replacingOccurrences(of: "_", with: " "),
            "tags": Self.strList(meta["tags"]), "projects": p?.projects ?? [], "anon": id.hasPrefix("0000_"), "files": fileInfo, "folder": d]
        return Detail(json: json, title: title, authors: authors, journal: journal, year: year, doi: doi, pdfName: pdf, bilingualMd: bil, hasSummary: files.contains("summary.json"))
    }
    // 书库的 notes.md（只读显示）。没有回空字符串
    func notesText(_ id: String, limit: Int = 400_000) throws -> String {
        let d = try paperDir(id)
        return PLFile.textReplace(d + "/notes.md").map { PLPy.prefix($0, limit) } ?? ""
    }

    // MARK: 找引用
    static let citeStop: Set<String> = Set("""
        a about above after again against all am an and any are as at be because been before being below between both but by \
        can could did do does doing down during each few for from further had has have having he her here hers herself him himself his how i if \
        in into is it its itself just me more most my myself no nor not now of off on once only or other our ours ourselves out over own same she \
        should so some such than that the their theirs them themselves then there these they this those through to too under until up very was we \
        were what when where which while who whom why will with would you your yours yourself yourselves also may might must shall using used use \
        however thus therefore whereas whether within without across among upon via per et al e g cf vs
        """.split(separator: " ").map(String.init))
    // [A-Za-z][A-Za-z0-9'’-]{1,} 的各个匹配
    static func citeTokens(_ s: String) -> [String] {
        let u = Array(s.unicodeScalars)
        func tail(_ c: Unicode.Scalar) -> Bool { PLPy.isAsciiLetter(c) || PLPy.isAsciiDigit(c) || c == "'" || c == "’" || c == "-" }
        var out: [String] = [], i = 0
        while i < u.count {
            if PLPy.isAsciiLetter(u[i]) {
                var j = i + 1
                while j < u.count, tail(u[j]) { j += 1 }
                if j - i >= 2 { out.append(PLPy.str(u[i..<j])); i = j; continue }
            }
            i += 1
        }
        return out
    }
    func cite(_ query: String, limit rawLimit: Int, exclude: String) -> [String: Any] {
        let limit = max(1, min(rawLimit == 0 ? 10 : rawLimit, 30))
        var terms: [String] = [], seen = Set<String>()
        for tok in Self.citeTokens(query) {
            let raw = PLPy.strip(tok, chars: "'-")
            let t = raw.lowercased()
            let upper = raw.unicodeScalars.contains { $0.value >= 0x41 && $0.value <= 0x5A } && !raw.unicodeScalars.contains { $0.value >= 0x61 && $0.value <= 0x7A }
            if t.isEmpty || seen.contains(t) || Self.citeStop.contains(t) || (PLPy.len(t) < 3 && !(PLPy.len(raw) >= 2 && upper)) { continue }
            seen.insert(t)
            terms.append(t)
            if terms.count >= 24 { break }
        }
        if terms.isEmpty { return ["items": [Any](), "terms": [Any](), "note": "这句话里没有可检索的英文词（书库的全文索引是英文）"] }
        guard let conn = db() else { return ["items": [Any](), "terms": terms, "note": "找不到书库的索引（library.db）"] }
        let rows: [[String: PLJSON]]
        do {
            rows = try conn.all("SELECT c.paper_id, c.section_name, c.page_start, c.page_end, c.text FROM chunks_fts f JOIN chunks c ON c.chunk_id = f.chunk_id "
                                + "WHERE chunks_fts MATCH ? ORDER BY f.rank LIMIT ?", [terms.map { Self.ftsQuote($0) }.joined(separator: " OR "), limit * 8])
        } catch let e as PLSQLite.Failure {
            return ["items": [Any](), "terms": terms, "note": "书库的全文索引不能用：" + e.message]
        } catch { return ["items": [Any](), "terms": terms, "note": "书库的全文索引不能用：\(error)"] }
        let byId = index().byId
        var items: [[String: Any]] = [], used = Set<String>()
        for r in rows {
            let pid = r["paper_id"]?.string ?? ""
            if pid == exclude || used.contains(pid) { continue }
            used.insert(pid)
            let p = byId[pid]
            func orEmpty(_ s: String?) -> String { s ?? "" }
            items.append(["paper_id": pid, "title": (p?.title).flatMap { $0.isEmpty ? nil : $0 } ?? pid, "authors": orEmpty(p?.authors), "year": p?.year ?? 0, "journal": orEmpty(p?.journal), "source_line": orEmpty(p?.source),
                          "section": r["section_name"]?.string ?? "", "page": (r["page_start"] ?? .null).any, "page_end": (r["page_end"] ?? .null).any,
                          "quote": Self.trimQuote(r["text"]?.string ?? "", terms), "has_pdf": p?.hasPdf ?? false])
            if items.count >= limit { break }
        }
        return ["items": items, "terms": terms, "note": NSNull()]
    }
    static func find(_ hay: [Unicode.Scalar], _ needle: [Unicode.Scalar], _ lo: Int, _ hi: Int) -> Int {
        let lo = max(0, lo), hi = min(hay.count, hi)
        guard !needle.isEmpty, hi - lo >= needle.count else { return needle.isEmpty && lo <= hi ? lo : -1 }
        var i = lo
        while i + needle.count <= hi {
            if hay[i] == needle[0] {
                var k = 1
                while k < needle.count, hay[i + k] == needle[k] { k += 1 }
                if k == needle.count { return i }
            }
            i += 1
        }
        return -1
    }
    static func rfind(_ hay: [Unicode.Scalar], _ needle: [Unicode.Scalar], _ lo: Int, _ hi: Int) -> Int {
        let lo = max(0, lo), hi = min(hay.count, hi)
        var i = hi - needle.count
        while i >= lo {
            var k = 0
            while k < needle.count, hay[i + k] == needle[k] { k += 1 }
            if k == needle.count { return i }
            i -= 1
        }
        return -1
    }
    static func trimQuote(_ raw: String, _ terms: [String], width: Int = 420) -> String {
        let text = PLPy.strip(PLPy.oneSpace(raw))
        let u = Array(text.unicodeScalars)
        if u.count <= width { return text }
        let low = Array(PLPy.lower(text).unicodeScalars)
        let found = terms.map { find(low, Array($0.unicodeScalars), 0, low.count) }.filter { $0 >= 0 }
        let pos = found.min() ?? 0
        var start = max(0, pos - width / 3)
        let dot: [Unicode.Scalar] = [".", " "]
        let cut = rfind(u, dot, 0, start)
        if cut >= 0, start - cut < 160 { start = cut + 2 }
        var end = min(u.count, start + width)
        let stop = find(u, dot, end - 80, end + 80)
        if stop >= 0 { end = stop + 1 }
        let mid = start < end ? PLPy.strip(PLPy.str(u[start..<end])) : ""
        return (start > 0 ? "…" : "") + mid + (end < u.count ? "…" : "")
    }
}

// SHA-1（文档 id、索引文件名用；不依赖 CryptoKit，手机和电脑都一样）
enum PLSHA1 {
    static func hex(_ message: [UInt8]) -> String {
        var h: [UInt32] = [0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0]
        var m = message
        let bits = UInt64(m.count) * 8
        m.append(0x80)
        while m.count % 64 != 56 { m.append(0) }
        for i in (0..<8).reversed() { m.append(UInt8((bits >> (UInt64(i) * 8)) & 0xFF)) }
        func rot(_ x: UInt32, _ n: UInt32) -> UInt32 { (x << n) | (x >> (32 - n)) }
        for chunk in stride(from: 0, to: m.count, by: 64) {
            var w = [UInt32](repeating: 0, count: 80)
            for i in 0..<16 { w[i] = UInt32(m[chunk + i * 4]) << 24 | UInt32(m[chunk + i * 4 + 1]) << 16 | UInt32(m[chunk + i * 4 + 2]) << 8 | UInt32(m[chunk + i * 4 + 3]) }
            for i in 16..<80 { w[i] = rot(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1) }
            var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4]
            for i in 0..<80 {
                let f: UInt32, k: UInt32
                switch i {
                case 0..<20: f = (b & c) | (~b & d); k = 0x5A827999
                case 20..<40: f = b ^ c ^ d; k = 0x6ED9EBA1
                case 40..<60: f = (b & c) | (b & d) | (c & d); k = 0x8F1BBCDC
                default: f = b ^ c ^ d; k = 0xCA62C1D6
                }
                let t = rot(a, 5) &+ f &+ e &+ k &+ w[i]
                e = d; d = c; c = rot(b, 30); b = a; a = t
            }
            h[0] = h[0] &+ a; h[1] = h[1] &+ b; h[2] = h[2] &+ c; h[3] = h[3] &+ d; h[4] = h[4] &+ e
        }
        return h.map { String(format: "%08x", $0) }.joined()
    }
}
