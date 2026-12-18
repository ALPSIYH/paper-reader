import Foundation

// 朗读稿的切分（G9）：v2dev/reader-core.js 的 parse() 搬成 Swift，修订号与它相同（PARSER_REV）。
// 做法照原样：Markdown 切块 → 渲染成同一份 HTML → 解析成节点树 → 挑出朗读的句子 → 分成语音片段。
// 结果必须和原版逐段相同，否则朗读稿的版本或文字一变，已经合成的语音就对不上。所以：
//   · 字数一律按 UTF-16 码元算（JS 的 length）；
//   · 正则里的 \d、\w、\b 只认 ASCII（JS 不带 u 旗标时的行为），\s 用 JS 的空白集合，$ 只在结尾；
//   · HTML 解析丢掉 U+0000（WebKit 的行为，已登记的文字里没有它）。
// 对照：tools/parsecheck（用数据库里已登记的朗读稿逐段比）。

enum RP {
    static let parserRev = 6
    static let groupChars = 600

    // ---------- 正则（JS 写法 → ICU 写法）----------
    static let wsIn = "\\t\\n\\u000B\\f\\r \\u00A0\\u1680\\u2000-\\u200A\\u2028\\u2029\\u202F\\u205F\\u3000\\uFEFF"
    static let W = "[" + wsIn + "]", NW = "[^" + wsIn + "]"
    static let WB = "(?:(?<=[A-Za-z0-9_])(?![A-Za-z0-9_])|(?<![A-Za-z0-9_])(?=[A-Za-z0-9_]))"

    final class RX: @unchecked Sendable {
        let re: NSRegularExpression
        init(_ p: String, i: Bool = false) { re = try! NSRegularExpression(pattern: p, options: i ? [.caseInsensitive] : []) }
        func test(_ s: String) -> Bool { re.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil }
        func first(_ s: String) -> NSTextCheckingResult? { re.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) }
        func all(_ s: String) -> [NSTextCheckingResult] { re.matches(in: s, range: NSRange(location: 0, length: (s as NSString).length)) }
        func count(_ s: String) -> Int { re.numberOfMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length)) }
        func strings(_ s: String) -> [String] { let ns = s as NSString; return all(s).map { ns.substring(with: $0.range) } }
        // 全部替换；f 拿到各组（没有参与的组是 nil）
        func replace(_ s: String, _ f: ([String?]) -> String) -> String {
            let ns = s as NSString
            var out = "", at = 0
            for m in all(s) {
                out += ns.substring(with: NSRange(location: at, length: m.range.location - at))
                out += f((0..<m.numberOfRanges).map { m.range(at: $0).location == NSNotFound ? nil : ns.substring(with: m.range(at: $0)) })
                at = m.range.location + m.range.length
            }
            return out + ns.substring(from: at)
        }
        func replaceFirst(_ s: String, _ f: ([String?]) -> String) -> String {
            let ns = s as NSString
            guard let m = first(s) else { return s }
            return ns.substring(to: m.range.location) + f((0..<m.numberOfRanges).map { m.range(at: $0).location == NSNotFound ? nil : ns.substring(with: m.range(at: $0)) })
                + ns.substring(from: m.range.location + m.range.length)
        }
        func group(_ m: NSTextCheckingResult, _ k: Int, _ s: String) -> String? { m.range(at: k).location == NSNotFound ? nil : (s as NSString).substring(with: m.range(at: k)) }
    }

    // ---------- JS 的字符串行为 ----------
    static let wsSet: Set<UInt16> = {
        var s: Set<UInt16> = [9, 10, 11, 12, 13, 32, 0xA0, 0x1680, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF]
        for c in 0x2000...0x200A { s.insert(UInt16(c)) }
        return s
    }()
    static func trim(_ s: String) -> String {
        let u = Array(s.utf16)
        var a = 0, b = u.count
        while a < b, wsSet.contains(u[a]) { a += 1 }
        while b > a, wsSet.contains(u[b - 1]) { b -= 1 }
        return a == 0 && b == u.count ? s : String(utf16CodeUnits: Array(u[a..<b]), count: b - a)
    }
    static func len(_ s: String) -> Int { s.utf16.count }
    static let rxWS = RX(W + "+")
    static func collapse(_ s: String) -> String { rxWS.replace(s) { _ in " " } }

    // ---------- 共用常数 ----------
    static let cjkSet = "぀-ヿ㐀-鿿豈-﫿"
    static let rxCJK = RX("[" + cjkSet + "]"), rxLat = RX("[A-Za-z]")
    static func langOf(_ t: String) -> String {
        let cjk = rxCJK.count(t), lat = rxLat.count(t)
        if cjk == 0 && lat == 0 { return "any" }
        return Double(cjk) >= Double(lat) / 5 ? "zh" : "en"
    }
    static let rxCite = RX("(?:19|20)[0-9]{2}[a-z]?\(WB)|\(WB)et al\(WB)|\(WB)ibid\(WB)|op\\.\(W)*cit|^\(W)*[0-9\(wsIn),，;；–\\-]+\(W)*\\z|^\(W)*(?:註|注|見|见|參見|参见|同上|cf\\.|see\(W))", i: true)
    static let rxParens = RX("（[^（）<]*）|\\([^()<]*\\)|［[^［］<]*］|\\[[^\\[\\]<]*\\]|【[^【】<]*】")
    static let rxUrls = RX("(?:https?://|www\\.)[^\(wsIn)<）)」』>]+|\(WB)(?:doi:\(W)*)?10\\.[0-9]{4,9}/[^\(wsIn)<）)」』>]+", i: true)
    static let labelWords = "中文|英文|譯文|译文|原文|中譯|中译|英譯|英译|翻譯|翻译|Chinese|English|Translation"
    static let rxLabel = RX("^(\(labelWords))[：:]?\\z", i: true)
    static let rxRefs = RX("^(references?|bibliography|works cited|參考文獻|参考文献|引用文獻|引用文献|參考書目|参考书目)(?=\\z|\(W)|[：:｜(（])", i: true)
    static let rxMeta = RX("^(?:\\**)(?:中英(?:文)?(?:對照|对照)(?:閱讀|阅读)版|本次(?:修訂|修订)|(?:來源|来源)[：:]|(?:閱讀|阅读)注意|(?:數值|数值)表格原文|原文 ?PDF|(?:關鍵詞|关键词)[：:]|Keywords?[：:]|DOI[：:]|https?://\(NW)+\\z|Copyright|©|Received\(WB)|Accepted\(WB)|Available online|Corresponding author|(?:通訊|通讯)作者|E-?mail|(?:電子郵件|电子邮件)|\\*?\(W)*Corresponding|Citation[：:]|引用格式|(?:譯者|译者|翻譯|翻译)(?:說明|说明)|(?:版權|版权)|All rights reserved)", i: true)
    static let rxSpacedCaps = RX("^(?:[A-Z]\(W)){4,}[A-Z]")
    static let rxAffil = RX("^[a-z]\(W).*(?:University|College|Institute|Department|School|大學|大学|學院|学院|研究所|系)")
    static let rxID = RX("\(WB)iD\(WB)|∗"), rxName = RX("[A-Z][a-z]+\(W)[A-Z][a-z]+")
    static func isMeta(_ t0: String) -> Bool {
        let t = trim(t0)
        return rxMeta.test(t) || rxSpacedCaps.test(t) || rxAffil.test(t) || (len(t) < 160 && rxID.test(t) && rxName.test(t))
    }
    static let numPat = "[0-9０-９]+(?:[.．][0-9０-９]+)*|[一二三四五六七八九十]+"
    static let rxCaption = RX("^(?:\\*\\*|__|\\*|_)?\(W)*(表|圖|图|Table|Figure|Fig\\.?)\(W)*(\(numPat))(?:\\*\\*|__|\\*|_)?(?=\\z|[\(wsIn).:：。．,，、;；\\-–—|｜)）])", i: true)
    static let rxAlt = RX("^(表|圖|图|Table|Figure|Fig\\.?)\(W)*(\(numPat))", i: true)
    static let rxImgLine = RX("^!\\[([^\\]]*)\\]\\(([^)\(wsIn)]+)[^)]*\\)\(W)*\\z")
    static let rxEquationAlt = RX("^(?:equation|formula|公式|方程式)\(W)*(?:[（(]\(W)*)?(?:[0-9０-９]+(?:[.．][0-9０-９]+)*[a-z]?)?(?:\(W)*[)）])?\\z", i: true)
    static func isEquationAlt(_ alt: String) -> Bool { rxEquationAlt.test(trim(alt)) }

    // ---------- 文末附属信息 ----------
    static let rxSecPrefix = RX("^\(W)*(?:第\(W)*[一二三四五六七八九十百0-9]+\(W)*[章節节部篇]\(W)*|[（(]?[一二三四五六七八九十]+[)）、.．]\(W)*|[IVXLC]+[.．]\(W)+|[A-Z][.．]\(W)+|[0-9]+(?:[.．][0-9]+)*[.．)、]?\(W)+|[0-9]+(?:[.．][0-9]+)+[.．]?|§\(W)*[0-9]+(?:\\.[0-9]+)*\(W)*)")
    static let apxItem = "(?:[A-Z]|[0-9]{1,2}|[A-Z][0-9]{1,2})"
    static let rxApxPrefix = RX("^\(W)*(?:Appendix|Appendices|APPENDIX|APPENDICES|appendix|附錄|附录)\(W)*(?:\(apxItem)(?:\(W)*(?:to|and|&|至|到|及|與|与|和|、|,|，|-|–|—)\(W)*\(apxItem))*(?=[\(wsIn).:：。．、]|\\z))?\(W)*[.:：。．、\\-–—]?\(W)*")
    static let backTail = "(?:\(W)+(?:statement|statements|information|declaration|section|ids?))?\(W)*[.:：。]?\\z"
    static let backTailZh = "(?:聲明|声明|說明|说明)?\(W)*[：:。]?\\z"
    static let backRules: [(RX, String)] = [
        (RX("^(?:acknowledge?ments?)" + backTail, i: true), "致謝"),
        (RX("^(?:funding(?: sources?)?|financial support)" + backTail, i: true), "資助"),
        (RX("^(?:author biograph(?:y|ies)|about the authors?|biographical notes?|notes on contributors)" + backTail, i: true), "作者簡介"),
        (RX("^(?:orcid)" + backTail, i: true), "ORCID"),
        (RX("^(?:data availability)" + backTail, i: true), "資料可得性"),
        (RX("^(?:supplementa(?:ry|l) (?:data|materials?|information))" + backTail, i: true), "補充資料"),
        (RX("^(?:declarations? of (?:competing |conflicting )?interests?|(?:competing|conflicting) interests?|conflicts? of interests?)" + backTail, i: true), "利益衝突聲明"),
        (RX("^(?:credit authorship contribution|author contributions?)" + backTail, i: true), "作者貢獻聲明"),
        (RX("^(?:author'?s?'? notes?)" + backTail, i: true), "作者註"),
        (RX("^(?:致謝|致谢|誌謝|志谢|謝辭|谢辞|謝誌|鳴謝|鸣谢)" + backTailZh), "致謝"),
        (RX("^(?:資助|资助|經費來源|经费来源|研究經費|研究经费)" + backTailZh), "資助"),
        (RX("^(?:作者簡介|作者简介|作者傳記|作者传记)" + backTailZh), "作者簡介"),
        (RX("^(?:ORCID\(W)*識別碼|ORCID\(W)*识别码)" + backTailZh, i: true), "ORCID"),
        (RX("^(?:資料可得性|数据可得性|數據可得性|資料可用性|数据可用性)" + backTailZh), "資料可得性"),
        (RX("^(?:補充資料|补充资料|補充材料|补充材料)" + backTailZh), "補充資料"),
        (RX("^(?:利益衝突|利益冲突)" + backTailZh), "利益衝突聲明"),
        (RX("^(?:(?:CRediT\(W)*)?作者貢獻|(?:CRediT\(W)*)?作者贡献)" + backTailZh, i: true), "作者貢獻聲明"),
        (RX("^(?:作者註|作者注)" + backTailZh), "作者註"),
    ]
    static func stripHeadingPrefix(_ t: String) -> String {
        var s = trim(t), prev: String
        repeat {
            prev = s
            s = trim(rxApxPrefix.replaceFirst(rxSecPrefix.replaceFirst(s) { _ in "" }) { _ in "" })
        } while !s.isEmpty && s != prev
        return s
    }
    struct Why: Equatable { let kind: String, reason: String }
    static func backMatterOf(_ text: String) -> Why? {
        for half in text.components(separatedBy: "｜") {
            let s = stripHeadingPrefix(half)
            if s.isEmpty { continue }
            if rxRefs.test(s) { return Why(kind: "refs", reason: "參考文獻") }
            for (re, reason) in backRules where re.test(s) { return Why(kind: "back", reason: reason) }
        }
        return nil
    }

    // ---------- 图说与图表提示句 ----------
    static func normNum(_ n: String) -> String {
        String(String.UnicodeScalarView(n.unicodeScalars.map { u in
            if u.value >= 0xFF10 && u.value <= 0xFF19 { return Unicode.Scalar(u.value - 0xFF10 + 48)! }
            return u == "．" ? "." : u
        }))
    }
    static let rxKindTable = RX("^(表|table)", i: true)
    static func kindOf(_ w: String) -> String { rxKindTable.test(w) ? "table" : "figure" }
    struct Caption { let kind: String, num: String, lang: String, body: String, raw: String }
    static let rxStartsLatin = RX("^[A-Za-z]"), rxWsLower = RX("^\(W)+[a-z]")
    static let rxCapLead = RX("^(?:\\*\\*|__|\\*|_)?\(W)*[.:：。．,，、;；\\-–—|｜]?\(W)*(?:\\*\\*|__)?\(W)*")
    static func parseCaption(_ text: String) -> Caption? {
        let t = trim(text)
        guard let m = rxCaption.first(t) else { return nil }
        let ns = t as NSString
        let rest = ns.substring(from: m.range.length)
        let m1 = ns.substring(with: m.range(at: 1)), m2 = ns.substring(with: m.range(at: 2))
        if rxStartsLatin.test(m1) && rxWsLower.test(rest) { return nil }
        let body = trim(rxCapLead.replaceFirst(rest) { _ in "" })
        return Caption(kind: kindOf(m1), num: normNum(m2), lang: langOf(t), body: body, raw: t)
    }
    static func parseAlt(_ alt: String) -> (kind: String, num: String)? {
        let t = trim(alt)
        guard let m = rxAlt.first(t) else { return nil }
        let ns = t as NSString
        return (kindOf(ns.substring(with: m.range(at: 1))), normNum(ns.substring(with: m.range(at: 2))))
    }
    static let rxEndZh = RX("[。！？…]\\z"), rxEndEn = RX("[.!?…]\\z")
    static func endZh(_ s0: String) -> String { let s = trim(s0); return rxEndZh.test(s) ? s : s + "。" }
    static func endEn(_ s0: String) -> String { let s = trim(s0); return rxEndEn.test(s) ? s : s + "." }
    static func figureHint(kind: String, num: String?, zhCap: Caption?, enCap: Caption?, lang: String, table: Bool = false) -> String {
        let n = num ?? ""
        let zhLabel = !n.isEmpty ? (kind == "table" ? "表" : "圖") + " " + n : "圖"
        let enLabel = !n.isEmpty ? (kind == "table" ? "Table" : "Figure") + " " + n : "Figure"
        let tabEn = !n.isEmpty ? "Table " + n : "Table"
        let enBody = enCap.map { $0.body } ?? ""
        if lang == "en" {
            if table { return !enBody.isEmpty ? tabEn + ": " + endEn(enBody) : "Table." }
            return !enBody.isEmpty ? enLabel + ": " + endEn(enBody) : enLabel + "."
        }
        if table {
            if let z = zhCap { return "此處有表格：" + endZh(!z.body.isEmpty ? (!n.isEmpty ? "表 " + n + " " : "") + z.body : z.raw) }
            if !enBody.isEmpty && lang == "all" { return tabEn + ": " + endEn(enBody) }
            return "此處有表格。"
        }
        if let z = zhCap, !z.body.isEmpty { return "此處有" + zhLabel + "：" + endZh(z.body) }
        if !enBody.isEmpty && lang == "all" { return enLabel + ": " + endEn(enBody) }
        return "此處有" + zhLabel + "。"
    }

    // ---------- 文字表格 ----------
    static let rxStat = RX("(?<![A-Za-z0-9])[(\\[（]?[–\\-−+]?(?:[0-9]+(?:[.,][0-9]+)*|\\.[0-9]+)%?[*∗]*[#†‡]?[)\\]）]?")
    static let rxDigit = RX("[0-9]"), rxStatTok = RX("\\.[0-9]|[*∗#†‡%]|^[(\\[（]|[)\\]）]\\z")
    static let rxZhEnd = RX("[。！？]\\z"), rxWords = RX("[A-Za-z]+(?:[-'’][A-Za-z]+)*")
    static func isDataRow(_ text: String, loose: Bool = false) -> Bool {
        let t = trim(text)
        if rxZhEnd.test(t) { return false }
        let toks = rxStat.strings(t).filter { rxDigit.test($0) }
        let rest = rxStat.replace(t) { _ in " " }
        if loose {
            let words = Double(rxCJK.count(rest)) / 2 + Double(rxWords.count(rest))
            return toks.count >= 2 && words <= Double(toks.count) * 2.5
        }
        if toks.filter({ rxStatTok.test($0) }).count < 3 { return false }
        let w = Double(rxCJK.count(rest)) + Double(rxLat.count(rest)) / 2.4
        return w <= Double(max(10, toks.count * 2))
    }
    static let rxTableNote = RX("^(?:[*＊]+\(W)*)?p\(W)*[<＜≤]|^(?:notes?|sources?|註|注|資料來源|资料来源|來源|来源|說明|说明)\(W)*[.．:：]", i: true)
    static let rxLabelBad = RX("[。！？!?；;]"), rxLabelDot = RX("[.．](?:\(W)|\\z)")
    static func isLabelCell(_ t0: String) -> Bool {
        let t = trim(t0)
        let n = len(rxWS.replace(t) { _ in "" })
        return n > 0 && n <= 48 && !rxLabelBad.test(t) && !rxLabelDot.test(t)
    }
    static let rxPseudoH = RX("^\\*\\*([^*]{1,80})\\*\\*[：:]?\\z")
    static func isTableCell(_ t0: String) -> Bool {
        let t = trim(t0)
        return isDataRow(t, loose: true) || rxTableNote.test(t) || (isLabelCell(t) && !rxPseudoH.test(t))
    }

    static let whyMeta = Why(kind: "meta", reason: "文首資訊"), whyCaption = Why(kind: "caption", reason: "已在提示句唸過")
    static let whyCaptionSkip = Why(kind: "caption", reason: "圖表（完全略過）"), whyTable = Why(kind: "table", reason: "表格內容")
    static let whyEmpty = Why(kind: "empty", reason: "沒有可讀文字"), whyLabel = Why(kind: "label", reason: "標籤")
    static let whyEn = Why(kind: "lang", reason: "這篇只讀英文"), whyZh = Why(kind: "lang", reason: "這篇只讀中文")
    static let whyEmpirical = Why(kind: "empirical", reason: "實證部分（跳過實證）")
    static let blockKinds: Set<String> = ["refs", "back", "meta", "caption"]

    // ---------- 朗读规则 ----------
    struct Rules {
        var skipMode = "cite", skipUrls = true, figMode = "note", skipMeta = true, skipRefs = true
        var figNote: Bool { figMode != "skip" }
        var readTables: Bool { figMode == "read" }
    }

    // ---------- 分句（SPLIT）----------
    static let closersA: Set<UInt16> = Set("」』”’）)".utf16), termA: Set<UInt16> = Set("。！？".utf16)
    static let closersB: Set<UInt16> = Set("”’\")]".utf16), termB: Set<UInt16> = Set(".!?".utf16)
    static let abbrevs: [[UInt16]] = ["et al", "e.g", "i.e", "vs", "cf", "Fig", "No", "Dr", "Mr", "Mrs", "Ms", "Prof", "Ed", "Eds", "pp", "p", "Vol", "ch", "St"].map { Array(($0 + ".").utf16) }
    static func isWord(_ c: UInt16) -> Bool { (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 }
    static func splitSentences(_ t: String) -> [String] {
        let u = Array(t.utf16), n = u.count
        var cuts: [Int] = []
        if n > 1 {
            for p in 1..<n {
                if (u[p] & 0xFC00) == 0xDC00 && (u[p - 1] & 0xFC00) == 0xD800 { continue }     // 不在代理对中间切
                var j = p
                while j > 0, closersA.contains(u[j - 1]) { j -= 1 }
                if j > 0, termA.contains(u[j - 1]), !closersA.contains(u[p]) { cuts.append(p); continue }
                j = p
                while j > 0, closersB.contains(u[j - 1]) { j -= 1 }
                guard j > 0, termB.contains(u[j - 1]), wsSet.contains(u[p]) else { continue }
                var blocked = false
                for a in abbrevs where p >= a.count {
                    if Array(u[(p - a.count)..<p]) == a, p - a.count == 0 || !isWord(u[p - a.count - 1]) { blocked = true; break }
                }
                if !blocked, p >= 2, u[p - 1] == 46, u[p - 2] >= 65, u[p - 2] <= 90, p - 2 == 0 || !isWord(u[p - 3]) { blocked = true }
                if !blocked { cuts.append(p) }
            }
        }
        var out: [String] = [], at = 0
        for c in cuts + [n] {
            let piece = trim(String(utf16CodeUnits: Array(u[at..<c]), count: c - at))
            if !piece.isEmpty { out.append(piece) }
            at = c
        }
        return out
    }

    // ---------- 节点树（代替 DOM）----------
    final class Node {
        let tag: String                 // 文字节点为 ""
        var text = ""
        var classes: [String] = []
        var classAttr = ""
        var dataB: Int?
        var children: [Node] = []
        weak var parent: Node?
        init(tag: String) { self.tag = tag }
        func has(_ c: String) -> Bool { classes.contains(c) }
        var textContent: String {
            if tag.isEmpty { return text }
            var s = ""
            for c in children { s += c.textContent }
            return s
        }
        // 去掉带某些类名的后代之后的文字（readText、fullText 用）
        func text(without drop: [String]) -> String {
            if tag.isEmpty { return text }
            var s = ""
            for c in children where c.tag.isEmpty || !drop.contains(where: { c.has($0) }) { s += c.text(without: drop) }
            return s
        }
        func closest(_ ok: (Node) -> Bool) -> Node? {
            var n: Node? = self
            while let x = n { if ok(x) { return x }; n = x.parent }
            return nil
        }
        func walk(_ f: (Node) -> Void) { for c in children where !c.tag.isEmpty { f(c); c.walk(f) } }
    }
    static let blockTags: Set<String> = ["h1", "h2", "h3", "h4", "h5", "h6", "p", "li", "blockquote", "td", "th"]
    static let voidTags: Set<String> = ["img", "hr", "br"]
    static func isHeading(_ tag: String) -> Bool { tag.count == 2 && tag.hasPrefix("h") && "123456".contains(tag.last!) }
    static func decode(_ s: String) -> String {
        guard s.contains("&") || s.contains("\u{0}") else { return s }
        return s.replacingOccurrences(of: "\u{0}", with: "").replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&amp;", with: "&")
    }
    // 只认这里渲染出来的那一小部分 HTML
    static func parseHTML(_ html: String) -> Node {
        let root = Node(tag: "div")
        var stack = [root]
        let u = Array(html.utf16), n = u.count
        var i = 0, textStart = 0
        func flush(_ end: Int) {
            guard end > textStart else { return }
            let t = Node(tag: "")
            t.text = decode(String(utf16CodeUnits: Array(u[textStart..<end]), count: end - textStart))
            if !t.text.isEmpty { t.parent = stack.last; stack.last!.children.append(t) }
        }
        func isAlpha(_ c: UInt16) -> Bool { (c >= 65 && c <= 90) || (c >= 97 && c <= 122) }
        while i < n {
            guard u[i] == 60, i + 1 < n, isAlpha(u[i + 1]) || (u[i + 1] == 47 && i + 2 < n && isAlpha(u[i + 2])) else { i += 1; continue }
            flush(i)
            let closing = u[i + 1] == 47
            var j = i + (closing ? 2 : 1)
            let nameStart = j
            while j < n, isAlpha(u[j]) || (u[j] >= 48 && u[j] <= 57) { j += 1 }
            let name = String(utf16CodeUnits: Array(u[nameStart..<j]), count: j - nameStart).lowercased()
            var attrs: [String: String] = [:]
            // 属性：名称、可有可无的 ="…"；引号里的 > 不结束标签
            while j < n, u[j] != 62 {
                while j < n, wsSet.contains(u[j]) || u[j] == 47 { j += 1 }
                if j >= n || u[j] == 62 { break }
                let a0 = j
                while j < n, u[j] != 61, u[j] != 62, !wsSet.contains(u[j]) { j += 1 }
                let an = String(utf16CodeUnits: Array(u[a0..<j]), count: j - a0).lowercased()
                var av = ""
                if j < n, u[j] == 61 {
                    j += 1
                    if j < n, u[j] == 34 || u[j] == 39 {
                        let q = u[j]; j += 1
                        let v0 = j
                        while j < n, u[j] != q { j += 1 }
                        av = String(utf16CodeUnits: Array(u[v0..<min(j, n)]), count: min(j, n) - v0)
                        if j < n { j += 1 }
                    } else {
                        let v0 = j
                        while j < n, u[j] != 62, !wsSet.contains(u[j]) { j += 1 }
                        av = String(utf16CodeUnits: Array(u[v0..<j]), count: j - v0)
                    }
                }
                if !an.isEmpty, attrs[an] == nil { attrs[an] = decode(av) }
            }
            if j < n { j += 1 }
            if closing {
                if let k = stack.lastIndex(where: { $0.tag == name }), k > 0 { stack.removeSubrange(k...) }
            } else {
                let el = Node(tag: name)
                if let c = attrs["class"] { el.classAttr = c; el.classes = c.split(whereSeparator: { " \t\n\u{0C}\r".contains($0) }).map(String.init) }
                if let b = attrs["data-b"], let v = Int(b) { el.dataB = v }
                if name == "p", let k = stack.lastIndex(where: { $0.tag == "p" }), k > 0,
                   !stack[k...].contains(where: { ["td", "th", "li", "blockquote", "table"].contains($0.tag) && $0 !== stack[k] }) { stack.removeSubrange(k...) }
                el.parent = stack.last; stack.last!.children.append(el)
                if !voidTags.contains(name) { stack.append(el) }
            }
            i = j; textStart = j
        }
        flush(n)
        return root
    }

    // ---------- Markdown 切块 ----------
    final class Token {
        var t = ""                      // para、code、h、hr、fn、quote、list、table
        var lines: [String] = [], text = "", level = 0, id = "", ordered = false
        var items: [String] = [], rows: [String] = [], children: [Token] = []
        var b: Int?, bs: [Int] = []
        var hint: (text: String, label: String)?
        var captionOf: Int??            // .some(nil) 表示有 caption 但 of 为空
        var hasCaption = false
        var tableBody = false, equation = false
    }
    final class Flat {
        let kind: String, tk: Token
        var text = ""
        var img: (alt: String, src: String)?
        var cap: Caption??
        init(kind: String, tk: Token) { self.kind = kind; self.tk = tk }
    }
    static let rxFrontMatter = RX("^---\\r?\\n[\\s\\S]*?\\r?\\n---\\r?\\n"), rxComment = RX("<!--[\\s\\S]*?-->")
    static let rxFence = RX("^\(W)*(```|~~~)"), rxH = RX("^(#{1,6})\(W)+(.*?)\(W)*#*\(W)*\\z")
    static let rxHr = RX("^\(W)*([-*_])(\(W)*\\1){2,}\(W)*\\z"), rxFn = RX("^\\[\\^([^\\]]+)\\]:\(W)*(.*)\\z")
    static let rxQuote = RX("^\(W)*>"), rxQuoteStrip = RX("^\(W)*>\(W)?")
    static let rxLI = RX("^\(W)*([-*+]|[0-9]+[.)])\(W)+(.*)\\z"), rxCont = RX("^\(W){2,}\(NW)")
    static let rxTableLine = RX("^\(W)*\\|"), rxBlank = RX("^\(W)*\\z")
    static func tokenize(_ md0: String, top: Bool = true) -> [Token] {
        var md = md0
        if top {
            if md.unicodeScalars.first == "\u{FEFF}" { md = String(String.UnicodeScalarView(md.unicodeScalars.dropFirst())) }
            md = rxFrontMatter.replaceFirst(md) { _ in "" }
            md = rxComment.replace(md) { _ in "" }
        }
        // 按 \n 切（Swift 的字符把 \r\n 当成一个，所以在码元上切）
        let u = Array(md.utf16).filter { $0 != 13 }
        var lines: [String] = [], s = 0
        for (k, c) in u.enumerated() where c == 10 { lines.append(String(utf16CodeUnits: Array(u[s..<k]), count: k - s)); s = k + 1 }
        lines.append(String(utf16CodeUnits: Array(u[s...]), count: u.count - s))
        var out: [Token] = [], para: [String] = [], i = 0
        func flush() { if para.isEmpty { return }; let t = Token(); t.t = "para"; t.lines = para; out.append(t); para = [] }
        while i < lines.count {
            let L = lines[i]
            if rxFence.test(L) {
                flush()
                let fence = String(utf16CodeUnits: Array(trim(L).utf16.prefix(3)), count: min(3, len(trim(L))))
                var buf: [String] = [], j = i + 1
                while j < lines.count, !trim(lines[j]).hasPrefix(fence) { buf.append(lines[j]); j += 1 }
                let t = Token(); t.t = "code"; t.text = buf.joined(separator: "\n"); out.append(t); i = j + 1; continue
            }
            if let h = rxH.first(L) {
                flush(); let t = Token(); t.t = "h"; t.level = h.range(at: 1).length; t.text = (L as NSString).substring(with: h.range(at: 2)); out.append(t); i += 1; continue
            }
            if rxHr.test(L) { flush(); let t = Token(); t.t = "hr"; out.append(t); i += 1; continue }
            if let fn = rxFn.first(L) {
                flush(); let t = Token(); t.t = "fn"; t.id = (L as NSString).substring(with: fn.range(at: 1)); t.text = (L as NSString).substring(with: fn.range(at: 2)); out.append(t); i += 1; continue
            }
            if rxQuote.test(L) {
                flush(); var buf: [String] = []
                while i < lines.count, rxQuote.test(lines[i]) { buf.append(rxQuoteStrip.replaceFirst(lines[i]) { _ in "" }); i += 1 }
                let t = Token(); t.t = "quote"; t.children = tokenize(buf.joined(separator: "\n"), top: false); out.append(t); continue
            }
            if let li = rxLI.first(L) {
                flush()
                let t = Token(); t.t = "list"; t.ordered = rxDigit.test((L as NSString).substring(with: li.range(at: 1)))
                while i < lines.count {
                    if let m = rxLI.first(lines[i]) { t.items.append((lines[i] as NSString).substring(with: m.range(at: 2))); i += 1 }
                    else if rxCont.test(lines[i]) && !t.items.isEmpty { t.items[t.items.count - 1] += " " + trim(lines[i]); i += 1 }
                    else { break }
                }
                out.append(t); continue
            }
            if rxTableLine.test(L) {
                flush(); let t = Token(); t.t = "table"
                while i < lines.count, rxTableLine.test(lines[i]) { t.rows.append(trim(lines[i])); i += 1 }
                out.append(t); continue
            }
            if rxBlank.test(L) { flush(); i += 1; continue }
            para.append(trim(L)); i += 1
        }
        flush()
        return out
    }
    static func assignB(_ tokens: [Token], _ flat: inout [Flat]) {
        for tk in tokens {
            if tk.t == "hr" { continue }
            if tk.t == "quote" { assignB(tk.children, &flat); continue }
            if tk.t == "list" {
                tk.bs = tk.items.map { text in let e = Flat(kind: "li", tk: tk); e.text = text; flat.append(e); return flat.count - 1 }
                continue
            }
            tk.b = flat.count
            let e = Flat(kind: tk.t, tk: tk)
            if tk.t == "para" {
                e.text = tk.lines.joined(separator: " ")
                if tk.lines.count == 1, let m = rxImgLine.first(e.text) {
                    e.img = (trim((e.text as NSString).substring(with: m.range(at: 1))), (e.text as NSString).substring(with: m.range(at: 2)))
                }
            } else if tk.t == "table" { e.text = tk.rows.joined(separator: "\n") }
            else { e.text = tk.text }
            flat.append(e)
        }
    }
    static func capOf(_ e: Flat) -> Caption? {
        if e.cap == nil { e.cap = .some(parseCaption(e.text)) }
        return e.cap!
    }
    static func planFigures(_ flat: [Flat], lang: String) {
        func cap(_ j: Int) -> Caption? {
            guard j >= 0, j < flat.count else { return nil }
            let e = flat[j]
            if e.kind != "para" || e.img != nil || e.tk.hasCaption { return nil }
            return capOf(e)
        }
        func near(_ i: Int) -> [(j: Int, d: Int)] {
            var out: [(j: Int, d: Int)] = []
            for dir in [-1, 1] {
                for d in 1...2 {
                    let j = i + dir * d
                    guard j >= 0, j < flat.count, flat[j].kind != "h" else { break }
                    out.append((j, d))
                }
            }
            return out.enumerated().sorted { ($0.element.d, $0.element.j, $0.offset) < ($1.element.d, $1.element.j, $1.offset) }.map { $0.element }
        }
        for (i, e) in flat.enumerated() {
            var kind = "", num: String? = nil, table = false
            if e.kind == "para", let img = e.img {
                if isEquationAlt(img.alt) { e.tk.equation = true; continue }
                guard let a = parseAlt(img.alt) else { e.tk.hint = (figureHint(kind: "figure", num: nil, zhCap: nil, enCap: nil, lang: lang), "圖"); continue }
                kind = a.kind; num = a.num
            } else if e.kind == "table" { kind = "table"; table = true; num = nil }
            else { continue }
            let cands = near(i).compactMap { x -> (j: Int, cap: Caption)? in
                guard let c = cap(x.j), c.kind == kind else { return nil }
                return (x.j, c)
            }
            if table, let c = cands.first { num = c.cap.num }
            let caps = cands.filter { $0.cap.num == num }
            for x in caps { flat[x.j].tk.hasCaption = true; flat[x.j].tk.captionOf = .some(e.tk.b) }
            let zhCap = caps.first { $0.cap.lang == "zh" }?.cap, enCap = caps.first { $0.cap.lang == "en" }?.cap
            let label = table ? "表格" : (kind == "table" ? "表" : "圖") + " " + (num ?? "null")
            e.tk.hint = (figureHint(kind: kind, num: table ? ((num ?? "").isEmpty ? nil : num) : num, zhCap: zhCap, enCap: enCap, lang: lang, table: table), label)
        }
    }
    static func planTextTables(_ flat: [Flat], lang: String) {
        func para(_ j: Int) -> Bool { j >= 0 && j < flat.count && flat[j].kind == "para" && flat[j].img == nil }
        var i = 0
        while i < flat.count {
            defer { i += 1 }
            let e = flat[i]
            if !para(i) || e.tk.tableBody { continue }
            guard let cap = capOf(e) else { if isDataRow(e.text) { e.tk.tableBody = true }; continue }
            var caps = [i], j = i + 1
            while para(j) { if let c = capOf(flat[j]), c.kind == cap.kind, c.num == cap.num { caps.append(j); j += 1 } else { break } }
            var body: [Int] = []
            while j < flat.count, para(j), capOf(flat[j]) == nil, isTableCell(flat[j].text) { body.append(j); j += 1 }
            if body.count < 2 { continue }
            for k in body { flat[k].tk.tableBody = true }
            let fresh = caps.filter { !flat[$0].tk.hasCaption }
            if !fresh.isEmpty {
                let cs = fresh.compactMap { capOf(flat[$0]) }
                let zhCap = cs.first { $0.lang == "zh" }, enCap = cs.first { $0.lang == "en" }
                let table = cap.kind == "table"
                flat[fresh[0]].tk.hint = (figureHint(kind: cap.kind, num: cap.num, zhCap: zhCap, enCap: enCap, lang: lang, table: table), (table ? "表 " : "圖 ") + cap.num)
                for k in fresh { flat[k].tk.hasCaption = true; flat[k].tk.captionOf = .some(flat[fresh[0]].tk.b) }
            }
            i = j - 1
        }
    }

    // ---------- 渲染成 HTML ----------
    static func esc(_ s: String) -> String { s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;") }
    static func escAttr(_ s: String) -> String { esc(s).replacingOccurrences(of: "\"", with: "&quot;") }
    static func A(_ name: String, _ v: String) -> String { " data-" + name + "=\"" + escAttr(v) + "\"" }
    static func B(_ b: Int?) -> String { b.map { " data-b=\"\($0)\"" } ?? "" }
    static let rxTag = RX("<[^>]+>")
    static let rxInImg = RX("!\\[([^\\]]*)\\]\\(([^)\(wsIn)]+)[^)]*\\)"), rxHttp = RX("^https?://", i: true)
    static let rxInCode = RX("`([^`]+)`"), rxInStrong = RX("\\*\\*([^*]+)\\*\\*"), rxInStrong2 = RX("__([^_]+)__")
    static let rxInEm = RX("(^|[^*A-Za-z0-9_])\\*([^*\\n]+)\\*(?![A-Za-z0-9_])"), rxInEm2 = RX("(^|[^_A-Za-z0-9_])_([^_\\n]+)_(?![A-Za-z0-9_])")
    static let rxInDel = RX("~~([^~]+)~~")
    static let rxInLbl = RX("^(<strong>(?:\(labelWords))[：:]?</strong>)\(W)*[：:]?\(W)*", i: true)
    static let rxInFn = RX("\\[\\^([^\\]]+)\\]"), rxInLink = RX("\\[([^\\]]+)\\]\\(([^)\(wsIn)]+)[^)]*\\)")
    static let rxSentEnd = RX("[。！？」』”）]\\z")
    static let rxCellLead = RX("^\\|"), rxCellTail = RX("\\|\(W)*\\z"), rxSepRow = RX("^\\|?\(W)*:?-{2,}")
    static let rxLab = RX("^\\**([^*]{1,12})\\**\\z")

    final class Renderer {
        let R: Rules, hasAsset: Bool, docId: String
        init(_ r: Rules, hasAsset: Bool, docId: String) { R = r; self.hasAsset = hasAsset; self.docId = docId }
        func skipWrap(_ html: String) -> String {
            let mode = R.skipMode, urls = R.skipUrls
            if mode == "none" && !urls { return html }
            func wrap(_ why: String, _ m: String) -> String { "<span class=\"skip\"" + A("skip", why) + ">" + m + "</span>" }
            func text(_ seg0: String) -> String {
                var seg = seg0
                if urls { seg = rxUrls.replace(seg) { wrap("網址", $0[0]!) } }
                if mode != "none" {
                    seg = rxParens.replace(seg) { g in
                        let m = g[0]!, ns = m as NSString
                        return (mode == "all" || rxCite.test(ns.substring(with: NSRange(location: 1, length: max(0, ns.length - 2))))) ? wrap("引用", m) : m
                    }
                }
                return seg
            }
            let ns = html as NSString
            var out = "", at = 0
            for m in rxTag.all(html) {
                out += text(ns.substring(with: NSRange(location: at, length: m.range.location - at)))
                out += ns.substring(with: m.range)
                at = m.range.location + m.range.length
            }
            return out + text(ns.substring(from: at))
        }
        func inline(_ s0: String) -> String {
            var s = esc(s0)
            s = rxInImg.replace(s) { g in
                let alt = g[1] ?? "", src = g[2] ?? ""
                if rxHttp.test(src) { return "<img src=\"" + src + "\" alt=\"" + alt + "\" loading=\"lazy\">" }
                if hasAsset { return "<img src=\"x\" alt=\"" + alt + "\" loading=\"lazy\">" }     // 地址不影响切分，不照原样拼
                return ""
            }
            s = rxInCode.replace(s) { "<code>" + ($0[1] ?? "") + "</code>" }
            s = rxInStrong.replace(s) { "<strong>" + ($0[1] ?? "") + "</strong>" }
            s = rxInStrong2.replace(s) { "<strong>" + ($0[1] ?? "") + "</strong>" }
            s = rxInEm.replace(s) { ($0[1] ?? "") + "<em>" + ($0[2] ?? "") + "</em>" }
            s = rxInEm2.replace(s) { ($0[1] ?? "") + "<em>" + ($0[2] ?? "") + "</em>" }
            s = rxInDel.replace(s) { "<del>" + ($0[1] ?? "") + "</del>" }
            s = rxInLbl.replaceFirst(s) { "<span class=\"lbl nr\">" + ($0[1] ?? "") + "</span>" }
            s = rxInFn.replace(s) { "<sup class=\"fn nr\">[" + ($0[1] ?? "") + "]</sup>" }
            s = rxInLink.replace(s) { "<a href=\"" + ($0[2] ?? "") + "\" target=\"_blank\" rel=\"noopener\">" + ($0[1] ?? "") + "</a>" }
            return skipWrap(s)
        }
        func sentencesHTML(_ text: String, heading: Bool = false) -> String {
            if heading && text.contains("｜") {
                return text.components(separatedBy: "｜").map { trim($0) }.filter { !$0.isEmpty }.map { "<span class=\"s\">" + inline($0) + "</span>" }.joined(separator: "<span class=\"sep\">｜</span>")
            }
            let parts = splitSentences(text)
            var out = ""
            for (i, p) in parts.enumerated() {
                if i > 0 { out += rxSentEnd.test(parts[i - 1]) ? "" : " " }
                out += "<span class=\"s\">" + inline(p) + "</span>"
            }
            return out
        }
        func table(_ rows: [String], _ b: Int?) -> String {
            func cells(_ r: String) -> [String] {
                let x = rxCellTail.replaceFirst(rxCellLead.replaceFirst(r) { _ in "" }) { _ in "" }
                return x.components(separatedBy: "|").map { trim($0) }
            }
            let body = rows.filter { !rxSepRow.test($0) }
            guard let head = body.first else { return "" }
            var h = "<table" + B(b) + "><thead><tr>" + cells(head).map { "<th>" + sentencesHTML($0) + "</th>" }.joined() + "</tr></thead><tbody>"
            for r in body.dropFirst() { h += "<tr>" + cells(r).map { "<td>" + sentencesHTML($0) + "</td>" }.joined() + "</tr>" }
            return h + "</tbody></table>"
        }
        func render(_ tokens: [Token]) -> String {
            var out: [String] = []
            for tk in tokens {
                switch tk.t {
                case "code": out.append("<pre class=\"nr\"" + B(tk.b) + "><code>" + esc(tk.text) + "</code></pre>")
                case "h": out.append("<h\(tk.level)" + B(tk.b) + ">" + sentencesHTML(tk.text, heading: true) + "</h\(tk.level)>")
                case "hr": out.append("<hr>")
                case "fn": out.append("<p class=\"footnote\"" + B(tk.b) + "><sup class=\"fn nr\">[" + esc(tk.id) + "]</sup> " + sentencesHTML(tk.text) + "</p>")
                case "quote": out.append("<blockquote>" + render(tk.children) + "</blockquote>")
                case "list":
                    out.append((tk.ordered ? "<ol>" : "<ul>") + tk.items.enumerated().map { "<li" + B(tk.bs[$0.offset]) + ">" + sentencesHTML($0.element) + "</li>" }.joined() + (tk.ordered ? "</ol>" : "</ul>"))
                case "table":
                    if R.figNote, let h = tk.hint { out.append("<p class=\"tbl-note\"" + B(tk.b) + A("fig", h.label) + ">" + sentencesHTML(h.text) + "</p>") }
                    out.append(table(tk.rows, tk.b))
                case "para": renderPara(tk, &out)
                default: break
                }
            }
            return out.joined(separator: "\n")
        }
        func renderPara(_ tk: Token, _ out: inout [String]) {
            let para = tk.lines, t = para.joined(separator: " "), b = tk.b
            if para.count == 1, let img = rxImgLine.first(t) {
                let src = (t as NSString).substring(with: img.range(at: 2))
                let shown = rxHttp.test(src) || hasAsset
                if R.figNote, let h = tk.hint { out.append("<p class=\"fig-note\"" + B(b) + A("fig", h.label) + ">" + sentencesHTML(h.text) + "</p>") }
                if shown { out.append("<p class=\"figure" + (tk.equation ? " equation" : "") + "\"" + B(b) + "><img src=\"x\" alt=\"\" loading=\"lazy\"></p>") }
                return
            }
            if tk.tableBody { out.append("<p class=\"tbl-body\"" + B(b) + A("skip", whyTable.reason) + A("skip-kind", "table") + ">" + sentencesHTML(t) + "</p>"); return }
            if let h = tk.hint, R.figNote { out.append("<p class=\"tbl-note\"" + B(b) + A("fig", h.label) + ">" + sentencesHTML(h.text) + "</p>") }
            if tk.hasCaption {
                let why = R.figNote ? whyCaption : whyCaptionSkip
                out.append("<p class=\"caption\"" + B(b) + A("skip", why.reason) + A("skip-kind", "caption") + ">" + sentencesHTML(t) + "</p>"); return
            }
            if R.skipMeta && isMeta(t) { out.append("<p class=\"meta-skip\"" + B(b) + A("skip", whyMeta.reason) + A("skip-kind", "meta") + ">" + sentencesHTML(t) + "</p>"); return }
            if para.count == 1, let lab = rxLab.first(t), rxLabel.test(trim((t as NSString).substring(with: lab.range(at: 1)))) {
                out.append("<p class=\"lbl-line nr\"" + B(b) + ">" + esc(trim((t as NSString).substring(with: lab.range(at: 1)))) + "</p>")
            } else if para.count == 1, let ph = rxPseudoH.first(t) {
                out.append("<h4 class=\"pseudo\"" + B(b) + ">" + sentencesHTML((t as NSString).substring(with: ph.range(at: 1)), heading: true) + "</h4>")
            } else { out.append("<p" + B(b) + ">" + sentencesHTML(t) + "</p>") }
        }
    }

    // ---------- 结果 ----------
    struct Sentence { let i: Int, text: String, raw: String, full: String, lang: String, block: Int, heading: String, b: Int?, hint: Bool }
    struct Group { var idx: [Int] = [], segs: [String] = [], text = "", lang: String? }
    struct Heading { let level: Int, text: String, idx: Int, refs: Bool, skip: String?, skipKind: String?, b: Int?, pseudo: Bool }
    struct Block { let tag: String, cls: String, text: String; var read = false; let b: Int?, lang: String; var skip: String?, skipKind: String?, structSkip = false, langs: [String] = [] }
    struct Result {
        var lang = "all", langRequested = "all", bilingual = false
        var stats = (zh: 0, en: 0, total: 0)
        var sentences: [Sentence] = [], groups: [Group] = [], headings: [Heading] = [], blocks: [Block] = []
        var pair: [Int: Int?] = [:], headLangs: [Int: Set<String>] = [:], skippedB: Set<Int> = [], enFirst = true
        var html = ""
        func pairOf(_ b: Int) -> Int? {
            if let s = headLangs[b] { return s.contains("zh") && s.contains("en") ? b : nil }
            guard let p = pair[b] ?? nil, !skippedB.contains(p) else { return nil }
            return p
        }
        // 朗读稿的各段（两个家族的字数上限相同，所以是同一份）
        func segments() -> [(text: String, i: [Int], s: [String], b: Int?)] {
            groups.map { g in (g.text, [g.idx.first ?? 0, g.idx.last ?? 0], g.segs, g.idx.first.flatMap { sentences[$0].b }) }
        }
    }
    static let rxReadPunct = RX("\(W)+([，。！？；：、）」』.,;:!?)\\]])"), rxReadable = RX("[A-Za-z㐀-鿿]")
    static func readText(_ el: Node, full: Bool = false) -> String {
        let t = collapse(el.text(without: full ? ["nr"] : ["nr", "skip"]))
        return trim(full ? t : rxReadPunct.replace(t) { $0[1] ?? "" })
    }
    static let rxG1 = RX("[。！？；：」』”）]\\z"), rxG2 = RX("[。！？；：…!?.]\\z"), rxG3 = RX("[A-Za-z0-9)\\]]\\z")

    static func run(_ md: String, rules R: Rules, lang: String, groupChars: Int, skipSections: [String], hasAsset: Bool, docId: String) -> Result {
        let skipSec = Set(skipSections.map { trim(collapse($0)) }.filter { !$0.isEmpty })
        let tokens = tokenize(md)
        var flat: [Flat] = []
        assignB(tokens, &flat)
        planFigures(flat, lang: lang)
        planTextTables(flat, lang: lang)
        let html = Renderer(R, hasAsset: hasAsset, docId: docId).render(tokens)
        let root = parseHTML(html)

        // collect
        var all: [Node] = []
        root.walk { if $0.has("s") { all.append($0) } }
        func blockOf(_ el: Node) -> Node { el.closest { blockTags.contains($0.tag) } ?? el }
        final class H { var el: Node, level: Int, text: String, idx = -1, refs: Bool, skip: Why?; init(_ e: Node, _ l: Int, _ t: String, _ r: Bool, _ s: Why?) { el = e; level = l; text = t; refs = r; skip = s } }
        var S: [Node] = [], heads: [H] = [], why: [ObjectIdentifier: Why] = [:], headingOf: [ObjectIdentifier: String] = [:]
        var heading = "", lastH: Node? = nil, inRefs = false, refLevel = 0, refWhy: Why? = nil, inSec = false, secLevel = 0
        for el in all {
            let block = blockOf(el)
            if isHeading(block.tag), block !== lastH {
                lastH = block
                let level = Int(String(block.tag.last!))!, text = trim(collapse(block.textContent))
                heading = text
                if inRefs && level <= refLevel { inRefs = false; refWhy = nil }
                if R.skipRefs, let w = backMatterOf(text) { inRefs = true; refLevel = level; refWhy = w }
                if inSec && level <= secLevel { inSec = false }
                if !inSec && !inRefs && skipSec.contains(text) { inSec = true; secLevel = level }
                heads.append(H(block, level, text, inRefs, inRefs ? refWhy : (inSec ? whyEmpirical : nil)))
            }
            headingOf[ObjectIdentifier(el)] = heading
            let txt = readText(el), l = langOf(el.textContent)
            var w: Why? = nil
            if inRefs { w = refWhy }
            else if inSec { w = whyEmpirical }
            else if el.closest({ $0.has("meta-skip") }) != nil { w = whyMeta }
            else if el.closest({ $0.has("caption") }) != nil { w = R.figNote ? whyCaption : whyCaptionSkip }
            else if el.closest({ $0.has("tbl-body") }) != nil { w = whyTable }
            else if !(R.readTables || el.closest({ $0.tag == "table" }) == nil) { w = whyTable }
            else if !rxReadable.test(txt) { w = whyEmpty }
            else if rxLabel.test(txt) { w = whyLabel }
            else if !(lang == "all" || l == "any" || l == lang) { w = lang == "en" ? whyEn : whyZh }
            if let w { why[ObjectIdentifier(el)] = w } else {
                if let h = heads.last, h.idx < 0 { h.idx = S.count }
                S.append(el)
            }
        }
        for h in heads where h.idx < 0 { h.idx = max(0, S.count - 1) }

        // buildGroups
        struct Sent { let i: Int, txt: String }
        final class Run { let block: Node, head: Bool; var lang: String; var sents: [Sent] = []; init(_ b: Node, _ h: Bool, _ l: String) { block = b; head = h; lang = l } }
        var runs: [Run] = [], cur: Run? = nil
        for (i, el) in S.enumerated() {
            let block = blockOf(el), txt = readText(el)
            var l = langOf(txt)
            if l == "any", let r = cur, r.block === block { l = r.lang }
            if cur == nil || cur!.block !== block || (cur!.lang != "any" && l != "any" && l != cur!.lang) {
                cur = Run(block, isHeading(block.tag), l); runs.append(cur!)
            } else if cur!.lang == "any" { cur!.lang = l }
            cur!.sents.append(Sent(i: i, txt: txt))
        }
        func runSize(_ s: [Sent]) -> Int { s.reduce(0) { $0 + len($1.txt) } + max(0, s.count - 1) }
        func splitEven(_ sents: [Sent], _ total: Int) -> [[Sent]] {
            var k = Int((Double(total) / Double(groupChars)).rounded(.up))
            while k <= sents.count {
                if k <= 1 { return [sents] }
                let target = Double(total) / Double(k)
                var parts: [[Sent]] = [], part: [Sent] = [], ln = 0
                for s in sents {
                    if !part.isEmpty && parts.count < k - 1 && Double(ln) + Double(len(s.txt)) / 2 > target { parts.append(part); part = []; ln = 0 }
                    part.append(s); ln += len(s.txt) + (part.count > 1 ? 1 : 0)
                }
                if !part.isEmpty { parts.append(part) }
                if parts.allSatisfy({ $0.count == 1 || runSize($0) <= groupChars }) { return parts }
                k += 1
            }
            return sents.map { [$0] }
        }
        var groups: [Group] = []
        func push(_ s: Sent) {
            var g = groups[groups.count - 1]
            if !g.text.isEmpty { g.text += rxG1.test(g.text) ? "" : " " }
            g.text += s.txt; g.segs.append(s.txt); g.idx.append(s.i)
            groups[groups.count - 1] = g
        }
        for r in runs {
            let ln = runSize(r.sents)
            if let g = groups.last {
                let langBreak = g.lang != nil && r.lang != "any" && r.lang != g.lang
                if !r.head && !langBreak && len(g.text) < 60 && len(g.text) + ln <= groupChars {
                    var g2 = g
                    if !g2.text.isEmpty && !rxG2.test(g2.text) { g2.text += rxG3.test(g2.text) ? "." : "。" }
                    if g2.lang == nil && r.lang != "any" { g2.lang = r.lang }
                    groups[groups.count - 1] = g2
                    r.sents.forEach(push)
                    continue
                }
            }
            for part in splitEven(r.sents, ln) { groups.append(Group(lang: r.lang == "any" ? nil : r.lang)); part.forEach(push) }
        }

        // 区块、句子、标题
        func bOf(_ el: Node) -> Int? { el.closest { $0.dataB != nil }?.dataB }
        var blockIndex: [ObjectIdentifier: Int] = [:], blocks: [Block] = []
        for el in all {
            let blk = blockOf(el)
            var k = blockIndex[ObjectIdentifier(blk)]
            if k == nil {
                k = blocks.count; blockIndex[ObjectIdentifier(blk)] = k
                let text = trim(collapse(blk.textContent))
                blocks.append(Block(tag: blk.tag, cls: blk.classAttr, text: text, b: bOf(blk), lang: langOf(text)))
            }
            let sl = langOf(el.textContent)
            if sl != "any", !blocks[k!].langs.contains(sl) { blocks[k!].langs.append(sl) }
            if let w = why[ObjectIdentifier(el)], blockKinds.contains(w.kind) || blk.has("tbl-body") {
                blocks[k!].structSkip = true
                if blocks[k!].skip == nil { blocks[k!].skip = w.reason; blocks[k!].skipKind = w.kind }
            }
        }
        var res = Result()
        res.lang = lang; res.html = html
        res.sentences = S.enumerated().map { i, el in
            let k = blockIndex[ObjectIdentifier(blockOf(el))]!
            blocks[k].read = true
            let raw = el.textContent
            return Sentence(i: i, text: readText(el), raw: raw, full: readText(el, full: true), lang: langOf(raw), block: k, heading: headingOf[ObjectIdentifier(el)] ?? "",
                            b: blocks[k].b, hint: el.closest { $0.has("fig-note") || $0.has("tbl-note") } != nil)
        }
        res.groups = groups
        res.headings = heads.map { Heading(level: $0.level, text: $0.text, idx: $0.idx, refs: $0.refs, skip: $0.skip?.reason, skipKind: $0.skip?.kind, b: bOf($0.el), pseudo: $0.el.has("pseudo")) }
        res.blocks = blocks

        // 中英对照判定
        let countCls = ["fig-note", "tbl-note", "tbl-body", "caption", "meta-skip", "figure", "lbl-line"]
        func clsHas(_ b: Block, _ list: [String]) -> Bool { let cs = b.cls.split(separator: " ").map(String.init); return list.contains { cs.contains($0) } }
        var zh = 0, en = 0
        for bk in blocks {
            if (bk.tag != "p" && bk.tag != "li") || clsHas(bk, countCls) || bk.structSkip { continue }
            if bk.lang == "zh" { zh += 1 } else if bk.lang == "en" { en += 1 }
        }
        let total = zh + en
        res.stats = (zh, en, total)
        res.bilingual = total >= 4 && Double(zh) / Double(total) >= 0.25 && Double(en) / Double(total) >= 0.25

        // 成对段落
        var seen = Set<Int>(), sections: [[Block]] = [[]]
        for bk in blocks {
            guard let b = bk.b else { continue }
            if isHeading(bk.tag) { sections.append([]); res.headLangs[b] = Set(bk.langs); continue }
            if (bk.tag != "p" && bk.tag != "li") || clsHas(bk, ["fig-note", "tbl-note", "tbl-body", "figure", "lbl-line"]) { continue }
            if seen.contains(b) || (bk.lang != "zh" && bk.lang != "en") { continue }
            seen.insert(b)
            sections[sections.count - 1].append(bk)
        }
        var enStart = 0, zhStart = 0
        for sec in sections where !sec.isEmpty { if sec[0].lang == "en" { enStart += 1 } else { zhStart += 1 } }
        let first = enStart >= zhStart ? "en" : "zh", second = first == "en" ? "zh" : "en"
        res.enFirst = first == "en"
        res.skippedB = Set(blocks.filter { $0.structSkip }.compactMap { $0.b })
        for sec in sections {
            var k = 0
            while k < sec.count {
                var X: [Block] = [], Y: [Block] = []
                let start = k
                while k < sec.count, sec[k].lang == first { X.append(sec[k]); k += 1 }
                while k < sec.count, sec[k].lang == second { Y.append(sec[k]); k += 1 }
                for (n, bk) in X.enumerated() { res.pair[bk.b!] = Y.isEmpty ? .some(nil) : Y[min(n, Y.count - 1)].b }
                for (n, bk) in Y.enumerated() { res.pair[bk.b!] = X.isEmpty ? .some(nil) : X[min(n, X.count - 1)].b }
                if k == start { k += 1 }
            }
        }
        return res
    }

    // parse(md, {rules, lang, skipSections})：非中英对照的文档一律按 all 朗读
    static func parse(_ md: String, rules: Rules = Rules(), lang: String = "all", skipSections: [String] = [], hasAsset: Bool = false, docId: String = "") -> Result {
        let requested = ["all", "zh", "en"].contains(lang) ? lang : "all"
        var res = run(md, rules: rules, lang: requested, groupChars: groupChars, skipSections: skipSections, hasAsset: hasAsset, docId: docId)
        if !res.bilingual && requested != "all" { res = run(md, rules: rules, lang: "all", groupChars: groupChars, skipSections: skipSections, hasAsset: hasAsset, docId: docId) }
        res.langRequested = requested
        return res
    }

    // mdBlocks(md)：原始区块清单（kind 与 DocsMD 的相同）
    static func mdBlocks(_ md: String) -> [(b: Int, kind: String, text: String, img: Bool)] {
        var flat: [Flat] = []
        assignB(tokenize(md), &flat)
        let kindName = ["para": "p", "fn": "footnote", "li": "li", "table": "table", "code": "code"]
        return flat.enumerated().map { b, e in (b, e.kind == "h" ? "h\(e.tk.level)" : (kindName[e.kind] ?? e.kind), e.text, e.img != nil) }
    }
}
