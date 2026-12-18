import XCTest
@testable import ReaderSync

/// 条文 9.1 的 A1 至 A3：随机操作后收齐，各台的归并结果与投影逐字节相同
final class ConvergenceTests: XCTestCase {
    private static let count = 3000

    // 打乱、各重复一次、分成大小不一的批送达。批里会自行排序，所以要有一条一批的，才测得到与次序无关
    private func deliver(_ all: [SyncRecord], to d: Device, _ g: inout SeededRandom) throws {
        let mixed = (all + all).shuffled(using: &g)
        var i = 0
        while i < mixed.count {
            let n = min(g.pick([1, 1, 1, 7, 40]), mixed.count - i)
            try d.take(Array(mixed[i..<i + n]), land: g.chance(70))
            i += n
        }
        try d.landAll()
    }
    private func same(_ all: [Device]) throws {
        let first = try dump(all[0].store)
        for d in all.dropFirst() {
            let t = try dump(d.store)
            try need(t == first, "\(all[0].id) 与 \(d.id) 不同：\(firstDifference(first, t))")
        }
    }
    // 收齐之后任一台再做几步，每一步在各台都生效
    private func oneMore(_ world: inout World, _ everyone: [Device], _ g: inout SeededRandom) throws {
        for _ in 0..<3 {
            let i = g.upTo(world.devices.count), before = world.devices[i].records.count
            let e = try world.step(i, &g)
            let new = Array(world.devices[i].records[before...])
            for d in everyone {
                try d.take(new)
                try need(try e.holds(d.view()), "\(world.devices[i].id) 的「\(e.what)」在 \(d.id) 上没有生效")
            }
            try same(everyone)
        }
    }
    private func late() -> Device { Device("ios00000000000f") }

    func testA1_两台各自离线操作后打乱重复收齐() {
        seeds("A1", Self.count) { _, g in
            let d = World.devices(2, &g)
            var world = World(d, &g)
            for _ in 0..<(5 + g.upTo(56)) { _ = try world.step(0, &g); if g.chance(50) { d[0].flush() } }
            world.now = ten
            for _ in 0..<(5 + g.upTo(56)) { _ = try world.step(1, &g); if g.chance(50) { d[1].flush() } }
            let all = d.flatMap(\.records)
            let third = self.late()
            for x in d + [third] { try self.deliver(all, to: x, &g) }
            try self.same(d + [third])
        }
    }

    func testA2_三台中途互相收到一部分_收齐后再做一步仍生效() {
        let lock = NSLock()
        var done: [String: Int] = [:]
        defer { print("[A2] 各动作做过的次数：", done.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: "，")) }
        seeds("A2", Self.count) { _, g in
            let d = World.devices(3, &g)
            var world = World(d, &g)
            for _ in 0..<(15 + g.upTo(60)) {
                let i = g.upTo(3)
                let e = try world.step(i, &g)
                try need(try e.holds(d[i].view(landed: true)), "「\(e.what)」在本机没有生效")
                let name = String(e.what.prefix { $0 != " " })
                lock.lock(); done[name, default: 0] += 1; lock.unlock()
                if g.chance(50) { d[i].flush() }
                if g.chance(25) {
                    let from = g.upTo(3), to = (from + 1 + g.upTo(2)) % 3
                    let part = d[from].records.filter { _ in g.chance(70) }
                    try d[to].take(part, land: g.chance(80))
                }
            }
            let all = d.flatMap(\.records)
            for x in d { try self.deliver(all, to: x, &g) }
            try self.same(d)
            try self.oneMore(&world, d, &g)
        }
    }

    /// 每台有自己的同步目录，记录只经过文件走：写进自己目录下的变更文件与快照，再拷到别台的目录里，扮成云盘的传送。
    /// 拷过去的可能只有一种文件、只到一半、还是占位文件，次序随意。
    func testA3_流水与快照混用_另有一台最后加入() {
        seeds("A3", Self.count) { _, g in
            let temp = try TempFolder(), files = FileManager.default
            let d = World.devices(3, &g)
            let disks = (d + [self.late()]).map { Disk($0, temp.url.appendingPathComponent($0.id)) }
            for x in disks { try x.start(ten - 2 * day) }           // 在有任何数据之前开启，变更文件里才有全部记录
            var world = World(d, &g)

            enum Way { case log, snapshot, both }
            // 把 `from` 的目录传到 `to`。`whole`：传完整；否则可能只到一部分
            func send(_ from: Disk, _ to: Disk, _ way: Way, whole: Bool) throws {
                let there = to.root.appendingPathComponent("devices/" + from.d.id)
                try files.createDirectory(at: there, withIntermediateDirectories: true)
                for n in from.names {
                    let isLog = n.hasSuffix(".jsonl"), isSnapshot = n == "snapshot.json"
                    if isLog && way == .snapshot || isSnapshot && way == .log { continue }
                    let b = try from.bytes(n), at = there.appendingPathComponent(n), mark = there.appendingPathComponent("." + n + ".icloud")
                    if !whole && g.chance(15) {             // 这一个还没下载
                        try? files.removeItem(at: at)
                        try Data().write(to: mark)
                        continue
                    }
                    try? files.removeItem(at: mark)
                    let part = !whole && n != "device.json" && g.chance(40) ? Array(b[..<g.upTo(b.count + 1)]) : b       // 只传到一半
                    if g.chance(50) { try? files.removeItem(at: at) }           // 有时整个换掉，有时就地改
                    try Data(part).write(to: at)
                }
            }
            func take(_ x: Disk) throws {
                let r = try x.log.read()
                try need(r.folder == .ready && r.own.complete && !r.own.restored && r.failed.isEmpty, "读得不对：\(r.folder) \(r.own) \(r.failed)")
                try need(r.tally == SyncLog.Tally(), "读出了坏行：\(r.tally)")
                try self.deliver(r.records, to: x.d, &g)
                try r.savePositions(to: x.store)
            }
            for _ in 0..<(15 + g.upTo(60)) {
                let i = g.upTo(3)
                _ = try world.step(i, &g)
                let now = d[i].clock(world.now)
                if g.chance(40) { try disks[i].write(now, all: g.chance(50)) }
                if g.chance(8) { try disks[i].write(now); try disks[i].log.writeSnapshot(now) }       // 先写完变更文件再写快照（条文 6.4）
                if g.chance(15) {
                    let from = g.upTo(3), to = disks[(from + 1 + g.upTo(2)) % 3]
                    try send(disks[from], to, g.pick([.log, .snapshot, .both]), whole: false)
                    try take(to)
                }
            }
            for i in 0..<3 {
                let now = d[i].clock(world.now)
                try disks[i].write(now)
                try disks[i].log.writeSnapshot(now)
            }
            for x in disks {
                for from in disks.prefix(3) where from !== x {
                    // 只给一种的，另一种连同以前收到的一并拿掉，逼它单靠这一种收齐
                    let way = g.pick([Way.log, .snapshot, .both]), there = x.root.appendingPathComponent("devices/" + from.d.id)
                    if way != .both { try? files.removeItem(at: there) }
                    try send(from, x, way, whole: true)
                }
                try take(x)
            }
            let everyone = disks.map(\.d)
            try self.same(everyone)
            // 收齐之后任一台再做几步，经文件传到各台，每一步都生效
            for _ in 0..<3 {
                let i = g.upTo(3), e = try world.step(i, &g)
                try disks[i].write(d[i].clock(world.now))
                for x in disks {
                    if x !== disks[i] { try send(disks[i], x, .both, whole: true); try take(x) }
                    try need(try e.holds(x.d.view()), "\(d[i].id) 的「\(e.what)」在 \(x.d.id) 上没有生效")
                }
                try self.same(everyone)
            }
        }
    }
}
