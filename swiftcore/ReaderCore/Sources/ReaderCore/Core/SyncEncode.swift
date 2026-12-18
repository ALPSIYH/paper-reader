import Foundation
import ReaderSync

// 业务表里的值 → 登记项的值（条文 2.2、2.4、3.5）。平时的改动（SyncDirty）与首次开启（SyncEnable）都用这里的，写法只有一份。
// 只管值长什么样，不管时间，也不管要不要写。
extension CoreSync {
    typealias Row = CoreDB.Row
    static func str(_ v: Any?) -> String? { (v as? String).flatMap { $0.isEmpty ? nil : $0 } }
    private static func json(_ v: Any?) -> PJ { (v as? String).flatMap { PJ.parse($0) } ?? .null }

    // ---------- 文献 ----------
    func docInfo(_ row: Row, _ uid: String) throws -> SyncObject {
        var o: SyncObject = ["title": .str(row.str("title") ?? ""), "kind": .str(SyncID.kind(uid)?.rawValue ?? ""), "created": .int(SyncTime.ms(row["created_at"]) ?? 0)]
        switch SyncID.kind(uid) {
        case .paper: if let d = files.lib.index().byId[Self.folder(uid)]?.doi, !d.isEmpty { o["doi"] = .str(d) }
        case .pdf: if let n = try db.val("SELECT pdf_size FROM sync_docs WHERE doc_id=?", [row.str("id")]) as? Int64 { o["bytes"] = .int(n) }
        default: break
        }
        return o
    }
    var service: SpeechService { SpeechCatalog.service(app) }
    var voiceField: String { "voice." + service.provider.id }
    /// 云端的声音去掉家族前缀；本机引擎的声音只有这台机器有，不编
    static func voice(_ v: String?) -> String? { v.flatMap { $0.hasPrefix("plus:") ? String($0.dropFirst(5)) : nil } }

    /// 上次停的地方：`last` 与所在那一种视图的位置。没有为 nil
    func lastSpot(_ row: Row) throws -> [(kind: SyncSpotKind, val: SyncObject)] {
        guard let view = Self.str(row["last_view"]) else { return [] }
        var out: [(kind: SyncSpotKind, val: SyncObject)] = [(.last, ["view": .str(view)])]
        guard let pos = row.int("last_pos"), pos >= 0 else { return out }
        let total = row.int("last_total").map { SyncJSON.int(Int64($0)) }
        if view == "pdf" {
            var o: SyncObject = ["page": .int(Int64(pos))]
            o["total"] = total
            out.append((.pdf, o))
        } else if view == "text" {
            var o = try place(pos, body(row))
            o["total"] = total
            out.append((.text, o))
        }
        return out
    }
    /// 朗读位置。`b` 是标准序号（朗读稿的段落序号；旧的界面序号在内核升级时已换过，见 BlocksConvert）
    func speechSpot(_ p: Row, _ doc: Row) throws -> SyncObject? {
        guard let b = p.int("b"), b >= 0 else { return nil }
        return try place(b, body(doc))
    }
    private func place(_ b: Int, _ body: Body) -> SyncObject {
        var o: SyncObject = ["b": .int(Int64(b)), "draft": .str(body.draft)]
        if let q = body.head(b) { o["q"] = .str(q) }
        return o
    }
    static func ranges(_ v: Any?) -> [[Int64]] {
        SyncMerge.mergeRanges((json(v).array ?? []).compactMap { r in
            guard let p = r.array, p.count == 2, let x = p[0].pureInt, let y = p[1].pureInt, x >= 0, y >= x else { return nil }
            return [Int64(x), Int64(y)]
        })
    }

    // ---------- 章节标注 ----------
    /// `landed`：已落下的模型标注。手改的标题在库里已经是改过的部分，模型原来标的要从它那里取，所以手改一节只有 `sedit` 变
    static func sections(_ v: PJ, landed: SyncObject?) -> (sect: SyncObject, edit: SyncObject?) {
        func texts(_ k: String) -> [String]? { v.get(k).array?.compactMap(\.string) }
        var edits: [(String, String)] = []
        if case .obj(let e) = v.get("edited") { for (title, part) in e { if let p = part.string { edits.append((title, p)) } } }
        edits.sort { DocsPy.less($0.0, $1.0) }
        var o = SyncObject()
        let heads = texts("headings")
        if let heads { o["headings"] = .arr(heads.map { .str($0) }) }
        if let l = v.get("levels").array?.compactMap(\.pureInt) { o["levels"] = .arr(l.map { .int(Int64($0)) }) }
        if var parts = texts("parts") {
            if let heads, heads.count == parts.count, let was = landed?["parts"]?.array, landed?["headings"] == o["headings"], was.count == parts.count {
                for (i, h) in heads.enumerated() where edits.contains(where: { DocsPy.same($0.0, h) }) { parts[i] = was[i].string ?? parts[i] }
            }
            o["parts"] = .arr(parts.map { .str($0) })
        } else if let e = texts("empirical") { o["empirical"] = .arr(e.map { .str($0) }) }
        if let by = v.get("by").string { o["by"] = .str(by) }
        if let at = SyncTime.ms(v.get("at").string) { o["at"] = .int(at) }
        return (o, edits.isEmpty ? nil : ["e": .arr(edits.map { .arr([.str($0.0), .str($0.1)]) })])
    }

    // ---------- 笔记、对话 ----------
    /// 内核的锚点 {b, h, t, s} → 记录里的。内核的 `s` 是划选的文字，记录里叫 `q`；记录里的 `s`、`e` 是它在那一段原文里的起止
    func anchor(_ v: Any?, _ doc: Row) throws -> SyncObject? {
        let a = Self.json(v)
        guard let b = a.get("b").pureInt, b >= 0 else { return nil }
        let body = try body(doc)
        let t = Self.str(a.get("t").string) ?? body.head(b) ?? "", q = Self.str(a.get("s").string) ?? t
        var o: SyncObject = ["b": .int(Int64(b)), "q": .str(q), "t": .str(t), "draft": .str(body.draft)]
        if let h = Self.str(a.get("h").string) { o["h"] = .str(h) }
        if body.blocks.indices.contains(b), !q.isEmpty {
            let r = (body.blocks[b].text as NSString).range(of: q, options: .literal)
            if r.location != NSNotFound { o["s"] = .int(Int64(r.location)); o["e"] = .int(Int64(r.location + r.length)) }
        }
        return o
    }
    func noteMade(_ n: Row, _ doc: Row, _ uid: String) throws -> SyncObject {
        var o: SyncObject = ["doc": .str(uid), "kind": .str(n.str("kind") ?? ""), "created": .int(SyncTime.ms(n["created_at"]) ?? 0), "text": .str(n.str("text") ?? "")]
        if let m = Self.str(n["model"]) { o["model"] = .str(m) }
        if let s = Self.str(n["sec"]) { o["sec"] = .str(s) }
        if let a = try anchor(n["anchor"], doc) { o["anchor"] = .obj(a) }
        return o
    }
    /// 阅读稿重做后机器对出来的位置。没对上的不写：另一端可能对得上。和原来的锚点相同的也不写
    func noteAt(_ n: Row, _ doc: Row, made: SyncObject?) throws -> (draft: String, val: SyncObject)? {
        guard !Self.json(n["anchor"]).get("moved").truthy, let a = try anchor(n["anchor"], doc), let b = a["b"]?.int, let q = a["q"]?.string, let draft = a["draft"]?.string else { return nil }
        let was = made?["anchor"]?.object
        if was?["b"] == a["b"], was?["q"] == a["q"], was?["s"] == a["s"] { return nil }
        var o: SyncObject = ["b": .int(b), "q": .str(q), "state": .str(was?["b"] == a["b"] ? "exact" : "moved")]
        if let s = a["s"], let e = a["e"] { o["s"] = s; o["e"] = e }
        return (draft, o)
    }

    static let sentLimit = 64 << 10
    /// 一轮对话在库里是相邻的两行，编号用提问那一行的。只有一半的轮没有 `a`
    func askMade(_ q: Row, _ doc: Row, _ uid: String) throws -> SyncObject {
        var ask: SyncObject = ["id": .str(q.str("id") ?? ""), "text": .str(q.str("content") ?? "")]
        if let p = Self.str(q["prefix"]) { ask["prefix"] = .str(p) }
        if let a = try anchor(q["anchor"], doc) { ask["anchor"] = .obj(a) }
        if let s = Self.str(q["sent"]), s.utf8.count <= Self.sentLimit { ask["sent"] = .str(s) }
        var o: SyncObject = ["doc": .str(uid), "created": .int(SyncTime.ms(q["created_at"]) ?? 0), "q": .obj(ask)]
        if let a = try db.one("SELECT * FROM ask_turns WHERE doc_id=? AND seq>? ORDER BY seq, id LIMIT 1", [doc.str("id"), q.int("seq")]), a.str("role") == "assistant" {
            var r: SyncObject = ["id": .str(a.str("id") ?? ""), "text": .str(a.str("content") ?? "")]
            if a.int("stopped") == 1 { r["stopped"] = 1 }
            if let u = Self.str(a["usage"]) { r["usage"] = .str(u) }
            o["a"] = .obj(r)
        }
        return o
    }

    // ---------- PDF 批注 ----------
    static func pdfMark(_ m: PJ, _ uid: String, updated: Int64?) -> SyncObject {
        var o: SyncObject = ["doc": .str(uid), "created": .int(SyncTime.ms(m.get("createdAt").string) ?? updated ?? 0)]
        if let p = m.get("page").pureInt { o["page"] = .int(Int64(p)) }
        func unit(_ v: PJ) -> SyncJSON {
            switch v {
            // 记录里的整数有上限；不合理的坐标写成空，这一条就标为写不出去，而不是乘的时候溢出
            case .int(let i) where i.magnitude < 1_000_000_000: return .int(Int64(i) * SyncOrder.unit)
            case .float(let d) where abs(d) < 1e9: return .int(SyncOrder.encode(d))
            default: return .null
            }
        }
        o["rects"] = .arr((m.get("rects").array ?? []).map { r in .arr(["x", "y", "w", "h"].map { unit(r.get($0)) }) })
        if let c = str(m.get("color").string) { o["color"] = .str(c) }
        if let t = str(m.get("text").string) { o["text"] = .str(t) }
        return o
    }
    static func pdfMarkNote(_ m: PJ) -> String { m.get("note").string ?? "" }

    // ---------- 清单 ----------
    func listName(_ row: Row) throws -> SyncObject {
        let n = try docs.playlistNameParts(row)
        var o: SyncObject = ["name": .str(row.str("name") ?? "")]
        for k in ["group", "title", "en"] { if let v = Self.str(n[k]) { o[k] = .str(v) } }
        return o
    }
    static func pos(_ v: Any?) -> Int64? { ((v as? Double) ?? (v as? Int64).map(Double.init)).map(SyncOrder.encode) }

    // ---------- 偏好 ----------
    static let switches = ["ask_tools", "ask_web", "ask_write"], prices = ["price_in", "price_hit", "price_out", "price_tts"]
    static let ruleWords = ["skipMode", "figMode"], ruleSwitches = ["skipUrls", "skipMeta", "skipRefs"]
    /// `prefs` 的一行对应哪几个登记项，各是什么值；值为 nil 是没有设过或设回了空值。不同步的键回空的
    func prefs(_ key: String, _ value: Any?) -> [(key: String, val: SyncJSON?)] {
        let v = Self.json(value)
        func bit(_ v: PJ) -> SyncJSON? { if case .bool(let b) = v { return .int(b ? 1 : 0) }; return nil }
        func number(_ v: PJ) -> Double? { switch v { case .int(let i): return Double(i); case .float(let d): return d; default: return nil } }
        switch key {
        case "rate": return [(key, number(v).flatMap { $0.magnitude < 1e6 ? .int(Int64(($0 * 100).rounded())) : nil })]
        case "new_lang": return [(key, v.string.map { .str($0) })]
        case "new_voice":
            // 本机引擎的声音不编，也不当成清空：那会抹掉以前选的云端声音
            guard v.isNull || Self.voice(v.string) != nil else { return [] }
            return [("new_voice." + service.provider.id, Self.voice(v.string).map { .str($0) })]
        case "rules": return Self.ruleWords.map { ("rules." + $0, v.get($0).string.map { .str($0) }) } + Self.ruleSwitches.map { ("rules." + $0, bit(v.get($0))) }
        case _ where Self.switches.contains(key): return [(key, bit(v))]
        // 单价是小数，记录里不许有小数，写成十进制文字
        case _ where Self.prices.contains(key): return [(key, number(v) == nil ? nil : .str(v.dumps()))]
        default: return []
        }
    }
}
