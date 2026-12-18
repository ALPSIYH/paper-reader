import Foundation

// 模型服务商的设置（G2）：设置页用来新增、修改、删除服务商，并指定每种工作用哪一家、哪个模型。
// 存在配置文件 tts_config.json 的 providers、ask_provider、task_providers、task_models 里（格式见 LLMProvider.swift 开头）。
//   GET    providers                 {providers:[…], tasks:[{task, name, provider, model, chosen_provider, chosen_model}], default_provider}
//   PUT    providers/{id}            {name, base, model, models?, labels?, context_tokens?, max_tokens?, price_in?, price_hit?, price_out?（每百万 token，元）}：新增或修改；id 是 deepseek 时只改内建那一家的栏位。
//                                    只做语音的服务商（PUT speech-providers/{id} 建的，chat 是 null）在这里补了 model 就也能聊天
//   DELETE providers/{id}            删掉这一家（内建的 DeepSeek 删的是改过的栏位）；指给它的工作退回默认；它是现用的语音服务商时，朗读先切回 DeepSeek
//   PUT    providers/tasks           {default_provider?, tasks?: {task: {provider?, model?}}}：null 或空字串＝不另外指定
// 密钥仍用 POST keys {provider, key}，provider 可以是这里任何一家的 id。密钥只进钥匙圈，不进配置文件。
enum ProvidersCore {
    // 界面上每种工作的名称
    static let taskNames: [(LLMTask, String)] = [(.ask, "问 AI"), (.translate, "翻译"), (.summary, "摘要"), (.overview, "全文概览"), (.sections, "章节标注"), (.chat, "综述与其他")]
    static let idRule = RP.RX("^[a-z0-9][a-z0-9_-]{0,31}\\z")
    static let reserved: Set<String> = ["dashscope", "tasks", "active"]      // dashscope 是另一把密钥的名字；tasks、active 是路径里的固定字
    static let maxProviders = 20

    // 服务商的代号、接口地址、家数的规则，PUT providers/{id} 与 PUT speech-providers/{id} 共用。给了哪一样就查哪一样
    static func check(id: String? = nil, base: String? = nil, count: Int? = nil) throws {
        if let id {
            guard idRule.test(id) else { throw ApiError(400, "服务商的代号只能用小写字母、数字、连字符和下划线，最多 32 个字符") }
            guard !reserved.contains(id) else { throw ApiError(400, "这个代号已被占用") }
        }
        if let base {
            guard let u = URL(string: base), let scheme = u.scheme?.lowercased(), scheme == "https" || scheme == "http", let host = u.host, !host.isEmpty else { throw ApiError(400, "接口地址要以 https:// 或 http:// 开头") }
            guard scheme == "https" || host == "127.0.0.1" || host == "localhost" else { throw ApiError(400, "接口地址要用 https（本机地址除外）") }
        }
        if let count { guard count <= maxProviders else { throw ApiError(400, "服务商最多 \(maxProviders) 家") } }
    }
    // 现用语音服务商的地址变了（before 是改之前的）：在途的请求取消掉照新地址重发，通道的错误状态是对着旧地址记的，清掉重新判断
    private static func speechBaseChanged(_ app: CoreApp, _ id: String, before: String?) {
        if SpeechCatalog.service(app).provider.id == id, LLMRegistry.shared(app).provider(id: id)?.baseURL != before { CoreSynth.shared(app).endpointChanged() }
    }

    static func view(_ app: CoreApp) -> [String: Any] {
        let reg = LLMRegistry.shared(app)
        let all = reg.providers()
        let cfgTask = reg.cfg("task_providers"), cfgModel = reg.cfg("task_models")
        let stored = Set((reg.cfg("providers").array ?? []).compactMap { $0.get("id").string })
        // 单价：这一家自己填的；内建的 DeepSeek 没填时用「密钥与用量」里原来那一组
        let prefs = (try? SettingsPrefs(app: app).all()) ?? [:]
        func price(_ p: LLMProvider, _ kp: KeyPath<LLMProvider, Double?>, _ pref: String) -> Any {
            if let v = p[keyPath: kp] { return v }
            if p.id == "deepseek", let n = prefs[pref] as? NSNumber, !(prefs[pref] is NSNull) { return n.doubleValue }
            return NSNull()
        }
        let providers: [[String: Any]] = all.map { p in
            var models = [p.modelText] + p.models + p.labels.keys.sorted()
            var seen = Set<String>(); models = models.filter { !$0.isEmpty && seen.insert($0).inserted }
            return ["id": p.id, "name": p.name, "base": p.baseURL, "model": p.modelText, "models": models.map { ["id": $0, "name": p.labels[$0] ?? $0] },
                    "context_tokens": p.contextTokens, "max_tokens": p.maxTokens, "builtin": p.id == "deepseek", "modified": stored.contains(p.id),
                    // configured：钥匙圈里真的有这一家的密钥（替身引擎不算，免得没填密钥的也显示已设置）
                    "configured": !reg.secret(p).isEmpty, "chat": p.chat != nil,
                    "price_in": price(p, \.priceIn, "price_in"), "price_hit": price(p, \.priceHit, "price_hit"), "price_out": price(p, \.priceOut, "price_out"),
                    "web_search": p.endpoints[.webSearch] != nil, "tts": p.endpoints[.tts] != nil, "ocr": p.endpoints[.ocr] != nil]
        }
        let tasks: [[String: Any]] = taskNames.map { t, name in
            let p = reg.provider(for: t)
            return ["task": t.rawValue, "name": name, "provider": p.id, "provider_name": p.name, "model": p.modelText, "model_name": p.label,
                    "chosen_provider": cfgTask.get(t.rawValue).string.flatMap { $0.isEmpty ? nil : $0 } as Any? ?? NSNull(),
                    "chosen_model": cfgModel.get(t.rawValue).string.flatMap { $0.isEmpty ? nil : $0 } as Any? ?? NSNull()]
        }
        return ["providers": providers, "tasks": tasks, "default_provider": all.first { $0.id == reg.cfg("ask_provider").string && $0.chat != nil }?.id ?? "deepseek"]
    }

    // 估算费用用的单价（输入、输出，每百万 token）：这件事实际找的那一家的；没填回 nil
    static func prices(_ app: CoreApp, for task: LLMTask) -> (Double, Double)? {
        let p = LLMRegistry.shared(app).provider(for: task)
        if let i = p.priceIn, let o = p.priceOut { return (i, o) }
        guard p.id == "deepseek", let prefs = try? SettingsPrefs(app: app).all(), let i = (prefs["price_in"] as? NSNumber)?.doubleValue, let o = (prefs["price_out"] as? NSNumber)?.doubleValue,
              !(prefs["price_in"] is NSNull), !(prefs["price_out"] is NSNull) else { return nil }
        return (i, o)
    }

    static func text(_ v: PJ, _ what: String, max: Int, required: Bool) throws -> String? {
        if v.isNull { if required { throw ApiError(400, "要填\(what)") }; return nil }
        guard let s = v.string else { throw ApiError(400, "\(what)必须是文字") }
        let t = DocsPy.strip(s)
        if t.isEmpty { if required { throw ApiError(400, "要填\(what)") }; return nil }
        guard t.utf16.count <= max else { throw ApiError(400, "\(what)太长（最多 \(max) 个字符）") }
        return t
    }
    static func number(_ v: PJ, _ what: String, _ range: ClosedRange<Int>) throws -> Int? {
        if v.isNull { return nil }
        guard let n = v.pureInt, range.contains(n) else { throw ApiError(400, "\(what)必须是 \(range.lowerBound) 到 \(range.upperBound) 之间的整数") }
        return n
    }

    static func put(_ app: CoreApp, _ id: String, _ body: PJ) throws -> [String: Any] {
        try check(id: id)
        guard case .obj = body else { throw ApiError(400, "请求内容必须是对象") }
        let reg = LLMRegistry.shared(app)
        let baseBefore = reg.provider(id: id)?.baseURL
        var list = reg.cfg("providers").array ?? []
        let at = list.firstIndex { $0.get("id").string == id }
        let isNew = at == nil && id != "deepseek"
        var entry: [(String, PJ)] = []
        if let at, case .obj(let o) = list[at] { entry = o } else { entry = [("id", .str(id))] }
        func set(_ k: String, _ v: PJ?) { if let v { SpeechPy.put(&entry, k, v) } }
        set("name", try text(body.get("name"), "名称", max: 40, required: isNew).map { .str($0) })
        if let base = try text(body.get("base"), "接口地址", max: 300, required: isNew) {
            try check(base: base)
            set("base", .str(base))
        }
        if let model = try text(body.get("model"), "模型", max: 100, required: isNew) {
            set("model", .str(model))
            entry.removeAll { $0.0 == "chat" && $0.1.isNull }      // 只做语音的那一项补了模型：不再标成不能聊天
        }
        if body.has("models") {
            guard case .arr(let ms) = body.get("models"), ms.count <= 40 else { throw ApiError(400, "可选模型必须是清单（最多 40 个）") }
            set("models", .arr(try ms.compactMap { try text($0, "模型", max: 100, required: false).map { .str($0) } }))
        }
        if body.has("labels") {
            guard case .obj(let ls) = body.get("labels"), ls.count <= 40, ls.allSatisfy({ $0.1.string != nil }) else { throw ApiError(400, "模型的显示名称必须是「模型: 名称」的对照") }
            set("labels", body.get("labels"))
        }
        set("context_tokens", try number(body.get("context_tokens"), "上下文长度", 1000...10_000_000).map { .int($0) })
        set("max_tokens", try number(body.get("max_tokens"), "单次输出上限", 100...1_000_000).map { .int($0) })
        for k in ["price_in", "price_hit", "price_out"] where body.has(k) {
            let v = body.get(k)
            if v.isNull { entry.removeAll { $0.0 == k }; continue }
            var n: Double?
            switch v { case .int(let i): n = Double(i); case .float(let d): n = d; default: break }
            guard let n, n.isFinite, n >= 0, n <= 100_000 else { throw ApiError(400, "单价必须是 0 到 100000 之间的数字，或留空") }
            SpeechPy.put(&entry, k, v)
        }
        if let at { list[at] = .obj(entry) } else { list.append(.obj(entry)) }
        try check(count: list.count)
        CoreAudio.shared(app).putConfig([("providers", .arr(list))])
        speechBaseChanged(app, id, before: baseBefore)
        let name = reg.provider(id: id)?.name ?? id
        let docs = CoreDocs.shared(app)
        _ = try? docs.event("keys", "模型服务商「\(name)」已\(isNew ? "新增" : "修改")")
        return view(app)
    }

    // 从配置里拿掉这一家（内建的 DeepSeek 拿掉的是改过的栏位），指给它的工作退回默认。回它的名字；配置里没有这一家回 nil。
    // 它是现用的语音服务商时，朗读先切回 DeepSeek（SpeechProviders.activate：文档的声音、配方、排着的合成一并整理）
    static func drop(_ app: CoreApp, _ id: String) throws -> String? {
        let reg = LLMRegistry.shared(app)
        guard (reg.cfg("providers").array ?? []).contains(where: { $0.get("id").string == id }) else { return nil }
        let before = reg.provider(id: id)
        if id != "deepseek", SpeechCatalog.service(app).provider.id == id { _ = try SpeechProviders.activate(app, nil) }
        var list = reg.cfg("providers").array ?? []
        if let at = list.firstIndex(where: { $0.get("id").string == id }) { list.remove(at: at) }
        var pairs: [(String, PJ?)] = [("providers", list.isEmpty ? nil : .arr(list))]
        if id != "deepseek" {
            // 指给它的工作退回默认
            if reg.cfg("ask_provider").string == id { pairs.append(("ask_provider", nil)) }
            var tp: [(String, PJ)] = [], tm: [(String, PJ)] = []
            if case .obj(let o) = reg.cfg("task_providers") { tp = o }
            if case .obj(let o) = reg.cfg("task_models") { tm = o }
            let gone = Set(tp.filter { $0.1.string == id }.map { $0.0 })
            if !gone.isEmpty {
                tp.removeAll { gone.contains($0.0) }; tm.removeAll { gone.contains($0.0) }
                pairs.append(("task_providers", tp.isEmpty ? nil : .obj(tp))); pairs.append(("task_models", tm.isEmpty ? nil : .obj(tm)))
            }
        }
        CoreAudio.shared(app).putConfig(pairs)
        speechBaseChanged(app, id, before: before?.baseURL)
        return before?.name ?? id
    }
    static func remove(_ app: CoreApp, _ id: String) throws -> [String: Any] {
        guard let name = try drop(app, id) else {
            if id == "deepseek" { return view(app) }
            throw ApiError(404, "没有这家服务商")
        }
        _ = try? CoreDocs.shared(app).event("keys", id == "deepseek" ? "模型服务商「\(name)」已恢复默认设置" : "模型服务商「\(name)」已删除")
        return view(app)
    }

    static func setTasks(_ app: CoreApp, _ body: PJ) throws -> [String: Any] {
        guard case .obj = body else { throw ApiError(400, "请求内容必须是对象") }
        let reg = LLMRegistry.shared(app)
        let all = reg.providers()
        func chatProvider(_ id: String) throws -> LLMProvider {
            guard let p = all.first(where: { $0.id == id }) else { throw ApiError(400, "没有这家服务商：\(id)") }
            guard p.chat != nil else { throw ApiError(400, "「\(p.name)」不能用于这项工作") }
            return p
        }
        var pairs: [(String, PJ?)] = []
        var defaultId = reg.cfg("ask_provider").string.flatMap { $0.isEmpty ? nil : $0 } ?? "deepseek"
        if body.has("default_provider") {
            let v = body.get("default_provider")
            if v.isNull || v.equals("") || v.equals("deepseek") { pairs.append(("ask_provider", nil)); defaultId = "deepseek" }
            else { guard let id = v.string else { throw ApiError(400, "default_provider 必须是服务商的代号") }; _ = try chatProvider(id); pairs.append(("ask_provider", .str(id))); defaultId = id }
        }
        if body.has("tasks") {
            guard case .obj(let ts) = body.get("tasks") else { throw ApiError(400, "tasks 必须是「工作: {provider, model}」的对照") }
            var tp: [(String, PJ)] = [], tm: [(String, PJ)] = []
            if case .obj(let o) = reg.cfg("task_providers") { tp = o }
            if case .obj(let o) = reg.cfg("task_models") { tm = o }
            let known = Set(taskNames.map { $0.0.rawValue })
            for (task, v) in ts {
                guard known.contains(task) else { throw ApiError(400, "没有这项工作：\(task)") }
                guard case .obj = v else { throw ApiError(400, "tasks 的每一项必须是 {provider, model}") }
                if v.has("provider") {
                    let pv = v.get("provider")
                    tp.removeAll { $0.0 == task }
                    if !(pv.isNull || pv.equals("")) { guard let id = pv.string else { throw ApiError(400, "provider 必须是服务商的代号") }; _ = try chatProvider(id); tp.append((task, .str(id))) }
                }
                if v.has("model") {
                    let mv = v.get("model")
                    tm.removeAll { $0.0 == task }
                    if !(mv.isNull || mv.equals("")) {
                        guard let m = mv.string else { throw ApiError(400, "model 必须是文字") }
                        let p = try chatProvider(tp.first { $0.0 == task }?.1.string ?? defaultId)
                        guard m == p.modelText || p.models.contains(m) || p.labels[m] != nil else { throw ApiError(400, "「\(p.name)」没有登记模型 \(m)") }
                        tm.append((task, .str(m)))
                    }
                }
            }
            pairs.append(("task_providers", tp.isEmpty ? nil : .obj(tp))); pairs.append(("task_models", tm.isEmpty ? nil : .obj(tm)))
        }
        guard !pairs.isEmpty else { throw ApiError(400, "没有要修改的内容") }
        CoreAudio.shared(app).putConfig(pairs)
        _ = try? CoreDocs.shared(app).event("keys", "各项工作使用的模型已修改")
        return view(app)
    }
}

extension CoreRoutes {
    static func registerProviders(_ b: LocalBackend, _ app: CoreApp) {
        let core = CoreDocs.shared(app)
        @Sendable func json(_ o: Any) -> BackendResponse { var r = BackendResponse.json(200, o); r.headers["cache-control"] = "no-store"; return r }
        b.register("GET", "providers") { _, _ in core.sync { json(ProvidersCore.view(app)) } }
        b.register("PUT", "providers/tasks") { req, _ in let body = try req.docsJSON(); return try core.sync { json(try ProvidersCore.setTasks(app, body)) } }
        b.register("PUT", "providers/{id}") { req, args in let body = try req.docsJSON(); return try core.sync { json(try ProvidersCore.put(app, args["id"] ?? "", body)) } }
        b.register("DELETE", "providers/{id}") { _, args in try core.sync { json(try ProvidersCore.remove(app, args["id"] ?? "")) } }
    }
}
