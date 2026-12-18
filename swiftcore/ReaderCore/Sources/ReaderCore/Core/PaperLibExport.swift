import Foundation

// 照 v2dev/paperlib_helpers/export.py：一篇文献的引文（APA 或 BibTeX）。作者栏是自由文字，拆法是一串经验规则，原样照搬。
enum PaperLibExport {
    typealias Author = (family: String, given: String)
    static let particles: Set<String> = ["van", "von", "de", "der", "den", "del", "della", "di", "da", "dos", "das", "la", "le", "du", "des", "ter", "ten", "af", "av", "zu", "zur"]
    private static let orgWords = "Foundation|Institute|Office|Center|Centre|Council|Association|University|Department|Committee|Ministry|Agency|Commission|Bureau|Administration|Society|"
        + "Press|Program|Programme|Initiative|Consortium|Laboratory|College|School|Parliament|Congress|Government"
    private static let corporateHint = PLRe("\\b(?:" + orgWords + ")\\b", i: true)
    private static let genericOrgWord = PLRe("^(?:Institute|Foundation|Office|Center|Centre|Council|Association|University|Department|Committee|Ministry|Agency|Commission|Bureau|"
                                             + "Administration|Society|Press|Program|Programme|Initiative|Consortium|Laboratory|College|School|Parliament|Congress|Government)$", i: true)
    static let bibtexTypes = ["journal_article": "article", "article": "article", "book": "book", "book_chapter": "incollection", "fragment": "misc", "supplement": "misc",
                              "expression-of-concern": "misc"]
    static let maxAuthors = 20

    static func yearValue(_ v: PLJSON) -> String { PLPy.yearMatch(v.truthy ? v.pyStr : "") ?? "" }

    // MARK: 作者
    private static let initialPiece = PLRe("[A-Za-z]{1,3}\\.?")
    private static let initialSplit = PLRe("[\\s\\-–]+")
    static func looksLikeInitials(_ token: String) -> Bool {
        guard token.contains(".") else { return false }
        let pieces = initialSplit.split(PLPy.strip(token)).filter { !$0.isEmpty }
        return !pieces.isEmpty && pieces.allSatisfy { initialPiece.fullmatch($0) != nil }
    }
    static func splitNatural(_ token: String) -> Author {
        let words = PLPy.words(token)
        if words.count <= 1 { return (PLPy.strip(token), "") }
        var index = words.count - 1
        while index > 0, particles.contains(PLPy.strip(PLPy.lower(words[index - 1]), chars: "'")) { index -= 1 }
        return (words[index...].joined(separator: " "), words[..<index].joined(separator: " "))
    }
    static func parseSegment(_ raw: String) -> Author? {
        let segment = PLPy.strip(PLPy.oneSpace(raw), chars: " ,;")
        if segment.isEmpty { return nil }
        if let r = segment.range(of: ",") { return (PLPy.strip(String(segment[..<r.lowerBound])), PLPy.strip(String(segment[r.upperBound...]))) }
        return splitNatural(segment)
    }
    static func cleanAndSplit(_ raw: PLJSON) -> String {
        let text = (raw.truthy ? raw.pyStr : "").replacingOccurrences(of: "\u{00a0}", with: " ").replacingOccurrences(of: "\u{2019}", with: "'")
        return PLPy.strip(PLPy.strip(PLPy.oneSpace(text)), chars: ".")
    }
    private static let initialDot = PLRe("\\b[A-Za-z]\\.")
    private static let corpSplit = PLRe("\\s*(?:;|\\band\\b|&)\\s*", i: true)
    static func corporateAuthors(_ text: String) -> [Author]? {
        guard corporateHint.test(text) else { return nil }
        if text.contains(",") || initialDot.test(text) { return nil }
        let parts = corpSplit.split(text).map { PLPy.strip($0) }.filter { !$0.isEmpty }
        if parts.isEmpty { return nil }
        if parts.count == 1 { return [(text, "")] }
        if parts.contains(where: { genericOrgWord.match($0) != nil }) { return [(text, "")] }
        return parts.map { ($0, "") }
    }
    private static let andSplit = PLRe("\\s+(?:and|&)\\s+", i: true)
    static func parseAuthors(_ raw: PLJSON, metaType: String = "", bibCount: Int? = nil, summaryAuthors: String = "", allowSummary: Bool = true) -> [Author] {
        if case .arr(let list) = raw {
            return list.compactMap { item -> Author? in
                if case .str(let s) = item, !PLPy.isBlank(s) { return parseSegment(s) }
                return nil
            }
        }
        let text = cleanAndSplit(raw)
        if text.isEmpty { return [] }
        if let corporate = corporateAuthors(text) { return corporate }
        if text.contains(";") { return text.components(separatedBy: ";").map { PLPy.strip($0) }.filter { !$0.isEmpty }.compactMap { parseSegment($0) } }
        if andSplit.test(text) {
            var authors: [Author] = []
            for part in andSplit.split(text).map({ PLPy.strip($0) }).filter({ !$0.isEmpty }) {
                if part.contains(",") {
                    let commas = part.components(separatedBy: ",").map { PLPy.strip($0) }.filter { !$0.isEmpty }
                    if commas.count >= 2, commas.allSatisfy({ PLPy.words($0).count == 1 }) { authors.append(contentsOf: commas.map { ($0, "") }); continue }
                }
                if let seg = parseSegment(part) { authors.append(seg) }
            }
            return authors
        }
        if text.contains(",") { return parseCommaList(text, metaType, bibCount, summaryAuthors, allowSummary) }
        return parseSegment(text).map { [$0] } ?? []
    }
    static func parseCommaList(_ text: String, _ metaType: String, _ bibCount: Int?, _ summaryAuthors: String, _ allowSummary: Bool) -> [Author] {
        let tokens = text.components(separatedBy: ",").map { PLPy.strip($0) }.filter { !$0.isEmpty }
        if tokens.isEmpty { return [] }
        if tokens.count == 1 { return parseSegment(tokens[0]).map { [$0] } ?? [] }
        if tokens.count % 2 == 0 {
            let odd = stride(from: 1, to: tokens.count, by: 2).map { tokens[$0] }
            if !odd.isEmpty, odd.allSatisfy({ looksLikeInitials($0) }) { return stride(from: 0, to: tokens.count, by: 2).map { (tokens[$0], tokens[$0 + 1]) } }
        }
        let counts = tokens.map { PLPy.words($0).count }
        if counts.allSatisfy({ $0 == 1 }) { return resolveSurnameList(tokens, metaType, bibCount, summaryAuthors, allowSummary) }
        if counts.allSatisfy({ $0 >= 2 }) { return tokens.map { splitNatural($0) } }
        return tokens.map { PLPy.words($0).count == 1 && !looksLikeInitials($0) ? ($0, "") : splitNatural($0) }
    }
    static func parseSummaryAuthors(_ summaryAuthors: String, _ metaType: String) -> [Author]? {
        if PLPy.isBlank(summaryAuthors) { return nil }
        let authors = parseAuthors(.str(summaryAuthors), metaType: metaType, allowSummary: false)
        if authors.isEmpty { return nil }
        if authors.count == 1 { return authors }
        if authors.allSatisfy({ !$0.given.isEmpty }) { return authors }
        return nil
    }
    static func resolveSurnameList(_ tokens: [String], _ metaType: String, _ bibCount: Int?, _ summaryAuthors: String, _ allowSummary: Bool) -> [Author] {
        if tokens.count >= 2 {
            if let n = bibCount {
                if n == 1 { return [(tokens[0], tokens[1...].joined(separator: " "))] }
                return tokens.map { ($0, "") }
            }
            if allowSummary, let r = parseSummaryAuthors(summaryAuthors, metaType) { return r }
            if tokens.count == 2 {
                let second = tokens[1]
                if looksLikeInitials(second) || metaType == "book" || metaType == "book_chapter" { return [(tokens[0], second)] }
            }
        }
        return tokens.map { ($0, "") }
    }

    // MARK: APA
    static func initialLetter(_ raw: String) -> String {
        let piece = PLPy.strip(PLPy.strip(raw), chars: ".")
        guard let first = piece.unicodeScalars.first else { return "" }
        return String(first).uppercased() + "."
    }
    static func initialsFor(_ given: String) -> String {
        var pieces: [String] = []
        for piece in PLPy.words(given) {
            if piece.contains("-") { pieces.append(piece.components(separatedBy: "-").filter { !$0.isEmpty }.map { initialLetter($0) }.joined(separator: "-")) }
            else { pieces.append(initialLetter(piece)) }
        }
        return pieces.filter { !$0.isEmpty }.joined(separator: " ")
    }
    static func formatApaAuthor(_ a: Author) -> String {
        let family = PLPy.strip(a.family), given = PLPy.strip(a.given)
        if !family.isEmpty, !given.isEmpty { return family + ", " + initialsFor(given) }
        return family.isEmpty ? given : family
    }
    static func joinApa(_ names: [String]) -> String {
        if names.isEmpty { return "" }
        if names.count == 1 { return names[0] }
        if names.count == 2 { return names[0].contains(",") || names[1].contains(",") ? names[0] + ", & " + names[1] : names[0] + " & " + names[1] }
        if names.count <= maxAuthors { return names.dropLast().joined(separator: ", ") + ", & " + names[names.count - 1] }
        return names.prefix(19).joined(separator: ", ") + ", ... " + names[names.count - 1]
    }
    private static let endPunct = PLRe("[.?!。！？]$")
    static func apaText(_ meta: PLJSON, _ id: String, _ authors: [Author]) -> String {
        let y = yearValue(meta["year"])
        let year = y.isEmpty ? "n.d." : y
        let authorPart = joinApa(authors.map { formatApaAuthor($0) }.filter { !$0.isEmpty })
        var pieces = [(authorPart.isEmpty ? "" : authorPart + " ") + "(" + year + ")."]
        let t = PaperLibDigest.firstStr(meta, "title", "title_en")
        var title = PLPy.strip(t.isEmpty ? id : t)
        if !endPunct.test(title) { title += "." }
        pieces.append(title)
        let venue = PaperLibDigest.firstStr(meta, "journal", "venue"), volume = PaperLibDigest.firstStr(meta, "volume")
        let issue = PaperLibDigest.firstStr(meta, "issue", "number"), pages = PaperLibDigest.firstStr(meta, "pages")
        if !venue.isEmpty {
            var segment = venue
            if !volume.isEmpty {
                segment += ", " + volume
                if !issue.isEmpty { segment += "(" + issue + ")" }
            }
            if !pages.isEmpty { segment += ", " + pages }
            if !segment.hasSuffix(".") { segment += "." }
            pieces.append(segment)
        }
        let publisher = PaperLibDigest.firstStr(meta, "publisher", "institution")
        if !publisher.isEmpty, venue.isEmpty { pieces.append(publisher.hasSuffix(".") ? publisher : publisher + ".") }
        let doi = PaperLibDigest.normDoiKeepCase(meta["doi"])
        if !doi.isEmpty { pieces.append("https://doi.org/" + doi) }
        return pieces.filter { !$0.isEmpty }.joined(separator: " ")
    }

    // MARK: BibTeX
    static func firstBibEntry(_ text: String) -> String {
        let u = Array(text.unicodeScalars)
        guard let start = u.firstIndex(of: "@") else { return "" }
        var depth = 0
        for i in start..<u.count {
            if u[i] == "{" { depth += 1 }
            else if u[i] == "}" {
                depth -= 1
                if depth == 0 { return PLPy.str(u[start...i]) }
            }
        }
        return ""
    }
    static func bibtexValue(_ value: String) -> String {
        var text = PLPy.strip(PLPy.oneSpace(value.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")))
        if text.unicodeScalars.filter({ $0 == "{" }).count != text.unicodeScalars.filter({ $0 == "}" }).count {
            text = text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "{", with: "\\{").replacingOccurrences(of: "}", with: "\\}")
        }
        return text
    }
    static func formatBibAuthor(_ a: Author) -> String {
        let family = PLPy.strip(a.family), given = PLPy.strip(a.given)
        if !family.isEmpty, !given.isEmpty { return family + ", " + given }
        return family.isEmpty ? given : family
    }
    static func asciiAlnum(_ s: String) -> String { String(String.UnicodeScalarView(s.unicodeScalars.filter { PLPy.isAsciiLetter($0) || PLPy.isAsciiDigit($0) })) }
    static func bibKey(_ authors: [Author], _ year: String, _ id: String) -> String {
        let family = authors.first.map { PLPy.strip($0.family) } ?? ""
        var last = asciiAlnum(PLPy.words(family).last ?? "")
        if last.isEmpty {
            let parts = id.components(separatedBy: "_")
            last = parts.count > 1 ? asciiAlnum(parts[1]) : "paper"
        }
        return last + "_" + (year.isEmpty ? "n.d." : year)
    }
    static func buildBibtex(_ meta: PLJSON, _ id: String, _ authors: [Author]) -> String {
        let kind = bibtexTypes[PLPy.lower(meta["type"].truthy ? meta["type"].pyStr : "")] ?? "misc"
        let year = yearValue(meta["year"])
        var fields: [(String, String)] = []
        let title = PaperLibDigest.firstStr(meta, "title", "title_en")
        if !title.isEmpty { fields.append(("title", title)) }
        let author = authors.map { formatBibAuthor($0) }.filter { !$0.isEmpty }.joined(separator: " and ")
        if !author.isEmpty { fields.append(("author", author)) }
        let journal = PaperLibDigest.firstStr(meta, "journal", "venue")
        if !journal.isEmpty { fields.append((kind == "incollection" ? "booktitle" : (kind == "book" ? "publisher" : "journal"), journal)) }
        let publisher = PaperLibDigest.firstStr(meta, "publisher")
        if !publisher.isEmpty, kind == "book" || kind == "incollection" { fields.append(("publisher", publisher)) }
        let volume = PaperLibDigest.firstStr(meta, "volume")
        if !volume.isEmpty { fields.append(("volume", volume)) }
        let issue = PaperLibDigest.firstStr(meta, "issue", "number")
        if !issue.isEmpty { fields.append(("number", issue)) }
        let pages = PaperLibDigest.firstStr(meta, "pages")
        if !pages.isEmpty { fields.append(("pages", pages)) }
        let doi = PaperLibDigest.normDoiKeepCase(meta["doi"])
        if !doi.isEmpty { fields.append(("doi", doi)) }
        if !year.isEmpty { fields.append(("year", year)) }
        let body = fields.map { "  \($0.0) = {\(bibtexValue($0.1))}" }.joined(separator: ",\n")
        return "@\(kind){\(bibKey(authors, year, id)),\n\(body)\n}\n"
    }
    private static let bibAuthor = PLRe("author\\s*=\\s*\\{(.*?)\\}", s: true)
    private static let bibAnd = PLRe("\\s+and\\s+")
    static func bibCount(_ text: String) -> Int? {
        let entry = firstBibEntry(text)
        if entry.isEmpty { return nil }
        guard let m = bibAuthor.search(entry) else { return nil }
        let raw = PLPy.strip(PLPy.oneSpace(m.group(1) ?? ""))
        if raw.isEmpty { return nil }
        return bibAnd.split(raw).count
    }

    static func export(_ id: String, format: String, lib: PaperLib) throws -> [String: Any] {
        let d = try lib.paperDir(id)
        guard format == "apa" || format == "bibtex" else { throw ApiError(400, "格式只能是 apa 或 bibtex") }
        let meta = PLFile.jsonStrict(d + "/meta.json").flatMap { $0.isDict ? $0 : nil }
        let bibText = PLFile.textReplace(d + "/citation.bib") ?? ""
        if format == "bibtex" {
            let entry = firstBibEntry(bibText)
            if !entry.isEmpty { return ["ok": true, "paper_id": id, "format": "bibtex", "text": entry + "\n"] }
            guard let meta else { throw ApiError(404, "读取书库失败：meta.json missing or malformed") }
            var authors = parseAuthors(meta["authors"], metaType: meta["type"].truthy ? meta["type"].pyStr : "", bibCount: bibCount(bibText))
            if authors.isEmpty { authors = [("", "")] }
            return ["ok": true, "paper_id": id, "format": "bibtex", "text": buildBibtex(meta, id, authors)]
        }
        guard let meta else { throw ApiError(404, "读取书库失败：meta.json missing or malformed") }
        let summary = PLFile.jsonStrict(try lib.summaryPath(id)).flatMap { $0.isDict ? $0 : nil } ?? .obj(PLJSONObj())
        let authors = parseAuthors(meta["authors"], metaType: meta["type"].truthy ? meta["type"].pyStr : "", bibCount: bibCount(bibText),
                                   summaryAuthors: PaperLibDigest.firstStr(summary, "authors"))
        return ["ok": true, "paper_id": id, "format": "apa", "text": apaText(meta, id, authors)]
    }
}
