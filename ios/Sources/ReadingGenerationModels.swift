import Foundation

struct ReadingBlock: Codable, Equatable {
    var id: String
    var page: Int
    var original: String
    var kind: String = "paragraph"
    var level: Int = 0
    var sourceIDs: [String]?

    init(id: String, page: Int, original: String, kind: String = "paragraph", level: Int = 0, sourceIDs: [String]? = nil) {
        self.id = id; self.page = page; self.original = original
        self.kind = kind; self.level = level; self.sourceIDs = sourceIDs
    }
    private enum CodingKeys: String, CodingKey { case id, page, original, kind, level, sourceIDs }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        page = try values.decode(Int.self, forKey: .page)
        original = try values.decode(String.self, forKey: .original)
        kind = try values.decodeIfPresent(String.self, forKey: .kind) ?? "paragraph"
        level = try values.decodeIfPresent(Int.self, forKey: .level) ?? 0
        sourceIDs = try values.decodeIfPresent([String].self, forKey: .sourceIDs)
    }
}

enum ReadingReviewState: String, Codable { case unavailable, pending, reviewing, needsAttention, reviewed }

struct ReadingReviewItem: Identifiable, Codable {
    struct Resolution: Codable, Equatable {
        enum Method: String, Codable { case edited, accepted, sourceOnly, acknowledged }
        var method: Method
        var note: String
        var createdAt: Date
    }
    var id: String
    var page: Int
    var original: String
    var translation: String?
    var kind: String
    var detail: String
    var status: String
    var resolution: Resolution? = nil
}

struct ReadingTerm: Codable { var en: String; var zh: String }

struct ReadingReviewReport: Codable {
    var version: Int = 2
    var sourceHash: String
    var markdownDigest: String
    var paperID: String
    var title: String
    var createdAt = Date()
    var reviewState: ReadingReviewState
    var autoReviewCompleted: Bool
    var items: [ReadingReviewItem]
    var blocks: [ReadingBlock]
    var translations: [String: String]
    var terms: [ReadingTerm]
    var images: [Int: String]?
}

struct GenerationIssue: Codable {
    enum Kind: String, Codable { case numeric, missing }
    var kind: Kind
    var page: Int
    var missingNumbers: [String] = []
    var detail: String
    var repairAttempts: Int = 0
}

struct ReadingContentError: LocalizedError {
    var message: String
    var errorDescription: String? { message }
}

struct ReadingNumericIssue {
    var block: ReadingBlock
    var translation: String
    var missing: [String]
}

struct ReadingNumericError: LocalizedError {
    var issues: [ReadingNumericIssue]
    var afterRepair = false

    var errorDescription: String? {
        let pages = Array(Set(issues.map { $0.block.page })).sorted().map(String.init).joined(separator: "、")
        let values = Array(issues.flatMap(\.missing).prefix(8)).joined(separator: "、")
        let retry = afterRepair ? "自动补译一次后仍未通过核对。" : ""
        return "PDF 第 \(pages) 页译文中的数值待核对（原文：\(values)）。\(retry)已保留通过核对的段落，再次生成可续做。"
    }
}

struct ReadingStructureError: LocalizedError {
    var pages: [Int]
    var afterRepair = false

    var errorDescription: String? {
        let pageText = Array(Set(pages)).sorted().map(String.init).joined(separator: "、")
        let retry = afterRepair ? "逐段补译一次后仍未通过核对。" : ""
        return "PDF 第 \(pageText) 页译文有缺段、重复段或多余段。\(retry)未接纳段落对应关系错误的结果；已保留通过核对的段落，可以续做。"
    }
}

