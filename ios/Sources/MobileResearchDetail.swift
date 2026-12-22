import SwiftUI
import ReaderCore
import ReaderSync

struct MobileResearchDetail: View {
    let id: String, library: [LibraryPaper], open: (LibraryPaper) -> Void
    @EnvironmentObject private var experience: LibraryExperienceStore
    @EnvironmentObject private var model: MobileResearchStore
    @Environment(\.dismiss) private var dismiss
    @State private var editor: ResearchEdit?
    @State private var deleting = false
    @State private var assigning = false
    @State private var note = false
    @State private var entry = false
    @State private var remove: ResearchCatalog.Entry?
    private var info: ResearchItem { model.item(id) }

    var body: some View {
        Group {
            if let list = experience.collection(id) {
                let members = info.papers(in:list, library:library)
                List {
                    Section {
                        ResearchCollectionHeading(list:list,info:info,detail:true)
                        if let summary = info.ruleSummary, !summary.lines.isEmpty {
                            DisclosureGroup("自动纳入条件") {
                                ForEach(summary.lines, id:\.self) { line in
                                    Text(line).font(.subheadline).fixedSize(horizontal:false,vertical:true)
                                }
                            }
                        }
                        if let limitation = info.selectionRule.scopeNotice(in: library) {
                            Label(limitation, systemImage: "desktopcomputer")
                                .font(.subheadline).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Button { note = true } label: {
                            if info.own.isEmpty { Label("写笔记",systemImage:"square.and.pencil") }
                            else {
                                Label {
                                    Text(info.own).lineLimit(4).lineSpacing(3)
                                        .foregroundStyle(.primary).multilineTextAlignment(.leading)
                                } icon: { Image(systemName:"square.and.pencil") }
                                .accessibilityHint("编辑研究笔记")
                            }
                        }
                        NavigationLink {
                            ResearchReviewPage(list:list,papers:members,library:library,open:open).environmentObject(model)
                        } label: {
                            Label("文献综述",systemImage:"doc.text")
                            let count = info.reviewed.count
                            if count > 0 {
                                Spacer()
                                Text("\(count) 篇").font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                        NavigationLink {
                            ResearchComparison(list:list,papers:members,open:open).environmentObject(model)
                        } label: {
                            Label("对照表",systemImage:"tablecells")
                            if !info.columns.isEmpty {
                                Spacer()
                                Text("\(info.columns.count) 列").font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                    }
                    related(list)
                    if info.kind == .project {
                        progress(list)
                        InboxProjectSection(project:list,papers:library,open:open).environmentObject(model)
                    }
                    Section {
                        ForEach(members) { paper in
                            ResearchPaperLink(paper:paper,open:open)
                                .swipeActions {
                                    if list.items.contains(paper.id) {
                                        Button("移出",role:.destructive) { experience.toggle(paper.id,in:id) }
                                    }
                                }
                        }
                        if members.isEmpty { Button("添加文献") { assigning = true } }
                    } header: {
                        HStack {
                            Text("文献 · \(members.count)")
                            Spacer()
                            Button { assigning = true } label: { Label("添加",systemImage:"plus").labelStyle(.iconOnly) }
                        }
                    }
                }
                .researchListStyle()
                .navigationTitle(list.group.isEmpty ? info.kind.title : list.group).navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement:.topBarTrailing) {
                        Menu {
                            Button("添加文献",systemImage:"plus") { assigning = true }
                            Button("编辑" + info.kind.title,systemImage:"pencil") { editor = ResearchEdit(list:list,item:info,kind:info.kind) }
                            if !info.note.isEmpty { ShareLink(item:info.note) { Label("分享说明与综述",systemImage:"square.and.arrow.up") } }
                            Button("删除" + info.kind.title,systemImage:"trash",role:.destructive) { deleting = true }
                        } label: { Label("更多",systemImage:"ellipsis") }
                    }
                }
                .sheet(item:$editor) { edit in
                    MobileResearchEditor(edit:edit) { value in if value == .list { dismiss() } }.environmentObject(model)
                }
                .sheet(isPresented:$assigning) { ResearchMembership(id:id,papers:library) }
                .sheet(isPresented:$note) { ResearchNoteEditor(list:list,item:info).environmentObject(model) }
                .sheet(isPresented:$entry) { ResearchNoteEditor(list:list,item:info,progress:true).environmentObject(model) }
                .confirmationDialog("删除「\(list.name)」和其中的研究记录？文献仍保留在书库。",isPresented:$deleting,titleVisibility:.visible) {
                    Button("删除",role:.destructive) { experience.delete(id); if experience.collection(id) == nil { model.refresh(); dismiss() } }
                }
            } else {
                ContentUnavailableView("此项已移除",systemImage:"folder")
            }
        }
    }
    @ViewBuilder private func related(_ list: ReaderCollection) -> some View {
        let entries = experience.collections.filter { other in
            let linked = model.item(other.id)
            return (linked.kind == .project && linked.topics.contains(list.id)) ||
                (linked.kind == .topic && info.topics.contains(other.id))
        }
        if !entries.isEmpty {
            Section(info.kind == .topic ? "所属项目" : "关联主题") {
                ForEach(entries) { other in
                    NavigationLink(other.name) {
                        MobileResearchDetail(id:other.id,library:library,open:open).environmentObject(model)
                    }
                }
            }
        }
    }
    private func progress(_ list: ReaderCollection) -> some View {
        Section {
            Button("记录进展",systemImage:"calendar.badge.plus") { entry = true }
            ForEach(info.entries.reversed()) { log in
                VStack(alignment:.leading,spacing:6) {
                    Text(log.date).font(.footnote.weight(.medium)).monospacedDigit().foregroundStyle(ReaderPalette.ink)
                    Text(log.text).lineSpacing(3).textSelection(.enabled)
                }.swipeActions {
                    Button("删除",role:.destructive) { remove = log }
                }
            }
        }
        .confirmationDialog("删除这条进展？",isPresented:Binding(get:{remove != nil},set:{if !$0 { remove=nil }}),titleVisibility:.visible,presenting:remove) { row in
            Button("删除",role:.destructive) {
                model.act {
                    try model.edit(list) { try $0.write(SyncKey("log",list.id+"/"+row.id,"is"),["on":0]) }
                }
            }
        }
    }
}

struct ResearchPaperHeading: View {
    let title: String
    let byline: String
    @Environment(\.dynamicTypeSize) private var textSize
    var body: some View {
        VStack(alignment:.leading,spacing:5) {
            Text(title.paperDisplayTitle).font(.body.weight(.medium)).lineSpacing(2)
                .lineLimit(textSize.isAccessibilitySize ? nil : 4).foregroundStyle(.primary)
            if !byline.isEmpty {
                Text(byline).font(.footnote).foregroundStyle(.secondary)
                    .lineLimit(textSize.isAccessibilitySize ? nil : 2)
            }
        }
        .multilineTextAlignment(.leading)
        .padding(.vertical,4)
        .frame(maxWidth:.infinity,alignment:.leading)
        .contentShape(Rectangle())
    }
}

struct ResearchPaperLink: View {
    let paper: LibraryPaper, open: (LibraryPaper) -> Void
    var body: some View {
        Button { open(paper) } label: {
            ResearchPaperHeading(title:paper.researchTitle,byline:paper.byline)
        }.buttonStyle(.plain)
    }
}

private struct ResearchMembership: View {
    let id: String, papers: [LibraryPaper]
    @EnvironmentObject private var experience: LibraryExperienceStore
    @Environment(\.dismiss) private var dismiss
    @State private var term = ""
    var body: some View {
        NavigationStack {
            List(papers.filter { $0.matchesResearch(term) }) { p in
                let selected = experience.contains(p.id,in:id)
                Button { experience.toggle(p.id,in:id) } label: {
                    HStack {
                        ResearchPaperHeading(title:p.researchTitle,byline:p.byline)
                        Image(systemName:selected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(selected ? ReaderPalette.ink : Color.secondary)
                            .accessibilityHidden(true)
                    }
                }
                .accessibilityValue(selected ? "已加入" : "未加入")
            }
            .researchListStyle()
            .searchable(text:$term,prompt:"题名、作者或标签")
            .navigationTitle("管理文献").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement:.confirmationAction) { Button("完成") { dismiss() } } }
        }
    }
}

private struct ResearchNoteEditor: View {
    let list: ReaderCollection, item: ResearchItem, progress: Bool
    @EnvironmentObject private var model: MobileResearchStore
    @Environment(\.dismiss) private var dismiss
    @State private var bodyText: String
    @State private var date = Date()
    @State private var error: String?
    init(list: ReaderCollection, item: ResearchItem, progress: Bool = false) {
        self.list = list; self.item = item; self.progress = progress
        _bodyText = State(initialValue:progress ? "" : item.own)
    }
    var body: some View {
        NavigationStack {
            VStack {
                if progress { DatePicker("日期",selection:$date,displayedComponents:.date) }
                TextEditor(text:$bodyText).lineSpacing(4)
                    .accessibilityLabel(progress ? "进展内容" : "笔记内容")
                if let error { Text(error).foregroundStyle(.red) }
            }.padding()
            .navigationTitle(progress ? "记录进展" : "研究笔记").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement:.confirmationAction) { Button("保存") { save() }.disabled(progress && bodyText.researchTrim.isEmpty) }
            }
        }
    }
    private func save() {
        do {
            if progress { try model.addEntry(list,text:bodyText.researchTrim,date:date) }
            else {
                let text = ResearchCatalog.note(item.note,personal:bodyText,reviewed:item.review != nil)
                guard text.utf8.count <= ResearchCatalog.noteMax else { throw ReaderError.message("说明过长。") }
                try model.update(list,base:item,changes:["note":["text":.str(text),"at":.int(MobileSyncReadingLog.time())]])
            }
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
