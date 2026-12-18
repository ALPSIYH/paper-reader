import SwiftUI
import ReaderCore
import ReaderSync

@MainActor final class MobileSections: ObservableObject {
    static let shared = MobileSections()
    @Published private(set) var maps: [String: MobileSectionMap] = [:]
    @Published private(set) var busy = false
    private var files = [URL:String]()
    private let prefs = UserDefaults.standard
    private func key(_ id: String, _ draft: String) -> String { "sections." + ReaderDigest.sha256(id + "/" + draft) }

    // ReaderSync stores the labels themselves. Section starts stay on this device.
    nonisolated static func land(_ engine: MobileSyncEngine) throws {
        let sectionRows = try engine.pending().map(\.record).filter {
            let key = $0.key
            return key.c == "doc" && (key.f == "mode" || key.f.hasPrefix("sect.") || key.f.hasPrefix("sedit."))
        }
        guard !sectionRows.isEmpty else { return }
        try engine.land(sectionRows)
        Task { @MainActor in
            guard MobileSyncLink.engine === engine else { return }
            for id in Array(shared.maps.keys) { shared.refresh(id) }
        }
    }
    nonisolated static func parse(_ markdown: String) throws -> MobileSectionMap {
        let raw = try ReaderDigestSource.blocks(markdown, context: ReaderDigestSource.parser()).map {
            (kind: $0["kind"] as? String ?? "", text: $0["text"] as? String ?? "")
        }
        // Same heading identities as Mac Draft.parse. The first H1 is the
        // document title, references end the body, and notes have one synthetic row.
        let chunks = ReaderDraft(markdown).chunks
        var headings: [MobileSectionMap.Heading] = []
        var tookTitle = false, ended = false, hasNotes = false
        for (i, chunk) in chunks.enumerated() where !chunk.comment && headings.count < 400 {
            let line = chunk.text
            if line.hasPrefix("[^"), line.contains("]:") { hasNotes = true; continue }
            guard !ended, line.hasPrefix("#") else { continue }
            let level = line.prefix(while: { $0 == "#" }).count
            if level == 1 && !tookTitle { tookTitle = true; continue }
            let pieces = line.dropFirst(level).trimmingCharacters(in: .whitespaces).components(separatedBy: "｜")
            if ["references", "reference", "参考文献", "notes"].contains(pieces[0].lowercased()) { ended = true; continue }
            let text = pieces.prefix(2).joined(separator: "｜")
            var start = ""
            for next in chunks.dropFirst(i + 1) where !next.comment {
                if next.text.hasPrefix("#") || start.count >= 300 { break }
                start += (start.isEmpty ? "" : " ") + next.text
            }
            if !text.isEmpty { headings.append(.init(text: text, level: level, block: chunk.blocks.lowerBound, start: start)) }
        }
        if hasNotes { headings.append(.init(text: "注释", level: 2, block: -1, start: "")) }
        return MobileSectionMap(draft: SyncID.draft(raw), headings: headings)
    }
    func prepare(_ id: String, url: URL, markdown: String) async {
        guard let map = try? await Task.detached(priority: .userInitiated, operation: { try Self.parse(markdown) }).value,
              !Task.isCancelled else { return }
        files = files.filter { $0.value != id }
        files[url] = id
        if maps.count >= 8 && maps[id] == nil, let old = maps.keys.first {
            maps.removeValue(forKey: old); files = files.filter { $0.value != old }
        }
        update(id, map: map)
    }
    func refresh(_ id: String) { if let current = maps[id] { update(id, map: current) } }
    private func update(_ id: String, map: MobileSectionMap) {
        var state = MobileSectionMap(draft: map.draft, headings: map.headings)
        let key = key(id, map.draft)
        if let saved = prefs.string(forKey: key), let value = try? SyncCodec.object(saved) {
            state.importSynced(value["base"]?.object, value["edit"]?.object, mode: value["mode"]?.string)
        }
        if let engine = MobileSyncLink.engine, let uid = MobileSyncLink.uid(id) {
            do {
                try engine.transaction { store, _ in
                    let doc = try SyncMerge.docState(uid, in: SyncView(store))
                    state.importSynced(doc.field("sect." + map.draft), doc.field("sedit." + map.draft),
                                       mode: doc.field("mode")?["v"]?.string)
                }
            } catch { MobileSyncLink.failed(error) }
        }
        if maps[id] != state { maps[id] = state }
    }
    private enum Action { case labels, correction, mode }
    private func save(_ map: MobileSectionMap, _ id: String, action: Action) throws {
        guard maps[id]?.draft == map.draft else { throw ReaderError.message("阅读稿已更新，请重新打开目录。") }
        let now = MobileSyncReadingLog.time(), mode = map.skipEmpirical ? "skip_empirical" : "all"
        if let engine = MobileSyncLink.engine, let uid = MobileSyncLink.uid(id) {
            try engine.transaction { store, recorder in
                try MobileSyncReadingLog.info(id, uid, recorder)
                func put(_ field: String, _ value: SyncObject) throws {
                    guard let record = try recorder.write(SyncKey("doc", uid, field), value, at: now) else {
                        throw ReaderError.message("章节标注超出同步限制。")
                    }
                    try store.land(record)
                }
                let doc = try SyncMerge.docState(uid, in: SyncView(store))
                let field = "sect." + map.draft
                if action == .labels || (action == .correction && doc.field(field) == nil) {
                    try put(field, map.labels(at: now))
                }
                if action == .correction { try put("sedit." + map.draft, map.corrections) }
                if action == .mode { try put("mode", ["v": .str(mode)]) }
            }
            MobileSyncLink.changed()
        } else {
            let payload: SyncObject = ["base": .obj(map.labels(at: now)), "edit": .obj(map.corrections), "mode": .str(mode)]
            prefs.set(try SyncCodec.text(payload), forKey: key(id, map.draft))
        }
        maps[id] = map
    }
    func change(_ id: String, block: Int, part: String?) throws {
        refresh(id)
        guard var state = maps[id] else { return }
        state.edit(block: block, kind: part)
        try save(state, id, action: .correction)
    }
    func skip(_ id: String, _ value: Bool) throws {
        refresh(id)
        guard var state = maps[id] else { return }
        state.skipEmpirical = value
        try save(state, id, action: .mode)
    }
    func classify(_ paper: PreparedPaper) async throws {
        guard !busy, var state = maps[paper.id] else { return }
        busy = true; defer { busy = false }
        let core = try await MobileIntelligence.kernel()
        try await state.classify(title: paper.paper.title, core: core)
        try Task.checkCancellation()
        try save(state, paper.id, action: .labels)
        refresh(paper.id)
    }
    func rules(_ raw: String, file: URL) -> String {
        guard let id = files[file], let map = maps[id], !map.skipped.isEmpty,
              var json = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String:Any] else { return raw }
        var skip = Set(map.skipped)
        // ReaderCore stores raw heading Markdown, while WebKit compares textContent.
        for text in map.skipped {
            skip.insert(text.replacingOccurrences(of: #"\*\*|__|\x60"#, with: "", options: .regularExpression))
        }
        json["skipSections"] = skip.sorted()
        return (try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) } ?? raw
    }
}
