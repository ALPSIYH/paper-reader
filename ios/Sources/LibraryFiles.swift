import Foundation
import CryptoKit
import PDFKit
#if canImport(ReaderCore)
import class ReaderCore.ReaderSharedMedia
#endif

/// File-only Paper Library contract. No shared database is opened or copied.
enum LibraryFiles {
    static let fm = FileManager.default
    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "svg", "heic", "avif"]

    struct CachedRecord: Codable {
        var paper: LibraryPaper
        var pdf: String?
        var markdowns: [String]
        var cachedAt: Date
        var warnings: [String]?
        var multiplePDFs: Bool? = nil
        var chapterStamp: ChapterStamp? = nil
    }

    enum Unavailable: LocalizedError {
        case notDownloaded(String)
        var errorDescription: String? {
            switch self { case .notDownloaded(let name): return "文件尚未下载到此设备：\(name)。联网后重试。" }
        }
    }

    static func isUnavailable(_ error: Error) -> Bool {
        if error is Unavailable { return true }
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(ns.code) { return true }
        if ns.domain == NSURLErrorDomain && [NSURLErrorNotConnectedToInternet, NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost,
                                             NSURLErrorCannotConnectToHost, NSURLErrorDataNotAllowed].contains(ns.code) { return true }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Error { return isUnavailable(underlying) }
        return false
    }

    static func isInside(_ candidate: URL, _ directory: URL) -> Bool {
        let base = canonicalPath(directory)
        let path = canonicalPath(candidate)
        return path == base || path.hasPrefix(base + "/")
    }

    private static func canonicalPath(_ url: URL) -> String {
        var ancestor = url.standardizedFileURL
        var missing: [String] = []
        while !fm.fileExists(atPath: ancestor.path), ancestor.path != "/" {
            missing.append(ancestor.lastPathComponent)
            ancestor.deleteLastPathComponent()
        }
        var resolved = ancestor.resolvingSymlinksInPath()
        for component in missing.reversed() { resolved.appendPathComponent(component) }
        return resolved.standardizedFileURL.path
    }

    static func papersDirectory(_ selection: URL) throws -> URL {
        var isDirectory: ObjCBool = false
        let nested = selection.appendingPathComponent("papers", isDirectory: true)
        if fm.fileExists(atPath: nested.path, isDirectory: &isDirectory), isDirectory.boolValue { return nested }
        if selection.lastPathComponent == "papers", fm.fileExists(atPath: selection.path, isDirectory: &isDirectory), isDirectory.boolValue { return selection }
        throw ReaderError.message("所选文件夹不是 Paper Library。请选择包含 papers 的文件夹，或 papers 文件夹本身。")
    }

    static func textValue(_ value: Any?) -> String {
        if let value = value as? String { return value }
        if let value = value as? [String] { return value.joined(separator: ", ") }
        if let value = value as? NSNumber { return value.stringValue }
        return ""
    }

    static func coordinated<T>(_ url: URL, _ action: (URL) throws -> T) throws -> T {
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var error: NSError?
        var result: Result<T, Error>?
        coordinator.coordinate(readingItemAt: url, options: [], error: &error) { item in
            result = Result { try action(item) }
        }
        if let error { throw error }
        guard let result else { throw ReaderError.message("无法读取文件：\(url.lastPathComponent)") }
        return try result.get()
    }

    static func metadataIfAvailable(_ url: URL) -> [String: Any] {
        if let values = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]),
           values.isUbiquitousItem == true,
           values.ubiquitousItemDownloadingStatus != .current && values.ubiquitousItemDownloadingStatus != .downloaded {
            try? fm.startDownloadingUbiquitousItem(at: url)
            return [:] // Listing does not wait for thousands of cloud files.
        }
        return (try? coordinated(url) { item in
            try JSONSerialization.jsonObject(with: Data(contentsOf: item)) as? [String: Any] ?? [:]
        }) ?? [:]
    }

    static func scan(_ root: URL, local: Bool = false) throws -> [LibraryPaper] {
        let papers = try paperFolders(root).compactMap { scanPaper($0, root: root, local: local) }
        return local ? papers : resolveBookChapters(papers)
    }

    static func paperFolders(_ root: URL) throws -> [URL] {
        try coordinated(root) { try fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) }
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Publishes each batch as soon as it is ready; it never reads PDF/full-text bodies.
    static func scanIncrementally(_ root: URL, local: Bool = false, batchSize: Int = 32,
                                  collections: [String: [String]] = [:],
                                  onBatch: @Sendable ([LibraryPaper], Int, Int) async -> Void) async throws -> [LibraryPaper] {
        let folders = try paperFolders(root)
        var result: [LibraryPaper] = [], batch: [LibraryPaper] = []
        await onBatch([], 0, folders.count)
        for (index, folder) in folders.enumerated() {
            try Task.checkCancellation()
            if var paper = scanPaper(folder, root: root, local: local) {
                paper.collections = Array(Set(paper.collections + (collections[paper.id] ?? []))).sorted()
                result.append(paper); batch.append(paper)
            }
            if (index + 1) % max(1, batchSize) == 0 || index + 1 == folders.count {
                await onBatch(batch, index + 1, folders.count)
                batch.removeAll(keepingCapacity: true)
            }
        }
        try Task.checkCancellation()
        // A chapter can sort before its book. Resolve against the complete, single-grant scan.
        return local ? result : resolveBookChapters(result)
    }

    /// Read explicit project membership from the library's documented project Markdown files.
    /// A grant to papers/ alone never reads its sibling projects/ folder.
    static func projectCollections(_ selectedRoot: URL) -> [String: [String]] {
        guard selectedRoot.lastPathComponent != "papers" else { return [:] }
        let projects = selectedRoot.appendingPathComponent("projects", isDirectory: true)
        guard isInside(projects, selectedRoot), let files = try? fm.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return [:] }
        let pattern = try! NSRegularExpression(pattern: #"(?m)^\s*-\s*\*\*\[([A-Za-z0-9][A-Za-z0-9_.-]{0,159})\]\*\*"#)
        var result: [String: [String]] = [:]
        for file in files where file.pathExtension.lowercased() == "md" && isInside(file, projects) {
            guard readableLocalFile(file), let text = try? coordinated(file, { try String(contentsOf: $0, encoding: .utf8) }) else { continue }
            let name = file.deletingPathExtension().lastPathComponent
            let ns = text as NSString
            for match in pattern.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let id = ns.substring(with: match.range(at: 1))
                if !id.contains("..") { result[id, default: []].append(name) }
            }
        }
        return result.mapValues { Array(Set($0)).sorted() }
    }

    static func stringList(_ value: Any?) -> [String] {
        if let values = value as? [String] { return Array(Set(values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })).sorted() }
        if let text = value as? String, !text.isEmpty {
            if let data = text.data(using: .utf8), let array = try? JSONSerialization.jsonObject(with: data) as? [String] { return stringList(array) }
            return [text]
        }
        return []
    }

    static func subjectTags(_ metadata: [String: Any]) -> [String] {
        let tags = stringList(metadata["tags"])
        return tags.isEmpty ? stringList(metadata["content_tags"]) : tags
    }

    static func scanPaper(_ folder: URL, root: URL, local: Bool = false) -> LibraryPaper? {
            guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  folder.lastPathComponent.range(of: "^[A-Za-z0-9][A-Za-z0-9_.-]{0,159}$", options: .regularExpression) != nil,
                  !folder.lastPathComponent.contains(".."), isInside(folder, root) else { return nil }
            let metaFile = folder.appendingPathComponent("meta.json")
            let metadata = isInside(metaFile, folder) ? metadataIfAvailable(metaFile) : [:]
            let files = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
            let markdowns = files.filter { $0.lastPathComponent.lowercased().hasPrefix("bilingual") && $0.pathExtension.lowercased() == "md" }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            let pdfs = ((try? fm.contentsOfDirectory(at: folder.appendingPathComponent("pdfs"), includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles])) ?? [])
                .filter { $0.pathExtension.lowercased() == "pdf" && isInside($0, folder) }
            let full = folder.appendingPathComponent("papers_full.json")
            let source = pdfs.count > 1 && readableLocalFile(full) ? textValue(metadataIfAvailable(full)["source_pdf"]) : ""
            let versions = (metadata["versions"] as? [[String: Any]] ?? []).map {
                (label: textValue($0["label"]), file: textValue($0["file"]))
            }
            #if canImport(ReaderCore)
            let pdf = ReaderSharedMedia.preferredPDF(pdfs, source: source, versions: versions)
            #else
            // Foundation-only fixtures also run without the ReaderCore framework.
            let ordered = [(source as NSString).lastPathComponent] + versions.reversed().flatMap { [$0.label + ".pdf", ($0.file as NSString).lastPathComponent] }
            let pdf = ordered.compactMap { name in pdfs.first { $0.lastPathComponent == name } }.first ?? pdfs.max { a, b in
                let ad = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let bd = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return ad == bd ? a.lastPathComponent < b.lastPathComponent : ad < bd
            }
            #endif
            let title = textValue(metadata["title"]).isEmpty ? textValue(metadata["title_en"]) : textValue(metadata["title"])
            return LibraryPaper(id: folder.lastPathComponent, title: title.isEmpty ? folder.lastPathComponent : title,
                                authors: textValue(metadata["authors"]), year: textValue(metadata["year"]),
                                directory: folder, pdf: pdf, markdowns: markdowns, isLocal: local,
                                type: textValue(metadata["type"]), journal: textValue(metadata["journal"]).isEmpty ? textValue(metadata["venue"]) : textValue(metadata["journal"]),
                                tags: subjectTags(metadata), methodTags: stringList(metadata["method_tags"]),
                                attributeTags: stringList(metadata["attribute_tags"] ?? metadata["publication_kind_tags"]), jcrTags: stringList(metadata["jcr_tags"]),
                                collections: stringList(metadata["projects"]), titleZH: textValue(metadata["title_zh"]), metadataAvailable: !metadata.isEmpty,
                                doi: metadata["doi"] as? String, parentBookID: metadata["parent_book_id"] as? String,
                                chapterIndex: Int(textValue(metadata["chapter_idx"])),
                                hasCitations: files.contains { $0.lastPathComponent == "citations.json" },
                                libraryTags: stringList(metadata["tags"]),
                                chapterSource: !local && pdf == nil ? chapterHint(metadata, id: folder.lastPathComponent) : nil)
    }

    struct ChapterStamp: Codable, Equatable {
        let source: ChapterPDFSource
        let bytes: UInt64
        let modified: Date
        let fileID: UInt64?
        init(_ url: URL, chapter: ChapterPDFSource) throws {
            let a = try fm.attributesOfItem(atPath: url.resolvingSymlinksInPath().path)
            guard let size = a[.size] as? NSNumber, let date = a[.modificationDate] as? Date else {
                throw ReaderError.message("无法核实图书 PDF 的版本。")
            }
            source = chapter
            bytes = size.uint64Value
            modified = date
            fileID = (a[.systemFileNumber] as? NSNumber)?.uint64Value
        }
    }

    private static func chapterHint(_ meta: [String: Any], id: String) -> ChapterPDFSource? {
        func page(_ field: String) -> Int? {
            guard let number = meta[field] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  ["i", "l", "q", "s"].contains(String(cString: number.objCType)) else { return nil }
            return Int(number.stringValue)
        }
        guard let parent = meta["parent_book_id"] as? String, parent != id,
              validPaperID(parent), let first = page("page_start_in_book"), let last = page("page_end_in_book") else { return nil }
        let source = ChapterPDFSource(parentID: parent, firstPage: first, lastPage: last)
        return source.valid ? source : nil
    }

    private static func validPaperID(_ id: String) -> Bool {
        !id.contains("..") && id.range(of: #"^[A-Za-z0-9][A-Za-z0-9_.-]{0,159}$"#, options: .regularExpression) != nil
    }

    // Never hand the whole book URL to a chapter reader, share action, or content hasher.
    // The catalog only advertises the planned offline slice. Slicing happens on explicit open/download.
    static func resolveBookChapters(_ papers: [LibraryPaper], offlineRoot: URL = ReaderPaths.support.appendingPathComponent("Offline")) -> [LibraryPaper] {
        let byID = Dictionary(papers.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var available = [String: Bool]()
        return papers.map { item in
            guard var source = item.chapterSource, !item.isLocal else { return item }
            var result = item
            source.fileName = nil
            result.chapterSource = source
            result.pdf = nil
            guard source.valid, source.parentID != item.id, let parent = byID[source.parentID],
                  !parent.isLocal, parent.chapterSource == nil, let pdf = parent.pdf,
                  parent.directory.deletingLastPathComponent().standardizedFileURL.path == item.directory.deletingLastPathComponent().standardizedFileURL.path,
                  parent.directory.lastPathComponent == source.parentID, item.directory.lastPathComponent == item.id,
                  pdf.deletingLastPathComponent().standardizedFileURL.path == parent.directory.appendingPathComponent("pdfs").standardizedFileURL.path else { return result }
            if available[parent.id] == nil {
                available[parent.id] = isInside(parent.directory, parent.directory.deletingLastPathComponent())
                    && isInside(pdf, parent.directory) && sourceCanBeRead(pdf)
            }
            guard available[parent.id] == true else { return result }
            source.fileName = pdf.lastPathComponent
            result.chapterSource = source
            result.pdf = cacheFolder(item.id, root: offlineRoot).appendingPathComponent("pdfs").appendingPathComponent(source.outputName)
            return result
        }
    }

    private static func sourcePDF(_ paper: LibraryPaper, in root: URL) -> URL? {
        guard !paper.isLocal, let chapter = paper.chapterSource, chapter.valid, validPaperID(paper.id),
              chapter.parentID == paper.parentBookID, validPaperID(chapter.parentID), chapter.parentID != paper.id,
              let file = chapter.fileName, !file.contains("/"), file.lowercased().hasSuffix(".pdf"),
              paper.directory.standardizedFileURL.path == root.appendingPathComponent(paper.id).standardizedFileURL.path,
              isInside(paper.directory, root) else { return nil }
        let book = root.appendingPathComponent(chapter.parentID)
        let pdf = book.appendingPathComponent("pdfs").appendingPathComponent(file)
        guard isInside(book, root), isInside(pdf, book) else { return nil }
        return pdf
    }

    private static func sliceChapter(_ paper: LibraryPaper, source: ChapterPDFSource, selection: URL?,
                                     destination: URL, previous: ChapterStamp?) async throws -> ChapterStamp {
        guard let selection, let root = try? papersDirectory(selection), isInside(root, selection),
              let pdf = sourcePDF(paper, in: root) else {
            throw ReaderError.message("这章的图书不在当前授权书库中，请重新选择原书库。")
        }
        let meta = paper.directory.appendingPathComponent("meta.json")
        guard isInside(meta, paper.directory) else { throw ReaderError.message("章节题录超出书库范围。") }
        let data = try await read(meta)
        guard let values = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              var current = chapterHint(values, id: paper.id) else { throw ReaderError.message("没有有效的章节页码，请刷新书库。") }
        current.fileName = source.fileName
        guard current == source else { throw ReaderError.message("章节范围已更改，请刷新书库后再打开。") }
        try await materialize(pdf)
        let bookFolder = root.appendingPathComponent(source.parentID)
        guard scanPaper(bookFolder, root: root)?.pdf?.lastPathComponent == source.fileName else {
            throw ReaderError.message("图书已切换 PDF 版本，请刷新书库后再打开。")
        }
        return try coordinated(pdf) { actual in
            guard sourcePDF(paper, in: root) != nil, canonicalPath(actual) == canonicalPath(pdf) else {
                throw ReaderError.message("图书的 PDF 位置已变动，请刷新书库。")
            }
            let stamp = try ChapterStamp(actual, chapter: source)
            let count = source.lastPage - source.firstPage + 1
            if previous == stamp, readableLocalFile(destination), PDFDocument(url: destination)?.pageCount == count { return stamp }
            guard let book = PDFDocument(url: actual), !book.isLocked, source.lastPage <= book.pageCount else {
                throw ReaderError.message("无法读取图书，或章节页码超出 PDF 范围。")
            }
            let part = PDFDocument()
            for index in (source.firstPage - 1)..<source.lastPage {
                try Task.checkCancellation()
                guard let page = book.page(at: index)?.copy() as? PDFPage else { throw ReaderError.message("无法读取图书第 \(index + 1) 页。") }
                part.insert(page, at: part.pageCount)
            }
            guard part.write(to: destination), PDFDocument(url: destination)?.pageCount == count,
                  try ChapterStamp(actual, chapter: source) == stamp else {
                throw ReaderError.message("章节 PDF 校验失败，已保留上次离线副本。")
            }
            return stamp
        }
    }

    static func materialize(_ url: URL, timeout: TimeInterval = 35) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        var requested = false
        while true {
            try Task.checkCancellation()
            let values = try url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemDownloadingErrorKey])
            guard values.isUbiquitousItem == true else { return }
            if values.ubiquitousItemDownloadingStatus == .current || values.ubiquitousItemDownloadingStatus == .downloaded { return }
            if let error = values.ubiquitousItemDownloadingError { throw error }
            if !requested { try fm.startDownloadingUbiquitousItem(at: url); requested = true }
            guard Date() < deadline else { throw Unavailable.notDownloaded(url.lastPathComponent) }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    static func read(_ url: URL) async throws -> Data {
        try await materialize(url)
        return try coordinated(url) { try Data(contentsOf: $0) }
    }

    /// Only local links inside this paper are eligible. Old Mac paths are remapped by paper ID.
    static func relativeReference(_ raw: String, sourceDirectory: URL, paperID: String) -> String? {
        var path = raw.trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
        if let decoded = path.removingPercentEncoding { path = decoded }
        path = String(path.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)[0])
        if path.hasPrefix("file://"), let file = URL(string: path) { path = file.path }
        if path.contains("://") || path.hasPrefix("data:") || path.isEmpty { return nil }
        let marker = "/Paper_Library/papers/\(paperID)/"
        if let range = path.range(of: marker) { path = String(path[range.upperBound...]) }
        let candidate = path.hasPrefix("/") ? URL(fileURLWithPath: path) : sourceDirectory.appendingPathComponent(path)
        guard isInside(candidate, sourceDirectory) else { return nil }
        let base = canonicalPath(sourceDirectory) + "/"
        let normalized = canonicalPath(candidate)
        guard normalized.hasPrefix(base) else { return nil }
        let relative = String(normalized.dropFirst(base.count))
        guard !relative.isEmpty, !relative.split(separator: "/").contains(where: { $0.hasPrefix(".") }) else { return nil }
        return relative
    }

    struct Link {
        var range: NSRange
        var raw: String
        var isImage: Bool
        var isHTML = false
    }

    static func links(_ markdown: String) -> [Link] {
        let ns = markdown as NSString
        let regex = try! NSRegularExpression(pattern: #"(!?)\[[^\]\n]*\]\(\s*(<[^>\n]+>|[^\s)]+)(?:\s+[\"'][^\n]*?[\"'])?\s*\)"#)
        var result = regex.matches(in: markdown, range: NSRange(location: 0, length: ns.length)).map {
            Link(range: $0.range(at: 2), raw: ns.substring(with: $0.range(at: 2)), isImage: $0.range(at: 1).length > 0)
        }
        let html = try! NSRegularExpression(pattern: #"(?i)<img\b[^>]*?\bsrc\s*=\s*[\"']([^\"']+)[\"']"#)
        result += html.matches(in: markdown, range: NSRange(location: 0, length: ns.length)).map {
            Link(range: $0.range(at: 1), raw: ns.substring(with: $0.range(at: 1)), isImage: true, isHTML: true)
        }
        return result.sorted { $0.range.location < $1.range.location }
    }

    static func portableMarkdown(_ text: String, sourceDirectory: URL, paperID: String, assetPrefix: String? = nil) -> (text: String, images: [(source: String, destination: String)]) {
        var output = text
        var images: [(String, String)] = []
        var assetNames: [String: String] = [:]
        for link in links(text).reversed() {
            guard let relative = relativeReference(link.raw, sourceDirectory: sourceDirectory, paperID: paperID) else { continue }
            let isImage = link.isImage && imageExtensions.contains((relative as NSString).pathExtension.lowercased())
            var destination = relative
            if isImage, let assetPrefix {
                if let assigned = assetNames[relative] { destination = assigned }
                else {
                    destination = assetPrefix + "/image-" + String(assetNames.count + 1) + "." + (relative as NSString).pathExtension.lowercased()
                    assetNames[relative] = destination
                }
            }
            if isImage { images.append((relative, destination)) }
            let raw = link.raw.trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
            let fragment = raw.firstIndex(of: "#").map { String(raw[raw.index(after: $0)...]) } ?? ""
            guard let range = Range(link.range, in: output) else { continue }
            let pathAllowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/")
            let fragmentAllowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~!$&'()*+,;=:@/?")
            let encodedPath = destination.addingPercentEncoding(withAllowedCharacters: pathAllowed) ?? destination
            let decodedFragment = fragment.removingPercentEncoding ?? fragment
            let encodedFragment = decodedFragment.addingPercentEncoding(withAllowedCharacters: fragmentAllowed) ?? decodedFragment
            output.replaceSubrange(range, with: encodedPath + (fragment.isEmpty ? "" : "#" + encodedFragment))
        }
        return (output, images)
    }

    static func validateLocalImages(_ text: String, sourceDirectory: URL, paperID: String) throws {
        for link in links(text) where link.isImage {
            let raw = link.raw.trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
            if raw.hasPrefix("https://") || raw.hasPrefix("http://") || raw.hasPrefix("data:") { continue }
            guard let relative = relativeReference(raw, sourceDirectory: sourceDirectory, paperID: paperID),
                  imageExtensions.contains((relative as NSString).pathExtension.lowercased()) else {
                throw ReaderError.message("配图引用不在当前文献文件夹内，或格式不受支持：\(raw)")
            }
        }
    }

    static func cacheFolder(_ paperID: String, root: URL) -> URL {
        root.appendingPathComponent(paperID, isDirectory: true)
    }

    static func canUseProduct(_ file: URL, paper: String, pdf: URL?) -> Bool {
        #if canImport(ReaderCore)
        return ReaderSharedMedia.canDisplay(file, paper: paper, pdf: pdf)
        #else
        return true
        #endif
    }
    static func multipleSources(_ paper: LibraryPaper, offline: URL) -> Bool {
        for folder in [paper.directory, offline] {
            if let names = try? fm.contentsOfDirectory(atPath: folder.appendingPathComponent("pdfs").path),
               names.filter({ $0.lowercased().hasSuffix(".pdf") || $0.lowercased().hasSuffix(".pdf.icloud") }).count > 1 {
                return true
            }
        }
        let metadata = offline.appendingPathComponent("meta.json")
        if let data = try? Data(contentsOf: metadata), let obj = try? JSONSerialization.jsonObject(with: data) as? [String:Any],
           let versions = obj["versions"] as? [Any], versions.count > 1 { return true }
        return false
    }
    static func cachedMultipleSources(_ paper: PreparedPaper) -> Bool {
        if let data = try? Data(contentsOf: paper.directory.appendingPathComponent("offline.json")),
           let record = try? JSONDecoder().decode(CachedRecord.self, from: data), record.multiplePDFs == true { return true }
        return multipleSources(paper.paper, offline: paper.directory)
    }
    static func cached(_ paperID: String, root: URL) -> PreparedPaper? {
        let directory = cacheFolder(paperID, root: root)
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("offline.json")),
              let record = try? JSONDecoder().decode(CachedRecord.self, from: data) else { return nil }
        guard record.paper.id == paperID else { return nil }
        let pdf = record.pdf.flatMap { relative -> URL? in
            let url = directory.appendingPathComponent(relative)
            if let chapter = record.paper.chapterSource {
                guard chapter.valid, record.chapterStamp?.source == chapter,
                      relative == "pdfs/" + chapter.outputName,
                      isInside(directory, root), isInside(url, directory) else { return nil }
            }
            return readableLocalFile(url) ? url : nil
        }
        // Generation writes local drafts alongside this package before its next source refresh.
        let drafts = ((try? fm.contentsOfDirectory(atPath: directory.path)) ?? []).filter {
            $0.lowercased().hasPrefix("bilingual") && $0.lowercased().hasSuffix(".md")
        }
        let markdowns = Array(Set(record.markdowns + drafts)).sorted().map { directory.appendingPathComponent($0) }
            .filter { readableLocalFile($0) && canUseProduct($0, paper: paperID, pdf: pdf) }
        guard pdf != nil || !markdowns.isEmpty else { return nil }
        return PreparedPaper(paper: record.paper, directory: directory, pdf: pdf, markdowns: markdowns)
    }

    static func cachedPapers(root: URL) -> [LibraryPaper] {
        ((try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
            .compactMap { cached($0.lastPathComponent, root: root)?.paper }
    }

    static func cachedWarnings(_ paperID: String, root: URL) -> [String] {
        guard let data = try? Data(contentsOf: cacheFolder(paperID, root: root).appendingPathComponent("offline.json")),
              let record = try? JSONDecoder().decode(CachedRecord.self, from: data) else { return [] }
        return record.warnings ?? []
    }

    static func readableLocalFile(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .ubiquitousItemDownloadingStatusKey]),
              values.isRegularFile == true, (values.fileSize ?? 0) > 0,
              values.ubiquitousItemDownloadingStatus != .notDownloaded else { return false }
        return fm.isReadableFile(atPath: url.path)
    }

    static func sourceCanBeRead(_ url: URL) -> Bool {
        // Check file-level access without requiring an iCloud source to be downloaded already.
        guard fm.fileExists(atPath: url.path), fm.isReadableFile(atPath: url.path) else { return false }
        return (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    struct Catalog: Codable {
        var version = 2
        var libraryURL: URL?
        var papers: [LibraryPaper]
        var savedAt: Date
    }

    static func readCatalog(_ url: URL) -> Catalog? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Catalog.self, from: data)
    }

    static func writeCatalog(_ papers: [LibraryPaper], libraryURL: URL?, to url: URL) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(Catalog(libraryURL: libraryURL, papers: papers, savedAt: Date())).write(to: url, options: .atomic)
    }

    struct CacheEntry {
        var id: String
        var directory: URL
        var info: PaperCacheInfo
        var lastAccess: Date
    }

    static func directoryBytes(_ directory: URL) -> Int64 {
        guard let iterator = fm.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [.skipsPackageDescendants]) else { return 0 }
        return iterator.reduce(Int64(0)) { total, item in
            guard let file = item as? URL, let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), values.isRegularFile == true else { return total }
            return total + Int64(values.fileSize ?? 0)
        }
    }

    static func cacheEntries(root: URL) -> [CacheEntry] {
        let folders = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        return folders.compactMap(cacheEntry)
    }

    static func cacheEntry(_ folder: URL) -> CacheEntry? {
            guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return nil }
            let bytes = directoryBytes(folder)
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("offline.json")),
                  let record = try? JSONDecoder().decode(CachedRecord.self, from: data) else {
                // An incomplete/unrecognized package may contain a draft. Never remove it automatically.
                return CacheEntry(id: folder.lastPathComponent, directory: folder, info: PaperCacheInfo(bytes: bytes, isProtected: true), lastAccess: .distantFuture)
            }
            let sourceNames = Set(record.paper.markdowns.map(\.lastPathComponent))
            let localNames = ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.lowercased().hasSuffix(".md") }
            var drafts = localNames.contains { !sourceNames.contains($0) }
            let pdfSource = record.paper.chapterSource == nil ? record.paper.pdf :
                sourcePDF(record.paper, in: record.paper.directory.deletingLastPathComponent())
            let sourceFiles = record.paper.markdowns + (pdfSource.map { [$0] } ?? [])
            var recoverable = !sourceFiles.isEmpty && sourceFiles.allSatisfy(sourceCanBeRead)
            if record.chapterStamp != nil && pdfSource == nil { recoverable = false }
            var expected = sourceNames.union(["offline.json", "last-access"])
            for name in ["meta.json", "citation.bib", "summary.json", "claims.json"] where sourceCanBeRead(record.paper.directory.appendingPathComponent(name)) { expected.insert(name) }
            if let pdf = record.pdf { expected.insert(pdf) }
            for name in sourceNames {
                guard let text = try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8) else { continue }
                for link in links(text) where link.isImage {
                    if let relative = relativeReference(link.raw, sourceDirectory: folder, paperID: record.paper.id) {
                        expected.insert(relative)
                        if !sourceCanBeRead(record.paper.directory.appendingPathComponent(relative)) { recoverable = false }
                    }
                }
            }
            // Preserve interrupted generation assets even if the final Markdown was never written.
            if let files = fm.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
                for case let file as URL in files where (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                    let relative = String(canonicalPath(file).dropFirst(canonicalPath(folder).count + 1))
                    if !expected.contains(relative) { drafts = true; break }
                }
            }
            let localPDF = record.pdf.map { folder.appendingPathComponent($0) }
            let pdfReady = localPDF.map(readableLocalFile) ?? false
            let hasManuscript = record.paper.id == folder.lastPathComponent && localNames.contains { name in
                guard name.lowercased().hasPrefix("bilingual") else { return false }
                let file = folder.appendingPathComponent(name)
                return readableLocalFile(file) && canUseProduct(file, paper: record.paper.id, pdf: pdfReady ? localPDF : nil)
            }
            let accessed = (try? folder.appendingPathComponent("last-access").resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? record.cachedAt
            return CacheEntry(id: record.paper.id, directory: folder,
                              info: PaperCacheInfo(bytes: bytes, pdfAvailableOffline: pdfReady, hasLocalDrafts: drafts,
                                                   offlineManuscriptSource: hasManuscript ? record.paper.directory : nil,
                                                   isProtected: drafts || record.paper.isLocal || !recoverable), lastAccess: accessed)
    }

    static func touchCache(_ paperID: String, root: URL) {
        try? Data().write(to: cacheFolder(paperID, root: root).appendingPathComponent("last-access"), options: .atomic)
    }

    static func cache(_ paper: LibraryPaper, root: URL, selection: URL? = nil, onProgress: (@Sendable (Double) async -> Void)? = nil) async throws -> PreparedPaper {
        try Task.checkCancellation()
        let stepCount = Double(max(1, paper.markdowns.count + (paper.pdf == nil ? 0 : 1) + 1))
        var completed = 0.0
        await onProgress?(0)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let target = cacheFolder(paper.id, root: root)
        let previousPDF = cached(paper.id, root: root)?.pdf.map { "pdfs/" + $0.lastPathComponent }
        var chapterStamp: ChapterStamp?
        if paper.chapterSource != nil, let old = try? Data(contentsOf: target.appendingPathComponent("offline.json")) {
            chapterStamp = (try? JSONDecoder().decode(CachedRecord.self, from: old))?.chapterStamp
        }
        let staging = root.appendingPathComponent(".staging-" + UUID().uuidString, isDirectory: true)
        // A generation may have produced a new local draft in this package. Keep it on refresh.
        if fm.fileExists(atPath: target.path) { try fm.copyItem(at: target, to: staging) }
        else { try fm.createDirectory(at: staging, withIntermediateDirectories: true) }
        defer { try? fm.removeItem(at: staging) }
        var pdfRelative: String?
        var warnings: [String] = []
        if let pdf = paper.pdf {
            pdfRelative = "pdfs/" + pdf.lastPathComponent
            let destination = staging.appendingPathComponent(pdfRelative!)
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            do {
                if let source = paper.chapterSource {
                    guard pdf.lastPathComponent == source.outputName, isInside(destination, staging) else {
                        throw ReaderError.message("章节副本的目标位置无效。")
                    }
                    chapterStamp = try await sliceChapter(paper, source: source, selection: selection, destination: destination, previous: chapterStamp)
                } else { try await read(pdf).write(to: destination) }
            }
            catch {
                guard isUnavailable(error) else { throw error }
                if let source = paper.chapterSource, chapterStamp?.source != source {
                    throw ReaderError.message("图书尚未下载或章节页码已更改，请联网后重试。")
                }
                warnings.append("PDF 未取得最新副本：\(pdf.lastPathComponent)")
                if !fm.fileExists(atPath: destination.path) {
                    pdfRelative = previousPDF.flatMap { fm.fileExists(atPath: staging.appendingPathComponent($0).path) ? $0 : nil }
                }
            }
        }
        if paper.pdf != nil { completed += 1; await onProgress?(completed / stepCount) }
        var markdowns: [String] = []
        var copied: Set<String> = []
        for markdown in paper.markdowns {
            let data: Data
            do { data = try await read(markdown) }
            catch {
                guard isUnavailable(error) else { throw error }
                warnings.append("阅读稿未取得最新副本：\(markdown.lastPathComponent)")
                continue
            }
            guard let text = String(data: data, encoding: .utf8) else { throw ReaderError.message("阅读稿不是 UTF-8：\(markdown.lastPathComponent)") }
            try validateLocalImages(text, sourceDirectory: paper.directory, paperID: paper.id)
            let portable = portableMarkdown(text, sourceDirectory: paper.directory, paperID: paper.id)
            for asset in portable.images where !copied.contains(asset.destination) {
                let destination = staging.appendingPathComponent(asset.destination)
                try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                do {
                    try await read(paper.directory.appendingPathComponent(asset.source)).write(to: destination)
                    copied.insert(asset.destination)
                } catch {
                    guard isUnavailable(error) else { throw error }
                    warnings.append("配图未缓存：\(asset.source)")
                }
            }
            let cachedMarkdown = staging.appendingPathComponent(markdown.lastPathComponent)
            try portable.text.write(to: cachedMarkdown, atomically: true, encoding: .utf8)
            try await copyReviewReport(from: markdown, original: data, rendered: portable.text,
                                       to: cachedMarkdown, paperID: paper.id)
            markdowns.append(markdown.lastPathComponent)
            completed += 1; await onProgress?(completed / stepCount)
        }
        for name in ["meta.json", "citation.bib", "summary.json", "claims.json"] {
            let source = paper.directory.appendingPathComponent(name)
            guard fm.fileExists(atPath: source.path) else { continue }
            do { try await read(source).write(to: staging.appendingPathComponent(name), options: .atomic) }
            catch {
                if error is CancellationError { throw error }
                guard isUnavailable(error) else { throw error }
                warnings.append("文件未取得最新副本：" + name)
            }
        }
        try Task.checkCancellation()
        let localDrafts = (try fm.contentsOfDirectory(atPath: staging.path)).filter { $0.lowercased().hasPrefix("bilingual") && $0.lowercased().hasSuffix(".md") }
        markdowns = Array(Set(markdowns + localDrafts)).sorted()
        guard pdfRelative != nil || !markdowns.isEmpty else { throw ReaderError.message("这篇文献没有可下载的 PDF 或阅读稿。" + warnings.joined(separator: "；")) }
        let record = CachedRecord(paper: paper, pdf: pdfRelative, markdowns: markdowns, cachedAt: Date(),
            warnings: Array(Set(warnings)).sorted(), multiplePDFs: multipleSources(paper, offline: staging), chapterStamp: chapterStamp)
        try JSONEncoder().encode(record).write(to: staging.appendingPathComponent("offline.json"), options: .atomic)
        var excluded = URLResourceValues(); excluded.isExcludedFromBackup = true
        var stageURL = staging; try? stageURL.setResourceValues(excluded)
        if fm.fileExists(atPath: target.path) {
            _ = try fm.replaceItemAt(target, withItemAt: staging)
        } else { try fm.moveItem(at: staging, to: target) }
        guard let result = cached(paper.id, root: root) else { throw ReaderError.message("离线副本校验失败。") }
        await onProgress?(1)
        return result
    }

    /// Capture input identity on the file lane. The staged bytes must still match
    /// this digest before publication; an externally edited selection is retried.
    static func importPDFHashes(_ urls: [URL]) async throws -> [URL: String] {
        var result: [URL: String] = [:]
        for source in urls where source.pathExtension.lowercased() == "pdf" {
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            try await materialize(source)
            result[source] = try await PDFHashCache.shared.sha256(source)
        }
        return result
    }

    /// Called inside the import transaction, before any new paper directory is created.
    /// Cloud file sizes are metadata: only equal-size candidates need their contents downloaded.
    static func duplicatePDF(in urls: [URL], among papers: [LibraryPaper],
                             offlineRoot: URL? = nil, hashes: PDFHashCache = .shared) async throws -> LibraryPaper? {
        for source in urls where source.pathExtension.lowercased() == "pdf" {
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            try await materialize(source)
            let sourceSize = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize
            let digest = try await hashes.sha256(source)
            func matches(_ candidate: URL, paper: LibraryPaper) async throws -> Bool {
                try Task.checkCancellation()
                let size: Int?
                do { size = try candidate.resourceValues(forKeys: [.fileSizeKey]).fileSize }
                catch let error as CocoaError where error.code == .fileReadNoSuchFile { return false }
                if let sourceSize, let size, size != sourceSize { return false }
                do {
                    try await materialize(candidate)
                    guard try await hashes.sha256(candidate) == digest else { return false }
                    guard try await hashes.sha256(source) == digest else {
                        throw ReaderError.message("所选 PDF 在核对期间发生变化，请重新加入。")
                    }
                    return true
                } catch is CancellationError { throw CancellationError() }
                catch {
                    throw ReaderError.message("无法核对「\(paper.title)」的 PDF 是否已加入：" + error.localizedDescription)
                }
            }
            let ordered = papers.sorted {
                $0.isLocal != $1.isLocal ? $0.isLocal : $0.id < $1.id
            }
            for paper in ordered {
                var seen: Set<URL> = []
                // A healthy offline copy must be usable even when its source directory
                // is no longer authorized. Do not enumerate that directory first.
                let cachedPDF = offlineRoot.flatMap { cached(paper.id, root: $0)?.pdf }
                for candidate in [cachedPDF, paper.chapterSource == nil ? paper.pdf : nil].compactMap({ $0 }) {
                    guard seen.insert(candidate.standardizedFileURL).inserted else { continue }
                    if try await matches(candidate, paper: paper) { return paper }
                }
                let versionsFolder = paper.directory.appendingPathComponent("pdfs", isDirectory: true)
                guard fm.fileExists(atPath: versionsFolder.path) else { continue }
                let versions = try fm.contentsOfDirectory(at: versionsFolder, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles])
                    .filter { $0.pathExtension.lowercased() == "pdf" && isInside($0, paper.directory) }
                    .sorted { $0.lastPathComponent < $1.lastPathComponent }
                for candidate in versions {
                    guard seen.insert(candidate.standardizedFileURL).inserted else { continue }
                    if try await matches(candidate, paper: paper) { return paper }
                }
            }
        }
        return nil
    }

    @discardableResult
    static func importGroup(_ urls: [URL], root: URL, expectedPDFHashes: [URL: String] = [:]) async throws -> String {
        let id = "local_" + UUID().uuidString.lowercased()
        let stage = root.appendingPathComponent(".import-" + id, isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stage) }
        var title = urls.first?.deletingPathExtension().lastPathComponent ?? "导入文献"
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let data = try await read(url)
            if url.pathExtension.lowercased() == "pdf" {
                if let expected = expectedPDFHashes[url],
                   SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() != expected {
                    throw ReaderError.message("所选 PDF 在核对期间发生变化，请重新加入。")
                }
                let pdfs = stage.appendingPathComponent("pdfs", isDirectory: true)
                try fm.createDirectory(at: pdfs, withIntermediateDirectories: true)
                try data.write(to: pdfs.appendingPathComponent(url.lastPathComponent), options: .withoutOverwriting)
            } else {
                guard let text = String(data: data, encoding: .utf8) else { throw ReaderError.message("导入的 Markdown 不是 UTF-8。") }
                if let heading = text.split(separator: "\n").first(where: { $0.hasPrefix("# ") }) { title = String(heading.dropFirst(2)) }
                try validateLocalImages(text, sourceDirectory: url.deletingLastPathComponent(), paperID: id)
                let portable = portableMarkdown(text, sourceDirectory: url.deletingLastPathComponent(), paperID: id)
                for asset in portable.images {
                    let destination = stage.appendingPathComponent(asset.destination)
                    if fm.fileExists(atPath: destination.path) { continue }
                    try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                    do { try await read(url.deletingLastPathComponent().appendingPathComponent(asset.source)).write(to: destination) }
                    catch { throw ReaderError.message("无法导入 Markdown 配图 \(asset.source)。请先用桌面导出工具将论文及图片整理到共享 papers 文件夹，再授权该文件夹。") }
                }
                let filename = "bilingual_imported_" + UUID().uuidString.lowercased() + ".md"
                let importedMarkdown = stage.appendingPathComponent(filename)
                try portable.text.write(to: importedMarkdown, atomically: true, encoding: .utf8)
                try await copyReviewReport(from: url, original: data, rendered: portable.text,
                                           to: importedMarkdown, paperID: id)
            }
        }
        let metadata: [String: Any] = ["title": title, "authors": "", "year": "", "type": "article"]
        try JSONSerialization.data(withJSONObject: metadata, options: [.prettyPrinted, .sortedKeys]).write(to: stage.appendingPathComponent("meta.json"))
        try fm.moveItem(at: stage, to: root.appendingPathComponent(id, isDirectory: true))
        return id
    }

    static func publicationName(existing: [String], date: Date = Date(), identifier: String = UUID().uuidString.lowercased()) throws -> String {
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmssSSS'Z'"
        formatter.isLenient = false
        let maximum = existing.filter { $0.lowercased().hasPrefix("bilingual") && $0.lowercased().hasSuffix(".md") }.sorted().last
        var stem = maximum.map { String($0.dropLast(3)) } ?? "bilingual_en_zh"
        let suffixPattern = try! NSRegularExpression(pattern: #"_mobile_(\d{8}T\d{9}Z)_[A-Za-z0-9-]+"#)
        let ns = stem as NSString
        let matches = suffixPattern.matches(in: stem, range: NSRange(location: 0, length: ns.length))
        var timestamp = date
        if let greatestTime = matches.compactMap({ formatter.date(from: ns.substring(with: $0.range(at: 1))) }).max(), timestamp <= greatestTime {
            timestamp = greatestTime.addingTimeInterval(0.002)
        }
        if let first = matches.first { stem = ns.substring(to: first.range.location) }
        guard identifier.range(of: "^[A-Za-z0-9-]{1,64}$", options: .regularExpression) != nil else { throw ReaderError.message("生成版本的标识不合法。") }
        var name = stem + "_mobile_" + formatter.string(from: timestamp) + "_" + identifier + ".md"
        // Handles millisecond formatting/clock rollback while keeping a fixed-length basename.
        if let maximum, name <= maximum {
            timestamp = timestamp.addingTimeInterval(0.002)
            name = stem + "_mobile_" + formatter.string(from: timestamp) + "_" + identifier + ".md"
        }
        guard name.utf8.count <= 240 else { throw ReaderError.message("现有阅读稿文件名过长，无法安全追加新版本。请在桌面整理版本名后再发布。") }
        guard maximum.map({ name > $0 }) ?? true else { throw ReaderError.message("无法创建排序正确的新版本，请在桌面检查现有阅读稿名称。") }
        return name
    }

    static func publish(_ markdown: URL, paper: LibraryPaper) async throws -> URL {
        let source = markdown.deletingLastPathComponent()
        let data = try await read(markdown)
        guard let text = String(data: data, encoding: .utf8), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ReaderError.message("生成的阅读稿为空或不是 UTF-8。") }
        try validateLocalImages(text, sourceDirectory: source, paperID: paper.id)
        let files = try fm.contentsOfDirectory(atPath: paper.directory.path)
        let name = try publicationName(existing: files)
        let token = UUID().uuidString.lowercased()
        let assetName = "bilingual_assets_mobile_" + token
        let portable = portableMarkdown(text, sourceDirectory: source, paperID: paper.id, assetPrefix: assetName)
        let staging = paper.directory.appendingPathComponent(".mobile-staging-" + token, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        var copied: Set<String> = []
        for asset in portable.images where !copied.contains(asset.destination) {
            let destination = staging.appendingPathComponent(asset.destination)
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try await read(source.appendingPathComponent(asset.source)).write(to: destination)
            copied.insert(asset.destination)
        }
        try portable.text.write(to: staging.appendingPathComponent(name), atomically: true, encoding: .utf8)
        let stagedReport = staging.appendingPathComponent(name + ".review.json")
        try await copyReviewReport(from: markdown, original: data, rendered: portable.text,
                                   to: staging.appendingPathComponent(name), paperID: paper.id)
        let target = paper.directory.appendingPathComponent(name)
        var coordinatedError: NSError?
        var operationError: Error?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: paper.directory, options: [], error: &coordinatedError) { directory in
            let finalAssets = directory.appendingPathComponent(assetName)
            let finalReport = directory.appendingPathComponent(name + ".review.json")
            var movedAssets = false
            var movedReport = false
            do {
                if !copied.isEmpty { try fm.moveItem(at: staging.appendingPathComponent(assetName), to: finalAssets); movedAssets = true }
                if fm.fileExists(atPath: stagedReport.path) { try fm.moveItem(at: stagedReport, to: finalReport); movedReport = true }
                // moveItem fails if another writer owns this name; it never replaces a prior revision.
                try fm.moveItem(at: staging.appendingPathComponent(name), to: directory.appendingPathComponent(name))
            } catch {
                operationError = error
                if movedAssets { try? fm.removeItem(at: finalAssets) }
                if movedReport { try? fm.removeItem(at: finalReport) }
            }
        }
        if let coordinatedError { throw coordinatedError }
        if let operationError { throw operationError }
        return target
    }

    /// Preserve the report only when it belongs to these exact source bytes. URL
    /// portability is a deterministic representation change, not a new review.
    private static func copyReviewReport(from source: URL, original: Data, rendered: String,
                                         to destination: URL, paperID: String) async throws {
        let target = destination.appendingPathExtension("review.json")
        let report = source.appendingPathExtension("review.json")
        // Refreshing a manuscript must never retain a report from different bytes.
        if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
        guard fm.fileExists(atPath: report.path), isInside(report, source.deletingLastPathComponent()) else { return }
        let raw: Data
        do { raw = try await read(report) }
        catch { if isUnavailable(error) { return }; throw error }
        let digest: (Data) -> String = { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }
        guard var object = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
              object["version"] as? Int == 2,
              object["markdownDigest"] as? String == digest(original) else { return }
        object["markdownDigest"] = digest(Data(rendered.utf8))
        object["paperID"] = paperID
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            .write(to: target, options: .atomic)
    }
}
