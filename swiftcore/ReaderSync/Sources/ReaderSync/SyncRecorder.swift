import Foundation

/// 把本机的改动写成记录（条文 4.2 取时间、5.3 至 5.9 的写法）。两端都经过它，写法只有一份。
///
/// 只写进存储（sync_own 与 sync_items），不碰业务表，也不写文件。`at` 都是用户操作的那一刻。
/// `uid` 传本机登记的那个（sync_docs.uid），不传归一后的。
///
/// 处理一批改动建一个，在同一个交易里用完：别名只读一次。收下别台的记录之后要另建。
public struct SyncRecorder {
    public let store: SyncStore
    public let device: String
    private let landsLater: Bool
    private final class Kept { var alias: SyncAlias? }
    private let kept = Kept()

    /// `landsLater`：先写记录、之后才写业务文件的（手机，条文 8.2）传 true。写下的先算没落下，业务文件写成后逐条 `store.land`，
    /// 中途退出的由 `store.pending()` 补落。用户看得见自己刚写的，所以取时间时照样算它。
    public init(_ store: SyncStore, device: String, landsLater: Bool = false) { self.store = store; self.device = device; self.landsLater = landsLater }

    private func landed() throws -> SyncView {
        if let a = kept.alias { return SyncView(store, landed: true, alias: a) }
        let v = try SyncView(store, landed: true)
        kept.alias = v.alias
        return v
    }

    /// 写一个登记项。值写不出去（太长、含小数、类型不符）时标为 held 并回 nil，这一项什么都不写。
    ///
    /// - 带界的只给 `on`，`cut` 在这里填：删除或归档写本条的时间，恢复照抄已落下的。
    /// - `read.st` 走 `read(_:state:progress:resetAt:at:)`。
    /// - `base` 只用于长文字：界面载入这段文字时已落下的那一条的 `[t, d]`。
    @discardableResult
    public func write(_ key: SyncKey, _ val: SyncObject, base: SyncStamp? = nil, at: Int64) throws -> SyncRecord? {
        try settle(before: key, val, at: at)
        let r = try put(key, val, base: base, at: at)
        // 加入清单即取消归档
        if let r, r.isJoin { for g in try archived(key.tail) { _ = try put(SyncKey("doc", g, "arch"), ["on": 0], at: at) } }
        return r
    }

    private func put(_ key: SyncKey, _ val: SyncObject, base: SyncStamp? = nil, at: Int64) throws -> SyncRecord? {
        let t = try SyncClock.next(key, val, at: at, in: landed()), old = try store.item(key)
        let v = filled(key, SyncCatalog.current.renew(key, from: old?.record.val, to: val), t, cut: old?.landed.cut ?? .zero)
        let keepsLoser = SyncCatalog.current.field(key)?.keepsLoser == true
        let r = SyncRecord(key, t: t, d: device, b: keepsLoser ? try basis(key, base) : nil, val: v)
        guard try fits(r) else { return nil }
        if try store.held(key) { try store.setHeld(key, false) }
        let last = try store.own(key), slow = SyncLog.isSlow(key, v, after: old?.landed?.val)
        // 还没写出去的那一条是快的，合在一起也按快的算（条文 6.7）
        try store.putOwn(SyncOwn(record: last.map { SyncMerge.join($0.record, r) } ?? r, slow: slow && (last.map { $0.written || $0.slow } ?? true), wrote: last?.wrote))
        try store.merge(r, landsLater ? .later : .written)
        if key.c == "alias" { kept.alias = nil }
        try store.keepUnseenText(deletedBy: r)
        return r
    }
    // 值里由写法决定的几项，没给的填上
    private func filled(_ key: SyncKey, _ val: SyncObject, _ t: Int64, cut: SyncStamp) -> SyncObject {
        var v = val
        let mine = SyncStamp(t, device)
        switch SyncCatalog.current.field(key)?.rule {
        case .bounded: if v["cut"] == nil { v["cut"] = (v["on"] == .int(key.f == "arch" ? 1 : 0) ? mine : cut).json }
        case .epoch:
            if v["e"] == nil { v["e"] = mine.json }
            if v["z"] == nil { v["z"] = .int(t) }
        default: break
        }
        return v
    }
    private func fits(_ r: SyncRecord) throws -> Bool {
        do { _ = try SyncCodec.encode(SyncLine(n: SyncCodec.maxInteger, r)); return true }       // 序号还没取，按最长的算
        catch is SyncCodecError { try store.setHeld(r.key, true); return false }
    }

    // 条文 5.8 的 `b`：载入的是别台设备写的，就是它；是本机自己写的，沿用那一条的，所以连存几次不变。
    // 库还原后从自己文件里读回、还没落下的那一条用户没看过，不能沿用它的：宁可当作没看过别人的
    private func basis(_ key: SyncKey, _ base: SyncStamp?) throws -> SyncStamp? {
        guard let base, SyncBytes.same(base.d, device) else { return base }
        let own = try store.own(key)?.record, seen = try store.landed(key)
        return seen.map { SyncBytes.same($0.d, device) && $0.stamp != own?.stamp } ?? false ? nil : own?.b
    }

    // ---------- 首次开启（条文 7.7 第 5 步、8.5）----------
    /// 把业务表里现有的一个值编成记录。`t` 照条文的表给，照原样用：不看已落下的与先决项，否则先编的会把后编的抬到它后面。
    /// `cut`、`e`、`z` 在值里给；没给的等于这一条自己的时间（恢复与取消归档的 `cut` 为 `[0,""]`）。
    ///
    /// 各条按什么次序编、重复编几次、同一个 uid 的几行各编一次，结果都相同。编不出来的标为 held 并回 nil。
    @discardableResult
    public func adopt(_ key: SyncKey, _ val: SyncObject, t: Int64) throws -> SyncRecord? {
        let t = min(max(0, t), SyncCodec.maxInteger), r = SyncRecord(key, t: t, d: device, val: filled(key, val, t, cut: .zero))
        guard try fits(r) else { return nil }
        let last = try store.own(key), now = last.map { SyncMerge.join($0.record, r) } ?? r
        if now != last?.record { try store.putOwn(SyncOwn(record: now, wrote: last?.wrote)) }
        try store.merge(r, .adopted)
        if key.c == "alias" { kept.alias = nil }
        return r
    }

    // ---------- 落实隐式的恢复 ----------
    // 归档、移除、删除之后又加入了内容，投影就当它取消了归档、恢复了（条文 5.7），记录里却仍是归档、已删除，全靠那条内容撑着。
    // 用户看不出分别：他移出那一篇、删掉那条笔记，整份清单、整篇文献就跟着不见，或自己回到归档。
    // 所以动到这些东西之前，先写一条记录把它定下来。
    //
    // 时间取使它恢复的那条内容的，不取现在：这件事在那时就发生了。取现在的话，没看见后一次删除的设备改一下名，就会压过那次删除。
    //
    // 研究记录与自定列不必管：使清单恢复的是它们的 `made`，删掉之后 `made` 还在，清单不会跟着不见。
    private func settle(before key: SyncKey, _ val: SyncObject, at: Int64) throws {
        let off = val["on"] == .int(0)
        switch (key.c, key.f) {
        case ("list", "is"): if off { try settleArchives(in: key.k) }
        case ("list", _): try settleList(key.k)
        case ("member", "in"):
            try settleList(key.listID)
            if off { try settleDoc(key.tail); try settleArchive(key.tail) }
        case ("member", _): try settleList(key.listID)
        case ("note", "is"), ("ask", "is"), ("pdfnote", "is"):
            if off, let uid = try landed().record(SyncKey(key.c, key.k, "made"))?.val["doc"]?.string { try settleDoc(uid) }
        case ("pdfnote", "note"): try followText(key.k, val, at: at)
        default: break
        }
    }
    private func settleList(_ id: String) throws {
        if let t = try landed().revived(list: id) { _ = try put(SyncKey("list", id, "is"), ["on": 1], at: t) }
    }
    private func settleDoc(_ uid: String) throws {
        let v = try landed()
        for g in v.alias.group(of: uid) where try !v.record(SyncKey("doc", g, "is")).isOn {
            if let t = SyncDocPart(g, try v.records(owner: g)).revived { _ = try put(SyncKey("doc", g, "is"), ["on": 1], at: t) }
        }
    }
    // 组内归档记录仍是归档的各个 uid。移除之前的归档已经不算，不必取消；写了反而会使那个 uid 恢复
    private func archived(_ uid: String) throws -> [String] {
        let v = try landed()
        return try v.alias.group(of: uid).filter { g in
            guard let r = try v.record(SyncKey("doc", g, "arch")), r.val["on"] == .int(1) else { return false }
            return try r.stamp > v.record(SyncKey("doc", g, "is")).cut
        }
    }
    private func settleArchive(_ uid: String) throws {
        let all = try archived(uid)
        guard !all.isEmpty, let t = try SyncMerge.docState(uid, in: landed()).unarchived() else { return }
        for g in all { _ = try put(SyncKey("doc", g, "arch"), ["on": 0], at: t) }
    }
    private func settleArchives(in list: String) throws {
        let v = try landed(), all = try v.records(c: "doc", f: "arch").filter { $0.val["on"] == .int(1) }
        if all.isEmpty { return }
        let members = Set(try v.records(owner: list, c: "member").filter(\.isJoin).map { ByteKey(v.alias.canon($0.key.tail)) })
        for u in Set(all.map { ByteKey(v.alias.canon($0.key.k)) }).intersection(members) { try settleArchive(u.s) }
    }

    /// 改批注的文字：同一处文字相同、并进去没显示的各条跟着改，否则它们带着旧的文字冒出来。
    /// 跟着改而不删掉：删掉中间的一条，同一处可能断成两处，别的空批注又会显示出来
    private func followText(_ id: String, _ val: SyncObject, at: Int64) throws {
        let v = try landed()
        guard let old = try v.record(SyncKey("pdfnote", id, "note"))?.val["text"]?.string, !old.isEmpty, val["text"] != .str(old),
              let uid = try v.record(SyncKey("pdfnote", id, "made"))?.val["doc"]?.string,
              let spot = try SyncMerge.docState(uid, in: v).pdfSpots.first(where: { $0.shown.contains { SyncBytes.same($0.id, id) } }) else { return }
        for p in spot.hidden where SyncBytes.same(p.shownText, old) {
            let key = SyncKey("pdfnote", p.id, "note")
            _ = try put(key, val, base: try v.record(key)?.stamp, at: at)
        }
    }

    // ---------- 读与未读、进度（5.4）----------
    /// 业务表里的状态、进度变成了这样。新纪元由值的变化判断（条文 7.5）。没有变化回 nil。
    /// `resetAt` 是标为未读那一刻的本机时间（progress_reset_at），只有标为未读时用到。
    @discardableResult
    public func read(_ uid: String, state: String, progress p: Int64, resetAt: Int64? = nil, at: Int64) throws -> SyncRecord? {
        let doc = try SyncMerge.docState(uid, in: landed()), old = doc.read
        let unread = state == "unread" && (old.shown != "unread" || p < old.p || resetAt.map { $0 > old.r } ?? false)
        if !unread && state == old.shown && p == old.p { return nil }
        // 这个 uid 移除之前的状态还留在登记项里，只是不算了（条文 5.4）。接着旧纪元写，归并时旧的「读完」会跟着回来，所以重新加入后第一次写要开新纪元
        let stale = doc.parts.contains { part in SyncBytes.same(part.uid, uid) && part.records.contains { $0.key.c == "read" && $0.stamp <= part.cut } }
        let fresh = stale || unread || (state == "done") != (old.shown == "done") || p < old.p
        var v: SyncObject = ["s": .str(state), "p": .int(p), "r": .int(unread ? max(old.r, resetAt ?? at) : old.r)]
        if !fresh { v["e"] = old.e.json }
        if !unread { v["z"] = .int(old.z) }
        let out = try write(SyncKey("read", uid, "st"), v, at: at)
        if unread, out != nil {
            for k in [SyncSpotKind.last, .text, .pdf] where doc.spot(k) != nil { try write(SyncKey("pos", uid, k.rawValue), .cleared, at: at) }
        }
        return out
    }

    // ---------- 文献：对组内现在还在的每个 uid 各写一条（5.7）----------
    private func standing(_ doc: SyncDocState) -> [SyncDocPart] { doc.parts.filter(\.exists) }

    public func archive(_ uid: String, _ on: Bool, at: Int64) throws {
        guard on else { try write(SyncKey("doc", uid, "arch"), ["on": 0], at: at); return }
        let parts = try standing(SyncMerge.docState(uid, in: landed())).map(\.uid)
        for g in parts.isEmpty ? [uid] : parts { try write(SyncKey("doc", g, "arch"), ["on": 1], at: at) }
    }

    /// 整篇移除。看得见的笔记、对话、批注各写自己的删除，没看见的不受影响。
    /// 书库里的文献与说明页不写 `doc.is`（条目还在，移除的只是阅读器里的那份），改为移出清单并清掉朗读位置；书库文献的批注不动。
    public func remove(_ uid: String, at: Int64) throws {
        let doc = try SyncMerge.docState(uid, in: landed()), parts = standing(doc), lists = try doc.lists()
        let kinds = doc.group.map(SyncID.kind), whole = !kinds.contains(.paper) && !kinds.contains(.coll)
        // 整篇都要移除，就不必先把它的恢复落实下来
        func delete(_ p: SyncPiece, _ val: SyncObject) throws { if whole { _ = try put(SyncKey(p.c, p.id, "is"), val, at: at) } else { try write(SyncKey(p.c, p.id, "is"), val, at: at) } }
        for p in doc.notes + doc.turns { try delete(p, ["on": 0, "del": .int(at)]) }
        if !kinds.contains(.paper) { for s in doc.pdfSpots { for p in s.shown + s.hidden { try delete(p, ["on": 0]) } } }
        if whole {
            for g in parts { try write(SyncKey("doc", g.uid, "is"), ["on": 0], at: at) }
            return
        }
        for l in lists { try removeMember(l, uid, at: at) }
        if doc.spot(.speech) != nil { try write(SyncKey("pos", uid, "speech"), .cleared, at: at) }
    }
    /// 本机新加了一篇文献：以前移除过的写恢复，没移除过的不写。
    ///
    /// 先把移除记为已落下：本机没有这一篇时，别台的移除一直挂着（条文 3.3），而它其实没有东西可落。不先记下，
    /// 取时间时不算它，慢钟的设备刚加进来的文献随即又被它移掉。
    public func restore(_ uid: String, at: Int64) throws {
        let key = SyncKey("doc", uid, "is")
        guard let gone = try store.get(key) else { return }
        try store.land(gone)
        if !Optional(gone).isOn { try write(key, ["on": 1], at: at) }
    }

    /// 删一条笔记、一轮对话或一条批注。`del` 是同一次清空对话共用的删除时间。
    /// 批注删一条时，同一处并进去而没显示的各条一并删，免得删了又冒出来。
    public func delete(_ c: String, _ id: String, del: Int64? = nil, at: Int64) throws {
        guard c == "pdfnote" else { try write(SyncKey(c, id, "is"), ["on": 0, "del": .int(del ?? at)], at: at); return }
        var ids = [id]
        let v = try landed()
        if let uid = try v.record(SyncKey(c, id, "made"))?.val["doc"]?.string,
           let spot = try SyncMerge.docState(uid, in: v).pdfSpots.first(where: { $0.shown.contains { SyncBytes.same($0.id, id) } }) { ids += spot.hidden.map(\.id) }
        for i in ids { try write(SyncKey(c, i, "is"), ["on": 0], at: at) }
    }

    // ---------- 清单 ----------
    /// 加进清单，照给的次序排在最后
    public func addMembers(_ list: String, _ uids: [String], added: Int64, at: Int64) throws {
        // 移出过的也算在内：多占的次序值无害，省得逐篇判断算不算数
        var last = try landed().records(owner: list, c: "member").filter { $0.key.f == "pos" }.map { $0.val["p"]?.int }
        for u in uids {
            try write(.member(list, u, "in"), ["on": 1, "added": .int(added)], at: at)
            let p = SyncOrder.next(after: last)
            try write(.member(list, u, "pos"), ["p": .int(p)], at: at)
            last = [p]
        }
    }
    public func addMember(_ list: String, _ uid: String, added: Int64, at: Int64) throws { try addMembers(list, [uid], added: added, at: at) }
    public func removeMember(_ list: String, _ uid: String, at: Int64) throws {
        let parts = standing(try SyncMerge.docState(uid, in: landed())).map(\.uid)
        for g in parts.isEmpty ? [uid] : parts { try write(.member(list, g, "in"), ["on": 0], at: at) }
    }
    /// 调整一份清单的次序。`uids` 是调整后的次序，用本机登记的 uid
    public func reorder(_ list: String, _ uids: [String], at: Int64) throws {
        let v = try landed()
        let now = Dictionary(try SyncMerge.listState(list, in: v).members().map { (ByteKey($0.uid), $0.p) }, uniquingKeysWith: { a, _ in a })
        for c in SyncOrder.changes(from: uids.map { ($0, now[ByteKey(v.alias.canon($0))] ?? nil) }, to: uids) { try write(.member(list, c.uid, "pos"), ["p": .int(c.p)], at: at) }
    }
    /// 建一个自定列（第二批）。同名列删过的，编号相同，要连删除一起撤回
    public func addColumn(_ list: String, name: String, question: String, created: Int64, at: Int64) throws {
        let k = list + "/" + SyncID.column(name)
        if !(try store.landed(SyncKey("col", k, "is")).isOn) { try write(SyncKey("col", k, "is"), ["on": 1], at: at) }
        try write(SyncKey("col", k, "made"), ["name": .str(name), "question": .str(question), "created": .int(created)], at: at)
    }
}
