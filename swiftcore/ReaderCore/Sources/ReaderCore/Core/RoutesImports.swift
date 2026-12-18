import Foundation

// 把 PDF 转成阅读稿的接口（照 tts_server.py 的 r_imports_*；工作本身在 ImportsCore.swift，转换在 Python 的子进程里）：
//   GET    imports                 转换的清单 {jobs, dir, dir_tilde}
//   POST   imports/pdf             {paths | pick: true, playlist_id?, position?, force?} → 202 {jobs, duplicates}（没有新工作时 200）
//   POST   imports/pdf/upload      本体是 PDF 字节，X-Filename＝文件名（百分号编码）；?playlist_id=&position=&force=1 → 202／200 {job, duplicate}
//   POST   docs/{id}/reconvert     按文档重新转换（用文件头记着的原 PDF，结果取代这一篇）→ 202 {job}；不是 PDF 转来的 409，原 PDF 不在 404
//   POST   imports/{jid}/cancel    取消（排队的直接取消；进行中的结束子进程）
//   POST   imports/{jid}/retry     失败或已取消的重新排队
//   DELETE imports/{jid}           从清单里拿掉这一条记录
//   POST   imports/dir             {path | pick: true} 改转换结果的文件夹
// 没搬：imports/{jid}/reveal、imports/dir/reveal（在 Finder 显示）。
public extension CoreRoutes {
    private static func importsJSON(_ status: Int, _ object: Any) -> BackendResponse {
        var r = BackendResponse.json(status, object)
        r.headers["cache-control"] = "no-store"; r.headers["x-content-type-options"] = "nosniff"
        r.headers["content-length"] = String(r.body.count)
        return r
    }
    private static func importsGuard<T>(_ body: () throws -> T) throws -> T {
        do { return try body() }
        catch let e as JobsPaidBlocked { throw ApiError(403, e.description, ["paid_blocked": true]) }
        catch let e as JobsPyError { throw ApiError(500, "服务器错误：" + e.message) }
    }
    static func importsOffload<T>(_ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { c in DispatchQueue.global().async { c.resume(with: Result { try importsGuard(body) }) } }
    }
    private static let importsDocID = DocsPy.Regex("^[di]_[0-9a-f]{12}\\z")
    private static func importsJobID(_ args: [String: String]) throws -> String {
        guard let jid = args["jid"], ImportsCore.reJobID.match(jid) != nil else { throw ApiError(404, "没有这个端点") }
        return jid
    }

    static func registerImports(_ b: LocalBackend, _ app: CoreApp) {
        let imports = ImportsCore.shared(app)
        // 文档删掉时，转换记录里指着它的那几条一起拿掉（ImportJobs.forget）
        let playlists = CorePlaylists.shared(app)
        let prevRemoved = playlists.onDocRemoved
        playlists.onDocRemoved = { id in prevRemoved?(id); imports.forget(id) }

        b.register("GET", "imports") { _, _ in importsJSON(200, imports.payload()) }

        b.register("POST", "imports/pdf") { req, _ in
            let body = try req.docsJSON()
            var paths: [String] = []
            if body.get("pick").isTrue {
                paths = try await importsOffload { try imports.pick() }
                if paths.isEmpty { return importsJSON(200, ["jobs": [Any](), "cancelled": true] as [String: Any]) }
            } else {
                guard case .arr(let a) = body.get("paths"), !a.isEmpty, a.count <= 50 else { throw ApiError(400, "paths 必须是 1–50 个 PDF 路径，或用 pick: true 开选文件对话框") }
                paths = a.compactMap { $0.string }.filter { !$0.isEmpty }
                if paths.count != a.count { throw ApiError(400, "paths 必须是 1–50 个 PDF 路径，或用 pick: true 开选文件对话框") }
            }
            let list = paths
            let (jobs, dups) = try await importsOffload { try imports.submit(list, playlistId: body.get("playlist_id"), position: body.get("position"), force: body.get("force").isTrue) }
            return importsJSON(jobs.isEmpty ? 200 : 202, ["jobs": jobs.map { imports.view($0) }, "duplicates": dups] as [String: Any])
        }

        b.register("POST", "imports/pdf/upload") { req, _ in
            let q = req.query
            var pos: Int?
            if let p = q["position"], !p.isEmpty {
                guard case .some(.some(let v)) = CoreDocs.pyInt(p) else { throw ApiError(400, "position 必须是整数") }
                pos = v
            }
            let header = req.headers.first { $0.key.lowercased() == "x-filename" }?.value ?? ""
            let unq = ImportsFS.unquote(header)
            let name = unq.isEmpty ? "document.pdf" : unq
            let data = req.body ?? Data()
            if data.count > ImportsCore.uploadMax { throw ApiError(413, "PDF 超过 128 MB，请改用 [加入 PDF…] 选文件") }
            let pid = q["playlist_id"].flatMap { $0.isEmpty ? nil : $0 }
            if q["local"] == "1" {
                return importsJSON(200, try await importsOffload { try imports.localPDF(data, filename:name, playlist:pid) })
            }
            let force = q["force"] == "1"
            let (job, dup) = try await importsOffload { try imports.upload(data, filename: name, playlistId: pid, position: pos, force: force) }
            return importsJSON(job == nil ? 200 : 202, ["job": job.map { imports.view($0) as Any } ?? NSNull(), "duplicate": dup.map { $0 as Any } ?? NSNull()] as [String: Any])
        }

        b.register("POST", "docs/{id}/reconvert") { _, args in
            guard let id = args["id"], importsDocID.match(id) != nil else { throw ApiError(404, "没有这个端点") }
            let job = try await importsOffload { try imports.reconvert(id) }
            return importsJSON(202, ["job": imports.view(job)])
        }

        b.register("POST", "imports/{jid}/cancel") { _, args in
            let jid = try importsJobID(args)
            return importsJSON(200, ["job": try importsGuard { try imports.cancel(jid) }])
        }
        b.register("POST", "imports/{jid}/retry") { _, args in
            let jid = try importsJobID(args)
            return importsJSON(200, ["job": try importsGuard { try imports.retry(jid) }])
        }
        b.register("DELETE", "imports/{jid}") { _, args in
            let jid = try importsJobID(args)
            return importsJSON(200, try importsGuard { try imports.remove(jid) })
        }
        b.register("POST", "imports/dir") { req, _ in
            let body = try req.docsJSON()
            return importsJSON(200, try await importsOffload { try imports.setDir(body) })
        }
    }
}
