import Foundation

// 偏好、旗标、用量、设置 › 数据
// 照 v2dev/tts_server.py：class Prefs、class Usage、r_flags／r_flag_put、r_usage、r_prefs_get／r_prefs_patch、App.settings_info。

// Python 的 RUNTIME["dev"]（命令行 --dev）。CoreApp 现在没有这个量，先放在这里：
// 环境变量 READER_CORE_DEV=1，或者在双副本比对里（TWIN_BASE 有值；那边的 Python 一律带 --dev 启动）算开发实例。
public enum SettingsRuntime {
    private static let lock = NSLock()
    private static var _dev: Bool = {
        let env = ProcessInfo.processInfo.environment
        return env["READER_CORE_DEV"] == "1" || env["TWIN_BASE"] != nil
    }()
    public static var dev: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _dev }
        set { lock.lock(); _dev = newValue; lock.unlock() }
    }
}

// ---------- Python 行为的小工具 ----------
enum SettingsPy {
    // str.isspace()／str.strip() 认的空白
    static func isSpace(_ u: Unicode.Scalar) -> Bool { u.properties.isWhitespace || (0x1c...0x1f).contains(u.value) }
    static func strip(_ s: String) -> String {
        var a = Array(s.unicodeScalars)
        while let f = a.first, isSpace(f) { a.removeFirst() }
        while let l = a.last, isSpace(l) { a.removeLast() }
        var out = String.UnicodeScalarView(); out.append(contentsOf: a)
        return String(out)
    }
    static func isDecimalDigit(_ u: Unicode.Scalar) -> Bool { u.properties.generalCategory == .decimalNumber }

    // int(文字)：前后空白、正负号、数字之间的单个底线、各种文字的十进制数字。不合格回 nil；太大时回一个很大的数
    static func int(_ s: String) -> Int? {
        var a = Array(strip(s).unicodeScalars)
        var neg = false
        if let f = a.first, f == "+" || f == "-" { neg = f == "-"; a.removeFirst() }
        guard !a.isEmpty else { return nil }
        var n = 0, prevDigit = false
        for u in a {
            if u == "_" { guard prevDigit else { return nil }; prevDigit = false; continue }
            guard isDecimalDigit(u), let d = u.properties.numericValue else { return nil }
            let (m, o1) = n.multipliedReportingOverflow(by: 10)
            let (p, o2) = m.addingReportingOverflow(Int(d))
            n = (o1 || o2) ? Int.max / 2 : p
            prevDigit = true
        }
        guard prevDigit else { return nil }
        return neg ? -n : n
    }

    // repr(float)：两边都是最短而能读回原值的写法，改用指数的界线在这里用到的范围内相同
    static func floatText(_ d: Double) -> String {
        if d.isNaN { return "nan" }
        if d.isInfinite { return d < 0 ? "-inf" : "inf" }
        return d.description
    }
    // round(x, 2)：按这个数真正的二进制值四舍六入（printf 也是这样）
    static func round2(_ d: Double) -> Double { Double(String(format: "%.2f", d)) ?? d }

    // json.dumps(文字, ensure_ascii=False)
    static func jsonString(_ s: String) -> String {
        var out = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0c}": out += "\\f"
            default:
                if u.value < 0x20 { out += String(format: "\\u%04x", u.value) } else { out.unicodeScalars.append(u) }
            }
        }
        return out + "\""
    }

    // 请求内容里数字的原文。Python 的 json.loads：有小数点或指数的是 float，其余是 int
    enum Num {
        case int(String)        // str(int) 的写法
        case float(Double)
        var double: Double { switch self { case .int(let t): return Double(t) ?? .infinity; case .float(let d): return d } }
        var text: String { switch self { case .int(let t): return t; case .float(let d): return SettingsPy.floatText(d) } }
        init?(literal: String) {
            guard let f = literal.unicodeScalars.first, f == "-" || ("0"..."9").contains(f) else { return nil }
            if literal.contains(where: { $0 == "." || $0 == "e" || $0 == "E" }) {
                guard let d = Double(literal) else { return nil }
                self = .float(d)
            } else {
                var t = literal
                if t.hasPrefix("-"), t.dropFirst().allSatisfy({ $0 == "0" }) { t = "0" }
                self = .int(t)
            }
        }
        init?(number v: Any?) {
            guard let n = v as? NSNumber, !JSONKind.isBool(n) else { return nil }
            if CFNumberIsFloatType(n) { self = .float(n.doubleValue) } else { self = .int(n.stringValue) }
        }
    }

    // str(v)，用在给人看的话里。清单和对象在 Python 那里走不到这一步（见 hashable）
    static func str(_ v: Any?, raw: String? = nil) -> String {
        if JSONKind.isNull(v) { return "None" }
        if let s = v as? String { return s }
        if JSONKind.isBool(v) { return (v as? NSNumber)?.boolValue == true ? "True" : "False" }
        if let r = raw, let n = Num(literal: r) { return n.text }
        if let n = Num(number: v) { return n.text }
        return "\(v ?? "None")"
    }
    // 「v in 集合」：清单和对象不能算哈希，Python 抛 TypeError，服务回 500
    static func hashable(_ v: Any?) throws {
        if v is [Any] { throw ApiError(500, "服务器错误：unhashable type: 'list'") }
        if v is [String: Any] { throw ApiError(500, "服务器错误：unhashable type: 'dict'") }
    }

    // 请求内容最外层对象的键（照出现的先后；重复的键留在第一次出现的位置）和每个值的原文（取最后一次的）
    static func topLevel(_ body: Data?) -> (keys: [String], raw: [String: String])? {
        guard let body, !body.isEmpty else { return ([], [:]) }
        let b = [UInt8](body)
        var i = 0
        func ws() { while i < b.count, b[i] == 0x20 || b[i] == 0x09 || b[i] == 0x0a || b[i] == 0x0d { i += 1 } }
        func skipString() -> Bool {      // b[i] 是开头的引号；结束时 i 在结尾引号之后
            i += 1
            while i < b.count, b[i] != 0x22 { i += b[i] == 0x5c ? 2 : 1 }
            guard i < b.count else { return false }
            i += 1; return true
        }
        ws()
        guard i < b.count, b[i] == 0x7b else { return nil }
        i += 1
        var keys: [String] = [], raw: [String: String] = [:]
        while true {
            ws()
            guard i < b.count else { return nil }
            if b[i] == 0x7d { break }
            guard b[i] == 0x22 else { return nil }
            let k0 = i
            guard skipString() else { return nil }
            guard let key = (try? JSONSerialization.jsonObject(with: Data(b[k0..<i]), options: [.fragmentsAllowed])) as? String else { return nil }
            ws()
            guard i < b.count, b[i] == 0x3a else { return nil }
            i += 1; ws()
            let v0 = i
            var depth = 0
            scan: while i < b.count {
                switch b[i] {
                case 0x22: guard skipString() else { return nil }; continue scan
                case 0x7b, 0x5b: depth += 1
                case 0x7d, 0x5d: if depth == 0 { break scan }; depth -= 1
                case 0x2c: if depth == 0 { break scan }
                default: break
                }
                i += 1
            }
            guard i < b.count else { return nil }
            if !keys.contains(key) { keys.append(key) }
            raw[key] = strip(String(decoding: b[v0..<i], as: UTF8.self))
            if b[i] == 0x2c { i += 1 }
        }
        return (keys, raw)
    }

    // ----- 路径：norm_path = NFC(os.path.realpath(os.path.expanduser(p)))，照 Python 3.12 的 posixpath，按字节做 -----
    typealias Bytes = [UInt8]
    static let slash: UInt8 = 0x2f
    static func join(_ a: Bytes, _ parts: Bytes...) -> Bytes {
        var path = a
        for b in parts {
            if b.first == slash { path = b } else if path.isEmpty || path.last == slash { path += b } else { path += [slash] + b }
        }
        return path
    }
    static func split(_ p: Bytes) -> (Bytes, Bytes) {
        let i = (p.lastIndex(of: slash) ?? -1) + 1
        var head = Bytes(p[..<i]); let tail = Bytes(p[i...])
        if !head.isEmpty, head.contains(where: { $0 != slash }) { while head.last == slash { head.removeLast() } }
        return (head, tail)
    }
    static func normpath(_ path: Bytes) -> Bytes {
        if path.isEmpty { return [0x2e] }
        var initial = 0
        if path.first == slash { initial = (path.count >= 2 && path[1] == slash && !(path.count >= 3 && path[2] == slash)) ? 2 : 1 }
        var comps: [Bytes] = []
        for c in path.split(separator: slash, omittingEmptySubsequences: true).map(Bytes.init) {
            if c == [0x2e] { continue }
            if c != [0x2e, 0x2e] || (initial == 0 && comps.isEmpty) || (comps.last.map { $0 == [0x2e, 0x2e] } ?? false) { comps.append(c) }
            else if !comps.isEmpty { comps.removeLast() }
        }
        var out = Bytes(repeating: slash, count: initial) + Bytes(comps.joined(separator: [slash]))
        if out.isEmpty { out = [0x2e] }
        return out
    }
    static func home() -> Bytes {
        if let h = ProcessInfo.processInfo.environment["HOME"] { return Bytes(h.utf8) }
        if let pw = getpwuid(getuid()), let d = pw.pointee.pw_dir { return Bytes(String(cString: d).utf8) }
        return Bytes(NSHomeDirectory().utf8)
    }
    static func expanduser(_ path: Bytes) -> Bytes {
        guard path.first == 0x7e else { return path }
        let i = path.dropFirst().firstIndex(of: slash) ?? path.count
        var userhome: Bytes
        if i == 1 { userhome = home() }
        else {
            guard let name = String(bytes: path[1..<i], encoding: .utf8), let pw = getpwnam(name), let d = pw.pointee.pw_dir else { return path }
            userhome = Bytes(String(cString: d).utf8)
        }
        while userhome.last == slash { userhome.removeLast() }
        let out = userhome + path[i...]
        return out.isEmpty ? [slash] : out
    }
    private static func isLink(_ p: Bytes) -> Bool {
        var st = stat()
        return (p + [0]).withUnsafeBufferPointer { $0.withMemoryRebound(to: CChar.self) { lstat($0.baseAddress!, &st) } } == 0 && (st.st_mode & S_IFMT) == S_IFLNK
    }
    private static func readLink(_ p: Bytes) -> Bytes? {
        var buf = [UInt8](repeating: 0, count: Int(PATH_MAX) * 4)
        let n = (p + [0]).withUnsafeBufferPointer { src in
            src.withMemoryRebound(to: CChar.self) { s in buf.withUnsafeMutableBytes { readlink(s.baseAddress!, $0.baseAddress!.assumingMemoryBound(to: CChar.self), $0.count) } }
        }
        return n < 0 ? nil : Bytes(buf[..<n])
    }
    private static func joinRealpath(_ start: Bytes, _ restIn: Bytes, _ seen: inout [Bytes: Bytes?]) -> (Bytes, Bool) {
        var path = start, rest = restIn
        if rest.first == slash { rest.removeFirst(); path = [slash] }
        while !rest.isEmpty {
            var name: Bytes
            if let k = rest.firstIndex(of: slash) { name = Bytes(rest[..<k]); rest = Bytes(rest[(k + 1)...]) } else { name = rest; rest = [] }
            if name.isEmpty || name == [0x2e] { continue }
            if name == [0x2e, 0x2e] {
                if !path.isEmpty {
                    (path, name) = split(path)
                    if name == [0x2e, 0x2e] { path = join(path, [0x2e, 0x2e], [0x2e, 0x2e]) }
                } else { path = [0x2e, 0x2e] }
                continue
            }
            let newpath = join(path, name)
            guard isLink(newpath) else { path = newpath; continue }
            if let known = seen[newpath] {
                if let k = known { path = k; continue }
                return (join(newpath, rest), false)
            }
            seen[newpath] = .some(nil)
            guard let target = readLink(newpath) else { path = newpath; continue }
            let (p, ok) = joinRealpath(path, target, &seen)
            path = p
            if !ok { return (join(path, rest), false) }
            seen[newpath] = .some(path)
        }
        return (path, true)
    }
    static func realpath(_ p: Bytes) -> Bytes {
        var seen: [Bytes: Bytes?] = [:]
        var (path, _) = joinRealpath([], p, &seen)
        if path.first != slash { path = join(Bytes(FileManager.default.currentDirectoryPath.utf8), path) }
        return normpath(path)
    }
    static func normPath(_ p: String) -> String {
        String(decoding: realpath(expanduser(Bytes(p.utf8))), as: UTF8.self).precomposedStringWithCanonicalMapping
    }
}

// ---------- 偏好（class Prefs）----------
struct SettingsPrefs {
    let app: CoreApp
    var db: CoreDB { app.db }

    static let apiReadonly: [String: String] = [
        "library_folders": "请用 /library/folders 修改",
        "rules": "朗读规则要连同新的朗读稿一起切换，请用 POST /scripts/apply",
    ]
    static let seeded = ["library_folders"]
    static let prepareModes = ["full", "ahead"]
    static let langModes = ["all", "zh", "en"]
    static let boolKeys: Set<String> = ["autoplay", "production_paused", "exit_stop_rog", "notify_done", "synth_on_play", "auto_summary", "ask_tools", "ask_web", "ask_write"]
    static let priceKeys: Set<String> = ["price_in", "price_hit", "price_out", "price_tts", "price_ocr"]
    static let priceMax = 100000

    // rog_on(cfg)：配置文件的 rog_enabled；没写时开发实例算打开
    var rogOn: Bool {
        let v = app.config["rog_enabled"]
        if JSONKind.isNull(v) { return SettingsRuntime.dev && !PreviewServices.nextBundle }
        if let n = v as? NSNumber { return n.doubleValue != 0 }
        if let s = v as? String { return !s.isEmpty }
        if let a = v as? [Any] { return !a.isEmpty }
        if let o = v as? [String: Any] { return !o.isEmpty }
        return true
    }
    func familySources(_ fam: String) -> [String] { fam == "plus" ? ["cloud"] : (rogOn ? ["rog", "mac"] : ["mac"]) }
    // voice_family：不认得的声音回 nil
    func voiceFamily(_ v: Any?) throws -> String? {
        try SettingsPy.hashable(v)
        return SpeechCatalog.voiceFamily(app, v as? String)
    }

    func defaults() -> [String: Any] {
        let dev = SettingsRuntime.dev && !PreviewServices.nextBundle
        let dirs = (app.config["library_dirs"] as? [Any]) ?? []
        return [
            "library_folders": dirs.map { SettingsPy.normPath(($0 as? String) ?? SettingsPy.str($0)) },
            "new_voice": dev ? "qwen3:serena" : "plus:" + SpeechCatalog.service(app).defaultVoice,
            "new_source": dev ? "mac" : "cloud",
            "new_prepare": dev ? "full" : "ahead",
            "new_lang": "all",
            "rules": ["skipMode": "cite", "skipUrls": true, "figMode": "note", "skipMeta": true, "skipRefs": true] as [String: Any],
            "autoplay": true,
            "rate": 1.0,
            "production_paused": false,
            "synth_on_play": true,
            "exit_stop_rog": false,
            "rog_hours": NSNull(),
            "notify_done": false,
            "import_dir": NSNull(),
            "auto_summary": false,
            "ask_tools": true, "ask_web": true, "ask_write": true,      // 问 AI 的工具（D66）
            "price_in": NSNull(), "price_hit": NSNull(), "price_out": NSNull(), "price_tts": NSNull(),
        ]
    }

    // _jload：空值、不是文字、解析不了的都是 None
    static func jload(_ v: Any?) -> Any {
        guard let s = v as? String, let o = try? JSONSerialization.jsonObject(with: Data(s.utf8), options: [.fragmentsAllowed]) else { return NSNull() }
        return o
    }
    func stored() throws -> [String: Any] {
        var out: [String: Any] = [:]
        for r in try db.all("SELECT key, value FROM prefs") { if let k = r.str("key") { out[k] = Self.jload(r["value"]) } }
        return out
    }
    func all() throws -> [String: Any] {
        var d = defaults()
        // OCR 费率只在用户设过后返回。未设时用 Mac 显示的参考价，不改变旧版偏好。
        for (k, v) in try stored() where d[k] != nil || Self.priceKeys.contains(k) { d[k] = v }
        return d
    }
    func explicit(_ key: String) throws -> Bool { try db.val("SELECT 1 FROM prefs WHERE key=?", [key]) != nil }
    func explicitList() throws -> [String] {
        try stored().keys.sorted { $0.unicodeScalars.lexicographicallyPrecedes($1.unicodeScalars) }
    }

    // 第一次启动时把 SEEDED 的键从配置文件带入 prefs；已经有值就不动
    func seed() throws {
        let missing = try Self.seeded.filter { try !explicit($0) }
        guard !missing.isEmpty else { return }
        let d = defaults()
        try db.tx {
            for k in missing {
                let list = (d[k] as? [String]) ?? []
                try db.run("INSERT OR IGNORE INTO prefs(key, value) VALUES(?,?)", [k, "[" + list.map(SettingsPy.jsonString).joined(separator: ",") + "]"])
            }
        }
    }

    static func needEnum(_ key: String, _ v: Any?, _ options: [String]) throws -> String {
        guard let s = v as? String, options.contains(s) else { throw ApiError(400, "\(key) 只能是 \(options.joined(separator: " / "))") }
        return s
    }

    // _validate：回传要写进 prefs.value 的文字（_jdump 的结果；nil＝空值）
    func validate(_ key: String, _ v: Any?, raw: String?) throws -> String? {
        if key == "new_voice" {
            try SettingsPy.hashable(v)
            guard let s = v as? String, SpeechCatalog.voiceFamily(app, s) != nil else { throw ApiError(400, "不认得的声音：\(SettingsPy.str(v, raw: raw))") }
            return SettingsPy.jsonString(s)
        }
        if key == "new_source" { return SettingsPy.jsonString(try Self.needEnum(key, v, CoreDocs.sources)) }
        if key == "new_prepare" { return SettingsPy.jsonString(try Self.needEnum(key, v, Self.prepareModes)) }
        if key == "new_lang" { return SettingsPy.jsonString(try Self.needEnum(key, v, Self.langModes)) }
        if Self.boolKeys.contains(key) {
            guard JSONKind.isBool(v), let n = v as? NSNumber else { throw ApiError(400, "\(key) 必须是 true 或 false") }
            return n.boolValue ? "true" : "false"
        }
        if Self.priceKeys.contains(key) {
            if JSONKind.isNull(v) { return nil }
            guard !JSONKind.isBool(v), let n = raw.flatMap(SettingsPy.Num.init(literal:)) ?? SettingsPy.Num(number: v), !n.double.isNaN, n.double >= 0, n.double <= Double(Self.priceMax) else {
                throw ApiError(400, "\(key) 必须是 0 到 \(Self.priceMax) 之间的数字，或 null")
            }
            return n.text
        }
        if key == "import_dir" {
            if JSONKind.isNull(v) { return nil }
            guard let s = v as? String, !SettingsPy.strip(s).isEmpty else { throw ApiError(400, "import_dir 必须是文件夹路径或 null") }
            return SettingsPy.jsonString(SettingsPy.normPath(s))
        }
        if key == "rog_hours" {
            if JSONKind.isNull(v) { return nil }
            // ([01]\d|2[0-3]):[0-5]\d；Python 的 \d 认各种文字的十进制数字
            func hm(_ x: Any?) -> String? {
                guard let s = x as? String else { return nil }
                let u = Array(s.unicodeScalars)
                guard u.count == 5, u[2] == ":", ("0"..."5").contains(u[3]), SettingsPy.isDecimalDigit(u[4]) else { return nil }
                guard ((u[0] == "0" || u[0] == "1") && SettingsPy.isDecimalDigit(u[1])) || (u[0] == "2" && ("0"..."3").contains(u[1])) else { return nil }
                return s
            }
            guard let o = v as? [String: Any], Set(o.keys) == ["from", "to"], let f = hm(o["from"]), let t = hm(o["to"]) else {
                throw ApiError(400, "rog_hours 必须是 null 或 {from: 'HH:MM', to: 'HH:MM'}")
            }
            return "{\"from\":" + SettingsPy.jsonString(f) + ",\"to\":" + SettingsPy.jsonString(t) + "}"
        }
        if key == "rate" {
            guard !JSONKind.isBool(v), let n = raw.flatMap(SettingsPy.Num.init(literal:)) ?? SettingsPy.Num(number: v), n.double >= 0.5, n.double <= 3.0 else {
                throw ApiError(400, "rate 必须是 0.5 到 3.0 之间的数字")
            }
            return SettingsPy.floatText(SettingsPy.round2(n.double))
        }
        // library_folders、rules：接口这条路在这之前就拒绝了（API_READONLY），走不到 Python 里它们的验证
        throw ApiError(400, "没有这个偏好：\(key)")
    }

    // set_many(values, api=True)
    func setMany(_ values: [String: Any], order: [String], raw: [String: String]) throws -> [String: Any] {
        let known = defaults()
        let bad = order.filter { known[$0] == nil && !Self.priceKeys.contains($0) }
        if !bad.isEmpty { throw ApiError(400, "没有这个偏好：\(bad.joined(separator: ", "))") }
        let ro = order.filter { Self.apiReadonly[$0] != nil }
        if !ro.isEmpty { throw ApiError(400, ro.map { "\($0) \(Self.apiReadonly[$0]!)" }.joined(separator: "；")) }
        try db.tx {
            let cur = try all()
            var out: [(String, String?)] = []
            var merged = cur
            for k in order {
                let text = try validate(k, values[k], raw: raw[k])
                out.append((k, text))
                merged[k] = Self.jload(text)
            }
            if let fam = try voiceFamily(merged["new_voice"]) {
                let src = merged["new_source"]
                if !familySources(fam).contains(where: { $0 == (src as? String) }) {
                    try SettingsPy.hashable(src)      // SOURCE_NAME[清单或对象]：TypeError
                    guard let name = (src as? String).flatMap({ CoreDocs.shared(app).sourceLabel($0) }) else {
                        // SOURCE_NAME[不认得的来源]：KeyError，服务回 500，话是这个键的 repr
                        let shown = (src as? String).map { "'\($0)'" } ?? SettingsPy.str(src)
                        throw ApiError(500, "服务器错误：\(shown)")
                    }
                    throw ApiError(400, "新文档默认的声音和来源不兼容：\(SettingsPy.str(merged["new_voice"])) · \(name)")
                }
            }
            for (k, text) in out {
                try db.run("INSERT INTO prefs(key, value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", [k, text])
            }
        }
        return try all()
    }
}

// ---------- 用量（class Usage）----------
struct SettingsUsage {
    let db: CoreDB
    /// 开着同步时：合计加上别的设备的，另给一份按设备分列的（条文 5.6）
    var sync: CoreSync? = nil
    static let kinds = ["cloud_chars", "ds_in", "ds_hit", "ds_out"]
    static let monthsMax = 6
    static let ocrPages = "ds_ocr_pages"

    // https://api-docs.deepseek.com/zh-cn/guides/ocr/ 按成功识别的 page_count 计费。
    // HTTP 200 也可能是错误。识别成功但后续校对未通过的页，仍是一次真实用量。
    @discardableResult
    func recordOCR(_ response: [String: Any], provider: String, simulated: Bool) -> ReaderPDFUsage? {
        if provider == "deepseek" {
            guard !simulated, JSONKind.isNull(response["error"]),
                  !JSONKind.isBool(response["page_count"]),
                  let pages = response["page_count"] as? Int, (1...1000).contains(pages) else { return nil }
            LLMUsage.add(db, Self.ocrPages, pages)
            return .init(service: provider, ocrPages: pages)
        } else if let u = response["usage"] as? [String: Any] {
            let event = ReaderPDFUsage(service: provider, input: u["prompt_tokens"] as? Int ?? 0,
                                       cached: u["prompt_cache_hit_tokens"] as? Int ?? 0, output: u["completion_tokens"] as? Int ?? 0)
            LLMUsage.add(db, provider: provider, prompt: event.input, cached: event.cached, completion: event.output)
            return event
        }
        return nil
    }

    func month(_ m: String) throws -> [String: Any] {
        var out: [String: Any] = ["month": m]
        var others: [String: [String: Any]] = [:]
        for k in Self.kinds { out[k] = 0 }
        var rows = try db.all("SELECT kind, SUM(amount) AS n FROM usage WHERE day LIKE ? GROUP BY kind", [m + "-%"])
        if let sync { rows = try sync.usageRows(m, rows); out["devices"] = try sync.usageByDevice(m) }
        for r in rows {
            guard let k = r.str("kind") else { continue }
            if Self.kinds.contains(k) || k == Self.ocrPages { out[k] = r["n"] ?? NSNull(); continue }
            // 其他服务商的用量：模型的是 llm:<id>:in／hit／out，语音的字数是 tts:<id>:chars（放在 tts_chars，有这种用量才有这个键）
            let parts = k.split(separator: ":").map(String.init)
            guard parts.count == 3 else { continue }
            let field = parts[0] == "llm" && ["in", "hit", "out"].contains(parts[2]) ? parts[2] : parts[0] == "tts" && parts[2] == "chars" ? "tts_chars" : nil
            if let field {
                var one = others[parts[1]] ?? ["in": 0, "hit": 0, "out": 0]
                one[field] = r["n"] ?? NSNull()
                others[parts[1]] = one
            }
        }
        out["providers"] = others
        return out
    }
    // 最近 n 个月（含本月，新的在前）
    func months(_ n: Int) throws -> [[String: Any]] {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = .current
        let c = cal.dateComponents([.year, .month], from: Date())
        var y = c.year ?? 1970, mo = c.month ?? 1
        var out: [[String: Any]] = []
        for _ in 0..<n {
            out.append(try month(String(format: "%04d-%02d", y, mo)))
            if mo > 1 { mo -= 1 } else { y -= 1; mo = 12 }
        }
        return out
    }
}

public extension CoreRoutes {
    static let flagColors = ["red", "orange", "yellow", "green", "blue", "purple", "gray"]
    static let backupKeep = 14

    // 路径里的旗标键：(?:paper|doc):[A-Za-z0-9_.\-]{1,160}
    internal static func flagKeyOK(_ key: String) -> Bool {
        let u = Array(key.unicodeScalars)
        guard let colon = u.firstIndex(of: ":") else { return false }
        let head = String(String.UnicodeScalarView(u[..<colon]))
        guard head == "paper" || head == "doc" else { return false }
        let tail = u[(colon + 1)...]
        return (1...160).contains(tail.count) && tail.allSatisfy { $0.isASCII && (($0.properties.isAlphabetic) || ("0"..."9").contains($0) || $0 == "_" || $0 == "." || $0 == "-") }
    }

    static func registerSettings(_ b: LocalBackend, _ app: CoreApp) {
        let prefs = SettingsPrefs(app: app)
        try? prefs.seed()                 // Prefs.__init__ 里的 seed()

        // ----- 旗标 -----
        b.register("GET", "flags") { _, _ in
            var flags: [String: String] = [:]
            for r in try app.db.all("SELECT key, color FROM flags") { if let k = r.str("key"), let c = r.str("color") { flags[k] = c } }
            return .json(200, ["flags": flags, "colors": flagColors])
        }
        b.register("PUT", "flags/{key}") { req, args in
            guard let key = args["key"], flagKeyOK(key) else { throw ApiError(404, "没有这个端点") }
            let color = try req.jsonObject()["color"]
            if JSONKind.isNull(color) {
                try app.db.tx { try app.db.run("DELETE FROM flags WHERE key=?", [key]) }
                return .json(200, ["key": key, "color": NSNull()])
            }
            guard let c = color as? String, flagColors.contains(c) else { throw ApiError(400, "color 只能是 " + flagColors.joined(separator: "、") + " 或 null") }
            try app.db.tx {
                try app.db.run("INSERT INTO flags(key, color, updated_at) VALUES(?,?,?) ON CONFLICT(key) DO UPDATE SET color=excluded.color, updated_at=excluded.updated_at",
                               [key, c, CoreTime.nowISO()])
            }
            return .json(200, ["key": key, "color": c])
        }

        // ----- 一次给很多篇标旗标、等级（A10），并且能退回（A15） -----
        // body：{"flags": {键: 颜色或 null}, "ratings": {键: 1、2、3 或 null}}，两样都可以不给。整批在一笔交易里写，有一个不合格就全都不写。
        // 回 before：这些键在写之前的值（同样的写法）。把 before 原样再发一次，就是退回。
        b.register("POST", "marks/batch") { req, _ in
            let body = try req.jsonObject()
            let fl = body["flags"] as? [String: Any] ?? [:], ra = body["ratings"] as? [String: Any] ?? [:]
            guard fl.count + ra.count <= 5000 else { throw ApiError(400, "一次最多 5000 项") }
            var flags: [(String, String?)] = [], ratings: [(String, Int?)] = []
            for (k, v) in fl {
                guard flagKeyOK(k) else { throw ApiError(400, "键的写法不对：" + k) }
                if JSONKind.isNull(v) { flags.append((k, nil)) }
                else if let c = v as? String, flagColors.contains(c) { flags.append((k, c)) }
                else { throw ApiError(400, "color 只能是 " + flagColors.joined(separator: "、") + " 或 null") }
            }
            for (k, v) in ra {
                guard flagKeyOK(k) else { throw ApiError(400, "键的写法不对：" + k) }
                if JSONKind.isNull(v) { ratings.append((k, nil)) }
                else if let n = v as? NSNumber, !JSONKind.isBool(n), [1.0, 2.0, 3.0].contains(n.doubleValue) { ratings.append((k, Int(n.doubleValue))) }
                else { throw ApiError(400, "level 只能是 1、2、3 或 null") }
            }
            var beforeFlags: [String: Any] = [:], beforeRatings: [String: Any] = [:], changed = 0
            let now = CoreTime.nowISO()
            try app.db.tx {
                var haveF: [String: String] = [:], haveR: [String: Int64] = [:]
                for r in try app.db.all("SELECT key, color FROM flags") { if let k = r.str("key"), let c = r.str("color") { haveF[k] = c } }
                for r in try app.db.all("SELECT key, level FROM ratings") { if let k = r.str("key"), let l = r["level"] as? Int64 { haveR[k] = l } }
                for (k, c) in flags {
                    beforeFlags[k] = haveF[k] ?? NSNull()
                    if haveF[k] == c { continue }
                    changed += 1
                    if let c { try app.db.run("INSERT INTO flags(key, color, updated_at) VALUES(?,?,?) ON CONFLICT(key) DO UPDATE SET color=excluded.color, updated_at=excluded.updated_at", [k, c, now]) }
                    else { try app.db.run("DELETE FROM flags WHERE key=?", [k]) }
                }
                for (k, l) in ratings {
                    beforeRatings[k] = haveR[k] ?? NSNull()
                    if haveR[k].map({ Int($0) }) == l { continue }
                    changed += 1
                    if let l { try app.db.run("INSERT INTO ratings(key, level, updated_at) VALUES(?,?,?) ON CONFLICT(key) DO UPDATE SET level=excluded.level, updated_at=excluded.updated_at", [k, l, now]) }
                    else { try app.db.run("DELETE FROM ratings WHERE key=?", [k]) }
                }
            }
            return .json(200, ["changed": changed, "before": ["flags": beforeFlags, "ratings": beforeRatings]])
        }

        // ----- 等级（D67）：1 相关、2 重要、3 核心；键的规则同旗标 -----
        b.register("GET", "ratings") { _, _ in
            var ratings: [String: Int64] = [:]
            for r in try app.db.all("SELECT key, level FROM ratings") { if let k = r.str("key"), let l = r["level"] as? Int64 { ratings[k] = l } }
            return .json(200, ["ratings": ratings, "levels": [1, 2, 3]])
        }
        b.register("PUT", "ratings/{key}") { req, args in
            guard let key = args["key"], flagKeyOK(key) else { throw ApiError(404, "没有这个端点") }
            let level = try req.jsonObject()["level"]
            if JSONKind.isNull(level) {
                try app.db.tx { try app.db.run("DELETE FROM ratings WHERE key=?", [key]) }
                return .json(200, ["key": key, "level": NSNull()])
            }
            // Python：不是真假值，而且 level in (1, 2, 3)（2.0 也算，存成 2）
            guard let n = level as? NSNumber, !JSONKind.isBool(n), [1.0, 2.0, 3.0].contains(n.doubleValue) else { throw ApiError(400, "level 只能是 1、2、3 或 null") }
            let l = Int(n.doubleValue)
            try app.db.tx {
                try app.db.run("INSERT INTO ratings(key, level, updated_at) VALUES(?,?,?) ON CONFLICT(key) DO UPDATE SET level=excluded.level, updated_at=excluded.updated_at",
                               [key, l, CoreTime.nowISO()])
            }
            return .json(200, ["key": key, "level": l])
        }

        // ----- 用量 -----
        b.register("GET", "usage") { req, _ in
            let raw = req.query["months"]
            let n = (raw == nil || raw == "") ? 2 : (SettingsPy.int(raw!) ?? 0)
            guard (1...SettingsUsage.monthsMax).contains(n) else { throw ApiError(400, "months 必须是 1 到 \(SettingsUsage.monthsMax) 的整数") }
            return .json(200, ["months": try SettingsUsage(db: app.db, sync: app.sync).months(n)])
        }

        // ----- 偏好 -----
        b.register("GET", "prefs") { _, _ in
            .json(200, ["prefs": try prefs.all(), "explicit": try prefs.explicitList()])
        }
        let patch: LocalBackend.Handler = { req, _ in
            let body = try req.jsonObject()
            var order: [String] = [], raw: [String: String] = [:]
            if let t = SettingsPy.topLevel(req.body), Set(t.keys) == Set(body.keys) { order = t.keys; raw = t.raw }
            else { order = body.keys.sorted() }
            let out = try prefs.setMany(body, order: order, raw: raw)
            // Python 在这里还叫醒排程（scheduler.poke）；合成的排程不在这一组
            return .json(200, ["prefs": out, "explicit": try prefs.explicitList()])
        }
        b.register("PATCH", "prefs", patch)
        b.register("POST", "prefs", patch)

        // ----- 设置 › 数据 -----
        b.register("GET", "settings/info") { _, _ in
            let data = app.dataDir.path
            let backup = app.dataDir.appendingPathComponent("backup").path
            var isDir: ObjCBool = false
            var names: [String] = []
            if FileManager.default.fileExists(atPath: backup, isDirectory: &isDir), isDir.boolValue {
                names = ((try? FileManager.default.contentsOfDirectory(atPath: backup)) ?? []).filter {
                    let u = Array($0.utf8); return u.count >= 12 && u.starts(with: Array("reader-".utf8)) && u.suffix(5).elementsEqual(Array(".json".utf8))
                }.sorted { $0.unicodeScalars.lexicographicallyPrecedes($1.unicodeScalars) }
            }
            let downloads = String(decoding: SettingsPy.join(SettingsPy.home(), Array("Downloads".utf8)), as: UTF8.self)
            return .json(200, [
                "paths": ["data": data, "db": data + "/reader.db", "backup": backup, "cache": data + "/tts_cache", "downloads": downloads],
                "backups": ["count": names.count, "latest": names.last.map { $0 as Any } ?? NSNull(), "keep": backupKeep],
            ])
        }
    }
}
