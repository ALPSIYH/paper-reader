import Foundation

extension SpeechPlayer {
    static func appPlayer() -> SpeechPlayer {
        #if DEBUG
        if SpeechAuditRecorder.enabled {
            return SpeechPlayer(cacheDirectory: ReaderPaths.support.appendingPathComponent("K16AuditAudio"), synthesize: { text, voice in
                try SpeechAuditRecorder.audio(text: text, voice: voice)
            })
        }
        if ProcessInfo.processInfo.arguments.contains("--speech-error-fixture") {
            // A fresh isolated cache ensures the UI failure path is exercised;
            // this transport has neither credentials nor a network fallback.
            return SpeechPlayer(cacheDirectory: ReaderPaths.support.appendingPathComponent("FailureFixtureAudio/" + UUID().uuidString),
                                synthesize: { _, _ in
                try await Task.sleep(for: .seconds(3))
                throw URLError(.notConnectedToInternet)
            })
        }
        if ProcessInfo.processInfo.arguments.contains("--speech-fixture") {
            // Explicit simulator-only test mode: no key read and no network client.
            return SpeechPlayer(cacheDirectory: ReaderPaths.support.appendingPathComponent("FixtureAudio"), synthesize: { text, _ in
                try await Task.detached {
                    let count = Int(max(2, DesktopSpeechDSP.weight(text) / 4.7) * 24_000)
                    var pcm = Data(capacity: count * 2)
                    for i in 0..<count {
                        let value = i % 48_000 > 43_200 ? 0 : Int16(sin(Double(i) * 2 * .pi * 16 / 24_000) * 1500)
                        var sample = value.littleEndian
                        withUnsafeBytes(of: &sample) { pcm.append(contentsOf: $0) }
                    }
                    return try DeepSeekClient.wavFromPCM(pcm)
                }.value
            })
        }
        #endif
        return SpeechPlayer()
    }
}

/// 整篇生成朗读语音（清单批量、单篇）：按这篇现在的朗读设置分句，逐段合成，写进朗读播放器同一份语音缓存。
/// 已在缓存里的段落直接跳过，不再付费。做完记一个签名（阅读稿、朗读语言、音色、朗读规则），清单据此只算还没生成的篇。
@MainActor enum ReaderAudioPrebuild {
    private static weak var player: SpeechPlayer?
    static func install(_ speech: SpeechPlayer) {
        player = speech
        ReaderJobs.audioBuilder = { paper, fresh, progress in try await run(paper: paper, regenerate: fresh, progress: progress) }
    }
    private static func markerKey(_ paperID: String) -> String { "reader.audioPrebuilt." + ReaderDigest.sha256(paperID) }
    static func signature(paperID: String, markdown: URL, defaults: UserDefaults = .standard) -> String? {
        let settings = SpeechSettings.load(paperID, defaults: defaults)
        guard let rules = try? SharedReading.rules(defaults: defaults), let ruleData = try? JSONEncoder().encode(rules) else { return nil }
        let stamp = (try? markdown.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate?.timeIntervalSince1970) ?? 0
        return ReaderDigest.sha256([markdown.lastPathComponent, String(stamp), settings.language, settings.voice,
                                    String(decoding: ruleData, as: UTF8.self)].joined(separator: "|"))
    }
    /// 整篇语音已按现在的设置生成过
    static func isComplete(_ paper: LibraryPaper, defaults: UserDefaults = .standard) -> Bool {
        guard let markdown = paper.latestMarkdown, let current = signature(paperID: paper.id, markdown: markdown, defaults: defaults) else { return false }
        return defaults.string(forKey: markerKey(paper.id)) == current
    }
    /// regenerate：重新生成，缓存里已有的段落也重新合成（新的替换旧的）
    static func run(paper: PreparedPaper, regenerate: Bool = false, progress: @escaping ReaderDigestService.Progress) async throws -> URL {
        guard let markdown = paper.latestMarkdown else { throw ReaderError.message("这篇还没有阅读稿，先生成阅读稿再生成朗读语音") }
        guard let store = player?.audioStore else { throw ReaderError.message("朗读功能还没有准备好，请重新打开应用") }
        let settings = SpeechSettings.load(paper.id, defaults: .standard)
        let rules = try SharedReading.rules()
        let before = signature(paperID: paper.id, markdown: markdown)
        await progress(0, "整理朗读稿")
        let document = try await SpeechScriptCompiler().model(url: markdown, language: settings.language, rules: rules)
        guard !document.groups.isEmpty else { throw ReaderError.message("这篇的朗读稿是空的（可能全部被朗读规则跳过）") }
        try await store.register(document, paperID: paper.id)
        let total = document.groups.count, voice = settings.voice
        var done = 0
        await progress(0, "合成语音 0/\(total) 段")
        // 整篇生成同时合成 8 段（播放时的预取仍是 3 段）
        try await withThrowingTaskGroup(of: Void.self) { group in
            var next = 0
            func add() {
                guard next < total else { return }
                let item = document.groups[next]; next += 1
                let sentences = item.indices.map { document.sentences[$0].text }
                group.addTask {
                    try Task.checkCancellation()
                    _ = try await store.audio(text: item.text, voice: voice, sentences: sentences, force: regenerate)
                }
            }
            for _ in 0..<min(SpeechPrefetch.prebuildConcurrency, total) { add() }
            while try await group.next() != nil {
                done += 1
                await progress(Double(done) / Double(total), "合成语音 \(done)/\(total) 段")
                try Task.checkCancellation()
                add()
            }
        }
        if let before, before == signature(paperID: paper.id, markdown: markdown) {
            UserDefaults.standard.set(before, forKey: markerKey(paper.id))
        }
        return markdown
    }
}
