import Foundation
import ReaderSync

private extension ReaderWorkspaceStore.Record {
    mutating func migrateIDs(_ id: String) throws {
        var notesSeen = Set<String>(), turnsSeen = Set<String>()
        for i in notes.indices {
            let n = notes[i]
            let wireID = UUID(uuidString: n.id) == nil ? n.id : SyncID.note(uuid: n.id)
            guard n.paperID == id, !wireID.isEmpty, notesSeen.insert(wireID).inserted else {
                throw ReaderError.message("笔记编号重复或与文献不符，原文件已保留")
            }
            notes[i].id = wireID
        }
        func migrated(_ batch: [ReaderAskTurn]) throws -> [ReaderAskTurn] {
            try batch.map { turn in
                var t = turn
                if UUID(uuidString: t.id) != nil { t.id = SyncID.turn(uuid: t.id) }
                guard !t.id.isEmpty, turnsSeen.insert(t.id).inserted else {
                    throw ReaderError.message("问答编号重复，原文件已保留")
                }
                return t
            }
        }
        turns = try migrated(turns)
        cleared = try cleared.map(migrated)
    }
}

private struct MobileAskRound {
    var q: ReaderAskTurn
    var a: ReaderAskTurn?
    var turns: [ReaderAskTurn] { [q] + (a.map { [$0] } ?? []) }

    static func split(_ turns: [ReaderAskTurn]) throws -> [Self] {
        var result = [Self]()
        for t in turns {
            if t.role == "user" { result.append(Self(q: t)) }
            else if t.role == "assistant", let i = result.indices.last, result[i].a == nil { result[i].a = t }
            else { throw ReaderError.message("问答记录缺少对应的问题，原文件已保留") }
        }
        return result
    }
}

private extension MobileSyncNoteChanges {
    mutating func workspace(_ record: ReaderWorkspaceStore.Record, before: ReaderWorkspaceStore.Record,
                            uid: String, body: MobileSyncText.Body?) throws {
        let old = Dictionary(before.notes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for note in record.notes where old[note.id] != note {
            let id = note.id, created = MobileSyncNotes.ms(note.createdAt)
            let key = SyncKey("note", id, "made")
            if try store.get(key) == nil {
                var v: SyncObject = ["doc": .str(uid), "created": .int(created), "kind": .str(note.kind), "text": .str(note.text)]
                if let m = note.model { v["model"] = .str(m) }
                if let s = note.anchor?.section { v["sec"] = .str(s) }
                v["anchor"] = MobileSyncText.encode(note.anchor, body: body)
                try put(key, v, time: created)
            } else {
                try preserveInitialText(key, uid: uid, text: note.text, created: created)
                if !seed, !note.isHighlight, old[id]?.text != note.text {
                    try put(SyncKey("note", id, "text"), ["text": .str(note.text)], time: now)
                }
            }
            if let date = note.deletedAt, old[id]?.deletedAt != date {
                try remove("note", id, at: MobileSyncNotes.ms(date))
            }
        }
        let oldQuestions = Set(before.turns.filter { $0.role == "user" }.map(\.id))
        let live = Set(record.turns.filter { $0.role == "user" }.map(\.id))
        let cleared = record.clearedAt.map(MobileSyncNotes.ms) ?? now
        for id in oldQuestions.subtracting(live) { try remove("ask", id, at: cleared) }
        let rounds = try MobileAskRound.split(record.turns + (seed ? record.cleared ?? [] : []))
        for round in rounds where !oldQuestions.contains(round.q.id) {
            let q = round.q, key = SyncKey("ask", round.q.id, "made")
            if try store.get(key) == nil {
                let created = MobileSyncNotes.ms(q.createdAt)
                var question: SyncObject = ["id": .str(q.id), "text": .str(q.content)]
                if let prefix = q.prefix { question["prefix"] = .str(prefix) }
                question["anchor"] = MobileSyncText.encode(q.anchor, body: body)
                var v: SyncObject = ["doc": .str(uid), "created": .int(created), "q": .obj(question)]
                if let a = round.a {
                    var answer: SyncObject = ["id": .str(a.id), "text": .str(a.content)]
                    if a.stopped { answer["stopped"] = 1 }
                    v["a"] = .obj(answer)
                }
                try put(key, v, time: created)
            } else if !seed {
                try put(SyncKey("ask", q.id, "is"), ["on": 1], time: now)
            }
            if seed && !live.contains(q.id) { try remove("ask", q.id, at: cleared) }
        }
    }
}

extension ReaderWorkspaceStore {
    func seed(_ id: String, uid: String, engine: MobileSyncEngine, body: MobileSyncText.Body?) throws {
        var record = try read(id)
        let previous = record
        try record.migrateIDs(id)
        if previous.notes != record.notes || previous.turns != record.turns || previous.cleared != record.cleared {
            try persist(record, id)
        }
        try engine.transaction { _, recorder in
            var batch = MobileSyncNoteChanges(recorder: recorder, seed: true)
            try batch.workspace(record, before: Record(), uid: uid, body: body)
        }
    }

    func writeTracked(_ value: Record, id: String, uid: String, engine: MobileSyncEngine) throws {
        var before = try read(id), record = value
        try before.migrateIDs(id)
        try record.migrateIDs(id)
        let records = try engine.transaction { _, recorder in
            var batch = MobileSyncNoteChanges(recorder: recorder, seed: false)
            try batch.workspace(record, before: before, uid: uid, body: MobileSyncText.body(id))
            return batch.written
        }
        defer { MobileSyncLink.changed() }
        try persist(record, id)
        try engine.land(records)
    }

    func project(_ id: String, uid: String, engine: MobileSyncEngine, body: MobileSyncText.Body?) throws {
        var record = try read(id)
        let original = record
        try record.migrateIDs(id)
        let snapshot = try engine.transaction { store, _ in
            try MobileSyncNoteSnapshot(store, uid: uid, kinds: ["note", "ask"])
        }
        let resolver = body?.resolver(display: true)
        let old = Dictionary(uniqueKeysWithValues: record.notes.map { ($0.id, $0) })
        var live = Set<String>()
        var notes = try snapshot.state.notes.filter { !snapshot.protected($0) }.map { piece -> ReaderNote in
            guard let made = piece.made?.val, let kind = made["kind"]?.string, !piece.id.isEmpty,
                  live.insert(piece.id).inserted else { throw ReaderError.message("无法读取同步笔记，原文件已保留") }
            let anchor = (body == nil ? old[piece.id]?.anchor : nil) ??
                MobileSyncText.decode(piece, body: body, resolver: resolver)
            return ReaderNote(id: piece.id, paperID: id, kind: kind, model: made["model"]?.string,
                              text: piece.shownText, anchor: anchor, createdAt: MobileSyncNotes.date(made["created"]?.int))
        }
        for var note in record.notes where !live.contains(note.id) {
            if snapshot.owns("note", note.id), note.deletedAt == nil {
                note.deletedAt = snapshot.deletion("note", note.id).map { MobileSyncNotes.date($0) } ?? Date()
            }
            notes.append(note)
        }
        record.notes = notes

        let previous = try MobileAskRound.split(record.turns)
        let previousQuestions = Dictionary(uniqueKeysWithValues: previous.map { ($0.q.id, $0.q) })
        var questions = Set<String>()
        var rounds = try snapshot.state.turns.filter { !snapshot.protected($0) }.map { piece -> MobileAskRound in
            guard let made = piece.made?.val, let q = made["q"]?.object, q["id"]?.string == piece.id,
                  let content = q["text"]?.string, questions.insert(piece.id).inserted else {
                throw ReaderError.message("无法读取同步问答，原文件已保留")
            }
            let date = MobileSyncNotes.date(made["created"]?.int)
            let anchor = (body == nil ? previousQuestions[piece.id]?.anchor : nil) ??
                MobileSyncText.decode(piece, body: body, resolver: resolver)
            var pair = MobileAskRound(q: ReaderAskTurn(id: piece.id, role: "user", content: content,
                prefix: q["prefix"]?.string, anchor: anchor, createdAt: date))
            if let a = made["a"]?.object {
                guard let key = a["id"]?.string, let text = a["text"]?.string else {
                    throw ReaderError.message("无法读取同步回答，原文件已保留")
                }
                pair.a = ReaderAskTurn(id: key, role: "assistant", content: text, anchor: anchor,
                                        stopped: a["stopped"]?.int == 1, createdAt: date)
            }
            return pair
        }
        var last = record.clearedAt.map(MobileSyncNotes.ms) ?? 0
        var batch = try MobileAskRound.split(record.cleared ?? []).filter { !questions.contains($0.q.id) }
        for pair in previous where !questions.contains(pair.q.id) {
            if !snapshot.owns("ask", pair.q.id) { rounds.append(pair); continue }
            guard let time = snapshot.deletion("ask", pair.q.id), time >= last else { continue }
            if time > last { last = time; batch = [] }
            batch.append(pair)
        }
        record.turns = rounds.flatMap(\.turns)
        record.cleared = batch.isEmpty ? nil : batch.flatMap(\.turns)
        record.clearedAt = batch.isEmpty ? nil : MobileSyncNotes.date(last)
        try record.migrateIDs(id) // reject duplicate answer IDs before persisting
        if original.notes != record.notes || original.turns != record.turns || original.cleared != record.cleared {
            if record.title.isEmpty { record.title = MobileSyncLink.title(id) ?? "" }
            try persist(record, id)
        }
        try engine.land(snapshot.pending)
    }
}
