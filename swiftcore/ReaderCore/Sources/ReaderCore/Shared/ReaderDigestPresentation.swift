import Foundation

actor ReaderDigestPresentation {
    static let shared = ReaderDigestPresentation()
    let root: URL
    init(root: URL = ReaderPaths.support.appendingPathComponent("DigestPresentation", isDirectory: true)) { self.root = root }
    nonisolated static func quote(_ raw: String, page: Int?) -> (en: String, zh: String?, page: Int?) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines), number = page
        if let match = ReaderDigestService.matches("[（(]\\s*p\\.?\\s*(\\d+)\\s*[）)]\\s*$", text).first {
            let ns = text as NSString
            number = number ?? Int(ns.substring(with: match.range(at: 1)))
            text = ns.substring(to: match.range.location).trimmingCharacters(in: .whitespaces)
        }
        if text.hasPrefix("「") { text.removeFirst() }; if text.hasSuffix("」") { text.removeLast() }
        func chinese(_ value: String) -> Bool {
            var cjk = 0, latin = 0
            for u in value.unicodeScalars { if (0x3400...0x9fff).contains(u.value) { cjk += 1 } else if u.properties.isAlphabetic { latin += 1 } }
            return cjk > 0 && Double(cjk) >= Double(cjk + latin) * 0.3
        }
        for separator in ["｜", " | "] {
            if let range = text.range(of: separator) {
                let a = String(text[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                let b = String(text[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                if chinese(b) && !chinese(a) { return (a, b, number) }
                if chinese(a) && !chinese(b) { return (b, a, number) }
            }
        }
        return chinese(text) ? ("", text, number) : (text, nil, number)
    }
    nonisolated static func markdown(_ digest: ReaderDigestDocument) -> String {
        var text = "# " + digest.title + (digest.title_zh.isEmpty ? "" : "｜" + digest.title_zh) + "\n\n"
        if let o = digest.overview {
            text += "## 概览\n\n"
            let rows: [(String, [String])] = [("研究问题", [o.question]), ("核心论点", [o.argument]),
                ("资料与方法", [o.design.data, o.design.method]), ("主要发现", o.findings), ("贡献", [o.contribution]), ("局限", [o.limits])]
            for (name, values) in rows {
                let kept = values.filter { !$0.isEmpty }; guard !kept.isEmpty else { continue }
                text += "### \(name)\n\n" + kept.joined(separator: "\n\n") + "\n\n"
            }
        }
        for chapter in digest.chapters {
            text += "## " + chapter.en + (chapter.zh.isEmpty ? "" : "｜" + chapter.zh) + "\n\n" + chapter.body + "\n\n"
        }
        if !digest.claims.isEmpty {
            text += "## 关键论断\n\n"
            for claim in digest.claims {
                let q = quote(claim.quote, page: claim.page)
                if let page = q.page { text += "<!-- p:\(page) -->\n\n" }
                let chinese = q.zh ?? claim.claim
                if !chinese.isEmpty { text += chinese + "\n\n" }
                if !q.en.isEmpty { text += "> " + q.en.replacingOccurrences(of: "\n", with: "\n> ") + (q.page.map { "（p.\($0)）" } ?? "") + "\n\n" }
            }
        }
        return text
    }
    func prepare(_ digest: ReaderDigestDocument, paperID: String) throws -> URL {
        try ReaderPaths.create(root)
        let destination = root.appendingPathComponent(ReaderDigest.sha256(paperID) + ".md")
        try Data(Self.markdown(digest).utf8).write(to: destination, options: .atomic)
        return destination
    }
}
