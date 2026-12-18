import Foundation

/// The saved rule is shared. Present its scope separately from the groups that can match by OR.
public struct LibraryRuleSummary: Decodable, Hashable, Sendable {
    public let query: String
    public let limits: [String]
    public let groups: [String]
    public let any: Bool
    public var lines: [String] {
        let scope = query.isEmpty ? limits : ["检索「\(query)」"] + limits
        let logic = groups.count > 1 ? [any ? "满足任一组" : "同时满足各组"] : []
        return scope + logic + groups
    }
    private enum Keys: String, CodingKey { case q, filters }
    private enum Filter: String, CodingKey, CaseIterable {
        case book, role, projects, tags, methods, type, years, flags, all, any
    }
    public init(from decoder: Decoder) throws {
        let object = try decoder.container(keyedBy: Keys.self)
        query = (try? object.decode(String.self, forKey: .q)) ?? ""
        let filters = try? object.nestedContainer(keyedBy: Filter.self, forKey: .filters)
        func values(_ key: Filter) -> [String] {
            if let raw = try? filters?.decode([String].self, forKey: key) { return raw.filter { !$0.isEmpty } }
            if let raw = try? filters?.decode([Int].self, forKey: key) { return raw.map(String.init) }
            if let raw = try? filters?.decode(String.self, forKey: key) { return PaperLib.strList(.str(raw)) }
            return []
        }
        let content = ["pdf":"有 PDF", "fulltext":"有全文", "bilingual":"有阅读稿", "no_bilingual":"没有阅读稿",
                       "summary":"有速读稿", "no_summary":"没有速读稿", "claims":"有论断", "notes":"有笔记"]
        let all = values(.all)
        any = (try? filters?.decode(Bool.self, forKey: .any)) ?? false
        var scope = [String](), conditions = [String]()
        let role = values(.role).first
        if let book = values(.book).first { scope.append("图书「\(book)」及其章节") }
        if let role, let project = values(.projects).first { scope.append("在「\(project)」担任「\(role)」") }
        let names: [(Filter, String)] = [(.tags,"标签"),(.methods,"研究方法"),(.projects,"所属项目"),
                                         (.type,"类型"),(.years,"年份"),(.flags,"已有内容")]
        for (key, name) in names {
            if key == .projects && role != nil { continue }
            let items = values(key).map { value in
                switch key {
                case .type: return PaperLib.typeLabel[value] ?? value
                case .flags: return content[value] ?? value
                default: return value
                }
            }
            guard !items.isEmpty else { continue }
            let every = key == .flags || ([.tags, .methods, .projects].contains(key) && all.contains(key.rawValue))
            conditions.append(name + " · " + items.joined(separator: every ? " 且 " : " 或 "))
        }
        groups = conditions
        limits = scope
    }
}
