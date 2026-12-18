import Foundation

// 合成这一组的接口（tts_server.py 的 r_segments_redo、r_events、r_events_seen），以及把调度接到别组留的钩子上。
// 逻辑在 SynthScheduler.swift（调度、写入缓存、云端状态）、SynthEngine.swift（调用现用的那一家语音服务、替身）、SynthAudio.swift（音频数值）、SynthBus.swift（事件流）。
// 应用怎么用：
//   CoreRoutes.registerSynth(b, app) 之后调度就在跑（CoreSynth.cloudWorkers 条工作线程，现在是 8）；CoreSynth.shared(app).stop() 停、start() 再起。
//   播放器照旧发 POST docs/{id}/playhead（带 client、playing）就会排合成；音频文件的地址用 LocalBackend.resourceURL(片段的 url)（或 CoreSpeech.cacheFileURL）。
//   事件流：LocalBackend.lines(GET events?client=…&takeover=1)，或直接 CoreSynth.shared(app).eventLines(client:takeover:)。
// 没搬：/production/*（在音频设置那一组）；POST /exit、GET /health 在 RoutesShell.swift、清单的预先合成（P2）、ROG、Mac 本机的模型。
public extension CoreRoutes {
    private static func synthJSON(_ status: Int, _ object: Any) -> BackendResponse {
        var r = BackendResponse.json(status, object)
        r.headers["cache-control"] = "no-store"; r.headers["x-content-type-options"] = "nosniff"
        r.headers["content-length"] = String(r.body.count)
        return r
    }

    static func registerSynth(_ b: LocalBackend, _ app: CoreApp) {
        let core = CoreDocs.shared(app)
        let speech = CoreSpeech.shared(app)
        let synth = CoreSynth.shared(app)
        synth.attach()
        synth.start()

        // 重做这个语音片段：{doc_id, n, voice?}。只排 P0、强制重做；马上回 202，结果经事件流的 segment（或 task）通知
        b.register("POST", "segments/redo") { req, _ in
            let body = try req.docsJSON()
            return try core.sync {
                let idV = body.get("doc_id")
                guard let id = idV.string, let doc = try core.get(id) else { throw ApiError(404, "找不到这篇文档", ["doc_id": idV.any]) }
                let vIn = body.get("voice")
                let voiceV: PJ = vIn.truthy ? vIn : (doc.str("voice").map { .str($0) } ?? .null)
                if voiceV.unhashable { throw docsServerError("unhashable type: '\(voiceV.typeName)'") }
                guard let voice = voiceV.string, let fam = speech.voiceFamily(voice) else { throw ApiError(400, "不认得的声音：\(voiceV.pyStr)") }
                guard let rec = try speech.scriptActive(doc, fam) else {
                    throw ApiError(404, "这篇还在准备，稍后再试", ["doc_id": doc.str("id") ?? id, "family": fam])
                }
                let segs = rec.segs
                guard let n = body.get("n").pureInt, n >= 0, n < segs.count else { throw ApiError(400, "n 必须是 0–\(segs.count - 1) 的语音片段序号") }
                let docVoice = doc.str("voice"), docSource = doc.str("source")
                let source = docVoice.map { DocsPy.same($0, voice) } == true ? (docSource ?? "") : speech.defaultSource(voice, preferred: docSource)
                try core.checkVoiceSource(.str(voice), .str(source))
                let vname = DocsPy.partition(voice, ":").2
                let channel = CoreSpeech.channelOf(fam, source)
                let text = segs.texts[n]
                var state = "queued"
                var key: Any = NSNull()
                if channel == "cloud" {
                    let w = try synth.request(text, fam, vname, source, prio: 0, origin: "redo", sentences: segs.sentences(n), force: true, docId: doc.str("id") ?? id, n: n)
                    state = w.state ?? "queued"
                    key = w.task?.key as Any? ?? NSNull()
                } else {
                    // 这个内核只有云端这一条通道：别的来源（Mac 本机、ROG）的重做排不了。回应照 Python 的样子（已排队），随后经事件流说这一段失败
                    _ = try speech.playable(text, fam, vname, source)
                    key = CoreSpeech.taskKey(fam, vname, source, text)
                    synth.rejectUnsupported(docId: doc.str("id") ?? id, n: n, source: source)
                }
                try core.event("synth", "重做「\(CoreDocs.shortTitle(doc.str("title")))」的第 \(n + 1) 段（\(DocsPy.len(text)) 字，\(core.sourceLabel(source) ?? source)）")
                return synthJSON(202, ["ok": true, "doc_id": doc.str("id") ?? id, "n": n, "voice": voice, "channel": channel, "state": state, "key": key])
            }
        }

        // 合成面板打开过：睡眠摘要算看过
        b.register("POST", "events/seen") { _, _ in
            let ts = CoreTime.nowISO()
            try app.db.tx { try app.db.run("INSERT INTO meta(key, value) VALUES('summary_seen', ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", [PJ.str(ts).dumps(compact: true)]) }
            return synthJSON(200, ["ok": true, "seen_at": ts])
        }

        // 事件流（r_events）。长连接登记在逐行的出口上：b.lines(GET events?client=…&takeover=1) 一行一行给 SSE 的文字，读的那一方结束时断开。
        // client 不合格时流以 BackendError.status(400, JSON 文字) 结束
        b.registerLines("GET", "events") { req, _ in
            let cid = req.query["client"] ?? ""
            guard SynthBus.reClient.match(cid) != nil else { return AsyncThrowingStream { $0.finish(throwing: BackendError.status(400, #"{"error":"client 必须是 8–64 个英数字（建议用 uuid）"}"#)) } }
            return synth.bus.lines(client: cid, takeover: req.query["takeover"] == "1")
        }
        // 一问一答的出口也留着（比对用）：只验 client，合格时回一份开场的内容（retry 与 hello）就结束，不登记成作用中的 client
        b.register("GET", "events") { req, _ in
            let cid = req.query["client"] ?? ""
            guard SynthBus.reClient.match(cid) != nil else { throw ApiError(400, "client 必须是 8–64 个英数字（建议用 uuid）") }
            let lines = ["retry: 3000", ""] + SynthSseClient.frame("hello", synth.status(cid, synth.bus.activeId == cid)) + ["", ""]
            return BackendResponse(status: 200, headers: ["content-type": "text/event-stream; charset=utf-8", "cache-control": "no-store", "x-accel-buffering": "no"],
                                   body: Data(lines.joined(separator: "\n").utf8))
        }
        // 音频文件的地址（给系统的播放控件）：b.resourceURL("cache/<文件名>")，也就是语音片段的 url 字段
        b.registerResource { path, _ in speech.cacheFileURL(path) }
    }
}

public extension CoreSynth {
    // 把调度接到别组留的钩子上（只接一次；原来挂着的回调照样先调用）
    internal func attach() {
        cond.lock()
        if attached { cond.unlock(); return }
        attached = true
        cond.unlock()
        lastCurrent = docs.current
        // Scheduler.poke：文档、朗读稿、配方、索引变了，重新计划。换篇时照 Scheduler._switch 记一笔「停止预先合成」
        let prevPoke = docs.onPoke
        docs.onPoke = { [self] reason, replan in
            prevPoke?(reason, replan)
            noteSwitch(reason)
            poke(reason)
        }
        // EventBus.publish：最近记录（recent）、清单（playlists）
        let prevPublish = docs.onPublish
        docs.onPublish = { [self] event, data in prevPublish?(event, data); bus.publish(event, data) }
        // EventBus.coverage_changed
        let prevCov = speech.onCoverageChanged
        speech.onCoverageChanged = { [self] ids in prevCov?(ids); bus.coverageChanged(ids) }
        // Scheduler.clear_runaway_backoff：音频设置那一组清掉「合成异常」的片段之后，放开这些片段的失败等待
        let audio = CoreAudio.shared(app)
        let prevClear = audio.onClearRunawayBackoff
        audio.onClearRunawayBackoff = { [self] in prevClear?(); clearRunawayBackoff() }
        // 事件流：hello 的内容、连上之后重新计划、作用中的 client（播放位置只认它送来的）
        bus.status = { [self] cid, a in status(cid, a) }
        bus.onConnect = { [self] in poke("client") }
        bus.onActiveChanged = { [self] id in docs.sync { docs.activeClientId = id }; poke("client") }
    }

    // 事件流的各行（SSE 的文字，空行不送）。读的那一方结束（取消）时自动断开
    func eventLines(client: String, takeover: Bool = true) -> AsyncThrowingStream<String, Error> { bus.lines(client: client, takeover: takeover) }
    // 音频文件的地址（给系统的播放控件）：path 是语音片段的 url 字段（/cache/<文件名>）
    func fileURL(_ path: String) -> URL? { speech.cacheFileURL(path) }

    // 这个内核做不了的重做（来源不是云端）：经事件流说这一段失败
    internal func rejectUnsupported(docId: String, n: Int, source: String) {
        let name = docs.sourceLabel(source) ?? source
        bus.publish("task", ["doc_id": docId, "n": n, "state": "failed", "error": "这个版本只用 \(SpeechCatalog.service(app).name) 合成，\(name)的语音片段不能重做", "kind": "unsupported"] as [String: Any])
    }
}
