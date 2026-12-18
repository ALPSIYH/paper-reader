import Foundation

// 内核运行时要用的东西：数据库、数据文件夹、配置。各组接口都从这里拿
public final class CoreApp: @unchecked Sendable {
    let sharedAudio = SharedAudio()
    let sharedMedia = SharedMediaJobs()
    public let db: CoreDB
    public let dataDir: URL
    public let config: [String: Any]      // tts_config.json（只读；改配置的接口以后再搬）
    public let dev: Bool                  // 开发实例（对应服务的 --dev）：默认值和付费调用的限制不一样
    // 配置文件里的一项，现取（设置改了马上生效）。先读启动时那一份；CoreSpeech 建好之后指到它内存里的那一份（cfgGet）。
    // SpeechCatalog 用它：CoreSpeech 自己在建的时候就要问声音表，不能回头经 CoreSpeech.shared(app) 取。
    // 读和换都上锁（CoreSpeech 建的时候换掉它，同一刻别的线程可能正在读）。这把锁底下不再拿别的锁
    var liveConfig: (String) -> PJ {
        get { liveLock.lock(); defer { liveLock.unlock() }; return liveRead }
        set { liveLock.lock(); liveRead = newValue; liveStamp += 1; liveTable = nil; liveLock.unlock() }
    }
    private let liveLock = NSLock()
    private var liveRead: (String) -> PJ
    private var liveStamp = 0                       // 配置每改一次加一
    private var liveTable: SpeechCatalog.Table?     // 照现在的配置算好的语音服务表；配置一改就清掉
    // 配置在内存里改了（CoreSpeech 的 cfgPut、loadConfig 在改的同时调用）：算好的语音服务表作废
    func configChanged() { liveLock.lock(); liveStamp += 1; liveTable = nil; liveLock.unlock() }
    // 现在的语音服务表（SpeechCatalog.service(app)、registered(app) 问的就是它）。算的时候不拿着锁（读配置要拿 CoreSpeech 的锁）；
    // 算的途中配置又改了，这一份就不记，下一次重算
    func speechTable() -> SpeechCatalog.Table {
        liveLock.lock()
        if let t = liveTable { liveLock.unlock(); return t }
        let read = liveRead, stamp = liveStamp
        liveLock.unlock()
        let t = SpeechCatalog.table(read)
        liveLock.lock()
        if liveStamp == stamp { liveTable = t }
        liveLock.unlock()
        return t
    }
    // 两端同步（G8a）。没有开启过的库是 nil，各处只多看它一眼
    var sync: CoreSync? {
        get { liveLock.lock(); defer { liveLock.unlock() }; return liveSync }
        set { liveLock.lock(); liveSync = newValue; liveLock.unlock() }
    }
    private var liveSync: CoreSync?
    public init(dataDir: URL, dev: Bool = false) throws {
        self.dataDir = dataDir; self.dev = dev
        let foreign = CoreSync.writtenSinceClose(dataDir)          // 要在打开数据库之前看（两端同步，条文 7.8）
        db = try CoreDB(path: dataDir.appendingPathComponent("reader.db").path)
        let c = (try? Data(contentsOf: dataDir.appendingPathComponent("tts_config.json"))).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let startup = c ?? [:]
        config = startup
        liveRead = { PJ.from(startup[$0]) }
        if PreviewServices.previewBundle { LLMKeychain.service = PreviewServices.keychainService }
        else if let s = config["keychain_service"] as? String, !s.isEmpty { LLMKeychain.service = s }      // 钥匙圈的服务名可由配置指定（G4）
        if dev { SettingsRuntime.dev = true }     // 开发标记有三处（这里、CoreDocs.dev、SettingsRuntime.dev）：传 dev: true 时三处一起算开发实例
        if !dev || PreviewServices.nextBundle { CoreApp.dropLocalVoices(db, speechTable()) }
        BlocksConvert.run(self)          // 旧的界面序号换成标准序号，只做一次（条文 7.9 第 1 项）。在同步之前：换算不是用户的改动
        sync = try CoreSync.open(self, foreign: foreign)            // 在上一行的整理之后、各组接口启动之前：整理不算用户的改动，启动时的写入要记得到
    }
    // 朗读只用现用语音服务商的声音（G3）：以前设成本机 Qwen3／ROG 声音的文档，改成它的默认声音（版本号加一，和改声音的接口一样）；
    // 新文档的默认声音也一样。每次启动都跑，没有要改的就什么都不做。
    // 配置里只有内建的 DeepSeek 这一家语音服务时只做这三句（plus: 开头的声音不动）；登记过别家时（现用的是别家，或现用的是 DeepSeek 而别家备用），
    // 再把不在现用一家声音表里的 plus: 声音也改掉（手改配置、或上次切换只做了一半留下的——配置已经写了而文档没改完，或反过来；
    // 和切换语音服务时做的是同一件事，SpeechProviders.retarget）
    static func dropLocalVoices(_ db: CoreDB, _ table: SpeechCatalog.Table) {
        let service = table.active
        let now = CoreTime.nowISO(), voice = "plus:" + service.defaultVoice
        do {
            try db.tx {
                try db.run("UPDATE docs SET voice=?, source='cloud', version=version+1, updated_at=? WHERE voice LIKE 'qwen3:%' OR source IN ('mac','rog')", [voice, now])
                try db.run("UPDATE prefs SET value=? WHERE key='new_voice' AND value NOT LIKE '\"plus:%'", [SettingsPy.jsonString(voice)])
                try db.run("UPDATE prefs SET value='\"cloud\"' WHERE key='new_source' AND value IN ('\"mac\"','\"rog\"')", [])
                if table.registered.count > 1 { try SpeechProviders.retarget(db, service, to: voice, now: now) }
            }
        } catch { NSLog("ReaderCore：本机声音的文档没有改成 %@ 的声音：%@", service.name, "\(error)") }
    }
}

public extension CoreRoutes {
    // 已经搬过来的全部接口。每一组在自己的文件里写 register…，在这里列一行
    static func registerAll(_ b: LocalBackend, _ app: CoreApp) {
        registerSettings(b, app)      // 偏好、旗标、用量
        registerDocs(b, app)          // 文档、进度、正文
        registerNotes(b, app)         // 笔记、高亮、问答记录、导出
        registerPlaylists(b, app)     // 清单
        registerFeeds(b, app)         // 收：来源、抓取、查重、候选、待取（S1 至 S5）
        registerCollectionDoc(b, app) // 说明页存成一篇文档（L2）
        registerProject(b, app)       // 项目：状态、目标期刊、记录、挂主题，项目总览（U1、U3）
        registerReview(b, app)        // 综述的生成与更新（L4）、对照表的自定列（L8）
        registerCollections(b, app)   // 集合：清单加用法、圈定条件、属性、说明页（L1、L3、U2）
        registerPaperLib(b, app)      // Paper Library 的读接口
        registerSpeech(b, app)        // 朗读稿、配方、缓存索引、已备好比例
        registerSpeechBuild(b, app)   // 朗读稿由内核自己算（G9）
        registerProviders(b, app)     // 模型服务商的设置（G2）
        registerSpeechProviders(b, app)   // 朗读语音服务商的设置（G3）
        registerLibrary(b, app)       // 书库的位置；普通 PDF 文件夹作为书库（G5）
        registerAudio(b, app)         // 音频设置、音频库、封存未使用的音频、暂停预先合成
        registerSynth(b, app)         // 合成的调度（只有云端这一条通道）、重做、事件流
        registerAsk(b, app)           // 问 AI、密钥、云端测试连接
        registerJobs(b, app)          // 划词翻译、摘要、概览、书库的工作清单
        registerFiles(b, app)         // 打开书库的文献、PDF 原文、批注、改阅读稿的一段、阅读稿里的图
        registerShell(b, app)         // 壳：health、exit、在访达显示、选文件夹的预览、网页资源、每日备份
        registerImports(b, app)       // NativePDF 在本机进程内把 PDF 转成阅读稿
        registerSync(b, app)          // 两端同步（G8a）：状态、开启、暂停与继续、移除、立即读写、重新核对、不见了的文字、写不出去的
        // 开着同步才有后台线程。等各组的回调（发事件、清单改变、移除文档）都挂好才起：它启动时就可能落库、发事件
        app.sync?.run(startup: true)
    }
}


// Isolated Mac builds can use their own service accounts only after an
// explicit, per-session opt-in. Test runners retain their original policy.
public enum PreviewServices {
    public static let nextBundle = Bundle.main.bundleIdentifier == "io.github.alpsiyh.paperreader.mac"
    public static let previewBundle = nextBundle || Bundle.main.bundleIdentifier == "io.github.alpsiyh.paperreader.preview"
    static let keychainService = nextBundle ? "PaperReader-Open" : "PaperReader-Open-Preview"
    public static let active = previewBundle &&
        ProcessInfo.processInfo.environment["READER_CORE_DATA"] == nil &&
        !CommandLine.arguments.contains("--verify-install")
    static var runningNext: Bool { nextBundle && active }
    static var paidOffMessage: String { previewBundle ? "本次运行的付费服务已关闭，可在「设置 › 通用」开启。" : "开发模式未允许付费调用" }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var consent = false
    public static var enabled: Bool {
        get { lock.lock(); defer { lock.unlock() }; return active && consent }
        set {
            lock.lock(); consent = active && newValue; lock.unlock()
            NotesAskInfo.forget()
            SynthEngine.forgetKey()
        }
    }
    static var allowed: Bool { previewBundle ? enabled : ProcessInfo.processInfo.environment["READER_DEV_ALLOW_PAID"] == "1" }

    // 与撤销操作使用同一把锁。准备请求期间撤销，也不能开始新请求或重试。
    static func startRequest(_ task: URLSessionTask) -> Bool {
        guard previewBundle else { task.resume(); return true }
        lock.lock(); defer { lock.unlock() }
        guard active && consent else { task.cancel(); return false }
        task.resume()
        return true
    }
}
