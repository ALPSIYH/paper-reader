import Foundation

// 转换报告里现在还对不上的「数字」（照 tts_server.py 的 number_check_details 与 pdf_numbers.py 的 missing）。
// 用现在的规则对着现在的 .md 重新比：译文改对了、或旧规则的误报，就不再列；在 .md 里找不到那一段的照旧列出。结果按 .md 的修改时间缓存。
final class ImportsNumbers: @unchecked Sendable {
    private static let head = PLRe("^第 (\\d+) [页頁]「(.+?)…?」：")
    private static let flagOld = PLRe("^第 \\d+ [页頁]「(.+?)…?」：[译譯]文[里裡]的[数數]字和原文不同")
    private static let flagNew = PLRe("在译文里找不到")
    private let lock = NSLock()
    private var cache: [String: (mtime: Double, count: Int, out: [PJ])] = [:]

    func details(_ job: ImportsCore.Job) -> [PJ] {
        let report = (job["report"].array ?? []).compactMap { $0.string }
        var blind: [[(String, PJ)]] = []
        for t in report {
            guard let m = Self.head.search(t), Self.flagOld.search(t) != nil || Self.flagNew.search(t) != nil else { continue }
            let page: PJ = PLPy.int(m.group(1) ?? "").map { .int($0) } ?? .null
            blind.append([("line", .str(t)), ("page", page), ("lead", .str(m.group(2) ?? "")), ("missing", .arr([])), ("en", .null), ("zh", .null)])
        }
        if blind.isEmpty { return [] }
        guard let md = job["md_path"].string, let st = PLFile.stat(md) else { return blind.map { .obj($0) } }
        let mt = PLFile.mtime(st)
        lock.lock(); let hit = cache[job.id]; lock.unlock()
        if let hit, hit.mtime == mt, hit.count == report.count { return hit.out }
        guard let text = PLFile.textReplace(md) else { return blind.map { .obj($0) } }
        let blocks = DocsMD.blocks(text).map { ($0.0, PLPy.squeeze($0.1)) }
        var out: [PJ] = []
        for d in blind {
            let lead = d[2].1.string ?? ""
            let h = PLPy.prefix(PLPy.noSpace(lead), 24)
            let at = h.isEmpty ? nil : blocks.firstIndex { PLPy.hasPrefix(PLPy.noSpace($0.1), h) }
            guard let i = at, i + 1 < blocks.count, blocks[i + 1].1.unicodeScalars.contains(where: { $0.value >= 0x3400 && $0.value <= 0x9FFF }) else { out.append(.obj(d)); continue }
            let miss = ImportsNumberText.missing(blocks[i].1, blocks[i + 1].1)
            if miss.isEmpty { continue }
            var e = d
            e[3].1 = .arr(miss.prefix(12).map { .str($0) }); e[4].1 = .str(blocks[i].1); e[5].1 = .str(blocks[i + 1].1)
            out.append(.obj(e))
        }
        lock.lock(); cache[job.id] = (mt, report.count, out); lock.unlock()
        return out
    }
}

// pdf_numbers.py 里比数字的那几个函数
enum ImportsNumberText {
    // _NUM：前面不能紧接数字；\w 照 Python（字母、数字、底线）
    private static let num = try! NSRegularExpression(pattern: "(?<![\\p{Nd}.,])[-–−]?\\p{Nd}+(?:[.,]\\p{Nd}+)*%?|(?<![\\p{L}\\p{N}_.])\\.\\p{Nd}+")
    private static let thousands = try! NSRegularExpression(pattern: "^\\p{Nd}{1,3}(?:,\\p{Nd}{3})+(?:\\.\\p{Nd}+)?$")
    private static let scaleWord = try! NSRegularExpression(pattern: "[\(PLRe.ws)]*(thousand|million|billion|trillion)\\b", options: [.caseInsensitive])
    private static let scaleEn: [String: Double] = ["thousand": 1e3, "million": 1e6, "billion": 1e9, "trillion": 1e12]
    private static let scaleZh: [Unicode.Scalar: Double] = ["萬": 1e4, "万": 1e4, "億": 1e8, "亿": 1e8, "兆": 1e12]
    private static let cnDigit: [Unicode.Scalar: Int] = ["零": 0, "〇": 0, "○": 0, "一": 1, "二": 2, "兩": 2, "两": 2, "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9]
    private static let cnUnit: [Unicode.Scalar: Int] = ["十": 10, "百": 100, "千": 1000]
    private static let cnRun = Set("零〇○一二兩两三四五六七八九十百千萬万億亿".unicodeScalars)
    private static let cnAfter = Set("年月日歲岁個个名位人項项題题點点章節节次波組组種种類类倍分篇本份場场屆届天週周時时秒元成％%項国國州條条款層层級级輪轮期份頁页欄栏行列題道項者對对".unicodeScalars)
    private static let cnBefore = ["第", "研究", "實驗", "实验", "表", "圖", "图", "假設", "假设", "波", "組", "组", "條件", "条件"].map { Array($0.unicodeScalars) }

    private static func isThousands(_ s: String) -> Bool { thousands.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil }
    // 数字的比较写法：去掉正负号、百分号、千分位逗号；.31 写成 0.31
    static func norm(_ raw: String) -> String {
        var x = raw.replacingOccurrences(of: "–", with: "-").replacingOccurrences(of: "−", with: "-")
        x = PLPy.strip(x, right: false) { $0 == "-" }
        x = PLPy.strip(x, left: false) { $0 == "%" }
        if isThousands(x) { x = x.replacingOccurrences(of: ",", with: "") }
        if x.hasPrefix(".") { x = "0" + x }
        return x
    }
    // 文字里的数字：(原样, 结束位置（按码位）)。逗号连着的若不是千分位，拆成几个数字
    static func tokens(_ s: String) -> [(String, Int)] {
        let ns = s as NSString
        // UTF-16 的位置 → 码位的位置
        var at = [Int](repeating: 0, count: ns.length + 1), k = 0, n = 0
        for u in s.unicodeScalars { at[k] = n; if u.value > 0xFFFF { at[k + 1] = n }; k += u.value > 0xFFFF ? 2 : 1; n += 1 }
        at[ns.length] = n
        var out: [(String, Int)] = []
        for m in num.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            let raw = ns.substring(with: m.range)
            var body = PLPy.strip(raw, right: false) { $0 == "-" || $0 == "–" || $0 == "−" }
            body = PLPy.strip(body, left: false) { $0 == "%" }
            if body.contains(","), !isThousands(body) {
                var pos = at[m.range.location]
                for part in raw.components(separatedBy: ",") {
                    pos += PLPy.len(part)
                    if !part.isEmpty { out.append((part, pos)) }
                    pos += 1
                }
            } else { out.append((raw, at[m.range.location + m.range.length])) }
        }
        return out
    }
    // 中文数字 → 数值（七十 70、二十四 24、三千五百 3500、一百万 1000000、九二 92、二〇〇八 2008）；不是数字回 nil
    static func cnValue(_ run: [Unicode.Scalar]) -> Double? {
        if run.isEmpty { return nil }
        if !run.contains(where: { cnUnit[$0] != nil || scaleZh[$0] != nil }) {
            guard run.allSatisfy({ cnDigit[$0] != nil }) else { return nil }
            return Double(run.map { String(cnDigit[$0]!) }.joined())
        }
        var total = 0.0, section = 0.0, cur: Int?
        for c in run {
            if let d = cnDigit[c] { cur = d }
            else if let unit = cnUnit[c] { section += Double((cur ?? 1) * unit); cur = nil }
            else if let scale = scaleZh[c] { section += Double(cur ?? 0); total += (section != 0 ? section : 1) * scale; section = 0; cur = nil }
            else { return nil }
        }
        return (total + section + Double(cur ?? 0)).rounded(.towardZero)
    }
    // _fmt：整数写成整数，其余照 repr
    static func fmt(_ v: Double) -> String { v == v.rounded(.towardZero) && v.isFinite ? String(format: "%.0f", v) : DocsPy.floatRepr(v) }
    // 译文里认得的数字（比较写法 → 次数）
    static func zhHave(_ zh: String) -> [String: Int] {
        var have: [String: Int] = [:]
        let u = Array(zh.unicodeScalars)
        for (raw, end) in tokens(zh) {
            let k = norm(raw)
            have[k, default: 0] += 1
            var tail = Array(u[min(end, u.count)..<min(end + 3, u.count)])
            while let f = tail.first, PLPy.isSpace(f) { tail.removeFirst() }
            var mult = 1.0
            let two = PLPy.str(tail.prefix(2))
            if two == "百萬" || two == "百万" { mult = 1e6 }
            else if two == "千萬" || two == "千万" { mult = 1e7 }
            else if let f = tail.first, let s = scaleZh[f] { mult = s }
            if mult != 1.0, let d = pyFloat(k) { have["V:" + fmt(d * mult), default: 0] += 1 }
        }
        var i = 0
        while i < u.count {
            guard cnRun.contains(u[i]) else { i += 1; continue }
            var j = i
            while j < u.count, cnRun.contains(u[j]) { j += 1 }
            let run = Array(u[i..<j]), before = Array(u[max(0, i - 2)..<i]), after: Unicode.Scalar? = j < u.count ? u[j] : nil
            i = j
            let hasUnit = run.contains { cnUnit[$0] != nil || scaleZh[$0] != nil }
            let marked = (after.map { cnAfter.contains($0) } ?? false) || cnBefore.contains { before.count >= $0.count && Array(before.suffix($0.count)) == $0 }
            if !(hasUnit || run.count >= 2 || marked) { continue }
            if run.count == 1, !marked { continue }
            guard let v = cnValue(run) else { continue }
            have[fmt(v), default: 0] += 1
            if run.contains(where: { scaleZh[$0] != nil }) { have["V:" + fmt(v), default: 0] += 1 }
            if v >= 10, v <= 99, !hasUnit, run.count == 2 {              // 九二共識：民國／西元年份的简称
                have[fmt(1900 + v), default: 0] += 1
                have[fmt(2000 + v), default: 0] += 1
            }
        }
        return have
    }
    // float(k)：只收数字和一个小数点（比较写法里不会有别的；有逗号的 Python 也转不了）
    private static func pyFloat(_ k: String) -> Double? {
        var ascii = ""
        for c in k.unicodeScalars {
            if c == "." { ascii += "." } else if let d = PLPy.digitValue(c) { ascii += String(d) } else { return nil }
        }
        return Double(ascii)
    }
    // 英文里对不上的数字（原样，按出现顺序；同一个数字出现几次就要对上几次）
    static func missing(_ en: String, _ zh: String) -> [String] {
        var have = zhHave(zh)
        let u = Array(en.unicodeScalars)
        var out: [String] = []
        for (raw, end) in tokens(en) {
            let k = norm(raw)
            let next = PLPy.str(u[min(end, u.count)..<min(end + 12, u.count)])
            if let m = scaleWord.firstMatch(in: next, options: .anchored, range: NSRange(location: 0, length: (next as NSString).length)),
               let scale = scaleEn[(next as NSString).substring(with: m.range(at: 1)).lowercased()], let d = pyFloat(k) {
                let v = "V:" + fmt(d * scale)                 // 带单位的先按数值对（$1 million ↔ 一百萬），对不上再按字面
                if have[v, default: 0] > 0 { have[v]! -= 1; continue }
            }
            if have[k, default: 0] > 0 { have[k]! -= 1; continue }
            out.append(PLPy.strip(raw))
        }
        return out
    }
}
