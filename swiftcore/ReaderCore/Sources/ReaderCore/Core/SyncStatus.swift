import Foundation
import ReaderSync

// 同步页要的数据（条文 8.6）与同步页上的几个动作：被取代或随删除不见的文字（5.8）、写不出去的登记项（4.6）。
// 接口在 RoutesSync.swift；回应的写法见 README 的同步一节。

/// 同步页要显示、而不在数据库里的：开启或继续做到哪一步、最近一次出错、最近一轮看到的目录与下载情形、等正文的脏行数。
/// 一个库一份，只在内存里。没开启过同步的库只在有人问状态或开启时才建，不起线程、不碰数据库
final class SyncReport: @unchecked Sendable {
    enum Job: String { case enable, resume }
    private let lock = NSLock()
    private var job: Job?, step = CoreSync.Step.backup, items = 0
    private var error: (message: String, at: Int64)?
    private var folder: SyncLog.Folder?, ownMissing = 0
    private var waiting: [SyncLog.FileName] = [], stale: [SyncLog.FileName] = []
    private var rows = 0

    private static let regLock = NSLock()
    private static var instances: [ObjectIdentifier: SyncReport] = [:]
    static func shared(_ app: CoreApp) -> SyncReport {
        regLock.lock(); defer { regLock.unlock() }
        if let r = instances[ObjectIdentifier(app)] { return r }
        let r = SyncReport()
        instances[ObjectIdentifier(app)] = r
        return r
    }
    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    // ---------- 开启与继续 ----------
    /// 要做一阵（备份、读入、写出）的放到后台线程，接口马上回；同一个库一次只做一件
    func begin(_ kind: Job, _ body: @escaping () throws -> Void) throws {
        lock.lock()
        if let j = job { lock.unlock(); throw Self.busyError(j) }
        job = kind; step = .backup; items = 0; error = nil
        lock.unlock()
        let t = Thread { [self] in
            do { try body() } catch { fail(error) }
            locked { job = nil }
        }
        t.name = "reader-sync-job"
        t.qualityOfService = .utility
        t.start()
    }
    var busy: Job? { locked { job } }
    /// 开启或继续正在后台做时，其余写操作回这个错误
    func idle() throws { if let j = busy { throw Self.busyError(j) } }
    private static func busyError(_ j: Job) -> ApiError { ApiError(409, j == .enable ? "正在开启同步，请稍后再试" : "正在继续同步，请稍后再试") }
    /// 首次开启的进度。各步做完时报 `(这一步, 0)`，前两步报 `(这一步, 1)`；编记录那一步途中报做了几篇
    func progress(_ s: CoreSync.Step, _ n: Int) {
        locked {
            if s == .adopt && n > 0 { step = s; items = n }
            else { step = CoreSync.Step(rawValue: s.rawValue + 1) ?? s; items = 0 }
        }
    }

    // ---------- 出错与目录 ----------
    // 系统错误可能含私人文件路径；界面只提供可操作的说明。
    static func failureText(_ e: Error) -> String {
        if let reason = e as? CoreSync.Refused { return reason.why }
        let err = e as NSError
        switch (err.domain, err.code) {
        case (NSCocoaErrorDomain, NSFileReadNoPermissionError), (NSCocoaErrorDomain, NSFileWriteNoPermissionError),
             (NSPOSIXErrorDomain, Int(EACCES)), (NSPOSIXErrorDomain, Int(EPERM)):
            return "无法访问同步文件夹，请在系统设置中检查文件夹访问权限。"
        case (NSCocoaErrorDomain, NSFileWriteOutOfSpaceError), (NSPOSIXErrorDomain, Int(ENOSPC)):
            return "存储空间不足，请检查本机和 iCloud 的可用空间后重试。"
        case (NSCocoaErrorDomain, NSFileReadNoSuchFileError), (NSCocoaErrorDomain, NSFileNoSuchFileError), (NSPOSIXErrorDomain, Int(ENOENT)):
            return "暂时找不到同步文件，请确认文件夹仍在原处，并等待 iCloud 下载完成。"
        case (NSURLErrorDomain, _):
            return "暂时无法连接，请检查网络后再次同步。"
        default:
            if e is SyncCodecError { return "无法读取同步记录，请更新各设备的应用后重新核对。" }
            return "同步未能完成。请检查同步文件夹是否可用，再点「立即同步」。若问题持续，请重新核对。"
        }
    }
    func fail(_ e: Error) {
        NSLog("ReaderCore：同步出错，稍后再试：%@", "\(e)")
        locked { error = (Self.failureText(e), SyncTime.now()) }
    }
    /// 读全了一轮：之前的错已经过去
    func fine() { locked { error = nil } }
    func saw(_ r: SyncLog.ReadResult) {
        locked { folder = r.folder; ownMissing = r.own.missing.count; waiting = r.waiting; stale = r.stale }
    }
    func saw(_ f: SyncLog.Folder, own missing: [String]) { locked { folder = f; ownMissing = missing.count } }
    var waitingRows: Int { get { locked { rows } } set { locked { rows = newValue } } }

    /// 状态里不依赖数据库的几项
    func json(_ names: [String: String]) -> [String: Any] {
        locked {
            var out: [String: Any] = ["job": job.map { ["kind": $0.rawValue, "step": step.rawValue, "steps": CoreSync.Step.allCases.count, "name": step.name, "items": items] as [String: Any] } ?? NSNull(),
                                      "error": error.map { ["message": $0.message, "at": $0.at] as [String: Any] } ?? NSNull(),
                                      "folder_state": folder.map(Self.name) ?? NSNull()]
            // 按设备分列；整个设备目录都没下载的记成一个文件
            var by: [String: (files: Int, stale: Int)] = [:]
            for f in waiting { by[f.device, default: (0, 0)].files += 1 }
            for f in stale { by[f.device, default: (0, 0)].stale += 1 }
            out["downloading"] = ["files": waiting.count, "stale": stale.count, "own": ownMissing,
                                  "devices": by.keys.sorted().map { ["d": $0, "name": names[$0] ?? "", "files": by[$0]!.files, "stale": by[$0]!.stale] }] as [String: Any]
            return out
        }
    }
    static func name(_ f: SyncLog.Folder) -> String {
        switch f {
        case .ready: return "ready"
        case .noFolder: return "no_folder"
        case .notStarted: return "not_started"
        case .waiting: return "waiting"
        case .damaged: return "damaged"
        case .newer: return "newer"
        }
    }
}

extension CoreSync {
    // ---------- 状态 ----------
    /// `GET sync/status`。没开启过的库不碰数据库：没有表可看
    static func status(_ app: CoreApp) throws -> [String: Any] {
        let report = SyncReport.shared(app), dev = PreviewServices.nextBundle || devInstance(app)
        let can: [String: Any] = ["allowed": dev || missing.isEmpty, "missing": dev ? [] : missing, "needs_folder": dev, "folder": defaultFolder(app)?.path ?? NSNull()]
        guard let s = app.sync, let st = try s.state() else {
            var out = report.json([:])
            out["state"] = report.busy == .enable ? State.enabling.rawValue : "off"
            out["enabled"] = report.busy == .enable
            out["can_enable"] = can
            return out
        }
        return try s.status(st, can, report)
    }
    private func status(_ st: State, _ can: [String: Any], _ report: SyncReport) throws -> [String: Any] {
        func num(_ k: String) throws -> Any { try SyncTables.ctl(db, k).flatMap { Int64($0) } ?? NSNull() }
        func count(_ sql: String, _ args: [Any?] = []) throws -> Int64 { try db.val(sql, args) as? Int64 ?? 0 }
        let now = SyncTime.now(), me = try Self.device(db)
        // 各台设备：本机在最前，其余按上次写出的时间
        var devices: [[String: Any]] = [["d": me, "name": Self.machineName, "kind": "mac", "app": Self.version, "me": true]]
        var names: [String: String] = [:]
        for r in try db.all("SELECT * FROM sync_devices ORDER BY wrote DESC, d") {
            let d = r.str("d") ?? "", wrote = r["wrote"] as? Int64 ?? 0, seen = r["seen"] as? Int64 ?? 0
            names[d] = r.str("name") ?? ""
            // 那台设备的钟比本机快 10 分钟以上（条文 8.6）。只提示，不丢弃、不修正
            let ahead = wrote - seen > 600_000 ? (wrote - seen) / 60_000 : 0
            devices.append(["d": d, "name": r.str("name") ?? "", "kind": r.str("kind") ?? "", "app": r.str("app") ?? "", "wrote": wrote, "seen": seen,
                            "hidden": r.int("hidden") == 1, "ahead_minutes": ahead, "me": false])
        }
        var out = report.json(names)
        let folder = try SyncTables.ctl(db, "folder"), recheck = try SyncTables.ctl(db, "recheck")
        out["state"] = st.rawValue
        out["audio_enabled"] = try SyncTables.ctl(db, "audio_enabled") == "1"
        out["audio_stats"] = app.sharedAudio.stats()
        out["products_enabled"] = try SyncTables.ctl(db, "products_enabled") == "1"
        out["products_stats"] = app.sharedMedia.stats()
        out["enabled"] = st != .removed
        out["can_enable"] = can
        out["device"] = me
        out["folder"] = folder ?? NSNull()
        // 不在 iCloud Drive 里的目录也能用，只是手机看不到（条文 6.1）
        out["icloud"] = folder.map(Self.inICloud) ?? false
        out["last_write"] = try num("last_write")
        out["last_read"] = try num("last_read")
        out["recheck"] = recheck ?? NSNull()
        out["rechecked"] = try Self.rechecked(SyncTables.ctl(db, "rechecked")) ?? NSNull()
        out["devices"] = devices
        let removed = docs.dataPath("sync-removed")
        out["counts"] = [
            "dirty": try count("SELECT COUNT(*) FROM sync_dirty"),
            "waiting_rows": report.waitingRows,
            "pending": try count("SELECT COUNT(*) FROM sync_items WHERE applied=0"),
            "held": try count("SELECT COUNT(*) FROM sync_held"),
            "lost": try count("SELECT COUNT(*) FROM sync_lost WHERE at>=?", [now - Self.lostKeep]),
            "bad": try count("SELECT COALESCE(SUM(bad), 0) FROM sync_files"),
            "newer": try count("SELECT COALESCE(SUM(newer), 0) FROM sync_files"),
            // 照条文 3.5 没对上、留在原来段号的高亮
            "unmatched": try count("SELECT COUNT(*) FROM notes WHERE deleted_at IS NULL AND json_valid(anchor) AND json_extract(anchor, '$.moved')='lost'"),
            // 在别的设备上、本机还没有原件的文献（条文 3.3）。按原始 uid 数，写过别名的不算
            "elsewhere": try count("""
                SELECT COUNT(*) FROM sync_items i WHERE i.c='doc' AND i.f='info' AND (i.k GLOB 'pdf:*' OR i.k GLOB 'text:*')
                AND NOT EXISTS (SELECT 1 FROM sync_docs s WHERE s.uid=i.k)
                AND NOT EXISTS (SELECT 1 FROM sync_items a WHERE a.c='alias' AND a.k=i.k)
                AND NOT EXISTS (SELECT 1 FROM sync_items x WHERE x.c='doc' AND x.k=i.k AND x.f='is' AND json_extract(x.val, '$.on')=0)
                """),
            "removed_bytes": Self.bytes(removed),
        ] as [String: Any]
        out["notice"] = notice(st, recheck: recheck, out["folder_state"] as? String) ?? NSNull()
        return out
    }
    /// 被取代的文字留多久（条文 5.8）
    static let lostKeep: Int64 = 180 * 86_400_000
    private static func bytes(_ path: String) -> Int64 {
        guard let st = DocsPy.st(path) else { return 0 }
        return st.isDir ? (DocsPy.listDir(path) ?? []).reduce(0) { $0 + bytes(path + "/" + $1) } : Int64(st.size)
    }
    /// `sync_ctl.rechecked` 的几种写法（SyncRecheck）换成界面用的样子
    private static func rechecked(_ v: String?) -> [String: Any]? {
        guard let parts = v?.split(separator: " ").map(String.init), let at = parts.last.flatMap({ Int64($0) }) else { return nil }
        // 数目：新写的记录、改动的业务行、其中补回的行（早先的写法没有这一项）
        func counts(_ n: ArraySlice<String>, _ result: String) -> [String: Any] {
            let k = n.dropLast().map { Int($0) ?? 0 }
            return ["result": result, "records": k.first ?? 0, "rows": k.dropFirst().first ?? 0, "restored": k.dropFirst(2).first ?? 0, "at": at]
        }
        switch parts.first {
        case "ask": return counts(parts.dropFirst(), "ask")
        case "merged": return ["result": "merged", "records": Int(parts[1]) ?? 0, "at": at]
        case "local": return ["result": "local", "at": at]
        default: return counts(parts[...], "done")
        }
    }
    /// 同步停着或做不成时给用户看的一句话，最要紧的一种
    private func notice(_ st: State, recheck: String?, _ folder: String?) -> String? {
        switch st {
        case .moved: return "这个库是从别处复制来的，或者数据目录搬了地方，同步已经停下。重新开启会换一个设备编号，没写出的改动照原来的时间写出"
        case .removed: return nil
        case .enabling: return "开启还没有做完，再开启一次会从没做完的那一步接着做"
        case .paused: return "同步已暂停：改动照常记下，继续之后写出"
        case .on: break
        }
        if recheck == "ask" { return "全量核对发现的不同超过 \(Self.recheckLimit) 处，已经停下：请选以本机为准还是以合并结果为准。选之前不读入、不写出" }
        switch folder {
        case "no_folder": return "同步目录现在不在（云盘没有挂上或目录被移走），改动先留在本机"
        case "waiting": return "同步目录里的 format.json 还在下载"
        case "damaged": return "同步目录里的 format.json 读不懂，没有读写。请检查这个目录"
        case "newer": return "同步目录由更新版本的程序建立，请先更新本程序"
        default: return nil
        }
    }

    // ---------- 被取代或随删除不见的文字（条文 5.8）----------
    /// 一个登记项在本机是哪一篇文献或哪一份清单，同步页据此显示
    private func place(_ c: String, _ k: String) throws -> [String: Any] {
        func doc(_ id: String?) throws -> [String: Any] {
            guard let id, let r = try docs.get(id) else { return [:] }
            return ["doc": id, "title": r.str("title") ?? ""]
        }
        func uid(_ u: String) throws -> [String: Any] { try doc(rows(SyncView(store).alias.group(of: u)).first?.str("id")) }
        switch c {
        case "note": return try doc(db.val("SELECT doc_id FROM notes WHERE id=?", [k]) as? String)
        case "ask": return try doc(db.val("SELECT doc_id FROM ask_turns WHERE id=?", [k]) as? String)
        case "pdfnote": return try markOwner(k).map(uid) ?? [:]
        case "list", "member", "log", "col":
            let id = SyncKey(c, k, "").listID
            return ["list": id, "name": try db.val("SELECT name FROM playlists WHERE id=?", [id]) as? String ?? ""]
        case "alias", "pref", "usage": return [:]
        default: return try uid(k)
        }
    }
    private func markOwner(_ id: String) throws -> String? {
        try db.val("SELECT owner FROM sync_items WHERE c='pdfnote' AND k=? AND f='made'", [id]) as? String
    }

    /// `GET sync/lost`：近 180 天的，新的在前
    func lostItems() throws -> [[String: Any]] {
        var names: [String: String] = [:]
        for r in try db.all("SELECT d, name FROM sync_devices") { names[r.str("d") ?? ""] = r.str("name") }
        names[try Self.device(db)] = Self.machineName
        return try db.all("SELECT * FROM sync_lost WHERE at>=? ORDER BY at DESC, c, k, f, t, d", [SyncTime.now() - Self.lostKeep]).map { r in
            let c = r.str("c") ?? "", k = r.str("k") ?? "", d = r.str("d") ?? ""
            var o: [String: Any] = ["c": c, "k": k, "f": r.str("f") ?? "", "t": r["t"] as? Int64 ?? 0, "d": d, "device": names[d] ?? "", "why": r.str("why") ?? "",
                                    "at": r["at"] as? Int64 ?? 0, "text": (try? SyncCodec.object(r.str("val") ?? ""))?["text"]?.string ?? "",
                                    "restorable": c == "note" || c == "pdfnote"]
            o.merge(try place(c, k)) { a, _ in a }
            return o
        }
    }
    /// 用一段不见了的文字覆盖现在的版本（条文 5.8）。照用户在本机改了一次来做：经原来改笔记、改批注的路径，由触发器与脏行写成新的记录。
    /// 笔记已删的先恢复；批注已经不在的不能覆盖。主题说明是第二批，本机不落，只能复制
    func restoreLost(_ key: SyncKey, t: Int64, d: String) throws -> [String: Any] {
        guard let row = try db.one("SELECT val FROM sync_lost WHERE c=? AND k=? AND f=? AND t=? AND d=?", [key.c, key.k, key.f, t, d]),
              let text = try SyncCodec.object(row.str("val") ?? "")["text"]?.string else { throw ApiError(404, "没有这一段不见了的文字") }
        // 送回现在已落下的那一条：写的人看过它，覆盖之后它不再算落败的文字
        func seen(_ k: SyncKey) throws -> Any { try store.landed(k).map { [NSNumber(value: $0.t), $0.d] as [Any] } ?? NSNull() }
        switch key.c {
        case "note":
            guard let r = try db.one("SELECT doc_id, deleted_at FROM notes WHERE id=?", [key.k]), let doc = r.str("doc_id") else { throw ApiError(409, "这则笔记在本机已经不在了，只能复制文字") }
            let notes = NotesStore(app)
            if r["deleted_at"] is String { _ = try notes.restore(doc, key.k) }
            _ = try notes.edit(doc, key.k, ["text": text, "base": try seen(SyncKey("note", key.k, "text"))])
            return ["ok": true, "doc": doc]
        case "pdfnote":
            guard let owner = try markOwner(key.k) else { throw ApiError(409, "这条批注在本机已经不在了，只能复制文字") }
            let group = try SyncView(store).alias.group(of: owner), doc = try rows(group).first?.str("id")
            guard doc != nil || SyncID.kind(owner) == .paper else { throw ApiError(409, "这篇文献在本机还没有，只能复制文字") }
            return try docs.sync {
                let file = try doc.map { try files.docAnnotations($0) } ?? .obj(try files.annotations(Self.folder(owner)))
                var marks = file.get("highlights").array ?? []
                guard let i = marks.firstIndex(where: { DocsPy.same($0.get("id").string ?? "", key.k) }), case .obj(var m) = marks[i] else {
                    throw ApiError(409, "这条批注在本机已经不在了，只能复制文字")
                }
                m.removeAll { DocsPy.same($0.0, "note") }
                marks[i] = .obj(m + [("note", .str(text))])
                // 整份送回、各条都带着现在的版本：哪一条都不会被当成删除
                let base = try markBase(.arr(marks))
                if let doc { _ = try files.saveDocAnnotations(doc, .arr(marks), base: base) } else { _ = try files.saveAnnotations(Self.folder(owner), .arr(marks), base: base) }
                return ["ok": true, "doc": doc ?? NSNull()]
            }
        default: throw ApiError(409, "这一类文字本机还不同步，只能复制")
        }
    }

    // ---------- 写不出去的（条文 4.6）----------
    /// `GET sync/held`。`other`：合并结果里有没有这一条（同一则笔记、同一篇文献等），有才能选「采用另一端的版本」。
    /// 只看同一个字段不够：笔记的文字没改过时在 `made` 里
    func heldItems() throws -> [[String: Any]] {
        try db.all("SELECT h.c, h.k, h.f, EXISTS (SELECT 1 FROM sync_items i WHERE i.c=h.c AND i.k=h.k) AS other FROM sync_held h ORDER BY h.c, h.k, h.f").map { r in
            let c = r.str("c") ?? "", k = r.str("k") ?? ""
            var o: [String: Any] = ["c": c, "k": k, "f": r.str("f") ?? "", "other": r.int("other") == 1]
            o.merge(try place(c, k)) { a, _ in a }
            return o
        }
    }
    /// 采用另一端的版本：去掉标记，同一条的各项都改成等着落，由后台线程照合并结果落下，所属的文献或清单由此照投影重写。
    /// 本机以前写下而还没写出的，这时照常写出。不在请求线程上落库：后台线程可能正在读入，要等它做完
    func useOther(_ key: SyncKey) throws {
        try db.tx {
            guard try store.held(key) else { throw ApiError(404, "这一项没有标为写不出去") }
            guard try db.val("SELECT 1 FROM sync_items WHERE c=? AND k=?", [key.c, key.k]) != nil else { throw ApiError(409, "合并结果里没有这一条。把本机的内容改小，就能照常写出") }
            try store.setHeld(key, false)
            try db.run("UPDATE sync_items SET applied=0, lt=t, ld=d, lval=val WHERE c=? AND k=? AND applied=1", [key.c, key.k])
        }
        // 没有后台线程（检查程序按步调用）时当场落
        if running { landSoon() } else { try landPending() }
    }
}
