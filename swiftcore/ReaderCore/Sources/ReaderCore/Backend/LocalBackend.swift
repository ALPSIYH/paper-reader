import Foundation

// 在应用里直接算的那个实现。一条一条接口搬过来：搬好的在这里登记（register），还没搬的转给 fallback（现在的服务）。
// 全部搬完、fallback 拿掉，应用就不需要服务了。
public final class LocalBackend: ReaderBackend, @unchecked Sendable {
    public typealias Handler = @Sendable (_ request: BackendRequest, _ args: [String: String]) async throws -> BackendResponse

    struct Route { let method: String; let parts: [String]; let pattern: String; let run: Handler }
    private var routes: [Route] = []
    public let fallback: ReaderBackend?
    private let lock = NSLock()

    public init(fallback: ReaderBackend? = nil) { self.fallback = fallback }

    // 路径模板：花括号里是参数，例如 "docs/{id}/notes"
    public func register(_ method: String, _ pattern: String, _ run: @escaping Handler) {
        lock.lock(); defer { lock.unlock() }
        routes.append(Route(method: method.uppercased(), parts: pattern.split(separator: "/").map(String.init), pattern: pattern, run: run))
    }
    public var registered: [String] { lock.lock(); defer { lock.unlock() }; return routes.map { "\($0.method) \($0.pattern)" } }

    static func match(_ parts: [String], _ path: String) -> [String: String]? {
        // 空的一节（结尾多一个斜线、连着两个斜线）不算同一个路径，和服务的整段匹配一样
        let got = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard got.count == parts.count else { return nil }
        var args: [String: String] = [:]
        for (p, g) in zip(parts, got) {
            if p.hasPrefix("{"), p.hasSuffix("}") { if g.isEmpty { return nil }; args[String(p.dropFirst().dropLast())] = g.removingPercentEncoding ?? g }
            else if p != g { return nil }
        }
        return args
    }
    private func find(_ r: BackendRequest) -> (Route, [String: String])? {
        lock.lock(); defer { lock.unlock() }
        for route in routes where route.method == r.method { if let a = Self.match(route.parts, r.path) { return (route, a) } }
        return nil
    }
    public func handlesLocally(_ r: BackendRequest) -> Bool { find(r) != nil }

    public func send(_ r: BackendRequest) async throws -> BackendResponse {
        if let (route, args) = find(r) {
            do { return try await route.run(r, args) }
            catch let e as ApiError { return e.response }
            catch { return .error(500, "服务器错误：\(error.localizedDescription)") }
        }
        if let f = fallback { return try await f.send(r) }
        // 照服务的说法：路径对、方法不对是 405
        let other = lock.withLock { routes.contains { Self.match($0.parts, r.path) != nil } }
        return other ? .error(405, "这个端点不接受 \(r.method)") : .error(404, "没有这个端点")
    }
    public func lines(_ r: BackendRequest) -> AsyncThrowingStream<String, Error> {
        if let (route, args) = findLines(r) { return route.run(r, args) }
        if let f = fallback { return f.lines(r) }
        return AsyncThrowingStream { $0.finish(throwing: BackendError.status(404, "")) }
    }
    public func resourceURL(_ path: String, query: [String: String]) -> URL? {
        lock.lock(); let all = resources; lock.unlock()
        for f in all { if let u = f(path, query) { return u } }
        return fallback?.resourceURL(path, query: query)
    }

    // 一行一行陆续到的接口（事件流、问 AI 的流式回答）：和 register 一样按方法与路径模板登记。
    // 开始之前就能判定的错误（参数不对、文档不存在），处理函数让流以 BackendError.status(状态码, JSON 文字) 结束
    public typealias LineHandler = @Sendable (_ request: BackendRequest, _ args: [String: String]) -> AsyncThrowingStream<String, Error>
    struct LineRoute { let method: String; let parts: [String]; let pattern: String; let run: LineHandler }
    private var lineRoutes: [LineRoute] = []
    public func registerLines(_ method: String, _ pattern: String, _ run: @escaping LineHandler) {
        lock.lock(); defer { lock.unlock() }
        lineRoutes.append(LineRoute(method: method.uppercased(), parts: pattern.split(separator: "/").map(String.init), pattern: pattern, run: run))
    }
    private func findLines(_ r: BackendRequest) -> (LineRoute, [String: String])? {
        lock.lock(); defer { lock.unlock() }
        for route in lineRoutes where route.method == r.method { if let a = Self.match(route.parts, r.path) { return (route, a) } }
        return nil
    }
    public var registeredLines: [String] { lock.lock(); defer { lock.unlock() }; return lineRoutes.map { "\($0.method) \($0.pattern)" } }

    // 交给系统控件直接读的本地文件（音频、PDF、图）：登记一个「这个路径我认得就给地址」的函数，依登记的顺序问
    public typealias ResourceHandler = @Sendable (_ path: String, _ query: [String: String]) -> URL?
    private var resources: [ResourceHandler] = []
    public func registerResource(_ f: @escaping ResourceHandler) { lock.lock(); resources.append(f); lock.unlock() }
}

public enum CoreRoutes {}
