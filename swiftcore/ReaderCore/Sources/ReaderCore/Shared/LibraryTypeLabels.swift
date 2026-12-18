import Foundation

/// Display names generated from v2dev/paperlib.py TYPE_LABEL, also returned by
/// paperlib/status facets to the native desktop. Raw values remain filter keys.
enum LibraryTypeLabels {
    private static let labels: [String: String] = {
        let url = Bundle.main.url(forResource: "library_types", withExtension: "json", subdirectory: "Shared")
            ?? URL(fileURLWithPath: "Resources/Shared/library_types.json")
        do { return try load(from: url) }
        catch { preconditionFailure("The generated library type resource is missing or invalid: \(error)") }
    }()

    static func load(from url: URL) throws -> [String: String] {
        try JSONDecoder().decode([String: String].self, from: Data(contentsOf: url))
    }

    static func name(for rawType: String) -> String {
        // Match paperlib.py's fallback for newly encountered types; no guessed
        // translations. Empty metadata is untyped, not an active filter value.
        let value = rawType.trimmingCharacters(in: .whitespacesAndNewlines)
        return labels[value.isEmpty ? "untyped" : value]
            ?? value.replacingOccurrences(of: "_", with: " ")
    }
}
