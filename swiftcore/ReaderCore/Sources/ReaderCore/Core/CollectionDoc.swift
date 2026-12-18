import Foundation

// 说明页就是一篇文档（L2）：把主题、项目或清单的说明存成阅读器的一篇文档，走已有的显示、朗读、页内查找、高亮、问 AI。
//   POST collections/{id}/doc      没有就建，说明或名称变了就更新；回 {doc, created, changed}。说明为空时 409
// 文档 id 由集合 id 算出（i_ 开头、不带路径，正文存在阅读器自己的 imports 文件夹）；对应关系记在 meta 的 colldoc:<文档 id>。
// 它不算「未归入清单」的文章，也不会被「清理临时文章」删掉；集合删除时一起删。说明仍以集合里存的那份为准，文档是它的副本。
extension CoreCollections {
    static func docId(for pid: String) -> String { "i_" + String(PLSHA1.hex(Array(("collection:" + pid).utf8)).prefix(12)) }
    static func docIds(_ db: CoreDB) throws -> Set<String> {
        Set(try db.all("SELECT key FROM meta WHERE key LIKE 'colldoc:%'").compactMap { $0.str("key").map { String($0.dropFirst("colldoc:".count)) } })
    }
    // 文档里的正文：标题加说明；说明里指向别的主题或文献的 [[…]] 在文档里只留文字
    static func docText(_ name: String, _ note: String, paper: (String) -> String?) -> String {
        var plain = ""
        let ns = note as NSString
        var at = 0
        if let re = try? NSRegularExpression(pattern: "\\[\\[([^\\[\\]\\n]{1,160})\\]\\]") {
            for m in re.matches(in: note, range: NSRange(location: 0, length: ns.length)) {
                plain += ns.substring(with: NSRange(location: at, length: m.range.location - at))
                let t = PLPy.strip(ns.substring(with: m.range(at: 1)))
                plain += paper(t) ?? t                                  // 指向文献的写成「作者（年份）」，指向主题的留名称
                at = m.range.location + m.range.length
            }
        }
        plain += ns.substring(from: at)
        let body = DocsPy.strip(plain)
        // 说明自己以一级标题开头时不再加一个
        return (DocsPy.hasPrefix(body, "# ") ? body : "# " + name + "\n\n" + body) + "\n"
    }
    func ensureDoc(_ pid: String) throws -> [String: Any] {
        guard let r = try db.all("SELECT name FROM playlists WHERE id=?", [pid]).first else { throw ApiError(404, "未找到该主题、项目或清单") }
        let name = r.str("name") ?? ""
        let note = try meta(pid).note ?? ""
        guard !DocsPy.strip(note).isEmpty else { throw ApiError(409, "说明为空，没有可打开的内容") }
        let did = Self.docId(for: pid)
        let byId = pd.lib.index().byId
        let text = FilesSimplified.convert(DocsPy.normalizeText(Self.docText(name, note, paper: { byId[$0].map { CollectionReview.shortName($0.authors, $0.year) } })))
        let h = DocsPy.contentHash(text)
        let f = core.dataPath("imports", did + ".md")
        let row = try core.get(did)
        let fresh = row != nil && CoreDocs.pyEq(row?["content_hash"], h) && DocsPy.exists(f)
        if !fresh {
            try CoreFiles.mkdirs(DocsPy.parent(f))
            do { try CoreFiles.atomicWrite(f, Data(text.utf8)) } catch let e as DocsOSError { throw docsServerError(e.pythonText) }
            let size = text.utf8.count, bil = DocsMD.bilingualGuess(text)
            try db.tx {
                let now = Date().timeIntervalSince1970
                if row == nil {
                    let p = try SettingsPrefs(app: app).all()
                    let voice = PJ.from(p["new_voice"]), source = PJ.from(p["new_source"])
                    try core.checkVoiceSource(voice, source)
                    let prep = try CoreDocs.needEnum("prepare", PJ.from(p["new_prepare"]), CoreDocs.prepareModes)
                    let lang = try CoreDocs.needEnum("lang", PJ.from(p["new_lang"]), CoreFiles.langModes)
                    let ts = CoreTime.nowISO()
                    try db.run("INSERT INTO docs(id, path, content_hash, mtime, size, title, root, bilingual, voice, source, prepare, lang, "
                               + "read_state, queued, queue_pos, version, created_at, updated_at) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,1,?,?)",
                               [did, NSNull(), h, now, size, name, NSNull(), bil != 0 ? 1 : 0, voice.string ?? "", source.string ?? "", prep, lang, "unread", 0, NSNull(), ts, ts])
                } else {
                    try db.run("UPDATE docs SET content_hash=?, mtime=?, size=?, title=?, bilingual=? WHERE id=?", [h, now, size, name, bil != 0 ? 1 : 0, did])
                }
                try db.run("INSERT INTO meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                           ["colldoc:" + did, PJ.obj([("playlist_id", .str(pid))]).dumps(compact: true)])
            }
        } else if row?.str("title") != name {
            try db.run("UPDATE docs SET title=? WHERE id=?", [name, did])
        }
        guard let now = try core.get(did) else { throw docsServerError("说明的文档没有建成") }
        return ["doc": try core.view(now), "created": row == nil, "changed": row != nil && !fresh]
    }
}

extension CoreRoutes {
    static func registerCollectionDoc(_ b: LocalBackend, _ app: CoreApp) {
        let core = CoreDocs.shared(app)
        let col = CoreCollections(app)
        b.register("POST", "collections/{id}/doc") { _, args in
            let id = args["id"] ?? ""
            return try core.sync {
                var r = BackendResponse.json(200, try col.ensureDoc(id))
                r.headers["cache-control"] = "no-store"
                return r
            }
        }
    }
}
