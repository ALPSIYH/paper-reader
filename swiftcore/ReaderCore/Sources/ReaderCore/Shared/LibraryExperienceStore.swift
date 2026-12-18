import Foundation
import Combine

/// Local counterparts of the desktop read state, flags and D63 playlist fields.
/// They do not write into Paper Library or pretend to synchronize with the desktop.
enum PaperReadState: String, Codable, CaseIterable, Sendable {
    case unread, reading, done
    var title: String { switch self { case .unread: return "未读"; case .reading: return "在读"; case .done: return "读完" } }
}

struct PaperExperience: Codable, Equatable, Sendable {
    var readState: PaperReadState = .unread
    var progress = 0.0
    var flag: String?
    var lastView = "text"
    var updatedAt = Date.distantPast
    var progressAt = Date.distantPast
    var statusText: String {
        if readState == .done { return "读完" }
        if progress > 0 { return "读到 \(Int((progress * 100).rounded()))%" }
        return readState == .reading ? "在读" : ""
    }
}

struct ReaderCollection: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var group: String
    var title: String
    var english: String
    var items: [String]
    var isTemporary: Bool { id == Self.temporaryID }
    var name: String { group.isEmpty ? title : group + "｜" + title }
    static let temporaryID = "local-temporary"
    static var temporary: Self { .init(id: temporaryID, group: "", title: "临时清单", english: "", items: []) }
    enum CodingKeys: String, CodingKey { case id, group, title, english, en, name, items }
    init(id: String, group: String, title: String, english: String, items: [String]) {
        self.id = id; self.group = group; self.title = title; self.english = english
        var seen = Set<String>(); self.items = items.filter { seen.insert($0).inserted }
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decode(String.self, forKey: .id)
        let legacy = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        let explicitTitle = try c.decodeIfPresent(String.self, forKey: .title)
        let explicitGroup = try c.decodeIfPresent(String.self, forKey: .group)
        var group = explicitGroup ?? "", title = explicitTitle ?? legacy
        // D63: split only during migration, never infer structure from a current title.
        if explicitTitle == nil && explicitGroup == nil, let bar = legacy.firstIndex(of: "｜") {
            group = String(legacy[..<bar]); title = String(legacy[legacy.index(after: bar)...])
        }
        self.init(id: id, group: Self.clean(group), title: Self.clean(title),
                  english: try c.decodeIfPresent(String.self, forKey: .english) ?? c.decodeIfPresent(String.self, forKey: .en) ?? "",
                  items: try c.decodeIfPresent([String].self, forKey: .items) ?? [])
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id); try c.encode(group, forKey: .group); try c.encode(title, forKey: .title)
        try c.encode(english, forKey: .en); try c.encode(name, forKey: .name); try c.encode(items, forKey: .items)
    }
    static func clean(_ value: String) -> String { value.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
}

struct LibraryExperienceSnapshot: Codable, Sendable {
    var version = 1
    var papers: [String: PaperExperience] = [:]
    var collections: [ReaderCollection] = [.temporary]
    var recentSearches: [String] = []
}

private actor LibraryExperiencePersistence {
    let url: URL
    private var lastRevision = -1
    init(url: URL) { self.url = url }
    func save(_ snapshot: LibraryExperienceSnapshot, revision: Int) throws {
        guard revision > lastRevision else { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
        lastRevision = revision
    }
}

@MainActor final class LibraryExperienceStore: ObservableObject {
    @Published private(set) var records: [String: PaperExperience]
    @Published private(set) var collections: [ReaderCollection]
    @Published private(set) var recentSearches: [String]
    @Published var error: String?
    private let persistence: LibraryExperiencePersistence
    private var revision = 0
    private var persistenceAvailable = true
    private var writes: [Task<Void, Never>] = []
    init(url: URL = ReaderPaths.support.appendingPathComponent("library-experience.json")) {
        let snapshot: LibraryExperienceSnapshot
        var loadError: String?
        if FileManager.default.fileExists(atPath: url.path) {
            do { snapshot = try JSONDecoder().decode(LibraryExperienceSnapshot.self, from: Data(contentsOf: url)) }
            catch { snapshot = .init(); loadError = "阅读状态与清单无法读取：" + error.localizedDescription }
        } else { snapshot = .init() }
        records = snapshot.papers; recentSearches = snapshot.recentSearches
        let temp = snapshot.collections.first(where: \.isTemporary) ?? .temporary
        collections = [temp] + snapshot.collections.filter { !$0.isTemporary }
        persistence = LibraryExperiencePersistence(url: url)
        error = loadError
        persistenceAvailable = loadError == nil
    }
    func state(for id: String) -> PaperExperience { records[id] ?? .init() }
    func markOpened(_ id: String) {
        var value = state(for: id)
        if value.readState == .unread { value.readState = .reading }
        value.updatedAt = Date(); records[id] = value; persist()
    }
    func mark(_ id: String, done: Bool) {
        var value = state(for: id); value.readState = done ? .done : .unread
        // Marking done/unread never destroys the separately stored reading or listening position.
        value.updatedAt = Date(); records[id] = value; persist()
    }
    func recordProgress(_ id: String, fraction: Double, at date: Date = Date(), completed: Bool = false) {
        guard fraction.isFinite else { return }
        var value = state(for: id)
        guard date >= value.progressAt else { return }
        value.progress = min(1, max(0, fraction)); value.progressAt = date
        if completed { value.readState = .done; value.progress = 1 }
        else if date >= value.updatedAt { value.readState = .reading }
        value.updatedAt = max(value.updatedAt, date)
        guard records[id] != value else { return }
        records[id] = value; persist()
    }
    func updateProgress(paperID: String, progress: Double, completed: Bool = false) {
        recordProgress(paperID, fraction: progress, completed: completed)
    }
    func setView(_ id: String, view: String) {
        guard ["text", "pdf", "digest"].contains(view) else { return }
        var value = state(for: id); guard value.lastView != view else { return }
        value.lastView = view; records[id] = value; persist()
    }
    func setFlag(_ id: String, flag: String?) {
        guard flag == nil || Self.flags.contains(where: { $0.key == flag }) else { return }
        var value = state(for: id); value.flag = flag; records[id] = value; persist()
    }
    nonisolated static let flags: [(key: String, name: String)] = [
        ("red", "红色"), ("orange", "橙色"), ("yellow", "黄色"), ("green", "绿色"),
        ("blue", "蓝色"), ("purple", "紫色"), ("gray", "灰色")
    ]
    func collection(_ id: String) -> ReaderCollection? { collections.first { $0.id == id } }
    @discardableResult func create(group: String, title: String, english: String, items: [String] = []) throws -> ReaderCollection {
        let fields = try normalized(group: group, title: title, english: english, excluding: nil)
        let list = ReaderCollection(id: UUID().uuidString.lowercased(), group: fields.0, title: fields.1, english: fields.2, items: items)
        collections.append(list); persist(); return list
    }
    func rename(_ id: String, group: String, title: String, english: String) throws {
        guard let i = collections.firstIndex(where: { $0.id == id }), !collections[i].isTemporary else { return }
        let fields = try normalized(group: group, title: title, english: english, excluding: id)
        collections[i].group = fields.0; collections[i].title = fields.1; collections[i].english = fields.2; persist()
    }
    private func normalized(group: String, title: String, english: String, excluding: String?) throws -> (String, String, String) {
        let g = ReaderCollection.clean(group), base = ReaderCollection.clean(title), en = ReaderCollection.clean(english)
        guard !base.isEmpty else { throw ReaderError.message("名称不能为空") }
        var title = base, suffix = 2
        let names = Set(collections.filter { $0.id != excluding }.map(\.name))
        while names.contains(g.isEmpty ? title : g + "｜" + title) { title = "\(base) (\(suffix))"; suffix += 1 }
        return (g, title, en)
    }
    func delete(_ id: String) {
        guard id != ReaderCollection.temporaryID else { return }
        collections.removeAll { $0.id == id }; persist()
    }
    func contains(_ paperID: String, in listID: String) -> Bool { collection(listID)?.items.contains(paperID) == true }
    func toggle(_ paperID: String, in listID: String) {
        guard let i = collections.firstIndex(where: { $0.id == listID }) else { return }
        if collections[i].items.contains(paperID) { collections[i].items.removeAll { $0 == paperID } }
        else { collections[i].items.append(paperID) }
        persist()
    }
    func add(_ ids: [String], to listID: String) {
        guard let i = collections.firstIndex(where: { $0.id == listID }) else { return }
        var seen = Set(collections[i].items)
        collections[i].items += ids.filter { seen.insert($0).inserted }; persist()
    }
    func remove(_ paperID: String, from listID: String) {
        guard let i = collections.firstIndex(where: { $0.id == listID }) else { return }
        collections[i].items.removeAll { $0 == paperID }; persist()
    }
    func reorder(_ listID: String, ids: [String]) {
        guard let i = collections.firstIndex(where: { $0.id == listID }), Set(ids) == Set(collections[i].items),
              ids.count == collections[i].items.count else { return }
        collections[i].items = ids; persist()
    }
    func move(_ paperID: String, in listID: String, by distance: Int) {
        guard var list = collection(listID), let index = list.items.firstIndex(of: paperID) else { return }
        let target = min(list.items.count - 1, max(0, index + distance)); guard target != index else { return }
        list.items.remove(at: index); list.items.insert(paperID, at: target); reorder(listID, ids: list.items)
    }
    @discardableResult func saveTemporary(group: String, title: String, english: String) throws -> ReaderCollection {
        let list = try create(group: group, title: title, english: english, items: collection(ReaderCollection.temporaryID)?.items ?? [])
        clearTemporary(); return list
    }
    func clearTemporary() {
        guard let i = collections.firstIndex(where: \.isTemporary) else { return }
        collections[i].items = []; persist()
    }
    func rememberSearch(_ query: String) {
        let value = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        recentSearches.removeAll { $0.localizedCaseInsensitiveCompare(value) == .orderedSame }
        recentSearches.insert(value, at: 0); recentSearches = Array(recentSearches.prefix(20)); persist()
    }
    func clearSearches() { recentSearches = []; persist() }
    func flush() async { for task in writes { await task.value }; writes.removeAll() }
    private func persist() {
        guard persistenceAvailable else { return }
        revision += 1
        let number = revision, snapshot = LibraryExperienceSnapshot(papers: records, collections: collections, recentSearches: recentSearches)
        let writer = persistence
        writes.append(Task { [weak self] in
            do { try await writer.save(snapshot, revision: number) }
            catch { self?.error = "无法保存：\(error.localizedDescription)" }
        })
        if writes.count > 50 { writes.removeFirst(writes.count - 50) }
    }
}

/// Captures list identity, not just the paper. A late download never opens over another screen.
struct LibraryOpenIntent: Equatable {
    private(set) var paperID: String?
    private(set) var context = ""
    mutating func request(_ id: String, context: String) { paperID = id; self.context = context }
    mutating func invalidate() { paperID = nil }
    func mayOpen(_ id: String, context: String, covered: Bool) -> Bool { !covered && paperID == id && self.context == context }
}

struct LibraryFacetFilter: Equatable {
    var readState = ""
    var flag = ""
    var type = ""
    var year = ""
    var sort = "year_desc"
    var active: Bool { !readState.isEmpty || !flag.isEmpty || !type.isEmpty || !year.isEmpty }
    mutating func clear() { readState = ""; flag = ""; type = ""; year = "" }
    func apply(_ papers: [LibraryPaper], records: [String: PaperExperience], inCollection: Bool = false) -> [LibraryPaper] {
        let filtered = papers.filter { p in
            let s = records[p.id] ?? .init()
            return (readState.isEmpty || s.readState.rawValue == readState) && (flag.isEmpty || s.flag == flag)
                && (inCollection || type.isEmpty || p.type == type) && (inCollection || year.isEmpty || p.year == year)
        }
        guard !inCollection else { return filtered }
        return filtered.sorted {
            if sort == "title" || $0.year == $1.year { return $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            return sort == "year_asc" ? $0.year < $1.year : $0.year > $1.year
        }
    }
    func subtitle(count: Int, inCollection: Bool = false) -> String {
        var values: [String] = []
        if let state = PaperReadState(rawValue: readState) { values.append(state.title) }
        if let f = LibraryExperienceStore.flags.first(where: { $0.key == flag }) { values.append(f.name + "旗标") }
        if !inCollection { if !type.isEmpty { values.append(LibraryTypeLabels.name(for: type)) }; if !year.isEmpty { values.append(year) } }
        values.append("共 \(count) 篇"); return values.joined(separator: " · ")
    }
}

/// Interpret native reordering anchors without silently converting stale or
/// self-referential destinations into a move to the end of the collection.
enum LibraryReorder {
    static func applying(items: [String], moving: [String], before anchor: String?) -> [String]? {
        let members = Set(items), moved = Set(moving)
        guard members.count == items.count, !moving.isEmpty,
              moved.count == moving.count, moved.isSubset(of: members) else { return nil }
        if let anchor {
            guard members.contains(anchor) else { return nil }
            if moved.contains(anchor) { return items }
        }
        var result = items.filter { !moved.contains($0) }
        let target = anchor.flatMap { result.firstIndex(of: $0) } ?? result.endIndex
        result.insert(contentsOf: moving, at: target)
        return result
    }
}
