import Testing
@testable import PaperReaderMac

/// In-memory selections only. No connection to a running library or desktop.
@MainActor struct LibraryFilterTests {
    @Test func combineWithinAndBetween() {
        let store = Store()
        store.libAny = true
        store.matchAll("tags", true)
        store.toggle(\.libTags, "A")
        #expect(store.libFilters()["any"] == nil)
        #expect(store.libFilters()["all"] == nil)
        store.toggle(\.libTags, "B")
        store.toggle(\.libMethods, "survey")
        store.toggle(\.libYears, "2002")
        store.toggle(\.libYears, "2020")
        #expect(store.facetGroupCount == 3)
        #expect(store.selectedFilterCount == 5)
        #expect(store.libFilters()["any"] as? Bool == true)
        #expect(store.libFilters()["all"] as? [String] == ["tags"])
        #expect(store.libFilters()["years"] as? [String] == ["2002","2020"])
        let key = store.libFilterKey
        store.libAny = false
        #expect(key != store.libFilterKey)
        #expect(store.libFilters()["any"] == nil)
        store.matchAll("tags", false)
        #expect(store.libFilters()["all"] == nil)
        #expect(store.libTags == ["A","B"])
    }

    @Test func roleAndSearchStayScoped() {
        let store = Store()
        store.libProjects = ["P"]
        store.libRole = "main"
        store.libAny = true
        store.libCollection = "collection"
        store.query = "search"
        store.libTags = ["A"]
        #expect(store.facetGroupCount == 1)
        #expect(store.libFilters()["any"] == nil)
        store.libMethods = ["M"]
        #expect(store.libFilters()["role"] as? String == "main")
        #expect(store.libFilters()["any"] as? Bool == true)
        #expect(store.currentRule?["q"] as? String == "search")
        store.toggle(\.libProjects, "Q")
        #expect(store.libRole.isEmpty)
        #expect(store.facetGroupCount == 3)
        store.clearAllFilters(keepCollection: true)
        #expect(store.libCollection == "collection")
        #expect(store.query == "search")
        #expect(!store.libAny && store.libFilters().isEmpty && !store.filtered(for: .library))
    }

    @Test func incompatibleContentIsReplaced() {
        let store = Store()
        for value in ["pdf", "bilingual", "no_summary", "no_bilingual", "summary"] {
            store.toggle(\.libHas, value)
        }
        #expect(store.libHas == ["pdf","no_bilingual","summary"])
        store.toggle(\.libHas, "summary")
        #expect(store.libHas == ["pdf","no_bilingual"])
    }

    @Test func findBeyondFirstPageAndRemoveObsoleteSelection() {
        let store = Store()
        store.tagFacets = (1...300).map { (index: Int) in
            .init(value: "tag\(index)", count: index, label: "标签\(index)")
        }
        store.libTags = ["retired"]
        let page = LibraryFilterPage.tags
        #expect(page.options(store, search:"").count == 301)
        #expect(page.options(store, search:" 标签299 ").map(\.value) == ["tag299"])
        #expect(page.options(store, search:"TAG299").map(\.value) == ["tag299"])
        #expect(page.options(store, search:"retired").count == 1)
        store.toggle(\.libTags, "retired")
        #expect(page.options(store, search:"retired").isEmpty)
        store.toggle(\.libTags, "tag251")
        #expect(page.options(store, search:"")[250].value == "tag251")
    }
}
