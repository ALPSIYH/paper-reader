import Foundation
import PDFKit

/// Settings use CNY / million tokens; the speech UI uses CNY / ten thousand characters.
struct ReaderUnitPrices: Equatable, Sendable {
    var input: Double
    var cacheHit: Double
    var output: Double
    var speech: Double? = nil // Normalized to CNY / million characters.
    static func parse(_ text: String, locale: Locale = .current) -> Double? {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        let formatter = NumberFormatter(); formatter.locale = locale; formatter.numberStyle = .decimal
        // Decimal(string:) rejects trailing junk that NumberFormatter may accept as a numeric prefix.
        guard let decimal = Decimal(string: clean, locale: locale),
              let number = formatter.number(from: clean) else { return nil }
        let value = NSDecimalNumber(decimal: decimal).doubleValue
        guard value.isFinite, value >= 0, value == number.doubleValue else { return nil }
        let decimalSeparator = locale.decimalSeparator ?? "."
        let grouping = locale.groupingSeparator ?? ","
        let allowed = CharacterSet.decimalDigits.union(CharacterSet(charactersIn: decimalSeparator + grouping + "+"))
        guard clean.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return value
    }
    static func load(defaults: UserDefaults = .standard, locale: Locale = .current) -> Self? {
        guard let input = parse(defaults.string(forKey: "reader.price_in") ?? "", locale: locale),
              let hit = parse(defaults.string(forKey: "reader.price_hit") ?? "", locale: locale),
              let output = parse(defaults.string(forKey: "reader.price_out") ?? "", locale: locale) else { return nil }
        return Self(input: input, cacheHit: hit, output: output,
                    speech: parse(defaults.string(forKey: "reader.price_tts") ?? "", locale: locale).map { $0 * 100 })
    }
    func cost(_ usage: ReaderTokenUsage) -> Double {
        (Double(max(0, usage.input - usage.cacheHit)) * input + Double(usage.cacheHit) * cacheHit + Double(usage.output) * output) / 1_000_000
    }
    static func format(_ cost: Double) -> String {
        if cost < 0.005 { return "不到 0.01 元" }
        return String(format: cost >= 0.095 ? "约 %.1f 元" : "约 %.2f 元", cost)
    }
}

actor ReaderCostHistory {
    static let shared = ReaderCostHistory()
    struct Sample: Codable { var count = 0; var size = 0; var usage = ReaderTokenUsage() }
    struct Record: Codable { var samples: [String: Sample] = [:]; var sizes: [String: [String: Int]] = [:] }
    let url: URL
    init(url: URL = ReaderPaths.support.appendingPathComponent("generation-cost-history.json")) { self.url = url }
    private func read() throws -> Record {
        guard FileManager.default.fileExists(atPath: url.path) else { return Record() }
        return try JSONDecoder().decode(Record.self, from: Data(contentsOf: url))
    }
    private func save(_ record: Record) throws {
        try ReaderPaths.create(url.deletingLastPathComponent()); try JSONEncoder().encode(record).write(to: url, options: .atomic)
    }
    func rememberSize(paperID: String, kind: ReaderJobKind, size: Int) throws {
        guard size > 0 else { return }
        var record = try read(); record.sizes[paperID, default: [:]][kind.rawValue] = size; try save(record)
    }
    func add(paperID: String, kind: ReaderJobKind, size: Int, usage: ReaderTokenUsage) throws {
        guard size > 0, usage.input > 0 else { return }
        var record = try read(), sample = record.samples[kind.rawValue] ?? Sample()
        sample.count += 1; sample.size += size
        sample.usage.input += usage.input; sample.usage.cacheHit += usage.cacheHit; sample.usage.output += usage.output
        record.samples[kind.rawValue] = sample; record.sizes[paperID, default: [:]][kind.rawValue] = size
        try save(record)
    }
    func hasHistory(_ kind: ReaderJobKind) throws -> Bool {
        let value = try read().samples[kind.rawValue]
        return (value?.count ?? 0) > 0 && (value?.size ?? 0) > 0
    }
    func estimate(paperID: String, kind: ReaderJobKind, size: Int? = nil) throws -> ReaderTokenUsage? {
        let record = try read()
        guard let sample = record.samples[kind.rawValue], sample.size > 0, sample.count > 0 else { return nil }
        let known = size ?? record.sizes[paperID]?[kind.rawValue]
        let count = known ?? (kind == .summary || kind == .overview ? sample.size / sample.count : 0)
        guard count > 0 else { return nil }
        let scale = Double(count) / Double(sample.size)
        // Desktop truncates the cache-hit and uncached-input components independently.
        let hit = Int(Double(sample.usage.cacheHit) * scale)
        return ReaderTokenUsage(input: Int(Double(max(0, sample.usage.input - sample.usage.cacheHit)) * scale) + hit,
                                cacheHit: hit, output: Int(Double(sample.usage.output) * scale))
    }
}

extension ReaderJobs {
    func estimateConfirmation(paper: PreparedPaper, kind: ReaderJobKind, fresh: Bool = false,
                              prices: ReaderUnitPrices? = ReaderUnitPrices.load()) async throws -> String {
        #if READER_APP
        if !kind.usesBasePrices || kind == .ocr { return Self.confirmation(kind: kind, fresh: fresh) }
        #endif
        if kind == .audio { return Self.confirmation(kind: kind, fresh: fresh) + Self.speechPriceNote(prices) }
        guard let prices, try await costHistory.hasHistory(kind) else { return Self.confirmation(kind: kind, fresh: fresh) }
        let size = try await measurement(paper, kind: kind)
        if let size { try await costHistory.rememberSize(paperID: paper.id, kind: kind, size: size) }
        guard let usage = try await costHistory.estimate(paperID: paper.id, kind: kind, size: size) else {
            return Self.confirmation(kind: kind, fresh: fresh)
        }
        return Self.confirmation(kind: kind, fresh: fresh).replacingOccurrences(of: "DeepSeek 按用量计费。", with: ReaderUnitPrices.format(prices.cost(usage)) + "（DeepSeek）。")
    }
    /// Metadata-only: no prepare(), PDF read, ubiquitous download, or API call before approval.
    func estimateBatchConfirmation(papers: [LibraryPaper], kind: ReaderJobKind,
                                   prices: ReaderUnitPrices? = ReaderUnitPrices.load()) async throws -> String {
        #if READER_APP
        if !kind.usesBasePrices || kind == .ocr || kind == .audio { return "共 \(papers.count) 篇。" + kind.billingNote + (kind == .audio ? Self.speechPriceNote(prices) : "") }
        #else
        if kind == .audio { return "共 \(papers.count) 篇。已经合成过的段落不再付费。DeepSeek 语音按字数计费。" + Self.speechPriceNote(prices) }
        #endif
        guard let prices else { return "共 \(papers.count) 篇。DeepSeek 按用量计费。" }
        var cost = 0.0, known = 0
        for paper in papers {
            if let usage = try await costHistory.estimate(paperID: paper.id, kind: kind) { known += 1; cost += prices.cost(usage) }
        }
        guard known > 0 else { return "共 \(papers.count) 篇。尚无可用的生成用量记录，DeepSeek 按用量计费。" }
        let missing = papers.count - known
        return missing == 0 ? "共 \(papers.count) 篇，" + ReaderUnitPrices.format(cost) + "（DeepSeek）。"
            : "已估算 \(known) 篇：" + ReaderUnitPrices.format(cost) + "；另 \(missing) 篇缺少页数或用量记录，按实际用量计费。"
    }
    /// 语音按字数计费：给出设置里的单价，一篇论文通常几万字
    static func speechPriceNote(_ prices: ReaderUnitPrices?) -> String {
        #if READER_APP
        guard ReaderJobKind.audio.usesBasePrices else { return "" }
        #endif
        guard let perMillion = prices?.speech else { return "" }
        return String(format: "设置里的语音单价是每万字 %.2f 元。", perMillion / 100)
    }
    func measurement(_ paper: PreparedPaper, kind: ReaderJobKind) async throws -> Int? {
        if kind == .audio { return nil }
        if kind == .bilingual || kind == .ocr {
            return try await FileWork().run {
                guard let pdf = paper.pdf else { return nil }
                guard let document = PDFDocument(url: pdf) else { throw ReaderError.message("无法读取 PDF 页数，费用未估算") }
                return document.pageCount
            }
        }
        if kind == .overview {
            guard let doc = try await ReaderDigestService().load(paper: paper) else { return nil }
            return doc.chapters.reduce(0) { $0 + $1.body.count }
        }
        // No API; may fail when OCR/text is unavailable, which the caller reports explicitly.
        return try await ReaderDigestService().source(paper: paper).count
    }
}
