import Foundation

// 问 AI 发送的内容由内核自己拼（G9）：v2dev/ui/ask.js 的 buildAskText、progressOf、askPayload，
// 以及 v2dev/ui/core.js 的 sectionLabel、sectionTitle、sectionPath、resolveAnchor、weight。
//   POST docs/{id}/ask/payload {question, b?, i?, selection?} → 可以直接交给 POST ask 的内容
// 阅读进度取这篇已经记下的听过范围（heard 表）。
enum AskBuild {
    struct MHeading { let b: Int, level: Int, text: String, label: String, title: String, i: Int, refs: Bool, skip: String?, skipKind: String? }
    struct MSentence { let i: Int, b: Int?, full: String, text: String, w: Double }
    struct Model { let mdb: [(b: Int, kind: String, text: String, img: Bool)], headings: [MHeading], sentences: [MSentence], readable: [[Int]] }

    static let rxSecNum = RP.RX("^(?:§\(RP.W)*)?((?:[0-9]+|[A-Z])(?:\\.[0-9]+)*)\\.?(?=\(RP.W)|\\z)")
    static let rxImg = RP.RX("^!\\[([^\\]]*)\\]\\(([^)\(RP.wsIn)]+)[^)]*\\)\(RP.W)*\\z")
    static let rxHeadingKind = RP.RX("^h[1-6]\\z")
    static func cut(_ s: String, _ n: Int) -> String {
        let u = Array(s.utf16)
        return u.count > n ? String(utf16CodeUnits: Array(u[0..<n]), count: n) : s
    }
    static func secParts(_ text: String) -> (first: String, num: String?, rest: String) {
        let t = RP.trim(RP.collapse(text))
        var first = RP.trim(t.components(separatedBy: "｜")[0])
        if first.isEmpty { first = t }
        guard let m = rxSecNum.first(first) else { return (first, nil, "") }
        let ns = first as NSString
        let num = ns.substring(with: m.range(at: 1))
        guard num.unicodeScalars.contains(where: { $0.value >= 0x30 && $0.value <= 0x39 }) else { return (first, nil, "") }
        return (first, num, RP.trim(ns.substring(from: m.range.length)))
    }
    static func sectionLabel(_ text: String) -> String {
        let p = secParts(text)
        return p.num.map { "§" + $0 } ?? cut(p.first, 40)
    }
    static func sectionTitle(_ text: String) -> String {
        let p = secParts(text)
        return p.num.map { RP.trim("§\($0) \(p.rest)") } ?? p.first
    }
    static func weight(_ t: String) -> Double {
        var cjk = 0, lat = 0, dig = 0
        for u in t.unicodeScalars {
            let v = u.value
            if (v >= 0x3040 && v <= 0x30FF) || (v >= 0x3400 && v <= 0x9FFF) || (v >= 0xF900 && v <= 0xFAFF) { cjk += 1 }
            else if (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A) { lat += 1 }
            else if v >= 0x30 && v <= 0x39 { dig += 1 }
        }
        return Double(cjk) + Double(lat) / 2.4 + Double(dig) * 0.8
    }

    // core.js buildModel 里问 AI 用得到的部分
    static func model(_ md: String, _ res: RP.Result) -> Model {
        let mdb = RP.mdBlocks(md)
        var readable = [[Int]](repeating: [], count: mdb.count)
        var sentences: [MSentence] = []
        for s in res.sentences {
            if let b = s.b, b >= 0, b < mdb.count { readable[b].append(s.i) }
            sentences.append(MSentence(i: s.i, b: s.b, full: s.full, text: s.text, w: weight(s.text)))
        }
        var byB: [Int: RP.Heading] = [:]
        for h in res.headings { if let b = h.b { byB[b] = h } }
        var headings: [MHeading] = []
        for (b, B) in mdb.enumerated() {
            guard let h = byB[b], rxHeadingKind.test(B.kind) || (B.kind == "p" && h.pseudo) else { continue }
            let level = h.pseudo ? 4 : Int(B.kind.dropFirst()) ?? h.level
            // 第一句：自己这一块有可读的句子就用它，没有就往后找（core.js 的 nextReadable）；跳过实证的一节是 -1
            var first = readable[b].first ?? -1
            if first < 0, b + 1 < readable.count { for j in (b + 1)..<readable.count { if let f = readable[j].first { first = f; break } } }
            headings.append(MHeading(b: b, level: level, text: h.text, label: sectionLabel(h.text), title: sectionTitle(h.text), i: h.skipKind == "empirical" ? -1 : first,
                                     refs: h.refs || h.skipKind == "refs" || h.skipKind == "back", skip: h.skip, skipKind: h.skipKind))
        }
        return Model(mdb: mdb, headings: headings, sentences: sentences, readable: readable)
    }

    static func captions(_ mdb: [(b: Int, kind: String, text: String, img: Bool)], _ b: Int, _ alt: String) -> [String] {
        guard let a = RP.parseAlt(alt) else { return [] }
        var near: [(j: Int, d: Int)] = []
        for dir in [-1, 1] {
            for d in 1...2 {
                let j = b + dir * d
                guard j >= 0, j < mdb.count, !rxHeadingKind.test(mdb[j].kind) else { break }
                near.append((j, d))
            }
        }
        near.sort { $0.d != $1.d ? $0.d < $1.d : $0.j < $1.j }
        return near.map { mdb[$0.j] }.filter { $0.kind == "p" && !$0.img }.compactMap { RP.parseCaption($0.text) }
            .filter { $0.kind == a.kind && $0.num == a.num }.map { $0.raw }
    }
    static func askText(_ m: Model) -> (text: String, meta: [String: Any]) {
        var out: [String] = []
        var images = 0, blocks = 0
        for (b, B) in m.mdb.enumerated() {
            if rxHeadingKind.test(B.kind) {
                let lab = sectionLabel(B.text)
                out.append("[\(lab.hasPrefix("§") ? lab : "§")] \(B.text)")
                continue
            }
            blocks += 1
            if B.img {
                images += 1
                var alt = ""
                if let mm = rxImg.first(B.text) { alt = RP.trim((B.text as NSString).substring(with: mm.range(at: 1))) }
                let caps = captions(m.mdb, b, alt)
                out.append("[¶\(b)]［图片：\(caps.isEmpty ? (alt.isEmpty ? "没有说明" : alt) : caps.joined(separator: " ／ "))；内容为图片，看不到］")
                continue
            }
            out.append(B.kind == "table" || B.kind == "code" ? "[¶\(b)]\n\(B.text)" : "[¶\(b)] \(B.text)")
        }
        let text = out.joined(separator: "\n")
        return (text, ["chars": text.unicodeScalars.count, "est_tokens": AskText.estTokens(text), "images": images, "blocks": blocks, "last_block": m.mdb.count - 1])
    }

    static func progress(_ m: Model, _ ranges: [[Int]]) -> [[String: Any]] {
        var heard = Set<Int>()
        for r in ranges where r.count == 2 && r[0] <= r[1] { for b in r[0]...r[1] { heard.insert(b) } }
        let hs = m.headings
        let cand = hs.filter { $0.level == 1 }.count == 1 ? hs.filter { $0.level > 1 } : hs
        func part(_ from: Int, _ to: Int?, _ sec: String) -> [String: Any]? {
            var W = 0.0, H = 0.0, lastB: Int? = -1
            var flags: [Bool] = []
            for s in m.sentences {
                let sb = s.b ?? 0
                if sb < from { continue }
                if let to, sb >= to { continue }
                let on = s.b.map { heard.contains($0) } ?? false
                W += s.w; if on { H += s.w }
                if s.b != lastB { flags.append(on); lastB = s.b }
            }
            if W == 0 { return nil }
            let pct = H / W * 100
            var o: [String: Any] = ["sec": sec, "heard_pct": (pct * 10 + 0.5).rounded(.down) / 10]
            if pct > 0 && pct < 100, let first = flags.firstIndex(of: true), let last = flags.lastIndex(of: true) {
                if flags[first...last].contains(false) { o["note"] = "跳过中段" }
                else if first > 0 { o["note"] = last < flags.count - 1 ? "只听了中段" : "跳过开头" }
            }
            return o
        }
        if cand.isEmpty { return part(0, nil, "全文").map { [$0] } ?? [] }
        let top = cand.map { $0.level }.min() ?? 1
        let secs = cand.filter { $0.level == top }
        return secs.enumerated().compactMap { k, hd in part(hd.b, k + 1 < secs.count ? secs[k + 1].b : nil, hd.label) }
    }

    // voice.js sectionStarts：每个标题的层级、文字、这一节开头约 300 字（标注章节用）
    static func sectionStarts(_ m: Model) -> [PJ] {
        let hs = m.headings.filter { !$0.refs }
        return hs.enumerated().map { k, x in
            let end = k + 1 < hs.count ? hs[k + 1].i : m.sentences.count
            var t = "", i = x.i
            while i >= 0, i < end, RP.len(t) < 300, i < m.sentences.count { t += (t.isEmpty ? "" : " ") + m.sentences[i].text; i += 1 }
            return .obj([("text", .str(x.text)), ("level", .int(x.level)), ("start", .str(cut(t, 300)))])
        }
    }

    // core.js resolveAnchor 只按区块找的那一支
    static func sentenceAt(_ m: Model, block b: Int) -> Int {
        if b >= 0, b < m.readable.count, let f = m.readable[b].first { return f }
        if b + 1 < m.readable.count, b + 1 >= 0 { for j in (b + 1)..<m.readable.count { if let f = m.readable[j].first { return f } } }
        var j = min(b, m.readable.count - 1)
        while j >= 0 { if let l = m.readable[j].last { return l }; j -= 1 }
        return 0
    }
    static func sectionPath(_ m: Model, _ i: Int) -> [MHeading] {
        guard i >= 0, i < m.sentences.count else { return [] }
        let sb = m.sentences[i].b ?? 0
        var k = -1
        for (j, h) in m.headings.enumerated() { if h.b <= sb { k = j } else { break } }
        if k < 0 { return [] }
        var chain: [MHeading] = [], lv = 99
        var j = k
        while j >= 0 { let hd = m.headings[j]; if hd.level < lv { chain.insert(hd, at: 0); lv = hd.level }; j -= 1 }
        let h1 = m.headings.filter { $0.level == 1 }.count
        return h1 == 1 && chain.count > 1 && chain[0].level == 1 ? Array(chain.dropFirst()) : chain
    }

    // ask.js askPayload。i、b：这里指的那一句或那一块；selection：选取的文字
    static func payload(docId: String, _ m: Model, question: String, i ti: Int?, b tb: Int?, selection: String?, ranges: [[Int]]) throws -> [String: Any] {
        let N = m.sentences.count
        guard N > 0 else { throw ApiError(409, "这篇没有可读的内容，不能提问") }
        let tbb = selection != nil ? (tb ?? 0) : tb
        var i = 0
        if let ti, ti >= 0, ti < N { i = ti } else if let tbb { i = sentenceAt(m, block: tbb) }
        i = max(0, min(i, N - 1))
        let sent = m.sentences[i]
        let b = tbb ?? sent.b
        let para = b.flatMap { $0 >= 0 && $0 < m.mdb.count ? m.mdb[$0].text : nil } ?? ""
        let (text, meta) = askText(m)
        let pct = (Double(i + 1) / Double(N) * 100 + 0.5).rounded(.down)
        return [
            "doc_id": docId, "question": question, "full_text": text, "full_text_meta": meta,
            "position": ["section_path": sectionPath(m, i).map { $0.title }.joined(separator: " › "), "block": b as Any? ?? NSNull(), "sentence_n": i + 1, "sentence_total": N,
                         "pct": Int(pct), "sentence": sent.full, "paragraph": cut(para, AskText.paragraphLimit)] as [String: Any],
            "selection": selection.map { ["text": $0, "block": b as Any? ?? NSNull()] as [String: Any] } as Any? ?? NSNull(),
            "progress": progress(m, ranges),
        ]
    }
}

extension CoreSpeech {
    func askPayload(_ id: String, _ body: PJ) throws -> [String: Any] {
        guard let q = body.get("question").string, !DocsPy.strip(q).isEmpty else { throw ApiError(400, "要有 question") }
        let b = try build(id)
        let (text, _) = try docs.text(id)
        var ranges: [[Int]] = []
        if case .arr(let a)? = CoreDocs.jloadPJ(try db.val("SELECT ranges FROM heard WHERE doc_id=?", [id])) {
            for r in a { if case .arr(let p) = r, p.count == 2, let x = p[0].pureInt, let y = p[1].pureInt { ranges.append([x, y]) } }
        }
        let sel = body.get("selection").string.flatMap { $0.isEmpty ? nil : $0 }
        return try AskBuild.payload(docId: id, AskBuild.model(text, b.res), question: q, i: body.get("i").pureInt, b: body.get("b").pureInt, selection: sel, ranges: ranges)
    }
}
