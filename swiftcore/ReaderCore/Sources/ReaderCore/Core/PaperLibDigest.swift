import Foundation

// 照 v2dev/paperlib_helpers/digest.py（Python 那边是另起一个进程跑的脚本；这里直接算）。
// 每篇的摘要（章节与综合）、论断、引文、笔记条数：都可能没有，缺的回 null。
enum PaperLibDigest {
    static let claimsLimit = 60, citationsLimit = 80, maxBody = 20000

    static func firstStr(_ m: PLJSON, _ keys: String...) -> String { firstStr(m, keys) }
    static func firstStr(_ m: PLJSON, _ keys: [String]) -> String {
        guard m.isDict else { return "" }
        for k in keys {
            let v = m[k]
            if case .str(let s) = v, !PLPy.isBlank(s) { return PLPy.strip(s) }
            if let n = v.numberText { return n }
        }
        return ""
    }
    // body 之类的栏位（文字／文字的数组／对象）→ 一段文字
    static func textOf(_ v: PLJSON) -> String {
        switch v {
        case .str(let s): return s
        case .arr(let a): return a.map { textOf($0) }.filter { !PLPy.isBlank($0) }.joined(separator: "\n")
        case .obj:
            for k in ["text", "body", "content", "value"] where v.has(k) { return textOf(v[k]) }
            return ""
        default: return ""
        }
    }
    static let pageDigits = PLRe("\\s*(\\d{1,5})\\s*")
    static let countDigits = PLRe("\\s*(\\d{1,12})\\s*")
    struct NotFinite: Error {}
    // 小数页码取整；无穷大、NaN 在 Python 是异常（整个 claims 变成 null）
    static func pageValue(_ v: PLJSON) throws -> Any {
        switch v {
        case .int(let i): return NSNumber(value: i)
        case .big(let s): return NSDecimalNumber(string: s)
        case .float(let d):
            guard d.isFinite else { throw NotFinite() }
            return NSNumber(value: Int64(max(-9.2e18, min(9.2e18, d.rounded(.towardZero)))))
        case .str(let s):
            if let m = pageDigits.fullmatch(s) { return PaperLibText.toInt(m.group(1)) }
            let t = PLPy.strip(s)
            return t.isEmpty ? NSNull() : t
        default: return NSNull()
        }
    }
    static func yearValue(_ v: PLJSON) -> Int { PLPy.yearInt(v.truthy ? v.pyStr : "") }
    private static let doiHead = PLRe("^(?:https?://(?:dx\\.)?doi\\.org/|doi:\\s*)", i: true)
    static func normDoiKeepCase(_ v: PLJSON) -> String { PLPy.strip(doiHead.sub(PLPy.strip(v.truthy ? v.pyStr : ""), "", count: 1)) }
    static func normDoi(_ v: PLJSON) -> String { PLPy.lower(normDoiKeepCase(v)) }

    static func normalizeChapter(_ c: PLJSON) -> [String: Any]? {
        guard c.isDict else { return nil }
        let en = firstStr(c, "en", "title_en", "heading", "title"), zh = firstStr(c, "zh", "title_zh")
        var body = textOf(c.has("body") ? c["body"] : c["body_note"])
        if let subs = c["subsections"].array {
            var blocks: [String] = []
            for sub in subs {
                let subEn = sub.isDict ? firstStr(sub, "en", "title_en", "heading", "title") : ""
                let subZh = sub.isDict ? firstStr(sub, "zh", "title_zh") : ""
                let subBody = sub.isDict ? textOf(sub["body"]) : textOf(sub)
                let heading = subEn.isEmpty ? subZh : subEn
                let block = (heading.isEmpty ? "" : "### " + heading + "\n") + subBody
                if !PLPy.isBlank(block) { blocks.append(block) }
            }
            if !blocks.isEmpty { body = (PLPy.isBlank(body) ? "" : body + "\n\n") + blocks.joined(separator: "\n\n") }
        }
        for key in ["quotes", "inline_quotes"] {
            if let quotes = c[key].array, !quotes.isEmpty {
                let rendered = quotes.map { textOf($0) }.filter { !PLPy.isBlank($0) }
                if !rendered.isEmpty { body = (PLPy.isBlank(body) ? "" : body + "\n\n") + rendered.joined(separator: "\n") }
            }
        }
        body = PLPy.prefix(PLPy.strip(body), maxBody)
        if en.isEmpty && zh.isEmpty && body.isEmpty { return nil }
        return ["en": en, "zh": zh, "body": body]
    }
    static func normalizeSummary(_ summary: PLJSON?, meta: PLJSON) -> [String: Any]? {
        guard let summary, summary.isDict else { return nil }
        var chapters: [[String: Any]] = []
        var rawChapters = summary["chapters"]
        if let o = rawChapters.object { rawChapters = .arr(o.values) }
        if let list = rawChapters.array {
            for raw in list {
                if let ch = normalizeChapter(raw) { chapters.append(ch) }
                if chapters.count >= 400 { break }
            }
        }
        var synthesis: [[String: Any]] = []
        if let list = summary["synthesis"].array {
            for block in list {
                guard block.isDict else {
                    if case .str(let s) = block, !PLPy.isBlank(s) { synthesis.append(["label": "", "items": [PLPy.strip(s)]]) }
                    continue
                }
                let label = firstStr(block, "label", "key", "title")
                var items: [String] = []
                var rawItems = block["items"]
                if let o = rawItems.object { rawItems = .arr(o.values) }
                if let its = rawItems.array {
                    for item in its {
                        if case .str(let s) = item { if !PLPy.isBlank(s) { items.append(PLPy.strip(s)) } }
                        else if item.isDict {
                            var rendered = firstStr(item, "text", "item", "body", "content", "value")
                            if rendered.isEmpty { rendered = PLPy.strip(textOf(item)) }
                            if !rendered.isEmpty { items.append(rendered) }
                        } else if let n = item.numberText { items.append(n) }
                    }
                }
                if label.isEmpty && items.isEmpty { continue }
                synthesis.append(["label": label, "items": items])
            }
        }
        var title = firstStr(summary, "title", "title_en")
        if title.isEmpty, meta.isDict { title = firstStr(meta, "title", "title_en") }
        return ["title": title, "chapters": chapters, "synthesis": synthesis]
    }
    static func normalizeClaim(_ raw: PLJSON) throws -> [String: Any]? {
        guard raw.isDict else { return nil }
        let claim = firstStr(raw, "claim", "text", "statement", "claim_text")
        let evidence = firstStr(raw, "evidence_type", "evidence", "type", "design")
        let quote = firstStr(raw, "verbatim_quote", "quote", "verbatim", "evidence_quote", "quotation")
        if claim.isEmpty && quote.isEmpty { return nil }
        // 证据细节（R3）：效应量、样本量、适用范围。没有的回 null；样本量只认正整数（书库里 0＝没有）
        let effect = firstStr(raw, "effect_size", "effect"), scope = firstStr(raw, "scope", "population")
        var sample: Any = NSNull()
        switch raw["sample_n"] {
        case .int(let n) where n > 0: sample = NSNumber(value: n)
        case .float(let d) where d.isFinite && d >= 1 && d < 9e15: sample = NSNumber(value: Int64(d))
        case .str(let t): if let m = countDigits.fullmatch(t.replacingOccurrences(of: ",", with: "")), PaperLibText.toInt(m.group(1)) > 0 { sample = PaperLibText.toInt(m.group(1)) }
        default: break
        }
        return ["claim": claim, "evidence_type": evidence, "page": try pageValue(raw["page"]), "quote": quote,
                "effect_size": effect.isEmpty ? NSNull() as Any : effect, "sample_n": sample, "scope": scope.isEmpty ? NSNull() as Any : scope]
    }
    // int(n_citations)：TypeError／ValueError 用引文的条数；无穷大是 OverflowError，整个 citations 变成 null
    enum CountResult { case value(Any), fallback, overflow }
    static func intOf(_ v: PLJSON) -> CountResult {
        switch v {
        case .int(let i): return .value(NSNumber(value: i))
        case .big(let s): return .value(NSDecimalNumber(string: s))
        case .bool(let b): return .value(b ? 1 : 0)
        case .float(let d):
            if d.isNaN { return .fallback }
            if d.isInfinite { return .overflow }
            return .value(NSNumber(value: Int64(max(-9.2e18, min(9.2e18, d.rounded(.towardZero))))))
        case .str(let s): return PLPy.int(s).map { .value($0) } ?? .fallback
        default: return .fallback
        }
    }
    static func normalizeCitations(_ data: PLJSON?, lib: PaperLib) -> [String: Any]? {
        guard let data, data.isDict, let raw = data["citations"].array else { return nil }
        var outgoing: [(title: String, doi: String, year: Int)] = []
        for item in raw where item.isDict {
            let title = firstStr(item, "title"), doi = normDoi(item["doi"]), year = yearValue(item["year"])
            if title.isEmpty && doi.isEmpty { continue }
            outgoing.append((title, doi, year))
            if outgoing.count >= citationsLimit { break }
        }
        let mapping = resolveDois(Set(outgoing.map { $0.doi }.filter { !$0.isEmpty }).sorted { PLPy.less($0, $1) }, lib: lib)
        let count: Any
        switch intOf(data["n_citations"]) {
        case .value(let v): count = v
        case .fallback: count = raw.count
        case .overflow: return nil
        }
        return ["outgoing": outgoing.map { ["title": $0.title, "doi": $0.doi, "year": $0.year, "paper_id": mapping[$0.doi] ?? ""] as [String: Any] }, "count": count]
    }
    // DOI → 库里的 paper_id；没有 library.db、读不了就都留空
    static func resolveDois(_ wanted: [String], lib: PaperLib) -> [String: String] {
        if wanted.isEmpty { return [:] }
        let override = PLPy.strip(ProcessInfo.processInfo.environment["SI_DB_PATH"] ?? "")
        let path = override.isEmpty ? lib.dbPath : (override as NSString).expandingTildeInPath
        guard PLFile.isFile(path), let conn = PLSQLite(path: path) else { return [:] }
        var mapping: [String: String] = [:]
        var start = 0
        while start < wanted.count {
            let chunk = Array(wanted[start..<min(wanted.count, start + 50)])
            guard let rows = try? conn.all("SELECT doi, paper_id FROM papers WHERE doi IN (\(chunk.map { _ in "?" }.joined(separator: ",")))", chunk) else { return [:] }
            for r in rows {
                let doi = r["doi"] ?? .null, pid = r["paper_id"] ?? .null
                if doi.truthy, pid.truthy { mapping[PLPy.lower(doi.pyStr)] = pid.pyStr }
            }
            start += 50
        }
        return mapping
    }
    private static let noteHeading = PLRe("^#{2,3}\\s*\\[?(?:Imported\\s+)?\\d{4}-\\d{2}-\\d{2}")
    private static let noteBullet = PLRe("^[-*]\\s*\\[?\\d{4}-\\d{2}-\\d{2}")
    // 带日期的笔记条数；代码围栏里的不算
    static func countNoteEntries(_ text: String) -> Int {
        var count = 0, inFence = false
        for line in PLPy.splitLines(PLPy.strip(text, right: false) { $0.value == 0xFEFF }) {
            if PLPy.hasPrefix(PLPy.lstrip(line), "```") { inFence.toggle(); continue }
            if inFence { continue }
            if noteHeading.match(line) != nil || noteBullet.match(line) != nil { count += 1 }
        }
        return count
    }

    static func digest(_ id: String, lib: PaperLib) throws -> [String: Any] {
        let d = try lib.paperDir(id)
        var meta = PLFile.jsonStrict(d + "/meta.json") ?? .null
        if !meta.isDict { meta = .obj(PLJSONObj()) }
        let notesText = PLFile.textReplace(d + "/notes.md") ?? ""
        let files: [String: Any] = ["summary": PLFile.isFile(try lib.summaryPath(id)), "claims": PLFile.isFile(d + "/claims.json"), "citations": PLFile.isFile(d + "/citations.json"),
                                    "full_text": PLFile.isFile(d + "/papers_full.json"), "notes": !PLPy.isBlank(notesText)]
        let summary = normalizeSummary(PLFile.jsonStrict(try lib.summaryPath(id)), meta: meta)
        var claims: [[String: Any]]?
        if let data = PLFile.jsonStrict(d + "/claims.json"), data.isDict, let raw = data["claims"].array {
            var out: [[String: Any]]? = []
            for r in raw {
                do { if let c = try normalizeClaim(r) { out?.append(c) } } catch { out = nil; break }
                if (out?.count ?? 0) >= claimsLimit { break }
            }
            claims = out
        }
        let citations = normalizeCitations(PLFile.jsonStrict(d + "/citations.json"), lib: lib)
        let entries = notesText.isEmpty ? 0 : countNoteEntries(notesText)
        return ["ok": true, "paper_id": id, "files": files, "summary": summary ?? NSNull() as Any, "claims": claims ?? NSNull() as Any,
                "citations": citations ?? NSNull() as Any, "notes": ["entries": entries]]
    }
}
