import Foundation

// 问 AI 的工具（D66）。模型经 function calling 提出调用，这里执行后把结果（文字）回给它。分三组：
//   书库（只读，本机）：search_library、read_library_paper；这篇的笔记（只读）：list_notes
//   联网（偏好 ask_web）：web_search、web_fetch：模型服务自己的搜索与读网页接口（LLMRegistry.endpoint），那一家没有就不给
//   写入（偏好 ask_write）：add_note、add_highlight：只写这一篇的笔记

enum AskToolDefs {
    static let order = ["search_library", "read_library_paper", "list_collections", "read_collection", "list_notes", "web_search", "web_fetch", "add_note", "add_highlight"]
    // ASK_TOOL_LABELS
    static let labels = ["search_library": "检索书库", "read_library_paper": "读取书库文献", "list_collections": "查看主题与项目", "read_collection": "读取主题说明",
                         "list_notes": "查看笔记", "web_search": "联网搜索", "web_fetch": "读取网页", "add_note": "添加笔记", "add_highlight": "添加高亮"]
    static let webTools = ["web_search", "web_fetch"], writeTools = ["add_note", "add_highlight"]

    private static func prop(_ type: String, _ desc: String? = nil) -> PJ { .obj([("type", .str(type))] + (desc.map { [("description", .str($0))] } ?? [])) }
    // _tool
    private static func tool(_ name: String, _ desc: String, _ props: [(String, PJ)], _ required: [String] = []) -> PJ {
        .obj([("type", .str("function")), ("function", .obj([("name", .str(name)), ("description", .str(desc)),
              ("parameters", .obj([("type", .str("object")), ("properties", .obj(props)), ("required", .arr(required.map { .str($0) }))]))]))])
    }
    // ASK_TOOL_DEFS
    static let defs: [String: PJ] = [
        "search_library": tool("search_library", "在使用者自己的文獻書庫裡找文獻：依題名、作者、關鍵詞，以及全文片段（全文索引只有英文）。回傳文獻清單與相符的原文片段。",
                               [("query", prop("string", "關鍵詞、作者或題名；查全文片段時用英文")), ("limit", prop("integer", "最多幾篇，1 到 8，預設 5"))], ["query"]),
        "read_library_paper": tool("read_library_paper", "讀書庫裡某一篇文獻的書目、摘要與分章摘要（不是全文）。paper_id 來自 search_library。", [("paper_id", prop("string"))], ["paper_id"]),
        "list_collections": tool("list_collections", "列出使用者建立的主題與專案（各是一組文獻加一頁說明或綜述）。回傳名稱、類型、篇數、有沒有說明頁。", []),
        "read_collection": tool("read_collection", "讀某個主題或專案的說明頁（主題的說明頁是這批文獻的綜述）與其中的文獻清單。name 來自 list_collections。", [("name", prop("string", "主題或專案的名稱"))], ["name"]),
        "list_notes": tool("list_notes", "列出使用者在這篇論文上已有的筆記與高亮。", []),
        "web_search": tool("web_search", "聯網搜尋。回傳標題、網址與摘要；摘要不是原文。", [("query", prop("string")), ("count", prop("integer", "幾筆結果，1 到 8，預設 5"))], ["query"]),
        "web_fetch": tool("web_fetch", "讀一個網頁的正文（Markdown）。網址來自 web_search 或使用者提供。", [("url", prop("string"))], ["url"]),
        "add_note": tool("add_note", "在這篇論文上替使用者加一則筆記（標為 AI 所寫）。只在他明確要求時使用。",
                         [("text", prop("string", "筆記內容，簡短、能獨立讀懂")), ("paragraph", prop("integer", "筆記所依據的段落編號（¶ 後面的數字）；沒有特定段落就省略"))], ["text"]),
        "add_highlight": tool("add_highlight", "把這篇論文某一段裡的一句原文標成高亮。只在他明確要求時使用。",
                              [("paragraph", prop("integer", "段落編號（¶ 後面的數字）")), ("quote", prop("string", "要標的原文，必須逐字出自該段落，一句或一個短語"))], ["paragraph", "quote"]),
    ]

    // ask_tools：这一次提问给模型的工具（依偏好、书库在不在、模型服务会不会）。没有任何工具时回 nil：请求和没有工具时一模一样
    static func offered(_ app: CoreApp, lib: PaperLib) -> [PJ]? {
        let reg = LLMRegistry.shared(app)
        guard reg.provider(for: .ask).chat?.functionCalling ?? false else { return nil }
        let prefs = (try? SettingsPrefs(app: app).all()) ?? [:]
        func on(_ k: String) -> Bool { prefs[k] == nil ? true : NotesPy.truthy(prefs[k]) }
        guard on("ask_tools") else { return nil }
        var names = ["list_notes"]
        if lib.available() {
            // 查集合的两个工具（L7）只在已经建了主题或项目时才给：没有时请求和原来一模一样
            let has = ((try? app.db.val("SELECT 1 FROM collections WHERE kind != 'list' LIMIT 1")) ?? nil) != nil
            names = ["search_library", "read_library_paper"] + (has ? ["list_collections", "read_collection"] : []) + names
        }
        if on("ask_web") { names += webTools.filter { reg.endpoint($0 == "web_search" ? .webSearch : .webFetch) != nil } }
        if on("ask_write") { names += writeTools }
        return names.compactMap { defs[$0] }
    }

    // _ask_clip：一个工具结果最多这么多字
    static func clip(_ text: String, _ limit: Int = AskText.toolResultLimit) -> String {
        let n = DocsPy.len(text)
        return n <= limit ? text : DocsPy.prefix(text, limit) + "\n…（太长，只给前 \(limit) 字，共 \(n) 字）"
    }
}

// 一次提问里的工具执行（AskTools）。call(名字, 参数) 回给模型的文字；出错也回文字（模型自己决定怎么办），不让整个回答失败。
// trace 是做过的事（存进这一轮的 sent）；emit 抛 AskClientGone 时原样往外抛
final class AskToolKit {
    struct Entry { var name: String, label: String, arg: String, ok = true, note = "" }
    let app: CoreApp
    let docID: String
    let emit: (PJ) throws -> Void
    let allowed: Set<String>
    let blocks: [Int: String]
    let papers: PaperDocs
    let client: LLMClient
    private(set) var trace: [Entry] = []

    init(app: CoreApp, docID: String, fullText: String, tools: [PJ], papers: PaperDocs, client: LLMClient, emit: @escaping (PJ) throws -> Void) {
        self.app = app; self.docID = docID; self.emit = emit; self.papers = papers; self.client = client
        allowed = Set(tools.compactMap { $0.get("function").get("name").string })
        blocks = AskText.blocks(fullText)
    }

    static func entryPairs(_ e: Entry) -> [(String, PJ)] { [("name", .str(e.name)), ("label", .str(e.label)), ("arg", .str(e.arg)), ("ok", .bool(e.ok)), ("note", .str(e.note))] }
    var tracePJ: PJ { .arr(trace.map { .obj(Self.entryPairs($0)) }) }

    func call(_ name: String, _ args: PJ) throws -> String {
        var arg = ""
        for k in ["query", "url", "paper_id", "name", "quote", "text"] { if let s = args.get(k).string, !DocsPy.strip(s).isEmpty { arg = s; break } }
        var entry = Entry(name: name, label: AskToolDefs.labels[name] ?? name, arg: DocsPy.prefix(arg, 200))
        trace.append(entry)
        let at = trace.count - 1
        try emit(.obj([("t", .str("tool")), ("state", .str("start")), ("n", .int(trace.count))] + Self.entryPairs(entry)))
        var out: String
        do {
            guard allowed.contains(name) else { throw ApiError(400, "这个工具现在不能用") }
            let r: (String, String)
            switch name {
            case "search_library": r = try searchLibrary(args)
            case "read_library_paper": r = try readLibraryPaper(args)
            case "list_collections": r = try listCollections()
            case "read_collection": r = try readCollection(args)
            case "list_notes": r = try listNotes()
            case "web_search": r = try webSearch(args)
            case "web_fetch": r = try webFetch(args)
            case "add_note": r = try addNote(args)
            case "add_highlight": r = try addHighlight(args)
            default: throw ApiError(400, "这个工具现在不能用")
            }
            out = r.0; entry.note = r.1
        } catch is LLMPaidBlocked {
            entry.ok = false; entry.note = PreviewServices.previewBundle ? PreviewServices.paidOffMessage : "开发实例不联网"; out = "失败：" + LLMPaidBlocked.message
        } catch let e as ApiError {
            entry.ok = false; entry.note = DocsPy.prefix(e.message, 200); out = "失败：" + entry.note
        } catch let e as LLMToolError {
            entry.ok = false; entry.note = DocsPy.prefix(e.message, 200); out = "失败：" + entry.note
        } catch let e as AskClientGone {
            throw e
        } catch let e as AskOddity {
            entry.ok = false; entry.note = e.type; out = "失败：" + (e.text.isEmpty ? e.type : DocsPy.prefix(e.text, 200))
        } catch {                                                    // 书库、网络等意外：记下来，回答继续
            let kind = String(describing: type(of: error)), text = DocsPy.prefix("\(error)", 200)
            entry.ok = false; entry.note = kind; out = "失败：" + (text.isEmpty ? kind : text)
        }
        trace[at] = entry
        try emit(.obj([("t", .str("tool")), ("state", .str("done")), ("n", .int(trace.count))] + Self.entryPairs(entry)))
        return AskToolDefs.clip(out)
    }

    // --- 参数 ---
    private func strArg(_ args: PJ, _ key: String, _ limit: Int) throws -> String {
        guard let v = args.get(key).string, !DocsPy.strip(v).isEmpty else { throw ApiError(400, "缺少 \(key)") }
        return DocsPy.prefix(DocsPy.strip(v), limit)
    }
    private func intArg(_ args: PJ, _ key: String, _ fallback: Int, _ lo: Int, _ hi: Int) -> Int {
        switch args.get(key) {
        case .int(let i): return max(lo, min(hi, i))
        case .big(let s): return s.hasPrefix("-") ? lo : hi
        default: return fallback
        }
    }

    // --- 书库 ---
    private func searchLibrary(_ args: PJ) throws -> (String, String) {
        let q = try strArg(args, "query", 300), limit = intArg(args, "limit", 5, 1, 8)
        let own = (try CoreDocs.shared(app).paperOf(docID)) ?? ""
        let found = papers.lib.list(q: q, filters: PLFilters(), limit: limit + 1, offset: 0, sort: "", brief: false, snippets: true)
        var list: [PJ] = []
        for p in (found["items"] as? [[String: Any]]) ?? [] where (p["id"] as? String) != own {
            var row: [(String, PJ)] = [("paper_id", PJ.from(p["id"])), ("title", PJ.from(p["title"])), ("authors", PJ.from(p["authors"])), ("year", PJ.from(p["year"])),
                                       ("journal", PJ.from(p["journal"])), ("has_summary", .bool(NotesPy.truthy(p["has_summary"])))]
            if NotesPy.truthy(p["snippet"]) { row.append(("snippet", PJ.from(p["snippet"]))) }
            list.append(.obj(row))
            if list.count >= limit { break }
        }
        let cites = papers.lib.cite(q, limit: limit, exclude: own)
        let passages: [PJ] = ((cites["items"] as? [[String: Any]]) ?? []).map { c in
            .obj(["paper_id", "title", "authors", "year", "section", "page", "quote"].map { ($0, PJ.from(c[$0])) })
        }
        var out: [(String, PJ)] = [("papers", .arr(list)), ("passages", .arr(passages))]
        if NotesPy.truthy(cites["note"]), passages.isEmpty { out.append(("passages_note", PJ.from(cites["note"]))) }
        if list.isEmpty && passages.isEmpty { return ("书库里没有找到。", "0 篇") }
        return (PJ.obj(out).dumps(), "\(list.count) 篇、\(passages.count) 段原文")
    }

    private static let digestOrder = ["title", "chapters", "synthesis", "en", "zh", "body", "label", "items", "claim", "evidence_type", "page", "quote"]
    private func readLibraryPaper(_ args: PJ) throws -> (String, String) {
        let pid = try strArg(args, "paper_id", 200)
        let lib = papers.lib
        var out: [(String, PJ)] = [("paper_id", .str(pid))]
        var title = "", hasAbstract = false, hasSummary = false
        do {
            guard let p = lib.index().byId[pid] else { throw ApiError(404, "书库里没有这个 paper_id；请先用 search_library 找") }
            title = p.title
            for (k, v) in [("title", p.title), ("title_zh", p.titleZh), ("authors", p.authors)] where !v.isEmpty { out.append((k, .str(v))) }
            if p.year != 0 { out.append(("year", .int(p.year))) }
            for (k, v) in [("journal", p.journal), ("doi", p.doi)] where !v.isEmpty { out.append((k, .str(v))) }
            let dir = try lib.paperDir(pid)
            if let a = PaperLibText.abstractFromMeta(PLFile.json(dir + "/meta.json")) {
                out.append(("abstract", .obj([("en", .str(a.en)), ("zh", .str(a.zh))]))); hasAbstract = true
            } else { out.append(("abstract", .null)) }
            let d = try PaperLibDigest.digest(pid, lib: lib)
            for k in ["summary", "claims"] where NotesPy.truthy(d[k]) && !((d[k] as? [Any])?.isEmpty ?? false) && !((d[k] as? [String: Any])?.isEmpty ?? false) {
                out.append((k, LLMPy.ordered(d[k], Self.digestOrder)))
                if k == "summary" { hasSummary = true }
            }
        } catch let e as ApiError { throw ApiError(404, e.message) }
        if !hasAbstract && !hasSummary { out.append(("note", .str("书库里这篇没有摘要也没有分章摘要，只有书目"))) }
        return (PJ.obj(out).dumps(), DocsPy.prefix(title.isEmpty ? pid : title, 80))
    }

    // --- 集合（L7）：主题与项目 ---
    private func listCollections() throws -> (String, String) {
        let col = CoreCollections(app)
        let rows: [PJ] = try col.infos().filter { $0.meta.kind != "list" }.map { o in
            .obj([("name", .str(o.name)), ("kind", .str(o.meta.kind == "topic" ? "主题" : "项目")), ("papers", .int(try col.members(o.id, o.meta).items.count)),
                  ("has_note", .bool(!(o.meta.note ?? "").isEmpty))] + (o.aliases.isEmpty ? [] : [("aliases", .arr(o.aliases.map { .str($0) }))]))
        }
        if rows.isEmpty { return ("还没有建主题或项目。", "0 个") }
        return (PJ.arr(rows).dumps(), "\(rows.count) 个")
    }
    private func readCollection(_ args: PJ) throws -> (String, String) {
        let name = try strArg(args, "name", 200), key = PLPy.lower(name)
        let col = CoreCollections(app)
        let all = try col.infos().filter { $0.meta.kind != "list" }
        guard let o = all.first(where: { PLPy.lower($0.name) == key }) ?? all.first(where: { $0.aliases.contains { PLPy.lower($0) == key } }) else {
            throw ApiError(404, "没有这个主题或项目；请先用 list_collections 看有哪些")
        }
        let byId = papers.lib.index().byId
        let ids = try col.members(o.id, o.meta).items.map { $0.id }
        var list: [PJ] = []
        for id in ids.prefix(80) {
            let p = byId[id]
            let row: [(String, PJ)] = [("paper_id", PJ.str(id)), ("title", PJ.str(p?.title ?? id)), ("authors", PJ.str(p?.authors ?? "")), ("year", PJ.int(p?.year ?? 0))]
            list.append(PJ.obj(row))
        }
        let note = o.meta.note ?? ""
        var out: [(String, PJ)] = [("name", .str(o.name)), ("kind", .str(o.meta.kind == "topic" ? "主题" : "项目")), ("note", note.isEmpty ? .null : .str(note)),
                                   ("papers_total", .int(ids.count)), ("papers", .arr(list))]
        if note.isEmpty { out.append(("note_missing", .str("这个\(o.meta.kind == "topic" ? "主题" : "项目")还没有写说明页，只有文献清单"))) }
        return (PJ.obj(out).dumps(), DocsPy.prefix(o.name, 80))
    }

    // --- 笔记 ---
    // 这篇没删的笔记，照 Notes.list 的顺序。自己读表，为了留住 anchor 里键的顺序和数字的原样
    private func noteRows() throws -> [CoreDB.Row] {
        try app.db.all("SELECT * FROM notes WHERE doc_id=? AND deleted_at IS NULL ORDER BY created_at, id", [docID])
    }
    // Notes.view
    static func noteView(_ r: CoreDB.Row) -> PJ {
        func j(_ k: String) -> PJ { (r[k] as? String).flatMap { PJ.parse($0) } ?? .null }
        return .obj([("id", PJ.from(r["id"])), ("doc_id", PJ.from(r["doc_id"])), ("kind", PJ.from(r["kind"])), ("text", PJ.from(r["text"])), ("anchor", j("anchor")),
                     ("sec", PJ.from(r["sec"])), ("model", PJ.from(r["model"])), ("origin", j("origin")), ("created_at", PJ.from(r["created_at"])), ("deleted_at", PJ.from(r["deleted_at"]))])
    }
    private func listNotes() throws -> (String, String) {
        _ = try NotesPy.requireDoc(app, docID)
        let notes = try noteRows().map(Self.noteView)
        if notes.isEmpty { return ("这篇还没有笔记。", "0 则") }
        var rows: [PJ] = []
        for n in notes {
            let a = n.get("anchor").truthy ? n.get("anchor") : .obj([])
            guard case .obj = a else { throw AskOddity(type: "AttributeError", text: LLMPy.noGet(a)) }
            let highlight = n.get("model").equals("highlight")
            var row: [(String, PJ)] = [("kind", .str(highlight ? "高亮" : (n.get("kind").equals("ai") ? "AI 笔记" : "我的笔记")))]
            if !a.get("b").isNull { row.append(("paragraph", a.get("b"))) }
            row.append(("text", .str(DocsPy.prefix(n.get("text").string ?? "", 1500))))
            let on = a.get("s").truthy ? a.get("s") : a.get("t")
            if !highlight, on.truthy { row.append(("on", .str(DocsPy.prefix(on.string ?? on.pyStr, 200)))) }
            row.append(("created_at", n.get("created_at")))
            rows.append(.obj(row))
        }
        return (PJ.arr(rows).dumps(), "\(rows.count) 则")
    }

    // _paragraph：(段落编号, 那一段的文字)；可以不给时回 nil
    private func paragraph(_ args: PJ, required: Bool) throws -> (Int, String)? {
        let b = args.get("paragraph")
        if b.isNull && !required { return nil }
        guard case .int(let n) = b, let para = blocks[n] else { throw ApiError(400, "paragraph 必须是全文里有的段落编号（¶ 后面的数字）") }
        return (n, para)
    }
    // 新加的笔记：读回来、送 note 事件
    private func saved(_ view: [String: Any]) throws {
        guard let id = view["id"] as? String, let row = try app.db.one("SELECT * FROM notes WHERE id=?", [id]) else { return }
        try emit(.obj([("t", .str("note")), ("note", Self.noteView(row))]))
    }
    private func addNote(_ args: PJ) throws -> (String, String) {
        let text = try strArg(args, "text", 4000)
        let at = try paragraph(args, required: false)
        let anchor: Any = at.map { ["b": $0.0, "t": DocsPy.prefix($0.1, 40)] as [String: Any] } ?? NSNull()
        let label = LLMRegistry.shared(app).provider(for: .ask).label
        let note = try NotesStore(app).add(docID, ["kind": "ai", "text": text, "anchor": anchor, "model": label])
        if note["duplicate"] != nil { return ("这则笔记已经有了，没有再加。", "已经有了") }
        try saved(note)
        return ("已加笔记（\(at.map { "¶\($0.0)" } ?? "不挂段落")）。", DocsPy.prefix(text, 60))
    }
    // re.sub(r"\s+", " ", s)
    static func flat(_ s: String) -> String {
        var out: AskScalars = [], gap = false
        for u in s.unicodeScalars {
            if DocsPy.isSpace(u) { if !gap { out.append(" ") }; gap = true } else { out.append(u); gap = false }
        }
        return DocsPy.str(out)
    }
    static func contains(_ hay: String, _ needle: String) -> Bool {
        let h = Array(hay.utf8), n = Array(needle.utf8)
        if n.isEmpty { return true }
        if n.count > h.count { return false }
        return h.withUnsafeBufferPointer { hp in n.withUnsafeBufferPointer { np in memmem(hp.baseAddress, hp.count, np.baseAddress, np.count) != nil } }
    }
    private func addHighlight(_ args: PJ) throws -> (String, String) {
        var quote = try strArg(args, "quote", 2000)
        guard let (b, para) = try paragraph(args, required: true) else { throw ApiError(400, "paragraph 必须是全文里有的段落编号（¶ 后面的数字）") }
        if !Self.contains(para, quote) {                              // 空白、换行不同不算错；其余必须逐字
            let want = Self.flat(quote)
            guard Self.contains(Self.flat(para), want) else { throw ApiError(400, "quote 不是 ¶\(b) 里逐字出现的原文，没有标。请照原文一字不差地给") }
            quote = want
        }
        for r in try noteRows() {
            let n = Self.noteView(r)
            if n.get("model").equals("highlight"), n.get("text").equals(quote), case .int(let nb) = n.get("anchor").get("b"), nb == b { return ("¶\(b) 这一句已经标过了。", "已经标过") }
        }
        let note = try NotesStore(app).add(docID, ["kind": "me", "model": "highlight", "text": quote, "anchor": ["b": b, "t": DocsPy.prefix(quote, 40)] as [String: Any]])
        if note["duplicate"] != nil { return ("¶\(b) 这一句已经标过了。", "已经标过") }
        try saved(note)
        return ("已标出 ¶\(b) 的这一句。", DocsPy.prefix(quote, 60))
    }

    // --- 联网 ---
    private func webSearch(_ args: PJ) throws -> (String, String) {
        let q = try strArg(args, "query", 300), count = intArg(args, "count", 5, 1, 8)
        let r = try client.tool(.webSearch, .obj([("query", .str(q)), ("count", .int(count)), ("need_content", .bool(false))]), timeout: 40)
        guard case .obj = r else { throw AskOddity(type: "AttributeError", text: LLMPy.noGet(r)) }
        var rows: [PJ] = []
        for x in (r.get("results").array ?? []).prefix(count) {
            guard case .obj = x else { continue }
            let s = x.get("summary").truthy ? x.get("summary") : (x.get("snippet").truthy ? x.get("snippet") : .str(""))
            rows.append(.obj([("title", x.get("title")), ("url", x.get("url")), ("date", x.get("date")), ("summary", .str(DocsPy.prefix(s.string ?? s.pyStr, 1200)))]))
        }
        if rows.isEmpty { return ("没有搜到结果。", "0 笔") }
        return (PJ.arr(rows).dumps(), "\(rows.count) 笔")
    }
    // 只读公开网页：http(s)，主机不是本机、.local、IP 地址
    static func publicHost(_ url: String) -> String? {
        let u = LLMURL.split(url)
        let host = (u.hostname ?? "").lowercased()
        guard u.error == nil, u.scheme == "http" || u.scheme == "https", !host.isEmpty, host != "localhost", !host.hasSuffix(".local") else { return nil }
        if host.range(of: #"^(?:[0-9.]+|\[?[0-9a-f:]+\]?)$"#, options: .regularExpression) != nil { return nil }
        return host
    }
    private func webFetch(_ args: PJ) throws -> (String, String) {
        let url = try strArg(args, "url", 2000)
        let parts = LLMURL.split(url)
        if let e = parts.error { throw AskOddity(type: "ValueError", text: e) }
        guard let host = Self.publicHost(url) else { throw ApiError(400, "只能读公开网页的 http(s) 网址") }
        let r = try client.tool(.webFetch, .obj([("url", .str(url))]), timeout: 60)
        guard case .obj = r else { throw AskOddity(type: "AttributeError", text: LLMPy.noGet(r)) }
        let text = r.get("content").string ?? ""
        if DocsPy.strip(text).isEmpty { return ("这个网页读不到正文。", "没有正文") }
        return (text, "\(host)，\(DocsPy.len(text)) 字")
    }
}

// Python 那边会落到 except Exception 的情况（记下类型的名字，回答继续）
struct AskOddity: Error, CustomStringConvertible {
    let type: String, text: String
    var description: String { text }
}
