import Foundation
import ReaderSync

@MainActor enum MobileSyncReading {
    private typealias Log = MobileSyncReadingLog

    // A partially downloaded catalogue can omit local history on first enable.
    // Keep a frozen copy in this library's SQLite journal, never re-seed live files.
    private struct Deferred: Codable {
        struct Field: Codable {
            let category: String, field: String, value: String
            let time: Int64
        }
        let paper: String
        let fields: [Field]
        let membership: [String: Int]
        let created: Int64
    }
    private static let waitingKey = "reading.first.unmatched"

    private static func checkBinding(_ engine: MobileSyncEngine) throws {
        guard MobileSyncLink.engine === engine else { throw ReaderError.message("共享书库已切换，本次同步已停止。") }
    }
    private static func adoptDeferred(_ store: SyncStore, _ recorder: SyncRecorder, snapshot: LibraryExperienceSnapshot) throws {
        guard let db = store as? MobileSyncEngineStore, let saved = try db.control(waitingKey), !saved.isEmpty else { return }
        let pending = try JSONDecoder().decode([Deferred].self, from: Data(saved.utf8))
        var waiting: [Deferred] = []
        let excluded = MobileSyncLink.excludedIDs
        for item in pending where !excluded.contains(item.paper) {
            guard let uid = MobileSyncLink.uid(item.paper) else { waiting.append(item); continue }
            try Log.info(item.paper, uid, recorder)
            for field in item.fields {
                let key = SyncKey(field.category, uid, field.field)
                if try store.own(key) == nil { try recorder.adopt(key, SyncCodec.object(field.value), t: field.time) }
            }
            for (list, index) in item.membership {
                guard snapshot.collections.first(where: { $0.id == list })?.items.contains(item.paper) == true else { continue }
                let key = SyncKey.member(list, uid, "in")
                if try store.get(key) == nil {
                    try recorder.adopt(key, ["on": 1, "added": .int(item.created)], t: 1)
                    try recorder.adopt(.member(list, uid, "pos"), ["p": .int(Int64(index + 1) * SyncOrder.unit)], t: 1)
                }
            }
        }
        if pending.count != waiting.count {
            try db.setControl(waitingKey, waiting.isEmpty ? "" : String(decoding: JSONEncoder().encode(waiting), as: UTF8.self))
        }
    }

    /// The first import reads Mac data before this function, so that existing same-name
    /// lists can share one ID. Never infer removals from missing phone data.
    static func seed(_ engine: MobileSyncEngine, experience: LibraryExperienceStore) async throws {
        try checkBinding(engine)
        var snapshot = try experience.syncSnapshot()
        let before = snapshot.collections
        try engine.transaction { store, recorder in
            let lists = try SyncMerge.lists(in: SyncView(store))
            var used = Set(before.map(\.id))
            let made = Log.time()
            for i in before.indices where !before[i].isTemporary {
                var local = before[i]
                if !local.id.hasPrefix("pl_"), try store.get(SyncKey("list", local.id, "kind")) == nil {
                    let matches = lists.filter {
                        guard !used.contains($0.id), let other = collection($0) else { return false }
                        return other.group == local.group && other.title == local.title
                    }
                    local.id = matches.count == 1 ? matches[0].id : SyncID.list(uuid: local.id)
                    guard used.insert(local.id).inserted else { throw ReaderError.message("本机清单编号重复，已暂停同步。") }
                    snapshot.collections[i] = local
                }
                let id = local.id
                for (field, value) in [
                    ("made", SyncObject([("created", .int(made))])),
                    ("name", Log.name(local)),
                    ("pos", SyncObject([("p", .int(Int64(i) * SyncOrder.unit))]))
                ] {
                    let key = SyncKey("list", id, field)
                    if try store.get(key) == nil { try recorder.adopt(key, value, t: 1) }
                }
                for (index, paper) in local.items.enumerated() {
                    guard let uid = MobileSyncLink.uid(paper) else { continue }
                    try Log.info(paper, uid, recorder)
                    let member = SyncKey.member(id, uid, "in")
                    if try store.get(member) == nil {
                        try recorder.adopt(member, ["on": 1, "added": .int(made)], t: 1)
                        try recorder.adopt(.member(id, uid, "pos"), ["p": .int(Int64(index + 1) * SyncOrder.unit)], t: 1)
                    }
                }
            }
        }
        if before != snapshot.collections { try await experience.applySynced(snapshot) }
        let papers = snapshot.papers, lists = snapshot.collections.filter { !$0.isTemporary }
        let waiting = try await Task.detached(priority: .utility) { () throws -> [Deferred] in
            let ids = Set(MobileSyncLink.paperIDs).union(papers.keys).union(lists.flatMap(\.items)).subtracting(MobileSyncLink.excludedIDs)
            var waiting: [Deferred] = []
            for id in ids {
                try Task.checkCancellation()
                guard MobileSyncLink.engine === engine else { throw CancellationError() }
                if MobileSyncLink.isImportID(id) { continue }
                let uid = MobileSyncLink.uid(id)
                let defaults = UserDefaults.standard
                let state = papers[id] ?? PaperExperience()
                let pos = PositionStore.stored(id)
                let settings = defaults.data(forKey: SpeechSettings.key(id)).flatMap { try? JSONDecoder().decode(SpeechSettings.self, from: $0) }
                var values: [(String, String, SyncObject, Int64)] = []
                if state.readState != .unread {
                    let p = Log.percent(state.progress)
                    let s = p >= 95 ? "done" : state.readState.rawValue
                    values.append(("read", "st", ["s": .str(s), "p": .int(p), "r": 0, "e": SyncStamp.zero.json, "z": 0], 1))
                }
                if let level = state.rating { values.append(("rating", "v", ["level": .int(Int64(level))], 1)) }
                if state.archived == true { values.append(("doc", "arch", ["on": .int(1)], 1)) }
                if let color = state.flag { values.append(("flag", "v", ["color": .str(color)], 1)) }
                if let settings {
                    if settings.voice != (defaults.string(forKey: "reader.voice") ?? "stella") {
                        values.append(("doc", SpeechSettings.voiceField, ["voice": .str(settings.voice)], 1))
                    }
                    if settings.language != (defaults.string(forKey: "reader.language") ?? "all") {
                        values.append(("doc", "lang", ["v": .str(settings.language)], 1))
                    }
                }
                let heard = MobileSyncLink.markdown(id).flatMap { defaults.array(forKey: Log.heardKey(id, $0.path)) as? [Int] }
                let needsBody = uid != nil && (heard?.isEmpty == false || (pos?.block ?? 0) > 0 || pos?.speechUpdatedAt != nil)
                let body = needsBody ? await MobileSyncText.local(id) : nil
                if let pos {
                    let t = pos.readingUpdatedAt.map(Log.time) ?? 1
                    if pos.block > 0 || pos.pdfPage > 0 || pos.readingUpdatedAt != nil {
                        values.append(("pos", "last", ["view": .str(pos.view)], t))
                    }
                    if pos.block > 0 || (pos.view == "text" && pos.readingUpdatedAt != nil) {
                        values.append(("pos", "text", Log.spot(id, block: pos.block, speech: false, body: body), t))
                    }
                    if pos.pdfPage > 0 || (pos.view == "pdf" && pos.readingUpdatedAt != nil) {
                        values.append(("pos", "pdf", ["page": .int(min(SyncCodec.maxInteger - 1, Int64(max(0, pos.pdfPage))) + 1)], t))
                    }
                    if pos.speechUpdatedAt != nil {
                        values.append(("pos", "speech", Log.spot(id, block: pos.speechBlock, speech: true, body: body), pos.speechUpdatedAt.map(Log.time) ?? 1))
                    }
                }
                if let heard, !heard.isEmpty, let body {
                    values.append(("heard", "r." + body.draft, Log.ranges(Set(heard)), 1))
                }
                guard let uid else {
                    var memberships: [String: Int] = [:]
                    for list in lists { memberships[list.id] = list.items.firstIndex(of: id) }
                    if !values.isEmpty || !memberships.isEmpty {
                        let fields = try values.map { try Deferred.Field(category: $0.0, field: $0.1, value: SyncCodec.text($0.2), time: $0.3) }
                        waiting.append(Deferred(paper: id, fields: fields, membership: memberships, created: Log.time()))
                    }
                    continue
                }
                guard !values.isEmpty else { continue }
                guard MobileSyncLink.engine === engine else { throw CancellationError() }
                try engine.transaction { store, recorder in
                    try Log.info(id, uid, recorder)
                    for (c, field, value, t) in values {
                        let key = SyncKey(c, uid, field)
                        if try store.own(key) == nil { try recorder.adopt(key, value, t: t) }
                    }
                }
            }
            return waiting
        }.value
        try checkBinding(engine)
        if !waiting.isEmpty {
            try engine.transaction { store, _ in
                guard let db = store as? MobileSyncEngineStore, try db.control(waitingKey) == nil else { return }
                try db.setControl(waitingKey, String(decoding: JSONEncoder().encode(waiting), as: UTF8.self))
            }
        }
    }

    private static func collection(_ state: SyncListState) -> ReaderCollection? {
        guard let value = state.field("name") else { return nil }
        var title = value["title"]?.string ?? value["name"]?.string ?? ""
        var group = value["group"]?.string ?? ""
        if value["title"] == nil, value["group"] == nil, let bar = title.firstIndex(of: "｜") {
            group = String(title[..<bar]); title = String(title[title.index(after: bar)...])
        }
        guard !title.isEmpty else { return nil }
        return ReaderCollection(id: state.id, group: group, title: title, english: value["en"]?.string ?? "", items: [])
    }

    private static func projectLists(_ view: SyncView, snapshot: inout LibraryExperienceSnapshot) throws {
        let old = Dictionary(snapshot.collections.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result = [old[ReaderCollection.temporaryID] ?? .temporary]
        var seen = Set([ReaderCollection.temporaryID])
        for state in try SyncMerge.lists(in: view) {
            guard var list = collection(state) ?? old[state.id], seen.insert(list.id).inserted else { continue }
            var members = Set<String>()
            list.items = try state.members().compactMap { member in
                guard let paper = view.alias.group(of: member.uid).compactMap(MobileSyncLink.paperID).first,
                      members.insert(paper).inserted else { return nil }
                return paper
            }
            // Private imports have no shared UID. Keep them in the local copy.
            for (index, id) in (old[state.id]?.items ?? []).enumerated() where MobileSyncLink.uid(id) == nil {
                if members.insert(id).inserted { list.items.insert(id, at: min(index, list.items.count)) }
            }
            result.append(list)
        }
        for list in snapshot.collections where !seen.contains(list.id) {
            if try view.store.items(c: "list", k: list.id).isEmpty { result.append(list) }
        }
        snapshot.collections = result
    }

    static func apply(_ engine: MobileSyncEngine, experience: LibraryExperienceStore) async throws {
        try checkBinding(engine)
        var snapshot = try experience.syncSnapshot()
        var landed: [SyncRecord] = []
        var save = false
        let projection = "reading.v31." + SpeechSettings.serviceID
        var backfilled = false
        try engine.transaction { store, recorder in
            try adoptDeferred(store, recorder, snapshot: snapshot)
            let pending = try store.pending()
            let db = store as? MobileSyncEngineStore
            let update = try db?.control("reading.projection") != projection
            guard !pending.isEmpty || update else { return }
            let view = try SyncView(store)
            var docs: [String: Set<SyncKey>] = [:]
            var lists = false
            if update {
                backfilled = true
                for (category, field) in [("rating","v"),("doc","arch"),("doc",SpeechSettings.voiceField)] {
                    for item in try store.items(c: category, f: field) {
                        let key = item.record.key
                        let ids = view.alias.group(of: key.k).compactMap(MobileSyncLink.paperID)
                        if ids.isEmpty { backfilled = false }
                        for id in ids { docs[id, default: []].insert(key) }
                        if field == "arch" { lists = true }
                    }
                }
            }
            for item in pending {
                let record = item.record, key = record.key
                switch key.c {
                case "member", "list":
                    guard key.c == "member" || ["is", "made", "name", "pos"].contains(key.f) else { continue }
                    if key.c == "member", !view.alias.group(of: key.tail).contains(where: { MobileSyncLink.paperID($0) != nil }) { continue }
                    lists = true
                case "alias":
                    lists = true
                    for uid in [key.k, record.val["to"]?.string].compactMap({ $0 }) {
                        for paper in view.alias.group(of: uid).compactMap(MobileSyncLink.paperID) { docs[paper, default: []].insert(key) }
                    }
                    continue // shared with annotations; the controller acknowledges aliases last
                case "doc" where key.f == "info":
                    break
                case "doc", "read", "pos", "flag", "heard", "rating":
                    guard key.c != "doc" || [SpeechSettings.voiceField, "lang", "is", "arch"].contains(key.f) else { continue }
                    let ids = view.alias.group(of: key.k).compactMap(MobileSyncLink.paperID)
                    guard !ids.isEmpty else { continue }
                    for id in ids { docs[id, default: []].insert(key) }
                    if key.c == "doc", key.f == "arch" { lists = true }
                    if key.c == "doc", key.f == "is" { lists = true; continue }
                default: continue
                }
                landed.append(record)
            }
            if lists {
                let old = snapshot.collections
                try projectLists(view, snapshot: &snapshot)
                save = old != snapshot.collections || landed.contains { ["list", "member"].contains($0.key.c) }
            }
            for (id, keys) in docs {
                guard let uid = MobileSyncLink.uid(id) else { continue }
                let doc = try SyncMerge.docState(uid, in: view)
                let full = keys.contains { $0.c == "alias" || ($0.c == "doc" && $0.f == "is") }
                var state = snapshot.papers[id] ?? .init()
                let read = doc.read
                let changedRead = full || keys.contains { $0.c == "read" || ($0.c == "pos" && $0.f == "speech") }
                if changedRead {
                    state.readState = PaperReadState(rawValue: read.shown) ?? .unread
                    state.progress = Double(read.p) / 100
                    if read.z > 0 {
                        state.progressAt = max(state.progressAt, min(Date(), Date(timeIntervalSince1970: Double(read.r) / 1000)))
                    }
                }
                if full || keys.contains(where: { $0.c == "rating" }) {
                    state.rating = doc.rating.flatMap { (1...3).contains($0) ? Int($0) : nil }
                }
                if full || keys.contains(where: { $0.c == "doc" && $0.f == "arch" }) {
                    state.archived = try doc.archived() ? true : nil
                }
                if full || keys.contains(where: { $0.c == "flag" }) { state.flag = doc.flag }
                if full || keys.contains(where: { $0.c == "pos" || $0.c == "read" }) {
                    try Log.applyPosition(id, doc: doc, state: &state, full: full)
                }
                if full || keys.contains(where: { $0.c == "doc" }) { try Log.applySettings(id, doc: doc) }
                if state != (snapshot.papers[id] ?? .init()) { snapshot.papers[id] = state; save = true }
                if keys.contains(where: { $0.c == "read" || $0.c == "flag" || $0.c == "pos" }) { save = true }
            }
        }
        if save { try await experience.applySynced(snapshot) }
        try checkBinding(engine)
        if !landed.isEmpty { try engine.land(landed) }
        if backfilled {
            try engine.transaction { store, _ in
                try (store as? MobileSyncEngineStore)?.setControl("reading.projection", projection)
            }
        }
    }
}
