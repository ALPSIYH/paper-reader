import Foundation
import Security

// 合成引擎：只有云端这一条。照 tts_server.py 的 synth_cloud、CloudError、_cloud_error_kind、require_paid、Engines.synth。
// 找哪一家、它的地址、路径、声音表、认证头、密钥都取自 SynthTarget（一家语音服务在某一刻的快照）。请求与回应有两种格式（LLMEndpoint.style）：
//   deepseek（默认，内建的 DeepSeek）：POST {ask_base}/v1/tools/tts，JSON {text, voice_id, format:"pcm"}，回应本体是 24 kHz 单声道 16 位的 PCM。
//     密钥用问 AI 的 DeepSeek 密钥（钥匙圈账号 deepseek）。
//   openai（OpenAI 兼容接口）：POST {base}/audio/speech，JSON {model, input, voice, response_format}，回应本体是 PCM 或 WAV。

// CloudError：kind 是 auth（密钥无效）、quota（额度用完）、network（连不上，30 秒后重试）、engine（回应格式不对）
struct SynthCloudError: Error, CustomStringConvertible {
    let kind: String, message: String
    var description: String { message }
}
// PaidCallBlocked：开发实例默认不调用付费服务
struct SynthPaidBlocked: Error, CustomStringConvertible {
    static let message = PreviewServices.paidOffMessage          // PAID_BLOCKED_MSG
    var description: String { SynthPaidBlocked.message }
}

// 一家语音服务在某一刻的完整快照：合成、测试连接、记用量、记验证都只认它。地址、规格、密钥属于同一家
struct SynthTarget: Sendable {
    let service: SpeechService
    let base: String                         // 已去掉结尾的斜线
    let hasKey: @Sendable () -> Bool         // 密钥在不在（内建的 DeepSeek 只问钥匙圈里有没有这一项，不读内容；别家读登记处的钥匙圈）
    let key: @Sendable () -> String          // 守门之后、真的要调用时才读
}

final class SynthEngine: @unchecked Sendable {
    static let quotaHints = ["quota", "arrearage", "insufficient", "exhaust", "balance", "額度", "欠費"]

    // dev：开发实例（付费调用要 READER_DEV_ALLOW_PAID=1 才放行）。fake：替身引擎（--fake-engine cloud；应用里永远是假）
    var dev: Bool
    var fake: Bool
    // 现用的那一家语音服务此刻的快照（每次调用时现取：设置、密钥改了马上生效）。调度、整篇生成、测试连接要「现用的一家」都问它；
    // 检查工具换掉它，指到本机的假服务
    var target: () -> SynthTarget
    // 配置里的 normalize_db（每次调用时现取）
    var normalizeDB: () -> Double?
    var timeout: TimeInterval = 120

    init(dev: Bool, fake: Bool, target: @escaping () -> SynthTarget, normalizeDB: @escaping () -> Double?) {
        self.dev = dev; self.fake = fake; self.target = target; self.normalizeDB = normalizeDB
    }

    // secret_get("deepseek")：钥匙圈里的密钥（和 Python 的 secret_get 同一项）；没有回空字串。结果在进程里记住（Python 的 _secret_cache）。
    // 只在真的要调用时读，不记进日志
    private static let keyLock = NSLock()
    private static var cachedKey: String?
    static func keychainKey() -> String {
        #if os(iOS)
        return LLMKeychain.system.read(LLMKeychain.service, "deepseek")
        #else
        keyLock.lock(); defer { keyLock.unlock() }
        if let k = cachedKey { return k }
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: "deepseek", kSecAttrService as String: LLMKeychain.service,
                                kSecMatchLimit as String: kSecMatchLimitOne, kSecReturnData as String: true]
        var out: CFTypeRef?
        var v = ""
        if SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data { v = DocsPy.strip(String(decoding: d, as: UTF8.self)) }
        cachedKey = v
        return v
        #endif
    }
    // 密钥换了（POST keys）：忘掉记住的那一个，下一次调用重新读钥匙圈
    static func forgetKey() { keyLock.lock(); cachedKey = nil; keyLock.unlock() }

    // paid_allowed／require_paid
    var paidAllowed: Bool { !dev || PreviewServices.allowed }
    func requirePaid() throws { if !paidAllowed { throw SynthPaidBlocked() } }

    // _cloud_error_kind
    static func errorKind(_ code: Int, _ body: String) -> String {
        let low = body.lowercased()
        if code == 402 || ([401, 403, 429].contains(code) && quotaHints.contains { low.contains($0) }) { return "quota" }
        if code == 401 || code == 403 { return "auth" }
        return code == 429 || code >= 500 ? "network" : "engine"
    }
    // bytes[:n].decode("utf-8", "ignore")
    private static func decodeIgnore(_ d: Data) -> String {
        String(String(decoding: d, as: UTF8.self).unicodeScalars.filter { $0 != "\u{FFFD}" })
    }

    // 请求的内容，照这一家接口的格式。写法都是 json.dumps(…, ensure_ascii=False)：键的顺序、", " 与 ": " 的分隔照 Python
    //   deepseek：{text, voice_id, format}
    //   openai：  {model, input, voice, response_format}
    static func requestBody(_ e: LLMEndpoint, text: String, voice: String) -> Data {
        let format = PJ.str(e.speech?.format ?? "pcm")
        let body: PJ = e.style == "openai"
            ? .obj([("model", .str(e.speech?.model ?? "")), ("input", .str(text)), ("voice", .str(voice)), ("response_format", format)])
            : .obj([("text", .str(text)), ("voice_id", .str(voice)), ("format", format)])
        return Data(body.dumps().utf8)
    }
    // 回应的本体 → 24 kHz 的 WAV。RIFF 开头的当 WAV 读（任何采样率），其余当原始 PCM（采样率是这一家规格里写的，默认 24 kHz）。
    // openai 格式多一道检查：回应声明自己是 MP3、Ogg、AAC、FLAC（contentType，已转小写），或开头是这几种文件的标记，就不当 PCM 读
    // （不然存下来的是一段噪音）。开头两个字节不拿来认 MP3：很小的负数采样开头正是 FF FF、FF Ex，会把正常的 PCM 认错
    static func decodeAudio(_ data: Data, contentType: String, _ e: LLMEndpoint) throws -> Data {
        if e.style == "openai", ["mpeg", "mp3", "ogg", "opus", "aac", "flac"].contains(where: { contentType.contains($0) })
            || ["ID3", "OggS", "fLaC"].contains(where: { data.starts(with: $0.utf8) }) {
            throw SynthCloudError(kind: "engine", message: "回应不是 PCM 或 WAV" + (contentType.isEmpty ? "" : "（\(contentType)）"))
        }
        if data.prefix(4).elementsEqual("RIFF".utf8) { return try SynthAudio.resampleWav(data) }
        let rate = e.speech?.sampleRate ?? SynthAudio.sampleRate
        return rate == SynthAudio.sampleRate ? SynthAudio.pcmToWav(data) : try SynthAudio.resampleWav(SynthAudio.pcmToWav(data, rate: rate))
    }

    // synth_cloud：调用这一家的语音合成一段，回 24 kHz 的 WAV。请求的地址是 t.base + t.service.endpoint.path。
    // started：请求发出之后把它交给调用的一方（调度记着，设置改了时用它取消在途的请求；取消了的请求在这里以 network 错误结束）
    func synthCloud(_ text: String, _ voice: String, _ t: SynthTarget, started: ((URLSessionTask) -> Void)? = nil) throws -> Data {
        try requirePaid()
        let key = t.key()
        if key.isEmpty { throw SynthCloudError(kind: "auth", message: "尚未设置 \(t.service.name) 密钥") }
        // 不认得的声音退成默认声音（声音表是这一家的）
        let vid = t.service.voices.contains(where: { DocsPy.same($0, voice) }) ? voice : t.service.defaultVoice
        let url = t.base + t.service.endpoint.path
        guard let u = URL(string: url) else { throw SynthCloudError(kind: "network", message: "\(url) → unknown url type") }
        var req = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.httpBody = SynthEngine.requestBody(t.service.endpoint, text: text, voice: vid)
        req.setValue(t.service.provider.authPrefix + key, forHTTPHeaderField: t.service.provider.authHeader)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let sem = DispatchSemaphore(value: 0)
        var got: (Data?, URLResponse?, Error?)
        let task = SynthEngine.session.dataTask(with: req) { d, r, e in got = (d, r, e); sem.signal() }
        guard PreviewServices.startRequest(task) else { throw SynthPaidBlocked() }
        started?(task)
        sem.wait()
        if let e = got.2 { throw SynthCloudError(kind: "network", message: "\(url) → \(e.localizedDescription)") }
        guard let http = got.1 as? HTTPURLResponse else { throw SynthCloudError(kind: "network", message: "\(url) → no response") }
        let data = got.0 ?? Data()
        if !(200..<300).contains(http.statusCode) {
            let msg = DocsPy.prefix(SynthEngine.decodeIgnore(data), 300)
            #if os(iOS)
            let last = "\(t.service.name) 未返回音频（HTTP \(http.statusCode)）"
            #else
            let last = "\(url) → HTTP \(http.statusCode): \(msg)"
            #endif
            throw SynthCloudError(kind: SynthEngine.errorKind(http.statusCode, msg), message: last)
        }
        let ctype = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        if ctype.contains("json") || data.first == UInt8(ascii: "{") {          // 出错时回的是 JSON
            #if os(iOS)
            throw SynthCloudError(kind: "engine", message: "\(t.service.name) 的回应没有音频。")
            #else
            throw SynthCloudError(kind: "engine", message: "\(url) → 回应没有音频：\(SynthEngine.decodeIgnore(data.prefix(200)))")
            #endif
        }
        if data.count < 2000 { throw SynthCloudError(kind: "engine", message: "\(url) → 回传的音频太短（\(data.count) 字节）") }
        do { return try SynthEngine.decodeAudio(data, contentType: ctype, t.service.endpoint) }
        catch let e as SynthCloudError { throw SynthCloudError(kind: e.kind, message: "\(url) → \(e.message)") }
        catch { throw SynthEngineFailure(message: "\(error)") }
    }
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.requestCachePolicy = .reloadIgnoringLocalCacheData; c.urlCache = nil
        c.httpCookieStorage = nil; c.httpShouldSetCookies = false
        #if os(iOS)
        return URLSession(configuration: c, delegate: NoRedirectDelegate(), delegateQueue: nil)
        #else
        return URLSession(configuration: c)
        #endif
    }()

    // Engines.synth 的云端一支：回（WAV、机器、是不是真的调用了引擎）。替身：等 0.3 秒，回 fake_wav；真的：合成、修剪并调音量
    func synth(_ text: String, _ voice: String, _ t: SynthTarget, started: ((URLSessionTask) -> Void)? = nil) throws -> (wav: Data, machine: String, real: Bool) {
        if fake {
            Thread.sleep(forTimeInterval: 0.3)
            return (SynthAudio.fakeWav(text, secondsPerWeight: 0.21), "cloud", false)
        }
        let raw = try synthCloud(text, voice, t, started: started)
        do { return (try SynthAudio.normalizeWav(raw, targetDB: normalizeDB()), "cloud", true) }
        catch { throw SynthEngineFailure(message: "\(error)") }
    }
}

// 引擎出了别的错（Python 的 except Exception 那一支）：这一段算失败，kind 是 engine
struct SynthEngineFailure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}
