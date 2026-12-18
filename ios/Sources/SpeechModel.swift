import Foundation

enum SpeechRateAdjustment {
    static func value(_ current: Float, steps: Int) -> Float {
        let tenths = Int((current * 10).rounded()) + steps
        return Float(min(20, max(5, tenths))) / 10
    }
}

enum SpeechFailureText {
    static func message(_ error: Error) -> String {
        let value = error as NSError
        if value.domain == NSURLErrorDomain,
           [NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost].contains(value.code) {
            return "没有网络"
        }
        return error.localizedDescription
    }
}

/// Desktop doc.voice/doc.lang are document settings; legacy mobile preferences
/// supply defaults only, so changing one paper cannot change another paper.
struct SpeechSettings: Codable, Equatable {
    var voice: String
    var language: String
    static var serviceID: String {
        #if READER_APP
        return MobileIntelligence.voiceServiceID
        #else
        return "deepseek"
        #endif
    }
    static var voiceField: String { "voice." + serviceID }
    static func accepts(_ id: String) -> Bool {
        #if READER_APP
        if let table = MobileIntelligence.voiceTable { return table.voices.contains { $0.id == id } }
        #endif
        return ["stella", "tide"].contains(id)
    }
    static func key(_ paperID: String) -> String {
        let provider = serviceID
        return "reader.speechSettings." + (provider == "deepseek" ? "" : provider + ".") + ReaderDigest.sha256(paperID)
    }
    static func languageKey(_ paperID: String) -> String { "reader.speechLanguage." + ReaderDigest.sha256(paperID) }
    static func load(_ paperID: String, defaults: UserDefaults) -> Self {
        if let data = defaults.data(forKey: key(paperID)), let value = try? JSONDecoder().decode(Self.self, from: data) {
            var selected = value
            if !accepts(value.voice) { selected.voice = defaults.string(forKey: "reader.voice") ?? "stella" }
            selected.language = defaults.string(forKey: languageKey(paperID)) ?? selected.language
            return selected
        }
        let original = defaults.data(forKey: "reader.speechSettings." + ReaderDigest.sha256(paperID)).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
        return Self(voice: defaults.string(forKey: "reader.voice") ?? "stella",
                    language: defaults.string(forKey: languageKey(paperID)) ?? original?.language ?? defaults.string(forKey: "reader.language") ?? "all")
    }
    func save(_ paperID: String, defaults: UserDefaults) {
        defaults.set(language, forKey: Self.languageKey(paperID))
        defaults.set(try? JSONEncoder().encode(self), forKey: Self.key(paperID))
    }
}

struct SpeechSentence: Codable, Equatable, Sendable {
    var text: String
    var block: Int
    var kind: String
}

struct SpeechGroup: Codable, Equatable, Sendable {
    var text: String
    var indices: [Int]
}

struct SpeechHeading: Codable, Equatable, Sendable {
    var title: String
    var index: Int
    var level: Int
}

struct SpeechDocument: Codable, Equatable, Sendable {
    var sentences: [SpeechSentence]
    var groups: [SpeechGroup]
    var headings: [SpeechHeading]
    var bilingual: Bool
    var language: String

    func group(at sentence: Int) -> Int? { groups.firstIndex { $0.indices.contains(sentence) } }
    func gap(after group: Int) -> Double {
        guard groups.indices.contains(group + 1), let a = groups[group].indices.last,
              let b = groups[group + 1].indices.first else { return 0 }
        if sentences[a].block == sentences[b].block { return 0.35 }
        return sentences[b].kind.range(of: "^h[1-6]$", options: .regularExpression) != nil ? 1.2 : 0.75
    }
    func section(at sentence: Int) -> String {
        let useful = headings.filter { !($0.level == 1 && headings.filter { $0.level == 1 }.count == 1) }
        return useful.last { $0.index <= sentence }?.title ?? "正文"
    }
    func previousSection(at sentence: Int) -> Int {
        let before = headings.filter { $0.index <= sentence }
        if let last = before.last, last.index < sentence { return last.index }
        return before.dropLast().last?.index ?? 0
    }
    func nextSection(at sentence: Int) -> Int { headings.first { $0.index > sentence }?.index ?? sentence }
    var weights: [Double] { sentences.map { DesktopSpeechDSP.weight($0.text, unicodeDigits: false) } }
    func progress(at sentence: Int) -> Double {
        let w = weights, total = w.reduce(0, +)
        return total > 0 ? w.prefix(max(0, sentence)).reduce(0, +) / total : 0
    }
    func sentence(at progress: Double) -> Int {
        let w = weights, target = max(0, min(1, progress)) * w.reduce(0, +)
        var sum = 0.0
        for (i, value) in w.enumerated() { sum += value; if sum > target { return i } }
        return max(0, w.count - 1)
    }
}

struct SpeechPosition: Codable, Equatable {
    var signature: String
    var sentence: Int
    var block: Int
    var heard: Set<Int>
}

/// Runtime policy, including the user's deliberate differences from desktop D45.
struct SpeechIntent {
    private(set) var playing = false
    private var resumeAfterInterruption = false
    mutating func play() { playing = true; resumeAfterInterruption = false }
    mutating func pause() { playing = false; resumeAfterInterruption = false }
    mutating func interrupt() { resumeAfterInterruption = playing; playing = false }
    mutating func endInterruption(allowed: Bool) -> Bool {
        let resume = allowed && resumeAfterInterruption
        resumeAfterInterruption = false; playing = resume
        return resume
    }
}

enum SpeechPrefetch {
    static let seconds = 120.0
    static let concurrency = 3
    /// 整篇生成朗读语音时同时合成的段数（播放时的预取仍是 concurrency）
    static let prebuildConcurrency = 8
    static func range(from start: Int, durations: [Double], elapsed: Double = 0, rate: Double = 1) -> [Int] {
        var result: [Int] = [], ahead = -max(0, elapsed)
        for i in max(0, start)..<durations.count {
            if ahead / rate >= seconds { break }
            result.append(i); ahead += durations[i]
        }
        return result
    }
}

struct ReadingRules: Codable, Equatable, Sendable {
    var skipMode: String
    var skipUrls: Bool
    var figMode: String
    var skipMeta: Bool
    var skipRefs: Bool
    // Kept for desktop section annotations. The UI does not expose it before sync.
    var skipEmpirical: Bool = false

    private enum CodingKeys: String, CodingKey {
        case skipMode, skipUrls, figMode, skipMeta, skipRefs, skipEmpirical
    }
    init(skipMode: String, skipUrls: Bool, figMode: String, skipMeta: Bool, skipRefs: Bool,
         skipEmpirical: Bool = false) {
        self.skipMode = skipMode; self.skipUrls = skipUrls; self.figMode = figMode
        self.skipMeta = skipMeta; self.skipRefs = skipRefs; self.skipEmpirical = skipEmpirical
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        skipMode = try c.decode(String.self, forKey: .skipMode)
        skipUrls = try c.decode(Bool.self, forKey: .skipUrls)
        figMode = try c.decode(String.self, forKey: .figMode)
        skipMeta = try c.decode(Bool.self, forKey: .skipMeta)
        skipRefs = try c.decode(Bool.self, forKey: .skipRefs)
        skipEmpirical = try c.decodeIfPresent(Bool.self, forKey: .skipEmpirical) ?? false
    }
}

struct SharedReading: Decodable, Sendable {
    let DEFAULT_RULES: ReadingRules
    let FAMILY_GROUP_CHARS: [String: Int]
    private static let bundled = Result<SharedReading, Error> {
        let url = Bundle.main.url(forResource: "reading", withExtension: "json", subdirectory: "Shared")
            ?? URL(fileURLWithPath: "Resources/Shared/reading.json")
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }
    static func load() throws -> SharedReading { try bundled.get() }
    static func rules(defaults: UserDefaults = .standard) throws -> ReadingRules {
        if let data = defaults.data(forKey: "reader.readingRules"),
           let rules = try? JSONDecoder().decode(ReadingRules.self, from: data) { return rules }
        return try load().DEFAULT_RULES
    }
}

/// Port of tts_server.py _weight, _trim, normalize and segment_offsets.
/// These are the desktop's heuristic sentence boundaries, not API timestamps.
enum DesktopSpeechDSP {
    static let sampleRate = 24_000.0
    static func weight(_ text: String, unicodeDigits: Bool = true) -> Double {
        var cjk = 0, latin = 0, digits = 0
        for c in text.unicodeScalars {
            let n = c.value
            if (0x3040...0x30ff).contains(n) || (0x3400...0x9fff).contains(n) || (0xf900...0xfaff).contains(n) { cjk += 1 }
            if (65...90).contains(n) || (97...122).contains(n) { latin += 1 }
            if unicodeDigits ? CharacterSet.decimalDigits.contains(c) : (48...57).contains(n) { digits += 1 }
        }
        return Double(cjk) + Double(latin) / 2.4 + Double(digits) * 0.8
    }
    static func process(_ input: [Float]) -> [Float] {
        guard !input.isEmpty else { return [] }
        guard let first = input.firstIndex(where: { abs($0) > 0.012 }),
              let last = input.lastIndex(where: { abs($0) > 0.012 }) else { return Array(input.prefix(2400)) }
        let start = max(0, min(first - 1440, 24_000))
        let end = min(input.count, max(last + 1440, input.count - 24_000))
        var a = Array(input[start..<end])
        let rms = sqrt(a.reduce(Float(0)) { $0 + $1 * $1 } / Float(a.count))
        if rms >= 0.0001 {
            let peak = a.map { abs($0) }.max() ?? 0
            let gain = min(pow(Float(10), -20 / 20) / rms, 0.98 / (peak + 1e-9))
            a = a.map { $0 * gain }
        }
        // Match the desktop's final PCM16 quantisation before finding boundaries.
        return a.map { Float(Int16(max(-1, min(1, $0)) * 32767)) / 32767 }
    }
    static func offsets(_ audio: [Float], sentences: [String]) -> [Double] {
        guard sentences.count > 1, !audio.isEmpty else { return [] }
        let weights = sentences.map { max(weight($0), 0.5) }, total = weights.reduce(0, +)
        let duration = Double(audio.count) / sampleRate, frame = 240
        let silent = (0..<(audio.count / frame)).map { n in
            audio[(n * frame)..<((n + 1) * frame)].allSatisfy { abs($0) < 0.015 }
        }
        var gaps: [Double] = [], i = 0
        while i < silent.count {
            if silent[i] {
                var j = i
                while j < silent.count && silent[j] { j += 1 }
                if Double(j - i) * 0.01 >= 0.09 { gaps.append(Double(i + j) / 2 * 0.01) }
                i = j
            } else { i += 1 }
        }
        let tolerance = max(0.5, 0.4 * duration / Double(sentences.count))
        var used = Set<Int>(), sum = 0.0, result: [Double] = []
        for w in weights.dropLast() {
            sum += w
            let target = duration * sum / total
            var best: Int?
            for g in gaps.indices where !used.contains(g) && abs(gaps[g] - target) <= tolerance {
                if best == nil || abs(gaps[g] - target) < abs(gaps[best!] - target) { best = g }
            }
            if let best { used.insert(best); result.append(gaps[best]) } else { result.append(target) }
        }
        return result.sorted().map { ($0 * 1000).rounded(.toNearestOrEven) / 1000 }
    }
    static func sentence(at time: Double, offsets: [Double]) -> Int {
        offsets.filter { time + 0.05 >= $0 }.count
    }
    static func seekOffset(sentence: Int, offsets: [Double]) -> Double {
        sentence > 0 && offsets.indices.contains(sentence - 1) ? max(0, offsets[sentence - 1] - 0.02) : 0
    }
}
