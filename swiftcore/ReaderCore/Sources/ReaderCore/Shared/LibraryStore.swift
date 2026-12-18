import Foundation
import Combine

@MainActor
final class LibraryStore: ObservableObject {
    @Published var papers: [LibraryPaper] = []
    @Published var isLoading = false
    @Published private(set) var isRestoring = false
    @Published var error: String?
    @Published var libraryURL: URL?
    @Published private(set) var authorizationExpired = false
    @Published private(set) var downloadProgress: [String: Double] = [:]
    @Published private(set) var downloadErrors: [String: String] = [:]
    private var downloads: [String: Task<PreparedPaper, Error>] = [:]
    private var downloadTokens: [String: UUID] = [:]
    @Published var cacheUsageBytes: Int64 = 0
    @Published var cacheInfo: [String: PaperCacheInfo] = [:]
    @Published var cacheLimitBytes: Int64 = 1_073_741_824 {
        didSet {
            if cacheLimitBytes < 0 { cacheLimitBytes = 0; return }
            defaults.set(cacheLimitBytes, forKey: "PaperReader.cacheLimitBytes.v1")
            Task { await enforceCacheLimit() }
        }
    }
    @Published var refreshCompleted = 0
    @Published var refreshTotal = 0

    private let bookmarkKey = "PaperReader.libraryBookmark.v1"
    private var scopedURL: URL?
    private var preparing: [String: Task<PreparedPaper, Error>] = [:]
    private let offlineRoot: URL
    private let importsRoot: URL
    private let catalogURL: URL
    private let defaults: UserDefaults
    private var readingID: String?
    private var listeningID: String?
    private var generatingIDs: Set<String> = []
    private var refreshTask: Task<[LibraryPaper], Error>?
    private var refreshToken: UUID?
    private var lastCatalogSave = 0
    private var startupTask: Task<Void, Never>?
    private var startupToken: UUID?
    private var cacheInfoToken = UUID()
    private var cleanupRequests = 0
    private let scanWork: FileWork
    private let catalogWork: FileWork
    private let cacheInfoWork: FileWork
    private let cleanupWork: FileWork
    private var paperWork: [String: FileWork] = [:]
    private var removing: [String: Task<Int64, Error>] = [:]
    private var preparationLeases: [UUID: String] = [:]
    private let removeCache: @Sendable (URL) async throws -> Void


    init(supportRoot: URL = ReaderPaths.support, documentsRoot: URL = ReaderPaths.documents,
         defaults: UserDefaults = .standard, restoreBookmark: Bool = true,
         scanWork: FileWork = FileWork(), catalogWork: FileWork = FileWork(),
         cacheInfoWork: FileWork = FileWork(), cleanupWork: FileWork = FileWork(),
         removeCache: @escaping @Sendable (URL) async throws -> Void = { try FileManager.default.removeItem(at: $0) }) {
        self.offlineRoot = supportRoot.appendingPathComponent("Offline", isDirectory: true)
        self.importsRoot = documentsRoot.appendingPathComponent("ImportedPapers", isDirectory: true)
        self.catalogURL = supportRoot.appendingPathComponent("catalog.json")
        self.defaults = defaults
        self.removeCache = removeCache
        self.scanWork = scanWork
        self.catalogWork = catalogWork
        self.cacheInfoWork = cacheInfoWork
        self.cleanupWork = cleanupWork
        if let limit = defaults.object(forKey: "PaperReader.cacheLimitBytes.v1") as? NSNumber { self.cacheLimitBytes = max(0, limit.int64Value) }
        try? ReaderPaths.create(offlineRoot)
        try? ReaderPaths.create(importsRoot)
        if restoreBookmark, let data = defaults.data(forKey: bookmarkKey) { do {
            var stale = false
            let url = try URL(resolvingBookmarkData: data, options: [.withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
            guard url.startAccessingSecurityScopedResource() else { throw ReaderError.message("共享书库的文件夹授权已失效。请重新选择文件夹；离线副本仍可阅读。") }
            scopedURL = url
            libraryURL = url
            if stale { defaults.set(try url.bookmarkData(options: [.minimalBookmark], includingResourceValuesForKeys: nil, relativeTo: nil), forKey: bookmarkKey) }
        } catch { self.error = error.localizedDescription; self.authorizationExpired = true }
        }
        loadCached()
    }

    deinit { startupTask?.cancel(); refreshTask?.cancel(); scopedURL?.stopAccessingSecurityScopedResource() }

    func loadCached() {
        isRestoring = true
        // A 3,000-paper catalog decoded in <=46.13 ms in the local baseline.
        // Keep its list available synchronously; only directory scans run in the actor.
        let catalog = LibraryFiles.readCatalog(catalogURL)
        let indexed = catalog.map { libraryURL == nil || $0.libraryURL == libraryURL ? $0.papers : [] } ?? []
        papers = merge(indexed)
        let offline = offlineRoot, imports = importsRoot, lane = scanWork
        let token = UUID(); startupToken = token
        startupTask = Task { [weak self] in
            let result = await lane.run {
                let cached = LibraryFiles.cachedPapers(root: offline)
                let imported = (try? LibraryFiles.scan(imports, local: true)) ?? []
                return Self.merged(cached + indexed + imported)
            }
            guard let self, self.startupToken == token else { return }
            self.papers = result
            self.isRestoring = false
            self.startupToken = nil
            self.startupTask = nil
        }
    }

    func waitForStartup() async { await startupTask?.value }

    #if DEBUG
    func loadDemoLibrary(_ url: URL) throws {
        startupToken = nil; startupTask?.cancel(); startupTask = nil; isRestoring = false
        papers = try LibraryFiles.scan(LibraryFiles.papersDirectory(url), local: true)
    }
    #endif

    func selectLibrary(_ url: URL) async throws {
        await waitForStartup()
        let didStart = url.startAccessingSecurityScopedResource()
        guard didStart else { throw ReaderError.message("没有取得所选文件夹的访问授权。请通过“文件”重新选择 iCloud Drive 中的 Paper_Library 文件夹。") }
        do {
            _ = try LibraryFiles.papersDirectory(url)
            let bookmark = try url.bookmarkData(options: [.minimalBookmark], includingResourceValuesForKeys: nil, relativeTo: nil)
            let oldRefresh = refreshTask
            cancelRefresh(); refreshToken = nil; refreshTask = nil; isLoading = false
            if let oldRefresh { _ = await oldRefresh.result }
            await catalogWork.run { } // Drain the previous library's committed writes before switching.
            scopedURL?.stopAccessingSecurityScopedResource()
            scopedURL = url
            libraryURL = url
            authorizationExpired = false
            defaults.set(bookmark, forKey: bookmarkKey)
            loadCached()
            error = nil
            await refresh()
        } catch {
            url.stopAccessingSecurityScopedResource()
            throw error
        }
    }

    func refresh() async {
        await waitForStartup()
        guard !isLoading else { return }
        isLoading = true
        let token = UUID(); refreshToken = token
        refreshCompleted = 0; refreshTotal = 0; lastCatalogSave = 0
        defer { if refreshToken == token { isLoading = false; refreshTask = nil; refreshToken = nil } }
        let offline = offlineRoot, imports = importsRoot, selection = libraryURL, previous = papers
        let lane = scanWork
        let task = Task { [weak self] () throws -> [LibraryPaper] in
            let recipient = self
            return try await lane.withAccess {
                let cached = LibraryFiles.cachedPapers(root: offline)
                let local = (try? LibraryFiles.scan(imports, local: true)) ?? []
                guard let selection else { return cached + previous + local }
                let root = try LibraryFiles.papersDirectory(selection)
                let memberships = LibraryFiles.projectCollections(selection)
                let scanned = try await LibraryFiles.scanIncrementally(root, collections: memberships) { batch, completed, total in
                    await recipient?.receiveBatch(batch, completed: completed, total: total, token: token)
                }
                return cached + local + scanned
            }
        }
        refreshTask = task
        do {
            let refreshed = try await task.value
            guard refreshToken == token else { return }
            papers = merge(refreshed)
            await persistCatalog(token: token)
            guard refreshToken == token else { return }
            error = nil
        } catch is CancellationError {
            guard refreshToken == token else { return }
            await persistCatalog(token: token)
            guard refreshToken == token else { return }
            self.error = "已停止刷新；已载入的文献仍可使用。"
        } catch {
            guard refreshToken == token else { return }
            noteAuthorizationError(error)
            self.error = "无法刷新共享书库：\(error.localizedDescription) 已保留本机导入与离线文献。"
        }
        await refreshCacheInfo()
    }

    func cancelRefresh() { refreshTask?.cancel() }

    private func receiveBatch(_ batch: [LibraryPaper], completed: Int, total: Int, token: UUID) async {
        guard refreshToken == token else { return }
        papers = merge(papers + batch)
        refreshCompleted = completed; refreshTotal = total
        if completed - lastCatalogSave >= 128 || completed == total {
            await persistCatalog(token: token)
            guard refreshToken == token else { return }
            lastCatalogSave = completed
        }
    }

    private func persistCatalog(token: UUID) async {
        guard refreshToken == token else { return }
        let snapshot = papers, selection = libraryURL, url = catalogURL
        do {
            try await catalogWork.run { try LibraryFiles.writeCatalog(snapshot, libraryURL: selection, to: url) }
        } catch {
            guard refreshToken == token else { return }
            self.error = "无法保存书目目录：\(error.localizedDescription)"
        }
    }

    func setListening(_ id: String?) { listeningID = id; updateProtectionFlags() }

    func setReading(_ id: String?) {
        readingID = id
        if let id {
            let pending = removing[id], lane = worker(for: id), root = offlineRoot
            Task {
                if let pending { _ = await pending.result }
                await lane.run { LibraryFiles.touchCache(id, root: root) }
            }
        }
        updateProtectionFlags()
        if id == nil { Task { await enforceCacheLimit() } }
    }

    func setGenerating(_ id: String, active: Bool) {
        if active { generatingIDs.insert(id) } else { generatingIDs.remove(id) }
        updateProtectionFlags()
        if !active { Task { await enforceCacheLimit() } }
    }

    private var protectedIDs: Set<String> {
        Set(preparationLeases.values).union(preparing.keys).union(generatingIDs).union(readingID.map { [$0] } ?? []).union(listeningID.map { [$0] } ?? [])
    }

    private func updateProtectionFlags() {
        for id in protectedIDs {
            if var info = cacheInfo[id] { info.isProtected = true; cacheInfo[id] = info }
        }
    }

    func refreshCacheInfo() async {
        let root = offlineRoot, local = papers.filter(\.isLocal)
        let token = UUID(); cacheInfoToken = token
        let (entries, localPDFs) = await cacheInfoWork.run {
            let entries = LibraryFiles.cacheEntries(root: root)
            let available = Set(local.filter { $0.pdf.map(LibraryFiles.readableLocalFile) ?? false }.map(\.id))
            return (entries, available)
        }
        guard token == cacheInfoToken else { return }
        var indexed: [String: PaperCacheInfo] = [:]
        for entry in entries {
            var info = entry.info; info.isProtected = info.isProtected || protectedIDs.contains(entry.id)
            indexed[entry.id] = info
        }
        for paper in local {
            var info = indexed[paper.id] ?? PaperCacheInfo()
            info.pdfAvailableOffline = info.pdfAvailableOffline || localPDFs.contains(paper.id)
            info.isProtected = true; indexed[paper.id] = info
        }
        cacheInfo = indexed
        cacheUsageBytes = entries.reduce(0) { $0 + $1.info.bytes }
    }

    @discardableResult
    func clearDownloadCache() async throws -> Int64 { try await cleanCache(targetBytes: 0) }

    @discardableResult
    func applyCacheLimit() async throws -> Int64 { try await cleanCache(targetBytes: cacheLimitBytes, useCurrentLimit: true) }

    private func enforceCacheLimit() async {
        do { _ = try await cleanCache(targetBytes: cacheLimitBytes, useCurrentLimit: true) }
        catch { self.error = "缓存清理未完成：\(error.localizedDescription)" }
    }

    private func worker(for id: String) -> FileWork {
        if let lane = paperWork[id] { return lane }
        let lane = FileWork(); paperWork[id] = lane
        return lane
    }

    private func cleanCache(targetBytes: Int64, useCurrentLimit: Bool = false) async throws -> Int64 {
        // Count queued requests as well as the executing one, before the first await.
        cleanupRequests += 1
        defer { cleanupRequests -= 1 }
        return try await cleanupWork.withAccess { [self] in
            try await cleanCacheExclusively(targetBytes: targetBytes, useCurrentLimit: useCurrentLimit)
        }
    }

    private func cleanCacheExclusively(targetBytes: Int64, useCurrentLimit: Bool) async throws -> Int64 {
        try Task.checkCancellation()
        let targetBytes = useCurrentLimit ? cacheLimitBytes : targetBytes
        let root = offlineRoot
        let entries = await cacheInfoWork.run {
            LibraryFiles.cacheEntries(root: root).sorted { $0.lastAccess < $1.lastAccess }
        }
        var usage = entries.reduce(Int64(0)) { $0 + $1.info.bytes }, removed: Int64 = 0
        for candidate in entries where usage > targetBytes {
            // Reserve this paper on MainActor before yielding. New readers wait for this
            // exact deletion; unrelated papers use separate actors and can keep opening.
            guard !protectedIDs.contains(candidate.id) else { continue }
            let lane = worker(for: candidate.id), removal = removeCache
            let task = Task {
                try await lane.withAccess {
                    guard LibraryFiles.isInside(candidate.directory, root),
                          let current = LibraryFiles.cacheEntry(candidate.directory),
                          !current.info.isProtected else { return Int64(0) }
                    try await removal(current.directory)
                    return current.info.bytes
                }
            }
            removing[candidate.id] = task
            do {
                let bytes = try await task.value
                removing.removeValue(forKey: candidate.id)
                usage -= bytes; removed += bytes
            } catch {
                removing.removeValue(forKey: candidate.id)
                throw error
            }
        }
        await refreshCacheInfo()
        return removed
    }

    private func refreshCacheInfoAfterOpen(lease: UUID) async -> Bool {
        if cleanupRequests > 0 {
            // Statistics may enumerate other papers. They must not delay this paper's open.
            Task {
                defer { preparationLeases.removeValue(forKey: lease) }
                await refreshCacheInfo()
            }
            return true
        }
        await refreshCacheInfo()
        return false
    }

    func prepareForGeneration(_ paper: PreparedPaper) async throws -> PreparedPaper {
        if let pending = removing[paper.id] {
            _ = await pending.result
            try Task.checkCancellation()
            // A completed deletion invalidates the old local URLs until recached.
            return try await prepare(paper.paper)
        }
        return paper
    }

    func prepare(_ paper: LibraryPaper, onProgress: (@Sendable (Double) async -> Void)? = nil) async throws -> PreparedPaper {
        if paper.pdf == nil && paper.markdowns.isEmpty {
            return PreparedPaper(paper: paper, directory: paper.directory, pdf: nil, markdowns: [])
        }
        let lease = UUID()
        preparationLeases[lease] = paper.id
        var transferredLease = false
        defer { if !transferredLease { preparationLeases.removeValue(forKey: lease) } }
        let root = offlineRoot, lane = worker(for: paper.id)
        let useOffline = !paper.isLocal && scopedURL == nil
        if let pending = removing[paper.id] { _ = await pending.result }
        try Task.checkCancellation()
        if useOffline, var offline = await lane.run({ LibraryFiles.cached(paper.id, root: root) }) {
            offline.paper = paper
            await lane.run { LibraryFiles.touchCache(paper.id, root: root) }
            self.error = "使用本机离线副本；重新授权共享文件夹后才能检查源文件更新。"
            transferredLease = await refreshCacheInfoAfterOpen(lease: lease)
            return offline
        }
        let ownsTask = preparing[paper.id] == nil
        let task = preparing[paper.id] ?? Task {
            try await lane.withAccess { try await LibraryFiles.cache(paper, root: root, onProgress: onProgress) }
        }
        if ownsTask { preparing[paper.id] = task }
        defer { if ownsTask { preparing.removeValue(forKey: paper.id) } }
        do {
            let result = try await task.value
            await lane.run { LibraryFiles.touchCache(paper.id, root: root) }
            if cleanupRequests > 0 {
                // Do not hold paper B's open behind paper A's deletion. Keep this
                // preparation protected until its queued quota check finishes.
                transferredLease = true
                Task {
                    defer { preparationLeases.removeValue(forKey: lease) }
                    await enforceCacheLimit()
                }
            } else { await enforceCacheLimit() }
            let warnings = await lane.run { LibraryFiles.cachedWarnings(paper.id, root: root) }
            if !warnings.isEmpty { self.error = "可继续阅读，部分资源尚未缓存：\n" + warnings.prefix(6).joined(separator: "\n") }
            return result
        } catch {
            if !paper.isLocal { noteAuthorizationError(error) }
            if LibraryFiles.isUnavailable(error), let cached = await lane.run({ LibraryFiles.cached(paper.id, root: root) }) {
                await lane.run { LibraryFiles.touchCache(paper.id, root: root) }
                transferredLease = await refreshCacheInfoAfterOpen(lease: lease)
                self.error = "使用这篇文献上次保存的离线副本；当前无法获取源文件更新。"
                return cached
            }
            throw ReaderError.message("无法准备文献：\(error.localizedDescription)")
        }
    }

    /// UI downloads are cancellable independently of the currently displayed list.
    func download(_ paper: LibraryPaper) async throws -> PreparedPaper {
        if let pending = downloads[paper.id] { return try await pending.value }
        let id = paper.id, token = UUID()
        downloadTokens[id] = token; downloadProgress[id] = 0; downloadErrors[id] = nil
        let task = Task { [weak self] () throws -> PreparedPaper in
            guard let self else { throw CancellationError() }
            return try await self.prepare(paper) { [weak self] value in
                await self?.receiveDownloadProgress(id, token: token, value: value)
            }
        }
        downloads[id] = task
        defer {
            if downloadTokens[id] == token {
                downloads[id] = nil; downloadTokens[id] = nil; downloadProgress[id] = nil
            }
        }
        do {
            let value = try await task.value
            try Task.checkCancellation()
            guard downloadTokens[id] == token else { throw CancellationError() }
            return value
        } catch {
            if downloadTokens[id] == token && !task.isCancelled && !(error is CancellationError) {
                downloadErrors[id] = error.localizedDescription
            }
            throw error
        }
    }
    private func receiveDownloadProgress(_ id: String, token: UUID, value: Double) {
        guard downloadTokens[id] == token else { return }
        downloadProgress[id] = min(1, max(0, value))
    }
    func cancelDownload(_ id: String) {
        downloads[id]?.cancel(); preparing[id]?.cancel()
        downloads[id] = nil; downloadTokens[id] = nil; downloadProgress[id] = nil; downloadErrors[id] = nil
    }
    /// The same protections as automatic quota cleanup, restricted to one paper.
    @discardableResult func removeDownload(_ id: String) async throws -> Int64 {
        guard !protectedIDs.contains(id), papers.first(where: { $0.id == id })?.isLocal != true else {
            throw ReaderError.message("这篇文献正在使用，或是本机原件，不能移除下载。")
        }
        if let pending = removing[id] { return try await pending.value }
        let root = offlineRoot, lane = worker(for: id), removal = removeCache
        let task = Task {
            try await lane.withAccess {
                let directory = LibraryFiles.cacheFolder(id, root: root)
                guard LibraryFiles.isInside(directory, root), let entry = LibraryFiles.cacheEntry(directory) else { return Int64(0) }
                guard !entry.info.isProtected else { throw ReaderError.message("这篇有未同步的稿件或无法回源的文件，已保留。") }
                try await removal(directory); return entry.info.bytes
            }
        }
        removing[id] = task
        do {
            let removed = try await task.value; removing[id] = nil; await refreshCacheInfo(); return removed
        } catch { removing[id] = nil; throw error }
    }
    private func noteAuthorizationError(_ error: Error) {
        let value = error as NSError
        let permission = value.domain == NSCocoaErrorDomain && value.code == CocoaError.fileReadNoPermission.rawValue
            || value.domain == NSPOSIXErrorDomain && [1, 13].contains(value.code)
        if permission {
            authorizationExpired = true
            scopedURL?.stopAccessingSecurityScopedResource(); scopedURL = nil
        } else if let nested = value.userInfo[NSUnderlyingErrorKey] as? Error {
            noteAuthorizationError(nested)
        }
    }
    func auxiliaryDirectory(for paper: LibraryPaper) -> URL {
        let cached = LibraryFiles.cacheFolder(paper.id, root: offlineRoot)
        return (cacheInfo[paper.id]?.bytes ?? 0) > 0 ? cached : paper.directory
    }
    var availablePapers: [LibraryPaper] {
        guard authorizationExpired else { return papers }
        return papers.filter { $0.isLocal || cacheInfo[$0.id]?.pdfAvailableOffline == true || (cacheInfo[$0.id]?.bytes ?? 0) > 0 }
    }

    func importFiles(_ urls: [URL]) async throws {
        await waitForStartup()
        guard !urls.isEmpty else { return }
        guard urls.allSatisfy({ ["pdf", "md", "markdown"].contains($0.pathExtension.lowercased()) }) else { throw ReaderError.message("只能导入 PDF 或 Markdown 文件。") }
        let root = importsRoot
        // Matching PDF/MD basenames are one paper; unrelated selections remain separate papers.
        let groups = Dictionary(grouping: urls) { $0.deletingPathExtension().lastPathComponent.lowercased() }
        do {
            for group in groups.values {
                try await scanWork.withAccess { try await LibraryFiles.importGroup(group, root: root) }
            }
        } catch {
            let imported = await scanWork.run { [importsRoot] in (try? LibraryFiles.scan(importsRoot, local: true)) ?? [] }
            papers = merge(papers + imported)
            await refresh() // Earlier successful groups remain visible if a later import fails.
            throw error
        }
        let imported = await scanWork.run { [importsRoot] in (try? LibraryFiles.scan(importsRoot, local: true)) ?? [] }
        papers = merge(papers + imported)
        await refresh()
    }

    func publish(markdown: URL, for paper: LibraryPaper) async throws -> URL {
        guard !paper.isLocal, let selection = libraryURL, scopedURL != nil else {
            throw ReaderError.message("这篇文献没有已授权的共享源文件夹。请先选择 Paper_Library；本机导入的文献不能直接发布回共享库。")
        }
        let root = try LibraryFiles.papersDirectory(selection)
        guard LibraryFiles.isInside(paper.directory, root), paper.directory.deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL else {
            throw ReaderError.message("这篇文献不属于当前授权的书库。请重新选择它原来的共享文件夹。")
        }
        let output = try await worker(for: paper.id).withAccess { try await LibraryFiles.publish(markdown, paper: paper) }
        if let index = papers.firstIndex(where: { $0.id == paper.id }), !papers[index].markdowns.contains(output) { papers[index].markdowns.append(output) }
        await refresh()
        // A successful local coordinated write is not proof of another device receiving it.
        return output
    }

    private func merge(_ inputs: [LibraryPaper]) -> [LibraryPaper] { Self.merged(inputs) }

    private nonisolated static func merged(_ inputs: [LibraryPaper]) -> [LibraryPaper] {
        var indexed: [String: LibraryPaper] = [:]
        for var paper in inputs {
            if let previous = indexed[paper.id], !paper.metadataAvailable {
                let pdf = paper.pdf ?? previous.pdf, markdowns = paper.markdowns.isEmpty ? previous.markdowns : paper.markdowns
                let directory = paper.directory
                paper = previous; paper.directory = directory; paper.pdf = pdf; paper.markdowns = markdowns
            }
            indexed[paper.id] = paper
        }
        return indexed.values.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
}
