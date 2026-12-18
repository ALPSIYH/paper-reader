import SwiftUI
import UniformTypeIdentifiers
import UIKit

private enum LibraryDestination: Hashable { case reading, library, collections, research, search, collection(String) }
private struct LibraryReaderRoute: Identifiable {
    let paper: PreparedPaper
    let fromPlayback: Bool
    let source: String
    var id: String { paper.id }
}
private struct LibraryGenerationRequest: Identifiable {
    let id = UUID()
    let papers: [LibraryPaper]
    let kind: ReaderJobKind
    let fresh: Bool
    var title: String {
        let noun = kind == .summary ? "速读稿" : kind == .overview ? "概览" : kind == .ocr ? "文字" : kind == .audio ? "朗读语音" : "阅读稿"
        return (kind == .ocr ? "识别" : fresh ? "重新生成" : "生成") + noun
    }
}
private struct CollectionEditorRequest: Identifiable {
    let id = UUID()
    var collection: ReaderCollection?
    var saveTemporary = false
}
private struct LibraryShare: Identifiable { let id = UUID(); let url: URL }

/// Transient progress, playback and gesture updates must not rebuild the library.
/// Value comparisons share Swift collection storage on the normal unchanged path.
/// Keep this derived index local to the tab host, never persist or publish it.
@MainActor private final class LibraryBrowseIndex {
    struct Shelf {
        let papers: [LibraryPaper]
        let byID: [String: LibraryPaper]
        init(_ papers: [LibraryPaper]) {
            self.papers = papers
            byID = Dictionary(papers.lazy.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }
    }
    struct Catalog {
        let candidates: [LibraryPaper]
        let filtered: [LibraryPaper]
    }
    private struct Options: Equatable {
        let filter: MobileLibraryFilter
        let archivedOnly: Bool
        let locale = Locale.current
    }
    private var source: [LibraryPaper] = []
    private var states: [String: PaperExperience] = [:]
    private var archived = Set<String>()
    private var shelf = Shelf([])
    private var catalogCache: (Options, Catalog)?
    private var ordered: (sort: String, archived: Bool, locale: Locale, papers: [LibraryPaper])?

    func visible(_ papers: [LibraryPaper], records: [String: PaperExperience]) -> Shelf {
        let changed = source != papers
        guard changed || states != records else { return shelf }
        let excluded = Set(records.compactMap { $0.value.archived == true ? $0.key : nil })
        if changed || archived != excluded {
            source = papers
            archived = excluded
            shelf = Shelf(excluded.isEmpty ? papers : papers.filter { !excluded.contains($0.id) })
            catalogCache = nil
            ordered = nil
        } else if catalogCache?.0.filter.needsRecords == true {
            catalogCache = nil
        }
        states = records
        return shelf
    }

    func catalog(_ papers: [LibraryPaper], records: [String: PaperExperience],
                 filter: MobileLibraryFilter, archivedOnly: Bool) -> Catalog {
        let visible = visible(papers, records: records)
        let options = Options(filter: filter, archivedOnly: archivedOnly)
        if let (previous, cached) = catalogCache, previous == options { return cached }
        let candidates: [LibraryPaper]
        if let ordered, ordered.sort == filter.sort, ordered.archived == archivedOnly, ordered.locale == options.locale {
            candidates = ordered.papers
        } else {
            let base = archivedOnly ? papers.filter { archived.contains($0.id) } : visible.papers
            candidates = LibraryFacetFilter(sort: filter.sort).apply(base, records: [:])
            ordered = (filter.sort, archivedOnly, options.locale, candidates)
        }
        let result = Catalog(candidates: candidates, filtered: filter.matching(candidates, records: records))
        catalogCache = (options, result)
        return result
    }
}

/// The reader is injected so library navigation and its native zoom source remain a single owner.
struct LibraryHomeView<Reader: View>: View {
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var speech: SpeechPlayer
    @EnvironmentObject private var experience: LibraryExperienceStore
    @Environment(\.horizontalSizeClass) private var width
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @StateObject private var jobs = ReaderJobs.shared
    @StateObject private var research = MobileResearchStore()
    @ObservedObject private var syncState = MobileSyncController.shared
    @State private var selection: LibraryDestination = .reading
    @State private var previousTab: LibraryDestination = .reading
    @State private var collectionPath: [String] = []
    @State private var query = ""
    @State private var searchPage: LibrarySearch.TitleQuery.Page?
    @State private var keyboardVisible = false
    @State private var tabBarIdle: Task<Void, Never>?
    @State private var browseIndex = LibraryBrowseIndex()
    @State private var filter = MobileLibraryFilter()
    @State private var collectionFilters: [String: MobileLibraryFilter] = [:]
    @State private var showSettings = false
    @State private var firstSettingsPage: SettingsPage?
    @State private var showFolder = false
    @State private var showImport = false
    @State private var showJobs = false
    @State private var archiving: LibraryPaper?
    @State private var archivedOnly = false
    @State private var filterTarget: LibraryDestination?
    @State private var collectionPicker: LibraryPaper?
    @State private var editor: CollectionEditorRequest?
    @State private var deletion: ReaderCollection?
    @State private var cleanTemporary = false
    @State private var generation: LibraryGenerationRequest?
    @State private var generationEstimate: String?
    @State private var share: LibraryShare?
    @State private var route: LibraryReaderRoute?
    @State private var importNotice: String?
    @State private var pendingNotification: String?
    @State private var dismissingReader = false
    @State private var intent = LibraryOpenIntent()
    @State private var openTicket = UUID()
    @State private var error: String?
    @Namespace private var zoom
    let readerContent: (PreparedPaper, Bool) -> Reader

    private var shelf: LibraryBrowseIndex.Shelf { browseIndex.visible(library.availablePapers, records: experience.records) }
    private var papers: [LibraryPaper] { shelf.papers }
    private var ordinary: [ReaderCollection] {
        experience.collections.filter { $0.id != MobileIntelligence.deskPlanID && ($0.isTemporary || research.item($0.id).kind == .list) }
    }
    private var currentCollectionID: String? {
        switch selection {
        case .collection(let id): return id
        case .collections: return collectionPath.last
        default: return nil
        }
    }
    private var context: String { "\(selection)/\(collectionPath.joined(separator: "/"))" }
    private var covered: Bool { filterTarget != nil || showSettings || showFolder || showImport || showJobs || collectionPicker != nil || editor != nil || deletion != nil || cleanTemporary || generation != nil || share != nil || route != nil }
    private var pendingJobs: [ReaderJob] { jobs.jobs.filter { $0.state != .done && $0.state != .cancelled } }
    private var connected: Bool { library.authorizationExpired ? !papers.isEmpty : library.libraryURL != nil || !papers.isEmpty }
    private var presentedLibrary: some View {
        Group {
            if library.isRestoring && !connected { ProgressView("正在载入书库…") }
            else if !connected {
                ContentUnavailableView {
                    Label("还没有连接书库", systemImage: "books.vertical")
                } actions: {
                    Button(library.authorizationExpired ? "重新连接…" : "连接书库…") { showFolder = true }
                        .buttonStyle(.borderedProminent)
                    Button("导入 PDF", systemImage: "doc.badge.plus") { showImport = true }
                }
            } else { tabs }
        }
        .environmentObject(research)
        .fileImporter(isPresented: $showFolder, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { Task { do { try await library.selectLibrary(url); selection = .reading } catch { self.error = error.localizedDescription } } }
            else if case .failure(let failure) = result { error = failure.localizedDescription }
        }
        .fileImporter(isPresented: $showImport, allowedContentTypes: [.pdf], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result {
                Task {
                    let imported: LibraryImportResult
                    do { imported = try await library.importFiles(urls) }
                    catch { self.error = error.localizedDescription; return }
                    experience.add(imported.added.map(\.id), to: ReaderCollection.temporaryID)
                    if let existing = imported.existing.first {
                        open(existing, importNotice: imported.existing.map { $0.title.paperDisplayTitle }.joined(separator: "\n"))
                    } else {
                        selection = .collections; collectionPath = [ReaderCollection.temporaryID]
                    }
                }
            } else if case .failure(let failure) = result { error = failure.localizedDescription }
        }
        .sheet(isPresented: $showSettings, onDismiss: { firstSettingsPage = nil }) { SettingsScreen(initialPage: firstSettingsPage) }
        .confirmationDialog("归档并从清单中移除？", isPresented: Binding(get: { archiving != nil }, set: { if !$0 { archiving = nil } }), titleVisibility: .visible, presenting: archiving) { paper in
            Button("归档", role: .destructive) { experience.archive(paper.id, true) }
        } message: { _ in Text("保留原文件和笔记。恢复文献不会恢复原来的清单归属。") }
        .sheet(isPresented: $showJobs) { LibraryJobsSheet() }
        .sheet(item: $collectionPicker) { paper in CollectionPickerSheet(paperID: paper.id, listID: currentCollectionID) }
        .sheet(item: $editor) { request in
            LibraryCollectionEditor(request: request) { list in
                if request.saveTemporary {
                    if width == .regular { selection = .collection(list.id) } else { selection = .collections; collectionPath = [list.id] }
                }
            }
        }
        .sheet(item: $share) { ReaderShareSheet(url: $0.url) }
        .fullScreenCover(item: $route, onDismiss: {
            importNotice = nil
            library.setReading(nil)
            dismissingReader = false
            openNotificationIfPossible()
        }) { target in
            readerContent(target.paper, target.fromPlayback)
                .environmentObject(research)
                .modifier(MobileReadingSession(paper: target.id))
                .navigationTransition(.zoom(sourceID: transitionSource(target), in: zoom))
                .alert("已加入过", isPresented: Binding(get: { importNotice != nil }, set: { if !$0 { importNotice = nil } })) {
                    Button("好", role: .cancel) { importNotice = nil }
                } message: { Text(importNotice ?? "") }
        }
        .confirmationDialog(deletion.map { "删除「\($0.name)」？" } ?? "删除清单？", isPresented: Binding(
            get: { deletion != nil }, set: { if !$0 { deletion = nil } }), titleVisibility: .visible) {
            Button("删除清单", role: .destructive) {
                if let list = deletion {
                    experience.delete(list.id)
                    collectionPath.removeAll { $0 == list.id }
                    if selection == .collection(list.id) { selection = .collections }
                }
                deletion = nil
            }
        } message: { Text("只删清单，\(deletion?.items.count ?? 0) 篇文献和笔记保留。") }
        .confirmationDialog("清理临时文献？", isPresented: $cleanTemporary, titleVisibility: .visible) {
            Button("清理临时文献", role: .destructive) { experience.clearTemporary() }
        } message: { Text("从临时清单移除全部文献，文献文件、阅读进度和笔记保留。") }
        // 居中的标准提示框（和阅读页一致）；confirmationDialog 在 iPhone 上会变成挂在「更多操作」上的浮层
        .alert(generation?.title ?? "生成", isPresented: Binding(
            get: { generation != nil }, set: { if !$0 { generation = nil } })) {
            if let request = generation {
                Button(request.papers.count > 1 ? "\(request.title) · \(request.papers.count) 篇" : request.title) { enqueue(request); generation = nil }
            }
            Button("取消", role: .cancel) { generation = nil }
        } message: {
            Text(generationEstimate ?? generation.map { ReaderJobs.confirmation(kind: $0.kind, fresh: $0.fresh) } ?? "")
        }
    }
    private func updateGenerationEstimate() async {
        generationEstimate = nil
        guard let request = generation else { return }
        if request.kind == .audio && request.fresh {      // 重新生成：整篇重新计费，不用「已合成的不再付费」那句
            generationEstimate = "共 \(request.papers.count) 篇。" + ReaderJobs.confirmation(kind: .audio, fresh: true) + ReaderJobs.speechPriceNote(ReaderUnitPrices.load())
            return
        }
        do {
            let estimate = try await jobs.estimateBatchConfirmation(papers: request.papers, kind: request.kind)
            guard !Task.isCancelled, generation?.id == request.id else { return }
            generationEstimate = ReaderJobs.confirmation(kind: request.kind, fresh: request.fresh).replacingOccurrences(of: request.kind.billingNote, with: "") + estimate
        } catch {
            guard !Task.isCancelled, generation?.id == request.id else { return }
            generationEstimate = ReaderJobs.confirmation(kind: request.kind, fresh: request.fresh) + "\n费用没有估算：" + error.localizedDescription
        }
    }
    var body: some View {
        presentedLibrary
        .task(id: generation?.id) { await updateGenerationEstimate() }
        .alert("无法完成", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("好", role: .cancel) { error = nil }
        } message: { Text(error ?? "") }
        .task {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--connect-mac"), !showSettings,
               !MobileSyncController.shared.connected {
                firstSettingsPage = .connection
                showSettings = true
            }
            if ProcessInfo.processInfo.arguments.contains("--demo"), let demo = Bundle.main.url(forResource: "DemoLibrary", withExtension: nil) {
                do { try library.loadDemoLibrary(demo) } catch { self.error = error.localizedDescription }
                #if targetEnvironment(simulator)
                if Bundle.main.bundleIdentifier?.hasSuffix(".syncqa") == true {
                    await previewRoute()
                }
                #endif
            }
            #endif
            if let message = experience.error { error = message }
        }
        .task {
            await library.waitForStartup()
            guard !Task.isCancelled else { return }
            await library.refreshCacheInfo()
        }
        .onChange(of: experience.error) { _, message in if let message { error = message } }
        .onChange(of: jobs.error) { _, message in if let message { error = message } }
        .onChange(of: library.libraryURL) { _, _ in intent.invalidate() }
        .onChange(of: query) { _, _ in intent.invalidate() }
        .onChange(of: context) { _, _ in intent.invalidate() }
        .onChange(of: covered) { _, value in
            if value { intent.invalidate() }
            else { openNotificationIfPossible() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .readerOpenLinkedPaper)) { notification in
            guard let current = route, let id = notification.object as? String, id != current.id,
                  pendingNotification == nil, library.availablePapers.contains(where: { $0.id == id }) else { return }
            pendingNotification = id
            dismissingReader = true
            route = nil
        }
        .onChange(of: jobs.requestedPaperID) { _, value in
            guard let value else { return }
            pendingNotification = value; jobs.requestedPaperID = nil
            if route != nil { dismissingReader = true; route = nil } else { openNotificationIfPossible() }
        }
        .onChange(of: speech.hasFinished) { _, value in
            if value, let id = speech.activePaper?.id { experience.recordProgress(id, fraction: 1, completed: true) }
        }
        .sensoryFeedback(.error, trigger: library.downloadErrors) { old, new in new.contains { old[$0.key] != $0.value } }
    }
    #if DEBUG && targetEnvironment(simulator)
    // Explicit QA bundle only. Never generate paid content or modify a real catalog.
    private func previewRoute() async {
        let args = ProcessInfo.processInfo.arguments
        guard let first = papers.first(where: { $0.latestMarkdown != nil }), first.isLocal else { return }
        if args.contains("--seed-trail") {
            let ledger = DeskLedger.shared
            for offset in [6,4,3,1,0] {
                let day = Calendar.current.date(byAdding: .day, value: -offset, to: Date()) ?? Date()
                ledger.opened(first.id, at: day)
                ledger.record(id: first.id, start: day.addingTimeInterval(Double(-22 - offset * 8)), end: day)
            }
            experience.recordProgress(first.id, fraction: 0.37)
            if experience.readingPlan == nil { try? experience.plan(first.id) }
        }
        if args.contains("--show-paper") { open(first) }
        if args.contains("--show-research") { selection = .research }
        if args.contains("--show-catalog") { selection = .library }
        if args.contains("--show-services") { firstSettingsPage = .services; showSettings = true }
        if args.contains("--show-sync") { firstSettingsPage = .connection; showSettings = true }
    }
    #endif
    private var tabs: some View {
        TabView(selection: $selection) {
            Tab("阅读桌", systemImage: "sun.horizon", value: LibraryDestination.reading) { reading }
            Tab("文献库", systemImage: "books.vertical", value: LibraryDestination.library) { catalog }
            Tab("清单", systemImage: "list.bullet", value: LibraryDestination.collections) { collections }
            Tab("研究", systemImage: "square.grid.2x2", value: LibraryDestination.research) {
                NavigationStack { MobileResearchView(papers: papers, open: { open($0) }, model: research) }
            }
            if width == .regular {
                TabSection("我的清单") {
                    ForEach(ordinary) { list in
                        Tab(list.name, systemImage: "list.bullet", value: LibraryDestination.collection(list.id)) {
                            NavigationStack { collectionDetail(list.id) }
                        }
                    }
                }
            }
            Tab(value: LibraryDestination.search, role: .search) { search }
        }
        .tabViewStyle(.sidebarAdaptable)
        .tabBarMinimizeBehavior(.onScrollDown)
        .tabViewSearchActivation(.searchTabSelection)
        .tabViewBottomAccessory(isEnabled: speech.hasStarted && speech.activePaper != nil && !keyboardVisible) {
            SpeechMiniPlayer(speech: speech) { openPlayback() }
                .matchedTransitionSource(id: "playback", in: zoom)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            keyboardVisible = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            keyboardVisible = false
        }
        .task { try? research.load() }
        .onChange(of: syncState.report?.lastExchange) { _,_ in try? research.load() }
        .onChange(of: selection) { old, new in
            if new == .search { previousTab = old }
            if new == .collections { try? research.load() }
            showTabBar()
        }
        .onDisappear { tabBarIdle?.cancel() }
        .onChange(of: collectionPath) { _, new in if new.isEmpty { showTabBar() } }
    }
    /// The system only brings a minimized tab bar back on an upward scroll or a tap; this does it from code.
    private func showTabBar() {
        tabBarIdle?.cancel()
        TabBarReveal.show()
    }
    /// Brings the tab bar back once a list has been still for three seconds.
    private func tabBarScrollChanged(_ phase: ScrollPhase) {
        tabBarIdle?.cancel()
        guard phase == .idle else { return }
        tabBarIdle = Task {
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { showTabBar() }
        }
    }
    private var reading: some View {
        NavigationStack {
            List {
                reconnect
                if !pendingJobs.isEmpty {
                    Button { showJobs = true } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack { if jobs.activeCount > 0 { ProgressView() }; Text("处理中 \(jobs.activeCount) 篇 · 排队 \(jobs.waitingCount) 篇") }
                            if let failure = pendingJobs.first(where: { $0.state == .failed }) { Text(failure.error ?? failure.stage).font(.caption).foregroundStyle(.red) }
                        }
                    }
                }
                MobileReadingDesk(papers: shelf.papers, map: shelf.byID, row: { row($0, reading: true) }, open: { open($0) }, browse: { selection = .library })
            }
            .accessibilityIdentifier("library.list.inReading")
            .onScrollPhaseChange { _, phase in tabBarScrollChanged(phase) }
            .refreshable { await library.refresh(); MobileSyncController.shared.requestRefresh() }
            .scrollContentBackground(.hidden)
            .background(ReaderPalette.paper)
            .listSectionSpacing(12)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("阅读桌")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("设置", systemImage: "gearshape") { showSettings = true } }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button("任务", systemImage: "checklist") { showJobs = true }
                    Button("导入 PDF", systemImage: "plus") { showImport = true }
                }
            }
        }
    }
    private func filterPresented(for destination: LibraryDestination) -> Binding<Bool> {
        Binding(get: { filterTarget == destination }, set: { show in
            if show { filterTarget = destination }
            else if filterTarget == destination { filterTarget = nil }
        })
    }
    private var catalog: some View {
        let catalog = browseIndex.catalog(library.availablePapers, records: experience.records, filter: filter,
                                          archivedOnly: archivedOnly)
        let filtered = catalog.filtered
        return NavigationStack {
            List { reconnect; ForEach(filtered) { paper in row(paper) } }
                .scrollContentBackground(.hidden)
                .background(ReaderPalette.paper)
                .accessibilityIdentifier("library.list.catalog")
                .onScrollPhaseChange { _, phase in tabBarScrollChanged(phase) }
                .overlay { if filtered.isEmpty && !library.isLoading { emptyResults(active: filter.active) { filter.clear() } } }
                .navigationTitle(archivedOnly ? "已归档" : "文献库")
                .navigationSubtitle(library.isLoading ? "正在清点…" : filter.subtitle(count: filtered.count))
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(archivedOnly ? "返回文献库" : "查看已归档", systemImage: archivedOnly ? "archivebox.fill" : "archivebox") {
                            archivedOnly.toggle()
                        }.accessibilityIdentifier("library.archive")
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        LibraryFilterButton(filter: filter) { filterTarget = .library }
                    }
                }
                .sheet(isPresented: filterPresented(for: .library)) {
                    LibraryFilterPanel(filter: $filter, papers: catalog.candidates, count: filtered.count,
                                       scope: archivedOnly ? "已归档" : "文献库", inCollection: false)
                }
                .refreshable { await library.refresh(); MobileSyncController.shared.requestRefresh() }
        }
    }
    private var collections: some View {
        NavigationStack(path: $collectionPath) {
            List {
                reconnect
                ForEach(ordinary) { list in
                    NavigationLink(value: list.id) {
                        collectionLabel(list)
                    }
                    .contextMenu { collectionMenu(list) }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        if !voiceOverEnabled, !list.isTemporary { Button("删除清单…", role: .destructive) { deletion = list } }
                    }
                    .accessibilityAction(named: list.isTemporary ? "存成清单…" : "清单改名…") { editor = .init(collection: list, saveTemporary: list.isTemporary) }
                    .accessibilityActions {
                        if list.isTemporary {
                            Button("清理临时文献…") { cleanTemporary = true }
                        }
                    }
                    .accessibilityRepresentation { collectionAccessibilityRow(list) }
                }
            }
            .scrollContentBackground(.hidden)
            .background(ReaderPalette.paper)
            .accessibilityIdentifier("library.list.collections")
            .onScrollPhaseChange { _, phase in tabBarScrollChanged(phase) }
            .refreshable { await library.refresh(); MobileSyncController.shared.requestRefresh() }
            .navigationTitle("清单")
            .toolbar { ToolbarItem(placement: .topBarTrailing) {
                Menu("添加", systemImage: "plus") {
                    Button("新建清单…", systemImage: "text.badge.plus") { editor = .init() }
                    Button("加入 PDF…", systemImage: "doc.badge.plus") { showImport = true }
                }
            } }
            .navigationDestination(for: String.self) { collectionDetail($0) }
        }
    }
    @ViewBuilder private func collectionDetail(_ id: String) -> some View {
        if let list = experience.collection(id) {
            let byID = shelf.byID
            LibraryCollectionDetail(list: list, papers: list.items.compactMap { byID[$0] },
                filter: Binding(get: { collectionFilters[id] ?? .init() }, set: { collectionFilters[id] = $0 }),
                showFilters: filterPresented(for: .collection(id)),
                row: { paper in row(paper, listID: id) }, menu: { collectionMenu(list) },
                generate: { kind, targets, fresh in generation = .init(papers: targets, kind: kind, fresh: fresh) })
                .onScrollPhaseChange { _, phase in tabBarScrollChanged(phase) }
        } else { ContentUnavailableView("没有文献", systemImage: "doc") }
    }
    private var search: some View {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let request = LibrarySearch.TitleQuery(text: text, scope: .catalog, papers: papers)
        let found = searchPage?.request == request ? searchPage?.matches : nil
        return NavigationStack {
            List {
                if text.isEmpty && !experience.recentSearches.isEmpty {
                    Section {
                        ForEach(experience.recentSearches, id: \.self) { value in
                            Button { query = value } label: {
                                Label { Text(value).foregroundStyle(.primary) } icon: { Image(systemName: "clock.arrow.circlepath") }
                                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            }
                        }
                    } header: {
                        HStack { Text("最近搜索"); Spacer(); Button("清除") { experience.clearSearches() } }
                    }
                } else { ForEach(found ?? []) { paper in row(paper) } }
            }
            .scrollContentBackground(.hidden)
            .background(ReaderPalette.paper)
            .accessibilityIdentifier("library.list.search")
            .onScrollPhaseChange { _, phase in tabBarScrollChanged(phase) }
            .overlay {
                if !text.isEmpty {
                    if found == nil { ProgressView() }
                    else if found?.isEmpty == true { ContentUnavailableView.search(text: text) }
                }
            }
            .task(id: request) {
                guard !text.isEmpty else { searchPage = nil; return }
                guard searchPage?.request != request, let page = await request.search(), !Task.isCancelled else { return }
                searchPage = page
            }
            .refreshable { await library.refresh(); MobileSyncController.shared.requestRefresh() }
            .navigationTitle("搜索")
            .searchable(text: $query, prompt: "题名、作者或期刊")
            .onSubmit(of: .search) { experience.rememberSearch(query) }
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("取消") { selection = previousTab } } }
        }
    }
    @ViewBuilder private var reconnect: some View {
        if library.authorizationExpired { Button("重新连接…") { showFolder = true } }
    }
    private func emptyResults(active: Bool, clear: @escaping () -> Void) -> some View {
        ContentUnavailableView { Label("没有文献", systemImage: "doc") } actions: { if active { Button("清除筛选", action: clear) } }
    }
    private func row(_ paper: LibraryPaper, listID: String? = nil, reading: Bool = false) -> some View {
        Button { open(paper) } label: {
            paperLabel(paper, reading: reading)
        }
        .buttonStyle(LibraryRowPressStyle())
        .accessibilityIdentifier("library.paper." + paper.id)
        .matchedTransitionSource(id: context + "/" + paper.id, in: zoom)
        .contextMenu {
            if let plan = experience.readingPlan, plan.items.contains(paper.id), reading {
                Button("移到待读最前", systemImage: "arrow.up.to.line") { experience.move(paper.id, in: plan.id, by: -plan.items.count) }
                Button("移到待读最后", systemImage: "arrow.down.to.line") { experience.move(paper.id, in: plan.id, by: plan.items.count) }
            }
            Menu("等级", systemImage: "star") {
                ForEach(1...3, id: \.self) { n in Button(String(repeating: "★", count: n)) { experience.setRating(paper.id, n) } }
                Button("清除等级") { experience.setRating(paper.id, nil) }
            }
            if experience.state(for: paper.id).archived == true {
                Button("恢复文献", systemImage: "tray.and.arrow.up") { experience.archive(paper.id, false) }
            } else {
                Button("归档", systemImage: "archivebox") { archiving = paper }
            }
            Button(experience.readingPlan?.items.contains(paper.id) == true ? "移出待读" : "加入待读", systemImage: "bookmark") {
                do { try experience.plan(paper.id) } catch { self.error = error.localizedDescription }
            }
            PaperActionMenu(paper: paper, listID: listID, requestGeneration: { kind, fresh in
                generation = .init(papers: [paper], kind: kind, fresh: fresh)
            }, share: { share = .init(url: $0) }, reportError: { error = $0 })
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            if !voiceOverEnabled {
                Button(experience.state(for: paper.id).readState == .done ? "标为未读" : "标为读完", systemImage: "checkmark") { toggleRead(paper) }.tint(.accentColor)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if !voiceOverEnabled {
                Button("加入清单", systemImage: "text.badge.plus") { collectionPicker = paper }.tint(ReaderPalette.ink)
                if let listID { Button("移除", systemImage: "minus.circle", role: .destructive) { experience.remove(paper.id, from: listID) }.accessibilityLabel("从这份清单移除") }
            }
        }
        .accessibilityActions {
            if let listID {
                if !(collectionFilters[listID]?.active ?? false) {
                    Button("上移") { experience.move(paper.id, in: listID, by: -1) }
                    Button("下移") { experience.move(paper.id, in: listID, by: 1) }
                }
            }
        }
        .sensoryFeedback(.success, trigger: experience.state(for: paper.id).readState == .done) { _, new in new }
        .accessibilityRepresentation { paperAccessibilityRow(paper, listID: listID, reading: reading) }
        .task(id: jobs.completedOutputs[paper.id]) { await PaperFeatureIndex.shared.refresh(paper, directory: library.auxiliaryDirectory(for: paper)) }
    }
    private func paperLabel(_ paper: LibraryPaper, reading: Bool) -> some View {
        LibraryPaperRow(paper: paper, cache: library.cacheInfo[paper.id],
            isOpening: intent.mayOpen(paper.id, context: context, covered: covered),
            isDownloading: library.downloadProgress[paper.id] != nil, downloadProgress: library.downloadProgress[paper.id],
            experience: experience.state(for: paper.id), inReading: reading,
            downloadError: library.downloadErrors[paper.id], retry: { open(paper) })
    }
    private func paperAccessibilityButton(_ paper: LibraryPaper, reading: Bool) -> some View {
        Button { open(paper) } label: { paperLabel(paper, reading: reading) }
            .buttonStyle(.plain)
            .accessibilityIdentifier("library.paper." + paper.id)
    }
    @ViewBuilder private func paperAccessibilityReorder(_ paper: LibraryPaper, listID: String?, reading: Bool) -> some View {
        if let listID, !(collectionFilters[listID]?.active ?? false) {
            paperAccessibilityButton(paper, reading: reading)
                .accessibilityAction(named: "上移") { experience.move(paper.id, in: listID, by: -1) }
                .accessibilityAction(named: "下移") { experience.move(paper.id, in: listID, by: 1) }
        } else {
            paperAccessibilityButton(paper, reading: reading)
        }
    }
    @ViewBuilder private func paperAccessibilityRow(_ paper: LibraryPaper, listID: String?, reading: Bool) -> some View {
        let actions = paperAccessibilityReorder(paper, listID: listID, reading: reading)
            .accessibilityAction(named: experience.state(for: paper.id).readState == .done ? "标为未读" : "标为读完") { toggleRead(paper) }
            .accessibilityAction(named: "加入清单") { collectionPicker = paper }
        if let listID {
            actions.accessibilityAction(named: "从这份清单移除") { experience.remove(paper.id, from: listID) }
        } else {
            actions
        }
    }
    private func collectionLabel(_ list: ReaderCollection) -> some View {
        HStack(spacing: 12) {
            Image(systemName: list.isTemporary ? "tray" : "list.bullet")
                .font(.body.weight(.medium)).foregroundStyle(ReaderPalette.ink)
                .frame(width: 36, height: 40).background(ReaderPalette.wash, in: RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                if !list.group.isEmpty {
                    Text(list.group).font(.caption.weight(.medium)).foregroundStyle(ReaderPalette.ink)
                }
                Text(list.title).font(.body.weight(.medium)).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Text("\(list.items.count)").font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
                .accessibilityLabel("\(list.items.count) 篇").fixedSize()
        }.padding(.vertical, 5)
    }
    @ViewBuilder private func collectionAccessibilityRow(_ list: ReaderCollection) -> some View {
        let actions = NavigationLink(value: list.id) { collectionLabel(list) }
            .accessibilityAction(named: list.isTemporary ? "存成清单…" : "清单改名…") { editor = .init(collection: list, saveTemporary: list.isTemporary) }
        if list.isTemporary {
            actions.accessibilityAction(named: "清理临时文献…") { cleanTemporary = true }
        } else {
            actions.accessibilityAction(named: "删除清单…") { deletion = list }
        }
    }
    private func toggleRead(_ paper: LibraryPaper) {
        experience.mark(paper.id, done: experience.state(for: paper.id).readState != .done)
    }
    @ViewBuilder private func collectionMenu(_ list: ReaderCollection) -> some View {
        if list.isTemporary {
            Button("存成清单…") { editor = .init(collection: list, saveTemporary: true) }
            Button("清理临时文献…", role: .destructive) { cleanTemporary = true }
        } else {
            Button("清单改名…") { editor = .init(collection: list) }
            Button("删除清单…", role: .destructive) { deletion = list }
        }
    }
    private func transitionSource(_ target: LibraryReaderRoute) -> String {
        speech.hasStarted && speech.activePaper?.id == target.id ? "playback" : target.source
    }
    private func open(_ paper: LibraryPaper, importNotice notice: String? = nil, fromNotification: Bool = false) {
        if library.downloadProgress[paper.id] != nil && notice == nil && !fromNotification,
           intent.mayOpen(paper.id, context: context, covered: covered) {
            library.cancelDownload(paper.id); intent.invalidate(); return
        }
        let source = context + "/" + paper.id
        // A -> B -> A can otherwise let the first A finish over the second one.
        let ticket = UUID()
        openTicket = ticket
        intent.request(paper.id, context: context)
        if selection == .search { experience.rememberSearch(query) }
        Task {
            defer { if ticket == openTicket { intent.invalidate() } }
            do {
                let sync = MobileSyncController.shared
                let started = ContinuousClock.now
                if !paper.isLocal { sync.requestRefresh() }
                let prepared = try await library.download(paper)
                guard ticket == openTicket, intent.mayOpen(paper.id, context: context, covered: covered) else { return }
                if !paper.isLocal { await sync.waitForProgress(since: started) }
                guard ticket == openTicket, intent.mayOpen(paper.id, context: context, covered: covered) else { return }
                if speech.activePaper?.id != nil && speech.activePaper?.id != paper.id { speech.stop(); library.setListening(nil) }
                experience.markOpened(paper.id); library.setReading(paper.id)
                importNotice = notice
                route = .init(paper: prepared, fromPlayback: false, source: source)
            } catch is CancellationError {} catch { /* The row owns a persistent retryable download error. */ }
        }
    }
    private func openPlayback() {
        guard let paper = speech.activePaper else { return }
        library.setReading(paper.id); route = .init(paper: paper, fromPlayback: true, source: "playback")
    }
    private func openNotificationIfPossible() {
        // The binding becomes nil before the cover finishes dismissing. Wait for onDismiss
        // so the old reading session cannot clear the new paper or interrupt the zoom.
        guard !covered, !dismissingReader, let id = pendingNotification else { return }
        pendingNotification = nil
        guard let paper = library.availablePapers.first(where: { $0.id == id }) ?? jobs.jobs.last(where: { $0.paperID == id })?.paper else {
            error = "没有找到这篇文献"; return
        }
        open(paper, fromNotification: true)
    }
    private func enqueue(_ request: LibraryGenerationRequest) {
        Task {
            for paper in request.papers {
                do {
                    let prepared = try await library.prepare(paper)
                    _ = try await jobs.enqueue(paper: prepared, kind: request.kind, fresh: request.fresh)
                } catch { self.error = error.localizedDescription }
            }
        }
    }
}

private struct LibraryCollectionDetail<Row: View, MenuContent: View>: View {
    @EnvironmentObject private var experience: LibraryExperienceStore
    @EnvironmentObject private var library: LibraryStore
    let list: ReaderCollection
    let papers: [LibraryPaper]
    @Binding var filter: MobileLibraryFilter
    @Binding var showFilters: Bool
    let row: (LibraryPaper) -> Row
    let menu: () -> MenuContent
    let generate: (ReaderJobKind, [LibraryPaper], Bool) -> Void      // 第三个：重新生成
    @ObservedObject private var features = PaperFeatureIndex.shared
    @State private var headerVisible = true
    // 和电脑版一样：批量生成只算还没有的篇；生成状态还没查到的先不算
    private var noDraft: [LibraryPaper] { papers.filter { p in p.pdf != nil && !p.hasManuscript && features.values[p.id].map { !$0.hasManuscript } == true } }
    private var noDigest: [LibraryPaper] { papers.filter { features.values[$0.id].map { !$0.hasDigest } == true } }
    private var noOverview: [LibraryPaper] { papers.filter { features.values[$0.id].map { $0.hasDigest && !$0.hasOverview } == true } }
    // 有阅读稿、整篇语音还没按现在的设置生成过的篇
    private var noAudio: [LibraryPaper] { papers.filter { $0.latestMarkdown != nil && !ReaderAudioPrebuild.isComplete($0) } }
    private var filtered: [LibraryPaper] { filter.matching(papers, records: experience.records) }
    private func movePapers(from offsets: IndexSet, to destination: Int) {
        let visible = filtered.map(\.id)
        if let ids = LibraryReorder.movingVisible(
            items: list.items, visible: visible, from: offsets, to: destination, filtering: filter.active
        ) {
            experience.reorder(list.id, ids: ids)
        }
    }
    var body: some View {
        let filtered = self.filtered
        List {
            Section {
                ForEach(filtered) { paper in row(paper) }
                    .onMove(perform: filter.active ? nil : movePapers)
            } header: {
                VStack(alignment: .leading, spacing: 5) {
                    if !list.group.isEmpty { Text(list.group).font(.subheadline).foregroundStyle(.secondary) }
                    Text(list.title).font(.title.bold()).foregroundStyle(Color.primary).fixedSize(horizontal: false, vertical: true)
                    if !list.english.isEmpty { Text(list.english).font(.title3).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                    Text(filter.subtitle(count: filtered.count)).font(.subheadline).foregroundStyle(.secondary)
                    if let b = library.batchDownload, b.listID == list.id {
                        HStack(spacing: 8) {
                            ProgressView(value: Double(b.done), total: Double(max(b.total, 1))).frame(maxWidth: 160)
                            Text("正在下载 \(b.done)/\(b.total)").font(.subheadline).foregroundStyle(.secondary)
                            Button("取消") { library.cancelBatchDownload() }.font(.subheadline)
                        }
                    } else if let notice = library.batchDownloadNotice, notice.listID == list.id {
                        HStack(spacing: 8) {
                            Text(notice.text).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            Button("知道了") { library.clearBatchDownloadNotice() }.font(.subheadline)
                        }
                    }
                }
                .textCase(nil)
                .onGeometryChange(for: Bool.self) { proxy in proxy.frame(in: .scrollView).maxY > 0 } action: { headerVisible = $0 }
            }
        }
        .scrollContentBackground(.hidden)
        .background(ReaderPalette.paper)
        .accessibilityIdentifier("library.list.collection." + list.id)
        .overlay {
            if filtered.isEmpty {
                ContentUnavailableView { Label("没有文献", systemImage: "doc") } actions: { if filter.active { Button("清除筛选") { filter.clear() } } }
            }
        }
        .refreshable { await library.refresh(); MobileSyncController.shared.requestRefresh() }
        // 屏幕外的行还没查过生成状态：进清单时整份查一遍（只看本机文件，不走网络）
        .task(id: papers.map(\.id)) {
            for paper in papers {
                guard !Task.isCancelled else { return }
                await PaperFeatureIndex.shared.refresh(paper, directory: library.auxiliaryDirectory(for: paper))
            }
        }
        .navigationTitle(headerVisible ? "" : list.name).navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showFilters) {
            LibraryFilterPanel(filter: $filter, papers: papers, count: filtered.count, scope: list.name, inCollection: true)
        }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                LibraryFilterButton(filter: filter) { showFilters = true }
                Menu("更多操作", systemImage: "ellipsis") {
                    menu(); Divider()
                    Button("生成阅读稿 · \(noDraft.count) 篇…") { generate(.bilingual, noDraft, false) }.disabled(noDraft.isEmpty)
                    Button("生成速读稿 · \(noDigest.count) 篇…") { generate(.summary, noDigest, false) }.disabled(noDigest.isEmpty)
                    Button("生成概览 · \(noOverview.count) 篇…") { generate(.overview, noOverview, false) }.disabled(noOverview.isEmpty)
                    Button("生成朗读语音 · \(noAudio.count) 篇…") { generate(.audio, noAudio, false) }.disabled(noAudio.isEmpty)
                    Divider()
                    if let b = library.batchDownload {
                        Button("取消下载（\(b.done)/\(b.total)）", role: .destructive) { library.cancelBatchDownload() }
                            .disabled(b.listID != list.id)
                    } else {
                        let missing = papers.filter(library.needsDownload).count
                        Button(missing == 0 ? "全部已下载" : "全部下载 · \(missing) 篇", systemImage: "arrow.down.circle") {
                            library.downloadAll(papers, listID: list.id)
                        }.disabled(missing == 0)
                    }
                }
            }
        }
    }
}

private struct LibraryCollectionEditor: View {
    @EnvironmentObject private var experience: LibraryExperienceStore
    @Environment(\.dismiss) private var dismiss
    let request: CollectionEditorRequest
    let saved: (ReaderCollection) -> Void
    @State private var group = ""
    @State private var title = ""
    @State private var english = ""
    @State private var error: String?
    var body: some View {
        NavigationStack {
            Form {
                TextField("分组（可不填）", text: $group)
                TextField("名称", text: $title)
                TextField("英文名（可不填）", text: $english)
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle(request.saveTemporary ? "存成清单" : request.collection == nil ? "新建清单" : "清单改名")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("存储") {
                        do {
                            let result: ReaderCollection
                            if request.saveTemporary { result = try experience.saveTemporary(group: group, title: title, english: english) }
                            else if let list = request.collection {
                                try experience.rename(list.id, group: group, title: title, english: english)
                                result = experience.collection(list.id) ?? list
                            } else { result = try experience.create(group: group, title: title, english: english) }
                            saved(result); dismiss()
                        } catch { self.error = error.localizedDescription }
                    }.disabled(ReaderCollection.clean(title).isEmpty)
                }
            }
        }
        .onAppear {
            guard let list = request.collection, !request.saveTemporary else { return }
            group = list.group; title = list.title; english = list.english
        }
    }
}

private struct LibraryJobsSheet: View {
    @StateObject private var jobs = ReaderJobs.shared
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List(jobs.jobs.filter { $0.state != .done && $0.state != .cancelled }) { job in
                VStack(alignment: .leading, spacing: 8) {
                    Text(job.title.paperDisplayTitle).font(.headline).fixedSize(horizontal: false, vertical: true)
                    Text(job.stage).font(.subheadline).foregroundStyle(.secondary)
                    if job.state == .running { ProgressView(value: job.progress) }
                    // 按钮要有自己的样式：列表行里的默认按钮会让整行变成点击区，点哪里都触发（行里有两个按钮时两个都触发）
                    HStack(spacing: 12) {
                        if let error = job.error { Text(error).foregroundStyle(.red).frame(maxWidth: .infinity, alignment: .leading) } else { Spacer(minLength: 0) }
                        if job.error != nil { Button("重试") { jobs.retry(job.id) }.buttonStyle(.bordered) }
                        if job.state == .queued || job.state == .running || job.state == .paused {
                            Button("取消", role: .destructive) { jobs.cancel(job.id) }.buttonStyle(.bordered)
                        }
                    }
                }
            }
            .navigationTitle("处理中").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消排队", role: .destructive) { jobs.cancelWaiting() }.disabled(jobs.waitingCount == 0) }
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
        }
    }
}

/// Expands a minimized tab bar the way a tap on it does, so the system plays its own expand transition.
/// UIKit has no "expand" call. While minimized, the bar hides its full row of tabs and shows one small round
/// button for the current tab; this sends that button a tap. When the bar is not minimized nothing happens.
@MainActor enum TabBarReveal {
    static func show() {
        guard let bar = controller()?.tabBar, bar.window != nil else { return }
        var controls: [UIControl] = []
        var fullRowHidden = false
        collect(bar, hidden: false, into: &controls, fullRowHidden: &fullRowHidden)
        guard fullRowHidden else { return }
        let leading = controls.filter { $0.bounds.width <= 60 && $0.convert($0.bounds, to: bar).midX < bar.bounds.midX }
        guard leading.count == 1, let button = leading.first else { return }
        button.sendActions(for: .touchUpInside)
        button.sendActions(for: .primaryActionTriggered)
    }
    /// Gathers the visible controls and notes whether the full row of tabs (a wide view holding several controls) is hidden.
    private static func collect(_ view: UIView, hidden: Bool, into controls: inout [UIControl], fullRowHidden: inout Bool) {
        let hidden = hidden || view.isHidden || view.alpha < 0.01
        if view.isHidden, view.bounds.width > 200 { fullRowHidden = true }
        if !hidden, let control = view as? UIControl { controls.append(control) }
        for child in view.subviews { collect(child, hidden: hidden, into: &controls, fullRowHidden: &fullRowHidden) }
    }
    private static func controller() -> UITabBarController? {
        for scene in UIApplication.shared.connectedScenes {
            guard let scene = scene as? UIWindowScene else { continue }
            for window in scene.windows { if let found = find(window.rootViewController) { return found } }
        }
        return nil
    }
    private static func find(_ controller: UIViewController?) -> UITabBarController? {
        guard let controller else { return nil }
        if let bar = controller as? UITabBarController { return bar }
        for child in controller.children { if let found = find(child) { return found } }
        return find(controller.presentedViewController)
    }
}
