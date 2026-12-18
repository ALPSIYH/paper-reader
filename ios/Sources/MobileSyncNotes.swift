import Foundation
import ReaderSync

enum MobileSyncNotes {
    static func ms(_ date: Date) -> Int64 {
        let t = (date.timeIntervalSince1970 * 1000).rounded()
        return t.isFinite ? Int64(min(max(1, t), Double(SyncCodec.maxInteger))) : 1
    }
    static func date(_ t: Int64?) -> Date { Date(timeIntervalSince1970: Double(t ?? 1) / 1000) }

    // Only first enable calls seed. Never infer edits/deletions from an absent
    // sidecar at launch. In particular, a crash may leave an older JSON file.
    static func seed(_ engine: MobileSyncEngine) async throws {
        let workspace = ReaderWorkspaceStore.shared, pdf = ReaderPDFMarkStore.shared
        for id in MobileSyncLink.paperIDs {
            try Task.checkCancellation()
            guard let uid = MobileSyncLink.uid(id) else { continue }
            let record = try await workspace.read(id)
            if !record.notes.isEmpty || !record.turns.isEmpty || record.cleared?.isEmpty == false {
                let anchored = record.notes.contains { $0.anchor != nil } || record.turns.contains { $0.anchor != nil }
                let body = anchored ? await MobileSyncText.local(id) : nil
                try await workspace.seed(id, uid: uid, engine: engine, body: body)
                try await ReaderWorkspace.shared.refreshSynced(id)
            }
            try await pdf.seed(id, uid: uid, engine: engine)
        }
    }

    static func apply(_ engine: MobileSyncEngine) async throws {
        let pending = try engine.pending()
        let affected = try engine.transaction { store, _ -> [String: Set<String>] in
            let aliases = try SyncView(store).alias
            var files: [String: Set<String>] = [:]
            for item in pending {
                let key = item.record.key
                let refreshAll = key.c == "alias" || (key.c == "doc" && key.f == "is")
                guard refreshAll || ["note", "ask", "pdfnote"].contains(key.c) else { continue }
                let group = aliases.group(of: item.owner)
                guard let id = MobileSyncLink.paperID(aliases.canon(item.owner)) ??
                        group.compactMap({ MobileSyncLink.paperID($0) }).first else { continue }
                if refreshAll || key.c != "pdfnote" { files[id, default: []].insert("workspace") }
                if refreshAll || key.c == "pdfnote" { files[id, default: []].insert("pdf") }
            }
            return files
        }
        var failure: Error?
        for (id, files) in affected {
            try Task.checkCancellation()
            guard let uid = MobileSyncLink.uid(id) else { continue }
            if files.contains("workspace") {
                do {
                    try await ReaderWorkspaceStore.shared.project(id, uid: uid, engine: engine, body: MobileSyncText.body(id))
                    try await ReaderWorkspace.shared.refreshSynced(id)
                } catch { failure = failure ?? error }
            }
            if files.contains("pdf") {
                do {
                    try await ReaderPDFMarkStore.shared.project(id, uid: uid, engine: engine)
                    await ReaderPDFController.refreshSynced(id)
                } catch { failure = failure ?? error }
            }
        }
        if let failure { throw failure }
    }
}

/// Created within a single engine.transaction. The actor persists the file
/// only after this transaction commits and acknowledges just what it wrote.
struct MobileSyncNoteChanges {
    let recorder: SyncRecorder
    let seed: Bool
    let now = MobileSyncNotes.ms(Date())
    var written: [SyncRecord] = []
    var store: SyncStore { recorder.store }

    // A reconnected phone may have edited its old local copy while the
    // desktop already has a text record for the same ID. Creation time is
    // not an edit time. Preserve a differing original in the recovery list.
    func preserveInitialText(_ made: SyncKey, uid: String, text: String, created: Int64) throws {
        guard let source = try store.get(made) else { return }
        if let owner = source.val["doc"]?.string, owner != uid,
           try !SyncView(store).alias.group(of: uid).contains(owner) {
            throw ReaderError.message("批注或笔记编号与其他文献重复，原文件已保留")
        }
        guard seed, !text.isEmpty, try store.own(made) == nil else { return }
        let key = SyncKey(made.c, made.k, made.c == "note" ? "text" : "note")
        let current = try store.get(key)?.val["text"]?.string ?? (made.c == "note" ? source.val["text"]?.string : nil)
        let removed = try store.get(SyncKey(made.c, made.k, "is"))?.val["on"] == 0
        if removed || (current != nil && current != text) {
            try store.addLost(SyncRecord(key, t: created, d: recorder.device, val: ["text": .str(text)]),
                              removed ? .deleted : .newer)
        }
    }
    mutating func put(_ key: SyncKey, _ value: SyncObject, time: Int64) throws {
        if seed {
            if try store.get(key) == nil { try recorder.adopt(key, value, t: time) }
            return
        }
        let base = try store.landed(key)?.stamp
        if let record = try recorder.write(key, value, base: base, at: now) { written.append(record) }
    }
    mutating func remove(_ kind: String, _ id: String, at t: Int64) throws {
        let key = SyncKey(kind, id, "is")
        if seed {
            try put(key, ["on": 0, "del": .int(t)], time: t)
        } else {
            // Also records follow-up deletions of hidden PDF duplicates.
            try recorder.delete(kind, id, del: t, at: now)
            if let record = try store.own(key)?.record { written.append(record) }
        }
    }
}

/// Take a consistent projection. Text matching and disk writes happen after
/// the SQLite lock is released. A concurrent receive remains pending via land.
struct MobileSyncNoteSnapshot {
    let state: SyncDocState
    let pending: [SyncRecord]
    private let managed: Set<SyncKey>
    private let held: Set<SyncKey>
    private let deleted: [SyncKey: Int64]

    init(_ store: SyncStore, uid: String, kinds: Set<String>) throws {
        let doc = try SyncMerge.docState(uid, in: SyncView(store))
        let blocked = Set(try store.allHeld().filter { kinds.contains($0.c) }.map { SyncKey($0.c, $0.k, "made") })
        var known = Set<SyncKey>(), waiting: [SyncRecord] = [], removed: [SyncKey: Int64] = [:]
        for owner in doc.group {
            for kind in kinds {
                for item in try store.items(owner: owner, c: kind) {
                    let r = item.record, key = SyncKey(kind, r.key.k, "made")
                    guard !blocked.contains(key) else { continue }
                    if r.key.f == "made" { known.insert(key) }
                    if r.key.f == "is", r.val["on"] == 0 { removed[key] = r.val["del"]?.int ?? r.t }
                    if !item.applied { waiting.append(r) }
                }
            }
        }
        state = doc
        managed = known
        pending = waiting.filter { known.contains(SyncKey($0.key.c, $0.key.k, "made")) }
        held = blocked
        deleted = removed
    }
    func owns(_ c: String, _ id: String) -> Bool { managed.contains(SyncKey(c, id, "made")) }
    func protected(_ piece: SyncPiece) -> Bool { held.contains(SyncKey(piece.c, piece.id, "made")) }
    func deletion(_ c: String, _ id: String) -> Int64? { deleted[SyncKey(c, id, "made")] }
}
