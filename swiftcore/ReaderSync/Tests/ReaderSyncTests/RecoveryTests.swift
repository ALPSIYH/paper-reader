import XCTest
@testable import ReaderSync

/// 隐式的取消归档与恢复（条文 5.7）：看得见的东西不会因为别的改动悄悄消失
final class RecoveryTests: XCTestCase {
    let mac = Device("mac00000000000a"), ios = Device("ios00000000000b")
    let pdf = "pdf:" + String(repeating: "1", count: 32), L = "pl_aaaaaaaaaa"

    private func makeList(_ d: Device, _ uids: [String], at: Int64) throws {
        try d.w.write(SyncKey("list", L, "made"), ["created": .int(at)], at: at)
        try d.w.write(SyncKey("list", L, "name"), ["name": "原名"], at: at)
        for u in uids { try d.w.addMember(L, u, added: at, at: at) }
    }
    private func deleteList(_ d: Device, at: Int64) throws { try d.w.write(SyncKey("list", L, "is"), ["on": 0], at: at) }
    private func addNote(_ d: Device, _ id: String, at: Int64) throws { try d.w.write(SyncKey("note", id, "made"), noteMade(pdf, "原文", at), at: at) }

    // ---------- 归档 ----------
    func test归档后加入清单_移出或删掉清单都不回到归档() throws {
        for how in ["移出", "删清单"] {
            let d = Device("mac000000000021")
            try makeList(d, [], at: ten - hour)
            try d.w.archive(pdf, true, at: ten)
            try d.w.addMember(L, pdf, added: ten + minute, at: ten + minute)
            XCTAssertFalse(try d.doc(pdf).archived())
            if how == "移出" { try d.w.removeMember(L, pdf, at: ten + 2 * minute) } else { try deleteList(d, at: ten + 2 * minute) }
            XCTAssertFalse(try d.doc(pdf).archived(), how)
            XCTAssertEqual(try d.doc(pdf).lists(), [])
        }
    }
    func test一台归档_另一台没看见而加入_之后移出或删清单也不回到归档() throws {
        for how in ["移出", "删清单"] {
            let a = Device("mac000000000021"), b = Device("ios000000000022")
            try makeList(a, [], at: ten - hour)
            try exchange(a, b)
            try a.w.archive(pdf, true, at: ten)
            try b.w.addMember(L, pdf, added: ten + minute, at: ten + minute)
            try exchange(a, b)
            XCTAssertFalse(try a.doc(pdf).archived())
            if how == "移出" { try a.w.removeMember(L, pdf, at: ten + 2 * minute) } else { try deleteList(a, at: ten + 2 * minute) }
            try exchange(a, b)
            for d in [a, b] { XCTAssertFalse(try d.doc(pdf).archived(), how) }
        }
    }

    /// 加入的人看得见归档，当场就写下取消归档：第三台只收到加入、没收到归档就移出，它无从补写
    func test看得见归档而加入_没收到归档的第三台移出后也不回到归档() throws {
        let third = Device("mac00000000000c")
        try makeList(mac, [], at: ten - hour)
        try exchange(mac, ios, third)
        try mac.w.archive(pdf, true, at: ten)
        try ios.pull(mac)
        try ios.w.addMember(L, pdf, added: ten + minute, at: ten + minute)
        try third.pull(ios)
        XCTAssertNotNil(try SyncMerge.memberState(L, pdf, in: third.view()))
        try third.w.removeMember(L, pdf, at: ten + 2 * minute)
        try exchange(mac, ios, third)
        for d in [mac, ios, third] { XCTAssertEqual(try d.doc(pdf).lists(), []); XCTAssertFalse(try d.doc(pdf).archived(), d.id) }
    }

    // ---------- 清单 ----------
    func test因加入而恢复的清单_移出那一篇后还在_说明也在() throws {
        for how in ["移出", "整篇移除"] {        // 书库文献的整篇移除也会把它移出清单
            let a = Device("mac000000000021"), b = Device("ios000000000022"), p = "paper:p"
            try makeList(a, ["paper:old"], at: ten - hour)
            try exchange(a, b)
            try deleteList(a, at: ten)
            try b.w.addMember(L, p, added: ten + minute, at: ten + minute)
            try exchange(a, b)
            for d in [a, b] { XCTAssertEqual(try d.order(L), [p]) }
            try b.w.write(SyncKey("list", L, "note"), ["text": "恢复后写的说明"], at: ten + 2 * minute)
            if how == "移出" { try b.w.removeMember(L, p, at: ten + 3 * minute) } else { try b.w.remove(p, at: ten + 3 * minute) }
            try exchange(a, b)
            for d in [a, b] {
                XCTAssertTrue(try d.list(L).exists, how)
                XCTAssertEqual(try d.list(L).field("note")?["text"], "恢复后写的说明")
                XCTAssertEqual(try d.order(L), [], "删除之前的成员不回来")
            }
        }
    }
    /// 靠研究记录或自定列恢复的清单，删掉那一条之后也还在
    func test因研究记录或自定列而恢复的清单_删掉那一条后还在() throws {
        for how in ["研究记录", "自定列"] {
            let a = Device("mac000000000021"), b = Device("ios000000000022")
            try makeList(a, ["paper:old"], at: ten - hour)
            try exchange(a, b)
            try deleteList(a, at: ten)
            let log = how == "研究记录", id = L + "/" + (log ? "lg_1" : SyncID.column("样本"))
            if log { try b.w.write(SyncKey("log", id, "made"), ["date": "2026-12-15", "text": "投稿"], at: ten + minute) }
            else { try b.w.addColumn(L, name: "样本", question: "多少", created: ten + minute, at: ten + minute) }
            try exchange(a, b)
            for d in [a, b] { XCTAssertTrue(try d.list(L).exists, how) }
            try b.w.write(SyncKey(log ? "log" : "col", id, "is"), ["on": 0], at: ten + 2 * minute)
            try exchange(a, b)
            for d in [a, b] { XCTAssertTrue(try d.list(L).exists, how); XCTAssertEqual(try d.list(L).logs().count + d.list(L).columns().count, 0) }
        }
    }
    func test恢复后再删掉清单_照样删得掉() throws {
        try makeList(mac, ["paper:old"], at: ten - hour)
        try exchange(mac, ios)
        try deleteList(mac, at: ten)
        try ios.w.addMember(L, "paper:p", added: ten + minute, at: ten + minute)
        try exchange(mac, ios)
        try ios.w.write(SyncKey("list", L, "name"), ["name": "改名"], at: ten + 2 * minute)
        try exchange(mac, ios)
        try deleteList(mac, at: ten + 3 * minute)
        try exchange(mac, ios)
        for d in [mac, ios] { XCTAssertFalse(try d.list(L).exists) }
    }
    /// 落实恢复用的是使它恢复的那条内容的时间，不是现在：否则没看见第二次删除的人改一下名，就把删掉的清单又带回来，
    /// 而条文 5.7 说改名不使清单恢复
    func test落实恢复不压过没看见的后一次删除() throws {
        let third = Device("mac00000000000c")
        try makeList(mac, ["paper:old"], at: ten - hour)
        try exchange(mac, ios, third)
        try deleteList(mac, at: ten)
        try ios.w.addMember(L, "paper:p", added: ten + minute, at: ten + minute)
        try exchange(mac, ios, third)
        try deleteList(third, at: ten + 5 * minute)
        try ios.w.write(SyncKey("list", L, "name"), ["name": "改名"], at: ten + 6 * minute)
        try exchange(mac, ios, third)
        for d in [mac, ios, third] { XCTAssertFalse(try d.list(L).exists) }
    }

    // ---------- 文献 ----------
    func test移除后因另一台的内容而恢复的文献_删掉那条内容后还在() throws {
        for how in ["笔记", "对话", "批注", "成员"] {
            let a = Device("mac000000000021"), b = Device("ios000000000022"), at = ten + minute
            try a.w.write(SyncKey("doc", pdf, "info"), ["title": "题名", "kind": "pdf", "created": 1], at: ten - hour)
            try makeList(a, [], at: ten - hour)
            try exchange(a, b)
            try a.w.remove(pdf, at: ten)
            switch how {
            case "笔记": try addNote(b, "n_1", at: at)
            case "对话": try b.w.write(SyncKey("ask", "t_1", "made"), ["doc": .str(pdf), "created": .int(at), "q": ["id": "t_1", "text": "问"]], at: at)
            case "批注": try b.w.write(SyncKey("pdfnote", "p_1", "made"), pdfMade(pdf, 1, [1, 2, 3, 4], at), at: at)
            default: try b.w.addMember(L, pdf, added: at, at: at)
            }
            try exchange(a, b)
            for d in [a, b] { XCTAssertTrue(try d.doc(pdf).present, how) }
            switch how {
            case "笔记": try b.w.delete("note", "n_1", at: at + minute)
            case "对话": try b.w.delete("ask", "t_1", at: at + minute)
            case "批注": try b.w.delete("pdfnote", "p_1", at: at + minute)
            default: try b.w.removeMember(L, pdf, at: at + minute)
            }
            try exchange(a, b)
            for d in [a, b] { XCTAssertTrue(try d.doc(pdf).present, how) }
            // 整篇移除仍然有效
            try a.w.remove(pdf, at: at + 2 * minute)
            try exchange(a, b)
            for d in [a, b] { XCTAssertFalse(try d.doc(pdf).present, how) }
        }
    }

    // ---------- 整篇移除要压过本机留着没落的 ----------
    func test别台的声音等字段留着没落_移除仍然生效() throws {
        for (f, val) in [("doc/voice.deepseek", ["voice": "stella"]), ("doc/lang", ["v": "en"]), ("doc/mode", ["v": "skip"]),
                         ("pos/speech", ["b": 3]), ("pos/text", ["b": 3])] as [(String, SyncObject)] {
            let a = Device("mac000000000021"), b = Device("ios000000000022", skew: 11 * day), (c, field) = SyncKey.cut(f, "/")
            try a.w.write(SyncKey("doc", pdf, "info"), ["title": "题名", "kind": "pdf", "created": 1], at: ten - hour)
            try b.w.write(SyncKey(c, pdf, field!), val, at: b.clock(ten))
            try a.take(b.records, land: false)
            try a.w.remove(pdf, at: ten + minute)
            XCTAssertFalse(try a.doc(pdf).present, f)
            try b.take(a.records)
            XCTAssertFalse(try b.doc(pdf).present, f)
        }
    }

    // ---------- 批注 ----------
    private func mark(_ d: Device, _ id: String, _ text: String, at: Int64) throws {
        try d.w.write(SyncKey("pdfnote", id, "made"), pdfMade(pdf, 2, [100_000, 200_000, 300_000, 10_000], at), at: at)
        if !text.isEmpty { try d.w.write(SyncKey("pdfnote", id, "note"), ["text": .str(text)], at: at) }
    }
    func test改掉或清空批注的文字_并进去的另一条不带着旧字冒出来() throws {
        for new in ["", "新写的"] {
            let a = Device("mac000000000021"), b = Device("ios000000000022")
            try mark(a, "p_a", "重点", at: ten); try mark(b, "p_b", "重点", at: ten + 1)
            try exchange(a, b)
            XCTAssertEqual(try a.doc(pdf).pdfSpots.map { $0.shown.map(\.id) }, [["p_a"]])
            let key = SyncKey("pdfnote", "p_a", "note")
            try a.w.write(key, ["text": .str(new)], base: a.store.item(key)?.landed?.stamp, at: ten + minute)
            try exchange(a, b)
            for d in [a, b] { XCTAssertEqual(try d.doc(pdf).pdfSpots.map { $0.shown.map(\.shownText) }, [[new]]) }
            for d in [a, b] { XCTAssertEqual(d.store.lost.count, 0) }
        }
    }
}
