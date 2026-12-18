import Foundation

/// 一个登记项在本机的样子（sync_items 的一行）
public struct SyncItem: Equatable, Sendable {
    /// 合并结果
    public var record: SyncRecord
    /// 合并结果已经落进业务表
    public var applied: Bool
    /// 没落下时，用户在本机看得见的那一条：上一次落下的，或本机自己写了、业务文件还没写完的。从没有过为 nil
    public var previous: SyncRecord?
    /// 所属的原始 uid 或清单编号；成员的 owner 是 uid，owner2 是清单编号
    public var owner: String
    public var owner2: String?
    /// 已落下的那一条，也就是用户在本机看得见的。取时间、与业务表比、判断文字有没有被看过，用的都是它
    public var landed: SyncRecord? { applied ? record : previous }
    public init(record: SyncRecord, applied: Bool, previous: SyncRecord?, owner: String, owner2: String?) {
        self.record = record; self.applied = applied; self.previous = previous; self.owner = owner; self.owner2 = owner2
    }
}
/// 本机写出的一个登记项的最后一条（sync_own 的一行）
public struct SyncOwn: Equatable, Sendable {
    public var record: SyncRecord
    /// 写出序号。先取号存好、再写文件（条文 6.3），所以有号不等于已经写进去了
    public var n: Int64?
    /// 已写进文件（out=1）
    public var written: Bool
    /// 慢类：不急着写，同一登记项距上次写出满 5 分钟才写（条文 6.7）
    public var slow: Bool
    /// 这个登记项上次写进文件的时间，本机的钟；从没写过为 nil
    public var wrote: Int64?
    public init(record: SyncRecord, n: Int64? = nil, written: Bool = false, slow: Bool = false, wrote: Int64? = nil) {
        self.record = record; self.n = n; self.written = written; self.slow = slow; self.wrote = wrote
    }
}
/// 一个文件读到哪里（sync_files 的一行，条文 6.5）
public struct SyncFilePosition: Equatable, Sendable {
    public var ino: UInt64, size: Int64, mtime: Double, pos: Int64
    /// 这个文件里读不进来的行数：坏行与无法识别的、需要更新程序才能读的。同步页显示的是全部文件的合计，所以跟着文件存
    public var bad: Int, newer: Int
    public init(ino: UInt64 = 0, size: Int64 = 0, mtime: Double = 0, pos: Int64 = 0, bad: Int = 0, newer: Int = 0) {
        self.ino = ino; self.size = size; self.mtime = mtime; self.pos = pos; self.bad = bad; self.newer = newer
    }
}
/// 写文件要记住的三个数，名称与 sync_ctl 的键相同
public enum SyncCounter: String, Sendable {
    case nextN = "next_n"           // 下一个写出序号
    case snapAt = "snap_at"         // 上次写快照的时间
    case snapBytes = "snap_bytes"   // 上次写快照之后写出的字节数
    case restored                   // 发现库被还原过，调用的一方还没把后续处理做完时为 1
}
/// 文字为什么进了 sync_lost
public enum SyncLostReason: String, Sendable {
    case newer                  // 被较新的版本取代
    case listGone = "listgone"  // 所属清单已删除
    case deleted                // 所在的笔记或批注已删除，删的人可能没看见这段文字
}
/// 收下一批之后要重算的东西
public struct SyncChanges: Equatable, Sendable {
    /// 合并结果有变化的登记项
    public var keys: [SyncKey] = []
    /// 受影响的文献，已归一、不重复。别名有变化时，新旧两组里的文献都在内
    public var docs: [String] = []
    /// 受影响的清单编号，不重复
    public var lists: [String] = []
    public init(keys: [SyncKey] = [], docs: [String] = [], lists: [String] = []) { self.keys = keys; self.docs = docs; self.lists = lists }

    /// 分批收下时把各批的合在一起
    public mutating func add(_ o: SyncChanges) {
        keys += o.keys
        docs = Set((docs + o.docs).map(ByteKey.init)).sorted().map(\.s)
        lists = Set((lists + o.lists).map(ByteKey.init)).sorted().map(\.s)
    }
}

/// 同步状态的存储。两端各自实现（电脑是 sync_* 各表，手机是自己的 SQLite），共用包只经过这几个读写。
/// 测试目录里的 SQLiteStore 是照条文 7.1 的表写的一份，可以对照。
///
/// 全部会抛错：读不出来不能当成没有，否则会把「读失败」算成「被删除」。
/// 回数组的除注明的以外不保证次序，合并与投影不依赖它。
public protocol SyncStore: AnyObject {
    /// 在一个交易里执行；抛错就全部退回。可以嵌套
    func transaction<T>(_ body: () throws -> T) throws -> T

    func item(_ key: SyncKey) throws -> SyncItem?
    func put(_ item: SyncItem) throws
    /// owner 或 owner2 是它的全部登记项
    func items(owner: String) throws -> [SyncItem]
    /// 同上，只要其中一类。一份清单名下有几千条成员时，别的类不必读出来
    func items(owner: String, c: String) throws -> [SyncItem]
    /// 同一类同一键的全部字段
    func items(c: String, k: String) throws -> [SyncItem]
    /// 全库里某一类的某个字段；`f` 为 nil 是这一类的全部
    func items(c: String, f: String?) throws -> [SyncItem]
    /// 合并结果已收下、还没有落库的。标了 held 的不在内（条文 4.6）
    func pending() throws -> [SyncItem]

    func own(_ key: SyncKey) throws -> SyncOwn?
    func putOwn(_ own: SyncOwn) throws
    /// 还没写进文件的（out=0）
    func unwritten() throws -> [SyncOwn]
    /// 按（类、键、字段）的字节升序，取 `after` 之后的至多 `limit` 条；`after` 为 nil 从头取。写快照时分段读，不长时间占着锁
    func own(after: SyncKey?, limit: Int) throws -> [SyncOwn]

    /// 本机的值写不出去的登记项。这样的登记项可能从没写出过，在 sync_items 里没有行，所以要另存，不能只当成那张表的一栏
    func held(_ key: SyncKey) throws -> Bool
    func setHeld(_ key: SyncKey, _ on: Bool) throws
    /// 全部，同步页据此列出
    func allHeld() throws -> [SyncKey]

    /// 落败的长文字。同一条（键与 t、d 都相同）重复存无影响
    func addLost(_ record: SyncRecord, _ why: SyncLostReason) throws

    func filePosition(device: String, name: String) throws -> SyncFilePosition?
    func setFilePosition(device: String, name: String, _ p: SyncFilePosition?) throws

    /// 没有记过的回 0
    func counter(_ c: SyncCounter) throws -> Int64
    func setCounter(_ c: SyncCounter, _ v: Int64) throws
}

/// 一条记录从哪里来，决定并入之后算不算已落下
enum SyncOrigin {
    case received       // 别台写的，或从自己的文件读回来的：都还没落下
    case written        // 本机刚写的，业务表已经是这个值
    case later          // 本机刚写的，业务文件随后才写（条文 8.2）
    case adopted        // 首次开启时把业务表现有的值编成的
}

extension SyncStore {
    /// 合并结果
    public func get(_ key: SyncKey) throws -> SyncRecord? { try item(key)?.record }
    /// 已落下的那一条
    public func landed(_ key: SyncKey) throws -> SyncRecord? { try item(key)?.landed }
    /// 业务表或业务文件写好之后调用，传写进去的那一条。写的途中合并结果又变了的，只记下看得见的是哪一条，仍算没落下
    public func land(_ r: SyncRecord) throws {
        guard var i = try item(r.key), !i.applied else { return }
        if i.record == r { i.applied = true; i.previous = nil } else { i.previous = i.previous.map { SyncMerge.join($0, r) } ?? r }
        try put(i)
    }

    /// 这几个 uid 或清单名下还没落库的。重算完一篇或一份清单之后逐条 `land`，不必每次扫全库
    public func pending(owners: [String]) throws -> [SyncItem] {
        try owners.flatMap { try items(owner: $0) }.filter { try !$0.applied && !held($0.record.key) }
    }

    /// 收下别台设备的一批记录。先按先后排好再逐条归并：几台设备接力改同一段文字时，照写下的次序归并才看得出后一条是看过前一条的，
    /// 少误存（条文 5.8）。在一个交易里调用，接着按回来的 `docs`、`lists` 重算并写业务表，再逐条 `land`。
    @discardableResult
    public func receive(_ batch: [SyncRecord]) throws -> SyncChanges {
        let before = try SyncView(self).alias         // 并入之后就查不到原来归在哪一组了
        var out = SyncChanges(), moved: [String] = []
        for r in batch.sorted(by: { $0.stamp != $1.stamp ? $0.stamp < $1.stamp : $0.key < $1.key }) {
            let was = r.key.isPieceMade ? try item(r.key)?.owner : nil
            guard try merge(r, .received) else { continue }
            out.keys.append(r.key)
            if let was { moved.append(was) }
        }
        if out.keys.isEmpty { return out }
        try keepVanishedText(out.keys)
        try affected(&out, moved, before)
        return out
    }

    /// 并入一条，回合并结果有没有变
    @discardableResult
    func merge(_ r: SyncRecord, _ from: SyncOrigin) throws -> Bool {
        let old = try item(r.key)
        var now = SyncItem(record: r, applied: from == .written || from == .adopted, previous: from == .later ? r : nil, owner: "", owner2: nil)
        if let old {
            // 手上的这一条还没落到界面上，写的人没看过它
            let unseen = from != .received && old.landed?.stamp != old.record.stamp
            if let l = SyncMerge.loser(old.record, r, unseen: unseen) { try addLost(l, .newer) }
            now.record = SyncMerge.join(old.record, r)
            if from == .received {
                if now.record == old.record { return false }
                now.previous = old.landed
            } else {
                let seen = old.landed.map { SyncMerge.join($0, r) } ?? r
                switch from {
                case .written: now.applied = seen == now.record
                // 同一个 uid 在本机有几行时，各行的值可能不同：不止一个值的要落一次，几行才一致
                case .adopted: now.applied = old.applied && old.record == r
                default: now.applied = false
                }
                now.previous = now.applied ? nil : seen
            }
        }
        (now.owner, now.owner2) = try owner(of: now.record)
        try put(now)
        // 笔记的所属文献写在 made 里。文字或删除先到时还不知道归谁，made 到了再补上
        if r.key.isPieceMade {
            for var i in try items(c: r.key.c, k: r.key.k) where !SyncBytes.same(i.owner, now.owner) { i.owner = now.owner; try put(i) }
        }
        return old.map { $0.record != now.record } ?? true
    }

    private func owner(of r: SyncRecord) throws -> (String, String?) {
        switch r.key.c {
        case "member": return (r.key.tail, r.key.listID)
        case "log", "col": return (r.key.listID, nil)
        case "note", "ask", "pdfnote":
            let made = r.key.f == "made" ? r : try get(SyncKey(r.key.c, r.key.k, "made"))
            return (made?.val["doc"]?.string ?? r.key.k, nil)
        default: return (r.key.k, nil)
        }
    }

    // ---------- 不见了的文字（条文 5.7、5.8）----------
    /// 一份清单、一条笔记或批注的文字在哪个登记项里。没有可改的文字的类回 nil
    private func text(of c: String, _ k: String) throws -> SyncItem? {
        guard let f = ["list": "note", "note": "text", "pdfnote": "note"][c] else { return nil }
        return try item(SyncKey(c, k, f))
    }
    private func keep(_ r: SyncRecord, _ why: SyncLostReason) throws {
        if r.val["text"]?.string?.isEmpty == false { try addLost(r, why) }
    }
    /// 收下的记录使清单、笔记或批注不见了，或者不见之后它的文字才到。从记录看不出删的人有没有看过这段文字，宁可多存；
    /// 删的人自己先写下的，他看过，不用存
    private func keepVanishedText(_ changed: [SyncKey]) throws {
        var lists: Set<ByteKey> = [], pieces: Set<SyncKey> = []
        for k in changed {
            if k.c == "list" && (k.f == "is" || k.f == "note") || k.c == "member" && k.f == "in" { lists.insert(ByteKey(k.listID)) }
            if (k.c == "note" || k.c == "pdfnote") && ["is", "text", "note"].contains(k.f) { pieces.insert(SyncKey(k.c, k.k, "is")) }
        }
        let view = try SyncView(self)
        for l in lists where try !get(SyncKey("list", l.s, "is")).isOn {
            let gone = try get(SyncKey("list", l.s, "is"))!
            guard let note = try text(of: "list", l.s)?.record, !(SyncBytes.same(note.d, gone.d) && note.stamp < gone.stamp) else { continue }
            if try !SyncListState(l.s, in: view).exists { try keep(note, .listGone) }
        }
        for k in pieces {
            // 晚于删除的文字会使它恢复，没有不见
            guard let gone = try get(k), !Optional(gone).isOn, let t = try text(of: k.c, k.k)?.record, t.stamp < gone.stamp, !SyncBytes.same(t.d, gone.d) else { continue }
            try keep(t, .deleted)
        }
    }
    /// 本机刚删掉一份清单、一条笔记或批注：它的文字若已收下而还没落下，删的人没看见。看得见的不存
    func keepUnseenText(deletedBy r: SyncRecord) throws {
        guard r.key.f == "is", r.val["on"] == .int(0), let t = try text(of: r.key.c, r.key.k), t.landed?.stamp != t.record.stamp else { return }
        try keep(t.record, r.key.c == "list" ? .listGone : .deleted)
    }

    // ---------- 哪些要重算（条文 7.6、3.3）----------
    private func affected(_ out: inout SyncChanges, _ moved: [String], _ before: SyncAlias) throws {
        let now = try SyncView(self).alias
        var docs = Set(moved.map(ByteKey.init)), lists: Set<ByteKey> = []
        // 一篇的删除、归档界限或归属变了，它在各份清单里算不算数跟着变
        func listsOf(_ uid: String) throws { for i in try items(owner: uid, c: "member") { lists.insert(ByteKey(i.record.key.listID)) } }
        for k in out.keys {
            switch k.c {
            case "alias":
                for u in Set((before.group(of: k.k) + now.group(of: k.k)).map(ByteKey.init)) { docs.insert(u); try listsOf(u.s) }
            case "doc":
                docs.insert(ByteKey(k.k))
                if k.f == "is" || k.f == "arch" { for u in now.group(of: k.k) { try listsOf(u) } }
            case "read", "pos", "heard", "flag", "rating": docs.insert(ByteKey(k.k))
            case "note", "ask", "pdfnote": if let d = try get(SyncKey(k.c, k.k, "made"))?.val["doc"]?.string { docs.insert(ByteKey(d)) }
            case "member": docs.insert(ByteKey(k.tail)); lists.insert(ByteKey(k.listID))
            case "list":
                lists.insert(ByteKey(k.k))
                if k.f == "is" { for i in try items(owner: k.k, c: "member") { docs.insert(ByteKey(i.record.key.tail)) } }
            case "log", "col": lists.insert(ByteKey(k.listID))
            default: break
            }
        }
        out.docs = Set(docs.map { ByteKey(now.canon($0.s)) }).sorted().map(\.s)
        out.lists = lists.sorted().map(\.s)
    }
}
private extension SyncKey {
    var isPieceMade: Bool { f == "made" && ["note", "ask", "pdfnote"].contains(c) }
}
