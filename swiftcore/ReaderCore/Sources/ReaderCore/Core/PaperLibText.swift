import Foundation

// 照 v2dev/paperlib.py 后半（纯文字处理）、paperlib_build.py 的 paged_text／draft_text／add_pages、tts_server.py 的 md_blocks。
// 这一组的读接口只用到：对照稿 → 阅读稿（取摘要、算写摘要用的全文有多长）、书目里的摘要、逐页全文能不能读。
enum PaperLibText {
    static func pageMark(_ n: Int) -> String { "<!-- p:\(n) -->" }
    static let pageMarkRe = PLRe("<!--\\s*p:(\\d+)\\s*-->")

    // MARK: md_line、文件头
    private static let ltTag = PLRe("<(?=[A-Za-z/!])")
    private static let bulletHead = PLRe("^([-+*])(\\s)")
    static func mdLine(_ raw: String) -> String {
        var s = PLPy.strip(PLPy.oneSpace(raw))
        s = ltTag.sub(s, "< ")
        var u = Array(s.unicodeScalars), i = 0
        while i < u.count, u[i] == "#" || u[i] == ">" || u[i] == "|" { u[i] = u[i] == "#" ? "＃" : (u[i] == ">" ? "＞" : "¦"); i += 1 }
        s = PLPy.str(u)
        if let m = bulletHead.match(s) { s = "–" + (m.group(2) ?? "") + (s as NSString).substring(from: m.end) }
        return s
    }
    static func frontMatter(_ d: PaperLib.Detail, id: String, source: String, sourceFile: String) -> String {
        let rows = [("library_id", id), ("library_source", source), ("source_file", sourceFile), ("title", d.title), ("authors", d.authors), ("journal", d.journal),
                    ("year", d.year == 0 ? "" : String(d.year)), ("doi", d.doi)]
        return "---\n" + rows.map { $0.0 + ": " + PLPy.jsonString($0.1) }.joined(separator: "\n") + "\n---\n\n"
    }

    // MARK: 摘要
    static let abstractLimit = 6000
    static func abstractCap(_ t: String) -> String {
        let s = PLPy.strip(t)
        return PLPy.len(s) <= abstractLimit ? s : PLPy.rstrip(PLPy.prefix(s, abstractLimit)) + "…"
    }
    static func cjkShare(_ body: String) -> Double {
        let u = body.unicodeScalars
        return Double(u.filter { PLPy.isCJK($0) }.count) / Double(u.count)
    }
    private static let frontA = PLRe("\\A---\\n[\\s\\S]*?\\n---\\n")
    private static let comment = PLRe("<!--[\\s\\S]*?-->")
    private static let absHeading = PLRe("^(#{1,6})\\s+(.+?)\\s*#*$")
    private static let headSplit = PLRe("｜|\\s\\|\\s")
    private static let headClean = PLRe("[\\s:：.。*_]+")
    private static let quoteLead = PLRe("^>\\s?")
    private static let blankLines = PLRe("\\n\\s*\\n")
    private static let absPara = PLRe("^(\\*\\*)?(abstract)(\\*\\*)?[\\s:：.]+(?=\\S)", i: true)
    private static let zhAbsHead = PLRe("^(\\*\\*)?摘\\s*要")
    private static let zhAbsStrip = PLRe("^(\\*\\*)?摘\\s*要(\\*\\*)?[\\s:：]*")
    // 阅读稿里标题是 Abstract／摘要 的那一节 → (en, zh)；没有回 nil
    static func abstractFromMarkdown(_ md: String) -> (en: String, zh: String)? {
        var text = frontA.sub(md.replacingOccurrences(of: "\r", with: ""), "", count: 1)
        text = comment.sub(text, "")
        var paras: [String] = [], cur: [String] = [], inside = false
        func flush() { if !cur.isEmpty { paras.append(cur.joined(separator: " ")); cur.removeAll() } }
        for raw in text.components(separatedBy: "\n") {
            let line = PLPy.strip(raw)
            if let m = absHeading.match(line) {
                if inside { break }
                let parts = headSplit.split(m.group(2) ?? "").map { PLPy.lower(headClean.sub($0, "")) }
                inside = parts.contains { $0 == "abstract" || $0 == "摘要" }
                continue
            }
            if !inside { continue }
            if line.isEmpty { flush() }
            else if PLPy.hasPrefix(line, "![") || PLPy.hasPrefix(line, "|") || PLPy.hasPrefix(line, "```") { flush() }
            else { cur.append(quoteLead.sub(line, "", count: 1)) }
        }
        flush()
        var en: [String] = [], zh: [String] = []
        for para in paras {
            let body = PLPy.noSpace(para)
            if body.isEmpty { continue }
            if cjkShare(body) >= 0.3 { zh.append(para) } else { en.append(para) }
        }
        if en.isEmpty && zh.isEmpty {
            // 没有独立的小节：摘要是以「Abstract」「摘要」开头的一段，连同紧跟的译文
            var ps = blankLines.split(text).map { blk in
                blk.components(separatedBy: "\n").filter { !PLPy.isBlank($0) }.map { quoteLead.sub(PLPy.strip($0), "", count: 1) }.joined(separator: " ")
            }
            ps = Array(ps.filter { !$0.isEmpty && !PLPy.hasPrefix($0, "#") && !PLPy.hasPrefix($0, "![") && !PLPy.hasPrefix($0, "|") && !PLPy.hasPrefix($0, "```") }.prefix(14))
            for (k, para) in ps.enumerated() {
                if let m = absPara.match(para), PLPy.len(para) > 300 {
                    en.append(PLPy.strip((para as NSString).substring(from: m.end)))
                    let nxt = k + 1 < ps.count ? ps[k + 1] : ""
                    if zhAbsHead.match(nxt) != nil { zh.append(PLPy.strip(zhAbsStrip.sub(nxt, "", count: 1))) }
                    break
                }
            }
            if en.isEmpty && zh.isEmpty { return nil }
        }
        return (abstractCap(en.joined(separator: "\n\n")), abstractCap(zh.joined(separator: "\n\n")))
    }
    // meta.json 的 abstract（文字，或 {en, zh}）
    static func abstractFromMeta(_ meta: PLJSON?) -> (en: String, zh: String)? {
        guard let meta, meta.isDict else { return nil }
        let v = meta["abstract"]
        var en = "", zh = ""
        if v.isDict {
            en = PaperLib.str(v["en"])
            zh = PaperLib.str(v["zh"].truthy ? v["zh"] : (v["zh_cn"].truthy ? v["zh_cn"] : v["cn"]))
        } else if case .str(let s) = v, !PLPy.isBlank(s) {
            if cjkShare(PLPy.noSpace(s)) >= 0.3 { zh = PLPy.strip(s) } else { en = PLPy.strip(s) }
        } else { return nil }
        if en.isEmpty && zh.isEmpty { return nil }
        return (abstractCap(en), abstractCap(zh))
    }

    // MARK: 逐页全文能不能读（只要 ok）
    private static let cid = PLRe("\\(cid:\\d+\\)")
    static let commonWords: Set<String> = Set(("the of and to in a is that for it as with was on are by be this which or from at not have an were their has but we they "
                                              + "de la le les des et en un une du que der die und das den von zu el los las y del se").split(separator: " ").map(String.init))
    static func textQualityOK(_ pages: [(Int, String)]) -> Bool {
        var text = pages.map { $0.1 }.joined(separator: "\n")
        let nPages = max(1, pages.count)
        var body = PLPy.noSpace(text)
        var n = PLPy.len(body)
        if n < max(200, 60 * nPages) { return false }
        let cidChars = cid.findall(body).reduce(0) { $0 + PLPy.len($1) }
        if Double(cidChars) > Double(n) * 0.25 { return false }
        if cidChars > 0 {
            text = cid.sub(text, "")
            body = PLPy.noSpace(text)
            n = PLPy.len(body)
        }
        var letters = 0, bad = 0, cjk = 0
        for u in body.unicodeScalars {
            let v = u.value
            if PLPy.isAsciiLetter(u) || (v >= 0xC0 && v <= 0x24F) || PLPy.isCJK(u) { letters += 1 }
            if PLPy.isCJK(u) { cjk += 1 }
            // 原样照搬：样式 [\x00-\x08\x0b\x0c\x0e-\x1f-] 结尾的连字符也算在「坏字符」里
            if v == 0xFFFD || v <= 0x08 || v == 0x0B || v == 0x0C || (v >= 0x0E && v <= 0x1F) || v == 0x2D { bad += 1 }
        }
        if Double(letters) / Double(n) < 0.5 || Double(bad) / Double(n) > 0.03 { return false }
        // re.findall(r"[A-Za-z]{2,}", text)
        var latin = 0, vowel = 0, common = 0
        var run = String.UnicodeScalarView()
        func close() {
            if run.count >= 2 {
                latin += 1
                if run.contains(where: { "aeiouyAEIOUY".unicodeScalars.contains($0) }) { vowel += 1 }
                if commonWords.contains(String(run).lowercased()) { common += 1 }
            }
            run = String.UnicodeScalarView()
        }
        for u in text.unicodeScalars { if PLPy.isAsciiLetter(u) { run.append(u) } else if !run.isEmpty { close() } }
        close()
        if latin > 0, Double(cjk) < Double(n) * 0.2 {
            let vowels = Double(vowel) / Double(latin), commons = Double(common) / Double(latin)
            if vowels < 0.72 || (latin > 400 && commons < 0.08) { return false }
        }
        return true
    }

    // MARK: 对照稿 → 阅读稿
    private static let suiteNotice = PLRe("^(DOI[:：]|來源|来源|中英文?對照閱讀版|中英文?对照阅读版|閱讀注意|阅读注意)")
    private static let suitePageLink = PLRe("^\\[(?:查看原頁|查看原页)\\]\\(.*?(?:#page=(\\d+))?>?\\)\\s*$")
    private static let suiteBlock = PLRe("^<!--\\s*p(\\d{1,4})_b\\d+[\\w+\\-]*\\s*-->$")
    private static let zhMark = PLRe("^>\\s*\\*\\*(中文|中文表格|译文|譯文)\\*\\*\\s*$")
    private static let kicker = PLRe("^(original (research )?(article|paper)|research (article|note|paper|letter)|article|review( article)?|letter|"
                                     + "short communication|special issue article|book review)$", i: true)
    private static let runHead = PLRe("©|\\bVol(?:ume)?\\.?\\s*\\d|Article reuse guidelines|journals\\.sagepub\\.com|sagepub\\.com/journals-permissions|^doi:\\s*10\\.", i: true)
    private static let plainDrop = PLRe("[^a-z0-9㐀-鿿]+")
    private static let h1Line = PLRe("^#\\s+\\S")
    private static let titleSplit = PLRe("\\s+\\|\\s+|｜")
    private static let pdfPageHead = PLRe("^#{1,6}\\s*PDF Page\\s+(\\d+)\\s*$", i: true)
    private static let anyHeading = PLRe("^(#{1,6})\\s+(.+)$")
    private static let zhLabel = PLRe("\\*\\*(中文|中文表格|译文|譯文)\\*\\*")
    private static let imageLine = PLRe("^!\\[([^\\]]*)\\]\\(([^)\\s]+)\\)\\s*$")
    private static let assetPage = PLRe("/p(\\d{1,4})_")
    private static let manyNewlines = PLRe("\\n{3,}")
    static func plainKey(_ s: String) -> String { plainDrop.sub(PLPy.lower(s), "") }
    static func toInt(_ s: String?) -> Int { (s ?? "").unicodeScalars.reduce(0) { $0 * 10 + (PLPy.digitValue($1) ?? 0) } }

    // 第一页题名之前的版面零件与正文里重复的题名：这些行的序号
    static func frontFurniture(_ lines: [String], titleEn: String) -> Set<Int> {
        var units: [(Int, Int, String)] = [], i = 0, seenH1 = false
        let n = lines.count
        while i < n, units.count < 8 {
            let s = PLPy.strip(lines[i])
            if PLPy.hasPrefix(s, "#") {
                if seenH1 { break }
                seenH1 = true; i += 1; continue
            }
            if let m = suitePageLink.match(s), let g = m.group(1), toInt(g) > 1 { break }
            if let m = suiteBlock.match(s), toInt(m.group(1)) > 1 { break }
            if s.isEmpty || "<>![|".unicodeScalars.contains(s.unicodeScalars.first!) || suiteNotice.match(s) != nil { i += 1; continue }
            var j = i
            while j < n, !PLPy.isBlank(lines[j]), !PLPy.hasPrefix(PLPy.strip(lines[j]), ">") { j += 1 }
            let text = PLPy.strip(lines[i..<j].map { PLPy.strip($0) }.joined(separator: " "), chars: "* ")
            var k = j
            while k < n, PLPy.isBlank(lines[k]) { k += 1 }
            var end = j
            if k < n, zhMark.match(PLPy.strip(lines[k])) != nil {
                while k < n, PLPy.hasPrefix(PLPy.strip(lines[k]), ">") { k += 1 }
                end = k
            }
            units.append((i, end, text))
            i = end
        }
        let want = plainKey(titleEn)
        let hit = units.firstIndex { PLPy.len(want) >= 8 && PLPy.same(plainKey($0.2), want) }
        var drop: [(Int, Int, String)]
        if let h = hit, h <= 5, units[..<h].allSatisfy({ PLPy.len($0.2) < 260 }) { drop = Array(units[...h]) }
        else { drop = units.prefix(4).filter { kicker.match($0.2) != nil || (PLPy.len($0.2) < 220 && runHead.search($0.2) != nil) } }
        var out = Set<Int>()
        for (a, b, _) in drop where a < b { for x in a..<b { out.insert(x) } }
        return out
    }
    static func bilingualToReader(_ md: String) -> String {
        let lines = md.replacingOccurrences(of: "\r", with: "").components(separatedBy: "\n")
        var out: [String] = [], zh: [String] = [], inZh = false, seenTitle = false
        var lastPage: Int?, inBody = false
        var h1 = ""
        for l in lines { let s = PLPy.strip(l); if h1Line.match(s) != nil { h1 = PLPy.strip(PLPy.str(Array(s.unicodeScalars).dropFirst(2))); break } }
        let skip = frontFurniture(lines, titleEn: h1.isEmpty ? "" : (titleSplit.split(h1).first ?? ""))
        func flushZh() {
            if inZh, !zh.isEmpty { out.append(mdLine(zh.joined(separator: " "))); out.append("") }
            zh = []; inZh = false
        }
        func mark(_ page: Int) {
            if page != lastPage { out.append(pageMark(page)); out.append(""); lastPage = page }
        }
        for (idx, raw) in lines.enumerated() {
            if skip.contains(idx) { continue }
            let line = PLPy.rstrip(raw)
            let s = PLPy.strip(line)
            if let m = pdfPageHead.match(s) { flushZh(); mark(toInt(m.group(1))); continue }
            if let m = suitePageLink.match(s) {
                flushZh()
                if let g = m.group(1) { mark(toInt(g)) }
                continue
            }
            if let m = suiteBlock.match(s) { flushZh(); inBody = true; mark(toInt(m.group(1))); continue }
            if let m = anyHeading.match(s) {
                flushZh()
                let level = (m.group(1) ?? "").count, title = PLPy.strip(m.group(2) ?? "")
                if level == 1, !seenTitle { seenTitle = true; out.append("# " + title); out.append(""); continue }
                inBody = true
                var parts = titleSplit.split(title).map { PLPy.strip($0) }.filter { !$0.isEmpty }
                if parts.count == 2, PLPy.same(parts[0], parts[1]) { parts = [parts[0]] }
                out.append(String(repeating: "#", count: max(2, level - 1)) + " " + parts.prefix(2).joined(separator: "｜")); out.append("")
                continue
            }
            if PLPy.hasPrefix(s, ">") {
                let content = PLPy.strip(quoteLead.sub(s, "", count: 1))
                if zhLabel.fullmatch(content) != nil { flushZh(); inZh = true; inBody = true; continue }
                if inZh { if !content.isEmpty { zh.append(content) }; continue }
                out.append(line)
                continue
            }
            if s.isEmpty {
                if inZh, !zh.isEmpty { flushZh() } else if !inZh { out.append("") }
                continue
            }
            flushZh()
            if !inBody, suiteNotice.match(s) != nil { continue }
            if let m = imageLine.match(s), let p = assetPage.search(m.group(2) ?? "") { mark(toInt(p.group(1))) }
            out.append(line)
        }
        flushZh()
        return PLPy.strip(manyNewlines.sub(out.joined(separator: "\n"), "\n\n")) + "\n"
    }

    // MARK: Markdown 区块（tts_server.md_blocks）
    private static let reFront = PLRe("^---\\n[\\s\\S]*?\\n---\\n")
    private static let reFence = PLRe("^\\s*(```|~~~)")
    private static let reHeading = PLRe("^(#{1,6})\\s+(.*?)\\s*#*\\s*$")
    private static let reHR = PLRe("^\\s*([-*_])(\\s*\\1){2,}\\s*$")
    private static let reFootDef = PLRe("^\\[\\^([^\\]]+)\\]:\\s*(.*)$")
    private static let reQuote = PLRe("^\\s*>")
    private static let reQuoteStrip = PLRe("^\\s*>\\s?")
    private static let reLI = PLRe("^\\s*([-*+]|\\d+[.)])\\s+(.*)$")
    private static let reLICont = PLRe("^\\s{2,}\\S")
    private static let reTable = PLRe("^\\s*\\|")
    // normalize_text：去掉开头的 BOM、换行统一成 \n
    static func normalizeText(_ s: String) -> String {
        PLPy.universalNewlines(PLPy.strip(s, right: false) { $0.value == 0xFEFF })
    }
    static func mdBlocks(_ md: String) -> [(kind: String, text: String)] {
        var t = reFront.match(normalizeText(md)).map { (normalizeText(md) as NSString).substring(from: $0.end) } ?? normalizeText(md)
        t = comment.sub(t, "")
        var out: [(String, String)] = []
        blocks(t.components(separatedBy: "\n"), &out)
        return out
    }
    private static func blocks(_ lines: [String], _ out: inout [(String, String)]) {
        var i = 0, para: [String] = []
        func flush(_ out: inout [(String, String)]) { if !para.isEmpty { out.append(("p", para.joined(separator: " "))); para.removeAll() } }
        while i < lines.count {
            let L = lines[i]
            if reFence.match(L) != nil {
                flush(&out)
                let fence = PLPy.prefix(PLPy.strip(L), 3)
                var buf: [String] = [], j = i + 1
                while j < lines.count, !PLPy.hasPrefix(PLPy.strip(lines[j]), fence) { buf.append(lines[j]); j += 1 }
                out.append(("code", buf.joined(separator: "\n"))); i = j + 1; continue
            }
            if let h = reHeading.match(L) { flush(&out); out.append(("h\((h.group(1) ?? "").count)", h.group(2) ?? "")); i += 1; continue }
            if reHR.match(L) != nil { flush(&out); i += 1; continue }
            if let fn = reFootDef.match(L) { flush(&out); out.append(("footnote", fn.group(2) ?? "")); i += 1; continue }
            if reQuote.match(L) != nil {
                flush(&out)
                var buf: [String] = []
                while i < lines.count, reQuote.match(lines[i]) != nil { buf.append(reQuoteStrip.sub(lines[i], "", count: 1)); i += 1 }
                blocks(buf, &out); continue
            }
            if reLI.match(L) != nil {
                flush(&out)
                var items: [String] = []
                while i < lines.count {
                    if let m = reLI.match(lines[i]) { items.append(m.group(2) ?? ""); i += 1 }
                    else if reLICont.match(lines[i]) != nil, !items.isEmpty { items[items.count - 1] += " " + PLPy.strip(lines[i]); i += 1 }
                    else { break }
                }
                out.append(contentsOf: items.map { ("li", $0) }); continue
            }
            if reTable.match(L) != nil {
                flush(&out)
                var rows: [String] = []
                while i < lines.count, reTable.match(lines[i]) != nil { rows.append(PLPy.strip(lines[i])); i += 1 }
                out.append(("table", rows.joined(separator: "\n"))); continue
            }
            if PLPy.isBlank(L) { flush(&out); i += 1; continue }
            para.append(PLPy.strip(L)); i += 1
        }
        flush(&out)
    }
    private static let pageMapFront = PLRe("^\u{FEFF}?---\\r?\\n[\\s\\S]*?\\r?\\n---\\r?\\n")
    // 阅读稿里每个区块在 PDF 的第几页
    static func pageMap(_ md: String) -> [Int: Int] {
        let body = pageMapFront.match(md).map { (md as NSString).substring(from: $0.end) } ?? md
        let parts = pageMarkRe.split(body)
        if parts.count < 3 { return [:] }
        var out: [Int: Int] = [:], b = mdBlocks(parts[0]).count
        var k = 1
        while k < parts.count - 1 {
            let n = mdBlocks(parts[k + 1]).count, page = toInt(parts[k])
            for i in b..<(b + n) { out[i] = page }
            b += n
            k += 2
        }
        return out
    }

    // MARK: 写摘要用的全文（paperlib_build）
    // [(页码, 文字)] → 带 [[p.N]] 记号的全文；出版社的封面页跳过
    static func pagedText(_ pages: [(Int, String)]) -> String {
        var out: [String] = [], skipped = false
        for (n, raw) in pages {
            let t = PLPy.strip(raw)
            if t.isEmpty { continue }
            let low = PLPy.lower(t)
            if !skipped, n <= 2, PLPy.len(t) < 2600, PLPy.contains(low, "to cite this article") || PLPy.contains(low, "journal homepage") || PLPy.contains(low, "taylor & francis") { skipped = true; continue }
            out.append("[[p.\(n)]]\n" + t)
        }
        return out.joined(separator: "\n\n")
    }
    private static let refsHead = PLRe("^(references?|bibliography|works cited|参考文献|參考文獻)\\b", i: true)
    private static let hKind = PLRe("^h[1-6]$")
    private static let barSplit = PLRe("\\s*[｜|]\\s*")
    static func isZh(_ s: String) -> Bool {
        var c = 0, a = 0
        for u in s.unicodeScalars { if u.value >= 0x3400 && u.value <= 0x9FFF { c += 1 } else if PLPy.isAsciiLetter(u) { a += 1 } }
        return c > 0 && Double(c) >= max(1, Double(a) / 5)
    }
    static func draftText(_ md: String, pages: [Int: Int]) -> String {
        let blocks = mdBlocks(md)
        func run(_ keepZh: Bool) -> String {
            var out: [String] = [], last: Int?
            for (i, b) in blocks.enumerated() {
                var text = PLPy.squeeze(b.text)
                if text.isEmpty || b.kind == "code" { continue }
                if hKind.match(b.kind) != nil {
                    let title = keepZh ? text : PLPy.strip(barSplit.split(text).first ?? "")
                    if refsHead.match(title) != nil || refsHead.match(PLPy.strip(text.components(separatedBy: "｜").last ?? "")) != nil { break }
                    text = String(repeating: "#", count: Int(b.kind.dropFirst()) ?? 1) + " " + title
                } else if !keepZh, b.kind != "table", isZh(text) { continue }
                if let pg = pages[i], pg != 0, pg != last { out.append("[[p.\(pg)]]"); last = pg }
                out.append(text)
            }
            return out.joined(separator: "\n\n")
        }
        let en = run(false), full = run(true)
        return Double(PLPy.len(en)) >= Double(PLPy.len(full)) * 0.3 ? en : full
    }
    static func squash(_ s: String) -> String {
        var v = String.UnicodeScalarView()
        for u in PLPy.lower(s).unicodeScalars where PLPy.isAsciiDigit(u) || (u.value >= 0x61 && u.value <= 0x7A) || (u.value >= 0x3400 && u.value <= 0x9FFF) { v.append(u) }
        return String(v)
    }
    // 没有页码的阅读稿全文，用 PDF 的逐页文字对上页码
    static func addPages(_ text: String, _ pages: [(Int, String)]) -> String {
        let flat = pages.map { ($0.0, squash($0.1)) }
        if flat.isEmpty { return text }
        var out: [String] = [], cur: Int?, k = 0, hits = 0
        for blk in blankLines.split(text) {
            let b = PLPy.strip(blk)
            if b.isEmpty { continue }
            if !PLPy.hasPrefix(b, "#") {
                let key = PLPy.prefix(squash(b), 40)
                if PLPy.len(key) >= 25 {
                    let short = PLPy.prefix(key, 25)
                    var j = k
                    while j < min(flat.count, k + 4) {
                        if PLPy.contains(flat[j].1, key) || PLPy.contains(flat[j].1, short) { k = j; hits += 1; break }
                        j += 1
                    }
                }
                if flat[k].0 != cur { cur = flat[k].0; out.append("[[p.\(flat[k].0)]]") }
            }
            out.append(b)
        }
        return hits >= 3 ? out.joined(separator: "\n\n") : text
    }
}
