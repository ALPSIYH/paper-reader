import Foundation

/// 合并函数 ⊔（条文 5.2 至 5.6）与落败文字的判断（5.8）。投影在 SyncDocState、SyncListState 等文件里，也挂在这个名字下。
///
/// 五种规则写成同一个样子：值里「由规则决定的部分」各取各的最大，其余部分（含不认得的子字段）跟着 (t, d, 其余部分的字节) 最大的
/// 那一条走。每一部分都是在一个全序里取最大，所以交换、结合、重复无影响三条都成立。
public enum SyncMerge {
    static let readOrder = ["unread", "reading", "done"]

    /// 归并同一登记项的两条。两条的键应当相同；把一组 uid 合成一篇时键不同，结果用前一条的键。
    public static func join(_ a: SyncRecord, _ b: SyncRecord) -> SyncRecord {
        let rule = SyncCatalog.current.field(a.key)?.rule ?? .newest
        let own: [String]
        switch rule {
        case .newest: own = []
        case .bounded: own = ["cut"]
        case .epoch: own = ["e", "s", "p", "r", "z"]
        case .union: own = ["ranges"]
        case .largest: own = ["n"]
        }
        var out = newer(a, b, leavingOut: own)
        out.key = a.key
        let x = a.val, y = b.val
        func larger(_ name: String) -> SyncJSON { .int(max(x[name]?.int ?? 0, y[name]?.int ?? 0)) }
        switch rule {
        case .newest: break
        case .bounded: out.val["cut"] = max(SyncStamp(x["cut"]) ?? .zero, SyncStamp(y["cut"]) ?? .zero).json
        case .union: out.val["ranges"] = json(mergeRanges(ranges(x) + ranges(y)))
        case .largest: out.val["n"] = larger("n")
        case .epoch:
            let ea = SyncStamp(x["e"]) ?? .zero, eb = SyncStamp(y["e"]) ?? .zero
            if ea == eb {
                out.val["e"] = ea.json
                out.val["s"] = .str(readOrder[max(rank(x), rank(y))])
                out.val["p"] = larger("p")
            } else {
                let w = ea > eb ? x : y
                for k in ["e", "s", "p"] { out.val[k] = w[k] }
            }
            out.val["r"] = larger("r")
            out.val["z"] = larger("z")
        }
        return out
    }

    // 条文 5.2 的次序。`b` 排在最后：只有它不同的两条也得有确定的先后，否则结果随到达次序变。
    private static func newer(_ a: SyncRecord, _ b: SyncRecord, leavingOut own: [String]) -> SyncRecord {
        if a.stamp != b.stamp { return a.stamp > b.stamp ? a : b }
        // 进到归并的值都过了 SyncCodec 或 SyncRecorder 的检查，一定写得成规范写法
        func bytes(_ r: SyncRecord) -> [UInt8] { (try? SyncCodec.canonical(own.isEmpty ? r.val : r.val.without(own))) ?? [] }
        let x = bytes(a), y = bytes(b)
        if x != y { return y.lexicographicallyPrecedes(x) ? a : b }
        guard let p = a.b else { return b }         // 没有 b 的排在最前
        guard let q = b.b else { return a }
        return p >= q ? a : b
    }
    private static func rank(_ v: SyncObject) -> Int { v["s"]?.string.flatMap { readOrder.firstIndex(of: $0) } ?? 0 }

    static func ranges(_ v: SyncObject) -> [[Int64]] { (v["ranges"]?.array ?? []).map { ($0.array ?? []).compactMap(\.int) } }
    static func json(_ r: [[Int64]]) -> SyncJSON { .arr(r.map { .arr($0.map { .int($0) }) }) }
    /// 听过的范围取并集：按起点排，相邻或重叠的并成一段（条文 5.5，与内核的 CoreDocs.mergeRanges 相同）
    public static func mergeRanges(_ list: [[Int64]]) -> [[Int64]] {
        var out: [[Int64]] = []
        for r in list.filter({ $0.count == 2 }).sorted(by: { $0.lexicographicallyPrecedes($1) }) {
            if let l = out.last, r[0] <= l[1] + 1 { out[out.count - 1][1] = max(l[1], r[1]) } else { out.append(r) }
        }
        return out
    }

    /// 归并两条长文字时要另存的那一条（条文 5.8）；不用存回 nil。宁可多存，不可漏存。
    ///
    /// 同一台设备写的，后一条本来都看过前一条，不用管。`unseen` 是例外：库还原之后，从自己文件里读回的那一条还没落下，
    /// 用户在界面上看到的是更早的。
    public static func loser(_ a: SyncRecord, _ b: SyncRecord, unseen: Bool = false) -> SyncRecord? {
        guard SyncCatalog.current.field(a.key)?.keepsLoser == true, unseen || !SyncBytes.same(a.d, b.d) else { return nil }
        let win = join(a, b), lose = win.stamp == a.stamp ? b : a
        guard let text = lose.val["text"]?.string, !text.isEmpty else { return nil }      // 清空或空文字，没有可找回的
        if let w = win.val["text"]?.string, SyncBytes.same(w, text) { return nil }
        if let seen = win.b, SyncBytes.same(seen.d, lose.d), seen >= lose.stamp { return nil }
        return lose
    }
}
