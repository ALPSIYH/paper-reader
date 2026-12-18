import Foundation

@main struct CacheConcurrencyTests {
    @MainActor static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("reader-cache-race-" + UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let support = root.appendingPathComponent("support"), offline = support.appendingPathComponent("Offline")
        let defaults = UserDefaults(suiteName: root.lastPathComponent)!
        defer { defaults.removePersistentDomain(forName: root.lastPathComponent) }
        let store = LibraryStore(supportRoot: support, documentsRoot: root.appendingPathComponent("documents"), defaults: defaults, restoreBookmark: false)
        for n in 0..<16 {
            let folder = root.appendingPathComponent("sources/paper_\(n)")
            try fm.createDirectory(at: folder.appendingPathComponent("pdfs"), withIntermediateDirectories: true)
            let pdf = folder.appendingPathComponent("pdfs/original.pdf")
            try Data(repeating: 65, count: 100_000).write(to: pdf)
            _ = try await LibraryFiles.cache(LibraryPaper(id: folder.lastPathComponent, title: "fixture", directory: folder, pdf: pdf), root: offline)
        }
        await store.refreshCacheInfo()
        let before = store.cacheUsageBytes
        store.cacheLimitBytes = before - 200_000
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<12 { group.addTask { _ = try? await store.applyCacheLimit() } }
        }
        await store.refreshCacheInfo()
        let count = LibraryFiles.cacheEntries(root: offline).count
        guard count >= 13, store.cacheUsageBytes <= store.cacheLimitBytes else {
            throw ReaderError.message("Concurrent cleanup over-evicted or exceeded quota: \(count) packages, \(store.cacheUsageBytes) bytes")
        }
        print("PASS: 12 concurrent quota requests retain \(count)/16 packages; \(before) → \(store.cacheUsageBytes) bytes")
    }
}
