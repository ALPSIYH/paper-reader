import Foundation

// 调用模型服务的那一个客户端：OpenAI 兼容的 chat completions（串流、不串流），加上联网搜索与读网页。问 AI、翻译、摘要都经过这里。
// 请求内容照 Python 的 json.dumps 一个字节一个字节地写（键的顺序、数字的写法、分隔的空格），不经过 JSONSerialization。
//
// 给内核里其他组用的入口（都是阻塞的，在自己的线程或 Task.detached 里调用；async 的包装在最下面）：
//   let llm = LLMClient(app)
//   try llm.open(call, task: .ask, what: "DeepSeek 问答") -> LLMStream          串流：stream.next() 一个一个取事件，用完 close()
//   try llm.complete(call, task: .translate, what: "DeepSeek 翻译") -> LLMCompletion     不串流：整个回应
//   try llm.chatText(messages, maxTokens:, what:, jsonMode:, …) -> (文字, usage)        照 paperlib_server.deepseek_chat（含替身、用量、ApiError）
//   try llm.tool(.webSearch, body, timeout: 40) -> PJ                                    联网搜索、读网页（ask_cloud_tool）
// 付费的守门和替身（LLMRegistry.access）对这几个入口一律适用：开发实例抛 LLMPaidBlocked；替身只连本机、密钥是 dev-fake-key。
// 失败抛 LLMError（text 是 Python 那边的原话）。

// 请求内容里各栏位的先后（Python 各处写的顺序不一样，要一个字节不差就得照各自的顺序）
enum LLMBodyField: Sendable {
    case model, messages, stream, streamOptions, temperature, maxTokens, extra, tools, toolChoice, responseFormat
    static let ask: [LLMBodyField] = [.model, .messages, .stream, .streamOptions, .temperature, .maxTokens, .extra, .tools, .toolChoice]      // DeepSeekStream.open
    static let chat: [LLMBodyField] = [.model, .messages, .stream, .temperature, .maxTokens, .extra, .responseFormat]                        // paperlib_server.deepseek_chat
    static let importJSON: [LLMBodyField] = [.model, .messages, .temperature, .maxTokens, .responseFormat, .extra, .stream]                 // pdf_import.DeepSeek.json
}

struct LLMChatCall: @unchecked Sendable {
    var messages: [PJ]
    var maxTokens: Int
    var temperature: PJ? = .float(0.2)        // nil＝不给；那一家不收 temperature 时也不给
    var stream = true
    var tools: [PJ]? = nil                    // 空的或那一家不会 function calling 时不给
    var toolChoice: String? = nil             // 只有给了 tools 才带
    var jsonMode = false                      // response_format: {type: json_object}
    var layout: [LLMBodyField] = LLMBodyField.ask
    var asciiOnly = false                     // json.dumps 没写 ensure_ascii=False 的那几处（pdf_import）
    var timeout: TimeInterval = 180
}

struct LLMCompletion: @unchecked Sendable {
    var raw: PJ                               // 整个回应
    var text: String                          // choices[0].message.content，去掉前后空白
    var finish: String?                       // choices[0].finish_reason
    var usage: PJ                             // 回应里的 usage 原样（没有就是空对象）
}

// 一次 HTTP 回应，阻塞着读。数据由 LLMTransport 的代理方法喂进来
final class LLMResponse: @unchecked Sendable {
    private let cond = NSCondition()
    private var http: HTTPURLResponse?, buf = Data(), finished = false, error: Error?, scanned = 0
    let task: URLSessionDataTask
    init(_ task: URLSessionDataTask) { self.task = task }

    func got(_ r: URLResponse) { cond.lock(); http = r as? HTTPURLResponse; cond.broadcast(); cond.unlock() }
    func append(_ d: Data) { cond.lock(); buf.append(d); cond.broadcast(); cond.unlock() }
    func finish(_ e: Error?) { cond.lock(); finished = true; error = e; cond.broadcast(); cond.unlock() }

    // 等到回应头；连不上时抛出系统给的错误
    func head() throws -> HTTPURLResponse {
        cond.lock(); defer { cond.unlock() }
        while http == nil && !finished { cond.wait() }
        if let h = http { return h }
        throw error ?? URLError(.badServerResponse)
    }
    // 下一行（带着结尾的换行；最后没有换行的半行也算一行）；读完回 nil；中途断了抛出错误
    func line() throws -> Data? {
        cond.lock(); defer { cond.unlock() }
        while true {
            if scanned < buf.count, let nl = buf[(buf.startIndex + scanned)...].firstIndex(of: 0x0A) {
                let out = Data(buf[buf.startIndex...nl])
                buf = Data(buf[(nl + 1)...])
                scanned = 0
                return out
            }
            scanned = buf.count
            if finished {
                if let e = error { throw e }
                if buf.isEmpty { return nil }
                let rest = buf
                buf = Data(); scanned = 0
                return rest
            }
            cond.wait()
        }
    }
    // 整个回应内容
    func all() throws -> Data {
        cond.lock(); defer { cond.unlock() }
        while !finished { cond.wait() }
        if let e = error { throw e }
        return buf
    }
    func cancel() { task.cancel() }
}

final class LLMTransport: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = LLMTransport()
    #if DEBUG
    // Integration tests may inject an in-memory SSE server before first use.
    nonisolated(unsafe) static var testProtocol: URLProtocol.Type?
    #endif
    private var session: URLSession!
    private let lock = NSLock()
    private var live: [Int: LLMResponse] = [:]

    override init() {
        super.init()
        let c = URLSessionConfiguration.ephemeral
        #if DEBUG
        if let mock = Self.testProtocol { c.protocolClasses = [mock] }
        #endif
        c.requestCachePolicy = .reloadIgnoringLocalCacheData; c.urlCache = nil
        c.httpCookieStorage = nil; c.httpShouldSetCookies = false
        c.timeoutIntervalForResource = 24 * 3600          // 长回答不设总时限；两次收到数据之间的时限用请求自己的 timeoutInterval
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        session = URLSession(configuration: c, delegate: self, delegateQueue: q)
    }
    func start(_ req: URLRequest) throws -> LLMResponse {
        let task = session.dataTask(with: req)
        let r = LLMResponse(task)
        lock.lock(); live[task.taskIdentifier] = r; lock.unlock()
        guard PreviewServices.startRequest(task) else {
            lock.lock(); live.removeValue(forKey: task.taskIdentifier); lock.unlock()
            throw LLMPaidBlocked()
        }
        return r
    }
    #if os(iOS)
    // Preserve the phone's existing policy for authenticated requests.
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
    #endif
    private func find(_ t: URLSessionTask) -> LLMResponse? { lock.lock(); defer { lock.unlock() }; return live[t.taskIdentifier] }
    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        find(dataTask)?.got(response)
        completionHandler(.allow)
    }
    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) { find(dataTask)?.append(data) }
    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock(); let r = live.removeValue(forKey: task.taskIdentifier); lock.unlock()
        r?.finish(error)
    }

    // 系统的网络错误 → Python（urllib）在同样情况下给的那句话。对得上的只有常见的几种，其余用系统的说明
    static func reason(_ e: Error) -> String {
        guard let u = e as? URLError else { return (e as NSError).localizedDescription }
        switch u.code {
        case .cannotConnectToHost: return "[Errno 61] Connection refused"
        case .timedOut: return "timed out"
        case .cannotFindHost, .dnsLookupFailed: return "[Errno 8] nodename nor servname provided, or not known"
        case .networkConnectionLost: return "Remote end closed connection without response"
        case .notConnectedToInternet: return "[Errno 51] Network is unreachable"
        default: return u.localizedDescription
        }
    }
}

// 一次串流的 chat completions（DeepSeekStream）。next() 依序给出回应里的东西：文字、工具调用的分片、结束原因、用量
final class LLMStream: @unchecked Sendable {
    enum Event { case delta(String), tool(PJ), finish(String), usage(PJ) }
    let provider: LLMProvider
    private let resp: LLMResponse
    private var pending: [Event] = [], done = false

    init(provider: LLMProvider, resp: LLMResponse) { self.provider = provider; self.resp = resp }

    // DeepSeekStream.__iter__ 的一步；nil＝结束（收到 [DONE]，或者连接结束）
    func next() throws -> Event? {
        while true {
            if !pending.isEmpty { return pending.removeFirst() }
            if done { return nil }
            let raw: Data?
            do { raw = try resp.line() } catch { throw LLMError.interrupted(name: provider.name, reason: LLMTransport.reason(error)) }
            guard let raw else { done = true; return nil }
            let line = DocsPy.strip(LLMPy.decodeIgnore(raw))
            guard DocsPy.hasPrefix(line, "data:") else { continue }
            let payload = DocsPy.strip(DocsPy.str(line.unicodeScalars.dropFirst(5)))
            if DocsPy.same(payload, "[DONE]") { done = true; return nil }
            guard let obj = PJ.parse(payload) else { continue }
            guard case .obj = obj else { throw LLMError.interrupted(name: provider.name, reason: LLMPy.noGet(obj)) }
            if obj.get("usage").truthy { pending.append(.usage(obj.get("usage"))) }
            let choices = obj.get("choices")
            for ch in choices.array ?? [] {
                guard case .obj = ch else { throw LLMError.interrupted(name: provider.name, reason: LLMPy.noGet(ch)) }
                let delta = ch.get("delta")
                if delta.truthy {
                    guard case .obj = delta else { throw LLMError.interrupted(name: provider.name, reason: LLMPy.noGet(delta)) }
                    if let piece = delta.get("content").string, !piece.isEmpty { pending.append(.delta(piece)) }
                    for tc in delta.get("tool_calls").array ?? [] { if case .obj = tc { pending.append(.tool(tc)) } }      // 工具调用是分片来的：id 和名字在第一片，参数一段一段接
                }
                if ch.get("finish_reason").truthy { pending.append(.finish(ch.get("finish_reason").pyStr)) }
            }
        }
    }
    // 关闭上游的连接（停止回答时服务那边随即停止生成）
    func close() { resp.cancel() }
}

final class LLMClient: @unchecked Sendable {
    let registry: LLMRegistry
    var app: CoreApp { registry.app }
    init(_ app: CoreApp) { registry = LLMRegistry.shared(app) }

    // 请求内容（字节）
    static func body(_ p: LLMProvider, _ call: LLMChatCall) -> Data {
        let spec = p.chat ?? LLMChatSpec()
        let tools = (spec.functionCalling ? call.tools : nil).flatMap { $0.isEmpty ? nil : $0 }
        var pairs: [(String, PJ)] = []
        for f in call.layout {
            switch f {
            case .model: pairs.append(("model", p.model))
            case .messages: pairs.append(("messages", .arr(call.messages)))
            case .stream: pairs.append(("stream", .bool(call.stream)))
            case .streamOptions: if call.stream, spec.streamUsage { pairs.append(("stream_options", .obj([("include_usage", .bool(true))]))) }
            case .temperature: if spec.temperature, let t = call.temperature { pairs.append(("temperature", t)) }
            case .maxTokens: pairs.append((spec.maxTokensField, .int(call.maxTokens)))
            case .extra: pairs.append(contentsOf: spec.extraBody)
            case .tools: if let tools { pairs.append(("tools", .arr(tools))) }
            case .toolChoice: if tools != nil, let c = call.toolChoice, !c.isEmpty { pairs.append(("tool_choice", .str(c))) }
            case .responseFormat: if call.jsonMode { pairs.append(("response_format", .obj([("type", .str("json_object"))]))) }
            }
        }
        let v = PJ.obj(pairs)
        return Data((call.asciiOnly ? LLMPy.dumpsASCII(v) : v.dumps()).utf8)
    }

    private func request(_ p: LLMProvider, _ base: String, _ key: String, path: String, body: Data, timeout: TimeInterval, accept: String?) throws -> URLRequest {
        guard let u = URL(string: base + path), u.scheme != nil else { throw LLMError.network(name: p.name, reason: "unknown url type: \(DocsPy.repr(base + path))") }
        var req = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.httpBody = body
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(p.authPrefix + key, forHTTPHeaderField: p.authHeader)
        if let accept { req.setValue(accept, forHTTPHeaderField: "Accept") }
        return req
    }

    // 开始一次串流（DeepSeekStream.open）。服务回的不是 2xx、连不上，都在这里抛出
    func open(_ call: LLMChatCall, task: LLMTask = .ask, what: String) throws -> LLMStream {
        let p = registry.provider(for: task)
        let (base, key) = try registry.access(p, what: what)
        var c = call
        c.stream = true
        let req = try request(p, base, key, path: (p.chat ?? LLMChatSpec()).path, body: Self.body(p, c), timeout: call.timeout, accept: "text/event-stream")
        let resp = try LLMTransport.shared.start(req)
        let head: HTTPURLResponse
        do { head = try resp.head() } catch { throw LLMError.network(name: p.name, reason: LLMTransport.reason(error)) }
        guard (200..<300).contains(head.statusCode) else {
            let body = (try? resp.all()) ?? Data()
            throw LLMError.http(name: p.name, code: head.statusCode, body: LLMPy.decodeIgnore(body))
        }
        return LLMStream(provider: p, resp: resp)
    }

    // 一次不串流的调用
    func complete(_ call: LLMChatCall, task: LLMTask = .chat, what: String) throws -> LLMCompletion {
        let p = registry.provider(for: task)
        let (base, key) = try registry.access(p, what: what)
        var c = call
        c.stream = false
        let req = try request(p, base, key, path: (p.chat ?? LLMChatSpec()).path, body: Self.body(p, c), timeout: call.timeout, accept: nil)
        let (code, data) = try send(p, req)
        guard (200..<300).contains(code) else { throw LLMError.http(name: p.name, code: code, body: LLMPy.decodeIgnore(data)) }
        guard let obj = PJ.parse(LLMPy.decodeIgnore(data)) else { throw LLMError.badResponse(name: p.name, reason: "Expecting value: line 1 column 1 (char 0)") }
        let first = obj.get("choices").array?.first ?? .obj([])
        let content = first.get("message").get("content")
        return LLMCompletion(raw: obj, text: DocsPy.strip(content.string ?? ""), finish: first.get("finish_reason").truthy ? first.get("finish_reason").pyStr : nil,
                             usage: obj.get("usage").truthy ? obj.get("usage") : .obj([]))
    }
    private func send(_ p: LLMProvider, _ req: URLRequest) throws -> (Int, Data) {
        let resp = try LLMTransport.shared.start(req)
        do { return (try resp.head().statusCode, try resp.all()) }
        catch { throw LLMError.network(name: p.name, reason: LLMTransport.reason(error)) }
    }

    // 用量里的三个数（AskRun._count）：输入、命中缓存、输出
    static func counts(_ p: LLMProvider, _ u: PJ) -> (prompt: Int, cached: Int, completion: Int) {
        let f = (p.chat ?? LLMChatSpec()).usage
        return (LLMPy.intOrZero(LLMPy.first(u, f.prompt)), LLMPy.intOrZero(LLMPy.first(u, f.cached)), LLMPy.intOrZero(LLMPy.first(u, f.completion)))
    }

    // paperlib_server.deepseek_chat：一次不串流的调用，回 (文字, usage)。替身回假结果；错误抛 ApiError（界面文字）；用量记进 usage 表。
    // 开发实例没开付费时抛 LLMPaidBlocked（接口那一层回 403 paid_blocked）
    func chatText(_ messages: [PJ], maxTokens: Int = 2000, what: String = "DeepSeek", jsonMode: Bool = false, timeout: TimeInterval = 180,
                  temperature: PJ = .float(0.2), task: LLMTask = .chat) throws -> (String, PJ) {
        let p = registry.provider(for: task)
        if registry.fake {
            let last = messages.last { $0.get("role").equals("user") }?.get("content") ?? .str("")
            return (jsonMode ? "{}" : "【替身译文】" + DocsPy.prefix(last.pyStr, 200),
                    .obj([("prompt_tokens", .int(0)), ("completion_tokens", .int(0)), ("prompt_cache_hit_tokens", .int(0))]))
        }
        try registry.requirePaid(what)
        if registry.secret(p).isEmpty { throw ApiError(409, "需要先设置 \(p.name) 密钥（设置 › 密钥与用量）", ["need_key": true]) }
        var call = LLMChatCall(messages: messages, maxTokens: maxTokens)
        call.temperature = temperature; call.jsonMode = jsonMode; call.layout = LLMBodyField.chat; call.timeout = timeout
        let r: LLMCompletion
        do { r = try complete(call, task: task, what: what) }
        catch let e as LLMError { throw ApiError(502, e.text) }
        let n = Self.counts(p, r.usage)
        LLMUsage.add(app.db, provider: p.id, prompt: n.prompt, cached: n.cached, completion: n.completion)
        if r.text.isEmpty { throw ApiError(502, "\(p.name) 没有回传内容" + (r.finish.map { "（\($0)）" } ?? "")) }
        return (r.text, r.usage)
    }

    // ask_cloud_tool：联网搜索、读网页。回应的 JSON 原样回传；失败抛 LLMToolError（话和 Python 一样）或 LLMPaidBlocked
    func tool(_ task: LLMTask, _ body: PJ, timeout: TimeInterval = 40) throws -> PJ {
        guard let (p, e) = registry.endpoint(task) else { throw LLMToolError(message: "这个工具现在不能用") }
        let base: String, key: String
        do { (base, key) = try registry.access(p, what: p.name + " 联网" + (task == .webSearch ? "搜索" : "读网页")) }
        catch let err as LLMError { throw LLMToolError(message: err.text) }
        // json.dumps(body)：这一处 Python 没写 ensure_ascii=False
        let req: URLRequest
        do { req = try request(p, base, key, path: e.path, body: Data(LLMPy.dumpsASCII(body).utf8), timeout: timeout, accept: nil) }
        catch let err as LLMError { throw LLMToolError(message: err.text) }
        let resp = try LLMTransport.shared.start(req)
        let code: Int, data: Data
        do { code = try resp.head().statusCode; data = try resp.all() }
        catch {
            // str(URLError)：<urlopen error 原因>；读回应时超时是 timed out
            let r = LLMTransport.reason(error)
            throw LLMToolError(message: (error as? URLError)?.code == .timedOut ? r : "<urlopen error \(r)>")
        }
        guard (200..<300).contains(code) else { throw LLMToolError(message: DocsPy.strip("HTTP \(code) " + DocsPy.prefix(LLMPy.decodeReplace(data), 200))) }
        let text = LLMPy.decodeReplace(data)
        guard let v = PJ.parse(text.isEmpty ? "{}" : text) else { throw LLMToolError(message: "Expecting value: line 1 column 1 (char 0)") }
        return v
    }
}

// 联网工具失败（AskUpstreamError 在 ask_cloud_tool 里的用法）：只回给模型一句话，不让整个回答失败
struct LLMToolError: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

// usage 表（class Usage）：每天每种用量
enum LLMUsage {
    static let kinds = ["cloud_chars", "ds_in", "ds_hit", "ds_out"]
    // time.strftime：本地时间
    static func localTime(_ format: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = .current; f.dateFormat = format
        return f.string(from: Date())
    }
    // 模型用量记在哪三种下面：DeepSeek 是原来的 ds_in／ds_hit／ds_out，其他服务商各记各的（llm:<id>:in／hit／out）
    static func kinds(for provider: String) -> (prompt: String, cached: String, completion: String) {
        provider == "deepseek" ? ("ds_in", "ds_hit", "ds_out") : ("llm:\(provider):in", "llm:\(provider):hit", "llm:\(provider):out")
    }
    static func add(_ db: CoreDB, provider: String, prompt: Int, cached: Int, completion: Int) {
        let k = kinds(for: provider)
        add(db, k.prompt, prompt); add(db, k.cached, cached); add(db, k.completion, completion)
    }
    static func add(_ db: CoreDB, _ kind: String, _ amount: Int) {
        guard amount != 0 else { return }
        _ = try? db.tx {
            try db.run("INSERT INTO usage(day, kind, amount) VALUES(?,?,?) ON CONFLICT(day, kind) DO UPDATE SET amount=amount+excluded.amount", [localTime("yyyy-MM-dd"), kind, amount])
        }
    }
    // Usage.month()：{month, cloud_chars, ds_in, ds_hit, ds_out}
    /// 开着同步时显示的合计加上别的设备的（条文 5.6）；花费上限不看这里
    static func month(_ db: CoreDB, sync: CoreSync? = nil) -> PJ {
        let m = localTime("yyyy-MM")
        var pairs: [(String, PJ)] = kinds.map { ($0, .int(0)) }
        var rows = (try? db.all("SELECT kind, SUM(amount) AS n FROM usage WHERE day LIKE ? GROUP BY kind", [m + "-%"])) ?? []
        if let sync { rows = (try? sync.usageRows(m, rows)) ?? rows }
        for r in rows {
            guard let k = r.str("kind") else { continue }
            let v = PJ.from(r["n"])
            if let at = pairs.firstIndex(where: { $0.0 == k }) { pairs[at].1 = v } else { pairs.append((k, v)) }
        }
        return .obj([("month", .str(m))] + pairs)
    }
}

// async 的包装：在另一条线程上做阻塞的调用
extension LLMClient {
    static func detached<T>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        return try await withCheckedThrowingContinuation { (k: CheckedContinuation<T, Error>) in
            let t = Thread { k.resume(with: Result { try work() }) }
            t.stackSize = 8 << 20
            t.start()
        }
    }
    func completeAsync(_ call: LLMChatCall, task: LLMTask = .chat, what: String) async throws -> LLMCompletion {
        try await Self.detached { try self.complete(call, task: task, what: what) }
    }
    func chatTextAsync(_ messages: [PJ], maxTokens: Int = 2000, what: String = "DeepSeek", jsonMode: Bool = false, timeout: TimeInterval = 180,
                       temperature: PJ = .float(0.2), task: LLMTask = .chat) async throws -> (String, PJ) {
        try await Self.detached { try self.chatText(messages, maxTokens: maxTokens, what: what, jsonMode: jsonMode, timeout: timeout, temperature: temperature, task: task) }
    }
}
