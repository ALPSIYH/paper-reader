import AVFoundation

/// Appends PCM buffers to one render timeline. Pauses are samples, never timers.
@MainActor final class SpeechAudioQueue {
    struct Entry {
        let group: Int
        let start: Int64
        let end: Int64
        let sourceOffset: Double
        let audioDuration: Double
    }
    let engine = AVAudioEngine()
    let node = AVAudioPlayerNode()
    let timePitch = AVAudioUnitTimePitch()
    let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
    private(set) var entries: [Entry] = []
    private(set) var endFrame: Int64 = 0
    private var generation = UUID()
    var onFinished: ((Int) -> Void)?
    init() {
        engine.attach(node); engine.attach(timePitch)
        engine.connect(node, to: timePitch, format: format)
        engine.connect(timePitch, to: engine.mainMixerNode, format: format)
        timePitch.pitch = 0
    }
    var rate: Float { get { timePitch.rate } set { timePitch.rate = max(0.5, min(2, newValue)) } }
    var sampleTime: Int64 {
        guard let render = node.lastRenderTime, let time = node.playerTime(forNodeTime: render) else { return 0 }
        return time.sampleTime
    }
    var position: (group: Int, time: Double)? {
        let time = sampleTime
        guard let e = entries.first(where: { time < $0.end }) ?? entries.last else { return nil }
        return (e.group, min(e.audioDuration, e.sourceOffset + Double(max(0, time - e.start)) / 24_000))
    }
    static func samples(_ audio: SpeechAudio, offset: Double, gap: Double) -> [Float] {
        let first = min(audio.samples.count, max(0, Int(offset * 24_000)))
        return Array(audio.samples.dropFirst(first)) + Array(repeating: 0, count: Int((gap * 24_000).rounded()))
    }
    func enqueue(_ audio: SpeechAudio, group: Int, offset: Double, gap: Double) {
        let samples = Self.samples(audio, offset: offset, gap: gap)
        guard !samples.isEmpty else { return }
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = buffer.frameCapacity
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        entries.append(Entry(group: group, start: endFrame, end: endFrame + Int64(samples.count),
                             sourceOffset: offset, audioDuration: audio.duration))
        endFrame += Int64(samples.count)
        let token = generation
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                guard let self, token == self.generation else { return }
                self.entries.removeAll { $0.group == group }
                self.onFinished?(group)
            }
        }
    }
    func play() throws {
        if !engine.isRunning { try engine.start() }
        if !node.isPlaying { node.play() }
    }
    func pause() { node.pause() }
    func reset() { generation = UUID(); node.stop(); entries = []; endFrame = 0 }
    func stop() { reset(); engine.stop() }
}
