import SwiftUI
import AppKit

struct InboxDetailView: View {
    @EnvironmentObject var store: Store
    @ObservedObject var inbox = Inbox.shared

    var body: some View {
        VStack(spacing:0) {
            if inbox.presentation == .focus {
                HStack(spacing:12) {
                    Button { Task { await inbox.changePresentation(.split) } } label: {
                        Label("返回并排",systemImage:"rectangle.split.2x1")
                    }.buttonStyle(.link).disabled(inbox.busy)
                    Spacer()
                    Text(Inbox.name(inbox.scope.state)).fontWeight(.medium)
                    if inbox.scope.filtered { Text("已筛选").foregroundStyle(.secondary) }
                    Text("\(inbox.total) 篇").monospacedDigit().foregroundStyle(.secondary)
                }
                .font(.callout).padding(.horizontal,22).padding(.vertical,10)
                Divider()
            }
            if inbox.multiple {
                if inbox.picked.isEmpty { Hint(title:"勾选要处理的文章",text:"可跨页选择，选两三篇时可以并排对照。") }
                else { InboxSelectionSummary(rows:inbox.picked) }
            } else if let item = inbox.item {
                ScrollView {
                    VStack(alignment:.leading,spacing:18) {
                        InboxHeading(item:item)
                        utilities(item)
                        if item.conflict == true {
                            Label("两端的选择或笔记有分歧。查看收录历史，重新选择或保存笔记确认。",systemImage:"arrow.triangle.branch")
                                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                        }
                        if let projects = item.projects, !projects.isEmpty {
                            FlowRow(spacing:8) {
                                ForEach(projects,id:\.self) { id in
                                    if let project = store.collection(id) {
                                        Button { store.browse(collection:project) } label: {
                                            Label(project.name,systemImage:"folder")
                                        }.buttonStyle(.link)
                                    }
                                }
                            }
                        }
                        if let note = item.note, !note.isEmpty {
                            Text(note).font(.reading(14)).lineSpacing(4)
                                .textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                                .frame(maxWidth:.infinity,alignment:.leading).padding(14)
                                .background(LibraryStyle.accent.opacity(0.07),in:RoundedRectangle(cornerRadius:9))
                        }
                        LibraryStyle.rule.frame(height:1)
                        InboxAbstract(item:item)
                    }
                    .frame(maxWidth:680,alignment:.leading)
                    .padding(.horizontal,36).padding(.top,34).padding(.bottom,52)
                    .frame(maxWidth:.infinity)
                }
                .id(item.id)
                decisions(item)
            } else if inbox.loading {
                ProgressView()
            } else if inbox.loaded && inbox.sources.isEmpty && !inbox.scope.filtered && inbox.calendar.days.isEmpty {
                ContentUnavailableView {
                    Label("订阅文献",systemImage:"newspaper")
                } description: {
                    Text("关注期刊、作者、关键词或引用，手动更新时查看新文章。")
                } actions: {
                    Button("添加来源…") { inbox.sheet = .init(.sources) }.buttonStyle(.borderedProminent)
                }
            } else if inbox.loaded && inbox.scope.isQueue {
                ContentUnavailableView {
                    Label("这轮筛完了",systemImage:"checkmark.circle")
                } description: {
                    Text("想读 \(inbox.counts.of("wanted")) 篇 · 稍后 \(inbox.counts.of("later")) 篇 · 等摘要 \(inbox.counts.of("waiting")) 篇")
                } actions: {
                    Button("查看想读") { inbox.changeScope(InboxScope(state:"wanted")) }
                    if inbox.canUndo { Button("撤销上一步") { Task { await inbox.undo() } } }
                }
            } else if inbox.loaded {
                VStack(spacing:10) {
                    Hint(title:"这里还没有文章")
                    if inbox.canUndo { Button("撤销上一步") { Task { await inbox.undo() } } }
                }
            }
        }
        .frame(maxWidth:.infinity,maxHeight:.infinity)
        .background(LibraryStyle.paper)
        .tint(LibraryStyle.accent)
        .sheet(item:$inbox.sheet) { panel in InboxPanel(panel:panel).environmentObject(store) }
    }

    private func utilities(_ item: FeedItem) -> some View {
        FlowRow(spacing:12) {
            Button { inbox.sheet = .init(.trace,[item]) } label: {
                Label("收录历史",systemImage:"clock.arrow.circlepath")
            }
            Button { inbox.sheet = .init(.note,[item]) } label: {
                Label((item.note ?? "").isEmpty ? "记一笔" : "编辑笔记",systemImage:"square.and.pencil")
            }
            Button { inbox.sheet = .init(.project,[item]) } label: {
                Label("加入项目",systemImage:"folder.badge.plus")
            }
            if let id = item.library_id {
                Button("在书库打开") { store.openPaper(id,title:item.title); store.source = .library }
            } else if item.canFetch {
                if inbox.fetching.contains(item.id) { ProgressView().controlSize(.small) }
                else { Button("获取全文…") { inbox.sheet = .init(.fetch,[item]) } }
            }
            if item.state != "new", item.library_id == nil {
                Button(item.state == "archived" ? "加入待筛" : "放回待筛") { Task { await inbox.mark([item],"new") } }
            }
            Menu {
                InboxActions(rows:[item])
            } label: { Image(systemName:"ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("单篇操作")
        }
        .buttonStyle(.link)
        .controlSize(.small)
        .disabled(inbox.updating)
    }

    private func decisions(_ item: FeedItem) -> some View {
        let busy = inbox.busy || inbox.fetching.contains(item.id)
        let position = inbox.items.firstIndex(where: { $0.id == item.id }) ?? 0
        let ordinal = inbox.offset + position + 1
        return VStack(spacing:0) {
            Divider()
            HStack(spacing:9) {
                Button { Task { await inbox.undo() } } label: { Image(systemName:"arrow.uturn.backward") }
                    .disabled(!inbox.canUndo).help("撤销上一步").accessibilityLabel("撤销上一步")
                Button { Task { await inbox.move(-1) } } label: { Image(systemName:"chevron.up") }
                    .disabled(busy || ordinal <= 1).accessibilityLabel("上一篇")
                Text("\(ordinal) / \(inbox.total)").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    .lineLimit(1).layoutPriority(-1)
                Button { Task { await inbox.move(1) } } label: { Image(systemName:"chevron.down") }
                    .disabled(busy || ordinal >= inbox.total).accessibilityLabel("下一篇")
                Spacer(minLength:0)
                if item.canWait { choice(item,"waiting","等摘要") }
                choice(item,"ignored","略过").help("略过 · X")
                choice(item,"later","稍后").help("稍后 · L")
                choice(item,"wanted","想读").buttonStyle(.borderedProminent).help("想读 · S")
            }
            .padding(.vertical,15).padding(.horizontal,18)
        }
    }

    private func choice(_ item: FeedItem, _ state: String, _ text: String) -> some View {
        Button(text) { Task { await inbox.mark([item],state) } }
            .disabled(inbox.busy || inbox.fetching.contains(item.id) || (item.state == state && item.conflict != true))
    }
}

struct InboxHeading: View {
    let item: FeedItem
    var compact = false
    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            HStack(alignment:.firstTextBaseline) {
                Text(item.journal.isEmpty ? "期刊待补" : item.journal)
                    .foregroundStyle(LibraryStyle.accent).font(.system(size:12,weight:.semibold))
                Spacer(minLength:4)
                if item.state != "new" {
                    Text(Inbox.name(item.state)).font(.caption).foregroundStyle(.secondary).fixedSize()
                }
            }
            let size: Double = compact ? 19 : 26
            Text(Typo.mix(item.primaryTitle,size:size,weight:.bold)).font(.reading(size))
                .lineSpacing(3).foregroundStyle(LibraryStyle.ink).fixedSize(horizontal:false,vertical:true)
            if let zh = item.translation {
                Text(zh).font(.reading(compact ? 14 : 16)).foregroundStyle(.secondary)
                    .lineSpacing(3).fixedSize(horizontal:false,vertical:true)
            }
            if !item.authors.isEmpty { Text(item.authors).font(.system(size:13)).fixedSize(horizontal:false,vertical:true) }
            VStack(alignment:.leading,spacing:4) {
                let details = [item.publication.isEmpty ? "" : "发表 " + item.publication,
                               item.discovery.isEmpty ? "" : "收录 " + item.discovery].filter { !$0.isEmpty }.joined(separator:" · ")
                if !details.isEmpty { Text(details) }
                if let u = item.landing {
                    Link((item.doi ?? "").isEmpty ? "原文链接 ↗" : "\(item.doi ?? "") ↗",destination:u)
                        .foregroundStyle(LibraryStyle.accent).help(u.absoluteString)
                }
            }
            .font(.system(size:12)).foregroundStyle(.secondary)
        }
        .textSelection(.enabled)
    }
}

struct InboxAbstract: View {
    let item: FeedItem
    @State private var expanded = true
    var body: some View {
        let translated = item.abstract_zh?.trimmingCharacters(in:.whitespacesAndNewlines) ?? ""
        VStack(alignment:.leading,spacing:13) {
            if item.extra == "check" && !item.noAbstract {
                Label("题录待核对，请以原文为准。",systemImage:"exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if !item.noAbstract {
                HStack {
                    Text("Abstract").font(.system(size:17,weight:.semibold)).accessibilityAddTraits(.isHeader)
                    if item.extra == "filled" { Text("后补摘要").font(.caption).foregroundStyle(LibraryStyle.accent) }
                }
                Text(Typo.mix(item.abstract,size:16)).font(.reading(16)).lineSpacing(6)
                    .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
            } else {
                let reason = item.extra == "unavailable" ? "出版方未提供摘要"
                    : item.extra == "check" ? "题录待核对" : (item.doi ?? "").isEmpty ? "缺少 DOI，无法自动补查"
                    : item.checked == true ? "已补查，暂未取得完整原摘要"
                    : item.state == "waiting" ? "已列为优先补查" : "暂未取得原摘要"
                Label(reason,systemImage:"text.page").font(.callout).foregroundStyle(.secondary)
            }
            if !translated.isEmpty && translated != item.abstract {
                DisclosureGroup("中文摘要",isExpanded:$expanded) {
                    Text(translated).font(.reading(14)).lineSpacing(5).foregroundStyle(.secondary)
                        .frame(maxWidth:.infinity,alignment:.leading).fixedSize(horizontal:false,vertical:true)
                        .textSelection(.enabled).padding(.top,6)
                }
                .font(.system(size:13,weight:.medium)).padding(14)
                .background(LibraryStyle.accent.opacity(0.05),in:RoundedRectangle(cornerRadius:10))
            }
        }
    }
}

struct InboxSelectionSummary: View {
    @ObservedObject var inbox = Inbox.shared
    let rows: [FeedItem]
    var body: some View {
        VStack(alignment:.leading,spacing:18) {
            HStack {
                Text("已选 \(rows.count) 篇").font(.title2.weight(.semibold))
                Spacer()
                if (2...3).contains(rows.count) {
                    Button("并排对照") { inbox.sheet = .init(.compare,rows) }
                }
                Button("加入项目…") { inbox.sheet = .init(.project,rows) }.buttonStyle(.borderedProminent)
                Menu("更多") { InboxActions(rows:rows) }.fixedSize()
            }
            ScrollView {
                LazyVStack(alignment:.leading,spacing:12) {
                    ForEach(rows) { row in
                        HStack(alignment:.top,spacing:10) {
                            VStack(alignment:.leading,spacing:6) {
                                Text(row.primaryTitle).font(.reading(16)).fixedSize(horizontal:false,vertical:true)
                                Text(row.journal).foregroundStyle(.secondary).font(.callout)
                            }
                            Spacer()
                            Button { inbox.toggle(row) } label: { Image(systemName:"xmark.circle") }
                                .buttonStyle(.plain).accessibilityLabel("取消勾选 \(row.primaryTitle)")
                        }
                        Divider()
                    }
                }
            }
        }
        .padding(24)
    }
}
