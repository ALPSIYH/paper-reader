import Foundation
import ReaderSync

extension InboxEvent {
    static let confirmedProvider = "Crossref 与期刊 RSS"
}

private extension InboxEvent {
    var confirmsArchive: Bool {
        automaticBackfill && fields["verification"] == "crossref+rss"
    }
    var automaticBackfill: Bool { kind == "backfill" && fields["mode"] == "automatic" }

    // An automatic supplement has no authority to create an article or decide
    // its state. Bind it to independently projected metadata, never the cache.
    func matchesArticle(id: String, doi: String, title: String, sources: [String:Int64]) -> Bool {
        let doi = FeedsCore.doiOf(doi)
        guard fields["doi"] == doi, doi.hasPrefix("10."), doi.contains("/"),
              id == FeedsCore.itemID(.init(doi:doi)),
              let expected = fields["title"], !expected.isEmpty,
              let text = fields["abstract"], text.utf8.count <= 64_000,
              !text.isEmpty, let source = fields["source"] else { return false }
        if !source.isEmpty {
            guard let generation = sources[source], let stamp = fields["created"].flatMap(Int64.init),
                  stamp == generation || (stamp % 1000 == 0 && stamp == generation / 1000 * 1000)
            else { return false }
        }
        if title == expected { return true }
        func canonical(_ s:String) -> String {
            JournalFetch.plain(s).lowercased().components(separatedBy:CharacterSet.alphanumerics.inverted).joined()
        }
        let original = canonical(title)
        return !original.isEmpty && original == canonical(expected)
    }
}

/// The mobile research screen and the Mac database adapter share projection
/// and identifiers. Each device can discover a paper independently of decisions.
public enum ResearchCatalog {
    public static var statuses: [(key: String, label: String)] { CoreCollections.statuses }
    public static var sourceKinds: [String:String] { FeedsCore.kindNames }
    public static var noteMax: Int { CoreCollections.noteMax }
    public static var columnsMax: Int { CollectionReview.columnsMax }
    public struct Entry: Identifiable, Sendable {
        public let id: String, date: String, text: String
        let stamp: SyncStamp
    }
    public static func sortedLogs(_ state: SyncListState, store: SyncStore) throws -> [Entry] {
        try state.logs().map { log in
            let stamp = try store.get(SyncKey("log", state.id + "/" + log.id, "made"))?.stamp ?? .zero
            return Entry(id: log.id, date: log.val["date"]?.string ?? "", text: log.val["text"]?.string ?? "", stamp: stamp)
        }.sorted { $0.stamp == $1.stamp ? $0.id < $1.id : $0.stamp < $1.stamp }
    }
    public struct Feed: Identifiable, Sendable {
        public let id: String, kind: String, value: String, label: String
        public var payload: SyncObject {
            ["kind": .str(kind), "value": .str(value), "label": .str(label), "created": .int(created)]
        }
        let created: Int64
        public init?(id: String, payload: SyncObject) {
            guard let kind = payload["kind"]?.string, FeedsCore.kinds.contains(kind),
                  let value = payload["value"]?.string, !value.isEmpty, value.count <= FeedsCore.valueMax else { return nil }
            self.id = id; self.kind = kind; self.value = value; self.label = payload["label"]?.string ?? value
            self.created = payload["created"]?.int ?? 1
        }
    }
    public static func source(kind: String, value: String, label: String) -> Feed? {
        let input = DocsPy.strip(value), title = DocsPy.strip(label)
        let codes = kind == "journal" ? FeedsCore.journalIDs(input) : []
        let v = kind == "cites" ? FeedsCore.doiOf(input) : codes.isEmpty ? input : codes.joined(separator: ",")
        guard kind != "cites" || (v.hasPrefix("10.") && v.contains("/")) else { return nil }
        let id = "fs_" + String(DocsPy.sha1Hex(kind + "|" + PLPy.lower(v)).prefix(10))
        return Feed(id: id, payload: ["kind": .str(kind), "value": .str(v), "label": .str(title.isEmpty ? v : title), "created": .int(SyncTime.now())])
    }
    static func sourceValue(_ row: CoreDB.Row, created: Int64) -> SyncObject {
        ["kind": .str(row.str("kind") ?? ""), "value": .str(row.str("value") ?? ""),
         "label": .str(row.str("label") ?? ""), "created": .int(created)]
    }
    static func itemValue(_ row: CoreDB.Row, at: Int64) -> SyncObject {
        var val: SyncObject = ["state": .str(row.str("state") ?? "new"), "at": .int(at)]
        for field in ["title","doi","authors","journal","url"] { val[field] = row.str(field).map(SyncJSON.str) }
        if let year = row.int("year"), year > 0 { val["year"] = .int(Int64(year)) }
        val["sources"] = .arr(FeedsCore.ids(row.str("sources")).map(SyncJSON.str))
        return val
    }
    static func applyFeed(_ rows: [SyncItem], app: CoreApp, subscriptions: [String:Int64] = [:]) throws {
        guard let key = rows.first?.record.key else { return }
        let db = app.db, id = key.k
        if key.c == "feed" {
            func value(_ f: String) -> SyncObject? { rows.first { $0.record.key.f == f }?.record.val }
            if value("is")?["on"]?.int == 0 {
                if try db.val("SELECT 1 FROM feed_sources WHERE id=?", [id]) != nil { try FeedsCore(app).deleteSource(id) }
            } else if let v = value("made"), let s = Feed(id: id, payload: v) {
                if let old = try db.one("SELECT created_at FROM feed_sources WHERE id=?", [id]),
                   let created = SyncTime.ms(old["created_at"]), created / 1000 != s.created / 1000 {
                    // Offline unsubscribe + re-subscribe can be compacted to a
                    // single "made". Discard only the previous source's matches.
                    try FeedsCore(app).deleteSource(id)
                }
                try db.run("""
                    INSERT INTO feed_sources(id, kind, value, label, created_at, last_new) VALUES(?,?,?,?,?,0)
                    ON CONFLICT(id) DO UPDATE SET label=excluded.label, created_at=excluded.created_at
                    """, [id,s.kind,s.value,s.label,SyncTime.iso(s.created)])
            }
            return
        }

        let pending = rows.filter { !$0.applied }
        var onlySupplements = !pending.isEmpty
        for row in pending {
            let r=row.record
            let event = InboxEvent.from([r])[r.key.f]
            if event?.automaticBackfill == true { continue }
            onlySupplements = false
            if event?.kind == "backfill" {continue}
            if let event { try InboxEvent.save(db,id:id,key:r.key.f,event:event) }
        }
        guard id != InboxEvent.scope else {return}
        let old = try db.one("SELECT * FROM feed_items WHERE id=?", [id]).map { Candidate(row: $0) }
        if onlySupplements && old == nil { return }
        guard let c = project(id: id, records: rows.map(\.record), local: old, subscriptions: subscriptions) else {
            if onlySupplements { return }
            // A reset of the last decision after its source disappeared leaves no candidate.
            if rows.contains(where: { $0.record.key.f == "is" && $0.record.val["on"]?.int == 0 }) {
                try db.run("DELETE FROM feed_items WHERE id=?", [id])
            }
            return
        }
        // A supplement can arrive before its discovery. Persist its history
        // only once the article is independently present and the text accepted.
        for (key,event) in c.inbox.events where event.kind == "backfill" {
            try InboxEvent.save(db,id:id,key:key,event:event)
        }
        if onlySupplements {
            // Do not rewrite NULL state_at, reorder sources, or reopen a choice.
            if old?.abstract.isEmpty == true, !c.abstract.isEmpty,
               c.inbox.events.values.contains(where: { $0.automaticBackfill && $0.fields["abstract"] == c.abstract }) {
                try db.run("UPDATE feed_items SET abstract=? WHERE id=? AND coalesce(abstract,'')=''", [c.abstract,id])
            }
            return
        }
        let state = c.value["state"]?.string ?? "new"
        let at = state == "new" ? nil : c.value["at"]?.int.map(SyncTime.iso)
        // Never write oa_url from a remote record. Only a local lookup can grant
        // permission to the PDF downloader. Metadata cannot clear a decision.
        try db.run("""
            INSERT INTO feed_items(id, doi, title, authors, journal, year, published, url, abstract, title_zh, abstract_zh,
                                   sources, first_seen, state, state_at)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET title=excluded.title, doi=excluded.doi, authors=excluded.authors, journal=excluded.journal,
                year=excluded.year, published=excluded.published, url=excluded.url, abstract=excluded.abstract,
                title_zh=excluded.title_zh, abstract_zh=excluded.abstract_zh, sources=excluded.sources,
                state=excluded.state, state_at=excluded.state_at
            """, [id, c.doi, c.title, c.authors, c.journal, c.year, c.published, c.url, c.abstract, c.titleZh, c.abstractZh,
                  FeedsCore.dump(c.sources), SyncTime.iso(c.seen), state, at])
        for project in c.projects {
            try db.run("INSERT OR IGNORE INTO inbox_links(item,project) VALUES(?,?)",[id,project])
        }
    }
    public struct Candidate: Identifiable, Sendable {
        public let id: String, title: String, authors: String, journal: String, doi: String, abstract: String, url: String, year: Int
        public let titleZh: String, abstractZh: String, published: String
        public let oa: String, sources: [String]
        public let value: SyncObject
        public let seen: Int64
        var inbox: InboxProjection
        public var days:[String] { inbox.days }
        public var note:String { inbox.note }
        public var projects:[String] { inbox.projects }
        public var extra:String { inbox.extra }
        public var conflict:Bool { inbox.conflict }
        public var history:[String] { inbox.history }
        let matches: [String:Int64]
        public init(id: String, value: SyncObject, abstract: String = "", oa: String = "",
                    titleZh: String = "", abstractZh: String = "", published: String = "", seen: Int64 = 1, matches: [String:Int64] = [:]) {
            self.inbox = InboxProjection([:],seen:seen,abstract:abstract,title:value["title"]?.string ?? "",legacy:value["state"]?.string ?? "new")
            self.id = id; self.value = value; self.abstract = abstract; self.oa = oa
            self.titleZh = titleZh; self.abstractZh = abstractZh; self.published = published
            self.seen = seen; self.matches = matches
            title = value["title"]?.string ?? ""; authors = value["authors"]?.string ?? ""
            journal = value["journal"]?.string ?? ""; doi = value["doi"]?.string ?? ""
            url = value["url"]?.string ?? ""; year = Int(value["year"]?.int ?? 0)
            sources = (value["sources"]?.array ?? []).compactMap(\.string)
        }
        init(row: CoreDB.Row, matches: [String:Int64] = [:]) {
            self.init(id: row.str("id") ?? "", value: itemValue(row, at: SyncTime.ms(row["state_at"]) ?? 1),
                      abstract: row.str("abstract") ?? "", oa: row.str("oa_url") ?? "",
                      titleZh: row.str("title_zh") ?? "", abstractZh: row.str("abstract_zh") ?? "",
                      published: row.str("published") ?? "", seen: SyncTime.ms(row["first_seen"]) ?? 1, matches: matches)
        }
        var metadata: SyncObject {
            var v = value.without(["sources","state","at"])
            for (field, text) in [("title_zh",titleZh),("abstract_zh",abstractZh),("abstract",abstract),("published",published)] where !text.isEmpty {
                v[field] = .str(text)
            }
            return v
        }
    }

    // Keep a sparse answer (e.g. a title-only index hit) from replacing an
    // earlier, verified translation or abstract. A later hit may fill any gap.
    private static func fill(_ value: inout SyncObject, from other: SyncObject) {
        for field in other.fields where value[field.key] == nil || value[field.key]?.string == "" {
            if field.key == "abstract_zh", let source = value["abstract"]?.string,
               !source.isEmpty, source != other["abstract"]?.string { continue }
            value[field.key] = field.value
        }
    }

    static func publish(_ c: Candidate, source: String, created: Int64, store: SyncStore, recorder: SyncRecorder, at: Int64) throws {
        guard !c.title.isEmpty else { return }
        let k = SyncKey("feeditem", c.id, "discovery." + source)
        let old = try store.get(k)?.val
        var value: SyncObject = ["created": .int(created), "seen": .int(c.seen)]
        if let old, old["created"]?.int == created { value = old }
        fill(&value, from: c.metadata)
        guard value != old else { return }
        if let record = try recorder.write(k, value, at: at) { try store.land(record) }
    }

    private static func activeGenerations(_ sourceIDs: Set<String>, store: SyncStore) throws -> [String:Int64] {
        var subscriptions = [String:Int64]()
        for sid in sourceIDs {
            guard try store.get(SyncKey("feed",sid,"is"))?.val["on"]?.int != 0,
                  let made = try store.get(SyncKey("feed",sid,"made")) else { continue }
            subscriptions[sid] = made.val["created"]?.int ?? 1
        }
        return subscriptions
    }

    /// Called inside the current mobile engine transaction. The CoreApp cache
    /// outlives individual sync folders. Only this fetch's exact matches for
    /// this subscription can be published into the current journal.
    public static func publish(_ candidates: [Candidate], sourceIDs: Set<String>, store: SyncStore, recorder: SyncRecorder) throws {
        let subscriptions = try activeGenerations(sourceIDs,store:store)
        let now = SyncTime.now()
        for c in candidates {
            for (key,event) in c.inbox.events where event.kind=="hit" {
                guard let source=event.fields["source"],subscriptions[source] != nil,
                      c.matches[source]==subscriptions[source] else {continue}
                try InboxEvent.write(c.id,key:key,event:event,store:store,recorder:recorder)
            }
            for (sid,created) in c.matches where subscriptions[sid] == created {
                try publish(c,source:sid,created:created,store:store,recorder:recorder,at:now)
            }
        }
        // A paper first seen in this very refresh now has a discovery to bind to.
        try publishBackfills(candidates,subscriptions:subscriptions,store:store,recorder:recorder)
    }

    /// A standalone retry must not publish cached discoveries or advance coverage.
    public static func publishBackfills(_ candidates: [Candidate], sourceIDs: Set<String>, store: SyncStore, recorder: SyncRecorder) throws {
        let subscriptions = try activeGenerations(sourceIDs,store:store)
        try publishBackfills(candidates,subscriptions:subscriptions,store:store,recorder:recorder)
    }

    private static func publishBackfills(_ candidates: [Candidate], subscriptions: [String:Int64], store: SyncStore, recorder: SyncRecorder) throws {
        for c in candidates {
            let events = c.inbox.events.filter { $0.value.kind == "backfill" }
            for (key,event) in events.sorted(by: { $0.value.at == $1.value.at ? $0.key < $1.key : $0.value.at < $1.value.at }) {
                let sid = event.fields["source"] ?? ""
                guard sid.isEmpty || subscriptions[sid].map(String.init) == event.fields["created"],
                      try store.get(SyncKey("feeditem",c.id,key)) == nil else { continue }
                let records = try store.items(c:"feeditem",k:c.id).map(\.record)
                guard let current = project(id:c.id,records:records,local:nil,subscriptions:subscriptions),
                      current.abstract.isEmpty, !current.conflict, current.extra != "unavailable" || event.confirmsArchive else { continue }
                if event.automaticBackfill {
                    guard sid.isEmpty || current.sources.contains(sid),
                          event.matchesArticle(id:c.id,doi:current.doi,title:current.title,sources:subscriptions)
                    else { continue }
                } else {
                    // The Mac's state_at in SQLite has only second precision. A
                    // choice event retains the exact milliseconds shown to iOS.
                    guard let saved=records.first(where: { $0.key.f == "state" })?.val,
                          saved["state"]?.string=="waiting",
                          current.value["state"]?.string=="waiting",
                          String(current.value["at"]?.int ?? 0)==event.fields["choice"],
                          let doi=event.fields["doi"],!doi.isEmpty,
                          event.matchesArticle(id:c.id,doi:current.doi,title:current.title,sources:subscriptions),
                          FeedsCore.doiOf(saved["doi"]?.string ?? "")==doi,
                          !records.contains(where: { $0.key.f == "is" && $0.val["on"]?.int == 0 }) else {continue}
                }
                try InboxEvent.write(c.id,key:key,event:event,store:store,recorder:recorder)
            }
        }
    }

    /// Shared projection. Discoveries affect only metadata and membership. A
    /// decision belongs to the paper, including when its source is removed.
    private static func project(id: String, records: [SyncRecord], local: Candidate?, subscriptions: [String:Int64]) -> Candidate? {
        let reset = records.contains { $0.key.f == "is" && $0.val["on"]?.int == 0 }
        let state = records.first { $0.key.f == "state" }?.val
        guard id != InboxEvent.scope else {return nil}
        var events=InboxEvent.from(records)
        let supplements=events.filter { $0.value.kind == "backfill" }
        for key in supplements.keys { events.removeValue(forKey:key) }
        let archive=events["archive"]
        var decision = reset ? "new" : state?["state"]?.string ?? local?.value["state"]?.string ?? archive?.fields["default"] ?? "new"
        guard (FeedsCore.states + ["fetched"]).contains(decision) else { return nil }
        let findings = records.filter {
            guard $0.key.field == "discovery", let sid = $0.key.param, let created = $0.val["created"]?.int else { return false }
            return subscriptions[sid] == created
        }.sorted { $0.stamp > $1.stamp }
        var sources = Set(findings.compactMap { $0.key.param })
        // Explicit decisions from previous versions may not have discoveries.
        let prior = (state?["sources"]?.array ?? []).compactMap(\.string)
        for sid in (local?.sources ?? []) + prior where subscriptions[sid] != nil {
            if !records.contains(where: { $0.key.f == "discovery." + sid }) { sources.insert(sid) }
        }
        if decision=="new", sources.isEmpty, archive != nil, !events.values.contains(where:{$0.kind=="choice"}) {decision="archived"}
        guard decision != "new" || !sources.isEmpty || archive != nil else { return nil }
        var meta = local?.metadata ?? SyncObject()
        if archive?.value == "unavailable", local?.value["state"] == nil {
            // A phone cache entry is a discovery, not the projected archive.
            meta = meta.without(["abstract","abstract_zh"])
        }
        // Discovery can overlap an imported archive. It must not silently
        // override a protected availability flag or attach text to a retitled work.
        func addMetadata(_ source:SyncObject) {
            let title = archive?.fields["title"] ?? meta["title"]?.string ?? ""
            let doi = archive?.fields["doi"] ?? meta["doi"]?.string ?? ""
            if source["abstract"] == nil && source["abstract_zh"] == nil {fill(&meta,from:source); return}
            let sameWork = (title.isEmpty || JournalFetch.sameTitle(title,source["title"]?.string ?? "")) &&
                (doi.isEmpty || FeedsCore.doiOf(doi) == FeedsCore.doiOf(source["doi"]?.string ?? ""))
            var incoming = source
            if archive?.value == "unavailable" || !sameWork {
                incoming = source.without(["abstract","abstract_zh"])
            }
            fill(&meta,from:incoming)
        }
        for finding in findings { addMetadata(finding.val) }
        if let state { addMetadata(state) }
        if let a=archive {
            for (key,v) in a.fields where meta[key]==nil || meta[key]?.string=="" {
                if key == "abstract_zh", let source = meta["abstract"]?.string,
                   !source.isEmpty, source != a.fields["abstract"] { continue }
                if key=="year",let n=Int64(v){meta[key] = .int(n)}
                else if key != "default" {meta[key] = .str(v)}
            }
        }
        // A choice retains the article's text even after unsubscribing.
        if decision != "new" {
            for record in records where record.key.field == "discovery" { addMetadata(record.val) }
        }
        guard let title = meta["title"]?.string, !title.isEmpty else { return nil }
        let at = state?["at"]?.int ?? local?.value["at"]?.int ?? 1
        let seen = [findings.compactMap { $0.val["seen"]?.int }.min(), local?.seen, archive?.at].compactMap{$0}.filter{$0>1}.min() ?? at
        var detail=InboxProjection(events,seen:seen,abstract:meta["abstract"]?.string ?? "",title:title,legacy:decision)
        if !supplements.isEmpty, !detail.conflict, let doi=meta["doi"]?.string {
            var anchors = subscriptions.filter { sources.contains($0.key) }
            // Retained articles keep their original metadata after unsubscribing.
            if decision != "new" {
                for record in records where record.key.field == "discovery" {
                    if let sid = record.key.param, subscriptions[sid] == nil { anchors[sid] = record.val["created"]?.int }
                }
            }
            let known = meta["abstract"]?.string ?? ""
            let eligible = supplements.filter { key,event in
                if !event.automaticBackfill {
                    // Preserve a completed hold after a later decision, but a
                    // cancelled and newly requested hold has a different stamp.
                    let choice = event.fields["choice"].flatMap(Int64.init)
                    let stamp = detail.choiceTime ?? at
                    let held = (detail.choice ?? decision) == "waiting"
                    let completed = events.values.contains { $0.kind == "choice" && $0.value == "waiting" && $0.at == choice && event.at <= stamp }
                    guard !reset, (held && choice == stamp) || (!held && completed) else {return false}
                }
                return key.hasPrefix("hit.") && (archive?.value != "unavailable" || event.confirmsArchive) &&
                (known.isEmpty || known == event.fields["abstract"]) &&
                event.matchesArticle(id:id,doi:doi,title:title,sources:anchors)
            }
            if let (key,event) = eligible.min(by:{ $0.value.at == $1.value.at ? $0.key < $1.key : $0.value.at < $1.value.at }),
               let text = event.fields["abstract"] {
                meta["abstract"] = .str(text)
                events[key] = event
                detail = InboxProjection(events,seen:seen,abstract:text,title:title,legacy:decision)
            }
        }
        // A later legacy client can update the state without creating an action.
        // Compare the journal stamps, not the second-resolution dates in its payload.
        let actionStamp = records.filter { events[$0.key.f]?.kind=="choice" }.map { $0.stamp }.max() ?? .zero
        let stateStamp = records.first { $0.key.f == (reset ? "is":"state") }?.stamp ?? .zero
        let followsAction = actionStamp >= stateStamp || detail.conflict || decision=="waiting" || decision==detail.choice
        if let choice=detail.choice, followsAction {decision=choice}
        var value: SyncObject = ["title": .str(title), "state": .str(decision), "at": .int(followsAction ? (detail.choiceTime ?? at) : at),
                                 "sources": .arr(sources.sorted().map(SyncJSON.str))]
        for field in ["doi","authors","journal","year"] { value[field] = meta[field] }
        if let text = meta["url"]?.string, let url = URL(string:text), let scheme = url.scheme?.lowercased(),
           ["http","https"].contains(scheme), url.host?.isEmpty == false {
            value["url"] = .str(text)
        }
        var item = Candidate(id:id, value:value, abstract:meta["abstract"]?.string ?? "", oa:local?.oa ?? "",
                         titleZh:meta["title_zh"]?.string ?? "", abstractZh:meta["abstract_zh"]?.string ?? "",
                         published:meta["published"]?.string ?? "", seen:seen)
        item.inbox=detail
        return item
    }

    public static func candidate(_ id:String,store:SyncStore,feeds:[Feed],cached:Candidate?) throws -> Candidate? {
        let records=try store.items(c:"feeditem",k:id).map(\.record)
        let generations=Dictionary(uniqueKeysWithValues:feeds.map{($0.id,$0.created)})
        var local:Candidate?
        if let cached,cached.id==id {
            let matching=cached.matches.filter{generations[$0.key]==$0.value}
            if !matching.isEmpty || records.contains(where:{$0.key.field=="discovery" && $0.key.param.flatMap { generations[$0] } == $0.val["created"]?.int}) {
                // A local fetch supplies metadata, never a decision. Its default
                // "new" must not resurrect an article from the archive.
                var value=cached.value.without(["state"])
                value["sources"] = .arr(matching.keys.map(SyncJSON.str))
                local=Candidate(id:id,value:value,abstract:cached.abstract,oa:cached.oa,titleZh:cached.titleZh,abstractZh:cached.abstractZh,published:cached.published,seen:cached.seen)
            }
        }
        return project(id:id,records:records,local:local,subscriptions:generations)
    }
    public static func candidates(_ store: SyncStore, feeds: [Feed], cached: [Candidate]) throws -> [Candidate] {
        let generations = Dictionary(uniqueKeysWithValues: feeds.map { ($0.id,$0.created) })
        var records = Dictionary(grouping:try store.items(c:"feeditem",f:nil).map(\.record), by:{ $0.key.k })
        var local = [String:Candidate]()
        for candidate in cached {
            let matching = candidate.matches.filter { generations[$0.key] == $0.value }
            // A new batch can omit an older hit. Its local download link is
            // still usable if this journal already contains that same hit.
            let present = records[candidate.id]?.contains { record in
                guard record.key.field == "discovery", let source = record.key.param,
                      let created = record.val["created"]?.int else { return false }
                return generations[source] == created
            } ?? false
            guard !matching.isEmpty || present else { continue }
            var value = candidate.value.without(["state"])
            value["sources"] = .arr(matching.keys.map(SyncJSON.str))
            local[candidate.id] = Candidate(id:candidate.id, value:value, abstract:candidate.abstract, oa:candidate.oa,
                                            titleZh:candidate.titleZh, abstractZh:candidate.abstractZh, published:candidate.published, seen:candidate.seen)
            if records[candidate.id] == nil { records[candidate.id] = [] }
        }
        return records.compactMap { id, rows in
            project(id:id, records:rows, local:local[id], subscriptions:generations)
        }.sorted {
            if $0.days.last != $1.days.last {return ($0.days.last ?? "") > ($1.days.last ?? "")}
            return $0.seen != $1.seen ? $0.seen > $1.seen : $0.id < $1.id
        }
    }

    public static func cached(_ app: CoreApp) throws -> [Candidate] {
        try CoreDocs.shared(app).sync {
            var matches = [String:[String:Int64]]()
            let markers = try app.db.all("SELECT key,value FROM meta WHERE key GLOB 'feeds:match*:*'")
            let generations = Dictionary(uniqueKeysWithValues: markers.compactMap { row -> (String,Int64)? in
                guard let key = row.str("key"), key.hasPrefix("feeds:matchCreated:"), let t = Int64(row.str("value") ?? "") else { return nil }
                return (String(key.dropFirst("feeds:matchCreated:".count)),t)
            })
            for marker in markers {
                guard let key = marker.str("key"), key.hasPrefix("feeds:matches:") else { continue }
                let sid = String(key.dropFirst("feeds:matches:".count))
                guard let created = generations[sid] else { continue }
                for id in FeedsCore.ids(marker.str("value")) { matches[id, default: [:]][sid] = created }
            }
            let all=try InboxEvent.read(app.db)
            return try app.db.all("SELECT * FROM feed_items ORDER BY first_seen DESC, id").map { row in
                var c=Candidate(row:row, matches:matches[row.str("id") ?? ""] ?? [:])
                c.inbox=InboxProjection(all[c.id] ?? [:],seen:c.seen,abstract:c.abstract,title:c.title,legacy:c.value["state"]?.string ?? "new")
                return c
            }
        }
    }
    public static func fetch(_ source: Feed, using app: CoreApp, cutoff: Date = Date()) throws -> Int {
        let feeds = FeedsCore(app)
        do {
            return try feeds.fetch(["id": source.id,"kind":source.kind,"value":source.value,"label":source.label,
                                    "created_at":SyncTime.iso(source.created),"cutoff":cutoff,"saveMatches":true,
                                    "generation":source.created])
        } catch let error as ApiError {
            throw NSError(domain: "PaperReader.Feeds", code: error.status, userInfo: [NSLocalizedDescriptionKey:error.message])
        }
    }
}

public extension ResearchCatalog {
    static func personal(_ note: String, reviewed: Bool) -> String {
        reviewed ? CoreCollections.noteParts(note).own : note
    }
    static func note(_ note: String, personal: String, reviewed: Bool) -> String {
        CoreCollections.ownNote(note, personal, hasReview: reviewed)
    }
    static func reviewBody(_ text: String) -> String { CoreCollections.noteParts(text).review }
    static var columnPrompt: String { CollectionReview.columnSystem }
    static func checkedCell(_ raw: String, source: String) throws -> String {
        guard let object = JobsSummary.parseJSON(raw), let value = object.get("value").string, !DocsPy.strip(value).isEmpty else {
            throw NSError(domain: "Reader.Research", code: 1, userInfo: [NSLocalizedDescriptionKey: "未返回有效的对照结果，原内容已保留。"])
        }
        let quote = DocsPy.prefix(DocsPy.strip(object.get("quote").string ?? ""),600)
        // A reading manuscript is not a paginated facsimile. Never promote a model's page guess to a verified PDF citation.
        let exact = !quote.isEmpty && source.contains(quote)
        return PJ.obj([("value",.str(DocsPy.prefix(value,600))),("page",.null),("quote",.str(quote)),
                       ("verified",.bool(exact)),("source",.str("digest"))]).dumps(compact:true)
    }
}

public extension ResearchCatalog {
    /// Only a locally fetched OpenAlex URL is eligible, never a URL sent in a sync item.
    /// The receiver remains responsible for importing the result before recording "fetched".
    static func retrieve(_ id: String, using app: CoreApp) throws -> (name: String, pdf: Data) {
        let feeds = FeedsCore(app)
        do {
            let source = try feeds.core.sync { try feeds.fetching(id) }
            let data = try feeds.download(source.url)
            let unsafe = CharacterSet.controlCharacters.union(CharacterSet(charactersIn:"/\\:"))
            let filename = source.name.components(separatedBy:unsafe).joined(separator:"-")
            return (filename.hasPrefix(".") ? "document.pdf" : filename, data)
        } catch let error as ApiError {
            throw NSError(domain:"PaperReader.Feeds",code:error.status,userInfo:[NSLocalizedDescriptionKey:error.message])
        }
    }
}
