import Foundation
#if canImport(Darwin)
import Darwin
#endif

// 音频设置与音频库：照 tts_server.py 的 AudioSettings，以及 CacheIndex 里它用到的 library、_unused、_summary、archive、_archive_readme，
// 和 archive_base／archive_dir／archive_move、save_cfg、_mb。
// 一个 CoreApp 对应一个 CoreAudio（CoreAudio.shared(app)）。配方、缓存索引本身在 CoreSpeech（SpeechCore.swift），这里只读它的状态；
// 改提示词时经 CoreSpeech.setConfig 重算配方，封存移走文件之后经 CoreSpeech.indexScan 把它们从索引拿掉。
// 锁：接口处理函数先拿 CoreDocs 的锁（docs.sync），对应 Python 的 AudioSettings.lock 与 _ARCHIVE_LOCK。
public final class CoreAudio: @unchecked Sendable {
    public let app: CoreApp
    let db: CoreDB
    let docs: CoreDocs
    let speech: CoreSpeech

    private static let regLock = NSLock()
    private static var instances: [ObjectIdentifier: CoreAudio] = [:]
    public static func shared(_ app: CoreApp) -> CoreAudio {
        regLock.lock(); defer { regLock.unlock() }
        if let c = instances[ObjectIdentifier(app)] { return c }
        let c = CoreAudio(app)
        instances[ObjectIdentifier(app)] = c
        return c
    }

    // ---------- 常数 ----------
    static let audioLockLine = "中文用普通话朗读。"
    // 全域语气提示词：(家族, 配置文件的键, 配方里的键)，顺序照 Python 的 PROMPT_KEYS
    static let prompts: [(family: String, key: String, setting: String)] = [("qwen3", "qwen3_instruct", "instruct"), ("plus", "cloud_instruction", "instruction")]
    static let promptLimit = 500
    static let archivePrefix = "文献阅读器_封存音频_"
    static let archiveKeepDays = 7
    static let archiveLabels = ["unused": "未使用的音频"]
    static let archiveReasons = ["superseded": "合成设置已经改了（例如改了语气提示词）", "unreferenced": "文字不在任何文档的朗读内容里",
                                 "runaway": "长度异常（疑似生成失控）", "foreign": "文件名不是现在的格式"]
    static let archiveReadme = "说明.txt", archiveManifest = "清单.csv"
    static let reControl = DocsPy.Regex("[\\x00-\\x09\\x0b-\\x1f\\x7f]")
    // DEFAULT_CFG：整份，键的顺序照 Python（写回配置文件时的顺序）
    // （写成计算属性：这个文件排在 DocsPy.swift 前面编译，PJ 的元组数组做成 static let 时编译器报 circular reference）
    static var defaultCfg: [(String, PJ)] { [
        ("port", .int(8767)),
        ("ask_model", .str("deepseek-flash")),
        ("ask_base", .str("https://api.deepseek.com")),
        ("ask_context_tokens", .int(1000000)),
        ("ask_max_tokens", .int(8000)),
        ("qwen3_model", .str("mlx-community/Qwen3-TTS-12Hz-1.7B-CustomVoice-8bit")),
        ("qwen3_instruct", .str("新聞播音員的播報風格：沉穩、專業、字正腔圓，語調平直，不帶個人情緒，語速適中。")),
        ("qwen3_temperature", .float(0.35)),
        ("qwen3_seed", .null),
        ("normalize_db", .int(-20)),
        ("remote_tts", .str("")),
        ("remote_ssh", .str("")),
        ("remote_ssh_key", .str("")),
        ("remote_task", .str("PaperTTS")),
        ("remote_deploy_path", .str("")),
        ("cloud_region", .str("intl")),
        ("cloud_base_url", .str("")),
        ("cloud_model", .str("qwen-audio-3.0-tts-plus")),
        ("cloud_voice", .str("stella")),
        ("cloud_instruction", .str("新聞播報的語氣，沉穩清晰，語速適中。")),
        ("rog_enabled", .null),
        ("library_dirs", .arr([])),
        ("paper_library_root", .str("")),
        ("idle_exit_minutes", .int(20)),
    ] }

    // ---------- 别组还没搬的部分留的钩子 ----------
    // Scheduler.clear_runaway_backoff：真的封存了文件之后，之前因为一再生成失控而暂停自动重做的语音片段重新照常重做。
    // （它后半的 poke("archive") 这里已经叫了 CoreDocs.poke，调度那一组只要清自己的 failed 表）
    public var onClearRunawayBackoff: (() -> Void)?
    // 封存移走了几个文件。索引那边收到的通知是 scan（见 archive 里的说明），要分辨「封存」的接这里
    public var onArchived: ((_ moved: Int) -> Void)?

    // ---------- 状态 ----------
    // 整份配置（load_cfg：默认值上盖文件里的键，键的顺序是默认值的顺序、文件里多出来的排在后面）。启动时读一次，之后只在内存里改、整份写回
    private var cfg: [(String, PJ)]
    let cfgPath: String

    private init(_ app: CoreApp) {
        self.app = app
        db = app.db
        docs = CoreDocs.shared(app)
        speech = CoreSpeech.shared(app)
        cfgPath = app.dataDir.appendingPathComponent("tts_config.json").path
        var c = CoreAudio.defaultCfg
        if let d = try? DocsPy.readBytes(cfgPath), case .obj(let o)? = PJ.parse(d) { for (k, v) in o { SpeechPy.put(&c, k, v) } }
        cfg = c
    }

    // ---------- 配置文件 ----------
    // json.dumps(v, ensure_ascii=False, indent=2)
    static func dumpsIndented(_ v: PJ, _ level: Int = 0) -> String {
        let pad = String(repeating: "  ", count: level + 1), end = String(repeating: "  ", count: level)
        switch v {
        case .arr(let a):
            if a.isEmpty { return "[]" }
            return "[\n" + a.map { pad + dumpsIndented($0, level + 1) }.joined(separator: ",\n") + "\n" + end + "]"
        case .obj(let o):
            // 重复的键：Python 的字典只留一个（位置是第一次出现的，值是最后一次的）
            var uniq: [(String, PJ)] = []
            for (k, x) in o { SpeechPy.put(&uniq, k, x) }
            if uniq.isEmpty { return "{}" }
            return "{\n" + uniq.map { pad + PJ.str($0.0).dumps() + ": " + dumpsIndented($0.1, level + 1) }.joined(separator: ",\n") + "\n" + end + "}"
        default:
            return v.dumps()
        }
    }
    // save_cfg：整份写回 tts_config.json。写不进去只是不写（Python 记一条警告），不报错，回假。
    // Python 的 --port 覆盖不写进文件；内核没有这个覆盖，port 就是文件里（或默认）的值，结果相同
    // 服务商设置改配置：这里是唯一写配置文件的地方，所以经过这里，免得两份内存互相盖掉。nil＝删掉这一项。
    // 回文件写成了没有（内存里的值一定已经改了）。多数调用的一方不看它；切换语音服务要看：配置没存下就不能接着改数据库（SpeechProviders.apply）
    @discardableResult
    func putConfig(_ pairs: [(String, PJ?)]) -> Bool {
        for (k, v) in pairs {
            if let v { SpeechPy.put(&cfg, k, v) } else { cfg.removeAll { $0.0 == k } }
            speech.cfgPut(k, v)
        }
        return saveCfg()
    }
    @discardableResult
    private func saveCfg() -> Bool {
        let text = CoreAudio.dumpsIndented(.obj(cfg))
        let fd = open(cfgPath, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        let bytes = Array(text.utf8)
        var done = 0
        while done < bytes.count {
            let n = bytes[done...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if n <= 0 { if errno == EINTR { continue }; return false }
            done += n
        }
        return true
    }

    // ---------- 小工具 ----------
    // cfg.get(key) or ""
    private func promptNow(_ key: String) -> PJ { let v = speech.cfgGet(key); return v.truthy ? v : .str("") }
    // _mb
    static func mb(_ n: Int64) -> String {
        let d = Double(n)
        return d >= 1e9 ? String(format: "%.2f GB", d / 1e9) : String(format: "%.0f MB", d / 1e6)
    }
    private static func local(_ date: Date, _ format: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = .current; f.calendar = Calendar(identifier: .gregorian)
        f.dateFormat = format
        return f.string(from: date)
    }
    // (now.astimezone() - timedelta(days=N)).isoformat(timespec="seconds")：时区偏移用「现在」的，不是那一天的
    static func keepAfter(_ now: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = TimeZone(secondsFromGMT: TimeZone.current.secondsFromGMT(for: now)) ?? .current
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ssxxx"
        return f.string(from: now.addingTimeInterval(-Double(archiveKeepDays) * 86400))
    }
    // sum(f.get("seconds") or 0 …) 再 round(…, 1)：一个有长度的都没有时是整数 0
    static func secondsSum(_ xs: [Double?]) -> Any {
        let real = xs.compactMap { $0 }.filter { $0 != 0 }
        if real.isEmpty { return 0 }
        return SpeechPy.round(SpeechPy.sum(real), 1)
    }
    private static func bytesSum(_ fs: [CoreSpeech.FileRec]) -> Int64 { fs.reduce(Int64(0)) { $0 + ($1.bytes ?? 0) } }

    // ---------- 封存的位置 ----------
    // archive_base：READER_ARCHIVE_DIR 可以改；开发实例放在自己的数据文件夹里（dev-archive），不写进用户的「下载」
    func archiveBase() -> String {
        if !PreviewServices.previewBundle, let env = ProcessInfo.processInfo.environment["READER_ARCHIVE_DIR"], !env.isEmpty {
            var p = DocsPy.expandUser(env)                    // Path(env).expanduser()：结尾的斜线不留
            while p.count > 1, p.hasSuffix("/") { p.removeLast() }
            return p
        }
        if docs.dev { return docs.dataPath("dev-archive") }
        return DocsPy.home() + "/Downloads"
    }
    // archive_dir
    func archiveDir(_ now: Date = Date()) -> String { archiveBase() + "/" + CoreAudio.archivePrefix + CoreAudio.local(now, "yyyyMMdd") }

    // ---------- 音频库（CacheIndex.library ＋ AudioSettings.view）----------
    // AudioSettings.prompts
    func promptsView() -> [String: Any] {
        var out: [String: Any] = [:]
        for p in CoreAudio.prompts { out[p.key] = promptNow(p.key).any }
        return out
    }
    // 备用的语音服务商：已登记而不是现用的那几家。默认只有内建的 DeepSeek 一家，是空的
    private func spareServices() -> [SpeechService] {
        let active = SpeechCatalog.service(app).provider.id
        return SpeechCatalog.registered(app).filter { $0.provider.id != active }
    }
    // CacheIndex._unused：未使用的音频 [(文件名, 原因)]（照索引里的先后）。用得到的音频＝目前设置的配方、文字在已登记的朗读稿里、长度正常。
    // 最近 archiveKeepDays 天播放过的不算；不是 .wav 的文件不动。
    // 别的已登记语音服务商在现有提示词与音量设置下的配方算备用（切回那一家就直接可用），它们的音频不列进来；默认只有 DeepSeek 一家，没有备用的
    func unused(_ now: Date = Date()) throws -> [(name: String, why: String)] {
        let cur = speech.currentRecipeIDs()
        let spare = spareServices().reduce(into: Set<String>()) { $0.formUnion(speech.recipeIDs(of: $1)) }
        var refs: [String: Set<String>] = [:]
        for (fam, items) in try speech.scriptsAllTexts() { refs[fam] = Set(items.map { CoreSpeech.textHash($0.text) }) }
        let keep = CoreAudio.keepAfter(now)
        let texts = speech.isync { speech.texts }
        var out: [(String, String)] = []
        for f in speech.fileRecords {
            if !DocsPy.hasSuffix(f.name, ".wav") || !DocsPy.less(f.lastPlayed ?? "", keep) { continue }
            let why: String
            if let rid = f.recipeId, !rid.isEmpty {
                let fam = speech.recipeFamily(rid)
                if !cur.contains(rid) { if spare.contains(rid) { continue }; why = "superseded" }
                else if !(f.textHash.map { h in fam.flatMap { refs[$0] }?.contains(h) ?? false } ?? false) { why = "unreferenced" }
                else if let t = texts[f.name], CoreSpeech.isRunaway(fam ?? "", f.seconds, t.text) { why = "runaway" }
                else { continue }
            } else { why = "foreign" }
            out.append((f.name, why))
        }
        return out
    }
    // CacheIndex._summary
    private func summary(_ plan: [(name: String, why: String)]) -> [String: Any] {
        let fs = plan.compactMap { speech.fileRecord($0.name) }
        let t: [String: Any] = ["files": plan.count, "bytes": CoreAudio.bytesSum(fs), "seconds": CoreAudio.secondsSum(fs.map { $0.seconds })]
        return ["categories": ["unused": t], "total": t]
    }
    // CacheIndex.library：音频文件夹与总量、各家族目前设置的音频、未使用的音频（封存的 dry-run）
    func library() throws -> [String: Any] {
        try speech.indexScan()
        let cur = speech.currentRecipeIDs()
        let files = speech.fileRecords
        let other = files.filter { !DocsPy.hasSuffix($0.name, ".wav") }
        var fams: [[String: Any]] = []
        for fam in CoreSpeech.families {
            let fs = files.filter { f in f.recipeId.map { cur.contains($0) && speech.recipeFamily($0) == fam } ?? false }
            fams.append(["family": fam, "family_name": speech.familyLabel(fam), "files": fs.count, "bytes": CoreAudio.bytesSum(fs),
                         "seconds": CoreAudio.secondsSum(fs.map { $0.seconds })])
        }
        var archive = summary(try unused())
        archive["dest"] = archiveDir(); archive["labels"] = CoreAudio.archiveLabels; archive["keep_days"] = CoreAudio.archiveKeepDays
        return [
            "folder": speech.cacheDir, "total": ["files": files.count, "bytes": CoreAudio.bytesSum(files)], "families": fams,
            "other": ["files": other.count, "bytes": CoreAudio.bytesSum(other)],
            "archive": archive, "lock_line": CoreAudio.audioLockLine, "scripts": try speech.scriptsStats(), "generation": speech.generation,
        ]
    }
    // AudioSettings.view（GET /audio-library）
    func view() throws -> [String: Any] {
        var out = try library()
        out["prompts"] = promptsView()
        out["prompt_limit"] = CoreAudio.promptLimit
        var defaults: [String: Any] = [:]
        for p in CoreAudio.prompts { defaults[p.key] = CoreAudio.defaultCfg.first { $0.0 == p.key }?.1.any ?? "" }
        out["prompt_defaults"] = defaults
        return out
    }

    // ---------- 全域语气提示词（AudioSettings）----------
    // _changes：请求里和现在不同的提示词 [(家族, 配置文件的键, 新的值)]。前后空白不算，换行统一成 \n
    private func changes(_ body: PJ) throws -> [(family: String, key: String, value: String)] {
        var out: [(String, String, String)] = []
        for p in CoreAudio.prompts {
            guard let raw = body[p.key] else { continue }
            guard case .str(let s) = raw else { throw ApiError(400, "\(p.key) 必须是文字") }
            let v = DocsPy.strip(s.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n"))
            let n = DocsPy.len(v)
            if n > CoreAudio.promptLimit { throw ApiError(400, "语气提示词最多 \(CoreAudio.promptLimit) 字（现在 \(n) 字）") }
            if CoreAudio.reControl.found(v) { throw ApiError(400, "语气提示词不能有控制字符") }
            if !SpeechPy.eq(.str(v), promptNow(p.key)) { out.append((p.family, p.key, v)) }
        }
        return out
    }
    // impact：把这个家族的提示词改成 value 的影响（现有音频）。lost＝目前配方的音频；restored＝以前用这个提示词做、改了之后重新使用的音频。
    // 云端家族连备用的语音服务商一起算：它们在现有提示词下的音频（unused() 里算备用的那些）同样不再使用，以前用这个提示词做的同样回来。
    // 长度异常的不列；字数只算得出文字在已登记朗读稿里的段，其余记在 unknown_text
    func impact(_ fam: String, _ value: String) throws -> [String: Any] {
        guard let p = CoreAudio.prompts.first(where: { $0.family == fam }) else { throw docsServerError("'\(fam)'") }
        var nowIDs: Set<String> = [], newIDs: Set<String> = []
        let spare = fam == "plus" ? spareServices() : []
        for src in speech.familySources(fam) {
            var st = speech.recipeSettings(fam, src)
            SpeechPy.put(&st, p.setting, .str(value))
            nowIDs.formUnion(try speech.currentRids(fam, src).values)
            for v in speech.familyVoices(fam) { newIDs.insert(CoreSpeech.recipeIdOf(fam, v, st)) }
            for s in spare { nowIDs.formUnion(speech.recipeIDs(of: s)); newIDs.formUnion(speech.recipeIDs(of: s, settings: st)) }
        }
        struct Bucket { var segments = 0, chars = 0, unknown = 0; var bytes: Int64 = 0; var seconds = 0.0
            var view: [String: Any] { ["segments": segments, "chars": chars, "unknown_text": unknown, "bytes": bytes, "seconds": SpeechPy.round(seconds, 1)] } }
        var lost = Bucket(), restored = Bucket()
        try speech.indexFresh()
        let texts = speech.isync { speech.texts }
        for f in speech.fileRecords {
            guard let rid = f.recipeId else { continue }
            let isLost = nowIDs.contains(rid)
            guard isLost || newIDs.contains(rid) else { continue }
            let t = texts[f.name]
            if let t, CoreSpeech.isRunaway(fam, f.seconds, t.text) { continue }
            var b = isLost ? lost : restored
            b.segments += 1
            b.bytes += f.bytes ?? 0
            b.seconds += f.seconds ?? 0.0
            if let t { b.chars += DocsPy.len(t.text) } else { b.unknown += 1 }
            if isLost { lost = b } else { restored = b }
        }
        return ["family": fam, "family_name": speech.familyLabel(fam), "key": p.key, "before": promptNow(p.key).any, "after": value,
                "paid": fam == "plus", "lost": lost.view, "restored": restored.view]
    }
    // POST /audio-settings/preview：应用前的影响预告（不改任何东西）
    func preview(_ body: PJ) throws -> [String: Any] {
        let ch = try changes(body)
        var imp: [String: Any] = [:]
        for c in ch { imp[c.family] = try impact(c.family, c.value) }
        return ["changed": !ch.isEmpty, "impact": imp]
    }
    // POST /audio-settings：{qwen3_instruct?, cloud_instruction?, expect?: {键: 改之前的值}}。
    // expect 和现在的值不同回 409。写配置文件、建新的配方（旧提示词的音频不再使用）、叫醒调度器
    func apply(_ body: PJ) throws -> [String: Any] {
        let ch = try changes(body)
        var expect = body.get("expect")
        if !expect.truthy { expect = .obj([]) }
        guard case .obj = expect else { throw ApiError(400, "expect 必须是对象") }
        for key in SpeechPy.keys(expect) where CoreAudio.prompts.contains(where: { DocsPy.same($0.key, key) }) {
            if !SpeechPy.eq(promptNow(key), expect.get(key)) { throw ApiError(409, "语气提示词刚在别处改过，请重新打开设置再改", ["prompts": promptsView()]) }
        }
        if ch.isEmpty { return ["changed": false, "events": [String](), "settings": try view()] }
        var impacts: [(String, [String: Any])] = []
        for c in ch { impacts.append((c.family, try impact(c.family, c.value))) }
        var values: [String: Any] = [:]
        for c in ch { SpeechPy.put(&cfg, c.key, .str(c.value)); values[c.key] = c.value }
        saveCfg()
        try speech.setConfig(values, reason: "设置")
        var events: [String] = []
        for (fam, x) in impacts {
            let lost = ((x["lost"] as? [String: Any])?["segments"] as? Int) ?? 0, back = ((x["restored"] as? [String: Any])?["segments"] as? Int) ?? 0
            let redo = fam == "plus" ? "（云端重做要付费）" : "（免费）"
            var parts = [lost != 0 ? "之前做的 \(lost) 段音频不再使用，需要时用新的提示词重做\(redo)" : "现有的音频不受影响"]
            if back != 0 { parts.append("以前用这个提示词做的 \(back) 段音频重新使用") }
            events.append("\(speech.familyLabel(fam)) 的语气提示词改了：" + parts.joined(separator: "；"))
        }
        for e in events { try docs.event("audio", e) }
        docs.poke("recipes", replanRog: true)
        var imp: [String: Any] = [:]
        for (fam, x) in impacts { imp[fam] = x }
        return ["changed": true, "impact": imp, "events": events, "settings": try view()]
    }

    // ---------- 封存未使用的音频 ----------
    // AudioSettings.archive（POST /audio-library/archive）：{dry_run（默认 true，要真的移动请送 false）}
    func archive(_ body: PJ) throws -> [String: Any] {
        var dry = true
        if case .bool(false) = body.get("dry_run") { dry = false }
        let r = try archiveRun(dryRun: dry)
        if !dry, let moved = r["moved"] as? Int, moved != 0 {
            onClearRunawayBackoff?()
            docs.poke("archive")
        }
        return r
    }
    // CacheIndex.archive：把 unused() 的文件从缓存移到 archiveDir()，附 说明.txt 与 清单.csv。dryRun＝只回传段数与大小。
    // 每个文件各自移动，移走的从索引拿掉；不删除任何文件。移动前再确认文件的大小与修改时间和索引相同
    func archiveRun(dryRun: Bool, now: Date = Date()) throws -> [String: Any] {
        try speech.indexScan()
        let dest = archiveDir(now)
        let plan = try unused(now)
        let texts = speech.isync { speech.texts }
        let rows = plan.sorted { DocsPy.less($0.name, $1.name) }.compactMap { p in speech.fileRecord(p.name).map { (why: p.why, name: p.name, file: $0, text: texts[p.name]) } }
        var out = summary(plan)
        out["dry_run"] = dryRun; out["dest"] = dest; out["dest_display"] = DocsPy.tildePath(dest)
        out["labels"] = CoreAudio.archiveLabels; out["keep_days"] = CoreAudio.archiveKeepDays
        if dryRun { return out }
        if rows.isEmpty {
            out["moved"] = 0; out["moved_bytes"] = 0; out["failed"] = 0; out["failed_files"] = [String](); out["skipped"] = 0
            return out
        }
        var moved: [(why: String, name: String, file: CoreSpeech.FileRec)] = [], failed: [String] = [], skipped = 0
        guard mkdirs(dest) else { throw CoreAudio.osError(errno, dest) }
        try archiveReadme(dest, now)                               // 先写说明：中途停下来，文件夹里也看得懂是什么
        let manifest = dest + "/" + CoreAudio.archiveManifest
        let newManifest = !DocsPy.exists(manifest)
        let fd = open(manifest, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        guard fd >= 0 else { throw CoreAudio.osError(errno, manifest) }
        func put(_ fields: [String], bom: Bool = false) {
            var bytes: [UInt8] = bom ? [0xEF, 0xBB, 0xBF] : []
            bytes += Array(CoreAudio.csvRow(fields).utf8)
            var done = 0
            while done < bytes.count {
                let n = bytes[done...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
                if n <= 0 { if errno == EINTR { continue }; return }
                done += n
            }
        }
        if newManifest { put(["封存时间", "原因", "文件名", "字节", "秒数", "文档", "文字"], bom: true) }
        let stamp = CoreAudio.local(now, "yyyy-MM-dd HH:mm:ss")
        for r in rows {
            let src = speech.cachePath(r.name)
            guard let st = DocsPy.st(src) else { skipped += 1; continue }                         // 已经不在缓存里（别处移走了）
            if st.size != r.file.bytes || st.mtime != r.file.mtime { skipped += 1; continue }     // 刚被重新合成覆盖：不是要封存的那个文件
            guard let dst = CoreAudio.archiveMove(src, dest) else { failed.append(r.name); continue }
            moved.append((r.why, r.name, r.file))
            let title = try r.text?.docId.flatMap { $0.isEmpty ? nil : try docs.get($0) }?.str("title") ?? ""
            let secs = r.file.seconds.flatMap { $0 != 0 ? DocsPy.floatRepr($0) : nil } ?? ""
            put([stamp, CoreAudio.archiveReasons[r.why] ?? "", DocsPy.name(dst), String(r.file.bytes ?? 0), secs, title, r.text?.text ?? ""])
        }
        close(fd)
        try archiveReadme(dest, now)
        // 移走的从索引拿掉。CoreSpeech 没有对外的「拿掉这几个文件并写回 files 表」，这里用一次扫描做到同样的结果（文件已经不在文件夹里，
        // 扫描会把它们移除并写回）。修订号同样加一；索引那边的通知是 scan（removed=n）而不是 Python 的 archive（moved=n），两种都会叫醒调度器
        if !moved.isEmpty { try speech.indexScan() }
        let movedBytes = moved.reduce(Int64(0)) { $0 + ($1.file.bytes ?? 0) }
        if !moved.isEmpty {
            try docs.event("audio", "封存未使用的音频 \(moved.count) 段，共 \(CoreAudio.mb(movedBytes))，移到「\(DocsPy.tildePath(dest))」"
                           + (failed.isEmpty ? "" : "；\(failed.count) 段没有移走"))
            onArchived?(moved.count)
        }
        out["moved"] = moved.count; out["moved_bytes"] = movedBytes; out["failed"] = failed.count
        out["failed_files"] = Array(failed.prefix(20)); out["skipped"] = skipped
        return out
    }
    private static func osError(_ code: Int32, _ path: String) -> ApiError { docsServerError(DocsOSError(code: code, path: path).pythonText) }
    // mkdir(parents=True, exist_ok=True)
    private func mkdirs(_ path: String) -> Bool {
        if DocsPy.isDir(path) { return true }
        let up = DocsPy.dirname(path)
        if !up.isEmpty, up != path, !DocsPy.isDir(up), !mkdirs(up) { return false }
        return mkdir(path, 0o777) == 0 || (errno == EEXIST && DocsPy.isDir(path))
    }
    // archive_move：把一个文件移进封存文件夹（同一个磁盘是 rename）。同名的已经在封存里就加「-2」「-3」，不覆盖、不删除任何文件。
    // 跨磁盘时先复制到暂存名、逐字节核对、改名，最后才移除缓存里的来源。回传目的地路径；移不了回 nil
    static func archiveMove(_ src: String, _ sub: String) -> String? {
        let name = DocsPy.name(src), stem = DocsPy.stem(src), suffix = DocsPy.suffix(src)
        var dst = sub + "/" + name, k = 2
        while DocsPy.exists(dst) { dst = sub + "/\(stem)-\(k)\(suffix)"; k += 1 }
        if rename(src, dst) == 0 { return dst }
        guard errno == EXDEV else { return nil }
        let tmp = sub + "/.\(name).\(String(format: "%08x", UInt32.random(in: 0...UInt32.max))).tmp"
        defer { if DocsPy.lst(tmp) != nil { unlink(tmp) } }
        guard (try? FileManager.default.copyItem(atPath: src, toPath: tmp)) != nil else { return nil }
        let fd = open(tmp, O_RDONLY)
        if fd >= 0 { fsync(fd); close(fd) }
        guard FileManager.default.contentsEqual(atPath: src, andPath: tmp) else { return nil }
        guard rename(tmp, dst) == 0 else { return nil }
        guard unlink(src) == 0 else { return nil }
        return dst
    }
    // csv.writer（excel 方言）的一行：有逗号、引号、换行的栏位加引号，行尾是 \r\n
    static func csvRow(_ fields: [String]) -> String {
        fields.map { f -> String in
            let special = f.unicodeScalars.contains { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }
            return special ? "\"" + f.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : f
        }.joined(separator: ",") + "\r\n"
    }
    // csv.reader（excel 方言）：文字 → 各行的栏位。引号里的换行留在栏位里；空行是空的一行
    static func csvRows(_ text: String) -> [[String]] {
        var rows: [[String]] = [], row: [String] = [], field = String.UnicodeScalarView()
        var quoted = false, any = false
        let a = Array(text.unicodeScalars)
        var i = 0
        func endRow() { if any || !row.isEmpty { row.append(String(field)) }; rows.append(row); row = []; field = String.UnicodeScalarView(); any = false }
        while i < a.count {
            let c = a[i]
            if quoted {
                if c == "\"" { if i + 1 < a.count, a[i + 1] == "\"" { field.append(c); i += 1 } else { quoted = false } }
                else { field.append(c) }
            } else if c == "\"" { quoted = true; any = true }
            else if c == "," { row.append(String(field)); field = String.UnicodeScalarView(); any = true }
            else if c == "\n" || c == "\r" { if c == "\r", i + 1 < a.count, a[i + 1] == "\n" { i += 1 }; endRow() }
            else { field.append(c); any = true }
            i += 1
        }
        if any || !row.isEmpty { endRow() }
        return rows
    }
    // _archive_readme：封存文件夹的 说明.txt。这些是什么、整个文件夹可以删除；目前文件夹里的文件数与大小（依 清单.csv 的原因分列）
    private func archiveReadme(_ dest: String, _ now: Date) throws {
        guard let names = DocsPy.listDir(dest) else { throw CoreAudio.osError(errno, dest) }
        var count = 0, bytes: Int64 = 0
        for n in names where DocsPy.hasSuffix(n, ".wav") {
            guard let st = DocsPy.st(dest + "/" + n), st.isFile else { continue }
            count += 1; bytes += st.size
        }
        var counts: [(String, Int)] = []
        if var d = try? DocsPy.readBytes(dest + "/" + CoreAudio.archiveManifest) {
            if d.starts(with: [0xEF, 0xBB, 0xBF]) { d = d.dropFirst(3) }
            for row in CoreAudio.csvRows(String(decoding: d, as: UTF8.self)).dropFirst() where row.count > 1 {
                if let i = counts.firstIndex(where: { DocsPy.same($0.0, row[1]) }) { counts[i].1 += 1 } else { counts.append((row[1], 1)) }
            }
        }
        var lines = [
            "文献阅读器：封存的未使用音频",
            "",
            "这个文件夹里是文献阅读器从音频缓存移出来的语音片段。它们没有被任何文档的朗读内容用到，文献阅读器不会再播放它们。",
        ]
        lines += counts.map { "· \($0.0)：\($0.1) 个文件" }
        lines += [
            "",
            "如果之后又需要这些语音片段，文献阅读器会用目前的设置重新合成（ROG、Mac 免费；云端付费）。",
            "",
            "整个文件夹可以直接删除，不会影响笔记、阅读位置、AI 对话或目前使用的音频。",
            "",
            "目前文件夹里有 \(count) 个音频文件，\(CoreAudio.mb(bytes))。每个文件的原因、文字与文档见「\(CoreAudio.archiveManifest)」。",
            "最近一次封存：\(CoreAudio.local(now, "yyyy/MM/dd HH:mm"))。音频缓存在：\(speech.cacheDir)",
            "",
        ]
        // _atomic_write：先写暂存文件再改名
        let path = dest + "/" + CoreAudio.archiveReadme
        do { try Data(lines.joined(separator: "\n").utf8).write(to: URL(fileURLWithPath: path), options: [.atomic]) }
        catch { throw docsServerError(error.localizedDescription) }
    }
}
