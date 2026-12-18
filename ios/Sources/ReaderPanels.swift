import SwiftUI
#if READER_APP
import struct ReaderCore.MobileSectionMap
#endif

struct ReaderPanel: View {
    var paper: PreparedPaper
    @ObservedObject var bridge: ReaderBridge
    @ObservedObject var workspace: ReaderWorkspace
    @ObservedObject var speech: SpeechPlayer
    var reading: Bool
    var loadingText: Bool
    @Binding var tab: String
    @Binding var askContext: ReaderAskContext?
    var position: String
    var close: () -> Void
    var returnToPosition: () -> Void
    var play: () -> Void
    var chapter: (Int) -> Void
    var jumpNote: (Int) -> Void
    var speak: (Int) -> Void
    var openPDF: (Int) -> Void
    var edit: (ReaderNote) -> Void
    var createNote: () -> Void
    var focus: (Bool) -> Void
    var failure: (String) -> Void
    @State private var deleteNote: ReaderNote?
    @State private var editMark: ReaderEditorRequest?
    @State private var clearConversation = false
    @State private var settingsPresented = false
    #if READER_APP
    @ObservedObject var sections = MobileSections.shared
    @State private var sectionFilter = ""
    @State private var confirmClassification = false
    #endif
    @State private var question = ""
    @State private var askingContext = false
    @State private var savingAnswers: Set<String> = []
    @FocusState private var questionFocused: Bool
    @Environment(\.dynamicTypeSize) private var dynamicType

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                header
                Picker("阅读面板", selection: $tab) {
                    Text("题录").tag("meta")
                    Text("目录").tag("contents"); Text("笔记").tag("notes"); Text("问 AI").tag("ask")
                }.pickerStyle(.segmented).padding(.horizontal).padding(.bottom, 8)
                switch tab {
                case "meta": MobileMetadata(prepared: paper)
                case _ where loadingText:
                    ProgressView(tab == "contents" ? "正在加载目录" : "正在加载正文")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case "notes": notes
                case "ask": conversation
                default: contents
                }
            }
            .sheet(isPresented: $settingsPresented) { SettingsScreen(initialPage: .usage) }
            .sheet(item: $editMark) { request in
                ReaderTextEditor(request: request) { text in
                    if let mark = request.mark { try await bridge.pdfController?.updateMarkAndWait(mark.id, note: text, expected: mark.note) }
                }
            }
            .confirmationDialog("删除这条笔记？", isPresented: Binding(get: { deleteNote != nil }, set: { if !$0 { deleteNote = nil } }), titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    if let note = deleteNote { Task { do { try await workspace.deleteNote(note) } catch { failure(error.localizedDescription) } } }
                    deleteNote = nil
                }
            }
            .confirmationDialog("清空这篇文献的全部对话？", isPresented: $clearConversation, titleVisibility: .visible) {
                Button("清空", role: .destructive) { Task { do { try await workspace.clearConversation() } catch { failure(error.localizedDescription) } } }
            }
            .onChange(of: questionFocused) { _, active in focus(active) }
            .accessibilityAction(.escape, close)
            .accessibilityAction(.magicTap) { if reading { play() } }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 4) {
            Button(action: returnToPosition) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(position).font(.subheadline.weight(.medium)).monospacedDigit()
                        .foregroundStyle(ReaderPalette.ink).fixedSize(horizontal: false, vertical: true)
                    if reading && bridge.followDetached { Image(systemName: "arrow.uturn.backward") }
                }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(loadingText).accessibilityLabel(reading ? position + "，回到正在读的地方" : position)
            if reading { SpeechPlaybackButton(speech: speech, action: play) }
            Button(action: close) {
                Label("关闭", systemImage: "xmark").labelStyle(.iconOnly)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }.accessibilityIdentifier("reader.panel.close")
        }.padding(.horizontal).padding(.top, 8)
    }
    private var headings: [ReaderHeading] { bridge.activeView == "digest" ? bridge.digestHeadings : bridge.headings }
    private var currentHeading: Int? { headings.last { $0.block <= bridge.block }?.id }
    private var filteredHeadings: [ReaderHeading] {
        #if READER_APP
        if bridge.activeView == "text", !sectionFilter.isEmpty, let state = sections.maps[paper.id] {
            return headings.filter { state.part($0.block) == sectionFilter }
        }
        #endif
        return headings
    }
    #if READER_APP
    private func sectionAction(_ action: () throws -> Void) {
        do { try action() } catch { failure(error.localizedDescription) }
    }
    @ViewBuilder private var sectionControls: some View {
        if bridge.activeView == "text", let state = sections.maps[paper.id], !state.headings.isEmpty {
            Section {
                if sections.busy { ProgressView("正在标注章节") }
                else {
                    Menu {
                        Picker("筛选部分", selection: $sectionFilter) {
                            Text("全部章节").tag("")
                            ForEach(MobileSectionMap.kinds, id: \.self) { key in Text(MobileSectionMap.name(key)).tag(key) }
                        }
                        Divider()
                        Button(state.labelled ? "重新标注章节…" : "自动标注章节…", systemImage: "sparkles") { confirmClassification = true }
                            .disabled(reading)
                    } label: {
                        Label(sectionFilter.isEmpty ? "全部章节" : MobileSectionMap.name(sectionFilter), systemImage: "line.3.horizontal.decrease.circle")
                        Spacer()
                        Image(systemName: "chevron.down").font(.caption)
                    }
                    if state.labelled {
                        Toggle("朗读时跳过实证", isOn: Binding(get: { state.skipEmpirical }, set: { value in
                            sectionAction { try sections.skip(paper.id, value) }
                        })).disabled(reading)
                    } else {
                        Button("自动标注章节…", systemImage: "sparkles") { confirmClassification = true }.disabled(reading)
                    }
                }
            }
            .confirmationDialog("自动标注章节？", isPresented: $confirmClassification, titleVisibility: .visible) {
                Button("确认付费标注") {
                    Task {
                        do { try await sections.classify(paper) }
                        catch { failure(error.localizedDescription) }
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将文献题名、章节标题和各节开头最多 300 字发送到当前章节标注模型，按服务商用量计费。保留手动修改。")
            }
        }
    }
    @ViewBuilder private func editSection(_ heading: ReaderHeading) -> some View {
        if bridge.activeView == "text", let state = sections.maps[paper.id],
           let item = state.headings.first(where: { $0.block == heading.block }) {
            Menu {
                ForEach(MobileSectionMap.kinds, id: \.self) { part in
                    Button {
                        sectionAction { try sections.change(paper.id, block: heading.block, part: part) }
                    } label: {
                        if state.part(heading.block) == part { Label(MobileSectionMap.name(part), systemImage: "checkmark") }
                        else { Text(MobileSectionMap.name(part)) }
                    }
                }
                if state.edits[item.text] != nil {
                    Button("恢复原标注") { sectionAction { try sections.change(paper.id, block: heading.block, part: nil) } }
                }
            } label: {
                Text(MobileSectionMap.name(state.part(heading.block) ?? "")).font(.caption)
                    .foregroundStyle(.secondary).frame(minHeight: 44)
            }.buttonStyle(.borderless).disabled(reading || sections.busy)
             .accessibilityLabel("修改章节分类，包含下级章节")
        }
    }
    #endif
    private var contents: some View {
        List {
            if bridge.activeView == "pdf", !bridge.pdfOutline.isEmpty {
                ForEach(bridge.pdfOutline) { heading in
                    Button { openPDF(heading.page + 1) } label: {
                        Text(heading.title).padding(.leading, CGFloat(heading.depth) * 12).fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            } else {
                if headings.isEmpty { ContentUnavailableView("没有目录", systemImage: "list.bullet") }
                #if READER_APP
                sectionControls
                #endif
                ForEach(filteredHeadings) { heading in
                    chapterRow(heading, selected: currentHeading == heading.id)
                }
            }
        }.listStyle(.plain).accessibilityIdentifier("reader.panel.list")
    }

    private func chapterRow(_ heading: ReaderHeading, selected: Bool) -> some View {
        let layout = dynamicType.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            Button { chapter(heading.block) } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(heading.title)
                        .font(heading.level > 2 ? .subheadline : .body)
                        .fontWeight(selected || heading.level == 1 ? .semibold : .regular)
                        .foregroundStyle(selected ? ReaderPalette.ink : Color.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    if hasHeard(heading) {
                        Label("已朗读", systemImage: "checkmark").font(.caption).foregroundStyle(ReaderPalette.secondary)
                    }
                }
                .padding(.leading, dynamicType.isAccessibilitySize ? 0 : CGFloat(min(3, max(0, heading.level - 1))) * 10)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .contextMenu {
                if bridge.activeView != "digest" {
                    Button("从这一节开始朗读", systemImage: "speaker.wave.2") { speak(heading.block) }
                }
            }
            .accessibilityActions {
                if bridge.activeView != "digest" {
                    Button("从这一节开始朗读") { speak(heading.block) }
                }
            }
            #if READER_APP
            editSection(heading)
            #endif
        }
        .listRowBackground(selected ? ReaderPalette.wash : Color.clear)
    }
    private func hasHeard(_ heading: ReaderHeading) -> Bool {
        guard bridge.activeView != "digest", speech.paperID == paper.id, let model = speech.document else { return false }
        let end = headings.first { $0.block > heading.block }?.block ?? Int.max
        let indices = model.sentences.indices.filter { model.sentences[$0].block >= heading.block && model.sentences[$0].block < end }
        return !indices.isEmpty && indices.allSatisfy { speech.heard.contains($0) }
    }
    private var notes: some View {
        List {
            if workspace.notes.isEmpty && bridge.pdfMarks.isEmpty {
                ContentUnavailableView("没有笔记或高亮", systemImage: "note.text")
            }
            Button("记笔记…", systemImage: "square.and.pencil", action: createNote)
            ForEach(workspace.notes) { note in
                VStack(alignment: .leading, spacing: 8) {
                    if let anchor = note.anchor, !anchor.quote.isEmpty {
                        Button { jumpNote(anchor.block) } label: {
                            Text(anchor.quote).font(.subheadline).foregroundStyle(ReaderPalette.secondary)
                                .fixedSize(horizontal: false, vertical: true).lineSpacing(3)
                                .padding(.leading, 11)
                                .overlay(alignment: .leading) {
                                    Capsule().fill(note.isHighlight ? ReaderPalette.ochre : ReaderPalette.ink).frame(width: 2)
                                }
                        }.buttonStyle(.plain).disabled(anchor.validationError != nil)
                            .accessibilityLabel((anchor.validationError == nil ? "跳到原文：" : "尚未定位：") + anchor.quote)
                        if anchor.validationError != nil {
                            Text("暂未匹配当前阅读稿").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if note.isHighlight {
                        Text("高亮").font(.caption.weight(.semibold)).foregroundStyle(ReaderPalette.ochre)
                    } else {
                        Button { edit(note) } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                if note.kind == "ai" { Label("AI", systemImage: "sparkles").font(.caption).foregroundStyle(.secondary) }
                                Text(note.text).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.buttonStyle(.plain)
                            .accessibilityIdentifier("reader.note.edit.\(note.id)")
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("reader.note.\(note.id)")
                .swipeActions { Button(note.isHighlight ? "取消高亮" : "删除笔记…", role: .destructive) { remove(note) } }
                .contextMenu {
                    if let anchor = note.anchor, anchor.validationError == nil { Button("跳到这一段") { jumpNote(anchor.block) } }
                    if !note.isHighlight { Button("编辑笔记…") { edit(note) } }
                    Button(note.isHighlight ? "取消高亮" : "删除笔记…", role: .destructive) { remove(note) }
                }
                .accessibilityActions {
                    if !note.isHighlight { Button("编辑笔记…") { edit(note) } }
                    Button(note.isHighlight ? "取消高亮" : "删除笔记…") { remove(note) }
                }
            }
            ForEach(bridge.pdfMarks) { mark in
                VStack(alignment: .leading, spacing: 8) {
                    Button { openPDF(mark.page) } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("p. \(mark.page)").font(.caption).foregroundStyle(.secondary)
                            Text(mark.text).fixedSize(horizontal: false, vertical: true)
                        }
                    }.buttonStyle(.plain)
                    if !mark.note.isEmpty { Text(mark.note).textSelection(.enabled) }
                    Button(mark.note.isEmpty ? "记笔记…" : "编辑笔记…") { editMark = .pdfMark(mark) }
                }
                .swipeActions { Button("取消高亮", role: .destructive) { bridge.pdfController?.updateMark(mark.id, remove: true) } }
                .contextMenu {
                    Button("跳到这一页") { openPDF(mark.page) }
                    Button(mark.note.isEmpty ? "记笔记…" : "编辑笔记…") { editMark = .pdfMark(mark) }
                    Button("取消高亮", role: .destructive) { bridge.pdfController?.updateMark(mark.id, remove: true) }
                }
            }
        }.listStyle(.plain).accessibilityIdentifier("reader.panel.list")
    }
    private func remove(_ note: ReaderNote) {
        if note.isHighlight {
            Task { do { try await workspace.deleteNote(note) } catch { failure(error.localizedDescription) } }
        } else { deleteNote = note }
    }
    private var conversation: some View {
        ScrollViewReader { proxy in
            List {
                if workspace.turns.isEmpty && !workspace.asking {
                    Text("就当前段落提问").foregroundStyle(.secondary)
                }
                ForEach(workspace.turns) { turn in
                    VStack(alignment: .leading, spacing: 10) {
                        Text(turn.role == "user" ? "问" : "答").font(.caption.weight(.semibold))
                            .foregroundStyle(turn.role == "user" ? ReaderPalette.secondary : ReaderPalette.ink)
                        if turn.role == "user" { Text(turn.content).textSelection(.enabled) }
                        else { ReaderAnswerMarkdown(text: turn.content) }
                        if turn.role != "user", !turn.content.isEmpty {
                            Button(workspace.noteIsSaved(text: turn.content, anchor: turn.anchor) ? "已存成笔记" : "存成笔记") {
                                guard savingAnswers.insert(turn.id).inserted else { return }
                                Task {
                                defer { savingAnswers.remove(turn.id) }
                                do {
                                    let paragraph: String?
                                    if let anchor = turn.anchor { paragraph = try await bridge.validatedAnchor(anchor) } else { paragraph = nil }
                                    _ = try await workspace.addNote(text: turn.content, anchor: turn.anchor, kind: "ai", paragraph: paragraph)
                                }
                                catch { failure(error.localizedDescription) }
                            } }.buttonStyle(.borderless)      // 列表行里的按钮要有自己的样式，否则点答案文字也会触发
                            .disabled(savingAnswers.contains(turn.id) || workspace.noteIsSaved(text: turn.content, anchor: turn.anchor) ||
                                         workspace.noteIsSaving(text: turn.content, anchor: turn.anchor))
                        }
                    }.id(turn.id)
                }
                if workspace.asking {
                    VStack(alignment: .leading, spacing: 12) {
                        ReaderStreamingAnswer(stream: workspace.answerStream)
                        Button("停止") { workspace.stopAsking() }.buttonStyle(.borderless)
                    }.id("answer")
                }
                if let error = workspace.askError {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(error).foregroundStyle(.secondary).textSelection(.enabled)
                        if error.contains("密钥") || error.contains("API Key") { Button("设置 › 密钥与用量") { settingsPresented = true }.buttonStyle(.borderless) }
                        else { Button("重试") { workspace.retryAsk() }.buttonStyle(.borderless) }
                    }.id("error")
                }
                if workspace.canRestoreConversation {
                    Button("恢复上次清空的对话") {
                        Task { do { try await workspace.restoreConversation() } catch { failure(error.localizedDescription) } }
                    }.disabled(workspace.asking)
                }
                if !workspace.turns.isEmpty {
                    Button("清空对话…", role: .destructive) { clearConversation = true }.disabled(workspace.asking)
                }
            }.listStyle(.plain).accessibilityIdentifier("reader.panel.list")
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    HStack(alignment: .bottom, spacing: 10) {
                        TextField("问 AI…", text: $question, axis: .vertical).lineLimit(1...6).focused($questionFocused)
                            .textFieldStyle(.roundedBorder).submitLabel(.send).onSubmit(sendQuestion)
                        Button(action: sendQuestion) { Image(systemName: "arrow.up.circle.fill").font(.title2).frame(width: 44, height: 44) }
                            .accessibilityLabel("发送").disabled(question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || workspace.asking || askingContext)
                    }.padding(.horizontal).padding(.vertical, 8).background(.background)
                }
                .onChange(of: workspace.turns.count) { _, _ in
                    if workspace.asking, let last = workspace.turns.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
        }
    }
    private func sendQuestion() {
        guard !workspace.asking, !askingContext else { return }
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }; askingContext = true
        Task {
            defer { askingContext = false }
            let frozen = askContext
            let samePaper = speech.paperID == paper.id
            let context: ReaderAskContext
            if let frozen { context = frozen }
            else {
                context = await bridge.makeAskContext(title: paper.paper.title,
                    document: samePaper ? speech.document : nil, heard: samePaper ? speech.heard : [],
                    sentenceIndex: reading && speech.hasStarted ? speech.currentIndex : nil)
            }
            question = ""; workspace.ask(q, context: context)
            if frozen != nil { askContext = nil }
        }
    }
}

struct ReaderEditorRequest: Identifiable {
    enum Kind { case note, translation, pdf }
    let id = UUID()
    var kind: Kind
    var text: String
    var original = ""
    var anchor: ReaderAnchor?
    var note: ReaderNote?
    var mark: ReaderPDFMark?
    var block: Int?
    var title: String { kind == .translation ? "改译文" : kind == .note && note != nil ? "编辑笔记" : "笔记" }
    static func note(_ note: ReaderNote) -> Self { .init(kind: .note, text: note.text, original: note.anchor?.quote ?? "", anchor: note.anchor, note: note) }
    static func newNote(anchor: ReaderAnchor?) -> Self { .init(kind: .note, text: "", original: anchor?.quote ?? "", anchor: anchor) }
    static func translation(block: Int, original: String, translated: String) -> Self { .init(kind: .translation, text: translated, original: original, block: block) }
    static func pdfMark(_ mark: ReaderPDFMark) -> Self { .init(kind: .pdf, text: mark.note, original: mark.text, mark: mark) }
}

struct ReaderTextEditor: View {
    var request: ReaderEditorRequest
    var save: (String) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var saving = false
    @State private var error: String?
    @FocusState private var focused: Bool
    var body: some View {
        NavigationStack {
            Form {
                if !request.original.isEmpty { Section("原文") { Text(request.original).textSelection(.enabled) } }
                Section(request.kind == .translation ? "译文" : "笔记") {
                    TextEditor(text: $text).frame(minHeight: 200).focused($focused).accessibilityLabel(request.title)
                }
                if let error { Text(error).foregroundStyle(.red) }
            }.navigationTitle(request.title).navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消", role: .cancel) { dismiss() }.disabled(saving) }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("存储") {
                            guard !saving else { return }; saving = true
                            Task { do { try await save(text); dismiss() } catch { self.error = error.localizedDescription }; saving = false }
                        }.disabled(saving || (request.kind != .pdf && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                    }
                }
        }.presentationDetents([.large]).interactiveDismissDisabled(saving)
            .task { text = request.text; focused = true }
    }
}

struct ReaderNumberReview: View {
    @ObservedObject var generator: ReadingGenerator
    var paper: PreparedPaper
    var manuscript: URL?
    var openBlock: (String) -> Void
    var openPDF: (Int) -> Void
    var updated: (URL) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var editing: ReadingReviewItem?
    @State private var error: String?
    @State private var saving = false
    @State private var currentURL: URL?
    private var items: [ReadingReviewItem] {
        generator.reviewItems.filter { $0.status != "resolved" && ["numeric", "number"].contains($0.kind) }
    }
    var body: some View {
        NavigationStack {
            List {
                if items.isEmpty { ContentUnavailableView("没有待处理的数字", systemImage: "checkmark.circle") }
                ForEach(items) { item in
                    VStack(alignment: .leading, spacing: 12) {
                        Text("译文里找不到：" + item.detail).font(.headline).fixedSize(horizontal: false, vertical: true)
                        Text(item.original).foregroundStyle(.secondary).textSelection(.enabled)
                        if let translation = item.translation { Text(translation).textSelection(.enabled) }
                        // 一行四个按钮：各自要有样式，否则点任何地方四个一起触发
                        Button("改译文…") { editing = item }.buttonStyle(.borderless)
                        Button("跳到这一段") { openBlock(item.original) }.buttonStyle(.borderless)
                        Button("跳到 PDF 第 \(item.page) 页") { openPDF(item.page) }.buttonStyle(.borderless).disabled(paper.pdf == nil)
                        Button("不用改") { Task { do { try await apply(.acceptCurrent(note: "用户选择不用改。"), item: item) } catch { self.error = error.localizedDescription } } }.buttonStyle(.borderless)
                    }.disabled(saving)
                }
                if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            }.navigationTitle("数字核对").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("关闭", systemImage: "xmark") { dismiss() }.labelStyle(.iconOnly) } }
                .sheet(item: $editing) { item in
                    ReaderTextEditor(request: .translation(block: 0, original: item.original, translated: item.translation ?? "")) { text in
                        try await apply(.edit(translation: text, note: "用户编辑并保存了中文译文。"), item: item)
                    }
                }
        }
    }
    private func apply(_ action: ReadingReviewActions.Action, item: ReadingReviewItem) async throws {
        guard !saving, let url = currentURL ?? manuscript else { return }; saving = true; defer { saving = false }
        let result = try await ReadingReviewActions.apply(action, itemID: item.id, paper: paper, markdown: url)
        currentURL = result
        await generator.loadReview(paper: paper, markdown: result)
        updated(result)
    }
}

/// Observes only the streaming text, so fragments do not re-render the panel or reader screen.
private struct ReaderStreamingAnswer: View {
    @ObservedObject var stream: ReaderAnswerStream
    var body: some View {
        if stream.text.isEmpty { Text("思考中…").foregroundStyle(.secondary) }
        else { ReaderAnswerMarkdown(text: stream.text) }
    }
}

/// 问 AI 的回答按 Markdown 显示，与电脑版 macnative/Sources/AskMarkdown.swift 的 AnswerView 同一套切块规则：
/// 标题、列表、引用、代码、表格、图片、分隔线；行内的粗体、斜体、代码、链接。只按行切块，边生成边显示也不卡。
struct ReaderAnswerMarkdown: View {
    let text: String

    enum Piece: Hashable {
        case para(String)
        case heading(Int, String)
        case item(mark: String, depth: Int, text: String)
        case quote(String)
        case code(String)
        case table(String)
        case image(alt: String, url: String)
        case rule
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(Self.split(text).enumerated()), id: \.offset) { _, p in view(p) }
        }
    }

    @ViewBuilder private func view(_ p: Piece) -> some View {
        switch p {
        case .para(let s): line(s)
        case .heading(let level, let s):
            Text(Self.inline(s)).font(level <= 1 ? .title3.weight(.semibold) : level == 2 ? .headline : .subheadline.weight(.semibold))
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true).padding(.top, 3)
        case .item(let mark, let depth, let s):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(mark).monospacedDigit().foregroundStyle(.secondary).frame(minWidth: 14, alignment: .trailing)
                line(s)
            }
            .padding(.leading, CGFloat(depth) * 14)
        case .quote(let s):
            line(s).foregroundStyle(.secondary).padding(.leading, 10)
                .overlay(alignment: .leading) { Rectangle().fill(.quaternary).frame(width: 2.5) }
        case .code(let s):
            ScrollView(.horizontal) {
                Text(s).font(.system(.footnote, design: .monospaced)).textSelection(.enabled).fixedSize().padding(8)
            }
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
        case .table(let s): table(s)
        case .image(let alt, let url): picture(alt, url)
        case .rule: Divider().padding(.vertical, 2)
        }
    }

    private func line(_ s: String) -> some View {
        Text(Self.inline(s)).lineSpacing(3).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
    }

    // 表格：第一行是表头；|---| 那一行不显示。窄屏横向滑动
    private func table(_ markdown: String) -> some View {
        let rows = markdown.components(separatedBy: "\n").map { row -> [String] in
            var cells = row.trimmingCharacters(in: .whitespaces).components(separatedBy: "|")
            if cells.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { cells.removeFirst() }
            if cells.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { cells.removeLast() }
            return cells.map { $0.trimmingCharacters(in: .whitespaces) }
        }.filter { cells in !cells.allSatisfy { $0.allSatisfy { ":- ".contains($0) } } }
        let width = rows.map(\.count).max() ?? 0
        return ScrollView(.horizontal) {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, cells in
                    GridRow {
                        ForEach(0..<width, id: \.self) { column in
                            Text(Self.inline(column < cells.count ? cells[column] : ""))
                                .font(index == 0 ? .subheadline.weight(.semibold) : .subheadline)
                                .frame(maxWidth: 260, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if index == 0 { Divider() }
                }
            }
            .textSelection(.enabled).padding(8)
        }
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
    }

    // 外部图片由用户主动打开，避免阅读问答时自动请求第三方网址。
    @ViewBuilder private func picture(_ alt: String, _ url: String) -> some View {
        if let u = URL(string: url), u.scheme?.lowercased() == "https",
           let host = u.host, !host.isEmpty, u.user == nil, u.password == nil {
            VStack(alignment: .leading, spacing: 3) {
                Link(destination: u) {
                    Label("在浏览器中查看图片 · " + host, systemImage: "photo")
                }
                if !alt.isEmpty { Text(alt).font(.footnote).foregroundStyle(.secondary) }
            }
        } else {
            Text(alt.isEmpty ? "图片链接不可用" : alt)
        }
    }

    // ----- 切块（与电脑版相同） -----
    private static let imageLine = try! NSRegularExpression(pattern: #"^!\[([^\]]*)\]\((\S+?)(?:\s+"[^"]*")?\)$"#)
    private static let numbered = try! NSRegularExpression(pattern: #"^(\d{1,3})[.)]\s+(.*)$"#)

    static func split(_ text: String) -> [Piece] {
        var out: [Piece] = [], para: [String] = [], table: [String] = [], quote: [String] = []
        var code: [String]? = nil
        func flush() {
            if !para.isEmpty { out.append(.para(para.joined(separator: "\n"))); para = [] }
            if !table.isEmpty { out.append(table.count >= 2 ? .table(table.joined(separator: "\n")) : .para(table.joined(separator: "\n"))); table = [] }
            if !quote.isEmpty { out.append(.quote(quote.joined(separator: "\n"))); quote = [] }
        }
        for raw in text.components(separatedBy: "\n") {
            let t = raw.trimmingCharacters(in: .whitespaces)
            if code != nil {
                if t.hasPrefix("```") { out.append(.code(code!.joined(separator: "\n"))); code = nil } else { code!.append(raw) }
                continue
            }
            if t.hasPrefix("```") { flush(); code = []; continue }
            if t.isEmpty { flush(); continue }
            if t.hasPrefix("|") { if table.isEmpty { flush() }; table.append(t); continue }
            if !table.isEmpty { flush() }
            if t.hasPrefix(">") { if quote.isEmpty { flush() }; quote.append(String(t.dropFirst()).trimmingCharacters(in: .whitespaces)); continue }
            if !quote.isEmpty { flush() }
            let ns = t as NSString, all = NSRange(location: 0, length: ns.length)
            if let m = imageLine.firstMatch(in: t, range: all) { flush(); out.append(.image(alt: ns.substring(with: m.range(at: 1)), url: ns.substring(with: m.range(at: 2)))); continue }
            if t.hasPrefix("#") {
                let level = t.prefix { $0 == "#" }.count
                let rest = t.dropFirst(level)
                if level <= 6, rest.first == " " { flush(); out.append(.heading(level, rest.trimmingCharacters(in: .whitespaces))); continue }
            }
            if t.count >= 3, t.allSatisfy({ $0 == "-" || $0 == " " }) || t.allSatisfy({ $0 == "*" || $0 == " " }) || t.allSatisfy({ $0 == "_" }) { flush(); out.append(.rule); continue }
            let depth = min(4, raw.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) } / 2)
            if t.count > 2, "-*+•".contains(t.first!), t.dropFirst().first == " " {
                flush(); out.append(.item(mark: "•", depth: depth, text: String(t.dropFirst(2)).trimmingCharacters(in: .whitespaces))); continue
            }
            if let m = numbered.firstMatch(in: t, range: all) {
                flush(); out.append(.item(mark: ns.substring(with: m.range(at: 1)) + ".", depth: depth, text: ns.substring(with: m.range(at: 2)))); continue
            }
            para.append(t)
        }
        if let c = code { out.append(.code(c.joined(separator: "\n"))) }      // 还在生成、代码块没收尾
        flush()
        return out
    }

    // ----- 行内：`代码`、**粗体**、*斜体*、[标题](网址)、直接写出来的网址（与电脑版相同） -----
    private static let token = try! NSRegularExpression(pattern:
        #"`([^`\n]+)`|\*\*([^*\n]+?)\*\*|(?<![*A-Za-z0-9])\*([^*\s][^*\n]*?)\*(?![*A-Za-z0-9])|!?\[([^\]\n]+)\]\((https?://[^\s)]+)\)|(https?://[^\s<>"）】」，。；、]+)"#)

    static func inline(_ s: String) -> AttributedString {
        let ns = s as NSString
        var out = AttributedString(), at = 0
        for m in token.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out.append(AttributedString(ns.substring(with: NSRange(location: at, length: m.range.location - at))))
            var end = m.range.location + m.range.length
            if m.range(at: 1).location != NSNotFound {
                var a = AttributedString(ns.substring(with: m.range(at: 1))); a.inlinePresentationIntent = .code; out.append(a)
            } else if m.range(at: 2).location != NSNotFound {
                var a = inline(ns.substring(with: m.range(at: 2))); a.inlinePresentationIntent = .stronglyEmphasized; out.append(a)
            } else if m.range(at: 3).location != NSNotFound {
                var a = AttributedString(ns.substring(with: m.range(at: 3))); a.inlinePresentationIntent = .emphasized; out.append(a)
            } else if m.range(at: 4).location != NSNotFound {
                var a = AttributedString(ns.substring(with: m.range(at: 4))); a.link = URL(string: ns.substring(with: m.range(at: 5))); out.append(a)
            } else {
                var u = ns.substring(with: m.range(at: 6))
                while let c = u.last, ".,;:)".contains(c) { u.removeLast() }
                var a = AttributedString(u); a.link = URL(string: u); out.append(a)
                end = m.range.location + (u as NSString).length
            }
            at = end
        }
        out.append(AttributedString(ns.substring(from: at)))
        return out
    }
}
