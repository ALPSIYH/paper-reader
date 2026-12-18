import Foundation
import PDFKit

/// The chapter links use the existing chapter resolver. The user's PDF folder
/// stays read-only. A repeated import must resolve to the same identities.
enum BookIntake {
    struct Chapter: Equatable {
        let first: Int, last: Int, title: String
    }
    static func parse(_ input: String, pages: Int) throws -> [Chapter] {
        var chapters: [Chapter] = []
        for (i, line) in input.split(whereSeparator: \.isNewline).enumerated() {
            let values = line.split(maxSplits:1, whereSeparator:\.isWhitespace)
            let bounds = values.first?.split(separator:"-", omittingEmptySubsequences:false) ?? []
            guard values.count == 2, bounds.count == 2, let a = Int(bounds[0]), let b = Int(bounds[1]),
                  a > (chapters.last?.last ?? 0), a <= b, b <= pages, b-a < 400, !PLPy.isBlank(String(values[1])) else {
                throw ApiError(400, "第 \(i+1) 行的页码或标题无效。请按 PDF 实际页码填写，每章不超过 400 页，且不能重叠。")
            }
            chapters.append(Chapter(first:a, last:b, title:PLPy.strip(String(values[1]))))
        }
        guard !chapters.isEmpty, chapters.count < 2000 else { throw ApiError(400, "请填写章节范围和标题。") }
        return chapters
    }
    static func proposed(_ doc: PDFDocument) -> String {
        var labels: [Int:String] = [:]
        func collect(_ node: PDFOutline, depth: Int) {
            guard depth < 5, labels.count < 2000 else { return }
            for k in 0..<min(2000,node.numberOfChildren) {
                guard let child = node.child(at:k) else { continue }
                if let p = child.destination?.page, let raw = child.label, !raw.isEmpty {
                    let index = doc.index(for:p)
                    if index < doc.pageCount { labels[index+1] = RP.collapse(raw) }
                }
                if node.numberOfChildren < 2 || child.destination == nil { collect(child, depth:depth+1) }
            }
        }
        if let tree = doc.outlineRoot { collect(tree, depth:0) }
        if labels.count < 2, let pattern = try? NSRegularExpression(pattern:#"(?m)^(.{3,120}?)(?:\.{2,}|\s{2,})\s*(\d{1,4})\s*$"#) {
            // TOC numbers are printed page numbers. Map them through PDF page
            // labels when available and ask the reader to confirm every range.
            var pageLabels: [String:Int] = [:]
            for i in 0..<doc.pageCount { if let label = doc.page(at:i)?.label { pageLabels[label] = i+1 } }
            for i in 0..<min(doc.pageCount, 16) {
                let s = doc.page(at:i)?.string ?? ""
                guard s.range(of:#"(?i)\bcontents\b|目\s*[录錄]"#, options:.regularExpression) != nil else { continue }
                let ns = s as NSString
                for hit in pattern.matches(in:s, range:NSRange(location:0,length:ns.length)) {
                    let printed = ns.substring(with:hit.range(at:2))
                    guard let n = pageLabels[printed] ?? Int(printed), n > 0 && n <= doc.pageCount else { continue }
                    labels[n] = PLPy.strip(ns.substring(with:hit.range(at:1)))
                }
                if labels.count > 1 { break }
            }
        }
        let starts = labels.keys.sorted()
        return starts.enumerated().map { i,n in
            let last = i+1 == starts.count ? doc.pageCount : starts[i+1]-1
            return "\(n)-\(last) \(labels[n] ?? "")"
        }.joined(separator:"\n")
    }

    static func apply(_ app: CoreApp, _ body: PJ) throws -> [String: Any] {
        guard let folder = FolderLibrary.folder(app), let path = body.get("path").string, !path.isEmpty else {
            throw ApiError(409,"请先在设置里选择普通 PDF 文件夹并重启，再从该文件夹选择整本书。")
        }
        let pdf = URL(fileURLWithPath:path).standardizedFileURL
        let root = URL(fileURLWithPath:folder, isDirectory:true).standardizedFileURL
        guard pdf.path.hasPrefix(root.path+"/"), pdf.resolvingSymlinksInPath().path.hasPrefix(root.resolvingSymlinksInPath().path+"/"),
              pdf.pathExtension.lowercased() == "pdf", let doc = PDFDocument(url:pdf), !doc.isLocked, doc.pageCount > 0 else {
            throw ApiError(409,"请从当前 PDF 文件夹里选择可读取的图书。")
        }
        let stamp = try NativePDF.hash(pdf)
        guard let raw = body.get("chapters").string else { return ["pages":doc.pageCount,"chapters":proposed(doc),"sha256":stamp] }
        guard body.get("sha256").string == stamp else { throw ApiError(409,"确认期间原书发生了变化，请重新选书。") }
        let chapters = try parse(raw,pages:doc.pageCount)
        let id = FolderLibrary.paperId(String(pdf.path.dropFirst(root.path.count+1)))
        let lib = PaperDocs(app:app).lib
        guard lib.root == FolderLibrary.shadowRoot(app,folder) else { throw ApiError(409, "书库已经更改，请重启后重试。") }
        try FolderLibrary.checkPreviewWrite(app, root: lib.root)
        _ = FolderLibrary.sync(app,folder:folder)
        let dir = URL(fileURLWithPath:lib.root).appendingPathComponent("papers")
        let count = try install(dir:dir, book:id, chapters:chapters, digest:stamp)
        _ = lib.index(force:true)
        return ["book":id, "chapters":count]
    }

    static let lock = NSLock()
    static func install(dir: URL, book: String, chapters: [Chapter], digest: String) throws -> Int {
        lock.lock(); defer { lock.unlock() }
        let fm = FileManager.default
        let parent = dir.appendingPathComponent(book).appendingPathComponent("meta.json")
        let before = try Data(contentsOf:parent)
        guard var meta = try JSONSerialization.jsonObject(with:before) as? [String:Any],
              let title = meta["title"] as? String else { throw ApiError(409, "无法读取图书题录。") }
        let signature = DocsPy.sha1Hex(chapters.map { "\($0.first)-\($0.last) \($0.title)" }.joined(separator:"\n"))
        if let previous = meta["chapter_plan"] as? String, previous != signature || meta["book_sha256"] as? String != digest {
            throw ApiError(409, "这本书已有不同的章节安排，已保留原记录。")
        }
        let work = dir.appendingPathComponent(".chapter-\(UUID().uuidString)",isDirectory:true)
        try fm.createDirectory(at:work, withIntermediateDirectories:false)
        defer { try? fm.removeItem(at:work) }
        var added: [URL] = []
        do {
            for (i,ch) in chapters.enumerated() {
                let id = "ch_" + String(DocsPy.sha1Hex("\(book)/\(ch.first)-\(ch.last)").prefix(20))
                let target = dir.appendingPathComponent(id)
                if fm.fileExists(atPath:target.path) {
                    let old = try JSONSerialization.jsonObject(with:Data(contentsOf:target.appendingPathComponent("meta.json"))) as? [String:Any]
                    guard old?["chapter_plan"] as? String == signature, old?["book_sha256"] as? String == digest else { throw ApiError(409, "检测到已有章节，已停止写入。") }
                    continue
                }
                let record: [String:Any] = ["type":"book_chapter", "title":ch.title, "book_title":title, "parent_book_id":book, "chapter_idx":i,
                    "page_start_in_book":ch.first,"page_end_in_book":ch.last,"paper_id":id,"chapter_plan":signature,"book_sha256":digest,
                    "authors":meta["authors"] ?? [],"year":meta["year"] ?? NSNull()]
                let temp = work.appendingPathComponent(id)
                try fm.createDirectory(at:temp, withIntermediateDirectories:false)
                try JSONSerialization.data(withJSONObject:record,options:[.sortedKeys]).write(to:temp.appendingPathComponent("meta.json"),options:.atomic)
                try fm.moveItem(at:temp,to:target)
                added.append(target)
            }
            if meta["chapter_plan"] == nil {
                meta["type"] = "book"; meta["book_sha256"] = digest; meta["chapter_plan"] = signature
                try before.write(to:parent.deletingLastPathComponent().appendingPathComponent(".original-\(UUID().uuidString).json"), options:.withoutOverwriting)
                try JSONSerialization.data(withJSONObject:meta,options:[.sortedKeys]).write(to:parent,options:.atomic)
            }
            return chapters.count
        } catch {
            for url in added { try? fm.moveItem(at:url, to:dir.appendingPathComponent(".incomplete-"+UUID().uuidString)) }
            throw error
        }
    }
}
