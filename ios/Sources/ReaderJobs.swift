import Foundation
import Combine
import UserNotifications
#if os(iOS) && canImport(BackgroundTasks)
import BackgroundTasks
#endif

enum ReaderJobKind: String, Codable, CaseIterable, Sendable {
    case bilingual, summary, overview, ocr, audio
    var title: String { switch self { case .bilingual: return "阅读稿"; case .summary: return "速读稿"; case .overview: return "概览"; case .ocr: return "识别文字"; case .audio: return "朗读语音" } }
    var action: String { self == .ocr ? title : "生成" + title }
}

#if READER_APP
extension ReaderJobKind {
    /// Show the actual services handling the request. Summary and overview
    /// may be routed independently. Checked OCR includes a proof-reading step.
    private var billingServices: [(String, String)] {
        if self == .audio {
            guard let service = MobileIntelligence.voiceTable else { return [("deepseek", "DeepSeek")] }
            return [(service.provider, service.name)]
        }
        let selected = UserDefaults.standard.dictionary(forKey: "reader.billingServices") as? [String:[String:String]]
        let operations: [String]
        switch self {
        case .summary: operations = ["summary", "overview"]
        case .overview: operations = ["overview"]
        case .bilingual, .ocr: operations = ["translate"]
        case .audio: operations = []
        }
        var result: [(String, String)] = self == .ocr ? [("deepseek", "DeepSeek")] : []
        for operation in operations {
            let id = selected?[operation]?["id"] ?? "deepseek"
            if !result.contains(where: { $0.0 == id }) {
                result.append((id, selected?[operation]?["name"] ?? "DeepSeek"))
            }
        }
        return result
    }
    var usesBasePrices: Bool { billingServices.allSatisfy { $0.0 == "deepseek" } }
    var serviceLabel: String { billingServices.map { $0.1 }.joined(separator: "、") }
    var billingNote: String {
        if self == .ocr { return "未识别的页面会送到 DeepSeek，按页计费。文字校对由 \(billingServices.last?.1 ?? "所选服务") 按用量计费。" }
        if self == .audio { return "\(serviceLabel) 语音按字数计费。" }
        return "\(serviceLabel) 按用量计费。"
    }
}
#endif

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
    var request: () async throws -> Bool
    var isAuthorized: () async -> Bool
    var send: (ReaderJob, Bool, String?) async throws -> Void
}

/// 退到后台后继续做：系统允许时（iOS 26 起的「继续处理」任务，锁屏上有系统的进度条）不暂停，系统收回时才暂停。
@MainActor protocol ReaderJobContinuation: AnyObject {
    /// 只能在前台调用。系统接受后回调 onStart；返回值是没有交上去的原因
    func begin(title: String, subtitle: String, onStart: @escaping @MainActor () -> Void, onExpire: @escaping @MainActor () -> Void) -> String?
    func update(fraction: Double, title: String, subtitle: String)
    func end(success: Bool)
}

#if os(iOS) && canImport(BackgroundTasks)
@MainActor final class SystemJobContinuation: ReaderJobContinuation {
    static let prefix = (Bundle.main.bundleIdentifier ?? "io.github.alpsiyh.paperreader.ios") + ".jobs"
    private var task: BGContinuedProcessingTask?
    private var onStart: (@MainActor () -> Void)?
    private var onExpire: (@MainActor () -> Void)?
    private var shown = ""
    // 系统看不到进度在动就判定卡住、收回（开发者论坛报告约 30 秒；Apple 建议每秒更新几次）。
    // 一次请求要几十秒，所以每秒走一小格；真实进度到了就跳到真实进度，始终只增不减，做完前不到头
    private static let units: Int64 = 1_000_000
    private var target: Int64 = 0
    private var heartbeat: Task<Void, Never>?
    func begin(title: String, subtitle: String, onStart: @escaping @MainActor () -> Void, onExpire: @escaping @MainActor () -> Void) -> String? {
        // 只登记通配名会被系统拒绝（Apple 开发者论坛 thread 799126、797538）：每次申请用一个新名字，先登记它再提交。
        // 同一个名字只能登记一次（第二次系统会直接结束 App），新名字不会重复。
        let identifier = Self.prefix + "." + String(UUID().uuidString.prefix(8))
        let ok = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { [weak self] task in
            MainActor.assumeIsolated { self?.started(task) }
        }
        guard ok else { return "后台续做没有登记成功：" + identifier }
        self.onStart = onStart; self.onExpire = onExpire
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: title, subtitle: subtitle)
        request.strategy = .queue      // 系统一时没空位就排着，轮到时（哪怕已在后台）再开始
        do { try BGTaskScheduler.shared.submit(request); return nil } catch { return "\(error)" }
    }
    private func started(_ bg: BGTask) {
        guard let bg = bg as? BGContinuedProcessingTask else { bg.setTaskCompleted(success: false); return }
        task = bg; shown = bg.title + "\n" + bg.subtitle
        bg.progress.totalUnitCount = Self.units; target = 0
        bg.expirationHandler = { [weak self] in Task { @MainActor in self?.expired(bg) } }
        heartbeat?.cancel()
        heartbeat = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, let task = self.task, task === bg else { return }
                let next = max(task.progress.completedUnitCount + 1, self.target)
                task.progress.completedUnitCount = min(next, Self.units - 1)
            }
        }
        onStart?()
    }
    private func expired(_ bg: BGContinuedProcessingTask) {
        guard task === bg else { return }
        task = nil; heartbeat?.cancel(); bg.setTaskCompleted(success: false); onExpire?()
    }
    func update(fraction: Double, title: String, subtitle: String) {
        guard let task else { return }
        target = max(target, Int64(max(0, min(1, fraction)) * Double(Self.units - 1)))
        task.progress.completedUnitCount = min(max(task.progress.completedUnitCount, target), Self.units - 1)
        if title + "\n" + subtitle != shown { shown = title + "\n" + subtitle; task.updateTitle(title, subtitle: subtitle) }
    }
    func end(success: Bool) {
        heartbeat?.cancel(); heartbeat = nil
        if let task, success { task.progress.completedUnitCount = Self.units }
        task?.setTaskCompleted(success: success); task = nil
    }
}
#endif

@MainActor
final class ReaderJobs: ObservableObject {
    static let shared: ReaderJobs = {
        #if DEBUG && os(iOS)
        if ReaderValidationServices.enabled { return ReaderJobs(client: ReaderValidationServices.client(usageStore: .shared)) }
        #endif
        return ReaderJobs()
    }()
    @Published private(set) var jobs: [ReaderJob] = [] { didSet { syncContinuation() } }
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
    private var notificationTasks: [UUID: (token: UUID, task: Task<Void, Never>)] = [:]
    #if DEBUG
    private let notificationAudit = ReaderJobNotificationAudit.configured()
    private var notificationAuditJobID: UUID?
    #endif
    private var revision = 0
    private var generatorClients: [String: DeepSeekClient] = [:]
    private var generators: [String: ReadingGenerator] = [:]
    // 同时做几篇：lanes＝正在做的那几篇（含刚领到、还没开始请求的），running＝它们各自的工作
    static let parallelJobs = 3
    private var lanes = Set<UUID>()
    private var running: [UUID: Task<URL, Error>] = [:]
    private var foreground = true
    // 后台续做：continuing＝已向系统申请、还没开始；continued＝系统已允许，退到后台也照做
    private let continuation: ReaderJobContinuation?
    private var continuing = false, continued = false
    private var sessionIDs = Set<UUID>()
    private(set) var continuationError: String?
    private var canRun: Bool { foreground || continued }
    private var restoreTask: Task<[ReaderJob], Error>?
    private var restored = false
    private var notificationsAsked = false
    private var notificationDelegate: ReaderJobNotificationDelegate?
    init(url: URL = ReaderPaths.support.appendingPathComponent("jobs.json"), client: DeepSeekClient = DeepSeekClient(),
         notifications: ReaderJobNotifications? = nil, costHistory: ReaderCostHistory = .shared, executor: Executor? = nil,
         continuation: ReaderJobContinuation? = nil) {   // 不给就用系统的（只有 iOS 有）
        store = ReaderJobStore(url: url); self.client = client; self.executor = executor; self.continuation = continuation ?? Self.systemContinuation()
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
        if kind == .audio { guard paper.latestMarkdown != nil else { throw ReaderError.message("这篇还没有阅读稿，先生成阅读稿再生成朗读语音") } }
        let job = ReaderJob(paper: paper.paper, directory: paper.directory, pdf: paper.pdf, markdowns: paper.markdowns, kind: kind, fresh: fresh)
        jobs.append(job)
        do { try await persist() }
        catch { jobs.removeAll { $0.id == job.id }; throw error }
        #if DEBUG
        if notificationAudit?.paperID == job.paperID, notificationAuditJobID == nil { notificationAuditJobID = job.id }
        #endif
        requestNotifications(for: job)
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
        cancelNotification(id)
        jobs[index].state = .queued; jobs[index].error = nil; jobs[index].stage = "等待继续"; jobs[index].fresh = false
        persistThenStart()
    }
    func cancel(_ id: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == id }), [.queued, .running, .paused].contains(jobs[index].state) else { return }
        cancelNotification(id)
        jobs[index].state = .cancelled; jobs[index].stage = "已取消，已完成部分保留"
        running[id]?.cancel()
        persistThenStart()
    }
    func cancelWaiting() {
        for i in jobs.indices where jobs[i].state == .queued || jobs[i].state == .paused {
            cancelNotification(jobs[i].id)
            jobs[i].state = .cancelled; jobs[i].stage = "已取消排队"
        }
        persistThenStart()
    }
    static func systemContinuation() -> ReaderJobContinuation? {
        #if os(iOS) && canImport(BackgroundTasks)
        return SystemJobContinuation()
        #else
        return nil
        #endif
    }
    private var activeJobs: [ReaderJob] { jobs.filter { [.queued, .running, .paused].contains($0.state) } }
    // 在前台开始做事时向系统申请；系统允许后，退到后台也不暂停
    private func requestContinuation() {
        guard let continuation, foreground, !continuing, !continued, let first = activeJobs.first else { return }
        continuing = true
        continuationError = continuation.begin(title: "正在生成" + first.kind.title, subtitle: first.title,
            onStart: { [weak self] in self?.continuationStarted() }, onExpire: { [weak self] in self?.continuationExpired() })
        if continuationError != nil { continuing = false }
        logContinuation("申请：" + (continuationError ?? "已交给系统"))
    }
    // 后台续做的经过记在一个小文件里，真机上出问题时拿得到原因
    private func logContinuation(_ event: String) {
        guard executor == nil else { return }
        let url = ReaderPaths.support.appendingPathComponent("background-continuation.log")
        let line = ISO8601DateFormatter().string(from: Date()) + " " + event + "\n"
        if let handle = try? FileHandle(forWritingTo: url) { handle.seekToEndOfFile(); handle.write(Data(line.utf8)); try? handle.close() }
        else { try? Data(line.utf8).write(to: url) }
    }
    private func continuationStarted() {
        continuing = false; logContinuation("系统开始续做；前台：\(foreground)")
        guard !activeJobs.isEmpty else { continuation?.end(success: true); return }
        continued = true; sessionIDs = Set(activeJobs.map(\.id))
        // 申请还在路上时已经退到后台、刚被暂停的，接着做
        if !foreground { for i in jobs.indices where jobs[i].state == .paused { jobs[i].state = .queued; jobs[i].fresh = false } ; persistThenStart() }
        syncContinuation()
    }
    private func continuationExpired() {
        continued = false; continuing = false; sessionIDs = []; logContinuation("系统收回")
        guard !foreground else { return }
        pauseCurrent("系统收回了后台时间，回到前台自动继续")
        persistThenStart()
    }
    private func pauseCurrent(_ stage: String) {
        for i in jobs.indices where lanes.contains(jobs[i].id) && jobs[i].state == .running {
            jobs[i].state = .paused; jobs[i].stage = stage; running[jobs[i].id]?.cancel()
        }
    }
    // 系统的进度条：这一轮所有篇的合计进度；队列做完就交还
    private func syncContinuation() {
        guard continued else { return }
        let active = activeJobs
        if active.isEmpty { continued = false; sessionIDs = []; continuation?.end(success: true); logContinuation("队列做完，交还"); return }
        sessionIDs.formUnion(active.map(\.id))
        let session = jobs.filter { sessionIDs.contains($0.id) }
        let finished = session.filter { [.done, .failed, .cancelled].contains($0.state) }.count
        let running = session.filter { $0.state == .running }
        let fraction = (Double(finished) + running.reduce(0) { $0 + $1.progress }) / Double(max(1, session.count))
        let now = running.first ?? active[0]
        let left = active.count - 1
        continuation?.update(fraction: fraction, title: "正在生成" + now.kind.title,
                             subtitle: now.title + (left > 0 ? " · 之后还有 \(left) 篇" : ""))
    }
    func setForeground(_ active: Bool) {
        foreground = active
        // Scene transitions can arrive before startup restore finishes. Keep
        // the requested lifecycle state, but never persist an unloaded queue.
        guard restored else { return }
        if !active && continued { logContinuation("退到后台，续做中"); return }
        if !active { logContinuation("退到后台，没有续做，暂停" + (continuing ? "（申请还在排）" : "")) }
        if active && !continued && !activeJobs.isEmpty { requestContinuation() }
        if !active {
            pauseCurrent("已暂停，回到前台自动继续")
        } else {
            for i in jobs.indices where jobs[i].state == .paused { jobs[i].state = .queued; jobs[i].fresh = false }
        }
        persistThenStart()
    }
    // 这一项排进来以后，同一篇的前置工作已经做过一次（做完或失败）：前置做完仍不行就照常报失败，不会绕圈。
    // 还排着或正在做的不算，insertPrerequisite 会让它等在后面
    private func hasPrerequisite(_ kind: ReaderJobKind, for job: ReaderJob) -> Bool {
        jobs.contains { $0.paperID == job.paperID && $0.kind == kind && $0.createdAt >= job.createdAt && [.done, .failed].contains($0.state) }
    }
    private func insertPrerequisite(_ kind: ReaderJobKind, before job: ReaderJob, stage: String) {
        guard let i = jobs.firstIndex(where: { $0.id == job.id }) else { return }
        var waiting = jobs.remove(at: i)
        waiting.state = .queued; waiting.stage = stage; waiting.progress = 0
        // 同一篇已经排着这项（用户先前点过）：不重复排，挪到它后面等
        if let k = jobs.lastIndex(where: { $0.paperID == job.paperID && $0.kind == kind && [.queued, .paused, .running].contains($0.state) }) {
            jobs.insert(waiting, at: k + 1); return
        }
        let first = ReaderJob(paper: job.paper, directory: job.directory, pdf: job.pdf, markdowns: job.markdowns, kind: kind)
        jobs.insert(contentsOf: [first, waiting], at: i)
        requestNotifications(for: first)
    }
    private func persistThenStart() {
        revision += 1
        let snapshot = jobs, ticket = revision
        Task { do { try await store.save(snapshot, revision: ticket); startNext() } catch { self.error = "任务状态没有保存：" + error.localizedDescription } }
    }
    // 领下一篇：同一篇的两项不同时做；朗读语音一次一篇（每篇已同时合成 8 段）
    private func nextIndex() -> Int? {
        let busy = jobs.filter { lanes.contains($0.id) }
        let papers = Set(busy.map(\.paperID)), audioBusy = busy.contains { $0.kind == .audio }
        return jobs.firstIndex { $0.state == .queued && !papers.contains($0.paperID) && !($0.kind == .audio && audioBusy) }
    }
    private func startNext() {
        guard canRun else { return }
        while lanes.count < Self.parallelJobs, let index = nextIndex() {
            requestContinuation()
            let id = jobs[index].id; lanes.insert(id)
            jobs[index].state = .running; jobs[index].stage = "准备中"; jobs[index].error = nil
            Task { await runOne(id); lanes.remove(id); if canRun { startNext() } }
        }
    }
    private func runOne(_ id: UUID) async {
        do {
            guard let job = jobs.first(where: { $0.id == id }) else { return }
            do { try await persist() } catch { self.error = error.localizedDescription; if let i = jobs.firstIndex(where: { $0.id == id }) { jobs[i].state = .failed }; return }
            guard canRun, jobs.first(where: { $0.id == job.id })?.state == .running else { return }
            // 扫描件生成阅读稿：先识别文字（同电脑端，生成阅读稿时遇到扫描件自动识别）
            if job.kind == .bilingual, executor == nil, let pdf = job.pdf, !hasPrerequisite(.ocr, for: job),
               !((try? await ReadingDocument.hasRecognizedInput(pdfURL: pdf)) ?? false),
               await Task.detached(operation: { ReadingDocument.isScanned(pdfURL: pdf) }).value {
                insertPrerequisite(.ocr, before: job, stage: "这篇是扫描件：先识别文字，再生成阅读稿")
                do { try await persist() } catch { self.error = "任务状态没有保存：" + error.localizedDescription }
                return
            }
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
                case .audio:
                    // 由应用在启动时接上（用朗读播放器同一份语音缓存）；单独编译的服务测试里没有它
                    guard let build = Self.audioBuilder else { throw ReaderError.message("朗读语音的生成还没有准备好，请重新打开应用") }
                    return try await build(job.prepared, job.fresh, update)
                }
            }
            running[id] = task
            var notificationOutcome: (success: Bool, reason: String?)?
            do {
                let output = try await task.value
                if let i = jobs.firstIndex(where: { $0.id == job.id }), jobs[i].state != .cancelled {
                    jobs[i].outputURL = output; jobs[i].state = .done; jobs[i].progress = 1
                    jobs[i].stage = job.kind == .ocr ? "文字已识别" : job.kind.title + "已生成"
                    if job.kind == .bilingual {
                        completedOutputs[job.paperID] = output
                        // 排在后面、等这份阅读稿的速读稿等：把新稿交给它们
                        for k in jobs.indices where jobs[k].paperID == job.paperID && jobs[k].state == .queued && !jobs[k].markdowns.contains(output) { jobs[k].markdowns.append(output) }
                    }
                }
                if jobs.first(where: { $0.id == job.id })?.state == .done { notificationOutcome = (true, nil) }
            } catch {
                if let i = jobs.firstIndex(where: { $0.id == job.id }) {
                    if jobs[i].state == .cancelled { /* Explicit cancellation is terminal. */ }
                    else if error is ReaderDigestService.ReaderNeedsDraft, job.kind != .bilingual, job.pdf != nil, !hasPrerequisite(.bilingual, for: job) {
                        // 速读稿、概览没有正文可用：先生成阅读稿，做完接着写（扫描件在生成阅读稿前还会先识别文字）
                        insertPrerequisite(.bilingual, before: job, stage: "还没有阅读稿：先生成阅读稿，之后接着写")
                    }
                    else if jobs[i].state == .paused || !canRun { jobs[i].state = .paused }
                    else {
                        // A foreground transition can arrive while cancellation is finishing.
                        if error is CancellationError || (error as? URLError)?.code == .cancelled { jobs[i].state = .queued }
                        else { jobs[i].state = .failed; jobs[i].error = error.localizedDescription; jobs[i].stage = "生成未完成" }
                    }
                    if let i = jobs.firstIndex(where: { $0.id == job.id }) {   // 前面可能刚插进前置工作，位置要重找
                        jobs[i].fresh = false
                        if jobs[i].state == .failed { notificationOutcome = (false, error.localizedDescription) }
                    }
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
            running[id] = nil
            do { try await persist() } catch { self.error = "任务状态没有保存：" + error.localizedDescription; return }
            if let outcome = notificationOutcome,
               let finished = jobs.first(where: { $0.id == job.id }),
               finished.state == (outcome.success ? .done : .failed) {
                scheduleNotification(finished, success: outcome.success, reason: outcome.reason)
            }
        }
    }
    private func configureNotificationRouting() {
        guard notifications == nil, executor == nil, Bundle.main.bundleIdentifier != nil, notificationDelegate == nil else { return }
        let router = ReaderJobNotificationDelegate(
            open: { [weak self] id, requestID in
                guard let self else { return }
                #if DEBUG
                self.auditNotification(paperID: id, requestID: requestID, event: "route-requested")
                #endif
                self.requestedPaperID = id
            },
            presentation: { [weak self] id, requestID in
                guard let self else { return [] }
                let options = self.notificationPresentationOptions(for: id)
                #if DEBUG
                self.auditNotification(paperID: id, requestID: requestID, event: "will-present", options: options.rawValue)
                #endif
                return options
            })
        notificationDelegate = router; UNUserNotificationCenter.current().delegate = router
    }
    private func requestNotifications(for job: ReaderJob) {
        guard !notificationsAsked else { return }
        notificationsAsked = true
        #if DEBUG
        auditNotification(paperID: job.paperID, requestID: job.id.uuidString, event: "authorization-requested")
        #endif
        notificationRequest = Task { @MainActor in
            defer { notificationRequest = nil }
            do {
                let granted: Bool
                if let notifications { granted = try await notifications.request() }
                else if executor == nil, Bundle.main.bundleIdentifier != nil {
                    configureNotificationRouting()
                    granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
                } else { return }
                #if DEBUG
                auditNotification(paperID: job.paperID, requestID: job.id.uuidString, event: "authorization-returned", granted: granted)
                #else
                _ = granted
                #endif
            } catch {
                #if DEBUG
                auditNotification(paperID: job.paperID, requestID: job.id.uuidString, event: "authorization-error", failure: error as NSError)
                #endif
                if !Self.isNotificationDenial(error) {
                    self.error = "通知未启用，生成会继续：" + error.localizedDescription
                }
            }
        }
    }
    // A permission prompt must never hold up durable completion or the next job.
    // Each completed attempt owns one cancellable notification, independent of run().
    private func scheduleNotification(_ job: ReaderJob, success: Bool, reason: String?) {
        cancelNotification(job.id)
        let authorization = notificationRequest
        let token = UUID()
        #if DEBUG
        auditNotification(paperID: job.paperID, requestID: job.id.uuidString, event: "completion-persisted")
        #endif
        let task = Task { @MainActor [weak self] in
            await authorization?.value
            guard !Task.isCancelled, let self else { return }
            defer {
                if self.notificationTasks[job.id]?.token == token {
                    self.notificationTasks.removeValue(forKey: job.id)
                }
            }
            guard await self.notificationsAuthorized(), !Task.isCancelled,
                  self.jobs.first(where: { $0.id == job.id })?.state == (success ? .done : .failed),
                  self.visiblePaperID != job.paperID else { return }
            #if DEBUG
            self.auditNotification(paperID: job.paperID, requestID: job.id.uuidString, event: "submit-start")
            #endif
            do {
                if let notifications = self.notifications {
                    try await notifications.send(job, success, reason)
                } else {
                    let content = UNMutableNotificationContent()
                    content.title = success ? (job.kind == .ocr ? "文字已识别：" : job.kind.title + "已生成：") + job.title : job.kind.title + "没有生成：" + job.title
                    content.body = reason ?? ""; content.userInfo = ["paperID": job.paperID]
                    try await UNUserNotificationCenter.current().add(
                        UNNotificationRequest(identifier: job.id.uuidString, content: content, trigger: nil))
                }
                #if DEBUG
                self.auditNotification(paperID: job.paperID, requestID: job.id.uuidString, event: "submit-returned", pollDelivered: true)
                #endif
            } catch {
                #if DEBUG
                self.auditNotification(paperID: job.paperID, requestID: job.id.uuidString, event: "submit-error", failure: error as NSError)
                #endif
                // Settings may change between checking permission and submission.
                guard !Task.isCancelled, !Self.isNotificationDenial(error),
                      await self.notificationsAuthorized() else { return }
                self.error = "通知没有发送：" + error.localizedDescription
            }
        }
        notificationTasks[job.id] = (token, task)
    }
    private func cancelNotification(_ id: UUID) {
        notificationTasks.removeValue(forKey: id)?.task.cancel()
    }
    private func notificationsAuthorized() async -> Bool {
        if let notifications { return await notifications.isAuthorized() }
        guard executor == nil, Bundle.main.bundleIdentifier != nil else { return false }
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        if status == .authorized || status == .provisional { return true }
        #if os(iOS)
        if status == .ephemeral { return true }
        #endif
        return false
    }
    private static func isNotificationDenial(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == UNErrorDomain && error.code == UNError.Code.notificationsNotAllowed.rawValue
    }
    func notificationPresentationOptions(for paperID: String?) -> UNNotificationPresentationOptions {
        guard let paperID, !paperID.isEmpty, visiblePaperID != paperID else { return [] }
        return [.banner, .list]
    }
    #if DEBUG
    private func auditNotification(paperID: String?, requestID: String?, event: String, granted: Bool? = nil,
                                   options: UInt? = nil, failure: NSError? = nil, pollDelivered: Bool = false) {
        guard let writer = notificationAudit, let paperID, paperID == writer.paperID,
              let requestID, let observedID = UUID(uuidString: requestID),
              let notificationAuditJobID, observedID == notificationAuditJobID else { return }
        // These are invocation-time values. System queries below have independent
        // timestamps; they must not be reported as a simultaneous state snapshot.
        let call = ReaderJobNotificationAudit.Call(event: event, callEpoch: Date().timeIntervalSince1970,
            jobID: requestID, paperID: paperID, foregroundAtCall: foreground,
            visibleTargetAtCall: visiblePaperID == paperID, granted: granted, options: options,
            errorDomain: failure?.domain, errorCode: failure?.code)
        Task {
            // This diagnostic Task is not awaited by generation or notification
            // submission. Record entry before either public system query.
            await writer.recordStage(.init(phase: .call, paperID: paperID, call: call))
            let center = UNUserNotificationCenter.current()
            for sample in 0..<(pollDelivered ? 20 : 1) {
                if sample > 0 { try? await Task.sleep(for: .milliseconds(250)) }
                let settings = await center.notificationSettings()
                let settingsEpoch = Date().timeIntervalSince1970
                await writer.recordStage(.init(phase: .settingsReturned, paperID: paperID,
                    observedEpoch: settingsEpoch, call: call, sample: sample,
                    authorizationStatus: settings.authorizationStatus.rawValue,
                    notificationCenterSetting: settings.notificationCenterSetting.rawValue,
                    alertSetting: settings.alertSetting.rawValue))
                let delivered = await center.deliveredNotifications().filter {
                    $0.request.identifier == requestID && $0.request.content.userInfo["paperID"] as? String == paperID
                }.map { $0.request.identifier }
                let deliveredEpoch = Date().timeIntervalSince1970
                await writer.recordStage(.init(phase: .deliveredReturned, paperID: paperID,
                    observedEpoch: deliveredEpoch, call: call, sample: sample,
                    deliveredRequestIDs: delivered))
                let value = ReaderJobNotificationAudit.Observation(call: call, sample: sample,
                    authorizationStatus: settings.authorizationStatus.rawValue,
                    notificationCenterSetting: settings.notificationCenterSetting.rawValue,
                    alertSetting: settings.alertSetting.rawValue, settingsObservedEpoch: settingsEpoch,
                    deliveredRequestIDs: delivered, deliveredObservedEpoch: deliveredEpoch)
                do { try await writer.append(value) }
                catch { NSLog("Reader notification audit write failed: %@", error.localizedDescription) }
                if !delivered.isEmpty { break }
            }
        }
    }
    #endif
    /// 整篇生成朗读语音：(文献, 是否重新生成, 进度) → 用的阅读稿。由应用启动时设置
    static var audioBuilder: ((PreparedPaper, Bool, @escaping ReaderDigestService.Progress) async throws -> URL)?
    nonisolated static func confirmation(kind: ReaderJobKind, fresh: Bool) -> String {
        #if READER_APP
        let backup = fresh && kind != .ocr && kind != .audio ? "旧稿保留。" : ""
        let detail: String
        switch kind {
        case .audio: detail = fresh ? "整篇重新合成，成功后替换旧语音。" : "只合成缺少的语音，已有的段落直接复用。"
        case .bilingual: detail = "预计需要几分钟。扫描件另需按页识别。"
        case .summary: detail = "预计需要一两分钟。"
        case .overview: detail = "预计需要半分钟。"
        case .ocr: detail = ""
        }
        return detail + backup + kind.billingNote
        #else
        let time: String
        switch kind {
        case .bilingual: time = "约几分钟。"; case .summary: time = "约一两分钟。"; case .overview: time = "约半分钟。"
        case .ocr: time = "每页约 5 秒。PDF 上传到 DeepSeek，"
        case .audio:
            if fresh { return "按这篇现在的朗读设置（朗读语言、音色、朗读规则）整篇重新合成，已有的语音会被新合成的替换，整篇按字数重新计费。DeepSeek 语音按字数计费。" }
            return "按这篇现在的朗读设置（朗读语言、音色、朗读规则）合成整篇语音，存在本机，之后播放不再等待。已经合成过的段落不再付费；改了音色或朗读设置后要重新生成。DeepSeek 语音按字数计费。"
        }
        return time + (fresh && kind != .ocr ? "旧稿留备份。" : "") + "DeepSeek 按用量计费。"
        #endif
    }
}

private final class ReaderJobNotificationDelegate: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    let open: @MainActor (String, String) -> Void
    let presentation: @MainActor (String?, String) -> UNNotificationPresentationOptions
    init(open: @escaping @MainActor (String, String) -> Void,
         presentation: @escaping @MainActor (String?, String) -> UNNotificationPresentationOptions) {
        self.open = open; self.presentation = presentation
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        await presentation(notification.request.content.userInfo["paperID"] as? String, notification.request.identifier)
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        if let id = response.notification.request.content.userInfo["paperID"] as? String { await open(id, response.notification.request.identifier) }
    }
}

#if DEBUG
// No writer is constructed or accessed without the explicit single-paper flag.
actor ReaderJobNotificationAudit {
    struct Call: Codable, Sendable {
        let event: String
        let callEpoch: Double
        let jobID: String
        let paperID: String
        let foregroundAtCall: Bool
        let visibleTargetAtCall: Bool
        let granted: Bool?
        let options: UInt?
        let errorDomain: String?
        let errorCode: Int?
    }
    struct Observation: Encodable, Sendable {
        let call: Call
        let sample: Int
        let source = "UNUserNotificationCenter.notificationSettings+getDeliveredNotifications"
        let authorizationStatus: Int
        let notificationCenterSetting: Int
        let alertSetting: Int
        let settingsObservedEpoch: Double
        let deliveredRequestIDs: [String]
        let deliveredObservedEpoch: Double
    }
    enum Phase: String, Codable, Sendable {
        case configured, call
        case settingsReturned = "settings-returned"
        case deliveredReturned = "delivered-returned"
    }
    struct Stage: Encodable, Sendable {
        let schema = 1
        let source = "ReaderJobNotificationAudit.stage-observer"
        let phase: Phase
        let paperID: String
        var processID: Int32 = ProcessInfo.processInfo.processIdentifier
        let flagCount = 1
        var observedEpoch: Double = Date().timeIntervalSince1970
        var call: Call? = nil
        var sample: Int? = nil
        var authorizationStatus: Int? = nil
        var notificationCenterSetting: Int? = nil
        var alertSetting: Int? = nil
        var deliveredRequestIDs: [String]? = nil
    }
    let paperID: String
    let url: URL
    let stagesURL: URL
    private var jobID: String?
    private init(paperID: String, url: URL) {
        self.paperID = paperID; self.url = url
        self.stagesURL = url.deletingPathExtension().appendingPathExtension("stages.jsonl")
    }
    static func configured(arguments: [String] = ProcessInfo.processInfo.arguments, root: URL = ReaderPaths.support) -> ReaderJobNotificationAudit? {
        let indices = arguments.indices.filter { arguments[$0] == "--notification-audit-paper" }
        guard indices.count == 1, let index = indices.first, arguments.indices.contains(index + 1) else { return nil }
        let id = arguments[index + 1]
        guard !id.isEmpty, !id.hasPrefix("--") else { return nil }
        let writer = ReaderJobNotificationAudit(paperID: id,
            url: root.appendingPathComponent("Validation/notification-" + ReaderDigest.sha256(id) + ".jsonl"))
        let configured = Stage(phase: .configured, paperID: id)
        Task { await writer.recordStage(configured) }
        return writer
    }
    func recordStage(_ stage: Stage) {
        do { try appendStage(stage) }
        catch { NSLog("Reader notification stage write failed: %@", error.localizedDescription) }
    }
    func appendStage(_ stage: Stage) throws {
        guard stage.paperID == paperID else { return }
        if stage.phase == .configured {
            // Runtime flag proof has no job yet and never binds a job identity.
            guard stage.call == nil, stage.sample == nil, stage.authorizationStatus == nil,
                  stage.notificationCenterSetting == nil, stage.alertSetting == nil,
                  stage.deliveredRequestIDs == nil else { return }
        } else {
            guard let call = stage.call, call.paperID == paperID, UUID(uuidString: call.jobID) != nil,
                  stage.deliveredRequestIDs?.allSatisfy({ $0 == call.jobID }) != false else { return }
            if let jobID, jobID != call.jobID { return }
            switch stage.phase {
            case .call:
                guard stage.sample == nil, stage.authorizationStatus == nil,
                      stage.notificationCenterSetting == nil, stage.alertSetting == nil,
                      stage.deliveredRequestIDs == nil else { return }
            case .settingsReturned:
                guard stage.sample != nil, stage.authorizationStatus != nil,
                      stage.notificationCenterSetting != nil, stage.alertSetting != nil,
                      stage.deliveredRequestIDs == nil else { return }
            case .deliveredReturned:
                guard stage.sample != nil, stage.deliveredRequestIDs != nil,
                      stage.authorizationStatus == nil, stage.notificationCenterSetting == nil,
                      stage.alertSetting == nil else { return }
            case .configured: return
            }
            jobID = call.jobID
        }
        try ReaderPaths.create(stagesURL.deletingLastPathComponent())
        var data = FileManager.default.fileExists(atPath: stagesURL.path) ? try Data(contentsOf: stagesURL) : Data()
        data.append(try JSONEncoder().encode(stage)); data.append(0x0a)
        try data.write(to: stagesURL, options: .atomic)
    }
    func append(_ observation: Observation) throws {
        guard observation.call.paperID == paperID,
              observation.deliveredRequestIDs.allSatisfy({ $0 == observation.call.jobID }) else { return }
        if let jobID, jobID != observation.call.jobID { return }
        jobID = observation.call.jobID
        try ReaderPaths.create(url.deletingLastPathComponent())
        var data = FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : Data()
        data.append(try JSONEncoder().encode(observation)); data.append(0x0a)
        try data.write(to: url, options: .atomic)
    }
}
#endif
