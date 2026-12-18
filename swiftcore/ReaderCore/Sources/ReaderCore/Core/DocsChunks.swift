import Foundation
import ReaderSync

// 段落的标准序号（条文 3.4）：DocsMD.blocks 切出的第几块，从 0 起。高亮、笔记、问答、朗读位置、上次读到的地方、听过的范围都用它。
// 电脑界面按空行把阅读稿分成一块一块显示，列表、引用、连写的几条脚注在界面上是一块，标准切段是几块，所以界面的一块对应一段标准序号。
// 这里用 DocsMD.blocks 这一个切段函数算出界面每一块含哪几个标准序号；界面显示与旧序号的换算（BlocksConvert）都用它，不另写切法。

/// 界面上的一块：阅读稿里两个空行之间的一段
public struct ReaderChunk: Sendable {
    /// 去掉首尾空白的原文
    public let text: String
    /// 含的标准序号。切不出标准块的（例如只有一条分隔线）是空的，下界是它后面的第一个标准序号
    public let blocks: Range<Int>
    /// 以 `<!--` 开头：界面不显示，只读其中的页码；也不算在旧的界面序号里
    public let comment: Bool
}

public final class ReaderDraft: @unchecked Sendable {
    public let chunks: [ReaderChunk]
    /// 标准切段的各块（种类，原文）
    let std: [(String, String)]
    /// 旧的界面序号（不算以 `<!--` 开头的块）→ 第几个 chunk。只给换算用
    let legacy: [Int]
    /// 标准切段的块数
    public var total: Int { std.count }

    public init(_ md: String) {
        std = DocsMD.blocks(md)
        // 界面原来的切法（macnative 的 Draft.parse）：去掉文件头，按两个换行切开，去掉首尾空白后为空的不算
        var body = md
        if body.hasPrefix("---"), let r = body.range(of: "\n---\n") { body = String(body[r.upperBound...]) }
        let pieces = body.components(separatedBy: "\n\n").compactMap { raw -> (raw: String, text: String)? in
            let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return s.isEmpty ? nil : (raw, s)
        }
        // 每一块单独切段，接起来与整篇切段比对，对上的标准块归那一块。绝大多数稿两者逐块相同；
        // 不同的（代码块里有空行、注释跨了空行等）用最长公共子序列对齐，对不上的标准块归到它前面最近的那一块
        var mine: [Int] = [], keys: [String] = []
        for (k, p) in pieces.enumerated() { for b in DocsMD.blocks(p.raw) { mine.append(k); keys.append(b.0 + "\u{0}" + b.1) } }
        let whole = std.map { $0.0 + "\u{0}" + $0.1 }
        var owner = [Int?](repeating: nil, count: whole.count)
        if keys == whole { for g in whole.indices { owner[g] = mine[g] } }
        else {
            var removed = Set<Int>(), inserted = Set<Int>()
            for c in whole.difference(from: keys) {
                switch c { case .remove(let o, _, _): removed.insert(o); case .insert(let o, _, _): inserted.insert(o) }
            }
            var i = 0, g = 0
            while i < keys.count, g < whole.count {
                if removed.contains(i) { i += 1; continue }
                if inserted.contains(g) { g += 1; continue }
                owner[g] = mine[i]; i += 1; g += 1
            }
            var last: Int?
            for g in owner.indices { if let o = owner[g] { last = o } else { owner[g] = last } }
        }
        var lo = [Int?](repeating: nil, count: pieces.count), hi = [Int](repeating: 0, count: pieces.count)
        for (g, o) in owner.enumerated() { if let o { if lo[o] == nil { lo[o] = g }; hi[o] = g + 1 } }
        var next = whole.count, out = [ReaderChunk?](repeating: nil, count: pieces.count)
        for k in pieces.indices.reversed() {
            let r = lo[k].map { $0..<hi[k] } ?? next..<next
            out[k] = ReaderChunk(text: pieces[k].text, blocks: r, comment: pieces[k].text.hasPrefix("<!--"))
            next = r.lowerBound
        }
        let all = out.map { $0! }
        chunks = all
        legacy = all.indices.filter { !all[$0].comment }
    }

    private let lock = NSLock()
    private var built: SyncAnchor?
    /// 比较引文用的，第一次用到才建（多数打开的稿不用）
    var anchor: SyncAnchor {
        lock.lock(); defer { lock.unlock() }
        if let a = built { return a }
        let a = DocsChunks.anchor(std)
        built = a
        return a
    }

    /// 引文在 `range` 里的哪一块：第一块含它的。比较照条文 3.5（NFKC、去空白、繁体转简体，原文里没有再看显示的文字）。都不含时回 nil
    public func block(of quote: String, in range: Range<Int>) -> Int? {
        let a = anchor
        lock.lock(); defer { lock.unlock() }       // SyncAnchor 里有边用边记的缓存，不能两个线程同时用
        return range.clamped(to: 0..<std.count).first { a.find(quote, in: $0) != nil }
    }
    /// 全文里含引文、离 `near` 最近的一块；一样近的取前面的
    func nearest(_ quote: String, to near: Int) -> Int? {
        let a = anchor
        lock.lock(); defer { lock.unlock() }
        return std.indices.sorted { x, y in abs(x - near) != abs(y - near) ? abs(x - near) < abs(y - near) : x < y }.first { a.find(quote, in: $0) != nil }
    }
    /// 第 n 个标准块属于哪个 chunk
    func chunk(of n: Int) -> Int? { chunks.firstIndex { $0.blocks.contains(n) } }
}

enum DocsChunks {
    /// 由标准切段建对位用的 SyncAnchor：显示的文字、中英对照块（条文 3.5）。同步读写正文（CoreSync.Body）也用它
    static func anchor(_ raw: [(String, String)]) -> SyncAnchor {
        var pair: [Int: Int] = [:]
        for i in raw.indices { if let e = NotesRemap.partner(raw, i), e != i { pair[i] = e; if pair[e] == nil { pair[e] = i } } }
        return SyncAnchor(draft: SyncID.draft(raw.map { (kind: $0.0, text: $0.1) }), blocks: raw.enumerated().map { i, b in
            let shown = DocsMD.cleanInline(b.1)
            return SyncAnchor.Block(b.1, shown: DocsPy.same(shown, b.1) ? nil : shown, pair: pair[i])
        }, simplify: FilesSimplified.convert)
    }
}
