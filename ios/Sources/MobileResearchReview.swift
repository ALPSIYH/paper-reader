import SwiftUI
import ReaderCore
import ReaderSync

struct ResearchReviewPage: View {
    let list: ReaderCollection, papers: [LibraryPaper], library: [LibraryPaper], open: (LibraryPaper) -> Void
    @EnvironmentObject private var model: MobileResearchStore
    private var info: ResearchItem { model.item(list.id) }
    var body: some View {
        List {
            if let data = info.review {
                Section {
                    if let at = data["generated_at"]?.int {
                        let date = Date(timeIntervalSince1970:Double(at)/1000)
                        Text([date.formatted(date:.abbreviated,time:.omitted),"\(info.reviewed.count) 篇",data["model"]?.string ?? ""].filter { !$0.isEmpty }.joined(separator:" · "))
                            .font(.footnote).foregroundStyle(.secondary).lineSpacing(2)
                    }
                    ForEach(Array(info.body.components(separatedBy:"\n\n").enumerated()),id:\.offset) { _,p in
                        ResearchReviewParagraph(paragraph:p).listRowSeparator(.hidden)
                    }
                }
                let sources = info.citations
                if !sources.isEmpty {
                    Section("出处") {
                        ForEach(Array(sources.enumerated()),id:\.offset) { i,s in
                            let paper = library.first { $0.id == s.paper_id }
                            DisclosureGroup("[\(i+1)] " + (paper?.researchTitle.paperDisplayTitle ?? s.paper_id)) {
                                Text(s.text).lineSpacing(4).textSelection(.enabled)
                                if let quote = s.quote, !quote.isEmpty { ResearchQuote(text:quote) }
                                if let page = s.page { Text("第 \(page) 页").font(.footnote).foregroundStyle(.secondary) }
                                if let paper { Button("打开文献") { open(paper) } }
                            }
                        }
                    }
                }
            }
            ResearchGenerate(list:list,papers:papers,column:nil).environmentObject(model)
        }
        .researchListStyle()
        .navigationTitle("文献综述").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let text = info.review?["text"]?.string { ShareLink(item:text) }
        }
    }
}

private struct ResearchReviewParagraph: View {
    let paragraph: String
    var body: some View {
        // The first line can be a heading followed directly by the body.
        VStack(alignment:.leading,spacing:10) {
            if paragraph.hasPrefix("#") {
                let lines = paragraph.components(separatedBy:"\n")
                Text((lines.first ?? "").trimmingCharacters(in:CharacterSet(charactersIn:"# ")))
                    .font(.title3.weight(.semibold)).foregroundStyle(ReaderPalette.ink)
                    .lineSpacing(3).accessibilityAddTraits(.isHeader)
                if lines.count > 1 {
                    Text(lines.dropFirst().joined(separator:"\n")).lineSpacing(5)
                }
            } else {
                Text(paragraph).lineSpacing(5)
            }
        }
        .textSelection(.enabled)
    }
}

private struct ResearchQuote: View {
    let text: String
    var body: some View {
        Text(text).font(.subheadline).lineSpacing(4).textSelection(.enabled)
            .padding(.leading,12)
            .overlay(alignment:.leading) {
                Capsule().fill(ReaderPalette.ink.opacity(0.65)).frame(width:3)
            }
    }
}

struct ResearchComparison: View {
    let list: ReaderCollection, papers: [LibraryPaper], open: (LibraryPaper) -> Void
    @EnvironmentObject private var model: MobileResearchStore
    @State private var create = false
    @State private var name = ""
    @State private var question = ""
    @State private var selected = ""
    @State private var remove = false
    @State private var target: LibraryPaper?
    @State private var answer = ""
    private var columns: [SyncColumn] { model.item(list.id).columns }
    private var column: SyncColumn? { columns.first { $0.id == selected } ?? columns.first }
    var body: some View {
        List {
            if let col = column {
                Section {
                    Picker("对照项",selection: Binding(get:{col.id},set:{selected=$0})) {
                        ForEach(columns,id:\.id) { item in Text(item.title).tag(item.id) }
                    }
                    Text(col.question).font(.subheadline).lineSpacing(3).foregroundStyle(.secondary)
                }
                ResearchGenerate(list:list,papers:papers,column:col).environmentObject(model)
            } else {
                Button("新建对照项",systemImage:"plus") { create = true }
            }
            Section {
                ForEach(papers) { p in
                    VStack(alignment:.leading,spacing:10) {
                        ResearchPaperLink(paper:p,open:open)
                        if let col = column, !p.isLocal, !MobileSyncLink.isImportID(p.id) {
                            let cell = col.cell(p.id)
                            Button {
                                answer = cell?.value ?? ""; target = p
                            } label: {
                                HStack(alignment:.firstTextBaseline,spacing:10) {
                                    Text(cell?.value ?? cell?.error ?? "填写")
                                        .foregroundStyle(cell?.value == nil ? ReaderPalette.ink : Color.primary)
                                        .lineSpacing(3).multilineTextAlignment(.leading)
                                        .frame(maxWidth:.infinity,alignment:.leading)
                                    Image(systemName:"square.and.pencil").accessibilityHidden(true)
                                }
                                .frame(minHeight:44).contentShape(Rectangle())
                            }.buttonStyle(.borderless)
                            .accessibilityHint("修改对照内容")
                            if let cell, let quote = cell.quote, !quote.isEmpty {
                                DisclosureGroup(cell.verified == true ? (cell.page.map { "原文 · 第 \($0) 页" } ?? "阅读稿原句") : "引文待核对") {
                                    ResearchQuote(text:quote)
                                }.font(.subheadline)
                                .tint(cell.verified == true ? ReaderPalette.ink : ReaderPalette.ochre)
                            }
                        } else if !p.tags.isEmpty || !p.methodTags.isEmpty {
                            Text((p.tags + p.methodTags).joined(separator:" · ")).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }.padding(.vertical,5)
                }
            }
            if column != nil { Button("删除这列",role:.destructive) { remove = true } }
        }
        .researchListStyle()
        .navigationTitle("对照表").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let col = column {
                Button("新建对照项",systemImage:"plus") { create = true }
                let rows = papers.map { [$0.title,$0.byline,col.cell($0.id)?.value ?? "",col.cell($0.id)?.quote ?? ""].joined(separator:"\t") }
                ShareLink(item: (["题名\t题录\t" + col.title + "\t引文"] + rows).joined(separator:"\n"))
            }
        }
        .alert("新建对照项",isPresented:$create) {
            TextField("列名，如研究方法",text:$name)
            TextField("要比较什么？",text:$question)
            Button("添加") {
                model.act {
                    try model.column(list,name:name.researchTrim,question:question.researchTrim)
                    selected = SyncID.column(name.researchTrim); name = ""; question = ""
                }
            }.disabled(name.researchTrim.isEmpty || question.researchTrim.isEmpty)
            Button("取消",role:.cancel) {}
        }
        .alert("手动填写",isPresented:Binding(get:{target != nil},set:{if !$0 { target=nil }}),presenting:target) { p in
            TextField("内容",text:$answer)
            Button("保存") {
                guard let col = column else { return }
                model.act { try model.edit(list) { tx in
                    let json = try ResearchJSON.string(["value":answer.researchTrim,"source":"manual"])
                    try tx.saveCell(list,col:col,id:p.id,json:json)
                } }
            }.disabled(answer.researchTrim.isEmpty)
            Button("取消",role:.cancel) {}
        } message: { _ in Text("手动修改会移除这格原来的自动引文。") }
        .confirmationDialog("删除「\(column?.title ?? "")」及其内容？",isPresented:$remove,titleVisibility:.visible,presenting:column) { col in
            Button("删除",role:.destructive) {
                model.act { try model.edit(list) { try $0.write(SyncKey("col",list.id + "/" + col.id,"is"),["on":0]) } }
            }
        }
    }
}

private struct ResearchGenerate: View {
    let list: ReaderCollection, papers: [LibraryPaper], column: SyncColumn?
    @EnvironmentObject private var model: MobileResearchStore
    @EnvironmentObject private var library: LibraryStore
    @State private var loading: Task<Void,Never>?
    @State private var selection: URL?
    @State private var failure: String?
    @State private var focus = ""
    @State private var length = "medium"
    @State private var confirming = false
    @State private var preparing = false
    @State private var excerpts = [ResearchCatalog.Excerpt]()
    private var info: ResearchItem { model.item(list.id) }
    private var pending: [LibraryPaper] {
        papers.filter { !$0.isLocal && column?.cell($0.id)?.value == nil }
    }
    private var title: String {
        if column != nil { return "补全空白项" }
        return info.review == nil ? "生成综述" : "更新综述"
    }
    var body: some View {
        Section {
            if column == nil {
                Picker("篇幅",selection:$length) {
                    Text("短").tag("short"); Text("中").tag("medium"); Text("长").tag("long")
                }
                TextField("关注的问题（可选）",text:$focus,axis:.vertical)
            }
            if let label = model.operation {
                HStack { ProgressView(); Text(label).font(.subheadline); Spacer(); Button("停止") { model.task?.cancel() } }
            } else if preparing {
                HStack {
                    ProgressView("载入阅读稿")
                    Spacer()
                    Button("停止") { loading?.cancel() }
                }
            }
            else if pending.isEmpty { Text(column != nil && !papers.isEmpty ? "已填完" : "请先加入书库文献").foregroundStyle(.secondary) }
            else { Button(title,systemImage:"sparkles") { prepare() } }
            if let failure { Text(failure).font(.footnote).foregroundStyle(.secondary) }
        }
        .onDisappear { loading?.cancel() }
        .alert(title,isPresented:$confirming) {
            Button("继续并调用模型") { generate() }
            Button("取消",role:.cancel) { excerpts = [] }
        } message: {
            let count = excerpts.count
            let tail = column == nil && info.review != nil ? "将替换现有综述，保留手写笔记。" : ""
            let scope = info.selectionRule.limitation == nil ? "" : "本次仅包含手动加入的文献。"
            Text("\(scope)将把 \(count) / \(pending.count) 篇文献的阅读稿节选、题录与提问发给当前模型，按用量计费。未取得阅读稿的文献不会纳入。\(tail)")
        }
    }
    private func prepare() {
        let docs = pending, limit = column == nil ? 2600 : 30000
        let selected = library.authorizationExpired ? nil : library.libraryURL
        guard !docs.isEmpty, docs.count <= 400 else { failure = "每次最多处理 400 篇文献。"; return }
        preparing = true; failure = nil; selection = selected
        loading = Task {
            defer { preparing = false; loading = nil }
            let task = Task.detached(priority:.userInitiated) {
                let root = selected.flatMap { try? LibraryFiles.papersDirectory($0) }
                let cache = ReaderPaths.support.appendingPathComponent("Offline")
                var loaded = [ResearchCatalog.Excerpt]()
                for p in docs {
                    try Task.checkCancellation()
                    if let excerpt = await ResearchManuscript.excerpt(p,library:root,cache:cache,limit:limit) { loaded.append(excerpt) }
                }
                return loaded
            }
            do {
                let loaded = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
                try Task.checkCancellation()
                guard !loaded.isEmpty else { failure = "没有取得阅读稿。请检查书库连接或先生成阅读稿。"; return }
                excerpts = loaded; confirming = true
            } catch is CancellationError {} catch { failure = error.localizedDescription }
        }
    }
    private func generate() {
        guard selection == (library.authorizationExpired ? nil : library.libraryURL), model.operation == nil else {
            failure = "书库或生成任务已变化，请重新检查文献。"; return
        }
        let input = excerpts, base = info, engine = MobileIntelligence.researchEngine
        let focus = self.focus, length = self.length, col = column
        excerpts = []; model.operation = title
        model.task = Task {
            defer { model.operation = nil; model.task = nil }
            do {
                guard let engine else { throw ReaderError.message("请先连接资料库。") }
                if let col {
                    for (index,item) in input.enumerated() {
                        try Task.checkCancellation()
                        guard engine === MobileIntelligence.researchEngine else { throw CancellationError() }
                        model.operation = col.title + " · \(index+1)/\(input.count)"
                        let raw = try await MobileIntelligence.generate(system:ResearchCatalog.columnPrompt,
                            prompt:"这一栏要填的内容：" + col.question + "\n\n" + item.title + "\n" + item.text,maxTokens:500)
                        try Task.checkCancellation()
                        let json = try ResearchCatalog.checkedCell(raw,source:item.text)
                        guard engine === MobileIntelligence.researchEngine else { throw CancellationError() }
                        try model.edit(list) { try $0.saveCell(list,col:col,id:item.id,json:json) }
                    }
                } else {
                    let app = try await MobileIntelligence.kernel().app
                    let task = Task.detached {
                        try ResearchCatalog.review(app,excerpts:input,note:base.note,previous:base.review,length:length,focus:focus)
                    }
                    let result = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
                    try Task.checkCancellation()
                    guard engine === MobileIntelligence.researchEngine else { throw CancellationError() }
                    try model.update(list,base:base,changes:["note":["text":.str(result.note),"at":.int(MobileSyncReadingLog.time())],"review":result.review])
                }
            } catch is CancellationError {} catch { model.message = error.localizedDescription }
        }
    }
}
