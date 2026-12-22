import SwiftUI
#if READER_PUBLIC
import Sparkle

@MainActor final class ReleaseUpdates: ObservableObject {
    static let shared = ReleaseUpdates()
    private let controller = SPUStandardUpdaterController(startingUpdater:true, updaterDelegate:nil, userDriverDelegate:nil)
    @Published private(set) var available = false
    private init() {
        controller.updater.publisher(for: \.canCheckForUpdates).assign(to:&$available)
    }
    func check() { controller.checkForUpdates(nil) }
}
#endif

// Opt-in phase timestamps. The main thread only appends small values; JSON
// encoding and file I/O run on a serial utility queue, outside measured work.
@MainActor enum ReaderPhaseTrace {
    nonisolated static let destination = ProcessInfo.processInfo.environment["READER_PHASE_TRACE"].flatMap { $0.isEmpty ? nil : $0 }
    nonisolated static let enabled = destination != nil
    private struct Event: Encodable, Sendable {
        let sequence: Int
        let monotonic: Double
        let event: String
        let value: Double?
        let flag: Bool?
        let count: Int?
        let detail: String?
    }
    private nonisolated static let writer = DispatchQueue(label: "reader.phase-trace.writer", qos: .utility)
    private static var sequence = 0
    private static var buffer: [Event] = []
    private static var timer: Timer?
    private static var observers: [NSObjectProtocol] = []

    static func mark(_ event: String, value: Double? = nil, flag: Bool? = nil, count: Int? = nil, detail: String? = nil) {
        guard enabled else { return }
        if timer == nil { start() }
        sequence += 1
        buffer.append(Event(sequence: sequence, monotonic: CACurrentMediaTime(), event: event,
                            value: value, flag: flag, count: count, detail: detail))
        if buffer.count >= 4096 { flush() }
    }
    private static func start() {
        buffer.reserveCapacity(4096)
        let t = Timer(timeInterval: 0.5, repeats: true) { _ in MainActor.assumeIsolated { flush() } }
        timer = t
        RunLoop.main.add(t, forMode: .common)
        observers.append(NotificationCenter.default.addObserver(forName: Notification.Name("ReaderRegressionStage"), object: nil, queue: .main) { notice in
            MainActor.assumeIsolated {
                mark("probe.stage", detail: notice.object as? String ?? "unmeasured")
                flush()
            }
        })
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { flush() }
        })
    }
    private static func flush() {
        guard let destination, !buffer.isEmpty else { return }
        let batch = buffer
        buffer.removeAll(keepingCapacity: true)
        writer.async {
            let encoder = JSONEncoder()
            var data = Data()
            for event in batch {
                guard let line = try? encoder.encode(event) else { continue }
                data.append(line); data.append(0x0a)
            }
            let url = URL(fileURLWithPath: destination)
            if !FileManager.default.fileExists(atPath: destination) {
                FileManager.default.createFile(atPath: destination, contents: nil)
            }
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            defer { try? handle.close() }
            do { try handle.seekToEnd(); try handle.write(contentsOf: data) } catch { }
        }
    }
}

// Lifetime owner only. Each consumer observes its own services; forwarding
// their changes here would rebuild the application scene on playback or scrolling.
@MainActor private final class AppServices: ObservableObject {
    let store: Store = { let s = Store(); Store.shared = s; return s }()
    let layout = Layout()
    let player = Player()
    let jobs = Jobs()
    let flags = Flags()
    let ratings = Ratings()
}

@main
enum ReaderEntry {
    @MainActor static func main() async {
        guard CommandLine.arguments.contains("--verify-install") else {
            // 检查是否已有开源版实例占用这份数据库。
            if Core.next, ProcessInfo.processInfo.environment["READER_CORE_DATA"] == nil,
               let bundleID = Bundle.main.bundleIdentifier,
               let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                    .first(where: { !$0.isTerminated && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) {
                if running.bundleURL?.standardizedFileURL != Bundle.main.bundleURL.standardizedFileURL {
                    _ = NSApplication.shared
                    let alert = NSAlert()
                    alert.messageText = "书库已在另一个版本中打开"
                    alert.informativeText = "请先退出「\(running.localizedName ?? "文献阅读器")」，再打开这个版本。"
                    alert.addButton(withTitle: "返回已打开的版本")
                    alert.runModal()
                }
                running.activate()
                return
            }
            if Core.candidate {
                for key in ["READER_FAKE_ENGINES","TWIN_FAKE_ENGINES","TWIN_BASE","TWIN_SELF","READER_DEV_ALLOW_PAID","READER_DEV_PICK_PDF","READER_DEV_PICK_FOLDER","READER_DEV_SYNC_FOLDER"] { unsetenv(key) }
            }
            PaperReaderMacApp.main()
            return
        }
        // Exercise the same executable and routes as the UI in a disposable,
        // isolated install. Never point a command-line check at a user library.
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("reader-check-\(UUID().uuidString)", isDirectory:true)
        do {
            try fm.createDirectory(at:dir, withIntermediateDirectories:true)
            defer { try? fm.removeItem(at:dir) }
            setenv("READER_CORE_DATA",dir.path,1)
            setenv("READER_PAPER_LIBRARY",dir.appendingPathComponent("library").path,1)
            unsetenv("READER_DEV_ALLOW_PAID")
            guard Core.dev, Core.ready else { throw CocoaError(.fileReadUnknown) }
            let peers = fm.temporaryDirectory.appendingPathComponent("reader-peers-" + UUID().uuidString, isDirectory:true)
            defer { try? fm.removeItem(at:peers) }
            defer { Core.shutdown() }
            for name in ["health","playlists","collections","sync/status","providers","speech-providers"] {
                let data = try await API.data(name)
                guard try JSONSerialization.jsonObject(with:data) is [String:Any] else { throw CocoaError(.fileReadCorruptFile) }
                print("PASS \(name)")
            }
            guard SideTab.allCases.map(\.rawValue) == ["题录", "目录", "笔记", "问 AI"] else {
                throw CocoaError(.fileReadCorruptFile)
            }
            print("PASS reader inspector metadata first, contents, notes, ask")
            try await InstallCheck.verify(dir, peers: peers)
            try Core.snapshot(dir)
            guard (try fm.contentsOfDirectory(atPath:dir.appendingPathComponent("backup").path)).contains(where: { $0.hasPrefix("reader_1.4前_") }) else { throw CocoaError(.fileWriteUnknown) }
            print("PASS backup")
        } catch {
            print("Startup verification failed: \(error.localizedDescription)")
            exit(1)
        }
    }
}

struct PaperReaderMacApp: App {
    @StateObject private var services = AppServices()
    private var store: Store { services.store }
    private var layout: Layout { services.layout }
    private var player: Player { services.player }
    private var jobs: Jobs { services.jobs }
    private var flags: Flags { services.flags }
    private var ratings: Ratings { services.ratings }
    @State private var finding = false
    @State private var findingNotes = false
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    init() { Typo.register(); KnobProbe.watchIfAsked(); SpeechCatalog.shared.begin() }

    var body: some Scene {
        let _ = ReaderPhaseTrace.enabled ? ReaderPhaseTrace.mark("app.scene") : ()
        Window(Core.next ? "文献阅读器 Open" : Core.dev ? "文献阅读器 · Mac 1.4 预览" : "文献阅读器", id: "main") {
            RootView(layout: layout).environmentObject(store).environmentObject(layout).environmentObject(player).environmentObject(jobs).environmentObject(flags).environmentObject(ratings)
                .sheet(isPresented: $finding) { CiteFinder(isPresented: $finding).environmentObject(store) }
                .sheet(isPresented: $findingNotes) { NoteFinder(isPresented: $findingNotes).environmentObject(store) }
                .frame(minWidth: 1000, minHeight: 600)
                .onReceive(NotificationCenter.default.publisher(for: Core.backupStatusChanged)) { _ in
                    if let reason = Core.backupFailure { Toast.show(reason, error: true) }
                }
        }
        .defaultSize(width: 1320, height: 840)
        .commands {
            ReaderCommands(store: store, layout: layout, player: player, jobs: jobs,
                           flags: flags, ratings: ratings, finding: $finding, findingNotes: $findingNotes)
        }

        Settings { SettingsView() }
    }
}

// Reader state updates belong to menu commands, not the entire application scene.
@MainActor private struct ReaderCommands: Commands {
    @ObservedObject var store: Store
    #if READER_PUBLIC
    @ObservedObject private var updates = ReleaseUpdates.shared
    #endif
    let layout: Layout
    let player: Player
    @ObservedObject var jobs: Jobs
    @ObservedObject var flags: Flags
    @ObservedObject var ratings: Ratings
    @Binding var finding: Bool
    @Binding var findingNotes: Bool
    @ObservedObject private var menus = ReaderHub.shared.menus
    private var reader: ReaderActions? { menus.state == nil ? nil : ReaderHub.shared.act }

    init(store: Store, layout: Layout, player: Player, jobs: Jobs,
         flags: Flags, ratings: Ratings, finding: Binding<Bool>, findingNotes: Binding<Bool>) {
        self.store = store; self.layout = layout; self.player = player
        self.jobs = jobs; self.flags = flags; self.ratings = ratings
        self._finding = finding
        self._findingNotes = findingNotes
    }

    var body: some Commands {
        let _ = ReaderPhaseTrace.enabled ? ReaderPhaseTrace.mark("commands.body") : ()
        #if READER_PUBLIC
        CommandGroup(after: .appInfo) {
            Button("检查更新…") { updates.check() }.disabled(!updates.available)
        }
        #endif
        CommandGroup(replacing: .help) {
            Button("使用说明与隐私") {
                if let url = Bundle.main.url(forResource:"ReaderGuide", withExtension:"txt") { NSWorkspace.shared.open(url) }
            }
            Button("复制问题反馈信息") {
                let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
                let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
                let summary = "文献阅读器 \(version) (\(build))\n\(ProcessInfo.processInfo.operatingSystemVersionString)\n复现步骤\n\n期望结果\n\n实际结果\n"
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(summary, forType:.string)
                Toast.show("已复制版本和系统信息，不含文献、密钥或日志。")
            }
        }
        // 文件：加东西、对当前这份清单的操作、导出
        CommandGroup(replacing: .newItem) {
            Button("新建清单…") { store.creating = true }.keyboardShortcut("n", modifiers: .command)
            Button("从文件夹新建清单…") { Task { await store.folderPlaylist() } }
            Button("导入 PDF…") { jobs.pickPDFs(playlist: { if case .playlist(let id) = store.source { return id }; return nil }()) }
                .keyboardShortcut("o", modifiers: .command)
            Button("按章节整理图书…") { Task { await MacBookIntake.choose(store) } }
            Divider()
            let cur: Playlist? = { if case .playlist(let id) = store.source { return store.lists.first { $0.id == id } }; return nil }()
            Button("重命名清单…") { store.renaming = cur }.disabled(cur == nil)
            Button("删除清单…") { store.deleting = cur }.disabled(cur == nil)
            Button("保存为清单…") { store.askName = true }.disabled(store.tempIds.isEmpty)
            Button("清理临时文献…") { store.startClear() }
            Divider()
            Button("导出全部笔记…") { Notes.exportAll() }
        }
        CommandGroup(after: .textEditing) {
            Button("查找…") { reader?.find() }.keyboardShortcut("f", modifiers: .command).disabled(reader == nil)
            Button("查找引用…") { finding = true }.keyboardShortcut("k", modifiers: [.command, .shift])
            Button("搜索高亮与笔记…") { findingNotes = true }.keyboardShortcut("j", modifiers: [.command, .shift])
            Divider()
            // 撤销最近一次批量操作（A15）。不用 ⌘Z：那是文字框自己的撤销
            Button(store.undoStep.map { "撤销：" + $0.label } ?? "撤销批量操作") { Task { await store.undo() } }.keyboardShortcut("z", modifiers: [.command, .option]).disabled(store.undoStep == nil)
            Divider()
            Button("高亮本段／取消高亮") { reader?.highlightTop() }
                .keyboardShortcut("h", modifiers: [.command, .shift]).disabled(reader?.inText != true)
            Button("添加笔记…") { reader?.noteTop() }
                .keyboardShortcut("n", modifiers: [.command, .shift]).disabled(reader?.inText != true)
            Button("问 AI…") { reader?.askTop() }.disabled(reader?.inText != true)
        }
        CommandGroup(replacing: .sidebar) {
            Button("阅读桌") { store.showDesk() }.keyboardShortcut("0", modifiers: .command)
            LibrarySidebarToggleCommand(layout: layout)
            InspectorToggleCommand()
            Divider()
            Button("文本") { reader?.mode.wrappedValue = .text }.keyboardShortcut("1", modifiers: .command).disabled(reader == nil)
            Button("PDF") { reader?.mode.wrappedValue = .pdf }.keyboardShortcut("2", modifiers: .command).disabled(reader == nil)
            Button("速读") { reader?.mode.wrappedValue = .digest }.keyboardShortcut("3", modifiers: .command).disabled(reader == nil)
            Divider()
            Button("放大") { reader?.zoom(1) }.keyboardShortcut("+", modifiers: .command).disabled(reader == nil)
            Button("缩小") { reader?.zoom(-1) }.keyboardShortcut("-", modifiers: .command).disabled(reader == nil)
            Divider()
            Button("清除筛选") { store.clearAllFilters(keepCollection: true) }.disabled(!store.filtered(for: store.source ?? .library))
            Divider()
        }

        CommandMenu("朗读") {
            PlaybackMenuContent(player: player)
        }

        // 文献：就是文献菜单（和行的右键、阅读区的 ⋯ 同一份），作用在选中的这一篇；后面是只有打开着才做得了的生成
        CommandMenu("文献") {
            PaperMenu(row: store.selection, source: store.source, bar: true, make: { k in reader?.make(k) })
                .environmentObject(store).environmentObject(flags).environmentObject(ratings)
            Divider()
            // 和工具栏「这篇文献」里的是同一组：每篇都列，做不了的写明原因（还没有稿的不重复列：上面已经有「生成阅读稿…／生成速读稿…」）
            ForEach(["bilingual", "summary", "overview"], id: \.self) { k in
                if let t = menus.state?.redo[k] { Button(t) { reader?.make(k) }.disabled(menus.state?.canMake[k] != true) }
                else { Button("重新生成" + (ReaderView.makeNames[k] ?? "") + "…") {}.disabled(true) }
            }
            // 朗读语音：生成完才能重新生成（整篇重做，已有的语音先封存）
            Button(menus.state?.audioRedo ?? "重新生成朗读语音…") { reader?.makeAudio() }
                .disabled(menus.state?.audioRedo == nil || menus.state?.audioBusy == true)
        }
    }
}

@MainActor private struct LibrarySidebarToggleCommand: View {
    @ObservedObject var layout: Layout
    var body: some View {
        let _ = ReaderPhaseTrace.enabled ? ReaderPhaseTrace.mark("commands.library_sidebar.body", flag: layout.showSidebar) : ()
        Button(layout.showSidebar ? "隐藏边栏" : "显示边栏") { layout.toggleSidebar() }
            .keyboardShortcut("s", modifiers: [.command, .control])
    }
}

@MainActor private struct PlaybackMenuContent: View {
    @ObservedObject var player: Player
    @ObservedObject private var menus = ReaderHub.shared.menus
    @ObservedObject private var catalog = SpeechCatalog.shared
    private var reader: ReaderActions? { menus.state == nil ? nil : ReaderHub.shared.act }
    init(player: Player) { self.player = player }
    var body: some View {
        let _ = ReaderPhaseTrace.enabled ? ReaderPhaseTrace.mark("commands.playback.body") : ()
        Button(player.on ? (player.state == .paused ? "继续" : "暂停") : "朗读") { if player.on { player.toggle() } else { reader?.speak() } }
            .keyboardShortcut("p", modifiers: [.command, .shift]).disabled(reader == nil && !player.on)
        Button("上一段") { player.step(-1) }.keyboardShortcut(.leftArrow, modifiers: [.command, .control]).disabled(!player.on)
        Button("下一段") { player.step(1) }.keyboardShortcut(.rightArrow, modifiers: [.command, .control]).disabled(!player.on)
        // 边听边标（R8）
        Button("高亮正在朗读的句子") { reader?.markSaying(false) }.keyboardShortcut("h", modifiers: [.command, .control]).disabled(reader == nil || player.sentence == nil)
        Button("同时高亮上一句") { reader?.markSaying(true) }.keyboardShortcut("h", modifiers: [.command, .control, .shift]).disabled(reader == nil || player.sentence == nil)
        Divider()
        Picker("语速", selection: $player.rate) { ForEach(PlayBar.rates, id: \.self) { Text(PlayBar.label($0)).tag($0) } }
        Picker("声音", selection: Binding(get: { player.voice }, set: { v in Task { await player.setVoice(v) } })) {
            ForEach(catalog.choices(player.voice)) { Text($0.name).tag($0.id) }
        }.disabled(!player.on || catalog.choices(player.voice).isEmpty)
        Picker("朗读语言", selection: Binding(get: { menus.state?.lang ?? "all" }, set: { reader?.lang.wrappedValue = $0 })) { ForEach(PlayBar.langs, id: \.id) { Text($0.name).tag($0.id) } }
            .disabled(reader?.canScope != true || reader?.bilingual != true)
        Toggle("跳过实证部分", isOn: Binding(get: { menus.state?.skip ?? false }, set: { reader?.skip.wrappedValue = $0 }))
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(reader?.canSkip != true)
        Divider()
        // 朗读语音的入口在朗读这里：没生成完是「生成朗读语音…」，生成完是「重新生成朗读语音…」
        Button(menus.state?.audio ?? "生成朗读语音…") { reader?.makeAudio() }
            .disabled(menus.state?.audio == nil || menus.state?.audioBusy == true)
        Divider()
        Button("结束朗读") { player.stop() }.disabled(!player.on)
    }
}

@MainActor private struct InspectorToggleCommand: View {
    @ObservedObject private var visibility = ReaderHub.shared.inspector
    var body: some View {
        let _ = ReaderPhaseTrace.enabled ? ReaderPhaseTrace.mark("commands.inspector.body", flag: visibility.side) : ()
        Button(visibility.side == true ? "隐藏阅读侧栏" : "显示阅读侧栏") {
            guard visibility.side != nil, let action = ReaderHub.shared.act else { return }
            action.side.wrappedValue = !action.side.wrappedValue
        }
        .keyboardShortcut("i", modifiers: [.command, .control]).disabled(visibility.side == nil)
    }
}

// 三栏：左栏（清单）｜文献列表｜阅读区，右边是检查器。左栏能收起，阅读桌可独占右侧；两条分栏线都能拖，宽度记住
@MainActor
final class Layout: ObservableObject {
    @Published var showSidebar: Bool = UserDefaults.standard.object(forKey: "showSidebar") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showSidebar, forKey: "showSidebar") }
    }
    func toggleSidebar() {
        if ReaderPhaseTrace.enabled { ReaderPhaseTrace.mark("sidebar.left.toggle.begin", flag: !showSidebar) }
        defer { if ReaderPhaseTrace.enabled { ReaderPhaseTrace.mark("sidebar.left.toggle.end", flag: showSidebar) } }
        withAnimation(.snappy(duration: 0.34, extraBounce: 0)) { showSidebar.toggle() }
    }
}

// 工具栏上的搜索框：系统的搜索框，搜的是当前这份清单。自己排进工具栏，是为了让检查器的开关留在最右
struct SearchBox: NSViewRepresentable {
    @Binding var text: String
    var placeholder = "搜索"
    func makeNSView(context: Context) -> NSSearchField {
        let f = NSSearchField()
        f.placeholderString = placeholder; f.delegate = context.coordinator; f.sendsSearchStringImmediately = true
        return f
    }
    func updateNSView(_ v: NSSearchField, context: Context) {
        context.coordinator.parent = self
        if v.placeholderString != placeholder { v.placeholderString = placeholder }
        if v.stringValue != text { v.stringValue = text }
    }
    func makeCoordinator() -> Box { Box(self) }
    final class Box: NSObject, NSSearchFieldDelegate {
        var parent: SearchBox
        init(_ p: SearchBox) { parent = p }
        func controlTextDidChange(_ n: Notification) { if let f = n.object as? NSSearchField, parent.text != f.stringValue { parent.text = f.stringValue } }
    }
}

// 分栏线：一条细线，左右各多出几个点可以抓；拖它改左边那一栏的宽度
struct Grip: View {
    @Binding var width: Double
    let range: ClosedRange<Double>
    var flip = false                   // 右栏的分栏线：往左拖是变宽
    @State private var hot = false
    @GestureState private var delta: CGFloat = 0
    var body: some View {
        Rectangle().fill(hot ? AnyShapeStyle(.tint) : AnyShapeStyle(.separator)).frame(width: hot ? 2 : 1)
            .ignoresSafeArea(edges: .top)
            .frame(width: 1)
            .overlay {
                Color.clear.frame(width: 9).contentShape(Rectangle())
                    .onHover { h in hot = h || delta != 0; if h { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .updating($delta) { g, state, _ in
                            let sign = flip ? -1.0 : 1.0
                            let clamped = min(range.upperBound, max(range.lowerBound, width + sign * g.translation.width))
                            state = (clamped - width) * sign
                        }
                        .onEnded { g in
                            width = min(range.upperBound, max(range.lowerBound, width + (flip ? -g.translation.width : g.translation.width)))
                            hot = false
                        })
            }
            .overlay {
                if delta != 0 {
                    Rectangle().fill(.tint).frame(width: 2).offset(x: delta).allowsHitTesting(false)
                }
            }
            .zIndex(2)
    }
}

// 三栏的排法：每一栏的宽度直接给定（没给宽度的那一栏拿剩下的），不去问各栏「你想要多大」。
// 用 HStack 时它每排一次都要反复量每一栏（阅读区那一栏很深，量一次就很贵），点一下、滚一下都卡。
private struct ColWidth: LayoutValueKey { static let defaultValue: CGFloat? = nil }
extension View { func col(_ w: Double?) -> some View { layoutValue(key: ColWidth.self, value: w.map { CGFloat($0) }) } }
struct Columns: SwiftUI.Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 1100, height: 700))
    }
    // 对齐线也不去问各栏（默认的做法会把每一栏再量一遍）
    func explicitAlignment(of guide: HorizontalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGFloat? { nil }
    func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGFloat? { nil }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let fixed = subviews.reduce(CGFloat(0)) { $0 + ($1[ColWidth.self] ?? 0) }
        let rest = max(0, bounds.width - fixed)
        var x = bounds.minX
        for v in subviews {
            let w = v[ColWidth.self] ?? rest
            v.place(at: CGPoint(x: x, y: bounds.minY), anchor: .topLeading, proposal: ProposedViewSize(width: w, height: bounds.height))
            x += w
        }
    }
}

// Dragging a divider only invalidates this layout. Keep the content values and
// RootView's toolbar outside the width state so every point does not rebuild them.
private struct RootColumnLayout<Sidebar: View, PaperList: View, Reader: View>: View {
    @ObservedObject var layout: Layout
    private var showSidebar: Bool { layout.showSidebar }
    let deskOnly: Bool
    let sidebar: Sidebar
    let paperList: PaperList
    let reader: Reader
    @AppStorage("sideWidth") private var sideW = 248.0
    @AppStorage("listWidth") private var listW = 320.0

    init(layout: Layout, deskOnly: Bool, @ViewBuilder sidebar: () -> Sidebar,
         @ViewBuilder paperList: () -> PaperList, @ViewBuilder reader: () -> Reader) {
        self.layout = layout
        self.deskOnly = deskOnly
        self.sidebar = sidebar()
        self.paperList = paperList()
        self.reader = reader()
    }

    var body: some View {
      GeometryReader { geometry in
        // Keep 304 pt for the full text column (200 text + 104 margins),
        // plus the inspector's 220 pt minimum and divider. Only the displayed
        // side/list widths compress; the user's preferred widths stay stored.
        let preferredSide = min(340, max(200, sideW))
        let preferredList = min(460, max(260, listW))
        let budget = Double(geometry.size.width) - 525 - (showSidebar ? 2 : 1)
        let sideMaximum = min(340, max(200, budget - 260))
        let displayedSide = min(preferredSide, sideMaximum)
        let listMaximum = min(460, max(260, budget - (showSidebar ? displayedSide : 0)))
        let displayedList = min(preferredList, listMaximum)
        Columns {
            // 左栏：贴边的平栏（不是浮起的面板），底色一直铺到窗口顶上；收起时向左滑出去
            if showSidebar {
                sidebar
                    .frame(width: displayedSide)
                    .background { LibraryStyle.sidebar.ignoresSafeArea(edges: .top) }
                    .transition(.move(edge: .leading))
                    .col(displayedSide).zIndex(3)
                Grip(width: Binding(get: { displayedSide }, set: { sideW = $0 }), range: 200...sideMaximum)
                    .transition(.offset(x: -(displayedSide + 1))).col(1).zIndex(3)
            }
            // Keep the library mounted. Its source task resets filters on appearance,
            // which would otherwise consume the first search or project selection.
            paperList
                .frame(width: displayedList)
                .background(LibraryStyle.sheet)
                .disabled(deskOnly).accessibilityHidden(deskOnly).allowsHitTesting(!deskOnly)
                .frame(width: deskOnly ? 0 : displayedList).clipped()
                .col(deskOnly ? 0 : displayedList).zIndex(2)
            if !deskOnly {
                Grip(width: Binding(get: { displayedList }, set: { listW = $0 }), range: 260...listMaximum).col(1).zIndex(2)
            }
            reader
        }
        .clipped()
      }
    }
}

struct RootView: View {
    @State private var inboxFocused = false
    @EnvironmentObject var store: Store
    let layout: Layout
    @EnvironmentObject var jobs: Jobs
    @EnvironmentObject var flags: Flags
    @EnvironmentObject var ratings: Ratings

    var body: some View {
        let _ = ReaderPhaseTrace.enabled ? ReaderPhaseTrace.mark("root.body", flag: layout.showSidebar) : ()
        RootColumnLayout(layout: layout, deskOnly: (store.onDesk && store.wideDesk) || (store.source == .inbox && inboxFocused)) {
            SidebarView(source: $store.source)
        } paperList: {
            if store.source == .inbox { InboxListView() }
            else { PaperListView(source: store.source ?? .library, selection: $store.selection, goTo: { store.source = $0 }) }
        } reader: {
            Group {
                if store.source == .inbox { InboxDetailView() }
                else if let row = store.selection {
                    ReaderView(row: row).id(row.id)
                } else if (store.source ?? .library) == .library, let c = store.collection(store.libCollection) {
                    CollectionPage(c: c).id(c.id)          // 没选文献、正看着某个主题或项目：右栏是它的页面
                } else if store.onDesk {
                    ReadingDesk()
                } else {
                    VStack(spacing: 14) {
                        Image(systemName: "book.pages").font(.system(size: 36, weight: .light))
                            .foregroundStyle(LibraryStyle.accent)
                        Text("选择文献").font(.reading(21, weight: .medium)).foregroundStyle(LibraryStyle.ink)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(LibraryStyle.paper)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .bottom) { NoticeBar() }
            .animation(.easeInOut(duration: 0.2), value: jobs.notice)
        }
        // 窗口自身的标题是「分组｜名称」，只在调度中心和窗口菜单里出现；工具栏上不显示（清单名在文献列表顶部）
        .onReceive(Inbox.shared.$presentation) { inboxFocused = $0 == .focus }
        .navigationTitle(store.windowTitle)
        .toolbar(removing: .title)
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                ListToggle()
                if store.source == .inbox { InboxPresentationPicker() }
            }
            // 没有打开文献时工具栏上只有搜索框；打开着时搜索框由阅读页排在它那一排按钮里（检查器开关的左边）
            if store.selection == nil || store.source == .inbox {
                ToolbarSpacer(.flexible)
                ToolbarItem { SearchBox(text: $store.query, placeholder: store.onDesk ? "搜索书库" : "搜索").frame(width: 190) }
            }
        }
        .overlay { BootOverlay() }
        .tint(LibraryStyle.accent)
        .modifier(SetupGuideHost())
        .modifier(ListDialogs())
        .task {
            await Engine.shared.boot()          // 服务由应用代理拉起，这里等它好了再读东西；三样一起读（列表由列表自己读）
            async let a: Void = store.loadSidebar()
            Task { await store.loadBrowse(); await store.loadCollections() }      // 左栏的研究项目、书、主题和项目：不挡着别的先出来
            Task { await Inbox.shared.loadStatus() }                              // 左栏「收件箱」后面的候选条数
            async let b: Void = jobs.refresh()
            async let c: Void = flags.load()
            async let d: Void = ratings.load()
            async let e: Void? = Player.shared?.loadRate()
            _ = await (a, b, c, d, e)
            if store.rows.isEmpty { await store.load(store.source ?? .library) }
            if jobs.activeCount > 0 || !jobs.waiting.isEmpty { jobs.watch() }
            // 自检（开发用）：READER_OPEN=文档 id，启动后直接打开那一篇（后台点不了窗口时用来截图核对）
            if let id = ProcessInfo.processInfo.environment["READER_OPEN"], let d = store.docs[id] { store.selection = Store.row(d) }
            // 自检（开发用）：READER_RATE=筛选档[,sort]，启动后直接套上等级筛选（和按等级排序）；后台打不开筛选菜单时核对用
            if let v = ProcessInfo.processInfo.environment["READER_RATE"] {
                let p = v.split(separator: ",")
                store.rateFilter = Int(p.first ?? "") ?? 0
                if p.count > 1 { store.libSort = "rating" }
            }
            // 自检（开发用）：READER_SOURCE=清单 id，启动后直接选中那份清单
            if let id = ProcessInfo.processInfo.environment["READER_SOURCE"], store.playlists.contains(where: { $0.id == id }) { store.source = .playlist(id) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in Task { await flags.load(); await ratings.load() } }
        .onReceive(NotificationCenter.default.publisher(for: Engine.booted)) { _ in
            Task { await store.loadSidebar(); await store.load(store.source ?? .library); await jobs.refresh(); await flags.load(); await ratings.load(); await Player.shared?.loadRate() }
        }
        .onChange(of: jobs.finished) { _, _ in Task { await store.loadSidebar(); await store.load(store.source ?? .library) } }
        // 别的设备的改动落进了本机：左栏、列表、主题、旗标与等级、语速跟着重读（打开着的那一篇由阅读页自己重读）
        .onReceive(NotificationCenter.default.publisher(for: SyncCenter.landed)) { n in
            guard let l = n.object as? SyncLanding else { return }
            Task {
                await store.syncLanded(l)
                if !l.docs.isEmpty || !l.marks.isEmpty { await flags.load(); await ratings.load() }
                if l.prefs.contains("rate") { await Player.shared?.loadRate() }
            }
        }
        // 换了一篇：这一篇最后的阅读位置要停 1.5 秒才上报，等它报完再写出
        .onChange(of: store.selection?.id) { _, _ in SyncCenter.shared.flush(after: 2) }
        // 把 PDF 拖进窗口：加入当前这份清单（不在清单里就进临时清单）
        .dropDestination(for: URL.self) { urls, _ in
            let pdfs = urls.filter { $0.pathExtension.lowercased() == "pdf" }
            guard !pdfs.isEmpty else { return false }
            let pl: String? = { if case .playlist(let id) = store.source { return id }; return nil }()
            Task { await jobs.addPDFs(pdfs, playlist: pl) }
            return true
        }
        // 一打开窗口，系统会把光标放进搜索框，随手敲的字就进去了：不要自动聚焦
        .task { try? await Task.sleep(for: .milliseconds(400)); NSApp.keyWindow?.makeFirstResponder(nil) }
        // 没做成的事：一条通知，不弹窗（不需要用户做决定）。连不上服务时由左栏原位显示
        .onChange(of: store.error) { _, e in if let e, !store.playlists.isEmpty { Toast.show(e, error: true); store.error = nil } }
    }
}

// 工具栏最左唯一的按钮：收起、显示左边的清单栏。位置不随开合变
struct ListToggle: View {
    @EnvironmentObject var layout: Layout
    var body: some View {
        Button { layout.toggleSidebar() } label: { Label(layout.showSidebar ? "隐藏边栏" : "显示边栏", systemImage: "sidebar.left") }
            .help(layout.showSidebar ? "隐藏边栏（⌃⌘S）" : "显示边栏（⌃⌘S）")
    }
}

// ----- 三种菜单，各只有一份定义 -----
// 清单菜单：左栏行的右键、中栏 ⋯ 的第一组用它。普通清单是改名、删除；临时清单是存成清单、清理；文献库和已归档没有
struct ListMenu: View {
    @EnvironmentObject var store: Store
    let source: Source
    var body: some View {
        switch source {
        case .playlist(let id):
            let p = store.lists.first { $0.id == id }
            Button("重命名清单…") { store.renaming = p }
            if let p {
                Button("转为主题…") { store.conversion = (p.id, p.name, "topic") }
                Button("转为项目…") { store.conversion = (p.id, p.name, "project") }
            }
            Button("删除清单…", role: .destructive) { store.deleting = p }
        case .temp:
            Button("保存为清单…") { store.askName = true }.disabled(store.tempIds.isEmpty)
            Button("清理临时文献…") { store.startClear() }
        case .library:
            if store.libCollection.isEmpty {
                Button("将当前条件保存为主题…") { store.newCollectionKind = "topic+rule" }.disabled(store.currentRule == nil)
            }
        case .archived, .recent, .inbox:
            EmptyView()
        }
    }
}

// 文献菜单：文献行的右键、在读区的右键、阅读区顶栏的 ⋯、菜单栏「文献」都是这一份。
// 四组：状态｜归属｜生成｜引用与文件。右键和 ⋯ 里做不了的不出现；菜单栏里（bar）全部列出，做不了的禁用
struct PaperMenu: View {
    @EnvironmentObject var store: Store
    @EnvironmentObject var flags: Flags
    @EnvironmentObject var ratings: Ratings
    let row: Row?
    let source: Source?
    var bar = false
    let make: (String) -> Void          // 生成阅读稿（bilingual）／摘要（summary）

    var body: some View {
        let live = row.flatMap { r in store.rows.first { $0.id == r.id } } ?? row
        let done = live?.state == "done"
        let none = row == nil
        if let r = live, store.isPlanned(r) {
            Button("从待读中移除") { store.removeFromPlan(r) }
        } else if bar || (source != .archived && !done) {
            Button("加入待读") { if let r = live { store.planFromList([r]) } }
                .disabled(source == .archived || live.map { !store.canPlan($0) } ?? true)
        }
        Button(done ? "标为未读" : "标为已读") { if let r = row { Task { await store.mark(r, done ? "unread" : "done", source: source ?? .library) } } }
            .disabled(none)
        Picker("旗标", selection: Binding(get: { row.flatMap { flags.key(of: $0) } ?? "" }, set: { v in if let r = row { flags.set(r, v.isEmpty ? nil : v) } })) {
            Text("无").tag("")
            ForEach(Flags.all, id: \.key) { f in Label { Text(f.name) } icon: { Flags.dot(f.color) }.tag(f.key) }
        }
        .disabled(none)
        Picker("等级", selection: Binding(get: { row.map { ratings.level($0) } ?? 0 }, set: { v in if let r = row { ratings.set(r, v) } })) {
            Text("无").tag(0)
            ForEach(1...3, id: \.self) { n in Text(Ratings.names[n]).tag(n) }
        }
        .disabled(none)
        Divider()
        if let pid = row?.paperId, !(store.topics.isEmpty && store.projects.isEmpty) {
            Menu("添加到主题或项目") { CollectionPicker { id in Task { await store.addPapers([pid], to: id) } } }
            if source == .library, let c = store.collection(store.libCollection) {
                Button("从「\(c.name)」中移除") { Task { await store.removePaper(pid, from: c.id) } }
            }
        }
        Menu("添加到清单") {
            Button(Store.tempName) { if let r = row { Task { await store.add(r, to: nil) } } }.keyboardShortcut(bar ? KeyboardShortcut("d", modifiers: .command) : nil)
            if !store.lists.isEmpty { Divider() }
            // 已经在里面的清单打勾（再点不会重复加）
            ForEach(store.lists) { p in
                if let d = row?.docId, p.items.contains(d) { Toggle(p.name, isOn: .constant(true)) }
                else { Button(p.name) { if let r = row { Task { await store.add(r, to: p.id) } } } }
            }
        }
        .disabled(none)
        let canRemove = row.map { store.removable($0, from: source) } ?? false
        if bar || canRemove { Button("从此清单移除") { if let r = row, let s = source { Task { await store.remove(r, from: s) } } }.disabled(!canRemove) }
        if source == .archived { Button("取消归档") { if let r = row { Task { await store.unarchive(r) } } }.disabled(none) }
        else if bar || row?.docId != nil { Button("归档") { if let r = row { Task { await store.archive(r, source: source ?? .library) } } }.disabled(row?.docId == nil) }
        let canDraft = row?.paperId != nil && row?.hasDraft == false && row?.hasPDF == true
        let canSum = row?.paperId != nil && row?.hasSummary == false
        // 朗读语音生成完了就不列「生成」（重新生成在打开后的朗读选项与「重新生成」一组）
        let audioDone = row?.docId.flatMap { store.audioReady[$0] }.map { $0 >= 100 } ?? false
        let canAudio = (row?.docId != nil || row?.paperId != nil) && !audioDone
        if bar || canDraft || canSum || canAudio { Divider() }
        if bar || canDraft { Button("生成阅读稿…") { make("bilingual") }.disabled(!canDraft) }
        if bar || canSum { Button("生成速读稿…") { make("summary") }.disabled(!canSum) }
        // 整篇的语音先合成好（照这篇现在的朗读设置）
        if bar || canAudio { Button("生成朗读语音…") { if let r = row { Task { store.audioAsk = await AudioPrebuild.ask([r]) } } }.disabled(!canAudio) }
        // 收件箱：以后有新文献引用这一篇，就出现在候选里
        if let pid = row?.paperId {
            Button("追踪引用这篇的新文献") { Task { if let e = await Inbox.shared.addSource(kind: "cites", value: pid) { Toast.show(e, error: true) } else { Toast.show("已添加到收件箱的来源") } } }
        }
        if bar || row?.paperId != nil {
            Divider()
            Menu("复制引用") {
                Button("APA") { if let pid = row?.paperId { Cite.copy(pid, "apa") } }
                Button("BibTeX") { if let pid = row?.paperId { Cite.copy(pid, "bibtex") } }
            }
            .disabled(row?.paperId == nil)
            Button("在访达中显示") { if let pid = row?.paperId { Cite.reveal(pid, pdf: false) } }.disabled(row?.paperId == nil)
            if bar || row?.hasPDF == true { Button("用默认应用打开 PDF") { if let pid = row?.paperId { Cite.reveal(pid, pdf: true) } }.disabled(row?.paperId == nil || row?.hasPDF != true) }
        }
    }
}

// 清单的对话框：挂在窗口上，列表收起（专心读）时从菜单栏点也弹得出来
struct ListDialogs: ViewModifier {
    @EnvironmentObject var store: Store
    @EnvironmentObject var jobs: Jobs
    @State private var name = ""
    @State private var group = ""
    @State private var english = ""
    @State private var naming = false
    @State private var collectionName = ""
    @State private var clearNotes = false
    @State private var clearPasted = false

    func body(content: Content) -> some View {
        content
            .alert("新建清单", isPresented: $store.creating) {
                TextField("名称", text: $name)
                TextField("分组（选填）", text: $group)
                TextField("英文名（选填）", text: $english)
                Button("取消", role: .cancel) {}
                Button("新建") {
                    let n = name.trimmingCharacters(in: .whitespaces)
                    if !n.isEmpty { Task { if let id = await store.createList(n, group: group.trimmingCharacters(in: .whitespaces), en: english.trimmingCharacters(in: .whitespaces)) { store.source = .playlist(id) } } }
                }
            }
            .onChange(of: store.creating) { _, v in if v { name = ""; group = ""; english = "" } }
            .alert("转换「\(store.conversion?.name ?? "")」", isPresented: Binding(get: { store.conversion != nil }, set: { if !$0 { store.conversion = nil } }), presenting: store.conversion) { item in
                Button("转为" + (CollectionInfo.kindNames[item.kind] ?? "集合")) { Task { await store.convertCollection(item) } }
                Button("取消", role: .cancel) {}
            } message: { item in
                if item.kind == "list" {
                    Text("清单显示手动加入的本地文档。书库关联、自动匹配条件、说明和综述会保留，转回主题或项目即可查看。不会复制或删除文献。")
                } else {
                    Text("直接更改这个清单的类型，不另建副本。主题与项目只统计书库内的文献。未关联书库的文档仍在原清单记录中，转回清单即可查看。")
                }
            }
            .alert("重命名清单", isPresented: Binding(get: { store.renaming != nil }, set: { if !$0 { store.renaming = nil } })) {
                TextField("名称", text: $name)
                TextField("分组（选填）", text: $group)
                TextField("英文名（选填）", text: $english)
                Button("取消", role: .cancel) {}
                Button("重命名") {
                    let n = name.trimmingCharacters(in: .whitespaces), g = group.trimmingCharacters(in: .whitespaces), e = english.trimmingCharacters(in: .whitespaces)
                    if let p = store.renaming, !n.isEmpty, n != p.nm || g != p.grp || e != p.english { Task { await store.renameList(p.id, n, group: g, en: e) } }
                }
            }
            .onChange(of: store.renaming) { _, p in if let p { name = p.nm; group = p.grp; english = p.english } }
            .confirmationDialog("删除「\(store.deleting?.name ?? "")」？", isPresented: Binding(get: { store.deleting != nil }, set: { if !$0 { store.deleting = nil } }), titleVisibility: .visible) {
                Button("删除", role: .destructive) { if let p = store.deleting { store.deletedCollections.insert(p.id); Task { await store.deleteList(p.id); if store.playlists.contains(where: { $0.id == p.id }) { store.deletedCollections.remove(p.id) } else if store.libCollection == p.id { store.libCollection = "" }; await store.loadCollections() } } }
                Button("取消", role: .cancel) {}
            } message: { Text(store.collection(store.deleting?.id ?? "").map { $0.kind != "list" } == true ? "仅删除该\(CollectionInfo.kindNames[store.collection(store.deleting?.id ?? "")?.kind ?? ""] ?? "集合")及其\(store.collection(store.deleting?.id ?? "")?.kind == "project" ? "备忘" : "说明")与属性，文献和笔记不受影响。" : "仅删除清单，其中 \(store.deleting?.count ?? 0) 篇文献和笔记不受影响。") }
            .alert("保存为清单", isPresented: $naming) {
                TextField("清单名称", text: $name)
                Button("取消", role: .cancel) {}
                Button("保存") {
                    let n = name.trimmingCharacters(in: .whitespaces)
                    guard !n.isEmpty else { return }
                    Task { if let id = await store.convertTemp(name: n) { await store.loadSidebar(); store.source = .playlist(id) } }
                }
            } message: { Text("将移入 \(store.tempIds.count) 篇文献，并清空临时清单。") }
            .onChange(of: store.askName) { _, v in if v { name = ""; naming = true; store.askName = false } }
            .alert(store.newCollectionKind == "project" ? "新建项目" : store.newCollectionKind == "topic+rule" ? "将当前条件保存为主题" : "新建主题",
                   isPresented: Binding(get: { store.newCollectionKind != nil }, set: { if !$0 { store.newCollectionKind = nil } })) {
                TextField("名称", text: $collectionName)
                Button("取消", role: .cancel) { collectionName = "" }
                Button(store.newCollectionKind == "topic+rule" ? "保存" : "新建") {
                    let n = collectionName.trimmingCharacters(in: .whitespaces), k = store.newCollectionKind ?? "topic"
                    collectionName = ""
                    guard !n.isEmpty else { return }
                    let rule = k == "topic+rule" ? store.currentRule : nil
                    Task { await store.createCollection(name: n, kind: k == "project" ? "project" : "topic", rule: rule) }
                }
            } message: {
                Text(store.newCollectionKind == "topic+rule" ? "书库新增的文献若符合这些条件，将自动归入该主题。" : store.newCollectionKind == "project" ? "项目由一组文献及其状态、目标期刊和进展记录组成。" : "主题由一组文献和一页说明组成；文献可手动添加，也可按条件自动匹配。")
            }
            .confirmationDialog(store.batch.map { "为 \($0.ids.count) 篇文献生成" + ($0.kind == "bilingual" ? "阅读稿" : $0.kind == "overview" ? "概览" : "速读稿") } ?? "", isPresented: Binding(get: { store.batch != nil }, set: { if !$0 { store.batch = nil } }), titleVisibility: .visible) {
                if let b = store.batch {
                    Button("生成") {
                        let titles = Dictionary(store.rows.compactMap { r in r.paperId.map { ($0, r.title) } }, uniquingKeysWith: { a, _ in a })
                        Task { await jobs.startBatch(b.kind, papers: b.ids, titles: titles.filter { b.ids.contains($0.key) }) }
                    }
                    Button("取消", role: .cancel) {}
                }
            } message: { Text("DeepSeek 按用量计费。") }
            .confirmationDialog(store.audioAsk.map { AudioPrebuild.title($0) } ?? "", isPresented: Binding(get: { store.audioAsk != nil }, set: { if !$0 { store.audioAsk = nil } }), titleVisibility: .visible) {
                if let a = store.audioAsk, !a.docs.isEmpty {
                    if a.regenerate { Button("重新生成") { Task { await jobs.regenerateAudio(a.docs) } } }
                    else { Button("生成") { Task { await jobs.startBatch("audio", papers: a.docs, titles: a.titles) } } }
                    Button("取消", role: .cancel) {}
                } else { Button("确定", role: .cancel) {} }
            } message: { Text(store.audioAsk.map { AudioPrebuild.message($0) } ?? "") }
            .sheet(isPresented: Binding(get: { store.clearPlan != nil }, set: { if !$0 { store.clearPlan = nil } })) {
                let p = store.clearPlan ?? [:]
                let plain = p["plain"] as? Int ?? 0, noted = p["noted"] as? Int ?? 0, pasted = p["pasted"] as? Int ?? 0
                VStack(alignment: .leading, spacing: 12) {
                    Text("清理临时文献").font(.headline)
                    Text("移除未归入任何清单的文献，源文件不受影响。").font(.system(size: 12.5)).foregroundStyle(.secondary)
                    Text("可清理：\(plain) 篇").font(.system(size: 13))
                    Toggle("包括含笔记或对话的 \(noted) 篇（笔记和对话将一并删除）", isOn: $clearNotes).disabled(noted == 0)
                    Toggle("包括由粘贴文本创建的 \(pasted) 篇（不可恢复）", isOn: $clearPasted).disabled(pasted == 0)
                    HStack {
                        Spacer()
                        Button("取消") { store.clearPlan = nil }.keyboardShortcut(.cancelAction)
                        Button("清理") {
                            let n = clearNotes, q = clearPasted; store.clearPlan = nil
                            Task { if let r = await store.clearTemp(dry: false, withNotes: n, withPasted: q) { Toast.show("已清理 \(r["removed"] as? Int ?? 0) 篇") } }
                        }
                        .disabled(plain == 0 && !(clearNotes && noted > 0) && !(clearPasted && pasted > 0))
                    }
                }
                .padding(20).frame(width: 460)
                .onAppear { clearNotes = false; clearPasted = false }
            }
            // 生成综述、出处两个窗口挂在窗口上：出处窗里「打开文献」会先让主题页消失，窗口不能跟着没
            .sheet(isPresented: $store.askReview) { if let c = store.collection(store.libCollection) { ReviewSheet(c: c) } }
            .sheet(item: $store.shownSource) { SourceSheet(s: $0) }
    }
}

// ----- 左栏：阅读桌、文献库、项目与清单 -----
struct SidebarView: View {
    @EnvironmentObject var store: Store
    @EnvironmentObject var jobs: Jobs
    @Binding var source: Source?
    private var deskSelected: Bool { store.onDesk && store.wideDesk }
    @ObservedObject var inbox = Inbox.shared
    // 文献库里正看着的是某个主题、项目、研究项目或图书（左栏有它自己的一行亮着）
    var inside: Bool { !store.libCollection.isEmpty || !store.libBook.isEmpty || store.libProjects.count == 1 }
    var body: some View {
        VStack(spacing: 0) {
            Button { store.showDesk() } label: {
                HStack(spacing: 9) {
                    Image(systemName: deskSelected ? "sun.horizon.fill" : "sun.horizon")
                        .font(.system(size: 14, weight: .medium)).frame(width: 18)
                    Text("阅读桌").font(.system(size: 14, weight: .semibold))
                    Spacer()
                }
                .padding(.horizontal, 9).frame(height: 36)
                .foregroundStyle(LibraryStyle.accent)
                .background(LibraryStyle.accent.opacity(deskSelected ? 0.13 : 0), in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).help("阅读桌（⌘0）")
            .accessibilityAddTraits(deskSelected ? .isSelected : [])
            .padding(.horizontal, 8).padding(.top, 11).padding(.bottom, 9)
            LibraryStyle.rule.frame(height: 1).padding(.horizontal, 16)
            groups
        }
    }

    private var groups: some View {
        List(selection: Binding(
            get: { source == .library && (inside || deskSelected) ? nil : source },
            set: { new in
                guard let new else { return }
                // 从收件箱点回来也当场清：等列表出现后再清，上一个主题的页面会先闪出来
                if new == .library { store.showDesk(wide: false) }
                else { source = new }
            })) {
            Section("书库") {
                SideItem(name: "全部文献", icon: "books.vertical", count: store.libraryTotal).tag(Source.library)
                SideItem(name: "最近阅读", icon: "clock", count: store.recentIds.count).tag(Source.recent)
                BrowseTree(source: $source)
                SideItem(name: "收件箱", icon: "tray", count: inbox.unread).tag(Source.inbox)
            }
            CollectionSections(source: $source)
            Section("清单") {
                SideItem(name: Store.tempName, icon: "tray", count: store.tempIds.count).tag(Source.temp)
                    .contextMenu { ListMenu(source: .temp) }
                ForEach(store.lists) { p in
                    SideItem(name: p.name, icon: "list.bullet", count: p.count).tag(Source.playlist(p.id))
                        .contextMenu { ListMenu(source: .playlist(p.id)) }
                }
                .onMove { from, to in Task { await store.moveLists(from: from, to: to) } }
                SideItem(name: "已归档", icon: "archivebox", count: store.archived.count).tag(Source.archived)
            }
        }
        .listStyle(.sidebar).scrollContentBackground(.hidden)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                if store.sidebarLoading {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在加载…").font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(10)
                } else if let e = store.sidebarError {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(e, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.secondary)
                        Button("重试") { Task { await store.loadSidebar(); await store.load(store.source ?? .library) } }.controlSize(.small)
                    }
                    .padding(10)
                }
                // 有生成在做或在排队时出现一行「处理中」，点开逐篇看进度、取消
                JobsRow()
                HStack {
                    Menu {
                        Button("新建清单…") { store.creating = true }
                        Button("从文件夹新建清单…") { Task { await store.folderPlaylist() } }
                        Button("导入 PDF…") { jobs.pickPDFs(playlist: { if case .playlist(let id) = source { return id }; return nil }()) }
                    } label: { Image(systemName: "plus").font(.system(size: 13)).foregroundStyle(.secondary).frame(width: 22, height: 22) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("新建或导入")
                    Spacer()
                    SettingsLink { Image(systemName: "gearshape").font(.system(size: 14)).frame(width: 24, height: 24) }
                        .buttonStyle(.plain).foregroundStyle(.secondary).help("设置").accessibilityLabel("设置")
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
            }
            // 底部这一条要盖住下面滚动的清单（不铺底色的话，「处理中」和「＋」会叠在清单上）；底色和左栏一样
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(LibraryStyle.sidebar)
            .overlay(alignment: .top) { Divider().opacity(0.6) }
        }
    }
}

// ----- 中栏：文献列表。标题区三行，四种来源下结构一样：清单名 + 筛选 + 清单操作｜副标题（篇数或筛选）｜搜索 -----
struct PaperListView: View {
    @EnvironmentObject var store: Store
    @EnvironmentObject var jobs: Jobs
    @EnvironmentObject var flags: Flags
    @EnvironmentObject var ratings: Ratings
    let source: Source
    @Binding var selection: Row?
    let goTo: (Source) -> Void
    @AppStorage("libraryRowMode") private var rowMode = "original"
    @State private var showFilters = false
    @State private var filterPage = LibraryFilterPage.tags
    @State private var searchTask: Task<Void, Never>?
    @State private var overviewMissing: [String] = []           // 有速读稿、还没有概览的库 id（「生成概览 · N 篇」用）
    @State private var speechReady: [String: Double] = [:]      // 文档 id → 语音备好的百分比（「生成朗读语音 · N 篇」用）
    @State private var speechEpoch = 0                          // 换了语音服务商或整理过：重问各篇语音备好多少

    var byRate: Bool { source == .library ? store.libSort == "rating" : store.listByRate }
    var shown: [Row] {
        let out = store.rows.filter { r in
            if !store.flagFilter.isEmpty, flags.key(of: r) != store.flagFilter { return false }
            if store.rateFilter != 0 { let l = ratings.level(r); if store.rateFilter == 1 ? l == 0 : l < store.rateFilter { return false } }
            guard source != .library else { return true }
            switch store.listRead {
            case 1: return r.state == nil || r.state == "unread" || r.state == "new"
            case 2: return r.state == "reading"
            case 3: return r.state == "done"
            default: return true
            }
        }
        // 上次阅读新到旧（A14）：没读过的排在后面，保持原来的先后
        if source != .library, source != .recent, store.listByRead, !store.listByRate {
            func at(_ r: Row) -> String { r.docId.flatMap { store.docs[$0]?.read_at } ?? "" }
            return out.enumerated().sorted { at($0.element) != at($1.element) ? at($0.element) > at($1.element) : $0.offset < $1.offset }.map { $0.element }
        }
        // 等级高到低：同一级里保持原来的先后
        guard byRate, !ratings.map.isEmpty else { return out }
        return out.enumerated().map { (ratings.level($0.element), $0.offset, $0.element) }.sorted { $0.0 != $1.0 ? $0.0 > $1.0 : $0.1 < $1.1 }.map { $0.2 }
    }
    var active: Bool { store.filtered(for: source) }
    // 只有在某份清单里、没在搜索也没在筛选时才能拖动排序
    var movable: Bool { if case .playlist = source { return store.query.isEmpty && !active && !store.listByRate && !store.listByRead }; return false }
    var moreLabel: String { store.loading ? "正在加载…" : "\(store.rows.count) / \(store.libMatched)" }
    var countLabel: String {
        if source == .library {
            if !store.libNeedsAll { return "\(store.libMatched.formatted())" }
            if !store.libComplete { return "加载中…" }
        }
        return "\(shown.count.formatted())"
    }
    // 多选（A10）：按住 ⌘ 或 ⇧ 点。只选一篇时照旧是打开它；选了两篇以上，阅读区不动，底下出操作条
    @State private var picked = Set<Row>()
    var pickBinding: Binding<Set<Row>> {
        Binding(get: { picked.count > 1 ? picked : Set(selection.map { [$0] } ?? []) },
                set: { new in
                    if new.count > 1 { picked = new } else { picked = []; if let one = new.first { selection = one } }
                })
    }
    var pickedRows: [Row] { shown.filter { picked.contains($0) } }
    // 多选时能做的事：底下的操作条和右键菜单用同一份
    @ViewBuilder var batchActions: some View {
        if source != .archived {
            Button("加入待读") { store.planFromList(pickedRows) }
                .disabled(!pickedRows.contains { store.canPlan($0) && !store.isPlanned($0) })
        }
        Menu("旗标") {
            ForEach(Flags.all, id: \.key) { f in Button { flags.setMany(pickedRows, f.key, store: store) } label: { Label { Text(f.name) } icon: { Flags.dot(f.color) } } }
            Divider()
            Button("移除旗标") { flags.setMany(pickedRows, nil, store: store) }
        }
        Menu("等级") {
            ForEach((1...3).reversed(), id: \.self) { n in Button(Ratings.names[n]) { ratings.setMany(pickedRows, n, store: store) } }
            Divider()
            Button("清除等级") { ratings.setMany(pickedRows, 0, store: store) }
        }
        Menu("阅读状态") {
            Button("标为已读") { let rows = pickedRows; Task { await store.markMany(rows, "done", source: source) } }
            Button("标为未读") { let rows = pickedRows; Task { await store.markMany(rows, "unread", source: source) } }
        }
        Divider()
        Menu("添加到清单") {
            Button(Store.tempName) { let rows = pickedRows; Task { await store.addMany(rows, to: nil) } }
            if !store.lists.isEmpty { Divider() }
            ForEach(store.lists) { p in Button(p.name) { let rows = pickedRows; Task { await store.addMany(rows, to: p.id) } } }
        }
        let pids = pickedRows.compactMap { $0.paperId }
        if !(store.topics.isEmpty && store.projects.isEmpty) {
            Menu("添加到主题或项目") { CollectionPicker { id in Task { await store.addPapers(pids, to: id) } } }.disabled(pids.isEmpty)
        }
        Divider()
        Menu("复制引用") {
            Button("APA · \(pids.count) 篇") { Task { await store.copyCitations(pids, format: "apa") } }
            Button("BibTeX · \(pids.count) 篇") { Task { await store.copyCitations(pids, format: "bibtex") } }
        }
        .disabled(pids.isEmpty)
    }
    var batchBar: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 10) {
                Text("已选 \(pickedRows.count) 篇").font(.system(size: 12, weight: .medium)).lineLimit(1).fixedSize()
                Spacer(minLength: 4)
                Menu("操作") { batchActions }.menuStyle(.borderlessButton).fixedSize()
                Button("全选") { Task { await pickAll() } }.fixedSize().help(source == .library && !store.libComplete ? "符合当前条件的全部 \(store.libMatched) 篇（需先加载完整列表）" : "列表中的全部文献")
                Button("取消选择") { picked = [] }.fixedSize()
            }
            .controlSize(.small)
            .padding(.horizontal, 14).padding(.vertical, 7)
        }
        .background(.bar)
    }
    // 全选符合条件的全部：文献库先把没读进来的几页读完
    func pickAll() async {
        if source == .library, !store.libComplete { await store.loadAll() }
        picked = Set(shown)
    }
    var noDraft: [String] { shown.filter { !$0.hasDraft && $0.hasPDF }.compactMap { $0.paperId } }
    var noSummary: [String] { shown.filter { !$0.hasSummary }.compactMap { $0.paperId } }
    // 语音还不完整的：开过的看内核的覆盖率，没开过的文献一定还没有
    var noAudio: [Row] { shown.filter { r in r.docId.map { (speechReady[$0] ?? 0) < 100 } ?? (r.paperId != nil) } }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 8) {
                    ListName(source: source)
                    Text(countLabel).font(.system(size: 12.5)).monospacedDigit()
                        .foregroundStyle(active || !store.query.isEmpty ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                        .lineLimit(1).fixedSize().accessibilityLabel(countLabel + " 篇")
                    Spacer(minLength: 0)
                    Button { showFilters.toggle() } label: {
                        ListName.icon(active ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                            .foregroundStyle(active ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                            .frame(width: 26, height: 26).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("筛选、排序与列表显示").accessibilityLabel("筛选、排序与列表显示")
                    .accessibilityIdentifier("library.filters")
                    .popover(isPresented: $showFilters, arrowEdge: .trailing) {
                        LibraryFilterPanel(source: source, countLabel: countLabel, page: $filterPage, rowMode: $rowMode) {
                            showFilters = false
                        }
                    }
                    // 清单操作：对这份清单本身（改名、删除、存成清单、清理）和对列表里这些文献（批量生成）
                    Menu {
                        ListMenu(source: source)
                        if source == .temp || { if case .playlist = source { return true }; return false }() { Divider() }
                        Button("生成阅读稿 · \(noDraft.count) 篇…") { store.batch = ("bilingual", noDraft) }.disabled(noDraft.isEmpty)
                        Button("生成速读稿 · \(noSummary.count) 篇…") { store.batch = ("summary", noSummary) }.disabled(noSummary.isEmpty)
                        Button("生成概览 · \(overviewMissing.count) 篇…") { store.batch = ("overview", overviewMissing) }.disabled(overviewMissing.isEmpty)
                        Button("生成朗读语音 · \(noAudio.count) 篇…") { let rows = noAudio; Task { store.audioAsk = await AudioPrebuild.ask(rows) } }.disabled(noAudio.isEmpty)
                    } label: { ListName.icon("ellipsis.circle").foregroundStyle(.secondary) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("更多操作")
                    // 列表换了、或有工作做完（可能刚生成了语音），重问一次各篇的语音覆盖率
                    .onReceive(SpeechCatalog.shared.$tidied) { speechEpoch = $0 }
                    .task(id: shown.compactMap { $0.docId }.joined(separator: ",") + "|\(jobs.finished)|\(speechEpoch)") {
                        let ids = shown.compactMap { $0.docId }
                        let r = await AudioPrebuild.ready(ids)
                        if !Task.isCancelled { speechReady = r; store.audioReady.merge(r) { $1 } }
                    }
                    // 同样的时机，问一次哪些有速读稿、还没有概览
                    .task(id: shown.filter { $0.hasSummary }.compactMap { $0.paperId }.joined(separator: ",") + "|\(jobs.finished)") {
                        let ids = shown.filter { $0.hasSummary }.compactMap { $0.paperId }
                        struct Missing: Decodable { let ids: [String] }
                        let r = ids.isEmpty ? [] : ((try? await API.post(Missing.self, "paperlib/overview/missing", body: ["paper_ids": ids]))?.ids ?? [])
                        if !Task.isCancelled { overviewMissing = r }
                    }
                }
                if active { FilterChips(source: source) }
            }
            .padding(.horizontal, 20).padding(.vertical, 17)
            LibraryStyle.rule.frame(height: 1)
            // 主题或项目里固定的一行：回到它的页面（右栏）。不在列表里，不随列表滚动
            if source == .library, let c = store.collection(store.libCollection) { CollectionPin(c: c, on: selection == nil) { picked = []; selection = nil } }
            List(selection: pickBinding) {
              ForEach(shown) { r in
                RowView(row: r, mode: rowMode).tag(r)
                    .listRowInsets(EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 10))
                    .contextMenu {
                        if pickedRows.count > 1, picked.contains(r) { Text("已选 \(pickedRows.count) 篇"); batchActions }
                        else {
                            if source == .library && (!r.tags.isEmpty || !r.projects.isEmpty) {
                                Menu("按标签或所属项目筛选") {
                                    ForEach(r.tags, id: \.self) { value in
                                        Toggle(value, isOn: Binding(get: { store.libTags.contains(value) }, set: { _ in
                                            store.toggle(\.libTags, value)
                                            filterPage = .tags
                                            showFilters = true
                                        }))
                                    }
                                    if !r.tags.isEmpty && !r.projects.isEmpty { Divider() }
                                    ForEach(r.projects, id: \.self) { value in
                                        Toggle(value, isOn: Binding(get: { store.libProjects.contains(value) }, set: { _ in
                                            store.toggle(\.libProjects, value)
                                            filterPage = .projects
                                            showFilters = true
                                        }))
                                    }
                                }
                            }
                            PaperMenu(row: r, source: source, make: { k in if let pid = r.paperId { store.batch = (k, [pid]) } })
                        }
                    }
              }
              .onMove(perform: movable ? { from, to in if case .playlist(let id) = source { Task { await store.move(in: id, from: from, to: to) } } } : nil)
              if source == .library, !store.libNeedsAll, store.rows.count < store.libMatched {
                  Button { Task { await store.loadMore() } } label: {
                      Text(moreLabel).font(.system(size: 12)).foregroundStyle(.tint).frame(maxWidth: .infinity).padding(.vertical, 8)
                  }
                  .buttonStyle(.plain)
                  .onAppear { Task { await store.loadMore() } }       // 卷到底自己接着读
              }
            }
            .listStyle(.inset).scrollContentBackground(.hidden)
            // 选了两篇以上：底下出一条，一起标（A10）
            .safeAreaInset(edge: .bottom, spacing: 0) { if pickedRows.count > 1 { batchBar } }
            .onChange(of: source) { _, _ in picked = []; showFilters = false }
            .onChange(of: store.onDesk) { _, onDesk in if onDesk { picked = [] } }
            .onChange(of: [store.libCollection, store.libBook]) { _, _ in picked = [] }
            .onChange(of: shown.count) { _, _ in if picked.count > 1 { let left = Set(pickedRows); if left.count != picked.count { picked = left.count > 1 ? left : [] } } }
            // 选中一篇后按 1、2、3 定等级，按 0 取消（只在列表有焦点时，不抢搜索框的字）
            .onKeyPress(characters: CharacterSet(charactersIn: "0123"), phases: .down) { k in
                guard k.modifiers.isEmpty, let r = selection, let n = Int(k.characters) else { return .ignored }
                ratings.set(r, n); return .handled
            }
            .overlay {
                if store.rows.isEmpty && (store.loading || (source == .library && store.sidebarLoading)) { ProgressView() }
                else if shown.isEmpty { Hint(title: "暂无文献") }
            }
        }
        // 换一份清单：筛选全部清掉（排序留着），免得带着上一份的筛选看不到东西
        .task(id: source) {
            guard !Task.isCancelled, (store.source ?? .library) == source else { return }
            if store.keepFiltersOnce { store.keepFiltersOnce = false } else { store.clearAllFilters(); store.query = "" }
            await Engine.shared.waitReady()
            guard Engine.shared.ready, !Task.isCancelled, (store.source ?? .library) == source else { return }
            await store.load(source)
        }
        // 文献库里按旗标筛选：把全部读进来再筛，筛出来的才是全库的
        .task(id: [store.flagFilter, String(store.rateFilter), store.libSort, source == .library ? "lib" : "", String(store.libMatched)] + store.libFilterKey) {
            if source == .library, store.libNeedsAll {
                while store.loading, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(150)) }
                await store.loadAll()
            }
        }
        .onChange(of: [store.libSort] + store.libFilterKey) { _, _ in if source == .library { Task { await store.load(.library) } } }
        // 搜索边打边找（停手 0.35 秒后）。用 onChange：刚出现时不多发一次
        .onChange(of: store.query) { _, _ in
            if store.query.isEmpty, store.libSort == "year_desc" { store.libSort = "" }      // 「年份新到旧」不搜索时就是默认
            searchTask?.cancel()
            // 等的这 0.35 秒里可能已经换了清单：那就不再载入原来那份，免得旧清单的行盖到新清单上
            searchTask = Task { try? await Task.sleep(for: .milliseconds(350)); if !Task.isCancelled, (store.source ?? .library) == source { await store.load(source) } }
        }
    }
}

// 列表标题只占一行，悬停可见完整名称。集合的完整题名还显示在概览页。
struct ListName: View {
    @EnvironmentObject var store: Store
    let source: Source
    // 列表右上角两个菜单按钮的图标：菜单按钮不理会字号，所以直接给一张定好大小的图（17 点，和顶栏的图标差不多大）
    static func icon(_ name: String, size: CGFloat = 17) -> Image {
        let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: size, weight: .regular))
        img?.isTemplate = true
        return img.map { Image(nsImage: $0) } ?? Image(systemName: name)
    }
    var body: some View {
        let p: Playlist? = { if case .playlist(let id) = source { return store.playlists.first { $0.id == id } }; return nil }()
        let collection = source == .library ? store.collection(store.libCollection) : nil
        let full = p?.nm ?? collection?.name ?? store.name(of: source)
        let name = collection?.kind == "project" ? (full.components(separatedBy: "｜").first ?? full) : full
        let detail = [p?.grp, full, p?.english].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
        Text(name.isEmpty ? full : name).font(.system(size: 17, weight: .semibold))
            .foregroundStyle(LibraryStyle.ink).lineLimit(1).help(detail).accessibilityLabel(detail)
    }
}

struct RowView: View {
    @EnvironmentObject var flags: Flags
    @EnvironmentObject var ratings: Ratings
    @EnvironmentObject var store: Store
    let row: Row
    let mode: String
    // 命中片段（A4）：命中的字加粗
    var snippet: AttributedString? {
        guard !store.query.isEmpty, let raw = row.paperId.flatMap({ store.snippets[$0] }), !raw.isEmpty else { return nil }
        var out = AttributedString()
        for (i, part) in raw.replacingOccurrences(of: "\n", with: " ").components(separatedBy: "[[").enumerated() {
            if i == 0 { out += AttributedString(part); continue }
            let two = part.components(separatedBy: "]]")
            var hit = AttributedString(two[0]); hit.font = .system(size: 11, weight: .semibold); hit.foregroundColor = .primary
            out += hit
            if two.count > 1 { out += AttributedString(two.dropFirst().joined(separator: "]]")) }
        }
        return out
    }
    var meta: String {
        // 书的进度按读完的章数算（K6）
        let read = row.chapters > 0 ? "已读 \(row.chaptersDone) / \(row.chapters) 章"
            : row.state == "done" ? "已读" : row.state == "reading" ? (row.progress > 0 ? "已读 \(row.progress)%" : "在读") : ""
        return [row.byline, row.hasDraft ? "" : (row.hasPDF ? "仅有 PDF" : "无全文"), read].filter { !$0.isEmpty }.joined(separator: " · ")
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if mode == "full" { Kicker(text: row.journal, size: 10) }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if let c = flags.color(row) {
                    Circle().fill(c).frame(width: 7, height: 7).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                }
                Text(mode == "chinese" ? (row.displayChinese ?? row.title) : row.title)
                    .font(.system(size: 13.5, weight: .medium)).lineSpacing(2)
                    .lineLimit(mode == "full" ? nil : 3).fixedSize(horizontal: false, vertical: true)
            }
            if mode == "full", let zh = row.displayChinese {
                Text(zh).font(.system(size: 12.5)).foregroundStyle(.secondary).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
            }
            if mode == "full" {
                Text(meta).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                HStack(spacing: 6) {
                    if !row.byline.isEmpty { Text(row.byline).lineLimit(1) }
                    Spacer(minLength: 0)
                    if row.chapters > 0 {
                        Text("\(row.chaptersDone)/\(row.chapters) 章").monospacedDigit()
                    } else if row.state == "done" {
                        Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)).accessibilityLabel("已读")
                    } else if row.state == "reading", row.progress > 0 {
                        Capsule().fill(.secondary.opacity(0.22)).frame(width: 28, height: 3)
                            .overlay(alignment: .leading) {
                                Capsule().fill(.primary).frame(width: max(2, 28 * row.safeProgress))
                            }
                            .accessibilityLabel("在读 \(row.progress)%")
                    }
                }.font(.system(size: 12)).foregroundStyle(.secondary)
            }
            if let sn = snippet {
                Text(sn).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(3).fixedSize(horizontal: false, vertical: true)
            }
            if mode == "full", store.source == .library, !(row.tags.isEmpty && row.projects.isEmpty) {
                ChipFlow(spacing: 4) {
                    ForEach(row.tags.prefix(4), id: \.self) { t in MiniChip(text: t, on: store.libTags.contains(t)) { store.toggle(\.libTags, t) } }
                    ForEach(row.projects.prefix(2), id: \.self) { t in MiniChip(text: t, on: store.libProjects.contains(t), project: true) { store.toggle(\.libProjects, t) } }
                }
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 12)
        .help([row.title, row.displayChinese, row.journal, meta].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n"))
        .accessibilityHint(meta)
        // 等级：行左边的一条细线，相关占三分之一、重要三分之二、核心整行；没有等级就没有
        .overlay(alignment: .topLeading) {
            let l = ratings.level(row)
            if l > 0 {
                GeometryReader { g in
                    RoundedRectangle(cornerRadius: 1).fill(.secondary).frame(width: 2, height: max(0, (g.size.height - 12) * CGFloat(l) / 3)).offset(x: -9, y: 6)
                }
                .allowsHitTesting(false)
            }
        }
    }
}


// 已选的筛选条件：一个条件一个小标签，点 × 单独移除（A9）
struct FilterChips: View {
    @EnvironmentObject var store: Store
    let source: Source
    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 5) { chips }.padding(.vertical, 3)
        }.scrollIndicators(.automatic).fixedSize(horizontal: false, vertical: true)
    }
    @ViewBuilder private var chips: some View {
            if source == .library, store.libAny, store.facetGroupCount > 1 {
                chip("组间任一") { store.libAny = false }
            }
            if let f = Flags.all.first(where: { $0.key == store.flagFilter }) { chip(f.name + "色旗标") { store.flagFilter = "" } }
            if (1...3).contains(store.rateFilter) { chip(["已定级", "重要及以上", "仅核心"][store.rateFilter - 1]) { store.rateFilter = 0 } }
            if source != .library, (1...3).contains(store.listRead) { chip(["未读", "在读", "已读"][store.listRead - 1]) { store.listRead = 0 } }
            if source == .library {
            if let n = ["unread": "未读", "reading": "在读", "done": "已读"][store.libRead] { chip(n) { store.libRead = "" } }
            ForEach(store.libTypes, id: \.self) { t in chip(store.types.first { $0.value == t }?.label ?? t) { store.toggle(\.libTypes, t) } }
            ForEach(store.libYears, id: \.self) { y in chip(y + " 年") { store.toggle(\.libYears, y) } }
            // 一组里选了几个并且要全部都中的，标出来；点一下改回中任一个
            ForEach(store.libAll.filter { k in (k == "tags" ? store.libTags : k == "methods" ? store.libMethods : store.libProjects).count > 1 }, id: \.self) { k in
                chip((k == "tags" ? "标签" : k == "methods" ? "研究方法" : "所属项目") + "：匹配全部") { store.libAll.removeAll { $0 == k } }
            }
            ForEach(store.libHas, id: \.self) { k in chip(Store.hasNames.first { $0.key == k }?.name ?? k) { store.toggle(\.libHas, k) } }
            ForEach(store.libTags, id: \.self) { t in chip(t) { store.toggle(\.libTags, t) } }
            ForEach(store.libMethods, id: \.self) { t in chip(t) { store.toggle(\.libMethods, t) } }
            ForEach(store.libProjects, id: \.self) { t in chip(t) { store.toggle(\.libProjects, t) } }
            if !store.libRole.isEmpty, store.libProjects.count == 1 { chip("角色：" + store.libRole) { store.libRole = "" } }
            if !store.libBook.isEmpty { chip("图书：" + store.libBookTitle) { store.libBook = ""; store.libBookTitle = "" } }
            }
    }
    func chip(_ text: String, _ remove: @escaping () -> Void) -> some View {
        Button(action: remove) {
            HStack(spacing: 3) {
                Text(text).font(.system(size: 11)).lineLimit(1).frame(maxWidth: 175)
                Image(systemName: "xmark").font(.system(size: 8, weight: .semibold))
            }
            .padding(.horizontal, 7).padding(.vertical, 2.5)
            .background(RoundedRectangle(cornerRadius: 9).fill(Color.accentColor.opacity(0.14))).foregroundStyle(.tint)
        }
        .buttonStyle(.plain).help("移除「\(text)」").accessibilityLabel("移除「\(text)」")
    }
}

// 列表行上的标签或项目：点一下加进筛选，再点一下移除
struct MiniChip: View {
    let text: String
    let on: Bool
    var project = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(text).font(.system(size: 10)).lineLimit(1)
                .padding(.horizontal, 5).padding(.vertical, 1.5)
                .background(RoundedRectangle(cornerRadius: 3).fill(on ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(project ? 0.16 : 0.09)))
                .foregroundStyle(on ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
        }
        .buttonStyle(.plain).help(on ? "取消按「\(text)」筛选" : "按「\(text)」筛选")
    }
}

// 一行放不下就换行的排法
struct ChipFlow: SwiftUI.Layout {
    var spacing: CGFloat = 4
    var gap: CGFloat? = nil          // 一行里各项之间的间隔（不给就和行距一样）
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, widest: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(ProposedViewSize(width: w.isFinite ? w : nil, height: nil))
            if x > 0, x + s.width > w { x = 0; y += line + spacing; line = 0 }
            x += s.width + (gap ?? spacing); line = max(line, s.height); widest = max(widest, x - (gap ?? spacing))
        }
        return CGSize(width: w.isFinite ? w : widest, height: y + line)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, line: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
            if x > bounds.minX, x + s.width > bounds.maxX { x = bounds.minX; y += line + spacing; line = 0 }
            v.place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: ProposedViewSize(width: min(s.width, bounds.width), height: s.height))
            x += s.width + (gap ?? spacing); line = max(line, s.height)
        }
    }
}

// 左栏的一项：图标、完整的名字（放不下就换行）、篇数
// 左栏「文献库」下面的两棵树：研究项目（分组 → 项目 → 这个项目里的各种角色，A5）和书（A6）。
// 默认都收着；点一项就是给文献库加上这个条件。只读，取自书库。
struct BrowseTree: View {
    @EnvironmentObject var store: Store
    @Binding var source: Source?
    @AppStorage("browseProjectsOpen") private var projectsOpen = false
    @AppStorage("browseBooksOpen") private var booksOpen = false
    @State private var openProject: String?

    var body: some View {
        if !store.projectTree.isEmpty {
            head("研究目录", "folder", store.projectTree.reduce(0) { $0 + $1.projects.count }, $projectsOpen)
            if projectsOpen {
                ForEach(store.projectTree) { g in
                    if !g.name.isEmpty { Text(g.name).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary).padding(.leading, 26).padding(.top, 3) }
                    ForEach(g.projects) { p in project(p, indent: g.name.isEmpty ? 26 : 34) }
                }
            }
        }
        if !store.books.isEmpty {
            head("图书", "book.closed", store.books.count, $booksOpen)
            if booksOpen { ForEach(store.books) { b in book(b) } }
        }
    }
    func head(_ name: String, _ icon: String, _ n: Int, _ open: Binding<Bool>) -> some View {
        Button { open.wrappedValue.toggle() } label: {
            HStack(spacing: 8) {
                Image(systemName: icon).font(.system(size: 13)).foregroundStyle(LibraryStyle.accent).frame(width: 18)
                Text(name).font(.system(size: 13.5))
                Image(systemName: open.wrappedValue ? "chevron.down" : "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(.tertiary)
                Spacer(minLength: 6)
                Text("\(n)").font(.system(size: 11.5)).monospacedDigit().foregroundStyle(.secondary)
            }
            .padding(.vertical, 1).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
    @ViewBuilder func project(_ p: ProjectTree.Project, indent: CGFloat) -> some View {
        let on = source == .library && store.libProjects == [p.name]
        let roles = p.roles ?? []
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Button { store.browse(project: p.name); source = .library } label: {
                Text(p.name.replacingOccurrences(of: "_", with: " "))
                    .font(.system(size: 12, weight: on && store.libRole.isEmpty ? .semibold : .regular))
                    .foregroundStyle(on ? LibraryStyle.accent : Color.primary)
                    .lineLimit(2).truncationMode(.middle).multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityLabel(p.name)
            .help([p.name, p.description ?? ""].filter { !$0.isEmpty }.joined(separator: "\n"))
            if !roles.isEmpty {
                Button { openProject = openProject == p.name ? nil : p.name } label: {
                    Image(systemName: openProject == p.name ? "chevron.down" : "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(.tertiary).frame(width: 14, height: 14).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("查看各文献在该项目中的角色").accessibilityLabel(openProject == p.name ? "收起角色" : "展开角色")
            }
            Text("\(p.count)").font(.system(size: 11)).monospacedDigit().foregroundStyle(.tertiary)
        }
        .padding(.leading, indent)
        if openProject == p.name {
            ForEach(roles, id: \.self) { r in
                let hit = on && store.libRole == r.role
                Button { store.browse(project: p.name, role: r.role); source = .library } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(r.role).font(.system(size: 11, weight: hit ? .semibold : .regular)).foregroundStyle(hit ? Color.accentColor : Color.secondary)
                            .lineLimit(12).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                        Text("\(r.count)").font(.system(size: 10.5)).monospacedDigit().foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).padding(.leading, indent + 12)
            }
        }
    }
    func book(_ b: BookIndex.Book) -> some View {
        let on = source == .library && store.libBook == b.id
        return Button { store.browse(book: b); source = .library } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(b.title).font(.system(size: 12, weight: on ? .semibold : .regular)).foregroundStyle(on ? Color.accentColor : Color.primary)
                    .lineLimit(12).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                if let zh = b.title_zh, !zh.isEmpty, zh != b.title { Text(zh).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(12).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true) }
                Text(Self.line(b)).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(4).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain).padding(.leading, 26).padding(.vertical, 1)
    }
    static func line(_ b: BookIndex.Book) -> String {
        var parts: [String] = []
        if let a = b.authors, !a.isEmpty { parts.append(a.components(separatedBy: ";").first?.trimmingCharacters(in: .whitespaces) ?? a) }
        if let y = b.year, y > 0 { parts.append(String(y)) }
        if let n = b.chapters, n > 0 { parts.append("已读 \(b.chapters_done ?? 0) / \(n) 章") }
        return parts.joined(separator: " · ")
    }
}

// 左栏的「主题」「项目」两节（L2）：点一个，文献库就只看它里面的文献。节标题右端的加号新建
struct CollectionSections: View {
    @EnvironmentObject var store: Store
    @Binding var source: Source?
    @AppStorage("libraryProjectsOpen") private var projectsOpen = true
    @AppStorage("libraryTopicsOpen") private var topicsOpen = true
    var body: some View {
        // 项目在上：一个项目下挂几个主题，主题多了时项目仍在眼前（用户 2026-12-17 定）
        section("项目", "project", "briefcase", store.projects, $projectsOpen)
            .sheet(isPresented: $store.showOverview) { OverviewSheet() }
            .sheet(isPresented: $store.showProjects) { ProjectsSheet() }
        section("主题", "topic", "number", store.topics, $topicsOpen)
    }
    func section(_ title: String, _ kind: String, _ icon: String, _ items: [CollectionInfo], _ open: Binding<Bool>) -> some View {
        Section {
            HStack(spacing: 6) {
                Button {
                    open.wrappedValue.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Text(title).font(.system(size: 12, weight: .semibold))
                        Image(systemName: open.wrappedValue ? "chevron.down" : "chevron.right").font(.system(size: 8, weight: .semibold))
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(.secondary).contentShape(Rectangle())
                }.buttonStyle(.plain).help((open.wrappedValue ? "收起" : "展开") + title)
                    .accessibilityValue(open.wrappedValue ? "已展开" : "已收起")
                if kind == "topic", !(store.topics.isEmpty && store.projects.isEmpty) {
                    Button { store.showOverview = true } label: { Image(systemName: "square.grid.2x2").font(.system(size: 10, weight: .semibold)).frame(width: 18, height: 16).contentShape(Rectangle()) }
                        .buttonStyle(.plain).foregroundStyle(.secondary).help("主题总览").accessibilityLabel("主题总览")
                }
                if kind == "project", !store.projects.isEmpty {
                    Button { store.showProjects = true } label: { Image(systemName: "rectangle.split.3x1").font(.system(size: 10, weight: .semibold)).frame(width: 18, height: 16).contentShape(Rectangle()) }
                        .buttonStyle(.plain).foregroundStyle(.secondary).help("项目总览").accessibilityLabel("项目总览")
                }
                Button { store.newCollectionKind = kind } label: { Image(systemName: "plus").font(.system(size: 10, weight: .semibold)).frame(width: 18, height: 16).contentShape(Rectangle()) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("新建" + title).accessibilityLabel("新建" + title)
            }
            .padding(.top, 8)
            ForEach(open.wrappedValue ? items : []) { c in
                let on = source == .library && store.libCollection == c.id
                Button { store.browse(collection: c) } label: {
                    HStack(spacing: 8) {
                        Image(systemName: icon).font(.system(size: 12, weight: on ? .semibold : .regular))
                            .foregroundStyle(on ? LibraryStyle.accent : Color.secondary).frame(width: 18)
                        Text(c.name.replacingOccurrences(of: "｜", with: " · "))
                            .font(.system(size: 13, weight: on ? .semibold : .regular))
                            .foregroundStyle(on ? LibraryStyle.accent : Color.primary)
                            .lineLimit(1)
                        Spacer(minLength: 3)
                        Text("\(c.total ?? 0)").font(.system(size: 11.5)).monospacedDigit().foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 24)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .listRowBackground(RoundedRectangle(cornerRadius: 8).fill(LibraryStyle.accent.opacity(on ? 0.12 : 0)).padding(.horizontal, 8))
                .help([c.name, c.status_label].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                .accessibilityAddTraits(on ? .isSelected : [])
                .contextMenu {
                    Button("批量复制 APA 引用") { Task { await store.copyCitations(collection: c.id, format: "apa") } }
                    Button("批量复制 BibTeX 引用") { Task { await store.copyCitations(collection: c.id, format: "bibtex") } }
                    Divider()
                    Button("删除…", role: .destructive) { store.deleting = store.playlists.first { $0.id == c.id } }
                }
            }
        }
    }
}

// 对照表（L8）：一个主题或项目里各篇的样本量、证据类型、效应量、适用范围，取自已有的论断；可导出 CSV
// Confirm only the exact operation that was quoted. Each presentation is
// unique, including a second attempt with the same column name.
struct ColumnApproval {
    struct Draft: Identifiable {
        let id = UUID()
        let name: String
        let question: String
        let filling: Bool
    }
    var draft: Draft?

    mutating func confirm(_ id: UUID, quote: ColumnQuote) -> Draft? {
        guard quote.todo > 0, let current = draft, current.id == id else { return nil }
        draft = nil
        return current
    }
}

private struct ColumnCostSheet: View {
    let collection: String
    let draft: ColumnApproval.Draft
    let confirm: (ColumnQuote) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var estimate: ColumnQuote?
    @State private var failed = false
    @State private var attempt = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text((draft.filling ? "补全" : "抽取") + "「" + draft.name + "」").font(.headline).lineLimit(2)
            Text(draft.question).foregroundStyle(.secondary).lineLimit(4).help(draft.question)
            if let q = estimate {
                if q.todo > 0 {
                    Text("\(draft.filling ? "仅补全缺失的" : "将处理") \(q.todo) 篇文献，\(q.with_full_text) 篇有全文。")
                    Text("将调用 \(q.model ?? "模型") \(q.calls_text)，预计输入 \(q.tokens_in.formatted()) token。")
                        .foregroundStyle(.secondary)
                    Text(CostText.of(q.cost)).fontWeight(.medium)
                } else { Text("已无待抽取的文献。") }
            } else if failed {
                HStack {
                    Text("暂时无法估算费用")
                    Button("重新估算") { failed = false; attempt += 1 }.buttonStyle(.link)
                }
            } else {
                HStack { ProgressView().controlSize(.small); Text("正在估算费用…") }
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(draft.filling ? "确认补全" : "确认抽取") {
                    if let q = estimate { confirm(q) }
                }.buttonStyle(.borderedProminent).disabled((estimate?.todo ?? 0) <= 0)
            }
        }
        .padding(22).frame(width: 438).fixedSize(horizontal: false, vertical: true)
        .task(id: attempt) {
            let q = try? await API.get(ColumnQuote.self, "collections/\(collection)/columns/quote", ["name": draft.name])
            guard !Task.isCancelled else { return }
            estimate = q
            failed = q == nil
        }
    }
}

struct CompareSheet: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    let c: CollectionInfo
    @State private var rows: [CompareTable.Row] = []
    @State private var columns: [CustomColumn] = []
    @State private var job: WorkInfo?
    @State private var adding = false
    @State private var newName = ""
    @State private var newQuestion = ""
    @State private var approval = ColumnApproval()
    @State private var submitting = false
    @State private var progressFailed = false
    @State private var progressAttempt = 0
    @State private var readingProgress = true
    private var working: Bool { submitting || readingProgress || progressFailed || job?.running == true }
    private var sheetSize: CGSize {
        let screen = NSApp.keyWindow?.screen ?? NSApp.mainWindow?.screen ?? NSScreen.main
        let visible = screen?.visibleFrame.size ?? CGSize(width: 1000, height: 650)
        return Self.fittedSize(visible: visible, columns: columns.count)
    }
    static func fittedSize(visible: CGSize, columns: Int) -> CGSize {
        CGSize(width: min(1010 + CGFloat(columns) * 236, 1300, max(480, visible.width - 64)),
               height: min(620, max(350, visible.height - 112)))
    }
    @State private var removing: String?
    @State private var loading = true
    @State private var failed: String?
    static let kinds = ["experiment": "实验", "survey": "问卷调查", "observational": "观察数据", "theory": "理论论证", "qualitative": "质性研究",
                        "simulation": "模拟", "mixed": "混合方法", "meta-analysis": "元分析", "meta_analysis": "元分析", "other": "其他"]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("对照表").font(.headline)
                Text(c.name).font(.system(size: 12.5)).foregroundStyle(.secondary).lineLimit(1).help(c.name)
                Spacer(minLength: 6)
                Button("添加自定列…") { newName = ""; newQuestion = ""; adding = true }.disabled(rows.isEmpty || working || adding || columns.count >= 12)
                Button("导出 CSV…") { Task { await export() } }.disabled(rows.isEmpty)
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if adding { addForm.disabled(working) }
            if submitting { ProgressView("正在提交…").controlSize(.small) }
            if progressFailed {
                HStack {
                    Text("暂时无法读取抽取进度").foregroundStyle(.secondary)
                    Button("重新读取进度") { progressAttempt += 1 }.buttonStyle(.link)
                }.font(.callout)
            } else if let j = job, j.running {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(j.stage.isEmpty ? "正在抽取…" : j.stage).font(.callout).foregroundStyle(.secondary)
                }
            }
            else if let e = job?.error { Text("自定列抽取失败：" + e).font(.system(size: 11.5)).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            Divider()
            if loading { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            else if let failed {
                VStack {
                    Text("对照表加载失败：" + failed).foregroundStyle(.secondary)
                    Button("重新加载") { progressAttempt += 1 }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            else if rows.isEmpty { Text("暂无文献").font(.system(size: 12.5)).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity) }
            else {
                ScrollView([.horizontal, .vertical]) {
                    Grid(alignment: .topLeading, horizontalSpacing: 14, verticalSpacing: 9) {
                        GridRow {
                            head("文献"); head("样本量"); head("证据类型"); head("效应量"); head("适用范围")
                            ForEach(columns) { col in columnHead(col) }
                        }
                        Divider().gridCellColumns(5 + columns.count)
                        ForEach(rows) { r in
                            GridRow {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(r.title).font(.system(size: 12, weight: .medium)).fixedSize(horizontal: false, vertical: true)
                                    Text([r.authors ?? "", r.year.flatMap { $0 > 0 ? String($0) : nil } ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")).font(.system(size: 10.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                }
                                .frame(width: 250, alignment: .leading)
                                cell(r.has_claims == true ? (r.sample_n ?? []).map { $0.formatted() }.joined(separator: "\n") : "无论断").frame(width: 70, alignment: .leading)
                                cell((r.evidence_types ?? []).map { Self.kinds[$0.lowercased()] ?? $0 }.joined(separator: "\n")).frame(width: 80, alignment: .leading)
                                cell((r.effects ?? []).map { ($0.effect_size ?? "") + ($0.page.map { "（第 \($0) 页）" } ?? "") }.joined(separator: "\n")).frame(width: 250, alignment: .leading)
                                cell((r.scopes ?? []).joined(separator: "\n")).frame(width: 230, alignment: .leading)
                                ForEach(columns) { col in customCell(col.cells[r.id]).frame(width: 220, alignment: .leading) }
                            }
                            Divider().gridCellColumns(5 + columns.count)
                        }
                    }
                    .padding(.trailing, 8)
                }
            }
        }
        .padding(18).frame(width: sheetSize.width, height: sheetSize.height)
        .sheet(item: $approval.draft) { draft in
            ColumnCostSheet(collection: c.id, draft: draft) { quote in
                guard !working, let request = approval.confirm(draft.id, quote: quote) else { return }
                submitting = true
                Task { await start(request) }
            }
        }
        .confirmationDialog("删除自定列「\(removing ?? "")」？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("删除", role: .destructive) { if let n = removing { Task { await remove(n) } }; removing = nil }
            Button("取消", role: .cancel) { removing = nil }
        } message: { Text("已抽取的内容将一并删除，重新添加需再次调用模型。") }
        .task(id: progressAttempt) {
            if loading || failed != nil {
                loading = true
                do {
                    let t = try await API.get(CompareTable.self, "collections/\(c.id)/table")
                    guard !Task.isCancelled else { return }
                    rows = t.rows; columns = t.columns ?? []; failed = nil
                } catch {
                    guard !Task.isCancelled else { return }
                    failed = error.localizedDescription
                }
                loading = false
                if failed != nil { return }
            }
            await poll()
        }
    }

    // Never replay a generation request when reconnecting to its status.
    private func poll() async {
        readingProgress = true
        progressFailed = false
        while !Task.isCancelled {
            let result = try? await API.get(ColumnsOut.self, "collections/\(c.id)/columns")
            guard !Task.isCancelled else { return }
            readingProgress = false
            guard let result else { progressFailed = true; return }
            job = result.job
            columns = result.columns
            guard result.job?.running == true else { return }
            try? await Task.sleep(for: .seconds(2))
        }
    }
    private func start(_ request: ColumnApproval.Draft) async {
        do {
            let o = try await API.post(ColumnsOut.self, "collections/\(c.id)/columns", body: ["name": request.name, "question": request.question])
            job = o.job; columns = o.columns; adding = false; submitting = false
            if o.job?.running == true { progressAttempt += 1 }
        } catch {
            submitting = false
            // A missing response does not imply that the backend did not start.
            readingProgress = true
            progressAttempt += 1
            Toast.show("抽取请求未能确认，正在检查进度。" + error.localizedDescription, error: true)
        }
    }
    func remove(_ name: String) async {
        if let o = try? await API.send(ColumnsOut.self, "DELETE", "collections/\(c.id)/columns/" + name) { columns = o.columns } else { Toast.show("自定列删除失败", error: true) }
    }
    var addForm: some View {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        let question = newQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
        let duplicate = columns.contains { $0.name == name }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                TextField("列名，如因变量", text: $newName).textFieldStyle(.roundedBorder).frame(width: 155)
                TextField("要抽取的内容，如因变量及其测量方式", text: $newQuestion).textFieldStyle(.roundedBorder)
            }
            HStack {
                Text(duplicate ? "已有同名列，请更改列名。" : "自定列由模型逐篇提取，确认费用后开始。")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("取消") { adding = false }
                Button("估算费用…") {
                    approval.draft = .init(name: name, question: question, filling: false)
                }.disabled(name.isEmpty || question.isEmpty || duplicate)
            }
        }
        .padding(12).background(LibraryStyle.paper, in: RoundedRectangle(cornerRadius: 9))
    }
    func columnHead(_ col: CustomColumn) -> some View {
        HStack(spacing: 4) {
            head(col.name).help(col.question)
            if (col.missing ?? 0) > 0, job?.running != true {
                Button("补全 \(col.missing ?? 0) 篇…") {
                    approval.draft = .init(name: col.name, question: col.question, filling: true)
                }.buttonStyle(.link).font(.system(size: 12)).disabled(working || adding)
                    .help("先估算费用，只补全缺失的文献")
            }
            Button { removing = col.name } label: { Image(systemName: "xmark.circle").font(.system(size: 10)) }
                .buttonStyle(.plain).foregroundStyle(.tertiary).help("删除此列").accessibilityLabel("删除列 " + col.name).disabled(working || adding)
        }
    }
    @ViewBuilder func customCell(_ x: CustomColumn.Cell?) -> some View {
        if let x, let v = x.value {
            VStack(alignment: .leading, spacing: 2) {
                Text(v).font(.system(size: 11.5)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                if let p = x.page { Text("第 \(p) 页" + (x.verified == true ? "" : " · 原文未核实")).font(.system(size: 10.5)).foregroundStyle(x.verified == true ? Color.secondary : Color.orange).help(x.quote ?? "") }
                else if v != "未提及", x.verified != true { Text("原文未核实").font(.system(size: 10.5)).foregroundStyle(.orange).help(x.quote ?? "") }
            }
        } else if let e = x?.error {
            Text("抽取失败：" + e).font(.system(size: 10.5)).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
        } else { cell("") }
    }
    func head(_ t: String) -> some View { Text(t).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary) }
    func cell(_ t: String) -> some View { Text(t.isEmpty ? "—" : t).font(.system(size: 11.5)).foregroundStyle(t.isEmpty ? .tertiary : .primary).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
    func export() async {
        struct Out: Decodable { let text: String }
        guard let text = try? await API.get(Out.self, "collections/\(c.id)/table", ["format": "csv"]).text else { Toast.show("对照表导出失败"); return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "对照表_\(c.name).csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try text.write(to: url, atomically: true, encoding: .utf8); Toast.show("对照表已导出：\(url.lastPathComponent)") }
        catch { Toast.show("对照表导出失败：\(error.localizedDescription)") }
    }
}

// 生成或更新综述：先报价（覆盖率、调用次数、估计费用），选篇幅，再开始
extension LookupPage where Value == ReviewQuote {
    func validQuote(collection: String, length: String) -> ReviewQuote? {
        let targets = ["short": 600, "medium": 1200, "long": 2400]
        guard request?.scope == collection, request?.text == length, let quote = result,
              quote.target_chars == targets[length] else { return nil }
        return quote
    }
}

struct ReviewSheet: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    let c: CollectionInfo
    @State private var length = "medium"
    @State private var focus = ""
    @State private var estimates = LookupPage<ReviewQuote>()
    @State private var attempt = UUID()
    @State private var failed: String?
    @State private var submitted = false
    private var request: LookupPage<ReviewQuote>.Request { .init(text: length, scope: c.id, attempt: attempt) }
    private var quote: ReviewQuote? {
        guard estimates.request == request else { return nil }
        return estimates.validQuote(collection: c.id, length: length)
    }
    static let lengths = [("short", "简要（约 600 字）"), ("medium", "标准（约 1,200 字）"), ("long", "详细（约 2,400 字）")]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(store.review == nil ? "生成综述" : "更新综述").font(.headline)
            Text("综述依据书库中各篇已有的摘要、摘要要点与论断撰写，不重读全文。每句标注出处，找不到出处的句子标为「未标出处」。指出研究空白的句子若是就全部所据文献而言，不标注出处。").font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Picker("篇幅", selection: $length) { ForEach(Self.lengths, id: \.0) { Text($0.1).tag($0.0) } }.pickerStyle(.segmented).labelsHidden()
            TextField("其他要求（选填），如：侧重研究方法的差异", text: $focus).textFieldStyle(.roundedBorder)
            Divider()
            if let q = quote {
                VStack(alignment: .leading, spacing: 4) {
                    Text("共 \(q.papers) 篇文献：" + coverage(q)).fixedSize(horizontal: false, vertical: true)
                    Text("将调用模型 \(q.calls) 次（\(q.model ?? "模型")），估计输入约 \(q.tokens_in.formatted()) token、输出约 \(q.tokens_out.formatted()) token。\(CostText.of(q.cost))。").fixedSize(horizontal: false, vertical: true)
                    if (q.coverage["meta"] ?? 0) > 0 { Text("仅有题录的文献没有可引用的内容，不会出现在综述的论述中。").foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
                }
                .font(.system(size: 12)).foregroundStyle(.secondary)
            } else if estimates.request == request, let failed {
                HStack {
                    Text(failed).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Button("重新估算") { attempt = UUID() }.buttonStyle(.link)
                }
            } else { HStack(spacing: 6) { ProgressView().controlSize(.small); Text("正在估算费用…").font(.system(size: 12)).foregroundStyle(.secondary) } }
            if !store.collectionNote.isEmpty {
                Text(store.review == nil ? "说明中现有的内容将保留在综述之后。" : "说明中手写或修改过的段落将保留在综述之后，其中的出处编号会随新综述更新。").font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("开始生成") {
                    guard !submitted, quote != nil, store.libCollection == c.id, store.reviewJob?.running != true else { return }
                    submitted = true
                    let id = c.id, l = length, f = focus
                    dismiss()
                    Task { await store.startReview(id, length: l, focus: f) }
                }.keyboardShortcut(.defaultAction)
                    .disabled(submitted || quote == nil || store.libCollection != c.id || store.reviewJob?.running == true)
            }
        }
        .padding(18).frame(width: 520)
        .task(id: request) {
            let key = request
            estimates.begin(key); failed = nil
            do {
                let result = try await API.get(ReviewQuote.self, "collections/\(key.scope)/review/quote", ["length": key.text])
                guard !Task.isCancelled, key == request, estimates.request == key else { return }
                estimates.finish(key, result)
                if quote == nil { failed = "报价与所选篇幅不符，请重新估算。" }
            } catch {
                guard !Task.isCancelled, key == request, estimates.request == key else { return }
                estimates.finish(key, nil)
                failed = error.localizedDescription
            }
        }
    }
    func coverage(_ q: ReviewQuote) -> String {
        [("claims", "有论断"), ("summary", "有摘要要点"), ("abstract", "仅有摘要"), ("meta", "仅有题录")].compactMap { k, name in
            (q.coverage[k] ?? 0) > 0 ? "\(name) \(q.coverage[k] ?? 0) 篇" : nil
        }.joined(separator: "，") + "。"
    }
}

// 点了综述里的出处编号：这条出处是哪篇文献的哪一页、哪句话
struct SourceSheet: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    let s: ReviewInfo.Src
    static let kinds = ["claim": "论断", "summary": "摘要要点", "abstract": "摘要"]
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("出处〔\(s.n)〕").font(.headline)
            VStack(alignment: .leading, spacing: 2) {
                Text(s.title).font(.system(size: 13, weight: .medium)).fixedSize(horizontal: false, vertical: true)
                Text([s.authors ?? "", s.year.flatMap { $0 > 0 ? String($0) : nil } ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Text((Self.kinds[s.kind] ?? s.kind) + (s.page.map { " · 第 \($0) 页" } ?? "")).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text(s.text).font(.system(size: 12.5)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    if let q = s.quote, !q.isEmpty {
                        Text("原文").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                        Text(q).font(.system(size: 12.5)).italic().fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 220)
            HStack {
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(s.page == nil ? "打开文献" : "打开文献并跳转到第 \(s.page ?? 0) 页") {
                    if let p = s.page { store.pageJump = (s.paper_id, p) }
                    store.openPaper(s.paper_id, title: s.title); dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18).frame(width: 520)
    }
}

// 主题总览（L9）：全部主题与项目按分组列出，可搜名称、别名和说明正文；点一个进入
struct OverviewSheet: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    @State private var q = ""
    @State private var page = LookupPage<[CollectionInfo]>()
    @State private var attempt = UUID()
    private var request: LookupPage<[CollectionInfo]>.Request { .init(text: q, attempt: attempt) }

    var groups: [(String, [CollectionInfo])] {
        let shown = (page.result ?? []).filter { $0.kind != "list" }
        var order: [String] = [], by: [String: [CollectionInfo]] = [:]
        for c in shown { let g = c.attrs?.group ?? ""; if by[g] == nil { order.append(g) }; by[g, default: []].append(c) }
        return order.sorted { a, b in a.isEmpty != b.isEmpty ? !a.isEmpty : a.localizedStandardCompare(b) == .orderedAscending }.map { ($0, by[$0] ?? []) }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("主题总览").font(.headline)
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            TextField("搜索名称、别名或说明正文", text: $q).textFieldStyle(.roundedBorder)
            Divider()
            if page.request != request || page.loading { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            else if page.failed {
                VStack(spacing: 10) {
                    Text("暂时无法读取主题与项目").foregroundStyle(.secondary)
                    Button("重试") { attempt = UUID() }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            else if groups.isEmpty { Text(q.isEmpty ? "暂无主题或项目" : "未找到").font(.system(size: 12.5)).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity) }
            else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(groups, id: \.0) { g in
                            VStack(alignment: .leading, spacing: 8) {
                                Text(g.0.isEmpty ? "未分组" : g.0).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                                ForEach(g.1) { c in row(c) }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 8)
                }
            }
        }
        .padding(18).frame(width: 620, height: 560)
        .task(id: request) {
            let key = request
            page.begin(key)
            if !key.text.isEmpty { try? await Task.sleep(for: .milliseconds(300)) }
            guard !Task.isCancelled else { return }
            struct Out: Decodable { let collections: [CollectionInfo] }
            let r = try? await API.get(Out.self, "collections/overview", key.text.isEmpty ? [:] : ["q": key.text])
            if !Task.isCancelled { page.finish(key, r?.collections) }
        }
    }
    // 摘录里去掉 Markdown 的记号（标题的 #、粗体的 **、链接的 [[ ]]、行内代码的 `）
    static func plain(_ s: String) -> String {
        var t = s.replacingOccurrences(of: #"(^|\s)#{1,6}\s+"#, with: "$1", options: .regularExpression)
        for mark in ["**", "[[", "]]", "`"] { t = t.replacingOccurrences(of: mark, with: "") }
        return t.trimmingCharacters(in: .whitespaces)
    }
    func row(_ c: CollectionInfo) -> some View {
        Button { if let x = store.collection(c.id) { store.browse(collection: x); dismiss() } } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(c.name).font(.system(size: 13, weight: .medium)).foregroundStyle(.primary).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    Text((CollectionInfo.kindNames[c.kind] ?? "集合") + " · \(c.total ?? 0) 篇").font(.system(size: 10.5)).foregroundStyle(.secondary)
                }
                if let a = c.attrs?.aliases, !a.isEmpty { Text("别名：" + a.joined(separator: "、")).font(.system(size: 10.5)).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true) }
                let text = Self.plain((c.snippet ?? "").isEmpty ? (c.excerpt ?? "") : "…" + (c.snippet ?? "") + "…")
                if !text.isEmpty { Text(text).font(.system(size: 11.5)).foregroundStyle(.secondary).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true) }
            }
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// 菜单里选一个主题或项目
struct CollectionPicker: View {
    @EnvironmentObject var store: Store
    let pick: (String) -> Void
    var body: some View {
        ForEach(store.topics) { c in Button("主题｜" + c.name) { pick(c.id) } }
        if !store.topics.isEmpty && !store.projects.isEmpty { Divider() }
        ForEach(store.projects) { c in Button("项目｜" + c.name) { pick(c.id) } }
    }
}

// 项目总览（U3）：所有项目按状态分列，各带目标期刊、关联主题和最近一条记录；点一个进入
struct ProjectsSheet: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    @State private var out: ProjectsOut?
    @State private var failed: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("项目总览").font(.headline)
                if let n = out?.projects.count { Text("共 \(n) 个项目").font(.system(size: 11.5)).foregroundStyle(.secondary) }
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Divider()
            if let failed { Text("项目总览加载失败：" + failed).font(.system(size: 12.5)).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity) }
            else if let out {
                if out.projects.isEmpty { Text("暂无项目").font(.system(size: 12.5)).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity) }
                else {
                    ScrollView(.horizontal) {
                        HStack(alignment: .top, spacing: 12) {
                            ForEach(out.statuses.filter { ($0.count ?? 0) > 0 }, id: \.key) { s in
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack(spacing: 5) {
                                        Text(s.label).font(.system(size: 12, weight: .semibold))
                                        Text("\(s.count ?? 0)").font(.system(size: 11)).monospacedDigit().foregroundStyle(.tertiary)
                                    }
                                    ScrollView {
                                        VStack(alignment: .leading, spacing: 8) { ForEach(out.projects.filter { $0.status == s.key }) { card($0) } }
                                    }
                                }
                                .frame(width: 250, alignment: .topLeading)
                            }
                        }
                        .padding(.bottom, 8)
                    }
                }
            }
            else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .padding(18).frame(width: 860, height: 560)
        .task {
            do { out = try await API.get(ProjectsOut.self, "collections/projects") } catch { failed = error.localizedDescription }
        }
    }
    func card(_ p: ProjectRow) -> some View {
        Button { if let x = store.collection(p.id) { store.browse(collection: x); dismiss() } } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(p.name).font(.system(size: 13, weight: .medium)).foregroundStyle(.primary).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                Text((p.journal.isEmpty ? "" : "目标期刊：" + p.journal + " · ") + "\(p.total ?? 0) 篇文献").font(.system(size: 10.5)).foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                let topics = p.topics.filter { $0.missing != true }
                if !topics.isEmpty {
                    Text("关联主题：" + topics.map { $0.name }.joined(separator: "、")).font(.system(size: 10.5)).foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                }
                if let l = p.last_log {
                    Text(l.date + "　" + l.text).font(.system(size: 11.5)).foregroundStyle(.primary.opacity(0.8)).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("尚无进展记录").font(.system(size: 11)).foregroundStyle(.tertiary)
                }
            }
            .padding(9).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.045))).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct SideItem: View {
    @Environment(\.backgroundProminence) private var prominence
    let name: String
    let icon: String
    let count: Int
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 13))
                .foregroundStyle(prominence == .increased ? Color.primary : LibraryStyle.accent).frame(width: 18)
            Text(name).font(.system(size: 13.5)).lineLimit(1)
            Spacer(minLength: 5)
            if count > 0 {
                Text("\(count)").font(.system(size: 11.5)).monospacedDigit().foregroundStyle(.secondary)
            }
        }
        .help(name)
        .padding(.vertical, 1)
    }
}

// 空状态：一行标题、一行说明，不用大图标
struct Hint: View {
    let title: String
    var text = ""
    var body: some View {
        VStack(spacing: 6) {
            Text(title).font(.system(size: 15, weight: .medium)).foregroundStyle(.primary.opacity(0.75))
            if !text.isEmpty { Text(text).font(.system(size: 12.5)).foregroundStyle(.secondary).multilineTextAlignment(.center) }
        }
        .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity).offset(y: -30)
    }
}

// ----- 设置：系统的设置窗口（朗读、密钥与用量、连接）。字号、行宽、字体在阅读页顶栏的「外观」里 -----
// 白天／黑夜：跟随系统、浅色、深色。存在 theme 里，启动时和改动时套到整个应用
enum Theme {
    static func apply(_ v: String? = nil) {
        switch v ?? UserDefaults.standard.string(forKey: "theme") ?? "" {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: NSApp.appearance = nil
        }
    }
}

struct GeneralSettings: View {
    @State private var paid = Core.paid
    @State private var confirmServices = false
    @AppStorage("theme") private var theme = ""
    var body: some View {
        Form {
            Picker("外观", selection: $theme) {
                Text("跟随系统").tag(""); Text("浅色").tag("light"); Text("深色").tag("dark")
            }
            .pickerStyle(.segmented)
            if Core.candidate {
                Section {
                    Toggle("本次运行允许付费服务", isOn: Binding(get:{ paid }, set:{ value in
                        if value { confirmServices = true }
                        else { Core.paid = false; paid = false }
                    }))
                } header: {
                    Text("在线服务")
                } footer: {
                    Text(paid ? "退出时自动关闭。关闭后不再发送新请求，已发出的请求仍可能计费。" : "每次启动默认关闭。已发出的请求仍可能计费。")
                        .fixedSize(horizontal: false, vertical: true)
                }
                .alert("允许本次运行使用付费服务？", isPresented:$confirmServices) {
                    Button("取消",role:.cancel) {}
                    Button("允许本次运行") { Core.paid = true; paid = Core.paid }
                } message: { Text("识别、翻译、朗读、摘要和问答会将相关内容发给你选择的服务商，可能产生费用。此版本使用独立的资料库和钥匙串。退出后自动关闭。") }
            }
        }
        .formStyle(.grouped)
        .onChange(of: theme) { _, v in Theme.apply(v) }
    }
}

struct SettingsView: View {
    @State private var tab = 0
    var body: some View {
        TabView(selection: $tab) {
            GeneralSettings().tabItem { Label("通用", systemImage: "gearshape") }.tag(0)
            SpeechSettings().tabItem { Label("朗读", systemImage: "speaker.wave.2") }.tag(1)
            KeySettings().tabItem { Label("密钥与用量", systemImage: "key") }.tag(2)
            FileSettings().tabItem { Label("文件与数据", systemImage: "folder") }.tag(3)
            SyncSettings().tabItem { Label("同步", systemImage: "arrow.triangle.2.circlepath") }.tag(4)
        }
        .tint(LibraryStyle.accent)
        .frame(width: 620, height: tab == 0 ? (Core.candidate ? 252 : 104) : 540)
    }
}

// 书库（G4、G5）：Paper Library，或一个放 PDF 的普通文件夹。接口见内核 FolderLibrary.swift。换书库要重新启动才生效
struct LibraryInfo: Decodable {
    struct Scan: Decodable { let total: Int?; let added: Int?; let restored: Int?; let removed: Int?; let truncated: Bool?; let folder_missing: Bool? }
    let kind: String; let path: String?; let active_root: String?; let available: Bool; let papers: Int
    let restart_required: Bool; let env_override: Bool
    var scan: Scan? = nil
    var kindName: String { kind == "folder" ? "普通文件夹" : "Paper Library" }
    var shownPath: String { ((path ?? "").isEmpty ? (active_root ?? "") : path!).replacingOccurrences(of: NSHomeDirectory(), with: "~") }
}
struct SetupInfo: Decodable {
    struct Step: Decodable { let id: String; let name: String; let done: Bool }
    struct Model: Decodable { let provider: String; let name: String; let configured: Bool }
    let done: Bool; let steps: [Step]; let library: LibraryInfo; let model: Model
}
enum LibraryPick {
    struct Rescan: Decodable { let scan: LibraryInfo.Scan; let library: LibraryInfo }
    // 系统的文件夹选择框。开发实例可用 READER_DEV_PICK_FOLDER 代替（与内核选导入文件夹的做法相同），测试时不必操作对话框
    @MainActor static func folder(_ message: String) -> String? {
        if Core.dev, let v = ProcessInfo.processInfo.environment["READER_DEV_PICK_FOLDER"] { return v.isEmpty ? nil : v }
        let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = false; p.prompt = "选择"; p.message = message
        return p.runModal() == .OK ? p.url?.path : nil
    }
    static func set(_ kind: String, _ path: String) async throws -> LibraryInfo { try await API.send(LibraryInfo.self, "PUT", "library", body: ["kind": kind, "path": path]) }
    static func scanText(_ s: LibraryInfo.Scan) -> String {
        if s.folder_missing == true { return "未找到该文件夹" }
        var parts = ["共 \(s.total ?? 0) 篇"]
        if let n = s.added, n > 0 { parts.append("新增 \(n) 篇") }
        if let n = s.restored, n > 0 { parts.append("恢复 \(n) 篇") }
        if let n = s.removed, n > 0 { parts.append("移除 \(n) 篇") }
        return "扫描完成：" + parts.joined(separator: "，") + (s.truncated == true ? "（文件过多，仅收录一部分）" : "")
    }
}

// Only the folder name is always visible. A click reveals the selectable path,
// including the full parent directory when several folders share a name.
struct SettingsFolder: View {
    let path: String
    @State private var showPath = false

    init(_ path: String) { self.path = path }

    private var folderName: String {
        let name = (path as NSString).lastPathComponent
        switch name {
        case "tts_cache": return "音频缓存"
        case "Paper_Library": return "Paper Library"
        case "imports": return "导入文件"
        default: return name
        }
    }
    var body: some View {
        if path.isEmpty {
            Text("未选择").foregroundStyle(.secondary)
        } else {
            Button { showPath.toggle() } label: {
                HStack(spacing: 5) {
                    Image(systemName: "folder").foregroundStyle(LibraryStyle.accent)
                    Text(folderName).lineLimit(1).truncationMode(.middle)
                    Image(systemName: "chevron.down").font(.caption2).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(path)
            .accessibilityLabel("显示路径，\(path)")
            .popover(isPresented: $showPath) {
                Text(verbatim: (path as NSString).expandingTildeInPath)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 360, alignment: .leading)
                    .padding(16)
            }
        }
    }
}

struct LibrarySettings: View {
    @State private var info: LibraryInfo?
    @State private var attempt = 0
    @State private var unavailable = false
    @State private var message: String?
    @State private var busy = false

    var body: some View {
        Section {
            if let i = info {
                LabeledContent(i.kindName) { SettingsFolder(i.shownPath) }
                HStack {
                    Text(i.available ? "\(i.papers.formatted()) 篇文献" : "未找到书库")
                        .foregroundStyle(i.available ? Color.secondary : Color.orange)
                    Spacer()
                    if !i.env_override {
                        if i.kind == "folder" { Button(busy ? "扫描中…" : "重新扫描") { rescan() }.disabled(busy) }
                        Menu("更换书库") {
                            Button("选择 Paper Library…") { choose("si") }
                            Button("选择 PDF 文件夹…") { choose("folder") }
                        }
                        .fixedSize().disabled(busy)
                    }
                }
            } else if unavailable {
                LabeledContent("暂时无法读取书库位置") { Button("重试") { attempt += 1 } }
            } else { LabeledContent("位置") { Text("正在加载…").foregroundStyle(.secondary) } }
        } header: { Text("书库") } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if info?.env_override == true { Text("测试环境已指定书库，无法在此更改。").help("READER_PAPER_LIBRARY") }
                if info?.restart_required == true { Text("重新启动后切换书库。") }
                if let m = message { Text(m) }
            }
        }
        .task(id: attempt) {
            unavailable = false
            let result = try? await API.get(LibraryInfo.self, "library")
            guard !Task.isCancelled else { return }
            info = result
            unavailable = result == nil
        }
    }
    func choose(_ kind: String) {
        guard let path = LibraryPick.folder(kind == "si" ? "选择 Paper Library所在的文件夹" : "选择存放 PDF 的文件夹") else { return }
        busy = true
        Task {
            do { let r = try await LibraryPick.set(kind, path); info = r; message = r.scan.map(LibraryPick.scanText) }
            catch { message = error.localizedDescription }
            busy = false
        }
    }
    func rescan() {
        busy = true
        Task {
            do { let r = try await API.send(LibraryPick.Rescan.self, "POST", "library/rescan"); info = r.library; message = LibraryPick.scanText(r.scan)
                 NotificationCenter.default.post(name: Engine.booted, object: nil) }          // 左栏与列表跟着重读
            catch { message = error.localizedDescription }
            busy = false
        }
    }
}

// 首次启动引导（G4）：书库没选好或默认模型服务商没填密钥时出现；每一步都可以「稍后再说」。做完或跳过后不再出现，之后在设置里改
struct SetupGuideHost: ViewModifier {
    @State private var setup: SetupInfo?
    func body(content: Content) -> some View {
        content
            .task {
                guard !UserDefaults.standard.bool(forKey: "setupGuideDone") else { return }
                await Engine.shared.waitReady()
                if let s = try? await API.get(SetupInfo.self, "setup"), !s.done { setup = s }
            }
            .sheet(isPresented: Binding(get: { setup != nil }, set: { if !$0 { setup = nil } })) {
                if let s = setup { SetupGuide(info: s) { UserDefaults.standard.set(true, forKey: "setupGuideDone"); setup = nil }.interactiveDismissDisabled() }
            }
    }
}
struct SetupGuide: View {
    let info: SetupInfo
    var finish: () -> Void
    @State private var at = 0
    @State private var library: LibraryInfo?
    @State private var key = ""
    @State private var keySaved = false
    @State private var message: String?
    @State private var busy = false
    var todo: [SetupInfo.Step] { info.steps.filter { !$0.done } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if at < todo.count {
                let step = todo[at]
                HStack {
                    Image(systemName: step.id == "key" ? "key" : "books.vertical")
                        .font(.title2).foregroundStyle(LibraryStyle.accent)
                    Text(step.id == "key" ? "设置 \(info.model.name) 密钥" : step.name).font(.title2.weight(.semibold))
                    Spacer()
                    if todo.count > 1 { Text("\(at + 1) / \(todo.count)").monospacedDigit().foregroundStyle(.secondary) }
                }
                if step.id == "library" { libraryStep } else { keyStep }
            } else { endStep }
        }
        .padding(24).frame(width: 480, alignment: .leading)
    }
    @ViewBuilder var libraryStep: some View {
        Text("选择已有的 Paper Library或存放 PDF 的文件夹。原文件保持不变。").fixedSize(horizontal: false, vertical: true)
        if let l = library {
            SettingsFolder(l.shownPath)
            if let scan = l.scan { Text(LibraryPick.scanText(scan)).foregroundStyle(.secondary) }
        }
        if let m = message { Text(m).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
        HStack {
            Button("选择 Paper Library…") { choose("si") }.disabled(busy)
            Button("选择 PDF 文件夹…") { choose("folder") }.disabled(busy)
            Spacer()
            if library == nil { Button("稍后再说") { next() } }
            else { Button(at + 1 < todo.count ? "下一步" : "完成") { next() }.keyboardShortcut(.defaultAction) }
        }
    }
    @ViewBuilder var keyStep: some View {
        Text("翻译、摘要和问答需要密钥。密钥保存在本机钥匙串，可在「密钥与用量」更换。").fixedSize(horizontal: false, vertical: true)
        SecureField("密钥", text: $key).textFieldStyle(.roundedBorder).disabled(keySaved)
        if Core.candidate { Text("本版本的密钥独立保存。付费服务默认关闭，可在「通用」临时开启。").font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
        if keySaved { Text("密钥已保存。").font(.callout).foregroundStyle(.secondary) }
        if let m = message { Text(m).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
        HStack {
            Spacer()
            if keySaved { Button(at + 1 < todo.count ? "下一步" : "完成") { next() }.keyboardShortcut(.defaultAction) }
            else {
                Button("稍后再说") { next() }
                Button("保存") { saveKey() }.keyboardShortcut(.defaultAction).disabled(busy || key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }
    // 换了书库：要重新启动才生效，说清楚再走
    @ViewBuilder var endStep: some View {
        Text("设置完成").font(.title3.weight(.semibold))
        Text("书库已更改，重新启动应用后生效。").font(.callout).fixedSize(horizontal: false, vertical: true)
        HStack { Spacer(); Button("稍后") { finish() }; Button("退出应用") { finish(); NSApp.terminate(nil) }.keyboardShortcut(.defaultAction) }
    }
    func next() {
        message = nil; at += 1
        if at >= todo.count, library?.restart_required != true { finish() }
    }
    func choose(_ kind: String) {
        guard let path = LibraryPick.folder(kind == "si" ? "选择 Paper Library所在的文件夹" : "选择存放 PDF 的文件夹") else { return }
        busy = true; message = nil
        Task {
            do { library = try await LibraryPick.set(kind, path) } catch { message = error.localizedDescription }
            busy = false
        }
    }
    func saveKey() {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        busy = true; message = nil
        Task {
            do { try await SpeechCatalog.shared.setKey(info.model.provider, k); key = ""; keySaved = true }
            catch { message = error.localizedDescription }
            busy = false
        }
    }
}

// 文件与数据：「加入 PDF」的阅读稿放哪里；音频文件夹与封存；每天的备份
struct FileSettings: View {
    @State private var backupError = Core.backupFailure
    @State private var retryingBackup = false
    @State private var importDir = ""
    @State private var checking = true
    @State private var revision = 0
    private var absent: String { checking ? "正在加载…" : "暂时不可用" }
    @State private var audio: [String: Any] = [:]
    @State private var info: [String: Any] = [:]
    @State private var message: String?
    @State private var plan: [String: Any]?
    @State private var busy = false

    func mb(_ v: Any?) -> String { let b = (v as? NSNumber)?.doubleValue ?? 0; return b >= 1e9 ? String(format: "%.1f GB", b / 1e9) : String(format: "%.0f MB", b / 1e6) }
    private func backupDate(_ file: String) -> String {
        guard let match = file.wholeMatch(of: #/reader-(\d{4})(\d{2})(\d{2})\.json/#) else { return file }
        return "\(match.1) 年 \(match.2) 月 \(match.3) 日"
    }
    var pending: [String: Any] { ((audio["archive"] as? [String: Any])?["total"] as? [String: Any]) ?? [:] }

    private func finder(_ name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: "folder.badge.magnifyingglass") }
            .buttonStyle(.borderless)
            .help("在访达中显示\(name)")
            .accessibilityLabel("在访达中显示\(name)")
    }

    var body: some View {
        Form {
            LibrarySettings()
            Section {
                LabeledContent(Core.candidate ? "PDF 副本与阅读稿" : "导入的 PDF") {
                    HStack(spacing: 12) {
                        if importDir.isEmpty { Text(absent).foregroundStyle(.secondary) }
                        else { SettingsFolder(importDir) }
                        if !Core.candidate { Button("更改…") { changeDir() } }
                        finder("导入目录") { reveal("imports/dir/reveal", [:]) }
                    }
                }
                LabeledContent("朗读音频") {
                    HStack(spacing: 12) {
                        if let folder = audio["folder"] as? String {
                            Text(mb((audio["total"] as? [String: Any])?["bytes"])).monospacedDigit().foregroundStyle(.secondary)
                            SettingsFolder(folder)
                        } else { Text(absent).foregroundStyle(.secondary) }
                        finder("音频目录") { reveal("reveal", ["target": "cache"]) }
                    }
                }
                let files = pending["files"] as? Int ?? 0
                LabeledContent("未使用的音频") {
                    HStack(spacing: 12) {
                        Text(audio.isEmpty ? absent : files > 0 ? "\(files) 段 · \(mb(pending["bytes"]))" : "无").foregroundStyle(.secondary)
                        Button(busy ? "处理中…" : "封存…") { Task { await archive(dry: true) } }
                            .disabled(busy || files == 0)
                    }
                }
            } header: { Text("本机存储") }
            Section {
                let b = (info["backups"] as? [String: Any]) ?? [:]
                LabeledContent("每日备份") {
                    HStack(spacing: 12) {
                        Text((b["keep"] as? Int).map { "保留最近 \($0) 份" } ?? absent).foregroundStyle(.secondary)
                        finder("数据目录") { reveal("reveal", ["target": "db"]) }
                    }
                }
                if let latest = b["latest"] as? String {
                    LabeledContent("最近备份") { Text("\(backupDate(latest)) · 共 \(b["count"] as? Int ?? 0) 份").foregroundStyle(.secondary).help(latest) }
                }
                if let reason = backupError {
                    HStack {
                        Label(reason, systemImage: "exclamationmark.triangle").fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button(retryingBackup ? "重试中…" : "重试") {
                            retryingBackup = true
                            Task {
                                await Core.retryBackup()
                                backupError = Core.backupFailure
                                await load()
                                retryingBackup = false
                            }
                        }.disabled(retryingBackup)
                    }
                }
            } header: { Text("数据备份") } footer: { if let m = message { Text(m) } }
            if !checking && (importDir.isEmpty || audio["folder"] == nil || info["backups"] == nil) {
                LabeledContent("部分存储信息无法读取") { Button("重试") { Task { await load() } } }
            }
        }
        .formStyle(.grouped)
        .task { backupError = Core.backupFailure; await load() }
        .onReceive(NotificationCenter.default.publisher(for: Core.backupStatusChanged)) { _ in
            backupError = Core.backupFailure
            if !retryingBackup { Task { await load() } }
        }
        .confirmationDialog("封存未使用的音频？", isPresented: Binding(get: { plan != nil }, set: { if !$0 { plan = nil } }), titleVisibility: .visible) {
            Button("封存") { Task { await archive(dry: false) } }
            Button("取消", role: .cancel) {}
        } message: {
            let t = (plan?["total"] as? [String: Any]) ?? [:]
            Text("\(t["files"] as? Int ?? 0) 段音频（\(mb(t["bytes"]))）将移到「\(plan?["dest_display"] as? String ?? "下载")」。再次朗读时需要重新合成，可能产生费用。")
        }
    }

    func load() async {
        checking = true
        revision += 1
        let request = revision
        let folder = try? await API.get(Raw.self, "imports")
        let files = try? await API.get(Raw.self, "audio-library")
        let settings = try? await API.get(Raw.self, "settings/info")
        guard !Task.isCancelled, request == revision else { return }
        importDir = (folder?.value["dir_tilde"] as? String) ?? ""
        audio = files?.value ?? [:]
        info = settings?.value ?? [:]
        checking = false
    }
    func changeDir() {
        let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true; p.prompt = "选择"
        guard p.runModal() == .OK, let url = p.url else { return }
        Task {
            do { importDir = (try await API.send(Raw.self, "POST", "imports/dir", body: ["path": url.path]).value["dir_tilde"] as? String) ?? url.path; message = "存放位置已更改" }
            catch { message = "存放位置更改失败：\(error.localizedDescription)" }
        }
    }
    func reveal(_ path: String, _ body: [String: Any]) {
        Task {
            do { let r = try await API.send(Raw.self, "POST", path, body: body).value; if r["opened"] as? Bool == false { message = "未在访达中打开：\(r["path"] as? String ?? "")" } }
            catch { message = "打开失败：\(error.localizedDescription)" }
        }
    }
    func archive(dry: Bool) async {
        busy = true; defer { busy = false }
        do {
            let r = try await API.send(Raw.self, "POST", "audio-library/archive", body: ["dry_run": dry]).value
            if dry { if ((r["total"] as? [String: Any])?["files"] as? Int ?? 0) > 0 { plan = r } else { message = "当前没有未使用的音频" } }
            else { message = "已封存 \(r["moved"] as? Int ?? 0) 段（\(mb(r["moved_bytes"]))）到「\(r["dest_display"] as? String ?? "")」" + ((r["failed"] as? Int ?? 0) > 0 ? "；\(r["failed"] as? Int ?? 0) 段未能移动" : ""); await load() }
        } catch { message = "音频封存失败：\(error.localizedDescription)" }
    }
}

// 引用：复制 APA／BibTeX、在访达中显示、用系统打开 PDF
enum Cite {
    struct Ack: Decodable { }
    @MainActor static func copy(_ pid: String, _ format: String) {
        Task {
            do {
                let t = try await API.get(ExportText.self, "paperlib/papers/\(pid)/export", ["format": format]).text
                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(t, forType: .string)
                Toast.show("\(format == "apa" ? "APA" : "BibTeX") 引用已复制")
            } catch { Toast.show("引用复制失败：\(error.localizedDescription)") }
        }
    }
    @MainActor static func reveal(_ pid: String, pdf: Bool) {
        Task {
            do { _ = try await API.post(Ack.self, "paperlib/papers/\(pid)/reveal", body: pdf ? ["open": "pdf"] : [:]) }
            catch { Toast.show((pdf ? "PDF 打开失败：" : "无法在访达中显示：") + error.localizedDescription) }
        }
    }
}

// 在自己的高亮和笔记里搜（A16）：每条带所在的文献，点开跳到原处
struct NoteHit: Decodable, Identifiable, Hashable {
    let id: String; let doc_id: String; let doc_title: String?; let kind: String?; let model: String?; let text: String; let sec: String?; let anchor: Note.Anchor?; let created_at: String?
    var isHighlight: Bool { kind == "me" && model == "highlight" }
    // 下面那一行小字：哪一种、哪篇文献、哪一节、哪天记的
    var meta: String {
        var parts: [String] = [isHighlight ? "高亮" : (kind == "ai" ? "AI 笔记" : "笔记"), doc_title ?? doc_id]
        if let s = sec, !s.isEmpty { parts.append(s) }
        if let d = created_at { parts.append(String(d.prefix(10))) }
        return parts.joined(separator: " · ")
    }
}
struct NoteHits: Decodable { let total: Int; let items: [NoteHit] }
// The result belongs to one specific submission. Cancelling a SwiftUI task
// alone cannot prevent a late response from a non-cancellable data source.
struct LookupPage<Value> {
    struct Request: Equatable {
        let text: String
        var scope = ""
        var attempt = UUID()
    }
    private(set) var request: Request?
    private(set) var result: Value?
    private(set) var failed = false
    var loading: Bool { request != nil && result == nil && !failed }

    mutating func begin(_ next: Request) {
        request = next
        result = nil
        failed = false
    }
    mutating func finish(_ next: Request, _ value: Value?) {
        guard request == next, loading else { return }
        result = value
        failed = value == nil
    }
}

struct NoteFinder: View {
    @EnvironmentObject var store: Store
    @Binding var isPresented: Bool
    @State private var q = ""
    @State private var kind = ""
    @State private var page = LookupPage<NoteHits>()
    @State private var attempt = UUID()
    private var request: LookupPage<NoteHits>.Request { .init(text: q, scope: kind, attempt: attempt) }
    private var hits: [NoteHit] { page.request == request ? page.result?.items ?? [] : [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("搜索高亮与笔记").font(.headline)
            HStack {
                TextField("关键词（可留空）", text: $q).textFieldStyle(.roundedBorder)
                Picker("", selection: $kind) { Text("高亮和笔记").tag(""); Text("仅高亮").tag("highlight"); Text("仅笔记").tag("note") }.labelsHidden().fixedSize()
            }
            HStack {
                Text(countLine).font(.caption).foregroundStyle(.secondary)
                if page.request == request && page.failed { Button("重试") { attempt = UUID() }.buttonStyle(.link) }
            }
            List(hits) { h in
                VStack(alignment: .leading, spacing: 4) {
                    Text(Typo.mix(h.text, size: 13)).font(.reading(13)).lineLimit(4).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                    Text(h.meta)
                        .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { open(h) }
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { open(h) }
            }
            .listStyle(.inset)
            HStack { Spacer(); Button("关闭") { isPresented = false }.keyboardShortcut(.cancelAction) }
        }
        .padding(18).frame(width: 620, height: 520)
        .task(id: request) {
            let key = request
            page.begin(key)
            if !key.text.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
            guard !Task.isCancelled else { return }
            let r = try? await API.get(NoteHits.self, "notes/search", ["q": key.text, "kind": key.scope, "limit": "200"])
            if !Task.isCancelled { page.finish(key, r) }
        }
    }
    var countLine: String {
        guard page.request == request, !page.loading else { return "正在查找…" }
        guard let total = page.result?.total else { return "暂时无法读取笔记与高亮" }
        return total > hits.count ? "共 \(total) 条，显示前 \(hits.count) 条" : "共 \(total) 条"
    }
    func open(_ h: NoteHit) {
        if let d = store.docs[h.doc_id] { store.selection = Store.row(d) }
        else { store.selection = Row(id: h.doc_id, title: h.doc_title ?? h.doc_id, titleZh: nil, byline: "", journal: nil, hasPDF: false, hasDraft: true, hasSummary: false, state: nil, progress: 0, paperId: nil, docId: h.doc_id) }
        if let b = h.anchor?.b { store.noteJump = (h.doc_id, b) }
        isPresented = false
    }
}

// 找引用：写一句话，找书库里最像的原文片段（只在本机的全文里找，不联网、不用模型；只认英文）
struct CiteFinder: View {
    @EnvironmentObject var store: Store
    @Binding var isPresented: Bool
    @State private var q = ""
    @State private var page = LookupPage<CiteList>()
    private var term: String { q.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var busy: Bool { page.loading && page.request?.text == term }
    private var hits: [CiteHit] { page.request?.text == term ? page.result?.items ?? [] : [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("查找引用").font(.headline)
            HStack {
                TextField("输入一句英文", text: $q).textFieldStyle(.roundedBorder).onSubmit { search() }
                Button(busy ? "查找中…" : "查找") { search() }.disabled(q.trimmingCharacters(in: .whitespaces).isEmpty || busy)
            }
            if page.request?.text == term, page.failed {
                HStack {
                    Text("暂时无法查找引用").font(.caption).foregroundStyle(.secondary)
                    Button("重试") { search() }.buttonStyle(.link)
                }
            } else if page.request?.text == term, let r = page.result, r.items.isEmpty {
                Text(r.note ?? "未找到相近的句子").font(.caption).foregroundStyle(.secondary)
            }
            List(hits) { h in
                VStack(alignment: .leading, spacing: 4) {
                    Text(Typo.mix(h.title ?? h.paper_id, size: 13, weight: .semibold)).font(.reading(13)).fixedSize(horizontal: false, vertical: true)
                    Text([h.authors ?? "", h.year.map(String.init) ?? "", h.source_line ?? h.journal ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")).font(.system(size: 11)).foregroundStyle(.secondary)
                    if let t = h.quote { Text(Typo.mix(t + (h.page.map { "  p. \($0)" } ?? ""), size: 12)).font(.reading(12)).foregroundStyle(.secondary).lineSpacing(3).fixedSize(horizontal: false, vertical: true) }
                }
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { open(h) }
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { open(h) }
                .contextMenu {
                    Button("复制 APA 引用") { if hits.contains(h) { Cite.copy(h.paper_id, "apa") } }
                    Button("复制 BibTeX 引用") { if hits.contains(h) { Cite.copy(h.paper_id, "bibtex") } }
                }
            }
            .listStyle(.inset)
            HStack { Spacer(); Button("关闭") { isPresented = false }.keyboardShortcut(.cancelAction) }
        }
        .padding(18).frame(width: 620, height: 520)
        .onChange(of: term) { _, value in
            if page.request?.text != value { page = LookupPage() }
        }
        .task(id: page.request) {
            guard let key = page.request, page.loading else { return }
            let result = try? await API.get(CiteList.self, "paperlib/cite", ["q": key.text, "limit": "12"])
            if !Task.isCancelled { page.finish(key, result) }
        }
    }
    func open(_ h: CiteHit) {
        guard hits.contains(h) else { return }
        store.selection = Row(id: h.paper_id, title: h.title ?? h.paper_id, titleZh: nil, byline: "", journal: h.source_line ?? h.journal, hasPDF: true, hasDraft: true, hasSummary: false,
                              state: nil, progress: 0, paperId: h.paper_id, docId: nil)
        if let pg = h.page { store.pageJump = (h.paper_id, pg) }
        isPresented = false
    }
    func search() {
        guard !term.isEmpty, !busy else { return }
        page.begin(.init(text: term))
    }
}

// 导出全部笔记：服务器给一份 Markdown，存到用户选的位置
enum Notes {
    @MainActor static func exportAll() {
        let p = NSSavePanel()
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd"
        p.nameFieldStringValue = "文献阅读器_全部笔记_\(f.string(from: Date())).md"
        guard p.runModal() == .OK, let url = p.url else { return }
        Task {
            do { try (try await API.data("export/notes", ["doc": "all"])).write(to: url); Toast.show("笔记已导出：\(url.lastPathComponent)") }
            catch { Toast.show("笔记导出失败：\(error.localizedDescription)") }
        }
    }
}

// 偏好（服务器上的）：读一份、改几项
struct Prefs {
    static func get() async -> [String: Any] {
        guard let d = try? await API.data("prefs"), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [:] }
        return (o["prefs"] as? [String: Any]) ?? [:]
    }
    struct Ack: Decodable { }
    static func set(_ values: [String: Any]) async -> String? {
        do { _ = try await API.post(Ack.self, "prefs", body: values); return nil } catch { return error.localizedDescription }
    }
}

// 朗读：新文献默认的声音和语言；朗读规则（对所有文献生效，改了按「应用」）
struct SpeechSettings: View {
    @ObservedObject private var catalog = SpeechCatalog.shared
    @State private var voice = ""               // 读到偏好与声音目录之前是空的
    @State private var savedVoice = ""          // 偏好里存着的值：和它不同才送出
    @State private var lang = "zh"
    @State private var skipMode = "cite"
    @State private var figMode = "note"
    @State private var skipUrls = true
    @State private var skipMeta = true
    @State private var skipRefs = true
    @State private var saved: [String: AnyHashable] = [:]
    @State private var message: String?
    @State private var busy = false

    var rules: [String: Any] { ["skipMode": skipMode, "skipUrls": skipUrls, "figMode": figMode, "skipMeta": skipMeta, "skipRefs": skipRefs] }
    var changed: Bool { (rules as? [String: AnyHashable]) != saved }

    var body: some View {
        Form {
            SpeechProviderSettings()
            Section("新文献默认设置") {
                Picker("声音", selection: $voice) { ForEach(catalog.choices(voice)) { Text($0.name).tag($0.id) } }
                    .disabled(catalog.choices(voice).isEmpty)
                    .onChange(of: voice) { _, v in
                        guard !v.isEmpty, v != savedVoice else { return }
                        Task { message = await Prefs.set(Core.next && v.hasPrefix("plus:") ? ["new_voice": v, "new_source": "cloud"] : ["new_voice": v]); if message == nil { savedVoice = v } }
                    }
                Picker("语言", selection: $lang) { Text("中英文").tag("all"); Text("仅中文").tag("zh"); Text("仅英文").tag("en") }
                    .onChange(of: lang) { _, v in Task { message = await Prefs.set(["new_lang": v]) } }
            }
            Section {
                Picker("括号与引用", selection: $skipMode) { Text("仅跳过引用").tag("cite"); Text("跳过所有括号").tag("all"); Text("全部朗读").tag("none") }
                Toggle("跳过网址与 DOI", isOn: $skipUrls)
                Picker("图片与表格", selection: $figMode) { Text("仅朗读提示句").tag("note"); Text("朗读提示句和表格内容").tag("read"); Text("跳过").tag("skip") }
                Toggle("跳过文首信息", isOn: $skipMeta)
                Toggle("跳过文末信息", isOn: $skipRefs)
                HStack {
                    if let message { Text(message).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                    Spacer()
                    Button(busy ? "应用中…" : "应用") { apply() }.disabled(!changed || busy)
                }
            } header: { Text("朗读规则") }
        }
        .formStyle(.grouped)
        .task { await load() }
        // 声音只在目录读到、或换了语音服务商之后重读；朗读规则不跟着重读，免得盖掉还没按「应用」的改动
        .task(id: "\(catalog.data == nil)|\(catalog.tidied)") { await loadVoice() }
    }

    func loadVoice() async {
        let v = await Prefs.get()["new_voice"] as? String ?? ""
        guard !Task.isCancelled else { return }
        savedVoice = v
        voice = catalog.data == nil || catalog.voices.contains { $0.id == v } ? v : catalog.defaultVoice
    }
    func load() async {
        let p = await Prefs.get()
        lang = p["new_lang"] as? String ?? lang
        if let r = p["rules"] as? [String: Any] {
            skipMode = r["skipMode"] as? String ?? skipMode; figMode = r["figMode"] as? String ?? figMode
            skipUrls = r["skipUrls"] as? Bool ?? skipUrls; skipMeta = r["skipMeta"] as? Bool ?? skipMeta; skipRefs = r["skipRefs"] as? Bool ?? skipRefs
        }
        saved = (rules as? [String: AnyHashable]) ?? [:]
    }
    func apply() {
        busy = true
        Task {
            do { try await Scripter.applyRules(rules); saved = (rules as? [String: AnyHashable]) ?? [:]; message = "朗读规则已应用" }
            catch { message = "朗读规则应用失败：\(error.localizedDescription)" }
            busy = false
        }
    }
}

// 模型服务商（G2）：服务商的新增、修改、删除与密钥；每项工作用哪一家、哪个模型。接口见内核 ProvidersCore.swift
struct ProviderInfo: Decodable, Identifiable {
    struct M: Decodable { let id: String; let name: String }
    let id: String; let name: String; let base: String; let model: String; let models: [M]
    let builtin: Bool; let modified: Bool; let configured: Bool; let chat: Bool; let tts: Bool
}
struct ProviderTask: Decodable, Identifiable {
    let task: String; let name: String; let provider: String; let model: String; let model_name: String
    let chosen_provider: String?; let chosen_model: String?
    var id: String { task }
}
struct ProvidersOut: Decodable { let providers: [ProviderInfo]; let tasks: [ProviderTask]; let default_provider: String }
struct ProviderDraft: Identifiable {
    let id = UUID()
    var isNew = true, tts = false              // tts：这一家同时做朗读语音，接口地址两边共用
    var code = "", name = "", base = "", model = "", others = ""
}

struct ProviderDetails: View {
    let name: String
    let address: String
    let model: String
    let keyMask: String?
    @State private var presented = false

    var body: some View {
        Button { presented.toggle() } label: { Image(systemName: "info.circle") }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            .accessibilityLabel("\(name) 服务详情")
            .help("查看服务地址与配置")
            .popover(isPresented: $presented) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(name).font(.headline)
                    Text(verbatim: address).textSelection(.enabled)
                    if !model.isEmpty { Text(model).foregroundStyle(.secondary).textSelection(.enabled) }
                    if let keyMask { Text(verbatim: keyMask).monospaced().foregroundStyle(.secondary) }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 340, alignment: .leading)
                .padding(16)
            }
    }
}

struct ProviderSettings: View {
    struct KeyInfo: Decodable { let configured: Bool?; let masked: String? }
    @ObservedObject private var catalog = SpeechCatalog.shared      // 遮住的密钥、代号查重与「朗读语音服务」一节共用
    @State private var data: ProvidersOut?
    @State private var draft: ProviderDraft?
    @State private var keyFor: ProviderInfo?
    @State private var removing: ProviderInfo?
    @State private var removingSpeech = ""      // 要删的这一家也做朗读语音时，确认框里多说的几句
    @State private var message: String?

    var body: some View {
        Section {
            ForEach((data?.providers ?? []).filter(\.chat)) { p in        // 只做语音的在「朗读语音服务」里
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(p.name).fontWeight(.medium)
                            ProviderDetails(name: p.name, address: p.base, model: p.model, keyMask: p.configured ? catalog.masked[p.id] : nil)
                        }
                        Text(p.modified || !p.builtin ? p.base : p.model)
                            .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    Spacer()
                    Button(p.configured ? "更换密钥…" : "设置密钥…") { keyFor = p }
                    Menu {
                        Button("编辑服务商…") { draft = ProviderDraft(isNew: false, tts: p.tts, code: p.id, name: p.name, base: p.base, model: p.model, others: p.models.map(\.id).filter { $0 != p.model }.joined(separator: ", ")) }
                        if !p.builtin { Button("删除服务商…", role: .destructive) { askRemove(p) } }
                        else if p.modified { Button("恢复默认…") { removing = p } }
                    } label: { Label("管理 \(p.name)", systemImage: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).labelStyle(.iconOnly).fixedSize()
                    .help("管理 \(p.name)")
                }
            }
            Button { draft = ProviderDraft() } label: { Label("新增服务商…", systemImage: "plus") }.buttonStyle(.borderless)
        } header: { Text("模型服务商") } footer: {
            if let m = message { Text(m) }
        }
        .task(id: catalog.version) { await load() }          // 「朗读语音服务」一节改了什么，这里跟着重读
        .sheet(item: $draft) { d in ProviderEditor(draft: d) { data = $0; message = nil; Task { await catalog.reload() } } }
        .sheet(item: $keyFor) { p in ProviderKeySheet(id: p.id, name: p.name) { message = nil } }
        .confirmationDialog(removing.map { $0.builtin ? "将「\($0.name)」恢复为默认设置？" : "删除服务商「\($0.name)」？" } ?? "", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible) {
            if let p = removing {
                Button(p.builtin ? "恢复默认" : "删除", role: .destructive) { remove(p) }
                Button("取消", role: .cancel) { removing = nil }
            }
        } message: {
            if let p = removing { Text(p.builtin ? "接口地址与模型将恢复为内置的值，密钥保留。" : "指定给这家服务商的工作将改用默认服务商。" + removingSpeech) }
        }
        if let d = data {
            let chat = d.providers.filter(\.chat)
            Section {
                Picker("默认服务商", selection: Binding(get: { d.default_provider }, set: { v in put(["default_provider": v]) })) {
                    ForEach(chat) { Text($0.name).tag($0.id) }
                }
                DisclosureGroup("按任务选择模型") {
                    ForEach(d.tasks) { t in
                        taskRow(t, providers: chat)
                    }
                }
            } header: { Text("模型选择") }
        }
    }

    private func taskRow(_ t: ProviderTask, providers: [ProviderInfo]) -> some View {
        let using = providers.first { $0.id == t.provider }
        return LabeledContent(t.name) {
            HStack(spacing: 8) {
                Picker("服务商", selection: Binding(get: { t.chosen_provider ?? "" }, set: { v in put(["tasks": [t.task: ["provider": v.isEmpty ? NSNull() : v as Any, "model": NSNull()]]]) })) {
                    Text("跟随默认").tag("")
                    ForEach(providers) { Text($0.name).tag($0.id) }
                }.labelsHidden().fixedSize().accessibilityLabel("\(t.name)服务商")
                Picker("模型", selection: Binding(get: { t.chosen_model ?? "" }, set: { v in put(["tasks": [t.task: ["model": v.isEmpty ? NSNull() : v as Any]]]) })) {
                    Text("默认模型").tag("")
                    ForEach(using?.models ?? [], id: \.id) { Text($0.name).tag($0.id) }
                    if let m = t.chosen_model, using?.models.contains(where: { $0.id == m }) != true { Text(m).tag(m) }
                }.labelsHidden().fixedSize().frame(minWidth: 150, alignment: .trailing).accessibilityLabel("\(t.name)模型")
            }
        }
    }

    func load() async {
        do { data = try await API.get(ProvidersOut.self, "providers") } catch { message = error.localizedDescription }
    }
    func put(_ body: [String: Any]) {
        Task {
            do { data = try await API.send(ProvidersOut.self, "PUT", "providers/tasks", body: body); message = nil }
            catch { message = error.localizedDescription }
        }
    }
    func askRemove(_ p: ProviderInfo) {
        Task {
            var lines = p.tts ? ["这家服务商的语音设置将一并删除。"] : []
            if p.tts, catalog.data?.active == p.id {
                do { lines += try await catalog.fallbackLines() } catch { message = "服务商删除失败：\(SpeechCatalog.reason(error))"; return }
            }
            removingSpeech = lines.map { "\n" + $0 }.joined(); removing = p
        }
    }
    func remove(_ p: ProviderInfo) {
        removing = nil
        let switching = !p.builtin && catalog.data?.active == p.id       // 删的正是朗读在用的一家：内核先把朗读切回内置的一家
        let running = Jobs.shared?.runningAudio.map(\.id) ?? []
        Task {
            do {
                data = try await API.send(ProvidersOut.self, "DELETE", "providers/\(p.id)"); message = nil
                if !p.builtin { catalog.forget(p.id) }
                if switching { await Jobs.shared?.cancelQueuedAudio(except: running) }
                await catalog.reload()
                if switching { await catalog.tidy() }
            } catch {
                if case APIError.http(let status, _) = error, status >= 500 { message = "服务商删除失败：\(SpeechCatalog.reason(error))" }
                else { message = error.localizedDescription }
            }
        }
    }
}

// 新增或修改一家服务商
struct ProviderEditor: View {
    @State var draft: ProviderDraft
    var done: (ProvidersOut) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(draft.isNew ? "新增服务商" : "编辑服务商").font(.headline).padding([.top, .horizontal], 20)
            Form {
                if draft.isNew {
                    TextField("代号", text: $draft.code, prompt: Text("例如 openai"))
                    Text("仅限小写字母、数字、连字符和下划线。保存后无法更改。").font(.callout).foregroundStyle(.secondary)
                }
                TextField("名称", text: $draft.name, prompt: Text("显示在界面上的名称"))
                TextField("接口地址", text: $draft.base, prompt: Text("https://…/v1"))
                if draft.tts { Text("朗读语音服务使用同一接口地址，修改后一并生效。").font(.caption).foregroundStyle(.secondary) }
                TextField("默认模型", text: $draft.model, prompt: Text("模型的标识"))
                TextField("其他可选模型", text: $draft.others, prompt: Text("多个模型以逗号分隔，可留空"))
            }.formStyle(.grouped).scrollDisabled(true)
            if let e = error { Text(e).font(.caption).foregroundStyle(.red).padding(.horizontal, 20).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") { save() }.keyboardShortcut(.defaultAction).disabled(busy || (draft.isNew && trim(draft.code).isEmpty))
            }.padding(20)
        }.frame(width: 460)
    }
    func trim(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
    func save() {
        // 代号和别家重复（包括只做语音、这里看不到的）会把那一家改掉：先拦下
        if draft.isNew, SpeechCatalog.shared.all.contains(where: { $0.id == trim(draft.code) }) { error = "这个代号已被其他服务商使用。"; return }
        busy = true
        let others = draft.others.split(whereSeparator: { ",，\n".contains($0) }).map { trim(String($0)) }.filter { !$0.isEmpty }
        let body: [String: Any] = ["name": trim(draft.name), "base": trim(draft.base), "model": trim(draft.model), "models": others]
        Task {
            do { done(try await API.send(ProvidersOut.self, "PUT", "providers/\(trim(draft.code))", body: body)); dismiss() }
            catch { self.error = error.localizedDescription }
            busy = false
        }
    }
}

// 填一家服务商的密钥：只进钥匙圈，界面上只显示遮住的样子
struct ProviderKeySheet: View {
    let id: String, name: String
    var done: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(name) 的密钥").font(.headline)
            SecureField("密钥", text: $key).textFieldStyle(.roundedBorder)
            Text("密钥保存在本机的钥匙串中。").font(.caption).foregroundStyle(.secondary)
            if let e = error { Text(e).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") { save() }.keyboardShortcut(.defaultAction).disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(20).frame(width: 400)
    }
    func save() {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            do {
                try await SpeechCatalog.shared.setKey(id, k)
                done(); dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}

// 密钥与用量：模型服务商及其密钥（ProviderSettings）；本月与上月的用量，单价自己填，程序只做乘法
struct KeySettings: View {
    struct Month: Decodable {
        struct P: Decodable { let tts_chars: Double? }
        let month: String; let ds_in: Double?; let ds_hit: Double?; let ds_out: Double?; let cloud_chars: Double?      // cloud_chars 只是内置那一家的语音
        let ds_ocr_pages: Double?
        let providers: [String: P]?
    }
    @ObservedObject private var catalog = SpeechCatalog.shared
    struct Usage: Decodable { let months: [Month] }
    @State private var months: [Month] = []
    @State private var usageFailed = false
    @State private var usageAttempt = 0
    @State private var which = 0
    @State private var pIn = ""
    @State private var pHit = ""
    @State private var pOut = ""
    @State private var pTts = ""
    // https://api-docs.deepseek.com/zh-cn/quick_start/pricing/ 2026-12-17，人民币／千页
    private static let ocrReferencePrice = "1.5"
    @State private var pOCR = KeySettings.ocrReferencePrice
    @State private var savedRates: [String: String] = [:]
    private var rates: [String: String] {
        ["price_in": pIn, "price_hit": pHit, "price_out": pOut, "price_tts": pTts, "price_ocr": pOCR]
    }
    @State private var loaded = false
    @State private var message: String?

    var body: some View {
        Form {
            ProviderSettings()
            Section {
                if usageFailed {
                    LabeledContent("暂时无法读取用量") { Button("重试") { usageAttempt += 1 } }
                } else if months.isEmpty {
                    Text(loaded ? "暂无用量记录" : "正在加载…").foregroundStyle(.secondary)
                } else {
                    Picker("月份", selection: $which) { ForEach(Array(months.enumerated()), id: \.offset) { k, m in Text(k == 0 ? "本月" : k == 1 ? "上月" : m.month).tag(k) } }
                        .pickerStyle(.segmented).labelsHidden()
                }
                if months.indices.contains(which) {
                    let m = months[which]
                    row("输入", (m.ds_in ?? 0) - (m.ds_hit ?? 0), 1e6, "万 token", $pIn, "元／百万")
                    row("输入 · 缓存", m.ds_hit ?? 0, 1e6, "万 token", $pHit, "元／百万")
                    row("输出", m.ds_out ?? 0, 1e6, "万 token", $pOut, "元／百万")
                    row("DeepSeek OCR", m.ds_ocr_pages ?? 0, 1e3, "页", $pOCR, "元／千页")
                    row(catalog.builtin.map { "语音 · \($0.name)" } ?? "语音", m.cloud_chars ?? 0, 1e4, "万字", $pTts, "元／万字")
                    ForEach(speech(m), id: \.id) { s in
                        LabeledContent { amounts(s.chars, 1e4, "万字", "元／万字", s.cost) { Text(s.price.map { String(format: "%g", $0) } ?? "—").monospacedDigit() } } label: { label(s.name) }
                    }
                    LabeledContent("预计合计") { Text(total(m)).monospacedDigit().fontWeight(.semibold) }
                }
            } header: { Text("用量与费用估算") } footer: {
                Text("OCR 只计成功识别的页数，默认每千页 1.5 元。本机缓存免费，校对和翻译另计。")
                if let m = message { Text(m) }
            }
        }
        .formStyle(.grouped)
        .task(id: usageAttempt) {
            loaded = false
            usageFailed = false
            await load()
            if !Task.isCancelled { loaded = true }
        }
        // 单价一改就存（停手半秒后），不用按回车
        .task(id: rates) {
            guard loaded, rates != savedRates else { return }
            try? await Task.sleep(for: .milliseconds(600))
            if !Task.isCancelled { savePrices() }
        }
    }

    func num(_ s: String) -> Double? { let t = s.trimmingCharacters(in: .whitespaces); return t.isEmpty ? nil : Double(t) }
    func cost(_ amount: Double, _ per: Double, _ price: String) -> Double? { amount <= 0 ? 0 : num(price).map { amount / per * $0 } }
    func row(_ name: String, _ amount: Double, _ per: Double, _ unit: String, _ price: Binding<String>, _ priceUnit: String) -> some View {
        LabeledContent {
            amounts(amount, per, unit, priceUnit, cost(amount, per, price.wrappedValue)) {
                TextField("\(name)单价", text: price, prompt: Text("单价")).labelsHidden().multilineTextAlignment(.trailing).onSubmit { savePrices() }
            }
        } label: { label(name) }
    }
    func label(_ name: String) -> some View { Text(name).fixedSize(horizontal: false, vertical: true) }
    func amounts<P: View>(_ amount: Double, _ per: Double, _ unit: String, _ priceUnit: String, _ cost: Double?, @ViewBuilder price: () -> P) -> some View {
        HStack(spacing: 8) {
            Text(per == 1e3 ? String(format: "%.0f 页", amount) : String(format: "%.1f %@", amount / 1e4, unit))
                .monospacedDigit().foregroundStyle(.secondary).frame(width: 110, alignment: .trailing)
            price().frame(width: 60, alignment: .trailing)
            Text(priceUnit).font(.caption).foregroundStyle(.secondary).frame(width: 56, alignment: .leading)
            Text(cost.map { money($0, showPageCost: per == 1e3) } ?? "—").monospacedDigit().frame(width: 76, alignment: .trailing)
        }
    }
    // 别家语音服务商当月的字数；单价在「朗读语音服务」里改，这里只读。已删除的查不到名称与单价
    func speech(_ m: Month) -> [(id: String, name: String, chars: Double, price: Double?, cost: Double?)] {
        (m.providers ?? [:]).compactMap { id, v in v.tts_chars.map { (id, $0) } }.sorted { $0.0 < $1.0 }.map { id, chars in
            let p = catalog.providers.first { $0.id == id }
            return (id, "语音 · " + (p?.name ?? (catalog.data == nil ? id : "\(id)（已删除）")), chars, p?.price, p?.price.map { chars / 1e4 * $0 })
        }
    }
    func money(_ value: Double, showPageCost: Bool) -> String {
        // 一页只需 0.0015 元，小额费用不要显示成零。
        String(format: showPageCost && value > 0 && value < 1 ? "%.4f 元" : "%.2f 元", value)
    }
    func total(_ m: Month) -> String {
        let pages = m.ds_ocr_pages ?? 0
        let parts = [cost((m.ds_in ?? 0) - (m.ds_hit ?? 0), 1e6, pIn), cost(m.ds_hit ?? 0, 1e6, pHit), cost(m.ds_out ?? 0, 1e6, pOut), cost(m.cloud_chars ?? 0, 1e4, pTts), cost(pages, 1e3, pOCR)] + speech(m).map(\.cost)
        return parts.contains { $0 == nil } ? "—" : money(parts.compactMap { $0 }.reduce(0, +), showPageCost: pages > 0)
    }
    func load() async {
        let usage = try? await API.get(Usage.self, "usage", ["months": "2"])
        let p = await Prefs.get()
        guard !Task.isCancelled else { return }
        usageFailed = usage == nil
        months = usage?.months ?? []
        func f(_ k: String) -> String { (p[k] as? NSNumber).map { String(format: "%g", $0.doubleValue) } ?? "" }
        pIn = f("price_in"); pHit = f("price_hit"); pOut = f("price_out"); pTts = f("price_tts")
        pOCR = p["price_ocr"] == nil ? Self.ocrReferencePrice : f("price_ocr")
        savedRates = rates
    }
    func savePrices() {
        // 填了但不是数字（比如「2元」）：不存，免得把原来存的单价清掉
        let edited = rates.filter { savedRates[$0.key] != $0.value }
        guard loaded, !edited.isEmpty else { return }
        if edited.values.contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty && num($0)?.isFinite != true }) { message = "单价须为数字"; return }
        if let price = num(pOCR), !price.isFinite || !(0...100000).contains(price) { message = "OCR 单价须在 0 到 100000 元之间"; return }
        Task {
            // 单独调整 OCR 时，不把其余单价和未设过的偏好一并写回。
            let v: [String: Any] = edited.mapValues { num($0).map { $0 as Any } ?? NSNull() }
            message = await Prefs.set(v).map { "单价保存失败：\($0)" }
            if message == nil { savedRates.merge(edited) { _, new in new } }
            if message == nil, edited["price_tts"] != nil, num(pTts) != catalog.builtin?.price { await catalog.reload() }        // 生成前的估价用目录里的单价
        }
    }
}
