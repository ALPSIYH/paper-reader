import Foundation
import ReaderSync

/// Local receipts, deliberately separate from the syncable article history.
/// A discovery on the other device is not evidence that this device paged the interval.
public struct InboxRefreshReport: Codable, Sendable, Identifiable {
    public let id: String, cutoff: String, retryOf: String?
    public internal(set) var sources = 0, completed = 0, added = 0, failed = 0, filled = 0
    public internal(set) var pending = [String]()
    public internal(set) var reason: String?, finished: String?
    public internal(set) var stopped = false
    public internal(set) var waitingChecked: Int?, waitingFilled: Int?, waitingIssue: String?
    public internal(set) var abstractOnly: Bool?, abstractEligible: Int?
    public internal(set) var abstractProviders: [String:Int]?
    public var providerSummary: String? {
        guard let counts = abstractProviders, !counts.isEmpty else {return nil}
        return counts.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            .map { "\($0.key) \($0.value) 篇" }.joined(separator:" · ")
    }
    public var abstractSummary: String {
        let checked = waitingChecked ?? 0, found = waitingFilled ?? 0
        if abstractOnly == true && finished == nil {return "补查未完成 · 已补齐 \(found) 篇"}
        if let reason, abstractOnly == true && checked == 0 {return reason}
        if checked == 0 && (abstractEligible ?? 0) == 0 { return "暂无可补查的原摘要" }
        if checked == 0 && waitingIssue == nil && !stopped { return "已查过，稍后可再试" }
        let remaining = max(0,(abstractEligible ?? checked)-checked)
        let result = "补查 \(checked) 篇 · 补齐 \(found) 篇"
        return result + (remaining > 0 ? " · 另有 \(remaining) 篇本次未查" : " · 仍缺 \(max(0,checked-found)) 篇")
    }
    public internal(set) var details = [InboxRefreshSource]()
    let scope: String

    mutating func recount() {
        sources = details.count
        completed = details.filter { $0.status == "complete" }.count
        failed = details.filter { $0.status == "failed" }.count
        pending = details.filter { $0.status != "complete" }.map(\.id)
        added = details.reduce(0) { $0 + $1.added }
        filled = details.reduce(0) { $0 + $1.filled } + (waitingFilled ?? 0)
    }
}

public struct InboxRefreshSource: Codable, Sendable, Identifiable {
    public let id: String, label: String, from: String, through: String
    public internal(set) var status = "pending", reason: String?, errorCode: Int?
    public internal(set) var added = 0, filled = 0
    public internal(set) var probes = [InboxRefreshProbe]()
    let kind: String, value: String, created: String, generation: Int64?
    let checkpoint: String?, revision: String?
    var checkpointKey: String { Self.key(id, generation) }
    static func key(_ id: String, _ generation: Int64?) -> String {
        "feeds:covered:" + id + (generation.map { ":" + String($0) } ?? "")
    }
    var issns: [String] { kind == "journal" ? FeedsCore.journalIDs(value) : [] }

    func matches(_ row: [String: Any]) -> Bool {
        id == row.str("id") && kind == row.str("kind") && value == row.str("value")
            && created == row.str("created_at") && generation == row["generation"] as? Int64
    }
}

public struct InboxRefreshProbe: Codable, Sendable, Identifiable {
    public let issn: String, axis: String
    public internal(set) var status = "pending", pages = 0, received = 0, total: Int?
    public internal(set) var reused = false
    public var id: String { issn + "/" + axis }
}

extension CoreRoutes {
    static func registerInboxRefresh(_ b: LocalBackend, _ app: CoreApp, _ feeds: FeedsCore) {
        b.register("GET", "feeds/reports") { req, _ in
            let limit = Int(req.query["limit"] ?? "") ?? 50
            let offset = Int(req.query["offset"] ?? "") ?? 0
            let reports = try feeds.reports(limit: limit, offset: offset)
            let data = try JSONEncoder().encode(["reports": reports])
            return BackendResponse(status: 200, headers: ["content-type":"application/json; charset=utf-8",
                                                          "cache-control":"no-store"], body: data)
        }
    }
}

public extension ResearchCatalog {
    /// Blocking. Run on a background worker. Only complete sources are eligible for publishing.
    static func refreshInbox(_ sources: [Feed], using app: CoreApp, retry: Bool = false, run: String? = nil,
                             waiting: [Candidate] = [], includeArchived: Bool = false, abstractOnly: Bool = false,
                             progress: @escaping (String) -> Void = { _ in },
                             cancelled: @escaping () -> Bool = { false }) throws -> InboxRefreshReport {
        let feeds = FeedsCore(app)
        let rows: [[String:Any]] = sources.map { source in
            ["id":source.id, "kind":source.kind, "value":source.value, "label":source.label,
             "created_at":SyncTime.iso(source.created), "generation":source.created, "saveMatches":true]
        }
        do {
            return try feeds.runRefresh(rows, retry:retry, run:run, waiting:waiting, includeArchived:includeArchived, abstractOnly:abstractOnly, progress:progress, cancelled:cancelled)
        } catch let error as ApiError {
            throw NSError(domain:"PaperReader.Feeds", code:error.status, userInfo:[NSLocalizedDescriptionKey:error.message])
        }
    }

    /// An iOS cache hit can be rejected during publication if the user changed
    /// a decision or a subscription mid-request. Count only accepted events.
    static func confirmedReport(_ report:InboxRefreshReport, candidates:[Candidate], using app:CoreApp) throws -> InboxRefreshReport {
        guard (report.waitingFilled ?? 0) > 0 else {return report}
        let key = "hit."+DocsPy.sha1Hex("backfill|"+report.id)
        var counts = [String:Int]()
        for candidate in candidates {
            guard let event = candidate.inbox.events[key], event.kind == "backfill",
                  event.fields["run"] == report.id, let provider = event.fields["provider"],
                  !candidate.abstract.isEmpty, candidate.abstract == event.fields["abstract"] else {continue}
            counts[provider,default:0] += 1
        }
        guard counts != report.abstractProviders else {return report}
        var result = report
        result.abstractProviders = counts
        result.waitingFilled = counts.values.reduce(0,+)
        result.waitingIssue = "部分记录已变更，仅统计已保存的摘要"
        result.recount()
        let feeds = FeedsCore(app)
        try feeds.core.sync {try feeds.saveReport(result)}
        return result
    }

    static func checkedAbstracts(using app:CoreApp) throws -> Set<String> {
        try Set(FeedsCore(app).abstractAttempts().keys)
    }

    static func inboxReports(using app: CoreApp, limit: Int = 50, offset: Int = 0) throws -> [InboxRefreshReport] {
        try FeedsCore(app).reports(limit:limit, offset:offset)
    }
}

extension FeedsCore {
    func setupRefresh() throws {
        try db.run("""
            CREATE TABLE IF NOT EXISTS inbox_refresh_runs(
                id TEXT PRIMARY KEY, report TEXT NOT NULL)
            """)
        try db.run("""
            CREATE TABLE IF NOT EXISTS inbox_refresh_stage(
                scope TEXT NOT NULL, source TEXT NOT NULL, probe TEXT NOT NULL,
                receipt TEXT NOT NULL, payload BLOB NOT NULL,
                PRIMARY KEY(scope,source,probe)) WITHOUT ROWID
            """)
        try db.run("""
            CREATE TABLE IF NOT EXISTS inbox_refresh_hits(
                run TEXT NOT NULL, source TEXT NOT NULL, probe TEXT NOT NULL, item TEXT NOT NULL,
                PRIMARY KEY(run,source,probe,item)) WITHOUT ROWID
            """)
        try db.run("CREATE INDEX IF NOT EXISTS inbox_refresh_item ON inbox_refresh_hits(item,run)")
    }

    func reports(limit: Int = 50, offset: Int = 0) throws -> [InboxRefreshReport] {
        guard try db.val("SELECT 1 FROM sqlite_master WHERE type='table' AND name='inbox_refresh_runs'") != nil else { return [] }
        let rows = try db.all("SELECT report FROM inbox_refresh_runs ORDER BY rowid DESC LIMIT ? OFFSET ?",
                              [max(1,min(200,limit)),max(0,offset)])
        return try rows.map { try JSONDecoder().decode(InboxRefreshReport.self, from:Data(($0.str("report") ?? "").utf8)) }
    }

    func saveReport(_ report: InboxRefreshReport) throws {
        let text = String(decoding:try JSONEncoder().encode(report),as:UTF8.self)
        try db.run("""
            INSERT INTO inbox_refresh_runs(id,report) VALUES(?,?)
            ON CONFLICT(id) DO UPDATE SET report=excluded.report
            """,[report.id,text])
        if report.abstractOnly == true {
            // Preserve a pre-upgrade retry even if the first action is a backfill.
            try db.run("""
                INSERT OR IGNORE INTO meta(key,value)
                SELECT 'feeds:coverageReport',value FROM meta WHERE key='feeds:report'
                  AND coalesce(json_extract(value,'$.abstractOnly'),0)=0
                """)
        } else {
            try db.run("INSERT OR REPLACE INTO meta(key,value) VALUES('feeds:coverageReport',?)",[text])
        }
        try db.run("INSERT OR REPLACE INTO meta(key,value) VALUES('feeds:report',?)",[text])
    }

    func newReport(_ rows: [[String: Any]], cutoff: Date, retry: Bool, run: String?) throws -> InboxRefreshReport {
        try setupRefresh()
        var prior: InboxRefreshReport?
        var selected = rows
        if retry {
            let text = try run.map { id in
                try db.val("SELECT report FROM inbox_refresh_runs WHERE id=?",[id]) as? String
            } ?? (try db.val("SELECT value FROM meta WHERE key IN ('feeds:coverageReport','feeds:report') ORDER BY key LIMIT 1") as? String)
            guard let text, let pending = PJ.parse(text)?.get("pending").array, !pending.isEmpty else {
                throw ApiError(404,"没有待补查的来源")
            }
            let ids = Set(pending.compactMap(\.string))
            selected = rows.filter { ids.contains($0.str("id") ?? "") }
            // Old single-report databases have only pending IDs. Their checkpoints
            // remain authoritative, but no previous cutoff or staged payload existed.
            if PJ.parse(text)?.has("id") == true {
                prior = try JSONDecoder().decode(InboxRefreshReport.self,from:Data(text.utf8))
            }
        }
        let id = UUID().uuidString
        var result = InboxRefreshReport(id:id,cutoff:prior?.cutoff ?? CoreTime.nowISO(cutoff),
                                        retryOf:prior?.id,scope:prior?.scope ?? id)
        for row in selected {
            guard let sid = row.str("id"), let kind = row.str("kind"), let value = row.str("value"),
                  let created = row.str("created_at") else { throw ApiError(400,"订阅资料不全") }
            let generation = row["generation"] as? Int64
            let key = InboxRefreshSource.key(sid,generation)
            let checkpoint = try db.val("SELECT value FROM meta WHERE key=?",[key]) as? String
            let revision = try db.val("SELECT value FROM meta WHERE key=?",[key+":revision"]) as? String
            var detail: InboxRefreshSource
            if let prior {
                guard let old = prior.details.first(where: { $0.matches(row) }),
                      old.checkpoint == checkpoint && old.revision == revision else { continue }
                detail = old
                detail.status = "pending"; detail.reason = nil; detail.errorCode = nil
                detail.probes = old.probes.map { probe in
                    var fresh = InboxRefreshProbe(issn:probe.issn, axis:probe.axis)
                    if probe.status == "complete" { fresh = probe; fresh.reused = true }
                    return fresh
                }
            } else {
                let ids = kind == "journal" ? Self.journalIDs(value) : []
                var (from, through) = Self.window(cutoff:cutoff,checkpoint:checkpoint,created:created)
                if ids.isEmpty {
                    from = kind == "cites" ? "" : Self.window(cutoff:cutoff.addingTimeInterval(-Double(Self.windowDays)*86400),
                                                               checkpoint:nil,created:nil).1
                }
                detail = InboxRefreshSource(id:sid,label:row.str("label") ?? value,from:from,through:through,
                                            kind:kind,value:value,created:created,generation:generation,
                                            checkpoint:checkpoint,revision:revision)
                detail.probes = ids.isEmpty ? [InboxRefreshProbe(issn:"",axis:"OpenAlex")] :
                    ids.flatMap { code in JournalFetch.axes.map { InboxRefreshProbe(issn:code,axis:$0.0) } }
            }
            result.details.append(detail)
        }
        guard !result.details.isEmpty else {
            throw ApiError(404, retry ? "这些来源已更新或订阅已变更，请检查最新记录" : "没有可更新的来源")
        }
        result.recount()
        try saveReport(result)
        return result
    }

    private struct Stage: Codable {
        let probe: InboxRefreshProbe
        let items: [Item]
    }
    func cachedProbe(scope:String, source:String, probe:String) throws -> (InboxRefreshProbe,[Item])? {
        guard let payload = try db.val("""
            SELECT payload FROM inbox_refresh_stage WHERE scope=? AND source=? AND probe=?
            """,[scope,source,probe]) as? Data,
              let staged = try? JSONDecoder().decode(Stage.self,from:payload),
              staged.probe.id == probe, staged.probe.status == "complete", staged.probe.pages > 0,
              staged.probe.received == staged.probe.total else { return nil }
        var receipt = staged.probe
        receipt.reused = true
        return (receipt,staged.items)
    }
    func stageProbe(_ probe: InboxRefreshProbe, items: [Item], scope:String, source:String) throws {
        let payload = try JSONEncoder().encode(Stage(probe:probe,items:items))
        try db.run("""
            INSERT OR REPLACE INTO inbox_refresh_stage(scope,source,probe,receipt,payload) VALUES(?,?,?,?,?)
            """,[scope,source,probe.id,String(decoding:try JSONEncoder().encode(probe),as:UTF8.self),payload])
    }
}
