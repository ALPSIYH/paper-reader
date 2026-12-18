import Foundation

actor ScanProbe {
    var first = false
    var open = false
    var ready: CheckedContinuation<Void, Never>?
    var release: CheckedContinuation<Void, Never>?
    func record(_ batch: [LibraryPaper], completed: Int) async {
        if completed == 1 {
            first = !batch.isEmpty; ready?.resume(); ready = nil
            if !open { await withCheckedContinuation { release = $0 } }
        }
    }
    func waitForFirst() async { if !first { await withCheckedContinuation { ready = $0 } } }
    func proceed() { open = true; release?.resume(); release = nil }
}

@main struct LibraryStoreTests {
    static func check(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !condition() { throw ReaderError.message("FAIL: " + message) }
    }

    @MainActor static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("reader-store-tests-" + UUID().uuidString, isDirectory: true)
        let sources = root.appendingPathComponent("sources/papers", isDirectory: true)
        let support = root.appendingPathComponent("support", isDirectory: true)
        let documents = root.appendingPathComponent("documents", isDirectory: true)
        let offline = support.appendingPathComponent("Offline", isDirectory: true)
        let suite = "reader-test-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite); try? fm.removeItem(at: root) }
        func fixture(_ id: String, local: Bool = false) throws -> LibraryPaper {
            let folder = sources.appendingPathComponent(id, isDirectory: true)
            try fm.createDirectory(at: folder.appendingPathComponent("pdfs"), withIntermediateDirectories: true)
            try Data(repeating: 65, count: 1000).write(to: folder.appendingPathComponent("pdfs/v1.pdf"))
            try Data("{\"title\":\"\(id)\",\"year\":2020,\"type\":\"journal_article\"}".utf8).write(to: folder.appendingPathComponent("meta.json"))
            return LibraryFiles.scanPaper(folder, root: sources, local: local)!
        }
        let ordinary = try fixture("2020_ordinary")
        let reading = try fixture("2020_reading")
        let drafting = try fixture("2020_draft")
        let generating = try fixture("2020_generating")
        let local = try fixture("2020_local", local: true)
        let orphan = try fixture("2020_orphan")
        for paper in [ordinary, reading, drafting, generating, local, orphan] { _ = try await LibraryFiles.cache(paper, root: offline) }
        let draftDirectory = LibraryFiles.cacheFolder(drafting.id, root: offline)
        try "# Unsynchronized draft".write(to: draftDirectory.appendingPathComponent("bilingual_new_draft.md"), atomically: true, encoding: .utf8)
        try fm.removeItem(at: orphan.pdf!)
        var indexedOrdinary = ordinary; indexedOrdinary.tags = ["identity"]; indexedOrdinary.titleZH = "中文题名"; indexedOrdinary.journal = "Updated journal"
        try LibraryFiles.writeCatalog([indexedOrdinary, reading, drafting, generating, local, orphan], libraryURL: nil, to: support.appendingPathComponent("catalog.json"))
        let store = LibraryStore(supportRoot: support, documentsRoot: documents, defaults: defaults, restoreBookmark: false)
        try check(store.papers.count == 6, "catalog is visible synchronously before refresh")
        try check(store.papers.first { $0.id == ordinary.id }?.tags == ["identity"], "new catalog metadata takes precedence over old offline package metadata")
        try check(store.cacheLimitBytes == 1_073_741_824, "default configurable cache limit is 1 GiB")
        await store.refresh()
        try check(store.papers.count == 6, "offline refresh preserves catalog papers")
        try check(store.papers.first { $0.id == ordinary.id }?.titleZH == "中文题名", "offline refresh does not discard new Chinese title and facets")
        let offlineOpen = try await store.prepare(reading)
        try check(offlineOpen.pdf != nil, "previously downloaded PDF opens without a live folder grant")
        store.setReading(reading.id); store.setGenerating(generating.id, active: true)
        await store.refreshCacheInfo()
        try check(store.cacheInfo[ordinary.id]?.pdfAvailableOffline == true, "offline PDF status is based on actual local file")
        try check(store.cacheInfo[drafting.id]?.hasLocalDrafts == true, "unpublished local manuscript protects package")
        let offlineDraft = store.availablePapers.first { $0.id == drafting.id }!
        try check(offlineDraft.hasManuscript && offlineDraft.markdowns.isEmpty, "offline draft counts without fabricating a source URL")
        try check(!JSONDecoder().decode(LibraryPaper.self, from: JSONEncoder().encode(offlineDraft)).hasManuscript, "cache state must not leak into persisted metadata")
        let scratch = LibraryFiles.cacheFolder(generating.id, root: offline)
        let pending = scratch.appendingPathComponent("bilingual_interrupted.md")
        let auxiliary = scratch.appendingPathComponent("notes.md")
        try Data().write(to: pending)
        try Data("unrelated".utf8).write(to: auxiliary)
        await store.refreshCacheInfo()
        func hasDraft() -> Bool { store.availablePapers.first { $0.id == generating.id }?.hasManuscript == true }
        try check(!hasDraft() && store.cacheInfo[generating.id]?.hasLocalDrafts == true, "unfinished or unrelated assets are protected without being counted")
        try Data("ready".utf8).write(to: pending)
        await store.refreshCacheInfo()
        try check(hasDraft(), "a completed offline draft updates an unchanged catalog")
        let member = store.papers.firstIndex { $0.id == generating.id }!
        store.papers[member].directory = documents
        try check(!hasDraft(), "unrelated same-ID library cannot inherit a local manuscript")
        store.papers[member].directory = generating.directory
        try check(hasDraft(), "restoring the matching catalog reuses its cache index")
        try fm.removeItem(at: pending); try fm.removeItem(at: auxiliary)
        await store.refreshCacheInfo()
        try check(!hasDraft(), "deleting a draft removes the badge and filter match")
        let usageBefore = store.cacheUsageBytes
        // Leaving the reading screen must not make the active audio document evictable.
        store.setListening(reading.id)
        store.setReading(nil)
        let removed = try await store.clearDownloadCache()
        try check(removed > 0 && removed == usageBefore - store.cacheUsageBytes, "cleanup reports actual released bytes")
        try check(!fm.fileExists(atPath: LibraryFiles.cacheFolder(ordinary.id, root: offline).path), "recoverable unused package is reclaimed")
        for paper in [reading, drafting, generating, local, orphan] {
            try check(fm.fileExists(atPath: LibraryFiles.cacheFolder(paper.id, root: offline).path), "protected package survives: " + paper.id)
        }
        try check(store.cacheInfo[reading.id]?.isProtected == true, "listening protects a paper after leaving its reading screen")
        try check(fm.fileExists(atPath: local.pdf!.path), "local source original is untouched")
        _ = try await LibraryFiles.cache(ordinary, root: offline)
        store.cacheLimitBytes = 1
        _ = try await store.applyCacheLimit()
        try check(!fm.fileExists(atPath: LibraryFiles.cacheFolder(ordinary.id, root: offline).path), "quota evicts only recoverable packages")
        try check(store.cacheUsageBytes > 1, "protected originals/drafts may exceed limit rather than be deleted")
        try check(defaults.integer(forKey: "PaperReader.cacheLimitBytes.v1") == 1, "capacity setting persists")
        let denied = try fixture("2020_denied")
        _ = try await LibraryFiles.cache(denied, root: offline)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: denied.pdf!.path)
        try check(LibraryFiles.cacheEntry(LibraryFiles.cacheFolder(denied.id, root: offline))?.info.isProtected == true,
                  "existing but unreadable source protects its only readable cached copy")
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: denied.pdf!.path)

        let oldJSON = #"{"id":"old","title":"Old","directory":"file:///tmp/old","markdowns":[],"isLocal":false}"#.data(using: .utf8)!
        let old = try JSONDecoder().decode(LibraryPaper.self, from: oldJSON)
        try check(old.tags.isEmpty && old.journal.isEmpty, "old offline metadata decodes without fabricating missing facets")
        var first = ordinary; first.title = "Social Identity"; first.titleZH = "社会认同"; first.tags = ["identity", "politics"]; first.methodTags = ["experiment"]; first.attributeTags = ["empirical"]; first.jcrTags = ["Q1"]; first.journal = "Example"; first.collections = ["A"]
        var second = reading; second.tags = ["identity"]; second.methodTags = ["survey"]; second.jcrTags = ["Q2"]
        let all = [first, second, old]
        var filter = LibrarySearch.Filter(); filter.tags = ["identity", "politics"]
        try check(LibrarySearch.apply(all, filter: filter).count == 2, "within-group default OR")
        filter.tagMode = .and
        try check(LibrarySearch.apply(all, filter: filter).map(\.id) == [first.id], "within-group AND requires all")
        filter.tagMode = .or; filter.methods = ["survey"]
        try check(LibrarySearch.apply(all, filter: filter).map(\.id) == [second.id], "different groups intersect")
        filter = LibrarySearch.Filter(); filter.query = "社会认同 2020"; filter.year = "2020"; filter.type = "journal_article"; filter.journal = "Example"; filter.collection = "A"
        try check(LibrarySearch.apply(all, filter: filter).map(\.id) == [first.id], "metadata query and all scalar filters intersect")
        let facets = LibrarySearch.facets(all)
        try check(facets.tags == ["identity", "politics"] && !facets.types.contains("untyped"), "facets use only present metadata")

        let projects = root.appendingPathComponent("sources/projects", isDirectory: true)
        try fm.createDirectory(at: projects, withIntermediateDirectories: true)
        try "# Project: A\n- **[2020_ordinary]** A title".write(to: projects.appendingPathComponent("Project_A.md"), atomically: true, encoding: .utf8)
        try check(LibraryFiles.projectCollections(root.appendingPathComponent("sources"))[ordinary.id] == ["Project_A"], "explicit project membership is read without SQLite")
        try check(LibraryFiles.projectCollections(sources).isEmpty, "papers-only permission does not read sibling project metadata")
        let probe = ScanProbe()
        let scan = Task.detached { try await LibraryFiles.scanIncrementally(sources, batchSize: 1) { batch, done, _ in await probe.record(batch, completed: done) } }
        await probe.waitForFirst()
        scan.cancel(); await probe.proceed()
        do { _ = try await scan.value; throw ReaderError.message("FAIL: progressive scan ignored cancellation") }
        catch is CancellationError { }
        print("PASS: catalog boot/offline, quota, original/draft/reading/generation protection, true PDF status, backward decode, facets, progressive cancellation")
    }
}
