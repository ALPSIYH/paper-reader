// Standalone swiftc suite. Use disposable paths, no app container, device, or iCloud.
import Foundation
import CryptoKit
import ReaderSync

enum ReaderError: Error { case message(String) }
enum ReaderPaths { static let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
enum ReaderDigest {
    static func sha256(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
struct ReaderAskProgress: Codable, Sendable { }
enum ReaderDigestService {
    static func matches(_ pattern: String, _ text: String) -> [NSTextCheckingResult] { [] }
}
struct LibraryPaper { var id: String; var title: String; var latestMarkdown: URL?; var isLocal = false }
enum LibraryFiles {
    static func cached(_ id: String, root: URL) -> LibraryPaper? { nil }
    static func readableLocalFile(_ url: URL) -> Bool { FileManager.default.isReadableFile(atPath: url.path) }
}
@MainActor struct MobileSyncController {
    static let shared = Self()
    func scheduleLocalWrite() {}
    func recordFailure(_ error: Error) { fatalError("\(error)") }
}
@MainActor struct ReaderWorkspace {
    static let shared = Self()
    func refreshSynced(_ id: String) async throws {}
}
@MainActor enum ReaderPDFController { static func refreshSynced(_ id: String) {} }

@main struct MobileSyncNotesTests {
    static func check(_ ok: Bool, line: Int = #line) {
        if !ok { fatalError("MobileSyncNotesTests failed on line \(line)") }
    }
    static func main() async throws {
        let root = ReaderPaths.support
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = "synthetic", uid = SyncID.paper(id)
        let db = root.appendingPathComponent("phone.sqlite")
        let mac = try MobileSyncEngineStore(root.appendingPathComponent("mac.sqlite"))
        let macID = SyncID.newDevice(.mac)
        let phone = try MobileSyncEngine(url: db)
        let text = root.appendingPathComponent("bilingual.md")
        let paper = LibraryPaper(id: id, title: "Fixture", latestMarkdown: text)
        let workspace = ReaderWorkspaceStore.shared, pdf = ReaderPDFMarkStore.shared
        let raw = "# Title\n\nA **paragraph** long enough to test.\n\n繁體段落"
        try raw.write(to: text, atomically: true, encoding: .utf8)
        let anchor = ReaderAnchor(block: 1, quote: "paragraph", section: "Title", start: 2, end: 11)
        let note = ReaderNote(id: UUID().uuidString, paperID: id, text: "old", anchor: anchor)
        let highlight = ReaderNote(paperID: id, model: "highlight", text: anchor.quote, anchor: anchor)
        let deleted = ReaderNote(paperID: id, text: "delete", anchor: nil)
        try await workspace.add(note)
        try await workspace.add(highlight)
        try await workspace.add(deleted)
        try await workspace.delete(deleted)
        let q = ReaderAskTurn(id: UUID().uuidString, role: "user", content: "question", prefix: "before", anchor: anchor)
        let a = ReaderAskTurn(id: UUID().uuidString, role: "assistant", content: "answer", anchor: anchor, stopped: true)
        try await workspace.appendRound(paperID: id, question: q, answer: a)
        let first = ReaderPDFMark(id: "aa", page: 2, rects: [.init(x: 0.2, y: 0.3, w: 0.4, h: 0.05)],
                                  text: "PDF", note: "phone")
        _ = try await pdf.add([first], to: id)
        MobileSyncLink.bind(phone, papers: [paper])
        try await MobileSyncNotes.seed(phone)
        let initial = try phone.transaction { store, _ in try store.unwritten() }
        try await MobileSyncNotes.seed(phone)
        let repeated = try phone.transaction { store, _ in try store.unwritten() }
        check(Set(initial.map(\.record.key)) == Set(repeated.map(\.record.key)))
        check(try phone.lostItems().isEmpty)
        func giveToMac() throws {
            let records = try phone.transaction { store, _ in try store.unwritten().map(\.record) }
            _ = try mac.transaction { try mac.receive(records) }
            for item in try mac.pending() { try mac.land(item.record) }
        }
        func receiveMac() throws {
            let records = try mac.unwritten().map(\.record)
            _ = try phone.transaction { store, _ in try store.receive(records) }
        }
        func macState() throws -> SyncDocState { try SyncMerge.docState(uid, in: SyncView(mac)) }
        try giveToMac()
        let initialState = try macState()
        let noteID = SyncID.note(uuid: note.id)
        check(initialState.notes.count == 2 && initialState.notes.contains { $0.id == noteID })
        let value = initialState.notes.first { $0.id == noteID }!.made!.val["anchor"]!.object!
        let body = try MobileSyncText.Body(raw)
        check(value["draft"]?.string == body.draft && value["s"] == 2 && value["e"] == 11)
        check(body.blocks[2].pair == 1)
        check(initialState.turns.first?.id == SyncID.turn(uuid: q.id))
        check(initialState.turns.first?.made?.val["a"]?.object?["id"]?.string == SyncID.turn(uuid: a.id))
        check(initialState.pdfSpots[0].shown[0].made?.val["rects"]?.array?[0].array?[0] == 200000)
        check(try phone.pending().isEmpty)
        print("PASS iOS → Mac seed, UUID migration, UTF-16, PDF units, deletion and idempotence")

        let time = MobileSyncNotes.ms(Date()) + 50
        let edit = SyncKey("note", noteID, "text"), remote = SyncID.newNote()
        let otherQuestion = SyncID.newTurn()
        let pdfMade = initialState.pdfSpots[0].shown[0].made!.val
        try mac.transaction {
            let r = SyncRecorder(mac, device: macID)
            try r.write(edit, ["text": "from Mac"], at: time)
            try r.write(SyncKey("note", remote, "made"), ["doc": .str(uid), "kind": "me", "model": "highlight",
                "created": .int(time), "text": "简体", "anchor": .obj(["q": "繁体段落", "t": "", "draft": "old", "b": 1])], at: time)
            try r.write(SyncKey("ask", otherQuestion, "made"), ["doc": .str(uid), "created": .int(time),
                "q": .obj(["id": .str(otherQuestion), "text": "half"])], at: time)
            try r.write(SyncKey("pdfnote", "bb", "made"), pdfMade, at: time)
            try r.write(SyncKey("pdfnote", "bb", "note"), ["text": "from Mac"], at: time)
            try r.write(SyncKey("pdfnote", "cc", "made"), pdfMade, at: time)
        }
        try receiveMac()
        try await MobileSyncNotes.apply(phone)
        let imported = try await workspace.read(id)
        check(imported.notes.first { $0.id == remote }?.anchor?.validationError != nil)
        check(imported.turns.count == 3 && imported.turns[1].stopped)
        check(try await pdf.load(id).count == 2)
        check(try phone.pending().isEmpty)
        await MobileSyncText.register(id, markdown: text)
        let mapped = try await workspace.read(id)
        let local = mapped.notes.first { $0.id == noteID }!
        check(local.text == "from Mac")
        check(local.anchor?.start == 2 && local.anchor?.end == 11)
        check(ReaderNoteRules.range(local.anchor!, in: "A paragraph long enough to test.") != nil)
        let moved = mapped.notes.first { $0.id == remote }?.anchor
        check(moved?.block == 2 && moved?.quote == "繁體段落" && moved?.start == 0)
        try raw.replacingOccurrences(of: "繁體段落", with: "unrelated").write(to: text, atomically: true, encoding: .utf8)
        await MobileSyncText.register(id, markdown: text)
        check(try await workspace.read(id).notes.first { $0.id == remote }?.anchor?.validationError != nil)
        print("PASS Mac → iOS import and re-anchor, missing draft, traditional characters, changed draft, same-spot comments")

        try await workspace.edit(local, text: "edited on phone")
        let basis = try phone.transaction { store, _ in try store.own(edit)?.record.b }
        check(basis == SyncStamp(time, macID))
        do { try await workspace.edit(local, text: "stale"); fatalError("stale edit") } catch is ReaderError {}
        do { _ = try await pdf.update("bb", note: "stale", remove: false, in: id, expected: "stale")
            fatalError("stale PDF edit")
        } catch is ReaderError {}
        try await workspace.clearConversation(paperID: id, visible: Set(imported.turns.prefix(2).map(\.id)))
        try giveToMac()
        check(try macState().turns.map(\.id) == [otherQuestion])
        try await workspace.restoreConversation(paperID: id)
        try giveToMac()
        check(try macState().turns.count == 2)
        let new = ReaderNote(paperID: id, text: "new", anchor: nil)
        try await workspace.add(new)
        try await workspace.edit(new, text: "newer")
        try await workspace.delete(highlight)
        _ = try await pdf.update("bb", note: nil, remove: true, in: id)
        _ = try await pdf.update("aa", note: "phone again", remove: false, in: id, expected: "phone")
        try await MobileSyncNotes.apply(phone)
        try giveToMac()
        check(try macState().notes.contains { $0.id == new.id && $0.shownText == "newer" })
        check(try !macState().notes.contains { $0.id == highlight.id })
        check(try macState().pdfSpots.flatMap(\.shown).map(\.shownText) == ["phone again"])
        print("PASS iOS → Mac edits, version basis, stale editor, selective clear, restore and deletion")

        // Same ID, two edits made offline. Receive on iOS, then save before
        // display catches up. The later Mac version wins and iOS retains its copy.
        let concurrent = SyncKey("note", new.id, "text")
        let future = MobileSyncNotes.ms(Date()) + 100_000
        try mac.transaction {
            let r = SyncRecorder(mac, device: macID)
            try r.write(concurrent, ["text": "later on Mac"], at: future)
        }
        try receiveMac()
        let atOpen = try await workspace.read(id).notes.first { $0.id == new.id }!
        try await workspace.edit(atOpen, text: "unseen phone edit")
        try await MobileSyncNotes.apply(phone)
        let afterMac = try await workspace.read(id).notes.first { $0.id == new.id }!
        check(afterMac.text == "later on Mac")
        check(try phone.lostItems().contains { $0.key == concurrent && $0.text == "unseen phone edit" })

        // Opposite order: a newer phone edit is already on screen when the
        // desktop edit arrives. The older desktop text must remain recoverable.
        try await workspace.edit(afterMac, text: "phone draft")
        let draft = try await workspace.read(id).notes.first { $0.id == new.id }!
        try await workspace.edit(draft, text: "later on phone")
        try mac.transaction {
            let r = SyncRecorder(mac, device: macID)
            try r.write(concurrent, ["text": "older on Mac"], at: future)
        }
        try receiveMac()
        try await MobileSyncNotes.apply(phone)
        try giveToMac()
        let winner = try macState().notes.first { $0.id == new.id }!
        let phoneText = try await workspace.read(id).notes.first { $0.id == new.id }!.text
        check(winner.shownText == phoneText && phoneText == "later on phone")
        let losing = "older on Mac"
        check(try phone.lostItems().contains { $0.key == concurrent && $0.text == losing })
        check(try mac.lostItems(local: macID).contains { $0.key == concurrent && $0.text == losing })
        print("PASS concurrent offline edits in both directions preserve losing versions")

        // A second phone first connects with an older local file. Initial import
        // must neither overwrite the Mac nor silently discard the phone text.
        let other = try MobileSyncEngine(url: root.appendingPathComponent("old.sqlite"))
        let otherStore = ReaderWorkspaceStore(root: root.appendingPathComponent("other"))
        let otherPDF = ReaderPDFMarkStore(directory: root.appendingPathComponent("otherPDF"))
        try await otherStore.add(ReaderNote(id: noteID, paperID: id, text: "legacy phone edit", anchor: anchor))
        var legacy = first; legacy.note = "legacy phone PDF"
        _ = try await otherPDF.add([legacy], to: id)
        let wire = try mac.items(owner: uid).map(\.record)
        _ = try other.transaction { store, _ in try store.receive(wire) }
        try await otherStore.seed(id, uid: uid, engine: other, body: body)
        try await otherPDF.seed(id, uid: uid, engine: other)
        try await otherStore.project(id, uid: uid, engine: other, body: body)
        try await otherPDF.project(id, uid: uid, engine: other)
        check(try await otherStore.read(id).notes.first { $0.id == noteID }?.text == "edited on phone")
        check(try await otherPDF.load(id).first { $0.id == "aa" }?.note == "phone again")
        check(try Set(other.lostItems().map(\.text)).isSuperset(of: ["legacy phone edit", "legacy phone PDF"]))
        print("PASS first import retains unsynchronized legacy phone comments without overwriting Mac")
        try mac.transaction {
            let r = SyncRecorder(mac, device: macID)
            try r.delete("note", remote, at: time + 100)
            try r.delete("pdfnote", "aa", at: time + 100)
            try r.delete("ask", otherQuestion, at: time + 100)
        }
        try receiveMac()
        let path = root.appendingPathComponent("Workspace").appendingPathComponent(ReaderDigest.sha256(id) + ".json")
        let old = try Data(contentsOf: path)
        try Data("bad".utf8).write(to: path)
        do { try await MobileSyncNotes.apply(phone); fatalError("corrupt file accepted") } catch {}
        check(try Data(contentsOf: path) == Data("bad".utf8))
        check(try phone.pending().contains { $0.record.key.c == "note" })
        check(try await pdf.load(id).isEmpty)
        try old.write(to: path)
        let restarted = try MobileSyncEngine(url: db)
        MobileSyncLink.bind(restarted, papers: [paper])
        try await MobileSyncNotes.apply(restarted)
        let after = try await workspace.read(id)
        check(!after.notes.contains { $0.id == remote && $0.deletedAt == nil })
        check(!after.turns.contains { $0.id == otherQuestion })
        check(try restarted.pending().isEmpty)
        print("PASS Mac → iOS delete, corrupt-file isolation and replay after restart")
    }
}
