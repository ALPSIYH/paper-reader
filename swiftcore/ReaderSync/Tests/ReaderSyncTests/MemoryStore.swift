import Foundation
@testable import ReaderSync

/// 放在内存里的存储，供测试用
final class SyncMemoryStore: SyncStore {
    private var table: [SyncKey: SyncItem] = [:]
    private var byOwner: [ByteKey: Set<SyncKey>] = [:]
    private var byEntry: [SyncKey: Set<SyncKey>] = [:]      // 键用 f 为空的 SyncKey
    private var byClass: [ByteKey: Set<SyncKey>] = [:]
    private var mine: [SyncKey: SyncOwn] = [:]
    private var heldKeys: Set<SyncKey> = []
    private var files: [SyncKey: SyncFilePosition] = [:]    // 借 SyncKey 装（设备，文件名）
    private var counters: [SyncCounter: Int64] = [:]
    private(set) var lost: [(record: SyncRecord, why: SyncLostReason)] = []
    init() {}
    /// 一份备份，用来扮成「数据库被还原」
    convenience init(copy o: SyncMemoryStore) { self.init(); become(o) }
    private func become(_ o: SyncMemoryStore) {
        table = o.table; byOwner = o.byOwner; byEntry = o.byEntry; byClass = o.byClass
        mine = o.mine; heldKeys = o.heldKeys; files = o.files; counters = o.counters; lost = o.lost
    }
    var onTransaction: () throws -> Void = {}       // 开交易之前插进来做一件事；抛错就扮成中途退出
    /// 出错时退回到进来之前。各表都是值类型，先记下一份不花什么
    func transaction<T>(_ body: () throws -> T) throws -> T {
        try onTransaction()
        let was = SyncMemoryStore(copy: self)
        do { return try body() } catch { become(was); throw error }
    }

    func item(_ key: SyncKey) -> SyncItem? { table[key] }
    func put(_ i: SyncItem) {
        let key = i.record.key
        if let old = table[key] { for o in [old.owner, old.owner2].compactMap({ $0 }) { byOwner[ByteKey(o)]?.remove(key) } }
        else { byEntry[SyncKey(key.c, key.k, ""), default: []].insert(key); byClass[ByteKey(key.c), default: []].insert(key) }
        for o in [i.owner, i.owner2].compactMap({ $0 }) { byOwner[ByteKey(o), default: []].insert(key) }
        table[key] = i
    }
    func items(owner: String) -> [SyncItem] { (byOwner[ByteKey(owner)] ?? []).map { table[$0]! } }
    func items(c: String, k: String) -> [SyncItem] { (byEntry[SyncKey(c, k, "")] ?? []).map { table[$0]! } }
    func items(owner: String, c: String) -> [SyncItem] { (byOwner[ByteKey(owner)] ?? []).filter { SyncBytes.same($0.c, c) }.map { table[$0]! } }
    func items(c: String, f: String?) -> [SyncItem] { (byClass[ByteKey(c)] ?? []).filter { k in f.map { SyncBytes.same($0, k.f) } ?? true }.map { table[$0]! } }
    func pending() -> [SyncItem] { table.values.filter { !$0.applied && !heldKeys.contains($0.record.key) } }
    var all: [SyncItem] { Array(table.values) }

    func own(_ key: SyncKey) -> SyncOwn? { mine[key] }
    func putOwn(_ o: SyncOwn) { mine[o.record.key] = o }
    func unwritten() -> [SyncOwn] { mine.values.filter { !$0.written } }
    var allOwn: [SyncOwn] { Array(mine.values) }
    func own(after: SyncKey?, limit: Int) -> [SyncOwn] {
        Array(mine.keys.filter { k in after.map { $0 < k } ?? true }.sorted().prefix(limit)).map { mine[$0]! }
    }

    func held(_ key: SyncKey) -> Bool { heldKeys.contains(key) }
    func setHeld(_ key: SyncKey, _ on: Bool) { if on { heldKeys.insert(key) } else { heldKeys.remove(key) } }
    func allHeld() -> [SyncKey] { Array(heldKeys) }

    func addLost(_ r: SyncRecord, _ why: SyncLostReason) {
        if !lost.contains(where: { $0.record.key == r.key && $0.record.stamp == r.stamp }) { lost.append((r, why)) }
    }
    func filePosition(device: String, name: String) -> SyncFilePosition? { files[SyncKey(device, name, "")] }
    func setFilePosition(device: String, name: String, _ p: SyncFilePosition?) { files[SyncKey(device, name, "")] = p }

    func counter(_ c: SyncCounter) -> Int64 { counters[c] ?? 0 }
    func setCounter(_ c: SyncCounter, _ v: Int64) { counters[c] = v }
}
