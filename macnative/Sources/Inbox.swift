import SwiftUI
import AppKit

// The app's existing split view keeps both panes bound to one local selection.
// The source registry, reports, versions, decisions and project links live in ReaderCore.
struct FeedSource: Decodable, Identifiable, Hashable {
    let id: String
    let kind: String
    let kind_label: String
    let value: String
    let label: String
    let last_fetch_at: String?
    let last_error: String?
    let last_new: Int?
}

struct FeedItem: Decodable, Identifiable, Hashable {
    struct From: Decodable, Hashable { let id: String; let label: String }
    let id: String
    let doi: String?
    let title: String
    let title_zh: String?
    let abstract_zh: String?
    let authors: String
    let journal: String
    let year: Int?
    let published: String
    let abstract: String
    let url: String
    let oa_url: String
    let sources: [From]
    let state: String
    let library_id: String?
    let first_seen: String?
    let days: [String]?
    let projects: [String]?
    let note: String?
    let extra: String?
    let conflict: Bool?
    let checked: Bool?

    var primaryTitle: String {
        let original = Row.displayTitle(title).trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = (title_zh ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return original.isEmpty ? (fallback.isEmpty ? "题名待核对" : fallback) : original
    }
    var translation: String? {
        guard let t = title_zh?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty, t != primaryTitle else { return nil }
        return t
    }
    var publication: String { published.isEmpty ? (year.flatMap { $0 > 0 ? String($0) : nil } ?? "") : published }
    var discovery: String { days?.max() ?? String((first_seen ?? "").prefix(10)) }
    var noAbstract: Bool { abstract.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var canWait: Bool { noAbstract && extra != "unavailable" }
    private func link(_ value: String) -> URL? {
        guard let u = URL(string: value), ["http","https"].contains(u.scheme?.lowercased() ?? ""), u.host != nil else { return nil }
        return u
    }
    var openAccess: URL? { link(oa_url) }
    var landing: URL? {
        if let u = link(url) { return u }
        guard let doi, doi.hasPrefix("10.") else { return nil }
        return URL(string: "https://doi.org")?.appendingPathComponent(doi)
    }
    var canFetch: Bool { openAccess != nil && library_id == nil && state != "fetched" }
}

struct FeedCounts: Decodable, Hashable {
    private var values: [String:Int] = [:]
    init() {}
    init(from d: Decoder) throws { values = try d.singleValueContainer().decode([String:Int].self) }
    func of(_ state: String) -> Int {
        if state == "all", values["all"] == nil {
            return ["new","wanted","later","waiting","archived","ignored","library","fetched"].reduce(0) { $0 + (values[$1] ?? 0) }
        }
        return values[state] ?? 0
    }
}

private struct FeedSourcesOut: Decodable { let sources: [FeedSource] }
private struct FeedSourceOne: Decodable { let source: FeedSource }
enum InboxPresentation: String, CaseIterable {
    case split = "并排", focus = "专注", journals = "按刊"
    var label: String {
        switch self {
        case .split: return "并排筛选"
        case .focus: return "单篇专注"
        case .journals: return "按期刊浏览"
        }
    }
}

struct InboxJournalSection: Identifiable {
    let id: String
    let journal: String
    var rows: [FeedItem]
    var label: String { journal.isEmpty ? "期刊待补" : journal }

    // Preserve the server's exact order, including date tie-breakers across pages.
    static func groups(_ items: [FeedItem]) -> [Self] {
        var result = [Self]()
        for item in items {
            let name = item.journal.trimmingCharacters(in: .whitespacesAndNewlines)
            if result.last?.journal == name {
                result[result.count-1].rows.append(item)
            } else {
                result.append(Self(id:"journal." + item.id, journal:name, rows:[item]))
            }
        }
        return result
    }
}

private struct FeedItemsOut: Decodable {
    let items: [FeedItem]
    let total: Int
    let counts: FeedCounts
    let journal_counts: [String:Int]?
    let offset: Int
}
struct InboxReport: Decodable {
    let sources: Int, completed: Int, added: Int, failed: Int
    let pending: [String]
    let filled: Int?
    let abstractOnly: Bool?
    let waitingChecked: Int?
    let waitingIssue: String?
    let reason: String?
    let stopped: Bool
    var label: String {
        if abstractOnly == true {
            if let reason {return reason}
            let n = waitingChecked ?? 0
            if n == 0 { return waitingIssue ?? "本次无需重复补查" }
            return "补查 \(n) 篇 · 补齐 \(filled ?? 0) 篇" + (waitingIssue == nil ? "" : " · 部分来源受限")
        }
        if sources == 0 { return reason ?? "未能更新" }
        let result = "完成 \(completed)/\(sources) · 新增 \(added) 篇" + ((filled ?? 0) > 0 ? " · 补齐 \(filled ?? 0) 篇" : "")
        if pending.isEmpty { return result + (stopped ? " · 已停止" : "") }
        return result + " · " + (stopped ? "已停止" : "\(pending.count) 项未完成")
    }
}
struct InboxCalendar: Decodable {
    let days: [String:Int]
    let months: [String:Int]
    let cursor: String?
    let receipt: String?
}
private struct FeedStatus: Decodable { let report: InboxReport?; let running: Bool; let stage: String?; let last_refresh: String?; let counts: FeedCounts? }
struct FeedAny: Decodable {}
private struct FeedFetched: Decodable {
    let converting: Bool, duplicate: Bool
    enum K: String, CodingKey { case job, duplicate }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: K.self)
        converting = c.contains(.job) && !((try? c.decodeNil(forKey: .job)) ?? true)
        duplicate = c.contains(.duplicate) && !((try? c.decodeNil(forKey: .duplicate)) ?? true)
    }
}

// The page offset is only a fallback if another device moved the selected row.
// Anchor IDs always win, including on page boundaries after a decision.
struct InboxScope: Equatable, Codable {
    var state = "new"
    var source = ""
    var month = ""
    var day = ""
    var quality = ""
    var project = ""
    var query = ""
    var filtered: Bool { self != InboxScope(state: state) }
    var isQueue: Bool { state == "new" && !filtered }

    func parameters(offset: Int, limit: Int, anchor: String?, presentation: InboxPresentation = .split) -> [String:String] {
        var result = ["state":state, "offset":String(max(0,offset)), "limit":String(limit)]
        if presentation == .journals { result["order"] = "journal" }
        var term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        term = term.replacingOccurrences(of: #"^(?:https?://(?:dx\.)?doi\.org/|doi:\s*)"#, with: "", options: [.regularExpression,.caseInsensitive])
        for (k,v) in [("q",term),("source",source),("month",month),("day",day),("quality",quality),("project",project),("anchor",anchor ?? "")] where !v.isEmpty {
            result[k] = v
        }
        return result
    }
}

struct InboxBookmark: Codable {
    var scope: InboxScope
    var anchor: String?
    var offset: Int

    static func next(_ rows: [FeedItem], current: String?, removing: Set<String>) -> String? {
        guard let current, let i = rows.firstIndex(where: { $0.id == current }) else { return nil }
        if !removing.contains(current) { return current }
        return rows.dropFirst(i+1).first { !removing.contains($0.id) }?.id
            ?? rows.prefix(i).last { !removing.contains($0.id) }?.id
    }
}

struct InboxSheet: Identifiable {
    enum Kind { case sources, reports, trace, note, project, fetch, compare }
    let id = UUID()
    let kind: Kind
    let rows: [FeedItem]
    init(_ kind: Kind, _ rows: [FeedItem] = []) { self.kind = kind; self.rows = rows }
}

@MainActor final class Inbox: ObservableObject {
    static let shared = Inbox()
    static let states: [(key:String,name:String)] = [("new","待筛"),("wanted","想读"),("all","历史"),("later","稍后"),("waiting","等摘要"),("ignored","已略过"),("fetched","已取回"),("library","书库已有"),("archived","仅存档")]
    static func name(_ state: String) -> String { states.first { $0.key == state }?.name ?? state }
    static let qualities = [("","全部资料"),("full","有摘要"),("none","缺摘要"),("both","双语摘要"),("filled","后补摘要"),("unavailable","未提供摘要"),("multi","跨日收录"),("check","待核对")]
    static let pageSize = 200

    @Published private(set) var presentation: InboxPresentation = .split
    private(set) var journalCounts: [String:Int] = [:]
    @Published var sources: [FeedSource] = []
    @Published var items: [FeedItem] = []
    @Published var scope = InboxScope()
    @Published var total = 0
    @Published var offset = 0
    @Published var calendar = InboxCalendar(days: [:], months: [:], cursor: nil, receipt:nil)
    @Published var counts = FeedCounts()
    @Published var unread = 0
    @Published var current: String?
    @Published var picked: [FeedItem] = []
    @Published var multiple = false
    @Published var loading = false
    @Published var loaded = false
    @Published var updating = false
    @Published var running = false
    @Published var stage = ""
    @Published var lastRefresh: String?
    @Published var report: InboxReport?
    @Published var fetching = Set<String>()
    @Published var sheet: InboxSheet?
    @Published var loadFailure: String?
    private enum UndoAction {
        case decision([String:String], String)
        case note(String,String,String)
    }
    private struct UndoEntry {
        let location: InboxBookmark
        let action: UndoAction
    }
    @Published private var undoStack: [UndoEntry] = []
    private var seq = 0
    private var statusSeq = 0
    private var calendarSeq = 0
    private var watching: Task<Void,Never>?
    private var cursorTask: Task<Void,Never>?
    private var queueAnchor: String?
    private var marks: [String:InboxBookmark] = [:]
    private var storageKey: String { "inbox.location.2." + Core.deskScope }

    var location: InboxBookmark { InboxBookmark(scope:scope, anchor:current, offset:offset) }
    var pending: Bool { report?.pending.contains(where: { id in sources.contains { $0.id == id } }) ?? false }
    var item: FeedItem? { current.flatMap { id in items.first { $0.id == id } } }
    var selected: [FeedItem] { multiple ? picked : item.map { [$0] } ?? [] }
    var canUndo: Bool { !undoStack.isEmpty && !updating && !loading }
    var page: Int { offset / Self.pageSize }
    var hasNext: Bool { offset + items.count < total }
    var busy: Bool { loading || updating }

    private func remember() {
        guard loaded else { return }
        marks[scope.state] = location
        if scope.isQueue { queueAnchor = current }
        if let data = try? JSONEncoder().encode(location) { UserDefaults.standard.set(data, forKey:storageKey) }
    }

    // All cursor writes are explicit selections or decisions. Loading a row from sync
    // must not emit a second write (or overwrite a still-pending local selection).
    func select(_ id: String, write: Bool = true) {
        guard items.contains(where: { $0.id == id }) else { return }
        current = id
        remember()
        if write && scope.isQueue { saveCursor(id) }
    }

    private func saveCursor(_ id: String) {
        cursorTask?.cancel()
        cursorTask = Task {
            do {
                try await Task.sleep(for:.milliseconds(240))
                _ = try await API.post(FeedAny.self,"feeds/cursor",body:["id":id])
                SyncCenter.shared.flush(after:0.45)
            } catch {
                if !Task.isCancelled { Toast.show("续筛位置尚未同步，已保留本机位置",error:true) }
            }
            if !Task.isCancelled { cursorTask = nil }
        }
    }

    func openProject(_ id: String) {
        remember()
        scope = InboxScope(state:"all", project:id)
        resetList()
    }

    func loadAll(resume: Bool = false) async {
        if resume, !loaded, scope == InboxScope(), let data = UserDefaults.standard.data(forKey:storageKey),
           let saved = try? JSONDecoder().decode(InboxBookmark.self,from:data), Self.states.contains(where: { $0.key == saved.scope.state }) {
            scope = saved.scope
            current = saved.anchor
            offset = max(0,saved.offset)
        }
        let old = scope
        async let a: Void = loadSources()
        async let b: Void = loadCalendar(resume:resume)
        async let c: Void = loadStatus()
        _ = await (a,b,c)
        if scope == old, !Task.isCancelled { await loadItems(anchor:current) }
    }

    func loadCalendar(resume: Bool = false) async {
        calendarSeq += 1; let request = calendarSeq
        do {
            let incoming = try await API.get(InboxCalendar.self,"feeds/history")
            guard request == calendarSeq else { return }
            let changed = calendar.cursor != incoming.cursor
            calendar = incoming
            if cursorTask == nil, let cursor = incoming.cursor, changed || queueAnchor == nil {
                guard !cursor.isEmpty else { queueAnchor = nil; return }
                queueAnchor = cursor
                if scope.isQueue && (resume || changed) && !updating && !multiple { current = cursor }
            }
        } catch {
            if request == calendarSeq && !Task.isCancelled { Toast.show("未能读取收录日期 · " + error.localizedDescription, error:true) }
        }
    }

    func loadSources() async {
        if let r = try? await API.get(FeedSourcesOut.self, "feeds/sources") { sources = r.sources }
    }

    func changePresentation(_ mode: InboxPresentation) async {
        guard !busy, mode != presentation, mode != .focus || !multiple else { return }
        if mode == .journals || presentation == .journals {
            // Re-anchor by ID. A new sort order can place the same article on a different page.
            await loadItems(anchor:current, start:0, switchingTo:mode)
        } else {
            presentation = mode
        }
    }

    func loadItems(anchor: String? = nil, start: Int? = nil, last: Bool = false,
                   switchingTo mode: InboxPresentation? = nil) async {
        let order = mode ?? presentation
        seq += 1; let me = seq, request = scope
        loading = true
        defer { if me == seq { loading = false } }
        var start = max(0,start ?? offset)
        do {
            let q = request.parameters(offset:start, limit:Self.pageSize, anchor:anchor, presentation:order)
            var r = try await API.get(FeedItemsOut.self,"feeds/items",q)
            guard me == seq, scope == request else { return }
            if r.items.isEmpty, r.total > 0, start > 0 {
                start = (r.total-1) / Self.pageSize * Self.pageSize
                r = try await API.get(FeedItemsOut.self,"feeds/items",request.parameters(offset:start,limit:Self.pageSize,anchor:nil,presentation:order))
            }
            guard me == seq, scope == request else { return }
            let ids = Set(r.items.map(\.id))
            journalCounts = r.journal_counts ?? [:]
            if let mode { presentation = mode }
            items = r.items
            current = anchor.flatMap { ids.contains($0) ? $0 : nil } ?? (last ? items.last?.id : items.first?.id)
            if multiple {
                let updated = Dictionary(uniqueKeysWithValues:items.map { ($0.id,$0) })
                picked = picked.map { updated[$0.id] ?? $0 }
            }
            offset = r.offset; total = r.total; counts = r.counts; loaded = true; loadFailure = nil
            if !scope.filtered { unread = counts.of("new") }
            remember()
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled || me != seq { return }
            loadFailure = error.localizedDescription
            Toast.show(error.localizedDescription,error:true)
        }
    }

    func changeScope(_ target: InboxScope, restore: Bool = false) {
        let saved = restore ? marks[target.state] : nil
        let next = saved?.scope ?? target
        let id = next.isQueue ? queueAnchor : saved?.anchor
        guard next != scope else { return }
        remember()
        scope = next
        resetList()
        Task { await loadItems(anchor:id,start:saved?.offset ?? 0) }
    }

    func resetList() {
        seq += 1
        items = []; current = nil; total = 0; offset = 0
        loaded = false; loading = false; loadFailure = nil
        clearSelection()
    }

    func move(_ direction: Int) async {
        guard !busy, let i = items.firstIndex(where: { $0.id == current }) else { return }
        if items.indices.contains(i+direction) { select(items[i+direction].id) }
        else if direction > 0 && hasNext || direction < 0 && offset > 0 { await turnPage(direction) }
    }

    func turnPage(_ direction: Int) async {
        guard !busy else { return }
        await loadItems(start:offset+direction*Self.pageSize,last:direction<0)
        if scope.isQueue, loadFailure == nil { saveCursor(current ?? "") }
    }

    func clearSelection() { multiple = false; picked.removeAll() }
    func toggle(_ row: FeedItem) {
        multiple = true
        if let i = picked.firstIndex(where: { $0.id == row.id }) { picked.remove(at:i) }
        else { picked.append(row) }
    }
    func togglePage() {
        let pageIDs = Set(items.map(\.id))
        let ids = Set(picked.map(\.id))
        if pageIDs.isSubset(of:ids) { picked.removeAll { pageIDs.contains($0.id) } }
        else { picked.append(contentsOf:items.filter { !ids.contains($0.id) }) }
    }


    func loadStatus() async {
        statusSeq += 1; let request = statusSeq
        guard let s = try? await API.get(FeedStatus.self, "feeds/status"), request == statusSeq else { return }
        running = s.running; stage = s.stage ?? ""; lastRefresh = s.last_refresh; report = s.report
        if let c = s.counts { unread = c.of("new"); if !scope.filtered { counts = c } }
        if running { watch() }
    }

    private func addUndo(_ action: UndoAction, at location: InboxBookmark) {
        undoStack.append(.init(location:location,action:action))
        if undoStack.count > 100 { undoStack.removeFirst() }
    }

    func mark(_ rows: [FeedItem], _ to: String) async {
        guard !busy, !rows.isEmpty, !rows.contains(where: { fetching.contains($0.id) }) else { return }
        let rows = rows.filter { $0.state != to || $0.conflict == true }
        guard !rows.isEmpty else { return }
        guard rows.count <= 500 else { Toast.show("每次最多处理 500 篇，请减少选择",error:true); return }
        let ids = rows.map(\.id), old = Dictionary(uniqueKeysWithValues:rows.map { ($0.id,$0.state) })
        let previous = InboxBookmark(scope:scope, anchor:rows.first?.id, offset:offset)
        let next = InboxBookmark.next(items,current:current,removing:Set(ids))
        let boundary = hasNext && current == items.last?.id && rows.count == 1
        updating = true
        defer { updating = false }
        do {
            _ = try await API.post(FeedAny.self,"feeds/items",body:["ids":ids,"state":to,"expected":old])
            if rows.allSatisfy({ $0.conflict != true }) { addUndo(.decision(old,to),at:previous) }
            else { undoStack.removeAll() }
            if scope == previous.scope {
                clearSelection()
                let target = scope.state == "all" ? (rows.count == 1 ? previous.anchor : current) : next
                let useLast = boundary && scope.state != "all"
                await loadItems(anchor:useLast ? nil : target, last:useLast)
                if scope.isQueue, loadFailure == nil { saveCursor(current ?? "") }
            }
            if scope.filtered { await loadStatus() }
            SyncCenter.shared.flush(after:0.5)
            Toast.show("已移至「\(Self.name(to))」" + (ids.count > 1 ? " · \(ids.count) 篇" : ""))
        } catch {
            Toast.show(error.localizedDescription,error:true)
            if case APIError.http(409,_) = error { await loadItems(anchor:current) }
        }
    }

    func saveNote(_ row: FeedItem, text: String) async throws {
        let old = row.note ?? ""
        if old == text && row.conflict != true { return }
        _ = try await API.post(FeedAny.self,"feeds/items/\(row.id)/note",body:["note":text,"expected":old])
        if row.conflict != true { addUndo(.note(row.id,old,text),at:location) }
        else { undoStack.removeAll() }
        SyncCenter.shared.flush(after:0.5)
        await loadItems(anchor:current)
    }

    func undo() async {
        guard canUndo, let entry = undoStack.last else { return }
        updating = true
        defer { updating = false }
        do {
            switch entry.action {
            case let .decision(before, after):
                _ = try await API.post(FeedAny.self,"feeds/items",body:["states":before,"expected":before.mapValues { _ in after }])
            case let .note(id,old,now):
                _ = try await API.post(FeedAny.self,"feeds/items/\(id)/note",body:["note":old,"expected":now])
            }
            _ = undoStack.popLast()
            let target = entry.location
            scope = target.scope; resetList()
            await loadItems(anchor:target.anchor,start:target.offset)
            if scope.isQueue, loadFailure == nil { saveCursor(current ?? "") }
            if scope.filtered { await loadStatus() }
            SyncCenter.shared.flush(after:0.5)
            Toast.show("已撤销")
        } catch {
            if case APIError.http(409,_) = error {
                _ = undoStack.popLast()
                await loadItems(anchor:current)
            }
            Toast.show(error.localizedDescription,error:true)
        }
    }

    func fetch(_ rows: [FeedItem]) async {
        let todo = rows.filter { $0.canFetch && !fetching.contains($0.id) }.map(\.id)
        guard !todo.isEmpty else { return }
        fetching.formUnion(todo)
        var done = 0, converting = 0, dup = 0, problems: [String] = []
        for id in todo {
            do {
                let r = try await API.post(FeedFetched.self,"feeds/items/\(id)/fetch")
                done += 1; if r.converting { converting += 1 }; if r.duplicate { dup += 1 }
                picked.removeAll { $0.id == id }
            } catch { problems.append(error.localizedDescription) }
            fetching.remove(id)
            if converting > 0 { await Jobs.shared?.refresh(); Jobs.shared?.watch() }
        }
        if picked.isEmpty { multiple = false }
        await loadItems(anchor:current)
        if scope.filtered { await loadStatus() }
        SyncCenter.shared.flush()
        let results = [done > 0 ? "已取回 \(done) 篇" : "", converting > 0 ? "\(converting) 篇正在转换" : "", dup > 0 ? "\(dup) 篇已存在" : "", problems.isEmpty ? "" : "\(problems.count) 篇未取回 · " + problems[0]]
        Toast.show(results.filter { !$0.isEmpty }.joined(separator:" · "),error:done == 0)
    }

    @discardableResult func addSource(kind: String, value: String, label: String = "") async -> String? {
        var body: [String: Any] = ["kind": kind, "value": value]
        if !label.isEmpty { body["label"] = label }
        do {
            _ = try await API.post(FeedSourceOne.self, "feeds/sources", body: body)
            await loadSources()
            SyncCenter.shared.flush()
            return nil
        } catch { return error.localizedDescription }
    }
    func deleteSource(_ s: FeedSource) async {
        do {
            _ = try await API.send(FeedAny.self, "DELETE", "feeds/sources/\(s.id)")
            if scope.source == s.id { scope.source = ""; resetList() }
            await loadAll()
            SyncCenter.shared.flush()
        } catch { Toast.show(error.localizedDescription, error: true) }
    }
    func refresh(source: String? = nil, retry: Bool = false, run: String? = nil, abstractOnly:Bool = false) async {
        guard !running else { return }
        statusSeq += 1; running = true; stage = ""
        var body: [String:Any] = ["retry": retry,"abstractOnly":abstractOnly]
        if let source { body["source"] = source }
        if let run { body["run"] = run }
        do {
            _ = try await API.post(FeedAny.self, "feeds/refresh", body: body)
            watch()
        } catch {
            running = false
            Toast.show(error.localizedDescription, error: true)
            await loadStatus()
        }
    }
    func stop() async {
        do { _ = try await API.post(FeedAny.self, "feeds/stop") }
        catch { Toast.show(error.localizedDescription, error: true) }
    }
    private func watch() {
        guard watching == nil else { return }
        watching = Task {
            var missed = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let s = try? await API.get(FeedStatus.self, "feeds/status", ["progress":"1"]) else {
                    missed += 1
                    if missed < 4 { continue }
                    watching = nil; running = false
                    Toast.show("暂时读不到更新进度，请重新打开收件箱查看", error: true)
                    return
                }
                missed = 0
                running = s.running; stage = s.stage ?? ""; lastRefresh = s.last_refresh; report = s.report
                if !s.running { break }
            }
            watching = nil
            await loadSources(); await loadCalendar(); await loadItems(anchor:current); await loadStatus()
            SyncCenter.shared.flush()
            if !running, let report { Toast.show(report.label, error: report.failed > 0 || (report.sources == 0 && report.abstractOnly != true)) }
        }
    }
    // 「2026-12-10T08:30:00Z」→「12 月 10 日 16:30」
    static func when(_ iso: String?) -> String {
        guard let iso, let d = ISO8601DateFormatter().date(from: iso) ?? { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f.date(from: iso) }() else { return "" }
        let f = DateFormatter(); f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = Calendar.current.isDate(d, equalTo: Date(), toGranularity: .year) ? "M 月 d 日 HH:mm" : "yyyy 年 M 月 d 日"
        return f.string(from: d)
    }
}
