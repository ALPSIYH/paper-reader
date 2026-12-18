import Foundation

/// 清单里的一篇
public struct SyncMember: Equatable, Sendable {
    /// 归一后的 uid
    public var uid: String
    public var added: Int64
    /// 次序，数据库里的 pos 乘 1,000,000；没有为 nil，排在最后
    public var p: Int64?
}
/// 自定列（第二批）
public struct SyncColumn: Sendable {
    public let id: String
    public let made: SyncObject
    /// 还有效的格子，键是归一后的 uid
    public let cells: [(uid: String, val: SyncObject)]
}

/// 一份清单、主题或项目的投影。成员、研究记录、自定列用到才读
public struct SyncListState {
    public let id: String
    public let exists: Bool
    let cut: SyncStamp
    private let records: [SyncRecord]       // 只有 `list` 类的
    private let view: SyncView

    init(_ id: String, in view: SyncView) throws {
        self.id = id; self.view = view
        records = try view.records(c: "list", k: id)
        cut = try view.cut(ofList: id)
        let known = try !records.isEmpty || ["member", "log", "col"].contains { try !view.records(owner: id, c: $0).isEmpty }
        exists = try known && (records.first { $0.key.f == "is" }.isOn || view.revived(list: id) != nil)
    }
    func record(_ f: String) -> SyncRecord? { records.first { SyncBytes.same($0.key.f, f) } }
    /// `list` 类的一个字段：name、kind、rule、note、attr.<键>、review。没有或已清空回 nil
    public func field(_ f: String) -> SyncObject? { record(f).flatMap { $0.val.isCleared ? nil : $0.val } }
    public var attrs: [String] { records.filter { $0.key.field == "attr" && !$0.val.isCleared }.compactMap(\.key.param).sorted(by: SyncBytes.less) }
    public var p: Int64? { field("pos")?["p"]?.int }
    public var created: Int64 { field("made")?["created"]?.int ?? 0 }

    /// 可见的成员，排好次序。同一篇的几个 uid 合成一个
    public func members() throws -> [SyncMember] {
        guard exists else { return [] }
        let records = try view.records(owner: id, c: "member")
        var byDoc: [ByteKey: SyncRecord] = [:]
        // 三种作废（清单删除、文献移除、归档）都只看自己那个 uid 的界限
        for r in records where try r.isJoin && r.stamp > cut && r.stamp > view.cut(ofDoc: r.key.tail) {
            let doc = ByteKey(view.alias.canon(r.key.tail))
            byDoc[doc] = byDoc[doc].map { SyncMerge.join($0, r) } ?? r
        }
        // 次序取组内各 uid 中最新的一条，不限于可见的那几条：本机写次序用自己的 uid，而使这一篇可见的成员可能是另一端用别的 uid 写的，
        // 只认可见的那几条，这台设备调次序就不会生效
        var places: [ByteKey: SyncRecord] = [:]
        for r in records where r.key.f == "pos" {
            let doc = ByteKey(view.alias.canon(r.key.tail))
            places[doc] = places[doc].map { SyncMerge.join($0, r) } ?? r
        }
        return byDoc.map { SyncMember(uid: $0.key.s, added: $0.value.val["added"]?.int ?? 0, p: places[$0.key]?.val["p"]?.int) }
            .sorted { SyncMerge.inOrder(($0.p, $0.added, $0.uid), ($1.p, $1.added, $1.uid)) }
    }

    /// 研究记录（第二批）
    public func logs() throws -> [(id: String, val: SyncObject)] {
        guard exists else { return [] }
        let records = try view.records(owner: id, c: "log")
        return records.filter { r in
            r.key.f == "made" && r.stamp > cut && records.first { $0.key == SyncKey("log", r.key.k, "is") }.isOn
        }.map { ($0.key.tail, $0.val) }.sorted { SyncBytes.less($0.0, $1.0) }
    }

    /// 自定列（第二批）。`made` 要晚于清单与这一列的删除界限；格子要晚于这一列的删除界限，而且是照现在的问题抽的
    public func columns() throws -> [SyncColumn] {
        guard exists else { return [] }
        let records = try view.records(owner: id, c: "col")
        return records.filter { $0.key.f == "made" }.compactMap { made -> SyncColumn? in
            let mine = records.filter { SyncBytes.same($0.key.k, made.key.k) }
            let gone = mine.first { $0.key.f == "is" }
            guard gone.isOn, made.stamp > cut, made.stamp > gone.cut else { return nil }
            let want = SyncID.question(made.val["question"]?.string ?? "")
            var cells: [ByteKey: SyncRecord] = [:]
            for r in mine where r.key.field == "cell" && r.stamp > gone.cut && r.val["qh"]?.string == want {
                let doc = ByteKey(view.alias.canon(r.key.param ?? ""))
                cells[doc] = cells[doc].map { SyncMerge.join($0, r) } ?? r
            }
            return SyncColumn(id: made.key.tail, made: made.val, cells: cells.sorted { $0.key < $1.key }.map { ($0.key.s, $0.value.val) })
        }.sorted { SyncBytes.less($0.id, $1.id) }
    }
}

// ---------- 次序的编码（条文 5.9）----------
public enum SyncOrder {
    public static let unit: Int64 = 1_000_000

    /// 数据库里的 pos 编成 `p`。四舍五入，不能舍去：p / 1,000,000 存成浮点后可能略小于原值，舍去会差 1
    public static func encode(_ pos: Double) -> Int64 { Int64((pos * Double(unit)).rounded()) }

    /// 排好次序的各篇落到 playlist_items.pos 的数。`p` 相同的依次加 1e-10，各处不同的排序写法就得到同一个次序，再编码仍是原值。
    /// 没有 `p` 的排在最后；这一栏不许空，给它们接着往后的整数。
    public static func landing(_ ps: [Int64?]) -> [Double] {
        var out: [Double] = [], same = 0, last: Int64 = 0
        for (i, p) in ps.enumerated() {
            guard let p else { last += unit; out.append(Double(last) / Double(unit)); continue }
            same = i > 0 && ps[i - 1] == p ? same + 1 : 0
            last = max(last, p)
            out.append(Double(p) / Double(unit) + Double(same) * 1e-10)
        }
        return out
    }
    /// 新加入的排在最后
    public static func next(after ps: [Int64?]) -> Int64 { (ps.compactMap { $0 }.max() ?? 0) + unit }

    /// 调整次序后要写出哪几条。`now` 是调整前的各篇与已落下的 `p`，`order` 是调整后的次序（同样的几篇）。
    /// 有 `p` 相同或缺的，在它们之间交换写不出变化，先整份重编为 1、2、3……；否则只在原有的位置之间交换。只回数值真的变了的。
    public static func changes(from now: [(uid: String, p: Int64?)], to order: [String]) -> [(uid: String, p: Int64)] {
        let ps = now.compactMap(\.p)
        let slots = Set(ps).count == now.count ? ps.sorted() : (1...max(now.count, 1)).map { Int64($0) * unit }
        let old = Dictionary(now.map { (ByteKey($0.uid), $0.p) }, uniquingKeysWith: { a, _ in a })
        return zip(order, slots).compactMap { uid, p in
            guard let was = old[ByteKey(uid)], was != p else { return nil }
            return (uid, p)
        }
    }
}
