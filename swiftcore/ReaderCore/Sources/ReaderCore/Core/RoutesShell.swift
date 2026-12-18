import Foundation

// 「壳」这一组的接口：原来由 Python 进程自己回答、应用在启动、退出和几个按钮上用到的那些。
//   GET  health                          应用启动时看回应里有没有 parser_rev（App.health_payload）
//   POST exit                            {dry_run?, stop_rog?}：dry_run 回退出前要列的工作；否则停下调度、记一笔，然后调用 CoreShell.onExit（不结束进程）
//   POST reveal                          {target: db|backup|cache|archive}：在访达显示
//   POST imports/dir/reveal              在访达显示转换结果文件夹
//   POST paperlib/papers/{pid}/reveal    在访达显示这篇的文件夹；{open:"pdf"} 用系统的应用打开 PDF
//   POST playlists/pick-folder           {folder} 或 {pick:true}：文件夹的预览（默认名称、这一层／含子文件夹各几份），只看不改
//   GET  reader-core.js、GET ui/{name}   网页资源（看不见的那个网页组件要载入的脚本），从 CoreShell.webRoot 读；resourceURL 给本地文件地址
// 逻辑在 ShellCore.swift；每日备份在 CoreBackup.swift。打开访达、选文件夹、退出都经 CoreShell 上可以替换的函数，检查时不会真的打开任何窗口。
public extension CoreRoutes {
    private static func shellJSON(_ status: Int, _ object: Any) -> BackendResponse {
        var r = BackendResponse.json(status, object)
        r.headers["cache-control"] = "no-store"; r.headers["x-content-type-options"] = "nosniff"
        r.headers["content-length"] = String(r.body.count)
        return r
    }
    // r_ui_module 的名字：[A-Za-z0-9_\-]+\.(?:js|css)
    private static let reUIName = DocsPy.Regex("^[A-Za-z0-9_\\-]+\\.(?:js|css)\\z")
    private static let reShellRange = DocsPy.Regex("^[\(DocsPy.S)]*bytes=([0-9]*)-([0-9]*)[\(DocsPy.S)]*\\z")
    static let coreJS = "reader-core.js"
    private static let jsType = "text/javascript; charset=utf-8"

    // 网页资源的路径 → (webRoot 底下的相对路径, 内容类型)。不是这一组认得的路径回 nil
    static func shellWebFile(_ path: String) -> (rel: String, ctype: String)? {
        let p = path.hasPrefix("/") ? String(path.dropFirst()) : path
        if p == coreJS { return (coreJS, jsType) }
        guard p.hasPrefix("ui/") else { return nil }
        let name = String(p.dropFirst(3))
        guard reUIName.match(name) != nil else { return nil }
        return ("ui/" + name, name.hasSuffix(".js") ? jsType : "text/css; charset=utf-8")
    }
    // Handler.send_file：整个文件或 Range 指定的一段
    private static func shellSendFile(_ req: BackendRequest, _ path: String, _ ctype: String) throws -> BackendResponse {
        guard let st = DocsPy.st(path) else { throw ApiError(404, "找不到文件") }
        let size = Int(st.size)
        var start = 0, end = size - 1, code = 200
        func bad() -> BackendResponse {
            BackendResponse(status: 416, headers: ["content-type": ctype, "content-length": "0", "content-range": "bytes */\(size)", "x-content-type-options": "nosniff"], body: Data())
        }
        if let rng = req.docsHeader("Range"), !rng.isEmpty {
            guard let m = reShellRange.match(rng), let a = m[1], let z = m[2], !(a.isEmpty && z.isEmpty) else { return bad() }
            if !a.isEmpty {
                start = Int(a) ?? Int.max
                end = z.isEmpty ? size - 1 : min(Int(z) ?? Int.max, size - 1)
            } else {
                start = max(0, size - (Int(z) ?? Int.max))
            }
            if start > end || start >= size { return bad() }
            code = 206
        }
        let all = (try? DocsPy.readBytes(path)) ?? Data()
        let body = all.count > end && start <= end ? all.subdata(in: (all.startIndex + start)..<(all.startIndex + end + 1)) : Data()
        var headers = ["content-type": ctype, "content-length": String(end - start + 1), "accept-ranges": "bytes", "cache-control": "no-store", "x-content-type-options": "nosniff"]
        if code == 206 { headers["content-range"] = "bytes \(start)-\(end)/\(size)" }
        return BackendResponse(status: code, headers: headers, body: body)
    }

    static func registerShell(_ b: LocalBackend, _ app: CoreApp) {
        let shell = CoreShell.shared(app)
        let docs = CoreDocs.shared(app)
        let lib = PaperDocs(app: app).lib
        CoreBackup.shared(app).attach()         // DailyBackup：每天第一次写入之后备份一次

        b.register("GET", "health") { _, _ in shellJSON(200, try shell.healthPayload()) }

        b.register("POST", "exit") { req, _ in
            let body = try req.docsJSON()
            var given: Bool?
            if body.has("stop_rog") {
                guard case .bool(let v) = body.get("stop_rog") else { throw ApiError(400, "stop_rog 必须是 true 或 false") }
                given = v
            }
            if case .bool(true) = body.get("dry_run") { return shellJSON(200, try shell.exitPlan()) }
            if let v = given { _ = try SettingsPrefs(app: app).setMany(["exit_stop_rog": NSNumber(value: v)], order: ["exit_stop_rog"], raw: [:]) }
            let out = try shell.exit(stopRog: given)
            shell.scheduleExit()
            return shellJSON(200, out)
        }

        b.register("POST", "reveal") { req, _ in
            let body = try req.docsJSON()
            let targets = ["db", "backup", "cache", "archive"]
            guard let t = body.get("target").string, targets.contains(where: { DocsPy.same($0, t) }) else { throw ApiError(400, "target 只能是 db / backup / cache / archive") }
            let path: String
            switch t {
            case "db": path = docs.dataPath("reader.db")
            case "backup": path = docs.dataPath("backup")
            case "cache": path = docs.dataPath("tts_cache")
            default: path = shell.latestArchive()
            }
            if t != "db" { try CoreShell.mkdirs(path) }
            if !DocsPy.exists(path) { throw ApiError(404, "找不到：\(path)") }
            return shellJSON(200, try shell.reveal(path, key: "opened"))
        }

        b.register("POST", "imports/dir/reveal") { _, _ in
            let d = try shell.importDir()
            try CoreShell.mkdirs(d)
            return shellJSON(200, try shell.reveal(d, key: "revealed"))
        }

        b.register("POST", "paperlib/papers/{pid}/reveal") { req, args in
            guard let pid = args["pid"], !pid.hasSuffix("\n"), PaperLib.idOK(pid) else { throw ApiError(404, "没有这个端点") }
            let pdf = try req.docsJSON().get("open").equals("pdf")
            guard let target = pdf ? try lib.pdfPath(pid) : try lib.paperDir(pid) else { throw ApiError(404, "这篇没有 PDF", ["no_pdf": true]) }
            if shell.dev && !PreviewServices.runningNext { return shellJSON(200, ["revealed": false, "path": target]) }
            do { try shell.opener(target, pdf ? .open : .reveal) }
            catch { throw ApiError(500, pdf ? "系统未能打开 PDF，请检查文件是否已下载。" : "无法在访达中显示这篇文献。") }
            return shellJSON(200, ["revealed": true, "path": target])
        }

        b.register("POST", "playlists/pick-folder") { req, _ in
            let body = try req.docsJSON()
            var folder = body.get("folder")
            if case .bool(true) = body.get("pick") {
                guard let p = try shell.pickFolder() else { return shellJSON(200, ["cancelled": true]) }
                folder = .str(p)
            }
            return shellJSON(200, try docs.sync { try shell.folderPreview(folder) })
        }

        // ----- 网页资源 -----
        b.register("GET", coreJS) { req, _ in
            try shellSendFile(req, shell.webRoot.appendingPathComponent(coreJS).path, jsType)
        }
        b.register("GET", "ui/{name}") { req, args in
            guard let name = args["name"], let f = shellWebFile("ui/" + name) else { throw ApiError(404, "没有这个端点") }
            return try shellSendFile(req, shell.webRoot.appendingPathComponent(f.rel).path, f.ctype)
        }
        b.registerResource { path, _ in
            guard let f = shellWebFile(path) else { return nil }
            let u = shell.webRoot.appendingPathComponent(f.rel)
            return DocsPy.isFile(u.path) ? u : nil
        }
    }
}
