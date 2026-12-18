import Foundation

private actor LibraryGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    private(set) var entered = false
    func wait() async {
        entered = true
        if !released { await withCheckedContinuation { continuation = $0 } }
    }
    func release() { released = true; continuation?.resume(); continuation = nil }
}

private actor OpenResult {
    private(set) var completed = false
    func finish() { completed = true }
}

@main struct LibraryThreadingTests {
    static func check(_ value: Bool, _ message: String) throws {
        if !value { throw ReaderError.message("FAIL: " + message) }
    }

    static func wait(_ message: String, until condition: () async -> Bool) async throws {
        for _ in 0..<2000 {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        throw ReaderError.message("FAIL: timed out: " + message)
    }

    @MainActor static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("reader-threading-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try await startup(root.appendingPathComponent("startup"))
        try await missingCatalog(root.appendingPathComponent("missing-catalog"))
        try await deletion(root.appendingPathComponent("delete"), fail: false)
        try await deletion(root.appendingPathComponent("delete-failure"), fail: true)
        try await queuedCleanup(root.appendingPathComponent("queued"), holdStatistics: false)
        try await queuedCleanup(root.appendingPathComponent("statistics"), holdStatistics: true)
        print("PASS: synchronous catalog before background scans; original merge precedence; stale startup discarded; catalog awaits committed writes; same-paper partial deletion blocks reading/generation, another uncached paper opens; queued cleanup and global statistics do not block other opens; deletion failure releases access")
    }

    static func checkRemovalThread() throws {
        try check(!Thread.isMainThread, "cache removal must leave main thread")
    }

    static func fixture(_ root: URL, _ id: String) throws -> LibraryPaper {
        let folder = root.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("pdfs"), withIntermediateDirectories: true)
        let pdf = folder.appendingPathComponent("pdfs/original.pdf")
        try Data(repeating: 65, count: 8192).write(to: pdf)
        return LibraryPaper(id: id, title: id, directory: folder, pdf: pdf)
    }

    @MainActor static func startup(_ root: URL) async throws {
        let lane = FileWork(), catalogLane = FileWork(), gate = LibraryGate()
        let held = Task { await lane.withAccess { await gate.wait() } }
        try await wait("startup gate") { await gate.entered }
        let support = root.appendingPathComponent("support")
        let offline = support.appendingPathComponent("Offline")
        let docs = root.appendingPathComponent("docs")
        let defaults = UserDefaults(suiteName: root.lastPathComponent + UUID().uuidString)!
        let old = try fixture(root, "indexed")
        _ = try await LibraryFiles.cache(old, root: offline)
        var indexed = old; indexed.titleZH = "索引里的新题名"; indexed.tags = ["catalog"]
        try LibraryFiles.writeCatalog([indexed], libraryURL: nil, to: support.appendingPathComponent("catalog.json"))
        let store = LibraryStore(supportRoot: support, documentsRoot: docs, defaults: defaults,
                                 restoreBookmark: false, scanWork: lane, catalogWork: catalogLane)
        try check(store.papers == [indexed], "catalog is visible before suspended directory scans")
        try check(store.isRestoring, "restoration is visible while directory scans are suspended")
        await gate.release(); await held.value; await store.waitForStartup()
        try check(store.papers == [indexed], "catalog metadata still overrides old offline metadata")
        try check(!store.isRestoring, "restoration ends only after applying the restored list")

        // Simulate a second selection's restoration before the first scan returns.
        let nextGate = LibraryGate()
        let nextHeld = Task { await lane.withAccess { await nextGate.wait() } }
        try await wait("second startup gate") { await nextGate.entered }
        store.loadCached()
        var newer = indexed; newer.titleZH = "下一次恢复的新题名"
        try LibraryFiles.writeCatalog([newer], libraryURL: nil, to: support.appendingPathComponent("catalog.json"))
        store.loadCached()
        await nextGate.release(); await nextHeld.value; await store.waitForStartup()
        try check(store.papers == [newer], "obsolete startup cannot overwrite latest catalog snapshot")

        let writeGate = LibraryGate()
        let heldWriter = Task { await catalogLane.withAccess { await writeGate.wait() } }
        try await wait("catalog gate") { await writeGate.entered }
        let finished = OpenResult()
        let refresh = Task { await store.refresh(); await finished.finish() }
        try await wait("catalog save is queued") { await catalogLane.waitingCount == 1 }
        try check(!(await finished.completed), "refresh waits for its actual catalog commit")
        await writeGate.release(); await heldWriter.value; await refresh.value
        let saved = LibraryFiles.readCatalog(support.appendingPathComponent("catalog.json"))
        try check(saved?.papers == store.papers, "catalog persists the same merged snapshot")
    }

    @MainActor static func missingCatalog(_ root: URL) async throws {
        let lane = FileWork(), gate = LibraryGate()
        let held = Task { await lane.withAccess { await gate.wait() } }
        try await wait("missing catalog scan gate") { await gate.entered }
        let support = root.appendingPathComponent("support")
        let paper = try fixture(root, "offline")
        _ = try await LibraryFiles.cache(paper, root: support.appendingPathComponent("Offline"))
        let defaults = UserDefaults(suiteName: root.lastPathComponent + UUID().uuidString)!
        let store = LibraryStore(supportRoot: support, documentsRoot: root.appendingPathComponent("docs"),
                                 defaults: defaults, restoreBookmark: false, scanWork: lane)
        try check(store.papers.isEmpty && store.isRestoring, "missing index is restoring, never a completed empty library")
        await gate.release(); await held.value; await store.waitForStartup()
        try check(store.papers == [paper] && !store.isRestoring, "cached papers appear before restoration ends")
    }

    @MainActor static func deletion(_ root: URL, fail: Bool) async throws {
        let support = root.appendingPathComponent("support"), offline = support.appendingPathComponent("Offline")
        let docs = root.appendingPathComponent("docs"), gate = LibraryGate()
        let first = try fixture(root, "A"), other = try fixture(root, "B")
        let originalPrepared = try await LibraryFiles.cache(first, root: offline)
        let defaults = UserDefaults(suiteName: root.lastPathComponent + UUID().uuidString)!
        let store = LibraryStore(supportRoot: support, documentsRoot: docs, defaults: defaults,
                                 restoreBookmark: false, removeCache: { directory in
            try checkRemovalThread()
            // Remove one real file, then hold the operation with the package half deleted.
            if let pdf = LibraryFiles.cached(first.id, root: offline)?.pdf {
                try FileManager.default.removeItem(at: pdf)
            }
            await gate.wait()
            if fail { throw CocoaError(.fileWriteUnknown) }
            try FileManager.default.removeItem(at: directory)
        })
        await store.waitForStartup()
        let cleanup = Task { try await store.clearDownloadCache() }
        try await wait("partial deletion") { await gate.entered }
        let sameDone = OpenResult(), otherDone = OpenResult(), generationDone = OpenResult()
        store.setReading(first.id)
        store.setGenerating(first.id, active: true)
        let generation = Task {
            let result = try await store.prepareForGeneration(originalPrepared)
            await generationDone.finish()
            return result
        }
        let same = Task {
            let result = try await store.prepare(first)
            await sameDone.finish()
            return result
        }
        let different = Task {
            let result = try await store.prepare(other)
            await otherDone.finish()
            return result
        }
        try await wait("other uncached paper opens while A is still being removed") { await otherDone.completed }
        let preparedOther = try await different.value
        try check(try Data(contentsOf: preparedOther.pdf!) == Data(repeating: 65, count: 8192), "other paper's PDF is intact")
        try check(!(await sameDone.completed), "same paper cannot read a half-deleted package")
        try check(!(await generationDone.completed), "generation must also wait for same-paper deletion")
        await gate.release()
        if fail {
            do { _ = try await cleanup.value; try check(false, "expected injected removal failure") }
            catch let error as CocoaError { try check(error.code == .fileWriteUnknown, "cleanup reports original failure") }
        } else { try check(try await cleanup.value > 0, "successful cleanup reports freed bytes") }
        let generationPaper = try await generation.value
        try check(try Data(contentsOf: generationPaper.pdf!) == Data(repeating: 65, count: 8192), "generation receives complete recached source")
        store.setGenerating(first.id, active: false)
        let prepared = try await same.value
        try check(try Data(contentsOf: prepared.pdf!) == Data(repeating: 65, count: 8192), "same paper reopens complete source after removal")
        // Drain queued quota requests before removing the fixture tree.
        _ = try await store.applyCacheLimit()
    }

    @MainActor static func queuedCleanup(_ root: URL, holdStatistics: Bool) async throws {
        let support = root.appendingPathComponent("support"), offline = support.appendingPathComponent("Offline")
        let first = try fixture(root, "A"), other = try fixture(root, "B")
        _ = try await LibraryFiles.cache(first, root: offline)
        if holdStatistics { _ = try await LibraryFiles.cache(other, root: offline) }
        let cleanupLane = FileWork(), statisticsLane = FileWork(), gate = LibraryGate()
        let defaults = UserDefaults(suiteName: root.lastPathComponent + UUID().uuidString)!
        let store = LibraryStore(supportRoot: support, documentsRoot: root.appendingPathComponent("docs"),
                                 defaults: defaults, restoreBookmark: false,
                                 cacheInfoWork: statisticsLane, cleanupWork: cleanupLane)
        await store.waitForStartup()
        let lane = holdStatistics ? statisticsLane : cleanupLane
        let held = Task { await lane.withAccess { await gate.wait() } }
        try await wait("cleanup/statistics gate") { await gate.entered }
        let cleanup = Task { try await store.clearDownloadCache() }
        try await wait("cleanup is queued before any removal") { await lane.waitingCount == 1 }
        store.setReading(other.id)
        let done = OpenResult()
        let open = Task {
            let result = try await store.prepare(other)
            await done.finish()
            return result
        }
        try await wait("other open is not behind queued cleanup/global enumeration") { await done.completed }
        let prepared = try await open.value
        try check(try Data(contentsOf: prepared.pdf!) == Data(repeating: 65, count: 8192), "other PDF is complete before cleanup can proceed")
        await gate.release(); await held.value; _ = try await cleanup.value
        _ = try await store.applyCacheLimit()
    }

}
