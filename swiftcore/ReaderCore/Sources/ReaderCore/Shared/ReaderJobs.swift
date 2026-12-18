import Foundation
import Combine
import UserNotifications

enum ReaderJobKind: String, Codable, CaseIterable, Sendable {
    case bilingual, summary, overview, ocr
    var title: String { switch self { case .bilingual: return "阅读稿"; case .summary: return "速读稿"; case .overview: return "概览"; case .ocr: return "识别文字" } }
    var action: String { self == .ocr ? title : "生成" + title }
}
enum ReaderJobState: String, Codable, Sendable { case queued, running, paused, failed, done, cancelled }
struct ReaderJob: Codable, Identifiable {
    var id = UUID()
    var paper: LibraryPaper
    var directory: URL
    var pdf: URL?
    var markdowns: [URL]
    var kind: ReaderJobKind
    var state = ReaderJobState.queued
    var progress: Double = 0
    var stage = "排队中"
    var error: String? = nil
    var outputURL: URL? = nil
    var fresh = false
    var createdAt = Date()
    var usage: ReaderTokenUsage? = nil
    var measuredSize: Int? = nil
    var paperID: String { paper.id }
    var title: String { paper.title }
    var prepared: PreparedPaper { PreparedPaper(paper: paper, directory: directory, pdf: pdf, markdowns: markdowns) }

    // iOS may move the data container during an in-place installation. A prepared
    // offline package identifies our old container; external source URLs do not.
    func relocated(to container: URL) -> ReaderJob {
        let parts = directory.standardizedFileURL.pathComponents
        guard directory.isFileURL,
              Array(parts.suffix(5)) == ["Library", "Application Support", "PaperReader", "Offline", paperID] else { return self }
        let oldRoot = Array(parts.dropLast(5))
        guard oldRoot.count >= 4, Array(oldRoot.suffix(4).prefix(3)) == ["Containers", "Data", "Application"],
              UUID(uuidString: oldRoot.last!) != nil else { return self }
        func move(_ url: URL) -> URL {
            guard url.isFileURL else { return url }
            let path = url.standardizedFileURL.pathComponents
            guard path.starts(with: oldRoot), path.count > oldRoot.count,
                  ["Library", "Documents"].contains(path[oldRoot.count]) else { return url }
            return path.dropFirst(oldRoot.count).reduce(container.standardizedFileURL) { $0.appendingPathComponent($1) }
        }
        var copy = self
        copy.directory = move(directory)
        copy.pdf = pdf.map(move)
        copy.markdowns = markdowns.map(move)
        copy.outputURL = outputURL.map(move)
        copy.paper.directory = move(paper.directory)
        copy.paper.pdf = paper.pdf.map(move)
        copy.paper.markdowns = paper.markdowns.map(move)
        return copy
    }
}

actor ReaderJobStore {
    let url: URL
    let container: URL?
    private var savedRevision = -1
    static var currentContainer: URL? {
        #if os(iOS)
        return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        #else
        return nil
        #endif
    }
    init(url: URL, container: URL? = ReaderJobStore.currentContainer) { self.url = url; self.container = container }
    func load() throws -> [ReaderJob] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let jobs = try JSONDecoder().decode([ReaderJob].self, from: Data(contentsOf: url))
        return container.map { root in jobs.map { $0.relocated(to: root) } } ?? jobs
    }
    func save(_ jobs: [ReaderJob], revision: Int) throws {
        guard revision >= savedRevision else { return }
        try ReaderPaths.create(url.deletingLastPathComponent())
        try JSONEncoder().encode(jobs).write(to: url, options: .atomic)
        savedRevision = revision
    }
}

@MainActor
struct ReaderJobNotifications {
    var request: () async throws -> Void
    var send: (ReaderJob, Bool, String?) async throws -> Void
}

@MainActor
final class ReaderJobs: ObservableObject {
    static let shared: ReaderJobs = {
        #if DEBUG && os(iOS) && !SWIFT_PACKAGE
        if ReaderValidationServices.enabled { return ReaderJobs(client: ReaderValidationServices.client(usageStore: .shared)) }
        #endif
        return ReaderJobs()
    }()
    @Published private(set) var jobs: [ReaderJob] = []
    @Published private(set) var completedOutputs: [String: URL] = [:]
    @Published private(set) var error: String?
    @Published var requestedPaperID: String?
    var visiblePaperID: String?
    var activeCount: Int { jobs.filter { $0.state == .running }.count }
    var waitingCount: Int { jobs.filter { $0.state == .queued || $0.state == .paused }.count }
    typealias Executor = @MainActor (ReaderJob, @escaping ReaderDigestService.Progress) async throws -> URL
    private let store: ReaderJobStore
    private let client: DeepSeekClient
    private let executor: Executor?
    let costHistory: ReaderCostHistory
    private let notifications: ReaderJobNotifications?
    private var notificationRequest: Task<Void, Never>?
    private var revision = 0
    private var generatorClients: [String: DeepSeekClient] = [:]
    private var generators: [String: ReadingGenerator] = [:]
    private var runner: Task<Void, Never>?
    private var current: Task<URL, Error>?
    private var currentID: UUID?
    private var foreground = true
    private var restoreTask: Task<[ReaderJob], Error>?
    private var restored = false
    private var notificationsAsked = false
    private var notificationDelegate: ReaderJobNotificationDelegate?
    init(url: URL = ReaderPaths.support.appendingPathComponent("jobs.json"), client: DeepSeekClient = DeepSeekClient(),
         notifications: ReaderJobNotifications? = nil, costHistory: ReaderCostHistory = .shared, executor: Executor? = nil) {
        store = ReaderJobStore(url: url); self.client = client; self.executor = executor
        self.notifications = notifications; self.costHistory = costHistory
    }
    func generator(for paperID: String) -> ReadingGenerator {
        if let value = generators[paperID] { return value }
        let scoped = client.fork(); generatorClients[paperID] = scoped
        let value = ReadingGenerator(client: scoped); generators[paperID] = value; return value
    }
    func restore() async throws {
        guard !restored else { return }
        let task = restoreTask ?? Task { try await store.load() }
        restoreTask = task
        let saved = try await task.value
        guard !restored else { return }
        restoreTask = nil
        jobs = saved.map { value in
            var copy = value
            if copy.state == .running || copy.state == .paused { copy.state = .queued; copy.stage = "等待继续"; copy.fresh = false }
            return copy
        }
        for job in jobs where job.state == .done && job.kind == .bilingual { if let url = job.outputURL { completedOutputs[job.paperID] = url } }
        restored = true; configureNotificationRouting(); startNext()
    }
    @discardableResult func enqueue(paper: PreparedPaper, kind: ReaderJobKind, fresh: Bool = false) async throws -> UUID {
        try await restore()
        if let existing = jobs.first(where: { $0.paperID == paper.id && $0.kind == kind && [.running, .queued, .paused].contains($0.state) }) { return existing.id }
        if kind == .bilingual || kind == .ocr { guard paper.pdf != nil else { throw ReaderError.message("没有 PDF") } }
        let job = ReaderJob(paper: paper.paper, directory: paper.directory, pdf: paper.pdf, markdowns: paper.markdowns, kind: kind, fresh: fresh)
        jobs.append(job)
        do { try await persist() }
        catch { jobs.removeAll { $0.id == job.id }; throw error }
        requestNotifications()
        startNext(); return job.id
    }
    private func persist() async throws {
        revision += 1
        let snapshot = jobs, ticket = revision
        try await store.save(snapshot, revision: ticket)
    }
    func flush() async throws { try await persist() }
    func retry(_ id: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == id }), [.failed, .paused, .cancelled].contains(jobs[index].state) else { return }
        jobs[index].state = .queued; jobs[index].error = nil; jobs[index].stage = "等待继续"; jobs[index].fresh = false
        persistThenStart()
    }
    func cancel(_ id: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == id }), [.queued, .running, .paused].contains(jobs[index].state) else { return }
        jobs[index].state = .cancelled; jobs[index].stage = "已取消，已完成部分保留"
        if currentID == id { current?.cancel() }
        persistThenStart()
    }
    func cancelWaiting() {
        for i in jobs.indices where jobs[i].state == .queued || jobs[i].state == .paused { jobs[i].state = .cancelled; jobs[i].stage = "已取消排队" }
        persistThenStart()
    }
    func setForeground(_ active: Bool) {
        foreground = active
        // Scene transitions can arrive before startup restore finishes. Keep
        // the requested lifecycle state, but never persist an unloaded queue.
        guard restored else { return }
        if !active {
            if let id = currentID, let i = jobs.firstIndex(where: { $0.id == id }), jobs[i].state == .running {
                jobs[i].state = .paused; jobs[i].stage = "已暂停，回到前台自动继续"; current?.cancel()
            }
        } else {
            for i in jobs.indices where jobs[i].state == .paused { jobs[i].state = .queued; jobs[i].fresh = false }
        }
        persistThenStart()
    }
    private func persistThenStart() {
        revision += 1
        let snapshot = jobs, ticket = revision
        Task { do { try await store.save(snapshot, revision: ticket); startNext() } catch { self.error = "任务状态没有保存：" + error.localizedDescription } }
    }
    private func startNext() {
        guard runner == nil, foreground, jobs.contains(where: { $0.state == .queued }) else { return }
        runner = Task { await run(); runner = nil; if foreground { startNext() } }
    }
    private func run() async {
        while foreground, let index = jobs.firstIndex(where: { $0.state == .queued }) {
            let job = jobs[index]; currentID = job.id
            jobs[index].state = .running; jobs[index].stage = "准备中"; jobs[index].error = nil
            do { try await persist() } catch { self.error = error.localizedDescription; jobs[index].state = .failed; return }
            guard foreground, jobs.first(where: { $0.id == job.id })?.state == .running else { currentID = nil; continue }
            let jobClient: DeepSeekClient
            if job.kind == .bilingual { _ = generator(for: job.paperID); jobClient = generatorClients[job.paperID]! }
            else { jobClient = client.fork() }
            let usageBefore = await jobClient.meter.snapshot()
            let task = Task<URL, Error> { [self] in
                let update: ReaderDigestService.Progress = { [self] value, stage in
                    await MainActor.run {
                        guard let i = self.jobs.firstIndex(where: { $0.id == job.id && $0.state == .running }) else { return }
                        self.jobs[i].progress = value; self.jobs[i].stage = stage
                    }
                }
                if let executor { return try await executor(job, update) }
                do {
                    let size = try await measurement(job.prepared, kind: job.kind)
                    if let i = jobs.firstIndex(where: { $0.id == job.id }) { jobs[i].measuredSize = size }
                } catch { self.error = "费用未估算：" + error.localizedDescription }
                try Task.checkCancellation()
                switch job.kind {
                case .bilingual:
                    let generator = generator(for: job.paperID)
                    let subscription = generator.objectWillChange.sink { [weak self, weak generator] in
                        Task { @MainActor in
                            guard let self, let generator, let i = self.jobs.firstIndex(where: { $0.id == job.id && $0.state == .running }) else { return }
                            self.jobs[i].progress = generator.progress; self.jobs[i].stage = generator.phaseTitle
                        }
                    }
                    defer { subscription.cancel() }
                    return try await generator.runQueued(paper: job.prepared, fresh: job.fresh)
                case .summary, .overview:
                    return try await ReaderDigestService(client: jobClient).generate(paper: job.prepared, fresh: job.fresh, overviewOnly: job.kind == .overview, progress: update)
                case .ocr:
                    return try await ReaderOCRService(client: jobClient).recognize(paper: job.prepared, progress: update)
                }
            }
            current = task
            do {
                let output = try await task.value
                if let i = jobs.firstIndex(where: { $0.id == job.id }), jobs[i].state != .cancelled {
                    jobs[i].outputURL = output; jobs[i].state = .done; jobs[i].progress = 1
                    jobs[i].stage = job.kind == .ocr ? "文字已识别" : job.kind.title + "已生成"
                    if job.kind == .bilingual { completedOutputs[job.paperID] = output }
                }
                if jobs.first(where: { $0.id == job.id })?.state == .done { await notify(job, success: true, reason: nil) }
            } catch {
                if let i = jobs.firstIndex(where: { $0.id == job.id }) {
                    if jobs[i].state == .cancelled { /* Explicit cancellation is terminal. */ }
                    else if jobs[i].state == .paused || !foreground { jobs[i].state = .paused }
                    else {
                        // A foreground transition can arrive while cancellation is finishing.
                        if error is CancellationError || (error as? URLError)?.code == .cancelled { jobs[i].state = .queued }
                        else { jobs[i].state = .failed; jobs[i].error = error.localizedDescription; jobs[i].stage = "生成未完成" }
                    }
                    jobs[i].fresh = false
                    if jobs[i].state == .failed { await notify(job, success: false, reason: error.localizedDescription) }
                }
            }
            let used = await jobClient.meter.snapshot() - usageBefore
            if let i = jobs.firstIndex(where: { $0.id == job.id }) {
                var cumulative = jobs[i].usage ?? ReaderTokenUsage()
                cumulative.input += used.input; cumulative.cacheHit += used.cacheHit; cumulative.output += used.output
                jobs[i].usage = cumulative
                if jobs[i].state == .done, let size = jobs[i].measuredSize {
                    do { try await costHistory.add(paperID: job.paperID, kind: job.kind, size: size, usage: cumulative) }
                    catch { self.error = "生成完成，费用历史没有保存：" + error.localizedDescription }
                }
            }
            current = nil; currentID = nil
            do { try await persist() } catch { self.error = "任务状态没有保存：" + error.localizedDescription; return }
        }
    }
    private func configureNotificationRouting() {
        guard notifications == nil, executor == nil, Bundle.main.bundleIdentifier != nil, notificationDelegate == nil else { return }
        let router = ReaderJobNotificationDelegate { [weak self] id in self?.requestedPaperID = id }
        notificationDelegate = router; UNUserNotificationCenter.current().delegate = router
    }
    private func requestNotifications() {
        guard !notificationsAsked else { return }
        notificationsAsked = true
        notificationRequest = Task { @MainActor in
            defer { notificationRequest = nil }
            do {
                if let notifications { try await notifications.request() }
                else if executor == nil, Bundle.main.bundleIdentifier != nil {
                    configureNotificationRouting()
                    _ = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
                }
            } catch { self.error = "通知未启用，生成会继续：" + error.localizedDescription }
        }
    }
    private func notify(_ job: ReaderJob, success: Bool, reason: String?) async {
        guard visiblePaperID != job.paperID else { return }
        if let notifications {
            do { try await notifications.send(job, success, reason) }
            catch { self.error = "通知没有发送：" + error.localizedDescription }
            return
        }
        guard executor == nil, Bundle.main.bundleIdentifier != nil else { return }
        let content = UNMutableNotificationContent()
        content.title = success ? (job.kind == .ocr ? "文字已识别：" : job.kind.title + "已生成：") + job.title : job.kind.title + "没有生成：" + job.title
        content.body = reason ?? ""; content.userInfo = ["paperID": job.paperID]
        do { try await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: job.id.uuidString, content: content, trigger: nil)) }
        catch { self.error = "通知没有发送：" + error.localizedDescription }
    }
    static func confirmation(kind: ReaderJobKind, fresh: Bool) -> String {
        let time: String
        switch kind { case .bilingual: time = "约几分钟。"; case .summary: time = "约一两分钟。"; case .overview: time = "约半分钟。"; case .ocr: time = "每页约 5 秒。PDF 上传到 DeepSeek，" }
        return time + (fresh && kind != .ocr ? "旧稿留备份。" : "") + "DeepSeek 按用量计费。"
    }
}

private final class ReaderJobNotificationDelegate: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    let open: @MainActor (String) -> Void
    init(open: @escaping @MainActor (String) -> Void) { self.open = open }
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        if let id = response.notification.request.content.userInfo["paperID"] as? String { await open(id) }
    }
}
