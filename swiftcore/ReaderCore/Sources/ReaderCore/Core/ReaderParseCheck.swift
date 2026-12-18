import Foundation

// 切分的对照（G9）：拿已登记的朗读稿逐段比。输入是从 reader.db 只读导出的一份 JSON
//（每行：doc_id、family、script_version、content_hash、params、segments、path），不碰数据库本身。
//   corecheck parse <导出.json> <阅读器数据目录> [只看某篇的 id]
public enum ReaderParseCheck {
    public static func main(_ args: [String]) -> Int32 {
        guard args.count >= 2, let data = FileManager.default.contents(atPath: args[0]),
              let rows = PJ.parse(String(decoding: data, as: UTF8.self))?.array else { print("用法：corecheck parse <导出.json> <数据目录> [doc_id]"); return 2 }
        let dataDir = args[1], only = args.count > 2 ? args[2] : nil
        var same = 0, diff = 0, skipped: [String: Int] = [:], segs = 0
        var texts: [String: String?] = [:]
        for r in rows {
            let id = r.get("doc_id").string ?? "", fam = r.get("family").string ?? ""
            if let only, only != id { continue }
            if texts[id] == nil {
                let path = r.get("path").string.flatMap { $0.isEmpty ? nil : $0 } ?? (dataDir + "/imports/" + id + ".md")
                texts[id] = .some(FileManager.default.contents(atPath: path).flatMap { String(data: $0, encoding: .utf8) }.map { DocsPy.normalizeText($0) })
            }
            guard let md = texts[id] ?? nil else { skipped["文件读不到", default: 0] += 1; continue }
            guard DocsPy.sha1Hex(md) == r.get("content_hash").string else { skipped["文字在登记后改过", default: 0] += 1; continue }
            guard let p = PJ.parse(r.get("params").string ?? ""), let want = PJ.parse(r.get("segments").string ?? "")?.array else { skipped["记录读不懂", default: 0] += 1; continue }
            var rules = RP.Rules()
            let pr = p.get("rules")
            if let v = pr.get("skipMode").string { rules.skipMode = v }
            if let v = pr.get("figMode").string { rules.figMode = v }
            if case .bool(let v) = pr.get("skipUrls") { rules.skipUrls = v }
            if case .bool(let v) = pr.get("skipMeta") { rules.skipMeta = v }
            if case .bool(let v) = pr.get("skipRefs") { rules.skipRefs = v }
            let skip = (p.get("skip").array ?? []).compactMap { $0.string }
            let res = RP.parse(md, rules: rules, lang: p.get("lang").string ?? "all", skipSections: p.get("mode").string == "skip_empirical" ? skip : [])
            let mine = res.segments()
            segs += want.count
            var first = -1, what = ""
            for k in 0..<max(mine.count, want.count) {
                guard k < mine.count, k < want.count else { first = k; what = "段数 \(mine.count) 对 \(want.count)"; break }
                let w = want[k], m = mine[k]
                let wt = w.get("t").string ?? w.get("text").string ?? ""
                if Array(wt.utf16) != Array(m.text.utf16) { first = k; what = "文字\n      登记：\(wt.prefix(160))\n      现在：\(m.text.prefix(160))"; break }
                let wi = (w.get("i").array ?? []).compactMap { $0.pureInt }
                if wi != m.i { first = k; what = "句子范围 \(m.i) 对 \(wi)"; break }
                let ws = (w.get("s").array ?? []).compactMap { $0.string }
                if ws != m.s { first = k; what = "分句"; break }
                if w.get("b").pureInt != m.b { first = k; what = "区块 \(String(describing: m.b)) 对 \(String(describing: w.get("b").pureInt))"; break }
            }
            if first < 0 { same += 1 } else { diff += 1; print("不同 \(id) \(fam) 第 \(first) 段：\(what)") }
        }
        print("相同 \(same) 份，不同 \(diff) 份，共 \(segs) 段；跳过 \(skipped)")
        return diff == 0 ? 0 : 1
    }
}

// corecheck parsedump <任务.json> <输出.json>：按任务（[{key, path, rules, lang, skip}]）切分并把结果写出来，供和原版脚本的输出比较
public enum ReaderParseDump {
    public static func main(_ args: [String]) -> Int32 {
        guard args.count >= 2, let data = FileManager.default.contents(atPath: args[0]), let jobs = PJ.parse(String(decoding: data, as: UTF8.self))?.array else { return 2 }
        var out: [String: Any] = [:]
        for j in jobs {
            guard let key = j.get("key").string, let path = j.get("path").string,
                  let md = FileManager.default.contents(atPath: path).flatMap({ String(data: $0, encoding: .utf8) }).map({ DocsPy.normalizeText($0) }) else { continue }
            var rules = RP.Rules()
            let pr = j.get("rules")
            if let v = pr.get("skipMode").string { rules.skipMode = v }
            if let v = pr.get("figMode").string { rules.figMode = v }
            if case .bool(let v) = pr.get("skipUrls") { rules.skipUrls = v }
            if case .bool(let v) = pr.get("skipMeta") { rules.skipMeta = v }
            if case .bool(let v) = pr.get("skipRefs") { rules.skipRefs = v }
            let r = RP.parse(md, rules: rules, lang: j.get("lang").string ?? "all", skipSections: (j.get("skip").array ?? []).compactMap { $0.string })
            let bs = Set(r.blocks.compactMap { $0.b }).sorted()
            out[key] = [
                "lang": r.lang, "bilingual": r.bilingual, "stats": [r.stats.zh, r.stats.en, r.stats.total], "enFirst": r.enFirst,
                "groups": r.groups.map { ["text": $0.text, "idx": $0.idx, "segs": $0.segs, "lang": $0.lang ?? "any"] as [String: Any] },
                "sentences": r.sentences.map { ["text": $0.text, "raw": $0.raw, "b": $0.b as Any? ?? NSNull(), "heading": $0.heading, "lang": $0.lang, "hint": $0.hint, "block": $0.block] as [String: Any] },
                "headings": r.headings.map { ["level": $0.level, "text": $0.text, "idx": $0.idx, "refs": $0.refs, "skip": $0.skip as Any? ?? NSNull(), "skipKind": $0.skipKind as Any? ?? NSNull(), "b": $0.b as Any? ?? NSNull()] as [String: Any] },
                "blocks": r.blocks.map { ["tag": $0.tag, "cls": $0.cls, "text": $0.text, "read": $0.read, "b": $0.b as Any? ?? NSNull(), "lang": $0.lang, "skip": $0.skip as Any? ?? NSNull(), "structSkip": $0.structSkip, "langs": $0.langs] as [String: Any] },
                "pairs": bs.map { [$0, r.pairOf($0) as Any? ?? NSNull()] as [Any] },
                "mdBlocks": RP.mdBlocks(md).map { [$0.kind, $0.text, $0.img] as [Any] },
            ] as [String: Any]
        }
        guard let d = try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys]) else { return 3 }
        FileManager.default.createFile(atPath: args[1], contents: d)
        print("写出 \(out.count) 份")
        return 0
    }
}

// corecheck askdump <任务.json> <输出.json>：按任务拼问 AI 的发送内容并写出来，供和原版脚本（ask.js）的输出比较
public enum AskBuildDump {
    public static func main(_ args: [String]) -> Int32 {
        guard args.count >= 2, let data = FileManager.default.contents(atPath: args[0]), let jobs = PJ.parse(String(decoding: data, as: UTF8.self))?.array else { return 2 }
        var out: [String: Any] = [:]
        for j in jobs {
            guard let key = j.get("key").string, let path = j.get("path").string,
                  let md = FileManager.default.contents(atPath: path).flatMap({ String(data: $0, encoding: .utf8) }).map({ DocsPy.normalizeText($0) }) else { continue }
            let r = RP.parse(md, rules: CoreSpeech.rpRules(j.get("rules")), lang: j.get("lang").string ?? "all", skipSections: [])
            let m = AskBuild.model(md, r)
            let ranges = (j.get("ranges").array ?? []).map { ($0.array ?? []).compactMap { $0.pureInt } }
            var ps: [Any] = []
            for t in j.get("targets").array ?? [] {
                do { ps.append(try AskBuild.payload(docId: "x", m, question: "q", i: t.get("i").pureInt, b: t.get("b").pureInt, selection: t.get("selection").string, ranges: ranges)) }
                catch { ps.append(["error": "\(error)"]) }
            }
            out[key] = ["payloads": ps, "headings": m.headings.map { [$0.b, $0.level, $0.text, $0.label, $0.title, $0.i, $0.refs, $0.skip as Any? ?? NSNull(), $0.skipKind as Any? ?? NSNull()] as [Any] },
                        "starts": AskBuild.sectionStarts(m).map { $0.any }] as [String: Any]
        }
        guard let d = try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys]) else { return 3 }
        FileManager.default.createFile(atPath: args[1], contents: d)
        print("写出 \(out.count) 份")
        return 0
    }
}

// corecheck provider <本机替身服务的地址>：不联网、不读钥匙圈。按一家 OpenAI 兼容服务商的登记去调本机的替身服务，
// 打印取回的值与用量；替身服务那边记下收到的路径、请求头和请求内容，用来核对「换一家之后请求确实照那一家的登记发」
public enum ProviderCheck {
    public static func main(_ args: [String]) -> Int32 {
        guard let base = args.first, base.hasPrefix("http://127.0.0.1:") else { print("只连本机地址"); return 2 }
        let entry = PJ.obj([("id", .str("other")), ("name", .str("另一家")), ("base", .str(base + "/v1/")), ("model", .str("m-large")),
                            ("chat", .obj([("path", .str("/chat/completions")), ("max_tokens_field", .str("max_completion_tokens")), ("temperature", .bool(false)),
                                           ("extra_body", .obj([("reasoning_effort", .str("low"))]))]))])
        guard let p = LLMRegistry.merge(entry, onto: nil) else { return 3 }
        JobsLLM.sleepScale = 0
        do {
            let r = try JobsLLM.importJSON(key: "test-key", system: "系统提示", user: "用户内容", maxTokens: 321, provider: p)
            print("值", r.value.dumps(), "用量", r.usage.inTokens, r.usage.hit, r.usage.out)
        } catch { print("出错", error) }
        do { _ = try JobsLLM.importJSON(key: "bad-key", system: "s", user: "u", maxTokens: 5, provider: p) } catch { print("密钥不对时", (error as? ApiError)?.message ?? "\(error)") }
        return 0
    }
}
