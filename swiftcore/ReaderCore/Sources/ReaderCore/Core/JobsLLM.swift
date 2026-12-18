import Foundation

// 这一组（划词翻译、摘要、概览、标实证章节、语音输入）调用模型的唯一出口。
// chatOnce 走通用的服务商一层（LLMRegistry：哪一家、地址、模型、密钥位置、认证头、请求里的栏位、用量栏位）；
// 默认配置就是 DeepSeek，送出的内容和 Python 逐字节相同。回应的解读仍照 Python 的 deepseek_chat 一步一步走（连它会崩的地方）。
// importJSON、asr 还是 Python 的原样（地址写死或格式只有 DeepSeek 一种），没有接通用层。
// 来源是 Python 的这几个函数：
//   JobsLLM.chatOnce    ← paperlib_server.deepseek_chat（一次不串流的 /chat/completions）
//   JobsLLM.importJSON  ← pdf_import.DeepSeek.json（标实证章节用的那个客户端：键的顺序、转义、重试都和上面不同）
//   JobsLLM.asr         ← paperlib_build.PaperBuilds.asr 里的那次上传
// 通用的服务商一层做好之后，只要改这三个函数的里面；外面的调用处不动。
// 送出去的内容要和 Python 逐字节相同：键的顺序、数字的写法、", " 与 ": " 的分隔都照 json.dumps。

// PaidCallBlocked：开发实例默认不调用付费服务。接口那一层回 403 {"error", "paid_blocked": true}
struct JobsPaidBlocked: Error, CustomStringConvertible {
    static let message = PreviewServices.paidOffMessage          // PAID_BLOCKED_MSG
    var description: String { JobsPaidBlocked.message }
}

// Python 里没有被接住的例外（接口那一层回 500「服务器错误：…」；工作里算「未预期的错误」）
struct JobsPyError: Error, CustomStringConvertible {
    let type: String, message: String
    var description: String { message }
}

enum JobsLLM {
    static let defaultBase = "https://api.deepseek.com"      // DEFAULT_CFG["ask_base"]
    static let defaultModel = "deepseek-flash"               // DEFAULT_CFG["ask_model"]
    static let importModel = "deepseek-flash"                // pdf_import.MODEL
    static let importBase = "https://api.deepseek.com"       // pdf_import.API_BASE

    // ---- 可以换掉的几样（检查程序用；应用里不用动）----
    // 密钥：默认读钥匙圈（和 Python 的 secret_get("deepseek") 同一项）。只在真的要调用时读
    static var keyProvider: () -> String = { SynthEngine.keychainKey() }
    // 检查程序换掉了 keyProvider 时为真：这时聊天也用它；平时聊天的密钥照那一家登记的钥匙圈位置读
    static var keyOverridden = false
    // pdf_import 那个客户端的地址是写死的（不读配置）；检查程序指到本机的假服务
    static var importBaseOverride: String?
    // deepseek_chat 和语音输入的地址本来读配置的 ask_base；检查程序可以直接指定（例如指到没有人听的端口）
    static var chatBaseOverride: String?
    // 失败后等几秒再试（pdf_import.DeepSeek.json 的 time.sleep）：检查程序设成 0
    static var sleepScale = 1.0

    // ---- 守门（照 tts_server 的 ask_fake、require_paid、secret_get）----
    // 替身引擎（--fake-engine deepseek）：双副本比对时看 twin.sh 给的 TWIN_FAKE_ENGINES，否则看 CoreDocs.fakeEngines
    static func fake(_ app: CoreApp) -> Bool {
        if let t = ProcessInfo.processInfo.environment["TWIN_FAKE_ENGINES"] { return t.split(separator: ",").contains("deepseek") }
        return CoreDocs.shared(app).fakeEngines.contains("deepseek")
    }
    static func paidAllowed(_ app: CoreApp) -> Bool { !CoreDocs.shared(app).dev || PreviewServices.allowed }
    static func requirePaid(_ app: CoreApp, _ what: String) throws {
        if !paidAllowed(app) { NSLog("ReaderCore：[dev] 挡下付费调用：%@", what); throw JobsPaidBlocked() }
    }
    // PaperBuilds._key：做得了就回密钥；替身引擎回 nil；开发实例挡下；没有密钥是 409
    static func key(_ app: CoreApp, _ what: String) throws -> String? {
        if fake(app) { return nil }
        try requirePaid(app, what)
        let k = keyProvider()
        if k.isEmpty { throw ApiError(409, "需要先设置 DeepSeek 密钥（设置 › 密钥与用量）", ["need_key": true]) }
        return k
    }
    static func cfgString(_ app: CoreApp, _ k: String) -> String? { (app.config[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
    // (cfg.get("ask_base") or 默认).rstrip("/")
    static func base(_ app: CoreApp) -> String {
        var b = chatBaseOverride ?? cfgString(app, "ask_base") ?? defaultBase
        while b.hasSuffix("/") { b.removeLast() }
        return b
    }

    // Usage.add：记进 usage 表（每天每种用量）
    static func usageAdd(_ app: CoreApp, _ kind: String, _ amount: Int) {
        guard amount != 0 else { return }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = .current; f.dateFormat = "yyyy-MM-dd"
        _ = try? app.db.tx {
            try app.db.run("INSERT INTO usage(day, kind, amount) VALUES(?,?,?) ON CONFLICT(day, kind) DO UPDATE SET amount=amount+excluded.amount", [f.string(from: Date()), kind, amount])
        }
    }

    // ---- 一次 HTTP 请求（同步；在背景线程或接口的处理函数里调用）----
    enum Outcome { case ok(Int, Data), failed(String) }       // failed：Python 的 URLError／OSError 的那句话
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
    static func post(_ url: String, body: Data, headers: [(String, String)], timeout: TimeInterval) -> Outcome {
        guard let u = URL(string: url), let scheme = u.scheme, ["http", "https"].contains(scheme) else { return .failed("unknown url type: '\(url)'") }
        var req = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.httpBody = body
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let sem = DispatchSemaphore(value: 0)
        var got: (Data?, URLResponse?, Error?)
        let task = session.dataTask(with: req) { d, r, e in got = (d, r, e); sem.signal() }
        guard PreviewServices.startRequest(task) else { return .failed("本次运行的付费服务已关闭，可在「设置 › 通用」开启") }
        sem.wait()
        if let e = got.2 as NSError? {
            // Python 的说法（urllib 的 URLError.reason、socket 的超时）；其余的用系统的说明
            switch e.code {
            case NSURLErrorTimedOut: return .failed("timed out")
            case NSURLErrorCannotConnectToHost: return .failed("[Errno 61] Connection refused")
            case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: return .failed("[Errno 8] nodename nor servname provided, or not known")
            default: return .failed(e.localizedDescription)
            }
        }
        guard let http = got.1 as? HTTPURLResponse else { return .failed("no response") }
        return .ok(http.statusCode, got.0 ?? Data())
    }
    // bytes.decode("utf-8", "ignore")
    static func decodeIgnore(_ d: Data) -> String {
        var v = String.UnicodeScalarView()
        for u in String(decoding: d, as: UTF8.self).unicodeScalars where u != "\u{FFFD}" { v.append(u) }
        return String(v)
    }

    // _ask_quote：空白压成一个空格，太长截掉加「…」
    static func askQuote(_ s: String, _ limit: Int) -> String {
        let t = PLPy.strip(PLPy.oneSpace(s))
        return PLPy.len(t) <= limit ? t : PLPy.prefix(t, limit) + "…"
    }
    // _deepseek_error
    static func deepseekError(_ code: Int, _ body: String, name: String = "DeepSeek") -> String {
        var detail = ""
        if let v = PJ.parse(body), case .obj = v {
            let e = v.get("error")
            if !e.truthy { detail = "" }
            else if case .obj = e { let m = e.get("message"); detail = m.truthy ? m.pyStr : "" }
            else { detail = PLPy.prefix(body, 200) }                    // (…).get 出错：照 except 那一支
        } else { detail = PLPy.prefix(body, 200) }
        let head = [401: "\(name) 密钥无效", 402: "\(name) 余额不足", 429: "\(name) 请求太频繁，请稍后再试"][code] ?? (code >= 500 ? "\(name) 服务器错误" : "\(name) 拒绝了请求")
        #if os(iOS)
        // An upstream error body can echo credentials or manuscript text.
        return "\(head)（HTTP \(code)）"
        #else
        return "\(head)（HTTP \(code)）" + (detail.isEmpty ? "" : "：\(askQuote(detail, 200))")
        #endif
    }
    // json.loads(回应的文字)：开头有 BOM 时 Python 不收
    static func loads(_ text: String) -> PJ? { text.unicodeScalars.first == "\u{FEFF}" ? nil : PJ.parse(text) }
    // json.loads 失败时的那句话（ValueError）：照 Python 3.12 的解码器走一遍，找到它会停下来的地方和说法
    static func jsonErrorText(_ text: String) -> String {
        if text.unicodeScalars.first == "\u{FEFF}" { return "Unexpected UTF-8 BOM (decode using utf-8-sig): line 1 column 1 (char 0)" }
        let u = Array(text.unicodeScalars), n = u.count
        struct Stop: Error { let msg: String, at: Int }
        func ws(_ i: Int) -> Int { var i = i; while i < n, u[i] == " " || u[i] == "\t" || u[i] == "\n" || u[i] == "\r" { i += 1 }; return i }
        func hex(_ c: Unicode.Scalar) -> Bool { (c >= "0" && c <= "9") || (c >= "a" && c <= "f") || (c >= "A" && c <= "F") }
        func digit(_ i: Int) -> Bool { i < n && u[i] >= "0" && u[i] <= "9" }
        func word(_ i: Int, _ w: String) -> Bool { let a = Array(w.unicodeScalars); return i + a.count <= n && Array(u[i..<(i + a.count)]) == a }
        func string(_ start: Int) throws -> Int {              // start：开头引号之后；回结尾引号之后
            let begin = start - 1
            var i = start
            while true {
                guard i < n else { throw Stop(msg: "Unterminated string starting at", at: begin) }
                let c = u[i]
                if c == "\"" { return i + 1 }
                if c.value < 0x20 { throw Stop(msg: "Invalid control character at", at: i) }
                if c != "\\" { i += 1; continue }
                i += 1
                guard i < n else { throw Stop(msg: "Unterminated string starting at", at: begin) }
                if u[i] != "u" {
                    guard "\"\\/bfnrt".unicodeScalars.contains(u[i]) else { throw Stop(msg: "Invalid \\escape", at: i - 1) }
                    i += 1; continue
                }
                guard i + 4 < n, (1...4).allSatisfy({ hex(u[i + $0]) }) else { throw Stop(msg: "Invalid \\uXXXX escape", at: i - 1 + 1) }
                i += 5
            }
        }
        func value(_ i: Int) throws -> Int {
            guard i < n else { throw Stop(msg: "Expecting value", at: i) }
            switch u[i] {
            case "\"": return try string(i + 1)
            case "{":
                var k = ws(i + 1)
                if k < n, u[k] == "}" { return k + 1 }
                while true {
                    guard k < n, u[k] == "\"" else { throw Stop(msg: "Expecting property name enclosed in double quotes", at: k) }
                    k = ws(try string(k + 1))
                    guard k < n, u[k] == ":" else { throw Stop(msg: "Expecting ':' delimiter", at: k) }
                    k = ws(try value(ws(k + 1)))
                    if k < n, u[k] == "}" { return k + 1 }
                    guard k < n, u[k] == "," else { throw Stop(msg: "Expecting ',' delimiter", at: k) }
                    k = ws(k + 1)
                }
            case "[":
                var k = ws(i + 1)
                if k < n, u[k] == "]" { return k + 1 }
                while true {
                    k = ws(try value(k))
                    if k < n, u[k] == "]" { return k + 1 }
                    guard k < n, u[k] == "," else { throw Stop(msg: "Expecting ',' delimiter", at: k) }
                    k = ws(k + 1)
                }
            default:
                for w in ["null", "true", "false", "NaN", "Infinity", "-Infinity"] where word(i, w) { return i + w.unicodeScalars.count }
                var k = i
                if k < n, u[k] == "-" { k += 1 }
                guard digit(k) else { throw Stop(msg: "Expecting value", at: i) }
                if u[k] == "0" { k += 1 } else { while digit(k) { k += 1 } }
                if k < n, u[k] == ".", digit(k + 1) { k += 1; while digit(k) { k += 1 } }
                if k < n, u[k] == "e" || u[k] == "E" {
                    var e = k + 1
                    if e < n, u[e] == "+" || u[e] == "-" { e += 1 }
                    if digit(e) { while digit(e) { e += 1 }; k = e }
                }
                return k
            }
        }
        var stop = Stop(msg: "Expecting value", at: 0)
        do {
            let end = ws(try value(ws(0)))
            stop = Stop(msg: end < n ? "Extra data" : "Expecting value", at: end < n ? end : 0)
        } catch let e as Stop { stop = e } catch {}
        let at = min(stop.at, n)
        var line = 1, col = at + 1
        for k in 0..<at where u[k] == "\n" { line += 1; col = at - k }
        return "\(stop.msg): line \(line) column \(col) (char \(stop.at))"
    }
    // int(v or 0)：整数、小数（去掉小数部分）、数字的文字；别的丢例外
    static func pyInt(_ v: PJ) throws -> Int {
        if !v.truthy { return 0 }
        switch v {
        case .int(let i): return i
        case .bool(let b): return b ? 1 : 0
        case .float(let d): if d.isFinite, abs(d) < 9e18 { return Int(d.rounded(.towardZero)) }; throw JobsPyError(type: d.isNaN ? "ValueError" : "OverflowError", message: "cannot convert float to integer")
        case .str(let s): if let n = PLPy.int(s) { return n }; throw JobsPyError(type: "ValueError", message: "invalid literal for int() with base 10: \(JobsPy.repr(s))")
        case .big: throw JobsPyError(type: "OverflowError", message: "Python int too large to convert to SQLite INTEGER")
        default: throw JobsPyError(type: "TypeError", message: "int() argument must be a string, a bytes-like object or a real number, not '\(v.typeName)'")
        }
    }

    // ---- deepseek_chat ----
    // 合同：
    //   messages   [(role, content)]，照顺序送
    //   回         (文字（去掉前后空白，不会是空的）, usage（模型回的 usage 对象原样；替身是三个 0）)
    //   替身引擎   不联网：jsonMode 回 "{}"，否则回 "【替身译文】" + 最后一条 user 内容的前 200 字
    //   出错       JobsPaidBlocked（开发实例）；ApiError 409 need_key（没有密钥）；ApiError 502（服务拒绝、连不上、没有内容）
    //   用量       ds_in／ds_hit／ds_out 记进 usage 表
    static func chatOnce(app: CoreApp, messages: [(role: String, content: String)], maxTokens: Int = 2000, what: String = "DeepSeek", jsonMode: Bool = false,
                         timeout: TimeInterval = 180, temperature: Double = 0.2, task: LLMTask = .chat,
                         onUsage: ((LLMProvider, PJ) -> Void)? = nil) throws -> (text: String, usage: PJ) {
        let registry = LLMRegistry.shared(app)
        let p = registry.provider(for: task)
        if fake(app) {
            let last = messages.last { $0.role == "user" }?.content ?? ""
            return (jsonMode ? "{}" : "【替身译文】" + PLPy.prefix(last, 200), .obj([("prompt_tokens", .int(0)), ("completion_tokens", .int(0)), ("prompt_cache_hit_tokens", .int(0))]))
        }
        try requirePaid(app, what)
        let key = keyOverridden || p.id == "deepseek" ? keyProvider() : registry.secret(p)
        if key.isEmpty { throw ApiError(409, "需要先设置 \(p.name) 密钥（设置 › 密钥与用量）", ["need_key": true]) }
        var call = LLMChatCall(messages: messages.map { .obj([("role", .str($0.role)), ("content", .str($0.content))]) }, maxTokens: maxTokens)
        call.temperature = .float(temperature); call.stream = false; call.jsonMode = jsonMode; call.layout = LLMBodyField.chat; call.timeout = timeout
        let data = LLMClient.body(p, call)
        var root = chatBaseOverride ?? (p.base.string ?? "")
        while root.hasSuffix("/") { root.removeLast() }
        let spec = p.chat ?? LLMChatSpec()
        let obj: PJ
        switch post(root + spec.path, body: data, headers: [("Content-Type", "application/json"), (p.authHeader, p.authPrefix + key)], timeout: timeout) {
        case .failed(let why): throw ApiError(502, "无法连接 \(p.name)：\(why)")
        case .ok(let code, let d):
            if !(200..<300).contains(code) { throw ApiError(502, deepseekError(code, decodeIgnore(d), name: p.name)) }
            let text = decodeIgnore(d)
            guard let v = loads(text) else { throw ApiError(502, "无法连接 \(p.name)：\(jsonErrorText(text))") }
            obj = v
        }
        guard case .obj = obj else { throw JobsPyError(type: "AttributeError", message: "'\(obj.typeName)' object has no attribute 'get'") }
        var choice = PJ.obj([])
        if obj.get("choices").truthy {
            guard case .arr(let a) = obj.get("choices"), let first = a.first else { throw JobsPyError(type: "KeyError", message: "0") }
            choice = first
        }
        guard case .obj = choice else { throw JobsPyError(type: "AttributeError", message: "'\(choice.typeName)' object has no attribute 'get'") }
        let message = choice.get("message")
        var content = PJ.null
        if message.truthy {
            guard case .obj = message else { throw JobsPyError(type: "AttributeError", message: "'\(message.typeName)' object has no attribute 'get'") }
            content = message.get("content")
        }
        var text = ""
        if content.truthy {
            guard case .str(let s) = content else { throw JobsPyError(type: "AttributeError", message: "'\(content.typeName)' object has no attribute 'strip'") }
            text = PLPy.strip(s)
        }
        var usage = obj.get("usage")
        if !usage.truthy { usage = .obj([]) }
        guard case .obj = usage else { throw JobsPyError(type: "AttributeError", message: "'\(usage.typeName)' object has no attribute 'get'") }
        onUsage?(p, usage)
        // 三项在同一个 try 里：前面的记了、后面的转不成整数就停
        do {
            // 各个数字在哪里照那一家的登记；DeepSeek 就是 Python 读的那三个键
            func at(_ paths: [[String]], _ py: String) -> PJ {
                if p.id == "deepseek" { return usage.get(py) }
                for path in paths { var v = usage; for k in path { v = v.get(k) }; if !v.isNull { return v } }
                return .null
            }
            let kinds = LLMUsage.kinds(for: p.id)
            usageAdd(app, kinds.prompt, try pyInt(at(spec.usage.prompt, "prompt_tokens")))
            usageAdd(app, kinds.cached, try pyInt(at(spec.usage.cached, "prompt_cache_hit_tokens")))
            usageAdd(app, kinds.completion, try pyInt(at(spec.usage.completion, "completion_tokens")))
        } catch {}
        if text.isEmpty {
            let fr = choice.get("finish_reason")
            throw ApiError(502, "\(p.name) 没有回传内容" + (fr.truthy ? "（\(fr.pyStr)）" : ""))
        }
        return (text, usage)
    }

    // 章节标注要一个 JSON：走「章节标注」登记的那一家。默认（DeepSeek）与原来逐字节相同。回 (值, 用量, 那一家的 id)
    static func sectionsJSON(app: CoreApp, system: String, user: String, maxTokens: Int) throws -> (value: PJ, usage: (inTokens: Int, hit: Int, out: Int), by: String) {
        let registry = LLMRegistry.shared(app)
        let p = registry.provider(for: .sections)
        let builtin = p.id == "deepseek" && p.modelText == importModel && p.baseURL == importBase
        let key = keyOverridden || p.id == "deepseek" ? keyProvider() : registry.secret(p)
        if key.isEmpty { throw ApiError(400, "没有 \(p.name) 密钥：请先到 设置 › 密钥与用量 设置") }
        let r = try importJSON(key: key, system: system, user: user, maxTokens: maxTokens, provider: builtin ? nil : p)
        return (r.value, r.usage, p.id)
    }

    // ---- pdf_import.DeepSeek.json ----
    // 要一个 JSON 值（不一定是对象）；连不上或服务出错时等一等再试，最多 4 次；回应不是 JSON 也算一次（不等）。
    // 出错：ApiError 502（pdf_import.ImportError_ 的话）；JobsPyError（Python 没接住的那些）。用量照每次成功的回应累计
    // provider：不给就是原来写死的 DeepSeek 做法（请求逐字节相同）；给了就照那一家登记的地址、模型、请求栏位和用量位置
    static func importJSON(key: String, system: String, user: String, maxTokens: Int, temperature: Double = 0.2, provider: LLMProvider? = nil) throws -> (value: PJ, usage: (inTokens: Int, hit: Int, out: Int)) {
        let name = provider?.name ?? "DeepSeek"
        let spec = provider?.chat ?? LLMChatSpec()
        let body = PJ.obj([("model", .str(importModel)),
                           ("messages", .arr([.obj([("role", .str("system")), ("content", .str(system))]), .obj([("role", .str("user")), ("content", .str(user))])])),
                           ("temperature", .float(temperature)), ("max_tokens", .int(maxTokens)), ("response_format", .obj([("type", .str("json_object"))])),
                           ("thinking", .obj([("type", .str("disabled"))])), ("stream", .bool(false))])
        var data = Data(JobsPy.dumps(body, ensureASCII: true).utf8)          // json.dumps(body)：非 ASCII 的字写成 \uXXXX
        var base = importBaseOverride ?? importBase
        var url = "", headers = [("Authorization", "Bearer " + key), ("Content-Type", "application/json")]
        if let p = provider {
            var call = LLMChatCall(messages: [.obj([("role", .str("system")), ("content", .str(system))]), .obj([("role", .str("user")), ("content", .str(user))])], maxTokens: maxTokens)
            call.temperature = .float(temperature); call.stream = false; call.jsonMode = true; call.layout = LLMBodyField.chat; call.timeout = 600
            data = LLMClient.body(p, call)
            base = importBaseOverride ?? p.baseURL
            headers = [(p.authHeader, p.authPrefix + key), ("Content-Type", "application/json")]
        }
        while base.hasSuffix("/") { base.removeLast() }
        url = base + (provider == nil ? "/chat/completions" : spec.path)
        var usage = (inTokens: 0, hit: 0, out: 0)
        var last = "None"
        for attempt in 0..<4 {
            if PreviewServices.previewBundle && !PreviewServices.enabled {
                throw ApiError(403, "本次运行的付费服务已关闭，可在「设置 › 通用」开启")
            }
            let res: PJ
            switch post(url, body: data, headers: headers, timeout: 600) {
            case .failed(let why):
                last = "连接失败：<urlopen error \(why)>"
                Thread.sleep(forTimeInterval: Double(2 + attempt * 4) * sleepScale)
                continue
            case .ok(let code, let d):
                if !(200..<300).contains(code) {
                    if code == 401 || code == 403 { throw ApiError(502, "\(name) 密钥无效或没有权限（设置 › 密钥与用量）") }
                    if code == 402 { throw ApiError(502, "\(name) 帐户余额不足") }
                    last = "HTTP \(code)：\(PLPy.prefix(String(decoding: d, as: UTF8.self), 300))"
                    Thread.sleep(forTimeInterval: Double(2 + attempt * 4) * sleepScale)
                    continue
                }
                guard let text = String(data: d, encoding: .utf8) else { throw JobsPyError(type: "UnicodeDecodeError", message: "'utf-8' codec can't decode bytes") }
                guard let v = loads(text) else { throw JobsPyError(type: "JSONDecodeError", message: jsonErrorText(text)) }
                res = v
            }
            guard case .obj = res else { throw JobsPyError(type: "AttributeError", message: "'\(res.typeName)' object has no attribute 'get'") }
            var u = res.get("usage")
            if !u.truthy { u = .obj([]) }
            func tok(_ k: String) throws -> Int {
                guard let v = u[k] else { return 0 }
                switch v {
                case .int(let i): return i
                case .bool(let b): return b ? 1 : 0
                case .float(let d) where d.isFinite: return Int(d.rounded(.towardZero))
                default: throw JobsPyError(type: "TypeError", message: "unsupported operand type(s) for +=: 'int' and '\(v.typeName)'")
                }
            }
            if provider == nil {
                usage.inTokens += try tok("prompt_tokens"); usage.hit += try tok("prompt_cache_hit_tokens"); usage.out += try tok("completion_tokens")
            } else {
                func at(_ paths: [[String]]) -> Int { for path in paths { var v = u; for k in path { v = v.get(k) }; if let n = v.pureInt { return n } }; return 0 }
                usage.inTokens += at(spec.usage.prompt); usage.hit += at(spec.usage.cached); usage.out += at(spec.usage.completion)
            }
            guard case .arr(let choices)? = res["choices"] else { throw JobsPyError(type: "KeyError", message: "'choices'") }
            guard let choice = choices.first else { throw JobsPyError(type: "IndexError", message: "list index out of range") }
            guard case .obj? = choice["message"] else { throw JobsPyError(type: "KeyError", message: "'message'") }
            let content = choice.get("message").get("content")
            if let v = PJ.parse(content.truthy ? content.pyStr : "") { return (v, usage) }
            last = "回应不是 JSON" + (choice.get("finish_reason").equals("length") ? "（输出被截断）" : "")
        }
        throw ApiError(502, "\(name) 调用失败：\(last)")
    }

    // ---- 语音输入：POST {ask_base}/v1/tools/asr，multipart/form-data，一个文件栏位 file（speech.wav，audio/wav）----
    static func asr(app: CoreApp, key: String, wav: Data) throws -> PJ {
        let boundary = "----reader" + (0..<12).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"speech.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8)
        body.append(wav); body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        switch post(base(app) + "/v1/tools/asr", body: body, headers: [("Content-Type", "multipart/form-data; boundary=" + boundary), ("Authorization", "Bearer " + key)], timeout: 120) {
        case .failed(let why): throw ApiError(502, "无法连接 DeepSeek：\(why)")
        case .ok(let code, let d):
            if !(200..<300).contains(code) { throw ApiError(502, deepseekError(code, decodeIgnore(d))) }
            let text = decodeIgnore(d)
            guard let v = loads(text) else { throw ApiError(502, "无法连接 DeepSeek：\(jsonErrorText(text))") }
            return v
        }
    }
}

// Python 的 json.dumps、repr、round 在这一组用到的写法
enum JobsPy {
    // json.dumps(v, ensure_ascii=…, indent=…)：默认的分隔是 ", " 和 ": "；有 indent 时每项一行、行尾不留空白
    static func dumps(_ v: PJ, ensureASCII: Bool, indent: Int? = nil) -> String {
        var out = String.UnicodeScalarView()
        write(v, ensureASCII, indent, 0, &out)
        return String(out)
    }
    private static func quote(_ s: String, _ ascii: Bool, _ out: inout String.UnicodeScalarView) {
        out.append("\"")
        for u in s.unicodeScalars {
            switch u {
            case "\"": out.append(contentsOf: "\\\"".unicodeScalars)
            case "\\": out.append(contentsOf: "\\\\".unicodeScalars)
            case "\n": out.append(contentsOf: "\\n".unicodeScalars)
            case "\r": out.append(contentsOf: "\\r".unicodeScalars)
            case "\t": out.append(contentsOf: "\\t".unicodeScalars)
            case "\u{08}": out.append(contentsOf: "\\b".unicodeScalars)
            case "\u{0C}": out.append(contentsOf: "\\f".unicodeScalars)
            default:
                if u.value < 0x20 || (ascii && u.value >= 0x7F && u.value < 0x10000) {
                    out.append(contentsOf: String(format: "\\u%04x", u.value).unicodeScalars)
                } else if ascii && u.value >= 0x10000 {
                    let v = u.value - 0x10000
                    out.append(contentsOf: String(format: "\\u%04x\\u%04x", 0xD800 + (v >> 10), 0xDC00 + (v & 0x3FF)).unicodeScalars)
                } else { out.append(u) }
            }
        }
        out.append("\"")
    }
    private static func write(_ v: PJ, _ ascii: Bool, _ indent: Int?, _ level: Int, _ out: inout String.UnicodeScalarView) {
        func add(_ s: String) { out.append(contentsOf: s.unicodeScalars) }
        func newline(_ lv: Int) { if let n = indent { add("\n" + String(repeating: " ", count: n * lv)) } }
        switch v {
        case .null: add("null")
        case .bool(let b): add(b ? "true" : "false")
        case .int(let i): add(String(i))
        case .big(let s): add(s)
        case .float(let d): add(d.isNaN ? "NaN" : d.isInfinite ? (d < 0 ? "-Infinity" : "Infinity") : DocsPy.floatRepr(d))
        case .str(let s): quote(s, ascii, &out)
        case .arr(let a):
            if a.isEmpty { add("[]"); return }
            add("[")
            for (i, x) in a.enumerated() {
                if i > 0 { add(indent == nil ? ", " : ",") }
                newline(level + 1)
                write(x, ascii, indent, level + 1, &out)
            }
            newline(level); add("]")
        case .obj(let o):
            if o.isEmpty { add("{}"); return }
            add("{")
            for (i, (k, x)) in o.enumerated() {
                if i > 0 { add(indent == nil ? ", " : ",") }
                newline(level + 1)
                quote(k, ascii, &out); add(": ")
                write(x, ascii, indent, level + 1, &out)
            }
            newline(level); add("}")
        }
    }

    // str.isprintable() 的反面：repr 里要写成转义的字
    private static func unprintable(_ u: Unicode.Scalar) -> Bool {
        if u == " " { return false }
        switch u.properties.generalCategory {
        case .control, .format, .surrogate, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator, .spaceSeparator: return true
        default: return false
        }
    }
    // repr(str)
    static func repr(_ s: String) -> String {
        let q: Unicode.Scalar = s.unicodeScalars.contains("'") && !s.unicodeScalars.contains("\"") ? "\"" : "'"
        var out = String(q)
        for u in s.unicodeScalars {
            switch u {
            case q, "\\": out += "\\" + String(u)
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if u.value < 0x20 || u.value == 0x7F || (u.value >= 0x80 && unprintable(u)) {
                    out += u.value < 0x100 ? String(format: "\\x%02x", u.value) : u.value < 0x10000 ? String(format: "\\u%04x", u.value) : String(format: "\\U%08x", u.value)
                } else { out.unicodeScalars.append(u) }
            }
        }
        return out + String(q)
    }
    // str(v)：文字原样；容器照 repr（[…]、{…}，里面的文字带引号）
    static func str(_ v: PJ) -> String { if case .str(let s) = v { return s }; return repr(v) }
    static func repr(_ v: PJ) -> String {
        switch v {
        case .null: return "None"
        case .bool(let b): return b ? "True" : "False"
        case .int(let i): return String(i)
        case .big(let s): return s
        case .float(let d): return DocsPy.floatRepr(d)
        case .str(let s): return repr(s)
        case .arr(let a): return "[" + a.map { repr($0) }.joined(separator: ", ") + "]"
        case .obj(let o): return "{" + o.map { repr($0.0) + ": " + repr($0.1) }.joined(separator: ", ") + "}"
        }
    }
    // round(x, 1)：照这个小数真正的二进制值四舍五入到一位（和 Python 一样，不是先乘 10）
    static func round1(_ x: Double) -> Double { Double(String(format: "%.1f", x)) ?? x }
    // 切片 s[a:b]（按码位）
    static func slice(_ s: String, _ a: Int, _ b: Int? = nil) -> String {
        let u = Array(s.unicodeScalars)
        let lo = max(0, min(a, u.count)), hi = max(lo, min(b ?? u.count, u.count))
        return PLPy.str(u[lo..<hi])
    }
}
