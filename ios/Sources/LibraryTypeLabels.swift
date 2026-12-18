import Foundation

extension String {
    // Same paired journal tags as macnative Row.displayTitle. Only the
    // presentation copy is changed, never the title used as a library key.
    private static let paperTag = try! NSRegularExpression(pattern: #"(?i)<(/?)(p|b|i|em|strong)>"#)

    var paperDisplayTitle: String {
        guard contains("</") || contains("&") else { return self }
        var value = self
        if contains("</") {
            let tags = Self.paperTag.matches(in: self, range: NSRange(startIndex..., in: self))
            var stack: [(String, Int)] = []
            var paired = Set<Int>()
            for (i, tag) in tags.enumerated() {
                guard let r = Range(tag.range(at: 2), in: self) else { continue }
                let name = self[r].lowercased()
                if tag.range(at: 1).length == 0 {
                    stack.append((name, i))
                } else if let last = stack.last, last.0 == name {
                    stack.removeLast()
                    paired.insert(last.1)
                    paired.insert(i)
                }
            }
            if !paired.isEmpty {
                var text = "", start = startIndex
                for (i, tag) in tags.enumerated() where paired.contains(i) {
                    guard let r = Range(tag.range, in: self) else { continue }
                    text += self[start..<r.lowerBound]
                    if self[r].lowercased() == "</p>" { text += " " }
                    start = r.upperBound
                }
                text += self[start...]
                value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        // Decode only one level, after stripping tags, so literal "&lt;i&gt;"
        // stays visible. Real inequalities and unknown markup are untouched.
        if value.contains("&") {
            for (entity, symbol) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""),
                                     ("&apos;", "'"), ("&#39;", "'"), ("&nbsp;", " "), ("&amp;", "&")] {
                value = value.replacingOccurrences(of: entity, with: symbol)
            }
        }
        return value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? self : value
    }
}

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
