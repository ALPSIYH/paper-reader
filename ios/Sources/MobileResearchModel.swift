import Foundation
import SwiftUI
import ReaderCore
import ReaderSync

typealias ResearchFeed = ResearchCatalog.Feed
typealias ResearchCandidate = ResearchCatalog.Candidate

enum ResearchKind: String, CaseIterable, Identifiable {
    case project, topic, list
    var id: String { rawValue }
    var title: String {
        switch self { case .project: return "项目"; case .topic: return "主题"; case .list: return "清单" }
    }
    var symbol: String {
        switch self { case .project: return "briefcase"; case .topic: return "number"; case .list: return "list.bullet" }
    }
}

enum ResearchJSON {
    static func string<T: Encodable>(_ v: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(v), as: UTF8.self)
    }
    static func decode<T: Decodable>(_ value: String?, as: T.Type) -> T? {
        guard let value else { return nil }
        return try? JSONDecoder().decode(T.self, from: Data(value.utf8))
    }
}

struct ResearchCitation: Decodable {
    let paper_id: String, text: String
    let page: Int?, quote: String?
}
struct ResearchCell: Decodable {
    let value: String?, quote: String?, error: String?, page: Int?, verified: Bool?, source: String?
}
extension SyncColumn {
    var title: String { made["name"]?.string ?? "" }
    var question: String { made["question"]?.string ?? "" }
    func content(_ id: String) -> SyncObject? { cells.first { $0.uid == SyncID.paper(id) }?.val }
    func cell(_ id: String) -> ResearchCell? {
        ResearchJSON.decode(content(id)?["j"]?.string, as: ResearchCell.self)
    }
}
extension LibraryPaper {
    var researchTitle: String { titleZH.isEmpty ? title : titleZH }
    var byline: String { [authors,year,journal].filter { !$0.isEmpty }.joined(separator: " · ") }
    func matchesResearch(_ term: String) -> Bool {
        term.isEmpty || ([title,titleZH,authors,journal,year,id] + tags + methodTags).joined(separator: " ").localizedCaseInsensitiveContains(term)
    }
}

/// Compile the Mac's saved library filters once per selection, outside the paper loop.
/// A field absent from the mobile index must not silently broaden a research set.
struct ResearchRule {
    private var term = "", book = "", role = "", roleProject = ""
    private var groups = [String: Set<String>]()
    private var requireAll = Set<String>(), flags = Set<String>()
    private(set) var any = false
    private(set) var limitation: String?
    var active: Bool {
        limitation != nil || !term.isEmpty || !book.isEmpty || !role.isEmpty || !groups.isEmpty || !flags.isEmpty
    }

    init(_ raw: String?) {
        guard let raw, !raw.isEmpty else { return }
        guard let rule = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String:Any],
              rule["q"] == nil || rule["q"] is String,
              rule["filters"] == nil || rule["filters"] is [String:Any] else {
            limitation = "无法读取自动纳入条件，仅显示手动加入的文献。"
            return
        }
        term = rule["q"] as? String ?? ""
        for (key, value) in rule["filters"] as? [String:Any] ?? [:] {
            let items = value as? [Any] ?? [value]
            let values = Set(items.map { String(describing: $0).researchTrim }.filter { !$0.isEmpty })
            guard !values.isEmpty else { continue }
            switch key {
            case "any" where CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID():
                any = (value as? Bool) == true
            case "all": requireAll = values
            case "book" where value is String: book = value as? String ?? ""
            case "role" where value is String: role = value as? String ?? ""
            case "flags" where values.isSubset(of: ["pdf", "bilingual", "no_bilingual"]):
                flags = values
            case "tags", "methods", "method_tags", "attributes", "attribute_tags",
                 "years", "year", "type", "types", "journal", "journals", "projects":
                groups[key] = values
            default:
                limitation = "部分自动纳入条件需要在 Mac 上查看。这里只显示手动加入的文献。"
                return
            }
        }
        if !role.isEmpty {
            guard let projects = groups["projects"], projects.count == 1, let name = projects.first else {
                limitation = "项目角色需要限定到一个项目。这里只显示手动加入的文献。"
                return
            }
            roleProject = name
            groups.removeValue(forKey:"projects")
        }
    }

    func matches(_ paper: LibraryPaper) -> Bool {
        guard active, limitation == nil, !paper.isLocal,
              book.isEmpty || paper.id == book || paper.parentBookID == book,
              role.isEmpty || paper.projectRoles?[roleProject] == role,
              paper.matchesResearch(term) else { return false }
        // Text and book delimit the candidate set even when groups are alternatives.
        if !flags.isEmpty {
            let hit = (!flags.contains("pdf") || paper.pdf != nil)
                && (!flags.contains("bilingual") || paper.hasManuscript)
                && (!flags.contains("no_bilingual") || !paper.hasManuscript)
            if hit == any { return hit }
        }
        for (key, wanted) in groups {
            let have: [String]
            switch key {
            case "tags": have = paper.tags
            case "methods", "method_tags": have = paper.methodTags
            case "attributes", "attribute_tags": have = paper.attributeTags
            case "years", "year": have = [paper.year]
            case "type", "types": have = [paper.type.isEmpty ? "untyped" : paper.type]
            case "journal", "journals": have = [paper.journal]
            case "projects": have = paper.collections
            default: return false
            }
            let hit = requireAll.contains(key) ? wanted.isSubset(of: have) : !wanted.isDisjoint(with: have)
            if hit == any { return hit }
        }
        return !any || (groups.isEmpty && flags.isEmpty)
    }
    func scopeNotice(in papers: [LibraryPaper]) -> String? {
        if let limitation { return limitation }
        if !role.isEmpty, papers.contains(where: { !$0.isLocal && $0.collections.contains(roleProject) && $0.projectRoles == nil }) {
            return "部分文献缺少项目角色，自动纳入的篇数可能少于 Mac。"
        }
        return nil
    }
}

struct ResearchItem {
    var kind: ResearchKind = .list
    var note = "", journal = "", status = "idea", topics = [String]()
    var attrs = [String:SyncObject](), review: SyncObject?
    var columns = [SyncColumn](), entries = [ResearchCatalog.Entry]()
    var rule: String? { attrs["rule"]?["j"]?.string }
    var own: String { ResearchCatalog.personal(note, reviewed: review != nil) }
    var body: String { ResearchCatalog.reviewBody(review?["text"]?.string ?? "") }
    var citations: [ResearchCitation] { ResearchJSON.decode(review?["sources"]?.string, as: [ResearchCitation].self) ?? [] }
    var reviewed: [String] { ResearchJSON.decode(review?["paper_ids"]?.string, as: [String].self) ?? [] }
    var statusName: String { ResearchCatalog.statuses.first { $0.key == status }?.label ?? "" }
    var conditions: [String:Any] {
        guard let rule else { return [:] }
        return (try? JSONSerialization.jsonObject(with: Data(rule.utf8)) as? [String:Any]) ?? [:]
    }
    var query: String { conditions["q"] as? String ?? "" }
    var selectionRule: ResearchRule { ResearchRule(rule) }
    func papers(in list: ReaderCollection, library: [LibraryPaper]) -> [LibraryPaper] {
        let map = Dictionary(library.map { ($0.id, $0) }, uniquingKeysWith: { a,_ in a })
        var result = list.items.compactMap { map[$0] }
        let filter = selectionRule
        guard filter.active, filter.limitation == nil else { return result }
        let manual = Set(list.items)
        result += library.filter { !manual.contains($0.id) && filter.matches($0) }
        return result
    }
    init() {}
    init(_ state: SyncListState, store: SyncStore) throws {
        for key in ["kind","note","review","rule"] + state.attrs.map({ "attr." + $0 }) { attrs[key] = state.field(key) }
        kind = ResearchKind(rawValue: attrs["kind"]?["v"]?.string ?? "") ?? .list
        note = attrs["note"]?["text"]?.string ?? ""
        review = attrs["review"]
        status = ResearchJSON.decode(attrs["attr.status"]?["j"]?.string, as: String.self) ?? "idea"
        journal = ResearchJSON.decode(attrs["attr.journal"]?["j"]?.string, as: String.self) ?? ""
        topics = ResearchJSON.decode(attrs["attr.topics"]?["j"]?.string, as: [String].self) ?? []
        if kind != .list || review != nil {
            columns = try state.columns()
            entries = try ResearchCatalog.sortedLogs(state, store:store)
        }
    }
}

extension ResearchCandidate {
    var decision: String { value["state"]?.string ?? "new" }
    var byline: String { [authors, year > 0 ? String(year) : "", journal].filter { !$0.isEmpty }.joined(separator:" · ") }
    var link: URL? {
        for path in [oa,url,doi.isEmpty ? "" : "https://doi.org/" + doi] {
            if let url = URL(string:path), let scheme = url.scheme?.lowercased(), ["https","http"].contains(scheme), url.host != nil { return url }
        }
        return nil
    }
}

enum InboxFolder: String, CaseIterable, Identifiable {
    case new, wanted, later, waiting, history, ignored, fetched, archived
    var id: String { rawValue }
    var title: String {
        switch self {
        case .new: return "待筛"
        case .wanted: return "想读"
        case .later: return "稍后"
        case .waiting: return "等摘要"
        case .ignored: return "已略过"
        case .fetched: return "取回记录"
        case .history: return "全部历史"
        case .archived: return "仅存档"
        }
    }
    var icon: String {
        switch self {
        case .new: return "tray"
        case .wanted: return "bookmark"
        case .later: return "clock"
        case .waiting: return "hourglass"
        case .ignored: return "archivebox"
        case .fetched: return "arrow.down.doc"
        case .history: return "clock.arrow.circlepath"
        case .archived: return "tray.full"
        }
    }
}

enum InboxAvailability: String, CaseIterable, Identifiable {
    case all = "全部资料", abstract = "有摘要", missing = "缺摘要", bilingual = "双语摘要", filled = "后补摘要"
    case unavailable = "未提供摘要", repeated = "跨日收录", flagged = "待核对", notes = "有笔记", conflict = "两端有分歧"
    var id: String { rawValue }
    func accepts(_ row: ResearchCandidate) -> Bool {
        switch self {
        case .all: return true
        case .abstract: return !row.abstract.isEmpty
        case .missing: return row.abstract.isEmpty && row.extra != "unavailable"
        case .bilingual: return !row.abstract.isEmpty && !row.abstractZh.isEmpty
        case .filled: return row.extra == "filled"
        case .unavailable: return row.extra == "unavailable"
        case .repeated: return row.days.count > 1
        case .flagged: return row.extra == "check"
        case .notes: return !row.note.isEmpty
        case .conflict: return row.conflict
        }
    }
}

struct InboxFilter: Equatable {
    var folder = InboxFolder.new
    var availability = InboxAvailability.all
    var source = "", journal = "", search = "", month = "", day = ""

    var restricts: Bool {
        availability != .all || !source.isEmpty || !journal.isEmpty || !search.researchTrim.isEmpty || !month.isEmpty || !day.isEmpty
    }
    var defaultQueue: Bool { folder == .new && !restricts }
    func matches(_ row: ResearchCandidate) -> Bool {
        (folder == .history || row.decision == folder.rawValue)
        && availability.accepts(row)
        && (source.isEmpty || row.sources.contains(source))
        && (journal.isEmpty || row.journal == journal)
        && (day.isEmpty || row.days.contains(day))
        && (month.isEmpty || row.days.contains { $0.hasPrefix(month) })
    }
    func results(in data: ResearchSnapshot) -> [ResearchCandidate] {
        let query = Self.canonical(search)
        if query.hasPrefix("10."), query.contains("/") {
            let exact = data.candidates.filter { Self.canonical($0.doi) == query && matches($0) }
            if !exact.isEmpty { return exact }
        }
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        return data.candidates.filter { row in
            guard matches(row) else { return false }
            if terms.isEmpty { return true }
            let text = [row.title, row.titleZh, row.doi, row.authors, row.journal, row.note].joined(separator:" ")
            return terms.allSatisfy { text.localizedStandardContains($0) }
        }
    }
    static func canonical(_ doi: String) -> String {
        let value = doi.researchTrim.lowercased()
        for prefix in ["https://doi.org/", "http://doi.org/", "https://dx.doi.org/", "http://dx.doi.org/", "doi:"] where value.hasPrefix(prefix) {
            return String(value.dropFirst(prefix.count)).researchTrim
        }
        return value
    }
}

/// A session holds the order of the articles at entry. New arrivals cannot
/// displace the current paper. Eligibility is checked again before moving.
struct InboxQueue: Identifiable, Hashable {
    var id: String
    var ids: [String]
    init(_ first: ResearchCandidate, rows: [ResearchCandidate]) {
        id = first.id; ids = rows.map(\.id)
    }
    func next(_ from: String, forward: Bool, in data: ResearchSnapshot, filter: InboxFilter?) -> String? {
        guard let current = ids.firstIndex(of:from) else { return nil }
        let step = forward ? 1 : -1
        var i = current + step
        while ids.indices.contains(i) {
            if let row = data.candidate(ids[i]), filter?.matches(row) != false { return row.id }
            i += step
        }
        return nil
    }
}

/// Do not infer that a matching title is the same work, or that a private
/// import is part of the shared library. Ambiguous DOIs remain candidates.
struct InboxLibrary {
    private var byDOI = [String:LibraryPaper]()
    private var byID = [String:LibraryPaper]()
    private var downloads = [String:String]()
    private static func key(_ device: String) -> String { "reader.inbox.pdf." + device }
    static func remember(_ paper: LibraryPaper, for row: ResearchCandidate, device: String) {
        let key = Self.key(device)
        var downloads = UserDefaults.standard.dictionary(forKey:key) as? [String:String] ?? [:]
        downloads[row.id] = paper.id
        UserDefaults.standard.set(downloads,forKey:key)
    }
    init(_ papers: [LibraryPaper]) {
        if let engine = MobileIntelligence.researchEngine {
            downloads = UserDefaults.standard.dictionary(forKey:Self.key(engine.device)) as? [String:String] ?? [:]
            let ids = Set(downloads.values)
            for paper in papers where ids.contains(paper.id) { byID[paper.id] = paper }
        }
        var repeated = Set<String>()
        for paper in papers where !paper.isLocal && !MobileSyncLink.isImportID(paper.id) {
            let doi = InboxFilter.canonical(paper.doi ?? "")
            guard doi.hasPrefix("10."),doi.contains("/") else { continue }
            if byDOI[doi] != nil { repeated.insert(doi) }
            byDOI[doi] = paper
        }
        for key in repeated { byDOI.removeValue(forKey:key) }
    }
    func match(_ row: ResearchCandidate) -> LibraryPaper? {
        byDOI[InboxFilter.canonical(row.doi)] ?? downloads[row.id].flatMap { byID[$0] }
    }
}

struct ResearchSnapshot {
    var info = [String: ResearchItem](), feeds = [ResearchFeed](), candidates = [ResearchCandidate]()
    var cursor = ""
    private(set) var days = [String]()
    private(set) var journals = [String]()
    private(set) var monthly = [String:Int]()
    private(set) var daily = [String:Int]()
    private var positions = [String:Int]()
    func candidate(_ id: String) -> ResearchCandidate? {
        guard let i = positions[id],candidates.indices.contains(i) else { return nil }
        return candidates[i]
    }
    mutating func replace(_ candidate: ResearchCandidate) {
        if let i = positions[candidate.id],candidates[i].days == candidate.days,candidates[i].journal == candidate.journal {
            candidates[i] = candidate
            return
        }
        if let i = positions[candidate.id] { candidates[i] = candidate }
        else { candidates.append(candidate) }
        indexInbox(archiveDays:days)
    }
    mutating func indexInbox(archiveDays: [String]) {
        var dates = Set(archiveDays)
        var titles = Set<String>()
        positions.removeAll(keepingCapacity:true)
        monthly.removeAll(keepingCapacity:true)
        daily.removeAll(keepingCapacity:true)
        candidates.sort {
            if $0.seen != $1.seen { return $0.seen > $1.seen }
            if $0.abstract.isEmpty != $1.abstract.isEmpty { return !$0.abstract.isEmpty }
            return $0.id < $1.id
        }
        for (i,row) in candidates.enumerated() {
            positions[row.id] = i
            if !row.journal.isEmpty { titles.insert(row.journal) }
            let hits = Set(row.days)
            for day in hits { daily[day, default:0] += 1 }
            for month in Set(hits.map { String($0.prefix(7)) }) { monthly[month,default:0] += 1 }
            dates.formUnion(hits)
        }
        journals = titles.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        days = dates.sorted(by:>)
    }

    init() {}
    init(_ store: SyncStore, cached: [ResearchCandidate]) throws {
        let view = try SyncView(store)
        for item in try store.items(c: "list",f: "kind") {
            let id = item.record.key.k, state = try SyncMerge.listState(id, in: view)
            if state.exists { info[id] = try ResearchItem(state, store: store) }
        }
        for item in try store.items(c:"feed", f:"made") {
            let id = item.record.key.k
            if try store.get(SyncKey("feed",id,"is"))?.val["on"]?.int != 0, let f = ResearchFeed(id:id, payload:item.record.val) { feeds.append(f) }
        }
        feeds.sort { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
        candidates = try ResearchCatalog.candidates(store, feeds:feeds, cached:cached)
        cursor = try ResearchCatalog.cursor(store)
        indexInbox(archiveDays:try ResearchCatalog.archiveDays(store))
    }
}

enum ResearchManuscript {
    // Only materialize an existing bilingual draft. No PDF, personal annotation,
    // or newly paid conversion is needed to prepare a quote.
    static func excerpt(_ paper: LibraryPaper, library: URL?, cache: URL, limit: Int) async -> ResearchCatalog.Excerpt? {
        guard !paper.isLocal, !MobileSyncLink.isImportID(paper.id) else { return nil }
        var files = [(url:URL,root:URL)]()
        let local = LibraryFiles.cacheFolder(paper.id,root:cache)
        if LibraryFiles.isInside(local,cache),
           let file = LibraryFiles.cached(paper.id,root:cache)?.latestMarkdown {
            files.append((file,local))
        }
        if let library, LibraryFiles.isInside(paper.directory,library), paper.directory.lastPathComponent == paper.id,
           let file = paper.latestMarkdown {
            files.append((file,paper.directory))
        }
        files.sort { $0.url.lastPathComponent > $1.url.lastPathComponent }
        for (file,root) in files {
            guard !Task.isCancelled, file.lastPathComponent.lowercased().hasPrefix("bilingual"), file.pathExtension.lowercased() == "md",
                  LibraryFiles.isInside(file,root) else { continue }
            do {
                try await LibraryFiles.materialize(file)
                let text = try LibraryFiles.coordinated(file) { url -> String in
                    guard LibraryFiles.isInside(url,root) else { return "" }
                    let handle = try FileHandle(forReadingFrom:url)
                    defer { try? handle.close() }
                    let bytes = try handle.read(upToCount:limit*5) ?? Data()
                    return String(String(decoding:bytes,as:UTF8.self).researchTrim.prefix(limit))
                }
                if !text.isEmpty { return ResearchCatalog.Excerpt(id:paper.id,title:paper.title,byline:paper.byline,text:text) }
            } catch {}
        }
        return nil
    }
}
