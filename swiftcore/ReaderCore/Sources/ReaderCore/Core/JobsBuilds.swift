import Foundation

// 替书库的文献「补东西」的工作：照 v2dev/paperlib_build.py 的 PaperBuilds。
// 搬了：工作的清单与状态（排队、进行、取消、完成、出错）、生成摘要（summary，写进书库的 summary.json，原来的先备份）、
//       不在书库里的文档的摘要（DATA/digests/<文档 id>.json）、一页概览、语音输入；
//       PDFKit 排版与提取、分页面识别、翻译核对及进度统一由 NativePDF 提供。
// 一个 CoreApp 对应一个 JobsBuilds（JobsBuilds.shared(app)）。工作只在内存里，重启后清空。
final class JobsBuilds: @unchecked Sendable {
    static let kinds = ["extract", "ocr", "bilingual", "summary", "audio", "overview"]
    static let kindLabel = ["extract": "提取文字", "ocr": "文字识别", "bilingual": "生成阅读稿", "summary": "生成摘要", "audio": "生成朗读语音", "overview": "生成概览"]
    static let writesLibrary: Set<String> = ["bilingual", "summary", "overview"]
    static let summaryMin = 1500
    static let asrLimit = 8 * 1024 * 1024
    static let stageLabel = ["overview": "写概览", "layout": "提取版面", "repair": "修复文字", "metadata": "整理书目", "glossary": "整理术语", "translate": "翻译", "polish": "统一用词", "numbers": "核对数字",
                             "write": "写入文件", "ocr": "文字识别", "local": "本机识别", "proof": "校对", "reading": "读取全文", "outline": "分出小节", "generating": "逐节写摘要",
                             "synthesis": "归纳综合", "upload": "上传 PDF", "extract": "提取文字", "prepare_audio": "准备语音", "voice": "合成语音"]

    struct Cancelled: Error {}

    final class Job {
        let id: String, kind: String, paperId: String, title: String
        var state = "queued", stage: String?, stageLabel: String?, pct = 0.0, error: String?, result: PJ?
        let created: String
        var started: String?, finished: String?, step: String?, span: (Double, Double)?
        var cancel = false
        var docId: String?                       // audio：要生成语音的那份朗读文档
        var regenerate = false                   // audio：重新生成（已有的语音先封存，整篇重做）
        init(kind: String, paperId: String, title: String) {
            id = "pb_" + String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(10))
            self.kind = kind; self.paperId = paperId; self.title = title; created = CoreTime.nowISO()
        }
    }
    final class DocJob { var state = "running", pct = 0.0, stageLabel: String? = "准备中", error: String?, cancel = false }

    let app: CoreApp
    let docs: CoreDocs
    let pd: PaperDocs
    var lib: PaperLib { pd.lib }
    private let cond = NSCondition()
    private var jobs: [Job] = []                 // 新的在前
    private var queue: [Job] = []
    private var audioQueue: [Job] = []            // 生成朗读语音另排一队、另一条线程：一篇要合成好几分钟，不挡住阅读稿和摘要
    private var docJobs: [String: DocJob] = [:]
    // 阅读稿、摘要、识别文字等同时做几篇（同手机端）；同一篇的几项仍按排队顺序一项一项做
    static let parallel = 3
    private var busyPapers = Set<String>()

    private static let regLock = NSLock()
    private static var instances: [ObjectIdentifier: JobsBuilds] = [:]
    static func shared(_ app: CoreApp) -> JobsBuilds {
        regLock.lock(); defer { regLock.unlock() }
        if let c = instances[ObjectIdentifier(app)] { return c }
        let c = JobsBuilds(app)
        instances[ObjectIdentifier(app)] = c
        return c
    }
    private init(_ app: CoreApp) {
        self.app = app
        docs = CoreDocs.shared(app)
        pd = PaperDocs(app: app)
        for k in 0..<Self.parallel {
            let t = Thread { [weak self] in self?.loop(false) }
            t.name = "paperbuild-\(k + 1)"; t.stackSize = 8 << 20
            t.start()
        }
        let a = Thread { [weak self] in self?.loop(true) }
        a.name = "paperbuild-audio"; a.stackSize = 4 << 20
        a.start()
    }

    // ---------- 守门 ----------
    func fake() -> Bool { JobsLLM.fake(app) }
    // 开发实例不写正式的书库
    func checkWrite() throws {
        guard docs.dev else { return }
        func resolve(_ p: String) -> String { let e = DocsPy.expandUser(p); return (try? DocsPy.realPath(e)) ?? e }
        if lib.products != nil { return }   // 只写应用自己的目录
        try FolderLibrary.checkPreviewWrite(app, root: lib.root)
        if resolve(lib.root) == resolve(PaperLib.defaultRoot) {
            throw ApiError(403, "开发实例不写入正式的 Paper Library（测试请把 READER_PAPER_LIBRARY 指到一份复本）", ["dev_blocked": true])
        }
    }

    // ---------- 写摘要用的全文与它的来源（_summary_source）----------
    // 先用阅读稿；没有阅读稿才用 PDF 的文字层或单独识别的文字。回 (全文, draft｜fulltext｜ocr｜none)
    func summarySource(_ pid: String) throws -> (text: String, origin: String) {
        // 产物链：速读稿的直接来源是「整理好的英文原文」。有就用它（prepared）
        if let pm = pd.preparedMarkdown(pid, pdf: try? lib.pdfPath(pid)) {
            let text = PaperLibText.draftText(pm, pages: PaperLibText.pageMap(pm))
            if PLPy.len(text) >= Self.summaryMin { return (text, "prepared") }
        }
        var md: String?
        if let ld = try pd.linkedDoc(pid) { md = try? docs.sync { try docs.text(ld).text } }
        else { md = (try? pd.bilingualMarkdown(pid)) ?? nil }
        var pages: [(Int, String)] = []
        if let full = PLFile.json(try lib.paperDir(pid) + "/papers_full.json"), full.isDict, let list = full["pages"].array {
            pages = try PaperDocs.pageList(list)
            if pages.isEmpty || !PaperLibText.textQualityOK(pages) { pages = [] }
        }
        if let md, !md.isEmpty {
            var text = PaperLibText.draftText(md, pages: PaperLibText.pageMap(md))
            if PLPy.len(text) >= Self.summaryMin {
                if !text.contains("[[p."), !pages.isEmpty { text = PaperLibText.addPages(text, pages) }
                return (text, "draft")
            }
        }
        if !pages.isEmpty {
            let text = PaperLibText.pagedText(pages)
            if PLPy.len(text) >= Self.summaryMin { return (text, "fulltext") }
        }
        let text = PaperLibText.pagedText(try PaperDocs.pageList(pd.ocrPages(pid) ?? []))
        guard PLPy.len(text) >= Self.summaryMin else { return ("", "none") }
        // 这份逐页文字是本机从 PDF 提取的（不是识别出来的）：来源照实记成 fulltext
        let method = PLFile.json(pd.ocrFile(pid)).flatMap { $0.isDict ? $0["method"].string : nil } ?? ""
        return (text, (method.hasPrefix("pymupdf") || method == "pdfkit") ? "fulltext" : "ocr")
    }

    // ---------- 用量预估的累计（_est_add）：meta 表的 est:<种类> ----------
    func estAdd(_ kind: String, _ use: [String: Int], _ size: Int) {
        guard size != 0, (use["in"] ?? 0) != 0 else { return }
        var cur: [(String, PJ)] = [("n", .int(0)), ("in", .int(0)), ("hit", .int(0)), ("out", .int(0)), ("size", .int(0))]
        if let text = (try? app.db.val("SELECT value FROM meta WHERE key=?", ["est:" + kind])) as? String, let v = PJ.parse(text), case .obj(let o) = v, v.get("n").truthy, v.get("size").truthy { cur = o }
        else if kind == "bilingual", let seed = ImportsCore.shared(app).estimateSeed() { cur = seed }      // 还没有记录：用「加入 PDF」转换过的那些工作起算
        func add(_ k: String, _ n: Int) {
            let at = cur.firstIndex { $0.0 == k }
            let old = at.map { cur[$0].1 } ?? .null
            let new: PJ
            switch old {
            case .int(let i): new = .int(i + n)
            case .float(let d): new = .float(d + Double(n))
            case .bool(let b): new = .int((b ? 1 : 0) + n)
            default: return                                   // Python 这里会出错（记录坏了）：不写
            }
            if let at { cur[at].1 = new } else { cur.append((k, new)) }
        }
        add("n", 1); add("size", size)
        for k in ["in", "hit", "out"] { add(k, use[k] ?? 0) }
        _ = try? app.db.tx {
            try app.db.run("INSERT INTO meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", ["est:" + kind, JobsPy.dumps(.obj(cur), ensureASCII: true)])
        }
    }

    // ---------- 清单 ----------
    func view(_ j: Job) -> [String: Any] {
        func s(_ v: String?) -> Any { v ?? NSNull() as Any }
        var pct = j.pct
        if j.state == "running" { let (lo, hi) = j.span ?? (0, 100); pct = JobsPy.round1(lo + pct * (hi - lo) / 100) }
        return ["id": j.id, "kind": j.kind, "paper_id": j.paperId, "title": j.title, "state": j.state, "stage": s(j.stage), "stage_label": s(j.stageLabel), "pct": pct,
                "error": s(j.error), "result": j.result?.any ?? NSNull(), "created": j.created, "started": s(j.started), "finished": s(j.finished), "step": s(j.step),
                "doc_id": s(j.docId), "regenerate": j.regenerate]
    }
    func payload() -> [String: Any] {
        cond.lock(); defer { cond.unlock() }
        return ["jobs": jobs.prefix(40).map { view($0) }]
    }
    // 有没有在排队或进行中的工作（Python 的空闲判断用；应用决定要不要保持清醒时可以问）
    var busy: Bool {
        cond.lock(); defer { cond.unlock() }
        return jobs.contains { $0.state == "queued" || $0.state == "running" } || docJobs.values.contains { $0.state == "running" }
    }
    private func publish(_ j: Job) {
        cond.lock(); let v = view(j); cond.unlock()
        docs.onPublish?("paperbuild", ["job": v])
    }

    func start(_ kindValue: PJ, _ paperId: String) throws -> [String: Any] {
        guard case .str(let kind) = kindValue, Self.kinds.contains(where: { DocsPy.same($0, kind) }) else { throw ApiError(400, "kind 只能是 " + Self.kinds.joined(separator: "、")) }
        let info = try lib.detail(paperId)
        if ["extract", "ocr", "bilingual"].contains(kind), info.pdfName == nil { throw ApiError(409, "这篇没有 PDF", ["no_pdf": true]) }
        if kind == "summary", info.pdfName == nil, PLPy.len(try summarySource(paperId).text) < Self.summaryMin {
            throw ApiError(409, "这篇没有 PDF，也没有正文，无法生成摘要", ["no_text": true])
        }
        if kind == "overview", hasOverview(paperId) == nil { throw ApiError(409, "这篇还没有速读稿，先生成速读稿", ["no_summary": true]) }
        if Self.writesLibrary.contains(kind) { try checkWrite() }
        if kind == "audio" {
            guard let d = try pd.linkedDoc(paperId) else { throw ApiError(409, "这篇尚未打开过，没有朗读稿", ["no_doc": true]) }
            return try startAudio(d, paperId: paperId, title: info.title)
        } else if kind != "extract" {
            let task: LLMTask = ["ocr": .ocr, "bilingual": .translate, "overview": .overview][kind] ?? .summary
            try NativePDF.preflight(app, task, Self.kindLabel[kind] ?? kind)
        }
        return try enqueue(kind, paperId, info.title, docId: nil)
    }
    // 生成朗读语音：书库的文献（经它的 linked 文档）或任何一份朗读文档。先确认做得了（朗读稿是新的、是云端声音、有密钥、开发实例放行），不让它排了队才失败
    func startAudio(_ docId: String, paperId: String? = nil, title: String? = nil, regenerate: Bool = false) throws -> [String: Any] {
        guard let row = try docs.sync({ try docs.get(docId) }) else { throw ApiError(404, "找不到这篇的朗读文档") }
        try audioReady()
        _ = try audioPlan(docId)
        let pid = paperId ?? (try? docs.paperMapping(docId)?["paper_id"]?.string) ?? ""
        return try enqueue("audio", pid, title ?? row.str("title") ?? "", docId: docId, regenerate: regenerate)
    }
    private func enqueue(_ kind: String, _ paperId: String, _ title: String, docId: String?, regenerate: Bool = false) throws -> [String: Any] {
        cond.lock()
        if let j = jobs.first(where: { $0.kind == kind && (docId != nil ? $0.docId == docId : $0.paperId == paperId) && ($0.state == "queued" || $0.state == "running") }) {
            let v = view(j)
            cond.unlock()
            throw ApiError(409, "这篇的「\((Self.kindLabel[kind] ?? kind))」正在进行", ["job": v])
        }
        let j = Job(kind: kind, paperId: paperId, title: title)
        j.docId = docId; j.regenerate = regenerate
        jobs.insert(j, at: 0)
        if jobs.count > 60 {
            var history = 0
            jobs = jobs.filter { job in
                if ["queued","running","cancelling"].contains(job.state) { return true }
                history += 1
                return history <= 60
            }
        }
        if kind == "audio" { audioQueue.append(j) } else { queue.append(j) }
        cond.broadcast()
        let v = view(j)
        cond.unlock()
        docs.onPublish?("paperbuild", ["job": v])
        return v
    }

    func cancel(_ jobId: String) throws -> [String: Any] {
        cond.lock()
        guard let j = jobs.first(where: { $0.id == jobId }) else { cond.unlock(); throw ApiError(404, "未找到该任务") }
        if j.state == "queued" {
            queue.removeAll { $0 === j }; audioQueue.removeAll { $0 === j }
            j.state = "cancelled"; j.finished = CoreTime.nowISO()
        } else if j.state == "running" { j.cancel = true }
        let v = view(j)
        cond.unlock()
        docs.onPublish?("paperbuild", ["job": v])
        return v
    }

    // POST paperlib/builds 的全部：{kind, paper_id} 或 {kind, paper_ids:[…]}（批量：能排的都排，排不了的列在 skipped）。
    // only_missing: true（D68）：已经有阅读稿／速读稿的不重做，列在 skipped；带这个参数时只有一篇也走批量的返回形状
    func startRequest(_ body: PJ) throws -> [String: Any] {
        func guarded(_ kind: PJ, _ pid: String) throws -> [String: Any] {
            do { return try start(kind, pid) }
            catch let e as JobsPaidBlocked { throw ApiError(403, e.description, ["paid_blocked": true]) }
            catch let e as JobsPyError { throw ApiError(500, "服务器错误：" + e.message) }
        }
        let kind = body.get("kind")
        // 生成朗读语音也可以直接给朗读文档：{kind: "audio", doc_id} 或 {kind: "audio", doc_ids:[…]}
        if case .str(let k) = kind, k == "audio", body.get("doc_id").string != nil || body.get("doc_ids").array != nil {
            var dr: [PJ] = [body.get("doc_id")], single = true
            if case .arr(let a) = body.get("doc_ids") { dr = a; single = false }
            let dids = Array(dr.compactMap { $0.string }.filter { !$0.isEmpty }.prefix(200))
            let regen = body.get("regenerate").isTrue              // 重新生成：不看已经生成了多少，整篇重做
            var jobs: [[String: Any]] = [], skipped: [[String: Any]] = []
            for d in dids {
                do {
                    if !regen, body.get("only_missing").isTrue, (try? audioPlan(d).missing.isEmpty) == true { skipped.append(["doc_id": d, "reason": "语音已经全部生成"]); continue }
                    jobs.append(try startAudio(d, regenerate: regen))
                } catch let e as ApiError {
                    if e.extra["paid_blocked"] != nil || e.extra["need_key"] != nil || single { throw e }      // 只给一篇（doc_id）时直接回错误
                    skipped.append(["doc_id": d, "reason": e.message])
                }
            }
            return ["jobs": jobs, "skipped": skipped]
        }
        var raw: [PJ] = [body.get("paper_id")]
        if case .arr(let a) = body.get("paper_ids") { raw = a }
        let ids = Array(raw.compactMap { $0.string }.filter { !$0.isEmpty }.prefix(200))
        if ids.isEmpty { throw ApiError(400, "需要 paper_id 或 paper_ids") }
        let onlyMissing = body.get("only_missing").isTrue
        if ids.count == 1, !onlyMissing { return ["jobs": [try guarded(kind, ids[0])], "skipped": [Any]()] }
        var jobs: [[String: Any]] = [], skipped: [[String: Any]] = []
        for pid in ids {
            do {
                if onlyMissing, case .str(let k) = kind {
                    let info: PaperLib.Detail? = k == "bilingual" || k == "summary" ? try lib.detail(pid) : nil
                    if let info, k == "bilingual" ? info.bilingualMd != nil : info.hasSummary { skipped.append(["paper_id": pid, "reason": "已经有了，没有重做"]); continue }
                    if k == "overview" {
                        guard let has = hasOverview(pid) else { skipped.append(["paper_id": pid, "reason": "还没有速读稿"]); continue }
                        if has { skipped.append(["paper_id": pid, "reason": "已经有了，没有重做"]); continue }
                    }
                    if k == "audio", let d = try pd.linkedDoc(pid), (try? audioPlan(d).missing.isEmpty) == true { skipped.append(["paper_id": pid, "reason": "语音已经全部生成"]); continue }
                }
                jobs.append(try guarded(kind, pid))
            } catch let e as ApiError {
                // 开发实例挡下、没有密钥：整批都一样，直接回
                if e.status == 403 && e.extra["paid_blocked"] != nil { throw e }
                if e.status == 500 || e.extra["dev_blocked"] as? Bool == true || e.extra["need_key"] as? Bool == true { throw e }
                skipped.append(["paper_id": pid, "reason": e.message])
            }
        }
        return ["jobs": jobs, "skipped": skipped]
    }

    private func stage(_ j: Job, _ stage: String, _ pct: Double? = nil) throws {
        cond.lock()
        if j.cancel { cond.unlock(); throw Cancelled() }
        j.stage = stage; j.stageLabel = Self.stageLabel[stage] ?? stage
        if let pct { j.pct = JobsPy.round1(pct) }
        let v = view(j)
        cond.unlock()
        docs.onPublish?("paperbuild", ["job": v])
    }

    private func loop(_ audio: Bool) {
        while true {
            cond.lock()
            let j: Job
            if audio {
                while audioQueue.isEmpty { cond.wait() }
                j = audioQueue.removeFirst()
            } else {
                // 领排在最前、而且那一篇没有别的工作在做的
                var pick: Int? { queue.firstIndex { !busyPapers.contains($0.paperId) } }
                while pick == nil { cond.wait() }
                j = queue.remove(at: pick!)
                busyPapers.insert(j.paperId)
            }
            j.state = "running"; j.started = CoreTime.nowISO()
            cond.unlock()
            publish(j)
            do {
                let result: PJ
                switch j.kind {
                case "extract": result = try doExtract(j)
                case "ocr": result = try doOcr(j)
                case "bilingual": result = try doBilingual(j)
                case "audio": result = try doAudio(j)
                case "overview": try stage(j, "overview", 10); result = .obj([("overview", try overview(j.paperId))])
                default: result = try doSummary(j)
                }
                cond.lock()
                j.state = "done"; j.pct = 100; j.result = result; j.stage = nil; j.stageLabel = nil
                cond.unlock()
                docs.sync { _ = try? docs.event("import", "\((Self.kindLabel[j.kind] ?? j.kind))完成：\(j.title)") }
                // 设置 › 文献处理：生成阅读稿之后接着写摘要
                if j.kind == "bilingual", (try? SettingsPrefs(app: app).all()["auto_summary"]).map({ PJ.from($0).truthy }) ?? false, !((try? lib.detail(j.paperId).hasSummary) ?? true) {
                    do { _ = try start(.str("summary"), j.paperId) } catch { NSLog("ReaderCore：[书库] %@ 的摘要没有接着排上：%@", j.paperId, "\(error)") }
                }
            } catch is Cancelled {
                cond.lock(); j.state = "cancelled"; cond.unlock()
            } catch let e as JobsPaidBlocked {
                cond.lock(); j.state = "error"; j.error = e.description; cond.unlock()
            } catch let e as ApiError {
                cond.lock(); j.state = "error"; j.error = e.message; cond.unlock()
            } catch {
                let name = (error as? JobsPyError)?.type ?? String(describing: type(of: error))
                NSLog("ReaderCore：[书库] %@ %@ 失败：%@", j.kind, j.paperId, "\(error)")
                cond.lock(); j.state = "error"; j.error = "\((Self.kindLabel[j.kind] ?? j.kind))时发生未预期的错误（\(name)），详情在日志文件"; cond.unlock()
            }
            cond.lock(); j.finished = CoreTime.nowISO()
            if !audio { busyPapers.remove(j.paperId); cond.broadcast() }    // 同一篇排着的下一项可以领了
            cond.unlock()
            publish(j)
        }
    }

    // 逐节写摘要时的进度：各阶段换算成整体的百分比
    private static let stagePct: [String: (Double, Double)] = ["outline": (5, 12), "generating": (12, 88), "synthesis": (88, 94)]
    private static func progressOf(_ stage: String, _ i: Int, _ n: Int) -> (label: String, pct: Double) {
        let (lo, hi) = stagePct[stage] ?? (0, 0)
        let label = (stageLabel[stage] ?? stage) + (stage == "generating" && n != 0 ? " \(i)/\(n)" : "")
        return (label, JobsPy.round1(lo + (hi - lo) * (n != 0 ? Double(i) / Double(n) : 0)))
    }

    // ---------- audio：照这篇现在的朗读设置（声音、朗读稿、跳过的部分）把整篇的语音先合成好，写进语音缓存 ----------
    // 朗读稿由应用登记（POST /scripts）；这里只合成登记好的、还没有缓存的语音片段。和播放用同一个合成排队（优先级 2，播放中的这篇先做）
    struct AudioPlan { let docId: String, family: String, voice: String, source: String, total: Int, missing: [(n: Int, text: String, sentences: [String]?)] }
    static let audioWindow = 10                   // 同时交给合成排队的段数：比云端线数（8）多一点，线一空就有下一段
    static let audioFatal: Set<String> = ["auth", "quota", "paid_blocked", "cancelled"]

    func audioReady() throws {
        let synth = CoreSynth.shared(app), eng = synth.engine
        if eng.fake { return }
        if !eng.paidAllowed { throw ApiError(403, JobsPaidBlocked.message, ["paid_blocked": true]) }
        let target = eng.target()
        if !target.hasKey() { throw ApiError(409, "尚未设置 \(target.service.name) 密钥", ["need_key": true]) }
    }
    func audioPlan(_ docId: String) throws -> AudioPlan {
        let synth = CoreSynth.shared(app)
        return try docs.sync {
            guard let doc = try docs.get(docId) else { throw ApiError(404, "找不到这篇的朗读文档") }
            guard let voice = doc.str("voice"), let fam = synth.speech.voiceFamily(voice) else { throw ApiError(409, "这篇还没有设定朗读声音", ["no_voice": true]) }
            let source = doc.str("source") ?? "", vname = DocsPy.partition(voice, ":").2
            if CoreSpeech.channelOf(fam, source) != "cloud" { throw ApiError(409, "这篇用的不是云端声音，不能提前生成", ["not_cloud": true]) }
            guard let rec = try synth.speech.scriptActive(doc, fam) else { throw ApiError(409, "这篇的朗读稿尚未准备好，请打开后再生成", ["no_script": true]) }
            if rec.stale { throw ApiError(409, "文件已变更，打开这篇更新朗读稿之后再生成", ["stale": true]) }
            let segs = rec.segs
            let cur = try synth.speech.currentRecipe(fam, vname, source)
            var missing: [(n: Int, text: String, sentences: [String]?)] = []
            for k in 0..<segs.count where !synth.speech.resolve(segs.texts[k], fam, vname, source, recipe: cur, hash: segs.hashes[k]).usable {
                missing.append((k, segs.texts[k], segs.sentences(k)))
            }
            return AudioPlan(docId: docId, family: fam, voice: vname, source: source, total: segs.count, missing: missing)
        }
    }
    // 重新生成之前：这篇现在的朗读稿、现在的声音已经有的语音，移进封存文件夹（音频库「封存」的同一个位置，子文件夹「重新生成」），不删除。回传移走的段数
    func audioArchiveExisting(_ docId: String) throws -> Int {
        let synth = CoreSynth.shared(app)
        let names: [String] = try docs.sync {
            guard let doc = try docs.get(docId) else { throw ApiError(404, "找不到这篇的朗读文档") }
            guard let voice = doc.str("voice"), let fam = synth.speech.voiceFamily(voice) else { throw ApiError(409, "这篇还没有设定朗读声音", ["no_voice": true]) }
            let source = doc.str("source") ?? "", vname = DocsPy.partition(voice, ":").2
            guard let rec = try synth.speech.scriptActive(doc, fam) else { throw ApiError(409, "这篇的朗读稿尚未准备好，请打开后再生成", ["no_script": true]) }
            let cur = try synth.speech.currentRecipe(fam, vname, source)
            var out: [String] = [], seen = Set<String>()
            for k in 0..<rec.segs.count {
                if let n = synth.speech.resolve(rec.segs.texts[k], fam, vname, source, recipe: cur, hash: rec.segs.hashes[k]).name, seen.insert(n).inserted { out.append(n) }
            }
            return out
        }
        if names.isEmpty { return 0 }
        let sub = CoreAudio.shared(app).archiveDir() + "/重新生成"
        try FileManager.default.createDirectory(atPath: sub, withIntermediateDirectories: true)
        var moved = 0
        for n in names {
            let src = synth.speech.cachePath(n)
            if DocsPy.exists(src), CoreAudio.archiveMove(src, sub) == nil { throw ApiError(500, "已有语音未能移入封存文件夹（\(n)）") }
            moved += 1
        }
        try synth.speech.indexScan()          // 一次同步索引（逐个 forget 会每段都重推一次进度）
        return moved
    }
    private func doAudio(_ j: Job) throws -> PJ {
        guard let did = j.docId else { throw ApiError(409, "这篇尚未打开过，没有朗读稿", ["no_doc": true]) }
        try stage(j, "prepare_audio", 0)
        try audioReady()
        if j.regenerate { _ = try audioPlan(did); _ = try audioArchiveExisting(did) }      // 先确认做得了（云端声音、朗读稿是新的），再封存已有的
        let p = try audioPlan(did)
        let synth = CoreSynth.shared(app)
        let todo = p.missing
        var pending: [(i: Int, w: SynthWaiter)] = []
        var next = 0, settled = 0, failed = 0, tries: [Int: Int] = [:], lastError: String?
        func submit(_ i: Int) throws {
            let s = todo[i]
            let w = try docs.sync { try synth.request(s.text, p.family, p.voice, p.source, prio: 2, origin: "prebuild", sentences: s.sentences, docId: did, n: s.n) }
            pending.append((i, w))
        }
        func progress() throws {
            let label = "合成语音 \(settled)/\(todo.count)" + (synth.paused() ? "（合成已暂停）" : "")
            cond.lock()
            if j.cancel { cond.unlock(); throw Cancelled() }
            j.stage = "voice"; j.stageLabel = label; j.pct = todo.isEmpty ? 100 : JobsPy.round1(Double(settled) * 100 / Double(todo.count))
            let v = view(j)
            cond.unlock()
            docs.onPublish?("paperbuild", ["job": v])
        }
        do {
            try progress()
            while settled < todo.count {
                while pending.count < Self.audioWindow && next < todo.count { try submit(next); next += 1 }
                let head = pending[0]
                if !head.w.wait(1) {
                    cond.lock(); let c = j.cancel; cond.unlock()
                    if c { throw Cancelled() }
                    continue
                }
                pending.removeFirst()
                if head.w.state == "done" || head.w.state == "cached" { settled += 1 }
                else {
                    lastError = head.w.error
                    if Self.audioFatal.contains(head.w.kind ?? "") { throw ApiError(502, head.w.error ?? "语音合成失败") }
                    let t = (tries[head.i] ?? 0) + 1
                    tries[head.i] = t
                    if t < 3 { try submit(head.i) } else { settled += 1; failed += 1 }
                }
                try progress()
            }
        } catch {
            for x in pending { synth.withdraw(x.w) }
            throw error
        }
        if failed > 0 { throw ApiError(502, "有 \(failed) 段没有合成成功（\(DocsPy.prefix(lastError ?? "", 80))），再生成一次会只补这几段") }
        return .obj([("doc_id", .str(did)), ("segments", .int(p.total)), ("made", .int(todo.count))])
    }

    // ---------- summary：补摘要，写进书库的 summary.json（原来的先备份）----------
    private func doSummary(_ j: Job) throws -> PJ {
        let pid = j.paperId
        try checkWrite()
        try stage(j, "reading", 5)
        let d = try lib.writeDir(pid)
        var meta = JobsFiles.readJSON(try lib.paperDir(pid) + "/meta.json") ?? .null
        if case .obj = meta {} else { meta = .obj([]) }
        var (text, origin) = try summarySource(pid)
        let draft: PJ? = nil
        // 产物链：速读稿从「整理好的英文原文」写。没有这一份、也没有阅读稿（阅读稿里的英文就是它）而有 PDF：先整理（一篇只做一次，
        // 之后生成阅读稿直接拿它翻译），不生成阅读稿、不翻译。没有 PDF 的，有什么文字用什么。
        if origin != "prepared", origin != "draft", try lib.detail(pid).pdfName != nil {
            cond.lock(); j.step = "prepare"; j.span = (0, 60); cond.unlock()
            try doPrepare(j)
            cond.lock(); j.step = "summary"; j.span = (60, 100); j.pct = 0; cond.unlock()
            try stage(j, "reading", 2)
            (text, origin) = try summarySource(pid)
        }
        if origin == "none" {
            if try lib.detail(pid).pdfName == nil { throw ApiError(409, "这篇没有 PDF，也没有正文，无法生成摘要", ["no_text": true]) }
            throw ApiError(502, "整理出的正文过少，无法生成摘要")
        }
        try NativePDF.preflight(app, .summary, "生成摘要")
        var titleZh = ""
        let old = JobsFiles.readJSON(try lib.summaryPath(pid))
        if let old, case .obj = old, case .str(let t) = old.get("title_zh") { titleZh = PLPy.strip(t) }
        let lock = NSLock()
        var used = ["in": 0, "hit": 0, "out": 0]
        let isFake = fake()
        let payload: PJ
        do {
            payload = try JobsSummary.run({ [app] system, user, maxTokens in
                let (raw, u) = try JobsLLM.chatOnce(app: app, messages: [("system", system), ("user", user)], maxTokens: maxTokens, what: "生成摘要", jsonMode: true, timeout: 300, temperature: 0.3, task: .summary)
                let a = try JobsLLM.pyInt(u.get("prompt_tokens")), b = try JobsLLM.pyInt(u.get("prompt_cache_hit_tokens")), c = try JobsLLM.pyInt(u.get("completion_tokens"))
                lock.lock(); used["in"]! += a; used["hit"]! += b; used["out"]! += c; lock.unlock()
                return raw
            }, meta: meta, text: text, origin: origin, titleZh: titleZh, progress: { [self] stage, i, n in
                let (label, pct) = Self.progressOf(stage, i, n)
                // 改状态和取要送出去的那一份在同一把锁里：几条线程同时报进度时，每一笔事件带的是它自己那一步
                cond.lock(); j.stage = stage; j.stageLabel = label; j.pct = pct; let v = view(j); cond.unlock()
                docs.onPublish?("paperbuild", ["job": v])
            }, cancelled: { [self] in cond.lock(); defer { cond.unlock() }; return j.cancel }, fake: isFake)
        } catch is JobsSummary.Cancelled { throw Cancelled() }
        catch let e as JobsSummary.Failure { throw ApiError(502, e.message) }
        try stage(j, "write", 95)
        let target = d + "/summary.json"
        var backup: String?
        if PLFile.exists(target) {
            backup = "summary.json.reader-backup-\(Int(Date().timeIntervalSince1970 * 1000))"
            try JobsFiles.copy(target, d + "/" + backup!)
        }
        try JobsFiles.writeViaTemp(target, temp: d + "/.summary.json.\(ProcessInfo.processInfo.processIdentifier).tmp", JobsPy.dumps(payload, ensureASCII: false, indent: 2))
        if case .str(let zh) = payload.get("title_zh") { _ = saveTitleZh(pid, zh) }        // 译出的中文题名回写书目
        let olds = (PLFile.scan(d) ?? []).map { $0.name }.filter { PLPy.hasPrefix($0, "summary.json.reader-backup-") }.sorted { PLPy.less($0, $1) }
        for name in olds.dropLast(2) { unlink(d + "/" + name) }
        _ = lib.index(force: true)
        let chapters = payload.get("chapters").array ?? []
        let prov = payload.get("_provenance")
        var out: [(String, PJ)] = [("chapters", .int(chapters.count)), ("chars", .int(chapters.reduce(0) { $0 + PLPy.len($1.get("body").string ?? "") })),
                                   ("backup", backup.map { .str($0) } ?? .null), ("from", .str(origin)), ("mode", prov.get("mode")),
                                   ("soft", .int(prov.get("soft_sections").array?.count ?? 0)), ("failed", .int(prov.get("failed_sections").array?.count ?? 0))]
        if let draft, draft.truthy { out.append(("draft", draft.get("file"))); out.append(("doc_id", draft.get("doc_id"))) }
        if !isFake, used["in"]! != 0 {
            out.append(("usage", .obj([("in", .int(used["in"]!)), ("hit", .int(used["hit"]!)), ("out", .int(used["out"]!))])))
            estAdd("summary", used, PLPy.len(text))
        }
        return .obj(out)
    }

    // ---------- 工作结束后：这篇的阅读稿换成新的来源（_refresh_doc）；出错只记日志 ----------
    private func refreshDoc(_ pid: String, raw: Bool?) -> [(String, PJ)] {
        do {
            _ = lib.index(force: true)
            let r = try pd.importsEnsure(pid, force: true, raw: raw)
            return [("doc_id", .str(r.docId)), ("source", .str(r.source)), ("changed", .bool(r.changed))]
        } catch { NSLog("ReaderCore：[书库] %@ 的阅读稿没有更新：%@", pid, "\(error)"); return [] }
    }
    // 逐页文字存在阅读器自己的文件夹（DATA/paperlib/ocr/<库 id>.json），书库不写
    private func savePages(_ pid: String, _ pages: [PJ], _ method: String) throws {
        let f = pd.ocrFile(pid)
        try ImportsFS.mkdirs(ImportsFS.parent(f))
        try ImportsFS.atomicWrite(f, Data(JobsPy.dumps(.obj([("paper_id", .str(pid)), ("pages", .arr(pages)), ("method", .str(method)), ("at", .str(CoreTime.nowISO()))]), ensureASCII: false).utf8))
    }
    // [(int(p.get("page") or i + 1), str(p.get("text") or ""))]
    private static func pagePairs(_ pages: [PJ]) throws -> [(Int, String)] {
        try pages.enumerated().map { i, p in
            let page = p.get("page")
            let n: Int
            switch page {
            case _ where !page.truthy: n = i + 1
            case .int(let v): n = v
            case .float(let d) where d.isFinite: n = Int(d.rounded(.towardZero))
            case .bool: n = 1
            case .str(let s): guard case .some(.some(let v)) = CoreDocs.pyInt(s) else { throw JobsPyError(type: "ValueError", message: "invalid literal for int() with base 10: \(JobsPy.repr(s))") }; n = v
            default: throw JobsPyError(type: "TypeError", message: "int() argument must be a string, a bytes-like object or a real number, not '\(page.typeName)'")
            }
            return (n, textOf(p))
        }
    }
    private static func textOf(_ p: PJ) -> String { let t = p.get("text"); return t.truthy ? JobsPy.str(t) : "" }
    private func native(_ j: Job, _ pdf: String) throws -> NativePDF {
        try NativePDF(app, pdf) { [self] name, i, n, scan in
            let p = ImportsCore.pct(name, Double(i), Double(n), ocr: scan)
            try stage(j, name, name == "extract" || name == "ocr" ? Double(i) / Double(max(1,n)) * 90 : min(95,p))
        }
    }

    private func doExtract(_ j: Job) throws -> PJ {
        let pid = j.paperId
        let pdf = try lib.pdfPath(pid) ?? "None"
        try stage(j, "extract", 10)
        let engine = try native(j, pdf)
        let pages = try engine.raw()
        try engine.verifySource()
        try stage(j, "write", 97)
        if let reason = ImportsText.textQuality(try Self.pagePairs(pages)) { throw ApiError(409, reason + "。可以改用「文字识别」（DeepSeek，付费）", ["no_text": true]) }
        try savePages(pid, pages, "pdfkit")
        return .obj([("pages", .int(pages.count)), ("chars", .int(pages.reduce(0) { $0 + PLPy.len(Self.textOf($1)) }))] + refreshDoc(pid, raw: true))       // 用户要的就是这份文字
    }

    // ---------- ocr：文字识别（pdf_ocr.py --pages-job）＋比照校对 ----------
    private func doOcr(_ j: Job) throws -> PJ {
        let pid = j.paperId
        let pdf = try lib.pdfPath(pid) ?? "None"
        let engine = try native(j, pdf)
        let result = try engine.recognize()
        let pages = result.pages, report = result.warnings.map { PJ.str($0) }
        try stage(j, "write", 97)
        try savePages(pid, pages, "ocr+proof:" + result.engines.sorted().joined(separator: "+") + "+provider")
        let cmp: [(String, PJ)] = [("report", .arr(report)), ("sha256", .str(engine.digest))]
        let f = pd.ocrFile(pid)
        try ImportsFS.atomicWrite(String(f.dropLast(".json".count)) + ".compare.json", Data(JobsPy.dumps(.obj(cmp), ensureASCII: false).utf8))
        return .obj([("pages", .int(pages.count)), ("chars", .int(pages.reduce(0) { $0 + PLPy.len(Self.textOf($1)) })), ("report", .arr(Array(report.prefix(20))))] + refreshDoc(pid, raw: true))
    }

    // 速读稿只整理原文，不触发翻译。
    private func doPrepare(_ j: Job) throws {
        let pid = j.paperId
        guard let pdf = try lib.pdfPath(pid) else { throw ApiError(409, "找不到 PDF。") }
        if pd.preparedFile(pid, pdf: pdf) != nil { return }
        try ImportsProc.withTempDir("reader-prepare-") { tmp in
            _ = try native(j, pdf).prepare(in: URL(fileURLWithPath: tmp))
            try stage(j, "metadata", 99)
            guard savePrepared(pid, from: tmp) else { throw ApiError(500, "整理后的原文保存失败") }
        }
    }
    // 整理到「书目」为止在整篇转换进度里走到的位置（之后是术语、翻译、润色、核对数字）
    static func prepareScale(ocr: Bool) -> Double {
        let end = ImportsCore.pct("glossary", 0, 1, ocr: ocr)
        return end > 1 ? 100 / end : 1
    }
    // 把转换结果文件夹里的那一份（.json、.md、assets/）放进阅读器自己的文件夹；先放到旁边再整个换上去。回有没有存成
    @discardableResult
    private func savePrepared(_ pid: String, from folder: String) -> Bool {
        let fm = FileManager.default
        let dst = pd.preparedDir(pid), tmp = dst + ".tmp-\(UUID().uuidString)"
        guard PLFile.isFile(folder + "/" + PaperDocs.preparedJSON), PLFile.isFile(folder + "/" + PaperDocs.preparedMD) else { return false }
        do {
            try? fm.removeItem(atPath: tmp)
            try fm.createDirectory(atPath: tmp, withIntermediateDirectories: true)
            for name in [PaperDocs.preparedJSON, PaperDocs.preparedMD] { try fm.copyItem(atPath: folder + "/" + name, toPath: tmp + "/" + name) }
            if PLFile.isDir(folder + "/assets") { try fm.copyItem(atPath: folder + "/assets", toPath: tmp + "/assets") }
            if fm.fileExists(atPath: dst) {
                _ = try fm.replaceItemAt(URL(fileURLWithPath: dst), withItemAt: URL(fileURLWithPath: tmp),
                    backupItemName: "previous-" + UUID().uuidString, options: .withoutDeletingBackupItem)
            } else { try fm.moveItem(atPath: tmp, toPath: dst) }
            return true
        } catch {
            try? fm.removeItem(atPath: tmp)
            NSLog("ReaderCore：[书库] %@ 的整理后的原文保存失败：%@", pid, "\(error)")
            return false
        }
    }

    // ---------- bilingual：生成对照稿，照文献套件的格式写进书库（新文件）----------
    private func doBilingual(_ j: Job) throws -> PJ {
        let pid = j.paperId
        try checkWrite()
        let info = try lib.detail(pid)
        let pdf = try lib.pdfPath(pid) ?? "None"
        let (result, name, assetsName, nImg): (PJ, String, String, Int) = try ImportsProc.withTempDir("reader-bilingual-") { tmp in
            let prepared = pd.preparedFile(pid, pdf: pdf)
            let result = try native(j, pdf).convert(in: URL(fileURLWithPath: tmp), existing: prepared) {
                if prepared == nil && !self.savePrepared(pid, from: tmp) { throw ApiError(500, "整理后的原文未保存，暂停翻译。") }
            }
            try stage(j, "write", 97)
            guard let mdPath = result["md_path"]?.string else { throw JobsPyError(type: "KeyError", message: "'md_path'") }
            let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = .current; f.dateFormat = "yyyyMMdd"
            let stored = try pd.storeDraft(pid, mdPath: mdPath, date: f.string(from: Date()), info: info, pdf: pdf)
            let name = stored.name, assetsName = stored.assetsName, nImg = stored.images
            return (result, name, assetsName, nImg)
        }
        do { _ = saveTitleZh(pid, try ImportsText.titleZhFound(lib, pid)) }          // 这次转换译出的中文题名回写书目
        catch { NSLog("ReaderCore：[书库] %@ 的中文题名没有回写：%@", pid, "\(error)") }
        return .obj([("file", .str(name)), ("assets", nImg != 0 ? .str(assetsName) : .null), ("pages", result.get("pages")), ("report", .arr(Array((result.get("report").array ?? []).prefix(20))))]
                    + refreshDoc(pid, raw: nil))
    }

    // save_title_zh：把中文题名写进书库这一篇的 meta.json（放在 title 后面；原来有空的 title_zh 就填在原处）。
    // 书目已经有中文题名、原文就是中文、书目读不到或坏了：都不动。回有没有写
    func saveTitleZh(_ pid: String, _ value: String) -> Bool {
        let zh = PLPy.strip(PLPy.oneSpace(value))
        guard !zh.isEmpty, PaperLibText.isZh(zh), let d = try? lib.paperDir(pid) else { return false }
        let f = d + "/meta.json"
        guard let bytes = PLFile.bytes(f), !bytes.starts(with: [0xEF, 0xBB, 0xBF]), let text = String(data: bytes, encoding: .utf8),
              let meta = PJ.parse(PLPy.universalNewlines(text)), case .obj(let pairs) = meta else { return false }
        let cur = meta.get("title_zh")
        if !PLPy.strip(cur.truthy ? JobsPy.str(cur) : "").isEmpty { return false }
        let title = meta.get("title").truthy ? meta.get("title") : meta.get("title_en")
        if PaperLibText.isZh(title.truthy ? JobsPy.str(title) : "") { return false }
        if lib.products != nil {
            guard let output = try? lib.writeDir(pid), lib.localTitle(pid).isEmpty else { return false }
            do { try Data(zh.utf8).write(to: URL(fileURLWithPath: output + "/title-zh.txt"), options: .withoutOverwriting); return true }
            catch { return false }
        }
        let has = pairs.contains { DocsPy.same($0.0, "title_zh") }
        var out: [(String, PJ)] = [], done = false
        for (k, v) in pairs {
            if DocsPy.same(k, "title_zh") { out.append((k, .str(zh))); done = true; continue }
            out.append((k, v))
            if DocsPy.same(k, "title"), !has { out.append(("title_zh", .str(zh))); done = true }
        }
        if !done { out.append(("title_zh", .str(zh))) }
        do { try JobsFiles.writeViaTemp(f, temp: d + "/.meta.json.\(ProcessInfo.processInfo.processIdentifier).tmp", JobsPy.dumps(.obj(out), ensureASCII: false, indent: 2) + "\n") }
        catch { NSLog("ReaderCore：[书库] %@ 的中文题名没有回写：%@", pid, "\(error)"); return false }
        return true
    }

    // ---------- 不在书库里的文档的摘要（D60）：存在 DATA/digests/<文档 id>.json；一篇一个背景线程，状态只在内存里 ----------
    func docDigestFile(_ docId: String) -> String { docs.dataPath("digests", docId + ".json") }

    func docDigest(_ docId: String) throws -> [String: Any] {
        _ = try docs.sync { try docs.require(docId) }
        let v = JobsFiles.readJSON(docDigestFile(docId))
        var summary: Any = NSNull()
        if let v, case .obj = v, case .arr(let ch) = v.get("chapters"), !ch.isEmpty { summary = ["chapters": PJ.arr(ch).any, "overview": v.get("overview").any] as [String: Any] }
        cond.lock()
        var job: Any = NSNull()
        if let j = docJobs[docId] { job = ["state": j.state, "pct": j.pct, "stage_label": j.stageLabel ?? NSNull() as Any, "error": j.error ?? NSNull() as Any] as [String: Any] }
        cond.unlock()
        return ["doc_id": docId, "summary": summary, "claims": [Any](), "job": job]
    }

    func docDigestStart(_ docId: String) throws -> [String: Any] {
        if let p = try docs.sync({ try docs.paperOf(docId) }), !p.isEmpty { throw ApiError(409, "这篇是书库的文献，摘要在书库里生成") }
        let (text, row) = try docs.sync { try docs.text(docId) }
        if PLPy.len(text) < Self.summaryMin { throw ApiError(409, "正文过少，无法生成摘要", ["no_text": true]) }
        try NativePDF.preflight(app, .summary, "生成摘要")
        cond.lock()
        if docJobs[docId]?.state == "running" { cond.unlock(); throw ApiError(409, "这篇的摘要正在生成") }
        let j = DocJob()
        docJobs[docId] = j
        cond.unlock()
        let title = row.str("title") ?? ""
        let t = Thread { [self] in docDigestRun(docId, title, text, j) }
        t.name = "docdigest"; t.stackSize = 8 << 20
        t.start()
        return try docDigest(docId)
    }

    func docDigestCancel(_ docId: String) throws -> [String: Any] {
        cond.lock()
        if let j = docJobs[docId], j.state == "running" { j.cancel = true }
        cond.unlock()
        return try docDigest(docId)
    }

    private func docDigestRun(_ docId: String, _ title: String, _ text: String, _ j: DocJob) {
        do {
            let parts = title.components(separatedBy: "｜")
            let payload = try JobsSummary.run({ [app] system, user, maxTokens in
                try JobsLLM.chatOnce(app: app, messages: [("system", system), ("user", user)], maxTokens: maxTokens, what: "生成摘要", jsonMode: true, timeout: 300, temperature: 0.3, task: .summary).text
            }, meta: .obj([("title", .str(parts[0]))]), text: text, origin: "draft", titleZh: parts.count > 1 ? parts[1] : "", progress: { [self] stage, i, n in
                let (label, pct) = Self.progressOf(stage, i, n)
                cond.lock(); j.stageLabel = label; j.pct = pct; cond.unlock()
            }, cancelled: { [self] in cond.lock(); defer { cond.unlock() }; return j.cancel }, fake: fake())
            let f = docDigestFile(docId)
            try FileManager.default.createDirectory(atPath: (f as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            if PLFile.exists(f) { try JobsFiles.copy(f, f + ".bak") }                  // 原来的留一份
            let tmp = (f as NSString).deletingLastPathComponent + "/.\((f as NSString).lastPathComponent).\(ProcessInfo.processInfo.processIdentifier)-\(String(format: "%08x", UInt32.random(in: 0...UInt32.max))).tmp"
            try JobsFiles.writeViaTemp(f, temp: tmp, JobsPy.dumps(payload, ensureASCII: false, indent: 2))
            cond.lock(); j.state = "done"; j.pct = 100; j.stageLabel = "做好了"; cond.unlock()
        } catch is JobsSummary.Cancelled {
            cond.lock(); j.state = "cancelled"; j.stageLabel = "已取消"; cond.unlock()
        } catch {
            cond.lock(); j.state = "error"; j.error = JobsSummary.message(error); cond.unlock()
        }
    }

    // 这篇的速读稿里有没有概览。没有速读稿回 nil
    func hasOverview(_ pid: String) -> Bool? {
        guard let path = try? lib.summaryPath(pid), let v = JobsFiles.readJSON(path), case .arr(let ch) = v.get("chapters"), !ch.isEmpty else { return nil }
        return v.get("overview").truthy
    }
    // 这些文献里有速读稿、还没有概览的（清单的「生成概览 · N 篇」用）
    func overviewMissing(_ ids: [String]) -> [String] { ids.filter { hasOverview($0) == false } }

    // ---------- overview：给已有的摘要补一页概览（W6）。只用各小节的摘要作输入，一次调用，直接回结果 ----------
    func overview(_ pid: String) throws -> PJ {
        try checkWrite()
        let d = try lib.writeDir(pid)
        let target = d + "/summary.json"
        guard let old = JobsFiles.readJSON(try lib.summaryPath(pid)), case .obj(var pairs) = old, case .arr(let chapters) = old.get("chapters"), !chapters.isEmpty else {
            throw ApiError(409, "这篇还没有摘要，先生成摘要")
        }
        try NativePDF.preflight(app, .overview, "生成概览")
        let entries = chapters.filter { if case .obj = $0 { return true }; return false }
        let ov = try JobsSummary.makeOverview({ [app] system, user, maxTokens in
            try JobsLLM.chatOnce(app: app, messages: [("system", system), ("user", user)], maxTokens: maxTokens, what: "生成概览", jsonMode: true, timeout: 120, temperature: 0.3, task: .overview).text
        }, .obj([("title", .str(JobsSummary.fmt(old.get("title"))))]), entries, fake: fake())
        guard let ov, ov.truthy else { throw ApiError(502, "概览生成失败，请稍后重试") }
        if let at = pairs.firstIndex(where: { DocsPy.same($0.0, "overview") }) { pairs[at].1 = ov } else { pairs.append(("overview", ov)) }
        try JobsFiles.writeViaTemp(target, temp: d + "/.summary.json.\(ProcessInfo.processInfo.processIdentifier).tmp", JobsPy.dumps(.obj(pairs), ensureASCII: false, indent: 2))
        return ov
    }

    // ---------- asr：语音输入（直接回文字）----------
    func asr(_ wav: Data?) throws -> [String: Any] {
        guard let wav, !wav.isEmpty else { throw ApiError(400, "没有收到录音") }
        if wav.count > Self.asrLimit { throw ApiError(413, "录音太长（超过 8 MB）") }
        guard let key = try JobsLLM.key(app, "语音输入") else { return ["text": "（替身）这是语音输入的假结果", "duration_ms": 0] }
        let obj = try JobsLLM.asr(app: app, key: key, wav: wav)
        guard case .obj = obj else { throw JobsPyError(type: "AttributeError", message: "'\(obj.typeName)' object has no attribute 'get'") }
        let t = obj.get("text"), ms = obj.get("duration_ms")
        return ["text": PLPy.strip(t.truthy ? JobsPy.str(t) : ""), "duration_ms": ms.truthy ? ms.any : 0]
    }
}

// 这一组读写文件的小工具
enum JobsFiles {
    // paperlib._read_json：不存在、读不到、坏掉、在 iCloud 尚未下载都回 nil；只认对象和数组。键的顺序照文件里的
    static func readJSON(_ path: String) -> PJ? {
        guard let st = PLFile.stat(path), st.st_flags & PLFile.dataless == 0, let d = PLFile.bytes(path), let v = PJ.parse(PLPy.universalNewlines(String(decoding: d, as: UTF8.self))) else { return nil }
        switch v { case .obj, .arr: return v; default: return nil }
    }
    static func copy(_ from: String, _ to: String) throws {
        guard let d = PLFile.bytes(from) else { throw JobsPyError(type: "FileNotFoundError", message: "[Errno 2] No such file or directory: \(JobsPy.repr(from))") }
        try d.write(to: URL(fileURLWithPath: to))
    }
    // 先写暂存的文件再改名，别人不会读到写到一半的
    static func writeViaTemp(_ path: String, temp: String, _ text: String) throws {
        do { try Data(text.utf8).write(to: URL(fileURLWithPath: temp), options: .atomic) }
        catch { throw JobsPyError(type: "OSError", message: "写不进 \(temp)：\(error.localizedDescription)") }
        if rename(temp, path) != 0 {
            let e = String(cString: strerror(errno))
            unlink(temp)
            throw JobsPyError(type: "OSError", message: "\(e)：\(path)")
        }
    }
}
