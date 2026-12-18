import Foundation

// 照旧走本机端口：现在的 Python 服务。写请求带上服务要求的 X-Reader 头
public final class HTTPBackend: ReaderBackend, @unchecked Sendable {
    public let base: URL
    private let session: URLSession
    private let streams: URLSession

    public init(base: URL, timeout: TimeInterval = 20) {
        self.base = base
        let c = URLSessionConfiguration.ephemeral
        c.requestCachePolicy = .reloadIgnoringLocalCacheData; c.urlCache = nil
        c.timeoutIntervalForRequest = timeout; c.waitsForConnectivity = false; c.httpMaximumConnectionsPerHost = 8
        session = URLSession(configuration: c)
        streams = URLSession(configuration: .ephemeral)
    }

    public func resourceURL(_ path: String, query: [String: String] = [:]) -> URL? {
        var c = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        if !query.isEmpty { c?.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) } }
        return c?.url
    }

    private func urlRequest(_ r: BackendRequest) throws -> URLRequest {
        guard let u = resourceURL(r.path, query: r.query) else { throw URLError(.badURL) }
        var q = URLRequest(url: u)
        q.httpMethod = r.method
        if r.method != "GET" { q.setValue("1", forHTTPHeaderField: "X-Reader") }
        if let t = r.contentType { q.setValue(t, forHTTPHeaderField: "Content-Type") }
        for (k, v) in r.headers { q.setValue(v, forHTTPHeaderField: k) }
        q.httpBody = r.body
        return q
    }

    public func send(_ r: BackendRequest) async throws -> BackendResponse {
        let (d, resp) = try await session.data(for: try urlRequest(r))
        guard let h = resp as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        var headers: [String: String] = [:]
        for (k, v) in h.allHeaderFields { if let k = k as? String, let v = v as? String { headers[k.lowercased()] = v } }
        return BackendResponse(status: h.statusCode, headers: headers, body: d)
    }

    public func lines(_ r: BackendRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { out in
            let task = Task {
                do {
                    let (bytes, resp) = try await streams.bytes(for: try urlRequest(r))
                    if let h = resp as? HTTPURLResponse, !(200..<300).contains(h.statusCode) { throw BackendError.status(h.statusCode, "") }
                    for try await line in bytes.lines { out.yield(line) }
                    out.finish()
                } catch { out.finish(throwing: error) }
            }
            out.onTermination = { _ in task.cancel() }
        }
    }
}
