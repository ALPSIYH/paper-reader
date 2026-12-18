import SwiftUI

enum ReviewPresentation {
    static func pendingItems(_ items: [ReadingReviewItem]) -> [ReadingReviewItem] {
        items.filter { $0.status != "resolved" }.sorted { $0.page == $1.page ? $0.id < $1.id : $0.page < $1.page }
    }
    static func title(state: ReadingReviewState, pendingCount: Int, manualCount: Int = 0) -> String {
        if state == .reviewing { return "正在自动核对" }
        if pendingCount > 0 { return "待处理 \(pendingCount) 项" }
        switch state {
        case .unavailable: return "尚未核对"
        case .pending: return "核对尚未完成"
        case .reviewing: return "正在自动核对"
        case .needsAttention: return "有项目需要处理"
        case .reviewed: return manualCount > 0 ? "处理已完成" : "自动核对已完成"
        }
    }
    static func kind(_ kind: String) -> String {
        switch kind {
        case "numeric", "number": return "数值"
        case "missing", "missing_translation": return "缺译"
        case "semantic", "meaning": return "语义"
        case "terminology", "term": return "术语"
        case "alignment", "structure": return "段落对应"
        case "classification": return "段落分类"
        case "source_preserved": return "原文保留"
        case "response": return "核对响应"
        case "source": return "原文疑点"
        default: return "核对项"
        }
    }
}

struct ReadingReviewScreen: View {
    @ObservedObject var generator: ReadingGenerator
    let prepared: PreparedPaper
    let paperTitle: String
    let manuscript: URL?
    let isLoading: Bool
    let isPausing: Bool
    let canOpenPDF: Bool
    let unfinishedGeneration: Bool
    let canContinueGeneration: Bool
    var onContinueGeneration: () -> Void
    var onMakeFresh: () -> Void
    var onRecheck: () -> Void
    var onPause: () -> Void
    var onOpenPDF: (Int) -> Void
    var onReturnToText: () -> Void
    var onApply: (URL) -> Void
    @State private var appliedManuscript: URL?
    @State private var blockIDs: Set<String> = []
    @State private var blockIDsLoaded = false
    @State private var isApplying = false
    private var activeManuscript: URL? { appliedManuscript ?? manuscript }
    private var manualCount: Int { generator.reviewItems.filter { $0.resolution != nil }.count }
    private var pending: [ReadingReviewItem] { ReviewPresentation.pendingItems(generator.reviewItems) }
    private var resolved: [ReadingReviewItem] { generator.reviewItems.filter { $0.status == "resolved" } }
    private var manuallyResolved: [ReadingReviewItem] { resolved.filter { $0.resolution != nil } }
    private var automaticallyResolved: [ReadingReviewItem] { resolved.filter { $0.resolution == nil } }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 9) {
                        Text(paperTitle).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        if unfinishedGeneration { Text("本次生成任务").font(.caption).foregroundStyle(.secondary) }
                        if isLoading {
                            ProgressView("正在读取本稿核对结果…")
                        } else {
                            Label(ReviewPresentation.title(state: generator.reviewState, pendingCount: pending.count, manualCount: manualCount), systemImage: statusIcon)
                                .labelStyle(.titleAndIcon).font(.headline)
                            Text(statusDescription).font(.subheadline).foregroundStyle(.secondary)
                        }
                        if generator.isRunning {
                            Text(generator.phaseTitle).font(.subheadline.weight(.medium))
                            ProgressView(value: generator.progress)
                            Text(generator.status).font(.caption).foregroundStyle(.secondary)
                            Button(isPausing ? "正在暂停" : "暂停任务", action: onPause).font(.subheadline).disabled(isPausing)
                        }
                    }.padding(.vertical, 5)
                }
                if manuscript != nil {
                    Section("制作与核对") {
                        Button("制作中文对照稿", systemImage: "doc.badge.plus", action: onMakeFresh)
                            .labelStyle(.titleAndIcon).font(.headline)
                            .disabled(generator.isRunning || !canOpenPDF).accessibilityIdentifier("review.remake-md")
                        Text("生成、继续或从 PDF 重新制作，在同一面板中选择。新稿另存，旧稿保留。")
                            .font(.footnote).foregroundStyle(.secondary)
                        if !isLoading && !unfinishedGeneration && generator.reviewState != .unavailable {
                            Button("核对现有稿", systemImage: "checkmark.bubble", action: onRecheck)
                                .labelStyle(.titleAndIcon).disabled(generator.isRunning)
                            Text("检查当前稿的原文与译文，产生 API 费用；与从头制作是两项独立操作。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                if let error = generator.error, !generator.isRunning {
                    Section("任务未完成") {
                        Text(error).font(.subheadline).foregroundStyle(.secondary)
                        Text("已保存的稿件和结果仍保留。解决问题后可再次核对。").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if !isLoading {
                    if !pending.isEmpty {
                        Section("待处理 · \(pending.count)") {
                            ForEach(pending) { item in
                                NavigationLink {
                                    detail(item)
                                } label: { issueRow(item) }
                            }
                        }
                    }
                    if !manuallyResolved.isEmpty {
                        Section("人工处理记录 · \(manuallyResolved.count)") {
                            ForEach(manuallyResolved) { item in
                                NavigationLink {
                                    detail(item)
                                } label: { issueRow(item) }
                            }
                        }
                    }
                    if !automaticallyResolved.isEmpty {
                        Section {
                            DisclosureGroup("自动核对记录 · \(automaticallyResolved.count)") {
                                ForEach(automaticallyResolved) { item in
                                    NavigationLink { detail(item) } label: { issueRow(item) }
                                }
                            }
                        }
                    }
                    if manuscript == nil && canContinueGeneration && !generator.isRunning {
                        Section {
                            Button("制作中文对照稿", systemImage: "play.circle", action: onMakeFresh)
                                .labelStyle(.titleAndIcon)
                            Text("从已保存的进度继续；完成全文翻译后会自动核对。继续会调用 DeepSeek，请保持 App 在前台。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("核对结果").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("返回正文", action: onReturnToText) } }
        }.presentationDetents([.large]).presentationDragIndicator(.visible)
            .task(id: generator.reviewReportURL) {
                blockIDsLoaded = false
                guard let path = generator.reviewReportURL else { blockIDs = []; return }
                let loaded = await Task.detached { () -> Set<String> in
                    let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
                    guard let bytes = try? Data(contentsOf: path), let report = try? decoder.decode(ReadingReviewReport.self, from: bytes) else { return [] }
                    return Set(report.blocks.map(\.id))
                }.value
                guard !Task.isCancelled else { return }; blockIDs = loaded; blockIDsLoaded = true
            }
            .onChange(of: manuscript) { _, _ in appliedManuscript = nil }
    }

    private var statusIcon: String {
        if generator.reviewState == .reviewing { return "arrow.triangle.2.circlepath" }
        if !pending.isEmpty || generator.reviewState == .needsAttention { return "exclamationmark.circle" }
        return generator.reviewState == .reviewed ? "checkmark.circle" : "doc.text.magnifyingglass"
    }
    private var statusDescription: String {
        if unfinishedGeneration && !generator.isRunning { return "本次生成尚未完成，候选译文与核对进度已保留。下方可继续本次任务，已有阅读稿仍可阅读。" }
        if manuscript == nil { return "全文翻译后会自动核对语义、数值与术语。生成阅读稿后，可在这里查看结果。" }
        switch generator.reviewState {
        case .unavailable:
            return "这份阅读稿没有可用的核对结果，不能视为已经核对。可在阅读选项中生成新版，全文翻译后会自动核对。"
        case .pending:
            return "这份稿件的自动核对尚未完成。已有问题可在下方对照原文查看，也可立即核对。"
        case .reviewing:
            return "正在核对原文与译文的语义、数值和术语。结果会保留，正文不插入大段报告。"
        case .needsAttention:
            return "这是仍有待处理项目的草稿。点开每项查看原文、候选译文及对应 PDF 页。"
        case .reviewed:
            return pending.isEmpty ? (manualCount > 0 ? "待处理项目已处理，其中 \(manualCount) 项有人工作出的选择；原因保留在各项记录中。" : "本次自动核对已完成，没有待处理项目。可返回正文阅读。") : "核对结果中仍有待处理项目，请逐项查看。"
        }
    }
    private func detail(_ item: ReadingReviewItem) -> some View {
        ReadingReviewDetail(item: item, isBlock: blockIDs.contains(item.id), canOpenPDF: canOpenPDF,
            canApply: activeManuscript != nil && generator.reviewReportURL != nil && blockIDsLoaded && !generator.isRunning && !isApplying,
            canRecheck: activeManuscript != nil && !generator.isRunning,
            onOpenPDF: onOpenPDF, onReturnToText: onReturnToText, onRecheck: onRecheck) { action in
                guard let markdown = activeManuscript, !generator.isRunning, !isApplying else { throw ReaderError.message("请等待当前操作完成。") }
                isApplying = true; defer { isApplying = false }
                let result = try await ReadingReviewActions.apply(action, itemID: item.id, paper: prepared, markdown: markdown)
                appliedManuscript = result
                await generator.loadReview(paper: prepared, markdown: result)
                onApply(result)
            }
    }
    private func issueRow(_ item: ReadingReviewItem) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("第 \(item.page) 页 · \(ReviewPresentation.kind(item.kind))").font(.subheadline.weight(.medium))
                Spacer()
                if item.status == "resolved" { Image(systemName: "checkmark.circle").foregroundStyle(.secondary) }
            }
            Text(item.detail).font(.subheadline).foregroundStyle(.secondary).lineLimit(3)
            if let resolution = item.resolution {
                Text("人工处理：" + ReadingReviewDetail.methodName(resolution.method)).font(.caption).foregroundStyle(.secondary)
            }
            Text(item.original).font(.caption).foregroundStyle(.secondary).lineLimit(2)
        }.padding(.vertical, 4)
    }
}

private struct ReadingReviewDetail: View {
    @Environment(\.dismiss) private var dismiss
    let item: ReadingReviewItem
    let isBlock: Bool
    let canOpenPDF: Bool
    let canApply: Bool
    let canRecheck: Bool
    var onOpenPDF: (Int) -> Void
    var onReturnToText: () -> Void
    var onRecheck: () -> Void
    var onApply: (ReadingReviewActions.Action) async throws -> Void
    @State private var isEditing = false
    @State private var editedTranslation = ""
    @State private var reason = ""
    @State private var isSaving = false
    @State private var error: String?
    private var hasCandidate: Bool {
        guard let text = item.translation, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return ReadingReviewRules.languageIssue(ReadingBlock(id: item.id, page: item.page, original: item.original), text) == nil
    }
    static func methodName(_ method: ReadingReviewItem.Resolution.Method) -> String {
        switch method {
        case .edited: return "编辑中文"
        case .accepted: return "确认采用当前译文"
        case .sourceOnly: return "保留英文原文，不提供中文译文"
        case .acknowledged: return "核对原文后保留当前稿"
        }
    }
    var body: some View {
        List {
            Section {
                Label(item.status == "resolved" ? "已处理" : "待处理", systemImage: item.status == "resolved" ? "checkmark.circle" : "exclamationmark.circle")
                    .labelStyle(.titleAndIcon)
                Text(item.detail).font(.subheadline)
            }
            if let resolution = item.resolution {
                Section("人工处理记录") {
                    Text(Self.methodName(resolution.method)).font(.headline)
                    Text(resolution.note).textSelection(.enabled)
                    Text(resolution.createdAt, format: .dateTime.year().month().day().hour().minute()).font(.caption).foregroundStyle(.secondary)
                    Text("这是使用者的处理决定，与自动核对结果分别记录。").font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section("英文原文") { Text(item.original).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
            if item.resolution?.method == .sourceOnly {
                Section("保留方式") { Text("已明确选择保留英文原文；此项不标为已完成中文翻译。").foregroundStyle(.secondary) }
            } else if item.kind == "source_preserved" {
                Section("保留方式") { Text("本段按原文保留，参考文献、图表和版面可从对应 PDF 页查看。").foregroundStyle(.secondary) }
            } else {
                Section("候选中文译文") {
                    if let translation = item.translation, !translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(translation).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    } else { Text("此段尚无对应中文译文，英文原文已保留。").foregroundStyle(.secondary) }
                }
            }
            if item.status != "resolved" {
                Section("处理此项") {
                    Button("自动修复并重新核对", systemImage: "arrow.triangle.2.circlepath") { dismiss(); onRecheck() }
                        .labelStyle(.titleAndIcon).disabled(!canRecheck || isSaving)
                    Text("将使用 \(ReaderJobKind.bilingual.serviceLabel) 核对现有稿并另存新版本，可能产生费用。")
                        .font(.footnote).foregroundStyle(.secondary)
                    if isBlock {
                        Button("编辑中文译文", systemImage: "pencil") { editedTranslation = item.translation ?? ""; isEditing = true }
                            .labelStyle(.titleAndIcon).disabled(!canApply || isSaving)
                    }
                }
                if isEditing {
                    Section("修订中文") {
                        TextEditor(text: $editedTranslation).frame(minHeight: 200)
                        Text("原英文保持不变；保存后另存新稿，其他待处理项目会保留。").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section("人工处理") {
                    TextField("备注（可选）", text: $reason, axis: .vertical).lineLimit(2...6)
                    if isEditing {
                        Button("保存修订为新稿") { save(.edit(translation: editedTranslation, note: reason)) }
                            .disabled(!canApply || isSaving || editedTranslation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if isBlock {
                        Button("采用当前译文并另存") { save(.acceptCurrent(note: reason)) }
                            .disabled(!canApply || isSaving || !hasCandidate)
                        Button("保留英文并另存，不采用中文") { save(.sourceOnly(note: reason)) }
                            .disabled(!canApply || isSaving)
                    } else {
                        Button("我已查看原文，保留当前稿") { save(.acknowledge(note: reason)) }
                            .disabled(!canApply || isSaving)
                        Text("这是整稿或原文结构疑点，没有单独可编辑的中文段落。此操作会另存新稿并记录人工决定，不会宣称未完成的自动核对已经完成。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Text("所选处理方式会应用到新版本；旧稿和其他待处理项目保留。").font(.footnote).foregroundStyle(.secondary)
                    if isSaving { ProgressView("正在保存新稿与处理记录…") }
                    if let error { Text(error).foregroundStyle(.red).font(.footnote) }
                }
            }
            Section {
                Button("查看 PDF 第 \(item.page) 页", systemImage: "doc.richtext") { onOpenPDF(item.page) }
                    .labelStyle(.titleAndIcon).disabled(!canOpenPDF)
                Button("返回正文", action: onReturnToText).disabled(isSaving)
            }
        }.navigationTitle("第 \(item.page) 页 · \(ReviewPresentation.kind(item.kind))").navigationBarTitleDisplayMode(.inline)
    }
    private func save(_ action: ReadingReviewActions.Action) {
        isSaving = true; error = nil
        Task { @MainActor in
            do { try await onApply(action); isSaving = false }
            catch { self.error = error.localizedDescription; isSaving = false }
        }
    }
}
