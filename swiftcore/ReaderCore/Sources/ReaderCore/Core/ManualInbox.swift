import Foundation

extension FeedsCore {
    // The checkpoint is local to the device doing the search. Other devices
    // may already have a result, but this is not proof of complete coverage.
    static func window(cutoff: Date, checkpoint: String?, created: String?) -> (String, String) {
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.timeZone = TimeZone(identifier: "Asia/Taipei")
        day.dateFormat = "yyyy-MM-dd"
        let end = day.string(from: cutoff)
        if let checkpoint, let d = day.date(from: checkpoint), day.string(from: d) == checkpoint, checkpoint <= end {
            // Recheck the boundary day (and the previous day for UTC dates).
            return (day.string(from: d.addingTimeInterval(-86400)), end)
        }
        let first = cutoff.addingTimeInterval(-7 * 86400)
        let subscribed = created.flatMap { ISO8601DateFormatter().date(from: $0) }
        return (day.string(from: min(first, subscribed ?? first)), end)
    }

    // Only fill missing metadata. A replay can never change a reading decision,
    // the first-seen time, or replace a translation with an empty string.
    func merge(_ items: [Item], source: String, seen: String, run: String = UUID().uuidString, label:String? = nil,
               changed: (String,Bool) -> Void = { _,_ in }) throws -> Int {
        var added = 0
        for it in items {
            let id = Self.itemID(it)
            let doi = Self.doiOf(it.doi)
            if let old = try db.one("SELECT * FROM feed_items WHERE id=?", [id]) {
                var sources = Self.ids(old.str("sources"))
                var allowAbstract = true
                if (!it.abstract.isEmpty || !it.abstractZh.isEmpty) && (old.str("abstract") ?? "").isEmpty {
                    let priorTitle = old.str("title") ?? ""
                    let projection = try projection(old)
                    let flagged = try db.val("SELECT extra FROM inbox_flags WHERE item=?",[id]) as? String
                    allowAbstract = !projection.conflict && projection.extra != "unavailable" && flagged != "unavailable"
                        && (priorTitle.isEmpty || JournalFetch.sameTitle(priorTitle,it.title))
                        && Self.doiOf(old.str("doi") ?? "") == doi
                }
                var fields = [String](), values = [Any?]()
                func set(_ name: String, _ value: Any) { fields.append(name + "=?"); values.append(value) }
                if !sources.contains(source) { sources.append(source); set("sources", Self.dump(sources)) }
                for (column, value) in [("title",it.title), ("title_zh",it.titleZh), ("abstract",it.abstract),
                                        ("abstract_zh",it.abstractZh), ("published",it.published), ("url",it.url),
                                        ("authors",it.authors), ("journal",it.journal), ("oa_url",it.oa), ("doi",doi)]
                where !(value.isEmpty) && (old.str(column) ?? "").isEmpty {
                    if !allowAbstract && (column == "abstract" || column == "abstract_zh") { continue }
                    if column == "abstract_zh", let original = old.str("abstract"), !original.isEmpty, original != it.abstract { continue }
                    if column == "abstract" { changed(id,false) }
                    set(column, value)
                }
                if (old.int("year") ?? 0) == 0 && it.year > 0 { set("year", it.year) }
                if !fields.isEmpty {
                    try db.run("UPDATE feed_items SET " + fields.joined(separator: ",") + " WHERE id=?", values + [id])
                }
            } else {
                try db.run("""
                    INSERT INTO feed_items(id,doi,title,authors,journal,year,published,abstract,url,oa_url,
                      sources,first_seen,state,title_zh,abstract_zh) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,'new',?,?)
                    """, [id,doi,it.title,it.authors,it.journal,it.year,it.published,it.abstract,it.url,it.oa,
                          Self.dump([source]),seen,it.titleZh,it.abstractZh])
                added += 1
                changed(id,true)
            }
            try recordInboxHit(id:id, source:source, seen:seen, run:run, label:label)
        }
        return added
    }

    // The phone can open the same CoreApp from multiple views. Reserve by
    // database path as well as by the Mac route instance.
    private static let refreshLock = NSLock()
    private static var reserved = Set<String>()
    private func reserve() throws {
        runLock.lock(); defer { runLock.unlock() }
        Self.refreshLock.lock(); defer { Self.refreshLock.unlock() }
        guard !running, Self.reserved.insert(db.path).inserted else { throw ApiError(409,"正在更新，请稍候") }
        running = true; stage = ""; stopping = false
    }
    private func finish() {
        runLock.lock(); defer { runLock.unlock() }
        Self.refreshLock.lock(); defer { Self.refreshLock.unlock() }
        Self.reserved.remove(db.path)
        running = false; stage = ""; stopping = false
    }
    func stop() {
        runLock.lock(); defer { runLock.unlock() }
        if running { stopping = true; stage = "正在停止…" }
    }
    private func checkStop() throws {
        runLock.lock(); defer { runLock.unlock() }
        if stopping { throw ApiError(499,"已停止更新") }
    }
    private func advance(_ text: String) {
        runLock.lock(); defer { runLock.unlock() }
        if !stopping { stage = text }
    }
    func start(only: String?, retry: Bool, run: String? = nil, abstractOnly:Bool = false) throws {
        try reserve()
        Thread.detachNewThread { [self] in
            defer { finish() }
            do { _ = try perform(only:only,retry:retry,run:run,abstractOnly:abstractOnly) }
            catch {
                let id = UUID().uuidString
                var failed = InboxRefreshReport(id:id,cutoff:CoreTime.nowISO(),retryOf:run,scope:id)
                failed.abstractOnly = abstractOnly
                failed.reason = (error as? ApiError)?.message ?? "收件箱写入失败，请检查本机存储"
                failed.finished = CoreTime.nowISO()
                try? db.tx { try setupRefresh(); try saveReport(failed) }
            }
        }
    }
    func refresh(only: String?, retry: Bool = false, run: String? = nil, abstractOnly:Bool = false) throws -> [String:Any] {
        try reserve(); defer { finish() }
        let report = try perform(only:only,retry:retry,run:run,abstractOnly:abstractOnly)
        return try JSONSerialization.jsonObject(with:JSONEncoder().encode(report)) as? [String:Any] ?? [:]
    }
    private func perform(only: String?, retry: Bool, run: String?, abstractOnly:Bool) throws -> InboxRefreshReport {
        let all = try core.sync { try sources() }
        let selected = all.filter { only == nil || $0.str("id") == only }
        return try execute(selected,retry:retry,run:run,cutoff:Date(),waiting:nil,includeArchived:only == nil,abstractOnly:abstractOnly,progress:{ _ in },cancelled:{ false },client:nil)
    }
    /// Compatibility entry point for an individual subscription.
    func fetch(_ src: [String:Any]) throws -> Int {
        let report = try runRefresh([src],cutoff:src["cutoff"] as? Date ?? Date())
        guard report.pending.isEmpty else {
            throw ApiError(report.details.first?.errorCode ?? 502, report.reason ?? "未完成当前来源")
        }
        return report.added
    }

    func runRefresh(_ rows: [[String:Any]], retry: Bool = false, run: String? = nil,
                    cutoff: Date = Date(), waiting:[ResearchCatalog.Candidate]? = nil, includeArchived:Bool = false, abstractOnly:Bool = false,
                    progress: @escaping (String) -> Void = { _ in },
                    cancelled: @escaping () -> Bool = { false }, client: JournalFetch? = nil) throws -> InboxRefreshReport {
        try reserve(); defer { finish() }
        return try execute(rows,retry:retry,run:run,cutoff:cutoff,waiting:waiting,includeArchived:includeArchived,abstractOnly:abstractOnly,progress:progress,cancelled:cancelled,client:client)
    }

    private func execute(_ rows: [[String:Any]], retry: Bool, run: String?, cutoff: Date,
                         waiting:[ResearchCatalog.Candidate]?, includeArchived:Bool, abstractOnly:Bool,
                         progress: @escaping (String) -> Void, cancelled: @escaping () -> Bool,
                         client: JournalFetch?) throws -> InboxRefreshReport {
        var report = try core.sync { try db.tx { () -> InboxRefreshReport in
            if !abstractOnly {return try newReport(rows,cutoff:cutoff,retry:retry,run:run)}
            try setupRefresh()
            let id = UUID().uuidString
            var result = InboxRefreshReport(id:id,cutoff:CoreTime.nowISO(cutoff),retryOf:nil,scope:id)
            result.abstractOnly = true
            try saveReport(result)
            return result
        }}
        let scope = report.scope
        let check: () throws -> Void = { [self] in
            try checkStop()
            if cancelled() { throw ApiError(499,"已停止更新") }
        }
        var additions = Set<String>()
        for i in report.details.indices {
            var source = report.details[i]
            let sid = source.id
            var matched = [String:[String]]()
            do {
                try check()
                let label = "\(i+1) / \(report.sources)  " + source.label
                advance(label); progress(label)
                try check()
                var resolved = rows.first(where:source.matches)?.str("resolved") ?? ""
                let items: [Item]
                if !source.issns.isEmpty {
                    var journal = client ?? journalClient()
                    journal.check = check
                    journal.replay = { [self] key in
                        try cachedProbe(scope:scope,source:sid,probe:key)
                    }
                    journal.record = { [self] probe, articles in
                        guard let n = source.probes.firstIndex(where: { $0.id == probe.id }) else {
                            throw ApiError(409,"订阅的 ISSN 已变更")
                        }
                        if !probe.reused { try stageProbe(probe,items:articles,scope:scope,source:sid) }
                        source.probes[n] = probe
                        matched[probe.id] = articles.map(Self.itemID)
                    }
                    journal.fault = { probe in
                        if let n = source.probes.firstIndex(where: { $0.id == probe.id }) { source.probes[n] = probe }
                    }
                    let ids = source.issns
                    items = try journal.items(issns:ids,from:source.from,through:source.through)
                } else {
                    if resolved.isEmpty && source.kind != "keyword" { resolved = try resolve(source.kind,source.value) }
                    let query = Self.worksURL(source.kind,source.value,resolved)
                    items = try openAlex(query,from:source.from,through:source.through,probe:&source.probes[0],check:check)
                    matched[source.probes[0].id] = items.map(Self.itemID)
                }
                try check()
                // No network I/O under the database lock. Publish the matches,
                // coverage checkpoint and receipt in the same transaction.
                let result = try core.sync {
                    try db.tx {
                        var completed = report
                        var delta = Set<String>()
                        var filled = 0
                        let count = try accept(items,matched:matched,source:source,resolved:resolved,
                                               run:report.id,scope:scope) { id, isNew in
                            if isNew { delta.insert(id) }
                            else if !additions.contains(id) && !delta.contains(id) { filled += 1 }
                        }
                        source.status = "complete"
                        source.added = count
                        source.filled = filled
                        completed.details[i] = source
                        completed.recount()
                        try saveReport(completed)
                        return (completed,delta)
                    }
                }
                report = result.0; additions.formUnion(result.1)
            } catch {
                let failure = error as? ApiError
                let code = failure?.status ?? 500
                let message = failure?.message ?? "未能保存本次结果，请检查本机存储"
                report.stopped = code == 499
                source.status = report.stopped ? "pending" : "failed"
                source.reason = message; source.errorCode = code
                source.added = 0; source.filled = 0
                if source.issns.isEmpty && !report.stopped { source.probes[0].status = "failed" }
                report.details[i] = source
                report.reason = message
                report.recount()
                try db.tx {
                    if source.generation == nil && !report.stopped {
                        try db.run("UPDATE feed_sources SET last_error=? WHERE id=? AND created_at=?",
                                   [message,sid,source.created])
                    }
                    try saveReport(report)
                }
                if report.stopped || [403,429,500,503].contains(code) { break }
            }
        }
        if !retry && !report.stopped && !report.details.contains(where: { [403,429,500,503].contains($0.errorCode ?? 0) }) {
            do {
                try check()
                let completed = Set(report.details.filter { $0.status=="complete" }.map(\.id))
                var anchors = [String:Int64]()
                var journals = [String:[String]]()
                for source in rows {
                    if let sid = source.str("id"), abstractOnly || completed.contains(sid) {
                        if source.str("kind") == "journal" {
                            journals[sid] = Self.journalIDs(source.str("value") ?? "")
                        }
                        anchors[sid] = source["generation"] as? Int64 ?? SyncTime.ms(source["created_at"]) ?? 1
                    }
                }
                try backfillMissing(&report,supplied:waiting,scope:anchors,journals:journals,includeArchived:includeArchived,
                                   client:client ?? journalClient(),progress:{ [self] label in
                                       advance(label); progress(label)
                                   },check:check)
            } catch let error as ApiError where error.status == 499 {
                report.stopped = true
                report.reason = error.message
            } catch {
                report.waitingIssue = "本次补查摘要未完成，原记录已保留"
            }
        }
        report.finished = CoreTime.nowISO()
        try core.sync {
            try db.tx {
                try saveReport(report)
                if !abstractOnly && report.pending.isEmpty && report.details.allSatisfy({ $0.generation == nil }) {
                    let all = try sources()
                    if all.count == report.sources && report.details.allSatisfy({ source in all.contains(where:source.matches) }) {
                        try db.run("INSERT OR REPLACE INTO meta(key,value) VALUES('feeds:last_refresh',?)",[report.cutoff])
                    }
                }
            }
        }
        return report
    }

    private func accept(_ items:[Item], matched:[String:[String]], source:InboxRefreshSource,
                        resolved:String, run:String, scope:String, changed:(String,Bool)->Void) throws -> Int {
        let sid = source.id, key = source.checkpointKey
        guard source.probes.allSatisfy({ $0.status == "complete" && $0.pages > 0 && $0.received == $0.total }),
              try db.val("SELECT value FROM meta WHERE key=?",[key]) as? String == source.checkpoint,
              try db.val("SELECT value FROM meta WHERE key=?",[key+":revision"]) as? String == source.revision,
              source.checkpoint.map({$0 <= source.through}) ?? true else {
            throw ApiError(409,"检索进度已改变，请重新更新来源")
        }
        if source.generation == nil {
            guard let current = try db.one("SELECT * FROM feed_sources WHERE id=?",[sid]), source.matches(current) else {
                throw ApiError(409,"来源已变更，本次结果未写入")
            }
            if !resolved.isEmpty { try db.run("UPDATE feed_sources SET resolved=? WHERE id=?",[resolved,sid]) }
        }
        let now = CoreTime.nowISO()
        let n = try merge(items,source:sid,seen:now,run:run,label:source.label,changed:changed)
        for (axis,ids) in matched {
            for id in Set(ids) {
                try db.run("INSERT INTO inbox_refresh_hits(run,source,probe,item) VALUES(?,?,?,?)",[run,sid,axis,id])
            }
        }
        if let generation = source.generation {
            let stamp = String(generation)
            var ids = Set(items.map(Self.itemID))
            if try db.val("SELECT value FROM meta WHERE key=?",["feeds:matchCreated:"+sid]) as? String == stamp {
                let prior = try db.val("SELECT value FROM meta WHERE key=?",["feeds:matches:"+sid]) as? String
                ids.formUnion(Self.ids(prior))
            }
            try db.run("INSERT OR REPLACE INTO meta(key,value) VALUES(?,?)",["feeds:matches:"+sid,Self.dump(ids.sorted())])
            try db.run("INSERT OR REPLACE INTO meta(key,value) VALUES(?,?)",["feeds:matchCreated:"+sid,stamp])
        } else {
            try db.run("UPDATE feed_sources SET last_fetch_at=?,last_error=NULL,last_new=? WHERE id=?",[now,n,sid])
        }
        if !source.issns.isEmpty {
            try db.run("INSERT OR REPLACE INTO meta(key,value) VALUES(?,?)",[key,source.through])
        }
        try db.run("INSERT OR REPLACE INTO meta(key,value) VALUES(?,?)",[key+":revision",run])
        try db.run("DELETE FROM inbox_refresh_stage WHERE source=?",[sid])
        return n
    }

    // Source names, keywords and authors use OpenAlex. Keep its publication
    // window separate from the three-dimensional ISSN coverage proof.
    private func openAlex(_ query:String, from:String, through:String, probe:inout InboxRefreshProbe,
                          check:() throws -> Void) throws -> [Item] {
        let base = query.replacingOccurrences(of:#"from_publication_date:\d{4}-\d{2}-\d{2}"#,
                                               with:"from_publication_date:"+from,options:.regularExpression)
            .replacingOccurrences(of:#"to_publication_date:\d{4}-\d{2}-\d{2}"#,
                                  with:"to_publication_date:"+through,options:.regularExpression)
            .replacingOccurrences(of:"&per-page=\(Self.perFetch)",with:"&per-page=100")
        var items = [Item](), seen = Set<String>()
        let incomplete = ApiError(502,"OpenAlex 分页未查完，请重新更新")
        while true {
            try check()
            let url = base + "&page=\(probe.pages+1)"
            let response: PJ
            switch http(url) {
            case .failed: throw ApiError(503,"OpenAlex 连接失败，请检查网络")
            case .ok(let code,let data):
                guard code == 200 else { throw ApiError(code,"OpenAlex 暂时无法访问（\(code)）") }
                guard let object = PJ.parse(data) else { throw incomplete }
                response = object
            }
            guard let rows = response.get("results").array else { throw incomplete }
            let expected = response.get("meta").get("count").pureInt ?? (fake ? rows.count : -1)
            probe.pages += 1; probe.received += rows.count
            if probe.total == nil { probe.total = expected }
            guard expected >= 0, expected == probe.total, rows.count == min(100,expected - seen.count) else { throw incomplete }
            guard expected <= 10_000 else { throw ApiError(422,"OpenAlex 结果过多，请缩小来源范围") }
            for row in rows {
                guard let id = row.get("id").string, !id.isEmpty, seen.insert(id).inserted else { throw incomplete }
            }
            items.append(contentsOf:Self.parseOpenAlex(response))
            if seen.count == expected { probe.status = "complete"; return items }
            Thread.sleep(forTimeInterval:0.4)
        }
    }
}
