import Foundation
import PDFKit
#if os(iOS)
import UserNotifications
#endif

// PDF 转朗读稿的工作（照 v2dev/tts_server.py 的 PdfImports）。
// 排队、预检、原生转换与协作取消。后台串行处理，已校验的页面和翻译批次可重用。
// 完成后登记成文档、加入清单、记用量、最近记录；记录（最近 50 个）存在 meta.imports，重新启动后还在，做到一半的标成中断。
// 一个 CoreApp 对应一个 ImportsCore（ImportsCore.shared(app)）；第一次取用时就读回记录、清掉上次中断留下的暂存、起背景线程。
final class ImportsCore: @unchecked Sendable {
    static let fields = ["id", "name", "pdf", "sha", "state", "stage", "i", "n", "pct", "title", "doc_id", "playlist_id", "position", "md_path", "folder",
                         "replaces", "error", "report", "pages", "usage", "created", "started", "finished"]
    static let stageWeight: [(String, Double)] = [("layout", 10), ("repair", 30), ("metadata", 3), ("glossary", 4), ("translate", 45), ("polish", 3), ("numbers", 3), ("write", 2)]
    static let ocrWeight: [(String, Double)] = [("ocr", 25), ("local", 15), ("proof", 12)]
    static let keep = 50
    static let uploadMax = 128 * 1024 * 1024
    static let reJobID = DocsPy.Regex("^im_[0-9a-f]{10}\\z")

    // import_pct：各阶段的进度换算成整体的百分比。ocr＝这份是扫描件：文字识别与校对占前面一段
    static func pct(_ stage: String, _ i: Double, _ n: Double, ocr: Bool) -> Double {
        let weights = ocr || ["ocr", "local", "proof"].contains(stage) ? ocrWeight + stageWeight : stageWeight
        let total = weights.reduce(0) { $0 + $1.1 }
        var done = 0.0
        for (name, w) in weights {
            if name == stage { return JobsPy.round1(100 * (done + w * (n != 0 ? min(i, n) / n : 0)) / total) }
            done += w
        }
        return 0.0
    }

    // 一笔转换记录：栏位照 Python 的字典（值是 JSON 的值）
    final class Job {
        private var f: [String: PJ]
        private let lock = NSLock()
        init(_ f: [String: PJ]) { self.f = f }
        func copy() -> Job { lock.lock(); defer { lock.unlock() }; return Job(f) }
        subscript(_ k: String) -> PJ {
            get { lock.lock(); defer { lock.unlock() }; return f[k] ?? .null }
            set { lock.lock(); defer { lock.unlock() }; f[k] = newValue }
        }
        func str(_ k: String) -> String? { self[k].string }
        var id: String { str("id") ?? "" }
        var state: String { str("state") ?? "" }
        // 存进 meta.imports 的样子：全部栏位，照固定的顺序
        var stored: PJ { .obj(ImportsCore.fields.map { ($0, self[$0]) }) }
    }

    let app: CoreApp
    let docs: CoreDocs
    let playlists: CorePlaylists
    let pd: PaperDocs
    private let cond = NSCondition()
    private var jobs: [Job] = []                 // 新的在前
    private var running: Job?
    private var lastPub = 0.0
    private var stopped = false
    private var twinSha: [String: String] = [:]  // 书库 PDF 的内容哈希（路径＋修改时间＋大小 → sha1）
    private let numbers = ImportsNumbers()

    private static let regLock = NSLock()
    nonisolated(unsafe) private static var instances: [ObjectIdentifier: ImportsCore] = [:]
    static func shared(_ app: CoreApp) -> ImportsCore {
        regLock.lock(); defer { regLock.unlock() }
        if let c = instances[ObjectIdentifier(app)] { return c }
        let c = ImportsCore(app)
        instances[ObjectIdentifier(app)] = c
        return c
    }
    private init(_ app: CoreApp) {
        self.app = app
        docs = CoreDocs.shared(app)
        playlists = CorePlaylists.shared(app)
        pd = JobsBuilds.shared(app).pd
        if let text = (try? app.db.val("SELECT value FROM meta WHERE key='imports'")) as? String, case .arr(let list)? = PJ.parse(text) {
            for v in list {
                guard case .obj = v, v.get("id").truthy else { continue }
                let j = Job(Dictionary(Self.fields.map { ($0, v.get($0)) }, uniquingKeysWith: { a, _ in a }))
                if ["queued", "running"].contains(j.state) { j["state"] = .str("error"); j["error"] = .str("上次退出时中断，可重试"); j["stage"] = .null }
                jobs.append(j)
            }
        }
        let d = dir()
        if !PreviewServices.previewBundle && PLFile.isDir(d) { Self.sweep(d) }      // 上次结束时中断的转换留下的暂存
        let t = Thread { [weak self] in self?.worker() }
        t.name = "pdf-import"; t.stackSize = 8 << 20
        t.start()
    }

    func fake() -> Bool { JobsLLM.fake(app) }

    // ---------- 读取 ----------
    // 转换结果的文件夹：偏好 import_dir；没设时开发实例放在自己的数据文件夹（不写进用户的「文档」）
    func dir() -> String {
        if PreviewServices.previewBundle { return docs.dataPath("PDF 转换") }
        if case .str(let p)? = try? docs.sync({ try docs.prefStored("import_dir") }), !p.isEmpty { return ImportsFS.pathStr(DocsPy.expandUser(p)) }
        return docs.dataPath("PDF 转换")
    }
    func payload() -> [String: Any] {
        cond.lock(); let list = jobs; cond.unlock()
        let d = dir()
        return ["jobs": list.map { view($0) }, "dir": d, "dir_tilde": DocsPy.tildePath(d)]
    }
    func view(_ source: Job) -> [String: Any] {
        let j = source.copy()
        var v: [String: Any] = [:]
        for k in Self.fields where k != "pdf" && k != "replaces" { v[k] = j[k].any }
        v["pdf_tilde"] = j["pdf"].truthy ? DocsPy.tildePath(j["pdf"].pyStr) : NSNull() as Any
        v["replacing"] = j["replaces"].truthy
        let done = j.state == "done"
        let details = done ? numbers.details(j) : []
        v["checks"] = details.map { $0.get("line").any }
        v["checks_detail"] = details.map { $0.any }
        return v
    }
    func require(_ jid: String) throws -> Job {
        guard let j = jobs.first(where: { $0.id == jid }) else { throw ApiError(404, "未找到该转换任务", ["id": jid]) }
        return j
    }
    // 有没有在排队或进行中的转换（应用决定要不要保持清醒、能不能退出时问）
    var busy: Bool {
        cond.lock(); defer { cond.unlock() }
        return jobs.contains { ["queued", "running", "cancelling"].contains($0.state) }
    }
    // 生成阅读稿的用量预估还没有记录时，用「加入 PDF」转换过的工作起算（PaperBuilds._est_read 的后半）
    func estimateSeed() -> [(String, PJ)]? {
        cond.lock(); let list = jobs; cond.unlock()
        var acc = ["n": 0, "in": 0, "hit": 0, "out": 0, "size": 0]
        for j in list {
            guard j.state == "done", case .int(let pages) = j["pages"], pages > 0, j["usage"].get("in").truthy else { continue }
            acc["n"]! += 1; acc["size"]! += pages
            for k in ["in", "hit", "out"] { acc[k]! += Int(ImportsProc.number(j["usage"].get(k))) }
        }
        return acc["n"]! != 0 ? ["n", "in", "hit", "out", "size"].map { ($0, .int(acc[$0]!)) } : nil
    }

    // ---------- 发送 ----------
    // 同一份 PDF（内容相同）已经转换完成、产物还在：回那笔记录
    func converted(_ sha: String) -> Job? {
        cond.lock()
        let done = jobs.filter { $0.state == "done" && $0["md_path"].truthy && PLFile.isFile($0["md_path"].pyStr) }
        cond.unlock()
        for j in done {
            if !j["sha"].truthy, j["pdf"].truthy, PLFile.isFile(j["pdf"].pyStr), let h = try? ImportsFS.sha1File(j["pdf"].pyStr) { j["sha"] = .str(h) }   // 旧记录没有记内容哈希：第一次需要时补算
            if j["sha"].equals(sha) { return j }
        }
        return libraryTwin(sha)
    }
    // 这份 PDF 是书库某篇文献的 PDF，而那篇已经有「加入 PDF」转出的阅读稿：回一笔当作已完成的记录，指向那份阅读稿（D68）
    private func libraryTwin(_ sha: String) -> Job? {
        guard let maps = try? pd.map() else { return nil }
        // 连到书库的转换稿（还没并进书库的），以及已经有书库那份阅读稿的文献
        for m in maps {
            if !m.linked, ((try? pd.lib.bilingualFile(m.paperId)) ?? nil) == nil { continue }
            guard let pdf = (try? pd.lib.pdfPath(m.paperId)) ?? nil, let st = PLFile.stat(pdf), st.st_mode & S_IFMT == S_IFREG else { continue }
            let key = "\(pdf)\u{0}\(PLFile.mtime(st))\u{0}\(st.st_size)"
            cond.lock(); var h = twinSha[key]; cond.unlock()
            if h == nil { h = try? ImportsFS.sha1File(pdf); if let h { cond.lock(); twinSha[key] = h; cond.unlock() } }
            guard let h, h == sha else { continue }
            guard let row = try? app.db.one("SELECT id, path, title FROM docs WHERE id=? AND archived_at IS NULL", [m.docId]) else { continue }
            let path = m.linked ? (row.str("path") ?? "") : docs.dataPath("imports", m.docId + ".md")
            guard !path.isEmpty, PLFile.isFile(path) else { continue }
            return Job(["id": .str("im_" + String(DocsPy.sha1Hex(m.docId).prefix(10))), "name": .str(ImportsFS.pathName(pdf)), "title": row.str("title").map { .str($0) } ?? .null,
                        "state": .str("done"), "pct": .float(100.0), "sha": .str(sha), "doc_id": .str(m.docId), "md_path": .str(path), "pdf": .str(pdf)])
        }
        return nil
    }
    // 同一份 PDF 正在转换（排队、进行中）：回那笔记录
    func converting(_ sha: String) -> Job? {
        cond.lock(); defer { cond.unlock() }
        return jobs.first { ["queued", "running"].contains($0.state) && $0["sha"].equals(sha) }
    }

    private func requirePlaylist(_ v: PJ) throws {
        guard case .str(let s) = v else { throw ApiError(404, "找不到这份清单", ["playlist_id": v.any]) }
        _ = try docs.sync { try playlists.require(s) }
    }

    // POST imports/pdf 的 {paths}：回 (新排上的, 重复的)
    func submit(_ paths: [String], playlistId: PJ, position: PJ, force: Bool) throws -> (jobs: [Job], dups: [[String: Any]]) {
        if !playlistId.isNull { try requirePlaylist(playlistId) }
        var pos: Int?
        if !position.isNull {
            guard case .int(let p) = position, p >= 0 else { throw ApiError(400, "position 必须是 0 以上的整数") }
            pos = p
        }
        var checked: [(String, String)] = []
        for raw in paths {
            let p = try DocsPy.normPath(raw)
            if !PLPy.hasSuffix(p.lowercased(), ".pdf") { throw ApiError(400, "不是 PDF：\(DocsPy.tildePath(p))", ["path": p]) }
            if !PLFile.isFile(p) { throw ApiError(404, "找不到文件：\(DocsPy.tildePath(p))", ["path": p]) }
            checked.append((p, try ImportsFS.sha1File(p)))
        }
        var out: [Job] = [], dups: [[String: Any]] = []
        for (p, sha) in checked {
            let name = ImportsFS.pathName(p)
            if let cur = converting(sha) { dups.append(["name": name, "path": p, "existing": view(cur), "converting": true]); continue }
            let old = converted(sha)
            if let old, !force { dups.append(["name": name, "path": p, "existing": view(old)]); continue }
            out.append(try new(pdf: p, name: name, playlistId: playlistId, position: pos.map { $0 + out.count }, check: false, sha: sha, replaces: old?["md_path"] ?? .null))
        }
        return (out, dups)
    }

    // 本机导入只登记 PDF 与标题。以后从同一个文档生成双语稿，批注和清单沿用其编号。
    private let localImportLock = NSLock()
    func localPDF(_ data: Data, filename: String, playlist: String?) throws -> [String: Any] {
        guard data.count <= Self.uploadMax else { throw ApiError(413, "PDF 超过 128 MB，请用普通文件夹书库打开。") }
        guard data.starts(with: Array("%PDF".utf8)), let pdf = PDFDocument(data: data),
              !pdf.isLocked, pdf.pageCount > 0 else { throw ApiError(400, "无法打开 PDF，请检查文件是否完整并解除密码保护。") }
        if let playlist { try requirePlaylist(.str(playlist)) }
        localImportLock.lock(); defer { localImportLock.unlock() }
        let digest = DocsPy.sha1Hex(data)
        let base = URL(fileURLWithPath: docs.dataPath("local-pdf"), isDirectory: true)
        let folder = base.appendingPathComponent(digest, isDirectory: true)
        let file = folder.appendingPathComponent("original.pdf")
        let md = folder.appendingPathComponent("document.md")
        let fm = FileManager.default
        for path in [base, folder, file, md] where DocsPy.lst(path.path)?.isLink == true {
            throw ApiError(409, "本机导入目录包含异常链接，请检查资料目录。")
        }
        if !fm.fileExists(atPath: folder.path) {
            try fm.createDirectory(at: base, withIntermediateDirectories: true)
            let pending = base.appendingPathComponent("." + UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: pending, withIntermediateDirectories: false)
            defer { try? fm.removeItem(at: pending) }
            let cleaned = PLPy.squeeze((ImportsFS.pathName(filename) as NSString).deletingPathExtension)
            let title = cleaned.isEmpty ? "PDF 原件" : cleaned
            let header = ["---", "source_pdf: " + PJ.str(file.path).dumps(compact: true),
                          "title: " + PJ.str(title).dumps(compact: true), "pages: \(pdf.pageCount)",
                          "converter: \"pdf_import local\"", "---", "# " + title, ""].joined(separator: "\n")
            try data.write(to:pending.appendingPathComponent("original.pdf"), options:.withoutOverwriting)
            try header.write(to:pending.appendingPathComponent("document.md"), atomically:true, encoding:.utf8)
            try fm.moveItem(at:pending, to:folder)
        } else {
            guard PLFile.isFile(md.path), PLFile.isFile(file.path), try Data(contentsOf:file, options:.mappedIfSafe) == data else {
                throw ApiError(409, "已有副本不完整或内容不一致，已保留现有文件。")
            }
        }
        return try docs.sync {
            if try docs.locate(md.path) == nil { try playlists.addLibraryFolder(base.path) }
            let row = try playlists.ensureLibraryDoc(md.path)
            guard let id = row.str("id") else { throw ApiError(500, "无法登记本机 PDF。") }
            if let playlist { _ = try playlists.addItems(playlist, .obj([("doc_ids", .arr([.str(id)]))])) }
            else { try docs.playlistsChanged(false) }
            return ["doc_id":id, "pages":pdf.pageCount]
        }
    }

    // POST imports/pdf/upload：回 (新排上的, 重复的那一项)
    func upload(_ data: Data, filename: String, playlistId: String?, position: Int?, force: Bool) throws -> (job: Job?, dup: [String: Any]?) {
        if !data.starts(with: Array("%PDF".utf8)) { throw ApiError(400, "上传的文件不是 PDF") }
        if data.count > Self.uploadMax { throw ApiError(413, "PDF 超过 128 MB，请改用 [加入 PDF…] 选文件") }
        var name = ImportsFS.pathName(filename.isEmpty ? "document.pdf" : filename)
        if name.isEmpty { name = "document.pdf" }
        let folder = docs.dataPath("imports", "pdf")
        do { try ImportsFS.mkdirs(folder) } catch let e as ImportsFS.MkdirError { throw JobsPyError(type: ImportsFS.errorType(e.code), message: e.text) }
        let sha = DocsPy.sha1Hex(data)
        // re.sub(r'[^\w.\-]+', '_', name)[-80:]
        var safe = [Unicode.Scalar](), gap = false
        for u in name.unicodeScalars {
            if ImportsFS.isWord(u) || u == "." || u == "-" { safe.append(u); gap = false } else if !gap { safe.append("_"); gap = true }
        }
        var file = String(sha.prefix(12)) + "_" + PLPy.str(safe.suffix(80))
        // dest.suffix.lower() != ".pdf" → with_suffix(".pdf")
        let u = Array(file.unicodeScalars)
        let dot = u.lastIndex(of: ".")
        let suffix = dot.flatMap { $0 > 0 && $0 < u.count - 1 ? PLPy.str(u[$0...]) : nil } ?? ""
        if suffix.lowercased() != ".pdf" { file = (suffix.isEmpty ? file : PLPy.str(u[..<dot!])) + ".pdf" }
        let dest = folder + "/" + file
        if !PLFile.exists(dest) {
            let tmp = dest + ".tmp"
            guard FileManager.default.createFile(atPath: tmp, contents: data), rename(tmp, dest) == 0 else { throw JobsPyError(type: "OSError", message: ImportsFS.osError(errno == 0 ? EIO : errno, dest)) }
        }
        if let cur = converting(sha) { return (nil, ["name": name, "path": dest, "existing": view(cur), "converting": true]) }
        let old = converted(sha)
        if let old, !force { return (nil, ["name": name, "path": dest, "existing": view(old)]) }
        return (try new(pdf: dest, name: name, playlistId: playlistId.map { .str($0) } ?? .null, position: position, check: true, sha: sha, replaces: old?["md_path"] ?? .null), nil)
    }

    // POST docs/{id}/reconvert：按文档重新转换（转换记录只留最近 50 条，记录不在了也能重做）。用这篇文件头记着的原 PDF 再转一次，
    // 结果取代这一篇（同一个文件，笔记、位置、清单不变）。内容相同的 PDF 正在转换：回那笔工作
    func reconvert(_ docId: String) throws -> Job {
        let (path, src): (String, String?) = try docs.sync {
            let row = try docs.require(docId)
            return (row.str("path") ?? "", docs.sourcePDF(row))
        }
        guard let src else { throw ApiError(409, "这篇不是从 PDF 转换来的") }
        if !PLFile.isFile(src) { throw ApiError(404, "原 PDF 已不存在：\(DocsPy.tildePath(src))", ["path": src]) }
        let sha = try ImportsFS.sha1File(src)
        if let cur = converting(sha) { return cur }
        let md = path.isEmpty ? docs.dataPath("imports", docId + ".md") : path
        return try new(pdf: src, name: ImportsFS.pathName(src), playlistId: .null, position: nil, check: false, sha: sha, replaces: .str(md))
    }

    private func new(pdf: String, name: String, playlistId: PJ, position: Int?, check: Bool, sha: String, replaces: PJ) throws -> Job {
        if check {
            if !playlistId.isNull { try requirePlaylist(playlistId) }
            if let p = position, p < 0 { throw ApiError(400, "position 必须是 0 以上的整数") }
        }
        let hex = (0..<5).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        let j = Job(["id": .str("im_" + hex), "name": .str(name), "pdf": .str(pdf), "sha": .str(sha), "state": .str("queued"), "i": .int(0), "n": .int(0), "pct": .float(0.0),
                     "report": .arr([]), "playlist_id": playlistId, "position": position.map { .int($0) } ?? .null, "replaces": replaces, "created": .str(CoreTime.nowISO())])
        cond.lock()
        jobs.insert(j, at: 0)
        trimHistory()
        cond.broadcast()
        cond.unlock()
        try save()
        publish(j, force: true)
        return j
    }

    // macOS 选文件对话框（PDF，可多选）。开发实例可用 READER_DEV_PICK_PDF 代替（换行分隔；空字符串＝取消）
    func pick() throws -> [String] {
        if docs.dev, let v = ProcessInfo.processInfo.environment["READER_DEV_PICK_PDF"] { return v.components(separatedBy: "\n").filter { !$0.isEmpty } }
        #if os(iOS)
        throw ApiError(400, "请用手机的文件选择器选取 PDF，再将所选文件交给转换任务。")
        #else
        let script = "set fs to choose file with prompt \"选择要转换的 PDF\" of type {\"com.adobe.pdf\"} with multiple selections allowed\n"
            + "set out to \"\"\nrepeat with f in fs\nset out to out & POSIX path of f & linefeed\nend repeat\nreturn out"
        let r = try Self.osascript(script)
        if r.code != 0 {
            if PLPy.contains(r.err, "-128") || PLPy.contains(r.err.lowercased(), "canceled") { return [] }
            throw ApiError(500, "无法打开选择文件的对话框：" + PLPy.prefix(PLPy.strip(r.err), 200))
        }
        return r.out.components(separatedBy: "\n").filter { !PLPy.isBlank($0) }
        #endif
    }
    #if os(macOS)
    private static func osascript(_ script: String) throws -> (code: Int32, out: String, err: String) {
        do {
            let p = try ImportsProc(["/usr/bin/osascript", "-e", script], env: ProcessInfo.processInfo.environment, cwd: nil)
            let out = p.readAll()
            let code = p.wait(timeout: 900) ?? { p.kill(); return p.wait() ?? -9 }()
            return (code, out, p.stderrTail(100_000))
        } catch let e as ImportsProc.SpawnError { throw JobsPyError(type: e.type, message: e.message) }
    }
    #endif
    // Library.pick_folder：选文件夹对话框；开发实例可用 READER_DEV_PICK_FOLDER 代替（空字符串＝取消）
    func pickFolder() throws -> String? {
        if docs.dev, let v = ProcessInfo.processInfo.environment["READER_DEV_PICK_FOLDER"] { return v.isEmpty ? nil : v }
        #if os(iOS)
        throw ApiError(400, "请用手机的文件选择器授权书库文件夹。")
        #else
        let r = try Self.osascript("POSIX path of (choose folder with prompt \"选择要加入书库的文件夹\")")
        if r.code != 0 {
            if PLPy.contains(r.err, "-128") || PLPy.contains(r.err.lowercased(), "canceled") { return nil }
            throw ApiError(500, "无法打开选择文件夹的对话框：" + PLPy.prefix(PLPy.strip(r.err), 200))
        }
        let s = PLPy.strip(r.out)
        return s.isEmpty ? nil : s
        #endif
    }

    // ---------- 控制 ----------
    func cancel(_ jid: String) throws -> [String: Any] {
        cond.lock()
        let j: Job
        do { j = try require(jid) } catch { cond.unlock(); throw error }
        if j.state == "queued" { j["state"] = .str("cancelled"); j["finished"] = .str(CoreTime.nowISO()); j["stage"] = .null }
        else if j.state == "running" {
            j["state"] = .str("cancelling")
        } else { let s = j["state"].any; cond.unlock(); throw ApiError(409, "这个转换已经结束", ["state": s]) }
        cond.unlock()
        try save()
        publish(j, force: true)
        return view(j)
    }
    func retry(_ jid: String) throws -> [String: Any] {
        cond.lock()
        let j: Job
        do { j = try require(jid) } catch { cond.unlock(); throw error }
        if !["error", "cancelled"].contains(j.state) { let s = j["state"].any; cond.unlock(); throw ApiError(409, "只有失败或已取消的转换可以重试", ["state": s]) }
        if !PLFile.isFile(j["pdf"].truthy ? j["pdf"].pyStr : "") { let p = j["pdf"].any; cond.unlock(); throw ApiError(404, "原始 PDF 已不存在", ["path": p]) }
        for (k, v) in [("state", PJ.str("queued")), ("stage", .null), ("i", .int(0)), ("n", .int(0)), ("pct", .float(0.0)), ("error", .null), ("report", .arr([])), ("started", .null), ("finished", .null)] { j[k] = v }
        cond.broadcast()
        cond.unlock()
        try save()
        publish(j, force: true)
        return view(j)
    }
    func remove(_ jid: String) throws -> [String: Any] {
        cond.lock()
        let j: Job
        do { j = try require(jid) } catch { cond.unlock(); throw error }
        if ["queued", "running", "cancelling"].contains(j.state) { cond.unlock(); throw ApiError(409, "转换还在进行，请先取消") }
        jobs.removeAll { $0 === j }
        cond.unlock()
        try save()
        docs.onPublish?("imports", ["removed": jid])
        return ["removed": jid]
    }

    // POST imports/dir：{path} 或 {pick: true}
    func setDir(_ body: PJ) throws -> [String: Any] {
        guard !PreviewServices.previewBundle else { throw ApiError(403, "此版本的导入文件保存在独立的本机目录。") }
        var p: String
        if body.get("pick").isTrue {
            guard let picked = try pickFolder() else { return ["dir": dir(), "cancelled": true] }
            p = picked
        } else { p = try CoreDocs.needStr("path", body.get("path"), 4096) }
        p = try DocsPy.normPath(DocsPy.expandUser(p))
        do { try ImportsFS.mkdirs(p) } catch let e as ImportsFS.MkdirError { throw ApiError(400, "无法使用这个文件夹：\(e.text)") }
        _ = try SettingsPrefs(app: app).setMany(["import_dir": p], order: ["import_dir"], raw: [:])
        try docs.sync { try docs.event("import", "PDF 转换结果文件夹改为 \(DocsPy.tildePath(p))") }
        return ["dir": p, "dir_tilde": DocsPy.tildePath(p)]
    }

    // 内核要收掉时：在安全点停止转换，背景线程停下
    func stop() {
        cond.lock()
        stopped = true
        cond.broadcast()
        cond.unlock()
    }

    // ---------- 背景 ----------
    // 转出来的这篇从朗读器删除了（转出的文件留着）：转换记录不再指向它
    func forget(_ docId: String) {
        cond.lock()
        let hit = jobs.filter { $0["doc_id"].equals(docId) }
        for j in hit { j["doc_id"] = .null }
        cond.unlock()
        if hit.isEmpty { return }
        try? save()
        for j in hit { publish(j, force: true) }
    }

    // The history limit must never discard a running or queued conversion.
    // Called under cond. Keep the newest finished records alongside all live jobs.
    static func retained(_ list: [Job]) -> [Job] {
        var left = keep
        return list.filter {
            if ["running", "queued", "cancelling"].contains($0.state) { return true }
            guard left > 0 else { return false }
            left -= 1
            return true
        }
    }
    private func trimHistory() { if jobs.count > Self.keep { jobs = Self.retained(jobs) } }

    private func save() throws {
        cond.lock(); let data = PJ.arr(jobs.map { $0.stored }); cond.unlock()
        try app.db.tx { try app.db.run("INSERT INTO meta(key, value) VALUES('imports', ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", [data.dumps(compact: true)]) }
    }
    // 换阶段、状态变了一定推；同一阶段的进度最多每秒一次
    private func publish(_ j: Job, force: Bool = false) {
        let now = Date().timeIntervalSince1970
        cond.lock()
        if !force && now - lastPub < 1.0 { cond.unlock(); return }
        lastPub = now
        cond.unlock()
        docs.onPublish?("imports", ["job": view(j)])
    }

    private func worker() {
        while true {
            cond.lock()
            if stopped { cond.unlock(); return }
            guard let j = jobs.last(where: { $0.state == "queued" }) else {      // 先送的先做
                cond.wait(until: Date().addingTimeInterval(5))
                cond.unlock()
                continue
            }
            for (k, v) in [("state", PJ.str("running")), ("started", .str(CoreTime.nowISO())), ("stage", .str("layout")), ("i", .int(0)), ("n", .int(0)), ("pct", .float(0.0))] { j[k] = v }
            running = j
            cond.unlock()
            do {
                try save()
                publish(j, force: true)
                try run(j)
            } catch {                                             // 不让背景线程死掉
                let name = Self.errorName(error)
                NSLog("ReaderCore：[PDF] 转换失败：%@", "\(error)")
                finish(j, "error", error: .str("转换时发生未预期的错误（\(name)），详情在日志文件"))
            }
            cond.lock(); running = nil; cond.unlock()
        }
    }
    // Python 那边例外的类名
    static func errorName(_ error: Error) -> String {
        if let e = error as? JobsPyError { return e.type }
        if let e = error as? ImportsProc.SpawnError { return e.type }
        if let e = error as? ImportsFS.MkdirError { return ImportsFS.errorType(e.code) }
        if error is ApiError { return "ApiError" }
        if error is JobsPaidBlocked { return "PaidCallBlocked" }
        if let e = error as? DocsOSError { return ImportsFS.errorType(Int32(e.code)) }
        return "Exception"
    }

    private func run(_ j: Job) throws {
        let old = j["replaces"].truthy && PLFile.isFile(j["replaces"].pyStr) ? URL(fileURLWithPath: j["replaces"].pyStr) : nil
        if PreviewServices.previewBundle, let old {
            let base = try DocsPy.realPath(app.dataDir.path)
            guard try DocsPy.realPath(old.path).hasPrefix(base + "/") else {
                finish(j, "error", error: .str("请先将 PDF 导入此版本，原来保存在外部的阅读稿不会被替换。"))
                return
            }
        }
        do {
            try NativePDF.preflight(app, .translate, "生成阅读稿")
            let engine = try NativePDF(app, j["pdf"].pyStr) { [self] stage, i, n, scan in
                cond.lock()
                if j.state == "cancelling" || stopped { cond.unlock(); throw CancellationError() }
                let changed = j["stage"].string != stage
                j["stage"] = .str(stage); j["i"] = .int(i); j["n"] = .int(n)
                j["pct"] = .float(Self.pct(stage, Double(i), Double(n), ocr: scan))
                cond.unlock()
                publish(j, force: changed)
            }
            let result = try engine.publish(root: URL(fileURLWithPath: dir()), replacing: old)
            try done(j, result)
        } catch is CancellationError {
            finish(j, "cancelled")
        } catch let error as JobsPaidBlocked {
            finish(j, "error", error: .str(error.description))
        } catch let error as ApiError {
            finish(j, "error", error: .str(error.message))
        }
    }

    // 转换中断留下的暂存（没有转换在跑的时候清）：.pdf-import-* 删掉；重新转换换文件夹换到一半的 .pdf-replaced-〈名〉，原文件夹不在就放回去，在就删掉
    static func sweep(_ out: String) {
        guard let all = PLFile.scan(out) else { return }
        for e in all where PLPy.hasPrefix(e.name, ".pdf-import-") { ImportsFS.rmtree(e.path) }
        for e in all where PLPy.hasPrefix(e.name, ".pdf-replaced-") {
            let orig = out + "/" + String(e.name.dropFirst(".pdf-replaced-".count))
            if PLFile.exists(orig) { ImportsFS.rmtree(e.path) } else { rename(e.path, orig) }
        }
    }

    private func done(_ j: Job, _ res: PJ) throws {
        guard case .obj = res else { throw JobsPyError(type: "AttributeError", message: "'\(res.typeName)' object has no attribute 'get'") }
        let u: PJ = res.get("usage").truthy ? res.get("usage") : .obj([])
        if u.get("calls").truthy, !fake() {
            for (kind, k) in [("ds_in", "in"), ("ds_hit", "hit"), ("ds_out", "out")] { JobsLLM.usageAdd(app, kind, Int(ImportsProc.number(u[k]))) }
        }
        guard let mdRaw = res["md_path"] else { throw JobsPyError(type: "KeyError", message: "'md_path'") }
        let md = try DocsPy.normPath(mdRaw.pyStr)
        let doc: CoreDB.Row = try docs.sync {
            if try docs.locate(md) == nil {
                do { try playlists.addLibraryFolder(dir()) } catch let e as ApiError { if e.status != 409 { throw e } }
            }
            return try playlists.ensureLibraryDoc(md)
        }
        var docId = doc.str("id") ?? ""
        // PDF 在 Paper Library 里：这份阅读稿存进那篇文献的书库条目，文档改由书库那份生成（一篇只认一份，T5）
        do {
            if !md.hasPrefix(docs.dataPath("local-pdf") + "/"), try pd.linkImport(docId, md) != nil {
                let r = try pd.adoptLinked(docId, apply: true, fresh: true)
                if r["action"] as? String == "adopt", let nid = r["new_doc_id"] as? String { docId = nid }
                else { NSLog("ReaderCore：[PDF] %@ 没有并进书库：%@", docId, (r["why"] as? String) ?? "") }
            }
        } catch { NSLog("ReaderCore：[PDF] %@ 对应书库文献失败：%@", docId, "\(error)") }
        var pid = j["playlist_id"].truthy ? j["playlist_id"].string : nil
        if let p = pid, try app.db.val("SELECT 1 FROM playlists WHERE id=?", [p]) == nil { pid = nil }      // 转换期间清单被删了：放在临时文章
        try docs.sync {
            if let pid {
                _ = try playlists.addItems(pid, .obj([("doc_ids", .arr([.str(docId)]))]))
                if case .int(let pos) = j["position"] {
                    var ids = try playlists.itemIDs(pid).filter { $0 != docId }
                    ids.insert(docId, at: max(0, min(pos, ids.count)))
                    _ = try playlists.reorder(pid, .obj([("doc_ids", .arr(ids.map { .str($0) }))]))
                }
            } else { try docs.playlistsChanged(false) }      // 临时文章多了一篇：书库重新读取清单
        }
        let docTitle = (try? app.db.one("SELECT title FROM docs WHERE id=?", [docId]))??.str("title") ?? doc.str("title") ?? ""
        let title: PJ = !docTitle.isEmpty ? .str(docTitle) : (res.get("title").truthy ? res.get("title") : j["name"])       // 和书库一致（文件的一级标题：中英对照）
        cond.lock()
        j["title"] = title; j["doc_id"] = .str(docId); j["playlist_id"] = pid.map { .str($0) } ?? .null; j["md_path"] = .str(md); j["folder"] = res.get("folder")
        j["report"] = res.get("report").truthy ? res.get("report") : .arr([]); j["pages"] = res.get("pages"); j["usage"] = u; j["pct"] = .float(100.0)
        // 被取代的那次转换：记录拿掉（同一篇，留着只会出现两列一样的）
        let gone = j["replaces"].truthy ? jobs.filter { $0 !== j && $0.state == "done" && $0["md_path"].equals(md) }.map { $0.id } : []
        jobs.removeAll { gone.contains($0.id) }
        cond.unlock()
        for jid in gone { docs.onPublish?("imports", ["removed": jid]) }
        let name = try pid.flatMap { try app.db.val("SELECT name FROM playlists WHERE id=?", [$0]) as? String }
        let pages = res.get("pages").truthy ? res.get("pages").pyStr : "?"
        try docs.sync {
            try docs.event("import", "\(j["replaces"].truthy ? "重新生成阅读稿" : "生成阅读稿")「\(CoreDocs.shortTitle(title.pyStr))」（\(pages) 页），"
                           + ((name ?? "").isEmpty ? "放在临时文章" : "加入清单「\(name!)」"))
        }
        if case .bool(true)? = try? docs.sync({ try docs.prefStored("notify_done") }) { Self.notify(docs, "文献阅读器", "「\(CoreDocs.shortTitle(title.pyStr))」已转换完成") }
        finish(j, "done")
    }
    // mac_notify：macOS 通知中心。开发实例不发（READER_DEV_NOTIFY=1 才真的通知）
    static func notify(_ docs: CoreDocs, _ title: String, _ text: String) {
        if docs.dev, !PreviewServices.runningNext, ProcessInfo.processInfo.environment["READER_DEV_NOTIFY"] != "1" { return }
        #if os(iOS)
        // Only post when the phone has already granted access.
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard [.authorized, .provisional, .ephemeral].contains(settings.authorizationStatus) else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = text
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
        #else
        func esc(_ s: String) -> String { s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }
        if let p = try? ImportsProc(["/usr/bin/osascript", "-e", "display notification \"\(esc(text))\" with title \"\(esc(title))\""], env: ProcessInfo.processInfo.environment, cwd: nil) {
            if p.wait(timeout: 5) == nil { p.kill() }
        }
        #endif
    }

    private func finish(_ j: Job, _ state: String, error: PJ? = nil) {
        cond.lock()
        j["state"] = .str(state); j["finished"] = .str(CoreTime.nowISO()); j["error"] = error ?? .null
        if state != "done" { j["stage"] = .null }
        trimHistory()
        cond.unlock()
        if state == "error" { docs.sync { _ = try? docs.event("import", "转换「\(j["name"].pyStr)」失败：\((error ?? .null).pyStr)") } }
        NSLog("ReaderCore：[PDF] %@：%@", j["name"].pyStr, state)
        try? save()
        publish(j, force: true)
    }
}
