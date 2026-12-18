import Foundation

/// Swift port of paperlib_helpers/export.py. An original citation.bib wins verbatim.
enum PaperCitationExporter {
    private static let lane = FileWork()
    struct Author { var family: String; var given: String }
    private static let particles: Set<String> = ["van", "von", "de", "der", "den", "del", "della", "di", "da", "dos", "das", "la", "le", "du", "des", "ter", "ten", "af", "av", "zu", "zur"]
    private static let organizations = "Foundation|Institute|Office|Center|Centre|Council|Association|University|Department|Committee|Ministry|Agency|Commission|Bureau|Administration|Society|Press|Program|Programme|Initiative|Consortium|Laboratory|College|School|Parliament|Congress|Government"
    static func text(_ paper: LibraryPaper, format: String, directory: URL? = nil) async throws -> String {
        await lane.withAccess {
            let root = directory ?? paper.directory
            let bibURL = root.appendingPathComponent("citation.bib")
            let bib = (try? await LibraryFiles.read(bibURL)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
            if format == "bibtex", let entry = firstEntry(bib) { return entry + "\n" }
            var meta: [String: Any] = ["title": paper.title, "authors": paper.authors, "year": paper.year, "journal": paper.journal, "type": paper.type]
            if let data = try? await LibraryFiles.read(root.appendingPathComponent("meta.json")),
               let loaded = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { meta = loaded }
            var summaryAuthors = ""
            if let data = try? await LibraryFiles.read(root.appendingPathComponent("summary.json")),
               let loaded = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { summaryAuthors = first(loaded, ["authors"]) }
            return formatted(id: paper.id, format: format, meta: meta, bib: bib, summaryAuthors: summaryAuthors)
        }
    }
    // The reading panel already has a bounded offline snapshot. Avoid a second round of file-provider reads.
    static func formatted(id: String, format: String, meta: [String: Any], bib: String, summaryAuthors: String) -> String {
        if format == "bibtex", let entry = firstEntry(bib) { return entry + "\n" }
        let rawBibAuthors = capture("author\\s*=\\s*\\{(.*?)\\}", in: firstEntry(bib) ?? "", options: [.dotMatchesLineSeparators])
        let bibCount = rawBibAuthors.isEmpty ? nil : split(rawBibAuthors, "\\s+and\\s+").count
        let authors = parseAuthors(meta["authors"], type: first(meta, ["type"]), bibCount: bibCount, summary: summaryAuthors)
        return format == "bibtex" ? bibtex(meta, id: id, authors: authors) : apa(meta, id: id, authors: authors)
    }
    static func firstEntry(_ text: String) -> String? {
        guard let start = text.firstIndex(of: "@") else { return nil }
        var depth = 0
        for index in text[start...].indices {
            if text[index] == "{" { depth += 1 }
            if text[index] == "}" { depth -= 1; if depth == 0 { return String(text[start...index]) } }
        }
        return nil
    }
    private static func clean(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
    private static func matches(_ pattern: String, _ value: String) -> Bool { value.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil }
    private static func capture(_ pattern: String, in text: String, options: NSRegularExpression.Options = []) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options),
              let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)), m.numberOfRanges > 1,
              let r = Range(m.range(at: 1), in: text) else { return "" }
        return String(text[r])
    }
    private static func split(_ text: String, _ pattern: String) -> [String] {
        let marker = "\u{001f}"
        return text.replacingOccurrences(of: pattern, with: marker, options: [.regularExpression, .caseInsensitive])
            .components(separatedBy: marker).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
    private static func natural(_ text: String) -> Author {
        let parts = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard parts.count > 1 else { return Author(family: text, given: "") }
        var index = parts.count - 1
        while index > 0 && particles.contains(parts[index - 1].lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "'"))) { index -= 1 }
        return Author(family: parts[index...].joined(separator: " "), given: parts[..<index].joined(separator: " "))
    }
    private static func segment(_ text: String) -> Author {
        let t = clean(text).trimmingCharacters(in: CharacterSet(charactersIn: " ,;"))
        if let comma = t.firstIndex(of: ",") { return Author(family: String(t[..<comma]).trimmingCharacters(in: .whitespaces), given: String(t[t.index(after: comma)...]).trimmingCharacters(in: .whitespaces)) }
        return natural(t)
    }
    private static func initials(_ text: String) -> Bool {
        text.contains(".") && !text.isEmpty && split(text, "[\\s\\-–]+").allSatisfy { matches("^[A-Za-z]{1,3}\\.?$", $0) }
    }
    static func parseAuthors(_ raw: Any?, type: String, bibCount: Int?, summary: String = "") -> [Author] {
        if let names = raw as? [String] { return names.filter { !clean($0).isEmpty }.map(segment) }
        let text = clean((raw as? String ?? "").replacingOccurrences(of: "’", with: "'")).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !text.isEmpty else { return [] }
        if matches("\\b(?:" + organizations + ")\\b", text), !text.contains(","), !matches("\\b[A-Za-z]\\.", text) {
            let parts = split(text, "\\s*(?:;|\\band\\b|&)\\s*")
            if parts.count < 2 || parts.contains(where: { matches("^(?:" + organizations + ")$", $0) }) { return [Author(family: text, given: "")] }
            return parts.map { Author(family: $0, given: "") }
        }
        if text.contains(";") { return split(text, ";").map(segment) }
        if matches("\\s+(?:and|&)\\s+", text) {
            return split(text, "\\s+(?:and|&)\\s+").flatMap { part in
                let tokens = split(part, ",")
                if tokens.count >= 2 && tokens.allSatisfy({ $0.split(separator: " ").count == 1 }) { return tokens.map { Author(family: $0, given: "") } }
                return [segment(part)]
            }
        }
        guard text.contains(",") else { return [segment(text)] }
        let tokens = split(text, ",")
        if tokens.count.isMultiple(of: 2), stride(from: 1, to: tokens.count, by: 2).allSatisfy({ initials(tokens[$0]) }) {
            return stride(from: 0, to: tokens.count, by: 2).map { Author(family: tokens[$0], given: tokens[$0 + 1]) }
        }
        if tokens.allSatisfy({ $0.split(separator: " ").count == 1 }) {
            if let bibCount {
                return bibCount == 1 ? [Author(family: tokens[0], given: tokens.dropFirst().joined(separator: " "))] : tokens.map { Author(family: $0, given: "") }
            }
            if !summary.isEmpty {
                let parsed = parseAuthors(summary, type: type, bibCount: nil)
                if parsed.count == 1 || (!parsed.isEmpty && parsed.allSatisfy({ !$0.given.isEmpty })) { return parsed }
            }
            if tokens.count == 2 && (initials(tokens[1]) || ["book", "book_chapter"].contains(type)) { return [Author(family: tokens[0], given: tokens[1])] }
            return tokens.map { Author(family: $0, given: "") }
        }
        return tokens.map(natural)
    }
    private static func first(_ meta: [String: Any], _ keys: [String]) -> String {
        for key in keys {
            if let value = meta[key] as? String, !value.trimmingCharacters(in: .whitespaces).isEmpty { return value.trimmingCharacters(in: .whitespaces) }
            if let value = meta[key] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() { return value.stringValue }
        }; return ""
    }
    private static func year(_ value: Any?) -> String { capture("(1[5-9]\\d{2}|20\\d{2})", in: value.map { String(describing: $0) } ?? "") }
    private static func doi(_ value: Any?) -> String { (value as? String ?? "").trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "^(?:https?://(?:dx\\.)?doi\\.org/|doi:\\s*)", with: "", options: [.regularExpression, .caseInsensitive]) }
    static func apa(_ meta: [String: Any], id: String, authors: [Author]) -> String {
        let names = authors.map { author -> String in
            if author.family.isEmpty || author.given.isEmpty { return author.family + author.given }
            let given = author.given.split(whereSeparator: \.isWhitespace).map { part in
                part.split(separator: "-").compactMap { $0.first.map { String($0).uppercased() + "." } }.joined(separator: "-")
            }.joined(separator: " ")
            return author.family + ", " + given
        }.filter { !$0.isEmpty }
        let joined: String
        if names.count == 2 { joined = names[0] + (names.contains { $0.contains(",") } ? ", & " : " & ") + names[1] }
        else if names.count > 20 { joined = names.prefix(19).joined(separator: ", ") + ", ... " + names.last! }
        else if names.count > 2 { joined = names.dropLast().joined(separator: ", ") + ", & " + names.last! }
        else { joined = names.first ?? "" }
        let y = year(meta["year"]), title = first(meta, ["title", "title_en"])
        var t = title.isEmpty ? id : title
        if !matches("[.?!。！？]$", t) { t += "." }
        var result = [(joined.isEmpty ? "" : joined + " ") + "(" + (y.isEmpty ? "n.d." : y) + ").", t]
        var venue = first(meta, ["journal", "venue"])
        if !venue.isEmpty {
            let volume = first(meta, ["volume"]), issue = first(meta, ["issue", "number"]), pages = first(meta, ["pages"])
            if !volume.isEmpty { venue += ", " + volume; if !issue.isEmpty { venue += "(" + issue + ")" } }
            if !pages.isEmpty { venue += ", " + pages }; if !venue.hasSuffix(".") { venue += "." }; result.append(venue)
        } else { let publisher = first(meta, ["publisher", "institution"]); if !publisher.isEmpty { result.append(publisher + (publisher.hasSuffix(".") ? "" : ".")) } }
        let d = doi(meta["doi"]); if !d.isEmpty { result.append("https://doi.org/" + d) }; return result.joined(separator: " ")
    }
    static func bibtex(_ meta: [String: Any], id: String, authors: [Author]) -> String {
        let kinds = ["journal_article":"article", "article":"article", "book":"book", "book_chapter":"incollection"]
        let kind = kinds[first(meta, ["type"]).lowercased()] ?? "misc", y = year(meta["year"])
        let family = authors.first?.family.split(separator: " ").last.map(String.init) ?? ""
        let fallback = id.split(separator: "_").dropFirst().first.map(String.init) ?? "paper"
        var last = family.replacingOccurrences(of: "[^A-Za-z0-9]", with: "", options: .regularExpression)
        if last.isEmpty { last = fallback.replacingOccurrences(of: "[^A-Za-z0-9]", with: "", options: .regularExpression) }
        var fields: [(String, String)] = []
        func field(_ key: String, _ value: String) { if !value.isEmpty { fields.append((key, value)) } }
        field("title", first(meta, ["title", "title_en"]))
        field("author", authors.map { $0.given.isEmpty ? $0.family : ($0.family.isEmpty ? $0.given : $0.family + ", " + $0.given) }.filter { !$0.isEmpty }.joined(separator: " and "))
        field(kind == "incollection" ? "booktitle" : kind == "book" ? "publisher" : "journal", first(meta, ["journal", "venue"]))
        if ["book", "incollection"].contains(kind) { field("publisher", first(meta, ["publisher"])) }
        field("volume", first(meta, ["volume"])); field("number", first(meta, ["issue", "number"])); field("pages", first(meta, ["pages"])); field("doi", doi(meta["doi"])); field("year", y)
        let body = fields.map { key, raw -> String in
            var value = clean(raw)
            if value.filter({ $0 == "{" }).count != value.filter({ $0 == "}" }).count { value = value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "{", with: "\\{").replacingOccurrences(of: "}", with: "\\}") }
            return "  \(key) = {\(value)}"
        }.joined(separator: ",\n")
        return "@\(kind){\(last)_\(y.isEmpty ? "n.d." : y),\n\(body)\n}\n"
    }
}
