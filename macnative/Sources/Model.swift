import SwiftUI

// 左栏选中的东西
enum Source: Hashable {
    case library
    case temp                  // 临时清单：还没归进长期清单的文章
    case playlist(String)      // 清单的 id
    case archived              // 已归档的文章
    case recent                // 最近阅读：自动的集合，按上次阅读的时间新到旧
    case inbox                 // 收件箱：订阅的来源抓回来的新文献（中栏和右边换成收件箱自己的页面）
}

// 列表里的一行：书库的文献或清单里的文档
struct Row: Identifiable, Hashable, Codable {
    // 题录有时混入期刊的行内排版。只处理已知成对标签，保留数学式、
    // 非标签内容和原始书目，避免将书目交给浏览器或加载外部资源。
    static func displayTitle(_ title: String) -> String {
        guard title.contains("</") else { return title }
        var value = title
        for tag in ["p", "b", "i", "em", "strong"] {
            let open = "<\(tag)>", close = "</\(tag)>"
            guard value.range(of: open, options: .caseInsensitive) != nil,
                  value.range(of: close, options: .caseInsensitive) != nil else { continue }
            value = value.replacingOccurrences(of: open, with: "", options: .caseInsensitive)
                         .replacingOccurrences(of: close, with: tag == "p" ? " " : "", options: .caseInsensitive)
        }
        let result = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? title : result
    }
    let id: String
    let title: String
    let titleZh: String?
    let byline: String
    let journal: String?
    let hasPDF: Bool
    let hasDraft: Bool
    let hasSummary: Bool
    let state: String?
    var progress: Int
    let paperId: String?
    let docId: String?
    var tags: [String] = []
    var projects: [String] = []
    var chapters = 0             // 书：库里有几章
    var chaptersDone = 0         // 书：读完了几章
    // 同一篇就算同一行（进度变了，列表里的选中不能跟着丢）
    static func == (a: Row, b: Row) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }
}

// 阅读稿的一块
struct Block: Identifiable, Hashable {
    enum Kind: Hashable { case heading(Int), para, pair, image, table, footnote }
    let id: Int
    let kind: Kind
    let text: String          // 标题：主要语言；段落：原文；图片：说明；表格：Markdown 原文；脚注：内容
    let other: String?        // 标题的另一种语言；成对段落的译文；图片：文件位置；脚注：编号
    let page: Int?            // 这一块开头所在的 PDF 页（只在换页的第一块上）
    // 这一块含的标准序号（条文 3.4：笔记的锚点、朗读位置、上次读到的地方都用它）。界面的一块是阅读稿里两个空行之间的一段，
    // 一个列表、一段引用、连写的几条脚注在标准切段里是几块，所以是一段序号；只有分隔线之类切不出标准块的，是空的
    let span: Range<Int>
    var enSpan: Range<Int>? = nil        // 成对段落：英文那一块的标准序号（span 是中文那一块）。朗读稿按语言分段，英文片段挂在这里
    /// 代表这一块的标准序号：高亮、笔记按它归到块上，上报读到哪里也用它
    var b: Int { span.lowerBound }
    var firstB: Int { enSpan?.lowerBound ?? b }
    func within(_ r: Range<Int>) -> Bool { r.overlaps(span) || (enSpan.map { r.overlaps($0) } ?? false) }
    func isAt(_ n: Int?) -> Bool { n.map { span.contains($0) || (enSpan?.contains($0) ?? false) } ?? false }
    func has(_ n: Set<Int>) -> Bool { span.contains(where: n.contains) || (enSpan?.contains(where: n.contains) ?? false) }

    // 给人看的这一块的文字：成对段落用译文，标题和单独的段落用本身
    var shown: String { if case .pair = kind { return other ?? text }; return text }
    // 标题在阅读稿里的原样（「English｜中文」）：服务器的章节标注用它
    var rawHeading: String { other.map { "\($0)｜\(text)" } ?? text }
    var isHeading: Bool { if case .heading = kind { return true }; return false }
}

@MainActor
final class Store: ObservableObject {
    static let tempName = "临时清单"

    @Published var playlists: [Playlist] = []      // 服务器上全部清单（含名叫「临时清单」的那一份）
    @Published var docs: [String: DocInfo] = [:]
    @Published var unlisted: [String] = []         // 不在任何清单里的文档
    @Published var libraryTotal = 0
    @Published var archived: [String] = []         // 已归档的文档
    // 侧栏有独立的加载状态：右侧书库成功，不能抹掉清单加载失败及其重试入口。
    @Published var sidebarLoading = false
    @Published var sidebarError: String?
    private var sidebarLoadSeq = 0
    // 文献库的排序与筛选
    @Published var libSort = ""                    // ""＝新到旧、year_asc＝旧到新、title＝题名
    @Published var libRead = ""                    // ""｜unread｜reading｜done
    @Published var libTypes: [String] = []         // 类型、年份可以各选几个，中任一个就算（A3）
    @Published var libYears: [String] = []
    @Published var libAll: [String] = []           // 标签、研究方法、所属项目里，哪几组要「全部都中」（tags｜methods｜projects）；不在里面的中任一个就算
    @Published var libAny = false
    var facetGroupCount: Int {
        [libTypes, libYears, libTags, libMethods, libRole.isEmpty ? libProjects : [], libHas].filter { !$0.isEmpty }.count
    }
    var selectedFilterCount: Int {
        libTypes.count + libYears.count + libTags.count + libMethods.count + libProjects.count + libHas.count
        + [!libRead.isEmpty, !libRole.isEmpty, !libBook.isEmpty, !flagFilter.isEmpty, rateFilter > 0].filter { $0 }.count
    }
    func matchAll(_ group: String, _ required: Bool) {
        guard libAll.contains(group) != required else { return }
        if required { libAll.append(group) } else { libAll.removeAll { $0 == group } }
    }
    @Published var libMatched = 0                  // 符合现在的搜索与筛选的一共几篇
    @Published var types: [Facets.Item] = []
    @Published var years: [Facets.Item] = []
    // 类型和年份组内取任一，已有内容要同时满足。标签、方法和项目的组内逻辑可分别调整。
    @Published var libTags: [String] = []
    @Published var libMethods: [String] = []
    @Published var libProjects: [String] = []
    @Published var libHas: [String] = []
    // 按研究项目的角色、按书浏览（A5、A6）。libRole 只在恰好选了一个项目时起作用；libBook＝只看这本书和它的各章
    @Published var libRole = ""
    @Published var libBook = ""
    @Published var libBookTitle = ""
    @Published var projectTree: [ProjectTree.Group] = []
    @Published var books: [BookIndex.Book] = []
    func loadBrowse() async {
        if let t = try? await API.get(ProjectTree.self, "paperlib/projects") { projectTree = t.groups }
        if let b = try? await API.get(BookIndex.self, "paperlib/books") { books = b.items }
    }
    // 从左栏点进来：先摆好条件再换到文献库。原来不在文献库时，换来源那一下本来会把筛选清掉，这一次留着
    @Published var keepFiltersOnce = false
    private func enterLibrary(_ set: () -> Void) {
        keepFiltersOnce = (source ?? .library) != .library
        clearLibFilters(); query = ""; set()
        source = .library
    }
    func browse(project: String, role: String = "") { enterLibrary { libProjects = [project]; libRole = role } }
    func browse(book: BookIndex.Book) { enterLibrary { libBook = book.id; libBookTitle = book.title } }

    // ---------- 集合：主题与项目（L1、L2、L3、U2） ----------
    @Published var collections: [CollectionInfo] = []
    @Published private(set) var collectionRevision = 0
    private var collectionRequest = 0
    @Published var libCollection = ""                       // 文献库现在只看这个集合
    @Published var collectionNote = ""                      // 它的说明页（进集合时读一次）
    @Published var collectionDetail: CollectionInfo?        // 它的详情：说明里的链接、相关集合、链入的集合（L9）
    @Published var showOverview = false                     // 主题总览
    @Published var showProjects = false                     // 项目总览
    @Published var review: ReviewInfo?                      // 它的综述（L4）
    @Published var reviewJob: WorkInfo?                     // 正在生成或刚结束的那一次
    @Published var askReview = false                        // 生成或更新综述的窗口
    @Published var shownSource: ReviewInfo.Src?             // 点了正文里的出处编号
    private var reviewPoll: Task<Void, Never>?
    private var reviewRevision = 0
    @Published private(set) var reviewProgressFailed = false
    func loadReview(_ only: String? = nil) async {
        let id = only ?? libCollection
        guard !id.isEmpty, libCollection == id else { return }
        // A running job owns its status. A background page refresh must not
        // unlock the editor before the new document has been fetched.
        if reviewFor == id, reviewJob?.running == true { return }
        let revision = reviewRevision
        guard let o = try? await API.get(ReviewOut.self, "collections/\(id)/review"),
              !Task.isCancelled, libCollection == id, revision == reviewRevision else { return }
        review = o.review; reviewJob = o.job; reviewFor = id
        if o.job?.running == true { pollReview(id) }
    }
    // 主题页、项目页（右栏）：综述读到了没有（读到的是「没有综述」也算）、这次进来有没有读成、离开时卷到哪里
    @Published var reviewFor = ""
    @Published var collectionLoadFailed = false
    var pageMemo: (id: String, y: CGFloat, sourcesOpen: Bool)?      // 不发通知：滚动时不能让整个窗口重排
    // 说明的草稿（页面里正编着、还没保存的）：退出应用前要存；离开页面时没存成的留着，下次进这一页放回编辑框
    static weak var shared: Store?
    var liveDraft: (id: String, key: String, text: String)?
    var lostDraft: (id: String, key: String, text: String)?
    var deletedCollections = Set<String>()                          // 刚确认删除的：页面消失时不再替它存草稿
    private var pageSeq = 0
    func loadCollectionPage() async {
        let id = libCollection
        guard !id.isEmpty else { return }
        pageSeq += 1
        let seq = pageSeq
        collectionLoadFailed = false
        // 只读自己这一个：中途换了主题，这一次就作废，不去读别的，也不替别的判成失败
        await reloadCollectionDetail(id); await loadReview(id)
        guard seq == pageSeq, libCollection == id else { return }
        if collectionDetail?.id != id || (collection(id)?.kind == "topic" && reviewFor != id) { collectionLoadFailed = true }
    }
    func startReview(_ id: String, length: String, focus: String) async {
        guard libCollection == id, reviewJob?.running != true else { return }
        reviewPoll?.cancel()
        reviewRevision += 1
        let revision = reviewRevision
        reviewProgressFailed = false
        reviewJob = WorkInfo(kind: "review", stage: "正在提交…", running: true, error: nil)
        do {
            let result = try await API.post(ReviewOut.self, "collections/\(id)/review", body: ["length": length, "focus": focus])
            guard revision == reviewRevision, libCollection == id else { return }
            if result.job?.running == true {
                reviewJob = result.job
                pollReview(id)
            } else {
                await finishReview(result, id: id, revision: revision)
            }
        } catch {
            guard revision == reviewRevision, libCollection == id else { return }
            Toast.show("综述请求未能确认。" + error.localizedDescription, error: true)
            pollReview(id, immediate: true, recovering: true)
        }
    }

    func retryReviewProgress(_ id: String) {
        guard id == libCollection, reviewProgressFailed else { return }
        pollReview(id, immediate: true)
    }

    // A retry only reads the existing job. Moving between collections invalidates
    // even a response that was already on its way back from the local backend.
    private func pollReview(_ id: String, immediate: Bool = false, recovering: Bool = false) {
        guard libCollection == id else { return }
        reviewPoll?.cancel()
        reviewRevision += 1
        let revision = reviewRevision
        reviewProgressFailed = false
        reviewPoll = Task { [weak self] in
            var wait = !immediate
            while !Task.isCancelled {
                if wait { try? await Task.sleep(for: .seconds(2)) }
                guard !Task.isCancelled, self?.libCollection == id, self?.reviewRevision == revision else { return }
                let result = try? await API.get(ReviewOut.self, "collections/\(id)/review")
                guard let self, !Task.isCancelled, self.libCollection == id, self.reviewRevision == revision else { return }
                guard let result else { self.reviewProgressFailed = true; return }
                if result.job?.running != true {
                    await self.finishReview(result, id: id, revision: revision, notify: !recovering || wait)
                    return
                }
                self.reviewJob = result.job
                wait = true
            }
        }
    }

    private func finishReview(_ result: ReviewOut, id: String, revision: Int, notify: Bool = true) async {
        // Refresh the underlying text before unlocking edits. A failed refresh
        // must keep the old text read-only, even if generation has finished.
        let detail = try? await API.get(CollectionOne.self, "collections/\(id)")
        guard !Task.isCancelled, libCollection == id, reviewRevision == revision else { return }
        guard let collection = detail?.collection, collection.id == id else {
            reviewProgressFailed = true
            return
        }
        collectionDetail = collection
        collectionNote = collection.note ?? ""
        collectionLoadFailed = false
        review = result.review; reviewJob = result.job; reviewFor = id
        reviewProgressFailed = false
        if notify, let job = result.job {
            if let e = job.error { Toast.show("综述生成失败：" + e, error: true) }
            else if result.review != nil { Toast.show("综述已生成") }
        }
        await loadCollections()
    }
    @discardableResult func reloadCollectionDetail(_ only: String? = nil) async -> Bool {
        let id = only ?? libCollection
        guard !id.isEmpty, libCollection == id, let d = try? await API.get(CollectionOne.self, "collections/\(id)"), libCollection == id else { return false }
        collectionDetail = d.collection; collectionNote = d.collection.note ?? ""
        return true
    }
    // 说明页存成一篇文档，在阅读器里打开（显示、朗读、查找、高亮、问 AI 都用已有的）。
    // 文档 id 固定，说明或名称改过就更新同一篇；所以每次打开前都调用一次。中栏仍停在这个主题或项目上
    private struct CollectionDocOut: Decodable { struct D: Decodable { let id: String; let title: String? }; let doc: D; let changed: Bool? }
    func openCollectionDoc(_ c: CollectionInfo) async {
        do {
            let o = try await API.post(CollectionDocOut.self, "collections/\(c.id)/doc")
            let row = Row(id: o.doc.id, title: o.doc.title ?? c.name, titleZh: nil, byline: "", journal: nil, hasPDF: false, hasDraft: true, hasSummary: false, state: nil, progress: 0, paperId: nil, docId: o.doc.id)
            // 正开着这一篇而内容变了：先关再开，让阅读器重读
            if selection?.id == row.id, o.changed == true { selection = nil; try? await Task.sleep(for: .milliseconds(80)) }
            selection = row
        } catch { Toast.show(error.localizedDescription, error: true) }
    }
    // 说明里的链接点到某篇文献
    func openPaper(_ id: String, title: String?) {
        selection = Row(id: id, title: title ?? id, titleZh: nil, byline: "", journal: nil, hasPDF: true, hasDraft: true, hasSummary: false, state: nil, progress: 0, paperId: id, docId: nil)
    }
    @Published var newCollectionKind: String?               // 要不要弹出起名的对话框；"topic+rule"＝把现在的条件存成主题
    var topics: [CollectionInfo] { collections.filter { $0.kind == "topic" } }
    var projects: [CollectionInfo] { collections.filter { $0.kind == "project" } }
    func collection(_ id: String) -> CollectionInfo? { collections.first { $0.id == id } }
    func loadCollections() async {
        collectionRequest += 1
        let request = collectionRequest
        let result = try? await API.get(CollectionList.self, "collections")
        guard collectionRequest == request, !Task.isCancelled else { return }
        if let result, collections != result.collections { collections = result.collections }
        // Membership can change even when the names and totals are unchanged.
        collectionRevision += 1
    }
    // 进一个主题或项目：右栏回到它的页面（keepPaper：正读着的文献留着，只把中栏换过去）
    func browse(collection c: CollectionInfo, keepPaper: Bool = false) {
        enterLibrary { libCollection = c.id }
        if !keepPaper { selection = nil }
        if pageMemo?.id != c.id { pageMemo = nil }
        reviewPoll?.cancel()
        reviewRevision += 1
        reviewProgressFailed = false
        collectionNote = ""; collectionDetail = nil; review = nil; reviewJob = nil; reviewFor = ""; collectionLoadFailed = false
        Task { await loadCollectionPage() }
    }
    // 现在的检索词和筛选，写成圈定条件
    var currentRule: [String: Any]? {
        let f = libFilters()
        if query.isEmpty && f.isEmpty { return nil }
        return ["q": query, "filters": f]
    }
    func createCollection(name: String, kind: String, rule: [String: Any]?) async {
        var body: [String: Any] = ["name": name, "kind": kind]
        if let rule { body["rule"] = rule }
        do {
            let c = try await API.post(CollectionOne.self, "collections", body: body).collection
            await loadCollections(); await loadSidebar()
            browse(collection: c)
        } catch { self.error = error.localizedDescription }
    }
    func convertCollection(_ item: (id: String, name: String, kind: String)) async {
        if liveDraft?.id == item.id {
            error = "请先保存正在编辑的说明，再转换。"
            return
        }
        guard await patchCollection(item.id, ["kind": item.kind]) else { return }
        await loadSidebar()
        if item.kind == "list" {
            clearLibFilters()
            collectionDetail = nil
            reviewPoll?.cancel()
            source = .playlist(item.id)
            query = ""
            await load(.playlist(item.id))
        } else if let converted = collection(item.id) {
            browse(collection: converted)
        }
        Toast.show("已原地转为" + (CollectionInfo.kindNames[item.kind] ?? "集合"))
    }

    @discardableResult func patchCollection(_ id: String, _ body: [String: Any]) async -> Bool {
        do {
            let c = try await API.send(CollectionOne.self, "PATCH", "collections/\(id)", body: body).collection
            let note = body["note"] != nil || body["own_note"] != nil
            if libCollection == id { collectionDetail = c; if note { collectionNote = c.note ?? "" } }
            // 说明改了：综述那一行小字（生成后有手动修改）跟着重算
            if note, c.kind == "topic" { await loadReview(id) }
            await loadCollections()
            if body["name"] != nil { await loadSidebar() }
            if body["rule"] != nil, libCollection == id { await load(.library) }
            return true
        } catch { self.error = error.localizedDescription; return false }
    }
    // 项目的状态、目标期刊、挂的主题、记录：给了哪样改哪样
    @discardableResult func updateProject(_ id: String, _ body: [String: Any]) async -> Bool {
        do {
            let c = try await API.send(CollectionOne.self, "POST", "collections/\(id)/project", body: body).collection
            if libCollection == id { collectionDetail = c }
            await loadCollections()
            return true
        } catch { self.error = error.localizedDescription; return false }
    }
    func deleteCollection(_ id: String) async {
        do {
            struct Gone: Decodable { let deleted: String }
            _ = try await API.send(Gone.self, "DELETE", "collections/\(id)")
            if libCollection == id { libCollection = "" }
            await loadCollections(); await loadSidebar()
        } catch { self.error = error.localizedDescription }
    }
    func addPapers(_ ids: [String], to id: String) async {
        guard !ids.isEmpty else { return }
        do {
            let c = try await API.post(CollectionOne.self, "collections/\(id)/papers", body: ["paper_ids": ids]).collection
            let n = c.added?.count ?? 0
            Toast.show(n == 0 ? "所选文献已在「\(c.name)」中" : "已添加 \(n) 篇到「\(c.name)」")
            await loadCollections()
            if libCollection == id { await load(.library); await loadReview(id) }
        } catch { self.error = error.localizedDescription }
    }
    func removePaper(_ pid: String, from id: String) async {
        do {
            struct Out: Decodable { struct C: Decodable { let still_matched: Bool? }; let collection: C }
            let still = try await API.send(Out.self, "DELETE", "collections/\(id)/papers/\(pid)").collection.still_matched ?? false
            if still { Toast.show("该文献由匹配条件自动归入，需修改条件后才能移除") }
            await loadCollections()
            if libCollection == id { await load(.library); await loadReview(id) }
        } catch { self.error = error.localizedDescription }
    }
    // 整批引文放到剪贴板（U2）
    func copyCitations(_ ids: [String]? = nil, collection: String? = nil, format: String) async {
        do {
            let out: BatchCitation
            if let collection { out = try await API.get(BatchCitation.self, "collections/\(collection)/export", ["format": format]) }
            else { out = try await API.post(BatchCitation.self, "paperlib/export", body: ["ids": ids ?? [], "format": format]) }
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(out.text, forType: .string)
            let miss = out.failed?.count ?? 0
            Toast.show("\(format == "apa" ? "APA" : "BibTeX") 引用已复制（\(out.count) 篇）" + (miss > 0 ? "，\(miss) 篇无法读取" : ""))
        } catch { Toast.show("引用复制失败：\(error.localizedDescription)") }
    }
    @Published var tagFacets: [Facets.Item] = []
    @Published var methodFacets: [Facets.Item] = []
    @Published var projectFacets: [Facets.Item] = []
    @Published var hasCounts: [String: Int] = [:]       // 现在这批结果里各有多少篇
    @Published var snippets: [String: String] = [:]     // 库 id → 搜索命中的片段（A4）
    @Published var noteJump: (doc: String, b: Int)?           // 「搜索高亮与笔记」点了一条：打开那篇并跳到那一段（A16）
    @Published var pageJump: (paper: String, page: Int)?      // 「查找引用」点了一条：打开那篇并跳到命中的那一页（R5）
    static let hasNames: [(key: String, name: String)] = [("pdf", "有 PDF"), ("fulltext", "有全文"), ("bilingual", "有阅读稿"), ("summary", "有速读稿"), ("claims", "有论断"),
                                                           ("no_bilingual", "没有阅读稿"), ("no_summary", "没有速读稿")]
    var libFilterKey: [String] { [libRead, libAny && facetGroupCount > 1 ? "any" : "", libTypes.joined(separator: "\u{2}"), libYears.joined(separator: "\u{2}"), libAll.joined(separator: "\u{2}"), libTags.joined(separator: "\u{2}"), libMethods.joined(separator: "\u{2}"), libProjects.joined(separator: "\u{2}"), libHas.joined(separator: "\u{2}"), libRole, libBook, libCollection] }
    var libFiltered: Bool { !libRead.isEmpty || !libTypes.isEmpty || !libYears.isEmpty || !libTags.isEmpty || !libMethods.isEmpty || !libProjects.isEmpty || !libHas.isEmpty || !libBook.isEmpty }       // 正看着哪个主题或项目不算筛选
    func clearLibFilters(keepCollection: Bool = false) { libRead = ""; libTypes = []; libYears = []; libAll = []; libAny = false; libTags = []; libMethods = []; libProjects = []; libHas = []; libRole = ""; libBook = ""; libBookTitle = ""; if !keepCollection { libCollection = "" } }
    func toggle(_ list: ReferenceWritableKeyPath<Store, [String]>, _ v: String) {
        if list == \Store.libProjects { libRole = "" }
        var values = self[keyPath: list]
        if let i = values.firstIndex(of: v) { values.remove(at: i) }
        else {
            if list == \Store.libHas {
                let opposite = v.hasPrefix("no_") ? String(v.dropFirst(3)) : "no_" + v
                values.removeAll { $0 == opposite }
            }
            values.append(v)
        }
        self[keyPath: list] = values
    }
    let deskNotesState = DeskNotesState()
    let deskBrowser = DeskBrowser()
    var deskOpening: (id: String, resume: Bool)?
    @Published var deskPlan = DeskPlan()
    var deskWrite: Task<Void,Never>?
    var deskSequence = 0
    @Published var wideDesk = true
    @Published var reading: [Row] = []
    // 收起只改变本机阅读桌的展示，保留阅读状态和位置。
    @Published var readingHidden: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "readingHidden") ?? []) {
        didSet { UserDefaults.standard.set(Array(readingHidden), forKey: "readingHidden") }
    }
    @Published var readingUndo: Set<String>?       // 上一次收起之前的样子（提示条上的「撤销」）
    @Published var readingBase: Set<String>?       // 这次运行里第一次收起之前的样子（提示条走了以后，「在读」旁边的「恢复」）
    @Published var readingToast: String?           // 「已收起 N 篇」，带撤销，几秒后自己走
    private var opened: [String: Double] = UserDefaults.standard.dictionary(forKey: "readingOpened") as? [String: Double] ?? [:]
    static func readKey(_ r: Row) -> String { r.docId ?? r.id }
    func hiddenOnDesk(_ row: Row) -> Bool {
        readingHidden.contains(Self.readKey(row)) || readingHidden.contains(row.id)
    }
    var readingShown: [Row] { reading.filter { !hiddenOnDesk($0) } }
    var hiddenDeskRows: [Row] { sortReading(reading.filter { hiddenOnDesk($0) }) }
    var deskRows: [Row] { sortReading(readingShown) }
    var onDesk: Bool { (source ?? .library) == .library && selection == nil && libCollection.isEmpty && !filtered(for: .library) && query.isEmpty }
    func showDesk(wide: Bool = true) {
        wideDesk = wide
        selection = nil
        clearAllFilters()
        query = ""
        source = .library
    }
    func unhideReading(_ rows: [Row]) {
        let keys = Set(rows.flatMap { [Self.readKey($0), $0.id] })
        readingHidden.subtract(keys)
        readingBase?.subtract(keys)
        readingUndo = nil; readingToast = nil
        if readingBase == readingHidden { readingBase = nil }
    }
    func hideReading(_ rows: [Row]) {
        guard !rows.isEmpty else { return }
        readingUndo = readingHidden
        if readingBase == nil { readingBase = readingHidden }
        readingHidden.formUnion(rows.map { Self.readKey($0) })
        readingToast = "已收起 \(rows.count) 篇"
    }
    func undoReading() {
        if let u = readingUndo { readingHidden = u; readingUndo = nil; if u == readingBase { readingBase = nil } }
        readingToast = nil
    }
    func restoreReading() {
        if let b = readingBase { readingHidden = b }
        readingBase = nil; readingUndo = nil; readingToast = nil
    }
    private func sortReading(_ rows: [Row]) -> [Row] {
        func at(_ r: Row) -> Double { max(opened[r.id] ?? 0, r.docId.flatMap { opened[$0] } ?? 0) }
        return rows.sorted { a, b in at(a) != at(b) ? at(a) > at(b) : a.progress > b.progress }
    }
    private var pendingDeskVisit: (key: String, date: Date)?
    private func noteOpened(_ r: Row) {
        let now = Date().timeIntervalSince1970
        pendingDeskVisit = (r.id, Date(timeIntervalSince1970: now))
        opened[r.id] = now
        if let d = r.docId { opened[d] = now }
        if opened.count > 600 { opened = Dictionary(uniqueKeysWithValues: opened.sorted { $0.value > $1.value }.prefix(400).map { ($0.key, $0.value) }) }
        UserDefaults.standard.set(opened, forKey: "readingOpened")
        if hiddenOnDesk(r) { unhideReading([r]) }
        // 顺序不在这里动：点哪一篇，哪一篇不能当场从手底下跳走；下次读左栏时再按新的先后排
    }
    @Published var rows: [Row] = []
    @Published var loading = false
    @Published var error: String?
    @Published var query = ""
    @Published var source: Source? = .library      // 左栏选中的
    @Published var selection: Row? {               // 正在读的这一篇
        didSet {
            if deskOpening?.id != selection?.id { deskOpening = nil }
            if selection == nil { pendingDeskVisit = nil }
            if let r = selection, r.id != oldValue?.id { noteOpened(r) }
        }
    }
    @Published var askName = false                 // 要不要弹出「存成清单」
    // 清单的对话框都挂在窗口上（列表收起、专心读时也弹得出来），谁要弹就改这里
    @Published var creating = false
    @Published var conversion: (id: String, name: String, kind: String)?
    @Published var renaming: Playlist?
    @Published var deleting: Playlist?
    @Published var clearPlan: [String: Any]?
    @Published var batch: (kind: String, ids: [String])?
    @Published var audioAsk: AudioAsk?             // 生成朗读语音的确认（单篇与清单共用）
    @Published var audioReady: [String: Double] = [:]   // 文档 id → 语音备好的百分比（列表、阅读页查到就记下；菜单据此决定是「生成」还是「重新生成」）
    // 列表的筛选（清单、临时清单、已归档在本机筛；文献库的阅读状态、类型、年份由服务器筛）
    @Published var listRead = 0                    // 0 全部 1 未读 2 在读 3 读完
    @Published var flagFilter = ""
    @Published var rateFilter = 0                  // 0 全部 1 有等级的 2 重要及以上 3 只看核心
    @Published var listByRead = false              // 清单里按上次阅读的时间新到旧排（A14）
    @Published var listByRate = false              // 清单里按等级高到低排（文献库的在 libSort＝rating）
    // keepCollection：「清除筛选」只清筛选，仍留在这个主题或项目里（退出走左栏）
    func clearAllFilters(keepCollection: Bool = false) { clearLibFilters(keepCollection: keepCollection); listRead = 0; flagFilter = ""; rateFilter = 0 }
    func filtered(for source: Source) -> Bool { !flagFilter.isEmpty || rateFilter != 0 || (source == .library ? libFiltered : listRead != 0) }
    // 旗标、等级只能在本机筛和排：文献库要先把符合其他条件的全部读进来
    var libNeedsAll: Bool { !flagFilter.isEmpty || rateFilter != 0 || libSort == "rating" }
    // 「从这份清单移除」只在真的移得掉时有：长期清单；临时清单里只有放进那份清单的
    func removable(_ r: Row, from source: Source?) -> Bool {
        guard let id = r.docId, let source else { return false }
        switch source {
        case .playlist: return true
        case .temp: return tempList?.items.contains(id) == true
        case .library, .archived, .recent, .inbox: return false
        }
    }
    func startClear() { Task { clearPlan = await clearTemp(dry: true) } }

    // 长期清单（左栏「我的清单」里临时清单以外的那些）
    // 「我的清单」只列清单用法的；主题和项目另有各自的一节
    var lists: [Playlist] {
        let other = Set(collections.filter { $0.kind != "list" }.map { $0.id })
        return playlists.filter { $0.id != Store.planListID && $0.name != Self.tempName && !other.contains($0.id) }
    }
    var tempList: Playlist? { playlists.first { $0.name == Self.tempName } }
    // 临时清单的内容：名叫「临时清单」的那份清单，加上不在任何清单里的文档
    var tempIds: [String] {
        let a = tempList?.items ?? []
        return a + unlisted.filter { !a.contains($0) }
    }
    // 最近阅读（A14）：读过的文档按上次阅读的时间新到旧，最多 50 篇；已归档的不算
    var recentIds: [String] {
        let gone = Set(archived)
        return docs.values.filter { ($0.read_at ?? "").isEmpty == false && !gone.contains($0.id) }
            .sorted { ($0.read_at ?? "") > ($1.read_at ?? "") }.prefix(50).map { $0.id }
    }
    var windowTitle: String {
        if onDesk && wideDesk { return "阅读桌" }
        if (source ?? .library) == .library {
            if let group = collection(libCollection) { return group.name }
            if !libBook.isEmpty, !libBookTitle.isEmpty { return libBookTitle }
            if libProjects.count == 1, let project = libProjects.first { return project }
        }
        return name(of: source ?? .library)
    }
    func name(of source: Source) -> String {
        switch source {
        case .library: return "全部文献"
        case .temp: return Self.tempName
        case .playlist(let id): return playlists.first { $0.id == id }?.name ?? "清单"
        case .archived: return "已归档"
        case .recent: return "最近阅读"
        case .inbox: return "收件箱"
        }
    }

    func take(_ p: PlaylistsPayload) {
        // 没变就不动：每动一次，左栏、列表、阅读页、菜单都要重算
        if playlists != p.playlists { playlists = p.playlists }
        if let d = p.docs, d != docs { docs = d }
        let u = p.unlisted ?? [], a = p.archived ?? []
        if unlisted != u { unlisted = u }
        if archived != a { archived = a }
        receivePlan()
    }

    private func sidebarLibraryPage(_ generation: Int) async throws -> PaperPage {
        let page = try await API.get(PaperPage.self, "paperlib/papers", ["limit": "200"])
        try Task.checkCancellation()
        guard generation == sidebarLoadSeq else { throw CancellationError() }
        libraryTotal = page.total
        // 冷启动时分栏视图的任务可能被重建或取消。边栏本来就取了
        // 同一排序的首屏，列表还没收到数据时直接使用，不覆盖搜索或清单。
        if source == .library, rows.isEmpty, !page.items.isEmpty, query.isEmpty,
           libSort.isEmpty, libFilterKey.allSatisfy(\.isEmpty), !libNeedsAll {
            rows = page.items.prefix(100).map { fill($0) }
            libMatched = page.total
            hasCounts = page.flags ?? [:]
        }
        return page
    }

    /// 同步读入之后：清单、在读、文献库列表与主题重读一次。正编着说明的主题不重读详情，免得盖掉还没保存的文字
    func syncLanded(_ l: SyncLanding) async {
        guard !l.docs.isEmpty || !l.lists.isEmpty else { return }
        await loadSidebar()
        await load(source ?? .library)
        guard !l.lists.isEmpty else { return }
        await loadCollections()
        if !libCollection.isEmpty, l.lists.contains(libCollection), liveDraft?.id != libCollection { await reloadCollectionDetail() }
    }

    func loadSidebar() async {
        guard !Task.isCancelled else { return }
        sidebarLoadSeq += 1
        let me = sidebarLoadSeq
        sidebarLoading = true
        defer { if me == sidebarLoadSeq { sidebarLoading = false } }
        // 书库总数独立请求、到达即更新，不被清单的慢请求或失败阻塞。
        async let library = sidebarLibraryPage(me)
        async let plan: Void = loadPlanIfNeeded()
        do {
            let lists = try await API.get(PlaylistsPayload.self, "playlists")
            await plan
            try Task.checkCancellation()
            guard me == sidebarLoadSeq else { return }
            take(lists)
            DeskLedger.shared.importPrior(opened, docs: docs)
            let page = try await library
            try Task.checkCancellation()
            guard me == sidebarLoadSeq else { return }
            // 在读：书库里在读的，加上清单里在读的；最近打开的在前（没在本机打开过的排后面，按进度从高到低）
            let lib = (try? await API.get(PaperPage.self, "paperlib/papers", ["limit": "200", "read": "reading"]))?.items ?? page.items
            try Task.checkCancellation()
            guard me == sidebarLoadSeq else { return }
            var seen = Set<String>(), out: [Row] = []
            for r in lib.filter({ $0.read_state == "reading" }).map({ fill($0) }) + docs.values.filter({ $0.read_state == "reading" && !archived.contains($0.id) }).map({ Self.row($0) }) {
                let key = r.docId ?? r.id
                guard !archived.contains(key) else { continue }
                if seen.insert(key).inserted { out.append(r) }
            }
            let sorted = sortReading(out)
            if sorted != reading || zip(sorted, reading).contains(where: { $0.progress != $1.progress || $0.title != $1.title || $0.titleZh != $1.titleZh }) { reading = sorted }
            sidebarError = nil
        } catch {
            // 即使清单先失败，也等独立书库请求发布其结果；不会清掉侧栏错误。
            _ = try? await library
            // 取消和过期请求不改新请求的提示；仍保留上一次失败，直到真正重试成功。
            guard me == sidebarLoadSeq, !Task.isCancelled,
                  !(error is CancellationError), (error as? URLError)?.code != .cancelled else { return }
            sidebarError = "边栏加载失败：" + error.localizedDescription
        }
    }

    private var loadSeq = 0
    func load(_ source: Source) async {
        guard !Task.isCancelled else { return }
        // 先发的请求可能后到：只有最新的一次可以写结果
        loadSeq += 1
        let me = loadSeq
        loading = true
        defer { if me == loadSeq { loading = false } }
        do {
            switch source {
            case .library:
                let key = ([query, libSort] + libFilterKey).joined(separator: "\u{1}")
                let want = key == libKey && self.source == .library ? max(100, rows.count) : 100
                libKey = key; libGen += 1
                // 服务器一页最多给 200 篇：要读回原来那么多，就一页一页接
                var page = try await libraryPage(offset: 0, limit: min(want, 200))
                var got = page.items
                while got.count < min(want, page.total), !page.items.isEmpty {
                    guard me == loadSeq else { return }
                    page = try await libraryPage(offset: got.count, limit: 200)
                    got += page.items
                }
                guard me == loadSeq else { return }
                rows = got.map { fill($0) }
                libMatched = page.total
                hasCounts = page.flags ?? [:]
                if types.isEmpty, let f = try? await API.get(Facets.self, "paperlib/status", ["facets": "1", "complete": "1"]).facets {
                    types = f.types ?? []; years = f.years ?? []; tagFacets = f.tags ?? []; methodFacets = f.methods ?? []; projectFacets = f.projects ?? []
                }
                // 命中片段（A4）：多花零点几秒，所以列表先出来，片段随后补上
                if query.isEmpty { if !snippets.isEmpty { snippets = [:] } }
                else if let sp = try? await libraryPage(offset: 0, limit: min(max(got.count, 1), 200), snippets: true), me == loadSeq {
                    snippets = Dictionary(sp.items.compactMap { p in p.snippet.map { (p.id, $0) } }, uniquingKeysWith: { a, _ in a })
                }
            case .archived:
                let p = try await API.get(PlaylistsPayload.self, "playlists")
                guard me == loadSeq else { return }
                take(p)
                let out = archived.compactMap { docs[$0] }.map { Self.row($0) }
                rows = query.isEmpty ? out : out.filter { $0.title.localizedCaseInsensitiveContains(query) || ($0.titleZh ?? "").localizedCaseInsensitiveContains(query) || $0.byline.localizedCaseInsensitiveContains(query) || ($0.journal ?? "").localizedCaseInsensitiveContains(query) }
            case .inbox:
                rows = []          // 收件箱有自己的列表（Inbox），这里不读
            case .temp, .playlist, .recent:
                // 清单的内容本机已经有：先立刻换上，免得新标题下面还是上一个列表的行；再向服务器要最新的
                rows = filterRows(listRows(source))
                let p = try await API.get(PlaylistsPayload.self, "playlists")
                guard me == loadSeq else { return }
                take(p)
                let out = listRows(source)
                rows = query.isEmpty ? out : out.filter { $0.title.localizedCaseInsensitiveContains(query) || ($0.titleZh ?? "").localizedCaseInsensitiveContains(query) || $0.byline.localizedCaseInsensitiveContains(query) || ($0.journal ?? "").localizedCaseInsensitiveContains(query) }
            }
            if error != nil { error = nil }
        } catch {
            // 被新的一次加载取消的，不算出错
            if error is CancellationError || (error as? URLError)?.code == .cancelled || me != loadSeq { return }
            self.error = error.localizedDescription
        }
    }
    private func listRows(_ source: Source) -> [Row] {
        let ids: [String]
        switch source {
        case .playlist(let id): ids = playlists.first { $0.id == id }?.items ?? []
        case .temp: ids = tempIds
        case .archived: ids = archived
        case .recent: ids = recentIds
        case .library, .inbox: return []
        }
        return ids.compactMap { docs[$0] }.map { Self.row($0) }
    }
    private func filterRows(_ out: [Row]) -> [Row] {
        query.isEmpty ? out : out.filter { $0.title.localizedCaseInsensitiveContains(query) || ($0.titleZh ?? "").localizedCaseInsensitiveContains(query) || $0.byline.localizedCaseInsensitiveContains(query) || ($0.journal ?? "").localizedCaseInsensitiveContains(query) }
    }

    // 文献库的一页：搜索词、排序、筛选都交给服务器
    private var libKey = ""
    private var libGen = 0
    private func libraryPage(offset: Int, limit: Int = 100, snippets: Bool = false) async throws -> PaperPage {
        var q = ["limit": String(limit), "offset": String(offset)]
        if !query.isEmpty { q["q"] = query }
        if !libSort.isEmpty, libSort != "rating" { q["sort"] = libSort }
        if !libRead.isEmpty { q["read"] = libRead }
        var f = libFilters()
        if !libCollection.isEmpty { f["collection"] = libCollection }
        if snippets { q["snippets"] = "1" }
        if !f.isEmpty, let d = try? JSONSerialization.data(withJSONObject: f) { q["filters"] = String(data: d, encoding: .utf8) }
        return try await API.get(PaperPage.self, "paperlib/papers", q)
    }
    // 现在的筛选（不含「只看这个集合」）：列表请求和圈定条件都用这一份
    func libFilters() -> [String: Any] {
        var f: [String: Any] = [:]
        if libAny && facetGroupCount > 1 { f["any"] = true }
        if !libTypes.isEmpty { f["type"] = libTypes }
        if !libYears.isEmpty { f["years"] = libYears }
        let all = libAll.filter { k in (k == "tags" ? libTags : k == "methods" ? libMethods : libProjects).count > 1 }
        if !all.isEmpty { f["all"] = all }
        if !libTags.isEmpty { f["tags"] = libTags }
        if !libMethods.isEmpty { f["methods"] = libMethods }
        if !libProjects.isEmpty { f["projects"] = libProjects }
        if !libRole.isEmpty, libProjects.count == 1 { f["role"] = libRole }
        if !libBook.isEmpty { f["book"] = libBook }
        if !libHas.isEmpty { f["flags"] = libHas }
        return f
    }
    // 书库的列表不带读到多少：从文档记录里补
    private func fill(_ p: Paper) -> Row {
        var r = Self.row(p)
        if r.progress == 0, let id = p.doc_id, let d = docs[id] { r.progress = d.progress ?? 0 }
        return r
    }
    // 文献库往下再读一页
    func loadMore() async {
        guard source == .library, rows.count < libMatched, !loading else { return }
        loading = true; defer { loading = false }
        let gen = libGen
        if let page = try? await libraryPage(offset: rows.count), gen == libGen { rows += page.items.map { fill($0) }; libMatched = page.total }
    }
    // 把文献库符合条件的全部读进来（按旗标筛选时用：旗标只能在本机筛，要先有全部的行）
    func loadAll() async {
        guard source == .library, !loading else { return }
        loading = true; defer { loading = false }
        let gen = libGen
        while rows.count < libMatched, !Task.isCancelled {
            guard let page = try? await libraryPage(offset: rows.count, limit: 200), gen == libGen, !page.items.isEmpty else { return }
            rows += page.items.map { fill($0) }; libMatched = page.total
        }
    }
    var libComplete: Bool { rows.count >= libMatched }
    func unarchive(_ row: Row) async {
        guard let id = row.docId else { return }
        do { take(try await API.post(PlaylistsPayload.self, "docs/\(id)/archive", body: ["archived": false])); await load(.archived); await loadSidebar() }
        catch { self.error = error.localizedDescription }
    }

    static func row(_ p: Paper) -> Row {
        Row(id: p.id, title: Row.displayTitle(p.title), titleZh: (p.title_zh ?? "").isEmpty ? nil : p.title_zh.map(Row.displayTitle),
            byline: [p.authorShort, p.year.map(String.init) ?? ""].filter { !$0.isEmpty }.joined(separator: " · "),
            journal: p.source_line ?? p.journal, hasPDF: p.has_pdf ?? false, hasDraft: p.has_bilingual ?? false, hasSummary: p.has_summary ?? false,
            state: p.read_state, progress: p.progress ?? 0, paperId: p.id, docId: p.doc_id, tags: p.tags ?? [], projects: p.projects ?? [], chapters: p.chapters ?? 0, chaptersDone: p.chapters_done ?? 0)
    }
    static func row(_ d: DocInfo) -> Row {
        Row(id: d.id, title: Row.displayTitle(d.titleMain), titleZh: d.titleZh.map(Row.displayTitle), byline: d.byline, journal: d.sourceLine,
            hasPDF: d.paper?.has?.pdf ?? d.pdf?.available ?? false, hasDraft: d.paper?.has?.bilingual ?? (d.pdf?.original_only != true), hasSummary: d.paper?.has?.summary ?? false,
            state: d.read_state, progress: d.progress ?? 0, paperId: d.paper?.id, docId: d.id)
    }

    // 一行对应的文档 id；书库里还没打开过的文献先打开一次（服务器替它建文档）
    func docId(of row: Row) async throws -> String? {
        if let id = row.docId { return id }
        guard let pid = row.paperId else { return nil }
        return try await API.post(OpenResult.self, "paperlib/papers/\(pid)/open").doc.id
    }

    // 完整详情到达后，把摘要里的未知能力补回同篇文章；菜单也读这些 Row。
    // 不换行的身份、不覆盖已有题录，不把迟到的另一篇详情套到当前选中行。
    func applyDetail(_ info: DocInfo, to original: Row) {
        if let visit = pendingDeskVisit, visit.key == original.id, selection?.id == original.id {
            pendingDeskVisit = nil
            DeskLedger.shared.opened(info.id, at: visit.date)
        }
        func present(_ text: String?) -> String? { text.flatMap { $0.isEmpty ? nil : $0 } }
        func merged(_ r: Row) -> Row? {
            guard r.id == original.id || r.id == info.id || r.docId == info.id else { return nil }
            let next = Row(id: r.id,
                           title: present(r.title) ?? info.titleMain,
                           titleZh: present(r.titleZh) ?? present(info.titleZh) ?? present(info.paper?.title_zh),
                           byline: present(r.byline) ?? info.byline,
                           journal: present(r.journal) ?? info.sourceLine,
                           hasPDF: info.paper?.has?.pdf ?? info.pdf?.available ?? r.hasPDF,
                           hasDraft: info.paper?.has?.bilingual ?? r.hasDraft,
                           hasSummary: info.paper?.has?.summary ?? r.hasSummary,
                           state: info.read_state ?? r.state, progress: info.progress ?? r.progress,
                           paperId: r.paperId ?? info.paper?.id, docId: info.id,
                           tags: r.tags, projects: r.projects, chapters: r.chapters, chaptersDone: r.chaptersDone)
            // Row 的 Equatable 只比较 id；这里逐字段判断，避免无变化也触发整页重画。
            guard next.title != r.title || next.titleZh != r.titleZh || next.byline != r.byline
                || next.journal != r.journal || next.hasPDF != r.hasPDF || next.hasDraft != r.hasDraft
                || next.hasSummary != r.hasSummary || next.state != r.state || next.progress != r.progress
                || next.paperId != r.paperId || next.docId != r.docId else { return nil }
            return next
        }
        if docs[info.id] != info { docs[info.id] = info }
        var nextRows = rows, rowsChanged = false
        for i in rows.indices { if let next = merged(rows[i]) { nextRows[i] = next; rowsChanged = true } }
        if rowsChanged { rows = nextRows }
        var nextReading = reading, readingChanged = false
        for i in reading.indices { if let next = merged(reading[i]) { nextReading[i] = next; readingChanged = true } }
        if readingChanged { reading = nextReading }
        if let current = selection, let next = merged(current) { selection = next }
    }

    // 以内核返回的状态为准。只在状态切换时重建题录，翻页无需重读整个书库。
    func applyProgress(_ info: DocInfo, to original: Row) {
        let doc = info.id
        if let state = info.read_state {
            let shouldShow = state == "reading" && !archived.contains(doc)
            let listed = reading.contains { $0.docId == doc || $0.id == doc || $0.id == original.id }
            if docs[doc]?.read_state != state || listed != shouldShow {
                applyDetail(info, to: original)
                if shouldShow && !listed {
                    let current = rows.first { $0.docId == doc || $0.id == doc }
                    reading.insert(current ?? Self.row(info), at: 0)
                } else if !shouldShow && listed {
                    reading.removeAll { $0.docId == doc || $0.id == doc || $0.id == original.id }
                }
                return
            }
        }
        guard let value = info.progress else { return }
        if docs[doc]?.progress != value { docs[doc] = info }
        // 数没变就不动（一动，左栏和列表都要重画）
        for k in rows.indices where (rows[k].docId == doc || rows[k].id == doc) && rows[k].progress != value { rows[k].progress = value }
        for k in reading.indices where (reading[k].docId == doc || reading[k].id == doc) && reading[k].progress != value { reading[k].progress = value }
    }

    // 撤销（A15）：只记最近的一步。label 是做了什么，run 是怎样退回
    struct UndoStep { let label: String; let run: @MainActor () async -> Void }
    @Published var undoStep: UndoStep?
    func undo() async { guard let u = undoStep else { return }; undoStep = nil; await u.run(); Toast.show("已撤销：" + u.label) }

    // 内核挡住尚未写入的旧报告；这里再挡住已写入但比手动操作更迟返回的响应。
    private var markedAt: [String: UInt64] = [:]
    func acceptsProgress(_ id: String, queued: UInt64) -> Bool { queued > (markedAt[id] ?? 0) }
    private func markDoc(_ id: String, _ what: String) async throws {
        let result = try await API.post(DocResult.self, "docs/\(id)/progress", body: ["mark": what])
        markedAt[id] = DispatchTime.now().uptimeNanoseconds
        docs[id] = result.doc
    }

    // 多选之后一起标为读完／未读（A10）。做完只重读一次列表
    func markMany(_ picked: [Row], _ what: String, source: Source) async {
        var n = 0, before: [(String, String)] = []
        for r in picked {
            guard let id = try? await docId(of: r) else { continue }
            let was = r.state == "done" ? "done" : "unread"
            if (try? await markDoc(id, what)) != nil { n += 1; if was != what { before.append((id, was)) } }
        }
        await load(source); await loadSidebar()
        let label = "\(n) 篇标为" + (what == "done" ? "已读" : "未读")
        Toast.show("已将 " + label)
        undoStep = before.isEmpty ? nil : UndoStep(label: label) { [weak self] in
            for (id, was) in before { try? await self?.markDoc(id, was) }
            await self?.load(source); await self?.loadSidebar()
        }
    }
    // 多选之后一起放进清单；listId 为 nil＝临时清单
    func addMany(_ picked: [Row], to listId: String?) async {
        var ids: [String] = []
        for r in picked { if let id = try? await docId(of: r) { ids.append(id) } }
        let have = Set(listId.map { l in playlists.first { $0.id == l }?.items ?? [] } ?? tempIds)
        let fresh = ids.filter { !have.contains($0) }
        let target: Source = listId.map { .playlist($0) } ?? .temp
        guard !fresh.isEmpty else { Toast.show("所选 \(ids.count) 篇已在「\(name(of: target))」中"); return }
        do {
            var lid = listId ?? tempList?.id
            if let l = lid { take(try await API.post(PlaylistsPayload.self, "playlists/\(l)/items", body: ["doc_ids": fresh])) }
            else { take(try await API.post(PlaylistsPayload.self, "playlists", body: ["name": Self.tempName, "items": ["doc_ids": fresh]])); lid = tempList?.id }
            await loadSidebar()
            if source == target { await load(target) }
            let label = "已添加 \(fresh.count) 篇到「\(name(of: target))」"
            Toast.show("已将 " + label)
            if let lid {
                undoStep = UndoStep(label: label) { [weak self] in
                    guard let self else { return }
                    for id in fresh { if let p = try? await API.send(PlaylistsPayload.self, "DELETE", "playlists/\(lid)/items/\(id)") { self.take(p) } }
                    await self.loadSidebar(); if self.source == target { await self.load(target) }
                }
            }
        } catch { self.error = error.localizedDescription }
    }

    // 标为读完／未读（列表的右键菜单）
    func mark(_ row: Row, _ what: String, source: Source) async {
        do {
            guard let id = try await docId(of: row) else { return }
            try await markDoc(id, what)
            await load(source); await loadSidebar()
        } catch { self.error = error.localizedDescription }
    }

    // 放进清单；listId 为 nil＝临时清单（还没有就建一份）
    func add(_ row: Row, to listId: String?) async {
        do {
            guard let id = try await docId(of: row) else { return }
            // 已经在那份清单里：照实说，不再说一遍「已加入」
            let there = listId.map { l in playlists.first { $0.id == l }?.items.contains(id) == true } ?? tempIds.contains(id)
            if there { Toast.show("已在「\(name(of: listId.map { .playlist($0) } ?? .temp))」中"); return }
            if let target = listId ?? tempList?.id {
                take(try await API.post(PlaylistsPayload.self, "playlists/\(target)/items", body: ["doc_ids": [id]]))
            } else {
                take(try await API.post(PlaylistsPayload.self, "playlists", body: ["name": Self.tempName, "items": ["doc_ids": [id]]]))
            }
            await loadSidebar()
            // 加进去的正是现在看着的这份：列表跟着变；否则说一句加到了哪里
            let target: Source = listId.map { .playlist($0) } ?? .temp
            if source == target { await load(target) } else { Toast.show("已添加到「\(name(of: target))」") }
        } catch { self.error = error.localizedDescription }
    }

    func remove(_ row: Row, from source: Source) async {
        guard let id = row.docId else { return }
        let listId: String?
        switch source {
        case .playlist(let pid): listId = pid
        case .temp: listId = tempList?.items.contains(id) == true ? tempList?.id : nil
        case .library, .archived, .recent, .inbox: listId = nil
        }
        guard let listId else { return }
        do {
            take(try await API.send(PlaylistsPayload.self, "DELETE", "playlists/\(listId)/items/\(id)"))
            await load(source)
        } catch { self.error = error.localizedDescription }
    }

    // 从文件夹新建清单：文件夹里的 .md 依文件名排序。先问服务器这个文件夹里有几份，确认名字后再建
    func folderPlaylist() async {
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false; p.allowsMultipleSelection = false
        p.prompt = "选择"
        guard p.runModal() == .OK, let url = p.url else { return }
        do {
            let d = try await API.send(Raw.self, "POST", "playlists/pick-folder", body: ["folder": url.path]).value
            let direct = (d["direct"] as? [String: Any])?["docs"] as? Int ?? 0, all = (d["recursive"] as? [String: Any])?["docs"] as? Int ?? 0
            guard all > 0 else { error = "未找到 .md 阅读稿"; return }
            let a = NSAlert()
            a.messageText = "从文件夹新建清单"
            a.informativeText = "「\(d["where"] as? String ?? url.path)」：本层 \(direct) 篇，含子文件夹 \(all) 篇。"
                + ((d["existing"] as? [Any])?.isEmpty == false ? "\n该文件夹已建过清单，再次新建会产生重复。" : "")
            let name = NSTextField(string: d["name"] as? String ?? url.lastPathComponent); name.frame = NSRect(x: 0, y: 28, width: 300, height: 22)
            let sub = NSButton(checkboxWithTitle: "包含子文件夹", target: nil, action: nil); sub.state = all > direct ? .on : .off; sub.frame = NSRect(x: 0, y: 0, width: 300, height: 20)
            let box = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 52)); box.addSubview(name); box.addSubview(sub)
            a.accessoryView = box
            a.addButton(withTitle: "新建"); a.addButton(withTitle: "取消")
            guard a.runModal() == .alertFirstButtonReturn else { return }
            let n = name.stringValue.trimmingCharacters(in: .whitespaces)
            guard !n.isEmpty else { return }
            let out = try await API.post(PlaylistsPayload.self, "playlists", body: ["name": n, "items": ["folder": url.path, "recursive": sub.state == .on, "skip_readme": true]])
            take(out)
            if let id = out.playlist?.id { source = .playlist(id) }
        } catch { self.error = "清单新建失败：\(error.localizedDescription)" }
    }

    // 清理临时文章：不在任何清单里、之后还能再打开的文档，从阅读器里移除（源文件不动）。dry＝只问会清掉什么
    func clearTemp(dry: Bool, withNotes: Bool = false, withPasted: Bool = false) async -> [String: Any]? {
        do {
            let d = try await API.send(Raw.self, "POST", "playlists/unlisted/clear", body: ["dry_run": dry, "with_notes": withNotes, "with_pasted": withPasted]).value
            if !dry { await loadSidebar(); await load(source ?? .temp) }
            return d
        } catch { self.error = "临时文献清理失败：\(error.localizedDescription)"; return nil }
    }

    // 清单：新建、改名、删除（删的只是清单，里面的文章还在）
    func createList(_ name: String, group: String = "", en: String = "") async -> String? {
        do {
            // 服务器可能改名（重名加序号、空白归一）：新清单的 id 以它回的为准
            let out = try await API.post(PlaylistsPayload.self, "playlists", body: ["title": name, "group": group, "en": en])
            take(out)
            return out.playlist?.id ?? playlists.first { $0.name == name }?.id
        } catch { self.error = error.localizedDescription; return nil }
    }
    func renameList(_ id: String, _ name: String, group: String = "", en: String = "") async {
        do { take(try await API.send(PlaylistsPayload.self, "PATCH", "playlists/\(id)", body: ["title": name, "group": group, "en": en])) }
        catch { self.error = error.localizedDescription }
    }
    func deleteList(_ id: String) async {
        do {
            take(try await API.send(PlaylistsPayload.self, "DELETE", "playlists/\(id)"))
            if source == .playlist(id) { source = .library }
        } catch { self.error = error.localizedDescription }
    }
    // 清单之间换顺序（左栏拖动）：画面先变，再告诉服务器
    func moveLists(from: IndexSet, to: Int) async {
        var arr = lists
        arr.move(fromOffsets: from, toOffset: to)
        let order = arr.map { $0.id }
        playlists.sort { (order.firstIndex(of: $0.id) ?? -1) < (order.firstIndex(of: $1.id) ?? -1) }
        do { take(try await API.send(PlaylistsPayload.self, "PUT", "playlists/order", body: ["ids": order])) }
        catch { let e = error.localizedDescription; await loadSidebar(); self.error = "顺序保存失败：\(e)" }
    }
    // 清单里的文章换顺序：画面先变，再告诉服务器；服务器不认就读回原样
    func move(in id: String, from: IndexSet, to: Int) async {
        rows.move(fromOffsets: from, toOffset: to)
        do { take(try await API.send(PlaylistsPayload.self, "PUT", "playlists/\(id)/order", body: ["doc_ids": rows.compactMap { $0.docId }])) }
        catch { let e = error.localizedDescription; await load(.playlist(id)); self.error = "顺序保存失败：\(e)" }
    }
    // 归档：从各份清单和「在读」里收起来（网页版的「已归档」里能找回）
    func archive(_ row: Row, source: Source) async {
        guard let id = row.docId else { return }
        do {
            take(try await API.post(PlaylistsPayload.self, "docs/\(id)/archive", body: ["archived": true]))
            if selection?.id == row.id { selection = nil }
            await load(source); await loadSidebar()
        } catch { self.error = error.localizedDescription }
    }

    // 临时清单转成长期清单：起个名字，里面的文章全部带过去，临时清单清空。回新清单的 id
    func convertTemp(name: String) async -> String? {
        let ids = tempIds
        guard !ids.isEmpty else { return nil }
        do {
            if let t = tempList {
                take(try await API.send(PlaylistsPayload.self, "PATCH", "playlists/\(t.id)", body: ["name": name]))
                let rest = unlisted
                if !rest.isEmpty { take(try await API.post(PlaylistsPayload.self, "playlists/\(t.id)/items", body: ["doc_ids": rest])) }
                return t.id
            }
            let out = try await API.post(PlaylistsPayload.self, "playlists", body: ["name": name, "items": ["doc_ids": ids]])
            take(out)
            return out.playlist?.id ?? playlists.first { $0.name == name }?.id
        } catch { self.error = error.localizedDescription; return nil }
    }
}

// 左栏底部的一句话提示（做成了、没做成）：没有界面对象在手边的地方也能用
@MainActor enum Toast { static func show(_ s: String, error: Bool = false) { Jobs.shared?.notice = s; if error { Jobs.shared?.noticeIsError = true } } }

// 旗标：自己给文献标的颜色（像邮件的小旗子）。存在服务器（GET /flags、PUT /flags/{key}），网页版也看得到
@MainActor
final class Flags: ObservableObject {
    static let all: [(key: String, name: String, color: Color)] = [("red", "红", .red), ("orange", "橙", .orange), ("yellow", "黄", .yellow),
        ("green", "绿", .green), ("blue", "蓝", .blue), ("purple", "紫", .purple), ("gray", "灰", .gray)]
    @Published private(set) var map: [String: String] = [:]
    @Published var error: String?
    // 菜单里的色点：菜单会把普通图标一律画成黑的，所以自己画一张带颜色的小图
    static func dot(_ c: Color) -> Image {
        let img = NSImage(size: NSSize(width: 12, height: 12), flipped: false) { r in
            NSColor(c).setFill(); NSBezierPath(ovalIn: r.insetBy(dx: 1, dy: 1)).fill(); return true
        }
        img.isTemplate = false
        return Image(nsImage: img)
    }
    struct List: Decodable { let flags: [String: String] }
    struct One: Decodable { let key: String }

    // 书库文献按文献记，不在书库里的文档按文档记
    func key(_ r: Row) -> String { r.paperId.map { "paper:\($0)" } ?? "doc:\(r.docId ?? r.id)" }
    func key(of r: Row) -> String? { map[key(r)] }
    func color(_ r: Row) -> Color? { map[key(r)].flatMap { k in Self.all.first { $0.key == k }?.color } }
    func load() async { if let l = try? await API.get(List.self, "flags"), l.flags != map { map = l.flags } }
    // 整批标（A10）：一次请求，回这些篇原来的旗标，用来撤销（A15）
    struct Batch: Decodable { struct Before: Decodable { let flags: [String: String?]?; let ratings: [String: Int?]? }; let changed: Int; let before: Before }
    func setMany(_ rows: [Row], _ k: String?, store: Store) {
        let keys = Array(Set(rows.map { key($0) }))
        Task { [self] in
            do {
                let body: [String: Any] = ["flags": Dictionary(uniqueKeysWithValues: keys.map { ($0, (k ?? NSNull()) as Any) })]
                let r = try await API.post(Batch.self, "marks/batch", body: body)
                await load()
                let name = Self.all.first { $0.key == k }?.name
                let label = "\(keys.count) 篇" + (name.map { "标为\($0)色旗标" } ?? "移除旗标")
                Toast.show("已将 " + label)
                let before = r.before.flags ?? [:]
                store.undoStep = r.changed == 0 ? nil : Store.UndoStep(label: label) { [weak self] in
                    let back: [String: Any] = ["flags": before.mapValues { ($0 ?? NSNull()) as Any }]
                    _ = try? await API.post(Batch.self, "marks/batch", body: back)
                    await self?.load()
                }
            } catch { Toast.show("旗标保存失败：\(error.localizedDescription)", error: true) }
        }
    }
    // 画面先变，再告诉服务器；服务器没收下就改回去
    func set(_ r: Row, _ k: String?) {
        let key = key(r), old = map[key]
        if let k { map[key] = k } else { map.removeValue(forKey: key) }
        Task {
            do { _ = try await API.send(One.self, "PUT", "flags/\(key)", body: ["color": k ?? NSNull()]) }
            catch { if let old { map[key] = old } else { map.removeValue(forKey: key) }; self.error = "旗标保存失败：\(error.localizedDescription)"; Toast.show(self.error ?? "") }
        }
    }
}

// 等级：给文献标的重要程度，三级（1 相关、2 重要、3 核心），和旗标分开。存在服务器（GET /ratings、PUT /ratings/{key}）
@MainActor
final class Ratings: ObservableObject {
    static let names = ["", "相关", "重要", "核心"]
    @Published private(set) var map: [String: Int] = [:]
    struct List: Decodable { let ratings: [String: Int] }
    struct One: Decodable { let key: String }
    // 自检（开发用）：READER_RATINGS_LOCAL=1 时只记在本机，不找服务器（服务器的接口还没上线时看界面用）
    private let local = ProcessInfo.processInfo.environment["READER_RATINGS_LOCAL"] != nil

    // 和旗标同一个规矩：书库文献按文献记，不在书库里的文档按文档记
    func key(_ r: Row) -> String { r.paperId.map { "paper:\($0)" } ?? "doc:\(r.docId ?? r.id)" }
    func level(_ r: Row) -> Int { map[key(r)] ?? 0 }
    func load() async {
        if local { map = (UserDefaults.standard.dictionary(forKey: "ratingsLocal") as? [String: Int]) ?? [:]; return }
        if let l = try? await API.get(List.self, "ratings"), l.ratings != map { map = l.ratings }
    }
    // 整批定等级（A10），回原来的等级，用来撤销（A15）
    func setMany(_ rows: [Row], _ level: Int, store: Store) {
        let keys = Array(Set(rows.map { key($0) }))
        Task { [self] in
            do {
                let body: [String: Any] = ["ratings": Dictionary(uniqueKeysWithValues: keys.map { ($0, (level > 0 ? level : NSNull()) as Any) })]
                let r = try await API.post(Flags.Batch.self, "marks/batch", body: body)
                await load()
                let label = "\(keys.count) 篇" + (level > 0 ? "定为「\(Self.names[level])」" : "清除等级")
                Toast.show("已将 " + label)
                let before = r.before.ratings ?? [:]
                store.undoStep = r.changed == 0 ? nil : Store.UndoStep(label: label) { [weak self] in
                    let back: [String: Any] = ["ratings": before.mapValues { ($0 ?? NSNull()) as Any }]
                    _ = try? await API.post(Flags.Batch.self, "marks/batch", body: back)
                    await self?.load()
                }
            } catch { Toast.show("等级保存失败：\(error.localizedDescription)", error: true) }
        }
    }
    // 画面先变，再告诉服务器；服务器没收下就改回去
    func set(_ r: Row, _ level: Int) {
        let key = key(r), old = map[key]
        guard (old ?? 0) != level else { return }
        if level > 0 { map[key] = level } else { map.removeValue(forKey: key) }
        if local { UserDefaults.standard.set(map, forKey: "ratingsLocal"); return }
        Task {
            do { _ = try await API.send(One.self, "PUT", "ratings/\(key)", body: ["level": level > 0 ? level : NSNull()]) }
            catch { if let old { map[key] = old } else { map.removeValue(forKey: key) }; Toast.show("等级保存失败：\(error.localizedDescription)", error: true) }
        }
    }
}

// 阅读页题名下面的三个小点：点第几个就是第几级，再点同一个就取消
struct RatingDots: View {
    @EnvironmentObject var ratings: Ratings
    let row: Row
    var body: some View {
        let level = ratings.level(row)
        HStack(spacing: 0) {
            ForEach(1...3, id: \.self) { n in
                Button { ratings.set(row, n == level ? 0 : n) } label: {
                    Circle().fill(n <= level ? Color.secondary : .clear)
                        .overlay { Circle().strokeBorder(Color.secondary.opacity(n <= level ? 0 : 0.55), lineWidth: 1.1) }
                        .frame(width: 7, height: 7).padding(.horizontal, 2.5).padding(.vertical, 5).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help(Ratings.names[n])
            }
        }
        .accessibilityElement(children: .contain).accessibilityLabel("等级")
    }
}

// ----- 阅读稿（Markdown）→ 块 -----
enum Draft {
    static func isCJK(_ s: String) -> Bool {
        var cjk = 0, latin = 0
        for u in s.unicodeScalars {
            if (0x3400...0x9FFF).contains(u.value) { cjk += 1 } else if u.properties.isAlphabetic { latin += 1 }
        }
        return cjk > 0 && Double(cjk) >= Double(cjk + latin) * 0.3
    }

    // 正则只编一次（写在循环里每次都要重新编，一篇几百块就是上百毫秒）
    nonisolated(unsafe) private static let footRe = #/^\[\^([^\]]+)\]:\s*/#
    nonisolated(unsafe) private static let imageRe = #/^!\[([^\]]*)\]\(([^)\s]+)/#
    /// `index` 是切法与标准序号（引文落在哪个标准块要用它）；`owner` 是标准序号 → 含它的那一块的 b（高亮、笔记按它归到块上）
    static func parse(_ md: String) -> (title: String, titleZh: String?, blocks: [Block], total: Int, index: DraftChunks, owner: [Int: Int]) {
        let index = DraftChunks(md)
        var title = "", titleZh: String? = nil
        var blocks: [Block] = []
        var page: Int? = nil, pendingPage: Int? = nil
        var pendingEn: String? = nil
        var n = 0
        var pendingSpan = 0..<0
        var ended = false          // 过了参考文献：正文不再收，只收脚注
        var foots: [(label: String, text: String, span: Range<Int>)] = []
        func flushEn() {
            if let en = pendingEn { blocks.append(Block(id: n, kind: .para, text: en, other: nil, page: pendingPage, span: pendingSpan)); n += 1; pendingPage = nil }
            pendingEn = nil
        }
        // 块由内核切（文件头已去掉，空的不算）
        for c in index.chunks {
            let s = c.text, span = c.blocks
            if c.comment {
                if let m = s.range(of: #"p:(\d+)"#, options: .regularExpression), let v = Int(s[m].dropFirst(2)), v != page { page = v; pendingPage = v }
                continue
            }
            if s.hasPrefix("[^"), let m = s.firstMatch(of: footRe) {
                foots.append((String(m.1), String(s[m.range.upperBound...]).replacingOccurrences(of: "\n", with: " "), span))
                continue
            }
            if ended { continue }
            if s.hasPrefix("!["), let m = s.firstMatch(of: imageRe) {
                flushEn()
                blocks.append(Block(id: n, kind: .image, text: String(m.1), other: String(m.2), page: pendingPage, span: span)); n += 1; pendingPage = nil
                continue
            }
            if s.hasPrefix("|") {
                flushEn()
                blocks.append(Block(id: n, kind: .table, text: s, other: nil, page: pendingPage, span: span)); n += 1; pendingPage = nil
                continue
            }
            if s.hasPrefix("#") {
                flushEn()
                let level = s.prefix(while: { $0 == "#" }).count
                let parts = s.dropFirst(level).trimmingCharacters(in: .whitespaces).components(separatedBy: "｜")
                if level == 1 && title.isEmpty {
                    title = parts[0]; titleZh = parts.count > 1 ? parts[1] : nil
                    continue
                }
                if parts[0].range(of: #"^(references?|参考文献|notes)$"#, options: [.regularExpression, .caseInsensitive]) != nil { ended = true; continue }
                blocks.append(Block(id: n, kind: .heading(level), text: parts.count > 1 ? parts[1] : parts[0], other: parts.count > 1 ? parts[0] : nil, page: pendingPage, span: span))
                n += 1; pendingPage = nil
                continue
            }
            let text = s.replacingOccurrences(of: "\n", with: " ")
            if isCJK(text), let en = pendingEn {
                blocks.append(Block(id: n, kind: .pair, text: en, other: text, page: pendingPage, span: span, enSpan: pendingSpan)); n += 1; pendingPage = nil
                pendingEn = nil
            } else if isCJK(text) {
                blocks.append(Block(id: n, kind: .para, text: text, other: nil, page: pendingPage, span: span)); n += 1; pendingPage = nil
            } else {
                flushEn()
                pendingEn = text; pendingSpan = span
            }
        }
        flushEn()
        // 第一个章节标题之前的短块（作者、单位、通讯地址）和题录区重复：不显示；摘要这样的长段留着
        if let first = blocks.firstIndex(where: { if case .heading = $0.kind { return true } else { return false } }) {
            blocks = blocks.enumerated().filter { i, b in i >= first || (b.kind == .para || b.kind == .pair) && b.text.count > 220 }.map { $0.element }
        }
        if !foots.isEmpty {
            // 「注释」这个标题是界面加的，不含标准序号
            blocks.append(Block(id: n, kind: .heading(2), text: "注释", other: nil, page: nil, span: foots[0].span.lowerBound..<foots[0].span.lowerBound)); n += 1
            for f in foots { blocks.append(Block(id: n, kind: .footnote, text: f.text, other: f.label, page: nil, span: f.span)); n += 1 }
        }
        var owner: [Int: Int] = [:]
        for b in blocks { for i in b.span { owner[i] = b.b }; for i in b.enSpan ?? 0..<0 { owner[i] = b.b } }
        return (title, titleZh, blocks, max(1, index.total), index, owner)
    }
    /// 标准序号 n 落在哪一块：含它的那一块；没有（例如那一块没显示）就取正文里它前面最近的一块
    static func block(at n: Int, in blocks: [Block]) -> Block? {
        blocks.first { $0.isAt(n) } ?? blocks.last { $0.kind != .footnote && !$0.span.isEmpty && $0.firstB <= n }
    }
}
