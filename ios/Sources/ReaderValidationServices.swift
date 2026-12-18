#if DEBUG
import Foundation

/// Explicit, isolated UI validation transport. It replaces only HTTP responses;
/// production parsers, validation, checkpoints, queue and stores still run.
enum ReaderValidationServices {
    static let argument = "--ui-services-fixture"
    static var enabled: Bool { ProcessInfo.processInfo.arguments.contains(argument) }
    static func client(usageStore: ReaderUsageStore? = nil) -> DeepSeekClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReaderValidationProtocol.self]
        configuration.urlCache = nil
        return DeepSeekClient(session: URLSession(configuration: configuration),
                              keyProvider: { "ui-fixture-not-a-real-key" }, retryDelays: [], usageStore: usageStore)
    }
    static let recognizedText = "## Introduction\n\n" + String(repeating:
        "This simulated paper studies institutions and political participation with 100 respondents. The theory explains how institutions shape the evidence and the decisions of the public. ", count: 8)
        + "\n\n## Results\n\n" + String(repeating:
        "The evidence in this simulated study supports a limited association. The data describe the institutions and the results of the research, without identifying a causal effect. ", count: 8)
}

actor ReaderValidationRequests {
    static let shared = ReaderValidationRequests()
    struct Entry: Codable, Sendable {
        var id: UUID; var path: String; var kind: String; var state: String; var date: Date
    }
    private var entries: [Entry] = []
    private var url = ReaderPaths.support.appendingPathComponent("ui-service-fixture-requests.json")
    func reset(url: URL) throws { self.url = url; entries = []; try save() }
    func snapshot() -> [Entry] { entries }
    func begin(_ id: UUID, path: String, kind: String) throws {
        entries.append(.init(id: id, path: path, kind: kind, state: "started", date: Date())); try save()
    }
    func finish(_ id: UUID, state: String) throws {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].state = state; try save()
    }
    private func save() throws {
        try ReaderPaths.create(url.deletingLastPathComponent())
        try JSONEncoder().encode(entries).write(to: url, options: .atomic)
    }
}

private struct ReaderValidationReply {
    var kind: String
    var contentType = "application/json"
    var chunks: [Data]
    var interval: Duration = .milliseconds(450)
}

/// This protocol is installed only in its own ephemeral session. Every request
/// is intercepted, including unknown hosts/paths: none can fall through to HTTP.
final class ReaderValidationProtocol: URLProtocol, @unchecked Sendable {
    private let transfer = ReaderValidationTransfer()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Task { await transfer.start(self) } }
    override func stopLoading() { Task { await transfer.stop() } }
}

private actor ReaderValidationTransfer {
    private let id = UUID()
    private var stopped = false
    private var finished = false
    func stop() async {
        stopped = true
        guard !finished else { return }
        do { try await ReaderValidationRequests.shared.finish(id, state: "cancelled") }
        catch { /* Cancellation has no consumer; do not resume or send another callback. */ }
    }
    func start(_ owner: ReaderValidationProtocol) async {
        guard !stopped else { return }
        do {
            let reply: ReaderValidationReply
            do { reply = try ReaderValidationResponses.reply(owner.request) }
            catch {
                try await ReaderValidationRequests.shared.begin(id, path: owner.request.url?.path ?? "", kind: "rejected")
                throw error
            }
            try await ReaderValidationRequests.shared.begin(id, path: owner.request.url?.path ?? "", kind: reply.kind)
            guard !stopped else {
                try await ReaderValidationRequests.shared.finish(id, state: "cancelled"); return
            }
            let response = HTTPURLResponse(url: owner.request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": reply.contentType])!
            owner.client?.urlProtocol(owner, didReceive: response, cacheStoragePolicy: .notAllowed)
            for chunk in reply.chunks {
                try await Task.sleep(for: reply.interval)
                guard !stopped else { return }
                owner.client?.urlProtocol(owner, didLoad: chunk)
            }
            try await ReaderValidationRequests.shared.finish(id, state: "completed")
            guard !stopped else { return }
            finished = true; owner.client?.urlProtocolDidFinishLoading(owner)
        } catch {
            guard !stopped else { return }
            do { try await ReaderValidationRequests.shared.finish(id, state: "failed") }
            catch { /* The original error is delivered below; no payload is logged. */ }
            finished = true; owner.client?.urlProtocol(owner, didFailWithError: error)
        }
    }
}

private enum ReaderValidationResponses {
    static let usage = ["prompt_tokens": 100, "prompt_cache_hit_tokens": 20, "completion_tokens": 40]
    static func failure() -> Error {
        NSError(domain: "ReaderValidationServices", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "模拟服务未识别此请求；没有发送网络请求"])
    }
    static func body(_ request: URLRequest) throws -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { throw failure() }
        stream.open(); defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = stream.read(&buffer, maxLength: buffer.count)
            guard n >= 0 else { throw failure() }
            if n == 0 { break }; data.append(contentsOf: buffer.prefix(n))
        }
        return data
    }
    static func json(_ value: Any) throws -> Data { try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) }
    static func chat(_ value: Any, kind: String) throws -> ReaderValidationReply {
        let content = try (value as? String ?? String(decoding: json(value), as: UTF8.self))
        return ReaderValidationReply(kind: kind, chunks: [try json([
            "choices": [["finish_reason": "stop", "message": ["content": content]]], "usage": usage])])
    }
    static func reply(_ request: URLRequest) throws -> ReaderValidationReply {
        guard request.url?.scheme == "https", request.url?.host == "api.deepseek.com", request.httpMethod == "POST" else { throw failure() }
        if request.url?.path == "/v1/tools/ocr" {
            let data = try body(request)
            guard request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data;") == true,
                  data.range(of: Data("%PDF-".utf8)) != nil else { throw failure() }
            return .init(kind: "ocr", chunks: [try json(["pages": [["text": ReaderValidationServices.recognizedText]], "usage": usage])])
        }
        guard ["/chat/completions", "/v1/chat/completions"].contains(request.url?.path ?? ""),
              let object = try JSONSerialization.jsonObject(with: body(request)) as? [String: Any],
              let messages = object["messages"] as? [[String: String]],
              let system = messages.first?["content"], messages.first?["role"] == "system",
              let user = messages.last?["content"] else { throw failure() }
        let prompts = try ReaderServicePrompts()
        let ask = try prompts.text("ASK_SYSTEM")
        if object["stream"] as? Bool == true {
            guard system == ask || system.hasPrefix(ask + "\n\n") else { throw failure() }
            let pieces = ["【模拟响应】", "这段回答用于验证问 AI 的流式展示与停止保存。", "\n\n"]
                + Array(repeating: ["研究区分了相关关系与因果解释。", "当前证据支持有限的关联，", "需要结合原文的方法与边界来理解。", "\n"], count: 5).flatMap { $0 }
            var chunks = try pieces.map { Data(("data: " + String(decoding: try json(["choices": [["delta": ["content": $0], "finish_reason": NSNull()]]]), as: UTF8.self) + "\n\n").utf8) }
            chunks.append(Data(("data: " + String(decoding: try json(["choices": [["delta": [:], "finish_reason": "stop"]]], merging: ["usage": usage]), as: UTF8.self) + "\n\ndata: [DONE]\n\n").utf8))
            return .init(kind: "ask", contentType: "text/event-stream", chunks: chunks, interval: .milliseconds(250))
        }
        if system == (try prompts.text("TRANSLATE_SYSTEM")) {
            return try chat("【模拟译文】研究考察了制度与政治参与之间的关系，并区分关联证据与因果解释。\n\n原文：" + user, kind: "translation")
        }
        if system == (try prompts.text("PROOF_SYSTEM")),
           let input = try? JSONSerialization.jsonObject(with: Data(user.utf8)) as? [String: Any],
           let blocks = input["blocks"] as? [[String: String]], blocks.allSatisfy({ $0["id"] != nil && $0["a"] != nil }) {
            return try chat(["blocks": blocks.map { ["id": $0["id"]!, "text": $0["a"]!, "status": "ok"] }], kind: "ocr-proof")
        }
        if system == (try prompts.text("OUTLINE_SYSTEM")) {
            let headings = ["Introduction", "Results", "Discussion", "Conclusion"].filter { user.contains($0) }
            return try chat(["sections": headings.map { ["heading": $0] }], kind: "outline")
        }
        if system == (try prompts.text("SUMMARY_SYSTEM")) {
            if user.contains("aggregation phase") {
                return try chat(["title_zh": "模拟文献：制度与参与", "synthesis": ["核心贡献", "关键发现", "方法亮点"].map { ["label": $0, "items": ["【模拟响应】用于验证速读稿生成、校验与保存。"]] }], kind: "synthesis")
            }
            guard let line = user.components(separatedBy: "\n").first(where: { $0.hasPrefix("section_name_verbatim:") }) else { throw failure() }
            let name = String(line.dropFirst("section_name_verbatim:".count)).trimmingCharacters(in: .whitespaces)
            return try chat(["en": name, "zh": "模拟章节", "body": "- 【模拟响应】本节考察制度与参与的关系，并说明证据范围。\n    - 样本与研究设计提供了关联证据；这段模拟内容用于验证层级、保存和展示，不能作为论文结论。"], kind: "summary")
        }
        if system == (try prompts.text("OVERVIEW_SYSTEM")) {
            return try chat(["question": "【模拟响应】制度如何关联政治参与？", "argument": "制度提供参与条件。",
                "design": ["data": "模拟研究资料", "method": "关联分析"], "findings": ["参与存在差异", "证据适用范围有限"],
                "contribution": "验证概览六栏的真实保存流程。", "limits": "模拟响应，不是论文结论。"], kind: "overview")
        }
        if system.hasPrefix("Classify and group academic PDF source lines into natural document blocks.") {
            let end = user.range(of: "\nPrevious response")?.lowerBound ?? user.endIndex
            guard let lines = try? JSONDecoder().decode([ReadingDocument.Line].self, from: Data(user[..<end].utf8)), !lines.isEmpty else { throw failure() }
            let groups = ReadingDocument.nativeGroups(lines)
            return try chat(["groups": try JSONSerialization.jsonObject(with: JSONEncoder().encode(groups))], kind: "structure")
        }
        guard let input = try? JSONSerialization.jsonObject(with: Data(user.utf8)) as? [String: Any], let stage = input["stage"] as? String else { throw failure() }
        switch stage {
        case "glossary" where system.hasPrefix("From the complete academic source,"):
            return try chat(["terms": []], kind: stage)
        case "translate" where system.hasPrefix("Translate only the supplied blocks,"):
            guard let blocks = input["blocks"] as? [[String: String]], blocks.allSatisfy({ $0["id"] != nil && $0["text"] != nil }) else { throw failure() }
            return try chat(["translations": blocks.map { ["id": $0["id"]!, "zh": "模拟译文：" + $0["text"]!] }], kind: stage)
        case "review" where system.hasPrefix("Act as an independent academic translation editor.") || system.hasPrefix("你是独立复核者，"):
            guard let blocks = input["blocks"] as? [[String: Any]], blocks.allSatisfy({ $0["id"] is String && $0["translation"] is String }) else { throw failure() }
            return try chat(["reviews": blocks.map { ["id": $0["id"]!, "translation": $0["translation"]!, "verdict": "ok", "issues": []] }], kind: stage)
        case "document_review" where system.hasPrefix("Review this complete academic document"):
            return try chat(["structure_verified": true, "issues": []], kind: stage)
        default: throw failure()
        }
    }
    private static func json(_ value: [String: Any], merging other: [String: Any]) throws -> Data {
        try json(value.merging(other) { _, new in new })
    }
}
#endif
