import SwiftUI
import PDFKit
import UIKit

struct ReaderScreen: View {
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var speech: SpeechPlayer
    @EnvironmentObject private var experience: LibraryExperienceStore
    @EnvironmentObject private var research: MobileResearchStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.dynamicTypeSize) private var dynamicType
    @State var prepared: PreparedPaper
    let fromPlayback: Bool
    @StateObject private var bridge = ReaderBridge()
    @StateObject private var configuration = SpeechConfigurationController()
    @ObservedObject private var workspace = ReaderWorkspace.shared
    @ObservedObject private var jobs = ReaderJobs.shared
    @State private var markdown: URL?
    @State private var digestURL: URL?
    @State private var mode = "text"
    @State private var page = 0
    @State private var didLoad = false
    @State private var restoredPlayback = false
    @State private var restoringSyncedLocation = false
    @State private var openingMode: String?
    @State private var didBindModel = false
    @State private var openingPosition = ReaderPosition()
    @State private var resumeConsumed = false
    @State private var webGeneration = 0
    @State private var menuActions = ReaderMenuActions()
    @State private var reloadRestore: (key: String, block: Int, offset: Double)?
    @State private var resumeTicket: ReaderResumeTicket?
    @State private var chromeHidden = false
    @State private var panel = false
    @State private var panelInColumn = false
    @State private var panelTab = "meta"
    @State private var detent: PresentationDetent = .medium
    @State private var settings = false
    @State private var message: String?
    @State private var share: ReaderShareItem?
    @State private var editor: ReaderEditorRequest?
    @State private var media: ReaderMedia?
    @State private var footnote: ReaderMedia?
    @State private var showNumbers = false
    @State private var generation: ReaderGenerationRequest?
    @State private var pendingManuscript: URL?
    #if canImport(ReaderCore)
    @State private var incomingShared: PreparedPaper?
    #endif
    @State private var speechFailure: String?
    @State private var readerVisible = false
    @State private var askContext: ReaderAskContext?
    @State private var scanState: Bool?
    @State private var markingSelection = false
    @State private var savingTranslation = false
    @State private var manualSpeechAt: Date?
    @State private var completionFeedback = 0
    @State private var fontFeedback = 0
    @AppStorage("reader.fontSize") private var fontSize = 17.0
    @AppStorage("reader.fontInitialized") private var fontInitialized = false
    @AppStorage("cjkFont") private var font = "serif"
    @AppStorage("reader.displayLanguage") private var displayLanguage = "all"

    private var reading: Bool { speech.panelVisible && speech.paperID == prepared.id }
    private var generator: ReadingGenerator { jobs.generator(for: prepared.id) }
    private var language: String { speech.settings(for: prepared.id).language }
    private var voice: String { speech.settings(for: prepared.id).voice }
    private var currentJob: ReaderJob? {
        let kind: ReaderJobKind = mode == "digest" ? .summary : .bilingual
        let last = jobs.jobs.last { $0.paperID == prepared.id && ($0.kind == kind || $0.kind == .ocr) }
        return last?.state == .done ? nil : last
    }
    private var numberCount: Int {
        generator.reviewItems.filter { $0.status != "resolved" && ["numeric", "number"].contains($0.kind) }.count
    }
    private var resumeLabel: String {
        if openingPosition.view == "pdf" { return "上次读到 PDF 第 \(openingPosition.pdfPage + 1) 页" }
        return openingPosition.latestProgress > 0 ? "上次读到 \(Int(openingPosition.latestProgress * 100))%" : "上次读到的地方"
    }
    private var resumeEligible: Bool {
        !fromPlayback && (openingPosition.view == "pdf" ? openingPosition.pdfPage > 0 : openingPosition.block > 2)
    }
    private var resumeAvailable: Bool {
        !reading && resumeEligible && !resumeConsumed && mode == "text"
    }
    private var showFollow: Bool {
        reading && speech.hasStarted && !speech.hasFinished &&
            (mode != "text" || (bridge.followDetached && !bridge.narrationVisible))
    }
    private var canShowCapsule: Bool {
        !panel && !bridge.isFinding && bridge.selection == nil && !chromeHidden && editor == nil
    }
    private var usesNativePhoneInspector: Bool { UIDevice.current.userInterfaceIdiom == .phone }

    private var readerLayout: some View {
        GeometryReader { geometry in
            let inspector = geometry.size.width > geometry.size.height || geometry.size.width >= 700
            let compactControls = geometry.size.width < 390 || dynamicType.isAccessibilitySize
            navigation(compactControls: compactControls, inspector: inspector, size: geometry.size)
                .environment(\.horizontalSizeClass, inspector ? .regular : .compact)
                .onChange(of: inspector, initial: true) { _, wide in panelInColumn = wide }
        }
    }

    private var readerLifecycle: some View {
        readerLayout.task { await open() }
        .onChange(of: mode) { _, new in
            bridge.capturePosition(prepared.id)
            bridge.setActiveView(new)
            if openingMode != new { experience.setView(prepared.id, view: new) }
            openingMode = nil
            restoreChrome()
            if reading && speech.hasStarted && new == "text" { bridge.highlight(speech.currentIndex, follow: !bridge.followDetached) }
            bridge.setRegenerationAction(label: new == "text" && markdown != nil ? "重新生成阅读稿…" : new == "digest" && digestURL != nil ? "重新生成速读稿…" : nil)
        }
        .onChange(of: bridge.model) { _, _ in
            // UI-EVENT-AUDIT BEGIN
            auditMenuEvent("model-change")
            // UI-EVENT-AUDIT END
            bindModel() }
        .onChange(of: bridge.isReady) { _, ready in
            // UI-EVENT-AUDIT BEGIN
            auditMenuEvent("ready-change", values: ["ready": ready])
            // UI-EVENT-AUDIT END
            if ready { restoreAfterLoad() } }
    }

    private var speechLifecycle: some View {
        readerLifecycle.onChange(of: speech.currentIndex) { _, index in
            guard reading, speech.hasStarted else { return }
            bridge.highlight(index, follow: true)
        }
        .onChange(of: speech.hasStarted) { _, started in
            if started && reading { bridge.highlight(speech.currentIndex, follow: !bridge.followDetached); restoreChrome() }
        }
        .onChange(of: speech.panelVisible) { _, visible in
            if !visible { bridge.highlight(-1, follow: false); applyPendingManuscript(); restoreChrome() }
        }
        .onChange(of: speech.hasFinished) { _, finished in
            if finished { applyPendingManuscript() }
        }
        .onChange(of: speech.failureRevision) { _, _ in
            guard reading else { return }; restoreChrome()
            if readerVisible, scenePhase == .active, let manualSpeechAt, Date().timeIntervalSince(manualSpeechAt) < 20 { speechFailure = speech.error }
            manualSpeechAt = nil
        }
        .onChange(of: configuration.error) { _, error in message = error }
    }

    private var workspaceLifecycle: some View {
        speechLifecycle.onReceive(jobs.$jobs) { snapshot in
            // UI-EVENT-AUDIT BEGIN
            auditMenuEvent("jobs-received", values: ["count": snapshot.count])
            // UI-EVENT-AUDIT END
            updateGenerationFooters(snapshot) }
        #if canImport(ReaderCore)
        .onReceive(NotificationCenter.default.publisher(for: .mobileSharedReadingReceived)) { event in
            guard let copy = event.object as? PreparedPaper, copy.id == prepared.id else { return }
            incomingShared = copy
            applySharedWhenIdle()
        }
        .onChange(of: canApplyShared) { _, ready in if ready { applySharedWhenIdle() } }
        #endif
        .onChange(of: jobs.completedOutputs[prepared.id]) { _, url in if let url { receivedManuscript(url) } }
        .onChange(of: jobs.jobs.filter { $0.paperID == prepared.id && $0.state == .done }.count) { _, _ in
            Task { do {
                if jobs.jobs.contains(where: { $0.paperID == prepared.id && $0.kind == .ocr && $0.state == .done }) { scanState = false }
                try await workspace.reloadDigest(prepared); try await updateDigest()
            } catch { message = error.localizedDescription } }
        }
        .onChange(of: workspace.notes) { _, _ in Task { await updateHighlights() }; updateTranslationSaveState() }
        .onChange(of: workspace.savingNoteKeys) { _, _ in updateTranslationSaveState() }
        .onReceive(workspace.$translation) { translation in
            // UI-EVENT-AUDIT BEGIN
            auditMenuEvent("translation-received", values: ["present": translation != nil, "hasResult": translation?.text != nil])
            // UI-EVENT-AUDIT END
            if let translation {
                bridge.showTranslation(block: translation.anchor.block, source: translation.source, result: translation.text, error: translation.error,
                    saved: workspace.noteIsSaved(text: translation.text ?? "", anchor: translation.anchor),
                    pending: translation.text == nil || workspace.noteIsSaving(text: translation.text ?? "", anchor: translation.anchor))
            }
        }
    }

    private var appearanceLifecycle: some View {
        workspaceLifecycle.onChange(of: fontSize) { old, new in bridge.resize(new); fontFeedback = new > old ? fontFeedback + 1 : fontFeedback - 1 }
        .onChange(of: font) { _, value in bridge.setFont(value) }
        .onChange(of: panel) { _, shown in bridge.setPanelPresented(shown); restoreChrome() }
        .onChange(of: voiceOver) { _, enabled in if enabled { restoreChrome() } }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { manualSpeechAt = nil; speechFailure = nil }
        }
        .onAppear { readerVisible = true; jobs.visiblePaperID = prepared.id; library.setReading(prepared.id) }
        .onDisappear {
            bridge.cancelSelectionChromeRestore()
            readerVisible = false; manualSpeechAt = nil; speechFailure = nil
            configuration.cancel()
            bridge.capturePosition(prepared.id)
            UserDefaults.standard.set(bridge.followDetached, forKey: "reader.followDetached." + ReaderDigest.sha256(prepared.id))
            speech.readerClosed()
            jobs.visiblePaperID = nil
            library.setReading(nil)
        }
    }

    var body: some View {
        appearanceLifecycle.sensoryFeedback(.selection, trigger: mode)
        .sensoryFeedback(.selection, trigger: displayLanguage)
        .sensoryFeedback(.success, trigger: completionFeedback)
        .sensoryFeedback(.increase, trigger: fontFeedback) { old, new in new > old }
        .sensoryFeedback(.decrease, trigger: fontFeedback) { old, new in new < old }
        .sensoryFeedback(.start, trigger: reading) { _, new in new }
        .sensoryFeedback(.stop, trigger: reading) { _, new in !new }
        .sensoryFeedback(.error, trigger: speech.failureRevision)
        .onChange(of: bridge.error) { _, error in message = error }
        .accessibilityAction(.magicTap) { if reading { manualPlayback() } }
        .accessibilityAction(.escape) { if panel { panel = false } else { close() } }
    }

    private func navigation(compactControls: Bool, inspector: Bool, size: CGSize) -> some View {
        NavigationStack {
            documentSurface(inspector: inspector, size: size)
                .background(Color(uiColor: .systemBackground))
                .safeAreaBar(edge: .bottom) { capsule }
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { readerToolbar(compact: compactControls) }
                .toolbarVisibility(chromeHidden ? .hidden : .visible, for: .navigationBar)
                .toolbarVisibility(chromeHidden && !reading ? .hidden : .visible, for: .bottomBar)
                // A sheet can finish dismissing after rotation, using an old
                // binding. Only its current presentation may clear the panel.
                .inspector(isPresented: Binding(get: { !usesNativePhoneInspector && panelInColumn && panel },
                                               set: { if !$0 && panelInColumn && !usesNativePhoneInspector { panel = false } })) {
                    readerPanel.inspectorColumnWidth(min: 280, ideal: 340, max: 430)
                }
                .sheet(isPresented: Binding(get: { !panelInColumn && panel }, set: { if !$0 && !panelInColumn { panel = false } })) {
                    readerPanel
                        .presentationDetents([.medium, .large], selection: $detent)
                        .presentationDragIndicator(.visible)
                        .presentationContentInteraction(.scrolls)
                        .presentationBackgroundInteraction(.enabled(upThrough: .medium))
                        .background { ReaderPanelFrameReporter(bridge: bridge) }
                }
                .sheet(isPresented: Binding(get: { !panel && settings }, set: { settings = $0 })) { SettingsScreen(initialPage: .usage) }
                .sheet(item: $share) { ReaderShareSheet(url: $0.url) }
                .sheet(item: Binding(get: { panel ? nil : editor }, set: { editor = $0 })) { request in
                    ReaderTextEditor(request: request) { text in try await saveEditor(request, text: text) }
                }
                .sheet(isPresented: $showNumbers) {
                    ReaderNumberReview(generator: generator, paper: prepared, manuscript: markdown,
                        openBlock: { text in Task {
                            if let block = await bridge.findParagraph(matching: text) { mode = "text"; bridge.go(block); bridge.detachFollow(); showNumbers = false }
                            else { message = "找不到对应的段落，请查看 PDF" }
                        } },
                        openPDF: { number in page = max(0, number - 1); mode = "pdf"; showNumbers = false },
                        updated: { receivedManuscript($0); bridge.numericNotice(count: numberCount) })
                }
                .fullScreenCover(item: $media) { ReaderMediaViewer(media: $0, paper: prepared) }
                .sheet(item: $footnote) { ReaderFootnoteView(media: $0) }
                .alert(generation?.title ?? "生成阅读稿", isPresented: Binding(get: { generation != nil }, set: { if !$0 { generation = nil } })) {
                    Button("取消", role: .cancel) { generation = nil }
                    Button(generation?.kind == .ocr ? "识别" : generation?.fresh == true ? "重新生成" : "生成") {
                        if let request = generation { enqueue(request) }; generation = nil
                    }
                } message: { Text(generation?.message ?? "") }
                .alert("朗读设置", isPresented: Binding(get: { configuration.confirmationCharacters != nil }, set: { if !$0 { configuration.cancel() } })) {
                    Button("取消", role: .cancel) { configuration.cancel() }
                    Button("继续") { configuration.confirm() }
                } message: { Text("需要重新合成约 \(configuration.confirmationCharacters ?? 0) 字。\(ReaderJobKind.audio.billingNote)") }
                .alert("朗读", isPresented: Binding(get: { !panel && speechFailure != nil }, set: { if !$0 { speechFailure = nil } })) {
                    Button("取消", role: .cancel) { speechFailure = nil }
                    if speechFailure?.contains("密钥") == true {
                        Button("设置 › 密钥与用量") { speechFailure = nil; settings = true }
                    } else { Button("重试") { speechFailure = nil; manualPlayback() } }
                } message: { Text(speechFailure ?? "") }
                .alert("提示", isPresented: Binding(get: { !panel && message != nil }, set: { if !$0 { message = nil } })) {
                    Button("关闭", role: .cancel) { message = nil }
                } message: { Text(message ?? "") }
                .alert("阅读页面已暂停", isPresented: Binding(get: { bridge.terminatedView != nil }, set: { if !$0 { bridge.terminatedView = nil } })) {
                    Button("重新载入") { reloadWebContent() }
                    Button("关闭", role: .cancel) { bridge.terminatedView = nil }
                } message: { Text("重新载入后回到上次阅读位置。") }
        }
        .background(ReaderPresentationGuard(blocked: panel || editor != nil || settings || message != nil || speechFailure != nil || generation != nil, report: reportDismissGestures))
        .interactiveDismissDisabled(panel || editor != nil || settings || message != nil || speechFailure != nil || generation != nil)
        .onChange(of: size) { _, _ in restoreChrome() }
    }

    @ViewBuilder private func documentSurface(inspector: Bool, size: CGSize) -> some View {
        if usesNativePhoneInspector {
            // Keep the same document host through rotation: all three reading
            // surfaces and their saved offsets stay mounted. UIKit's public
            // inspector column tiles on narrow phones; SwiftUI's overlays here.
            ReaderInspectorHost(isPresented: $panel, inspectorEnabled: inspector,
                                inspectorWidth: size.width < 700 ? 240 : 320,
                                minimumContentWidth: 320) {
                content.environmentObject(library).environmentObject(speech).environmentObject(experience)
            } inspector: {
                if inspector {
                    readerPanel.environmentObject(library).environmentObject(speech).environmentObject(experience)
                }
            }
        } else {
            GeometryReader { documentGeometry in
                content.frame(width: documentGeometry.size.width, height: documentGeometry.size.height)
            }
        }
    }

    private var content: some View {
        ZStack {
            Group {
                if let markdown {
                    MarkdownReader(file: markdown, paper: prepared, language: language, displayLanguage: displayLanguage,
                        size: fontSize, bridge: bridge, openPDF: { openPDF($0 + 1) }, viewKey: "text", isActive: mode == "text", font: font)
                        .id("text-\(webGeneration)")
                } else { emptyContent(kind: .bilingual) }
            }.opacity(mode == "text" ? 1 : 0).allowsHitTesting(mode == "text").accessibilityHidden(mode != "text")
            Group {
                if let pdf = prepared.pdf {
                    PDFReader(url: pdf, paperID: prepared.id, page: $page, loadError: { message = $0 }, bridge: bridge, isActive: mode == "pdf")
                } else { ContentUnavailableView("没有 PDF", systemImage: "doc") }
            }.opacity(mode == "pdf" ? 1 : 0).allowsHitTesting(mode == "pdf").accessibilityHidden(mode != "pdf")
            Group {
                if let digestURL {
                    MarkdownReader(file: digestURL, paper: prepared, language: "all", displayLanguage: "all", size: fontSize,
                        bridge: bridge, openPDF: { openPDF($0 + 1) }, viewKey: "digest", isActive: mode == "digest", font: font)
                        .id("digest-\(webGeneration)")
                } else { emptyContent(kind: .summary) }
            }.opacity(mode == "digest" ? 1 : 0).allowsHitTesting(mode == "digest").accessibilityHidden(mode != "digest")
            if mode == "text", markdown != nil, !bridge.isReady {
                loadingTitle
            }
        }
        .animation(reduceMotion ? nil : .smooth, value: mode)
    }

    // Match the manuscript's title order while WebKit loads the chapter and fonts.
    private var loadingTitle: some View {
        let paper = prepared.paper
        let title = paper.title.paperDisplayTitle
        let translation = paper.titleZH.paperDisplayTitle
        return ScrollView {
            VStack(alignment: .leading, spacing: 9) {
                if !paper.journal.isEmpty {
                    Text(paper.journal).textCase(.uppercase).tracking(0.55)
                        .font(.caption.weight(.semibold)).foregroundStyle(ReaderPalette.secondary)
                }
                Text(title).font(ReadingTypography.font(for: title, size: 27, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                if !translation.isEmpty, translation != title {
                    Text(translation).font(ReadingTypography.font(for: translation, size: 23, weight: .bold))
                        .foregroundStyle(ReaderPalette.ink)
                }
                Text([paper.authors, paper.year].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.subheadline).foregroundStyle(ReaderPalette.secondary).padding(.top, 5)
                if let error = bridge.error { Text(error).foregroundStyle(.secondary) }
                else { ProgressView().frame(maxWidth: .infinity).padding(.top, 24).accessibilityLabel("正在打开阅读稿") }
            }
            .padding(22).frame(maxWidth: 800, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(Color(uiColor: .systemBackground))
    }

    @ViewBuilder private func emptyContent(kind: ReaderJobKind) -> some View {
        if let job = currentJob, ![.cancelled, .done].contains(job.state) {
            VStack(spacing: 16) {
                if job.state == .failed {
                    ContentUnavailableView("生成失败", systemImage: "exclamationmark.triangle", description: Text(job.error ?? job.stage))
                    Button("重试") { jobs.retry(job.id) }
                } else {
                    Text(job.stage).font(.headline)
                    ProgressView(value: job.progress)
                    Button("取消", role: .cancel) { jobs.cancel(job.id) }
                }
            }.padding(24)
        } else {
            VStack(spacing: 16) {
                ContentUnavailableView(kind == .bilingual ? "没有阅读稿" : "没有速读稿", systemImage: "doc.text")
                Button(scanState == true ? "识别文字…" : kind.action + "…") {
                    requestGeneration(scanState == true ? .ocr : kind, fresh: false)
                }.buttonStyle(.borderedProminent).disabled(prepared.pdf == nil && markdown == nil)
            }
        }
    }

    @ToolbarContentBuilder private func readerToolbar(compact: Bool) -> some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button("关闭", systemImage: "xmark", action: close).labelStyle(.iconOnly).accessibilityIdentifier("reader.close")
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button(action: toggleReading) {
                Image(systemName: reading ? "speaker.wave.2.fill" : "speaker.wave.2")
                    .contentTransition(.symbolEffect(.replace))
            }.tint(reading ? ReaderPalette.ink : Color.primary)
                .accessibilityLabel(reading ? "结束朗读" : "朗读").accessibilityValue(reading ? "已开启" : "已关闭")
                .accessibilityIdentifier("reader.speech-toggle").disabled(!reading && (markdown == nil || bridge.model == nil || !bridge.isReady || mode == "digest"))
        }
        ToolbarItemGroup(placement: .bottomBar) {
            Button { panel = true } label: {
                Label("题录、目录、笔记与问 AI", systemImage: "list.bullet.rectangle")
                    .labelStyle(.iconOnly).frame(width: 44, height: 44).contentShape(Rectangle())
            }
                .accessibilityIdentifier("reader.panel")
                .accessibilityShowsLargeContentViewer()
        }
        ToolbarSpacer(.flexible, placement: .bottomBar)
        ToolbarItemGroup(placement: .bottomBar) {
            if reading {
                Button { manualSpeechAt = Date(); speech.previous(); restoreChrome() } label: {
                    Label("上一句", systemImage: "backward.end.fill")
                        .labelStyle(.iconOnly).font(.system(size: 17))
                        .frame(width: 44, height: 44)
                        .contentShape(.interaction, Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(.tint).disabled(!speech.hasStarted)
                .accessibilityIdentifier("speech.previous").accessibilityShowsLargeContentViewer()
                SpeechPlaybackButton(speech: speech, action: manualPlayback)
                    .buttonStyle(.plain).foregroundStyle(.tint).frame(width: 44, height: 44)
                Button { manualSpeechAt = Date(); speech.next(); restoreChrome() } label: {
                    Label("下一句", systemImage: "forward.end.fill")
                        .labelStyle(.iconOnly).font(.system(size: 17))
                        .frame(width: 44, height: 44)
                        .contentShape(.interaction, Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(.tint).disabled(!speech.hasStarted)
                .accessibilityIdentifier("speech.next").accessibilityShowsLargeContentViewer()
            } else {
                Picker("视图", selection: $mode) {
                    Text("文本").tag("text"); Text("PDF").tag("pdf"); Text("速读").tag("digest")
                }.pickerStyle(.segmented).accessibilityIdentifier("reader.view")
                    .frame(minWidth: 180).accessibilityShowsLargeContentViewer()
            }
        }
            .contentMarginsRemoved()
            .sharedBackgroundVisibility(reading ? .automatic : .hidden)
        ToolbarSpacer(.flexible, placement: .bottomBar)
        ToolbarItemGroup(placement: .bottomBar) { optionsMenu }
    }

    /// The bottom-right menu, kept apart from the reader's own redraws (see ReaderMenuButton).
    private var optionsMenu: some View {
        let actions = menuActions
        actions.setMode = { mode = $0 }
        actions.stepFont = { fontSize = min(32, max(12, fontSize + $0)) }
        actions.setFont = { font = $0 }
        actions.setDisplayLanguage = { displayLanguage = $0 }
        actions.find = { restoreChrome(); bridge.showFind() }
        actions.stepRate = { speech.rate = SpeechRateAdjustment.value(speech.rate, steps: $0) }
        actions.setVoice = { configuration.change(speech: speech, voice: $0) }
        actions.setLanguage = { configuration.change(speech: speech, language: $0) }
        actions.requestGeneration = { requestGeneration($0, fresh: $1) }
        actions.share = { share = ReaderShareItem(url: $0) }
        actions.reportError = { message = $0 }
        let language = speech.document?.language ?? "all"
        let changed = speech.voice != (UserDefaults.standard.string(forKey: "reader.voice") ?? "stella") ||
            language != (UserDefaults.standard.string(forKey: "reader.language") ?? "all")
        let paper = PaperActionNodes.make(paper: prepared.paper, manuscript: markdown, library: library, experience: experience,
            requestGeneration: { actions.requestGeneration($0, $1) }, share: { actions.share($0) },
            reportError: { actions.reportError($0) })
        return ReaderMenuButton(symbol: reading ? "slider.horizontal.3" : "ellipsis", label: reading ? "朗读选项" : "更多操作",
            id: reading ? "speech.options" : "reader.more", tint: reading && !changed ? .label : UIColor(ReaderPalette.ink),
            disabled: reading && configuration.working,
            nodes: ReaderMenuNodes.make(reading: reading, mode: mode, fontSize: Int(fontSize), font: font,
                displayLanguage: displayLanguage, rate: speech.rate, voice: speech.voice, language: language,
                bilingual: speech.document?.bilingual == true, actions: actions, paper: paper, audio: audioNode(actions)))
            .frame(width: 44, height: 44).padding(.horizontal, -3)
    }
    /// 朗读选项里的朗读语音：没生成完是「生成」，生成完是「重新生成」，在做的写进度
    private func audioNode(_ actions: ReaderMenuActions) -> MenuNode? {
        guard markdown != nil else { return nil }
        let done = ReaderAudioPrebuild.isComplete(prepared.paper)
        let name = (done ? "重新生成" : "生成") + "朗读语音"
        if let job = jobs.jobs.last(where: { $0.paperID == prepared.id && $0.kind == .audio && [.queued, .running, .paused].contains($0.state) }) {
            return .action(title: name + (job.state == .running ? "（正在生成 \(Int(job.progress * 100))%）" : "（排队中）"), disabled: true, id: "speech.audio", run: {})
        }
        return .action(title: name + "…", id: "speech.audio", run: { actions.requestGeneration(.audio, done) })
    }

    private var capsule: some View {
        ReaderReturnCapsule(paperID: prepared.id, ticket: resumeTicket,
            resumeAvailable: resumeAvailable, followAvailable: showFollow, spaceAvailable: canShowCapsule,
            resumeLabel: resumeLabel,
            resume: {
                if openingPosition.view == "pdf" { mode = "pdf" }
                resumeReadingPosition()
            }, follow: returnToSpeech, dismissResume: { resumeConsumed = true },
            audit: { reason, values in auditMenuEvent(reason, values: values) })
            .id(prepared.id)
    }

    private var readerPanel: some View {
        ReaderPanel(paper: prepared, bridge: bridge, workspace: workspace, speech: speech, reading: reading,
            loadingText: mode == "text" && markdown != nil && !bridge.isReady && bridge.error == nil,
            tab: $panelTab, askContext: $askContext, position: reading ? speech.positionLabel : "上次读到 \(Int(openingPosition.latestProgress * 100))%",
            close: { panel = false }, returnToPosition: { if reading { returnToSpeech() } else { resumeReadingPosition() } },
            play: manualPlayback, chapter: { block in bridge.go(block); bridge.detachFollow(); detent = .medium; restoreChrome() },
            jumpNote: { block in
                bridge.capturePosition(prepared.id); mode = "text"; bridge.setActiveView("text")
                bridge.go(block); bridge.detachFollow(); restoreChrome()
            },
            speak: { block in startAt(block: block) }, openPDF: { number in openPDF(number); detent = .medium },
            edit: { note in editor = .note(note) }, createNote: { Task { await makeNote() } },
            focus: { focused in detent = focused ? .large : .medium },
            failure: { message = $0 })
            .environmentObject(research)
            .sheet(item: Binding(get: { panel ? editor : nil }, set: { editor = $0 })) { request in
                ReaderTextEditor(request: request) { text in try await saveEditor(request, text: text) }
            }
            .sheet(isPresented: Binding(get: { panel && settings }, set: { settings = $0 })) { SettingsScreen(initialPage: .usage) }
            .alert("朗读", isPresented: Binding(get: { panel && speechFailure != nil }, set: { if !$0 { speechFailure = nil } })) {
                Button("取消", role: .cancel) { speechFailure = nil }
                if speechFailure?.contains("密钥") == true {
                    Button("设置 › 密钥与用量") { speechFailure = nil; settings = true }
                } else { Button("重试") { speechFailure = nil; manualPlayback() } }
            } message: { Text(speechFailure ?? "") }
            .alert("提示", isPresented: Binding(get: { panel && message != nil }, set: { if !$0 { message = nil } })) {
                Button("关闭", role: .cancel) { message = nil }
            } message: { Text(message ?? "") }
    }

    // UI-EVENT-AUDIT BEGIN
    private func auditMenuEvent(_ reason: String, values: [String: Any] = [:]) {
        #if DEBUG
        guard ProcessInfo.processInfo.arguments.contains("--ui-menu-timing-audit") else { return }
        var event = values
        event["mode"] = mode
        event["resumeConsumed"] = resumeConsumed
        event["resumeAvailable"] = resumeAvailable
        event["readerVisible"] = readerVisible
        bridge.auditUIEvent("menu:" + reason, values: event)
        #endif
    }
    // UI-EVENT-AUDIT END
    private func open() async {
        guard !didLoad else { return }; didLoad = true
        // UI-EVENT-AUDIT BEGIN
        auditMenuEvent("open-enter")
        // UI-EVENT-AUDIT END
        if !fontInitialized {
            fontSize = min(32, max(12, Double(UIFont.preferredFont(forTextStyle: .body).pointSize)))
            fontInitialized = true
        }
        let openingURL = ReaderManuscriptSelection.openingURL(prepared: prepared, activePaperID: speech.paperID, activeURL: speech.manuscriptURL)
        #if canImport(ReaderSync)
        await MobileSyncText.register(prepared.id, markdown: openingURL)
        guard !Task.isCancelled else { return }
        MobileSyncReadingLog.resolvePosition(prepared.id)
        #endif
        openingPosition = PositionStore.load(prepared.id)
        // K8-READY-AUDIT BEGIN
        #if DEBUG
        bridge.auditUIEvent("k8:opening-position", values: [
            "fromPlayback": fromPlayback, "savedView": openingPosition.view,
            "block": openingPosition.block, "offset": openingPosition.blockOffset,
            "modifiedAt": openingPosition.modifiedAt.timeIntervalSince1970,
            "speechBlock": openingPosition.speechBlock])
        #endif
        // K8-READY-AUDIT END
        markdown = openingURL
        mode = markdown == nil ? "pdf" : experience.state(for: prepared.id).lastView
        if !["text", "pdf", "digest"].contains(mode) { mode = "text" }
        #if canImport(ReaderSync)
        if MobileSyncReadingLog.linked(prepared.id) {
            // A missing local PDF must not cause an empty reader, or publish a
            // different preferred view to the Mac just because we opened it.
            if mode == "pdf", prepared.pdf == nil, markdown != nil { mode = "text" }
            if mode != "text" { openingMode = mode }
            restoringSyncedLocation = !fromPlayback && (mode == "pdf" ? openingPosition.pdfPage > 0 :
                mode == "text" && (openingPosition.block > 0 || openingPosition.blockOffset != 0))
        }
        #endif
        if fromPlayback || restoringSyncedLocation { page = openingPosition.pdfPage }
        bridge.setActiveView(mode)
        if fromPlayback || restoringSyncedLocation, mode == "pdf" {
            bridge.restorePDFLocation(page: openingPosition.pdfPage, offset: openingPosition.pdfOffset)
            if restoringSyncedLocation { restoredPlayback = true; resumeConsumed = true }
        }
        let completed = jobs.completedOutputs[prepared.id]
        let newest = completed.flatMap { ReaderManuscriptSelection.isNewer($0, than: prepared.latestMarkdown) ? $0 : nil } ?? prepared.latestMarkdown
        if let newest, ReaderManuscriptSelection.isNewer(newest, than: markdown) { receivedManuscript(newest) }
        bridge.onAction = handleAction
        bridge.onViewport = viewportChanged
        jobs.visiblePaperID = prepared.id
        library.setReading(prepared.id)
        do { try await workspace.open(prepared); try await updateDigest() } catch { message = error.localizedDescription }
        if let markdown { await generator.loadReview(paper: prepared, markdown: markdown); bridge.numericNotice(count: numberCount) }
        if let pdf = prepared.pdf, markdown == nil {
            do {
                if try await ReadingDocument.hasRecognizedInput(pdfURL: pdf) { scanState = false }
                else {
                    scanState = await Task.detached {
                        guard let document = PDFDocument(url: pdf), document.pageCount > 0 else { return false }
                        return (0..<min(3, document.pageCount)).reduce(0) { $0 + (document.page(at: $1)?.string?.count ?? 0) } < min(3, document.pageCount) * 50
                    }.value
                }
            } catch { scanState = true; message = error.localizedDescription }
        }
        bridge.setRegenerationAction(label: mode == "text" && markdown != nil ? "重新生成阅读稿…" : mode == "digest" && digestURL != nil ? "重新生成速读稿…" : nil)
        // The stable child owns expiry; temporary visibility never restarts this deadline.
        guard !Task.isCancelled else { return }
        if resumeEligible && !resumeConsumed {
            resumeTicket = ReaderResumeTicket(paperID: prepared.id)
            // UI-EVENT-AUDIT BEGIN
            auditMenuEvent("resume-timer-start")
            // UI-EVENT-AUDIT END
        }
    }

    private func bindModel() {
        guard let model = bridge.model else { return }
        #if DEBUG
        if SpeechAuditRecorder.enabled {
            bridge.enableAudit(true)
            bridge.onAuditHighlight = { index, epoch in speech.auditDOMHighlight(index, epochMilliseconds: epoch) }
        }
        #endif
        let firstBinding = !didBindModel; didBindModel = true
        speech.manuscriptURL = markdown
        speech.attach(model, paperID: prepared.id, title: prepared.paper.title, voice: voice, paper: prepared)
        if reading && speech.hasStarted {
            if firstBinding && !fromPlayback { bridge.detachFollow() }
            bridge.highlight(speech.currentIndex, follow: !bridge.followDetached)
        }
        restoreAfterLoad()
        Task { await updateHighlights() }
    }
    private func restoreAfterLoad() {
        // K8-READY-AUDIT BEGIN
        #if DEBUG
        bridge.auditUIEvent("k8:restore-attempt", values: [
            "fromPlayback": fromPlayback, "mode": mode, "modelPresent": bridge.model != nil,
            "isReady": bridge.isReady, "alreadyRestored": restoredPlayback,
            "openingBlock": openingPosition.block, "openingOffset": openingPosition.blockOffset])
        #endif
        // K8-READY-AUDIT END
        guard fromPlayback || restoringSyncedLocation, !restoredPlayback, bridge.model != nil else { return }
        if restoringSyncedLocation && (resumeConsumed || mode != "text") { restoredPlayback = true; return }
        // Text publishes its model before its initial go-to-title animation frame.
        // Wait for that frame's ready event before consuming the one restoration.
        guard mode != "text" || bridge.isReady else { return }
        restoredPlayback = true
        let detached = UserDefaults.standard.bool(forKey: "reader.followDetached." + ReaderDigest.sha256(prepared.id))
        if detached { bridge.detachFollow() }
        if fromPlayback, mode == "text", reading && speech.hasStarted && !detached { returnToSpeech() }
        else { resumeReadingPosition() }
    }
    /// The system ended the web content process: rebuild both web views and
    /// return to where the reader was (the spoken sentence while following).
    private func reloadWebContent() {
        let position = PositionStore.load(prepared.id)
        reloadRestore = mode == "digest" ? ("digest", position.digestBlock, position.digestOffset)
            : ("text", position.block, position.blockOffset)
        bridge.terminatedView = nil; bridge.error = nil; bridge.isReady = false
        bridge.onRendered = { key in
            guard let target = reloadRestore, target.key == key, key == mode else { return }
            reloadRestore = nil
            if key == "text", reading, speech.hasStarted, !bridge.followDetached { returnToSpeech() }
            else { bridge.restoreLocation(block: target.block, offset: target.offset); restoreChrome() }
        }
        webGeneration += 1
    }
    private func close() {
        bridge.cancelSelectionChromeRestore()
        configuration.cancel(); bridge.capturePosition(prepared.id); speech.readerClosed(); dismiss()
    }
    private func toggleReading() {
        restoreChrome()
        if reading { speech.stop(); bridge.highlight(-1, follow: false); applyPendingManuscript() }
        else if let model = bridge.model {
            // A local or shared cached segment can play without a synthesis credential.
            speech.enterMode(model, paper: prepared, paperID: prepared.id, title: prepared.paper.title, voice: voice)
        }
    }
    private func manualPlayback() {
        if !speech.hasStarted || speech.hasFinished { bridge.returnToNarration() }
        manualSpeechAt = Date(); speech.toggle(); restoreChrome()
    }
    private func startAt(block: Int, sentence: Int? = nil) {
        guard let model = bridge.model else { return }
        if !reading { speech.enterMode(model, paper: prepared, paperID: prepared.id, title: prepared.paper.title, voice: voice) }
        let index = sentence ?? ReaderSegmentSelection.startingIndex(block: block, blocks: model.sentences.map(\.block))
        bridge.selection = nil
        bridge.call("window.getSelection()?.removeAllRanges(); window.readerReturnToNarration()", web: bridge.web)
        mode = "text"; manualSpeechAt = Date(); speech.seek(index, play: true); bridge.returnToNarration(); restoreChrome()
    }
    private func returnToSpeech() { mode = "text"; bridge.returnToNarration(); bridge.highlight(speech.currentIndex, follow: true, reveal: true); restoreChrome() }
    private func resumeReadingPosition() {
        resumeConsumed = true
        if mode == "pdf" {
            page = openingPosition.pdfPage
            bridge.restorePDFLocation(page: openingPosition.pdfPage, offset: openingPosition.pdfOffset)
        }
        else { bridge.restoreLocation(block: mode == "digest" ? openingPosition.digestBlock : openingPosition.block,
                                      offset: mode == "digest" ? openingPosition.digestOffset : openingPosition.blockOffset) }
        restoreChrome()
    }
    private func reportDismissGestures(_ count: Int) {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--demo") {
            NSLog("Reader validation: native zoom pinch recognizers disabled=%d", count)
        }
        #endif
    }
    private func restoreChrome() {
        if reduceMotion { chromeHidden = false } else { withAnimation { chromeHidden = false } }
    }
    private func viewportChanged(_ event: ReaderViewport) {
        guard event.view == mode else { return }
        if event.manual, event.view == "text", event.block >= 3 { resumeConsumed = true }
        // Position and progress are recorded once the motion settles, not per frame.
        if event.manual, event.settled {
            MobileReadingClock.shared.checkpoint(engaged: true)
            if mode == "digest" {
                // Desktop remembers the digest location without treating summary
                // blocks as progress through the original paper.
                PositionStore.saveReading(prepared.id, view: mode, block: event.block, offset: event.offset)
            } else {
                let total = max(1, bridge.blocks.max().map { $0 + 1 } ?? 1)
                let progress = event.progress ?? (mode == "pdf" ? PositionStore.load(prepared.id).readingProgress : min(1, Double(event.block) / Double(total)))
                experience.recordProgress(prepared.id, fraction: progress)
                if mode == "text" { PositionStore.saveReading(prepared.id, view: mode, block: event.block, offset: event.offset, progress: progress) }
            }
        }
        guard event.manual, !panel, !event.selection, !bridge.isFinding, !voiceOver else { return }
        let hidden = ReaderChromePolicy.hidden(direction: event.direction, atTop: event.atTop,
                                               atBottom: event.atBottom, current: chromeHidden)
        guard hidden != chromeHidden else { return }
        if reduceMotion { chromeHidden = hidden } else { withAnimation { chromeHidden = hidden } }
    }
    private func openPDF(_ number: Int) { page = max(0, number - 1); mode = "pdf"; restoreChrome() }
    private func requestGeneration(_ kind: ReaderJobKind, fresh: Bool) {
        let request = ReaderGenerationRequest(kind: kind, fresh: fresh)
        Task {
            do {
                var ready = request
                ready.estimate = try await jobs.estimateConfirmation(paper: prepared, kind: kind, fresh: fresh, prices: ReaderUnitPrices.load())
                generation = ready
            } catch { message = error.localizedDescription }
        }
    }
    #if canImport(ReaderCore)
    // Do not switch views, replace an open version, move an annotation or interrupt playback.
    private var canApplyShared: Bool {
        didLoad && readerVisible && mode != "pdf" && editor == nil && !panel && !reading && !markingSelection
            && workspace.savingNoteKeys.isEmpty && !savingTranslation && generation == nil && !showNumbers
    }
    private func applySharedWhenIdle() {
        guard canApplyShared, let incoming = incomingShared else { return }
        incomingShared = nil
        if markdown == nil, let new = incoming.latestMarkdown { receivedManuscript(new) }
        if digestURL == nil {
            Task {
                do { try await workspace.reloadDigest(prepared); try await updateDigest() }
                catch { message = error.localizedDescription }
            }
        }
    }
    #endif
    private func enqueue(_ request: ReaderGenerationRequest) {
        let input = prepared
        Task {
            do {
                #if canImport(ReaderCore)
                if !request.fresh && (request.kind == .bilingual || request.kind == .summary),
                   let shared = try await library.sharedBeforeGeneration(input, digest: request.kind == .summary) {
                    incomingShared = shared
                    applySharedWhenIdle()
                    return
                }
                #endif
                let ready = request.kind == .bilingual || request.kind == .ocr ? try await library.prepareForGeneration(input) : input
                try await jobs.enqueue(paper: ready, kind: request.kind, fresh: request.fresh)
            } catch { message = error.localizedDescription }
        }
    }
    private func receivedManuscript(_ url: URL) {
        guard url != markdown else { return }
        if ReaderManuscriptSelection.shouldDefer(panelVisible: reading, hasStarted: speech.hasStarted, hasFinished: speech.hasFinished) {
            pendingManuscript = url; return
        }
        if !prepared.markdowns.contains(url) { prepared.markdowns.append(url) }
        markdown = url; completionFeedback += 1
        bridge.setRegenerationAction(label: "重新生成阅读稿…", view: "text")
        Task {
            #if canImport(ReaderSync)
            await MobileSyncText.register(prepared.id, markdown: url)
            guard markdown == url else { return }
            MobileSyncReadingLog.resolvePosition(prepared.id)
            #endif
            await generator.loadReview(paper: prepared, markdown: url)
            bridge.numericNotice(count: numberCount); await library.refreshCacheInfo()
        }
    }
    private func applyPendingManuscript() { if let url = pendingManuscript { pendingManuscript = nil; receivedManuscript(url) } }
    private func updateGenerationFooters(_ snapshot: [ReaderJob]) {
        for (view, kind) in [("text", ReaderJobKind.bilingual), ("digest", ReaderJobKind.summary), ("overview", ReaderJobKind.overview)] {
            if let job = snapshot.last(where: { $0.paperID == prepared.id && $0.kind == kind }),
               [.queued, .running, .paused, .failed].contains(job.state) {
                bridge.setGenerationState(view: view, stage: job.stage, progress: job.progress, error: job.error,
                                          running: job.state != .failed)
            } else { bridge.setGenerationState(view: view, stage: nil, progress: 0, error: nil, running: false) }
        }
    }
    private func updateDigest() async throws {
        guard let digest = workspace.digest else { digestURL = nil; return }
        digestURL = try await ReaderDigestPresentation.shared.prepare(digest, paperID: prepared.id)
        bridge.setOverviewAvailable(digest.overview != nil)
        bridge.setRegenerationAction(label: "重新生成速读稿…", view: "digest")
    }
    private func updateHighlights() async {
        var highlights: [ReaderTextHighlight] = []
        var projected: Set<String> = []
        for note in workspace.notes where note.isHighlight {
            guard let anchor = note.anchor, anchor.validationError == nil, let paragraph = await bridge.paragraph(anchor.block) else { continue }
            guard let range = ReaderNoteRules.range(anchor, in: paragraph.text),
                  projected.insert("\(anchor.block):\(range.location):\(NSMaxRange(range))").inserted else { continue }
            highlights.append(.init(id: note.id, block: anchor.block, start: range.location, end: NSMaxRange(range)))
        }
        bridge.applyTextHighlights(highlights)
    }
    private func updateTranslationSaveState() {
        guard let translation = workspace.translation else { return }
        bridge.translationSaveState(saved: workspace.noteIsSaved(text: translation.text ?? "", anchor: translation.anchor),
            pending: translation.text == nil || workspace.noteIsSaving(text: translation.text ?? "", anchor: translation.anchor))
    }
    private func makeNote(selection: ReaderSelection? = nil) async {
        if mode != "text", selection == nil { editor = .newNote(anchor: nil); return }
        let selected: ReaderSelection?
        if let selection { selected = selection } else { selected = await bridge.selectionContext() }
        do {
            let anchor: ReaderAnchor
            if let selected { anchor = await bridge.selectionEvidence(selected) }
            else {
                let block = await bridge.visibleBlock()
                anchor = try await bridge.unselectedNoteAnchor(block)
            }
            _ = try await bridge.validatedAnchor(anchor)
            editor = .newNote(anchor: anchor)
        } catch { message = error.localizedDescription }
    }
    private func handleAction(_ action: ReaderContentAction) {
        if action.kind == "restoreSelectionChrome" || (action.kind == "restoreChrome" && bridge.selection != nil) {
            if chromeHidden, (action.view ?? mode) == mode {
                if bridge.restoreSelectionChrome(view: mode, action: restoreChrome) { return }
            }
            restoreChrome()
            return
        }
        if action.kind != "restoreChrome" { bridge.cancelSelectionChromeRestore() }
        restoreChrome()
        let selected = action.selection
        if action.view == "digest", ["speak", "note", "highlight", "removeHighlight", "ask", "translate", "editTranslation"].contains(action.kind) { return }
        switch action.kind {
        case "speak": if let selected { startAt(block: selected.block, sentence: selected.sentence) }
        case "note": Task { await makeNote(selection: selected) }
        case "invalidSelection": message = "选区无法在当前可见段落中定位，请重新选择后保存"
        case "removeHighlight", "highlight":
            guard !markingSelection else { return }
            if let selected {
                markingSelection = true
                Task {
                defer { markingSelection = false }
                do {
                let anchor = await bridge.selectionEvidence(selected)
                let paragraph = try await bridge.validatedAnchor(anchor)
                if action.kind == "removeHighlight" { try await workspace.removeHighlights(anchor: anchor, paragraph: paragraph) }
                else { _ = try await workspace.addHighlight(text: selected.text, anchor: anchor, paragraph: paragraph) }
            } catch { message = error.localizedDescription } } }
        case "ask":
            Task {
                let matching = speech.paperID == prepared.id
                askContext = await bridge.makeAskContext(title: prepared.paper.title, selection: selected,
                    document: matching ? speech.document : nil, heard: matching ? speech.heard : [],
                    sentenceIndex: reading && speech.hasStarted ? speech.currentIndex : nil)
                panelTab = "ask"; panel = true
            }
        case "translate": if let selected { Task {
            let anchor = await bridge.translationSelectionEvidence(selected)
            workspace.translate(selected.text, anchor: anchor)
        } }
        case "retryTranslation": workspace.retryTranslation()
        case "closeTranslation": workspace.clearTranslation()
        case "saveTranslation":
            // UI-EVENT-AUDIT BEGIN
            #if DEBUG
            bridge.auditUIEvent("translation-save:handler-enter", values: [
                "saving": savingTranslation, "translationPresent": workspace.translation != nil,
                "panel": panel, "editorPresent": editor != nil, "readerVisible": readerVisible])
            #endif
            // UI-EVENT-AUDIT END
            guard !savingTranslation else { return }
            savingTranslation = true
            Task {
            defer { savingTranslation = false; updateTranslationSaveState() }
            do {
            guard let translation = workspace.translation else { throw ReaderError.message("没有可保存的译文") }
            let paragraph = try await bridge.validatedAnchor(translation.anchor)
            try await workspace.saveTranslationAsNote(paragraph: paragraph)
            // UI-EVENT-AUDIT BEGIN
            #if DEBUG
            bridge.auditUIEvent("translation-save:succeeded")
            #endif
            // UI-EVENT-AUDIT END
        } catch {
            message = error.localizedDescription; updateTranslationSaveState()
            // UI-EVENT-AUDIT BEGIN
            #if DEBUG
            bridge.auditUIEvent("translation-save:message-assigned", values: [
                "message": message ?? "", "panel": panel, "editorPresent": editor != nil,
                "readerVisible": readerVisible, "rootAlertCondition": !panel && message != nil,
                "panelAlertCondition": panel && message != nil])
            #endif
            // UI-EVENT-AUDIT END
        } }
        case "editTranslation":
            if let selected { Task {
                guard let paragraph = await bridge.paragraph(selected.block) else { return }
                let original = paragraph.language == "zh" ? paragraph.pairedText ?? "" : paragraph.text
                let translated = paragraph.language == "zh" ? paragraph.text : paragraph.pairedText ?? ""
                let block = paragraph.language == "zh" ? paragraph.block : paragraph.pairedBlock ?? paragraph.block
                editor = .translation(block: block, original: original, translated: translated)
            } }
        case "openPDF": if let number = selected?.page { openPDF(number + 1) }
        case "openMedia": media = action.media
        case "footnote": footnote = action.media
        case "reviewNumbers": showNumbers = true
        case "regenerate": requestGeneration(mode == "digest" ? .summary : .bilingual, fresh: true)
        case "generateOverview": requestGeneration(.overview, fresh: false)
        case "regenerateOverview": requestGeneration(.overview, fresh: true)
        case "cancelGeneration", "retryGeneration":
            let kind: ReaderJobKind = action.view == "overview" ? .overview : action.view == "digest" ? .summary : .bilingual
            if let job = jobs.jobs.last(where: { $0.paperID == prepared.id && $0.kind == kind }) {
                if action.kind == "cancelGeneration" { jobs.cancel(job.id) } else { jobs.retry(job.id) }
            }
        case "restoreChrome": restoreChrome()
        case "editPDFMark":
            if let id = action.markID, let mark = bridge.pdfMarks.first(where: { $0.id == id }) { editor = .pdfMark(mark) }
        default: break
        }
    }
    private func saveEditor(_ request: ReaderEditorRequest, text: String) async throws {
        switch request.kind {
        case .note:
            if let note = request.note { try await workspace.editNote(note, text: text) }
            else {
                let paragraph: String?
                if let anchor = request.anchor { paragraph = try await bridge.validatedAnchor(anchor) } else { paragraph = nil }
                _ = try await workspace.addNote(text: text, anchor: request.anchor, paragraph: paragraph)
            }
        case .translation:
            guard let markdown, let block = request.block else { throw ReaderError.message("没有阅读稿") }
            _ = try await ReaderManuscriptEditor.shared.save(markdown: markdown, oldTranslation: request.text, replacement: text, original: request.original)
            try await bridge.patchTranslation(block: block, text: text)
        case .pdf:
            if let mark = request.mark { try await bridge.pdfController?.updateMarkAndWait(mark.id, note: text, expected: mark.note) }
        }
    }
}

struct ReaderGenerationRequest: Identifiable {
    let id = UUID()
    var kind: ReaderJobKind
    var fresh: Bool
    var estimate: String?
    var title: String { (fresh && kind != .ocr ? "重新生成" : kind == .ocr ? "" : "生成") + kind.title }
    var message: String {
        if let estimate { return estimate }
        return ReaderJobs.confirmation(kind: kind, fresh: fresh)
    }
}
struct ReaderShareItem: Identifiable { let id = UUID(); let url: URL }
struct ReaderShareSheet: UIViewControllerRepresentable {
    var url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController { .init(activityItems: [url], applicationActivities: nil) }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
