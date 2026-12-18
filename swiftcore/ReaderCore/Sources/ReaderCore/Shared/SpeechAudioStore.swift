import Foundation
import AVFoundation

struct SpeechAudio: Sendable {
    let key: String
    let samples: [Float]
    let offsets: [Double]
    var duration: Double { Double(samples.count) / DesktopSpeechDSP.sampleRate }
}

/// All decoding, DSP, AAC encoding, disk access and usage accounting share one actor.
/// A request owned by this store is deliberately never cancelled by a UI pause/seek.
actor SpeechAudioStore {
    struct Metadata: Codable {
        var frames: Int
        var offsets: [Double]
        var sentences: [String]
    }
    struct Usage: Codable { var months: [String: Int] = [:] }
    struct ScriptIndex: Codable {
        var scripts: [String: Set<String>] = [:]
        var managed = Set<String>()
        var lastPlayed: [String: Date] = [:]
    }
    let directory: URL
    private var prepared = false
    private var pending: [String: Task<SpeechAudio, Error>] = [:]
    private let synthesize: @Sendable (String, String) async throws -> Data

    init(directory: URL, synthesize: @escaping @Sendable (String, String) async throws -> Data) {
        self.directory = directory; self.synthesize = synthesize
    }
    static func key(text: String, voice: String) -> String {
        // Encoding/postprocessing have their own version. Rate and document id do
        // not affect synthesis identity, matching the desktop recipe principle.
        ReaderDigest.sha256("deepseek-tts|\(voice)|trim60ms-max1s-N-20|aac-lc-48k-v1|\(text)")
    }
    private func prepare() throws {
        guard !prepared else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Old iOS WAVs were untrimmed, unnormalised and lacked sentence timings.
        // Deliberately clear rather than mislabel those as the new recipe.
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where file.pathExtension == "wav" || file.lastPathComponent.hasSuffix(".partial.m4a") {
            try FileManager.default.removeItem(at: file)
        }
        prepared = true
    }
    func audio(text: String, voice: String, sentences: [String]) async throws -> SpeechAudio {
        try prepare()
        let key = Self.key(text: text, voice: voice)
        if let task = pending[key] { return try await task.value }
        if let asset = try? cached(key, sentences: sentences) { return asset }
        let synthesize = self.synthesize
        let task = Task {
            let wav = try await synthesize(text, voice)
            // A successful synthesis is counted even if later disk encoding fails.
            try self.recordCharacters(text.unicodeScalars.count)
            return try self.store(wav: wav, key: key, sentences: sentences)
        }
        pending[key] = task
        do {
            let result = try await task.value
            pending[key] = nil
            return result
        } catch { pending[key] = nil; throw error }
    }
    func cachedKeys() throws -> Set<String> {
        try prepare()
        return Set(try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "m4a" && FileManager.default.fileExists(atPath: $0.deletingPathExtension().appendingPathExtension("json").path) }
            .map { $0.deletingPathExtension().lastPathComponent })
    }
    func loadCached(text: String, voice: String, sentences: [String]) throws -> SpeechAudio {
        try cached(Self.key(text: text, voice: voice), sentences: sentences)
    }
    private func cached(_ key: String, sentences: [String]) throws -> SpeechAudio {
        let url = directory.appendingPathComponent(key + ".m4a")
        let metadataURL = directory.appendingPathComponent(key + ".json")
        let metadata = try JSONDecoder().decode(Metadata.self, from: Data(contentsOf: metadataURL))
        let samples = try Self.decode(url)
        guard samples.count == metadata.frames else { throw ReaderError.message("音频缓存长度不一致") }
        let offsets = sentences == metadata.sentences ? metadata.offsets : DesktopSpeechDSP.offsets(samples, sentences: sentences)
        return SpeechAudio(key: key, samples: samples, offsets: offsets)
    }
    private func store(wav: Data, key: String, sentences: [String]) throws -> SpeechAudio {
        let source = directory.appendingPathComponent(key + ".source")
        defer { try? FileManager.default.removeItem(at: source) }
        try wav.write(to: source, options: .atomic)
        let samples = DesktopSpeechDSP.process(try Self.decode(source))
        guard !samples.isEmpty else { throw ReaderError.message("音频没有有效时长") }
        let offsets = DesktopSpeechDSP.offsets(samples, sentences: sentences)
        let temporary = directory.appendingPathComponent(key + ".partial.m4a")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Self.encodeAAC(samples, to: temporary)
        let decoded = try Self.decode(temporary)
        // AVAudioFile must honour AAC priming/remainder metadata. Never silently
        // use offsets from another timeline if a platform decoder does not.
        guard decoded.count == samples.count else { throw ReaderError.message("AAC 时间轴未保持原始采样长度") }
        let destination = directory.appendingPathComponent(key + ".m4a")
        if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
        try FileManager.default.moveItem(at: temporary, to: destination)
        let metadata = Metadata(frames: samples.count, offsets: offsets, sentences: sentences)
        try JSONEncoder().encode(metadata).write(to: directory.appendingPathComponent(key + ".json"), options: .atomic)
        return SpeechAudio(key: key, samples: decoded, offsets: offsets)
    }
    static func decode(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard file.processingFormat.channelCount == 1, file.processingFormat.sampleRate == 24_000,
              file.length > 0, file.length <= 24_000 * 1800,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw ReaderError.message("语音缓存格式无效")
        }
        try file.read(into: buffer)
        return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    }
    static func encodeAAC(_ samples: [Float], to url: URL) throws {
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 24_000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 48_000]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = buffer.frameCapacity
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        try file.write(from: buffer)
    }
    func coverage(_ document: SpeechDocument, voice: String, from sentence: Int = 0) throws -> (ready: Int, total: Int, chars: Int) {
        try prepare()
        var ready = 0, chars = 0
        let groups = document.groups.filter { ($0.indices.last ?? 0) >= sentence }
        for group in groups {
            let key = Self.key(text: group.text, voice: voice)
            if FileManager.default.fileExists(atPath: directory.appendingPathComponent(key + ".m4a").path),
               FileManager.default.fileExists(atPath: directory.appendingPathComponent(key + ".json").path) { ready += 1 }
            else { chars += group.text.unicodeScalars.count }
        }
        return (ready, groups.count, chars)
    }
    private var scriptIndexURL: URL { directory.appendingPathComponent("scripts.index") }
    private func scriptIndex() throws -> ScriptIndex {
        guard FileManager.default.fileExists(atPath: scriptIndexURL.path) else { return ScriptIndex() }
        return try JSONDecoder().decode(ScriptIndex.self, from: Data(contentsOf: scriptIndexURL))
    }
    func register(_ document: SpeechDocument, paperID: String) throws {
        try prepare()
        var index = try scriptIndex()
        // As on desktop, all registered scripts and both current voices count as references.
        let keys = Set(document.groups.flatMap { group in ["stella", "tide"].map { Self.key(text: group.text, voice: $0) } })
        index.scripts[paperID] = keys; index.managed.formUnion(keys)
        try JSONEncoder().encode(index).write(to: scriptIndexURL, options: .atomic)
    }
    func recordPlayed(_ key: String, at date: Date = Date()) throws {
        try prepare()
        var index = try scriptIndex(); index.lastPlayed[key] = date
        try JSONEncoder().encode(index).write(to: scriptIndexURL, options: .atomic)
    }
    private func unusedFiles(keeping: Set<String>, now: Date) throws -> [URL] {
        try prepare()
        let index = try scriptIndex()
        let referenced = index.scripts.values.reduce(into: keeping) { $0.formUnion($1) }
        let recent = now.addingTimeInterval(-7 * 24 * 60 * 60)
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).filter {
            let key = $0.deletingPathExtension().lastPathComponent
            return $0.pathExtension == "m4a" && index.managed.contains(key) && !referenced.contains(key)
                && (index.lastPlayed[key] ?? .distantPast) < recent && pending[key] == nil
        }
    }
    func unusedStats(keeping: Set<String> = [], now: Date = Date()) throws -> (count: Int, bytes: Int64) {
        let files = try unusedFiles(keeping: keeping, now: now)
        return (files.count, try files.reduce(0) { $0 + Int64(try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) })
    }
    func archiveUnused(to root: URL, keeping: Set<String> = [], now: Date = Date()) throws -> (count: Int, bytes: Int64) {
        let files = try unusedFiles(keeping: keeping, now: now)
        guard !files.isEmpty else { return (0, 0) }
        let stamp = ISO8601DateFormatter().string(from: now).replacingOccurrences(of: ":", with: "-")
        let destination = root.appendingPathComponent("文献阅读器_封存音频_" + stamp + "_" + UUID().uuidString.prefix(6))
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("这里是未被已登记朗读稿引用、且最近七天未播放的音频。原文件已移入此处，没有删除。旧版尚未登记的缓存保守保留。\n".utf8)
            .write(to: destination.appendingPathComponent("说明.txt"), options: .atomic)
        var rows = ["文件名,字节,原因"]
        var bytes: Int64 = 0
        for file in files {
            let size = Int64(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            let metadata = file.deletingPathExtension().appendingPathExtension("json")
            // Copy metadata first; moving the complete audio itself is atomic on this volume.
            if FileManager.default.fileExists(atPath: metadata.path) {
                try FileManager.default.copyItem(at: metadata, to: destination.appendingPathComponent(metadata.lastPathComponent))
            }
            try FileManager.default.moveItem(at: file, to: destination.appendingPathComponent(file.lastPathComponent))
            if FileManager.default.fileExists(atPath: metadata.path) { try FileManager.default.removeItem(at: metadata) }
            rows.append("\(file.lastPathComponent),\(size),文字不在任何已登记文献的朗读内容里")
            bytes += size
            try Data((rows.joined(separator: "\n") + "\n").utf8)
                .write(to: destination.appendingPathComponent("清单.csv"), options: .atomic)
        }
        return (files.count, bytes)
    }
    func usageBytes() throws -> Int64 {
        try prepare()
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
            .filter { ["m4a", "json"].contains($0.pathExtension) && $0.lastPathComponent != "usage.json" }
            .reduce(0) { $0 + Int64((try $1.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0) }
    }
    func clear() throws {
        try prepare()
        guard pending.isEmpty else { throw ReaderError.message("正在完成已发出的语音请求，请稍后清理") }
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where file.lastPathComponent != "usage.json" { try FileManager.default.removeItem(at: file) }
    }
    private func month(_ date: Date = Date()) -> String {
        let c = Calendar.current.dateComponents([.year, .month], from: date)
        return String(format: "%04d-%02d", c.year!, c.month!)
    }
    private func usage() -> Usage {
        (try? JSONDecoder().decode(Usage.self, from: Data(contentsOf: directory.appendingPathComponent("usage.json")))) ?? Usage()
    }
    private func recordCharacters(_ count: Int) throws {
        var value = usage(); value.months[month(), default: 0] += count
        try JSONEncoder().encode(value).write(to: directory.appendingPathComponent("usage.json"), options: .atomic)
    }
    func monthlyCharacters() -> Int { usage().months[month(), default: 0] }
}
