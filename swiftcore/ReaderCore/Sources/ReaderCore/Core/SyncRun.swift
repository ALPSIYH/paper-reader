import Foundation
import ReaderSync

// 平时的同步（条文 7.8）：启动时的几步、后台线程、暂停与继续、移除与再开启、退出时收尾。
// 只有状态是 on 才有后台线程；暂停、移除、moved 与没开启过一样不碰同步目录，只是触发器照记脏行。
// 每一步做完才改 sync_ctl：中途退出的，下次启动从没做完的地方再做一遍，结果相同。
extension CoreSync {
    enum State: String { case enabling, on, paused, removed, moved }
    func state() throws -> State? { try SyncTables.ctl(db, "state").flatMap(State.init) }

    /// 后台线程多久看一次脏行、多久读一轮、上一轮有文件没读成时多久再读（秒）。检查程序改短
    static var every = (dirty: 3.0, read: 300.0, retry: 60.0)
    /// 打开库时自己起后台线程。检查程序关掉，按步直接调用
    static var autoRun = true

    // ---------- 后台线程 ----------
    /// 状态是 on 时起线程。`startup`：先做启动时的几步（打开库时）；继续与再开启已经做过同样的几步
    func run(startup: Bool) {
        guard Self.autoRun, (try? state()) == .on else { return }
        runLock.lock(); defer { runLock.unlock() }
        guard runner == nil else { return }
        runner = SyncRunner(self, startup: startup)
        runner?.start()
        if app.sharedAudio.root(app) != nil { app.sharedAudio.backfill(app) }
        app.sharedMedia.schedule(app)
    }
    /// 叫线程停下，不等它：接口不能为它占着请求线程。它手上的一步在批与批之间停（处理脏行、读入、落库、核对），
    /// 各步开头又都看状态，所以状态改了之后不会再开始新的读写
    func halt() {
        runLock.lock(); let r = runner; runner = nil; runLock.unlock()
        app.sharedAudio.cancel()
        app.sharedMedia.cancel()
        r?.stop()
    }
    /// 应用回到前台、电脑睡醒、用户点「立即同步」：不等定时，马上读一轮
    func readSoon() { runLock.lock(); let r = runner; runLock.unlock(); r?.poke(read: true) }
    /// 停止朗读之后：朗读时留着没落的位置落下去
    func landSoon() { runLock.lock(); let r = runner; runLock.unlock(); r?.poke(land: true) }
    /// 「立即写出」（条文 6.7）：慢类不论到没到期都写
    func flushSoon() { runLock.lock(); let r = runner; runLock.unlock(); r?.poke(flush: true) }
    /// 全量核对停下之后用户选了一种：`local` 以本机为准，否则以合并结果为准。交给后台线程，与读写排在同一条线上
    func resolveSoon(local: Bool) { runLock.lock(); let r = runner; runLock.unlock(); r?.choose(local: local) }
    var running: Bool { runLock.lock(); defer { runLock.unlock() }; return runner != nil }

    // ---------- 启动 ----------
    /// 打开库时，在建触发器之后：库被复制或搬了地方的停下（条文 4.3）；上次退出之后有别的程序写过的，记下要全量核对
    func opened(foreign: Bool) throws {
        // 另记一笔是别的程序写过：用户自己点的核对遇上版本变了不必停下
        if foreign { try SyncTables.setCtl(db, "recheck", try SyncTables.ctl(db, "recheck") == "ask" ? "ask" : "local"); try SyncTables.setCtl(db, "foreign", "1") }
        if let s = try state(), s == .on || s == .paused {
            let moved = try SyncTables.ctl(db, "host") != Self.host(app)
            if moved || (PreviewServices.previewBundle && (try? log()) == nil) {
                try db.tx {
                    try SyncTables.setCtl(db, "state", State.moved.rawValue)
                    if PreviewServices.nextBundle {
                        try SyncTables.setCtl(db, NextSyncDestination.consentKey, nil)
                        try SyncTables.setCtl(db, "audio_enabled", nil)
                        try SyncTables.setCtl(db, "products_enabled", nil)
                    }
                }
            }
        }
    }

    /// 启动时在后台线程依次做的（条文 7.8）。读自己的目录之前不写文件、不核对；目录现在读不到的，留给之后每一轮读入
    func startup(_ check: () throws -> Void) throws {
        work.lock(); defer { work.unlock() }
        try db.tx {
            try seedResearch(recorder())
            // 认得的类与字段变多了：从头重读全部文件（条文 4.5）。合并可以重复，重读不改变已有的结果
            let known = SyncCatalog.current.known.joined(separator: " ")
            if try SyncTables.ctl(db, "known") != known { try db.run("DELETE FROM sync_files"); try SyncTables.setCtl(db, "known", known) }
            // 程序版本变了：投影的算法可能不同，以合并结果为准全部重新落库，不产生记录。同时有别的程序写过的，分不出业务表里的不同
            // 是哪一种，停下由用户选；已经停着等用户选的不动。只是用户点过「重新核对」的照样重新落库，核对随后照做：
            // 有触发器时的改动都已记成脏行，算法不同造成的不同不能当成本机的改动写出去
            if try SyncTables.ctl(db, "app") != Self.version {
                let recheck = try SyncTables.ctl(db, "recheck")
                if try recheck == "ask" || recheck != nil && SyncTables.ctl(db, "foreign") != nil { try SyncTables.setCtl(db, "recheck", "ask") }
                else { try relandAll(); try SyncTables.setCtl(db, "app", Self.version) }
            }
        }
        try check()
        let files = try log(), mine = try files.folder() == .ready ? files.readOwn() : nil
        if mine?.restored == true { try afterRestore() }
        try check()
        try processDirty()
        guard try SyncTables.ctl(db, "recheck") != "ask" else { return }
        try landPending { _ in try check() }
        if mine?.started == true, mine?.missing.isEmpty == true, try SyncTables.ctl(db, "recheck") == "local" { try recheck(check) }
        try check()
        try write()
        // Startup's first receive is due immediately. Activate before that pass.
        if mine?.started == true, mine?.missing.isEmpty == true {
            try check()
            try app.sharedMedia.enableOnAuthorizedLaunch(self)
        }
    }

    /// 库被还原过（条文 6.5 第 6 条）：库里留下的脏行按各自的时间变成记录，补用量，按合并结果全部重新落库，做完才清标记
    func afterRestore() throws {
        try processDirty()
        try restoreUsage()
        try db.tx { try relandAll() }
        try landPending()
        try log().doneRestoring()
    }
    /// 已落下的都改成等着落：落库时照合并结果再写一遍。已落下的值不变，所以没落成的照旧算已落下的那一条
    func relandAll() throws { try db.run("UPDATE sync_items SET applied=0, lt=t, ld=d, lval=val WHERE applied=1") }
    /// 用量补到「自己目录里的那条加基数」（条文 5.6）。不是用户的改动，不记脏行
    func restoreUsage() throws {
        let me = try Self.device(db)
        try SyncTables.applying(db) {
            for r in try db.all("SELECT k, val FROM sync_own WHERE c='usage' AND f='n'") {
                guard let k = SyncUsage.Key(r.str("k") ?? ""), DocsPy.same(k.device, me), let n = try SyncCodec.object(r.str("val") ?? "")["n"]?.int else { continue }
                let local = try db.val("SELECT amount FROM usage WHERE day=? AND kind=?", [k.day, k.kind]) as? Int64 ?? 0
                let base = try db.val("SELECT amount FROM sync_usage_base WHERE day=? AND kind=?", [k.day, k.kind]) as? Int64 ?? 0
                let want = SyncUsage.restored(local: local, written: n, base: base)
                if want != local { try db.run("INSERT OR REPLACE INTO usage(day, kind, amount) VALUES(?,?,?)", [k.day, k.kind, want]) }
            }
        }
    }

    // ---------- 暂停、继续、移除、再开启 ----------
    /// 暂停：停下线程，不读不写文件。脏行照记，时间是改的时候
    func pause() throws {
        guard try state() == .on else { return }
        try SyncTables.setCtl(db, "state", State.paused.rawValue)
        halt()
    }
    /// 继续
    func resume() throws {
        guard try state() == .paused else { return }
        if PreviewServices.previewBundle { _ = try log() }
        try SyncTables.setCtl(db, "state", State.on.rawValue)
        // 状态已是 on：读写出错也要有后台线程，由它隔一阵再试，否则直到下次启动都不同步
        defer { run(startup: false) }
        try rejoin()
    }
    /// 移除这台电脑：与暂停相同，只是忘掉目录。sync_* 各表、设备编号、业务数据、目录里自己的文件都留着
    func remove() throws {
        guard let s = try state(), s != .removed else { return }
        try db.tx {
            try SyncTables.setCtl(db, "state", State.removed.rawValue)
            try SyncTables.setCtl(db, "folder", nil)
            try SyncTables.setCtl(db, NextSyncDestination.consentKey, nil)
            try SyncTables.setCtl(db, "audio_enabled", nil)
            try SyncTables.setCtl(db, "products_enabled", nil)
        }
        halt()
    }
    /// 移除之后、或 moved 时重新开启。不走首次开启：先把脏行全部变成记录（时间是当时的），再读文件，再写出。
    /// moved 的（以及移除期间库被搬了地方的）换新编号（条文 4.3）
    func reopen(_ folder: URL, identity: String? = nil) throws {
        work.lock(); defer { work.unlock() }
        guard let s = try state(), s == .removed || s == .moved else { return }
        let host = try Self.host(app)
        try db.tx {
            let was = try SyncTables.ctl(db, "host")
            if s == .moved || was != host {
                let old = try Self.device(db)
                let all = (try SyncTables.ctl(db, "old_devices")).map { $0.split(separator: " ").map(String.init) } ?? []
                try SyncTables.setCtl(db, "old_devices", (all + [old]).joined(separator: " "))
                try SyncTables.setCtl(db, "device", SyncID.newDevice(.mac))
                try SyncTables.setCtl(db, "host", host)
                // 记录原样写进新的设备目录，`t` 与 `d` 不变；序号属于旧编号，作废
                try db.run("UPDATE sync_own SET out=0, n=NULL")
                try store.setCounter(.nextN, 1)
                try store.setCounter(.restored, 0)
                // 已由旧编号写出的用量加进基数，新编号只写超出的部分（条文 5.6）。按旧编号的记录算，不按本机累计：
                // 复制之后、再开启之前新用的还没有变成旧编号的记录，要由新编号写出
                for r in try db.all("SELECT k, val FROM sync_own WHERE c='usage' AND f='n'") {
                    guard let k = SyncUsage.Key(r.str("k") ?? ""), DocsPy.same(k.device, old), let n = try SyncCodec.object(r.str("val") ?? "")["n"]?.int, n > 0 else { continue }
                    try db.run("INSERT INTO sync_usage_base(day, kind, amount) VALUES(?,?,?) ON CONFLICT(day, kind) DO UPDATE SET amount=amount+excluded.amount", [k.day, k.kind, n])
                }
            }
            if PreviewServices.nextBundle {
                guard let identity else { throw Refused(why: "请重新确认同步文件夹。") }
                try SyncTables.setCtl(db, NextSyncDestination.consentKey, identity)
                // 旧文件夹里读过的字节偏移、设备及错误不能当成新目录的状态。
                try db.run("DELETE FROM sync_files")
                try db.run("DELETE FROM sync_devices")
                try SyncTables.setCtl(db, "last_read", nil)
                try SyncTables.setCtl(db, "last_write", nil)
            }
            // The previous directory's audio consent does not apply after moving or reconnecting.
            try SyncTables.setCtl(db, "audio_enabled", nil)
            try SyncTables.setCtl(db, "products_enabled", nil)
            try SyncTables.setCtl(db, "folder", folder.path)
            try SyncTables.setCtl(db, "state", State.on.rawValue)
        }
        defer { run(startup: false) }          // 同 `resume`
        try rejoin()
    }
    /// 等用户在全量核对的两种结果里选一种时（recheck=ask），只把脏行变成记录，不读、不写
    private func rejoin() throws {
        work.lock(); defer { work.unlock() }
        // A paused or removed library did not run startup during the upgrade.
        try db.tx { try seedResearch(recorder()) }
        try processDirty()
        guard try SyncTables.ctl(db, "recheck") != "ask" else { return }
        _ = try receive()
        try write()
    }

    // ---------- 退出 ----------
    /// `ShellCore.shutdown` 在节流写完之后调用（条文 7.8）：停下线程；脏行变成记录、写一次文件，限时 `limit` 秒，没写完的下次启动接着写。
    /// 最后把数据库并回主文件，记下它的大小与修改时间，下次启动据此发现别的程序写过这个库
    func close(limit: TimeInterval = 2) {
        halt()
        let done = DispatchSemaphore(value: 0)
        let t = Thread { [self] in
            work.lock(); defer { work.unlock(); done.signal() }
            if (try? state()) == .on, (try? SyncTables.ctl(db, "recheck")) != "ask" {
                do { try write(closing: true) } catch { NSLog("ReaderCore：退出时同步没有写完：%@", "\(error)") }
            }
            seen()
        }
        t.name = "reader-sync-close"
        t.start()
        _ = done.wait(timeout: .now() + limit)
    }
    private static func seenPath(_ dir: URL) -> String { dir.appendingPathComponent("sync-seen.json").path }
    private func seen() {
        do {
            _ = try db.all("PRAGMA wal_checkpoint(TRUNCATE)")
            guard let st = DocsPy.st(db.path) else { return }
            try CoreFiles.atomicWrite(Self.seenPath(app.dataDir), JSONSerialization.data(withJSONObject: ["size": st.size, "mtime": st.mtime]))
        } catch { NSLog("ReaderCore：退出时没有记下数据库的状态：%@", "\(error)") }
    }
    /// 在内核打开数据库之前调用，读完就删。没有这份记录说明上次没有正常退出（或从没开过同步），不据此核对。
    /// 除了主文件的大小与修改时间，还看 WAL：别的程序写了而没有并回主文件（它中途退出，或当时另有连接开着）时，改动只在 WAL 里
    static func writtenSinceClose(_ dir: URL) -> Bool {
        let path = seenPath(dir)
        guard let data = try? DocsPy.readBytes(path) else { return false }
        unlink(path)
        let db = dir.appendingPathComponent("reader.db").path
        guard let v = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let st = DocsPy.st(db) else { return false }
        return (v["size"] as? NSNumber)?.int64Value != Int64(st.size) || (v["mtime"] as? NSNumber)?.doubleValue != st.mtime || (DocsPy.st(db + "-wal")?.size ?? 0) > 0
    }
}

/// 开着同步时的后台线程。脏行、写出、读入、落库都在这一条线上依次做，彼此不会同时进行
final class SyncRunner: @unchecked Sendable {
    private let s: CoreSync, startup: Bool
    private let cond = NSCondition()
    private var stopping = false, read = false, land = false, flush = false
    private var choice: Bool?
    private struct Stop: Error {}
    init(_ s: CoreSync, startup: Bool) { self.s = s; self.startup = startup }

    func start() {
        let t = Thread { [self] in loop() }
        t.name = "reader-sync"
        t.qualityOfService = .utility
        t.start()
    }
    func poke(read r: Bool = false, land l: Bool = false, flush f: Bool = false) { cond.lock(); read = read || r; land = land || l; flush = flush || f; cond.signal(); cond.unlock() }
    func choose(local: Bool) { cond.lock(); choice = local; cond.signal(); cond.unlock() }
    func stop() { cond.lock(); stopping = true; cond.signal(); cond.unlock() }
    private func check() throws { cond.lock(); defer { cond.unlock() }; if stopping { throw Stop() } }

    private func loop() {
        let every = CoreSync.every
        // `holdWrite`：出错或目录不能用之后，这个时间之前不再写，免得照快类的 3 秒一直重试
        var nextRead = Date(), nextDirty = Date(), writeAt: Date?, holdWrite = Date.distantPast, writeAll = false
        // 每一步出错都记下来（同步页显示最近的一次），隔一会儿再试；停下的请求在批与批之间生效，叫停之后也不再开始新的一步：
        // 暂停之后马上继续的，状态又是 on，单看状态挡不住这一条旧线程。
        // 处理脏行出错只把它自己往后推，不连累读入与写出，也不每几秒记一次同样的错
        func step(dirty: Bool = false, _ body: () throws -> Void) -> Bool {
            do { try check(); try autoreleasepool { try body() }; return true }
            catch is Stop { return false }
            catch {
                // A detached worker must not overwrite a later session's status after reconnect.
                s.runLock.lock(); defer { s.runLock.unlock() }
                guard s.runner === self else { return false }
                SyncReport.shared(s.app).fail(error)
                if dirty { nextDirty = Date() + every.retry; return true }
                nextRead = max(nextRead, Date() + every.retry); holdWrite = Date() + every.retry; writeAt = holdWrite; return true
            }
        }
        if startup {
            guard step({ try s.startup(check) }) else { return }
            if (try? s.state()) != .on { return }          // 库被复制或搬了地方
        }
        while true {
            cond.lock()
            let wake = [nextRead, nextDirty, writeAt ?? .distantFuture].min()!
            while !stopping && !read && !land && !flush && choice == nil && Date() < wake { _ = cond.wait(until: wake) }
            if stopping { cond.unlock(); return }
            let wantRead = read, wantLand = land, wantFlush = flush, wantChoice = choice
            read = false; land = false; flush = false; choice = nil
            cond.unlock()
            if let local = wantChoice, !step({ try s.resolve(local: local) }) { return }
            // 等用户在全量核对的两种结果里选一种：只把脏行变成记录，不读、不写、不落库
            let asking = (try? SyncTables.ctl(s.db, "recheck")) == "ask"
            if Date() >= nextDirty {
                nextDirty = Date() + every.dirty
                // 不先写节流中的播放位置：位置是慢类，写出前由 `write` 一起处理
                if s.dirtyDue(), !step(dirty: true, { try s.processDirty(flush: false, check: check) }) { return }
            }
            if asking { writeAt = nil; nextRead = Date() + every.read; continue }
            if wantFlush { writeAt = max(holdWrite, Date()); writeAll = true }
            if wantLand, !step({ try s.landPending { _ in try check() } }) { return }
            if wantRead || Date() >= nextRead {
                nextRead = Date() + every.read
                guard step({
                    try s.receive { _ in try check() }
                    if s.ownRead, try SyncTables.ctl(s.db, "recheck") == "local" { try s.recheck(check) }
                    if s.ownRead { SyncReport.shared(s.app).fine() }
                }) else { return }
                s.app.sharedMedia.schedule(s.app)
                s.app.sharedAudio.retryIfNeeded(s.app)
                if s.behind { nextRead = min(nextRead, Date() + every.retry) }
            }
            // 写出照共用包给的间隔：有快类就 3 秒后合成一批，只有慢类就等最早到期的一项
            if let w = writeAt, Date() >= w {
                writeAt = nil
                var ready = true
                // 「立即写出」要的全部写，写成了才算数；出错或目录不能用时留到下次再试
                guard step({ let out = try s.write(all: writeAll); ready = out.map { $0.folder == .ready && $0.own.started && $0.own.missing.isEmpty || $0.snapshot } ?? false; writeAll = writeAll && !ready }) else { return }
                if !ready { holdWrite = Date() + every.retry; writeAt = holdWrite; continue }
            }
            // 出错或目录不能用而停写期间不必再算：要解码全部没写出的，目录不在时可能积了很多
            if Date() < holdWrite { continue }
            if let d = try? s.log().delay(now: SyncTime.now()) { writeAt = max(holdWrite, min(writeAt ?? .distantFuture, Date() + Double(max(0, d)) / 1000)) } else if writeAt.map({ $0 <= Date() }) ?? false { writeAt = nil }
        }
    }
}
