import SwiftUI

func speechRateLabel(_ rate: Float) -> String {
    String(format: rate == rate.rounded() ? "%.0f×" : "%.1f×", rate)
}
func languageLabel(_ value: String) -> String {
    value == "zh" ? "只读中文" : value == "en" ? "只读英文" : "中英都读"
}

struct SpeechRateActions: View {
    @ObservedObject var speech: SpeechPlayer
    var body: some View {
        Button("加速") { speech.rate = SpeechRateAdjustment.value(speech.rate, steps: 1) }
            .disabled(speech.rate >= 2).menuActionDismissBehavior(.disabled)
        Button("当前速度 \(speechRateLabel(speech.rate))") { }
            .disabled(true).accessibilityIdentifier("speech.rate.current")
        Button("减速") { speech.rate = SpeechRateAdjustment.value(speech.rate, steps: -1) }
            .disabled(speech.rate <= 0.5).menuActionDismissBehavior(.disabled)
    }
}

struct SpeechRateMenu: View {
    @ObservedObject var speech: SpeechPlayer
    var body: some View {
        Menu {
            SpeechRateActions(speech: speech)
        } label: {
            Text(speechRateLabel(speech.rate)).font(.system(size: 17)).monospacedDigit()
                .contentTransition(.numericText(value: Double(speech.rate)))
                .frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel("语速")
        .accessibilityValue(speechRateLabel(speech.rate))
        .accessibilityIdentifier("speech.rate")
        .menuOrder(.fixed)
        .menuActionDismissBehavior(.disabled)
        .accessibilityShowsLargeContentViewer { Label("语速", systemImage: "speedometer") }
        .sensoryFeedback(.selection, trigger: speech.rate)
    }
}

struct SpeechPlaybackButton: View {
    @ObservedObject var speech: SpeechPlayer
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            ZStack {
                Image(systemName: speech.wantsPlayback ? "pause.fill" : "play.fill")
                    .opacity(speech.isLoading ? 0 : 1)
                    .contentTransition(.symbolEffect(.replace))
                if speech.isLoading { ProgressView().controlSize(.small) }
            }.font(.system(size: 17)).frame(minWidth: 44, minHeight: 44)
                .contentShape(.interaction, Rectangle())
        }
        .accessibilityLabel(speech.error != nil ? "重试" : speech.wantsPlayback ? "暂停" : speech.hasStarted ? "继续" : "播放")
        .accessibilityValue(speech.isLoading ? "准备中" : "")
        .accessibilityIdentifier("speech.play")
        .accessibilityShowsLargeContentViewer {
            Label(speech.error != nil ? "重试" : speech.wantsPlayback ? "暂停" : speech.hasStarted ? "继续" : "播放",
                  systemImage: speech.wantsPlayback ? "pause.fill" : "play.fill")
                .labelStyle(.titleAndIcon)
        }
    }
}

/// The system draws the tab accessory. This view draws only its contents.
struct SpeechMiniPlayer: View {
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    @ObservedObject var speech: SpeechPlayer
    var open: () -> Void
    var body: some View {
        SpeechMiniNativeView(
            presentation: SpeechMiniPresentation(title: speech.title, position: speech.positionLabel,
                wantsPlayback: speech.wantsPlayback, isLoading: speech.isLoading,
                hasStarted: speech.hasStarted, hasError: speech.error != nil, isInline: placement == .inline),
            open: open, toggle: speech.toggle, stop: speech.stop
        )
        .frame(height: 44)
    }
}

/// Menu choices commit immediately; only a large paid regeneration asks once.
@MainActor final class SpeechConfigurationController: ObservableObject {
    @Published private(set) var working = false
    @Published var error: String?
    @Published var confirmationCharacters: Int?
    private var pending: (() -> Void)?
    private var rollback: (() -> Void)?
    private var revision = UUID()
    private var previewTask: Task<Void, Never>?
    struct PreflightResult {
        var model: SpeechDocument
        var index: Int
        var characters: Int
    }
    typealias Preflight = @MainActor (SpeechPlayer, URL, SpeechDocument, String, String, Int) async throws -> PreflightResult
    private let preflight: Preflight
    init(preflight: Preflight? = nil) { self.preflight = preflight ?? Self.prepare }
    // The interaction prototype's voice-change rule uses a character threshold.
    static let confirmationThreshold = 900

    private static func prepare(speech: SpeechPlayer, source: URL, original: SpeechDocument,
                                language: String, voice: String, index: Int) async throws -> PreflightResult {
        let rules = try SharedReading.rules()
        let preview = try await SpeechScriptCompiler().preview(url: source, language: original.language,
            rules: rules, newLanguage: language, newRules: rules, index: index)
        try Task.checkCancellation()
        let coverage = try await speech.audioStore.coverage(preview.model, voice: voice, from: preview.index)
        return PreflightResult(model: preview.model, index: preview.index, characters: coverage.chars)
    }
    @discardableResult
    func change(speech: SpeechPlayer, language: String? = nil, voice: String? = nil) -> UUID? {
        guard let original = speech.document, let source = speech.manuscriptURL, !working else { return nil }
        let nextVoice = voice ?? speech.voice, nextLanguage = language ?? original.language
        guard nextVoice != speech.voice || nextLanguage != original.language else { return nil }
        error = nil; working = true
        let request = UUID(); revision = request
        let change = speech.beginSettingsChange()
        // beginSettingsChange pauses synchronously. Restoration must exist before
        // the first await, including while the compiler has not returned yet.
        rollback = { [weak speech] in _ = speech?.finishSettingsChange(change) }
        previewTask = Task { [self, speech] in
            do {
                try Task.checkCancellation()
                let preview = try await preflight(speech, source, original, nextLanguage, nextVoice, change.index)
                try Task.checkCancellation()
                guard revision == request else { return }
                guard speech.settingsChangeIsCurrent(change) else { end(request); return }
                let commit = { [weak self, weak speech] in
                    guard let self, self.revision == request else { return }
                    if let speech,
                       speech.finishSettingsChange(change, model: preview.model, voice: nextVoice, at: preview.index) {
                        speech.rulesRevision += 1
                    }
                    self.end(request)
                }
                if speech.hasStarted && preview.characters > Self.confirmationThreshold {
                    pending = commit
                    confirmationCharacters = preview.characters
                } else { commit() }
            } catch {
                guard revision == request else { return }
                let current = speech.settingsChangeIsCurrent(change)
                if current { _ = speech.finishSettingsChange(change) }
                end(request)
                if current { self.error = "朗读设置没有更新：" + error.localizedDescription }
            }
        }
        return request
    }
    /// Clear only the transaction that owns this callback. Older async completions
    /// must not clear a later request's working/confirmation state.
    private func end(_ request: UUID) {
        guard revision == request else { return }
        revision = UUID()
        previewTask = nil; rollback = nil; pending = nil; confirmationCharacters = nil; working = false
    }
    func confirm() { pending?() }
    /// Reader disappearance cancels its controller with cancel(). A callback that
    /// retained a change() receipt can use cancel(request:) without touching a new request.
    func cancel(request expected: UUID? = nil) {
        if let expected, revision != expected { return }
        let restore = rollback, task = previewTask
        revision = UUID()
        previewTask = nil; rollback = nil; pending = nil; confirmationCharacters = nil; working = false
        task?.cancel()
        // SpeechPlayer's token rejects restoration after pause, seek, stop, or a
        // different manuscript/paper; a cancelled preview cannot revive old audio.
        restore?()
    }
    static func applyRules(_ rules: ReadingRules, speech: SpeechPlayer) async throws {
        let old = try SharedReading.rules()
        guard let source = speech.manuscriptURL, let document = speech.document else {
            UserDefaults.standard.set(try JSONEncoder().encode(rules), forKey: "reader.readingRules")
            speech.rulesRevision += 1; return
        }
        let change = speech.beginSettingsChange()
        do {
            let preview = try await SpeechScriptCompiler().preview(url: source, language: document.language,
                rules: old, newLanguage: document.language, newRules: rules, index: change.index)
            guard speech.settingsChangeIsCurrent(change) else { throw ReaderError.message("朗读状态已改变，请重新应用") }
            let data = try JSONEncoder().encode(rules)
            UserDefaults.standard.set(data, forKey: "reader.readingRules")
            _ = speech.finishSettingsChange(change, model: preview.model, at: preview.index)
            speech.rulesRevision += 1
        } catch {
            _ = speech.finishSettingsChange(change)
            throw error
        }
    }
}

/// The actions behind the reader's bottom-right menu. A reference with a stable
/// identity, so the menu's inputs stay comparable values.
final class ReaderMenuActions {
    var setMode: (String) -> Void = { _ in }
    var stepFont: (Double) -> Void = { _ in }
    var setFont: (String) -> Void = { _ in }
    var setDisplayLanguage: (String) -> Void = { _ in }
    var find: () -> Void = {}
    var stepRate: (Int) -> Void = { _ in }
    var setVoice: (String) -> Void = { _ in }
    var setLanguage: (String) -> Void = { _ in }
    var requestGeneration: (ReaderJobKind, Bool) -> Void = { _, _ in }
    var share: (URL) -> Void = { _ in }
    var reportError: (String) -> Void = { _ in }
}

/// The reader's bottom-right menu. Not reading aloud: the text settings (更多操作).
/// Reading aloud: 语速, 声音, 朗读语言, then 更多 with the text settings.
enum ReaderMenuNodes {
    static func make(reading: Bool, mode: String, fontSize: Int, font: String, displayLanguage: String,
                     rate: Float, voice: String, language: String, bilingual: Bool,
                     actions: ReaderMenuActions, paper: [MenuNode], audio: MenuNode? = nil) -> [MenuNode] {
        func pick(_ title: String, _ on: Bool, _ run: @escaping () -> Void) -> MenuNode {
            .action(title: title, on: on, run: run)
        }
        var text: [MenuNode] = []
        if reading {
            text.append(.submenu(title: "视图：\(mode == "pdf" ? "PDF" : mode == "digest" ? "速读" : "文本")", id: "reader.menu.view", children: [
                pick("文本", mode == "text") { actions.setMode("text") },
                pick("PDF", mode == "pdf") { actions.setMode("pdf") },
                pick("速读", mode == "digest") { actions.setMode("digest") }
            ]))
        }
        text.append(.section(children: [
            .action(title: "字号 \(fontSize)", disabled: true, id: "reader.font-size.current", run: {}),
            .pair(children: [
                .action(title: "小", disabled: fontSize <= 12, keepsOpen: true, id: "reader.font-size.decrease", label: "缩小字号") {
                    UISelectionFeedbackGenerator().selectionChanged(); actions.stepFont(-1)
                },
                .action(title: "大", disabled: fontSize >= 32, keepsOpen: true, id: "reader.font-size.increase", label: "放大字号") {
                    UISelectionFeedbackGenerator().selectionChanged(); actions.stepFont(1)
                }
            ]),
            .submenu(title: "字体：\(font == "serif" ? "思源宋体" : "苹方")", id: "reader.menu.font", children: [
                pick("思源宋体", font == "serif") { actions.setFont("serif") },
                pick("苹方", font == "sans") { actions.setFont("sans") }
            ]),
            .submenu(title: "正文语言：\(displayLanguage == "zh" ? "只显示中文" : displayLanguage == "en" ? "只显示英文" : "中英对照")", id: "reader.menu.display-language", children: [
                pick("中英对照", displayLanguage == "all") { actions.setDisplayLanguage("all") },
                pick("只显示中文", displayLanguage == "zh") { actions.setDisplayLanguage("zh") },
                pick("只显示英文", displayLanguage == "en") { actions.setDisplayLanguage("en") }
            ])
        ]))
        text.append(.section(children: [
            .action(title: "查找…", symbol: "magnifyingglass", run: { actions.find() }),
            .submenu(title: "这篇文献", id: "reader.menu.paper", children: paper)
        ]))
        guard reading else { return text }
        #if READER_APP
        let voiceChoices = MobileIntelligence.voices.map { option in
            pick(option.name, voice == option.id) { actions.setVoice(option.id) }
        }
        #else
        let voiceChoices = [
            pick("Stella（女）", voice == "stella") { actions.setVoice("stella") },
            pick("Tide（男）", voice == "tide") { actions.setVoice("tide") }
        ]
        #endif
        var root: [MenuNode] = [
            .section(title: "语速", children: [
                .action(title: "加速", disabled: rate >= 2, keepsOpen: true, run: {
                    UISelectionFeedbackGenerator().selectionChanged(); actions.stepRate(1)
                }),
                .action(title: "当前速度 \(speechRateLabel(rate))", disabled: true, id: "speech.rate.current", run: {}),
                .action(title: "减速", disabled: rate <= 0.5, keepsOpen: true, run: {
                    UISelectionFeedbackGenerator().selectionChanged(); actions.stepRate(-1)
                })
            ]),
            .section(children: voiceChoices)
        ]
        if bilingual {
            root.append(.section(children: ["all", "zh", "en"].map { value in
                pick(languageLabel(value), language == value) { actions.setLanguage(value) }
            }))
        }
        // 朗读语音的入口在朗读选项：没生成完是「生成朗读语音…」，生成完是「重新生成朗读语音…」
        if let audio { root.append(.section(children: [audio])) }
        root.append(.section(children: [.submenu(title: "更多", id: "reader.menu.more", children: text)]))
        return root
    }
}

/// One menu row described as data, so one definition serves both the SwiftUI
/// menus on paper rows and the reader's bottom-right menu.
enum MenuNode {
    case action(title: String, symbol: String? = nil, image: UIImage? = nil, on: Bool? = nil, disabled: Bool = false,
                keepsOpen: Bool = false, id: String? = nil, label: String? = nil, run: () -> Void)
    case submenu(title: String, id: String, children: [MenuNode])
    case section(title: String = "", children: [MenuNode])
    /// Two short actions side by side.
    case pair(children: [MenuNode])

    /// Everything a user can see of this row; the menu is rebuilt only when it changes.
    var signature: String {
        switch self {
        case let .action(title, symbol, _, on, disabled, keepsOpen, id, _, _):
            "a|\(title)|\(symbol ?? "")|\(on.map { $0 ? "1" : "0" } ?? "-")|\(disabled)|\(keepsOpen)|\(id ?? "")"
        case let .submenu(title, id, children): "m|\(title)|\(id)[" + children.map(\.signature).joined(separator: ",") + "]"
        case let .section(title, children): "s|\(title)[" + children.map(\.signature).joined(separator: ",") + "]"
        case let .pair(children): "p[" + children.map(\.signature).joined(separator: ",") + "]"
        }
    }

    var element: UIMenuElement {
        switch self {
        case let .action(title, symbol, image, on, disabled, keepsOpen, id, label, run):
            var attributes: UIMenuElement.Attributes = []
            if disabled { attributes.insert(.disabled) }
            if keepsOpen { attributes.insert(.keepsMenuPresented) }
            let action = UIAction(title: title, image: image ?? symbol.flatMap { UIImage(systemName: $0) },
                                  attributes: attributes, state: on == true ? .on : .off) { _ in run() }
            action.accessibilityIdentifier = id
            if let label { action.accessibilityLabel = label }
            return action
        case let .submenu(title, id, children):
            return UIMenu(title: title, identifier: .init(id), children: children.map(\.element))
        case let .section(title, children):
            return UIMenu(title: title, options: .displayInline, children: children.map(\.element))
        case let .pair(children):
            let menu = UIMenu(options: .displayInline, children: children.map(\.element))
            menu.preferredElementSize = .medium
            return menu
        }
    }
}

/// Shows menu rows in a SwiftUI menu.
struct MenuNodeList: View {
    let nodes: [MenuNode]
    var body: some View {
        ForEach(Array(nodes.enumerated()), id: \.offset) { _, node in MenuNodeView(node: node) }
    }
}

private struct MenuNodeView: View {
    let node: MenuNode
    var body: some View {
        switch node {
        case let .action(title, symbol, image, on, disabled, _, id, label, run):
            let content = Label { Text(title) } icon: {
                if let image { Image(uiImage: image).renderingMode(.original) }
                else if let symbol { Image(systemName: symbol) }
            }
            Group {
                if let on { Toggle(isOn: Binding(get: { on }, set: { _ in run() })) { content } }
                else { Button(action: run) { content } }
            }
            .disabled(disabled).accessibilityLabel(label ?? title).accessibilityIdentifier(id ?? "")
        case let .submenu(title, _, children): Menu(title) { MenuNodeList(nodes: children) }
        case let .section(title, children):
            if title.isEmpty { Section { MenuNodeList(nodes: children) } }
            else { Section(title) { MenuNodeList(nodes: children) } }
        case let .pair(children): ControlGroup { MenuNodeList(nodes: children) }
        }
    }
}

/// The reader's bottom-right button and its menu.
///
/// The reader redraws on every spoken sentence. A SwiftUI `Menu` in the toolbar
/// is handed to the system again on each redraw, which closes an open submenu, so
/// 更多 could not be opened while reading aloud. This button owns its menu and
/// replaces it only when a visible row changes, updating an open menu in place.
struct ReaderMenuButton: UIViewRepresentable {
    var symbol: String
    var label: String
    var id: String
    var tint: UIColor?
    var disabled = false
    var nodes: [MenuNode]

    func makeUIView(context: Context) -> MenuHostButton {
        let button = MenuHostButton(type: .system)
        button.showsMenuAsPrimaryAction = true
        button.preferredMenuElementOrder = .fixed
        button.showsLargeContentViewer = true
        button.addInteraction(UILargeContentViewerInteraction())
        return button
    }
    func updateUIView(_ button: MenuHostButton, context: Context) {
        if button.symbol != symbol {
            button.symbol = symbol
            button.setImage(UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(textStyle: .body, scale: .large)), for: .normal)
        }
        button.tintColor = tint
        button.isEnabled = !disabled
        button.accessibilityLabel = label
        button.accessibilityIdentifier = id
        button.largeContentTitle = label
        button.apply(nodes)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: MenuHostButton, context: Context) -> CGSize? {
        CGSize(width: 44, height: 44)
    }
}

final class MenuHostButton: UIButton {
    var symbol = ""
    private var signature = ""
    private var presenting = false
    private var pending: UIMenu?
    private var swap: DispatchWorkItem?

    func apply(_ nodes: [MenuNode]) {
        let next = nodes.map(\.signature).joined(separator: ";")
        guard next != signature else { return }
        signature = next
        let root = UIMenu(title: "", identifier: .init("reader.menu.root"), children: nodes.map(\.element))
        guard presenting else { menu = root; return }
        // Swapping rows under a finger loses the tap, so an open menu is updated once the
        // taps pause; the actions themselves always act on the current values.
        pending = root
        swap?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.presenting, let root = self.pending else { return }
            UIView.performWithoutAnimation {
                self.contextMenuInteraction?.updateVisibleMenu { visible in Self.find(visible.identifier, in: root) ?? visible }
            }
        }
        swap = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }
    private static func find(_ identifier: UIMenu.Identifier, in menu: UIMenu) -> UIMenu? {
        if menu.identifier == identifier { return menu }
        for case let child as UIMenu in menu.children { if let found = find(identifier, in: child) { return found } }
        return nil
    }
    override func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willDisplayMenuFor configuration: UIContextMenuConfiguration,
                                         animator: UIContextMenuInteractionAnimating?) {
        super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
        presenting = true
    }
    override func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration,
                                         animator: UIContextMenuInteractionAnimating?) {
        super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
        presenting = false
        guard let pending else { return }
        self.pending = nil
        DispatchQueue.main.async { [weak self] in if self?.presenting == false { self?.menu = pending } }
    }
}
