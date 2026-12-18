import Foundation
#if canImport(Darwin)
import Darwin
#endif

// 朗读稿、配方、缓存索引、已备好比例这一组的共用对象：照 tts_server.py 的 RecipeBook、Resolution、CacheIndex、Scripts、Coverage，
// 以及它们用到的声音目录、配置文件（只读进配方的那几个键）、范式 JSON 的哈希、文字哈希、Throughput（只读）。
// 一个 CoreApp 对应一个 CoreSpeech（CoreSpeech.shared(app)）。朗读稿在 SpeechScripts.swift，已备好比例在 SpeechCoverage.swift，WAV 在 SpeechWav.swift。
// 锁：接口处理函数一律先拿 CoreDocs 的锁（docs.sync），索引自己的状态另有一把小锁（ilock），后台对照文字的线程只拿小锁。

// Python 的几个小规矩
enum SpeechPy {
    // round(x, n)：按这个二进制小数的精确值四舍六入（%.nf 也是这样算）
    static func round(_ x: Double, _ n: Int) -> Double {
        guard x.isFinite else { return x }
        return Double(String(format: "%.\(n)f", x)) ?? x
    }
    // ==（JSON 值）：真假值和数字相通（True == 1），整数和小数按数值，对象不看键的顺序
    static func eq(_ a: PJ, _ b: PJ) -> Bool {
        switch (a, b) {
        case (.null, .null): return true
        case (.str(let x), .str(let y)): return DocsPy.same(x, y)
        case (.arr(let x), .arr(let y)): return x.count == y.count && zip(x, y).allSatisfy { eq($0, $1) }
        case (.obj, .obj):
            let x = dict(a), y = dict(b)
            guard x.count == y.count else { return false }
            for (k, v) in x { guard let w = y[k], eq(v, w) else { return false } }
            return true
        case (.big(let x), .big(let y)): return x == y
        default:
            func int(_ v: PJ) -> Int? { switch v { case .bool(let t): return t ? 1 : 0; case .int(let i): return i; default: return nil } }
            if let x = int(a), let y = int(b) { return x == y }
            func num(_ v: PJ) -> Double? { if case .float(let d) = v { return d }; return int(v).map(Double.init) }
            if let x = num(a), let y = num(b) { return x == y }
            return false
        }
    }
    // 对象当成字典（键按原始字节；重复的键以最后一个为准）
    static func dict(_ v: PJ) -> [[UInt8]: PJ] {
        var out: [[UInt8]: PJ] = [:]
        if case .obj(let o) = v { for (k, x) in o { out[Array(k.utf8)] = x } }
        return out
    }
    // 对象的键（去掉重复的，留第一次出现的位置）
    static func keys(_ v: PJ) -> [String] {
        var seen: Set<[UInt8]> = [], out: [String] = []
        for k in v.keys where seen.insert(Array(k.utf8)).inserted { out.append(k) }
        return out
    }
    // dict 的 d[key] = value：已有的键在原位换值，没有的加在后面
    static func put(_ o: inout [(String, PJ)], _ k: String, _ v: PJ) {
        if let i = o.firstIndex(where: { DocsPy.same($0.0, k) }) { o[i].1 = v } else { o.append((k, v)) }
    }
    // sum()：Python 3.12 对小数用补偿求和
    static func sum(_ xs: [Double]) -> Double { DocsMD.pySum(xs[...]) }
}

// resolve() 的结果：这段文字、这个声音，现在有没有能播的音频；没有的话新文件要写成什么名字。
// name 是目前配方的那个文件（在的话）；长度异常时 name 照填、usable 为假、suspect 为真。
struct SpeechResolution {
    let text: String, family: String, voice: String, source: String
    let recipeId: String, writeName: String
    var name: String?
    var usable = false, suspect = false
    var seconds: Double?
    var machine: String?
    // Resolution.view()
    var view: [String: Any] {
        ["file": name as Any? ?? NSNull(), "usable": usable, "seconds": seconds as Any? ?? NSNull(), "target": writeName, "suspect": suspect]
    }
    // 调度器的去重键（task_key）
    var key: String { CoreSpeech.taskKey(family, voice, source, text) }
}

public final class CoreSpeech: @unchecked Sendable {
    typealias Row = CoreDB.Row

    public let app: CoreApp
    let db: CoreDB
    public let docs: CoreDocs
    let ilock = NSRecursiveLock()
    func isync<T>(_ body: () throws -> T) rethrows -> T { ilock.lock(); defer { ilock.unlock() }; return try body() }

    private static let regLock = NSLock()
    private static var instances: [ObjectIdentifier: CoreSpeech] = [:]
    public static func shared(_ app: CoreApp) -> CoreSpeech {
        regLock.lock(); defer { regLock.unlock() }
        if let c = instances[ObjectIdentifier(app)] { return c }
        let c = CoreSpeech(app)
        instances[ObjectIdentifier(app)] = c
        return c
    }

    // ---------- 常数 ----------
    static let families = ["qwen3", "plus"]
    static let qwen3RogModel = "Qwen3-TTS-12Hz-1.7B-CustomVoice"
    static let langRule = "mandarin-v2"
    static let macChunkChars = 150
    static let speechRate: [String: Double] = ["qwen3": 3.0, "plus": 4.7]
    static let synthSpeed: [String: Double] = ["cloud": 3.0, "rog": 2.0, "mac-qwen3": 0.8]
    static let aheadSeconds = 600.0
    static let runawayFamilies: Set<String> = ["qwen3"]
    static let runawaySPW: [String: Double] = ["qwen3": 0.25]
    static let runawayMinS = 60.0, runawayFactor = 2.5
    static let maxSegments = 50000
    static let reNewName = DocsPy.Regex("^r([0-9a-f]{8})-([0-9a-f]{20})\\.wav\\z")
    // DEFAULT_CFG 里进入配方的键（其余的键这一组用不到）
    static let defaultCfg: [String: PJ] = [
        "qwen3_model": .str("mlx-community/Qwen3-TTS-12Hz-1.7B-CustomVoice-8bit"),
        "qwen3_instruct": .str("新聞播音員的播報風格：沉穩、專業、字正腔圓，語調平直，不帶個人情緒，語速適中。"),
        "qwen3_temperature": .float(0.35), "qwen3_seed": .null, "normalize_db": .int(-20),
        "cloud_instruction": .str("新聞播報的語氣，沉穩清晰，語速適中。"),
    ]

    // ---------- 别组还没搬的部分留的钩子 ----------
    // 缓存索引变了（CacheIndex.listeners）：reason 是 scan／written／forget／recipes／scripts／archive，info 照 Python 的关键字参数
    var indexListeners: [(_ reason: String, _ info: [String: Any]) -> Void] = []
    // 事件流的 coverage_changed（EventBus 还没搬）：哪几篇的音频进度要重算、重推
    var onCoverageChanged: ((_ docIds: [String]) -> Void)?
    // 调度器的重新计划走 CoreDocs.onPoke（docs.poke(reason, replanRog:)）

    // ---------- 状态 ----------
    // 配置文件（load_cfg：默认值上盖文件里的键；写了 null 就是 null）。只读；音频设置那一组改了提示词之后调用 setConfig。
    // 读和改都经 cfgGet、cfgPut（各线程都会来读：合成的线程、模型的工作、CoreApp.liveConfig），所以有自己的一把锁。
    // 每改一次都在锁里告诉 CoreApp（configChanged）：照配置算好记着的语音服务表作废
    private var cfg: [String: PJ] = [:]
    private let cfgLock = NSLock()
    // 配方：id → 家族、音色、设置
    struct Recipe { let id: String, family: String?; let voice: PJ; let settings: [(String, PJ)] }
    struct Current { let sig: String; let settings: [(String, PJ)]; var rids: [(voice: String, rid: String)] }
    private(set) var recipes: [String: Recipe] = [:]
    private var current: [String: Current] = [:]             // "家族\0来源" → 目前设置
    // 缓存索引
    struct FileRec {
        var name: String, bytes: Int64?, mtime: Double?
        var recipeId: String?, textHash: String?
        var seconds: Double?, offsets: String?, machine: String?, createdAt: String?, lastPlayed: String?
    }
    private(set) var files: [String: FileRec] = [:]
    private var fileOrder: [String] = []
    private(set) var texts: [String: (text: String, docId: String?)] = [:]      // 文件名 → (文字, doc_id)
    private var textOrder: [String] = []
    private(set) var rate: [String: Double] = CoreSpeech.speechRate            // 每秒音频的加权字数（实测）
    private var revision = 0
    var generation: Int { isync { revision } }
    private var scannedAt = 0.0
    private var dirMtime: Int64?
    private let readyCond = NSCondition()
    private var ready = false
    // 各通道的吞吐量（Throughput.v）：启动时从 meta.throughput 读；调度那一组量到新的值时改这里
    var throughput: [String: Double] = CoreSpeech.synthSpeed
    // 朗读稿的缓存（SpeechScripts.swift）
    var scriptCache: [String: SpeechSegments] = [:]
    var labelCache: [String: [String?]] = [:]
    var played: [String: Int] = [:]

    let cacheDir: String             // Python 的 CACHE

    private init(_ app: CoreApp) {
        self.app = app
        db = app.db
        docs = CoreDocs.shared(app)
        cacheDir = docs.dataPath("tts_cache")
        mkdir(cacheDir, 0o755)              // main()：CACHE.mkdir(parents=True, exist_ok=True)
        loadConfig()
        app.liveConfig = { [weak self] k in self?.cfgGet(k) ?? .null }
        // Throughput.__init__
        let saved = CoreDocs.jloadPJ(try? db.val("SELECT value FROM meta WHERE key='throughput'"))
        for (ch, d) in CoreSpeech.synthSpeed {
            var v = d
            switch saved?.get(ch) { case .float(let x)? where x != 0: v = x; case .int(let i)? where i != 0: v = Double(i); default: break }
            throughput[ch] = v
        }
        // RecipeBook.__init__
        try? recipesLoad()
        _ = try? recipesSync()
        // CacheIndex.__init__
        if let rows = try? db.all("SELECT * FROM files") {
            for r in rows {
                guard let name = r.str("name") else { continue }
                var f = FileRec(name: name, bytes: (r["bytes"] as? Int64), mtime: r.num("mtime"))
                if let m = CoreSpeech.reNewName.match(name) { f.recipeId = m[1]; f.textHash = m[2] }
                f.seconds = r.num("seconds"); f.offsets = r.str("offsets"); f.machine = r.str("machine"); f.createdAt = r.str("created_at"); f.lastPlayed = r.str("last_played")
                if files[name] == nil { fileOrder.append(name) }
                files[name] = f
            }
        }
        _ = try? scanFiles() // 构造时未对外发布，避免持有注册表锁再取文档锁
        // CacheIndex.start()：依已登记的朗读稿对上各文件的文字。服务放在后台线程做（Python 解析全部朗读稿要好几秒），
        // 这里只取 t 一栏、不到一秒，就地做完：建好之后的状态等于服务 ready 之后的状态，不会有一小段时间还在用默认的说话速度
        learnAll()
    }

    // ---------- 配置 ----------
    private func loadConfig() {
        var c = CoreSpeech.defaultCfg
        if let d = try? DocsPy.readBytes(app.dataDir.appendingPathComponent("tts_config.json").path), case .obj(let o)? = PJ.parse(d) { for (k, v) in o { c[k] = v } }
        cfgLock.lock(); cfg = c; app.configChanged(); cfgLock.unlock()
    }
    func cfgGet(_ k: String) -> PJ { cfgLock.lock(); defer { cfgLock.unlock() }; return cfg[k] ?? .null }
    // 只换内存里的值（服务商设置用；不重算语音设置）
    func cfgPut(_ k: String, _ v: PJ?) { cfgLock.lock(); cfg[k] = v; app.configChanged(); cfgLock.unlock() }
    // 配置在内存里改了（设置 › 音频改提示词）：换值并重算目前设置。回传目前设置有没有变。写回配置文件不在这里
    @discardableResult
    func setConfig(_ values: [String: Any], reason: String) throws -> Bool {
        for (k, v) in values { cfgPut(k, PJ.from(v)) }
        return try recipesSync(reason)
    }

    // ---------- 声音目录 ----------
    func voiceFamily(_ voice: String?) -> String? { SpeechCatalog.voiceFamily(app, voice) }
    func familySources(_ family: String) -> [String] { docs.familySources(family) }
    // family_voices：plus 是现用语音服务商的声音
    func familyVoices(_ family: String) -> [String] { family == "qwen3" ? SpeechCatalog.qwen3Voices : SpeechCatalog.service(app).voices }
    // 家族给人看的名字（FAMILY_SHORT）：plus 是现用语音服务商的名字
    func familyLabel(_ family: String) -> String { family == "plus" ? SpeechCatalog.service(app).name : family == "qwen3" ? "Qwen3" : family }
    // default_source：preferred 兼容就用它，否则 qwen3 是 mac、其余是该家族的第一个
    func defaultSource(_ voice: String, preferred: String? = nil) -> String {
        let fam = voiceFamily(voice) ?? "qwen3"
        let srcs = familySources(fam)
        if let p = preferred, srcs.contains(where: { DocsPy.same($0, p) }) { return p }
        return fam == "qwen3" ? "mac" : srcs[0]
    }
    // channel_of：这个家族、这个来源由哪条通道合成
    static func channelOf(_ family: String, _ source: String) -> String { family == "plus" ? "cloud" : (source == "rog" ? "rog" : "mac-qwen3") }
    // Throughput.speed
    func throughputSpeed(_ channel: String) -> Double {
        if let v = isync({ throughput[channel] }), v != 0 { return v }
        return CoreSpeech.synthSpeed[channel] ?? 1.0
    }

    // ---------- 哈希 ----------
    // _h8：范式 JSON（键按码位排序、没有空白、非 ASCII 原样）的 sha1 前 8 码
    static func h8(_ v: PJ) -> String { String(DocsPy.sha1Hex(v.dumps(compact: true, sortKeys: true)).prefix(8)) }
    // text_hash：sha1(文字的 UTF-8 字节) 前 20 码；文字不做任何处理
    static func textHash(_ text: String) -> String { String(DocsPy.sha1Hex(text).prefix(20)) }
    // task_key：调度器的去重键
    static func taskKey(_ family: String, _ voice: String, _ source: String, _ text: String) -> String { "\(family):\(voice)@\(source):\(textHash(text))" }
    // 这个配方、这段文字的文件名
    static func fileName(recipe: String, text: String) -> String { "r\(recipe)-\(textHash(text)).wav" }
    // is_runaway：长度异常（疑似生成失控，D17）
    static func isRunaway(_ family: String, _ seconds: Double?, _ text: String) -> Bool {
        guard runawayFamilies.contains(family), let s = seconds, s != 0, s > runawayMinS else { return false }
        return s > runawayFactor * max(DocsMD.weight(text), 1.0) * (runawaySPW[family] ?? 0)
    }

    // ---------- 配方（RecipeBook）----------
    // source_model
    func sourceModel(_ source: String) -> PJ {
        if source == "rog" { return .str(CoreSpeech.qwen3RogModel) }
        if source == "mac" { let m = cfgGet("qwen3_model"); return m.truthy ? m : CoreSpeech.defaultCfg["qwen3_model"]! }
        return .str(SpeechCatalog.service(app).modelTag)
    }
    // recipe_settings：一个家族、一个来源的配方设置（不含音色）。键的顺序照 Python（写进 recipes.params 的顺序）
    func recipeSettings(_ family: String, _ source: String) -> [(String, PJ)] {
        let post = PJ.str("t2|N" + cfgGet("normalize_db").pyStr)
        func orEmpty(_ k: String) -> PJ { let v = cfgGet(k); return v.truthy ? v : .str("") }
        if family == "qwen3" {
            var st: [(String, PJ)] = [("model", sourceModel(source)), ("text", .str("t2s")), ("instruct", orEmpty("qwen3_instruct")), ("lang_rule", .str(CoreSpeech.langRule)),
                                      ("temperature", cfgGet("qwen3_temperature")), ("seed", cfgGet("qwen3_seed")), ("post", post)]
            if source == "mac" { st.append(("chunk", .int(CoreSpeech.macChunkChars))) }
            return st
        }
        return [("model", sourceModel(source)), ("instruction", orEmpty("cloud_instruction")), ("lang_rule", .str(CoreSpeech.langRule)), ("post", post)]
    }
    private static func merged(_ head: [(String, PJ)], _ settings: [(String, PJ)]) -> PJ {
        var o = head
        for (k, v) in settings { SpeechPy.put(&o, k, v) }
        return .obj(o)
    }
    static func settingsSig(_ family: String, _ settings: [(String, PJ)]) -> String { h8(merged([("family", .str(family))], settings)) }
    static func recipeIdOf(_ family: String, _ voice: String, _ settings: [(String, PJ)]) -> String { h8(merged([("family", .str(family)), ("voice", .str(voice))], settings)) }
    private static func recipeParams(_ family: String, _ voice: String, _ settings: [(String, PJ)]) -> String {
        merged([("family", .str(family)), ("voice", .str(voice))], settings).dumps(compact: true)
    }

    private func recipesLoad() throws {
        var out: [String: Recipe] = [:]
        for r in try db.all("SELECT id, family, params FROM recipes") {
            guard let id = r.str("id") else { continue }
            var voice = PJ.null, settings: [(String, PJ)] = []
            if case .obj(let o)? = CoreDocs.jloadPJ(r["params"]) {
                for (k, v) in o {
                    if k == "voice" { voice = v } else if k != "family" { SpeechPy.put(&settings, k, v) }
                }
            }
            out[id] = Recipe(id: id, family: r.str("family"), voice: voice, settings: settings)
        }
        recipes = out
    }
    // RecipeBook.sync：重算目前设置，把新的配方写进 recipes。目前设置变了就通知缓存索引。回传有没有变
    @discardableResult
    func recipesSync(_ reason: String = "启动") throws -> Bool {
        var cur: [String: Current] = [:], order: [String] = [], rows: [[Any?]] = []
        for fam in CoreSpeech.families {
            for src in familySources(fam) {
                let st = recipeSettings(fam, src)
                let rids = familyVoices(fam).map { (voice: $0, rid: CoreSpeech.recipeIdOf(fam, $0, st)) }
                let key = fam + "\u{0}" + src
                cur[key] = Current(sig: CoreSpeech.settingsSig(fam, st), settings: st, rids: rids)
                order.append(key)
                for (v, rid) in rids where recipes[rid] == nil { rows.append([rid, fam, CoreSpeech.recipeParams(fam, v, st)]) }
            }
        }
        let changed: [String] = try isync {
            if !rows.isEmpty {
                try db.tx { for r in rows { try db.run("INSERT OR IGNORE INTO recipes(id, family, params) VALUES(?,?,?)", r) } }
                try recipesLoad()
            }
            var fams: Set<String> = []
            if !current.isEmpty { for k in order where current[k]?.sig != cur[k]?.sig { fams.insert(String(k.split(separator: "\u{0}")[0])) } }
            current = cur
            return DocsPy.sorted(Array(fams))
        }
        if !changed.isEmpty { indexChanged("recipes") }
        return !changed.isEmpty
    }
    private func currentOf(_ family: String, _ source: String) throws -> Current {
        guard let c = isync({ current[family + "\u{0}" + source] }) else { throw docsServerError("('\(family)', '\(source)')") }      // Python：KeyError
        return c
    }
    // RecipeBook.current_rids：这个家族、这个来源下各音色的配方 id
    func currentRids(_ family: String, _ source: String) throws -> [String: String] {
        var out: [String: String] = [:]
        for (v, rid) in try currentOf(family, source).rids { out[v] = rid }
        return out
    }
    // RecipeBook.current_recipe_ids：目前设置的全部配方 id
    func currentRecipeIDs() -> Set<String> { isync { Set(current.values.flatMap { $0.rids.map { $0.rid } }) } }
    // RecipeBook.current_recipe：（家族、音色、来源）目前的配方 id；不在目录里的音色照目前设置补一列
    func currentRecipe(_ family: String, _ voice: String, _ source: String) throws -> String {
        let cur = try currentOf(family, source)
        if let hit = cur.rids.first(where: { DocsPy.same($0.voice, voice) }) { return hit.rid }
        let rid = CoreSpeech.recipeIdOf(family, voice, cur.settings)
        try isync {
            if recipes[rid] == nil {
                try db.tx { try db.run("INSERT OR IGNORE INTO recipes(id, family, params) VALUES(?,?,?)", [rid, family, CoreSpeech.recipeParams(family, voice, cur.settings)]) }
                try recipesLoad()
            }
        }
        return rid
    }
    // 一家语音服务在现有提示词与音量设置下、它各个声音的配方 id（现用的那一家算出来就是目前配方）。
    // 配方里只有 model 跟着服务商变，所以切走再切回，原来的音频文件名对得上。
    // settings：换一份云端家族的设置来算（改语气提示词之前，预告各家在新提示词下的配方）
    func recipeIDs(of s: SpeechService, settings: [(String, PJ)]? = nil) -> Set<String> {
        var st = settings ?? recipeSettings("plus", "cloud")
        SpeechPy.put(&st, "model", .str(s.modelTag))
        return Set(s.voices.map { CoreSpeech.recipeIdOf("plus", $0, st) })
    }
    func recipe(_ rid: String) -> Recipe? { isync { recipes[rid] } }
    func recipeFamily(_ rid: String?) -> String? { rid.flatMap { r in isync { recipes[r]?.family } } }

    // ---------- 缓存索引（CacheIndex）----------
    func cachePath(_ name: String) -> String { cacheDir + "/" + name }
    func isIndexed(_ name: String) -> Bool { isync { files[name] != nil } }
    func fileRecord(_ name: String) -> FileRec? { isync { files[name] } }
    var fileRecords: [FileRec] { isync { fileOrder.compactMap { files[$0] } } }

    // CacheIndex.changed：修订号加一、通知。后半是 App._index_changed：音频进度要重推，文件少了就让调度器重新计划
    func indexChanged(_ reason: String, _ info: [String: Any] = [:]) {
        isync { revision += 1 }
        for cb in indexListeners { cb(reason, info) }
        if reason == "written" { return }
        if let push = onCoverageChanged {
            var ids = (info["docs"] as? [String]) ?? []
            if ids.isEmpty {
                ids = (docs.current.map { [$0] } ?? []) + ((try? db.all("SELECT id FROM docs WHERE queued=1"))?.compactMap { $0.str("id") } ?? [])
            }
            push(ids)
        }
        if ["scan", "forget", "archive", "recipes"].contains(reason) { docs.poke(reason) }
    }

    // CacheIndex._record
    private func record(_ name: String, _ size: Int64, _ mtime: Double, _ prev: FileRec? = nil) -> FileRec {
        var rec = FileRec(name: name, bytes: size, mtime: mtime)
        if let m = CoreSpeech.reNewName.match(name) {
            rec.recipeId = m[1]; rec.textHash = m[2]
            if let p = prev { rec.machine = p.machine; rec.createdAt = p.createdAt; rec.lastPlayed = p.lastPlayed }
        }
        if DocsPy.hasSuffix(name, ".wav") { rec.seconds = SpeechWav.seconds(cachePath(name)) }
        return rec
    }
    // CacheIndex._persist
    private func persist(_ recs: [FileRec], removed: [String] = []) throws {
        if recs.isEmpty && removed.isEmpty { return }
        try db.tx {
            for r in recs {
                try db.run("INSERT INTO files(name, bytes, mtime, recipe_id, text_hash, seconds, offsets, machine, created_at, last_played) VALUES(?,?,?,?,?,?,?,?,?,?) "
                           + "ON CONFLICT(name) DO UPDATE SET bytes=excluded.bytes, mtime=excluded.mtime, recipe_id=excluded.recipe_id, text_hash=excluded.text_hash, "
                           + "seconds=excluded.seconds, offsets=excluded.offsets, machine=excluded.machine, created_at=excluded.created_at, last_played=excluded.last_played",
                           [r.name, r.bytes, r.mtime, r.recipeId, r.textHash, r.seconds, r.offsets, r.machine, r.createdAt, r.lastPlayed])
            }
            for n in removed { try db.run("DELETE FROM files WHERE name=?", [n]) }
        }
    }
    private func cacheDirMtime() -> Int64? {
        var s = stat()
        guard stat(cacheDir, &s) == 0 else { return nil }
        return Int64(s.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(s.st_mtimespec.tv_nsec)
    }
    // CacheIndex.fresh：读索引前调用。文件夹的修改时间变了，或超过 maxAge 秒没扫描，就先和文件夹同步
    func indexFresh(maxAge: Double = 60.0) throws {
        let (at, mt) = isync { (scannedAt, dirMtime) }
        if cacheDirMtime() != mt || Date().timeIntervalSince1970 - at > maxAge { try indexScan() }
    }
    // TMP_NAME_RE：^\..+\.tmp$（写到一半的暂存文件，不登记）
    private static func isTmpName(_ n: String) -> Bool {
        let a = Array(n.utf8)
        return a.count >= 6 && a[0] == 0x2E && DocsPy.hasSuffix(n, ".tmp") && !a.dropLast().contains(0x0A)
    }
    // CacheIndex.scan：和文件夹同步。新文件、改过的文件重新登记，不见的文件移除。回传 (变动数, 移除数)
    @discardableResult
    func indexScan() throws -> (changed: Int, removed: Int) {
        // 后台封存也会单独扫描。与写入的最后一步互斥，避免用旧的目录快照覆盖新索引。
        try docs.sync { try scanFiles() }
    }
    private func scanFiles() throws -> (changed: Int, removed: Int) {
        isync { scannedAt = Date().timeIntervalSince1970; dirMtime = cacheDirMtime() }
        var seen: [(String, Int64, Double)] = [], seenNames: Set<String> = []
        for name in DocsPy.listDir(cacheDir) ?? [] {
            guard let st = DocsPy.lst(cachePath(name)), st.isFile, !CoreSpeech.isTmpName(name) else { continue }
            seen.append((name, st.size, st.mtime)); seenNames.insert(name)
        }
        let (nc, nr): (Int, Int) = try isync {
            var changed: [FileRec] = []
            for (name, size, mt) in seen {
                let f = files[name]
                if let f, f.bytes == size, f.mtime == mt { continue }
                let rec = record(name, size, mt, f)
                if f == nil { fileOrder.append(name) }
                files[name] = rec
                changed.append(rec)
            }
            let removed = fileOrder.filter { !seenNames.contains($0) && !DocsPy.exists(cachePath($0)) }
            if !removed.isEmpty {
                let gone = Set(removed)
                for n in removed { files[n] = nil; texts[n] = nil }
                fileOrder.removeAll { gone.contains($0) }
                textOrder.removeAll { gone.contains($0) }
            }
            try persist(changed, removed: removed)
            return (changed.count, removed.count)
        }
        if nc > 0 || nr > 0 { indexChanged("scan", ["changed": nc, "removed": nr]) }
        return (nc, nr)
    }
    // CacheIndex.note_written：合成完成、文件已写进缓存文件夹：登记出处（机器）与句界偏移，并记进内存里的索引
    @discardableResult
    func noteWritten(_ name: String, machine: String?, offsets: [Double]? = nil, text: String? = nil, docId: String? = nil) throws -> FileRec {
        guard let st = DocsPy.st(cachePath(name)) else { throw DocsOSError(code: ENOENT, path: cachePath(name)) }
        var rec = record(name, st.size, st.mtime)
        rec.machine = machine; rec.createdAt = CoreTime.nowISO()
        rec.offsets = (offsets?.isEmpty ?? true) ? nil : PJ.arr(offsets!.map { .float($0) }).dumps(compact: true)
        try isync {
            if files[name] == nil { fileOrder.append(name) }
            files[name] = rec
            if let text {
                if texts[name] == nil { textOrder.append(name) }
                texts[name] = (text, docId)
            }
            try persist([rec])
        }
        indexChanged("written", ["name": name])
        return rec
    }
    // CacheIndex.forget：这个文件不在了，从索引移除
    func indexForget(_ name: String) throws {
        try isync {
            if files[name] != nil {
                files[name] = nil; fileOrder.removeAll { $0 == name }
                texts[name] = nil; textOrder.removeAll { $0 == name }
                try persist([], removed: [name])
            }
        }
        indexChanged("forget", ["name": name])
    }
    // CacheIndex.resolve：播放、音频进度、重做、调度共用的唯一判断。目前配方的那个文件在不在、长度正不正常
    func resolve(_ text: String, _ family: String, _ voice: String, _ source: String) throws -> SpeechResolution {
        let cur = try currentRecipe(family, voice, source)
        return resolve(text, family, voice, source, recipe: cur, hash: CoreSpeech.textHash(text))
    }
    // 配方 id 与文字哈希已经算好时（一篇几百段连着算）
    func resolve(_ text: String, _ family: String, _ voice: String, _ source: String, recipe cur: String, hash: String) -> SpeechResolution {
        let name = "r\(cur)-\(hash).wav"
        var res = SpeechResolution(text: text, family: family, voice: voice, source: source, recipeId: cur, writeName: name)
        if let f = isync({ files[name] }) {
            let suspect = CoreSpeech.isRunaway(family, f.seconds, text)
            res.name = name; res.usable = !suspect; res.suspect = suspect
            res.seconds = f.seconds; res.machine = f.machine
        }
        return res
    }
    // CacheIndex.touch_played：播放位置到了这个文件，记下 last_played
    func touchPlayed(_ name: String) throws {
        try isync {
            guard files[name] != nil else { return }
            let now = CoreTime.nowISO()
            files[name]?.lastPlayed = now
            try db.tx { try db.run("UPDATE files SET last_played=? WHERE name=?", [now, name]) }
        }
    }
    // CacheIndex.playable：resolve 加上确认文件还在；不在就从索引移除再判断一次
    func playable(_ text: String, _ family: String, _ voice: String, _ source: String) throws -> SpeechResolution {
        var res = try resolve(text, family, voice, source)
        if let n = res.name, !DocsPy.exists(cachePath(n)) {
            try indexForget(n)
            res = try resolve(text, family, voice, source)
        }
        return res
    }
    // CacheIndex.offsets：这个音频文件里各句的起点（秒）。回 NSNull／[]／[小数]；没有记录的第一次要用时从音频算出并记进索引
    func offsets(_ name: String, _ sentences: [String]?) throws -> Any {
        guard let f = isync({ files[name] }) else { return NSNull() }
        if let o = f.offsets, !o.isEmpty { return CoreDocs.jload(o) }
        guard let sentences, sentences.count >= 2 else { return [Any]() }
        guard let d = try? DocsPy.readBytes(cachePath(name)), let audio = SpeechWav.samples(d) else { return NSNull() }
        let offs = SpeechWav.segmentOffsets(audio, sentences)
        try isync {
            guard var g = files[name] else { return }
            g.offsets = PJ.arr(offs.map { .float($0) }).dumps(compact: true)
            files[name] = g
            try persist([g])
        }
        return offs
    }

    // --- 文件的文字（依已登记的朗读稿）---
    // CacheIndex._learn：byHash＝文字哈希 →（文字, doc_id）。full＝全部重算
    private func learn(_ byHash: [String: (String, String?)], full: Bool) {
        isync {
            if full { texts = [:]; textOrder = [] }
            for name in fileOrder {
                guard let h = files[name]?.textHash, let hit = byHash[h] else { continue }
                if texts[name] == nil { textOrder.append(name) }
                texts[name] = hit
            }
            // _update_rate：每个家族对上文字的音频满 120 秒就用实测的说话速度
            var acc: [String: (Double, Double)] = [:], order: [String] = []
            for name in textOrder {
                guard let t = texts[name], let f = files[name], let fam = f.recipeId.flatMap({ recipes[$0]?.family }), let s = f.seconds, s != 0 else { continue }
                if acc[fam] == nil { order.append(fam); acc[fam] = (0, 0) }
                acc[fam]!.0 += DocsMD.weight(t.text); acc[fam]!.1 += s
            }
            for fam in order { if let (w, s) = acc[fam], s >= 120 { rate[fam] = SpeechPy.round(w / s, 3) } }
        }
    }
    // {家族: {文字: doc_id}}（家族与文字都照先后）→ 文字哈希的对照表，先出现的算数
    private static func byHash(_ texts: [(family: String, items: [(text: String, docId: String?)])]) -> [String: (String, String?)] {
        var out: [String: (String, String?)] = [:]
        for (_, items) in texts { for (t, d) in items { let h = textHash(t); if out[h] == nil { out[h] = (t, d) } } }
        return out
    }
    // CacheIndex.learn_all：全部重算（启动时、重建索引时）
    func learnAll() {
        // 索引里一个文件都没有时没有东西可以对：结果和照算一样（texts 是空的、说话速度不变），省下解析全部朗读稿
        if isync({ files.isEmpty }) { learn([:], full: true) }
        else if let all = try? scriptsAllTexts() { learn(CoreSpeech.byHash(all), full: true) }
        readyCond.lock(); ready = true; readyCond.broadcast(); readyCond.unlock()
    }
    private func waitReady(_ seconds: Double) {
        let until = Date().addingTimeInterval(seconds)
        readyCond.lock()
        while !ready { if !readyCond.wait(until: until) { break } }
        readyCond.unlock()
    }
    // CacheIndex.learn_texts：新登记的朗读稿，只用它们的文字补上
    func learnTexts(_ texts: [(family: String, items: [(text: String, docId: String?)])]) {
        waitReady(120)
        learn(CoreSpeech.byHash(texts), full: false)
    }
    // CacheIndex.rebuild：整份重建。清掉索引、重新扫描文件夹、依已登记的朗读稿重新对照文字
    @discardableResult
    func indexRebuild() throws -> Int {
        try isync {
            try db.tx { try db.run("DELETE FROM files") }
            files = [:]; fileOrder = []; texts = [:]; textOrder = []
        }
        readyCond.lock(); ready = false; readyCond.unlock()
        try indexScan()
        learnAll()
        let n = isync { files.count }
        try docs.event("audio", "重建音频缓存索引：\(n) 个文件")
        return n
    }

    // ---------- App.touch_played：播放位置到了哪个语音片段，记下那个文件的 last_played（同一段只记一次）----------
    func touchPlayedDoc(_ docId: String) throws {
        guard let doc = try docs.get(docId), let voice = doc.str("voice"), let fam = voiceFamily(voice),
              let rec = try scriptActive(doc, fam), !rec.segs.isEmpty else { return }
        let (k, _) = try docs.coverageStart(doc, rec.segs.dicts)
        if played[docId] == k { return }
        played[docId] = k
        guard k >= 0, k < rec.segs.count else { throw docsServerError("list index out of range") }
        let r = try resolve(rec.segs.texts[k], fam, DocsPy.partition(voice, ":").2, doc.str("source") ?? "")
        if let n = r.name, r.usable { try touchPlayed(n) }
    }
}
