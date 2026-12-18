import Foundation

struct ReaderAnchor: Codable, Hashable, Sendable {
    var block: Int
    var quote: String
    var section: String? = nil
}

struct ReaderNote: Codable, Identifiable, Hashable, Sendable {
    var id = UUID().uuidString
    var paperID: String
    var kind = "me"
    var model: String? = nil
    var text: String
    var anchor: ReaderAnchor?
    var createdAt = Date()
    var deletedAt: Date? = nil
    var isHighlight: Bool { kind == "me" && model == "highlight" }
}

struct ReaderAskTurn: Codable, Identifiable, Hashable, Sendable {
    var id = UUID().uuidString
    var role: String
    var content: String
    var prefix: String? = nil
    var anchor: ReaderAnchor? = nil
    var stopped = false
    var createdAt = Date()
}

struct ReaderAskContext: Codable, Sendable {
    var title: String
    var fullText: String
    var block: Int
    var paragraph: String
    var selection: String? = nil
    var section: String? = nil
    var sentence: String? = nil
    var sentenceNumber: Int? = nil
    var sentenceTotal: Int? = nil
    var blocks: Int = 0
    var images: Int = 0
    var progress: [ReaderAskProgress] = []
    var anchor: ReaderAnchor? {
        let quote = selection ?? paragraph
        guard block >= 0, !quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return ReaderAnchor(block: block, quote: quote, section: section)
    }
}

struct ReaderTranslation: Identifiable, Sendable {
    var id = UUID()
    var source: String
    var anchor: ReaderAnchor
    var text: String? = nil
    var error: String? = nil
}

/// All user-authored data is stored separately from replaceable/downloaded documents.
/// Actor methods do not suspend inside read-modify-write, so old snapshots cannot win.
actor ReaderWorkspaceStore {
    static let shared = ReaderWorkspaceStore()
    let root: URL
    struct Record: Codable {
        var title = ""
        var notes: [ReaderNote] = []
        var turns: [ReaderAskTurn] = []
    }
    init(root: URL = ReaderPaths.support.appendingPathComponent("Workspace", isDirectory: true)) { self.root = root }
    private func url(_ paperID: String) -> URL { root.appendingPathComponent(ReaderDigest.sha256(paperID) + ".json") }
    func read(_ paperID: String) throws -> Record {
        let file = url(paperID)
        guard FileManager.default.fileExists(atPath: file.path) else { return Record() }
        return try JSONDecoder().decode(Record.self, from: Data(contentsOf: file))
    }
    private func write(_ record: Record, _ paperID: String) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try JSONEncoder().encode(record).write(to: url(paperID), options: .atomic)
    }
    func setTitle(_ title: String, paperID: String) throws { var r = try read(paperID); r.title = title; try write(r, paperID) }
    func add(_ note: ReaderNote) throws { var r = try read(note.paperID); r.notes.append(note); try write(r, note.paperID) }
    func edit(_ note: ReaderNote, text: String) throws {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ReaderError.message("笔记内容不能为空") }
        var r = try read(note.paperID)
        guard let i = r.notes.firstIndex(where: { $0.id == note.id && $0.deletedAt == nil }) else { throw ReaderError.message("找不到这则笔记") }
        r.notes[i].text = text; try write(r, note.paperID)
    }
    func delete(_ note: ReaderNote) throws {
        var r = try read(note.paperID)
        guard let i = r.notes.firstIndex(where: { $0.id == note.id }) else { throw ReaderError.message("找不到这则笔记") }
        r.notes[i].deletedAt = Date(); try write(r, note.paperID)
    }
    func appendRound(paperID: String, question: ReaderAskTurn, answer: ReaderAskTurn) throws {
        var r = try read(paperID); r.turns += [question, answer]; try write(r, paperID)
    }
    func clearConversation(paperID: String) throws { var r = try read(paperID); r.turns = []; try write(r, paperID) }
    func exportAllNotes() throws -> URL {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var text = "# 文献阅读器 全部笔记\n\n"
        for url in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).filter({ $0.pathExtension == "json" }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let r = try JSONDecoder().decode(Record.self, from: Data(contentsOf: url))
            let notes = r.notes.filter { $0.deletedAt == nil }
            guard !notes.isEmpty else { continue }
            text += "## \(r.title)\n\n"
            for kind in ["me", "ai"] {
                let selected = notes.filter { $0.kind == kind }; guard !selected.isEmpty else { continue }
                text += "### \(kind == "me" ? "我的笔记" : "AI 回答")\n\n"
                for n in selected {
                    if let a = n.anchor, !a.quote.isEmpty { text += "> " + a.quote.replacingOccurrences(of: "\n", with: "\n> ") + "\n\n" }
                    text += n.text + "\n\n"
                }
            }
        }
        let destination = root.appendingPathComponent("文献阅读器_全部笔记.md")
        try Data(text.utf8).write(to: destination, options: .atomic); return destination
    }
}
