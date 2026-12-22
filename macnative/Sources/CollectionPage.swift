import SwiftUI

// 主题页、项目页（右栏）：没有选文献、正看着某个主题或项目时，右栏整页显示它的内容。
// 主题：综述、我的说明、关联。项目：状态与期刊、备忘、进展、主题、关联。
// 经说明里的链接进到普通清单时，按主题页的版式显示（没有综述）。

// 中栏文献列表上方固定的一行：回到这一页
struct CollectionPin: View {
    let c: CollectionInfo
    let on: Bool
    let action: () -> Void
    var title: String { (CollectionInfo.kindNames[c.kind] ?? "集合") + "概览" }
    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: "rectangle.split.2x1")
                Text(title)
                Spacer(minLength: 6)
                if !on { Image(systemName: "chevron.right").font(.system(size: 10, weight: .medium)) }
            }
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(on ? LibraryStyle.accent : Color.secondary)
            .padding(.vertical, 9).padding(.horizontal, 11)
            .background(on ? LibraryStyle.accent.opacity(0.10) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title).accessibilityAddTraits(on ? .isSelected : [])
        .padding(.horizontal, 10).padding(.vertical, 7)
    }
}

// 页面里的一段正文。内容不变就不重排（生成综述时每两秒查一次进度，整页会重算）
struct NoteBody: View, Equatable {
    let text: String
    var size: Double = 14.5
    var sup = true
    var body: some View {
        AnswerView(text: text, size: size, selectable: false, page: true, sup: sup).frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct CollectionPage: View {
    @EnvironmentObject var store: Store
    let c: CollectionInfo
    // 说明的编辑：own＝只编「我写的说明」（有综述的主题），full＝编整份说明
    enum EditMode { case none, own, full }
    @State private var mode = EditMode.none
    @State private var draft = ""
    @State private var draftFor = ""          // 草稿是哪个主题或项目的
    @State private var draftBase = ""         // 草稿开始时的原文：两者不同就是有没保存的改动
    @State private var saving = false         // 正在保存：存成了才退出编辑
    @State private var journal = ""
    @State private var entry = ""
    @State private var renaming = false
    @State private var newName = ""
    @State private var showTable = false
    @State private var topicEditor: ProjectTopicSelection?
    @State private var naming = false
    @State private var aliasText = ""
    @State private var groupText = ""
    @State private var sourcesOpen = false
    @State private var width: CGFloat = 640
    @State private var showReviewDetails = false
    @State private var pos = ScrollPosition()
    @State private var tracking = false       // 回到这一页、卷回原来的位置之后才开始记位置

    var detail: CollectionInfo? { store.collectionDetail?.id == c.id ? store.collectionDetail : nil }
    var project: CollectionInfo.Project? { detail?.project }
    var isTopic: Bool { c.kind == "topic" }
    // 读完了没有：主题要等详情和综述都到，免得综述全文先排进「我写的说明」再跳走
    var loaded: Bool { detail != nil && (!isTopic || store.reviewFor == c.id) }
    var running: Bool { store.reviewJob?.running == true }
    var parts: CollectionInfo.NoteParts? { isTopic ? detail?.note_parts : nil }
    var ownText: String { parts?.own ?? store.collectionNote }
    var dirty: Bool { mode != .none && draft != draftBase }
    // 这段文字在页面上叫什么：项目页是「备忘」，主题和清单是「说明」
    var noun: String { c.kind == "project" ? "备忘" : "说明" }

    private func syncDraft() {
        guard loaded else { return }
        // 只编手写部分时这一页不再有分段（转成了项目、综述记录没了）：改成编整份，免得编辑框变空、再保存把原文换掉
        if mode == .own, parts == nil { mode = .full }
        // 上次离开时没存成的修改：放回编辑框，仍算未保存
        if let l = store.lostDraft, l.id == c.id {
            store.lostDraft = nil
            let own = l.key == "own_note"
            if own, parts == nil { mode = .full; draftBase = store.collectionNote; draft = draftBase.isEmpty ? l.text : draftBase + "\n\n" + l.text }
            else { mode = own ? .own : .full; draftBase = own ? (parts?.own ?? "") : store.collectionNote; draft = l.text }
            draftFor = c.id; mirror()
            Toast.show("已恢复上次未能保存的修改，请重新保存")
            return
        }
        draft = mode == .own ? (parts?.own ?? "") : store.collectionNote
        draftBase = draft; draftFor = c.id
    }
    // 没保存的草稿另记一份在 store 里：退出应用前由那边存
    private func mirror() { store.liveDraft = dirty && !saving ? (draftFor, mode == .own ? "own_note" : "note", draft) : nil }
    private func startEdit(full: Bool = false) { mode = !full && parts != nil ? .own : .full; syncDraft() }
    // 存成了才退出编辑；没存成就留在编辑框里，文字不丢，可以再试
    private func save() {
        guard dirty else { mode = .none; return }
        let t = draft, key = mode == .own ? "own_note" : "note"
        saving = true
        Task {
            let ok = await store.patchCollection(c.id, [key: t])
            saving = false
            if ok { draftBase = t; mode = .none; syncDraft() }
        }
    }
    // 离开这一页（选了文献、换了主题）时，没保存的改动先存回去，不悄悄丢掉。只用自己记着的草稿、所属和模式，不读 store（那边可能已经换成别的主题）
    private func flushDraft() {
        store.liveDraft = nil
        guard !draftFor.isEmpty, dirty, !saving, !store.deletedCollections.contains(draftFor) else { return }
        let id = draftFor, t = draft, key = mode == .own ? "own_note" : "note", what = noun, s = store
        draftBase = t
        Task {
            if await s.patchCollection(id, [key: t]) { Toast.show(what + "的修改已保存") }
            else { s.lostDraft = (id, key, t) }
        }
    }
    private func go(_ id: String) { if let x = store.collection(id) { store.browse(collection: x) } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header
                if c.kind == "project" { journalField } else { projectLinks }
                if missing > 0 || c.rule != nil { membership }
                divider
                if !loaded {
                    if store.collectionLoadFailed {
                        HStack(spacing: 10) {
                            Text("加载失败").font(.system(size: 12)).foregroundStyle(.secondary)
                            Spacer()
                            Button("重试") { Task { await store.loadCollectionPage() } }.buttonStyle(.link).font(.system(size: 12))
                        }
                    } else { ProgressView().controlSize(.small).accessibilityLabel("正在加载") }
                }
                else if c.kind == "project" { projectBody }
                else { topicBody }
            }
            .frame(maxWidth: 684, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .padding(.top, 28).padding(.horizontal, 36).padding(.bottom, 60)
            .frame(maxWidth: .infinity)
        }
        .scrollPosition($pos)
        .background(LibraryStyle.paper)
        .tint(LibraryStyle.accent)
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y + $0.contentInsets.top } action: { _, y in if tracking { store.pageMemo = (c.id, y, sourcesOpen) } }
        .environment(\.openURL, OpenURLAction { follow($0) })
        .onAppear {
            syncDraft(); journal = project?.journal ?? c.attrs?.journal ?? ""
            // 从文献回到这一页：回到离开时的位置，出处表的开合照旧
            if let m = store.pageMemo, m.id == c.id {
                sourcesOpen = m.sourcesOpen
                let y = m.y
                DispatchQueue.main.async { pos.scrollTo(y: y); DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { tracking = true } }
            } else { tracking = true }
        }
        .onDisappear { flushDraft() }
        .onChange(of: draft) { _, _ in mirror() }
        .onChange(of: mode) { _, _ in mirror() }
        .onChange(of: draftBase) { _, _ in mirror() }
        .onChange(of: saving) { _, _ in mirror() }
        .onChange(of: project?.journal) { _, v in if let v { journal = v } }
        // 说明换了（保存过、综述生成完、刚读到）：草稿没动过就跟着换
        .onChange(of: store.collectionDetail) { _, _ in if draft == draftBase { syncDraft() } }
        .onChange(of: store.reviewFor) { _, _ in if draft == draftBase { syncDraft() } }
        .sheet(isPresented: $showTable) { CompareSheet(c: c) }
        .sheet(item: $topicEditor) { selection in
            ProjectTopicEditor(selection: selection).environmentObject(store)
        }
        .sheet(isPresented: $naming) {
            VStack(alignment: .leading, spacing: 10) {
                Text("别名与分组").font(.headline)
                TextField("别名（多个用逗号分隔）", text: $aliasText).textFieldStyle(.roundedBorder)
                TextField("分组（选填，用于主题总览）", text: $groupText).textFieldStyle(.roundedBorder)
                Text("说明中的 [[别名]] 会链接到此\(CollectionInfo.kindNames[c.kind] ?? "集合")。").font(.system(size: 11.5)).foregroundStyle(.secondary)
                HStack { Spacer(); Button("取消") { naming = false }.keyboardShortcut(.cancelAction); Button("保存") { naming = false; saveNaming() }.keyboardShortcut(.defaultAction) }
            }
            .padding(18).frame(width: 420)
        }
        .alert("重命名", isPresented: $renaming) {
            TextField("名称", text: $newName)
            Button("取消", role: .cancel) {}
            Button("保存") { let n = newName.trimmingCharacters(in: .whitespaces); if !n.isEmpty, n != c.name { Task { await store.patchCollection(c.id, ["name": n]) } } }
        }
    }

    // 页头集中放操作，在不同宽度下保持标题完整。
    var header: some View {
        VStack(alignment: .leading, spacing: 16) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) { scope; Spacer(minLength: 0); actions }
                VStack(alignment: .leading, spacing: 10) { scope; actions }
            }
            Text(c.name)
                .font(.system(size: width >= 560 ? 28 : 24, weight: .semibold))
                .foregroundStyle(LibraryStyle.ink)
                .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled).accessibilityAddTraits(.isHeader)
        }
    }
    var scope: some View {
        HStack(spacing: 12) {
            if c.kind == "project" {
                statusMenu
            } else {
                Label(CollectionInfo.kindNames[c.kind] ?? "集合", systemImage: isTopic ? "number" : "list.bullet")
                    .foregroundStyle(LibraryStyle.accent)
            }
            Text("\(c.total ?? 0) 篇文献").foregroundStyle(.secondary)
        }
        .font(.system(size: 13, weight: .medium)).fixedSize()
    }
    var actions: some View {
        HStack(spacing: 14) {
            if c.kind == "project" {
                Button {
                    Inbox.shared.openProject(c.id)
                    store.query = ""
                    store.source = .inbox
                } label: {
                    Label("项目候选", systemImage: "tray").labelStyle(.titleAndIcon)
                }.buttonStyle(.plain).help("查看从收件箱关联到此项目的文章")
            }
            if isTopic {
                // 没读完之前不知道有没有综述，先占位以免切换按钮。
                Button(store.review == nil ? "生成综述…" : "更新综述…") { store.askReview = true }
                    .buttonStyle(.borderedProminent).disabled(!loaded || running || dirty).opacity(loaded ? 1 : 0)
                    .help(dirty ? "请先保存或撤销对说明的修改" : running ? "正在生成综述" : "查看生成选项和费用")
            }
            Button { showTable = true } label: {
                Label("对照表", systemImage: "tablecells").labelStyle(.titleAndIcon)
            }
            .buttonStyle(.plain).help("查看文献对照表")
            Menu {
                Button("复制 APA 引用") { Task { await store.copyCitations(collection: c.id, format: "apa") } }
                Button("复制 BibTeX 引用") { Task { await store.copyCitations(collection: c.id, format: "bibtex") } }
            } label: {
                Label("复制引用", systemImage: "quote.closing").labelStyle(.titleAndIcon)
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .help("复制全部文献的引用")
            Menu {
                if isTopic, store.review != nil {
                    Button("编辑说明全文") { startEdit(full: true) }.disabled(!loaded || running || mode != .none)
                        .help(running ? "正在生成综述，完成后再编辑" : "")
                }
                Button("在阅读器中打开" + noun) { Task { await store.openCollectionDoc(c) } }
                    .disabled(!loaded || store.collectionNote.isEmpty || running || dirty)
                    .help(dirty ? "请先保存或撤销对\(noun)的修改" : "以文章形式打开，可朗读、查找、高亮和问 AI")
                Divider()
                Button("别名与分组…") { aliasText = (c.attrs?.aliases ?? []).joined(separator: "，"); groupText = c.attrs?.group ?? ""; naming = true }
                Button("重命名…") { newName = c.name; renaming = true }
                if c.rule != nil { Button("清除匹配条件") { Task { await store.patchCollection(c.id, ["rule": NSNull()]) } } }
                Button("转为普通清单…") { store.conversion = (c.id, c.name, "list") }
                    .disabled(dirty || saving)
                Button(c.kind == "topic" ? "转为项目" : "转为主题") { Task { await store.patchCollection(c.id, ["kind": c.kind == "topic" ? "project" : "topic"]) } }
                    .disabled(mode != .none).help(mode != .none ? "请先保存或完成对\(noun)的编辑" : "")
                Divider()
                Button("删除…", role: .destructive) { store.deleting = store.playlists.first { $0.id == c.id } }
            } label: { Image(systemName: "ellipsis.circle").font(.system(size: 16)).frame(width: 24, height: 24) }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().help("更多操作").accessibilityLabel("更多操作")
        }
        .font(.system(size: 13)).fixedSize()
    }
    var missing: Int { detail?.not_in_library ?? c.not_in_library ?? 0 }
    var membership: some View {
        VStack(alignment: .leading, spacing: 8) {
            if missing > 0 { Label("\(missing) 篇不在当前书库", systemImage: "exclamationmark.circle") }
            if c.rule != nil {
                DisclosureGroup("匹配条件") {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("手动添加 \(c.manual ?? 0) 篇，条件匹配 \(c.matched ?? 0) 篇")
                        if !c.ruleText.isEmpty { Text(c.ruleText).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
                    }
                    .padding(.top, 4).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .font(.system(size: 13)).foregroundStyle(.secondary).padding(.top, 14)
    }
    @ViewBuilder var projectLinks: some View {
        if let projects = detail?.projects, !projects.isEmpty {
            VStack(alignment: .leading, spacing: 7) {
                ForEach(projects) { p in
                    Button { go(p.id) } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: "briefcase").foregroundStyle(.secondary)
                            Text(p.name).foregroundStyle(.tint).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                            if let s = p.status_label, !s.isEmpty { Text(s).foregroundStyle(.secondary).fixedSize() }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).help("所属项目")
                }
            }
            .font(.system(size: 13.5)).padding(.top, 12)
        }
    }
    var divider: some View {
        Rectangle().fill(LibraryStyle.rule).frame(height: 1).padding(.vertical, 24)
    }
    func heading(_ s: String) -> some View {
        Text(s).font(.system(size: 16, weight: .semibold)).foregroundStyle(LibraryStyle.ink).accessibilityAddTraits(.isHeader)
    }

    // ---------- 主题页 ----------
    @ViewBuilder var topicBody: some View {
        if mode == .full, parts != nil {
            // 编辑说明全文：综述正文、出处、我写的说明合在一个编辑框里
            heading("说明全文").padding(.bottom, 8)
            editor(extra: "「## 保留的手写内容」下方的文字显示在「我的说明」中。")
        } else {
            let showReview = isTopic && (store.review != nil || running)
            if showReview { reviewBlock; divider }
            personalNote("我的说明", ownText)
        }
        relationsBlock(detail?.relations ?? [])
    }
    func personalNote(_ label: String, _ text: String) -> some View {
        let empty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                heading(label)
                Spacer()
                if mode == .none && !empty { editButton(empty: false) }
            }
            if mode != .none { editor() }
            else if empty { editButton(empty: true) }
            else { NoteBody(text: md(text)).equatable() }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    func editButton(empty: Bool) -> some View {
        Button { startEdit() } label: {
            Label(empty ? "添加" + noun : "编辑", systemImage: empty ? "plus" : "square.and.pencil")
                .font(.system(size: 13, weight: .medium))
        }
        .buttonStyle(.plain).foregroundStyle(.tint).disabled(!loaded || running)
        .help(running ? "正在生成综述，完成后再编辑" : "编辑" + noun)
    }
    @ViewBuilder var reviewBlock: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            heading("文献综述")
            Spacer(minLength: 8)
            Group {
                if store.reviewProgressFailed {
                    Button("重新读取进度") { store.retryReviewProgress(c.id) }
                        .buttonStyle(.link).help("暂时无法读取综述任务。此操作不会重新生成或收费。")
                } else if let j = store.reviewJob, j.running {
                    HStack(spacing: 6) { ProgressView().controlSize(.small); Text(j.stage.isEmpty ? "生成中…" : j.stage) }
                } else if let r = store.review {
                    if let n = r.stats?.unsourced, n > 0 {
                        Text("\(n) 句未标出处").foregroundStyle(.orange)
                    }
                    Button { showReviewDetails.toggle() } label: {
                        HStack(spacing: 6) {
                            Text("依据 \(r.papers) 篇")
                            Image(systemName: "info.circle")
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityLabel("综述详情").accessibilityValue(summary(r))
                    .help(summary(r))
                    .popover(isPresented: $showReviewDetails) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("综述详情").font(.headline)
                            Text(summary(r, separator: "\n")).lineSpacing(5).textSelection(.enabled)
                        }
                        .frame(maxWidth: 270, alignment: .leading).padding(18)
                    }
                }
            }
            .font(.system(size: 12)).foregroundStyle(.secondary)
        }
        .padding(.bottom, 14)
        if let r = store.review, !running, !r.pending.isEmpty || r.removed > 0 {
            Text(changes(r)).font(.system(size: 12)).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true).padding(.bottom, 8)
        }
        if let p = parts {
            if p.review.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if !running { Text("说明中已无综述正文，可更新综述").font(.system(size: 12)).foregroundStyle(.secondary) }
            } else { NoteBody(text: md(p.review)).equatable() }
            // 出处表：正文之后，默认收起
            if !p.sources.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let n = store.review?.sources.count {
                Button { sourcesOpen.toggle(); store.pageMemo = (c.id, store.pageMemo?.y ?? 0, sourcesOpen) } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).rotationEffect(.degrees(sourcesOpen ? 90 : 0))
                        Text("出处（\(n) 条）").font(.system(size: 13))
                    }
                    .foregroundStyle(.secondary).contentShape(Rectangle())
                }
                .buttonStyle(.plain).padding(.top, 12)
                if sourcesOpen { NoteBody(text: md(p.sources), size: 12.5, sup: false).equatable().foregroundStyle(.secondary).padding(.top, 8) }
            }
        }
    }
    func summary(_ r: ReviewInfo, separator: String = " · ") -> String {
        var a = ["生成于 " + String(r.generated_at.prefix(10)), "依据 \(r.papers) 篇"]
        if let m = r.model, !m.isEmpty { a.append(m) }
        if let n = r.stats?.unsourced, n > 0 { a.append("\(n) 句未标出处") }
        if r.edited { a.append("生成后有手动修改") }
        return a.joined(separator: separator)
    }
    func changes(_ r: ReviewInfo) -> String {
        var a: [String] = []
        if !r.pending.isEmpty { a.append("有 \(r.pending.count) 篇新文献未纳入") }
        if r.removed > 0 { a.append("\(r.removed) 篇已移出") }
        return a.joined(separator: "，") + "，可更新综述"
    }
    // 编辑框的高度随内容：按字数估行数，160 到 420 之间
    var editorHeight: CGFloat {
        let per = max(20, Int((width - 48) / 13))
        let lines = draft.split(separator: "\n", omittingEmptySubsequences: false).reduce(0) { $0 + max(1, ($1.count + per - 1) / per) }
        return min(420, max(160, CGFloat(lines) * 21 + 30))
    }
    func editor(extra: String = "") -> some View {
        VStack(alignment: .leading, spacing: 6) {
            TextEditor(text: $draft).font(.system(size: 14)).lineSpacing(4).frame(height: editorHeight).scrollContentBackground(.hidden)
                .padding(8).background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
                .disabled(running || saving)
            Text("用 [[名称]] 链接主题或项目，用 [[书库 ID]] 链接文献。" + extra).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Spacer(minLength: 4)
                if dirty { Button("撤销修改") { draft = draftBase }.disabled(saving) }
                Button(dirty ? "保存" : "完成") { save() }.buttonStyle(.borderedProminent).keyboardShortcut("s", modifiers: .command).disabled((running && dirty) || saving)
            }
        }
    }
    // 共有篇数共用一列表头，其他关联（例如双向链接）只在有此关系的行显示。
    @ViewBuilder func relationsBlock(_ rows: [CollectionInfo.Relation]) -> some View {
        if !rows.isEmpty {
            let hasShared = rows.contains { ($0.shared ?? 0) > 0 }
            divider
            HStack(alignment: .firstTextBaseline) {
                heading("相关项目与主题")
                Spacer()
                if hasShared { Text("共有文献").font(.system(size: 12.5)).foregroundStyle(.secondary) }
            }
            .padding(.bottom, 6)
            ForEach(rows) { r in
                Button { go(r.id) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Image(systemName: r.kind == "project" ? "briefcase" : (r.kind == "list" ? "list.bullet" : "number"))
                            .font(.system(size: 12)).foregroundStyle(.secondary).frame(width: 15)
                        Text(r.name).foregroundStyle(.tint).fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if r.relation != "共有文献" {
                            Text(r.relation).foregroundStyle(.secondary).font(.system(size: 12.5))
                                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: min(175, width * 0.28), alignment: .trailing)
                        }
                        if hasShared {
                            let n = r.shared ?? 0
                            Text(n > 0 ? "\(n) 篇" : "—").foregroundStyle(.secondary).monospacedDigit()
                                .fixedSize().frame(minWidth: 56, alignment: .trailing)
                                .accessibilityLabel("共有 \(n) 篇文献")
                        }
                    }
                    .font(.system(size: 14)).multilineTextAlignment(.leading)
                    .padding(.vertical, 9).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    // ---------- 项目页 ----------
    var statusMenu: some View {
        Menu {
            Picker("项目状态", selection: Binding(get: { project?.status ?? "idea" }, set: { v in Task { await store.updateProject(c.id, ["status": v]) } })) {
                ForEach(project?.statuses ?? [], id: \.key) { Text($0.label).tag($0.key) }
            }
            .pickerStyle(.inline).labelsHidden()
        } label: {
            HStack(spacing: 6) {
                Circle().frame(width: 6, height: 6)
                Text(project?.status_label ?? c.status_label ?? "项目")
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
            .foregroundStyle(LibraryStyle.accent)
            .padding(.vertical, 5).padding(.horizontal, 10)
            .background(LibraryStyle.accent.opacity(0.09), in: Capsule())
            .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).disabled(project == nil)
        .help("更改项目状态").accessibilityLabel("项目状态").accessibilityValue(project?.status_label ?? c.status_label ?? "")
    }
    var journalField: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "book.closed")
            TextField("填写目标期刊", text: $journal, axis: .vertical)
                .textFieldStyle(.plain).disabled(project == nil)
                .onSubmit { let j = journal.trimmingCharacters(in: .whitespacesAndNewlines); Task { await store.updateProject(c.id, ["journal": j]) } }
                .accessibilityLabel("目标期刊").help("编辑目标期刊，按回车保存")
        }
        .font(.system(size: 14)).foregroundStyle(.secondary).padding(.top, 12)
    }
    @ViewBuilder var projectBody: some View {
        // 窄栏或编辑时给备忘足够宽度。不要改变用户记录的顺序。
        if width >= 582 && mode == .none {
            HStack(alignment: .top, spacing: 24) {
                memo
                side.frame(width: min(244, width * 0.37), alignment: .leading)
                    .padding(.leading, 22)
                    .overlay(alignment: .leading) { Rectangle().fill(LibraryStyle.rule).frame(width: 1) }
            }
        } else {
            VStack(alignment: .leading, spacing: 0) { memo; divider; side }
        }
        relationsBlock((detail?.relations ?? []).filter { !($0.roles ?? []).contains("topic") })
    }
    var memo: some View { personalNote("备忘与计划", store.collectionNote) }
    var side: some View {
        let p = project, log = p?.log ?? []
        let linked = (p?.topics ?? []).filter { $0.missing != true }
        return VStack(alignment: .leading, spacing: 0) {
            heading("进展记录")
            HStack(spacing: 6) {
                TextField("记录进展", text: $entry).textFieldStyle(.plain).font(.system(size: 13.5))
                    .onSubmit { addEntry() }.help("按回车保存，自动记录日期")
                Button { addEntry() } label: { Image(systemName: "arrow.up.circle.fill").font(.system(size: 17)) }
                    .buttonStyle(.plain).foregroundStyle(.tint)
                    .disabled(entry.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .help("保存进展记录").accessibilityLabel("保存进展记录")
            }
            .padding(.vertical, 8).padding(.horizontal, 10)
            .background(LibraryStyle.sheet, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(LibraryStyle.rule, lineWidth: 1))
            .padding(.top, 13)
            if !log.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(log, id: \.index) { e in
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 4) {
                                Text(e.date).font(.system(size: 12)).monospacedDigit().foregroundStyle(.secondary)
                                Spacer(minLength: 4)
                                removeAction("删除记录 " + e.date) {
                                    Task { await store.updateProject(c.id, ["log_remove": e.index]) }
                                }
                            }
                            Text(e.text).font(.system(size: 13.5)).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.leading, 16).padding(.bottom, e.index == log.last?.index ? 0 : 16)
                        .overlay(alignment: .topLeading) {
                            Circle().fill(LibraryStyle.accent).frame(width: 6, height: 6)
                                .background(Circle().fill(LibraryStyle.paper).padding(-3)).offset(x: -2.5, y: 6)
                        }
                    }
                }
                .background(alignment: .leading) { Rectangle().fill(LibraryStyle.rule).frame(width: 1).padding(.top, 9) }
                .padding(.leading, 4).padding(.top, 16)
            }
            if p != nil && (!linked.isEmpty || !store.topics.isEmpty) {
                divider
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    heading("关联主题")
                    if !linked.isEmpty { Text("\(linked.count)").font(.system(size: 13)).foregroundStyle(.secondary) }
                    Spacer()
                    Button {
                        let existing = Set(linked.map(\.id))
                        let choices = store.collections.filter { $0.kind == "topic" || existing.contains($0.id) }
                        topicEditor = ProjectTopicSelection(id: c.id, title: c.name, linked: linked, topics: choices)
                    } label: {
                        Label(linked.isEmpty ? "添加" : "编辑", systemImage: linked.isEmpty ? "plus" : "slider.horizontal.3")
                            .frame(minHeight: 26).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).foregroundStyle(.tint)
                    .help("搜索并多选主题").accessibilityLabel("编辑关联主题")
                    .accessibilityIdentifier("project.topics.edit")
                }
                .padding(.bottom, 6)
                ForEach(linked) { t in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Button { go(t.id) } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 5) {
                                Image(systemName: "number").font(.caption).foregroundStyle(.secondary)
                                Text(t.name).font(.system(size: 13.5)).foregroundStyle(.tint).multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Text("\(t.total ?? 0) 篇").font(.system(size: 12.5)).foregroundStyle(.secondary).fixedSize()
                    }
                    .padding(.vertical, 8)
                }
            }
        }
    }
    func removeAction(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "xmark").font(.system(size: 9, weight: .medium))
                .frame(width: 18, height: 18).contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(.secondary).help(label).accessibilityLabel(label)
    }
    func addEntry() {
        let t = entry.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return }
        entry = ""
        Task { await store.updateProject(c.id, ["log_add": ["text": t]]) }
    }

    // 别名与分组（L9）：其余属性原样带上
    func saveNaming() {
        var body: [String: Any] = [:]
        if c.kind == "project" {
            body = ["status": c.attrs?.status ?? "", "journal": c.attrs?.journal ?? "", "topics": c.attrs?.topics ?? [],
                    "log": (c.attrs?.log ?? []).map { ["date": $0.date ?? "", "text": $0.text ?? ""] }]
        }
        let a = aliasText.components(separatedBy: CharacterSet(charactersIn: "，,；;\n")).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let g = groupText.trimmingCharacters(in: .whitespaces)
        if !a.isEmpty { body["aliases"] = a }
        if !g.isEmpty { body["group"] = g }
        Task { await store.patchCollection(c.id, ["attrs": body]) }
    }

    // ---------- 正文 ----------
    // 一段说明按 Markdown 显示；[[名称]] 换成可以点的链接（认不出的照原样留着并注明）
    func md(_ text: String) -> String {
        var s = text
        for l in detail?.links ?? [] {
            let shown = l.type == "paper" ? (l.name ?? l.text) : l.text
            let to: String
            if let id = l.id, l.type == "collection" || l.type == "paper" { to = "[\(shown.replacingOccurrences(of: "]", with: "］"))](https://reader.invalid/\(l.type)/\(id))" }
            else { to = "\(l.text)（未找到）" }
            s = s.replacingOccurrences(of: "[[\(l.text)]]", with: to)
        }
        // 综述里的出处编号 [n]：出处表里有的换成可以点的（点开看文献、页码和原文）
        if let n = store.review?.sources.count, n > 0, let re = try? NSRegularExpression(pattern: #"\[(\d{1,4})\](?!\()"#) {
            let ns = s as NSString
            var out = "", at = 0
            for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
                out += ns.substring(with: NSRange(location: at, length: m.range.location - at))
                at = m.range.location + m.range.length
                let k = Int(ns.substring(with: m.range(at: 1))) ?? 0
                out += k >= 1 && k <= n ? "[〔\(k)〕](https://reader.invalid/source/\(k))" : ns.substring(with: m.range)
            }
            s = out + ns.substring(from: at)
        }
        return s
    }
    func follow(_ url: URL) -> OpenURLAction.Result {
        guard url.host == "reader.invalid" else { return .systemAction }
        let p = url.pathComponents.filter { $0 != "/" }
        guard p.count == 2 else { return .handled }
        if p[0] == "collection" { go(p[1]) }
        if p[0] == "paper" { store.openPaper(p[1], title: detail?.links?.first { $0.id == p[1] }?.name) }
        if p[0] == "source", let k = Int(p[1]) { store.shownSource = store.review?.sources.first { $0.n == k } }
        return .handled
    }
}

// 选中的主题独立于搜索结果。保留原关联的顺序，新增的排在后面。
private struct ProjectTopicSelection: Identifiable {
    let id: String
    let title: String
    let linked: [CollectionInfo.TopicRef]
    let topics: [CollectionInfo]
    static let limit = 50     // CollectionProject.topicsMax
    var original: [String] { linked.map(\.id) }

    func matches(_ search: String) -> [CollectionInfo] {
        let key = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return topics }
        return topics.filter { topic in
            ([topic.name, topic.attrs?.group ?? ""] + (topic.attrs?.aliases ?? []))
                .contains { $0.localizedCaseInsensitiveContains(key) }
        }
    }

    func ordered(_ selected: Set<String>) -> [String] {
        let old = Set(original)
        return original.filter(selected.contains) + topics.map(\.id).filter { selected.contains($0) && !old.contains($0) }
    }
}

private struct ProjectTopicEditor: View {
    @EnvironmentObject private var store: Store
    @Environment(\.dismiss) private var dismiss
    let selection: ProjectTopicSelection
    @State private var selected: Set<String>
    @State private var search = ""
    @State private var submitting = false
    @State private var failure: String?
    @FocusState private var focused: Bool

    init(selection: ProjectTopicSelection) {
        self.selection = selection
        _selected = State(initialValue: Set(selection.original))
    }

    var body: some View {
        let matches = selection.matches(search)
        VStack(alignment: .leading, spacing: 14) {
            Label("关联主题", systemImage: "number").font(.title3.bold())
            Text(selection.title).foregroundStyle(.secondary).lineLimit(2)
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索主题、分组或别名", text: $search)
                    .textFieldStyle(.plain).focused($focused).accessibilityIdentifier("project.topics.search")
                if !search.isEmpty {
                    Button { search = ""; focused = true } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("清除搜索")
                }
            }
            .padding(10)
            .background(LibraryStyle.sidebar, in: RoundedRectangle(cornerRadius: 9))
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(matches) { topic in
                        let checked = selected.contains(topic.id)
                        Button {
                            if checked { selected.remove(topic.id) }
                            else if selected.count < ProjectTopicSelection.limit { selected.insert(topic.id) }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: checked ? "checkmark.square.fill" : "square")
                                    .foregroundStyle(checked ? LibraryStyle.accent : Color.secondary)
                                    .font(.system(size: 15))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(topic.name).multilineTextAlignment(.leading)
                                    if topic.kind != "topic" {
                                        Text("已转为" + (CollectionInfo.kindNames[topic.kind] ?? "其他类型") + "，请取消关联")
                                            .font(.caption).foregroundStyle(.secondary)
                                    } else if let group = topic.attrs?.group, !group.isEmpty {
                                        Text(group).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer(minLength: 6)
                                if let total = topic.total { Text("\(total) 篇").foregroundStyle(.secondary).monospacedDigit() }
                            }
                            .padding(.horizontal, 10).padding(.vertical, 9)
                            .background(checked ? LibraryStyle.accent.opacity(0.09) : .clear, in: RoundedRectangle(cornerRadius: 8))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(topic.name).accessibilityValue(checked ? "已关联" : "未关联")
                        .accessibilityAddTraits(checked ? .isSelected : [])
                        .disabled(!checked && selected.count >= ProjectTopicSelection.limit)
                    }
                }
            }
            .frame(height: 274)
            .overlay {
                if matches.isEmpty { ContentUnavailableView.search(text: search) }
            }
            .id(search)
            if let failure { Text(failure).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Text(selected.count >= ProjectTopicSelection.limit ? "已选 \(selected.count) 个，最多 50 个" : "已选 \(selected.count) 个")
                    .foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                if submitting { ProgressView().controlSize(.small) }
                Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(selected == Set(selection.original) || selected.count > ProjectTopicSelection.limit)
            }
        }
        .padding(22).frame(width: 430)
        .disabled(submitting)
        .interactiveDismissDisabled(submitting)
        .onAppear { focused = true }
    }

    private func save() {
        guard !submitting else { return }
        if selection.topics.contains(where: { $0.kind != "topic" && selected.contains($0.id) }) {
            failure = "有主题已转换类型，请先取消这些关联。"
            return
        }
        let ids = selection.ordered(selected)
        submitting = true
        failure = nil
        Task { @MainActor in
            defer { submitting = false }
            guard await store.reloadCollectionDetail(selection.id), let current = store.collectionDetail?.project else {
                failure = "暂时无法读取项目，请重试。"
                return
            }
            guard current.topics.filter({ $0.missing != true }).map(\.id) == selection.original else {
                failure = "关联主题已在其他地方修改，请取消后重新打开。"
                return
            }
            if await store.updateProject(selection.id, ["topics": ids]) { dismiss() }
            else { failure = store.error ?? "未能保存关联主题，请重试。" }
        }
    }
}
