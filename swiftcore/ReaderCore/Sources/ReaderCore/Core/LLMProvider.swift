import Foundation

// 模型服务这一层：哪一家、哪个模型、密钥放在哪、它会什么。问 AI、翻译、摘要、联网搜索都从这里拿「这件事找谁、怎么调」，不直接写死 DeepSeek。
//
// 默认（配置文件里没有 providers、ask_provider、task_providers）就是现在的做法，和 tts_server.py 一字不差：
//   DeepSeek；地址、模型、上下文长度、max_tokens 读数据文件夹里 tts_config.json 的 ask_base、ask_model、ask_context_tokens、ask_max_tokens；
//   密钥在钥匙圈（服务「論文朗讀器」、账号 deepseek）；请求里带 thinking: {type: disabled}；用量读 prompt_cache_hit_tokens。
//
// 其他 OpenAI 兼容的服务写在同一个配置文件里（都可以不写）：
//   "providers": [{
//       "id": "openai", "name": "OpenAI", "base": "https://api.openai.com/v1", "model": "gpt-4.1-mini",
//       "context_tokens": 128000, "max_tokens": 4000, "labels": {"gpt-4.1-mini": "GPT-4.1 mini"},
//       "key": {"service": "論文朗讀器", "account": "openai"},
//       "chat": {"path": "/chat/completions", "stream_usage": true, "tools": true, "temperature": true, "max_tokens_field": "max_tokens",
//                "extra_body": {}, "usage": {"prompt": ["prompt_tokens"], "cached": [["prompt_tokens_details", "cached_tokens"]], "completion": ["completion_tokens"]}},
//       "web_search": null, "web_fetch": null, "tts": null, "ocr": null, "asr": null
//   }],
//   语音接口（tts）要写成对象才算有：{"path": …, "style"?, "voices": [{"id": …, "name": …}], "model"?, "default_voice"?, "response_format"?, "sample_rate"?, "price"?}，
//   style 是 deepseek（不写也是它）或 openai（OpenAI 兼容的 /audio/speech，model 必填）；校验见 LLMSpeechSpec.checked；不合格、只写路径、写 null 都是没有语音接口。id 是 deepseek 的那一项里 tts 不起作用（内建的语音规格不由配置改）。
//   "ask_provider": "openai",                                    问 AI 用哪一家（不写＝deepseek）
//   "task_providers": {"translate": "deepseek", "web_search": "deepseek"}    个别的事另外指定（键是 LLMTask 的名字）
//   "task_models": {"summary": "deepseek-v4-pro"}                 个别的事另选模型（要是那一家登记过的模型）
// id 是 deepseek 的那一项盖在内建的 DeepSeek 上面（只写要改的栏位）。
//
// 一件事找谁（provider(for:)、endpoint(_:)）：
//   聊天类（ask、translate、summary、overview、chat）：task_providers[这件事] → ask_provider → deepseek。
//   联网（web_search、web_fetch）：task_providers[这件事] → 问 AI 的那一家自己有没有。都没有就是没有，问 AI 时不把这两个工具给模型（和偏好 ask_web 关掉一样）。
//   语音（tts）：task_providers[tts] 指的那一家，它不在或没有合格的语音规格时是 deepseek（SpeechCatalog.service，只有这一个入口）。
//   文字识别、语音转文字（ocr、asr）：task_providers[这件事] → deepseek（现在的做法）。

public enum LLMTask: String, Sendable {
    case ask, translate, summary, overview, chat, sections
    case webSearch = "web_search", webFetch = "web_fetch", tts, ocr, asr
    var isChat: Bool { switch self { case .ask, .translate, .summary, .overview, .chat, .sections: return true; default: return false } }
}

// 用量里各个数字的位置。每一项是几条候选的路径，依序取第一个不是 null 的（DeepSeek 的 prompt_cache_hit_tokens，OpenAI 的 prompt_tokens_details.cached_tokens）
struct LLMUsageFields: Sendable {
    var prompt: [[String]] = [["prompt_tokens"]]
    var cached: [[String]] = [["prompt_cache_hit_tokens"], ["prompt_tokens_details", "cached_tokens"]]      // AskRun._count 的顺序
    var completion: [[String]] = [["completion_tokens"]]
}

// OpenAI 兼容的 chat completions
struct LLMChatSpec: @unchecked Sendable {
    var path = "/chat/completions"
    var streamUsage = true                    // 串流时带 stream_options: {include_usage: true}
    var functionCalling = true                // 能不能给 tools
    var temperature = true                    // 收不收 temperature
    var maxTokensField = "max_tokens"
    var extraBody: [(String, PJ)] = []        // 这一家特有的栏位（DeepSeek：thinking）
    var usage = LLMUsageFields()
}

// 聊天以外的接口：路径和请求的格式。DeepSeek 的格式（style＝deepseek）：
//   web_search  POST {query, count, need_content} → {results: [{title, url, date, summary｜snippet}]}
//   web_fetch   POST {url} → {content}
//   tts         POST {text, voice_id, format: "pcm"} → 24 kHz 单声道 16 位 PCM
//   ocr、asr    multipart 上传（pdf_ocr.py、paperlib_build.py）
// 语音另认得 OpenAI 兼容的格式（style＝openai）：
//   tts         POST {model, input, voice, response_format} → PCM（采样率照规格）或 WAV
struct LLMEndpoint: Sendable {
    var path: String
    var style = "deepseek"
    var speech: LLMSpeechSpec? = nil          // 只有语音接口（endpoints[.tts]）有
}

// 语音的一个声音：代号（放进请求；文档里存成「plus:<代号>」）与界面上的名字
struct LLMSpeechVoice: Sendable { var id: String; var name: String }

// 语音接口专有的栏位
struct LLMSpeechSpec: Sendable {
    var model = ""                            // 这一家的语音模型：openai 的格式放进请求，deepseek 的格式不放
    var voices: [LLMSpeechVoice]              // 至少一个
    var defaultVoice: String                  // 配置里写的（要在 voices 里），否则 voices[0]
    var format = "pcm"                        // 回应的格式：pcm、wav
    var sampleRate = 24000                    // 只在 pcm 时有意义
    var price: Double?                        // 单价（元／万字）；没填＝不估算费用

    // 内建 DeepSeek 的语音规格（CLOUD_VOICES）
    static let deepseek = LLMSpeechSpec(voices: [LLMSpeechVoice(id: "stella", name: "Stella（女）"), LLMSpeechVoice(id: "tide", name: "Tide（男）")], defaultVoice: "stella")

    // 声音的代号：[A-Za-z0-9_.-]，1 到 64 个字符
    static func voiceID(_ s: String) -> Bool {
        (1...64).contains(s.utf8.count) && s.utf8.allSatisfy { c in
            (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == UInt8(ascii: "_") || c == UInt8(ascii: ".") || c == UInt8(ascii: "-")
        }
    }
    // 配置里 providers[].tts 的一项 → 语音接口。语音规格的校验只有这一处（读配置文件与 PUT speech-providers/{id} 共用）；任何一条不过，整份不算：
    //   要是对象，path 是非空的文字；style 只认 deepseek（不写也是它）、openai，openai 的 model 必填；
    //   voices 是 1 到 40 个 {id, name}，id 合 voiceID、不重复（name 没写用 id）；
    //   response_format 只收 pcm、wav；sample_rate 是 8000 到 48000 的整数
    // checked 说得出哪一条不过（接口拿来回 400）；parse 是读配置时的用法，不过就是这一家没有语音接口（回 nil）
    struct Invalid: Error { let reason: String }
    static func parse(_ e: PJ) -> LLMEndpoint? { try? checked(e) }
    static func checked(_ e: PJ) throws -> LLMEndpoint {
        guard case .obj = e else { throw Invalid(reason: "语音规格必须是对象") }
        guard let path = e.get("path").string, !path.isEmpty else { throw Invalid(reason: "要填接口路径") }
        guard let style = e.get("style").isNull ? "deepseek" : e.get("style").string, style == "deepseek" || style == "openai" else { throw Invalid(reason: "接口格式只能是 deepseek 或 openai") }
        guard case .arr(let vs) = e.get("voices"), (1...40).contains(vs.count) else { throw Invalid(reason: "声音必须是 1 到 40 个 {id, name} 的清单") }
        var voices: [LLMSpeechVoice] = []
        for v in vs {
            guard case .obj = v, let id = v.get("id").string, voiceID(id) else { throw Invalid(reason: "声音的代号只能用字母、数字、下划线、句点和连字符，最多 64 个字符") }
            guard !voices.contains(where: { $0.id == id }) else { throw Invalid(reason: "声音的代号重复：\(id)") }
            let name = v.get("name").string ?? ""
            voices.append(LLMSpeechVoice(id: id, name: name.isEmpty ? id : name))
        }
        var spec = LLMSpeechSpec(voices: voices, defaultVoice: voices[0].id)
        if let m = e.get("model").string { spec.model = m }
        if style == "openai", spec.model.isEmpty { throw Invalid(reason: "要填语音模型") }
        if let d = e.get("default_voice").string, voices.contains(where: { $0.id == d }) { spec.defaultVoice = d }
        if !e.get("response_format").isNull {
            guard let f = e.get("response_format").string, f == "pcm" || f == "wav" else { throw Invalid(reason: "返回格式只能是 pcm 或 wav") }
            spec.format = f
        }
        if !e.get("sample_rate").isNull {
            guard let r = e.get("sample_rate").pureInt, (8000...48000).contains(r) else { throw Invalid(reason: "采样率必须是 8000 到 48000 之间的整数") }
            spec.sampleRate = r
        }
        switch e.get("price") { case .int(let i): spec.price = Double(i); case .float(let d) where d.isFinite: spec.price = d; default: break }
        return LLMEndpoint(path: path, style: style, speech: spec)
    }
}

struct LLMKeyRef: Sendable {
    var service = LLMKeychain.service
    var account: String
}

struct LLMProvider: @unchecked Sendable {
    var id: String
    var name: String                          // 给人看的名字，出现在错误信息里（「DeepSeek 密钥无效」）
    var base: PJ                              // 配置里写的原样（用的时候取文字、去掉结尾的斜线）
    var model: PJ                             // 原样放进请求
    var contextTokens: Int
    var maxTokens: Int
    var labels: [String: String] = [:]        // 模型 → 界面上的名字
    var models: [String] = []                 // 这一家可选的其他模型（配置里的 models）
    var priceIn: Double?, priceHit: Double?, priceOut: Double?      // 单价（每百万 token，元）；没填＝不估算费用
    var key: LLMKeyRef
    var authHeader = "Authorization"
    var authPrefix = "Bearer "
    var chat: LLMChatSpec? = LLMChatSpec()
    var endpoints: [LLMTask: LLMEndpoint] = [:]

    var modelText: String { model.string ?? model.pyStr }
    var label: String { labels[modelText] ?? modelText }
    // (cfg.get("ask_base") or 默认).rstrip("/")
    var baseURL: String {
        var b = base.string ?? base.pyStr
        while b.hasSuffix("/") { b.removeLast() }
        return b
    }
}

// 钥匙圈。读和写都照 tts_server.py 的 secret_get、secret_set：调用系统的 security 命令（和 Python 服务读写的是同一项，也沿用用户已经给 security 的许可）。
// 读到的值在进程里记住（_secret_cache）。测试时换掉 read、write，不碰真的钥匙圈
struct LLMKeychain: @unchecked Sendable {
    // 钥匙圈里的服务名。默认是原来的「論文朗讀器」；配置文件里写了 keychain_service 就用那个（G4：解除个人环境绑定）。
    // 在内核启动时定一次（CoreApp.init），之后不变
    static let defaultService = "論文朗讀器"          // KEYCHAIN_SERVICE
    nonisolated(unsafe) static var service = defaultService
    var read: (_ service: String, _ account: String) -> String
    var write: (_ service: String, _ account: String, _ value: String) -> Bool

    private static let lock = NSLock()
    private static var cache: [String: String] = [:]
    static func forget(_ service: String, _ account: String) { lock.lock(); cache[service + "\u{0}" + account] = nil; lock.unlock() }

    #if os(macOS)
    private static func security(_ args: [String]) -> (code: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out; p.standardError = Pipe(); p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return (-1, "") }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    #endif

    // 对照测试（corecheck twin）绝不写真的钥匙圈；自带基准的跑法（TWIN_SELF）连读也不读：结果不该跟着这台机器的钥匙圈变
    private static var testWrites: Bool { let e = ProcessInfo.processInfo.environment; return e["TWIN_BASE"] != nil || e["TWIN_SELF"] != nil }
    private static var testReads: Bool { ProcessInfo.processInfo.environment["TWIN_SELF"] != nil }
    static let system = LLMKeychain(
        read: { service, account in
            if testReads { return "" }
            #if os(iOS)
            return MobileCredentials.read(service: service, account: account)
            #else
            let k = service + "\u{0}" + account
            lock.lock(); let hit = cache[k]; lock.unlock()
            if let hit { return hit }
            let r = security(["find-generic-password", "-a", account, "-s", service, "-w"])
            let v = r.code == 0 ? DocsPy.strip(r.out) : ""
            lock.lock(); cache[k] = v; lock.unlock()
            return v
            #endif
        },
        write: { service, account, value in
            if testWrites { return false }
            #if os(iOS)
            return MobileCredentials.write(service: service, account: account, value: value)
            #else
            if value.isEmpty { _ = security(["delete-generic-password", "-a", account, "-s", service]); return true }
            return security(["add-generic-password", "-a", account, "-s", service, "-w", value, "-U", "-T", ""]).code == 0
            #endif
        })
}

// 开发实例不准付费调用（PaidCallBlocked；DECISIONS D5）
struct LLMPaidBlocked: Error, CustomStringConvertible {
    static let message = PreviewServices.paidOffMessage          // PAID_BLOCKED_MSG
    var description: String { LLMPaidBlocked.message }
}

// 调用模型服务失败。text 是给人看的话，和 tts_server.py 的 AskUpstreamError 的文字一样（name＝服务的名字，默认 DeepSeek）
enum LLMError: Error, CustomStringConvertible {
    case fakeNotLocal(name: String)                       // 替身只准连本机
    case noKey(name: String)                              // 钥匙圈里没有密钥
    case http(name: String, code: Int, body: String)      // 服务回了不是 2xx 的状态
    case network(name: String, reason: String)            // 连不上
    case interrupted(name: String, reason: String)        // 回应读到一半断了
    case badResponse(name: String, reason: String)        // 回应不是预期的格式（只有不串流的调用会有）

    var text: String {
        switch self {
        case .fakeNotLocal(let name): return "替身 \(name)（--fake-engine deepseek）只能连本机的假服务器"
        case .noKey(let name): return "需要先设置 \(name) 密钥"
        case .http(let name, let code, let body): return LLMError.httpText(name, code, body)
        case .network(let name, let reason): return "无法连接 \(name)：\(reason)"
        case .interrupted(let name, let reason): return "\(name) 的回应中断：\(reason)"
        case .badResponse(let name, let reason): return "无法连接 \(name)：\(reason)"
        }
    }
    var description: String { text }

    // _deepseek_error
    static func httpText(_ name: String, _ code: Int, _ body: String) -> String {
        var detail = ""
        if let o = PJ.parse(body), case .obj = o {
            let e = o.get("error")
            if e.truthy, case .obj = e { let m = e.get("message"); detail = m.truthy ? m.pyStr : "" }
            else if e.truthy { detail = DocsPy.prefix(body, 200) }          // error 不是对象：.get 出错，退回原文的前 200 字
        } else { detail = DocsPy.prefix(body, 200) }
        let head = [401: "\(name) 密钥无效", 402: "\(name) 余额不足", 429: "\(name) 请求太频繁，请稍后再试"][code] ?? (code >= 500 ? "\(name) 服务器错误" : "\(name) 拒绝了请求")
        #if os(iOS)
        // An upstream error body can echo credentials or manuscript text.
        return "\(head)（HTTP \(code)）"
        #else
        return "\(head)（HTTP \(code)）" + (detail.isEmpty ? "" : "：\(LLMPy.quote(detail, 200))")
        #endif
    }
}

// 这个内核实例的模型服务登记处
final class LLMRegistry: @unchecked Sendable {
    private static let regLock = NSLock()
    private static var instances: [ObjectIdentifier: LLMRegistry] = [:]
    static func shared(_ app: CoreApp) -> LLMRegistry {
        regLock.lock(); defer { regLock.unlock() }
        if let r = instances[ObjectIdentifier(app)] { return r }
        let r = LLMRegistry(app)
        instances[ObjectIdentifier(app)] = r
        return r
    }

    let app: CoreApp
    // dev：开发实例（Python 的 --dev）。付费调用要 READER_DEV_ALLOW_PAID=1 才放行，也不写钥匙圈
    var dev: Bool
    // fake：替身 DeepSeek（Python 的 --fake-engine deepseek）：密钥用替身，只准连本机的假服务器，不花钱。只有开发实例才有。
    // 双副本比对时照 twin.sh 给 Python 的那一份（TWIN_FAKE_ENGINES）；其余读 READER_FAKE_ENGINES
    var fake: Bool
    // 配置文件里的一项（现取：设置改了马上生效）
    var cfg: (String) -> PJ
    var keychain = LLMKeychain.system
    static let fakeKey = "dev-fake-key"

    private init(_ app: CoreApp) {
        self.app = app
        let env = ProcessInfo.processInfo.environment
        dev = app.dev || SettingsRuntime.dev || CoreDocs.shared(app).dev
        let fakes = Set((env["TWIN_FAKE_ENGINES"] ?? env["READER_FAKE_ENGINES"] ?? "").split(separator: ",").map { String($0) })
        fake = dev && fakes.contains("deepseek")
        cfg = { CoreSpeech.shared(app).cfgGet($0) }
    }

    // ---------- 默认值（DEFAULT_CFG）----------
    static let defaultBase = "https://api.deepseek.com", defaultModel = "deepseek-flash"
    static let defaultContextTokens = 1_000_000, defaultMaxTokens = 8000
    static let deepseekLabels = ["deepseek-flash": "DeepSeek Flash", "deepseek-v4-pro": "DeepSeek V4 Pro"]      // ASK_MODEL_LABELS

    // 内建的 DeepSeek：现在的做法。静态的 builtin(_:)、providers(_:) 只看给的配置读法（SpeechCatalog 在 CoreSpeech 建好之前就要用，不能经 shared(app)）
    static func builtin(_ cfg: (String) -> PJ) -> LLMProvider {
        func or(_ k: String, _ d: String) -> PJ { let v = cfg(k); return v.truthy ? v : .str(d) }
        var chat = LLMChatSpec()
        chat.extraBody = [("thinking", .obj([("type", .str("disabled"))]))]
        return LLMProvider(id: "deepseek", name: "DeepSeek", base: or("ask_base", Self.defaultBase), model: or("ask_model", Self.defaultModel),
                           contextTokens: LLMPy.maxOne(cfg("ask_context_tokens"), Self.defaultContextTokens), maxTokens: LLMPy.maxOne(cfg("ask_max_tokens"), Self.defaultMaxTokens),
                           labels: Self.deepseekLabels, key: LLMKeyRef(account: "deepseek"), chat: chat,
                           endpoints: [.webSearch: LLMEndpoint(path: "/v1/tools/search"), .webFetch: LLMEndpoint(path: "/v1/tools/fetch"),
                                       .tts: LLMEndpoint(path: "/v1/tools/tts", speech: .deepseek), .ocr: LLMEndpoint(path: "/v1/tools/ocr"), .asr: LLMEndpoint(path: "/v1/tools/asr")])
    }

    // 配置里的一项盖在 base 上（base 是 nil 时从空白的 OpenAI 兼容服务起）
    static func merge(_ o: PJ, onto base: LLMProvider?) -> LLMProvider? {
        guard case .obj = o, let id = o.get("id").string, !id.isEmpty else { return nil }
        var p = base ?? LLMProvider(id: id, name: id, base: .str(""), model: .str(""), contextTokens: 128_000, maxTokens: 4000, key: LLMKeyRef(account: id))
        if let s = o.get("name").string, !s.isEmpty { p.name = s }
        if o.get("base").truthy { p.base = o.get("base") }
        if o.get("model").truthy { p.model = o.get("model") }
        if o.get("context_tokens").truthy { p.contextTokens = LLMPy.maxOne(o.get("context_tokens"), p.contextTokens) }
        if o.get("max_tokens").truthy { p.maxTokens = LLMPy.maxOne(o.get("max_tokens"), p.maxTokens) }
        if case .obj(let l) = o.get("labels") { for (k, v) in l { if let s = v.string { p.labels[k] = s } } }
        func price(_ k: String) -> Double? { switch o.get(k) { case .int(let i): return Double(i); case .float(let d) where d.isFinite: return d; default: return nil } }
        if o.has("price_in") { p.priceIn = price("price_in") }
        if o.has("price_hit") { p.priceHit = price("price_hit") }
        if o.has("price_out") { p.priceOut = price("price_out") }
        if case .arr(let ms) = o.get("models") { p.models = ms.compactMap { $0.string }.filter { !$0.isEmpty } }
        #if os(iOS)
        // A service configuration cannot redirect a third party to an existing phone credential.
        p.key = LLMKeyRef(account: id)
        #else
        if case .obj = o.get("key") {
            if !PreviewServices.previewBundle, let s = o.get("key").get("service").string, !s.isEmpty { p.key.service = s }
            if let s = o.get("key").get("account").string, !s.isEmpty { p.key.account = s }
        }
        #endif
        if let s = o.get("auth_header").string, !s.isEmpty { p.authHeader = s }
        if let s = o.get("auth_prefix").string { p.authPrefix = s }
        if o.has("chat") {
            let c = o.get("chat")
            if case .obj = c {
                var spec = p.chat ?? LLMChatSpec()
                if let s = c.get("path").string, !s.isEmpty { spec.path = s }
                if c.get("stream_usage").isBool { spec.streamUsage = c.get("stream_usage").isTrue }
                if c.get("tools").isBool { spec.functionCalling = c.get("tools").isTrue }
                if c.get("temperature").isBool { spec.temperature = c.get("temperature").isTrue }
                if let s = c.get("max_tokens_field").string, !s.isEmpty { spec.maxTokensField = s }
                if case .obj(let e) = c.get("extra_body") { spec.extraBody = e }
                if case .obj = c.get("usage") {
                    func paths(_ v: PJ) -> [[String]]? {
                        guard let a = v.array, !a.isEmpty else { return nil }
                        if a.allSatisfy({ $0.string != nil }) { return [a.compactMap { $0.string }] }             // 一条路径
                        let many = a.compactMap { $0.array?.compactMap { $0.string } }.filter { !$0.isEmpty }       // 几条候选
                        return many.isEmpty ? nil : many
                    }
                    if let x = paths(c.get("usage").get("prompt")) { spec.usage.prompt = x }
                    if let x = paths(c.get("usage").get("cached")) { spec.usage.cached = x }
                    if let x = paths(c.get("usage").get("completion")) { spec.usage.completion = x }
                }
                p.chat = spec
            } else if c.isNull { p.chat = nil }
        }
        for t in [LLMTask.webSearch, .webFetch, .ocr, .asr] where o.has(t.rawValue) {
            let e = o.get(t.rawValue)
            if e.isNull || e.equals("") { p.endpoints[t] = nil }
            else if let s = e.string { p.endpoints[t] = LLMEndpoint(path: s) }
            else if case .obj = e, let s = e.get("path").string, !s.isEmpty { p.endpoints[t] = LLMEndpoint(path: s, style: e.get("style").string ?? "deepseek") }
        }
        // 语音：内建 DeepSeek 的语音规格不由配置改；其余各家的要过 LLMSpeechSpec.parse，不合格就是没有语音接口
        if p.id != "deepseek", o.has(LLMTask.tts.rawValue) { p.endpoints[.tts] = LLMSpeechSpec.parse(o.get(LLMTask.tts.rawValue)) }
        return p
    }

    // 全部的服务：内建的 DeepSeek 在前，后面是配置里写的
    func providers() -> [LLMProvider] { Self.providers(cfg) }
    static func providers(_ cfg: (String) -> PJ) -> [LLMProvider] {
        var out = [builtin(cfg)]
        for o in cfg("providers").array ?? [] {
            guard let id = o.get("id").string else { continue }
            if let at = out.firstIndex(where: { $0.id == id }) { if let p = Self.merge(o, onto: out[at]) { out[at] = p } }
            else if let p = Self.merge(o, onto: nil) { out.append(p) }
        }
        return out
    }
    func provider(id: String) -> LLMProvider? { providers().first { $0.id == id } }

    private func chosen(_ task: LLMTask) -> String? {
        if let s = cfg("task_providers").get(task.rawValue).string, !s.isEmpty { return s }
        return nil
    }
    // 聊天类的事找谁（一定有：配置里写的 id 不存在、或者那一家不会聊天时退回内建的 DeepSeek）
    func provider(for task: LLMTask) -> LLMProvider {
        let all = providers()
        let want = chosen(task) ?? cfg("ask_provider").string ?? "deepseek"
        var p = all.first(where: { $0.id == want && ($0.chat != nil || !task.isChat) }) ?? all[0]
        // 这件事另选的模型（task_models）：只在它属于这一家登记的模型时用
        if let m = cfg("task_models").get(task.rawValue).string, !m.isEmpty, m == p.modelText || p.labels[m] != nil || p.models.contains(m) { p.model = .str(m) }
        return p
    }
    // 聊天以外的接口找谁；没有回 nil。语音找哪一家只问 SpeechCatalog.service
    func endpoint(_ task: LLMTask) -> (provider: LLMProvider, endpoint: LLMEndpoint)? {
        if task == .tts { let s = SpeechCatalog.service(cfg); return (s.provider, s.endpoint) }
        let all = providers()
        let id: String
        if let c = chosen(task) { id = c }
        else if task == .webSearch || task == .webFetch { id = provider(for: .ask).id }
        else { id = "deepseek" }
        guard let p = all.first(where: { $0.id == id }), let e = p.endpoints[task] else { return nil }
        return (p, e)
    }

    // ---------- 付费调用的守门、密钥 ----------
    // paid_allowed／require_paid
    var paidAllowed: Bool { !dev || PreviewServices.allowed }
    func requirePaid(_ what: String) throws {
        if !paidAllowed { NSLog("ReaderCore：[dev] 挡下付费调用：%@", what); throw LLMPaidBlocked() }
    }
    // secret_get：钥匙圈里这一家的密钥，没有回空字串
    func secret(_ p: LLMProvider) -> String { keychain.read(p.key.service, p.key.account) }
    func secret(account: String) -> String { keychain.read(LLMKeychain.service, account) }
    // 这一家能不能用了（ask_info 的 configured）：替身算已设置
    func configured(_ p: LLMProvider) -> Bool { fake || !secret(p).isEmpty }

    // DeepSeekStream._endpoint、ask_cloud_tool 开头那一段：这一次调用用的地址和密钥。
    // 替身：只准本机的地址，密钥是 dev-fake-key；否则先过付费的守门（开发实例挡下），再读钥匙圈
    func access(_ p: LLMProvider, what: String) throws -> (base: String, key: String) {
        let base = p.baseURL
        if fake {
            let host = LLMURL.split(base).hostname
            guard host == "127.0.0.1" || host == "localhost" else { throw LLMError.fakeNotLocal(name: p.name) }
            return (base, Self.fakeKey)
        }
        try requirePaid(what)
        let key = secret(p)
        if key.isEmpty { throw LLMError.noKey(name: p.name) }
        return (base, key)
    }

    // ask_info：问 AI 分页需要的设置（GET docs/{id}/ask 的 info）。默认配置下和 Python 的回应相同。
    // 现在 GET docs/{id}/ask 用的是 RoutesNotes 里自己的那一份（只认 DeepSeek）；改用别家时那边要换成调用这里
    func askInfo() -> PJ {
        let p = provider(for: .ask)
        return .obj([("model", p.model), ("label", .str(p.label)), ("context_tokens", .int(p.contextTokens)), ("max_tokens", .int(p.maxTokens)),
                     ("rounds", .int(AskText.rounds)), ("safety_tokens", .int(AskText.safetyTokens)),
                     ("system_tokens", .int(AskText.estTokens(AskText.system) + AskText.fixedTokens)),
                     ("configured", .bool(configured(p))), ("paid_allowed", .bool(fake || paidAllowed)),
                     ("tool_labels", .obj(AskToolDefs.order.map { ($0, .str(AskToolDefs.labels[$0] ?? $0)) }))])
    }
}

// Python 的几个小行为
enum LLMPy {
    // re.sub(r"\s+", " ", str(s or "")).strip()，超过 limit 截断加「…」（_ask_quote）
    static func quote(_ s: String, _ limit: Int) -> String {
        var out: [Unicode.Scalar] = [], gap = false
        for u in s.unicodeScalars {
            if DocsPy.isSpace(u) { gap = true; continue }
            if gap, !out.isEmpty { out.append(" ") }
            gap = false
            out.append(u)
        }
        return out.count <= limit ? DocsPy.str(out) : DocsPy.str(out[0..<limit]) + "…"
    }
    static func quote(_ v: PJ, _ limit: Int) -> String { quote(v.truthy ? v.pyStr : "", limit) }

    // int(v)：小数去尾、文字照十进制读、真假值是 1 和 0；读不成回 nil
    static func int(_ v: PJ) -> Int? {
        switch v {
        case .int(let i): return i
        case .bool(let b): return b ? 1 : 0
        case .float(let d): return d.isFinite && abs(d) < 9e18 ? Int(d.rounded(.towardZero)) : nil
        case .big(let s): return s.hasPrefix("-") ? Int.min : Int.max
        case .str(let s): return SettingsPy.int(s)
        default: return nil
        }
    }
    // max(1, int(v or 默认))
    static func maxOne(_ v: PJ, _ fallback: Int) -> Int { max(1, (v.truthy ? int(v) : nil) ?? fallback) }
    // int(v or 0)
    static func intOrZero(_ v: PJ) -> Int { v.truthy ? (int(v) ?? 0) : 0 }

    // 对象里照路径取值；中途不是对象就是 null
    static func dig(_ v: PJ, _ path: [String]) -> PJ {
        var cur = v
        for k in path { if case .obj = cur { cur = cur.get(k) } else { return .null } }
        return cur
    }
    // 几条候选的路径里第一个不是 null 的
    static func first(_ v: PJ, _ paths: [[String]]) -> PJ {
        for p in paths { let x = dig(v, p); if !x.isNull { return x } }
        return .null
    }

    // bytes.decode("utf-8", "ignore")：坏的字节丢掉（好的 U+FFFD 留着）
    static func decodeIgnore(_ d: Data) -> String {
        if let s = String(data: d, encoding: .utf8) { return s }
        var out = String.UnicodeScalarView(), codec = UTF8(), it = d.makeIterator()
        loop: while true {
            switch codec.decode(&it) {
            case .scalarValue(let u): out.append(u)
            case .emptyInput: break loop
            case .error: continue
            }
        }
        return String(out)
    }
    // bytes.decode("utf-8", "replace")
    static func decodeReplace(_ d: Data) -> String { String(decoding: d, as: UTF8.self) }

    // json.dumps(v)（ensure_ascii=True）：空格到 ~ 以外的字写成 \uXXXX（BMP 以外是一对代理码位）
    static func dumpsASCII(_ v: PJ) -> String {
        var out = ""
        out.reserveCapacity(256)
        for u in v.dumps().unicodeScalars {
            if u.value < 0x7F { out.unicodeScalars.append(u) }          // DEL（0x7F）也转义
            else if u.value < 0x10000 { out += String(format: "\\u%04x", u.value) }
            else { let x = u.value - 0x10000; out += String(format: "\\u%04x\\u%04x", 0xD800 + (x >> 10), 0xDC00 + (x & 0x3FF)) }
        }
        return out
    }
    // json.dumps(v, ensure_ascii=False, indent=2)
    static func dumpsIndent(_ v: PJ, _ indent: Int = 2, _ level: Int = 0) -> String {
        let pad = String(repeating: " ", count: indent * (level + 1)), end = String(repeating: " ", count: indent * level)
        switch v {
        case .arr(let a):
            if a.isEmpty { return "[]" }
            return "[\n" + a.map { pad + dumpsIndent($0, indent, level + 1) }.joined(separator: ",\n") + "\n" + end + "]"
        case .obj(let o):
            if o.isEmpty { return "{}" }
            return "{\n" + o.map { pad + PJ.str($0.0).dumps() + ": " + dumpsIndent($0.1, indent, level + 1) }.joined(separator: ",\n") + "\n" + end + "}"
        default: return v.dumps()
        }
    }

    // [String: Any]（别组的函数回的、键没有顺序）→ 有顺序的 PJ：order 里列到的键照这个顺序放在前面，其余照字母顺序
    static func ordered(_ v: Any?, _ order: [String] = []) -> PJ {
        guard let v, !(v is NSNull) else { return .null }
        if let o = v as? [String: Any] {
            let rest = o.keys.filter { !order.contains($0) }.sorted { DocsPy.less($0, $1) }
            return .obj((order.filter { o[$0] != nil } + rest).map { ($0, ordered(o[$0], order)) })
        }
        if let a = v as? [Any] { return .arr(a.map { ordered($0, order) }) }
        if let s = v as? String { return .str(s) }
        if let s = v as? NotesLoneString { return .str(s.replaced) }
        if let n = v as? NotesBigInt { return .big((n.negative ? "-" : "") + n.digits) }
        if let n = v as? NSDecimalNumber { return .big(n.stringValue) }
        if let n = v as? NSNumber {
            if JSONKind.isBool(n) { return .bool(n.boolValue) }
            if CFNumberIsFloatType(n) { return .float(n.doubleValue) }
            if n.compare(NSNumber(value: Int.max)) == .orderedDescending { return .big(n.stringValue) }
            return .int(n.intValue)
        }
        return .null
    }

    // 对一个不是对象的值调用 .get 时 Python 的话
    static func noGet(_ v: PJ) -> String { "'\(v.typeName)' object has no attribute 'get'" }
}

// urllib.parse.urlsplit 里和主机名有关的部分（Python 3.12）
enum LLMURL {
    struct Parts { var scheme = "", netloc = "", hostname: String? = nil, error: String? = nil }

    static func split(_ raw: String) -> Parts {
        var out = Parts()
        // 开头的控制字符与空格去掉；网址里的 Tab、换行去掉
        var a = Array(raw.unicodeScalars)
        while let f = a.first, f.value <= 0x20 { a.removeFirst() }
        a.removeAll { $0 == "\t" || $0 == "\n" || $0 == "\r" }
        var url = a
        if let i = url.firstIndex(of: ":"), i > 0, url[0].isASCII, url[0].properties.isAlphabetic,
           url[0..<i].allSatisfy({ c in c.isASCII && (c.properties.isAlphabetic || (c.value >= 0x30 && c.value <= 0x39) || c == "+" || c == "-" || c == ".") }) {
            out.scheme = DocsPy.str(url[0..<i]).lowercased()
            url = Array(url[(i + 1)...])
        }
        guard url.count >= 2, url[0] == "/", url[1] == "/" else { return out }
        var end = url.count
        for (k, c) in url.enumerated() where k >= 2 && (c == "/" || c == "?" || c == "#") { end = k; break }
        let netloc = Array(url[2..<end])
        out.netloc = DocsPy.str(netloc)
        let open = netloc.contains("["), close = netloc.contains("]")
        if open != close { out.error = "Invalid IPv6 URL"; return out }
        if open {
            // _check_bracketed_host：方括号里要是 IPv6 地址（或 v 开头的未来格式）
            let inner = Array(netloc.split(separator: "[", maxSplits: 1, omittingEmptySubsequences: false).last ?? [])
            let host = DocsPy.str(inner.prefix { $0 != "]" })
            if host.hasPrefix("v") {
                if host.range(of: #"^v[a-fA-F0-9]+\..+$"#, options: .regularExpression) == nil { out.error = "IPvFuture address is invalid"; return out }
            } else {
                var buf = in6_addr(), buf4 = in_addr()
                let bare = host.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? host
                if inet_pton(AF_INET, host, &buf4) == 1 { out.error = "An IPv4 address cannot be in brackets"; return out }
                if inet_pton(AF_INET6, bare, &buf) != 1 { out.error = "\(DocsPy.repr(host)) does not appear to be an IPv4 or IPv6 address"; return out }
            }
        }
        // _checknetloc：主机名经 NFKC 之后不能多出 /?#@: 这些字
        if !netloc.allSatisfy({ $0.isASCII }) {
            var n = out.netloc.replacingOccurrences(of: "@", with: "").replacingOccurrences(of: ":", with: "").replacingOccurrences(of: "#", with: "").replacingOccurrences(of: "?", with: "")
            let k = DocsPy.nfkc(n)
            if !DocsPy.same(n, k), k.unicodeScalars.contains(where: { "/?#@:".unicodeScalars.contains($0) }) {
                n = out.netloc
                out.error = "netloc '\(n)' contains invalid characters under NFKC normalization"; return out
            }
        }
        // hostname
        var info = netloc
        if let at = info.lastIndex(of: "@") { info = Array(info[(at + 1)...]) }
        var host: [Unicode.Scalar]
        if let b = info.firstIndex(of: "[") { host = Array(info[(b + 1)...].prefix { $0 != "]" }) }
        else { host = Array(info.prefix { $0 != ":" }) }
        if host.isEmpty { return out }
        if let pct = host.firstIndex(of: "%") { out.hostname = DocsPy.str(host[0..<pct]).lowercased() + DocsPy.str(host[pct...]) }
        else { out.hostname = DocsPy.str(host).lowercased() }
        return out
    }
}
