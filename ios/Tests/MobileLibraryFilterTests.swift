import Foundation

/// Run from ios/ with Models, LibraryTypeLabels, LibraryExperienceStore and MobileLibraryFilters.
@main struct MobileLibraryFilterTests {
    static func main() async throws {
        typealias Filter = MobileLibraryFilter
        let base = URL(fileURLWithPath: "/isolated-demo")
        let papers = (0..<64).map { n -> LibraryPaper in
            let id = String(n)
            func set(_ bit: Int) -> Bool { n & (1 << bit) != 0 }
            return LibraryPaper(id: id, title: "Title \(id)", year: set(1) ? "2025" : "2023",
                                directory: base, pdf: set(5) ? base.appendingPathComponent(id) : nil,
                                markdowns: n % 3 == 0 ? [base] : [],
                                type: set(0) ? "book" : "journal_article", journal: set(5) ? "A" : "B",
                                tags: set(2) ? ["a", "b", "b"] : ["a"], methodTags: set(3) ? ["a", "b"] : ["a"],
                                attributeTags: set(2) ? ["x", "y"] : ["y"], jcrTags: set(3) ? ["SSCI"] : [],
                                collections: set(4) ? ["a", "b"] : ["a"])
        }
        let records: [String: PaperExperience] = ["3": .init(readState: .done, flag: "red", rating: 3),
                                                 "4": .init(readState: .reading, flag: "blue", rating: 2)]
        let keys: [(Filter.Field, String)] = [(.type, "book"), (.years, "2025"), (.tags, "b"),
                                                (.methods, "b"), (.projects, "b"), (.flags, "pdf")]
        var cases = 0
        // Independently enumerate every nonempty and empty combination of the six groups.
        for mask in 0..<64 {
            for mode in Filter.Mode.allCases {
                var filter = Filter()
                filter.groups = mode
                for (bit, key) in keys.enumerated() where mask & (1 << bit) != 0 { filter.toggle(key.1, in: key.0) }
                let expected = (0..<64).filter { mask == 0 || (mode == .all ? $0 & mask == mask : $0 & mask != 0) }
                let result = filter.matching(papers, records: records).map(\.id)
                precondition(result == expected.map(String.init), "wrong membership or ordering \(mode) \(mask)")
                cases += 1
            }
        }
        for mask in 0..<8 {
            var filter = Filter()
            for (index, field) in [Filter.Field.tags, .methods, .projects].enumerated() {
                filter.toggle("a", in: field); filter.toggle("b", in: field)
                filter.setMode(mask & (1 << index) != 0 ? .all : .any, for: field)
            }
            let expected = (0..<64).filter { $0 >> 2 & mask == mask }.map(String.init)
            precondition(filter.matching(papers, records: records).map(\.id) == expected)
            cases += 1
        }
        var filter = Filter()
        filter.toggle("2023", in: .years); filter.toggle("2025", in: .years)
        filter.toggle("book", in: .type); filter.toggle("journal_article", in: .type)
        precondition(filter.matching(papers, records: records) == papers)
        filter.groups = .any
        filter.toggle("red", in: .flag); filter.toggle("done", in: .read); filter.toggle("3", in: .rating)
        precondition(filter.matching(papers, records: records) == [papers[3]])
        filter.toggle("blue", in: .flag)
        precondition(filter.matching(papers, records: records).isEmpty)
        filter.toggle("reading", in: .read); filter.toggle("2", in: .rating)
        precondition(filter.matching(papers, records: records) == [papers[4]])
        precondition(filter.matching([papers[3],papers[2]], records: records).isEmpty)
        filter.clear()
        precondition(!filter.active && filter.groups == .all && filter.mode(.tags) == .any)
        filter.toggle("pdf", in: .flags); filter.toggle("bilingual", in: .flags)
        precondition(filter.matching(papers, records: records) == papers.filter { $0.pdf != nil && !$0.markdowns.isEmpty })
        filter.toggle("no_bilingual", in: .flags)
        precondition(filter.selections[.flags] == ["pdf", "no_bilingual"])
        precondition(filter.matching(papers, records: records) == papers.filter { $0.pdf != nil && $0.markdowns.isEmpty })
        filter.clear(); filter.groups = .any
        filter.toggle("x", in: .attributes); filter.toggle("SSCI", in: .jcr); filter.toggle("A", in: .journal)
        let subset = [papers[44], papers[1], papers[62], papers[20]]
        precondition(filter.matching(subset, records: records) == [papers[44], papers[62]])
        filter.toggle("y", in: .attributes); filter.setMode(.all, for: .attributes)
        precondition(filter.matching(subset, records: records) == [papers[44], papers[62]])
        let input = Filter.Source(papers: papers, records: records)
        guard let index = await input.index() else { fatalError("no index") }
        precondition(index.fields[.tags]?.first { $0.id == "b" }?.count == 32, "duplicate metadata counts once")
        precondition(index.fields[.years]?.map(\.id) == ["2025", "2023"])
        precondition(index.fields[.read]?.first { $0.id == "unread" }?.count == 62)
        precondition(index.fields[.flag]?.first { $0.id == "red" }?.count == 1)
        precondition(index.fields[.type]?.first { $0.id == "book" }?.name == "专著")
        var changed = papers
        changed[0].tags = ["new"]
        precondition(input != Filter.Source(papers: changed, records: records))
        var offline = papers[1]
        precondition(!offline.hasManuscript)
        offline.hasOfflineManuscript = true
        let collection = [offline, papers[0], papers[2]]
        filter.clear()
        filter.toggle("bilingual", in: .flags)
        precondition(filter.matching(collection, records: records) == [offline, papers[0]])
        filter.toggle("no_bilingual", in: .flags)
        precondition(filter.matching(collection, records: records) == [papers[2]])
        let before = Filter.Source(papers: collection, records: records)
        let after = Filter.Source(papers: [papers[1], papers[0], papers[2]], records: records)
        let beforeIndex = await before.index(), afterIndex = await after.index()
        precondition(before != after)
        precondition(beforeIndex?.fields[.flags]?.first { $0.id == "bilingual" }?.count == 2)
        precondition(afterIndex?.fields[.flags]?.first { $0.id == "bilingual" }?.count == 1)
        print("PASS: \(cases) group cases, scope, ordering, opposite choices, counts, metadata refresh and reset")
    }
}
