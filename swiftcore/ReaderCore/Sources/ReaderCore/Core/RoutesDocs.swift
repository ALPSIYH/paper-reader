import Foundation
#if !os(macOS)
import Security
#endif

// 文档、进度、正文。逻辑在 DocsCore.swift（CoreDocs），这里只是接口：验参数、调用、组回应。
// 搬了：GET／PATCH docs/{id}、POST docs/{id}/progress、GET docs/{id}/text、POST docs/{id}/playhead、heard、archive、sections。
public extension CoreRoutes {
    private static let reDocID = DocsPy.Regex("^[di]_[0-9a-f]{12}\\z")
    private static let reAnchorH = DocsPy.Regex("^[0-9a-f]{8}\\z")
    private static let reClient = DocsPy.Regex("^[A-Za-z0-9_-]{8,64}\\z")

    // Python 的路径参数 DOC_ID 不符合时是 404「没有这个端点」
    private static func docID(_ args: [String: String]) throws -> String {
        guard let id = args["id"], reDocID.match(id) != nil else { throw ApiError(404, "没有这个端点") }
        return id
    }
    // send_json：JSON 回应一律带 Cache-Control: no-store 和 X-Content-Type-Options: nosniff
    private static func docsJSON(_ status: Int, _ object: Any, _ headers: [String: String] = [:]) -> BackendResponse {
        var r = BackendResponse.json(status, object)
        r.headers["cache-control"] = "no-store"; r.headers["x-content-type-options"] = "nosniff"
        r.headers["content-length"] = String(r.body.count)
        for (k, v) in headers { r.headers[k] = v }
        return r
    }
    private static func etag(_ d: [String: Any]) -> [String: String] { ["etag": "\"\(d["version"] ?? "None")\""] }

    // 标注章节（POST docs/{id}/sections 与换朗读范围共用）。body：{headings: [{text, level, start}], force?}
    internal static func labelSections(_ core: CoreDocs, _ id: String, _ body: PJ) async throws -> BackendResponse {
        let (title, clean, texts, cached) = try core.sync { () -> (String?, [CoreDocs.Heading], [String], PJ?) in
            let doc = try core.require(id)
            guard case .arr(let hs) = body.get("headings"), !hs.isEmpty, hs.count <= 400 else { throw ApiError(400, "headings 必须是 1–400 个标题") }
            var clean: [CoreDocs.Heading] = []
            for x in hs {
                guard case .obj = x, let t = x.get("text").string, !DocsPy.strip(t).isEmpty else { throw ApiError(400, "每个标题要有 text") }
                // level：isinstance(lv, int) and 1 <= lv <= 6（真假值也算整数：true 就是 1）
                var level: PJ = .int(2)
                switch x.get("level") {
                case .int(let i) where i >= 1 && i <= 6: level = .int(i)
                case .bool(true): level = .bool(true)
                default: break
                }
                let start = x.get("start")
                clean.append(CoreDocs.Heading(text: DocsPy.prefix(DocsPy.strip(t), 300), level: level, start: DocsPy.prefix(start.truthy ? start.pyStr : "", 300)))
            }
            let texts = clean.map { $0.text }
            if let cur = try core.sections(id), case .arr(let have)? = cur["headings"], have.count == texts.count,
               zip(have, texts).allSatisfy({ $0.0.equals($0.1) }), !body.get("force").isTrue {
                return (nil, [], [], cur)
            }
            return (doc.str("title"), clean, texts, nil)
        }
        if let cached { return docsJSON(200, ["sections": cached.any, "cached": true]) }
        let (labelled, by) = try await core.classifyParts(title: title, clean)
        return try core.sync {
            // 用户自己改过的不被重新标注盖掉（D3）
            var edited: [(String, PJ)] = []
            if let cur = try core.sections(id), case .obj(let e)? = cur["edited"] { edited = e.filter { kv in texts.contains(kv.0) && CoreDocs.partKeys.contains(kv.1.string ?? "") } }
            var parts = labelled
            for (i, t) in texts.enumerated() { if let v = edited.first(where: { $0.0 == t })?.1.string { parts[i] = v } }
            let data = CoreDocs.sectionsData(texts: texts, levels: clean.map { $0.levelNumber }, parts: parts, edited: edited, by: by)
            try core.setSections(id, data)
            let emp = parts.filter { CoreDocs.empiricalParts.contains($0) }.count
            try core.event("scripts", "「\(CoreDocs.shortTitle(title))」标出实证章节：\(emp) / \(texts.count) 个标题")
            return docsJSON(200, ["sections": data.any, "cached": false])
        }
    }

    static func registerDocs(_ b: LocalBackend, _ app: CoreApp) {
        let core = CoreDocs.shared(app)

        b.register("GET", "docs/{id}") { _, args in
            let id = try docID(args)
            let d = try core.sync { try core.detail(id) }
            return docsJSON(200, d, etag(d))
        }

        b.register("PATCH", "docs/{id}") { req, args in
            let id = try docID(args)
            let body = try req.docsJSON()
            let d = try core.sync { () -> [String: Any] in
                var d = try core.patch(id, ifMatch: req.docsHeader("If-Match"), body)
                if try core.playlistsAfterDocPatch(hasReadState: body.has("read_state")) { d = try core.view(try core.require(id)) }    // 预先合成的清单里的文档标为未读：回到预先合成
                core.poke("doc", replanRog: true)
                return d
            }
            return docsJSON(200, d, etag(d))
        }

        // 阅读进度：{view: text|pdf|digest, pos, total}，或 {mark: done|unread}。回 {doc}
        b.register("POST", "docs/{id}/progress") { req, args in
            let id = try docID(args)
            let body = try req.docsJSON()
            let d = try core.sync { () -> [String: Any] in
                var (d, doneChanged) = try core.setProgress(id, body)
                if doneChanged {                                // 读完与否变了：预先合成的顺序跟着变（和 PATCH read_state 一样）
                    if try core.playlistsAfterDocPatch(hasReadState: true) { d = try core.view(try core.require(id)) }
                    core.poke("doc", replanRog: true)
                }
                return d
            }
            return docsJSON(200, ["doc": d], etag(d))
        }

        b.register("GET", "docs/{id}/text") { _, args in
            let id = try docID(args)
            let (text, row) = try core.sync { try core.text(id) }
            let data = Data(text.utf8)
            return BackendResponse(status: 200, headers: ["content-type": "text/markdown; charset=utf-8", "content-length": String(data.count), "cache-control": "no-store",
                                                          "x-content-hash": row.str("content_hash") ?? "", "x-content-type-options": "nosniff"], body: data)
        }

        // 播放位置（锚点）。节流写入；body：{b, h, t, n?, final?, client?, playing?}
        b.register("POST", "docs/{id}/playhead") { req, args in
            let id = try docID(args)
            return try core.sync {
                _ = try core.require(id)
                let body = try req.docsJSON()
                // _anchor_in({b, h, t})
                var ab: Int?, ah: String?, at: String?
                let vb = body.get("b")
                if !vb.isNull {
                    switch vb {
                    case .int(let i) where i >= 0: ab = i
                    case .big(let s) where !s.hasPrefix("-"): throw docsServerError("Python int too large to convert to SQLite INTEGER")
                    default: throw ApiError(400, "anchor.b 必须是非负整数")
                    }
                }
                let vh = body.get("h")
                if !vh.isNull {
                    guard let h = vh.string, reAnchorH.match(h) != nil else { throw ApiError(400, "anchor.h 必须是 8 码十六进位") }
                    ah = h
                }
                let vt = body.get("t")
                if !vt.isNull { at = try CoreDocs.needStr("anchor.t", vt, 80, allowEmpty: true) }
                guard let ab else { throw ApiError(400, "需要 b（区块序号）") }
                let vc = body.get("client")
                var client: String?
                if !vc.isNull {
                    guard let c = vc.string, reClient.match(c) != nil else { throw ApiError(400, "client 必须是事件流的 id（8–64 个英数字）") }
                    client = c
                }
                let vn = body.get("n")
                var n: Int?
                if !vn.isNull {
                    switch vn {
                    case .int(let i) where i >= 0: n = i
                    case .big(let s) where !s.hasPrefix("-"): n = Int.max
                    default: throw ApiError(400, "n 必须是非负整数（正在播的语音片段序号）")
                    }
                }
                let written = try core.throttleSubmit("pos", id, .pos(b: ab, h: ah, t: at), final: body.get("final").isTrue)
                let scheduled = try core.setPlayhead(id, b: ab, client: client, n: n, playing: body.get("playing").isTrue)
                if scheduled { core.onPlayheadScheduled?(id) }       // App.touch_played（音频文件的 last_played）属于合成那一组，还没搬
                return docsJSON(200, ["ok": true, "written": written, "scheduled": scheduled, "current": core.current == id])
            }
        }

        b.register("POST", "docs/{id}/heard") { req, args in
            let id = try docID(args)
            return try core.sync {
                _ = try core.require(id)
                let body = try req.docsJSON()
                var ranges: [[Int]] = []
                var ok = false
                if case .arr(let a) = body.get("ranges") {
                    ok = true
                    for r in a {
                        guard case .arr(let pair) = r, pair.count == 2, let x = pair[0].pureInt, let y = pair[1].pureInt, x >= 0, y >= 0 else { ok = false; break }
                        ranges.append([x, y])
                    }
                }
                if !ok { throw ApiError(400, "ranges 必须是非负整数的 [[起,迄],…] 清单") }
                let written = try core.throttleSubmit("heard", id, .heard(CoreDocs.mergeRanges(ranges)), final: body.get("final").isTrue)
                return docsJSON(200, ["ok": true, "written": written])
            }
        }

        // 书库的归档／取消归档：{archived: true|false}
        b.register("POST", "docs/{id}/archive") { req, args in
            let id = try docID(args)
            guard case .bool(let on) = try req.docsJSON().get("archived") else { throw ApiError(400, "archived 必须是 true 或 false") }
            return try core.sync {
                let (doc, queueChanged) = try core.archive(id, on)
                try core.playlistsChanged(queueChanged)
                return docsJSON(200, ["doc": doc, "queue_changed": queueChanged, "playlists": try core.playlistsPayload()])
            }
        }

        // 标出这篇哪些章节是实证部分。body：{headings: [{text, level, start}], force?}。已经标过、且标题清单相同就直接回传；force＝true 重新标
        b.register("POST", "docs/{id}/sections") { req, args in
            let id = try docID(args)
            return try await labelSections(core, id, try req.docsJSON())
        }

        // 改一节属于哪个部分（D3）。body：{heading, part}。子节跟着改；改过的记下来，重新标注时不盖掉
        b.register("POST", "docs/{id}/sections/part") { req, args in
            let id = try docID(args)
            return try core.sync {
                _ = try core.require(id)
                let body = try req.docsJSON()
                guard let heading = body.get("heading").string, let part = body.get("part").string, CoreDocs.partKeys.contains(part) else {
                    throw ApiError(400, "需要 heading 与 part（\(CoreDocs.partKeys.joined(separator: "、"))）")
                }
                guard let cur = try core.sections(id), case .arr(let hs)? = cur["headings"] else { throw ApiError(409, "这篇尚未划分各节所属部分") }
                let texts = hs.map { $0.string ?? "" }
                guard let at = texts.firstIndex(of: heading) else { throw ApiError(404, "这篇没有这个标题") }
                var levels: [Int] = []
                if case .arr(let l)? = cur["levels"], l.count == texts.count { levels = l.map { if case .int(let i) = $0 { return i }; return 2 } }
                var parts: [String] = []
                if case .arr(let ps)? = cur["parts"], ps.count == texts.count { parts = ps.map { $0.string ?? "other" } }
                else {      // 以前只分了实证与不是的：实证的先当作「结果」，其余当作「其他」
                    var emp: Set<String> = []
                    if case .arr(let e)? = cur["empirical"] { emp = Set(e.compactMap { $0.string }) }
                    parts = texts.map { emp.contains($0) ? "results" : "other" }
                }
                var edited: [(String, PJ)] = []
                if case .obj(let e)? = cur["edited"] { edited = e }
                var changed = [at]
                if !levels.isEmpty { var k = at + 1; while k < texts.count, levels[k] > levels[at] { changed.append(k); k += 1 } }
                for k in changed {
                    parts[k] = part
                    edited.removeAll { $0.0 == texts[k] }
                    edited.append((texts[k], .str(part)))
                }
                let data = CoreDocs.sectionsData(texts: texts, levels: levels, parts: parts, edited: edited, by: cur["by"]?.string ?? "user")
                try core.setSections(id, data)
                return docsJSON(200, ["sections": data.any, "changed": changed.count])
            }
        }
    }
}

// ---------- 标出实证章节（classify_sections）----------
extension CoreDocs {
    struct Heading { let text: String; let level: PJ; let start: String
        var levelNumber: Int { if case .int(let i) = level { return i }; return 1 }
    }
    static let sectionsSystem = """
    你判断一篇学术论文的各个章节是不是「实证部分」。输入 JSON {"title", "headings":[{"i","level","text","start"}]}：level 是标题层级，
    start 是这一节开头的一段文字。

    实证部分：资料与样本、受访者或参与者、研究设计、实验程序与操弄、变量与测量、方法与估计、分析、结果、稳健性检验，
    以及「Study 1／研究一」这类报告一项研究的方法与结果的章节；附录里的补充分析、表格与问卷也算。
    不是实证部分：摘要、引言、理论、文献回顾、假设（含单独列出假设的章节）、背景与制度脉络、讨论、结论、限制与未来研究。
    父章节是实证的，底下的子章节一律算实证；父章节不是实证的，子章节各自判断。题名、参考文献、致谢、作者信息列为不是。
    一节里同时有理论与结果时，看这一节主要在做什么。

    输出 JSON：{"empirical":[i, ...]}，只列实证章节的 i。只输出 JSON。
    """
    static let reSectionsRule = DocsPy.Regex(
        DocsPy.B + "(data|dataset|sample|samples|participants|respondents|subjects|method|methods|methodology|measures?|measurement|"
        + "design|procedures?|materials|manipulation|stimuli|variables?|operationali[sz]ation|estimation|model specification|"
        + "analys[ie]s|results?|findings|robustness|empirical|study \\d|experiment \\d|survey|appendix)" + DocsPy.B + "|"
        + "资料|数据|样本|受访者|参与者|研究设计|实验|程序|测量|变量|变项|方法|估计|分析|结果|发现|稳健|实证|附录", ignoreCase: true)
    static let reSectionsNot = DocsPy.Regex(
        DocsPy.B + "(introduction|theory|theoretical|literature|hypothes[ie]s|background|discussion|conclusions?|implications|limitations)" + DocsPy.B + "|"
        + "引言|导论|绪论|理论|文献|假设|背景|讨论|结论|意涵|限制", ignoreCase: true)

    // ---------- 各节分部分（D2）----------
    static let partKeys = ["intro", "theory", "design", "results", "discussion", "other"]
    static let partNames = ["intro": "引言", "theory": "理论与文献", "design": "研究设计与数据", "results": "结果", "discussion": "讨论与结论", "other": "其他"]
    static let empiricalParts: Set<String> = ["design", "results"]      // 跳过实证时跳的两个部分
    static let partsSystem = """
    你把一篇学术论文的各个章节归到六个部分之一。输入 JSON {"title", "headings":[{"i","level","text","start"}]}：level 是标题层级，
    start 是这一节开头的一段文字。

    intro：引言、问题的提出。
    theory：文献回顾、理论、假设（含单独列出假设的章节）、背景与制度脉络。
    design：资料与样本、受访者或参与者、研究设计、实验程序与操弄、变量与测量、方法与估计。
    results：分析、结果、稳健性检验，以及「Study 1／研究一」这类报告一项研究的方法与结果的章节；附录里的补充分析、表格与问卷也算。
    discussion：讨论、结论、限制与未来研究、意涵。
    other：摘要、题名、作者信息、致谢、参考文献、不含分析的附录。
    子章节跟着父章节，除非它明显属于别的部分。一节里同时有几种内容时，看这一节主要在做什么。

    输出 JSON：{"parts":[{"i":0,"part":"intro"}, ...]}，每个章节一项，part 只用上面六个词。只输出 JSON。
    """
    static let reDesign = DocsPy.Regex(
        DocsPy.B + "(data|dataset|sample|samples|participants|respondents|subjects|method|methods|methodology|measures?|measurement|"
        + "design|procedures?|materials|manipulation|stimuli|variables?|operationali[sz]ation|estimation|model specification|survey)" + DocsPy.B + "|"
        + "资料|数据|样本|受访者|参与者|研究设计|程序|测量|变量|变项|方法|估计", ignoreCase: true)
    static let reIntro = DocsPy.Regex(DocsPy.B + "(introduction)" + DocsPy.B + "|引言|导论|绪论", ignoreCase: true)
    static let reTheory = DocsPy.Regex(DocsPy.B + "(theory|theoretical|literature|hypothes[ie]s|background)" + DocsPy.B + "|理论|文献|假设|背景", ignoreCase: true)
    static let reDiscussion = DocsPy.Regex(DocsPy.B + "(discussion|conclusions?|implications|limitations)" + DocsPy.B + "|讨论|结论|意涵|限制", ignoreCase: true)

    // 存下来的样子：empirical 仍是「跳过实证」认的那份清单（design 与 results 两部分的标题），另带每个标题的层级、部分和用户改过的
    static func sectionsData(texts: [String], levels: [Int], parts: [String], edited: [(String, PJ)], by: String) -> PJ {
        let emp = zip(texts, parts).filter { empiricalParts.contains($0.1) }.map { $0.0 }
        return .obj([("empirical", .arr(emp.map { .str($0) })), ("headings", .arr(texts.map { .str($0) })), ("by", .str(by)), ("at", .str(CoreTime.nowISO())),
                     ("levels", .arr(levels.map { .int($0) })), ("parts", .arr(parts.map { .str($0) })), ("edited", .obj(edited))])
    }
    // 回 (每个标题的部分, by)。替身照标题的关键词分（实证与否和 classifySections 的替身一致）；否则问模型
    func classifyParts(title: String?, _ headings: [Heading]) async throws -> ([String], String) {
        if fakeEngines.contains("deepseek") {
            var out: [String] = [], parent: (level: Int, part: String)?
            for x in headings {
                if let p = parent, x.levelNumber > p.level { out.append(p.part); continue }
                parent = nil
                let t = x.text
                if CoreDocs.reSectionsRule.found(t) && !CoreDocs.reSectionsNot.found(t) {
                    let part = CoreDocs.reDesign.found(t) ? "design" : "results"
                    out.append(part); parent = (x.levelNumber, part)
                } else {
                    out.append(CoreDocs.reIntro.found(t) ? "intro" : CoreDocs.reTheory.found(t) ? "theory" : CoreDocs.reDiscussion.found(t) ? "discussion" : "other")
                }
            }
            return (out, "rule")
        }
        if dev && !PreviewServices.allowed { throw ApiError(403, PreviewServices.paidOffMessage) }
        let user = PJ.obj([("title", title.map { .str($0) } ?? .null),
                           ("headings", .arr(headings.enumerated().map { i, x in .obj([("i", .int(i)), ("level", x.level), ("text", .str(x.text)), ("start", .str(x.start))]) }))]).dumps()
        // 走「章节标注」登记的那一家（G2）；默认是 DeepSeek，请求与原来相同
        let (res, usage, by) = try JobsSections.json(app: app, system: CoreDocs.partsSystem, user: user, maxTokens: 4000)
        guard case .obj = res, case .arr(let list) = res.get("parts") else { throw ApiError(502, "模型未按格式返回各节的划分") }
        var got: [Int: String] = [:]
        for v in list { if case .int(let i) = v.get("i"), i >= 0, i < headings.count, let p = v.get("part").string, CoreDocs.partKeys.contains(p) { got[i] = p } }
        // 模型漏掉的：子节跟着父节，顶层的算「其他」
        var out: [String] = [], stack: [(level: Int, part: String)] = []
        for (i, x) in headings.enumerated() {
            while let last = stack.last, last.level >= x.levelNumber { stack.removeLast() }
            let part = got[i] ?? stack.last?.part ?? "other"
            out.append(part); stack.append((x.levelNumber, part))
        }
        let day = { () -> String in let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"; return f.string(from: Date()) }()
        let kinds = LLMUsage.kinds(for: by)
        for (k, n) in [(kinds.prompt, usage.inTokens), (kinds.cached, usage.hit), (kinds.completion, usage.out)] where n != 0 {
            try db.tx { try db.run("INSERT INTO usage(day, kind, amount) VALUES(?,?,?) ON CONFLICT(day, kind) DO UPDATE SET amount=amount+excluded.amount", [day, k, n]) }
        }
        return (out, by)
    }

    // 父章节是实证的，子章节一并算；picked(i, 标题) 说这一个章节自己算不算
    private static func withChildren(_ headings: [Heading], _ picked: (Int, Heading) -> Bool) -> [String] {
        var out: [String] = [], parent: Int?
        for (i, x) in headings.enumerated() {
            if let p = parent, x.levelNumber > p { out.append(x.text); continue }
            parent = nil
            if picked(i, x) { out.append(x.text); parent = x.levelNumber }
        }
        return out
    }
    // 回 (实证章节的标题文字, by)。替身（fakeEngines 有 deepseek）：照标题的关键词判断；否则问 DeepSeek
    func classifySections(title: String?, _ headings: [Heading]) async throws -> ([String], String) {
        if fakeEngines.contains("deepseek") {
            return (CoreDocs.withChildren(headings) { _, x in CoreDocs.reSectionsRule.found(x.text) && !CoreDocs.reSectionsNot.found(x.text) }, "rule")
        }
        if dev && !PreviewServices.allowed { throw ApiError(403, PreviewServices.paidOffMessage) }
        let user = PJ.obj([("title", title.map { .str($0) } ?? .null),
                           ("headings", .arr(headings.enumerated().map { i, x in .obj([("i", .int(i)), ("level", x.level), ("text", .str(x.text)), ("start", .str(x.start))]) }))]).dumps()
        // 走「章节标注」登记的那一家（G2）；默认是 DeepSeek，请求与原来相同
        let (res, usage, by) = try JobsSections.json(app: app, system: CoreDocs.sectionsSystem, user: user, maxTokens: 2000)
        guard case .obj = res else { throw docsServerError("'\(res.typeName)' object has no attribute 'get'") }
        var idx: Set<Int> = []
        if case .arr(let a) = res.get("empirical") {
            for v in a {
                switch v {
                case .int(let i) where i >= 0 && i < headings.count: idx.insert(i)
                case .bool(let b) where (b ? 1 : 0) < headings.count: idx.insert(b ? 1 : 0)
                default: break
                }
            }
        } else if res.get("empirical").truthy { throw docsServerError("'\(res.get("empirical").typeName)' object is not iterable") }
        let out = CoreDocs.withChildren(headings) { i, _ in idx.contains(i) }
        // Usage.add：记进 usage 表（每天每种用量）
        let day = { () -> String in let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"; return f.string(from: Date()) }()
        let kinds = LLMUsage.kinds(for: by)
        for (k, n) in [(kinds.prompt, usage.inTokens), (kinds.cached, usage.hit), (kinds.completion, usage.out)] where n != 0 {
            try db.tx { try db.run("INSERT INTO usage(day, kind, amount) VALUES(?,?,?) ON CONFLICT(day, kind) DO UPDATE SET amount=amount+excluded.amount", [day, k, n]) }
        }
        return (out, by)
    }

    // secret_get：钥匙圈（服务「論文朗讀器」）里的密钥；读过一次就记着
    private static let secretLock = NSLock()
    private static var secrets: [String: String] = [:]
    static func secret(_ name: String) -> String {
        #if os(iOS)
        return LLMKeychain.system.read(LLMKeychain.service, name)
        #else
        secretLock.lock(); defer { secretLock.unlock() }
        if let v = secrets[name] { return v }
        var v = ""
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = ["find-generic-password", "-a", name, "-s", LLMKeychain.service, "-w"]
        let out = Pipe()
        p.standardOutput = out; p.standardError = Pipe()
        if (try? p.run()) != nil {
            let d = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            if p.terminationStatus == 0 { v = DocsPy.strip(String(decoding: d, as: UTF8.self)) }
        }
        secrets[name] = v
        return v
        #endif
    }
}
