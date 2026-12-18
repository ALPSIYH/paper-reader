import Foundation

struct LibraryPaper: Identifiable, Hashable, Codable {
    var id: String
    var title: String
    var authors: String = ""
    var year: String = ""
    var directory: URL
    var pdf: URL?
    var markdowns: [URL] = []
    var isLocal: Bool = false
    var type: String = ""
    var journal: String = ""
    var tags: [String] = []
    var methodTags: [String] = []
    var attributeTags: [String] = []
    var jcrTags: [String] = []
    var collections: [String] = []
    var titleZH: String = ""
    var metadataAvailable: Bool = true
    var latestMarkdown: URL? { markdowns.sorted { $0.lastPathComponent < $1.lastPathComponent }.last }
}

extension LibraryPaper {
    enum CodingKeys: String, CodingKey {
        case id, title, authors, year, directory, pdf, markdowns, isLocal
        case type, journal, tags, methodTags, attributeTags, jcrTags, collections, titleZH, metadataAvailable
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.decode(String.self, forKey: .id), title: try c.decode(String.self, forKey: .title),
                  authors: try c.decodeIfPresent(String.self, forKey: .authors) ?? "", year: try c.decodeIfPresent(String.self, forKey: .year) ?? "",
                  directory: try c.decode(URL.self, forKey: .directory), pdf: try c.decodeIfPresent(URL.self, forKey: .pdf),
                  markdowns: try c.decodeIfPresent([URL].self, forKey: .markdowns) ?? [], isLocal: try c.decodeIfPresent(Bool.self, forKey: .isLocal) ?? false,
                  type: try c.decodeIfPresent(String.self, forKey: .type) ?? "", journal: try c.decodeIfPresent(String.self, forKey: .journal) ?? "",
                  tags: try c.decodeIfPresent([String].self, forKey: .tags) ?? [], methodTags: try c.decodeIfPresent([String].self, forKey: .methodTags) ?? [],
                  attributeTags: try c.decodeIfPresent([String].self, forKey: .attributeTags) ?? [], jcrTags: try c.decodeIfPresent([String].self, forKey: .jcrTags) ?? [],
                  collections: try c.decodeIfPresent([String].self, forKey: .collections) ?? [], titleZH: try c.decodeIfPresent(String.self, forKey: .titleZH) ?? "",
                  metadataAvailable: try c.decodeIfPresent(Bool.self, forKey: .metadataAvailable) ?? true)
    }
}

struct PaperCacheInfo: Equatable {
    var bytes: Int64 = 0
    var pdfAvailableOffline = false
    var hasLocalDrafts = false
    var isProtected = false
}

struct PreparedPaper: Identifiable, Hashable {
    var paper: LibraryPaper
    var directory: URL
    var pdf: URL?
    var markdowns: [URL]
    var id: String { paper.id }
    var latestMarkdown: URL? { markdowns.sorted { $0.lastPathComponent < $1.lastPathComponent }.last }
}

struct ReaderPosition: Codable {
    var block: Int = 0
    var pdfPage: Int = 0
    var modifiedAt: Date = Date()
    var view = "text"
    var blockOffset = 0.0
    var digestBlock = 0
    var digestOffset = 0.0
    var pdfOffset = 0.0
    var speechBlock = 0
    var readingProgress = 0.0
    var speechProgress = 0.0
    var readingUpdatedAt: Date?
    var speechUpdatedAt: Date?

    var latestProgress: Double {
        if let spoken = speechUpdatedAt, spoken > (readingUpdatedAt ?? .distantPast) { return speechProgress }
        return readingProgress
    }
    init() {}
    private enum CodingKeys: String, CodingKey {
        case block, pdfPage, modifiedAt, view, blockOffset, digestBlock, digestOffset, pdfOffset
        case speechBlock, readingProgress, speechProgress, readingUpdatedAt, speechUpdatedAt
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        block = try c.decodeIfPresent(Int.self, forKey: .block) ?? 0
        pdfPage = try c.decodeIfPresent(Int.self, forKey: .pdfPage) ?? 0
        modifiedAt = try c.decodeIfPresent(Date.self, forKey: .modifiedAt) ?? .distantPast
        view = try c.decodeIfPresent(String.self, forKey: .view) ?? "text"
        blockOffset = try c.decodeIfPresent(Double.self, forKey: .blockOffset) ?? 0
        digestBlock = try c.decodeIfPresent(Int.self, forKey: .digestBlock) ?? 0
        digestOffset = try c.decodeIfPresent(Double.self, forKey: .digestOffset) ?? 0
        pdfOffset = try c.decodeIfPresent(Double.self, forKey: .pdfOffset) ?? 0
        speechBlock = try c.decodeIfPresent(Int.self, forKey: .speechBlock) ?? block
        readingProgress = try c.decodeIfPresent(Double.self, forKey: .readingProgress) ?? 0
        speechProgress = try c.decodeIfPresent(Double.self, forKey: .speechProgress) ?? 0
        readingUpdatedAt = try c.decodeIfPresent(Date.self, forKey: .readingUpdatedAt)
        speechUpdatedAt = try c.decodeIfPresent(Date.self, forKey: .speechUpdatedAt)
    }
}

enum ReaderError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

enum ReaderPaths {
    static var documents: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }
    static var support: URL { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("PaperReader", isDirectory: true) }
    static func create(_ url: URL) throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
}
