import Foundation

// 事件流（tts_server.py 的 SseClient、EventBus、r_events）。服务没有了，事件直接在应用里传：
// 界面要的还是一行一行的 SSE 文字（event: …／data: …），所以原来读事件流的代码不用改。
// 只承认一个作用中的 client：新的连上时旧的收到 superseded 并断线；被取代的再连（不带 takeover）立刻再收到一次 superseded。
// 每 15 秒一行 ": ping"。事件：hello、superseded、segment、coverage、task、recent、playlists、synthesis、sources。
final class SynthSseClient: @unchecked Sendable {
    let cid: String
    let connectedAt = Date().timeIntervalSince1970
    private let lock = NSLock()
    private(set) var closed = false
    private var sink: AsyncThrowingStream<String, Error>.Continuation?
    private var backlog: [String] = []
    private var count = 0
    init(_ cid: String) { self.cid = cid }

    // json.dumps(data, ensure_ascii=False, default=str)：默认的分隔（", "、": "）
    static func frame(_ event: String, _ data: Any) -> [String] { ["event: \(event)", "data: \(PJ.from(data).dumps())"] }

    func send(_ event: String, _ data: Any) {
        lock.lock(); defer { lock.unlock() }
        if closed { return }
        count += 1
        if count > 2000 && sink == nil { closed = true; return }        // 收不动的 client 直接断线（Python 的队列上限 2000）
        for l in SynthSseClient.frame(event, data) { emit(l) }
    }
    func raw(_ line: String) { lock.lock(); defer { lock.unlock() }; if !closed { emit(line) } }
    private func emit(_ line: String) { if let s = sink { s.yield(line) } else { backlog.append(line) } }
    // 结束这条流。finish 会当场调用流的 onTermination（它又会回到 disconnect、close），所以要在放开锁之后才调用
    func close() {
        lock.lock()
        closed = true
        let s = sink; sink = nil
        lock.unlock()
        s?.finish()
    }
    func attach(_ s: AsyncThrowingStream<String, Error>.Continuation) {
        lock.lock()
        for l in backlog { s.yield(l) }
        backlog = []
        let over = closed
        if !over { sink = s }
        lock.unlock()
        if over { s.finish() }
    }
}

final class SynthBus: @unchecked Sendable {
    static let heartbeat = 15.0             // SSE_HEARTBEAT_S
    static let reClient = DocsPy.Regex("^[A-Za-z0-9_-]{8,64}\\z")
    private let lock = NSLock()
    private var active: SynthSseClient?
    private var superseded: [String: Double] = [:]
    private var pendingCov: [String] = []
    private(set) var lastSeen = Date().timeIntervalSince1970
    // hello 的内容（App.status）与连上之后要做的事（Scheduler.poke("client")），由调度那一边给
    var status: (_ cid: String, _ isActive: Bool) -> [String: Any] = { cid, a in ["client": cid, "active_client": a] }
    var onConnect: (() -> Void)?
    // 作用中的 client 变了（CoreDocs.activeClientId 跟着改）
    var onActiveChanged: ((String?) -> Void)?

    // EventBus.active_id
    var activeId: String? {
        lock.lock(); defer { lock.unlock() }
        if let a = active, !a.closed { return a.cid }
        return nil
    }

    // EventBus.connect
    func connect(_ cid: String, takeover: Bool = false) -> SynthSseClient {
        let c = SynthSseClient(cid)
        lock.lock()
        if superseded[cid] != nil && !takeover {
            lock.unlock()
            c.send("superseded", ["client": cid, "reason": "已在另一个窗口打开"])
            c.close()
            return c
        }
        var gone: SynthSseClient?
        if let old = active, !old.closed {
            if old.cid != cid {
                old.send("superseded", ["client": old.cid, "reason": "已在另一个窗口打开"])
                superseded[old.cid] = Date().timeIntervalSince1970
            }
            gone = old
        }
        superseded[cid] = nil
        if superseded.count > 100 { for k in superseded.sorted(by: { $0.value < $1.value }).prefix(50) { superseded[k.key] = nil } }
        active = c
        lastSeen = Date().timeIntervalSince1970
        lock.unlock()
        gone?.close()                   // 放开锁之后才结束旧的那条流（它的 onTermination 会回到 disconnect）
        onActiveChanged?(cid)
        c.send("hello", status(cid, true))
        onConnect?()
        return c
    }
    // EventBus.disconnect
    func disconnect(_ c: SynthSseClient) {
        lock.lock()
        var changed = false
        if active === c { active = nil; lastSeen = Date().timeIntervalSince1970; changed = true }
        lock.unlock()
        c.close()
        if changed { onActiveChanged?(nil) }
    }
    // EventBus.publish：只送给作用中的那个 client
    func publish(_ event: String, _ data: Any) {
        lock.lock(); let a = active; lock.unlock()
        if let a, !a.closed { a.send(event, data) }
    }
    // EventBus.coverage_changed：有作用中的 client 时记下来，每秒合并送一次（flushCoverage）
    func coverageChanged(_ ids: [String]) {
        guard activeId != nil else { return }
        lock.lock(); defer { lock.unlock() }
        for id in ids where !pendingCov.contains(id) { pendingCov.append(id) }
    }
    func takePendingCoverage() -> [String] {
        lock.lock(); defer { lock.unlock() }
        let ids = pendingCov; pendingCov = []
        return ids
    }

    // r_events 的本体：一行一行的 SSE（空行不送，和 URLSession 的 bytes.lines 读到的一样）。流被读的那一方结束时断开
    func lines(client cid: String, takeover: Bool) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { out in
            let c = self.connect(cid, takeover: takeover)
            out.onTermination = { _ in self.disconnect(c) }
            out.yield("retry: 3000")
            c.attach(out)
            let beat = Thread { [weak c] in
                while let c, !c.closed {
                    Thread.sleep(forTimeInterval: SynthBus.heartbeat)
                    c.raw(": ping")
                }
            }
            beat.name = "sse-heartbeat"; beat.start()
        }
    }
}

// 从前的一层壳：LocalBackend 那时不能登记逐行的接口、也给不出本地文件地址，事件流和音频文件的地址放在这里。
// 现在这两样都登记在 LocalBackend 上（registerSynth 里的 registerLines("GET", "events") 与 registerResource），应用直接用 LocalBackend 就够了；
// 这个类型只为还在用它的地方留着，三个出口都原样交给里面的 LocalBackend。
public final class SynthBackend: ReaderBackend, @unchecked Sendable {
    public let inner: LocalBackend
    public let app: CoreApp
    public init(_ inner: LocalBackend, _ app: CoreApp) { self.inner = inner; self.app = app }
    public func send(_ request: BackendRequest) async throws -> BackendResponse { try await inner.send(request) }
    public func lines(_ r: BackendRequest) -> AsyncThrowingStream<String, Error> { inner.lines(r) }
    public func resourceURL(_ path: String, query: [String: String]) -> URL? { inner.resourceURL(path, query: query) }
}
