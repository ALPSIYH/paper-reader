import Foundation

// 引用关系（L5、L6）：从各篇的 citations.json 建一张图，算「谁引了这篇」和相关文献。只读书库。
// 一条参考文献认成库里的哪一篇：先按 DOI，其次按题名加年份（题名只留字母数字、不分大小写，至少 12 个字符）。
// 图跟着书库的索引走：索引重建了它才重建；存一份在阅读器自己的缓存里（paperlib/citegraph.json）。
struct PLCiteGraph {
    var stamp = 0.0                              // 建它时书库索引的 built_at
    var out: [String: [String]] = [:]            // 这篇 → 它引的库里的文献（按参考文献表的次序，不重复）
    var refs: [String: [String]] = [:]           // 这篇 → 它全部参考文献的键（DOI 或题名加年份）
    var inn: [String: [String]] = [:]            // 这篇 → 库里引它的文献
    var byRef: [String: [String]] = [:]          // 参考文献的键 → 引它的库里文献

    static func titleKey(_ title: String, _ year: Int) -> String? {
        let s = String(String.UnicodeScalarView(PLPy.lower(title).unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }))
        return s.count >= 12 ? "t:\(s)|\(year)" : nil
    }
    mutating func finish() {
        inn = [:]; byRef = [:]
        for (p, cited) in out { for c in cited { inn[c, default: []].append(p) } }
        for (p, keys) in refs { for k in keys { byRef[k, default: []].append(p) } }
        for k in inn.keys { inn[k]?.sort { PLPy.less($0, $1) } }
        for k in byRef.keys { byRef[k]?.sort { PLPy.less($0, $1) } }
    }
}

extension PaperLib {
    private static let citeLock = NSLock()
    nonisolated(unsafe) private static var citeGraphs: [String: PLCiteGraph] = [:]
    private var citeFile: String? { cacheDir.map { $0 + "/citegraph.json" } }

    func citeGraph() -> PLCiteGraph {
        let idx = index()
        Self.citeLock.lock(); defer { Self.citeLock.unlock() }
        if let g = Self.citeGraphs[root], g.stamp == idx.builtAt { return g }
        if let f = citeFile, let d = FileManager.default.contents(atPath: f), let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
           (o["stamp"] as? NSNumber)?.doubleValue == idx.builtAt, let out = o["out"] as? [String: [String]], let refs = o["refs"] as? [String: [String]] {
            var g = PLCiteGraph(stamp: idx.builtAt, out: out, refs: refs)
            g.finish()
            Self.citeGraphs[root] = g
            return g
        }
        var byDoi: [String: String] = [:], byTitle: [String: String] = [:]
        for p in idx.papers {
            let doi = PLPy.lower(PLPy.strip(p.doi))
            if !doi.isEmpty, byDoi[doi] == nil { byDoi[doi] = p.id }
            if let k = PLCiteGraph.titleKey(p.title, p.year), byTitle[k] == nil { byTitle[k] = p.id }
        }
        var g = PLCiteGraph(stamp: idx.builtAt)
        for p in idx.papers where p.hasCitations {
            guard let data = PLFile.jsonStrict(papersDir + "/" + p.id + "/citations.json"), data.isDict, let raw = data["citations"].array else { continue }
            var cited: [String] = [], keys: [String] = [], seenC = Set<String>(), seenK = Set<String>()
            for item in raw where item.isDict {
                let doi = PaperLibDigest.normDoi(item["doi"]), title = PaperLibDigest.firstStr(item, "title"), year = PaperLibDigest.yearValue(item["year"])
                let tk = PLCiteGraph.titleKey(title, year)
                guard let key = doi.isEmpty ? tk : doi else { continue }
                if seenK.insert(key).inserted { keys.append(key) }
                let hit = (doi.isEmpty ? nil : byDoi[doi]) ?? tk.flatMap { byTitle[$0] }
                if let hit, hit != p.id, seenC.insert(hit).inserted { cited.append(hit) }
            }
            if !cited.isEmpty { g.out[p.id] = cited }
            if !keys.isEmpty { g.refs[p.id] = keys }
        }
        g.finish()
        Self.citeGraphs[root] = g
        if let f = citeFile, let dir = cacheDir, let d = try? JSONSerialization.data(withJSONObject: ["stamp": g.stamp, "out": g.out, "refs": g.refs]) {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? d.write(to: URL(fileURLWithPath: f), options: .atomic)
        }
        return g
    }

    private func items(_ ids: [String], extra: (String) -> [String: Any] = { _ in [:] }) -> [[String: Any]] {
        let byId = index().byId
        return ids.compactMap { id in byId[id].map { var it = Self.item($0, snippet: nil); for (k, v) in extra(id) { it[k] = v }; return it } }
    }
    // 库里引了这篇的文献（年份新的在前），和这篇引的库里文献
    func citedBy(_ id: String) -> [String: Any] {
        let g = citeGraph(), byId = index().byId
        let inn = (g.inn[id] ?? []).sorted { a, b in
            let x = byId[a]?.year ?? 0, y = byId[b]?.year ?? 0
            return x != y ? x > y : PLPy.less(a, b)
        }
        return ["paper_id": id, "cited_by": items(inn), "cites": items(g.out[id] ?? []), "indexed": g.refs.count]
    }
    // 相关文献：和这一组文献共用参考文献多的（shared_refs），以及常被同一篇文献一起引用的（co_cited）。这一组自己不算
    func related(_ ids: [String], limit: Int) -> [[String: Any]] {
        let g = citeGraph(), mine = Set(ids)
        var shared: [String: Int] = [:], co: [String: Int] = [:]
        for id in mine {
            for k in g.refs[id] ?? [] { for q in g.byRef[k] ?? [] where !mine.contains(q) { shared[q, default: 0] += 1 } }
            for c in g.inn[id] ?? [] { for x in g.out[c] ?? [] where !mine.contains(x) { co[x, default: 0] += 1 } }
        }
        let byId = index().byId
        let ranked = Set(shared.keys).union(co.keys).filter { byId[$0] != nil }.sorted { a, b in
            let x = (shared[a] ?? 0) + (co[a] ?? 0), y = (shared[b] ?? 0) + (co[b] ?? 0)
            return x != y ? x > y : PLPy.less(a, b)
        }
        return items(Array(ranked.prefix(max(1, min(limit, 100))))) { ["shared_refs": shared[$0] ?? 0, "co_cited": co[$0] ?? 0] }
    }

    // 对照表（L8）：一组文献各自的样本量、证据类型、效应量、适用范围，取自已有的论断（claims.json），不调用模型
    func compare(_ ids: [String]) -> [[String: Any]] {
        let byId = index().byId
        return ids.map { id in
            var row: [String: Any] = ["id": id, "title": byId[id]?.title ?? id, "title_zh": byId[id]?.titleZh ?? "", "authors": byId[id]?.authors ?? "", "year": byId[id]?.year ?? 0]
            var samples: [Int] = [], kinds: [String] = [], scopes: [String] = [], effects: [[String: Any]] = [], n = 0
            if let data = PLFile.jsonStrict(papersDir + "/" + id + "/claims.json"), data.isDict, let raw = data["claims"].array {
                for r in raw {
                    guard let c = (try? PaperLibDigest.normalizeClaim(r)) ?? nil else { continue }
                    n += 1
                    if let s = c["sample_n"] as? Int, s > 0, !samples.contains(s) { samples.append(s) }
                    if let k = c["evidence_type"] as? String, !k.isEmpty, !kinds.contains(k) { kinds.append(k) }
                    if let s = c["scope"] as? String, !s.isEmpty, !scopes.contains(s) { scopes.append(s) }
                    if let e = c["effect_size"] as? String, !e.isEmpty, effects.count < 12 { effects.append(["effect_size": e, "claim": c["claim"] ?? "", "page": c["page"] ?? NSNull()]) }
                }
            }
            row["has_claims"] = n > 0; row["claims"] = n
            row["sample_n"] = samples.sorted(by: >); row["evidence_types"] = kinds; row["scopes"] = scopes; row["effects"] = effects
            return row
        }
    }
    // custom：自定列（L8），每列 {name, cells: {库 id: {value, page, verified}}}
    static func compareCSV(_ rows: [[String: Any]], custom: [[String: Any]] = []) -> String {
        func cell(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\"", with: "\"\"").replacingOccurrences(of: "\r\n", with: " ").replacingOccurrences(of: "\n", with: " ") + "\"" }
        var lines = [(["id", "title", "authors", "year", "sample_n", "evidence_types", "effect_sizes", "scopes"] + custom.map { cell($0["name"] as? String ?? "") }).joined(separator: ",")]
        for r in rows {
            let effects = (r["effects"] as? [[String: Any]] ?? []).map { e in
                (e["effect_size"] as? String ?? "") + ((e["page"] as? Int).map { "（第 \($0) 页）" } ?? "")
            }
            lines.append((([r["id"] as? String ?? "", r["title"] as? String ?? "", r["authors"] as? String ?? "", (r["year"] as? Int).flatMap { $0 > 0 ? String($0) : nil } ?? "",
                          (r["sample_n"] as? [Int] ?? []).map(String.init).joined(separator: "; "), (r["evidence_types"] as? [String] ?? []).joined(separator: "; "),
                          effects.joined(separator: "; "), (r["scopes"] as? [String] ?? []).joined(separator: "; ")] as [String])
                          + custom.map { c -> String in
                              guard let x = (c["cells"] as? [String: Any])?[r["id"] as? String ?? ""] as? [String: Any], let v = x["value"] as? String else { return "" }
                              return v + ((x["page"] as? Int).map { "（第 \($0) 页" + ((x["verified"] as? Bool) == true ? "" : "，原文未核实") + "）" } ?? "")
                          }).map(cell).joined(separator: ","))
        }
        return "\u{FEFF}" + lines.joined(separator: "\r\n") + "\r\n"
    }
}
