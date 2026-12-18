import SwiftUI
import AVFoundation
import MediaPlayer

// 朗读稿的一段（服务器 GET /docs/{id}/segments）
struct Seg: Decodable {
    let n: Int
    let text: String
    let b: Int?              // 这一段开头的区块序号
    let url: String?
    let usable: Bool?
    let seconds: Double?
    let i: [Int]?            // 这一段的第一句、最后一句的序号
    let offsets: [Double]?   // 第二句起，每一句在音频里从第几秒开始
}
struct SegPage: Decodable { let total: Int; let voice: String?; let stale: Bool?; let segments: [Seg] }
struct DocVoice: Decodable { let voice: String?; let version: Int?; let heard: [[Int]]? }

// 朗读：合成由现用的语音服务商做（内核里调用），这里只管要哪一段、播放、跟读。
// 服务器只替「作用中的窗口」合成，所以按下播放时会连上事件流；网页版若开着，会显示「已在另一个窗口打开」。
@MainActor
final class Player: ObservableObject {
    enum State { case off, preparing, playing, paused }

    @Published var state: State = .off
    @Published var docId: String?
    @Published var title = ""
    @Published var segs: [Seg] = []
    @Published var cur = 0
    @Published var message: String? { didSet { brief = nil } }
    var brief: String?                         // 提示的短说法：播放条放不下两行时只写这一句，整句放在悬停说明里
    @Published var heard: Set<Int> = []                   // 这一篇听过的区块（目录上打勾、告诉服务器）
    @Published var sentence: (b: Int, text: String)?      // 正在读的这一句：在哪个区块、原文
    private var sentences: [Int: (b: Int, text: String)] = [:]
    private(set) var before: (b: Int, text: String)?      // 刚读完的上一句（边听边标要连同上一句时用）
    private var ticker: Any?
    @Published var voice = ""                  // 声音目录读到之前是空的（SpeechCatalog 填默认声音），开始朗读时换成文献自己的
    // 语速存在内核的偏好 rate 里，两端同步（条文 2.4）。读到之前先按 1 倍
    @Published var rate: Double = 1.0 {
        didSet {
            guard rate != oldValue else { return }
            if state == .playing { av.rate = Float(rate) }
            guard !loadingRate else { return }
            rateEdits += 1
            let r = rate
            Task { if let e = await Prefs.set(["rate": r]) { Toast.show("语速保存失败：\(e)", error: true) } }
        }
    }
    private var loadingRate = false, rateEdits = 0
    // 启动与服务重新连上时读一次。以前语速存在本机的 UserDefaults：还没搬过的，第一次启动时搬过去，覆盖偏好里原有的值：
    // 那是旧网页版留下的，不是电脑端一直在用的语速。读的时候用户已经改过的不搬，用户改的已经写进偏好。旧值留着不删，退回旧版时它还在
    func loadRate() async {
        let edits = rateEdits, ud = UserDefaults.standard
        guard let d = try? await API.data("prefs"), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let p = o["prefs"] as? [String: Any] else { return }
        var r = (p["rate"] as? NSNumber)?.doubleValue
        if !ud.bool(forKey: "rateInPrefs"), let old = ud.object(forKey: "rate") as? Double, edits == rateEdits {
            guard await Prefs.set(["rate": old]) == nil else { return }          // 没搬成：下次启动再搬
            r = old
        }
        ud.set(true, forKey: "rateInPrefs")
        guard let r, edits == rateEdits else { return }             // 读的时候用户改过：以用户改的为准
        loadingRate = true; rate = r; loadingRate = false
    }

    private let av: AVPlayer
    private let managesMediaControls: Bool
    private var client: String { Engine.shared.client }
    private var waiting: Task<Void, Never>?
    private var endObserver: NSObjectProtocol?
    private var seq = 0

    var on: Bool { state != .off }
    // 正在读的这一段盖住哪些区块：从它的 b 到下一段的 b 之前
    var range: Range<Int>? {
        guard on, segs.indices.contains(cur), let b = segs[cur].b else { return nil }
        let next = segs[(cur + 1)...].compactMap { $0.b }.first { $0 > b } ?? (b + 1)
        return b..<next
    }
    var status: String {
        if let m = message { return m }
        guard on, !segs.isEmpty else { return "" }
        return "第 \(cur + 1) / \(segs.count) 段" + (state == .preparing ? " · 准备中" : "")
    }

    static weak var shared: Player?
    init(audioPlayer: AVPlayer = AVPlayer(), managesMediaControls: Bool = true) {
        self.av = audioPlayer
        self.managesMediaControls = managesMediaControls
        Self.shared = self
        ticker = av.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 5), queue: .main) { [weak self] _ in Task { @MainActor in self?.tick() } }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] note in
            // 只认现在这一段播完：手动换段的瞬间，上一段的「播完」到了不算，否则会跳过一段
            let item = note.object as AnyObject?
            Task { @MainActor in if let self, item === self.av.currentItem { self.finished() } }
        }
        guard managesMediaControls else { return }
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.addTarget { [weak self] _ in Task { @MainActor in self?.resume() }; return .success }
        c.pauseCommand.addTarget { [weak self] _ in Task { @MainActor in self?.pause() }; return .success }
        c.togglePlayPauseCommand.addTarget { [weak self] _ in Task { @MainActor in self?.toggle() }; return .success }
        c.nextTrackCommand.addTarget { [weak self] _ in Task { @MainActor in self?.step(1) }; return .success }
        c.previousTrackCommand.addTarget { [weak self] _ in Task { @MainActor in self?.step(-1) }; return .success }
    }

    // 从某个区块开始朗读这篇
    private var startToken = 0
    private var refreshToken = 0
    private var lastReport: Task<Void, Never>?
    private var wantB = 0                     // 这次要从哪个区块读起：没能开始的，再试时还从这里
    private var poke: (() -> Void)?           // 等合成时：事件流说有一段好了，马上去看
    func nudge() { poke?() }
    private var seekTo: Double?               // 从一段的中间某一句开始：音频备好后先跳到这一秒
    private static func squeeze(_ s: String) -> String { String(s.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }) }
    func start(doc: String, title: String, fromB: Int, sentence: String? = nil) async {
        let needsLoad = docId != doc || segs.isEmpty
        if needsLoad { stop() }
        message = nil; wantB = fromB
        startToken += 1
        let token = startToken
        // 连点朗读、或上一篇还没准备好就点了下一篇：只有最新的一次可以往下走
        func stale() -> Bool { token != startToken || docId != doc }
        if needsLoad {
            docId = doc; self.title = title; state = .preparing; message = "准备中…"
            do {
                if let v = try? await API.get(DocVoice.self, "docs/\(doc)") {
                    if stale() { return }
                    if let name = v.voice { voice = name }
                    heard = Set((v.heard ?? []).flatMap { r in r.count == 2 && r[0] <= r[1] ? Array(r[0]...r[1]) : [] })
                }
                // 朗读稿没登记过（没在网页版打开过的文献）或阅读稿变了：先切好登记，再取
                if stale() { return }
                func fetch() async throws -> [Seg] { try await self.fetchAll(doc) }
                do { let got = try await fetch(); if stale() { return }; segs = got }
                catch {
                    if stale() { return }
                    try await Scripter.register(doc)
                    if stale() { return }
                    let got = try await fetch()
                    if stale() { return }
                    segs = got
                }
                message = nil
            } catch {
                if stale() { return }
                let text = error.localizedDescription
                message = "朗读未能开始：\(text)"; state = .paused
                // 文献的声音不在现用一家的声音表里：内核那一句看不出该怎么办，换成说得清的
                if text.hasPrefix("不认得的声音"), voice.hasPrefix("plus:") {
                    if SpeechCatalog.shared.data == nil { await SpeechCatalog.shared.reload(); if stale() { return } }
                    if let p = SpeechCatalog.shared.current { message = "这篇文献的声音不在「\(p.name)」的声音表内，请在「朗读 › 声音」中另选声音"; brief = "这篇文献的声音不在「\(p.name)」的声音表内" }
                }
                return
            }
        }
        guard !segs.isEmpty else { message = "本文献没有可朗读的内容"; state = .paused; return }
        if sentences.isEmpty { Task { let rows = await Scripter.sentences(doc); if stale() { return }; self.sentences = Dictionary(rows.map { ($0.i, (b: $0.b, text: $0.text)) }, uniquingKeysWith: { a, _ in a }) } }
        connect()
        // 指定了从哪一句开始：在这一块的句子里找到它，从它所在的片段、它开始的那一秒读起
        if let want = sentence.map({ Self.squeeze($0) }), want.count >= 2 {
            if sentences.isEmpty {
                let rows = await Scripter.sentences(doc); if stale() { return }
                sentences = Dictionary(rows.map { ($0.i, (b: $0.b, text: $0.text)) }, uniquingKeysWith: { a, _ in a })
            }
            let nextB = segs.compactMap { $0.b }.filter { $0 > fromB }.min() ?? Int.max
            let hit = sentences.filter { $0.value.b >= fromB && $0.value.b < nextB }.sorted { $0.key < $1.key }.first { e in
                let t = Self.squeeze(e.value.text); return !t.isEmpty && (t.contains(want) || want.contains(t) || t.hasPrefix(want.prefix(10)))
            }?.key
            if let hit, let n = segs.firstIndex(where: { s in (s.i?.first).map { $0 <= hit } == true && (s.i?.last).map { hit <= $0 } == true }), let first = segs[n].i?.first {
                let k = hit - first
                seekTo = k > 0 && (segs[n].offsets ?? []).indices.contains(k - 1) ? segs[n].offsets![k - 1] : nil
                play(n, keepSeek: true); return
            }
        }
        // 从这一块的第一个片段开始：一段话可能切成几个片段，中英都读时英文片段排在中文前面
        play(segs.firstIndex { ($0.b ?? 0) >= fromB } ?? max(0, segs.count - 1))
    }

    private func fetchAll(_ doc: String) async throws -> [Seg] {
        var all: [Seg] = [], total = 1
        while all.count < total {
            let page = try await API.get(SegPage.self, "docs/\(doc)/segments", ["from": String(all.count), "n": "200"])
            total = page.total
            if page.stale == true { throw APIError.http(409, "{\"error\":\"朗读稿要更新\"}") }
            if page.segments.isEmpty { break }
            all += page.segments
        }
        return all
    }

    func play(_ n: Int, keepSeek: Bool = false) {
        guard segs.indices.contains(n), let doc = docId else { return }
        if !keepSeek { seekTo = nil }
        seq += 1
        let mine = seq
        cancelWait()
        av.pause()
        av.replaceCurrentItem(with: nil)
        cur = n; message = nil
        connect()            // 被别的窗口取代过：接回来，服务器才会替这里合成
        report(playing: true)
        if let u = segs[n].url, segs[n].usable == true { begin(u) ; return }
        state = .preparing; sentence = nil
        // 这一段还没合成：服务器收到播放位置后会先做它；每 1.2 秒看一次
        waiting = Task {
            var rounds = 0, fails = 0
            while !Task.isCancelled {
                // 第一次 0.3 秒就去看（合成常常很快）；之后每 1.2 秒一次，事件流说有一段好了就提前
                let delay = rounds == 0 ? 300 : 1200
                let nap = Task { try? await Task.sleep(for: .milliseconds(delay)) }
                poke = { nap.cancel() }
                await nap.value
                if Task.isCancelled || mine != seq { return }
                poke = nil
                rounds += 1
                // 等了十几秒还没有合成出来（密钥未设置或失效、额度用完、断网时会一直等）：照实说，不让播放条只转圈
                if rounds == 12, mine == seq { let t = await SpeechCatalog.shared.waitText(); if Task.isCancelled || mine != seq { return }; message = t.text; brief = t.brief }
                // 事件流刚连上时的那一次播放位置服务器可能没理：隔几轮再说一次
                if rounds % 4 == 0 { report(playing: true) }
                // 朗读稿中途变了（改了朗读规则、重新生成了阅读稿）：重新登记，从这一块接着读
                if EvLog.on { EvLog.count("POLL-segments") }
                guard let page = try? await API.get(SegPage.self, "docs/\(doc)/segments", ["from": String(n), "n": "4"]), page.stale != true else {
                    fails += 1
                    if fails >= 3, mine == seq {
                        let b = segs.indices.contains(n) ? segs[n].b ?? 0 : 0
                        Task {
                            guard mine == seq, docId == doc else { return }
                            await self.restart(fromB: b)
                        }
                        return
                    }
                    continue
                }
                fails = 0
                if mine != seq || docId != doc { return }
                for s in page.segments where segs.indices.contains(s.n) && segs[s.n].url != s.url || segs.indices.contains(s.n) && segs[s.n].usable != s.usable { segs[s.n] = s }
                if let u = segs[n].url, segs[n].usable == true, mine == seq { if rounds >= 12 { message = nil }; begin(u); return }
            }
        }
    }

    private func begin(_ path: String) {
        guard let u = API.resource(path) else { message = "无法读取本段的音频文件"; state = .paused; return }
        av.replaceCurrentItem(with: AVPlayerItem(url: u))
        if let t = seekTo { seekTo = nil; av.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) }
        tick()
        av.playImmediately(atRate: Float(rate))
        state = .playing
        nowPlaying()
    }

    // 正在读第几句：这一段的第一句，加上已经过了几个句子的起点
    private func tick() {
        guard av.currentItem != nil, segs.indices.contains(cur), let first = segs[cur].i?.first else { if sentence != nil { sentence = nil }; return }
        let t = av.currentTime().seconds
        let passed = (segs[cur].offsets ?? []).filter { $0 <= (t.isFinite ? t : 0) + 0.05 }.count
        let s = sentences[first + passed]
        if s?.text != sentence?.text { if let old = sentence { before = old }; sentence = s }
    }

    private func finished() {
        guard state == .playing else { return }
        // 这一段播完了：它盖住的区块记为听过，告诉服务器（服务器自己会攒着写）
        if let r = range, let doc = docId {
            heard.formUnion(r)
            Task { _ = try? await API.post(Ack.self, "docs/\(doc)/heard", body: ["ranges": [[r.lowerBound, r.upperBound - 1]]]) }
        }
        if cur + 1 < segs.count { play(cur + 1) } else { state = .paused; message = "朗读结束"; report(playing: false) }
    }

    func restart(fromB: Int) async {
        guard let doc = docId else { return }
        let t = title
        stop()
        await start(doc: doc, title: t, fromB: fromB)
    }

    private func cancelWait() {
        waiting?.cancel()
        waiting = nil
        poke?()
        poke = nil
    }

    func toggle() { state == .playing || state == .preparing ? pause() : resume() }
    func pause() {
        guard on else { return }
        startToken += 1; seq += 1
        cancelWait()
        av.pause(); state = .paused; report(playing: false); nowPlaying()
    }
    func resume() {
        guard on else { return }
        // 上次没开始成（朗读稿没登记上）：按播放就是再试一次
        guard segs.indices.contains(cur) else {
            if let d = docId {
                let token = startToken
                Task {
                    guard token == startToken, d == docId else { return }
                    await start(doc: d, title: title, fromB: wantB)
                }
            }
            return
        }
        message = nil
        connect()
        if av.currentItem != nil, segs[cur].usable == true, av.currentTime() < (av.currentItem?.duration ?? .zero) {
            av.playImmediately(atRate: Float(rate)); state = .playing; report(playing: true); nowPlaying()
        } else { play(cur) }
    }
    func step(_ d: Int) { if on { play(max(0, min(segs.count - 1, cur + d))) } }

    func stop() {
        startToken += 1; refreshToken += 1; seq += 1
        cancelWait()
        av.pause(); av.replaceCurrentItem(with: nil)
        if on { report(playing: false) }
        state = .off; segs = []; docId = nil; message = nil; sentence = nil; sentences = [:]; heard = []
        before = nil; seekTo = nil; cur = 0
        if managesMediaControls { MPNowPlayingInfoCenter.default().nowPlayingInfo = nil }
    }

    // 换声音：改这篇文档的声音（要带版本号），已经合成的那种声音的音频还在
    func setVoice(_ id: String) async {
        guard let doc = docId, id != voice else { return }
        refreshToken += 1
        let token = refreshToken
        do {
            let v = try await API.get(DocVoice.self, "docs/\(doc)")
            guard token == refreshToken, docId == doc else { return }
            var req = URLRequest(url: API.url("docs/\(doc)"))
            req.httpMethod = "PATCH"
            req.setValue("1", forHTTPHeaderField: "X-Reader")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("\"\(v.version ?? 0)\"", forHTTPHeaderField: "If-Match")
            req.httpBody = try JSONSerialization.data(withJSONObject: ["voice": id])
            let (d, r) = try await API.fetch(req)
            guard token == refreshToken, docId == doc else { return }
            let status = (r as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                // 声音选单可能过期了（刚在别处换过语音服务商）：重读目录
                message = "声音更换失败：\(APIError.http(status, String(data: d, encoding: .utf8) ?? "").localizedDescription)"
                await SpeechCatalog.shared.reload(); return
            }
            guard docId == doc else { return }
            voice = id
            message = nil
            try await refetch(doc, token: token)
        } catch {
            guard token == refreshToken, docId == doc else { return }
            message = "声音更换失败：\(error.localizedDescription)"
        }
    }
    // 声音或语音服务商换了：重取片段，原来在播的从当前这一段接着播
    private func refetch(_ doc: String, token: Int) async throws {
        let fresh = try await fetchAll(doc)
        guard docId == doc, token == refreshToken else { return }
        let playing = state == .playing || state == .preparing
        let oldBlock = segs.indices.contains(cur) ? segs[cur].b ?? wantB : wantB
        let regrouped = fresh.count != segs.count
        seq += 1
        cancelWait()
        av.pause()
        av.replaceCurrentItem(with: nil)
        seekTo = nil
        sentence = nil
        before = nil
        segs = fresh
        guard !fresh.isEmpty else {
            cur = 0; wantB = oldBlock; state = .paused; message = "本文献没有可朗读的内容"
            return
        }
        if regrouped || !fresh.indices.contains(cur) {
            cur = fresh.firstIndex { ($0.b ?? 0) >= oldBlock } ?? fresh.count - 1
            sentences = [:]
            Task {
                let rows = await Scripter.sentences(doc)
                guard docId == doc, token == refreshToken else { return }
                sentences = Dictionary(rows.map { ($0.i, (b: $0.b, text: $0.text)) }, uniquingKeysWith: { a, _ in a })
            }
        }
        if playing { play(cur) }
    }
    // 切换语音服务商或整理之后（SpeechCatalog.tidy）：文献的声音可能被内核改了，手上的片段指着旧一家的音频
    func resync() async {
        guard on, let doc = docId else { return }
        refreshToken += 1
        let token = refreshToken
        let v = try? await API.get(DocVoice.self, "docs/\(doc)")
        guard docId == doc, token == refreshToken else { return }
        if let name = v?.voice { voice = name }
        guard !segs.isEmpty else { if state == .paused { message = nil }; return }       // 上次没能开始：提示作废，按播放再试
        do { try await refetch(doc, token: token) }
        catch {
            guard docId == doc, token == refreshToken else { return }
            // 取不到：手上的都不算数，播放时重取（取不到会重新登记，从这一块接着读）
            segs = segs.map { Seg(n: $0.n, text: $0.text, b: $0.b, url: nil, usable: false, seconds: nil, i: $0.i, offsets: nil) }
            let playing = state == .playing || state == .preparing
            av.pause(); av.replaceCurrentItem(with: nil)
            if playing { play(cur) }
        }
    }

    // 告诉服务器读到哪里（它据此决定先合成哪几段）
    private func report(playing: Bool) {
        guard let doc = docId, segs.indices.contains(cur) else { return }
        let body: [String: Any] = ["b": segs[cur].b ?? 0, "n": cur, "playing": playing, "client": client]
        // 暂停、停止朗读：位置记下之后马上写出，换到手机上能接着听
        // 快进、暂停和换篇的写入必须按发起次序完成，慢返回的旧位置不能覆盖新位置。
        let previous = lastReport
        lastReport = Task {
            await previous?.value
            _ = try? await API.post(Ack.self, "docs/\(doc)/playhead", body: body)
            if !playing { SyncCenter.shared.flush() }
        }
    }
    struct Ack: Decodable { let ok: Bool? }

    // 事件流由 Engine 连着；被别的窗口取代过，按播放时再接回来
    private func connect() {
        Engine.shared.onSuperseded = { [weak self] in self?.superseded() }
        Engine.shared.connect()
    }
    private func superseded() {
        startToken += 1; seq += 1; cancelWait(); av.pause()
        if on { state = .paused; message = "已在另一窗口朗读" }
    }

    private func nowPlaying() {
        guard managesMediaControls else { return }
        var info: [String: Any] = [MPMediaItemPropertyTitle: title, MPMediaItemPropertyArtist: status]
        info[MPNowPlayingInfoPropertyPlaybackRate] = state == .playing ? rate : 0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = state == .playing ? .playing : .paused
    }
}

// 播放条：浮在正文底部。和朗读有关的东西都在这里：上一段、暂停／继续、下一段、读到第几段、语速、朗读选项（声音、朗读语言、跳过实证）、结束
struct PlayBar: View {
    @ObservedObject private var catalog = SpeechCatalog.shared
    @ObservedObject var menus = ReaderHub.shared.menus
    @EnvironmentObject var player: Player
    var idle = false            // 朗读模式刚打开、还没开始读：只有播放键能用，按下从第一段开始
    var begin: () -> Void = {}
    var bilingual = false
    var lang: Binding<String> = .constant("all")
    var skip: Binding<Bool> = .constant(false)
    var busy = false
    var canSkip = true          // 这篇有没有标出实证章节（没有就没东西可跳）
    @State private var showRate = false
    static let rates: [Double] = [0.8, 1.0, 1.2, 1.5, 1.8, 2.0]
    static let langs: [(id: String, name: String)] = [("all", "中英文均朗读"), ("zh", "仅中文"), ("en", "仅英文")]

    // 状态后面带上不是默认的设定，免得读的和以为的不一样
    var status: String {
        if idle { return "从第一段开始" }
        var parts = [player.status]
        if player.message == nil {
            if bilingual, lang.wrappedValue != "all", let n = Self.langs.first(where: { $0.id == lang.wrappedValue })?.name { parts.append(n) }
            if skip.wrappedValue { parts.append("跳过实证部分") }
            if busy { parts.append("更新中") }
        }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 14) {
            Button { player.step(-1) } label: { Image(systemName: "backward.end.fill") }.help("上一段（⌃⌘←）").disabled(idle)
            Button { if idle { begin() } else { player.toggle() } } label: {
                Image(systemName: !idle && (player.state == .playing || player.state == .preparing) ? "pause.fill" : "play.fill").font(.system(size: 17)).frame(width: 22)
            }
            .accessibilityLabel(idle ? "从第一段开始朗读" : player.state == .paused ? "继续朗读" : "暂停朗读")
            .help(idle ? "从第一段开始朗读（⇧⌘P）" : player.state == .paused ? "继续（⇧⌘P）" : "暂停（⇧⌘P）")
            Button { player.step(1) } label: { Image(systemName: "forward.end.fill") }.help("下一段（⌃⌘→）").disabled(idle)
            // 状态文字只占一行：栏窄时先省掉后面的设定，再省成「11/134」，不折成几行挤出播放条。
            // 提示是一句完整的话，可以折行，但最多两行：两行放不下时改写短说法，整句在悬停说明里
            Group {
                if idle { Text(status).fixedSize(horizontal: false, vertical: true) }
                else if player.message != nil {
                    ViewThatFits(in: .vertical) {
                        Text(status).fixedSize(horizontal: false, vertical: true)
                        Text(player.brief ?? status).lineLimit(2)
                    }
                    .frame(height: 32).help(status)
                }
                else {
                    ViewThatFits(in: .horizontal) {
                        Text(status).lineLimit(1).fixedSize()
                        Text(player.status).lineLimit(1).fixedSize()
                        Text("\(player.cur + 1)/\(player.segs.count)").lineLimit(1)
                    }
                }
            }
            .font(.system(size: 12)).monospacedDigit().foregroundStyle(.secondary)
            if !idle, player.state == .preparing { ProgressView().controlSize(.small) }
            Spacer(minLength: 12)
            // 语速：和外观面板同一个样子——第一行是现在的数值，第二行左右两个键（慢、快）；点了不收起，可以边听边调
            Button { showRate.toggle() } label: { Text(Self.label(player.rate)).monospacedDigit() }
                .buttonStyle(.borderless).fixedSize().help("语速")
                .popover(isPresented: $showRate, arrowEdge: .top) {
                    let i = Self.rates.firstIndex(of: player.rate) ?? (Self.rates.firstIndex { $0 >= player.rate } ?? 1)
                    VStack(spacing: 8) {
                        HStack {
                            Text("语速").foregroundStyle(.secondary)
                            Spacer()
                            Text(Self.label(player.rate)).monospacedDigit().fontWeight(.medium)
                        }
                        HStack(spacing: 8) {
                            Button { player.rate = Self.rates[max(0, i - 1)] } label: { Text("慢").frame(maxWidth: .infinity) }.disabled(i <= 0)
                            Button { player.rate = Self.rates[min(Self.rates.count - 1, i + 1)] } label: { Text("快").frame(maxWidth: .infinity) }.disabled(i >= Self.rates.count - 1)
                        }
                        .controlSize(.large)
                    }
                    .font(.system(size: 13)).padding(14).frame(width: 200)
                }
            Menu {
                Picker("声音", selection: Binding(get: { player.voice }, set: { v in Task { await player.setVoice(v) } })) {
                    ForEach(catalog.choices(player.voice)) { Text($0.name).tag($0.id) }
                }.pickerStyle(.inline).disabled(catalog.choices(player.voice).isEmpty)
                if bilingual {
                    Picker("朗读语言", selection: lang) { ForEach(Self.langs, id: \.id) { Text($0.name).tag($0.id) } }.pickerStyle(.inline).disabled(busy)
                }
                Section("范围") {
                    Toggle("跳过实证部分", isOn: skip).disabled(busy || !canSkip)
                }
                // 朗读语音：没生成完是「生成」，生成完是「重新生成」（和「朗读」菜单同一项）
                if let t = menus.state?.audio {
                    Section { Button(t) { ReaderHub.shared.act?.makeAudio() }.disabled(menus.state?.audioBusy == true) }
                }
            } label: { Image(systemName: "slider.horizontal.3") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help("朗读选项")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 18).frame(minHeight: 46)
        .frame(maxWidth: 620)
        // 两层进度：浅的是已经合成好的段落占多少，深的是读到第几段
        .overlay(alignment: .bottom) {
            GeometryReader { g in
                let n = max(1, player.segs.count)
                let none = idle || player.segs.isEmpty      // 还没开始、还没取到朗读稿：进度线是空的，不画成读完的样子
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.14))
                    Capsule().fill(Color.accentColor.opacity(0.35)).frame(width: g.size.width * CGFloat(player.segs.filter { $0.usable == true }.count) / CGFloat(n))
                    Capsule().fill(Color.accentColor).frame(width: none ? 0 : g.size.width * CGFloat(min(n, player.cur + 1)) / CGFloat(n))
                }
            }
            .frame(height: 2.5).padding(.horizontal, 26).padding(.bottom, 5)
        }
        .glassEffect(.regular, in: Capsule())
        .padding(.bottom, 18).padding(.horizontal, 24)
    }
    static func label(_ r: Double) -> String { String(format: r == r.rounded() ? "%.0f×" : "%.1f×", r) }
}
