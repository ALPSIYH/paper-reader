import Foundation
import SQLite3

// 文档这一组的全部逻辑：照 tts_server.py 的 Docs、Library（书库路径判断与扫描）、WriteThrottle，
// 以及文档记录要用到的别组的一小部分——Prefs（只读）、Scripts（作用中的朗读稿版本与状态）、reading_of（阅读位置）、
// Scheduler（只有「这篇」与播放位置）、Playlists（预先合成的顺序、payload）、PaperDocs（文档 ↔ 书库文献）。
// 一个 CoreApp 对应一个 CoreDocs（CoreDocs.shared(app)）；清单那一组直接用这里的 view／readingOf／playlistsPayload。
public final class CoreDocs: @unchecked Sendable {
    public typealias Row = CoreDB.Row
    public typealias Reading = [String: [String: Any]]      // {doc_id: {"b", "sec", "pct"}}

    public let app: CoreApp
    let db: CoreDB
    let lock = NSRecursiveLock()
    func sync<T>(_ body: () throws -> T) rethrows -> T { lock.lock(); defer { lock.unlock() }; return try body() }

    private static let regLock = NSLock()
    private static var instances: [ObjectIdentifier: CoreDocs] = [:]
    public static func shared(_ app: CoreApp) -> CoreDocs {
        regLock.lock(); defer { regLock.unlock() }
        if let c = instances[ObjectIdentifier(app)] { return c }
        let c = CoreDocs(app)
        instances[ObjectIdentifier(app)] = c
        return c
    }

    // ---------- 运行时的开关（Python 的 RUNTIME）----------
    // dev：开发实例（--dev）。影响 ROG 这条路默认开不开（声音和来源的兼容检查）、付费调用的守门。
    // fakeEngines：替身引擎（--fake-engine）；有 deepseek 时标实证章节照标题关键词判断，不调用 DeepSeek。
    // 默认从环境变量读：READER_DEV=1、READER_FAKE_ENGINES=deepseek,cloud。双副本比对的那个 Python 实例是 --dev --fake-engine deepseek，
    // 而 twin.sh 没有把这两项告诉 Swift 这一边，所以看到 TWIN_BASE（只有比对时才有）就当成同样的设置。
    public var dev: Bool
    public var fakeEngines: Set<String>
    // 解析器修订号（reader-core.js 的 PARSER_REV）：朗读稿的版本号由它决定。宿主应用可以直接设置
    public var parserRev: Int
    // 事件流目前承认的那个窗口（EventBus.active_id）。事件流还没搬过来，默认 nil
    public var activeClientId: String?
    // 别组还没搬的部分先留钩子：调度器重新计划（Scheduler.poke）、事件流（EventBus.publish，含最近记录 recent）、播放位置被调度之后（App.touch_played）
    public var onPoke: ((_ reason: String, _ replanRog: Bool) -> Void)?
    public var onPublish: ((_ event: String, _ data: [String: Any]) -> Void)?
    public var onPlayheadScheduled: ((_ docId: String) -> Void)?

    static let sources = ["cloud", "rog", "mac"]                               // SOURCE_NAME 的键，照 Python 的顺序
    static let localSourceName = ["rog": "ROG 笔记本", "mac": "Mac 本机"]      // cloud 的名字是现用语音服务商的名字，见 sourceLabel
    static let families = ["qwen3", "plus"]
    static let ruleKeys = ["skipMode", "skipUrls", "figMode", "skipMeta", "skipRefs"]
    static let mdExt: Set<String> = [".md", ".markdown"]
    static let skipDirs: Set<String> = ["output", "outputs", "node_modules", "venv", ".venv", "build", "dist", "tts_cache"]
    static let libFolderLimit = 2000, libMaxParts = 3
    static let docPatchable = ["voice", "source", "prepare", "read_state", "path"]
    static let docViaApply = ["lang", "read_mode"]
    static let prepareModes = ["full", "ahead"], readStates = ["unread", "reading", "done"], progressViews = ["text", "pdf", "digest"]
    static let progressDone = 95
    static let throttleInterval = 5.0
    static let reReadme = DocsPy.Regex("^readme\\.(md|markdown)$", ignoreCase: true)
    static let reICloud = DocsPy.Regex("^\\.(.+\\.(?:md|markdown))\\.icloud$", ignoreCase: true)
    static let rePaperID = DocsPy.Regex("^[A-Za-z0-9][A-Za-z0-9_.-]{0,159}$")

    let dataRoot: String                    // Python 的 DATA（--data 给的文件夹，解开符号链接）
    var familySourcesQwen3: [String]
    private var frontCache: [String: (mtime: Double, size: Int64, kv: [String: String]?, meta: [String: Any]?)] = [:]
    private var readingSections: [String: [String?]] = [:]
    private var segCache: [String: (stamp: String, segs: [[String: Any]])] = [:]
    private var paperCache: [String: (at: Double, info: PaperInfo?)] = [:]
    private var paperNames: (at: Double, names: Set<[UInt8]>)?
    // 段落序号还没换成标准序号的几篇：启动时正文读不到（还在云端、文件不在），正文第一次读到时换（BlocksConvert）
    private let blocksLock = NSLock()
    private var blocksPending: Set<String> = []
    var blocksLeft: Set<String> {
        get { blocksLock.lock(); defer { blocksLock.unlock() }; return blocksPending }
        set { blocksLock.lock(); blocksPending = newValue; blocksLock.unlock() }
    }
    // 节流写入
    struct ThrottleKey: Hashable { let kind: String, doc: String }
    enum Payload { case pos(b: Int, h: String?, t: String?), heard([[Int]]) }
    private var pending: [ThrottleKey: Payload] = [:]
    private var pendingOrder: [ThrottleKey] = []
    private var lastWrite: [ThrottleKey: Double] = [:]
    private var retryAfter: [ThrottleKey: Double] = [:]
    // 只比较同一台设备上仍在排队的读页事件。单调时钟不进文件或同步记录。
    private var progressBarrier: [String: UInt64] = [:]
    // 调度器里和文档有关的状态
    public private(set) var current: String?
    private var playheads: [String: (b: Int, at: Double, client: String, playing: Bool)] = [:]
    private var positions: [String: (b: Int, n: Int?)] = [:]
    private var started: Set<String> = []
    public private(set) var pokeGen = 0
    // 清单的修订号（Playlists.rev）：启动时的毫秒数，每次改动加一
    public private(set) var playlistsRev: Int

    private init(_ app: CoreApp) {
        self.app = app
        db = app.db
        let env = ProcessInfo.processInfo.environment
        let twin = env["TWIN_BASE"] != nil || env["TWIN_SELF"] != nil      // 两种对照测试都算开发实例、都用替身引擎
        dev = app.dev || env["READER_DEV"] == "1" || twin        // 应用传进来的 CoreApp(dev: true) 也算（原来只看环境变量，传参数不起作用）
        fakeEngines = Set((env["READER_FAKE_ENGINES"] ?? (twin ? "deepseek" : "")).split(separator: ",").map { String($0) })
        parserRev = RP.parserRev
        dataRoot = (try? DocsPy.realPath(DocsPy.expandUser(app.dataDir.path))) ?? app.dataDir.path
        // rog_on(cfg)：配置文件的 rog_enabled；没写时开发实例算打开
        let v = PJ.from(app.config["rog_enabled"])
        familySourcesQwen3 = (v.isNull ? dev : v.truthy) ? ["rog", "mac"] : ["mac"]
        if case .str(let s)? = PJ.parse((try? db.val("SELECT value FROM meta WHERE key='current_doc'") as? String) ?? "") { current = s }
        playlistsRev = Int(Date().timeIntervalSince1970 * 1000)
        // WriteThrottle 的后台线程：每秒把到期（距上次写入满 5 秒）的位置与已听范围写下去
        let t = Thread { [weak self] in
            while true {
                Thread.sleep(forTimeInterval: 1.0)
                guard let me = self else { return }
                me.throttleFlush(dueOnly: true)
            }
        }
        t.name = "write-throttle"
        t.start()
    }

    // ---------- 小工具 ----------
    func dataPath(_ parts: String...) -> String { ([dataRoot] + parts).joined(separator: "/") }
    static func nonEmpty(_ row: Row, _ k: String) -> String? { (row[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
    static func orNull(_ row: Row, _ k: String) -> Any { let v = row[k] ?? NSNull(); return v is Data ? NSNull() : v }
    // Python 的 ==（数据库的值和要写的新值）
    static func pyEq(_ a: Any?, _ b: Any?) -> Bool {
        let an = a == nil || a is NSNull, bn = b == nil || b is NSNull
        if an || bn { return an && bn }
        if let x = a as? String, let y = b as? String { return DocsPy.same(x, y) }
        if a is String || b is String { return false }
        func num(_ v: Any?) -> (Int64?, Double?) {
            if let i = v as? Int64 { return (i, nil) }
            if let i = v as? Int { return (Int64(i), nil) }
            if let d = v as? Double { return (nil, d) }
            return (nil, nil)
        }
        let (ai, ad) = num(a), (bi, bd) = num(b)
        if let ai, let bi { return ai == bi }
        if let x = ad ?? ai.map(Double.init), let y = bd ?? bi.map(Double.init) { return x == y }
        return false
    }
    // _jload：读不出来就用默认值
    static func jload(_ v: Any?, _ fallback: Any = NSNull()) -> Any {
        guard let v, !(v is NSNull) else { return fallback }
        guard let s = v as? String, let p = PJ.parse(s) else { return fallback }
        return p.any
    }
    static func jloadPJ(_ v: Any?) -> PJ? { (v as? String).flatMap { PJ.parse($0) } }
    // _short_title
    static func shortTitle(_ title: String?) -> String {
        let t = DocsPy.strip(DocsPy.split(title ?? "", on: " — ")[0])
        return DocsPy.len(t) <= 28 ? t : DocsPy.rstrip(DocsPy.prefix(t, 27)) + "…"
    }
    static func needEnum(_ key: String, _ v: PJ, _ options: [String]) throws -> String {
        if case .str(let s) = v, options.contains(where: { DocsPy.same($0, s) }) { return s }
        throw ApiError(400, "\(key) 只能是 \(options.joined(separator: " / "))")
    }
    static func needStr(_ key: String, _ v: PJ, _ limit: Int, allowEmpty: Bool = false) throws -> String {
        guard case .str(let s) = v, allowEmpty || !DocsPy.strip(s).isEmpty, DocsPy.len(s) <= limit else { throw ApiError(400, "\(key) 必须是 \(limit) 字以内的文字") }
        return s
    }
    // merge_ranges：[[b1,b2],…] 的联集（闭区间，相邻的合并）
    static func mergeRanges(_ ranges: [[Int]]) -> [[Int]] {
        var clean = ranges.filter { $0.count == 2 }.map { [min($0[0], $0[1]), max($0[0], $0[1])] }.filter { $0[0] >= 0 }
        clean.sort { $0[0] != $1[0] ? $0[0] < $1[0] : $0[1] < $1[1] }
        var out: [[Int]] = []
        for r in clean {
            if let l = out.last, l[1] == Int.max || r[0] <= l[1] + 1 { out[out.count - 1][1] = max(l[1], r[1]) } else { out.append(r) }
        }
        return out
    }
    // db.event：最近记录的一笔
    func event(_ kind: String, _ text: String) throws {
        let ts = CoreTime.nowISO()
        try db.tx { try db.run("INSERT INTO events(ts, kind, text) VALUES(?,?,?)", [ts, kind, text]) }
        onPublish?("recent", ["ts": ts, "kind": kind, "text": text])
    }
    func poke(_ reason: String, replanRog: Bool = false) { pokeGen += 1; onPoke?(reason, replanRog) }

    // ---------- 偏好（只读）----------
    // Prefs.get(key)：表里有就用表里的（_jload），没有回 nil（调用端用默认值）
    func prefStored(_ key: String) throws -> PJ? {
        guard let r = try db.one("SELECT value FROM prefs WHERE key=?", [key]) else { return nil }
        return CoreDocs.jloadPJ(r["value"]) ?? .null
    }
    public func libraryFolders() throws -> [String] {
        if let v = try prefStored("library_folders") {
            guard case .arr(let a) = v else { throw docsServerError("'\(v.typeName)' object is not iterable") }
            return a.compactMap { $0.string }
        }
        return try ((app.config["library_dirs"] as? [Any]) ?? []).compactMap { $0 as? String }.map { try DocsPy.normPath($0) }
    }
    func rules() throws -> PJ { try prefStored("rules") ?? Self.defaultRules }
    static let defaultRules = PJ.obj([("skipMode", .str("cite")), ("skipUrls", .bool(true)), ("figMode", .str("note")), ("skipMeta", .bool(true)), ("skipRefs", .bool(true))])
    func synthOnPlay() throws -> Bool { try prefStored("synth_on_play")?.truthy ?? true }

    // ---------- 声音 ----------
    func voiceFamily(_ voice: String?) -> String? { SpeechCatalog.voiceFamily(app, voice) }
    // 来源给人看的名字（SOURCE_NAME）：cloud 是现用语音服务商的名字；不认得的来源回 nil
    func sourceLabel(_ source: String) -> String? { source == "cloud" ? SpeechCatalog.service(app).name : CoreDocs.localSourceName[source] }
    func familySources(_ fam: String) -> [String] { fam == "plus" ? ["cloud"] : familySourcesQwen3 }
    // check_voice_source：声音和来源必须兼容
    func checkVoiceSource(_ voice: PJ, _ source: PJ) throws {
        if voice.unhashable { throw docsServerError("unhashable type: '\(voice.typeName)'") }       // Python：voice in VOICE_IDS（frozenset）
        guard let fam = voiceFamily(voice.string) else { throw ApiError(400, "不认得的声音：\(voice.pyStr)") }
        let srcs = familySources(fam)
        if !srcs.contains(where: { source.equals($0) }) {
            let allowed = srcs.map { sourceLabel($0) ?? $0 }.joined(separator: "、")
            throw ApiError(400, "声音和来源不兼容：\(voice.pyStr) 只能由 \(allowed) 合成", ["voice": voice.any, "source": source.any])
        }
    }

    // ---------- 书库 ----------
    // Library.locate：path 是否是书库里会被列出的 Markdown 文件
    public func locate(_ path: String) throws -> (n: Int, root: String, rel: String)? {
        let p = try DocsPy.normPath(path)
        guard CoreDocs.mdExt.contains(DocsPy.suffix(p).lowercased()) else { return nil }
        for (n, root) in try libraryFolders().enumerated() where DocsPy.hasPrefix(p, DocsPy.rstrip(root, "/") + "/") {
            let rel = DocsPy.relPath(p, root)
            let parts = DocsPy.split(rel, "/")
            if parts.count <= CoreDocs.libMaxParts && !parts.contains(where: { DocsPy.hasPrefix($0, ".") || CoreDocs.skipDirs.contains($0.lowercased()) }) { return (n, root, rel) }
        }
        return nil
    }
    typealias Upsert = [Any?]
    // Library._walk：(规范路径, 相对路径, 是不是 iCloud 占位文件)
    private func walk(_ root: String) throws -> [(String, String, Bool)] {
        var out: [(String, String, Bool)] = []
        var stack = [root]
        while let dirpath = stack.popLast() {
            guard let names = DocsPy.listDir(dirpath) else { continue }
            var dirs: [String] = [], files: [String] = []
            for n in names { if DocsPy.isDir(DocsPy.join(dirpath, n)) { dirs.append(n) } else { files.append(n) } }
            let relDir = DocsPy.relPath(dirpath, root)
            let depth = relDir == "." ? 0 : DocsPy.split(relDir, "/").count
            dirs = depth < CoreDocs.libMaxParts - 1 ? DocsPy.sorted(dirs.filter { !DocsPy.hasPrefix($0, ".") && !CoreDocs.skipDirs.contains($0.lowercased()) }) : []
            for f in DocsPy.sorted(files) {
                if let m = CoreDocs.reICloud.match(f), let inner = m[1] {
                    let p = try DocsPy.normPath(DocsPy.join(dirpath, inner))
                    out.append((p, DocsPy.relPath(p, root), true))
                } else if !DocsPy.hasPrefix(f, "."), CoreDocs.mdExt.contains(DocsPy.suffix(f).lowercased()) {
                    let p = try DocsPy.normPath(DocsPy.join(dirpath, f))
                    if DocsPy.isFile(p) { out.append((p, DocsPy.relPath(p, root), false)) }
                }
            }
            for d in dirs.reversed() {
                let np = DocsPy.join(dirpath, d)
                if !(DocsPy.lst(np)?.isLink ?? false) { stack.append(np) }
            }
        }
        return out
    }
    // Library._row：一个书库文件的列数据；读不到回 nil
    private func libRow(_ n: Int, _ root: String, _ path: String, _ rel: String, _ placeholder: Bool, _ idx: [String: Row], _ upserts: inout [Upsert]) -> [String: Any]? {
        let name = DocsPy.name(path)
        let parts = DocsPy.split(rel, "/")
        var row: [String: Any] = ["path": path, "rel": rel, "folder": n, "root": root, "name": name,
                                  "readme": CoreDocs.reReadme.match(name) != nil || parts.dropLast().contains("_templates"), "icloud": placeholder,
                                  "mtime": NSNull(), "size": NSNull(), "content_hash": NSNull(), "title": name, "bilingual": 0]
        if placeholder { return row }
        guard let st = DocsPy.st(path) else { return nil }
        row["mtime"] = st.mtime; row["size"] = st.size
        if st.flags & DocsPy.dataless != 0 { row["icloud"] = true; return row }
        if let c = idx[path], CoreDocs.pyEq(c["mtime"], st.mtime), CoreDocs.pyEq(c["size"], st.size), CoreDocs.pyEq(c["root"], root) {
            row["content_hash"] = CoreDocs.orNull(c, "content_hash"); row["title"] = CoreDocs.orNull(c, "title"); row["bilingual"] = CoreDocs.orNull(c, "bilingual")
            return row
        }
        guard let text = try? DocsPy.readTextFile(path) else { return nil }
        let h = DocsPy.contentHash(text), title = DocsMD.deriveTitle(path, text, root), bil = DocsMD.bilingualGuess(text)
        row["content_hash"] = h; row["title"] = title; row["bilingual"] = bil
        upserts.append([path, root, rel, st.mtime, st.size, h, title, bil, CoreTime.nowISO()])
        return row
    }
    private func saveIndex(_ upserts: [Upsert], drop: [String] = []) throws {
        if upserts.isEmpty && drop.isEmpty { return }
        try db.tx {
            for u in upserts {
                try db.run("INSERT INTO lib_index(path, root, rel, mtime, size, content_hash, title, bilingual, scanned_at) VALUES(?,?,?,?,?,?,?,?,?) "
                           + "ON CONFLICT(path) DO UPDATE SET root=excluded.root, rel=excluded.rel, mtime=excluded.mtime, size=excluded.size, "
                           + "content_hash=excluded.content_hash, title=excluded.title, bilingual=excluded.bilingual, scanned_at=excluded.scanned_at", u)
            }
            for p in drop { try db.run("DELETE FROM lib_index WHERE path=?", [p]) }
        }
    }
    // Library.scan：扫描所有书库文件夹，回 (rows, folders)；rows 每笔附 id。会更新 lib_index
    @discardableResult
    public func libraryScan() throws -> (rows: [[String: Any]], folders: [[String: Any]]) {
        let folders = try libraryFolders()
        var idx: [String: Row] = [:], idxOrder: [String] = []
        for r in try db.all("SELECT * FROM lib_index") { if let p = r.str("path") { if idx[p] == nil { idxOrder.append(p) }; idx[p] = r } }
        var docIDs: [String: String] = [:]
        for r in try db.all("SELECT id, path FROM docs WHERE path IS NOT NULL") { if let p = r.str("path"), let i = r.str("id") { docIDs[p] = i } }
        var rows: [[String: Any]] = [], finfo: [[String: Any]] = [], seen: Set<String> = [], upserts: [Upsert] = []
        for (n, root) in folders.enumerated() {
            let exists = DocsPy.isDir(root)
            var count = 0, truncated = false
            if exists {
                for (path, rel, placeholder) in try walk(root) {
                    if seen.contains(path) { continue }
                    if count >= CoreDocs.libFolderLimit { truncated = true; break }
                    seen.insert(path)
                    guard var row = libRow(n, root, path, rel, placeholder, idx, &upserts) else { continue }
                    row["id"] = try docIDs[path] ?? freeLibraryID(path)
                    rows.append(row)
                    count += 1
                }
            }
            finfo.append(["n": n, "path": root, "name": DocsPy.name(root), "parent": DocsPy.name(DocsPy.parent(root)), "exists": exists, "count": count, "truncated": truncated])
        }
        try saveIndex(upserts, drop: idxOrder.filter { !seen.contains($0) })
        return (rows, finfo)
    }
    // Library.file_info：单一书库文件的列数据（会更新 lib_index）；不在书库回 nil
    public func libraryFileInfo(_ path: String) throws -> [String: Any]? {
        guard let loc = try locate(path) else { return nil }
        let p = try DocsPy.normPath(path)
        var idx: [String: Row] = [:]
        for r in try db.all("SELECT * FROM lib_index WHERE path=?", [p]) { idx[p] = r }
        var upserts: [Upsert] = []
        let placeholder = !DocsPy.exists(p) && DocsPy.exists(DocsPy.join(DocsPy.dirname(p), "." + DocsPy.name(p) + ".icloud"))
        if !placeholder && !DocsPy.isFile(p) { return nil }
        let row = libRow(loc.n, loc.root, p, loc.rel, placeholder, idx, &upserts)
        try saveIndex(upserts)
        return row
    }
    // Library.find_by_hash：书库里内容哈希等于 h 的文件路径（先查索引并核对 mtime／大小，查不到再完整扫描一次）
    public func libraryFindByHash(_ h: String) throws -> String? {
        for attempt in 0..<2 {
            for r in try db.all("SELECT path, mtime, size FROM lib_index WHERE content_hash=? ORDER BY path", [h]) {
                guard let p = r.str("path"), let st = DocsPy.st(p) else { continue }
                if CoreDocs.pyEq(r["mtime"], st.mtime), CoreDocs.pyEq(r["size"], st.size), try locate(p) != nil { return p }
            }
            if attempt == 0 { try libraryScan() }
        }
        return nil
    }
    static func docIDFor(_ path: String) throws -> String { "d_" + DocsPy.sha1Hex(try DocsPy.normPath(path)).prefix(12) }
    // Docs._free_library_id
    func freeLibraryID(_ path: String) throws -> String {
        var did = try CoreDocs.docIDFor(path), k = 0
        while try db.val("SELECT 1 FROM docs WHERE id=?", [did]) != nil {
            k += 1
            did = "d_" + DocsPy.sha1Hex("\(path)#\(k)").prefix(12)
        }
        return did
    }

    // ---------- 文档：读取 ----------
    public func get(_ id: String) throws -> Row? { try db.one("SELECT * FROM docs WHERE id=?", [id]) }
    public func require(_ id: String) throws -> Row {
        guard let r = try get(id) else { throw ApiError(404, "找不到这篇文档", ["doc_id": id]) }
        return r
    }
    public func byPath(_ path: String) throws -> Row? { try db.one("SELECT * FROM docs WHERE path=?", [try DocsPy.normPath(path)]) }

    // Docs.view：接口回给界面的文档记录。reading：调用端已经用 readingOf 算好的（列很多篇时不重算）；nil＝这里自己算
    public func view(_ row: Row, reading: Reading? = nil) throws -> [String: Any] {
        let id = row.str("id") ?? ""
        let loc = try CoreDocs.nonEmpty(row, "path").flatMap { try locate($0) }
        var out: [String: Any] = [
            "id": id, "kind": DocsPy.hasPrefix(id, "d_") ? "library" : "import",
            "path": CoreDocs.orNull(row, "path"), "root": CoreDocs.orNull(row, "root"), "rel": loc.map { $0.rel as Any } ?? NSNull(),
            "folder": loc.map { $0.n as Any } ?? NSNull(), "in_library": loc != nil,
            "title": CoreDocs.orNull(row, "title"), "bilingual": (row.int("bilingual") ?? 0) != 0,
            "voice": CoreDocs.orNull(row, "voice"), "source": CoreDocs.orNull(row, "source"), "prepare": CoreDocs.orNull(row, "prepare"), "lang": CoreDocs.orNull(row, "lang"),
            "read_mode": CoreDocs.nonEmpty(row, "read_mode") ?? "all", "sections": try sections(id)?.any ?? NSNull(),
            "read_state": CoreDocs.orNull(row, "read_state"),
        ]
        out["progress"] = try progress(row, reading)
        out["last_view"] = CoreDocs.orNull(row, "last_view"); out["last_pos"] = CoreDocs.orNull(row, "last_pos"); out["last_total"] = CoreDocs.orNull(row, "last_total")
        // 上次阅读的时间（A14）：朗读或翻看时记下位置的那一刻；只看过没记位置的用文档记录最后一次改动的时间
        let readAt = try db.val("SELECT updated_at FROM positions WHERE doc_id=?", [id]) as? String
        out["read_at"] = (readAt?.isEmpty == false ? readAt : (CoreDocs.nonEmpty(row, "last_view") != nil ? CoreDocs.nonEmpty(row, "updated_at") : nil)) ?? NSNull() as Any
        out["queued"] = (row.int("queued") ?? 0) != 0; out["queue_pos"] = CoreDocs.orNull(row, "queue_pos")
        out["version"] = CoreDocs.orNull(row, "version"); out["created_at"] = CoreDocs.orNull(row, "created_at"); out["updated_at"] = CoreDocs.orNull(row, "updated_at")
        out["archived_at"] = CoreDocs.orNull(row, "archived_at")
        out["content_hash"] = CoreDocs.orNull(row, "content_hash"); out["mtime"] = CoreDocs.orNull(row, "mtime"); out["size"] = CoreDocs.orNull(row, "size")
        out["meta"] = meta(row) ?? NSNull()
        let src = sourcePDF(row)
        out["pdf"] = ["available": try pdfAvailable(row), "known": src != nil, "redo": src.map { DocsPy.isFile($0) } ?? false]   // redo＝原 PDF 还在，可以重新转换（POST docs/{id}/reconvert）
        if src != nil, front(row).kv?["converter"] == "pdf_import local", var pdf = out["pdf"] as? [String:Bool] {
            pdf["original_only"] = true
            out["pdf"] = pdf
        }
        if let extra = try paperViewExtra(id) { out["paper"] = extra }
        return out
    }

    // Docs.progress：显示的进度（0–100）＝存下来的进度与朗读位置的百分比取大的
    public func progress(_ row: Row, _ reading: Reading? = nil) throws -> Int {
        let id = row.str("id") ?? ""
        let stored = row.int("progress") ?? 0
        if stored >= 100 { return 100 }
        if let reset = CoreDocs.nonEmpty(row, "progress_reset_at") {
            let at = try db.val("SELECT updated_at FROM positions WHERE doc_id=?", [id]) as? String
            guard let at, !at.isEmpty, DocsPy.less(reset, at) else { return stored }
        }
        var rd = reading
        if rd == nil {
            if try db.val("SELECT 1 FROM positions WHERE doc_id=? AND b IS NOT NULL", [id]) == nil { return stored }
            rd = (try? readingOf([id])) ?? [:]
        }
        let pct = (rd?[id]?["pct"] as? Int) ?? 0
        return max(stored, min(100, pct))
    }

    // Docs.sections：章节标注 {empirical, headings, by, at}；还没标过回 nil
    func sections(_ id: String) throws -> PJ? {
        guard let v = try db.val("SELECT value FROM meta WHERE key=?", ["sections:" + id]) as? String, !v.isEmpty, let d = PJ.parse(v) else { return nil }
        guard case .obj = d, case .arr? = d["empirical"] else { return nil }
        return d
    }
    func setSections(_ id: String, _ data: PJ) throws {
        try db.tx { try db.run("INSERT INTO meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", ["sections:" + id, data.dumps()]) }
    }

    // Docs._front：文件头（只读文件开头 16 KB），依路径、修改时间、大小缓存
    func front(_ row: Row) -> (kv: [String: String]?, meta: [String: Any]?) {
        let f = CoreDocs.nonEmpty(row, "path") ?? dataPath("imports", (row.str("id") ?? "") + ".md")
        guard let st = DocsPy.st(f), st.flags & DocsPy.dataless == 0 else { return (nil, nil) }
        if let hit = frontCache[f], hit.mtime == st.mtime, hit.size == st.size { return (hit.kv, hit.meta) }
        guard let head = try? DocsPy.readBytes(f, limit: 16384) else { return (nil, nil) }
        let kv = DocsMD.frontMatter(String(decoding: head, as: UTF8.self))
        let m = DocsMD.frontMeta(kv)
        frontCache[f] = (st.mtime, st.size, kv, m)
        return (kv, m)
    }
    public func meta(_ row: Row) -> [String: Any]? { front(row).meta }
    // Docs.source_pdf：「加入 PDF」转换的文档记着的原 PDF 路径
    public func sourcePDF(_ row: Row) -> String? {
        guard let kv = front(row).kv, !kv.isEmpty, (kv["converter"] ?? "").contains("pdf_import") else { return nil }
        let s = DocsPy.strip(kv["source_pdf"] ?? "")
        return s.isEmpty ? nil : s
    }
    public func pdfAvailable(_ row: Row) throws -> Bool {
        if let m = try paperMapping(row.str("id") ?? ""), let pid = m["paper_id"]?.string, let p = paperInfo(pid), p.hasPDF { return true }
        guard let src = sourcePDF(row) else { return false }
        return DocsPy.isFile(src)
    }
    // Docs.file_status
    public func fileStatus(_ row: Row) -> [String: Any] {
        guard let path = CoreDocs.nonEmpty(row, "path") else { return ["exists": DocsPy.exists(dataPath("imports", (row.str("id") ?? "") + ".md")), "icloud": false] }
        if let st = DocsPy.st(path) { return ["exists": true, "icloud": st.flags & DocsPy.dataless != 0] }
        return ["exists": false, "icloud": DocsPy.exists(DocsPy.join(DocsPy.dirname(path), "." + DocsPy.name(path) + ".icloud"))]
    }

    // Docs.detail：GET /docs/{id}
    public func detail(_ id: String) throws -> [String: Any] {
        let row = try refresh(try require(id))
        var out = try view(row)
        out["file"] = fileStatus(row)
        out["position"] = try db.one("SELECT b, h, t, updated_at FROM positions WHERE doc_id=?", [id])?.jsonReady ?? NSNull()
        out["heard"] = CoreDocs.jload(try db.val("SELECT ranges FROM heard WHERE doc_id=?", [id]), [Any]())
        out["notes"] = try db.all("SELECT * FROM notes WHERE doc_id=? AND deleted_at IS NULL ORDER BY created_at, id", [id]).map { r -> [String: Any] in
            ["id": CoreDocs.orNull(r, "id"), "doc_id": CoreDocs.orNull(r, "doc_id"), "kind": CoreDocs.orNull(r, "kind"), "text": CoreDocs.orNull(r, "text"),
             "anchor": CoreDocs.jload(r["anchor"]), "sec": CoreDocs.orNull(r, "sec"), "model": CoreDocs.orNull(r, "model"), "origin": CoreDocs.jload(r["origin"]),
             "created_at": CoreDocs.orNull(r, "created_at"), "deleted_at": CoreDocs.orNull(r, "deleted_at")]
        }
        out["ask_count"] = try db.val("SELECT COUNT(*) FROM ask_turns WHERE doc_id=? AND deleted_at IS NULL", [id]) ?? 0
        out["scripts"] = try scriptsStatus(row)
        return out
    }

    // ---------- 文档：文件内容 ----------
    // Docs.refresh：书库文件改了（mtime 或大小不同）就重算内容哈希与标题，写回记录（不动版本号）
    public func refresh(_ row: Row) throws -> Row {
        guard let path = CoreDocs.nonEmpty(row, "path"), let st = DocsPy.st(path) else { return row }
        if (CoreDocs.pyEq(row["mtime"], st.mtime) && CoreDocs.pyEq(row["size"], st.size)) || st.flags & DocsPy.dataless != 0 { return row }
        guard let text = try? DocsPy.readTextFile(path) else { return row }
        let h = DocsPy.contentHash(text)
        let title = DocsMD.deriveTitle(path, text, row.str("root"))
        let id = row.str("id") ?? ""
        try db.tx { try db.run("UPDATE docs SET content_hash=?, mtime=?, size=?, title=? WHERE id=?", [h, st.mtime, st.size, title, id]) }
        return try get(id) ?? row
    }
    // Docs.text：正文与（刷新过的）文档记录
    public func text(_ id: String) throws -> (text: String, row: Row) {
        var row = try require(id)
        guard CoreDocs.nonEmpty(row, "path") != nil else {
            let f = dataPath("imports", id + ".md")
            let text: String
            do { text = try DocsPy.readTextFile(f) } catch { throw ApiError(404, "导入的文字文件已不存在：" + f, ["missing": true]) }
            try convertBlocks(id, text)
            return (text, row)
        }
        let st = fileStatus(row)
        if st["icloud"] as? Bool == true { throw ApiError(409, "这个文件在 iCloud，尚未下载", ["icloud": true, "path": CoreDocs.orNull(row, "path")]) }
        if st["exists"] as? Bool != true { row = try relink(row) }
        let path = row.str("path") ?? ""
        let text: String
        do { text = try DocsPy.readTextFile(path) } catch let e as DocsOSError { throw ApiError(404, "读取失败：\(e.pythonText)", ["path": path]) }
        try convertBlocks(id, text)
        return (text, try refresh(row))
    }
    // 启动时没换成标准序号的一篇，正文读到了就换：在用到这篇的锚点与位置之前（打开这篇、同步读它的正文时）
    func convertBlocks(_ id: String, _ text: String) throws {
        guard blocksLeft.contains(id) else { return }
        try BlocksConvert.late(db, id, text)
        blocksLock.lock(); blocksPending.remove(id); blocksLock.unlock()
    }
    // Docs._relink：文件不在原路径，用内容哈希在书库里找回
    private func relink(_ row: Row) throws -> Row {
        let id = row.str("id") ?? ""
        if let h = CoreDocs.nonEmpty(row, "content_hash"), let path = try libraryFindByHash(h), !path.isEmpty, try byPath(path) == nil {
            let loc = try locate(path)
            try db.tx { try db.run("UPDATE docs SET path=?, root=? WHERE id=?", [path, loc.map { $0.root as Any } ?? CoreDocs.orNull(row, "root"), id]) }
            try event("doc", "「\(CoreDocs.shortTitle(row.str("title")))」的文件搬到了 \(path)，已自动找回")
            return try get(id) ?? row
        }
        let p = row.str("path") ?? ""
        throw ApiError(404, "找不到文件：\(p)（可能已移动、改名或删除）", ["missing": true, "path": p, "relink": true])
    }

    // ---------- 文档：阅读进度 ----------
    // Docs._mark_fields：手动标为读完／未读时要改的字段；已经是那个样子回空的
    private func markFields(_ row: Row, _ state: String) throws -> [(String, Any)] {
        var new: [(String, Any)]
        if state == "done" { new = [("read_state", "done"), ("progress", 100), ("queued", 0), ("queue_pos", NSNull())] }
        else if state == "unread" { new = [("read_state", "unread"), ("progress", 0), ("last_view", NSNull()), ("last_pos", NSNull()), ("last_total", NSNull())] }
        else { return [] }
        new = new.filter { !CoreDocs.pyEq(row[$0.0], $0.1) }
        if state == "unread", try !new.isEmpty || progress(row) > 0 { new.append(("progress_reset_at", CoreTime.nowISO())) }
        return new
    }
    private static func put(_ new: inout [(String, Any)], _ k: String, _ v: Any) {
        if let i = new.firstIndex(where: { $0.0 == k }) { new[i].1 = v } else { new.append((k, v)) }
    }
    // Docs.set_progress：POST /docs/{id}/progress。回 (文档, 读完与否有没有改变)
    func setProgress(_ id: String, _ body: PJ) throws -> (doc: [String: Any], doneChanged: Bool) {
        if body.get("mark").equals("unread") { throttleFlush() }
        var new: [(String, Any)] = []
        let early: ([String: Any], Bool)? = try db.tx {
            let row = try require(id)
            if let mark = body["mark"] {
                if body.keys.contains(where: { $0 != "mark" }) { throw ApiError(400, "mark 不能和 view、pos、total 一起送") }
                let fields = try markFields(row, try CoreDocs.needEnum("mark", mark, ["done", "unread"]))
                if !fields.isEmpty {
                    let sets = fields.map { "\($0.0)=?" }.joined(separator: ", ")
                    try db.run("UPDATE docs SET \(sets), version=version+1, updated_at=? WHERE id=?", fields.map { $0.1 as Any? } + [CoreTime.nowISO(), id])
                }
                return (try view(try require(id)), fields.contains { $0.0 == "read_state" })
            }
            if let queued = body.get("queued_ns").pureInt, queued >= 0,
               let boundary = progressBarrier[id], UInt64(queued) <= boundary {
                return (try view(row), false)
            }
            let view = try CoreDocs.needEnum("view", body.get("view"), CoreDocs.progressViews)
            new = [("last_view", view), ("last_pos", NSNull()), ("last_total", NSNull())]
            if view != "digest" {
                var vals: [Int] = []
                for (k, low) in [("pos", 0), ("total", 1)] {
                    guard let v = body.get(k).pureInt, v >= low, v <= 10_000_000 else { throw ApiError(400, "\(k) 必须是不小于 \(low) 的整数") }
                    vals.append(v)
                }
                let pos = vals[0], total = vals[1]
                // 文本的 pos 是区块序号（从 0 起）：到了最后一个区块就是 100%
                let pct = (view == "text" && pos >= total - 1) ? 100 : min(100, Int((Double(100 * pos) / Double(total)).rounded(.toNearestOrEven)))
                let old = row.int("progress") ?? 0
                let prog = max(old, pct)
                CoreDocs.put(&new, "last_pos", pos); CoreDocs.put(&new, "last_total", total); CoreDocs.put(&new, "progress", prog)
                let state = row.str("read_state")
                if old < CoreDocs.progressDone && CoreDocs.progressDone <= prog && state != "done" {
                    CoreDocs.put(&new, "read_state", "done"); CoreDocs.put(&new, "queued", 0); CoreDocs.put(&new, "queue_pos", NSNull())
                } else if state == "unread" && prog > 0 {
                    CoreDocs.put(&new, "read_state", "reading")
                }
            }
            new = new.filter { !CoreDocs.pyEq(row[$0.0], $0.1) }
            if !new.isEmpty {
                let sets = new.map { "\($0.0)=?" }.joined(separator: ", ")
                try db.run("UPDATE docs SET \(sets) WHERE id=?", new.map { $0.1 as Any? } + [id])
            }
            return nil
        }
        if let early {
            if let mark = body["mark"] {
                progressBarrier[id] = DispatchTime.now().uptimeNanoseconds
                if mark.equals("unread") { throttleDrop(id) }
            }
            return early
        }
        return (try view(try require(id)), new.contains { $0.0 == "read_state" && ($0.1 as? String) == "done" })
    }

    // ---------- 文档：修改 ----------
    // int(str)：Python 把文字转成整数的规矩（前后空白、正负号、数字之间的单个底线、各种文字的十进制数字）。不是整数回 nil；太大的回 .some(nil)
    static func pyInt(_ s: String) -> Int?? {
        var a = DocsPy.sc(DocsPy.strip(s))
        var neg = false
        if let f = a.first, f == "+" || f == "-" { neg = f == "-"; a.removeFirst() }
        guard !a.isEmpty else { return nil }
        var v: Int? = 0, prevDigit = false
        for u in a {
            if u == "_" { guard prevDigit else { return nil }; prevDigit = false; continue }
            guard u.properties.generalCategory == .decimalNumber, let d = u.properties.numericValue else { return nil }
            prevDigit = true
            if let cur = v {
                let (m, o1) = cur.multipliedReportingOverflow(by: 10)
                let (r, o2) = m.addingReportingOverflow(Int(d))
                v = o1 || o2 ? nil : r
            }
        }
        guard prevDigit else { return nil }
        return .some(v.map { neg ? -$0 : $0 })
    }
    // Docs.patch：PATCH /docs/{id}（If-Match 是文档的版本号）
    func patch(_ id: String, ifMatch: String?, _ body: PJ) throws -> [String: Any] {
        let via = body.keys.filter { k in CoreDocs.docViaApply.contains { DocsPy.same($0, k) } }
        if !via.isEmpty { throw ApiError(400, "\(via.joined(separator: ", ")) 会改变朗读稿，请连同新的朗读稿用 POST /scripts/apply 应用") }
        let bad = body.keys.filter { k in !CoreDocs.docPatchable.contains { DocsPy.same($0, k) } }
        if !bad.isEmpty { throw ApiError(400, "不能修改的字段：\(bad.joined(separator: ", "))（可改：\(CoreDocs.docPatchable.joined(separator: ", "))）") }
        guard let ifMatch else { throw ApiError(428, "需要 If-Match 标头（文档的版本号）") }
        var tag = DocsPy.strip(ifMatch)
        if DocsPy.hasPrefix(tag, "W/") { tag = DocsPy.str(tag.unicodeScalars.dropFirst(2)) }
        guard let ver = CoreDocs.pyInt(DocsPy.strip(tag, "\"")) else { throw ApiError(400, "If-Match 必须是版本号") }
        let reset = body.get("read_state").equals("unread")
        if reset { throttleFlush() }
        let result = try db.tx {
            let row = try require(id)
            if ver == nil || row.int("version") != ver { throw ApiError(409, "这篇文档已在别处更新，请重新读取后再改", ["doc": try view(row)]) }
            var new: [(String, Any)] = []
            if body.has("voice") || body.has("source") {
                let voice = body["voice"] ?? .str(row.str("voice") ?? ""), source = body["source"] ?? .str(row.str("source") ?? "")
                try checkVoiceSource(voice, source)
                CoreDocs.put(&new, "voice", voice.string ?? ""); CoreDocs.put(&new, "source", source.string ?? "")
            }
            if let p = body["prepare"] { CoreDocs.put(&new, "prepare", try CoreDocs.needEnum("prepare", p, CoreDocs.prepareModes)) }
            if let r = body["read_state"] {
                let state = try CoreDocs.needEnum("read_state", r, CoreDocs.readStates)
                CoreDocs.put(&new, "read_state", state)
                for (k, v) in try markFields(row, state) { CoreDocs.put(&new, k, v) }
            }
            if let p = body["path"] { for (k, v) in try relinkFields(row, p) { CoreDocs.put(&new, k, v) } }
            new = new.filter { !CoreDocs.pyEq(row[$0.0], $0.1) }
            if new.isEmpty { return try view(row) }
            let sets = new.map { "\($0.0)=?" }.joined(separator: ", ")
            try db.run("UPDATE docs SET \(sets), version=version+1, updated_at=? WHERE id=?", new.map { $0.1 as Any? } + [CoreTime.nowISO(), id])
            return try view(try require(id))
        }
        if reset {
            progressBarrier[id] = DispatchTime.now().uptimeNanoseconds
            throttleDrop(id)
        }
        return result
    }
    // Docs._relink_fields：「重新指定」把书库文档改指到另一个路径
    private func relinkFields(_ row: Row, _ path: PJ) throws -> [(String, Any)] {
        let id = row.str("id") ?? ""
        if !DocsPy.hasPrefix(id, "d_") { throw ApiError(400, "导入的文档没有路径") }
        let p = try DocsPy.normPath(try CoreDocs.needStr("path", path, 4096))
        if let other = try byPath(p), other.str("id") != id { throw ApiError(409, "这个文件已经有自己的文档记录", ["doc_id": CoreDocs.orNull(other, "id")]) }
        guard let info = try libraryFileInfo(p), info["icloud"] as? Bool != true else { throw ApiError(400, "新路径必须是书库里已下载的 Markdown 文件", ["path": p]) }
        return [("path", p), ("root", info["root"] ?? NSNull()), ("content_hash", info["content_hash"] ?? NSNull()), ("mtime", info["mtime"] ?? NSNull()),
                ("size", info["size"] ?? NSNull()), ("title", info["title"] ?? NSNull())]
    }

    // ---------- 同一篇 ----------
    /// 同一篇文献在本机的各行与书库编号（条文 3.2、3.3）。在不在清单与主题里、归档与否都按整篇算，所以移出、归档、取消归档对这几行、这几个编号一起做。
    /// 书库生成的 i_ 与连到书库的 d_ 由 `paperdoc:` 对上，连到书库的也算（所以不用 `paperOf`）；开着同步时再加上同一组 uid 的各行，例如与书库同一份 PDF 而没有连上的。
    struct SamePaper { var docs: [String] = [], papers: [String] = [] }
    func samePaper(docs: [String] = [], papers: [String] = []) throws -> SamePaper {
        var out = SamePaper()
        func put(_ list: inout [String], _ xs: [String]) { for x in xs where !list.contains(where: { DocsPy.same($0, x) }) { list.append(x) } }
        put(&out.docs, docs); put(&out.papers, papers)
        let map = try PaperDocs(app: app).map()
        put(&out.papers, map.filter { m in docs.contains { DocsPy.same($0, m.docId) } }.map(\.paperId))
        put(&out.docs, map.filter { m in out.papers.contains { DocsPy.same($0, m.paperId) } }.map(\.docId))
        if let s = app.sync {
            let g = try s.groups(docs: out.docs, papers: out.papers)
            put(&out.docs, g.docs); put(&out.papers, g.papers)
        }
        out.docs = try out.docs.filter { try get($0) != nil }
        return out
    }
    /// 加进清单或主题＝拿回来：同一篇的各行都取消归档。在交易里调用；回有没有改动
    @discardableResult
    func unarchive(_ same: SamePaper) throws -> Bool {
        var n = 0
        for d in same.docs { n += try db.run("UPDATE docs SET archived_at=NULL, version=version+1 WHERE id=? AND archived_at IS NOT NULL", [d]) }
        return n > 0
    }

    // ---------- 归档 ----------
    // Docs.archive：回 (文档, 预先合成的顺序有没有改变)；调用端之后 playlistsChanged()
    // 归档把这一篇从全部清单移出，手工加入的主题与项目（collection_papers）也一样；同一篇的各行一起归档（条文 7.9 第 6 项）
    public func archive(_ id: String, _ on: Bool) throws -> (doc: [String: Any], queueChanged: Bool) {
        let row = try require(id)
        if (CoreDocs.nonEmpty(row, "archived_at") != nil) == on { return (try view(row), false) }
        let same = try samePaper(docs: [id]), marks = same.docs.map { _ in "?" }.joined(separator: ",")
        let inActive = try db.val("SELECT 1 FROM playlist_items i JOIN playlists p ON p.id=i.playlist_id WHERE i.doc_id IN (\(marks)) AND p.active=1", same.docs) != nil
        let queued = try db.val("SELECT 1 FROM docs WHERE id IN (\(marks)) AND queued != 0", same.docs) != nil
        let now = CoreTime.nowISO()
        try db.tx {
            if on {
                for d in same.docs {
                    try db.run("DELETE FROM playlist_items WHERE doc_id=?", [d])
                    try db.run("UPDATE docs SET archived_at=?, queued=0, queue_pos=NULL, version=version+1, updated_at=? WHERE id=? AND archived_at IS NULL", [now, now, d])
                }
                for p in same.papers { try db.run("DELETE FROM collection_papers WHERE paper_id=?", [p]) }
            } else {
                for d in same.docs { try db.run("UPDATE docs SET archived_at=NULL, version=version+1, updated_at=? WHERE id=? AND archived_at IS NOT NULL", [now, d]) }
            }
        }
        try event("library", "\(on ? "归档" : "取消归档")：\(row.str("title") ?? "None")")
        return (try view(try require(id)), on && (queued || inActive))
    }

    // ---------- 位置与已听范围：节流写入（WriteThrottle）----------
    // 每 5 秒最多写一次；final 立即写。回传这一次有没有写下去
    func throttleSubmit(_ kind: String, _ doc: String, _ payloadIn: Payload, final: Bool) throws -> Bool {
        let key = ThrottleKey(kind: kind, doc: doc)
        var payload = payloadIn
        if case .heard(let r) = payload {
            var prev: [[Int]] = []
            if case .heard(let p)? = pending[key] { prev = p }
            payload = .heard(CoreDocs.mergeRanges(prev + r))
        }
        if pending[key] == nil { pendingOrder.append(key) }
        pending[key] = payload
        if !final, !ready(key, Date().timeIntervalSince1970) { return false }
        try drain(key)
        return true
    }

    private func ready(_ key: ThrottleKey, _ now: Double) -> Bool {
        now >= (retryAfter[key] ?? 0) && now - (lastWrite[key] ?? 0) >= CoreDocs.throttleInterval
    }

    private func drain(_ key: ThrottleKey) throws {
        guard let payload = pending[key] else { return }
        do {
            try throttleWrite(key, payload)
            lastWrite[key] = Date().timeIntervalSince1970
            pending[key] = nil
            retryAfter[key] = nil
            pendingOrder.removeAll { $0 == key }
        } catch {
            // 周期性重试限速；显式保存、退出及换稿仍可立即重试。
            if retryAfter[key] == nil { NSLog("ReaderCore：朗读进度暂未保存，稍后重试。") }
            retryAfter[key] = Date().timeIntervalSince1970 + CoreDocs.throttleInterval
            throw error
        }
    }

    private func throttleWrite(_ key: ThrottleKey, _ payload: Payload) throws {
        try db.tx {
            guard try db.val("SELECT 1 FROM docs WHERE id=?", [key.doc]) != nil else { return }
            switch payload {
            case .pos(let b, let h, let t):
                try db.run("INSERT INTO positions(doc_id, b, h, t, updated_at) VALUES(?,?,?,?,?) "
                           + "ON CONFLICT(doc_id) DO UPDATE SET b=excluded.b, h=excluded.h, t=excluded.t, updated_at=excluded.updated_at", [key.doc, b, h, t, CoreTime.nowISO()])
                try db.run("UPDATE docs SET read_state='reading' WHERE id=? AND read_state='unread'", [key.doc])
            case .heard(let r):
                var old: [[Int]] = []
                if case .arr(let a)? = CoreDocs.jloadPJ(try db.val("SELECT ranges FROM heard WHERE doc_id=?", [key.doc])) {
                    old = a.compactMap { p in p.array.flatMap { $0.count == 2 ? $0.compactMap { $0.pureInt } : nil } }.filter { $0.count == 2 }
                }
                let merged = PJ.arr(CoreDocs.mergeRanges(old + r).map { .arr($0.map { .int($0) }) })
                try db.run("INSERT INTO heard(doc_id, ranges) VALUES(?,?) ON CONFLICT(doc_id) DO UPDATE SET ranges=excluded.ranges", [key.doc, merged.dumps(compact: true)])
            }
        }
    }
    // 还没写入的都写下去；dueOnly：只写距上次写入满 5 秒的
    public func throttleFlush(dueOnly: Bool = false) {
        sync {
            let now = Date().timeIntervalSince1970
            for key in pendingOrder where !dueOnly || ready(key, now) {
                do { try drain(key) } catch { continue } // drain 已保留本次内容，其他文档仍可写入。
            }
        }
    }

    // 接收同步记录前，落盘失败时先保留待写内容，以免 forgetPositions 丢掉它。
    func flushBeforeReceive() throws {
        try sync { for key in pendingOrder { try drain(key) } }
    }

    func acceptedRemoteResets(_ ids: Set<String>) {
        sync {
            let stamp = DispatchTime.now().uptimeNanoseconds
            for id in ids { progressBarrier[id] = stamp }
        }
    }

    // 换稿后坐标系就变了。旧进度必须写成功并与笔记一起重映射，否则暂缓这一次替换。
    func flushBeforeRemap(_ doc: String) throws {
        try sync {
            for key in pendingOrder where key.doc == doc { try drain(key) }
        }
    }

    public func throttleDrop(_ doc: String) {
        sync {
            for kind in ["pos", "heard"] {
                let key = ThrottleKey(kind: kind, doc: doc)
                pending[key] = nil; lastWrite[key] = nil; retryAfter[key] = nil
            }
            pendingOrder.removeAll { $0.doc == doc }
        }
    }
    func pendingPosition(_ doc: String) -> (b: Int, h: String?, t: String?)? {
        if case .pos(let b, let h, let t)? = pending[ThrottleKey(kind: "pos", doc: doc)] { return (b, h, t) }
        return nil
    }

    // ---------- 调度器里和文档有关的部分（Scheduler.set_playhead／_switch）----------
    // 作用中窗口的播放位置。回传有没有被调度（没有带 client 的、被别的窗口取代的：只写位置，回 false）
    public func setPlayhead(_ doc: String, b: Int, client: String?, n: Int?, playing: Bool) throws -> Bool {
        positions[doc] = (b, n)
        guard let client, !client.isEmpty, activeClientId == nil || client == activeClientId else { return false }
        let was = current.map(self.playing) ?? false
        playheads[doc] = (b, Date().timeIntervalSince1970, client, playing)
        let switched = doc != current
        if switched {
            // 换篇。Python 这里还会在「旧的那篇有预先合成的工作没做完」时记一笔「已不是这篇，停止预先合成」：
            // 偏好 synth_on_play 开着（默认）时旧的那篇刚被移出 started，一定没有工作，不会记；关着时要问合成的计划（还没搬），这里不记
            let old = current
            current = doc
            if let old { started.remove(old) }
            started.remove(doc)
            try db.tx { try db.run("INSERT INTO meta(key, value) VALUES('current_doc', ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", [PJ.str(doc).dumps(compact: true)]) }
        }
        if playing { started.insert(doc) }
        // 朗读停下（暂停或换篇）：朗读时留着没落的远端位置这时落下去
        if was, !self.playing(doc) || switched { app.sync?.landSoon() }
        poke("playhead", replanRog: switched)
        return true
    }
    /// 这一篇正在本机朗读。两端同步落库时不动它的朗读位置，停下之后再落
    func playing(_ doc: String) -> Bool { current == doc && playheads[doc]?.playing == true }
    /// 两端同步落了这几篇的位置：内存里记着的位置与还没写下的位置作废，否则会把落下的盖回去
    func forgetPositions(_ ids: Set<String>) {
        sync {
            for d in ids where !playing(d) {
                positions[d] = nil
                let k = ThrottleKey(kind: "pos", doc: d)
                pending[k] = nil; retryAfter[k] = nil; pendingOrder.removeAll { $0 == k }
            }
        }
    }
    // 这篇被删除（Scheduler.forget）
    public func forgetPlayhead(_ doc: String) throws {
        playheads[doc] = nil; started.remove(doc); positions[doc] = nil
        if current == doc { current = nil; try db.tx { try db.run("DELETE FROM meta WHERE key='current_doc'") } }
        poke("forget", replanRog: true)
    }

    // ---------- 朗读稿（Scripts 的只读部分）----------
    // Scripts.active_version：作用中的朗读稿版本＝r<PARSER_REV>-＋（全域朗读规则、这篇有效的朗读语言、阅读模式）的哈希
    public func scriptsActiveVersion(_ doc: Row) throws -> String {
        let rules = try rules()
        var picked: [(String, PJ)] = []
        for k in CoreDocs.ruleKeys {
            guard let v = rules[k] else { throw docsServerError("'\(k)'") }
            picked.append((k, v))
        }
        let lang = (doc.int("bilingual") ?? 0) != 0 ? (doc.str("lang") ?? "") : "all"
        var key: [(String, PJ)] = [("rules", .obj(picked)), ("lang", .str(lang))]
        let mode = CoreDocs.nonEmpty(doc, "read_mode") ?? "all"
        if mode != "all", let sec = try sections(doc.str("id") ?? ""), case .arr(let emp)? = sec["empirical"] {
            var skip: [String] = []
            for e in emp { guard let s = e.string else { throw docsServerError("'<' not supported between instances") }; skip.append(s) }
            key.append(("mode", .str(mode))); key.append(("skip", .arr(DocsPy.sorted(skip).map { .str($0) })))
        }
        return "r\(parserRev)-" + DocsPy.sha1Hex(PJ.obj(key).dumps(compact: true, sortKeys: true)).prefix(8)
    }
    // Scripts.status：作用中的版本、两个家族各自登记了没有、是否过期
    public func scriptsStatus(_ doc: Row) throws -> [String: Any] {
        let ver = try scriptsActiveVersion(doc)
        var rows: [String: Row] = [:]
        for r in try db.all("SELECT family, content_hash, registered_at FROM scripts WHERE doc_id=? AND script_version=?", [doc.str("id") ?? "", ver]) { if let f = r.str("family") { rows[f] = r } }
        var fams: [String: Any] = [:]
        for f in CoreDocs.families {
            if let r = rows[f] { fams[f] = ["registered": true, "stale": !CoreDocs.pyEq(r["content_hash"], doc["content_hash"]), "registered_at": CoreDocs.orNull(r, "registered_at")] }
            else { fams[f] = ["registered": false] }
        }
        return ["script_version": ver, "families": fams]
    }
    // Scripts.active 的语音片段（[{t, s?, b?, i?}]）；没有登记回 nil。解析后的结果按登记时间缓存
    public func scriptsActiveSegments(_ doc: Row, _ family: String) throws -> [[String: Any]]? {
        let id = doc.str("id") ?? "", ver = try scriptsActiveVersion(doc)
        guard let row = try db.one("SELECT content_hash, registered_at FROM scripts WHERE doc_id=? AND family=? AND script_version=?", [id, family, ver]) else { return nil }
        let key = "\(id)\u{0}\(family)\u{0}\(ver)", stamp = "\(row.str("registered_at") ?? "")\u{0}\(row.str("content_hash") ?? "")"
        if let hit = segCache[key], hit.stamp == stamp { return hit.segs }
        let raw = try db.val("SELECT segments FROM scripts WHERE doc_id=? AND family=? AND script_version=?", [id, family, ver]) as? String
        let segs = (raw.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) } as? [[String: Any]]) ?? []
        if segCache.count > 128 { segCache.removeAll() }
        segCache[key] = (stamp, segs)
        return segs
    }
    // Coverage._start：播放位置所在的语音片段序号（页面送来的 n 优先，否则依锚点找）；没有位置回 (0, nil)
    public func coverageStart(_ doc: Row, _ segs: [[String: Any]]) throws -> (k: Int, b: Int?) {
        let id = doc.str("id") ?? ""
        var b: Int?, h: String?, t: String?
        if let p = pendingPosition(id) { (b, h, t) = (p.b, p.h, p.t) }
        else if let r = try db.one("SELECT b, h, t FROM positions WHERE doc_id=?", [id]) { (b, h, t) = (r.int("b"), r.str("h"), r.str("t")) }
        guard let b else { return (0, nil) }
        if let ph = positions[id], let n = ph.n, ph.b == b, n < segs.count { return (n, b) }
        return (try DocsMD.positionSegment(segs, b, h, t), b)
    }
    // _reading_sections：每个原始区块所在的节（唯一的一级标题不算）。依（文档、内容哈希）缓存
    private func readingSectionsOf(_ doc: Row) throws -> [String?] {
        let id = doc.str("id") ?? ""
        let key = "\(id)\u{0}\(doc.str("content_hash") ?? "\u{1}")"
        if let hit = readingSections[key] { return hit }
        var md = ""
        do { md = try text(id).text } catch is ApiError { md = "" }
        let blocks = DocsMD.blocks(md)
        let titleH1 = blocks.filter { $0.0 == "h1" }.count == 1
        var out: [String?] = [], cur: String?
        for (kind, text) in blocks {
            if kind.hasPrefix("h"), Int(kind.dropFirst()) != nil, !(titleH1 && kind == "h1") { cur = DocsMD.sectionLabel(text) }
            out.append(cur)
        }
        if readingSections.count > 512 { readingSections.removeAll() }
        readingSections[key] = out
        return out
    }
    // reading_of：阅读位置 {doc_id: {b, sec, pct}}（只有有播放位置的文档）
    public func readingOf(_ idsIn: [String]) throws -> Reading {
        var ids: [String] = [], seenIDs: Set<String> = []
        for i in idsIn where !i.isEmpty && !seenIDs.contains(i) { ids.append(i); seenIDs.insert(i) }
        if ids.isEmpty { return [:] }
        let marks = ids.map { _ in "?" }.joined(separator: ",")
        var out: Reading = [:]
        for p in try db.all("SELECT doc_id, b FROM positions WHERE doc_id IN (\(marks)) AND b IS NOT NULL", ids) {
            guard let did = p.str("doc_id"), let pb = p.int("b"), let doc = try get(did) else { continue }
            var pct: Int?, b = pb
            if let fam = voiceFamily(doc.str("voice")), let segs = try scriptsActiveSegments(doc, fam), !segs.isEmpty {
                var ws: [Double] = []
                for s in segs { guard let t = s["t"] as? String else { throw docsServerError("'t'") }; ws.append(DocsMD.weight(t)) }
                let total = DocsMD.pySum(ws[...])
                let (start, sb) = try coverageStart(doc, segs)
                b = sb ?? pb
                if total != 0 { pct = min(99, Int((100 * DocsMD.pySum(ws[..<max(0, min(start, ws.count))]) / total).rounded(.toNearestOrEven))) }
            }
            let secs = try readingSectionsOf(doc)
            out[did] = ["b": b, "sec": (b >= 0 && b < secs.count ? secs[b] : nil) as Any? ?? NSNull(), "pct": pct as Any? ?? NSNull()]
        }
        return out
    }

    // ---------- Paper Library 的文献 ↔ 文档（PaperDocs 的只读部分）----------
    struct PaperInfo { let hasPDF: Bool, hasBilingual: Bool, hasSummary: Bool, titleZh: String
                       var title = "", authors = "", year = 0, type = "", source = "" }   // 题录以书库为准（K1），出处按类型给（K2）
    // PaperDocs.mapping：meta 里 paperdoc:<文档 id> 记的 {paper_id, source, note, raw, raw_available, linked…}
    public func paperMappingJSON(_ docId: String) throws -> [String: Any]? { try paperMapping(docId).map { PJ.obj($0.map { ($0.key, $0.value) }).any as? [String: Any] ?? [:] } }
    func paperMapping(_ docId: String) throws -> [String: PJ]? {
        guard case .obj(let o)? = CoreDocs.jloadPJ(try db.val("SELECT value FROM meta WHERE key=?", ["paperdoc:" + docId])) else { return nil }
        var d: [String: PJ] = [:]
        for (k, v) in o { d[k] = v }
        return (d["paper_id"]?.truthy ?? false) ? d : nil
    }
    // PaperDocs.paper_of：阅读稿在书库里的文献（linked 的不算）
    public func paperOf(_ docId: String) throws -> String? {
        guard let m = try paperMapping(docId), !(m["linked"]?.truthy ?? false) else { return nil }
        return m["paper_id"]?.string ?? m["paper_id"]?.pyStr
    }
    var paperRoot: String {
        let root = PaperDocs.root(app)
        let p = DocsPy.expandUser(root)
        let parts = DocsPy.parts(p)
        return (DocsPy.hasPrefix(p, "/") ? "/" : "") + parts.joined(separator: "/")
    }
    // paperlib 的 _str
    private static func plStr(_ v: PJ?) -> String {
        switch v {
        case .str(let s)?: return DocsPy.strip(s)
        case .int?, .big?, .float?: return v!.pyStr
        case .arr(let a)?: return a.map { plStr($0) }.filter { !$0.isEmpty }.joined(separator: ", ")
        default: return ""
        }
    }
    // paperlib 的 _read_json：不存在、坏掉、在 iCloud 尚未下载都回 nil
    private static func plReadJSON(_ path: String) -> PJ? {
        guard let st = DocsPy.st(path), st.flags & DocsPy.dataless == 0, let d = try? DocsPy.readBytes(path), let v = PJ.parse(String(decoding: d, as: UTF8.self)) else { return nil }
        switch v { case .obj, .arr: return v; default: return nil }
    }
    // 书库索引（PaperLib.index）里这一篇的那几栏。Python 是整库建一次索引放着；这里只看要的这一篇，20 秒内不重看
    func paperInfo(_ pid: String) -> PaperInfo? {
        let now = Date().timeIntervalSince1970
        if let hit = paperCache[pid], now - hit.at < 20 { return hit.info }
        let info = buildPaperInfo(pid, now)
        if paperCache.count > 4096 { paperCache.removeAll() }
        paperCache[pid] = (now, info)
        return info
    }
    private func buildPaperInfo(_ pid: String, _ now: Double) -> PaperInfo? {
        let papers = paperRoot + "/papers"
        if paperNames == nil || now - paperNames!.at >= 20 {
            paperNames = (now, Set((DocsPy.listDir(papers) ?? []).map { Array($0.utf8) }))
        }
        guard paperNames!.names.contains(Array(pid.utf8)), !DocsPy.hasPrefix(pid, "."), CoreDocs.rePaperID.match(pid) != nil else { return nil }
        let folder = papers + "/" + pid
        guard DocsPy.lst(folder)?.isDir ?? false else { return nil }
        let lib = CoreFiles.shared(app).lib
        let files = Set(((DocsPy.listDir(folder) ?? []) + Array(lib.localNames(pid))).map { Array($0.utf8) })
        func has(_ n: String) -> Bool { files.contains(Array(n.utf8)) }
        var meta: PJ = .obj([])
        if has("meta.json"), let m = CoreDocs.plReadJSON(folder + "/meta.json"), case .obj = m { meta = m }
        // library.db 的 papers 表里这一篇的 pdf_count（先按文件夹名找，再按 meta.paper_id）
        var rowFound = false, pdfCount: PJ = .null
        let dbPath = paperRoot + "/library.db"
        if DocsPy.isFile(dbPath) {
            var h: OpaquePointer?
            if sqlite3_open_v2(dbPath, &h, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let h {
                sqlite3_busy_timeout(h, 5000)
                var cols: Set<String> = []
                var st: OpaquePointer?
                if sqlite3_prepare_v2(h, "PRAGMA table_info(papers)", -1, &st, nil) == SQLITE_OK {
                    while sqlite3_step(st) == SQLITE_ROW { if let c = sqlite3_column_text(st, 1) { cols.insert(String(cString: c)) } }
                }
                sqlite3_finalize(st)
                let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                if cols.contains("paper_id") {
                    for key in [pid, CoreDocs.plStr(meta["paper_id"])] where !rowFound && !key.isEmpty {
                        var q: OpaquePointer?
                        let sql = "SELECT \(cols.contains("pdf_count") ? "pdf_count" : "NULL") FROM papers WHERE paper_id=?"
                        if sqlite3_prepare_v2(h, sql, -1, &q, nil) == SQLITE_OK {
                            sqlite3_bind_text(q, 1, key, -1, transient)
                            while sqlite3_step(q) == SQLITE_ROW {
                                rowFound = true
                                switch sqlite3_column_type(q, 0) {
                                case SQLITE_INTEGER: pdfCount = .int(Int(sqlite3_column_int64(q, 0)))
                                case SQLITE_FLOAT: pdfCount = .float(sqlite3_column_double(q, 0))
                                case SQLITE_NULL: pdfCount = .null
                                default: pdfCount = .str(sqlite3_column_text(q, 0).map { String(cString: $0) } ?? "")
                                }
                            }
                        }
                        sqlite3_finalize(q)
                    }
                }
            }
            sqlite3_close(h)
        }
        var hasPDF = rowFound ? pdfCount.truthy : false
        if !hasPDF && has("pdfs") { hasPDF = PaperLib.hasPDFFile(in: folder) }
        // 章节自己没有 PDF、记了在书里的起止页：书有 PDF 就算有（K3，与 PaperLib.chapterSource 同一个条件）
        if !hasPDF, case .int(let a)? = meta["page_start_in_book"], case .int(let b)? = meta["page_end_in_book"], a >= 1, b >= a {
            let book = CoreDocs.plStr(meta["parent_book_id"])
            if !book.isEmpty, book != pid, CoreDocs.rePaperID.match(book) != nil {
                hasPDF = PaperLib.hasPDFFile(in: papers + "/" + book)
            }
        }
        let bilingual = files.contains { f in f.starts(with: Array("bilingual".utf8)) && f.reversed().starts(with: Array(".md".utf8).reversed()) }
        let title = CoreDocs.plStr(meta["title_zh"])
        var info = PaperInfo(hasPDF: hasPDF, hasBilingual: bilingual, hasSummary: has("summary.json"), titleZh: title.isEmpty ? lib.localTitle(pid) : title)
        // 题录：书库条目的 meta.json（与 PaperLib.build 同一套取法）
        func first(_ keys: String...) -> String { keys.lazy.map { CoreDocs.plStr(meta[$0]) }.first { !$0.isEmpty } ?? "" }
        info.title = first("title", "title_en")
        var who = CoreDocs.plStr(meta["authors"])
        if case .arr? = meta["authors"] {} else if who.contains("|") || who.contains(";") || who.contains("；") {
            who = who.split(whereSeparator: { $0 == "|" || $0 == ";" || $0 == "；" }).map { DocsPy.strip(String($0)) }.filter { !$0.isEmpty }.joined(separator: ", ")
        }
        info.authors = who
        info.year = PLPy.yearInt(first("year"))
        let kind = first("type")
        info.type = kind.isEmpty ? "untyped" : kind
        let parentId = first("parent_book_id")
        var parent: String?
        if !parentId.isEmpty, CoreDocs.rePaperID.match(parentId) != nil, let pm = CoreDocs.plReadJSON(papers + "/" + parentId + "/meta.json"), case .obj = pm {
            let t = CoreDocs.plStr(pm["title"]); parent = t.isEmpty ? nil : t
        }
        var idx: Int?
        if parent != nil, case .int(let n)? = meta["chapter_idx"], n >= 0, n < 2000 { idx = n }
        info.source = PaperLib.sourceLine(type: info.type, journal: first("journal", "venue"), publisher: first("publisher"), bookTitle: parent ?? first("book_title"),
                                          chapterIdx: idx, title: info.title)
        return info
    }
    // PaperDocs.view_extra：文档记录多带的一栏 paper；这篇不是书库的文献回 nil
    public func paperViewExtra(_ docId: String) throws -> [String: Any]? {
        guard let m = try paperMapping(docId) else { return nil }
        let pid = m["paper_id"]?.string ?? ""
        let linked = m["linked"]?.truthy ?? false
        let p = paperInfo(pid)
        let has: Any = p.map { ["pdf": $0.hasPDF, "bilingual": $0.hasBilingual || linked, "summary": $0.hasSummary] as [String: Any] } ?? NSNull()
        var titleZh = p?.titleZh ?? ""
        if titleZh.isEmpty {                 // 书目没有中文题名：用摘要里的
            let dir = paperRoot + "/papers/" + pid
            if CoreDocs.rePaperID.match(pid) != nil, !pid.contains(".."), DocsPy.isDir(dir), let path = try? CoreFiles.shared(app).lib.summaryPath(pid), DocsPy.isFile(path),
               let d = try? DocsPy.readBytes(path), let s = String(data: d, encoding: .utf8), let v = PJ.parse(s) {
                switch v {
                case .obj: let t = v.get("title_zh"); titleZh = t.truthy ? DocsPy.strip(t.pyStr) : ""
                default: titleZh = ""
                }
            }
        }
        return ["id": m["paper_id"]?.any ?? NSNull(), "source": m["source"]?.any ?? NSNull(), "note": m["note"]?.any ?? NSNull(), "raw": m["raw"]?.truthy ?? false,
                "raw_available": m["raw_available"]?.truthy ?? false, "linked": linked, "title_zh": titleZh, "has": has,
                // 书库条目的题录（题录以书库为准）
                "biblio": ["title": p?.title ?? "", "authors": p?.authors ?? "", "year": p?.year ?? 0, "type": p?.type ?? "", "source_line": p?.source ?? ""] as [String: Any]]
    }

    // ---------- 清单里和文档有关的部分（Playlists）----------
    public func playlistsActiveID() throws -> String? { try db.val("SELECT id FROM playlists WHERE active=1 ORDER BY updated_at DESC LIMIT 1") as? String }
    // Docs.queue：预先合成的各篇（依顺序）
    public func queue() throws -> [[String: Any]] { try db.all("SELECT * FROM docs WHERE queued=1 ORDER BY queue_pos, created_at").map { try view($0) } }
    // Docs.set_queue：预先合成的顺序＝ids
    @discardableResult
    public func setQueue(_ ids: [String]) throws -> [[String: Any]] {
        try db.tx {
            let cur = try db.all("SELECT id FROM docs WHERE queued=1").compactMap { $0.str("id") }
            for i in cur where !ids.contains(i) { try db.run("UPDATE docs SET queued=0, queue_pos=NULL WHERE id=?", [i]) }
            for (k, i) in ids.enumerated() { try db.run("UPDATE docs SET queued=1, queue_pos=? WHERE id=?", [Double(k), i]) }
        }
        return try queue()
    }
    // Playlists.sync_queue：预先合成的顺序＝预先合成的清单里还没读完的各篇。没有预先合成的清单时不动。回传有没有改变
    public func playlistsSyncQueue() throws -> Bool {
        guard let pid = try playlistsActiveID() else { return false }
        let rows = try db.all("SELECT i.doc_id, d.read_state FROM playlist_items i JOIN docs d ON d.id=i.doc_id WHERE i.playlist_id=? ORDER BY i.pos, i.added_at", [pid])
        let ids = rows.filter { $0.str("read_state") != "done" }.compactMap { $0.str("doc_id") }
        let cur = try db.all("SELECT id FROM docs WHERE queued=1 ORDER BY queue_pos, created_at").compactMap { $0.str("id") }
        if ids == cur { return false }
        try setQueue(ids)
        return true
    }
    // Playlists.after_doc_patch：标为已读／未读之后，预先合成的顺序跟着变
    public func playlistsAfterDocPatch(hasReadState: Bool) throws -> Bool {
        guard hasReadState else { return false }
        let changed = try playlistsSyncQueue()
        if changed { try playlistsChanged(true) }
        return changed
    }
    // Playlists.changed：修订号加一、（顺序变了就）让调度器重新计划、推事件流 playlists
    public func playlistsChanged(_ queueChanged: Bool) throws {
        playlistsRev += 1
        if queueChanged { poke("queue", replanRog: true) }
        onPublish?("playlists", ["rev": playlistsRev, "active": try playlistsActiveID() as Any? ?? NSNull(), "queue_changed": queueChanged])
    }
    // Playlists.name_parts：名称的三个字段（分组、名称、英文名）
    public func playlistNameParts(_ row: Row) throws -> [String: Any] {
        let name = row.str("name") ?? ""
        if let v = CoreDocs.jloadPJ(try db.val("SELECT value FROM meta WHERE key=?", ["plname:" + (row.str("id") ?? "")])), case .obj = v,
           v.get("of").equals(name), let title = v.get("title").string, !title.isEmpty {
            return ["group": v.get("group").truthy ? v.get("group").any : "", "title": title, "en": v.get("en").truthy ? v.get("en").any : ""]
        }
        let (g, sep, t) = DocsPy.partition(name, "｜")
        if sep, !DocsPy.strip(g).isEmpty, !DocsPy.strip(t).isEmpty { return ["group": DocsPy.strip(g), "title": DocsPy.strip(t), "en": ""] }
        return ["group": "", "title": name, "en": ""]
    }
    // Playlists.view
    public func playlistView(_ row: Row, _ ids: [String]) throws -> [String: Any] {
        let n = try playlistNameParts(row)
        let origin = CoreDocs.jloadPJ(row["origin"])
        return ["id": CoreDocs.orNull(row, "id"), "name": CoreDocs.orNull(row, "name"), "group": n["group"] ?? "", "title": n["title"] ?? "", "en": n["en"] ?? "",
                "active": (row.int("active") ?? 0) != 0, "origin": (origin?.truthy ?? false) ? origin!.any : [String: Any](),
                "created_at": CoreDocs.orNull(row, "created_at"), "updated_at": CoreDocs.orNull(row, "updated_at"), "count": ids.count, "items": ids]
    }
    // Playlists.payload：GET /playlists 的回应（全部清单、临时文章、已归档、每篇的文档记录）
    public func playlistsPayload() throws -> [String: Any] {
        let rows = try db.all("SELECT * FROM playlists ORDER BY pos IS NULL, pos, created_at, id")
        var items: [String: [String]] = [:]
        for r in try db.all("SELECT playlist_id, doc_id FROM playlist_items ORDER BY pos, added_at") { if let p = r.str("playlist_id"), let d = r.str("doc_id") { items[p, default: []].append(d) } }
        var lists: [[String: Any]] = [], listed: [String] = [], active: String?
        for r in rows {
            let ids = items[r.str("id") ?? ""] ?? []
            lists.append(try playlistView(r, ids)); listed += ids
            if active == nil, (r.int("active") ?? 0) != 0 { active = r.str("id") }
        }
        var unlisted = try db.all("SELECT d.id FROM docs d LEFT JOIN positions p ON p.doc_id = d.id WHERE d.archived_at IS NULL "
                                  + "AND d.id NOT IN (SELECT doc_id FROM playlist_items) ORDER BY p.updated_at IS NULL, p.updated_at DESC, d.title").compactMap { $0.str("id") }
        let archived = try db.all("SELECT id FROM docs WHERE archived_at IS NOT NULL ORDER BY archived_at DESC").compactMap { $0.str("id") }
        var ids: [String] = [], seenIDs: Set<String> = []
        for i in listed + unlisted + archived where !seenIDs.contains(i) { ids.append(i); seenIDs.insert(i) }
        let collDocs = try CoreCollections.docIds(db)                         // 主题、项目的说明页不算未归入清单的文章
        unlisted = try unlisted.filter { try paperOf($0) == nil && !collDocs.contains($0) }
        var docs: [String: Any] = [:]
        if !ids.isEmpty {
            var recs: [String: Row] = [:], recOrder: [String] = []
            for r in try db.all("SELECT * FROM docs WHERE id IN (\(ids.map { _ in "?" }.joined(separator: ",")))", ids) { if let i = r.str("id") { recs[i] = r; recOrder.append(i) } }
            let reading = try readingOf(recOrder)
            var counts: [String: Any] = [:]
            for r in try db.all("SELECT doc_id, COUNT(*) AS n FROM notes WHERE deleted_at IS NULL GROUP BY doc_id") { if let d = r.str("doc_id") { counts[d] = r["n"] } }
            for did in ids {
                guard let r = recs[did] else { continue }
                var v = try view(r, reading: reading)
                v["reading"] = reading[did] ?? NSNull()
                v["notes"] = counts[did] ?? 0
                v["file"] = fileStatus(r)
                v["where"] = CoreDocs.nonEmpty(r, "path").map { DocsPy.tildePath($0) as Any } ?? NSNull()
                docs[did] = v
            }
        }
        return ["rev": playlistsRev, "active": active as Any? ?? NSNull(), "playlists": lists,
                "unlisted": unlisted.filter { docs[$0] != nil }, "archived": archived.filter { docs[$0] != nil }, "docs": docs]
    }
}
