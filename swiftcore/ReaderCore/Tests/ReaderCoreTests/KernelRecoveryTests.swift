import XCTest
@testable import ReaderCore

final class KernelRecoveryTests: XCTestCase {
    private var root: URL!
    private let id = "i_000000000001"
    private var marks: String { "docs/\(id)/annotations" }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    private func document() throws -> (CoreApp, LocalBackend) {
        let app = try CoreApp(dataDir: root, dev: true)
        try app.db.run("INSERT INTO docs(id,voice,source,prepare,lang,created_at,updated_at) VALUES(?, 'plus:a','cloud','ahead','en','2026','2026')", [id])
        let api = LocalBackend()
        CoreRoutes.registerFiles(api, app)
        return (app, api)
    }

    func testDamagedAnnotationsCannotBeReadAsEmptyOrReplaced() async throws {
        let (app, api) = try document()
        let url = URL(fileURLWithPath: CoreFiles.shared(app).docAnnotationsFile(id))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        for bad in [#"{"highlights":[{"id":"a","note":"old"}]"#, #"{"highlights":"bad"}"#, #"{"highlights":[null]}"#, "[]"] {
            let original = Data(bad.utf8)
            try original.write(to: url)
            let get = try await api.send(BackendRequest("GET", marks))
            let put = try await api.send(.json("PUT", marks, ["highlights": []]))
            XCTAssertFalse(get.ok)
            XCTAssertFalse(put.ok)
            XCTAssertEqual(try Data(contentsOf: url), original)
        }
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: root.appendingPathComponent("unavailable"))
        let attempted = try await api.send(.json("PUT", marks, ["highlights": []]))
        XCTAssertFalse(attempted.ok)
        XCTAssertTrue(try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true)
    }

    func testOnlyCurrentRevisionCanReplaceLocalAnnotations() async throws {
        let (app, api) = try document()
        let get = BackendRequest("GET", marks, query: ["revision": "1"])
        let first = try await api.send(get)
        let v = try XCTUnwrap(PJ.parse(String(decoding: first.body, as: UTF8.self))?.get("revision").string)
        let put = try BackendRequest.json("PUT", marks, ["revision": v, "highlights": [["id": "a", "note": "first", "page": 1]]] as [String: Any])
        let saved = try await api.send(put)
        let next = try XCTUnwrap(PJ.parse(String(decoding: saved.body, as: UTF8.self))?.get("revision").string)
        XCTAssertNotEqual(v, next)
        let files = CoreFiles.shared(app)
        XCTAssertThrowsError(try files.putMarks(files.docAnnotationsFile(id), [], expected: v))
        let stale = try await api.send(.json("PUT", marks, ["revision": v, "highlights": []] as [String: Any]))
        XCTAssertEqual(stale.status, 409)
        let now = try await api.send(get)
        XCTAssertTrue(String(decoding: now.body, as: UTF8.self).contains("first"))
        let clear = try await api.send(.json("PUT", marks, ["revision": next, "highlights": []] as [String: Any]))
        XCTAssertTrue(clear.ok)
    }

    func testCoincidentNotesRetainDifferentTextAndDeleteByIdentity() async throws {
        let (_, api) = try document()
        func mark(_ id: String, _ text: String, _ x: Double = 0.1) -> [String: Any] {
            ["id": id, "page": 1, "note": text, "rects": [["x": x, "y": 0.2, "w": 0.3, "h": 0.4]]]
        }
        let a = mark("a", "first"), b = mark("b", "second")
        let put = try await api.send(.json("PUT", marks, ["highlights": [a, b, mark("c", "first"), mark("d", "")]]))
        XCTAssertTrue(put.ok)
        func ids() async throws -> [String] {
            let get = try await api.send(BackendRequest("GET", marks))
            let root = try XCTUnwrap(PJ.parse(String(decoding: get.body, as: UTF8.self)))
            return root.get("highlights").array?.compactMap { $0.get("id").string } ?? []
        }
        let before = try await ids()
        XCTAssertEqual(before, ["a", "b"])
        _ = try await api.send(.json("PUT", marks, ["highlights": [b]]))
        let after = try await ids()
        XCTAssertEqual(after, ["b"])

        let remote = [a, b, mark("e", "first", 0.101), mark("f", "first", 0.101001), mark("g", "")]
        XCTAssertEqual(CoreFiles.dedupeSynced(remote.map(PJ.from)).compactMap { $0.get("id").string }, ["a", "b", "f"])
    }

    func testFailedCommitRollsBackAndDoesNotFireHook() throws {
        let db = try CoreDB(path: ":memory:")
        try db.run("PRAGMA foreign_keys = ON")
        try db.run("CREATE TABLE parent(id INTEGER PRIMARY KEY)")
        try db.run("CREATE TABLE child(pid INTEGER REFERENCES parent(id) DEFERRABLE INITIALLY DEFERRED)")
        var commits = 0
        db.onCommit.append { commits += 1 }
        XCTAssertThrowsError(try db.tx { try db.run("INSERT INTO child VALUES(9)") })
        XCTAssertEqual(commits, 0)
        XCTAssertEqual(try db.val("SELECT COUNT(*) FROM child") as? Int64, 0)
        try db.tx {
            try db.run("INSERT INTO parent VALUES(1)")
            _ = try db.tx { try db.run("INSERT INTO child VALUES(1)") }
        }
        XCTAssertEqual(commits, 1)
        XCTAssertThrowsError(try db.val("SELECT abs(-9223372036854775808)"))
        XCTAssertNil(try db.val("SELECT NULL"))
        XCTAssertNil(try db.val("SELECT 1 WHERE 0"))
    }

    func testBackupRetriesInSameProcessWithoutReplacingEarlierResults() throws {
        let db = try CoreDB(path: root.appendingPathComponent("source.db").path)
        try db.run("INSERT INTO notes(id,kind,text,created_at) VALUES('a','note','original','2026')")
        let dir = root.appendingPathComponent("backup")
        try Data().write(to: dir)
        let backup = CoreBackup(db: db, folder: dir.path)
        XCTAssertThrowsError(try backup.runIfDue())
        try FileManager.default.moveItem(at: dir, to: root.appendingPathComponent("unblocked"))
        let saved = try XCTUnwrap(backup.runIfDue())
        XCTAssertTrue(try String(contentsOfFile: saved, encoding: .utf8).contains("original"))
        XCTAssertNil(try backup.runIfDue())
        // 模拟上次启动前留下的损坏备份；原字节不能被当天的新尝试覆盖。
        let bytes = Data("incomplete".utf8)
        try bytes.write(to: URL(fileURLWithPath: saved))
        let restarted = CoreBackup(db: db, folder: dir.path)
        XCTAssertThrowsError(try restarted.runIfDue())
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: saved)), bytes)
    }

    func testAttachedBackupReportsFailureAndCompletesQueuedRetry() throws {
        let db = try CoreDB(path: root.appendingPathComponent("source.db").path)
        let dir = root.appendingPathComponent("backup")
        try Data().write(to: dir)
        let backup = CoreBackup(db: db, folder: dir.path)
        backup.attach()
        _ = try db.tx { try db.run("INSERT INTO notes(id,kind,text,created_at) VALUES('a','note','first','2026')") }
        XCTAssertFalse(backup.flush())
        XCTAssertNotNil(backup.lastError)
        try FileManager.default.moveItem(at: dir, to: root.appendingPathComponent("unblocked"))
        backup.request()
        XCTAssertTrue(backup.flush())
        XCTAssertNil(backup.lastError)
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1)
        let file = try XCTUnwrap(files.first)
        XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains("first"))
    }

    func testDelayedPageCannotUndoManualUnreadButNewReadingCan() async throws {
        let (app, api) = try document()
        CoreRoutes.registerDocs(api, app)
        let path = "docs/\(id)/progress"
        func report(_ time: UInt64, _ page: Int) async throws -> PJ {
            let body: [String: Any] = ["view": "pdf", "pos": page, "total": 100, "queued_ns": time]
            let result = try await api.send(.json("POST", path, body))
            return try XCTUnwrap(PJ.parse(String(decoding: result.body, as: UTF8.self))).get("doc")
        }
        let previous = try await report(DispatchTime.now().uptimeNanoseconds, 80)
        XCTAssertEqual(previous.get("read_state").string, "reading")
        let stale = DispatchTime.now().uptimeNanoseconds
        let marked = try await api.send(.json("POST", path, ["mark": "unread"]))
        XCTAssertTrue(marked.ok)
        let ignored = try await report(stale, 96)
        XCTAssertEqual(ignored.get("read_state").string, "unread")
        XCTAssertEqual(ignored.get("progress").pureInt, 0)
        let fresh = try await report(DispatchTime.now().uptimeNanoseconds, 8)
        XCTAssertEqual(fresh.get("progress").pureInt, 8)
        let outstanding = DispatchTime.now().uptimeNanoseconds
        CoreDocs.shared(app).acceptedRemoteResets([id])
        let delayed = try await report(outstanding, 97)
        XCTAssertEqual(delayed.get("progress").pureInt, 8)
    }

    func testFailedPlayheadAndHeardFlushRetryAfterRecoveryWithoutResurrectingResetProgress() throws {
        let (app, _) = try document()
        let docs = CoreDocs.shared(app), db = app.db
        _ = try docs.throttleSubmit("pos", id, .pos(b: 2, h: nil, t: nil), final: true)
        _ = try docs.throttleSubmit("pos", id, .pos(b: 9, h: nil, t: nil), final: false)
        try db.run("CREATE TRIGGER blockPos BEFORE INSERT ON positions BEGIN SELECT RAISE(ABORT,'forced'); END")
        try db.run("CREATE TRIGGER blockHeard BEFORE INSERT ON heard BEGIN SELECT RAISE(ABORT,'forced'); END")
        docs.throttleFlush()
        XCTAssertThrowsError(try docs.flushBeforeReceive())
        XCTAssertThrowsError(try docs.flushBeforeRemap(id))
        XCTAssertThrowsError(try docs.throttleSubmit("heard", id, .heard([[2, 4]]), final: true))
        try db.run("DROP TRIGGER blockPos")
        try db.run("DROP TRIGGER blockHeard")
        _ = try docs.throttleSubmit("heard", id, .heard([[5, 8]]), final: true)
        docs.throttleFlush()
        XCTAssertEqual(try db.val("SELECT b FROM positions WHERE doc_id=?", [id]) as? Int64, 9)
        XCTAssertEqual(try db.val("SELECT ranges FROM heard WHERE doc_id=?", [id]) as? String, "[[2,8]]")
        try db.run("CREATE TRIGGER blockPos BEFORE INSERT ON positions BEGIN SELECT RAISE(ABORT,'forced'); END")
        XCTAssertThrowsError(try docs.throttleSubmit("pos", id, .pos(b: 11, h: nil, t: nil), final: true))
        _ = try docs.setProgress(id, .obj([("mark", .str("unread"))]))
        try db.run("DROP TRIGGER blockPos")
        docs.throttleFlush()
        XCTAssertEqual(try docs.require(id).str("read_state"), "unread")
        XCTAssertEqual(try db.val("SELECT b FROM positions WHERE doc_id=?", [id]) as? Int64, 9)
    }

    func testOpenAndRegenerateUseSameUnicodePageHeadersAndAnchors() throws {
        let pid = "Sample-01", library = root.appendingPathComponent("Library")
        let folder = library.appendingPathComponent("papers/" + pid)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let previous = ProcessInfo.processInfo.environment["READER_PAPER_LIBRARY"]
        setenv("READER_PAPER_LIBRARY", library.path, 1)
        defer {
            if let previous { setenv("READER_PAPER_LIBRARY", previous, 1) } else { unsetenv("READER_PAPER_LIBRARY") }
        }
        let app = try CoreApp(dataDir: root, dev: true)
        let files = CoreFiles.shared(app), papers = PaperDocs(app: app)
        let ocr = URL(fileURLWithPath: papers.ocrFile(pid))
        try FileManager.default.createDirectory(at: ocr.deletingLastPathComponent(), withIntermediateDirectories: true)
        let pages = [
            ["text": "Caf\u{00e9}\nResults\nA first page with the original findings."],
            ["text": "Cafe\u{0301}\nA different paragraph on page two."],
            ["text": "Caf\u{00e9}\nDiscussion\nA final discussion of the evidence."]
        ]
        try JSONEncoder().encode(["pages": pages]).write(to: ocr)
        let (row, initial) = try files.ensure(pid, force: false, raw: true)
        let did = try XCTUnwrap(row?.str("id"))
        XCTAssertEqual(initial["source"] as? String, "ocr")
        let url = root.appendingPathComponent("imports/" + did + ".md")
        let before = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(before.contains("Café"))
        XCTAssertTrue(before.contains("original findings"))
        let block = try XCTUnwrap(DocsMD.blocks(before).firstIndex { $0.1.contains("original findings") })
        let anchor = #"{"b":\#(block)}"#
        try app.db.run("INSERT INTO notes(id,doc_id,kind,text,anchor,created_at) VALUES('n',?,'note','kept',?,'2026')", [did, anchor])
        let refreshed = try papers.importsEnsure(pid, force: true, raw: nil)
        XCTAssertEqual(refreshed.docId, did)
        XCTAssertFalse(refreshed.changed)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), before)
        XCTAssertEqual(try files.docs.require(did).str("content_hash"), row?.str("content_hash"))
        XCTAssertEqual(try app.db.val("SELECT anchor FROM notes WHERE id='n'") as? String, anchor)
    }

    func testSyncKeepsUnseenAnnotationsWhenAnotherReaderDeletesAHighlight() async throws {
        let (app, api) = try document()
        try SyncTables.create(app.db)
        app.sync = CoreSync(app)
        let rect = [["x": 0.1, "y": 0.2, "w": 0.3, "h": 0.4]]
        let a: [String: Any] = ["id": "a", "page": 1, "note": "first", "rects": rect]
        let b: [String: Any] = ["id": "b", "page": 1, "note": "second", "rects": rect]
        func save(_ notes: [[String: Any]], base: Any) async throws {
            let response = try await api.send(.json("PUT", marks, ["highlights": notes, "base": base]))
            XCTAssertTrue(response.ok)
        }
        func read() async throws -> PJ {
            let response = try await api.send(BackendRequest("GET", marks, query: ["revision": "1"]))
            XCTAssertTrue(response.ok)
            return try XCTUnwrap(PJ.parse(String(decoding: response.body, as: UTF8.self)))
        }
        try await save([a], base: [String: Any]())
        let first = try await read()
        XCTAssertEqual(first.get("base").keys, ["a"])
        try await save([b], base: [String: Any]())
        let both = try await read()
        XCTAssertEqual(both.get("highlights").array?.count, 2)
        try await save([], base: first.get("base").any)
        let latest = try await read()
        XCTAssertEqual(latest.get("highlights").array?.compactMap { $0.get("note").string }, ["second"])
    }

    func testMarkRecoveryPreservesRawBytesOnLocalAndSyncReplacement() async throws {
        let (app, api) = try document()
        let files = CoreFiles.shared(app)
        let source = URL(fileURLWithPath: files.docAnnotationsFile(id))
        let paper = URL(fileURLWithPath: files.annotationsFile(id))
        let backup = root.appendingPathComponent("backup/pdf-annotations/documents/\(id).json")
        let paperBackup = root.appendingPathComponent("backup/pdf-annotations/papers/\(id).json")
        let original = Data("  { \"highlights\": [{\"page\": 1, \"id\": \"a\", \"note\": \"old\"}] }\n".utf8)
        for file in [source, paper] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try original.write(to: file)
        }
        let edit = try BackendRequest.json("PUT", marks, ["highlights": [["id": "a", "page": 1, "note": "new"]]])
        let saved = try await api.send(edit)
        XCTAssertTrue(saved.ok)
        XCTAssertEqual(try Data(contentsOf: backup), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paperBackup.path))
        _ = try await api.send(edit)
        XCTAssertEqual(try Data(contentsOf: backup), original)
        let recent = try Data(contentsOf: source)
        try files.putMarks(paper.path, [])
        XCTAssertEqual(try Data(contentsOf: paperBackup), original)
        try files.putMarks(source.path, [])
        try files.putMarks(source.path, [])
        try files.putMarks(source.path, [.obj([("id", .str("b")), ("page", .int(2))])])
        XCTAssertEqual(try Data(contentsOf: backup), recent)
        XCTAssertEqual(try Data(contentsOf: paperBackup), original)
    }

    func testMarkRecoveryFailureStopsLocalAndSyncOverwrite() async throws {
        let (app, api) = try document()
        let files = CoreFiles.shared(app)
        let file = URL(fileURLWithPath: files.docAnnotationsFile(id))
        try Data().write(to: root.appendingPathComponent("backup"))
        let create = try await api.send(.json("PUT", marks, ["highlights": [["id": "a", "page": 1, "note": "kept"]]]))
        XCTAssertTrue(create.ok)
        let original = try Data(contentsOf: file)
        let clear = try await api.send(.json("PUT", marks, ["highlights": []]))
        XCTAssertFalse(clear.ok)
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertThrowsError(try files.putMarks(file.path, []))
        XCTAssertEqual(try Data(contentsOf: file), original)
    }
}
