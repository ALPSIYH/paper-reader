import SwiftUI
import UniformTypeIdentifiers

enum SettingsPage: String, Identifiable, CaseIterable {
    case speech, services, usage, files, connection
    var id: String { rawValue }
    var title: String { switch self { case .speech: "朗读"; case .services: "模型与语音服务"; case .usage: "密钥与用量"; case .files: "文件与数据"; case .connection: "同步" } }
    var symbol: String { switch self { case .speech: "speaker.wave.2"; case .services: "cpu"; case .usage: "key"; case .files: "folder"; case .connection: "arrow.triangle.2.circlepath" } }
}

extension View {
    func readerSettingsSurface() -> some View {
        scrollContentBackground(.hidden).background(ReaderPalette.paper)
    }
}

private struct SettingsIndex: View {
    @ObservedObject private var sync = MobileSyncController.shared
    @ScaledMetric(relativeTo: .body) private var requestedIconSize: CGFloat = 32
    private var iconSize: CGFloat { min(requestedIconSize, 48) }

    var body: some View {
        List {
            Section("朗读与服务") {
                entry(.speech)
                entry(.services)
                entry(.usage)
            }
            Section("文件与同步") {
                entry(.files)
                entry(.connection)
            }
        }
        .readerSettingsSurface()
    }

    private func entry(_ page: SettingsPage) -> some View {
        NavigationLink(value: page) {
            HStack(spacing: 12) {
                Image(systemName: page.symbol)
                    .font(.body.weight(.medium))
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .foregroundStyle(ReaderPalette.ink)
                    .frame(width: iconSize, height: iconSize)
                    .background(ReaderPalette.wash, in: RoundedRectangle(cornerRadius: iconSize * 0.3))
                    .accessibilityHidden(true)
                if page == .connection {
                    LabeledContent(page.title) {
                        Text(sync.settingsStatus(compact: true)).font(.subheadline)
                            .foregroundStyle(sync.settingsAttention ? ReaderPalette.ochre : ReaderPalette.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Text(page.title)
                }
            }
            .padding(.vertical, 3)
        }
    }
}

struct SettingsScreen: View {
    @EnvironmentObject private var speech: SpeechPlayer
    @Environment(\.dismiss) private var dismiss
    @State private var path: [SettingsPage]
    @State private var rules: ReadingRules?
    @State private var savedRules: ReadingRules?
    @State private var message: String?
    @State private var busy = false
    @State private var askToLeave = false
    @State private var leavingSheet = false
    init(initialPage: SettingsPage? = nil) { _path = State(initialValue: initialPage.map { [$0] } ?? []) }
    private var dirty: Bool { rules != savedRules }
    var body: some View {
        NavigationStack(path: $path) {
            SettingsIndex()
                .navigationTitle("设置").navigationBarTitleDisplayMode(.inline)
                .navigationDestination(for: SettingsPage.self) { page in
                    Group {
                        switch page {
                        case .speech: speechPage
                        case .usage: LibraryUsageSettings()
                        case .files: LibraryFileSettings()
                        case .services: MobileServiceSettings()
                        case .connection: MobileSyncSettings()
                        }
                    }
                    .navigationTitle(page.title).navigationBarTitleDisplayMode(.inline)
                    .navigationBarBackButtonHidden(dirty)
                    .toolbar {
                        if dirty { ToolbarItem(placement: .topBarLeading) { Button("设置", systemImage: "chevron.backward") { requestLeave(sheet: false) } } }
                        ToolbarItem(placement: .confirmationAction) { Button("完成") { requestLeave(sheet: true) }.disabled(busy) }
                    }
                }
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { requestLeave(sheet: true) }.disabled(busy) } }
        }
        .presentationDetents([.large])
        .interactiveDismissDisabled(dirty || busy)
        .background(SettingsDismissAttempt(blocked: dirty || busy) { if !busy { requestLeave(sheet: true) } })
        .confirmationDialog("应用朗读规则的改动？", isPresented: $askToLeave, titleVisibility: .visible) {
            Button("应用") { apply(leaving: true) }
            Button("放弃", role: .destructive) { rules = savedRules; leave() }
            // iOS 27 presents this as a popover and hides role-based cancel
            // actions; retain an explicit, accessible third choice.
            Button("取消") { askToLeave = false }
        }
        .task {
            do { let loaded = try SharedReading.rules(); rules = loaded; savedRules = loaded }
            catch { message = "朗读规则无法读取：" + error.localizedDescription }
        }
    }
    private var speechPage: some View {
        Form {
            LibraryDefaultSpeechSettings()
            Section("朗读规则") {
                if rules != nil {
                    Picker("括号与引用", selection: rule(\.skipMode, fallback: "cite")) {
                        Text("只跳过引用").tag("cite"); Text("跳过所有括号").tag("all"); Text("全部朗读").tag("none")
                    }
                    Toggle("跳过网址与 DOI", isOn: rule(\.skipUrls, fallback: true))
                    Picker("图片与表格", selection: rule(\.figMode, fallback: "note")) {
                        Text("只读提示句").tag("note"); Text("读提示句和表格内容").tag("read"); Text("跳过").tag("skip")
                    }
                    Toggle("跳过文首信息", isOn: rule(\.skipMeta, fallback: true))
                    Toggle("跳过文末信息", isOn: rule(\.skipRefs, fallback: true))
                    Button(busy ? "应用中…" : "应用") { apply(leaving: false) }.disabled(!dirty || busy)
                }
                if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
            }.disabled(busy)
        }
        .readerSettingsSurface()
    }
    private func rule<Value>(_ key: WritableKeyPath<ReadingRules, Value>, fallback: Value) -> Binding<Value> {
        Binding(get: { rules?[keyPath: key] ?? fallback }, set: { rules?[keyPath: key] = $0 })
    }
    private func requestLeave(sheet: Bool) {
        leavingSheet = sheet
        if dirty { askToLeave = true } else { leave() }
    }
    private func leave() { if leavingSheet { dismiss() } else { _ = path.popLast() } }
    private func apply(leaving: Bool) {
        guard let rules else { return }
        busy = true
        Task {
            do {
                try await SpeechConfigurationController.applyRules(rules, speech: speech)
                savedRules = rules; message = "朗读规则已应用"; if leaving { leave() }
            } catch { message = "朗读规则没有应用：" + error.localizedDescription }
            busy = false
        }
    }
}

private struct LibraryDefaultSpeechSettings: View {
    @AppStorage("reader.voice") private var voice = "stella"
    @AppStorage("reader.language") private var language = "all"
    var body: some View {
        Section("新打开的文献") {
            Picker("声音", selection: $voice) {
                ForEach(MobileIntelligence.voices, id: \.id) { v in Text(v.name).tag(v.id) }
            }
            Picker("朗读语言", selection: $language) {
                Text("中英都读").tag("all"); Text("只读中文").tag("zh"); Text("只读英文").tag("en")
            }
        }
    }
}

/// Capture a blocked interactive dismissal without replacing the sheet's system transition.
private struct SettingsDismissAttempt: UIViewControllerRepresentable {
    var blocked: Bool
    var attempted: () -> Void
    final class Controller: UIViewController, UIAdaptivePresentationControllerDelegate {
        var blocked = false
        var attempted: () -> Void = {}
        override func viewDidAppear(_ animated: Bool) { super.viewDidAppear(animated); install() }
        override func didMove(toParent parent: UIViewController?) { super.didMove(toParent: parent); install() }
        func install() {
            var candidate: UIViewController? = self
            while let current = candidate {
                if let presentation = current.presentationController { presentation.delegate = self }
                candidate = current.parent
            }
        }
        func presentationControllerShouldDismiss(_ presentationController: UIPresentationController) -> Bool { !blocked }
        func presentationControllerDidAttemptToDismiss(_ presentationController: UIPresentationController) { attempted() }
    }
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.blocked = blocked; controller.attempted = attempted; controller.install()
    }
}

struct ReaderPriceMath {
    static func number(_ text: String, locale: Locale = .current) -> Double? {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        let normalized = clean.replacingOccurrences(of: locale.decimalSeparator ?? ".", with: ".")
        guard let value = Double(normalized), value.isFinite, value >= 0, value <= 100_000 else { return nil }
        return value
    }
    static func cost(_ amount: Int, per: Double, price: String) -> Double? {
        if amount <= 0 { return 0 }
        return number(price).map { Double(amount) / per * $0 }
    }
}

private struct LibraryUsageSettings: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var configured = APIKeyStore.hasStoredKey()
    @State private var editing = false
    @State private var newKey = ""
    @State private var months: [ReaderUsageMonth] = []
    @State private var providerLabels: [String: String] = [:]
    private var otherProviders: [String] {
        Set((month.providers ?? [:]).compactMap { key, n -> String? in
            guard n > 0, ReaderUsageMonth.providerKind(key) else { return nil }
            return String(key.split(separator: ":")[1])
        }).sorted()
    }
    @State private var which = 0
    @State private var loaded = false
    @State private var prices = ["", "", "", "", "1.5"]
    @State private var message: String?
    @FocusState private var priceFocus: Int?
    private let keys = ["price_in", "price_hit", "price_out", "price_tts", "price_ocr"]
    private let units: [Double] = [1e6, 1e6, 1e6, 1e4, 1e3]
    private var monthKeys: [String] {
        [0, -1].map { offset in
            let date = Calendar.current.date(byAdding: .month, value: offset, to: Date()) ?? Date()
            let parts = Calendar.current.dateComponents([.year, .month], from: date)
            return String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
        }
    }
    private var month: ReaderUsageMonth { months.first { $0.month == monthKeys[which] } ?? .init(month: monthKeys[which]) }
    private var amounts: [Int] { [max(0, month.input - month.cacheHit), month.cacheHit, month.output, month.speech, month.ocrPages ?? 0] }
    private var total: String {
        let costs = amounts.indices.map { ReaderPriceMath.cost(amounts[$0], per: units[$0], price: prices[$0]) }
        return costs.contains(where: { $0 == nil }) ? "—" : money(costs.compactMap { $0 }.reduce(0, +))
    }
    var body: some View {
        Form {
            Section("DeepSeek 密钥") {
                if editing {
                    SecureField("新密钥", text: $newKey).textInputAutocapitalization(.never).autocorrectionDisabled()
                    HStack {
                        Button("保存") { saveKey() }.disabled(newKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        Spacer(); Button("取消", role: .cancel) { editing = false; newKey = "" }
                    }
                } else {
                    LabeledContent(configured ? "••••••••" : "未设置") {
                        Button(configured ? "更换…" : "设置…") { editing = true }
                    }
                }
            }
            Section(MobileSyncLink.engine == nil ? "用量" : "用量 · 含已同步设备") {
                Picker("月份", selection: $which) { Text("本月").tag(0); Text("上月").tag(1) }.pickerStyle(.segmented)
                ForEach(keys.indices, id: \.self) { index in usageRow(index) }
                LabeledContent(otherProviders.isEmpty ? "合计" : "DeepSeek 合计", value: total)
                    .font(.headline).monospacedDigit().foregroundStyle(ReaderPalette.ink)
            }
            ForEach(otherProviders, id: \.self) { provider in
                Section(providerLabels[provider] ?? provider) {
                    let values = month.providers ?? [:]
                    let input = values["llm:\(provider):in"] ?? 0
                    let cached = values["llm:\(provider):hit"] ?? 0
                    let output = values["llm:\(provider):out"] ?? 0
                    let speech = values["tts:\(provider):chars"] ?? 0
                    if input > 0 || output > 0 {
                        LabeledContent("输入", value: "\(max(0,input - cached).formatted()) token")
                        LabeledContent("输入 · 缓存", value: "\(cached.formatted()) token")
                        LabeledContent("输出", value: "\(output.formatted()) token")
                    }
                    if speech > 0 { LabeledContent("语音", value: "\(speech.formatted()) 字") }
                }
            }
            if let message { Section { Text(message).foregroundStyle(.secondary) } }
        }
        .readerSettingsSurface()
        .scrollDismissesKeyboard(.interactively)
        .toolbar { ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("完成") { savePrices(); priceFocus = nil } } }
        .onChange(of: priceFocus) { old, _ in if old != nil { savePrices() } }
        .onDisappear { savePrices() }
        .task {
            prices = keys.map { UserDefaults.standard.string(forKey: "reader." + $0) ?? ($0 == "price_ocr" ? "1.5" : "") }
            loaded = true
            do { months = try MobileSyncUsage.forDisplay(await ReaderUsageStore.shared.snapshot()) }
            catch { message = "用量无法读取：" + error.localizedDescription }
            if months.contains(where: { !($0.providers ?? [:]).isEmpty }),
               let data = try? await MobileIntelligence.call("GET", "providers"),
               let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let entries = info["providers"] as? [[String: Any]] {
                for entry in entries {
                    if let id = entry["id"] as? String, let name = entry["name"] as? String { providerLabels[id] = name }
                }
            }
        }
    }
    private func usageRow(_ index: Int) -> some View {
        let labels = ["输入", "输入 · 缓存", "输出", "语音", "DeepSeek OCR"]
        let unit = index == 4 ? "页" : index == 3 ? "字" : "token"
        let layout = typeSize >= .xxLarge
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(spacing: 8))
        return VStack(alignment: .leading, spacing: 8) {
            LabeledContent(labels[index]) {
                Text("\(amounts[index].formatted()) \(unit)").font(.subheadline).monospacedDigit()
            }
            layout {
                HStack(spacing: 6) {
                    TextField("单价", text: $prices[index]).keyboardType(.decimalPad).focused($priceFocus, equals: index)
                        .accessibilityLabel(labels[index] + "单价")
                        .textFieldStyle(.roundedBorder).monospacedDigit().frame(minWidth: 64)
                    Text(index == 4 ? "元／千页" : index == 3 ? "元／万字" : "元／百万")
                        .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Text(ReaderPriceMath.cost(amounts[index], per: units[index], price: prices[index]).map(money) ?? "—")
                    .font(.subheadline.weight(.medium)).monospacedDigit()
                    .layoutPriority(1)
            }
        }
    }
    private func money(_ value: Double) -> String { String(format: "%.2f 元", value) }
    private func savePrices() {
        guard loaded else { return }
        guard !prices.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && ReaderPriceMath.number($0) == nil }) else {
            message = "单价须为数字"; return
        }
        for i in keys.indices { UserDefaults.standard.set(prices[i], forKey: "reader." + keys[i]) }
    }
    private func saveKey() {
        do {
            try APIKeyStore.save(newKey.trimmingCharacters(in: .whitespacesAndNewlines))
            Task { if let core = try? await MobileIntelligence.kernel() { core.app.mobileCredentialsChanged() } }
            configured = true; editing = false; newKey = ""; message = "密钥已保存"
        } catch { message = "密钥没有保存：" + error.localizedDescription }
    }
}

private struct LibraryFileSettings: View {
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var speech: SpeechPlayer
    @State private var choosingFolder = false
    @State private var clear = false
    @State private var archive = false
    @State private var busy = false
    @State private var unused: (count: Int, bytes: Int64) = (0, 0)
    @State private var message: String?
    @State private var sharedURL: URL?
    private var sharePresented: Binding<Bool> { Binding(get: { sharedURL != nil }, set: { if !$0 { sharedURL = nil } }) }
    var body: some View {
        Form {
            Section("书库文件夹") {
                if let url = library.libraryURL { Text(url.lastPathComponent).textSelection(.enabled) }
                Button("更换书库文件夹…") { choosingFolder = true }
            }
            Section("下载副本") {
                VStack(alignment: .leading, spacing: 10) {
                    LabeledContent("已占用") {
                        Text(bytes(library.cacheUsageBytes)).font(.headline).monospacedDigit()
                            .foregroundStyle(ReaderPalette.ink)
                    }
                    if library.cacheLimitBytes > 0, library.cacheLimitBytes != .max {
                        let fraction = Double(library.cacheUsageBytes) / Double(library.cacheLimitBytes)
                        ProgressView(value: min(max(fraction, 0), 1))
                            .tint(fraction > 1 ? ReaderPalette.ochre : ReaderPalette.ink)
                            .accessibilityLabel("下载副本占上限比例")
                            .accessibilityValue(fraction.formatted(.percent.precision(.fractionLength(0))))
                    }
                }.padding(.vertical, 4)
                Picker("上限", selection: $library.cacheLimitBytes) {
                    ForEach([Int64(1), 2, 5, 10], id: \.self) { size in Text("\(size) GB").tag(size * 1_073_741_824) }
                    Text("不限").tag(Int64.max)
                }
                Button("清理下载副本…", role: .destructive) { clear = true }.disabled(busy)
            }
            Section("朗读音频") {
                LabeledContent("未使用的音频", value: unused.count == 0 ? "没有" : "\(unused.count) 段 · \(bytes(unused.bytes))")
                Button("封存未使用的音频…") { archive = true }.disabled(busy || unused.count == 0)
            }
            Section {
                Button("导出全部笔记…") {
                    busy = true
                    Task {
                        do { sharedURL = try await ReaderWorkspace.shared.exportAllNotes() }
                        catch { message = "笔记没有导出：" + error.localizedDescription }
                        busy = false
                    }
                }.disabled(busy)
            }
            if let message { Section { Text(message).foregroundStyle(.secondary) } }
            if busy { ProgressView() }
        }
        .readerSettingsSurface()
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { Task { do { try await library.selectLibrary(url); await refresh() } catch { message = error.localizedDescription } } }
            else if case .failure(let error) = result { message = error.localizedDescription }
        }
        .confirmationDialog("清理下载副本？", isPresented: $clear, titleVisibility: .visible) {
            Button("清理下载副本", role: .destructive) {
                busy = true
                Task {
                    do { let released = try await library.clearDownloadCache(); message = "已清理 " + bytes(released); await refresh() }
                    catch { message = "下载副本没有清理：" + error.localizedDescription }
                    busy = false
                }
            }
        } message: { Text("保留本机原件、未同步阅读稿、正在使用的文献和无法重新取得的副本。") }
        .confirmationDialog("封存未使用的音频？", isPresented: $archive, titleVisibility: .visible) {
            Button("封存") {
                busy = true
                Task {
                    do { let result = try await speech.archiveUnusedAudio(); message = "已封存 \(result.count) 份音频，\(bytes(result.bytes))"; await refresh() }
                    catch { message = "音频没有封存：" + error.localizedDescription }
                    busy = false
                }
            }
        } message: { Text("移入本机封存文件夹后，音频仍占用设备空间。正在使用和最近播放的音频会保留在原处。") }
        .sheet(isPresented: sharePresented) { if let sharedURL { ReaderShareSheet(url: sharedURL) } }
        .task { await refresh() }
    }
    private func bytes(_ value: Int64) -> String { ByteCountFormatter.string(fromByteCount: value, countStyle: .file) }
    private func refresh() async {
        await library.refreshCacheInfo()
        do { unused = try await speech.unusedAudioStats() }
        catch { message = "音频用量无法读取：" + error.localizedDescription }
        if let error = library.error { message = error }
    }
}
