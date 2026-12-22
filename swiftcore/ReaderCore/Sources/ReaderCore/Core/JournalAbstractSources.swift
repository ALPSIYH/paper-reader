import Foundation
import libxml2

extension JournalFetch {
    /// A replacement must be a complete abstract, never a preview or an access notice.
    static func cleanedAbstract(_ raw: String, minimumLength: Int = 40) -> String? {
        guard raw.utf8.count <= 256_000 else { return nil }
        let text = plain(raw).replacingOccurrences(of:"\u{200B}",with:"")
            .replacingOccurrences(of: #"(?i)^abstract\s*[:.]\s*"#, with: "", options: .regularExpression)
        // Journal listings may supply complete JATS paragraphs ending in a formula or label.
        // Keep strict sentence boundaries for text reconstructed from secondary sources.
        let closedParagraph = minimumLength == 1 &&
            raw.range(of: #"(?i)</jats:p>\s*(?:</jats:abstract>\s*)?$"#, options: .regularExpression) != nil
        guard text.count >= max(1, minimumLength), text.utf8.count <= 64_000, !text.contains("�"),
              text.rangeOfCharacter(from: .controlCharacters) == nil,
              text.rangeOfCharacter(from: .letters) != nil,
              closedParagraph || text.range(of: #"[.!?。！？][\])}"’”]*$"#, options: .regularExpression) != nil,
              text.range(of: #"(?i)(?:…|\.\s*\.\s*\.|\[truncated\]|\[(?:read|show) more\])\s*[.\])}"’”]*$"#,
                         options: .regularExpression) == nil else { return nil }
        // Some records put the data availability statement or a funding note in the abstract field.
        let notices = [
            #"no abstract|abstract (?:is )?(?:unavailable|not available|not provided)|this (?:article|paper) (?:has no|does not have an) abstract"#,
            #"to (?:read|access) the full (?:article|text)|read the full (?:text|article)|get access to|request (?:full[- ]text|a copy)|you do not have access"#,
            #"author biograph(?:y|ies)|about the authors?|access denied|just a moment|please (?:enable|log in|sign in)|sign in to|log in to|subscribe to"#,
            #"sponsorship:|funding:|data availability statement|data sharing is not applicable|the data (?:that )?support(?:ing)? the findings of this study (?:are|will be)"#,
            #"(?:this (?:work|research|study) (?:is|was) (?:funded|supported) by|the authors (?:declare|report) no (?:competing|conflicting))"#
        ]
        let pattern = #"(?i)^(?:abstract\s+)?(?:"# + notices.joined(separator: "|") + #")(?:\s|[.:\-]|$)"#
        guard text.range(of: pattern, options: .regularExpression) == nil else { return nil }
        return text
    }

    private static func comparableTitle(_ title: String) -> String {
        plain(title).lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
    }

    static func sameTitle(_ first:String, _ second:String) -> Bool {
        if first == second && !first.isEmpty {return true}
        let key = comparableTitle(first)
        return !key.isEmpty && key == comparableTitle(second)
    }

    static func verifiedOpenAlexAbstract(_ data: Data, doi: String, title: String) -> String? {
        let key = FeedsCore.doiOf(doi)
        return verifiedOpenAlexAbstracts(data, titles: [key: title])[key]
    }

    /// Accept both a single work and a batch. Only use the requested DOI, never result order.
    static func verifiedOpenAlexAbstracts(_ data: Data, titles: [String: String]) -> [String: String] {
        guard data.count <= 8_000_000,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        let works = root["results"] as? [[String: Any]] ?? [root]
        var matches = [String: String](), seen = Set<String>()
        for work in works {
            let doi = FeedsCore.doiOf(work["doi"] as? String ?? "")
            guard doi.hasPrefix("10."), let expected = titles[doi] else { continue }
            guard seen.insert(doi).inserted else { matches[doi] = nil; continue }
            guard let kind = work["type"] as? String, ["article", "review"].contains(kind),
                  work["is_retracted"] as? Bool != true,
                  let title = (work["title"] ?? work["display_name"]) as? String,
                  !comparableTitle(expected).isEmpty, comparableTitle(title) == comparableTitle(expected),
                  let index = work["abstract_inverted_index"] as? [String: [NSNumber]],
                  let text = reconstructedAbstract(index) else { continue }
            matches[doi] = text
        }
        return matches
    }

    /// A long parenthetical bibliography is evidence of an indexed introduction, not a reliable abstract.
    private static func hasCitationCluster(_ text: String) -> Bool {
        guard text.contains(";") else { return false }
        for part in text.split(separator: "(", omittingEmptySubsequences: false).dropFirst() {
            let entries = part.prefix(while: { $0 != ")" }).split(separator: ";")
            if entries.count >= 4,
               entries.filter({ $0.range(of: #"\b(?:19|20)\d{2}\b"#, options: .regularExpression) != nil }).count >= 4 {
                return true
            }
        }
        return false
    }

    /// The ordinary discovery path uses PJ. Apply the same checks without shortening the source.
    static func openAlexAbstract(_ inv: PJ) -> String? {
        guard case .obj = inv, let index = inv.any as? [String: [NSNumber]] else { return nil }
        return reconstructedAbstract(index)
    }

    private static func reconstructedAbstract(_ index: [String: [NSNumber]]) -> String? {
        let count = index.values.reduce(0) { $0 + $1.count }
        guard (1...32_000).contains(count) else { return nil }
        var words = [String](repeating: "", count: count), bytes = 0
        for (word, positions) in index {
            guard !word.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !positions.isEmpty else { return nil }
            for number in positions {
                bytes += word.utf8.count + 1
                guard bytes <= 256_000, !JSONKind.isBool(number), !CFNumberIsFloatType(number),
                      let i = number as? Int, words.indices.contains(i), words[i].isEmpty else { return nil }
                words[i] = word
            }
        }
        // Every position occurs exactly once, including repeated words. Do not prefix-truncate.
        // Very short footnotes and entire reviews can be indexed here as "abstracts".
        guard let text = cleanedAbstract(words.joined(separator: " ")),
              (250...4_000).contains(text.count), !hasCitationCluster(text) else { return nil }
        return text
    }

    static func verifiedPublisherAbstract(_ data: Data, doi: String, title: String) -> String? {
        let doi = FeedsCore.doiOf(doi), title = comparableTitle(title)
        guard doi.hasPrefix("10."), !title.isEmpty, !data.isEmpty, data.count <= 4_000_000 else { return nil }
        // Parse the landing page in memory. No web view, external requests or script execution.
        let flags = HTML_PARSE_NONET.rawValue | HTML_PARSE_NOERROR.rawValue | HTML_PARSE_NOWARNING.rawValue
        let doc = data.withUnsafeBytes { bytes in
            htmlReadMemory(bytes.bindMemory(to: CChar.self).baseAddress, Int32(bytes.count), nil, "UTF-8", Int32(flags))
        }
        guard let doc else { return nil }
        defer { xmlFreeDoc(doc) }
        var page = PublisherPageMetadata(doi: doi, title: title)
        page.collect(xmlDocGetRootElement(doc))
        return page.result
    }

    private struct PublisherPageMetadata {
        let doi: String, title: String
        var pageDOIs = Set<String>(), titles = Set<String>()
        var pageDescriptions = Set<String>(), graphDescriptions = Set<String>()
        var metadata = Set<String>(), structured = Set<String>(), sections = Set<String>()

        var result: String? {
            guard pageDOIs.isSubset(of: [doi]), titles.isSubset(of: [title]) else { return nil }
            // A JSON-LD article has to identify itself. HTML fields require page-level evidence.
            var candidates = structured
            if pageDOIs.contains(doi), titles.contains(title) {
                if doi.hasPrefix("10.1007/"), pageDescriptions.count == 1, graphDescriptions == pageDescriptions {
                    candidates.formUnion(pageDescriptions)
                }
                candidates.formUnion(metadata)
                candidates.formUnion(sections)
            }
            return candidates.count == 1 ? candidates.first : nil
        }

        private func attr(_ node: xmlNodePtr, _ name: String) -> String {
            guard let value = xmlGetProp(node, name) else { return "" }
            defer { xmlFree(value) }
            return String(cString: value).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        mutating func collect(_ start: xmlNodePtr?, depth: Int = 0) {
            guard depth < 128 else { return }
            var cursor = start
            while let node = cursor {
                cursor = node.pointee.next
                guard node.pointee.type == XML_ELEMENT_NODE else { continue }
                let tag = String(cString: node.pointee.name)
                switch tag {
                case "meta":
                    let name = attr(node, "name")
                    addMeta((name.isEmpty ? attr(node, "property") : name).lowercased(), attr(node, "content"))
                case "script":
                    if attr(node, "type").lowercased() == "application/ld+json", let value = xmlNodeGetContent(node) {
                        defer { xmlFree(value) }
                        let json = String(cString: value)
                        if json.utf8.count <= 512_000, let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8)) {
                            addSchema(obj)
                        }
                    }
                case "aside", "nav", "footer", "template", "noscript", "style": continue
                default:
                    if ["section", "div", "p", "article"].contains(tag) {
                        let names = Set((attr(node, "id") + " " + attr(node, "class")).lowercased().split(whereSeparator: \.isWhitespace))
                        if !names.isDisjoint(with: ["related", "recommendations", "references", "related-articles"]) { continue }
                        if !names.isDisjoint(with: ["abstract", "abstractsection", "abstract-section", "article-section__abstract", "abstract-content", "abstracttext"]) ||
                            attr(node, "itemprop").lowercased() == "abstract" || attr(node, "data-title").lowercased() == "abstract" {
                            var text = ""
                            sectionText(node.pointee.children, into: &text)
                            if let value = cleanedAbstract(text) { sections.insert(value) }
                            continue
                        }
                    }
                    collect(node.pointee.children, depth: depth + 1)
                }
            }
        }

        private func sectionText(_ start: xmlNodePtr?, into text: inout String) {
            var cursor = start
            while let node = cursor {
                cursor = node.pointee.next
                if node.pointee.type == XML_TEXT_NODE, let content = node.pointee.content {
                    text += String(cString: content)
                } else if node.pointee.type == XML_ELEMENT_NODE {
                    let name = String(cString: node.pointee.name)
                    guard !["script", "style", "button", "aside", "nav", "figure", "svg", "template"].contains(name) else { continue }
                    if ["div", "section", "p"].contains(name) {
                        let tokens = attr(node, "class").lowercased().split(whereSeparator: \.isWhitespace)
                        if !Set(tokens).isDisjoint(with: ["keywords", "keyword", "author-info", "author-bio", "references", "related-articles", "copyright"]) { continue }
                    }
                    if name.hasPrefix("h"), let value = xmlNodeGetContent(node) {
                        defer { xmlFree(value) }
                        if comparableTitle(String(cString: value)) == "abstract" { continue }
                    }
                    let block = ["p", "br", "div", "section", "li", "h1", "h2", "h3", "h4", "h5", "h6"].contains(name)
                    if block { text += " " }
                    sectionText(node.pointee.children, into: &text)
                    if block { text += " " }
                }
            }
        }

        private mutating func addMeta(_ name: String, _ value: String) {
            guard !value.isEmpty else { return }
            switch name {
            case "citation_doi", "dc.identifier.doi", "prism.doi", "dc.identifier", "dcterms.identifier":
                let key = FeedsCore.doiOf(value)
                if key.hasPrefix("10.") { pageDOIs.insert(key) }
            case "citation_title", "dc.title", "dcterms.title": titles.insert(comparableTitle(value))
            case "citation_abstract", "dc.abstract", "dcterms.abstract":
                if let abstract = cleanedAbstract(value) { metadata.insert(abstract) }
            case "dc.description", "dcterms.description":
                if value.lowercased().hasPrefix("abstract:"), let abstract = cleanedAbstract(value) { metadata.insert(abstract) }
                else if let text = cleanedAbstract(value,minimumLength:250) { pageDescriptions.insert(text) }
            case "og:description":
                if let text = cleanedAbstract(value,minimumLength:250) { graphDescriptions.insert(text) }
            default: break
            }
        }

        private mutating func addSchema(_ obj: Any) {
            let roots = obj as? [[String: Any]] ?? [obj as? [String: Any] ?? [:]]
            for root in roots {
                for item in [root] + (root["@graph"] as? [[String: Any]] ?? []) {
                    let types = item["@type"] as? [String] ?? [item["@type"] as? String ?? ""]
                    guard types.contains(where: { ["ScholarlyArticle", "MedicalScholarlyArticle", "Article"].contains($0) }),
                          let heading = (item["headline"] ?? item["name"]) as? String,
                          comparableTitle(heading) == title,
                          let abstract = cleanedAbstract(item["abstract"] as? String ?? "") else { continue }
                    let ids = ["identifier", "doi", "@id", "sameAs", "url"].compactMap { item[$0] }
                    let values = ids.flatMap { $0 as? [Any] ?? [$0] }.compactMap {
                        ($0 as? String) ?? (($0 as? [String: Any])?["value"] as? String)
                    }
                    let dois = Set(values.map(FeedsCore.doiOf).filter { $0.hasPrefix("10.") })
                    if dois == [doi] { structured.insert(abstract) }
                }
            }
        }
    }
}
