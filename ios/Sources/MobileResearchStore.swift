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

@MainActor final class MobileResearchStore: ObservableObject {
    @Published var data = ResearchSnapshot()
    @Published var message: String?
    @Published var fetching = false
    @Published var operation: String?
    @Published var task: Task<Void,Never>?
    private var cache = [ResearchCandidate]()

    func item(_ id: String) -> ResearchItem { data.info[id] ?? ResearchItem() }
    func load() throws {
        guard let engine = MobileIntelligence.researchEngine else { throw ReaderError.message("正在连接资料库，请稍后重试。") }
        data = try engine.transaction { store,_ in try ResearchSnapshot(store,cached:cache) }
    }
    func refresh() {
        do { try load() } catch { message = error.localizedDescription }
    }
    func recent() async {
        do {
            let app = try await MobileIntelligence.kernel().app
            let records = try await Task.detached { try ResearchCatalog.cached(app) }.value
            if !Task.isCancelled { cache = records; try load() }
        } catch { message = error.localizedDescription }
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
    func choose(_ row: ResearchCandidate, _ status: String) {
        act {
            try edit { tx in
                let flag = SyncKey("feeditem",row.id,"is")
                if status == "new" {
                    try tx.write(flag,["on":0])
                } else {
                    if try tx.store.get(flag)?.val["on"]?.int == 0 { try tx.write(flag,["on":1]) }
                    var v = row.value; v["state"] = .str(status); v["at"] = .int(tx.at)
                    try tx.write(SyncKey("feeditem",row.id,"state"),v)
                }
            }
        }
    }
    func subscribe(_ feed: ResearchFeed) throws {
        try edit { tx in
            let flag = SyncKey("feed",feed.id,"is")
            if try tx.store.get(flag)?.val["on"]?.int == 0 { try tx.write(flag,["on":1]) }
            try tx.write(SyncKey("feed",feed.id,"made"),feed.payload)
        }
    }
    func fetch(_ sources: [ResearchFeed]) async {
        guard !fetching else { return }
        fetching = true; defer { fetching = false }
        do {
            let app = try await MobileIntelligence.kernel().app
            var errors = [String]()
            for source in sources where !Task.isCancelled {
                do { _ = try await Task.detached { try ResearchCatalog.fetch(source,using:app) }.value }
                catch { errors.append(source.label + " · " + error.localizedDescription) }
            }
            await recent()
            if !errors.isEmpty { message = errors.joined(separator:"\n") }
        } catch { message = error.localizedDescription }
    }
}
