import Foundation

// 综述的生成与更新（L4）、对照表的自定列（L8）。两样都要调用模型，都先报价、由用户开始。
//   GET    collections/{id}/review            {review, job}：现有的综述（生成日期、所据文献、出处表、还没纳入的文献）与在做的工作
//   GET    collections/{id}/review/quote      报价：覆盖率（各篇有什么材料）、分几批、估计的 token 与金额（设置里填了单价才有）
//   POST   collections/{id}/review            {length?: short｜medium｜long, focus?: 另外的要求, wait?: 等做完再回}
//   GET    collections/{id}/columns           {columns, job}：自定列与各篇的格子
//   GET    collections/{id}/columns/quote     报价：还没抽的有几篇、其中几篇有全文、估计的 token 与金额
//   POST   collections/{id}/columns           {name, question, wait?}：新加一列，或给已有的列补上还没抽的文献
//   DELETE collections/{id}/columns/{name}
//
// 综述只用书库里已有的单篇产物作材料，不重读全文：题录、摘要、摘要的综合要点、论断（带页码和原文）。
// 材料里的每一条有一个编号（P3.A 摘要、P3.S2 综合要点、P3.C5 论断）。分两步：
//   第一步（每批一次）：从材料里列出候选要点（共识、分歧、空白、发现），每条带出处编号；
//   第二步（一次）：照候选要点成文，一句一句给出处编号。
// 核对是机械的：出处编号必须在材料里，不在的拿掉；一句话没有任何有效出处就标「〔未标出处〕」。
// 模型标为研究空白的句子（gap）例外：没有有效出处时不标、不计入未标出处，因为它说的是这批文献整体；
// 这样的句子所在的一节，小标题下先加一句说明。空白句涉及其中几篇时照常标那几篇的出处。
// 写进说明页的是 Markdown：句子后面跟 [1][2]，文末「出处」一节逐条列出文献、页码和原文。出处表另存一份（collection_reviews），界面点 [n] 用它。
// 更新时，说明页里不是上一版综述原文的段落（手写的、改过的）留在文末「保留的手写内容」一节，其中的 [n] 换成新的编号。
final class CollectionReview: @unchecked Sendable {
    let app: CoreApp, col: CoreCollections, core: CoreDocs
    var db: CoreDB { app.db }
    var lib: PaperLib { col.lib }
    init(_ app: CoreApp) { self.app = app; col = CoreCollections(app); core = CoreDocs.shared(app) }

    static let lengths: [(String, Int)] = [("short", 600), ("medium", 1200), ("long", 2400)]
    static let batchChars = 36_000, paperChars = 2_600, claimsPer = 12, itemsPer = 8, papersMax = 400, focusMax = 500
    static let keptHeading = CoreCollections.keptHeading, sourcesHeading = CoreCollections.sourcesHeading, unsourced = "〔未标出处〕"

    struct Source { var key: String, paper: String, kind: String, text: String, page: Int?, quote: String }
    struct Material { var id: String, head: String, body: String, sources: [Source], level: String, short: String = "" }
    // 「Ross 等（1996）」：模型在正文里漏写了 P3 这类编号时拿来替换
    static func shortName(_ authors: String, _ year: Int) -> String {
        let parts = authors.components(separatedBy: CharacterSet(charactersIn: ",;，；")).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let first = parts.first else { return year > 0 ? "该文（\(year)）" : "该文" }
        let words = first.split(separator: " ").map(String.init)
        // 「Ross, L., Ward, A.」是姓在前，「Lee Ross, Mark Lepper」是姓在后
        let surname = words.count == 1 ? first : (words.last ?? first)
        let initials = parts.dropFirst().filter { $0.replacingOccurrences(of: ".", with: "").count <= 2 }.count
        let people = words.count == 1 ? parts.count - initials : parts.count
        return surname + (people > 1 ? " 等" : "") + (year > 0 ? "（\(year)）" : "")
    }
    private static let tagInText = PLRe("(?<![\\[A-Za-z0-9.])P(\\d{1,3})(?![.\\dA-Za-z])")

    // ---------- 材料 ----------
    private func clip(_ s: String, _ n: Int) -> String {
        let t = DocsPy.strip(s).replacingOccurrences(of: "\n", with: " ")
        return DocsPy.len(t) <= n ? t : DocsPy.prefix(t, n) + "…"
    }
    private static func intOf(_ v: Any?) -> Int? {
        if let n = v as? NSNumber, !(v is NSNull) { return n.intValue > 0 ? n.intValue : nil }
        return nil
    }
    func materials(_ ids: [String]) -> [Material] {
        let byId = lib.index().byId
        var out: [Material] = []
        for (i, id) in ids.enumerated() {
            let tag = "P\(i + 1)"
            let p = byId[id]
            var head = "[\(tag)] " + (p?.authors.isEmpty == false ? p!.authors : "（作者不详）") + (p.map { $0.year > 0 ? "（\($0.year)）" : "" } ?? "") + ". " + (p?.title ?? id)
            if let j = p?.journal, !j.isEmpty { head += ". " + j }
            var lines: [String] = [], sources: [Source] = [], level = "meta"
            if let dir = try? lib.paperDir(id) {
                if let a = PaperLibText.abstractFromMeta(PLFile.json(dir + "/meta.json")) {
                    let t = clip(a.en.isEmpty ? a.zh : a.en, 700)
                    if !t.isEmpty { lines.append("[\(tag).A] 摘要：" + t); sources.append(Source(key: tag + ".A", paper: id, kind: "abstract", text: t, page: nil, quote: "")); level = "abstract" }
                }
                if let d = try? PaperLibDigest.digest(id, lib: lib) {
                    if let s = d["summary"] as? [String: Any], let blocks = s["synthesis"] as? [[String: Any]] {
                        var n = 0
                        for b in blocks {
                            let label = b["label"] as? String ?? ""
                            for item in (b["items"] as? [String]) ?? [] where n < Self.itemsPer {
                                n += 1
                                let t = clip((label.isEmpty ? "" : label + "：") + item, 300)
                                lines.append("[\(tag).S\(n)] 要点：" + t)
                                sources.append(Source(key: "\(tag).S\(n)", paper: id, kind: "summary", text: t, page: nil, quote: ""))
                            }
                        }
                        if n > 0 { level = "summary" }
                    }
                    if let claims = d["claims"] as? [[String: Any]] {
                        var n = 0
                        for c in claims where n < Self.claimsPer {
                            let text = clip(c["claim"] as? String ?? "", 320), quote = c["quote"] as? String ?? ""
                            if text.isEmpty { continue }
                            n += 1
                            let page = Self.intOf(c["page"])
                            var extra: [String] = []
                            if let k = c["evidence_type"] as? String, !k.isEmpty { extra.append(k) }
                            if let pg = page { extra.append("第 \(pg) 页") }
                            if let s = Self.intOf(c["sample_n"]) { extra.append("N=\(s)") }
                            if let e = c["effect_size"] as? String, !e.isEmpty { extra.append("效应 " + clip(e, 60)) }
                            if let s = c["scope"] as? String, !s.isEmpty { extra.append("范围 " + clip(s, 60)) }
                            lines.append("[\(tag).C\(n)] 论断" + (extra.isEmpty ? "" : "（" + extra.joined(separator: "；") + "）") + "：" + text)
                            sources.append(Source(key: "\(tag).C\(n)", paper: id, kind: "claim", text: text, page: page, quote: clip(quote, 400)))
                        }
                        if n > 0 { level = "claims" }
                    }
                }
            }
            // 一篇太长就从后面丢（论断在最后，先丢的是排在后面的论断）
            var body = lines.joined(separator: "\n")
            while DocsPy.len(body) > Self.paperChars, lines.count > 1 {
                lines.removeLast(); sources.removeLast(); body = lines.joined(separator: "\n")
            }
            out.append(Material(id: id, head: head, body: body, sources: sources, level: level, short: Self.shortName(p?.authors ?? "", p?.year ?? 0)))
        }
        return out
    }
    static func text(_ m: Material) -> String { m.body.isEmpty ? m.head + "\n（只有题录）" : m.head + "\n" + m.body }
    static func batches(_ ms: [Material]) -> [[Material]] {
        var out: [[Material]] = [], cur: [Material] = [], size = 0
        for m in ms {
            let n = DocsPy.len(text(m))
            if !cur.isEmpty, size + n > batchChars { out.append(cur); cur = []; size = 0 }
            cur.append(m); size += n
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    // ---------- 报价 ----------
    // 单价跟着「综述与其他」实际用的那一家（G2）
    private func prices() -> (Double, Double)? { ProvidersCore.prices(app, for: .chat) }
    private func money(_ tokensIn: Int, _ tokensOut: Int) -> Any {
        guard let (i, o) = prices() else { return NSNull() }
        let yuan: Double = Double(tokensIn) / 1e6 * i + Double(tokensOut) / 1e6 * o
        let rounded: Double = (yuan * 1000).rounded() / 1000
        return rounded
    }
    static func target(_ length: String) throws -> Int {
        guard let n = lengths.first(where: { $0.0 == length })?.1 else { throw ApiError(400, "length 只能是 short、medium 或 long") }
        return n
    }
    func memberIds(_ id: String) throws -> [String] {
        _ = try col.row(id)
        guard lib.available() else { throw ApiError(409, "暂时无法读取书库") }
        return try col.members(id, try col.meta(id)).items.map { $0.id }
    }
    func quote(_ id: String, length: String) throws -> [String: Any] {
        let chars = try Self.target(length), ids = try memberIds(id)
        guard !ids.isEmpty else { throw ApiError(409, "该主题或项目中尚无书库文献") }
        guard ids.count <= Self.papersMax else { throw ApiError(409, "文献超过 \(Self.papersMax) 篇，请先缩小范围") }
        let ms = materials(ids), bs = Self.batches(ms)
        var cover: [String: Int] = ["claims": 0, "summary": 0, "abstract": 0, "meta": 0]
        for m in ms { cover[m.level, default: 0] += 1 }
        let matTok = ms.reduce(0) { $0 + AskText.estTokens(Self.text($1)) }
        let pointsTok: Int = bs.count * 1200
        let tokensIn: Int = matTok + bs.count * 500 + pointsTok + 700
        let tokensOut: Int = pointsTok + chars * 12 / 10
        var out: [String: Any] = ["papers": ids.count, "coverage": cover, "batches": bs.count, "calls": bs.count + 1, "length": length, "target_chars": chars]
        out["tokens_in"] = tokensIn; out["tokens_out"] = tokensOut; out["cost"] = money(tokensIn, tokensOut)
        out["model"] = LLMRegistry.shared(app).provider(for: .chat).name
        return out
    }

    // ---------- 调用模型 ----------
    static let systemA = """
你是社会科学的研究助理。下面是一批文献的材料：每篇有题录，以及带编号的摘要（.A）、综合要点（.S）、论断（.C）。
请只根据这些材料，列出这批文献合起来的候选要点，供之后写综述用。四类：
- 共识：两篇以上文献支持的同一个结论；
- 分歧：文献之间结论、方法或适用范围上的不一致；
- 空白：这批文献没有回答、或只有个别文献触及的问题；
- 发现：值得写进综述的单篇结论。
每条要点必须写明它依据材料里的哪几条（编号原样照抄，例如 P3.C2）。「空白」可以没有出处，其余必须有。
不要使用材料以外的知识，不要推测材料里没有的数字。用简体中文。
只输出 JSON：{"points": [{"type": "共识｜分歧｜空白｜发现", "text": "要点", "sources": ["P1.C2", "P4.S1"]}]}，10 到 25 条。
"""
    static let systemB = """
你是社会科学的研究助理。下面是从一批文献里整理出来的候选要点（每条带出处编号）和这批文献的题录。
请据此写一篇文献综述。要求：
- 用规范的学术书面语，简体中文；提到文献时写「作者（年份）」，例如「Ross 与 Ward（1996）」。正文里不要出现 P1、P3.C2 这类编号，编号只写在 sources 里。
- 每段 2 到 5 句，一段只讲一层意思；一节可以有好几段。数字只挑最能说明问题的写，不要把材料里的统计量逐个罗列。
- 按内容分成几节，每节一个小标题；章节不固定模板，照材料本身的结构来分。先写这批文献共同关心的问题，再写主要结论与分歧，最后写尚未解决的问题。
- 一句话一个条目。每句话写明它依据的出处编号（照抄候选要点里的编号）；综合几条要点的句子把几个编号都写上。
- 只写候选要点支持的内容，不添加要点以外的事实、数字或文献。
- 指出研究空白的句子（这批文献没有回答、或只有个别文献触及的问题）加上 "gap": true。这类句子就整批文献而言时 sources 可以为空；只涉及其中几篇时照常写那几篇的编号。其余句子不写 gap。
只输出 JSON：{"title": "综述的标题", "sections": [{"heading": "小标题", "paragraphs": [[{"text": "一句话。", "sources": ["P1.C2"]}, {"text": "指出研究空白的一句话。", "sources": [], "gap": true}]]}]}
"""
    private func call(_ system: String, _ user: String, _ maxTokens: Int, _ check: (PJ) -> String?) throws -> PJ {
        var prompt = user, why = ""
        for _ in 0..<2 {
            let raw = try JobsLLM.chatOnce(app: app, messages: [("system", system), ("user", prompt)], maxTokens: maxTokens, what: "生成综述", jsonMode: true, timeout: 300, temperature: 0.3).text
            if let v = JobsSummary.parseJSON(raw) {
                guard let bad = check(v) else { return v }
                why = bad
            } else { why = "回的不是 JSON 对象" }
            prompt = user + "\n\n上一次的输出不合格（\(why)），请重新输出合格的 JSON。"
        }
        throw ApiError(502, "模型的输出不符合要求：\(why)。说明未作改动，请稍后重试")
    }
    private static func strings(_ v: PJ) -> [String] { (v.array ?? []).compactMap { $0.string }.map { DocsPy.strip($0) }.filter { !$0.isEmpty } }

    struct Point { var type: String, text: String, sources: [String] }
    private func points(_ batch: [Material], focus: String, fake: Bool) throws -> [Point] {
        let valid = Set(batch.flatMap { $0.sources.map { $0.key } })
        if fake {
            return batch.compactMap { m in m.sources.first.map { Point(type: "发现", text: "〔替身〕" + DocsPy.prefix(m.head, 60), sources: [$0.key]) } }
        }
        let user = batch.map(Self.text).joined(separator: "\n\n") + (focus.isEmpty ? "" : "\n\n使用者另外的要求：" + focus)
        let v = try call(Self.systemA, user, 3000) { v in
            guard let a = v.get("points").array, !a.isEmpty else { return "没有 points" }
            return nil
        }
        var out: [Point] = []
        for p in v.get("points").array ?? [] {
            let text = DocsPy.strip(p.get("text").string ?? ""), type = DocsPy.strip(p.get("type").string ?? "发现")
            let src = Self.strings(p.get("sources")).filter { valid.contains($0) }
            if text.isEmpty || (src.isEmpty && type != "空白") { continue }           // 出处对不上的要点不用
            out.append(Point(type: type, text: text, sources: src))
        }
        guard !out.isEmpty else { throw ApiError(502, "模型给出的要点均无法对应出处，说明未作改动，请稍后重试") }
        return out
    }

    struct Sentence { var text: String, sources: [String], gap: Bool }
    struct Draft { var title: String, sections: [(heading: String, paragraphs: [[Sentence]])] }
    // 替身：照模型该回的样子造一份 JSON，和真的回答走同一段读取，gap 字段的读法也就在检查之内
    private static func fakeDraft(_ pts: [Point]) -> PJ {
        func s(_ text: String, _ sources: [String], gap: Bool? = nil) -> PJ {
            var kv: [(String, PJ)] = [("text", .str(text)), ("sources", .arr(sources.map { .str($0) }))]
            if let g = gap { kv.append(("gap", .bool(g))) }
            return .obj(kv)
        }
        let first = Array(pts.first?.sources.prefix(1) ?? [])
        // 空白句：没有出处的不标；有出处的照标；编号对不上的当作没有出处；gap 为 false 的照标照计
        let gaps = [s("〔替身〕这一问题尚无文献回答。", [], gap: true), s("〔替身〕这一问题只有个别文献触及。", first, gap: true),
                    s("〔替身〕这一问题的出处编号对不上。", ["P999.C1"], gap: true), s("〔替身〕这一句不是空白，也没有出处。", [], gap: false)]
        // 带一个不存在的编号：核对时要拿掉。这一节在空白一节之后，又只有带出处的空白句，节首不该有说明
        let para = pts.prefix(6).map { s($0.text + "。", $0.sources + ["P999.C1"]) }
            + [s("〔替身〕这一句没有出处。", []), s("〔替身〕这一问题只有一篇触及。", first, gap: true)]
        let secs: [(String, [PJ])] = [("尚未解决的问题", gaps), ("概述", para)]
        return .obj([("title", .str("〔替身〕综述")), ("sections", .arr(secs.map { .obj([("heading", .str($0.0)), ("paragraphs", .arr([.arr($0.1)]))]) }))])
    }
    private func write(_ pts: [Point], _ ms: [Material], chars: Int, focus: String, fake: Bool) throws -> Draft {
        let v: PJ
        if fake { v = Self.fakeDraft(pts) } else {
            var user = "候选要点：\n" + pts.enumerated().map { "\($0.offset + 1). 〔\($0.element.type)〕\($0.element.text)" + ($0.element.sources.isEmpty ? "" : "（出处：" + $0.element.sources.joined(separator: "、") + "）") }.joined(separator: "\n")
            user += "\n\n文献：\n" + ms.map { $0.head }.joined(separator: "\n")
            user += "\n\n篇幅：正文约 \(chars) 个汉字。" + (focus.isEmpty ? "" : "\n使用者另外的要求：" + focus)
            v = try call(Self.systemB, user, min(8000, chars * 3 + 1200)) { v in
                guard let secs = v.get("sections").array, !secs.isEmpty else { return "没有 sections" }
                for s in secs { guard let ps = s.get("paragraphs").array, !ps.isEmpty, ps.allSatisfy({ ($0.array ?? []).allSatisfy { $0.get("text").string != nil } && !($0.array ?? []).isEmpty }) else { return "paragraphs 的格式不对：每段是句子的数组，每句是 {text, sources}" } }
                return nil
            }
        }
        var d = Draft(title: DocsPy.strip(v.get("title").string ?? ""), sections: [])
        for s in v.get("sections").array ?? [] {
            let paras: [[Sentence]] = (s.get("paragraphs").array ?? []).map { p in
                (p.array ?? []).compactMap { x in
                    var t = DocsPy.strip(x.get("text").string ?? "")
                    // 正文里漏出来的 P3 换成「作者（年份）」
                    let ns = t as NSString
                    for r in Self.tagInText.re.matches(in: t, range: NSRange(location: 0, length: ns.length)).reversed() {
                        let k = Int(ns.substring(with: r.range(at: 1))) ?? 0
                        if k >= 1, k <= ms.count { t = (t as NSString).replacingCharacters(in: r.range, with: ms[k - 1].short) }
                    }
                    return t.isEmpty ? nil : Sentence(text: t, sources: Self.strings(x.get("sources")), gap: x.get("gap").isTrue)
                }
            }.filter { !$0.isEmpty }
            if !paras.isEmpty { d.sections.append((DocsPy.strip(s.get("heading").string ?? ""), paras)) }
        }
        guard !d.sections.isEmpty else { throw ApiError(502, "模型未生成正文，说明未作改动，请稍后重试") }
        return d
    }

    // ---------- 成文、核对、保留手写内容 ----------
    private static func sourceJSON(_ s: Source) -> PJ {
        .obj([("key", .str(s.key)), ("paper_id", .str(s.paper)), ("kind", .str(s.kind)), ("text", .str(s.text)), ("page", s.page.map { .int($0) } ?? .null), ("quote", .str(s.quote))])
    }
    private static func sourceFrom(_ v: PJ) -> Source {
        Source(key: v.get("key").string ?? "", paper: v.get("paper_id").string ?? "", kind: v.get("kind").string ?? "", text: v.get("text").string ?? "",
               page: v.get("page").pureInt, quote: v.get("quote").string ?? "")
    }
    private static func same(_ a: Source, _ b: Source) -> Bool { a.paper == b.paper && a.kind == b.kind && a.text == b.text && a.page == b.page }
    static func sourceLine(_ n: Int, _ s: Source) -> String {
        var t = "[\(n)] [[\(s.paper)]]"
        switch s.kind {
        case "claim": t += (s.page.map { "，第 \($0) 页" } ?? "") + "：" + s.text + (s.quote.isEmpty ? "" : "（原文：" + s.quote + "）")
        case "summary": t += "，摘要要点：" + s.text
        default: t += "，摘要"
        }
        return t
    }
    private static let marker = PLRe("\\[(\\d{1,4})\\]")
    static func paragraphs(_ text: String) -> [String] {
        text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n").map { DocsPy.strip($0) }.filter { !$0.isEmpty }
    }
    // 综述正文（不含出处一节）与用到的出处，按第一次出现的先后编号
    private func render(_ d: Draft, _ ms: [Material]) -> (body: String, used: [Source], sentences: Int, bare: Int, dropped: Int) {
        var byKey: [String: Source] = [:]
        for m in ms { for s in m.sources { byKey[s.key] = s } }
        var used: [Source] = [], number: [String: Int] = [:], parts: [String] = [], sentences = 0, bare = 0, dropped = 0
        if !d.title.isEmpty { parts.append("# " + d.title) }
        for sec in d.sections {
            if !sec.heading.isEmpty { parts.append("## " + sec.heading) }
            var lines: [String] = [], wholeGap = false
            for para in sec.paragraphs {
                var line = ""
                for s in para {
                    sentences += 1
                    var marks = "", seen = Set<Int>()
                    for k in s.sources {
                        guard let src = byKey[k] else { dropped += 1; continue }
                        if number[k] == nil { used.append(src); number[k] = used.count }
                        if let n = number[k], seen.insert(n).inserted { marks += "[\(n)]" }
                    }
                    if marks.isEmpty {
                        if s.gap { wholeGap = true } else { bare += 1; marks = Self.unsourced }
                    }
                    line += s.text + marks
                }
                lines.append(line)
            }
            if wholeGap { parts.append("这些问题是就所据的 \(ms.count) 篇文献整体而言，不对应单篇出处。") }
            parts += lines
        }
        return (parts.joined(separator: "\n\n"), used, sentences, bare, dropped)
    }
    private static func withSources(_ body: String, _ sources: [Source]) -> String {
        sources.isEmpty ? body : body + "\n\n" + sourcesHeading + "\n\n" + sources.enumerated().map { sourceLine($0.offset + 1, $0.element) }.joined(separator: "\n\n")
    }
    // 说明页里不属于上一版综述的段落；其中的 [n] 换成新出处表里的编号（新表里没有的出处接在后面）
    private func kept(note: String, previous: (text: String, sources: [Source])?, into sources: inout [Source]) -> [String] {
        let old = Set(Self.paragraphs(previous?.text ?? ""))
        var out: [String] = []
        for p in Self.paragraphs(note) where !old.contains(p) && p != Self.keptHeading && p != Self.sourcesHeading {
            guard let prev = previous else { out.append(p); continue }
            // 上一版出处表里的条目（文末那几行）不算手写
            if let m = Self.marker.match(p), let n = Int(m.group(1) ?? ""), n >= 1, n <= prev.sources.count, p == Self.sourceLine(n, prev.sources[n - 1]) { continue }
            let ns = p as NSString
            var text = "", at = 0
            for r in Self.marker.re.matches(in: p, range: NSRange(location: 0, length: ns.length)) {
                text += ns.substring(with: NSRange(location: at, length: r.range.location - at))
                at = r.range.location + r.range.length
                let n = Int(ns.substring(with: r.range(at: 1))) ?? 0
                guard n >= 1, n <= prev.sources.count else { text += ns.substring(with: r.range); continue }
                let s = prev.sources[n - 1]
                if let i = sources.firstIndex(where: { Self.same($0, s) }) { text += "[\(i + 1)]" } else { sources.append(s); text += "[\(sources.count)]" }
            }
            out.append(text + ns.substring(from: at))
        }
        return out
    }

    // ---------- 存取 ----------
    struct Stored { var at: String, model: String, options: PJ, papers: [String], text: String, sources: [Source], stats: PJ }
    func stored(_ id: String) throws -> Stored? {
        guard let r = try db.all("SELECT generated_at, model, options, paper_ids, text, sources, stats FROM collection_reviews WHERE playlist_id=?", [id]).first else { return nil }
        func j(_ k: String) -> PJ { (r[k] as? String).flatMap { PJ.parse($0) } ?? .null }
        return Stored(at: r.str("generated_at") ?? "", model: r.str("model") ?? "", options: j("options"), papers: Self.strings(j("paper_ids")), text: r.str("text") ?? "",
                      sources: (j("sources").array ?? []).map(Self.sourceFrom), stats: j("stats"))
    }
    func view(_ id: String) throws -> Any {
        guard let s = try stored(id) else { return NSNull() }
        let byId = lib.available() ? lib.index().byId : [:]
        let now = lib.available() ? ((try? col.members(id, try col.meta(id)).items.map { $0.id }) ?? []) : s.papers
        let had = Set(s.papers), nowSet = Set(now)
        let note = try col.meta(id).note ?? ""
        return ["generated_at": s.at, "model": s.model, "length": s.options.get("length").string ?? "", "focus": s.options.get("focus").string ?? "",
                "papers": s.papers.count, "stats": s.stats.any, "pending": now.filter { !had.contains($0) }, "removed": s.papers.filter { !nowSet.contains($0) }.count,
                "edited": !note.hasPrefix(s.text),
                "sources": s.sources.enumerated().map { i, x -> [String: Any] in
                    let p = byId[x.paper]
                    return ["n": i + 1, "paper_id": x.paper, "title": p?.title ?? x.paper, "authors": p?.authors ?? "", "year": p?.year ?? 0, "kind": x.kind, "text": x.text,
                            "page": x.page as Any? ?? NSNull(), "quote": x.quote]
                }] as [String: Any]
    }

    // ---------- 生成 ----------
    func generate(_ id: String, length: String, focus rawFocus: String, progress: (String) -> Void = { _ in }) throws {
        let chars = try Self.target(length), focus = DocsPy.prefix(DocsPy.strip(rawFocus), Self.focusMax)
        let fake = JobsLLM.fake(app)
        do { try NativePDF.preflight(app, .chat, "生成综述") } catch let e as JobsPaidBlocked { throw ApiError(403, e.description, ["paid_blocked": true]) }
        let (ids, ms): ([String], [Material]) = try core.sync {
            let ids = try memberIds(id)
            guard !ids.isEmpty else { throw ApiError(409, "该主题或项目中尚无书库文献") }
            guard ids.count <= Self.papersMax else { throw ApiError(409, "文献超过 \(Self.papersMax) 篇，请先缩小范围") }
            return (ids, materials(ids))
        }
        guard ms.contains(where: { !$0.sources.isEmpty }) else { throw ApiError(409, "这些文献在书库中只有题录，没有摘要或论断，无法生成带出处的综述") }
        let bs = Self.batches(ms)
        var pts: [Point] = []
        for (i, b) in bs.enumerated() {
            progress("整理要点（第 \(i + 1) 批，共 \(bs.count) 批）")
            pts += try points(b, focus: focus, fake: fake)
        }
        progress("撰写正文")
        let draft = try write(pts, ms, chars: chars, focus: focus, fake: fake)
        let r = render(draft, ms)
        var cover: [String: Int] = ["claims": 0, "summary": 0, "abstract": 0, "meta": 0]
        for m in ms { cover[m.level, default: 0] += 1 }
        try core.sync {
            let prev = try stored(id)
            var sources = r.used
            var m = try col.meta(id)
            let keep = kept(note: m.note ?? "", previous: prev.map { ($0.text, $0.sources) }, into: &sources)
            let text = Self.withSources(r.body, sources)
            let note = keep.isEmpty ? text : text + "\n\n" + Self.keptHeading + "\n\n" + keep.joined(separator: "\n\n")
            guard note.utf8.count <= CoreCollections.noteMax else { throw ApiError(409, "综述连同保留的内容过长，说明未作改动") }
            let stats = PJ.obj([("sentences", .int(r.sentences)), ("unsourced", .int(r.bare)), ("dropped_sources", .int(r.dropped)), ("kept_paragraphs", .int(keep.count)),
                                ("batches", .int(bs.count)), ("coverage", .obj(["claims", "summary", "abstract", "meta"].map { ($0, .int(cover[$0] ?? 0)) }))])
            let options = PJ.obj([("length", .str(length)), ("focus", .str(focus))])
            let now = CoreTime.nowISO()
            try db.tx {
                try db.run("INSERT INTO collection_reviews(playlist_id, generated_at, model, options, paper_ids, text, sources, stats) VALUES(?,?,?,?,?,?,?,?) "
                           + "ON CONFLICT(playlist_id) DO UPDATE SET generated_at=excluded.generated_at, model=excluded.model, options=excluded.options, paper_ids=excluded.paper_ids, "
                           + "text=excluded.text, sources=excluded.sources, stats=excluded.stats",
                           [id, now, fake ? "替身" : LLMRegistry.shared(app).provider(for: .chat).name, options.dumps(compact: true), PJ.arr(ids.map { .str($0) }).dumps(compact: true),
                            text, PJ.arr(sources.map(Self.sourceJSON)).dumps(compact: true), stats.dumps(compact: true)])
                m.note = note; m.noteAt = now
                try col.store(id, m)
            }
        }
    }

    // ---------- 自定列（L8）----------
    static let columnNameMax = 40, questionMax = 300, columnsMax = 12, fullChars = 60_000
    static let columnSystem = """
你是社会科学的研究助理。下面是一篇文献的正文（每页开头有 [[p.页码]] 记号）或它的摘要材料。使用者想在对照表里为每篇文献填一栏。
请只根据给的内容回答这一栏该填什么：尽量简短（一个短语或一两句话），用简体中文；专有名词、变量名、数字照原文。
同时给出依据：原文所在的页码，和一句逐字照抄的原文（不要改动、不要翻译、不要省略中间的字）。
内容里找不到答案时，value 填「未提及」，page 填 null，quote 填空字符串。不要猜。
只输出 JSON：{"value": "这一栏的内容", "page": 12, "quote": "逐字照抄的一句原文"}
"""
    private static let spaces = PLRe("\\s+")
    // 只留字母和数字：双栏排版的全文里两栏的行会交错，行尾还有断词连字符，空白和标点都不能作数
    private static func letters(_ s: String) -> [Character] { Array(PLPy.lower(s)).filter { $0.isLetter || $0.isNumber } }
    // 引文是否见于这一页：整句连着出现算见到；连不上时把引文切成 12 个字符一段，六成半以上的段在这一页出现也算
    // （一句话被另一栏的行隔开时，只有跨断点的那一两段对不上）
    static func found(_ quote: String, in page: String) -> Bool {
        let q = letters(quote), t = String(letters(page))
        if q.count < 12 { return false }
        if t.contains(String(q)) { return true }
        let size = 12
        if q.count < size * 3 { return false }
        var total = 0, hit = 0, i = 0
        while i + size <= q.count { total += 1; if t.contains(String(q[i..<(i + size)])) { hit += 1 }; i += size }
        return total > 0 && Double(hit) / Double(total) >= 0.65
    }
    // 一篇文献给模型看的内容：有全文用全文（带页码记号），没有就用摘要材料
    private func columnInput(_ id: String, _ m: Material) -> (text: String, pages: [(Int, String)]) {
        if let dir = try? lib.paperDir(id), let full = PLFile.json(dir + "/papers_full.json"), full.isDict, let list = full["pages"].array,
           let pages = try? PaperDocs.pageList(list), !pages.isEmpty, PaperLibText.textQualityOK(pages) {
            let t = PaperLibText.pagedText(pages)
            return (m.head + "\n\n" + (DocsPy.len(t) > Self.fullChars ? DocsPy.prefix(t, Self.fullChars) : t), pages)
        }
        return (Self.text(m), [])
    }
    struct Column { var name: String, question: String, cells: [(String, PJ)], at: String }
    func columns(_ id: String) throws -> [Column] {
        try db.all("SELECT name, question, cells, updated_at FROM collection_columns WHERE playlist_id=? ORDER BY created_at, name", [id]).map { r in
            var cells: [(String, PJ)] = []
            if case .obj(let o)? = (r["cells"] as? String).flatMap({ PJ.parse($0) }) { cells = o }
            return Column(name: r.str("name") ?? "", question: r.str("question") ?? "", cells: cells, at: r.str("updated_at") ?? "")
        }
    }
    func columnsView(_ id: String) throws -> [[String: Any]] {
        let ids = lib.available() ? ((try? memberIds(id)) ?? []) : []
        return try columns(id).map { c in
            var cells: [String: Any] = [:]
            for (k, v) in c.cells { cells[k] = v.any }
            return ["name": c.name, "question": c.question, "cells": cells, "updated_at": c.at, "missing": ids.filter { k in !c.cells.contains { $0.0 == k } }.count]
        }
    }
    // 列名与要抽取的内容。已有的列可以不给 question（补上还没抽的文献）
    func columnArgs(_ id: String, _ body: PJ) throws -> (String, String) {
        let name = DocsPy.strip(body.get("name").string ?? "")
        guard !name.isEmpty, DocsPy.len(name) <= Self.columnNameMax, !name.contains("/"), !name.contains("\n") else { throw ApiError(400, "列名必须是 \(Self.columnNameMax) 字以内的文字") }
        let cols = try columns(id)
        if let c = cols.first(where: { $0.name == name }) { return (name, c.question) }
        let q = DocsPy.strip(body.get("question").string ?? "")
        guard !q.isEmpty, DocsPy.len(q) <= Self.questionMax else { throw ApiError(400, "要抽取的内容必须是 \(Self.questionMax) 字以内的文字") }
        guard cols.count < Self.columnsMax else { throw ApiError(409, "自定列最多 \(Self.columnsMax) 列") }
        return (name, q)
    }
    // 还没抽的文献
    private func todo(_ id: String, _ name: String) throws -> [String] {
        let ids = try memberIds(id)
        let done = Set((try columns(id).first { $0.name == name }?.cells ?? []).map { $0.0 })
        return ids.filter { !done.contains($0) }
    }
    func columnQuote(_ id: String, name: String) throws -> [String: Any] {
        let ids = try memberIds(id), rest = try todo(id, name)
        let ms = materials(ids)
        var tokens = 0, full = 0
        for (i, pid) in ids.enumerated() where rest.contains(pid) {
            let input = columnInput(pid, ms[i])
            if !input.pages.isEmpty { full += 1 }
            tokens += AskText.estTokens(input.text) + 400
        }
        return ["papers": ids.count, "todo": rest.count, "with_full_text": full, "calls": rest.count, "tokens_in": tokens, "tokens_out": rest.count * 200,
                "cost": money(tokens, rest.count * 200), "model": LLMRegistry.shared(app).provider(for: .chat).name]
    }
    func fillColumn(_ id: String, _ body: PJ, progress: (String) -> Void = { _ in }) throws {
        let (name, question) = try core.sync { try columnArgs(id, body) }
        let fake = JobsLLM.fake(app)
        do { try NativePDF.preflight(app, .chat, "对照表自定列") } catch let e as JobsPaidBlocked { throw ApiError(403, e.description, ["paid_blocked": true]) }
        let (ids, ms, rest): ([String], [Material], [String]) = try core.sync {
            let cols = try columns(id)
            if !cols.contains(where: { $0.name == name }) {
                try db.run("INSERT INTO collection_columns(playlist_id, name, question, cells, created_at, updated_at) VALUES(?,?,?,?,?,?)", [id, name, question, "{}", CoreTime.nowISO(), CoreTime.nowISO()])
            }
            let ids = try memberIds(id)
            return (ids, materials(ids), try todo(id, name))
        }
        for (k, pid) in rest.enumerated() {
            guard let i = ids.firstIndex(of: pid) else { continue }
            progress("抽取「\(name)」（第 \(k + 1) 篇，共 \(rest.count) 篇）")
            let input = core.sync { columnInput(pid, ms[i]) }
            var cell: [(String, PJ)]
            do {
                var value = "", page: Int?, quote = ""
                if fake {
                    value = "〔替身〕" + DocsPy.prefix(question, 20); page = input.pages.first?.0
                    quote = input.pages.first.map { DocsPy.prefix(Self.spaces.sub(DocsPy.strip($0.1), " "), 40) } ?? ""
                } else {
                    let raw = try JobsLLM.chatOnce(app: app, messages: [("system", Self.columnSystem), ("user", "这一栏要填的内容：" + question + "\n\n" + input.text)],
                                                   maxTokens: 500, what: "对照表自定列", jsonMode: true, timeout: 180, temperature: 0.1).text
                    guard let v = JobsSummary.parseJSON(raw) else { throw ApiError(502, "模型返回的内容格式有误，请重试") }
                    value = DocsPy.prefix(DocsPy.strip(v.get("value").string ?? ""), 600); page = v.get("page").pureInt; quote = DocsPy.prefix(DocsPy.strip(v.get("quote").string ?? ""), 600)
                    if value.isEmpty { value = "未提及" }
                }
                // 核对：原文要逐字出现在正文里。在说的那一页找到算核实；在别的页找到就改成那一页；都找不到标成未核实
                var verified = false
                if !quote.isEmpty, !input.pages.isEmpty {
                    if let pg = page, let t = input.pages.first(where: { $0.0 == pg })?.1, Self.found(quote, in: t) { verified = true }
                    else if let hit = input.pages.first(where: { Self.found(quote, in: $0.1) }) { page = hit.0; verified = true }
                }
                cell = [("value", .str(value)), ("page", page.map { .int($0) } ?? .null), ("quote", .str(quote)), ("verified", .bool(verified)), ("source", .str(input.pages.isEmpty ? "digest" : "full_text"))]
            } catch let e as ApiError {
                if e.status == 403 || e.status == 409 { throw e }
                cell = [("error", .str(e.message))]
            }
            try core.sync {
                guard var c = try columns(id).first(where: { $0.name == name }) else { throw ApiError(409, "这一列已经被删除") }
                c.cells.removeAll { $0.0 == pid }; c.cells.append((pid, .obj(cell)))
                try db.run("UPDATE collection_columns SET cells=?, updated_at=? WHERE playlist_id=? AND name=?", [PJ.obj(c.cells).dumps(compact: true), CoreTime.nowISO(), id, name])
            }
        }
    }
    func deleteColumn(_ id: String, _ name: String) throws {
        _ = try col.row(id)
        guard try db.val("SELECT 1 FROM collection_columns WHERE playlist_id=? AND name=?", [id, name]) != nil else { throw ApiError(404, "没有这一列") }
        try db.run("DELETE FROM collection_columns WHERE playlist_id=? AND name=?", [id, name])
    }

    // ---------- 在做的工作（内存里；应用退出就没了）----------
    final class Jobs: @unchecked Sendable {
        struct State { var kind: String, stage: String, running: Bool, error: String?, started: String, finished: String? }
        private let lock = NSLock()
        private var states: [String: State] = [:]
        func get(_ key: String) -> State? { lock.lock(); defer { lock.unlock() }; return states[key] }
        func begin(_ key: String, _ kind: String) -> Bool {
            lock.lock(); defer { lock.unlock() }
            if states[key]?.running == true { return false }
            states[key] = State(kind: kind, stage: "准备材料", running: true, error: nil, started: CoreTime.nowISO(), finished: nil)
            return true
        }
        func stage(_ key: String, _ s: String) { lock.lock(); states[key]?.stage = s; lock.unlock() }
        func end(_ key: String, _ error: String?) { lock.lock(); states[key]?.running = false; states[key]?.error = error; states[key]?.finished = CoreTime.nowISO(); lock.unlock() }
        func view(_ key: String) -> Any {
            guard let s = get(key) else { return NSNull() }
            return ["kind": s.kind, "stage": s.stage, "running": s.running, "error": s.error as Any? ?? NSNull(), "started_at": s.started, "finished_at": s.finished as Any? ?? NSNull()] as [String: Any]
        }
    }
    private static let regLock = NSLock()
    private static var registry: [ObjectIdentifier: Jobs] = [:]
    static func jobs(_ app: CoreApp) -> Jobs {
        regLock.lock(); defer { regLock.unlock() }
        if let j = registry[ObjectIdentifier(app)] { return j }
        let j = Jobs(); registry[ObjectIdentifier(app)] = j
        return j
    }
    static func message(_ e: Error) -> String {
        if let a = e as? ApiError { return a.message }
        if let p = e as? JobsPaidBlocked { return p.description }
        if let p = e as? JobsPyError { return "服务器错误：" + p.message }
        return "\(e)"
    }
}

public extension CoreRoutes {
    static func registerReview(_ b: LocalBackend, _ app: CoreApp) {
        let core = CoreDocs.shared(app)
        let rv = CollectionReview(app)
        let jobs = CollectionReview.jobs(app)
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
        // 做一件要等模型的事：wait 时做完再回，否则在后台做、马上回工作的状态
        @Sendable func run(_ key: String, _ kind: String, wait: Bool, _ work: @escaping @Sendable (@escaping (String) -> Void) throws -> Void) async throws {
            guard jobs.begin(key, kind) else { throw ApiError(409, "该主题或项目已有任务在进行") }
            let body: @Sendable () -> Error? = {
                do { try work { jobs.stage(key, $0) }; jobs.end(key, nil); return nil }
                catch { jobs.end(key, CollectionReview.message(error)); return error }
            }
            if wait {
                let failed: Error? = await withCheckedContinuation { c in DispatchQueue.global().async { c.resume(returning: body()) } }
                if let e = failed {
                    if let p = e as? JobsPyError { throw ApiError(500, "服务器错误：" + p.message) }
                    throw e
                }
            } else { DispatchQueue.global().async { _ = body() } }
        }
        b.register("GET", "collections/{id}/review") { _, args in
            let id = try pid(args)
            return try core.sync { _ = try rv.col.row(id); return json(["review": try rv.view(id), "job": jobs.view("review:" + id)]) }
        }
        b.register("GET", "collections/{id}/review/quote") { req, args in
            let id = try pid(args), length = req.query["length"] ?? "medium"
            return try core.sync { json(try rv.quote(id, length: length)) }
        }
        b.register("POST", "collections/{id}/review") { req, args in
            let id = try pid(args), body = try req.docsJSON()
            let length = body.get("length").string ?? "medium", focus = body.get("focus").string ?? ""
            _ = try CollectionReview.target(length)
            try core.sync { _ = try rv.col.row(id) }
            try await run("review:" + id, "review", wait: body.get("wait").isTrue) { progress in try rv.generate(id, length: length, focus: focus, progress: progress) }
            return try core.sync { json(["review": try rv.view(id), "job": jobs.view("review:" + id)]) }
        }
        b.register("GET", "collections/{id}/columns") { _, args in
            let id = try pid(args)
            return try core.sync { _ = try rv.col.row(id); return json(["columns": try rv.columnsView(id), "job": jobs.view("columns:" + id)]) }
        }
        b.register("GET", "collections/{id}/columns/quote") { req, args in
            let id = try pid(args), name = req.query["name"] ?? ""
            return try core.sync { json(try rv.columnQuote(id, name: name)) }
        }
        b.register("POST", "collections/{id}/columns") { req, args in
            let id = try pid(args), body = try req.docsJSON()
            try core.sync { _ = try rv.col.row(id); _ = try rv.columnArgs(id, body) }
            try await run("columns:" + id, "column", wait: body.get("wait").isTrue) { progress in try rv.fillColumn(id, body, progress: progress) }
            return try core.sync { json(["columns": try rv.columnsView(id), "job": jobs.view("columns:" + id)]) }
        }
        b.register("DELETE", "collections/{id}/columns/{name}") { _, args in
            let id = try pid(args), name = args["name"] ?? ""
            return try core.sync { try rv.deleteColumn(id, name); return json(["columns": try rv.columnsView(id)]) }
        }
    }
}

import ReaderSync

// Detached from Mac playlist storage: the iPhone supplies readable manuscript
// excerpts and commits the result to the paired journal in one transaction.
public extension ResearchCatalog {
    struct Excerpt: Sendable {
        public let id: String, title: String, byline: String, text: String
        public init(id: String, title: String, byline: String, text: String) {
            self.id = id; self.title = title; self.byline = byline; self.text = text
        }
    }
    static func review(_ app: CoreApp, excerpts: [Excerpt], note: String, previous: SyncObject?,
                       length: String, focus: String) throws -> (note: String, review: SyncObject) {
        do {
            return try CollectionReview(app).compose(excerpts, note:note, previous:previous, length:length, focus:focus)
        } catch is CancellationError { throw CancellationError() }
        catch { throw NSError(domain:"Reader.Research",code:2,userInfo:[NSLocalizedDescriptionKey:CollectionReview.message(error)]) }
    }
}

private extension CollectionReview {
    func compose(_ input: [ResearchCatalog.Excerpt], note: String, previous: SyncObject?,
                 length: String, focus: String) throws -> (String, SyncObject) {
        let chars = try Self.target(length), focus = String(focus.prefix(Self.focusMax))
        guard !input.isEmpty, input.count <= Self.papersMax else { throw ApiError(409,"请选取 1 到 \(Self.papersMax) 篇文献。") }
        let ms: [Material] = input.enumerated().map { i,item in
            let tag = "P\(i+1)", name = String((item.title + " " + item.byline).prefix(500))
            var lines = [String](), sources = [Source]()
            let fragments = item.text.components(separatedBy:"\n\n").filter { !DocsPy.strip($0).isEmpty }.prefix(Self.itemsPer)
            for str in fragments {
                let key = tag + ".S\(sources.count + 1)"
                let text = DocsPy.prefix(DocsPy.strip(str),600)
                lines.append("[\(key)] " + text)
                sources.append(Source(key:key,paper:item.id,kind:"summary",text:text,page:nil,quote:""))
            }
            return Material(id:item.id,head:"[\(tag)] " + name,body:lines.joined(separator:"\n"),sources:sources,
                            level:"summary",short:String(item.byline.prefix(70)))
        }
        guard ms.allSatisfy({ !$0.sources.isEmpty }) else { throw ApiError(409,"请先补齐阅读稿。") }
        try NativePDF.preflight(app, .chat, "生成综述")
        let fake = JobsLLM.fake(app), batches = Self.batches(ms)
        var pts = [Point]()
        for batch in batches {
            try Task.checkCancellation()
            pts += try points(batch, focus:focus, fake:fake)
        }
        try Task.checkCancellation()
        let draft = try write(pts,ms,chars:chars,focus:focus,fake:fake)
        let result = render(draft,ms)
        var sources = result.used
        let prev = previous.map { value in
            let list = PJ.parse(value["sources"]?.string ?? "[]")?.array ?? []
            return (value["text"]?.string ?? "",list.map(Self.sourceFrom))
        }
        let personal = kept(note:note,previous:prev,into:&sources)
        let text = Self.withSources(result.body,sources)
        let full = personal.isEmpty ? text : text + "\n\n" + Self.keptHeading + "\n\n" + personal.joined(separator:"\n\n")
        guard full.utf8.count <= CoreCollections.noteMax else { throw ApiError(409,"说明过长，原内容已保留。") }
        let stats = PJ.obj([("sentences",.int(result.sentences)),("unsourced",.int(result.bare)),("dropped_sources",.int(result.dropped)),
                            ("kept_paragraphs",.int(personal.count)),("batches",.int(batches.count)),
                            ("coverage",.obj([("summary",.int(ms.count))]))])
        let options = PJ.obj([("length",.str(length)),("focus",.str(focus)),("material",.str("reading_excerpts"))])
        let fields: SyncObject = ["text":.str(text),"generated_at":.int(SyncTime.now()),"model":.str(LLMRegistry.shared(app).provider(for:.chat).name),
                                  "paper_ids":.str(PJ.arr(ms.map { .str($0.id) }).dumps(compact:true)),
                                  "options":.str(options.dumps(compact:true)), "stats":.str(stats.dumps(compact:true)),
                                  "sources":.str(PJ.arr(sources.map(Self.sourceJSON)).dumps(compact:true))]
        return (full,fields)
    }
}
