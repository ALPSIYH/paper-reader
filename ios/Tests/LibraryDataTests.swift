import Foundation

@main struct LibraryDataTests {
    static func check(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !condition() { throw ReaderError.message("FAIL: " + message) }
    }
    static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("reader-data-tests-" + UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let papers = root.appendingPathComponent("papers", isDirectory: true)
        let folder = papers.appendingPathComponent("2020_test_topic", isDirectory: true)
        try fm.createDirectory(at: folder.appendingPathComponent("pdfs"), withIntermediateDirectories: true)
        try Data("%PDF-fixture".utf8).write(to: folder.appendingPathComponent("pdfs/v1.pdf"))
        try Data(#"{"title":"Social Identity","authors":"A","year":2020,"type":"journal_article","journal":"Example Journal","tags":["identity","politics"],"method_tags":["experiment"],"attribute_tags":["empirical"],"jcr_tags":["Q1"],"projects":["Project A"]}"#.utf8).write(to: folder.appendingPathComponent("meta.json"))
        try "# Old manuscript".write(to: folder.appendingPathComponent("bilingual_20200101.md"), atomically: true, encoding: .utf8)
        let paper = try LibraryFiles.scan(papers)[0]
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(paper)) as! [String: Any]
        try check((encoded["tags"] as? [String]) == ["identity", "politics"], "scan must preserve existing topic tags for multi-facet search")
        let offline = root.appendingPathComponent("offline", isDirectory: true)
        let cached = try await LibraryFiles.cache(paper, root: offline)
        try fm.removeItem(at: cached.markdowns[0])
        try check(LibraryFiles.cached(paper.id, root: offline)?.pdf != nil, "one absent old manuscript must not hide a readable offline PDF")
        print("PASS: library metadata and offline state regression")
    }
}
