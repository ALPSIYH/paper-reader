import Foundation
import Security

// 笔记、高亮、问答记录、导出
// 照 tts_server.py 的 Notes、AskStore 和「端点：笔记与对话」那一段。高亮就是笔记（kind me、model highlight），没有另外的接口。
public extension CoreRoutes {
    static func registerNotes(_ b: LocalBackend, _ app: CoreApp) {
        let notes = NotesStore(app), ask = NotesAskStore(app)

        b.register("GET", "docs/{id}/notes") { req, args in
            let id = try NotesPy.docID(args["id"]); try NotesPy.exact(req, "docs/\(id)/notes")
            _ = try NotesPy.requireDoc(app, id)
            return NotesJSON.response(200, ["notes": try notes.list(id, deleted: req.query["deleted"] == "1")])
        }
        b.register("POST", "docs/{id}/notes") { req, args in
            let id = try NotesPy.docID(args["id"]); try NotesPy.exact(req, "docs/\(id)/notes")
            let body = try NotesJSON.object(req)
            let note = try notes.add(id, body)
            return NotesJSON.response(note["duplicate"] != nil ? 200 : 201, ["note": note])          // 已经有一样的：回原来那一则，不新增
        }
        b.register("DELETE", "docs/{id}/notes/{note}") { req, args in
            let id = try NotesPy.docID(args["id"]), nid = try NotesPy.noteID(args["note"]); try NotesPy.exact(req, "docs/\(id)/notes/\(nid)")
            return NotesJSON.response(200, ["note": try notes.delete(id, nid)])
        }
        b.register("PATCH", "docs/{id}/notes/{note}") { req, args in
            let id = try NotesPy.docID(args["id"]), nid = try NotesPy.noteID(args["note"]); try NotesPy.exact(req, "docs/\(id)/notes/\(nid)")
            let body = try NotesJSON.object(req)
            return NotesJSON.response(200, ["note": try notes.edit(id, nid, body)])
        }
        b.register("POST", "docs/{id}/notes/{note}/restore") { req, args in
            let id = try NotesPy.docID(args["id"]), nid = try NotesPy.noteID(args["note"]); try NotesPy.exact(req, "docs/\(id)/notes/\(nid)/restore")
            return NotesJSON.response(200, ["note": try notes.restore(id, nid)])
        }

        // 在自己的高亮和笔记里搜（A16）。q 可以空（列出最近的）；kind＝highlight｜note｜空（都要）。每条带所在文献的题名。
        // 词之间是「都要有」；不分大小写，简体繁体互通。
        b.register("GET", "notes/search") { req, _ in
            let q = PLPy.strip(req.query["q"] ?? ""), kind = req.query["kind"] ?? ""
            guard ["", "highlight", "note"].contains(kind) else { throw ApiError(400, "kind 只能是 highlight 或 note") }
            let limit = max(1, min(Int(req.query["limit"] ?? "") ?? 200, 500))
            let words = ZhFold.fold(q).split(whereSeparator: { $0 == " " || $0 == "\u{3000}" || $0 == "\t" || $0 == "\n" }).map(String.init)
            var items: [[String: Any]] = [], total = 0
            for r in try app.db.all("SELECT n.*, d.title AS doc_title FROM notes n JOIN docs d ON d.id = n.doc_id WHERE n.deleted_at IS NULL AND d.archived_at IS NULL ORDER BY n.created_at DESC, n.id DESC") {
                let hl = r.str("kind") == "me" && r.str("model") == "highlight"
                if kind == "highlight", !hl { continue }
                if kind == "note", hl { continue }
                if !words.isEmpty {
                    let hay = ZhFold.fold((r.str("text") ?? "") + "\n" + (r.str("sec") ?? "") + "\n" + (r.str("doc_title") ?? ""))
                    if !words.allSatisfy({ hay.contains($0) }) { continue }
                }
                total += 1
                if items.count < limit { var v = NotesStore.view(r); v["doc_title"] = NotesPy.orNull(r["doc_title"]); items.append(v) }
            }
            return NotesJSON.response(200, ["total": total, "query": q, "items": items])
        }

        b.register("GET", "docs/{id}/ask") { req, args in
            let id = try NotesPy.docID(args["id"]); try NotesPy.exact(req, "docs/\(id)/ask")
            return NotesJSON.response(200, ["turns": try ask.turns(id), "info": LLMRegistry.shared(app).askInfo().any])
        }
        b.register("DELETE", "docs/{id}/ask") { req, args in
            let id = try NotesPy.docID(args["id"]); try NotesPy.exact(req, "docs/\(id)/ask")
            let (n, at) = try ask.clear(id)
            return NotesJSON.response(200, ["deleted": n, "cleared_at": NotesPy.orNull(at)])
        }
        b.register("POST", "docs/{id}/ask/restore") { req, args in
            let id = try NotesPy.docID(args["id"]); try NotesPy.exact(req, "docs/\(id)/ask/restore")
            let n = try ask.restore(id)
            return NotesJSON.response(200, ["restored": n, "turns": try ask.turns(id)])
        }

        b.register("GET", "export/notes") { req, _ in
            try NotesPy.exact(req, "export/notes")
            let doc = req.query["doc"] ?? ""
            let (name, text) = try notes.export(doc.isEmpty ? "all" : doc)
            let body = Data(text.utf8)
            return BackendResponse(status: 200, headers: [
                "content-type": "text/markdown; charset=utf-8", "content-length": String(body.count), "x-content-type-options": "nosniff",
                "content-disposition": "attachment; filename=\"notes.md\"; filename*=UTF-8''" + NotesPy.quote(name), "cache-control": "no-store",
            ], body: body)
        }
    }
}

// ---------- Python 的几个行为，照样做一遍（都按码位，不按字形） ----------
enum NotesPy {
    typealias Scalars = [Unicode.Scalar]

    // str.isspace() 为真的字符（str.strip() 不带参数时去掉的那些）。比 Unicode 的 White_Space 多了 U+001C–001F
    static func isSpace(_ u: Unicode.Scalar) -> Bool {
        switch u.value {
        case 0x09...0x0D, 0x1C...0x20, 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000: return true
        default: return false
        }
    }
    static func str(_ s: Scalars) -> String { var v = String.UnicodeScalarView(); v.append(contentsOf: s); return String(v) }
    static func strip(_ s: Scalars, _ drop: (Unicode.Scalar) -> Bool = isSpace) -> Scalars {
        var lo = 0, hi = s.count
        while lo < hi, drop(s[lo]) { lo += 1 }
        while hi > lo, drop(s[hi - 1]) { hi -= 1 }
        return Array(s[lo..<hi])
    }
    static func rstrip(_ s: Scalars) -> Scalars { var hi = s.count; while hi > 0, isSpace(s[hi - 1]) { hi -= 1 }; return Array(s[0..<hi]) }
    static func strip(_ s: String) -> String { str(strip(Array(s.unicodeScalars))) }
    static func len(_ s: String) -> Int { s.unicodeScalars.count }
    static func same(_ a: String, _ b: String) -> Bool { a.unicodeScalars.elementsEqual(b.unicodeScalars) }      // Swift 的 == 把等价的字形当成相同，Python 不会

    // 路径参数的格式（DOC_ID、NOTE_ID）。不符合时 Python 根本对不上端点
    static func hex(_ s: Substring.UnicodeScalarView, _ n: Int) -> Bool {
        s.count == n && s.allSatisfy { (0x30...0x39).contains($0.value) || (0x61...0x66).contains($0.value) }
    }
    static func docID(_ v: String?) throws -> String {
        guard let v else { throw ApiError(404, "没有这个端点") }
        let u = v.unicodeScalars
        guard u.count == 14, u.first == "d" || u.first == "i", u.dropFirst().first == "_", hex(u.dropFirst(2), 12) else { throw ApiError(404, "没有这个端点") }
        return v
    }
    static func noteID(_ v: String?) throws -> String {
        guard let v else { throw ApiError(404, "没有这个端点") }
        let u = v.unicodeScalars
        guard u.count == 18, u.first == "n", u.dropFirst().first == "_", hex(u.dropFirst(2), 16) else { throw ApiError(404, "没有这个端点") }
        return v
    }
    // Python 用整条路径去对正则：多一条斜线（结尾的、连着两条的）就对不上。LocalBackend 拆路径时把空的段丢了，这里补验
    static func exact(_ req: BackendRequest, _ want: String) throws {
        guard same(req.path.removingPercentEncoding ?? req.path, want) else { throw ApiError(404, "没有这个端点") }
    }

    // 写进数据库的文字：里面有 NUL 时，直接绑文字会在 NUL 处截断（Python 不会），改成绑字节再转成文字
    static func bind(_ s: String) -> (sql: String, arg: Any) { s.unicodeScalars.contains("\u{0}") ? ("CAST(? AS TEXT)", Data(s.utf8)) : ("?", s) }

    static func requireDoc(_ app: CoreApp, _ id: String) throws -> CoreDB.Row {
        let b = bind(id)
        guard let row = try app.db.one("SELECT * FROM docs WHERE id=\(b.sql)", [b.arg]) else { throw ApiError(404, "找不到这篇文档", ["doc_id": id]) }
        return row
    }

    // _jload：不是有效的 JSON 就是空值
    static func jload(_ v: Any?) -> Any {
        guard let s = v as? String, let o = NotesJSON.parse(Data(s.utf8)) else { return NSNull() }
        return o
    }
    // json.dumps(s, ensure_ascii=False) 对一个字符串的写法
    static func jstr(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        func add(_ t: String) { out.append(contentsOf: t.unicodeScalars) }
        add("\"")
        for u in s.unicodeScalars {
            switch u.value {
            case 0x22: add("\\\"")
            case 0x5C: add("\\\\")
            case 0x0A: add("\\n")
            case 0x0D: add("\\r")
            case 0x09: add("\\t")
            case 0x08: add("\\b")
            case 0x0C: add("\\f")
            case 0..<0x20: add(String(format: "\\u%04x", u.value))
            default: out.append(u)
            }
        }
        add("\"")
        return String(out)
    }

    static func needEnum(_ key: String, _ v: Any?, _ options: [String]) throws -> String {
        guard let s = v as? String, options.contains(where: { same($0, s) }) else { throw ApiError(400, "\(key) 只能是 \(options.joined(separator: " / "))") }
        return s
    }
    // _need_str。带落单代理码位的字符串在 Python 里过得了这一关，到写进数据库时才出错：这里照样放行（代理码位先换成 U+FFFD），
    // 把到时候的错记在 pending 里（只记第一个），调用的人在写数据库之前抛出
    static func needStr(_ key: String, _ v: Any?, _ limit: Int, allowEmpty: Bool = false, pending: inout ApiError?, before: Int = 0) throws -> String {
        if let lone = v as? NotesLoneString {
            guard lone.units.count <= limit else { throw ApiError(400, "\(key) 必须是 \(limit) 字以内的文字") }      // 代理码位不是空白，所以一定不是空的
            if pending == nil { pending = NotesLoneString.encodeError(lone.units, before: before) }
            return lone.replaced
        }
        guard let s = v as? String, allowEmpty || !strip(s).isEmpty, len(s) <= limit else { throw ApiError(400, "\(key) 必须是 \(limit) 字以内的文字") }
        return s
    }

    // _anchor_in：验证页面送来的锚点 {b, h, t, s}，回传要存的 JSON 文字（键的顺序 b、h、t、s，和 Python 写进数据库的一样）；没有锚点时是 nil
    static func anchorIn(_ a: Any?, pending: inout ApiError?) throws -> String? {
        if JSONKind.isNull(a) { return nil }
        guard let a = a as? [String: Any] else { throw ApiError(400, "anchor 必须是 {b, h, t} 对象") }
        var parts: [String] = []
        if !JSONKind.isNull(a["b"]) {
            // 非负整数（多大都可以）；真假值、小数都不算
            if let big = a["b"] as? NotesBigInt {
                guard !big.negative else { throw ApiError(400, "anchor.b 必须是非负整数") }
                parts.append("\"b\":" + big.digits)
            } else {
                guard let n = a["b"] as? NSNumber, !JSONKind.isBool(n), !CFNumberIsFloatType(n), n.compare(NSNumber(value: 0)) != .orderedAscending else { throw ApiError(400, "anchor.b 必须是非负整数") }
                parts.append("\"b\":" + n.stringValue)
            }
        }
        if !JSONKind.isNull(a["h"]) {
            guard let h = a["h"] as? String, hex(Substring(h).unicodeScalars, 8) else { throw ApiError(400, "anchor.h 必须是 8 码十六进位") }
            parts.append("\"h\":" + jstr(h))
        }
        for (k, lim) in [("t", 80), ("s", 4000)] where !JSONKind.isNull(a[k]) {
            // 落单的代理码位在整段 JSON 里的位置：前面已经写好的部分，加上这个字符串里它前面那些字写成 JSON 的长度
            var before = 0
            if let lone = a[k] as? NotesLoneString, let at = lone.units.firstIndex(where: NotesLoneString.isSurrogate) {
                let head = NotesLoneString(units: Array(lone.units[0..<at])).replaced
                before = len("{" + (parts + ["\"\(k)\":" + jstr(head)]).joined(separator: ",")) - 1 - at
            }
            parts.append("\"\(k)\":" + jstr(try needStr("anchor.\(k)", a[k], lim, allowEmpty: true, pending: &pending, before: before)))
        }
        return "{" + parts.joined(separator: ",") + "}"
    }

    // _short_title
    static func shortTitle(_ title: Any?) -> String {
        let all = Array(((title as? String) ?? "").unicodeScalars), sep = Array(" — ".unicodeScalars)
        var head = all
        if all.count >= sep.count { for i in 0...(all.count - sep.count) where Array(all[i..<(i + sep.count)]) == sep { head = Array(all[0..<i]); break } }
        let t = strip(head)
        return t.count <= 28 ? str(t) : str(rstrip(Array(t[0..<27]))) + "…"
    }

    // safe_filename
    static func safeFilename(_ name: String?, limit: Int = 120) -> String {
        var out = Scalars(), run = false
        for u in (name ?? "").unicodeScalars {
            let bad = u.value < 0x20 || "/\\:*?\"<>|".unicodeScalars.contains(u)
            if bad { if !run { out.append("_") }; run = true } else { out.append(u); run = false }
        }
        let s = strip(out) { $0 == " " || $0 == "." || $0 == "_" }
        return str(Array((s.isEmpty ? Array("未命名".unicodeScalars) : s).prefix(limit)))
    }

    // urllib.parse.quote(name)：字母、数字、_.-~ 和 / 不动，其余按 UTF-8 的字节写成 %XX
    static func quote(_ s: String) -> String {
        var out = ""
        for b in s.utf8 {
            let keep = (0x30...0x39).contains(b) || (0x41...0x5A).contains(b) || (0x61...0x7A).contains(b) || b == 0x5F || b == 0x2E || b == 0x2D || b == 0x7E || b == 0x2F
            out += keep ? String(UnicodeScalar(b)) : String(format: "%%%02X", b)
        }
        return out
    }

    // Notes._stamp：datetime.fromisoformat(iso).strftime("%m/%d %H:%M")；读不成日期时原样回传。
    // 照 Python 3.12 的 C 实现（_datetimemodule.c 的 datetime_fromisoformat）一步一步做，连它放过的怪写法也一样
    static func stamp(_ iso: Any?) -> String {
        guard let iso = iso as? String else { return "" }
        guard let (mo, d, h, mi) = fromISO(Array(iso.utf8)) else { return iso }
        return String(format: "%02d/%02d %02d:%02d", mo, d, h, mi)
    }
    private static func isLeap(_ y: Int) -> Bool { (y % 4 == 0 && y % 100 != 0) || y % 400 == 0 }
    private static func daysIn(_ y: Int, _ m: Int) -> Int { [31, isLeap(y) ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][m - 1] }
    private static func daysBeforeYear(_ y: Int) -> Int { let p = y - 1; return p * 365 + p / 4 - p / 100 + p / 400 }
    private static func fromISO(_ s: [UInt8]) -> (Int, Int, Int, Int)? {
        let len = s.count
        func at(_ i: Int) -> UInt8 { i >= 0 && i < len ? s[i] : 0 }                 // C 字符串：结尾之后是 NUL
        func digit(_ c: UInt8) -> Bool { c >= 0x30 && c <= 0x39 }
        func digits(_ p: inout Int, _ n: Int) -> Int? {
            var v = 0
            for _ in 0..<n { let c = at(p); guard digit(c) else { return nil }; v = v * 10 + Int(c - 0x30); p += 1 }
            return v
        }
        guard len >= 7 else { return nil }
        // _find_isoformat_datetime_separator
        var sep: Int
        if len == 7 { sep = 7 }
        else if at(4) == 0x2D {
            if at(5) == 0x57 {
                if len < 8 { return nil }
                if len > 8 && at(8) == 0x2D {
                    if len == 9 { return nil }
                    sep = (len > 10 && digit(at(10))) ? 8 : 10
                } else { sep = 8 }
            } else { sep = 10 }
        } else if at(4) == 0x57 {
            var idx = 7
            while idx < len, digit(at(idx)) { idx += 1 }
            sep = idx < 9 ? idx : (idx % 2 == 0 ? 7 : 8)
        } else { sep = 8 }
        // parse_isoformat_date
        var p = 0
        guard var year = digits(&p, 4) else { return nil }
        var month = 0, day = 0
        let usesSep = at(p) == 0x2D
        if usesSep { p += 1 }
        if at(p) == 0x57 {
            p += 1
            guard let week = digits(&p, 2) else { return nil }
            var wday = 1
            if p < sep {
                if usesSep { let c = at(p); p += 1; guard c == 0x2D else { return nil } }
                guard let x = digits(&p, 1) else { return nil }
                wday = x
            }
            // iso_to_ymd
            guard year >= 1, year <= 9999 else { return nil }
            let first = daysBeforeYear(year) + 1, firstWeekday = (first + 6) % 7
            if week <= 0 || week >= 53 { guard week == 53, firstWeekday == 3 || (firstWeekday == 2 && isLeap(year)) else { return nil } }
            guard wday > 0, wday < 8 else { return nil }
            var monday = first - firstWeekday
            if firstWeekday > 3 { monday += 7 }
            var ord = monday + (week - 1) * 7 + wday - 1
            var y = year - 1
            while y >= 1, daysBeforeYear(y) >= ord { y -= 1 }
            while daysBeforeYear(y + 1) < ord { y += 1 }
            ord -= daysBeforeYear(y)
            var m = 1
            if y >= 1 { while ord > daysIn(y, m) { ord -= daysIn(y, m); m += 1 } }
            year = y; month = m; day = ord
        } else {
            guard let m = digits(&p, 2) else { return nil }
            if usesSep { let c = at(p); p += 1; guard c == 0x2D else { return nil } }
            guard let d = digits(&p, 2) else { return nil }
            month = m; day = d
        }
        var hour = 0, minute = 0, second = 0, tzSeconds = 0, tzMicro = 0, hasTZ = false
        if len > sep {
            // 分隔是任意一个字符（按 UTF-8 的首字节算它占几个字节）
            p = sep
            let c0 = at(p)
            if c0 & 0x80 == 0 { p += 1 } else { switch c0 & 0xF0 { case 0xE0: p += 3; case 0xF0: p += 4; default: p += 2 } }
            // parse_hh_mm_ss_ff：回传 nil＝读不成；true＝后面还有东西；false＝正好读完
            func hms(_ start: Int, _ end: Int) -> (Int, Int, Int, Int, Bool)? {
                var q = start, vals = [0, 0, 0], hasSep = true, frac = false
                for i in 0..<3 {
                    guard let v = digits(&q, 2) else { return nil }
                    vals[i] = v
                    let c = at(q); q += 1
                    if i == 0 { hasSep = c == 0x3A }
                    if q >= end { return (vals[0], vals[1], vals[2], 0, c != 0) }
                    else if hasSep && c == 0x3A { continue }
                    else if c == 0x2E || c == 0x2C { frac = true; break }
                    else if !hasSep { q -= 1 }
                    else { return nil }
                }
                _ = frac
                let remains = end - q, n = remains >= 6 ? 6 : remains
                var us = 0
                if n > 0 { guard let v = digits(&q, n) else { return nil }; us = v * [100000, 10000, 1000, 100, 10, 1][n - 1] }
                while digit(at(q)) { q += 1 }
                return (vals[0], vals[1], vals[2], us, at(q) != 0)
            }
            let tEnd = len
            var tz = p
            repeat { let c = at(tz); if c == 0x5A || c == 0x2B || c == 0x2D { break }; tz += 1 } while tz < tEnd
            guard let t = hms(p, tz) else { return nil }
            hour = t.0; minute = t.1; second = t.2
            if tz >= tEnd { if t.4 { return nil } }
            else if at(tz) == 0x5A { guard at(tz + 1) == 0 else { return nil }; hasTZ = true }
            else {
                let sign = at(tz) == 0x2D ? -1 : 1
                guard let z = hms(tz + 1, tEnd), !z.4 else { return nil }
                tzSeconds = sign * (z.0 * 3600 + z.1 * 60 + z.2); tzMicro = sign * z.3; hasTZ = true
            }
        }
        if hasTZ {      // 时区要严格在正负 24 小时之内
            let total = tzSeconds * 1_000_000 + tzMicro
            guard abs(total) < 86400 * 1_000_000 else { return nil }
        }
        guard year >= 1, year <= 9999, month >= 1, month <= 12, day >= 1, day <= daysIn(year, month), hour < 24, minute < 60, second < 60 else { return nil }
        return (month, day, hour, minute)
    }

    static func localTime(_ format: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = .current; f.dateFormat = format
        return f.string(from: Date())
    }
    static func tokenHex(_ bytes: Int) -> String {
        var g = SystemRandomNumberGenerator()
        return (0..<bytes).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &g)) }.joined()
    }
    // Python 的真假：空值、空字符串、0 是假
    static func truthy(_ v: Any?) -> Bool {
        if JSONKind.isNull(v) { return false }
        if let s = v as? String { return !s.isEmpty }
        if let n = v as? Int64 { return n != 0 }
        if let n = v as? Double { return n != 0 }
        if let n = v as? NSNumber { return n.doubleValue != 0 }
        return true
    }
    static func orNull(_ v: Any?) -> Any { v ?? NSNull() }
}

// ---------- 笔记 ----------
// 每则属于一篇文档，锚定在句子上，分「我的」（me）和「AI」（ai）。id 在这里产生；删除是软删除，可以撤销
struct NotesStore: @unchecked Sendable {
    let app: CoreApp
    init(_ app: CoreApp) { self.app = app }
    var db: CoreDB { app.db }

    static func view(_ r: CoreDB.Row) -> [String: Any] {
        ["id": NotesPy.orNull(r["id"]), "doc_id": NotesPy.orNull(r["doc_id"]), "kind": NotesPy.orNull(r["kind"]), "text": NotesPy.orNull(r["text"]),
         "anchor": NotesPy.jload(r["anchor"]), "sec": NotesPy.orNull(r["sec"]), "model": NotesPy.orNull(r["model"]), "origin": NotesPy.jload(r["origin"]),
         "created_at": NotesPy.orNull(r["created_at"]), "deleted_at": NotesPy.orNull(r["deleted_at"])].mapValues { $0 is Data ? NSNull() : $0 }
    }

    func list(_ docID: String, deleted: Bool = false) throws -> [[String: Any]] {
        let cond = deleted ? "" : " AND deleted_at IS NULL"
        return try db.all("SELECT * FROM notes WHERE doc_id=?\(cond) ORDER BY created_at, id", [docID]).map(Self.view)
    }

    func add(_ docID: String, _ body: [String: Any]) throws -> [String: Any] {
        _ = try NotesPy.requireDoc(app, docID)
        // body.get("kind", "me")：没有这个键才用默认；键在而值是 null 时不合格
        let kind = try NotesPy.needEnum("kind", body["kind"] == nil ? "me" : body["kind"], ["me", "ai"])
        var pending: ApiError?
        let text = try NotesPy.needStr("text", body["text"], 200000, pending: &pending)
        let anchor = try NotesPy.anchorIn(body["anchor"], pending: &pending)
        let sec: String? = JSONKind.isNull(body["sec"]) ? nil : try NotesPy.needStr("sec", body["sec"], 300, allowEmpty: true, pending: &pending)
        let model: String? = JSONKind.isNull(body["model"]) ? (kind == "ai" ? "DeepSeek Flash" : nil) : try NotesPy.needStr("model", body["model"], 80, pending: &pending)
        if let pending { throw pending }
        let nid = "n_" + NotesPy.tokenHex(8)
        var marks: [String] = [], args: [Any?] = []
        func put(_ v: String?) { if let v { let b = NotesPy.bind(v); marks.append(b.sql); args.append(b.arg) } else { marks.append("?"); args.append(nil) } }
        put(nid); put(docID); put(kind); put(text); put(anchor); put(sec); put(model)
        let sql = "INSERT INTO notes(id, doc_id, kind, text, anchor, sec, model, origin, created_at, deleted_at) VALUES(\(marks.joined(separator: ",")),NULL,?,NULL)"
        // 同一处只留一份（D68）：查重和写入在同一笔交易里
        let b = (NotesPy.jload(anchor) as? [String: Any])?["b"]
        let found: [String: Any]? = try db.tx {
            let live = try list(docID).filter { Self.pyEq((($0["anchor"] as? [String: Any]) ?? [:])["b"], b) }
            func isHighlight(_ n: [String: Any]) -> Bool { (n["model"] as? String).map { NotesPy.same($0, "highlight") } ?? false }
            if let model, NotesPy.same(model, "highlight") {
                let want = Self.squeeze(text)
                var absorbed: [String] = []
                for n in live where isHighlight(n) {
                    let have = Self.squeeze(n["text"] as? String ?? "")
                    if !want.isEmpty, Self.contains(have, want) { return n }                    // 已经标过（一样的字，或落在一处更长的高亮里）
                    if !have.isEmpty, Self.contains(want, have), let id = n["id"] as? String { absorbed.append(id) }      // 新的把旧的整个盖住：旧的并进来
                }
                for old in absorbed { _ = try db.run("UPDATE notes SET deleted_at=? WHERE id=?", [CoreTime.nowISO(), old]) }
            } else {
                for n in live where !isHighlight(n) {
                    if let k = n["kind"] as? String, NotesPy.same(k, kind), NotesPy.same(NotesPy.strip(n["text"] as? String ?? ""), NotesPy.strip(text)) { return n }
                }
            }
            _ = try db.run(sql, args + [CoreTime.nowISO()])
            return nil
        }
        if var n = found { n["duplicate"] = true; return n }
        guard let row = try db.one("SELECT * FROM notes WHERE id=?", [nid]) else { throw ApiError(500, "服务器错误：笔记没有写进去") }
        return Self.view(row)
    }
    // re.sub(r"\s+", "", t or "")
    static func squeeze(_ t: String) -> [Unicode.Scalar] { t.unicodeScalars.filter { !NotesPy.isSpace($0) } }
    // needle in hay（按码位）
    static func contains(_ hay: [Unicode.Scalar], _ needle: [Unicode.Scalar]) -> Bool {
        if needle.isEmpty { return true }
        guard hay.count >= needle.count else { return false }
        for i in 0...(hay.count - needle.count) where hay[i] == needle[0] { if Array(hay[i..<(i + needle.count)]) == needle { return true } }
        return false
    }
    // Python 的 ==，只管锚点的段落编号会有的几种值
    static func pyEq(_ a: Any?, _ b: Any?) -> Bool {
        if JSONKind.isNull(a) || JSONKind.isNull(b) { return JSONKind.isNull(a) && JSONKind.isNull(b) }
        if let x = a as? NSNumber, let y = b as? NSNumber { return x.doubleValue == y.doubleValue }
        if let x = a as? String, let y = b as? String { return NotesPy.same(x, y) }
        return false
    }

    func require(_ nid: String, _ docID: String? = nil) throws -> CoreDB.Row {
        guard let r = try db.one("SELECT * FROM notes WHERE id=?", [nid]), docID == nil || r.str("doc_id") == docID else { throw ApiError(404, "找不到这则笔记", ["note_id": nid]) }
        return r
    }

    func delete(_ docID: String, _ nid: String) throws -> [String: Any] {
        let r = try require(nid, docID)
        if !NotesPy.truthy(r["deleted_at"]) { try db.tx { _ = try db.run("UPDATE notes SET deleted_at=? WHERE id=?", [CoreTime.nowISO(), nid]) } }
        return Self.view(try require(nid))
    }

    // 改笔记的内容（只有文字；锚点、种类不变）。已删除的不能改
    func edit(_ docID: String, _ nid: String, _ body: [String: Any]) throws -> [String: Any] {
        let r = try require(nid, docID)
        if NotesPy.truthy(r["deleted_at"]) { throw ApiError(409, "这则笔记已经删除") }
        var pending: ApiError?
        let b = NotesPy.bind(try NotesPy.needStr("text", body["text"], 200000, pending: &pending))
        if let pending { throw pending }
        try db.tx {
            _ = try db.run("UPDATE notes SET text=\(b.sql) WHERE id=?", [b.arg, nid])
            // 开着同步时，界面把载入这段文字时的版本 [t, 设备编号] 一并送回，用来判断写的人看过别台的哪一版
            try app.sync?.setBase("notes", nid, "text", PJ.from(body["base"]))
        }
        return Self.view(try require(nid))
    }

    func restore(_ docID: String, _ nid: String) throws -> [String: Any] {
        _ = try require(nid, docID)
        try db.tx { _ = try db.run("UPDATE notes SET deleted_at=NULL WHERE id=?", [nid]) }
        return Self.view(try require(nid))
    }

    // --- 导出 ---
    func noteMD(_ n: [String: Any], _ level: Int) -> String {
        let a = n["anchor"] as? [String: Any] ?? [:]
        let kind = n["kind"] as? String
        let parts = [n["sec"] as? String ?? "", kind == "ai" ? "AI · " + (n["model"] as? String ?? "") : "", NotesPy.stamp(n["created_at"])].filter { !$0.isEmpty }
        let head = parts.joined(separator: " · ")
        let quote = (a["s"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (a["t"] as? String) ?? ""
        var out = String(repeating: "#", count: level) + " " + (head.isEmpty ? "笔记" : head) + "\n\n"
        if !quote.isEmpty {
            var q = String.UnicodeScalarView()
            for u in quote.unicodeScalars { q.append(u); if u == "\n" { q.append(contentsOf: "> ".unicodeScalars) } }
            out += "> " + String(q) + "\n\n"
        }
        return out + NotesPy.strip(n["text"] as? String ?? "") + "\n\n"
    }

    func docMD(_ notes: [[String: Any]], _ level: Int) -> String {
        let mine = notes.filter { $0["kind"] as? String == "me" }, ai = notes.filter { $0["kind"] as? String == "ai" }
        let h = String(repeating: "#", count: level)
        var out = ""
        if !mine.isEmpty { out += "\(h) 我的笔记\n\n" + mine.map { noteMD($0, level + 1) }.joined() }
        if !ai.isEmpty { out += "\(h) AI 回答\n\n" + ai.map { noteMD($0, level + 1) }.joined() }
        return out
    }

    // 导出成 Markdown：每篇一节，分「我的笔记」和「AI 回答」。回传 (文件名, 内容)
    func export(_ scope: String) throws -> (String, String) {
        let today = NotesPy.localTime("yyyy-MM-dd HH:mm")
        func title(_ d: CoreDB.Row) -> String { d.str("title") ?? "None" }           // Python 的 f"{None}"
        func source(_ d: CoreDB.Row) -> String { d.str("path").flatMap { $0.isEmpty ? nil : $0 } ?? "导入的文字" }
        if !NotesPy.same(scope, "all") {
            let doc = try NotesPy.requireDoc(app, scope)
            let body = docMD(try list(doc.str("id") ?? scope), 2)
            let text = "# 阅读笔记：\(title(doc))\n\n来源：\(source(doc))\n导出时间：\(today)\n\n" + (body.isEmpty ? "（这篇没有笔记）\n" : body)
            return (NotesPy.safeFilename(doc.str("title")) + "_笔记.md", text)
        }
        var parts = ["# 文献阅读器 全部笔记\n\n导出时间：\(today)\n\n"]
        for doc in try db.all("SELECT * FROM docs WHERE id IN (SELECT DISTINCT doc_id FROM notes WHERE deleted_at IS NULL) ORDER BY title") {
            parts.append("## \(title(doc))\n\n来源：\(source(doc))\n\n" + docMD(try list(doc.str("id") ?? ""), 3))
        }
        return ("文献阅读器_全部笔记_\(NotesPy.localTime("yyyyMMdd")).md", parts.joined())
    }
}

// ---------- AI 对话 ----------
// 每篇文档自己的问 AI 对话（ask_turns）。清空是软删除（同一个 deleted_at），restore 撤销最近一次清空；读取一律排除已清空的。
// 写入一轮问答（add_round）属于 POST /ask，不在这一组
struct NotesAskStore: @unchecked Sendable {
    let app: CoreApp
    init(_ app: CoreApp) { self.app = app }
    var db: CoreDB { app.db }

    static func view(_ r: CoreDB.Row) -> [String: Any] {
        ["id": NotesPy.orNull(r["id"]), "doc_id": NotesPy.orNull(r["doc_id"]), "seq": NotesPy.orNull(r["seq"]), "role": NotesPy.orNull(r["role"]),
         "content": NotesPy.orNull(r["content"]), "prefix": NotesPy.orNull(r["prefix"]), "anchor": NotesPy.jload(r["anchor"]), "stopped": NotesPy.truthy(r["stopped"]),
         "usage": NotesPy.jload(r["usage"]), "origin": NotesPy.jload(r["origin"]), "sent": NotesPy.jload(r["sent"]),
         "created_at": NotesPy.orNull(r["created_at"]), "deleted_at": NotesPy.orNull(r["deleted_at"])].mapValues { $0 is Data ? NSNull() : $0 }
    }

    func turns(_ docID: String) throws -> [[String: Any]] {
        _ = try NotesPy.requireDoc(app, docID)
        return try db.all("SELECT * FROM ask_turns WHERE doc_id=? AND deleted_at IS NULL ORDER BY seq, id", [docID]).map(Self.view)
    }

    // db.event：最近记录的一笔事件。Python 另外把它写进 server.log、推给事件流的听众；内核里还没有这两样
    func event(_ kind: String, _ text: String) throws {
        let b = NotesPy.bind(text)
        try db.tx { _ = try db.run("INSERT INTO events(ts, kind, text) VALUES(?,?,\(b.sql))", [CoreTime.nowISO(), kind, b.arg]) }
    }

    // 清空这篇的对话。回传 (笔数, 清空时间；一笔都没有时是 nil)
    func clear(_ docID: String) throws -> (Int, String?) {
        let doc = try NotesPy.requireDoc(app, docID)
        let at = CoreTime.nowISO()
        let n = try db.tx { try db.run("UPDATE ask_turns SET deleted_at=? WHERE doc_id=? AND deleted_at IS NULL", [at, docID]) }
        if n > 0 { try event("ask", "清空「\(NotesPy.shortTitle(doc["title"]))」的对话（\(n) 则）") }
        return (n, n > 0 ? at : nil)
    }

    // 撤销这篇最近一次清空的对话。回传撤销的笔数
    func restore(_ docID: String) throws -> Int {
        let doc = try NotesPy.requireDoc(app, docID)
        let n: Int = try db.tx {
            let at = try db.val("SELECT MAX(deleted_at) FROM ask_turns WHERE doc_id=?", [docID])
            guard NotesPy.truthy(at) else { return 0 }
            return try db.run("UPDATE ask_turns SET deleted_at=NULL WHERE doc_id=? AND deleted_at=?", [docID, at])
        }
        if n > 0 { try event("ask", "撤销「\(NotesPy.shortTitle(doc["title"]))」的对话（\(n) 则）") }
        return n
    }
}

// ---------- 问 AI 分页需要的设置（ask_info；GET docs/{id}/ask 一并回传，不含密钥） ----------
enum NotesAskInfo {
    static let defaultModel = "deepseek-flash", defaultMaxTokens = 8000, defaultContextTokens = 1_000_000
    static let rounds = 12, safetyTokens = 2000, fixedTokens = 200
    static let labels = ["deepseek-flash": "DeepSeek Flash", "deepseek-v4-pro": "DeepSeek V4 Pro"]

    // est_tokens：中文字约 0.6 token、其他字符约 0.3 token，向上取整
    static func estTokens(_ text: String) -> Int {
        var cjk = 0, all = 0
        for u in text.unicodeScalars {
            all += 1
            if (0x3040...0x30FF).contains(u.value) || (0x3400...0x9FFF).contains(u.value) || (0xF900...0xFAFF).contains(u.value) { cjk += 1 }
        }
        return (cjk * 6 + (all - cjk) * 3 + 9) / 10
    }
    // max(1, int(cfg.get(key) or 默认))
    static func int(_ v: Any?, _ fallback: Int) -> Int {
        var n = fallback
        if let x = v as? NSNumber { if x.doubleValue != 0 { n = CFNumberIsFloatType(x) ? Int(x.doubleValue) : x.intValue } }
        else if let s = v as? String, let i = Int(NotesPy.strip(s)) { n = i }
        return max(1, n)
    }

    // 钥匙圈里有没有 DeepSeek 的密钥。只问这一项在不在，不读密钥本身（Python 是读出来看是不是空的；结果在进程里记住，这里也一样）
    private static let lock = NSLock()
    // 检查程序在进程开头填上它，之后不会去问钥匙圈
    static var known: Bool?
    static func configured() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let k = known { return k }
        if let fake = devAnswer() { return fake }
        #if os(iOS)
        return APIKeyStore.hasStoredKey()
        #else
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: "deepseek", kSecAttrService as String: LLMKeychain.service,
                                kSecMatchLimit as String: kSecMatchLimitOne, kSecReturnAttributes as String: true]
        var out: CFTypeRef?
        let found = SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess
        known = found
        return found
        #endif
    }
    // 开发实例没有放行付费调用时，内建的 DeepSeek 反正连不出去：不问钥匙圈，照替身引擎答（用替身 DeepSeek 算已设置，与 LLMRegistry.configured 相同）。
    // 自检与检查程序都是这种实例，结果因此不随这台机器的钥匙圈变。放行了付费调用的开发实例要用真的密钥，照常问
    private static func devAnswer() -> Bool? {
        if PreviewServices.runningNext { return nil }  // 仅查询凭据是否存在，不发送网络请求
        let env = ProcessInfo.processInfo.environment
        guard SettingsRuntime.dev || env["READER_DEV"] == "1" || env["TWIN_SELF"] != nil, !PreviewServices.allowed else { return nil }
        return (env["TWIN_FAKE_ENGINES"] ?? env["READER_FAKE_ENGINES"] ?? "").split(separator: ",").contains("deepseek")
    }
    // 密钥换了（POST keys）：忘掉记住的结果，下一次重新问钥匙圈
    static func forget() { lock.lock(); known = nil; lock.unlock() }

    static func info(_ cfg: [String: Any], dev: Bool) -> [String: Any] {
        let model = (cfg["ask_model"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? defaultModel
        // paid_allowed()：开发实例默认不准付费调用。Python 的替身 DeepSeek（--fake-engine deepseek）会让 configured、paid_allowed 都是真；内核没有替身引擎
        let paid = !dev || PreviewServices.allowed
        return ["model": model, "label": labels[model] ?? model, "context_tokens": int(cfg["ask_context_tokens"], defaultContextTokens),
                "max_tokens": int(cfg["ask_max_tokens"], defaultMaxTokens), "rounds": rounds, "safety_tokens": safetyTokens,
                "system_tokens": estTokens(NotesAskSystem.text) + fixedTokens, "configured": configured(), "paid_allowed": paid,
                // 工具在界面上的名字（D66，照 Python 的 ASK_TOOL_LABELS）
                "tool_labels": AskToolDefs.labels]
    }
}
