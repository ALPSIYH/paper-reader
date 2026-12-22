import Foundation
import NaturalLanguage
import libxml2

/// RSS is a supplement to independently identified papers, never a new discovery
/// or a journal coverage checkpoint. Keep even unmatched rows for diagnostics.
enum JournalRSS {
    struct Article: Sendable, Equatable {
        let doi: String
        let title: String
        let abstract: String
    }

    /// nil denotes an invalid response; [] is a valid, currently empty feed.
    static func articles(_ data: Data) -> [Article]? {
        // No DTD or declared entities, including local files. Restrict the
        // encoding so a different byte representation cannot hide a declaration.
        guard !data.isEmpty, data.count <= 4_000_000, !data.contains(0),
            String(data: data, encoding: .utf8) != nil,
            data.range(of: Data("<!DOCTYPE".utf8)) == nil,
            data.range(of: Data("<!ENTITY".utf8)) == nil
        else { return nil }
        let flags = XML_PARSE_NONET.rawValue | XML_PARSE_NOERROR.rawValue | XML_PARSE_NOWARNING.rawValue
        let doc = data.withUnsafeBytes {
            xmlReadMemory($0.bindMemory(to: CChar.self).baseAddress, Int32($0.count), nil, "UTF-8", Int32(flags))
        }
        guard let doc else { return nil }
        defer { xmlFreeDoc(doc) }
        guard let root = xmlDocGetRootElement(doc) else { return nil }
        let container: xmlNodePtr
        let item: String
        switch name(root) {
        case "rss":
            guard let channel = children(root).first(where: { name($0) == "channel" }) else { return nil }
            container = channel
            item = "item"
        case "rdf":
            container = root
            item = "item"
        case "feed":
            container = root
            item = "entry"
        default: return nil
        }
        let entries = children(container).filter { name($0) == item }
        guard entries.count <= 1_000 else { return nil }
        return entries.map(article)
    }

    /// The caller supplies normalized DOI → original title from the same journal.
    /// Conflicting duplicate entries must never depend on their order in a feed.
    static func verifiedAbstracts(_ articles: [Article], titles: [String: String]) -> [String: String] {
        var result = [String: String]()
        var rejected = Set<String>()
        for row in articles {
            guard !row.doi.isEmpty, let title = titles[row.doi] else { continue }
            let key = titleKey(title)
            guard !key.isEmpty, key == titleKey(row.title) else {
                rejected.insert(row.doi)
                continue
            }
            guard !row.abstract.isEmpty else { continue }
            if let old = result[row.doi], old != row.abstract { rejected.insert(row.doi) }
            result[row.doi] = row.abstract
        }
        for doi in rejected { result[doi] = nil }
        return result
    }

    private static func titleKey(_ raw: String) -> String {
        JournalFetch.plain(raw).lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
    }

    private static func name(_ node: xmlNodePtr) -> String {
        String(cString: node.pointee.name).lowercased()
    }

    private static func children(_ node: xmlNodePtr) -> [xmlNodePtr] {
        var result = [xmlNodePtr]()
        var p = node.pointee.children
        while let child = p {
            if child.pointee.type == XML_ELEMENT_NODE { result.append(child) }
            p = child.pointee.next
        }
        return result
    }

    private static func attr(_ node: xmlNodePtr, _ key: String) -> String {
        guard let value = xmlGetProp(node, key) else { return "" }
        defer { xmlFree(value) }
        return String(cString: value).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func text(_ node: xmlNodePtr) -> String {
        guard let value = xmlNodeGetContent(node) else { return "" }
        defer { xmlFree(value) }
        return String(cString: value).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // Only use dedicated, direct child identifiers and canonical article links.
    // DOI-like strings in descriptions, references and query parameters are not IDs.
    private static func identifier(_ raw: String) -> String? {
        guard !raw.isEmpty, raw.utf8.count <= 2_048 else { return nil }
        var value = raw
        if let url = URL(string: raw), ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            let path = url.path(percentEncoded: false)
            if ["doi.org", "dx.doi.org"].contains(url.host?.lowercased() ?? "") {
                value = String(path.dropFirst())
            } else {
                let prefix = #"(?i)^/(?:article/|doi/(?:abs/|full/|epdf/)?)"#
                guard let match = path.range(of: prefix, options: .regularExpression) else { return nil }
                value = String(path[match.upperBound...])
            }
        }
        let doi = FeedsCore.doiOf(value)
        return FeedsCore.validAbstractDOI(doi) ? doi : nil
    }

    private static func article(_ entry: xmlNodePtr) -> Article {
        var ids = Set<String>()
        var titles = [String]()
        var abstracts = Set<String>()
        var nonArticle = false
        if let id = identifier(attr(entry, "about")) { ids.insert(id) }
        for node in children(entry) {
            let tag = name(node)
            switch tag {
            case "title":
                let raw = text(node)
                guard raw.utf8.count <= 8_192 else {
                    nonArticle = true
                    continue
                }
                let title = JournalFetch.plain(raw)
                if !title.isEmpty { titles.append(title) }
            case "doi", "identifier", "guid", "link", "id", "url":
                if tag == "link" && !["", "alternate", "canonical"].contains(attr(node, "rel").lowercased()) {
                    continue
                }
                let href = attr(node, "href")
                if let id = identifier(href.isEmpty ? text(node) : href) { ids.insert(id) }
            case "type", "genre", "section":
                nonArticle =
                    nonArticle
                    || text(node).range(
                        of:
                            #"(?i)\b(?:correction|erratum|corrigendum|retraction|book reviews?|editorial|issue information|front matter|back matter)\b"#,
                        options: .regularExpression) != nil
            case "description", "abstract", "summary", "encoded", "content":
                if let body = abstract(node, tag: tag) { abstracts.insert(body) }
            default: break
            }
        }
        let title = titles.first ?? ""
        let usable =
            !nonArticle && ids.count <= 1 && abstracts.count == 1
            && titles.dropFirst().allSatisfy { $0 == title || titleKey($0) == titleKey(title) }
            && JournalFetch.article(title)
            && title.range(
                of:
                    #"(?i)^(?:book reviews?|editorial|correction|withdrawn|obituary|(?:notes on )?contributors$|acknowledgements?$|acknowledgments?$)\b|\b(?:corrigendum|erratum|retraction)\s*$"#,
                options: .regularExpression) == nil
        return Article(
            doi: ids.count == 1 ? ids.first ?? "" : "", title: title, abstract: usable ? abstracts.first ?? "" : ""
        )
    }

    /// Descriptions can be real XML (Springer), or escaped/CDATA HTML (Cambridge).
    /// Prefer an explicitly marked abstract. Do not treat a full article, menu,
    /// author list, truncated teaser or subscription prompt as an abstract.
    private static func abstract(_ node: xmlNodePtr, tag: String) -> String? {
        let lang = attr(node, "lang").lowercased().split(separator: "-").first
        guard lang == nil || lang == "en" || lang == "eng" else { return nil }
        var body = Body()
        if children(node).isEmpty {
            let value = text(node)
            guard !value.isEmpty, value.utf8.count <= 128_000 else { return nil }
            if value.range(of: #"<[A-Za-z!]"#, options: .regularExpression) != nil {
                let flags = HTML_PARSE_NONET.rawValue | HTML_PARSE_NOERROR.rawValue | HTML_PARSE_NOWARNING.rawValue
                guard let doc = htmlReadMemory(value, Int32(value.utf8.count), nil, "UTF-8", Int32(flags)) else {
                    return nil
                }
                defer { xmlFreeDoc(doc) }
                guard let root = xmlDocGetRootElement(doc) else { return nil }
                body.collect(root.pointee.children)
            } else {
                body.all = value
            }
        } else {
            body.collect(node.pointee.children)
        }
        guard !body.invalid, body.marked.count <= 1 else { return nil }
        let source = body.marked.first ?? body.all
        guard (100...128_000).contains(source.utf8.count) else { return nil }
        let raw = englishSection(source)
        let heading = #"^(?:(?i:abstracts?)(?:\s*[:.]\s*|\s+)|ABSTRACT(?=[A-Z][a-z]))"#
        let explicit =
            tag == "abstract" || !body.marked.isEmpty || raw.range(of: heading, options: .regularExpression) != nil
        // OUP also uses paragraphSection for contributor biographies and speeches.
        guard explicit || (!body.paragraphSection && (tag == "description" || tag == "summary")) else {
            return nil
        }
        let stripped = raw.replacingOccurrences(of: heading, with: "", options: .regularExpression)
        guard let value = JournalFetch.cleanedAbstract(stripped, minimumLength: explicit ? 100 : 250),
            value.count <= 4_000, value.split(separator: " ").count >= (explicit ? 15 : 35),
            value.range(
                of:
                    #"(?i)\b(?:publication date|author\(s\)|issn|keywords?|published (?:online|by)|citation|copyright|doi)\s*:|\b(?:read|show|view) (?:more[.!]?$|full (?:text|article))\b|(?:\.\.\.|…)\s*(?:\(|<|read)|all rights reserved\."#,
                options: .regularExpression) == nil,
            value.range(
                of:
                    #"(?i)^(?:browse|learn more|subscribe|discover|download|access |sign (?:in|up)|log ?in|explore |visit |find out |search |click |get access|authors?\b|published |journal of |book review\b|(?:source|volume|pages?)\s*:)"#,
                options: .regularExpression) == nil,
            NLLanguageRecognizer.dominantLanguage(for: value) == .english
        else { return nil }
        return value
    }

    // Wiley supplies both dc:description and content:encoded. A single field can
    // include translations with individual headings. Preserve all paragraphs of
    // the English section, including its methods and results subheadings.
    private static func englishSection(_ source: String) -> String {
        let boundary =
            #"(?i)\n[ \t]*(?:abstract(?:[ \t]+(?:in |på |\()[^\n]{1,60})?|resumen|résumé|resumo|abstrak|zusammenfassung|opsummering|תקציר|সারসংক্ষেপ|초록|[\p{Han}][^\n]{0,60})[ \t]*\n"#
        let part = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let english =
            part.range(of: boundary, options: .regularExpression).map { String(part[..<$0.lowerBound]) } ?? part
        let main = english.replacingOccurrences(
            of: #"(?i)\n[ \t]*JEL classification:\s*[\w, ]+$"#, with: "", options: .regularExpression)
        var result = JournalFetch.plain(main)
            .replacingOccurrences(of: "\u{200B}", with: "")
            .replacingOccurrences(of: "\u{2010}", with: "-")
            .replacingOccurrences(
                of: #"(?i)\s*\(PsycInfo Database Record \(c\) \d{4} APA, all rights reserved\)$"#, with: "",
                options: .regularExpression)
        // Wiley may render a statistic twice, as visible text and inline TeX.
        // Only collapse an exact repeat. Currency and distinct numbers must survive.
        if result.contains("$") {
            result = result.replacingOccurrences(
                of: #"([A-Za-z]\s*[=<>≤≥]\s*\d[\d,]*(?:\.\d+)?)\$\1\$"#, with: "$1", options: .regularExpression
            ).replacingOccurrences(of: #"∼$\sim$"#, with: "∼")
        }
        return result
    }

    private struct Body {
        var all = ""
        var marked = Set<String>()
        var invalid = false
        var paragraphSection = false

        mutating func collect(_ start: xmlNodePtr?, depth: Int = 0) {
            guard depth < 64 else {
                invalid = true
                return
            }
            var p = start
            while let node = p {
                guard !invalid, all.utf8.count <= 128_000 else {
                    invalid = true
                    return
                }
                p = node.pointee.next
                if node.pointee.type == XML_TEXT_NODE || node.pointee.type == XML_CDATA_SECTION_NODE {
                    if let content = node.pointee.content { all += String(cString: content) }
                } else if node.pointee.type == XML_ELEMENT_NODE {
                    let tag = name(node)
                    if ["script", "style", "template", "iframe", "form", "noscript"].contains(tag) {
                        invalid = true
                        return
                    }
                    if ["aside", "footer", "nav", "figure", "svg"].contains(tag) { continue }
                    let tokens = Set(
                        (attr(node, "class") + " " + attr(node, "id")).lowercased().split(
                            whereSeparator: \.isWhitespace))
                    if tokens.contains("paragraphsection") { paragraphSection = true }
                    if !tokens.isDisjoint(with: [
                        "references", "related", "related-articles", "recommendations", "keywords", "copyright",
                        "author-bio",
                    ]) {
                        continue
                    }
                    let section =
                        tag == "abstract" || attr(node, "itemprop").lowercased() == "abstract"
                        || !tokens.isDisjoint(with: [
                            "abstract", "abstractsection", "article-section__abstract", "abstract-text",
                        ])
                    let block = ["div", "section", "p", "br", "li", "h1", "h2", "h3", "h4"].contains(tag)
                    // Wiley sometimes wraps an inline statistic as <i>N</i>\n<sub>1</sub>.
                    if ["sub", "sup"].contains(tag), all.last == "\n" { all.removeLast() }
                    if block { all += "\n" }
                    let offset = all.utf8.count
                    collect(node.pointee.children, depth: depth + 1)
                    if section {
                        let fragment = String(decoding: all.utf8.dropFirst(offset), as: UTF8.self)
                        marked.insert(fragment.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                    if block { all += "\n" }
                }
            }
        }
    }
}
