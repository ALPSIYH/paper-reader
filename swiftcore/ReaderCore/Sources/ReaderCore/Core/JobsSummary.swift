import Foundation

// 文献摘要的生成：照 v2dev/pdf_summary.py（D51，si-summarize 0.3.0 的规范）。一个小节调用一次，机械校验，不合格带着原因重试。
// run(call, meta, text, …) 不碰文件、不碰网络：call(system, user, maxTokens) → 模型回的文字，由 JobsBuilds 提供。
// 字数按码位算（Python 的 len）。生成综合和概览时另检查贡献表述。
enum JobsSummary {
    static let specVersion = "summarize-unified-2026-05-18"
    static let labels = ["核心贡献", "关键发现", "方法亮点"]
    static let unitMin = 600, unitMax = 30000
    static let attempts = 3, workers = 3
    static let sectionTokens = 6000, synthTokens = 3000, outlineTokens = 2000, overviewTokens = 900

    struct Cancelled: Error {}
    // ValueError（界面文字）
    struct Failure: Error, CustomStringConvertible { let message: String; var description: String { message } }
    typealias Call = (_ system: String, _ user: String, _ maxTokens: Int) throws -> String
    struct Unit { var name: String; var text: String }

    private static let specLead = PLRe("^<!--[\\s\\S]*?-->\\s*")
    static func systemPrompt() -> String {
        let spec = specLead.sub(JobsSummarySpec.text, "", count: 1)
        return "You are an academic paper/book deep-reading specialist. Follow the worker spec below VERBATIM. Output ONE JSON object. "
            + "Return only the JSON — no markdown fences, no commentary.\n\n--- WORKER SPEC (from si-summarize SKILL.md) ---\n\n" + spec
    }

    // ---------- 校验 ----------
    private static let B = DocsPy.B                                    // Python 的 \b
    private static let bullet = PLRe("^( *)(?:[-*•]|\\d+[.、])\\s", m: true)
    private static let num = PLRe("^\\s*(?:[0-9]+|[IVXLCDM]+|[A-Za-z])(?:[.\\)）][0-9A-Za-z]*)+[.\\)）]?\\s+")
    private static let adminEn = PLRe("^(?:abstract|ethics?\\s+approval|ethical\\s+approval|informed\\s+consent|fundings?|acknowledge?ments?|conflicts?\\s+of\\s+interest|"
        + "competing\\s+interests?|declarations?|authors?\\s+(?:contributions?|statement)|data\\s+(?:and\\s+code\\s+)?availability|code\\s+availability|"
        + "supplement(?:ary|al)\\s+(?:materials?|information)|supporting\\s+information|references?|bibliography|appendix|appendices|endnotes?|"
        + "footnotes?|notes|index|glossary)" + B, i: true)
    private static let adminZh = PLRe("^(?:摘要|伦理(?:审批|审查|批准)|知情同意|资助|基金|致谢|利益冲突|声明|作者贡献|数据(?:可获得性|可用性)|代码可用性|补充材料|支持信息|参考文献|附录|注释|尾注|脚注|索引|术语表)")
    static let backmatter = PLRe("^(?:references?|bibliograph(?:y|ies|ic)?|appendix|appendices|acknowledg(?:e?ments?)?|index|notes?|footnotes?)" + B + "|"
        + "参考文献|參考文獻|引用文献|參考書目|附录|附錄|致谢|致謝|脚注|腳註", i: true)
    private static let quotePaged = PLRe("「[^」]+」\\s*[（(]\\s*p\\.?\\s*\\d")
    private static let quotePlain = PLRe("「[^」]*[A-Za-z一-鿿][^」]*｜[^」]+」|「[^」]{12,}」")
    private static let subBullet = PLRe("^    (?:[-*•]|\\d+[.、])\\s(.+?)(?=^    (?:[-*•]|\\d+[.、])\\s|^(?:[-*•]|\\d+[.、])\\s|\\z)", m: true, s: true)
    private static let pageCite = PLRe("[（(]\\s*p\\.?\\s*\\d")
    private static let leaf = PLRe("^        (?:[-*•]|\\d+[.、])\\s", m: true)
    private static let quoted = PLRe("「([^」]+)」")
    private static let han = PLRe("[一-鿿]")

    static func requiredQuotes(_ n: Int) -> Int { n < 600 ? 0 : 1 + (n - 600) / 500 }
    static func requiredBullets(_ n: Int) -> Int { n / 200 }
    static func requiredDepth(_ n: Int) -> Int { min(2, n / 400) }
    static func bulletDepth(_ body: String) -> Int {
        let b = body.replacingOccurrences(of: "\t", with: "    ")
        let ns = b as NSString
        return bullet.re.matches(in: b, range: NSRange(location: 0, length: ns.length)).map { $0.range(at: 1).length / 4 + 1 }.max() ?? 0
    }
    static func isAdmin(_ en: String, _ zh: String) -> Bool {
        for t in [en, zh] {
            let s = PLPy.strip(num.sub(t, "", count: 1))
            if adminEn.match(s) != nil || adminZh.match(s) != nil { return true }
        }
        return false
    }
    // 一节的正文合不合规范：回 (行不行, 原因)。pages＝正文有没有页码
    static func checkBody(_ bodyValue: PJ, en: String = "", zh: String = "", pages: Bool = true) -> (Bool, String) {
        guard case .str(let body) = bodyValue, !PLPy.isBlank(body) else { return (false, "body empty") }
        if body.contains("本节内容在 PDF 中未能定位") || body.contains("本節內容在 PDF 中未能定位") { return (false, "body is placeholder") }
        if isAdmin(en, zh) { return (true, "") }
        let b = body.replacingOccurrences(of: "\t", with: "    "), n = PLPy.len(body)
        var need = requiredBullets(n)
        var have = bullet.count(b)
        if have < need { return (false, "body \(n)字 → 需 ≥\(need) 条 bullet(每~200字一条),仅 \(have) 条") }
        need = requiredDepth(n)
        if need >= 2, bulletDepth(b) < need { return (false, "body \(n)字 → 需嵌套深度 ≥\(need) 级(每~400字深一级),实测 \(bulletDepth(b)) 级") }
        need = requiredQuotes(n)
        if need > 0 {
            have = (pages ? quotePaged : quotePlain).count(body)
            if have < need { return (false, "body \(n)字 → 需 ≥\(need) 条逐字「…」" + (pages ? "（p.N）" : "") + "引用(每~500字一条),仅 \(have) 条") }
        }
        let nb = b as NSString
        for m in subBullet.re.matches(in: b, range: NSRange(location: 0, length: nb.length)) {
            let sub = nb.substring(with: m.range(at: 1))
            let k = pageCite.count(sub)
            if k >= 3, !leaf.test(sub) { return (false, "sub-bullet has \(k) distinct (p.N) citations but no 3-level split; need to break into leaf bullets") }
        }
        let ns = body as NSString
        for m in quoted.re.matches(in: body, range: NSRange(location: 0, length: ns.length)) {
            let q = ns.substring(with: m.range(at: 1))
            if q.unicodeScalars.filter({ PLPy.isAsciiLetter($0) }).count <= 5 || q.contains("｜") || han.test(q) { continue }
            if han.test(PLPy.prefix(ns.substring(from: m.range.location + m.range.length), 30)) { continue }
            return (false, "English quote missing translation: 「\(PLPy.prefix(q, 60))」")
        }
        return (true, "")
    }
    static func checkEntry(_ e: PJ, pages: Bool = true) -> (Bool, String) {
        guard case .obj = e else { return (false, "section call output not dict") }
        for k in ["en", "zh", "body"] where !e.has(k) { return (false, "missing key: \(k)") }
        guard case .str(let en) = e.get("en"), !PLPy.isBlank(en) else { return (false, "en empty") }
        guard case .str(let zh) = e.get("zh") else { return (false, "zh not str") }
        return checkBody(e.get("body"), en: en, zh: zh, pages: pages)
    }
    // Synthesis sees section summaries rather than the literature as a whole.
    // Ask for a concrete contribution. Do not silently edit a model's answer.
    private static let priorityClaim = PLRe("(?:首次|首度)(?:以|用|在|从|将|把|明确|系统|实证|直接|检验|验证|提出|证实|证明|发现|揭示|建立|构建|提供|展示|识别|引入|区分|比较|量化)|填补(?:了)?.{0,14}空白|开创性地|首个(?:研究|检验|证明)")
    private static let priorityFeedback = "请直接陈述研究做了什么及其证据，去掉对学术优先权或填补空白的推断。"
    private static let evidenceRule = "保留模拟、虚构、假设等限定。把解释、预测、备选机制和未来研究与实测结果分开，只能将直接检验过的内容写成发现。不要据此推断效应稳健、因果关系、学术首创或填补空白。贡献写具体做法或证据，无须判断优先权。"

    static func checkSynthesis(_ p: PJ) -> (Bool, String) {
        guard case .arr(let syn) = p.get("synthesis"), syn.count == 3, syn.allSatisfy({ if case .obj = $0 { return true }; return false }) else {
            return (false, "synthesis must be 3 objects with label/items")
        }
        let got = syn.map { $0.get("label") }
        if !zip(got, labels).allSatisfy({ $0.0.equals($0.1) }) { return (false, "synthesis labels wrong: \(JobsPy.repr(.arr(got)))") }
        for (i, b) in syn.enumerated() {
            guard case .arr(let items) = b.get("items"), items.contains(where: { $0.string.map { !PLPy.isBlank($0) } ?? false }) else { return (false, "synthesis[\(i)] items empty") }
            if i == 0, items.contains(where: { priorityClaim.test($0.string ?? "") }) { return (false, priorityFeedback) }
        }
        return (true, "")
    }
    private static let fenceHead = PLRe("^```[a-zA-Z]*\\n?")
    private static let fenceTail = PLRe("```\\s*$")
    // 模型回的文字 → JSON 对象；不是对象、解析不了回 nil
    static func parseJSON(_ raw: String) -> PJ? {
        var t = PLPy.strip(raw)
        if PLPy.hasPrefix(t, "```") { t = fenceTail.sub(fenceHead.sub(t, "", count: 1), "") }
        let u = Array(t.unicodeScalars)
        guard let a = u.firstIndex(of: "{"), let b = u.lastIndex(of: "}"), b > a, let v = PJ.parse(PLPy.str(u[a...b])), case .obj = v else { return nil }
        return v
    }

    // ---------- 正文 → 小节 ----------
    static let page = PLRe("\\[\\[p\\.(\\d+)\\]\\]")
    private static let blank = PLRe("\\n\\s*\\n")
    private static let heading = PLRe("^(#{1,6})\\s+(.+)$")
    private static let hasHeading = PLRe("^#{2,6}\\s", m: true)
    static func toPromptText(_ s: String) -> String {
        page.re.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: "### page $1 ###")
    }
    // 太短的一节不单独写：正文并到下一节前面，标题留在正文里当上下文
    static func mergeSmall(_ units: [Unit]) -> [Unit] {
        var out: [Unit] = [], carry = ""
        for u in units {
            let text = carry.isEmpty ? u.text : PLPy.strip(carry + "\n\n" + u.text)
            if PLPy.len(PLPy.noSpace(text)) < unitMin {
                carry = (!u.name.isEmpty && carry.isEmpty ? "[\(u.name)]\n" : "") + text
                continue
            }
            out.append(Unit(name: u.name, text: PLPy.prefix(text, unitMax)))
            carry = ""
        }
        if !carry.isEmpty, !out.isEmpty { out[out.count - 1].text = PLPy.prefix(out[out.count - 1].text + "\n\n" + carry, unitMax) }
        return out
    }
    // 阅读稿的全文（标题是 # 开头的行）→ 小节。题名（一级标题）与标题前的文首信息不算一节；每节开头带上它所在的页码记号
    static func splitByHeadings(_ text: String) -> [Unit] {
        var units: [Unit] = [], name: String?, buf: [String] = [], pageNo: String?, started = false
        for raw in blank.split(text) {
            let blk = PLPy.strip(raw)
            if blk.isEmpty { continue }
            if !blk.unicodeScalars.contains("\n"), let m = heading.match(blk) {
                if started, let n = name { units.append(Unit(name: n, text: buf.joined(separator: "\n\n"))) }
                let level = (m.group(1) ?? "").count, title = PLPy.strip(m.group(2) ?? "")
                started = level > 1 || started
                name = level > 1 ? title : nil
                buf = (pageNo ?? "").isEmpty || level <= 1 ? [] : ["[[p.\(pageNo!)]]"]
                continue
            }
            if let pm = page.fullmatch(blk) { pageNo = pm.group(1) }
            if name != nil { buf.append(blk) }
        }
        if let n = name { units.append(Unit(name: n, text: buf.joined(separator: "\n\n"))) }
        return mergeSmall(units.filter { !backmatter.test($0.name) })
    }

    static let outlineSystem = """
    You list the section headings of ONE academic paper. Input: the paper text with page markers of the form [[p.N]].
    Return ONE JSON object and nothing else: {"sections":[{"heading":"<heading copied VERBATIM from the text, same spelling and capitalisation>","page":<page number where it starts>}]}
    Rules: every real section and subsection heading in reading order; include "Abstract" only if the text prints that word as a heading; do NOT include the paper title,
    running headers, figure or table captions, author names, references, acknowledgements, notes or appendices; do not invent headings the text does not print.
    """
    private static let refsLine = PLRe("\\n\\s*(?:references|bibliography|works cited|参考文献|參考文獻)\\s*\\n")
    // 逐页文字（[[p.N]] 记号）＋模型列的小节标题 → 小节。标题在正文里依序定位（不分大小写、空白不计）；找不到的略过
    static func splitByOutline(_ text: String, _ headings: [PJ]) -> [Unit] {
        let tu = Array(text.unicodeScalars)
        let low = PLPy.lower(text)
        let lu = Array(low.unicodeScalars)
        let lowNS = low as NSString
        // 码位序号 ↔ UTF-16 序号（正则按 UTF-16 走，Python 按码位）
        var off16 = [0]; off16.reserveCapacity(lu.count + 1)
        for u in lu { off16.append(off16[off16.count - 1] + (u.value > 0xFFFF ? 2 : 1)) }
        func cp(_ utf16: Int) -> Int {
            var lo = 0, hi = lu.count
            while lo < hi { let mid = (lo + hi) / 2; if off16[mid] < utf16 { lo = mid + 1 } else { hi = mid } }
            return lo
        }
        func find(_ h: String, _ start: Int) -> Int {
            let words = PLPy.words(PLPy.lower(PLPy.strip(h))).map { NSRegularExpression.escapedPattern(for: $0) }
            if words.isEmpty || start > lu.count { return -1 }
            guard let re = try? NSRegularExpression(pattern: words.joined(separator: "[" + PLRe.ws + "]+"), options: [.useUnixLineSeparators]) else { return -1 }
            let from = off16[start]
            guard let m = re.firstMatch(in: low, range: NSRange(location: from, length: lowNS.length - from)) else { return -1 }
            return cp(m.range.location)
        }
        var marks: [(Int, String)] = [], pos = 0
        for h in headings {
            var raw: String
            if case .obj = h { raw = JobsPy.str(h.get("heading")) } else { raw = h.truthy ? JobsPy.str(h) : "" }
            let name = PLPy.strip(raw)
            if name.isEmpty || backmatter.test(name) { continue }
            let at = find(name, pos)
            if at < 0 { continue }
            marks.append((at, name))
            pos = at + PLPy.len(name)
        }
        if marks.count < 2 { return [] }
        func slice(_ a: Int, _ b: Int) -> String { let lo = max(0, min(a, tu.count)), hi = max(lo, min(b, tu.count)); return PLPy.str(tu[lo..<hi]) }
        var end = tu.count
        let lastAt = marks[marks.count - 1].0
        if lastAt <= lu.count {
            let tail = PLPy.str(lu[min(lastAt, lu.count)...])
            if let m = refsLine.search(tail) { end = lastAt + PLPy.len((tail as NSString).substring(to: m.start)) }
        }
        var units: [Unit] = []
        let lead = PLPy.strip(slice(0, marks[0].0))
        if PLPy.len(PLPy.noSpace(lead)) >= 2 * unitMin { units.append(Unit(name: "Introduction", text: lead)) }
        for (k, (at, name)) in marks.enumerated() {
            let stop = k + 1 < marks.count ? marks[k + 1].0 : end
            let before = slice(0, at)
            let ms = page.re.matches(in: before, range: NSRange(location: 0, length: (before as NSString).length))
            let head = ms.last.map { "[[p.\((before as NSString).substring(with: $0.range(at: 1)))]]\n" } ?? ""
            units.append(Unit(name: name, text: head + PLPy.strip(slice(at, stop))))
        }
        return mergeSmall(units)
    }

    // ---------- 提示词 ----------
    // 这一节该写多少字
    static func lengthTarget(_ sourceChars: Int) -> (Int, Int) {
        let lo = Int((min(600, max(250, Double(sourceChars) * 0.08)) / 50).rounded(.down) * 50)
        let hi = Int((min(1000, max(Double(lo + 200), Double(sourceChars) * 0.18)) / 50).rounded(.down) * 50)
        return (lo, hi)
    }
    // f"{meta.get(k) or 默认}"
    static func fmt(_ v: PJ, _ fallback: String = "") -> String { v.truthy ? JobsPy.str(v) : fallback }
    static func sectionPrompt(_ meta: PJ, _ i: Int, _ n: Int, _ unit: Unit, pages: Bool) -> String {
        let len = PLPy.len(unit.text)
        let (lo, hi) = lengthTarget(len)
        let noPage = pages ? "" : "  - The section text has NO page markers: write each verbatim quote as `「verbatim｜简体中文翻译」` without `（p.N）`,\n"
            + "    and never invent a page number.\n"
        return "paper_type: \(fmt(meta.get("type"), "journal_article")) (section \(i + 1)/\(n) fan-out mode)\n"
            + "paper_title: \(fmt(meta.get("title")))\npaper_authors: \(fmt(meta.get("authors")))\npaper_year: \(fmt(meta.get("year")))\n"
            + "section_name_verbatim: \(unit.name)\n\n"
            + "NOTE: per-section fan-out mode. Output ONE section object with EXACTLY\nthis shape: {en, zh, body}. No `subsections` field.\n"
            + "  - `en`: original section heading verbatim (e.g., '2.1 HCN-Expatriate Relations')\n"
            + "  - `zh`: 中文释义 (or '' if source is Chinese already)\n"
            + "  - `body`: 这一节原文约 \(len) 字符,body 写 \(lo)-\(hi) 字(规范量级 500-1000,约源文 5-15%;宁短勿注水,超过 \(hi + 200) 字算注水)。\n"
            + "    bullet 走密度斜坡:每~200字≥1条、每~400字深一级\n"
            + "    (封顶三级);逐字 `「verbatim」（p.N）` 引用每~500字一条(600字起)。\n"
            + "    缩进每级+4空格(4/8/12);仅当原文自己有第四层编号(a/b/c、i/ii/iii)才用四级。\n"
            + noPage
            + "  - Do NOT output the full summary.json schema — just the ONE section object.\n"
            + "  - Write this ONE section from its own text: concrete claims, evidence and numbers, not a summary-of-summary.\n"
            + "  - " + evidenceRule + "\n"
            + "  - 不要写元叙述:不以「本节」「本文」「作者首先/随即」开头,不写「本节在全文论证中的位置」这类收尾条目;直接陈述内容。\n"
            + "  - Text in [square brackets] at the top, if any, is a short preceding heading kept only as context.\n\n"
            + "--- section full text (≤\(unitMax) chars) ---\n\n\(toPromptText(unit.text))"
    }
    static func synthesisPrompt(_ meta: PJ, _ entries: [PJ], wantTitle: Bool) -> String {
        let extra = wantTitle ? "Also include a `title_zh` key: the paper title translated into 简体中文 ('' if the title is already Chinese).\n" : ""
        let bodies = entries.map { "### \(JobsPy.str($0.get("en"))) ###\n\(PLPy.prefix($0.get("body").string ?? "", 2000))" }.joined(separator: "\n\n")
        return "paper_title: \(fmt(meta.get("title"))) (type=\(fmt(meta.get("type"), "journal_article")); aggregation phase)\n\n"
            + "NOTE: Given the \(entries.count) section bodies below, output ONE JSON object with a `synthesis` key.\n"
            + "`synthesis` is an array of 3 buckets, labels EXACTLY\n[核心贡献, 关键发现, 方法亮点], items concrete in 简体中文.\n" + extra
            + evidenceRule + "\n"
            + "\n--- section bodies ---\n\n" + PLPy.prefix(bodies, 60000)
    }

    // 一页概览（W6）：六个固定栏目，只用各小节的摘要作输入
    static let overviewSystem = """
    你为一篇学术论文写「一页概览」，给已经读过摘要、想在 30 秒内抓住全文骨架的研究者看。输入是这篇论文各小节的中文摘要。
    只输出一个 JSON 对象：
    {"question":"…","argument":"…","design":{"data":"…","method":"…"},"findings":["…","…","…"],"contribution":"…","limits":"…"}
    规则：
    - question：研究问题，一句话，以问号结尾，不超过 40 字。
    - argument：用一句话直接回答 question，不超过 50 字。实证研究优先概括数据支持的主要关系。讨论中尚待检验的机制只能写为可能解释，若有多种解释且无法区分，只写主要关系。
    - design.data：只用方法或摘要中明示的资料来源与样本，短语，不超过 40 字。国家、年份、样本量须有依据，勿把举例或讨论中出现的地名当成抽样地点。
    - design.method：识别策略或分析方法，短语，不超过 30 字。
    - findings：最多 3 条，每条不超过 40 字，按重要性排序，带上原文给的数字与方向。不要写方法、不要写贡献。
    - contribution：这项研究具体做了什么或提供了什么证据，一句话，不超过 45 字。
    - \(evidenceRule)
    - limits：作者承认的或设计上明显的局限，一句话，不超过 40 字；原文没有提就写空字符串。
    - 全部用简体中文，术语第一次出现时可在括号里留英文原词。不写「本文」「作者认为」这类开头。不编造输入里没有的内容。
    """
    static func overviewPrompt(_ meta: PJ, _ entries: [PJ]) -> String {
        let bodies = entries.map { e -> String in
            let head = e.get("zh").truthy ? JobsPy.str(e.get("zh")) : e.get("en").truthy ? JobsPy.str(e.get("en")) : ""
            return "### \(head) ###\n\(PLPy.prefix(e.get("body").truthy ? JobsPy.str(e.get("body")) : "", 2000))"
        }.joined(separator: "\n\n")
        return "题名：\(fmt(meta.get("title")))\n\n各小节的摘要：\n\n" + PLPy.prefix(bodies, 60000)
    }
    static func checkOverview(_ p: PJ) -> (Bool, String) {
        guard case .obj = p else { return (false, "overview must be an object") }
        for k in ["question", "argument", "contribution"] {
            guard case .str(let s) = p.get(k), !PLPy.isBlank(s) else { return (false, "overview.\(k) empty") }
        }
        if priorityClaim.test(p.get("contribution").string ?? "") { return (false, priorityFeedback) }
        guard case .arr(let f) = p.get("findings"), f.contains(where: { $0.string.map { !PLPy.isBlank($0) } ?? false }) else { return (false, "overview.findings empty") }
        return (true, "")
    }
    static func cleanOverview(_ p: PJ) -> PJ {
        func t(_ x: PJ) -> String { x.string.map { PLPy.strip($0) } ?? "" }
        var d = PJ.obj([])
        if case .obj = p.get("design") { d = p.get("design") }
        var findings: [PJ] = []
        // p.get("findings") or []：不是清单的真值在 Python 里会出错（校验过了，到这里一定是清单）
        if case .arr(let f) = p.get("findings") { findings = f.map { t($0) }.filter { !$0.isEmpty }.prefix(3).map { .str($0) } }
        return .obj([("question", .str(t(p.get("question")))), ("argument", .str(t(p.get("argument")))),
                     ("design", .obj([("data", .str(t(d.get("data")))), ("method", .str(t(d.get("method"))))])),
                     ("findings", .arr(findings)), ("contribution", .str(t(p.get("contribution")))), ("limits", .str(t(p.get("limits"))))])
    }
    static let fakeOverview = PJ.obj([("question", .str("替身问题？")), ("argument", .str("替身论点")), ("design", .obj([("data", .str("替身资料")), ("method", .str("替身方法"))])),
                                      ("findings", .arr([.str("替身发现")])), ("contribution", .str("替身贡献")), ("limits", .str(""))])
    // 只用已有的小节摘要写概览；写不成回 nil（概览是附加的，不让整份摘要失败）
    static func makeOverview(_ call: Call, _ meta: PJ, _ entries: [PJ], cancelled: () -> Bool = { false }, fake: Bool = false) throws -> PJ? {
        if fake { return fakeOverview }
        let r = try attempt(call, overviewSystem, overviewPrompt(meta, entries), checkOverview, overviewTokens, cancelled)
        return r.good.map { cleanOverview($0) }
    }

    static func withFeedback(_ prompt: String, _ raw: String, _ why: String) -> String {
        prompt + "\n\n--- PREVIOUS OUTPUT (failed validation: \(why)) ---\n\(PLPy.prefix(raw, 8000))"
            + "\n\n--- INSTRUCTION ---\nReturn the FULL corrected JSON. Keep all other parts identical to the previous output; "
            + "only fix the specific violation: \(why)."
    }
    // getattr(e, "message", None) or str(e)
    static func message(_ e: Error) -> String {
        if let a = e as? ApiError { return a.message }
        if let p = e as? JobsPyError { return p.message }
        if let f = e as? Failure { return f.message }
        if let b = e as? JobsPaidBlocked { return b.description }
        return (e as? CustomStringConvertible)?.description ?? e.localizedDescription
    }
    // 带着上一次不合格的原因重试。回 (合格的结果 或 nil, 最后一次解析出来的东西, 原因, 用了几次)
    static func attempt(_ call: Call, _ system: String, _ prompt: String, _ check: (PJ) -> (Bool, String), _ maxTokens: Int, _ cancelled: () -> Bool)
        throws -> (good: PJ?, last: PJ?, why: String, tries: Int) {
        var raw = "", why = "", last: PJ?
        for k in 0..<attempts {
            if cancelled() { throw Cancelled() }
            do { raw = try call(system, !why.isEmpty && !raw.isEmpty ? withFeedback(prompt, raw, why) : prompt, maxTokens) }
            catch is Cancelled { throw Cancelled() }
            catch { why = message(error); raw = ""; continue }
            guard let parsed = parseJSON(raw) else { why = "JSON parse error"; continue }
            last = parsed
            let (ok, reason) = check(parsed)
            why = reason
            if ok { return (parsed, parsed, "", k + 1) }
        }
        return (nil, last, why, attempts)
    }

    static func fakeEntry(_ unit: Unit, pages: Bool = true) -> PJ {
        let q = "「stand-in quote｜替身引文」" + (pages ? "（p.1）" : "")
        let body = (0..<4).map { "- **替身要点 \($0 + 1)**：这是开发用的假摘要，说明这一节在讲什么，并且写得足够长。\(q)\n    - 展开的一层说明，补充上面这一点的依据与细节。" }.joined(separator: "\n")
        return .obj([("en", .str(unit.name)), ("zh", .str("替身小节")), ("body", .str(body))])
    }

    private static let manyNewlines = PLRe("\\n{3,}")
    // 正文 → summary.json 的内容。progress(stage, i, n)；cancelled() 为真时停下（丢 Cancelled）。失败丢 Failure（界面文字）
    static func run(_ call: @escaping Call, meta: PJ, text: String, origin: String = "draft", titleZh: String = "",
                    progress: @escaping (_ stage: String, _ i: Int, _ n: Int) -> Void = { _, _, _ in }, cancelled: @escaping () -> Bool = { false }, fake: Bool = false) throws -> PJ {
        let system = fake ? "" : systemPrompt()
        let pages = page.test(text)
        var units = hasHeading.test(text) ? splitByHeadings(text) : []
        var mode = "per-section-fanout"
        if units.count < 2 {                                  // 没有标题的逐页文字：先请模型列出小节标题
            progress("outline", 0, 1)
            var heads: [PJ] = []
            if !fake {
                let r = try attempt(call, outlineSystem, PLPy.prefix(text, 80000), { p in
                    if case .arr(let a) = p.get("sections"), a.count >= 2 { return (true, "need >= 2 sections") }
                    return (false, "need >= 2 sections")
                }, outlineTokens, cancelled)
                if let g = r.good, case .arr(let a) = g.get("sections") { heads = a }
            }
            units = splitByOutline(text, heads)
            mode = "outline-fanout"
        }
        if units.count < 2 {                                  // 还是分不出小节：整篇当一节，切成几段各写
            let u = Array(text.unicodeScalars), size = 12000
            var parts: [Unit] = [], i = 0, k = 0
            while i < min(u.count, 80000) { parts.append(Unit(name: "Part \(k + 1)", text: PLPy.str(u[i..<min(u.count, i + size)]))); i += size; k += 1 }
            units = mergeSmall(parts)
            if units.isEmpty { units = [Unit(name: "Full text", text: PLPy.prefix(text, unitMax))] }
            mode = "chunk-fanout"
        }
        let n = units.count
        progress("generating", 0, n)

        typealias Res = (good: PJ?, last: PJ?, why: String, tries: Int)
        let lock = NSLock()
        var done = 0, next = 0
        var results = [Result<Res, Error>?](repeating: nil, count: n)
        let all = units
        func one(_ k: Int) throws -> Res {
            let u = all[k]
            let res: Res
            if fake { res = (fakeEntry(u, pages: pages), nil, "", 1) }
            else {
                let cap = max(1400, lengthTarget(PLPy.len(u.text)).1 + 500)       // 写得过长也算不合格
                res = try attempt(call, system, sectionPrompt(meta, k, n, u, pages: pages), { p in
                    let (good, why) = checkEntry(p, pages: pages)
                    if good, let body = p.get("body").string, PLPy.len(body) > cap {
                        return (false, "body \(PLPy.len(body))字 太长,压缩到 \(cap - 400) 字以内(删掉重复与解释性的话,保留论点、证据与逐字引用)")
                    }
                    return (good, why)
                }, sectionTokens, cancelled)
            }
            // 进度在同一把锁里报：两条线程先后做完时，不让较小的那个数后到、把进度盖回去
            // （Python 有全局锁，几乎不会错开；这里是真的并行，「连不上」的用例偶尔会停在 4/5 而不是 5/5）
            lock.lock(); done += 1; progress("generating", done, n); lock.unlock()
            return res
        }
        // ThreadPoolExecutor(max_workers=3)：三条线程依序领小节；全部做完之后，照小节的顺序取结果（第一个出错的那一节的错误丢出去）
        let group = DispatchGroup()
        for w in 0..<min(workers, n) {
            group.enter()
            let t = Thread {
                while true {
                    lock.lock(); let k = next; next += 1; lock.unlock()
                    if k >= n { break }
                    let r: Result<Res, Error>
                    do { r = .success(try one(k)) } catch { r = .failure(error) }
                    lock.lock(); results[k] = r; lock.unlock()
                }
                group.leave()
            }
            t.name = "summary-\(w)"; t.stackSize = 8 << 20
            t.start()
        }
        group.wait()
        var entries: [PJ] = [], soft: [PJ] = [], failed: [PJ] = []
        var firstFailedErr: String?
        for (u, r) in zip(units, results) {
            let (good, last, why, _) = try r!.get()
            var e = good
            if e == nil, let l = last, case .str(let body) = l.get("body"), PLPy.len(PLPy.strip(body)) >= 120 { e = l }
            guard let e else {
                failed.append(.obj([("section", .str(u.name)), ("err", .str(why))]))
                if firstFailedErr == nil { firstFailedErr = why }
                continue
            }
            if good == nil { soft.append(.obj([("section", .str(u.name)), ("err", .str(why))])) }
            let en = e.get("en").truthy ? JobsPy.str(e.get("en")) : u.name
            let zh = e.get("zh").truthy ? JobsPy.str(e.get("zh")) : ""
            let body = (e.get("body").string ?? "").replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\t", with: "    ")
            entries.append(.obj([("en", .str(PLPy.strip(en))), ("zh", .str(PLPy.strip(zh))), ("body", .str(PLPy.strip(manyNewlines.sub(body, "\n\n"))))]))
        }
        if entries.count < min(2, n) { throw Failure(message: "生成摘要失败：" + (firstFailedErr ?? "模型没有给出可用的内容")) }
        if cancelled() { throw Cancelled() }
        progress("synthesis", 0, 1)
        var syn: PJ
        if fake {
            syn = .obj([("synthesis", .arr(labels.map { .obj([("label", .str($0)), ("items", .arr([.str("替身条目")]))]) })), ("title_zh", .str("（替身摘要）"))])
        } else {
            let r = try attempt(call, system, synthesisPrompt(meta, entries, wantTitle: titleZh.isEmpty), checkSynthesis, synthTokens, cancelled)
            guard let g = r.good else { throw Failure(message: "生成摘要失败：三项综合没有写成（" + r.why + "）") }
            syn = g
        }
        let overview = try makeOverview(call, meta, entries, cancelled: cancelled, fake: fake)
        var tags: [PJ] = []
        if case .arr(let t) = meta.get("tags") { tags = Array(t.prefix(5)) }
        let stamp = DateFormatter(); stamp.locale = Locale(identifier: "en_US_POSIX"); stamp.timeZone = .current; stamp.dateFormat = "yyyy-MM-dd'T'HH:mm:ssxx"
        var prov: [(String, PJ)] = [("generator", .str("wenxian-reader/si-summarize")), ("spec_version", .str(specVersion)),
                                    ("paper_type", .str(fmt(meta.get("type"), "journal_article"))), ("generated_at", .str(stamp.string(from: Date()))),
                                    ("mode", .str(mode)), ("source", .str(origin)), ("n_sections_processed", .int(entries.count)), ("page_markers", .bool(pages))]
        if !soft.isEmpty { prov.append(("soft_sections", .arr(soft))) }
        if !failed.isEmpty { prov.append(("failed_sections", .arr(failed))) }
        let tz = !titleZh.isEmpty ? titleZh : syn.get("title_zh").truthy ? JobsPy.str(syn.get("title_zh")) : fmt(meta.get("title_zh"))
        var synthesis: [PJ] = []
        if case .arr(let buckets) = syn.get("synthesis") {
            for b in buckets {
                var items: [PJ] = []
                if case .arr(let xs) = b.get("items") { items = xs.compactMap { $0.string }.filter { !PLPy.isBlank($0) }.map { .str(PLPy.strip($0)) } }
                synthesis.append(.obj([("label", b.get("label")), ("items", .arr(items))]))
            }
        }
        var payload: [(String, PJ)] = [("title", .str(fmt(meta.get("title")))), ("title_zh", .str(PLPy.strip(tz))),
                                       ("authors", meta.get("authors").truthy ? meta.get("authors") : .str("")), ("journal", .str(fmt(meta.get("journal")))),
                                       ("year", .str(fmt(meta.get("year")))), ("tags", .arr(tags)), ("chapters", .arr(entries)), ("synthesis", .arr(synthesis))]
        if let ov = overview, ov.truthy { payload.append(("overview", ov)) }
        payload.append(("_provenance", .obj(prov)))
        return .obj(payload)
    }
}
