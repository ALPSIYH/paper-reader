import Foundation
import ReaderSync
import CryptoKit

/// A private, offline import. Input has only sanitized bibliographic fields,
/// never Dots selections, credentials, attachments or subscription checkpoints.
public enum InboxArchive {
    struct Article:Decodable {
        let title:String, zh:String, authors:String, journal:String, doi:String, pub:String, abstract:String, az:String
        let days:[String], details:[String], extra:String
        let sourceID:String
    }
    struct Bundle:Decodable {let schema:Int;let articles:[Article];let days:[String:Int]}
    static func millis(_ day:String) throws -> Int64 {
        guard day.count==10,let stamp=SyncTime.ms(day+"T12:00:00"),String(SyncTime.iso(stamp).prefix(10))==day else {throw ApiError(400,"无效的归档日期")}
        return stamp
    }
    @discardableResult public static func restore(_ data:Data,into db:CoreDB) throws -> Int {
        let bundle=try JSONDecoder().decode(Bundle.self,from:data)
        guard bundle.schema==1,!bundle.days.isEmpty,!bundle.articles.isEmpty else {throw ApiError(400,"不是有效的收件箱归档")}
        var counts=[String:Int]()
        for d in bundle.days.keys { _=try millis(d);counts[d]=0 }
        for row in bundle.articles { for d in Set(row.days) { counts[d,default:0]+=1 } }
        guard counts==bundle.days else {throw ApiError(409,"归档清单数量不一致")}
        let sync=try SyncTables.exists(db)
        if sync {try SyncTables.addTriggers(db)}
        return try db.tx {
            var byDOI=[String:String]()
            for r in try db.all("SELECT id,doi FROM feed_items WHERE length(doi)>0") {
                let key=FeedsCore.doiOf(r.str("doi") ?? "")
                if byDOI[key] != nil {throw ApiError(409,"已有相同 DOI 的多条候选，请先核对")}
                byDOI[key]=r.str("id")
            }
            let previous=try InboxEvent.read(db)
            var n=0, seen=Set<String>()
            for row in bundle.articles {
                guard let first=row.days.min(),!row.title.isEmpty,!row.sourceID.isEmpty else {throw ApiError(400,"归档缺少原题或日期")}
                let doi=FeedsCore.doiOf(row.doi)
                let id=doi.isEmpty ? "fi_"+String(DocsPy.sha1Hex("dots:"+row.sourceID).prefix(12)) : byDOI[doi] ?? FeedsCore.itemID(.init(doi:doi))
                guard seen.insert(id).inserted else {throw ApiError(409,"归档重复标识")}
                let stamp=try millis(first), year=Int(row.pub.prefix(4)) ?? 0
                let existing=try db.one("SELECT * FROM feed_items WHERE id=?",[id])
                guard existing==nil || FeedsCore.doiOf(existing?.str("doi") ?? "")==doi else {throw ApiError(409,"文章编号冲突")}
                let old=previous[id]?["archive"]
                let initial=old?.fields["default"] ?? (existing==nil ? "archived":"new")
                let url=doi.isEmpty ? "":"https://doi.org/"+doi
                var meta=["title":row.title,"doi":doi,"title_zh":row.zh,"journal":row.journal,"authors":row.authors,"published":row.pub,
                          "abstract":row.abstract,"abstract_zh":row.az,"url":url,"default":initial]
                if year>0 {meta["year"]=String(year)}
                if let old {
                    for k in ["title_zh","abstract","abstract_zh","authors","journal","published"] where meta[k]?.isEmpty != false {
                        if k == "abstract_zh", meta["abstract"] != old.fields["abstract"] { continue }
                        meta[k]=old.fields[k]
                    }
                }
                let event=InboxEvent(kind:"archive",at:min(stamp,old?.at ?? stamp),value:row.extra,
                                     days:Set(row.days+(old?.days ?? [])).sorted(),fields:meta,
                                     details:Set(row.details+(old?.details ?? [])).sorted())
                let body = {
                    try db.run("""
                        INSERT INTO feed_items(id,doi,title,title_zh,authors,journal,year,published,abstract,abstract_zh,url,sources,first_seen,state)
                        VALUES(?,?,?,?,?,?,?,?,?,?,?,'[]',?,'archived')
                        ON CONFLICT(id) DO UPDATE SET
                        title_zh=coalesce(nullif(feed_items.title_zh,''),excluded.title_zh),
                        abstract=coalesce(nullif(feed_items.abstract,''),excluded.abstract),
                        abstract_zh=CASE WHEN coalesce(feed_items.abstract,'') IN ('',excluded.abstract)
                        THEN coalesce(nullif(feed_items.abstract_zh,''),excluded.abstract_zh) ELSE feed_items.abstract_zh END
                        """,[id,doi,row.title,row.zh,row.authors,row.journal,year,row.pub,row.abstract,row.az,url,SyncTime.iso(stamp)])
                }
                if sync {_ = try SyncTables.applying(db,body)} else {_ = try body()}
                try InboxEvent.save(db,id:id,key:"archive",event:event)
                if existing==nil {n+=1}
            }
            let days=Set(Array(counts.keys)+(previous[InboxEvent.scope]?["days"]?.days ?? [])).sorted()
            let time=try millis(days.last!)
            try InboxEvent.save(db,id:InboxEvent.scope,key:"days",event:InboxEvent(kind:"days",at:time,days:days))
            let verify=try InboxEvent.read(db)
            guard seen.allSatisfy({verify[$0]?["archive"] != nil}) else {throw ApiError(500,"归档回读不一致")}
            return n
        }
    }

    /// Explicit recovery from a paired phone. Never infer coverage, change
    /// subscriptions or advance cloud file positions from this envelope.
    public static func receivePhone(_ bytes:Data, digest:String, app:CoreApp) throws {
        let invalid = ApiError(409,"未能核对手机收件箱，请重新连接并导出。")
        guard let sync=app.sync, try sync.state() == .on, !sync.running,
              bytes.count <= 16 * 1024 * 1024, bytes.last==10,
              let folder=try SyncTables.ctl(app.db,"folder") else {throw invalid}
        let root=URL(fileURLWithPath:folder)
        try NextSyncDestination.verify(root,db:app.db)
        let token=try String(contentsOf:root.appendingPathComponent("reader-next-v1.txt"),encoding:.utf8)
        guard let id=UUID(uuidString:String(token.suffix(36))) else {throw invalid}
        let mac=try CoreSync.device(app.db)
        let prefix = "icloud/"+id.uuidString+"\n"+mac+"\n"
        guard SHA256.hash(data:Data(prefix.utf8)+bytes).map({String(format:"%02x",$0)}).joined()==digest else {throw invalid}
        var batch=[SyncRecord]()
        for line in bytes.split(separator:10) {
            guard batch.count<4096,case .record(let parsed)=SyncCodec.parse(line) else {throw invalid}
            let r=parsed.record
            guard r.key.c=="feeditem",r.d.hasPrefix("ios"),(batch.first?.d ?? r.d) == r.d,
                  try app.db.val("SELECT 1 FROM sync_devices WHERE kind='ios' AND d=? AND hidden=0",[r.d]) != nil else {throw invalid}
            switch r.key.field {
            case "receipt":
                guard r.key.k==InboxEvent.scope,r.key.param==r.d else {throw invalid}
            case "discovery":
                guard let source=r.key.param,r.key.k.hasPrefix("fi_"),
                      try sync.store.get(SyncKey("feed",source,"made"))?.val["created"]?.int == r.val["created"]?.int,
                      try sync.store.get(SyncKey("feed",source,"is"))?.val["on"]?.int != 0,
                      let doi=r.val["doi"]?.string,!doi.isEmpty,
                      FeedsCore.itemID(.init(doi:doi)) == r.key.k else {throw invalid}
            case "hit":
                guard let j=r.val["j"]?.string,let e=InboxEvent.parse(j),e.kind=="hit",
                      let source=e.fields["source"],try app.db.val("SELECT 1 FROM feed_sources WHERE id=?",[source]) != nil,
                      r.key.k.hasPrefix("fi_") else {throw invalid}
            default: throw invalid
            }
            batch.append(r)
        }
        guard !batch.isEmpty else {throw invalid}
        try app.db.tx {
            let changes=try sync.store.receive(batch)
            try sync.land(docs:[],lists:[],keys:changes.keys,CoreSync.Landing())
        }
    }
}
