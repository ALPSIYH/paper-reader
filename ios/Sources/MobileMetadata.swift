import Foundation

extension Notification.Name {
    static let readerOpenLinkedPaper = Notification.Name("PaperReader.openLinkedPaper")
}

/// Only inspect files already on this device. A catalog may contain URLs from an older grant.
/// Reconstruct child paths from the active grant or cache instead of trusting stored absolute paths.
struct MetadataFiles {
    let papers: URL?
    let offline: URL
    let imports: URL

    init(selection: URL?, support: URL = ReaderPaths.support, documents: URL = ReaderPaths.documents) {
        if let selection, let root = try? LibraryFiles.papersDirectory(selection), LibraryFiles.isInside(root, selection) {
            papers = root
        } else { papers = nil }
        offline = support.appendingPathComponent("Offline")
        imports = documents.appendingPathComponent("ImportedPapers")
    }

    func folders(_ paper: LibraryPaper, prepared: URL? = nil) -> [URL] {
        guard !paper.id.contains(".."), !paper.id.contains("/"), !paper.id.isEmpty, paper.id != "." else { return [] }
        var result = [URL]()
        if let root = paper.isLocal ? imports : papers {
            let directory = root.appendingPathComponent(paper.id, isDirectory: true)
            if directory.standardizedFileURL.path == paper.directory.standardizedFileURL.path,
               LibraryFiles.isInside(directory, root) { result.append(directory) }
        }
        let cached = LibraryFiles.cacheFolder(paper.id, root: offline)
        if let prepared, prepared.standardizedFileURL.path == cached.standardizedFileURL.path,
           LibraryFiles.isInside(cached, offline) { result.append(cached) }
        return result
    }

    static func local(_ file: URL, in root: URL) -> Bool {
        LibraryFiles.isInside(file, root) && LibraryFiles.readableLocalFile(file)
    }

    static func read(_ name: String, from folders: [URL], prefix: Int? = nil) -> Data? {
        for folder in folders {
            let url = folder.appendingPathComponent(name)
            guard local(url, in: folder) else { continue }
            let limit = prefix ?? 2_097_152
            let result = try? LibraryFiles.coordinated(url) { file -> Data? in
                guard local(file, in: folder) else { return nil }
                let handle = try FileHandle(forReadingFrom: file)
                defer { try? handle.close() }
                guard let data = try handle.read(upToCount: limit + 1), prefix != nil || data.count <= limit else { return nil }
                return Data(data.prefix(limit))
            }
            if let result { return result }
        }
        return nil
    }

    static func json(_ name: String, from folders: [URL]) -> [String: Any] {
        guard let data = read(name, from: folders) else { return [:] }
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    func record(_ prepared: PreparedPaper, library: [LibraryPaper], digest: URL? = nil) -> MobilePaperRecord {
        let paper = library.first { $0.id == prepared.id && $0.isLocal == prepared.paper.isLocal } ?? prepared.paper
        let roots = folders(paper, prepared: prepared.directory)
        let meta = Self.json("meta.json", from: roots)
        func first(_ keys: String..., fallback: String = "") -> String {
            for key in keys {
                let text = LibraryFiles.textValue(meta[key]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { return text }
            }
            return fallback
        }
        var r = MobilePaperRecord(paper: paper)
        r.paper.title = first("title", "title_en", fallback: paper.title)
        r.paper.titleZH = first("title_zh", fallback: paper.titleZH)
        r.paper.authors = first("authors", fallback: paper.authors)
        r.paper.year = first("year", fallback: paper.year)
        r.paper.journal = first("journal", "venue", fallback: paper.journal)
        r.paper.type = first("type", fallback: paper.type)
        r.doi = Self.doi(first("doi", fallback: paper.doi ?? ""))
        r.publisher = first("publisher", "institution")
        r.book = first("book_title", "booktitle")
        let volume = first("volume"), issue = first("issue", "number"), pages = first("pages")
        r.location = [volume.isEmpty ? nil : "第 \(volume) 卷", issue.isEmpty ? nil : "第 \(issue) 期",
                      pages.isEmpty ? nil : "第 \(pages) 页"].compactMap { $0 }.joined(separator: " · ")
        let tags = paper.libraryTags == nil ? LibraryFiles.subjectTags(meta) : LibraryFiles.stringList(meta["tags"])
        if !tags.isEmpty { r.paper.tags = tags }
        r.paper.parentBookID = meta["parent_book_id"] as? String ?? paper.parentBookID
        r.paper.chapterIndex = Int(first("chapter_idx")) ?? paper.chapterIndex
        r.paper.methodTags = Array(Set(paper.methodTags + LibraryFiles.stringList(meta["method_tags"]))).sorted()
        if paper.projectRoles == nil {
            r.paper.collections = Array(Set(paper.collections + LibraryFiles.stringList(meta["projects"]))).sorted()
        }
        r.roles = paper.projectRoles ?? meta["project_roles"] as? [String: String] ?? [:]
        if !paper.isLocal {
            let parent = r.paper.parentBookID ?? ""
            r.parent = library.first { !$0.isLocal && $0.id == parent && $0.id != paper.id }
            if r.book.isEmpty { r.book = r.parent?.title ?? "" }
            let bookID = parent.isEmpty ? paper.id : parent
            r.chapters = library.filter { !$0.isLocal && $0.parentBookID == bookID && $0.id != bookID }
                .sorted { ($0.chapterIndex ?? Int.max, $0.id) < ($1.chapterIndex ?? Int.max, $1.id) }
        }

        if prepared.pdf != nil { r.files.append("PDF") }
        if !prepared.markdowns.isEmpty { r.files.append("阅读稿") }
        for (file, label) in [("papers_full.json", "全文"), ("summary.json", "速读稿"), ("claims.json", "论断"),
                              ("citations.json", "参考文献"), ("notes.md", "书库笔记")] {
            if roots.contains(where: { Self.local($0.appendingPathComponent(file), in: $0) }) ||
               (file == "summary.json" && digest.map(LibraryFiles.readableLocalFile) == true) { r.files.append(label) }
        }
        if let values = meta["abstract"] as? [String: Any] {
            r.english = LibraryFiles.textValue(values["en"])
            r.chinese = LibraryFiles.textValue(values["zh"] ?? values["zh_cn"] ?? values["cn"])
        } else if let text = meta["abstract"] as? String {
            if Self.isChinese(text) { r.chinese = text } else { r.english = text }
        }
        if r.chinese.isEmpty { r.chinese = first("abstract_zh", "abstract_zh_cn") }
        if r.english.isEmpty { r.english = first("abstract_en") }
        if (r.chinese.isEmpty || r.english.isEmpty), let md = prepared.latestMarkdown,
           let data = Self.read(md.lastPathComponent, from: roots.reversed(), prefix: 65_536) {
            let pair = Self.abstract(in: String(decoding: data, as: UTF8.self))
            if r.chinese.isEmpty { r.chinese = pair.zh }
            if r.english.isEmpty { r.english = pair.en }
        }

        var fields = meta
        for (key, value) in ["title": r.paper.title, "journal": r.paper.journal, "authors": r.paper.authors,
                             "type": r.paper.type, "year": r.paper.year, "doi": r.doi] where first(key).isEmpty {
            fields[key] = value
        }
        let bib = Self.read("citation.bib", from: roots).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let authors = Self.json("summary.json", from: roots)["authors"] as? String ?? ""
        if !r.paper.authors.isEmpty || !r.doi.isEmpty || !bib.isEmpty {
            r.apa = PaperCitationExporter.formatted(id: paper.id, format: "apa", meta: fields, bib: bib, summaryAuthors: authors)
            r.bibtex = PaperCitationExporter.formatted(id: paper.id, format: "bibtex", meta: fields, bib: bib, summaryAuthors: authors)
        }
        func clipped(_ text: String) -> String {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return value.count > 6000 ? String(value.prefix(6000)) + "…" : value
        }
        r.chinese = clipped(r.chinese)
        r.english = clipped(r.english)
        return r
    }

    static func doi(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(
            of: #"^(?:https?://(?:dx\.)?doi\.org/|doi:\s*)"#, with: "", options: [.regularExpression, .caseInsensitive])
    }

    private static func isChinese(_ text: String) -> Bool {
        let chars = text.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }
        return !chars.isEmpty && chars.filter { (0x3400...0x9fff).contains($0.value) }.count * 10 >= chars.count * 3
    }

    /// Match explicit abstract headings only. Do not substitute a generated digest or the introduction.
    static func abstract(in text: String) -> (zh: String, en: String) {
        var inside = false, zh = [String](), en = [String](), lines = [String]()
        func flush() {
            let paragraph = lines.joined(separator: " ")
            lines.removeAll()
            guard !paragraph.isEmpty else { return }
            if isChinese(paragraph) { zh.append(paragraph) } else { en.append(paragraph) }
        }
        let cleaned = text.replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: #"(?s)<!--.*?-->"#, with: "", options: .regularExpression)
        for raw in cleaned.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#") {
                flush()
                let heading = line.trimmingCharacters(in: CharacterSet(charactersIn: "# *:_：")).lowercased()
                inside = heading.components(separatedBy: CharacterSet(charactersIn: "/｜|·")).contains {
                    let label = $0.trimmingCharacters(in: CharacterSet(charactersIn: " *:_：.。"))
                    return label == "abstract" || label == "摘要"
                }
                if !inside && (!zh.isEmpty || !en.isEmpty) { break }
            } else if inside {
                if line.isEmpty { flush() }
                else if !line.hasPrefix("![") && !line.hasPrefix("|") && !line.hasPrefix("~~~") {
                    lines.append(line.trimmingCharacters(in: CharacterSet(charactersIn: "> ")))
                }
            }
        }
        flush()
        if zh.isEmpty && en.isEmpty {
            let paras = cleaned.components(separatedBy: "\n\n").prefix(14)
            for paragraph in paras {
                let value = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
                if let head = value.range(of: #"^(?:\*\*)?abstract(?:\*\*)?[:：.\s]+"#, options: [.regularExpression, .caseInsensitive]),
                   value.count > 300, en.isEmpty {
                    en.append(String(value[head.upperBound...]))
                } else if let head = value.range(of: #"^(?:\*\*)?摘\s*要(?:\*\*)?[:：\s]+"#, options: .regularExpression), zh.isEmpty {
                    zh.append(String(value[head.upperBound...]))
                } else if !en.isEmpty || !zh.isEmpty { break }
            }
        }
        return (zh.joined(separator: "\n\n"), en.joined(separator: "\n\n"))
    }
}

struct MobilePaperRecord {
    var paper: LibraryPaper
    var doi = "", location = "", publisher = "", book = "", english = "", chinese = ""
    var apa = "", bibtex = ""
    var roles = [String: String]()
    var files = [String](), groups = [String]()
    var parent: LibraryPaper?
    var chapters = [LibraryPaper]()
    var doiLink: URL? {
        guard doi.range(of: #"^10\.[0-9]+/\S+$"#, options: .regularExpression) != nil else { return nil }
        return URL(string: "https://doi.org")?.appendingPathComponent(doi)
    }
}

struct MetadataLinks {
    struct Related: Identifiable {
        let paper: LibraryPaper
        let shared: Int
        let together: Int
        var id: String { paper.id }
    }
    var incoming = [LibraryPaper](), outgoing = [LibraryPaper](), related = [Related]()
    var indexed = 0

    /// Follow desktop PaperLibCites' DOI → title/year matching and shared reference + co-citation rank.
    /// Build just the selected paper's slice, only when requested. The phone has no mounted desktop DB.
    static func load(_ record: MobilePaperRecord, library: [LibraryPaper], files: MetadataFiles) throws -> Self {
        guard !record.paper.isLocal else { return Self() }
        let id = record.paper.id
        let others = library.filter { !$0.isLocal && $0.id != id }
        let entries = [record.paper] + others
        let byID = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        func key(_ title: String, _ year: String) -> String? {
            let letters = String(String.UnicodeScalarView(title.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }))
            return letters.count < 12 ? nil : "t:\(letters)|\(Int(year) ?? 0)"
        }
        var dois = [String: String](), titles = [String: String]()
        for p in entries {
            let d = MetadataFiles.doi(p.id == id ? record.doi : p.doi ?? "").lowercased()
            if !d.isEmpty, dois[d] == nil { dois[d] = p.id }
            if let title = key(p.title, p.year), titles[title] == nil { titles[title] = p.id }
        }

        var links = Self(), mine = Set<String>(), shared = [String: Int](), together = [String: Int]()
        for paper in entries where paper.hasCitations != false || paper.id == id {
            try Task.checkCancellation()
            let roots = files.folders(paper)
            let data = MetadataFiles.json("citations.json", from: roots)
            guard let citations = data["citations"] as? [Any] else { continue }
            links.indexed += 1
            var keys = Set<String>(), hits = Set<String>()
            for case let item as [String: Any] in citations {
                let doi = MetadataFiles.doi(item["doi"] as? String ?? "").lowercased()
                let title = key(item["title"] as? String ?? "", LibraryFiles.textValue(item["year"]))
                if let k = doi.isEmpty ? title : doi { keys.insert(k) }
                guard let hit = dois[doi] ?? title.flatMap({ titles[$0] }), hit != paper.id,
                      hits.insert(hit).inserted, let referenced = byID[hit] else { continue }
                if paper.id == id { links.outgoing.append(referenced) }
            }
            if paper.id == id { mine = keys; continue }
            let count = mine.intersection(keys).count
            if count > 0 { shared[paper.id] = count }
            if hits.contains(id) {
                links.incoming.append(paper)
                for hit in hits where hit != id { together[hit, default: 0] += 1 }
            }
        }
        links.incoming.sort { a, b in
            let lhs = Int(a.year) ?? 0, rhs = Int(b.year) ?? 0
            return lhs == rhs ? a.id < b.id : lhs > rhs
        }
        let ranked = Set(shared.keys).union(together.keys).sorted { a, b in
            let lhs = (shared[a] ?? 0) + (together[a] ?? 0), rhs = (shared[b] ?? 0) + (together[b] ?? 0)
            return lhs == rhs ? a < b : lhs > rhs
        }
        links.related = ranked.prefix(12).compactMap { item in
            byID[item].map { Related(paper: $0, shared: shared[item] ?? 0, together: together[item] ?? 0) }
        }
        return links
    }
}

#if READER_APP && canImport(UIKit)
import SwiftUI
import UIKit

struct MobileMetadata: View {
    let prepared: PreparedPaper
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var experience: LibraryExperienceStore
    @EnvironmentObject private var research: MobileResearchStore
    @State private var record: MobilePaperRecord?
    @State private var links: MetadataLinks?
    @State private var showLinks = false
    @State private var copied = false
    private var selection: URL? { library.authorizationExpired ? nil : library.libraryURL }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                if let r = record, r.paper.id == prepared.id {
                    details(r)
                    if !r.chinese.isEmpty || !r.english.isEmpty {
                        card {
                            caption("摘要")
                            if !r.chinese.isEmpty { Text(r.chinese).lineSpacing(5) }
                            if !r.english.isEmpty { Text(r.english).lineSpacing(4) }
                        }.textSelection(.enabled)
                    }
                    classification(r)
                    if r.parent != nil || !r.chapters.isEmpty {
                        card {
                            if let parent = r.parent { caption("所属图书"); linked(parent) }
                            if !r.chapters.isEmpty {
                                DisclosureGroup("书中章节（\(r.chapters.count)）") {
                                    ForEach(r.chapters) { p in linked(p) }
                                }.frame(minHeight: 44)
                            }
                        }
                    }
                    if !r.paper.isLocal { references(r) }
                    card {
                        field("本机已有", r.files.joined(separator: " · "))
                        if !r.paper.isLocal { field("书库 ID", r.paper.id) }
                    }.textSelection(.enabled)
                } else {
                    Text(prepared.paper.title.paperDisplayTitle).font(.title3.bold())
                    ProgressView("读取题录…").padding(.vertical)
                }
            }.padding(16)
        }
        .background(ReaderPalette.paper)
        .accessibilityIdentifier("reader.metadata")
        .task(id: prepared) {
            record = nil
            links = nil
            showLinks = false
            let current = prepared, root = selection, all = library.availablePapers
            let collections = experience.collections.compactMap { list -> (ReaderCollection, ResearchItem)? in
                guard !list.isTemporary, list.id != MobileIntelligence.deskPlanID else { return nil }
                let item = research.item(list.id)
                return item.kind == .list ? nil : (list, item)
            }
            let result = await FileWork().run {
                let digest = ReaderPaths.support.appendingPathComponent("Digests")
                    .appendingPathComponent(ReaderDigest.sha256(current.id)).appendingPathComponent("summary.json")
                var result = MetadataFiles(selection: root).record(current, library: all, digest: digest)
                let p = result.paper
                result.groups = collections.compactMap { list, item in
                    guard !item.papers(in: list, library: [p]).isEmpty else { return nil }
                    return item.kind.title + " · " + list.name
                }
                return result
            }
            if !Task.isCancelled { record = result }
        }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { copied = false }
        }
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.subheadline.weight(.semibold)).foregroundStyle(ReaderPalette.secondary)
    }

    @ViewBuilder private func field(_ label: String, _ value: String) -> some View {
        if !value.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                caption(label)
                Text(value).fixedSize(horizontal: false, vertical: true)
            }.accessibilityElement(children: .combine)
        }
    }

    private func copy(_ text: String) {
        UIPasteboard.general.string = text
        copied = true
    }

    private func details(_ r: MobilePaperRecord) -> some View {
        let p = r.paper
        let kind = LibraryTypeLabels.name(for: p.type)
        let headline = [p.isLocal ? "本机导入" : "", kind == "未分类" ? "" : kind, p.year == "0" ? "" : p.year]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        return card {
            HStack {
                Text(headline.isEmpty ? "题录" : headline).font(.subheadline.bold()).foregroundStyle(ReaderPalette.ink)
                Spacer()
                Menu {
                    Button("复制题名") { copy(p.title.paperDisplayTitle) }
                    if !p.titleZH.isEmpty { Button("复制中文题名") { copy(p.titleZH.paperDisplayTitle) } }
                    if !r.doi.isEmpty { Button("复制 DOI") { copy(r.doi) } }
                    if !r.apa.isEmpty { Button("复制 APA 引用") { copy(r.apa) } }
                    if !r.bibtex.isEmpty { Button("复制 BibTeX") { copy(r.bibtex) } }
                    if !r.chinese.isEmpty { Button("复制中文摘要") { copy(r.chinese) } }
                    if !r.english.isEmpty { Button("复制英文摘要") { copy(r.english) } }
                } label: {
                    Label(copied ? "已复制" : "复制", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.subheadline.weight(.semibold)).frame(minHeight: 44).contentShape(Rectangle())
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                Text(p.title.paperDisplayTitle).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                if !p.titleZH.isEmpty && p.titleZH != p.title {
                    Text(p.titleZH.paperDisplayTitle).foregroundStyle(ReaderPalette.ink)
                }
                if !p.authors.isEmpty { Text(p.authors).foregroundStyle(ReaderPalette.secondary) }
                if !p.journal.isEmpty || !r.book.isEmpty || !r.publisher.isEmpty || !r.location.isEmpty { Divider() }
                field("出处", p.journal)
                if p.journal != r.book { field("书名", r.book) }
                field("出版机构", r.publisher)
                field("卷期页", r.location)
                if let url = r.doiLink {
                    Link(destination: url) {
                        Label(r.doi, systemImage: "arrow.up.right.square").multilineTextAlignment(.leading)
                            .frame(minHeight: 44).contentShape(Rectangle())
                    }.accessibilityLabel("打开 DOI，\(r.doi)")
                } else { field("DOI", r.doi) }
            }.textSelection(.enabled)
        }
    }

    @ViewBuilder private func classification(_ r: MobilePaperRecord) -> some View {
        let p = r.paper
        let groups = r.groups
        let tags = p.tags + p.attributeTags + p.jcrTags
        if !groups.isEmpty || !tags.isEmpty || !p.methodTags.isEmpty || !p.collections.isEmpty || !r.roles.isEmpty {
            card {
                field("标签", tags.joined(separator: " · "))
                field("研究方法", p.methodTags.joined(separator: " · "))
                field("所属项目", p.collections.joined(separator: " · "))
                field("项目角色", r.roles.keys.sorted().map { $0 + " · " + (r.roles[$0] ?? "") }.joined(separator: "\n"))
                field("主题与项目", groups.joined(separator: "\n"))
            }.textSelection(.enabled)
        }
    }

    private func linked(_ p: LibraryPaper, detail: String = "") -> some View {
        let current = p.id == prepared.id
        let status = current ? "本篇" : experience.state(for: p.id).statusText
        let byline = [p.year == "0" ? "" : p.year, status, detail].filter { !$0.isEmpty }.joined(separator: " · ")
        return Button {
            NotificationCenter.default.post(name: .readerOpenLinkedPaper, object: p.id)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(p.researchTitle.paperDisplayTitle).multilineTextAlignment(.leading)
                    if !byline.isEmpty { Text(byline).font(.footnote).foregroundStyle(ReaderPalette.secondary) }
                }
                Spacer()
                if !current { Image(systemName: "chevron.right").font(.footnote) }
            }.padding(.vertical, 6).frame(minHeight: 44).contentShape(Rectangle())
        }.disabled(current)
    }

    private func references(_ r: MobilePaperRecord) -> some View {
        card {
            DisclosureGroup("引用与相关文献", isExpanded: $showLinks) {
                if let links {
                    if !links.incoming.isEmpty {
                        caption("引用本篇（\(links.incoming.count)）")
                        ForEach(links.incoming) { p in linked(p) }
                    }
                    if !links.outgoing.isEmpty {
                        caption("本篇引用（\(links.outgoing.count)）")
                        ForEach(links.outgoing) { p in linked(p) }
                    }
                    if !links.related.isEmpty {
                        caption("相关文献")
                        ForEach(links.related) { item in
                            linked(item.paper, detail: "共同参考 \(item.shared) · 同被引用 \(item.together)")
                        }
                    }
                    if links.incoming.isEmpty && links.outgoing.isEmpty && links.related.isEmpty {
                        Text("本机可用的参考文献中没有找到关联。").font(.callout)
                    }
                    caption("仅检索本机可读的 \(links.indexed) 份参考文献表")
                } else { ProgressView("正在查找库内文献…") }
            }.frame(minHeight: 44)
        }.task(id: showLinks) {
            guard showLinks && links == nil else { return }
            let root = selection, all = library.availablePapers
            let result = try? await FileWork().run {
                try MetadataLinks.load(r, library: all, files: MetadataFiles(selection: root))
            }
            if !Task.isCancelled { links = result }
        }
    }
}
#endif
