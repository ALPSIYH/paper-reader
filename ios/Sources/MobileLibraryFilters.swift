import Foundation

/// The same six bibliographic groups as the desktop library. Reading status
/// and other limits always narrow the base library or collection.
struct MobileLibraryFilter: Equatable, Sendable {
    enum Field: String, CaseIterable, Identifiable, Sendable {
        case type, years, tags, methods, projects, flags
        case read, flag, rating, journal, attributes, jcr
        var id: String { rawValue }
        var title: String {
            switch self {
            case .type: return "类型"
            case .years: return "年份"
            case .tags: return "标签"
            case .methods: return "研究方法"
            case .projects: return "所属项目"
            case .flags: return "已有内容"
            case .read: return "阅读状态"
            case .flag: return "旗标"
            case .rating: return "等级"
            case .journal: return "期刊"
            case .attributes: return "属性"
            case .jcr: return "JCR"
            }
        }
        var isGroup: Bool { [.type, .years, .tags, .methods, .projects, .flags].contains(self) }
        var allowsMode: Bool { [.tags, .methods, .projects, .attributes, .jcr].contains(self) }
        var isSingle: Bool { [.read, .flag, .rating].contains(self) }
        static let contents = ["pdf", "bilingual", "no_bilingual"]

        func name(_ value: String) -> String {
            switch self {
            case .type: return LibraryTypeLabels.name(for: value)
            case .read: return PaperReadState(rawValue: value)?.title ?? value
            case .flag: return LibraryExperienceStore.flags.first { $0.key == value }?.name ?? value
            case .rating: return String(repeating: "★", count: max(0, min(3, Int(value) ?? 0)))
            case .flags: return ["pdf": "有 PDF", "bilingual": "有阅读稿", "no_bilingual": "没有阅读稿"][value] ?? value
            default: return value
            }
        }

        func values(_ paper: LibraryPaper, _ state: PaperExperience?) -> [String] {
            switch self {
            case .type: return [paper.type.isEmpty ? "untyped" : paper.type]
            case .years: return [paper.year]
            case .tags: return paper.tags
            case .methods: return paper.methodTags
            case .projects: return paper.collections
            case .flags:
                let draft = paper.hasManuscript ? "bilingual" : "no_bilingual"
                return paper.pdf == nil ? [draft] : ["pdf", draft]
            case .read: return [(state?.readState ?? .unread).rawValue]
            case .flag: return state?.flag.map { [$0] } ?? []
            case .rating: return state?.rating.map { [String($0)] } ?? []
            case .journal: return [paper.journal]
            case .attributes: return paper.attributeTags
            case .jcr: return paper.jcrTags
            }
        }
    }

    enum Mode: String, CaseIterable, Sendable { case any = "任一", all = "全部" }
    var groups: Mode = .all
    var sort = "year_desc"
    private(set) var selections: [Field: Set<String>] = [:]
    private var requireAll = Set<Field>()
    var active: Bool { !selections.isEmpty }
    var needsRecords: Bool { selections.keys.contains(where: \.isSingle) }
    var count: Int { selections.values.reduce(0) { $0 + $1.count } }

    func mode(_ field: Field) -> Mode { field == .flags || requireAll.contains(field) ? .all : .any }
    mutating func setMode(_ mode: Mode, for field: Field) {
        guard field.allowsMode else { return }
        if mode == .all { requireAll.insert(field) } else { requireAll.remove(field) }
    }
    mutating func toggle(_ value: String, in field: Field) {
        var values = selections[field] ?? []
        if values.remove(value) == nil {
            if field.isSingle { values.removeAll() }
            if field == .flags && value == "bilingual" { values.remove("no_bilingual") }
            if field == .flags && value == "no_bilingual" { values.remove("bilingual") }
            values.insert(value)
        }
        selections[field] = values.isEmpty ? nil : values
    }
    mutating func clear() { self = .init() }

    /// Input order is stable. Library sort is cached separately, and a
    /// collection must retain its manually arranged order through filtering.
    func matching(_ papers: [LibraryPaper], records: [String: PaperExperience]) -> [LibraryPaper] {
        guard active else { return papers }
        let needsRecords = self.needsRecords
        let rules = selections.map { (field: $0.key, values: $0.value, mode: mode($0.key)) }
        let limits = rules.filter { !$0.field.isGroup }
        let conditions = rules.filter { $0.field.isGroup }
        return papers.filter { paper in
            let state = needsRecords ? records[paper.id] : nil
            func matches(_ rule: (field: Field, values: Set<String>, mode: Mode)) -> Bool {
                let values = rule.field.values(paper, state)
                if rule.mode == .all { return rule.values.allSatisfy { values.contains($0) } }
                return !rule.values.isDisjoint(with: values)
            }
            guard limits.allSatisfy(matches) else { return false }
            return groups == .all || conditions.isEmpty ? conditions.allSatisfy(matches) : conditions.contains(where: matches)
        }
    }

    func subtitle(count: Int) -> String {
        var labels: [String] = []
        for field in Field.allCases {
            guard let values = selections[field], let first = values.first else { continue }
            if values.count == 1 {
                labels.append(field.name(first) + (field == .flag ? "旗标" : ""))
            } else { labels.append(field.title + " \(values.count) 项") }
        }
        if labels.count > 2 { labels = ["已选 \(self.count) 项"] }
        return (labels + ["共 \(count) 篇"]).joined(separator: " · ")
    }

    /// Counts describe the entire base scope so an OR choice can always be
    /// added even if no current match carries that value.
    struct Source: Equatable, Sendable {
        let papers: [LibraryPaper]
        let records: [String: PaperExperience]
        let locale = Locale.current
        struct Choice: Identifiable, Sendable {
            let id: String
            let name: String
            let count: Int
        }
        struct Index: Sendable {
            let source: Source
            let fields: [Field: [Choice]]
        }
        @concurrent func index() async -> Index? {
            var fields: [Field: [Choice]] = [:]
            for field in Field.allCases {
                var counts: [String: Int] = [:]
                for paper in papers {
                    guard !Task.isCancelled else { return nil }
                    let values = field.values(paper, field.isSingle ? records[paper.id] : nil)
                    for value in Set(values) where !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        counts[value, default: 0] += 1
                    }
                }
                let keys: [String]
                switch field {
                case .read: keys = PaperReadState.allCases.map(\.rawValue)
                case .flag: keys = LibraryExperienceStore.flags.map(\.key)
                case .rating: keys = ["1", "2", "3"]
                case .flags: keys = Field.contents
                case .years: keys = counts.keys.sorted(by: >)
                default:
                    keys = counts.keys.sorted {
                        if counts[$0] != counts[$1] { return counts[$0, default: 0] > counts[$1, default: 0] }
                        return $0.localizedStandardCompare($1) == .orderedAscending
                    }
                }
                fields[field] = keys.map { Choice(id: $0, name: field.name($0), count: counts[$0, default: 0]) }
            }
            return Index(source: self, fields: fields)
        }
    }
}
