import Foundation

/// 标识的归一（条文 3.3）。只在算投影时用，记录里一律存写出时的原始 uid。
public struct SyncAlias: Sendable {
    private var next: [ByteKey: String] = [:]
    private var groups: [ByteKey: [String]] = [:]

    public init() {}
    /// 由 `alias` 类的合并结果建成
    public init(_ records: [SyncRecord]) {
        var nodes: Set<ByteKey> = []
        for r in records {
            guard let to = r.val["to"]?.string else { continue }
            next[ByteKey(r.key.k)] = to
            nodes.insert(ByteKey(r.key.k)); nodes.insert(ByteKey(to))
        }
        for n in nodes { groups[ByteKey(canon(n.s)), default: []].append(n.s) }
        for k in groups.keys { groups[k]!.sort(by: SyncBytes.less) }
    }

    /// 沿别名走到头；走进环时取环内按字节最小的。指向自己的别名等于取消，归一结果是它自己。
    public func canon(_ uid: String) -> String {
        var path = [uid]
        while let to = next[ByteKey(path[path.count - 1])] {
            if let i = path.firstIndex(where: { SyncBytes.same($0, to) }) { return path[i...].min(by: SyncBytes.less)! }
            path.append(to)
        }
        return path[path.count - 1]
    }
    /// 归一结果相同的全部 uid，按字节排好
    public func group(of uid: String) -> [String] { groups[ByteKey(canon(uid))] ?? [uid] }

    /// 一组对应的书库条目：组内在书库里现有的文件夹名，有几个时取按字节最小的。书库改名又改回会成环，
    /// 归一结果可能是已经没有的名字，所以不能直接拿它去找。
    ///
    /// `folder` 传入 `paper:` 的 uid，回书库里对应的文件夹原名，没有回 nil。按 `SyncID.paper(文件夹名)` 去比，不要拆开 uid 去比：
    /// uid 里的名字转成了 NFC，与书库里的写法可能不同。
    public func libraryFolder(of uid: String, folder: (String) -> String?) -> String? {
        for u in group(of: uid) where SyncID.kind(u) == .paper { if let f = folder(u) { return f } }
        return nil
    }

    /// 书库改名（书库里多出来的条目里找旧条目的 PDF）与读到未知的 `pdf:`（书库现有条目里找）用的是同一个判断：
    /// 恰有一个条目的某份 PDF 指纹相同才算对上，没有或不止一个都回 nil。
    /// 指纹可以是全长的，也可以是 uid 里的前 32 位。
    public static func onlyMatch(_ hash: String, in folders: [(folder: String, hashes: [String])]) -> String? {
        let want = hash.lowercased().prefix(SyncID.pdfLength)
        guard want.count == SyncID.pdfLength else { return nil }
        let hit = folders.filter { $0.hashes.contains { $0.lowercased().prefix(SyncID.pdfLength) == want } }
        return hit.count == 1 ? hit[0].folder : nil
    }
}
