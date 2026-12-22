import SwiftUI
import AppKit
import struct ReaderCore.InboxRefreshReport
import struct ReaderCore.InboxRefreshSource

struct InboxPanel: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var store: Store
    @ObservedObject var inbox = Inbox.shared
    let panel: InboxSheet
    @State private var problem = ""
    @State private var saving = false
    @State private var note = ""
    @State private var projectID = ""
    @State private var result: ProjectResult?
    @State private var newProject = ""

    private struct ProjectResult: Decodable { let linked: Int, pending: Int, existing: Int }
    private var rows: [FeedItem] { panel.rows }
    private var canFetch: [FeedItem] { rows.filter { $0.canFetch && !inbox.fetching.contains($0.id) } }
    private var linked: Int { rows.filter { $0.library_id != nil }.count }
    private var heading: String {
        switch panel.kind {
        case .project: return "加入项目"
        case .note: return "初筛笔记"
        case .trace: return "收录历史"
        case .reports: return "更新记录"
        case .fetch: return "获取开放全文"
        case .compare: return "对照 \(rows.count) 篇"
        case .sources: return "来源"
        }
    }

    var body: some View {
        if panel.kind == .sources { InboxSourcesSheet() }
        else {
            VStack(alignment:.leading,spacing:15) {
                HStack {
                    Text(heading).font(.title2.weight(.semibold))
                    Spacer()
                    if saving { ProgressView().controlSize(.small) }
                    Button("关闭") { dismiss() }.disabled(saving).keyboardShortcut(.cancelAction)
                }
                if panel.kind != .compare && panel.kind != .reports {
                    Text(rows.count == 1 ? (rows.first?.primaryTitle ?? "") : "已选 \(rows.count) 篇")
                        .font(.system(size:14,weight:.medium)).lineLimit(4).fixedSize(horizontal:false,vertical:true)
                }
                if !problem.isEmpty {
                    Label(problem,systemImage:"exclamationmark.triangle").font(.callout)
                        .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
                }
                switch panel.kind {
                case .project: project
                case .compare: comparison
                case .trace: if let row = rows.first { InboxTrace(row:row) }
                case .note: if let row = rows.first { notes(row) }
                case .fetch: fetch
                case .reports: InboxReportList()
                case .sources: EmptyView()
                }
            }
            .padding(22)
            .frame(width:width)
            .interactiveDismissDisabled(saving)
            .tint(LibraryStyle.accent)
        }
    }

    private var width: CGFloat {
        if panel.kind == .compare { return min(rows.count == 3 ? 1120 : 870,(NSScreen.main?.visibleFrame.width ?? 1024)-60) }
        return panel.kind == .reports ? 670 : 506
    }
    private var sheetHeight: CGFloat { min(610,(NSScreen.main?.visibleFrame.height ?? 800)-150) }

    private func notes(_ row: FeedItem) -> some View {
        VStack(alignment:.leading,spacing:12) {
            TextEditor(text:$note).font(.reading(15)).padding(6)
                .frame(height:190).background(.background,in:RoundedRectangle(cornerRadius:8))
                .overlay(RoundedRectangle(cornerRadius:8).stroke(LibraryStyle.rule))
                .accessibilityLabel("初筛笔记")
            HStack {
                Text("\(note.count) / 3000").monospacedDigit().font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("保存") {
                    saving = true
                    Task {
                        defer { saving = false }
                        do { try await inbox.saveNote(row,text:note); dismiss() }
                        catch { problem = error.localizedDescription }
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(saving || note.count > 3000 || (note == (row.note ?? "") && row.conflict != true))
            }
        }
        .onAppear { note = row.note ?? "" }
    }

    private var project: some View {
        VStack(alignment:.leading,spacing:12) {
            if let result {
                Text(store.collection(projectID)?.name ?? "已存入项目").font(.headline)
                Text("已关联书库记录 \(result.linked) 篇 · 待取 \(result.pending) 篇")
                if result.existing > 0 { Text("其中 \(result.existing) 篇此前已加入此项目。").font(.callout).foregroundStyle(.secondary) }
                HStack {
                    Button("查看项目候选") {
                        dismiss()
                        inbox.changeScope(InboxScope(state:"all",project:projectID))
                    }
                    if let c = store.collection(projectID) {
                        Button("打开项目") { dismiss(); store.browse(collection:c) }.buttonStyle(.borderedProminent)
                    }
                }
            } else {
                Picker("目标项目",selection:$projectID) {
                    Text("选择项目").tag("")
                    ForEach(store.projects) { project in Text(project.name).tag(project.id) }
                    Divider()
                    Text("新建项目…").tag("__new__")
                }
                if projectID == "__new__" {
                    TextField("新项目名称",text:$newProject).textFieldStyle(.roundedBorder)
                }
                Text("书库匹配 \(linked) 篇。确认后关联 DOI 唯一的记录，其余保留为项目候选。不会自动获取全文或启动付费任务。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                HStack {
                    if rows.count > 500 { Text("单次最多加入 500 篇。").font(.caption) }
                    Spacer()
                    Button("确认加入") { addProject() }
                        .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                        .disabled(saving || rows.isEmpty || rows.count > 500 || projectID.isEmpty ||
                                  (projectID == "__new__" && newProject.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty))
                }
            }
        }
        .task { await store.loadCollections() }
    }
    private func addProject() {
        guard !saving else { return }
        saving = true; problem = ""
        Task {
            defer { saving = false }
            do {
                if projectID == "__new__" {
                    struct Created: Decodable { let collection: CollectionInfo }
                    let r = try await API.post(Created.self,"collections",body:["kind":"project","name":newProject.trimmingCharacters(in:.whitespacesAndNewlines)])
                    projectID = r.collection.id
                    await store.loadCollections()
                }
                let r = try await API.post(ProjectResult.self,"feeds/project",body:["project":projectID,"ids":rows.map(\.id)])
                result = r
                SyncCenter.shared.flush()
                await store.loadCollections()
                await store.loadSidebar()
                await inbox.loadItems(anchor:inbox.current)
                if inbox.scope.filtered { await inbox.loadStatus() }
            } catch { problem = error.localizedDescription }
        }
    }

    private var fetch: some View {
        VStack(alignment:.leading,spacing:12) {
            Text("可获取 \(canFetch.count) 篇，跳过 \(rows.count-canFetch.count) 篇。")
            Text("下载开放获取的 PDF 到本机，并按当前设置生成阅读稿。使用在线服务可能产生费用。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            if canFetch.count > 1 {
                ScrollView {
                    LazyVStack(alignment:.leading,spacing:8) {
                        ForEach(canFetch) { row in Text(row.primaryTitle).fixedSize(horizontal:false,vertical:true) }
                    }
                }.frame(maxHeight:200)
            }
            HStack {
                Spacer()
                Button("获取 \(canFetch.count) 篇") {
                    let todo = canFetch
                    dismiss()
                    Task { await inbox.fetch(todo) }
                }
                .disabled(canFetch.isEmpty)
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private var comparison: some View {
        ScrollView {
            HStack(alignment:.top,spacing:22) {
                ForEach(rows) { row in
                    VStack(alignment:.leading,spacing:16) {
                        InboxHeading(item:row,compact:true)
                        if let text = row.note, !text.isEmpty {
                            Text(text).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        Divider()
                        InboxAbstract(item:row)
                    }
                    .frame(maxWidth:.infinity,alignment:.leading)
                }
            }
        }.frame(height:sheetHeight)
    }
}

private struct InboxTrace: View {
    struct Out: Decodable {
        struct Event: Decodable { let date:String; let text:String }
        let events:[Event]
    }
    let row: FeedItem
    @State private var events: [Out.Event]?
    @State private var problem = ""
    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:12) {
                if !row.sources.isEmpty {
                    Text(row.sources.map(\.label).filter { !$0.isEmpty }.joined(separator:"、"))
                        .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                }
                if let events {
                    if events.isEmpty { Text("目前仅有题录，暂无其他记录。").foregroundStyle(.secondary) }
                    ForEach(events.indices,id:\.self) { i in
                        let event = events[i]
                        let time = Inbox.when(event.date)
                        HStack(alignment:.top,spacing:14) {
                            Text(time.isEmpty ? event.date : time).font(.callout).monospacedDigit()
                                .foregroundStyle(.secondary).frame(width:122,alignment:.leading)
                            Text(event.text).fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
                            Spacer(minLength:0)
                        }
                        Divider()
                    }
                } else if !problem.isEmpty { Text(problem).foregroundStyle(.secondary) }
                else { ProgressView() }
            }.frame(maxWidth:.infinity,alignment:.leading)
        }
        .frame(height:300)
        .task {
            do { events = try await API.get(Out.self,"feeds/items/\(row.id)/history").events }
            catch { problem = error.localizedDescription }
        }
    }
}

private struct InboxReportList: View {
    struct Out: Decodable { let reports:[InboxRefreshReport] }
    @Environment(\.dismiss) var dismiss
    @ObservedObject var inbox = Inbox.shared
    @State private var reports: [InboxRefreshReport] = []
    @State private var errorMessage = ""
    @State private var loading = true
    @State private var hasMore = false
    @State private var page = 0
    private let pageSize = 25
    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            Text("本机检索记录按截止时间保存，收录日期可在「历史」中查看。")
                .font(.callout).foregroundStyle(.secondary)
            if let receipt = inbox.calendar.receipt, !receipt.isEmpty {
                Label(receipt,systemImage:"iphone").foregroundStyle(.secondary).font(.callout)
            }
            if !errorMessage.isEmpty { Text(errorMessage) }
            List {
                ForEach(reports) { report in
                    DisclosureGroup {
                        if let reason = report.reason, !reason.isEmpty { Text(reason).font(.callout).foregroundStyle(.secondary) }
                        if (report.waitingChecked ?? 0) > 0 && report.abstractOnly != true {
                            Text(report.abstractSummary).font(.callout)
                        }
                        if let sources = report.providerSummary { Text(sources).font(.caption).foregroundStyle(.secondary) }
                        if let issue = report.waitingIssue { Text(issue).font(.callout).foregroundStyle(.secondary) }
                        if !report.pending.isEmpty {
                            Button("补查这轮缺口") {
                                dismiss()
                                Task { await inbox.refresh(retry:true,run:report.id) }
                            }
                            .disabled(inbox.running)
                        }
                        ForEach(report.details) { detail in InboxReportDetail(detail:detail) }
                    } label: {
                        VStack(alignment:.leading,spacing:4) {
                            Text((report.abstractOnly == true ? "原摘要" : report.retryOf == nil ? "检索" : "补查") + " · " + Inbox.when(report.cutoff))
                                .font(.headline)
                            Text(report.abstractOnly == true ? report.abstractSummary : "完成 \(report.completed)/\(report.sources) · 新增 \(report.added) 篇 · 补齐 \(report.filled) 篇 · 未完成 \(report.pending.count) 项")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .overlay {
                if loading { ProgressView() }
                else if reports.isEmpty && errorMessage.isEmpty { Text("尚未保存更新记录").foregroundStyle(.secondary) }
            }
            .frame(height:min(450,(NSScreen.main?.visibleFrame.height ?? 800)-225))
            HStack {
                Button("上一页") { page -= 1 }.disabled(page == 0 || loading)
                Button("下一页") { page += 1 }.disabled(!hasMore || loading)
                Spacer()
                Button("刷新记录") { Task { await inbox.loadCalendar(); await load() } }.disabled(loading)
            }
        }
        .task(id:page) { await load() }
    }
    private func load() async {
        loading = true; errorMessage = ""
        defer { loading = false }
        do {
            let rows = try await API.get(Out.self,"feeds/reports",["limit":String(pageSize+1),"offset":String(page*pageSize)]).reports
            reports = Array(rows.prefix(pageSize)); hasMore = rows.count > pageSize
        } catch { errorMessage = error.localizedDescription }
    }
}

private struct InboxReportDetail: View {
    let detail: InboxRefreshSource
    private func label(_ status: String) -> String {
        ["pending":"未请求","failed":"未完成","complete":"完成"][status] ?? "待核验"
    }
    var body: some View {
        DisclosureGroup {
            if let reason = detail.reason { Text(reason).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true) }
            ForEach(detail.probes) { probe in
                let axis = ["pub":"出版","online-pub":"在线出版","created":"登记"][probe.axis] ?? probe.axis
                HStack {
                    Text(probe.issn + " " + axis)
                    Spacer()
                    if probe.reused { Text("沿用已核对结果") }
                    Text("\(probe.received)/\(probe.total.map(String.init) ?? "–") · \(probe.pages) 页")
                    Text(label(probe.status))
                }
                .font(.caption).monospacedDigit()
            }
        } label: {
            VStack(alignment:.leading,spacing:3) {
                Text(detail.label)
                Text("\(detail.from) 至 \(detail.through) · \(label(detail.status)) · 新增 \(detail.added) 篇 · 补齐 \(detail.filled) 篇")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
