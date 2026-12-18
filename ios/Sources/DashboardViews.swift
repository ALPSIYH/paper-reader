import SwiftUI
import UniformTypeIdentifiers
import PDFKit

enum GenerationConfirmationMode: CaseIterable {
    case initial, resume, fresh
    var title: String {
        switch self {
        case .initial: return "初次制作"
        case .resume: return "继续当前任务"
        case .fresh: return "从 PDF 重新制作"
        }
    }
    var actionTitle: String {
        switch self {
        case .initial: return "开始制作"
        case .resume: return "继续制作"
        case .fresh: return "从原 PDF 重新制作"
        }
    }
    var explanation: String {
        switch self {
        case .initial: return "会发送 PDF 中提取出的文字，制作完整的英中对照稿。请保持 App 在前台；新稿先存手机，图表和公式请同时参照 PDF。"
        case .resume: return "从已保存的制作进度继续，不重做已完成的部分。请保持 App 在前台；完成后另存新稿，旧稿保留。"
        case .fresh: return "从原 PDF 完整重新翻译，再自动核对语义、数值与术语；不会复用旧译文或只核对旧稿。结果另存为新 MD，旧稿、旧报告和已有断点均保留。请保持 App 在前台。"
        }
    }
}

struct GenerationManagementSheet: View {
    let title: String
    let hasManuscript: Bool
    let hasUnfinished: Bool
    let hasPDF: Bool
    @ObservedObject var generator: ReadingGenerator
    var onStart: (GenerationConfirmationMode) -> Void
    var onPause: () -> Void
    var onCancel: () -> Void
    @State private var selection: GenerationConfirmationMode = .initial
    private var choices: [GenerationConfirmationMode] {
        if hasUnfinished { return [.resume, .fresh] }
        return hasManuscript ? [.fresh] : [.initial]
    }
    private var mode: GenerationConfirmationMode { choices.contains(selection) ? selection : choices[0] }
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(title).font(.subheadline).foregroundStyle(.secondary)
                    if generator.isRunning {
                        Text(generator.phaseTitle).font(.headline)
                        ProgressView(value: generator.progress)
                        Text(generator.status).font(.footnote).foregroundStyle(.secondary)
                        Button("暂停当前任务", action: onPause)
                    } else {
                        Text(hasUnfinished ? "有尚未完成的制作任务" : hasManuscript ? "已有阅读稿，可另做新版本" : "尚无阅读稿")
                            .font(.headline)
                    }
                }
                Section("本次操作") {
                    ForEach(choices, id: \.self) { choice in
                        Button { selection = choice } label: {
                            HStack {
                                Text(choice.title).foregroundStyle(.primary)
                                Spacer()
                                Image(systemName: mode == choice ? "checkmark.circle.fill" : "circle")
                            }
                        }.disabled(generator.isRunning)
                    }
                    Text(mode.explanation).font(.footnote).foregroundStyle(.secondary)
                }
                Section {
                    Label(ReaderJobKind.bilingual.billingNote, systemImage: "creditcard").labelStyle(.titleAndIcon)
                    Text("全文翻译后自动核对，正文保留英中对照；核对结果另存。核对现有稿可从独立的“核对结果”入口操作。")
                        .font(.footnote).foregroundStyle(.secondary)
                    if !hasPDF { Text("需要原 PDF 才能制作对照稿。").foregroundStyle(.secondary) }
                }
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 10) {
                    Button { onStart(mode) } label: { Text(mode.actionTitle).fontWeight(.semibold).frame(maxWidth: .infinity) }
                        .buttonStyle(.borderedProminent).controlSize(.large).accessibilityIdentifier("generation.start")
                        .disabled(generator.isRunning || !hasPDF)
                    Button(role: .cancel, action: onCancel) { Text("关闭").frame(maxWidth: .infinity) }.controlSize(.large)
                }.padding(.horizontal, 22).padding(.vertical, 12).background(.bar)
            }
            .navigationTitle("制作中文对照稿").navigationBarTitleDisplayMode(.inline)
        }.presentationDetents([.medium, .large]).presentationDragIndicator(.visible).accessibilityIdentifier("generation.confirmation.sheet")
    }
}


extension LibraryExperienceStore {
    nonisolated static func color(_ flag: String?) -> Color {
        switch flag { case "red": return .red; case "orange": return .orange; case "yellow": return .yellow
        case "green": return .green; case "blue": return .blue; case "purple": return .purple; default: return .gray }
    }
}

/// Native buttons keep their long-press, drag and swipe arbitration. A press
/// changes only the backing surface, leaving text and the row geometry fixed.
struct LibraryRowPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.background {
            RoundedRectangle(cornerRadius: 10).fill(ReaderPalette.wash)
                .opacity(configuration.isPressed ? 1 : 0)
                .allowsHitTesting(false)
        }
    }
}

struct LibraryPaperRow: View {
    let paper: LibraryPaper
    let cache: PaperCacheInfo?
    var isOpening = false
    var isDownloading = false
    var downloadProgress: Double?
    var experience = PaperExperience()
    var inReading = false
    var downloadError: String?
    var retry: (() -> Void)?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiate
    private var authorYear: String {
        let names = paper.authors.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let last = names.map { $0.split(separator: " ").last.map(String.init) ?? $0 }
        let short: String
        switch last.count { case 0: short = ""; case 1: short = last[0]; case 2: short = last[0] + " & " + last[1]; default: short = last[0] + " 等" }
        return [short, paper.year].filter { !$0.isEmpty }.joined(separator: " · ")
    }
    private var source: String {
        let short = [authorYear, paper.journal].filter { !$0.isEmpty }
        return short.joined(separator: " · ")
    }
    private var progress: Double {
        experience.readState == .done ? 1 : min(1, max(0, experience.progress))
    }
    private var percent: String { "\(Int((progress * 100).rounded()))%" }
    private var hasProgress: Bool { experience.readState != .unread || progress > 0 }
    @ViewBuilder private var progressMark: some View {
        if experience.readState == .done {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(ReaderPalette.ink)
                .accessibilityLabel("已读完")
        } else if hasProgress {
            HStack(spacing: 5) {
                ZStack {
                    Circle().stroke(ReaderPalette.ink.opacity(0.17), lineWidth: 2.5)
                    Circle().trim(from: 0, to: progress)
                        .stroke(ReaderPalette.ink, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }.frame(width: 14, height: 14).accessibilityHidden(true)
                Text(progress > 0 ? percent : "在读").monospacedDigit()
            }.font(.caption.weight(.semibold)).foregroundStyle(ReaderPalette.ink)
                .fixedSize().accessibilityLabel(experience.statusText)
        }
    }
    @ViewBuilder private var marks: some View {
        if let flag = experience.flag {
            let name = LibraryExperienceStore.flags.first { $0.key == flag }?.name ?? ""
            Image(systemName: "flag.fill").foregroundStyle(LibraryExperienceStore.color(flag))
                .accessibilityLabel(name + "旗标")
            if differentiate { Text(name).foregroundStyle(.secondary).accessibilityHidden(true) }
        }
        if let rating = experience.rating, rating > 0 {
            Text(String(repeating: "★", count: min(3, rating))).foregroundStyle(ReaderPalette.ochre)
                .fixedSize().accessibilityLabel("等级 \(rating)")
        }
    }
    @ViewBuilder private var metadata: some View {
        if !source.isEmpty || hasProgress || experience.flag != nil || experience.rating != nil || !inReading || isDownloading || isOpening {
            let layout = dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 5)) :
                AnyLayout(HStackLayout(alignment: .center, spacing: 8))
            layout {
                if !source.isEmpty {
                    Text(source).font(.caption.weight(.medium)).foregroundStyle(ReaderPalette.secondary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack(spacing: 7) {
                    marks
                    progressMark
                    if !inReading && !paper.hasManuscript && paper.pdf != nil {
                        Text("PDF").font(.caption2.weight(.semibold)).foregroundStyle(ReaderPalette.secondary)
                            .fixedSize().accessibilityLabel("只有 PDF")
                    }
                    if !inReading || isDownloading || isOpening { downloadMark }
                }.font(.caption)
            }
        }
    }

    var body: some View {
        let original = paper.title.paperDisplayTitle
        let translation = paper.titleZH.paperDisplayTitle
        let translatedFirst = (inReading || original.isEmpty) && !translation.isEmpty
        VStack(alignment: .leading, spacing: 6) {
            metadata
            Text(translatedFirst ? translation : original).font(.body.weight(.semibold)).foregroundStyle(.primary)
                .lineLimit(inReading && !dynamicTypeSize.isAccessibilitySize ? 3 : nil)
                .fixedSize(horizontal: false, vertical: true)
            if !original.isEmpty, !translation.isEmpty, translation != original {
                Text(translatedFirst ? original : translation).font(.subheadline).foregroundStyle(ReaderPalette.secondary)
                    .lineLimit(inReading && !dynamicTypeSize.isAccessibilitySize ? 2 : nil)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !inReading && !paper.hasManuscript && paper.pdf == nil {
                Label("没有全文", systemImage: "doc.badge.ellipsis")
                    .font(.caption).foregroundStyle(ReaderPalette.secondary)
            }
            if let downloadError {
                Text(downloadError).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                if let retry { Button("重试", action: retry).font(.caption) }
            }
        }
        .padding(.vertical, 6).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        // A plain Button otherwise tests only rendered text and symbols. Include
        // the label's full laid-out rectangle, including whitespace on iPad.
        .contentShape(.interaction, Rectangle())
        .accessibilityElement(children: .combine)
    }
    @ViewBuilder private var downloadMark: some View {
        if isDownloading {
            if let progress = downloadProgress, progress > 0 {
                ProgressView(value: progress).progressViewStyle(.circular).controlSize(.mini)
                    .accessibilityLabel("下载").accessibilityValue("\(Int(progress * 100))%")
            } else { ProgressView().controlSize(.mini).accessibilityLabel("下载") }
        } else if isOpening {
            ProgressView().controlSize(.mini).accessibilityLabel("正在打开")
        } else if (cache?.bytes ?? 0) > 0 || (paper.isLocal && (paper.pdf != nil || paper.latestMarkdown != nil)) {
            Image(systemName: "arrow.down.circle.fill").foregroundStyle(.secondary).accessibilityLabel("已下载")
        }
    }
}

/// UIKit menus otherwise render SF Symbols with a uniform template tint.
/// Keep the system SF Symbol and semantic flag color in its original rendering mode.
private func libraryFlagUIImage(_ key: String) -> UIImage? {
    UIImage(systemName: "circle.fill")?.withTintColor(UIColor(LibraryExperienceStore.color(key)), renderingMode: .alwaysOriginal)
}

struct LibraryFilterButton: View {
    let filter: MobileLibraryFilter
    let open: () -> Void
    var body: some View {
        Button("筛选与排序", systemImage: filter.active ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle", action: open)
            .accessibilityValue(filter.active ? "已选 \(filter.count) 项" : "未筛选")
            .accessibilityIdentifier("library.filter.open")
    }
}

/// Presentation is owned by the list, not a transient menu or toolbar button.
/// Each change updates the underlying result immediately and keeps this sheet open.
struct LibraryFilterPanel: View {
    private typealias Field = MobileLibraryFilter.Field
    private typealias Mode = MobileLibraryFilter.Mode
    private typealias Source = MobileLibraryFilter.Source
    @EnvironmentObject private var experience: LibraryExperienceStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @Binding var filter: MobileLibraryFilter
    let papers: [LibraryPaper]
    let count: Int
    let scope: String
    let inCollection: Bool
    @State private var field: Field? = .type
    @State private var query = ""
    @State private var index: Source.Index?
    @State private var detent = PresentationDetent.large
    @FocusState private var searching: Bool
    private let sorts = [("year_desc", "年份新到旧"), ("year_asc", "年份旧到新"), ("title", "题名")]
    private var source: Source { Source(papers: papers, records: experience.records) }

    var body: some View {
        let source = self.source
        let data = index?.source == source ? index : nil
        NavigationStack {
            VStack(spacing: 0) {
                if typeSize.isAccessibilitySize {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            groupMode
                            selectionSummary
                            ScrollView(.horizontal) {
                                HStack { fields(data) }.padding(.horizontal)
                            }
                            Divider()
                            options(data)
                        }
                    }.scrollDismissesKeyboard(.immediately)
                } else {
                    groupMode
                    Divider()
                    HStack(spacing: 0) {
                        ScrollView {
                            VStack(spacing: 3) { fields(data) }.padding(8)
                        }
                        .frame(width: 116)
                        .background(ReaderPalette.paper)
                        Divider()
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                options(data)
                            }
                        }
                        .id(field)
                        .scrollDismissesKeyboard(.interactively)
                        .frame(maxWidth: .infinity)
                    }
                    selectionSummary
                }
            }
            .navigationTitle("筛选与排序").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("重置") { filter.clear(); query = ""; searching = false }
                        .disabled(filter == .init() && query.isEmpty)
                        .accessibilityIdentifier("library.filter.reset")
                }
                ToolbarItem(placement: .principal) {
                    Text("共 \(count) 篇").font(.headline).monospacedDigit()
                        .accessibilityLabel("\(scope)，共 \(count) 篇")
                        .accessibilityIdentifier("library.filter.count")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.accessibilityIdentifier("library.filter.done")
                }
            }
        }
        .task(id: source) {
            guard index?.source != source, let next = await source.index(), !Task.isCancelled else { return }
            index = next
        }
        .presentationDragIndicator(.visible)
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium, .large], selection: $detent)
        .onChange(of: typeSize) { _, size in if size.isAccessibilitySize { detent = .large } }
        .onChange(of: searching) { _, value in if value { detent = .large } }
    }

    private var groupMode: some View {
        modePicker("不同条件组", selection: $filter.groups, id: "groups")
            .padding(.horizontal).padding(.vertical, 10)
    }

    private func modePicker(_ label: String, selection: Binding<Mode>, id: String) -> some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            Text(label).font(.subheadline.weight(.medium)).fixedSize(horizontal: false, vertical: true)
            Picker(label, selection: selection) {
                Text("全部").tag(Mode.all)
                Text("任一").tag(Mode.any)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("library.filter.mode." + id)
            .accessibilityHint("全部表示须同时满足，任一表示满足一项即可")
        }
    }

    @ViewBuilder private func fields(_ data: Source.Index?) -> some View {
        ForEach(Field.allCases) { item in
            if item == .read { Divider().padding(.vertical, 4) }
            if item.isGroup || item.isSingle || data?.fields[item]?.isEmpty == false || filter.selections[item] != nil {
                fieldButton(item, title: item.title)
            }
        }
        if !inCollection {
            Divider().padding(.vertical, 4)
            fieldButton(nil, title: "排序")
        }
    }

    private func fieldButton(_ item: Field?, title: String) -> some View {
        let selected = field == item
        let n = item.flatMap { filter.selections[$0]?.count } ?? 0
        return Button {
            guard field != item else { return }
            query = ""; searching = false; field = item
        } label: {
            HStack(spacing: 3) {
                Text(title).font(.subheadline.weight(selected ? .semibold : .regular))
                    .fixedSize(horizontal: false, vertical: true)
                if n > 0 { Text("\(n)").font(.caption2.bold()).foregroundStyle(ReaderPalette.ink) }
            }
            .foregroundStyle(selected ? ReaderPalette.ink : .primary)
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(selected ? ReaderPalette.wash : .clear, in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(n > 0 ? "已选 \(n) 项" : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("library.filter.group." + (item?.rawValue ?? "sort"))
    }

    @ViewBuilder private func options(_ data: Source.Index?) -> some View {
        if let field {
            if field.allowsMode {
                modePicker("组内", selection: Binding(get: { filter.mode(field) }, set: { filter.setMode($0, for: field) }), id: field.rawValue)
                    .padding(.horizontal, 12).padding(.vertical, 10)
            }
            if !field.isGroup || !field.allowsMode {
                Text(!field.isGroup ? "限定范围 · 始终生效" : field == .flags ? "须同时满足" : "可多选 · 符合任一")
                    .font(.caption).foregroundStyle(ReaderPalette.secondary).padding(12)
            }
            if let choices = data?.fields[field] {
                if choices.count > 8 {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("搜索" + field.title, text: $query)
                            .focused($searching).submitLabel(.search).autocorrectionDisabled()
                            .accessibilityIdentifier("library.filter.search")
                        if !query.isEmpty {
                            Button("清除搜索", systemImage: "xmark.circle.fill") { query = "" }
                                .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
                        }
                    }
                    .padding(.leading, 10).frame(minHeight: 44)
                    .background(ReaderPalette.paper, in: RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal, 10).padding(.bottom, 6)
                }
                let text = choices.count > 8 ? query.trimmingCharacters(in: .whitespacesAndNewlines) : ""
                let rows = text.isEmpty ? choices : choices.filter { $0.name.localizedStandardContains(text) || $0.id.localizedStandardContains(text) }
                if rows.isEmpty {
                    Text(text.isEmpty ? "暂无\(field.title)" : "没有匹配项").foregroundStyle(.secondary).padding()
                }
                ForEach(rows) { option in
                    let active = filter.selections[field]?.contains(option.id) == true
                    optionRow(option.name, id: field.rawValue + "." + option.id, count: option.count,
                              color: field == .flag ? LibraryExperienceStore.color(option.id) : nil, active: active) {
                        filter.toggle(option.id, in: field)
                    }
                }
            } else { ProgressView().frame(maxWidth: .infinity).padding() }
        } else {
            ForEach(sorts, id: \.0) { key, name in
                optionRow(name, id: "sort." + key, active: filter.sort == key) { filter.sort = key }
            }
        }
    }

    private func optionRow(_ title: String, id: String, count: Int? = nil, color: Color? = nil,
                           active: Bool, choose: @escaping () -> Void) -> some View {
        Button(action: choose) {
            HStack(spacing: 8) {
                Image(systemName: active ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(active ? ReaderPalette.ink : .secondary)
                if let color { Circle().fill(color).frame(width: 10, height: 10) }
                Text(title).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if let count { Text("\(count)").font(.caption).monospacedDigit().foregroundStyle(.secondary) }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(LibraryRowPressStyle())
        .accessibilityLabel(count.map { "\(title)（\($0)）" } ?? title)
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier("library.filter.option." + id)
    }

    @ViewBuilder private var selectionSummary: some View {
        if filter.active {
            Divider()
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(Field.allCases) { item in
                        ForEach((filter.selections[item] ?? []).sorted(), id: \.self) { value in
                            let label = item.name(value)
                            Button { filter.toggle(value, in: item) } label: {
                                HStack(spacing: 6) { Text(label); Image(systemName: "xmark") }
                                    .font(.subheadline.weight(.medium)).foregroundStyle(ReaderPalette.ink)
                                    .padding(.horizontal, 12).padding(.vertical, 8)
                                    .background(ReaderPalette.wash, in: Capsule())
                                    .frame(minHeight: 44).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("移除" + item.title + "，" + label)
                            .accessibilityIdentifier("library.filter.remove." + item.rawValue + "." + value)
                        }
                    }
                }.padding(.horizontal).padding(.vertical, 4)
            }
        }
    }
}

struct PaperFeatureInfo: Equatable {
    var hasDigest = false
    var hasOverview = false
    var isScanned = false
    var hasManuscript = false
}

@MainActor final class PaperFeatureIndex: ObservableObject {
    static let shared = PaperFeatureIndex()
    @Published private(set) var values: [String: PaperFeatureInfo] = [:]
    private let lane = FileWork()
    private var running = Set<String>()
    private var signatures: [String: String] = [:]
    func refresh(_ paper: LibraryPaper, directory: URL? = nil) async {
        guard !Task.isCancelled, running.insert(paper.id).inserted else { return }
        defer { running.remove(paper.id) }
        let root = directory ?? paper.directory
        let previous = values[paper.id], previousSignature = signatures[paper.id]
        let result = await lane.run { () -> (PaperFeatureInfo, String) in
            let localPDF = paper.pdf.map { root.appendingPathComponent("pdfs").appendingPathComponent($0.lastPathComponent) }
            let pdf = localPDF.flatMap { LibraryFiles.readableLocalFile($0) ? $0 : nil } ?? paper.pdf
            let localDigest = ReaderDigestService().folder(paper.id).appendingPathComponent("summary.json")
            func stamp(_ url: URL) -> String {
                let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                return url.path + ":" + String(values?.contentModificationDate?.timeIntervalSince1970 ?? 0) + ":" + String(values?.fileSize ?? 0)
            }
            let signature = [root, localDigest, root.appendingPathComponent("summary.json")].map(stamp).joined(separator: "|") + (pdf.map(stamp) ?? "")
            if let previous, signature == previousSignature { return (previous, signature) }
            var value = PaperFeatureInfo()
            let url = FileManager.default.fileExists(atPath: localDigest.path) ? localDigest : root.appendingPathComponent("summary.json")
            value.hasDigest = FileManager.default.fileExists(atPath: url.path)
            value.hasManuscript = paper.latestMarkdown != nil || ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).contains { $0.hasPrefix("bilingual") && $0.hasSuffix(".md") }
            if LibraryFiles.readableLocalFile(url), let data = try? Data(contentsOf: url),
               let summary = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                value.hasOverview = summary["overview"] as? [String: Any] != nil
            }
            if let pdf, LibraryFiles.readableLocalFile(pdf), let document = PDFDocument(url: pdf), document.pageCount > 0 {
                value.isScanned = !(0..<document.pageCount).contains { !(document.page(at: $0)?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            }
            return (value, signature)
        }
        signatures[paper.id] = result.1
        if values[paper.id] != result.0 { values[paper.id] = result.0 }
    }
}

/// One menu definition shared by every paper row and the reader's “这篇文献” submenu.
@MainActor enum PaperActionNodes {
    static func make(paper: LibraryPaper, listID: String? = nil, manuscript: URL? = nil,
                     library: LibraryStore, experience: LibraryExperienceStore,
                     requestGeneration: @escaping (ReaderJobKind, Bool) -> Void, share: @escaping (URL) -> Void,
                     reportError: @escaping (String) -> Void) -> [MenuNode] {
        let state = experience.state(for: paper.id)
        let feature = PaperFeatureIndex.shared.values[paper.id] ?? .init()
        let done = state.readState == .done
        func attempt(_ work: @escaping () async throws -> Void) {
            Task { do { try await work() } catch is CancellationError {} catch { reportError(error.localizedDescription) } }
        }
        let status: [MenuNode] = [
            .action(title: done ? "标为未读" : "标为读完", run: {
                if !done { UINotificationFeedbackGenerator().notificationOccurred(.success) }
                experience.mark(paper.id, done: !done)
            }),
            .submenu(title: "旗标", id: "paper.menu.flag." + paper.id, children:
                [.action(title: "无", on: state.flag == nil, run: { experience.setFlag(paper.id, flag: nil) })] +
                LibraryExperienceStore.flags.map { flag in
                    .action(title: flag.name, image: libraryFlagUIImage(flag.key), on: state.flag == flag.key,
                            run: { experience.setFlag(paper.id, flag: flag.key) })
                })
        ]
        var lists: [MenuNode] = [
            .submenu(title: "加入清单", id: "paper.menu.lists." + paper.id, children:
                experience.collections.filter { $0.id != listID }.map { list in
                    .action(title: list.name, on: experience.contains(paper.id, in: list.id),
                            run: { experience.toggle(paper.id, in: list.id) })
                })
        ]
        if let listID { lists.append(.action(title: "从这份清单移除", run: { experience.remove(paper.id, from: listID) })) }
        var generate: [MenuNode] = []
        let hasManuscript = paper.hasManuscript || feature.hasManuscript || manuscript != nil
        if paper.pdf != nil {
            generate.append(.action(title: hasManuscript ? "重新生成阅读稿…" : "生成阅读稿…", run: { requestGeneration(.bilingual, hasManuscript) }))
        }
        if paper.pdf != nil || paper.latestMarkdown != nil {
            generate.append(.action(title: feature.hasDigest ? "重新生成速读稿…" : "生成速读稿…", run: { requestGeneration(.summary, feature.hasDigest) }))
        }
        if feature.hasOverview { generate.append(.action(title: "重新生成概览…", run: { requestGeneration(.overview, true) })) }
        // 和阅读稿、速读稿同一个规则：没生成完是「生成」，生成完是「重新生成」
        if hasManuscript {
            let done = ReaderAudioPrebuild.isComplete(paper)
            generate.append(.action(title: done ? "重新生成朗读语音…" : "生成朗读语音…", run: { requestGeneration(.audio, done) }))
        }
        if feature.isScanned { generate.append(.action(title: "识别文字…", run: { requestGeneration(.ocr, false) })) }
        func copyCitation(_ kind: String) {
            attempt { UIPasteboard.general.string = try await PaperCitationExporter.text(paper, format: kind, directory: library.auxiliaryDirectory(for: paper)) }
        }
        var files: [MenuNode] = [
            .submenu(title: "复制引用", id: "paper.menu.cite." + paper.id, children: [
                .action(title: "APA", run: { copyCitation("apa") }), .action(title: "BibTeX", run: { copyCitation("bibtex") })
            ])
        ]
        if library.downloadProgress[paper.id] != nil {
            files.append(.action(title: "取消下载", run: { library.cancelDownload(paper.id) }))
        } else if (library.cacheInfo[paper.id]?.bytes ?? 0) > 0 && !paper.isLocal {
            files.append(.action(title: "移除下载", disabled: library.cacheInfo[paper.id]?.isProtected == true,
                                 run: { attempt { _ = try await library.removeDownload(paper.id) } }))
        } else if !paper.isLocal {
            files.append(.action(title: "下载", run: { attempt { _ = try await library.download(paper) } }))
        }
        if paper.pdf != nil {
            files.append(.action(title: "分享 PDF", run: { attempt { if let pdf = try await library.prepare(paper).pdf { share(pdf) } } }))
        }
        if let manuscript { files.append(.action(title: "分享阅读稿", run: { share(manuscript) })) }
        return [status, lists, generate, files].filter { !$0.isEmpty }.map { .section(children: $0) }
    }
}

/// The paper menu on library rows.
struct PaperActionMenu: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var experience: LibraryExperienceStore
    @ObservedObject private var features = PaperFeatureIndex.shared
    let paper: LibraryPaper
    var listID: String? = nil
    var manuscript: URL? = nil
    let requestGeneration: (ReaderJobKind, Bool) -> Void
    let share: (URL) -> Void
    let reportError: (String) -> Void
    var body: some View {
        MenuNodeList(nodes: PaperActionNodes.make(paper: paper, listID: listID, manuscript: manuscript, library: library,
            experience: experience, requestGeneration: requestGeneration, share: share, reportError: reportError))
    }
}

struct CollectionPickerSheet: View {
    @EnvironmentObject var experience: LibraryExperienceStore
    @Environment(\.dismiss) private var dismiss
    let paperID: String
    var listID: String? = nil
    var body: some View {
        NavigationStack {
            List(experience.collections.filter { $0.id != listID }) { list in
                Toggle(list.name, isOn: Binding(get: { experience.contains(paperID, in: list.id) }, set: { _ in experience.toggle(paperID, in: list.id) }))
            }
            .navigationTitle("加入清单").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }.presentationDetents([.medium, .large])
    }
}

