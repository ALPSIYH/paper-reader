import Foundation

// 朗读稿由内核自己算（G9）：原来由界面里不显示的网页组件加载旧网页版脚本来做的几件事，改由这里提供。
//   POST docs/{id}/scripts/register        算出这篇两个家族的朗读稿；还没登记、内容已变或中英对照判定不同时登记。回 {registered, segments:{家族: 段数}}
//   POST docs/{id}/scripts/scope           {lang?, mode?}：换朗读语言或阅读范围，连同新的朗读稿在一个交易里生效；选跳过实证而还没标过章节时先标注。回 scripts/apply 的结果
//   POST docs/{id}/ask/payload            问 AI 要发送的内容（AskBuild.swift）
//   GET  docs/{id}/sentences               各句 [序号, 所在区块, 原文]，另带标题、有效的朗读语言、是否中英对照（逐句跟读、标注章节用）
// 切分用 ReaderParse（与 v2dev/reader-core.js 逐段对照过）。
extension CoreSpeech {
    struct Built { let res: RP.Result, hash: String, payloads: [PJ], row: CoreDocs.Row }
    static func rpRules(_ r: PJ) -> RP.Rules {
        var x = RP.Rules()
        if let v = r.get("skipMode").string { x.skipMode = v }
        if let v = r.get("figMode").string { x.figMode = v }
        if case .bool(let v) = r.get("skipUrls") { x.skipUrls = v }
        if case .bool(let v) = r.get("skipMeta") { x.skipMeta = v }
        if case .bool(let v) = r.get("skipRefs") { x.skipRefs = v }
        return x
    }
    // core.js 的 scriptsFor：用这篇现在的设置（或给定的语言、范围）算出朗读稿
    func build(_ id: String, lang over: String? = nil, mode overMode: String? = nil) throws -> Built {
        let (text, row) = try docs.text(id)
        let rules = try docs.rules()
        let (mode, skip) = try effectiveMode(row, overMode)
        let skipTexts = skip.compactMap { $0.string }
        let lang = over ?? row.str("lang") ?? "all"
        let res = RP.parse(text, rules: CoreSpeech.rpRules(rules), lang: lang, skipSections: mode == "all" ? [] : skipTexts, hasAsset: true, docId: id)
        let hash = row.str("content_hash") ?? ""
        let segs: [PJ] = res.segments().map { s in
            .obj([("text", .str(s.text)), ("i", .arr(s.i.map { .int($0) })), ("s", .arr(s.s.map { .str($0) })), ("b", s.b.map { .int($0) } ?? .null)])
        }
        var rulePairs: [(String, PJ)] = []
        for k in ["skipMode", "skipUrls", "figMode", "skipMeta", "skipRefs"] { rulePairs.append((k, rules.get(k))) }
        var payloads: [PJ] = []
        if !segs.isEmpty {
            for f in CoreDocs.families {
                var p: [(String, PJ)] = [("doc_id", .str(id)), ("family", .str(f)), ("rev", .int(parserRev)), ("rules", .obj(rulePairs)), ("lang", .str(res.lang))]
                if mode != "all" { p.append(("mode", .str(mode))); p.append(("skip", .arr(skip))) }
                p.append(("content_hash", .str(hash))); p.append(("bilingual", .bool(res.bilingual))); p.append(("segments", .arr(segs)))
                payloads.append(.obj(p))
            }
        }
        return Built(res: res, hash: hash, payloads: payloads, row: row)
    }
    func registerBuilt(_ id: String) throws -> [String: Any] {
        guard RP.parserRev == parserRev else { throw ApiError(409, "切分程序与朗读稿的修订号不一致", ["rev": parserRev]) }
        let b = try build(id)
        let fams = (try docs.scriptsStatus(b.row)["families"] as? [String: Any]) ?? [:]
        var need = b.res.bilingual != ((b.row.int("bilingual") ?? 0) != 0)
        for p in b.payloads {
            let f = fams[p.get("family").string ?? ""] as? [String: Any]
            if f == nil || (f?["registered"] as? Bool) != true || (f?["stale"] as? Bool) == true { need = true }
        }
        if need && !b.payloads.isEmpty { _ = try scriptsRegister(.arr(b.payloads)) }
        var counts: [String: Any] = [:]
        for p in b.payloads { counts[p.get("family").string ?? ""] = p.get("segments").array?.count ?? 0 }
        return ["registered": need && !b.payloads.isEmpty, "segments": counts]
    }
    func applyScope(_ id: String, _ body: PJ, synced: Bool = false) throws -> [String: Any] {
        guard RP.parserRev == parserRev else { throw ApiError(409, "切分程序与朗读稿的修订号不一致", ["rev": parserRev]) }
        let lang = body.get("lang").string, mode = body.get("mode").string
        if let lang, !["all", "zh", "en"].contains(lang) { throw ApiError(400, "lang 只能是 all、zh、en") }
        if let mode, !CoreSpeech.readModes.contains(mode) { throw ApiError(400, "mode 只能是 " + CoreSpeech.readModes.joined(separator: "、")) }
        guard lang != nil || mode != nil else { throw ApiError(400, "要给出 lang 或 mode") }
        let b = try build(id, lang: lang, mode: mode)
        var ch: [(String, PJ)] = []
        if let lang { ch.append(("lang", .str(lang))) }
        if let mode { ch.append(("read_mode", .str(mode))) }
        ch.append(("version", .int(b.row.int("version") ?? 1)))
        return try scriptsApply(.obj([("docs", .obj([(id, .obj(ch))])), ("scripts", .arr(b.payloads))]), synced: synced)
    }
    func sentencesView(_ id: String) throws -> [String: Any] {
        let b = try build(id)
        let m = AskBuild.model(try docs.text(id).text, b.res)
        return ["sentences": b.res.sentences.map { [$0.i, $0.b as Any? ?? NSNull(), $0.full] as [Any] },
                "headings": m.headings.map { h in
                    ["b": h.b, "level": h.level, "text": h.text, "i": h.i, "refs": h.refs, "skip": h.skip as Any? ?? NSNull(), "skip_kind": h.skipKind as Any? ?? NSNull()] as [String: Any]
                },
                "lang": b.res.lang, "bilingual": b.res.bilingual, "content_hash": b.hash]
    }
}

extension CoreRoutes {
    static func registerSpeechBuild(_ b: LocalBackend, _ app: CoreApp) {
        let core = CoreDocs.shared(app)
        let speech = CoreSpeech.shared(app)
        @Sendable func json(_ o: Any) -> BackendResponse {
            var r = BackendResponse.json(200, o)
            r.headers["cache-control"] = "no-store"
            return r
        }
        b.register("POST", "docs/{id}/scripts/register") { _, args in
            let id = args["id"] ?? ""
            return try core.sync {
                let out = try speech.registerBuilt(id)
                if out["registered"] as? Bool == true { core.poke("scripts") }
                return json(out)
            }
        }
        b.register("POST", "docs/{id}/scripts/scope") { req, args in
            let id = args["id"] ?? ""
            let body = try req.docsJSON()
            // 选了跳过实证而这篇还没标过章节：先标（一篇一次），再换
            let heads: [PJ]? = try core.sync {
                guard let mode = body.get("mode").string, mode != "all", CoreSpeech.readModes.contains(mode) else { return nil }
                if let sec = try core.sections(id), case .arr? = sec["empirical"] { return nil }
                return AskBuild.sectionStarts(AskBuild.model(try core.text(id).text, try speech.build(id).res))
            }
            if let heads, !heads.isEmpty { _ = try await labelSections(core, id, .obj([("headings", .arr(Array(heads.prefix(400))))])) }
            return try core.sync {
                let out = try speech.applyScope(id, body)
                core.poke("scripts", replanRog: true)
                return json(out)
            }
        }
        // 问 AI 要发送的内容：{question, b?, i?, selection?} → 直接交给 POST ask
        b.register("POST", "docs/{id}/ask/payload") { req, args in
            let id = args["id"] ?? ""
            let body = try req.docsJSON()
            return try core.sync { json(try speech.askPayload(id, body)) }
        }
        b.register("GET", "docs/{id}/sentences") { _, args in
            let id = args["id"] ?? ""
            return try core.sync { json(try speech.sentencesView(id)) }
        }
    }
}
