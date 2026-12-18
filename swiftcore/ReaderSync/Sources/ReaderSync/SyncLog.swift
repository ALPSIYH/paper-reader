import Foundation

/// 变更文件、快照、device.json 的读写（条文 6.2 至 6.5、6.7）。只认目录与字节，下载状态由 `downloads` 给。
///
/// - 全部会读写磁盘，在后台线程调用；同一台设备的各次调用要排成一条线，不得同时进行。
/// - 读写文件、编码都不在 `store` 的交易里，条数多的分批开交易，所以不会长时间占着数据库的锁。
/// - `now` 都是本机现在的时间。
public struct SyncLog {
    public static let format: Int64 = 1
    static let fileLimit: Int64 = 8 << 20
    static let snapshotEvery: Int64 = 2 << 20
    static let fastDelay: Int64 = 3_000
    static let slowEvery: Int64 = 300_000
    static let infoEvery: Int64 = 600_000
    // 一个交易里处理多少条。界面要读库时等得到，不必等全部做完（条文 8.2）
    static let batch = 200

    /// 同步目录现在能不能用。除 `ready` 外一律不读不写
    public enum Folder: Equatable, Sendable {
        case ready
        case noFolder           // 目录不在：云盘没挂上，或被移走
        case notStarted         // 目录在，没有 format.json：还没有设备开启过
        case waiting            // format.json 没有下载，已请求
        case damaged            // format.json 读不懂
        case newer(Int64)       // min_reader 比本程序支持的大：要更新程序
    }
    public struct FileName: Equatable, Sendable {
        public let device: String
        /// 整个设备目录都取不到时为空
        public let name: String
    }
    /// 读不进来的行，按原因分开数（条文 4.5、6.5）
    public struct Tally: Equatable, Sendable {
        public var broken = 0       // 坏行
        public var invalid = 0      // 无法识别的记录
        public var newer = 0        // 需要更新程序才能读的
        public var unknown = 0      // 不认得的类或字段，留在原设备的文件里

        mutating func take(_ p: SyncParsed) -> SyncLine? {
            switch p {
            case .record(let l): return l
            case .newer: newer += 1
            case .unknown: unknown += 1
            case .invalid: invalid += 1
            case .broken: broken += 1
            }
            return nil
        }
        static func += (a: inout Tally, b: Tally) { a.broken += b.broken; a.invalid += b.invalid; a.newer += b.newer; a.unknown += b.unknown }
    }

    /// 读自己目录的结果（条文 6.5 第 6、7 条）
    public struct OwnResult: Equatable, Sendable {
        /// 开启过：自己的目录与 device.json 都在。不在的要走 `start`
        public var started = false
        /// 取不到的文件，已请求下载。不为空时什么都没有并进来，这一轮也不写文件
        public var missing: [String] = []
        /// 本机的库被还原过，后续处理还没做完。序号与 sync_own、sync_items 已经处理好；调用的一方还要把脏行按它们自己的时间
        /// 变成记录、照 5.6 补用量、按合并结果全部重新落库，做完调 `doneRestoring`。在那之前每次都是 true，中途退出也不会漏
        public var restored = false
        /// 合并结果因此有变化的，以及要重算的文献与清单
        public var changed = SyncChanges()
        var complete: Bool { started && missing.isEmpty }
    }
    /// 读一轮的结果。记录还没有并进存储，由调用的一方分批并入
    public struct ReadResult {
        public var folder: Folder
        public var own = OwnResult()
        /// 别的设备新写的，已按先后排好。`store.receive` 可以整份收，也可以照次序分批收
        public var records: [SyncRecord] = []
        /// 读到的 device.json，不含本机
        public var devices: [SyncDeviceInfo] = []
        /// 没有下载的（已请求，等下一轮）、尚未最新的（先读了，也已请求）
        public var waiting: [FileName] = [], stale: [FileName] = []
        /// 读得出但内容损坏的快照与 device.json；打不开或读到一半出错的。都不影响别的文件
        public var damaged: [FileName] = [], failed: [FileName] = []
        /// 只数这一轮新读到的。历来的合计看 sync_files 各行的 bad、newer
        public var tally = Tally()
        var positions: [(file: FileName, at: SyncFilePosition)] = []

        /// `records` 全部并入之后调用。先记位置再并入的话，中途退出会漏掉没并的那些；反过来只是重读一遍，无害
        public func savePositions(to store: SyncStore) throws {
            try store.transaction { for p in positions { try store.setFilePosition(device: p.file.device, name: p.file.name, p.at) } }
        }
    }
    /// 写一轮的结果
    public struct WriteResult {
        public var folder: Folder
        public var own = OwnResult()
        /// 写出的行数
        public var lines = 0
        public var snapshot = false
    }

    public let root: URL
    public let store: SyncStore
    public let device: String
    private let files: SyncFiles
    private var home: URL { SyncLog.devices(root).appendingPathComponent(device) }
    private static func devices(_ root: URL) -> URL { root.appendingPathComponent("devices") }

    public init(root: URL, store: SyncStore, device: String, downloads: SyncDownloads) {
        self.root = root; self.store = store; self.device = device
        files = SyncFiles(downloads: downloads)
    }

    // ---------- 目录 ----------
    public func folder() throws -> Folder {
        guard let all = try files.list(root) else { return .noFolder }
        guard let f = all.first(where: { $0.name == "format.json" }) else { return .notStarted }
        if f.state != .ready { files.downloads.request(f.url) }
        if f.state == .absent { return .waiting }
        guard let min = SyncJSONReader.read(try files.read(f.url).bytes)?.object?["min_reader"]?.int else { return .damaged }
        return min > SyncLog.format ? .newer(min) : .ready
    }

    /// 目录里已有的各台设备。本机库里没有设备编号时用它按 `host` 找回原来的编号（条文 4.3）
    public static func devices(in root: URL, downloads: SyncDownloads) throws -> [SyncDeviceInfo] {
        let files = SyncFiles(downloads: downloads)
        return try (files.list(devices(root)) ?? []).filter { $0.state != .absent }.compactMap { d in
            guard let f = try files.list(d.url)?.first(where: { $0.name == "device.json" }), f.state != .absent else { return nil }
            return SyncDeviceInfo(try files.read(f.url).bytes)
        }
    }

    // ---------- 读 ----------
    private static func isChanges(_ n: String) -> Bool { n.hasPrefix("changes-") && n.hasSuffix(".jsonl") }      // 冲突副本的后缀加在 .jsonl 之前，也在内
    private static func isSnapshot(_ n: String) -> Bool { n.hasPrefix("snapshot") && n.hasSuffix(".json") }

    /// 读一轮：先读自己的目录并处理好，再读别的设备新写的
    public func read() throws -> ReadResult {
        var out = ReadResult(folder: try folder())
        guard out.folder == .ready else { return out }
        out.own = try readOwn()
        for dir in try files.list(SyncLog.devices(root)) ?? [] where !SyncBytes.same(dir.name, device) {
            if dir.state == .absent {
                files.downloads.request(dir.url)
                out.waiting.append(FileName(device: dir.name, name: ""))
                continue
            }
            let list: [SyncFiles.Entry]
            do { list = try files.list(dir.url) ?? [] } catch { out.failed.append(FileName(device: dir.name, name: "")); continue }
            // 没有 device.json 的不采用：那台设备首次开启还没做完。没有下载的算有
            guard let info = list.first(where: { $0.name == "device.json" }) else { continue }
            if let i = self.info(info, dir.name, &out) { out.devices.append(i) }
            var lines: [SyncLine] = []
            for f in list { lines += try read(f, dir.name, &out)?.lines ?? [] }
            out.records += lines.map(\.record)
        }
        out.records.sort { $0.stamp != $1.stamp ? $0.stamp < $1.stamp : $0.key < $1.key }
        return out
    }

    private func known(_ f: SyncFiles.Entry, _ was: SyncFilePosition?) -> Bool { was.flatMap { w in files.measure(f.url).map(w.unchanged) } ?? false }
    // 看一个文件能不能读，顺便请求下载、记下原因
    private func ready(_ f: SyncFiles.Entry, _ name: FileName, _ out: inout ReadResult) -> Bool {
        if f.state != .ready { files.downloads.request(f.url) }
        if f.state == .stale { out.stale.append(name) }
        if f.state == .absent { out.waiting.append(name) }
        return f.state != .absent
    }
    private func info(_ f: SyncFiles.Entry, _ device: String, _ out: inout ReadResult) -> SyncDeviceInfo? {
        let name = FileName(device: device, name: f.name)
        guard ready(f, name, &out) else { return nil }
        guard let b = try? files.read(f.url).bytes else { out.failed.append(name); return nil }
        guard let i = SyncDeviceInfo(b) else { out.damaged.append(name); return nil }
        return i
    }

    // 一个变更文件或快照里新增的行、末尾缺了换行而本身完整的一行，以及新增的行里最大的序号；没有变化、读不到或不是这两种文件的回 nil
    private func read(_ f: SyncFiles.Entry, _ device: String, _ out: inout ReadResult) throws -> (lines: [SyncLine], tail: SyncLine?, top: Int64)? {
        guard SyncLog.isChanges(f.name) || SyncLog.isSnapshot(f.name) else { return nil }
        let name = FileName(device: device, name: f.name), was = try store.filePosition(device: device, name: f.name), same = known(f, was)
        // 读完之后被系统移出本机的旧文件不必再下载回来
        if same && f.state != .stale { return nil }
        guard ready(f, name, &out), !same else { return nil }

        var tally = Tally(), lines: [SyncLine] = [], tail: SyncLine?, top: Int64 = 0, at: SyncFilePosition
        if SyncLog.isSnapshot(f.name) {
            guard let r = try? files.read(f.url) else { out.failed.append(name); return nil }
            at = r.now
            at.pos = at.size
            switch SyncSnapshot.parse(r.bytes) {
            // 不记位置：上次的结果还在，下一轮再试，读到的可能只是还没传完的半份
            case .damaged: out.damaged.append(name); return nil
            case .newer: tally.newer = 1
            case .items(let items, let through):
                top = through
                lines = items.compactMap { tally.take($0) }
            }
        } else {
            // 变大的从上次的位置接着读；变小、换了一份的从头读。大小没变而时间变了，或者上次读到的地方不再是行尾，说明内容被换过，也从头读
            let read = try? files.read(f.url) { now, h in
                guard let was, was.ino == now.ino, now.size > was.size, was.pos > 0 else { return 0 }
                try h.seek(toOffset: UInt64(was.pos - 1))
                return try h.read(upToCount: 1) == Data([0x0A]) ? was.pos : 0
            }
            guard let r = read else { out.failed.append(name); return nil }
            at = r.now
            if r.start > 0, let was { at.bad = was.bad; at.newer = was.newer }
            // 只处理到最后一个换行。后面是还没写完或没传完的半行，位置停在它前面
            let whole = r.bytes[..<((r.bytes.lastIndex(of: 0x0A) ?? -1) + 1)]
            at.pos = r.start + Int64(whole.count)
            lines = whole.split(separator: 0x0A).compactMap { tally.take(SyncCodec.parse($0)) }
            // 断掉的可能只是行尾的换行。别台的文件等它传完；自己的没有别人在写，这一行现在就要认，见 readOwn
            if whole.count < r.bytes.count, case .record(let l) = SyncCodec.parse(r.bytes[whole.count...]) { tail = l }
        }
        at.bad += tally.broken + tally.invalid
        at.newer += tally.newer
        out.tally += tally
        out.positions.append((name, at))
        return (lines, tail, lines.reduce(top) { max($0, $1.n) })
    }

    /// 读自己的目录，把本机没有的并回来，并判断本机的库是不是被还原过（条文 6.5 第 6 条）。
    ///
    /// 启动时在任何写出与核对之前先调一次；`read`、`write` 也都会先做，没有变化时只是列一次目录。
    /// 上次写完文件、还没来得及标 `out=1` 就退出的，也在这里补标。
    public func readOwn() throws -> OwnResult {
        var out = OwnResult(), found = ReadResult(folder: .ready), lines: [SyncLine] = [], tails: [SyncLine] = [], top: Int64 = 0
        guard let dir = try files.list(SyncLog.devices(root))?.first(where: { SyncBytes.same($0.name, device) }) else { return out }
        if dir.state == .absent {
            files.downloads.request(dir.url)
            out.missing = [dir.name]
            return out
        }
        for f in try files.list(home) ?? [] {
            if f.name == "device.json" {
                out.started = true
                if f.state != .stale, known(f, try store.filePosition(device: device, name: f.name)) { continue }
                top = max(top, info(f, device, &found)?.lastN ?? 0)
            } else if let r = try read(f, device, &found) {
                lines += r.lines
                top = max(top, r.top)
                // 上次写到只差一个换行时断了。下次追加会补上换行，这一行随即生效，所以它的序号不能再用，内容也要并回来
                if let t = r.tail { tails.append(t); lines.append(t); top = max(top, t.n) }
            }
        }
        // 不是最新的也算没读到：后面可能还有更大的序号
        out.missing = (found.waiting + found.stale + found.failed).map(\.name)
        guard out.missing.isEmpty else { return out }
        try store.transaction {
            if top >= max(1, try store.counter(.nextN)) {
                try store.setCounter(.restored, 1)
                try store.setCounter(.nextN, top + 1)
            }
            out.restored = try store.counter(.restored) != 0
        }
        // 位置留到全部并完才记：中途退出的话下次重读一遍，结果相同
        lines.sort { $0.record.stamp != $1.record.stamp ? $0.record.stamp < $1.record.stamp : $0.n < $1.n }
        for part in SyncLog.batches(lines) {
            try store.transaction {
                for l in part { try takeBack(l, restored: out.restored) }
                out.changed.add(try store.receive(part.map(\.record)))
            }
        }
        try store.transaction {
            // 别台现在还读不到它：算没写出，由下一次写出重写一遍。否则本机之后没有改动的话，换行一直补不上
            for t in tails { if var o = try store.own(t.record.key), o.record == t.record { o.written = false; try store.putOwn(o) } }
            try found.savePositions(to: store)
        }
        return out
    }
    /// 还原之后的处理全部做完时调用
    public func doneRestoring() throws { try store.setCounter(.restored, 0) }

    // 归并，不是替换：本机可能有还没写出的更新的值
    private func takeBack(_ l: SyncLine, restored: Bool) throws {
        let old = try store.own(l.record.key), now = old.map { SyncMerge.join($0.record, l.record) } ?? l.record
        // 还原之后先有了改动才读到这里的：写的人没看过读回来的这一条
        if restored, let old, !old.written, let lost = SyncMerge.loser(old.record, l.record, unseen: true) { try store.addLost(lost, .newer) }
        if now == l.record { try store.putOwn(SyncOwn(record: now, n: max(l.n, old?.record == now ? old?.n ?? 0 : 0), written: true, wrote: old?.wrote)) }
        else if now != old?.record { try store.putOwn(SyncOwn(record: now, wrote: old?.wrote)) }
    }
    private static func batches<T>(_ a: [T]) -> [ArraySlice<T>] { stride(from: 0, to: a.count, by: batch).map { a[$0..<min($0 + batch, a.count)] } }

    // ---------- 写 ----------
    /// 在这个目录里开始：建目录与 format.json，写一份含全部登记项的快照，最后写 device.json（条文 6.2、7.7 第 7 步）。
    /// 首次开启、换了目录、换了设备编号之后用；重复执行结果相同。
    @discardableResult
    public func start(_ info: SyncDeviceInfo, now: Int64) throws -> WriteResult {
        if try files.list(root) == nil { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false) }
        if try folder() == .notStarted { _ = try files.replace(root.appendingPathComponent("format.json"), with: SyncCodec.canonical(["format": .int(SyncLog.format), "min_reader": 1] as SyncObject)) }
        var out = WriteResult(folder: try folder())
        guard out.folder == .ready else { return out }
        out.own = try readOwn()
        guard out.own.missing.isEmpty else { return out }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        out.snapshot = try writeSnapshot(now)
        // 快照是较新版本的格式，不能重写：换过目录的话，以前标为已写出的不一定在这里，全部写进变更文件
        if !out.snapshot { out.lines = try append(now, all: true, again: true) }
        try write(info, now)
        return out
    }

    /// 写一轮：全部快类与到期的慢类；该写快照时先把剩下的慢类也写完再写。没有要写的就不动文件。
    ///
    /// - `all`：「立即写出」，慢类不论到没到期。
    /// - `closing`：退出时。另外不论上次隔了多久都更新 device.json。
    @discardableResult
    public func write(_ info: SyncDeviceInfo, now: Int64, all: Bool = false, closing: Bool = false,
                      refreshSnapshot: Bool = false) throws -> WriteResult {
        var out = WriteResult(folder: try folder())
        guard out.folder == .ready else { return out }
        out.own = try readOwn()
        guard out.own.complete else { return out }
        out.lines = try append(now, all: all || closing)
        if try refreshSnapshot || (out.lines > 0 && snapshotDue(now)) {
            out.lines += try append(now, all: true)
            out.snapshot = try writeSnapshot(now)
        }
        if closing || out.lines > 0 || out.snapshot {
            let url = home.appendingPathComponent("device.json")
            let old = files.downloads.state(of: url) == .absent ? nil : SyncDeviceInfo(try files.read(url).bytes)
            // 时间倒退（改过本机的钟）也写，否则要等到钟走回来
            if closing || out.snapshot || old.map({ abs(now - $0.at) >= SyncLog.infoEvery }) ?? true { try write(info, now) }
        }
        return out
    }
    private func write(_ info: SyncDeviceInfo, _ now: Int64) throws {
        var i = info
        i.d = device
        i.at = now
        i.lastN = max(1, try store.counter(.nextN)) - 1
        try store.setFilePosition(device: device, name: "device.json", try files.replace(home.appendingPathComponent("device.json"), with: i.encode()))
    }

    // 先取号存好，再写文件，写成了再标。中途退出顶多缺几个号，不会重用。`again`：已写出过的也再写一遍
    private func append(_ now: Int64, all: Bool, again: Bool = false) throws -> Int {
        if again { return try everyOwn { try write($0, now) } }
        let due = try waiting().filter { all || SyncLog.due($0, now) }
            .sorted { $0.record.stamp != $1.record.stamp ? $0.record.stamp < $1.record.stamp : $0.record.key < $1.record.key }
        var done = 0
        // 开始时有哪些就写哪些。写的途中又改的留到下一次，否则一直有改动时这里停不下来
        for part in SyncLog.batches(due) {
            done += try write(number { try part.compactMap { try store.own($0.record.key) }.filter { !$0.written } }, now)
        }
        return done
    }
    private typealias Encoded = (line: SyncLine, bytes: [UInt8])
    private func write(_ lines: [Encoded], _ now: Int64) throws -> Int {
        var rest = lines[...]
        while let first = rest.first {
            let (url, size) = try target(now, adding: first.bytes.count)
            var bytes: [UInt8] = [], chunk: [SyncLine] = []
            while let x = rest.first, chunk.isEmpty || size + Int64(bytes.count + x.bytes.count) < SyncLog.fileLimit {
                bytes += x.bytes
                chunk.append(x.line)
                rest = rest.dropFirst()
            }
            var at = try files.append(bytes, to: url)
            try store.transaction {
                try mark(chunk[...], now)
                // 自己写的不必再读。坏行数照旧
                if let was = try store.filePosition(device: device, name: url.lastPathComponent) { at.bad = was.bad; at.newer = was.newer }
                try store.setFilePosition(device: device, name: url.lastPathComponent, at)
                try store.setCounter(.snapBytes, try store.counter(.snapBytes) + Int64(bytes.count))
            }
        }
        return lines.count
    }
    /// 给选中的各条编号，并编码成行。编不出来的标为写不出去，不挡住其余的（条文 4.6）。
    /// 不认得的类不算写不出去：那是新版程序写进库里的，换回新版就写得出（条文 4.5），这里跳过
    private func number(_ pick: () throws -> [SyncOwn]) throws -> [Encoded] {
        let rows = try store.transaction { () -> [SyncOwn] in
            let first = max(1, try store.counter(.nextN))
            var n = first
            let rows = try pick().filter(SyncLog.knows).map { row -> SyncOwn in
                if row.written && row.n != nil { return row }       // 已经在文件里的，号不变
                var o = row
                o.n = n; n += 1
                try store.putOwn(o)
                return o
            }
            if n != first { try store.setCounter(.nextN, n) }
            return rows
        }
        var out: [Encoded] = []
        for o in rows {
            let line = SyncLine(n: o.n!, o.record)
            do { out.append((line, try SyncCodec.encode(line))) } catch is SyncCodecError {
                try store.transaction { if try store.own(o.record.key)?.record == o.record { try store.setHeld(o.record.key, true) } }
            }
        }
        return out
    }
    // 按键的次序分段处理全部 sync_own
    private func everyOwn(_ body: ([Encoded]) throws -> Int) throws -> Int {
        var last: SyncKey?, more = true, done = 0
        while more {
            let part = try number {
                let rows = try store.own(after: last, limit: SyncLog.batch)
                more = rows.count == SyncLog.batch
                last = rows.last?.record.key
                return rows
            }
            done += try body(part)
        }
        return done
    }
    private func mark(_ lines: ArraySlice<SyncLine>, _ now: Int64) throws {
        for l in lines {
            guard var o = try store.own(l.record.key), !o.written else { continue }
            o.wrote = now
            if o.n == l.n && o.record == l.record { o.written = true }      // 写文件的时候又改过的，留到下一次
            try store.putOwn(o)
        }
    }
    private static func knows(_ o: SyncOwn) -> Bool { SyncCatalog.current.field(o.record.key) != nil }
    private func waiting() throws -> [SyncOwn] {
        let held = Set(try store.allHeld())
        return try store.unwritten().filter { SyncLog.knows($0) && !held.contains($0.record.key) }
    }

    // 写进哪个文件：这个月现有最大的号。它取不到本机、或再加会超过上限，就用下一个号；旧文件一律不动（条文 6.3）
    private func target(_ now: Int64, adding: Int) throws -> (url: URL, size: Int64) {
        let head = "changes-" + SyncLog.month(now), tail = ".jsonl"
        func name(_ i: Int) -> String { head + (i == 1 ? "" : "-\(i)") + tail }
        let mine = try (files.list(home) ?? []).compactMap { f -> (Int, SyncFiles.Entry)? in
            guard f.name.hasPrefix(head), f.name.hasSuffix(tail) else { return nil }
            let middle = f.name.dropFirst(head.count).dropLast(tail.count)
            guard let i = middle.isEmpty ? 1 : Int(middle.dropFirst()), name(i) == f.name else { return nil }      // 冲突副本不算，只读不改
            return (i, f)
        }
        guard let (i, f) = mine.max(by: { $0.0 < $1.0 }) else { return (home.appendingPathComponent(name(1)), 0) }
        if f.state != .ready { files.downloads.request(f.url) }
        else if let size = files.measure(f.url)?.size, size == 0 || size + Int64(adding) < SyncLog.fileLimit { return (f.url, size) }
        return (home.appendingPathComponent(name(i + 1)), 0)
    }

    // ---------- 快照 ----------
    // 每个 UTC 月第一次写出时，或累计的变更超过 2 MiB 时；每天最多一次。从没写过的立即写
    private func snapshotDue(_ now: Int64) throws -> Bool {
        let last = try store.counter(.snapAt), day: Int64 = 86_400_000
        if last == 0 { return true }
        if last / day == now / day { return false }
        return try SyncLog.month(last) != SyncLog.month(now) || store.counter(.snapBytes) > SyncLog.snapshotEvery
    }
    // 来源是 sync_own，不是合并结果，不会把别人的值冒充成自己的。写成后里面的各条都算已写出。
    // 标了 held 的也在内，用的是写得出去的上一个值：快照整份换掉，漏掉它，只写在上一份快照里的值就找不到了。
    // 同样的道理，上一份快照里本机现在不认得的（换回旧版程序时，新版写下的类）原样抄过来。
    // 上一份整份是较新版本的格式、或没有下载而看不到里面有什么时不动它，回 false，隔一天再看
    @discardableResult
    func writeSnapshot(_ now: Int64) throws -> Bool {
        var old: [(raw: [UInt8], value: SyncJSON)] = []
        if let f = try files.list(home)?.first(where: { $0.name == "snapshot.json" }) {
            if f.state != .ready { files.downloads.request(f.url) }         // 不请求的话，被系统移出本机之后就再也写不成快照
            let bytes = f.state == .absent ? nil : try files.read(f.url).bytes
            if bytes == nil || SyncSnapshot.isNewer(bytes!) { try store.setCounter(.snapAt, now); return false }
            old = SyncJSONReader.elements(bytes!, of: "items") ?? []
        }
        var lines: [SyncLine] = [], items: [[UInt8]] = []
        _ = try everyOwn { part in
            for x in part { lines.append(x.line); items.append(x.bytes.dropLast()) }
            return part.count
        }
        let mine = Set(lines.map(\.record.key))
        for x in old {
            switch SyncCodec.parse(x.value) {
            case .unknown, .newer, .invalid: items.append(x.raw)
            case .record(let l): if !mine.contains(l.record.key) { items.append(x.raw) }
            case .broken: break
            }
        }
        let bytes = try SyncSnapshot.encode(device: device, at: now, through: max(1, try store.counter(.nextN)) - 1, items: items)
        let at = try files.replace(home.appendingPathComponent("snapshot.json"), with: bytes)
        for part in SyncLog.batches(lines) { try store.transaction { try mark(part, now) } }
        try store.transaction {
            try store.setFilePosition(device: device, name: "snapshot.json", at)
            try store.setCounter(.snapAt, now)
            try store.setCounter(.snapBytes, 0)
        }
        return true
    }

    // ---------- 节流（条文 6.7）----------
    /// 慢类：位置、听过的范围、用量，以及 `read.st` 里状态与纪元都没变、只有进度增加的
    static func isSlow(_ key: SyncKey, _ val: SyncObject, after old: SyncObject?) -> Bool {
        switch key.c {
        case "pos", "heard", "usage": return true
        case "read": return val["e"] == old?["e"] ?? SyncStamp.zero.json && val["s"] == old?["s"] ?? "unread"
        default: return false
        }
    }
    private static func due(_ o: SyncOwn, _ now: Int64) -> Bool {
        guard o.slow, let w = o.wrote else { return true }
        return now - w >= slowEvery || now < w          // 本机的钟往回改过，不等它走回来
    }
    /// 过多少毫秒该调 `write`；没有要写的回 nil。本机每写下一条之后问一次，照它定时
    public func delay(now: Int64) throws -> Int64? {
        let all = try waiting()
        if all.contains(where: { !$0.slow }) { return SyncLog.fastDelay }
        return all.map { SyncLog.due($0, now) ? 0 : $0.wrote! + SyncLog.slowEvery - now }.min()
    }

    /// UTC 的年月，`202612`
    static func month(_ t: Int64) -> String {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 0)!
        let p = c.dateComponents([.year, .month], from: Date(timeIntervalSince1970: Double(t) / 1000))
        return String(format: "%04d%02d", p.year!, p.month!)
    }
}
