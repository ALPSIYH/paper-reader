import Foundation
#if canImport(Darwin)
import Darwin
#endif

// 合成的调度（tts_server.py 的 Scheduler、Task、Waiter、PlanItem，SourceMonitor 的云端部分，Housekeeping 里和事件流有关的两件事）。
// 照计划简化过：只有云端这一条通道（现用的那一家语音服务，默认是 DeepSeek）；只有两档——P0＝播放中从播放位置起的 P0_SEGMENTS 段，P1＝从播放位置往后约 AHEAD_SECONDS 秒。
// 「整篇」（prepare == "full"）当成「跟着播放」；没有 P2（清单里排着的各篇）、没有 ROG、没有 Mac 本机的模型、没有闲置结束。
// 声音不是云端家族、或来源不是 cloud 的文档，这里不替它合成（已有的音频照样能播）。
// 照原样保留：synth_on_play（D45：这篇按过播放才合成）、production_paused（暂停时只做 P0）、同一段同时只做一次、失败后的退避、
// 连不上就放回去重试、密钥无效／额度用完／开发模式挡下时这一段算失败、换篇之后旧的那篇停止、合成途中设置改了就不写入照新设置重做。
// 语音服务换了、或现用这一家配方里的 model、声音表、默认声音改了（G3，SpeechProviders.reconcile）：排着的与在做的工作作废（dropPending），接着照新的重新计划。
// 现用这一家的地址、路径、请求与返回的格式改了：工作不作废，在途的请求取消掉、照新的重发（endpointChanged）。只改名称、单价之类的都不动。
// 两种情形都马上取消在途的请求：各条线不用等旧请求回来或超时，新的设置立即生效；被取消的请求不记成连不上。
// 锁：读数据库、朗读稿、索引时先拿 CoreDocs 的锁（docs.sync），再拿这里的 cond；不反过来拿。

// Waiter：明确送来的工作（重做）的等待者
final class SynthWaiter: @unchecked Sendable {
    private let sem = DispatchSemaphore(value: 0)
    private(set) var state: String?, name: String?, error: String?, kind: String?
    var task: SynthTask?
    func set(_ state: String, name: String? = nil, error: String? = nil, kind: String? = nil) {
        self.state = state; self.name = name; self.error = error; self.kind = kind
        sem.signal()
    }
    @discardableResult func wait(_ timeout: Double) -> Bool { sem.wait(timeout: .now() + timeout) == .success }
}

// Task：一个语音片段的合成工作。docs：[(doc_id, 语音片段序号)]（哪几篇需要它，照加入的先后）。origin：plan／redo
final class SynthTask: @unchecked Sendable {
    let key: String, text: String, family: String, voice: String, source: String
    let channel: String, origin: String, seq: Int
    var recipeId: String
    var prio: Int
    var docs: [(id: String, n: Int?)]
    var sentences: [String]?
    var force: Bool
    var waiters: [SynthWaiter] = []
    var state = "queued"
    var started: Double?
    // 这个工作在途的请求（发出之后记下，回来之后清掉），设置改了时用它取消。
    // resend：它的请求是照旧的地址发的（CoreSynth.endpointChanged），结果不算数，放回去重发；重新取齐时清掉。两样都在调度的 cond 底下读写
    var request: URLSessionTask?
    var resend = false
    init(_ res: SpeechResolution, channel: String, prio: Int, origin: String, seq: Int, sentences: [String]?, force: Bool, docs: [(id: String, n: Int?)]) {
        key = res.key; text = res.text; family = res.family; voice = res.voice; source = res.source; recipeId = res.recipeId
        self.channel = channel; self.prio = prio; self.origin = origin; self.seq = seq
        self.sentences = sentences; self.force = force; self.docs = docs
    }
    func addDoc(_ id: String, _ n: Int?) {
        if let i = docs.firstIndex(where: { $0.id == id }) { docs[i].n = n } else { docs.append((id, n)) }
    }
}

struct SynthPlanItem {
    let prio: Int, doc: CoreDB.Row, n: Int, text: String, sentences: [String]?, res: SpeechResolution, channel: String, kind: String
}

public final class CoreSynth: @unchecked Sendable {
    typealias Row = CoreDB.Row
    static let cloudWorkers = 8             // 同时在等语音服务回应的请求数（原 Python 是 2）。429 当网络错误，30 秒后重试
    static let p0Segments = 3               // P0_SEGMENTS
    static let cloudRetryS = 30.0           // CLOUD_RETRY_S
    static let failBackoffS = 60.0, failMax = 3      // FAIL_BACKOFF_S、FAIL_MAX
    static let throughputAlpha = 0.25

    public let app: CoreApp
    let db: CoreDB
    let docs: CoreDocs
    let speech: CoreSpeech
    let bus = SynthBus()
    let engine: SynthEngine

    private static let regLock = NSLock()
    private static var instances: [ObjectIdentifier: CoreSynth] = [:]
    public static func shared(_ app: CoreApp) -> CoreSynth {
        regLock.lock(); defer { regLock.unlock() }
        if let c = instances[ObjectIdentifier(app)] { return c }
        let c = CoreSynth(app)
        instances[ObjectIdentifier(app)] = c
        return c
    }

    // ---------- 状态（都在 cond 底下）----------
    let cond = NSCondition()
    private var explicit: [String: SynthTask] = [:]
    private var inflight: [String: SynthTask] = [:]
    private var failed: [String: (until: Double, attempts: Int, error: String?)] = [:]
    private var seq = 0
    private(set) var gen = 0
    private var stopping = false
    private var running = false
    private var epoch = 0                   // 每次 start 加一：上一轮的线程看到不是自己那一轮就结束
    private var throughputN = 0
    // 云端的状态（SourceMonitor.cloud）
    private var cloud: (error: String?, message: String?, retryAt: Double) = (nil, nil, 0)
    // 例行工作
    private var lastSnapshot: String?, lastSources: String?, lastPrefs: String?
    // 测试时看得到的计数
    private(set) var storedCount = 0
    // 钩子接上了没有；上一次看到的「这篇」（换篇时判断要不要记「停止预先合成」）
    var attached = false
    // 检查用的钩子：工作被领走、还没取齐（配方与语音服务的快照）时调用。应用里是 nil
    var onClaimed: ((SynthTask) -> Void)?
    private var notedBlocked: [String: String] = [:]      // Scheduler._noted_blocked（只在后台那条线程里用）
    var lastCurrent: String?

    private init(_ app: CoreApp) {
        self.app = app
        db = app.db
        docs = CoreDocs.shared(app)
        speech = CoreSpeech.shared(app)
        let env = ProcessInfo.processInfo.environment
        // 替身引擎只在双副本比对时有：TWIN_FAKE_ENGINES（twin.sh 给 Python 的 --fake-engine）里有 cloud，或 READER_FAKE_ENGINES 里有 cloud
        let fakes = Set(((env["TWIN_FAKE_ENGINES"] ?? "") + "," + (env["READER_FAKE_ENGINES"] ?? "")).split(separator: ",").map { String($0) })
        let sp = speech
        engine = SynthEngine(dev: docs.dev, fake: docs.dev && fakes.contains("cloud"),
                             target: { CoreSynth.shared(app).target(SpeechCatalog.service(app)) },
                             normalizeDB: {
            switch sp.cfgGet("normalize_db") { case .int(let i): return Double(i); case .float(let d): return d; case .bool(let b): return b ? 1 : 0; default: return nil }
        })
    }

    // ---------- 起、停 ----------
    // 起工作线程（云端 cloudWorkers 条，现在是 8；Python 的 CHANNEL_WORKERS 是 2）与每秒一次的例行工作。重复调用没有作用
    public func start() {
        cond.lock()
        if running { cond.unlock(); return }
        running = true; stopping = false
        epoch += 1
        let e = epoch
        cond.unlock()
        for k in 0..<CoreSynth.cloudWorkers {
            let t = Thread { [self] in worker(e) }
            t.name = "synth-cloud-\(k)"; t.stackSize = 4 << 20
            t.start()
        }
        let h = Thread { [self] in housekeeping(e) }
        h.name = "synth-housekeeping"
        h.start()
    }
    // 停：正在合成的那一段做完就不再取新的；还没开始的明确工作全部取消（Scheduler.fail_all）
    public func stop(reason: String = "已停止") {
        cond.lock()
        stopping = true; running = false
        // 允许已经在合成的片段完成，但等待者只收到一次取消，迟到的完成不能改写它的状态。
        let tasks = Array(explicit.values) + Array(inflight.values)
        let waiters = tasks.flatMap { $0.waiters }
        for t in tasks { t.waiters.removeAll() }
        explicit.removeAll()
        gen += 1
        cond.broadcast()
        cond.unlock()
        for w in waiters { w.set("cancelled", error: reason, kind: "cancelled") }
    }
    // Scheduler.poke：状态变了，叫醒等工作的线程重新计划
    func poke(_ reason: String = "state") {
        cond.lock(); gen += 1; cond.broadcast(); cond.unlock()
    }
    private func waitGen(_ g: Int, _ timeout: Double) {
        cond.lock()
        if gen == g && !stopping { _ = cond.wait(until: Date().addingTimeInterval(timeout)) }
        cond.unlock()
    }
    // 现在有没有工作在做或在排（测试、退出前询问用）
    public var busy: Bool { cond.lock(); defer { cond.unlock() }; return !inflight.isEmpty || !explicit.isEmpty }

    // ---------- 偏好、播放状态 ----------
    func paused() -> Bool { ((try? docs.prefStored("production_paused"))??.truthy) ?? false }
    private func synthOnPlay() -> Bool { (try? docs.synthOnPlay()) ?? true }
    // CoreDocs 里的 playheads、started 没有对外的读法：照 DocsPy 读请求头的做法，用 Mirror 只读地取（要在 docs.sync 里）
    private func playState(_ doc: String) -> (started: Bool, client: String?, playing: Bool) {
        var started = false, client: String?, playing = false
        for c in Mirror(reflecting: docs).children {
            if c.label == "started", let s = c.value as? Set<String> { started = s.contains(doc) }
            else if c.label == "playheads", let p = c.value as? [String: (b: Int, at: Double, client: String, playing: Bool)], let ph = p[doc] { client = ph.client; playing = ph.playing }
        }
        return (started, client, playing)
    }
    // Scheduler.p0_active：事件流承认的那个 client 开着这篇、送过它的播放位置
    func p0Active(_ doc: String) -> Bool {
        guard let c = playState(doc).client, !c.isEmpty, let a = bus.activeId else { return false }
        return c == a
    }

    // ---------- 云端的状态（SourceMonitor）----------
    // 一家语音服务此刻的快照（地址、规格、密钥），只在这里拼：三样都按这一家绑定，不会把一家的密钥发到另一家的主机。
    // 「现用的一家」的快照是 engine.target()（它接到这里），调度、整篇生成、测试连接都问那一个。
    // 密钥的读法：内建的 DeepSeek 照原来直接问系统的钥匙圈（SynthEngine.keychainKey、NotesAskInfo.configured），其余各家读登记处的钥匙圈；
    // 两种读法并存只在这一处。两个闭包到用的时候才读
    func target(_ s: SpeechService) -> SynthTarget {
        let p = s.provider
        if s.isBuiltin { return SynthTarget(service: s, base: p.baseURL, hasKey: { NotesAskInfo.configured() }, key: { SynthEngine.keychainKey() }) }
        let app = app
        return SynthTarget(service: s, base: p.baseURL, hasKey: { !LLMRegistry.shared(app).secret(p).isEmpty }, key: { LLMRegistry.shared(app).secret(p) })
    }
    // 指定的一家此刻的快照（测试连接、设置页的密钥状态用）：它就是现用的那一家时，给调度问的同一个（engine.target）
    func liveTarget(of s: SpeechService) -> SynthTarget {
        let now = engine.target()
        return now.service.provider.id == s.provider.id ? now : target(s)
    }
    // 这份快照是不是现用的那一家：通道的错误状态只跟着现用的一家，换掉的那一家迟到的结果不动它
    private func isCurrent(_ t: SynthTarget) -> Bool { SpeechCatalog.service(app).provider.id == t.service.provider.id }
    func cloudDispatchable() -> Bool {
        if PreviewServices.previewBundle && !engine.fake && !engine.paidAllowed { return false }
        guard engine.fake || engine.target().hasKey() else { return false }
        cond.lock(); let c = cloud; cond.unlock()
        if let e = c.error, ["auth", "quota", "paid_blocked"].contains(e) { return false }
        return !(c.error == "network" && Date().timeIntervalSince1970 < c.retryAt)
    }
    // 这个工作的请求出了错：记到通道的状态上（只记现用那一家的）。回假＝这个工作已经不算数（见 dropped：作废了，或它的请求是照旧地址发的），
    // 它的错不记，通道的状态不动。判断与写入在同一次拿 cond 里做：作废（dropPending、endpointChanged）之后接着就清通道的状态，
    // 迟到的错（包括请求被取消的那一下）不会再把它写回去
    private func noteCloudError(_ kind: String, _ message: String, _ t: SynthTarget, _ task: SynthTask) -> Bool {
        let current = isCurrent(t)
        cond.lock()
        if task.state == "cancelled" || task.resend { cond.unlock(); return false }
        guard current else { cond.unlock(); return true }
        let prev = cloud.error
        cloud = (kind, DocsPy.prefix(message, 300), kind == "network" ? Date().timeIntervalSince1970 + CoreSynth.cloudRetryS : 0)
        cond.unlock()
        if prev != kind {
            let name = t.service.name
            let text = ["auth": "需要处理：密钥无效", "quota": "需要处理：额度用完", "network": "等待 \(name) 连接（30 秒后重试）"][kind] ?? "\(name) 语音出错"
            event("cloud", "云端：\(text)（\(DocsPy.prefix(message, 160))）")
        }
        return true
    }
    // SourceMonitor.note_cloud_ok：这一家连成功了。清掉通道的错误状态（wake：顺便叫醒调度重新判断，测试连接用）；
    // 第一次用这把密钥连成功时，在 meta 里记下密钥的指纹（不是密钥），并记一笔「已连接」
    func noteCloudOK(_ t: SynthTarget, wake: Bool) {
        if isCurrent(t) {
            if wake { resetCloud() } else { cond.lock(); cloud = (nil, nil, 0); cond.unlock() }
        }
        let key = t.key()
        guard !key.isEmpty else { return }
        let fp = String(DocsPy.sha1Hex(key).prefix(12))
        let v = CoreDocs.jloadPJ(try? db.val("SELECT value FROM meta WHERE key=?", [t.service.verifiedKey]))
        if v?.get("fp").string == fp { return }
        let value = PJ.obj([("fp", .str(fp)), ("at", .str(CoreTime.nowISO()))]).dumps(compact: true)
        _ = try? db.tx { try db.run("INSERT INTO meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", [t.service.verifiedKey, value]) }
        event("cloud", "\(t.service.name) 语音已连接")
    }
    // 密钥换了（SourceMonitor.reset_cloud）：清掉错误状态，重新判断
    public func resetCloud() { cond.lock(); cloud = (nil, nil, 0); cond.unlock(); poke("cloud") }
    // SourceMonitor.cloud_view（masked 不读密钥，固定是空的）：一家语音服务的状态，不给就是现用的那一家。
    // 名字、有没有密钥、验证过没有，取自所看的那一家；通道的错误状态只属于现用的一家，看别家时不带。不是内建的 DeepSeek 时多一个 provider（这一家的代号）
    func cloudView(_ of: SynthTarget? = nil) -> [String: Any] {
        let t = of ?? engine.target(), name = t.service.name
        var c: (error: String?, message: String?, retryAt: Double) = (nil, nil, 0)
        if of == nil || isCurrent(t) { cond.lock(); c = cloud; cond.unlock() }
        var base: [String: Any] = ["name": name, "masked": "", "fake": engine.fake]
        if !t.service.isBuiltin { base["provider"] = t.service.provider.id }
        func with(_ more: [String: Any]) -> [String: Any] { base.merge(more) { _, n in n }; return base }
        if PreviewServices.previewBundle && !engine.fake && !engine.paidAllowed { return with(["state": "blocked", "text": SynthPaidBlocked.message, "ok": true]) }
        if !engine.fake && !t.hasKey() { return with(["state": "unconfigured", "text": "未设置", "ok": false]) }
        if c.error == "auth" { return with(["state": "attention", "text": "需要处理：密钥无效", "ok": false, "action": "keys", "detail": c.message ?? NSNull()]) }
        if c.error == "quota" { return with(["state": "attention", "text": "需要处理：额度用完", "ok": false, "action": "keys", "detail": c.message ?? NSNull()]) }
        if c.error == "paid_blocked" { return with(["state": "blocked", "text": SynthPaidBlocked.message, "ok": true]) }
        if c.error == "network" && Date().timeIntervalSince1970 < c.retryAt { return with(["state": "waiting", "text": "等待 \(name) 连接", "ok": false, "detail": c.message ?? NSNull()]) }
        if engine.fake { return with(["state": "online", "text": "在线（开发替身）", "ok": true]) }
        let verified = CoreDocs.jloadPJ(try? db.val("SELECT value FROM meta WHERE key=?", [t.service.verifiedKey]))?.get("fp").string != nil
        return verified ? with(["state": "online", "text": "在线", "ok": true]) : with(["state": "unverified", "text": "已设置密钥（尚未验证）", "ok": true])
    }

    private func event(_ kind: String, _ text: String) { docs.sync { _ = try? docs.event(kind, text) } }

    // ---------- 计划 ----------
    // Scheduler._range 的「跟着播放」：从位置往后约 10 分钟（已有的音频用实际秒数，没有的依说话速度估计）
    private func range(_ segs: SpeechSegments, _ k0: Int, _ family: String, _ vname: String, _ source: String, _ cur: String) -> [Int] {
        var out: [Int] = [], t = 0.0
        let stored = speech.isync { speech.rate[family] }
        let rate = (stored ?? 0) != 0 ? stored! : (CoreSpeech.speechRate[family] ?? 1)
        var k = max(0, k0)
        while k < segs.count {
            if t >= CoreSpeech.aheadSeconds { break }
            out.append(k)
            let r = speech.resolve(segs.texts[k], family, vname, source, recipe: cur, hash: segs.hashes[k])
            if r.usable, let s = r.seconds, s != 0 { t += s } else { t += segs.weights[k] / rate }
            k += 1
        }
        return out
    }
    // Scheduler._doc_items 对「这篇」：要做的语音片段，依优先级。blocked 收集做不了的原因。要在 docs.sync 里调用
    func docItems(_ doc: Row, paused: Bool, blocked: inout [String: [String: Any]], limit: Int = Int.max, anyChannel: Bool = false, skip: ((String) -> Bool)? = nil) throws -> [SynthPlanItem] {
        guard let voice = doc.str("voice"), let fam = speech.voiceFamily(voice) else { return [] }
        let id = doc.str("id") ?? "", source = doc.str("source") ?? ""
        let vname = DocsPy.partition(voice, ":").2
        let ch = CoreSpeech.channelOf(fam, source)
        if ch != "cloud" && !anyChannel { return [] }        // 只有云端这一条通道（anyChannel：只是问「还有没有没做的」，不会拿去合成）
        var p0 = p0Active(id)
        if synthOnPlay() {
            // D45：打开文档不合成；这篇按了播放才开始。播放中才有 P0，按过播放之后才有预先合成的范围（P1）
            let st = playState(id)
            if !st.started { return [] }
            p0 = p0 && st.playing
        }
        if paused && !p0 { return [] }
        guard let rec = try speech.scriptActive(doc, fam) else {
            blocked[id] = ["reason": "no_script", "text": "打开这篇之后更新", "title": CoreDocs.orNull(doc, "title")]
            return []
        }
        if rec.stale {
            blocked[id] = ["reason": "stale", "text": "文件已变更，打开后更新", "title": CoreDocs.orNull(doc, "title")]
            return []
        }
        let segs = rec.segs
        if segs.isEmpty { return [] }
        let k0 = try docs.coverageStart(doc, segs.dicts).k
        var order: [(Int, Int)] = []
        if p0, k0 >= 0 { var k = k0; while k < min(segs.count, k0 + CoreSynth.p0Segments) { order.append((0, k)); k += 1 } }
        let cur = try speech.currentRecipe(fam, vname, source)
        if !paused {
            let seen = Set(order.map { $0.1 })
            order += range(segs, k0, fam, vname, source, cur).filter { !seen.contains($0) }.map { (1, $0) }
        }
        var out: [SynthPlanItem] = []
        for (prio, k) in order {
            let res = speech.resolve(segs.texts[k], fam, vname, source, recipe: cur, hash: segs.hashes[k])
            if res.usable { continue }
            if let skip, skip(res.key) { continue }
            out.append(SynthPlanItem(prio: prio, doc: doc, n: k, text: segs.texts[k], sentences: segs.sentences(k), res: res, channel: ch, kind: "current"))
            if out.count >= limit { break }
        }
        return out
    }
    // Scheduler.plan：只有「这篇」（没有清单的 P2）
    func plan(blocked: inout [String: [String: Any]], limit: Int = Int.max, skip: ((String) -> Bool)? = nil) throws -> [SynthPlanItem] {
        guard let cur = docs.current, let doc = try docs.get(cur) else { return [] }
        return try docItems(doc, paused: paused(), blocked: &blocked, limit: limit, skip: skip)
    }

    // Scheduler._switch 的后半：换篇之后，旧的那篇不在预先合成的清单里、它的范围里还有没做的语音片段，就记一笔。
    // 由 CoreDocs.onPoke 调用（在 docs.sync 里，换篇已经发生）
    func noteSwitch(_ reason: String) {
        let now = docs.current, old = lastCurrent
        lastCurrent = now
        guard reason == "playhead", let old, old != now, let row = try? docs.get(old) else { return }
        if (row.int("queued") ?? 0) != 0 && row.str("read_state") != "done" { return }
        var blocked: [String: [String: Any]] = [:]
        guard let items = try? docItems(row, paused: false, blocked: &blocked, limit: 1, anyChannel: true), !items.isEmpty else { return }
        _ = try? docs.event("synth", "「\(CoreDocs.shortTitle(row.str("title")))」已不是这篇，停止预先合成")
    }

    // 云端家族的声音不在现用这一家的声音表里（语音服务换过了，这个工作还是照旧的声音排的）：回要告诉等待者的话；在表里回 nil。
    // 这样的工作不可能已经做好，所以排队（request）与取齐（run）都先查它、再查 playable：playable 会照现在的设置替不认得的声音补一行配方，
    // 现用的一家没有这个声音，那一行不该有
    private func voiceGone(_ family: String, _ voice: String, _ service: SpeechService) -> String? {
        family == "plus" && !service.voices.contains(where: { DocsPy.same($0, voice) }) ? "语音服务「\(service.name)」没有这个声音" : nil
    }

    // ---------- 明确的工作（重做）----------
    // Scheduler.request。要在 docs.sync 里调用
    func request(_ text: String, _ family: String, _ voice: String, _ source: String, prio: Int, origin: String,
                 sentences: [String]? = nil, force: Bool = false, docId: String? = nil, n: Int? = nil) throws -> SynthWaiter {
        let w = SynthWaiter()
        if let gone = voiceGone(family, voice, engine.target().service) { w.set("cancelled", error: gone, kind: "cancelled"); return w }
        let res = try speech.playable(text, family, voice, source)
        if res.usable && !force { w.set("cached", name: res.name); return w }
        let ch = CoreSpeech.channelOf(family, source)
        cond.lock(); defer { cond.unlock() }
        var t = explicit[res.key]                           // 还没开始的同一段：加入等待
        if t == nil && !force, let doing = inflight[res.key], doing.state != "cancelled" { t = doing }     // 正在做的同一段：加入等待；要重做的话等它做完再重做一次。作废了的（dropPending）不等它，另排一个
        if let t {
            if force { t.force = true }
            t.waiters.append(w); w.task = t
            if let d = docId { t.addDoc(d, n) }
            if t.state == "queued" && prio < t.prio { t.prio = prio }
            if let s = sentences, !s.isEmpty, (t.sentences ?? []).isEmpty { t.sentences = s }
            return w
        }
        seq += 1
        let nt = SynthTask(res, channel: ch, prio: prio, origin: origin, seq: seq, sentences: sentences, force: force, docs: docId.map { [($0, n)] } ?? [])
        nt.waiters.append(w); w.task = nt
        explicit[res.key] = nt
        gen += 1
        cond.broadcast()
        return w
    }
    // 不再等这一段（整篇生成取消时）：还在排队、也没有别人在等的，从排队里拿掉；已经在合成的让它做完
    func withdraw(_ w: SynthWaiter) {
        cond.lock(); defer { cond.unlock() }
        guard let t = w.task else { return }
        t.waiters.removeAll { $0 === w }
        if t.waiters.isEmpty, t.state == "queued", explicit[t.key] === t { explicit[t.key] = nil; t.state = "cancelled"; gen += 1 }
    }

    // 语音服务换了、或现用这一家配方里的 model、声音表、默认声音改了：排着的与在做的工作都是照旧的排的，全部作废。
    // 排着的明确工作清掉；正在合成的标成取消，在途的请求马上取消（那条线随即空出来；结果不写入，也不放回去）；两种的等待者都收到 cancelled
    // （整篇生成因此中止：工作以 state "error" 结束，error 是这里的 reason）；失败记录清空（旧的一家失败过的段，新的一家要重新试）。不停线程：接着就照新的设置重新计划
    func dropPending(reason: String) {
        cond.lock()
        let tasks = Array(explicit.values) + Array(inflight.values)
        var waiters: [SynthWaiter] = [], requests: [URLSessionTask] = []
        for t in tasks {
            t.state = "cancelled"; waiters += t.waiters; t.waiters = []
            if let r = t.request { requests.append(r); t.request = nil }
        }
        explicit.removeAll()
        failed.removeAll()
        gen += 1
        cond.broadcast()
        cond.unlock()
        for r in requests { r.cancel() }
        for w in waiters { w.set("cancelled", error: reason, kind: "cancelled") }
    }
    // 现用这一家的地址、路径、请求与返回的格式变了（配方没变，工作本身不作废，等待者照旧等）：在途的请求是照旧的发的，马上取消，
    // 回来之后放回去照新的重发；通道的错误状态也是对着旧的记的，清掉重新判断。
    // 要在 docs.sync 里调用（和 run 的取齐互斥：在这之后取齐的工作用的已经是新的地址，取齐时把 resend 清掉）
    func endpointChanged() {
        cond.lock()
        var requests: [URLSessionTask] = []
        for t in inflight.values where t.state == "running" {
            t.resend = true
            if let r = t.request { requests.append(r); t.request = nil }
        }
        cond.unlock()
        for r in requests { r.cancel() }
        resetCloud()
    }
    // 这个工作的结果还算不算数：被 dropPending 作废了，或它的请求是照旧地址发的（endpointChanged），都不算——不写入、不记失败、不动通道的状态，放回去
    private func dropped(_ t: SynthTask) -> Bool { cond.lock(); defer { cond.unlock() }; return t.state == "cancelled" || t.resend }

    // ---------- 取工作 ----------
    // Scheduler._backoff（要拿着 cond）
    private func backoff(_ key: String) -> Bool {
        guard let f = failed[key] else { return false }
        return f.attempts >= CoreSynth.failMax || Date().timeIntervalSince1970 < f.until
    }
    private func claim(_ t: SynthTask) -> SynthTask {
        t.state = "running"; t.started = Date().timeIntervalSince1970
        inflight[t.key] = t
        return t
    }
    // Scheduler.next_task：同一优先级内，明确的工作先于计划的工作
    // Inspect only the current playback window. File lookups must not hold the
    // scheduler's condition or the main document lock while iCloud responds.
    private func nextTask(sharedRoot: URL? = nil) throws -> SynthTask? {
        func present(_ name: String) -> Bool {
            guard let base = sharedRoot else { return true }
            guard let url = SharedAudio.target(base,name:name) else { return false }
            return FileManager.default.fileExists(atPath:url.path) || SharedAudio.placeholder(url)
        }
        for _ in 0..<20 {
            let isPaused = paused()
            cond.lock()
            let ex = explicit.values.filter { $0.channel == "cloud" && inflight[$0.key] == nil && $0.prio <= 2 && ($0.prio == 0 || !isPaused) }
                .sorted { ($0.prio, $0.seq) < ($1.prio, $1.seq) }
            let candidates = ex.compactMap { task -> (SynthTask, String)? in
                guard sharedRoot != nil else { return (task,"") }
                if task.force { return nil }
                return (task,CoreSpeech.fileName(recipe:task.recipeId,text:task.text))
            }
            cond.unlock()
            let bestEx = candidates.first(where: { present($0.1) })?.0
            let items: [SynthPlanItem] = try docs.sync {
                var blocked: [String: [String: Any]] = [:]
                return try plan(blocked: &blocked, limit: sharedRoot == nil ? 1 : 8) { key in
                    self.cond.lock(); defer { self.cond.unlock() }
                    return self.inflight[key] != nil || self.explicit[key] != nil || self.backoff(key)
                }
            }
            let item = items.first(where: { present($0.res.writeName) })
            cond.lock()
            var t: SynthTask?
            func claimItem(_ it: SynthPlanItem) -> SynthTask? {
                if inflight[it.res.key] != nil || explicit[it.res.key] != nil || backoff(it.res.key) { return nil }
                seq += 1
                return claim(SynthTask(it.res, channel: it.channel, prio: it.prio, origin: "plan", seq: seq, sentences: it.sentences, force: false, docs: [(it.doc.str("id") ?? "", it.n)]))
            }
            if let it = item, bestEx == nil || it.prio < bestEx!.prio { t = claimItem(it) }
            else if let b = bestEx, explicit[b.key] === b, inflight[b.key] == nil, sharedRoot == nil || !b.force { explicit[b.key] = nil; t = claim(b) }
            else if let it = item { t = claimItem(it) }
            cond.unlock()
            if let t { return t }
            if item == nil && bestEx == nil { return nil }
        }
        return nil
    }

    // ---------- 结束一个工作 ----------
    // Scheduler.finish
    private func finish(_ task: SynthTask, _ state: String, name: String? = nil, error: String? = nil, kind: String? = nil) {
        cond.lock()
        if inflight[task.key] === task { inflight[task.key] = nil }
        if explicit[task.key] === task { explicit[task.key] = nil }
        let waiters = task.waiters
        task.waiters.removeAll()       // task 与 waiter 互相指向。完成后即断开，长篇不会逐段积累。
        let cancelled = task.state == "cancelled"
        if !cancelled { task.state = state }
        if !cancelled && state == "done" { failed[task.key] = nil }
        else if !cancelled && state == "failed" && task.origin == "plan" {
            let attempts = failed[task.key]?.attempts ?? 0
            failed[task.key] = (Date().timeIntervalSince1970 + CoreSynth.failBackoffS * Double(attempts + 1), attempts + 1, error)
        }
        gen += 1
        cond.broadcast()
        cond.unlock()
        guard !cancelled else { return }
        for w in waiters { w.set(state, name: name, error: error, kind: kind) }
        if state == "failed" {
            for d in task.docs {
                bus.publish("task", ["doc_id": d.id, "n": d.n as Any? ?? NSNull(), "state": "failed", "error": error as Any? ?? NSNull(), "kind": kind as Any? ?? NSNull()] as [String: Any])
            }
        }
    }
    // Scheduler.release：没做成但也不算失败（云端连不上、设置改了）：放回去。明确的工作回到排队，计划的工作下次重新推导
    private func release(_ task: SynthTask) {
        cond.lock()
        if inflight[task.key] === task { inflight[task.key] = nil }
        if !task.waiters.isEmpty && task.state != "cancelled" {
            task.state = "queued"; task.started = nil
            if let next = explicit[task.key] {
                // 重做已在同一键上排队。旧请求需要重发时，原有整篇生成也等这一次，
                // 否则旧任务不在队列里，等待者永远收不到信号。
                for w in task.waiters { w.task = next; next.waiters.append(w) }
                task.waiters.removeAll()
                next.force = next.force || task.force
                next.prio = min(next.prio, task.prio)
                if (next.sentences ?? []).isEmpty { next.sentences = task.sentences }
                for doc in task.docs where !next.docs.contains(where: { $0.id == doc.id }) {
                    next.addDoc(doc.id, doc.n)
                }
            } else { explicit[task.key] = task }
        }
        gen += 1
        cond.broadcast()
        cond.unlock()
    }
    // Scheduler.clear_runaway_backoff（云端没有长度异常的判定，留着给音频设置那一组封存之后调用）
    public func clearRunawayBackoff() {
        cond.lock()
        for (k, v) in failed where (v.error ?? "").hasPrefix("生成失控") { failed[k] = nil }
        cond.unlock()
        poke("archive")
    }

    // 大文件先在锁外写完，提交时再改名。临时文件不进缓存索引。
    private static func stage(_ path: String, _ data: Data) throws -> String {
        let dir = (path as NSString).deletingLastPathComponent, name = (path as NSString).lastPathComponent
        let rnd = String(format: "%08x", UInt32.random(in: 0...UInt32.max))
        let tmp = "\(dir)/.\(name).\(getpid())-\(rnd).tmp"
        try data.write(to: URL(fileURLWithPath: tmp), options: .withoutOverwriting)
        return tmp
    }
    // Throughput.add：只用真正新合成的语音片段量测，指数移动平均，每 5 次写进 meta.throughput 一次
    private func throughputAdd(_ channel: String, _ audioS: Double, _ wallS: Double) {
        guard audioS > 0, wallS >= 0.05 else { return }
        speech.ilock.lock()
        guard speech.throughput[channel] != nil else { speech.ilock.unlock(); return }
        let v = SpeechPy.round((1 - CoreSynth.throughputAlpha) * (speech.throughput[channel] ?? 0) + CoreSynth.throughputAlpha * (audioS / wallS), 4)
        speech.throughput[channel] = v
        throughputN += 1
        let n = throughputN
        let snap = PJ.obj(CoreSpeech.synthSpeed.keys.sorted().map { ($0, .float(speech.throughput[$0] ?? 0)) }).dumps(compact: true)
        speech.ilock.unlock()
        if n % 5 == 1 { _ = try? db.tx { try db.run("INSERT INTO meta(key, value) VALUES('throughput', ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", [snap]) } }
    }
    // 配方复核、改名、索引登记与结束任务使用同一把文档锁。换服务商和刷新索引
    // 不能在中途插进来，否则会登记旧结果，或把同一份文件先当外来文件再当新合成的文件。
    private func store(_ task: SynthTask, _ wav: Data, machine: String, wallS: Double?,
                       stillCurrent: () -> Bool) throws {
        let name = CoreSpeech.fileName(recipe: task.recipeId, text: task.text)
        let path = speech.cachePath(name)
        let tmp = try CoreSynth.stage(path, wav)
        defer { if DocsPy.exists(tmp) { unlink(tmp) } }
        cond.lock()
        let sentences = task.sentences
        cond.unlock()
        var offsets: [Double]?
        if let s = sentences, s.count > 1, let audio = SynthAudio.samples(wav) { offsets = SpeechWav.segmentOffsets(audio, s) }
        try docs.sync {
            guard !dropped(task), stillCurrent(),
                  (try? speech.currentRecipe(task.family, task.voice, task.source)) == task.recipeId else {
                release(task)
                return
            }
            guard rename(tmp, path) == 0 else { throw DocsOSError(code: errno, path: path) }
            let rec = try speech.noteWritten(name, machine: machine, offsets: offsets, text: task.text, docId: task.docs.first?.id)
            if machine != "shared" { app.sharedAudio.enqueue(app, name: name) }
            let secs = rec.seconds ?? 0.0
            if let w = wallS { throughputAdd(task.channel, secs, w) }
            cond.lock(); storedCount += 1; cond.unlock()
            finish(task, "done", name: name)
            for d in task.docs {
                bus.publish("segment", ["doc_id": d.id, "n": d.n as Any? ?? NSNull(), "voice": "\(task.family):\(task.voice)", "source": task.source, "file": name, "url": "/cache/\(name)",
                                        "offsets": offsets as Any? ?? NSNull(), "seconds": secs, "channel": task.channel, "prio": task.prio] as [String: Any])
            }
            bus.coverageChanged(task.docs.map { $0.id })
        }
    }

    // ---------- 工作线程 ----------
    // Scheduler._worker（云端）。每一轮包一个自动释放池：这条线程在应用里一直不结束，不包的话各段的请求、回应留下的自动释放对象要到线程结束才释放
    private func worker(_ myEpoch: Int) {
        while autoreleasepool(invoking: { workOnce(myEpoch) }) {}
    }
    // 一轮：等工作，或做一个工作。回假＝这条线程该结束了
    private let restoreLock = NSLock()
    func restoreSharedOnly() throws -> Bool {
        guard restoreLock.try() else { return false }
        defer { restoreLock.unlock() }
        guard let root = app.sharedAudio.root(app), let task = try nextTask(sharedRoot:root) else { return false }
        run(task, sharedRoot:root)
        return true
    }

    private func workOnce(_ myEpoch: Int) -> Bool {
        cond.lock(); let g = gen, stop = stopping || epoch != myEpoch; cond.unlock()
        if stop { return false }
        if !cloudDispatchable() {
            if (try? restoreSharedOnly()) != true { waitGen(g, 5) }
            return true
        }
        var t: SynthTask?
        do { t = try nextTask() } catch { NSLog("ReaderCore：云端计划失败：%@", "\(error)"); t = nil }
        guard let t else { waitGen(g, 30); return true }
        run(t)
        return true
    }
    // run 开头在同一次 docs.sync 里取齐的结果
    private enum Lineup {
        case dropped                               // 领走之后被 dropPending 作废了
        case ready(String?)                        // 排队期间别处已经做好了（文件名）
        case voiceGone(String)                     // 云端家族的声音不在现用这一家的声音表里（带要告诉等待者的话）：语音服务换过了，这个工作作废
        case noRecipe
        case go(rid: String, target: SynthTarget)  // 合成当下的目前配方，与同一刻现用这一家的快照
    }
    // Scheduler._run
    private func run(_ t: SynthTask, sharedRoot: URL? = nil) {
        onClaimed?(t)
        // 取齐：作废了的不做；声音已不在现用一家声音表里的作废（先于 playable 查，见 voiceGone）；已经可用就不重复合成；
        // 文件名用合成当下的目前配方（排队期间设置 › 音频可能改了语气提示词）。
        // 配方与这一家的快照在同一次 docs.sync 里取，换语音服务、改它的地址（SpeechProviders.reconcile、endpointChanged）也拿着这把锁，
        // 所以两样一定属于同一家，从这里起发出的请求用的也一定是现在的地址（resend 清掉）
        let lineup: Lineup = docs.sync {
            cond.lock()
            let cancelled = t.state == "cancelled"
            t.resend = false
            cond.unlock()
            if cancelled { return .dropped }
            let target = engine.target()
            if let gone = voiceGone(t.family, t.voice, target.service) { return .voiceGone(gone) }
            if !t.force, let res = try? speech.playable(t.text, t.family, t.voice, t.source), res.usable { return .ready(res.name) }
            guard let rid = try? speech.currentRecipe(t.family, t.voice, t.source) else { return .noRecipe }
            return .go(rid: rid, target: target)
        }
        let rid0: String, tgt: SynthTarget
        switch lineup {
        case .dropped: release(t); return
        case .ready(let name): finish(t, "done", name: name); return
        case .voiceGone(let gone): finish(t, "cancelled", error: gone, kind: "cancelled"); return
        case .noRecipe: finish(t, "failed", error: "没有这个声音与来源的配方", kind: "engine"); return
        case .go(let rid, let target): rid0 = rid; tgt = target
        }
        t.recipeId = rid0
        let sourceRoot = app.sharedAudio.root(app)
        if let root = sharedRoot, sourceRoot != root { release(t); return }
        if !t.force, let sourceRoot {
            do {
                if let wav = try app.sharedAudio.read(app, name: CoreSpeech.fileName(recipe: rid0, text: t.text)) {
                    try store(t, wav, machine: "shared", wallS: nil) { self.app.sharedAudio.root(self.app) == sourceRoot }
                    return
                }
            } catch {
                finish(t, "failed", error: (error as? ApiError)?.message ?? "共享语音读取失败。", kind: "engine")
                return
            }
        }
        // The file could have disappeared while the task was being claimed.
        // An offline lookup must never fall through to a paid request.
        guard sharedRoot == nil else { release(t); return }
        let t0 = Date().timeIntervalSince1970
        let out: (wav: Data, machine: String, real: Bool)
        do {
            defer { cond.lock(); t.request = nil; cond.unlock() }
            // 请求发出之后记在工作上，设置改了时（dropPending、endpointChanged）用它取消；发出之前已经改了的，这里马上取消
            out = try engine.synth(t.text, t.voice, tgt) { [self] request in
                cond.lock()
                let stale = t.state == "cancelled" || t.resend
                if !stale { t.request = request }
                cond.unlock()
                if stale { request.cancel() }
            }
        } catch let e as SynthPaidBlocked {
            if noteCloudError("paid_blocked", e.description, tgt, t) { finish(t, "failed", error: e.description, kind: "paid_blocked") } else { release(t) }
            return
        } catch let e as SynthCloudError {
            // 连不上的放回去重试；已经不算数的工作（作废了、或请求被取消重发）也放回去，它的错不记
            if !noteCloudError(e.kind, e.message, tgt, t) || e.kind == "network" { release(t) } else { finish(t, "failed", error: e.message, kind: e.kind) }
            return
        } catch {
            // 合成途中作废了的工作：它的失败不算在这一段头上（失败记录是给现在的设置用的）
            if dropped(t) { release(t); return }
            event("synth", "合成失败（\(tgt.service.name)）：\(DocsPy.prefix("\(error)", 160))")
            finish(t, "failed", error: "\(error)", kind: "engine")
            return
        }
        if out.real {
            noteCloudOK(tgt, wake: false)
            LLMUsage.add(db, tgt.service.usageKind, DocsPy.len(t.text))          // Engines.synth：只有真的调用才记字数
        }
        // 复核：合成途中这个工作作废了、它的请求是照旧地址发的，设置改了（目前配方不再是取齐时的那一个），或现用的语音服务、它的模型换了，就不写入，放回去照新设置重做
        if dropped(t) { release(t); return }
        do {
            try store(t, out.wav, machine: out.machine, wallS: Date().timeIntervalSince1970 - t0) {
                SpeechCatalog.service(self.app).modelTag == tgt.service.modelTag
            }
        }
        catch {
            // Python 这里的例外会让工作线程结束；这里记一笔、这一段算失败，线程继续
            NSLog("ReaderCore：写入合成结果失败：%@", "\(error)")
            finish(t, "failed", error: "\(error)", kind: "engine")
        }
    }

    // ---------- 快照、事件流的例行工作 ----------
    // Scheduler.snapshot 的云端部分：在做什么、还有多少、被挡住的文档
    func snapshot() -> [String: Any] {
        var blocked: [String: [String: Any]] = [:]
        var segments = 0, weight = 0.0
        var first: [String: Any]?
        var docList: [String: [String: Any]] = [:], docOrder: [String] = []
        let (cur, isPaused): (Row?, Bool) = docs.sync {
            let items = (try? plan(blocked: &blocked)) ?? []
            cond.lock()
            for it in items where inflight[it.res.key] == nil && !backoff(it.res.key) {
                segments += 1; weight += DocsMD.weight(it.text)
                let id = it.doc.str("id") ?? ""
                if docList[id] == nil { docOrder.append(id); docList[id] = ["doc_id": id, "title": CoreDocs.orNull(it.doc, "title"), "kind": it.kind, "segments": 0] }
                docList[id]!["segments"] = ((docList[id]!["segments"] as? Int) ?? 0) + 1
                if first == nil { first = ["doc_id": id, "title": CoreDocs.orNull(it.doc, "title"), "kind": "这篇", "prio": it.prio] }
            }
            cond.unlock()
            return (docs.current.flatMap { try? docs.get($0) }, paused())
        }
        cond.lock()
        for t in explicit.values { segments += 1; weight += DocsMD.weight(t.text) }
        // 只把快照需要的值带出锁。另一篇会同时加入现有任务，不能在解锁后再取它的 docs。
        let running = inflight.values.map { (text: $0.text, prio: $0.prio, seq: $0.seq, id: $0.docs.first?.id, origin: $0.origin) }
        cond.unlock()
        let usable = cloudDispatchable()
        let waiting = segments + running.count
        let rate = CoreSpeech.speechRate["plus"] ?? 4.7
        var eta: Any = NSNull()
        if waiting > 0 && usable {
            let audio = weight / rate + running.reduce(0.0) { $0 + DocsMD.weight($1.text) } / rate
            let at = Date().addingTimeInterval(audio / max(speech.throughputSpeed("cloud"), 0.05))
            let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = .current; f.dateFormat = "yyyy-MM-dd'T'HH:mmxxx"
            eta = f.string(from: at)
        }
        var doing: Any = NSNull()
        if let t = running.min(by: { ($0.prio, $0.seq) < ($1.prio, $1.seq) }) {
            let did = t.id
            let row = did.flatMap { try? docs.get($0) }
            doing = ["doc_id": did as Any? ?? NSNull(), "title": row.map { CoreDocs.orNull($0, "title") } ?? NSNull(), "prio": t.prio, "origin": t.origin,
                     "kind": (did != nil && did == cur?.str("id")) ? "这篇" as Any : ((row?.int("queued") ?? 0) != 0 ? "清单" as Any : NSNull())] as [String: Any]
        } else if let f = first { doing = f }
        let channel: [String: Any] = ["state": waiting > 0 ? (usable ? "working" : "waiting_source") : "idle", "running": running.count, "pending": segments, "docs": docList.count,
                                      "doc_list": docOrder.prefix(20).compactMap { docList[$0] }, "doing": doing, "eta": eta, "usable": usable]
        return ["paused": isPaused,
                "current_doc": cur.map { ["id": $0.str("id") ?? "", "title": CoreDocs.orNull($0, "title")] as [String: Any] } ?? NSNull(),
                "channels": ["cloud": channel], "blocked": blocked]
    }
    // App.recent：最近记录（新到旧）。睡眠摘要那一套没有搬，summary_unseen 固定是假
    func recent(_ limit: Int = 20) -> [String: Any] {
        let rows = (try? db.all("SELECT ts, kind, text FROM events ORDER BY rowid DESC LIMIT ?", [limit])) ?? []
        return ["items": rows.map { $0.jsonReady }, "summary_unseen": false]
    }
    private func usageMonth() -> [String: Any] {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = .current; f.dateFormat = "yyyy-MM"
        let m = f.string(from: Date())
        var out: [String: Any] = ["month": m, "cloud_chars": 0, "ds_in": 0, "ds_hit": 0, "ds_out": 0]
        var rows = (try? db.all("SELECT kind, SUM(amount) AS n FROM usage WHERE day LIKE ? GROUP BY kind", [m + "-%"])) ?? []
        if let sync = app.sync { rows = (try? sync.usageRows(m, rows)) ?? rows }          // 显示的合计加上别的设备的（条文 5.6）
        for r in rows { if let k = r.str("kind") { out[k] = r["n"] ?? 0 } }
        return out
    }
    // App.status：事件流的 hello。来源只有云端，合成只有云端这一条通道
    func status(_ cid: String, _ isActive: Bool) -> [String: Any] {
        ["client": cid, "active_client": isActive, "sources": ["cloud": cloudView()], "synthesis": snapshot(), "recent": recent(),
         "production_paused": paused(), "usage_month": usageMonth(), "caffeinate": false]
    }
    // EventBus.flush_coverage：这一秒里音频进度变了的文档，各推一笔 coverage
    func flushCoverage() {
        for id in bus.takePendingCoverage() {
            guard let c = try? docs.sync({ try speech.coverageCompute(id, brief: true) }) else { continue }
            var out: [String: Any] = [:]
            for k in ["doc_id", "voice", "source", "ready_pct", "minutes_ready", "minutes_total", "horizon", "suspect_pct", "script_version"] { out[k] = c[k] ?? NSNull() }
            bus.publish("coverage", out)
        }
    }
    private func noteBlocked(_ blocked: [String: [String: Any]]) {
        for (id, bl) in blocked.sorted(by: { $0.key < $1.key }) {
            guard bl["reason"] as? String == "stale", notedBlocked[id] != "stale" else { continue }
            notedBlocked[id] = "stale"
            _ = try? docs.sync { try docs.event("synth", "「\(CoreDocs.shortTitle(bl["title"] as? String))」的文件已变更，打开后更新") }
        }
        for id in notedBlocked.keys where blocked[id] == nil { notedBlocked[id] = nil }
    }
    // Housekeeping：每秒推音频进度；每 5 秒算一次合成快照与来源状态，变了才推。和工作线程一样，每一轮包一个自动释放池
    private func housekeeping(_ myEpoch: Int) {
        var k = 0
        while autoreleasepool(invoking: { () -> Bool in
            Thread.sleep(forTimeInterval: 1.0)
            cond.lock(); let stop = stopping || epoch != myEpoch; cond.unlock()
            if stop { return false }
            k += 1
            // 偏好里的「暂停预先合成」「按了播放才合成」改了：Python 在 PATCH /prefs 里叫醒调度；设置那一组的接口没有调用 poke，这里每秒看一次
            let sig = "\(paused())|\(synthOnPlay())"
            if sig != lastPrefs { if lastPrefs != nil { poke("prefs") }; lastPrefs = sig }
            flushCoverage()
            if k % 5 == 0 {
                // Scheduler.snapshot 的尾巴：被挡住（文件变了）的文档各记一次最近记录。Python 每 5 秒算一次快照，有没有 client 都算
                let snap = snapshot()
                noteBlocked(snap["blocked"] as? [String: [String: Any]] ?? [:])
                if bus.activeId == nil { return true }
                let sig = PJ.from(snap).dumps(compact: true, sortKeys: true)
                if sig != lastSnapshot { lastSnapshot = sig; bus.publish("synthesis", snap) }
                let src: [String: Any] = ["cloud": cloudView()]
                let sig2 = PJ.from(src).dumps(compact: true, sortKeys: true)
                if sig2 != lastSources { lastSources = sig2; bus.publish("sources", src) }
            }
            return true
        }) {}
    }
}
