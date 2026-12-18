import Foundation
import ReaderSync

// 读入别的设备的记录（条文 7.6）。一轮：锁外读文件 → 先把脏行变成记录 → 分批并入并落库 → 锁外写批注文件、换朗读稿、发事件。
// 由后台线程定时调用（SyncRun），首次开启也用；持 `work`，与写出、处理脏行不同时进行。
extension CoreSync {
    /// 读入途中报告到了哪里：界面显示进度用；检查程序在这里模拟中途退出
    enum ReceiveStep { case batch(Int), file(String, written: Bool) }
    /// 每批从这么多条起，持锁超过这么久就把下一批减半
    static let receiveBatch = 200, holdLimit = 0.05

    /// 读一轮。回这一轮落过的文献与清单；目录现在不能用、或自己的目录读不全的，什么也不做
    @discardableResult
    func receive(progress: (ReceiveStep) throws -> Void = { _ in }) throws -> SyncChanges {
        work.lock(); defer { work.unlock() }
        guard try state() == .on else { return SyncChanges() }
        let got = try log().read()
        behind = got.folder != .ready || !got.own.missing.isEmpty || !(got.waiting + got.stale + got.failed).isEmpty
        ownRead = got.folder == .ready && got.own.missing.isEmpty
        SyncReport.shared(app).saw(got)
        guard got.folder == .ready, got.own.missing.isEmpty else { return SyncChanges() }
        try saveDevices(got.devices)
        var all = got.own.changed
        // 启动之后才发现库被还原过（或上次的后续处理没做完）：照条文 6.5 第 6 条做完再读别的设备的
        if got.own.restored { try afterRestore() }
        try processDirty()
        var at = 0, size = Self.receiveBatch
        while at < got.records.count {
            let batch = Array(got.records[at..<min(at + size, got.records.count)])
            try prepare(bodies: Set(try docIDs(of: batch)))
            try findCopies(batch)
            let out = Landing(), started = Date()
            var pass: SyncPass?
            let changes: SyncChanges = try docs.sync {
                // 批与批之间用户的改动先变成记录，时间用脏行的。节流中的位置先落库，触发器才记得到
                try docs.flushBeforeReceive()
                let c = try db.tx {
                    pass = try passDirty()
                    let c = try store.receive(batch)
                    try land(docs: c.docs, lists: c.lists, keys: c.keys, out)
                    return c
                }
                // 内存里的位置作废，否则会把落下的盖回去。在锁里做：放锁之后用户再点的位置是新的，不能丢
                docs.acceptedRemoteResets(out.resets)
                docs.forgetPositions(out.docs)
                return c
            }
            if Date().timeIntervalSince(started) > Self.holdLimit { size = max(1, size / 2) }
            all.add(changes)
            try finish(out, pass, progress)
            at += batch.count
            try progress(.batch(at))
            sched_yield()
        }
        try got.savePositions(to: store)
        try SyncTables.setCtl(db, "last_read", String(SyncTime.now()))
        // 被取代的文字过了保留期就删掉（条文 5.8），不然这张表只增不减
        try db.run("DELETE FROM sync_lost WHERE at<?", [SyncTime.now() - Self.lostKeep])
        all.add(try landPending(progress: progress))
        return all
    }
    /// 同步页列出的各台设备（条文 6.6、8.6）。`seen` 是本机第一次读到这一份 `at` 的时间：
    /// `at` 是那台设备的钟，比 `seen` 晚得多就是它的钟快了。云盘传得慢只会让 `at` 显得更早，不会误报
    private func saveDevices(_ list: [SyncDeviceInfo]) throws {
        guard !list.isEmpty else { return }
        let now = SyncTime.now()
        try db.tx {
            for i in list {
                try db.run("""
                    INSERT INTO sync_devices(d, name, kind, app, wrote, seen) VALUES(?,?,?,?,?,?) ON CONFLICT(d) DO UPDATE SET
                    name=excluded.name, kind=excluded.kind, app=excluded.app, seen=CASE WHEN sync_devices.wrote IS excluded.wrote THEN sync_devices.seen ELSE excluded.seen END, wrote=excluded.wrote
                    """, [i.d, i.name, i.kind, i.app, i.at, now])
            }
        }
    }

    /// 合并结果已收下而还没落库的，全部落一次：读入之后有当时读不到正文的、正在朗读的停下了、启动时批注文件没写完的，
    /// 首次开启的第 6 步也是它。回落过的
    @discardableResult
    func landPending(progress: (ReceiveStep) throws -> Void = { _ in }) throws -> SyncChanges {
        work.lock(); defer { work.unlock() }
        let want = try pendingWant(), alias = try SyncView(store).alias
        // 文献分批，每批的正文先在锁外读好
        var at = 0
        let first = want.docs.isEmpty ? [] : Array(want.docs[0..<min(Self.batchDocs, want.docs.count)])
        repeat {
            let part = at == 0 ? first : Array(want.docs[at..<min(at + Self.batchDocs, want.docs.count)])
            try prepare(bodies: Set(try rows(part.flatMap { alias.group(of: $0) }).compactMap { $0.str("id") }))
            let out = Landing()
            try self.docs.sync {
                try self.docs.flushBeforeReceive()
                try db.tx { try land(docs: part, lists: at == 0 ? want.lists : [], keys: at == 0 ? want.keys : [], out) }
                self.docs.acceptedRemoteResets(out.resets)
                self.docs.forgetPositions(out.docs)
            }
            try finish(out, nil, progress)
            at += part.count
        } while at < want.docs.count
        return want
    }
    /// 等着落的各项涉及哪些文献、清单与偏好、用量。
    /// 只在别的设备上的文献（本机没有行，也没有收起来过）名下的笔记、对话、批注、朗读语言与阅读范围要本机有了这一篇才落得下，
    /// 不必每一轮都去落：本机有了行（登记、放回）之后才会被列进来
    func pendingWant() throws -> SyncChanges {
        var docs: [String] = [], lists: [String] = [], keys: [SyncKey] = [], needRow: [[UInt8]: Bool] = [:]
        let alias = try SyncView(store).alias
        for i in try store.pending() {
            let k = i.record.key
            switch k.c {
            case "pref", "usage", "feed", "feeditem": keys.append(k)
            case "list", "log", "col": lists.append(i.owner)
            case "member": docs.append(i.owner); needRow[Self.key(alias.canon(i.owner))] = false; if let l = i.owner2 { lists.append(l) }
            default:
                docs.append(i.owner)
                let row = ["note", "ask", "pdfnote"].contains(k.c) || (k.c == "doc" && ["lang", "mode"].contains(k.f))
                needRow[Self.key(alias.canon(i.owner)), default: true] = needRow[Self.key(alias.canon(i.owner)), default: true] && row
            }
        }
        func unique(_ a: [String]) -> [String] { var seen: Set<[UInt8]> = []; return a.filter { seen.insert(Self.key($0)).inserted } }
        let removed = needRow.values.contains(true) ? removedIndex() : [:]
        let wanted = try unique(docs.map(alias.canon)).filter { u in
            guard needRow[Self.key(u)] == true else { return true }
            let group = alias.group(of: u)
            return try !rows(group).isEmpty || group.contains { removed[Self.key($0)] != nil } || libraryMatch(group) != nil
        }
        return SyncChanges(keys: keys, docs: wanted, lists: unique(lists))
    }

    /// 锁外善后，加上要在 `docs.sync` 里而不能在交易里做的：批注文件、换朗读稿与朗读规则、提交之后删的文件
    private func finish(_ out: Landing, _ pass: SyncPass?, _ progress: (ReceiveStep) throws -> Void) throws {
        if let pass { for (u, v) in pass.scopes { out.scope[u] = v }; if !pass.markUIDs.isEmpty { try docs.sync { try settleFiles(Array(pass.markUIDs.values)) } } }
        for path in out.unlink { unlink(path) }
        for dir in out.restored { try? FileManager.default.removeItem(atPath: dir) }
        let removed = CorePlaylists.shared(app)
        try docs.sync {
            for id in out.parked { docs.throttleDrop(id); try docs.forgetPlayhead(id); removed.onDocRemoved?(id) }
            try settleFiles(Array(out.marks.values), progress: progress)
            try settleFiles(Array(out.refresh.values), force: true, progress: progress)
            if !out.scope.isEmpty { try applyScopes(Array(out.scope.values), out) }
            if out.rules { try applyRules() }
        }
        forgetBodies(keep: [])
        guard out.any || pass?.listsChanged == true else { return }
        try docs.sync {
            if !out.lists.isEmpty || out.queue || pass?.listsChanged == true { try docs.playlistsChanged(docs.playlistsSyncQueue() || out.queue) }
            docs.onPublish?("sync", ["docs": out.docs.sorted { DocsPy.less($0, $1) }, "lists": out.lists.sorted { DocsPy.less($0, $1) },
                                     "marks": out.marks.values.sorted { DocsPy.less($0, $1) }, "prefs": out.prefs.sorted()])
        }
    }

    /// 锁外：这一批里第一次读到的 `pdf:`（带 `doc.info.bytes`），本机没有登记过的，在书库里找字节数相同、指纹相同的 PDF（条文 3.3）。
    /// 算指纹费时，所以不在锁里做；书库不在时什么也找不到，照常合并
    private func findCopies(_ batch: [SyncRecord]) throws {
        libraryCopies = [:]
        var library: LibraryPDFs?
        for r in batch where r.key.c == "doc" && r.key.field == "info" && SyncID.kind(r.key.k) == .pdf {
            guard let size = r.val["bytes"]?.int, try db.val("SELECT 1 FROM sync_docs WHERE uid=?", [r.key.k]) == nil else { continue }
            if library == nil { library = LibraryPDFs(files.lib.papersDir) }
            if let p = library?.match(size: size, hash: String(r.key.k.dropFirst(4))) { libraryCopies[r.key.k] = p }
        }
    }

    /// 一批记录涉及哪几篇文档：落库时要它们的正文（位置、锚点、听过的范围、章节标注）
    private func docIDs(of batch: [SyncRecord]) throws -> [String] {
        let alias = try SyncView(store).alias
        var uids: Set<[UInt8]> = []
        for r in batch {
            let k = r.key
            switch k.c {
            case "doc", "read", "pos", "heard": uids.insert(Self.key(k.k))
            case "note", "ask": if let d = try r.val["doc"]?.string ?? store.item(k)?.owner { uids.insert(Self.key(d)) }
            case "member": uids.insert(Self.key(k.tail))
            default: break
            }
        }
        let all = uids.flatMap { alias.group(of: String(decoding: $0, as: UTF8.self)) }
        return all.isEmpty ? [] : try rows(all).compactMap { $0.str("id") }
    }

    // ---------- 首次开启的第 4、6 步（条文 7.7）----------
    /// 第 4 步：同步目录里已有的全部记录读进来，先不落库。本机有与已合并的某份清单分组、名称都相同而编号不同的，
    /// 把本机这份的编号改成已有的那个，第 5 步才编到同一份清单名下（D14）
    func readExisting() throws {
        let got = try log().read()
        guard got.folder == .ready || got.folder == .notStarted || got.folder == .noFolder else { throw Refused(why: "同步目录现在不能用：\(got.folder)") }
        guard got.own.missing.isEmpty else { throw Refused(why: "自己的设备目录还没有下载") }
        for part in stride(from: 0, to: got.records.count, by: Self.receiveBatch) {
            try db.tx { _ = try store.receive(Array(got.records[part..<min(part + Self.receiveBatch, got.records.count)])) }
        }
        try got.savePositions(to: store)
        try docs.sync { try db.tx { try SyncTables.applying(db) { try joinSameLists() } } }
    }
    func joinSameLists() throws {
        let view = try SyncView(store)
        func name(_ group: String, _ title: String) -> [UInt8] { Self.key(group + "\u{0}" + title) }
        var known: [[UInt8]: String] = [:]
        for l in try SyncMerge.lists(in: view) {
            // An equal display name alone does not identify the same research.
            // Distinct projects can have independent notes, reviews and topic IDs.
            guard (l.field("kind")?["v"]?.string ?? "list") == "list",
                  l.field("note") == nil, l.field("review") == nil, l.field("rule") == nil,
                  l.attrs.isEmpty, let v = l.field("name") else { continue }
            let title = v["title"]?.string ?? v["name"]?.string ?? "", key = name(v["group"]?.string ?? "", title)
            if known[key].map({ DocsPy.less(l.id, $0) }) ?? true { known[key] = l.id }
        }
        for row in try db.all("SELECT * FROM playlists ORDER BY created_at, id") {
            let id = row.str("id") ?? "", n = try docs.playlistNameParts(row)
            guard let to = known[name(n["group"] as? String ?? "", n["title"] as? String ?? "")], !DocsPy.same(to, id),
                  try db.val("SELECT 1 FROM playlists WHERE id=?", [to]) == nil,
                  try db.val("SELECT 1 FROM collections WHERE playlist_id=? AND (kind<>'list' OR note IS NOT NULL OR rule IS NOT NULL OR attrs IS NOT NULL)", [id]) == nil,
                  try db.val("SELECT 1 FROM collection_reviews WHERE playlist_id=?", [id]) == nil,
                  try db.val("SELECT 1 FROM collection_columns WHERE playlist_id=?", [id]) == nil,
                  // 说明页的编号由清单编号算出，改了就对不上；有说明页的不并
                  try db.val("SELECT 1 FROM meta WHERE key=?", ["colldoc:" + CoreCollections.docId(for: id)]) == nil else { continue }
            for (table, col) in [("playlists", "id"), ("playlist_items", "playlist_id"), ("collections", "playlist_id"), ("collection_papers", "playlist_id"),
                                 ("collection_reviews", "playlist_id"), ("collection_columns", "playlist_id")] {
                try db.run("UPDATE \(table) SET \(col)=? WHERE \(col)=?", [to, id])
            }
            try db.run("UPDATE meta SET key=? WHERE key=?", ["plname:" + to, "plname:" + id])
            try db.run("UPDATE OR REPLACE sync_dirty SET a=? WHERE c IN ('playlists', 'playlist_items', 'collection_papers', 'playlist_pos') AND a=?", [to, id])
        }
    }
    /// 第 6 步：先处理脏行，再把读进来的、几行的值不同而归并成一个的，全部落一次
    func landExisting() throws {
        try processDirty()
        try landPending()
        // 目录里有这台电脑以前的设备目录（还原到开启之前的备份，条文 4.3）：第 4 步读回来时发现库被还原，这里把后续处理做完。
        // 脏行与落库照上面两句；用量补到读回来的数，再清掉标记
        if try store.counter(.restored) != 0 { try restoreUsage(); try log().doneRestoring() }
        // 同一个 uid 在本机有几行、各行的值不同，归并成一个之后各行要一致：合并结果可能本来就是其中一行的值，那不算等着落的
        let many = try db.all("SELECT uid FROM sync_docs GROUP BY uid HAVING COUNT(*)>1").compactMap { $0.str("uid") }
        for uid in many {
            try prepare(bodies: Set(try rows([uid]).compactMap { $0.str("id") }))
            try docs.sync {
                try db.tx { _ = try settle(uid, .all, merged: true) }
                try settleFiles([uid])
            }
            forgetBodies(keep: [])
        }
        try docs.sync { try docs.playlistsChanged(docs.playlistsSyncQueue()) }
    }
}
