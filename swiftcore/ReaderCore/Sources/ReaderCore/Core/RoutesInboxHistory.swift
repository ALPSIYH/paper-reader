import Foundation
import ReaderSync

extension FeedsCore {
    func projection(_ row:CoreDB.Row) throws -> InboxProjection {
        let all=try InboxEvent.read(db,id:row.str("id") ?? "")
        return InboxProjection(all[row.str("id") ?? ""] ?? [:],seen:SyncTime.ms(row["first_seen"]) ?? 1,
                               abstract:row.str("abstract") ?? "",title:row.str("title") ?? "",legacy:row.str("state") ?? "new")
    }
    func historySummary() throws -> [String:Any] {
        let scope=try InboxEvent.read(db,id:InboxEvent.scope)[InboxEvent.scope] ?? [:]
        var days=[String:Int](),months=[String:Int]()
        for day in scope["days"]?.days ?? [] { days[day]=0;months[String(day.prefix(7))]=0 }
        let base="SELECT id AS item,substr(first_seen,1,10) AS day FROM feed_items UNION SELECT item, day FROM inbox_dates WHERE item IN (SELECT id FROM feed_items)"
        for row in try db.all("SELECT day,count(*) n FROM ("+base+") GROUP BY day") {
            if let d=row.str("day"),d.count==10 {days[d]=row.int("n") ?? 0}
        }
        for row in try db.all("SELECT substr(day,1,7) m,count(distinct item) n FROM ("+base+") GROUP BY m") {
            if let m=row.str("m"),m.count==7 {months[m]=row.int("n") ?? 0}
        }
        var result:[String:Any]=["days":days,"months":months,"cursor":scope["cursor"]?.value ?? ""]
        if try SyncTables.exists(db),let r=try db.one("SELECT t,val FROM sync_items WHERE c='feeditem' AND k='_inbox' AND f LIKE 'receipt.ios%' AND applied=1 ORDER BY t DESC LIMIT 1"),
           let raw=r.str("val"),let v=PJ.parse(raw),let n=v.get("rows").pureInt,let t=r["t"] as? Int64 {
            let route=v.get("via").string=="paired" ? "配对补传" : "已接收"
            result["receipt"]="iPhone · \(route) \(n) 篇存档 · "+String(SyncTime.iso(t).dropFirst(5).prefix(11)).replacingOccurrences(of:"T",with:" ")
        }
        return result
    }
    // paper 为 NULL 才是待匹配。非空但成员已移除的记录保留为历史，
    // 只有用户明确再次选择同一条候选、同一个项目时才允许重新加入。
    func resolvePending(project: String? = nil, item: String? = nil,
                        requested: Set<String> = [], collections: CoreCollections? = nil) throws -> Int {
        var sql = """
            SELECT l.item,l.project,i.doi FROM inbox_links l JOIN feed_items i ON l.item=i.id
            JOIN collections c ON c.playlist_id=l.project AND c.kind='project'
            JOIN playlists p ON p.id=c.playlist_id
            WHERE l.paper IS NULL AND coalesce(i.doi,'')<>''
            """
        var args = [String]()
        if let project { sql += " AND l.project=?"; args.append(project) }
        if let item { sql += " AND l.item=?"; args.append(item) }
        let rows = try db.all(sql, args)
        guard !rows.isEmpty else { return 0 }
        let col = collections ?? CoreCollections(app)
        let library = collections?.lib ?? lib
        guard library.available() else { return 0 }
        // 只使用规范化后唯一对应的 DOI，不凭相似标题或书库排序猜测。
        let needed = Set(rows.compactMap { $0.str("doi").map(Self.doiOf) })
        var byDOI = [String:[String]]()
        // 用户刚把论文放进书库时，项目页可能还在使用 20 秒内的旧索引。
        let cached = library.index()
        let index = collections != nil && cached.signature != library.signature() ? library.index(force:true) : cached
        for (id, paper) in index.byId where !paper.doi.isEmpty {
            let doi = Self.doiOf(paper.doi)
            if !doi.isEmpty && needed.contains(doi) { byDOI[doi, default: []].append(id) }
        }
        let store = try SyncTables.exists(db) ? SyncTableStore(db) : nil
        return try db.tx {
            var added = 0
            let groups = Dictionary(grouping: rows, by: { $0.str("project") ?? "" })
            for (target, group) in groups {
                var members = Set(try col.manual(target).papers)
                var fresh = [String]()
                for row in group {
                    guard let id = row.str("item"), let ids = byDOI[Self.doiOf(row.str("doi") ?? "")], ids.count == 1 else { continue }
                    let paper = ids[0]
                    if !members.contains(paper) {
                        // 新设备可能先收到旧的候选关联，再得到书库。尊重同步来的移除操作。
                        if !(target == project && requested.contains(id)), let store,
                           try store.get(.member(target, SyncID.paper(paper), "in"))?.val["on"]?.int == 0 { continue }
                        fresh.append(paper)
                        members.insert(paper)
                    }
                    try db.run("UPDATE inbox_links SET paper=? WHERE item=? AND project=?", [paper,id,target])
                }
                if !fresh.isEmpty { added += try col.insertPapers(target, fresh).added }
            }
            return added
        }
    }
    func assign(_ body: PJ) throws -> [String:Any] {
        guard let project = body.get("project").string,
              let name = try db.val("SELECT name FROM playlists p JOIN collections c ON p.id=c.playlist_id WHERE p.id=? AND c.kind='project'", [project]) as? String,
              let input = body.get("ids").array, !input.isEmpty, input.count <= 500 else { throw ApiError(400,"请先选择项目和文献") }
        let ids = Set(input.compactMap { $0.string })
        guard ids.count == input.count else { throw ApiError(400,"包含无效或重复的文献") }
        let col = CoreCollections(app)
        var added = 0
        let result = try db.tx {
            let members = Set(try col.manual(project).papers)
            var existing = 0, linked = 0
            for id in ids {
                guard try db.val("SELECT 1 FROM feed_items WHERE id=?", [id]) != nil else { throw ApiError(409,"文献已经变化，请刷新后重试。") }
                if let old = try db.one("SELECT paper FROM inbox_links WHERE item=? AND project=?", [id,project]) {
                    guard let paper = old.str("paper"), !members.contains(paper) else { existing += 1; continue }
                    try db.run("UPDATE inbox_links SET paper=NULL WHERE item=? AND project=?", [id,project])
                } else {
                    try db.run("INSERT INTO inbox_links(item,project) VALUES(?,?)", [id,project])
                }
                let event = InboxEvent(kind:"project", at:SyncTime.now(), value:project, fields:["name":name])
                try InboxEvent.save(db,id:id,key:"action."+UUID().uuidString,event:event)
            }
            added = try resolvePending(project:project, requested:ids, collections:col)
            let current = Set(try col.manual(project).papers)
            for id in ids {
                if let paper = try db.val("SELECT paper FROM inbox_links WHERE item=? AND project=?", [id,project]) as? String, current.contains(paper) { linked += 1 }
            }
            return ["existing":existing,"linked":linked,"pending":ids.count-linked]
        }
        if added > 0 { try core.playlistsChanged(false) }
        return result
    }
}

extension CoreRoutes {
    static func registerInboxHistory(_ b:LocalBackend,_ feeds:FeedsCore) {
        let core=feeds.core,db=feeds.db
        b.register("GET","feeds/history") { _,_ in try core.sync { .json(200,try feeds.historySummary()) } }
        b.register("GET","feeds/items/{id}/history") { _,args in try core.sync {
            guard let row=try db.one("SELECT * FROM feed_items WHERE id=?",[args["id"]]) else {throw ApiError(404,"找不到这篇文章")}
            let p=try feeds.projection(row)
            let events=p.history.map { line -> [String:String] in
                let parts=line.components(separatedBy:" · ")
                return ["date":parts.first ?? "","text":parts.dropFirst().joined(separator:" · ")]
            }
            return .json(200,["events":events])
        }}
        b.register("POST","feeds/items/{id}/note") { req,args in
            let body=try req.docsJSON()
            return try core.sync { try db.tx {
                guard let id=args["id"],let note=body.get("note").string,note.count<=3000,
                      let row=try db.one("SELECT * FROM feed_items WHERE id=?",[id]) else {throw ApiError(400,"初筛笔记限 3000 字")}
                let p=try feeds.projection(row)
                if let expected=body.get("expected").string,expected != p.note {throw ApiError(409,"笔记已在别处修改，请重新打开。")}
                let e=InboxEvent(kind:"note",at:SyncTime.now(),value:note,parents:p.heads("note"))
                try InboxEvent.save(db,id:id,key:"action."+UUID().uuidString,event:e)
                return .json(200,["saved":true])
            }}
        }
        b.register("POST","feeds/cursor") { req,_ in
            let body=try req.docsJSON()
            return try core.sync {
                guard let id=body.get("id").string,try id.isEmpty || (db.val("SELECT 1 FROM feed_items WHERE id=?",[id])) != nil else {throw ApiError(404,"文献已变化")}
                try InboxEvent.save(db,id:InboxEvent.scope,key:"cursor",event:InboxEvent(kind:"cursor",at:SyncTime.now(),value:id))
                return .json(200,["saved":true])
            }
        }
        b.register("POST","feeds/project") { req,_ in
            let body=try req.docsJSON()
            return try core.sync { .json(200,try feeds.assign(body)) }
        }
    }
}
