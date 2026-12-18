import SwiftUI
import AppKit
import CoreText

// 阅读用的字。搭配的原则（参照 W3C《中文排版需求》的讨论与屏幕排印的通行做法）：
//   1. 中西文按类别配对、粗细要一致：宋体配衬线体，黑体配无衬线体；粗细不一致的混排最伤可读性。
//   2. 一屏之内的字体家族越少越好。
//   3. 中文行距约 1.7–1.8 倍，西文约 1.45 倍。
// 默认（思源宋体，随程序带着，在 Fonts/ 里）：中文和夹在里面的西文、数字用它（它的西文是照着汉字的比例配的）；
//   整段英文用系统的衬线体 New York。正文用 Medium，比 Regular 在屏幕上站得住。
// 可选（苹方）：中文用系统的苹方，夹在里面的西文用系统的 SF；整段英文用系统的衬线体 New York。
// 思源宋体没带上时退回系统的宋体配 Times New Roman。
enum Typo {
    static let han = "SourceHanSerifCN"
    static var hasHan: Bool = false
    static let hasHanRegular: Bool = NSFont(name: han + "-Regular", size: 12) != nil      // 查一次就够（登记字体之后才第一次用到）
    // 程序启动时把带着的字体登记给这个程序用（不装进系统）
    static func register() {
        let dirs = [Bundle.main.resourceURL?.appendingPathComponent("Fonts")].compactMap { $0 }
        for d in dirs {
            for u in (try? FileManager.default.contentsOfDirectory(at: d, includingPropertiesForKeys: nil)) ?? [] where u.pathExtension.lowercased() == "otf" {
                CTFontManagerRegisterFontsForURL(u as CFURL, .process, nil)
            }
        }
        hasHan = NSFont(name: han + "-Medium", size: 12) != nil
    }
    // 同一种内容在哪里出现都用同一种字：
    //   清单名、文献库的名字、论文题名、章节名、正文、引文——阅读的字（英文是系统的 SF，照 Reeder；中文思源宋体，简体繁体都是这一套）：
    //     左栏、文献列表和它上方的标题、「在读」、文章题头、目录、笔记里的引文。
    //   界面自己的字（分组名、页签、按钮、篇数、页码、百分比）——系统字体。
    // 左栏这样的小字号用思源宋体的 Regular（weight 传 .light）：繁体笔画多，Medium 在 13 号上挤成一片。
    static var serifCJK: Bool { UserDefaults.standard.string(forKey: "cjkFont") != "sans" }
    static func heavy(_ w: NSFont.Weight) -> Bool { w.rawValue >= NSFont.Weight.medium.rawValue }
    static func sw(_ w: NSFont.Weight) -> Font.Weight { w.rawValue >= NSFont.Weight.semibold.rawValue ? .semibold : heavy(w) ? .medium : .regular }
    // 英文照 Reeder 的做法：系统的无衬线体（SF），题名加粗，正文常规
    static func latin(_ size: Double, _ weight: NSFont.Weight) -> Font {
        .system(size: size, weight: weight.rawValue >= NSFont.Weight.bold.rawValue ? .bold : sw(weight))
    }
    static func hanFont(_ size: Double, _ weight: NSFont.Weight) -> Font {
        .custom(han + (heavy(weight) ? "-Bold" : weight.rawValue < NSFont.Weight.regular.rawValue && hasHanRegular ? "-Regular" : "-Medium"), size: size)
    }

    static func isLatin(_ c: Character, cjkText: Bool) -> Bool {
        guard let v = c.unicodeScalars.first?.value else { return false }
        if v < 0x2000 { return true }
        if v < 0x2070 { return !cjkText }
        return false
    }
    static func isHan(_ c: Character) -> Bool {
        guard let v = c.unicodeScalars.first?.value else { return false }
        return (0x3400...0x9FFF).contains(v) || (0xF900...0xFAFF).contains(v)
    }
    // 西文字母或阿拉伯数字（「两」「三」这样的汉字数字不算）
    static func isWord(_ c: Character) -> Bool { !isHan(c) && (c.isLetter || c.isASCII && c.isNumber) }
    static let closers: Set<Character> = ["，", "。", "；", "：", "、", "）", "」", "』", "》", "！", "？"]
    static let openers: Set<Character> = ["（", "「", "『", "《"]

    // PDF 抽出来的人名常把变音符和字母拆开（Nemˇcok、S¸as¸maz）：合回去
    static func tidy(_ s: String) -> String {
        guard s.unicodeScalars.contains(where: { above[$0] != nil || below[$0] != nil }) else { return s }
        var out = String.UnicodeScalarView(), pending: Unicode.Scalar? = nil
        for u in s.unicodeScalars {
            if let c = above[u] { pending = c; continue }                 // 上方的符号：加到后一个字母上
            if let c = below[u], let last = out.last, last.properties.isAlphabetic { out.append(c); continue }   // 下方的：加到前一个字母上
            out.append(u)
            if let p = pending { if u.properties.isAlphabetic { out.append(p) }; pending = nil }
        }
        return String(out).precomposedStringWithCanonicalMapping
    }
    static let above: [Unicode.Scalar: Unicode.Scalar] = ["\u{02C7}": "\u{030C}", "\u{00B4}": "\u{0301}", "\u{02C6}": "\u{0302}", "\u{02DC}": "\u{0303}", "\u{00A8}": "\u{0308}", "\u{02D8}": "\u{0306}", "\u{02D9}": "\u{0307}", "\u{02DA}": "\u{030A}"]
    static let below: [Unicode.Scalar: Unicode.Scalar] = ["\u{00B8}": "\u{0327}", "\u{02DB}": "\u{0328}"]

    // sans：全页无衬线的地方（主题页、项目页）用，西文不换成衬线体；汉字与西文的间距、标点挤压照旧
    static func mix(_ a: AttributedString, size: Double, weight: NSFont.Weight = .regular, sans: Bool = false) -> AttributedString {
        var a = a
        let cjkText = Draft.isCJK(String(a.characters))
        if !cjkText {                                   // 整段西文：系统的衬线体
            if sans { return a }
            let f = latin(size, weight)
            for run in a.runs where run.font == nil { a[run.range].font = f }
            return a
        }
        // 中文段落：汉字和西文、数字交界的地方留一点空（原文里夹的空格先不算），连着的全角标点挤掉一半空白
        var i = a.startIndex
        var prev: Character? = nil, prevIndex: AttributedString.Index? = nil
        while i < a.endIndex {
            let c = a.characters[i], next = a.characters.index(after: i)
            if let p = prev, let pi = prevIndex {
                if (isHan(p) && isWord(c)) || (isWord(p) && isHan(c)) { a[pi..<i].kern = size * 0.14 }
                else if closers.contains(p) && (closers.contains(c) || openers.contains(c)) { a[pi..<i].kern = -size * 0.42 }
            }
            prev = c; prevIndex = i; i = next
        }
        // 思源宋体：夹在中文里的西文和数字用它自带的；苹方：系统自己配
        if sans || hasHan || !serifCJK { return a }
        let lf = Font.custom(heavy(weight) ? "TimesNewRomanPS-BoldMT" : "TimesNewRomanPSMT", size: size * 1.04)
        var j = a.startIndex, start: AttributedString.Index? = nil
        while j < a.endIndex {
            let l = isLatin(a.characters[j], cjkText: true)
            if l, start == nil { start = j }
            if !l, let s0 = start { if a[s0..<j].font == nil { a[s0..<j].font = lf }; start = nil }
            j = a.characters.index(after: j)
        }
        if let s0 = start, a[s0..<a.endIndex].font == nil { a[s0..<a.endIndex].font = lf }
        return a
    }
    // 题名、清单名这些会被反复要：排过的记下来
    @MainActor private static var mixCache: [String: AttributedString] = [:]
    @MainActor static func mix(_ s: String, size: Double, weight: NSFont.Weight = .regular) -> AttributedString {
        let key = "\(serifCJK)|\(size)|\(weight.rawValue)|\(s)"
        if let hit = mixCache[key] { return hit }
        let out = mix(AttributedString(clean(s)), size: size, weight: weight)
        if mixCache.count > 6000 { mixCache.removeAll() }
        mixCache[key] = out
        return out
    }
    // 进排版之前的整理：变音符合回去、直撇号换成弯的、中文里汉字与西文之间的字面空格去掉（间隔由 mix 统一留）
    static func clean(_ s: String) -> String {
        var t = tidy(s).replacingOccurrences(of: "(?<=[A-Za-z])'(?=[A-Za-z ]|$)", with: "’", options: .regularExpression)
        if Draft.isCJK(t) {
            t = t.replacingOccurrences(of: "(?<=[\\u3400-\\u9FFF]) (?=[A-Za-z0-9])", with: "", options: .regularExpression)
                 .replacingOccurrences(of: "(?<=[A-Za-z0-9%]) (?=[\\u3400-\\u9FFF])", with: "", options: .regularExpression)
        }
        return t
    }
}

extension Font {
    // 一段文字的底字（中文用它）；西文由 Typo.mix 另外设
    static func reading(_ size: Double, weight: NSFont.Weight = .regular) -> Font {
        if !Typo.serifCJK { return .system(size: size, weight: Typo.sw(weight)) }
        if Typo.hasHan { return Typo.hanFont(size, weight) }
        return .custom(Typo.heavy(weight) ? "STSongti-SC-Bold" : "STSongti-SC-Regular", size: size)
    }
}
