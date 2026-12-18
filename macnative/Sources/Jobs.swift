import SwiftUI
import AppKit
import UniformTypeIdentifiers

// 生成阅读稿与摘要（书库文献的工作）、「加入 PDF」的转换。工作都在服务器做，这里只发起、看进度、取消。
struct BuildJob: Decodable, Identifiable, Hashable {
    let id: String
    let kind: String?
    let paper_id: String?
    let title: String?
    let state: String
    let stage_label: String?
    let pct: Double?
    let error: String?
    let doc_id: String?           // 生成朗读语音（audio）：那份朗读文档
    var active: Bool { ["queued", "running", "cancelling"].contains(state) }
    var kindName: String { ["bilingual": "阅读稿", "summary": "速读稿", "ocr": "识别文字", "extract": "提取文字", "audio": "朗读语音", "overview": "概览"][kind ?? ""] ?? "处理" }
}
struct BuildList: Decodable { let jobs: [BuildJob] }
struct BuildStart: Decodable { let jobs: [BuildJob] }
struct BuildOne: Decodable { let job: BuildJob }

struct ImportJob: Decodable, Identifiable, Hashable {
    let id: String
    let name: String?
    let title: String?
    let state: String
    let pct: Double?
    let doc_id: String?
    let pdf_tilde: String?        // 转换用的那份 PDF（重新转换时再交一次）
    let replacing: Bool?          // 是重新转换（换掉旧稿），不是新加入
    let error: String?
    let checks: [String]?         // 转换报告里「译文里的数字和原文对不上」的那几段
    struct Check: Decodable, Hashable { let line: String; let page: Int?; let lead: String?; let missing: [String]?; let en: String?; let zh: String? }
    let checks_detail: [Check]?   // 同上，带细节：哪几个数字、那一段现在的原文与译文（服务器 D61 起）
    let checks_pending: Bool?    // 轻量列表尚未重新读取稿件核验；不改变任务的完成/失败状态。
    var active: Bool { ["queued", "running", "cancelling"].contains(state) }
}
struct ImportList: Decodable { let jobs: [ImportJob] }
struct ImportUpload: Decodable { struct Dup: Decodable { let existing: ImportJob?; let converting: Bool? }; let job: ImportJob?; let duplicate: Dup? }
struct ImportOne: Decodable { let job: ImportJob }

struct Work: Decodable {
    struct Draft: Decodable { let has: Bool?; let linked: Bool?; let file: String? }
    struct Has: Decodable { let has: Bool? }
    struct Use: Decodable {
        let input: Double?, hit: Double?, out: Double?
        enum CodingKeys: String, CodingKey { case input = "in", hit, out }
    }
    struct Estimate: Decodable { let bilingual: Use?; let summary: Use? }
    let pdf: Bool?
    let draft: Draft?
    let summary: Has?
    let text_from: String?
    let estimate: Estimate?
}
struct PrefsBox: Decodable {
    struct P: Decodable { let price_in: Double?; let price_hit: Double?; let price_out: Double? }
    let prefs: P
}

@MainActor
final class Jobs: ObservableObject {
    @Published var builds: [BuildJob] = []
    @Published var imports: [ImportJob] = []
    @Published var finished = 0                 // 每有一项做完就加一：列表和阅读页据此重读
    var lastKind: String?                       // 刚做完的那一项是哪一种（bilingual／summary／…）
    @Published var lastPaper: String?           // 刚做完的那一项是哪篇文献
    @Published var notice: String? { didSet { noticeIsError = ["失败", "无法", "未能", "没有"].contains { notice?.contains($0) == true } } }   // 做完或失败时的一句话
    @Published var noticeIsError = false        // 失败的不自己消失
    // 批量生成时还没交给服务器的那些。服务器的工作列表只回最新 40 项，一次全交过去，先做完的就看不到、也不会提示；
    // 所以这里留着，服务器上在做的少了再补
    @Published var waiting: [(kind: String, paper: String)] = [] {
        didSet { UserDefaults.standard.set(waiting.map { [$0.kind, $0.paper] }, forKey: "waitingBuilds") }     // 退出后下次接着排
    }
    // 排队那几篇的题名：只用来在左栏的排队列表里逐篇列出；跟着 waiting 一起存，退出后再开也看得到
    @Published var waitingTitles: [String: String] = [:] {
        didSet { UserDefaults.standard.set(waitingTitles, forKey: "waitingTitles") }
    }
    private var feeding = false
    static let batchRoom = 30
    static var shared: Jobs?
    init() {
        Self.shared = self
        waiting = ((UserDefaults.standard.array(forKey: "waitingBuilds") as? [[String]]) ?? []).filter { $0.count == 2 }.map { ($0[0], $0[1]) }
        waitingTitles = (UserDefaults.standard.dictionary(forKey: "waitingTitles") as? [String: String]) ?? [:]
    }
    private var loop: Task<Void, Never>?

    var activeBuilds: [BuildJob] { builds.filter { $0.active } }
    var activeImports: [ImportJob] { imports.filter { $0.active } }
    var activeCount: Int { activeBuilds.count + activeImports.count }
    func active(paper: String?, kind: String) -> BuildJob? { activeBuilds.first { $0.paper_id == paper && $0.kind == kind } }

    func refresh() async {
        let oldB = Set(activeBuilds.map { $0.id }), oldI = Set(activeImports.map { $0.id })
        // 没变就不动：有任务时每两秒来一次，一动整个窗口都要重画
        if let b = try? await API.get(BuildList.self, "paperlib/builds"), b.jobs != builds { builds = b.jobs }
        if let i = try? await API.get(ImportList.self, "imports"), i.jobs != imports { imports = i.jobs }
        for j in builds where oldB.contains(j.id) && !j.active {
            lastPaper = j.paper_id; lastKind = j.kind; finished += 1
            // 阅读稿、速读稿是「生成」；识别文字、提取文字是动宾，另写
            let text = j.kind == "ocr" || j.kind == "extract"
            let verb = j.kind == "ocr" ? "识别" : "提取"
            // 取消的不出提示，也不抹掉同一轮里别的提示（切换语音服务商时，中止的那一项与被取消的排队项常在同一轮结束）
            let said = j.state == "done" ? (text ? "文字已\(verb)：\(j.title ?? "")" : "\(j.kindName)已生成：\(j.title ?? "")")
                : j.state == "error" && Self.stopped(j) ? "朗读语音服务已更换，语音生成已中止：\(j.title ?? "")"
                : j.state == "error" ? (text ? "文字\(verb)失败：\(j.error ?? "")" : "\(j.kindName)生成失败：\(j.error ?? "")") : nil
            if let said { notice = said }
        }
        for j in imports where oldI.contains(j.id) && !j.active {
            lastPaper = nil; finished += 1
            notice = j.state == "done" ? (j.replacing == true ? "阅读稿已重新生成：" : "已导入：") + (j.title ?? j.name ?? "") : j.state == "error" ? "「\(j.name ?? "PDF")」导入失败：\(j.error ?? "")" : nil
        }
        await feed()
    }

    // 服务器上在做的不到 30 项时，从等着的里面补上一批（同一种的排在一起交）
    private func feed() async {
        guard !feeding, let kind = waiting.first?.kind else { return }
        let room = Self.batchRoom - activeBuilds.count
        guard room > 0 else { return }
        feeding = true; defer { feeding = false }
        let take = Array(waiting.prefix { $0.kind == kind }.prefix(room).map { $0.paper })
        do {
            // 批量只给还没有稿的做：排队期间别处已经做好的不再做一遍。朗读语音排的是朗读文档（paper 那一格放的是文档 id）
            let out = try await API.post(Batch.self, "paperlib/builds", body: ["kind": kind, kind == "audio" ? "doc_ids" : "paper_ids": take, "only_missing": true])
            // 交上去了才从等着的里面拿掉：没交成（或这时候退出）的下次接着排
            let sent = Set(take)
            waiting.removeAll { $0.kind == kind && sent.contains($0.paper) }
            if let b = try? await API.get(BuildList.self, "paperlib/builds") { builds = b.jobs }
            if let t = await Self.skipText(out) { notice = t }
        } catch { notice = "\(take.count) 篇排队失败：\(error.localizedDescription)" }
    }
    // 有几篇没排上、为什么。朗读声音对不上的单独说清楚（内核给的原因与实际不符）
    private static func skipText(_ out: Batch) async -> String? {
        let all = out.skipped ?? []
        guard !all.isEmpty else { return nil }
        let foreign = all.filter { SpeechCatalog.isForeignVoice($0.reason ?? "") }
        if let f = foreign.first, let t = await SpeechCatalog.shared.foreignText(f.reason ?? "", count: foreign.count) {
            let rest = all.filter { !SpeechCatalog.isForeignVoice($0.reason ?? "") }
            return t + (rest.isEmpty ? "" : "；另跳过 \(rest.count) 篇：\(rest[0].reason ?? "")")
        }
        return "跳过 \(all.count) 篇：\(all[0].reason ?? "")"
    }
    // 整篇生成因为换了语音服务商而停下：内核记成出错、没有单独的标记，只能认这两句。不算失败
    private static func stopped(_ j: BuildJob) -> Bool {
        guard j.kind == "audio", let e = j.error else { return false }
        return e == "朗读语音服务已更换" || e.hasPrefix("语音服务「") && e.hasSuffix("没有这个声音")
    }
    var runningAudio: [BuildJob] { activeBuilds.filter { $0.kind == "audio" && $0.state == "running" } }
    var queuedAudioCount: Int { activeBuilds.filter { $0.kind == "audio" && $0.state == "queued" }.count + waiting.filter { $0.kind == "audio" }.count }
    // 换了语音服务商：排着的朗读语音一并取消（确认时看到的估价是原来一家的）。内核一中止正在做的就会开始下一项，
    // 所以不看此刻的状态，除了切换前就在做的（running，由内核中止），其余的都取消
    func cancelQueuedAudio(except running: [String]) async {
        let gone = Set(waiting.filter { $0.kind == "audio" }.map { $0.paper })
        waiting.removeAll { $0.kind == "audio" }
        for p in gone where !waiting.contains(where: { $0.paper == p }) { waitingTitles[p] = nil }
        let list = (try? await API.get(BuildList.self, "paperlib/builds"))?.jobs ?? builds
        for j in list where j.kind == "audio" && j.active && !running.contains(j.id) { _ = try? await API.post(BuildOne.self, "paperlib/builds/\(j.id)/cancel") }
        await refresh()
    }
    func cancelWaiting() { waiting = []; waitingTitles = [:] }
    // 从排队里拿掉一篇（还没交给服务器的才拿得掉）
    func cancelWaiting(kind: String, paper: String) {
        waiting.removeAll { $0.kind == kind && $0.paper == paper }
        if !waiting.contains(where: { $0.paper == paper }) { waitingTitles[paper] = nil }
    }

    // 有工作在做时每 2 秒看一次，做完就停
    func watch() {
        guard loop == nil else { return }
        loop = Task {
            repeat {
                await refresh()
                try? await Task.sleep(for: .seconds(2))
            } while !Task.isCancelled && (activeCount > 0 || !waiting.isEmpty)
            loop = nil
        }
    }

    func start(_ kind: String, paper: String) async -> String? {
        do {
            _ = try await API.post(BuildStart.self, "paperlib/builds", body: ["kind": kind, "paper_id": paper])
            await refresh(); watch()
            return nil
        } catch { return error.localizedDescription }
    }
    // 批量：能排的都排上，排不了的（没有 PDF 等）服务器会跳过
    struct Batch: Decodable { struct Skip: Decodable { let paper_id: String?; let reason: String? }; let jobs: [BuildJob]; let skipped: [Skip]? }
    func startBatch(_ kind: String, papers: [String], titles: [String: String] = [:]) async {
        guard !papers.isEmpty else { return }
        for (id, t) in titles where !t.isEmpty { waitingTitles[id] = t }
        // 同一篇不排第二次：还在等着交的、服务器上已经在排或在做的，都算已经排了
        var have = Set(waiting.filter { $0.kind == kind }.map { $0.paper })
        have.formUnion(activeBuilds.filter { $0.kind == kind }.compactMap { kind == "audio" ? $0.doc_id : $0.paper_id })
        var seen = Set<String>()
        let new = papers.filter { !have.contains($0) && seen.insert($0).inserted }
        waiting += new.map { (kind, $0) }
        notice = new.count == papers.count ? "已排队 \(new.count) 篇" : new.isEmpty ? "所选 \(papers.count) 篇已在排队或处理中" : "已排队 \(new.count) 篇，另有 \(papers.count - new.count) 篇已在排队或处理中"
        await refresh(); watch()
    }

    // 重新生成朗读语音：直接交给内核（不走本地排队），内核先封存这篇已有的语音再整篇重做
    func regenerateAudio(_ docs: [String]) async {
        guard !docs.isEmpty else { return }
        do {
            let out = try await API.post(Batch.self, "paperlib/builds", body: ["kind": "audio", "doc_ids": docs, "regenerate": true])
            let skip = await Self.skipText(out)
            notice = skip ?? "已排队重新生成 \(out.jobs.count) 篇的朗读语音"
        } catch { notice = "重新生成排队失败：\(error.localizedDescription)" }
        await refresh(); watch()
    }
    func cancel(_ j: BuildJob) async { _ = try? await API.post(BuildOne.self, "paperlib/builds/\(j.id)/cancel"); await refresh() }
    func cancel(_ j: ImportJob) async { _ = try? await API.post(ImportOne.self, "imports/\(j.id)/cancel"); await refresh() }
    // 全部取消排队（同手机端「取消排队」）：本地还没交出的、内核里排着没开始的都拿掉；正在做的不动，各自有「取消」
    func cancelAllQueued() async {
        cancelWaiting()
        for j in activeBuilds where j.state == "queued" { _ = try? await API.post(BuildOne.self, "paperlib/builds/\(j.id)/cancel") }
        for j in activeImports where j.state == "queued" { _ = try? await API.post(ImportOne.self, "imports/\(j.id)/cancel") }
        await refresh()
    }

    private struct LocalPDF: Decodable { let doc_id: String }
    // 操作从菜单或拖放进入，始终先说明是否需要将内容交给服务商。
    func addPDFs(_ urls: [URL], playlist: String?) async {
        let files = urls.filter { $0.pathExtension.lowercased() == "pdf" }
        guard !files.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = "导入 \(files.count) 份 PDF"
        let canSend = !Core.candidate || Core.paid
        alert.informativeText = "只导入原件会在本机保存副本，可立即阅读和批注。" + (canSend
            ? "\n生成阅读稿会把文字和需要识别的页面发送至所选服务商，按用量计费。"
            : "\n本次运行的付费服务已关闭。需要生成阅读稿时，可在「设置 › 通用」开启。")
        alert.addButton(withTitle:"只导入原件")
        if canSend { alert.addButton(withTitle:"导入并生成阅读稿") }
        alert.addButton(withTitle:"取消")
        let choice = alert.runModal()
        let local = choice == .alertFirstButtonReturn
        guard local || (canSend && choice == .alertSecondButtonReturn) else { return }
        var query = playlist.map { ["playlist_id": $0] } ?? [:]
        if local { query["local"] = "1" }
        var ids = [String](), failures = [String]()
        for u in files {
            if let size = try? u.resourceValues(forKeys:[.fileSizeKey]).fileSize, size > 128 * 1024 * 1024 {
                failures.append("「\(u.lastPathComponent)」超过 128 MB，请用普通文件夹书库打开。")
                continue
            }
            // 文件大、或在 iCloud 里还没下载完时读得慢：不在主线程读
            guard let data = try? await Task.detached(operation: { try Data(contentsOf: u) }).value else { failures.append("无法读取「\(u.lastPathComponent)」"); continue }
            var req = URLRequest(url: API.url("imports/pdf/upload", query))
            req.httpMethod = "POST"
            req.setValue("1", forHTTPHeaderField: "X-Reader")
            req.setValue("application/pdf", forHTTPHeaderField: "Content-Type")
            req.setValue(u.lastPathComponent.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "document.pdf", forHTTPHeaderField: "X-Filename")
            do {
                let (d, r) = try await API.upload(req, data)
                let code = (r as? HTTPURLResponse)?.statusCode ?? 0
                if local, (200..<300).contains(code) {
                    ids.append(try JSONDecoder().decode(LocalPDF.self, from:d).doc_id)
                } else if let out = try? JSONDecoder().decode(ImportUpload.self, from: d), (200..<300).contains(code) {
                    if let job = out.job, job.active && !imports.contains(where: { $0.id == job.id }) { imports.insert(job, at:0) }
                    if out.job == nil {
                        let name = out.duplicate?.existing?.title ?? u.lastPathComponent
                        if out.duplicate?.converting == true { notice = "正在生成阅读稿：\(name)" }
                        else {
                            notice = "此前已导入：\(name)"
                            // 以前转过的那一篇也放进这次要放的清单
                            if let doc = out.duplicate?.existing?.doc_id, let pl = playlist { _ = try? await API.post(PlaylistsPayload.self, "playlists/\(pl)/items", body: ["doc_ids": [doc]]) }
                        }
                    }
                } else { throw APIError.http(code, String(data: d, encoding: .utf8) ?? "") }
            } catch { failures.append("「\(u.lastPathComponent)」\(error.localizedDescription)") }
        }
        if local, let first = ids.first, let store = Store.shared {
            await store.loadSidebar()
            let target = playlist.map { Source.playlist($0) } ?? .temp
            store.query = ""
            store.clearAllFilters()
            store.source = target
            await store.load(target)
            if let d = store.docs[first] { store.selection = Store.row(d) }
            notice = "已在本机打开 \(Set(ids).count) 份 PDF 原件。"
        }
        if !local { await refresh(); watch() }
        if let error = failures.first { notice = "\(failures.count) 份导入失败。\(error)" }
    }

    func pickPDFs(playlist: String?) {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.pdf]; p.allowsMultipleSelection = true; p.canChooseDirectories = false
        p.prompt = "继续"; p.message = "选择 PDF，下一步可只导入原件或生成阅读稿。"
        if p.runModal() == .OK { let urls = p.urls; Task { await addPDFs(urls, playlist: playlist) } }
    }
}

// 生成朗读语音：照每篇现在的朗读设置（朗读语言、音色、跳过的部分）把整篇的语音先合成好，放进语音缓存，之后播放直接用。
// 确认之前先替每一篇登记好朗读稿（没打开过的文献先开出朗读文档），再问内核还缺多少字，按现用语音服务商的单价估算金额
struct AudioAsk {
    let docs: [String]                 // 要生成的朗读文档
    let titles: [String: String]       // 文档 id → 题名（左栏排队列表用）
    let chars: Int, segments: Int      // 还没有语音的字数、段数
    let skipped: [String]              // 不能生成的那几篇的原因
    var foreign = 0                    // 声音不在现用一家声音表里的篇数（内核不替它们估算，也不合成）
    let price: Double?                 // 现用语音服务商的单价，元／万字；没填是 nil
    let provider: String?              // 现用语音服务商的名称；声音目录还没读到是 nil
    let single: String?                // 只有一篇时的题名
    var regenerate = false             // 重新生成：已有的语音先封存，整篇重做
}
@MainActor enum AudioPrebuild {
    private struct Preview: Decodable {
        struct Acc: Decodable { let segments: Int?; let chars: Int? }
        struct Redo: Decodable { let full: Acc?; let all: Acc? }
        struct Item: Decodable { let doc_id: String; let title: String?; let channel: String?; let registered: Bool?; let redo: Redo? }
        let items: [Item]
    }
    private struct Brief: Decodable { struct Item: Decodable { let doc_id: String?; let ready_pct: Double? }; let items: [Item] }

    // 各篇语音备好的百分比（文档 id → ready_pct）：清单「更多操作」只数还不完整的
    static func ready(_ docIds: [String]) async -> [String: Double] {
        var out: [String: Double] = [:]
        var i = 0
        while i < docIds.count {
            let chunk = Array(docIds[i..<min(i + 200, docIds.count)]); i += 200
            guard let b = try? await API.get(Brief.self, "coverage", ["docs": chunk.joined(separator: ",")]) else { continue }
            for it in b.items { if let d = it.doc_id, let p = it.ready_pct { out[d] = p } }
        }
        return out
    }

    static func ask(_ rows: [Row], regenerate: Bool = false) async -> AudioAsk? {
        if rows.count > 1 { Toast.show("正在整理 \(rows.count) 篇的朗读稿…") }
        var docs: [String] = [], titles: [String: String] = [:], skipped: [String] = []
        for r in rows {
            do {
                var d = r.docId
                if d == nil, let pid = r.paperId { d = try await API.openPaper(OpenResult.self, paperID: pid).doc.id }
                guard let d else { continue }
                try await Scripter.register(d)
                if !docs.contains(d) { docs.append(d); titles[d] = r.title }
            } catch { skipped.append("「\(r.title)」\(error.localizedDescription)") }
        }
        var keep: [String] = [], chars = 0, segments = 0, foreign = 0
        func take(_ p: Preview) {
            for it in p.items {
                let name = titles[it.doc_id] ?? it.title ?? ""
                if it.channel != "cloud" { skipped.append("「\(name)」未使用云端声音"); continue }
                if it.registered != true { skipped.append("「\(name)」的朗读稿尚未就绪"); continue }
                let acc = regenerate ? it.redo?.all : it.redo?.full     // 重新生成算整篇；否则只算还没有语音的
                let s = acc?.segments ?? 0
                if s == 0 { continue }                       // 已经全部生成（重新生成时：朗读稿是空的）
                keep.append(it.doc_id); segments += s; chars += acc?.chars ?? 0
            }
        }
        var i = 0
        while i < docs.count {
            let chunk = Array(docs[i..<min(i + 500, docs.count)]); i += 500
            do { take(try await API.post(Preview.self, "coverage/preview", body: ["items": chunk.map { ["doc_id": $0] }])) }
            catch where SpeechCatalog.isForeignVoice(error.localizedDescription) {
                // 只要有一篇的声音不在现用一家的声音表里，内核就整批回绝：逐篇再问，分出是哪几篇，其余照常估算
                for d in chunk {
                    do { take(try await API.post(Preview.self, "coverage/preview", body: ["items": [["doc_id": d]]])) }
                    catch where SpeechCatalog.isForeignVoice(error.localizedDescription) { foreign += 1 }
                    catch { skipped.append("「\(titles[d] ?? "")」\(error.localizedDescription)") }
                }
            }
            catch { skipped.append("\(chunk.count) 篇估算失败：\(error.localizedDescription)") }
        }
        await SpeechCatalog.shared.reload()
        let speech = SpeechCatalog.shared.current
        if rows.count > 1 { Jobs.shared?.notice = nil }
        return AudioAsk(docs: keep, titles: titles.filter { keep.contains($0.key) }, chars: chars, segments: segments, skipped: skipped, foreign: foreign, price: speech?.price, provider: speech?.name,
                        single: rows.count == 1 ? rows[0].title : nil, regenerate: regenerate)
    }

    static func title(_ a: AudioAsk) -> String {
        let verb = a.regenerate ? "重新生成" : "生成"
        return a.single.map { "\(verb)「\($0)」的朗读语音" } ?? "为 \(a.docs.count) 篇文献\(verb)朗读语音"
    }
    static func message(_ a: AudioAsk) -> String {
        var parts: [String] = []
        let name = a.provider.map { "「\($0)」" } ?? "当前语音服务商"
        // 声音对不上的单独成句：说清是哪种情形、去哪里改，不混在「无法生成」的原因里
        let foreign = a.foreign == 0 ? nil : a.single != nil ? "这篇文献的声音不在\(name)的声音表内，请在「设置 › 朗读」中改用默认声音。"
            : "\(a.docs.isEmpty ? "" : "另有 ")\(a.foreign) 篇文献的声音不在\(name)的声音表内，请在「设置 › 朗读」中改用默认声音。"
        if a.docs.isEmpty, foreign != nil, a.skipped.isEmpty { return foreign! }
        if a.docs.isEmpty { parts.append(a.skipped.isEmpty && !a.regenerate ? "语音均已生成，无需再合成。" : a.regenerate ? "没有可重新生成的文献。" : "没有可生成的文献。") }
        else {
            let size = a.chars < 10000 ? "\(a.chars) 字" : String(format: "%.1f 万字", Double(a.chars) / 1e4)
            let billing = (a.provider.map { "「\($0)」" } ?? "") + "语音按字数计费"
            var cost = billing + "。"
            if let p = a.price {
                let n = Double(a.chars) / 1e4 * p
                cost = (n < 0.005 ? "不到 0.01 元" : n >= 0.095 ? String(format: "约 %.1f 元", n) : String(format: "约 %.2f 元", n)) + "（\(billing)）。"
            }
            if a.regenerate { parts.append("整篇重新合成 \(size)（\(a.segments) 段），\(cost)按当前朗读设置生成。已有语音将先移入「下载」中的封存音频文件夹，不会删除。") }
            else { parts.append("尚需合成 \(size)（\(a.segments) 段），\(cost)按每篇当前的朗读设置生成，已生成的部分不会重做。") }
        }
        if let foreign { parts.append(foreign) }
        if !a.skipped.isEmpty { parts.append("另有 \(a.skipped.count) 篇无法生成：" + a.skipped.prefix(3).joined(separator: "；") + (a.skipped.count > 3 ? "……" : "")) }
        return parts.joined(separator: "\n")
    }
}

// 模型调用的金额：单价是用户在「设置 › 密钥与用量」里自己填的；没填就只说按用量计费
enum Cost {
    static func text(_ u: Work.Use?, _ p: PrefsBox.P?) -> String {
        guard let u, let p, let pi = p.price_in, let ph = p.price_hit, let po = p.price_out else { return "DeepSeek 按用量计费。" }
        let n = (u.input ?? 0) / 1e6 * pi + (u.hit ?? 0) / 1e6 * ph + (u.out ?? 0) / 1e6 * po
        let t = n < 0.005 ? "不到 0.01 元" : n >= 0.095 ? String(format: "约 %.1f 元", n) : String(format: "约 %.2f 元", n)
        return "\(t)（DeepSeek）。"
    }
}

// 左栏底部：有工作在做时出现一行，点开看进度、取消
struct JobsRow: View {
    @EnvironmentObject var jobs: Jobs
    @State private var open = false
    @State private var contentHeight: CGFloat = 0     // 弹窗内容的实际高度：不超过上限就照内容高，超过就固定高度、里面滚动
    var body: some View {
        if jobs.activeCount > 0 || !jobs.waiting.isEmpty {
            Button { open.toggle() } label: {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    // 「处理中」只数真的在做的；内核里还排着的（例：朗读语音一次只做一篇）和本地还没送出的，都算排队
                    Text(rowLabel).font(.system(size: 12))
                    Spacer()
                }
                .padding(.horizontal, 14).padding(.vertical, 9).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .popover(isPresented: $open, arrowEdge: .trailing) {
              // 整个弹窗放在一个滚动区里：工作多时（处理中好几篇、再加排队）弹窗不会超出屏幕，也能上下滚动
              ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(running) { j in
                        item(title: j.title ?? "", sub: "\(j.kindName) · \(j.stage_label ?? "排队中")", pct: j.pct) { Task { await jobs.cancel(j) } }
                    }
                    ForEach(jobs.activeImports) { j in
                        item(title: j.title ?? j.name ?? "PDF", sub: "加入 PDF · \(j.state == "queued" ? "排队中" : "生成中")", pct: j.pct) { Task { await jobs.cancel(j) } }
                    }
                    if queuedCount > 0 {
                        if !running.isEmpty || !jobs.activeImports.isEmpty { Divider() }
                        HStack {
                            Text("排队 \(queuedCount) 篇").font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
                            Button("全部取消排队") { Task { await jobs.cancelAllQueued() } }.controlSize(.small)
                        }
                        // 逐篇列出：做到哪一篇、还排着哪些，一眼看得到
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(queuedBuilds) { j in
                                    queuedRow(title: j.title ?? "", kind: j.kindName) { Task { await jobs.cancel(j) } }
                                }
                                ForEach(Array(jobs.waiting.enumerated()), id: \.offset) { _, w in
                                    queuedRow(title: jobs.waitingTitles[w.paper] ?? w.paper, kind: Self.kindName(w.kind)) { jobs.cancelWaiting(kind: w.kind, paper: w.paper) }
                                }
                            }
                    }
                }
                .padding(16).frame(width: 340, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
              }
              .frame(width: 340, height: min(max(contentHeight, 44), Self.maxPopoverHeight))
            }
        }
    }
    static let maxPopoverHeight: CGFloat = 520
    private var running: [BuildJob] { jobs.activeBuilds.filter { $0.state != "queued" } }
    private var queuedBuilds: [BuildJob] { jobs.activeBuilds.filter { $0.state == "queued" } }
    private var queuedCount: Int { queuedBuilds.count + jobs.waiting.count }
    private var rowLabel: String {
        let busy = running.count + jobs.activeImports.count
        let parts = (busy > 0 ? ["处理中 \(busy) 篇"] : []) + (queuedCount > 0 ? ["排队 \(queuedCount) 篇"] : [])
        return parts.joined(separator: " · ")
    }
    func queuedRow(title: String, kind: String, cancel: @escaping () -> Void) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(Typo.mix(title, size: 12, weight: .regular)).font(.reading(12)).lineLimit(2)
                Text(kind + " · 排队中").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button("取消", action: cancel).controlSize(.small)
        }
    }
    static func kindName(_ kind: String) -> String {
        ["bilingual": "阅读稿", "summary": "速读稿", "overview": "概览", "ocr": "识别文字", "extract": "提取文字", "audio": "朗读语音"][kind] ?? kind
    }
    func item(title: String, sub: String, pct: Double?, cancel: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(Typo.mix(title, size: 12.5, weight: .medium)).font(.reading(12.5)).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                ProgressView(value: (pct ?? 0) / 100)
                Text("\(Int(pct ?? 0))%").font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary).frame(width: 34, alignment: .trailing)
                Button("取消", action: cancel).controlSize(.small)
            }
            Text(sub).font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }
}

// 通知条：浮在内容区顶上的一条。成功但结果看不见的（已复制、已导出、做好了）五秒后收起；没做成的留着，点叉才走。
// 放在内容区而不是左栏：专心读时左栏收起，提示也要看得见
struct NoticeBar: View {
    @EnvironmentObject var jobs: Jobs
    var body: some View {
        if let n = jobs.notice {
            HStack(spacing: 8) {
                if jobs.noticeIsError { Image(systemName: "exclamationmark.triangle").font(.system(size: 11)).foregroundStyle(.orange) }
                Text(n).font(.system(size: 12)).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                Button { jobs.notice = nil } label: { Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)) }.buttonStyle(.plain).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14).padding(.vertical, 7)
            .frame(maxWidth: 520)
            .glassEffect(.regular, in: Capsule())
            .padding(.bottom, 72)        // 放在窗口下方、播放条之上：顶上有查找栏和右栏页签，压在那里会挡住它们
            .transition(.move(edge: .bottom).combined(with: .opacity))
            // 普通提示 5 秒收起；警示留 15 秒，够读完，也不会一直挂着
            .task(id: n) { try? await Task.sleep(for: .seconds(jobs.noticeIsError ? 15 : 5)); if jobs.notice == n { withAnimation { jobs.notice = nil } } }
        }
    }
}
