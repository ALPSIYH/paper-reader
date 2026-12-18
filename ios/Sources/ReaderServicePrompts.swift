import Foundation

enum ReaderServiceResourceError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let value) = self { return value }; return nil }
}

struct ReaderServicePrompts {
    let values: [String: Any]
    init(url: URL? = nil) throws {
        let file = url ?? ProcessInfo.processInfo.environment["READER_SERVICE_PROMPTS"].map { URL(fileURLWithPath: $0) }
            ?? Bundle.main.url(forResource: "ReaderServicePrompts", withExtension: "json", subdirectory: "Services")
            ?? Bundle.main.url(forResource: "ReaderServicePrompts", withExtension: "json")
        guard let file, let root = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any],
              let p = root["prompts"] as? [String: Any] else { throw ReaderServiceResourceError.message("缺少电脑版共用提示词资源") }
        values = p
    }
    func text(_ name: String) throws -> String {
        guard let text = values[name] as? String, !text.isEmpty else { throw ReaderServiceResourceError.message("缺少共用规则：\(name)") }
        return text
    }
    func template(_ name: String, values: [String: String]) throws -> String {
        var out = try text(name)
        for (key, value) in values { out = out.replacingOccurrences(of: "{{\(key)}}", with: value) }
        return out
    }
}

