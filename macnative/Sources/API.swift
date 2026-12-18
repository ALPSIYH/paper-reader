import Foundation
import struct ReaderCore.LibraryRuleSummary

// URL 只作为进程内路由的标识，不建立本地网络连接。
struct API {
    static let base = URL(string: "https://reader.invalid/")!

    static func url(_ path: String, _ query: [String: String] = [:]) -> URL {
        var c = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { c.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) } }
        return c.url!
    }

    // 清单载荷只用元数据；不要为了画侧栏逐篇读取历史稿及其源文件。
    // 按响应契约选择，正文/detail/open 等其他请求的 URL 保持原样。
    private static func payloadQuery<T>(_ type: T.Type, _ path: String, _ method: String, _ query: [String: String] = [:]) -> [String: String] {
        var out = query
        if type == PlaylistsPayload.self || (method == "GET" && path == "imports")
            || (method == "POST" && path == "playlists/unlisted/clear") { out["summary"] = "1" }
        return out
    }

    static func fetch(_ req: URLRequest) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        return try await Core.send(req)
    }
    static func lines(_ req: URLRequest) async throws -> AsyncThrowingStream<String, Error> {
        Core.lines(req)
    }
    static func upload(_ req: URLRequest, _ data: Data) async throws -> (Data, URLResponse) {
        try await Core.send(req, body: data)
    }
    static func resource(_ path: String, _ query: [String: String] = [:]) -> URL? {
        let parts = path.split(separator: "?", maxSplits: 1).map(String.init)
        var q = query
        if parts.count > 1 { for i in URLComponents(string: "?" + parts[1])?.queryItems ?? [] { q[i.name] = i.value ?? "" } }
        return Core.resource(parts.first ?? path, q)
    }
    static func data(_ path: String, _ query: [String: String] = [:]) async throws -> Data {
        let (d, r) = try await fetch(URLRequest(url: url(path, query)))
        guard let h = r as? HTTPURLResponse, h.statusCode == 200 else {
            throw APIError.http((r as? HTTPURLResponse)?.statusCode ?? 0, String(data: d, encoding: .utf8) ?? "")
        }
        return d
    }

    static func get<T: Decodable>(_ type: T.Type, _ path: String, _ query: [String: String] = [:]) async throws -> T {
        try JSONDecoder().decode(T.self, from: try await data(path, payloadQuery(type, path, "GET", query)))
    }

    static func send<T: Decodable>(_ type: T.Type, _ method: String, _ path: String, body: [String: Any] = [:]) async throws -> T {
        var req = URLRequest(url: url(path, payloadQuery(type, path, method)))
        req.httpMethod = method
        req.setValue("1", forHTTPHeaderField: "X-Reader")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if method != "DELETE" { req.httpBody = try JSONSerialization.data(withJSONObject: body) }
        let (d, r) = try await fetch(req)
        guard let h = r as? HTTPURLResponse, (200..<300).contains(h.statusCode) else {
            throw APIError.http((r as? HTTPURLResponse)?.statusCode ?? 0, String(data: d, encoding: .utf8) ?? "")
        }
        return try JSONDecoder().decode(T.self, from: d)
    }
    static func post<T: Decodable>(_ type: T.Type, _ path: String, body: [String: Any] = [:]) async throws -> T {
        try await send(type, "POST", path, body: body)
    }

    static func openPaper<T: Decodable>(_ type: T.Type, paperID: String) async throws -> T {
        try await post(type, "paperlib/papers/\(paperID)/open")
    }
}

// 字段不固定的回应：整个当成字典拿
struct Raw: Decodable {
    let value: [String: Any]
    init(from d: Decoder) throws { value = (try d.singleValueContainer().decode(JSONValue.self).any as? [String: Any]) ?? [:] }
}
indirect enum JSONValue: Decodable {
    case null, bool(Bool), num(Double), str(String), arr([JSONValue]), obj([String: JSONValue])
    init(from d: Decoder) throws {
        let c = try d.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Double.self) { self = .num(v) }
        else if let v = try? c.decode(String.self) { self = .str(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .arr(v) }
        else { self = .obj(try c.decode([String: JSONValue].self)) }
    }
    var any: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let v): return v
        case .num(let v): return v == v.rounded() && abs(v) < 1e15 ? Int(v) as Any : v
        case .str(let v): return v
        case .arr(let v): return v.map { $0.any }
        case .obj(let v): return v.mapValues { $0.any }
        }
    }
}

enum APIError: LocalizedError {
    case http(Int, String)
    var errorDescription: String? {
        switch self {
        case .http(let code, let body):
            if let o = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any], let e = o["error"] as? String { return e }
            return "操作失败（\(code)）"
        }
    }
}

// ----- 数据 -----
struct Paper: Decodable, Identifiable, Hashable {
    let id: String
    let title: String
    let title_zh: String?
    let authors: String?
    let journal: String?
    let source_line: String?     // 内核按类型给的出处一行（期刊名／出版社／《书名》第 N 章）
    let year: Int?
    let has_pdf: Bool?
    let has_summary: Bool?
    let has_bilingual: Bool?
    let doc_id: String?
    let read_state: String?
    let progress: Int?
    var tags: [String]? = nil
    var projects: [String]? = nil
    var type: String? = nil
    var snippet: String? = nil     // 搜索命中的片段（要了才有），命中的字用 [[ ]] 括着
    var chapters: Int? = nil       // 书：库里有几章
    var chapters_done: Int? = nil  // 书：读完了几章

    var authorShort: String {
        let names = (authors ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let last = names.map { $0.split(separator: " ").last.map(String.init) ?? $0 }
        switch last.count {
        case 0: return ""
        case 1: return last[0]
        case 2: return "\(last[0]) & \(last[1])"
        default: return "\(last[0]) 等"
        }
    }
}

struct PaperPage: Decodable { let total: Int; let items: [Paper]; var flags: [String: Int]? = nil }      // flags：这次结果里各有多少篇有 PDF、全文、速读稿……
struct Facets: Decodable {
    struct Item: Decodable, Hashable { let value: String; let count: Int?; let label: String? }
    struct Box: Decodable { let types: [Item]?; let years: [Item]?; var tags: [Item]? = nil; var methods: [Item]? = nil; var projects: [Item]? = nil }
    let facets: Box?
}
struct CiteHit: Decodable, Identifiable, Hashable {
    let paper_id: String; let title: String?; let authors: String?; let year: Int?; let journal: String?; let source_line: String?; let page: Int?; let quote: String?
    var id: String { paper_id + String(page ?? 0) }
}
struct CiteList: Decodable { let items: [CiteHit]; let note: String? }
struct ExportText: Decodable { let text: String }

struct Playlist: Decodable, Identifiable, Hashable {
    let id: String
    let name: String          // 合成写法「分组｜名称」：左栏、窗口标题、菜单、对话框用
    let count: Int
    let items: [String]
    // 名称的三个字段（D63）。旧服务不回这三样时：整个 name 当名称
    var group: String? = nil
    var title: String? = nil
    var en: String? = nil
    var grp: String { group ?? "" }
    var nm: String { (title?.isEmpty == false ? title : nil) ?? name }
    var english: String { en ?? "" }
}
// GET /playlists 与各个改清单的接口都回这一份（改清单的接口把它放在 playlists 键底下）
struct PlaylistsPayload: Decodable {
    let playlists: [Playlist]
    let unlisted: [String]?
    let archived: [String]?
    let docs: [String: DocInfo]?
    let playlist: Playlist?       // 新建、改动某一份清单时，服务器另外回这一份

    private struct Inner: Decodable { let playlists: [Playlist]; let unlisted: [String]?; let archived: [String]?; let docs: [String: DocInfo]? }
    private enum Keys: String, CodingKey { case playlists, unlisted, archived, docs, playlist }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: Keys.self)
        playlist = try? c.decodeIfPresent(Playlist.self, forKey: .playlist)
        if let inner = try? c.decode(Inner.self, forKey: .playlists) {
            playlists = inner.playlists; unlisted = inner.unlisted; archived = inner.archived; docs = inner.docs
        } else {
            playlists = try c.decode([Playlist].self, forKey: .playlists)
            unlisted = try c.decodeIfPresent([String].self, forKey: .unlisted)
            archived = try c.decodeIfPresent([String].self, forKey: .archived)
            docs = try c.decodeIfPresent([String: DocInfo].self, forKey: .docs)
        }
    }
}

struct DocInfo: Decodable, Identifiable, Hashable {
    let id: String
    let title: String
    let read_state: String?
    let progress: Int?
    let last_view: String?
    let last_pos: Int?
    var read_at: String? = nil      // 上次阅读的时间
    let read_mode: String?
    let lang: String?
    let bilingual: Bool?
    let heard: [[Int]]?           // 听过的区块范围 [[起, 迄]…]
    var voice: String? = nil      // 这篇的朗读声音
    struct Sections: Decodable, Hashable { let empirical: [String]?; var headings: [String]? = nil; var parts: [String]? = nil }     // parts 与 headings 一一对应：各节属于哪个部分
    let sections: Sections?
    struct Has: Decodable, Hashable { let pdf: Bool?; let bilingual: Bool?; let summary: Bool? }
    struct Biblio: Decodable, Hashable { let title: String?; let authors: String?; let year: Int?; let source_line: String? }
    struct PaperRef: Decodable, Hashable { let id: String?; let title_zh: String?; let has: Has?; let biblio: Biblio? }
    struct Meta: Decodable, Hashable { let authors: [String]?; let year: String?; let journal: String? }
    struct PDFInfo: Decodable, Hashable { let available: Bool?; let known: Bool?; let redo: Bool?; let original_only: Bool? }
    let paper: PaperRef?
    let meta: Meta?
    let pdf: PDFInfo?

    // 题录以书库为准：连到书库条目的，题名、作者、年份、出处都取书库的；阅读稿文件开头的只在没连上时用
    private func lib(_ s: String?) -> String? { s.flatMap { $0.isEmpty ? nil : $0 } }
    var titleMain: String { lib(paper?.biblio?.title) ?? title.components(separatedBy: "｜").first ?? title }
    var titleZh: String? { if let z = lib(paper?.title_zh) { return z }; let p = title.components(separatedBy: "｜"); return p.count > 1 ? p[1] : nil }
    var sourceLine: String? { lib(paper?.biblio?.title) != nil ? paper?.biblio?.source_line : meta?.journal }
    var byline: String {
        let fromLib = lib(paper?.biblio?.title) != nil
        let names = fromLib ? (paper?.biblio?.authors ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } : (meta?.authors ?? [])
        let last = names.map { $0.split(separator: " ").last.map(String.init) ?? $0 }
        let who: String
        switch last.count {
        case 0: who = ""
        case 1: who = last[0]
        case 2: who = "\(last[0]) & \(last[1])"
        default: who = "\(last[0]) 等"
        }
        let year = fromLib ? (paper?.biblio?.year).flatMap { $0 > 0 ? String($0) : nil } ?? "" : (meta?.year ?? "")
        return [who, year].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

struct DocResult: Decodable { let doc: DocInfo }

struct Note: Decodable, Identifiable, Hashable {
    struct Anchor: Decodable, Hashable { let b: Int?; let t: String?; let s: String?; let moved: String? }      // moved：阅读稿重做后没对上（lost 找不到那一段；changed 高亮的字在新译文里没有了）
    let id: String
    let kind: String?
    let model: String?
    let text: String
    let anchor: Anchor?
    let sec: String?
    let created_at: String?
    var isHighlight: Bool { kind == "me" && model == "highlight" }
}
struct NoteList: Decodable { let notes: [Note] }
struct NoteResult: Decodable { let note: Note }

struct OpenResult: Decodable { let doc: DocInfo }

// 一篇的题录（GET paperlib/papers/{id}）
struct PaperMeta: Decodable {
    struct Has: Decodable { let pdf: Bool?; let fulltext: Bool?; let bilingual: Bool?; let summary: Bool?; let claims: Bool?; let notes: Bool? }
    struct Abstract: Decodable { let en: String?; let zh: String? }
    let id: String
    let title: String?; let title_zh: String?; let authors: String?; let journal: String?; let source_line: String?; let year: Int?
    let volume: String?; let issue: String?; let pages: String?; let doi: String?
    let type: String?; let type_label: String?
    let tags: [String]?; let method_tags: [String]?; let projects: [String]?
    var project_roles: [String: String]? = nil       // 这篇在各项目里的角色（A5）
    let has: Has?
    let abstract: Abstract?
    // 书与章节（K4）：书带各章；章节带所属的书和同一本书的各章
    struct Chapter: Decodable, Identifiable { let id: String; let title: String?; let title_zh: String?; let idx: Int?; let doc_id: String?; let read_state: String?; let progress: Int?; let has_bilingual: Bool?; let has_pdf: Bool? }
    struct Book: Decodable { let id: String; let title: String?; let title_zh: String? }
    var chapters: [Chapter]? = nil
    var chapters_done: Int? = nil
    var book: Book? = nil
}

// 集合（L1）：清单加用法（list 清单｜topic 主题｜project 项目）、圈定条件、属性、说明页
// 项目总览（U3）里的一行
struct ProjectRow: Decodable, Identifiable, Hashable {
    let id: String; let name: String; let total: Int?
    let status: String; let status_label: String; let journal: String
    let topics: [CollectionInfo.TopicRef]; let last_log: CollectionInfo.LogEntry?; let log_count: Int?
}
struct ProjectsOut: Decodable { let statuses: [CollectionInfo.Status]; let projects: [ProjectRow] }

struct CollectionInfo: Decodable, Identifiable, Hashable {
    typealias Rule = LibraryRuleSummary
    struct Entry: Decodable, Hashable { let date: String?; let text: String? }
    struct Attrs: Decodable, Hashable { let status: String?; let journal: String?; let log: [Entry]?; var aliases: [String]? = nil; var group: String? = nil; var topics: [String]? = nil }
    // 项目（U1）：状态、目标期刊、挂的主题、带日期的记录（只在单个集合的详情里有）；主题带挂了它的项目
    struct Status: Decodable, Hashable { let key: String; let label: String; var count: Int? = nil }
    struct TopicRef: Decodable, Hashable, Identifiable { let id: String; let name: String; var total: Int? = nil; var missing: Bool? = nil }
    struct LogEntry: Decodable, Hashable { let index: Int; let date: String; let text: String }
    struct Project: Decodable, Hashable { let status: String; let status_label: String; let journal: String; let topics: [TopicRef]; let log: [LogEntry]; var statuses: [Status]? = nil }
    struct ProjectRef: Decodable, Hashable, Identifiable { let id: String; let name: String; let status_label: String? }
    var project: Project? = nil; var projects: [ProjectRef]? = nil
    var status_label: String? = nil
    // 说明里的链接（L9；只在单个集合的详情里有）
    struct Link: Decodable, Hashable { let text: String; let type: String; let id: String?; let name: String? }
    var links: [Link]? = nil
    // 说明分成三段（有综述记录时才有）、合并好的关联表（只在详情里有）、成员里不在当前书库的篇数
    struct NoteParts: Decodable, Hashable { let review: String; let sources: String; let own: String }
    struct Relation: Decodable, Hashable, Identifiable { let id: String; let name: String; var kind: String? = nil; let relation: String; var shared: Int? = nil; var roles: [String]? = nil; var status_label: String? = nil }
    var note_parts: NoteParts? = nil; var relations: [Relation]? = nil; var not_in_library: Int? = nil
    // 总览里才有：说明的开头、搜索命中的片段
    var excerpt: String? = nil; var snippet: String? = nil
    let id: String; let name: String; let kind: String
    let rule: Rule?; let attrs: Attrs?
    let has_note: Bool?; let manual: Int?; let matched: Int?; let total: Int?
    var note: String? = nil
    var added: [String]? = nil; var unknown: [String]? = nil
    static let kindNames = ["list": "清单", "topic": "主题", "project": "项目"]
    var ruleText: String { rule?.lines.joined(separator: "\n") ?? "" }
}
struct CollectionList: Decodable { let collections: [CollectionInfo] }
struct CollectionOne: Decodable { let collection: CollectionInfo }
struct PaperCollections: Decodable {
    struct One: Decodable, Identifiable, Hashable { let id: String; let name: String; let kind: String; let via: String? }
    let collections: [One]
}
// 引用关系与相关文献（L5、L6）
struct CiteLinks: Decodable { let cited_by: [Paper]; let cites: [Paper] }
struct RelatedPapers: Decodable {
    struct Item: Decodable, Identifiable, Hashable { let id: String; let title: String; let title_zh: String?; let authors: String?; let year: Int?; let doc_id: String?; let shared_refs: Int?; let co_cited: Int? }
    let items: [Item]
}
// 综述（L4）：生成日期、所据文献、出处表、尚未纳入的文献；在做的工作；报价
struct ReviewInfo: Decodable {
    struct Src: Decodable, Identifiable, Hashable {
        let n: Int; let paper_id: String; let title: String; let authors: String?; let year: Int?; let kind: String; let text: String; let page: Int?; let quote: String?
        var id: Int { n }
    }
    struct Stats: Decodable { let sentences: Int?; let unsourced: Int?; let kept_paragraphs: Int? }
    let generated_at: String; let model: String?; let length: String?; let focus: String?; let papers: Int
    let pending: [String]; let removed: Int; let edited: Bool; let stats: Stats?; let sources: [Src]
}
struct WorkInfo: Decodable { let kind: String; let stage: String; let running: Bool; let error: String? }
struct ReviewOut: Decodable { let review: ReviewInfo?; let job: WorkInfo? }
struct ReviewQuote: Decodable {
    let papers: Int; let coverage: [String: Int]; let batches: Int; let calls: Int; let target_chars: Int; let tokens_in: Int; let tokens_out: Int; let cost: Double?; let model: String?
}
// 对照表的自定列（L8）
struct CustomColumn: Decodable, Identifiable, Hashable {
    struct Cell: Decodable, Hashable { let value: String?; let page: Int?; let quote: String?; let verified: Bool?; let error: String? }
    let name: String; let question: String; let cells: [String: Cell]; let missing: Int?
    var id: String { name }
}
struct ColumnsOut: Decodable { let columns: [CustomColumn]; let job: WorkInfo? }
struct ColumnQuote: Decodable {
    let papers: Int; let todo: Int; let with_full_text: Int; let tokens_in: Int; let tokens_out: Int; let cost: Double?; let model: String?
    var calls_text: String { "\(todo) 次（每篇一次）" }
}
enum CostText {
    static func of(_ cost: Double?) -> String {
        guard let n = cost else { return "尚未设置单价，费用按实际用量计" }
        return n < 0.005 ? "估计费用不到 0.01 元" : String(format: "估计费用约 %.2f 元", n)
    }
}
// 对照表（L8）
struct CompareTable: Decodable {
    var columns: [CustomColumn]? = nil
    struct Effect: Decodable, Hashable { let effect_size: String?; let claim: String?; let page: Int? }
    struct Row: Decodable, Identifiable, Hashable {
        let id: String; let title: String; let authors: String?; let year: Int?
        let has_claims: Bool?; let sample_n: [Int]?; let evidence_types: [String]?; let scopes: [String]?; let effects: [Effect]?
    }
    let rows: [Row]
}
struct BatchCitation: Decodable { let text: String; let count: Int; let failed: [String]? }

// 研究项目的层级与角色（A5）、书的索引（A6）
struct ProjectTree: Decodable {
    struct Role: Decodable, Hashable { let role: String; let count: Int }
    struct Project: Decodable, Identifiable, Hashable { let name: String; let description: String?; let count: Int; let roles: [Role]?; var id: String { name } }
    struct Group: Decodable, Identifiable, Hashable { let name: String; let count: Int; let projects: [Project]; var id: String { name } }
    let groups: [Group]
}
struct BookIndex: Decodable {
    struct Book: Decodable, Identifiable, Hashable { let id: String; let title: String; let title_zh: String?; let authors: String?; let year: Int?; let chapters: Int?; let chapters_done: Int? }
    let items: [Book]
}

// 一篇文献的几份 PDF（R4）
struct PDFVersion: Decodable, Identifiable, Hashable {
    let name: String; let size: Int?; let current: Bool?; let label: String?; let source: String?; let date: String?
    var id: String { name }
    var line: String {
        var parts = [name]
        if let s = size, s > 0 { parts.append(String(format: "%.1f MB", Double(s) / 1_000_000)) }
        if let d = date, !d.isEmpty { parts.append(d) }
        if current == true { parts.append("默认") }
        return parts.joined(separator: " · ")
    }
}
struct PDFVersionList: Decodable { let items: [PDFVersion] }

struct Digest: Decodable {
    struct Chapter: Decodable, Hashable { let en: String?; let zh: String?; let body: String? }
    struct Design: Decodable { let data: String?; let method: String? }
    struct Overview: Decodable { let question: String?; let argument: String?; let design: Design?; let findings: [String]?; let contribution: String?; let limits: String? }
    struct Synth: Decodable, Hashable { let label: String?; let items: [String]? }      // 综合要点的一组（核心贡献／关键发现／方法亮点）
    struct Summary: Decodable { let chapters: [Chapter]?; let overview: Overview?; var synthesis: [Synth]? = nil }
    struct Claim: Decodable, Hashable {
        let claim: String?; let page: Int?; let quote: String?
        var evidence_type: String? = nil; var effect_size: String? = nil; var sample_n: Int? = nil; var scope: String? = nil
        static let kinds = ["experiment": "实验", "survey": "问卷调查", "observational": "观察数据", "theory": "理论论证", "qualitative": "质性研究",
                            "simulation": "模拟", "mixed": "混合方法", "meta-analysis": "元分析", "other": "其他"]
        // 证据细节（R3）：证据类型、效应量、样本量各一段；适用范围另起一行
        var facts: [String] {
            var out: [String] = []
            if let e = evidence_type, !e.isEmpty { out.append(Self.kinds[e.lowercased()] ?? e) }
            if let n = sample_n, n > 0 { out.append("样本 " + n.formatted()) }
            if let e = effect_size, !e.isEmpty { out.append("效应量 " + e) }
            return out
        }
    }
    struct Job: Decodable { let state: String?; let pct: Double?; let stage_label: String?; let error: String? }
    let summary: Summary?
    let claims: [Claim]?
    let job: Job?            // 不在书库里的文档：摘要正在生成时的进度
}
