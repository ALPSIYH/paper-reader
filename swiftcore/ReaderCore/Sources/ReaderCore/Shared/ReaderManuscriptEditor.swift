import Foundation

/// Mirrors desktop POST /docs/{id}/paragraph. Exact whole-paragraph ownership is
/// required; an ambiguous selection never modifies whichever occurrence is first.
actor ReaderManuscriptEditor {
    static let shared = ReaderManuscriptEditor()
    struct Result { var changed: Bool; var backupURL: URL? }
    func save(markdown: URL, oldTranslation: String, replacement: String,
              original: String? = nil, expectedDigest: String? = nil) throws -> Result {
        let new = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !new.isEmpty, new.range(of: "\\n[ \\t]*\\n", options: .regularExpression) == nil else {
            throw ReaderError.message("改后的一段不能是空的，也不能有空行")
        }
        let data = try Data(contentsOf: markdown)
        if let expectedDigest, ReaderDigest.sha256(data) != expectedDigest {
            throw ReaderError.message("阅读稿已经变化，请重新打开这段译文")
        }
        guard let raw = String(data: data, encoding: .utf8) else { throw ReaderError.message("阅读稿不是 UTF-8 文字") }
        func squash(_ text: String) -> String { text.filter { !$0.isWhitespace } }
        let want = squash(oldTranslation)
        if let original, squash(original) == want { throw ReaderError.message("选中的是原文，请选择对应的译文") }
        guard !want.isEmpty else { throw ReaderError.message("找不到要改的那一段") }
        let separator = try NSRegularExpression(pattern: "\\n[ \\t]*\\n+")
        let ns = raw as NSString
        let breaks = separator.matches(in: raw, range: NSRange(location: 0, length: ns.length))
        var start = 0, ranges: [NSRange] = []
        for m in breaks { ranges.append(NSRange(location: start, length: m.range.location - start)); start = NSMaxRange(m.range) }
        ranges.append(NSRange(location: start, length: ns.length - start))
        struct Match { var range: NSRange; var replacement: String }
        var hits = ranges.filter { squash(ns.substring(with: $0)) == want }.map { Match(range: $0, replacement: new) }
        // Suite translations are an explicit > **中文** block. Match the complete
        // displayed paragraph and retain the source file's quote-block format.
        let suite = try NSRegularExpression(pattern: "(?m)^>[ \\t]*\\*\\*(?:中文|中文表格|译文|譯文)\\*\\*[ \\t]*\\r?\\n(?:[ \\t]*\\r?\\n)*(?:>[^\\n]*(?:\\n|$))+")
        for match in suite.matches(in: raw, range: NSRange(location: 0, length: ns.length)) {
            let block = ns.substring(with: match.range), lines = block.components(separatedBy: "\n")
            let content = lines.dropFirst().map { $0.replacingOccurrences(of: "^>\\s?", with: "", options: .regularExpression) }.joined(separator: " ")
            if squash(ReaderSuiteMarkdown.line(content)) == want {
                let quoted = (lines.first ?? "> **中文**") + "\n>\n> " + new.replacingOccurrences(of: "\n", with: "\n> ") + (block.hasSuffix("\n") ? "\n" : "")
                hits.append(Match(range: match.range, replacement: quoted))
            }
        }
        guard hits.count == 1 else { throw ReaderError.message(hits.isEmpty ? "找不到要改的那一段" : "有不止一段和它一样，没法确定改哪一段") }
        if let original, !original.isEmpty {
            guard ranges.contains(where: { squash(ns.substring(with: $0)) == squash(original) }) else {
                throw ReaderError.message("原文与当前阅读稿不一致，请重新打开这一段")
            }
        }
        if want == squash(new) { return Result(changed: false, backupURL: nil) }
        let backup = markdown.appendingPathExtension("reader-backup-" + String(Int(Date().timeIntervalSince1970 * 1000)) + "-" + UUID().uuidString)
        try FileManager.default.copyItem(at: markdown, to: backup)
        let updated = ns.replacingCharacters(in: hits[0].range, with: hits[0].replacement)
        try Data(updated.utf8).write(to: markdown, options: .atomic)
        let prefix = markdown.lastPathComponent + ".reader-backup-"
        let backups = try FileManager.default.contentsOfDirectory(at: markdown.deletingLastPathComponent(), includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(prefix) }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        for obsolete in backups.dropLast(3) { try FileManager.default.removeItem(at: obsolete) }
        return Result(changed: true, backupURL: backup)
    }
}
