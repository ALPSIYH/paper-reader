import Foundation

/// 看合并结果的一个角度：全部已收下的，或只看已落下的（条文 7.5：与业务表比、取时间时都用已落下的）。
///
/// 别名与各篇、各份清单的删除界限读一次就留着。算一批的投影只建一个，各篇、各份清单共用；存储里的内容变了要重建。
public struct SyncView {
    public let store: SyncStore
    public let landed: Bool
    public let alias: SyncAlias
    private let cuts = Cuts()

    public init(_ store: SyncStore, landed: Bool = false) throws {
        self.init(store, landed: landed, alias: SyncAlias(try store.items(c: "alias", f: "to").compactMap { landed ? $0.landed : $0.record }))
    }
    init(_ store: SyncStore, landed: Bool, alias: SyncAlias) { self.store = store; self.landed = landed; self.alias = alias }

    private func pick(_ items: [SyncItem]) -> [SyncRecord] { items.compactMap { landed ? $0.landed : $0.record } }
    func record(_ key: SyncKey) throws -> SyncRecord? { try store.item(key).flatMap { landed ? $0.landed : $0.record } }
    /// 一个 uid 或清单名下的全部。别名的键也是 uid，但它说的是标识，不算这篇文献的内容
    func records(owner: String) throws -> [SyncRecord] { pick(try store.items(owner: owner)).filter { $0.key.c != "alias" } }
    func records(owner: String, c: String) throws -> [SyncRecord] { pick(try store.items(owner: owner, c: c)) }
    func records(c: String, k: String) throws -> [SyncRecord] { pick(try store.items(c: c, k: k)) }
    func records(c: String, f: String?) throws -> [SyncRecord] { pick(try store.items(c: c, f: f)) }

    // ---------- 成员算不算数（条文 5.7）----------
    // 一条加入记录要晚于清单删除、文献移除、归档三个界限。文献与清单在不在不必另查：晚于界限的加入本身就使它们存在，
    // 所以不用为了一份清单把其中每一篇的笔记、对话都读出来
    private final class Cuts {
        var lists: [ByteKey: SyncStamp] = [:]
        var docs: [ByteKey: SyncStamp]?
    }
    func cut(ofList id: String) throws -> SyncStamp {
        if let c = cuts.lists[ByteKey(id)] { return c }
        let c = try record(SyncKey("list", id, "is")).cut
        cuts.lists[ByteKey(id)] = c
        return c
    }
    /// 移除与归档两个界限中较大的。移除过或归档过的文献不多，一次全部读出，比逐篇去查快
    func cut(ofDoc uid: String) throws -> SyncStamp {
        if cuts.docs == nil {
            var all: [ByteKey: SyncStamp] = [:]
            for f in ["is", "arch"] { for r in try records(c: "doc", f: f) { all[ByteKey(r.key.k)] = max(all[ByteKey(r.key.k)] ?? .zero, Optional(r).cut) } }
            cuts.docs = all
        }
        return cuts.docs![ByteKey(uid)] ?? .zero
    }
    /// 删掉的清单又有了晚于删除的内容而恢复的，回这些内容里最晚的时间；没有删除、或没有这样的内容回 nil。
    /// 只有「加入了内容」才算，改名、改说明、调次序都不算（条文 5.7）
    func revived(list id: String) throws -> Int64? {
        let gone = try record(SyncKey("list", id, "is"))
        if gone.isOn { return nil }
        return try ["member", "log", "col"].flatMap { try records(owner: id, c: $0) }.filter { r in
            r.stamp > gone.cut && (r.key.c == "member" ? r.isJoin : r.key.f == "made")
        }.map(\.t).max()
    }
}

extension SyncRecord {
    /// 把一篇加进清单的记录
    var isJoin: Bool { key.c == "member" && key.f == "in" && val["on"] == .int(1) }
}
extension Optional where Wrapped == SyncRecord {
    /// 没有 `is` 记录即存在（条文 2.1）
    var isOn: Bool { self?.val["on"] != .int(0) }
    var cut: SyncStamp { SyncStamp(self?.val["cut"]) ?? .zero }
}

// ---------- 投影的入口 ----------
// 投影是合并结果的纯函数：不读本机时钟，不依赖记录到达的次序（条文 5.1）。
extension SyncMerge {
    /// 一篇文献：传组内任何一个 uid 都得到同一个结果
    public static func docState(_ uid: String, in view: SyncView) throws -> SyncDocState { try SyncDocState(uid, in: view) }
    public static func listState(_ id: String, in view: SyncView) throws -> SyncListState { try SyncListState(id, in: view) }
    /// 一篇在一份清单里的样子；不在这份清单里回 nil
    public static func memberState(_ list: String, _ uid: String, in view: SyncView) throws -> SyncMember? {
        let canon = view.alias.canon(uid)
        return try listState(list, in: view).members().first { SyncBytes.same($0.uid, canon) }
    }
    public static func readState(_ uid: String, in view: SyncView) throws -> SyncProgress { try docState(uid, in: view).read }
    public static func spot(_ uid: String, _ which: SyncSpotKind, in view: SyncView) throws -> SyncRecord? { try docState(uid, in: view).spot(which) }
    /// 一份清单里各篇的次序
    public static func order(_ list: String, in view: SyncView) throws -> [String] { try listState(list, in: view).members().map(\.uid) }
    /// 存在的全部清单，按清单之间的次序
    public static func lists(in view: SyncView) throws -> [SyncListState] {
        // 除了清单自己的字段，只看能使清单存在的内容；次序、格子多而无关
        let keys: [(String, String?)] = [("list", nil), ("member", "in"), ("log", "made"), ("col", "made")]
        let ids = Set(try keys.flatMap { try view.records(c: $0.0, f: $0.1) }.map { ByteKey($0.key.listID) })
        let all = try ids.map { try SyncListState($0.s, in: view) }.filter(\.exists)
        return all.sorted { inOrder(($0.p, $0.created, $0.id), ($1.p, $1.created, $1.id)) }
    }
    /// 一项没有别的规则的设置或条目（偏好、服务商设置、订阅来源与条目）现在的值；没有或已清空回 nil
    public static func value(_ key: SyncKey, in view: SyncView) throws -> SyncObject? { try view.record(key).flatMap { $0.val.isCleared ? nil : $0.val } }
    /// 订阅来源、条目在不在（条文 5.7）
    public static func exists(_ c: String, _ k: String, in view: SyncView) throws -> Bool {
        let all = try view.records(c: c, k: k)
        return !all.isEmpty && all.first { $0.key.f == "is" }.isOn
    }
    /// 全部设备写出的用量，同步页据此分设备列出
    public static func usage(in view: SyncView) throws -> [(key: SyncUsage.Key, n: Int64)] {
        try view.records(c: "usage", f: "n").compactMap { r in SyncUsage.Key(r.key.k).map { ($0, r.val["n"]?.int ?? 0) } }
    }

    /// `(p, 时间, 编号)` 升序，没有 `p` 的排在最后（条文 5.9）。成员与清单用同一条规则
    static func inOrder(_ a: (Int64?, Int64, String), _ b: (Int64?, Int64, String)) -> Bool {
        if a.0 != b.0 {
            guard let x = a.0 else { return false }
            guard let y = b.0 else { return true }
            return x < y
        }
        return a.1 != b.1 ? a.1 < b.1 : SyncBytes.less(a.2, b.2)
    }
}
