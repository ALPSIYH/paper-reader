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
