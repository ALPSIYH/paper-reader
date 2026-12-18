import Foundation

// 转换稿和书库条目之间的关联。打开与重新生成均经 CoreFiles.ensure 写稿与重映射笔记。
// ImportsText 负责将对照稿转换为文献套件格式及提取中文题名。
extension PaperDocs {
    // 这篇文档的对应记录（meta 表的 paperdoc:<文档 id>）；没有、坏了、没有 paper_id 都回 nil
    func importsMapping(_ docId: String) throws -> PJ? {
        guard let text = try app.db.val("SELECT value FROM meta WHERE key=?", ["paperdoc:" + docId]) as? String, let v = PJ.parse(text), case .obj = v, v.get("paper_id").truthy else { return nil }
        return v
    }
    private func saveMapping(_ docId: String, _ m: PJ) throws {
        try app.db.run("INSERT INTO meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", ["paperdoc:" + docId, m.dumps()])
    }
    // PDF 在书库的 papers/<库 id>/ 里：回库 id
    func importsPaperForPDF(_ pdfPath: String) -> String? {
        guard let root = try? DocsPy.realPath(DocsPy.expandUser(lib.root)), let p = try? DocsPy.realPath(DocsPy.expandUser(pdfPath)) else { return nil }
        let base = root + "/papers/"
        guard PLPy.hasPrefix(p, base) else { return nil }
        let parts = String(p.dropFirst(base.count)).split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }
        let pid = String(parts[0])
        return PLFile.isDir(base + pid) ? pid : nil
    }
    private static let sourcePdfRe = PLRe("^source_pdf:\\s*(\".*?\")\\s*$", m: true)
    // 转换结果 .md 文件头的 source_pdf（只读开头 4 KB）。不是阅读器转换的回 nil
    static func importsSourcePDF(_ mdPath: String) -> String? {
        guard let fh = FileHandle(forReadingAtPath: mdPath) else { return nil }
        defer { try? fh.close() }
        // open(…, errors="ignore").read(4096)：读 4096 个字，坏的字节丢掉。多读一些字节再截
        let data = fh.readData(ofLength: 4096 * 4)
        var text = String.UnicodeScalarView()
        for u in String(decoding: data, as: UTF8.self).unicodeScalars where u.value != 0xFFFD { text.append(u); if text.count >= 4096 { break } }
        let head = PLPy.universalNewlines(String(text))
        guard PLPy.hasPrefix(head, "---"), PLPy.contains(head, "converter:"), PLPy.contains(head, "pdf_import") else { return nil }
        guard let m = sourcePdfRe.search(head), let lit = m.group(1), case .str(let s)? = PJ.parse(lit) else { return nil }
        return s
    }
    // 转换结果对应到书库的文献（已经对应过、或 PDF 不在书库里：不做）。回库 id
    func linkImport(_ docId: String, _ mdPath: String) throws -> String? {
        if docId.isEmpty || mdPath.isEmpty { return nil }
        if try importsMapping(docId) != nil { return nil }
        guard let src = Self.importsSourcePDF(mdPath), !src.isEmpty, let pid = importsPaperForPDF(src) else { return nil }
        let m: PJ = .obj([("paper_id", .str(pid)), ("source", .str("bilingual")), ("linked", .bool(true)), ("note", .null), ("raw", .bool(false)), ("raw_available", .bool(false)),
                          ("signature", .str("linked")), ("built_at", .str(CoreTime.nowISO()))])
        try app.db.tx { try saveMapping(docId, m) }
        return pid
    }
    // 任务队列只需要编号、来源和变更标记。复用打开文献的生成、保护、重映射及提交逻辑。
    func importsEnsure(_ pid: String, force: Bool, raw: Bool?) throws -> (docId: String, source: String, changed: Bool) {
        let files = CoreFiles.shared(app)
        return try files.docs.sync {
            let (row, info) = try files.ensure(pid, force: force, raw: raw)
            guard let id = row?.str("id"), let source = info["source"] as? String else {
                throw ApiError(409, "未能读取更新后的阅读稿")
            }
            return (id, source, info["changed"] as? Bool ?? false)
        }
    }

    // MARK: 一篇文献的阅读稿只认书库条目里那一份（T5）

    struct StoredDraft { let name: String, assetsName: String, images: Int }
    // 转换程序写出的阅读稿（mdPath，图片在同一文件夹的 assets/）存进书库条目：bilingual_en_zh_<日期>.md 与 bilingual_assets_<日期>/。
    // 同一天已经有：加字母（b、c…），旧的不动
    func storeDraft(_ pid: String, mdPath: String, date: String, info: PaperLib.Detail, pdf: String) throws -> StoredDraft {
        guard let bytes = PLFile.bytes(mdPath) else { throw JobsPyError(type: "FileNotFoundError", message: ImportsFS.osError(ENOENT, mdPath)) }
        guard let mdText = String(data: bytes, encoding: .utf8) else { throw JobsPyError(type: "UnicodeDecodeError", message: "'utf-8' codec can't decode") }
        let md = PLPy.universalNewlines(mdText)
        let srcAssets = ImportsFS.parent(mdPath) + "/assets"
        let d = try lib.writeDir(pid)
        guard let suffix = ["", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k"].first(where: { !PLFile.exists(d + "/bilingual_en_zh_\(date)\($0).md") && !PLFile.exists(d + "/bilingual_assets_\(date)\($0)") }) else {
            throw ApiError(409, "今日为这篇生成阅读稿的次数已达上限")
        }
        let name = "bilingual_en_zh_\(date)\(suffix).md", assetsName = "bilingual_assets_\(date)\(suffix)"
        var nImg = 0
        if PLFile.isDir(srcAssets), let items = PLFile.scan(srcAssets), !items.isEmpty {
            guard mkdir(d + "/" + assetsName, 0o777) == 0 else { throw JobsPyError(type: ImportsFS.errorType(errno), message: ImportsFS.osError(errno, d + "/" + assetsName)) }
            for e in items.sorted(by: { PLPy.less($0.name, $1.name) }) where e.isFile {
                try JobsFiles.copy(e.path, d + "/" + assetsName + "/" + e.name)
                nImg += 1
            }
        }
        let text = ImportsText.readerMdToSuite(md, title: info.title, titleZh: info.json["title_zh"] as? String ?? "", doi: info.doi, pdfName: PLFile.basename(pdf), date: date, assetsDir: assetsName)
        try JobsFiles.writeViaTemp(d + "/" + name, temp: d + "/.\(name).\(ProcessInfo.processInfo.processIdentifier).tmp", text)
        return StoredDraft(name: name, assetsName: assetsName, images: nImg)
    }

    // 开发实例不写正式的书库（与 JobsBuilds.checkWrite 同一条）
    private func checkLibraryWrite() throws {
        guard CoreDocs.shared(app).dev else { return }
        func resolve(_ p: String) -> String { let e = DocsPy.expandUser(p); return (try? DocsPy.realPath(e)) ?? e }
        if lib.products != nil { return }   // 只写应用自己的目录
        try FolderLibrary.checkPreviewWrite(app, root: lib.root)
        if resolve(lib.root) == resolve(PaperLib.defaultRoot) {
            throw ApiError(403, "开发实例不写入正式的 Paper Library（测试请把 READER_PAPER_LIBRARY 指到一份复本）", ["dev_blocked": true])
        }
    }

    // 按文档 id 存东西的地方（改文档 id 时一起改）
    static let docIdTables = ["positions", "heard", "notes", "ask_turns", "scripts", "playlist_items"]

    // 「加入 PDF」转出来、连到书库的那份文档并进书库：
    //   1. 书库条目里没有阅读稿（或 fresh＝这是刚转换出来的）：把这份存进书库条目
    //   2. 文档改成由书库那份生成：文档 id 换成这篇文献固定的那个，阅读位置、听过的范围、笔记、问答、朗读稿、清单跟着走；
    //      旗标、等级、批注、速读稿见 carried
    // 书库条目里已经有、内容又不一样的（preferDoc 没有点名）：不动，回 conflict 让人决定。apply=false 只回打算怎么做，什么都不写。
    // 原来的转换结果文件留在原处不删。
    func adoptLinked(_ docId: String, apply: Bool, fresh: Bool = false, preferDoc: Bool = false) throws -> [String: Any] {
        guard let m = try importsMapping(docId), m.get("linked").truthy, let pid = m.get("paper_id").string else { return ["doc_id": docId, "action": "skip", "why": "不是连到书库的转换稿"] }
        var out: [String: Any] = ["doc_id": docId, "paper_id": pid]
        guard let row = try docRow(docId), let path = row.str("path"), !path.isEmpty else { out["action"] = "skip"; out["why"] = "文档记录没有路径"; return out }
        let newId = Self.docId(for: pid)
        out["new_doc_id"] = newId
        if try docRow(newId) != nil { out["action"] = "skip"; out["why"] = "这篇文献已经另有一份文档（\(newId)）"; return out }
        if let newest = try linkedDoc(pid), newest != docId { out["action"] = "skip"; out["why"] = "这篇文献连了不止一份，这份不是最新的"; return out }
        guard PLFile.isFile(path) else { out["action"] = "skip"; out["why"] = "转换结果文件不在了：" + path; return out }
        let info = try lib.detail(pid)
        let existing = try lib.bilingualFile(pid)
        var store = fresh || existing == nil
        if !store, let existing {
            // 书库那份读回来和这份逐段相同：就是同一份，不用存
            func body(_ t: String) -> [String] { DocsMD.blocks(FilesSimplified.convert(DocsPy.normalizeText(t))).map { $0.0 + " " + PLPy.oneSpace($0.1) } }
            let mine = (PLFile.textReplace(path)).map { Self.importsSourcePDF(path) != nil ? PaperLibText.bilingualToReader(ImportsText.readerMdToSuite(PLPy.universalNewlines($0), title: info.title, titleZh: "", doi: "", pdfName: "", date: "", assetsDir: "assets")) : PaperLibText.bilingualToReader($0) } ?? ""
            let theirs = PaperLibText.bilingualToReader(PLFile.textReplace(existing) ?? "")
            // 这份本来就不是阅读器转换的（是一份书库格式的复本）：以书库条目里那份为准
            let same = Self.importsSourcePDF(path) == nil || Self.tail(body(mine)) == Self.tail(body(theirs))
            out["library_has"] = PLFile.basename(existing); out["same"] = same
            if !same {
                if preferDoc { store = true } else { out["action"] = "conflict"; out["why"] = "书库条目里已经有一份内容不同的阅读稿（\(PLFile.basename(existing))）"; return out }
            }
        }
        if store, Self.importsSourcePDF(path) == nil { out["action"] = "skip"; out["why"] = "这份不是阅读器转换出来的格式，不能存进书库"; return out }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = .current; f.dateFormat = "yyyyMMdd"
        let date = f.string(from: fresh ? Date() : (PLFile.stat(path).map { Date(timeIntervalSince1970: PLFile.mtime($0)) } ?? Date()))
        out["action"] = "adopt"; out["store"] = store; if store { out["date"] = date }
        guard apply else { return out }
        if store {
            try checkLibraryWrite()
            let pdf = (try lib.pdfPath(pid)) ?? (Self.importsSourcePDF(path) ?? "")
            let s = try storeDraft(pid, mdPath: path, date: date, info: info, pdf: pdf)
            out["file"] = s.name; out["images"] = s.images
        }
        let carry = try carried(docId, pid)
        try backupCarried(docId, pid, carry)
        try app.db.tx {
            for t in Self.docIdTables { try app.db.run("UPDATE \(t) SET doc_id=? WHERE doc_id=?", [newId, docId]) }
            try app.db.run("UPDATE meta SET key=? WHERE key=?", ["sections:" + newId, "sections:" + docId])
            try app.db.run("UPDATE meta SET value=? WHERE key='current_doc' AND value=?", [PJ.str(newId).dumps(), PJ.str(docId).dumps()])
            try app.db.run("DELETE FROM meta WHERE key=?", ["paperdoc:" + docId])
            try app.db.run("UPDATE docs SET id=?, path=NULL, root=NULL WHERE id=?", [newId, docId])
            if carry.keys { try carryKeys(docId, pid) }
        }
        moveCarried(docId, newId, pid, carry)
        _ = lib.index(force: true)
        let r = try importsEnsure(pid, force: true, raw: false)
        out["source"] = r.source
        return out
    }
    // MARK: 记在旧编号下的旗标、等级、批注与速读稿跟着并进书库（条文 3.3、7.9 第 3 项）
    // 并进书库之后界面按 paper:<书库编号> 找旗标与等级，按书库编号找批注与速读稿，旧编号下的就看不到了。
    // 开着同步时旗标、等级与批注由 SyncDirty.renamed 接过去（那里连改动的时间一起记成记录），这里只搬速读稿。

    struct Carried { let keys: Bool, marks: String?, digest: String? }
    private func carried(_ old: String, _ pid: String) throws -> Carried {
        let docs = CoreDocs.shared(app), own = app.sync == nil
        let keys = try own && app.db.val("SELECT 1 FROM flags WHERE key=?1 UNION ALL SELECT 1 FROM ratings WHERE key=?1", ["doc:" + old]) != nil
        let marks = docs.dataPath("annotations", old + ".json"), digest = docs.dataPath("digests", old + ".json")
        return Carried(keys: keys, marks: own && PLFile.exists(marks) ? marks : nil, digest: PLFile.exists(digest) ? digest : nil)
    }
    // 改之前留一份：旗标、等级两张表，旧编号与书库两处的批注文件，速读稿。放在 backup/adopt-<旧编号>-<时间>/，不自动删
    private func backupCarried(_ old: String, _ pid: String, _ c: Carried) throws {
        guard c.keys || c.marks != nil || c.digest != nil else { return }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyyMMdd-HHmmss"
        let dir = CoreDocs.shared(app).dataPath("backup", "adopt-\(old)-\(f.string(from: Date()))")
        try ImportsFS.mkdirs(dir)
        if c.keys {
            var tables: [String: Any] = [:]
            for t in ["flags", "ratings"] { tables[t] = try app.db.all("SELECT * FROM \(t)").map(\.jsonReady) }
            try JSONSerialization.data(withJSONObject: tables, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: dir + "/flags_ratings.json"))
        }
        var copies: [(String, String)] = []
        if let m = c.marks { copies += [(m, "annotations_doc.json"), (CoreFiles.shared(app).annotationsFile(pid), "annotations_paper.json")] }
        if let d = c.digest { copies += [(d, "digest.json"), (d + ".bak", "digest.json.bak")] }
        for (from, name) in copies where PLFile.exists(from) { try JobsFiles.copy(from, dir + "/" + name) }
    }
    // 在换编号的交易里：两处都有的取改得晚的，一样晚的留书库那一处
    private func carryKeys(_ old: String, _ pid: String) throws {
        for (t, col) in [("flags", "color"), ("ratings", "level")] {
            guard let o = try app.db.one("SELECT \(col) AS v, updated_at FROM \(t) WHERE key=?", ["doc:" + old]) else { continue }
            let p = try app.db.one("SELECT updated_at FROM \(t) WHERE key=?", ["paper:" + pid])
            if p == nil || (o.str("updated_at") ?? "") > (p?.str("updated_at") ?? "") {
                try app.db.run("INSERT INTO \(t)(key, \(col), updated_at) VALUES(?,?,?) ON CONFLICT(key) DO UPDATE SET \(col)=excluded.\(col), updated_at=excluded.updated_at",
                               ["paper:" + pid, o["v"], o["updated_at"]])
            }
            try app.db.run("DELETE FROM \(t) WHERE key=?", ["doc:" + old])
        }
    }
    // 交易之后搬文件。做不成的留在原处（备份里也有），不让整件事失败
    private func moveCarried(_ old: String, _ newId: String, _ pid: String, _ c: Carried) {
        let files = CoreFiles.shared(app)
        if let m = c.marks {
            // 并进书库那一处：同一编号的以书库那一处为准，同一处的两条照保存时的规则去重。
            // 任一处读不出（还在下载、坏了）都不并：拿它当空的会丢掉里面的批注
            let target = files.annotationsFile(pid)
            if let mine = JobsFiles.readJSON(m)?.get("highlights").array, let theirs = PLFile.exists(target) ? JobsFiles.readJSON(target)?.get("highlights").array : [] {
                let ids = Set(theirs.compactMap { $0.get("id").string })
                do {
                    _ = try files.saveAnnotations(pid, .arr(theirs + mine.filter { !ids.contains($0.get("id").string ?? "") }))
                    unlink(m)
                } catch { NSLog("ReaderCore：[书库] %@ 的批注没有并进 %@：%@", old, pid, "\(error)") }
            } else { NSLog("ReaderCore：[书库] %@ 的批注文件读不出，没有并进 %@", old, pid) }
        }
        if let d = c.digest {
            // 书库条目还没有速读稿：这一份放进去，界面上才看得到。已经有的不覆盖，旧的一份改到新编号下留着
            if (try? checkLibraryWrite()) != nil, let previous = try? lib.summaryPath(pid), !PLFile.exists(previous), let dir = try? lib.writeDir(pid),
               JobsFiles.readJSON(d)?.get("chapters").array?.isEmpty == false, let bytes = PLFile.bytes(d) {
                do { try JobsFiles.writeViaTemp(dir + "/summary.json", temp: dir + "/.summary.json.\(ProcessInfo.processInfo.processIdentifier).tmp", String(decoding: bytes, as: UTF8.self)) }
                catch { NSLog("ReaderCore：[书库] %@ 的速读稿没有放进 %@：%@", old, pid, "\(error)") }
            }
            let to = CoreDocs.shared(app).dataPath("digests", newId + ".json")
            for (a, b) in [(d, to), (d + ".bak", to + ".bak")] where PLFile.exists(a) && !PLFile.exists(b) { rename(a, b) }
        }
    }

    // 比较两份是不是同一份：不看最前面的题录（题名、DOI、来源说明各家写法不同）和小标题的写法，只比第一个小标题之后的各段文字
    private static func tail(_ blocks: [String]) -> [String] {
        let k = blocks.firstIndex(where: { $0.hasPrefix("h2 ") || $0.hasPrefix("h3 ") }) ?? 0
        return blocks[k...].filter { $0.hasPrefix("p ") }
    }
    // 现在所有连到书库的转换稿（迁移用）
    func linkedDocIds() throws -> [String] { try map().filter { $0.linked }.map { $0.docId }.sorted() }
}

enum ImportsText {
    // 兼容 importscheck 的独立对照入口。转换规则只在 FilesText 实现。
    static func textQuality(_ pages: [(Int, String)]) -> String? { FilesText.qualityReason(pages) }
    static func fulltextToReader(_ pages: [(Int, String)]) -> String { FilesText.fulltextToReader(pages) }

    // MARK: reader_md_to_suite
    private static let frontBlock = PLRe("^\u{FEFF}?---\\r?\\n([\\s\\S]*?)\\r?\\n---\\r?\\n")
    private static let titleZhLine = PLRe("^title_zh:\\s*(.+)$", m: true)
    private static let blank = PLRe("\\n\\s*\\n")
    private static let h1 = PLRe("^#\\s+(.+)$")
    private static let heading = PLRe("^(#{1,6})\\s+(.+)$")
    private static let pageMark = PLRe("<!--\\s*p:(\\d+)\\s*-->")
    private static let refsExact = PLRe("^(references?|bibliography|works cited)$", i: true)
    private static let assetLink = PLRe("\\]\\((?:\\./)?assets/")
    private static func stripNL(_ s: String) -> String { PLPy.strip(s) { $0 == "\n" } }
    private static func barParts(_ s: String) -> [String] { s.components(separatedBy: "｜").map { PLPy.strip($0) }.filter { !$0.isEmpty } }

    // pdf_import 转出的中英对照 Markdown → 套件的 bilingual_en_zh_<日期>.md。图片路径 assets/x.png 改成 <assetsDir>/x.png
    static func readerMdToSuite(_ md: String, title titleIn: String, titleZh titleZhIn: String, doi: String, pdfName: String, date: String, assetsDir: String) -> String {
        let fm = frontBlock.match(md)
        let body = fm.map { (md as NSString).substring(from: $0.end) } ?? md
        let blocks = blank.split(body).filter { !PLPy.isBlank($0) }.map { stripNL($0) }
        // 中文题名：书目里有就用书目的；没有就用这次转换译出来的（文件头的 title_zh，或标题行「英文｜中文」的后半）。原文是中文的不重复
        let title = PLPy.strip(titleIn)
        var titleZh = PLPy.strip(titleZhIn)
        if titleZh.isEmpty {
            if let fm, let m = titleZhLine.search(fm.group(1) ?? "") {
                var v = PLPy.strip(m.group(1) ?? "")
                let u = Array(v.unicodeScalars)
                if u.count >= 2, u.first == u.last, u[0] == "\"" || u[0] == "'" {
                    let inner = PLPy.str(u[1..<(u.count - 1)])
                    if u[0] == "\"" { if case .str(let s)? = PJ.parse(v) { v = s } else { v = PJ.parse(v).map { JobsPy.str($0) } ?? inner } }
                    else { v = inner.replacingOccurrences(of: "''", with: "'") }
                }
                titleZh = PLPy.strip(v)
            }
            if titleZh.isEmpty {
                for blk in blocks {
                    if let m = h1.match(blk), !blk.contains("\n") {
                        titleZh = barParts(m.group(1) ?? "").dropFirst().first { PaperLibText.isZh($0) } ?? ""
                        break
                    }
                }
            }
        }
        if !PaperLibText.isZh(titleZh) || PaperLibText.isZh(title) || DocsPy.same(titleZh, title) { titleZh = "" }
        var head = ["# " + title + (titleZh.isEmpty ? "" : "｜" + titleZh), ""]
        if !doi.isEmpty { head += ["DOI: https://doi.org/" + doi, ""] }
        let d = Array(date.unicodeScalars)
        head += ["来源 PDF：`\(pdfName)`", "", "中英对照阅读版，\(PLPy.str(d.prefix(4)))-\(PLPy.str(d.dropFirst(4).prefix(2)))-\(PLPy.str(d.dropFirst(6))) 由文献阅读器生成。", ""]
        var out: [String] = [], prevEn = false, inRefs = false
        for blk in blocks {
            let first = blk.components(separatedBy: "\n")[0]
            if let m = heading.match(first), !blk.contains("\n") {
                let level = PLPy.len(m.group(1) ?? "")
                if level == 1 { prevEn = false; continue }                 // 题名已经写在最上面
                let parts = barParts(PLPy.strip(m.group(2) ?? ""))
                inRefs = parts.first.map { refsExact.match($0) != nil } ?? false
                out += [String(repeating: "#", count: min(6, level + 1)) + " " + parts.prefix(2).joined(separator: " | "), ""]
                prevEn = false
                continue
            }
            if let pm = pageMark.fullmatch(PLPy.strip(blk)) {              // 页码记号：照套件的写法（阅读器读回来时认得）
                out += ["###### PDF Page " + (pm.group(1) ?? ""), ""]
                continue
            }
            if PLPy.hasPrefix(blk, "![") {
                out += [assetLink.sub(blk, "](" + assetsDir + "/"), ""]
                prevEn = false
                continue
            }
            if PLPy.hasPrefix(blk, "|") || PLPy.hasPrefix(blk, "```") || inRefs {
                out += [blk, ""]
                prevEn = false
                continue
            }
            let text = blk.components(separatedBy: "\n").map { PLPy.strip($0) }.joined(separator: " ")
            if PaperLibText.isZh(text), prevEn {
                out += ["> **中文**", ">", "> " + text, ""]
                prevEn = false
            } else {
                out += [text, ""]
                prevEn = !PaperLibText.isZh(text)
            }
        }
        return PLPy.strip((head + out).joined(separator: "\n"), left: false) { PLPy.isSpace($0) } + "\n"
    }

    // MARK: title_zh_found：这篇已经有的中文题名（最新对照稿的标题行「英文｜中文」→ 摘要里的 title_zh）。没有回 ""
    private static let barOrPipe = PLRe("｜|\\s\\|\\s")
    static func titleZhFound(_ lib: PaperLib, _ pid: String) throws -> String {
        if let bil = try lib.bilingualFile(pid), let d = PLFile.bytes(bil) {
            guard let text = String(data: d, encoding: .utf8) else { throw JobsPyError(type: "UnicodeDecodeError", message: "'utf-8' codec can't decode") }
            // for line in fh：换行统一之后一行一行看
            for line in PLPy.universalNewlines(text).components(separatedBy: "\n") where PLPy.hasPrefix(line, "# ") {
                let parts = barOrPipe.split(String(line.dropFirst(2))).map { PLPy.strip($0) }.filter { !$0.isEmpty }
                if let zh = parts.dropFirst().first(where: { PaperLibText.isZh($0) }) { return zh }
                break
            }
        }
        let sm = JobsFiles.readJSON(try lib.summaryPath(pid))
        var zh = ""
        if let sm, case .obj = sm { let t = sm.get("title_zh"); zh = PLPy.strip(t.truthy ? JobsPy.str(t) : "") }
        return PaperLibText.isZh(zh) ? zh : ""
    }
}
