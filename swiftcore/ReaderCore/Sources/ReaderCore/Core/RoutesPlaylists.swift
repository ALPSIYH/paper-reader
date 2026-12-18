import Foundation
import ReaderSync
#if canImport(Darwin)
import Darwin
#endif

// 清单（tts_server.py 的 class Playlists 与 /playlists… 各接口）。
// 搬了：GET／POST playlists、PATCH／DELETE playlists/{id}、POST playlists/{id}/items、DELETE playlists/{id}/items/{doc}、
//       PUT playlists/order、PUT playlists/{id}/order、POST playlists/{id}/activate、deactivate、POST playlists/unlisted/clear。
// 没搬：POST playlists/{id}/apply-all（朗读稿那一组）。POST playlists/pick-folder 在 RoutesShell.swift。
// 读取那一半（payload、view、名称的三个字段、预先合成的顺序）在 DocsCore.swift 的 CoreDocs 里，这里直接用；
// 这里另外搬了清单要用到、文档那一组还没有的几块：Docs.ensure／ensure_library_doc／_insert／remove、Library.add_folder、Playlists.scan_folder。
public final class CorePlaylists: @unchecked Sendable {
    /// Both devices can create their reading plan offline. Never identify a
    /// user's ordinary list by the label they chose for it.
    public static let deskPlanID = SyncID.list(uuid: "reader-desk-plan-v1")
    public typealias Row = CoreDB.Row
    static let nameMax = 80, folderLimit = 2000
    static let rePlaylistID = DocsPy.Regex("^pl_[0-9a-f]{10}\\z")
    static let reDocID = DocsPy.Regex("^[di]_[0-9a-f]{12}\\z")
    // PLAYLIST_README_RE
    static let reReadme = DocsPy.Regex("^read[ _-]?me(?:[ _\\-.].*)?\\.(?:md|markdown)$|template|模板|範本", ignoreCase: true)
    static let langModes = ["all", "zh", "en"]

    let app: CoreApp
    let core: CoreDocs
    var db: CoreDB { app.db }

    // 还没搬的别组留的钩子：一篇文档被移除之后（Scripts.forget：丢掉缓存的朗读稿；ImportJobs.forget：转换记录不再指向它）
    public var onDocRemoved: ((_ docId: String) -> Void)?

    private static let regLock = NSLock()
    private static var instances: [ObjectIdentifier: CorePlaylists] = [:]
    public static func shared(_ app: CoreApp) -> CorePlaylists {
        regLock.lock(); defer { regLock.unlock() }
        if let c = instances[ObjectIdentifier(app)] { return c }
        let c = CorePlaylists(app)
        instances[ObjectIdentifier(app)] = c
        return c
    }
    private init(_ app: CoreApp) { self.app = app; core = CoreDocs.shared(app) }

    // ---------- 读取 ----------
    // Playlists.require（pid 是文字）
    func require(_ pid: String) throws -> Row {
        guard let row = try db.one("SELECT * FROM playlists WHERE id=?", [pid]) else { throw ApiError(404, "找不到这份清单", ["playlist_id": pid]) }
        return row
    }
    func itemIDs(_ pid: String) throws -> [String] {
        try db.all("SELECT doc_id FROM playlist_items WHERE playlist_id=? ORDER BY pos, added_at", [pid]).compactMap { $0.str("doc_id") }
    }
    func view(_ pid: String) throws -> [String: Any] { try core.playlistView(try require(pid), try itemIDs(pid)) }
    private func isActive(_ pid: String) throws -> Bool { try core.playlistsActiveID().map { DocsPy.same($0, pid) } ?? false }

    // ---------- 名称 ----------
    // re.sub(r"\s+", " ", v).strip()
    static func collapse(_ v: String) -> String {
        var out: [Unicode.Scalar] = [], inSpace = false
        for u in v.unicodeScalars {
            if DocsPy.isSpace(u) { if !inSpace { out.append(" ") }; inSpace = true } else { out.append(u); inSpace = false }
        }
        return DocsPy.strip(DocsPy.str(out))
    }
    // Playlists._name_in
    static func nameIn(_ v: PJ) throws -> String {
        guard case .str(let s) = v else { throw ApiError(400, "清单名称必须是 1–\(nameMax) 字的文字") }
        let name = collapse(s)
        if name.isEmpty || DocsPy.len(name) > nameMax { throw ApiError(400, "清单名称必须是 1–\(nameMax) 字") }
        return name
    }
    // Playlists._parts_in：body 里带 title 才算按三个字段给的；没带回 nil
    static func partsIn(_ body: PJ) throws -> (group: String, title: String, en: String)? {
        guard body.has("title") else { return nil }
        func clean(_ v: PJ, _ what: String, _ most: Int) throws -> String {
            if v.isNull { return "" }
            guard case .str(let s) = v else { throw ApiError(400, "\(what)必须是文字") }
            let t = collapse(s)
            if DocsPy.len(t) > most { throw ApiError(400, "\(what)最多 \(most) 字") }
            return t
        }
        let title = try nameIn(body.get("title"))
        let group = try clean(body.get("group"), "分组", 40)
        return (group, title, try clean(body.get("en"), "英文名", 160))
    }
    // Playlists._join
    static func join(_ group: String, _ title: String) throws -> String {
        let name = group.isEmpty ? title : "\(group)｜\(title)"
        if DocsPy.len(name) > nameMax { throw ApiError(400, "分组和名称合起来最多 \(nameMax) 字") }
        return name
    }
    // Playlists._save_parts
    func saveParts(_ pid: String, _ name: String, _ group: String, _ titleIn: String, _ en: String) throws {
        var title = titleIn
        if !group.isEmpty, DocsPy.hasPrefix(name, group + "｜") { title = DocsPy.str(name.unicodeScalars.dropFirst(DocsPy.len(group) + 1)) }     // 重名时名称后面加了序号
        else if group.isEmpty { title = name }
        let v = PJ.obj([("of", .str(name)), ("group", .str(group)), ("title", .str(title)), ("en", .str(en))])
        try db.run("INSERT INTO meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", ["plname:" + pid, v.dumps(compact: true)])
    }
    // Playlists._unique_name
    func uniqueName(_ name: String, exclude: String? = nil) throws -> String {
        var names: Set<[UInt8]> = []
        for r in try db.all("SELECT id, name FROM playlists") where exclude == nil || r.str("id") != exclude { names.insert(Array((r.str("name") ?? "").utf8)) }
        if !names.contains(Array(name.utf8)) { return name }
        var k = 2
        while names.contains(Array("\(name) \(k)".utf8)) { k += 1 }
        return "\(name) \(k)"
    }

    // ---------- 文档：创建（Docs._insert／ensure_library_doc／ensure）----------
    private func insertDoc(_ id: String, _ path: String, _ info: [String: Any]) throws {
        let p = try SettingsPrefs(app: app).all()
        let voice = PJ.from(p["new_voice"]), source = PJ.from(p["new_source"])
        try core.checkVoiceSource(voice, source)
        let prep = try CoreDocs.needEnum("prepare", PJ.from(p["new_prepare"]), CoreDocs.prepareModes)
        let lang = try CoreDocs.needEnum("lang", PJ.from(p["new_lang"]), CorePlaylists.langModes)
        let now = CoreTime.nowISO()
        let b = info["bilingual"]
        let bil: Bool = (b as? Bool) ?? ((b as? Int64).map { $0 != 0 } ?? ((b as? Int).map { $0 != 0 } ?? false))
        try db.run("INSERT INTO docs(id, path, content_hash, mtime, size, title, root, bilingual, voice, source, prepare, lang, "
                   + "read_state, queued, queue_pos, version, created_at, updated_at) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,1,?,?)",
                   [id, path, info["content_hash"] ?? NSNull(), info["mtime"] ?? NSNull(), info["size"] ?? NSNull(), info["title"] ?? NSNull(), info["root"] ?? NSNull(),
                    bil ? 1 : 0, voice.string ?? "", source.string ?? "", prep, lang, "unread", 0, NSNull(), now, now])
    }
    // Docs.ensure_library_doc：书库文件的文档记录；没有就用新文档默认创建
    func ensureLibraryDoc(_ path: String) throws -> Row {
        let p = try DocsPy.normPath(path)
        if let row = try core.byPath(p) { return try core.refresh(row) }
        guard try core.locate(p) != nil else { throw ApiError(403, "这个文件不在书库文件夹里", ["in_library": false, "path": p]) }
        guard let info = try core.libraryFileInfo(p) else { throw ApiError(404, "找不到文件：\(p)", ["path": p]) }
        if info["icloud"] as? Bool == true { throw ApiError(409, "这个文件在 iCloud，尚未下载", ["icloud": true, "path": p]) }
        try db.tx {
            if try core.byPath(p) == nil { try insertDoc(try core.freeLibraryID(p), p, info) }
        }
        guard let row = try core.byPath(p) else { throw docsServerError("'NoneType' object is not subscriptable") }
        return row
    }
    // Docs.ensure(doc_id=…)：已有记录就用它；书库里还没有记录的文件（它也有 id）就创建
    func ensureDoc(_ id: String) throws -> Row {
        if let row = try core.get(id) { return row }
        if DocsPy.hasPrefix(id, "d_") {
            let (rows, _) = try core.libraryScan()        // Library.path_for_id：整个书库扫一遍
            if let r = rows.first(where: { ($0["id"] as? String).map { DocsPy.same($0, id) } ?? false }), let p = r["path"] as? String, !p.isEmpty { return try ensureLibraryDoc(p) }
        }
        throw ApiError(404, "找不到这篇文档", ["doc_id": id])
    }

    // ---------- 文件夹 ----------
    // Playlists._covering_root
    private func coveringRoot(_ p: String) throws -> String? {
        for f in try core.libraryFolders() where DocsPy.same(p, f) || DocsPy.hasPrefix(p, DocsPy.rstrip(f, "/") + "/") { return f }
        return nil
    }
    struct FolderFile { let path: String, rel: String, readme: Bool, icloud: Bool, deep: Bool }
    // is_readme_name
    static func isReadmeName(_ rel: String) -> Bool {
        let parts = DocsPy.split(rel, "/")
        return reReadme.found(parts.last ?? "") || parts.dropLast().contains { DocsPy.same($0, "_templates") }
    }
    // _natural_key：re.split(r"(\d+)", s) 的各段；偶数位是文字（转小写）、奇数位是数字
    enum NaturalPiece { case text(String), number([UInt8]) }
    static func naturalKey(_ s: String) -> [NaturalPiece] {
        var out: [NaturalPiece] = [], text: [Unicode.Scalar] = [], digits: [UInt8] = []
        var inDigits = false
        for u in s.unicodeScalars {
            if u.properties.generalCategory == .decimalNumber {
                if !inDigits { out.append(.text(DocsPy.str(text).lowercased())); text = []; inDigits = true }
                digits.append(UInt8(u.properties.numericValue ?? 0))
            } else {
                if inDigits { out.append(.number(digits)); digits = []; inDigits = false }
                text.append(u)
            }
        }
        if inDigits { out.append(.number(digits)); out.append(.text("")) } else { out.append(.text(DocsPy.str(text).lowercased())) }
        return out
    }
    // 两个 key 的先后：-1、0、1（Python 的清单比较）
    static func naturalCompare(_ a: [NaturalPiece], _ b: [NaturalPiece]) -> Int {
        for (x, y) in zip(a, b) {
            switch (x, y) {
            case (.text(let s), .text(let t)):
                if !DocsPy.same(s, t) { return DocsPy.less(s, t) ? -1 : 1 }
            case (.number(let m), .number(let n)):
                let m2 = Array(m.drop { $0 == 0 }), n2 = Array(n.drop { $0 == 0 })
                if m2.count != n2.count { return m2.count < n2.count ? -1 : 1 }
                if m2 != n2 { return m2.lexicographicallyPrecedes(n2) ? -1 : 1 }
            default: return 0
            }
        }
        return a.count == b.count ? 0 : (a.count < b.count ? -1 : 1)
    }
    // Playlists.scan_folder：文件夹里的 Markdown 文件。回 (文件夹, 书库根, 文件)
    func scanFolder(_ folder: PJ, recursive: Bool) throws -> (p: String, root: String, files: [FolderFile]) {
        let p = try DocsPy.normPath(try CoreDocs.needStr("folder", folder, 4096))
        if !DocsPy.isDir(p) { throw ApiError(400, "找不到文件夹：\(DocsPy.tildePath(p))", ["folder": p]) }
        let root = try coveringRoot(p) ?? p
        let lead = DocsPy.same(root, p) ? [] : DocsPy.split(DocsPy.relPath(p, root), "/")
        let hiddenLead = lead.contains { DocsPy.hasPrefix($0, ".") || CoreDocs.skipDirs.contains($0.lowercased()) }
        var files: [FolderFile] = []
        var stack = [p]
        walk: while let dirpath = stack.popLast() {            // os.walk：由上而下，子文件夹照排好的顺序
            guard let names = DocsPy.listDir(dirpath) else { continue }
            var dirs: [String] = [], plain: [String] = []
            for n in names { if DocsPy.isDir(DocsPy.join(dirpath, n)) { dirs.append(n) } else { plain.append(n) } }
            let relDir = DocsPy.relPath(dirpath, p)
            let depth = relDir == "." ? 0 : DocsPy.split(relDir, "/").count
            dirs = recursive && depth < 6 ? DocsPy.sorted(dirs.filter { !DocsPy.hasPrefix($0, ".") && !CoreDocs.skipDirs.contains($0.lowercased()) }) : []
            for f in DocsPy.sorted(plain) {
                let mt = CoreDocs.reICloud.match(f)
                let name = mt.flatMap { $0[1] } ?? f
                if (mt == nil && DocsPy.hasPrefix(f, ".")) || !CoreDocs.mdExt.contains(DocsPy.suffix(name).lowercased()) { continue }
                let fp = try DocsPy.normPath(DocsPy.join(dirpath, name))
                var icloud = mt != nil
                if mt == nil {
                    guard let st = DocsPy.st(fp), st.isFile else { continue }
                    icloud = st.flags & DocsPy.dataless != 0
                }
                let rel = DocsPy.relPath(fp, p)
                files.append(FolderFile(path: fp, rel: rel, readme: CorePlaylists.isReadmeName(rel), icloud: icloud,
                                        deep: hiddenLead || lead.count + DocsPy.split(rel, "/").count > CoreDocs.libMaxParts))
                if files.count >= CorePlaylists.folderLimit { break walk }
            }
            for d in dirs.reversed() {
                let np = DocsPy.join(dirpath, d)
                if !(DocsPy.lst(np)?.isLink ?? false) { stack.append(np) }
            }
        }
        let keyed = files.enumerated().map { ($0.offset, CorePlaylists.naturalKey($0.element.rel), $0.element) }
        files = keyed.sorted { a, b in let c = CorePlaylists.naturalCompare(a.1, b.1); return c != 0 ? c < 0 : a.0 < b.0 }.map { $0.2 }
        return (p, root, files)
    }
    // Library.add_folder：把文件夹加进书库文件夹（经 Prefs.set_many 写 library_folders）
    func addLibraryFolder(_ path: String) throws {
        let p = try DocsPy.normPath(path)
        if !DocsPy.isDir(p) { throw ApiError(400, "找不到文件夹：\(p)") }
        let cur = try core.libraryFolders()
        if cur.contains(where: { DocsPy.same($0, p) }) { throw ApiError(409, "这个文件夹已经在书库里", ["folder": p]) }
        for f in cur where DocsPy.hasPrefix(p, DocsPy.rstrip(f, "/") + "/") { throw ApiError(409, "它已经在书库文件夹「\(DocsPy.name(f))」里面", ["folder": f]) }
        let inner = cur.filter { DocsPy.hasPrefix($0, DocsPy.rstrip(p, "/") + "/") }
        let want = cur.filter { f in !inner.contains { DocsPy.same($0, f) } } + [p]
        try db.tx {
            // Prefs._validate("library_folders")：逐个规范化、去掉重复的
            var out: [String] = []
            for x in want { let n = try DocsPy.normPath(x); if !out.contains(where: { DocsPy.same($0, n) }) { out.append(n) } }
            // set_many 最后的检查：新文档默认的声音和来源要兼容
            let all = try SettingsPrefs(app: app).all()
            let voice = PJ.from(all["new_voice"]), source = PJ.from(all["new_source"])
            if voice.unhashable { throw docsServerError("unhashable type: '\(voice.typeName)'") }
            if let fam = core.voiceFamily(voice.string), !core.familySources(fam).contains(where: { source.equals($0) }) {
                if source.unhashable { throw docsServerError("unhashable type: '\(source.typeName)'") }
                guard let s = source.string, let name = core.sourceLabel(s) else { throw docsServerError(source.pyRepr) }
                throw ApiError(400, "新文档默认的声音和来源不兼容：\(voice.pyStr) · \(name)")
            }
            try db.run("INSERT INTO prefs(key, value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                       ["library_folders", PJ.arr(out.map { .str($0) }).dumps(compact: true)])
        }
        try core.event("library", "加入书库文件夹：\(p)" + (inner.isEmpty ? "" : "（原有的 \(inner.count) 个子文件夹并入）"))
    }

    // ---------- items：{doc_ids}、{paths} 或 {folder, recursive?, skip_readme?} ----------
    struct Resolved { var ids: [String]; var skipped: [[String: Any]]; var folder: [(String, PJ)]?
        var folderAny: Any { folder.map { PJ.obj($0).any } ?? NSNull() }
    }
    private func folderItems(_ spec: PJ) throws -> Resolved {
        var recursive = true, skipReadme = true
        if case .bool(false) = spec.get("recursive") { recursive = false }
        if case .bool(false) = spec.get("skip_readme") { skipReadme = false }
        let (p, root, files) = try scanFolder(spec.get("folder"), recursive: recursive)
        if DocsPy.same(root, p), try !core.libraryFolders().contains(where: { DocsPy.same($0, p) }) { try addLibraryFolder(p) }     // 变成已知的文件夹
        var ids: [String] = [], skipped: [[String: Any]] = [], readme = 0
        for f in files {
            if f.readme && skipReadme { readme += 1; continue }
            if f.icloud || f.deep {
                skipped.append(["path": f.path, "reason": f.icloud ? "icloud" : "deep", "text": f.icloud ? "在 iCloud，尚未下载" : "子文件夹太深（书库只读到文件夹以下两层）"])
                continue
            }
            do { ids.append(try ensureLibraryDoc(f.path).str("id") ?? "") }
            catch let e as ApiError { skipped.append(["path": f.path, "reason": "error", "text": e.message]) }
        }
        return Resolved(ids: ids, skipped: skipped,
                        folder: [("folder", .str(p)), ("recursive", .bool(recursive)), ("skip_readme", .bool(skipReadme)), ("readme_skipped", .int(readme)), ("found", .int(files.count))])
    }
    // Playlists._resolve_items
    func resolveItems(_ spec: PJ) throws -> Resolved {
        let kinds = ["doc_ids", "paths", "folder"].filter { spec.has($0) }
        guard case .obj = spec, kinds.count == 1 else { throw ApiError(400, "items 必须是 {doc_ids}、{paths} 或 {folder, recursive, skip_readme} 其中一种") }
        if kinds[0] == "folder" { return try folderItems(spec) }
        let key = kinds[0]
        guard case .arr(let vals) = spec.get(key), vals.allSatisfy({ !($0.string ?? "").isEmpty }), vals.count <= CorePlaylists.folderLimit else { throw ApiError(400, "\(key) 必须是文字清单") }
        var ids: [String] = [], skipped: [[String: Any]] = []
        for v in vals.compactMap({ $0.string }) {
            if key == "doc_ids" { ids.append(try ensureDoc(v).str("id") ?? ""); continue }
            do { ids.append(try ensureLibraryDoc(v).str("id") ?? "") }
            catch let e as ApiError {
                let icloud = PJ.from(e.extra["icloud"]).truthy
                skipped.append(["path": try DocsPy.normPath(v), "reason": e.status == 403 ? "outside" : icloud ? "icloud" : "missing", "text": e.message])
            }
        }
        var uniq: [String] = []
        for i in ids where !uniq.contains(where: { DocsPy.same($0, i) }) { uniq.append(i) }
        return Resolved(ids: uniq, skipped: skipped, folder: nil)
    }

    // ---------- 改动 ----------
    // Playlists._append（在交易里）
    private func append(_ pid: String, _ ids: [String]) throws -> [String] {
        var have = try itemIDs(pid)
        let m = try db.val("SELECT MAX(pos) FROM playlist_items WHERE playlist_id=?", [pid])
        let base = (m as? Double) ?? (m as? Int64).map(Double.init) ?? -1.0
        let now = CoreTime.nowISO()
        var added: [String] = []
        for did in ids {
            if have.contains(where: { DocsPy.same($0, did) }) { continue }
            have.append(did); added.append(did)
            try db.run("INSERT INTO playlist_items(playlist_id, doc_id, pos, added_at) VALUES(?,?,?,?)", [pid, did, base + Double(added.count), now])
        }
        if !added.isEmpty {
            try core.unarchive(core.samePaper(docs: added))       // 加进清单＝拿回来，同一篇的各行一起
            try db.run("UPDATE playlists SET updated_at=? WHERE id=?", [now, pid])
        }
        return added
    }

    func create(_ body: PJ) throws -> [String: Any] {
        let parts = try CorePlaylists.partsIn(body)
        var name: String
        if let parts { name = try CorePlaylists.join(parts.group, parts.title) } else { name = try CorePlaylists.nameIn(body.get("name")) }
        let res: Resolved = body.get("items").isNull ? Resolved(ids: [], skipped: [], folder: nil) : try resolveItems(body.get("items"))
        let origin = PJ.obj([("kind", .str(res.folder == nil ? "manual" : "folder"))] + (res.folder ?? []))
        let pid = body.get("reading_desk").isTrue ? Self.deskPlanID : "pl_" + (0..<5).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined(), now = CoreTime.nowISO()
        let added: [String] = try db.tx {
            name = try uniqueName(name)
            try db.run("INSERT INTO playlists(id, name, created_at, updated_at, active, origin) VALUES(?,?,?,?,0,?)", [pid, name, now, now, origin.dumps(compact: true)])
            if let parts { try saveParts(pid, name, parts.group, parts.title, parts.en) }
            return try append(pid, res.ids)
        }
        let queueChanged = body.get("activate").isTrue ? try activateInner(pid) : false
        try core.playlistsChanged(queueChanged)
        return ["playlist": try view(pid), "added": added, "skipped": res.skipped, "folder": res.folderAny, "queue_changed": queueChanged]
    }

    func rename(_ pid: String, _ body: PJ) throws -> [String: Any] {
        let row = try require(pid)
        let old = row.str("name") ?? ""
        if let parts = try CorePlaylists.partsIn(body) {          // 三个字段一起给（D63）
            let joined = try CorePlaylists.join(parts.group, parts.title)
            let name = DocsPy.same(joined, old) ? old : try uniqueName(joined, exclude: pid)
            try db.tx {
                if !DocsPy.same(name, old) { try db.run("UPDATE playlists SET name=?, updated_at=? WHERE id=?", [name, CoreTime.nowISO(), pid]) }
                try saveParts(pid, name, parts.group, parts.title, parts.en)
            }
            try core.playlistsChanged(false)
            return ["playlist": try view(pid)]
        }
        let name = try CorePlaylists.nameIn(body.get("name"))
        if !DocsPy.same(name, old) {
            try db.tx { try db.run("UPDATE playlists SET name=?, updated_at=? WHERE id=?", [name, CoreTime.nowISO(), pid]) }
            try core.playlistsChanged(false)
        }
        return ["playlist": try view(pid)]
    }

    // 删除清单：只删清单本身（和它的顺序）；删的是预先合成的清单时，预先合成停止
    func delete(_ pid: String) throws -> [String: Any] {
        let row = try require(pid)
        let n = try itemIDs(pid).count
        let active = (row.int("active") ?? 0) != 0
        let queueChanged: Bool = try db.tx {
            try db.run("DELETE FROM playlist_items WHERE playlist_id=?", [pid])
            try db.run("DELETE FROM playlists WHERE id=?", [pid])
            try db.run("DELETE FROM meta WHERE key=?", ["plname:" + pid])
            try db.run("DELETE FROM collections WHERE playlist_id=?", [pid])          // 集合多出来的几样（L1）跟着清单一起删
            try db.run("DELETE FROM collection_papers WHERE playlist_id=?", [pid])
            try db.run("DELETE FROM collection_reviews WHERE playlist_id=?", [pid])
            try db.run("DELETE FROM collection_columns WHERE playlist_id=?", [pid])
            let anyQueued = try db.val("SELECT 1 FROM docs WHERE queued=1 LIMIT 1") != nil
            if active { try core.setQueue([]) }
            return active && anyQueued
        }
        let collDoc = CoreCollections.docId(for: pid)                                // 说明页存成的那篇文档跟着一起删
        if try core.get(collDoc) != nil { _ = try removeDoc(collDoc) }
        try db.run("DELETE FROM meta WHERE key=?", ["colldoc:" + collDoc])
        try core.event("playlist", "删除清单「\(row.str("name") ?? "")」（\(n) 篇）" + (active ? "；它是预先合成的清单，预先合成已停止" : ""))
        try core.playlistsChanged(queueChanged)
        return ["deleted": pid, "was_active": active, "queue_changed": queueChanged]
    }

    func addItems(_ pid: String, _ body: PJ) throws -> [String: Any] {
        _ = try require(pid)
        var spec: [(String, PJ)] = []
        for k in ["doc_ids", "paths", "folder", "recursive", "skip_readme"] { if let v = body[k] { spec.append((k, v)) } }
        let res = try resolveItems(.obj(spec))
        let (added, queueChanged): ([String], Bool) = try db.tx {
            let added = try append(pid, res.ids)
            return (added, try isActive(pid) ? try core.playlistsSyncQueue() : false)
        }
        try core.playlistsChanged(queueChanged)
        return ["playlist": try view(pid), "added": added, "existing": res.ids.filter { i in !added.contains { DocsPy.same($0, i) } },
                "skipped": res.skipped, "folder": res.folderAny, "queue_changed": queueChanged]
    }

    // 移出一篇：同一篇的各行连同它在 collection_papers 里的书库编号一起移出，主题页也就不再有它（条文 7.9 第 6 项）
    func removeItem(_ pid: String, _ docId: String) throws -> [String: Any] {
        _ = try require(pid)
        let same = try core.samePaper(docs: [docId])
        let queueChanged: Bool = try db.tx {
            var n = 0
            for d in same.docs + [docId] { n += try db.run("DELETE FROM playlist_items WHERE playlist_id=? AND doc_id=?", [pid, d]) }
            for p in same.papers { n += try db.run("DELETE FROM collection_papers WHERE playlist_id=? AND paper_id=?", [pid, p]) }
            if n == 0 { throw ApiError(404, "这篇不在这份清单里", ["doc_id": docId]) }
            try db.run("UPDATE playlists SET updated_at=? WHERE id=?", [CoreTime.nowISO(), pid])
            return try isActive(pid) ? try core.playlistsSyncQueue() : false
        }
        try core.playlistsChanged(queueChanged)
        return ["playlist": try view(pid), "removed": docId, "queue_changed": queueChanged]
    }

    // isinstance(ids, list) and all(isinstance(x, str)) and 不重复
    private static func uniqueStrings(_ v: PJ) -> [String]? {
        guard case .arr(let a) = v else { return nil }
        var out: [String] = [], seen: Set<[UInt8]> = []
        for x in a {
            guard let s = x.string else { return nil }
            out.append(s); seen.insert(Array(s.utf8))
        }
        return seen.count == out.count ? out : nil
    }

    // PUT /playlists/order {ids}：给的这几份照给的顺序排在最前，没列出的照原来的先后接在后面
    func reorderLists(_ body: PJ) throws -> [String: Any] {
        let have = try db.all("SELECT id FROM playlists ORDER BY pos IS NULL, pos, created_at, id").compactMap { $0.str("id") }
        guard let ids = CorePlaylists.uniqueStrings(body.get("ids")) else { throw ApiError(400, "ids 必须是不重复的清单 id") }
        let missing = ids.filter { i in !have.contains { DocsPy.same($0, i) } }
        if !missing.isEmpty { throw ApiError(400, "有清单不存在", ["missing": missing]) }
        let order = ids + have.filter { i in !ids.contains { DocsPy.same($0, i) } }
        try db.tx { for (k, i) in order.enumerated() { try db.run("UPDATE playlists SET pos=? WHERE id=?", [Double(k + 1), i]) } }
        try core.playlistsChanged(false)
        return ["order": order]
    }

    // PUT /playlists/{id}/order {doc_ids}：这几篇依给的顺序排，占用它们原本的位置
    func reorder(_ pid: String, _ body: PJ) throws -> [String: Any] {
        _ = try require(pid)
        guard let ids = CorePlaylists.uniqueStrings(body.get("doc_ids")) else { throw ApiError(400, "doc_ids 必须是不重复的文档 id 清单") }
        var pos: [[UInt8]: Double] = [:]
        for r in try db.all("SELECT doc_id, pos FROM playlist_items WHERE playlist_id=?", [pid]) { if let d = r.str("doc_id") { pos[Array(d.utf8)] = r.num("pos") ?? 0 } }
        let missing = ids.filter { pos[Array($0.utf8)] == nil }
        if !missing.isEmpty { throw ApiError(400, "有文档不在这份清单里", ["missing": missing]) }
        let slots = ids.map { pos[Array($0.utf8)]! }.sorted()
        let queueChanged: Bool = try db.tx {
            for (k, d) in ids.enumerated() { try db.run("UPDATE playlist_items SET pos=? WHERE playlist_id=? AND doc_id=?", [slots[k], pid, d]) }
            try db.run("UPDATE playlists SET updated_at=? WHERE id=?", [CoreTime.nowISO(), pid])
            return try isActive(pid) ? try core.playlistsSyncQueue() : false
        }
        try core.playlistsChanged(queueChanged)
        return ["playlist": try view(pid), "queue_changed": queueChanged]
    }

    // Playlists._activate
    private func activateInner(_ pid: String) throws -> Bool {
        let row = try require(pid)
        let changed: Bool = try db.tx {
            try db.run("UPDATE playlists SET active=CASE WHEN id=? THEN 1 ELSE 0 END", [pid])
            try db.run("UPDATE playlists SET updated_at=? WHERE id=?", [CoreTime.nowISO(), pid])
            return try core.playlistsSyncQueue()
        }
        let n = (try db.val("SELECT COUNT(*) FROM docs WHERE queued=1 AND read_state!='done'") as? Int64) ?? 0
        try core.event("playlist", "预先合成的清单：「\(row.str("name") ?? "")」（还没读完 \(n) 篇）")
        return changed
    }
    // 它成为预先合成的清单（其他的不再是），还没读完的各篇依序做预先合成
    func activate(_ pid: String) throws -> [String: Any] {
        let changed = try activateInner(pid)
        try core.playlistsChanged(changed)
        return ["playlist": try view(pid), "queue_changed": changed]
    }
    // 停止预先合成：没有任何一份清单是预先合成的清单（不看 pid 是哪一份）
    func deactivate() throws -> [String: Any] {
        let (n, changed): (Int, Bool) = try db.tx {
            let n = try db.run("UPDATE playlists SET active=0 WHERE active=1")
            let changed = try db.val("SELECT 1 FROM docs WHERE queued=1 LIMIT 1") != nil
            if changed { try core.setQueue([]) }
            return (n, changed)
        }
        if n != 0 { try core.event("playlist", "清单不再预先合成") }
        try core.playlistsChanged(changed || n != 0)
        return ["queue_changed": changed, "stopped": n]
    }

    // ---------- 清理临时文章 ----------
    // Docs.remove(doc_id, dry_run=False)：从朗读器移除这篇。回传预先合成的顺序有没有改变
    func removeDoc(_ id: String) throws -> Bool {
        let row = try core.require(id)
        let inActive = try db.val("SELECT 1 FROM playlist_items i JOIN playlists p ON p.id=i.playlist_id WHERE i.doc_id=? AND p.active=1", [id]) != nil
        core.throttleDrop(id)                          // 还没写入的位置、已听范围不再写回来
        try core.app.sync?.keepRemoved(id)
        try db.tx {
            for table in ["playlist_items", "notes", "ask_turns", "positions", "heard", "scripts"] { try db.run("DELETE FROM \(table) WHERE doc_id=?", [id]) }
            try db.run("DELETE FROM docs WHERE id=?", [id])
        }
        if DocsPy.hasPrefix(id, "i_") { unlink(core.dataPath("imports", id + ".md")) }      // 粘贴的文字只存在朗读器的文件夹里，一起删
        try core.app.sync?.dropRemoved(id)
        try core.forgetPlayhead(id)                    // Scheduler.forget
        onDocRemoved?(id)                              // Scripts.forget、ImportJobs.forget（还没搬）
        try core.event("library", "删除：\(row.str("title") ?? "None")")
        return (row.int("queued") ?? 0) != 0 || inActive
    }
    // Scheduler.open_now(current)：作用中的窗口现在开着「这篇」。播放位置是哪个窗口送的记在 CoreDocs 里、外面读不到：
    // 事件流还没有作用中的窗口（activeClientId 是 nil）时一定不是；有的时候当成是（那一篇不清）
    private func openNow() -> String? { core.activeClientId == nil ? nil : core.current }

    func clearUnlisted(withNotes: Bool, withPasted: Bool, dryRun: Bool) throws -> [String: Any] {
        let collDocs = try CoreCollections.docIds(db)
        let rows = try db.all("SELECT d.id, d.title FROM docs d WHERE d.archived_at IS NULL AND d.id NOT IN (SELECT doc_id FROM playlist_items)")
            .filter { try core.paperOf($0.str("id") ?? "") == nil }           // Paper Library 的文献不是临时文章
            .filter { !collDocs.contains($0.str("id") ?? "") }                // 主题、项目的说明页也不是
        func idSet(_ sql: String) throws -> Set<[UInt8]> { Set(try db.all(sql).compactMap { $0.str("doc_id").map { Array($0.utf8) } }) }
        let notes = try idSet("SELECT DISTINCT doc_id FROM notes WHERE deleted_at IS NULL")
        let asked = try idSet("SELECT DISTINCT doc_id FROM ask_turns WHERE deleted_at IS NULL AND role='user'")
        let cur = openNow()
        let rest = rows.filter { r in cur == nil || !DocsPy.same(r.str("id") ?? "", cur!) }
        func isNoted(_ r: Row) -> Bool { let k = Array((r.str("id") ?? "").utf8); return notes.contains(k) || asked.contains(k) }
        func isPasted(_ r: Row) -> Bool { DocsPy.hasPrefix(r.str("id") ?? "", "i_") }
        var out: [String: Any] = ["total": rows.count, "plain": rest.filter { !isNoted($0) && !isPasted($0) }.count,
                                  "noted": rest.filter { isNoted($0) }.count, "pasted": rest.filter { isPasted($0) }.count,
                                  "open": rest.count != rows.count, "dry_run": dryRun]
        if dryRun { return out }
        let todo = rest.filter { (withNotes || !isNoted($0)) && (withPasted || !isPasted($0)) }
        var queueChanged = false
        for r in todo { queueChanged = try removeDoc(r.str("id") ?? "") || queueChanged }
        if !todo.isEmpty { try core.event("library", "清理临时文章：移除 \(todo.count) 篇") }
        try core.playlistsChanged(queueChanged)
        out["removed"] = todo.count; out["kept"] = rows.count - todo.count
        return out
    }
}

public extension CoreRoutes {
    // send_json：JSON 回应一律带 Cache-Control: no-store 和 X-Content-Type-Options: nosniff
    private static func playlistsJSON(_ status: Int, _ object: Any) -> BackendResponse {
        var r = BackendResponse.json(status, object)
        r.headers["cache-control"] = "no-store"; r.headers["x-content-type-options"] = "nosniff"
        r.headers["content-length"] = String(r.body.count)
        return r
    }
    // 路径参数 PLAYLIST_ID 不符合：Python 是 404「没有这个端点」；同一个路径别的方法有接口时是 405
    // （两节的路径 playlists/order 有 PUT、playlists/pick-folder 有 POST）
    private static func playlistID(_ args: [String: String], _ method: String, twoParts: Bool = false) throws -> String {
        let id = args["id"] ?? ""
        if CorePlaylists.rePlaylistID.match(id) != nil { return id }
        if twoParts, id == "order" || id == "pick-folder" { throw ApiError(405, "这个端点不接受 \(method)") }
        throw ApiError(404, "没有这个端点")
    }
    // 回应＝这次改动的结果 ＋ playlists（改完之后的全部清单）
    private static func playlistsWith(_ core: CoreDocs, _ out: [String: Any]) throws -> BackendResponse {
        var o = out
        o["playlists"] = try core.playlistsPayload()
        return playlistsJSON(200, o)
    }

    static func registerPlaylists(_ b: LocalBackend, _ app: CoreApp) {
        let core = CoreDocs.shared(app)
        let pl = CorePlaylists.shared(app)

        b.register("GET", "playlists") { _, _ in try core.sync { playlistsJSON(200, try core.playlistsPayload()) } }

        // {title, group?, en?}（D63）或 {name}；items?（{doc_ids}／{paths}／{folder, recursive?, skip_readme?}）；activate?
        b.register("POST", "playlists") { req, _ in
            let body = try req.docsJSON()
            return try core.sync { try playlistsWith(core, try pl.create(body)) }
        }

        // 清理临时文章（D46）：{dry_run（默认 true）, with_notes（默认 false）, with_pasted（默认 false）}
        b.register("POST", "playlists/unlisted/clear") { req, _ in
            let body = try req.docsJSON()
            var dry = true
            if case .bool(false) = body.get("dry_run") { dry = false }
            return try core.sync { try playlistsWith(core, try pl.clearUnlisted(withNotes: body.get("with_notes").isTrue, withPasted: body.get("with_pasted").isTrue, dryRun: dry)) }
        }

        b.register("PATCH", "playlists/{id}") { req, args in
            let id = try playlistID(args, "PATCH", twoParts: true)
            let body = try req.docsJSON()
            return try core.sync { try playlistsWith(core, try pl.rename(id, body)) }
        }

        b.register("DELETE", "playlists/{id}") { _, args in
            let id = try playlistID(args, "DELETE", twoParts: true)
            return try core.sync { try playlistsWith(core, try pl.delete(id)) }
        }

        b.register("POST", "playlists/{id}/items") { req, args in
            let id = try playlistID(args, "POST")
            let body = try req.docsJSON()
            return try core.sync { try playlistsWith(core, try pl.addItems(id, body)) }
        }

        b.register("DELETE", "playlists/{id}/items/{doc}") { _, args in
            let id = try playlistID(args, "DELETE")
            guard let doc = args["doc"], CorePlaylists.reDocID.match(doc) != nil else { throw ApiError(404, "没有这个端点") }
            return try core.sync { try playlistsWith(core, try pl.removeItem(id, doc)) }
        }

        b.register("PUT", "playlists/order") { req, _ in
            let body = try req.docsJSON()
            return try core.sync { try playlistsWith(core, try pl.reorderLists(body)) }
        }

        b.register("PUT", "playlists/{id}/order") { req, args in
            let id = try playlistID(args, "PUT")
            let body = try req.docsJSON()
            return try core.sync { try playlistsWith(core, try pl.reorder(id, body)) }
        }

        b.register("POST", "playlists/{id}/activate") { _, args in
            let id = try playlistID(args, "POST")
            return try core.sync { try playlistsWith(core, try pl.activate(id)) }
        }

        b.register("POST", "playlists/{id}/deactivate") { _, args in
            let id = try playlistID(args, "POST")
            return try core.sync {
                _ = try pl.require(id)
                return try playlistsWith(core, try pl.deactivate())
            }
        }
    }
}
