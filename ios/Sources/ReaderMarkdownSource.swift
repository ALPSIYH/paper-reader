import Foundation

/// One serialized background read/adapter path for the displayed document,
/// speech settings preview, and edits. Source files remain unchanged.
enum ReaderMarkdownSource {
    private static let work = FileWork()
    static func load(_ url: URL) async throws -> String {
        try await work.run {
            try ReaderSuiteMarkdown.normalized(String(contentsOf: url, encoding: .utf8), filename: url.lastPathComponent)
        }
    }
}
