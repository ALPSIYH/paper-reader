import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct InboxPresentationPicker: View {
    @ObservedObject var inbox = Inbox.shared
    var body: some View {
        Picker("收件箱布局", selection:Binding(get:{ inbox.presentation }, set:{ mode in
            Task { await inbox.changePresentation(mode) }
        })) {
            ForEach(InboxPresentation.allCases, id:\.self) { mode in
                Text(mode.rawValue).tag(mode).help(mode.label)
                    .accessibilityLabel(mode.label)
                    .disabled(mode == .focus && inbox.multiple)
            }
        }
        .pickerStyle(.segmented).labelsHidden().fixedSize().disabled(inbox.busy)
        .help(inbox.multiple ? "完成多选后可进入单篇专注" : "并排筛选、单篇专注或按期刊浏览")
    }
}

struct InboxListView: View {
    @EnvironmentObject var store: Store
    @ObservedObject var inbox = Inbox.shared
    @State private var searchTask: Task<Void,Never>?
    @State private var reloadTask: Task<Void,Never>?

    private var scope: InboxScope { inbox.scope }
    private var activeSource: FeedSource? { inbox.sources.first { $0.id == scope.source } }
    private var status: String {
        if inbox.running { return inbox.stage.isEmpty ? "正在更新…" : inbox.stage }
        if let report = inbox.report { return report.label }
        let time = Inbox.when(inbox.lastRefresh)
        return time.isEmpty ? "更新记录" : "最近更新 " + time
    }

    private func filter(_ edit: (inout InboxScope)->Void) {
        var next = scope
        edit(&next)
        inbox.changeScope(next)
    }

    private func switchTo(_ key: String) {
        let next = InboxScope(state:key,source:scope.source,query:scope.query)
        inbox.changeScope(next,restore:scope.source.isEmpty && scope.query.isEmpty)
    }

    private var titleBar: some View {
        HStack(spacing:8) {
            Text("收件箱").font(.system(size:18,weight:.semibold)).foregroundStyle(LibraryStyle.ink)
            Spacer(minLength:0)
            if inbox.running {
                Button("停止") { Task { await inbox.stop() } }.help("完成当前来源后停止")
            } else {
                Button {
                    let source = activeSource?.id
                    Task { await inbox.refresh(source:source) }
                } label: {
                    Label(activeSource == nil ? "立即更新" : "更新此来源",systemImage:"arrow.clockwise")
                }
                .disabled(inbox.sources.isEmpty)
                .help(activeSource.map { "只更新「\($0.label)」" } ?? "更新全部订阅")
            }
            Menu {
                Button("管理来源…") { inbox.sheet = .init(.sources) }
                Button("只补查摘要") { Task { await inbox.refresh(abstractOnly:true) } }
                    .disabled(inbox.running)
                    .help("按 DOI 补查整个收件箱的原摘要，包含历史记录。不会更新订阅或下载全文。")
                Button("更新记录…") { inbox.sheet = .init(.reports) }
                if activeSource != nil {
                    Button("更新全部来源") { Task { await inbox.refresh() } }.disabled(inbox.running)
                }
                Divider()
                Button("撤销上一步") { Task { await inbox.undo() } }.disabled(!inbox.canUndo)
                Button("重新加载本机记录") { Task { await inbox.loadAll() } }
            } label: { Image(systemName:"ellipsis.circle").font(.system(size:15)) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("收件箱选项")
        }
        .controlSize(.small)
    }

    private var statusLine: some View {
        HStack(spacing:7) {
            Button { inbox.sheet = .init(.reports) } label: {
                HStack(spacing:5) {
                    if inbox.running { ProgressView().controlSize(.mini) }
                    Text(status).lineLimit(1).truncationMode(.tail)
                    Image(systemName:"chevron.right").font(.system(size:9,weight:.medium))
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).help(status + "\n查看各期刊的检索进度")
            Spacer(minLength:0)
            if inbox.pending && !inbox.running {
                Button("补查缺口") { Task { await inbox.refresh(retry:true) } }
                    .buttonStyle(.link).fixedSize().help(inbox.report?.reason ?? "只补查上次未完成的来源")
            } else {
                Button("来源 \(inbox.sources.count)") { inbox.sheet = .init(.sources) }
                    .buttonStyle(.link).fixedSize().help("管理订阅来源")
            }
        }.font(.system(size:11.5))
    }

    private var tabs: some View {
        HStack(spacing:3) {
            ForEach(Inbox.states.prefix(3), id:\.key) { tab in
                let on = scope.state == tab.key
                Button { switchTo(tab.key) } label: {
                    HStack(spacing:4) {
                        Text(tab.name).fontWeight(on ? .semibold : .regular)
                        if tab.key != "all" {
                            Text("\(inbox.counts.of(tab.key))").monospacedDigit().font(.system(size:11))
                        }
                    }
                    .font(.system(size:12.5))
                    .frame(maxWidth:.infinity,minHeight:27)
                    .foregroundStyle(on ? LibraryStyle.accent : LibraryStyle.ink)
                    .background(on ? LibraryStyle.accent.opacity(0.13) : .clear,in:RoundedRectangle(cornerRadius:7))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
            Menu {
                ForEach(Inbox.states.dropFirst(3), id:\.key) { tab in
                    Button {
                        switchTo(tab.key)
                    } label: {
                        let text = "\(tab.name) · \(inbox.counts.of(tab.key))"
                        if scope.state == tab.key { Label(text,systemImage:"checkmark") } else { Text(text) }
                    }
                }
            } label: { Image(systemName:"chevron.down.circle") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().padding(.horizontal,4)
            .accessibilityLabel("稍后、等摘要及其他状态").help("稍后、等摘要、已略过、已取回、书库已有和存档")
        }
        .padding(3)
        .background(LibraryStyle.sidebar,in:RoundedRectangle(cornerRadius:9))
    }

    private var filters: some View {
        HStack(spacing:6) {
            Menu {
                Picker("来源",selection:Binding(get:{ scope.source },set:{ value in filter { $0.source = value } })) {
                    Text("全部来源").tag("")
                    ForEach(inbox.sources) { item in Text(item.label).tag(item.id) }
                }
                Divider()
                Button("管理来源…") { inbox.sheet = .init(.sources) }
            } label: {
                Text(activeSource?.label ?? "全部来源").lineLimit(1)
            }
            .frame(maxWidth:.infinity,alignment:.leading).help(activeSource?.label ?? "按订阅来源筛选")
            Menu {
                Picker("资料",selection:Binding(get:{ scope.quality },set:{ value in filter { $0.quality = value } })) {
                    ForEach(Inbox.qualities,id:\.0) { pair in Text(pair.1).tag(pair.0) }
                }
            } label: {
                Text(Inbox.qualities.first { $0.0 == scope.quality }?.1 ?? "全部资料")
            }.fixedSize()
            Button(inbox.multiple ? "完成" : "多选") {
                if inbox.multiple { inbox.clearSelection() } else { inbox.multiple = true }
            }
            .buttonStyle(.link).fixedSize().disabled(!inbox.multiple && inbox.items.isEmpty)
        }
        .controlSize(.small)
    }

    private var listHeading: some View {
        HStack(spacing:5) {
            let label = scope.project.isEmpty ? Inbox.name(scope.state) : (store.collection(scope.project)?.name ?? "项目") + " · 收件箱"
            Text(label).fontWeight(.medium).foregroundStyle(LibraryStyle.ink).lineLimit(1)
            Text("\(inbox.total) 篇").monospacedDigit().foregroundStyle(.secondary).fixedSize()
            Spacer(minLength:0)
            if inbox.busy { ProgressView().controlSize(.mini) }
            if scope.filtered {
                Button("清除条件") { inbox.changeScope(InboxScope(state:scope.state)) }.buttonStyle(.link).fixedSize()
            }
        }
        .font(.system(size:12))
    }

    private var selector: Binding<Set<String>> {
        Binding {
            if inbox.multiple { return Set(inbox.picked.map(\.id)).intersection(inbox.items.map(\.id)) }
            return Set(inbox.current.map { [$0] } ?? [])
        } set: { ids in
            guard !inbox.busy else { return }
            if inbox.multiple || ids.count > 1 {
                let visible = Set(inbox.items.map(\.id))
                inbox.multiple = true
                inbox.picked = inbox.picked.filter { !visible.contains($0.id) } + inbox.items.filter { ids.contains($0.id) }
            } else if let id = ids.first {
                inbox.select(id)
            }
        }
    }

    private func articleRows(_ items: [FeedItem]) -> some View {
        ForEach(items) { row in
            Group {
                if inbox.multiple {
                    Button { inbox.toggle(row) } label: {
                        HStack(spacing:7) {
                            Image(systemName:inbox.picked.contains(where: { $0.id == row.id }) ? "checkmark.circle.fill" : "circle")
                                .font(.system(size:16)).foregroundStyle(LibraryStyle.accent)
                            InboxRow(item:row,history:scope.state == "all",fetching:inbox.fetching.contains(row.id),grouped:inbox.presentation == .journals)
                        }.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("勾选 \(row.primaryTitle)")
                    .accessibilityAddTraits(inbox.picked.contains(where: { $0.id == row.id }) ? .isSelected : [])
                } else {
                    InboxRow(item:row,history:scope.state == "all",fetching:inbox.fetching.contains(row.id),grouped:inbox.presentation == .journals)
                }
            }
            .tag(row.id).id(row.id)
            .contextMenu {
                let usePicked = inbox.multiple && inbox.picked.contains(where:{ $0.id == row.id })
                InboxActions(rows:usePicked ? inbox.picked : [row])
            }
        }
    }

    private var rows: some View {
        ScrollViewReader { proxy in
            List(selection:inbox.multiple ? nil : selector) {
                if inbox.presentation == .journals {
                    ForEach(InboxJournalSection.groups(inbox.items)) { group in
                        // Keep the heading in the list, not in AppKit's floating section header.
                        HStack(spacing:6) {
                            Text(group.label).lineLimit(2).help(group.label)
                            Spacer(minLength:0)
                            if let count = inbox.journalCounts[group.journal] {
                                Text("\(count) 篇").monospacedDigit().fixedSize()
                                    .help("当前筛选范围内的跨页总数")
                            }
                        }
                        .foregroundStyle(LibraryStyle.accent)
                        .font(.system(size:12,weight:.semibold))
                        .padding(.top,8).padding(.bottom,3)
                        .accessibilityAddTraits(.isHeader)
                        .selectionDisabled()
                        articleRows(group.rows)
                    }
                } else {
                    articleRows(inbox.items)
                }
            }
            .listStyle(.inset).scrollContentBackground(.hidden)
            // Wait for the section rows to mount before asking AppKit to scroll.
            // A new ID or layout cancels a pending jump to an obsolete selection.
            .task(id:[inbox.presentation.rawValue, inbox.current ?? ""]) {
                guard inbox.presentation != .focus, let id = inbox.current else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                proxy.scrollTo(id)
            }
            .onKeyPress(characters: CharacterSet(charactersIn:"slx"),phases:.down) { key in
                guard key.modifiers.isEmpty, !inbox.multiple, !inbox.busy,
                      let row = inbox.item, let state = ["s":"wanted","l":"later","x":"ignored"][key.characters.lowercased()] else { return .ignored }
                Task { await inbox.mark([row],state) }
                return .handled
            }
            .overlay { listPlaceholder }
        }
    }

    @ViewBuilder private var listPlaceholder: some View {
        if inbox.items.isEmpty {
            if inbox.loading { ProgressView() }
            else if let problem = inbox.loadFailure { Hint(title:"暂时无法读取",text:problem) }
            else if inbox.loaded {
                if !scope.day.isEmpty, inbox.calendar.days[scope.day] == 0 {
                    Hint(title:"当天清单为空",text:"仅凭空清单无法确认检索覆盖。")
                } else if scope.filtered { Hint(title:"没有符合条件的文章") }
                else if scope.isQueue && !inbox.sources.isEmpty { Hint(title:"待筛已清空") }
                else { Hint(title:"暂无记录") }
            }
        }
    }

    @ViewBuilder private var footer: some View {
        if inbox.multiple || inbox.total > Inbox.pageSize {
            VStack(spacing:7) {
                Divider()
                if inbox.multiple {
                    HStack(spacing:8) {
                        let ids = Set(inbox.picked.map(\.id))
                        Button(inbox.items.allSatisfy { ids.contains($0.id) } ? "取消本页" : "本页全选") { inbox.togglePage() }
                        Text("已选 \(ids.count)").font(.callout).monospacedDigit()
                        Spacer(minLength:0)
                        Menu("操作") { InboxActions(rows:inbox.picked) }.fixedSize().disabled(inbox.picked.isEmpty || inbox.busy)
                    }
                    .controlSize(.small).padding(.horizontal,12)
                }
                if inbox.total > Inbox.pageSize {
                    HStack {
                        Button { Task { await inbox.turnPage(-1) } } label: { Image(systemName:"chevron.left") }
                            .disabled(inbox.offset == 0 || inbox.busy).accessibilityLabel("上一页")
                        Spacer()
                        Text("\(inbox.offset+1)–\(inbox.offset+inbox.items.count) / \(inbox.total)")
                            .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        Spacer()
                        Button { Task { await inbox.turnPage(1) } } label: { Image(systemName:"chevron.right") }
                            .disabled(!inbox.hasNext || inbox.busy).accessibilityLabel("下一页")
                    }
                    .controlSize(.small).padding(.horizontal,12)
                }
            }
            .padding(.bottom,9)
        }
    }

    var body: some View {
        VStack(spacing:0) {
            VStack(alignment:.leading,spacing:10) {
                titleBar
                statusLine
                tabs
                filters
                if scope.state == "all" { InboxCalendarPicker() }
                listHeading
            }
            .padding(.horizontal,13).padding(.vertical,12)
            Divider()
            rows
            footer
        }
        .task {
            await Engine.shared.waitReady()
            guard !Task.isCancelled, store.source == .inbox else { return }
            await inbox.loadAll(resume:true)
            if store.source == .inbox { store.query = inbox.scope.query }
        }
        .onChange(of:scope.query) { _,query in if store.query != query { store.query = query } }
        .onChange(of:store.query) { _,text in
            searchTask?.cancel()
            guard text != scope.query else { return }
            searchTask = Task {
                try? await Task.sleep(for:.milliseconds(260))
                guard !Task.isCancelled, store.source == .inbox, store.query == text else { return }
                filter { $0.query = text }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for:SyncCenter.landed)) { _ in
            reloadTask?.cancel()
            reloadTask = Task {
                try? await Task.sleep(for:.milliseconds(250))
                guard !Task.isCancelled, store.source == .inbox else { return }
                await inbox.loadAll()
            }
        }
        .onDisappear { searchTask?.cancel(); reloadTask?.cancel() }
    }
}

struct InboxRow: View {
    let item: FeedItem
    let history: Bool
    let fetching: Bool
    var grouped = false
    private var status: String? {
        if item.conflict == true { return "待确认" }
        if item.extra == "check" { return "待核对" }
        if item.extra == "filled" { return "已补摘要" }
        if item.extra == "unavailable" { return "无摘要" }
        if item.state == "waiting" && !item.noAbstract { return "已补摘要" }
        if history && item.state != "archived" { return Inbox.name(item.state) }
        if item.noAbstract { return "缺摘要" }
        return nil
    }

    var body: some View {
        VStack(alignment:.leading,spacing:5) {
            if !grouped {
                HStack(spacing:5) {
                    Text(item.journal.isEmpty ? "期刊待补" : item.journal)
                        .font(.system(size:11.5,weight:.medium)).lineLimit(1)
                    Spacer(minLength:0)
                    if let status { Text(status).font(.caption).fixedSize() }
                }
                .foregroundStyle(.secondary)
            }
            Text(item.primaryTitle).font(.system(size:14,weight:.medium)).lineSpacing(2)
                .lineLimit(3).fixedSize(horizontal:false,vertical:true)
            HStack(spacing:5) {
                let date = item.discovery
                if !date.isEmpty { Text(date).monospacedDigit().fixedSize() }
                if !item.authors.isEmpty { Text(item.authors).lineLimit(1) }
                Spacer(minLength:0)
                if grouped, let status { Text(status).font(.caption).fixedSize() }
                if !(item.note ?? "").isEmpty { Image(systemName:"note.text").accessibilityLabel("有笔记") }
                if fetching { ProgressView().controlSize(.mini).accessibilityLabel("正在取回") }
                else if item.canFetch { Image(systemName:"lock.open").accessibilityLabel("可开放获取") }
            }
            .font(.system(size:11.5)).foregroundStyle(.secondary)
        }
        .padding(.vertical,8)
        .help([item.primaryTitle,item.journal,item.authors,"收录 " + item.discovery].filter { !$0.isEmpty }.joined(separator:"\n"))
    }
}

struct InboxCalendarPicker: View {
    @ObservedObject var inbox = Inbox.shared
    private var month: String { inbox.scope.month }
    private var day: String { inbox.scope.day }
    private var keys: [String] {
        month.isEmpty ? inbox.calendar.months.keys.sorted() : inbox.calendar.days.keys.filter { $0.hasPrefix(month) }.sorted()
    }
    private var counts: [String:Int] { month.isEmpty ? inbox.calendar.months : inbox.calendar.days }
    private func apply(_ m: String = "", _ d: String = "") {
        var next = inbox.scope; next.month = m; next.day = d
        inbox.changeScope(next)
    }
    var body: some View {
        if !inbox.calendar.months.isEmpty {
            VStack(alignment:.leading,spacing:5) {
                HStack {
                    Menu {
                        Button("全部月份") { apply() }
                        ForEach(inbox.calendar.months.keys.sorted(by:>),id:\.self) { m in Button(m) { apply(m) } }
                    } label: {
                        Label(month.isEmpty ? "全部月份" : month,systemImage:"calendar")
                    }.fixedSize()
                    if !month.isEmpty {
                        Menu {
                            Button("整月") { apply(month) }
                            ForEach(keys,id:\.self) { d in Button("\(d) · \(counts[d] ?? 0) 篇") { apply(month,d) } }
                        } label: { Text(day.isEmpty ? "整月" : String(day.suffix(2)) + " 日") }.fixedSize()
                    }
                    Spacer(minLength:0)
                    if !month.isEmpty { Button("全部") { apply() }.buttonStyle(.link) }
                }
                .controlSize(.small)
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        let maximum = Double(max(1, keys.compactMap { counts[$0] }.max() ?? 0))
                        HStack(alignment:.bottom,spacing:3) {
                            ForEach(keys,id:\.self) { key in
                                let n = counts[key] ?? 0
                                Button {
                                    if month.isEmpty { apply(key) } else { apply(month,day == key ? "" : key) }
                                } label: {
                                    VStack(spacing:3) {
                                        RoundedRectangle(cornerRadius:2)
                                            .fill(LibraryStyle.accent.opacity(day == key ? 1 : 0.5))
                                            .frame(width:month.isEmpty ? 23 : 14,height:max(2,Double(n)/maximum*29))
                                        Text(month.isEmpty ? String(key.suffix(5)) : String(key.suffix(2))).font(.caption2).monospacedDigit()
                                    }.frame(width:month.isEmpty ? 35 : 23,height:48,alignment:.bottom).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain).id(key)
                                .accessibilityLabel("\(key) · \(n) 篇").help("\(key) 收录 \(n) 篇")
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                    .onChange(of:keys,initial:true) { _,dates in
                        if let key = dates.last { proxy.scrollTo(day.isEmpty ? key : day,anchor:.trailing) }
                    }
                }
            }
            .help("按清单日期统计。未留存清单的日期不显示。")
        }
    }
}

struct InboxActions: View {
    @EnvironmentObject var store: Store
    @ObservedObject var inbox = Inbox.shared
    let rows: [FeedItem]
    var body: some View {
        if (2...3).contains(rows.count) { Button("并排对照") { inbox.sheet = .init(.compare,rows) } }
        Button("加入项目…") { inbox.sheet = .init(.project,rows) }.disabled(rows.isEmpty)
        if rows.contains(where: { $0.canFetch }) { Button("获取开放全文…") { inbox.sheet = .init(.fetch,rows) } }
        if rows.count == 1, let row = rows.first {
            Button("初筛笔记…") { inbox.sheet = .init(.note,[row]) }
            Button("收录历史…") { inbox.sheet = .init(.trace,[row]) }
            if let u = row.landing { Button("在浏览器打开") { NSWorkspace.shared.open(u) } }
            if let u = row.openAccess { Button("打开全文链接") { NSWorkspace.shared.open(u) } }
            if let id = row.library_id {
                Button("在书库中打开") { store.openPaper(id,title:row.title); store.source = .library }
            }
        }
        Divider()
        ForEach(["wanted","later","waiting","ignored","new"],id:\.self) { state in
            if (state != "waiting" || rows.allSatisfy(\.canWait)), rows.contains(where: { $0.state != state || $0.conflict == true }) {
                Button(state == "new" ? "放回待筛" : state == "ignored" ? "略过" : Inbox.name(state)) {
                    Task { await inbox.mark(rows,state) }
                }.disabled(inbox.busy || rows.contains(where: { inbox.fetching.contains($0.id) }))
            }
        }
        Divider()
        Button("复制 DOI 或题名") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(Self.bibliography(rows), forType:.string)
            Toast.show("已复制 \(rows.count) 篇")
        }
        Button("导出题录…") { export() }
    }

    static func bibliography(_ rows: [FeedItem]) -> String {
        rows.map { ($0.doi ?? "").isEmpty ? $0.primaryTitle : ($0.doi ?? "") }.joined(separator:"\n")
    }
    private func export() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "收件箱题录-\(rows.count).json"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                let data = try JSONSerialization.data(withJSONObject:rows.map { row in
                    ["title":row.title, "title_zh":row.title_zh ?? "", "authors":row.authors, "journal":row.journal, "published":row.publication, "doi":row.doi ?? "", "abstract":row.abstract, "abstract_zh":row.abstract_zh ?? "", "note":row.note ?? ""]
                },options:[.prettyPrinted,.sortedKeys])
                try data.write(to:url,options:.atomic)
            } catch { Toast.show(error.localizedDescription,error:true) }
        }
    }
}
