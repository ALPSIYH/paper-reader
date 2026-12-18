import Foundation
#if canImport(PDFKit)
import PDFKit
#endif

// 普通的 PDF 文件夹作为书库（G5）。没有 si 书库的人：选一个放 PDF 的文件夹，就能列出、转换、阅读、朗读。
// 做法：在阅读器自己的数据文件夹里给这个文件夹建一份索引（<数据文件夹>/folder-library/<文件夹路径的指纹>/papers/<id>/），
// 格式和书库的一篇相同（meta.json、pdfs/），所以列表、详情、转换、摘要都走原来的路。
//   - 用户的文件夹只读：不在里面写、改、删任何东西。pdfs/ 里放的是指向原文件的链接，不复制。
//   - 阅读稿、全文、摘要等产物写在索引这一侧，属于阅读器自己的数据。
//   - id 由相对路径算出；文件改名或移走后，那一篇的索引文件夹改名成 .removed-<id> 收起来（产物不删），文件回来时再恢复。
//   - 题名、作者、年份：先看文件名（「作者 - 2020 - 题名」「作者 (2020) 题名」「作者_2020_题名」），再看 PDF 自带的信息，都没有就用文件名。
// 配置（tts_config.json）：library_kind＝"folder" 且 pdf_folder_root 不是空的。环境变量 READER_PAPER_LIBRARY 仍然最优先（测试用）。
// 接口：GET library、PUT library {kind: "si"｜"folder", path}、POST library/rescan。换书库要重新启动才生效。
//       GET setup：首次启动引导要看的两件事（书库、密钥）做完没有（G4）。
enum FolderLibrary {
    static let limit = 20_000

    static func folder(_ app: CoreApp) -> String? {
        let cfg = { (k: String) in CoreSpeech.shared(app).cfgGet(k).string ?? "" }
        guard cfg("library_kind") == "folder", !cfg("pdf_folder_root").isEmpty else { return nil }
        return (cfg("pdf_folder_root") as NSString).expandingTildeInPath
    }
    static func shadowRoot(_ app: CoreApp, _ folder: String) -> String {
        shadowRoot(app.dataDir, folder)
    }
    static func shadowRoot(_ data: URL, _ folder: String) -> String {
        let real = (try? DocsPy.realPath(folder)) ?? folder
        return data.appendingPathComponent("folder-library").appendingPathComponent(String(DocsPy.sha1Hex(real).prefix(12))).path
    }
    // 书库的根：测试用的环境变量 → 普通文件夹的索引 → 配置里的书库路径 → SI_LIBRARY_ROOT → 默认位置
    static func resolveRoot(_ app: CoreApp) -> String {
        let env = ProcessInfo.processInfo.environment
        func pick(_ s: String?) -> String? { (s ?? "").isEmpty ? nil : s }
        if !PreviewServices.previewBundle, let e = pick(env["READER_PAPER_LIBRARY"]) { return e }
        if let f = folder(app) { return shadowRoot(app, f) }
        if let configured = pick(CoreSpeech.shared(app).cfgGet("paper_library_root").string) { return configured }
        if PreviewServices.previewBundle {
            return app.dataDir.appendingPathComponent("PreviewLibrary").path
        }
        return pick(env["SI_LIBRARY_ROOT"]) ?? PaperLib.defaultRoot
    }

    // 预览版只向自身的普通文件夹索引写入。手选的 SI 书库无论位于哪里，都按只读处理。
    static func localIndex(_ root: String, data: URL, folder: String?) -> Bool {
        guard let folder, root == shadowRoot(data, folder) else { return false }
        guard let local = try? DocsPy.realPath(data.path) else { return false }
        return (try? DocsPy.realPath(root + "/papers")) == local + "/folder-library/" + (root as NSString).lastPathComponent + "/papers"
    }
    static func checkPreviewWrite(_ app: CoreApp, root: String) throws {
        guard PreviewServices.previewBundle else { return }
        guard localIndex(root, data: app.dataDir, folder: folder(app)) else {
            throw ApiError(403, "外部书库只供读取。要生成或修改阅读稿，请在设置中选择普通 PDF 文件夹并重启。")
        }
    }

    static func paperId(_ rel: String) -> String { "f_" + String(DocsPy.sha1Hex(rel.precomposedStringWithCanonicalMapping).prefix(16)) }

    // ---------- 题名、作者、年份 ----------
    static let rxDashed = RP.RX("^(.+?)\(RP.W)*[-_–—]\(RP.W)*\\(?((?:19|20)[0-9]{2})[a-z]?\\)?\(RP.W)*[-_–—]\(RP.W)*(.+)\\z")
    static let rxSpaced = RP.RX("^(.+?)[\(RP.wsIn)._,-]*\\(?((?:19|20)[0-9]{2})[a-z]?\\)?[\(RP.wsIn)._,-]+(.+)\\z")
    static let rxYear = RP.RX("(?<![0-9])((?:19|20)[0-9]{2})(?![0-9])")
    static let rxJunkTitle = RP.RX("^(?:microsoft word|untitled|document[0-9]*|slide ?[0-9]*|powerpoint|无标题|未命名)|\\.(?:pdf|docx?|tex|dvi|indd|qxd|pptx?)\\z", i: true)
    static let rxHasCJK = RP.RX("[\(RP.cjkSet)]")
    static func clean(_ s: String) -> String { RP.trim(RP.collapse(s.replacingOccurrences(of: "_", with: " "))) }
    struct Guess { var title = "", authors: [String] = [], year = 0 }
    static func fromName(_ stem: String) -> Guess {
        var g = Guess()
        let ns = stem as NSString
        for rx in [rxDashed, rxSpaced] {
            guard let m = rx.first(stem) else { continue }
            let a = clean(ns.substring(with: m.range(at: 1))), t = clean(ns.substring(with: m.range(at: 3)))
            // 作者那一段要像人名：不太长、没有数字
            guard !a.isEmpty, a.utf16.count <= 80, !a.unicodeScalars.contains(where: { $0.value >= 0x30 && $0.value <= 0x39 }), t.utf16.count >= 3 else { continue }
            g.authors = splitAuthors(a); g.year = Int(ns.substring(with: m.range(at: 2))) ?? 0; g.title = t
            return g
        }
        if let m = rxYear.first(stem) { g.year = Int(ns.substring(with: m.range(at: 1))) ?? 0 }
        g.title = clean(stem)
        return g
    }
    static let rxAuthorSep = RP.RX("\(RP.W)*(?:;|；|、|&|\(RP.W)and\(RP.W)|\(RP.W)et al\\.?|,(?=\(RP.W)*[^,]+\(RP.W)[^,]+))\(RP.W)*", i: true)
    static func splitAuthors(_ s: String) -> [String] {
        let marked = rxAuthorSep.replace(s) { _ in "\u{1}" }
        return marked.components(separatedBy: "\u{1}").map { RP.trim($0) }.filter { !$0.isEmpty }
    }
    static func goodTitle(_ t: String) -> Bool {
        let n = t.utf16.count
        return n >= 10 && n <= 300 && !rxJunkTitle.test(t) && (t.contains(" ") || rxHasCJK.test(t))
    }
    static func guess(path: String, stem: String) -> Guess {
        var g = fromName(stem)
        let named = !g.authors.isEmpty
        #if canImport(PDFKit)
        if !named, let doc = PDFDocument(url: URL(fileURLWithPath: path)), let attrs = doc.documentAttributes {
            if let t = (attrs[PDFDocumentAttribute.titleAttribute] as? String).map(clean), goodTitle(t) { g.title = t }
            if let a = (attrs[PDFDocumentAttribute.authorAttribute] as? String).map(clean), !a.isEmpty, a.utf16.count <= 200 { g.authors = splitAuthors(a) }
            if g.year == 0, let d = attrs[PDFDocumentAttribute.creationDateAttribute] as? Date {
                let y = Calendar(identifier: .gregorian).component(.year, from: d)
                if (1900...2100).contains(y) { g.year = y }
            }
        }
        #endif
        if g.title.isEmpty { g.title = stem }
        return g
    }

    // ---------- 同步 ----------
    struct Result { var total = 0, added = 0, restored = 0, removed = 0, truncated = false, missing = false
        var json: [String: Any] { ["total": total, "added": added, "restored": restored, "removed": removed, "truncated": truncated, "folder_missing": missing] } }
    private static let lock = NSLock()

    static func pdfs(in folder: String) -> (list: [String], truncated: Bool) {
        var out: [String] = []
        let base = URL(fileURLWithPath: folder, isDirectory: true)
        guard let en = FileManager.default.enumerator(at: base, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return ([], false) }
        let prefix = base.standardizedFileURL.path.hasSuffix("/") ? base.standardizedFileURL.path : base.standardizedFileURL.path + "/"
        for case let u as URL in en {
            guard u.pathExtension.lowercased() == "pdf", (try? u.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            let p = u.standardizedFileURL.path
            guard p.hasPrefix(prefix) else { continue }
            out.append(String(p.dropFirst(prefix.count)))
            if out.count >= limit { return (out.sorted(), true) }
        }
        return (out.sorted(), false)
    }

    @discardableResult
    static func sync(_ app: CoreApp, folder: String) -> Result {
        lock.lock(); defer { lock.unlock() }
        var res = Result()
        let fm = FileManager.default
        let root = shadowRoot(app, folder), papers = root + "/papers"
        if PreviewServices.previewBundle && !localIndex(root, data: app.dataDir, folder: folder) { res.missing = true; return res }
        try? fm.createDirectory(atPath: papers, withIntermediateDirectories: true)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: folder, isDirectory: &isDir), isDir.boolValue else { res.missing = true; return res }   // 文件夹不在（比如外接盘没接）：什么都不动
        let found = pdfs(in: folder)
        res.truncated = found.truncated
        var keep = Set<String>()
        for rel in found.list {
            let id = paperId(rel)
            guard keep.insert(id).inserted else { continue }
            let dir = papers + "/" + id, hidden = papers + "/.removed-" + id
            let src = folder + "/" + rel
            if !fm.fileExists(atPath: dir) {
                if fm.fileExists(atPath: hidden) { try? fm.moveItem(atPath: hidden, toPath: dir); res.restored += 1 }
                else { try? fm.createDirectory(atPath: dir + "/pdfs", withIntermediateDirectories: true); res.added += 1 }
            }
            if !fm.fileExists(atPath: dir + "/meta.json") {
                let stem = ((rel as NSString).lastPathComponent as NSString).deletingPathExtension
                let g = guess(path: src, stem: stem)
                var meta: [(String, PJ)] = [("paper_id", .str(id)), ("title", .str(g.title)), ("authors", .arr(g.authors.map { .str($0) }))]
                if g.year != 0 { meta.append(("year", .int(g.year))) }
                meta.append(("source_file", .str(rel))); meta.append(("folder_library", .bool(true)))
                try? CoreFiles.atomicWrite(dir + "/meta.json", Data(CoreAudio.dumpsIndented(.obj(meta)).utf8))
            }
            // pdfs/ 里只放一个指向原文件的链接
            try? fm.createDirectory(atPath: dir + "/pdfs", withIntermediateDirectories: true)
            let link = dir + "/pdfs/" + (rel as NSString).lastPathComponent
            if (try? fm.destinationOfSymbolicLink(atPath: link)) != src {
                for old in (try? fm.contentsOfDirectory(atPath: dir + "/pdfs")) ?? [] where (try? fm.destinationOfSymbolicLink(atPath: dir + "/pdfs/" + old)) != nil { try? fm.removeItem(atPath: dir + "/pdfs/" + old) }
                try? fm.createSymbolicLink(atPath: link, withDestinationPath: src)
            }
        }
        // 文件不在了的：索引文件夹收起来（改名，不删）
        for name in (try? fm.contentsOfDirectory(atPath: papers)) ?? [] where name.hasPrefix("f_") && !keep.contains(name) {
            var to = papers + "/.removed-" + name
            if fm.fileExists(atPath: to) { to += "-" + String(Int(Date().timeIntervalSince1970)) }
            if (try? fm.moveItem(atPath: papers + "/" + name, toPath: to)) != nil { res.removed += 1 }
        }
        res.total = keep.count
        return res
    }

    // ---------- 设置 ----------
    static func view(_ app: CoreApp) -> [String: Any] {
        let speech = CoreSpeech.shared(app)
        let kind = speech.cfgGet("library_kind").string == "folder" ? "folder" : "si"
        let lib = PaperDocs(app: app).lib
        let configured = kind == "folder" ? (speech.cfgGet("pdf_folder_root").string ?? "") : (speech.cfgGet("paper_library_root").string ?? "")
        // 现在真正在用的（启动时定的）和配置里写的可能不同：换了之后要重新启动
        let active = lib.root
        let wanted = (resolveRoot(app) as NSString).expandingTildeInPath
        // 主题、项目和已打开的文献里，有多少篇不在现在这个书库里（换过书库、或书库里删了）。数据都留着，换回原来的书库就又对得上
        var orphanPapers = 0, orphanDocs = 0
        if lib.available() {
            let have = Set(lib.index().papers.map { $0.id })
            for r in (try? app.db.all("SELECT DISTINCT paper_id FROM collection_papers")) ?? [] { if let id = r.str("paper_id"), !have.contains(id) { orphanPapers += 1 } }
            for m in (try? PaperDocs(app: app).map()) ?? [] where !have.contains(m.paperId) { orphanDocs += 1 }
        }
        return ["kind": kind, "path": configured.isEmpty ? NSNull() as Any : configured, "active_root": active, "available": lib.available(),
                "papers": lib.available() ? lib.index().papers.count : 0, "restart_required": wanted != active,
                "not_in_library": ["collection_papers": orphanPapers, "docs": orphanDocs],
                "env_override": !PreviewServices.previewBundle && !(ProcessInfo.processInfo.environment["READER_PAPER_LIBRARY"] ?? "").isEmpty]
    }
    static func set(_ app: CoreApp, _ body: PJ) throws -> [String: Any] {
        guard let kind = body.get("kind").string, kind == "si" || kind == "folder" else { throw ApiError(400, "kind 只能是 si 或 folder") }
        var path = ""
        if !body.get("path").isNull {
            guard let s = body.get("path").string else { throw ApiError(400, "path 必须是文字") }
            path = RP.trim(s)
        }
        if kind == "folder" && path.isEmpty { throw ApiError(400, "要选一个放 PDF 的文件夹") }
        var pairs: [(String, PJ?)] = []
        if !path.isEmpty {
            let full = (path as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            guard full.hasPrefix("/"), FileManager.default.fileExists(atPath: full, isDirectory: &isDir), isDir.boolValue else { throw ApiError(400, "找不到这个文件夹") }
            if kind == "si" && !PLFile.isDir(full + "/papers") { throw ApiError(400, "这个文件夹不是书库（里面没有 papers 文件夹）。只有 PDF 的文件夹请选「普通文件夹」") }
            if kind == "folder" && full.hasPrefix(app.dataDir.path) { throw ApiError(400, "不能选阅读器自己的数据文件夹") }
            pairs.append((kind == "folder" ? "pdf_folder_root" : "paper_library_root", .str(path)))
        } else { pairs.append(("paper_library_root", nil)) }          // si 而且没给路径：回到默认位置
        pairs.append(("library_kind", kind == "folder" ? .str("folder") : nil))
        CoreAudio.shared(app).putConfig(pairs)
        var out = view(app)
        if kind == "folder", let f = folder(app) { out["scan"] = sync(app, folder: f).json }
        _ = try? CoreDocs.shared(app).event("library", kind == "folder" ? "书库改为普通文件夹（重新启动后生效）" : "书库位置已修改（重新启动后生效）")
        return out
    }
}

extension CoreRoutes {
    static func registerLibrary(_ b: LocalBackend, _ app: CoreApp) {
        let core = CoreDocs.shared(app)
        @Sendable func json(_ o: Any) -> BackendResponse { var r = BackendResponse.json(200, o); r.headers["cache-control"] = "no-store"; return r }
        // 启动时把文件夹和索引对一遍（在后台，不挡启动）
        if let f = FolderLibrary.folder(app) { DispatchQueue.global(qos: .utility).async { FolderLibrary.sync(app, folder: f) } }
        // 首次启动引导用（G4）：书库选好了没有、默认的模型服务商填了密钥没有。两项都好了 done 才是 true
        b.register("GET", "setup") { _, _ in
            let lib = FolderLibrary.view(app)
            let reg = LLMRegistry.shared(app)
            let p = reg.provider(for: .ask)
            let libOK = (lib["available"] as? Bool) == true, keyOK = reg.configured(p)
            return json(["done": libOK && keyOK,
                         "steps": [["id": "library", "name": "选择书库", "done": libOK], ["id": "key", "name": "填写模型服务的密钥", "done": keyOK]],
                         "library": lib, "model": ["provider": p.id, "name": p.name, "configured": keyOK],
                         "keychain_service": LLMKeychain.service])
        }
        b.register("POST", "library/chapters") { req, _ in try json(BookIntake.apply(app, req.docsJSON())) }
        b.register("GET", "library") { _, _ in json(FolderLibrary.view(app)) }
        b.register("PUT", "library") { req, _ in let body = try req.docsJSON(); return try core.sync { json(try FolderLibrary.set(app, body)) } }
        b.register("POST", "library/rescan") { _, _ in
            guard let f = FolderLibrary.folder(app) else { throw ApiError(409, "现在的书库不是普通文件夹，不需要重新扫描") }
            let r = FolderLibrary.sync(app, folder: f)
            _ = PaperDocs(app: app).lib.index(force: true)
            return json(["scan": r.json, "library": FolderLibrary.view(app)])
        }
    }
}
