import Foundation

/// Explicit local decisions create another manuscript/report pair; they never certify an unfinished API review.
enum ReadingReviewActions {
    enum Action {
        case edit(translation: String, note: String)
        case acceptCurrent(note: String)
        case sourceOnly(note: String)
        case acknowledge(note: String)
    }

    private static let fileWork = FileWork()

    static func apply(_ action: Action, itemID: String, paper: PreparedPaper, markdown: URL) async throws -> URL {
        guard let pdf = paper.pdf else { throw ReaderError.message("缺少原 PDF，无法核验这份稿的对应记录。") }
        let sourceHash = try await PDFHashCache.shared.sha256(pdf)
        return try await fileWork.run {
            try applyLocally(action, itemID: itemID, paper: paper, markdown: markdown, sourceHash: sourceHash)
        }
    }

    private static func applyLocally(_ action: Action, itemID: String, paper: PreparedPaper,
                                     markdown: URL, sourceHash: String) throws -> URL {
        let originalBytes = try Data(contentsOf: markdown)
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        var report = try decoder.decode(ReadingReviewReport.self, from: Data(contentsOf: ReadingGenerator.reportURL(for: markdown)))
        guard report.version == 2, report.paperID == paper.id,
              report.sourceHash == sourceHash,
              report.markdownDigest == ReaderDigest.sha256(originalBytes),
              Set(report.items.map(\.id)).count == report.items.count,
              Set(report.blocks.map(\.id)).count == report.blocks.count,
              let index = report.items.firstIndex(where: { $0.id == itemID }) else {
            throw ReaderError.message("阅读稿或原 PDF 已改变，核对记录不匹配；未保存处理结果。")
        }
        guard report.items[index].status != "resolved" else { throw ReaderError.message("这一项已处理，请读取最新稿件后再操作。") }
        let blockIndex = report.blocks.firstIndex { $0.id == itemID }
        // Explicit Chinese actions must not inherit the automatic source-only role exemption.
        let chineseBlock = blockIndex.map { index -> ReadingBlock in
            var block = report.blocks[index]; block.kind = "paragraph"; return block
        }
        let method: ReadingReviewItem.Resolution.Method
        let note: String
        switch action {
        case .edit(let translation, let reason):
            guard let blockIndex else { throw ReaderError.message("这一项是整稿疑点，没有可单独编辑的中文段落。") }
            let text = translation.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, ReadingReviewRules.languageIssue(chineseBlock!, text) == nil else {
                throw ReaderError.message("请填写中文修订；若决定不翻译此段，请选择保留英文原文。")
            }
            report.translations[itemID] = text; report.items[index].translation = text
            if ReadingReviewRules.sourceOnlyKinds.contains(report.blocks[blockIndex].kind) { report.blocks[blockIndex].kind = "paragraph" }
            method = .edited; note = reason
        case .acceptCurrent(let reason):
            guard let blockIndex, let text = report.translations[itemID], !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  ReadingReviewRules.languageIssue(chineseBlock!, text) == nil else {
                throw ReaderError.message("此项没有可采用的中文译文；请编辑中文或明确选择保留英文原文。")
            }
            report.items[index].translation = text
            if ReadingReviewRules.sourceOnlyKinds.contains(report.blocks[blockIndex].kind) { report.blocks[blockIndex].kind = "paragraph" }
            method = .accepted; note = reason
        case .sourceOnly(let reason):
            guard blockIndex != nil else { throw ReaderError.message("这是整稿疑点；请核对 PDF 后使用人工确认，不可把它当作一段英文。") }
            report.translations.removeValue(forKey: itemID)
            report.items[index].translation = nil
            method = .sourceOnly; note = reason
        case .acknowledge(let reason):
            guard blockIndex == nil else { throw ReaderError.message("请对该段选择编辑、采用译文或保留英文。") }
            method = .acknowledged; note = reason
        }
        let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultNote: String
        switch method {
        case .edited: defaultNote = "用户编辑并保存了中文译文。"
        case .accepted: defaultNote = "用户选择采用当前译文。"
        case .sourceOnly: defaultNote = "用户选择保留英文原文，不提供该段中文译文。"
        case .acknowledged: defaultNote = "用户选择查看原文后保留当前稿。"
        }
        report.items[index].status = "resolved"
        report.items[index].resolution = .init(method: method, note: trimmedNote.isEmpty ? defaultNote : trimmedNote, createdAt: Date())
        let ids = Set(report.items.map(\.id))
        let covered = !report.blocks.isEmpty && report.blocks.allSatisfy { ids.contains($0.id) }
        if !report.autoReviewCompleted || !covered { report.reviewState = .pending }
        else { report.reviewState = report.items.contains { $0.status != "resolved" } ? .needsAttention : .reviewed }
        report.createdAt = Date()
        let text = ReadingReviewRules.markdown(title: report.title, blocks: report.blocks, translations: report.translations, images: report.images ?? [:])
        let bytes = Data(text.utf8); report.markdownDigest = ReaderDigest.sha256(bytes)
        let name = try ReadingReviewRules.publicationName(existing: FileManager.default.contentsOfDirectory(atPath: paper.directory.path))
        let output = paper.directory.appendingPathComponent(name)
        let reportURL = ReadingGenerator.reportURL(for: output)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let reportBytes = try encoder.encode(report)
        var wroteMarkdown = false
        do {
            try bytes.write(to: output, options: .withoutOverwriting); wroteMarkdown = true
            try reportBytes.write(to: reportURL, options: .withoutOverwriting)
            return output
        } catch {
            if wroteMarkdown { try? FileManager.default.removeItem(at: output) }
            throw error
        }
    }
}
