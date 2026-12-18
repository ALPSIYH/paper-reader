import Foundation

struct GenerationCheckpoint: Codable {
    var version: Int = 1
    var sourceHash: String
    var paperID: String
    var title: String
    var pageCount: Int
    var blocks: [ReadingBlock]
    var translations: [String: String] = [:]
    // Optional for compatibility with existing version-1 checkpoints.
    var issues: [String: GenerationIssue]?
    var outputFilename: String?
    var updatedAt: Date = Date()

    func hasOutcome(for id: String) -> Bool {
        translations[id] != nil || issues?[id]?.kind == .missing
    }

    static func load(from url: URL) throws -> GenerationCheckpoint {
        try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }
}

struct ReadingCheckpointV2: Codable {
    var version = 2
    var sourceHash: String
    var paperID: String
    var title: String
    var pageCount: Int
    var blocks: [ReadingBlock]
    var warnings: [String] = []
    var images: [Int: String]?
    var terms: [ReadingTerm] = []
    var glossaryReady = false
    var translations: [String: String] = [:]
    var translationAttempts: [String: Int] = [:]
    var reviews: [String: ReadingReviewItem] = [:]
    var reviewAttempts: [String: Int] = [:]
    var documentReviewAttempts = 0
    var documentReviewComplete = false
    var outputFilename: String?
    var updatedAt = Date()
    var state: ReadingReviewState {
        guard documentReviewComplete, blocks.allSatisfy({ reviews[$0.id] != nil }) else { return .pending }
        return reviews.values.contains(where: { $0.status == "pending" }) ? .needsAttention : .reviewed
    }
    func save(_ url: URL) throws { try JSONEncoder().encode(self).write(to: url, options: .atomic) }
    static func load(_ url: URL) throws -> Self { try JSONDecoder().decode(Self.self, from: Data(contentsOf: url)) }
}

