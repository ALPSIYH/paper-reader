import Foundation
import ReaderSync

// Research data is independent of list membership. In particular, older phones
// touching the title or order must never erase project fields or a stored review.
extension CoreSync {
    func seedResearch(_ r: SyncRecorder) throws {
        if try SyncTables.ctl(db,"inbox_history_v1") == nil {
            for row in try db.all("SELECT item,field,payload,at FROM inbox_events") {
                let key = SyncKey("feeditem",row.str("item") ?? "",row.str("field") ?? "")
                if try store.get(key) == nil {
                    try r.adopt(key, ["j":.str(row.str("payload") ?? "")], t:max(1,Int64(row.int("at") ?? 1)))
                }
            }
            try SyncTables.setCtl(db,"inbox_history_v1","1")
        }
        guard try SyncTables.ctl(db, "research_v1") == nil else { return }
        // Older versions retained these records without projecting them.
        try db.run("""
            UPDATE sync_items SET applied=0, lt=t, ld=d, lval=val WHERE applied=1 AND
              (c IN ('log','col','feed','feeditem') OR
               (c='list' AND (f IN ('kind','rule','note','review') OR f LIKE 'attr.%')))
            """)
        for table in ["collections", "collection_reviews", "collection_columns", "feed_sources", "feed_items"] {
            let idColumn = table.hasPrefix("feed_") ? "id" : "playlist_id"
            let col = table == "collection_columns" ? ",name" : ""
            let filter = table == "feed_items" ? " WHERE state<>'new'" : ""
            for row in try db.all("SELECT \(idColumn)\(col) FROM \(table)\(filter)") {
                guard let id = row.str(idColumn), try !busy(table, id) else { continue }
                try recordResearch(table, id: id, name: row.str("name") ?? "", recorder: r, at: 1, seed: true)
            }
        }
        try SyncTables.setCtl(db, "research_v1", "1")
    }

    func recordResearch(_ table: String, id: String, name: String, recorder: SyncRecorder, at: Int64, seed: Bool) throws {
        if table == "inbox_events" {
            let key = SyncKey("feeditem",id,name)
            guard let text = try db.val("SELECT payload FROM inbox_events WHERE item=? AND field=?",[id,name]) as? String,
                  try store.get(key)?.val["j"]?.string != text else { return }
            guard let record = try recorder.write(key, ["j":.str(text)],at:at) else { throw ApiError(413,"收件箱记录过长，未能同步") }
            try store.land(record)
            return
        }
        if !table.hasPrefix("feed_"), try db.val("SELECT 1 FROM playlists WHERE id=?", [id]) == nil { return }
        func put(_ k: SyncKey, _ obj: SyncObject?, _ stamp: Int64 = 1) throws {
            let last = try store.landed(k)
            guard let obj else {
                if !seed, let last, !last.val.isCleared {
                    try recorder.write(k, .cleared, base: last.stamp, at: at)
                }
                return
            }
            if seed {
                // During a fresh join the remote snapshot is read before adoption.
                // Let local research with a demonstrably later edit participate in
                // the same merge. Unknown/equal times must not revive a cleared field.
                if let remote = try store.get(k) {
                    guard remote.val != obj, stamp > 1, stamp > remote.t else { return }
                }
                try recorder.adopt(k, obj, t: max(1,stamp))
            } else if last?.val != obj {
                try recorder.write(k, obj, base: last?.stamp, at: at)
            }
        }
        func visible(_ kind: String, _ key: String, _ on: Bool) throws {
            guard !seed else { return }
            let k = SyncKey(kind, key, "is"), v = try store.landed(k)
            if !on && v == nil {
                let primary = SyncKey(kind, key, kind == "feeditem" ? "state" : "made")
                if try store.landed(primary) == nil { return }
            }
            if (v?.val["on"]?.int != 0) != on { try put(k, ["on": on ? 1 : 0]) }
        }
        func list(_ field: String) -> SyncKey { SyncKey("list", id, field) }
        switch table {
        case "collections":
            let row = try db.one("SELECT * FROM collections WHERE playlist_id=?", [id])
            let t = SyncTime.ms(row?["updated_at"]) ?? 1
            try put(list("kind"), row?.str("kind").map { ["v": .str($0)] }, t)
            try put(list("rule"), row?.str("rule").map { ["j": .str($0)] }, t)
            let nt = SyncTime.ms(row?["note_updated_at"]) ?? t
            try put(list("note"), row?.str("note").map { ["text": .str($0), "at": .int(nt)] }, nt)
            let attrs = row?.str("attrs") ?? "{}"
            guard case .obj(let values)? = PJ.parse(attrs) else { return }
            var keys = Set<String>()
            for (key,v) in values where !key.isEmpty && key != "log" {
                keys.insert(key)
                try put(list("attr." + key), ["j": .str(v.dumps(compact: true))], t)
            }
            if !seed {
                for item in try store.items(c: "list", k: id) {
                    let key = item.record.key
                    if key.field == "attr", let param = key.param, !keys.contains(param) { try put(key, nil) }
                }
            }
            // The existing editor stores an ordered array without IDs. Preserve
            // synced IDs by matching equal entries once, including duplicates.
            var previous = try SyncMerge.listState(id, in: landed()).logs()
            var seen: [String:Int] = [:]
            for log in CoreCollections.project(attrs).log {
                let val: SyncObject = ["text": .str(log.text), "date": .str(log.date)]
                let hash = SyncID.oldLog(list: id, date: log.date, text: log.text, same: 0)
                let same = seen[hash, default: 0]
                seen[hash] = same + 1
                if let index = previous.firstIndex(where: { $0.val == val }) {
                    previous.remove(at: index)
                    continue
                }
                let key = id + "/" + (seed ? SyncID.oldLog(list: id, date: log.date, text: log.text, same: same) : SyncID.newLog())
                try put(SyncKey("log", key, "made"), val, t)
            }
            if !seed { for old in previous { try visible("log", id + "/" + old.id, false) } }
        case "collection_reviews":
            guard let row = try db.one("SELECT * FROM collection_reviews WHERE playlist_id=?", [id]) else {
                try put(list("review"), nil); return
            }
            let t = SyncTime.ms(row["generated_at"]) ?? 1
            var obj: SyncObject = ["generated_at": .int(t)]
            for col in ["text","paper_ids","model","options","sources","stats"] { obj[col] = row.str(col).map(SyncJSON.str) }
            try put(list("review"), obj, t)
        case "collection_columns":
            let key = id + "/" + SyncID.column(name)
            guard let row = try db.one("SELECT * FROM collection_columns WHERE playlist_id=? AND name=?", [id,name]),
                  let question = row.str("question") else { try visible("col", key, false); return }
            let created = SyncTime.ms(row["created_at"]) ?? 1
            try visible("col", key, true)
            try put(SyncKey("col", key, "made"), ["created": .int(created), "name": .str(name), "question": .str(question)], created)
            if case .obj(let cells)? = row.str("cells").flatMap({ PJ.parse($0) }) {
                for (pid,cell) in cells {
                    try put(SyncKey("col", key, "cell." + SyncID.paper(pid)),
                            ["qh": .str(SyncID.question(question)), "j": .str(cell.dumps(compact: true))], SyncTime.ms(row["updated_at"]) ?? created)
                }
            }
        case "feed_sources":
            guard let row = try db.one("SELECT * FROM feed_sources WHERE id=?", [id]) else {
                try visible("feed", id, false); return
            }
            try visible("feed", id, true)
            let created = SyncTime.ms(row["created_at"]) ?? 1
            try put(SyncKey("feed", id, "made"), ResearchCatalog.sourceValue(row, created: created), created)
        case "feed_items":
            if name == "discovery" {
                // This trigger is distinct from the state trigger. Even the
                // first metadata insert must never reset a remote decision.
                guard let row = try db.one("SELECT * FROM feed_items WHERE id=?", [id]) else { return }
                let candidate = ResearchCatalog.Candidate(row: row)
                for sid in candidate.sources {
                    guard let source = try db.one("SELECT created_at FROM feed_sources WHERE id=?", [sid]) else { continue }
                    let created = SyncTime.ms(source["created_at"]) ?? 1
                    let remote = try store.get(SyncKey("feed",sid,"made"))?.val["created"]?.int
                    let generation = remote.flatMap { $0 / 1000 == created / 1000 ? $0 : nil } ?? created
                    try ResearchCatalog.publish(candidate,source:sid,created:generation,store:store,recorder:recorder,at:at)
                }
                return
            }
            guard let row = try db.one("SELECT * FROM feed_items WHERE id=?", [id]), row.str("state") != "new" else {
                try visible("feeditem", id, false); return
            }
            try visible("feeditem", id, true)
            let t = SyncTime.ms(row["state_at"]) ?? at
            try put(SyncKey("feeditem", id, "state"), ResearchCatalog.itemValue(row, at: t), t)
        default: break
        }
    }

    func landResearch(_ state: SyncListState, _ pending: [SyncItem], _ alias: SyncAlias) throws {
        let id = state.id
        let changes = pending.map(\.record.key)
        func changed(_ f: String) -> Bool { changes.contains { $0.c == "list" && $0.field == f } }
        func pendingColumn(_ name: String) -> Bool { changes.contains { $0.c == "col" && $0.tail == name } }
        func paper(_ uid: String) -> String {
            let canon = alias.canon(uid)
            return canon.hasPrefix("paper:") ? String(canon.dropFirst(6)) : String(uid.dropFirst(6))
        }
        if changed("kind") || changed("note") || changed("rule") || changed("attr") || changes.contains(where: { $0.c == "log" }) {
            let col = CoreCollections(app)
            var m = try col.meta(id)
            if changed("kind") {
                let kind = state.field("kind")?["v"]?.string ?? "list"
                if CoreCollections.kinds.contains(kind) { m.kind = kind }
            }
            if changed("rule") { m.rule = state.field("rule")?["j"]?.string }
            if changed("note") {
                m.note = state.field("note")?["text"]?.string
                m.noteAt = state.field("note")?["at"]?.int.map(SyncTime.iso)
            }
            if changed("attr") || changes.contains(where: { $0.c == "log" }) {
                var values: [(String,PJ)] = []
                if case .obj(let o)? = m.attrs.flatMap({ PJ.parse($0) }) { values = o }
                for key in changes where key.c == "list" && key.field == "attr" {
                    guard let param = key.param, param != "log" else { continue }
                    let obj = state.field(key.f)?["j"]?.string
                    let json = obj.flatMap { PJ.parse($0) }
                    guard obj == nil || json != nil else { continue }
                    values.removeAll { $0.0 == param }
                    if let json { values.append((param,json)) }
                }
                if changes.contains(where: { $0.c == "log" }) {
                    let logs = try ResearchCatalog.sortedLogs(state, store: store)
                    values.removeAll { $0.0 == "log" }
                    values.append(("log",.arr(logs.map { .obj([("text",.str($0.text)),("date",.str($0.date))]) })))
                }
                m.attrs = PJ.obj(values).dumps(compact: true)
            }
            try col.store(id,m)
        }
        if changed("review") {
            if let review = state.field("review"), let text = review["text"]?.string {
                let date = SyncTime.iso(review["generated_at"]?.int ?? 1)
                var ids = review["paper_ids"]?.string ?? "[]"
                if let a = PJ.parse(ids)?.array { ids = PJ.arr(a.compactMap { $0.string.map { .str(paper(SyncID.paper($0))) } }).dumps(compact: true) }
                try db.run("INSERT OR REPLACE INTO collection_reviews(playlist_id,generated_at,model,options,paper_ids,text,sources,stats) VALUES(?,?,?,?,?,?,?,?)",
                           [id,date,review["model"]?.string,review["options"]?.string,ids,text,review["sources"]?.string ?? "[]",review["stats"]?.string])
            } else {
                try db.run("DELETE FROM collection_reviews WHERE playlist_id=?", [id])
            }
        }
        if changes.contains(where: { $0.c == "col" }) {
            let cols = try state.columns()
            for row in try db.all("SELECT name FROM collection_columns WHERE playlist_id=?", [id]) {
                if let n = row.str("name"), pendingColumn(SyncID.column(n)),
                   !cols.contains(where: { $0.id == SyncID.column(n) }),
                   try store.get(SyncKey("col", id + "/" + SyncID.column(n), "is"))?.val["on"]?.int == 0 {
                    try db.run("DELETE FROM collection_columns WHERE playlist_id=? AND name=?", [id,n])
                }
            }
            for c in cols where pendingColumn(c.id) {
                guard let name = c.made["name"]?.string, SyncID.column(name) == c.id, let question = c.made["question"]?.string else { continue }
                var cells: [(String,PJ)] = []
                for (uid,v) in c.cells where uid.hasPrefix("paper:") {
                    if let text = v["j"]?.string, let cell = PJ.parse(text) { cells.append((paper(uid),cell)) }
                }
                try db.run("INSERT OR REPLACE INTO collection_columns(playlist_id,name,question,cells,created_at,updated_at) VALUES(?,?,?,?,?,?)",
                           [id,name,question,PJ.obj(cells).dumps(compact: true),SyncTime.iso(c.made["created"]?.int ?? 1),CoreTime.nowISO()])
            }
        }
    }

    func landFeeds(_ keys: [SyncKey]) throws {
        var items = Set(keys.filter { $0.c == "feeditem" }.map(\.k))
        for sid in Set(keys.filter { $0.c == "feed" }.map(\.k)) {
            if try busy("feed_sources",sid) { continue }
            let rows = try store.items(c:"feed", k:sid)
            try ResearchCatalog.applyFeed(rows, app:app)
            for row in rows where !row.applied { try store.land(row.record) }
            // In a split snapshot discoveries can arrive before their source.
            // Revisit just this subscription, without republishing these rows.
            if try db.val("SELECT 1 FROM feed_sources WHERE id=?", [sid]) != nil {
                for row in try store.items(c:"feeditem", f:"discovery." + sid) { items.insert(row.record.key.k) }
            }
        }
        guard !items.isEmpty else { return }
        var subscriptions = [String:Int64]()
        for row in try db.all("SELECT id,created_at FROM feed_sources") {
            guard let id = row.str("id") else { continue }
            // SQLite's ISO representation is rounded to seconds. Preserve the
            // exact mobile generation from the journal when available.
            subscriptions[id] = try store.get(SyncKey("feed",id,"made"))?.val["created"]?.int
                ?? SyncTime.ms(row["created_at"]) ?? 1
        }
        for id in items {
            if try busy("feed_items", id) || busy("inbox_events", id) { continue }
            let records = try store.items(c: "feeditem", k: id)
            try ResearchCatalog.applyFeed(records, app:app, subscriptions:subscriptions)
            for row in records where !row.applied { try store.land(row.record) }
        }
    }
}
