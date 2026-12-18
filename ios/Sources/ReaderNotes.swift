import Foundation
#if canImport(ReaderSync)
import ReaderSync
#endif

struct ReaderAnchor: Codable, Hashable, Sendable {
    var block: Int
    var quote: String
    var section: String? = nil
    /// Offsets into the canonical paragraph's original UTF16 text, never a squeezed quote.
    var start: Int? = nil
    var end: Int? = nil
    /// Captured evidence travels with AI/translation quotes; invalid quotes may be read, never silently saved as unanchored notes.
    var validationError: String? = nil
    /// True only after a visible, single-paragraph capture passed validation.
    var captureValidated: Bool? = nil
}

struct ReaderValidatedSelection: Decodable {
    var anchor: ReaderAnchor?
    var paragraph: String?
    var error: String?
}

struct ReaderNote: Codable, Identifiable, Hashable, Sendable {
    #if canImport(ReaderSync)
    var id = SyncID.newNote()
    #else
    var id = UUID().uuidString
    #endif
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
    #if canImport(ReaderSync)
    var id = SyncID.newTurn()
    #else
    var id = UUID().uuidString
    #endif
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
    var selectionStart: Int? = nil
    var selectionEnd: Int? = nil
    var selectionValidationError: String? = nil
    var anchorCaptureValidated: Bool? = nil
    /// Ordinary heading context can span hidden layout separators; its saved
    /// anchor is a separately validated visible part at original UTF16 offsets.
    var captureAnchor: ReaderAnchor? = nil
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
        if selection == nil, var captured = captureAnchor {
            captured.section = section
            captured.validationError = selectionValidationError ?? captured.validationError
            captured.captureValidated = anchorCaptureValidated
            return captured
        }
        // A new validated whole-paragraph capture has an exact raw range too.
        // Keep old contexts without capture evidence on their legacy resolver.
        let wholeCapture = selection == nil && anchorCaptureValidated == true
        return ReaderAnchor(block: block, quote: quote, section: section,
                            start: wholeCapture ? 0 : (selection == nil ? nil : selectionStart),
                            end: wholeCapture ? (quote as NSString).length : (selection == nil ? nil : selectionEnd),
                            validationError: selectionValidationError, captureValidated: anchorCaptureValidated)
    }
}

struct ReaderTranslation: Identifiable, Sendable {
    var id = UUID()
    var source: String
    var anchor: ReaderAnchor
    var text: String? = nil
    var error: String? = nil
}


/// The same resolver drives persistence, drawing and cancellation. Ambiguous
/// legacy quotes are retained as data but never guessed to mean the first hit.
enum ReaderNoteRules {
    static func squeeze(_ text: String) -> String { text.filter { !$0.isWhitespace } }
    static func range(_ anchor: ReaderAnchor, in paragraph: String) -> NSRange? {
        guard anchor.validationError == nil else { return nil }
        let text = paragraph as NSString
        if let start = anchor.start, let end = anchor.end {
            guard start >= 0, end > start, end <= text.length else { return nil }
            let range = NSRange(location: start, length: end - start)
            return text.substring(with: range) == anchor.quote ? range : nil
        }
        guard anchor.start == nil, anchor.end == nil else { return nil }
        let found = legacyRanges(anchor.quote, in: paragraph, limit: 2)
        guard found.count == 1 else { return nil }
        if anchor.captureValidated == true, text.substring(with: found[0]) != anchor.quote { return nil }
        return found[0]
    }
    /// Include overlapping matches and map normalized text back to original
    /// UTF16 offsets. A legacy anchor never acquires an invented occurrence.
    private static func legacyRanges(_ quote: String, in paragraph: String, limit: Int = .max) -> [NSRange] {
        var units: [UInt16] = [], offsets: [Int] = [], raw = 0
        for scalar in paragraph.unicodeScalars {
            let encoded = Array(String(scalar).utf16)
            if !CharacterSet.whitespacesAndNewlines.contains(scalar) {
                units += encoded; offsets += Array(raw..<(raw + encoded.count))
            }
            raw += encoded.count
        }
        let wanted = Array(squeeze(quote).utf16)
        guard !wanted.isEmpty, wanted.count <= units.count else { return [] }
        var found: [NSRange] = []
        for i in 0...(units.count - wanted.count) where Array(units[i..<(i + wanted.count)]) == wanted {
            found.append(NSRange(location: offsets[i], length: offsets[i + wanted.count - 1] + 1 - offsets[i]))
            if found.count >= limit { break }
        }
        return found
    }
    static func covers(_ outer: ReaderNote, _ inner: ReaderNote, paragraph: String?) -> Bool {
        guard outer.paperID == inner.paperID, outer.isHighlight, inner.isHighlight,
              outer.anchor?.block == inner.anchor?.block else { return false }
        let have = squeeze(outer.text), want = squeeze(inner.text)
        guard !want.isEmpty, have.contains(want), let a = outer.anchor, let b = inner.anchor else { return false }
        func position(_ value: ReaderAnchor) -> NSRange? {
            if let paragraph { return range(value, in: paragraph) }
            guard let start = value.start, let end = value.end, start >= 0, end > start else { return nil }
            return NSRange(location: start, length: end - start)
        }
        if let paragraph, a.start != nil, a.end != nil, b.start == nil, b.end == nil,
           b.validationError == nil, let left = position(a) {
            let candidates = legacyRanges(b.quote, in: paragraph)
            return !candidates.isEmpty && candidates.allSatisfy {
                left.location <= $0.location && NSMaxRange(left) >= NSMaxRange($0)
            }
        }
        if let left = position(a), let right = position(b) {
            return left.location <= right.location && NSMaxRange(left) >= NSMaxRange(right)
        }
        // Old callers with no positional information retain desktop D68 text
        // semantics. A precise new occurrence is never merged into an ambiguous old one.
        return a.start == nil && a.end == nil && b.start == nil && b.end == nil && paragraph == nil
    }
    static func sameNote(_ note: ReaderNote, paperID: String, text: String, anchor: ReaderAnchor?, kind: String) -> Bool {
        note.deletedAt == nil && !note.isHighlight && note.paperID == paperID && note.kind == kind &&
        note.anchor?.block == anchor?.block &&
        note.text.trimmingCharacters(in: .whitespacesAndNewlines) == text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    static func key(paperID: String, text: String, anchor: ReaderAnchor?, kind: String, highlight: Bool) -> String {
        let parts = [paperID, String(anchor?.block ?? -1), kind, highlight ? "highlight" : "note",
                     highlight ? String(anchor?.start ?? -1) : "", highlight ? String(anchor?.end ?? -1) : "",
                     highlight ? squeeze(text) : text.trimmingCharacters(in: .whitespacesAndNewlines)]
        return parts.map { String($0.utf8.count) + ":" + $0 }.joined()
    }
}

struct ReaderNoteSaveResult: Sendable {
    var note: ReaderNote
    var duplicate: Bool
    var absorbedIDs: [String]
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
        // A clear is a set of per-question tombstones. Retain the last batch
        // locally as well so undo works offline and after a restart.
        var cleared: [ReaderAskTurn]?
        var clearedAt: Date?
    }
    init(root: URL = ReaderPaths.support.appendingPathComponent("Workspace", isDirectory: true)) { self.root = root }
    private func url(_ paperID: String) -> URL { root.appendingPathComponent(ReaderDigest.sha256(paperID) + ".json") }
    func read(_ paperID: String) throws -> Record {
        let file = url(paperID)
        guard FileManager.default.fileExists(atPath: file.path) else { return Record() }
        return try JSONDecoder().decode(Record.self, from: Data(contentsOf: file))
    }
    private func write(_ record: Record, _ paperID: String) throws {
        #if canImport(ReaderSync)
        if self === Self.shared, let engine = MobileSyncLink.engine, let uid = MobileSyncLink.uid(paperID) {
            try writeTracked(record, id: paperID, uid: uid, engine: engine)
            return
        }
        #endif
        try persist(record, paperID)
    }
    func persist(_ record: Record, _ paperID: String) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try JSONEncoder().encode(record).write(to: url(paperID), options: .atomic)
    }
    func setTitle(_ title: String, paperID: String) throws { var r = try read(paperID); guard r.title != title else { return }; r.title = title; try persist(r, paperID) }
    @discardableResult func add(_ note: ReaderNote, paragraph: String? = nil) throws -> ReaderNoteSaveResult {
        guard !note.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ReaderError.message("笔记内容不能为空") }
        if let error = note.anchor?.validationError { throw ReaderError.message(error) }
        if let anchor = note.anchor, anchor.block < 0 || anchor.quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ReaderError.message("选区无法在当前段落中定位，请重新选择")
        }
        if let anchor = note.anchor, anchor.start != nil || anchor.end != nil {
            guard let start = anchor.start, let end = anchor.end, start >= 0, end > start,
                  paragraph == nil || ReaderNoteRules.range(anchor, in: paragraph!) != nil else {
                throw ReaderError.message("选区无法在当前段落中定位，请重新选择")
            }
        }
        var r = try read(note.paperID)
        let live = r.notes.filter { $0.deletedAt == nil }
        let existing = note.isHighlight ? live.first { ReaderNoteRules.covers($0, note, paragraph: paragraph) } :
            live.first { ReaderNoteRules.sameNote($0, paperID: note.paperID, text: note.text, anchor: note.anchor, kind: note.kind) }
        let retained = existing ?? note
        var absorbed: [String] = []
        for i in r.notes.indices where r.notes[i].deletedAt == nil && r.notes[i].id != retained.id {
            let duplicate = retained.isHighlight ? ReaderNoteRules.covers(retained, r.notes[i], paragraph: paragraph) :
                ReaderNoteRules.sameNote(r.notes[i], paperID: note.paperID, text: note.text, anchor: note.anchor, kind: note.kind)
            if duplicate { r.notes[i].deletedAt = Date(); absorbed.append(r.notes[i].id) }
        }
        if existing == nil { r.notes.append(note) }
        if existing == nil || !absorbed.isEmpty { try write(r, note.paperID) }
        return ReaderNoteSaveResult(note: retained, duplicate: existing != nil, absorbedIDs: absorbed)
    }
    func removeHighlights(paperID: String, anchor: ReaderAnchor, paragraph: String) throws -> [String] {
        guard let wanted = ReaderNoteRules.range(anchor, in: paragraph) else { throw ReaderError.message("选区无法在当前段落中定位，请重新选择") }
        var r = try read(paperID), removed: [String] = []
        for i in r.notes.indices where r.notes[i].deletedAt == nil && r.notes[i].isHighlight && r.notes[i].anchor?.block == anchor.block {
            guard let old = r.notes[i].anchor, let range = ReaderNoteRules.range(old, in: paragraph),
                  range.location < NSMaxRange(wanted), NSMaxRange(range) > wanted.location else { continue }
            r.notes[i].deletedAt = Date(); removed.append(r.notes[i].id)
        }
        if !removed.isEmpty { try write(r, paperID) }
        return removed
    }
    func edit(_ note: ReaderNote, text: String) throws {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ReaderError.message("笔记内容不能为空") }
        var r = try read(note.paperID)
        guard let i = r.notes.firstIndex(where: { $0.id == note.id && $0.deletedAt == nil }) else { throw ReaderError.message("找不到这则笔记") }
        guard r.notes[i].text == note.text else { throw ReaderError.message("笔记已有新内容，请保留草稿并重新打开笔记") }
        r.notes[i].text = text; try write(r, note.paperID)
    }
    func delete(_ note: ReaderNote) throws {
        var r = try read(note.paperID)
        guard let i = r.notes.firstIndex(where: { $0.id == note.id }) else { throw ReaderError.message("找不到这则笔记") }
        #if canImport(ReaderSync)
        if self === Self.shared, MobileSyncLink.engine != nil, MobileSyncLink.uid(note.paperID) != nil,
           r.notes[i].text != note.text {
            throw ReaderError.message("笔记已有新内容，请确认后再删除")
        }
        #endif
        r.notes[i].deletedAt = Date(); try write(r, note.paperID)
    }
    func appendRound(paperID: String, question: ReaderAskTurn, answer: ReaderAskTurn) throws {
        var r = try read(paperID); r.turns += [question, answer]; try write(r, paperID)
    }
    func clearConversation(paperID: String, visible: Set<String>? = nil) throws {
        var r = try read(paperID)
        let batch = r.turns.filter { visible?.contains($0.id) ?? true }
        guard !batch.isEmpty else { return }
        r.cleared = batch
        r.clearedAt = Date()
        r.turns.removeAll { visible?.contains($0.id) ?? true }
        try write(r, paperID)
    }
    func restoreConversation(paperID: String) throws {
        var r = try read(paperID)
        guard let batch = r.cleared else { return }
        let existing = Set(r.turns.map(\.id))
        r.turns.insert(contentsOf: batch.filter { !existing.contains($0.id) }, at: 0)
        r.cleared = nil
        r.clearedAt = nil
        try write(r, paperID)
    }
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
