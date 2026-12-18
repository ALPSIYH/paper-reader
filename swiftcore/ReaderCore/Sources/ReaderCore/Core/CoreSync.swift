import Foundation
import ReaderSync

// 两端同步的电脑端（G8a）。格式、合并、文件读写都在 ReaderSync 小包，这里只把它接到内核的表上：
//   SyncTables      sync_* 各表与记变更的触发器
//   SyncTableStore  小包要的存储
//   CoreSync        用到的各样东西：文档的标识（sync_docs）、读好的正文与批注
//   SyncEncode      业务表里的值编成登记项的值。平时的改动与首次开启共用
//   SyncDirty       触发器记下的脏行变成记录
//   SyncSettle      合并后的投影写回业务表
//   SyncEnable      第一次开启
//   SyncRun         平时：启动时的几步、后台线程、暂停与继续、移除与再开启、退出时收尾
//   SyncRecheck     全量核对
// 没有开启过的库 `app.sync` 是 nil：没有表、触发器、线程，各处也只多看它一眼。
//
// 锁的次序：先 `work`，再 `docs.sync`，再 `db.tx`。要读文件、切段的先在锁外准备好，进锁时只核对文件没有变。
// 处理脏行、写出、读入、落库、开启都持 `work`：后台线程与检查程序直接调用的排成一条线，不会同时进行。
final class CoreSync: @unchecked Sendable {
    unowned let app: CoreApp
    let db: CoreDB
    let store: SyncTableStore
    var docs: CoreDocs { CoreDocs.shared(app) }
    var files: CoreFiles { CoreFiles.shared(app) }
    let work = NSRecursiveLock()
    /// 文件与目录取不取得到。检查程序换成模拟的，测没有下载的情形
    var disk: SyncDownloads = SyncDisk()
    /// 上一轮读入有没读成的（目录或文件在下载、读不出）：不等定时，过一会儿再读
    var behind = false
    /// 上一轮读入读全了自己的目录。读全之前不做全量核对（条文 7.8）
    var ownRead = false
    let runLock = NSLock()
    var runner: SyncRunner?
    /// 等文件而放下的脏行（`processDirty`）：等的是什么、当时那几个文件的样子、什么时候放下的
    var stalled: [Dirty: (why: Wait, seen: String, at: Date)] = [:]
    /// 读过的 sync-removed/<编号>/doc.json：文件的样子与里面的 uid（`removedIndex`）
    var removedSeen: [String: (stamp: String, uid: String?)] = [:]
    init(_ app: CoreApp) { self.app = app; db = app.db; store = SyncTableStore(app.db) }

    /// 开启过的库：建触发器。在 CoreApp 建好、各组接口启动之前调用，启动时的写入才记得到
    /// `foreign`：打开数据库之前由 `writtenSinceClose` 看过，上次退出之后有别的程序写过这个库
    static func open(_ app: CoreApp, foreign: Bool) throws -> CoreSync? {
        guard try SyncTables.exists(app.db) else { return nil }
        try SyncTables.addTriggers(app.db)
        let s = CoreSync(app)
        try s.opened(foreign: foreign)
        return s
    }

    static func device(_ db: CoreDB) throws -> String {
        guard let d = try SyncTables.ctl(db, "device") else { throw docsServerError("同步的设备编号还没有定") }
        return d
    }
    func recorder() throws -> SyncRecorder { SyncRecorder(store, device: try Self.device(db)) }
    func landed() throws -> SyncView { try SyncView(store, landed: true) }

    // 内核里文字一律按字节比（DocsPy.same）；当字典的键时用字节
    static func key(_ s: String) -> [UInt8] { Array(s.utf8) }

    // ---------- 一篇文档是哪一个 uid ----------
    func uid(_ doc: String) throws -> String? { try db.val("SELECT uid FROM sync_docs WHERE doc_id=?", [doc]) as? String }
    func exists(_ doc: String) throws -> Bool { try db.val("SELECT 1 FROM docs WHERE id=?", [doc]) != nil }
    /// 这几个 uid 在本机的各篇，主文档在前
    func rows(_ uids: [String]) throws -> [CoreDB.Row] {
        try db.all("SELECT d.* FROM docs d JOIN sync_docs s ON s.doc_id=d.id WHERE s.uid IN (\(uids.map { _ in "?" }.joined(separator: ","))) ORDER BY s.main DESC, d.created_at, d.id", uids)
    }

    /// 这几篇文档、这几条书库条目所在的各组 uid（条文 3.3）在本机的各行与书库编号。还没登记的文档不算
    func groups(docs: [String], papers: [String]) throws -> (docs: [String], papers: [String]) {
        let alias = try landed().alias
        let uids = try docs.compactMap { try uid($0) }.flatMap { alias.group(of: $0) } + papers.flatMap { alias.group(of: SyncID.paper($0)) }
        if uids.isEmpty { return ([], []) }
        return (try rows(uids).compactMap { $0.str("id") }, uids.filter { SyncID.kind($0) == .paper }.map(Self.folder))
    }

    /// 书库文献的 uid 里的文件夹名。内核只认 ASCII 的书库编号（`PaperLib.idOK`），转 NFC 前后是同一串字，不必去书库里逐个比对；
    /// 书库不在、或这一篇刚加进书库时也因此照样对得上
    static func folder(_ uid: String) -> String { String(uid.dropFirst(6)) }

    // ---------- 正文 ----------
    /// 一篇的阅读稿切好段的样子。文件变了（大小或修改时间不同）就作废
    final class Body {
        let path: String, stamp: String, text: String, draft: String
        let blocks: [(kind: String, text: String)]
        let anchor: SyncAnchor
        init(path: String, stamp: String, text: String) {
            self.path = path; self.stamp = stamp; self.text = text
            let raw = DocsMD.blocks(text)
            blocks = raw.map { (kind: $0.0, text: $0.1) }
            anchor = DocsChunks.anchor(raw)
            draft = anchor.draft
        }
        func head(_ b: Int) -> String? { blocks.indices.contains(b) ? SyncAnchor.head(blocks[b].text) : nil }
    }
    /// 一个 uid 的 PDF 批注：所在的各个文件与里面的批注，照文件的次序合在一起
    struct Marks {
        struct File { let path: String, stamp: String?, marks: [PJ], updated: Int64?, revision: String }
        var files: [File]
        var byID: [[UInt8]: (mark: PJ, updated: Int64?)] = [:]
        init(_ files: [File]) {
            self.files = files
            for f in files { for m in f.marks { if let id = m.get("id").string, !id.isEmpty, byID[CoreSync.key(id)] == nil { byID[CoreSync.key(id)] = (m, f.updated) } } }
        }
    }
    /// 要用的文件还没有准备好。这一行留着，记下要什么，下一轮在锁外准备
    enum Wait: Error { case body(String), marks(String), unregistered }

    private(set) var bodies: [String: Body] = [:]
    private var marks: [[UInt8]: Marks] = [:]
    /// 读入的这一批里别处未知的 `pdf:`，锁外在本机书库找到的同一份：uid → 书库那一条的 `paper:`
    var libraryCopies: [String: String] = [:]

    func bodyPath(_ row: CoreDB.Row) -> String { CoreDocs.nonEmpty(row, "path") ?? docs.dataPath("imports", (row.str("id") ?? "") + ".md") }
    // 没有这个文件、或还在云端的回 nil；读它会引起下载，而且一直等到下载完
    static func stamp(_ path: String) -> String? { DocsPy.st(path).flatMap { $0.flags & DocsPy.dataless != 0 ? nil : "\($0.size)|\($0.mtime)" } }

    /// 锁外：读这几篇的正文。读不到的不在结果里
    func prepare(bodies ids: Set<String>) throws {
        _ = files.lib.index()          // 基本信息里的 DOI 从书库索引取。先在这里看过有没有变，持锁时就不用去看书库
        for id in ids {
            guard let row = try docs.get(id) else { bodies[id] = nil; continue }
            let path = bodyPath(row), stamp = Self.stamp(path)
            if let b = bodies[id], b.path == path, b.stamp == stamp { continue }
            bodies[id] = nil
            guard let stamp, let text = try? DocsPy.readTextFile(path), Self.stamp(path) == stamp else { continue }
            // 这篇的段落序号若还没换成标准序号（启动时正文读不到），先换再编记录：写出去的锚点与位置一律是标准序号
            try docs.convertBlocks(id, text)
            bodies[id] = Body(path: path, stamp: stamp, text: text)
        }
    }
    /// 锁内：准备好、而且文件没有变过的正文
    func body(_ row: CoreDB.Row) throws -> Body {
        let id = row.str("id") ?? ""
        guard let b = bodies[id], DocsPy.same(b.path, bodyPath(row)), b.stamp == Self.stamp(b.path) else { throw Wait.body(id) }
        return b
    }
    /// 正文切好段后占的地方不小，一批做完只留最近用到的几篇
    func forgetBodies(keep: Set<String>) { if bodies.count > 8 { bodies = keep.count <= 8 ? bodies.filter { keep.contains($0.key) } : [:] }; marks = [:] }

    // ---------- PDF 批注的文件 ----------
    /// 一个 uid 的批注可能在两处：书库文献的在 paperlib/annotations，其余在 annotations。连到书库之前存的、换编号之前存的也算
    func markFiles(_ uid: String) throws -> [String] {
        let group = try SyncView(store).alias.group(of: uid)
        var out = group.filter { SyncID.kind($0) == .paper }.map { files.annotationsFile(Self.folder($0)) }
        for r in try rows(group) { if let id = r.str("id") { out.append(files.docAnnotationsFile(id)) } }
        for r in try db.all("SELECT t.base FROM sync_dirty t JOIN sync_docs s ON s.doc_id=t.a WHERE t.c='docs' AND t.b='id' AND s.uid=?", [uid]) { if let old = r.str("base") { out.append(files.docAnnotationsFile(old)) } }
        return out
    }
    private func readMarks(_ path: String) -> Marks.File? {
        let stamp = Self.stamp(path)
        guard let file = try? CoreFiles.stored(path), Self.stamp(path) == stamp else { return nil }
        if file.revision == "missing" { return .init(path: path, stamp: nil, marks: [], updated: nil, revision: file.revision) }
        guard let stamp else { return nil }
        return .init(path: path, stamp: stamp, marks: file.items, updated: SyncTime.ms(file.updatedAt.string), revision: file.revision)
    }
    func prepare(marks uids: [String]) throws {
        for u in uids {
            let all = try markFiles(u).map(readMarks)
            marks[Self.key(u)] = all.contains { $0 == nil } ? nil : Marks(all.compactMap { $0 })
        }
    }
    func marks(of uid: String) throws -> Marks {
        guard let m = marks[Self.key(uid)], try markFiles(uid).elementsEqual(m.files.map(\.path), by: DocsPy.same),
              m.files.allSatisfy({ $0.stamp == nil ? !DocsPy.exists($0.path) : $0.stamp == Self.stamp($0.path) }) else { throw Wait.marks(uid) }
        return m
    }

    // ---------- 登记 ----------
    struct Identity { var uid: String; var pdf: (path: String, size: Int64, mtime: Double, hash: String)? }
    /// 条文 3.2 的次序，第一个成立的为准。锁外调用，会读文件。现在还定不下来的（PDF 或正文还没下载、正文读不到）回 nil，以后每轮再看
    func identify(_ row: CoreDB.Row, _ library: LibraryPDFs) throws -> Identity? {
        let id = row.str("id") ?? ""
        if let u = try mapped(id) { return Identity(uid: u) }
        if let pdf = docs.sourcePDF(row) {
            let path = DocsPy.expandUser(pdf)
            if let st = DocsPy.st(path), st.isFile {
                if st.flags & DocsPy.dataless != 0 { disk.request(URL(fileURLWithPath: path)); return nil }
                // 读不出（没有权限、读到一半出错）的也算现在定不下来：一篇读不出不能卡住别的改动
                guard let hash = try? SyncID.sha256(of: URL(fileURLWithPath: path)) else { return nil }
                let size = Int64(st.size)
                return Identity(uid: library.match(size: size, hash: hash) ?? SyncID.pdf(sha256: hash), pdf: (path, size, st.mtime, hash))
            }
            let cloud = DocsPy.join(DocsPy.dirname(path), "." + DocsPy.name(path) + ".icloud")
            if DocsPy.exists(cloud) { disk.request(URL(fileURLWithPath: path)); return nil }
            // 原 PDF 已经不在。条文说可以用导入作业里记的 DOI 找回书库条目，而导入作业从来不记 DOI（ImportsCore），所以只剩文字
        }
        try prepare(bodies: [id])
        return bodies[id].map { Identity(uid: SyncID.text($0.text)) }
    }
    /// 说明页与书库文献不读文件就知道是谁
    func mapped(_ id: String) throws -> String? {
        if let v = CoreDocs.jloadPJ(try db.val("SELECT value FROM meta WHERE key=?", ["colldoc:" + id])), let list = v.get("playlist_id").string, !list.isEmpty { return SyncID.collection(list) }
        return try docs.paperMapping(id)?["paper_id"]?.string.map(SyncID.paper)
    }
    /// 书库里已下载的 PDF，按大小找。先比大小再算指纹，不对全库算
    final class LibraryPDFs {
        private let root: String
        private var bySize: [Int64: [(folder: String, path: String)]]?
        init(_ root: String) { self.root = root }
        func match(size: Int64, hash: String) -> String? {
            if bySize == nil {
                var all: [Int64: [(folder: String, path: String)]] = [:]
                for f in DocsPy.listDir(root) ?? [] where PaperLib.idOK(f) {
                    for n in DocsPy.listDir("\(root)/\(f)/pdfs") ?? [] where n.lowercased().hasSuffix(".pdf") && !n.hasPrefix(".") {
                        let p = "\(root)/\(f)/pdfs/\(n)"
                        if let st = DocsPy.st(p), st.isFile, st.flags & DocsPy.dataless == 0 { all[Int64(st.size), default: []].append((f, p)) }
                    }
                }
                bySize = all
            }
            var hit: [String] = []
            // `hash` 是完整的指纹，或别处的 `pdf:` 里截短的那一段；都照 `pdf:` 的长度比
            // 读不出的那一份当作不同
            for x in bySize?[size] ?? [] where (try? SyncID.sha256(of: URL(fileURLWithPath: x.path))).map(SyncID.pdf(sha256:)) == SyncID.pdf(sha256: hash) { hit.append(SyncID.paper(x.folder)) }
            return hit.min { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }
        }
    }

    /// 给还没有登记的文档定标识。`adopting`：用户刚加的（有「新增」的脏行）交给脏行去编；别的是以前定不下来的，这时照首次开启的时间表补编。
    /// 回仍然定不下来的各篇
    @discardableResult
    func register(adopting: Bool) throws -> [String] {
        let todo = try db.all("SELECT * FROM docs WHERE id NOT IN (SELECT doc_id FROM sync_docs) ORDER BY created_at, id")
        if todo.isEmpty { return [] }
        let library = LibraryPDFs(files.lib.papersDir)
        var left: [String] = []
        for row in todo {
            let id = row.str("id") ?? ""
            guard let who = try identify(row, library) else { left.append(id); continue }
            try prepare(bodies: Set(try rows([who.uid]).compactMap { $0.str("id") } + [id]))          // 同一篇的其余各行也要写回
            try prepare(marks: [who.uid])
            try docs.sync {
                try db.tx {
                    guard try exists(id), try uid(id) == nil else { return }
                    // 锁外算好到这里之间可能连上了书库
                    let u = try mapped(id) ?? who.uid
                    try db.run("INSERT INTO sync_docs(doc_id,uid,kind,pdf_path,pdf_size,pdf_mtime,pdf_hash,draft,draft_stamp,made_at) VALUES(?,?,?,?,?,?,?,?,?,?)",
                               [id, u, SyncID.kind(u)?.rawValue ?? "", who.pdf?.path, who.pdf?.size, who.pdf?.mtime, who.pdf?.hash, bodies[id]?.draft, bodies[id]?.stamp, SyncTime.now()])
                    try chooseMain(u)
                    guard adopting, try db.val("SELECT 1 FROM sync_dirty WHERE c='docs' AND a=? AND b='new'", [id]) == nil else { return }
                    let r = try recorder()
                    try adopt(doc: id, r); try adoptKeys(r, only: id); try adoptMembers(r, only: id); try adoptMarks(u, r)
                    try settle(u, Part.all, merged: true)
                }
            }
            forgetBodies(keep: [id])
        }
        return left
    }
    /// 同一个 uid 的几行里哪一行是主文档：书库生成的（i_ 开头）优先，其次最早建的。新加的笔记、对话、成员落到它
    func chooseMain(_ uid: String) throws {
        let ids = try db.all("SELECT s.doc_id FROM sync_docs s LEFT JOIN docs d ON d.id=s.doc_id WHERE s.uid=? ORDER BY d.id IS NULL, s.doc_id NOT LIKE 'i\\_%' ESCAPE '\\', d.created_at, s.doc_id", [uid]).compactMap { $0.str("doc_id") }
        for (i, id) in ids.enumerated() { try db.run("UPDATE sync_docs SET main=? WHERE doc_id=?", [i == 0 ? 1 : 0, id]) }
    }

    // ---------- 要在代码里记的（触发器盖不到，条文 7.3）----------
    /// 要在交易里调用。已经有的脏行只更新时间；`base` 是动笔最早那次载入的版本，已经有的不换
    func mark(_ c: String, _ a: String, _ b: String, base: PJ = .null) throws {
        try db.run("INSERT INTO sync_dirty(c,a,b,t) VALUES(?,?,?,?) ON CONFLICT(c,a,b) DO UPDATE SET t=excluded.t", [c, a, b, SyncTime.now()])
        try setBase(c, a, b, base)
    }
    /// 界面载入这段文字时的 `[t, 设备编号]`
    func setBase(_ c: String, _ a: String, _ b: String, _ base: PJ) throws {
        guard let p = base.array, p.count == 2, let t = p[0].pureInt, let d = p[1].string, t >= 0 else { return }
        try db.run("UPDATE sync_dirty SET base=? WHERE c=? AND a=? AND b=? AND base IS NULL", [PJ.arr([.int(t), .str(d)]).dumps(compact: true), c, a, b])
    }
    /// 批注文件即将改写。只比较已经验证过的旧快照与整理后的新清单。
    func markChanges(_ file: String, owner: String, previous: [PJ], now: [PJ], base: PJ) throws {
        func table(_ a: [PJ]) -> [[UInt8]: PJ] { Dictionary(a.compactMap { m in m.get("id").string.map { (Self.key($0), m) } }, uniquingKeysWith: { a, _ in a }) }
        let old = table(previous)
        // 不在写下的清单里的都算删除：用户删的，以及与同一处的另一条重复、去重时并掉的。并掉的也记：文件里留下的不一定是
        // 投影显示的那一条（文字相同时投影取编号最小的），不记的话两端显示的编号不同，全量核对每次都要写
        let new = table(now)
        let changed = new.filter { old[$0.key].map { $0.dumps(sortKeys: true) } != $0.value.dumps(sortKeys: true) }, gone = Set(old.keys.filter { new[$0] == nil })
        if changed.isEmpty && gone.isEmpty { return }
        try db.tx { for id in Array(changed.keys) + gone { let s = String(decoding: id, as: UTF8.self); try mark("pdfnote", owner, s, base: base.get(s)) } }
        // 同一篇的批注在别处还有文件的（同一 uid 有几行、连到书库之前存的），这次的改动也改过去。编码时几处合在一起读：
        // 不改过去，删掉的一条在别处还在，就删不掉；改过的文字会被排在前面那一处的旧文字顶掉
        guard SyncID.kind(owner) != nil else { return }          // 还没登记的文档不知道别处
        for path in try markFiles(owner) where !DocsPy.same(path, file) {
            guard let f = readMarks(path), f.stamp != nil else { continue }          // 没有这个文件、读不出的不动
            var out = f.marks.filter { m in m.get("id").string.map { !gone.contains(Self.key($0)) } ?? true }
            for (id, m) in changed {
                if let i = out.firstIndex(where: { $0.get("id").string.map(Self.key) == id }) { out[i] = m } else { out.append(m) }
            }
            if out.map({ $0.dumps() }) != f.marks.map({ $0.dumps() }) { try files.putMarks(path, out, expected: f.revision) }
        }
    }
    /// 界面保存时送来的批注之外，原来文件里还有的：在 `base`（界面载入时的编号）里的是用户删的，其余是载入之后同步进来的，留着。
    /// 没带 `base` 的不删任何一条。原来的文件还没下载或读不出的不保存：拿它当空的会把里面的都丢掉。
    func keepUnsent(_ previous: [PJ], _ sent: [PJ], _ base: PJ) -> [PJ] {
        let ids = Set(sent.compactMap { $0.get("id").string.map(Self.key) })
        let gone = Set(base.keys.map(Self.key))
        return sent + previous.filter { m in m.get("id").string.map { !$0.isEmpty && !ids.contains(Self.key($0)) && !gone.contains(Self.key($0)) } ?? false }
    }
    /// GET 批注时一起给的：每条批注文字已落下的 `[t, 设备编号]`，没有文字记录的用它建立的那一条。保存时连同编号一起送回来
    func markBase(_ highlights: PJ) throws -> PJ {
        var out: [(String, PJ)] = [], seen = Set<[UInt8]>()
        for m in highlights.array ?? [] {
            guard let id = m.get("id").string, !id.isEmpty, seen.insert(Self.key(id)).inserted else { continue }
            let r = try store.landed(SyncKey("pdfnote", id, "note")) ?? store.landed(SyncKey("pdfnote", id, "made"))
            out.append((id, .arr([.int(Int(r?.t ?? 0)), .str(r?.d ?? "")])))
        }
        return .obj(out)
    }
    /// 不是书库文献的批注记在谁名下：查登记，还没登记的先记文档编号，处理时再换
    func markOwner(doc: String) throws -> String { try uid(doc) ?? "doc:" + doc }

    /// 整篇移除之前把这一行与正文、批注留一份到 sync-removed/<编号>/。移除可能被另一端后来的内容撤回，那时照远端移除的收法放回来（SyncLand）
    func keepRemoved(_ id: String) throws {
        _ = try keepRow(id)
        guard try docs.paperMapping(id) == nil, let f = readMarks(files.docAnnotationsFile(id)) else { return }
        let owner = try markOwner(doc: id)
        try db.tx { for m in f.marks { if let n = m.get("id").string, !n.isEmpty { try mark("pdfnote", owner, n) } } }
    }
    /// 行删掉之后
    func dropRemoved(_ id: String) throws { if try docs.paperMapping(id) == nil { unlink(files.docAnnotationsFile(id)) } }
}

// 一个文件现在取不取得到（条文 6.5「没有下载」）。打开一个没有下载的文件会一直等到下载完，所以只看本机记着的标记，不连 iCloud：
// 只有占位的（st_flags 有 dataless；`.名字.icloud` 的占位文件由共用包列目录时认出）是没有；云盘里有副本而系统记着不是最新的，可以先读，算尚未最新
struct SyncDisk: SyncDownloads {
    func state(of url: URL) -> SyncDownload {
        guard let st = DocsPy.st(url.path) else { return .absent }
        if st.flags & DocsPy.dataless != 0 { return .absent }
        let v = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
        if v?.isUbiquitousItem == true, v?.ubiquitousItemDownloadingStatus == .notDownloaded { return .absent }
        if v?.isUbiquitousItem == true, v?.ubiquitousItemDownloadingStatus == .downloaded { return .stale }
        return .ready
    }
    func request(_ url: URL) { try? FileManager.default.startDownloadingUbiquitousItem(at: url) }
}
