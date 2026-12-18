import SwiftUI

// 朗读语音服务（G3）：声音目录（现用一家的声音表、各家的规格与密钥状态）与设置页的「朗读语音服务」一节。
// 接口见内核 SpeechProviders.swift；界面的做法与文字见 _设计_20261215_G3语音服务可换/界面对接说明.md
struct SpeechVoice: Decodable, Identifiable, Hashable { let id: String; let name: String }
struct SpeechState: Decodable { let state: String; let text: String? }
struct SpeechProvider: Decodable, Identifiable {
    struct Audio: Decodable { let files: Int; let seconds: Double }
    let id: String; let name: String; let base: String
    let builtin: Bool; let active: Bool; let configured: Bool
    let path: String; let model: String; let response_format: String; let sample_rate: Int
    let voices: [SpeechVoice]; let default_voice: String       // 这里的声音是裸代号，不带 plus:
    let price: Double?; let audio: Audio?
    func voiceName(_ id: String) -> String {
        let bare = id.hasPrefix("plus:") ? String(id.dropFirst(5)) : id
        return voices.first { $0.id == bare }?.name ?? bare
    }
}
// GET speech-providers 与三条改动接口都回这一份；voices、default_voice 是现用一家的，写法是文献里存的 plus:<代号>
struct SpeechOut: Decodable {
    let active: String; let providers: [SpeechProvider]
    let voices: [SpeechVoice]; let default_voice: String
    let state: SpeechState?
    let changed_docs: Int?
}
struct SpeechPreview: Decodable { let docs: Int; let kept_audio: SpeechProvider.Audio?; let new_default_voice: String }

// 声音目录：主窗口与设置窗口共用一份。三处声音选单、估价、用量、两节服务商设置都从这里取
@MainActor
final class SpeechCatalog: ObservableObject {
    static let shared = SpeechCatalog()
    @Published private(set) var data: SpeechOut?
    @Published private(set) var all: [ProviderInfo] = []           // 全部服务商（含只做聊天的）：代号查重、哪些还能聊天
    @Published private(set) var masked: [String: String] = [:]     // 各家遮住的密钥
    @Published private(set) var tests: [String: SpeechState] = [:] // 本次运行中各家最近一次测试连接之后的状态
    @Published private(set) var rekeyed: [String: Bool] = [:]      // 本次运行中换过密钥、还没测试成功的：真＝更换，假＝第一次填。内核不会因为换密钥回到「尚未验证」
    @Published private(set) var version = 0                        // 内容每更新一次加一
    @Published private(set) var tidied = 0                         // 每次切换或整理成功加一：各处据此重问语音备好多少
    private var seq = 0
    private var started = false

    var providers: [SpeechProvider] { data?.providers ?? [] }
    var current: SpeechProvider? { providers.first { $0.active } }
    var builtin: SpeechProvider? { providers.first { $0.builtin } }
    var voices: [SpeechVoice] { data?.voices ?? [] }
    var defaultVoice: String { data?.default_voice ?? "" }
    // 选单里列的声音：现用一家的声音表；当前值不在表里时补上它自己（只显示冒号后的声音标识）
    func choices(_ value: String) -> [SpeechVoice] {
        voices + (value.isEmpty || voices.contains { $0.id == value } ? [] : [SpeechVoice(id: value, name: value.split(separator: ":", maxSplits: 1).last.map(String.init) ?? value)])
    }

    // ----- 读 -----
    func begin() {
        guard !started else { return }
        started = true
        Task { await Engine.shared.waitReady(); await reload() }
        Task { for await _ in NotificationCenter.default.notifications(named: Engine.booted) { await reload() } }
    }
    // 读不到时保留上一次的内容；读的途中设置改过的，这一次读到的不算
    func reload() async {
        seq += 1
        let mine = seq
        async let s = try? API.get(SpeechOut.self, "speech-providers")
        async let p = try? API.get(ProvidersOut.self, "providers")
        let (speech, models) = await (s, p)
        guard mine == seq else { return }
        if let models { all = models.providers }
        if let speech { take(speech) } else if models != nil { version += 1 }
        await loadKeys()
    }
    // 改动接口的回应就是新的内容；「模型服务商」那一份另读一次
    func apply(_ out: SpeechOut) async {
        seq += 1
        let mine = seq
        take(out)
        if let p = try? await API.get(ProvidersOut.self, "providers"), mine == seq { all = p.providers; version += 1 }
        await loadKeys()
    }
    private func take(_ out: SpeechOut) {
        data = out; version += 1
        if let p = Player.shared, !p.on, p.voice.isEmpty || p.voice.hasPrefix("plus:") && !out.voices.contains(where: { $0.id == p.voice }) { p.voice = out.default_voice }
    }
    private func loadKeys() async {
        for id in Set(all.filter(\.configured).map(\.id) + providers.filter(\.configured).map(\.id)) where masked[id] == nil {
            if let k = try? await API.post(ProviderSettings.KeyInfo.self, "keys", body: ["provider": id]), let m = k.masked, !m.isEmpty { masked[id] = m }
        }
    }

    // ----- 密钥与测试连接 -----
    func setKey(_ id: String, _ key: String) async throws {
        let had = providers.first { $0.id == id }?.configured ?? all.first { $0.id == id }?.configured ?? false
        let r = try await API.post(ProviderSettings.KeyInfo.self, "keys", body: ["provider": id, "key": key])
        masked[id] = r.masked.flatMap { $0.isEmpty ? nil : $0 }
        rekeyed[id] = had; tests[id] = nil
        await reload()
    }
    private struct TestOut: Decodable { let ok: Bool; let seconds: Double?; let error: String?; let kind: String?; let source: SpeechState? }
    // 合成一句话（计费）。回要显示的文字
    func test(_ id: String) async -> String {
        do {
            let r = try await API.post(TestOut.self, "machines/cloud/test", body: ["provider": id])
            tests[id] = r.source
            if r.ok { rekeyed[id] = nil }
            await reload()
            if r.ok { return "连接正常，用时 \(String(format: "%.1f", r.seconds ?? 0)) 秒" }
            let why = ["auth": "密钥无效或未设置", "quota": "额度已用完", "network": "无法连接语音服务商"][r.kind ?? ""]
                ?? "语音服务商拒绝了请求，或返回的不是可用的音频，请检查接口路径、语音模型和音频格式"
            return "测试连接失败：\(why)" + (r.error.flatMap { $0.isEmpty ? nil : "\n" + $0 } ?? "")
        } catch { return error.localizedDescription }
    }
    // 一行的状态。现用一家看内核现算的；别家内核不给，看本次运行中测试的结果
    func status(_ p: SpeechProvider) -> String {
        let st = p.active ? data?.state : p.configured ? tests[p.id] : nil
        if !p.active && !p.configured { return "密钥未设置" }
        if let replaced = rekeyed[p.id], st == nil || ["online", "unverified"].contains(st!.state) { return replaced ? "密钥已更换，尚未验证" : "密钥已设置，尚未验证" }
        guard let st else { return "密钥已设置" }
        let text = st.text ?? ""
        switch st.state {
        case "unconfigured": return "密钥未设置"
        case "unverified": return "密钥已设置，尚未验证"
        case "online": return "曾连接成功"
        case "attention": return text.hasSuffix("密钥无效") ? "密钥无效" : text.hasSuffix("额度用完") ? "额度已用完" : text
        case "waiting": return "正在等待「\(p.name)」连接"
        default: return text
        }
    }

    // ----- 改 -----
    func preview(_ id: String) async throws -> SpeechPreview { try await API.post(SpeechPreview.self, "speech-providers/active/preview", body: ["provider": id]) }
    // 改用这一家；对现用一家再送一次就是把声音对不上的文献改成默认声音
    func activate(_ id: String) async throws -> Int {
        let switching = data?.active != id
        let running = Jobs.shared?.runningAudio.map(\.id) ?? []
        let out = try await API.send(SpeechOut.self, "PUT", "speech-providers/active", body: ["provider": id])
        if switching { await Jobs.shared?.cancelQueuedAudio(except: running) }
        await apply(out)
        if switching || (out.changed_docs ?? 0) > 0 { await tidy() }
        return out.changed_docs ?? 0
    }
    func save(_ id: String, _ body: [String: Any], tidy needed: Bool) async throws {
        let out = try await API.send(SpeechOut.self, "PUT", "speech-providers/\(id)", body: body)
        await apply(out)
        if needed { await tidy() }
    }
    func remove(_ id: String) async throws {
        let switching = data?.active == id
        let running = Jobs.shared?.runningAudio.map(\.id) ?? []
        let out = try await API.send(SpeechOut.self, "DELETE", "speech-providers/\(id)")
        forget(id)
        if switching { await Jobs.shared?.cancelQueuedAudio(except: running) }
        await apply(out)
        if switching { await tidy() }
    }
    func forget(_ id: String) { tests[id] = nil; rekeyed[id] = nil; masked[id] = nil }
    // 内核不推事件：换了一家或整理之后，语音备好多少、正在播的片段都指着旧的，由界面重问
    func tidy() async {
        Store.shared?.audioReady = [:]
        tidied += 1
        await Player.shared?.resync()
    }

    // ----- 文字 -----
    static func reason(_ e: Error) -> String {
        let t = e.localizedDescription, head = "语音服务的设置没有改成："
        return t.hasPrefix(head) ? String(t.dropFirst(head.count)) : t
    }
    static func duration(_ seconds: Double) -> String {
        let s = max(1, Int(seconds.rounded()))
        if s < 60 { return "\(s) 秒" }
        if s < 3600 { return "\(s / 60) 分钟" }
        return "\(s / 3600) 小时" + (s % 3600 / 60 > 0 ? " \(s % 3600 / 60) 分钟" : "")
    }
    static func length(_ a: SpeechProvider.Audio) -> String { "\(a.files) 段语音（共 \(duration(a.seconds))）" }
    // 换掉现用一家时，正在生成与排着的朗读语音会怎样。after：确认框里的动作（切换后／删除后）
    static func jobLines(after: String = "切换后") -> [String] {
        guard let j = Jobs.shared else { return [] }
        var out: [String] = []
        let n = j.queuedAudioCount
        if n > 0 { out.append("排队中的 \(n) 篇朗读语音将取消，\(after)可重新生成。") }
        for b in j.runningAudio { out.append("正在生成的朗读语音将中止：\(b.title ?? "")") }
        return out
    }
    // 删掉现用一家：朗读改回内置的一家
    func fallbackLines() async throws -> [String] {
        await Jobs.shared?.refresh()
        let v = try await preview(builtin?.id ?? "deepseek"), name = builtin?.name ?? "DeepSeek"
        var out = ["朗读语音服务将改回「\(name)」" + (v.docs > 0 ? "，\(v.docs) 篇文献的朗读声音将改为「\(builtin?.voiceName(v.new_default_voice) ?? v.new_default_voice)」。" : "。")]
        if builtin?.configured == false { out.append("「\(name)」尚未设置密钥，删除后暂时无法合成语音。") }
        return out + Self.jobLines(after: "删除后")
    }
    // 播放时等不到音频：先重读一次此刻的状态，再说明原因。brief 是播放条窄时用的短说法（只说原因，不说去哪里改）
    func waitText() async -> (text: String, brief: String?) {
        await reload()
        guard let p = current, let st = data?.state else { return ("语音尚未合成，请检查网络", "语音尚未合成") }
        let text = st.text ?? ""
        switch st.state {
        case "unconfigured": return ("尚未设置「\(p.name)」的密钥，请在「设置 › 朗读」中设置", "尚未设置「\(p.name)」的密钥")
        case "attention":
            if text.hasSuffix("密钥无效") { return ("「\(p.name)」的密钥无效，请在「设置 › 朗读」中更换", "「\(p.name)」的密钥无效") }
            return (text.hasSuffix("额度用完") ? "「\(p.name)」的额度已用完" : text, nil)
        case "waiting": return ("正在等待「\(p.name)」连接", nil)
        case "blocked": return (text, nil)
        default: return ("语音尚未合成，请检查网络", "语音尚未合成")
        }
    }
    // 内核对「文献的声音不在现用一家的声音表里」没有专门的标记，只能认这两句
    static func isForeignVoice(_ reason: String) -> Bool { reason == "这篇还没有设定朗读声音" || reason.hasPrefix("不认得的声音：plus:") }
    // 真的是对不上时换成说得清的一句；不是就回 nil，照原来的文字
    func foreignText(_ reason: String, count n: Int) async -> String? {
        guard Self.isForeignVoice(reason) else { return nil }
        if data == nil { await reload() }
        guard let p = current, let v = try? await preview(p.id), v.docs > 0 else { return nil }
        return "\(n) 篇文献的声音不在「\(p.name)」的声音表内，请在「设置 › 朗读」中改用默认声音"
    }
}

// 确认框要说的话
struct SpeechConfirm { let title: String; let message: String; let button: String; var destructive = false; let act: () -> Void }
extension View {
    func speechConfirm(_ c: Binding<SpeechConfirm?>) -> some View {
        confirmationDialog(c.wrappedValue?.title ?? "", isPresented: Binding(get: { c.wrappedValue != nil }, set: { if !$0 { c.wrappedValue = nil } }), titleVisibility: .visible, presenting: c.wrappedValue) { a in
            Button(a.button, role: a.destructive ? .destructive : nil) { a.act() }
            Button("取消", role: .cancel) {}
        } message: { Text($0.message) }
    }
}

// 设置 › 朗读 › 朗读语音服务
struct SpeechProviderSettings: View {
    struct KeyTarget: Identifiable { let id: String; let name: String }
    @ObservedObject private var catalog = SpeechCatalog.shared
    @State private var draft: SpeechDraft?
    @State private var keyFor: KeyTarget?
    @State private var confirm: SpeechConfirm?
    @State private var message: String?
    @State private var testing = Set<String>()
    @State private var busy = false             // 正在切换、删除或修复
    @State private var mismatched = 0           // 有几篇文献的声音不在现用一家的声音表里

    var body: some View {
        Section {
            ForEach(catalog.providers) { row($0) }
            Button { draft = SpeechDraft() } label: { Label("新增语音服务商…", systemImage: "plus") }.buttonStyle(.borderless)
        } header: { Text("语音服务商") } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("测试连接会合成一句话，按服务商价格计费。")
                if let m = message { Text(m).textSelection(.enabled) }
            }.fixedSize(horizontal: false, vertical: true)
        }
        .task { await catalog.reload() }
        .task(id: catalog.version) { if let p = catalog.current { mismatched = (try? await catalog.preview(p.id))?.docs ?? 0 } }
        .sheet(item: $draft) { SpeechEditor(draft: $0) { message = nil } }
        .sheet(item: $keyFor) { k in ProviderKeySheet(id: k.id, name: k.name) { message = "密钥已保存，请测试连接以确认可用。" } }
        .speechConfirm($confirm)
    }

    func row(_ p: SpeechProvider) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Button { if !p.active { askSwitch(p) } } label: {
                Image(systemName: p.active ? "largecircle.fill.circle" : "circle").foregroundStyle(p.active ? LibraryStyle.accent : Color.secondary)
            }
            .buttonStyle(.plain).disabled(busy)
            .accessibilityLabel(p.name).accessibilityAddTraits(p.active ? .isSelected : [])
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(p.name).fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
                    ProviderDetails(name: p.name, address: p.base,
                                    model: p.builtin ? "与 \(p.name) 的模型服务共用密钥" : p.model,
                                    keyMask: p.configured ? catalog.masked[p.id] : nil)
                    Spacer(minLength: 4)
                    HStack(spacing: 8) {
                        Button(p.configured ? "更换密钥…" : "设置密钥…") { keyFor = KeyTarget(id: p.id, name: p.name) }
                            .help(p.builtin ? "与 \(p.name) 的模型服务共用密钥" : "设置 \(p.name) 的密钥")
                        Button(testing.contains(p.id) ? "测试中…" : "测试连接") { test(p) }.disabled(testing.contains(p.id))
                            .help("测试会合成一句话，按该服务商的价格计费。")
                        if !p.builtin {
                            Menu {
                                Button("编辑服务商…") { draft = SpeechDraft(p) }
                                Button("删除服务商…", role: .destructive) { askRemove(p) }
                            } label: { Label("管理 \(p.name)", systemImage: "ellipsis.circle") }
                            .menuStyle(.borderlessButton).menuIndicator(.hidden).labelStyle(.iconOnly).fixedSize()
                            .help("管理 \(p.name)")
                        }
                    }.disabled(busy)
                }
                HStack {
                    Text("\(p.voices.count) 个声音 · \(catalog.status(p))")
                    if p.builtin {
                        Spacer()
                        Text("与模型服务共用密钥")
                    }
                }.font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if p.active, mismatched > 0 {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("有 \(mismatched) 篇文献的声音不在「\(p.name)」的声音表内").font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                        Button("改用默认声音") { repair(p) }.controlSize(.small).disabled(busy)
                    }.padding(.top, 3)
                }
            }
        }
    }

    func test(_ p: SpeechProvider) {
        testing.insert(p.id); message = nil
        Task { let t = await catalog.test(p.id); message = t; testing.remove(p.id) }
    }
    func askSwitch(_ p: SpeechProvider) {
        message = nil; busy = true
        Task {
            defer { busy = false }
            await Jobs.shared?.refresh()
            do {
                let v = try await catalog.preview(p.id), old = catalog.current?.name ?? ""
                var parts: [String] = []
                if v.docs > 0 { parts.append("\(v.docs) 篇文献的朗读声音将改为「\(p.voiceName(v.new_default_voice))」。") }
                if let a = v.kept_audio, a.files > 0 { parts.append("「\(old)」已生成的 \(SpeechCatalog.length(a))将保留，切换回来后可继续使用。") }
                parts.append("此后的语音由「\(p.name)」合成，按该服务商的价格计费。")
                if !p.configured { parts.append("「\(p.name)」尚未设置密钥，切换后暂时无法合成语音。") }
                parts += SpeechCatalog.jobLines()
                confirm = SpeechConfirm(title: "将朗读语音服务切换为「\(p.name)」？", message: parts.joined(separator: "\n"), button: "切换") { activate(p) }
            } catch { message = "朗读语音服务切换失败：\(SpeechCatalog.reason(error))" }
        }
    }
    func activate(_ p: SpeechProvider) {
        busy = true
        Task {
            do {
                let n = try await catalog.activate(p.id)
                message = "已切换至「\(p.name)」" + (n > 0 ? "，\(n) 篇文献的朗读声音已改为「\(p.voiceName(p.default_voice))」。" : "。")
            } catch { message = "朗读语音服务切换失败：\(SpeechCatalog.reason(error))" }
            busy = false
        }
    }
    func repair(_ p: SpeechProvider) {
        busy = true; message = nil
        Task {
            do { let n = try await catalog.activate(p.id); if n > 0 { message = "\(n) 篇文献的朗读声音已改为「\(p.voiceName(p.default_voice))」。" } }
            catch { message = "声音更换失败：\(SpeechCatalog.reason(error))" }
            busy = false
        }
    }
    func askRemove(_ p: SpeechProvider) {
        message = nil; busy = true
        Task {
            defer { busy = false }
            do {
                var parts = p.active ? try await catalog.fallbackLines() : []
                parts.insert("已生成的语音文件不会删除，将列为未使用的音频。", at: min(1, parts.count))
                if catalog.all.first(where: { $0.id == p.id })?.chat == true { parts.append("仅删除其语音设置，「\(p.name)」仍保留在「模型服务商」中。") }
                confirm = SpeechConfirm(title: "删除语音服务商「\(p.name)」？", message: parts.joined(separator: "\n"), button: "删除", destructive: true) { remove(p) }
            } catch { message = "语音服务商删除失败：\(SpeechCatalog.reason(error))" }
        }
    }
    func remove(_ p: SpeechProvider) {
        busy = true
        Task {
            do { try await catalog.remove(p.id) } catch { message = "语音服务商删除失败：\(SpeechCatalog.reason(error))" }
            busy = false
        }
    }
}

// 新增或编辑一家语音服务商。内核每次整份重写语音规格，所以保存时送全部字段
struct SpeechDraft: Identifiable {
    struct Voice: Identifiable { let id = UUID(); var code = "", name = "" }
    let id = UUID()
    var old: SpeechProvider?                    // 编辑的那一家原来的值；新增时没有
    var code = "", name = "", base = "", path = "", model = ""
    var voices = [Voice()]
    var chosen: UUID?                           // 默认声音是哪一行
    var format = "pcm", rate = "24000", price = ""
    init() { chosen = voices[0].id }
    init(_ p: SpeechProvider) {
        old = p; code = p.id; name = p.name; base = p.base; path = p.path; model = p.model
        voices = p.voices.map { Voice(code: $0.id, name: $0.name == $0.id ? "" : $0.name) }
        chosen = voices.first { $0.code == p.default_voice }?.id
        format = p.response_format; rate = String(p.sample_rate); price = p.price.map { String(format: "%.10g", $0) } ?? ""
    }
}
struct SpeechEditor: View {
    @State var draft: SpeechDraft
    var done: () -> Void
    @ObservedObject private var catalog = SpeechCatalog.shared
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    @State private var busy = false
    @State private var confirm: SpeechConfirm?

    var address: String {
        var b = trim(draft.base); while b.hasSuffix("/") { b.removeLast() }
        return b + (trim(draft.path).isEmpty ? "/audio/speech" : trim(draft.path))
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(draft.old == nil ? "新增语音服务商" : "编辑语音服务商").font(.headline).padding([.top, .horizontal], 20)
            Form {
                Section {
                    if draft.old == nil {
                        TextField("代号", text: $draft.code, prompt: Text("例如 openai"))
                        note("仅限小写字母、数字、连字符和下划线。保存后无法更改。")
                    }
                    TextField("名称", text: $draft.name, prompt: Text("显示在界面上的名称"))
                    TextField("接口地址", text: $draft.base, prompt: Text("https://…/v1"))
                    TextField("接口路径", text: $draft.path, prompt: Text("/audio/speech"))
                    note("请使用 OpenAI 兼容接口。请求将发送至 \(address)")
                    TextField("语音模型", text: $draft.model, prompt: Text("模型的标识"))
                }
                Section("声音") {
                    HStack(spacing: 8) {
                        Text("服务商声音标识").frame(maxWidth: .infinity, alignment: .leading)
                        Text("显示名称（可留空）").frame(maxWidth: .infinity, alignment: .leading)
                        Color.clear.frame(width: 16, height: 1)
                    }.font(.caption).foregroundStyle(.secondary)
                    ForEach($draft.voices) { $v in
                        HStack(spacing: 8) {
                            TextField("声音标识", text: $v.code, prompt: Text("声音标识")).labelsHidden().textFieldStyle(.roundedBorder)
                            TextField("显示名称", text: $v.name, prompt: Text("显示名称")).labelsHidden().textFieldStyle(.roundedBorder)
                            Button { drop(v.id) } label: { Image(systemName: "minus.circle") }.buttonStyle(.plain).foregroundStyle(.secondary)
                                .frame(width: 16).disabled(draft.voices.count <= 1).help("删除这个声音").accessibilityLabel("删除这个声音")
                        }
                    }
                    Button("添加声音") { let v = SpeechDraft.Voice(); draft.voices.append(v); if draft.chosen == nil { draft.chosen = v.id } }
                    Picker("默认声音", selection: $draft.chosen) {
                        ForEach(draft.voices.filter { !trim($0.code).isEmpty || $0.id == draft.chosen }) { v in
                            Text(trim(v.name).isEmpty ? trim(v.code) : trim(v.name)).tag(Optional(v.id))
                        }
                    }
                }
                Section {
                    Picker("音频格式", selection: $draft.format) { Text("PCM（原始音频）").tag("pcm"); Text("WAV").tag("wav") }
                    if draft.format == "pcm" {
                        TextField("采样率", text: $draft.rate, prompt: Text("24000"))
                        note("须与服务商返回的 PCM 采样率一致，否则语速与音调会失真。")
                    }
                    TextField("单价（元／万字）", text: $draft.price, prompt: Text("仅用于估算，可留空"))
                }
            }.formStyle(.grouped)
            if let e = error { Text(e).font(.caption).foregroundStyle(.red).padding(.horizontal, 20).padding(.top, 8).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") { check() }.keyboardShortcut(.defaultAction).disabled(busy || (draft.old == nil && trim(draft.code).isEmpty))
            }.padding(20)
        }
        .frame(width: 500, height: 500)
        .speechConfirm($confirm)
    }
    func note(_ s: String) -> some View { Text(s).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
    func trim(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
    func drop(_ id: UUID) {
        draft.voices.removeAll { $0.id == id }
        if draft.chosen == id { draft.chosen = draft.voices.first?.id }
    }

    // 界面先查内核文字不宜直接给用户看的几项，其余由内核查；改的是现用一家而会影响已有语音或文献时先确认
    func check() {
        error = nil
        let code = trim(draft.code)
        if draft.old == nil, catalog.all.contains(where: { $0.id == code }) || catalog.providers.contains(where: { $0.id == code }) { error = "这个代号已被其他服务商使用。"; return }
        let rows = draft.voices.map { (row: $0.id, id: trim($0.code), name: trim($0.name)) }.filter { !$0.id.isEmpty || !$0.name.isEmpty }
        if rows.isEmpty { error = "请至少填写一个声音。"; return }
        if rows.count > 40 { error = "声音最多 40 个。"; return }
        if rows.contains(where: { $0.id.range(of: "^[A-Za-z0-9_.-]+$", options: .regularExpression) == nil }) { error = "声音标识只能包含字母、数字、下划线、句点和连字符。"; return }
        if Set(rows.map(\.id)).count < rows.count { error = "声音标识不能重复。"; return }
        let typed = Int(trim(draft.rate)).flatMap { (8000...48000).contains($0) ? $0 : nil }
        if draft.format == "pcm", typed == nil { error = "采样率须为 8000 至 48000 之间的整数。"; return }
        let rate = typed ?? 24000, first = rows.first { $0.row == draft.chosen } ?? rows[0], model = trim(draft.model)
        var body: [String: Any] = ["name": trim(draft.name), "base": trim(draft.base), "model": model, "default_voice": first.id,
                                   "voices": rows.map { ["id": $0.id, "name": $0.name] }, "response_format": draft.format, "sample_rate": rate]
        if !trim(draft.path).isEmpty { body["path"] = trim(draft.path) }
        if !trim(draft.price).isEmpty { body["price"] = Double(trim(draft.price)).flatMap { $0.isFinite ? $0 as Any : nil } ?? trim(draft.price) }      // 不是数字的照原样送，由内核说明

        // 是不是现用一家以此刻的目录为准
        guard let old = draft.old, let now = catalog.current, now.id == old.id else { save(code, body, tidy: false); return }
        func mark(_ model: String, _ format: String, _ rate: Int) -> String { model + (format == "pcm" && rate != 24000 ? "@\(rate)" : "") }
        let redo = mark(model, draft.format, rate) != mark(now.model, now.response_format, now.sample_rate)
        let ids = Set(rows.map(\.id)), gone = now.voices.filter { !ids.contains($0.id) }
        let tidy = redo || !gone.isEmpty || ids.count != now.voices.count || first.id != now.default_voice
        guard tidy else { save(code, body, tidy: false); return }
        busy = true
        Task {
            await Jobs.shared?.refresh()
            busy = false
            var parts: [String] = []
            if redo, let a = now.audio, a.files > 0 { parts.append("保存后，「\(now.name)」已生成的 \(SpeechCatalog.length(a))将不再使用，朗读时需重新合成并计费。改回原来的设置可恢复使用。") }
            for v in gone { parts.append("使用声音「\(v.name)」的文献将改用默认声音「\(first.name.isEmpty ? first.id : first.name)」。") }
            if Jobs.shared?.runningAudio.isEmpty == false || Player.shared?.state == .preparing { parts.append("正在进行的语音合成将中止。") }
            if parts.isEmpty { save(code, body, tidy: true) }
            else { confirm = SpeechConfirm(title: "保存对「\(now.name)」的修改？", message: parts.joined(separator: "\n"), button: "保存") { save(code, body, tidy: true) } }
        }
    }
    func save(_ code: String, _ body: [String: Any], tidy: Bool) {
        busy = true
        Task {
            do { try await catalog.save(code, body, tidy: tidy); done(); dismiss() }
            catch {
                if case APIError.http(let status, _) = error, status >= 500 { self.error = "语音服务商保存失败：\(SpeechCatalog.reason(error))" }
                else { self.error = error.localizedDescription }
            }
            busy = false
        }
    }
}
