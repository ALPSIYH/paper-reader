import Foundation

// 朗读稿、配方、缓存索引、已备好比例这一组的接口（tts_server.py 的 r_scripts、r_scripts_missing、r_scripts_apply、r_coverage、r_coverage_preview、
// r_doc_segments、r_cache_file）。逻辑在 SpeechCore.swift（配方、缓存索引）、SpeechScripts.swift（朗读稿）、SpeechCoverage.swift（音频进度）。
// 没搬：合成调度（Scheduler、Engines、Rog*）、音频设置与音频库（/audio-library、/audio-settings）、/segments/redo、/production/*、/events。
// 调度器的重新计划走 CoreDocs.onPoke；事件流的 coverage_changed 走 CoreSpeech.onCoverageChanged；索引的变动另有 CoreSpeech.indexListeners。
public extension CoreRoutes {
    private static let reSpeechDocID = DocsPy.Regex("^[di]_[0-9a-f]{12}\\z")
    private static let reCacheName = DocsPy.Regex("^r[0-9a-f]{8}-[0-9a-f]{20}\\.wav\\z")
    private static let reRange = DocsPy.Regex("^[\(DocsPy.S)]*bytes=([0-9]*)-([0-9]*)[\(DocsPy.S)]*\\z")

    // send_json：JSON 回应一律带 Cache-Control: no-store 和 X-Content-Type-Options: nosniff
    private static func speechJSON(_ status: Int, _ object: Any) -> BackendResponse {
        var r = BackendResponse.json(status, object)
        r.headers["cache-control"] = "no-store"; r.headers["x-content-type-options"] = "nosniff"
        r.headers["content-length"] = String(r.body.count)
        return r
    }
    // int(q.get(key) or 默认值)：回 (夹在 Int 范围里的值, 原样的值)；不是整数回 nil（Python 的 ValueError）
    private static func queryInt(_ q: [String: String], _ key: String, _ fallback: Int) -> (Int, Any)? {
        guard let s = q[key], !s.isEmpty else { return (fallback, fallback) }
        guard let parsed = CoreDocs.pyInt(s) else { return nil }
        if let v = parsed { return (v, v) }
        // 超过 64 位的整数：值夹到边界，回应里原样写出
        let t = DocsPy.strip(s).replacingOccurrences(of: "_", with: "")
        let neg = t.hasPrefix("-")
        return (neg ? Int.min : Int.max, NSDecimalNumber(string: t.hasPrefix("+") ? String(t.dropFirst()) : t))
    }

    static func registerSpeech(_ b: LocalBackend, _ app: CoreApp) {
        let core = CoreDocs.shared(app)
        let speech = CoreSpeech.shared(app)            // 这里就建好：启动时重算配方、和缓存文件夹同步（和服务的 App.__init__ 一样）

        // App.touch_played：播放位置被调度之后，记下那个音频文件的 last_played。接在文档那一组留的钩子后面
        let prevPlayhead = core.onPlayheadScheduled
        core.onPlayheadScheduled = { id in prevPlayhead?(id); try? speech.touchPlayedDoc(id) }
        // Scripts.forget：一篇文档被移除之后丢掉缓存的朗读稿
        let playlists = CorePlaylists.shared(app)
        let prevRemoved = playlists.onDocRemoved
        playlists.onDocRemoved = { id in prevRemoved?(id); speech.scriptsForget(id) }

        // 登记朗读稿：{scripts:[{doc_id, family, rev, rules, lang, content_hash, bilingual, segments:[{text, i, s, b}]}]}。
        // rev 和内核的 PARSER_REV 不同 → 409；只接受作用中的版本；登记之后，这篇这个家族的其他版本删掉
        b.register("POST", "scripts") { req, _ in
            let body = try req.docsJSON()
            return try core.sync {
                let out = try speech.scriptsRegister(body.get("scripts"))
                core.poke("scripts")
                return speechJSON(200, out)
            }
        }

        // 作用中的版本还没登记（none）或内容已变（stale）的文档：{docs:[{id, title, voice, family, reason}], parser_rev}
        b.register("GET", "scripts/missing") { _, _ in
            try core.sync { speechJSON(200, ["docs": try speech.scriptsMissing(), "parser_rev": speech.parserRev]) }
        }

        // {prefs:{rules}, docs:{id:{lang, read_mode, version}}, scripts:[…], note?}：在一个交易里切换规则和朗读稿，失败就整批不生效
        b.register("POST", "scripts/apply") { req, _ in
            let body = try req.docsJSON()
            return try core.sync {
                let out = try speech.scriptsApply(body)
                core.poke("scripts", replanRog: true)
                return speechJSON(200, out)
            }
        }

        // ?doc=<id>&voice=&source=（完整，含 bitmap）或 ?docs=<id>,<id>…（每篇各自的声音与来源，不含 bitmap；某一篇有问题时那一项是 {doc_id, error, status}）
        b.register("GET", "coverage") { req, _ in
            let q = req.query
            let voice: PJ = q["voice"].map { .str($0) } ?? .null, source: PJ = q["source"].map { .str($0) } ?? .null
            return try core.sync {
                if let list = q["docs"], !list.isEmpty {
                    var items: [[String: Any]] = []
                    for d in DocsPy.split(list, ",").filter({ !$0.isEmpty }).prefix(500) {
                        do { items.append(try speech.coverageCompute(d, voice: voice, source: source, brief: true)) }
                        catch let e as ApiError { items.append(e.extra.merging(["doc_id": d, "error": e.message, "status": e.status]) { _, new in new }) }
                    }
                    return speechJSON(200, ["items": items])
                }
                if let d = q["doc"], !d.isEmpty { return speechJSON(200, try speech.coverageCompute(d, voice: voice, source: source)) }
                throw ApiError(400, "需要 doc=<文档 id> 或 docs=<id>,<id>…")
            }
        }

        // 影响预告：{items:[{doc_id, voice?, source?, script?}]}
        b.register("POST", "coverage/preview") { req, _ in
            let body = try req.docsJSON()
            return try core.sync { speechJSON(200, try speech.coveragePreview(body)) }
        }

        // 语音片段（电脑版播放器的主要调用）：?from=&n=&voice=&source=
        b.register("GET", "docs/{id}/segments") { req, args in
            guard let id = args["id"], reSpeechDocID.match(id) != nil else { throw ApiError(404, "没有这个端点") }
            let q = req.query
            guard let (frm, shown) = queryInt(q, "from", 0), let (nRaw, _) = queryInt(q, "n", 20) else { throw ApiError(400, "from、n 必须是整数") }
            let n = min(200, max(1, nRaw))
            return try core.sync {
                speechJSON(200, try speech.coverageSegments(id, voice: q["voice"].map { .str($0) } ?? .null, source: q["source"].map { .str($0) } ?? .null, from: frm, fromShown: shown, n: n))
            }
        }

        // 缓存里的音频文件：纯读文件、没有副作用（支持 Range）。应用里的播放器不必经过这里，直接用 CoreSpeech.cacheFileURL 的文件地址
        b.register("GET", "cache/{name}") { req, args in
            guard let name = args["name"], reCacheName.match(name) != nil else { throw ApiError(404, "没有这个端点") }
            let path = speech.cachePath(name)
            guard let st = DocsPy.st(path) else { throw ApiError(404, "找不到文件") }
            let size = Int(st.size), ctype = "audio/wav"
            var start = 0, end = size - 1, code = 200
            func bad() -> BackendResponse {
                BackendResponse(status: 416, headers: ["content-type": ctype, "content-length": "0", "content-range": "bytes */\(size)", "x-content-type-options": "nosniff"], body: Data())
            }
            if let rng = req.docsHeader("Range"), !rng.isEmpty {
                guard let m = reRange.match(rng), let a = m[1], let z = m[2], !(a.isEmpty && z.isEmpty) else { return bad() }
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
            var headers = ["content-type": ctype, "content-length": String(end - start + 1), "accept-ranges": "bytes", "cache-control": "private, max-age=86400", "x-content-type-options": "nosniff"]
            if code == 206 { headers["content-range"] = "bytes \(start)-\(end)/\(size)" }
            return BackendResponse(status: code, headers: headers, body: body)
        }
    }
}

public extension CoreSpeech {
    // 给系统的播放控件用的文件地址：path 是接口的路径（cache/<文件名> 或 /cache/<文件名>，也就是语音片段的 url 字段）。名字不合格式或文件不在回 nil
    func cacheFileURL(_ path: String) -> URL? {
        let p = path.hasPrefix("/") ? String(path.dropFirst()) : path
        guard p.hasPrefix("cache/") else { return nil }
        let name = String(p.dropFirst("cache/".count))
        guard CoreSpeech.reNewName.match(name) != nil, DocsPy.isFile(cachePath(name)) else { return nil }
        return URL(fileURLWithPath: cachePath(name))
    }
}
