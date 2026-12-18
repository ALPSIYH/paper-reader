import Foundation
import ReaderCore

enum MobileIntelligence {
    static let deskPlanID = CorePlaylists.deskPlanID
    private static let loading = Task.detached(priority: .userInitiated) {
        let directory = ReaderPaths.support.appendingPathComponent("ReaderCore", isDirectory: true)
        let test = ProcessInfo.processInfo.arguments.contains("--demo") || ProcessInfo.processInfo.arguments.contains("--verify-core")
        return try MobileReaderCore(directory: directory, development: test)
    }
    static func kernel() async throws -> MobileReaderCore { try await loading.value }
    static var researchEngine: MobileSyncEngine? {
        if let linked = MobileSyncLink.engine { return linked }
        let home = ReaderPaths.support.appendingPathComponent("MacSync")
        guard !FileManager.default.fileExists(atPath: home.appendingPathComponent("connection.json").path) else { return nil }
        return local
    }
    static let offlineID: UUID = {
        let key = "reader.research.localID"
        let id = UserDefaults.standard.string(forKey: key).flatMap(UUID.init(uuidString:)) ?? UUID()
        UserDefaults.standard.set(id.uuidString, forKey: key)
        return id
    }()
    private static let local = try? MobileSyncEngine(url: ReaderPaths.support
        .appendingPathComponent("MacSync").appendingPathComponent(offlineID.uuidString).appendingPathComponent("sync.sqlite"))
    static var voiceServiceID: String { voiceTable?.provider ?? "deepseek" }
    static var voiceModelTag: String { voiceTable?.tag ?? "deepseek-tts" }
    static var voiceTable: MobileReaderCore.Speech? {
        UserDefaults.standard.data(forKey: "reader.voiceTable").flatMap { try? JSONDecoder().decode(MobileReaderCore.Speech.self, from: $0) }
    }
    static var voices: [MobileReaderCore.Voice] { voiceTable?.voices ?? [] }
    static func voice(_ saved: String) -> String {
        guard let table = voiceTable else { return saved }
        return table.voices.contains(where: { $0.id == saved }) ? saved : table.preferred
    }
    @MainActor static func updateServices() async throws {
        let k = try await kernel(), table = k.speech
        let prefs = UserDefaults.standard, previous = voiceServiceID
        let current = prefs.string(forKey: "reader.voice") ?? "stella"
        prefs.set(try JSONEncoder().encode(table), forKey: "reader.voiceTable")
        if previous != table.provider { prefs.set(current, forKey: "reader.defaultVoice.\(previous)") }
        let value = previous == table.provider ? current : prefs.string(forKey: "reader.defaultVoice.\(table.provider)") ?? table.preferred
        prefs.set(voice(value), forKey: "reader.voice")
        var selected = [String:[String:String]]()
        for key in ["translate", "summary", "overview", "ask", "chat"] {
            let choice = k.model(for: key)
            selected[key] = ["id":choice.id, "name":choice.name, "model":choice.model]
        }
        prefs.set(selected, forKey: "reader.billingServices")
        let model = k.model(for: "translate")
        prefs.set(model.id == "deepseek" ? model.model : "\(model.id)/\(model.model)", forKey: "reader.translationModel")
        NotificationCenter.default.post(name: .readerServicesChanged, object: nil)
    }
    static func generate(system: String, prompt: String, maxTokens: Int = 6000) async throws -> String {
        try await DeepSeekClient().chatText(messages: [["role":"system","content":system],["role":"user","content":prompt]],
                                            maxTokens: maxTokens, operation: "chat")
    }
    static func call(_ method: String, _ path: String, _ body: [String:Any]? = nil) async throws -> Data {
        let core = try await kernel()
        let request = try body.map { try BackendRequest.json(method, path, $0) } ?? BackendRequest(method, path)
        let response = try await core.backend.send(request)
        guard response.ok else {
            let message = (try? JSONSerialization.jsonObject(with: response.body) as? [String:Any])?["error"] as? String
            throw ReaderError.message(message ?? "未能完成此项操作（\(response.status)）。")
        }
        return response.body
    }
}
extension Notification.Name {
    static let readerServicesChanged = Notification.Name("reader.services.changed")
}
