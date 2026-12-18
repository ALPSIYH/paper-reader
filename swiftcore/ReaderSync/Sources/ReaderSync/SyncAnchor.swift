import Foundation

/// 在本机的阅读稿里找高亮、位置原来指的那一段（条文 3.5 与 3.4 末段）。一份稿建一个，稿变了重建。
///
/// 输入是标准切段得到的各块，序号就是标准序号。繁体转简体由调用的一方给：转换表在各端自己那里，这个包不带。
public final class SyncAnchor {
    public struct Block: Sendable {
        /// 原文，含 Markdown 记号
        public let text: String
        /// 界面上显示的文字，与原文不同时才给。划选到的是显示的文字，跨过粗体、脚注号的引文在原文里找不到
        public let shown: String?
        /// 中英对照稿里与它对应的那一块；两块互相指
        public let pair: Int?
        public init(_ text: String, shown: String? = nil, pair: Int? = nil) { self.text = text; self.shown = shown; self.pair = pair }
    }
    public enum State: String, Sendable { case exact, moved }
    public struct Place: Equatable, Sendable {
        public let b: Int
        /// 引文在那一块原文里的起止，UTF-16 单位，含起不含迄。只在显示的文字里找到的没有
        public let s: Int?, e: Int?
        public let q: String
        public let state: State
        /// `note.at.<draft>` 的值
        public var value: SyncObject {
            var o: SyncObject = ["b": .int(Int64(b)), "q": .str(q), "state": .str(state.rawValue)]
            if let s, let e { o["s"] = .int(Int64(s)); o["e"] = .int(Int64(e)) }
            return o
        }
    }

    public let draft: String
    private let blocks: [Block]
    private let simplify: (String) -> String
    private var folded: [Int: (text: Folded, shown: Folded?)] = [:]      // 多数锚点只看一两块，用到才算

    public init(draft: String, blocks: [Block], simplify: @escaping (String) -> String) {
        self.draft = draft; self.blocks = blocks; self.simplify = simplify
    }

    /// 一条笔记、高亮或一轮对话落在哪里。没对上回 nil：显示在笔记栏等用户指定，不写出，因为另一端可能对得上
    public func place(_ p: SyncPiece) -> Place? {
        let v = p.made?.val
        guard let a = (p.c == "ask" ? v?["q"]?.object : v)?["anchor"]?.object else { return nil }
        return place(a, at: p.places.first { $0.key.param.map { SyncBytes.same($0, draft) } ?? false }?.val)
    }
    /// `at` 是 `note.at.<本机的 draft>`
    func place(_ anchor: SyncObject, at: SyncObject?) -> Place? {
        // 1. 这一版的稿对过，而且引文仍在那一块。两份结构相同而文字不同的稿 draft 也相同，所以要核对
        if let at, let b = at["b"]?.int, let q = at["q"]?.string, let p = find(q, in: b, near: at["s"]?.int, at["state"] == "moved" ? .moved : .exact) { return p }
        guard let b = anchor["b"]?.int, let q = anchor["q"]?.string else { return nil }
        let near = anchor["s"]?.int
        // 2 与 3. 锚点的 draft 相同时引文应当就在 b 那一块；不同时也先看那一块，再看它的对照块
        if let p = find(q, in: b, near: near, .exact) { return p }
        if let i = index(b), let pair = blocks[i].pair, let p = find(q, in: Int64(pair), near: nil, .exact) { return p }
        // 4. 全文里含引文的，取离原来最近的；一样近的取前面的
        let order = blocks.indices.sorted { x, y in
            let dx = abs(Int64(x) - b), dy = abs(Int64(y) - b)
            return dx != dy ? dx < dy : x < y
        }
        for i in order { if let p = find(q, in: Int64(i), near: nil, .moved) { return p } }
        return nil
    }

    /// 朗读位置与上次停的地方（`pos.speech`、`pos.text`）在本机的稿里是第几块；空稿或已清空回 nil
    public func spot(_ v: SyncObject) -> Int? {
        guard !v.isCleared, let b = v["b"]?.int, !blocks.isEmpty else { return nil }
        if v["draft"] == .str(draft), let i = index(b) { return i }
        if let q = v["q"]?.string.map(fold), !q.text.isEmpty {
            let hit = blocks.indices.filter { fold(SyncAnchor.head(blocks[$0].text)).text == q.text }
            if hit.count == 1 { return hit[0] }
        }
        // 朗读位置不带总数，没有比例可算，取原来的序号
        let guess = v["total"]?.int.map { $0 > 0 ? Double(b) / Double($0) * Double(blocks.count) : 0 } ?? Double(b)
        return min(blocks.count - 1, Int(min(guess, Double(blocks.count))))
    }
    /// 引文在不在第 `b` 块，比较的办法与 `place` 相同；不在回 nil。只知道引文与候选的几块时用（例如把旧的段落序号换成标准序号）
    public func find(_ q: String, in b: Int) -> Place? { find(q, in: Int64(b), near: nil, .exact) }

    /// 写位置时的 `q`：一块开头去空白后的 40 字，按码位数
    public static func head(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        for u in text.unicodeScalars.lazy.filter({ !SyncID.isSpace($0) }).prefix(40) { out.append(u) }
        return String(out)
    }

    // ---------- 比较 ----------
    // 比较用的样子：NFKC、去空白、繁体转简体（条文 3.5）。`spans` 是每个字在原文里的起止；转简体后字数变了就对不回去，为空
    private struct Folded {
        var text: [Unicode.Scalar] = []
        var spans: [(Int, Int)] = []
    }
    private func fold(_ s: String) -> Folded {
        var out = Folded(), from = 0
        // 一个字一个字地做 NFKC：整段一起做就不知道哪个字变成了哪几个
        for ch in s {
            let to = from + ch.utf16.count
            defer { from = to }
            func add(_ u: Unicode.Scalar) { if !SyncID.isSpace(u) { out.text.append(u); out.spans.append((from, to)) } }
            let us = ch.unicodeScalars, u = us.first!
            if us.count == 1 && (u.isASCII || (0x4E00...0x9FFF).contains(u.value)) { add(u) }        // 绝大多数，NFKC 不动它们
            else { String(ch).precomposedStringWithCompatibilityMapping.unicodeScalars.forEach(add) }
        }
        var text = String.UnicodeScalarView()
        text.append(contentsOf: out.text)
        let plain = Array(simplify(String(text)).unicodeScalars)
        if plain.count != out.text.count { out.spans = [] }
        out.text = plain
        return out
    }
    private func index(_ b: Int64) -> Int? { b >= 0 && b < blocks.count ? Int(b) : nil }

    // 引文在不在第 b 块。出现几次时取离 `near` 最近的一处
    private func find(_ q: String, in b: Int64, near: Int64?, _ state: State) -> Place? {
        guard let i = index(b) else { return nil }
        let want = fold(q).text
        if want.isEmpty { return nil }          // 空引文在哪里都「找得到」
        if folded[i] == nil { folded[i] = (fold(blocks[i].text), blocks[i].shown.map(fold)) }
        let (text, shown) = folded[i]!
        let hits = SyncAnchor.positions(of: want, in: text.text)
        if hits.isEmpty { return shown.map { !SyncAnchor.positions(of: want, in: $0.text).isEmpty } ?? false ? Place(b: i, s: nil, e: nil, q: q, state: state) : nil }
        guard !text.spans.isEmpty else { return Place(b: i, s: nil, e: nil, q: q, state: state) }
        let at = hits.min { x, y in near.map { n in abs(Int64(text.spans[x].0) - n) < abs(Int64(text.spans[y].0) - n) } ?? false }!
        return Place(b: i, s: text.spans[at].0, e: text.spans[at + want.count - 1].1, q: q, state: state)
    }
    private static func positions(of q: [Unicode.Scalar], in a: [Unicode.Scalar]) -> [Int] {
        guard q.count <= a.count else { return [] }
        return (0...(a.count - q.count)).filter { i in a[i] == q[0] && a[i..<(i + q.count)].elementsEqual(q) }
    }
}
