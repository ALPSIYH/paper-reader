import Foundation
import ReaderSync

/// Only user actions enter this path. Replaying the journal writes the business files directly.
enum MobileSyncReadingLog {
    static func linked(_ id: String) -> Bool {
        MobileSyncLink.engine != nil && MobileSyncLink.uid(id) != nil
    }
    static func time(_ date: Date = Date()) -> Int64 {
        Int64(max(1, min(Double(SyncCodec.maxInteger), date.timeIntervalSince1970 * 1000)))
    }
    static func percent(_ value: Double) -> Int64 {
        value.isFinite ? Int64((min(1, max(0, value)) * 100).rounded(.toNearestOrEven)) : 0
    }
    @discardableResult
    private static func commit(_ body: (SyncRecorder) throws -> Bool) -> Bool {
        guard let engine = MobileSyncLink.engine else { return true }
        do {
            if try engine.transaction({ _, recorder in try body(recorder) }) { MobileSyncLink.changed() }
            return true
        } catch {
            MobileSyncLink.failed(error)
            return false
        }
    }
    static func info(_ id: String, _ uid: String, _ recorder: SyncRecorder) throws {
        let key = SyncKey("doc", uid, "info")
        guard try recorder.store.get(key) == nil, let title = MobileSyncLink.title(id) else { return }
        try recorder.adopt(key, ["title": .str(title), "kind": .str(SyncID.kind(uid)?.rawValue ?? "paper"),
                                 "created": .int(time())], t: 1)
    }
    private static func edit(_ id: String, _ body: (SyncRecorder, String) throws -> Bool) -> Bool {
        guard let uid = MobileSyncLink.uid(id) else { return true }
        return commit { recorder in
            guard try body(recorder, uid) else { return false }
            try info(id, uid, recorder)
            return true
        }
    }
    static func read(_ id: String, _ value: PaperExperience, date: Date = Date(), reset: Bool = false) -> Bool {
        edit(id) { recorder, uid in
            let t = time(date)
            return try recorder.read(uid, state: value.readState.rawValue, progress: percent(value.progress),
                                     resetAt: reset ? t : nil, at: t) != nil
        }
    }
    static func rating(_ id: String, _ level: Int?) -> Bool {
        edit(id) { recorder, uid in
            try recorder.write(SyncKey("rating", uid, "v"), level.map { ["level": .int(Int64($0))] } ?? .cleared, at: time()) != nil
        }
    }
    static func archive(_ id: String, _ value: Bool) -> Bool {
        edit(id) { recorder, uid in
            try recorder.archive(uid, value, at: time())
            return true
        }
    }
    static func flag(_ id: String, _ color: String?) -> Bool {
        edit(id) { recorder, uid in
            try recorder.write(SyncKey("flag", uid, "v"), color.map { ["color": .str($0)] } ?? .cleared, at: time()) != nil
        }
    }
    static func view(_ id: String, _ view: String) -> Bool {
        edit(id) { recorder, uid in
            try recorder.write(SyncKey("pos", uid, "last"), ["view": .str(view)], at: time()) != nil
        }
    }
    static func settings(_ id: String, from old: SpeechSettings, to new: SpeechSettings) -> Bool {
        edit(id) { recorder, uid in
            let now = time()
            if old.voice != new.voice {
                try recorder.write(SyncKey("doc", uid, SpeechSettings.voiceField), ["voice": .str(new.voice)], at: now)
            }
            if old.language != new.language {
                try recorder.write(SyncKey("doc", uid, "lang"), ["v": .str(new.language)], at: now)
            }
            return old != new
        }
    }
    static func spot(_ id: String, block: Int, speech: Bool, body: MobileSyncText.Body? = nil) -> SyncObject {
        var result: SyncObject = ["b": .int(Int64(max(0, block)))]
        if let body = body ?? MobileSyncText.body(id), body.blocks.indices.contains(block) {
            let blocks = body.blocks, draft = body.draft
            result["draft"] = .str(draft)
            result["q"] = .str(SyncAnchor.head(blocks[block].text))
            if !speech { result["total"] = .int(Int64(blocks.count)) }
        }
        return result
    }
    /// A page/block change is a user action. Changing a pixel offset alone stays local.
    static func position(_ id: String, _ kind: SyncSpotKind, index: Int, at date: Date) -> Bool {
        edit(id) { recorder, uid in
            let doc = try SyncMerge.docState(uid, in: SyncView(recorder.store, landed: true))
            let t = time(date)
            var changed = false
            if kind != .speech, doc.spot(.last)?.val["view"] != .str(kind.rawValue) {
                try recorder.write(SyncKey("pos", uid, "last"), ["view": .str(kind.rawValue)], at: t)
                changed = true
            }
            let val: SyncObject = kind == .pdf ? ["page": .int(min(SyncCodec.maxInteger - 1, Int64(index)) + 1)] : spot(id, block: index, speech: kind == .speech)
            let current = doc.spot(kind)
            if current?.val != val || (kind == .speech && (current?.t ?? 0) <= doc.read.z) {
                try recorder.write(SyncKey("pos", uid, kind.rawValue), val, at: t)
                changed = true
            }
            return changed
        }
    }
    static func resetVisualPosition(_ id: String) {
        var p = PositionStore.load(id)
        clearReading(&p)
        if let data = try? JSONEncoder().encode(p) { UserDefaults.standard.set(data, forKey: PositionStore.key(id)) }
    }
    static func clearReading(_ p: inout ReaderPosition) {
        p.block = 0; p.blockOffset = 0; p.pdfPage = 0; p.pdfOffset = 0; p.view = "text"
        p.readingProgress = 0; p.readingUpdatedAt = Date(); p.modifiedAt = Date()
    }
    static func ranges(_ blocks: Set<Int>) -> SyncObject {
        let ranges = SyncMerge.mergeRanges(blocks.filter { $0 >= 0 }.map { [Int64($0), Int64($0)] })
        return ["ranges": .arr(ranges.map { .arr($0.map { .int($0) }) })]
    }
    static func heard(_ id: String, blocks: Set<Int>, boundDraft: String? = nil) -> Bool {
        guard !blocks.isEmpty, let draft = boundDraft ?? MobileSyncText.draft(id) else { return true }
        return edit(id) { recorder, uid in
            try recorder.write(SyncKey("heard", uid, "r." + draft), ranges(blocks), at: time()) != nil
        }
    }

    static func name(_ list: ReaderCollection) -> SyncObject {
        ["name": .str(list.name), "group": .str(list.group), "title": .str(list.title), "en": .str(list.english)]
    }
    static func list(_ old: ReaderCollection?, _ new: ReaderCollection?) -> Bool {
        guard let id = new?.id ?? old?.id, id != ReaderCollection.temporaryID else { return true }
        #if READER_APP || READER_RESEARCH_TEST
        // Before first pairing, the project journal already knows its own name.
        // An edit from the ordinary list screen must follow the same identifier.
        // Plain legacy lists and memberships are seeded later by MobileSyncReading.
        if MobileSyncLink.engine == nil, let old, new.map(name) != name(old),
           let local = MobileIntelligence.researchEngine {
            do {
                try local.transaction { store, recorder in
                    guard try store.get(SyncKey("list",id,"kind")) != nil else { return }
                    let key = SyncKey("list",id,new == nil ? "is" : "name")
                    guard let record = try recorder.write(key,new.map(name) ?? ["on":0],at:time()) else {
                        throw ReaderError.message("研究清单的更改未能写入。")
                    }
                    try store.land(record)
                }
                return true
            } catch {
                MobileSyncLink.failed(error)
                return false
            }
        }
        #endif
        return commit { recorder in
            let now = time()
            guard let new else {
                try recorder.write(SyncKey("list", id, "is"), ["on": 0], at: now)
                return true
            }
            if old == nil {
                let existing = try recorder.store.items(c: "list", f: "pos")
                let next = SyncOrder.next(after: existing.map { $0.landed?.val["p"]?.int })
                try recorder.write(SyncKey("list", id, "made"), ["created": .int(now)], at: now)
                try recorder.write(SyncKey("list", id, "pos"), ["p": .int(next)], at: now)
            }
            if old.map(name) != name(new) {
                try recorder.write(SyncKey("list", id, "name"), name(new), at: now)
            }
            let before = old?.items ?? [], previous = Set(before), current = Set(new.items)
            for key in before where !current.contains(key) {
                if let uid = MobileSyncLink.uid(key) { try recorder.removeMember(id, uid, at: now) }
            }
            let added = try new.items.filter { !previous.contains($0) }.compactMap { key -> String? in
                guard let uid = MobileSyncLink.uid(key) else { return nil }
                try info(key, uid, recorder)
                return uid
            }
            if !added.isEmpty { try recorder.addMembers(id, added, added: now, at: now) }
            if previous == current, before != new.items {
                try recorder.reorder(id, new.items.compactMap(MobileSyncLink.uid), at: now)
            }
            return true
        }
    }
}

extension MobileSyncReadingLog {
    static func applySettings(_ id: String, doc: SyncDocState) throws {
        let defaults = UserDefaults.standard, old = SpeechSettings.load(id, defaults: defaults)
        var new = old
        var supported = false
        if let voice = doc.field(SpeechSettings.voiceField)?["voice"]?.string, SpeechSettings.accepts(voice) {
            new.voice = voice; supported = true
        }
        if let lang = doc.field("lang")?["v"]?.string, ["zh", "en", "all"].contains(lang) {
            new.language = lang; supported = true
        }
        if supported && (new != old || defaults.data(forKey: SpeechSettings.key(id)) == nil) {
            defaults.set(try JSONEncoder().encode(new), forKey: SpeechSettings.key(id))
            defaults.set(new.language, forKey: SpeechSettings.languageKey(id))
        }
    }

    static func applyPosition(_ id: String, doc: SyncDocState, state: inout PaperExperience, full: Bool) throws {
        let read = doc.read
        let last = doc.spot(.last), text = doc.spot(.text), pdf = doc.spot(.pdf), speech = doc.spot(.speech)
        let existing = PositionStore.stored(id)
        let reset = read.z > 0 || full
        guard last != nil || text != nil || pdf != nil || speech != nil || reset else { return }
        var p = existing ?? ReaderPosition()
        let resolver = MobileSyncText.body(id)?.resolver()
        func block(_ record: SyncRecord) -> Int {
            if let index = resolver?.spot(record.val) { return index }
            return max(0, Int(record.val["b"]?.int ?? 0))
        }
        if let view = last?.val["view"]?.string, ["text", "pdf", "digest"].contains(view) {
            p.view = view; state.lastView = view
        } else if reset { p.view = "text"; state.lastView = "text" }
        if let text {
            let next = block(text)
            if p.block != next { p.blockOffset = 0 }
            p.block = next
        } else if reset { p.block = 0; p.blockOffset = 0 }
        if let page = pdf?.val["page"]?.int {
            let next = max(0, Int(page) - 1)
            // Mac has a page number, no device-independent pixel offset.
            if p.pdfPage != next { p.pdfOffset = PositionStore.pageOnlyOffset }
            p.pdfPage = next
        } else if reset { p.pdfPage = 0; p.pdfOffset = 0 }
        if let speech {
            p.speechBlock = block(speech)
            p.speechUpdatedAt = doc.speechTime(now: time()).map { Date(timeIntervalSince1970: Double($0) / 1000) }
            if speech.t <= read.z { p.speechProgress = 0 }
            else if let blocks = MobileSyncText.blocks(id), !blocks.isEmpty, existing?.speechBlock != p.speechBlock {
                p.speechProgress = min(1, Double(p.speechBlock) / Double(blocks.count))
            }
        } else if full { p.speechBlock = 0; p.speechUpdatedAt = nil; p.speechProgress = 0 }
        let t = max(read.r, last?.t ?? 0, text?.t ?? 0, pdf?.t ?? 0)
        if t > 0 || reset {
            p.readingUpdatedAt = Date(timeIntervalSince1970: Double(min(time(), t)) / 1000)
            p.readingProgress = state.progress
        }
        p.modifiedAt = Date()
        UserDefaults.standard.set(try JSONEncoder().encode(p), forKey: PositionStore.key(id))
    }

    /// On first import the manuscript may still be an iCloud placeholder. Resolve
    /// against the actual on-screen version when opening the reader.
    static func resolvePosition(_ id: String) {
        guard let engine = MobileSyncLink.engine, let uid = MobileSyncLink.uid(id),
              let resolver = MobileSyncText.body(id)?.resolver() else { return }
        do {
            try engine.transaction { store, _ in
                let doc = try SyncMerge.docState(uid, in: SyncView(store, landed: true))
                var p = PositionStore.load(id)
                guard let text = doc.spot(.text), let block = resolver.spot(text.val), block != p.block else { return }
                p.block = block; p.blockOffset = 0; p.modifiedAt = Date()
                UserDefaults.standard.set(try JSONEncoder().encode(p), forKey: PositionStore.key(id))
            }
        } catch { MobileSyncLink.failed(error) }
    }

    static func heardKey(_ id: String, _ source: String) -> String {
        "reader.heardBlocks." + ReaderDigest.sha256(id + "|" + source)
    }

    /// The player has a separate path-dependent sentence bookmark. Only import
    /// a block when binding an idle reader. Keep the exact sentence on this phone.
    static func prepareSpeech(_ id: String, source: String, defaults: UserDefaults) -> Bool {
        guard let engine = MobileSyncLink.engine, let uid = MobileSyncLink.uid(id),
              let body = MobileSyncText.body(id), !body.blocks.isEmpty else { return false }
        let key = "reader.speechPosition." + ReaderDigest.sha256(id + (source.isEmpty ? "" : "|" + source))
        let heard = heardKey(id, source)
        let draftKey = heard + ".draft"
        let oldDraft = defaults.string(forKey: draftKey)
        let initial = Set(defaults.array(forKey: heard) as? [Int] ?? [])
        var uploaded = false
        do {
            let changed = try engine.transaction { store, recorder -> Bool in
                let h = SyncKey("heard", uid, "r." + body.draft)
                if oldDraft == nil, !initial.isEmpty, try store.own(h) == nil {
                    try recorder.adopt(h, ranges(initial), t: 1)
                    uploaded = true
                }
                let doc = try SyncMerge.docState(uid, in: SyncView(store))
                var blocks = oldDraft == nil || oldDraft == body.draft ? initial : Set<Int>()
                for entry in doc.heard where entry.draft == body.draft {
                    for range in entry.ranges where range.count == 2 {
                        let first = max(0, Int(range[0])), last = min(body.blocks.count - 1, Int(range[1]))
                        if first <= last { blocks.formUnion(first...last) }
                    }
                }
                var changed = false
                if let record = doc.spot(.speech), let index = body.resolver().spot(record.val) {
                    let saved = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(SpeechPosition.self, from: $0) }
                    if saved?.block != index || (oldDraft != nil && oldDraft != body.draft) {
                        let next = SpeechPosition(signature: "", sentence: 0, block: index, heard: [])
                        defaults.set(try JSONEncoder().encode(next), forKey: key)
                        changed = true
                    }
                }
                if blocks != initial { defaults.set(blocks.sorted(), forKey: heard); changed = true }
                defaults.set(body.draft, forKey: draftKey)
                return changed
            }
            if uploaded { MobileSyncLink.changed() }
            return changed
        } catch { MobileSyncLink.failed(error); return false }
    }
}
