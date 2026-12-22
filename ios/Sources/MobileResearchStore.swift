import SwiftUI
import ReaderSync
import ReaderCore

struct ResearchTransaction {
    let store: SyncStore, recorder: SyncRecorder
    let at = MobileSyncReadingLog.time()
    func write(_ key: SyncKey, _ val: SyncObject) throws {
        guard let record = try recorder.write(key,val,at:at) else {
            throw ReaderError.message("内容超出可同步范围，未保存这次更改。")
        }
        try store.land(record)
    }
    func prepare(_ list: ReaderCollection) throws {
        let id = list.id
        guard !list.isTemporary, try store.get(SyncKey("list",id,"is"))?.val["on"]?.int != 0 else {
            throw ReaderError.message("清单已移除，请返回后重试。")
        }
        let key = SyncKey("list",id,"made")
        if try store.get(key) == nil {
            try write(key, ["created":.int(at)])
            let current = try store.items(c:"list",f:"pos").map { $0.record.val["p"]?.int }
            try write(SyncKey("list",id,"pos"), ["p":.int(SyncOrder.next(after:current))])
        }
        let name = SyncKey("list",id,"name")
        if try store.get(name) == nil { try write(name,MobileSyncReadingLog.name(list)) }
    }
    func update(_ list: ReaderCollection, base: ResearchItem, changes: [String:SyncObject]) throws {
        for (f,v) in changes {
            let k = SyncKey("list",list.id,f)
            let live = try store.get(k)?.val
            let prior = (live?.isCleared == true ? nil : live)
            if prior == v || (prior == nil && v.isCleared) { continue }
            guard prior == base.attrs[f] else { throw ReaderError.message("其他设备已修改这份内容。请先重新打开，原有内容已保留。") }
            try write(k,v)
        }
    }
    func saveCell(_ list: ReaderCollection, col: SyncColumn, id: String, json: String) throws {
        let k = list.id + "/" + col.id
        guard try store.get(SyncKey("col",k,"is"))?.val["on"]?.int != 0,
              try store.get(SyncKey("col",k,"made"))?.val == col.made else {
            throw ReaderError.message("这一列已变更，请重新打开。")
        }
        let cell = SyncKey("col",k,"cell." + SyncID.paper(id))
        let previous = try store.get(cell)?.val, hash = SyncID.question(col.question)
        if previous?["qh"]?.string == hash && previous != col.content(id) {
            let state = try SyncMerge.listState(list.id,in:SyncView(store))
            if try state.columns().first(where: { $0.id == col.id })?.content(id) != col.content(id) {
                throw ReaderError.message("该格已在另一台设备更新，请先重新打开。")
            }
        }
        try write(cell,["qh":.str(hash),"j":.str(json)])
    }
}

struct InboxUpdate {
    struct Failure: Identifiable {
        let id: String, label: String, reason: String
    }
    let sources: [ResearchFeed]
    let request = UUID()
    var reportID: String?
    var abstractOnly = false
    var abstractSummary: String?
    var stage = ""
    var completed = 0, added = 0, filled = 0
    var saved = Set<String>()
    var failures = [Failure]()
    var stopRequested = false
    var issue: String?
    var finishedAt: Date?

    var remainingIDs: Set<String> {
        abstractOnly ? [] : Set(sources.map(\.id)).subtracting(saved)
    }
    func remaining(in active: [ResearchFeed]) -> [ResearchFeed] {
        let pending = remainingIDs
        let current = Dictionary(uniqueKeysWithValues: active.map { ($0.id,$0) })
        return sources.filter { pending.contains($0.id) && current[$0.id]?.payload["created"] == $0.payload["created"] }
    }
}

private final class InboxStop: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func stop() { lock.withLock { value = true } }
    var requested: Bool { lock.withLock { value } }
}

struct InboxUndo {
    let before: ResearchCandidate
    let after: ResearchCandidate
    let isNote: Bool
    let cursor: String
    let engine: MobileSyncEngine
}

@MainActor final class MobileResearchStore: ObservableObject {
    @Published var data = ResearchSnapshot() { didSet { revision &+= 1 } }
    @Published var message: String?
    @Published private(set) var inboxUpdate: InboxUpdate?
    @Published private(set) var checkedAbstracts = Set<String>()
    @Published private(set) var reports = [InboxRefreshReport]()
    @Published private(set) var inboxUndo: InboxUndo?
    private var stop: InboxStop?
    var fetching: Bool { inboxUpdate != nil && inboxUpdate?.finishedAt == nil }
    @Published var operation: String?
    @Published var task: Task<Void,Never>?
    private var cache = [ResearchCandidate]() {
        didSet { cachedByID = Dictionary(uniqueKeysWithValues:cache.map { ($0.id,$0) }) }
    }
    private var cachedByID = [String:ResearchCandidate]()
    private var cacheVersion = 0
    private var revision = 0
    private var reloading: Task<Void,Never>?
    private var recovered = ""
    @Published private(set) var canLoadMoreReports = false

    func item(_ id: String) -> ResearchItem { data.info[id] ?? ResearchItem() }
    func load() throws {
        guard let engine = MobileIntelligence.researchEngine else { throw ReaderError.message("正在连接资料库，请稍后重试。") }
        data = try engine.transaction { store,_ in try ResearchSnapshot(store,cached:cache) }
    }
    // Only accept a projection if no tap or local write has committed since
    // it was requested. Coalesce repeated notifications for the same exchange.
    func refresh() {
        reloading?.cancel()
        guard let engine = MobileIntelligence.researchEngine else { return }
        reloading = Task { @MainActor in
            await Task.yield()
            do { try await self.readSnapshot(engine) }
            catch { if !Task.isCancelled { self.message = error.localizedDescription } }
        }
    }
    private func readSnapshot(_ engine: MobileSyncEngine) async throws {
        while !Task.isCancelled, MobileIntelligence.researchEngine === engine {
            let token = revision, records = cache
            let snapshot = try await Task.detached(priority:.userInitiated) {
                try engine.transaction { store,_ in try ResearchSnapshot(store,cached:records) }
            }.value
            guard !Task.isCancelled, MobileIntelligence.researchEngine === engine else { return }
            if token == revision {
                data = snapshot
                return
            }
        }
    }
    func loadMoreReports() async {
        guard canLoadMoreReports,let engine = MobileIntelligence.researchEngine else { return }
        let count = reports.count
        do {
            let app = try await MobileIntelligence.kernel().app
            let older = try await Task.detached {
                try ResearchCatalog.inboxReports(using:app,limit:50,offset:count)
            }.value
            guard MobileIntelligence.researchEngine === engine, count == reports.count else { return }
            let current = Set(reports.map(\.id))
            reports += older.filter { !current.contains($0.id) }
            canLoadMoreReports = older.count == 50
        } catch { message = error.localizedDescription }
    }
    func recent() async {
        guard !fetching, let engine = MobileIntelligence.researchEngine else { return }
        cacheVersion += 1
        let request = cacheVersion
        do {
            let app = try await MobileIntelligence.kernel().app
            let (records, oldReports, checks) = try await Task.detached {
                (try ResearchCatalog.cached(app), try ResearchCatalog.inboxReports(using:app), try ResearchCatalog.checkedAbstracts(using:app))
            }.value
            guard !Task.isCancelled, request == cacheVersion, MobileIntelligence.researchEngine === engine else { return }
            // An interrupted fetch may have committed to CoreApp before the
            // journal received it. Only publish the current generation's hits.
            if let last = oldReports.first, recovered != engine.device + last.id {
                let ids = Set(last.details.filter { $0.status == "complete" }.map(\.id))
                if last.abstractOnly == true || !ids.isEmpty {
                    try await Task.detached(priority:.utility) {
                        guard MobileIntelligence.researchEngine === engine else { throw CancellationError() }
                        try engine.transaction { store,recorder in
                            if last.abstractOnly == true {
                                let active = Set(try store.items(c:"feed",f:"made").map { $0.record.key.k })
                                try ResearchCatalog.publishBackfills(records,sourceIDs:active,store:store,recorder:recorder)
                            } else {
                                try ResearchCatalog.publish(records,sourceIDs:ids,store:store,recorder:recorder)
                            }
                        }
                    }.value
                    MobileSyncLink.changed()
                }
                guard !Task.isCancelled, request == cacheVersion, MobileIntelligence.researchEngine === engine else { return }
                recovered = engine.device + last.id
            }
            cache = records
            checkedAbstracts = checks
            reports = oldReports
            canLoadMoreReports = oldReports.count == 50
            reloading?.cancel()
            try await readSnapshot(engine)
        } catch {
            if request == cacheVersion, MobileIntelligence.researchEngine === engine { message = error.localizedDescription }
        }
    }
    func act(_ body: () throws -> Void) {
        do { try body() } catch { message = error.localizedDescription }
    }
    func edit(_ list: ReaderCollection? = nil, _ block: (ResearchTransaction) throws -> Void) throws {
        guard let engine = MobileIntelligence.researchEngine else { throw ReaderError.message("正在连接资料库，请稍后重试。") }
        data = try engine.transaction { store,recorder in
            let journal = ResearchTransaction(store:store,recorder:recorder)
            if let list { try journal.prepare(list) }
            try block(journal)
            return try ResearchSnapshot(store,cached:cache)
        }
        MobileSyncLink.changed()
    }
    func update(_ list: ReaderCollection, base: ResearchItem, changes: [String:SyncObject]) throws {
        try edit(list) { try $0.update(list,base:base,changes:changes) }
    }
    func addEntry(_ list: ReaderCollection, text: String, date: Date) throws {
        let f = DateFormatter(); f.locale = Locale(identifier:"en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"
        guard text.count <= 2000, item(list.id).entries.count < 500 else { throw ReaderError.message("每条最多 2000 字，每个项目最多 500 条。") }
        try edit(list) { try $0.write(SyncKey("log",list.id + "/" + SyncID.newLog(),"made"),["text":.str(text),"date":.str(f.string(from:date))]) }
    }
    func column(_ list: ReaderCollection, name: String, question: String) throws {
        guard name.count <= 40, question.count <= 300 else { throw ReaderError.message("列名最多 40 字，问题最多 300 字。") }
        let key = list.id + "/" + SyncID.column(name)
        try edit(list) { tx in
            let state = try SyncMerge.listState(list.id,in:SyncView(tx.store))
            let columns = try state.columns()
            guard columns.count < ResearchCatalog.columnsMax else { throw ReaderError.message("最多可添加 \(ResearchCatalog.columnsMax) 列。") }
            guard !columns.contains(where: { $0.title == name }) else { throw ReaderError.message("已有同名列。") }
            let flag = SyncKey("col",key,"is")
            if try tx.store.get(flag)?.val["on"]?.int == 0 { try tx.write(flag,["on":1]) }
            try tx.write(SyncKey("col",key,"made"),["name":.str(name),"question":.str(question),"created":.int(tx.at)])
        }
    }
    // Keep the tap path independent of the size of the user's archive.
    // The cursor and decision are committed together, before advancing the UI.
    private func change(_ row: ResearchCandidate, next: String?, note: Bool, remember: Bool,
                        apply: (ResearchTransaction) throws -> Void) throws {
        guard let engine = MobileIntelligence.researchEngine else { throw ReaderError.message("正在连接资料库，请稍后重试。") }
        let priorCursor = data.cursor
        let updated = try engine.transaction { store, recorder -> ResearchCandidate in
            let tx = ResearchTransaction(store:store,recorder:recorder)
            try apply(tx)
            if let next, next != priorCursor {
                try ResearchCatalog.resume(next,store:store,recorder:recorder,at:tx.at)
            }
            guard let result = try ResearchCatalog.candidate(row.id,store:store,feeds:data.feeds,cached:cachedByID[row.id]) else {
                throw ReaderError.message("这篇文献的来源已变更，未保存本次操作。")
            }
            return result
        }
        data.replace(updated)
        if let next { data.cursor = next }
        inboxUndo = remember ? InboxUndo(before:row,after:updated,isNote:note,cursor:priorCursor,engine:engine) : nil
        MobileSyncLink.changed()
    }
    func decide(_ row: ResearchCandidate, _ state: String, next: String? = nil) throws {
        try change(row,next:next,note:false,remember:!row.conflict) { tx in
            try ResearchCatalog.decide(row,state:state,store:tx.store,recorder:tx.recorder,at:tx.at)
        }
    }
    func choose(_ row: ResearchCandidate, _ status: String) {
        act { try decide(row,status) }
    }
    func annotate(_ row: ResearchCandidate, note: String) throws {
        try change(row,next:nil,note:true,remember:!row.conflict) { tx in
            try ResearchCatalog.annotate(row,note:note,store:tx.store,recorder:tx.recorder,at:tx.at)
        }
    }
    @discardableResult func undoInbox() throws -> String {
        guard let u = inboxUndo, MobileIntelligence.researchEngine === u.engine,
              let live = data.candidate(u.before.id), !live.conflict,
              live.value["at"] == u.after.value["at"], live.decision == u.after.decision,
              live.note == u.after.note else {
            inboxUndo = nil
            throw ReaderError.message("该记录已更改，无法直接撤销。请先查看收录历史。")
        }
        try change(live,next:u.isNote || u.cursor.isEmpty ? nil : u.cursor,note:u.isNote,remember:false) { tx in
            if u.isNote {
                try ResearchCatalog.annotate(live,note:u.before.note,store:tx.store,recorder:tx.recorder,at:tx.at)
            } else {
                try ResearchCatalog.decide(live,state:u.before.decision,store:tx.store,recorder:tx.recorder,at:tx.at)
            }
        }
        return live.id
    }
    func resume(_ id: String) {
        guard id != data.cursor, !id.isEmpty else { return }
        act {
            guard let engine = MobileIntelligence.researchEngine else { throw ReaderError.message("正在连接资料库，请稍后重试。") }
            try engine.transaction { store,recorder in
                try ResearchCatalog.resume(id,store:store,recorder:recorder,at:MobileSyncReadingLog.time())
            }
            data.cursor = id
            MobileSyncLink.changed()
        }
    }
    func assign(_ rows: [ResearchCandidate], to list: ReaderCollection, library: InboxLibrary,
                experience: LibraryExperienceStore) throws {
        guard item(list.id).kind == .project, let current = experience.collection(list.id), !current.isTemporary,
              !rows.isEmpty, rows.allSatisfy({ data.candidate($0.id) != nil }) else {
            throw ReaderError.message("文章或项目已变更，请重新选择。")
        }
        let docs = rows.compactMap { library.match($0)?.id }
        try edit(current) { tx in
            guard try tx.store.get(SyncKey("list",current.id,"kind"))?.val["v"]?.string == "project" else {
                throw ReaderError.message("该项目已变更，请重新选择。")
            }
            try ResearchCatalog.assign(rows,project:current.id,store:tx.store,recorder:tx.recorder,at:tx.at)
        }
        if !docs.isEmpty {
            experience.add(docs,to:current.id)
            guard docs.allSatisfy({ experience.contains($0,in:current.id) }) else {
                throw ReaderError.message("项目已保留题录，但本机书库关联尚未完成。可再次加入同一项目。")
            }
        }
    }
    func subscribe(_ feed: ResearchFeed, editing: ResearchFeed? = nil) throws {
        try edit { tx in
            let id = editing?.id ?? feed.id
            let flag = SyncKey("feed",id,"is"), key = SyncKey("feed",id,"made")
            let removed = try tx.store.get(flag)?.val["on"]?.int == 0
            let existing = try tx.store.get(key)?.val
            if let editing {
                guard !removed, var payload = existing,
                      payload["created"] == editing.payload["created"] else {
                    throw ReaderError.message("订阅已变更，请重新打开。")
                }
                // Keep the subscription identity and all previously matched papers.
                payload["label"] = .str(feed.label)
                try tx.write(key,payload)
            } else {
                guard removed || existing == nil else { throw ReaderError.message("已订阅这个来源。") }
                if removed { try tx.write(flag,["on":1]) }
                try tx.write(key,feed.payload)
            }
        }
    }
    func unsubscribe(_ feed: ResearchFeed) throws {
        try edit { tx in
            guard try tx.store.get(SyncKey("feed",feed.id,"made"))?.val["created"] == feed.payload["created"],
                  try tx.store.get(SyncKey("feed",feed.id,"is"))?.val["on"]?.int != 0 else {
                throw ReaderError.message("订阅已变更，请重新打开。")
            }
            // Keep a paper's only discovery reachable even when its source
            // disappears. Shared matches and deliberate decisions stay put.
            let live = try ResearchCatalog.candidates(tx.store,feeds:data.feeds,cached:cache)
            for row in live where row.decision == "new" && row.sources == [feed.id] && !row.conflict {
                try ResearchCatalog.decide(row,state:"archived",store:tx.store,recorder:tx.recorder,at:tx.at)
            }
            try tx.write(SyncKey("feed",feed.id,"is"),["on":0])
        }
    }
    func stopUpdating() {
        guard fetching else { return }
        inboxUpdate?.stopRequested = true
        stop?.stop()
    }
    func retryRemaining() async {
        guard let update = inboxUpdate, !fetching else { return }
        await fetch(update.remaining(in:data.feeds), retryOf:update.reportID)
    }
    func retry(_ report: InboxRefreshReport) async {
        let pending = data.feeds.filter { report.pending.contains($0.id) }
        guard !pending.isEmpty else { message = "未完成的订阅已移除。"; return }
        await fetch(pending,retryOf:report.id)
    }
    func fetch(_ requested: [ResearchFeed],retryOf: String? = nil, abstractOnly:Bool = false) async {
        guard !fetching, !Task.isCancelled else { return }
        guard let engine = MobileIntelligence.researchEngine else {
            message = "正在连接资料库，请稍后重试。"; return
        }
        var active = Dictionary(uniqueKeysWithValues: data.feeds.map { ($0.id, $0) })
        let sources = requested.compactMap { active.removeValue(forKey: $0.id) }
        guard abstractOnly || !sources.isEmpty else { return }
        cacheVersion += 1
        let update = InboxUpdate(sources:sources,abstractOnly:abstractOnly)
        let cancellation = InboxStop()
        stop = cancellation
        inboxUpdate = update
        defer {
            stop = nil
            if MobileIntelligence.researchEngine === engine { inboxUpdate?.finishedAt = Date() }
            else { inboxUpdate = nil }
        }
        do {
            let app = try await MobileIntelligence.kernel().app
            guard MobileIntelligence.researchEngine === engine, !cancellation.requested, !Task.isCancelled else { return }
            let scope = retryOf == nil ? sources : data.feeds
            let includeArchived = retryOf == nil && scope.count == data.feeds.count
            let candidates = data.candidates
            let report = try await withTaskCancellationHandler {
                try await Task.detached(priority:.utility) { [weak self] in
                    try ResearchCatalog.refreshInbox(scope,using:app,retry:retryOf != nil,run:retryOf,waiting:candidates,includeArchived:includeArchived,abstractOnly:abstractOnly,progress:{ stage in
                        Task { @MainActor [weak self] in
                            guard let self, self.fetching, self.inboxUpdate?.request == update.request else { return }
                            self.inboxUpdate?.stage = stage
                            if let n = Int(stage.prefix(while: { $0.isNumber })) {
                                self.inboxUpdate?.completed = max(0, min(n-1,sources.count))
                            }
                        }
                    },cancelled:{ cancellation.requested || MobileIntelligence.researchEngine !== engine })
                }.value
            } onCancel: { cancellation.stop() }
            guard MobileIntelligence.researchEngine === engine else { return }
            inboxUpdate?.reportID = report.id
            inboxUpdate?.completed = report.completed + report.failed
            inboxUpdate?.stopRequested = report.stopped
            inboxUpdate?.issue = report.reason ?? report.waitingIssue
            inboxUpdate?.filled = report.filled
            inboxUpdate?.abstractSummary = report.abstractSummary
            inboxUpdate?.stage = "正在保存"
            let complete = Set(report.details.filter { $0.status == "complete" }.map(\.id))
            inboxUpdate?.failures = report.details.filter { $0.status == "failed" }.map {
                .init(id:$0.id,label:$0.label,reason:$0.reason ?? "未查完")
            }
            reports = [report] + reports.filter { $0.id != report.id }
            if abstractOnly || !complete.isEmpty {
                try await publish(abstractOnly ? Set(sources.map(\.id)) : complete,app:app,engine:engine)
            }
        } catch {
            inboxUpdate?.issue = error.localizedDescription
        }
    }
    private func publish(_ batch: Set<String>, app: CoreApp, engine: MobileSyncEngine) async throws {
        let (records,checks) = try await Task.detached(priority:.utility) {
            (try ResearchCatalog.cached(app),try ResearchCatalog.checkedAbstracts(using:app))
        }.value
        guard MobileIntelligence.researchEngine === engine else { throw CancellationError() }
        guard let update = inboxUpdate else { return }
        checkedAbstracts = checks
        let ids = update.abstractOnly ? batch : batch.intersection(update.remaining(in:data.feeds).map(\.id))
        guard update.abstractOnly || !ids.isEmpty else {
            inboxUpdate?.issue = "订阅已变更，结果保留在本机。"
            return
        }
        let known = Set(data.candidates.map(\.id))
        try await Task.detached(priority:.utility) {
            guard MobileIntelligence.researchEngine === engine else { throw CancellationError() }
            try engine.transaction { store, recorder in
                if update.abstractOnly {
                    try ResearchCatalog.publishBackfills(records,sourceIDs:ids,store:store,recorder:recorder)
                } else {
                    try ResearchCatalog.publish(records,sourceIDs:ids,store:store,recorder:recorder)
                }
            }
        }.value
        guard MobileIntelligence.researchEngine === engine else { throw CancellationError() }
        MobileSyncLink.changed()
        cache = records
        reloading?.cancel()
        try await readSnapshot(engine)
        guard MobileIntelligence.researchEngine === engine else { throw CancellationError() }
        if let run = inboxUpdate?.reportID {
            recovered = engine.device + run
            if let index = reports.firstIndex(where: {$0.id == run}), (reports[index].waitingFilled ?? 0) > 0 {
                let current = try ResearchCatalog.confirmedReport(reports[index],candidates:data.candidates,using:app)
                reports[index] = current
                inboxUpdate?.filled = current.filled
                inboxUpdate?.abstractSummary = current.abstractSummary
                inboxUpdate?.issue = current.reason ?? current.waitingIssue
            }
        }
        inboxUpdate?.saved.formUnion(ids)
        inboxUpdate?.added += data.candidates.filter { !known.contains($0.id) && !ids.isDisjoint(with:$0.sources) }.count
    }
}
