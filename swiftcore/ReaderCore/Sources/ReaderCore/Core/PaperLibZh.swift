import Foundation
import SQLite3

// 中文检索（A11）。书库自己的全文索引把一整串汉字当成一个词，所以中文词在句子中间搜不到，简体和繁体也互不相认。
// 这里另建一份阅读器自己的索引，放在阅读器的缓存目录里，不改书库：
//   · 只收带汉字的内容：题名、中文题名、作者、期刊、标签，加上摘要、全文、笔记里带汉字的那些行；
//   · 入索引前繁体一律折成简体（逐字对应，字数不变），汉字一个字一个词，查的时候按连着的几个字去对；
//   · 原文另存一份，命中片段从原文里截，所以繁体的文献显示的仍是繁体。
// 搜索词里有汉字时走这一份；没有汉字的照旧走书库的索引。索引还没建好时照旧，不报错。

enum ZhFold {
    // 繁体 → 简体的逐字对照表（只收会变的字）。系统自带的转换逐字做一遍得到。
    static let table: [UInt32: UInt32] = {
        var src = String.UnicodeScalarView()
        var list: [UInt32] = []
        for v in (0x3400...0x9FFF) + Array(0xF900...0xFAFF) { if let u = Unicode.Scalar(UInt32(v)) { src.append(u); src.append("\n"); list.append(UInt32(v)) } }
        guard let out = String(src).applyingTransform(StringTransform("Hant-Hans"), reverse: false) else { return [:] }
        let parts = out.split(separator: "\n", omittingEmptySubsequences: false)
        var t: [UInt32: UInt32] = [:]
        for (i, v) in list.enumerated() where i < parts.count {
            let us = Array(parts[i].unicodeScalars)
            if us.count == 1, us[0].value != v { t[v] = us[0].value }
        }
        return t
    }()
    // 逐字折叠：繁体变简体，英文字母变小写。一个字对一个字，位置不变。
    static func fold(_ u: Unicode.Scalar) -> Unicode.Scalar {
        if u.value >= 0x41, u.value <= 0x5A { return Unicode.Scalar(u.value + 32)! }
        if u.value < 0x3400 { return u }
        if let v = table[u.value], let s = Unicode.Scalar(v) { return s }
        return u
    }
    static func fold(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        for u in s.unicodeScalars { out.append(fold(u)) }
        return String(out)
    }
    // 入索引的写法：折叠之后，每个汉字两边加空格，成为单独的词
    static func spaced(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        for u in s.unicodeScalars {
            if PLPy.isCJK(u) { out.append(" "); out.append(fold(u)); out.append(" ") } else { out.append(fold(u)) }
        }
        return String(out)
    }
}

extension PaperLib {
    static let zhVersion = 1
    var zhPath: String? { cacheDir.map { $0 + "/zhsearch-" + String(PLSHA1.hex(Array(root.utf8)).prefix(12)) + ".db" } }
    private var zhSignature: String {
        let st = PLFile.stat(dbPath)
        return "v\(Self.zhVersion)|\(st.map { Int(PLFile.mtime($0)) } ?? 0)|\(st.map { Int($0.st_size) } ?? 0)"
    }
    // 自检时同步建，结果才是确定的；平时在后台建，建好之前搜索照旧
    private static var zhSync: Bool { ProcessInfo.processInfo.environment["TWIN_SELF"] != nil }

    // 这份索引现在能不能用。不是最新的就去重建：有旧的先用旧的。
    func zhReady() -> Bool {
        guard let path = zhPath, PLFile.isFile(dbPath) else { return false }
        let now = Date().timeIntervalSince1970
        zhLock.lock()
        let fresh = now - zhState.checkedAt < 20
        let usable = zhState.usable
        zhLock.unlock()
        if fresh { return usable }
        var have: String?
        if PLFile.isFile(path), let c = PLSQLite(path: path) { have = (try? c.all("SELECT v FROM meta WHERE k = 'signature'"))?.first?["v"]?.string }
        let want = zhSignature
        zhLock.lock()
        zhState.checkedAt = now
        zhState.usable = have != nil
        let start = have != want && !zhState.building
        if start { zhState.building = true }
        zhLock.unlock()
        if start {
            let work = { [self] in
                let ok = zhBuild(to: path, signature: want)
                zhLock.lock(); zhState.building = false; if ok { zhState.usable = true }; zhState.checkedAt = Date().timeIntervalSince1970; zhLock.unlock()
            }
            if Self.zhSync { work() } else { Thread.detachNewThread(work) }
        }
        zhLock.lock(); defer { zhLock.unlock() }
        return zhState.usable
    }

    // 从书库的全文索引里把带汉字的内容抄出来建索引。先写到旁边的临时文件，建完整个换上去。
    private func zhBuild(to path: String, signature: String) -> Bool {
        guard let src = db(), let dir = cacheDir else { return false }
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let tmp = path + ".\(getpid()).tmp"
        try? FileManager.default.removeItem(atPath: tmp)
        var out: OpaquePointer?
        guard sqlite3_open_v2(tmp, &out, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let out else { sqlite3_close(out); return false }
        var ok = false
        defer {
            sqlite3_close(out)
            if ok { if rename(tmp, path) != 0 { try? FileManager.default.removeItem(atPath: tmp) } } else { try? FileManager.default.removeItem(atPath: tmp) }
        }
        let setup = """
        PRAGMA journal_mode = OFF; PRAGMA synchronous = OFF;
        CREATE VIRTUAL TABLE zh USING fts5(paper_id UNINDEXED, head, body, tokenize = 'unicode61 remove_diacritics 2');
        CREATE TABLE src(paper_id TEXT PRIMARY KEY, head TEXT, body TEXT);
        CREATE TABLE meta(k TEXT PRIMARY KEY, v TEXT);
        BEGIN;
        """
        guard sqlite3_exec(out, setup, nil, nil, nil) == SQLITE_OK else { return false }
        var insZh: OpaquePointer?, insSrc: OpaquePointer?
        guard sqlite3_prepare_v2(out, "INSERT INTO zh(paper_id, head, body) VALUES (?, ?, ?)", -1, &insZh, nil) == SQLITE_OK,
              sqlite3_prepare_v2(out, "INSERT OR REPLACE INTO src(paper_id, head, body) VALUES (?, ?, ?)", -1, &insSrc, nil) == SQLITE_OK else { sqlite3_finalize(insZh); sqlite3_finalize(insSrc); return false }
        defer { sqlite3_finalize(insZh); sqlite3_finalize(insSrc) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        func put(_ st: OpaquePointer?, _ a: String, _ b: String, _ c: String) -> Bool {
            sqlite3_reset(st)
            sqlite3_bind_text(st, 1, a, -1, transient); sqlite3_bind_text(st, 2, b, -1, transient); sqlite3_bind_text(st, 3, c, -1, transient)
            return sqlite3_step(st) == SQLITE_DONE
        }
        let byId = index().byId
        var last: Int64 = 0, seen = Set<String>()
        while true {
            guard let rows = try? src.all("SELECT rowid AS rid, paper_id, title, authors, journal, tags, summary_text, full_text, notes_text FROM papers_fts WHERE rowid > ? ORDER BY rowid LIMIT 40", [Int(last)]) else { return false }
            if rows.isEmpty { break }
            for r in rows {
                if case .int(let n)? = r["rid"] { last = max(last, n) }
                guard let id = r["paper_id"]?.string, !id.isEmpty, seen.insert(id).inserted else { continue }
                func s(_ k: String) -> String { r[k]?.string ?? "" }
                let head = [s("title"), byId[id]?.titleZh ?? "", s("authors"), s("journal"), s("tags")].filter { !$0.isEmpty }.joined(separator: "\n")
                var lines: [Substring] = []
                for k in ["summary_text", "full_text", "notes_text"] {
                    for line in s(k).split(whereSeparator: { $0 == "\n" || $0 == "\r" }) where line.unicodeScalars.contains(where: { PLPy.isCJK($0) }) { lines.append(line) }
                }
                if lines.isEmpty, !PLPy.hasCJK(head) { continue }
                let body = lines.joined(separator: "\n")
                guard put(insZh, id, ZhFold.spaced(head), ZhFold.spaced(body)), put(insSrc, id, head, body) else { return false }
            }
        }
        // 书库索引里没有、只在条目里有中文题名的
        for (id, p) in byId where !seen.contains(id) && PLPy.hasCJK(p.title + p.titleZh + p.authors) {
            let head = [p.title, p.titleZh, p.authors, p.journal].filter { !$0.isEmpty }.joined(separator: "\n")
            guard put(insZh, id, ZhFold.spaced(head), ""), put(insSrc, id, head, "") else { return false }
        }
        var meta: OpaquePointer?
        guard sqlite3_prepare_v2(out, "INSERT INTO meta(k, v) VALUES ('signature', ?)", -1, &meta, nil) == SQLITE_OK else { sqlite3_finalize(meta); return false }
        sqlite3_bind_text(meta, 1, signature, -1, transient)
        let done = sqlite3_step(meta) == SQLITE_DONE
        sqlite3_finalize(meta)
        guard done, sqlite3_exec(out, "COMMIT;", nil, nil, nil) == SQLITE_OK else { return false }
        ok = true
        return true
    }

    // 搜索词里带汉字的那几个、不带汉字的那几个
    private static func zhSplit(_ q: String) -> (zh: [String], other: [String]) {
        var zh: [String] = [], other: [String] = []
        for t in ftsTerms(q).prefix(16) { if PLPy.hasCJK(t) { zh.append(t) } else { other.append(t) } }
        return (zh, other)
    }
    // 带汉字的搜索：[库 id]，依相关度。索引不能用回 nil（调用的地方照旧走书库的索引）。
    // 同时有不带汉字的词时，那几个词去书库的索引里查，两边都中的排前面；没有两边都中的，只按带汉字的词算。
    func zhSearch(_ q: String, limit: Int) -> [String]? {
        let (zh, other) = Self.zhSplit(q)
        guard !zh.isEmpty, zhReady(), let path = zhPath, let conn = PLSQLite(path: path) else { return nil }
        let phrases = zh.map { Self.ftsQuote(PLPy.strip(ZhFold.spaced($0))) }
        var ids: [String] = []
        for joiner in [" AND ", " OR "] {
            let rows = (try? conn.all("SELECT paper_id FROM zh WHERE zh MATCH ? ORDER BY bm25(zh, 0.0, 6.0, 1.0) LIMIT ?", [phrases.joined(separator: joiner), max(limit, 2000)])) ?? []
            ids = rows.compactMap { $0["paper_id"]?.string }
            if !ids.isEmpty || phrases.count == 1 { break }
        }
        if !other.isEmpty, !ids.isEmpty, let latin = fts(other.joined(separator: " "), limit: 4000, snippets: false) {
            let both = Set(latin.map { $0.0 })
            let hit = ids.filter { both.contains($0) }
            if !hit.isEmpty { ids = hit }
        }
        return Array(ids.prefix(limit))
    }
    // 这几篇的命中片段，从原文里截（[[ ]] 括住命中的字，和书库索引给的片段同一种写法）。正文里有就不用题名那几行。
    func zhSnippets(_ ids: [String], _ q: String) -> [String: String] {
        let needles = Self.zhSplit(q).zh.map { Array(ZhFold.fold($0).unicodeScalars) }.filter { !$0.isEmpty }
        guard !ids.isEmpty, !needles.isEmpty, let path = zhPath, let conn = PLSQLite(path: path) else { return [:] }
        var out: [String: String] = [:]
        for chunk in stride(from: 0, to: ids.count, by: 100).map({ Array(ids[$0..<min(ids.count, $0 + 100)]) }) {
            let marks = chunk.map { _ in "?" }.joined(separator: ",")
            guard let rows = try? conn.all("SELECT paper_id, head, body FROM src WHERE paper_id IN (\(marks))", chunk) else { continue }
            for r in rows {
                guard let id = r["paper_id"]?.string else { continue }
                if let s = Self.zhCut(r["body"]?.string ?? "", needles) ?? Self.zhCut(r["head"]?.string ?? "", needles) { out[id] = s }
            }
        }
        return out
    }
    // 在一段原文里找第一处命中，截出它所在那一行的前后一小段
    static func zhCut(_ text: String, _ needles: [[Unicode.Scalar]], before: Int = 24, after: Int = 56) -> String? {
        let raw = Array(text.unicodeScalars)
        if raw.isEmpty { return nil }
        let folded = raw.map { ZhFold.fold($0) }
        var at = -1, len = 0
        for n in needles {
            let i = find(folded, n, 0, folded.count)
            if i >= 0, at < 0 || i < at { at = i; len = n.count }
        }
        guard at >= 0 else { return nil }
        var lo = at, hi = at + len
        while lo > 0, at - lo < before, raw[lo - 1] != "\n" { lo -= 1 }
        while hi < raw.count, hi - (at + len) < after, raw[hi] != "\n" { hi += 1 }
        let cutLeft = lo > 0 && raw[lo - 1] != "\n", cutRight = hi < raw.count && raw[hi] != "\n"
        // 这一小段里所有命中的地方都括起来
        var marks = [Bool](repeating: false, count: hi - lo)
        for n in needles {
            var from = lo
            while true {
                let i = find(folded, n, from, hi)
                if i < 0 { break }
                for k in i..<(i + n.count) { marks[k - lo] = true }
                from = i + n.count
            }
        }
        var out = String.UnicodeScalarView()
        if cutLeft { out.append("…") }
        var open = false
        for k in lo..<hi {
            if marks[k - lo] != open { out.append(contentsOf: (open ? "]]" : "[[").unicodeScalars); open.toggle() }
            out.append(raw[k])
        }
        if open { out.append(contentsOf: "]]".unicodeScalars) }
        if cutRight { out.append("…") }
        return String(out)
    }
}

// 索引的状态（PaperLib 的扩展里不能放存储属性，所以单独一个对象）
final class ZhIndexState { var checkedAt: Double = 0; var usable = false; var building = false }
