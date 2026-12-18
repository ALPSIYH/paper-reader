import Foundation
import CryptoKit
#if canImport(Darwin)
import Darwin
#endif

// 文档这一组用到的「和 Python 一样」的小工具：按码位处理文字、Python 的空白定义、正则、路径（realpath／relpath／pathlib 的 name、suffix）、
// 保留键顺序的 JSON 解析与 json.dumps 的写法、stat。只给 Docs*.swift 和 RoutesDocs.swift 用。

// Python 的服务器在处理函数里抛出非 ApiError 的例外时回 500 {"error": "服务器错误：<例外的文字>"}
func docsServerError(_ pythonMessage: String) -> ApiError { ApiError(500, "服务器错误：" + pythonMessage) }

// 读文件失败（Python 的 OSError）：带 errno，文字照 Python 的 str(e)
struct DocsOSError: Error {
    let code: Int32, path: String
    var pythonText: String { "[Errno \(code)] \(String(cString: strerror(code))): \(DocsPy.repr(path))" }
}

enum DocsPy {
    // ---------- 文字（按码位）----------
    typealias Scalars = [Unicode.Scalar]
    static func sc(_ s: String) -> Scalars { Array(s.unicodeScalars) }
    static func str<S: Sequence>(_ s: S) -> String where S.Element == Unicode.Scalar { var v = String.UnicodeScalarView(); v.append(contentsOf: s); return String(v) }
    static func len(_ s: String) -> Int { s.unicodeScalars.count }
    static func prefix(_ s: String, _ n: Int) -> String { len(s) <= n ? s : str(s.unicodeScalars.prefix(n)) }
    // 两段文字一模一样（Swift 的 == 把规范等价的写法当成相同，Python 不会）
    static func same(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }
    static func less(_ a: String, _ b: String) -> Bool { a.unicodeScalars.lexicographicallyPrecedes(b.unicodeScalars) { $0.value < $1.value } }
    static func sorted(_ a: [String]) -> [String] { a.sorted(by: less) }

    // str.isspace()／正则的 \s
    static func isSpace(_ u: Unicode.Scalar) -> Bool {
        switch u.value {
        case 0x09...0x0D, 0x1C...0x1F, 0x20, 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000: return true
        default: return false
        }
    }
    static func strip(_ s: String) -> String {
        let a = sc(s)
        var i = 0, j = a.count
        while i < j, isSpace(a[i]) { i += 1 }
        while j > i, isSpace(a[j - 1]) { j -= 1 }
        return i == 0 && j == a.count ? s : str(a[i..<j])
    }
    static func rstrip(_ s: String) -> String { var a = sc(s); while let l = a.last, isSpace(l) { a.removeLast() }; return str(a) }
    static func rstrip(_ s: String, _ ch: Unicode.Scalar) -> String { var a = sc(s); while a.last == ch { a.removeLast() }; return str(a) }
    static func strip(_ s: String, _ ch: Unicode.Scalar) -> String {
        let a = sc(s); var i = 0, j = a.count
        while i < j, a[i] == ch { i += 1 }
        while j > i, a[j - 1] == ch { j -= 1 }
        return str(a[i..<j])
    }
    static func hasPrefix(_ s: String, _ p: String) -> Bool { s.utf8.starts(with: p.utf8) }
    static func hasSuffix(_ s: String, _ p: String) -> Bool { s.utf8.reversed().starts(with: p.utf8.reversed()) }
    static func split(_ s: String, _ sep: Unicode.Scalar) -> [String] { s.unicodeScalars.split(separator: sep, omittingEmptySubsequences: false).map { str($0) } }
    // str.partition(sep)（sep 是一个码位）
    static func partition(_ s: String, _ sep: Unicode.Scalar) -> (String, Bool, String) {
        let a = sc(s)
        guard let i = a.firstIndex(of: sep) else { return (s, false, "") }
        return (str(a[..<i]), true, str(a[(i + 1)...]))
    }
    // str.split(多个码位的分隔)
    static func split(_ s: String, on sep: String) -> [String] {
        let a = sc(s), p = sc(sep)
        var out: [String] = [], start = 0, i = 0
        while i + p.count <= a.count {
            if Array(a[i..<(i + p.count)]) == p { out.append(str(a[start..<i])); i += p.count; start = i } else { i += 1 }
        }
        out.append(str(a[start...]))
        return out
    }

    static func nfc(_ s: String) -> String { s.precomposedStringWithCanonicalMapping }
    static func nfkc(_ s: String) -> String { s.precomposedStringWithCompatibilityMapping }

    static func sha1Hex(_ d: Data) -> String { Insecure.SHA1.hash(data: d).map { String(format: "%02x", $0) }.joined() }
    static func sha1Hex(_ s: String) -> String { sha1Hex(Data(s.utf8)) }

    // normalize_text：去掉开头的 BOM、换行统一成 \n
    static func normalizeText(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        var it = s.unicodeScalars.makeIterator()
        var lead = true, prevCR = false
        while let u = it.next() {
            if lead { if u.value == 0xFEFF { continue }; lead = false }
            if u == "\r" { out.append("\n"); prevCR = true; continue }
            if u == "\n" && prevCR { prevCR = false; continue }
            prevCR = false
            out.append(u)
        }
        return String(out)
    }
    static func contentHash(_ text: String) -> String { sha1Hex(normalizeText(text)) }

    // ---------- Python 的 str()、repr() ----------
    static func floatRepr(_ x: Double) -> String {
        if x.isNaN { return "nan" }
        if x.isInfinite { return x < 0 ? "-inf" : "inf" }
        if x == 0 { return x.sign == .minus ? "-0.0" : "0.0" }
        // Swift 的写法也是最短可还原的那一串数字；拆出数字和十进制指数，照 Python 的 repr 重排
        let d = "\(abs(x))".lowercased()
        var mant = d, e = 0
        if let k = d.firstIndex(of: "e") { mant = String(d[..<k]); e = Int(d[d.index(after: k)...]) ?? 0 }
        var digits = mant.replacingOccurrences(of: ".", with: "")
        var point = (mant.firstIndex(of: ".").map { mant.distance(from: mant.startIndex, to: $0) } ?? mant.count) + e      // 小数点在 digits 里的位置
        while digits.hasPrefix("0") && digits.count > 1 { digits.removeFirst(); point -= 1 }
        while digits.hasSuffix("0") && digits.count > 1 { digits.removeLast() }
        let exp10 = point - 1
        var out: String
        if exp10 < -4 || exp10 >= 16 {
            out = String(digits.prefix(1)) + (digits.count > 1 ? "." + digits.dropFirst() : "") + "e" + (exp10 < 0 ? "-" : "+") + String(format: "%02d", abs(exp10))
        } else if point <= 0 {
            out = "0." + String(repeating: "0", count: -point) + digits
        } else if point >= digits.count {
            out = digits + String(repeating: "0", count: point - digits.count) + ".0"
        } else {
            out = String(digits.prefix(point)) + "." + digits.dropFirst(point)
        }
        return (x < 0 ? "-" : "") + out
    }
    // repr(str)：近似（引号、反斜线、控制字符照 Python；其余可见字符原样）
    static func repr(_ s: String) -> String {
        let q: Unicode.Scalar = s.unicodeScalars.contains("'") && !s.unicodeScalars.contains("\"") ? "\"" : "'"
        var out = String(q)
        for u in s.unicodeScalars {
            switch u {
            case q, "\\": out += "\\" + String(u)
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if u.value < 0x20 || u.value == 0x7F { out += String(format: "\\x%02x", u.value) }
                else if u.value >= 0x80 && u.value < 0xA0 { out += String(format: "\\x%02x", u.value) }
                else { out.unicodeScalars.append(u) }
            }
        }
        return out + String(q)
    }

    // ---------- 正则 ----------
    // Python 的 \s 和 \w（放在方括号里用）
    static let S = #"\t\n\u000B\f\r\u001C-\u001F \u0085   -     　"#
    static let W = #"\p{L}\p{Nd}\p{Numeric_Type=Digit}\p{Numeric_Type=Numeric}_"#
    // Python 的 \b
    static let B = "(?:(?<=[\(W)])(?![\(W)])|(?<![\(W)])(?=[\(W)]))"

    final class Regex: @unchecked Sendable {
        let re: NSRegularExpression
        init(_ pattern: String, ignoreCase: Bool = false) {
            var o: NSRegularExpression.Options = [.useUnixLineSeparators]
            if ignoreCase { o.insert(.caseInsensitive) }
            re = try! NSRegularExpression(pattern: pattern, options: o)
        }
        private func groups(_ m: NSTextCheckingResult, _ ns: NSString) -> [String?] {
            (0..<m.numberOfRanges).map { let r = m.range(at: $0); return r.location == NSNotFound ? nil : ns.substring(with: r) }
        }
        // re.match：从头开始
        func match(_ s: String) -> [String?]? {
            let ns = s as NSString
            return re.firstMatch(in: s, options: [.anchored], range: NSRange(location: 0, length: ns.length)).map { groups($0, ns) }
        }
        func search(_ s: String) -> [String?]? {
            let ns = s as NSString
            return re.firstMatch(in: s, options: [], range: NSRange(location: 0, length: ns.length)).map { groups($0, ns) }
        }
        func found(_ s: String) -> Bool { re.firstMatch(in: s, options: [], range: NSRange(location: 0, length: (s as NSString).length)) != nil }
        func sub(_ s: String, _ template: String) -> String {
            re.stringByReplacingMatches(in: s, options: [], range: NSRange(location: 0, length: (s as NSString).length), withTemplate: template)
        }
    }

    // ---------- 路径 ----------
    struct Stat { let mtime: Double; let size: Int64; let flags: UInt32; let mode: mode_t
        var isDir: Bool { mode & S_IFMT == S_IFDIR }
        var isFile: Bool { mode & S_IFMT == S_IFREG }
        var isLink: Bool { mode & S_IFMT == S_IFLNK }
    }
    static let dataless: UInt32 = 0x40000000
    private static func make(_ st: stat) -> Stat {
        Stat(mtime: Double(st.st_mtimespec.tv_sec) + 1e-9 * Double(st.st_mtimespec.tv_nsec), size: Int64(st.st_size), flags: st.st_flags, mode: st.st_mode)
    }
    static func st(_ path: String) -> Stat? { var s = stat(); return stat(path, &s) == 0 ? make(s) : nil }
    static func lst(_ path: String) -> Stat? { var s = stat(); return lstat(path, &s) == 0 ? make(s) : nil }
    static func exists(_ path: String) -> Bool { st(path) != nil }
    static func isFile(_ path: String) -> Bool { st(path)?.isFile ?? false }
    static func isDir(_ path: String) -> Bool { st(path)?.isDir ?? false }

    static func readBytes(_ path: String, limit: Int? = nil) throws -> Data {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { throw DocsOSError(code: errno, path: path) }
        defer { close(fd) }
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            let want = limit.map { min(buf.count, $0 - out.count) } ?? buf.count
            if want <= 0 { break }
            let n = read(fd, &buf, want)
            if n < 0 { if errno == EINTR { continue }; throw DocsOSError(code: errno, path: path) }
            if n == 0 { break }
            out.append(buf, count: n)
        }
        return out
    }
    // read_text_file：按 UTF-8 读（坏的字节换成 U+FFFD），再 normalize_text
    static func readTextFile(_ path: String) throws -> String { normalizeText(String(decoding: try readBytes(path), as: UTF8.self)) }

    static func listDir(_ path: String) -> [String]? {
        guard let d = opendir(path) else { return nil }
        defer { closedir(d) }
        var out: [String] = []
        while let e = readdir(d) {
            let name = withUnsafePointer(to: &e.pointee.d_name) { $0.withMemoryRebound(to: CChar.self, capacity: Int(e.pointee.d_namlen) + 1) { String(cString: $0) } }
            if name != "." && name != ".." { out.append(name) }
        }
        return out
    }

    static func home() -> String {
        if let h = ProcessInfo.processInfo.environment["HOME"] { return h }
        if let pw = getpwuid(getuid()), let d = pw.pointee.pw_dir { return String(cString: d) }
        return NSHomeDirectory()
    }
    // os.path.expanduser
    static func expandUser(_ path: String) -> String {
        guard hasPrefix(path, "~") else { return path }
        let a = sc(path)
        let i = a.dropFirst().firstIndex(of: "/") ?? a.count
        var userhome: String
        if i == 1 {
            if let h = ProcessInfo.processInfo.environment["HOME"] { userhome = h }
            else if let pw = getpwuid(getuid()), let d = pw.pointee.pw_dir { userhome = String(cString: d) }
            else { return path }
        } else {
            guard let pw = getpwnam(str(a[1..<i])), let d = pw.pointee.pw_dir else { return path }
            userhome = String(cString: d)
        }
        userhome = rstrip(userhome, "/")
        let out = userhome + str(a[i...])
        return out.isEmpty ? "/" : out
    }
    static func join(_ a: String, _ b: String) -> String {
        if hasPrefix(b, "/") { return b }
        if a.isEmpty || hasSuffix(a, "/") { return a + b }
        return a + "/" + b
    }
    // posixpath.split
    static func splitPath(_ p: String) -> (String, String) {
        let a = sc(p)
        let i = (a.lastIndex(of: "/") ?? -1) + 1
        var head = str(a[..<i])
        let tail = str(a[i...])
        if !head.isEmpty && head.unicodeScalars.contains(where: { $0 != "/" }) { head = rstrip(head, "/") }
        return (head, tail)
    }
    static func normPathLexical(_ path: String) -> String {
        if path.isEmpty { return "." }
        var slashes = hasPrefix(path, "/") ? 1 : 0
        if slashes == 1 && hasPrefix(path, "//") && !hasPrefix(path, "///") { slashes = 2 }
        var comps: [String] = []
        for c in split(path, "/") {
            if c.isEmpty || c == "." { continue }
            if c != ".." || (slashes == 0 && comps.isEmpty) || (comps.last.map { same($0, "..") } ?? false) { comps.append(c) }
            else if !comps.isEmpty { comps.removeLast() }
        }
        let out = String(repeating: "/", count: slashes) + comps.joined(separator: "/")
        return out.isEmpty ? "." : out
    }
    static func absPath(_ path: String) -> String {
        hasPrefix(path, "/") ? normPathLexical(path) : normPathLexical(join(FileManager.default.currentDirectoryPath, path))
    }
    // posixpath.realpath（Python 3.12，strict=False）：能解的符号链接解开，不存在的部分照原样留着；不改大小写、不改 Unicode 写法
    static func realPath(_ filename: String) throws -> String {
        if filename.unicodeScalars.contains("\0") { throw docsServerError("embedded null byte") }
        var seen: [String: String?] = [:]
        let (path, _) = joinReal("", filename, &seen)
        return absPath(path)
    }
    private static func joinReal(_ start: String, _ restIn: String, _ seen: inout [String: String?]) -> (String, Bool) {
        var path = start, rest = restIn
        if hasPrefix(rest, "/") { rest = str(rest.unicodeScalars.dropFirst()); path = "/" }
        while !rest.isEmpty {
            let (name, _, r) = partition(rest, "/")
            rest = r
            if name.isEmpty || name == "." { continue }
            if name == ".." {
                if !path.isEmpty {
                    let (h, t) = splitPath(path)
                    path = h
                    if t == ".." { path = join(join(path, ".."), "..") }
                } else { path = ".." }
                continue
            }
            let newpath = join(path, name)
            guard let st = lst(newpath), st.isLink else { path = newpath; continue }
            if let known = seen[newpath] {
                if let p = known { path = p; continue }
                return (join(newpath, rest), false)
            }
            seen[newpath] = .some(nil)
            var buf = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
            let n = readlink(newpath, &buf, Int(PATH_MAX))
            guard n >= 0 else { path = newpath; continue }
            let target = String(decoding: buf[..<n].map { UInt8(bitPattern: $0) }, as: UTF8.self)
            let (p, ok) = joinReal(path, target, &seen)
            path = p
            if !ok { return (join(path, rest), false) }
            seen[newpath] = .some(path)
        }
        return (path, true)
    }
    // norm_path：展开 ~、realpath、NFC
    static func normPath(_ p: String) throws -> String { nfc(try realPath(expandUser(p))) }

    static func relPath(_ path: String, _ start: String) -> String {
        let s = split(absPath(start), "/").filter { !$0.isEmpty }, p = split(absPath(path), "/").filter { !$0.isEmpty }
        var i = 0
        while i < min(s.count, p.count), same(s[i], p[i]) { i += 1 }
        let rel = [String](repeating: "..", count: s.count - i) + p[i...]
        return rel.isEmpty ? "." : rel.joined(separator: "/")
    }
    // pathlib：Path(p).name／.suffix／.stem／.parent
    static func parts(_ p: String) -> [String] { split(p, "/").filter { !$0.isEmpty && $0 != "." } }
    static func name(_ p: String) -> String { parts(p).last ?? "" }
    static func suffix(_ p: String) -> String {
        let n = sc(name(p))
        guard let i = n.lastIndex(of: "."), i > 0, i < n.count - 1 else { return "" }
        return str(n[i...])
    }
    static func stem(_ p: String) -> String {
        let n = sc(name(p))
        guard let i = n.lastIndex(of: "."), i > 0, i < n.count - 1 else { return str(n) }
        return str(n[..<i])
    }
    static func parent(_ p: String) -> String {
        let ps = parts(p), abs = hasPrefix(p, "/")
        if ps.count <= 1 { return abs ? "/" : (ps.isEmpty ? "." : ".") }
        return (abs ? "/" : "") + ps.dropLast().joined(separator: "/")
    }
    static func dirname(_ p: String) -> String { splitPath(p).0 }
    // tilde_path：家目录写成 ~
    static func tildePath(_ s: String) -> String {
        let h = expandUser("~")
        return same(s, h) || hasPrefix(s, h + "/") ? "~" + str(s.unicodeScalars.dropFirst(len(h))) : s
    }
}

// ---------- JSON：照 Python 的 json.loads（保留键的顺序、整数和小数分开、接受 NaN／Infinity）与 json.dumps(ensure_ascii=False) ----------
indirect enum PJ {
    case null, bool(Bool), int(Int), big(String), float(Double), str(String), arr([PJ]), obj([(String, PJ)])

    subscript(_ key: String) -> PJ? {
        guard case .obj(let o) = self else { return nil }
        return o.last { DocsPy.same($0.0, key) }?.1
    }
    func has(_ key: String) -> Bool { self[key] != nil }
    // dict.get(key)：没有这个键和值是 null 一样
    func get(_ key: String) -> PJ { self[key] ?? .null }
    var keys: [String] { if case .obj(let o) = self { return o.map { $0.0 } }; return [] }
    var isNull: Bool { if case .null = self { return true }; return false }
    var string: String? { if case .str(let s) = self { return s }; return nil }
    var array: [PJ]? { if case .arr(let a) = self { return a }; return nil }
    var isTrue: Bool { if case .bool(true) = self { return true }; return false }          // is True
    var isBool: Bool { if case .bool = self { return true }; return false }
    // isinstance(v, int) and not isinstance(v, bool)，而且装得进 64 位
    var pureInt: Int? { if case .int(let i) = self { return i }; return nil }
    // isinstance(v, int)（真假值也算，Python 里 bool 是 int 的子类）
    var intLike: Bool { switch self { case .int, .big, .bool: return true; default: return false } }
    // Python 的 type(v).__name__
    var typeName: String {
        switch self { case .null: return "NoneType"; case .bool: return "bool"; case .int, .big: return "int"; case .float: return "float"; case .str: return "str"; case .arr: return "list"; case .obj: return "dict" }
    }
    var unhashable: Bool { switch self { case .arr, .obj: return true; default: return false } }
    // 值等于某段文字（Python 的 ==）
    func equals(_ s: String) -> Bool { if case .str(let t) = self { return DocsPy.same(t, s) }; return false }
    // Python 的 str(v)（容器是近似的 repr）
    var pyStr: String {
        switch self {
        case .null: return "None"
        case .bool(let b): return b ? "True" : "False"
        case .int(let i): return String(i)
        case .big(let s): return s
        case .float(let d): return DocsPy.floatRepr(d)
        case .str(let s): return s
        case .arr, .obj: return pyRepr
        }
    }
    var pyRepr: String {
        switch self {
        case .str(let s): return DocsPy.repr(s)
        case .arr(let a): return "[" + a.map { $0.pyRepr }.joined(separator: ", ") + "]"
        case .obj(let o): return "{" + o.map { DocsPy.repr($0.0) + ": " + $0.1.pyRepr }.joined(separator: ", ") + "}"
        default: return pyStr
        }
    }
    // Python 的真假判断
    var truthy: Bool {
        switch self {
        case .null: return false
        case .bool(let b): return b
        case .int(let i): return i != 0
        case .big: return true
        case .float(let d): return d != 0
        case .str(let s): return !s.isEmpty
        case .arr(let a): return !a.isEmpty
        case .obj(let o): return !o.isEmpty
        }
    }
    // 交给 JSONSerialization 的值（回应里原样带回请求的值时用）
    var any: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let b): return b
        case .int(let i): return i
        case .big(let s): return NSDecimalNumber(string: s)
        case .float(let d): return d.isFinite ? d : NSNull() as Any
        case .str(let s): return s
        case .arr(let a): return a.map { $0.any }
        case .obj(let o): var d: [String: Any] = [:]; for (k, v) in o { d[k] = v.any }; return d
        }
    }
    static func from(_ v: Any?) -> PJ {
        guard let v, !(v is NSNull) else { return .null }
        if let s = v as? String { return .str(s) }
        if let n = v as? NSNumber {
            if JSONKind.isBool(n) { return .bool(n.boolValue) }
            return CFNumberIsFloatType(n) ? .float(n.doubleValue) : .int(n.intValue)
        }
        if let a = v as? [Any] { return .arr(a.map { from($0) }) }
        if let o = v as? [String: Any] { return .obj(o.map { ($0.key, from($0.value)) }) }
        return .null
    }

    // json.dumps(v, ensure_ascii=False)：默认的分隔是 ", " 和 ": "；紧凑写法给 separators=(",", ":")
    func dumps(compact: Bool = false, sortKeys: Bool = false) -> String {
        var out = ""
        write(&out, compact ? "," : ", ", compact ? ":" : ": ", sortKeys)
        return out
    }
    private static func quote(_ s: String, _ out: inout String) {
        out.unicodeScalars.append("\"")
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default: if u.value < 0x20 { out += String(format: "\\u%04x", u.value) } else { out.unicodeScalars.append(u) }
            }
        }
        out.unicodeScalars.append("\"")
    }
    private func write(_ out: inout String, _ item: String, _ key: String, _ sortKeys: Bool) {
        switch self {
        case .null: out += "null"
        case .bool(let b): out += b ? "true" : "false"
        case .int(let i): out += String(i)
        case .big(let s): out += s
        case .float(let d): out += d.isNaN ? "NaN" : d.isInfinite ? (d < 0 ? "-Infinity" : "Infinity") : DocsPy.floatRepr(d)
        case .str(let s): PJ.quote(s, &out)
        case .arr(let a):
            out += "["
            for (i, v) in a.enumerated() { if i > 0 { out += item }; v.write(&out, item, key, sortKeys) }
            out += "]"
        case .obj(let o):
            out += "{"
            let pairs = sortKeys ? o.sorted { DocsPy.less($0.0, $1.0) } : o
            for (i, (k, v)) in pairs.enumerated() { if i > 0 { out += item }; PJ.quote(k, &out); out += key; v.write(&out, item, key, sortKeys) }
            out += "}"
        }
    }

    // json.loads；不是有效的 JSON 回 nil
    static func parse(_ data: Data) -> PJ? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        return parse(text)
    }
    static func parse(_ text: String) -> PJ? {
        var p = Parser(a: Array(text.unicodeScalars))
        p.ws()
        guard let v = p.value(0) else { return nil }
        p.ws()
        return p.i == p.a.count ? v : nil
    }
    private struct Parser {
        let a: [Unicode.Scalar]
        var i = 0
        mutating func ws() { while i < a.count, a[i] == " " || a[i] == "\t" || a[i] == "\n" || a[i] == "\r" { i += 1 } }
        mutating func lit(_ s: String) -> Bool {
            let w = Array(s.unicodeScalars)
            guard i + w.count <= a.count, Array(a[i..<(i + w.count)]) == w else { return false }
            i += w.count; return true
        }
        mutating func value(_ depth: Int) -> PJ? {
            guard i < a.count, depth < 900 else { return nil }
            switch a[i] {
            case "\"": return string().map { .str($0) }
            case "{":
                i += 1; ws()
                var pairs: [(String, PJ)] = []
                if i < a.count, a[i] == "}" { i += 1; return .obj(pairs) }
                while true {
                    ws()
                    guard i < a.count, a[i] == "\"", let k = string() else { return nil }
                    ws()
                    guard i < a.count, a[i] == ":" else { return nil }
                    i += 1; ws()
                    guard let v = value(depth + 1) else { return nil }
                    if let at = pairs.firstIndex(where: { DocsPy.same($0.0, k) }) { pairs[at].1 = v } else { pairs.append((k, v)) }
                    ws()
                    guard i < a.count else { return nil }
                    if a[i] == "}" { i += 1; return .obj(pairs) }
                    guard a[i] == "," else { return nil }
                    i += 1
                }
            case "[":
                i += 1; ws()
                var items: [PJ] = []
                if i < a.count, a[i] == "]" { i += 1; return .arr(items) }
                while true {
                    ws()
                    guard let v = value(depth + 1) else { return nil }
                    items.append(v)
                    ws()
                    guard i < a.count else { return nil }
                    if a[i] == "]" { i += 1; return .arr(items) }
                    guard a[i] == "," else { return nil }
                    i += 1
                }
            case "n": return lit("null") ? .null : nil
            case "t": return lit("true") ? .bool(true) : nil
            case "f": return lit("false") ? .bool(false) : nil
            case "N": return lit("NaN") ? .float(.nan) : nil
            case "I": return lit("Infinity") ? .float(.infinity) : nil
            default:
                if a[i] == "-", lit("-Infinity") { return .float(-.infinity) }
                return number()
            }
        }
        func digit(_ k: Int) -> Bool { k < a.count && a[k].value >= 0x30 && a[k].value <= 0x39 }
        mutating func number() -> PJ? {
            let start = i
            var k = i
            if k < a.count, a[k] == "-" { k += 1 }
            guard digit(k) else { return nil }
            if a[k] == "0" { k += 1 } else { while digit(k) { k += 1 } }
            var isFloat = false
            if k < a.count, a[k] == ".", digit(k + 1) { k += 1; while digit(k) { k += 1 }; isFloat = true }
            if k < a.count, a[k] == "e" || a[k] == "E" {
                var m = k + 1
                if m < a.count, a[m] == "+" || a[m] == "-" { m += 1 }
                if digit(m) { while digit(m) { m += 1 }; k = m; isFloat = true }
            }
            i = k
            let s = DocsPy.str(a[start..<k])
            if isFloat { return Double(s).map { .float($0) } }
            if let v = Int(s) { return .int(v) }
            return .big(s)
        }
        mutating func hex4() -> UInt32? {
            guard i + 4 <= a.count else { return nil }
            var v: UInt32 = 0
            for k in 0..<4 {
                guard a[i + k].isASCII, let h = Int(String(a[i + k]), radix: 16) else { return nil }
                v = v * 16 + UInt32(h)
            }
            i += 4
            return v
        }
        mutating func string() -> String? {
            i += 1
            var out = String.UnicodeScalarView()
            while i < a.count {
                let u = a[i]
                if u == "\"" { i += 1; return String(out) }
                if u.value < 0x20 { return nil }
                if u != "\\" { out.append(u); i += 1; continue }
                i += 1
                guard i < a.count else { return nil }
                let e = a[i]; i += 1
                switch e {
                case "\"": out.append("\"")
                case "\\": out.append("\\")
                case "/": out.append("/")
                case "b": out.append("\u{08}")
                case "f": out.append("\u{0C}")
                case "n": out.append("\n")
                case "r": out.append("\r")
                case "t": out.append("\t")
                case "u":
                    guard var v = hex4() else { return nil }
                    if v >= 0xD800 && v <= 0xDBFF, i + 1 < a.count, a[i] == "\\", a[i + 1] == "u" {
                        let save = i
                        i += 2
                        if let lo = hex4(), lo >= 0xDC00 && lo <= 0xDFFF { v = 0x10000 + ((v - 0xD800) << 10) + (lo - 0xDC00) } else { i = save }
                    }
                    out.append(Unicode.Scalar(v) ?? "\u{FFFD}")        // 落单的代理码位：Python 留着，这里换成 U+FFFD
                default: return nil
                }
            }
            return nil
        }
    }
}

extension BackendRequest {
    // Req.json()：没有内容是空对象；键的顺序照请求里的顺序
    func docsJSON() throws -> PJ {
        guard let b = body, !b.isEmpty else { return .obj([]) }
        guard let v = PJ.parse(b) else { throw ApiError(400, "请求内容不是有效的 JSON") }
        guard case .obj = v else { throw ApiError(400, "请求内容必须是 JSON 对象") }
        return v
    }
    // 请求头（名字不分大小写）。BackendRequest 现在还没有 headers 这一栏；等它有了（[String: String]），这里自动读得到
    func docsHeader(_ name: String) -> String? {
        for c in Mirror(reflecting: self).children where c.label == "headers" {
            if let h = c.value as? [String: String] { return h.first { $0.key.lowercased() == name.lowercased() }?.value }
        }
        return nil
    }
}
