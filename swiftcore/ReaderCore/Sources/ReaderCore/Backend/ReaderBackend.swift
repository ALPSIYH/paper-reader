import Foundation

// 接口层：界面要数据时只认这一层，不认「本机端口上的服务」。
// 两个实现：HTTPBackend 照旧走本机端口（现在的 Python 服务）；LocalBackend 在应用里直接算。
// 请求和回应保持服务现在的样子（方法、路径、查询、JSON），所以界面的代码不用改，两个实现也能用同一个请求逐项比对。

public struct BackendRequest: Sendable {
    public var method: String
    public var path: String                 // 不带开头的斜线，例如 "docs/d_123/notes"
    public var query: [String: String]
    public var body: Data?
    public var contentType: String?
    public var headers: [String: String] = [:]      // 其他请求头（例如改文档时的 If-Match）
    public init(_ method: String = "GET", _ path: String, query: [String: String] = [:], body: Data? = nil, contentType: String? = nil) {
        self.method = method.uppercased()
        self.path = path.hasPrefix("/") ? String(path.dropFirst()) : path
        self.query = query; self.body = body; self.contentType = contentType
    }
    public static func json(_ method: String, _ path: String, _ object: Any) throws -> BackendRequest {
        BackendRequest(method, path, body: try JSONSerialization.data(withJSONObject: object), contentType: "application/json")
    }
}

public struct BackendResponse: Sendable {
    public var status: Int
    public var headers: [String: String]    // 名字一律小写
    public var body: Data
    public init(status: Int, headers: [String: String] = [:], body: Data) { self.status = status; self.headers = headers; self.body = body }
    public var ok: Bool { (200..<300).contains(status) }
    public static func json(_ status: Int = 200, _ object: Any) -> BackendResponse {
        let d = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        return BackendResponse(status: status, headers: ["content-type": "application/json; charset=utf-8"], body: d)
    }
    public static func error(_ status: Int, _ message: String) -> BackendResponse { json(status, ["error": message]) }
}

public protocol ReaderBackend: Sendable {
    // 一问一答：绝大多数接口
    func send(_ request: BackendRequest) async throws -> BackendResponse
    // 一行一行陆续到的回应：事件流（events）、问 AI 的流式回答（ask）
    func lines(_ request: BackendRequest) -> AsyncThrowingStream<String, Error>
    // 交给系统控件直接读的资源（音频、PDF、图）：给一个它能打开的地址
    func resourceURL(_ path: String, query: [String: String]) -> URL?
}

public extension ReaderBackend {
    func get(_ path: String, _ query: [String: String] = [:]) async throws -> BackendResponse { try await send(BackendRequest("GET", path, query: query)) }
    func decode<T: Decodable>(_ type: T.Type, _ request: BackendRequest) async throws -> T {
        let r = try await send(request)
        guard r.ok else { throw BackendError.status(r.status, String(data: r.body, encoding: .utf8) ?? "") }
        return try JSONDecoder().decode(T.self, from: r.body)
    }
}

public enum BackendError: LocalizedError {
    case status(Int, String)
    public var errorDescription: String? {
        switch self {
        case .status(let code, let body):
            if let o = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any], let e = o["error"] as? String { return e }
            return "服务器回应 \(code)"
        }
    }
}
