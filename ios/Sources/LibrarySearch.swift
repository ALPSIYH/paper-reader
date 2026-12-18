import Foundation

enum LibrarySearch {
    /// Search a value snapshot off the main actor. SwiftUI cancels the previous
    /// task on each keystroke, or when the visible library changes.
    struct TitleQuery: Equatable, Sendable {
        enum Scope: Sendable { case catalog, plan }
        let text: String
        let scope: Scope
        let papers: [LibraryPaper]
        let locale = Locale.current

        struct Page: Sendable {
            let request: TitleQuery
            let matches: [LibraryPaper]
        }

        @concurrent func search() async -> Page? {
            var matches: [LibraryPaper] = []
            for paper in papers {
                guard !Task.isCancelled else { return nil }
                let found: Bool
                switch scope {
                case .catalog:
                    found = paper.title.localizedCaseInsensitiveContains(text)
                        || paper.titleZH.localizedCaseInsensitiveContains(text)
                        || paper.authors.localizedCaseInsensitiveContains(text)
                        || paper.journal.localizedCaseInsensitiveContains(text)
                case .plan:
                    found = [paper.title, paper.titleZH, paper.authors].joined(separator: " ").localizedStandardContains(text)
                }
                if found { matches.append(paper) }
            }
            return Page(request: self, matches: matches)
        }
    }

    enum MatchMode: String, CaseIterable { case or, and }
    struct Filter: Equatable {
        var query = ""
        var tags: Set<String> = []
        var methods: Set<String> = []
        var attributes: Set<String> = []
        var jcrs: Set<String> = []
        var tagMode: MatchMode = .or
        var methodMode: MatchMode = .or
        var attributeMode: MatchMode = .or
        var jcrMode: MatchMode = .or
        var year = ""
        var type = ""
        var journal = ""
        var collection = ""
    }
    struct Facets {
        var tags: [String] = []
        var methods: [String] = []
        var attributes: [String] = []
        var jcrs: [String] = []
        var years: [String] = []
        var types: [String] = []
        var journals: [String] = []
        var collections: [String] = []
    }
    static func folded(_ value: String) -> String {
        value.precomposedStringWithCompatibilityMapping.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
    static func apply(_ papers: [LibraryPaper], filter: Filter) -> [LibraryPaper] {
        let terms = folded(filter.query).split(whereSeparator: { $0.isWhitespace }).map(String.init)
        func group(_ values: [String], _ selected: Set<String>, _ mode: MatchMode) -> Bool {
            selected.isEmpty || (mode == .and ? selected.isSubset(of: Set(values)) : !selected.isDisjoint(with: values))
        }
        return papers.filter { p in
            guard filter.year.isEmpty || p.year == filter.year,
                  filter.type.isEmpty || p.type == filter.type,
                  filter.journal.isEmpty || p.journal == filter.journal,
                  filter.collection.isEmpty || p.collections.contains(filter.collection),
                  group(p.tags, filter.tags, filter.tagMode), group(p.methodTags, filter.methods, filter.methodMode),
                  group(p.attributeTags, filter.attributes, filter.attributeMode), group(p.jcrTags, filter.jcrs, filter.jcrMode) else { return false }
            if terms.isEmpty { return true }
            let haystack = folded(([p.id, p.title, p.titleZH, p.authors, p.year, p.type, p.journal] + p.tags + p.methodTags + p.attributeTags + p.jcrTags + p.collections).joined(separator: " "))
            return terms.allSatisfy { haystack.contains($0) }
        }
    }
    static func facets(_ papers: [LibraryPaper]) -> Facets {
        func unique(_ values: [String]) -> [String] {
            Array(Set(values.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }))
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        }
        return Facets(tags: unique(papers.flatMap(\.tags)), methods: unique(papers.flatMap(\.methodTags)),
                      attributes: unique(papers.flatMap(\.attributeTags)), jcrs: unique(papers.flatMap(\.jcrTags)),
                      years: Array(unique(papers.map(\.year)).reversed()), types: unique(papers.map(\.type)),
                      journals: unique(papers.map(\.journal)), collections: unique(papers.flatMap(\.collections)))
    }
}
