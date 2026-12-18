import Foundation

/// 新记录的时间（条文 4.2）
public enum SyncClock {
    /// `t = max(改动的时间, 已落下的 t + 1, 先决项已落下的 t + 1)`。
    ///
    /// `landed` 必须是「只看已落下的」视图：没落下的、改动之后才读入的都不算，否则较早的改动会被抬到它没见过的记录之后。
    /// `val` 是要写的值，决定哪些是先决项；`read.st` 里没有 `e` 表示开新纪元。
    public static func next(_ key: SyncKey, _ val: SyncObject, at: Int64, in landed: SyncView) throws -> Int64 {
        var t = max(0, at)
        for r in try seen(key, val, landed) { t = max(t, weight(r) + 1) }
        return min(t, SyncCodec.maxInteger)
    }

    // 值里带的时刻一并算：`cut`、`e`、`z` 可能比这条自己的 t 晚
    static func weight(_ r: SyncRecord) -> Int64 {
        max(r.t, SyncStamp(r.val["cut"])?.t ?? 0, SyncStamp(r.val["e"])?.t ?? 0, r.val["z"]?.int ?? 0)
    }

    // 已落下的这一项（含组内各 uid 的同一字段），加上能使它失效的各项。条文 4.2 的表
    private static func seen(_ key: SyncKey, _ val: SyncObject, _ v: SyncView) throws -> [SyncRecord] {
        let on = val["on"] != .int(0)
        func get(_ keys: [SyncKey]) throws -> [SyncRecord] { try keys.compactMap { try v.record($0) } }
        func doc(_ uid: String, _ c: String, _ fields: String...) throws -> [SyncRecord] {
            try get(v.alias.group(of: uid).flatMap { g in fields.map { SyncKey(c, g, $0) } })
        }
        func under(_ uid: String) throws -> [SyncRecord] { try v.alias.group(of: uid).flatMap { try v.records(owner: $0) } }
        // 收下了而本机可能先不落的几种（条文 4.2 第 3 条的例外、7.6），照已收下的算。不算的话，来自快钟设备的一条随后落下，
        // 会使这一篇怎么移都移不掉，或把刚标为未读的又带回在读
        func received(_ uid: String, _ c: String, _ fields: [String]) throws -> [SyncRecord] {
            try v.alias.group(of: uid).flatMap { try v.store.items(owner: $0, c: c) }.map(\.record).filter { fields.contains($0.key.field) }
        }

        switch (key.c, key.field) {
        case ("doc", "is"):
            return on ? try doc(key.k, "doc", "is") : try under(key.k) + received(key.k, "doc", ["voice", "lang", "mode"]) + received(key.k, "pos", ["speech", "text"])
        case ("doc", "arch"): return try doc(key.k, "doc", "arch", "is") + (on ? under(key.k).filter { $0.key.c == "member" } : [])
        case ("doc", _): return try doc(key.k, "doc", key.f)
        case ("flag", _), ("rating", _), ("heard", _): return try doc(key.k, key.c, key.f) + doc(key.k, "doc", "is")
        case ("pos", _): return try doc(key.k, "pos", key.f) + doc(key.k, "doc", "is") + doc(key.k, "read", "st")
        case ("read", _):
            let base = try doc(key.k, "read", "st") + doc(key.k, "doc", "is")
            guard val["e"] == nil else { return base }
            return try base + doc(key.k, "pos", "last", "text", "pdf", "speech") + (val["s"] == "unread" ? received(key.k, "pos", ["last", "text", "pdf", "speech"]) : [])
        case ("note", _), ("ask", _), ("pdfnote", _):
            let mine = try get(["made", "text", "note", "is"].map { SyncKey(key.c, key.k, $0) })
            switch key.field {
            case "is": return on ? mine.filter { $0.key.f == "is" } : mine
            case "at": return try get([key])
            default:
                let owner = (key.f == "made" ? val : mine.first { $0.key.f == "made" }?.val)?["doc"]?.string
                return try mine.filter { $0.key.f == key.f || $0.key.f == "is" } + (owner.map { try doc($0, "doc", "is") } ?? [])
            }
        case ("member", _):
            let same = try get(v.alias.group(of: key.tail).map { .member(key.listID, $0, key.f) })
            guard key.f == "in", on else { return same }
            return try same + get([SyncKey("list", key.listID, "is")]) + doc(key.tail, "doc", "arch", "is")
        case ("list", "is"): return on ? try get([key]) : try v.records(owner: key.k)
        case ("list", _): return try get([key, SyncKey("list", key.k, "is")])
        case ("log", "made"): return try get([key, SyncKey("list", key.listID, "is")])
        case ("col", "made"): return try get([key, SyncKey("list", key.listID, "is"), SyncKey("col", key.k, "is")])
        case ("col", "is"): return on ? try get([key]) : try v.records(c: "col", k: key.k)
        case ("col", _): return try get(v.alias.group(of: key.param ?? "").map { SyncKey("col", key.k, "cell." + $0) } + [SyncKey("col", key.k, "is"), SyncKey("col", key.k, "made")])
        default: return try get([key])
        }
    }
}
