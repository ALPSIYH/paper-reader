import Foundation
import CryptoKit
import PDFKit
import Vision

/// One conversion per worker. Only the original PDF and validated, page-scoped
/// text are sources of English. The translation service never supplies that text.
final class NativePDF {
    typealias Progress = (_ stage: String, _ i: Int, _ total: Int, _ scan: Bool) throws -> Void
    struct Source: Codable {
        var blocks: [ReadingBlock]
        let pages: Int
        var warnings: [String]
        var images: [Int: String] = [:]
    }
    let app: CoreApp
    let pdf: URL
    let digest: String
    let progress: Progress
    let cache: URL
    let fm = FileManager.default
    var scan = false
    // A single job owns this instance. Report only its own billable responses,
    // including unsuccessful validation; a cache hit never enters these hooks.
    var onUsage: (@Sendable (ReaderPDFUsage) -> Void)?
    func account(_ p: LLMProvider, _ usage: PJ) {
        guard let onUsage else { return }
        let n = LLMClient.counts(p, usage)
        onUsage(.init(service: p.id, input: n.prompt, cached: n.cached, output: n.completion))
    }
    var fake: Bool { app.dev && JobsLLM.fake(app) }

    init(_ app: CoreApp, _ path: String, _ progress: @escaping Progress) throws {
        self.app = app
        self.pdf = URL(fileURLWithPath: path)
        self.progress = progress
        digest = try Self.hash(pdf)
        let scope = app.dev && JobsLLM.fake(app) ? "fixture" : "live"
        cache = app.dataDir.appendingPathComponent("conversion/v2/\(scope)/\(digest)", isDirectory: true)
    }

    static func hash(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var h = SHA256()
        while let d = try file.read(upToCount: 512 * 1024), !d.isEmpty { h.update(data: d) }
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func verifySource() throws {
        guard try Self.hash(pdf) == digest else { throw ApiError(409, "处理时原 PDF 已改变，请重试。") }
    }

    func document() throws -> PDFDocument {
        guard let d = PDFDocument(url: pdf), d.pageCount > 0, !d.isLocked else {
            throw ApiError(409, "无法打开 PDF。请检查文件是否完整、已下载并解除密码保护。")
        }
        return d
    }

    static func preflight(_ app: CoreApp, _ task: LLMTask, _ name: String) throws {
        if app.dev && JobsLLM.fake(app) { return }
        try JobsLLM.requirePaid(app, name)
        let registry = LLMRegistry.shared(app)
        let p: LLMProvider
        if task.isChat { p = registry.provider(for: task) }
        else if let pair = registry.endpoint(task) { p = pair.provider }
        else { throw ApiError(409, "尚未设置\(name)所需的服务。") }
        guard registry.configured(p) else {
            throw ApiError(409, "需要先设置 \(p.name) 密钥（设置 › 密钥与用量）", ["need_key": true])
        }
    }

    func raw() throws -> [PJ] {
        let doc = try document()
        return try (0..<doc.pageCount).map { i in
            try progress("extract", i + 1, doc.pageCount, false)
            guard let page = doc.page(at: i) else { throw ApiError(409, "无法读取第 \(i+1) 页。") }
            return PJ.obj([("page", .int(i+1)), ("text", .str(page.string ?? ""))])
        }
    }

    // The first line of a cover or a running head is not a bibliography.
    static func contextualize(_ input: [ReadingBlock], pages: Int) -> [ReadingBlock] {
        var output = input
        var cover = false
        for index in input.indices {
            let b = input[index]
            let h = b.original.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if ["references", "bibliography", "works cited"].contains(h) {
                cover = pages > 2 && b.page == 1
                if cover { output[index].kind = "metadata" }
            }
            if cover && b.kind == "reference" { output[index].kind = "paragraph" }
        }
        return output
    }

    func source(_ prepared: String?) throws -> Source {
        if let prepared {
            let folder = URL(fileURLWithPath: prepared).deletingLastPathComponent()
            let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: prepared))) as? [String: Any]
            if let stamp = saved?["pdf"] as? [String: Any], let expected = stamp["sha256"] as? String, expected != digest {
                throw ApiError(409, "PDF 已改变，不能套用旧原文。")
            }
            if let native = saved?["native"] {
                let src = try JSONDecoder().decode(Source.self, from: JSONSerialization.data(withJSONObject: native))
                guard src.pages > 0, !src.blocks.isEmpty, Set(src.blocks.map(\.id)).count == src.blocks.count,
                      src.blocks.allSatisfy({ $0.page > 0 && $0.page <= src.pages }) else {
                    throw ApiError(409, "原文记录不完整，请重新整理。")
                }
                return src
            }
            let pages = (saved?["info"] as? [String: Any])?["pages"] as? Int ?? 0
            return try Self.legacy(String(contentsOf: folder.appendingPathComponent(PaperDocs.preparedMD), encoding: .utf8), pages)
        }
        try progress("layout", 0, 1, false)
        var result: ReadingDocument.Result
        var warnings: [String] = []
        let doc = try document()
        // A page number or header can mask a full-page scan. Inspect sparse
        // pages locally before deciding whether online verification is needed.
        var supplemental: [Int: OCRPage] = [:]
        for i in 0..<doc.pageCount {
            guard let page = doc.page(at: i) else { throw ApiError(409, "无法打开第 \(i+1) 页。") }
            let nativeCount = ReaderOCRProof.alnum(page.string ?? "").count
            let file = cache.appendingPathComponent("checked-v3-page-\(i+1).json")
            if let data = try? Data(contentsOf: file), let old = try? JSONDecoder().decode(OCRPage.self, from: data),
               !old.lines.isEmpty, old.lines.allSatisfy({ $0.page == i+1 }) {
                supplemental[i+1] = old
                continue
            }
            guard nativeCount < 100 else { continue }
            try progress("layout", i, doc.pageCount, false)
            let ink = try autoreleasepool { try Self.bodyInk(page) }
            if ink < 0.001 && nativeCount <= 6 { continue }
            let reading = autoreleasepool { try? Self.local(page, i+1) }
            let n = reading?.lines.reduce(0) { $0 + ReaderOCRProof.alnum($1.text).count } ?? 0
            if ink > 0.025 && n < 40 && nativeCount < 40 {
                throw ApiError(409, "第 \(i+1) 页有较多图像，文字层和本机识别均不足以核对。请核查原页或换用清晰的 PDF 后重试。旧稿已保留。")
            }
            guard let local = reading else {
                warnings.append("第 \(i+1) 页文字较少，本机未识别出更多内容，请对照原页核查。")
                continue
            }
            guard n > nativeCount + 40, local.lines.count >= 3 else { continue }
            scan = true
            try fm.createDirectory(at: cache, withIntermediateDirectories: true)
            try progress("ocr", i, doc.pageCount, true)
            let checked = try onePage(page, i+1, detected: local)
            try JSONEncoder().encode(checked).write(to: file, options: .atomic)
            supplemental[i+1] = checked
        }
        scan = !supplemental.isEmpty
        if supplemental.isEmpty {
            do { result = try ReadingDocument.extractNative(pdfURL: pdf) }
            catch { throw ApiError(409, "无法提取正文，请检查扫描页并使用「文字识别」。\(error.localizedDescription)") }
        } else {
            var retained: [Int: [ReadingDocument.Line]] = [:]
            if supplemental.count != doc.pageCount {
                let hasNative = (1...doc.pageCount).contains { n in
                    supplemental[n] == nil && ReaderOCRProof.alnum(doc.page(at:n-1)?.string ?? "").count > 8
                }
                if hasNative {
                    do {
                        let native = try ReadingDocument.extractNative(pdfURL: pdf)
                        retained = Dictionary(grouping: native.contentLines, by: \.page)
                    } catch { throw ApiError(409, "混合版面提取失败，请先对整篇使用「文字识别」。") }
                }
            }
            var lines: [ReadingDocument.Line] = []
            for n in 1...doc.pageCount {
                lines += supplemental[n]?.lines ?? retained[n] ?? []
                if let warning = supplemental[n]?.warning { warnings.append(warning) }
            }
            result = try Self.ocrResult(lines: lines, pages: doc.pageCount, scanned: Set(supplemental.keys))
        }
        guard result.coverage == 1, !result.blocks.isEmpty else { throw ApiError(409, "正文覆盖检查没有通过，未生成阅读稿。") }
        try progress("metadata", 1, 1, scan)
        return Source(blocks: Self.contextualize(result.blocks, pages: result.pageCount), pages: result.pageCount, warnings: warnings + result.warnings)
    }

    // Older converters supplied the prepared English as Markdown alongside their JSON.
    static func legacy(_ markdown: String, _ count: Int) throws -> Source {
        var text = markdown.replacingOccurrences(of: "\r\n", with: "\n")
        if text.hasPrefix("---\n"), let end = text.range(of: "\n---\n") { text = String(text[end.upperBound...]) }
        var page = 1, blocks: [ReadingBlock] = []
        for item in text.components(separatedBy: "\n\n") {
            var value = item.trimmingCharacters(in: .whitespacesAndNewlines)
            if let r = value.range(of: #"^<!--\s*p:\s*[0-9]+\s*-->"#, options: .regularExpression) {
                page = max(1, Int(value[r].filter(\.isNumber)) ?? page)
                value = String(value[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard !value.isEmpty else { continue }
            let level = value.prefix(while: { $0 == "#" }).count
            let kind = level > 0 ? "heading" : value.hasPrefix("![") || value.hasPrefix("|") ? "metadata" : "paragraph"
            let clean = String(value.dropFirst(level)).trimmingCharacters(in: .whitespacesAndNewlines)
            blocks.append(ReadingBlock(id: "legacy-\(blocks.count)", page: page, original: clean, kind: kind, level: level))
        }
        guard !blocks.isEmpty else { throw ApiError(409, "保存的旧版原文为空，请重新整理。") }
        return Source(blocks: blocks, pages: max(count, blocks.map(\.page).max() ?? 1), warnings: [])
    }

    func prepare(in out: URL, existing: String? = nil, recognized: Source? = nil) throws -> Source {
        var src = try recognized ?? source(existing)
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        let assets = out.appendingPathComponent("assets", isDirectory: true)
        if let existing {
            let old = URL(fileURLWithPath: existing).deletingLastPathComponent().appendingPathComponent("assets")
            if fm.fileExists(atPath: old.path) {
                try fm.createDirectory(at: assets, withIntermediateDirectories: true)
                for file in try fm.contentsOfDirectory(at: old, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]) {
                    let v = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    if v.isRegularFile == true && v.isSymbolicLink != true {
                        try fm.copyItem(at: file, to: assets.appendingPathComponent(file.lastPathComponent))
                    }
                }
            }
        } else {
            let doc = try document()
            guard src.pages == doc.pageCount else { throw ApiError(409, "识别结果的页数与 PDF 不符。") }
            var pictures = Set(src.blocks.filter { ["table", "figure", "caption", "formula"].contains($0.kind) }.map(\.page))
            let pages = Set(src.blocks.map(\.page))
            for n in 1...doc.pageCount where !pages.contains(n) && ReaderOCRProof.alnum(doc.page(at: n-1)?.string ?? "").count < 100 {
                pictures.insert(n)
                src.warnings.append("第 \(n) 页正文未提取，已保留原页图像，请对照原 PDF。")
                src.blocks.append(ReadingBlock(id: "page-\(n)", page: n, original: "原始页面", kind: "figure"))
            }
            if !pictures.isEmpty {
                try fm.createDirectory(at: assets, withIntermediateDirectories: true)
                src.blocks = src.blocks.enumerated().sorted { ($0.element.page, $0.offset) < ($1.element.page, $1.offset) }.map(\.element)
                for page in pictures.sorted() {
                    try progress("metadata", page, src.pages, scan)
                    guard let p = doc.page(at: page - 1) else { throw ApiError(409, "无法保存第 \(page) 页图表。") }
                    let name = "p\(page).png"
                    try autoreleasepool { try Self.snapshot(p).write(to: assets.appendingPathComponent(name), options: .atomic) }
                    src.images[page] = name
                }
            }
        }
        try verifySource()
        let stamp: [String: Any] = ["name": pdf.lastPathComponent, "size": try pdf.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0, "sha256": digest]
        let json: [String: Any] = ["format": 2, "converter": "pdf_import Swift", "pdf": stamp,
            "info": ["pages": src.pages], "report": src.warnings, "at": CoreTime.nowISO(),
            "native": try JSONSerialization.jsonObject(with: JSONEncoder().encode(src))]
        try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]).write(to: out.appendingPathComponent(PaperDocs.preparedJSON), options: .atomic)
        try markdown(src, [:]).write(to: out.appendingPathComponent(PaperDocs.preparedMD), atomically: true, encoding: .utf8)
        return src
    }

    func markdown(_ source: Source, _ zh: [String: String]) -> String {
        let heading = source.blocks.first { $0.kind == "heading" && $0.level == 1 }
        let title = heading?.original ?? pdf.deletingPathExtension().lastPathComponent
        let cn = heading.flatMap { zh[$0.id] } ?? ""
        func quote(_ s: String) -> String { PJ.str(s).dumps(compact: true) }
        var lines = ["---", "source_pdf: \(quote(pdf.path))", "title: \(quote(title))", "title_zh: \(quote(cn))",
                     "pages: \(source.pages)", "converted_at: \(quote(CoreTime.nowISO()))", "converter: \"pdf_import Swift 1.2\"", "---",
                     "# " + title + (cn.isEmpty || cn == title ? "" : "｜" + cn), ""]
        var last = 0, added = Set<Int>()
        for b in source.blocks where b.id != heading?.id {
            if last != b.page { last = b.page; lines += ["<!-- p:\(last) -->", ""] }
            let translated = zh[b.id] ?? ""
            if b.kind == "heading" {
                lines += [String(repeating: "#", count: max(2, min(b.level, 4))) + " " + b.original + (translated.isEmpty ? "" : "｜" + translated), ""]
            } else {
                lines += [b.original, ""]
                if !translated.isEmpty && b.original != translated { lines += [translated, ""] }
            }
            if let image = source.images[b.page], ["table", "figure", "caption", "formula"].contains(b.kind), added.insert(b.page).inserted {
                lines += ["![第 \(b.page) 页原图](assets/\(image))", ""]
            }
        }
        return lines.joined(separator: "\n")
    }
}
