import Foundation
import ReaderSync

private extension ReaderPDFMark {
    static var invalid: ReaderError { .message("PDF 批注的位置或编号无效，原文件已保留") }

    var creationTime: Int64 {
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: createdAt) { return MobileSyncNotes.ms(date) }
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter.date(from: createdAt).map(MobileSyncNotes.ms) ?? 1
    }
    func validate() throws {
        guard !id.isEmpty, page > 0, page <= Int32.max, !rects.isEmpty,
              rects.allSatisfy({ r in
                  r.w > 0 && r.h > 0 && r.x < 1 && r.y < 1 && r.x + r.w > 0 && r.y + r.h > 0 &&
                  [r.x, r.y, r.w, r.h].allSatisfy { $0.isFinite && abs($0) < 2 }
              }) else { throw Self.invalid }
    }
    func made(_ uid: String) throws -> SyncObject {
        try validate()
        let boxes: [SyncJSON] = rects.map { r in
            .arr([r.x, r.y, r.w, r.h].map { .int(SyncOrder.encode($0)) })
        }
        return ["doc": .str(uid), "created": .int(creationTime), "page": .int(Int64(page)),
                "rects": .arr(boxes), "color": .str(color), "text": .str(text)]
    }

    init(piece: SyncPiece) throws {
        guard let made = piece.made?.val, let page = made["page"]?.int,
              let boxes = made["rects"]?.array else { throw Self.invalid }
        let rects = try boxes.map { box -> Rect in
            guard let a = box.array, a.count == 4 else { throw Self.invalid }
            let values = a.compactMap { $0.int }.map { Double($0) / Double(SyncOrder.unit) }
            guard values.count == 4 else { throw Self.invalid }
            return Rect(x: values[0], y: values[1], w: values[2], h: values[3])
        }
        let date = MobileSyncNotes.date(made["created"]?.int)
        self.init(id: piece.id, page: Int(page), rects: rects, color: made["color"]?.string ?? "#ffd54f",
                  text: made["text"]?.string ?? "", note: piece.shownText,
                  createdAt: ISO8601DateFormatter().string(from: date))
        try validate()
    }
}

private extension MobileSyncNoteChanges {
    mutating func pdf(_ marks: [ReaderPDFMark], before: [ReaderPDFMark], uid: String) throws {
        let old = Dictionary(before.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var kept = Set<String>()
        for mark in marks {
            guard kept.insert(mark.id).inserted else { throw ReaderPDFMark.invalid }
            if old[mark.id] == mark { continue }
            let key = SyncKey("pdfnote", mark.id, "made")
            if try store.get(key) == nil {
                try put(key, mark.made(uid), time: mark.creationTime)
            } else {
                try preserveInitialText(key, uid: uid, text: mark.note, created: mark.creationTime)
                if seed, try store.get(SyncKey("pdfnote", mark.id, "is"))?.val["on"] == 0 { continue }
            }
            if (old[mark.id]?.note ?? "") != mark.note {
                try put(SyncKey("pdfnote", mark.id, "note"), ["text": .str(mark.note)], time: mark.creationTime)
            }
        }
        for id in Set(old.keys).subtracting(kept) { try remove("pdfnote", id, at: now) }
    }
}

extension ReaderPDFMarkStore {
    func seed(_ id: String, uid: String, engine: MobileSyncEngine) throws {
        var marks = try readStored(id)
        guard !marks.isEmpty else { return }
        var seen = Set<String>(), changed = false
        for i in marks.indices {
            try marks[i].validate()
            if !seen.insert(marks[i].id).inserted { marks[i].id = UUID().uuidString; changed = true }
        }
        if changed { try persist(marks, id: id) }
        try engine.transaction { _, recorder in
            var batch = MobileSyncNoteChanges(recorder: recorder, seed: true)
            try batch.pdf(marks, before: [], uid: uid)
        }
    }

    func writeTracked(_ marks: [ReaderPDFMark], id: String, uid: String, engine: MobileSyncEngine) throws {
        let old = try load(id)
        let records = try engine.transaction { _, recorder in
            var batch = MobileSyncNoteChanges(recorder: recorder, seed: false)
            try batch.pdf(marks, before: old, uid: uid)
            return batch.written
        }
        defer { MobileSyncLink.changed() }
        try persist(marks, id: id)
        try engine.land(records)
    }

    func project(_ id: String, uid: String, engine: MobileSyncEngine) throws {
        let old = try readStored(id)
        let snapshot = try engine.transaction { store, _ in
            try MobileSyncNoteSnapshot(store, uid: uid, kinds: ["pdfnote"])
        }
        var updated = try snapshot.state.pdfSpots.flatMap(\.shown)
            .filter { !snapshot.protected($0) }.map(ReaderPDFMark.init(piece:))
        // Local-only and oversized records must survive a refresh of this paper.
        updated += old.filter { !snapshot.owns("pdfnote", $0.id) }
        if old != updated { try persist(updated, id: id) }
        try engine.land(snapshot.pending)
    }
}
