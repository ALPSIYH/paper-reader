import Foundation
import Security
import CryptoKit
#if canImport(ReaderCore)
import class ReaderCore.MobileReaderCore
import struct ReaderCore.ReaderPDFUsage
#endif

enum APIKeyStore {
    private static let service = "io.github.alpsiyh.paperreader.ios.deepseek"
    private static let account = "api-key"

    /// Presence check for settings; the secret data is not requested or returned.
    static func hasStoredKey() -> Bool {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: account,
            kSecMatchLimit as String: kSecMatchLimitOne]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    // This key is device-only. It is never copied into a document or iCloud folder.
    static func load() -> String {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: account,
            kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    static func save(_ value: String) throws {
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: account]
        if key.isEmpty {
            let result = SecItemDelete(query as CFDictionary)
            guard result == errSecSuccess || result == errSecItemNotFound else {
                throw DeepSeekError.message("无法清除本机密钥（\(result)）")
            }
            return
        }
        let values: [String: Any] = [kSecValueData as String: Data(key.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecAttrSynchronizable as String: false]
        let result = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if result == errSecItemNotFound {
            var item = query
            values.forEach { item[$0.key] = $0.value }
            let added = SecItemAdd(item as CFDictionary, nil)
            guard added == errSecSuccess else { throw DeepSeekError.message("无法保存本机密钥（\(added)）") }
        } else if result != errSecSuccess {
            throw DeepSeekError.message("无法保存本机密钥（\(result)）")
        }
    }
}

enum DeepSeekError: LocalizedError {
    case message(String)
    case http(status: Int)
    case invalidResponse(String)
    case incompleteResponse
    var errorDescription: String? {
        switch self {
        case .message(let message), .invalidResponse(let message): return message
        case .incompleteResponse: return "API 响应没有完整接收，请重试"
        case .http(let status):
            // Never include response bodies: they can echo paper text or credentials.
            let explanation: String
            switch status {
            case 401, 403: explanation = "密钥无效或没有权限"
            case 402: explanation = "账户余额不足"
            case 408: explanation = "请求超时，请稍后重试"
            case 429: explanation = "请求过多，请稍后重试"
            case 400: explanation = "请求被拒绝，请检查文字或模型设置"
            case 500...599: explanation = "服务暂时不可用，请稍后重试"
            default: explanation = "请求未完成"
            }
            return "DeepSeek：\(explanation)（HTTP \(status)）"
        }
    }
}

enum ReaderDigest {
    static func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    static func sha256(_ text: String) -> String { sha256(Data(text.utf8)) }
}

private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        // API credentials are never forwarded through a redirect.
        completionHandler(nil)
    }
}

/// Fixed official origin. Tests can inject an ephemeral URLSession with URLProtocol.
final class DeepSeekClient: @unchecked Sendable {
    private let session: URLSession
    private let keyProvider: () -> String
    private let retryDelays: [TimeInterval]
    #if canImport(ReaderCore)
    private(set) var usesCommonCore = false
    // Called once per upstream response. A cached batch or an already
    // recognized page never produces a receipt.
    func accountPDF(_ event: ReaderPDFUsage) async throws {
        await meter.add(input: event.input, cacheHit: event.cached, output: event.output)
        guard event.input > 0 || event.output > 0 || event.ocrPages > 0 else { return }
        try await usageStore?.add(input: event.input, cacheHit: event.cached, output: event.output,
                                  speech: 0, ocrPages: event.ocrPages, provider: event.service)
    }
    private func account(_ reply: MobileReaderCore.Reply) async throws {
        await meter.add(input: reply.input, cacheHit: reply.cached, output: reply.output)
        try await usageStore?.add(input: reply.input, cacheHit: reply.cached, output: reply.output,
                                  speech: 0, provider: reply.service)
    }
    #endif
    private let initialModel: String
    var model: String {
        #if READER_APP && canImport(ReaderCore)
        if usesCommonCore { return UserDefaults.standard.string(forKey: "reader.translationModel") ?? initialModel }
        #endif
        return initialModel
    }
    private let usageStore: ReaderUsageStore?
    let meter = ReaderUsageMeter()
    func fork() -> DeepSeekClient {
        let copy = DeepSeekClient(session: session, model: model, keyProvider: keyProvider, retryDelays: retryDelays, usageStore: usageStore)
        #if canImport(ReaderCore)
        copy.usesCommonCore = usesCommonCore
        #endif
        return copy
    }

    init(session: URLSession? = nil, model: String = "deepseek-flash", keyProvider: @escaping () -> String = APIKeyStore.load,
         retryDelays: [TimeInterval] = [1, 2, 4], usageStore: ReaderUsageStore? = nil) {
        self.usageStore = usageStore ?? (session == nil ? .shared : nil)
        if let session { self.session = session }
        else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCache = nil
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.httpCookieStorage = nil
            configuration.timeoutIntervalForRequest = 180
            configuration.timeoutIntervalForResource = 600
            self.session = URLSession(configuration: configuration, delegate: NoRedirectDelegate(), delegateQueue: nil)
        }
        self.keyProvider = keyProvider
        // One original request plus at most three retries. Tests may inject [] or zero delays.
        self.retryDelays = retryDelays.prefix(3).map { $0.isFinite ? min(60, max(0, $0)) : 0 }
        #if canImport(ReaderCore)
        usesCommonCore = session == nil
        #endif
        self.initialModel = model
    }

    private func request(path: String, body: [String: Any], timeout: TimeInterval) throws -> URLRequest {
        let key = keyProvider().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw DeepSeekError.message("请先在设置里保存 DeepSeek API 密钥") }
        guard !key.contains("\n"), !key.contains("\r") else { throw DeepSeekError.message("API 密钥格式不正确") }
        var request = URLRequest(url: URL(string: "https://api.deepseek.com" + path)!)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        return request
    }

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        var retry = 0
        while true {
            try Task.checkCancellation()
            do { return try await sendOnce(request) }
            catch {
                try Task.checkCancellation()
                guard retry < retryDelays.count, Self.isTransient(error) else { throw error }
                let delay = retryDelays[retry]
                retry += 1
                // Cancellation during backoff must prevent the next paid request.
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
    }

    private static func isTransient(_ error: Error) -> Bool {
        if case DeepSeekError.incompleteResponse = error { return true }
        if case DeepSeekError.http(let status) = error { return status == 408 || status == 429 || (500...599).contains(status) }
        guard let network = error as? URLError else { return false }
        switch network.code {
        case .timedOut, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet:
            return true
        default: return false
        }
    }

    private func sendOnce(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw DeepSeekError.message("没有收到有效的 API 响应") }
        guard (200..<300).contains(http.statusCode) else {
            throw DeepSeekError.http(status: http.statusCode)
        }
        if let size = http.value(forHTTPHeaderField: "Content-Length").flatMap(Int.init),
           http.value(forHTTPHeaderField: "Content-Encoding") == nil, size != data.count {
            throw DeepSeekError.incompleteResponse
        }
        return (data, http)
    }

    func chatJSON(system: String, user: String, maxTokens: Int = 8192) async throws -> Data {
        #if canImport(ReaderCore)
        if usesCommonCore {
            let result = try await MobileIntelligence.kernel().complete(
                [["role":"system", "content":system], ["role":"user", "content":user]],
                task: "translate", tokens: maxTokens, json: true)
            try await account(result)
            guard result.finish == "stop", let data = result.text.data(using: .utf8),
                  (try? JSONSerialization.jsonObject(with: data)) is [String:Any] else {
                throw DeepSeekError.invalidResponse("模型没有返回完整的结构化结果，未保存本批结果。")
            }
            return data
        }
        #endif
        let body: [String: Any] = ["model": model,
            "messages": [["role": "system", "content": system], ["role": "user", "content": user]],
            "response_format": ["type": "json_object"], "thinking": ["type": "disabled"],
            "stream": false, "temperature": 0.2, "max_tokens": maxTokens]
        let (data, _) = try await send(request(path: "/chat/completions", body: body, timeout: 180))
        let envelope: Any
        do { envelope = try JSONSerialization.jsonObject(with: data) }
        catch { throw DeepSeekError.invalidResponse("DeepSeek 回应不是有效 JSON，未保存本批结果") }
        guard let object = envelope as? [String: Any],
              let choices = object["choices"] as? [[String: Any]], choices.count == 1,
              let choice = choices.first else { throw DeepSeekError.invalidResponse("DeepSeek 回应结构不完整，未保存本批结果") }
        try await recordUsage(object["usage"] as? [String: Any])
        guard choice["finish_reason"] as? String == "stop" else {
            throw DeepSeekError.invalidResponse("DeepSeek 未完整结束生成（可能被截断），未保存本批结果；可以重试")
        }
        guard let message = choice["message"] as? [String: Any],
              let content = message["content"] as? String,
              !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let payload = content.data(using: .utf8),
              (try? JSONSerialization.jsonObject(with: payload)) is [String: Any] else {
            throw DeepSeekError.invalidResponse("DeepSeek 没有返回有效 JSON，未保存本批结果")
        }
        return payload
    }

    /// Official contract checked 2026-12-02: https://api-docs.deepseek.com/api/tts/
    func speechWAV(text: String, voice: String = "stella", expectedTag: String? = nil) async throws -> Data {
        #if canImport(ReaderCore)
        if usesCommonCore {
            let n = text.unicodeScalars.reduce(0) { $0 + ($1.isASCII ? 1 : 2) }
            guard n <= 10000, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw DeepSeekError.message("文字为空或超过了语音服务的字数限制。")
            }
            let kernel = try await MobileIntelligence.kernel()
            let requested = kernel.speech
            guard expectedTag == nil || expectedTag == requested.tag else { throw CancellationError() }
            let audio = try await kernel.synthesize(text: text, voice: voice, expectedTag: requested.tag)
            // The in-flight service owns this charge even if the user switches
            // voices before the response arrives. Shared and cached files never
            // enter this path.
            let billable = requested.provider == "deepseek" ? n : text.unicodeScalars.count
            try await usageStore?.add(input: 0, cacheHit: 0, output: 0, speech: billable, provider: requested.provider)
            return audio
        }
        #endif
        guard ["stella", "tide"].contains(voice) else { throw DeepSeekError.message("不支持这个音色") }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw DeepSeekError.message("没有可朗读的文字") }
        // Counting every non-ASCII scalar twice is conservative for the documented billing limit.
        let billable = text.unicodeScalars.reduce(0) { $0 + ($1.isASCII ? 1 : 2) }
        guard billable <= 10_000 else { throw DeepSeekError.message("这一段超过语音接口字数上限，请缩短后重试") }
        let request = try request(path: "/v1/tools/tts", body: ["text": text, "voice_id": voice, "format": "pcm"], timeout: 180)
        guard (request.httpBody?.count ?? 0) <= 65_536 else { throw DeepSeekError.message("语音请求超过 64 KiB 上限") }
        let (pcm, response) = try await send(request)
        let contentType = response.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        guard contentType.split(separator: ";").first?.trimmingCharacters(in: .whitespaces) == "audio/pcm" else {
            throw DeepSeekError.message("语音接口没有返回 PCM 音频，未缓存此次响应")
        }
        let wav = try Self.wavFromPCM(pcm)
        try await usageStore?.add(input: 0, cacheHit: 0, output: 0, speech: billable)
        return wav
    }

    private func recordUsage(_ usage: [String: Any]?) async throws {
        guard let usage else { return }
        let input = usage["prompt_tokens"] as? Int ?? 0
        let hit = (usage["prompt_cache_hit_tokens"] ?? usage["cache_hit_tokens"]) as? Int ?? 0
        let output = usage["completion_tokens"] as? Int ?? 0
        await meter.add(input: input, cacheHit: hit, output: output)
        try await usageStore?.add(input: input, cacheHit: hit, output: output, speech: 0)
    }

    func chatText(messages: [[String: String]], maxTokens: Int = 3000, operation: String = "translate") async throws -> String {
        #if canImport(ReaderCore)
        if usesCommonCore {
            let result = try await MobileIntelligence.kernel().complete(messages, task: operation, tokens: maxTokens)
            try await account(result)
            guard !result.text.isEmpty, result.finish == "stop" else { throw DeepSeekError.incompleteResponse }
            return result.text
        }
        #endif
        let body: [String: Any] = ["model": model, "messages": messages, "stream": false,
            "thinking": ["type": "disabled"], "temperature": 0.2, "max_tokens": maxTokens]
        let (data, _) = try await send(request(path: "/chat/completions", body: body, timeout: 180))
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choice = (object["choices"] as? [[String: Any]])?.first,
              let message = choice["message"] as? [String: Any], let text = message["content"] as? String,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw DeepSeekError.incompleteResponse }
        try await recordUsage(object["usage"] as? [String: Any])
        guard choice["finish_reason"] as? String == "stop" else { throw DeepSeekError.incompleteResponse }
        return text
    }

    struct StreamResult { var text: String; var finish: String }
    /// Streaming calls are never automatically replayed: emitted tokens have already been paid for.
    func stream(messages: [[String: String]], maxTokens: Int = 8192,
                onDelta: @escaping @Sendable (String) async -> Void) async throws -> StreamResult {
        #if canImport(ReaderCore)
        if usesCommonCore {
            let (stream, sink) = AsyncStream.makeStream(of: String.self)
            let consumer = Task { for await piece in stream { await onDelta(piece) } }
            do {
                let result = try await MobileIntelligence.kernel().complete(messages, task: "ask", tokens: maxTokens) {
                    sink.yield($0)
                }
                sink.finish()
                await consumer.value
                try await account(result)
                guard !result.text.isEmpty, ["stop","length"].contains(result.finish) else { throw DeepSeekError.incompleteResponse }
                return StreamResult(text: result.text, finish: result.finish)
            } catch {
                sink.finish()
                await consumer.value
                throw error
            }
        }
        #endif
        let body: [String: Any] = ["model": model, "messages": messages, "stream": true,
            "stream_options": ["include_usage": true], "thinking": ["type": "disabled"],
            "temperature": 0.2, "max_tokens": maxTokens]
        let req = try request(path: "/chat/completions", body: body, timeout: 600)
        let (bytes, response) = try await session.bytes(for: req)
        guard let http = response as? HTTPURLResponse else { throw DeepSeekError.incompleteResponse }
        guard http.statusCode == 200 else { throw DeepSeekError.http(status: http.statusCode) }
        var text = "", finish = "", done = false
        var usage: [String: Any]?
        do {
            for try await line in bytes.lines {
                try Task.checkCancellation()
                guard line.hasPrefix("data:") else { continue }
                let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                if payload == "[DONE]" { done = true; break }
                guard let object = try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] else { continue }
                if object["error"] != nil { throw DeepSeekError.message("回答没有完成，请重试") }
                if let got = object["usage"] as? [String: Any] { usage = got }
                if let choice = (object["choices"] as? [[String: Any]])?.first {
                    if let value = choice["finish_reason"] as? String { finish = value }
                    if let delta = choice["delta"] as? [String: Any], let fragment = delta["content"] as? String {
                        text += fragment; await onDelta(fragment)
                    }
                }
            }
        } catch {
            // On a stopped stream the provider may not have sent usage. Preserve the known
            // billed portion as an estimate rather than showing zero consumption.
            if let usage { try await recordUsage(usage) }
            else if !text.isEmpty { try await usageStore?.add(input: 0, cacheHit: 0, output: Self.estimatedTokens(text), speech: 0) }
            throw error
        }
        try await recordUsage(usage)
        guard done, !text.isEmpty, ["stop", "length"].contains(finish) else { throw DeepSeekError.incompleteResponse }
        return StreamResult(text: text, finish: finish)
    }

    static func estimatedTokens(_ text: String) -> Int {
        let all = text.unicodeScalars
        let cjk = all.filter { (0x3040...0x30ff).contains($0.value) || (0x3400...0x9fff).contains($0.value) || (0xf900...0xfaff).contains($0.value) }.count
        return (cjk * 6 + (all.count - cjk) * 3 + 9) / 10
    }

    func recognizePDFPage(_ pdf: Data) async throws -> String {
        let boundary = "reader-" + UUID().uuidString
        var req = try request(path: "/v1/tools/ocr", body: [:], timeout: 300)
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"purpose\"\r\n\r\ntext_recognition\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"page.pdf\"\r\nContent-Type: application/pdf\r\n\r\n".utf8)
        body.append(pdf); body.append(Data("\r\n--\(boundary)--\r\n".utf8)); req.httpBody = body
        let (data, _) = try await send(req)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pages = object["pages"] as? [[String: Any]] else { throw DeepSeekError.incompleteResponse }
        try await recordUsage(object["usage"] as? [String: Any])
        let text = pages.compactMap { $0["text"] as? String }.joined(separator: "\n\n")
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw DeepSeekError.message("这一页没有识别到文字") }
        return text
    }

    static func wavFromPCM(_ pcm: Data) throws -> Data {
        guard !pcm.isEmpty, pcm.count.isMultiple(of: 2), pcm.count <= 24_000 * 2 * 1_800 else {
            throw DeepSeekError.message("语音响应为空、不完整或超过时长上限")
        }
        var result = Data()
        func ascii(_ value: String) { result.append(contentsOf: value.utf8) }
        func u16(_ value: UInt16) { var n = value.littleEndian; withUnsafeBytes(of: &n) { result.append(contentsOf: $0) } }
        func u32(_ value: UInt32) { var n = value.littleEndian; withUnsafeBytes(of: &n) { result.append(contentsOf: $0) } }
        ascii("RIFF"); u32(UInt32(pcm.count) + 36); ascii("WAVEfmt "); u32(16)
        u16(1); u16(1); u32(24_000); u32(48_000); u16(2); u16(16)
        ascii("data"); u32(UInt32(pcm.count)); result.append(pcm)
        return result
    }
}


struct ReaderUsageMonth: Codable, Identifiable, Sendable {
    var month: String
    var input = 0
    var cacheHit = 0
    var output = 0
    var speech = 0
    var ocrPages: Int?
    var providers: [String: Int]?
    var id: String { month }

    static func providerKind(_ key: String) -> Bool {
        key.range(of: #"^(?:llm:[a-z0-9][a-z0-9_-]{0,31}:(?:in|hit|out)|tts:[a-z0-9][a-z0-9_-]{0,31}:chars)\z"#,
                  options: .regularExpression) != nil
    }
}

actor ReaderUsageStore {
    static let shared = ReaderUsageStore()
    let url: URL
    init(url: URL = ReaderPaths.support.appendingPathComponent("service-usage.json")) { self.url = url }
    func snapshot() throws -> [ReaderUsageMonth] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try JSONDecoder().decode([ReaderUsageMonth].self, from: Data(contentsOf: url))
    }
    func add(input: Int, cacheHit: Int, output: Int, speech: Int, ocrPages: Int = 0, provider: String = "deepseek", date: Date = Date()) throws {
        let parts = Calendar.current.dateComponents([.year, .month], from: date)
        let month = String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
        var rows = try snapshot()
        if !rows.contains(where: { $0.month == month }) { rows.append(ReaderUsageMonth(month: month)) }
        let i = rows.firstIndex { $0.month == month }!
        if provider == "deepseek" {
            rows[i].input += max(0, input); rows[i].cacheHit += max(0, cacheHit)
            rows[i].output += max(0, output); rows[i].speech += max(0, speech)
            if ocrPages > 0 { rows[i].ocrPages = (rows[i].ocrPages ?? 0) + ocrPages }
        } else {
            var amounts = rows[i].providers ?? [:]
            for (key, n) in [("llm:\(provider):in", input), ("llm:\(provider):hit", cacheHit),
                             ("llm:\(provider):out", output), ("tts:\(provider):chars", speech)] where n > 0 {
                guard ReaderUsageMonth.providerKind(key) else { throw ReaderError.message("无法识别服务商代号。") }
                amounts[key, default: 0] += n
            }
            rows[i].providers = amounts
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(rows.sorted { $0.month > $1.month }).write(to: url, options: .atomic)
    }
}

struct ReaderTokenUsage: Codable, Sendable {
    var input = 0
    var cacheHit = 0
    var output = 0
    static func -(lhs: Self, rhs: Self) -> Self {
        Self(input: max(0, lhs.input - rhs.input), cacheHit: max(0, lhs.cacheHit - rhs.cacheHit), output: max(0, lhs.output - rhs.output))
    }
}
actor ReaderUsageMeter {
    private var usage = ReaderTokenUsage()
    func snapshot() -> ReaderTokenUsage { usage }
    func add(input: Int, cacheHit: Int, output: Int) {
        usage.input += max(0, input); usage.cacheHit += max(0, cacheHit); usage.output += max(0, output)
    }
}
