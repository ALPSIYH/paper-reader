import Foundation

/// 读与未读、进度（条文 5.4）
public struct SyncProgress: Equatable, Sendable {
    /// 纪元、状态、进度，照合并结果
    public var e: SyncStamp = .zero
    public var s = "unread"
    public var p: Int64 = 0
    /// 落到 progress_reset_at；0 写空值
    public var r: Int64 = 0
    public var z: Int64 = 0
    /// 落到 read_state 的状态：标为未读之后又朗读过的，是在读
    public var shown = "unread"
}
public enum SyncSpotKind: String, Sendable, CaseIterable { case last, text, pdf, speech }

/// 一条笔记、一轮对话或一条批注
public struct SyncPiece: Sendable {
    public let c: String
    public let id: String
    public fileprivate(set) var made: SyncRecord?
    public fileprivate(set) var gone: SyncRecord?
    public fileprivate(set) var text: SyncRecord?
    public fileprivate(set) var places: [SyncRecord] = []

    /// 文字修改晚于删除的，删除不算（条文 5.7）。机器对位 `at` 不使它恢复
    public var visible: Bool {
        guard made != nil else { return false }
        if gone.isOn { return true }
        return text.map { $0.stamp > gone!.stamp } ?? false
    }
    /// 现在的文字：笔记没改过就用第一次的；批注的文字只在 `note` 里，`made.text` 是它标的那段原文
    public var shownText: String {
        text?.val["text"]?.string ?? (c == "pdfnote" ? "" : made?.val["text"]?.string ?? "")
    }
    var created: Int64 { made?.val["created"]?.int ?? 0 }
    static func inOrder(_ a: SyncPiece, _ b: SyncPiece) -> Bool { a.created != b.created ? a.created < b.created : SyncBytes.less(a.id, b.id) }
}
/// 矩形相同的一处批注：显示哪几条，哪几条并进去了不显示
public struct SyncPdfSpot: Sendable {
    public var shown: [SyncPiece]
    public var hidden: [SyncPiece]
}

/// 一个原始 uid 名下的合并结果。删除、归档、移出只作用在写它的那个 uid 上，先在这一层算完，再按组合成（条文 5.7）
struct SyncDocPart {
    let uid: String
    let records: [SyncRecord]
    let pieces: [SyncPiece]
    let cut: SyncStamp
    let archive: SyncRecord?
    let exists: Bool
    /// 移除之后又恢复的，回使它恢复的内容里最晚的时间；没有移除、或没有恢复为 nil
    let revived: Int64?

    init(_ uid: String, _ records: [SyncRecord]) {
        self.uid = uid; self.records = records
        var found: [SyncKey: SyncPiece] = [:]
        var gone: SyncRecord?, arch: SyncRecord?
        for r in records {
            switch r.key.c {
            case "note", "ask", "pdfnote":
                let id = SyncKey(r.key.c, r.key.k, "")
                var p = found[id] ?? SyncPiece(c: r.key.c, id: r.key.k)
                switch r.key.field {
                case "made": p.made = r
                case "is": p.gone = r
                case "text", "note": p.text = r
                default: p.places.append(r)
                }
                found[id] = p
            case "doc" where r.key.f == "is": gone = r
            case "doc" where r.key.f == "arch": arch = r
            default: break
            }
        }
        pieces = found.values.sorted(by: SyncPiece.inOrder)
        let cut = gone.cut
        self.cut = cut
        archive = arch
        let content = pieces.filter(\.visible).map { max($0.made?.t ?? 0, $0.text?.t ?? 0) } + records.filter { $0.stamp > cut && SyncDocPart.byUser($0) }.map(\.t)
        exists = gone.isOn || !content.isEmpty
        revived = gone.isOn ? nil : content.max()
    }
    // 用户写的、晚于移除就使文献恢复的那几种（条文 5.7）。`doc.info`、`doc.sect` 是机器写的，不算
    private static func byUser(_ r: SyncRecord) -> Bool {
        switch r.key.c {
        case "flag", "rating", "read", "pos", "heard": return true
        case "doc": return ["arch", "sedit", "mode", "voice", "lang"].contains(r.key.field)
        case "member": return r.isJoin
        default: return false
        }
    }
}

/// 一篇文献的投影。一组 uid 合成一篇
public struct SyncDocState {
    /// 归一后的 uid
    public let uid: String
    /// 组内的全部原始 uid
    public let group: [String]
    let parts: [SyncDocPart]
    private let view: SyncView

    init(_ uid: String, in view: SyncView) throws {
        self.uid = view.alias.canon(uid)
        self.view = view
        group = view.alias.group(of: uid)
        parts = try group.compactMap { g in
            let all = try view.records(owner: g)
            return all.isEmpty ? nil : SyncDocPart(g, all)
        }
    }

    /// 组内任一个有记录的 uid 在即为在
    public var present: Bool { parts.contains(where: \.exists) }

    // 各 uid 的同一字段归并成一条。`afterCut`：先去掉不晚于自己那个 uid 的移除的
    private func joined(_ c: String, _ f: String, afterCut: Bool) -> SyncRecord? {
        var out: SyncRecord?
        for p in parts { for r in p.records where r.key.c == c && SyncBytes.same(r.key.f, f) && (!afterCut || r.stamp > p.cut) { out = out.map { SyncMerge.join($0, r) } ?? r } }
        return out
    }
    private func params(_ c: String, _ field: String) -> [String] {
        Set(parts.flatMap { $0.records.filter { $0.key.c == c && $0.key.field == field }.compactMap { $0.key.param.map(ByteKey.init) } }).sorted().map(\.s)
    }

    /// `doc` 类的一个字段：info、lang、mode、voice.<服务>、sect.<draft>、sedit.<draft> 等。没有或已清空回 nil
    public func field(_ f: String) -> SyncObject? { joined("doc", f, afterCut: false).flatMap { $0.val.isCleared ? nil : $0.val } }
    /// 带参数的字段现有哪些参数，例如 `voice` 的各个服务编号
    public func fields(_ name: String) -> [String] { params("doc", name) }
    public var flag: String? { joined("flag", "v", afterCut: true)?.val["color"]?.string }
    public var rating: Int64? { joined("rating", "v", afterCut: true)?.val["level"]?.int }

    /// 听过的范围，按阅读稿版本分开，不换算不混合（条文 3.4）
    public var heard: [(draft: String, ranges: [[Int64]])] {
        params("heard", "r").compactMap { d in joined("heard", "r." + d, afterCut: true).map { (d, SyncMerge.ranges($0.val)) } }
    }

    public var read: SyncProgress {
        var out = SyncProgress()
        if let v = joined("read", "st", afterCut: true)?.val {
            out.e = SyncStamp(v["e"]) ?? .zero
            out.s = v["s"]?.string ?? out.s
            out.p = v["p"]?.int ?? 0; out.r = v["r"]?.int ?? 0; out.z = v["z"]?.int ?? 0
        }
        out.shown = out.s
        if out.s == "unread", let s = spot(.speech), s.t > max(out.e.t, out.z) { out.shown = "reading" }
        return out
    }
    /// 上次停的地方或朗读位置；没有、已清空、或因标为未读而作废的回 nil。朗读位置不因标为未读作废，另由 `speechTime` 挡
    public func spot(_ which: SyncSpotKind) -> SyncRecord? {
        guard let r = joined("pos", which.rawValue, afterCut: true), !r.val.isCleared else { return nil }
        if which != .speech, r.t <= joined("read", "st", afterCut: true)?.val["z"]?.int ?? 0 { return nil }
        return r
    }
    /// 朗读位置落到 positions.updated_at 的时间（条文 5.4 末段）：不晚于本机现在；标为未读之前的再不晚于 `r`，
    /// 这样显示进度时才会被 progress_reset_at 挡住
    public func speechTime(now: Int64) -> Int64? {
        guard let s = spot(.speech) else { return nil }
        let st = read
        return s.t <= st.z ? min(s.t, now, st.r) : min(s.t, now)
    }

    private func visible(_ c: String) -> [SyncPiece] { parts.flatMap { $0.pieces.filter { $0.c == c && $0.visible } }.sorted(by: SyncPiece.inOrder) }
    public var notes: [SyncPiece] { visible("note") }
    public var turns: [SyncPiece] { visible("ask") }
    /// PDF 批注按处归并（条文 5.7）。「差在千分之一以内」不传递（甲近乙、乙近丙而甲不近丙），这里把连得上的都归成一处：
    /// 这样删掉其中一条后，剩下的不会跑去和别处的合并，也就不会有显示着的忽然不见
    public var pdfSpots: [SyncPdfSpot] {
        var spots: [[SyncPiece]] = []
        for p in visible("pdfnote") {
            let near = spots.indices.filter { i in spots[i].contains { SyncDocState.sameSpot($0, p) } }
            guard let first = near.first else { spots.append([p]); continue }
            spots[first].append(p)
            for i in near.dropFirst().reversed() { spots[first] += spots.remove(at: i) }
        }
        return spots.map { all in
            let all = all.sorted(by: SyncPiece.inOrder)
            var texts: Set<ByteKey> = [], shown: [SyncPiece] = [], hidden: [SyncPiece] = []
            for p in all { if !p.shownText.isEmpty && texts.insert(ByteKey(p.shownText)).inserted { shown.append(p) } else { hidden.append(p) } }
            if shown.isEmpty { shown = [hidden.removeFirst()] }
            return SyncPdfSpot(shown: shown, hidden: hidden)
        }
    }
    private static func sameSpot(_ a: SyncPiece, _ b: SyncPiece) -> Bool {
        guard let x = a.made?.val, let y = b.made?.val, x["page"] == y["page"], let p = x["rects"]?.array, let q = y["rects"]?.array, !p.isEmpty, p.count == q.count else { return false }
        return zip(p, q).allSatisfy { r, s in
            guard let r = r.array, let s = s.array, r.count == s.count else { return false }
            return zip(r, s).allSatisfy { u, v in u.int.flatMap { u in v.int.map { u.subtractingReportingOverflow($0) } }.map { !$0.overflow && $0.partialValue.magnitude <= 1000 } ?? false }
        }
    }

    /// 还算数的加入记录：晚于清单删除、文献移除、归档三个界限，后两个只看自己那个 uid 的
    private func joins() throws -> [SyncRecord] {
        try parts.flatMap { p in try p.records.filter { try $0.isJoin && $0.stamp > max(p.cut, p.archive.cut) && $0.stamp > view.cut(ofList: $0.key.listID) } }
    }
    /// 在哪些清单里，按清单编号排
    public func lists() throws -> [String] { Set(try joins().map { ByteKey($0.key.listID) }).sorted().map(\.s) }
    // 移除之前的归档不算，否则重新加入的文献一加进来就是归档的
    private var archive: SyncRecord? { joined("doc", "arch", afterCut: true) }
    /// 归档：组内归档记录归并后是归档，而且没有可见的成员（归档后又加入清单即取消归档）
    public func archived() throws -> Bool { try archive?.val["on"] == .int(1) && joins().isEmpty }
    /// 记录里仍是归档、因为后来加入清单才不算的，回这些加入里最晚的时间；其余回 nil
    func unarchived() throws -> Int64? { archive?.val["on"] == .int(1) ? try joins().map(\.t).max() : nil }
}
