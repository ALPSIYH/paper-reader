import Foundation
import CoreGraphics

// Paper Library 的读接口（照 v2dev/paperlib_server.py、paperlib.py、paperlib_helpers/、paperlib_build.py 的 work）：
//   GET paperlib/status                书库在不在；facets=1 时带分面
//   GET paperlib/papers                列表与搜索（q、filters、limit、offset、sort、read、brief、snippets）
//   GET paperlib/cite                  一句草稿 → 库里最像的原文片段（q、limit、exclude）
//   GET paperlib/papers/{pid}/export   引文（format=apa｜bibtex）
//   GET paperlib/papers/{pid}/digest   摘要、论断、引文、论文自己的摘要（notes=1 时带 notes.md）
//   GET paperlib/papers/{pid}/work     这篇现在有什么、写摘要会用什么、用量预估
// 书库只读：library.db 用只读方式打开，书库的文件夹里不写任何东西；索引的缓存放在阅读器自己的数据文件夹（paperlib/index-….json）。
// 书库的位置：环境变量 READER_PAPER_LIBRARY，其次配置里的 paper_library_root，其次 SI_LIBRARY_ROOT，最后是默认位置（和 Python 一样）。
// 实现分在同组的 PaperLib*.swift：PaperLib（索引、列表、详情、找引用）、PaperLibDigest、PaperLibExport、PaperLibText、PaperLibSupport。

private func plOrNull(_ v: Any?) -> Any { v ?? NSNull() }

// 书库的一篇文献 ↔ 阅读器的一篇文档（对应记在 reader.db 的 meta 表，键 paperdoc:<文档 id>）
final class PaperDocs: @unchecked Sendable {
    let app: CoreApp
    let lib: PaperLib
    init(app: CoreApp) {
        self.app = app
        let root = PaperDocs.root(app)
        let local = PreviewServices.nextBundle && !FolderLibrary.localIndex(root, data: app.dataDir, folder: FolderLibrary.folder(app))
        lib = PaperLib(root: root, cacheDir: app.dataDir.appendingPathComponent("paperlib").path,
                       localData: local ? app.dataDir : nil)
    }

    // 书库的根在启动后第一次用到时定下来，之后不变（换书库要重新启动）
    private static let rootLock = NSLock()
    private static var roots: [ObjectIdentifier: String] = [:]
    static func root(_ app: CoreApp) -> String {
        rootLock.lock(); defer { rootLock.unlock() }
        if let r = roots[ObjectIdentifier(app)] { return r }
        let r = FolderLibrary.resolveRoot(app)
        roots[ObjectIdentifier(app)] = r
        return r
    }

    struct Mapping { let docId: String; let paperId: String; let linked: Bool }
    // Python 在启动时读一次、之后在内存里维护；这里每次从表里读（同一句 SQL，顺序相同）
    func map() throws -> [Mapping] {
        var out: [Mapping] = []
        for r in try app.db.all("SELECT key, value FROM meta WHERE key LIKE 'paperdoc:%'") {
            guard let key = r.str("key"), let v = PLJSONParser.parse(r.str("value") ?? ""), v.isDict, let pid = v["paper_id"].string, !pid.isEmpty else { continue }
            out.append(Mapping(docId: String(key.dropFirst("paperdoc:".count)), paperId: pid, linked: v["linked"].truthy))
        }
        return out
    }
    static func docId(for paperId: String) -> String { "i_" + String(PLSHA1.hex(Array(("paperlib:" + paperId).utf8)).prefix(12)) }
    // 这篇文献对应的 linked 文档（文档记录还在的、最新的一份）
    func linkedDoc(_ paperId: String) throws -> String? {
        let ids = try map().filter { $0.linked && $0.paperId == paperId }.map { $0.docId }
        if ids.isEmpty { return nil }
        return try app.db.all("SELECT id FROM docs WHERE id IN (\(ids.map { _ in "?" }.joined(separator: ","))) ORDER BY created_at DESC", ids).first?.str("id")
    }
    // 库 id → 文档 id（只列文档记录还在的）
    func docIds() throws -> [String: String] {
        let m = try map()
        let alive = Set(try app.db.all("SELECT id FROM docs WHERE id LIKE 'i\\_%' ESCAPE '\\'").compactMap { $0.str("id") })
        var out: [String: String] = [:]
        for x in m where alive.contains(x.docId) { out[x.paperId] = x.docId }
        let linked = m.filter { $0.linked }.map { $0.docId }
        if !linked.isEmpty {
            let live = Set(try app.db.all("SELECT id FROM docs WHERE id IN (\(linked.map { _ in "?" }.joined(separator: ",")))", linked).compactMap { $0.str("id") })
            for x in m where x.linked && live.contains(x.docId) { if out[x.paperId] == nil { out[x.paperId] = x.docId } }
        }
        return out
    }
    func docRow(_ id: String) throws -> CoreDB.Row? { try app.db.one("SELECT * FROM docs WHERE id=?", [id]) }
    // 单篇详情，加上它在阅读器里是哪篇文档、读到什么状态
    func paperView(_ pid: String) throws -> [String: Any] {
        var d = try lib.detail(pid).json
        var did = Self.docId(for: pid)
        if try docRow(did) == nil { did = try linkedDoc(pid) ?? did }
        let row = try docRow(did)
        d["doc_id"] = row != nil ? did as Any : NSNull()
        d["read_state"] = plOrNull(row?.str("read_state"))
        return d
    }
    func ocrFile(_ pid: String) -> String { app.dataDir.appendingPathComponent("paperlib/ocr/\(pid).json").path }
    // 产物链的第 2 样「整理好的英文原文」：一篇一份，存在阅读器自己的文件夹（DATA/paperlib/prepared/<库 id>/），书库不写。
    // 里面是转换程序留下的 整理好的原文.json（完整的中间结果）、整理好的原文.md（只有英文的阅读稿格式）和 assets/（图片）。
    static let preparedJSON = "整理好的原文.json", preparedMD = "整理好的原文.md"
    func preparedDir(_ pid: String) -> String { app.dataDir.appendingPathComponent("paperlib/prepared/\(pid)").path }
    // 这一份是不是现在这个 PDF 的（文件名和大小都对得上）；不是就当没有
    func preparedFile(_ pid: String, pdf: String?) -> String? {
        let f = preparedDir(pid) + "/" + Self.preparedJSON
        guard let pdf, PLFile.isFile(f), PLFile.isFile(preparedDir(pid) + "/" + Self.preparedMD), let st = PLFile.stat(pdf),
              let v = PLFile.json(f), v.isDict, v["pdf"]["name"].string == PLFile.basename(pdf), case .int(let size) = v["pdf"]["size"], size == Int64(st.st_size) else { return nil }
        if let expected = v["pdf"]["sha256"].string,
           (try? NativePDF.hash(URL(fileURLWithPath: pdf))) != expected { return nil }
        return f
    }
    func preparedMarkdown(_ pid: String, pdf: String?) -> String? {
        guard preparedFile(pid, pdf: pdf) != nil else { return nil }
        return PLFile.textReplace(preparedDir(pid) + "/" + Self.preparedMD)
    }
    func ocrPages(_ pid: String) -> [PLJSON]? {
        guard let v = PLFile.json(ocrFile(pid)), v.isDict else { return nil }
        return v["pages"].array
    }

    // 文档的正文（tts_server 的 Docs.text 的只读部分）。读不到抛错；两处调用都把错误当成「没有」。
    // 没有搬的：文件不在原路径时用内容哈希找回（_relink）、文件改过时把新的哈希和标题写回记录（refresh）——都属于「文档」那一组。
    struct NoText: Error {}
    func docText(_ id: String) throws -> String {
        guard let row = try docRow(id) else { throw NoText() }
        let path = row.str("path") ?? ""
        let file = path.isEmpty ? app.dataDir.appendingPathComponent("imports/\(id).md").path : path
        if !path.isEmpty {
            guard let st = PLFile.stat(path), st.st_flags & PLFile.dataless == 0 else { throw NoText() }
        }
        guard let d = PLFile.bytes(file) else { throw NoText() }
        return PaperLibText.normalizeText(String(decoding: d, as: UTF8.self))
    }

    // 这篇的阅读稿（只有对照稿才算：reading_markdown(raw=False) 回 source="bilingual" 的那种情况）。没有回 nil
    func bilingualMarkdown(_ pid: String) throws -> String? {
        let info = try lib.detail(pid)
        guard let bil = try lib.bilingualFile(pid), let st = PLFile.stat(bil) else { return nil }
        let raw = st.st_flags & PLFile.dataless == 0 ? (PLFile.textReplace(bil) ?? "") : ""
        let body = PLPy.isBlank(raw) ? "" : PaperLibText.bilingualToReader(raw)
        if PLPy.isBlank(body) { return nil }
        return PaperLibText.frontMatter(info, id: pid, source: "bilingual", sourceFile: PLFile.basename(bil)) + body
    }

    // 论文自己的摘要：先看书目；没有就从阅读稿里标题是 Abstract／摘要 的那一节取。中文一律转成简体
    func abstract(_ pid: String) throws -> Any {
        var a = PaperLibText.abstractFromMeta(PLFile.json(try lib.paperDir(pid) + "/meta.json"))
        if a == nil, let ld = try linkedDoc(pid) { a = (try? docText(ld)).flatMap { PaperLibText.abstractFromMarkdown($0) } }
        if a == nil {
            var md: String?
            do { md = try bilingualMarkdown(pid) } catch { return NSNull() }
            a = md.flatMap { PaperLibText.abstractFromMarkdown($0) }
        }
        guard let a else { return NSNull() }
        return ["en": a.en, "zh": a.zh.isEmpty ? a.zh : FilesSimplified.convert(a.zh)]
    }

    // MARK: 设置 › 这篇文献（paperlib_build.PaperBuilds.work）
    static let summaryMin = 1500
    static func pageList(_ list: [PLJSON]) throws -> [(Int, String)] {
        var out: [(Int, String)] = []
        for (i, p) in list.enumerated() where p.isDict {
            let page = p["page"]
            let n: Int
            if !page.truthy { n = i + 1 }
            else if case .int(let v) = page { n = Int(v) }
            else if case .float(let d) = page, d.isFinite { n = Int(d.rounded(.towardZero)) }
            else if case .bool = page { n = 1 }
            else if case .str(let s) = page, let v = PLPy.int(s) { n = v }
            else { throw ApiError(500, "服务器错误：页码不是整数") }
            out.append((n, p["text"].truthy ? p["text"].pyStr : ""))
        }
        return out
    }
    // 写摘要用的全文有多长、它的来源（draft｜fulltext｜ocr｜none）
    func summarySource(_ pid: String) throws -> (chars: Int, origin: String) {
        var md: String?
        if let ld = try linkedDoc(pid) { md = try? docText(ld) } else { md = (try? bilingualMarkdown(pid)) ?? nil }
        var pages: [(Int, String)] = []
        if let full = PLFile.json(try lib.paperDir(pid) + "/papers_full.json"), full.isDict, let list = full["pages"].array {
            pages = try Self.pageList(list)
            if pages.isEmpty || !PaperLibText.textQualityOK(pages) { pages = [] }
        }
        if let md, !md.isEmpty {
            var text = PaperLibText.draftText(md, pages: PaperLibText.pageMap(md))
            if PLPy.len(text) >= Self.summaryMin {
                if !text.contains("[[p."), !pages.isEmpty { text = PaperLibText.addPages(text, pages) }
                return (PLPy.len(text), "draft")
            }
        }
        if !pages.isEmpty {
            let n = PLPy.len(PaperLibText.pagedText(pages))
            if n >= Self.summaryMin { return (n, "fulltext") }
        }
        let n = PLPy.len(PaperLibText.pagedText(try Self.pageList(ocrPages(pid) ?? [])))
        return n >= Self.summaryMin ? (n, "ocr") : (0, "none")
    }
    struct Est { var n = 0.0, size = 0.0, inTok = 0.0, hit = 0.0, out = 0.0 }
    static func number(_ v: PLJSON) -> Double? {
        switch v {
        case .int(let i): return Double(i)
        case .float(let d): return d
        case .bool(let b): return b ? 1 : 0
        case .big(let s): return Double(s)
        default: return nil
        }
    }
    // 以前做过的工作的平均用量（meta 的 est:<种类>）；阅读稿还没有记录时，用「加入 PDF」转换过的那些工作起算
    func estRead(_ kind: String) throws -> Est? {
        let text = try app.db.val("SELECT value FROM meta WHERE key=?", ["est:" + kind]) as? String
        if let v = PLJSONParser.parse(text.flatMap { $0.isEmpty ? nil : $0 } ?? "null"), v.isDict, v["n"].truthy, v["size"].truthy {
            guard let n = Self.number(v["n"]), let size = Self.number(v["size"]), let i = Self.number(v["in"]), let h = Self.number(v["hit"]), let o = Self.number(v["out"]) else {
                throw ApiError(500, "服务器错误：用量预估的记录不完整")
            }
            return Est(n: n, size: size, inTok: i, hit: h, out: o)
        }
        guard kind == "bilingual" else { return nil }
        var acc = Est()
        let jobs = PLJSONParser.parse((try app.db.val("SELECT value FROM meta WHERE key='imports'") as? String) ?? "")?.array ?? []
        for jb in jobs where jb.isDict && jb["id"].truthy {
            let u = jb["usage"], pages = jb["pages"]
            var count: Int64?
            if case .int(let v) = pages { count = v } else if case .bool(let b) = pages { count = b ? 1 : 0 }
            guard jb["state"].string == "done", let c = count, c > 0, u.isDict, u["in"].truthy else { continue }
            acc.n += 1
            acc.size += Double(c)
            func tok(_ k: String) -> Double { u[k].truthy ? (Self.number(u[k]).map { $0.rounded(.towardZero) } ?? Double(PLPy.int(u[k].pyStr) ?? 0)) : 0 }
            acc.inTok += tok("in"); acc.hit += tok("hit"); acc.out += tok("out")
        }
        return acc.n > 0 ? acc : nil
    }
    // 这篇有几页：逐页全文里记的；没有就打开 PDF 数（Python 用 PyMuPDF，这里用系统的 PDF 读取）
    func pageCount(_ pid: String) throws -> Int {
        let full = PLFile.json(try lib.paperDir(pid) + "/papers_full.json")
        var n = 0
        if let full, full.isDict {
            if case .int(let v) = full["pages_total"], v > 0 { n = Int(v) } else if case .bool(true) = full["pages_total"] { n = 1 } else { n = full["pages"].array?.count ?? 0 }
        }
        if n == 0, let path = try lib.pdfPath(pid), let doc = CGPDFDocument(URL(fileURLWithPath: path) as CFURL) { n = doc.numberOfPages }
        return n
    }
    func estimate(_ pid: String, textChars: Int, hasPdf: Bool) throws -> [String: Any] {
        func scaled(_ st: Est?, _ size: Double) -> Any {
            guard let st, size != 0 else { return NSNull() }
            let f = size / st.size
            return ["in": Int(max(0, st.inTok - st.hit) * f), "hit": Int(st.hit * f), "out": Int(st.out * f)]
        }
        let bil = try estRead("bilingual")
        let b = scaled(bil, hasPdf && bil != nil ? Double(try pageCount(pid)) : 0)
        let ss = try estRead("summary")
        let s = textChars != 0 ? scaled(ss, Double(textChars)) : (ss.map { scaled($0, $0.size / $0.n) } ?? NSNull())
        return ["bilingual": b, "summary": s]
    }
    func work(_ pid: String) throws -> [String: Any] {
        let d = try lib.detail(pid)
        let linked = try linkedDoc(pid) != nil
        var src: Any = NSNull()
        if linked, d.pdfName != nil, let p = try? lib.pdfPath(pid) { src = p }
        let (chars, origin) = try summarySource(pid)
        let draft: [String: Any] = ["has": linked || d.bilingualMd != nil, "file": plOrNull(d.bilingualMd), "linked": linked, "source_pdf": src]
        return ["paper_id": pid, "pdf": d.pdfName != nil, "draft": draft, "summary": ["has": d.hasSummary], "text_from": origin,
                "estimate": try estimate(pid, textChars: chars, hasPdf: d.pdfName != nil)]
    }
}

public extension CoreRoutes {
    // 路径里的库 id：[A-Za-z0-9][A-Za-z0-9_.-]{0,159}（Python 的路由用 fullmatch，不符合的回 404「没有这个端点」）
    private static func paperId(_ args: [String: String]) throws -> String {
        guard let pid = args["pid"], !pid.hasSuffix("\n"), PaperLib.idOK(pid) else { throw ApiError(404, "没有这个端点") }
        return pid
    }

    static func registerPaperLib(_ b: LocalBackend, _ app: CoreApp) {
        let pd = PaperDocs(app: app)
        let lib = pd.lib

        b.register("GET", "paperlib/status") { req, _ in
            var st = lib.status()
            if st["available"] as? Bool == true, req.query["facets"] == "1" {
                st["facets"] = lib.facets(complete: req.query["complete"] == "1")
            }
            return .json(200, st)
        }

        // 研究项目的层级与角色（A5）、书的索引（A6）
        b.register("GET", "paperlib/projects") { _, _ in
            guard lib.available() else { return .json(200, ["groups": [Any](), "total": 0, "available": false] as [String: Any]) }
            var out = lib.projectTree(); out["available"] = true
            return .json(200, out)
        }
        b.register("GET", "paperlib/books") { _, _ in
            guard lib.available() else { return .json(200, ["items": [Any](), "available": false] as [String: Any]) }
            let ids = try pd.docIds()
            var done = Set<String>()
            if !ids.isEmpty {
                var states: [String: String] = [:]
                for r in try app.db.all("SELECT id, read_state FROM docs") { if let id = r.str("id"), let s = r.str("read_state") { states[id] = s } }
                for (pid, did) in ids where states[did] == "done" { done.insert(pid) }
            }
            let items = lib.books().map { b -> [String: Any] in
                var b = b
                b["chapters_done"] = lib.chapters(of: b["id"] as? String ?? "").filter { done.contains($0.id) }.count
                return b
            }
            return .json(200, ["items": items, "total": items.count, "available": true] as [String: Any])
        }

        b.register("GET", "paperlib/papers") { req, _ in
            func q(_ k: String) -> String { req.query[k] ?? "" }
            guard lib.available() else {
                return .json(200, ["total": 0, "items": [Any](), "query": "", "mode": "none", "available": false, "reason": "找不到 Paper Library：" + lib.root] as [String: Any])
            }
            guard let parsed = PLJSONParser.parse(q("filters").isEmpty ? "{}" : q("filters")) else { throw ApiError(400, "filters 不是有效的 JSON") }
            guard let limit = q("limit").isEmpty ? 60 : PLPy.int(q("limit")), let offset = q("offset").isEmpty ? 0 : PLPy.int(q("offset")) else { throw ApiError(400, "limit、offset 必须是整数") }
            let brief = q("brief") == "1"
            var filters = PLFilters()
            if let o = parsed.object { for k in o.keys where !k.hasPrefix("_") { filters.raw.set(k, o.map[k] ?? .null) } }
            // 阅读状态的页签（read＝unread｜reading｜done）：在读、读完的文献来自阅读器的文档记录；未读＝其余全部
            let ids = try pd.docIds()
            var states: [String: String] = [:]
            if !ids.isEmpty { for r in try app.db.all("SELECT id, read_state FROM docs") { if let id = r.str("id"), let s = r.str("read_state") { states[id] = s } } }
            var reading = Set<String>(), done = Set<String>()
            for (pid, did) in ids {
                if states[did] == "reading" { reading.insert(pid) } else if states[did] == "done" { done.insert(pid) }
            }
            let read = q("read")
            if read == "reading" { filters.ids = reading }
            else if read == "done" { filters.ids = done }
            else if read == "unread" { filters.notIds = reading.union(done) }
            else if !read.isEmpty { throw ApiError(400, "read 只能是 unread、reading 或 done") }
            // book＝只看这本书和它的各章，不另指定排序时按书里的次序（A6）；role＝选中的那个项目里角色是这一句的（A5）
            var sort = q("sort")
            if try lib.applyBrowse(parsed, to: &filters), sort.isEmpty, q("q").isEmpty { sort = "chapter" }
            // collection＝只看这个集合里的（手工加入的和圈定条件圈到的，L2）
            if case .str(let cid)? = parsed.object?.map["collection"], !cid.isEmpty {
                let col = CoreCollections(app)
                guard CorePlaylists.rePlaylistID.match(cid) != nil, (try? col.row(cid)) != nil else { throw ApiError(404, "未找到该主题、项目或清单") }
                let s = Set(try col.members(cid, try col.meta(cid)).items.map { $0.id })
                filters.ids = filters.ids.map { $0.intersection(s) } ?? s
            }
            var out = lib.list(q: q("q"), filters: filters, limit: limit, offset: offset, sort: sort, brief: brief, snippets: q("snippets") == "1")
            out["available"] = true
            out["read"] = ["reading": reading.count, "done": done.count]
            if brief { return .json(200, out) }
            out["items"] = (out["items"] as? [[String: Any]] ?? []).map { it -> [String: Any] in
                var it = it
                let did = ids[it["id"] as? String ?? ""]
                it["doc_id"] = plOrNull(did)
                it["read_state"] = plOrNull(did.flatMap { states[$0] })
                // 书的进度按读完的章数算（K6）
                if it["type"] as? String == "book" {
                    let ch = lib.chapters(of: it["id"] as? String ?? "")
                    if !ch.isEmpty { it["chapters"] = ch.count; it["chapters_done"] = ch.filter { done.contains($0.id) }.count }
                }
                return it
            }
            return .json(200, out)
        }

        b.register("GET", "paperlib/cite") { req, _ in
            let q = PLPy.strip(req.query["q"] ?? "")
            if q.isEmpty { throw ApiError(400, "需要 q（一句草稿）") }
            let rawLimit = req.query["limit"] ?? ""
            guard let limit = rawLimit.isEmpty ? 10 : PLPy.int(rawLimit) else { throw ApiError(400, "limit 必须是整数") }
            var out = lib.cite(PLPy.prefix(q, 2000), limit: limit, exclude: req.query["exclude"] ?? "")
            let ids = try pd.docIds()
            out["items"] = (out["items"] as? [[String: Any]] ?? []).map { it -> [String: Any] in
                var it = it
                it["doc_id"] = plOrNull(ids[it["paper_id"] as? String ?? ""])
                return it
            }
            return .json(200, out)
        }

        // 一篇的题录（B1、B8）：书目的各栏、标签、所属项目、各种稿的有无、书目自带的摘要
        b.register("GET", "paperlib/papers/{pid}") { _, args in
            let pid = try paperId(args)
            var out = try lib.detail(pid).json
            let p = lib.index().byId[pid]
            out["method_tags"] = p?.methodTags ?? []
            out["project_roles"] = lib.roles(of: pid)        // 这篇在各项目里的角色（A5）
            out["has"] = ["pdf": p?.hasPdf ?? false, "fulltext": p?.hasFulltext ?? false, "bilingual": p?.hasBilingual ?? false, "summary": p?.hasSummary ?? false,
                          "claims": p?.hasClaims ?? false, "notes": p?.hasNotes ?? false]
            out["abstract"] = try pd.abstract(pid)
            // 书与章节互相找得到（K4）：书列出各章；章节写明所属的书，带同一本书的各章（上一章、下一章从这里取）
            let bookId = (p?.parent ?? "").isEmpty ? pid : p!.parent
            let chapters = lib.chapters(of: bookId)
            if !chapters.isEmpty {
                let ids = try pd.docIds()
                let list: [[String: Any]] = try chapters.map { c in
                    let row = try ids[c.id].flatMap { try pd.docRow($0) }
                    return ["id": c.id, "title": c.title, "title_zh": c.titleZh, "idx": c.chapterIdx, "doc_id": plOrNull(ids[c.id]),
                            "read_state": plOrNull(row?.str("read_state")), "progress": try row.map { try CoreDocs.shared(app).progress($0) } ?? 0, "has_bilingual": c.hasBilingual, "has_pdf": c.hasPdf]
                }
                out["chapters"] = list
                out["chapters_done"] = list.filter { $0["read_state"] as? String == "done" }.count
                if bookId != pid, let b = lib.index().byId[bookId] { out["book"] = ["id": b.id, "title": b.title, "title_zh": b.titleZh] }
            }
            out.removeValue(forKey: "folder")
            return .json(200, out)
        }

        b.register("GET", "paperlib/papers/{pid}/export") { req, args in
            let pid = try paperId(args)
            let f = req.query["format"] ?? ""
            return .json(200, try PaperLibExport.export(pid, format: PLPy.lower(f.isEmpty ? "apa" : f), lib: lib))
        }

        b.register("GET", "paperlib/papers/{pid}/digest") { req, args in
            let pid = try paperId(args)
            var out = try PaperLibDigest.digest(pid, lib: lib)
            out["paper"] = try pd.paperView(pid)
            out["notes_md"] = req.query["notes"] == "1" ? try lib.notesText(pid) as Any : NSNull()
            out["ocr"] = PLFile.exists(pd.ocrFile(pid))
            out["abstract"] = try pd.abstract(pid)
            // 一页概览：摘要的整理不认识这个键，从 summary.json 直接带上
            if var summary = out["summary"] as? [String: Any], summary["overview"] == nil,
               let raw = PLFile.json(try lib.summaryPath(pid)), raw.isDict, raw["overview"].isDict {
                summary["overview"] = raw["overview"].any
                out["summary"] = summary
            }
            return .json(200, out)
        }

        b.register("GET", "paperlib/papers/{pid}/work") { _, args in
            let pid = try paperId(args)
            return .json(200, try pd.work(pid))
        }
    }
}
