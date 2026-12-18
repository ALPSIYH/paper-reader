import Foundation

// 服务器这一侧对 Markdown 的粗解析（tts_server.py 的 md_blocks 那一组）：区块、标题、显示名称、中英对照初判、文件头、节的简称、
// 锚点哈希与骨架比对。照 Python 的写法逐条搬，按码位处理。
enum DocsMD {
    typealias R = DocsPy.Regex
    private static let S = DocsPy.S, W = DocsPy.W

    static let reHeading = R("^(#{1,6})[\(S)]+(.*?)[\(S)]*#*[\(S)]*$")
    static let reHR = R("^[\(S)]*([-*_])([\(S)]*\\1){2,}[\(S)]*$")
    static let reFootDef = R("^\\[\\^([^\\]]+)\\]:[\(S)]*(.*)$")
    static let reQuoteStrip = R("^[\(S)]*>[\(S)]?")
    static let reLI = R("^[\(S)]*([-*+]|\\d+[.)])[\(S)]+(.*)$")
    static let reLICont = R("^[\(S)]{2,}[^\(S)]")
    static let reComment = R("<!--[\\s\\S]*?-->")
    static let reImage = R("!\\[([^\\]]*)\\]\\([^)]*\\)")
    static let reImageFull = R("^(?:!\\[([^\\]]*)\\]\\([^)]*\\))\\z")
    static let reLink = R("\\[([^\\]]+)\\]\\([^)]*\\)")
    static let reFootRef = R("\\[\\^[^\\]]+\\]")
    static let reInlineMark = R("(\\*\\*|__|~~|`)")
    static let reEmph = R("(^|[^\(W)])[*_]([^*_]+)[*_](?![\(W)])")
    static let reSpaces = R("[\(S)]+")
    static let reCoreDir = R("^(\\d{1,3})_([A-Za-z][A-Za-z'\\-]*?)((?:19|20)\\d{2})(?=_|$)")
    static let reRefsHeading = R("^(references?|bibliography|works cited|參考文獻|参考文献|引用文獻|引用文献|參考書目|参考书目)(?=$|[\(S)]|[：:｜(（])", ignoreCase: true)
    static let reSecNum = R("^(?:§[\(S)]*)?((?:\\d+|[A-Z])(?:\\.\\d+)*)\\.?(?=[\(S)]|$)")
    static let reFrontKey = R("^[A-Za-z_][\(W)]*\\z")

    static func isCJK(_ u: Unicode.Scalar) -> Bool {
        let v = u.value
        return (v >= 0x3040 && v <= 0x30FF) || (v >= 0x3400 && v <= 0x9FFF) || (v >= 0xF900 && v <= 0xFAFF)
    }
    static func isLatin(_ u: Unicode.Scalar) -> Bool { (u.value >= 0x41 && u.value <= 0x5A) || (u.value >= 0x61 && u.value <= 0x7A) }
    static func hasCJK(_ s: String) -> Bool { s.unicodeScalars.contains(where: isCJK) }

    // ^---\n[\s\S]*?\n---\n 匹配到哪里（码位数）；没有文件头回 nil
    static func frontEnd(_ a: [Unicode.Scalar]) -> Int? {
        guard a.count >= 9, a[0] == "-", a[1] == "-", a[2] == "-", a[3] == "\n" else { return nil }
        var i = 4
        while i + 5 <= a.count {
            if a[i] == "\n", a[i + 1] == "-", a[i + 2] == "-", a[i + 3] == "-", a[i + 4] == "\n" { return i + 5 }
            i += 1
        }
        return nil
    }

    // md_blocks：[(kind, text)]；kind 是 p / h1…h6 / li / table / footnote / code
    static func blocks(_ md: String) -> [(String, String)] {
        var a = DocsPy.sc(DocsPy.normalizeText(md))
        if let e = frontEnd(a) { a.removeFirst(e) }
        var text = DocsPy.str(a)
        if text.unicodeScalars.contains("<") { text = reComment.sub(text, "") }
        var out: [(String, String)] = []
        blocks(DocsPy.split(text, "\n"), &out)
        return out
    }
    private static func firstNonSpace(_ L: String) -> Unicode.Scalar? { L.unicodeScalars.first { !DocsPy.isSpace($0) } }
    private static func isQuote(_ L: String) -> Bool { firstNonSpace(L) == ">" }
    private static func blocks(_ lines: [String], _ out: inout [(String, String)]) {
        var i = 0
        var para: [String] = []
        func flush(_ out: inout [(String, String)]) { if !para.isEmpty { out.append(("p", para.joined(separator: " "))); para.removeAll() } }
        while i < lines.count {
            let L = lines[i]
            let first = firstNonSpace(L)
            if first == "`" || first == "~" {
                let st = DocsPy.strip(L)
                if DocsPy.hasPrefix(st, "```") || DocsPy.hasPrefix(st, "~~~") {
                    flush(&out)
                    let fence = DocsPy.prefix(st, 3)
                    var buf: [String] = [], j = i + 1
                    while j < lines.count, !DocsPy.hasPrefix(DocsPy.strip(lines[j]), fence) { buf.append(lines[j]); j += 1 }
                    out.append(("code", buf.joined(separator: "\n"))); i = j + 1; continue
                }
            }
            if L.unicodeScalars.first == "#", let h = reHeading.match(L) {
                flush(&out); out.append(("h" + String(DocsPy.len(h[1] ?? "")), h[2] ?? "")); i += 1; continue
            }
            if first == "-" || first == "*" || first == "_", reHR.match(L) != nil { flush(&out); i += 1; continue }
            if L.unicodeScalars.first == "[", let fn = reFootDef.match(L) { flush(&out); out.append(("footnote", fn[2] ?? "")); i += 1; continue }
            if first == ">" {
                flush(&out)
                var buf: [String] = []
                while i < lines.count, isQuote(lines[i]) { buf.append(reQuoteStrip.sub(lines[i], "")); i += 1 }
                blocks(buf, &out); continue
            }
            if let f = first, f == "-" || f == "*" || f == "+" || f.properties.generalCategory == .decimalNumber, reLI.match(L) != nil {
                flush(&out)
                var items: [String] = []
                while i < lines.count {
                    if let m = reLI.match(lines[i]) { items.append(m[2] ?? ""); i += 1 }
                    else if !items.isEmpty, reLICont.match(lines[i]) != nil { items[items.count - 1] += " " + DocsPy.strip(lines[i]); i += 1 }
                    else { break }
                }
                for t in items { out.append(("li", t)) }
                continue
            }
            if first == "|" {
                flush(&out)
                var rows: [String] = []
                while i < lines.count, firstNonSpace(lines[i]) == "|" { rows.append(DocsPy.strip(lines[i])); i += 1 }
                out.append(("table", rows.joined(separator: "\n"))); continue
            }
            if first == nil { flush(&out); i += 1; continue }
            para.append(DocsPy.strip(L)); i += 1
        }
        flush(&out)
    }

    static func cleanInline(_ s0: String) -> String {
        var s = reImage.sub(s0, "")
        s = reLink.sub(s, "$1")
        s = reFootRef.sub(s, "")
        s = reInlineMark.sub(s, "")
        s = reEmph.sub(s, "$1$2")
        return DocsPy.strip(reSpaces.sub(s, " "))
    }
    static func firstH1(_ md: String) -> String {
        for (kind, text) in blocks(md) where kind == "h1" { return cleanInline(text) }
        return ""
    }
    private static func englishHalf(_ h1: String) -> String {
        let parts = DocsPy.split(h1, "｜").map { DocsPy.strip($0) }.filter { !$0.isEmpty }
        for p in parts where p.unicodeScalars.contains(where: isLatin) && !hasCJK(p) { return p }
        return parts.first ?? h1
    }
    // 去掉副标题：「A? B」留「A?」，「A: B」留「A」
    private static func mainTitle(_ t: String) -> String {
        let a = DocsPy.sc(t)
        var cuts: [Int] = []
        if let q = a.indices.first(where: { a[$0] == "?" && $0 + 1 < a.count && DocsPy.isSpace(a[$0 + 1]) }) { cuts.append(q + 1) }
        if let c = a.indices.first(where: { a[$0] == ":" && $0 + 1 < a.count && DocsPy.isSpace(a[$0 + 1]) }) { cuts.append(c) }
        guard let cut = cuts.min() else { return DocsPy.strip(t) }
        return DocsPy.strip(DocsPy.str(a[..<cut]))
    }
    // derive_title：显示名称
    static func deriveTitle(_ path: String, _ md: String?, _ root0: String?) -> String {
        let root = (root0?.isEmpty ?? true) ? nil : root0
        let parent = DocsPy.parent(path), parentName = DocsPy.name(parent)
        if DocsPy.stem(path).lowercased() == "readme" {
            var rel = root.map { DocsPy.relPath(parent, $0) } ?? parentName
            if rel == "." || rel.isEmpty { rel = root.map { DocsPy.name($0) } ?? parentName }
            return "README · \(rel)/"
        }
        let h1 = (md.map { !$0.isEmpty } ?? false) ? firstH1(md!) : ""
        if !h1.isEmpty, let m = reCoreDir.match(parentName) {
            return "\(m[1] ?? "") · \(m[2] ?? "") \(m[3] ?? "") — \(mainTitle(englishHalf(h1)))"
        }
        return h1.isEmpty ? DocsPy.name(path) : h1
    }
    // bilingual_guess：中英对照的初判
    static func bilingualGuess(_ md: String) -> Int {
        var zh = 0, en = 0, refsLevel = 0
        for (kind, text) in blocks(md) {
            if kind.hasPrefix("h"), let level = Int(kind.dropFirst()) {
                if refsLevel != 0 && level <= refsLevel { refsLevel = 0 }
                if DocsPy.split(cleanInline(text), "｜").contains(where: { reRefsHeading.match(DocsPy.strip($0)) != nil }) { refsLevel = level }
                continue
            }
            if refsLevel != 0 || (kind != "p" && kind != "li") || reImageFull.match(DocsPy.strip(text)) != nil { continue }
            let t = cleanInline(text)
            let cjk = t.unicodeScalars.reduce(0) { $0 + (isCJK($1) ? 1 : 0) }, lat = t.unicodeScalars.reduce(0) { $0 + (isLatin($1) ? 1 : 0) }
            if cjk == 0 && lat == 0 { continue }
            if Double(cjk) >= Double(lat) / 5 { zh += 1 } else { en += 1 }
        }
        let total = zh + en
        return total >= 4 && Double(zh) / Double(total) >= 0.25 && Double(en) / Double(total) >= 0.25 ? 1 : 0
    }

    // front_matter：文件头的 YAML → 有顺序的 {key: 文字}；没有文件头回 nil
    static func frontMatter(_ md: String) -> [String: String]? {
        let a = DocsPy.sc(DocsPy.normalizeText(md))
        guard let e = frontEnd(a) else { return nil }
        let lines = DocsPy.split(DocsPy.str(a[..<e]), "\n")
        var kv: [String: String] = [:]
        guard lines.count >= 3 else { return kv }
        for line in lines[1..<(lines.count - 2)] {
            let (k0, sep, v0) = DocsPy.partition(line, ":")
            let k = DocsPy.strip(k0)
            var v = DocsPy.strip(v0)
            if !sep || reFrontKey.match(k) == nil { continue }
            let va = DocsPy.sc(v)
            if va.count >= 2, va.first == "\"", va.last == "\"" {
                if case .str(let s)? = PJ.parse(v) { v = s } else { v = DocsPy.str(va[1..<(va.count - 1)]) }
            }
            kv[k] = v
        }
        return kv
    }
    // front_meta：{"title", "title_zh", "authors", "year", "journal", "doi"}；没有文件头，或作者、年份、期刊、DOI 都没有，回 nil
    static func frontMeta(_ kv: [String: String]?) -> [String: Any]? {
        guard let kv, !kv.isEmpty else { return nil }
        let authors = DocsPy.split(kv["authors"] ?? "", ",").map { DocsPy.strip($0) }.filter { !$0.isEmpty }
        let year = DocsPy.strip(kv["year"] ?? ""), journal = DocsPy.strip(DocsPy.split(kv["journal"] ?? "", ",")[0]), doi = DocsPy.strip(kv["doi"] ?? "")
        if authors.isEmpty && year.isEmpty && journal.isEmpty && doi.isEmpty { return nil }
        return ["title": DocsPy.strip(kv["title"] ?? ""), "title_zh": DocsPy.strip(kv["title_zh"] ?? ""), "authors": authors, "year": year, "journal": journal, "doi": doi]
    }

    // section_label：节的简称
    static func sectionLabel(_ heading: String) -> String {
        let t = cleanInline(heading)
        var first = DocsPy.strip(DocsPy.split(t, "｜")[0])
        if first.isEmpty { first = t }
        if let m = reSecNum.match(first), let g = m[1], g.unicodeScalars.contains(where: { $0.properties.numericType == .decimal || $0.properties.numericType == .digit }) { return "§" + g }
        return DocsPy.prefix(first, 40)
    }

    // 骨架：只留字母、数字、汉字与假名、韩文，全部小写、NFKC
    static func skeleton(_ s: String?) -> [Unicode.Scalar] {
        DocsPy.nfkc(s ?? "").lowercased().unicodeScalars.filter { u in
            let v = u.value
            return (v >= 0x30 && v <= 0x39) || (v >= 0x61 && v <= 0x7A) || (v >= 0xC0 && v <= 0x24F) || (v >= 0x370 && v <= 0x3FF) || (v >= 0x400 && v <= 0x4FF)
                || (v >= 0x3040 && v <= 0x30FF) || (v >= 0x3400 && v <= 0x9FFF) || (v >= 0xAC00 && v <= 0xD7AF) || (v >= 0xF900 && v <= 0xFAFF)
        }
    }
    // anchor_hash：整句范式（NFKC、去掉所有空白与零宽字符）后的 sha1 前 8 码
    static func anchorHash(_ sentence: String?) -> String {
        let kept = DocsPy.nfkc(sentence ?? "").unicodeScalars.filter { !(DocsPy.isSpace($0) || ($0.value >= 0x200B && $0.value <= 0x200D) || $0.value == 0xFEFF) }
        return String(DocsPy.sha1Hex(DocsPy.str(kept)).prefix(8))
    }
    // _weight：加权字数
    static func weight(_ t: String) -> Double {
        var cjk = 0, lat = 0, dig = 0
        for u in t.unicodeScalars {
            if isCJK(u) { cjk += 1 } else if isLatin(u) { lat += 1 } else if u.properties.generalCategory == .decimalNumber { dig += 1 }
        }
        return Double(cjk) + Double(lat) / 2.4 + Double(dig) * 0.8
    }
    // Python 3.12 的 sum()：第一项直接加，之后用 Neumaier 的补偿求和
    static func pySum(_ xs: ArraySlice<Double>) -> Double {
        guard let f = xs.first else { return 0 }
        var r = 0.0 + f, c = 0.0
        for x in xs.dropFirst() {
            let t = r + x
            if abs(r) >= abs(x) { c += (r - t) + x } else { c += (x - t) + r }
            r = t
        }
        if c != 0 && c.isFinite { r += c }
        return r
    }
    // position_segment：锚点 {b, h, t} 所在的语音片段序号
    static func positionSegment(_ segs: [[String: Any]], _ b: Int, _ h: String?, _ t: String?) throws -> Int {
        var before: Int?, cands: [Int] = []
        for (k, s) in segs.enumerated() {
            guard let sb = s.int("b") else { continue }
            if sb < b { before = k } else if sb == b { cands.append(k) } else { break }
        }
        let first = cands.first
        if let before { cands.insert(before, at: 0) }
        let tsk = (t.map { !$0.isEmpty } ?? false) ? Array(skeleton(t).prefix(24)) : []
        var best: Int?, bestN = 0
        for k in cands {
            var sents = (segs[k]["s"] as? [Any])?.map { $0 as? String } ?? []
            if sents.isEmpty {
                guard let tt = segs[k]["t"] as? String else { throw docsServerError("'t'") }
                sents = [tt]
            }
            for sent in sents {
                if let h, !h.isEmpty, DocsPy.same(anchorHash(sent), h) { return k }
                if !tsk.isEmpty {
                    let ssk = skeleton(sent)
                    var n = 0
                    while n < min(tsk.count, ssk.count), tsk[n] == ssk[n] { n += 1 }
                    if n > bestN { best = k; bestN = n }
                }
            }
        }
        if let best, bestN >= min(6, tsk.count) { return best }
        if let first { return first }
        return before ?? 0
    }
}
