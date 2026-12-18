import Foundation
#if canImport(AppKit)
import AppKit
#endif

// 「壳」这一组的运行时：原来由 Python 进程自己做、搬进应用之后要由宿主应用提供或可以替换的几样东西。
//   opener        在访达里显示一个文件或文件夹（open -R），或者用系统的应用打开它（open）。默认用 NSWorkspace；检查时换成只记不开的记录器
//   folderPicker  叫出选文件夹的对话框（Library.pick_folder）。默认在主线程上用 NSOpenPanel；检查时换成替身
//   onExit        POST exit（不是 dry_run）做完之后调用：内核不结束进程，由应用决定要不要退出
//   webRoot       网页资源所在的文件夹（reader-core.js 与 ui/*.js、ui/*.css）。默认是应用包里的 Resources/server
// 开发实例（CoreDocs.dev，对应 Python 的 --dev）照 Python：不开访达（READER_DEV_REVEAL=1 才开），对话框可以用 READER_DEV_PICK_FOLDER 代替。
public final class CoreShell: @unchecked Sendable {
    public enum OpenMode: String, Sendable { case reveal, open }
    public typealias Opener = @Sendable (_ path: String, _ mode: OpenMode) throws -> Void
    public typealias FolderPicker = @Sendable () throws -> String?

    public let app: CoreApp
    let docs: CoreDocs
    private let lock = NSLock()
    private var _opener: Opener = CoreShell.systemOpen
    private var _picker: FolderPicker = CoreShell.systemPickFolder
    private var _onExit: (@Sendable () -> Void)?
    private var _webRoot: URL
    private var _exitDelay = 0.4
    private var _exited = false

    private static let regLock = NSLock()
    private static var instances: [ObjectIdentifier: CoreShell] = [:]
    public static func shared(_ app: CoreApp) -> CoreShell {
        regLock.lock(); defer { regLock.unlock() }
        if let c = instances[ObjectIdentifier(app)] { return c }
        let c = CoreShell(app)
        instances[ObjectIdentifier(app)] = c
        return c
    }
    private init(_ app: CoreApp) {
        self.app = app
        docs = CoreDocs.shared(app)
        _webRoot = CoreShell.defaultWebRoot()
    }

    private func locked<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }
    public var opener: Opener { get { locked { _opener } } set { locked { _opener = newValue } } }
    public var folderPicker: FolderPicker { get { locked { _picker } } set { locked { _picker = newValue } } }
    public var onExit: (@Sendable () -> Void)? { get { locked { _onExit } } set { locked { _onExit = newValue } } }
    public var webRoot: URL { get { locked { _webRoot } } set { locked { _webRoot = newValue } } }
    // 回应送出之后隔多久才调用 onExit（Python 的 schedule_exit 等 0.4 秒）
    public var exitDelay: Double { get { locked { _exitDelay } } set { locked { _exitDelay = newValue } } }
    // POST exit（不是 dry_run）做过了：调度已经停下。应用不退出、要接着用时调用 resume()
    public var exited: Bool { locked { _exited } }
    func markExited() { locked { _exited = true } }
    public func resume() { locked { _exited = false }; CoreSynth.shared(app).start() }

    public var dev: Bool { docs.dev }

    // ---------- 默认的实现 ----------
    // 网页资源：READER_WEB_ROOT；READER_ROOT/v2dev（包被抄到别处开发、双副本比对时）；应用包里的 Resources/server；这份源码旁边的 v2dev
    static func defaultWebRoot() -> URL {
        let env = ProcessInfo.processInfo.environment
        var places: [String] = []
        if let p = env["READER_WEB_ROOT"], !p.isEmpty { places.append(p) }
        if let r = env["READER_ROOT"], !r.isEmpty { places.append(r + "/v2dev") }
        if let r = Bundle.main.resourcePath { places.append(r + "/server") }
        #if DEBUG
        var here = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { here.deleteLastPathComponent() }           // …/論文朗讀器
        places.append(here.appendingPathComponent("v2dev").path)
        #endif
        let hit = places.first { DocsPy.isFile($0 + "/reader-core.js") } ?? places.last ?? Bundle.main.bundleURL.appendingPathComponent("server").path
        return URL(fileURLWithPath: hit, isDirectory: true)
    }

    public struct OpenFailed: Error, CustomStringConvertible { public let description: String; public init(_ d: String) { description = d } }

    static let systemOpen: Opener = { path, mode in
        #if canImport(AppKit)
        let url = URL(fileURLWithPath: path)
        switch mode {
        case .reveal: NSWorkspace.shared.activateFileViewerSelecting([url])
        case .open: if !NSWorkspace.shared.open(url) { throw OpenFailed("打不开 \(path)") }
        }
        #else
        throw OpenFailed("这个平台没有访达")
        #endif
    }

    // 选文件夹的对话框。取消回 nil。没有在跑的图形应用（命令行、检查程序）时不叫对话框，直接报错
    static let systemPickFolder: FolderPicker = {
        #if canImport(AppKit)
        @MainActor func ask() -> String? {
            let p = NSOpenPanel()
            p.canChooseDirectories = true; p.canChooseFiles = false; p.allowsMultipleSelection = false; p.canCreateDirectories = false
            p.message = "选择要加入书库的文件夹"; p.prompt = "选择"
            return p.runModal() == .OK ? p.url?.path : nil
        }
        if Thread.isMainThread {
            return try MainActor.assumeIsolated {
                guard NSApp != nil else { throw OpenFailed("没有图形界面") }
                return ask()
            }
        }
        var running = false
        // 主线程没有在跑事件循环（命令行程序）时 main.sync 会一直等下去：先确认有应用在跑
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.main.async { running = NSApp != nil && NSApp.isRunning; sem.signal() }
        guard sem.wait(timeout: .now() + 2) == .success, running else { throw OpenFailed("没有图形界面") }
        var out: String?
        DispatchQueue.main.sync { out = ask() }
        return out
        #else
        throw OpenFailed("这个平台没有选文件夹的对话框")
        #endif
    }

    // ---------- Library.pick_folder ----------
    func pickFolder() throws -> String? {
        let env = ProcessInfo.processInfo.environment
        if dev, let v = env["READER_DEV_PICK_FOLDER"] { return v.isEmpty ? nil : v }
        let raw: String?
        do { raw = try folderPicker() }
        catch let e as ApiError { throw e }
        catch { throw ApiError(500, "无法打开选择文件夹的对话框：" + DocsPy.prefix(DocsPy.strip("\(error)"), 200)) }
        guard let s = raw else { return nil }
        let t = DocsPy.strip(s)
        return t.isEmpty ? nil : t
    }

    // ---------- 路径 ----------
    // str(Path(s))：连着的斜线并成一个、去掉「.」的一节和结尾的斜线（开头正好两个斜线时 pathlib 会留着）
    static func pathStr(_ s: String) -> String {
        if s.isEmpty { return "." }
        let abs = DocsPy.hasPrefix(s, "/")
        let two = DocsPy.hasPrefix(s, "//") && !DocsPy.hasPrefix(s, "///")
        let parts = DocsPy.split(s, "/").filter { !$0.isEmpty && $0 != "." }
        if abs { return (two ? "//" : "/") + parts.joined(separator: "/") }
        return parts.isEmpty ? "." : parts.joined(separator: "/")
    }
    // Path.mkdir(parents=True, exist_ok=True)
    static func mkdirs(_ path: String) throws {
        if DocsPy.isDir(path) { return }
        do { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true) }
        catch {
            let code = Int32((error as NSError).userInfo[NSUnderlyingErrorKey].flatMap { ($0 as? NSError)?.code } ?? Int(EEXIST))
            throw docsServerError(DocsOSError(code: DocsPy.exists(path) ? EEXIST : code, path: path).pythonText)
        }
    }
    // _latest_archive：最近一次封存的文件夹（还没封存过就是封存的上层文件夹本身）
    func latestArchive() -> String {
        let base = CoreAudio.shared(app).archiveBase()
        guard DocsPy.isDir(base), let names = DocsPy.listDir(base) else { return base }
        func tail(_ n: String) -> String { DocsPy.str(DocsPy.sc(n).suffix(8)) }
        // glob 不列「.」开头的名字；新的前缀在前、旧的在后，按名字最后 8 个字（日期）稳定排序
        let found = [CoreAudio.archivePrefix, CoreShell.archivePrefixOld].flatMap { pre in DocsPy.sorted(names.filter { DocsPy.hasPrefix($0, pre) }) }
        let sorted = found.enumerated().sorted { a, b in
            let x = tail(a.element), y = tail(b.element)
            return DocsPy.same(x, y) ? a.offset < b.offset : DocsPy.less(x, y)
        }
        return sorted.last.map { base + "/" + $0.element } ?? base
    }
    static let archivePrefixOld = "論文朗讀器_封存音訊_"
    static let importDirDefault = "~/Documents/論文朗讀器/PDF 轉換"
    // ImportJobs.dir：偏好 import_dir；没设时开发实例放在自己的数据文件夹
    func importDir() throws -> String {
        if !PreviewServices.previewBundle, let p = try SettingsPrefs(app: app).all()["import_dir"] as? String, !p.isEmpty { return CoreShell.pathStr(DocsPy.expandUser(p)) }
        return dev ? docs.dataPath("PDF 转换") : CoreShell.pathStr(DocsPy.expandUser(CoreShell.importDirDefault))
    }

    // ---------- 在访达显示 ----------
    // r_reveal 的后半、_reveal_path：key 是回应里的那个字（opened／revealed）
    func reveal(_ path: String, key: String) throws -> [String: Any] {
        if dev && !PreviewServices.runningNext && ProcessInfo.processInfo.environment["READER_DEV_REVEAL"] != "1" { return [key: false, "dev": true, "path": path] }
        do { try opener(path, .reveal) }
        catch { throw ApiError(500, "无法在 Finder 显示：\(error)", ["path": path]) }
        return [key: true, "path": path]
    }

    // ---------- 文件夹 → 清单的默认名称（readable_folder_name、_clean_folder_name）----------
    static let reFolderDate = DocsPy.Regex("(?:19|20)\\d{2}[-_.]?\\d{2}[-_.]?\\d{2}")
    static let reVersion = DocsPy.Regex("^v\\d+\\z", ignoreCase: true)
    static let folderNameFormat: Set<String> = ["含圖表", "含圖", "分篇", "中英對照", "中英", "對照", "雙語", "bilingual", "含图表", "含图", "中英对照", "对照", "双语"]
    static let folderNameGeneric: Set<String> = ["圖表", "全文", "原文", "譯文", "翻譯", "檔案", "文件", "图表", "译文", "翻译", "文档", "md", "markdown", "docs", "doc", "papers", "paper", "files",
                                                 "split", "output", "export"]
    static let fallbackName = "新清单"
    private static func inSet(_ set: Set<String>, _ t: String) -> Bool { let l = t.lowercased(); return set.contains { DocsPy.same($0, l) } }
    static func cleanFolderName(_ name: String) -> String {
        let s = reFolderDate.sub(DocsPy.nfc(name), " ")
        var out: [String] = []
        var cur: [Unicode.Scalar] = []
        var tokens: [[Unicode.Scalar]] = []
        for u in s.unicodeScalars {
            if u == "_" || u == "-" || u == "." || DocsPy.isSpace(u) { tokens.append(cur); cur = [] } else { cur.append(u) }
        }
        tokens.append(cur)
        for var t in tokens {
            // re.sub(r"\d+\s*(?:篇|份)$", "", t)：结尾的「8篇」「3份」去掉（这一小段里已经没有空白）
            if let last = t.last, last == "篇" || last == "份" {
                var i = t.count - 1
                while i > 0, t[i - 1].properties.generalCategory == .decimalNumber { i -= 1 }
                if i < t.count - 1 { t.removeSubrange(i...) }
            }
            let text = DocsPy.strip(DocsPy.str(t))
            if text.isEmpty || inSet(folderNameFormat, text) || reVersion.match(text) != nil { continue }
            out.append(text)
        }
        return out.allSatisfy { inSet(folderNameGeneric, $0) } ? "" : out.joined(separator: " ")
    }
    static func readableFolderName(_ path: String) -> String {
        let p = pathStr(path), home = pathStr(DocsPy.home())
        for cand in [p, DocsPy.parent(p)] {
            if DocsPy.name(cand).isEmpty || DocsPy.same(cand, home) || DocsPy.same(DocsPy.parent(cand), cand) { break }
            let c = cleanFolderName(DocsPy.name(cand))
            if !c.isEmpty { return DocsPy.prefix(c, CorePlaylists.nameMax) }
        }
        let n = DocsPy.name(p)
        return DocsPy.prefix(n.isEmpty ? fallbackName : n, CorePlaylists.nameMax)
    }

    // ---------- Playlists.folder_preview ----------
    func folderPreview(_ folder: PJ) throws -> [String: Any] {
        let lists = CorePlaylists.shared(app)
        let (p, root, files) = try lists.scanFolder(folder, recursive: true)
        func counts(_ fs: [CorePlaylists.FolderFile]) -> [String: Any] {
            let ok = fs.filter { !$0.icloud && !$0.deep }
            return ["docs": ok.filter { !$0.readme }.count, "readme": ok.filter { $0.readme }.count,
                    "icloud": fs.filter { $0.icloud }.count, "deep": fs.filter { $0.deep && !$0.icloud }.count]
        }
        let direct = files.filter { !$0.rel.unicodeScalars.contains("/") }
        var made: [[String: Any]] = []
        for r in try app.db.all("SELECT id, name, origin FROM playlists ORDER BY created_at") {
            let origin = CoreDocs.jloadPJ(r["origin"]) ?? .null
            // (_jload(origin, {}) or {}).get("folder")：不是对象（清单、数字…）时 Python 是 AttributeError
            if origin.truthy, case .obj = origin {} else if origin.truthy { throw docsServerError("'\(origin.typeName)' object has no attribute 'get'") }
            if origin.get("folder").equals(p) { made.append(["id": r["id"] ?? NSNull(), "name": r["name"] ?? NSNull()]) }
        }
        let folders = try docs.libraryFolders()
        let known = !DocsPy.same(root, p) || folders.contains { DocsPy.same($0, p) }
        return ["folder": p, "where": DocsPy.tildePath(p), "name": CoreShell.readableFolderName(p), "known": known,
                "direct": counts(direct), "recursive": counts(files), "truncated": files.count >= CorePlaylists.folderLimit, "existing": made]
    }

    // ---------- GET health（App.health_payload）----------
    // 声音目录：现用语音服务商的声音（名字是「服务商名・声音名」），后面是本机 Qwen3 的
    func profiles() -> [[String: Any]] {
        let cloud = SpeechCatalog.service(app)
        return cloud.spec.voices.map { ["id": "plus:" + $0.id, "family": "plus", "voice": $0.id, "name": cloud.name + "・" + $0.name, "sources": ["cloud"]] as [String: Any] }
            + SpeechCatalog.qwen3.map { ["id": "qwen3:" + $0.id, "family": "qwen3", "voice": $0.id, "name": "Qwen3 1.7B・" + $0.name, "sources": docs.familySources("qwen3")] as [String: Any] }
    }
    // rog_on(cfg)
    var rogOn: Bool { let v = PJ.from(app.config["rog_enabled"]); return v.isNull ? (dev && !PreviewServices.nextBundle) : v.truthy }
    // RogClient.url 有没有值（SourceMonitor.rog_configured）。这个内核没有 ROG 这条路，只照配置回答
    var rogConfigured: Bool {
        guard rogOn, let u = app.config["remote_tts"] as? String else { return false }
        return !DocsPy.rstrip(u, "/").isEmpty
    }
    var paidAllowed: Bool { !dev || PreviewServices.allowed }
    // RUNTIME["fake_engines"]：双副本比对时看 twin.sh 给 Python 的那一份（TWIN_FAKE_ENGINES），否则看 CoreDocs.fakeEngines
    var fakeEngines: [String] {
        let env = ProcessInfo.processInfo.environment
        if env["TWIN_BASE"] != nil, let t = env["TWIN_FAKE_ENGINES"] { return DocsPy.sorted(Array(Set(t.split(separator: ",").map { String($0) }))) }
        return DocsPy.sorted(Array(docs.fakeEngines))
    }
    // App._machine_id：这台 Mac 的身分，第一次用时产生
    func machineId() throws -> String {
        func read() throws -> String? { CoreDocs.jloadPJ(try app.db.val("SELECT value FROM meta WHERE key='machine_id'"))?.string }
        if let m = try read(), !m.isEmpty { return m }
        let mid = "mac" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(13)
        try app.db.tx { try app.db.run("INSERT OR IGNORE INTO meta(key, value) VALUES('machine_id', ?)", [PJ.str(mid).dumps(compact: true)]) }
        return try read() ?? mid
    }
    func healthPayload() throws -> [String: Any] {
        let synth = CoreSynth.shared(app)
        let st = synth.status("", false)
        return ["ok": true, "profiles": profiles(), "group_chars": ["plus": 600, "qwen3": 600], "parser_rev": docs.parserRev,
                "dev": dev, "paid_allowed": paidAllowed, "fake_engines": fakeEngines,
                "usage_month": st["usage_month"] ?? NSNull(), "production_paused": st["production_paused"] ?? false,
                "machines": st["sources"] ?? [String: Any](), "synthesis": st["synthesis"] ?? NSNull(), "recent": st["recent"] ?? NSNull(),
                "active_client": synth.bus.activeId != nil, "caffeinate": false, "machine_id": try machineId(),
                "paperlib": PaperDocs(app: app).lib.status(), "rog_enabled": rogOn]
    }

    // ---------- POST exit（App.exit_plan、App.exit）----------
    func exitPlan() throws -> [String: Any] {
        let synth = CoreSynth.shared(app)
        let snap = synth.snapshot()
        let cur = (snap["current_doc"] as? [String: Any])?["id"] as? String
        var this: [String] = []
        var queueBy: [String: Set<String>] = [:]
        let unconfigured = synth.cloudView()["state"] as? String == "unconfigured"
        for (ch, cAny) in (snap["channels"] as? [String: Any] ?? [:]).sorted(by: { $0.key < $1.key }) {
            guard let c = cAny as? [String: Any] else { continue }
            let pending = (c["pending"] as? Int ?? 0) != 0, running = (c["running"] as? Int ?? 0) != 0
            if !(pending || running) { continue }
            if ch == "cloud" && unconfigured { continue }            // 来源根本没设置：那些工作不会开始，退出也没有东西可以中止
            let source = ["cloud": "cloud", "rog": "rog", "mac-qwen3": "mac"][ch] ?? ch
            let src = (docs.sourceLabel(source) ?? source).replacingOccurrences(of: " API", with: "").replacingOccurrences(of: " 笔记本", with: "").replacingOccurrences(of: " 本机", with: "")
            for d in c["doc_list"] as? [[String: Any]] ?? [] {
                let id = d["doc_id"] as? String ?? ""
                if (cur != nil && id == cur) || d["kind"] as? String == "current" { this.append(src) } else { queueBy[src, default: []].insert(id) }
            }
        }
        let thisDoc = DocsPy.sorted(Array(Set(this)))
        var parts: [String] = []
        if !thisDoc.isEmpty { parts.append("这篇（\(thisDoc.joined(separator: "、"))）") }
        let name = (try app.db.val("SELECT name FROM playlists WHERE active=1 ORDER BY updated_at DESC LIMIT 1") as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "清单"
        for src in DocsPy.sorted(Array(queueBy.keys)) { parts.append("「\(name)」\(queueBy[src]!.count) 篇（\(src)）") }
        let waiting = (try app.db.val("SELECT COUNT(*) FROM docs WHERE queued=1 AND read_state!='done'") as? Int64) ?? 0
        let text = parts.isEmpty ? "目前没有进行中的合成。" : "中止合成：" + parts.joined(separator: "、") + "。下次打开会从中断处接着做。"
        let stopDefault = PJ.from(try SettingsPrefs(app: app).all()["exit_stop_rog"]).truthy
        return ["text": text, "this_doc": thisDoc, "queue": queueBy.mapValues { $0.count },
                "rog_jobs": 0, "has_rog_work": queueBy["ROG"] != nil || thisDoc.contains("ROG"),
                "rog_configured": rogConfigured, "rog_online": false,
                "overnight_hint": waiting != 0 ? "要让「\(name)」过夜合成完，关掉窗口就好，不要按退出。" as Any : NSNull(),
                "stop_rog_default": stopDefault]
    }
    // App.exit：停止调度、记一笔、经事件流通知；之后 Python 结束进程，这里改成调用 onExit
    func exit(stopRog given: Bool?) throws -> [String: Any] {
        let stopRog = try given ?? PJ.from(try SettingsPrefs(app: app).all()["exit_stop_rog"]).truthy
        let plan = try exitPlan()
        let synth = CoreSynth.shared(app)
        synth.stop(reason: "服务器正在退出")
        markExited()
        var text = plan["text"] as? String ?? ""
        while text.hasSuffix("。") { text.removeLast() }
        let msg = "退出：\(text)" + (stopRog ? "；ROG 服务器没有关闭（连不上）" : "")
        try docs.sync { try docs.event("exit", msg) }
        let out: [String: Any] = ["ok": true, "plan": plan, "rog_cancelled": [Any](), "rog_failed": [Any](), "stop_rog": stopRog, "rog_shutdown": false,
                                  "rog_configured": plan["rog_configured"] ?? false, "rog_online": plan["rog_online"] ?? false]
        synth.bus.publish("exit", out)
        return out
    }
    // 应用要退出时调一次：停合成调度、结束进行中的转换子进程、把节流中的播放位置写下去。可以重复调
    public func shutdown() {
        CoreSynth.shared(app).stop()
        ImportsCore.shared(app).stop()
        docs.throttleFlush()
        app.sync?.close()
        CoreBackup.shared(app).flush()
    }
    /// 应用回到前台、电脑睡醒时调用：开着同步就不等定时，马上读一轮别的设备的改动
    public func syncReadSoon() { app.sync?.readSoon() }
    // 有没有在做的事（应用用来决定要不要防睡眠、退出前要不要问）
    public var busy: (synth: Bool, imports: Bool, builds: Bool) {
        (CoreSynth.shared(app).busy, ImportsCore.shared(app).busy, JobsBuilds.shared(app).busy)
    }
    // schedule_exit：回应送出之后，把节流中的播放位置写下去，再告诉应用（Python 在这里结束进程）
    func scheduleExit() {
        let delay = exitDelay
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [self] in
            docs.throttleFlush()
            CoreBackup.shared(app).flush()
            onExit?()
        }
    }
}
