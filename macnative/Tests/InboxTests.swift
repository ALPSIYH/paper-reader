import Foundation
import Testing
@testable import PaperReaderMac

/// Deterministic presentation checks. None of these open a reader database.
@MainActor struct InboxTests {
    private func row(_ value: Int, abstract: String = "", extra: String = "", url: String = "", doi: String = "", journal: String = "Journal") throws -> FeedItem {
        let fields: [String:Any] = [
            "id":"id\(value)", "title":"English \(value)", "title_zh":"中文 \(value)",
            "authors":"A", "journal":journal, "abstract":abstract,"published":"2025-01-08",
            "url":url,"oa_url":url,"sources":[],"state":"new","doi":doi,"extra":extra,
            "days":["2026-01-03","2026-01-02"], "first_seen":"2026-01-02T00:00:00Z"
        ]
        return try JSONDecoder().decode(FeedItem.self,from:JSONSerialization.data(withJSONObject:fields))
    }

    @Test func normalizeAndRestoreExactScope() throws {
        let scope = InboxScope(state:"all",source:"J",month:"2026-07",day:"2026-07-10",quality:"both",project:"P",query:"https://doi.org/10.2345/xyz")
        let bookmark = InboxBookmark(scope:scope,anchor:"id233",offset:200)
        let restored = try JSONDecoder().decode(InboxBookmark.self,from:JSONEncoder().encode(bookmark))
        #expect(restored.scope == scope)
        #expect(restored.scope.parameters(offset:restored.offset,limit:200,anchor:restored.anchor) ==
                ["state":"all","source":"J","month":"2026-07","day":"2026-07-10","quality":"both","project":"P","q":"10.2345/xyz","anchor":"id233","offset":"200","limit":"200"])
        #expect(!scope.isQueue)
        #expect(InboxScope().isQueue)
    }

    @Test func journalOrderingPreservesDateFiltersAndAnchor() throws {
        let scope = InboxScope(state:"all", month:"2026-07", quality:"none")
        let standard = scope.parameters(offset:200,limit:200,anchor:"id221")
        let focused = scope.parameters(offset:200,limit:200,anchor:"id221",presentation:.focus)
        let journals = scope.parameters(offset:200,limit:200,anchor:"id221",presentation:.journals)
        #expect(focused == standard)
        #expect(journals["order"] == "journal")
        #expect(journals.filter { $0.key != "order" } == standard)
        let rows = try [row(4,journal:" A"),row(3,journal:"A "),row(5,journal:"B"),row(6,journal:" ")]
        let groups = InboxJournalSection.groups(rows)
        #expect(groups.map(\.label) == ["A","B","期刊待补"])
        #expect(groups.flatMap(\.rows) == rows)
        #expect(groups.first?.rows.count == 2)
    }

    @Test func focusPreservesCurrentAndNeverHidesAnActiveSelection() async throws {
        let model = Inbox()
        model.items = try [row(1),row(2)]
        model.current = "id2"
        #expect(model.presentation == .split)
        await model.changePresentation(.focus)
        #expect(model.presentation == .focus && model.current == "id2")
        await model.changePresentation(.split)
        model.toggle(model.items[0])
        await model.changePresentation(.focus)
        #expect(model.presentation == .split && model.picked.count == 1)
        #expect(model.current == "id2")
    }

    @Test func multiPageSelectionAndScopedExport() throws {
        let model = Inbox()
        let first = try row(1,doi:"10.2345/selected")
        let other = try row(2)
        let later = try row(203)
        model.items = [first,other]
        model.toggle(first)
        model.items = [later]
        model.togglePage()
        #expect(model.picked.map(\.id) == ["id1","id203"])
        #expect(InboxActions.bibliography(model.picked) == "10.2345/selected\nEnglish 203")
        model.togglePage()
        #expect(model.picked.map(\.id) == ["id1"])
        model.resetList()
        #expect(!model.multiple && model.picked.isEmpty)
    }

    @Test func nextAfterSelection() throws {
        let page = try (201...400).map { try row($0) }
        #expect(InboxBookmark.next(page,current:"id204",removing:["id204","id205"]) == "id206")
        #expect(InboxBookmark.next(page,current:"id204",removing:["id207"]) == "id204")
        #expect(InboxBookmark.next(page,current:"id400",removing:["id400"]) == "id399")
        #expect(InboxBookmark.next(page,current:"id204",removing:Set(page.map(\.id))) == nil)
    }

    @Test func displayAndDownloadEligibility() throws {
        let missing = try row(1,url:"file:///tmp/not-an-article")
        #expect(missing.primaryTitle == "English 1")
        #expect(missing.translation == "中文 1")
        #expect(missing.discovery == "2026-01-03" && missing.publication == "2025-01-08")
        #expect(missing.canWait && !missing.canFetch && missing.landing == nil)
        let unavailable = try row(2,extra:"unavailable")
        #expect(!unavailable.canWait)
        let available = try row(3,abstract:"Abstract",url:"https://example.org/article")
        #expect(!available.canWait && available.canFetch)
    }

    @Test func completeHistoryCountsIncludeHiddenStates() throws {
        let counts = try JSONDecoder().decode(FeedCounts.self,from:Data(#"{"new":4,"wanted":1,"archived":3,"library":2,"waiting":5,"later":1,"ignored":9,"fetched":1}"#.utf8))
        #expect(counts.of("all") == 26)
        #expect(counts.of("waiting") == 5)
    }
}
