import Foundation
import CryptoKit

@main struct LibraryFilesTests {
    static func check(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !value() { throw ReaderError.message("TEST FAILED: " + message) }
    }

    static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("reader-files-tests-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let papers = root.appendingPathComponent("papers", isDirectory: true)
        let paper = papers.appendingPathComponent("2008_example_article", isDirectory: true)
        try fm.createDirectory(at: paper.appendingPathComponent("pdfs"), withIntermediateDirectories: true)
        try fm.createDirectory(at: paper.appendingPathComponent("bilingual_assets_20260914"), withIntermediateDirectories: true)
        try Data("%PDF-test".utf8).write(to: paper.appendingPathComponent("pdfs/v1.pdf"))
        try Data("image".utf8).write(to: paper.appendingPathComponent("bilingual_assets_20260914/page_001.png"))
        try Data(#"{"title":"Example","authors":["A","B"],"year":2008,"versions":[{"label":"v1"}]}"#.utf8).write(to: paper.appendingPathComponent("meta.json"))
        let old = "/Users/user/Library/Mobile Documents/com~apple~CloudDocs/Paper_Library/papers/2008_example_article/"
        let text = "# Example\n\n![Figure](<" + old + "bilingual_assets_20260914/page_001.png>)\n\n[PDF](<" + old + "pdfs/v1.pdf#page=3>)\n"
        try text.write(to: paper.appendingPathComponent("bilingual_en_zh_20260914.md"), atomically: true, encoding: .utf8)
        func digest(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
        let reportSource = paper.appendingPathComponent("bilingual_en_zh_20260914.md.review.json")
        let report: [String: Any] = ["version": 2, "markdownDigest": digest(text), "sourceHash": "pdf-hash", "paperID": paper.lastPathComponent,
                                     "reviewState": "needsAttention", "items": [["id": "b1", "status": "pending", "detail": "Unresolved statement"]]]
        try JSONSerialization.data(withJSONObject: report).write(to: reportSource)
        let scanned = try LibraryFiles.scan(papers)
        try check(scanned.count == 1 && scanned[0].id == paper.lastPathComponent, "folder ID with no metadata paper_id")
        try check(scanned[0].authors == "A, B" && scanned[0].pdf?.lastPathComponent == "v1.pdf", "metadata and version selection")
        try Data("%PDF-v2".utf8).write(to: paper.appendingPathComponent("pdfs/v2.pdf"))
        try Data(#"{"source_pdf":"pdfs/v2.pdf"}"#.utf8).write(to: paper.appendingPathComponent("papers_full.json"))
        let multi = try LibraryFiles.scan(papers)
        try check(multi.first?.pdf?.lastPathComponent == "v2.pdf", "same source_pdf priority as the desktop")
        try fm.removeItem(at: paper.appendingPathComponent("papers_full.json"))
        try fm.removeItem(at: paper.appendingPathComponent("pdfs/v2.pdf"))
        try check(try LibraryFiles.papersDirectory(root) == papers, "root selection")
        try check(try LibraryFiles.papersDirectory(papers) == papers, "direct papers selection")
        try check(LibraryFiles.relativeReference("../../private.png", sourceDirectory: paper, paperID: scanned[0].id) == nil, "reject traversal")
        try check(LibraryFiles.relativeReference("/etc/passwd", sourceDirectory: paper, paperID: scanned[0].id) == nil, "reject unrelated absolute path")
        let mapped = LibraryFiles.portableMarkdown(text, sourceDirectory: paper, paperID: scanned[0].id)
        try check(mapped.images.first?.source == "bilingual_assets_20260914/page_001.png", "remap legacy absolute image")
        try check(mapped.text.contains("pdfs/v1.pdf#page=3"), "keep PDF page fragment")
        try check(!mapped.text.contains("](<"), "legacy links become renderer-compatible URLs without angle brackets")
        let spaceLink = LibraryFiles.portableMarkdown("![caption](<assets/space figure (1).png#part 1> \"My figure\")", sourceDirectory: paper, paperID: scanned[0].id)
        try check(spaceLink.text == "![caption](assets/space%20figure%20%281%29.png#part%201 \"My figure\")", "encode spaces and parentheses while retaining title and fragment")
        let offline = root.appendingPathComponent("offline", isDirectory: true)
        let prepared = try await LibraryFiles.cache(scanned[0], root: offline)
        let cachedText = try String(contentsOf: prepared.latestMarkdown!, encoding: .utf8)
        let cachedReport = try JSONSerialization.jsonObject(with: Data(contentsOf: prepared.latestMarkdown!.appendingPathExtension("review.json"))) as! [String: Any]
        try check(cachedReport["markdownDigest"] as? String == digest(cachedText), "cached report follows deterministic portable image references")
        try check(cachedReport["reviewState"] as? String == "needsAttention", "copying never promotes pending review to passed")
        try check(fm.fileExists(atPath: prepared.directory.appendingPathComponent("bilingual_assets_20260914/page_001.png").path), "cache referenced image")
        let generated = prepared.directory.appendingPathComponent("bilingual_local_draft.md")
        try "# Local draft".write(to: generated, atomically: true, encoding: .utf8)
        let refreshed = try await LibraryFiles.cache(scanned[0], root: offline)
        try check(refreshed.markdowns.contains { $0.lastPathComponent == generated.lastPathComponent }, "refresh retains unpublished local draft")
        let publication = try await LibraryFiles.publish(prepared.latestMarkdown!, paper: scanned[0])
        let publishedText = try String(contentsOf: publication, encoding: .utf8)
        let publishedReport = try JSONSerialization.jsonObject(with: Data(contentsOf: publication.appendingPathExtension("review.json"))) as! [String: Any]
        try check(publishedReport["markdownDigest"] as? String == digest(publishedText), "published report matches rewritten Markdown exactly")
        try check(publishedReport["sourceHash"] as? String == "pdf-hash", "publishing preserves source PDF fingerprint")
        try check(publishedReport["items"] as? [[String: String]] == report["items"] as? [[String: String]], "publishing retains unresolved review records")
        try check(publication.lastPathComponent > scanned[0].latestMarkdown!.lastPathComponent, "new revision sorts after existing")
        let publishedAssets = LibraryFiles.links(publishedText).filter(\.isImage)
        try check(publishedAssets.count == 1, "published image retained")
        let assetRelative = publishedAssets[0].raw.trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
        try check(assetRelative.split(separator: "/").count == 2, "desktop accepts single-level asset folder")
        try check(fm.fileExists(atPath: paper.appendingPathComponent(assetRelative).path), "published image exists")
        let another = try await LibraryFiles.publish(prepared.latestMarkdown!, paper: scanned[0])
        try check(another != publication && fm.fileExists(atPath: publication.path), "second publication never overwrites")
        var lastPublication = another
        for _ in 0..<20 {
            let next = try await LibraryFiles.publish(prepared.latestMarkdown!, paper: scanned[0])
            try check(next.lastPathComponent > lastPublication.lastPathComponent && next.lastPathComponent.utf8.count < 160,
                      "20 real publications are ordered with bounded names")
            try check(fm.fileExists(atPath: lastPublication.path), "previous publication remains unchanged")
            lastPublication = next
        }
        var names = ["bilingual_en_zh_20261202.md"]
        // A changed manuscript must not retain the stale passing/attention state.
        try (text + "\nNew content\n").write(to: scanned[0].latestMarkdown!, atomically: true, encoding: .utf8)
        let changed = try await LibraryFiles.cache(scanned[0], root: offline)
        try check(!fm.fileExists(atPath: changed.directory.appendingPathComponent(scanned[0].latestMarkdown!.lastPathComponent + ".review.json").path), "stale sidecar is removed when source bytes changed")
        let fixedTime = Date(timeIntervalSince1970: 1_700_000_000)
        for index in 0..<20 {
            let next = try LibraryFiles.publicationName(existing: names, date: fixedTime, identifier: "test-\(index)")
            try check(next > names.last! && next.utf8.count < 120, "20 publications remain ordered and bounded despite clock rollback")
            names.append(next)
        }
        do { _ = try LibraryFiles.publicationName(existing: ["bilingual" + String(repeating: "x", count: 230) + ".md"]); throw ReaderError.message("TEST FAILED: long filename accepted") }
        catch let error as ReaderError { try check(!error.localizedDescription.contains("TEST FAILED"), "long filename rejected") }
        let missingImage = paper.appendingPathComponent("bilingual_en_zh_20200101.md")
        try "# Old draft\n\n![missing](assets/missing.png)".write(to: missingImage, atomically: true, encoding: .utf8)
        var incomplete = scanned[0]; incomplete.markdowns.append(missingImage)
        try check(LibraryFiles.relativeReference("assets/missing.png", sourceDirectory: incomplete.directory, paperID: incomplete.id) != nil, "missing but in-root image still has a valid relative path")
        try LibraryFiles.validateLocalImages("![missing](assets/missing.png)", sourceDirectory: incomplete.directory, paperID: incomplete.id)
        let partlyCached = try await LibraryFiles.cache(incomplete, root: offline)
        try check(partlyCached.pdf != nil && partlyCached.markdowns.count >= 2, "missing historical image does not block PDF or other manuscripts")
        try check(LibraryFiles.cachedWarnings(incomplete.id, root: offline).contains { $0.contains("missing.png") }, "missing asset is reported")
        var missingPDF = incomplete; missingPDF.pdf = paper.appendingPathComponent("pdfs/not-downloaded.pdf")
        let textOnly = try await LibraryFiles.cache(missingPDF, root: root.appendingPathComponent("text-only-cache"))
        try check(textOnly.pdf == nil && !textOnly.markdowns.isEmpty, "missing PDF still allows cached Markdown")
        try check(!LibraryFiles.isUnavailable(NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)), "permission errors are not downgraded")
        try fm.removeItem(at: papers)
        try check(LibraryFiles.cached(scanned[0].id, root: offline)?.markdowns.isEmpty == false, "offline access after source unavailable")
        print("PASS: metadata, identity, safe paths, legacy references, offline assets, draft preservation, revision publishing")
    }
}
