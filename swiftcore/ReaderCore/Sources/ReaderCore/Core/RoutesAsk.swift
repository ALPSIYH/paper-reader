import Foundation

// 问 AI 的接口（tts_server.py 的 r_ask、ask_prepare、ask_answer、AskStore.add_round），加上密钥（POST keys）和云端测试连接（POST machines/cloud/test）。
//   POST ask                  一行一行的 NDJSON 事件（registerLines）：start → delta…（continue、tool、note）→ cut? → usage → saved → done；失败时 error → done。
//                             开始之前就能判定的错误以 BackendError.status(状态码, JSON 文字) 结束；{dry_run: true} 只回一行 JSON（这次会发送的前缀与摘要）。
//                             读的人不读了（停止回答、关分页）：下一次写出事件时发现，关闭上游连接，已产生的部分存进对话并标 stopped。
//                             同一条也登记成一般的接口（send）：dry_run 和各种错误是 JSON；其余把整串事件当成回应内容一次给。
//   POST keys                 {provider: dashscope|deepseek, key?, region?}：不带 key 只查找，回应只有遮罩。开发实例不写钥匙圈。
//   POST machines/cloud/test  云端测试连接（会用掉一句的额度）。

final class AskService: @unchecked Sendable {
    let app: CoreApp
    let registry: LLMRegistry
    let client: LLMClient
    let papers: PaperDocs
    init(_ app: CoreApp) {
        self.app = app
        registry = LLMRegistry.shared(app)
        client = LLMClient(app)
        papers = PaperDocs(app: app)
    }

    struct Prep {
        var docID: String, question: String, prefix: String, anchor: PJ, messages: [PJ], sent: PJ, userMessage: String, tools: [PJ]?, fullText: String, dryRun: Bool
    }

    // _ask_int：非负整数（真假值不算），否则是空值
    static func askInt(_ v: PJ) -> PJ {
        switch v {
        case .int(let i): return i >= 0 ? v : .null
        case .big(let s): return s.hasPrefix("-") ? .null : v
        default: return .null
        }
    }
    // AskStore.view
    static func turnView(_ r: CoreDB.Row) -> PJ {
        func j(_ k: String) -> PJ { (r[k] as? String).flatMap { PJ.parse($0) } ?? .null }
        return .obj([("id", PJ.from(r["id"])), ("doc_id", PJ.from(r["doc_id"])), ("seq", PJ.from(r["seq"])), ("role", PJ.from(r["role"])), ("content", PJ.from(r["content"])),
                     ("prefix", PJ.from(r["prefix"])), ("anchor", j("anchor")), ("stopped", .bool(NotesPy.truthy(r["stopped"]))), ("usage", j("usage")), ("origin", j("origin")),
                     ("sent", j("sent")), ("created_at", PJ.from(r["created_at"])), ("deleted_at", PJ.from(r["deleted_at"]))])
    }
    // AskStore.recent：这篇最近几轮（依顺序）
    func recent(_ docID: String, _ rounds: Int) throws -> [PJ] {
        try app.db.all("SELECT * FROM ask_turns WHERE doc_id=? AND deleted_at IS NULL ORDER BY seq DESC, id DESC LIMIT ?", [docID, rounds * 2]).reversed().map(Self.turnView)
    }
    // AskStore.add_round：一轮问答（提问与回答）在同一个交易写入，seq 相邻
    func addRound(_ docID: String, question: String, prefix: String, anchor: PJ, sent: PJ, answer: String, stopped: Bool, usage: PJ) throws -> [PJ] {
        let uid = "t_" + NotesPy.tokenHex(8), aid = "t_" + NotesPy.tokenHex(8), at = CoreTime.nowISO()
        func jdump(_ v: PJ) -> Any? { v.isNull ? nil : v.dumps(compact: true) }
        let q = NotesPy.bind(question), p = NotesPy.bind(prefix), a = NotesPy.bind(answer)
        try app.db.tx {
            let seq = (try app.db.val("SELECT MAX(seq) FROM ask_turns WHERE doc_id=?", [docID]) as? NSNumber)?.intValue ?? 0
            let head = "INSERT INTO ask_turns(id, doc_id, seq, role, content, prefix, anchor, stopped, usage, sent, created_at) VALUES(?,?,?,?,"
            try app.db.run(head + "\(q.sql),\(p.sql),?,?,?,?,?)", [uid, docID, seq + 1, "user", q.arg, p.arg, jdump(anchor), 0, nil, jdump(sent), at])
            try app.db.run(head + "\(a.sql),?,?,?,?,?,?)", [aid, docID, seq + 2, "assistant", a.arg, nil, jdump(anchor), stopped ? 1 : 0, jdump(usage), nil, at])
        }
        return try [uid, aid].compactMap { try app.db.one("SELECT * FROM ask_turns WHERE id=?", [$0]).map(Self.turnView) }
    }

    // r_ask 的开头加 ask_prepare：验证请求并组好消息
    func prepare(_ req: BackendRequest) throws -> Prep {
        let body = try req.docsJSON()
        if let id = body.get("doc_id").string, let pm = try CoreDocs.shared(app).paperMapping(id), pm["source"]?.equals("none") ?? false {
            throw ApiError(409, "这篇还没有阅读稿，先生成阅读稿再提问", ["no_text": true])          // 书库文献还没有阅读稿：文档里只有一页占位文字
        }
        guard let docID = body.get("doc_id").string, !DocsPy.strip(docID).isEmpty, DocsPy.len(docID) <= 40 else { throw ApiError(400, "doc_id 必须是 40 字以内的文字") }
        let doc = try NotesPy.requireDoc(app, docID)
        let dry = body.get("dry_run").truthy
        var q = "（你的问题）"
        let rawQ = body.get("question")
        if !(dry && !(rawQ.string.map { !DocsPy.strip($0).isEmpty } ?? false)) {
            guard let s = rawQ.string, !DocsPy.strip(s).isEmpty, DocsPy.len(s) <= AskText.questionLimit else { throw ApiError(400, "question 必须是 \(AskText.questionLimit) 字以内的文字") }
            q = DocsPy.strip(s)
        }
        let rawFull = body.get("full_text")
        var full = ""
        if rawFull.truthy {
            guard let s = rawFull.string, DocsPy.len(s) <= AskText.fullTextLimit else { throw ApiError(400, "full_text 必须是 \(AskText.fullTextLimit) 字以内的文字") }
            full = s
        }
        let meta = body.get("full_text_meta")
        func count(_ k: String) -> PJ { let v = Self.askInt(meta.get(k)); return v.truthy ? v : .int(0) }
        let images = count("images"), blocks = count("blocks")
        let pos: PJ = { if case .obj = body.get("position") { return body.get("position") }; return .obj([]) }()
        let sel: PJ = { if case .obj = body.get("selection") { return body.get("selection") }; return .null }()
        let prefix = AskText.prefix(position: pos, selection: sel, progress: body.get("progress"))
        let history = AskText.history(try recent(docID, AskText.rounds))
        let userMsg = AskText.userMessage(prefix, q)
        let tools = AskToolDefs.offered(app, lib: papers.lib)
        let p = registry.provider(for: .ask)
        let (msgs, sent) = AskText.compose(p, title: doc.str("title") ?? "", full: full, blocks: blocks, images: images, history: history, userMsg: userMsg, tools: tools)
        var anchor = PJ.null
        if let s = pos.get("sentence").string, !DocsPy.strip(s).isEmpty {             // make_anchor
            let t = DocsPy.strip(s)
            anchor = .obj([("b", Self.askInt(pos.get("block"))), ("h", .str(DocsMD.anchorHash(t))), ("t", .str(DocsPy.prefix(t, 40))), ("s", .str(t))])
        }
        return Prep(docID: docID, question: q, prefix: prefix, anchor: anchor, messages: msgs, sent: sent, userMessage: userMsg, tools: tools, fullText: full, dryRun: dry)
    }
    func dryView(_ prep: Prep) -> PJ { .obj([("prefix", .str(prep.prefix)), ("sent", prep.sent), ("user_message", .str(prep.userMessage))]) }
    // 开始送事件之前的守门：不是替身时，开发实例挡下付费调用，没有密钥回 need_key
    func gate() throws {
        if registry.fake { return }
        do { try registry.requirePaid("\(registry.provider(for: .ask).name) 问答") }
        catch { throw ApiError(403, LLMPaidBlocked.message, ["paid_blocked": true]) }
        let p = registry.provider(for: .ask)
        if registry.secret(p).isEmpty { throw ApiError(400, "需要先设置 \(p.name) 密钥", ["need_key": true]) }
    }

    // ask_answer。emit 写一行事件，读的人不在了就抛 AskClientGone
    func answer(_ prep: Prep, emit: @escaping (PJ) throws -> Void) {
        let p = registry.provider(for: .ask)
        let tools = (prep.tools ?? []).isEmpty ? nil : prep.tools
        let kit = tools.map { AskToolKit(app: app, docID: prep.docID, fullText: prep.fullText, tools: $0, papers: papers, client: client, emit: emit) }
        let run = AskRun(client: client, messages: prep.messages, tools: tools, callTool: kit.map { k in { try k.call($0, $1) } })
        var error: String?
        do {
            try emit(.obj([("t", .str("start")), ("doc_id", .str(prep.docID)), ("prefix", .str(prep.prefix)), ("sent", prep.sent)]))
            try run.run(onDelta: { try emit(.obj([("t", .str("delta")), ("text", .str($0))])) }, onContinue: { try emit(.obj([("t", .str("continue")), ("n", .int($0))])) })
        } catch is AskClientGone { run.stopped = true }
        catch let e as AskUpstream { error = e.message }
        catch let e as LLMError { error = e.text }
        catch is LLMPaidBlocked { error = LLMPaidBlocked.message }
        catch let e { error = "\(e)" }
        if run.calls > 0 {                                            // ask_record_usage
            LLMUsage.add(app.db, provider: LLMRegistry.shared(app).provider(for: .ask).id, prompt: run.promptTokens, cached: run.cacheHitTokens, completion: run.completionTokens)
        }
        var sent = prep.sent
        if let kit, !kit.trace.isEmpty, case .obj(let o) = sent { sent = .obj(o + [("tools", kit.tracePJ)]) }      // 这一轮查了什么、写了什么
        var saved: [PJ]?
        let answer = run.answerText
        if error == nil, !DocsPy.strip(answer).isEmpty {
            saved = try? addRound(prep.docID, question: prep.question, prefix: prep.prefix, anchor: prep.anchor, sent: sent, answer: answer, stopped: run.stopped, usage: .obj(run.view()))
        }
        if run.stopped { return }
        do {
            if run.cut { try emit(.obj([("t", .str("cut"))])) }
            if run.calls > 0 { try emit(.obj([("t", .str("usage"))] + run.view() + [("month", LLMUsage.month(app.db, sync: app.sync))])) }
            if let saved { try emit(.obj([("t", .str("saved")), ("turns", .arr(saved))])) }
            else if error == nil { error = "\(p.name) 没有回复内容" }
            if let error { try emit(.obj([("t", .str("error")), ("message", .str(error))])) }
            try emit(.obj([("t", .str("done"))]))
        } catch {}
    }

    static func status(_ e: ApiError) -> BackendError { .status(e.status, String(decoding: e.response.body, as: UTF8.self)) }

    func lines(_ req: BackendRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { cont in
            let t = Thread {
                do {
                    let prep = try self.prepare(req)
                    if prep.dryRun { cont.yield(self.dryView(prep).dumps()); cont.finish(); return }
                    try self.gate()
                    self.answer(prep) { obj in if case .terminated = cont.yield(obj.dumps()) { throw AskClientGone() } }
                    cont.finish()
                } catch let e as ApiError { cont.finish(throwing: Self.status(e)) }
                catch { cont.finish(throwing: Self.status(ApiError(500, "服务器错误：\(error)"))) }
            }
            t.stackSize = 8 << 20
            t.start()
        }
    }

    func whole(_ req: BackendRequest) async throws -> BackendResponse {
        try await LLMClient.detached {
            let prep = try self.prepare(req)
            if prep.dryRun { return Self.json(200, self.dryView(prep)) }
            try self.gate()
            var out = ""
            self.answer(prep) { out += $0.dumps() + "\n" }
            return BackendResponse(status: 200, headers: ["content-type": "application/x-ndjson; charset=utf-8", "cache-control": "no-store"], body: Data(out.utf8))
        }
    }
    static func json(_ status: Int, _ v: PJ) -> BackendResponse {
        BackendResponse(status: status, headers: ["content-type": "application/json; charset=utf-8", "cache-control": "no-store"], body: Data(v.dumps().utf8))
    }

    // ---------- 密钥 ----------
    // mask_key
    static func maskKey(_ k: String) -> String {
        let u = Array(k.unicodeScalars)
        if u.isEmpty { return "" }
        return u.count > 12 ? DocsPy.str(u.prefix(5)) + "…" + DocsPy.str(u.suffix(4)) : DocsPy.str(u.prefix(2)) + "…" + DocsPy.str(u.suffix(2))
    }
    // load_cfg：默认值上盖文件里的键（键的顺序是默认值的顺序、文件里多出来的排在后面）
    func loadConfig() -> [(String, PJ)] {
        var c = CoreAudio.defaultCfg
        if let d = try? DocsPy.readBytes(app.dataDir.appendingPathComponent("tts_config.json").path), case .obj(let o)? = PJ.parse(d) { for (k, v) in o { SpeechPy.put(&c, k, v) } }
        return c
    }
    // set_key
    func setKey(_ body: PJ) throws -> PJ {
        // provider：dashscope、deepseek，或者设置里登记的任何一家（G2）；密钥放在那一家登记的钥匙圈账号下
        guard let prov = body.get("provider").string, !prov.isEmpty else { throw ApiError(400, "要给出 provider（服务商的代号）") }
        guard prov == "dashscope" || prov == "deepseek" || registry.provider(id: prov) != nil else { throw ApiError(400, "没有这家服务商") }
        let other = prov == "dashscope" || prov == "deepseek" ? nil : registry.provider(id: prov)
        let account = other?.key.account ?? prov, service = other?.key.service ?? LLMKeychain.service
        var saved: [(String, PJ)]?
        if body.has("key") {
            if registry.dev && !(PreviewServices.active && service == PreviewServices.keychainService) { throw ApiError(403, PreviewServices.previewBundle ? "测试实例不写入钥匙串。" : "开发模式不写入钥匙圈（钥匙圈和用户的 app 共用）") }
            let raw = body.get("key")
            guard !raw.truthy || raw.string != nil else { throw ApiError(500, "服务器错误：'\(raw.typeName)' object has no attribute 'strip'") }
            let key = DocsPy.strip(raw.string ?? "")
            guard registry.keychain.write(service, account, key) else { throw ApiError(500, "写入钥匙圈失败") }
            LLMKeychain.forget(service, account)
            // DeepSeek 的密钥另有两处记在进程里（语音合成、翻译与摘要读的那一个，和「设置了没有」）：一起忘掉，新密钥马上生效，不用重启
            if prov == "deepseek" { SynthEngine.forgetKey(); NotesAskInfo.forget() }
            // 配置文件整份写回（save_cfg）。读、改、写在文档锁里做，写之前现读：改配置的各条接口（CoreAudio.putConfig）都是拿着这把锁写文件的，
            // 所以这里读到的一定是最新的，不会把同时进行的修改（例如切换语音服务）用先前读到的内容盖掉。钥匙圈的读写要起子进程，留在锁外
            let docs = CoreDocs.shared(app)
            let region = body.get("region")
            saved = docs.sync {
                var cfg = loadConfig()
                if region.equals("intl") || region.equals("cn") { SpeechPy.put(&cfg, "cloud_region", region) }
                try? Data(CoreAudio.dumpsIndented(.obj(cfg)).utf8).write(to: app.dataDir.appendingPathComponent("tts_config.json"))      // 写不进去只是不写
                return cfg
            }
            // DeepSeek 密钥也是云端声音的密钥（D44）；换的是现用语音服务商的密钥也一样：清掉通道的错误状态，重新判断
            if other == nil || SpeechCatalog.service(app).provider.id == prov { CoreSynth.shared(app).resetCloud() }
            docs.sync { _ = try? docs.event("keys", "\(prov == "dashscope" ? "云端 API" : (other?.name ?? "DeepSeek")) 密钥已\(key.isEmpty ? "清除" : "更新")") }
        }
        let cur = other.map { registry.secret($0) } ?? registry.secret(account: prov)
        return .obj([("provider", .str(prov)), ("configured", .bool(!cur.isEmpty)), ("masked", .str(Self.maskKey(cur))),
                     ("region", (saved ?? loadConfig()).last { $0.0 == "cloud_region" }?.1 ?? .str("intl"))])
    }

    // ---------- 云端测试连接 ----------
    // r_machines_cloud_test、cloud_test。body 里可以带 provider（语音服务商的代号）：测那一家；不带就测现用的那一家
    func cloudTest(_ body: PJ) throws -> PJ {
        let cfg = loadConfig()
        let text = body.get("text").truthy ? (body.get("text").string ?? body.get("text").pyStr) : "这是一句语音测试。"
        let synth = CoreSynth.shared(app)
        var target = synth.engine.target()
        if !body.get("provider").isNull {
            guard let id = body.get("provider").string, let s = SpeechCatalog.service(app, id: id) else { throw ApiError(400, "没有这家语音服务商") }
            target = synth.liveTarget(of: s)
        }
        let service = target.service
        // 没给声音时：DeepSeek 照原来读配置的 cloud_voice，别家用它自己的默认声音
        let voiceV = body.get("voice").truthy ? body.get("voice") : service.isBuiltin ? (cfg.last { $0.0 == "cloud_voice" }?.1 ?? .null) : .str(service.defaultVoice)
        let t0 = Date()
        var res: [(String, PJ)], diag: [PJ] = []
        do {
            do { try registry.requirePaid("\(service.name) 语音合成") } catch { throw SynthPaidBlocked() }
            let data = try synth.engine.synthCloud(text, voiceV.string ?? "", target)
            LLMUsage.add(app.db, service.usageKind, DocsPy.len(text))
            synth.noteCloudOK(target, wake: true)          // 测的不是现用的一家时，通道的状态不动（noteCloudOK 自己分辨）
            // path：这一次请求的地址，照所测那一家的快照拼（和 synthCloud 里发请求用的是同一个）
            res = [("ok", .bool(true)), ("path", .str(target.base + service.endpoint.path)),
                   ("seconds", .float(SpeechPy.round(Date().timeIntervalSince(t0), 1))), ("audio_s", .float(SpeechPy.round(Double(data.count - 44) / 2 / 24000, 1)))]
        } catch is SynthPaidBlocked {
            throw ApiError(403, SynthPaidBlocked.message, ["paid_blocked": true])
        } catch let e as SynthCloudError {
            // 试过的路径：synth_cloud 在 HTTP 错误、连不上、回应不是音频这三种情况记一笔
            if e.message.contains(" → "), !e.message.contains("回传的音频太短") { diag.append(.str(e.message)) }
            res = [("ok", .bool(false)), ("error", .str(e.message)), ("kind", .str(e.kind))]
        }
        // source：所测那一家的状态（它的密钥、验证过没有；通道的错误状态只有测现用的一家时才带）
        return .obj(res + [("tried", .arr(diag)), ("source", LLMPy.ordered(synth.cloudView(target)))])
    }
}

public extension CoreRoutes {
    static func registerAsk(_ b: LocalBackend, _ app: CoreApp) {
        let ask = AskService(app)
        b.registerLines("POST", "ask") { req, _ in ask.lines(req) }
        b.register("POST", "ask") { req, _ in try await ask.whole(req) }
        b.register("POST", "keys") { req, _ in AskService.json(200, try ask.setKey(try req.docsJSON())) }
        b.register("POST", "machines/cloud/test") { req, _ in
            let body = try req.docsJSON()
            return try await LLMClient.detached { AskService.json(200, try ask.cloudTest(body)) }
        }
    }
}
