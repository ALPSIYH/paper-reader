import Foundation
import AVFoundation
import MediaPlayer
import Combine
#if os(iOS)
import UIKit
#endif

@MainActor final class SpeechPlayer: ObservableObject {
    @Published private(set) var isPlaying = false
    @Published private(set) var isLoading = false
    @Published private(set) var status = ""
    @Published var error: String?
    @Published private(set) var currentIndex = 0
    @Published private(set) var document: SpeechDocument?
    @Published private(set) var voice = "stella"
    @Published var panelVisible = false
    @Published private(set) var hasStarted = false
    @Published private(set) var hasFinished = false
    @Published private(set) var failureRevision = 0
    @Published private(set) var cacheBytes: Int64 = 0
    @Published private(set) var monthlyCharacters = 0
    @Published private(set) var cachedGroups = Set<Int>()
    @Published private(set) var activePaper: PreparedPaper?
    @Published private(set) var title = ""
    @Published private(set) var paperID = ""
    @Published private(set) var heard = Set<Int>()
    private var heardBlocks = Set<Int>()
    private var readableByBlock: [Int: [Int]] = [:]
    private var heardStorageKey = ""
    private var boundSource = ""
    #if canImport(ReaderSync)
    private var boundDraft: String?
    #endif
    @Published var rulesRevision = 0
    var manuscriptURL: URL?
    @Published var rate: Float {
        didSet {
            let bounded = rate.isFinite ? max(0.5, min(2, rate)) : 1
            if bounded != rate { rate = bounded; return }
            queue.rate = bounded; defaults.set(Double(bounded), forKey: "reader.speechRate")
            updateNowPlaying(); pump()
        }
    }
    let audioStore: SpeechAudioStore
    let queue = SpeechAudioQueue()
    private let defaults: UserDefaults
    private var intent = SpeechIntent()
    private var signature = ""
    private var sessionStart = 0
    private var finished: Bool {
        get { hasFinished }
        set { hasFinished = newValue }
    }
    private var queuedThrough: Int?
    private var assets: [Int: SpeechAudio] = [:]
    private var durations: [Int: Double] = [:]
    private var requests: [String: Task<Void, Never>] = [:]
    private var knownCachedKeys = Set<String>()
    private var networkKeys = Set<String>()
    private var cacheIndexLoaded = false
    private var listenStart = 0
    private var failures: [String: String] = [:]
    private var tick: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private var commandTokens: [(MPRemoteCommand, Any)] = []
    private var sessionToken = UUID()
    private var playbackRevision = UUID()
    private var progressValues: [Double] = [0]
    private var estimatedDurations: [Double] = []
    @Published private(set) var playbackTime = 0.0
    var wantsPlayback: Bool { intent.playing }
    var canResume: Bool { document?.sentences.isEmpty == false && !finished }
    var positionLabel: String {
        if !hasStarted {
            #if canImport(ReaderSync)
            if currentIndex > 0, MobileSyncReadingLog.linked(paperID) { return "从第 \(currentIndex + 1) 句继续" }
            #endif
            return "从第一段开始"
        }
        if finished { return "朗读结束" }
        let position = "第 \(currentIndex + 1) / \(document?.sentences.count ?? 0) 句"
        if let error { return position + " · " + error }
        return position + (isLoading ? " · 准备中" : "")
    }
    var section: String { document?.section(at: currentIndex) ?? "正文" }
    var progress: Double { finished ? 1 : progressForSentence(currentIndex) }
    func progressForSentence(_ index: Int) -> Double {
        progressValues[min(max(0, index), progressValues.count - 1)]
    }
    var timelineDuration: Double {
        guard let document else { return 0 }
        return document.groups.indices.reduce(0) { $0 + estimatedDuration($1) + document.gap(after: $1) }
    }
    var elapsed: Double {
        guard let document, let group = document.group(at: currentIndex) else { return 0 }
        if finished { return timelineDuration }
        let prefix = (0..<group).reduce(0.0) { $0 + estimatedDuration($1) + document.gap(after: $1) }
        let localIndex = document.groups[group].indices.firstIndex(of: currentIndex) ?? 0
        let offset = assets[group].map { DesktopSpeechDSP.seekOffset(sentence: localIndex, offsets: $0.offsets) } ?? 0
        return prefix + (queue.position?.time ?? offset)
    }
    var remaining: Double { max(0, timelineDuration - elapsed) / Double(rate) }
    var currentText: String {
        document?.sentences.indices.contains(currentIndex) == true ? document!.sentences[currentIndex].text : ""
    }
    init(client: DeepSeekClient = DeepSeekClient(), cacheDirectory: URL? = nil, defaults: UserDefaults = .standard,
         synthesize: (@Sendable (String, String) async throws -> Data)? = nil) {
        self.defaults = defaults
        let saved = defaults.object(forKey: "reader.speechRate") as? Double ?? 1
        rate = Float(max(0.5, min(2, saved)))
        let directory = cacheDirectory ?? ReaderPaths.support.appendingPathComponent("Audio", isDirectory: true)
        #if READER_APP
        audioStore = SpeechAudioStore(directory: directory, normalized: synthesize == nil && client.usesCommonCore, taggedSynthesis: { text, voice, tag in
            if let synthesize { return try await synthesize(text, voice) }
            return try await client.speechWAV(text: text, voice: voice, expectedTag: tag)
        })
        #else
        audioStore = SpeechAudioStore(directory: directory, synthesize: synthesize ?? { text, voice in
            try await client.speechWAV(text: text, voice: voice)
        })
        #endif
        queue.rate = rate
        queue.onFinished = { [weak self] group in self?.completed(group) }
        installSystemControls()
        Task { [weak self, audioStore] in
            let keys = (try? await audioStore.cachedKeys()) ?? []
            self?.knownCachedKeys = keys; self?.cacheIndexLoaded = true; self?.pump()
        }
    }
    static func cacheKey(text: String, voice: String) -> String { SpeechAudioStore.key(text: text, voice: voice) }
    func attach(_ model: SpeechDocument, paperID: String, title: String, voice: String,
                paper: PreparedPaper? = nil, at sentence: Int? = nil) {
        guard SpeechSettings.accepts(voice) else { error = "不支持这个音色"; return }
        SpeechSettings(voice: voice, language: model.language).save(paperID, defaults: defaults)
        let source = manuscriptURL?.path ?? ""
        let sameBinding = self.paperID == paperID && boundSource == source
        var imported = false
        #if canImport(ReaderSync)
        if sentence == nil && !(sameBinding && hasStarted && !finished) {
            imported = MobileSyncReadingLog.prepareSpeech(paperID, source: source, defaults: defaults)
        }
        #endif
        if !imported, document == model, sameBinding, self.voice == voice {
            if let paper { activePaper = paper }; return
        }
        let samePaper = sameBinding && !imported, wasPlaying = intent.playing
        let hadStarted = hasStarted
        if !sameBinding || !imported { savePosition() }
        queue.reset(); tick?.cancel(); intent.pause()
        sessionToken = UUID(); queuedThrough = nil; assets = [:]; durations = [:]; cachedGroups = []
        failures = [:]; finished = false; isPlaying = false; isLoading = false; error = nil
        hasStarted = samePaper && hadStarted
        let weights = model.weights, totalWeight = weights.reduce(0, +)
        var cumulative = 0.0
        progressValues = [0] + weights.map { cumulative += $0; return totalWeight > 0 ? cumulative / totalWeight : 0 }
        estimatedDurations = model.groups.map { max(0.1, DesktopSpeechDSP.weight($0.text) / 4.7) }
        document = model; self.paperID = paperID; self.title = title; self.voice = voice; activePaper = paper
        Task { [audioStore] in try? await audioStore.register(model, paperID: paperID) }
        boundSource = source
        #if canImport(ReaderSync)
        boundDraft = MobileSyncText.draft(paperID)
        #endif
        readableByBlock = Dictionary(grouping: model.sentences.indices, by: { model.sentences[$0].block })
        heardStorageKey = "reader.heardBlocks." + ReaderDigest.sha256(paperID + "|" + (manuscriptURL?.path ?? ""))
        heardBlocks = Set(defaults.array(forKey: heardStorageKey) as? [Int] ?? [])
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        signature = ReaderDigest.sha256((try? encoder.encode(model)) ?? Data())
        let saved = defaults.data(forKey: positionKey).flatMap { try? JSONDecoder().decode(SpeechPosition.self, from: $0) }
        heard = saved?.signature == signature ? saved!.heard : []
        heard.formUnion(model.sentences.indices.filter { heardBlocks.contains(model.sentences[$0].block) })
        let restored = saved?.signature == signature ? saved!.sentence
            : model.sentences.firstIndex { $0.block >= (saved?.block ?? 0) } ?? 0
        currentIndex = max(0, min(sentence ?? restored, max(0, model.sentences.count - 1)))
        sessionStart = currentIndex; listenStart = currentIndex; status = ""; savePosition(); updateNowPlaying()
        if samePaper && wasPlaying { resume() }
    }
    /// Showing the controls neither spends tokens nor replaces a saved listening position.
    func enterMode(_ model: SpeechDocument, paper: PreparedPaper, paperID: String,
                   title: String, voice: String) {
        if !self.paperID.isEmpty && self.paperID != paperID { stop() }
        attach(model, paperID: paperID, title: title, voice: voice, paper: paper)
        panelVisible = true
        #if canImport(ReaderSync)
        // attach already resolved the Mac block to a sentence. Entering the idle
        // controls must retain that cursor without starting paid synthesis.
        if MobileSyncReadingLog.linked(paperID) { return }
        #endif
        if !hasStarted { currentIndex = 0; sessionStart = 0; listenStart = 0 }
    }
    func readerClosed() { if panelVisible && !hasStarted { stop() } }
    /// CLI regression entry point. The app supplies the full desktop parser model.
    func play(segments: [String], startAt: Int = 0, voice: String = "stella") {
        let model = SpeechDocument(sentences: segments.enumerated().map { .init(text: $0.element, block: $0.offset, kind: "p") },
            groups: segments.enumerated().map { .init(text: $0.element, indices: [$0.offset]) },
            headings: [], bilingual: false, language: "all")
        attach(model, paperID: "test-" + ReaderDigest.sha256(segments.joined()), title: "测试文献", voice: voice, at: startAt)
        seek(startAt, play: true)
    }
    func resume() {
        guard let document, !document.sentences.isEmpty else { return }
        playbackRevision = UUID()
        panelVisible = true
        hasStarted = true
        if finished { currentIndex = 0; listenStart = 0; finished = false; queue.reset(); queuedThrough = nil }
        intent.play(); error = nil; failures = [:]
        do {
            try activateAudioSession()
            if !queue.entries.isEmpty { try queue.play(); isPlaying = true; isLoading = false }
            else { isLoading = true }
            savePosition(); startTick(); pump(); updateNowPlaying()
        } catch { fail(SpeechFailureText.message(error)) }
    }
    func pause(reason: String = "playback-control") {
        playbackRevision = UUID()
        poll(); intent.pause(); queue.pause(); tick?.cancel()
        isPlaying = false; isLoading = false; status = "已暂停"; savePosition(); updateNowPlaying()
    }
    func toggle() { intent.playing ? pause() : resume() }
    func stop() {
        pause(); queue.stop(); sessionToken = UUID(); document = nil; activePaper = nil
        paperID = ""; title = ""; assets = [:]; durations = [:]; queuedThrough = nil
        finished = false; hasStarted = false; panelVisible = false; status = ""; error = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }
    func setPanelVisible(_ value: Bool) { if !value { pause() }; panelVisible = value }
    struct SettingsChange {
        fileprivate let revision: UUID
        fileprivate let session: UUID
        fileprivate let source: URL?
        fileprivate let shouldResume: Bool
        let index: Int
    }
    func beginSettingsChange() -> SettingsChange {
        let shouldResume = intent.playing
        if document != nil { pause() }
        playbackRevision = UUID()
        return SettingsChange(revision: playbackRevision, session: sessionToken, source: manuscriptURL,
                              shouldResume: shouldResume, index: currentIndex)
    }
    func settingsChangeIsCurrent(_ change: SettingsChange) -> Bool {
        change.revision == playbackRevision && change.session == sessionToken && change.source == manuscriptURL
    }
    /// A settings compiler can finish after another playback command. Check once
    /// before applying its model; our own attach/resume may then advance the token.
    @discardableResult func finishSettingsChange(_ change: SettingsChange, model: SpeechDocument? = nil,
                                                voice selectedVoice: String? = nil, at index: Int? = nil) -> Bool {
        guard settingsChangeIsCurrent(change) else { return false }
        #if canImport(ReaderSync)
        if let model, let current = document {
            let old = SpeechSettings(voice: voice, language: current.language)
            let next = SpeechSettings(voice: selectedVoice ?? voice, language: model.language)
            if next != old, !MobileSyncReadingLog.settings(paperID, from: old, to: next) { return false }
        }
        #endif
        playbackRevision = UUID()
        if let model { attach(model, paperID: paperID, title: title, voice: selectedVoice ?? voice, paper: activePaper, at: index) }
        if change.shouldResume { resume() }
        return true
    }
    #if DEBUG
    func auditDOMHighlight(_ sentence: Int, epochMilliseconds: Double) {
        guard SpeechAuditRecorder.enabled else { return }
        let position = queue.position
        let event = SpeechAuditRecorder.Event(kind: "dom-highlight", sentence: sentence, group: position?.group,
            sourceTime: position?.time, hostEpochMilliseconds: Date().timeIntervalSince1970 * 1000,
            domEpochMilliseconds: epochMilliseconds, rate: Double(rate))
        Task { await SpeechAuditRecorder.shared.record(event) }
    }
    private func auditEvent(_ kind: String, sentence: Int, group: Int?, sourceTime: Double?) {
        guard SpeechAuditRecorder.enabled else { return }
        let event = SpeechAuditRecorder.Event(kind: kind, sentence: sentence, group: group, sourceTime: sourceTime,
            hostEpochMilliseconds: Date().timeIntervalSince1970 * 1000, domEpochMilliseconds: nil, rate: Double(rate))
        Task { await SpeechAuditRecorder.shared.record(event) }
    }
    #endif
    func seek(_ sentence: Int, play: Bool? = nil) {
        guard let document, !document.sentences.isEmpty else { return }
        let index = max(0, min(sentence, document.sentences.count - 1)), shouldPlay = play ?? intent.playing
        #if DEBUG
        auditEvent(index > currentIndex ? "seek-next" : index < currentIndex ? "seek-previous" : "seek-start", sentence: index, group: queue.position?.group, sourceTime: queue.position?.time)
        #endif
        playbackRevision = UUID()
        poll(); currentIndex = index; listenStart = index; finished = false; queuedThrough = nil; queue.reset()
        isPlaying = false; isLoading = false; savePosition()
        if shouldPlay { panelVisible = true; resume() } else { intent.pause(); tick?.cancel(); updateNowPlaying() }
    }
    func seekTime(_ seconds: Double) {
        guard let document else { return }
        var remaining = max(0, seconds)
        for group in document.groups.indices {
            let duration = estimatedDuration(group)
            if remaining < duration || group == document.groups.count - 1 {
                let local = assets[group].map { DesktopSpeechDSP.sentence(at: remaining, offsets: $0.offsets) }
                    ?? Int(Double(document.groups[group].indices.count) * remaining / max(0.1, duration))
                let indices = document.groups[group].indices
                seek(indices[min(indices.count - 1, max(0, local))]); return
            }
            remaining -= duration + document.gap(after: group)
        }
    }
    func previous() { guard hasStarted else { return }; seek(currentIndex - 1, play: true) }
    func next() { guard hasStarted else { return }; seek(currentIndex + 1, play: true) }
    func previousSection() { seek(document?.previousSection(at: currentIndex) ?? 0) }
    func nextSection() { seek(document?.nextSection(at: currentIndex) ?? currentIndex) }
    func seekProgress(_ value: Double) { seek(document?.sentence(at: value) ?? 0) }
    func settings(for paperID: String) -> SpeechSettings { SpeechSettings.load(paperID, defaults: defaults) }
    func changeVoice(_ voice: String) {
        guard let document else { return }
        #if canImport(ReaderSync)
        guard SpeechSettings.accepts(voice), MobileSyncReadingLog.settings(paperID, from: settings(for: paperID),
            to: SpeechSettings(voice: voice, language: document.language)) else { return }
        #endif
        attach(document, paperID: paperID, title: title, voice: voice, paper: activePaper, at: currentIndex)
    }
    func interruptionBegan() {
        playbackRevision = UUID()
        poll(); intent.interrupt(); queue.pause(); tick?.cancel()
        isPlaying = false; isLoading = false; savePosition(); updateNowPlaying()
    }
    func interruptionEnded(allowed: Bool) {
        playbackRevision = UUID()
        if intent.endInterruption(allowed: allowed) { queue.reset(); queuedThrough = nil; resume() }
    }
    private var positionKey: String {
        "reader.speechPosition." + ReaderDigest.sha256(paperID + (boundSource.isEmpty ? "" : "|" + boundSource))
    }
    private func savePosition() {
        guard hasStarted || !panelVisible else { return }
        guard let document, document.sentences.indices.contains(currentIndex) else { return }
        // Desktop heard.sentenceFinished commits a source block after at least
        // 80% of its readable sentences finish. Keep those blocks across scripts.
        var newlyHeard = Set<Int>()
        for (block, indices) in readableByBlock where !heardBlocks.contains(block) {
            if Double(indices.filter { heard.contains($0) }.count) / Double(indices.count) >= 0.8 {
                newlyHeard.insert(block)
            }
        }
        #if canImport(ReaderSync)
        guard MobileSyncReadingLog.heard(paperID, blocks: newlyHeard, boundDraft: boundDraft) else { return }
        #endif
        heardBlocks.formUnion(newlyHeard)
        if !heardStorageKey.isEmpty { defaults.set(Array(heardBlocks).sorted(), forKey: heardStorageKey) }
        let value = SpeechPosition(signature: signature, sentence: currentIndex,
                                   block: document.sentences[currentIndex].block, heard: heard)
        defaults.set(try? JSONEncoder().encode(value), forKey: positionKey)
    }
    private func estimatedDuration(_ group: Int) -> Double {
        durations[group] ?? estimatedDurations[group]
    }
    private func pump() {
        guard intent.playing, cacheIndexLoaded, let document, let current = document.group(at: currentIndex) else { return }
        let target = SpeechPrefetch.range(from: current, durations: document.groups.indices.map { estimatedDuration($0) },
                                         elapsed: queue.position?.time ?? 0, rate: Double(rate))
        let token = sessionToken, selectedVoice = voice
        for n in target {
            let group = document.groups[n], key = Self.cacheKey(text: group.text, voice: voice)
            guard assets[n] == nil, requests[key] == nil, failures[key] == nil else { continue }
            let cached = knownCachedKeys.contains(key)
            guard cached || networkKeys.count < SpeechPrefetch.concurrency else { continue }
            if !cached { networkKeys.insert(key) }
            let sentences = group.indices.map { document.sentences[$0].text }
            requests[key] = Task { [weak self, audioStore] in
                let result: Result<SpeechAudio, Error>
                do {
                    result = .success(try await (cached
                        ? audioStore.loadCached(text: group.text, voice: selectedVoice, sentences: sentences)
                        : audioStore.audio(text: group.text, voice: selectedVoice, sentences: sentences)))
                }
                catch { result = .failure(error) }
                guard let self else { return }
                self.requests[key] = nil; self.networkKeys.remove(key)
                if case .success = result { self.knownCachedKeys.insert(key) }
                if cached, case .failure = result { self.knownCachedKeys.remove(key) }
                if token == self.sessionToken {
                    switch result {
                    case .success(let audio): self.assets[n] = audio; self.durations[n] = audio.duration; self.cachedGroups.insert(n)
                    case .failure(let error): if !cached { self.failures[key] = SpeechFailureText.message(error) }
                    }
                }
                await self.refreshCacheStats()
                self.pump()
            }
        }
        if assets[current] == nil, let reason = failures[Self.cacheKey(text: document.groups[current].text, voice: voice)] {
            fail(reason); return
        }
        var n = queuedThrough.map { $0 + 1 } ?? current
        while target.contains(n), let asset = assets[n] {
            let sentence = document.groups[n].indices.firstIndex(of: currentIndex) ?? 0
            let offset = queuedThrough == nil ? DesktopSpeechDSP.seekOffset(sentence: sentence, offsets: asset.offsets) : 0
            queue.enqueue(asset, group: n, offset: offset, gap: document.gap(after: n))
            #if DEBUG
            auditEvent("queued-start", sentence: queuedThrough == nil ? currentIndex : document.groups[n].indices.first ?? 0, group: n, sourceTime: offset)
            #endif
            queuedThrough = n; n += 1
        }
        if !queue.entries.isEmpty {
            do {
                try queue.play()
                if !isPlaying { isPlaying = true }; if isLoading { isLoading = false }
                if status != "朗读中" { status = "朗读中" }
            }
            catch { fail(SpeechFailureText.message(error)) }
        } else {
            if !isLoading { isLoading = true }; if isPlaying { isPlaying = false }
            if status != "正在准备语音…" { status = "正在准备语音…" }
        }
    }
    private func completed(_ group: Int) {
        guard let document else { return }
        if document.groups.indices.contains(group) {
            let key = Self.cacheKey(text: document.groups[group].text, voice: voice)
            Task { [audioStore] in try? await audioStore.recordPlayed(key) }
        }
        playbackRevision = UUID()
        heard.formUnion(document.groups[group].indices.filter { $0 >= listenStart })
        if group == document.groups.count - 1 {
            currentIndex = max(0, document.sentences.count - 1); finished = true; intent.pause()
            isPlaying = false; isLoading = false; status = "朗读结束"; tick?.cancel(); savePosition(); updateNowPlaying(); return
        }
        currentIndex = max(currentIndex, document.groups[group + 1].indices.first ?? currentIndex)
        if queue.entries.isEmpty { queue.reset(); queuedThrough = nil }
        assets = assets.filter { $0.key >= group + 1 }
        savePosition(); pump()
    }
    private func startTick() {
        guard tick == nil || tick!.isCancelled else { return }
        tick = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard !Task.isCancelled, let self, self.intent.playing else { return }
                self.poll(); self.pump()
            }
        }
    }
    private func poll() {
        guard let document, let position = queue.position, let audio = assets[position.group] else { return }
        let indices = document.groups[position.group].indices
        let local = min(indices.count - 1, DesktopSpeechDSP.sentence(at: position.time, offsets: audio.offsets))
        guard local >= 0 else { return }
        let next = indices[local]
        if next > currentIndex { heard.formUnion(currentIndex..<next) }
        if next != currentIndex { currentIndex = next; savePosition() }
        if abs(playbackTime - elapsed) >= 0.25 { playbackTime = elapsed }
        updateNowPlaying()
    }
    private func fail(_ text: String) {
        pause(); error = text; status = text; failureRevision += 1
        #if os(iOS)
        if UIAccessibility.isVoiceOverRunning { UIAccessibility.post(notification: .announcement, argument: text) }
        #endif
    }
    func refreshCacheStats() async {
        do { cacheBytes = try await audioStore.usageBytes(); monthlyCharacters = await audioStore.monthlyCharacters() }
        catch { self.error = error.localizedDescription }
    }
    func clearAudioCache() async throws {
        guard !intent.playing else { throw ReaderError.message("请先暂停朗读，再清理音频") }
        guard requests.isEmpty else { throw ReaderError.message("正在完成已发出的语音请求，请稍后清理") }
        try await audioStore.clear(); knownCachedKeys = []; queue.reset(); queuedThrough = nil; assets = [:]; durations = [:]; cachedGroups = []
        await refreshCacheStats()
    }
    private var protectedAudioKeys: Set<String> {
        Set((document?.groups ?? []).map { Self.cacheKey(text: $0.text, voice: voice) }).union(requests.keys)
    }
    func unusedAudioStats() async throws -> (count: Int, bytes: Int64) {
        try await audioStore.unusedStats(keeping: protectedAudioKeys)
    }
    func archiveUnusedAudio() async throws -> (count: Int, bytes: Int64) {
        let root = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let result = try await audioStore.archiveUnused(to: root, keeping: protectedAudioKeys)
        knownCachedKeys = try await audioStore.cachedKeys()
        await refreshCacheStats()
        return result
    }
    private func activateAudioSession() throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .spokenAudio); try session.setActive(true)
        #endif
    }
    private func updateNowPlaying() {
        guard document != nil, hasStarted else { return }
        let total = timelineDuration
        var info: [String: Any] = [MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: section, MPMediaItemPropertyPlaybackDuration: total,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? rate : 0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: rate]
        #if os(iOS)
        if let artwork = Self.appArtwork { info[MPMediaItemPropertyArtwork] = artwork }
        #endif
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
    #if os(iOS)
    private let callState = ReaderCallState()
    private static let appArtwork: MPMediaItemArtwork? = {
        let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any]
        let primary = icons?["CFBundlePrimaryIcon"] as? [String: Any]
        let names = primary?["CFBundleIconFiles"] as? [String] ?? []
        guard let image = names.reversed().compactMap({ UIImage(named: $0) }).first else { return nil }
        return MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }()
    #endif
    private func installSystemControls() {
        let center = MPRemoteCommandCenter.shared()
        func add(_ command: MPRemoteCommand, _ action: @escaping @MainActor () -> Void) {
            command.isEnabled = true
            let token = command.addTarget { _ in Task { @MainActor in action() }; return .success }
            commandTokens.append((command, token))
        }
        add(center.playCommand) { [weak self] in self?.resume() }
        add(center.pauseCommand) { [weak self] in self?.pause() }
        add(center.togglePlayPauseCommand) { [weak self] in self?.toggle() }
        add(center.previousTrackCommand) { [weak self] in self?.previous() }
        add(center.nextTrackCommand) { [weak self] in self?.next() }
        center.changePlaybackPositionCommand.isEnabled = false
        #if os(iOS)
        observers.append(NotificationCenter.default.addObserver(forName: AVAudioSession.didBecomeInactiveNotification,
            object: nil, queue: .main) { [weak self] note in
                guard let context = note.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext,
                      context.source == .system else { return }
                Task { @MainActor in self?.callState.begin(); self?.interruptionBegan() }
            })
        observers.append(NotificationCenter.default.addObserver(forName: AVAudioSession.resumptionRecommendationNotification,
            object: nil, queue: .main) { [weak self] note in
                let context = note.userInfo?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext
                let recommended = context?.recommendation == .shouldResume
                Task { @MainActor in
                    guard let self else { return }
                    let wasCall = self.callState.end()
                    self.interruptionEnded(allowed: recommended && wasCall)
                }
            })
        observers.append(NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification,
            object: nil, queue: .main) { [weak self] note in
                if note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                    Task { @MainActor in self?.pause(reason: "audio-route-disconnected") }
                }
            })
        #endif
    }
    deinit {
        tick?.cancel()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        for (command, token) in commandTokens { command.removeTarget(token) }
    }
}
