import Foundation
import ReaderSync

/// Uses the desktop document wire format, with manual corrections as a separate record.
public struct MobileSectionMap: Codable, Equatable, Sendable {
    public struct Heading: Codable, Equatable, Sendable {
        public let text: String, start: String
        public let level: Int, block: Int
        public init(text: String, level: Int, block: Int, start: String) {
            self.text = DocsPy.prefix(DocsPy.strip(text), 300)
            self.start = DocsPy.prefix(start, 300)
            self.level = min(6, max(1, level)); self.block = block
        }
    }
    public static var kinds: [String] { CoreDocs.partKeys }
    public static func name(_ key: String) -> String { CoreDocs.partNames[key] ?? "未标注" }
    public let draft: String
    public let headings: [Heading]
    public private(set) var parts: [String]
    public private(set) var edits: [String:String]
    public private(set) var by: String
    public var skipEmpirical: Bool

    public init(draft: String, headings: [Heading]) {
        self.draft = draft; self.headings = Array(headings.prefix(400))
        parts = []; edits = [:]; by = ""; skipEmpirical = false
    }
    public var labelled: Bool { !parts.isEmpty && parts.count == headings.count }
    public func part(_ block: Int) -> String? {
        guard let i = headings.firstIndex(where: { $0.block == block }) else { return nil }
        return edits[headings[i].text] ?? (labelled ? parts[i] : nil)
    }
    public var skipped: [String] {
        guard skipEmpirical else { return [] }
        return headings.compactMap { CoreDocs.empiricalParts.contains(part($0.block) ?? "") ? $0.text : nil }
    }
    public mutating func edit(block: Int, kind: String?) {
        guard let i = headings.firstIndex(where: { $0.block == block }),
              kind.map(Self.kinds.contains) ?? true else { return }
        if !labelled { parts = headings.map { _ in "other" }; by = "manual" }
        for j in i..<headings.count {
            if j != i && headings[j].level <= headings[i].level { break }
            edits[headings[j].text] = kind
        }
    }
    public mutating func importSynced(_ sect: SyncObject?, _ edited: SyncObject?, mode: String?) {
        if let mode { skipEmpirical = mode == "skip_empirical" }
        guard let sect, let names = sect["headings"]?.array?.compactMap(\.string), names.count == headings.count,
              zip(names, headings).allSatisfy({ $0.0 == $0.1.text }) else { return }
        let labels = sect["parts"]?.array?.compactMap(\.string) ?? []
        if labels.count == names.count && labels.allSatisfy(Self.kinds.contains) { parts = labels }
        else if let empirical = sect["empirical"]?.array?.compactMap(\.string) {
            parts = names.map { empirical.contains($0) ? "results" : "other" }
        } else { return }
        by = sect["by"]?.string ?? ""
        edits = [:]
        for item in edited?["e"]?.array ?? [] {
            guard let pair = item.array, pair.count == 2, let h = pair[0].string, let p = pair[1].string,
                  names.contains(h), Self.kinds.contains(p) else { continue }
            edits[h] = p
        }
    }
    public func labels(at time: Int64) -> SyncObject {
        ["headings": .arr(headings.map { .str($0.text) }), "levels": .arr(headings.map { .int(Int64($0.level)) }),
         "parts": .arr(parts.map { .str($0) }), "by": .str(by), "at": .int(time)]
    }
    public var corrections: SyncObject {
        edits.isEmpty ? .cleared : ["e": .arr(edits.keys.sorted(by: DocsPy.less).map { .arr([.str($0), .str(edits[$0]!)]) })]
    }
    public mutating func classify(title: String, core: MobileReaderCore) async throws {
        guard !headings.isEmpty else { throw MobileReaderCore.Failure("缺少章节标题。") }
        let input = headings.map { CoreDocs.Heading(text: $0.text, level: .int($0.level), start: $0.start) }
        do { (parts, by) = try await CoreDocs.shared(core.app).classifyParts(title: title, input) }
        catch let error as ApiError { throw MobileReaderCore.Failure(error.message) }
    }
}
