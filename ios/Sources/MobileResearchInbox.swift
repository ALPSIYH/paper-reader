import SwiftUI
import ReaderCore
import ReaderSync

private extension MobileResearchStore {
    func fetchSelection(_ source: String) async {
        await fetch(data.feeds.filter { source.isEmpty || $0.id == source })
    }
}

private struct InboxUpdateControls: View {
    @EnvironmentObject private var model: MobileResearchStore
    @Environment(\.dynamicTypeSize) private var size
    var source = ""

    var body: some View {
        if let update = model.inboxUpdate, update.finishedAt == nil {
            progress(update)
        } else {
            if !model.data.feeds.isEmpty {
                Button {
                    Task { await model.fetchSelection(source) }
                } label: {
                    let scope = model.data.feeds.first { $0.id == source }?.label ?? "全部订阅"
                    let layout = size.isAccessibilitySize
                        ? AnyLayout(VStackLayout(alignment:.leading,spacing:6))
                        : AnyLayout(HStackLayout(spacing:12))
                    layout {
                        HStack(spacing: 8) {
                            Image(systemName: "arrow.clockwise").accessibilityHidden(true)
                            Text("立即更新")
                        }
                        .foregroundStyle(ReaderPalette.ink).fixedSize(horizontal: !size.isAccessibilitySize, vertical: true)
                        Text(scope).foregroundStyle(ReaderPalette.secondary).font(.subheadline)
                            .lineLimit(size.isAccessibilitySize ? nil : 1)
                            .frame(maxWidth:.infinity,alignment:size.isAccessibilitySize ? .leading : .trailing)
                    }
                    .contentShape(Rectangle())
                }
            }
            if let update = model.inboxUpdate, let time = update.finishedAt {
                result(update,at:time)
            }
        }
    }

    private func progress(_ update: InboxUpdate) -> some View {
        VStack(alignment:.leading,spacing:8) {
            let total = update.sources.count
            HStack(spacing:10) {
                Text(update.abstractOnly ? "补查原摘要" : "已检查 \(update.completed)/\(total)").monospacedDigit().font(.subheadline)
                Spacer()
                if update.abstractOnly || update.completed < total {
                    Button(update.stopRequested ? "正在停止" : "停止") { model.stopUpdating() }
                        .buttonStyle(.borderless).disabled(update.stopRequested)
                }
            }
            if !update.abstractOnly { ProgressView(value:Double(update.completed),total:Double(total)) }
            Text(update.stage.isEmpty ? (update.completed < total ? update.sources[update.completed].label : "正在保存结果") : update.stage)
                .font(.footnote).foregroundStyle(.secondary).lineLimit(size.isAccessibilitySize ? nil : 2)
        }
        .padding(.vertical,4)
    }

    @ViewBuilder private func result(_ update: InboxUpdate,at time: Date) -> some View {
        let pending = update.remainingIDs
        let total = update.sources.count
        if update.abstractOnly {
            VStack(alignment:.leading,spacing:4) {
                if let summary = update.abstractSummary { Text(summary).monospacedDigit() }
                if let issue = update.issue { Text(issue).foregroundStyle(ReaderPalette.ochre) }
            }.font(.footnote).foregroundStyle(.secondary)
        } else if pending.isEmpty && update.issue == nil {
            let label = total == 1 ? update.sources[0].label : "已更新 \(total) 个订阅"
            Text("\(time,style:.time) · 新增 \(update.added) · 补全 \(update.filled) · \(label)")
                .font(.footnote).foregroundStyle(.secondary).monospacedDigit()
                .lineLimit(size.isAccessibilitySize ? nil : 2)
        } else {
            NavigationLink {
                List {
                    if let issue = update.issue { Text(issue) }
                    if !update.failures.isEmpty {
                        Section("未能更新") {
                            ForEach(update.failures) { failure in
                                VStack(alignment:.leading,spacing:4) {
                                    Text(failure.label)
                                    Text(failure.reason).font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    let missing = pending.subtracting(update.failures.map(\.id))
                    if !missing.isEmpty {
                        Section("尚未完成") {
                            ForEach(update.sources.filter { missing.contains($0.id) }) { Text($0.label) }
                        }
                    }
                }
                .researchListStyle().navigationTitle("更新详情")
            } label: {
                VStack(alignment:.leading,spacing:4) {
                    let stopped = update.stopRequested ? "已停止 · " : ""
                    Text("\(stopped)完成 \(update.saved.count)/\(total) · 新增 \(update.added) 篇")
                        .font(.subheadline).monospacedDigit()
                    if let reason = update.issue ?? update.failures.first?.reason {
                        Text(reason).font(.footnote).foregroundStyle(.secondary)
                            .lineLimit(size.isAccessibilitySize ? nil : 2)
                    }
                }
            }
            if !update.remaining(in:model.data.feeds).isEmpty {
                Button("重试未完成的订阅") { Task { await model.retryRemaining() } }
            }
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
            InboxUpdateControls()
            ForEach(model.data.feeds) { feed in
                Button { editing = feed } label: {
                    VStack(alignment:.leading,spacing:6) {
                        Text(feed.label).font(.body.weight(.medium)).foregroundStyle(.primary)
                        Text([ResearchCatalog.sourceKinds[feed.kind] ?? "",feed.value == feed.label ? "" : feed.value,
                              ResearchCatalog.abstractPreference(kind:feed.kind,value:feed.value) ?? ""].filter { !$0.isEmpty }.joined(separator:" · "))
                            .foregroundStyle(.secondary).font(.footnote)
                    }.multilineTextAlignment(.leading).padding(.vertical,3)
                }
                .swipeActions { Button("取消订阅",role:.destructive) { removing = feed } }
                .swipeActions(edge:.leading,allowsFullSwipe:false) {
                    Button("更新",systemImage:"arrow.clockwise") { Task { await model.fetch([feed]) } }
                        .tint(.accentColor).disabled(model.fetching)
                }
                .contextMenu {
                    Button("更新此订阅",systemImage:"arrow.clockwise") { Task { await model.fetch([feed]) } }
                        .disabled(model.fetching)
                    Button("取消订阅",systemImage:"trash",role:.destructive) { removing = feed }
                }
            }
        }
        .researchListStyle()
        .navigationTitle("订阅").navigationBarTitleDisplayMode(.inline)
        .refreshable { await model.fetch(model.data.feeds) }
        .sheet(isPresented:$adding) { ResearchSourceEditor().environmentObject(model) }
        .sheet(item:$editing) { feed in ResearchSourceEditor(feed:feed).environmentObject(model) }
        .confirmationDialog("取消这项订阅？",isPresented:Binding(get:{removing != nil},set:{if !$0 { removing = nil }}),titleVisibility:.visible,presenting:removing) { f in
            Button("取消订阅",role:.destructive) {
                model.act { try model.unsubscribe(f) }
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
                TextField(kind == "journal" ? "期刊名或 ISSN，多个 ISSN 用逗号分隔" : kind == "cites" ? "文献 DOI" : (ResearchCatalog.sourceKinds[kind] ?? "检索词"),text:$value,axis:.vertical)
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
                            try model.subscribe(source,editing:feed)
                            dismiss()
                        } catch { self.error = error.localizedDescription }
                    }.disabled(value.researchTrim.isEmpty)
                }
            }
        }
    }
}

private extension ResearchCandidate {
    var inboxTitle: String { title.researchTrim.isEmpty ? titleZh : title }
    var status: String { InboxFolder(rawValue:decision)?.title ?? decision }
    var summaryLabel: String? {
        if conflict { return "两端有分歧" }
        switch extra {
        case "check": return "待核对"
        case "unavailable": return "无摘要"
        case "filled": return "后补摘要"
        default: return abstract.isEmpty ? "缺摘要" : nil
        }
    }
    var canWait: Bool { abstract.researchTrim.isEmpty && extra != "unavailable" }
    var exportLine: String { doi.isEmpty ? "# 无 DOI  " + inboxTitle : doi }
}

private struct InboxHeading: View {
    let row: ResearchCandidate
    var history = false
    @Environment(\.dynamicTypeSize) private var size
    var body: some View {
        VStack(alignment:.leading, spacing:6) {
            let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment:.leading,spacing:4)) : AnyLayout(HStackLayout(spacing:7))
            layout {
                Text(row.journal.isEmpty ? (row.days.last ?? "") : row.journal)
                    .font(.footnote.weight(.semibold)).foregroundStyle(ReaderPalette.ink)
                    .lineLimit(size.isAccessibilitySize ? nil : 1)
                if !row.note.isEmpty { Image(systemName:"note.text").accessibilityLabel("有笔记").foregroundStyle(ReaderPalette.ink) }
                if let badge = row.summaryLabel {
                    Text(badge).font(.caption).foregroundStyle(row.conflict || row.extra == "check" ? ReaderPalette.ochre : ReaderPalette.secondary)
                        .padding(.vertical,3).padding(.horizontal,6).background(ReaderPalette.paper,in:RoundedRectangle(cornerRadius:5))
                        .fixedSize(horizontal:!size.isAccessibilitySize,vertical:true)
                }
            }
            Text(row.inboxTitle.paperDisplayTitle).font(.body.weight(.medium)).lineSpacing(2)
                .lineLimit(size.isAccessibilitySize ? nil : 4).foregroundStyle(.primary)
            let sub = [row.authors, row.year > 0 ? String(row.year) : "", history ? row.status : ""].filter { !$0.isEmpty }
            if !sub.isEmpty {
                Text(sub.joined(separator:" · ")).font(.footnote).foregroundStyle(.secondary)
                    .lineLimit(size.isAccessibilitySize ? nil : 2)
            }
            if history, let date = row.days.max() {
                let suffix = row.days.count > 1 ? " · 共 \(row.days.count) 个收录日" : ""
                Text(date + suffix).font(.caption).foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.leading).fixedSize(horizontal:false,vertical:true)
        .padding(.vertical,6).frame(maxWidth:.infinity,alignment:.leading)
        .accessibilityElement(children:.combine)
    }
}

struct MobileResearchInbox: View {
    let papers: [LibraryPaper], open: (LibraryPaper) -> Void
    @EnvironmentObject private var model: MobileResearchStore
    @Environment(\.dynamicTypeSize) private var textSize
    @ObservedObject private var sync = MobileSyncController.shared
    @State private var filter = InboxFilter()
    @State private var editing = false
    @State private var selected = Set<String>()
    @State private var detail: InboxQueue?
    @State private var slice = 80
    @State private var showFilters = false
    @State private var showCompare = false
    @State private var showProject = false
    @State private var lastSelection = ""
    @State private var showReports = false

    private var menu: some View {
        Menu {
            Button(editing ? "结束多选" : "多选",systemImage:"checklist") { toggleEditing() }
            Button("筛选",systemImage:"line.3.horizontal.decrease") { showFilters = true }
            if filter.folder == .wanted {
                let visible = filter.results(in:model.data)
                if !visible.isEmpty {
                    ShareLink(item:visible.map(\.exportLine).joined(separator:"\n")) {
                        Label("导出当前想读（\(visible.count) 篇）",systemImage:"square.and.arrow.up")
                    }
                }
            }
            Section {
                NavigationLink { ResearchSubscriptions().environmentObject(model) } label: {
                    Label("管理订阅（\(model.data.feeds.count)）",systemImage:"dot.radiowaves.left.and.right")
                }
                Button("只补查摘要",systemImage:"text.magnifyingglass") {
                    Task { await model.fetch(model.data.feeds,abstractOnly:true) }
                }.disabled(model.fetching || model.data.candidates.isEmpty)
                Button("更新记录",systemImage:"clock.arrow.circlepath") { showReports = true }
                if sync.connected {
                    Button(sync.working ? "正在同步" : "立即同步",systemImage:"icloud.and.arrow.down") {
                        sync.requestRefresh(manual:true)
                    }.disabled(sync.working)
                }
            }
            Section("收件箱") {
                ForEach(InboxFolder.allCases) { folder in
                    Button(folder.title,systemImage:filter.folder == folder ? "checkmark" : folder.icon) { change(folder) }
                }
            }
        } label: { Label("收件箱选项",systemImage:"ellipsis.circle") }
    }

    var body: some View {
        let rows = filter.results(in:model.data)
        let selectedRows = rows.filter { selected.contains($0.id) }
        ScrollViewReader { scroll in
            List {
                Section {
                    InboxUpdateControls(source:filter.source)
                    if model.data.feeds.isEmpty {
                        NavigationLink { ResearchSubscriptions().environmentObject(model) } label: {
                            Label("管理订阅",systemImage:"dot.radiowaves.left.and.right")
                        }
                    } else if model.inboxUpdate == nil,let report = model.reports.first, !report.pending.isEmpty {
                        Button { showReports = true } label: {
                            Label("上次有 \(report.pending.count) 个订阅未完成",systemImage:"clock.arrow.circlepath")
                                .font(.footnote).foregroundStyle(ReaderPalette.ochre)
                        }
                    }
                }
                folderRow
                if filter.folder == .history {
                    InboxCalendar(filter:$filter)
                }
                if filter.defaultQueue, !editing,let cursor = model.data.candidate(model.data.cursor), cursor.decision == "new", cursor.id != rows.first?.id {
                    Button { present(cursor, rows:rows) } label: {
                        VStack(alignment:.leading,spacing:4) {
                            Label("接着筛",systemImage:"bookmark").font(.footnote.weight(.semibold)).foregroundStyle(ReaderPalette.ink)
                            Text(cursor.inboxTitle.paperDisplayTitle).font(.callout).multilineTextAlignment(.leading).foregroundStyle(.primary).lineLimit(2)
                        }
                    }
                }
                Section {
                    if rows.isEmpty { empty }
                    ForEach(rows.prefix(slice)) { row in
                        rowButton(row, rows:rows)
                            .id(row.id)
                    }
                    if rows.count > slice {
                        Button("再看 \(min(80,rows.count - slice)) 篇") { slice += 80 }
                            .onAppear { if !editing { slice += 80 } }
                    }
                } header: {
                    HStack(spacing:6) {
                        Text("\(filter.folder.title) · \(rows.count)").monospacedDigit()
                        Spacer()
                        if filter.restricts {
                            Button("清除") { filter = InboxFilter(folder:filter.folder) }
                                .accessibilityLabel("清除筛选与搜索")
                        }
                        Button {
                            showFilters = true
                        } label: { Label("筛选",systemImage:filter.restricts ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle") }
                        .frame(minHeight:44)
                    }.textCase(nil)
                }
            }
            .researchListStyle()
            .onChange(of:detail) { _,new in
                if new == nil { restorePosition(rows,scroll:scroll) }
            }
            .onChange(of:filter) { _,_ in
                slice = 80
                selected.removeAll()
            }
        }
        .navigationTitle("收件箱").navigationBarTitleDisplayMode(.inline)
        .searchable(text:$filter.search,prompt:"题名、作者、笔记或 DOI")
        .toolbar {
            ToolbarItem(placement:.topBarTrailing) {
                if editing {
                    Button("完成") { toggleEditing() }
                } else { menu }
            }
        }
        .safeAreaInset(edge:.bottom) {
            if editing { selectionBar(selectedRows) }
            else if let u = model.inboxUndo {
                Button {
                    model.act { lastSelection = try model.undoInbox() }
                } label: {
                    Label("撤销" + (u.isNote ? "笔记更改" : "「\(u.after.status)」"),systemImage:"arrow.uturn.backward")
                        .font(.subheadline.weight(.medium)).frame(maxWidth:.infinity,minHeight:44)
                }.background(.regularMaterial)
            }
        }
        .refreshable { await model.fetchSelection(filter.source) }
        .sheet(isPresented:$showFilters) { InboxFilters(filter:filter) { filter = $0 }.environmentObject(model) }
        .sheet(isPresented:$showReports) { InboxReports().environmentObject(model) }
        .sheet(isPresented:$showCompare) { InboxComparison(rows:selectedRows) }
        .sheet(isPresented:$showProject) {
            InboxProject(rows:selectedRows,papers:papers) { if editing { toggleEditing() } }.environmentObject(model)
        }
        .navigationDestination(item:$detail) { queue in
            InboxArticle(queue:queue,filter:filter,papers:papers,open:open) { lastSelection = $0 }.environmentObject(model)
        }
        .onChange(of:model.data.feeds.map(\.id)) { _,ids in if !ids.contains(filter.source) { filter.source = "" } }
    }

    private var folderRow: some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal,showsIndicators:false) {
                HStack(spacing:7) {
                    ForEach([InboxFolder.new,.wanted,.later,.waiting,.history,.ignored,.fetched,.archived]) { f in
                        let active = f == filter.folder
                        Button(f.title) { change(f) }
                            .buttonStyle(.plain)
                            .font(.subheadline.weight(active ? .semibold : .regular))
                            .fixedSize()
                            .frame(minHeight:44).padding(.horizontal,12)
                            .foregroundStyle(active ? ReaderPalette.ink : .primary)
                            .background(active ? ReaderPalette.wash : Color.clear,in:Capsule())
                            .accessibilityAddTraits(active ? .isSelected : [])
                            .accessibilityIdentifier("inbox.folder.\(f.rawValue)")
                            .id(f)
                    }
                }
            }
            .onChange(of:filter.folder) { _,f in reader.scrollTo(f,anchor:.center) }
        }
        .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
    }
    @ViewBuilder private var empty: some View {
        if !model.fetching {
            let emptyDate = !filter.day.isEmpty && model.data.daily[filter.day,default:0] == 0
            let title = emptyDate ? "这天的清单没有文章" : filter.restricts ? "没有符合条件的文献" : filter.folder == .new && !model.data.candidates.isEmpty ? "待筛已清空" : "暂无文献"
            ContentUnavailableView {
                Label(title,systemImage:filter.folder.icon)
            } description: {
                if emptyDate { Text("空清单无法证明当天所有订阅均已查完。") }
            } actions: {
                if filter.restricts { Button("清除筛选") { filter = InboxFilter(folder:filter.folder) } }
                else if filter.folder == .new && !model.data.candidates.isEmpty { Button("查看想读") { change(.wanted) } }
            }.listRowBackground(Color.clear)
        } else { ProgressView().frame(maxWidth:.infinity) }
    }
    private func change(_ folder: InboxFolder) {
        filter = InboxFilter(folder:folder)
        editing = false
        selected.removeAll()
    }
    private func toggleEditing() { editing.toggle(); selected.removeAll() }
    private func present(_ row: ResearchCandidate, rows: [ResearchCandidate]) {
        lastSelection = row.id
        detail = InboxQueue(row,rows:rows)
    }
    private func restorePosition(_ rows: [ResearchCandidate],scroll: ScrollViewProxy) {
        guard let i = rows.firstIndex(where: { $0.id == lastSelection }) else { return }
        slice = max(slice,i+1)
        let id = rows[i].id
        Task { @MainActor in await Task.yield(); scroll.scrollTo(id,anchor:.center) }
    }
    private func rowButton(_ row: ResearchCandidate,rows: [ResearchCandidate]) -> some View {
        Button {
            if editing {
                if !selected.insert(row.id).inserted { selected.remove(row.id) }
            } else { present(row,rows:rows) }
        } label: {
            HStack(spacing:12) {
                if editing {
                    Image(systemName:selected.contains(row.id) ? "checkmark.circle.fill" : "circle")
                        .font(.title2).foregroundStyle(ReaderPalette.ink)
                }
                InboxHeading(row:row,history:filter.folder == .history)
                if !editing { Image(systemName:"chevron.right").font(.caption.weight(.bold)).foregroundStyle(.tertiary) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected.contains(row.id) ? .isSelected : [])
        .accessibilityIdentifier("inbox.row.\(row.id)")
        .swipeActions(edge:.trailing,allowsFullSwipe:false) {
            if !editing && !row.conflict {
                if row.decision != "ignored" { Button("略过") { model.choose(row,"ignored") }.tint(.gray) }
                if row.decision != "wanted" { Button("想读") { model.choose(row,"wanted") }.tint(ReaderPalette.ink) }
                if row.decision != "later" { Button("稍后") { model.choose(row,"later") }.tint(.orange) }
            }
        }
    }
    private func selectionBar(_ rows: [ResearchCandidate]) -> some View {
        let layout = textSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing:4)) : AnyLayout(HStackLayout(spacing:12))
        return layout {
            Text("已选 \(rows.count)").monospacedDigit()
            if !textSize.isAccessibilitySize { Spacer(minLength:0) }
            if (2...3).contains(rows.count) {
                Button("对照") { showCompare = true }.frame(minHeight:44)
            }
            Button("加入项目") { showProject = true }.frame(minHeight:44).disabled(rows.isEmpty)
            ShareLink(item:rows.map(\.exportLine).joined(separator:"\n")) {
                Label("导出所选题录",systemImage:"square.and.arrow.up").labelStyle(.iconOnly).frame(minWidth:44,minHeight:44)
            }.disabled(rows.isEmpty)
        }
        .font(.subheadline.weight(.medium)).padding(.horizontal,16).background(.regularMaterial)
    }
}


private struct InboxCalendar: View {
    @EnvironmentObject private var model: MobileResearchStore
    @Binding var filter: InboxFilter
    var body: some View {
        let d = model.data
        let all = filter.month.isEmpty
        let bars = all ? d.monthly.merging(Dictionary(uniqueKeysWithValues:Set(d.days.map { String($0.prefix(7)) }).map { ($0,0) }),uniquingKeysWith:{ n,_ in n }) : Dictionary(uniqueKeysWithValues:d.days.filter { $0.hasPrefix(filter.month) }.map { ($0,d.daily[$0] ?? 0) })
        let maxValue = max(bars.values.max() ?? 0,1)
        if !bars.isEmpty {
            VStack(alignment:.leading,spacing:6) {
                HStack {
                    Text(all ? "按收录日回看" : filter.month).font(.subheadline.weight(.medium))
                    Spacer()
                    if !all {
                        Button("全部月份") { filter.month = ""; filter.day = "" }
                            .buttonStyle(.borderless).font(.subheadline).frame(minHeight:44)
                    }
                }
                ScrollView(.horizontal,showsIndicators:true) {
                    HStack(alignment:.bottom,spacing:0) {
                        ForEach(bars.keys.sorted(by:>),id:\.self) { date in
                            let n = bars[date] ?? 0
                            let active = date == filter.day
                            Button {
                                if all { filter.month = date }
                                else { filter.day = active ? "" : date }
                            } label: {
                                VStack(spacing:5) {
                                    Text("\(n)").font(.caption.monospacedDigit())
                                    RoundedRectangle(cornerRadius:3)
                                        .fill(active ? ReaderPalette.ink : ReaderPalette.ink.opacity(0.52))
                                        .frame(width:26,height:max(2,38 * CGFloat(n) / CGFloat(maxValue)))
                                    Text(String(date.suffix(2)) + (all ? " 月" : " 日")).font(.caption)
                                }
                                .frame(minWidth:46)
                                .padding(.vertical,6)
                                .background(active ? ReaderPalette.wash : .clear,in:RoundedRectangle(cornerRadius:9))
                            }
                            .foregroundStyle(active ? ReaderPalette.ink : ReaderPalette.secondary)
                            .buttonStyle(.plain)
                            .accessibilityLabel("\(date)，\(n) 篇")
                            .accessibilityAddTraits(active ? .isSelected : [])
                        }
                    }
                    .padding(.bottom,5)
                }.id(filter.month)
            }
        }
    }
}

private struct InboxFilters: View {
    @State var filter: InboxFilter
    let apply: (InboxFilter) -> Void
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var model: MobileResearchStore
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("分组",selection:$filter.folder) {
                        ForEach(InboxFolder.allCases) { Text($0.title).tag($0) }
                    }
                    Picker("资料",selection:$filter.availability) {
                        ForEach(InboxAvailability.allCases) { Text($0.rawValue).tag($0) }
                    }
                    Picker("期刊",selection:$filter.journal) {
                        Text("全部期刊").tag("")
                        ForEach(model.data.journals,id:\.self) { Text($0).tag($0) }
                    }
                    Picker("订阅",selection:$filter.source) {
                        Text("全部订阅").tag("")
                        ForEach(model.data.feeds) { Text($0.label).tag($0.id) }
                    }
                }
                Section("收录日期") {
                    Picker("月份",selection:$filter.month) {
                        Text("全部月份").tag("")
                        ForEach(Set(model.data.days.map { String($0.prefix(7)) }).sorted(by:>),id:\.self) { Text($0).tag($0) }
                    }.onChange(of:filter.month) { _,month in if !filter.day.hasPrefix(month) || month.isEmpty { filter.day = "" } }
                    if !filter.month.isEmpty {
                        Picker("日期",selection:$filter.day) {
                            Text("整月").tag("")
                            ForEach(model.data.days.filter { $0.hasPrefix(filter.month) },id:\.self) { Text($0).tag($0) }
                        }
                    }
                }
                Button("清除条件") { filter = InboxFilter(folder:filter.folder) }
            }
            .researchListStyle()
            .navigationTitle("筛选 · \(filter.results(in:model.data).count) 篇").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement:.confirmationAction) { Button("完成") { apply(filter);dismiss() } }
            }
        }
    }
}

private struct InboxReports: View {
    @EnvironmentObject private var model: MobileResearchStore
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                if model.reports.isEmpty {
                    ContentUnavailableView("本机还没有更新记录",systemImage:"clock.arrow.circlepath")
                        .listRowBackground(Color.clear)
                }
                ForEach(model.reports,id:\.id) { report in
                    NavigationLink {
                        InboxReportDetail(report:report) { dismiss() }.environmentObject(model)
                    } label: {
                        VStack(alignment:.leading,spacing:5) {
                            Text(String(report.cutoff.prefix(16)).replacingOccurrences(of:"T",with:" ")).font(.headline)
                            Text(report.abstractOnly == true ? report.abstractSummary : "完成 \(report.completed)/\(report.sources) · 新增 \(report.added) · 补全 \(report.filled)").font(.subheadline)
                            if !report.pending.isEmpty {
                                Text("待补查 \(report.pending.count) 个订阅").font(.footnote).foregroundStyle(ReaderPalette.ochre)
                            }
                            if report.retryOf != nil { Text("原窗口补查").font(.footnote).foregroundStyle(.secondary) }
                        }
                    }
                }
                if model.canLoadMoreReports {
                    Button("更早的更新记录") { Task { await model.loadMoreReports() } }
                }
            }.researchListStyle().navigationTitle("本机更新记录").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement:.confirmationAction) { Button("完成") { dismiss() } } }
        }
    }
}

private struct InboxReportDetail: View {
    let report: InboxRefreshReport
    let close: () -> Void
    @EnvironmentObject private var model: MobileResearchStore
    var body: some View {
        List {
            Section {
                Text("截至 \(report.cutoff)")
                if let reason = report.reason { Text(reason).foregroundStyle(ReaderPalette.ochre) }
                if report.abstractOnly == true || (report.waitingChecked ?? 0) > 0 {
                    Text(report.abstractSummary)
                }
                if let sources = report.providerSummary { Text(sources).font(.footnote).foregroundStyle(.secondary) }
                if let issue = report.waitingIssue { Text(issue).foregroundStyle(ReaderPalette.ochre) }
                if !report.pending.isEmpty {
                    Button("补查未完成的订阅") {
                        close()
                        Task { await model.retry(report) }
                    }.disabled(model.fetching || !model.data.feeds.contains { report.pending.contains($0.id) })
                }
            }
            ForEach(report.details,id:\.id) { s in
                Section {
                    Text(s.label).font(.headline)
                    if !s.from.isEmpty { Text(s.from + " — " + s.through).foregroundStyle(.secondary).font(.footnote) }
                    if let reason = s.reason { Text(reason).foregroundStyle(ReaderPalette.ochre) }
                    if s.status == "complete" {
                        Text("新增 \(s.added) · 补全 \(s.filled)").font(.subheadline)
                    }
                    if !s.probes.isEmpty {
                        DisclosureGroup("查询明细") {
                            ForEach(s.probes.indices,id:\.self) { i in
                                let p = s.probes[i]
                                VStack(alignment:.leading,spacing:5) {
                                    Text([p.issn,p.axis,p.reused ? "沿用已核结果" : ""].filter { !$0.isEmpty }.joined(separator:" · "))
                                    Text("\(p.pages) 页 · \(p.received)/\(p.total.map(String.init) ?? "待核") 条 · \(status(p.status))")
                                        .font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                } header: { Text(status(s.status)) }
            }
        }.researchListStyle().navigationTitle("更新详情")
    }
    private func status(_ s: String) -> String {
        switch s {
        case "complete": return "已查完"
        case "failed": return "未查完"
        default: return "尚未完成"
        }
    }
}

private struct InboxComparison: View {
    let rows: [ResearchCandidate]
    @Environment(\.dismiss) private var dismiss
    @State private var selected = 0
    var body: some View {
        NavigationStack {
            VStack(spacing:10) {
                Picker("文献",selection:$selected) {
                    ForEach(rows.indices,id:\.self) { i in
                        Text("第 \(i+1) 篇").tag(i)
                    }
                }.pickerStyle(.segmented).padding(.horizontal)
                TabView(selection:$selected) {
                    ForEach(rows.indices,id:\.self) { i in
                        let row = rows[i]
                        ScrollView {
                            VStack(alignment:.leading,spacing:18) {
                                InboxTitle(row:row)
                                if !row.note.isEmpty { Text(row.note).foregroundStyle(ReaderPalette.ink) }
                                InboxAbstract(row:row)
                            }.padding(.horizontal,20).padding(.bottom,30)
                        }.tag(i)
                    }
                }.tabViewStyle(.page(indexDisplayMode:.never))
            }
            .background(ReaderPalette.paper)
            .navigationTitle("对照文献").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement:.confirmationAction) { Button("完成") { dismiss() } } }
        }
    }
}

private struct InboxProject: View {
    let rows: [ResearchCandidate], papers: [LibraryPaper]
    let done: () -> Void
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var model: MobileResearchStore
    @EnvironmentObject private var experience: LibraryExperienceStore
    @ObservedObject private var sync = MobileSyncController.shared
    @State private var project = ""
    @State private var error: String?
    var body: some View {
        let targets = experience.collections.filter { !$0.isTemporary && model.item($0.id).kind == .project }
        let library = InboxLibrary(papers)
        let matches = rows.compactMap { library.match($0) }
        let selection = targets.first { $0.id == project }
        NavigationStack {
            List {
                Section {
                    LabeledContent("选中文献",value:"\(rows.count)")
                    LabeledContent("书库中已有",value:"\(matches.count)")
                    LabeledContent("仅加入题录",value:"\(rows.count - matches.count)")
                    if let selection {
                        let existing = Set(selection.items)
                        let count = matches.filter { existing.contains($0.id) }.count
                        if count > 0 { LabeledContent("已在项目内",value:"\(count)") }
                    }
                    if rows.count > 500 { Text("每次最多加入 500 篇，请缩小选择范围。").foregroundStyle(ReaderPalette.ochre) }
                    if let error { Text(error).foregroundStyle(.red) }
                } footer: { Text("关联 DOI 一致的文献及本机已取回的 PDF。其余只存题录，不会自动下载或付费。") }
                Section("选择项目") {
                    if targets.isEmpty { Text("在「研究」中建立项目后即可加入。").foregroundStyle(.secondary) }
                    ForEach(targets) { list in
                        Button {
                            project = list.id
                        } label: {
                            HStack {
                                Text(list.name).foregroundStyle(.primary).multilineTextAlignment(.leading)
                                Spacer()
                                if rows.allSatisfy({ $0.projects.contains(list.id) }) { Text("已有题录").font(.footnote).foregroundStyle(.secondary) }
                                if project == list.id { Image(systemName:"checkmark") }
                            }.frame(minHeight:44)
                        }.accessibilityAddTraits(project == list.id ? .isSelected : [])
                    }
                }
            }
            .researchListStyle().navigationTitle("加入项目").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement:.confirmationAction) {
                    Button("加入") {
                        guard let selection else { return }
                        do {
                            try model.assign(rows,to:selection,library:library,experience:experience)
                            dismiss()
                            done()
                        } catch { self.error = error.localizedDescription }
                    }.disabled(selection == nil || rows.isEmpty || rows.count > 500 || sync.merging)
                }
            }
        }
    }
}


private struct InboxTitle: View {
    let row: ResearchCandidate
    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            if !row.journal.isEmpty {
                Text(row.journal).font(.subheadline.weight(.semibold)).foregroundStyle(ReaderPalette.ink)
            }
            Text(row.inboxTitle.paperDisplayTitle)
                .font(.system(.title2,design:.serif,weight:.semibold))
                .lineSpacing(3).accessibilityAddTraits(.isHeader)
            if !row.titleZh.researchTrim.isEmpty && row.titleZh.researchTrim != row.inboxTitle.researchTrim {
                Text(row.titleZh.paperDisplayTitle).font(.body).foregroundStyle(ReaderPalette.secondary).lineSpacing(3)
            }
            if !row.authors.isEmpty { Text(row.authors).font(.subheadline).lineSpacing(2) }
            let reference = [row.published.isEmpty && row.year > 0 ? String(row.year) : row.published, row.doi]
                .filter { !$0.isEmpty }.joined(separator:" · ")
            if !reference.isEmpty { Text(reference).font(.footnote).foregroundStyle(.secondary) }
        }.frame(maxWidth:.infinity,alignment:.leading).textSelection(.enabled)
    }
}

private struct InboxAbstract: View {
    @EnvironmentObject private var model: MobileResearchStore
    let row: ResearchCandidate
    @State private var translated = true
    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            if row.abstract.researchTrim.isEmpty {
                Text(row.extra == "unavailable" ? "出版方未提供摘要"
                     : row.extra == "check" ? "题录待核对" : row.doi.isEmpty ? "缺少 DOI，无法自动补查"
                     : model.checkedAbstracts.contains(row.id) ? "已补查，暂未取得完整原摘要"
                     : row.decision == "waiting" ? "已列为优先补查" : "暂未取得原摘要")
                    .font(.subheadline.weight(.medium)).foregroundStyle(ReaderPalette.secondary)
            } else {
                HStack {
                    Text("Abstract").font(.headline).accessibilityAddTraits(.isHeader)
                    if row.extra == "filled" { Text("后补摘要").font(.footnote).foregroundStyle(ReaderPalette.ink) }
                }
                Text(row.abstract).font(.system(.body,design:.serif)).lineSpacing(5).textSelection(.enabled)
                if !row.abstractZh.researchTrim.isEmpty && row.abstractZh.researchTrim != row.abstract.researchTrim {
                    DisclosureGroup(isExpanded:$translated) {
                        Text(row.abstractZh).font(.callout).foregroundStyle(ReaderPalette.secondary).lineSpacing(5)
                            .frame(maxWidth:.infinity,alignment:.leading).textSelection(.enabled).padding(.top,8)
                    } label: {
                        Text("中文摘要").font(.subheadline.weight(.medium)).foregroundStyle(ReaderPalette.secondary)
                    }
                    .padding(14).background(ReaderPalette.wash.opacity(0.6),in:RoundedRectangle(cornerRadius:12))
                }
            }
        }.frame(maxWidth:.infinity,alignment:.leading)
    }
}

private struct InboxNote: View {
    let row: ResearchCandidate
    @EnvironmentObject private var model: MobileResearchStore
    @Environment(\.dismiss) private var dismiss
    @State private var draft: String
    @State private var failure: String?
    init(row: ResearchCandidate) {
        self.row = row
        _draft = State(initialValue:row.note)
    }
    var body: some View {
        NavigationStack {
            Form {
                Text(row.inboxTitle.paperDisplayTitle).font(.headline)
                if row.conflict {
                    Section("两端记录") {
                        ForEach(row.history.indices,id:\.self) { i in Text(row.history[i]).textSelection(.enabled) }
                    }
                }
                Section {
                    TextEditor(text:$draft).frame(minHeight:180)
                    if let failure { Text(failure).foregroundStyle(.red) }
                } footer: { Text("\(draft.count) / 3000").monospacedDigit() }
            }
            .researchListStyle().navigationTitle("初筛笔记").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement:.confirmationAction) {
                    Button("保存") {
                        do {
                            try model.annotate(row,note:draft.researchTrim)
                            dismiss()
                        } catch { failure = error.localizedDescription }
                    }.disabled(draft.count > 3000 || (!row.conflict && draft.researchTrim == row.note))
                }
            }
            .interactiveDismissDisabled(draft.researchTrim != row.note)
        }
    }
}

private struct InboxHistoryDetail: View {
    let row: ResearchCandidate
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(row.inboxTitle.paperDisplayTitle).font(.headline)
                    LabeledContent("当前状态", value:row.status)
                    LabeledContent("有记录的日期",value:"\(row.days.count) 天")
                }
                Section {
                    ForEach(row.history.indices.reversed(),id:\.self) { index in
                        Text(row.history[index]).font(.subheadline).lineSpacing(3).textSelection(.enabled)
                    }
                    if row.history.isEmpty {
                        ForEach(row.days,id:\.self) { date in Text(date) }
                    }
                } header: { Text("收录与操作") }
                footer: { Text("旧清单可在之后补充资料，收录日期只说明这一天有记录。") }
            }.researchListStyle().navigationTitle("收录历史").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement:.confirmationAction) { Button("完成") { dismiss() } } }
        }
    }
}

private struct InboxArticle: View {
    let queue: InboxQueue
    let filter: InboxFilter?
    let papers: [LibraryPaper], open: (LibraryPaper) -> Void
    let moved: (String) -> Void
    @EnvironmentObject private var model: MobileResearchStore
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var experience: LibraryExperienceStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var size
    @Environment(\.colorScheme) private var appearance
    @State private var id: String
    @State private var editingNote: ResearchCandidate?
    @State private var trace: ResearchCandidate?
    @State private var project: ResearchCandidate?
    @State private var fetching = false
    @State private var imports = [String:LibraryPaper]()
    @State private var failure: String?
    @State private var confirm: InboxFolder?
    @State private var feedback: String?
    @State private var lookup: InboxLibrary
    init(queue: InboxQueue, filter: InboxFilter?, papers:[LibraryPaper],open:@escaping (LibraryPaper)->Void,moved:@escaping (String)->Void) {
        self.queue = queue; self.filter = filter; self.papers = papers; self.open = open; self.moved = moved
        _id = State(initialValue:queue.id)
        _lookup = State(initialValue:InboxLibrary(papers))
    }
    private func neighbor(_ forward: Bool) -> String? {
        queue.next(id,forward:forward,in:model.data,filter:filter)
    }
    private var remembersPosition: Bool { filter?.defaultQueue == true }
    private func jump(_ to: String?) {
        guard let to else { return }
        id = to
        feedback = nil
        moved(to)
        if remembersPosition { model.resume(to) }
    }
    private func select(_ row: ResearchCandidate,_ state: InboxFolder) {
        let advances = filter != nil && filter?.folder != .history
        let next = advances ? (neighbor(true) ?? neighbor(false)) : nil
        do {
            try model.decide(row,state.rawValue,next:remembersPosition ? next : nil)
            feedback = state == .ignored ? "已略过" : "已移至「\(state.title)」"
            if advances {
                id = next ?? ""
                if let next { moved(next) }
            }
        } catch { failure = error.localizedDescription }
    }
    private func request(_ row: ResearchCandidate,_ target: InboxFolder) {
        if row.conflict { confirm = target } else { select(row,target) }
    }
    private var canUndo: Bool {
        guard let undo = model.inboxUndo else { return false }
        return queue.ids.contains(undo.before.id)
    }
    private func undo() {
        do { jump(try model.undoInbox()) }
        catch { failure = error.localizedDescription }
    }
    var body: some View {
        let row = model.data.candidate(id)
        Group {
            if let row {
                ScrollView {
                    VStack(alignment:.leading,spacing:18) {
                        InboxTitle(row:row)
                        articleTools(row)
                        if row.conflict || row.extra == "check" {
                            Button {
                                trace = row
                            } label: {
                                Label(row.conflict ? "两端有不同记录，先查看再决定" : "这条题录需要核对",systemImage:"exclamationmark.triangle")
                                    .font(.callout).foregroundStyle(ReaderPalette.ochre)
                            }
                        }
                        if let stored = filter, stored.folder != .history, !stored.matches(row) {
                            Text("当前为「\(row.status)」，仍可查看这篇文章。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        if !row.note.isEmpty {
                            Text(row.note).font(.callout).foregroundStyle(ReaderPalette.ink).lineSpacing(3)
                                .padding(12).frame(maxWidth:.infinity,alignment:.leading)
                                .background(ReaderPalette.wash,in:RoundedRectangle(cornerRadius:12)).textSelection(.enabled)
                        }
                        Divider()
                        InboxAbstract(row:row)
                        if row.canWait && row.decision != "waiting" {
                            Button("等摘要",systemImage:"hourglass") { request(row,.waiting) }
                                .buttonStyle(.bordered).controlSize(.large)
                        }
                        Divider()
                        libraryActions(row)
                    }
                    .padding(.horizontal,21).padding(.vertical,18)
                    .frame(maxWidth:730)
                }
                .id(row.id)
                .safeAreaInset(edge:.bottom,spacing:0) { decisions(row) }
            } else if id.isEmpty {
                ContentUnavailableView {
                    Label("这轮筛完了",systemImage:"checkmark.circle")
                } description: {
                    Text("想读 \(model.data.candidates.filter { $0.decision == "wanted" }.count) 篇 · 稍后 \(model.data.candidates.filter { $0.decision == "later" }.count) 篇")
                } actions: {
                    Button("返回收件箱") { dismiss() }
                    if canUndo { Button("撤销上一步",systemImage:"arrow.uturn.backward") { undo() } }
                }
            } else {
                ContentUnavailableView("这条记录已变更",systemImage:"tray",description:Text("请返回收件箱重新查看。"))
            }
        }
        .background(ReaderPalette.paper)
        .navigationTitle(row.map { $0.status } ?? "收件箱").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let row {
                ToolbarItemGroup(placement:.topBarTrailing) {
                    Button("上一篇",systemImage:"chevron.up") { jump(neighbor(false)) }.disabled(neighbor(false) == nil || fetching)
                    Button("下一篇",systemImage:"chevron.down") { jump(neighbor(true)) }.disabled(neighbor(true) == nil || fetching)
                    Menu {
                        Button("加入项目",systemImage:"folder.badge.plus") { project = row }
                        Button("初筛笔记",systemImage:"square.and.pencil") { editingNote = row }
                        Button("收录历史",systemImage:"clock.arrow.circlepath") { trace = row }
                        if row.decision != "new" || row.conflict { Button("移回待筛",systemImage:"tray") { request(row,.new) } }
                        if let link = row.link { ShareLink(item:link) }
                        else { ShareLink(item:row.exportLine) }
                    } label: { Label("其他操作",systemImage:"ellipsis.circle") }
                }
            }
        }
        .onAppear { if remembersPosition { model.resume(id) } }
        .sheet(item:$editingNote) { InboxNote(row:$0).environmentObject(model) }
        .sheet(item:$trace) { InboxHistoryDetail(row:$0) }
        .sheet(item:$project) { row in
            InboxProject(rows:[row],papers:papers) { feedback = "题录已加入项目" }.environmentObject(model)
        }
        .alert("未能完成",isPresented:Binding(get:{failure != nil},set:{ if !$0 { failure = nil } })) {
            Button("好",role:.cancel) {}
        } message: { Text(failure ?? "") }
        .confirmationDialog("两端记录有分歧，确认本次选择？",isPresented:Binding(get:{confirm != nil},set:{if !$0 {confirm = nil}}),titleVisibility:.visible,presenting:confirm) { choice in
            if let row {
                Button("设为「\(choice.title)」") { select(row,choice) }
                Button("先看历史") { trace = row }
            }
        } message: { _ in Text("原记录会保留在收录历史，笔记需单独确认。") }
    }

    private func articleTools(_ row: ResearchCandidate) -> some View {
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment:.leading,spacing:4)) : AnyLayout(HStackLayout(spacing:17))
        return layout {
            Button {
                trace = row
            } label: { Label("收录历史",systemImage:"clock.arrow.circlepath").frame(minHeight:44) }
            Button {
                editingNote = row
            } label: { Label(row.note.isEmpty ? "记一笔" : "编辑笔记",systemImage:"square.and.pencil").frame(minHeight:44) }
        }.font(.subheadline).foregroundStyle(ReaderPalette.ink)
    }

    private func decisions(_ row: ResearchCandidate) -> some View {
        VStack(spacing:3) {
            Divider()
            if let feedback {
                Text(feedback).font(.footnote).foregroundStyle(ReaderPalette.secondary).padding(.top,3)
                    .accessibilityLabel("上一项，" + feedback)
            }
            HStack(spacing:6) {
                Button {
                    undo()
                } label: {
                    Image(systemName:"arrow.uturn.backward").frame(minWidth:44,minHeight:46)
                }.accessibilityLabel("撤销上一步").disabled(!canUndo)
                ForEach([InboxFolder.ignored,.later,.wanted]) { state in
                    let primary = state == .wanted
                    let on = state.rawValue == row.decision
                    Button {
                        request(row,state)
                    } label: {
                        HStack(spacing:4) {
                            if !size.isAccessibilitySize && size <= .large {
                                Image(systemName:on ? "checkmark" : state.icon).imageScale(.small)
                            }
                            Text(state == .ignored ? "略过" : state.title).fontWeight(.medium)
                                .lineLimit(1).minimumScaleFactor(0.78)
                        }
                        .frame(maxWidth:.infinity,minHeight:46)
                        .foregroundStyle(primary ? (appearance == .dark ? Color.black : Color.white) : ReaderPalette.ink)
                        .background(primary ? ReaderPalette.ink : ReaderPalette.wash,in:RoundedRectangle(cornerRadius:12))
                    }
                    .disabled(on && !row.conflict)
                    .accessibilityAddTraits(on ? .isSelected : [])
                    .accessibilityIdentifier("inbox.action.\(state.rawValue)")
                }
            }
            .font(.subheadline).dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .buttonStyle(.plain).padding(.horizontal,10).padding(.vertical,6)
            .disabled(fetching)
        }.background(.regularMaterial)
    }

    @ViewBuilder private func libraryActions(_ row: ResearchCandidate) -> some View {
        let matched = imports[row.id] ?? lookup.match(row)
        let linked = experience.collections.filter { row.projects.contains($0.id) }.map(\.name)
        VStack(alignment:.leading,spacing:5) {
            Button("加入项目",systemImage:"folder.badge.plus") { project = row }.frame(minHeight:44)
            if !linked.isEmpty {
                Text(linked.joined(separator:" · ")).font(.footnote).foregroundStyle(ReaderPalette.secondary)
            }
            if let p = matched {
                Button("在书库打开",systemImage:"books.vertical") { open(p) }.frame(minHeight:44)
            } else if !row.oa.isEmpty {
                if fetching { ProgressView("正在取回开放 PDF") }
                else { Button("下载 PDF 到本机",systemImage:"arrow.down.doc") { fetch(row) }.frame(minHeight:44) }
            }
            if let link = row.link {
                Link(destination:link) { Label(row.oa.isEmpty ? "打开文献页面" : "查看开放原文",systemImage:"safari").frame(minHeight:44) }
            }
        }
    }
    private func fetch(_ article: ResearchCandidate) {
        guard !fetching, let engine = MobileIntelligence.researchEngine else { return }
        fetching = true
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
                imports[article.id] = paper
                if MobileIntelligence.researchEngine === engine {
                    InboxLibrary.remember(paper,for:article,device:engine.device)
                    for project in article.projects where experience.collection(project) != nil {
                        experience.add([paper.id],to:project)
                    }
                }
                feedback = "PDF 已在本机保存"
            } catch { failure = error.localizedDescription }
        }
    }
}

struct InboxProjectSection: View {
    let project: ReaderCollection, papers: [LibraryPaper],open:(LibraryPaper)->Void
    @EnvironmentObject private var model: MobileResearchStore
    var body: some View {
        let lookup = InboxLibrary(papers)
        let rows = model.data.candidates.filter { $0.projects.contains(project.id) }
        if !rows.isEmpty {
            Section("收件箱题录 · \(rows.count)") {
                ForEach(rows) { row in
                    NavigationLink {
                        InboxArticle(queue:InboxQueue(row,rows:rows),filter:nil,papers:papers,open:open) { _ in }.environmentObject(model)
                    } label: {
                        VStack(alignment:.leading,spacing:4) {
                            InboxHeading(row:row)
                            let existing = lookup.match(row).map { project.items.contains($0.id) ? "已关联书库" : "书库已有 · 尚未关联" }
                            Text(existing ?? "已收题录 · 未匹配书库")
                                .font(.footnote).foregroundStyle(ReaderPalette.ink)
                        }
                    }
                }
            }
        }
    }
}
