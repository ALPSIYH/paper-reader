import SwiftUI
import ReaderSync
import ReaderCore

private enum ResearchDecision: String, CaseIterable, Identifiable {
    case new, later, wanted, ignored, fetched
    var id: String { rawValue }
    var title: String {
        switch self {
        case .new: return "新到"
        case .later: return "稍后"
        case .wanted: return "想读"
        case .ignored: return "忽略"
        case .fetched: return "已取回"
        }
    }
}
struct MobileResearchInbox: View {
    let papers: [LibraryPaper], open: (LibraryPaper) -> Void
    @EnvironmentObject private var model: MobileResearchStore
    @State private var search = ""
    @State private var decision = ResearchDecision.new
    @State private var source = ""
    @State private var edit = false
    @Environment(\.dynamicTypeSize) private var textSize
    private var rows: [ResearchCandidate] {
        model.data.candidates.filter { item in
            item.decision == decision.rawValue && (source.isEmpty || item.sources.contains(source)) &&
            (search.isEmpty || [item.title,item.authors,item.journal,item.doi].joined(separator:" ").localizedCaseInsensitiveContains(search))
        }
    }
    var body: some View {
        let results = rows
        List {
            NavigationLink { ResearchSubscriptions().environmentObject(model) } label: {
                Label("订阅",systemImage:"dot.radiowaves.left.and.right")
                Spacer()
                Text("\(model.data.feeds.count)").foregroundStyle(.secondary).monospacedDigit()
            }
            if textSize.isAccessibilitySize {
                decisionPicker.pickerStyle(.menu)
            } else {
                decisionPicker.pickerStyle(.segmented)
                    .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
            }
            Section {
                if model.fetching { ProgressView("正在检查新文献") }
                if results.isEmpty && !model.fetching {
                    ContentUnavailableView {
                        Label("暂无文献",systemImage:"tray")
                    } actions: {
                        if model.data.feeds.isEmpty { Button("添加订阅") { edit = true } }
                        else { Button("刷新订阅") { Task { await reload() } } }
                    }
                    .listRowBackground(Color.clear)
                }
                ForEach(results) { row in
                    NavigationLink {
                        ResearchArticle(candidate:row,papers:papers,open:open).environmentObject(model)
                    } label: {
                        ResearchPaperHeading(title:row.title,byline:row.byline)
                    }
                    .swipeActions(edge:.trailing,allowsFullSwipe:false) {
                        if row.decision != "ignored" { Button("忽略") { model.choose(row,"ignored") }.tint(.gray) }
                        if row.decision != "wanted" { Button("想读") { model.choose(row,"wanted") }.tint(.accentColor) }
                        if row.decision != "later" { Button("稍后") { model.choose(row,"later") }.tint(.orange) }
                    }
                }
            }
        }
        .researchListStyle()
        .navigationTitle("收件箱").navigationBarTitleDisplayMode(.inline)
        .searchable(text:$search,prompt:"题名、作者或期刊")
        .toolbar {
            ToolbarItem(placement:.topBarTrailing) {
                Menu {
                    Picker("订阅",selection:$source) {
                        Text("全部订阅").tag("")
                        ForEach(model.data.feeds) { item in Text(item.label).tag(item.id) }
                    }
                    let wanted = model.data.candidates.filter { $0.decision == "wanted" }
                    if !wanted.isEmpty {
                        let export = wanted.map { $0.doi.isEmpty ? "# 无 DOI  " + $0.title : $0.doi }.joined(separator:"\n")
                        ShareLink(item:export) { Label("导出想读清单",systemImage:"square.and.arrow.up") }
                    }
                    Button("刷新订阅",systemImage:"arrow.clockwise") { Task { await reload() } }.disabled(model.fetching)
                    Button("添加订阅",systemImage:"plus") { edit = true }
                } label: { Label("筛选",systemImage:source.isEmpty ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill") }
            }
        }
        .refreshable { await reload() }
        .sheet(isPresented:$edit) { ResearchSourceEditor().environmentObject(model) }
        .onChange(of:model.data.feeds.map(\.id)) { _,ids in if !ids.contains(source) { source = "" } }
    }
    private var decisionPicker: some View {
        Picker("收件箱",selection:$decision) {
            ForEach(ResearchDecision.allCases) { s in Text(s.title).tag(s) }
        }
    }
    private func reload() async { await model.fetch(model.data.feeds.filter { source.isEmpty || $0.id == source }) }
}
private struct ResearchArticle: View {
    let candidate: ResearchCandidate, papers: [LibraryPaper], open: (LibraryPaper) -> Void
    @EnvironmentObject private var model: MobileResearchStore
    @EnvironmentObject private var library: LibraryStore
    @State private var fetching = false
    @State private var imported: LibraryPaper?
    @State private var failure: String?
    private var row: ResearchCandidate { model.data.candidates.first { $0.id == candidate.id } ?? candidate }
    var body: some View {
        List {
            Section {
                VStack(alignment:.leading,spacing:8) {
                    Text(row.title.paperDisplayTitle).font(.title3.weight(.semibold)).lineSpacing(3)
                        .accessibilityAddTraits(.isHeader)
                    if !row.byline.isEmpty {
                        Text(row.byline).font(.subheadline).lineSpacing(2).foregroundStyle(.secondary)
                    }
                }.textSelection(.enabled).padding(.vertical,4)
                if !row.abstract.isEmpty { Text(row.abstract).lineSpacing(5).textSelection(.enabled) }
                if !row.doi.isEmpty { Text(row.doi).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled) }
            }
            Section {
                if let p = imported ?? papers.first(where:{ !$0.title.isEmpty && $0.title.caseInsensitiveCompare(row.title) == .orderedSame }) {
                    Button("在书库打开",systemImage:"books.vertical") { open(p) }
                } else if !row.oa.isEmpty {
                    if fetching { ProgressView("正在取回开放 PDF") }
                    else {
                        Button("下载 PDF 到本机",systemImage:"arrow.down.doc") { fetch(row) }
                    }
                    if let failure { Text(failure).font(.footnote).foregroundStyle(.secondary) }
                }
                if let link = row.link {
                    Link(destination:link) { Label(row.oa.isEmpty ? "打开文献页面" : "查看开放原文",systemImage:"safari") }
                    ShareLink(item:link)
                }
                if row.decision != "fetched" {
                    Picker("状态",selection:Binding(get:{row.decision},set:{model.choose(row,$0)})) {
                        ForEach(ResearchDecision.allCases.filter { $0 != .fetched }) { d in Text(d.title).tag(d.rawValue) }
                    }
                }
            }
        }.researchListStyle()
        .navigationTitle("文献详情").navigationBarTitleDisplayMode(.inline)
    }
    private func fetch(_ article: ResearchCandidate) {
        guard !fetching, let engine = MobileIntelligence.researchEngine else { return }
        fetching = true; failure = nil
        Task {
            defer { fetching = false }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
            defer { try? FileManager.default.removeItem(at:dir) }
            do {
                let app = try await MobileIntelligence.kernel().app
                let document = try await Task.detached(priority:.userInitiated) {
                    let item = try ResearchCatalog.retrieve(article.id,using:app)
                    try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
                    let url = dir.appendingPathComponent(item.name)
                    try item.pdf.write(to:url,options:.atomic)
                    return url
                }.value
                guard MobileIntelligence.researchEngine === engine else { throw CancellationError() }
                let result = try await library.importFiles([document])
                guard let paper = result.added.first ?? result.existing.first else { throw ReaderError.message("未能导入 PDF。") }
                imported = paper
                if MobileIntelligence.researchEngine === engine { model.choose(article,"fetched") }
            } catch { failure = error.localizedDescription }
        }
    }
}
private struct ResearchSubscriptions: View {
    @EnvironmentObject private var model: MobileResearchStore
    @State private var adding = false
    @State private var editing: ResearchFeed?
    @State private var removing: ResearchFeed?
    var body: some View {
        List {
            Button("添加订阅",systemImage:"plus") { adding = true }
            ForEach(model.data.feeds) { feed in
                Button { editing = feed } label: {
                    VStack(alignment:.leading,spacing:6) {
                        Text(feed.label).font(.body.weight(.medium)).foregroundStyle(.primary)
                        Text([ResearchCatalog.sourceKinds[feed.kind] ?? "",feed.value == feed.label ? "" : feed.value].filter { !$0.isEmpty }.joined(separator:" · "))
                            .foregroundStyle(.secondary).font(.footnote)
                    }.multilineTextAlignment(.leading).padding(.vertical,3)
                }
                .swipeActions { Button("取消订阅",role:.destructive) { removing = feed } }
                .contextMenu {
                    Button("刷新",systemImage:"arrow.clockwise") { Task { await model.fetch([feed]) } }
                    Button("取消订阅",systemImage:"trash",role:.destructive) { removing = feed }
                }
            }
        }
        .researchListStyle()
        .navigationTitle("订阅").navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented:$adding) { ResearchSourceEditor().environmentObject(model) }
        .sheet(item:$editing) { feed in ResearchSourceEditor(feed:feed).environmentObject(model) }
        .confirmationDialog("取消这项订阅？",isPresented:Binding(get:{removing != nil},set:{if !$0 { removing = nil }}),titleVisibility:.visible,presenting:removing) { f in
            Button("取消订阅",role:.destructive) {
                model.act { try model.edit { try $0.write(SyncKey("feed",f.id,"is"),["on":0]) } }
            }
        }
    }
}
private struct ResearchSourceEditor: View {
    @EnvironmentObject private var model: MobileResearchStore
    @Environment(\.dismiss) private var dismiss
    let feed: ResearchFeed?
    @State private var kind: String
    @State private var value: String
    @State private var label: String
    @State private var error: String?
    init(feed: ResearchFeed? = nil) {
        self.feed = feed
        _kind = State(initialValue:feed?.kind ?? "journal")
        _value = State(initialValue:feed?.value ?? "")
        _label = State(initialValue:feed?.label ?? "")
    }
    var body: some View {
        NavigationStack {
            Form {
                Picker("类型",selection:$kind) {
                    ForEach(["journal","keyword","author","cites"],id:\.self) { k in Text(ResearchCatalog.sourceKinds[k] ?? k).tag(k) }
                }.disabled(feed != nil)
                TextField(kind == "cites" ? "文献 DOI" : (ResearchCatalog.sourceKinds[kind] ?? "检索词"),text:$value,axis:.vertical)
                    .disabled(feed != nil).autocorrectionDisabled()
                TextField("显示名称",text:$label)
                if let error { Text(error).foregroundStyle(.red) }
            }
            .researchListStyle()
            .navigationTitle(feed == nil ? "添加订阅" : "编辑订阅").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement:.confirmationAction) {
                    Button("保存") {
                        guard let source = ResearchCatalog.source(kind:kind,value:value,label:label) else {
                            error = "请检查订阅内容，引用追踪需填写 DOI。"; return
                        }
                        do {
                            try model.subscribe(source)
                            dismiss()
                            if feed == nil { Task { await model.fetch([source]) } }
                        } catch { self.error = error.localizedDescription }
                    }.disabled(value.researchTrim.isEmpty)
                }
            }
        }
    }
}
