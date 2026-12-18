import SwiftUI
import CryptoKit
import ReaderCore

enum DeskTab: String, CaseIterable {
    case insights = "足迹", planned = "待读", notes = "摘记", finished = "已读"
}

enum DeskOrder: String, CaseIterable {
    case recent = "最近阅读", advanced = "进度最高", beginning = "进度最低", title = "按题名"
}

/// Navigation state belongs to the window. Returning from an article should not
/// reset a search or collapse a long shelf.
@MainActor final class DeskBrowser: ObservableObject {
    @Published var tab: DeskTab = .insights
    @Published var order: DeskOrder = .recent
    @Published var query = ""
    @Published var searching = false
    @Published var hidden = false
    @Published var limit = 5

    func resetLimit() { limit = tab == .insights ? 5 : 12 }

    func select(_ tab: DeskTab, hidden: Bool = false) {
        self.tab = tab
        self.hidden = hidden
        query = ""
        searching = false
        resetLimit()
    }

    func filtered(_ rows: [Row]) -> [Row] {
        let terms = query.split(whereSeparator: \.isWhitespace)
        return terms.isEmpty ? rows : rows.filter { row in
            let text = row.titleHelp
            return terms.allSatisfy { text.localizedStandardContains(String($0)) }
        }
    }

    func sorted(_ rows: [Row]) -> [Row] {
        switch order {
        case .recent: return rows
        case .advanced: return rows.sorted { $0.progress > $1.progress }
        case .beginning: return rows.sorted { $0.progress < $1.progress }
        case .title:
            return rows.sorted {
                ($0.displayChinese ?? $0.title).localizedStandardCompare($1.displayChinese ?? $1.title) == .orderedAscending
            }
        }
    }
}

extension Row {
    func sameWork(as other: Row) -> Bool {
        id == other.id || (paperId != nil && paperId == other.paperId) || (docId != nil && docId == other.docId)
    }
}

/// Keep the selected period's ordering and prefer a resumable copy of a work.
/// A row with both identifiers can connect a paper-only and a document-only row.
struct DeskShelf {
    let rows: [Row]
    let readingCount: Int
    let visitCount: Int
    private let visitsByKey: [String: DeskVisit]

    // Match the three independent namespaces used by Row.sameWork.
    private static func keys(_ row: Row) -> [String] {
        var keys = ["id:" + row.id]
        if let paper = row.paperId { keys.append("paper:" + paper) }
        if let doc = row.docId { keys.append("doc:" + doc) }
        return keys
    }

    init(reading: [Row], hidden: [Row], visits: [DeskVisit]) {
        var parent = [String: String]()
        func root(_ key: String) -> String {
            var cursor = key
            while let next = parent[cursor] { cursor = next }
            if key != cursor { parent[key] = cursor }
            return cursor
        }
        func work(_ row: Row) -> String { root("id:" + row.id) }
        let all = reading + hidden + visits.map(\.row)
        for row in all {
            let id = work(row)
            for key in Self.keys(row).dropFirst() {
                let alias = root(key)
                if alias != id { parent[alias] = id }
            }
        }

        let omitted = Set(hidden.map(work))
        var resume = [String: Row]()
        for row in reading {
            let id = work(row)
            if !omitted.contains(id), resume[id] == nil { resume[id] = row }
        }
        readingCount = resume.count
        var ordered = [Row]()
        var recent = [String: DeskVisit]()
        for visit in visits {
            let id = work(visit.row)
            guard !omitted.contains(id), recent[id] == nil else { continue }
            recent[id] = visit
            ordered.append(resume.removeValue(forKey: id) ?? visit.row)
        }
        visitCount = recent.count
        for row in reading {
            if let older = resume.removeValue(forKey: work(row)) { ordered.append(older) }
        }
        rows = ordered
        var index = [String: DeskVisit]()
        for row in all {
            guard let visit = recent[work(row)] else { continue }
            for key in Self.keys(row) { index[key] = visit }
        }
        visitsByKey = index
    }

    func visit(for row: Row) -> DeskVisit? {
        for key in Self.keys(row) {
            if let visit = visitsByKey[key] { return visit }
        }
        return nil
    }
}

/// A per-library reading plan, distinct from the speech pre-generation queue.
/// A paper can be saved by its catalogue ID before a document exists.
struct DeskPlan {
    private(set) var entries: [Row] = []
    private var key: String?
    private var storage: UserDefaults?
    private(set) var failed = false
    var available: Bool { key != nil && !failed }

    init() {}
    init(scope: String, defaults: UserDefaults) {
        let digest = SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined()
        let key = "readingDesk.plan.v1." + digest
        self.key = key
        storage = defaults
        if let data = defaults.data(forKey: key) {
            do { entries = try JSONDecoder().decode([Row].self, from: data) }
            catch { failed = true } // Do not overwrite unreadable data.
        }
    }

    mutating func replace(_ rows: [Row]) -> Bool {
        guard available, let key, let storage, let data = try? JSONEncoder().encode(rows) else { return false }
        storage.set(data, forKey: key)
        entries = rows
        return true
    }

    /// An absent shared row removes only entries previously known to have
    /// synchronized. Unpublished items and standalone documents stay intact.
    mutating func receive(_ linked: [Row]) {
        guard available, let key, let storage else { return }
        let prior = Set(storage.stringArray(forKey: key + ".linked") ?? [])
        let ids = Set(linked.compactMap(\.paperId))
        let local = entries.filter { row in
            guard let id = row.paperId else { return true }
            return !prior.contains(id) && !ids.contains(id)
        }
        let next = linked + local
        if entries != next, !replace(next) { return }
        if prior != ids { storage.set(ids.sorted(), forKey: key + ".linked") }
    }

    func index(for row: Row) -> Int? { entries.firstIndex { $0.sameWork(as: row) } }
}

extension Store {
    func loadPlanIfNeeded() async {
        guard !deskPlan.available, !deskPlan.failed,
              let library = try? await API.get(LibraryInfo.self, "library"),
              !deskPlan.available else { return }
        let root = library.active_root ?? library.path ?? ""
        var scope = Core.deskScope + "\n" + root
        if library.kind == "folder" && !library.restart_required { scope += "\n" + (library.path ?? "") }
        deskPlan = DeskPlan(scope: scope, defaults: .standard)
    }

    func openFromDesk(_ row: Row, resume: Bool) {
        noteJump = nil
        pageJump = nil
        deskOpening = (row.id, resume)
        selection = row
    }

    var finishedRows: [Row] {
        let gone = Set(archived)
        return docs.values.filter { $0.read_state == "done" && !gone.contains($0.id) }
            .sorted { a, b in
                let left = a.read_at ?? "", right = b.read_at ?? ""
                return left == right ? a.id < b.id : left > right
            }
            .map(Self.row)
    }

    var plannedRows: [Row] {
        guard !deskPlan.entries.isEmpty else { return [] }
        let gone = Set(archived)
        let byPaper = Dictionary(docs.values.compactMap { doc in doc.paper?.id.map { ($0, doc) } },
                                 uniquingKeysWith: { a, b in (a.read_at ?? "") >= (b.read_at ?? "") ? a : b })
        return deskPlan.entries.compactMap { saved in
            if let doc = saved.docId.flatMap({ docs[$0] }) ?? saved.paperId.flatMap({ byPaper[$0] }) {
                guard !gone.contains(doc.id), doc.read_state != "done" else { return nil }
                let fresh = Self.row(doc)
                return Row(id: saved.id, title: fresh.title.isEmpty ? saved.title : fresh.title,
                           titleZh: fresh.titleZh ?? saved.titleZh, byline: fresh.byline.isEmpty ? saved.byline : fresh.byline,
                           journal: fresh.journal ?? saved.journal, hasPDF: doc.paper?.has?.pdf ?? doc.pdf?.available ?? saved.hasPDF,
                           hasDraft: doc.paper?.has?.bilingual ?? saved.hasDraft, hasSummary: doc.paper?.has?.summary ?? saved.hasSummary,
                           state: fresh.state, progress: fresh.progress, paperId: saved.paperId ?? fresh.paperId, docId: doc.id)
            }
            return saved
        }
    }

    func isPlanned(_ row: Row) -> Bool { deskPlan.index(for: row) != nil }
    func canPlan(_ row: Row) -> Bool {
        guard deskPlan.available, row.state != "done", row.paperId != nil || row.docId != nil else { return false }
        if let id = row.docId { return !archived.contains(id) && docs[id]?.read_state != "done" }
        return true
    }

    @discardableResult
    func addToPlan(_ rows: [Row]) -> Int {
        var items = deskPlan.entries
        let initial = items.count
        for r in rows where canPlan(r) && !items.contains(where: { $0.sameWork(as: r) }) {
            var entry = r
            entry.tags = []; entry.projects = []
            items.append(entry)
        }
        let count = items.count - initial
        guard count > 0 else { return 0 }
        guard deskPlan.replace(items) else { Toast.show("待读列表未能保存", error: true); return 0 }
        writePlan(adding: Array(items.dropFirst(initial)))
        return count
    }

    func planFromList(_ rows: [Row]) {
        let n = addToPlan(rows)
        if n > 0 { Toast.show(n == 1 ? "已加入阅读桌的待读列表" : "已加入待读 \(n) 篇") }
        else { Toast.show(deskPlan.available ? "没有可新增的文献" : "暂时无法读取待读列表") }
    }

    func removeFromPlan(_ row: Row) {
        guard let index = deskPlan.index(for: row) else { return }
        var items = deskPlan.entries
        items.remove(at: index)
        if deskPlan.replace(items) { writePlan(removing: row) }
        else { Toast.show("待读列表未能保存", error: true) }
    }

    func movePlanned(_ row: Row, to target: Row) {
        guard let from = deskPlan.index(for: row), let to = deskPlan.index(for: target), from != to else { return }
        var items = deskPlan.entries
        let moved = items.remove(at: from)
        items.insert(moved, at: to)
        if deskPlan.replace(items) { writePlan(ordered: items) }
        else { Toast.show("待读顺序未能保存", error: true) }
    }
}

extension Store {
    static let planListID = CorePlaylists.deskPlanID
    private var linkedPlan: Playlist? { playlists.first { $0.id == Self.planListID } }

    func receivePlan() {
        guard deskWrite == nil, deskPlan.available, let list = linkedPlan else { return }
        let records = list.items.compactMap { docs[$0] }
        guard records.count == list.items.count else { return }
        let linked = records.map(Self.row).filter { $0.paperId != nil }
        var plan = deskPlan
        plan.receive(linked)
        if plan.entries != deskPlan.entries { deskPlan = plan }
    }

    /// Serialize only explicit edits. A late remote insert cannot be dropped by
    /// a move: the order endpoint moves only the subset visible in that edit.
    private func writePlan(adding: [Row] = [], removing: Row? = nil, ordered: [Row]? = nil) {
        let additions = adding.filter { $0.paperId != nil }
        guard !additions.isEmpty || removing?.paperId != nil || ordered != nil,
              Core.next, ProcessInfo.processInfo.environment["READER_CORE_DATA"] == nil else { return }
        let previous = deskWrite
        deskSequence &+= 1
        let sequence = deskSequence
        deskWrite = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            defer {
                if deskSequence == sequence {
                    deskWrite = nil
                    receivePlan()
                }
            }
            do {
                if linkedPlan == nil {
                    let status = try await API.get(SyncStatus.self, "sync/status")
                    guard ["on","paused"].contains(status.state), status.recheck != "ask" else { return }
                    take(try await API.get(PlaylistsPayload.self, "playlists"))
                }
                let path = "playlists/" + Self.planListID
                var docIDs = [String]()
                for row in additions {
                    if let id = try await docId(of: row) { docIDs.append(id) }
                }
                if !docIDs.isEmpty {
                    let body = ["doc_ids": docIDs]
                    if linkedPlan == nil {
                        take(try await API.post(PlaylistsPayload.self, "playlists", body: [
                            "reading_desk":true, "title":"待读", "group":"阅读桌", "en":"", "items":body]))
                    } else {
                        take(try await API.post(PlaylistsPayload.self, path + "/items", body:body))
                    }
                }
                guard let list = linkedPlan else { return }
                let documents = self.docs
                func id(_ row: Row) -> String? {
                    guard let paperID = row.paperId else { return nil }
                    return list.items.first { documents[$0]?.paper?.id == paperID }
                }
                if let removing, let key = id(removing) {
                    take(try await API.send(PlaylistsPayload.self, "DELETE", path + "/items/" + key))
                }
                if let ordered {
                    let ids = ordered.compactMap(id)
                    if ids.count > 1 {
                        take(try await API.send(PlaylistsPayload.self, "PUT", path + "/order", body:["doc_ids":ids]))
                    }
                }
            } catch {
                self.error = "待读更改未能同步：" + error.localizedDescription
            }
        }
    }
}
