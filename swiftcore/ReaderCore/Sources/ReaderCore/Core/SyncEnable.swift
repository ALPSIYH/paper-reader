import CryptoKit
import Foundation
import ReaderSync

// 第一次开启（条文 7.7）。每做完一步把步号存进 sync_ctl.step；中途失败或退出，再调用一次就从没做完的那一步接着做，每一步重复做结果相同。
//
// 正式实例要等条文 7.9 的前置改动全部做完才能开启（`prerequisites`）：写出去的记录不再更改，所以本机的数据要先合乎记录的格式
// （例如段落序号都是标准序号）。开发实例照常可开，供检查与界面调试，只许用 iCloud 以外的目录，数据目录也不能是正式的那一个。
extension CoreSync {
    enum Step: Int, CaseIterable {
        case backup = 1, tables, tidy, read, adopt, land, write
        /// 同步页显示的名称
        var name: String { ["备份", "建表", "登记文献、整理批注编号", "读入已有的记录", "把本机数据编成记录", "落库", "写文件"][rawValue - 1] }
    }
    /// 不能开启或继续。`missing`：正式实例还缺的前置改动
    struct Refused: LocalizedError { let why: String; var missing: [String] = []; var errorDescription: String? { why } }

    /// 条文 7.9 的前置改动，要内核与界面一起做完。正式实例在全部做完之前不能开启：做完一项，把那一项的 `done` 改成 true。
    /// 第 6 项早先做完，不列；现在全部做完。这里是唯一的条件，没有别的开关
    static let prerequisites: [(item: Int, what: String, done: Bool)] = [
        (1, "笔记锚点与朗读位置换成标准段落序号（条文 3.4）", true),
        (2, "界面保存 PDF 批注时送 base（条文 7.4）", true),
        (3, "文献并进书库时旗标、等级、批注与速读稿跟着换编号（条文 3.3）", true),
        (4, "书库换稿之后高亮照新稿对位（条文 3.5）", true),
        (5, "语速由界面搬进偏好 rate（条文 2.4）", true),
        (7, "主题页手工加入的文献按加入时间与书库编号排（条文 5.9）", true),
        (8, "每日备份补上主题、项目、订阅与用量各表", true),
    ]
    /// 正式实例开启之前还缺的几项；全部做完时为空
    static var missing: [String] { prerequisites.filter { !$0.done }.map { "第 \($0.item) 项：\($0.what)" } }
    /// 开发实例：两处开发标记都成立，数据目录也不是正式的那一个。开发标记可以由环境变量打开，用正式数据目录时照正式实例算
    static func devInstance(_ app: CoreApp) -> Bool {
        app.dev && CoreDocs.shared(app).dev && !homes.contains { sameFile(app.dataDir.path, $0 + "/Library/Application Support/論文朗讀器") }
    }
    /// 用户的主目录：账户里登记的与环境变量 HOME（两者可能不同）都算
    private static var homes: [String] {
        var out = [DocsPy.expandUser("~")]
        if let pw = getpwuid(getuid()), let d = pw.pointee.pw_dir { out.append(String(cString: d)) }
        return out
    }
    /// 同一个文件或目录：比设备号与 inode。写法不同（大小写、Unicode 的两种写法、符号链接、/System/Volumes/Data 下的另一条路径）也认得出
    static func sameFile(_ a: String, _ b: String) -> Bool {
        var x = stat(), y = stat()
        return stat(a, &x) == 0 && stat(b, &y) == 0 && x.st_dev == y.st_dev && x.st_ino == y.st_ino
    }
    /// 在不在 iCloud Drive 里：路径上某一级是用户的 ~/Library/Mobile Documents，或名字就是它（还没建的目录往上找已有的一级）
    static func inICloud(_ path: String) -> Bool {
        let icloud = homes.map { $0 + "/Library/Mobile Documents" }
        var p = (try? DocsPy.realPath(path)) ?? path
        if p.split(separator: "/").contains(where: { $0.lowercased() == "mobile documents" }) { return true }
        while p.count > 1 {
            if icloud.contains(where: { sameFile(p, $0) }) { return true }
            p = DocsPy.dirname(p)
        }
        return false
    }
    /// 正式实例没给目录时用的：书库根目录真实路径的上一级下的「文献阅读器同步」（条文 6.1）。开发实例必须自己给，回 nil
    static func defaultFolder(_ app: CoreApp) -> URL? {
        guard !PreviewServices.nextBundle, !devInstance(app), let root = try? DocsPy.realPath(CoreFiles.shared(app).lib.root) else { return nil }
        return URL(fileURLWithPath: DocsPy.dirname(root)).appendingPathComponent("文献阅读器同步")
    }

    /// `progress`：每做完一批报一次（第几步、这一步做了几项），界面显示进度用；抛错就停在这里
    @discardableResult
    static func enable(_ app: CoreApp, folder: URL, confirmation: String? = nil, expected: String? = nil, progress: (Step, Int) throws -> Void = { _, _ in }) throws -> CoreSync {
        let target = try allowed(app, folder, confirmation: confirmation, expected: expected)
        if PreviewServices.previewBundle && !PreviewServices.nextBundle { try PreviewSync.prepare(folder) }
        let db = app.db
        if target != nil, let state = try app.sync?.state(), state == .removed || state == .moved {
            // 每次重连都可能合入别处积累的记录。先留本机快照，再接触对方的同步日志。
            try check(app)
            CoreDocs.shared(app).throttleFlush()
            try backup(app)
        }
        let identity = try target?.prepare()
        if try !SyncTables.exists(db) {
            try check(app)
            CoreDocs.shared(app).throttleFlush()
            try backup(app)
            try progress(.backup, 1)
            let host = try host(app), device = try known(folder, host: host) ?? SyncID.newDevice(.mac)
            try CoreDocs.shared(app).sync {
                try db.tx {
                    try SyncTables.create(db)
                    for (k, v) in [("state", "enabling"), ("device", device), ("host", host), ("folder", folder.path), ("app", version), ("known", SyncCatalog.current.known.joined(separator: " ")),
                                   ("step", String(Step.tables.rawValue))] { try SyncTables.setCtl(db, k, v) }
                    if let identity { try SyncTables.setCtl(db, NextSyncDestination.consentKey, identity) }
                    try SyncTables.addTriggers(db)
                }
                app.sync = CoreSync(app)          // 提交之后、放锁之前：提交不成就不算开启，别的线程也没有机会在中间写入
            }
            try progress(.tables, 1)
        }
        guard let sync = app.sync else { throw Refused(why: "同步的表在，触发器没有建起来") }
        // 移除之后、或库被复制、搬了地方之后再开启，不走首次开启（条文 7.8）
        if let s = try sync.state(), s == .removed || s == .moved { try sync.reopen(folder, identity: identity); return sync }
        guard try sync.state() == .enabling else { return sync }
        guard try SyncTables.ctl(db, "folder") == folder.path else { throw Refused(why: "上次开启到一半用的是另一个目录") }
        try sync.resume(progress)
        sync.run(startup: false)
        return sync
    }
    private func resume(_ progress: (Step, Int) throws -> Void) throws {
        work.lock(); defer { work.unlock() }
        for step in Step.allCases where step.rawValue > (Int(try SyncTables.ctl(db, "step") ?? "") ?? 0) {
            switch step {
            case .backup, .tables: break
            case .tidy: try register(adopting: false); try tidyMarks()
            case .read: try readExisting()
            case .adopt: try adoptAll { try progress(.adopt, $0) }
            case .land: try processDirty(); try landExisting()
            case .write: try writeFirst()
            }
            try SyncTables.setCtl(db, "step", String(step.rawValue))
            try progress(step, 0)
        }
        try db.tx { try SyncTables.setCtl(db, "state", "on"); try SyncTables.setCtl(db, "step", nil) }
    }

    // ---------- 开启之前 ----------
    /// 能不能用这个目录开启，只看不改。接口在开启之前先问它，不能的当场回原因
    @discardableResult
    static func allowed(_ app: CoreApp, _ folder: URL, confirmation: String? = nil, expected: String? = nil) throws -> NextSyncDestination? {
        if PreviewServices.nextBundle {
            let continuing = try app.sync?.state() == .enabling
            let target = try NextSyncDestination.inspect(folder, allowNew: !continuing)
            var previous: String?
            if continuing {
                guard try SyncTables.ctl(app.db, "host") == host(app) else { throw Refused(why: "资料位置发生了变化，请先恢复到原位置。") }
                try NextSyncDestination.verify(folder, db: app.db)
                previous = target.identity
            }
            try target.authorize(confirmation: confirmation, expected: expected, previous: previous)
            return target
        }
        if PreviewServices.previewBundle { try PreviewSync.check(folder, allowNew: true) }
        guard devInstance(app) else {
            guard missing.isEmpty else { throw Refused(why: "条文 7.9 的前置改动还没有全部做完，现在不能开启同步", missing: missing) }
            return nil
        }
        guard !inICloud(folder.path) else { throw Refused(why: "开发实例不得使用 iCloud 里的同步目录") }
        return nil
    }
    /// 第一次开启之前的检查，只看不改
    static func check(_ app: CoreApp) throws {
        // 普通 PDF 文件夹作书库时没有 papers/<编号>/，书库编号是按路径算的，另一台设备对不上
        guard FolderLibrary.folder(app) == nil else { throw Refused(why: "书库是普通的 PDF 文件夹，不能开启同步") }
        let docs = CoreDocs.shared(app)
        func size(_ path: String) -> Int64 {
            guard let st = DocsPy.st(path) else { return 0 }
            return st.isDir ? (DocsPy.listDir(path) ?? []).reduce(0) { $0 + size(path + "/" + $1) } : st.size
        }
        let need = 2 * (size(app.db.path) + size(app.db.path + "-wal") + annotationFolders(docs).reduce(0) { $0 + size($1) })
        // 文件提供程序可能不返回“重要用途”的容量，尤其是首次挂载或离线时。
        // 回到同一卷的实际可用块数，取不到就停止，绝不省略备份。
        let capacity = try? app.dataDir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        let available: Int64
        if let value = capacity, value > 0 {
            available = value
        } else {
            var fs = statfs()
            guard statfs(app.dataDir.path, &fs) == 0, fs.f_bsize > 0 else {
                throw Refused(why: "无法确认本机存储空间，尚未开启同步。请确认数据文件夹可访问。")
            }
            let (bytes, overflow) = UInt64(fs.f_bavail).multipliedReportingOverflow(by: UInt64(fs.f_bsize))
            guard !overflow else { throw Refused(why: "无法确认备份所需空间，请稍后再试。") }
            available = Int64(clamping: bytes)
        }
        let mib: Int64 = 1 << 20
        guard available >= need else { throw Refused(why: "本机空间不足。备份需要 \((need + mib - 1) / mib) MB，当前可用 \(available / mib) MB。") }
    }
    private static func annotationFolders(_ docs: CoreDocs) -> [String] { [docs.dataPath("annotations"), docs.dataPath("paperlib", "annotations")] }

    // 第 1 步。另开一个只读连接：内核的连接只有一个，VACUUM 会一直占着它的锁，也不能在交易里做
    private static func backup(_ app: CoreApp) throws {
        let docs = CoreDocs.shared(app), fm = FileManager.default
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyyMMdd-HHmmss"
        let base = docs.dataPath("backup"), name = "before-sync-" + f.string(from: Date()), tmp = base + "/." + name + "-" + UUID().uuidString + ".tmp"
        try CoreFiles.mkdirs(tmp)
        defer { try? fm.removeItem(atPath: tmp) }
        try CoreDB(path: app.db.path, readOnly: true).run("VACUUM INTO ?", [tmp + "/reader.db"])
        let copy = try CoreDB(path: tmp + "/reader.db", readOnly: true)
        guard try copy.val("PRAGMA quick_check") as? String == "ok",
              try copy.val("SELECT COUNT(*) FROM docs") as? Int64 == app.db.val("SELECT COUNT(*) FROM docs") as? Int64 else { throw Refused(why: "开启之前的备份核对不过，没有开启") }
        for (from, to) in zip(annotationFolders(docs), ["annotations", "paperlib-annotations"]) where DocsPy.isDir(from) {
            try fm.copyItem(atPath: from, toPath: tmp + "/" + to)
            for n in DocsPy.listDir(from) ?? [] where DocsPy.st(from + "/" + n)?.size != DocsPy.st(tmp + "/" + to + "/" + n)?.size { throw Refused(why: "批注的备份核对不过，没有开启：" + n) }
        }
        // 核对过才用正式的名字：留下半份会被当成可以用的备份。同一秒里做第二次的换个名字
        try fm.moveItem(atPath: tmp, toPath: base + "/" + name + (DocsPy.exists(base + "/" + name) ? "-" + UUID().uuidString : ""))
    }

    // ---------- 第 2 步：设备 ----------
    static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "" }
    /// 硬件编号加数据目录的真实路径。库被复制到别处，或搬到另一台电脑，它就变了（条文 4.3）
    static func host(_ app: CoreApp) throws -> String { try host(of: app.dataDir) }
    static func host(of dataDir: URL) throws -> String {
        var id = [UInt8](repeating: 0, count: 16)
        #if os(macOS)
        var wait = timespec(tv_sec: 5, tv_nsec: 0)
        guard gethostuuid(&id, &wait) == 0 else { throw Refused(why: "取不到这台电脑的硬件编号") }
        #endif
        return SHA256.hash(data: Data((id.map { String(format: "%02x", $0) }.joined() + (try DocsPy.realPath(dataDir.path))).utf8)).map { String(format: "%02x", $0) }.joined()
    }
    /// 目录里已有这台电脑的设备目录，而库里没有编号（例如还原到开启之前的备份）：沿用原来的编号
    private static func known(_ folder: URL, host: String) throws -> String? { try SyncLog.devices(in: folder, downloads: SyncDisk()).first { $0.host == host }?.d }
    /// 这台电脑的名称。取一次就记住：系统查名称可能要等一阵，同步页每次问状态都要用
    static let machineName: String = {
        #if os(macOS)
        return Host.current().localizedName ?? ""
        #else
        return ""
        #endif
    }()
    private func info() throws -> SyncDeviceInfo {
        SyncDeviceInfo(d: try Self.device(db), kind: "mac", name: Self.machineName, app: Self.version, host: try SyncTables.ctl(db, "host"))
    }
    func log() throws -> SyncLog {
        guard let f = try SyncTables.ctl(db, "folder") else { throw Refused(why: "还没有选同步目录") }
        if PreviewServices.nextBundle { try NextSyncDestination.verify(URL(fileURLWithPath: f), db: db) }
        else if PreviewServices.previewBundle { try PreviewSync.check(URL(fileURLWithPath: f)) }
        return SyncLog(root: URL(fileURLWithPath: f), store: store, device: try Self.device(db), downloads: disk)
    }

    // ---------- 第 3 步：整理批注编号 ----------
    /// 批注的编号就是记录的键：空的、同一个文件里重复的、别的文献已经用了的，换一个新的写回去（条文 3.6）
    private func tidyMarks() throws {
        var owner: [[UInt8]: [UInt8]] = [:]
        for (dir, paper) in [(docs.dataPath("annotations"), false), (docs.dataPath("paperlib", "annotations"), true)] {
            for n in DocsPy.sorted(DocsPy.listDir(dir) ?? []) where n.hasSuffix(".json") && !n.hasPrefix(".") {
                let id = String(n.dropLast(5))
                try docs.sync {
                    guard let current = try? CoreFiles.stored(dir + "/" + n) else { return }
                    let marks = current.items
                    let who = Self.key(paper ? SyncID.paper(id) : try uid(id) ?? "doc:" + id)
                    var here: Set<[UInt8]> = [], changed = false, out: [PJ] = []
                    for m in marks {
                        let k = Self.key(m.get("id").string ?? "")
                        if !k.isEmpty, here.insert(k).inserted, owner[k] == nil || owner[k] == who { owner[k] = who; out.append(m); continue }
                        guard case .obj(let o) = m else { out.append(m); continue }
                        out.append(.obj([("id", .str(UUID().uuidString))] + o.filter { !DocsPy.same($0.0, "id") })); changed = true
                    }
                    if changed { try files.putMarks(dir + "/" + n, out, expected: current.revision) }
                }
            }
        }
    }

    // ---------- 第 7 步（第 4、6 步在 SyncReceive）----------
    private func writeFirst() throws {
        let out = try log().start(info(), now: SyncTime.now())
        guard out.folder == .ready, out.own.missing.isEmpty else { throw Refused(why: "同步目录现在不能用：\(out.folder)") }
        if out.snapshot { try SyncTables.setCtl(db, "research_snapshot_v1", "1") }
        try SyncTables.setCtl(db, "last_write", String(SyncTime.now()))
        // Report the verified snapshot before exposing .on. The first background read may start later.
        SyncReport.shared(app).saw(out.folder, own: out.own.missing)
    }
    /// 平时：脏行变成记录，再写进自己的文件。`all`：慢类不论到没到期都写；`closing`：退出时，另外更新 device.json。
    /// 目录在而里面没有自己的设备目录（移除后选了另一个目录、换了新编号），或连 format.json 都没有（目录被清空）的，从头开始：
    /// 写一份含全部登记项的快照（条文 7.8）。目录不在的（云盘没挂上、被移走）不建，等它回来
    /// 不在 on 状态的不写，回 nil
    @discardableResult
    func write(all: Bool = false, closing: Bool = false) throws -> SyncLog.WriteResult? {
        work.lock(); defer { work.unlock() }
        guard try state() == .on else { return nil }
        try processDirty()
        let log = try log()
        // Refresh the file a paired phone already knows once after research migration.
        // iCloud can deliver an updated snapshot before listing the new monthly log.
        let refresh = try SyncTables.ctl(db, "research_v1") == "1"
            && SyncTables.ctl(db, "research_snapshot_v1") == nil
            && db.val("SELECT 1 FROM sync_own WHERE (c='list' AND f IN ('kind','review')) OR c IN ('feed','log','col') LIMIT 1") != nil
        var out = try log.write(info(), now: SyncTime.now(), all: all, closing: closing, refreshSnapshot: refresh)
        if out.folder == .notStarted || (out.folder == .ready && !out.own.started && out.own.missing.isEmpty) { out = try log.start(info(), now: SyncTime.now()) }
        if refresh, out.folder == .ready, out.own.started, out.own.missing.isEmpty {
            // Even a newer, intentionally unmodified snapshot must not be probed on every poll.
            try SyncTables.setCtl(db, "research_snapshot_v1", "1")
        }
        SyncReport.shared(app).saw(out.folder, own: out.own.missing)
        if out.lines > 0 || out.snapshot { try SyncTables.setCtl(db, "last_write", String(SyncTime.now())) }
        return out
    }

    // ---------- 第 5 步：现有的数据编成记录 ----------
    // 时间照 7.7 的表。`adopt` 不看已落下的，所以各条按什么次序编、重复编几次，结果都相同。
    // 表里时间是 1 的各项（声音、语言、范围、阅读状态、位置、听过的、章节标注、清单名与次序、成员次序、偏好），
    // 本机在编之前已经改过、还有脏行的不编：照表编会把用户刚做的改动记成最早的，处理脏行时又因为值相同不再写，
    // 别台更早的改动就会盖过它。留给脏行按改动的时间写。批注同样（它的时间是建立时间，改过文字的会晚得多）
    static let adoptDocs = 20
    private func adoptAll(_ progress: (Int) throws -> Void) throws {
        let ids = try db.all("SELECT doc_id FROM sync_docs ORDER BY doc_id").compactMap { $0.str("doc_id") }
        var n = 0
        for from in stride(from: 0, to: ids.count, by: Self.adoptDocs) {
            let part = Array(ids[from..<min(from + Self.adoptDocs, ids.count)])
            try prepare(bodies: Set(part))
            try docs.sync { try db.tx { let r = try recorder(); for id in part { try adopt(doc: id, r) } } }
            forgetBodies(keep: [])
            n += part.count
            try progress(n)
        }
        // 旗标、批注、手工加入的成员不需要有文档：书库里没有打开过的文献也有
        try docs.sync { try db.tx { let r = try recorder(); try adoptKeys(r); try adoptLists(r); try adoptRest(r); try seedResearch(r) } }
        for uid in try markUIDs() {
            try prepare(marks: [uid])
            try docs.sync { try db.tx { try adoptMarks(uid, recorder()) } }
        }
        try progress(n)
    }

    /// 一篇：`docs` 那一行、朗读位置、听过的范围、章节标注、笔记、对话。旗标、批注、清单的成员另外一起编。
    /// 要正文的几项现在读不到时，记一条脏行 `docs, 编号, adopt`，读得到时照同一张时间表补编这几项（`bodyOnly`：只编这几项，读不到就抛出）。
    /// 不能当成平时的改动去编：那样时间会被抬到已落下的之后，标为未读之前的朗读位置就成了之后的，这一篇随即变回在读
    func adopt(doc id: String, _ r: SyncRecorder, bodyOnly: Bool = false) throws {
        guard let row = try docs.get(id), let uid = try uid(id) else { return }
        let me = r.device
        func add(_ c: String, _ f: String, _ v: SyncObject, _ t: Int64) throws { try r.adopt(SyncKey(c, uid, f), v, t: t) }
        var later = false
        func orLater(_ body: () throws -> Void) throws {
            do { try body() } catch let w as Wait { if bodyOnly { throw w } else { later = true } }
        }
        let reset = SyncTime.ms(row["progress_reset_at"])
        func edited(_ c: String, _ b: String? = nil) throws -> Bool { try busy(c, c == "meta" ? "sections:" + id : id, b) }
        if !bodyOnly {
            try add("doc", "info", docInfo(row, uid), SyncTime.ms(row["created_at"]) ?? 1)
            if let t = SyncTime.ms(row["archived_at"]) { try add("doc", "arch", ["on": 1, "cut": SyncStamp(t, me).json], t) }
            // 声音、语言与新文献的默认相同的不编：否则每一篇的默认值都会当成用户选的
            let fresh = try SettingsPrefs(app: app).all()
            if let v = Self.voice(row.str("voice")), fresh["new_voice"] as? String != "plus:" + v, try !edited("docs", "voice") { try add("doc", voiceField, ["voice": .str(v)], 1) }
            if let l = row.str("lang"), fresh["new_lang"] as? String != l, try !edited("docs", "lang") { try add("doc", "lang", ["v": .str(l)], 1) }
            if let m = Self.str(row["read_mode"]), m != "all", try !edited("docs", "mode") { try add("doc", "mode", ["v": .str(m)], 1) }

            let state = row.str("read_state") ?? "unread", p = Int64(row.int("progress") ?? 0)
            if state != "unread" || p != 0 || reset != nil, try !edited("docs", "read") {
                let e = reset.map { SyncStamp($0, me) } ?? .zero
                try add("read", "st", ["s": .str(state), "p": .int(p), "r": .int(reset ?? 0), "e": e.json, "z": .int(reset ?? 0)], reset ?? 1)
            }
        }
        // 标为未读会清掉上次停的地方，所以现在有的都是在那之后留下的。照条文的表用 1 的话，会被算成标为未读之前的而作废，用它之后的一毫秒
        if try !edited("docs", "view") { try orLater { for s in try lastSpot(row) { try add("pos", s.kind.rawValue, s.val, (reset ?? 0) + 1) } } }
        if let pos = try db.one("SELECT * FROM positions WHERE doc_id=?", [id]), try !edited("positions") {
            try orLater { if let v = try speechSpot(pos, row) { try add("pos", "speech", v, SyncTime.ms(pos["updated_at"]) ?? 1) } }
        }
        let heard = Self.ranges(try db.val("SELECT ranges FROM heard WHERE doc_id=?", [id]))
        if !heard.isEmpty, try !edited("heard") { try orLater { try add("heard", "r." + body(row).draft, ["ranges": .arr(heard.map { .arr($0.map { .int($0) }) })], 1) } }
        if let v = try docs.sections(id), try !edited("meta") {
            try orLater {
                let draft = try body(row).draft, s = Self.sections(v, landed: nil), t = SyncTime.ms(v.get("at").string) ?? 1
                try add("doc", "sect." + draft, s.sect, t)
                if let e = s.edit { try add("doc", "sedit." + draft, e, t) }
            }
        }
        for (table, c) in [("notes", "note"), ("ask_turns", "ask")] {
            for n in try db.all("SELECT * FROM \(table) WHERE doc_id=?", [id]) where n.str("role") != "assistant" {
                let nid = n.str("id") ?? ""
                try orLater {
                    // 做到一半退出、重来之前用户又改了文字的：第一次写的不再改，改动由脏行写成 `note.text`
                    if try store.own(SyncKey(c, nid, "made")) == nil { try r.adopt(SyncKey(c, nid, "made"), c == "note" ? noteMade(n, row, uid) : askMade(n, row, uid), t: SyncTime.ms(n["created_at"]) ?? 1) }
                    if let gone = SyncTime.ms(n["deleted_at"]) { try r.adopt(SyncKey(c, nid, "is"), ["on": 0, "del": .int(gone)], t: gone) }
                }
            }
        }
        if later { try db.run("INSERT OR IGNORE INTO sync_dirty(c,a,b,t) VALUES('docs',?,'adopt',1)", [id]) }
    }
    /// `only`：只编这一篇文档的
    func adoptKeys(_ r: SyncRecorder, only: String? = nil) throws {
        for (table, c, col) in [("flags", "flag", "color"), ("ratings", "rating", "level")] {
            for f in try db.all("SELECT * FROM \(table)\(only == nil ? "" : " WHERE key=?")", only.map { ["doc:" + $0] } ?? []) {
                let k = f.str("key") ?? "", uid = k.hasPrefix("paper:") ? SyncID.paper(String(k.dropFirst(6))) : k.hasPrefix("doc:") ? try uid(String(k.dropFirst(4))) : nil
                guard let uid else { continue }
                try r.adopt(SyncKey(c, uid, "v"), [col: col == "level" ? .int(f[col] as? Int64 ?? 0) : .str(f.str(col) ?? "")], t: SyncTime.ms(f["updated_at"]) ?? 1)
            }
        }
    }
    private func adoptLists(_ r: SyncRecorder) throws {
        for l in try db.all("SELECT * FROM playlists") {
            let id = l.str("id") ?? "", made = SyncTime.ms(l["created_at"]) ?? 1
            try r.adopt(SyncKey("list", id, "made"), ["created": .int(made)], t: made)
            if try !busy("playlists", id, "name") && !busy("meta", "plname:" + id) { try r.adopt(SyncKey("list", id, "name"), listName(l), t: 1) }
            if let p = Self.pos(l["pos"]), try !busy("playlists", id, "pos") { try r.adopt(SyncKey("list", id, "pos"), ["p": .int(p)], t: 1) }
        }
        try adoptMembers(r)
        for m in try db.all("SELECT c.* FROM collection_papers c JOIN playlists p ON p.id=c.playlist_id") {
            let t = SyncTime.ms(m["added_at"]) ?? 1
            try r.adopt(.member(m.str("playlist_id") ?? "", SyncID.paper(m.str("paper_id") ?? ""), "in"), ["on": 1, "added": .int(t)], t: t)
        }
    }
    func adoptMembers(_ r: SyncRecorder, only: String? = nil) throws {
        for m in try db.all("SELECT i.*, s.uid FROM playlist_items i JOIN sync_docs s ON s.doc_id=i.doc_id JOIN playlists p ON p.id=i.playlist_id\(only == nil ? "" : " WHERE i.doc_id=?")", only.map { [$0] } ?? []) {
            let list = m.str("playlist_id") ?? "", uid = m.str("uid") ?? "", t = SyncTime.ms(m["added_at"]) ?? 1
            try r.adopt(.member(list, uid, "in"), ["on": 1, "added": .int(t)], t: t)
            if let p = Self.pos(m["pos"]), try !busy("playlist_pos", list) { try r.adopt(.member(list, uid, "pos"), ["p": .int(p)], t: 1) }
        }
    }
    private func adoptRest(_ r: SyncRecorder) throws {
        for p in try db.all("SELECT key, value FROM prefs") where try !busy("prefs", p.str("key") ?? "") {
            for (k, v) in prefs(p.str("key") ?? "", p["value"]) { if let v { try r.adopt(SyncKey("pref", k, "v"), ["v": v], t: 1) } }
        }
        for u in try db.all("SELECT * FROM usage") {
            if let n = u["amount"] as? Int64, n > 0 { try r.adopt(SyncUsage.key(device: r.device, day: u.str("day") ?? "", kind: u.str("kind") ?? ""), ["n": .int(n)], t: 1) }
        }
    }
    /// 有批注文件的各个 uid
    private func markUIDs() throws -> [String] {
        func names(_ dir: String) -> [String] { (DocsPy.listDir(dir) ?? []).filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.map { String($0.dropLast(5)) } }
        let all = names(docs.dataPath("paperlib", "annotations")).map(SyncID.paper) + (try names(docs.dataPath("annotations")).compactMap { try uid($0) })
        return Set(all.map(Self.key)).map { String(decoding: $0, as: UTF8.self) }.sorted { DocsPy.less($0, $1) }
    }
    func adoptMarks(_ uid: String, _ r: SyncRecorder) throws {
        let m: Marks
        // 读不出的文件不编：没有一条会被当成删除，也没有一条会写出去
        do { m = try marks(of: uid) } catch is Wait { return }
        for f in m.files {
            for k in f.marks {
                guard let id = k.get("id").string, !id.isEmpty, try db.val("SELECT 1 FROM sync_dirty WHERE c='pdfnote' AND b=?", [id]) == nil else { continue }
                let t = SyncTime.ms(k.get("createdAt").string) ?? f.updated ?? 1, note = Self.pdfMarkNote(k)
                try r.adopt(SyncKey("pdfnote", id, "made"), Self.pdfMark(k, uid, updated: f.updated), t: t)
                if !note.isEmpty { try r.adopt(SyncKey("pdfnote", id, "note"), ["text": .str(note)], t: t) }
            }
        }
    }
}

// 仅供 Mac 预览版。既有同步目录不能成为测试库，重启与后续读写也要验明标记。
enum PreviewSync {
    static let name = "PaperReader-Open-Preview-Sync"
    private static let tag = ".paperreader-preview-v1"
    private static let marker = Data("io.github.alpsiyh.paperreader.preview".utf8)
    static func child(of parent: URL) -> URL {
        parent.resolvingSymlinksInPath().standardizedFileURL.appendingPathComponent(name, isDirectory: true)
    }
    static func check(_ folder: URL, allowNew: Bool = false) throws {
        let fm = FileManager.default
        let refusal = CoreSync.Refused(why: "预览版只能使用本机的独立测试目录。请另选一个不在 iCloud 或正式资料里的文件夹。")
        let parent = folder.deletingLastPathComponent()
        guard folder.lastPathComponent == name, folder.path == child(of: parent).path,
              !CoreSync.inICloud(folder.path), DocsPy.lst(folder.path)?.isLink != true else { throw refusal }
        if allowNew {
            var p = parent
            while p.path.count > 1 {
                guard p.lastPathComponent != name,
                      !["reader.db", "format.json", "papers"].contains(where: { fm.fileExists(atPath: p.appendingPathComponent($0).path) }) else { throw refusal }
                p.deleteLastPathComponent()
            }
            if !fm.fileExists(atPath: folder.path) { return }
        }
        let file = folder.appendingPathComponent(tag)
        guard DocsPy.lst(file.path)?.isLink != true,
              (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) == marker.count,
              (try? Data(contentsOf: file)) == marker else { throw refusal }
    }
    static func prepare(_ folder: URL) throws {
        try check(folder, allowNew: true)
        let fm = FileManager.default
        if !fm.fileExists(atPath: folder.path) {
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            try marker.write(to: folder.appendingPathComponent(tag), options: .withoutOverwriting)
        }
        try check(folder)
    }
}
