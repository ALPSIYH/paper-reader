import Foundation
import PDFKit
#if canImport(ReaderCore)
import class ReaderCore.ReaderSharedMedia
#endif


struct ReaderDigestDocument: Codable, Sendable {
    struct Chapter: Codable, Hashable, Sendable { var en: String; var zh: String; var body: String }
    struct Design: Codable, Hashable, Sendable { var data: String; var method: String }
    struct Overview: Codable, Hashable, Sendable {
        var question: String; var argument: String; var design: Design
        var findings: [String]; var contribution: String; var limits: String
    }
    struct Claim: Codable, Hashable, Sendable { var claim: String; var quote: String; var page: Int? }
    struct Synthesis: Codable, Sendable { var label: String; var items: [String] }
    var title = ""
    var title_zh = ""
    var chapters: [Chapter] = []
    var overview: Overview? = nil
    var claims: [Claim] = []
    var synthesis: [Synthesis] = []
    var softSections: [String] = []
    var failedSections: [String] = []

    static func decode(_ data: Data, claims claimData: Data? = nil) throws -> Self {
        guard let raw = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw ReaderError.message("速读稿格式不正确") }
        let value = raw["summary"] as? [String: Any] ?? raw
        var result = Self(); result.title = value["title"] as? String ?? ""; result.title_zh = value["title_zh"] as? String ?? ""
        func string(_ row: [String: Any], _ keys: [String]) -> String {
            keys.compactMap { row[$0] as? String }.first(where: { !$0.isEmpty }) ?? ""
        }
        for row in value["chapters"] as? [[String: Any]] ?? [] {
            let en = string(row, ["en", "title_en", "heading", "section", "title"])
            let zh = string(row, ["zh", "title_zh", "heading_zh"])
            let body = string(row, ["body", "summary", "text"])
            if !en.isEmpty || !zh.isEmpty || !body.isEmpty { result.chapters.append(.init(en: en, zh: zh, body: body)) }
        }
        if let overview = value["overview"] as? [String: Any] {
            let d = overview["design"] as? [String: Any] ?? [:]
            result.overview = .init(question: overview["question"] as? String ?? "", argument: overview["argument"] as? String ?? "",
                design: .init(data: d["data"] as? String ?? "", method: d["method"] as? String ?? ""),
                findings: (overview["findings"] as? [Any] ?? []).compactMap { $0 as? String }, contribution: overview["contribution"] as? String ?? "", limits: overview["limits"] as? String ?? "")
        }
        for row in value["synthesis"] as? [[String: Any]] ?? [] {
            result.synthesis.append(.init(label: row["label"] as? String ?? "", items: (row["items"] as? [Any] ?? []).compactMap { $0 as? String }))
        }
        let claimsObject: Any? = try claimData.map { try JSONSerialization.jsonObject(with: $0) }
        let rows = (claimsObject as? [String: Any])?["claims"] as? [[String: Any]] ?? claimsObject as? [[String: Any]]
            ?? raw["claims"] as? [[String: Any]] ?? []
        for row in rows {
            let claim = string(row, ["claim", "text", "statement", "claim_text"])
            let quote = string(row, ["verbatim_quote", "quote", "verbatim", "evidence_quote", "quotation"])
            if !claim.isEmpty || !quote.isEmpty { result.claims.append(.init(claim: claim, quote: quote, page: row["page"] as? Int ?? Int(row["page"] as? String ?? ""))) }
        }
        let provenance = value["_provenance"] as? [String: Any] ?? [:]
        result.softSections = (provenance["soft_sections"] as? [[String: Any]] ?? []).map { string($0, ["section"]) + "：" + string($0, ["err"]) }
        result.failedSections = (provenance["failed_sections"] as? [[String: Any]] ?? []).map { string($0, ["section"]) + "：" + string($0, ["err"]) }
        if result.softSections.isEmpty { result.softSections = value["softSections"] as? [String] ?? [] }
        if result.failedSections.isEmpty { result.failedSections = value["failedSections"] as? [String] ?? [] }
        return result
    }
}

struct ReaderDigestService {
    let client: DeepSeekClient
    let files: FileWork
    let root: URL
    let ocrRoot: URL
    init(client: DeepSeekClient = DeepSeekClient(), files: FileWork = FileWork(),
         root: URL = ReaderPaths.support.appendingPathComponent("Digests", isDirectory: true),
         ocrRoot: URL = ReaderPaths.support.appendingPathComponent("OCR", isDirectory: true)) {
        self.client = client; self.files = files; self.root = root; self.ocrRoot = ocrRoot
    }
    func folder(_ paperID: String) -> URL { root.appendingPathComponent(ReaderDigest.sha256(paperID), isDirectory: true) }
    func load(paper: PreparedPaper) async throws -> ReaderDigestDocument? {
        let local = folder(paper.id).appendingPathComponent("summary.json")
        return try await files.run {
            let directories = [paper.directory, paper.paper.directory]
            let source = ([local] + directories.map { $0.appendingPathComponent("summary.json") }).first {
                guard FileManager.default.fileExists(atPath: $0.path) else { return false }
                #if canImport(ReaderCore)
                if $0 == local { return ReaderSharedMedia.canDisplay($0, paper: paper.id, pdf: paper.pdf) }
                #endif
                return true
            }
            guard let source else { return nil }
            let claims = directories.map { $0.appendingPathComponent("claims.json") }.first { FileManager.default.fileExists(atPath: $0.path) }
            return try ReaderDigestDocument.decode(Data(contentsOf: source), claims: claims.map { try Data(contentsOf: $0) })
        }
    }
    typealias Progress = @Sendable (Double, String) async -> Void
    struct Unit: Codable { var name: String; var text: String }
    static func matches(_ pattern: String, _ text: String) -> [NSTextCheckingResult] {
        (try? NSRegularExpression(pattern: pattern).matches(in: text, range: NSRange(text.startIndex..., in: text))) ?? []
    }
    static func merge(_ units: [Unit]) -> [Unit] {
        var out: [Unit] = [], carry = ""
        for u in units {
            let text = carry.isEmpty ? u.text : carry + "\n\n" + u.text
            if text.filter({ !$0.isWhitespace }).count < 600 { carry = (!u.name.isEmpty && carry.isEmpty ? "[\(u.name)]\n" : "") + text; continue }
            out.append(.init(name: u.name, text: String(text.prefix(30_000)))); carry = ""
        }
        if !carry.isEmpty, !out.isEmpty { out[out.count - 1].text = String((out.last!.text + "\n\n" + carry).prefix(30_000)) }
        return out
    }
    static func split(_ text: String, backmatter: String) -> [Unit] {
        let parts = text.replacingOccurrences(of: "\n\\s*\n", with: "\n\n", options: .regularExpression).components(separatedBy: "\n\n")
        var units: [Unit] = [], name: String?, buffer: [String] = [], page: String?
        for raw in parts {
            let part = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let match = matches("^(#{1,6})\\s+([^\\n]+)$", part).first {
                if let name { units.append(.init(name: name, text: buffer.joined(separator: "\n\n"))) }
                let ns = part as NSString; let level = ns.substring(with: match.range(at: 1)).count
                name = level > 1 ? ns.substring(with: match.range(at: 2)) : nil
                buffer = level > 1 ? page.map { [$0] } ?? [] : []; continue
            }
            if !matches("^\\[\\[p\\.\\d+\\]\\]$", part).isEmpty { page = part }
            if name != nil { buffer.append(part) }
        }
        if let name { units.append(.init(name: name, text: buffer.joined(separator: "\n\n"))) }
        return merge(units.filter { matches(backmatter, $0.name).isEmpty })
    }
    static func validation(_ chapter: ReaderDigestDocument.Chapter, pages: Bool, prompts: ReaderServicePrompts) throws -> String? {
        let b = chapter.body.replacingOccurrences(of: "\t", with: "    "), n = chapter.body.count
        if chapter.en.trimmingCharacters(in: .whitespaces).isEmpty { return "en empty" }
        if b.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "body empty" }
        if b.contains("本节内容在 PDF 中未能定位") || b.contains("本節內容在 PDF 中未能定位") { return "body is placeholder" }
        for name in [chapter.en, chapter.zh] {
            let clean = name.replacingOccurrences(of: try prompts.text("NUMBER_PREFIX"), with: "", options: .regularExpression)
            let enPattern = try prompts.text("ADMIN_EN"), zhPattern = try prompts.text("ADMIN_ZH")
            if !matches(enPattern, clean).isEmpty || !matches(zhPattern, clean).isEmpty { return nil }
        }
        let bullets = matches("(?m)^( *)(?:[-*•]|\\d+[.、])\\s", b)
        if bullets.count < n / 200 { return "body \(n)字 → 需 ≥\(n / 200) 条 bullet" }
        let depth = bullets.map { $0.range(at: 1).length / 4 + 1 }.max() ?? 0
        if min(2, n / 400) >= 2 && depth < 2 { return "body 需嵌套深度 ≥2 级" }
        let need = n < 600 ? 0 : 1 + (n - 600) / 500
        let quotePattern = pages ? "「[^」]+」\\s*[（(]\\s*p\\.?\\s*\\d" : "「[^」]*[A-Za-z一-鿿][^」]*｜[^」]+」|「[^」]{12,}」"
        if matches(quotePattern, b).count < need { return "body 需 ≥\(need) 条逐字引用" }
        let ns = b as NSString
        for m in matches("(?ms)^    (?:[-*•]|\\d+[.、])\\s(.+?)(?=^    (?:[-*•]|\\d+[.、])\\s|^(?:[-*•]|\\d+[.、])\\s|\\z)", b) {
            let sub = ns.substring(with: m.range(at: 1))
            if matches("[（(]\\s*p\\.?\\s*\\d", sub).count >= 3 && matches("(?m)^        (?:[-*•]|\\d+[.、])\\s", sub).isEmpty { return "sub-bullet needs 3-level split" }
        }
        for q in matches("「([^」]+)」", b) {
            let quote = ns.substring(with: q.range(at: 1))
            if quote.filter({ $0.isASCII && $0.isLetter }).count <= 5 || quote.contains("｜") || !matches("[一-鿿]", quote).isEmpty { continue }
            let after = ns.substring(with: NSRange(location: NSMaxRange(q.range), length: min(30, ns.length - NSMaxRange(q.range))))
            if matches("[一-鿿]", after).isEmpty { return "English quote missing translation" }
        }
        return nil
    }
    /// 速读稿、概览找不到可用的正文：没有阅读稿，PDF 也抽不出够多的字。任务队列见到它会先排上阅读稿
    struct ReaderNeedsDraft: LocalizedError { var errorDescription: String? { "没有足够的可读全文；扫描件请先识别文字" } }
    func source(paper: PreparedPaper) async throws -> String { try await sourceInput(paper: paper).text }
    func sourceInput(paper: PreparedPaper) async throws -> (text: String, origin: String) {
        let common = try ReaderServicePrompts().text("COMMON_WORDS")
        let hash: String?
        if let pdf = paper.pdf { hash = try await PDFHashCache.shared.sha256(pdf) } else { hash = nil }
        let ocr = ocrRoot.appendingPathComponent((hash ?? "missing") + ".json")
        return try await files.run {
            var pages: [(Int, String)] = []
            for folder in [paper.directory, paper.paper.directory] {
                let file = folder.appendingPathComponent("papers_full.json")
                if FileManager.default.fileExists(atPath: file.path),
                   let object = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any], let raw = object["pages"] as? [[String: Any]] {
                    pages = raw.enumerated().map { ($0.element["page"] as? Int ?? $0.offset + 1, $0.element["text"] as? String ?? "") }; break
                }
            }
            if pages.isEmpty, let url = paper.pdf, let pdf = PDFDocument(url: url) {
                pages = (0..<pdf.pageCount).map { ($0 + 1, pdf.page(at: $0)?.string ?? "") }
            }
            let full = ReaderDigestSource.paged(pages)
            var currentDraft = paper.latestMarkdown
            #if canImport(ReaderCore)
            if let md = currentDraft, !ReaderSharedMedia.canDisplay(md, paper: paper.id, pdf: paper.pdf) { currentDraft = nil }
            #endif
            if let md = currentDraft {
                let draft = try ReaderDigestSource.draft(ReaderSuiteMarkdown.normalized(String(contentsOf: md, encoding: .utf8), filename: md.lastPathComponent))
                if draft.count >= 1500 { return (draft.contains("[[p.") ? draft : ReaderDigestSource.addPages(draft, pages: pages), "draft") }
            }
            if full.count >= 1500 && ReaderDigestSource.readable(pages, commonWords: common) { return (full, "extracted-pages") }
            if FileManager.default.fileExists(atPath: ocr.path),
               let object = try JSONSerialization.jsonObject(with: Data(contentsOf: ocr)) as? [String: Any],
               object["sourceHash"] as? String == hash, object["complete"] as? Bool == true, let rows = object["pages"] as? [[String: String]] {
                let recognized = ReaderDigestSource.paged(rows.map { (Int($0["page"] ?? "1") ?? 1, $0["text"] ?? "") })
                if recognized.count >= 1500 { return (recognized, "ocr") }
            }
            throw ReaderNeedsDraft()
        }
    }
    static func feedback(_ prompt: String, raw: String, why: String) -> String {
        prompt + "\n\n--- PREVIOUS OUTPUT (failed validation: \(why)) ---\n\(String(raw.prefix(8000)))\n\n--- INSTRUCTION ---\nReturn the FULL corrected JSON. Keep all other parts identical to the previous output; only fix the specific violation: \(why)."
    }
    struct Attempt { var value: [String: Any]?; var last: [String: Any]?; var why: String }
    func attempt(system: String, prompt: String, maxTokens: Int, operation: String = "summary", validate: ([String: Any]) throws -> String?) async throws -> Attempt {
        var raw = "", why = "", last: [String: Any]?
        for _ in 0..<3 {
            try Task.checkCancellation()
            do {
                raw = try await client.chatText(messages: [["role": "system", "content": system], ["role": "user", "content": raw.isEmpty || why.isEmpty ? prompt : Self.feedback(prompt, raw: raw, why: why)]], maxTokens: maxTokens, operation: operation)
                guard let first = raw.firstIndex(of: "{"), let lastBrace = raw.lastIndex(of: "}"), first < lastBrace,
                      let value = try? JSONSerialization.jsonObject(with: Data(raw[first...lastBrace].utf8)) as? [String: Any] else { why = "JSON parse error"; continue }
                last = value; why = try validate(value) ?? ""
                if why.isEmpty { return Attempt(value: value, last: value, why: "") }
            } catch { try Task.checkCancellation(); why = error.localizedDescription; raw = "" }
        }
        return Attempt(value: nil, last: last, why: why)
    }
    static func splitOutline(_ text: String, headings: [String], backmatter: String) -> [Unit] {
        let ns = text as NSString; var marks: [(Int, String)] = [], position = 0
        for heading in headings where !heading.isEmpty && matches(backmatter, heading).isEmpty {
            let pattern = "(?i)" + heading.split(whereSeparator: \.isWhitespace).map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: "\\s+")
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: text, range: NSRange(location: position, length: ns.length - position)) else { continue }
            marks.append((match.range.location, heading)); position = NSMaxRange(match.range)
        }
        guard marks.count >= 2 else { return [] }
        var end = ns.length
        let tail = ns.substring(from: marks.last!.0)
        if let m = matches("(?i)\\n\\s*(?:references|bibliography|works cited|参考文献|參考文獻)\\s*\\n", tail).first { end = marks.last!.0 + m.range.location }
        var units: [Unit] = []
        let lead = ns.substring(to: marks[0].0).trimmingCharacters(in: .whitespacesAndNewlines)
        if lead.filter({ !$0.isWhitespace }).count >= 1200 { units.append(.init(name: "Introduction", text: lead)) }
        for (i, mark) in marks.enumerated() {
            let stop = i + 1 < marks.count ? marks[i + 1].0 : end
            let before = ns.substring(to: mark.0), p = matches("\\[\\[p\\.(\\d+)\\]\\]", before).last
            let page = p.map { (before as NSString).substring(with: $0.range(at: 1)) }
            units.append(.init(name: mark.1, text: (page.map { "[[p.\($0)]]\n" } ?? "") + ns.substring(with: NSRange(location: mark.0, length: max(0, stop - mark.0))).trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        return merge(units)
    }
    func generate(paper: PreparedPaper, fresh: Bool = false, overviewOnly: Bool = false, progress: @escaping Progress = { _, _ in }) async throws -> URL {
        let prompts = try ReaderServicePrompts(), destination = folder(paper.id).appendingPathComponent("summary.json")
        #if canImport(ReaderCore)
        let originalPDFHash: String?
        if !overviewOnly, let pdf = paper.pdf { originalPDFHash = try? await PDFHashCache.shared.sha256(pdf) }
        else { originalPDFHash = nil }
        #endif
        var doc = try await load(paper: paper) ?? ReaderDigestDocument()
        doc.title = paper.paper.title
        var sourceOrigin = "existing-summary", sourceMode = "overview", hasPages = false
        var usedCheckpoint: URL?
        if !overviewOnly {
            let input = try await sourceInput(paper: paper), text = input.text
            sourceOrigin = input.origin; sourceMode = "per-section-fanout"
            var units = Self.split(text, backmatter: try prompts.text("BACKMATTER"))
            if units.count < 2 {
                sourceMode = "outline-fanout"
                await progress(0.02, "分出小节")
                let result = try await attempt(system: prompts.text("OUTLINE_SYSTEM"), prompt: String(text.prefix(80_000)), maxTokens: 2000) {
                    ($0["sections"] as? [Any])?.count ?? 0 >= 2 ? nil : "need >= 2 sections"
                }
                let headings = (result.value?["sections"] as? [[String: Any]] ?? []).compactMap { $0["heading"] as? String }
                units = Self.splitOutline(text, headings: headings, backmatter: try prompts.text("BACKMATTER"))
            }
            if units.count < 2 {
                sourceMode = "chunk-fanout"
                let chars = Array(text.prefix(80_000))
                units = Self.merge(stride(from: 0, to: chars.count, by: 12_000).enumerated().map { i, start in
                    .init(name: "Part \(i + 1)", text: String(chars[start..<min(start + 12_000, chars.count)]))
                })
                if units.isEmpty { units = [.init(name: "Full text", text: String(text.prefix(30_000)))] }
            }
            let total = units.count, pages = !Self.matches("\\[\\[p\\.\\d+\\]\\]", text).isEmpty
            let checkpoint = folder(paper.id).appendingPathComponent("sections-" + ReaderDigest.sha256(text) + ".json")
            usedCheckpoint = checkpoint; hasPages = pages
            var saved: SectionCheckpoint = try await files.run {
                if fresh && FileManager.default.fileExists(atPath: checkpoint.path) { try FileManager.default.removeItem(at: checkpoint) }
                guard FileManager.default.fileExists(atPath: checkpoint.path) else { return SectionCheckpoint() }
                return try JSONDecoder().decode(SectionCheckpoint.self, from: Data(contentsOf: checkpoint))
            }
            var completed = saved.chapters
            doc.softSections = saved.issues.keys.sorted().compactMap { saved.issues[$0] }; doc.failedSections = []
            // Three concurrent sections, matching desktop WORKERS. Persist each returned section.
            for base in stride(from: 0, to: total, by: 3) {
                try Task.checkCancellation()
                let pending = (base..<min(base + 3, total)).filter { completed[$0] == nil }
                try await withThrowingTaskGroup(of: (Int, ReaderDigestDocument.Chapter?, String?).self) { group in
                    for i in pending {
                        let unit = units[i]
                        group.addTask { let result = try await section(unit: unit, paper: paper, index: i, count: total, pages: pages, prompts: prompts); return (i, result.0, result.1) }
                    }
                    for try await (i, chapter, issue) in group {
                        if let chapter {
                            completed[i] = chapter
                            if let issue { saved.issues[i] = units[i].name + "：" + issue }
                        } else { doc.failedSections.append(units[i].name + "：" + (issue ?? "没有内容")) }
                        saved.chapters = completed
                        let snapshot = saved
                        try await files.run { try ReaderPaths.create(checkpoint.deletingLastPathComponent()); try JSONEncoder().encode(snapshot).write(to: checkpoint, options: .atomic) }
                    }
                }
                doc.softSections = saved.issues.keys.sorted().compactMap { saved.issues[$0] }
                await progress(0.1 + 0.65 * Double(completed.count) / Double(total), "逐节写摘要")
            }
            doc.chapters = completed.keys.sorted().compactMap { completed[$0] }
            guard doc.chapters.count >= min(2, total) else { throw ReaderError.message("生成速读稿失败：没有足够的可用小节") }
            await progress(0.8, "归纳综合")
            let entries = doc.chapters.map { "### \($0.en) ###\n\(String($0.body.prefix(2000)))" }.joined(separator: "\n\n")
            let prompt = try prompts.template(doc.title_zh.isEmpty ? "SYNTHESIS_TEMPLATE" : "SYNTHESIS_NO_TITLE_TEMPLATE", values: ["TITLE": doc.title, "TYPE": paper.paper.type.isEmpty ? "journal_article" : paper.paper.type,
                "TOTAL": String(doc.chapters.count), "ENTRIES": String(entries.prefix(60_000))])
            let result = try await attempt(system: prompts.text("SUMMARY_SYSTEM"), prompt: prompt, maxTokens: 3000) { object in
                guard let buckets = object["synthesis"] as? [[String: Any]], buckets.count == 3 else { return "synthesis must be 3 objects with label/items" }
                guard buckets.compactMap({ $0["label"] as? String }) == ["核心贡献", "关键发现", "方法亮点"] else { return "synthesis labels wrong" }
                for bucket in buckets where (bucket["items"] as? [Any] ?? []).compactMap({ $0 as? String }).allSatisfy({ $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) { return "synthesis items empty" }
                return nil
            }
            guard let value = result.value else { throw ReaderError.message("生成速读稿失败：三项综合没有写成（" + result.why + "）") }
            let synthesis = try ReaderDigestDocument.decode(JSONSerialization.data(withJSONObject: value))
            doc.synthesis = synthesis.synthesis.map { .init(label: $0.label, items: $0.items.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }) }
            if doc.title_zh.isEmpty { doc.title_zh = synthesis.title_zh }
        }
        guard !doc.chapters.isEmpty else { throw ReaderError.message("没有速读稿，请先生成速读稿") }
        await progress(0.9, "生成概览")
        if !overviewOnly { doc.overview = nil }
        do { doc.overview = try await makeOverview(doc, prompts: prompts) }
        catch { if overviewOnly || error is CancellationError { throw error }; doc.failedSections.append("概览：" + error.localizedDescription) }
        try Task.checkCancellation()
        let snapshot = doc, finalOrigin = sourceOrigin, finalMode = sourceMode, finalPages = hasPages, finalCheckpoint = usedCheckpoint
        try await files.run {
            try ReaderPaths.create(destination.deletingLastPathComponent())
            if FileManager.default.fileExists(atPath: destination.path) {
                let backup = destination.appendingPathExtension("reader-backup-" + String(Date().timeIntervalSince1970))
                try FileManager.default.copyItem(at: destination, to: backup)
            }
            var payload = try JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as! [String: Any]
            payload.removeValue(forKey: "softSections"); payload.removeValue(forKey: "failedSections")
            func issue(_ value: String) -> [String: String] {
                guard let separator = value.range(of: "：") else { return ["section": value, "err": value] }
                return ["section": String(value[..<separator.lowerBound]), "err": String(value[separator.upperBound...])]
            }
            payload["_provenance"] = ["generator": "wenxian-reader/si-summarize", "spec_version": "summarize-unified-2026-05-18",
                "generated_at": ISO8601DateFormatter().string(from: Date()), "n_sections_processed": snapshot.chapters.count,
                "paper_type": paper.paper.type.isEmpty ? "journal_article" : paper.paper.type,
                "source": finalOrigin, "mode": finalMode, "page_markers": finalPages,
                "soft_sections": snapshot.softSections.map(issue),
                "failed_sections": snapshot.failedSections.map(issue)]
            payload["authors"] = paper.paper.authors; payload["year"] = paper.paper.year; payload["journal"] = paper.paper.journal
            payload["tags"] = Array(paper.paper.tags.prefix(5))
            #if canImport(ReaderCore)
            if let originalPDFHash { payload["source_pdf_sha256"] = originalPDFHash }
            #endif
            let bytes = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
            #if canImport(ReaderCore)
            if let originalPDFHash {
                try ReaderSharedMedia.bindGeneratedDigest(bytes, at: destination, paper: paper.id, pdfHash: originalPDFHash)
            }
            #endif
            try bytes.write(to: destination, options: .atomic)
            if let finalCheckpoint, FileManager.default.fileExists(atPath: finalCheckpoint.path) { try FileManager.default.removeItem(at: finalCheckpoint) }
            let backups = try FileManager.default.contentsOfDirectory(at: destination.deletingLastPathComponent(), includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix("summary.json.reader-backup-") }.sorted { $0.lastPathComponent > $1.lastPathComponent }
            for backup in backups.dropFirst(2) { try FileManager.default.removeItem(at: backup) }
        }
        await progress(1, "速读稿已生成"); return destination
    }
    private func section(unit: Unit, paper: PreparedPaper, index: Int, count: Int, pages: Bool, prompts: ReaderServicePrompts) async throws -> (ReaderDigestDocument.Chapter?, String?) {
        let lo = Int(min(600, max(250, Double(unit.text.count) * 0.08)) / 50) * 50
        let hi = Int(min(1000, max(Double(lo + 200), Double(unit.text.count) * 0.18)) / 50) * 50
        let original = try prompts.template(pages ? "SECTION_TEMPLATE" : "SECTION_NO_PAGE_TEMPLATE", values: ["TYPE": paper.paper.type.isEmpty ? "journal_article" : paper.paper.type,
            "TITLE": paper.paper.title, "AUTHORS": paper.paper.authors, "YEAR": paper.paper.year, "INDEX": String(index + 1), "TOTAL": String(count),
            "SECTION": unit.name, "TEXT": unit.text.replacingOccurrences(of: "\\[\\[p\\.(\\d+)\\]\\]", with: "### page $1 ###", options: .regularExpression), "CHARS": String(unit.text.count), "LOW": String(lo), "HIGH": String(hi), "CAP": String(hi + 200)])
        let result = try await attempt(system: prompts.text("SUMMARY_SYSTEM"), prompt: original, maxTokens: 6000) { object in
            for key in ["en", "zh", "body"] where object[key] == nil { return "missing key: \(key)" }
            guard let en = object["en"] as? String, !en.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "en empty" }
            guard let zh = object["zh"] as? String else { return "zh not str" }
            guard let body = object["body"] as? String else { return "body empty" }
            if let why = try Self.validation(.init(en: en, zh: zh, body: body), pages: pages, prompts: prompts) { return why }
            let cap = max(1400, hi + 500)
            return body.count > cap ? "body \(body.count)字 太长,压缩到 \(cap - 400) 字以内(删掉重复与解释性的话,保留论点、证据与逐字引用)" : nil
        }
        guard let object = result.value ?? result.last, let body = object["body"] as? String,
              result.value != nil || body.trimmingCharacters(in: .whitespacesAndNewlines).count >= 120 else { return (nil, result.why) }
        let en = (object["en"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? unit.name
        let normalized = body.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\t", with: "    ")
            .replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
        return (.init(en: en.trimmingCharacters(in: .whitespacesAndNewlines), zh: (object["zh"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines), body: normalized), result.value == nil ? result.why : nil)
    }
    struct SectionCheckpoint: Codable { var chapters: [Int: ReaderDigestDocument.Chapter] = [:]; var issues: [Int: String] = [:] }
    private func makeOverview(_ doc: ReaderDigestDocument, prompts: ReaderServicePrompts) async throws -> ReaderDigestDocument.Overview {
        let entries = doc.chapters.map { "### \($0.zh.isEmpty ? $0.en : $0.zh) ###\n\(String($0.body.prefix(2000)))" }.joined(separator: "\n\n")
        let result = try await attempt(system: prompts.text("OVERVIEW_SYSTEM"), prompt: String(("题名：\(doc.title)\n\n各小节的摘要：\n\n" + entries).prefix(60_000)), maxTokens: 900, operation: "overview") { object in
            for key in ["question", "argument", "contribution"] where (object[key] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "overview.\(key) empty" }
            if (object["findings"] as? [Any] ?? []).compactMap({ $0 as? String }).allSatisfy({ $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) { return "overview.findings empty" }
            return nil
        }
        guard let value = result.value,
              var overview = try ReaderDigestDocument.decode(JSONSerialization.data(withJSONObject: ["overview": value])).overview else {
            throw ReaderError.message("概览没有生成：" + result.why)
        }
        overview.question = overview.question.trimmingCharacters(in: .whitespacesAndNewlines)
        overview.argument = overview.argument.trimmingCharacters(in: .whitespacesAndNewlines)
        overview.contribution = overview.contribution.trimmingCharacters(in: .whitespacesAndNewlines)
        overview.limits = overview.limits.trimmingCharacters(in: .whitespacesAndNewlines)
        overview.design.data = overview.design.data.trimmingCharacters(in: .whitespacesAndNewlines)
        overview.design.method = overview.design.method.trimmingCharacters(in: .whitespacesAndNewlines)
        overview.findings = overview.findings.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        overview.findings = Array(overview.findings.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.prefix(3))
        return overview
    }
}
