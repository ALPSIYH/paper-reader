import Foundation

// PDF page numbers are one-based and inclusive. The book filename is filled only
// after matching a real parent from the same authorized library scan.
struct ChapterPDFSource: Codable, Hashable {
    let parentID: String
    let firstPage: Int
    let lastPage: Int
    var fileName: String?
    var valid: Bool { firstPage >= 1 && lastPage >= firstPage && lastPage - firstPage < 400 }
    var outputName: String { "reader-chapter-p\(firstPage)-\(lastPage).pdf" }
}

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
    // Optional to keep catalogs and offline packages created by earlier versions readable.
    var doi: String?
    var parentBookID: String?
    var chapterIndex: Int?
    var hasCitations: Bool?
    var projectRoles: [String: String]?
    var libraryTags: [String]?
    var chapterSource: ChapterPDFSource?
    // Projected from the current offline cache only. Deliberately absent from
    // CodingKeys: an offline draft is not a source file to download or upload.
    var hasOfflineManuscript = false
    var hasManuscript: Bool { !markdowns.isEmpty || hasOfflineManuscript }
    var latestMarkdown: URL? { markdowns.sorted { $0.lastPathComponent < $1.lastPathComponent }.last }
}

extension LibraryPaper {
    enum CodingKeys: String, CodingKey {
        case id, title, authors, year, directory, pdf, markdowns, isLocal
        case doi, parentBookID, chapterIndex, hasCitations, projectRoles, libraryTags, chapterSource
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
                  metadataAvailable: try c.decodeIfPresent(Bool.self, forKey: .metadataAvailable) ?? true,
                  doi: try c.decodeIfPresent(String.self, forKey: .doi), parentBookID: try c.decodeIfPresent(String.self, forKey: .parentBookID),
                  chapterIndex: try c.decodeIfPresent(Int.self, forKey: .chapterIndex), hasCitations: try c.decodeIfPresent(Bool.self, forKey: .hasCitations),
                  projectRoles: try c.decodeIfPresent([String: String].self, forKey: .projectRoles),
                  libraryTags: try c.decodeIfPresent([String].self, forKey: .libraryTags),
                  chapterSource: try c.decodeIfPresent(ChapterPDFSource.self, forKey: .chapterSource))
    }
}

struct PaperCacheInfo: Equatable {
    var bytes: Int64 = 0
    var pdfAvailableOffline = false
    var hasLocalDrafts = false
    // hasLocalDrafts also protects unfinished assets and unrelated files.
    // This field identifies only a verified readable manuscript's source.
    var offlineManuscriptSource: URL?
    var isProtected = false
}

struct LibraryImportResult {
    var added: [LibraryPaper] = []
    var existing: [LibraryPaper] = []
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
