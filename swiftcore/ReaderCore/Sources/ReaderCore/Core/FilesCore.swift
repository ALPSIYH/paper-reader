import Foundation
import ReaderSync

// 打开书库的文献、PDF 原文、PDF 批注、改阅读稿的一段、阅读稿里的图。
// 照 v2dev/paperlib_server.py 的 PaperDocs（ensure、annotations…）与几条端点、tts_server.py 的 r_doc_paragraph、Docs.asset、Docs.pdf_file、send_file。
// 接口在 RoutesFiles.swift；书库 → 阅读稿的文字处理在 FilesReading.swift。
public final class CoreFiles: @unchecked Sendable {
    public let app: CoreApp
    let docs: CoreDocs
    let pd: PaperDocs
    var lib: PaperLib { pd.lib }

    private static let regLock = NSLock()
    private static var instances: [ObjectIdentifier: CoreFiles] = [:]
    public static func shared(_ app: CoreApp) -> CoreFiles {
        regLock.lock(); defer { regLock.unlock() }
        if let c = instances[ObjectIdentifier(app)] { return c }
        let c = CoreFiles(app)
        instances[ObjectIdentifier(app)] = c
        return c
    }
    private init(_ app: CoreApp) {
        self.app = app
        docs = CoreDocs.shared(app)
        pd = PaperDocs(app: app)
    }

    static let annotationLimit = 4 * 1024 * 1024
    static let assetExt: [String: String] = [".png": "image/png", ".jpg": "image/jpeg", ".jpeg": "image/jpeg", ".gif": "image/gif", ".webp": "image/webp", ".svg": "image/svg+xml"]
    static let langModes = ["all", "zh", "en"]

    // ---------- 小工具 ----------
    // _atomic_write：先写暂存文件再改名。暂存文件名每次不同（进程号＋随机码）
    static func atomicWrite(_ path: String, _ data: Data) throws {
        let dir = DocsPy.parent(path), name = DocsPy.name(path)
        let tmp = "\(dir)/.\(name).\(getpid())-\(String(format: "%08x", UInt32.random(in: 0...UInt32.max))).tmp"
        defer { if DocsPy.lst(tmp) != nil { unlink(tmp) } }
        let fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { throw DocsOSError(code: errno, path: tmp) }
        var off = 0, failed: Int32 = 0
        data.withUnsafeBytes { raw in
            while off < raw.count {
                let n = write(fd, raw.baseAddress! + off, raw.count - off)
                if n < 0 { if errno == EINTR { continue }; failed = errno; break }
                off += n
            }
        }
        close(fd)
        if failed != 0 { throw DocsOSError(code: failed, path: tmp) }
        guard rename(tmp, path) == 0 else { throw DocsOSError(code: errno, path: path) }
    }
    static func mkdirs(_ dir: String) throws {
        do { try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) }
        catch { throw docsServerError("[Errno 13] Permission denied: \(DocsPy.repr(dir))") }
    }
    // urllib.parse.unquote：%XX 换回字节，按 UTF-8 解（坏的字节换成 U+FFFD）；不成对的 % 照原样
    static func unquote(_ s: String) -> String {
        guard s.unicodeScalars.contains("%") else { return s }
        let a = Array(s.unicodeScalars)
        func hex(_ u: Unicode.Scalar) -> UInt8? {
            switch u.value {
            case 0x30...0x39: return UInt8(u.value - 0x30)
            case 0x41...0x46: return UInt8(u.value - 0x41 + 10)
            case 0x61...0x66: return UInt8(u.value - 0x61 + 10)
            default: return nil
            }
        }
        var out = String.UnicodeScalarView(), run: [UInt8] = [], i = 0
        func flush() { if !run.isEmpty { out.append(contentsOf: String(decoding: run, as: UTF8.self).unicodeScalars); run = [] } }
        while i < a.count {
            if a[i] == "%", i + 2 < a.count, let h = hex(a[i + 1]), let l = hex(a[i + 2]) {
                run.append(h << 4 | l); i += 3; continue
            }
            flush(); out.append(a[i]); i += 1
        }
        flush()
        return String(out)
    }
    // send_json 的回应头
    static func json(_ status: Int, _ object: Any) -> BackendResponse {
        var r = BackendResponse.json(status, object)
        r.headers["cache-control"] = "no-store"; r.headers["x-content-type-options"] = "nosniff"; r.headers["content-length"] = String(r.body.count)
        return r
    }
    // 回应的 JSON 照 Python 的 json.dumps(ensure_ascii=False) 逐字写出（批注原样带回：键的顺序、小数的写法都不变）
    static func json(_ status: Int, _ value: PJ) -> BackendResponse {
        let d = Data(value.dumps().utf8)
        return BackendResponse(status: status, headers: ["content-type": "application/json; charset=utf-8", "content-length": String(d.count), "cache-control": "no-store",
                                                         "x-content-type-options": "nosniff"], body: d)
    }

    // send_file：整个文件，或 Range 指定的一段
    private static let reRange = PLRe("\\s*bytes=(\\d*)-(\\d*)\\s*")
    private static func rangeInt(_ s: String) -> Int {
        var v = 0
        for u in s.unicodeScalars {
            let (m, o1) = v.multipliedReportingOverflow(by: 10)
            let (r, o2) = m.addingReportingOverflow(PLPy.digitValue(u) ?? 0)
            if o1 || o2 { return Int.max }
            v = r
        }
        return v
    }
    static func sendFile(_ path: String, _ ctype: String, cache: String, _ req: BackendRequest) throws -> BackendResponse {
        guard let st = DocsPy.st(path) else { throw ApiError(404, "找不到文件") }
        let size = Int(st.size)
        var start = 0, end = size - 1, code = 200
        func bad() -> BackendResponse {
            BackendResponse(status: 416, headers: ["content-type": ctype, "content-length": "0", "content-range": "bytes */\(size)", "x-content-type-options": "nosniff"], body: Data())
        }
        if let rng = req.docsHeader("Range"), !rng.isEmpty {
            // Python 的服务把请求头按 latin-1 读：不是 ASCII 的字（全角数字之类）到了它那里是几个乱码，对不上
            guard rng.utf8.allSatisfy({ $0 < 0x80 }), let m = reRange.fullmatch(rng), let a = m.group(1), let z = m.group(2), !(a.isEmpty && z.isEmpty) else { return bad() }
            if !a.isEmpty {
                start = rangeInt(a)
                end = z.isEmpty ? size - 1 : min(rangeInt(z), size - 1)
            } else {
                start = max(0, size - min(rangeInt(z), size))
            }
            if start > end || start >= size { return bad() }
            code = 206
        }
        var body = Data()
        let want = end - start + 1
        if want > 0 {
            let fd = open(path, O_RDONLY)
            guard fd >= 0 else { throw docsServerError(DocsOSError(code: errno, path: path).pythonText) }
            defer { close(fd) }
            lseek(fd, off_t(start), SEEK_SET)
            body.reserveCapacity(want)
            var buf = [UInt8](repeating: 0, count: 1 << 16)
            while body.count < want {
                let n = read(fd, &buf, min(buf.count, want - body.count))
                if n < 0 { if errno == EINTR { continue }; break }
                if n == 0 { break }
                body.append(buf, count: n)
            }
        }
        var headers = ["content-type": ctype, "content-length": String(want), "accept-ranges": "bytes", "cache-control": cache, "x-content-type-options": "nosniff"]
        if code == 206 { headers["content-range"] = "bytes \(start)-\(end)/\(size)" }
        return BackendResponse(status: code, headers: headers, body: body)
    }

    // ---------- 打开书库的文献（PaperDocs.ensure）----------
    // 书库的一篇 → 阅读器的文档（没有就创建；来源文件变了、或 force 就重做阅读稿）。回（文档列，结果摘要）
    func ensure(_ pid: String, force: Bool, raw rawIn: Bool?) throws -> (CoreDocs.Row?, [String: Any]) {
        let did = PaperDocs.docId(for: pid)
        if try docs.get(did) == nil, let ld = try pd.linkedDoc(pid) {         // 用「加入 PDF」转换过的：就是那份文档，不另外建一份
            return (try docs.get(ld), ["source": "bilingual", "note": NSNull(), "pages": NSNull(), "chars": NSNull(), "created": false, "changed": false,
                                       "raw": false, "raw_available": false, "linked": true])
        }
        let m = try docs.paperMapping(did)
        let raw = rawIn == nil && m != nil ? (m?["raw"]?.truthy ?? false) : (rawIn ?? false)
        let built = try pd.filesReadingMarkdown(pid, raw: raw)
        let f = docs.dataPath("imports", did + ".md")
        let row = try docs.get(did)
        let fresh = row != nil && m != nil && (m?["signature"]?.equals(built.signature) ?? false) && (m?["raw"]?.truthy ?? false) == raw && DocsPy.exists(f) && !force
        var info: [String: Any] = ["source": built.source, "note": built.note ?? NSNull() as Any, "pages": built.pages, "chars": built.chars, "created": row == nil, "changed": false,
                                   "raw": raw, "raw_available": built.rawAvailable]
        if fresh { return (row, info) }
        let text = FilesSimplified.convert(DocsPy.normalizeText(built.markdown))
        let h = DocsPy.contentHash(text)
        // 换稿之前的那一份：高亮、笔记、朗读位置要靠它找到新稿里的位置（条文 3.5）
        let before = row == nil ? nil : (try? String(contentsOfFile: f, encoding: .utf8))
        if PreviewServices.nextBundle, DraftReplacement.keepCurrent(previous: m?["source"]?.string, proposed: built.source, force: force,
            contents: before, recordedHash: row?.str("content_hash")) {
            info["source"] = "bilingual"
            info["note"] = "已保留本机阅读稿。来源暂时不可用，或本机有手工修订。"
            return (row, info)
        }
        if before != nil { try docs.flushBeforeRemap(did) }
        var remap: NotesRemap.Result?
        try Self.mkdirs(DocsPy.parent(f))
        let h1 = DocsMD.firstH1(text)
        let title = h1.isEmpty ? pid : h1
        let size = text.utf8.count, bil = DocsMD.bilingualGuess(text)
        let m2 = PJ.obj([("paper_id", .str(pid)), ("source", .str(built.source)), ("signature", .str(built.signature)), ("note", built.note.map { .str($0) } ?? .null),
                         ("built_at", .str(CoreTime.nowISO())), ("raw", .bool(raw)), ("raw_available", .bool(built.rawAvailable))])
        func save() throws {
            try app.db.tx {
                let now = Date().timeIntervalSince1970
                if row == nil {
                    // Docs._insert：新文档的默认（声音、来源、预先合成、语言）
                    let p = try SettingsPrefs(app: app).all()
                    let voice = PJ.from(p["new_voice"]), source = PJ.from(p["new_source"])
                    try docs.checkVoiceSource(voice, source)
                    let prep = try CoreDocs.needEnum("prepare", PJ.from(p["new_prepare"]), CoreDocs.prepareModes)
                    let lang = try CoreDocs.needEnum("lang", PJ.from(p["new_lang"]), Self.langModes)
                    let ts = CoreTime.nowISO()
                    try app.db.run("INSERT INTO docs(id, path, content_hash, mtime, size, title, root, bilingual, voice, source, prepare, lang, "
                                   + "read_state, queued, queue_pos, version, created_at, updated_at) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,1,?,?)",
                                   [did, NSNull(), h, now, size, title, NSNull(), bil != 0 ? 1 : 0, voice.string ?? "", source.string ?? "", prep, lang, "unread", 0, NSNull(), ts, ts])
                } else {
                    try app.db.run("UPDATE docs SET content_hash=?, mtime=?, size=?, title=?, bilingual=? WHERE id=?", [h, now, size, title, bil != 0 ? 1 : 0, did])
                }
                try app.db.run("INSERT INTO meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", ["paperdoc:" + did, m2.dumps()])
                if let before, before != text { remap = try NotesRemap.apply(app.db, docId: did, oldText: before, newText: text) }
            }
        }
        if PreviewServices.nextBundle {
            try DraftReplacement.commit(path: f, previous: before, text: text, database: save)
        } else {
            do { try Self.atomicWrite(f, Data(text.utf8)) } catch let e as DocsOSError { throw docsServerError(e.pythonText) }
            try save()
        }
        if let n = remap?.notice { try docs.event("notes", n) }
        info["changed"] = row.map { !CoreDocs.pyEq($0["content_hash"], h) } ?? false
        if row == nil { try docs.event("import", "从 Paper Library 打开：\(title)") }
        return (try docs.get(did), info)
    }

    // ---------- PDF ----------
    public enum PDFProbe { case route, resource }       // resource：只问地址，不触发 iCloud 下载
    // iCloud 尚未下载：请系统下载（Python 是 brctl download）
    private func startDownload(_ path: String) {
        try? FileManager.default.startDownloadingUbiquitousItem(at: URL(fileURLWithPath: path))
    }
    // GET paperlib/papers/{pid}/pdf 要送的文件
    func paperPDF(_ pid: String, _ probe: PDFProbe = .route, file: String? = nil) throws -> String {
        // file＝指定哪一份（R4）；不给是默认的那份
        let chosen: String?
        if let file, !file.isEmpty {
            guard let p = try lib.pdfVersionPath(pid, file) else { throw ApiError(404, "这篇没有这一份 PDF：" + file, ["no_pdf": true]) }
            chosen = p
        } else { chosen = try lib.pdfPath(pid) }
        guard let path = chosen else { throw ApiError(404, "这篇没有 PDF", ["no_pdf": true]) }
        guard let st = DocsPy.st(path) else { throw ApiError(404, "这篇没有 PDF", ["no_pdf": true]) }
        if st.flags & DocsPy.dataless != 0 {
            if probe == .route { startDownload(path) }
            throw ApiError(409, "这篇的 PDF 在 iCloud，正在下载，稍后再试", ["icloud": true])
        }
        return path
    }
    // Docs.pdf_file：书库的文献用书库的 PDF，「加入 PDF」转换的用原 PDF
    func pdfFile(_ row: CoreDocs.Row) throws -> String? {
        let m = try docs.paperMapping(row.str("id") ?? "")
        if let src = docs.sourcePDF(row), DocsPy.isFile(src) { return src }       // 转换用的那一份：阅读稿的页码记号对的是它
        if let m, let pid = m["paper_id"]?.string, let p = (try? lib.pdfPath(pid)) ?? nil { return p }
        return nil
    }
    // GET docs/{id}/pdf 要送的文件
    func docPDF(_ id: String, _ probe: PDFProbe = .route) throws -> String {
        let row = try docs.require(id)
        guard let path = try pdfFile(row) else {
            if let src = docs.sourcePDF(row) {
                throw ApiError(404, "找不到原 PDF（可能已移动、改名或删除）：" + DocsPy.tildePath(src), ["no_pdf": true, "missing": true])
            }
            throw ApiError(404, "这篇没有 PDF", ["no_pdf": true])
        }
        guard let st = DocsPy.st(path) else { throw ApiError(404, "找不到这篇的 PDF", ["no_pdf": true, "missing": true]) }
        if st.flags & DocsPy.dataless != 0 {
            if probe == .route { startDownload(path) }
            throw ApiError(409, "这篇的 PDF 在 iCloud，正在下载，稍后再试", ["icloud": true])
        }
        return path
    }

    // ---------- 批注（PDF 上的高亮与附注；存在阅读器自己的文件夹）----------
    func annotationsFile(_ pid: String) -> String { docs.dataPath("paperlib", "annotations", pid + ".json") }
    func docAnnotationsFile(_ id: String) -> String { docs.dataPath("annotations", id + ".json") }
    // paperlib._read_json：不存在、坏掉、在 iCloud 尚未下载都回 nil；只认对象和数组。保留键的顺序
    static func readJSON(_ path: String) -> PJ? {
        guard let st = DocsPy.st(path), st.flags & DocsPy.dataless == 0, let d = try? DocsPy.readBytes(path), let v = PJ.parse(String(decoding: d, as: UTF8.self)) else { return nil }
        switch v { case .obj, .arr: return v; default: return nil }
    }
    // 只能把确实不存在的文件当成首次创建。拒绝占位文件、坏 JSON、错误结构及悬空链接。
    struct StoredMarks {
        let items: [PJ]
        let updatedAt: PJ
        let revision: String
        let bytes: Data?
        var highlights: PJ { .arr(items) }
    }
    static func stored(_ path: String) throws -> StoredMarks {
        let failure = ApiError(409, "原有 PDF 批注暂时无法读取，已保留原文件。请检查文件或等待下载完成。")
        var st = stat()
        if lstat(path, &st) != 0 {
            guard errno == ENOENT else { throw failure }
            return StoredMarks(items: [], updatedAt: .null, revision: "missing", bytes: nil)
        }
        guard st.st_mode & S_IFMT == S_IFREG, st.st_flags & DocsPy.dataless == 0,
              let bytes = try? DocsPy.readBytes(path), let text = String(data: bytes, encoding: .utf8),
              let value = PJ.parse(text), case .obj = value, case .arr(let items) = value.get("highlights"),
              items.allSatisfy({ if case .obj = $0 { return true }; return false }) else { throw failure }
        return StoredMarks(items: items, updatedAt: value.get("updated_at"), revision: DocsPy.sha1Hex(bytes), bytes: bytes)
    }

    // 只保留上一份非空批注。复用已验证的原字节；空清单、首次创建和重复保存不轮换副本。
    // 放在每日 JSON 轮换和同步扫描目录之外。主文件和关联文件分别留存，不以文献编号互相覆盖。
    private func prepareMarkReplacement(_ path: String, previous: StoredMarks, next: [PJ]) throws -> Bool {
        guard let bytes = previous.bytes else { return true }
        if previous.items.elementsEqual(next, by: { DocsPy.same($0.dumps(sortKeys: true), $1.dumps(sortKeys: true)) }) {
            return false
        }
        guard !previous.items.isEmpty else { return true }
        let name = DocsPy.name(path)
        let paper = DocsPy.same(path, annotationsFile(String(name.dropLast(5))))
        let failure = ApiError(409, "未能保留原有 PDF 批注的恢复副本，已停止覆盖。请检查备份目录和可用空间。")
        var dir = docs.dataRoot
        do {
            for component in ["backup", "pdf-annotations", paper ? "papers" : "documents"] {
                dir += "/" + component
                if mkdir(dir, 0o700) != 0 && errno != EEXIST { throw failure }
                guard let entry = DocsPy.lst(dir), entry.isDir, entry.flags & DocsPy.dataless == 0 else { throw failure }
            }
            let recovery = dir + "/" + name
            if let old = DocsPy.lst(recovery), !old.isFile || old.flags & DocsPy.dataless != 0 { throw failure }
            try Self.atomicWrite(recovery, bytes)
        } catch { throw failure }
        return true
    }
    private func markFields(_ path: String, revision: Bool) throws -> [(String, PJ)] {
        let s = try Self.stored(path)
        var result = [("highlights", s.highlights), ("updated_at", s.updatedAt)]
        if let sync = app.sync {
            result.append(("base", try sync.markBase(s.highlights)))
        } else if revision { result.append(("revision", .str(s.revision))) }
        return result
    }
    func annotations(_ pid: String, revision: Bool = false) throws -> [(String, PJ)] {
        _ = try lib.paperDir(pid)
        return [("paper_id", .str(pid))] + (try markFields(annotationsFile(pid), revision: revision))
    }
    // base：界面载入时各条批注文字的版本 {批注编号: [t, 设备编号]}，只有开着同步时有用
    func saveAnnotations(_ pid: String, _ highlights: PJ, base: PJ = .null, revision: String? = nil) throws -> PJ {
        _ = try lib.paperDir(pid)
        return try writeAnnotations(annotationsFile(pid), ("paper_id", pid), highlights, base, revision)
    }
    private func writeAnnotations(_ f: String, _ ident: (String, String), _ highlights: PJ, _ base: PJ, _ revision: String?) throws -> PJ {
        guard case .arr(var given) = highlights, given.allSatisfy({ if case .obj = $0 { return true }; return false }) else { throw ApiError(400, "highlights 必须是对象的清单") }
        let previous = try Self.stored(f)
        if let revision, previous.revision != revision {
            throw ApiError(409, "PDF 批注已更改，未覆盖原文件。请重新打开文献。")
        }
        // 开着同步：提交里没有的不一定是用户删的，可能是界面载入之后才同步进来的（条文 7.4）
        if let sync = app.sync { given = sync.keepUnsent(previous.items, given, base) }
        let list = app.sync == nil ? try Self.dedupeMarks(given) : Self.dedupeSynced(given)
        let data = Self.annotationsData(ident, list)
        if data.count > Self.annotationLimit { throw ApiError(413, "批注过多，无法保存") }
        try Self.mkdirs(DocsPy.parent(f))
        var result: [(String, PJ)] = [("ok", .bool(true)), ("count", .int(list.count))]
        guard try prepareMarkReplacement(f, previous: previous, next: list) else {
            if revision != nil { result.append(("revision", .str(previous.revision))) }
            return .obj(result)
        }
        // 先记下哪几条变了，再改名写入：写完还没记就退出的话，这次改动要等到全量核对才补得上
        if let sync = app.sync { try sync.markChanges(f, owner: ident.0 == "paper_id" ? SyncID.paper(ident.1) : sync.markOwner(doc: ident.1), previous: previous.items, now: list, base: base) }
        do { try Self.atomicWrite(f, data) } catch let e as DocsOSError { throw docsServerError(e.pythonText) }
        if revision != nil { result.append(("revision", .str(DocsPy.sha1Hex(data)))) }
        return .obj(result)
    }
    private static func annotationsData(_ ident: (String, String), _ list: [PJ], updated: String = CoreTime.nowISO()) -> Data {
        Data(PJ.obj([(ident.0, .str(ident.1)), ("highlights", .arr(list)), ("updated_at", .str(updated))]).dumps().utf8)
    }
    // 同步把合并或整理过的批注写回文件。文件是谁的由所在的文件夹与文件名决定；updated_at 是用户上次改的时间，不因为这样的改写而变
    func putMarks(_ f: String, _ list: [PJ], expected: String? = nil) throws {
        let current = try Self.stored(f)
        if let expected, current.revision != expected { throw ApiError(409, "PDF 批注已更改，需重新同步。") }
        let id = String(DocsPy.name(f).dropLast(5)), paper = DocsPy.same(f, annotationsFile(id))
        try Self.mkdirs(DocsPy.parent(f))
        guard try prepareMarkReplacement(f, previous: current, next: list) else { return }
        try Self.atomicWrite(f, Self.annotationsData((paper ? "paper_id" : "doc_id", id), list, updated: current.updatedAt.string ?? CoreTime.nowISO()))
    }
    // Python 的字典键（数字 1、1.0、True 是同一个键）。清单和对象不能当键
    private static func hashKey(_ v: PJ) throws -> String {
        switch v {
        case .null: return "N"
        case .bool(let b): return b ? "n:1" : "n:0"
        case .int(let i): return "n:\(i)"
        case .big(let s): return "n:" + s
        case .float(let d): return d == d.rounded() && abs(d) < 1e18 ? "n:\(Int(d))" : "f:\(d)"
        case .str(let s): return "s:" + s
        case .arr, .obj: throw docsServerError("unhashable type: '\(v.typeName)'")
        }
    }
    // round(float(v or 0), 3)
    private static func round3(_ v: PJ) throws -> Double {
        var x = 0.0
        if v.truthy {
            switch v {
            case .bool(let b): x = b ? 1 : 0
            case .int(let i): x = Double(i)
            case .big(let s): x = Double(s) ?? .infinity
            case .float(let d): x = d
            case .str(let s):
                guard let d = Double(PLPy.strip(s).replacingOccurrences(of: "_", with: "")) else { throw docsServerError("could not convert string to float: \(DocsPy.repr(s))") }
                x = d
            default: throw docsServerError("float() argument must be a string or a real number, not '\(v.typeName)'")
            }
        }
        guard x.isFinite else { return x }
        let r = Double(String(format: "%.3f", x)) ?? x          // 照十进制写法正确舍入到千分之一，和 Python 的 round 一样
        return r == 0 ? 0 : r
    }
    // 本机保留旧版的坐标舍入、排序规则。同框异文各自保留，只有空白或同文才合并。
    static func dedupeMarks(_ highlights: [PJ]) throws -> [PJ] {
        var out: [PJ] = [], byId: [String: Int] = [:], bySpot: [String: [Int]] = [:]
        for m in highlights {
            var rectsKey: String?
            if case .arr(let rects) = m.get("rects"), !rects.isEmpty {
                var rows: [[Double]] = []
                for r in rects { if case .obj = r { rows.append([try round3(r.get("x")), try round3(r.get("y")), try round3(r.get("w")), try round3(r.get("h"))]) } }
                rows.sort { $0.lexicographicallyPrecedes($1) }
                rectsKey = rows.map { $0.map { "\($0)" }.joined(separator: ",") }.joined(separator: ";")
            }
            let mid = m.get("id")
            var first: Int?
            var idKey: String?
            if mid.truthy { idKey = try hashKey(mid); first = byId[idKey!] }
            var spot: String?
            if first == nil, let rectsKey {
                let key = try hashKey(m.get("page")) + "|" + rectsKey
                spot = key
                let note = m.get("note")
                first = bySpot[key]?.first { i in
                    let old = out[i].get("note")
                    return !note.truthy || !old.truthy || DocsPy.same(old.dumps(), note.dumps())
                }
            }
            if let k = first {
                let note = m.get("note")
                if note.truthy, !out[k].get("note").truthy, case .obj(var pairs) = out[k] {
                    if let at = pairs.firstIndex(where: { DocsPy.same($0.0, "note") }) { pairs[at].1 = note } else { pairs.append(("note", note)) }
                    out[k] = .obj(pairs)
                }
                continue
            }
            out.append(m)
            if let idKey { byId[idKey] = out.count - 1 }
            if let spot { bySpot[spot, default: []].append(out.count - 1) }
        }
        return out
    }
    /// 开着同步时的去重（条文 5.7、7.4 第 5 项）：编号相同的只留先来的；同一页上矩形差在千分之一以内的，文字为空的并进有文字的，
    /// 文字相同的留一条，文字不同的都留下。并掉的由 `CoreSync.markChanges` 记删除（条文 7.4 第 5 项）
    static func dedupeSynced(_ highlights: [PJ]) -> [PJ] {
        func note(_ m: PJ) -> String { m.get("note").string ?? "" }
        struct Bucket: Hashable { let page: String; let count: Int }
        func coordinates(_ m: PJ) -> [Int64]? {
            guard let rects = m.get("rects").array, !rects.isEmpty else { return nil }
            var values: [Int64] = []
            values.reserveCapacity(4 * rects.count)
            for r in rects {
                for key in ["x", "y", "w", "h"] {
                    switch r.get(key) {
                    case .int(let i) where i > -1_000_000_000 && i < 1_000_000_000: values.append(Int64(i) * SyncOrder.unit)
                    case .float(let d) where d.isFinite && abs(d) < 1e9: values.append(SyncOrder.encode(d))
                    default: return nil
                    }
                }
            }
            return values
        }
        func withNote(_ m: PJ, _ n: PJ) -> PJ {
            guard case .obj(var o) = m else { return m }
            if let i = o.firstIndex(where: { DocsPy.same($0.0, "note") }) { o[i].1 = n } else { o.append(("note", n)) }
            return .obj(o)
        }
        var out: [PJ] = [], boxes: [[Int64]] = []
        var byID: [[UInt8]: Int] = [:], buckets: [Bucket: [Int]] = [:]
        for m in highlights {
            let id = m.get("id").string.flatMap { $0.isEmpty ? nil : Array($0.utf8) }
            if let id, let k = byID[id] {
                if note(out[k]).isEmpty, !note(m).isEmpty { out[k] = withNote(out[k], m.get("note")) }
                continue
            }
            let coords = coordinates(m) ?? []
            let key = Bucket(page: m.get("page").dumps(), count: coords.count)
            let same = (buckets[key] ?? []).filter { k in zip(boxes[k], coords).allSatisfy { abs($0 - $1) <= 1000 } }
            if !same.isEmpty {
                if note(m).isEmpty || same.contains(where: { DocsPy.same(note(out[$0]), note(m)) }) { continue }
                if let k = same.first(where: { note(out[$0]).isEmpty }) {
                    if let oldID = out[k].get("id").string { byID[Array(oldID.utf8)] = nil }
                    if let id { byID[id] = k }
                    out[k] = m; boxes[k] = coords
                    continue
                }
            }
            if let id { byID[id] = out.count }
            if !coords.isEmpty { buckets[key, default: []].append(out.count) }
            out.append(m); boxes.append(coords)
        }
        return out
    }

    func docAnnotations(_ id: String, revision: Bool = false) throws -> PJ {
        if let m = try docs.paperMapping(id) {
            return .obj([("doc_id", .str(id))] + (try annotations(m["paper_id"]?.string ?? "", revision: revision)))
        }
        let fields = try markFields(docAnnotationsFile(id), revision: revision)
        return .obj([("doc_id", .str(id)), ("paper_id", .null)] + fields)
    }
    func saveDocAnnotations(_ id: String, _ highlights: PJ, base: PJ = .null, revision: String? = nil) throws -> PJ {
        if let m = try docs.paperMapping(id) {
            return try saveAnnotations(m["paper_id"]?.string ?? "", highlights, base: base, revision: revision)
        }
        return try writeAnnotations(docAnnotationsFile(id), ("doc_id", id), highlights, base, revision)
    }

    // ---------- 改阅读稿里的一段（r_doc_paragraph）----------
    // PaperBuilds._check_write：开发实例不写正式的书库
    func checkWrite() throws {
        guard docs.dev else { return }
        func resolve(_ p: String) -> String { let e = DocsPy.expandUser(p); return (try? DocsPy.realPath(e)) ?? e }
        if lib.products != nil { return }   // 只写应用自己的目录
        try FolderLibrary.checkPreviewWrite(app, root: lib.root)
        if resolve(lib.root) == resolve(PaperLib.defaultRoot) {
            throw ApiError(403, "开发实例不写入正式的 Paper Library（测试请把 READER_PAPER_LIBRARY 指到一份复本）", ["dev_blocked": true])
        }
    }
    private static let paraSplit = PLRe("(\\n[ \\t]*\\n+)")
    func editParagraph(_ id: String, _ body: PJ) throws -> PJ {
        let old = try CoreDocs.needStr("old", body.get("old"), 200000)
        let new = PLPy.strip(try CoreDocs.needStr("text", body.get("text"), 200000))
        if new.isEmpty || PLPy.contains(new, "\n\n") { throw ApiError(400, "改后的一段不能是空的，也不能有空行") }
        let row = try docs.require(id)
        if try docs.paperOf(id) != nil { try checkWrite() }
        let f = CoreDocs.nonEmpty(row, "path").map { p -> String in
            let ps = DocsPy.parts(p)
            return (DocsPy.hasPrefix(p, "/") ? "/" : "") + ps.joined(separator: "/")
        } ?? docs.dataPath("imports", id + ".md")
        // 开发实例的数据是从正式版复制来的，文档记录里的路径还指着正式的阅读稿：开发实例只许改自己数据目录里的文件
        if docs.dev {
            let real = try DocsPy.realPath(DocsPy.hasPrefix(f, "/") ? f : DocsPy.join(FileManager.default.currentDirectoryPath, f))
            if !DocsPy.hasPrefix(real, DocsPy.rstrip(docs.dataRoot, "/") + "/") { throw ApiError(403, "开发实例不改正式的阅读稿", ["dev": true]) }
        }
        let bytes: Data
        do { bytes = try DocsPy.readBytes(f) } catch let e as DocsOSError { throw ApiError(404, "无法读取阅读稿：\(e.pythonText)") }
        let raw = String(decoding: bytes, as: UTF8.self)
        if let why = Self.utf8Error(bytes) { throw docsServerError(why) }
        var parts = Self.paraSplit.split(raw)                 // 段落与段落之间的空行一并留着，原样拼回去
        let want = PLPy.noSpace(old)
        var hits: [Int] = []
        if !want.isEmpty { for i in stride(from: 0, to: parts.count, by: 2) where PLPy.same(PLPy.noSpace(parts[i]), want) { hits.append(i) } }
        if hits.count != 1 { throw ApiError(409, hits.isEmpty ? "找不到要改的那一段" : "有不止一段和它一样，没法确定改哪一段", ["matches": hits.count]) }
        if PLPy.same(PLPy.noSpace(parts[hits[0]]), PLPy.noSpace(new)) { return .obj([("ok", .bool(true)), ("changed", .bool(false))]) }
        let dir = DocsPy.parent(f), name = DocsPy.name(f)
        let backupName = name + ".reader-backup-\(Int(Date().timeIntervalSince1970 * 1000))"
        // shutil.copyfile：只抄内容
        do { try Self.atomicCopyless(bytes, to: dir + "/" + backupName) } catch let e as DocsOSError { throw docsServerError(e.pythonText) }
        let prefix = name + ".reader-backup-"
        let olds = (DocsPy.listDir(dir) ?? []).filter { DocsPy.hasPrefix($0, prefix) }.sorted { DocsPy.less($0, $1) }
        for n in olds.dropLast(3) { unlink(dir + "/" + n) }   // 只留最新三份
        parts[hits[0]] = new
        do { try Self.atomicWrite(f, Data(parts.joined().utf8)) } catch let e as DocsOSError { throw docsServerError(e.pythonText) }
        try app.sync?.mark("docs", id, "draft")                 // 只写了文件，没有动 docs 表，触发器看不到
        try docs.event("library", "改了一段阅读稿：\(row.str("title") ?? "None")")
        return .obj([("ok", .bool(true)), ("changed", .bool(true)), ("backup", .str(backupName))])
    }
    // 直接写到目的地（shutil.copyfile 不经过暂存文件）
    private static func atomicCopyless(_ data: Data, to path: String) throws {
        let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { throw DocsOSError(code: errno, path: path) }
        defer { close(fd) }
        var off = 0, failed: Int32 = 0
        data.withUnsafeBytes { raw in
            while off < raw.count {
                let n = write(fd, raw.baseAddress! + off, raw.count - off)
                if n < 0 { if errno == EINTR { continue }; failed = errno; break }
                off += n
            }
        }
        if failed != 0 { throw DocsOSError(code: failed, path: path) }
    }

    // ---------- 阅读稿里的图（Docs.asset、PaperLib.library_file）----------
    private static let reLibHTML = PLRe("(summary|bilingual[\(DocsPy.W).\\-]*)\\.html", i: true)
    private static let reLibAssets = PLRe("(bilingual_assets[\(DocsPy.W).\\-]*|assets|figures)", i: true)
    // os.path.splitext 的扩展名（开头的点不算）
    static func splitExt(_ name: String) -> String {
        let a = Array(name.unicodeScalars)
        guard let dot = a.lastIndex(of: "."), a[..<dot].contains(where: { $0 != "." }) else { return "" }
        return DocsPy.str(a[dot...])
    }
    // 论文文件夹里可以直接给界面的文件：summary.html、bilingual*.html，以及 bilingual_assets_*/ 里的图
    func libraryFile(_ pid: String, _ name: String) throws -> (String, String) {
        let source = try lib.paperDir(pid)
        if name.isEmpty || DocsPy.hasPrefix(name, "/") || name.unicodeScalars.contains("\\") { throw ApiError(400, "文件名不对") }
        let parts = DocsPy.split(name, "/")
        if parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || DocsPy.hasPrefix($0, ".") }) { throw ApiError(403, "只能读取这篇文献文件夹里的文件") }
        let ext = Self.splitExt(parts[parts.count - 1]).lowercased()
        let ctype: String
        if parts.count == 1, Self.reLibHTML.fullmatch(parts[0]) != nil { ctype = "text/html; charset=utf-8" }
        else if let t = Self.assetExt[ext], parts.count == 2, Self.reLibAssets.fullmatch(parts[0]) != nil { ctype = t }
        else { throw ApiError(403, "只提供这篇文献的摘要页、对照页与对照稿的图片") }
        let local = lib.products?.existing(pid)
        let d = local.flatMap { PLFile.exists($0 + "/" + name) ? $0 : nil } ?? source
        let target = try DocsPy.realPath(d + "/" + name), base = try DocsPy.realPath(d)
        guard DocsPy.hasPrefix(target, base + "/"), DocsPy.isFile(target) else { throw ApiError(404, "找不到文件：" + name) }
        return (target, ctype)
    }
    // 文档所在文件夹以内的图片。p：查询里的 p（没有给是 nil）
    func asset(_ id: String, _ p: String?) throws -> (String, String) {
        let row = try docs.require(id)
        if let pid = try docs.paperOf(id) {
            do { return try libraryFile(pid, Self.unquote(p ?? "")) }
            catch let e as ApiError { throw ApiError(e.status, e.message) }            // Python 这里只留状态码和话，附加字段不带
            catch { throw ApiError(404, "找不到图片：\(p ?? "None")") }
        }
        guard let path = CoreDocs.nonEmpty(row, "path") else { throw ApiError(404, "导入的文字没有附带图片") }
        guard let p, !p.isEmpty else { throw ApiError(400, "需要 p（图片的相对路径）") }
        let base = try DocsPy.normPath(DocsPy.dirname(path))
        for cand in [p, Self.unquote(p)] {
            if cand.unicodeScalars.contains("\0") { throw docsServerError("lstat: embedded null character in path") }      // realpath 的原话
            let target = try DocsPy.normPath(DocsPy.join(base, cand))
            if !DocsPy.hasPrefix(target, base + "/") { throw ApiError(403, "只能读取这篇文档所在文件夹以内的图片") }
            guard let ctype = Self.assetExt[DocsPy.suffix(target).lowercased()] else { throw ApiError(403, "只提供图片文件") }
            if DocsPy.isFile(target) { return (target, ctype) }
        }
        throw ApiError(404, "找不到图片：\(p)")
    }

    // 繁体 → 简体（FilesSimplified.swift）。公开出来给 tools/files/check 逐条对 Python 的 opencc
    public static func simplified(_ text: String) -> String { FilesSimplified.convert(text) }

    // 不是有效的 UTF-8 时 Python 的原话（位置、原因照 CPython 的解码器）；有效回 nil
    static func utf8Error(_ data: Data) -> String? {
        let b = [UInt8](data), n = b.count
        func cont(_ x: UInt8) -> Bool { x & 0xC0 == 0x80 }
        func msg(_ start: Int, _ end: Int, _ why: String) -> String {
            end == start + 1 ? String(format: "'utf-8' codec can't decode byte 0x%02x in position %d: %@", b[start], start, why)
                             : "'utf-8' codec can't decode bytes in position \(start)-\(end - 1): \(why)"
        }
        var i = 0
        while i < n {
            let c = b[i]
            if c < 0x80 { i += 1; continue }
            let left = n - i
            if c < 0xC2 || c >= 0xF5 { return msg(i, i + 1, "invalid start byte") }
            let tail = "unexpected end of data", badc = "invalid continuation byte"
            if c < 0xE0 {
                if left < 2 { return msg(i, n, tail) }
                if !cont(b[i + 1]) { return msg(i, i + 1, badc) }
                i += 2
            } else if c < 0xF0 {
                if left < 2 { return msg(i, n, tail) }
                let c2 = b[i + 1]
                if !cont(c2) || (c2 < 0xA0 ? c == 0xE0 : c == 0xED) { return msg(i, i + 1, badc) }
                if left < 3 { return msg(i, n, tail) }
                if !cont(b[i + 2]) { return msg(i, i + 2, badc) }
                i += 3
            } else {
                if left < 2 { return msg(i, n, tail) }
                let c2 = b[i + 1]
                if !cont(c2) || (c2 < 0x90 ? c == 0xF0 : c == 0xF4) { return msg(i, i + 1, badc) }
                if left < 3 { return msg(i, n, tail) }
                if !cont(b[i + 2]) { return msg(i, i + 2, badc) }
                if left < 4 { return msg(i, n, tail) }
                if !cont(b[i + 3]) { return msg(i, i + 3, badc) }
                i += 4
            }
        }
        return nil
    }

    // ---------- 给系统控件直接读的本地文件 ----------
    // 认得的路径：paperlib/papers/{pid}/pdf、docs/{id}/pdf、docs/{id}/asset（查询 p）。接口会回 200 的时候给文件地址，否则 nil
    public func resourceURL(_ path: String, query: [String: String]) -> URL? {
        let p = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let file: String? = docs.sync {
            if let a = LocalBackend.match(["paperlib", "papers", "{pid}", "pdf"], p), let pid = a["pid"], CoreFiles.paperIdOK(pid) { return try? paperPDF(pid, .resource, file: query["file"]) }
            if let a = LocalBackend.match(["docs", "{id}", "pdf"], p), let id = a["id"], CoreFiles.docIdOK(id) { return try? docPDF(id, .resource) }
            if let a = LocalBackend.match(["docs", "{id}", "asset"], p), let id = a["id"], CoreFiles.docIdOK(id) { return (try? asset(id, query["p"]))?.0 }
            return nil
        }
        guard let file, DocsPy.isFile(file) else { return nil }
        return URL(fileURLWithPath: file)
    }
    private static let reDocID = DocsPy.Regex("^[di]_[0-9a-f]{12}\\z")
    static func docIdOK(_ id: String) -> Bool { reDocID.match(id) != nil }
    static func paperIdOK(_ pid: String) -> Bool { !pid.hasSuffix("\n") && PaperLib.idOK(pid) }
}
