import Foundation
import ReaderSync

// Isolated macOS executable. Compile with ReaderSync, MobileSyncEngine*, MobileSyncLink,
// MobileSyncReading*, LibraryExperienceStore, LibraryTypeLabels, SpeechModel, Models and ReaderNavigation.
// Only the UI scheduler and Markdown parser are substituted.
@MainActor enum MobileSyncController {
    static let shared = Instance()
    struct Instance {
        func scheduleLocalWrite() {}
        func recordFailure(_ error: Error) { fatalError("Unexpected journal error: \(error)") }
    }
}
enum ReaderDigest {
    static func sha256(_ text: String) -> String { String(PositionStore.key(text).dropFirst("position.".count)) }
}
enum MobileSyncText {
    struct Body {
        let draft = String(repeating: "a", count: 16)
        let blocks = (0..<20).map { SyncAnchor.Block("Paragraph \($0)") }
        func resolver() -> SyncAnchor { SyncAnchor(draft: draft, blocks: blocks, simplify: { $0 }) }
    }
    static func body(_ id: String) -> Body? { Body() }
    static func local(_ id: String) async -> Body? { Body() }
    static func draft(_ id: String) -> String? { Body().draft }
    static func blocks(_ id: String) -> [SyncAnchor.Block]? { Body().blocks }
}

@main struct MobileSyncReadingTests {
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("phone-reading-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let defaults = UserDefaults.standard
        let a = UUID().uuidString, b = UUID().uuidString, c = UUID().uuidString, d = UUID().uuidString
        let privateID = UUID().uuidString
        let imported = LibraryPaper(id: privateID, title: "private", directory: root, isLocal: true)
        let sameName = LibraryPaper(id: privateID, title: "same", directory: root)
        let source = root.appendingPathComponent("test.md")
        let papers = [a,b,c,d].map { LibraryPaper(id: $0, title: $0, directory: root, markdowns: [source]) }
        let uid = SyncID.paper(a)
        let bookmark = "reader.speechPosition." + ReaderDigest.sha256(a + "|" + source.path)
        let heard = MobileSyncReadingLog.heardKey(a, source.path)
        defer {
            MobileSyncLink.bind(nil, papers: [])
            for id in [a,b,c,d,privateID] {
                defaults.removeObject(forKey: PositionStore.key(id)); defaults.removeObject(forKey: SpeechSettings.key(id))
                defaults.removeObject(forKey: SpeechSettings.languageKey(id))
            }
            for key in [bookmark, heard, heard + ".draft"] { defaults.removeObject(forKey: key) }
            try? FileManager.default.removeItem(at: root)
        }
        let phone = try MobileSyncEngine(url: root.appendingPathComponent("phone.sqlite"))
        let mac = try MobileSyncEngineStore(root.appendingPathComponent("mac.sqlite"))
        let writer = SyncRecorder(mac, device: SyncID.newDevice(.mac))
        let t = MobileSyncReadingLog.time() - 100_000
        let shared = SyncID.newList(), other = SyncID.newList()
        let draft = MobileSyncText.Body().draft
        try mac.transaction {
            try writer.write(SyncKey("list", shared, "made"), ["created": .int(t)], at: t)
            try writer.write(SyncKey("list", shared, "name"), ["name":"分组｜同名","title":"同名","group":"分组","en":"Mac"], at: t)
            try writer.addMember(shared, uid, added: t, at: t)
            try writer.write(SyncKey("list", other, "made"), ["created": .int(t)], at: t)
            try writer.write(SyncKey("list", other, "name"), ["name":"稍后"], at: t)
            try writer.addMember(other, SyncID.paper(d), added: t, at: t)
            try writer.read(SyncID.paper(d), state: "reading", progress: 44, at: t)
            try writer.write(SyncKey("pos", SyncID.paper(d), "text"), ["b":3], at: t)
            try writer.write(SyncKey("rating", uid, "v"), ["level":2], at: t)
            try writer.write(SyncKey("flag", uid, "v"), ["color":"blue"], at: t)
            try writer.read(uid, state: "reading", progress: 42, at: t)
            try writer.write(SyncKey("pos", uid, "text"), ["b":8,"q":"Paragraph 12","draft":"older"], at: t)
            try writer.write(SyncKey("pos", uid, "last"), ["view":"pdf"], at: t)
            try writer.write(SyncKey("pos", uid, "pdf"), ["page":9], at: t)
            try writer.write(SyncKey("pos", uid, "speech"), ["b":7], at: t)
            try writer.write(SyncKey("doc", uid, "voice.deepseek"), ["voice":"tide"], at: t)
            try writer.write(SyncKey("doc", uid, "lang"), ["v":"zh"], at: t)
            try writer.write(SyncKey("heard", uid, "r." + draft), ["ranges":[[1,3]]], at: t)
            try writer.write(SyncKey("heard", uid, "r.elsewhere"), ["ranges":[[9,10]]], at: t)
        }
        let stateURL = root.appendingPathComponent("experience.json")
        let local = ReaderCollection(id: UUID().uuidString, group: "分组", title: "同名", english: "", items: [b,c])
        var temp = ReaderCollection.temporary; temp.items = [b]
        var localRead = PaperExperience(); localRead.flag = "red"; localRead.readState = .reading; localRead.progress = 0.2
        var newer = PaperExperience(); newer.readState = .reading; newer.progress = 0.71
        let late = ReaderCollection(id: UUID().uuidString, group:"", title:"迟到", english:"", items:[d,privateID])
        try JSONEncoder().encode(LibraryExperienceSnapshot(papers:[a:localRead,d:newer,privateID:localRead], collections:[temp,local,late])).write(to: stateURL)
        PositionStore.saveReading(d, view: "text", block: 9, progress: 0.71)
        PositionStore.saveReading(a, view: "text", block: 4, progress: 0.2, capturedAt: Date(timeIntervalSince1970: Double(t - 2000) / 1000))
        defaults.set([4,6], forKey: heard)
        let experience = LibraryExperienceStore(url: stateURL)
        MobileSyncLink.bind(phone, papers: Array(papers.prefix(3)) + [imported, sameName])
        func check(_ value: @autoclosure () throws -> Bool, _ name: String) throws {
            if try !value() { throw ReaderError.message("FAIL: " + name) }
        }
        func receiveMac() throws {
            let rows = try mac.unwritten().map(\.record)
            try phone.transaction { store, _ in _ = try store.receive(rows) }
        }
        func outgoing() throws -> [SyncRecord] {
            try phone.transaction { store,_ in try store.unwritten().map(\.record).sorted { $0.key < $1.key } }
        }
        try receiveMac()
        try await MobileSyncReading.seed(phone, experience: experience)
        let seeded = try outgoing()
        try await MobileSyncReading.seed(phone, experience: experience)
        try check(try outgoing() == seeded, "idempotent adoption")
        try await MobileSyncReading.apply(phone, experience: experience)
        try check(try outgoing() == seeded, "no replay echo")
        try check(experience.state(for: a).flag == "blue" && experience.state(for: a).progress == 0.42, "Mac progress + real flag beat old phone")
        try check(experience.collections.count == 4 && experience.collection(shared)?.english == "Mac", "same name matched")
        try check(experience.collection(ReaderCollection.temporaryID)?.items == [b], "temporary list local")
        try check(Set(experience.collection(shared)?.items ?? []) == Set([a,b,c]), "list union")
        try check(!phone.pending().isEmpty && experience.collection(other)?.items == [], "unmapped member waits")
        try check(MobileSyncLink.uid(privateID) == nil && MobileSyncLink.excludedIDs.contains(privateID), "private collision excluded")
        let beforeSwitch = try phone.pending()
        MobileSyncLink.bind(nil, papers: [])
        var blockedSwitch = false
        do { try await MobileSyncReading.apply(phone, experience: experience) } catch { blockedSwitch = true }
        try check(try blockedSwitch && phone.pending() == beforeSwitch, "wrong library cannot land pending state")
        MobileSyncLink.bind(phone, papers: papers)
        try await MobileSyncReading.apply(phone, experience: experience)
        try check(experience.state(for:d).progress == 0.71 && PositionStore.load(d).block == 9, "late ID retains higher progress and newer phone spot")
        try check(try !outgoing().contains { $0.key.k.contains(privateID) }, "private data excluded from deferred seed")
        let laterID = experience.collections.first { $0.title == "迟到" }!.id
        try check(try outgoing().contains { $0.key == .member(laterID, SyncID.paper(d), "in") }, "deferred membership adopted")
        try check(try phone.pending().isEmpty && experience.collection(other)?.items == [d], "later catalogue fills missing member")
        let p = PositionStore.load(a)
        try check(p.block == 12 && p.pdfPage == 8 && p.view == "pdf" && p.speechBlock == 7, "draft relocation, one-based PDF, separate speech")
        try check(SpeechSettings.load(a, defaults: defaults) == SpeechSettings(voice: "tide", language: "zh"), "voice + language")
        try check(MobileSyncReadingLog.prepareSpeech(a, source: source.path, defaults: defaults), "prepare speech")
        let restored = try JSONDecoder().decode(SpeechPosition.self, from: defaults.data(forKey: bookmark) ?? Data())
        try check(restored.signature.isEmpty && restored.block == 7, "restore by speech block")
        try check(defaults.array(forKey: heard) as? [Int] == [1,2,3,4,6], "heard union restricted to current draft")
        try check(!MobileSyncReadingLog.prepareSpeech(a, source: source.path, defaults: defaults), "idle second bind is a no-op")
        experience.markOpened(c)
        try check(experience.records[c] == nil, "opening alone writes nothing")
        experience.recordProgress(a, fraction: 0.748)
        experience.recordProgress(a, fraction: 0.459)
        try check(experience.state(for: a).progress == 0.75, "rounded monotonic progress")
        experience.recordProgress(a, fraction: 0.95)
        try check(experience.state(for: a).readState == .done, "95 percent done")
        try check(experience.state(for: a).rating == 2, "Mac rating adopted")
        experience.setRating(a, 3)
        experience.setFlag(a, flag: nil)
        experience.reorder(shared, ids: [c,b,a])
        try experience.rename(shared, group: "", title: "重排", english: "Moved")
        let phoneList = try experience.create(group: "", title: "手机建", english: "", items: [a,b,c])
        experience.remove(b, from: phoneList.id)
        experience.delete(other)
        PositionStore.saveReading(a, view: "text", block: 15, progress: 0.8)
        PositionStore.saveReading(a, view: "pdf", page: 3, progress: 0.1)
        PositionStore.saveSpeech(a, block: 13)
        try check(MobileSyncReadingLog.heard(a, blocks: [5,7]), "append heard")
        try check(MobileSyncReadingLog.settings(a, from: .init(voice: "tide", language: "zh"), to: .init(voice: "stella", language: "en")), "change settings")
        try await MobileSyncReading.apply(phone, experience: experience)
        _ = try mac.receive(outgoing())
        let view = try SyncView(mac), doc = try SyncMerge.docState(uid, in: view)
        try check(doc.rating == 3, "phone rating landed")
        try check(doc.flag == nil && doc.read.shown == "done" && doc.read.p == 95, "phone to Mac read and clear flag")
        try check(doc.spot(.text)?.val["b"] == 15 && doc.spot(.pdf)?.val["page"] == 4 && doc.spot(.speech)?.val["b"] == 13, "mobile to Mac positions")
        try check(doc.heard.first(where: { $0.draft == draft })?.ranges == [[1,7]], "mobile to Mac heard")
        try check(doc.field("voice.deepseek")?["voice"] == "stella" && doc.field("lang")?["v"] == "en", "mobile to Mac voice + lang")
        try check(try SyncMerge.order(shared, in: view) == [c,b,a].map(SyncID.paper), "existing list reordered")
        try check(try SyncMerge.listState(shared, in: view).field("name")?["title"] == "重排", "rename")
        try check(try SyncMerge.order(phoneList.id, in: view) == [a,c].map(SyncID.paper), "create and remove")
        try check(try !SyncMerge.listState(other, in: view).exists, "delete list")
        experience.mark(a, done: true)
        _ = try mac.receive(outgoing())
        let manual = try SyncMerge.docState(uid, in: SyncView(mac))
        try check(experience.state(for: a).progress == 1 && manual.read.p == 100 && manual.read.shown == "done",
                  "a manual completion sets both devices to 100 percent")
        experience.mark(a, done: false)
        let reopened = LibraryExperienceStore(url: stateURL)
        try await MobileSyncReading.apply(phone, experience: reopened)
        let reset = PositionStore.load(a)
        try check(reopened.state(for: a).progress == 0 && reopened.state(for: a).readState == .unread, "recover interrupted unread")
        try check(reset.block == 0 && reset.pdfPage == 0 && reset.speechBlock == 13, "reset visual only")
        _ = try mac.receive(outgoing())
        let after = try SyncMerge.docState(uid, in: SyncView(mac))
        try check(after.read.shown == "unread" && after.spot(.speech) != nil && after.spot(.text) == nil && after.spot(.pdf) == nil, "Mac unread cuts visual bookmarks")
        reopened.markListening(a)
        try check(reopened.state(for: a).readState == .reading, "listening resumes")
        try await MobileSyncReading.apply(phone, experience: reopened)
        try check(try phone.status().held == 0 && phone.pending().isEmpty, "no held or pending")
        reopened.archive(a, true)
        try await MobileSyncReading.apply(phone, experience: reopened)
        _ = try mac.receive(outgoing())
        try check(try SyncMerge.docState(uid, in: SyncView(mac)).archived(), "archive on Mac")
        try check(reopened.collection(shared)?.items.contains(a) == false, "archive removes former membership")
        try mac.transaction { try writer.archive(uid, false, at: MobileSyncReadingLog.time() + 10) }
        try receiveMac()
        try await MobileSyncReading.apply(phone, experience: reopened)
        try check(reopened.state(for: a).archived != true && reopened.state(for: a).rating == 3, "unarchive retains rating")
        try check(reopened.collection(shared)?.items.contains(a) == false, "unarchive avoids resurrecting removed membership")
        await experience.flush(); await reopened.flush()
        print("PASS: Mac/iOS reading, list migration and ordering, settings, bookmarks, heard ranges, delayed catalogue, replay and reset")
    }
}
