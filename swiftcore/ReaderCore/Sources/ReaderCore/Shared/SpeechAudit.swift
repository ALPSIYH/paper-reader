#if DEBUG
import Foundation

/// Explicit simulator audit only. No production telemetry, key access or network fallback.
actor SpeechAuditRecorder {
    struct Event: Codable, Sendable {
        var kind: String
        var sentence: Int
        var group: Int?
        var sourceTime: Double?
        var hostEpochMilliseconds: Double
        var domEpochMilliseconds: Double?
        var rate: Double
    }
    static let shared = SpeechAuditRecorder()
    nonisolated static var enabled: Bool { ProcessInfo.processInfo.arguments.contains("--speech-audit") }
    private var file: URL?
    func record(_ event: Event) {
        guard Self.enabled else { return }
        do {
            if file == nil {
                let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("K16Audit")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                file = directory.appendingPathComponent("events-" + String(Int(Date().timeIntervalSince1970)) + ".jsonl")
                _ = FileManager.default.createFile(atPath: file!.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: file!)
            defer { try? handle.close() }
            try handle.seekToEnd()
            var data = try JSONEncoder().encode(event); data.append(10); try handle.write(contentsOf: data)
        } catch { NSLog("K16 audit could not save: %@", error.localizedDescription) }
    }
    nonisolated static func audio(text: String, voice: String) throws -> Data {
        guard enabled, voice == "stella", let root = Bundle.main.url(forResource: "K16Audit", withExtension: nil),
              let object = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("manifest.json"))) as? [String: Any],
              let groups = object["groups"] as? [[String: Any]],
              let group = groups.first(where: { $0["text"] as? String == text }), let file = group["audiofile"] as? String,
              URL(fileURLWithPath: file).lastPathComponent == file else {
            throw ReaderError.message("K16 测量音频没有匹配；未调用 API")
        }
        return try Data(contentsOf: root.appendingPathComponent(file))
    }
}
#endif
