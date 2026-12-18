import Foundation
import ReaderSync

/// The mobile research screen and the Mac database adapter share projection
/// and identifiers. Candidates still come from FeedsCore on each device.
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
        let v = kind == "cites" ? FeedsCore.doiOf(input) : input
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
    static func applyFeed(_ rows: [SyncItem], app: CoreApp) throws {
        guard let key = rows.first?.record.key else { return }
        let db = app.db, id = key.k
        func value(_ f: String) -> SyncObject? { rows.first { $0.record.key.f == f }?.record.val }
        let active = value("is")?["on"]?.int != 0
        if key.c == "feed" {
            if !active {
                if try db.val("SELECT 1 FROM feed_sources WHERE id=?", [id]) != nil { try FeedsCore(app).deleteSource(id) }
            } else if let v = value("made"), let s = Feed(id: id, payload: v) {
                try db.run("""
                    INSERT INTO feed_sources(id, kind, value, label, created_at, last_new) VALUES(?,?,?,?,?,0)
                    ON CONFLICT(id) DO UPDATE SET label=excluded.label
                    """, [id,s.kind,s.value,s.label,SyncTime.iso(s.created)])
            }
        } else if !active {
            try db.run("UPDATE feed_items SET state='new', state_at=NULL WHERE id=?", [id])
        } else if let v = value("state"), let state = v["state"]?.string, (FeedsCore.states + ["fetched"]).contains(state) {
            let date = SyncTime.iso(v["at"]?.int ?? 1)
            let sources = FeedsCore.dump((v["sources"]?.array ?? []).compactMap(\.string))
            try db.run("""
                INSERT INTO feed_items(id, doi, title, authors, journal, year, url, sources, first_seen, state, state_at)
                VALUES(?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET state=excluded.state,state_at=excluded.state_at
                """, [id,v["doi"]?.string,v["title"]?.string ?? "",v["authors"]?.string,v["journal"]?.string,v["year"]?.int,v["url"]?.string,sources,date,state,date])
        }
    }
    public struct Candidate: Identifiable, Sendable {
        public let id: String, title: String, authors: String, journal: String, doi: String, abstract: String, url: String, year: Int
        public let oa: String, sources: [String]
        public let value: SyncObject
        public init(id: String, value: SyncObject, abstract: String = "", oa: String = "") {
            self.id = id; self.value = value; self.abstract = abstract; self.oa = oa
            title = value["title"]?.string ?? ""; authors = value["authors"]?.string ?? ""
            journal = value["journal"]?.string ?? ""; doi = value["doi"]?.string ?? ""
            url = value["url"]?.string ?? ""; year = Int(value["year"]?.int ?? 0)
            sources = (value["sources"]?.array ?? []).compactMap(\.string)
        }
    }
    /// Mobile keeps its own cache of fresh search results. The sync journal
    /// retains source definitions and decisions, never full downloaded abstracts.
    public static func cached(_ app: CoreApp) throws -> [Candidate] {
        try app.db.all("SELECT * FROM feed_items ORDER BY published DESC, first_seen DESC, id").map { row in
            Candidate(id: row.str("id") ?? "", value: itemValue(row, at: 1), abstract: row.str("abstract") ?? "", oa: row.str("oa_url") ?? "")
        }
    }
    public static func fetch(_ source: Feed, using app: CoreApp) throws -> Int {
        let feeds = FeedsCore(app)
        do {
            return try feeds.fetch(["id": source.id,"kind":source.kind,"value":source.value,"label":source.label])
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
