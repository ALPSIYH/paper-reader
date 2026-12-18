import SwiftUI
import Combine
import ReaderSync

@MainActor final class MobileSyncController: ObservableObject {
    static let shared = MobileSyncController()
    @Published private(set) var working = false
    @Published private(set) var report: MobileSyncReport?
    @Published private(set) var message: String?
    @Published private(set) var connected = false
    @Published private(set) var paused = false
    @Published private(set) var merging = false
    private weak var library: LibraryStore?
    private weak var experience: LibraryExperienceStore?
    private var watches = Set<AnyCancellable>()
    private var timer: Task<Void, Never>?
    private var write: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var retryIndex = 0
    private var queued = false, closing = false, active = true
    private var ticket = UIBackgroundTaskIdentifier.invalid
    private var engine: MobileSyncEngine?
    private struct Choice: Codable {
        var bookmark: Data
        var library: String
        var paused: Bool
        var id: UUID
    }
    private var choice: Choice?
    private var candidateID = MobileIntelligence.offlineID
    @Published private(set) var downloading = false
    private let home = ReaderPaths.support.appendingPathComponent("MacSync", isDirectory: true)
    private var file: URL { home.appendingPathComponent("connection.json") }
    private var libraryID: String? {
        guard let library, !library.authorizationExpired, let url = library.libraryURL else { return nil }
        let root = url.lastPathComponent == "papers" ? url : url.appendingPathComponent("papers")
        return ReaderDigest.sha256(root.standardizedFileURL.path)
    }
    private var libraryError: ReaderError { .message("请在「文件与数据」选择和 Mac 相同的 Paper Library，等书目载入后重试。") }
    private func save(_ c: Choice) throws {
        try JSONEncoder().encode(c).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        choice = c
        connected = true
        paused = c.paused
    }
    func start(library: LibraryStore, experience: LibraryExperienceStore) {
        guard self.library == nil else { return }
        self.library = library
        self.experience = experience
        if FileManager.default.fileExists(atPath: file.path) {
            do {
                let c = try JSONDecoder().decode(Choice.self, from: Data(contentsOf: file))
                connected = true
                paused = c.paused
                choice = c
                engine = try open(c, create: false)
                report = try engine?.status()
            } catch { recordFailure(error) }
        }
        library.$libraryURL.dropFirst().sink { [weak self] _ in
            MobileMedia.shared.suspend()
            MobileSyncLink.bind(nil, papers: [])
            Task { @MainActor in self?.catalogChanged() }
        }.store(in: &watches)
        library.$papers.dropFirst().debounce(for: .milliseconds(450), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.catalogChanged() }.store(in: &watches)
        catalogChanged()
        clock()
    }
    private func open(_ c: Choice, create: Bool) throws -> MobileSyncEngine {
        let url = home.appendingPathComponent(c.id.uuidString).appendingPathComponent("sync.sqlite")
        guard create || FileManager.default.fileExists(atPath: url.path) else {
            throw ReaderError.message("手机的同步记录缺失。请保留原有文件并从备份恢复。")
        }
        return try MobileSyncEngine(url: url)
    }
    private func catalogChanged() {
        guard let library else { return }
        guard let c = choice else {
            MobileSyncLink.bind(nil, papers: library.papers)
            return
        }
        guard c.library == libraryID else {
            MobileMedia.shared.suspend()
            MobileSyncLink.bind(nil, papers: [])
            recordFailure(libraryError)
            return
        }
        if let engine, (try? engine.seeded) == true {
            MobileSyncLink.bind(engine, papers: library.papers)
        }
        requestRefresh()
    }
    private func clock() {
        timer?.cancel()
        guard active else { return }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                self?.requestRefresh()
            }
        }
    }
    private func resetRetry() {
        retry?.cancel()
        retry = nil
        retryIndex = 0
    }
    // An iCloud directory update and its file contents can arrive separately.
    // Do not hold the main exchange, an authorization scope, or a background
    // ticket open between probes. Fall back to the normal minute timer.
    private func shortRetry(_ needed: Bool) {
        guard needed, connected, !paused, active else { resetRetry(); return }
        let delays = [2,5,12]
        guard retry == nil, retryIndex < delays.count else { return }
        let delay = delays[retryIndex]
        retryIndex += 1
        retry = Task { [weak self] in
            do { try await Task.sleep(for:.seconds(delay)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.retry = nil
            guard self.active, self.connected, !self.paused else { return }
            self.requestRefresh()
        }
    }
    func foreground(_ isActive: Bool) {
        resetRetry()
        active = isActive
        clock()
        guard connected, !paused else { return }
        if !active {
            if ticket == .invalid {
                ticket = UIApplication.shared.beginBackgroundTask(withName: "保存阅读进度") {
                    Task { @MainActor in MobileSyncController.shared.endTicket() }
                }
            }
            closing = true
        }
        requestRefresh()
    }
    private func endTicket() {
        if ticket != .invalid { UIApplication.shared.endBackgroundTask(ticket); ticket = .invalid }
    }
    func recordFailure(_ error: Error) {
        if error is CancellationError { return }
        message = error.localizedDescription
    }
    func conflicts() throws -> [MobileSyncLostItem] {
        try engine?.lostItems() ?? []
    }
    func scheduleLocalWrite() {
        guard connected, !paused, write == nil else { return }
        write = Task {
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            write = nil
            requestRefresh()
        }
    }
    func setPaused(_ value: Bool) {
        guard var c = choice, !working else { return }
        do {
            c.paused = value
            try save(c)
            if !value { requestRefresh(manual: true) }
            else { resetRetry(); MobileMedia.shared.suspend(); message = nil }
        } catch { recordFailure(error) }
    }
    func requestRefresh(manual: Bool = false) {
        guard connected, !paused else { return }
        if manual { resetRetry(); closing = true }
        if working { queued = true; return }
        launch(nil)
    }
    // The reading log is usable before the (potentially lengthy) audio transfer.
    // Include time spent preparing the paper in the existing offline wait budget.
    private var readingLogReady = false
    func waitForProgress(since start: ContinuousClock.Instant = .now) async {
        let deadline = start.advanced(by: .milliseconds(800))
        while working && !readingLogReady && ContinuousClock.now < deadline {
            do { try await Task.sleep(until: min(.now.advanced(by: .milliseconds(25)), deadline), clock: .continuous) }
            catch { return }
        }
    }
    func connect(_ url: URL) {
        guard !working else { return }
        launch(url)
    }
    private func launch(_ selection: URL?) {
        readingLogReady = false
        working = true
        let flush = closing || selection != nil
        closing = false
        Task {
            message = nil
            do {
                try await run(selection, flush: flush)
                if let report { shortRetry(report.macDelivery.retry || report.waiting + report.stale > 0) }
            } catch {
                shortRetry((error as? MobileSyncFolderError) == .downloading)
                recordFailure(error)
            }
            merging = false
            working = false
            if queued {
                queued = false
                requestRefresh()
            }
            if !working { endTicket() }
        }
    }
    private func run(_ selection: URL?, flush: Bool) async throws {
        guard let library, let experience, let identity = libraryID,
              choice == nil || choice?.library == identity,
              library.papers.contains(where: { !$0.isLocal }) else { throw libraryError }
        if choice == nil && FileManager.default.fileExists(atPath: file.path) {
            throw ReaderError.message("同步设置无法读取，已保留原有数据。请从备份恢复。")
        }
        var c = choice ?? Choice(bookmark: Data(), library: identity, paused: false, id: candidateID)
        let e = try engine ?? MobileIntelligence.researchEngine ?? open(c, create: choice == nil)
        let first = try !e.seeded
        if first { await library.waitForStartup() }
        guard identity == libraryID else { throw libraryError }
        if !first {
            MobileSyncLink.bind(e, papers: library.papers)
            #if DEBUG && os(iOS)
            // Same as local changes while offline. Merge only into the already
            // paired library and leave all iCloud cursors and grants untouched.
            if selection == nil, choice != nil, !paused, active {
                try await e.receivePairedResearchIfRequested()
                guard identity == libraryID else { throw libraryError }
            }
            #endif
            try await apply(e, experience)
        }
        var stale = false
        let url: URL
        if let selection { url = selection }
        else {
            do {
                url = try URL(resolvingBookmarkData: c.bookmark, options: [.withoutUI],
                              relativeTo: nil, bookmarkDataIsStale: &stale)
            } catch { throw ReaderError.message("同步文件夹授权已失效，请重新选择原文件夹。") }
        }
        guard url.startAccessingSecurityScopedResource() else {
            throw ReaderError.message("请在「同步」中重新授权原文件夹。")
        }
        defer { url.stopAccessingSecurityScopedResource() }
        let name = UIDevice.current.model
        if selection != nil || first || stale {
            // The picker may return before the iCloud placeholders are hydrated.
            // Keep a short-lived grant open and wait for metadata and the Mac snapshot.
            defer { downloading = false }
            for attempt in 0...6 {
                do {
                    _ = try await e.exchange(folder: url, name: name, readOnly: true)
                    break
                } catch MobileSyncFolderError.downloading where attempt < 6 {
                    downloading = true
                    try await Task.sleep(for: .seconds(min(attempt + 1, 4)))
                } catch {
                    if choice == nil && (error as? MobileSyncFolderError) == .changed { candidateID = UUID() }
                    throw error
                }
            }
            guard identity == libraryID else { throw libraryError }
            c.bookmark = try url.bookmarkData(options: [.minimalBookmark], includingResourceValuesForKeys: nil, relativeTo: nil)
            c.paused = false
            try save(c)
            engine = e
        }
        if first {
            merging = true
            await experience.flush()
            try await Self.backup(home.appendingPathComponent(c.id.uuidString))
            guard identity == libraryID else { throw libraryError }
            MobileSyncLink.bind(e, papers: library.papers)
            try await MobileSyncReading.seed(e, experience: experience)
            try await MobileSyncNotes.seed(e)
            try await MobileSyncUsage.reconcile(e, first: true)
            guard identity == libraryID else { throw libraryError }
            try e.finishSeeding()
            try await apply(e, experience)
            merging = false
        } else {
            try await MobileSyncUsage.reconcile(e, first: false)
        }
        guard identity == libraryID else { throw libraryError }
        let result = try await e.exchange(folder: url, name: name, closing: flush, all: flush || first)
        guard identity == libraryID else { throw libraryError }
        try await apply(e, experience)
        var current = try e.status()
        current.invalid = max(current.invalid, result.invalid)
        current.waiting = result.waiting
        current.stale = result.stale
        report = current
        readingLogReady = true
        if first && !library.isLoading && current.pending > 0 {
            // Refresh the shared index once. No manuscript, PDF or speech job is started.
            Task { await library.refresh() }
        }
        if active && !paused && identity == libraryID {
            await MobileMedia.shared.exchange(folder: url, library: library, engine: e)
        }
        if let delay = current.delayMS, delay > 0, active, write == nil {
            write = Task {
                do { try await Task.sleep(for: .milliseconds(min(60000, max(3000, delay)))) } catch { return }
                write = nil
                requestRefresh()
            }
        }
    }
    static func project(_ e: MobileSyncEngine, _ experience: LibraryExperienceStore) async throws {
        let records = try e.pending().map(\.record)
        if !records.isEmpty { try await MobileSyncNotes.apply(e) }
        try await MobileSyncReading.apply(e, experience: experience)
        try MobileSections.land(e)
        // Aliases and existence are inputs to both projections. Acknowledge only
        // the exact versions we read. Usage is displayed directly from SQLite.
        try e.land(records.filter {
            switch $0.key.c {
            case "note", "pdfnote", "ask", "member": return false
            case "read", "flag", "pos", "heard", "rating": return SyncID.kind($0.key.k) == .coll
            case "doc" where ["sect", "sedit", "mode"].contains($0.key.field): return false
            case "doc": return !["lang", SpeechSettings.voiceField, "info", "arch"].contains($0.key.f)
            case "list": return !["made", "is", "name", "pos"].contains($0.key.f)
            default: return true // Mac-only metadata remains available in the local journal.
            }
        })
    }
    private func apply(_ e: MobileSyncEngine, _ experience: LibraryExperienceStore) async throws {
        try await Self.project(e, experience)
        report = try e.status()
    }
    nonisolated private static func backup(_ folder: URL) async throws {
        let fm = FileManager.default
        let path = folder.appendingPathComponent("BeforeMerge")
        if fm.fileExists(atPath: path.path) { return }
        let tmp = folder.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        for name in ["library-experience.json", "Workspace", "PDFAnnotations"] {
            let source = ReaderPaths.support.appendingPathComponent(name)
            if fm.fileExists(atPath: source.path) {
                try fm.copyItem(at: source, to: tmp.appendingPathComponent(name))
            }
        }
        let prefs = UserDefaults.standard.dictionaryRepresentation().filter {
            $0.key.hasPrefix("position.") || $0.key.hasPrefix("reader.speechLanguage.") || $0.key.hasPrefix("reader.speechSettings.") || $0.key.hasPrefix("reader.heardBlocks.") || $0.key.hasPrefix("reader.speechPosition.")
        }
        try PropertyListSerialization.data(fromPropertyList: prefs, format: .binary, options: 0)
            .write(to: tmp.appendingPathComponent("reading.plist"), options: .atomic)
        try fm.moveItem(at: tmp, to: path)
    }
}
