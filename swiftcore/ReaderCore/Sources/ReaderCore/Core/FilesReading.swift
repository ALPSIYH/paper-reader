import Foundation

// 书库的一篇 → 阅读器的 Markdown。照 v2dev/paperlib.py 的 PaperLib.reading_markdown、text_quality（要原因）、
// fulltext_to_reader、_is_heading、_join_lines、_norm_furniture。对照稿那一支用同组已有的 PaperLibText.bilingualToReader。
// 只给「打开书库的文献」（FilesCore.swift 的 ensure）用。

struct FilesBuilt {
    var markdown: String, source: String, signature: String, note: String?
    var pages: Int, chars: Int, rawAvailable: Bool
}

enum FilesText {
    // MARK: 小工具（按码位）
    static func splitNL(_ s: String) -> [String] { s.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).map { String(String.UnicodeScalarView($0)) } }
    static func dropCR(_ s: String) -> String {
        guard s.unicodeScalars.contains("\r") else { return s }
        return String(String.UnicodeScalarView(s.unicodeScalars.filter { $0 != "\r" }))
    }
    static func rstrip(_ s: String, chars: String) -> String { let set = Set(chars.unicodeScalars); return PLPy.strip(s, left: false) { set.contains($0) } }
    // str.title()：前一个字符有大小写就转小写，否则转首字母大写
    static func pyTitle(_ s: String) -> String {
        var out = "", prevCased = false
        for u in s.unicodeScalars {
            out += prevCased ? u.properties.lowercaseMapping : u.properties.titlecaseMapping
            prevCased = u.properties.isCased
        }
        return out
    }

    // MARK: text_quality 的原因（能读回 nil）
    private static let cid = PLRe("\\(cid:\\d+\\)")
    static func qualityReason(_ pages: [(Int, String)]) -> String? {
        let text = pages.map { $0.1 }.joined(separator: "\n")
        let body = PLPy.noSpace(text)
        let n = PLPy.len(body)
        if n < max(200, 60 * max(1, pages.count)) { return "这篇的 PDF 没有文字层（扫描件），抽不出文字" }
        let cidChars = cid.findall(body).reduce(0) { $0 + PLPy.len($1) }
        if Double(cidChars) > Double(n) * 0.25 { return "这篇的文字层是乱码（字体没有对应的文字）" }
        return PaperLibText.textQualityOK(pages) ? nil : "这篇的文字层质量太差（乱码或整段缺空格）"
    }

    // MARK: fulltext_to_reader
    private static let headWords = PLRe("^(abstract|introduction|background|literature review|theory|theoretical framework|hypotheses|data|methods?|methodology|"
                                        + "data and methods?|research design|empirical strategy|results?|findings|analysis|discussion|conclusions?|"
                                        + "concluding remarks|limitations|implications|references|bibliography|works cited|acknowledge?ments?|appendix(?: [A-Z0-9])?|"
                                        + "notes|supplementary materials?|funding|data availability(?: statement)?|摘要|前言|绪论|緒論|文献回顾|文獻回顧|研究方法|研究设计|研究設計|"
                                        + "结果|結果|讨论|討論|结论|結論|参考文献|參考文獻|附录|附錄)$", i: true)
    private static let numPrefix = PLRe("^(?:\\d{1,2}(?:\\.\\d{1,2}){0,2}\\.?|[IVX]{1,4}\\.)\\s+")
    private static let numHead = PLRe("^(?:\\d{1,2}(?:\\.\\d{1,2}){0,2}\\.?|[IVX]{1,4}\\.)\\s+[A-Z㐀-鿿]")
    private static let pageNo = PLRe("^(?:page\\s*)?[\\divxlc]{1,5}(?:\\s*(?:of|/)\\s*\\d{1,5})?$", i: true)
    private static let digits = PLRe("\\d+")
    private static let word = PLRe("[A-Za-z][A-Za-z'-]*")
    private static let refsTitle = PLRe("^(?:\\d+\\.?\\s+)?(references?|bibliography|works cited|参考文献|參考文獻)$", i: true)
    private static let refStart = PLRe("^[A-Z\\u3400-\\u9fff\\[(\\d]")
    private static let sentenceEnd = PLRe("[.!?。！？:：][\"'”’)\\]]*\\s*$")
    private static let refEnd = PLRe("[.。]\\s*$|\\d\\s*$")
    private static let hyphenEnd = PLRe("[A-Za-z]{2}-$")

    // 只规范化页眉页脚的比较键，正文与锚点保留原始 Unicode。
    static func normFurniture(_ line: String) -> String {
        digits.sub(PLPy.oneSpace(PLPy.lower(PLPy.strip(line))), "#").precomposedStringWithCanonicalMapping
    }

    static func isHeading(_ line: String, _ prevEnded: Bool) -> Bool {
        let s = PLPy.strip(line)
        let n = PLPy.len(s)
        if s.isEmpty || n > 90 { return false }
        if headWords.match(rstrip(numPrefix.sub(s, "", count: 1), chars: ":：. ")) != nil { return true }      // 「Abstract」「References」这类单独成行的：不管上一行有没有结束
        if !prevEnded { return false }
        if let last = s.unicodeScalars.last, ".,;:!?。，；：".unicodeScalars.contains(last) { return false }
        if PLPy.words(s).count > 12 { return false }
        if numHead.match(s) != nil, n <= 80 { return true }
        let words = word.findall(s)
        if words.count >= 2, n <= 70, PLPy.same(s.uppercased(), s),
           Double(words.reduce(0) { $0 + PLPy.len($1) }) >= 0.7 * Double(PLPy.len(PLPy.noSpace(s))) { return true }      // 全大写的短行
        return false
    }

    // 把一段的各行接起来：行尾断字接回，中文行之间不加空格
    static func joinLines(_ lines: [String]) -> String {
        var s = ""
        for raw in lines {
            let l = PLPy.strip(raw)
            if s.isEmpty { s = l; continue }
            if hyphenEnd.search(s) != nil, let f = l.unicodeScalars.first, f.value >= 0x61, f.value <= 0x7A {
                s = String(String.UnicodeScalarView(s.unicodeScalars.dropLast())) + l
            } else if let a = s.unicodeScalars.last, PLPy.isCJK(a), let f = l.unicodeScalars.first, PLPy.isCJK(f) {
                s += l
            } else {
                s += " " + l
            }
        }
        return s
    }

    static func fulltextToReader(_ pagesIn: [(Int, String)]) -> String {
        let pages = pagesIn.map { ($0.0, cid.sub(dropCR($0.1), "")) }
        // 1. 页眉页脚：每页头两行、末两行里，在三成以上的页重复出现的
        var counts: [[UInt8]: Int] = [:], lens: [[UInt8]: Int] = [:]
        for (_, t) in pages {
            let lines = splitNL(t).filter { !PLPy.isBlank($0) }
            var seen = Set<[UInt8]>()
            for l in Array(lines.prefix(2)) + Array(lines.suffix(2)) {
                let nf = normFurniture(l), k = Array(nf.utf8)
                if seen.insert(k).inserted { counts[k, default: 0] += 1; lens[k] = PLPy.len(nf) }
            }
        }
        let need = max(3, Int(Double(pages.count) * 0.3))
        let furniture = Set(counts.filter { $0.value >= need && (lens[$0.key] ?? 0) <= 120 }.keys)
        var out: [String] = [], para: [String] = [], prevEnded = true, inRefs = false
        var paraPage: Int?, lastMark: Int?
        // 页码记号放在段落之间：一段从哪一页开始就算哪一页
        func mark(_ page: Int?) {
            if let page, page != lastMark { out.append(PaperLibText.pageMark(page)); out.append(""); lastMark = page }
        }
        func flush() {
            if !para.isEmpty {
                mark(paraPage)
                out.append(PaperLibText.mdLine(joinLines(para))); out.append("")
                para = []
            }
        }
        for (n, t) in pages {
            let body = splitNL(t).filter { !PLPy.isBlank($0) }.map { PLPy.rstrip($0) }
            var keep: [String] = []
            for (i, l) in body.enumerated() {
                let edge = i < 2 || i >= body.count - 2
                if edge, furniture.contains(Array(normFurniture(l).utf8)) || pageNo.match(PLPy.strip(l)) != nil { continue }
                keep.append(l)
            }
            if keep.isEmpty { continue }
            let widths = keep.map { PLPy.len($0) }.sorted()
            let typical = widths[Int(Double(widths.count) * 0.75)]
            for l in keep {
                let s = PLPy.strip(l)
                // 参考文献里一条一条的「1. Author …」不是标题：进了参考文献之后只认「Appendix」「Notes」这类单独成行的
                let head = inRefs ? headWords.match(rstrip(s, chars: ":：. ")) != nil : isHeading(s, prevEnded || para.isEmpty)
                if head {
                    flush()
                    var title = rstrip(PLPy.oneSpace(s), chars: ":：")
                    if PLPy.same(title.uppercased(), title), title.unicodeScalars.contains(where: { $0.value >= 0x41 && $0.value <= 0x5A }) { title = pyTitle(title) }
                    inRefs = refsTitle.match(title) != nil
                    mark(n)
                    out.append("## " + PaperLibText.mdLine(title)); out.append("")
                    prevEnded = true
                    continue
                }
                if inRefs {
                    // 参考文献：一条一段（上一行已经结束、这一行像一条新文献的开头时换段）
                    if !para.isEmpty, prevEnded, refStart.match(s) != nil { flush() }
                } else if !para.isEmpty, prevEnded, Double(PLPy.len(para[para.count - 1])) < Double(typical) * 0.82 {
                    flush()                                   // 上一行以句号结束而且明显比较短：一段结束
                }
                if para.isEmpty { paraPage = n }
                para.append(s)
                prevEnded = inRefs ? refEnd.search(s) != nil : sentenceEnd.search(s) != nil
            }
        }
        flush()
        return PLPy.strip(out.joined(separator: "\n")) + "\n"
    }
}

extension PaperDocs {
    // PaperDocs.ocr_source：阅读器自己存的那份逐页文字是怎么来的
    func filesOcrSource(_ pid: String) -> String {
        if let v = PLFile.json(ocrFile(pid)), v.isDict, v["method"].string.map({ PLPy.same($0, "pymupdf") }) ?? false { return "extract" }
        return "ocr"
    }

    // PaperLib.reading_markdown。raw：没有阅读稿时要不要用原始文字
    func filesReadingMarkdown(_ pid: String, raw rawIn: Bool) throws -> FilesBuilt {
        let d = try lib.paperDir(pid)
        let info = try lib.detail(pid)
        let pdf = info.pdfName ?? ""
        let ocr = (ocrPages(pid) ?? [])
        let ocrSource = filesOcrSource(pid)
        var raw = rawIn
        if let bil = try lib.bilingualFile(pid) {
            // Python 在这里把读到的对照稿文字放进同一个变量 raw：之后的「if not raw」看的是这段文字空不空，不再是调用端给的开关
            var text = ""
            let st = PLFile.stat(bil)
            if let st, st.st_flags & PLFile.dataless == 0 {
                if let t = PLFile.textReplace(bil) { text = t } else { text = "" }
            }
            let name = PLFile.basename(bil)
            let body = PLPy.isBlank(text) ? "" : PaperLibText.bilingualToReader(text)
            if !PLPy.isBlank(body), let st {
                return FilesBuilt(markdown: PaperLibText.frontMatter(info, id: pid, source: "bilingual", sourceFile: name) + body, source: "bilingual",
                                  signature: "bilingual:r2:\(name):\(Int(st.st_mtimespec.tv_sec)):\(Int(st.st_size))", note: nil, pages: 0, chars: PLPy.len(body), rawAvailable: true)
            }
            raw = rawIn || !text.isEmpty
        }
        let fullPath = d + "/papers_full.json"
        let title = PaperLibText.mdLine(info.title)
        if !raw {
            let hasRaw = PLFile.isFile(fullPath) || !ocr.isEmpty
            let stub = "# " + title + "\n\n（这篇还没有阅读稿。" + (info.pdfName != nil ? "可以看 PDF 原文，或生成阅读稿。）" : "）") + "\n"
            return FilesBuilt(markdown: PaperLibText.frontMatter(info, id: pid, source: "none", sourceFile: pdf) + stub, source: "none", signature: "none:noscript",
                              note: "这篇还没有阅读稿", pages: 0, chars: 0, rawAvailable: hasRaw || info.pdfName != nil)
        }
        var sigNone = "none"
        var note: String?
        if let full = PLFile.json(fullPath), full.isDict, let list = full["pages"].array {
            let pages = try Self.pageList(list)
            let reason = FilesText.qualityReason(pages)
            guard let st = PLFile.stat(fullPath) else { throw docsServerError("[Errno 2] No such file or directory: \(DocsPy.repr(fullPath))") }
            if reason == nil {
                let body = FilesText.fulltextToReader(pages)
                if !PLPy.isBlank(body) {
                    return FilesBuilt(markdown: PaperLibText.frontMatter(info, id: pid, source: "fulltext", sourceFile: PaperLib.str(full["source_pdf"])) + "# " + title + "\n\n" + body,
                                      source: "fulltext", signature: "fulltext:\(Int(st.st_mtimespec.tv_sec)):\(Int(st.st_size))", note: nil,
                                      pages: pages.count, chars: PLPy.len(body), rawAvailable: true)
                }
            }
            sigNone = "none:garbled:\(Int(st.st_mtimespec.tv_sec)):\(Int(st.st_size))"
            note = reason                                     // 能读但转出来是空的：Python 这里是 None，下面的说明里就写着「None」
        } else {
            note = info.pdfName != nil ? "这篇还没有抽出全文" : "这篇没有 PDF，也没有全文"
        }
        if !ocr.isEmpty {
            let pages = try Self.pageList(ocr)
            let body = FilesText.fulltextToReader(pages)
            if !PLPy.isBlank(body) {
                return FilesBuilt(markdown: PaperLibText.frontMatter(info, id: pid, source: ocrSource, sourceFile: pdf) + "# " + title + "\n\n" + body,
                                  source: ocrSource, signature: "\(ocrSource):\(pages.count):\(pages.reduce(0) { $0 + PLPy.len($1.1) })", note: nil,
                                  pages: pages.count, chars: PLPy.len(body), rawAvailable: true)
            }
        }
        let stub = "# " + title + "\n\n（\(note ?? "None")。可以看 PDF 原文" + (info.pdfName != nil ? "，或在「速读」里提取文字。）" : "。）") + "\n"
        return FilesBuilt(markdown: PaperLibText.frontMatter(info, id: pid, source: "none", sourceFile: pdf) + stub, source: "none", signature: sigNone,
                          note: note, pages: 0, chars: 0, rawAvailable: info.pdfName != nil)
    }
}
