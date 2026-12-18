import SwiftUI
import ReaderCore
import ReaderSync

struct MobileResearchView: View {
    let papers: [LibraryPaper]
    let open: (LibraryPaper) -> Void
    @EnvironmentObject private var experience: LibraryExperienceStore
    @EnvironmentObject private var library: LibraryStore
    @ObservedObject private var sync = MobileSyncController.shared
    @ObservedObject var model: MobileResearchStore
    @State private var kind = ResearchKind.project
    @State private var search = ""
    @State private var editor: ResearchEdit?

    private var unreadCount: Int { model.data.candidates.filter { $0.decision == "new" }.count }
    private var items: [ReaderCollection] {
        experience.collections.filter {
            !$0.isTemporary && model.item($0.id).kind == kind &&
            (search.isEmpty || [$0.name,$0.english,model.item($0.id).journal,model.item($0.id).own].contains(where:{ $0.localizedCaseInsensitiveContains(search) }))
        }
    }

    var body: some View {
        let results = items
        let unread = unreadCount
        List {
            Picker("研究",selection:$kind) {
                Text("项目").tag(ResearchKind.project)
                Text("主题").tag(ResearchKind.topic)
            }
            .pickerStyle(.segmented).listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
            if let operation = model.operation {
                HStack { ProgressView(); Text(operation).font(.subheadline); Spacer(); Button("停止") { model.task?.cancel() } }
            }
            if results.isEmpty {
                Group {
                    if !search.isEmpty { ContentUnavailableView.search(text:search) }
                    else if sync.working { ProgressView("正在同步").frame(maxWidth:.infinity) }
                    else {
                        ContentUnavailableView {
                            Label {
                                Text("还没有" + kind.title)
                            } icon: {
                                Image(systemName:kind.symbol).foregroundStyle(ReaderPalette.ink)
                            }
                        } actions: {
                            Button("新建" + kind.title) { editor = ResearchEdit(list:nil,item:ResearchItem(),kind:kind) }
                                .buttonStyle(.bordered).controlSize(.large)
                                .disabled(sync.merging || MobileIntelligence.researchEngine == nil)
                        }
                    }
                }
                .listRowBackground(Color.clear)
            } else {
                Section {
                    ForEach(results) { list in
                        let info = model.item(list.id)
                        NavigationLink {
                            MobileResearchDetail(id:list.id,library:papers,open:open).environmentObject(model)
                        } label: {
                            ResearchCollectionHeading(list:list,info:info,detail:false)
                        }
                        .contextMenu {
                            Button("编辑",systemImage:"pencil") { editor = ResearchEdit(list:list,item:info,kind:kind) }
                        }
                    }
                }
            }
        }
        .researchListStyle()
        .navigationTitle("研究")
        .searchable(text:$search,prompt:"名称、期刊或笔记")
        .toolbar {
            ToolbarItem(placement:.topBarTrailing) {
                NavigationLink {
                    MobileResearchInbox(papers:papers,open:open).environmentObject(model)
                } label: {
                    Label("文献收件箱", systemImage: unread > 0 ? "tray.full.fill" : "tray")
                }
                .badge(unread)
                .accessibilityValue(unread > 0 ? "\(unread) 篇新文献" : "")
            }
            ToolbarItem(placement:.topBarTrailing) {
                Menu {
                    ForEach([ResearchKind.project,.topic]) { k in
                        Button("新建" + k.title,systemImage:k.symbol) { editor = ResearchEdit(list:nil,item:ResearchItem(),kind:k) }
                    }
                    let plain = experience.collections.filter { $0.id != MobileIntelligence.deskPlanID && !$0.isTemporary && model.item($0.id).kind == .list }
                    if !plain.isEmpty {
                        Menu("从清单转换",systemImage:"list.bullet") {
                            ForEach(plain) { list in
                                Button(list.name) { editor = ResearchEdit(list:list,item:model.item(list.id),kind:kind) }
                            }
                        }
                    }
                } label: { Label("新建",systemImage:"plus") }
                .disabled(sync.merging || MobileIntelligence.researchEngine == nil)
            }
        }
        .sheet(item:$editor) { edit in
            MobileResearchEditor(edit:edit) { kind = $0 }.environmentObject(model)
        }
        .task { model.refresh(); await model.recent() }
        .onChange(of:sync.report?.lastExchange) { model.refresh() }
        .onChange(of:sync.connected) { model.refresh() }
        .refreshable {
            if sync.connected { sync.requestRefresh(manual:true); await sync.waitForProgress() }
            await model.recent()
        }
        .alert("研究",isPresented:Binding(get:{model.message != nil},set:{ if !$0 { model.message=nil } })) {
            Button("好",role:.cancel) {}
        } message: { Text(model.message ?? "") }
    }
}

extension View {
    func researchListStyle() -> some View {
        listSectionSpacing(14)
            .scrollContentBackground(.hidden)
            .background(ReaderPalette.paper)
    }
}

/// Status and counts stay out of the title's line, even on a narrow phone.
struct ResearchCollectionHeading: View {
    let list: ReaderCollection
    let info: ResearchItem
    let detail: Bool
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        VStack(alignment:.leading, spacing:6) {
            let layout = textSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment:.leading, spacing:6))
                : AnyLayout(HStackLayout(alignment:.firstTextBaseline, spacing:8))
            layout {
                let count = info.selectionRule.active
                    ? (list.items.isEmpty ? "按条件纳入" : "手动 \(list.items.count) 篇")
                    : "\(list.items.count) 篇"
                let context = [list.group, detail ? "" : count, detail || info.review == nil ? "" : "已有综述"]
                    .filter { !$0.isEmpty }.joined(separator:" · ")
                if !context.isEmpty {
                    Text(context)
                        .font(.footnote.weight(.medium)).monospacedDigit()
                        .foregroundStyle(ReaderPalette.ink)
                        .frame(maxWidth:.infinity, alignment:.leading)
                }
                if info.kind == .project && !info.statusName.isEmpty {
                    Text(info.statusName).font(.caption.weight(.semibold))
                        .foregroundStyle(info.status == "revision" ? ReaderPalette.ochre : ReaderPalette.ink)
                        .padding(.horizontal,9).padding(.vertical,4)
                        .background(info.status == "revision" ? ReaderPalette.ochre.opacity(0.11) : ReaderPalette.wash, in:Capsule())
                        .fixedSize()
                        .accessibilityLabel("阶段，\(info.statusName)")
                }
            }
            Text(list.title.isEmpty ? list.name : list.title)
                .font(detail ? .title3.weight(.semibold) : .headline)
                .foregroundStyle(.primary)
                .lineSpacing(2).lineLimit(detail || textSize.isAccessibilitySize ? nil : 3)
            if detail && !list.english.isEmpty && list.english != list.title {
                Text(list.english).font(.body).lineSpacing(2)
            }
            if !info.journal.isEmpty {
                Text(info.journal)
                    .font(.subheadline).foregroundStyle(.secondary)
                    .lineLimit(detail || textSize.isAccessibilitySize ? nil : 2)
                    .accessibilityLabel("目标期刊，\(info.journal)")
            }
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal:false,vertical:true)
        .padding(.vertical,6)
        .accessibilityElement(children:.combine)
    }
}

struct ResearchEdit: Identifiable {
    let id = UUID()
    let list: ReaderCollection?, item: ResearchItem, kind: ResearchKind
}

struct MobileResearchEditor: View {
    let edit: ResearchEdit
    let complete: (ResearchKind) -> Void
    @EnvironmentObject private var experience: LibraryExperienceStore
    @EnvironmentObject private var model: MobileResearchStore
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var group: String
    @State private var en: String
    @State private var status: String
    @State private var journal: String
    @State private var query: String
    @State private var kind: ResearchKind
    @State private var topics: [String]
    @State private var groupAny: Bool
    @State private var allWithin: Set<String>
    @State private var message: String?
    init(edit: ResearchEdit, complete: @escaping (ResearchKind) -> Void) {
        self.edit = edit; self.complete = complete
        _name = State(initialValue:edit.list?.title ?? "")
        _group = State(initialValue:edit.list?.group ?? "")
        _en = State(initialValue:edit.list?.english ?? "")
        _kind = State(initialValue:edit.kind)
        _status = State(initialValue:edit.item.status)
        _journal = State(initialValue:edit.item.journal)
        _topics = State(initialValue:edit.item.topics)
        _query = State(initialValue:edit.item.query)
        _groupAny = State(initialValue:edit.item.selectionRule.any)
        _allWithin = State(initialValue:edit.item.allWithin)
    }
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("名称", text:$name,axis:.vertical)
                    Picker("类型",selection:$kind) {
                        ForEach(ResearchKind.allCases.filter { $0 != .list || edit.list != nil }) { k in Text(k.title).tag(k) }
                    }
                    TextField("分组",text:$group)
                    TextField("英文名称",text:$en,axis:.vertical)
                }
                if kind == .project {
                    Section {
                        Picker("阶段",selection:$status) {
                            ForEach(ResearchCatalog.statuses,id:\.key) { s in Text(s.label).tag(s.key) }
                        }
                        TextField("目标期刊",text:$journal,axis:.vertical)
                    }
                    let choices = experience.collections.filter { $0.id != edit.list?.id && model.item($0.id).kind == .topic }
                    if !choices.isEmpty {
                        Section("关联主题") {
                            ForEach(choices) { list in
                                Button {
                                    if topics.contains(list.id) { topics.removeAll { $0 == list.id } }
                                    else { topics.append(list.id) }
                                } label: {
                                    HStack {
                                        Text(list.name).foregroundStyle(.primary)
                                        Spacer()
                                        if topics.contains(list.id) { Image(systemName:"checkmark") }
                                    }
                                }
                            }
                        }
                    }
                }
                if kind != .list {
                    Section("自动纳入") {
                        TextField("书库检索词",text:$query)
                        if let summary = edit.item.ruleSummary, edit.item.selectionRule.limitation == nil {
                            savedConditions(summary)
                        }
                        if let limitation = edit.item.selectionRule.limitation {
                            Text(limitation).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                if let message { Text(message).foregroundStyle(.red) }
            }
            .researchListStyle()
            .navigationTitle((edit.list == nil ? "新建" : "编辑") + kind.title).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement:.confirmationAction) { Button("保存") { save() }.disabled(name.researchTrim.isEmpty) }
            }
        }
    }
    @ViewBuilder private func savedConditions(_ summary: LibraryRuleSummary) -> some View {
        if summary.groups.count > 1 {
            modePicker("不同条件组", any: $groupAny)
        }
        let fields = edit.item.conditions["filters"] as? [String:Any] ?? [:]
        ForEach(["tags", "methods", "projects"], id: \.self) { key in
            if let values = fields[key] as? [String], values.count > 1 {
                let title = key == "tags" ? "标签" : key == "methods" ? "研究方法" : "所属项目"
                modePicker(title + "组内", any: Binding(get: { !allWithin.contains(key) }, set: { any in
                    if any { allWithin.remove(key) } else { allWithin.insert(key) }
                }))
            }
        }
        if let revised = edit.item.ruleSummary(any: groupAny, all: allWithin) {
            ForEach(revised.limits + revised.groups, id: \.self) { line in
                Text(line).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
        }
    }
    private func modePicker(_ title: String, any: Binding<Bool>) -> some View {
        VStack(alignment:.leading,spacing:8) {
            Text(title).font(.subheadline.weight(.medium))
            Picker(title, selection:any) {
                Text("全部").tag(false)
                Text("任一").tag(true)
            }.pickerStyle(.segmented)
        }
    }
    private func save() {
        do {
            guard MobileIntelligence.researchEngine != nil else { throw ReaderError.message("正在连接资料库，请重试。") }
            let old = edit.item
            var changes: [String:SyncObject] = [:]
            if kind != old.kind { changes["kind"] = ["v":.str(kind.rawValue)] }
            if kind == .project {
                guard journal.count <= 200, topics.count <= 50 else { throw ReaderError.message("目标期刊最多 200 字，关联主题最多 50 个。") }
                if status != old.status { changes["attr.status"] = ["j":.str(try ResearchJSON.string(status))] }
                if journal != old.journal { changes["attr.journal"] = ["j":.str(try ResearchJSON.string(journal.researchTrim))] }
                if topics != old.topics { changes["attr.topics"] = ["j":.str(try ResearchJSON.string(topics))] }
            }
            if kind != .list && (query != old.query || groupAny != old.selectionRule.any || allWithin != old.allWithin) {
                guard query.researchTrim.count <= 300 else { throw ReaderError.message("检索词最多 300 字。") }
                var terms = old.terms(any:groupAny, all:allWithin)
                terms["q"] = query.researchTrim
                let data = try JSONSerialization.data(withJSONObject:terms,options:.sortedKeys)
                guard data.count <= 4000 else { throw ReaderError.message("检索条件太长。") }
                changes["rule"] = ["j":.str(String(decoding:data,as:UTF8.self))]
            }
            let list: ReaderCollection
            if let existing = edit.list {
                guard let latest = experience.collection(existing.id), latest.name == existing.name, latest.english == existing.english else {
                    throw ReaderError.message("名称已在别处更新。请先重新打开。")
                }
                if name != latest.title || group != latest.group || en != latest.english {
                    try experience.rename(latest.id,group:group,title:name,english:en)
                }
                list = experience.collection(existing.id) ?? existing
            } else {
                list = try experience.create(group:group,title:name,english:en)
            }
            do { try model.update(list,base:old,changes:changes) }
            catch {
                if edit.list == nil { experience.delete(list.id) }
                throw error
            }
            complete(kind)
            dismiss()
        } catch { message = error.localizedDescription }
    }
}

extension ResearchItem {
    var allWithin: Set<String> {
        let value = (conditions["filters"] as? [String:Any])?["all"]
        if let keys = value as? [String] { return Set(keys) }
        if let key = value as? String { return [key] }
        return []
    }

    // Keep the original predicate (including fields that require a desktop
    // index). Only modes actually changed by the user are written back.
    func terms(any: Bool, all: Set<String>) -> [String:Any] {
        var result = conditions
        guard var groups = result["filters"] as? [String:Any], selectionRule.limitation == nil else { return result }
        if any != selectionRule.any { groups["any"] = any ? true : nil }
        if all != allWithin { groups["all"] = all.isEmpty ? nil : all.sorted() }
        result["filters"] = groups
        return result
    }
    var ruleSummary: LibraryRuleSummary? {
        guard let rule else { return nil }
        return try? JSONDecoder().decode(LibraryRuleSummary.self, from: Data(rule.utf8))
    }
    func ruleSummary(any: Bool, all: Set<String>) -> LibraryRuleSummary? {
        guard let data = try? JSONSerialization.data(withJSONObject:terms(any:any,all:all)) else { return nil }
        return try? JSONDecoder().decode(LibraryRuleSummary.self, from:data)
    }
}
extension String {
    var researchTrim: String { trimmingCharacters(in:.whitespacesAndNewlines) }
}
