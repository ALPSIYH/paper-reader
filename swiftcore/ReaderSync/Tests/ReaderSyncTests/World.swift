import XCTest
@testable import ReaderSync

// 随机操作。每一步照用户在这台设备上看得见的样子（已落下的投影）选一个做得了的动作，经 SyncRecorder 写记录，
// 并给出「这一步生效」的判据：收齐后在任何一台上都应成立（条文 9.1 的 A2）。
struct World {
    typealias Effect = (what: String, holds: (SyncView) throws -> Bool)

    static let h = String(repeating: "ab", count: 16)
    /// 同一篇在不同设备上可能登记成不同的 uid
    static let papers = [["paper:a"], ["paper:b", "pdf:" + h], ["text:" + h, "pdf:c" + h.dropFirst()], ["text:d" + h.dropFirst(), "paper:d", "paper:d2"], ["coll:pl_0000000001"]]
    static let uids = papers.flatMap { $0 }
    static let lists = ["pl_0000000001", "pl_0000000002", "pl_0000000003"]

    let devices: [Device]
    var mine: [[String]]        // 每台设备上各篇登记的 uid
    var now = ten
    var made = 0                // 造编号用

    init(_ devices: [Device], _ g: inout SeededRandom) {
        self.devices = devices
        mine = devices.map { _ in World.papers.map { g.pick($0) } }
        // 开始时各台已有大部分文献
        for (i, d) in devices.enumerated() { for u in mine[i] where g.chance(70) { add(u, d, at: d.clock(ten - day)) } }
    }
    // 本机新加一篇：写恢复（移除过的）与 doc.info（还没有的），再把挂着等这一篇的补落
    private func add(_ uid: String, _ d: Device, at: Int64) {
        let info = SyncKey("doc", uid, "info")
        try! d.w.restore(uid, at: at)
        if d.store.item(info) == nil { try! d.w.write(info, ["title": "题名", "kind": "pdf", "created": .int(at)], at: at) }
        for i in d.store.items(owner: uid) { try! d.store.land(i.record) }
    }
    static func devices(_ n: Int, _ g: inout SeededRandom) -> [Device] {
        let ids = ["mac000000000001", "ios000000000002", "mac000000000003", "ios000000000004"]
        return (0..<n).map { Device(ids[$0], skew: g.pick([0, 0, -90_000, 180_000, 11 * day])) }
    }
    private mutating func id(_ prefix: String) -> String { made += 1; return prefix + String(format: "%06d", made) }

    /// 这台设备做一步。碰上做不了的动作就换一个
    mutating func step(_ i: Int, _ g: inout SeededRandom) throws -> Effect {
        now += g.pick([0, 1, 700, 20_000, 5 * minute, 3 * hour])
        while true { if let e = try attempt(i, &g) { return e } }
    }

    private mutating func attempt(_ i: Int, _ g: inout SeededRandom) throws -> Effect? {
        let dev = devices[i], w = dev.w, at = dev.clock(now), v = try dev.view(landed: true)
        let paper = g.upTo(World.papers.count), uid = mine[i][paper]
        let doc = try SyncMerge.docState(uid, in: v)
        let list = g.pick(World.lists), here = try SyncMerge.listState(list, in: v)
        func state(_ f: @escaping (SyncDocState) throws -> Bool) -> (SyncView) throws -> Bool { { try f(SyncMerge.docState(uid, in: $0)) } }
        func on(_ f: @escaping (SyncListState) throws -> Bool) -> (SyncView) throws -> Bool { { try f(SyncMerge.listState(list, in: $0)) } }
        let op = g.upTo(50)
        // 动了别的东西之后，这一篇在不在、归没归档，应与动之前看到的一样
        let wasThere = doc.present, wasArchived = try doc.archived()
        func same(_ v: SyncView) throws -> Bool { let d = try SyncMerge.docState(uid, in: v); return try d.present == wasThere && d.archived() == wasArchived }

        // 清单与设置的动作，不看这一篇在不在
        switch op {
        case 0:
            if here.exists { return nil }
            try w.write(SyncKey("list", list, "made"), ["created": .int(at)], at: at)
            try w.write(SyncKey("list", list, "name"), ["name": "新清单"], at: at)
            if !here.exists, try dev.store.landed(SyncKey("list", list, "is")) != nil { try w.write(SyncKey("list", list, "is"), ["on": 1], at: at) }
            return ("建清单", on { $0.exists })
        case 1:
            guard here.exists else { return nil }
            let name = "名称\(g.upTo(1000))"
            try w.write(SyncKey("list", list, "name"), ["name": .str(name), "group": "", "title": .str(name), "en": ""], at: at)
            return ("改名", on { $0.field("name")?["name"] == .str(name) })
        case 2:
            guard here.exists, g.chance(40) else { return nil }
            try w.write(SyncKey("list", list, "is"), ["on": 0], at: at)
            return ("删清单", { try !SyncMerge.listState(list, in: $0).exists && same($0) })
        case 3, 4, 5, 40, 41, 42, 43:
            guard here.exists else { return nil }
            try w.addMember(list, uid, added: at, at: at)
            return ("加入清单", { try SyncMerge.memberState(list, uid, in: $0) != nil && !SyncMerge.docState(uid, in: $0).archived() && SyncMerge.docState(uid, in: $0).present })
        case 6, 46:
            guard try SyncMerge.memberState(list, uid, in: v) != nil else { return nil }
            try w.removeMember(list, uid, at: at)
            return ("移出清单", { try SyncMerge.memberState(list, uid, in: $0) == nil && SyncMerge.listState(list, in: $0).exists && same($0) })
        case 7, 8, 44, 45:
            let before = try here.members().map(\.uid)
            guard before.count > 1 else { return nil }
            // 界面给的是本机登记的 uid；本机没有登记的（另一端才有的）用归一后的
            let after = before.shuffled(using: &g)
            let own = after.map { c in mine[i].first { SyncBytes.same(v.alias.canon($0), c) } ?? c }
            try w.reorder(list, own, at: at)
            return ("调次序", on { try $0.members().map(\.uid) == after })
        case 9:
            guard here.exists else { return nil }
            let text = "说明\(g.upTo(1000))"
            let base = try dev.store.landed(SyncKey("list", list, "note"))?.stamp
            try w.write(SyncKey("list", list, "note"), ["text": .str(text), "at": .int(at)], base: base, at: at)
            return ("改说明", on { $0.field("note")?["text"] == .str(text) })
        case 10:
            guard here.exists else { return nil }
            let k = list + "/" + id("lg_")
            try w.write(SyncKey("log", k, "made"), ["date": "2026-12-15", "text": "投稿"], at: at)
            return ("加研究记录", on { try $0.logs().contains { k == list + "/" + $0.id } })
        case 11:
            guard let l = try here.logs().randomElement(using: &g) else { return nil }
            try w.write(SyncKey("log", list + "/" + l.id, "is"), ["on": 0], at: at)
            return ("删研究记录", on { try !$0.logs().contains { $0.id == l.id } })
        case 12:
            guard here.exists else { return nil }
            let name = g.pick(["样本", "方法"]), q = "问题\(g.upTo(3))"
            if try here.columns().contains(where: { $0.id == SyncID.column(name) }) { return nil }
            try w.addColumn(list, name: name, question: q, created: at, at: at)
            return ("建列", on { try $0.columns().contains { $0.id == SyncID.column(name) && $0.made["question"] == .str(q) } })
        case 13, 47:
            guard let c = try here.columns().randomElement(using: &g) else { return nil }
            if g.chance(40) {
                try w.write(SyncKey("col", list + "/" + c.id, "is"), ["on": 0], at: at)
                return ("删列", on { try !$0.columns().contains { $0.id == c.id } })
            }
            let j = "{\"v\":\(g.upTo(1000)).5}"
            try w.write(SyncKey("col", list + "/" + c.id, "cell." + uid), ["qh": .str(SyncID.question(c.made["question"]!.string!)), "j": .str(j)], at: at)
            return ("填格子", { view in
                let canon = view.alias.canon(uid)
                return try SyncMerge.listState(list, in: view).columns().contains { $0.id == c.id && $0.cells.contains { $0.uid == canon && $0.val["j"] == .str(j) } }
            })
        case 14:
            let k = SyncKey("pref", g.pick(["rate", "rules.figMode"]), "v"), val: SyncObject = g.chance(20) ? .cleared : ["v": .int(Int64(g.upTo(200)))]
            try w.write(k, val, at: at)
            return ("改偏好", { try SyncMerge.value(k, in: $0) == (val.isCleared ? nil : val) })
        case 15:
            let k = SyncUsage.key(device: dev.id, day: "2026-12-15", kind: "ds_in"), n = (dev.store.own(k)?.record.val["n"]?.int ?? 0) + Int64(1 + g.upTo(50))
            try w.write(k, ["n": .int(n)], at: at)
            return ("用量", { try SyncMerge.value(k, in: $0)?["n"] == .int(n) })
        case 16:
            guard g.chance(50) else { return nil }
            let to = g.chance(70) ? g.pick(World.papers[paper]) : g.pick(World.uids)       // 有时指错，也会成环
            try w.write(SyncKey("alias", uid, "to"), ["to": .str(to)], at: at)
            if g.chance(50) { mine[i][paper] = to }
            return ("别名 \(uid) 到 \(to)", { $0.alias.canon(uid) == $0.alias.canon(to) })
        default: break
        }

        // 不在这台设备上的，只能加进来
        if !doc.present {
            guard g.chance(40) else { return nil }
            // 移除之前的归档不带回来。没落下的里面有使它恢复的，随后一并落下，那里面可能有归档，不核
            let gone = try !SyncMerge.docState(uid, in: dev.view()).present
            add(uid, dev, at: at)
            return ("加入文献", state { try $0.present && !(gone && $0.archived()) })
        }
        let read = doc.read
        switch op {
        case 17, 18:
            let color = g.pick(["red", "blue", nil])
            try w.write(SyncKey("flag", uid, "v"), color.map { ["color": .str($0)] } ?? .cleared, at: at)
            return ("旗标", state { $0.flag == color })
        case 19:
            let n = Int64(g.upTo(5))
            try w.write(SyncKey("rating", uid, "v"), ["level": .int(n)], at: at)
            return ("等级", state { $0.rating == n })
        case 20:
            guard try w.read(uid, state: "done", progress: 100, at: at) != nil else { return nil }
            return ("标为读完", state { $0.read.shown == "done" && $0.read.p == 100 })
        case 21:
            guard try w.read(uid, state: "unread", progress: 0, resetAt: at, at: at) != nil else { return nil }
            return ("标为未读", state { d in
                d.read.shown == "unread" && d.read.p == 0 && d.spot(.last) == nil && d.spot(.text) == nil && d.spot(.pdf) == nil
            })
        case 22:
            guard read.shown == "done" else { return nil }
            try w.read(uid, state: "reading", progress: read.p, at: at)
            return ("改回在读", state { $0.read.shown == "reading" })
        case 23, 24, 25:
            let b = Int64(g.upTo(100)), p = max(read.p, b)
            let s = p >= 95 && read.p < 95 ? "done" : read.shown == "unread" && p > 0 ? "reading" : read.shown
            try w.read(uid, state: s, progress: p, at: at)
            let val: SyncObject = ["b": .int(b), "total": 100, "draft": "d1", "q": "开头"]
            try w.write(SyncKey("pos", uid, "text"), val, at: at)
            try w.write(SyncKey("pos", uid, "last"), ["view": "text"], at: at)
            return ("卷动到 \(b)", state { $0.read.shown == s && $0.read.p == p && $0.spot(.text)?.val == val && $0.spot(.last) != nil })
        case 26:
            let val: SyncObject = ["b": .int(Int64(g.upTo(100))), "q": "开头", "draft": "d1"]
            try w.write(SyncKey("pos", uid, "speech"), val, at: at)
            let a = Int64(g.upTo(50)), draft = g.pick(["d1", "d2"])
            try w.write(SyncKey("heard", uid, "r." + draft), ["ranges": [[.int(a), .int(a + 3)]]], at: at)
            return ("朗读", state { d in
                d.spot(.speech)?.val == val && d.read.shown != "unread" && d.heard.contains { $0.draft == draft && $0.ranges.contains { $0[0] <= a && $0[1] >= a + 3 } }
            })
        case 27, 28:
            let n = id("n_")
            try w.write(SyncKey("note", n, "made"), noteMade(uid, "原文", at), at: at)
            return ("加笔记", state { $0.notes.contains { $0.id == n } })
        case 29, 30:
            guard let n = doc.notes.randomElement(using: &g) else { return nil }
            let key = SyncKey("note", n.id, "text"), text = "改过\(g.upTo(1000))"
            try w.write(key, ["text": .str(text)], base: try dev.store.landed(key)?.stamp, at: at)
            return ("改笔记", { view in try SyncMerge.docState(n.made!.val["doc"]!.string!, in: view).notes.contains { $0.id == n.id && $0.shownText == text } })
        case 31:
            guard let n = (doc.notes + doc.turns).randomElement(using: &g) else { return nil }
            try w.delete(n.c, n.id, at: at)
            return ("删笔记或对话", { view in try !(SyncMerge.docState(uid, in: view).notes + SyncMerge.docState(uid, in: view).turns).contains { $0.id == n.id } && same(view) })
        case 32:
            let n = id("t_")
            try w.write(SyncKey("ask", n, "made"), ["doc": .str(uid), "created": .int(at), "q": ["id": .str(n), "text": "问"], "a": ["id": "t_x", "text": "答", "stopped": 0]], at: at)
            return ("提问", state { $0.turns.contains { $0.id == n } })
        case 33, 34:
            let n = id("p_"), x = Int64(g.upTo(2)) * 500_000 + Int64(g.upTo(3)) * 600, text = g.pick(["", "甲", "乙"])
            try w.write(SyncKey("pdfnote", n, "made"), pdfMade(uid, 1, [x, 1000, 2000, 3000], at), at: at)
            if !text.isEmpty { try w.write(SyncKey("pdfnote", n, "note"), ["text": .str(text)], at: at) }
            return ("加批注", state { $0.pdfSpots.contains { s in (s.shown + s.hidden).contains { $0.id == n } && (text.isEmpty || s.shown.contains { $0.shownText == text }) } })
        case 35:
            let all = doc.pdfSpots.flatMap(\.shown)
            guard let n = all.randomElement(using: &g) else { return nil }
            try w.delete("pdfnote", n.id, at: at)
            let left = all.map(\.id).filter { $0 != n.id }
            return ("删批注", { view in try SyncMerge.docState(uid, in: view).pdfSpots.flatMap(\.shown).map(\.id).sorted() == left.sorted() && same(view) })
        case 48, 49:
            let all = doc.pdfSpots.flatMap(\.shown)
            guard let n = all.randomElement(using: &g) else { return nil }
            let text = g.pick(["", "甲", "丙"]), key = SyncKey("pdfnote", n.id, "note"), old = n.shownText
            try w.write(key, ["text": .str(text)], base: try dev.store.landed(key)?.stamp, at: at)
            // 旧的文字没有了；除非同一篇别处还有一条同样的，或写的就是它
            let others = all.contains { $0.id != n.id && $0.shownText == old }
            return ("改批注文字", { view in
                let now = try SyncMerge.docState(uid, in: view).pdfSpots
                let here = now.first { s in (s.shown + s.hidden).contains { $0.id == n.id } }
                return here != nil && (text.isEmpty || here!.shown.contains { $0.shownText == text }) && (old.isEmpty || old == text || others || !now.flatMap(\.shown).contains { $0.shownText == old })
            })
        case 36:
            guard g.chance(50) else { return nil }
            let wasIn = Set(doc.group.map(SyncID.kind)).isDisjoint(with: [.paper, .coll]) ? [] : try doc.lists()
            try w.remove(uid, at: at)
            return ("整篇移除", { view in
                let d = try SyncMerge.docState(uid, in: view), kinds = d.group.map(SyncID.kind)
                guard d.notes.isEmpty, d.turns.isEmpty else { return false }
                guard try wasIn.allSatisfy({ try SyncMerge.listState($0, in: view).exists }) else { return false }
                return kinds.contains(.paper) || kinds.contains(.coll) ? try d.lists().isEmpty && d.spot(.speech) == nil : !d.present && d.pdfSpots.isEmpty
            })
        case 37, 38:
            if try doc.archived() { try w.archive(uid, false, at: at); return ("取消归档", state { try !$0.archived() }) }
            guard g.chance(40) else { return nil }
            try w.archive(uid, true, at: at)
            return ("归档", state { try $0.archived() && $0.lists().isEmpty })
        default:
            let val: SyncObject = ["voice": .str(g.pick(["stella", "luna"]))]
            try w.write(SyncKey("doc", uid, "voice.deepseek"), val, at: at)
            return ("换声音", state { $0.field("voice.deepseek") == val })
        }
    }
}
