import Foundation

/// Vision and Tesseract return ink bounds. Two lines of the same type size
/// can have very different heights. Infer the normal spacing from line centers
/// on each scanned page, never across columns or from a native PDF text layer.
extension NativePDF {
    private struct OCRLayout {
        typealias Line = ReadingDocument.Line
        let height: Double
        let spacing: Double

        static func gap(_ a: Line, _ b: Line) -> Double {
            (a.y + a.height / 2) - (b.y + b.height / 2)
        }

        init?(_ lines: [Line]) {
            let heights = lines.filter { $0.text.count >= 15 && $0.height > 0 }.map(\.height).sorted()
            guard heights.count >= 3 else { return nil }
            let h = heights[heights.count / 2]
            let gaps = zip(lines, lines.dropFirst()).compactMap { a, b -> Double? in
                let d = Self.gap(a, b)
                guard abs(a.x - b.x) <= h, d > h * 0.6, d < h * 2.5 else { return nil }
                return d
            }.sorted()
            guard gaps.count >= 2 else { return nil }
            height = h
            spacing = gaps[(gaps.count - 1) / 2]
        }

        func adjacent(_ a: Line, _ b: Line) -> Bool {
            let dy = Self.gap(a, b)
            return a.page == b.page && dy >= 0.5 * spacing && dy <= 1.26 * spacing
                && b.x - a.x <= max(5, height * 0.6) && a.x - b.x <= 2 * height
        }
    }

    static func ocrResult(lines: [ReadingDocument.Line], pages: Int, scanned: Set<Int>) throws -> ReadingDocument.Result {
        // Cached OCR lives on disk. Reject duplicate line IDs before the shared
        // layout code builds dictionaries that require unique keys.
        guard Set(lines.map(\.id)).count == lines.count else {
            throw ReadingDocument.StructureError(message: "原文行编号重复，请检查文字识别结果。")
        }
        let layouts = Dictionary(grouping: lines.filter { scanned.contains($0.page) }, by: \.page)
            .compactMapValues(OCRLayout.init)
        var result = try ReadingDocument.nativeResult(lines: lines, pageCount: pages)
        guard !layouts.isEmpty else { return result }
        let ordered = result.contentLines
        var position: [String: Int] = [:]
        for (index, line) in ordered.enumerated() { position[line.id] = index }
        var blocks: [ReadingBlock] = []
        var pending: [ReadingDocument.Line] = []
        func flush(_ level: Int = 0) {
            guard let first = pending.first else { return }
            blocks.append(ReadingBlock(id: "doc-" + first.id, page: first.page,
                                       original: ReadingDocument.joinedText(pending),
                                       kind: level > 0 ? "heading" : "paragraph", level: level,
                                       sourceIDs: pending.map(\.id)))
            pending.removeAll(keepingCapacity: true)
        }
        for block in result.blocks {
            let ids = block.sourceIDs ?? []
            guard block.kind == "paragraph" || block.kind == "heading",
                  let layout = layouts[block.page],
                  ids.allSatisfy({ id in position[id].map { ordered[$0].page == block.page } == true }) else {
                // Preserve native pages, cross-page groups, captions, tables and footnotes verbatim.
                flush()
                blocks.append(block)
                continue
            }
            var headingLevel = 0
            for id in ids {
                guard let j = position[id] else {
                    throw ReadingDocument.StructureError(message: "原文行编号缺失，请检查文字识别结果。")
                }
                let line = ordered[j], text = line.text
                let statistic = text.range(of: #"(?i)^\s*(?:[tfzrχβ]|chi)[²2]?\s*(?:\([^)]*\))?\s*[=<>≤≥]\s*[-+−]?\d*\.?\d+%?[.,;]?\s*$"#, options: .regularExpression) != nil
                var heading = block.kind == "heading" && !statistic
                // A tall box in flowing prose can masquerade as a subheading.
                // Preserve short labels, bold type and genuine oversized titles.
                if heading, block.level != 1, !line.bold, line.height < 1.55 * layout.height, text.count > 20 {
                    let follows = j + 1 < ordered.count && layout.adjacent(line, ordered[j+1])
                    let preceded = j > 0 && layout.adjacent(ordered[j-1], line)
                    let startsLower = text.first?.isLowercase == true
                    let endsProse = text.last.map { ".,。，".contains($0) } == true
                    if (startsLower && (preceded || follows)) || (endsProse && follows) { heading = false }
                }
                if heading {
                    if headingLevel == 0 { flush() }
                    headingLevel = block.level
                    pending.append(line)
                    continue
                }
                if headingLevel > 0 { flush(headingLevel); headingLevel = 0 }
                if statistic {
                    flush()
                    pending.append(line)
                    flush()
                    continue
                }
                if let previous = pending.last {
                    let ended = previous.text.last.map { ".!?。！？".contains($0) } == true
                    if !layout.adjacent(previous, line) || (ended && previous.width < 0.72 * line.width) { flush() }
                }
                pending.append(line)
            }
            if headingLevel > 0 { flush(headingLevel) }
        }
        flush()
        try ReadingDocument.verifyCoverage(blocks: blocks, lines: ordered)
        result.blocks = blocks
        return result
    }
}
