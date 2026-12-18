import Foundation

// 重做阅读稿后，高亮、笔记、问答的位置跟着走（R1）。
// 位置记的是段落编号（anchor.b）。重做之后译文会变、段落会增减，编号不再可靠；不变的是英文原文。
// 所以：旧稿里那一段对应的英文段 → 在新稿里找同一段英文 → 新的编号。找不到的不动编号，记上 moved: "lost"；
// 找到了段、但高亮的那几个字在新译文里已经没有了的，记上 moved: "changed"（高亮的字留着，界面上标出来让用户处理）。
enum NotesRemap {
    struct Result { var moved = 0, same = 0, changed = 0, lost = 0 }

    static func key(_ s: String) -> String {
        String(String.UnicodeScalarView(DocsMD.cleanInline(s).lowercased().unicodeScalars.filter { $0.properties.isAlphabetic || $0.properties.numericType != nil }))
    }
    private static func words(_ s: String) -> Set<String> {
        Set(DocsMD.cleanInline(s).lowercased().split { !($0.isLetter || $0.isNumber) }.map(String.init).filter { $0.count > 2 })
    }
    private static func squeeze(_ s: String) -> String { String(String.UnicodeScalarView(s.unicodeScalars.filter { !DocsPy.isSpace($0) })) }
    // 中文段：汉字占了相当的比例（英文段里夹一两个汉字、全角引号不算）
    static func isChinese(_ s: String) -> Bool {
        var han = 0, letters = 0
        for u in s.unicodeScalars where u.properties.isAlphabetic { letters += 1; if u.value >= 0x3400 && u.value <= 0x9FFF { han += 1 } }
        return han > 0 && han * 5 >= letters
    }
    static func isMarker(_ s: String) -> Bool { ["**中文**", "中文", "**译文**"].contains(squeeze(s)) }
    private static func isEnglish(_ b: (String, String)) -> Bool { !isChinese(b.1) && key(b.1).count >= 12 }

    // 这一段对应的英文段：自己是英文就是自己；是中文就找紧邻的英文段（先看前一段，再看后一段）
    static func partner(_ blocks: [(String, String)], _ b: Int) -> Int? {
        guard blocks.indices.contains(b) else { return nil }
        if isEnglish(blocks[b]) { return b }
        if !isChinese(blocks[b].1) { return nil }          // 很短的非中文段（标题、编号）：不借旁边的英文段，照自己的字找
        // 对照稿在英文段与中文段之间夹着一行「**中文**」：跳过它
        func step(_ dir: Int) -> Int? {
            var j = b + dir
            while blocks.indices.contains(j), isMarker(blocks[j].1) { j += dir }
            return blocks.indices.contains(j) && isEnglish(blocks[j]) ? j : nil
        }
        if let j = step(-1) { return j }
        if let j = step(1) { return j }
        return nil
    }

    // 旧编号 → 新编号（nil：找不到）
    static func mapper(old: [(String, String)], new: [(String, String)]) -> (Int) -> Int? {
        var exact: [String: [Int]] = [:]
        for (i, b) in new.enumerated() where isEnglish(b) { exact[key(b.1), default: []].append(i) }
        let newWords: [(Int, Set<String>)] = new.enumerated().compactMap { isEnglish($0.element) ? ($0.offset, words($0.element.1)) : nil }
        var cache: [Int: Int?] = [:]
        func english(_ e: Int) -> Int? {
            if let c = cache[e] { return c }
            var hit: Int?
            if let c = exact[key(old[e].1)], !c.isEmpty {
                hit = c.min { abs($0 - e) < abs($1 - e) }          // 同一段英文出现好几次：取离原位置最近的
            } else {
                // 英文也被重新整理过（断行、连字、脚注号不同）：词的重合度最高、而且够高的那一段
                let w = words(old[e].1)
                var best = (0.0, -1)
                if w.count >= 4 {
                    for (i, nw) in newWords {
                        let inter = w.intersection(nw).count
                        if inter == 0 { continue }
                        var j = Double(inter) / Double(w.union(nw).count)
                        // 一段被拆成两段、或两段并成一段：短的那一边几乎全在长的那一边里
                        let small = min(w.count, nw.count)
                        if small >= 8, Double(inter) / Double(small) >= 0.85 { j = max(j, 0.6 + 0.4 * Double(small) / Double(max(w.count, nw.count))) }
                        if j > best.0 { best = (j, i) }
                    }
                }
                if best.0 >= 0.6 { hit = best.1 }
            }
            cache[e] = hit
            return hit
        }
        return { b in
            guard old.indices.contains(b) else { return nil }
            if let e = partner(old, b) {
                guard let ne = english(e) else { return nil }
                if e == b { return ne }
                // 中文段：新稿里那段英文旁边、同一侧的中文段；那一侧不是中文就看另一侧
                let side = b > e ? 1 : -1
                for d in [1, 2, 3] { for j in [ne + side * d, ne - side * d] where new.indices.contains(j) && isChinese(new[j].1) && !isMarker(new[j].1) && partner(new, j) == ne { return j } }
                return ne
            }
            // 没有英文可对（标题、只有一种文字的稿）：一字不差的同一段。图片只看文件名（存图的文件夹每次重做都换名字）
            func own(_ t: String) -> String {
                if t.hasPrefix("!["), let a = t.range(of: "]("), let z = t.range(of: ")", options: .backwards), a.upperBound < z.lowerBound { return "图:" + (String(t[a.upperBound..<z.lowerBound]) as NSString).lastPathComponent }
                return squeeze(t)
            }
            let k = own(old[b].1)
            if k.isEmpty { return nil }
            let c = new.indices.filter { own(new[$0].1) == k }
            return c.min { abs($0 - b) < abs($1 - b) }
        }
    }

    // 把一篇文档的高亮、笔记、问答改到新稿的位置，朗读位置、听过的范围、上次读到的地方也照同一张对照换（条文 3.5）。
    // 在换稿的那个交易里调用；调用之前先把内存里还没写下的位置写下（CoreDocs.throttleFlush），否则随后写下的仍是旧稿的序号
    @discardableResult
    static func apply(_ db: CoreDB, docId: String, oldText: String, newText: String) throws -> Result {
        let old = DocsMD.blocks(oldText), new = DocsMD.blocks(newText)
        let map = mapper(old: old, new: new)
        var r = Result()
        func rewrite(_ table: String, highlights: Bool) throws {
            for row in try db.all("SELECT id, anchor, text, model FROM \(table == "notes" ? "notes" : "(SELECT id, anchor, content AS text, NULL AS model FROM ask_turns WHERE doc_id=?1)") \(table == "notes" ? "WHERE doc_id=?1" : "")", [docId]) {
                guard let id = row["id"] as? String, let raw = row["anchor"] as? String,
                      var a = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any], let b = (a["b"] as? NSNumber)?.intValue else { continue }
                var state: String?
                if let nb = map(b) {
                    if nb == b { r.same += 1 } else { r.moved += 1 }
                    a["b"] = nb
                    if highlights, row["model"] as? String == "highlight", let text = row["text"] as? String {
                        let oldBlock = old.indices.contains(b) ? squeeze(old[b].1) : "", newBlock = squeeze(new[nb].1), t = squeeze(text)
                        if t == oldBlock, t != newBlock {
                            // 整段高亮：换成新稿这一段的文字
                            try db.run("UPDATE notes SET text=? WHERE id=?", [new[nb].1, id])
                            a["t"] = DocsPy.prefix(new[nb].1, 40)
                        } else if !newBlock.contains(t) && !squeeze(DocsMD.cleanInline(new[nb].1)).contains(t) {
                            state = "changed"; r.changed += 1
                        }
                    }
                } else { state = "lost"; r.lost += 1 }
                if let state { a["moved"] = state } else { a.removeValue(forKey: "moved") }
                guard let d = try? JSONSerialization.data(withJSONObject: a, options: [.sortedKeys]) else { continue }
                try db.run("UPDATE \(table) SET anchor=? WHERE id=?", [String(decoding: d, as: UTF8.self), id])
            }
        }
        try rewrite("notes", highlights: true)
        try rewrite("ask_turns", highlights: false)
        try places(db, docId, old.count, map)
        return r
    }
    // 对不上的朗读位置与上次读到的地方不动；听过的范围里对不上的几块丢掉
    private static func places(_ db: CoreDB, _ docId: String, _ count: Int, _ map: (Int) -> Int?) throws {
        if let b = try db.val("SELECT b FROM positions WHERE doc_id=?", [docId]) as? Int64, let nb = map(Int(b)), nb != Int(b) {
            try db.run("UPDATE positions SET b=? WHERE doc_id=?", [nb, docId])
        }
        if let row = try db.one("SELECT last_pos FROM docs WHERE id=? AND last_view='text'", [docId]), let p = row["last_pos"] as? Int64, let np = map(Int(p)), np != Int(p) {
            try db.run("UPDATE docs SET last_pos=? WHERE id=?", [np, docId])
        }
        guard case .arr(let a)? = CoreDocs.jloadPJ(try db.val("SELECT ranges FROM heard WHERE doc_id=?", [docId])) else { return }
        let old = CoreDocs.mergeRanges(a.compactMap { p in p.array.flatMap { $0.count == 2 ? $0.compactMap { $0.pureInt } : nil } }.filter { $0.count == 2 })
        // 序号超出旧稿的本来就对不上，不逐个展开
        let blocks = old.flatMap { r in r[0] < count ? Array(r[0]...min(r[1], count - 1)) : [] }
        let new = CoreDocs.mergeRanges(blocks.compactMap { map($0).map { [$0, $0] } })
        if new != old { try db.run("UPDATE heard SET ranges=? WHERE doc_id=?", [PJ.arr(new.map { .arr($0.map { .int($0) }) }).dumps(compact: true), docId]) }
    }
}

extension NotesRemap.Result {
    // 换稿之后发给界面的一句话；没有要说的回 nil
    var notice: String? {
        guard moved + changed + lost > 0 else { return nil }
        return "阅读稿重做后，高亮与笔记已对到新的位置：\(moved + same) 处跟上" + (changed > 0 ? "，\(changed) 处高亮的字在新译文里没有了" : "") + (lost > 0 ? "，\(lost) 处找不到原来的段落" : "")
    }
}
