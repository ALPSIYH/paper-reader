import Foundation
import CoreGraphics

// Runs only under --verify-install. The caller supplies a newly created data
// directory. Production and preview both use disposable DBs for this check.
enum InstallCheck {
    static func verify(_ dir: URL, peers parent: URL) async throws {
        func failed(_ line: Int = #line) -> NSError {
            NSError(domain:"ReaderInstallCheck", code:line, userInfo:[NSLocalizedDescriptionKey:"安装自检未通过（InstallCheck.swift \(line)）"])
        }
        guard Core.dev, !Core.paid else { throw failed() }
        guard Row.displayTitle("<p>What <i>changes</i>?</p>") == "What changes?",
              Row.displayTitle("<b>A</b> < 2 and B > 3") == "A < 2 and B > 3",
              Row.displayTitle("<i>incomplete") == "<i>incomplete" else { throw failed() }
        print("PASS display title preserves mathematical comparisons")
        guard lookupCheck() else { throw failed() }
        print("PASS search invalidation, failure, late results and identical query retry")
        guard columnApprovalCheck() else { throw failed() }
        print("PASS column estimate cancellation, stale quote and single confirmation")
        guard reviewQuoteCheck() else { throw failed() }
        print("PASS review quote bound to collection, length, target and latest attempt")
        guard markAccessCheck() else { throw failed() }
        print("PASS PDF annotation load failure, retry, alternate PDF and unsaved edits")
        guard await layoutCheck() else { throw failed() }
        print("PASS reading and comparison widths, compact chart labels")
        guard await askHistoryCheck() else { throw failed() }
        print("PASS chat history failure, retry and clear failure preservation")
        let input = dir.appendingPathComponent("sample.pdf")
        var box = CGRect(x:0,y:0,width:480,height:620)
        guard let pdf = CGContext(input as CFURL, mediaBox:&box, nil) else { throw failed() }
        pdf.beginPDFPage(nil)
        pdf.fill(CGRect(x:20,y:30,width:160,height:32))
        pdf.endPDFPage()
        pdf.closePDF()
        let bytes = try Data(contentsOf:input)
        var req = URLRequest(url:API.url("imports/pdf/upload", ["local":"1"]))
        req.httpMethod = "POST"
        req.setValue("application/pdf", forHTTPHeaderField:"Content-Type")
        req.setValue("sample.pdf", forHTTPHeaderField:"X-Filename")
        let (data,response) = try await API.upload(req,bytes)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let info = try JSONSerialization.jsonObject(with:data) as? [String:Any],
              let id = info["doc_id"] as? String else { throw failed() }
        let doc = try await API.get(DocInfo.self,"docs/\(id)")
        guard doc.pdf?.original_only == true, doc.pdf?.available == true,
              try await API.data("docs/\(id)/pdf") == bytes else { throw failed() }
        print("PASS local PDF and readback")
        guard Core.isolatedBundle else { return }
        let fm = FileManager.default
        if Core.next {
            let started = try await API.post(DocResult.self, "docs/\(id)/progress", body: ["view": "pdf", "pos": 1, "total": 4]).doc
            let midway = try await API.post(DocResult.self, "docs/\(id)/progress", body: ["view": "pdf", "pos": 2, "total": 4]).doc
            let finished = try await API.post(DocResult.self, "docs/\(id)/progress", body: ["view": "pdf", "pos": 4, "total": 4]).doc
            let passed = await MainActor.run {
                let store = Store()
                let original = Store.row(doc)
                store.rows = [original]
                store.applyProgress(started, to: original)
                store.applyProgress(started, to: original)
                guard store.deskRows.count == 1, store.deskRows.first?.progress == 25,
                      store.rows.first?.state == "reading" else { return false }
                store.applyProgress(finished, to: original)
                guard store.deskRows.isEmpty, store.rows.first?.state == "done" else { return false }
                store.browse(project: "first", role: "example")
                store.toggle(\.libProjects, "first")
                store.toggle(\.libProjects, "second")
                guard !store.onDesk, store.libRole.isEmpty, store.libProjects == ["second"] else { return false }
                store.showDesk()
                return store.onDesk && store.libProjects.isEmpty
            }
            guard passed else { throw failed() }
            print("PASS reading desk, progress transitions and project filters")
            let planPassed = await MainActor.run {
                let suite = "local.paperreader.test." + UUID().uuidString
                guard let prefs = UserDefaults(suiteName: suite) else { return false }
                defer { prefs.removePersistentDomain(forName: suite) }
                let store = Store()
                let first = Store.row(doc)
                let second = Row(id: "example", title: "A title", titleZh: "标题", byline: "Lee", journal: nil,
                                 hasPDF: true, hasDraft: false, hasSummary: false, state: nil, progress: 0, paperId: "example", docId: nil)
                store.deskPlan = DeskPlan(scope: "here", defaults: prefs)
                guard store.addToPlan([first, second, first]) == 2, store.addToPlan([second]) == 0,
                      store.selection == nil, store.docs.isEmpty else { return false }
                store.movePlanned(second, to: first)
                store.deskPlan = DeskPlan(scope: "here", defaults: prefs)
                guard store.plannedRows == [second, first], DeskPlan(scope: "elsewhere", defaults: prefs).entries.isEmpty else { return false }
                store.applyProgress(started, to: first)
                store.applyProgress(midway, to: first)
                guard store.plannedRows.last?.progress == 50, store.plannedRows.last?.state == "reading" else { return false }
                store.applyProgress(finished, to: first)
                guard store.plannedRows == [second], store.finishedRows == [first], store.deskRows.isEmpty else { return false }
                store.archived = [first.id]
                guard store.finishedRows.isEmpty else { return false }
                store.deskBrowser.query = "Lee 标题"
                guard store.deskBrowser.filtered([first, second]) == [second] else { return false }
                store.removeFromPlan(second)
                store.showDesk(wide: false)
                guard store.onDesk, !store.wideDesk, store.plannedRows.isEmpty else { return false }
                store.showDesk()
                return store.wideDesk && store.selection == nil
            }
            guard planPassed else { throw failed() }
            print("PASS desk plan persistence, ordering, isolation, progress, search and archive")
            let pair = Block(id: 9, kind: .pair, text: "One", other: "一", page: 4, span: 16..<17, enSpan: 15..<16)
            guard DeskResume.target(view: "text", position: 15, audio: nil, hasPDF: true, hasDraft: true, blocks: [pair]) == .text(9),
                  DeskResume.target(view: "text", position: 16, audio: nil, hasPDF: true, hasDraft: true, blocks: [pair]) == .text(9),
                  DeskResume.target(view: "pdf", position: 8, audio: 15, hasPDF: true, hasDraft: true, blocks: [pair]) == .pdf(8),
                  DeskResume.target(view: "text", position: 73, audio: 15, hasPDF: true, hasDraft: true, blocks: [pair]) == nil,
                  DeskResume.target(view: nil, position: nil, audio: 15, hasPDF: false, hasDraft: true, blocks: [pair]) == .text(9)
            else { throw failed() }
            print("PASS desk resume, paired paragraphs, PDF, audio and stale anchors")
            guard await deskShelfCheck() else { throw failed() }
            print("PASS desk home, merged recent and reading shelf, aliases, hidden works and empty history")
            guard await deskCategoriesCheck() else { throw failed() }
            print("PASS desk categories, no initial request, shared batch, refresh, failure, retry and stale result")
            guard deskClockCheck() else { throw failed() }
            print("PASS desk clock preview, midnight, idle, restart and sleep")
            guard await deskLedgerCheck(started) else { throw failed() }
            print("PASS desk ledger persistence, migration, windows, deduplication, pause, archive and detail")
            let settings = await Prefs.get()
            guard (settings["new_voice"] as? String)?.hasPrefix("plus:") == true,
                  settings["new_source"] as? String == "cloud",
                  settings["new_prepare"] as? String == "ahead", !Core.paid else { throw failed() }
            print("PASS compatible voice, source and preparation defaults")
            // Exercise the real bundle policy. The SI-like source must remain
            // byte-identical even if a user edits the draft and opens it again.
            let source = dir.appendingPathComponent("PreviewLibrary/papers/example")
            try fm.createDirectory(at:source, withIntermediateDirectories:true)
            let original = source.appendingPathComponent("bilingual_en_zh_20260101.md")
            let sentence = "This sentence is part of a local rehearsal."
            let input = Data("# Test\n\n## Introduction\n\n\(sentence)\n\n这是一次本地测试。\n".utf8)
            try input.write(to:original)
            let route = "paperlib/papers/example/open"
            let opened = try await API.post(OpenResult.self,route)
            let did = opened.doc.id
            let edited = "The change belongs to the new local copy."
            struct Edit: Decodable { let changed: Bool }
            guard try await API.post(Edit.self, "docs/\(did)/paragraph", body:["old":sentence,"text":edited]).changed else { throw failed() }
            try Data().write(to:original)
            _ = try await API.post(OpenResult.self,route)
            try input.write(to:original)
            _ = try await API.post(OpenResult.self,route)
            let draft = dir.appendingPathComponent("imports/\(did).md")
            guard try String(contentsOf:draft,encoding:.utf8).contains(edited), try Data(contentsOf:original) == input,
                  try fm.contentsOfDirectory(atPath:source.path) == [original.lastPathComponent] else { throw failed() }
            print("PASS local edit, unavailable source, reopen and source isolation")
        }
        try fm.createDirectory(at:parent,withIntermediateDirectories:false)
        do {
            _ = try await API.post(SyncStatus.self,"sync/enable",body:["folder":dir.path])
            throw failed()
        } catch APIError.http(403, _) {}
        print("PASS unsafe sync folder refused")
        _ = try await API.post(SyncStatus.self,"sync/enable",body:["folder":parent.path])
        @discardableResult func waitUntilReady() async throws -> SyncStatus {
            for _ in 0..<200 {
                let s = try await API.get(SyncStatus.self,"sync/status")
                if s.state == "on", s.job == nil, s.error == nil, s.folder_state == "ready", s.folder != nil { return s }
                if let why = s.error?.message { print("Sync check failed",why); throw failed() }
                try await Task.sleep(for:.milliseconds(100))
            }
            throw failed()
        }
        let initial = try await waitUntilReady()
        guard initial.audio_enabled == false, let folder = initial.folder, initial.folder_state == "ready" else { throw failed() }
        do {
            _ = try await API.post(SyncStatus.self,"sync/audio",body:["enabled":true,"folder":dir.path])
            throw failed()
        } catch APIError.http(409, _) {}
        guard try await API.post(SyncStatus.self,"sync/audio",body:["enabled":true,"folder":folder]).audio_enabled == true else { throw failed() }
        guard try await API.post(SyncStatus.self,"sync/pause").state == "paused" else { throw failed() }
        guard try await API.post(SyncStatus.self,"sync/audio",body:["enabled":false]).audio_enabled == false else { throw failed() }
        do {
            _ = try await API.post(SyncStatus.self,"sync/audio",body:["enabled":true,"folder":folder])
            throw failed()
        } catch APIError.http(409, _) {}
        _ = try await API.post(SyncStatus.self,"sync/pause",body:["paused":false])
        try await waitUntilReady()
        guard try await API.post(SyncStatus.self,"sync/audio",body:["enabled":true,"folder":folder]).audio_enabled == true else { throw failed() }
        let removed = try await API.post(SyncStatus.self,"sync/remove")
        guard removed.state == "removed", removed.audio_enabled == false else { throw failed() }
        let next = parent.appendingPathComponent("second", isDirectory:true)
        try fm.createDirectory(at:next,withIntermediateDirectories:false)
        _ = try await API.post(SyncStatus.self,"sync/enable",body:["folder":next.path])
        let reconnected = try await waitUntilReady()
        guard reconnected.audio_enabled == false, reconnected.folder != folder,
              try await API.post(SyncStatus.self,"sync/remove").state == "removed" else { throw failed() }
        print("PASS audio consent, changed destination, pause and reconnect")
        print("PASS preview sync enable, pause, resume and remove")
    }

    @MainActor private static func deskCategoriesCheck() async -> Bool {
        let data = DeskCategories()
        var calls = 0
        let group = DeskGroup(id: "a", name: "A", kind: "topic", paperIDs: ["p"])
        await data.load(nil) { calls += 1; return [] }
        guard data.state == .idle, calls == 0 else { return false }
        await data.load(1) { calls += 1; return [group] }
        await data.load(nil)
        await data.load(1) { calls += 1; return [] }
        guard data.state == .ready(1, [group]), calls == 1 else { return false }
        await data.load(2) { throw URLError(.badServerResponse) }
        guard data.state == .failed(2) else { return false }
        await data.load(2) { [group] }
        guard data.state == .ready(2, [group]) else { return false }
        await data.load(3) {
            await data.load(4) { [group] }
            return []
        }
        guard data.state == .ready(4, [group]) else { return false }
        await data.load(5)
        return data.state == .ready(5, [])
    }

    private static func lookupCheck() -> Bool {
        var page = LookupPage<[String]>()
        let first = LookupPage<[String]>.Request(text: "first")
        let next = LookupPage<[String]>.Request(text: "next")
        let retry = LookupPage<[String]>.Request(text: "next")
        page.begin(first)
        page.finish(first, ["A"])
        guard page.result == ["A"] else { return false }
        page.begin(next)
        guard page.loading, page.result == nil else { return false }
        page.finish(next, nil)
        page.finish(first, ["A"])
        guard !page.loading, page.failed, page.result == nil else { return false }
        page.begin(retry)
        page.finish(next, ["out-of-date"])
        guard page.loading, page.result == nil else { return false }
        page.finish(retry, ["B"])
        page.finish(first, ["A"])
        return !page.failed && !page.loading && page.result == ["B"]
    }

    private static func columnApprovalCheck() -> Bool {
        var gate = ColumnApproval()
        let quote = ColumnQuote(papers: 8, todo: 2, with_full_text: 1, tokens_in: 400,
                                tokens_out: 200, cost: 0.05, model: "test")
        let none = ColumnQuote(papers: 8, todo: 0, with_full_text: 0, tokens_in: 0,
                               tokens_out: 0, cost: 0, model: "test")
        let cancelled = ColumnApproval.Draft(name: "N", question: "Count", filling: true)
        gate.draft = cancelled
        gate.draft = nil
        guard gate.confirm(cancelled.id, quote: quote) == nil else { return false }
        for filling in [true, false] {
            let request = ColumnApproval.Draft(name: "N", question: "Count", filling: filling)
            gate.draft = request
            guard gate.confirm(cancelled.id, quote: quote) == nil,
                  gate.confirm(request.id, quote: none) == nil,
                  gate.confirm(request.id, quote: quote)?.id == request.id,
                  gate.confirm(request.id, quote: quote) == nil else { return false }
        }
        return true
    }

    private static func reviewQuoteCheck() -> Bool {
        typealias Page = LookupPage<ReviewQuote>
        var page = Page()
        func sample(_ target: Int) -> ReviewQuote {
            ReviewQuote(papers: 4, coverage: ["claims": 4], batches: 1, calls: 2, target_chars: target,
                        tokens_in: 800, tokens_out: 600, cost: 0.1, model: "test")
        }
        let old = Page.Request(text: "short", scope: "A")
        page.begin(old)
        page.finish(old, sample(600))
        guard page.validQuote(collection: "A", length: "short")?.target_chars == 600,
              page.validQuote(collection: "B", length: "short") == nil,
              page.validQuote(collection: "A", length: "long") == nil else { return false }
        let changed = Page.Request(text: "long", scope: "A")
        page.begin(changed)
        page.finish(old, sample(600))
        guard page.validQuote(collection: "A", length: "long") == nil else { return false }
        page.finish(changed, sample(600))
        guard page.validQuote(collection: "A", length: "long") == nil else { return false }
        let retry = Page.Request(text: "long", scope: "A")
        page.begin(retry)
        page.finish(changed, sample(2400))
        guard page.validQuote(collection: "A", length: "long") == nil else { return false }
        page.finish(retry, sample(2400))
        return page.validQuote(collection: "A", length: "long")?.target_chars == 2400
    }

    private static func markAccessCheck() -> Bool {
        typealias Access = PDFAnnotationAccess
        return Access.resolve(isDefault: false, loaded: true, failed: false, linking: false) == .alternate
            && Access.resolve(isDefault: true, loaded: false, failed: false, linking: false) == .loading
            && Access.resolve(isDefault: true, loaded: true, failed: false, linking: true) == .loading
            && Access.resolve(isDefault: true, loaded: false, failed: true, linking: false) == .unavailable
            && Access.resolve(isDefault: true, loaded: true, failed: false, linking: false) == .ready
            && !Access.canSwitch(saving: 1, unsaved: false)
            && !Access.canSwitch(saving: 0, unsaved: true)
            && Access.canSwitch(saving: 0, unsaved: false)
    }

    @MainActor private static func layoutCheck() -> Bool {
        let text = ReadingLayout.textWidth(in: 304, maximum: 660)
        let small = CGSize(width: 1024, height: 625)
        for columns in [0, 1, 2, 12] {
            let panel = CompareSheet.fittedSize(visible: small, columns: columns)
            guard panel.width <= small.width - 64, panel.height <= small.height - 112 else { return false }
        }
        return text >= 240 && ReadingLayout.titleSize(text) < 24
            && ReadingLayout.titleSize(660) == 27
            && ReadingLayout.floatsInspector(500) && !ReadingLayout.floatsInspector(525)
            && DeskRhythm.shortDuration(3720) == "1:02" && DeskRhythm.shortDuration(600) == "10分"
    }

    @MainActor private static func askHistoryCheck() async -> Bool {
        let turn = AskTurn(id: "01", role: "user", content: "Example", prefix: nil, sent: nil, stopped: nil)
        var reads = 0
        var deletes = 0
        let asker = Asker(readHistory: { _ in
            reads += 1
            if reads == 1 { throw CocoaError(.fileReadUnknown) }
            return AskState(turns: deletes < 2 ? [turn] : [], info: nil)
        }, deleteHistory: { _ in
            deletes += 1
            if deletes == 1 { throw CocoaError(.fileWriteUnknown) }
        })
        await asker.load("example")
        guard asker.historyFailed, !asker.ready else { return false }
        await asker.retryHistory()
        guard asker.ready, asker.turns == [turn] else { return false }
        let first = await asker.clear()
        guard !first, asker.clearFailed, asker.turns == [turn] else { return false }
        let second = await asker.clear()
        return second && asker.ready && !asker.clearFailed && asker.turns.isEmpty && deletes == 2
    }

    @MainActor private static func deskShelfCheck() -> Bool {
        guard DeskTab.allCases == [.insights, .planned, .notes, .finished],
              DeskBrowser().tab == .insights else { return false }
        func row(_ id: String, paper: String? = nil, doc: String? = nil, state: String? = nil) -> Row {
            Row(id: id, title: id, titleZh: nil, byline: "", journal: nil, hasPDF: true, hasDraft: true,
                hasSummary: false, state: state, progress: state == "reading" ? 40 : 0, paperId: paper, docId: doc)
        }
        let older = row("older", doc: "old", state: "reading")
        let resume = row("resume", doc: "d", state: "reading")
        let paper = row("catalog", paper: "p")
        let bridge = row("linked", paper: "p", doc: "d")
        let finished = row("finished", doc: "done", state: "done")
        let unread = row("unread")
        let now = Date(timeIntervalSince1970: 1_728_000_000)
        let history = [finished, paper, unread, bridge].enumerated().map { i, r in
            DeskVisit(id: r.id, row: r, opened: now.addingTimeInterval(-Double(i)), seconds: 15)
        }
        let reading = [older, resume, older]
        let hidden = DeskShelf(reading: reading, hidden: [paper], visits: history)
        let shelf = DeskShelf(reading: reading, hidden: [], visits: history)
        let empty = DeskShelf(reading: reading, hidden: [], visits: [])
        return hidden.rows == [finished, unread, older] && hidden.visit(for: resume) == nil
            && hidden.readingCount == 1 && hidden.visitCount == 2
            && shelf.rows == [finished, resume, unread, older] && shelf.readingCount == 2 && shelf.visitCount == 3
            && shelf.visit(for: resume)?.opened == history[1].opened && shelf.visit(for: bridge)?.id == paper.id
            && shelf.visit(for: older) == nil && empty.rows == [older, resume] && empty.visitCount == 0
            && DeskShelf(reading: [], hidden: [], visits: []).rows.isEmpty
    }

    private static func deskClockCheck() -> Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let midnight = Date(timeIntervalSince1970: 1_728_000_000)
        var run = DeskClockRun()
        func tick(_ event: DeskClockRun.Event, _ second: Double, awake: Double? = nil) -> [Double] {
            run.advance(event, at: midnight.addingTimeInterval(second), uptime: 100 + (awake ?? second),
                        calendar: calendar).map(\.duration)
        }
        guard tick(.activity, -10).isEmpty, tick(.stop, -6).isEmpty, !run.running,
              tick(.activity, -2).isEmpty, tick(.checkpoint, 5) == [2, 5],
              tick(.stop, 6) == [1], tick(.stop, 7).isEmpty, tick(.activity, 10).isEmpty else { return false }
        for t in stride(from: 25.0, through: 85, by: 15) {
            guard tick(.checkpoint, t) == [15] else { return false }
        }
        return tick(.checkpoint, 104) == [15] && !run.running && tick(.checkpoint, 120).isEmpty
            && tick(.activity, 130).isEmpty && tick(.stop, 135) == [5]
            && tick(.activity, 145).isEmpty && tick(.checkpoint, 165, awake: 146).isEmpty && !run.running
    }

    @MainActor private static func deskLedgerCheck(_ started: DocInfo) -> Bool {
        let suite = "local.paperreader.test." + UUID().uuidString
        guard let prefs = UserDefaults(suiteName: suite) else { return false }
        defer { prefs.removePersistentDomain(forName: suite) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        func at(_ offset: Double) -> Date { Date(timeIntervalSince1970: 1_728_000_000 + offset) }
        let aliases = #"[{"id":"a","title":"A","paper":{"id":"same"}},{"id":"b","title":"B","paper":{"id":"same"}}]"#
        guard let pair = try? JSONDecoder().decode([DocInfo].self, from: Data(aliases.utf8)) else { return false }
        let docs = Dictionary(uniqueKeysWithValues: ([started] + pair).map { ($0.id, $0) })
        let ledger = DeskLedger(defaults: prefs, scope: "test", now: at(-60), calendar: calendar)
        let row = Store.row(started)
        ledger.importPrior([started.id: at(-172800).timeIntervalSince1970], docs: docs)
        ledger.opened(started.id, at: at(-20))
        ledger.opened("a", at: at(30))
        ledger.opened("b", at: at(3600))
        ledger.opened("b", at: at(45))
        ledger.record(row: row, start: at(-10), end: at(5))
        ledger.record(row: row, start: at(-10), end: at(5))
        ledger.record(row: row, start: at(3), end: at(8))
        ledger.enabled = false
        ledger.record(row: row, start: at(10), end: at(30))
        let saved = DeskLedger(defaults: prefs, scope: "test", now: at(7200), calendar: calendar)
        let report = saved.window(docs: docs, archived: [], days: 3, today: at(7200))
        guard !saved.enabled, saved.since == at(-60), report.days.map(\.seconds) == [0, 10, 8],
              report.days.map(\.count) == [1, 1, 1], report.unique == 2,
              report.detail(day: at(-172800)).first?.legacy == true,
              report.detail(hour: 1).first?.row.docId == "b", report.hours[1] == 1,
              report.detail(timed: true).map(\.seconds) == [18],
              report.detail(day: at(0), timed: true).map(\.seconds) == [8] else { return false }
        let recent = report.detail()
        guard recent.count == 2, recent.first?.row.docId == "b",
              recent.last?.opened == at(-20), recent.last?.seconds == report.seconds,
              report.detail(day: at(0)).count == 1 else { return false }
        let today = saved.window(docs: docs, archived: [], days: 1, today: at(7200))
        guard today.unique == 1, today.detail().last?.seconds == 8,
              today.detail().last?.opened == nil else { return false }
        let live = saved.window(docs: docs, archived: [started.id], days: 2, today: at(7200))
        let other = DeskLedger(defaults: prefs, scope: "other", now: at(7200), calendar: calendar)
        return live.unique == 1 && live.seconds == 0 && live.opens.count == 1
            && other.enabled && other.window(docs: docs, archived: [], days: 3, today: at(7200)).visits.isEmpty
    }
}
