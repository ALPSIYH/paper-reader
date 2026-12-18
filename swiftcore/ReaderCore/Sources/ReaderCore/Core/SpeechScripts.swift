import Foundation

// 朗读稿（tts_server.py 的 class Scripts、_rules_in、_segments_in、assign_blocks、section_labels）。
// script_version＝r<PARSER_REV>-＋（全域朗读规则、这篇有效的朗读语言）的哈希；跳过实证时再加模式与要跳过的章节。
// 只接受作用中的版本：登记了作用中的版本，这篇这个家族的其他版本就删掉。

// 解析好的一份朗读稿（[{t, i?, s?, b?}]）。不可变；按（文档、家族、版本）缓存
final class SpeechSegments: @unchecked Sendable {
    let raw: [PJ]                    // 每段原样（存进 scripts.segments 的那个对象）
    let texts: [String]              // t
    let blocks: [Int?]               // b（原始区块序号）
    let weights: [Double]            // _weight(t)
    let hashes: [String]             // text_hash(t)
    let dicts: [[String: Any]]       // CoreDocs.coverageStart／position_segment 用的样子（t、b、s）
    var count: Int { texts.count }
    var isEmpty: Bool { texts.isEmpty }
    init(_ segs: [PJ]) throws {
        var texts: [String] = [], blocks: [Int?] = [], weights: [Double] = [], hashes: [String] = [], dicts: [[String: Any]] = []
        texts.reserveCapacity(segs.count)
        for s in segs {
            guard case .str(let t)? = s["t"] else { throw docsServerError("'t'") }       // Python：s["t"] 的 KeyError
            let b = s.get("b").pureInt
            texts.append(t); blocks.append(b); weights.append(DocsMD.weight(t)); hashes.append(CoreSpeech.textHash(t))
            var d: [String: Any] = ["t": t]
            if let b { d["b"] = b }
            if case .arr(let ss)? = s["s"] { d["s"] = ss.map { $0.string as Any? ?? NSNull() } }
            dicts.append(d)
        }
        raw = segs; self.texts = texts; self.blocks = blocks; self.weights = weights; self.hashes = hashes; self.dicts = dicts
    }
    // s.get("s")：这一段的各句
    func sentences(_ k: Int) -> [String]? {
        guard case .arr(let ss)? = raw[k]["s"] else { return nil }
        return ss.compactMap { $0.string }
    }
}

// Scripts.get／active 的一笔
struct SpeechScript {
    let docId: String, family: String, scriptVersion: String
    let contentHash: String?
    let registeredAt: Any            // 文字或 NSNull
    let params: PJ
    let segs: SpeechSegments
    var stale = false
}

extension CoreSpeech {
    static let langModes = ["all", "zh", "en"]
    static let readModes = ["all", "skip_empirical"]
    static let readModeLabels = ["all": "全文", "skip_empirical": "跳过实证"]
    static let ruleKeys = CoreDocs.ruleKeys
    static let ruleEnums: [String: [String]] = ["skipMode": ["cite", "all", "none"], "figMode": ["note", "read", "skip"]]
    static let ruleLabels: [String: (String, [String: String]?)] = [
        "skipMode": ("括号与引用", ["cite": "只略过引用", "all": "略过所有括号", "none": "全部朗读"]),
        "skipUrls": ("略过网址与 DOI", nil), "figMode": ("图片与表格", ["note": "只说提示句", "read": "说提示句并朗读表格内容", "skip": "完全略过"]),
        "skipMeta": ("略过文首信息", nil), "skipRefs": ("略过文末附属信息", nil), "langMode": ("朗读语言", ["all": "中英都读", "zh": "只读中文", "en": "只读英文"]),
    ]
    static let scriptKeys = ["doc_id", "family", "rev", "rules", "lang", "mode", "skip", "content_hash", "bilingual", "segments"]
    static let reHash40 = DocsPy.Regex("^[0-9a-f]{40}\\z")

    var parserRev: Int { docs.parserRev }

    // _need_enum（options 是元组：比的是相等，不认得的类型也只是「不在里面」）
    static func needEnum(_ key: String, _ v: PJ, _ options: [String]) throws -> String {
        if case .str(let s) = v, options.contains(where: { DocsPy.same($0, s) }) { return s }
        throw ApiError(400, "\(key) 只能是 \(options.joined(separator: " / "))")
    }
    static func needBool(_ key: String, _ v: PJ) throws -> Bool {
        guard case .bool(let b) = v else { throw ApiError(400, "\(key) 必须是 true 或 false") }
        return b
    }

    // Scripts.forget：这篇被删除，缓存的朗读稿丢掉
    func scriptsForget(_ docId: String) {
        let p = docId + "\u{0}"
        scriptCache = scriptCache.filter { !$0.key.hasPrefix(p) }
    }

    // ---------- 版本 ----------
    // Scripts.version：全文模式的版本和以前一样；跳过实证时加上模式与要跳过的章节（D49）
    func scriptVersion(_ rules: PJ, _ lang: PJ, mode: String = "all", skip: [PJ] = []) throws -> String {
        var picked: [(String, PJ)] = []
        for k in CoreSpeech.ruleKeys {
            guard let v = rules[k] else { throw docsServerError("'\(k)'") }          // KeyError
            picked.append((k, v))
        }
        var key: [(String, PJ)] = [("rules", .obj(picked)), ("lang", lang)]
        if mode != "all" {
            var names: [String] = []
            for e in skip { guard let s = e.string else { throw docsServerError("'<' not supported between instances") }; names.append(s) }
            key.append(("mode", .str(mode))); key.append(("skip", .arr(DocsPy.sorted(names).map { .str($0) })))
        }
        return "r\(parserRev)-" + CoreSpeech.h8(.obj(key))
    }
    // Scripts.effective_lang：有效的朗读语言＝docs.lang，非中英对照的文件一律 all
    static func effectiveLang(_ doc: Row, bilingual: Bool? = nil) -> PJ {
        (bilingual ?? ((doc.int("bilingual") ?? 0) != 0)) ? (doc.str("lang").map { .str($0) } ?? .null) : .str("all")
    }
    // Scripts.effective_mode：有效的阅读模式与要跳过的章节；选了跳过实证但还没标注章节，照全文
    func effectiveMode(_ doc: Row, _ mode: String? = nil) throws -> (mode: String, skip: [PJ]) {
        let m = (mode.flatMap { $0.isEmpty ? nil : $0 }) ?? CoreDocs.nonEmpty(doc, "read_mode") ?? "all"
        if m == "all" { return ("all", []) }
        guard let sec = try docs.sections(doc.str("id") ?? ""), case .arr(let emp)? = sec["empirical"] else { return ("all", []) }
        return (m, emp)
    }
    // Scripts.active_version：作用中的版本（由偏好的朗读规则与文档的朗读语言、阅读模式推导）
    func activeVersion(_ doc: Row, rules: PJ? = nil) throws -> String {
        let (mode, skip) = try effectiveMode(doc)
        return try scriptVersion(try rules ?? docs.rules(), CoreSpeech.effectiveLang(doc), mode: mode, skip: skip)
    }

    // ---------- 读取 ----------
    // Scripts.get
    func scriptGet(_ docId: String, _ family: String, _ version: String) throws -> SpeechScript? {
        guard let row = try db.one("SELECT doc_id, family, script_version, content_hash, registered_at, mtime, params FROM scripts WHERE doc_id=? AND family=? AND script_version=?",
                                   [docId, family, version]) else { return nil }
        let key = "\(docId)\u{0}\(family)\u{0}\(version)"
        var segs = scriptCache[key]
        if segs == nil {
            var list: [PJ] = []
            if case .arr(let a)? = CoreDocs.jloadPJ(try db.val("SELECT segments FROM scripts WHERE doc_id=? AND family=? AND script_version=?", [docId, family, version])) { list = a }
            segs = try SpeechSegments(list)
            if scriptCache.count > 128 { scriptCache.removeAll() }
            scriptCache[key] = segs
        }
        return SpeechScript(docId: docId, family: family, scriptVersion: version, contentHash: row.str("content_hash"), registeredAt: CoreDocs.orNull(row, "registered_at"),
                            params: CoreDocs.jloadPJ(row["params"]) ?? .obj([]), segs: segs!)
    }
    // Scripts.active：这篇、这个家族作用中的朗读稿；没有登记回 nil。stale＝文档内容已经和登记时不同
    func scriptActive(_ doc: Row, _ family: String) throws -> SpeechScript? {
        guard var rec = try scriptGet(doc.str("id") ?? "", family, try activeVersion(doc)) else { return nil }
        let dh = CoreDocs.nonEmpty(doc, "content_hash")
        rec.stale = dh != nil && !(rec.contentHash.map { DocsPy.same($0, dh!) } ?? false)
        return rec
    }
    // 这篇、这个家族作用中朗读稿的语音片段清单（没有登记回 nil）
    func segmentList(_ doc: Row, _ family: String) throws -> SpeechSegments? { try scriptActive(doc, family)?.segs }

    // Scripts.labels：这篇每个原始区块所在的节（section_labels；依内容哈希缓存）
    func scriptLabels(_ doc: Row) -> [String?] {
        let id = doc.str("id") ?? ""
        let key = "\(id)\u{0}\(doc.str("content_hash") ?? "\u{1}")"
        if let hit = labelCache[key] { return hit }
        var out: [String?] = []
        do {
            let md = try docs.text(id).text
            var cur: String?
            for (kind, text) in DocsMD.blocks(md) {
                if kind.hasPrefix("h"), Int(kind.dropFirst()) != nil { cur = DocsMD.sectionLabel(text) }
                out.append(cur)
            }
        } catch { out = [] }                // Python 只接 ApiError；读不到正文一律当成没有节
        if labelCache.count >= 512 { labelCache.removeAll() }
        labelCache[key] = out
        return out
    }

    // Scripts.all_texts：已登记的朗读稿里的全部文字 {家族: {文字: doc_id}}（家族：qwen3、plus，再来是表里出现的其他家族；文字照先后，先出现的算数）。
    // 几千段文字只取 t 这一栏，用系统的解析器（快）；文字的字节不变
    func scriptsAllTexts() throws -> [(family: String, items: [(text: String, docId: String?)])] {
        var order = CoreSpeech.families
        var items: [String: [(String, String?)]] = [:], seen: [String: Set<Data>] = [:]
        for r in try db.all("SELECT doc_id, family, segments FROM scripts") {
            let fam = r.str("family") ?? ""
            if !order.contains(fam) { order.append(fam) }
            guard let raw = r.str("segments"), let a = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [Any] else { continue }
            let did = r.str("doc_id")
            for s in a {
                guard let t = (s as? [String: Any])?["t"] as? String else { throw docsServerError("'t'") }
                if seen[fam, default: []].insert(Data(t.utf8)).inserted { items[fam, default: []].append((t, did)) }
            }
        }
        return order.map { (family: $0, items: (items[$0] ?? []).map { (text: $0.0, docId: $0.1) }) }
    }
    // Scripts.stats
    func scriptsStats() throws -> [String: Any] {
        let r = try db.one("SELECT COUNT(DISTINCT doc_id) AS docs, COUNT(*) AS scripts FROM scripts") ?? [:]
        return ["docs": r["docs"] ?? 0, "scripts": r["scripts"] ?? 0]
    }

    // ---------- 验证 ----------
    // _rules_in：必须刚好包含五个键
    static func rulesIn(_ rules: PJ) throws -> PJ {
        let need = "rules 必须刚好包含 \(ruleKeys.joined(separator: ", "))"
        guard case .obj = rules else { throw ApiError(400, need) }
        let keys = SpeechPy.keys(rules)
        guard keys.count == ruleKeys.count, ruleKeys.allSatisfy({ k in keys.contains { DocsPy.same($0, k) } }) else { throw ApiError(400, need) }
        var out: [(String, PJ)] = []
        for k in ruleKeys {
            let v = rules.get(k)
            if let opts = ruleEnums[k] { out.append((k, .str(try needEnum("rules.\(k)", v, opts)))) } else { out.append((k, .bool(try needBool("rules.\(k)", v)))) }
        }
        return .obj(out)
    }
    // isinstance(x, int) and not isinstance(x, bool) and x >= 0
    private static func nonNegInt(_ v: PJ) -> Bool {
        switch v { case .int(let i): return i >= 0; case .big(let s): return !s.hasPrefix("-"); default: return false }
    }
    private static func intLE(_ a: PJ, _ b: PJ) -> Bool {
        switch (a, b) {
        case (.int(let x), .int(let y)): return x <= y
        case (.int, .big): return true
        case (.big, .int): return false
        case (.big(let x), .big(let y)): return x.count != y.count ? x.count < y.count : x <= y
        default: return false
        }
    }
    // _segments_in：[{text 或 t, i?, s?, b?}] → [{t, i?, s?, b?}]
    static func segmentsIn(_ segs: PJ) throws -> [PJ] {
        guard case .arr(let list) = segs, list.count <= maxSegments else { throw ApiError(400, "segments 必须是最多 \(maxSegments) 段的清单") }
        var out: [PJ] = []
        out.reserveCapacity(list.count)
        for (k, s) in list.enumerated() {
            guard case .obj = s else { throw ApiError(400, "segments[\(k)] 必须是对象") }
            let tv = s["text"] ?? s.get("t")
            guard case .str(let t) = tv, !DocsPy.strip(t).isEmpty, DocsPy.len(t) <= 4000 else { throw ApiError(400, "segments[\(k)].text 必须是 1–4000 字的文字") }
            var o: [(String, PJ)] = [("t", .str(t))]
            let i = s.get("i")
            if !i.isNull {
                guard case .arr(let a) = i, a.count == 2, a.allSatisfy(nonNegInt), intLE(a[0], a[1]) else { throw ApiError(400, "segments[\(k)].i 必须是 [第一句, 最后一句]") }
                o.append(("i", i))
            }
            let ss = s.get("s")
            if !ss.isNull {
                guard case .arr(let a) = ss, a.count <= 64, a.allSatisfy({ $0.string != nil }) else { throw ApiError(400, "segments[\(k)].s 必须是句子文字的清单") }
                o.append(("s", ss))
            }
            let b = s.get("b")
            if !b.isNull {
                guard nonNegInt(b) else { throw ApiError(400, "segments[\(k)].b 必须是非负整数") }
                o.append(("b", b))
            }
            out.append(.obj(o))
        }
        return out
    }
    // md_skeleton：Markdown 原文的骨架（图片留 alt、链接留文字、去掉脚注记号与 HTML 注解）
    static func mdSkeleton(_ md: String) -> [Unicode.Scalar] {
        var t = DocsMD.reComment.sub(md, "")
        t = DocsMD.reImage.sub(t, "$1")
        t = DocsMD.reLink.sub(t, "$1")
        t = DocsMD.reFootRef.sub(t, "")
        return DocsMD.skeleton(t)
    }
    private static func contains(_ hay: [Unicode.Scalar], _ needle: [Unicode.Scalar]) -> Bool {
        let n = needle.count
        guard n > 0 else { return true }
        guard hay.count >= n else { return false }
        let first = needle[0]
        var i = 0
        let last = hay.count - n
        while i <= last {
            if hay[i] == first {
                var j = 1
                while j < n, hay[i + j] == needle[j] { j += 1 }
                if j == n { return true }
            }
            i += 1
        }
        return false
    }
    // assign_blocks：补上没有 b 的语音片段。用片段第一句的骨架，依序往后在原始区块里找（找不到沿用前一段的 b）；前端送来的 b 优先
    static func assignBlocks(_ md: String, _ segs: [PJ]) -> [PJ] {
        let sk = DocsMD.blocks(md).map { mdSkeleton($0.1) }
        var p = 0, last = PJ.int(0)
        var out: [PJ] = []
        out.reserveCapacity(segs.count)
        for seg in segs {
            guard case .obj(var o) = seg else { out.append(seg); continue }
            if let b = seg["b"], !b.isNull {
                last = b; p = b.pureInt ?? Int.max
                out.append(seg); continue
            }
            var first = seg.get("t").string ?? ""
            if case .arr(let ss)? = seg["s"], let s0 = ss.first { first = s0.string ?? "" }
            let probe = Array(DocsMD.skeleton(first).prefix(16))
            var found: Int?
            if probe.count >= 4, p < sk.count {
                for j in p..<min(sk.count, p > Int.max - 200 ? Int.max : p + 200) where contains(sk[j], probe) { found = j; break }
            }
            if let f = found { last = .int(f) }
            p = last.pureInt ?? Int.max
            SpeechPy.put(&o, "b", last)
            out.append(.obj(o))
        }
        return out
    }

    // ---------- 登记 ----------
    struct Prepared {
        let doc: Row, docId: String, family: String, version: String, contentHash: String
        let params: PJ, segments: [PJ], bilingual: Bool?
    }
    typealias Expect = (_ doc: Row, _ bilingual: Bool?) throws -> (rules: PJ, lang: PJ, mode: String, skip: [PJ])

    // Scripts.prepare：验证一份朗读稿并范式。rev 不是这个内核的 PARSER_REV → 409；expect：朗读稿必须是这个设置下的版本
    func scriptPrepare(_ it: PJ, expect: Expect? = nil) throws -> Prepared {
        guard case .obj = it else { throw ApiError(400, "每份朗读稿必须是对象") }
        let revV = it.get("rev")
        guard let rev = revV.pureInt, rev == parserRev else { throw ApiError(409, "界面已更新，请刷新页面", ["reload": true, "rev": parserRev]) }
        let bad = DocsPy.sorted(SpeechPy.keys(it).filter { k in !CoreSpeech.scriptKeys.contains { DocsPy.same($0, k) } })
        if !bad.isEmpty { throw ApiError(400, "不认得的字段：\(bad.joined(separator: ", "))（朗读稿只能有 \(CoreSpeech.scriptKeys.joined(separator: ", "))）") }
        let idV = it.get("doc_id")
        guard let idText = idV.string, let found = try docs.get(idText) else { throw ApiError(404, "找不到这篇文档", ["doc_id": idV.any]) }
        let doc = try docs.refresh(found)
        let id = doc.str("id") ?? idText
        let fam = try CoreSpeech.needEnum("family", it.get("family"), CoreSpeech.families)
        let rules = try CoreSpeech.rulesIn(it.get("rules"))
        let lang = try CoreSpeech.needEnum("lang", it.get("lang"), CoreSpeech.langModes)
        let mode = try CoreSpeech.needEnum("mode", it["mode"] ?? .str("all"), CoreSpeech.readModes)
        let skipV = it["skip"] ?? .arr([])
        guard case .arr(let skip) = skipV, skip.allSatisfy({ $0.string != nil }), !(mode == "all" && !skip.isEmpty) else {
            throw ApiError(400, "skip 必须是标题文字的清单（只有 mode＝skip_empirical 时可以有）")
        }
        guard let h = it.get("content_hash").string, CoreSpeech.reHash40.match(h) != nil else {
            throw ApiError(400, "content_hash 必须是解析时那份文字的 sha1（GET /docs/{id}/text 的 X-Content-Hash）")
        }
        let title = doc.str("title") ?? "None"
        let dh = doc.str("content_hash")
        if !(dh.map { DocsPy.same($0, h) } ?? false) {
            throw ApiError(409, "「\(title)」的内容已经变了，请重新读取后再解析登记", ["stale": true, "doc_id": id, "content_hash": dh as Any? ?? NSNull()])
        }
        var bil: Bool?
        if let b = it["bilingual"], !b.isNull { bil = try CoreSpeech.needBool("bilingual", b) }
        var segs = try CoreSpeech.segmentsIn(it.get("segments"))
        if segs.contains(where: { $0.get("b").isNull }) {
            do { segs = CoreSpeech.assignBlocks(try docs.text(id).text, segs) } catch is ApiError {}
        }
        let ver = try scriptVersion(rules, .str(lang), mode: mode, skip: skip)
        if let expect {
            let e = try expect(doc, bil)
            if ver != (try scriptVersion(e.rules, e.lang, mode: e.mode, skip: e.skip)) {
                throw ApiError(409, "「\(title)」的朗读内容和目前的朗读规则、朗读语言或阅读模式不一致（可能在别处改过），请刷新页面",
                               ["doc_id": id, "family": fam, "lang": e.lang.any, "rules": e.rules.any, "mode": e.mode, "reload": true])
            }
        }
        var params: [(String, PJ)] = [("rules", rules), ("lang", .str(lang)), ("rev", .int(rev))]
        if mode != "all" { params.append(("mode", .str(mode))); params.append(("skip", .arr(skip))) }
        return Prepared(doc: doc, docId: id, family: fam, version: ver, contentHash: h, params: .obj(params), segments: segs, bilingual: bil)
    }
    // Scripts._write：写入一份（作用中的）朗读稿，删掉这篇这个家族的其他版本
    private func scriptWrite(_ p: Prepared) throws {
        scriptCache["\(p.docId)\u{0}\(p.family)\u{0}\(p.version)"] = nil
        try db.run("INSERT INTO scripts(doc_id, family, script_version, content_hash, segments, registered_at, mtime, params) VALUES(?,?,?,?,?,?,?,?) "
                   + "ON CONFLICT(doc_id, family, script_version) DO UPDATE SET content_hash=excluded.content_hash, segments=excluded.segments, "
                   + "registered_at=excluded.registered_at, mtime=excluded.mtime, params=excluded.params",
                   [p.docId, p.family, p.version, p.contentHash, PJ.arr(p.segments).dumps(compact: true), CoreTime.nowISO(), CoreDocs.orNull(p.doc, "mtime"), p.params.dumps(compact: true)])
        try db.run("DELETE FROM scripts WHERE doc_id=? AND family=? AND script_version<>?", [p.docId, p.family, p.version])
        if let b = p.bilingual { try db.run("UPDATE docs SET bilingual=? WHERE id=?", [b ? 1 : 0, p.docId]) }
    }
    // Scripts._after_write：清缓存、把新文字补进缓存索引、通知索引变了
    private func scriptsAfterWrite(_ prepared: [Prepared]) -> [[String: Any]] {
        var texts: [(family: String, items: [(text: String, docId: String?)])] = CoreSpeech.families.map { (family: $0, items: []) }
        for p in prepared {
            scriptCache["\(p.docId)\u{0}\(p.family)\u{0}\(p.version)"] = nil
            guard let fi = texts.firstIndex(where: { $0.family == p.family }) else { continue }
            for s in p.segments { if let t = s.get("t").string { texts[fi].items.append((t, p.docId)) } }
        }
        learnTexts(texts)
        var ids: [String] = []
        for p in prepared where !ids.contains(where: { DocsPy.same($0, p.docId) }) { ids.append(p.docId) }
        indexChanged("scripts", ["docs": DocsPy.sorted(ids)])
        return prepared.map { ["doc_id": $0.docId, "family": $0.family, "script_version": $0.version, "segments": $0.segments.count] }
    }
    private func checkUnique(_ prepared: [Prepared]) throws {
        var seen: Set<String> = []
        for p in prepared where !seen.insert(p.docId + "\u{0}" + p.family).inserted { throw ApiError(400, "同一篇、同一家族的朗读稿只能送一份") }
    }
    // Scripts.register：POST /scripts。朗读稿必须是现在的设置下的版本（作用中的版本）；全部验证通过才写入
    func scriptsRegister(_ items: PJ) throws -> [String: Any] {
        guard case .arr(let list) = items, !list.isEmpty else { throw ApiError(400, "scripts 必须是非空的清单") }
        let rules = try docs.rules()
        let expect: Expect = { doc, bil in
            let (mode, skip) = try self.effectiveMode(doc)
            return (rules, CoreSpeech.effectiveLang(doc, bilingual: bil), mode, skip)
        }
        let prepared = try list.map { try scriptPrepare($0, expect: expect) }
        try checkUnique(prepared)
        try db.tx { for p in prepared { try scriptWrite(p) } }
        return ["registered": scriptsAfterWrite(prepared)]
    }

    // Prefs._validate("rules")：只给要改的键，其余沿用现在的
    private static func validateRules(_ v: PJ, current: PJ) throws -> PJ {
        guard case .obj = v, SpeechPy.keys(v).allSatisfy({ k in ruleKeys.contains { DocsPy.same($0, k) } }) else { throw ApiError(400, "rules 只能包含 \(ruleKeys.joined(separator: ", "))") }
        var out: [(String, PJ)] = []
        if case .obj(let o) = current { for (k, x) in o { SpeechPy.put(&out, k, x) } }
        for k in SpeechPy.keys(v) {
            let x = v.get(k)
            if let opts = ruleEnums[k] { SpeechPy.put(&out, k, .str(try needEnum("rules.\(k)", x, opts))) } else { SpeechPy.put(&out, k, .bool(try needBool("rules.\(k)", x))) }
        }
        return .obj(out)
    }
    // Prefs.set_many({"rules": rules})：再验证一次、核对新文档默认的声音和来源、写进 prefs
    private func prefsSetRules(_ rules: PJ) throws {
        try db.tx {
            let cur = try SettingsPrefs(app: app).all()
            let out = try CoreSpeech.validateRules(rules, current: try docs.rules())
            let nv = PJ.from(cur["new_voice"]), ns = PJ.from(cur["new_source"])
            if nv.unhashable { throw docsServerError("unhashable type: '\(nv.typeName)'") }
            if let fam = voiceFamily(nv.string), !familySources(fam).contains(where: { ns.equals($0) }) {
                guard let s = ns.string, let name = docs.sourceLabel(s) else { throw docsServerError(ns.pyRepr) }
                throw ApiError(400, "新文档默认的声音和来源不兼容：\(nv.pyStr) · \(name)")
            }
            try db.run("INSERT INTO prefs(key, value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", ["rules", out.dumps(compact: true)])
        }
    }

    // Scripts.apply：POST /scripts/apply。全域朗读规则或某篇的朗读语言、阅读模式，连同新的朗读稿在一个交易里切换；任何一项验证失败就整批不生效。
    // `synced`：同步落库时用（两端同步）。只有写库的那个交易不算用户的改动；读文件、切段、登记音频索引都在交易之外，
    // 同步线程才不会持着数据库的锁去等音频索引的锁（合成线程是先拿音频索引的锁、再写库）
    func scriptsApply(_ body: PJ, synced: Bool = false) throws -> [String: Any] {
        func orElse(_ k: String, _ d: PJ) -> PJ { let v = body.get(k); return v.truthy ? v : d }
        let prefsIn = orElse("prefs", .obj([])), docsIn = orElse("docs", .obj([])), items = orElse("scripts", .arr([]))
        guard case .obj = prefsIn, SpeechPy.keys(prefsIn).allSatisfy({ $0 == "rules" }) else { throw ApiError(400, "prefs 只能包含 rules（其他偏好用 PATCH /prefs）") }
        guard case .obj = docsIn, case .arr(let list) = items else { throw ApiError(400, "docs 必须是 {doc_id: {lang, read_mode, version}}，scripts 必须是清单") }
        if !prefsIn.truthy && !docsIn.truthy && list.isEmpty { throw ApiError(400, "没有要应用的内容") }
        let curRules = try docs.rules()
        let rules = prefsIn.has("rules") ? try CoreSpeech.validateRules(prefsIn.get("rules"), current: curRules) : curRules
        // changes：每篇要改的字段（lang、read_mode，照这个顺序）；seen：验证时看到的文档版本，交易里再核对一次
        var changes: [(id: String, new: [(String, String)])] = [], seen: [(id: String, version: Int)] = []
        for did in SpeechPy.keys(docsIn) {
            let ch = docsIn.get(did)
            let doc = try docs.require(did)
            guard case .obj = ch, SpeechPy.keys(ch).allSatisfy({ ["lang", "read_mode", "version"].contains($0) }) else { throw ApiError(400, "docs 的每一项只能包含 lang、read_mode、version") }
            let title = doc.str("title") ?? "None"
            let version = doc.int("version") ?? 0
            if let v = ch["version"], !SpeechPy.eq(v, .int(version)) { throw ApiError(409, "「\(title)」已在别处更新，请重新读取后再应用", ["doc": try docs.view(doc)]) }
            seen.append((did, version))
            var new: [(String, String)] = []
            if let l = ch["lang"] { new.append(("lang", try CoreSpeech.needEnum("lang", l, CoreSpeech.langModes))) }
            if let m = ch["read_mode"] {
                let mode = try CoreSpeech.needEnum("read_mode", m, CoreSpeech.readModes)
                new.append(("read_mode", mode))
                if mode != "all", try docs.sections(did) == nil { throw ApiError(400, "「\(title)」的章节还没标出哪些是实证部分（POST /docs/\(did)/sections）") }
            }
            changes.append((did, new.filter { k, v in
                let old = CoreDocs.nonEmpty(doc, k) ?? (k == "read_mode" ? "all" : nil)
                return !(old.map { DocsPy.same($0, v) } ?? false)
            }))
        }
        let finalChanges = changes
        let expect: Expect = { doc, bil in
            let ch = finalChanges.first { DocsPy.same($0.id, doc.str("id") ?? "") }?.new ?? []
            let bilingual = bil ?? ((doc.int("bilingual") ?? 0) != 0)
            let lang: PJ = bilingual ? (ch.first { $0.0 == "lang" }.map { .str($0.1) } ?? (doc.str("lang").map { .str($0) } ?? .null)) : .str("all")
            let (mode, skip) = try self.effectiveMode(doc, ch.first { $0.0 == "read_mode" }?.1)
            return (rules, lang, mode, skip)
        }
        let prepared = try list.map { try scriptPrepare($0, expect: expect) }
        try checkUnique(prepared)
        for p in prepared where !seen.contains(where: { DocsPy.same($0.id, p.docId) }) { seen.append((p.docId, p.doc.int("version") ?? 0)) }
        let rulesChanged = !SpeechPy.eq(rules, curRules)
        func inTx(_ body: () throws -> Void) throws { if synced { try SyncTables.applying(db, body) } else { try db.tx(body) } }
        try inTx {
            // 验证在交易外：期间若有别的请求改了其中一篇（PATCH 会加版本号），整批不生效
            for (did, ver) in seen {
                let row = try db.one("SELECT version, title FROM docs WHERE id=?", [did])
                if row == nil || row!.int("version") != ver {
                    let name = row.map { $0.str("title") ?? "None" } ?? did
                    var view: Any = NSNull()
                    if row != nil, let d = try docs.get(did) { view = try docs.view(d) }
                    throw ApiError(409, "「\(name)」在应用途中被更新，请重新读取后再应用", ["doc": view])
                }
            }
            if rulesChanged { try prefsSetRules(rules) }
            for (did, new) in changes where !new.isEmpty {
                let sets = new.map { "\($0.0)=?" }.joined(separator: ", ")
                let ver = seen.first { DocsPy.same($0.id, did) }?.version ?? 0
                let n = try db.run("UPDATE docs SET \(sets), version=version+1, updated_at=? WHERE id=? AND version=?", new.map { $0.1 as Any? } + [CoreTime.nowISO(), did, ver])
                if n != 1 { throw ApiError(409, "文档在应用途中被更新，请重新读取后再应用", ["doc_id": did]) }
            }
            for p in prepared { try scriptWrite(p) }
        }
        let registered = prepared.isEmpty ? [] : scriptsAfterWrite(prepared)
        let changedDocs = changes.filter { !$0.new.isEmpty }
        let noteV = body.get("note")
        let note = DocsPy.prefix(noteV.truthy ? noteV.pyStr : "", 80)          // 前端附的一句原因，写进最近记录
        if rulesChanged || !changedDocs.isEmpty {
            // 最近记录写具体改了什么：「朗读规则：括号与引用改为「全部朗读」」「「06 · Robinson 2026」改为只读英文」
            var what: [String] = []
            if rulesChanged {
                var diffs: [String] = []
                for rk in CoreSpeech.ruleKeys where !SpeechPy.eq(rules.get(rk), curRules.get(rk)) {
                    guard let (label, names) = CoreSpeech.ruleLabels[rk] else { continue }
                    let v = rules.get(rk)
                    let shown = names != nil ? (v.string.flatMap { names![$0] } ?? v.pyStr) : (v.truthy ? "开" : "关")
                    diffs.append("\(label)改为「\(shown)」")
                }
                what.append("朗读规则：" + diffs.joined(separator: "、"))
            }
            for (did, new) in changedDocs {
                let t = CoreDocs.shortTitle(try docs.get(did)?.str("title"))
                if let l = new.first(where: { $0.0 == "lang" })?.1 { what.append("「\(t)」改为\(CoreSpeech.ruleLabels["langMode"]!.1![l] ?? l)") }
                if let m = new.first(where: { $0.0 == "read_mode" })?.1 { what.append("「\(t)」改为\(CoreSpeech.readModeLabels[m] ?? m)") }
            }
            try docs.event("scripts", what.joined(separator: "；") + (note.isEmpty ? "" : "（\(note)）"))
        }
        if prepared.isEmpty { indexChanged("scripts", ["docs": [String]()]) }
        return ["prefs": try SettingsPrefs(app: app).all(),
                "docs": try changes.map { try docs.view(try docs.require($0.id)) },
                "registered": registered,
                "missing": try scriptsMissing().map { ["doc_id": $0["id"] ?? NSNull(), "family": $0["family"] ?? NSNull()] as [String: Any] }]
    }

    // Scripts.missing：作用中的版本还没登记（none）或内容已变（stale）的文档（这篇声音的家族）。
    // 文件不见了或在 iCloud 尚未下载的不列。顺序：预先合成的各篇（依清单顺序）→ 其他（最近更新的在前）
    func scriptsMissing() throws -> [[String: Any]] {
        let rules = try docs.rules()
        var reg: [String: String?] = [:]
        for r in try db.all("SELECT doc_id, family, script_version, content_hash FROM scripts") {
            reg["\(r.str("doc_id") ?? "")\u{0}\(r.str("family") ?? "")\u{0}\(r.str("script_version") ?? "")"] = .some(r.str("content_hash"))
        }
        var out: [[String: Any]] = []
        for row in try db.all("SELECT * FROM docs WHERE archived_at IS NULL ORDER BY queued DESC, CASE WHEN queued=1 THEN queue_pos END, updated_at DESC") {
            guard let fam = voiceFamily(row.str("voice")) else { continue }
            let st = docs.fileStatus(row)
            if st["exists"] as? Bool != true || st["icloud"] as? Bool == true { continue }
            let d = try docs.refresh(row)
            let id = d.str("id") ?? ""
            let h = reg["\(id)\u{0}\(fam)\u{0}\(try activeVersion(d, rules: rules))"] ?? nil
            var reason: String?
            if let h { if let dh = CoreDocs.nonEmpty(d, "content_hash"), !DocsPy.same(h, dh) { reason = "stale" } } else { reason = "none" }
            if let reason { out.append(["id": id, "title": CoreDocs.orNull(d, "title"), "voice": CoreDocs.orNull(d, "voice"), "family": fam, "reason": reason]) }
        }
        return out
    }
}
