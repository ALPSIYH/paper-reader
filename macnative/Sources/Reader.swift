import SwiftUI
import PDFKit

// Keep pending writes alive across reader replacement. Only the last write
// for a particular document can remove its draft. Never auto-apply a draft
// on top of a newer revision received from another device.
@MainActor enum PDFAnnotationDrafts {
    final class Draft {
        let title: String
        let marks: [PDFMark]
        var task: Task<Void, Never>?
        init(title: String, marks: [PDFMark]) { self.title = title; self.marks = marks }
    }
    private(set) static var pending: [String: Draft] = [:]
    static func keep(_ draft: Draft, for path: String) { pending[path] = draft }
    static func finish(_ draft: Draft, for path: String) {
        if pending[path] === draft { pending[path] = nil }
    }
}

enum PDFAnnotationAccess: Equatable {
    case alternate, loading, unavailable, ready

    static func resolve(isDefault: Bool, loaded: Bool, failed: Bool, linking: Bool) -> Self {
        guard isDefault else { return .alternate }
        if linking { return .loading }
        if failed { return .unavailable }
        return loaded ? .ready : .loading
    }
    static func canSwitch(saving: Int, unsaved: Bool) -> Bool {
        saving == 0 && !unsaved
    }
}

enum ReaderMode: String, CaseIterable, Identifiable {
    case text = "文本", pdf = "PDF", digest = "速读"
    var id: String { rawValue }
    var key: String { self == .text ? "text" : self == .pdf ? "pdf" : "digest" }
}

enum SideTab: String, CaseIterable, Identifiable {
    case meta = "题录", toc = "目录", notes = "笔记", ask = "问 AI"
    var id: String { rawValue }
}

// 菜单栏要用到的阅读页状态
struct ReaderActions {
    let canSkip: Bool
    let canScope: Bool
    let skip: Binding<Bool>
    let highlightTop: () -> Void
    let markSaying: (Bool) -> Void       // 边听边标（R8）：高亮正在读的这一句；true＝连同上一句
    let speak: () -> Void
    let find: () -> Void
    let noteTop: () -> Void
    let mode: Binding<ReaderMode>
    let side: Binding<Bool>
    let zoom: (Double) -> Void
    let bilingual: Bool
    let lang: Binding<String>
    let inText: Bool                     // 现在是文本视图（对一段的操作才做得了）
    let askTop: () -> Void
    let canMake: (String) -> Bool        // 阅读稿 bilingual／摘要 summary／概览 overview：现在能不能生成
    let hasMade: (String) -> Bool
    let make: (String) -> Void
    let makeAudio: () -> Void            // 朗读语音：没生成完是生成，生成完是整篇重新生成
}
// 菜单栏要看的阅读页状态：只有这些值真的变了，菜单才跟着重算。
// 以前是把一整份动作（里面全是闭包，没法比较是否相同）经「焦点值」交给菜单栏：阅读页每算一次，
// 系统都当它变了，整个应用跟着重算，应用重算又让阅读页再算一次，窗口在前台时会这样连着转上百圈。
struct ReaderState: Equatable {
    let canSkip: Bool, canScope: Bool, bilingual: Bool, inText: Bool
    let mode: ReaderMode
    var side: Bool
    let skip: Bool, lang: String
    let canMake: [String: Bool]
    var redo: [String: String] = [:]     // 菜单栏「重新生成」里各项的标题（做不了的带原因）；没有这一项的不列
    var audio: String? = nil             // 朗读处（播放条的朗读选项、「朗读」菜单）那一项的标题；没有阅读稿时 nil
    var audioBusy = false                // 这篇的朗读语音正在生成
    var audioRedo: String? = nil         // 「重新生成」一组里的朗读语音：生成完才有
}

// Only fields used by menus outside the inspector visibility button. Keeping
// side out prevents a sidebar animation from rebuilding every command menu.
struct ReaderMenuState: Equatable {
    let owner: String
    let canSkip: Bool, canScope: Bool, bilingual: Bool, inText: Bool
    let mode: ReaderMode, skip: Bool, lang: String
    let canMake: [String: Bool]
    let redo: [String: String]
    let audio: String?, audioBusy: Bool, audioRedo: String?
    init(owner: String, state: ReaderState) {
        self.owner = owner
        canSkip = state.canSkip; canScope = state.canScope
        bilingual = state.bilingual; inText = state.inText
        mode = state.mode; skip = state.skip; lang = state.lang
        canMake = state.canMake; redo = state.redo
        audio = state.audio; audioBusy = state.audioBusy; audioRedo = state.audioRedo
    }
}
@MainActor final class ReaderMenuProjection: ObservableObject {
    @Published private(set) var state: ReaderMenuState?
    func update(owner: String, state: ReaderState) {
        let next = ReaderMenuState(owner: owner, state: state)
        guard self.state != next else { return }
        if ReaderPhaseTrace.enabled { ReaderPhaseTrace.mark("hub.menu.publish.begin") }
        self.state = next
        if ReaderPhaseTrace.enabled { ReaderPhaseTrace.mark("hub.menu.publish.end") }
    }
    func clear() { if state != nil { state = nil } }
}
@MainActor final class ReaderInspectorProjection: ObservableObject {
    @Published private(set) var side: Bool?
    func update(_ side: Bool?) {
        guard self.side != side else { return }
        if ReaderPhaseTrace.enabled { ReaderPhaseTrace.mark("hub.side.publish.begin", flag: side) }
        self.side = side
        if ReaderPhaseTrace.enabled { ReaderPhaseTrace.mark("hub.side.publish.end", flag: side) }
    }
}
@MainActor final class ReaderHub: ObservableObject {
    static let shared = ReaderHub()
    let menus = ReaderMenuProjection()
    let inspector = ReaderInspectorProjection()
    @Published private(set) var state: ReaderState?
    private(set) var act: ReaderActions?
    private var owner: String?
    func set(_ id: String, _ s: ReaderState, _ a: ReaderActions) {
        if ReaderPhaseTrace.enabled { ReaderPhaseTrace.mark("hub.set.begin", flag: s.side) }
        defer { if ReaderPhaseTrace.enabled { ReaderPhaseTrace.mark("hub.set.end", flag: s.side) } }
        var s = s
        s.side = a.side.wrappedValue
        owner = id; act = a
        if state != s {
            if ReaderPhaseTrace.enabled { ReaderPhaseTrace.mark("hub.publish.begin", flag: s.side) }
            state = s
            if ReaderPhaseTrace.enabled { ReaderPhaseTrace.mark("hub.publish.end", flag: s.side) }
        }
        menus.update(owner: id, state: s)
        inspector.update(s.side)
    }
    func drop(_ id: String) {
        if owner == id {
            owner = nil; act = nil
            if state != nil { state = nil }
            menus.clear(); inspector.update(nil)
        }
    }
    func updateSide(owner id: String, visible: Bool) {
        guard owner == id, var next = state else { return }
        let current = act?.side.wrappedValue ?? visible
        guard next.side != current else { return }
        next.side = current
        state = next
        inspector.update(current)
    }
}

// Keep one title per entry. The source heading and secondary state stay
// available on hover and through VoiceOver without adding rows to the outline.
private struct OutlineLine: View {
    let title: String
    var alternate: String? = nil
    var depth = 0
    let current: Bool
    var page: Int? = nil
    var heard = false
    var folded = false
    var part: String? = nil

    private var details: String {
        let elements: [String?] = [title, alternate != title ? alternate : nil, part != title ? part : nil,
                                   page.map { "第 \($0) 页" }, heard ? "已朗读" : nil, folded ? "已收起" : nil]
        return elements.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
    }
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: Typo.clean(title.isEmpty ? alternate ?? "" : title))
                .font(.system(size: depth == 0 ? 13 : 12.5, weight: current ? .semibold : depth == 0 ? .medium : .regular))
                .foregroundStyle(current ? LibraryStyle.accent : depth == 0 ? Color.primary : Color.secondary)
                .lineSpacing(2).lineLimit(2).multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if heard { Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(LibraryStyle.accent) }
            if folded { Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary) }
            if let page { Text("\(page)").font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary).fixedSize() }
        }
        .padding(.leading, 12 + CGFloat(depth) * 14).padding(.trailing, 10).padding(.vertical, 7)
        .background(current ? LibraryStyle.accent.opacity(0.10) : .clear, in: RoundedRectangle(cornerRadius: 7))
        .overlay(alignment: .leading) {
            if current { Capsule().fill(LibraryStyle.accent).frame(width: 3, height: 16) }
        }
        .padding(.horizontal, 9).contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(details)
        .accessibilityAddTraits(current ? .isSelected : [])
        .help(details)
    }
}

struct ReaderView: View {
    @EnvironmentObject var store: Store
    @EnvironmentObject var player: Player
    @EnvironmentObject var jobs: Jobs
    let row: Row
    // 生成与重新生成：东西显示在哪里，入口就在哪里（没有时在空白页正中，有了在那一页的末尾），确认框只有这一处
    @State private var work: Work?
    @State private var prices: PrefsBox.P?
    @State private var makeAsk: String?         // 正在确认要生成的是哪一种
    @State private var showLook = false         // 外观面板开着
    @State private var pdfInfo: DocInfo.PDFInfo?   // 这篇记不记着原 PDF、能不能按文档重新转换
    @State private var detailHasPDF: Bool?       // 侧栏摘要可未知；完整详情到达后，不再沿用列表的默认 false。
    @State private var linkingPending = false
    @State private var linkingRetrying = false
    @State private var linkingRetryTask: Task<Void, Never>?
    @State private var redoPDF: String?         // 这篇正在重新转换的那份 PDF（结束后重读正文）
    @State private var busyOverview = false
    @State private var docJob: Digest.Job?           // 不在书库里的文档：摘要生成的进度
    @State private var heardSaved: Set<Int> = []     // 服务器记的听过的区块（没在朗读这篇时目录用它）
    @State private var showChecks = false
    @State private var fixing: Fix?                  // 正在改的那一段译文
    // 三种视图各有自己的「现在在哪」：文本是画面上的块，PDF 是页，速读是节
    @State private var digestJump: String?           // 要卷到的速读的节
    @State private var digestPage: DigestPage?       // 速读页排好的内容（加载时在后台排一次）
    @State private var spot = DigestSpot()           // 速读页现在在哪一节：不经过这里的重画
    @State private var pdfQuery = ""                 // 在 PDF 里查找的字
    @State private var pdfHits = 0
    @State private var digestHits: [String] = []     // 速读里命中的节
    @State private var pdfZoom = 0                   // PDF 放大缩小的次数（正负）
    @State private var followedPage: Int?
    @State private var pdfNonce = 0
    @State private var pdfAt: Int?                   // PDF 翻到了第几页
    @State private var pdfPosition = PDFViewportPosition()
    @State private var textAt: Int?                  // 离开文本视图时画面最上面的块（回来时接着）
    @State private var textPosition = ReaderBlockPosition()
    @State private var digestPosition = ReaderBlockPosition()
    @State private var armed = false                 // 朗读模式开着（播放条在），但还没有开始读
    @State private var times = Times()               // 最近一次自己卷、人卷的时刻（不引起重画）
    @State private var quietUntil = Date.distantPast // 刚切回文本、还没卷到位：先不上报位置
    @State private var marksLoaded = false
    @State private var marksLoadFailed = false
    @State private var marksConflict = false
    @State private var marksDraft: PDFAnnotationDrafts.Draft?
    @State private var marksFile = MarkFileVersion()
    @State private var pdfLoading = false
    @State private var checks: [NumCheck] = []       // 数字核对的清单（算一次存着，不在每次重画时算）
    @State private var pdfMarks: [PDFMark] = []      // PDF 上的高亮与批注
    @State private var marksBase: [String: MarkSeen]?   // 开着同步时：载入时各条批注文字的版本，保存时送回
    @State private var marksSent: Set<String> = []      // 载入之后保存过的批注编号
    @State private var marksSaving = 0                  // 正在保存的批注：同步读入要重读批注时等它存完，否则刚存的一条会从画面上消失
    @State private var marksReload = false
    @State private var marksRevision: UInt64 = 0
    @State private var marksTail: Task<Void, Never>?
    @State private var marksSaveFailed = false
    @State private var lastPos = ""                     // 服务器记的上次读到哪里（视图|位置）：同步读入之后它变了，才重新提示
    @State private var markEditing: PDFMark?
    @State private var markNote = ""
    @State private var asker = Asker()          // 只有问 AI 面板观察它，阅读页本身不跟着回答的每个字重画
    @State private var askTarget: Block?        // 专门针对的那一段（右键「问 AI」）
    @State private var askSelection: String?    // 专门针对的那几个字（划选后「就所选的问 AI」）
    @State private var translation: (source: String, result: String?, error: String?)?
    @State private var loaded = false          // 阅读稿读过了（有没有都算）
    @State private var digestLoaded = false
    @State private var mode: ReaderMode = ReaderMode.allCases.first { $0.key == ProcessInfo.processInfo.environment["READER_VIEW"] } ?? .text     // 环境变量只给开发自检用
    @State private var docId: String?
    @State private var audioPct: Double?             // 这篇语音备好的百分比（照现在的声音与朗读设置）
    @State private var speechEpoch = 0               // 换了语音服务商或整理过：重问 audioPct
    @State private var title = ""
    @State private var titleZh: String?
    @State private var blocks: [Block] = []
    @State private var totalBlocks = 1
    @State private var draftIndex: DraftChunks?          // 这篇的切法与标准序号：划选的字落在哪个标准块
    @State private var owners: [Int: Int] = [:]          // 标准序号 → 含它的那一块的 b：存下的高亮、笔记按它归到块上
    @State private var digest: Digest?
    @State private var pdf: PDFDocument?
    // 这篇的几份 PDF（R4）。pdfFile＝现在看的是哪一份，nil＝默认的那份
    @State private var pdfVersions: [PDFVersion] = []
    @State private var pdfFile: String?
    @State private var message: String?
    // Geometry and the single toolbar button observe this preference locally.
    // A visibility toggle must not reconstruct the whole reader/toolbar graph.
    private var showSide: Bool {
        get { UserDefaults.standard.bool(forKey: "showSide") }
        nonmutating set { UserDefaults.standard.set(newValue, forKey: "showSide") }
    }
    @AppStorage("sideTab") private var sideTabRaw = SideTab.meta.rawValue
    @State private var showFind = false
    @State private var resume: DeskResume?     // 普通打开时的「继续阅读」提示
    @State private var deskPDFPage: Int?       // 只在首次加载 PDF 时使用，拿到页数后再验证
    @State private var pdfQuietUntil = Date.distantPast
    @FocusState private var findFocused: Bool
    var sideTab: SideTab { get { SideTab(rawValue: sideTabRaw) ?? .meta } nonmutating set { sideTabRaw = newValue.rawValue } }
    @State private var jump: Int?              // 要卷到的块（Block.id）
    @State private var pdfPage: Int?
    // 现在画面上的块（Block.id）。卷动时变得很勤，放在不触发重画的盒子里；只有「当前章节」变了、
    // 或右栏正显示跟着段落走的内容（笔记、问 AI）时才让画面重算
    final class Times { var jumped = Date.distantPast, scrolled = Date.distantPast }
// 卷到的位置（现在在哪一节、画面最上面是哪一块）：右栏里看它的那一小块自己重画
final class Place: ObservableObject { @Published var heading: Int?; @Published var top: Int? }
struct Watch<C: View>: View {
    @ObservedObject var place: Place
    @ViewBuilder let content: () -> C
    var body: some View { content() }
}
final class Viewport { var ids: Set<Int> = [] }
    @State private var port = Viewport()
    var visible: Set<Int> { port.ids }
    var jumpedAt: Date { get { times.jumped } nonmutating set { times.jumped = newValue } }
    var scrolledAt: Date { get { times.scrolled } nonmutating set { times.scrolled = newValue } }
    @State private var place = Place()               // 卷到了哪里：只有右栏看它，卷动时不重算整页
    @State private var notes: [Note] = []
    @State private var marking = false         // 正在存或取消一处高亮：这期间再按不重复发
    @State private var noteTarget: Block?      // 新笔记附在哪一块
    @State private var noteQuote: String?      // 新笔记引的是划选的哪几个字（没有就引这一段的开头）
    @State private var progress = 0
    @State private var reportTask: Task<Void, Never>?
    @State private var empirical: Set<String> = []   // 实证章节的标题（服务器标的）
    @State private var parts: [String: String] = [:]   // 各节属于哪个部分：标题 → intro／theory／design／results／discussion／other（D2）
    @State private var skipEmpirical = false         // 跳过实证：这些章节收起来，朗读也跳过
    @State private var sectionsLabelled = false      // 这篇标过哪些章节是实证了没有（没标过：第一次打开开关时标，一篇一次）
    @State private var speakLang = "all"             // 朗读语言：all／zh／en
    @State private var bilingual = false
    @State private var scopeBusy = false
    @State private var expanded: Set<Int> = []       // 跳过实证时单独展开的章节
    @State private var find = ""                     // 在正文里找
    @State private var findAt = 0
    @AppStorage("fontSize") private var fontSize = 17.0
    @AppStorage("showEnglish") private var showEnglish = true
    @AppStorage("lineWidth") private var lineWidth = 660.0
    @AppStorage("cjkFont") private var cjkFont = "serif"
    @EnvironmentObject var flags: Flags

    var headings: [Block] { shownBlocks.filter { $0.isHeading } }
    // 每个标题所在的页（标题自己没有页码时，用它前面最近的一个）
    var headingPage: [Int: Int] {
        var out: [Int: Int] = [:], page: Int? = nil
        for b in blocks { if let p = b.page { page = p }; if b.isHeading, let page { out[b.id] = page } }
        return out
    }
    var topBlock: Block? { visible.min().flatMap { id in blocks.first { $0.id == id } } }
    var currentHeading: Int? { place.heading }
    // 画面上第一段正文（菜单栏的高亮、记笔记用它）
    var readingBlock: Block? { visible.sorted().compactMap { id in blocks.first { $0.id == id } }.first { $0.kind == .para || $0.kind == .pair } }
    // 正在朗读的就是这一篇
    var mine: Bool { player.on && player.docId == docId }
    var folding: Bool { skipEmpirical && find.isEmpty && !empirical.isEmpty }

    // 画面上要显示的块：跳过实证时，实证章节只留标题（单独展开的除外）；找字时全部显示
    var shownBlocks: [Block] {
        guard folding else { return blocks }
        var out: [Block] = [], fold: Int? = nil
        for b in blocks {
            if case .heading(let level) = b.kind {
                if let f = fold, level > f { continue }
                fold = empirical.contains(b.rawHeading) && !expanded.contains(b.id) ? level : nil
                out.append(b)
            } else if fold == nil { out.append(b) }
        }
        return out
    }
    var foldedIds: Set<Int> {
        guard folding else { return [] }
        return Set(blocks.filter { $0.isHeading && empirical.contains($0.rawHeading) && !expanded.contains($0.id) }.map { $0.id })
    }
    var foldedSuccessors: [String: String] {
        guard folding else { return [:] }
        let closed = foldedIds
        var current: (id: Int, level: Int)?
        var result: [String: String] = [:]
        for block in blocks {
            if case .heading(let level) = block.kind {
                if let fold = current, level <= fold.level { current = nil }
                if current == nil, closed.contains(block.id) { current = (block.id, level); continue }
            }
            if let fold = current { result[String(block.id)] = String(fold.id) }
        }
        return result
    }
    var highlights: [Int: [String]] {
        var out: [Int: [String]] = [:]
        // 同一段里同样的字只列一次：菜单里一处高亮一项
        for n in notes where n.isHighlight && n.anchor?.moved == nil { if let b = home(n), !(out[b] ?? []).contains(where: { BlockView.squeeze($0) == BlockView.squeeze(n.text) }) { out[b, default: []].append(n.text) } }
        return out
    }
    /// 笔记、高亮落在哪一块（那一块的 b）。锚点记的是标准序号，界面的一块可能含几个
    func home(_ n: Note) -> Int? { n.anchor?.b.flatMap { owners[$0] } }
    /// 要存的锚点用哪个标准序号：引文（划选的字、问 AI 那一段的开头）所在的那个标准块；成对段落先找中文再找英文；都找不到用这一块的
    func stdB(_ b: Block, _ quote: String?) -> Int {
        guard let q = quote, !q.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let index = draftIndex else { return b.b }
        return index.block(of: q, in: b.span) ?? b.enSpan.flatMap { index.block(of: q, in: $0) } ?? b.b
    }
    @State private var matches: [Int] = []
    func findMatches() -> [Int] {
        let q = find.trimmingCharacters(in: .whitespaces)
        guard q.count >= 2 || (q.count == 1 && Draft.isCJK(q)) else { return [] }
        return blocks.filter { $0.text.localizedCaseInsensitiveContains(q) || ($0.other ?? "").localizedCaseInsensitiveContains(q) }.map { $0.id }
    }
    // 这一篇现在是不是读完了（列表里的状态比打开时带进来的新）
    var done: Bool { (store.rows.first { $0.id == row.id }?.state ?? row.state) == "done" }
    var skipBinding: Binding<Bool> { Binding(get: { skipEmpirical }, set: { v in setScope(mode: v ? "skip_empirical" : "all") }) }
    var langBinding: Binding<String> { Binding(get: { speakLang }, set: { v in setScope(lang: v) }) }
    var sideBinding: Binding<Bool> { Binding(get: { showSide }, set: { v in
        if ReaderPhaseTrace.enabled { ReaderPhaseTrace.mark("sidebar.right.binding.begin", flag: v) }
        showSide = v
        if ReaderPhaseTrace.enabled { ReaderPhaseTrace.mark("sidebar.right.binding.end", flag: showSide) }
    }) }
    func zoom(_ d: Double) { if mode == .pdf { pdfZoom += d > 0 ? 1 : -1 } else { fontSize = max(13, min(24, fontSize + d)) } }
    // 听完了的章节（目录上打勾）：这一节里的正文段落都听过。不含标准序号的段落（分隔线、对不上标准切段的代码块碎片）朗读稿里没有，不算
    var heardHeadings: Set<Int> {
        let heard = mine ? player.heard.union(heardSaved) : heardSaved
        guard !heard.isEmpty else { return [] }
        var out: Set<Int> = [], cur: Int? = nil, total = 0, got = 0
        func close() { if let c = cur, total > 0, got == total { out.insert(c) } }
        for b in blocks {
            if b.isHeading { close(); cur = b.id; total = 0; got = 0 }
            else if b.kind == .para || b.kind == .pair, !b.span.isEmpty || !(b.enSpan ?? 0..<0).isEmpty { total += 1; if b.has(heard) { got += 1 } }
        }
        close()
        return out
    }
    // 「加入 PDF」转换时的数字核对：译文里的数字和原文对不上的那几段
    // 一条数字核对：原话、PDF 第几页、那一段的开头、在正文里是哪一块（找得到的话）
    // 一条数字核对：原话、PDF 第几页、那一段的开头、译文里找不到的数字、那一段的原文与译文、在正文里是哪一块
    struct DigestKey: Equatable { let has: Bool; let n: Int; let ov: Bool; let size: Double; let en: Bool; let font: String }
    struct NumCheck: Identifiable, Hashable { let id: String; let page: Int?; let lead: String; let missing: [String]; let en: String?; let zh: String?; let block: Int? }
    @AppStorage("checkedNumbers") private var checkedRaw = ""          // 标过「不用改」的（文档 id + 原话，一行一条）
    var checkedSet: Set<String> { Set(checkedRaw.split(separator: "\n").map(String.init)) }
    var numberChecks: [NumCheck] {
        guard let id = docId, let job = jobs.imports.first(where: { $0.doc_id == id && $0.state == "done" }) else { return [] }
        let done = checkedSet
        // 提示里只有那一段英文的开头：在正文里找以它开头的那一块
        func find(_ lead: String) -> Int? {
            let key = Typo.clean(lead).prefix(28)
            return key.count >= 8 ? blocks.first { Typo.clean($0.text).hasPrefix(key) || Typo.clean($0.other ?? "").hasPrefix(key) }?.id : nil
        }
        if let det = job.checks_detail {
            return det.filter { !done.contains(id + "|" + $0.line) }.map { d in
                let lead = d.lead ?? d.line
                return NumCheck(id: d.line, page: d.page, lead: lead, missing: d.missing ?? [], en: d.en, zh: d.zh, block: find(lead))
            }
        }
        return (job.checks ?? []).compactMap { raw in        // 服务器还没更新时：只有原话
            if done.contains(id + "|" + raw) { return nil }
            let m = raw.firstMatch(of: #/^第 (\d+) [页頁]「(.+?)…?」/#)
            let lead = m.map { String($0.2) } ?? raw
            return NumCheck(id: raw, page: m.flatMap { Int($0.1) }, lead: lead, missing: [], en: nil, zh: nil, block: find(lead))
        }
    }
    // 题录下面的那一行提醒和它点开的清单。每一条都能走完：看是哪几个数字、去那一段、去 PDF 那一页对原文、把译文改对；
    // 改对了这一条自己消失。「不用改」只留给误报（比如混进正文的页码）
    var checksNotice: AnyView? {
        let list = checks
        guard !list.isEmpty else { return nil }
        return AnyView(
            Button { showChecks = true } label: {
                Label("\(list.count) 处数字与原文不符", systemImage: "exclamationmark.triangle").font(.system(size: 12))
            }
            .buttonStyle(.plain).foregroundStyle(.orange)
            .popover(isPresented: $showChecks, arrowEdge: .bottom) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        ForEach(list) { c in checkRow(c) }
                    }
                    .padding(16)
                }
                .frame(width: 440).frame(maxHeight: 460)
            }
        )
    }
    @ViewBuilder func checkRow(_ c: NumCheck) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(Typo.mix(c.lead + "…", size: 12.5)).font(.reading(12.5)).fixedSize(horizontal: false, vertical: true)
            if !c.missing.isEmpty {
                Text("译文中未找到：" + c.missing.joined(separator: "、")).font(.system(size: 12)).foregroundStyle(.orange).textSelection(.enabled)
            }
            HStack(spacing: 12) {
                if let en = c.en, let zh = c.zh { Button("修改译文…") { showChecks = false; fixing = Fix(old: zh, source: en, missing: c.missing, block: c.block)} }
                if let b = c.block { Button("跳转到本段") { showChecks = false; mode = .text; jump = b } }
                if let p = c.page, hasPDF { Button("跳转到 PDF 第 \(p) 页") { showChecks = false; goPDF(p); mode = .pdf } }
                Spacer()
                Button("无需修改") { markChecked(c) }
            }
            .buttonStyle(.link).font(.system(size: 12))
        }
    }
    // 改一段译文：写回阅读稿（服务器先留备份），然后重读这一篇，回到那一段
    struct Fix: Identifiable { let id = UUID(); let old: String; let source: String?; let missing: [String]; let block: Int? }
    func saveFix(_ f: Fix, _ text: String) async {
        guard let id = docId else { return }
        struct Ack: Decodable { let changed: Bool? }
        do {
            _ = try await API.post(Ack.self, "docs/\(id)/paragraph", body: ["old": f.old, "text": text])
            let at = f.block ?? visible.min()
            await load(); await jobs.refresh()
            if let at { mode = .text; jump = at }
            Toast.show("译文已修改")
        } catch { Toast.show("译文修改失败：\(error.localizedDescription)", error: true) }
    }
    func markChecked(_ c: NumCheck) {
        guard let id = docId else { return }
        checkedRaw = (checkedSet.union([id + "|" + c.id])).sorted().joined(separator: "\n")
    }
    // 占位页自己会显示 message；有正文、PDF、摘要在画面上时用错误条
    // 没有标出实证章节的文献没东西可跳（已经开着的要能关掉）
    // 开关能不能用：还没标过的可以点（点了才去标）；标过而一个实证章节都没有的，没东西可跳
    var hasEmpirical: Bool { !empirical.isEmpty || skipEmpirical || (!sectionsLabelled && blocks.contains { $0.isHeading }) }
    // 每个标题：原样的文字、层级、这一节开头约 300 字（给服务器判断哪些是实证章节用）
    static let partNames: [(key: String, name: String)] = [("intro", "引言"), ("theory", "理论与文献"), ("design", "研究设计与数据"), ("results", "结果"), ("discussion", "讨论与结论"), ("other", "其他")]
    static func partName(_ k: String?) -> String? { partNames.first { $0.key == k }?.name }
    static func partMap(_ s: DocInfo.Sections?) -> [String: String] {
        guard let h = s?.headings, let p = s?.parts, h.count == p.count else { return [:] }
        return Dictionary(zip(h, p), uniquingKeysWith: { a, _ in a })
    }
    // 目录里显示的部分：只在这一节的部分和上一节不同时写出来，免得每行都是同一个词
    var partShown: [Int: String] {
        var out: [Int: String] = [:], last: String?
        for h in blocks where h.isHeading {
            guard let p = parts[h.rawHeading] else { continue }
            if p != last, let n = Self.partName(p) { out[h.id] = n }
            last = p
        }
        return out
    }
    // 改一节属于哪个部分（D3）：子节跟着改；正开着「跳过实证」就把朗读范围一起换掉
    func setPart(_ h: Block, _ part: String) {
        guard let id = docId else { return }
        Task {
            struct Out: Decodable { let sections: DocInfo.Sections? }
            do {
                let r = try await API.post(Out.self, "docs/\(id)/sections/part", body: ["heading": h.rawHeading, "part": part])
                let before = empirical
                empirical = Set(r.sections?.empirical ?? []); parts = Self.partMap(r.sections)
                if skipEmpirical, empirical != before { setScope(mode: "skip_empirical") }
            } catch { message = "修改失败：\(error.localizedDescription)" }
        }
    }
    // 刚生成完阅读稿：顺带把各节分好部分（D2）。一篇一次，要调用一次模型；失败不提示，第一次打开「跳过实证」时会再标
    func labelPartsIfNew() async {
        guard let id = docId, !sectionsLabelled else { return }
        let heads = sectionStarts
        guard heads.count >= 2 else { return }
        struct Labelled: Decodable { let sections: DocInfo.Sections? }
        guard let r = try? await API.post(Labelled.self, "docs/\(id)/sections", body: ["headings": heads]), docId == id else { return }
        empirical = Set(r.sections?.empirical ?? []); parts = Self.partMap(r.sections); sectionsLabelled = r.sections != nil
    }
    var sectionStarts: [[String: Any]] {
        var out: [[String: Any]] = []
        for (i, b) in blocks.enumerated() {
            guard case .heading(let level) = b.kind else { continue }
            var t = ""
            for x in blocks[(i + 1)...] {
                if x.isHeading || t.count >= 300 { break }
                if !x.text.isEmpty { t += (t.isEmpty ? "" : " ") + x.text }
            }
            out.append(["text": b.rawHeading, "level": level, "start": String(t.prefix(300))])
        }
        return Array(out.prefix(400))
    }
    var showsBanner: Bool {
        switch mode {
        case .text: return !blocks.isEmpty
        case .pdf: return pdf != nil
        case .digest: return digest?.summary?.chapters?.isEmpty == false
        }
    }
    func goPDF(_ p: Int) { pdfPage = p; pdfNonce += 1 }
    // 有两份以上不同的 PDF 时，PDF 页右上角出一个切换的菜单（R4）
    @ViewBuilder var pdfVersionMenu: some View {
        if pdfVersions.count > 1 {
            Menu {
                ForEach(pdfVersions) { v in
                    Button { showPDF(v) } label: {
                        let on = pdfFile.map { $0 == v.name } ?? (v.current == true)
                        Text((on ? "✓ " : "　") + v.line)
                    }
                }
            } label: { Text("PDF 版本（\(pdfVersions.count)）").font(.system(size: 11)) }
            .menuStyle(.borderlessButton).fixedSize()
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(.regularMaterial, in: Capsule())
            .padding(.top, 8).padding(.trailing, 18)
            .disabled(!canSwitchPDF)
            .help(!canSwitchPDF ? "请先等待批注保存完成或处理未保存的修改" : "阅读稿与高亮对应默认版本")
        }
    }
    func showPDF(_ v: PDFVersion) {
        let want: String? = v.current == true ? nil : v.name
        guard want != pdfFile, canSwitchPDF else { return }
        marksRevision &+= 1
        marksLoadFailed = false
        marksConflict = false
        marksReload = false
        pdfFile = want; pdf = nil; pdfMarks = []; marksLoaded = false; marksBase = nil; marksSent = []
        Task { await loadMode() }
    }
    // 切视图：记下离开时的位置，回来接着
    var jumpKey: String {
        let p = store.pageJump.map { "\($0.paper)#\($0.page)" } ?? ""
        let n = store.noteJump.map { "\($0.doc)#\($0.b)" } ?? ""
        return p + "|" + n
    }
    private var hasExplicitJump: Bool { store.pageJump != nil || store.noteJump != nil }
    func followJumps() async {
        await followNoteJump()
        guard let j = store.pageJump, j.paper == row.paperId else { return }
        // 跳完再清：先清的话这个任务的标识变了，会在等 PDF 的时候被取消，页就没跳
        mode = .pdf
        for _ in 0..<40 where pdf == nil { try? await Task.sleep(for: .milliseconds(150)); if Task.isCancelled { return } }
        goPDF(j.page)
        store.pageJump = nil
    }
    func followNoteJump() async {
        guard let j = store.noteJump, j.doc == row.docId else { return }
        for _ in 0..<40 where blocks.isEmpty { try? await Task.sleep(for: .milliseconds(150)); if Task.isCancelled { return } }
        guard !Task.isCancelled, let current = store.noteJump, current.doc == j.doc, current.b == j.b else { return }
        store.noteJump = nil
        if let blk = Draft.block(at: j.b, in: blocks) {
            resume = nil
            reportTask?.cancel()
            quietUntil = Date().addingTimeInterval(0.8)
            mode = .text
            revealTextBlock(blk.id)
        }
    }

    private func revealTextBlock(_ id: Int) {
        // Open enclosing sections locally. The saved reading mode and audio
        // script are unchanged. A nested folded heading may need another pass.
        var visited = Set<Int>()
        while let key = foldedSuccessors[String(id)], let parent = Int(key), visited.insert(parent).inserted {
            expanded.insert(parent)
        }
        jump = id
    }
    func modeChanged(_ old: ReaderMode, _ new: ReaderMode) {
        if old == ReaderMode.text, let top = visible.min() { textAt = top }
        if old == ReaderMode.pdf, let p = pdfAt { pdfPage = p }
        // 专门选定的段落、划选的字、翻译卡片都属于离开的那个视图
        askTarget = nil; askSelection = nil; noteTarget = nil; noteQuote = nil; translation = nil
        if new == ReaderMode.text {
            quietUntil = Date().addingTimeInterval(0.8)
            // 正在朗读这一篇：回到文本就落在正在读的那一段；否则回到离开时的位置
            if jump == nil {
                if mine, let r = player.range, let blk = shownBlocks.first(where: { $0.within(r) }) { jump = blk.id }
                else if !textPosition.contains(docId ?? row.id), let t = textAt { jump = t }
            }
        }
        if new == ReaderMode.digest, digestJump == nil, !digestPosition.contains(row.id + ":digest"), let d = spot.at { digestJump = d }
        if showFind { runFind() }
    }
    // 画面上的块变了（卷动）
    func seen(_ v: Set<Int>) {
        port.ids = v
        let top = v.min()
        let h = top.flatMap { t in headings.last { $0.id <= t }?.id }
        if h != place.heading { place.heading = h }
        if showSide, sideTab != .toc, place.top != top { place.top = top }
        if Date() > jumpedAt.addingTimeInterval(0.6) { scrolledAt = Date() }
        if resume != nil, let top, top > (shownBlocks.first?.id ?? 0) + 3 { withAnimation { resume = nil } }
        // 上次的位置还没用掉（刚打开、停在开头）：先不上报，免得把「上次读到哪里」改写成开头
        if resume != nil { return }
        guard mode == .text, Date() > quietUntil, let top, let blk = blocks.first(where: { $0.id == top }) else { return }
        report(view: "text", pos: blk.b, total: totalBlocks)
    }
    var subtitle: String { progress > 0 ? "已读 \(progress)%" : "" }

    // Use the hydrated catalogue identity. A placeholder, failed load or
    // in-flight document switch should never accrue reading time.
    private var clockRow: Row? {
        guard let current = store.selection, current.id == row.id else { return nil }
        switch mode {
        case .text: guard !blocks.isEmpty, !noDraft else { return nil }
        case .pdf: guard let pdf, pdf.pageCount > 0 else { return nil }
        case .digest: guard digest?.summary?.chapters?.isEmpty == false, digestPage != nil else { return nil }
        }
        return current
    }

    // 画面本身（正文、右栏、顶栏）；动作、对话框、各种监听在 body 里另接（一整条链太长，编译器查不动）
    @ViewBuilder var stage: some View {
      ReaderStageLayout(ownerID: row.id) {
        HStack(spacing: 0) {
            Group {
                switch mode {
                case .text:
                    // 还没有阅读稿（服务器给的只是一句占位的话）：和速读页没有摘要时同一个样子
                    if blocks.isEmpty || noDraft { placeholder(loaded ? "暂无阅读稿" : nil, make: "bilingual") }
                    else {
                        TextReader(notice: checksNotice, noticeRevision: checks.hashValue,
                                   flagged: Set(checks.compactMap { $0.block }),
                                   title: title, titleZh: titleZh, row: row, docId: docId, blocks: shownBlocks,
                                   notedBlocks: Set(notes.filter { !$0.isHighlight }.compactMap { home($0) }),
                                   highlights: highlights, query: matches.isEmpty ? "" : find.trimmingCharacters(in: .whitespaces),
                                   empirical: skipEmpirical ? empirical : [], folded: foldedIds, anchorSuccessors: foldedSuccessors,
                                   position: textPosition, jump: $jump, onVisible: { seen($0) },
                                   openPage: { p in goPDF(p); mode = .pdf },
                                   addNote: { b in noteTarget = b; noteQuote = nil; sideTab = .notes; showSide = true },
                                   speaking: player.docId == docId ? player.range : nil, sentence: player.docId == docId ? player.sentence : nil, speak: { b in speak(from: b) }, speakSentence: { b, s in speak(from: b, sentence: s) },
                                   askAbout: { b in askTarget = b; askSelection = nil; sideTab = .ask; showSide = true },
                                   onSelection: { what, b, text in onSelection(what, b, text) },
                                   toggleHighlight: { b in Task { await toggleHighlight(b) } },
                                   removeHighlight: { b, t in Task { for n in notes where n.isHighlight && home(n) == b.b && n.text == t { await removeNote(n) } } },
                                   editText: { b in
                                       let zh = b.kind == .pair ? (b.other ?? "") : b.text
                                       fixing = Fix(old: zh, source: b.kind == .pair ? b.text : nil, missing: [], block: b.id)
                                   },
                                   toggleFold: { b in if expanded.contains(b.id) { expanded.remove(b.id) } else { expanded.insert(b.id) } })
                    }
                case .pdf:
                    ZStack {
                    if let pdf { PDFReader(document: pdf, page: pdfPage, nonce: pdfNonce, position: pdfPosition, onAt: { pdfAt = $0 }, query: pdfQuery, findIndex: findAt, onFound: { pdfHits = $0 }, zoomStep: pdfZoom, marks: pdfMarks, allowsAnnotations: canEditPDFMarks,
                                           addMarks: { new in
                                               guard canEditPDFMarks else { return }
                                               // 同一页上矩形一样的已经有了（同一段字又划了一次）：不叠第二条
                                               let add = new.filter { m in !pdfMarks.contains { $0.page == m.page && PDFMark.same($0.rects, m.rects) } }
                                               if add.isEmpty { message = "此处已高亮"; return }
                                               pdfMarks += add; savePDFMarks() },
                                           editNote: { id in if canEditPDFMarks, let m = pdfMarks.first(where: { $0.id == id }) { markNote = m.note; markEditing = m } },
                                           deleteMark: { id in
                                               guard canEditPDFMarks else { return }
                                               // 同一选区可以有来自不同设备的不同笔记，只删除点中的那一条。
                                               pdfMarks.removeAll { $0.id == id }
                                               savePDFMarks() }) { page, total in if resume == nil, Date() > pdfQuietUntil { report(view: "pdf", pos: page, total: total) } } }
                    else { placeholder(hasPDF ? nil : "暂无 PDF") }
                    }
                    .overlay(alignment: .topTrailing) { pdfVersionMenu }
                case .digest:
                    if let digest, let ch = digest.summary?.chapters, !ch.isEmpty, let dp = digestPage { DigestReader(row: row, page: dp, spot: spot, position: digestPosition, jump: $digestJump, openPage: { p in goPDF(p); mode = .pdf },
                                     overviewPrompt: digest.summary?.overview == nil && canMake("overview") ? AnyView(HStack(spacing: 10) {
                                                                                  makeControl("overview", prominent: true)
                                     }) : nil, overviewPromptRevision: busyOverview ? 1 : 0,
                                     footer: nil) }
                    else { placeholder(digestLoaded ? "暂无速读稿" : nil, make: "summary") }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background { DeskClock(row: clockRow).id(mode).allowsHitTesting(false).accessibilityHidden(true) }
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    if linkingPending { linkingBanner }
                    if mode == .pdf, pdf != nil { annotationNotice }
                    if showFind { findBar }
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if let t = translation { TranslationCard(source: t.source, result: t.result, error: t.error) { translation = nil }.padding(.bottom, mine || armed ? 60 : 0) }
            }
            // 正在生成：进度和取消在阅读区顶上固定的一条里，不跟着文章走
            .overlay(alignment: .top) {
                if let k = ["bilingual", "summary", "overview"].first(where: { making($0) }) {
                    makeControl(k, prominent: true).padding(.horizontal, 14).padding(.vertical, 7)
                        .glassEffect(.regular, in: Capsule()).padding(.top, 10)
                }
            }
            // 正文底部：朗读时是播放条；没在朗读、上次读到过后面，是「回到上次读到的地方」
            .overlay(alignment: .bottom) {
                if mine || armed {
                    PlayBar(idle: !mine, begin: { speak(from: nil) }, bilingual: mine && bilingual, lang: langBinding, skip: mine ? skipBinding : .constant(false), busy: scopeBusy, canSkip: mine && hasEmpirical)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else if let r = resume, mode == .text {
                    HStack(spacing: 8) {
                        Button {
                            switch r { case .text(let id): jump = id; case .pdf(let p): pdfPage = p; mode = .pdf }
                            resume = nil
                        } label: {
                            Label({ if case .pdf(let p) = r { return "继续阅读 · PDF 第 \(p) 页" }; return "继续阅读" + (progress > 0 ? " · \(progress)%" : "") }(), systemImage: "bookmark")
                                .font(.system(size: 12))
                        }
                        .buttonStyle(.plain)
                        Button { resume = nil } label: { Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).frame(width: 16, height: 20).contentShape(Rectangle()) }
                            .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("关闭继续阅读提示")
                    }
                    .padding(.horizontal, 14).frame(height: 30)
                    .glassEffect(.regular, in: Capsule())
                    .padding(.bottom, 18)
                    .transition(.opacity)
                }
            }
        }
        .background(LibraryStyle.paper)
      } inspector: { sidePanel }
        .onChange(of: find) { _, _ in runFind() }
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("视图", selection: $mode) { ForEach(ReaderMode.allCases) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.segmented)
            }
            // 顶栏从左到右，一个按钮只管一件事，不藏第二层：
            //   专心读｜文本／PDF／速读｜朗读｜外观、查找｜这篇文献 …… 右栏
            // 和朗读有关的设定（语速、声音、朗读语言、跳过实证）都在正文下面的播放条上，顶栏只有开始／结束这一个喇叭
            ToolbarItem {
                Toggle(isOn: Binding(get: { mine || armed }, set: { on in if on { armed = true } else { armed = false; if mine { player.stop() } } })) {
                    Label(mine || armed ? "结束朗读" : "朗读", systemImage: mine || armed ? "speaker.wave.2.fill" : "speaker.wave.2")
                }
                .toggleStyle(.button)
                .disabled(!mine && !armed && (docId == nil || blocks.isEmpty || noDraft || mode == .digest))
                .help(mine || armed ? "结束朗读" : "朗读（⇧⌘P）")
            }
            ToolbarSpacer(.fixed)
            // 外观和查找都只作用于正文，放在一起
            ToolbarItemGroup {
                // 外观：点开是一块不会自己收起的小面板（菜单点一下就收，没法一边看正文一边调）
                Button { showLook.toggle() } label: {
                    if mode == .pdf { Image(systemName: "plus.magnifyingglass") }
                    else { Text("Aa").font(.system(size: 16, weight: .medium, design: .serif)) }
                }
                    .accessibilityLabel(mode == .pdf ? "缩放 PDF" : "阅读外观")
                    .help(mode == .pdf ? "缩放 PDF" : "字号、行宽与字体")
                    .popover(isPresented: $showLook, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 12) {
                            // 两行：第一行是现在的数值，第二行左右两个键（小、大）
                            VStack(spacing: 8) {
                                HStack {
                                    Text(mode == .pdf ? "缩放" : "字号").foregroundStyle(.secondary)
                                    Spacer()
                                    if mode != .pdf { Text("\(Int(fontSize))").monospacedDigit().fontWeight(.medium) }
                                }
                                HStack(spacing: 8) {
                                    Button { zoom(-1) } label: { Image(systemName: "minus").frame(maxWidth: .infinity) }
                                        .accessibilityLabel(mode == .pdf ? "缩小 PDF" : "减小字号").disabled(mode != .pdf && fontSize <= 13)
                                    Button { zoom(1) } label: { Image(systemName: "plus").frame(maxWidth: .infinity) }
                                        .accessibilityLabel(mode == .pdf ? "放大 PDF" : "增大字号").disabled(mode != .pdf && fontSize >= 24)
                                }
                                .controlSize(.large)
                            }
                            if mode != .pdf {
                                Divider()
                                HStack { Text("行宽").foregroundStyle(.secondary); Spacer()
                                    Picker("行宽", selection: $lineWidth) { Text("标准").tag(660.0); Text("宽").tag(780.0); Text("全宽").tag(1200.0) }.labelsHidden().pickerStyle(.segmented).fixedSize() }
                                HStack { Text("字体").foregroundStyle(.secondary); Spacer()
                                    Picker("字体", selection: $cjkFont) { Text("思源宋体").tag("serif"); Text("苹方").tag("sans") }.labelsHidden().pickerStyle(.segmented).fixedSize() }
                                Toggle("显示英文原文", isOn: $showEnglish)
                            }
                        }
                        .font(.system(size: 13)).padding(14).frame(width: 250)
                    }
                Button { if showFind { closeFind() } else { openFind() } } label: { Label("查找", systemImage: "magnifyingglass") }
                    .help("查找（⌘F）")
            }
            ToolbarSpacer(.fixed)
            // 这篇文献：和文献行的右键是同一份菜单（专心读时列表不在，这里是唯一的鼠标入口，所以是全集）
            ToolbarItem {
                Menu {
                    PaperMenu(row: row, source: store.source, make: { makeAsk = $0 })
                    Divider()
                    // 重新生成：每一篇都在这里，位置固定；做不了的写明原因
                    ForEach(["bilingual", "summary", "overview"], id: \.self) { k in
                        if k == "bilingual", let j = reconverting {
                            Button("取消重新转换阅读稿（\(Int(j.pct ?? 0))%）") { Task { await jobs.cancel(j) } }
                        } else if let t = redoTitle(k) {
                            Button(t) { makeAsk = k }.disabled(redoBlock(k) != nil)
                        }
                    }
                    if let t = audioRedoTitle { Button(t) { makeAudio() }.disabled(audioJob != nil) }
                } label: { Label("这篇文献", systemImage: "ellipsis.circle") }
                .menuIndicator(.hidden).help("文献操作")
            }
            ToolbarSpacer(.flexible)
            // 搜索框（搜的是当前这份清单），然后是检查器的开关：在工具栏最右，开合都在同一个位置
            ToolbarItem { SearchBox(text: $store.query).frame(width: 190) }
            ToolbarSpacer(.fixed)
            ToolbarItem {
                ReaderInspectorToggle()
            }
        }
    }

    var body: some View {
        let _ = ReaderPhaseTrace.enabled ? ReaderPhaseTrace.mark("reader.body", flag: showSide) : ()
        let acts = ReaderActions(canSkip: docId != nil && !scopeBusy && hasEmpirical, canScope: docId != nil && !scopeBusy, skip: skipBinding,
            highlightTop: { if let b = readingBlock { Task { await toggleHighlight(b) } } },
            markSaying: { both in Task { await markSaying(withPrevious: both) } },
            speak: { if mode != .digest, !blocks.isEmpty, !noDraft { speak(from: focusBlock) } },
            find: { openFind() },
            noteTop: { noteTarget = readingBlock; noteQuote = nil; sideTab = .notes; showSide = true },
            mode: $mode, side: sideBinding, zoom: { zoom($0) }, bilingual: bilingual, lang: langBinding,
            inText: mode == .text && !blocks.isEmpty && !noDraft,
            askTop: { askTarget = focusBlock; askSelection = nil; sideTab = .ask; showSide = true },
            canMake: { canMake($0) && !making($0) }, hasMade: { hasMade($0) }, make: { makeAsk = $0 }, makeAudio: { makeAudio() })
        let snap = ReaderState(canSkip: acts.canSkip, canScope: acts.canScope, bilingual: bilingual, inText: acts.inText, mode: mode, side: showSide,
                               skip: skipEmpirical, lang: speakLang,
                               canMake: Dictionary(uniqueKeysWithValues: ["bilingual", "summary", "overview"].map { ($0, canMake($0) && !making($0)) }),
                               redo: Dictionary(uniqueKeysWithValues: ["bilingual", "summary", "overview"].compactMap { k in redoTitle(k).map { (k, $0) } }),
                               audio: audioTitle, audioBusy: audioJob != nil, audioRedo: audioRedoTitle)
        let _ = ReaderPhaseTrace.enabled ? ReaderPhaseTrace.mark("reader.actions.ready", flag: showSide) : ()
        stage
        .onAppear { ReaderHub.shared.set(row.id, snap, acts) }
        // 语音备好多少：换篇、换声音或朗读设置、有工作做完时重问
        .onReceive(SpeechCatalog.shared.$tidied) { speechEpoch = $0 }
        .onReceive(NotificationCenter.default.publisher(for: SyncCenter.landed)) { n in
            if let l = n.object as? SyncLanding, l.touches(doc: docId, paper: row.paperId) { Task { await syncRefresh() } }
        }
        .task(id: "\(docId ?? "")|\(player.voice)|\(speakLang)|\(skipEmpirical)|\(jobs.finished)|\(speechEpoch)") {
            guard let d = docId else { audioPct = nil; return }
            let r = await AudioPrebuild.ready([d])
            guard !Task.isCancelled else { return }
            audioPct = r[d]
            if let p = r[d] { store.audioReady[d] = p }
        }
        .onChange(of: snap) { _, s in ReaderHub.shared.set(row.id, s, acts) }
        .onDisappear { ReaderHub.shared.drop(row.id); linkingRetryTask?.cancel(); linkingRetryTask = nil; linkingRetrying = false }
        .confirmationDialog(makeAsk.map { makeTitle($0) } ?? "", isPresented: Binding(get: { makeAsk != nil }, set: { if !$0 { makeAsk = nil } }), titleVisibility: .visible) {
            if let k = makeAsk {
                Button(k == "ocr" ? "识别" : hasMade(k) ? "重新生成" : "生成") { startMake(k) }
                Button("取消", role: .cancel) {}
            }
        } message: { if let k = makeAsk { Text(makeNote(k)) } }
        .sheet(item: $fixing) { f in
            FixSheet(fix: f, cancel: { fixing = nil }, save: { t in fixing = nil; Task { await saveFix(f, t) } })
        }
        .sheet(item: $markEditing) { m in
            VStack(alignment: .leading, spacing: 12) {
                Text("笔记").font(.headline)
                Text(Typo.mix(String(m.text.prefix(200)), size: 12)).font(.reading(12)).foregroundStyle(.secondary).lineLimit(4)
                TextEditor(text: $markNote).font(.system(size: 13)).frame(width: 420, height: 150)
                    .scrollContentBackground(.hidden).padding(6).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
                HStack { Spacer(); Button("取消") { markEditing = nil }.keyboardShortcut(.cancelAction)
                    Button("保存") {
                        guard canEditPDFMarks else { return }
                        if let k = pdfMarks.firstIndex(where: { $0.id == m.id }) { pdfMarks[k].note = markNote.trimmingCharacters(in: .whitespacesAndNewlines); savePDFMarks() }
                        markEditing = nil
                    }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(!canEditPDFMarks) }
            }
            .padding(20)
        }
        .onChange(of: jobs.finished) { _, _ in
            if let p = jobs.lastPaper, p == row.paperId {
                let madeDraft = jobs.lastKind == "bilingual"
                digest = nil; digestLoaded = false; message = nil
                Task { await load(); await loadMode(); if madeDraft { await labelPartsIfNew() } }
            }
            // 这篇的重新转换结束了：重读正文
            if redoPDF != nil, reconverting == nil { redoPDF = nil; message = nil; Task { await load(); await loadMode() } }
            Task { await loadWork() }
        }
        .onChange(of: player.cur) { _, _ in follow() }
        .onChange(of: player.state) { _, _ in follow() }
        // 从菜单「结束朗读」：朗读模式一起收掉，顶栏按钮、播放条、朗读竖线不再留着
        .onChange(of: mine) { was, now in if was, !now { armed = false } }
        .task { await openReader() }
        .onChange(of: jobs.imports) { _, _ in checks = numberChecks }
        .task(id: DigestKey(has: digest?.summary?.chapters?.isEmpty == false, n: digest?.claims?.count ?? 0, ov: digest?.summary?.overview != nil, size: fontSize, en: showEnglish, font: cjkFont)) {
            guard let d = digest else { digestPage = nil; return }
            let fs = fontSize, en = showEnglish
            let p = await Task.detached(priority: .userInitiated) { DigestPage.build(d, fontSize: fs, showEnglish: en) }.value
            if !Task.isCancelled { digestPage = p }
        }
        .onChange(of: checkedRaw) { _, _ in checks = numberChecks }
        .onChange(of: blocks.count) { _, _ in checks = numberChecks }      // 打开时不在文本视图（比如一打开就是速读）：文档读好之后再取这个视图的内容
        .onChange(of: message) { _, m in if let m, showsBanner { Toast.show(m, error: true); message = nil } }
        .task(id: resume != nil) { if resume != nil { try? await Task.sleep(for: .seconds(15)); if !Task.isCancelled { withAnimation { resume = nil } } } }
        .onChange(of: mode) { old, new in modeChanged(old, new) }
        // 「查找引用」点过来的：切到 PDF，翻到命中的那一页（R5）
        // 「搜索高亮与笔记」点过来的也在这里：切到文本，跳到那一段（A16）
        .task(id: jumpKey) { await followJumps() }
        .task(id: mode) {
            message = nil
            // 上次停在 PDF 的某一页：自己点进 PDF 也从那一页开
            if mode == .pdf, case .pdf(let p) = resume { pdfPage = pdfPage ?? p; resume = nil }
            await loadMode()
        }
    }

    // 在正文里找：阅读区顶上的一条
    var findBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").font(.system(size: 12)).foregroundStyle(.secondary)
            TextField("查找", text: $find).textFieldStyle(.plain).font(.system(size: 13)).focused($findFocused)
                .onSubmit { nextMatch() }
            if !find.trimmingCharacters(in: .whitespaces).isEmpty {
                Text(findCount == 0 ? "未找到" : "第 \(min(findAt, findCount - 1) + 1) / \(findCount) \(mode == .digest ? "节" : "处")").font(.system(size: 11.5)).monospacedDigit().foregroundStyle(.secondary)
                Button { stepMatch(-1) } label: { Image(systemName: "chevron.up") }.disabled(findCount == 0).help("上一处")
                Button { stepMatch(1) } label: { Image(systemName: "chevron.down") }.disabled(findCount == 0).help("下一处（↩）")
            }
            Button("完成") { closeFind() }.keyboardShortcut(.cancelAction)
        }
        .buttonStyle(.borderless).controlSize(.small)
        .padding(.horizontal, 16).frame(height: 36)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }
    // 查找：在哪个视图打开就找哪个视图，不换视图。文本找段落，PDF 用系统的查找，速读找节
    func openFind() { showFind = true; findFocused = true; if !find.isEmpty { runFind() } }
    func closeFind() { showFind = false; find = ""; pdfQuery = ""; digestHits = [] }
    var findCount: Int { mode == .text ? matches.count : mode == .pdf ? pdfHits : digestHits.count }
    func runFind() {
        findAt = 0
        let q = find.trimmingCharacters(in: .whitespaces)
        switch mode {
        case .text:
            matches = findMatches()
            if let first = matches.first { jump = first }
        case .pdf:
            pdfQuery = q
        case .digest:
            digestHits = q.isEmpty ? [] : digestSections.filter { $0.text.localizedCaseInsensitiveContains(q) }.map { $0.id }
            if let first = digestHits.first { digestJump = first }
        }
    }
    func stepMatch(_ d: Int) {
        let n = findCount
        guard n > 0 else { return }
        findAt = (findAt + d + n) % n
        switch mode {
        case .text: jump = matches[findAt]
        case .pdf: break                       // PDFReader 跟着 findAt 走
        case .digest: digestJump = digestHits[findAt]
        }
    }
    // 速读页的各节（目录、查找、卷动都用它）
    var digestSections: [DigestPage.Section] { digestPage?.sections ?? [] }
    // 这个视图里「现在读到的地方」对应阅读稿的哪一块：文本是画面上第一段，PDF 是这一页的第一块，速读没有
    func firstBlock(onPage p: Int) -> Block? { blocks.first { $0.page == p } ?? blocks.last { ($0.page ?? Int.max) <= p } }
    var focusBlock: Block? { mode == .text ? readingBlock : mode == .pdf ? pdfAt.flatMap { firstBlock(onPage: $0) } : nil }

    // 阅读侧栏在三种阅读模式之间保留已选页签。
    var sidePanel: some View {
        if ReaderPhaseTrace.enabled { ReaderPhaseTrace.mark("inspector.construct.begin", detail: sideTab.rawValue) }
        let panel = VStack(alignment: .leading, spacing: 0) {
            // 页签是系统的分段控件
            Picker("阅读侧栏", selection: Binding(get: { sideTab }, set: { sideTab = $0 })) { ForEach(SideTab.allCases) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.segmented).labelsHidden()
                .frame(maxWidth: .infinity).padding(.horizontal, 8).padding(.vertical, 12)
            switch sideTab {
            case .toc where mode == .digest:
                // 速读页的目录是速读自己的各节，点了卷到那一节，不去文本
                DigestTOC(sections: digestSections, showEnglish: showEnglish, spot: spot, go: { digestJump = $0 })
            case .toc where mode == .pdf && !pdfOutline.isEmpty:
                let outline = pdfOutline
                let section = pdfAt.flatMap { page in outline.last(where: { $0.page <= page })?.id }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(outline, id: \.id) { o in
                            Button { goPDF(o.page) } label: {
                                OutlineLine(title: o.label.isEmpty ? "第 \(o.page) 页" : o.label, depth: o.depth,
                                            current: o.id == section, page: o.page)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }
            case .notes where mode == .pdf:
                switch annotationAccess {
                case .alternate:
                    Hint(title: "批注仅在默认 PDF 上显示")
                case .loading:
                    ProgressView("正在读取批注…").controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                case .unavailable:
                    Hint(title: "暂时无法读取 PDF 批注")
                case .ready:
                    PDFMarksPanel(marks: pdfMarks, allowsEditing: canEditPDFMarks, open: { m in goPDF(m.page) },
                                  edit: { m in guard canEditPDFMarks else { return }; markNote = m.note; markEditing = m },
                                  remove: { m in guard canEditPDFMarks else { return }; pdfMarks.removeAll { $0.id == m.id }; savePDFMarks() })
                }
            case .toc:
                let pages = headingPage, foldedNow = foldedIds, heardNow = heardHeadings, partNow = partShown, partOf = parts, canEdit = docId != nil && !linkingPending
                let outline = headings
                Watch(place: place) { let here = currentHeading
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(outline) { h in
                            let top = h.kind == .heading(2) || h.kind == .heading(1)
                            Button { if mode == .pdf { if let p = pages[h.id] { goPDF(p) } } else { jump = h.id } } label: {
                                OutlineLine(title: h.text, alternate: h.other, depth: top ? 0 : 1,
                                            current: h.id == here, page: pages[h.id], heard: heardNow.contains(h.id),
                                            folded: foldedNow.contains(h.id), part: partNow[h.id])
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                if !partOf.isEmpty, canEdit {
                                    Picker("这一节属于", selection: Binding(get: { partOf[h.rawHeading] ?? "" }, set: { setPart(h, $0) })) {
                                        ForEach(Self.partNames, id: \.key) { Text($0.name).tag($0.key) }
                                    }
                                }
                            }
                        }
                    }
                    .padding(.vertical, 6)
                } }
            case .meta:
                MetaPanel(paperId: row.paperId, row: row)
            case .ask:
                Watch(place: place) { AskPanel(asker: asker, target: askTarget ?? focusBlock, pinned: askTarget != nil, selection: askSelection, unpin: { askTarget = nil; askSelection = nil },
                         save: { text, block in Task { await addNote(text, block, kind: "ai") } }, locate: { b, q in stdB(b, q) },
                         savedTexts: Set(notes.filter { $0.kind == "ai" }.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }),
                         canWrite: docId != nil && !linkingPending) }
            case .notes:
                Watch(place: place) { NotesPanel(notes: notes, target: mode == .text ? (noteTarget ?? topBlock) : nil, quote: noteTarget != nil ? noteQuote : nil, blocks: blocks, canWrite: docId != nil && !linkingPending, edit: { n, text in Task { await editNote(n, text) } },
                           add: { text, block in Task { await addNote(text, block) } },
                           remove: { n in Task { await removeNote(n) } },
                           open: { n in if let b = n.anchor?.b, let blk = Draft.block(at: b, in: blocks) { mode = .text; jump = blk.id } }) }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        if ReaderPhaseTrace.enabled { ReaderPhaseTrace.mark("inspector.construct.end", detail: sideTab.rawValue) }
        return panel
    }

    var linkingBanner: some View {
        HStack(spacing: 10) {
            Text("文稿尚未加载，可先阅读 PDF；笔记、批注和阅读进度暂不保存。")
                .font(.system(size: 12)).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Button(linkingRetrying ? "正在重试…" : "重新加载文稿") {
                guard !linkingRetrying else { return }
                linkingRetrying = true
                linkingRetryTask = Task {
                    defer { linkingRetrying = false; linkingRetryTask = nil }
                    await load()
                    if !Task.isCancelled { await loadMode() }
                }
            }
            .controlSize(.small).disabled(linkingRetrying)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(.bar)
    }

    @ViewBuilder func placeholder(_ s: String? = nil, make: String? = nil) -> some View {
        if let message {
            VStack(spacing: 14) {
                Image(systemName: "exclamationmark.circle").font(.title).foregroundStyle(.secondary)
                Text(message).multilineTextAlignment(.center).textSelection(.enabled)
                Button("重试") {
                    self.message = nil; loaded = false
                    Task { await load(); await loadMode() }
                }
            }
            .frame(maxWidth: 400).padding(24)
        } else if s == nil {
            ProgressView().controlSize(.small).accessibilityLabel("正在加载文献")
        } else {
            let kind = make.map { canMake("ocr") ? "ocr" : $0 }
            VStack(spacing: 18) {
                Image(systemName: mode == .digest ? "text.alignleft" : "doc.text")
                    .font(.system(size: 30, weight: .light)).foregroundStyle(LibraryStyle.accent)
                VStack(spacing: 8) {
                    Text(Typo.mix(row.title, size: 19, weight: .semibold))
                        .font(.reading(19, weight: .semibold)).lineSpacing(3)
                        .foregroundStyle(LibraryStyle.ink).lineLimit(4).help(row.titleHelp)
                    if !row.byline.isEmpty { Text(row.byline).foregroundStyle(.secondary) }
                }
                .multilineTextAlignment(.center)
                if let kind, making(kind) {
                    // Progress for the other jobs is pinned to the top of the reader.
                    if kind == "ocr" { makeControl(kind, prominent: true) }
                } else if let kind, canMake(kind) {
                    if kind == "ocr" { Text("需要先识别扫描页").foregroundStyle(.secondary) }
                    HStack(spacing: 10) {
                        if hasPDF { Button("查看 PDF") { mode = .pdf } }
                        makeControl(kind, prominent: true).buttonStyle(.borderedProminent).tint(LibraryStyle.accent)
                    }
                } else {
                    if let s { Text(s).foregroundStyle(.secondary) }
                    if hasPDF && mode != .pdf { Button("查看 PDF") { mode = .pdf } }
                }
            }
            .frame(maxWidth: 460).padding(22)
        }
    }

    // ----- PDF 的高亮与批注：书库文献按文献存，导入的文档按文档存（和网页版同一份）-----
    var marksPath: String? { row.paperId.map { "paperlib/papers/\($0)/annotations" } ?? docId.map { "docs/\($0)/annotations" } }
    private var annotationAccess: PDFAnnotationAccess {
        .resolve(isDefault: pdfFile == nil, loaded: marksLoaded, failed: marksLoadFailed, linking: linkingPending)
    }
    private var canEditPDFMarks: Bool {
        annotationAccess == .ready && marksPath != nil && !marksSaveFailed
    }
    private var canSwitchPDF: Bool {
        !pdfLoading && PDFAnnotationAccess.canSwitch(saving: marksSaving, unsaved: marksSaveFailed)
    }
    @ViewBuilder private var annotationNotice: some View {
        if marksSaveFailed || annotationAccess == .unavailable {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                if marksSaveFailed {
                    Text(marksConflict ? "有未保存的批注，请先另存本次修改。" : "批注尚未保存").fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if marksSaving > 0 { ProgressView().controlSize(.small) }
                    else if !marksConflict { Button("重试保存") { savePDFMarks() } }
                    if marksSaving == 0 { Button("另存副本…") { exportUnsavedMarks() } }
                } else {
                    Text("无法读取 PDF 批注").fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("重试") { Task { await loadPDFMarks() } }
                }
            }
            .font(.callout).controlSize(.small).padding(.horizontal, 12).padding(.vertical, 8)
            .background(LibraryStyle.sheet)
        }
    }
    private func exportUnsavedMarks() {
        guard marksSaveFailed, marksSaving == 0, pdfFile == nil else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "未保存的 PDF 批注.json"
        panel.message = "保存本次批注的独立副本，然后重新读取原文件。不会覆盖原批注。"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(pdfMarks).write(to: url, options: .withoutOverwriting)
            if let draft = marksDraft, let path = marksPath { PDFAnnotationDrafts.finish(draft, for: path) }
            marksDraft = nil
            marksSaveFailed = false
            marksConflict = false
            marksLoaded = false
            Task { await loadPDFMarks() }
        } catch {
            message = "副本保存失败，请另选文件名。本次修改仍保留在这里。"
        }
    }
    func loadPDFMarks() async {
        guard pdfFile == nil, let p = marksPath, !marksSaveFailed else { return }
        if marksSaving > 0 { marksReload = true; return }
        marksLoadFailed = false
        marksRevision &+= 1
        let ticket = marksRevision
        if let pending = PDFAnnotationDrafts.pending[p] {
            await pending.task?.value
            guard ticket == marksRevision, p == marksPath, pdfFile == nil else { return }
            if let retained = PDFAnnotationDrafts.pending[p] {
                // A previous reader could not save. Keep its exact snapshot
                // available for export without issuing any replacement PUT.
                marksDraft = retained
                pdfMarks = retained.marks
                marksLoaded = true
                marksSaveFailed = true
                marksConflict = true
                return
            }
        }
        do {
            let l = try await API.get(PDFMarkList.self, p, ["revision": "1"])
            guard p == marksPath, pdfFile == nil else { return }
            // 只让最新一次读取替换画面。读取期间有写入时，要在最后一次保存后再取一份。
            guard ticket == marksRevision else { return }
            marksFile = MarkFileVersion(l.revision)
            pdfMarks = l.highlights; marksBase = l.base; marksSent = []; marksLoaded = true
        } catch {
            if ticket == marksRevision, p == marksPath, pdfFile == nil {
                marksLoaded = false
                marksLoadFailed = true
            }
        }
    }
    func savePDFMarks() {
        guard !linkingPending else { return }
        // 高亮的位置是按默认那份 PDF 记的：看另一份时不存
        guard pdfFile == nil, !marksConflict else { return }
        guard let p = marksPath else { return }
        // 保存是整份覆盖：原来的没读成功就不许存，否则会把服务器上已有的高亮全抹掉
        guard marksLoaded else {
            message = "高亮保存失败：原有高亮尚未加载"
            Task { await loadPDFMarks() }
            return
        }
        let list = pdfMarks
        // 开着同步时（载入时带回了 base）：内核只把在 base 里而这次没送去的当作删除，其余是载入之后从别的设备同步进来的，留着（条文 7.4）。
        // 载入之后自己保存过的也算进去，值为空：不然之后在本机删掉它，内核会当它是同步进来的而留着。没开同步时不送，与原来相同
        var base: [String: Any]?
        if let loaded = marksBase {
            marksSent.formUnion(list.map(\.id))
            var b: [String: Any] = Dictionary(uniqueKeysWithValues: marksSent.map { ($0, NSNull() as Any) })
            for (k, v) in loaded { b[k] = [v.t, v.d] as [Any] }
            base = b
        }
        marksSaving += 1
        marksRevision &+= 1
        let ticket = marksRevision
        let previous = marksTail
        let file = marksFile
        let draft = PDFAnnotationDrafts.Draft(title: row.displayChinese ?? row.title, marks: list)
        PDFAnnotationDrafts.keep(draft, for: p)
        marksDraft = draft
        let write = Task { @MainActor in
            defer { draft.task = nil }
            // 每次 PUT 包含整份批注，必须按照编辑顺序落库。
            await previous?.value
            struct Ack: Decodable { let revision: String? }
            do {
                let obj = try JSONSerialization.jsonObject(with: JSONEncoder().encode(list))
                var body: [String: Any] = ["highlights": obj]
                if let base { body["base"] = base }
                if let revision = file.revision { body["revision"] = revision }
                let ack = try await API.send(Ack.self, "PUT", p, body: body)
                if let revision = ack.revision { file.revision = revision }
                PDFAnnotationDrafts.finish(draft, for: p)
                if ticket == marksRevision { marksSaveFailed = false; marksConflict = false; marksDraft = nil }
            } catch {
                if ticket == marksRevision {
                    marksSaveFailed = true
                    if case APIError.http(409, _) = error { marksConflict = true }
                    Toast.show("「" + draft.title + "」的批注未保存，已暂存至本次退出前。请打开 PDF 处理。", error: true)
                }
            }
            marksSaving -= 1
            if marksSaving == 0 {
                marksTail = nil
                if marksReload || (base != nil && p == marksPath) {
                    marksReload = false
                    if !marksSaveFailed { await loadPDFMarks() }
                }
            }
        }
        marksTail = write
        draft.task = write
    }
    // PDF 自带的书签目录：摊平成一列（标题、层级、页码）
    var pdfOutline: [(id: Int, label: String, depth: Int, page: Int)] {
        guard let pdf, let root = pdf.outlineRoot else { return [] }
        var out: [(Int, String, Int, Int)] = []
        func walk(_ o: PDFOutline, _ depth: Int) {
            for k in 0..<o.numberOfChildren {
                guard let c = o.child(at: k) else { continue }
                if let pg = c.destination?.page { out.append((out.count, c.label ?? "", depth, pdf.index(for: pg) + 1)) }
                if depth < 3 { walk(c, depth + 1) }
            }
        }
        walk(root, 0)
        return out.map { (id: $0.0, label: $0.1, depth: $0.2, page: $0.3) }
    }

    // ----- 生成与重新生成 -----
    func loadWork() async {
        guard let pid = row.paperId else { return }
        work = try? await API.get(Work.self, "paperlib/papers/\(pid)/work")
        if prices == nil { prices = (try? await API.get(PrefsBox.self, "prefs"))?.prefs }
    }
    func watchDocDigest(_ id: String) {
        Task {
            while docJob?.state == "running" {
                try? await Task.sleep(for: .seconds(2))
                guard let d = try? await API.get(Digest.self, "docs/\(id)/digest") else { continue }
                docJob = d.job
                if d.job?.state != "running" {
                    if d.job?.state == "error" { message = "速读稿生成失败：\(d.job?.error ?? "")" }
                    digest = d.summary == nil ? nil : d
                }
            }
        }
    }
    // 这篇的阅读稿是「加入 PDF」转换出来的：重做＝拿同一份 PDF 再转换一次（服务器把新的结果放回原处，还是同一篇）
    var importJob: ImportJob? {
        guard let id = docId, row.paperId == nil || work?.draft?.linked == true else { return nil }
        return jobs.imports.first { $0.doc_id == id && $0.state == "done" && $0.pdf_tilde != nil }
    }
    var reconverting: ImportJob? {
        guard let p = importJob?.pdf_tilde ?? redoPDF else { return nil }
        return jobs.imports.first { $0.active && $0.pdf_tilde == p }
    }
    func canMake(_ kind: String) -> Bool {
        if kind == "bilingual", importJob != nil || redoByDoc { return true }
        if row.paperId == nil { return kind == "summary" && docId != nil && !blocks.isEmpty && !noDraft }
        guard let w = work else { return false }
        switch kind {
        case "bilingual": return w.pdf == true && w.draft?.linked != true
        case "summary": return w.pdf == true || (w.text_from ?? "none") != "none"
        case "ocr": return w.pdf == true && (w.text_from ?? "") == "none"
        case "overview": return w.summary?.has == true
        default: return false
        }
    }
    // 导入记录已经不在（服务器只留最近 50 条），但这篇记着原 PDF：按文档重新转换（服务器给 pdf.redo 才有）
    var redoByDoc: Bool { docId != nil && importJob == nil && pdfInfo?.redo == true && (row.paperId == nil || work?.draft?.linked == true) }
    // 重新生成现在做不了的原因；能做回 nil
    func redoBlock(_ kind: String) -> String? {
        if making(kind) { return "正在生成" }
        if canMake(kind) { return nil }
        switch kind {
        case "bilingual":
            if row.paperId != nil, work?.draft?.linked != true { return work == nil ? "正在加载" : "书库中没有本文献的 PDF" }
            if pdfInfo?.known == true { return pdfInfo?.available == false ? "原 PDF 已不在原位置" : "转换记录已清除" }
            return "并非由 PDF 转换而来"
        case "summary": return "无全文"
        default: return "没有速读稿"
        }
    }
    // ----- 朗读语音：和阅读稿、速读稿同一个规则，没生成完是「生成」，生成完是「重新生成」，做着的写进度 -----
    var audioJob: BuildJob? { docId.flatMap { d in jobs.activeBuilds.first { $0.kind == "audio" && $0.doc_id == d } } }
    var audioDone: Bool { (audioPct ?? 0) >= 100 }
    var audioTitle: String? {
        guard docId != nil, !blocks.isEmpty, !noDraft else { return nil }
        let name = (audioDone ? "重新生成" : "生成") + "朗读语音"
        if let j = audioJob { return name + "（正在生成 \(Int(j.pct ?? 0))%）" }
        return name + "…"
    }
    var audioRedoTitle: String? { audioDone ? audioTitle : nil }
    func makeAudio() {
        guard audioJob == nil else { return }
        let r = row, again = audioDone
        Task { store.audioAsk = await AudioPrebuild.ask([r], regenerate: again) }
    }
    // 「重新生成××…」这一项的标题；这篇还没有这种稿（没什么可重做）回 nil
    func redoTitle(_ kind: String) -> String? {
        guard hasMade(kind) || kind == "bilingual" && !noDraft && !blocks.isEmpty else { return nil }
        return "重新生成" + (Self.makeNames[kind] ?? "") + (redoBlock(kind).map { "（\($0)）" } ?? "…")
    }
    func hasMade(_ kind: String) -> Bool {
        switch kind {
        case "bilingual": return !noDraft && (work?.draft?.has == true || importJob != nil || redoByDoc)
        case "summary": return row.paperId == nil ? digest?.summary?.chapters?.isEmpty == false : work?.summary?.has == true
        case "overview": return digest?.summary?.overview != nil
        default: return false
        }
    }
    // 书库文献还没有阅读稿
    var noDraft: Bool { row.paperId == nil ? (pdfInfo?.original_only ?? (pdfInfo == nil && !row.hasDraft)) : !(work?.draft?.has ?? row.hasDraft) }
    func making(_ kind: String) -> Bool {
        if kind == "bilingual", reconverting != nil { return true }
        if row.paperId == nil { return kind == "summary" && docJob?.state == "running" }
        return kind == "overview" ? busyOverview : jobs.active(paper: row.paperId, kind: kind) != nil
    }
    static let makeNames = ["bilingual": "阅读稿", "summary": "速读稿", "overview": "概览", "ocr": "识别文字"]
    func makeTitle(_ kind: String) -> String { kind == "ocr" ? "识别文字" : (hasMade(kind) ? "重新生成" : "生成") + (Self.makeNames[kind] ?? "") }
    func makeNote(_ kind: String) -> String {
        let again = hasMade(kind)
        switch kind {
        case "bilingual":
            if importJob != nil || redoByDoc {
                return "将使用原 PDF 生成阅读稿。所选服务商将收到相关文字，扫描件可能还会发送单页图像，按用量计费。" + (again ? "旧稿将另存备份。重新排版后请核对笔记位置。" : "")
            }
            return "约需几分钟。" + (again ? "旧稿将保留备份。" : "") + Cost.text(work?.estimate?.bilingual, prices)
        case "summary":
            // 产物链：缺「整理好的英文原文」时只补这一样，不生成阅读稿。这一次实际要做的步骤在这里写明
            let from = work?.text_from ?? ""
            let fill = row.paperId != nil && work?.pdf == true && from != "prepared" && from != "draft" ? "本文献尚无整理好的英文原文，将先整理一次（提取文字、去除封面与页眉、划分章节；扫描件含文字识别），约需几分钟，所选服务商按用量计费。整理只需一次，此后生成阅读稿时直接使用。本次不翻译，也不生成阅读稿。" : ""
            return fill + "约需一两分钟。" + (again ? "旧稿将保留备份。" : "") + Cost.text(work?.estimate?.summary, prices)
        case "overview": return "约需半分钟。所选服务商按用量计费。"
        default: return "需要核对的页面将逐页发送至所选识别服务，按用量计费。"
        }
    }
    func startMake(_ kind: String) {
        if Core.candidate && !Core.paid {
            message = "本次运行的付费服务已关闭。如需使用，请在「设置 › 通用」开启。"
            return
        }
        if kind == "bilingual", let pdf = importJob?.pdf_tilde {
            Task {
                do {
                    _ = try await API.send(Raw.self, "POST", "imports/pdf", body: ["paths": [pdf], "force": true])
                    redoPDF = pdf; await jobs.refresh(); jobs.watch()
                } catch { message = "重新生成未能开始：\(error.localizedDescription)" }
            }
            return
        }
        if kind == "bilingual", redoByDoc, let id = docId {
            Task {
                do {
                    let r = try await API.post(ImportUpload.self, "docs/\(id)/reconvert")
                    redoPDF = r.job?.pdf_tilde ?? r.duplicate?.existing?.pdf_tilde; await jobs.refresh(); jobs.watch()
                } catch { message = "重新生成未能开始：\(error.localizedDescription)" }
            }
            return
        }
        guard let pid = row.paperId else {
            guard kind == "summary", let id = docId else { return }
            Task {
                do { docJob = try await API.post(Digest.self, "docs/\(id)/digest").job; watchDocDigest(id) }
                catch { message = "生成未能开始：\(error.localizedDescription)" }
            }
            return
        }
        Task {
            if kind == "overview" {
                struct Ack: Decodable { }
                busyOverview = true
                do { _ = try await API.post(Ack.self, "paperlib/papers/\(pid)/overview"); digest = nil; await loadMode() }
                catch { message = "概览生成失败：\(error.localizedDescription)" }
                busyOverview = false
            } else if let e = await jobs.start(kind, paper: pid) { message = "生成未能开始：\(e)" }
        }
    }
    // 一种东西的生成入口：在做就是进度和取消；能做就是一个按钮（空白页上是正式的按钮，页尾是一行小字）
    @ViewBuilder func makeControl(_ kind: String, prominent: Bool) -> some View {
        if kind == "bilingual", let j = reconverting {
            HStack(spacing: 8) {
                ProgressView(value: (j.pct ?? 0) / 100).frame(width: prominent ? 200 : 90)
                Text("阅读稿 · 重新转换中").font(.system(size: 12)).foregroundStyle(.secondary)
                Button("取消") { Task { await jobs.cancel(j) } }.controlSize(.small)
            }
        } else if row.paperId == nil, kind == "summary", let j = docJob, j.state == "running" {
            HStack(spacing: 8) {
                ProgressView(value: (j.pct ?? 0) / 100).frame(width: prominent ? 200 : 90)
                Text("速读稿 · \(j.stage_label ?? "准备中")").font(.system(size: 12)).foregroundStyle(.secondary)
                Button("取消") { if let id = docId { Task { docJob = try? await API.post(Digest.self, "docs/\(id)/digest/cancel").job } } }.controlSize(.small)
            }
        } else if kind != "overview", let j = jobs.active(paper: row.paperId, kind: kind) {
            HStack(spacing: 8) {
                ProgressView(value: (j.pct ?? 0) / 100).frame(width: prominent ? 200 : 90)
                Text("\(j.kindName) · \(j.stage_label ?? "排队中")").font(.system(size: 12)).foregroundStyle(.secondary)
                Button("取消") { Task { await jobs.cancel(j) } }.controlSize(.small)
            }
        } else if kind == "overview", busyOverview {
            HStack(spacing: 8) { ProgressView().controlSize(.small); Text("概览 · 生成中").font(.system(size: 12)).foregroundStyle(.secondary) }
        } else if canMake(kind) {
            if prominent { Button(makeTitle(kind) + "…") { makeAsk = kind } }
            else { Button(makeTitle(kind) + "…") { makeAsk = kind }.buttonStyle(.link).font(.system(size: 12)) }
        }
    }

    // 换阅读范围或朗读语言：交给服务器换朗读稿，再重读这篇的设置；正在朗读就从现在这一段接着读
    func setScope(lang: String? = nil, mode: String? = nil) {
        guard let id = docId, !scopeBusy else { return }
        scopeBusy = true
        Task {
            do {
                // 第一次打开「跳过实证」：先把各节标题交给服务器标出实证章节（一篇一次，标过的直接用）
                if mode == "skip_empirical", !sectionsLabelled {
                    struct Labelled: Decodable { let sections: DocInfo.Sections? }
                    let heads = sectionStarts
                    guard !heads.isEmpty else { message = "本文献没有章节标题，无法区分实证部分"; scopeBusy = false; return }
                    let r = try await API.post(Labelled.self, "docs/\(id)/sections", body: ["headings": heads])
                    empirical = Set(r.sections?.empirical ?? [])
                    sectionsLabelled = true
                    parts = Self.partMap(r.sections)
                    if empirical.isEmpty { message = "本文献未标注实证章节，没有可跳过的部分"; scopeBusy = false; return }
                }
                try await Scripter.applyScope(id, lang: lang, mode: mode)
                let info = try await API.get(DocInfo.self, "docs/\(id)")
                empirical = Set(info.sections?.empirical ?? [])
                sectionsLabelled = info.sections != nil
                parts = Self.partMap(info.sections)
                skipEmpirical = info.read_mode == "skip_empirical"
                speakLang = info.lang ?? "all"
                expanded = []
                // 正在朗读：从正在读的那一段接着读（不是画面上的那一段）；原来是暂停的，换完还是暂停
                if player.docId == id, player.on {
                    let paused = player.state == .paused
                    await player.restart(fromB: player.range?.lowerBound ?? readingBlock?.firstB ?? 0)
                    if paused { player.pause() }
                }
            } catch { message = "朗读设置更新失败：\(error.localizedDescription.replacingOccurrences(of: "Error: ", with: ""))" }
            scopeBusy = false
        }
    }

    // 划选之后的四种动作
    func onSelection(_ what: String, _ b: Block, _ text: String) {
        switch what {
        case "highlight": Task { await addHighlight(text, b) }
        case "translate":
            translation = (text, nil, nil)
            Task {
                struct Out: Decodable { let text: String }
                do { let r = try await API.post(Out.self, "paperlib/translate", body: ["text": text]); if translation?.source == text { translation = (text, r.text, nil) } }
                catch { if translation?.source == text { translation = (text, nil, "翻译失败：\(error.localizedDescription)") } }
            }
        case "ask": askTarget = b; askSelection = text; sideTab = .ask; showSide = true
        case "note": noteTarget = b; noteQuote = text; sideTab = .notes; showSide = true
        default: break
        }
    }
    // 边听边标（R8）：把正在读的这一句高亮；withPrevious＝连同刚读完的上一句。只在读这一篇时有用
    func markSaying(withPrevious: Bool) async {
        guard let id = docId, player.docId == id, let now = player.sentence else { return }
        var list = [now]
        if withPrevious, let p = player.before, p.text != now.text { list.insert(p, at: 0) }
        for s in list {
            let text = s.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            var body: [String: Any] = ["kind": "me", "model": "highlight", "text": text, "anchor": ["b": s.b, "t": String(text.prefix(40))]]
            if let blk = blocks.first(where: { $0.isAt(s.b) }), let h = blocks.last(where: { $0.isHeading && $0.id <= blk.id }) { body["sec"] = h.text }
            await postMark(id, body)
        }
    }
    // 高亮划选的那几个字：和网页版一样存成笔记（text＝高亮的文字）
    func addHighlight(_ text: String, _ b: Block) async {
        guard let id = docId else { return }
        var body: [String: Any] = ["kind": "me", "model": "highlight", "text": text, "anchor": ["b": stdB(b, text), "t": String(text.prefix(40))]]
        if let h = blocks.last(where: { $0.isHeading && $0.id <= b.id }) { body["sec"] = h.text }
        await postMark(id, body)
    }
    // 存一处高亮：服务器管「同一处只留一份」（已经标过的不再存，被新的一处盖住的旧高亮并进来），所以存完照服务器的清单重读，不在本地硬插一条
    func postMark(_ id: String, _ body: [String: Any]) async {
        guard !marking else { return }           // 上一次还没存完（连按快捷键）：这一次不发
        marking = true; defer { marking = false }
        do {
            _ = try await API.post(NoteResult.self, "docs/\(id)/notes", body: body)
            if let now = try? await API.get(NoteList.self, "docs/\(id)/notes").notes, docId == id { notes = now }
        } catch { message = error.localizedDescription }
    }

    func speak(from block: Block?, sentence: String? = nil) {
        guard let id = docId else { return }
        Task { await player.start(doc: id, title: title.isEmpty ? row.title : title, fromB: block?.firstB ?? 0, sentence: sentence) }
    }
    // 跟读：正在读的那一段不在画面上时卷到它
    func follow() {
        // 人在 PDF：正在读的段换到新的一页时翻到那一页；人在速读：不跟
        if mode == .pdf, player.docId == docId, player.state == .playing || player.state == .preparing, let r = player.range,
           let blk = blocks.first(where: { $0.within(r) }), let p = blocks.last(where: { $0.id <= blk.id && $0.page != nil })?.page, p != followedPage {
            followedPage = p
            if p != pdfAt { goPDF(p) }
            return
        }
        guard mode == .text, player.docId == docId, player.state == .playing || player.state == .preparing, let r = player.range,
              let blk = shownBlocks.first(where: { $0.within(r) && !$0.isHeading }) ?? shownBlocks.first(where: { $0.within(r) }) else { return }
        // 人刚自己卷过：不抢，等下一段再跟
        if Date() < scrolledAt.addingTimeInterval(3) { return }
        if !visible.contains(blk.id) || visible.min() != blk.id && !(visible.contains(blk.id) && visible.sorted().prefix(3).contains(blk.id)) { jumpedAt = Date(); jump = blk.id }
    }

    func nextMatch() { stepMatch(1) }

    var hasPDF: Bool { pdf != nil || (detailHasPDF ?? row.hasPDF) }

    static func isStartupLinking(_ error: Error) -> Bool {
        guard case APIError.http(503, let body) = error else { return false }
        struct State: Decodable { let startup_linking: Bool; let recovery_failed: Bool? }
        guard let state = try? JSONDecoder().decode(State.self, from: Data(body.utf8)) else { return false }
        return state.startup_linking && state.recovery_failed != true
    }

    private func openReader() async {
        // Consume before the first suspension. Subsequent reloads (including
        // regeneration, sync and retries) must not take over navigation.
        guard !Task.isCancelled else { return }
        let request = store.deskOpening
        let matches = request?.id == row.id && store.selection?.id == row.id
        if matches { store.deskOpening = nil }
        let requested = matches && !hasExplicitJump
        await load(fromDesk: requested && request?.resume == true, startAtTop: requested && request?.resume == false)
        guard !Task.isCancelled else { return }
        await loadMode()
        checks = numberChecks
    }

    private func continueFromDesk(_ opened: DeskDocument) {
        let info = opened.info
        resume = nil
        // Ignore the first viewport measurement before the actual jump. The
        // canonical position can be on either side of a bilingual paragraph.
        quietUntil = Date().addingTimeInterval(0.8)
        switch DeskResume.target(view: info.last_view, position: info.last_pos, audio: opened.audio,
                                 hasPDF: hasPDF, hasDraft: !noDraft, blocks: blocks) {
        case .pdf(let page):
            deskPDFPage = page
            mode = .pdf
        case .text(let id):
            guard !textPosition.contains(info.id) else { return }
            revealTextBlock(id)
        case nil:
            if hasPDF && (noDraft || blocks.count <= 1) { mode = .pdf }
        }
    }

    func load(fromDesk: Bool = false, startAtTop: Bool = false) async {
        do {
            let first = !loaded
            var id = row.docId
            if let pid = row.paperId, id == nil || row.hasDraft {
                id = try await API.openPaper(OpenResult.self, paperID: pid).doc.id
            }
            try Task.checkCancellation()
            if !linkingPending { docId = id }
            pdfInfo = nil; detailHasPDF = nil
            // 朗读只属于正在看的这一篇：换到别的文献，原来那篇的朗读就结束
            if player.on, player.docId != id { player.stop() }
            Task { await loadWork() }
            guard let id else { if first, hasPDF { mode = .pdf }; return }
            async let infoT = API.get(DeskDocument.self, "docs/\(id)")
            async let textT = API.data("docs/\(id)/text")
            let (opened, data) = try await (infoT, textT)
            let info = opened.info
            let parsed = await Task.detached(priority: .userInitiated) { Draft.parse(String(decoding: data, as: UTF8.self)) }.value
            try Task.checkCancellation()
            let continuingPDF = linkingPending && mode == .pdf && pdf != nil
            docId = id
            progress = info.progress ?? 0; pdfInfo = info.pdf
            detailHasPDF = info.paper?.has?.pdf ?? info.pdf?.available
            store.applyDetail(info, to: row)
            empirical = Set(info.sections?.empirical ?? [])
            sectionsLabelled = info.sections != nil
            parts = Self.partMap(info.sections)
            skipEmpirical = info.read_mode == "skip_empirical"
            speakLang = info.lang ?? "all"; bilingual = info.bilingual ?? false
            heardSaved = Set((info.heard ?? []).flatMap { r in r.count == 2 && r[0] <= r[1] ? Array(r[0]...r[1]) : [] })
            lastPos = "\(info.last_view ?? "")|\(info.last_pos ?? 0)"
            // 阅读桌的续读请求只适用于这一篇的第一次打开。加载期间另选页码、笔记或视图时，以后来的操作为准。
            let continuingFromDesk = fromDesk && first && !loaded && store.selection?.id == row.id
                && !hasExplicitJump && jump == nil && mode == .text && pdfNonce == 0 && pdfPage == nil
            // 普通打开先看到题目，底部提供手动返回原处的按钮。
            // 先算好再把正文放上画面，免得刚画出来就把「上次读到哪里」报成开头
            if !continuingFromDesk, !continuingPDF, parsed.blocks.count > 1 || !hasPDF {
                if info.last_view == "pdf", hasPDF, let page = info.last_pos, page > 1 { resume = .pdf(page) }
                else if info.last_view == "text", let pos = info.last_pos, pos > 0, let blk = Draft.block(at: pos, in: parsed.blocks), blk.id > (parsed.blocks.first?.id ?? 0) + 2 { resume = .text(blk.id) }
            }
            reportTask?.cancel()
            title = parsed.title; titleZh = parsed.titleZh; blocks = parsed.blocks; totalBlocks = parsed.total; draftIndex = parsed.index; owners = parsed.owner
            // 开发用：READER_REPEAT=n 把正文重复 n 遍，量很长的文稿
            if let n = Int(ProcessInfo.processInfo.environment["READER_REPEAT"] ?? ""), n > 1 {
                blocks = (0..<n).flatMap { k in parsed.blocks.map { Block(id: $0.id + k * 100_000, kind: $0.kind, text: $0.text, other: $0.other, page: $0.page, span: $0.span, enSpan: $0.enSpan) } }
            }
            loaded = true
            if continuingFromDesk { continueFromDesk(opened) }
            if linkingPending {
                linkingPending = false; message = nil
                if continuingPDF {
                    resume = nil
                    // PDFDocument、跳页 nonce、精确位置都不重置；保存现在实际看到的页。
                    if let page = pdfAt, let pdf { report(view: "pdf", pos: page, total: pdf.pageCount) }
                }
            }
            Typo.prewarm(parsed.blocks, size: fontSize, english: showEnglish)
            notes = (try? await API.get(NoteList.self, "docs/\(id)/notes").notes) ?? []
            await asker.load(id)
            // 问 AI 自己加了笔记或高亮（D66）：重读这篇的笔记，正文上的高亮和笔记页跟着出现
            asker.onNote = { Task { if let now = try? await API.get(NoteList.self, "docs/\(id)/notes").notes, docId == id { notes = now } } }
            if first, !continuingFromDesk, (noDraft || blocks.count <= 1) && hasPDF {
                if !startAtTop, info.last_view == "pdf", let p = info.last_pos, p > 1 { pdfPage = p }
                mode = .pdf
            }
        } catch {
            guard !Task.isCancelled else { return }
            if row.paperId != nil, Self.isStartupLinking(error) {
                let wasPending = linkingPending
                reportTask?.cancel(); docId = nil; linkingPending = true; loaded = true; message = nil
                markEditing = nil
                if player.on { player.stop() }
                if !wasPending { mode = .pdf }
                return
            }
            loaded = true; message = error.localizedDescription
        }
    }

    private func attachPDF(_ document: PDFDocument?) {
        if let page = deskPDFPage {
            deskPDFPage = nil
            if mode == .pdf, pdfNonce == 0, pdfPage == nil, !hasExplicitJump {
                // Initial PDFKit layout may briefly report the cover. Do not
                // overwrite the saved position with that page or a stale index.
                pdfQuietUntil = Date().addingTimeInterval(0.8)
                if let document, page <= document.pageCount { pdfPage = page }
            }
        }
        pdf = document
    }

    func loadMode() async {
        do {
            if mode == .pdf, pdf == nil, !pdfLoading {
                pdfLoading = true; defer { pdfLoading = false }
                if let pid = row.paperId {
                    attachPDF(PDFDocument(data: try await API.data("paperlib/papers/\(pid)/pdf", pdfFile.map { ["file": $0] } ?? [:])))
                    if pdfVersions.isEmpty, let l = try? await API.get(PDFVersionList.self, "paperlib/papers/\(pid)/pdfs") { pdfVersions = l.items }
                }
                else if let id = docId { attachPDF(PDFDocument(data: try await API.data("docs/\(id)/pdf"))) }
                if pdfFile == nil { await loadPDFMarks() }
            }
            if mode == .digest, digest == nil, let pid = row.paperId { defer { digestLoaded = true }; digest = try await API.get(Digest.self, "paperlib/papers/\(pid)/digest") }
            // 不在书库里的文档（「加入 PDF」转换的）：摘要按文档存
            else if mode == .digest, digest == nil, let id = docId {
                defer { digestLoaded = true }
                if let d = try? await API.get(Digest.self, "docs/\(id)/digest") {
                    digest = d.summary == nil ? nil : d
                    if d.job?.state == "running" { docJob = d.job; watchDocDigest(id) }
                }
            }
        } catch { message = error.localizedDescription }
    }

    // 阅读进度：停下 1.5 秒后才送，进度由服务器决定（只升不降）
    func report(view: String, pos: Int, total: Int) {
        guard !linkingPending, let id = docId, total > 0 else { return }
        reportTask?.cancel()
        let queued = DispatchTime.now().uptimeNanoseconds
        reportTask = Task {
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled, store.acceptsProgress(id, queued: queued) else { return }
            if let r = try? await API.post(DocResult.self, "docs/\(id)/progress", body: ["view": view, "pos": pos, "total": total, "queued_ns": queued]) {
                guard !Task.isCancelled, docId == id, store.acceptsProgress(id, queued: queued) else { return }
                lastPos = "\(view)|\(pos)"
                progress = r.doc.progress ?? progress
                store.applyProgress(r.doc, to: row)
            }
        }
    }

    // 别的设备的改动落进了这一篇：重读笔记与高亮、PDF 批注、进度与阅读设置，不动画面的位置，不打断朗读。
    // 上次读到的地方变了而用户还停在开头（刚打开，没往下读）时，底部重新出现「上次读到」；读到中间时不提示，免得打扰
    func syncRefresh() async {
        guard let id = docId, loaded, !linkingPending else { return }
        if let now = try? await API.get(NoteList.self, "docs/\(id)/notes").notes, docId == id { notes = now }
        if marksLoaded, pdfFile == nil { if marksSaving > 0 { marksReload = true } else { await loadPDFMarks() } }
        guard let info = try? await API.get(DocInfo.self, "docs/\(id)"), docId == id else { return }
        progress = info.progress ?? progress
        store.applyDetail(info, to: row)
        heardSaved = Set((info.heard ?? []).flatMap { r in r.count == 2 && r[0] <= r[1] ? Array(r[0]...r[1]) : [] })
        let lang = info.lang ?? "all", skip = info.read_mode == "skip_empirical"
        let scopeChanged = lang != speakLang || skip != skipEmpirical
        if scopeChanged, !scopeBusy {
            empirical = Set(info.sections?.empirical ?? []); sectionsLabelled = info.sections != nil; parts = Self.partMap(info.sections)
            skipEmpirical = skip; speakLang = lang; expanded = []
        }
        // 正在朗读这一篇：朗读语言、阅读范围或声音被别的设备改了，片段要重取；朗读从正在读的这一段接着读
        if mine, scopeChanged || (info.voice.map { $0 != player.voice } ?? false) { await player.resync() }
        let pos = "\(info.last_view ?? "")|\(info.last_pos ?? 0)"
        guard pos != lastPos else { return }
        lastPos = pos
        let first = shownBlocks.first?.id ?? 0
        guard !mine, mode == .text, (visible.min() ?? first) <= first + 3 else { return }
        if info.last_view == "pdf", hasPDF, let page = info.last_pos, page > 1 { withAnimation { resume = .pdf(page) } }
        else if info.last_view == "text", let p = info.last_pos, p > 0, let blk = Draft.block(at: p, in: blocks), blk.id > (blocks.first?.id ?? 0) + 2 { withAnimation { resume = .text(blk.id) } }
    }

    func addNote(_ text: String, _ block: Block?, kind: String = "me") async {
        guard let id = docId else { return }
        var body: [String: Any] = ["kind": kind, "text": text]
        if let b = block {
            let quote = (kind == "me" ? noteQuote : nil) ?? b.shown
            body["anchor"] = ["b": stdB(b, quote), "t": String(quote.prefix(40))]
            if let h = blocks.last(where: { $0.isHeading && $0.id <= b.id }) { body["sec"] = h.text }
        }
        do {
            let n = try await API.post(NoteResult.self, "docs/\(id)/notes", body: body).note
            if !notes.contains(where: { $0.id == n.id }) { notes.insert(n, at: 0) }      // 一样的笔记已经有了：服务器回的是原来那一则
            noteTarget = nil; noteQuote = nil
        } catch { message = error.localizedDescription }
    }

    func editNote(_ n: Note, _ text: String) async {
        guard let id = docId else { return }
        if (try? await API.send(NoteResult.self, "PATCH", "docs/\(id)/notes/\(n.id)", body: ["text": text])) != nil {
            notes = (try? await API.get(NoteList.self, "docs/\(id)/notes").notes) ?? notes
        } else { message = "笔记保存失败" }
    }

    func removeNote(_ n: Note) async {
        guard let id = docId else { return }
        if (try? await API.send(NoteResult.self, "DELETE", "docs/\(id)/notes/\(n.id)")) != nil { notes.removeAll { $0.id == n.id } }
        else { message = "笔记删除失败" }
    }

    // 高亮这一段／取消：和网页版一样存成笔记（kind me、model highlight、text＝高亮的文字）
    func toggleHighlight(_ b: Block) async {
        guard let id = docId, !marking else { return }
        let old = notes.filter { $0.isHighlight && home($0) == b.b && BlockView.squeeze($0.text) == BlockView.squeeze(b.shown) }
        if !old.isEmpty { marking = true; for n in old { await removeNote(n) }; marking = false; return }
        var body: [String: Any] = ["kind": "me", "model": "highlight", "text": b.shown, "anchor": ["b": stdB(b, b.shown), "t": String(b.shown.prefix(40))]]
        if let h = blocks.last(where: { $0.isHeading && $0.id <= b.id }) { body["sec"] = h.text }
        await postMark(id, body)
    }
}

// 改一段译文：上面是原文（对照用），下面是可以改的译文
struct FixSheet: View {
    let fix: ReaderView.Fix
    let cancel: () -> Void
    let save: (String) -> Void
    @State private var text: String
    init(fix: ReaderView.Fix, cancel: @escaping () -> Void, save: @escaping (String) -> Void) {
        self.fix = fix; self.cancel = cancel; self.save = save
        _text = State(initialValue: fix.old)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("修改译文").font(.headline)
            if let en = fix.source {
                ScrollView { Text(Typo.mix(en, size: 12.5)).font(.reading(12.5)).foregroundStyle(.secondary).lineSpacing(3).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(maxHeight: 150)
            }
            if !fix.missing.isEmpty { Text("译文中未找到：" + fix.missing.joined(separator: "、")).font(.system(size: 12)).foregroundStyle(.orange).textSelection(.enabled) }
            TextEditor(text: $text).font(.system(size: 14)).lineSpacing(4).frame(height: 200)
                .scrollContentBackground(.hidden).padding(6).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            HStack {
                Spacer()
                Button("取消") { cancel() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    let t = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
                    if t.isEmpty || t == fix.old { cancel() } else { save(t) }
                }
                .buttonStyle(.borderedProminent).keyboardShortcut(.return, modifiers: .command)
            }
        }
        .padding(20).frame(width: 560)
    }
}

// ----- 笔记：列表、写一条、点引文回到原文 -----
// 右栏的题录（B1、B8）：书目的各栏、标签、所属项目、各种稿的有无、书目自带的摘要。只显示，不在这里改
struct MetaPanel: View {
    @EnvironmentObject var store: Store
    let paperId: String?
    let row: Row
    @State private var meta: PaperMeta?
    @State private var inCollections: [PaperCollections.One] = []      // 这篇在哪些主题、项目里
    @State private var links: CiteLinks?                               // 库内的引用关系（L5）
    @State private var related: [RelatedPapers.Item] = []              // 相关文献（L6）
    @State private var linksOpen: Set<String> = []                     // 展开了哪几栏
    @State private var failed: String?
    var body: some View {
        Group {
            if paperId == nil {
                basicMetadata
            }
            else if let m = meta {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        field("题名", m.title.map(Row.displayTitle))
                        field("中文题名", m.title_zh.map(Row.displayTitle))
                        field("作者", m.authors)
                        field("年份", m.year.flatMap { $0 == 0 ? nil : String($0) })
                        field("类型", m.type_label == "未分类" ? nil : m.type_label)          // 没有类型（普通文件夹书库的文献）：不显示占位
                        field("出处", m.source_line ?? m.journal)
                        field("卷期页", volumeLine(m))
                        if let d = m.doi, !d.isEmpty {
                            VStack(alignment: .leading, spacing: 3) {
                                label("DOI")
                                Button { if let u = URL(string: "https://doi.org/" + d) { NSWorkspace.shared.open(u) } } label: {
                                    Text(d).font(.system(size: 12)).foregroundStyle(.tint).multilineTextAlignment(.leading).textSelection(.enabled)
                                }.buttonStyle(.plain).help("在浏览器中打开")
                            }
                        }
                        bookPart(m)
                        chips("标签", m.tags, \.libTags)
                        chips("研究方法", m.method_tags, \.libMethods)
                        chips("所属项目", m.projects, \.libProjects)
                        projectRoles(m)
                        collectionsPart
                        linksPart
                        if let h = m.has {
                            VStack(alignment: .leading, spacing: 3) {
                                label("已有内容")
                                let availability = have(h)
                                Text(availability.present).font(.system(size: 12))
                                    .fixedSize(horizontal: false, vertical: true)
                                    .help(availability.detail).accessibilityLabel(availability.detail)
                            }
                        }
                        if let a = m.abstract, !((a.en ?? "") + (a.zh ?? "")).isEmpty {
                            VStack(alignment: .leading, spacing: 5) {
                                label("摘要")
                                if let zh = a.zh, !zh.isEmpty { Text(Typo.mix(zh, size: 12.5)).font(.reading(12.5)).lineSpacing(4).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
                                if let en = a.en, !en.isEmpty { Text(Typo.mix(en, size: 12)).font(.reading(12)).foregroundStyle(.secondary).lineSpacing(3).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
                            }
                        }
                        field("书库 ID", m.id)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.vertical, 12)
                }
            }
            else if let f = failed { Hint(title: "题录加载失败", text: f) }
            else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .task(id: paperId) {
            meta = nil; failed = nil; inCollections = []; links = nil; related = []; linksOpen = []
            guard let pid = paperId else { return }
            do {
                let record = try await API.get(PaperMeta.self, "paperlib/papers/\(pid)")
                try Task.checkCancellation()
                meta = record
            } catch {
                if !Task.isCancelled { failed = error.localizedDescription }
                return
            }
            let groups = try? await API.get(PaperCollections.self, "paperlib/papers/\(pid)/collections")
            guard !Task.isCancelled else { return }
            inCollections = (groups?.collections ?? []).filter { $0.kind != "list" }
            let citations = try? await API.get(CiteLinks.self, "paperlib/papers/\(pid)/cited-by")
            guard !Task.isCancelled else { return }
            links = citations
            let suggestions = try? await API.get(RelatedPapers.self, "paperlib/papers/\(pid)/related", ["limit": "12"])
            guard !Task.isCancelled else { return }
            related = suggestions?.items ?? []
        }
    }
    private var basicMetadata: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                field("题名", Row.displayTitle(row.title))
                field("中文题名", row.titleZh.map(Row.displayTitle))
                field("作者与年份", row.byline)
                field("出处", row.journal)
                field("已有内容", [row.hasPDF ? "PDF" : nil, row.hasDraft ? "阅读稿" : nil,
                               row.hasSummary ? "速读稿" : nil].compactMap { $0 }.joined(separator: "、"))
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.vertical, 12)
        }
    }
    func label(_ t: String) -> some View { Text(t).font(.system(size: 10.5, weight: .medium)).foregroundStyle(.secondary) }
    // 打开书库里的另一篇（所属的书、书里的某一章）
    func open(_ id: String, _ title: String?, _ titleZh: String?, doc: String? = nil) {
        store.selection = Row(id: id, title: title ?? id, titleZh: (titleZh ?? "").isEmpty ? nil : titleZh, byline: "", journal: nil, hasPDF: true, hasDraft: true, hasSummary: false,
                              state: nil, progress: 0, paperId: id, docId: doc)
    }
    // 书与章节（K4）：章节写明所属的书，可以到上一章、下一章；书和章节都列出各章，点一章进去
    // 库内的引用关系与相关文献（L5、L6）：三栏默认收起，标题上有篇数；点一篇即打开
    @ViewBuilder var linksPart: some View {
        let by = links?.cited_by ?? [], out = links?.cites ?? []
        if !by.isEmpty { linkList("cited", "被书库中的文献引用", by.map { ($0.id, $0.title, $0.title_zh, $0.doc_id, [$0.authors ?? "", $0.year.map(String.init) ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")) }) }
        if !out.isEmpty { linkList("cites", "引用的书库文献", out.map { ($0.id, $0.title, $0.title_zh, $0.doc_id, [$0.authors ?? "", $0.year.map(String.init) ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")) }) }
        if !related.isEmpty {
            linkList("related", "相关文献", related.map { r in
                let why = [(r.shared_refs ?? 0) > 0 ? "共同参考文献 \(r.shared_refs ?? 0) 篇" : "", (r.co_cited ?? 0) > 0 ? "被共同引用 \(r.co_cited ?? 0) 次" : ""].filter { !$0.isEmpty }.joined(separator: "，")
                return (r.id, r.title, r.title_zh, r.doc_id, why)
            })
        }
    }
    func linkList(_ key: String, _ name: String, _ items: [(id: String, title: String, zh: String?, doc: String?, note: String)]) -> some View {
        let open = linksOpen.contains(key)
        return VStack(alignment: .leading, spacing: 5) {
            Button { if open { linksOpen.remove(key) } else { linksOpen.insert(key) } } label: {
                HStack(spacing: 4) {
                    label(name + "（\(items.count)）")
                    Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open {
                ForEach(items, id: \.id) { it in
                    Button { self.open(it.id, it.title, it.zh, doc: it.doc) } label: {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(Typo.mix(it.title, size: 12)).font(.reading(12)).foregroundStyle(.tint).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                            if !it.note.isEmpty { Text(it.note).font(.system(size: 10.5)).foregroundStyle(.secondary).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
    // 这篇在哪些主题、项目里（L2）：点一个就去看那个集合
    @ViewBuilder var collectionsPart: some View {
        if !inCollections.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                label("所属主题与项目")
                ForEach(inCollections) { c in
                    Button { if let x = store.collection(c.id) { store.browse(collection: x, keepPaper: true) } } label: {
                        Text((CollectionInfo.kindNames[c.kind] ?? "集合") + "｜" + c.name + (c.via == "rule" ? "（条件匹配）" : ""))
                            .font(.system(size: 11.5)).foregroundStyle(.tint).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
    // 这篇在各项目里的角色（A5）
    @ViewBuilder func projectRoles(_ m: PaperMeta) -> some View {
        let rs = (m.project_roles ?? [:]).sorted { $0.key < $1.key }
        if !rs.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                label("在研究项目中的角色")
                ForEach(rs, id: \.key) { r in
                    Text(r.key + "：" + r.value).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            }
        }
    }
    @ViewBuilder func bookPart(_ m: PaperMeta) -> some View {
        // 所属的书不在库里、库里只有这一章时：没有什么可列的
        if let list = m.chapters, !list.isEmpty, m.book != nil || list.count > 1 || list[0].id != m.id {
            let at = list.firstIndex { $0.id == m.id }
            VStack(alignment: .leading, spacing: 6) {
                if let b = m.book {
                    label("所属图书")
                    Button { open(b.id, b.title, b.title_zh) } label: {
                        Text(Typo.mix(b.title ?? b.id, size: 12.5)).font(.reading(12.5)).foregroundStyle(.tint).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    }.buttonStyle(.plain).help("打开全书")
                    if let i = at {
                        HStack(spacing: 12) {
                            Button("上一章") { let c = list[i - 1]; open(c.id, c.title, c.title_zh, doc: c.doc_id) }.disabled(i == 0)
                            Button("下一章") { let c = list[i + 1]; open(c.id, c.title, c.title_zh, doc: c.doc_id) }.disabled(i >= list.count - 1)
                        }
                        .controlSize(.small)
                    }
                }
                label(m.book == nil && at == nil ? "各章（已读 \(m.chapters_done ?? 0) / \(list.count) 章）" : "本书各章（已读 \(m.chapters_done ?? 0) / \(list.count) 章）")
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(list) { c in
                        let here = c.id == m.id
                        Button { if !here { open(c.id, c.title, c.title_zh, doc: c.doc_id) } } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(c.idx.flatMap { $0 >= 0 ? "\($0 + 1)" : nil } ?? "·").font(.system(size: 10.5)).monospacedDigit().foregroundStyle(.secondary).frame(width: 18, alignment: .trailing)
                                Text(Typo.mix(c.title ?? c.id, size: 12)).font(.reading(12)).foregroundStyle(here ? .primary : .secondary).fontWeight(here ? .semibold : .regular)
                                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 6)
                                Text(c.read_state == "done" ? "已读" : c.read_state == "reading" ? ((c.progress ?? 0) > 0 ? "\(c.progress ?? 0)%" : "在读") : "")
                                    .font(.system(size: 10.5)).monospacedDigit().foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 4).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }
    @ViewBuilder func field(_ name: String, _ value: String?) -> some View {
        if let v = value, !v.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                label(name)
                Text(Typo.mix(v, size: 12.5)).font(.reading(12.5)).lineSpacing(2.5).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
    // 点一个标签：回到文献库并按它筛选
    @ViewBuilder func chips(_ name: String, _ items: [String]?, _ list: ReferenceWritableKeyPath<Store, [String]>) -> some View {
        if let items, !items.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                label(name)
                ChipFlow(spacing: 4) {
                    ForEach(items, id: \.self) { t in MiniChip(text: t, on: store[keyPath: list].contains(t)) { store.toggle(list, t) } }
                }
            }
        }
    }
    func volumeLine(_ m: PaperMeta) -> String? {
        var parts: [String] = []
        if let v = m.volume, !v.isEmpty { parts.append("第 \(v) 卷") }
        if let i = m.issue, !i.isEmpty { parts.append("第 \(i) 期") }
        if let p = m.pages, !p.isEmpty { parts.append("第 \(p) 页") }
        return parts.isEmpty ? nil : parts.joined(separator: "，")
    }
    func have(_ h: PaperMeta.Has) -> (present: String, detail: String) {
        let all: [(String, Bool?)] = [("PDF", h.pdf), ("全文", h.fulltext), ("阅读稿", h.bilingual), ("速读稿", h.summary), ("论断", h.claims), ("书库笔记", h.notes)]
        let yes = all.filter { $0.1 == true }.map { $0.0 }, no = all.filter { $0.1 != true }.map { $0.0 }
        let present = yes.isEmpty ? "仅有题录" : yes.joined(separator: "、")
        return (present, present + (no.isEmpty ? "" : "\n缺少：" + no.joined(separator: "、")))
    }
}

// Selection context for a note or question. Keep the full quotation available.
struct ReadingQuote: View {
    let text: String
    var lines: Int = 2
    var body: some View {
        Text(verbatim: text.replacingOccurrences(of: "\n", with: " "))
            .font(.system(size: 12)).lineLimit(lines).lineSpacing(2)
            .foregroundStyle(.secondary).multilineTextAlignment(.leading)
            .padding(.leading, 9).padding(.vertical, 1)
            .overlay(alignment: .leading) { Capsule().fill(LibraryStyle.accent.opacity(0.56)).frame(width: 2) }
            .accessibilityLabel("引用段落，\(text)").help(text)
    }
}

struct NotesPanel: View {
    let notes: [Note]
    let target: Block?
    var quote: String? = nil      // 引的是划选的哪几个字
    let blocks: [Block]
    var canWrite = true
    var edit: (Note, String) -> Void = { _, _ in }
    let add: (String, Block?) -> Void
    let remove: (Note) -> Void
    let open: (Note) -> Void
    @State private var draft = ""
    @State private var deleting: Note?
    @State private var editing: Note?
    @State private var editText = ""

    func saveDraft() {
        guard canWrite else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        add(text, target); draft = ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                if let t = target {
                    ReadingQuote(text: quote ?? t.shown)
                }
                TextEditor(text: $draft).font(.system(size: 13)).frame(height: 68)
                    .scrollContentBackground(.hidden).padding(6)
                    .accessibilityLabel("笔记内容")
                    .background(LibraryStyle.sheet, in: RoundedRectangle(cornerRadius: 9))
                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(LibraryStyle.rule))
                HStack {
                    Spacer()
                    Button("保存笔记") { saveDraft() }
                        .buttonStyle(.borderedProminent).controlSize(.small).tint(LibraryStyle.accent)
                        .disabled(!canWrite || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .keyboardShortcut(.return, modifiers: .command)
                }
            }
            .padding(.horizontal, 16).padding(.top, 6).padding(.bottom, 10)
            Divider()
            if notes.isEmpty {
                Hint(title: "这份阅读稿暂无笔记或高亮")
            } else {
                List(notes) { n in
                    VStack(alignment: .leading, spacing: 5) {
                        if let t = n.anchor?.t, !t.isEmpty {
                            Button { open(n) } label: {
                                ReadingQuote(text: t)
                            }.buttonStyle(.plain).disabled(n.anchor?.moved == "lost")
                                .accessibilityHint(n.anchor?.moved == "lost" ? "未能定位原段落" : "跳转到本段")
                        }
                        if let m = n.anchor?.moved {
                            if m == "lost" {
                                Label("未能定位原段落", systemImage: "exclamationmark.triangle")
                                    .font(.callout.weight(.medium)).foregroundStyle(.red)
                            } else {
                                DisclosureGroup("译文已更新") {
                                    Text(n.isHighlight ? "已保留原高亮文字。新译文未标色。" : "已定位到对应段落。原引文与当前译文不同。")
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .font(.callout).foregroundStyle(.secondary).tint(LibraryStyle.accent)
                            }
                            if n.isHighlight { Text(n.text).font(.system(size: 13)).textSelection(.enabled) }
                        }
                        if !n.isHighlight {
                            Text(n.text).font(.system(size: 13)).lineSpacing(3).textSelection(.enabled)
                        }
                        HStack(spacing: 5) {
                            if n.isHighlight {
                                Image(systemName: "highlighter").foregroundStyle(.orange)
                                    .accessibilityLabel("高亮").help("高亮")
                            } else if n.kind == "ai" {
                                Image(systemName: "bubble.left").accessibilityLabel("AI 回答").help("来自问 AI")
                            }
                            if let s = n.sec, !s.isEmpty { Text(s).lineLimit(1).help(s) }
                        }
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 6)
                    .listRowBackground(Color.clear)
                    .contextMenu {
                        Button("跳转到本段") { open(n) }.disabled(n.anchor?.moved == "lost")
                        if !n.isHighlight { Button("编辑笔记…") { guard canWrite else { return }; editText = n.text; editing = n }.disabled(!canWrite) }
                        Button(n.isHighlight ? "取消高亮" : "删除笔记…", role: .destructive) { guard canWrite else { return }; if n.isHighlight { remove(n) } else { deleting = n } }.disabled(!canWrite)
                    }
                }
                .listStyle(.plain).scrollContentBackground(.hidden)
                .confirmationDialog("删除此笔记？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
                    Button("删除", role: .destructive) { if canWrite, let n = deleting { remove(n) } }.disabled(!canWrite)
                    Button("取消", role: .cancel) {}
                }
                .sheet(item: $editing) { n in
                    VStack(alignment: .leading, spacing: 12) {
                        Text("编辑笔记").font(.headline)
                        TextEditor(text: $editText).font(.system(size: 13)).frame(width: 420, height: 180)
                            .scrollContentBackground(.hidden).padding(6).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
                        HStack { Spacer(); Button("取消") { editing = nil }.keyboardShortcut(.cancelAction)
                            Button("保存") { guard canWrite else { return }; let t = editText.trimmingCharacters(in: .whitespacesAndNewlines); if !t.isEmpty { edit(n, t) }; editing = nil }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(!canWrite) }
                    }
                    .padding(20)
                }
            }
        }
    }
}

extension TextReader {
    // 正文一段的右键菜单：划选了文字时，先列针对所选的几项
    // onText：这份菜单是不是文字控件要的（点在字上或字旁）；段落四周的空白处要的不是
    func textMenu(_ b: Block, _ sel: String?, onText: Bool = true) -> [MenuEntry?] {
        var out: [MenuEntry?] = []
        if let sel {
            out += [MenuEntry(title: "高亮所选") { onSelection("highlight", b, sel) },
                    MenuEntry(title: "译成中文") { onSelection("translate", b, sel) },
                    MenuEntry(title: "就所选内容问 AI…") { onSelection("ask", b, sel) },
                    MenuEntry(title: "为所选内容添加笔记…") { onSelection("note", b, sel) },
                    MenuEntry(title: "复制") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(sel, forType: .string) }, nil]
        }
        if b.kind == .para || b.kind == .pair { out.append(MenuEntry(title: (highlights[b.b] ?? []).contains { BlockView.squeeze($0) == BlockView.squeeze(b.shown) } ? "取消高亮" : "高亮本段") { toggleHighlight(b) }) }
        // 这一段里划选过的高亮：一处一项，可以单独取消
        for t in (highlights[b.b] ?? []) where BlockView.squeeze(t) != BlockView.squeeze(b.shown) {
            out.append(MenuEntry(title: "取消高亮「\(t.prefix(14))\(t.count > 14 ? "…" : "")」") { removeHighlight(b, t) })
        }
        // 朗读只有一项，看点在哪里：点在字上（中文、英文都算）从那一句读起；点在段落里的空白处从这一段读起；标题、图、表从这里读起
        if b.kind == .para || b.kind == .pair {
            if onText, let s = SelTextView.clickedSentence { out.append(MenuEntry(title: "从本句开始朗读") { speakSentence(b, s) }) }
            else { out.append(MenuEntry(title: "从本段开始朗读") { speak(b) }) }
        } else { out.append(MenuEntry(title: "从此处开始朗读") { speak(b) }) }
        out += [
                MenuEntry(title: "问 AI…") { askAbout(b) },
                MenuEntry(title: "添加笔记…") { addNote(b) }]
        if b.kind != .image {
            out.append(MenuEntry(title: "复制本段") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString([b.text, b.kind == .pair ? b.other : nil].compactMap { $0 }.joined(separator: "\n\n"), forType: .string)
            })
        }
        if b.kind == .pair || (b.kind == .para && Draft.isCJK(b.text)) { out.append(MenuEntry(title: "修改译文…") { editText(b) }) }
        if let p = b.page { out.append(MenuEntry(title: "跳转到 PDF 第 \(p) 页") { openPage(p) }) }
        return out
    }
}

// Width changes belong to the split layout. They must not publish state back
// into ReaderView and rebuild its toolbar, menus and reading actions each frame.
private struct ReaderInspectorToggle: View {
    @AppStorage("showSide") private var showSide = false
    var body: some View {
        Button {
            if ReaderPhaseTrace.enabled { ReaderPhaseTrace.mark("sidebar.right.toolbar.begin", flag: !showSide) }
            withAnimation(.snappy(duration: 0.34)) { showSide.toggle() }
            if ReaderPhaseTrace.enabled { ReaderPhaseTrace.mark("sidebar.right.toolbar.end", flag: showSide) }
        } label: { Label(showSide ? "隐藏阅读侧栏" : "显示阅读侧栏", systemImage: "list.bullet.rectangle") }
        .help(showSide ? "隐藏阅读侧栏（⌃⌘I）" : "题录、目录、笔记与问 AI（⌃⌘I）")
    }
}

private struct ReaderStageLayout<Content: View, Inspector: View>: View {
    let ownerID: String
    let content: Content
    let inspector: Inspector
    @AppStorage("showSide") private var showSide = false
    @AppStorage("inspWidth") private var inspectorWidth = 256.0
    init(ownerID: String, @ViewBuilder content: () -> Content, @ViewBuilder inspector: () -> Inspector) {
        self.ownerID = ownerID
        self.content = content()
        self.inspector = inspector()
    }
    var body: some View {
        let _ = ReaderPhaseTrace.enabled ? ReaderPhaseTrace.mark("reader.split.body", flag: showSide) : ()
        GeometryReader { geometry in
            let available = Double(geometry.size.width)
            let _ = ReaderPhaseTrace.enabled ? ReaderPhaseTrace.mark("reader.split.proposal", value: available, flag: showSide) : ()
            let floats = ReadingLayout.floatsInspector(available)
            let width = floats ? min(260, max(220, available - 100)) : min(max(220, inspectorWidth), max(220, available - 360))
            Columns {
                content
                if showSide {
                    if !floats {
                        Grip(width: Binding(get: { width }, set: { inspectorWidth = $0 }), range: 220...max(220, min(900, available - 360)), flip: true)
                            .transition(.offset(x: width + 1)).col(1).zIndex(3)
                    }
                    inspector
                        .frame(width: width)
                        .background { LibraryStyle.sidebar.ignoresSafeArea(edges: .top) }
                        .overlay(alignment: .leading) { if floats { Divider() } }
                        .offset(x: floats ? -width : 0)
                        .transition(.move(edge: .trailing)).col(floats ? 0 : width).zIndex(3)
                }
            }.clipped()
        }
        .animation(.snappy(duration: 0.34), value: showSide)
        .onChange(of: showSide, initial: true) { _, visible in
            ReaderHub.shared.updateSide(owner: ownerID, visible: visible)
        }
    }
}

// ----- 文本：题录、章节标题、成对的原文与译文、图片、表格、脚注、页边的页码 -----
private struct ReadingHeader: View {
    let row: Row
    let title: String
    let translation: String?
    let width: CGFloat

    var body: some View {
        let size = ReadingLayout.titleSize(width)
        VStack(alignment: .leading, spacing: 0) {
            if let journal = row.journal, !journal.isEmpty {
                Text(verbatim: journal)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(LibraryStyle.accent)
                    .lineLimit(2).help(journal).padding(.bottom, 10)
            }
            Text(Typo.mix(title, size: size, weight: .semibold))
                .font(.reading(size, weight: .semibold)).lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true).help(title)
                .foregroundStyle(LibraryStyle.ink)
                .accessibilityAddTraits(.isHeader)
            if let translation, !translation.isEmpty, translation != title {
                Text(Typo.mix(translation, size: 18)).font(.reading(18))
                    .foregroundStyle(.primary.opacity(0.75)).lineSpacing(4).padding(.top, 10)
            }
            HStack(spacing: 12) {
                if !row.byline.isEmpty { Text(row.byline).font(.system(size: 13)).foregroundStyle(.secondary) }
                RatingDots(row: row).padding(.leading, row.byline.isEmpty ? -2.5 : 0)
            }
            .padding(.top, 14)
            Rectangle().fill(LibraryStyle.rule).frame(height: 1).padding(.top, 18)
        }
    }
}

struct TextReader: View {
    var notice: AnyView? = nil      // 题录下面的一行提醒（数字需核对）
    var noticeRevision: Int = 0
    var flagged: Set<Int> = []      // 数字要核对的块（页边标一个橙色的小三角）
    var footer: AnyView? = nil      // 正文末尾的一行（重新生成阅读稿）
    let title: String
    let titleZh: String?
    let row: Row
    let docId: String?
    let blocks: [Block]
    let notedBlocks: Set<Int>
    let highlights: [Int: [String]]
    let query: String
    let empirical: Set<String>
    let folded: Set<Int>
    var anchorSuccessors: [String: String] = [:]
    let position: ReaderBlockPosition
    @Binding var jump: Int?
    var onVisible: (Set<Int>) -> Void = { _ in }
    let openPage: (Int) -> Void
    let addNote: (Block) -> Void
    let speaking: Range<Int>?
    var sentence: (b: Int, text: String)? = nil
    let speak: (Block) -> Void
    var speakSentence: (Block, String) -> Void = { _, _ in }
    var askAbout: (Block) -> Void = { _ in }
    var onSelection: (String, Block, String) -> Void = { _, _, _ in }      // 动作（highlight／translate／ask／note）、哪一段、划选的文字
    let toggleHighlight: (Block) -> Void
    var removeHighlight: (Block, String) -> Void = { _, _ in }
    var editText: (Block) -> Void = { _ in }
    let toggleFold: (Block) -> Void
    @AppStorage("fontSize") private var fontSize = 17.0
    @AppStorage("showEnglish") private var showEnglish = true
    @AppStorage("lineWidth") private var lineWidth = 660.0
    @AppStorage("cjkFont") private var cjkFont = "serif"
    @EnvironmentObject private var ratings: Ratings
    @Environment(\.colorScheme) private var colorScheme
    @State private var navigation: ReaderBlockJump?
    @State private var navigationToken: UInt64 = 0
    @State private var scrollSpot = TextReaderSpot()

    private func revision(_ values: AnyHashable...) -> UInt64 {
        var hash = Hasher()
        for value in values { hash.combine(value) }
        return UInt64(bitPattern: Int64(hash.finalize()))
    }
    private func navigate(_ id: Int) {
        navigationToken &+= 1
        navigation = ReaderBlockJump(token: navigationToken, target: .id(String(id)))
    }
    private func hosted<V: View>(_ content: V) -> AnyView {
        AnyView(content.environmentObject(ratings).environment(\.colorScheme, colorScheme).textSelection(.enabled))
    }
    private func header(_ width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ReadingHeader(row: row, title: title, translation: titleZh, width: width)
                .padding(.bottom, notice != nil ? 12 : (blocks.first?.isHeading == true ? 4 : 22))
            if let notice { notice.padding(.bottom, 20) }
        }
    }
    private var viewportRows: [ReaderBlockRow] {
        var result = [ReaderBlockRow(id: "__header", revision: revision(row.id, row.docId, row.paperId, title, titleZh, row.journal, row.byline, noticeRevision, notice != nil, blocks.first?.isHeading), estimatedHeight: 230, render: { width in hosted(header(width)) })]
        for b in blocks {
            // 不含标准序号的块（分隔线、界面加的「注释」标题）的 b 借的是后一块的，不跟着显示后一块的笔记与高亮。
            // 脚注在稿里夹在正文中间、界面上放在末尾：正在读的一段跨过它们时不算读到脚注，只有从脚注本身读起才算
            let view = BlockView(block: b, docId: docId, fontSize: fontSize, showEnglish: showEnglish,
                                 noted: !b.span.isEmpty && notedBlocks.contains(b.b), flagged: flagged.contains(b.id),
                                 marks: b.span.isEmpty ? [] : highlights[b.b] ?? [], query: query,
                                 empirical: b.isHeading && empirical.contains(b.rawHeading), folded: folded.contains(b.id),
                                 speaking: speaking.map { b.kind == .footnote ? b.isAt($0.lowerBound) : b.within($0) } ?? false, cjkFont: cjkFont,
                                 saying: b.isAt(sentence?.b) ? sentence?.text : nil,
                                 menu: { sel in textMenu(b, sel) }, openPage: openPage, toggleFold: { toggleFold(b) })
            let version = revision(b, view.empirical, view.folded)
            result.append(ReaderBlockRow(id: String(b.id), revision: version, estimatedHeight: b.isHeading ? 90 : 300, render: { _ in
                hosted(view.equatable().contextMenu {
                    ForEach(Array(textMenu(b, nil, onText: false).enumerated()), id: \.offset) { _, entry in
                        if let entry { Button(entry.title, action: entry.run) } else { Divider() }
                    }
                })
            }))
        }
        if let footer {
            result.append(ReaderBlockRow(id: "__footer", revision: revision(row.hasDraft, row.hasSummary), estimatedHeight: 100, render: { _ in
                hosted(VStack(alignment: .leading, spacing: 0) {
                    Divider().padding(.top, 20).padding(.bottom, 14)
                    footer
                })
            }))
        }
        return result
    }
    var body: some View {
        let rows = viewportRows
        let snapshot = revision(rows.map { $0.id }, rows.map { $0.revision })
        let typography = revision(fontSize, showEnglish, cjkFont)
        GeometryReader { geometry in
            ReaderBlockViewport(documentID: docId ?? row.id, snapshotVersion: snapshot,
                                layoutVersion: typography, renderVersion: revision(snapshot, colorScheme == .dark, notedBlocks, flagged, highlights, query, speaking, sentence?.b, sentence?.text),
                                rows: rows, maximumWidth: lineWidth, position: position, jump: navigation, anchorSuccessors: anchorSuccessors,
                                textIdentity: { ($0 as? SelTextView)?.anchorID }, onVisible: { ids in
                let visible = ids.compactMap(Int.init)
                KnobProbe.seen += 1; KnobProbe.top = visible.min() ?? -1
                if let id = visible.min(), let index = blocks.firstIndex(where: { $0.id == id }), index != scrollSpot.top { scrollSpot.top = index }
                onVisible(Set(visible))
            })
            .frame(minWidth: 0)
            .overlay(alignment: .trailing) {
                TextReaderScroller(spot: scrollSpot, count: blocks.count) { index, _ in
                    if blocks.indices.contains(index) { navigate(blocks[index].id) }
                }
                .padding(.trailing, max(0, (geometry.size.width - max(200, min(lineWidth, geometry.size.width - 104)) - 104) / 2) + 12)
            }
        }
        .onChange(of: jump, initial: true) { _, id in
            guard let id else { return }
            navigate(id); jump = nil
        }
        .onChange(of: "\(fontSize)|\(showEnglish)|\(cjkFont)") { _, _ in
            Typo.prewarm(blocks, size: fontSize, english: showEnglish)
        }
    }
}

// Only the small scroll indicator observes scroll position; moving through a
// long book must not reconstruct every block's rendering closure each time.
@MainActor private final class TextReaderSpot: ObservableObject { @Published var top = 0 }
private struct TextReaderScroller: View {
    @ObservedObject var spot: TextReaderSpot
    let count: Int
    let go: (Int, Bool) -> Void
    var body: some View { JumpScroller(count: count, top: spot.top, go: go) }
}

// 正文页的滑块。平时不显示；卷动时、鼠标移到它那一条上时出现。按住拖动＝按比例跳到第几块
struct JumpScroller: View {
    let count: Int
    let top: Int
    let go: (_ index: Int, _ final: Bool) -> Void
    @State private var hover = false
    @State private var dragAt: CGFloat? = nil
    @State private var sent = -1
    @State private var moved = false
    @State private var fade: Task<Void, Never>? = nil

    var body: some View {
        GeometryReader { g in
            let h = g.size.height
            let knob = min(h / 3, max(30, h * 10 / CGFloat(max(count, 1))))
            let span = max(1, h - knob)
            let frac = dragAt ?? (count > 1 ? CGFloat(top) / CGFloat(count - 1) : 0)
            ZStack(alignment: .top) {
                Color.clear
                Capsule().fill(Color.primary.opacity(dragAt != nil ? 0.5 : hover ? 0.4 : 0.28))
                    .frame(width: hover || dragAt != nil ? 9 : 6, height: knob)
                    .offset(y: frac * span)
                    .opacity(hover || dragAt != nil || moved ? 1 : 0)
                    .animation(.easeOut(duration: 0.15), value: hover)
            }
            .frame(width: 14)
            .contentShape(Rectangle())
            .onHover { hover = $0 }
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in
                    let f = min(1, max(0, (v.location.y - knob / 2) / span))
                    dragAt = f
                    let i = Int((f * CGFloat(max(0, count - 1))).rounded())
                    if i != sent { sent = i; go(i, false) }
                }
                .onEnded { _ in if sent >= 0 { go(sent, true) }; dragAt = nil; sent = -1 })
        }
        .frame(width: 14)
        .onChange(of: top) { _, _ in
            moved = true
            fade?.cancel()
            fade = Task { try? await Task.sleep(for: .milliseconds(1200)); if !Task.isCancelled { withAnimation(.easeOut(duration: 0.3)) { moved = false } } }
        }
        .accessibilityLabel("滚动位置")
    }
}

// 正文各块的竖排。一次全排出来：高度是实的，拖滚动条滑块时不用反复估全文高度（懒加载时估出来的高度来回变，滑块对不上位置）。
// 块特别多的（整本书）仍用懒加载，免得打开太慢、太占内存。READER_LAZY=1（开发用，对照试验）一律懒加载
enum BlockStackLimit {
    // 默认懒加载（-1）：一次全排在改窗口宽度、拖分栏线时每一步都要重排全文，发涩。READER_EAGER=1（开发用，对照）才全排，READER_EAGERMAX 定全排的上限
    static let value: Int = ProcessInfo.processInfo.environment["READER_EAGER"] == nil ? -1 : Int(ProcessInfo.processInfo.environment["READER_EAGERMAX"] ?? "") ?? 800
    static var lazy: Bool { value < 0 }
}
struct BlockStack<C: View>: View {
    var count = 0
    @ViewBuilder var content: () -> C
    var body: some View {
        if count <= BlockStackLimit.value { VStack(alignment: .leading, spacing: 0, content: content).scrollTargetLayout() }
        else { LazyVStack(alignment: .leading, spacing: 0, content: content).scrollTargetLayout() }
    }
}

// 题目上面的一行小字：期刊名，小号大写（照 Reeder 的来源行）。没有期刊名就不画
struct Kicker: View {
    let text: String?
    var size = 11.0
    var body: some View {
        if let t = text, !t.isEmpty {
            Text(t.uppercased()).font(.system(size: size, weight: .medium)).kerning(0.4).foregroundStyle(.secondary)
                .lineLimit(6).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct BlockView: View, Equatable {
    // 只比数据，不比闭包：父视图重算时，数据没变的块整个跳过（闭包里用到的会变的东西都已经在这些字段里）
    static func == (a: BlockView, b: BlockView) -> Bool {
        a.block == b.block && a.docId == b.docId && a.fontSize == b.fontSize && a.showEnglish == b.showEnglish && a.noted == b.noted && a.flagged == b.flagged
            && a.marks == b.marks && a.query == b.query && a.empirical == b.empirical && a.folded == b.folded && a.speaking == b.speaking
            && a.cjkFont == b.cjkFont && a.saying == b.saying
    }
    let block: Block
    let docId: String?
    let fontSize: Double
    let showEnglish: Bool
    let noted: Bool
    var flagged = false          // 这一段的数字要核对
    let marks: [String]          // 这一块里高亮的文字
    let query: String            // 正在找的字
    let empirical: Bool          // 跳过实证时：这个标题是实证章节
    let folded: Bool
    var speaking = false       // 正在朗读这一段
    var cjkFont = "sans"       // 只为了设置一改就重画
    var saying: String? = nil  // 正在读的那一句（在这一块里）
    var menu: (String?) -> [MenuEntry?] = { _ in [] }      // 正文的右键菜单（参数是划选的文字）
    let openPage: (Int) -> Void
    let toggleFold: () -> Void

    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(alignment: .leading) { if speaking { Rectangle().fill(Color.accentColor).frame(width: 2.5).offset(x: -8).padding(.bottom, block.isHeading ? 12 : 22) } }
            .overlay(alignment: .topLeading) {
                VStack(alignment: .trailing, spacing: 4) {
                    if let p = block.page {
                        Button("p. \(p)") { openPage(p) }
                            .buttonStyle(.plain).font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                            .lineLimit(1).minimumScaleFactor(0.85)
                            .help("跳转到 PDF 第 \(p) 页").accessibilityLabel("跳转到 PDF 第 \(p) 页")
                    }
                    if flagged { Image(systemName: "exclamationmark.triangle").font(.system(size: 10)).foregroundStyle(.orange).help("数字与原文不符") }
                    if noted { Image(systemName: "note.text").font(.system(size: 10)).foregroundStyle(.tint).help("有笔记") }
                }
                .frame(width: 35, alignment: .trailing).offset(x: -46, y: block.isHeading ? 26 : 4)
            }
    }

    // 段落开头的「Abstract」「摘要」「Keywords」「关键词」拿出来当小标签
    nonisolated static func lead(_ s: String) -> (label: String?, text: String) {
        for w in ["Abstract", "摘要", "Keywords", "关键词", "关键字"] where s.hasPrefix(w) {
            let rest = s.dropFirst(w.count)
            if let c = rest.first, c == " " || c == ":" || c == "：" || c == "\u{3000}" { return (w, rest.drop { " :：\u{3000}".contains($0) }.description) }
        }
        return (nil, s)
    }
    static func squeeze(_ s: String) -> String { String(s.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }) }

    // 脚注的编号变成上标；高亮和找到的字加底色
    func styled(_ s: String, _ size: Double? = nil, _ weight: NSFont.Weight = .regular) -> AttributedString {
        Typo.mix(styledRaw(s), size: size ?? fontSize, weight: weight)
    }
    func styledRaw(_ s: String) -> AttributedString {
        let s = Typo.clean(s)
        var a = AttributedString()
        var rest = Substring(s)
        while let m = rest.firstMatch(of: #/\[\^([^\]]+)\]/#) {
            a.append(AttributedString(String(rest[..<m.range.lowerBound])))
            var sup = AttributedString(String(m.1))
            sup.font = .system(size: fontSize * 0.62); sup.baselineOffset = fontSize * 0.36; sup.foregroundColor = .accentColor
            a.append(sup)
            rest = rest[m.range.upperBound...]
        }
        a.append(AttributedString(String(rest)))
        if let q = saying.map({ Typo.clean($0) }), !q.isEmpty, let r = a.range(of: q) { a[r].backgroundColor = Color.accentColor.opacity(0.16) }
        for q in marks {
            if let r = a.range(of: q) { a[r].backgroundColor = Color.yellow.opacity(0.38) }
            else {
                let x = Self.squeeze(s), y = Self.squeeze(q)
                if !y.isEmpty, x.contains(y) || y.contains(x) { a.backgroundColor = Color.yellow.opacity(0.38) }
            }
        }
        if !query.isEmpty {
            var from = a.startIndex
            while from < a.endIndex, let r = a[from...].range(of: query, options: .caseInsensitive) {
                a[r].backgroundColor = Color.accentColor.opacity(0.28)
                from = r.upperBound
            }
        }
        return a
    }

    @ViewBuilder var content: some View {
        switch block.kind {
        case .heading(let level):
            VStack(alignment: .leading, spacing: 4) {
                if let o = block.other, showEnglish { Text(Typo.mix(o, size: 13)).font(.reading(13)).foregroundStyle(.secondary) }
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(styled(block.text, level <= 2 ? 21 : 17, .semibold)).font(.reading(level <= 2 ? 21 : 17, weight: .semibold)).foregroundStyle(folded ? .secondary : .primary)
                    if empirical {
                        Button(action: toggleFold) {
                            Label(folded ? "展开" : "收起", systemImage: folded ? "chevron.right" : "chevron.down")
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.top, level <= 2 ? 26 : 20).padding(.bottom, 14)
        case .pair:
            let en = Self.lead(block.text), zh = Self.lead(block.other ?? "")
            VStack(alignment: .leading, spacing: 14) {
                if let label = zh.label ?? en.label { Text(label.uppercased()).font(.system(size: 11, weight: .medium)).kerning(0.6).foregroundStyle(.secondary) }
                // 英文原文在上，中文译文在下（和题目、章节标题同一个规矩）
                if showEnglish { RichText(text: Typo.ns(en.text, size: fontSize - 2, color: Typo.enColor, lineSpacing: 6.5, marks: marks), saying: saying, query: query, anchorID: "\(block.id).en", menu: menu) }
                RichText(text: Typo.ns(zh.text, size: fontSize, lineSpacing: fontSize * 0.36, marks: marks), saying: saying, query: query, anchorID: "\(block.id).zh", menu: menu)
            }
            .padding(.bottom, 36)
        case .para:
            let t = Self.lead(block.text)
            VStack(alignment: .leading, spacing: 10) {
                if let label = t.label { Text(label.uppercased()).font(.system(size: 11, weight: .medium)).kerning(0.6).foregroundStyle(.secondary) }
                RichText(text: Typo.ns(t.text, size: fontSize, lineSpacing: Draft.isCJK(t.text) ? fontSize * 0.36 : 6.5, marks: marks), saying: saying, query: query, anchorID: "\(block.id).para", menu: menu)
            }
            .padding(.bottom, 32)
        case .image:
            VStack(alignment: .leading, spacing: 6) {
                if let id = docId, let src = block.other {
                    FigureImage(url: API.resource("docs/\(id)/asset", ["p": src]) ?? URL(fileURLWithPath: "/图片读不到"))      // 内核说没有这张图时给一个不存在的地址：显示「图片读不到」
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(.quaternary))
                }
                if !block.text.isEmpty { Text(block.text).font(.system(size: 12)).foregroundStyle(.secondary) }
            }
            .padding(.vertical, 10).padding(.bottom, 14)
        case .table:
            TableBlock(markdown: block.text, fontSize: fontSize).padding(.bottom, 22)
        case .footnote:
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(block.other ?? "").font(.system(size: fontSize - 4)).monospacedDigit().foregroundStyle(.tint).frame(minWidth: 18, alignment: .trailing)
                Text(styled(block.text, fontSize - 3)).font(.reading(fontSize - 3)).lineSpacing(4).foregroundStyle(.secondary)
            }
            .padding(.bottom, 10)
        }
    }
}

// Markdown 的表格：第一行是表头，分隔行不显示；太宽时横向卷动
struct TableBlock: View {
    let markdown: String
    let fontSize: Double
    var cellMax: CGFloat? = nil      // 窄面板里用（问 AI、主题说明）：一格最宽这么多，超出就折行，不用横向滚动才看得到

    var rows: [[String]] {
        markdown.components(separatedBy: "\n").compactMap { line in
            var t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("|") else { return nil }
            t.removeFirst(); if t.hasSuffix("|") { t.removeLast() }
            let cells = t.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            if cells.allSatisfy({ !$0.isEmpty && $0.allSatisfy { "-: ".contains($0) } }) { return nil }
            return cells
        }
    }

    // 限了格宽时，每一列的宽度先量出来（不超过上限）再定死：格子有了确定的宽度，折行后的行高才算得对，不会上下两行叠在一起
    private func widths(_ r: [[String]], _ limit: CGFloat) -> [CGFloat] {
        var w = [CGFloat](repeating: 0, count: r.map(\.count).max() ?? 0)
        for (i, cells) in r.enumerated() {
            let font = NSFont.monospacedDigitSystemFont(ofSize: fontSize - 3, weight: i == 0 ? .semibold : .regular)
            for (j, c) in cells.enumerated() { w[j] = max(w[j], min(limit, ceil((c as NSString).size(withAttributes: [.font: font]).width) + 2)) }
        }
        return w
    }

    var body: some View {
        let r = rows
        let w = cellMax.map { widths(r, $0) }
        ScrollView(.horizontal) {
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 0) {
                ForEach(Array(r.enumerated()), id: \.offset) { i, cells in
                    GridRow {
                        ForEach(Array(cells.enumerated()), id: \.offset) { j, c in
                            Text(c).font(.system(size: fontSize - 3, weight: i == 0 ? .semibold : .regular)).monospacedDigit()
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(width: w.map { j < $0.count ? $0[j] : nil } ?? nil, alignment: .leading)
                                .padding(.vertical, 6)
                        }
                    }
                    Divider().opacity(i == 0 ? 1 : 0.5)
                }
            }
            .padding(.horizontal, 2)
            .overlay(alignment: .top) { Divider() }
        }
    }
}

// ----- PDF：系统的 PDFKit；翻页时回报页码；高亮与批注（和网页版同一份数据：每处高亮记页码、按页面大小归一的矩形、颜色、文字、批注）-----
struct PDFMark: Codable, Identifiable, Hashable {
    struct R: Codable, Hashable { var x: Double; var y: Double; var w: Double; var h: Double }
    var id: String
    var page: Int
    var rects: [R]
    var color: String
    var text: String
    var note: String
    var createdAt: String
    init(id: String, page: Int, rects: [R], color: String, text: String, note: String, createdAt: String) {
        self.id = id; self.page = page; self.rects = rects; self.color = color; self.text = text; self.note = note; self.createdAt = createdAt
    }
    // 网页版存的字段可能不全：缺的补上
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        page = try c.decode(Int.self, forKey: .page)
        rects = (try? c.decode([R].self, forKey: .rects)) ?? []
        color = (try? c.decode(String.self, forKey: .color)) ?? "#ffd54f"
        text = (try? c.decode(String.self, forKey: .text)) ?? ""
        note = (try? c.decode(String.self, forKey: .note)) ?? ""
        createdAt = (try? c.decode(String.self, forKey: .createdAt)) ?? ""
    }
    var nsColor: NSColor {
        var h = color.trimmingCharacters(in: CharacterSet(charactersIn: "#")); if h.count == 3 { h = h.map { "\($0)\($0)" }.joined() }
        guard h.count == 6, let v = UInt32(h, radix: 16) else { return .systemYellow }
        return NSColor(srgbRed: CGFloat((v >> 16) & 255) / 255, green: CGFloat((v >> 8) & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
    }
}
// 同一次加载的整份保存队列共用版本，前一次写成功后下一次才使用新版本。
private final class MarkFileVersion {
    var revision: String?
    init(_ revision: String? = nil) { self.revision = revision }
}
struct PDFMarkList: Decodable { let highlights: [PDFMark]; let base: [String: MarkSeen]?; let revision: String? }
// 一条批注文字载入时的版本：内核给的 [时间, 设备编号]，保存时原样送回
struct MarkSeen: Decodable {
    let t: Int64, d: String
    init(from decoder: Decoder) throws { var c = try decoder.unkeyedContainer(); t = try c.decode(Int64.self); d = try c.decode(String.self) }
}
extension PDFMark {
    // 两处高亮是不是同一处：矩形一样（差在千分之一以内，和服务器同一个标准）
    static func same(_ a: [R], _ b: [R]) -> Bool {
        func key(_ r: [R]) -> [[Int]] { r.map { [Int(($0.x * 1000).rounded()), Int(($0.y * 1000).rounded()), Int(($0.w * 1000).rounded()), Int(($0.h * 1000).rounded())] }.sorted { $0.lexicographicallyPrecedes($1) } }
        return !a.isEmpty && key(a) == key(b)
    }
}

final class MarkPDFView: PDFView {
    var positionMemory: PDFViewportPosition?
    var allowsAnnotations = true
    override func layout() {
        super.layout()
        positionMemory?.layoutCompleted(in: self)
    }
    var onHighlight: (() -> Void)?
    var markAt: ((PDFPage, NSPoint) -> String?)?
    var onNote: ((String) -> Void)?
    var onDelete: ((String) -> Void)?
    private var hit: String?

    override func menu(for event: NSEvent) -> NSMenu? {
        let m = super.menu(for: event) ?? NSMenu()
        guard allowsAnnotations else {
            let item = NSMenuItem(title: "批注只读（文稿尚未加载）", action: nil, keyEquivalent: "")
            item.isEnabled = false; m.insertItem(.separator(), at: 0); m.insertItem(item, at: 0)
            return m
        }
        var items: [NSMenuItem] = []
        if let t = currentSelection?.string, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            items.append(NSMenuItem(title: "高亮所选", action: #selector(doHighlight), keyEquivalent: ""))
        }
        let p = convert(event.locationInWindow, from: nil)
        hit = nil
        if let page = page(for: p, nearest: false), let id = markAt?(page, convert(p, to: page)) {
            hit = id
            items.append(NSMenuItem(title: "添加笔记…", action: #selector(doNote), keyEquivalent: ""))
            items.append(NSMenuItem(title: "取消高亮", action: #selector(doDelete), keyEquivalent: ""))
        }
        if !items.isEmpty {
            items.append(.separator())
            for (k, it) in items.enumerated() { it.target = self; m.insertItem(it, at: k) }
        }
        return m
    }
    @objc private func doHighlight() { if allowsAnnotations { onHighlight?() } }
    @objc private func doNote() { if allowsAnnotations, let h = hit { onNote?(h) } }
    @objc private func doDelete() { if allowsAnnotations, let h = hit { onDelete?(h) } }
}

struct PDFReader: NSViewRepresentable {
    let document: PDFDocument
    let page: Int?
    var nonce = 0                // 每次要求跳页加一：同一页点第二次也跳
    var position: PDFViewportPosition? = nil
    var onAt: (Int) -> Void = { _ in }      // 翻到了第几页（回到 PDF 时从这里接着）
    var query = ""                          // 在 PDF 里查找的字
    var findIndex = 0                       // 现在看第几处
    var onFound: (Int) -> Void = { _ in }   // 找到几处
    var zoomStep = 0                        // 放大缩小的次数
    var marks: [PDFMark] = []
    var allowsAnnotations = true
    var addMarks: ([PDFMark]) -> Void = { _ in }
    var editNote: (String) -> Void = { _ in }
    var deleteMark: (String) -> Void = { _ in }
    let onPage: (Int, Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPage: onPage) }

    func makeNSView(context: Context) -> MarkPDFView {
        let v = MarkPDFView()
        v.autoScales = true
        v.displayMode = .singlePageContinuous
        v.document = document
        v.positionMemory = position
        let restoringPosition = position?.attach(to: v, requestNonce: nonce) == true
        context.coordinator.returningToPosition = restoringPosition
        if restoringPosition { context.coordinator.zoom = zoomStep }
        context.coordinator.observe(v)
        if !restoringPosition, let page, let p = document.page(at: max(0, page - 1)) { v.go(to: p) }
        context.coordinator.requested = page
        context.coordinator.nonce = nonce; context.coordinator.onAt = onAt
        wire(v, context.coordinator)
        context.coordinator.draw(marks, in: document)
        return v
    }
    func updateNSView(_ v: MarkPDFView, context: Context) {
        let c = context.coordinator
        if v.document !== document {
            position?.detach(from: v)
            v.document = document; c.drawn = nil
            c.returningToPosition = position?.attach(to: v, requestNonce: nonce) == true
            c.requested = nil; c.nonce = nonce; c.zoom = 0
            c.query = ""; c.hits = []; c.shown = -1
        }
        let returning = c.returningToPosition
        defer { c.returningToPosition = false }
        context.coordinator.onAt = onAt
        if let page, context.coordinator.requested != page || context.coordinator.nonce != nonce, let p = document.page(at: max(0, page - 1)) {
            context.coordinator.requested = page; context.coordinator.nonce = nonce
            position?.cancelPendingRestore(in: v, requestNonce: nonce)
            v.go(to: p)
        }
        wire(v, context.coordinator)
        if context.coordinator.drawn != marks { context.coordinator.draw(marks, in: document); v.needsDisplay = true }
        // 放大缩小
        if c.zoom != zoomStep { position?.cancelPendingRestore(in: v, requestNonce: nonce) }
        while c.zoom < zoomStep { v.autoScales = false; v.zoomIn(nil); c.zoom += 1 }
        while c.zoom > zoomStep { v.autoScales = false; v.zoomOut(nil); c.zoom -= 1 }
        // 查找：系统的查找，全部命中加底色，当前一处选中并卷过去
        if c.query != query {
            c.query = query
            c.hits = query.isEmpty ? [] : (document.findString(query, withOptions: [.caseInsensitive]))
            for h in c.hits { h.color = NSColor.controlAccentColor.withAlphaComponent(0.28) }
            v.highlightedSelections = c.hits.isEmpty ? nil : c.hits
            c.shown = returning ? findIndex : -1
            let n = c.hits.count, report = onFound
            DispatchQueue.main.async { report(n) }
        }
        if c.shown != findIndex, c.hits.indices.contains(findIndex) {
            position?.cancelPendingRestore(in: v, requestNonce: nonce)
            c.shown = findIndex
            v.setCurrentSelection(c.hits[findIndex], animate: true); v.go(to: c.hits[findIndex])
        }
    }
    static func dismantleNSView(_ view: MarkPDFView, coordinator: Coordinator) {
        view.positionMemory?.detach(from: view)
        view.positionMemory = nil
        NotificationCenter.default.removeObserver(coordinator)
    }
    private func wire(_ v: MarkPDFView, _ c: Coordinator) {
        v.allowsAnnotations = allowsAnnotations
        v.onNote = editNote; v.onDelete = deleteMark
        v.markAt = { [weak c] page, pt in
            guard let c else { return nil }
            return page.annotations.first { $0.userName == Coordinator.tag && $0.bounds.insetBy(dx: -1, dy: -1).contains(pt) }.flatMap { c.ids[ObjectIdentifier($0)] }
        }
        v.onHighlight = { [weak v] in
            guard let v, v.allowsAnnotations, let sel = v.currentSelection, let doc = v.document else { return }
            // 一行一个矩形，按页归到一处高亮；矩形按页面大小归一，原点在左上（和网页版一样）
            var byPage: [Int: [PDFMark.R]] = [:], words: [Int: [String]] = [:]       // words：这一页上划到的字（跨页的划选，每页记自己那一半）
            for line in sel.selectionsByLine() {
                for pg in line.pages {
                    let r = line.bounds(for: pg), box = pg.bounds(for: .cropBox)
                    guard r.width > 0, r.height > 0, box.width > 0, box.height > 0 else { continue }
                    byPage[doc.index(for: pg) + 1, default: []].append(.init(x: Double((r.minX - box.minX) / box.width), y: Double((box.maxY - r.maxY) / box.height),
                                                                                w: Double(r.width / box.width), h: Double(r.height / box.height)))
                    if line.pages.count == 1, let s = line.string, !s.isEmpty { words[doc.index(for: pg) + 1, default: []].append(s) }
                }
            }
            let now = ISO8601DateFormatter().string(from: Date()), text = (sel.string ?? "").replacingOccurrences(of: "\n", with: " ")
            let out = byPage.keys.sorted().map { pg in
                PDFMark(id: UUID().uuidString, page: pg, rects: byPage[pg] ?? [], color: "#ffd54f",
                        text: byPage.count > 1 ? (words[pg]?.joined(separator: " ").replacingOccurrences(of: "\n", with: " ") ?? text) : text, note: "", createdAt: now)
            }
            if !out.isEmpty { addMarks(out); v.clearSelection() }
        }
    }

    final class Coordinator: NSObject {
        static let tag = "reader-highlight"
        let onPage: (Int, Int) -> Void
        var requested: Int?
        var nonce = 0
        var onAt: (Int) -> Void = { _ in }
        var zoom = 0
        var returningToPosition = false
        var query = ""
        var hits: [PDFSelection] = []
        var shown = -1
        var drawn: [PDFMark]?
        var ids: [ObjectIdentifier: String] = [:]
        init(onPage: @escaping (Int, Int) -> Void) { self.onPage = onPage }
        func observe(_ v: PDFView) {
            NotificationCenter.default.addObserver(self, selector: #selector(changed(_:)), name: .PDFViewPageChanged, object: v)
        }
        @objc func changed(_ n: Notification) {
            guard let v = n.object as? PDFView, let doc = v.document, let p = v.currentPage else { return }
            onPage(doc.index(for: p) + 1, doc.pageCount); onAt(doc.index(for: p) + 1)
        }
        // 把高亮画到页面上：先拿掉自己画过的，再照现在的清单画
        func draw(_ marks: [PDFMark], in doc: PDFDocument) {
            for k in 0..<doc.pageCount { if let pg = doc.page(at: k) { for a in pg.annotations where a.userName == Self.tag { pg.removeAnnotation(a) } } }
            ids = [:]
            for m in marks {
                guard let pg = doc.page(at: m.page - 1) else { continue }
                let box = pg.bounds(for: .cropBox)
                for r in m.rects {
                    let rect = NSRect(x: box.minX + r.x * box.width, y: box.maxY - (r.y + r.h) * box.height, width: r.w * box.width, height: r.h * box.height)
                    let a = PDFAnnotation(bounds: rect, forType: .highlight, withProperties: nil)
                    a.color = m.nsColor.withAlphaComponent(m.note.isEmpty ? 0.45 : 0.7)
                    a.userName = Self.tag
                    pg.addAnnotation(a)
                    ids[ObjectIdentifier(a)] = m.id
                }
            }
            drawn = marks
        }
    }
}

// PDF 的高亮清单（右栏「笔记」在 PDF 视图里显示它）：按页排，点一条到那一页
struct PDFMarksPanel: View {
    let marks: [PDFMark]
    var allowsEditing = true
    let open: (PDFMark) -> Void
    let edit: (PDFMark) -> Void
    let remove: (PDFMark) -> Void
    var body: some View {
        if marks.isEmpty { Hint(title: "这份 PDF 暂无批注") }
        else {
            List(marks.sorted { ($0.page, $0.rects.first?.y ?? 0) < ($1.page, $1.rects.first?.y ?? 0) }) { m in
                VStack(alignment: .leading, spacing: 4) {
                    Button { open(m) } label: {
                        if m.text.isEmpty { Label("查看高亮", systemImage: "highlighter").font(.system(size: 12)) }
                        else { ReadingQuote(text: m.text, lines: 4) }
                    }.buttonStyle(.plain).accessibilityHint("跳转到此页")
                    if !m.note.isEmpty { Text(m.note).font(.system(size: 13)).textSelection(.enabled) }
                    Text("第 \(m.page) 页").font(.system(size: 11)).foregroundStyle(.secondary)
                }
                .padding(.vertical, 3).listRowBackground(Color.clear)
                .contextMenu {
                    Button("跳转到此页") { open(m) }
                    Button(m.note.isEmpty ? "添加笔记…" : "编辑笔记…") { edit(m) }.disabled(!allowsEditing)
                    Button("取消高亮", role: .destructive) { remove(m) }.disabled(!allowsEditing)
                }
            }
            .listStyle(.plain).scrollContentBackground(.hidden)
        }
    }
}

// ----- 速读：概览、各章要点、关键论断 -----
// 速读页排好的内容。解析、排字（字距、标点挤压）、拆引文都在加载时做一次（在后台），画的时候只是把排好的行摆出来。
// 原来这些都在每次重画时做，而每卷过一节整页（三百多个视图）就重画一次，主线程一停十几到几十毫秒
struct DigestPage {
    enum Kind: Hashable { case overview(String), chapter, bullet(Int), claimsTitle, claim }
    struct Line: Identifiable, Hashable {
        let id: String              // overview-0、ch-3、ch-3.7、claims、cl-5
        let sec: String             // 属于哪一节：overview／ch-3／claims
        let kind: Kind
        let texts: [AttributedString]       // 概览的一栏可以有几条；别的都是一条
        var sub: AttributedString? = nil    // 章的英文名；论断的英文原句
        var page: Int? = nil
        var size: Double = 16
        var loose = false                   // 中文正文：行距放宽
        var facts = ""                      // 论断的证据类型、样本、效应量（R3）
        var scope = ""                      // 论断的适用范围
    }
    struct Section: Identifiable, Equatable { let id: String; let zh: String; let en: String?; let text: String }
    let lines: [Line]
    let sections: [Section]

    nonisolated(unsafe) private static let pageRe = #/[（(]\s*p\.?\s*(\d+)\s*[）)]\s*$/#
    // 引文形如「English ｜ 中文」(p.4)：拆成原文、译文、页码
    static func quote(_ raw: String, page: Int?) -> (en: String, zh: String?, page: Int?) {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines), pg = page
        if let m = t.firstMatch(of: pageRe) { pg = pg ?? Int(m.1); t = String(t[..<m.range.lowerBound]).trimmingCharacters(in: .whitespaces) }
        if t.hasPrefix("「") { t.removeFirst() }
        if t.hasSuffix("」") { t.removeLast() }
        for sep in ["｜", " | "] {
            if let r = t.range(of: sep) {
                let a = String(t[..<r.lowerBound]).trimmingCharacters(in: .whitespaces), b = String(t[r.upperBound...]).trimmingCharacters(in: .whitespaces)
                if Draft.isCJK(b) && !Draft.isCJK(a) { return (a, b, pg) }
                if Draft.isCJK(a) && !Draft.isCJK(b) { return (b, a, pg) }
            }
        }
        return (Draft.isCJK(t) ? "" : t, Draft.isCJK(t) ? t : nil, pg)
    }
    static func mix(_ s: String, _ size: Double, _ w: NSFont.Weight = .regular) -> AttributedString { Typo.mix(AttributedString(Typo.clean(s)), size: size, weight: w) }

    // 在后台调；字号、是否显示英文、字体变了重建
    static func build(_ d: Digest, fontSize: Double, showEnglish: Bool) -> DigestPage {
        var lines: [Line] = [], secs: [Section] = []
        if let o = d.summary?.overview {
            let rows: [(String, [String])] = [("研究问题", [o.question ?? ""]), ("核心论点", [o.argument ?? ""]),
                ("资料与方法", [o.design?.data ?? "", o.design?.method ?? ""]), ("主要发现", o.findings ?? []),
                ("贡献", [o.contribution ?? ""]), ("局限", [o.limits ?? ""])]
            let kept = rows.map { ($0.0, $0.1.filter { !$0.isEmpty }) }.filter { !$0.1.isEmpty }
            for (k, r) in kept.enumerated() {
                lines.append(Line(id: "overview-\(k)", sec: "overview", kind: .overview(r.0), texts: r.1.map { mix($0, fontSize - 2.5) }, size: fontSize - 2.5))
            }
            if !kept.isEmpty { secs.append(Section(id: "overview", zh: "概览", en: nil, text: kept.flatMap { $0.1 }.joined(separator: " "))) }
        }
        // 综合要点（R2）：核心贡献、关键发现、方法亮点，放在概览之后
        let synth = (d.summary?.synthesis ?? []).map { ($0.label ?? "", ($0.items ?? []).filter { !$0.isEmpty }) }.filter { !$0.1.isEmpty }
        if !synth.isEmpty {
            lines.append(Line(id: "synth", sec: "synth", kind: .chapter, texts: [mix("综合要点", 19.5, .semibold)], size: 19.5))
            var n = 0
            for (label, items) in synth {
                if !label.isEmpty { lines.append(Line(id: "synth.\(n)", sec: "synth", kind: .bullet(0), texts: [mix(label, fontSize - 1, .semibold)], size: fontSize - 1)); n += 1 }
                for it in items { lines.append(Line(id: "synth.\(n)", sec: "synth", kind: .bullet(label.isEmpty ? 0 : 1), texts: [mix(it, fontSize - 2)], size: fontSize - 2)); n += 1 }
            }
            secs.append(Section(id: "synth", zh: "综合要点", en: nil, text: synth.flatMap { [$0.0] + $0.1 }.joined(separator: " ")))
        }
        for (k, c) in (d.summary?.chapters ?? []).enumerated() {
            let sec = "ch-\(k)"
            let zh = c.zh ?? c.en ?? ""
            let en: String? = c.zh == nil ? nil : c.en
            lines.append(Line(id: sec, sec: sec, kind: .chapter, texts: [mix(zh, 19.5, .semibold)], sub: showEnglish ? en.map { mix($0, 13) } : nil, size: 19.5))
            for b in Bullet.parse(c.body ?? "") {
                let size = b.depth == 0 ? fontSize - 1 : fontSize - 2
                lines.append(Line(id: "\(sec).\(b.id)", sec: sec, kind: .bullet(b.depth), texts: [Typo.mix(b.text, size: size)], size: size))
            }
            secs.append(Section(id: sec, zh: zh, en: en, text: [c.zh, c.en, c.body].compactMap { $0 }.joined(separator: " ")))
        }
        if let cl = d.claims, !cl.isEmpty {
            lines.append(Line(id: "claims", sec: "claims", kind: .claimsTitle, texts: [mix("关键论断", 19.5, .semibold)], size: 19.5))
            for (k, c) in cl.enumerated() {
                // 论断和它的原文引文说的是同一件事：只显示一遍——中文译文作正文，下面是原文原句和页码
                let q = quote(c.quote ?? "", page: c.page)
                let en = !q.en.isEmpty && (showEnglish || q.zh == nil) ? mix(q.en, fontSize - 3.5) : nil
                lines.append(Line(id: "cl-\(k)", sec: "claims", kind: .claim, texts: [mix(q.zh ?? c.claim ?? "", fontSize - 1)], sub: en, page: q.page, size: fontSize - 1, loose: q.zh != nil,
                                  facts: c.facts.joined(separator: " · "), scope: c.scope ?? ""))
            }
            secs.append(Section(id: "claims", zh: "关键论断", en: nil, text: cl.map { ($0.claim ?? "") + " " + ($0.quote ?? "") }.joined(separator: " ")))
        }
        return DigestPage(lines: lines, sections: secs)
    }
}

// 速读页现在在哪一节：只有右栏的目录观察它，卷动时阅读页不跟着重画
@MainActor final class DigestSpot: ObservableObject { @Published var at: String? }

struct DigestReader: View {
    let row: Row
    let page: DigestPage
    let spot: DigestSpot
    let position: ReaderBlockPosition
    @Binding var jump: String?
    var openPage: (Int) -> Void = { _ in }
    var overviewPrompt: AnyView? = nil
    var overviewPromptRevision = 0
    var footer: AnyView? = nil
    @AppStorage("lineWidth") private var lineWidth = 660.0
    @AppStorage("cjkFont") private var cjkFont = "serif"
    @EnvironmentObject private var ratings: Ratings
    @Environment(\.colorScheme) private var colorScheme
    @State private var navigation: ReaderBlockJump?
    @State private var navigationToken: UInt64 = 0

    private func revision(_ values: AnyHashable...) -> UInt64 {
        var hash = Hasher()
        for value in values { hash.combine(value) }
        return UInt64(bitPattern: Int64(hash.finalize()))
    }
    private func hosted<V: View>(_ content: V) -> AnyView {
        AnyView(content.environmentObject(ratings).environment(\.colorScheme, colorScheme).textSelection(.enabled))
    }
    private func header(_ width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ReadingHeader(row: row, title: row.title, translation: row.displayChinese, width: width)
            if let overviewPrompt, page.sections.first?.id != "overview" { overviewPrompt.padding(.vertical, 16); Divider() }
        }
    }
    var body: some View {
        let rows = [ReaderBlockRow(id: "top", revision: revision(row.id, row.title, row.titleZh, row.journal, row.byline, overviewPrompt != nil, overviewPromptRevision), estimatedHeight: 230, render: { width in hosted(header(width)) })]
            + page.lines.map { line in
                ReaderBlockRow(id: line.id, revision: revision(line), estimatedHeight: 150, render: { _ in
                    hosted(DigestLine(line: line, cjkFont: cjkFont, openPage: openPage).equatable())
                })
            } + (footer.map { footer in [ReaderBlockRow(id: "__footer", estimatedHeight: 80, render: { _ in hosted(footer.padding(.top, 28)) })] } ?? [])
        let snapshot = revision(rows.map { $0.id }, rows.map { $0.revision })
        ReaderBlockViewport(documentID: row.id + ":digest", snapshotVersion: snapshot,
                            layoutVersion: revision(cjkFont), renderVersion: revision(snapshot, colorScheme == .dark),
                            rows: rows, maximumWidth: lineWidth, position: position, jump: navigation,
                            onVisible: { ids in
            let on = Set(ids)
            let visible = page.lines.filter { on.contains($0.id) }
            if let sec = visible.first?.sec, sec != spot.at { spot.at = sec }
        })
        .onChange(of: jump, initial: true) { _, value in
            guard let value else { return }
            navigationToken &+= 1
            navigation = ReaderBlockJump(token: navigationToken, target: .id(value == "overview" ? "overview-0" : value))
            spot.at = value; jump = nil
        }
    }
}

// 速读页的一行。内容没变就不重画
struct DigestLine: View, Equatable {
    static func == (a: DigestLine, b: DigestLine) -> Bool { a.line == b.line && a.cjkFont == b.cjkFont }
    let line: DigestPage.Line
    let cjkFont: String
    let openPage: (Int) -> Void

    var body: some View {
        switch line.kind {
        case .overview(let name):
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                Text(name).font(.system(size: 12.5, weight: .medium)).foregroundStyle(LibraryStyle.accent).frame(width: 56, alignment: .leading)
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(line.texts.enumerated()), id: \.offset) { k, t in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            if name == "主要发现" && line.texts.count > 1 { Text("\(k + 1).").font(.reading(line.size)).monospacedDigit().foregroundStyle(.secondary).frame(width: 16, alignment: .trailing) }
                            Text(t).font(.reading(line.size)).lineSpacing(4)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, line.id == "overview-0" ? 20 : 8).padding(.bottom, 8)
        case .chapter:
            VStack(alignment: .leading, spacing: 3) {
                if let en = line.sub { Text(en).font(.reading(13)).foregroundStyle(.secondary) }
                Text(line.texts[0]).font(.reading(19.5, weight: .semibold))
            }
            .padding(.top, 36).padding(.bottom, 12)
        case .bullet(let depth):
            // 圆点画在文字左边留出的空里：一个形状，不参与基线对齐
            Text(line.texts[0]).font(.reading(line.size)).lineSpacing(4)
                .foregroundStyle(depth == 0 ? .primary : .secondary)
                .padding(.leading, 13.5)
                .overlay(alignment: .topLeading) {
                    Circle().strokeBorder(Color.secondary.opacity(depth == 0 ? 0 : 0.7), lineWidth: 1)
                        .background(Circle().fill(depth == 0 ? Color.secondary : .clear))
                        .frame(width: 4.5, height: 4.5).offset(y: line.size * 0.55)
                }
                .padding(.leading, CGFloat(depth) * 20).padding(.bottom, 13)
        case .claimsTitle:
            Text(line.texts[0]).font(.reading(19.5, weight: .semibold)).padding(.top, 44).padding(.bottom, 12)
        case .claim:
            VStack(alignment: .leading, spacing: 8) {
                Text(line.texts[0]).font(.reading(line.size)).lineSpacing(line.loose ? line.size * 0.36 : 4)
                if let en = line.sub {
                    Text(en).font(.reading(line.size - 2.5)).foregroundStyle(.secondary).lineSpacing(4)
                        .padding(.leading, 12).overlay(alignment: .leading) { Rectangle().fill(Color.primary.opacity(0.15)).frame(width: 2) }
                }
                // 证据细节（R3）：证据类型、样本、效应量一行；适用范围一行
                if !line.facts.isEmpty { Text(line.facts).font(.system(size: 11.5)).foregroundStyle(.secondary).textSelection(.enabled) }
                if !line.scope.isEmpty { Text("适用范围：" + line.scope).font(.system(size: 11.5)).foregroundStyle(.secondary).textSelection(.enabled) }
                if let p = line.page {
                    Button("p. \(p)") { openPage(p) }.buttonStyle(.plain).font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                        .padding(.leading, line.sub == nil ? 0 : 12).help("跳转到 PDF 第 \(p) 页")
                }
                Divider().padding(.top, 4)
            }
            .padding(.top, 12)
        }
    }
}

// 速读页的目录：只有它观察「现在在哪一节」
struct DigestTOC: View {
    let sections: [DigestPage.Section]
    let showEnglish: Bool
    @ObservedObject var spot: DigestSpot
    let go: (String) -> Void
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(sections) { sec in
                    Button { go(sec.id) } label: {
                        OutlineLine(title: sec.zh, alternate: showEnglish ? sec.en : nil, current: sec.id == spot.at)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 6)
        }
    }
}

struct Bullet: Identifiable {
    let id: Int
    let depth: Int
    let text: AttributedString

    static func parse(_ body: String) -> [Bullet] {
        var out: [Bullet] = []
        for line in body.components(separatedBy: "\n") {
            guard let r = line.range(of: #"^(\s*)[-*•]\s+"#, options: .regularExpression) else {
                let t = line.trimmingCharacters(in: .whitespaces)
                if !t.isEmpty, let last = out.popLast() {
                    var a = last.text; a.append(AttributedString(" " + t)); out.append(Bullet(id: last.id, depth: last.depth, text: a))
                }
                continue
            }
            let indent = line[r].prefix(while: { $0 == " " }).count
            let raw = String(line[r.upperBound...])
            var text = AttributedString()
            for (k, part) in raw.components(separatedBy: "**").enumerated() {
                var a = AttributedString(part)
                if k % 2 == 1 { a.inlinePresentationIntent = .stronglyEmphasized }
                text.append(a)
            }
            out.append(Bullet(id: out.count, depth: min(2, indent / 4), text: text))
        }
        return out
    }
}

// 正文里的图。图的大小要在排版之前就定下来：先占一个小位置、读到图再变高的话，懒加载的竖排不给它让位，图会压在上下的文字上。
// 所以先读图的宽高比（本机文件只读文件头，很快；记下来），按宽高比占好位置，再把图放进去
struct FigureImage: View {
    let url: URL
    @State private var ratio: CGFloat?
    @State private var image: NSImage?
    @State private var failed = false
    @State private var attempt = 0
    private struct Request: Equatable { let url: URL; let attempt: Int }
    @MainActor private static var ratios: [URL: CGFloat] = [:]

    init(url: URL) { self.url = url; _ratio = State(initialValue: Self.known(url)) }

    @MainActor static func known(_ u: URL) -> CGFloat? {
        if let r = ratios[u] { return r }
        guard u.isFileURL, let src = CGImageSourceCreateWithURL(u as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = (p[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue, let h = (p[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue, w > 0, h > 0 else { return nil }
        ratios[u] = w / h
        return w / h
    }

    var body: some View {
        Group {
            if failed {
                HStack(spacing: 12) {
                    Label("图片无法加载", systemImage: "photo").foregroundStyle(.secondary)
                    Button("重试") { attempt += 1 }.buttonStyle(.link)
                }.font(.callout).frame(maxWidth: .infinity, minHeight: 80)
            }
            else if let ratio {
                Color.clear.aspectRatio(ratio, contentMode: .fit)
                    .overlay { if let image { Image(nsImage: image).resizable() } else { ProgressView().controlSize(.small) } }
            } else { ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 160) }
        }
        .task(id: Request(url: url, attempt: attempt)) {
            let u = url
            failed = false
            image = nil
            ratio = Self.known(u)
            let data: Data? = u.isFileURL ? await Task.detached { try? Data(contentsOf: u) }.value : (try? await URLSession.shared.data(from: u))?.0
            guard !Task.isCancelled else { return }
            guard let data, let img = NSImage(data: data), img.size.width > 0, img.size.height > 0 else { failed = true; return }
            let rep = img.representations.first
            let r = rep.map { $0.pixelsWide > 0 && $0.pixelsHigh > 0 ? CGFloat($0.pixelsWide) / CGFloat($0.pixelsHigh) : img.size.width / img.size.height } ?? img.size.width / img.size.height
            Self.ratios[u] = r
            failed = false
            if ratio != r { ratio = r }
            image = img
        }
    }
}
