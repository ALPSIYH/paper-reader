import Foundation
import ReaderSync

/// Independent of readiness of the PDF, library and conversion jobs. One immutable
/// key per observation/action, so simultaneous offline decisions keep both parents.
struct InboxEvent: Codable, Sendable {
    var kind: String
    var at: Int64
    var value: String = ""
    var parents: [String] = []
    var days: [String] = []
    var fields: [String:String] = [:]
    var details: [String] = []
    static let scope = "_inbox"
    static func text(_ e: InboxEvent) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.withoutEscapingSlashes]
        return String(decoding:try encoder.encode(e), as:UTF8.self)
    }
    static func parse(_ raw: String) -> InboxEvent? {
        guard raw.utf8.count <= 512_000, let e = try? JSONDecoder().decode(Self.self,from:Data(raw.utf8)), e.at >= 0, e.at < 32_503_680_000_000 else { return nil }
        return e
    }
    static func save(_ db: CoreDB, id:String, key:String, event:InboxEvent) throws {
        if event.kind=="archive" || event.kind=="hit" {
            for day in event.days where day.count==10 {try db.run("INSERT OR IGNORE INTO inbox_dates VALUES(?,?)",[id,day])}
            if event.kind=="archive" {
                try db.run("INSERT OR REPLACE INTO inbox_flags VALUES(?,?)",[id,event.value])
            }
        }
        try db.run("""
            INSERT INTO inbox_events(item,field,payload,at) VALUES(?,?,?,?)
            ON CONFLICT(item,field) DO UPDATE SET payload=excluded.payload,at=excluded.at
            WHERE inbox_events.payload<>excluded.payload
            """,[id,key,try text(event),event.at])
    }
    static func read(_ db: CoreDB, id:String? = nil) throws -> [String: [String:InboxEvent]] {
        let rows = try db.all("SELECT item,field,payload FROM inbox_events" + (id == nil ? "" : " WHERE item=?"),id.map { [$0] } ?? [])
        var out = [String:[String:InboxEvent]]()
        for r in rows {
            if let k=r.str("field"), let raw=r.str("payload"), let e=parse(raw), let i=r.str("item") { out[i,default:[:]][k]=e }
        }
        return out
    }
    static func from(_ records:[SyncRecord]) -> [String:InboxEvent] {
        var out = [String:InboxEvent]()
        for r in records where ["archive","action","hit","cursor","days"].contains(r.key.field) {
            if let j=r.val["j"]?.string,let e=parse(j) {out[r.key.f]=e}
        }
        return out
    }
    static func write(_ id:String, key:String, event:InboxEvent, store:SyncStore, recorder:SyncRecorder) throws {
        let k=SyncKey("feeditem",id,key)
        let j=try text(event)
        if try store.get(k)?.val["j"]?.string == j {return}
        guard let r=try recorder.write(k,["j":.str(j)],at:event.at) else {throw ApiError(413,"收件箱记录太长，未保存")}
        try store.land(r)
    }
    var label:String {
        switch kind {
        case "choice": return "选择 · " + (["new":"待筛","wanted":"想读","later":"稍后","waiting":"等摘要","ignored":"略过","archived":"仅存档","fetched":"已取回任务"][value] ?? value)
        case "note": return value.isEmpty ? "移除初筛笔记" : "初筛笔记 · " + value
        case "project": return "加入项目" + (fields["name"].map { " · " + $0 } ?? "")
        case "hit": return "手动更新 · " + value
        case "backfill": return "已补充原文摘要" + (fields["provider"].map { " · " + $0 } ?? "")
        default: return "收录"
        }
    }
}
struct InboxProjection: Sendable {
    var events: [String:InboxEvent]
    var days:[String] = [], note="", projects:[String]=[], extra="", history:[String]=[]
    var conflict=false
    var choice:String?, choiceTime:Int64?
    func heads(_ kind:String) -> [String] {
        let filtered=events.filter{$0.value.kind == kind}
        let consumed=Set(filtered.values.flatMap(\.parents))
        return filtered.keys.filter{!consumed.contains($0)}.sorted()
    }
    init(_ input:[String:InboxEvent], seen:Int64, abstract:String, title:String, legacy:String) {
        events=input
        if let archive=input["archive"] {
            days=archive.days
            extra=archive.value
            history=archive.details
        }
        if seen>1000 {
            let d=String(SyncTime.iso(seen).prefix(10))
            if !days.contains(d) {days.append(d); history.append(d + " · 首次发现")}
        }
        let choices=heads("choice"), notes=heads("note")
        conflict=Set(choices.compactMap{input[$0]?.value}).count>1 || Set(notes.compactMap{input[$0]?.value}).count>1
        for (key,e) in input.sorted(by:{ $0.value.at == $1.value.at ? $0.key < $1.key : $0.value.at < $1.value.at }) {
            if e.kind == "hit" {days += e.days}
            if choices.contains(key), FeedsCore.states.contains(e.value) || e.value=="fetched" {choice=e.value;choiceTime=e.at}
            if notes.contains(key) {note=e.value}
            if e.kind=="project" {projects.append(e.value)}
            if ["choice","project","note","hit","backfill"].contains(e.kind) {
                history.append(SyncTime.iso(e.at)+" · "+e.label)
            }
        }
        if (choice ?? legacy)=="waiting" && !abstract.isEmpty {
            choice="new";extra="filled"
        }
        if !abstract.isEmpty && input.values.contains(where:{ $0.kind=="backfill" && $0.fields["abstract"]==abstract }) {extra="filled"}
        if extra=="unavailable" && !abstract.isEmpty {extra="filled"}
        if ["index","front matter","back matter","cover","table of contents"].contains(title.lowercased()) {extra="check"}
        days=Set(days).sorted()
        history.sort(by:>)
        projects=Set(projects).sorted()
    }
}
public extension ResearchCatalog {
    static func archiveDays(_ store:SyncStore) throws -> [String] {
        try store.get(SyncKey("feeditem",InboxEvent.scope,"days"))?.val["j"]?.string.flatMap(InboxEvent.parse)?.days ?? []
    }
    static func cursor(_ store:SyncStore) throws -> String {
        try store.get(SyncKey("feeditem",InboxEvent.scope,"cursor"))?.val["j"]?.string.flatMap(InboxEvent.parse)?.value ?? ""
    }
    static func resume(_ id:String,store:SyncStore,recorder:SyncRecorder,at:Int64) throws {
        if try cursor(store) != id {
            try InboxEvent.write(InboxEvent.scope,key:"cursor",event:InboxEvent(kind:"cursor",at:at,value:id),store:store,recorder:recorder)
        }
    }
    private static func operation(_ row:Candidate,kind:String,value:String,store:SyncStore,recorder:SyncRecorder,at:Int64) throws {
        let old=InboxEvent.from(try store.items(c:"feeditem",k:row.id).map(\.record))
        let p=InboxProjection(old,seen:row.seen,abstract:row.abstract,title:row.title,legacy:row.value["state"]?.string ?? "new")
        if kind != "project" && row.inbox.heads(kind) != p.heads(kind) {
            throw ApiError(409,"其他设备刚修改了这篇文章，请刷新后再操作。")
        }
        let e=InboxEvent(kind:kind,at:at,value:value,parents:p.heads(kind))
        try InboxEvent.write(row.id,key:"action."+UUID().uuidString,event:e,store:store,recorder:recorder)
    }
    static func decide(_ row:Candidate,state:String,store:SyncStore,recorder:SyncRecorder,at:Int64) throws {
        guard FeedsCore.states.contains(state) || state=="fetched",
              state != "waiting" || (row.abstract.isEmpty && row.extra != "unavailable") else {throw ApiError(400,"文章状态已经变化，请重新检查摘要。")}
        let key=SyncKey("feeditem",row.id,"is")
        let off=try store.get(key)?.val["on"]?.int == 0
        let prior=try store.get(SyncKey("feeditem",row.id,"state"))?.val
        if !off,let stamp=prior?["at"]?.int,stamp > (row.value["at"]?.int ?? 1),prior?["state"] != row.value["state"] {throw ApiError(409,"选择已由另一设备更改。")}
        try operation(row,kind:"choice",value:state,store:store,recorder:recorder,at:at)
        func send(_ k:SyncKey,_ v:SyncObject) throws {
            guard let r=try recorder.write(k,v,at:at) else {throw ApiError(413,"选择未保存")}
            try store.land(r)
        }
        if state=="new" {try send(key,["on":0]);return}
        if off {try send(key,["on":1])}
        var v=row.value
        v["state"] = .str(state);v["at"] = .int(at)
        try send(SyncKey("feeditem",row.id,"state"),v)
    }
    static func annotate(_ row:Candidate,note:String,store:SyncStore,recorder:SyncRecorder,at:Int64) throws {
        guard note.count<=3000 else {throw ApiError(400,"初筛笔记限 3000 字")}
        try operation(row,kind:"note",value:note,store:store,recorder:recorder,at:at)
    }
    static func assign(_ rows:[Candidate],project:String,store:SyncStore,recorder:SyncRecorder,at:Int64) throws {
        guard !rows.isEmpty,rows.count<=500,!project.isEmpty,try store.get(SyncKey("list",project,"is"))?.val["on"]?.int != 0,
              try store.get(SyncKey("list",project,"kind"))?.val["v"]?.string=="project" else {throw ApiError(409,"请重新选择有效的项目。")}
        for row in rows where !row.projects.contains(project) {
            try operation(row,kind:"project",value:project,store:store,recorder:recorder,at:at)
        }
    }
}
extension FeedsCore {
    func recordInboxHit(id:String,source:String,seen:String,run:String,label:String? = nil) throws {
        let day=String(seen.prefix(10))
        let key="hit."+DocsPy.sha1Hex(source+"|"+(run.isEmpty ? day : run))
        let sourceName=try label ?? (db.val("SELECT label FROM feed_sources WHERE id=?",[source]) as? String) ?? source
        let e=InboxEvent(kind:"hit",at:SyncTime.ms(seen) ?? SyncTime.now(),value:sourceName,days:[day],fields:["source":source,"run":run])
        try InboxEvent.save(db,id:id,key:key,event:e)
    }
}
