import Foundation

// 朗读语音找哪一家、它有哪些声音（G3）。同一时间只有一家语音服务商在用，挂在家族 plus、来源 cloud、通道 cloud 后面。
// 「现用哪一家」「认不认得这个声音」「这个声音属于哪个家族」都从这里问，别处不另存声音表。
// 各家的语音规格写在配置文件的 providers[].tts（格式与校验见 LLMSpeechSpec.checked），现用哪一家写在 task_providers.tts；都没写就是内建的 DeepSeek。
//
// 设置页用的接口（SpeechProviders；密钥仍用 POST keys {provider, key}，测试连接用 POST machines/cloud/test {provider?}）：
//   GET    speech-providers                  {active, providers:[…], voices:[{id, voice, name}], default_voice, state}
//                                            providers 每项：{id, name, base, builtin, active, configured, path, model, response_format, sample_rate,
//                                              voices:[{id, name}], default_voice, price（元／万字，没填是 null）, usage_kind, audio:{files, seconds}}
//                                              这里的 voices、default_voice 是这一家自己的声音代号（和 PUT 送来的一样）；audio 是它在现有设置下已有的语音。
//                                            最外层的 voices、default_voice 是现用这一家的，id 是文档里存的样子（plus:<代号>），选单与新文档的默认声音用；
//                                            state 是现用这一家的状态（同 health 的 machines.cloud）
//   PUT    speech-providers/active           {provider, voice?}：改用这一家。provider 是 null 或 "deepseek" 即切回内建的 DeepSeek。
//                                            声音不在新的一家声音表里的文档改成 voice（plus:<代号>；不给就是它的默认声音）。回 GET 的内容加 changed_docs。
//                                            已经是现用的那一家就不改配置（切回 DeepSeek 时配置里留着的悬空代号会清掉）；文档里还有不在它声音表里的
//                                            云端声音（上一次切换只做了一半）时补做整理。配置文件写不进去、或整理没有做成：回 500，什么都没有改
//   POST   speech-providers/active/preview   {provider}：切换前的预告，不改任何东西。{docs（声音会被改的文档数）, kept_audio:{files, seconds}（现用这一家留下不动的语音）, new_default_voice}
//   PUT    speech-providers/{id}             {name?, base?, path?, model, voices:[{id, name?}], default_voice?, response_format?, sample_rate?, price?}：新增或修改一家
//                                            OpenAI 兼容接口的语音服务（POST {base}{path}，path 不写即 /audio/speech）。这一家还没有时 name、base 必填；语音规格整份照这一次送来的重写。
//                                            改的是现用的一家：模型、声音表、默认声音、原始 PCM 的采样率变了才整理（配方重算、不在表里的声音改成默认声音、
//                                            排着与在做的合成作废）；只改名称、单价等不整理，在做的合成照常做完；地址、路径、返回格式变了不整理，
//                                            在途的请求取消掉照新的重发，通道的错误状态清掉
//   DELETE speech-providers/{id}             去掉这一家的语音规格；只做语音的那一家整项删掉。它是现用的一家时先切回 DeepSeek
// 内建的 DeepSeek 不能改、不能删。已有的语音文件从不删除、移动、覆盖：两家的配方不同，文件名不同；切回去原来的直接可用。

// 一家语音服务（由配置算出，不含密钥）
struct SpeechService: Sendable {
    let provider: LLMProvider, endpoint: LLMEndpoint, spec: LLMSpeechSpec
    var isBuiltin: Bool { provider.id == "deepseek" }
    var name: String { provider.name }                              // 给人看的名字（来源 cloud、家族 plus 的名字都是它）
    var voices: [String] { spec.voices.map { $0.id } }
    var defaultVoice: String { spec.defaultVoice }
    // 配方里的 model（source_model 的云端一支）：进配方号，配方号进语音文件名，所以两家的语音不会写到同一个文件名上。
    // 内建的是 deepseek-tts；别家是「代号:模型」，回原始 PCM 而采样率不是 24000 的再带上采样率（「代号:模型@16000」）：原始 PCM 没有文件头，
    // 采样率填错时存下的音频快慢不对，改对之后配方号要跟着变，错的那些才不会接着被当成可用（旧文件留在缓存里，列为未使用）
    var modelTag: String {
        if isBuiltin { return "deepseek-tts" }
        let rate = spec.format == "pcm" && spec.sampleRate != SynthAudio.sampleRate ? "@\(spec.sampleRate)" : ""
        return "\(provider.id):\(spec.model)\(rate)"
    }
    // 用量表里记字数的那一种：DeepSeek 是原来的 cloud_chars，别家各记各的
    var usageKind: String { isBuiltin ? "cloud_chars" : "tts:\(provider.id):chars" }
    // meta 里记「这把密钥连成功过」的键（值是密钥的指纹与时间）
    var verifiedKey: String { isBuiltin ? "cloud_verified" : "cloud_verified:\(provider.id)" }
}

enum SpeechCatalog {
    // 本机 Qwen3 的声音（VOICE_NAMES）。这个内核不合成它们；开发实例的声音目录里仍列着
    static let qwen3: [LLMSpeechVoice] = [
        LLMSpeechVoice(id: "serena", name: "Serena（女・沉稳，最平直）"), LLMSpeechVoice(id: "vivian", name: "Vivian（女・清亮）"),
        LLMSpeechVoice(id: "ryan", name: "Ryan（男・低沉，最平直）"), LLMSpeechVoice(id: "uncle_fu", name: "福叔（男・年长）"),
        LLMSpeechVoice(id: "aiden", name: "Aiden（男）"), LLMSpeechVoice(id: "dylan", name: "Dylan（男・北京腔）"), LLMSpeechVoice(id: "eric", name: "Eric（男・四川腔）"),
        LLMSpeechVoice(id: "ono_anna", name: "Ono Anna（日语・女）"), LLMSpeechVoice(id: "sohee", name: "Sohee（韩语・女）"),
    ]
    static let qwen3Voices = qwen3.map { $0.id }

    // 一份配置下的语音服务表。「语音找哪一家」只有这一处算：
    //   registered：有语音规格的各家，内建的 DeepSeek 在前（它的语音规格不由配置改，一定在）
    //   active：现用的一家——task_providers.tts 指的那一家；没写、它不在、或它没有合格的语音规格时是内建的 DeepSeek
    struct Table: Sendable { let registered: [SpeechService], active: SpeechService }
    static func table(_ cfg: (String) -> PJ) -> Table {
        let all: [SpeechService] = LLMRegistry.providers(cfg).compactMap { p in
            guard let e = p.endpoints[.tts], let spec = e.speech else { return nil }
            return SpeechService(provider: p, endpoint: e, spec: spec)
        }
        let want = cfg("task_providers").get(LLMTask.tts.rawValue).string
        return Table(registered: all, active: all.first { $0.provider.id == want } ?? all[0])
    }
    // 照给的配置读法现算（内核还没建好时、检查工具用）
    static func service(_ cfg: (String) -> PJ) -> SpeechService { table(cfg).active }
    // 指定的一家；它不在或没有合格的语音规格回 nil
    static func service(_ cfg: (String) -> PJ, id: String) -> SpeechService? { table(cfg).registered.first { $0.provider.id == id } }
    // 这个内核现在的：算一次要把配置里的服务商整份解析一遍，而「这个声音属于哪个家族」每篇文献都要问，
    // 所以算好的表记在 CoreApp 上，配置一改就作废（CoreApp.speechTable）
    static func service(_ app: CoreApp) -> SpeechService { app.speechTable().active }
    static func registered(_ app: CoreApp) -> [SpeechService] { app.speechTable().registered }
    static func service(_ app: CoreApp, id: String) -> SpeechService? { registered(app).first { $0.provider.id == id } }

    // voice_family：声音（文档里存的样子，「plus:<代号>」「qwen3:<代号>」）属于哪个家族；不认得的回 nil。
    // plus 认现用这一家的声音表，qwen3 认本机那一份；比较按字节（Python 的 voice in VOICE_IDS）
    static func voiceFamily(_ app: CoreApp, _ voice: String?) -> String? {
        guard let voice else { return nil }
        let (family, _, name) = DocsPy.partition(voice, ":")
        let known = DocsPy.same(family, "plus") ? service(app).voices : DocsPy.same(family, "qwen3") ? qwen3Voices : []
        return known.contains(where: { DocsPy.same($0, name) }) ? family : nil
    }
}

enum SpeechProviders {
    // ---------- 整理 ----------
    // 声音是云端家族（plus:）却不在这一家声音表里的文档有几篇
    static func strays(_ db: CoreDB, _ service: SpeechService) throws -> Int {
        let known = service.voices.map { "plus:" + $0 }
        let n = try db.val("SELECT COUNT(*) AS n FROM docs WHERE voice LIKE 'plus:%' AND voice NOT IN (\(known.map { _ in "?" }.joined(separator: ",")))", known)
        return (n as? Int64).map(Int.init) ?? (n as? NSNumber)?.intValue ?? 0
    }
    // 文档的声音永远是现用这一家的：云端家族而不在它声音表里的，改成 voice（版本号加一，和改声音的接口一样）；来源不动，本机 Qwen3 的不碰，
    // 两家同名的声音原样留着。新文档的默认声音（偏好 new_voice）同样处理。回改了几篇文档。要在事务里调用。
    // 切换语音服务（reconcile）与启动时的整理（CoreApp.dropLocalVoices）共用
    @discardableResult
    static func retarget(_ db: CoreDB, _ service: SpeechService, to voice: String, now: String) throws -> Int {
        let known = service.voices.map { "plus:" + $0 }
        let changed = try db.run("UPDATE docs SET voice=?, version=version+1, updated_at=? WHERE voice LIKE 'plus:%' AND voice NOT IN (\(known.map { _ in "?" }.joined(separator: ",")))", [voice, now] + known)
        // 偏好是按 JSON 文字存的：读出来解开再比，不用 SQL 比文字
        if let v = CoreDocs.jloadPJ(try db.val("SELECT value FROM prefs WHERE key='new_voice'"))?.string, DocsPy.hasPrefix(v, "plus:"), !known.contains(where: { DocsPy.same($0, v) }) {
            try db.run("UPDATE prefs SET value=? WHERE key='new_voice'", [SettingsPy.jsonString(voice)])
        }
        return changed
    }
    // 现用的语音服务换了、或它配方里的 model、声音表、默认声音变了之后的整理（配置已经改好）。要在 core.sync 里调用；回改了几篇文档的声音。
    //   1. 配方照现用这一家重算；2. 一次事务改文档与新文档默认的声音；3. 排着的、在做的合成作废，通道的错误状态清掉；4. 叫醒调度（和改语气提示词之后一样）
    static func reconcile(_ app: CoreApp, voice: String? = nil) throws -> Int {
        let speech = CoreSpeech.shared(app), synth = CoreSynth.shared(app)
        let service = SpeechCatalog.service(app)
        let recipes = try speech.recipesSync("语音服务")
        let move = { try retarget(app.db, service, to: voice ?? "plus:" + service.defaultVoice, now: CoreTime.nowISO()) }
        // 整批改声音不是用户一篇篇选的，开着同步时不记成改动
        let changed = try app.sync == nil ? app.db.tx(move) : SyncTables.applying(app.db, move)
        synth.dropPending(reason: "朗读语音服务已更换")
        synth.resetCloud()
        // 配方的设置没变（只是声音表少了一个）时 recipesSync 不通知；文档的声音改了，音频进度一样要重推
        if changed != 0, !recipes { speech.indexChanged("recipes") }
        CoreDocs.shared(app).poke("recipes", replanRog: true)
        return changed
    }
    // 改配置里的这几项，然后整理。两步都做成才算改了：
    //   配置文件没写进去：这几项的内存值放回原值，不整理，回 500（不然数据库照新的改了，下次启动读到的却是旧配置，文档的声音对不上现用的一家）；
    //   整理没有做成：这几项写回原值，配方照原来的重算，回 500
    private static func apply(_ app: CoreApp, _ pairs: [(String, PJ?)], voice: String? = nil) throws -> Int {
        let audio = CoreAudio.shared(app), speech = CoreSpeech.shared(app)
        let before: [(String, PJ?)] = pairs.map { k, _ in let v = speech.cfgGet(k); return (k, v.isNull ? nil : v) }
        guard audio.putConfig(pairs) else {
            audio.putConfig(before)
            throw ApiError(500, "语音服务的设置没有改成：配置文件写不进去")
        }
        do { return try reconcile(app, voice: voice) }
        catch {
            audio.putConfig(before)
            _ = try? speech.recipesSync("语音服务")
            throw ApiError(500, "语音服务的设置没有改成：\(error)")
        }
    }
    // 配置的 task_providers 里语音指到这一家之后的样子（nil＝内建的 DeepSeek：删掉 tts 这一项，空了连 task_providers 一起删）
    private static func pointing(_ app: CoreApp, _ id: String?) -> PJ? {
        var tp: [(String, PJ)] = []
        if case .obj(let o) = app.liveConfig("task_providers") { tp = o }
        tp.removeAll { $0.0 == LLMTask.tts.rawValue }
        if let id { tp.append((LLMTask.tts.rawValue, .str(id))) }
        return tp.isEmpty ? nil : .obj(tp)
    }
    // 改用这一家（nil＝内建的 DeepSeek）：配置的 task_providers.tts 指到它，再整理。回改了几篇文档的声音
    @discardableResult
    static func activate(_ app: CoreApp, _ id: String?, voice: String? = nil) throws -> Int {
        let changed = try apply(app, [("task_providers", pointing(app, id))], voice: voice)
        _ = try? CoreDocs.shared(app).event("keys", "朗读语音服务已改为「\(SpeechCatalog.service(app).name)」")
        return changed
    }

    // ---------- 接口 ----------
    // 这几个文件的个数与总长（秒）
    private static func audio(_ rids: Set<String>, _ files: [CoreSpeech.FileRec]) -> [String: Any] {
        let fs = files.filter { f in f.recipeId.map { rids.contains($0) } ?? false }
        return ["files": fs.count, "seconds": CoreAudio.secondsSum(fs.map { $0.seconds })]
    }
    static func view(_ app: CoreApp) -> [String: Any] {
        let speech = CoreSpeech.shared(app), synth = CoreSynth.shared(app)
        let active = SpeechCatalog.service(app)
        _ = try? speech.indexFresh()
        let files = speech.fileRecords
        // 单价：这一家自己填的；内建的 DeepSeek 用「密钥与用量」里原来那一项（price_tts）
        let priceTTS = ((try? SettingsPrefs(app: app).all())?["price_tts"] as? NSNumber)?.doubleValue
        let providers: [[String: Any]] = SpeechCatalog.registered(app).map { s in
            ["id": s.provider.id, "name": s.name, "base": s.provider.baseURL, "builtin": s.isBuiltin, "active": s.provider.id == active.provider.id,
             // configured：和调度派工时问的是同一个来源（这一家有没有密钥）
             "configured": synth.liveTarget(of: s).hasKey(),
             "path": s.endpoint.path, "model": s.spec.model, "response_format": s.spec.format, "sample_rate": s.spec.sampleRate,
             "voices": s.spec.voices.map { ["id": $0.id, "name": $0.name] }, "default_voice": s.defaultVoice,
             "price": (s.spec.price ?? (s.isBuiltin ? priceTTS : nil)) as Any? ?? NSNull(), "usage_kind": s.usageKind, "audio": audio(speech.recipeIDs(of: s), files)]
        }
        return ["active": active.provider.id, "providers": providers,
                "voices": active.spec.voices.map { ["id": "plus:" + $0.id, "voice": $0.id, "name": $0.name] }, "default_voice": "plus:" + active.defaultVoice,
                "state": synth.cloudView()]
    }
    // 请求里的 provider → 那一家语音服务（null、"deepseek" 是内建的）
    private static func wanted(_ app: CoreApp, _ body: PJ) throws -> SpeechService {
        guard case .obj = body else { throw ApiError(400, "请求内容必须是对象") }
        guard body.has("provider") else { throw ApiError(400, "要给出 provider（语音服务商的代号；null 是内建的 DeepSeek）") }
        let v = body.get("provider")
        if v.isNull { return SpeechCatalog.registered(app)[0] }
        guard let id = v.string else { throw ApiError(400, "provider 必须是语音服务商的代号") }
        guard let s = SpeechCatalog.service(app, id: id) else { throw ApiError(400, "没有这家语音服务商：\(id)") }
        return s
    }
    static func setActive(_ app: CoreApp, _ body: PJ) throws -> [String: Any] {
        let target = try wanted(app, body)
        var voice: String?
        if !body.get("voice").isNull {
            guard let v = body.get("voice").string, target.voices.contains(where: { DocsPy.same("plus:" + $0, v) }) else { throw ApiError(400, "「\(target.name)」没有这个声音：\(body.get("voice").pyStr)") }
            voice = v
        }
        // 已经是现用的这一家：不切换。有两种要收拾——
        //   切回内建的 DeepSeek，而配置的 task_providers.tts 还留着一个悬空的代号（那一家不在，或没有合格的语音规格，所以现用的本来就是 DeepSeek）：
        //   把这一项清掉，免得那个代号日后补上规格时自己变成现用的一家；
        //   配置与数据库对不上——文档里还有不在这一家声音表里的云端声音（上一次切换只做了一半：配置写了而文档没改完，或文档改了而配置没存下）：
        //   补做整理，配置不动。没有这样的文档时什么都不改
        var changed = 0
        if target.provider.id != SpeechCatalog.service(app).provider.id { changed = try activate(app, target.isBuiltin ? nil : target.provider.id, voice: voice) }
        else {
            if target.isBuiltin, app.liveConfig("task_providers").has(LLMTask.tts.rawValue) { CoreAudio.shared(app).putConfig([("task_providers", pointing(app, nil))]) }
            if try strays(app.db, target) > 0 { changed = try reconcile(app, voice: voice) }
        }
        var out = view(app)
        out["changed_docs"] = changed
        return out
    }
    static func preview(_ app: CoreApp, _ body: PJ) throws -> [String: Any] {
        let target = try wanted(app, body)
        let now = SpeechCatalog.service(app), speech = CoreSpeech.shared(app)
        _ = try? speech.indexFresh()
        // docs：照实数。预告的就是现用的一家时通常是 0；配置与数据库对不上时不是（再送一次 PUT active 会补做整理，见 setActive）
        return ["docs": try strays(app.db, target),
                "kept_audio": audio(speech.recipeIDs(of: now), speech.fileRecords), "new_default_voice": "plus:" + target.defaultVoice]
    }
    static func put(_ app: CoreApp, _ id: String, _ body: PJ) throws -> [String: Any] {
        try ProvidersCore.check(id: id)
        guard id != "deepseek" else { throw ApiError(400, "内建的 DeepSeek 语音不能修改") }
        guard case .obj = body else { throw ApiError(400, "请求内容必须是对象") }
        var list = app.liveConfig("providers").array ?? []
        let at = list.firstIndex { $0.get("id").string == id }
        var entry: [(String, PJ)] = [("id", .str(id))]
        if let at, case .obj(let o) = list[at] { entry = o }
        if let name = try ProvidersCore.text(body.get("name"), "名称", max: 40, required: at == nil) { SpeechPy.put(&entry, "name", .str(name)) }
        if let base = try ProvidersCore.text(body.get("base"), "接口地址", max: 300, required: at == nil) {
            try ProvidersCore.check(base: base)
            SpeechPy.put(&entry, "base", .str(base))
        }
        if at == nil { entry.append(("chat", .null)) }          // 新的一家只做语音；要它也聊天，到 PUT providers/{id} 补模型
        // 语音规格整份照请求重写。用户新增的固定是 OpenAI 兼容的格式；各栏位的规则在 LLMSpeechSpec.checked，这里只整理成配置里的样子
        let path = try ProvidersCore.text(body.get("path"), "接口路径", max: 200, required: false) ?? "/audio/speech"
        guard path.hasPrefix("/") else { throw ApiError(400, "接口路径要以 / 开头") }
        var tts: [(String, PJ)] = [("style", .str("openai")), ("path", .str(path))]
        tts.append(("model", .str(try ProvidersCore.text(body.get("model"), "语音模型", max: 100, required: true) ?? "")))
        var voices = body.get("voices")
        if case .arr(let vs) = voices {
            voices = .arr(try vs.map { v in
                guard case .obj = v else { return v }
                var one = [("id", v.get("id"))]
                if let name = try ProvidersCore.text(v.get("name"), "声音的名称", max: 40, required: false) { one.append(("name", .str(name))) }
                return .obj(one)
            })
        }
        tts.append(("voices", voices))
        for k in ["default_voice", "response_format", "sample_rate"] where !body.get(k).isNull { tts.append((k, body.get(k))) }
        if !body.get("price").isNull {
            var n: Double?
            switch body.get("price") { case .int(let i): n = Double(i); case .float(let d): n = d; default: break }
            guard let n, n.isFinite, n >= 0, n <= 100_000 else { throw ApiError(400, "单价必须是 0 到 100000 之间的数字，或留空") }
            tts.append(("price", body.get("price")))
        }
        let spec: LLMSpeechSpec?
        do { spec = try LLMSpeechSpec.checked(.obj(tts)).speech } catch let e as LLMSpeechSpec.Invalid { throw ApiError(400, e.reason) }
        if !body.get("default_voice").isNull, body.get("default_voice").string != spec?.defaultVoice { throw ApiError(400, "默认声音要是声音清单里的一个") }
        SpeechPy.put(&entry, "tts", .obj(tts))
        if let at { list[at] = .obj(entry) } else { list.append(.obj(entry)) }
        try ProvidersCore.check(count: list.count)
        // 要不要整理，照写入之后的样子决定（写入之前配置的 task_providers.tts 可能已经指着这个代号，补上规格它就成了现用的一家）。
        // 要整理的是：这一写让现用的一家换了，或现用这一家会影响已有语音与合成结果的东西变了——配方里的 model、声音表、默认声音
        // （不整理的话新的音频会接着写进旧配方的文件名）。只改名称、单价之类的只存配置：在做的合成不作废，文档不动
        let live = app.liveConfig
        let before = SpeechCatalog.service(app), after = SpeechCatalog.service { $0 == "providers" ? .arr(list) : live($0) }
        let mine = after.provider.id == id
        if mine, before.provider.id != id || before.modelTag != after.modelTag || Set(before.voices) != Set(after.voices) || before.defaultVoice != after.defaultVoice {
            _ = try apply(app, [("providers", .arr(list))])
        } else {
            CoreAudio.shared(app).putConfig([("providers", .arr(list))])
            // 现用这一家的地址、路径、请求与返回的格式变了：在途的请求是照旧的发的，取消掉照新的重发；通道的错误状态是对着旧的记的，清掉重新判断
            if mine, before.provider.baseURL != after.provider.baseURL || before.endpoint.path != after.endpoint.path || before.endpoint.style != after.endpoint.style || before.spec.format != after.spec.format {
                CoreSynth.shared(app).endpointChanged()
            }
        }
        let name = LLMRegistry.shared(app).provider(id: id)?.name ?? id
        _ = try? CoreDocs.shared(app).event("keys", "语音服务商「\(name)」已\(at == nil ? "新增" : "修改")")
        if before.provider.id != after.provider.id { _ = try? CoreDocs.shared(app).event("keys", "朗读语音服务已改为「\(name)」") }
        return view(app)
    }
    static func remove(_ app: CoreApp, _ id: String) throws -> [String: Any] {
        guard id != "deepseek" else { throw ApiError(400, "内建的 DeepSeek 语音不能删除") }
        guard let service = SpeechCatalog.service(app, id: id) else { throw ApiError(404, "没有这家语音服务商") }
        if SpeechCatalog.service(app).provider.id == id { try activate(app, nil) }
        var list = app.liveConfig("providers").array ?? []
        guard let at = list.firstIndex(where: { $0.get("id").string == id }), case .obj(var entry) = list[at] else { throw ApiError(404, "没有这家语音服务商") }
        if entry.contains(where: { $0.0 == "chat" && $0.1.isNull }) {
            _ = try ProvidersCore.drop(app, id)                 // 只做语音的那一家：整项删掉
        } else {
            entry.removeAll { $0.0 == LLMTask.tts.rawValue }    // 还做别的事：只去掉语音规格
            list[at] = .obj(entry)
            CoreAudio.shared(app).putConfig([("providers", .arr(list))])
        }
        _ = try? CoreDocs.shared(app).event("keys", "语音服务商「\(service.name)」已删除")
        return view(app)
    }
}

extension CoreRoutes {
    static func registerSpeechProviders(_ b: LocalBackend, _ app: CoreApp) {
        let core = CoreDocs.shared(app)
        @Sendable func json(_ o: Any) -> BackendResponse { var r = BackendResponse.json(200, o); r.headers["cache-control"] = "no-store"; return r }
        b.register("GET", "speech-providers") { _, _ in core.sync { json(SpeechProviders.view(app)) } }
        // active 的两条要先于 {id} 登记
        b.register("PUT", "speech-providers/active") { req, _ in let body = try req.docsJSON(); return try core.sync { json(try SpeechProviders.setActive(app, body)) } }
        b.register("POST", "speech-providers/active/preview") { req, _ in let body = try req.docsJSON(); return try core.sync { json(try SpeechProviders.preview(app, body)) } }
        b.register("PUT", "speech-providers/{id}") { req, args in let body = try req.docsJSON(); return try core.sync { json(try SpeechProviders.put(app, args["id"] ?? "", body)) } }
        b.register("DELETE", "speech-providers/{id}") { _, args in try core.sync { json(try SpeechProviders.remove(app, args["id"] ?? "")) } }
    }
}
