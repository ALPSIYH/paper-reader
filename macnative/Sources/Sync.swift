import SwiftUI
import AppKit
import ReaderCore

// 两端同步（G8a）的界面一侧：设置里的「同步」页；什么时候请内核马上读一轮、马上写出；读入之后让各处重读。
// 同步本身全在内核（swiftcore/ReaderCore 的 Sync*.swift），界面只调 sync/* 接口、显示状态。接口与回应的写法见内核 README 的同步一节。
// 页面上的话由界面按状态自己组织，不直接显示内核的提示句：那些是给开发看的，带着内部用语。

struct SyncStatus: Decodable, Equatable {
    struct Can: Decodable, Equatable { let allowed: Bool; let missing: [String]; let needs_folder: Bool; let folder: String? }
    struct Job: Decodable, Equatable { let kind: String; let step: Int; let steps: Int; let items: Int }
    struct Failure: Decodable, Equatable { let message: String; let at: Int64 }
    struct Downloading: Decodable, Equatable {
        struct Device: Decodable, Equatable { let d: String; let name: String; let files: Int; let stale: Int }
        let files: Int; let stale: Int; let own: Int; let devices: [Device]
    }
    struct Device: Decodable, Equatable, Identifiable {
        let d: String; let name: String; let kind: String?; let wrote: Int64?; let ahead_minutes: Int64?; let me: Bool
        var id: String { d }
    }
    struct Rechecked: Decodable, Equatable { let result: String; let records: Int?; let rows: Int?; let restored: Int?; let at: Int64 }
    struct Counts: Decodable, Equatable {
        let dirty: Int; let waiting_rows: Int; let pending: Int; let held: Int; let lost: Int; let bad: Int; let newer: Int; let unmatched: Int; let elsewhere: Int
    }
    let state: String
    let products_enabled: Bool?
    let products_stats: [String: Int]?
    let audio_enabled: Bool?
    let audio_stats: [String: Int]?
    let enabled: Bool
    let can_enable: Can
    let job: Job?
    let error: Failure?
    let folder_state: String?
    let downloading: Downloading?
    let folder: String?
    let icloud: Bool?
    let last_write: Int64?
    let last_read: Int64?
    let recheck: String?
    let rechecked: Rechecked?
    let devices: [Device]?
    let counts: Counts?
}

/// 一次读入落下了哪些东西（事件流里的 sync 事件）：本机的文档编号、清单编号、批注换过的文献标识、值变了的偏好
struct SyncLanding {
    let docs: Set<String>, lists: Set<String>, marks: Set<String>, prefs: Set<String>
    /// 这一篇（文档编号或书库编号）有没有被改到。书库文献的批注按书库编号记，文档编号对不上时还要看它
    func touches(doc: String?, paper: String?) -> Bool {
        if let doc, docs.contains(doc) { return true }
        if let paper { return marks.contains("paper:" + paper.precomposedStringWithCanonicalMapping) }
        return false
    }
}

@MainActor
final class SyncCenter: ObservableObject {
    static let shared = SyncCenter()
    static let landed = Notification.Name("readerSyncLanded")
    @Published private(set) var status: SyncStatus? {
        didSet {
            lastRead = .now
            if readFailed { readFailed = false }
            revision &+= 1
        }
    }
    @Published private(set) var readFailed = false
    private(set) var lastRead: Date?
    private var revision: UInt64 = 0
    @Published var failure: String?          // 页面上最近一次操作没做成的原因
    @Published var working = false          // 页面上的一个操作正在等回应

    /// 开着且没有停下等用户选：只有这时才发「马上读」「马上写」，其余状态内核会回错误，也不该打扰它
    var active: Bool { status?.state == "on" && status?.recheck != "ask" }

    func refresh() async {
        // A completed user action may already have supplied a more recent status.
        let prior = revision
        let update = try? await API.get(SyncStatus.self, "sync/status")
        guard !Task.isCancelled, revision == prior else { return }
        if let update { status = update }
        else if !readFailed { readFailed = true }
        watchJob()
    }

    /// 页面上的操作。回应就是新的状态；没做成时留下原因，再读一次状态（可能是状态已在后台变了）
    @discardableResult
    func act(_ path: String, _ body: [String: Any] = [:]) async -> Bool {
        working = true; defer { working = false }
        do { status = try await API.post(SyncStatus.self, path, body: body); failure = nil; watchJob(); return true }
        catch { failure = error.localizedDescription; await refresh(); return false }
    }

    /// 开启、继续在后台做：做完之前隔一会儿读一次状态。页面关着也要读，否则做完之后各处仍以为没开，不会触发读写
    private var watching: Task<Void, Never>?
    private func watchJob() {
        guard status?.job != nil || status?.recheck == "local", watching == nil else { return }
        watching = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                await refresh()
                if status?.job == nil && status?.recheck != "local" { break }
            }
            watching = nil
        }
    }

    // ----- 触发：只在开着时发请求 -----
    /// 应用回到前台、电脑睡醒：马上读一轮
    func readNow() {
        guard active else { return }
        Task { if let s = try? await API.post(SyncStatus.self, "sync/now") { status = s } }
    }
    /// 换文献、暂停或停止朗读、窗口失去焦点、电脑睡眠前：马上写出（位置这类平时攒着写的也写）。
    /// 换文献时阅读进度要停 1.5 秒才上报，所以晚一点再写，免得最后的位置留到下一轮
    private var flushTask: Task<Void, Never>?
    func flush(after delay: Double = 0) {
        guard active else { return }
        flushTask?.cancel()
        flushTask = Task {
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)); if Task.isCancelled { return } }
            if let s = try? await API.post(SyncStatus.self, "sync/flush") { status = s }
        }
    }

    /// 事件流里的 sync 事件：别的设备的改动落进了本机。各处收到通知后自己决定要不要重读
    func received(_ json: String) {
        guard let o = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else { return }
        func set(_ k: String) -> Set<String> { Set((o[k] as? [String]) ?? []) }
        NotificationCenter.default.post(name: Self.landed, object: SyncLanding(docs: set("docs"), lists: set("lists"), marks: set("marks"), prefs: set("prefs")))
        Task { await refresh() }          // 上次读入的时间、计数跟着变
    }

    // ----- 显示用 -----
    static func time(_ ms: Int64?) -> String {
        guard let ms, ms > 0 else { return "尚无" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN"); f.doesRelativeDateFormatting = true; f.dateStyle = .medium; f.timeStyle = .short
        return f.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }
    static func path(_ p: String?) -> String { (p ?? "").replacingOccurrences(of: NSHomeDirectory(), with: "~") }
    static func inICloud(_ p: String?) -> Bool { (p ?? "").contains("/Library/Mobile Documents/com~apple~CloudDocs") }
    /// 正式版还缺的更新：内核给的是开发清单的写法，去掉序号与括号里的出处
    static func plain(_ item: String) -> String {
        var s = item.replacingOccurrences(of: #"^第\s*\d+\s*项[：:]\s*"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"（[^（）]*条文[^（）]*）"#, with: "", options: .regularExpression)
        return s
    }
    // 开启的七步。内核报的是第几步，名称由界面写成用户看得懂的话
    static let steps = ["备份现有数据", "准备同步记录", "整理文献与 PDF 批注", "读取其他设备已有的内容", "整理本机的阅读数据", "合并到本机", "写入同步文件夹"]
    static func kindName(_ c: String) -> String {
        switch c {
        case "note": return "笔记或高亮"
        case "ask": return "问 AI 的对话"
        case "pdfnote": return "PDF 批注"
        case "list": return "清单"
        case "member": return "清单中的文献"
        case "doc": return "文献信息"
        case "read": return "阅读状态"
        case "pos": return "阅读位置"
        case "heard": return "已听范围"
        case "flag": return "旗标"
        case "rating": return "等级"
        case "pref": return "偏好设置"
        default: return "其他内容"
        }
    }
    static func deviceKind(_ k: String?) -> String {
        switch k ?? "" {
        case "mac": return "电脑"
        case "ios", "iphone": return "手机"
        case "ipad": return "平板电脑"
        default: return "设备"
        }
    }
}

// ----- 设置 › 同步 -----
// 选择目录只做检查。实际写入前单独显示目标、已有资料和共享范围。
private struct NextSyncEnableButton: View {
    private struct Target: Decodable {
        let parent: String
        let folder: String
        let identity: String
        let cloud: Bool
    }

    let title: String
    @ObservedObject private var sync = SyncCenter.shared
    @State private var inspecting = false
    @State private var target: Target?

    var body: some View {
        Button(inspecting ? "检查文件夹…" : title) {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.prompt = "检查文件夹"
            panel.message = "请选择本机或个人 iCloud 云盘中的父文件夹。本版本仅使用其中的 PaperReader-Open-Sync 子文件夹。"
            guard panel.runModal() == .OK, let url = panel.url else { return }
            inspecting = true
            Task {
                defer { inspecting = false }
                do {
                    target = try await API.post(Target.self, "sync/destination", body: ["folder": url.path])
                    sync.failure = nil
                } catch { sync.failure = error.localizedDescription }
            }
        }
        .disabled(inspecting || sync.working || sync.status?.job != nil || sync.status?.can_enable.allowed != true)
        .alert(target?.cloud == true ? "将阅读数据同步到 iCloud 云盘？" : "将阅读数据写入所选文件夹？", isPresented: Binding(
            get: { target != nil }, set: { if !$0 { target = nil } }
        ), presenting: target) { choice in
            Button("取消", role: .cancel) {}
            Button(choice.cloud ? "允许并开启 iCloud 同步" : "开启同步") {
                guard !sync.working, sync.status?.job == nil else { return }
                Task {
                    await sync.act("sync/enable", ["folder": choice.parent, "confirm_folder": choice.folder, "identity": choice.identity])
                }
            }
        } message: { choice in
            let action = choice.identity == "new" ? "应用将在以下位置创建独立的同步文件夹。" : "此文件夹已有同步数据，开启后将与本机资料合并。"
            let location = choice.cloud ? "同步内容会上传至 iCloud，登录同一账户的其他设备可能读取。" : "有权访问该文件夹的人也能读取这些内容。"
            Text("\(action)\n\n\(SyncCenter.path(choice.folder))\n\n包括笔记、高亮、PDF 批注、问答记录、清单、进度、偏好和用量。\(location)应用重新打开后会继续同步，直到暂停或移除。PDF 原件、密钥与朗读语音均不随本次操作共享。")
        }
    }
}

// 文件检查不读取当前文献库，也不改变同步开关。
private struct NextSyncProbeSettings: View {
    private struct Result: Decodable { let ok: Bool }
    @State private var confirming = false
    @State private var checking = false
    @State private var result = ""
    @State private var failed = false

    var body: some View {
        Section {
            HStack {
                Label("iCloud 云盘", systemImage: "icloud")
                Spacer()
                if checking { ProgressView().controlSize(.small) }
                Button("检查读写…") { confirming = true }.disabled(checking)
                    .accessibilityLabel("检查 iCloud 文件读写")
            }
            if !result.isEmpty {
                Text(result).foregroundStyle(failed ? Color.red : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
        } footer: {
            Text("仅使用测试记录，不会开启同步或上传阅读内容。").fixedSize(horizontal: false, vertical: true)
        }
        .confirmationDialog("在个人 iCloud 云盘中进行读写检查？", isPresented: $confirming, titleVisibility: .visible) {
            Button("开始检查") {
                checking = true
                result = ""
                Task {
                    defer { checking = false }
                    do {
                        let check = try await API.post(Result.self, "sync/check-icloud")
                        failed = !check.ok
                        result = check.ok ? "本机双向写入和读回通过，已移除临时文件。此检查不能确认其他设备已收到内容。" : "未能完整读回测试记录。"
                    } catch { failed = true; result = error.localizedDescription }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将在云盘根目录创建独立的临时文件夹，在这台 Mac 上模拟两台设备交换测试记录。检查结束时移除临时文件。")
        }
    }
}

struct SyncSettings: View {
    @ObservedObject private var sync = SyncCenter.shared
    @State private var confirmRemove = false
    @State private var productsDestination: String?
    @State private var audioDestination: String?
    @State private var confirmMerged = false
    @State private var showLost = false
    @State private var showHeld = false

    var body: some View {
        Form {
            if sync.readFailed {
                Section {
                    LabeledContent("暂时无法读取同步状态") {
                        Button("重试") { Task { await sync.refresh() } }
                    }
                    if let last = sync.lastRead {
                        Text("上次成功读取于 \(last.formatted(date: .abbreviated, time: .standard))")
                            .foregroundStyle(.secondary)
                    }
                    failureLine()
                }
            } else if let s = sync.status {
                switch s.state {
                case "on", "paused": running(s)
                case "enabling": enabling(s)
                // 移除或搬移之后重新开启：后台做完之前内核仍报原来的状态，这时要显示进度，否则「重新开启」又能按
                case _ where s.job != nil: enabling(s)
                case "moved": moved(s)
                default: intro(s)          // off、removed
                }
            } else {
                Section { LabeledContent("状态") { Text("正在读取…").foregroundStyle(.secondary) } }
            }
            if PreviewServices.nextBundle { NextSyncProbeSettings() }
        }
        .formStyle(.grouped)
        .task {
            // 页面开着时隔几秒读一次状态：上次读写的时间、下载中的文件、核对结果都在后台变
            while !Task.isCancelled {
                await sync.refresh()
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .confirmationDialog("移除这台电脑的同步？", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("移除", role: .destructive) { Task { await sync.act("sync/remove") } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("移除后，这台电脑不再读写同步文件夹，设置回到未开启的状态。本机的数据、同步文件夹中本机已写入的内容都会保留，其他设备照常同步。之后可以重新开启，移除期间的改动届时按原来的修改时间写出。")
        }
        .confirmationDialog("以合并结果为准？", isPresented: $confirmMerged, titleVisibility: .visible) {
            Button("以合并结果为准", role: .destructive) { Task { await sync.act("sync/recheck", ["use": "merged"]) } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("本机与合并结果不一致的地方将改成合并结果，本机的这些不同之处不会写出，也无法撤销。本机新增、其他设备从未有过的笔记、对话、清单与 PDF 批注仍会保留并写出。")
        }
        .sheet(isPresented: $showLost) { SyncLostSheet() }
        .sheet(isPresented: $showHeld) { SyncHeldSheet() }
        .alert("共享阅读稿与速读稿？", isPresented: Binding(
            get: { productsDestination != nil }, set: { if !$0 { productsDestination = nil } }
        ), presenting: productsDestination) { destination in
            Button("开启共享") {
                guard sync.status?.folder == destination, sync.active, !sync.working else { return }
                Task { await sync.act("sync/products", ["enabled": true, "folder": destination]) }
            }
            Button("取消", role: .cancel) {}
        } message: { destination in
            Text("将本机已有和新生成的阅读稿、配图和速读稿写入所选目录。有权访问该文件夹的人可以阅读。原始 PDF 不上传。关闭共享会保留已写入的内容。\n\n\(SyncCenter.path(destination))")
        }
        .alert("将朗读语音写入同步文件夹？", isPresented: Binding(
            get: { audioDestination != nil },
            set: { if !$0 { audioDestination = nil } }
        ), presenting: audioDestination) { destination in
            Button("开启共享") {
                guard sync.status?.folder == destination, sync.active, !sync.working else { return }
                Task { await sync.act("sync/audio", ["enabled": true, "folder": destination]) }
            }
            Button("取消", role: .cancel) {}
        } message: { destination in
            Text("本机已有和今后生成的朗读语音会以 M4A 格式存入以下文件夹。有权访问该文件夹的人可以收听。关闭共享会保留已写入的文件。\n\n\(SyncCenter.path(destination))")
        }
    }

    @ViewBuilder func failureLine() -> some View {
        if let f = sync.failure { Text(f).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
    }

    // 没开启、或这台电脑已移除：说明同步做什么、存在哪里、不同步什么，以及「开启」
    @ViewBuilder func intro(_ s: SyncStatus) -> some View {
        Section {
            if PreviewServices.nextBundle {
                LabeledContent("阅读数据同步") {
                    Text(s.state == "removed" ? "已移除" : "未开启").foregroundStyle(.secondary)
                }
                Text("在 Mac 选择个人 iCloud 云盘中的父文件夹。在对应的手机开源版的「设置 → 同步」中，选择其中的 PaperReader-Open-Sync。")
                    .fixedSize(horizontal: false, vertical: true)
                DisclosureGroup("同步内容与存放位置") {
                    Text("同步阅读进度、笔记、高亮、PDF 批注、问答记录、清单、偏好和用量。")
                        .fixedSize(horizontal: false, vertical: true)
                    Text("只使用所选目录内的 PaperReader-Open-Sync 文件夹。选择本机目录时，数据不会通过 iCloud 传输。")
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if Core.dev {
                Text("预览版仅在本机测试同步。请选择 iCloud 以外的普通目录，应用会在其中使用独立的 PaperReader-Open-Preview-Sync 子文件夹。请勿选择正式资料或已有同步目录。手机端尚未接入。")
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("同步阅读进度、笔记、高亮、PDF 批注、问答、清单与主题中的文献、旗标、等级、朗读偏好和用量。")
                .fixedSize(horizontal: false, vertical: true)
            }
            Text("不含 PDF 原件、密钥和外观设置。朗读音频可另行共享。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if s.state == "removed" {
                Text("本机已移除。重新开启时，这段时间的改动将按原修改时间写出。").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if !PreviewServices.nextBundle && s.can_enable.needs_folder {
                LabeledContent("同步文件夹") { Text("开启时选择").foregroundStyle(.secondary) }
            } else if !PreviewServices.nextBundle {
                LabeledContent("同步文件夹") {
                    SettingsFolder(SyncCenter.path(s.can_enable.folder))
                }
                Text(SyncCenter.inICloud(s.can_enable.folder)
                     ? "同步内容存放在 iCloud 云盘中书库旁的「文献阅读器同步」文件夹里，手机从同一个文件夹读取。"
                     : "同步内容存放在书库旁的「文献阅读器同步」文件夹里。这个文件夹不在 iCloud 云盘中，手机无法读取。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if !s.can_enable.allowed {
                VStack(alignment: .leading, spacing: 4) {
                    Text("开启同步前还需要以下更新")
                    ForEach(s.can_enable.missing, id: \.self) { Text("· " + SyncCenter.plain($0)).foregroundStyle(.secondary) }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            if let e = s.error { Text(e.message).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            failureLine()
            HStack {
                Spacer()
                if PreviewServices.nextBundle {
                    NextSyncEnableButton(title: s.state == "removed" ? "重新选择并开启…" : "选择文件夹并开启…")
                } else {
                    Button(sync.working ? "正在开启…" : s.state == "removed" ? "重新开启" : "开启同步") { enable(s) }
                        .disabled(!s.can_enable.allowed || sync.working)
                }
            }
        } footer: {
            Text("首次开启会自动备份，可能需要几分钟。").fixedSize(horizontal: false, vertical: true)
        }
    }

    // 正在开启，或上次开启没有做完
    @ViewBuilder func enabling(_ s: SyncStatus) -> some View {
        Section {
            if let j = s.job {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text(j.kind == "resume" ? "正在继续开启同步…" : "正在开启同步…") }
                LabeledContent("进度") {
                    Text("第 \(j.step) / \(j.steps) 步：\(SyncCenter.steps.indices.contains(j.step - 1) ? SyncCenter.steps[j.step - 1] : "处理中")" + (j.items > 0 ? "（已处理 \(j.items) 项）" : ""))
                        .foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                }
            } else {
                Text("上次开启没有完成。继续开启将从中断的步骤接着进行，已完成的步骤不会重做。").fixedSize(horizontal: false, vertical: true)
                if let e = s.error { LabeledContent("原因") { Text(e.message).foregroundStyle(.red).multilineTextAlignment(.trailing).textSelection(.enabled) } }
                failureLine()
                HStack { Spacer(); Button(sync.working ? "正在开启…" : "继续开启") { Task { await sync.act("sync/enable") } }.disabled(sync.working) }
            }
            if let f = s.folder { LabeledContent("同步文件夹") { SettingsFolder(SyncCenter.path(f)) } }
        } header: { Text("同步") }
    }

    // 数据目录是复制来的或搬了地方：已停下
    @ViewBuilder func moved(_ s: SyncStatus) -> some View {
        Section {
            Text("本机资料或同步目录已更换，或暂时无法验证目录身份，已停止同步。请先检查文件夹是否仍在原处、是否已下载。重新开启后，这台电脑会以新设备身份同步本机改动。").fixedSize(horizontal: false, vertical: true)
            if let e = s.error { Text(e.message).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            failureLine()
            HStack {
                Spacer()
                Button("移除本机…") { confirmRemove = true }.disabled(sync.working)
                if PreviewServices.nextBundle { NextSyncEnableButton(title: "重新选择并开启…") }
                else { Button("重新开启") { enable(s) }.disabled(!s.can_enable.allowed || sync.working) }
            }
        } header: { Text("同步") }
    }

    func enable(_ s: SyncStatus) {
        var body: [String: Any] = [:]
        if s.can_enable.needs_folder {
            // 开发实例要自己选一个同步文件夹（不得在 iCloud 云盘里）。测试时可用环境变量代替选择框
            let folder: String?
            if let v = ProcessInfo.processInfo.environment["READER_DEV_SYNC_FOLDER"], Core.dev, !Core.candidate { folder = v.isEmpty ? nil : v }
            else {
                let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true; p.prompt = "选择"
                p.message = Core.candidate ? "选择本机测试目录，应用将使用独立的 PaperReader-Open-Preview-Sync 子文件夹。" : "选择同步文件夹"
                folder = p.runModal() == .OK ? p.url?.path : nil
            }
            guard let folder else { return }
            body["folder"] = folder
        }
        Task { await sync.act("sync/enable", body) }
    }

    // 开着或暂停中
    @ViewBuilder func running(_ s: SyncStatus) -> some View {
        let paused = s.state == "paused", asking = s.recheck == "ask", c = s.counts
        Section {
            LabeledContent("状态") { Text(stateText(s)).foregroundStyle(asking || s.error != nil ? .orange : .secondary).multilineTextAlignment(.trailing) }
            if let line = folderLine(s) { Text(line).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            LabeledContent("同步文件夹") { SettingsFolder(SyncCenter.path(s.folder)) }
            if PreviewServices.nextBundle {
                Text(s.icloud == true ? "iCloud 云盘仅显示本机读写时间，无法确认其他设备是否收到。" : "本机目录不会通过 iCloud 同步。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if s.icloud == false { Text("这个文件夹不在 iCloud 云盘中，手机无法读取。").font(.callout).foregroundStyle(.secondary) }
            LabeledContent("上次写出") { Text(SyncCenter.time(s.last_write)).foregroundStyle(.secondary) }
            LabeledContent("上次读入") { Text(SyncCenter.time(s.last_read)).foregroundStyle(.secondary) }
            if let e = s.error {
                LabeledContent("出错") {
                    Text("\(e.message)（\(SyncCenter.time(e.at))）").foregroundStyle(.red).multilineTextAlignment(.trailing).textSelection(.enabled)
                }
                Text("稍后将自动重试，读写成功后此提示会消失。").font(.callout).foregroundStyle(.secondary)
            }
            if let c { ForEach(countLines(c), id: \.self) { Text($0).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) } }
            failureLine()
            HStack {
                if s.job?.kind == "resume" { ProgressView().controlSize(.small); Text("正在继续开启同步…").foregroundStyle(.secondary) }
                Spacer()
                Button(paused ? "继续" : "暂停") { Task { await sync.act("sync/pause", ["paused": !paused]) } }
                    .disabled(sync.working || s.job != nil)
                Button("立即同步") { Task { if await sync.act("sync/now") { await sync.act("sync/flush") } } }
                    .disabled(paused || asking || sync.working || s.job != nil)
            }
        } header: { Text("同步") } footer: {
            if paused { Text("暂停期间的改动照常保存，继续后写出。") }
        }

        if PreviewServices.nextBundle { sharedProducts(s) }
        sharedAudio(s)
        devices(s)
        recheck(s)

        Section {
            if let c, c.lost > 0 {
                LabeledContent("被替换或删除的文字") {
                    HStack { Text("\(c.lost) 段").foregroundStyle(.secondary); Button("查看…") { showLost = true } }
                }
            }
            if let c, c.held > 0 {
                LabeledContent("无法同步的内容") {
                    HStack { Text("\(c.held) 项").foregroundStyle(.secondary); Button("查看…") { showHeld = true } }
                }
            }
        } footer: {
            if let c, c.lost > 0 {
                Text("冲突时保留较晚的版本。旧文字保留 180 天，可恢复笔记和 PDF 批注。").fixedSize(horizontal: false, vertical: true)
            }
        }

        Section {
            HStack { Spacer(); Button("移除本机…", role: .destructive) { confirmRemove = true }.disabled(sync.working || s.job != nil) }
        } footer: { Text("移除后这台电脑不再同步，本机数据和同步文件夹中的内容都保留。").fixedSize(horizontal: false, vertical: true) }
    }

    func stateText(_ s: SyncStatus) -> String {
        if s.recheck == "ask" { return "核对后已停止读写，等待选择处理方式" }
        if s.state == "paused" { return "已暂停" }
        if s.recheck == "local" { return "正在核对…" }
        return s.error == nil ? "已开启" : "已开启，最近一次读写出错"
    }
    func folderLine(_ s: SyncStatus) -> String? {
        switch s.folder_state {
        case "no_folder": return "同步文件夹目前无法访问（iCloud 云盘未连接，或文件夹已被移动），改动先保存在本机，恢复后自动写出。"
        case "waiting": return "同步文件夹中的内容仍在从 iCloud 下载，下载完成后自动继续。"
        case "damaged": return "同步文件夹中的格式说明文件无法识别，已停止读写，请检查这个文件夹。"
        case "newer": return "同步文件夹由较新版本的文献阅读器建立，请先更新本应用。"
        default: return nil
        }
    }
    func countLines(_ c: SyncStatus.Counts) -> [String] {
        var out: [String] = []
        if c.dirty > 0 { out.append("有 \(c.dirty) 项本机改动尚未写出。") }
        if c.waiting_rows > 0 { out.append("有 \(c.waiting_rows) 项改动需等文献正文可用后写出。") }
        if c.pending > 0 { out.append("有 \(c.pending) 项其他设备的改动尚未合并到本机（如正在朗读的文献的阅读位置，停止朗读后合并）。") }
        if c.elsewhere > 0 { out.append("有 \(c.elsewhere) 篇文献的原文件只在其他设备上。") }
        if c.unmatched > 0 { out.append("有 \(c.unmatched) 处高亮在本机的阅读稿中找不到对应的文字，仍保留在原来的段落。") }
        if c.newer > 0 { out.append("有 \(c.newer) 条记录来自较新版本的应用，更新本应用后才能读取。") }
        if c.bad > 0 { out.append("有 \(c.bad) 条记录无法识别，已跳过。") }
        return out
    }

    @ViewBuilder private func sharedProducts(_ s: SyncStatus) -> some View {
        let enabled = s.products_enabled == true
        let stats = s.products_stats ?? [:]
        Section {
            Toggle("共享阅读稿与速读稿", isOn: Binding(
                get: { sync.status?.products_enabled == true },
                set: { flag in
                    if flag { productsDestination = s.folder }
                    else { Task { await sync.act("sync/products", ["enabled": false]) } }
                }
            ))
            .disabled(sync.working || s.job != nil || (!enabled && (!sync.active || s.folder == nil || s.folder_state != "ready")))
            if enabled {
                if stats["running"] == 1 { ProgressView("正在核对稿件…").controlSize(.small) }
                else {
                    Text("本次运行已共享 \(stats["sent", default: 0]) 份，接收 \(stats["received", default: 0]) 份。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                let pending = stats["pending", default: 0] + stats["failed", default: 0]
                if pending > 0 { Text("有 \(pending) 篇等待文件就绪或重试。").font(.callout).foregroundStyle(.orange) }
                if let n = stats["conflicts"], n > 0 { Text("有 \(n) 份不同版本，保留本机稿件。").font(.callout).foregroundStyle(.secondary) }
            }
        } header: { Text("稿件") } footer: {
            Text(s.state == "paused" ? "暂停期间不读写共享稿件。" : "只复用原文 PDF 一致的稿件。不同版本会保留在共享目录。")
        }
    }

    // 语音共享独立于阅读数据同步，开启时确认当前目录。
    @ViewBuilder private func sharedAudio(_ s: SyncStatus) -> some View {
        let enabled = s.audio_enabled == true
        let stats = s.audio_stats ?? [:]
        let allowStart = sync.active && s.folder != nil && s.folder_state == "ready"
        Section {
            Toggle("共享朗读语音", isOn: Binding(
                get: { sync.status?.audio_enabled == true },
                set: { flag in
                    if flag { audioDestination = s.folder }
                    else { Task { await sync.act("sync/audio", ["enabled": false]) } }
                }
            ))
            .disabled(sync.working || s.job != nil || (!enabled && !allowStart))
            if enabled {
                Text("本次运行已写入 \(stats["written", default: 0]) 段，复用 \(stats["hits", default: 0]) 段，等待写入 \(stats["pending", default: 0]) 段。")
                    .font(.callout).foregroundStyle(.secondary)
                if let failed = stats["failed"], failed > 0 {
                    Text("有 \(failed) 次写入失败。请检查磁盘空间与文件夹权限，关闭共享后重新开启可重试。")
                        .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
            }
        } header: { Text("朗读语音") } footer: {
            Text(s.state == "paused" ? "同步已暂停，期间不会读写共享语音。" :
                 "仅复用文字与语音设置都相符的录音。共享不调用付费服务，本机原音频保留。")
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // 各台设备、钟差与下载情形
    @ViewBuilder func devices(_ s: SyncStatus) -> some View {
        Section {
            ForEach(s.devices ?? []) { d in
                let dl = s.downloading?.devices.first { $0.d == d.d }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(d.name.isEmpty ? SyncCenter.deviceKind(d.kind) : d.name)
                        Text(d.me ? "本机" : SyncCenter.deviceKind(d.kind)).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        if !d.me { Text("上次写出 " + SyncCenter.time(d.wrote)).font(.callout).foregroundStyle(.secondary) }
                    }
                    if let m = d.ahead_minutes, m > 0 {
                        Text("这台设备的时间比本机快 \(m) 分钟。两台设备修改同一项时按记录的时间先后取舍，请检查这台设备的时间设置。")
                            .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    }
                    if let dl, dl.files + dl.stale > 0 {
                        Text(downloadText(dl.files, dl.stale)).font(.callout).foregroundStyle(.secondary)
                    }
                    if d.me, let own = s.downloading?.own, own > 0 {
                        Text("本机写入的文件中有 \(own) 个还在从 iCloud 下载。").font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
        } header: { Text("设备") } footer: {
            if (s.devices ?? []).count <= 1 { Text("其他设备开启同步并写入后，将显示在这里。") }
        }
    }
    func downloadText(_ files: Int, _ stale: Int) -> String {
        var parts: [String] = []
        if files > 0 { parts.append("\(files) 个文件正在从 iCloud 下载") }
        if stale > 0 { parts.append("\(stale) 个文件尚未更新到最新") }
        return parts.joined(separator: "，") + "，完成后自动读入。"
    }

    // 重新核对：平时不需要；怀疑两边不一致时用。核对停下时让用户在两种做法里选
    @ViewBuilder func recheck(_ s: SyncStatus) -> some View {
        Section {
            if s.recheck == "ask" {
                let n = (s.rechecked?.records ?? 0) + (s.rechecked?.rows ?? 0)
                Text("核对发现本机与合并结果有 \(n) 处不一致，超过 50 处，同步已停止读写。请选择处理方式，选择之前不会读入或写出。")
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("以本机为准").fontWeight(.medium)
                    Text("把本机现在的内容当作最新的改动写出，其他设备随之改成与本机相同。本机缺少而合并结果中有的内容按合并结果补回，不当作删除。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("以合并结果为准").fontWeight(.medium)
                    Text("本机不一致的地方改成合并结果，本机的这些不同之处不写出。本机新增、其他设备从未有过的笔记、对话、清单与 PDF 批注仍会保留并写出。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Spacer()
                    Button("以合并结果为准…") { confirmMerged = true }.disabled(sync.working)
                    Button("以本机为准") { Task { await sync.act("sync/recheck", ["use": "local"]) } }.disabled(sync.working)
                }
            } else {
                if let r = s.rechecked { Text(recheckText(r)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                HStack {
                    if s.recheck == "local" { ProgressView().controlSize(.small); Text("正在核对…").foregroundStyle(.secondary) }
                    Spacer()
                    Button("重新核对") { Task { await sync.act("sync/recheck") } }
                        .disabled(s.state != "on" || s.recheck == "local" || sync.working || s.job != nil)
                }
            }
        } header: { Text("核对") } footer: {
            if s.recheck != "ask" { Text("设备间内容不一致时，重新核对并补写遗漏。").fixedSize(horizontal: false, vertical: true) }
        }
    }
    func recheckText(_ r: SyncStatus.Rechecked) -> String {
        let at = SyncCenter.time(r.at)
        switch r.result {
        case "merged": return "上次核对（\(at)）按合并结果处理，写出了本机新增的 \(r.records ?? 0) 项。"
        case "local": return "上次核对（\(at)）以本机为准处理。"
        case "ask": return "上次核对（\(at)）发现的不一致超过 50 处，已停止读写。"
        default:
            let w = r.records ?? 0, rows = r.rows ?? 0, back = r.restored ?? 0
            if w == 0 && rows == 0 { return "上次核对（\(at)）未发现不一致。" }
            var parts: [String] = []
            if w > 0 { parts.append("写出本机改动 \(w) 项") }
            if rows > 0 { parts.append("按合并结果更新本机数据 \(rows) 处" + (back > 0 ? "，其中补回 \(back) 处" : "")) }
            return "上次核对（\(at)）：" + parts.joined(separator: "，") + "。"
        }
    }
}

// ----- 被替换或删除的文字 -----
struct SyncLostItem: Decodable, Identifiable {
    let c: String; let k: String; let f: String; let t: Int64; let d: String
    let device: String?; let why: String?; let at: Int64?; let text: String; let restorable: Bool
    let title: String?; let name: String?
    var id: String { [c, k, f, String(t), d].joined(separator: "\u{1}") }
}
struct SyncLostList: Decodable { let items: [SyncLostItem] }

struct SyncLostSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var items: [SyncLostItem]?
    @State private var message: String?
    @State private var restoring: SyncLostItem?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("被替换或删除的文字").font(.headline)
            Text("两台设备修改了同一段文字，或文字所在的笔记、批注、清单被删除时，未被保留的文字列在这里，保存 180 天。笔记与 PDF 批注可用这段文字恢复，其他内容只能复制。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let items {
                if items.isEmpty { Text("没有被替换或删除的文字。").foregroundStyle(.secondary) }
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(items) { i in row(i); Divider() }
                    }
                }
                .frame(minHeight: 200, maxHeight: 380)
            } else { ProgressView().controlSize(.small) }
            if let message { Text(message).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack { Spacer(); Button("完成") { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(20).frame(width: 560)
        .task { await load() }
        .confirmationDialog("用这段文字恢复？", isPresented: Binding(get: { restoring != nil }, set: { if !$0 { restoring = nil } }), titleVisibility: .visible) {
            Button("恢复") { if let i = restoring { Task { await restore(i) } } }
            Button("取消", role: .cancel) {}
        } message: {
            Text(restoring?.c == "pdfnote" ? "这条 PDF 批注现在的文字将被替换，并同步到其他设备。" : "这则笔记现在的文字将被替换（已删除的笔记会先恢复），并同步到其他设备。")
        }
    }

    @ViewBuilder func row(_ i: SyncLostItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(i.text).font(.system(size: 13)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Text(caption(i)).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("复制") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(i.text, forType: .string) }
                if i.restorable { Button("恢复…") { restoring = i } }
            }
            .controlSize(.small)
        }
        .padding(.vertical, 8)
    }
    func caption(_ i: SyncLostItem) -> String {
        var parts = [SyncCenter.kindName(i.c)]
        if let t = i.title, !t.isEmpty { parts.append("《\(t)》") }
        if let n = i.name, !n.isEmpty { parts.append("清单「\(n)」") }
        if let d = i.device, !d.isEmpty { parts.append("来自 \(d)") }
        switch i.why {
        case "newer": parts.append("被较晚的修改替换")
        case "deleted": parts.append("所在的笔记或批注已删除")
        case "listgone": parts.append("所属清单已删除")
        default: break
        }
        parts.append(SyncCenter.time(i.at))
        return parts.joined(separator: " · ")
    }
    func load() async {
        do { items = try await API.get(SyncLostList.self, "sync/lost").items }
        catch { items = []; message = "读取失败：\(error.localizedDescription)" }
    }
    func restore(_ i: SyncLostItem) async {
        struct Out: Decodable { let doc: String? }
        do {
            let o = try await API.post(Out.self, "sync/lost", body: ["c": i.c, "k": i.k, "f": i.f, "t": i.t, "d": i.d])
            message = nil
            // 恢复走的是本机改笔记、改批注的同一条路，不经读入：打开着的那篇要另外通知它重读
            NotificationCenter.default.post(name: SyncCenter.landed, object: SyncLanding(docs: Set([o.doc].compactMap { $0 }), lists: [], marks: [], prefs: []))
            await load(); await SyncCenter.shared.refresh()
        } catch { message = "恢复失败：\(error.localizedDescription)" }
    }
}

// ----- 无法同步的内容 -----
struct SyncHeldItem: Decodable, Identifiable {
    let c: String; let k: String; let f: String; let other: Bool
    let title: String?; let name: String?
    var id: String { [c, k, f].joined(separator: "\u{1}") }
}
struct SyncHeldList: Decodable { let items: [SyncHeldItem] }

struct SyncHeldSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var items: [SyncHeldItem]?
    @State private var message: String?
    @State private var adopting: SyncHeldItem?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("无法同步的内容").font(.headline)
            Text("这些内容在本机照常保存，但因内容过长等原因无法写入同步文件夹，其他设备看不到本机的版本。其他设备也有这一项时，可以改用其他设备的版本；否则请缩短本机的内容，缩短后会自动写出。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let items {
                if items.isEmpty { Text("没有无法同步的内容。").foregroundStyle(.secondary) }
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(items) { i in
                            HStack(alignment: .firstTextBaseline) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(SyncCenter.kindName(i.c))
                                    if let p = place(i) { Text(p).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                                }
                                Spacer()
                                if i.other { Button("采用其他设备的版本…") { adopting = i }.controlSize(.small) }
                                else { Text("请缩短本机的内容").font(.caption).foregroundStyle(.secondary) }
                            }
                            .padding(.vertical, 8)
                            Divider()
                        }
                    }
                }
                .frame(minHeight: 120, maxHeight: 320)
            } else { ProgressView().controlSize(.small) }
            if let message { Text(message).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack { Spacer(); Button("完成") { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(20).frame(width: 520)
        .task { await load() }
        .confirmationDialog("采用其他设备的版本？", isPresented: Binding(get: { adopting != nil }, set: { if !$0 { adopting = nil } }), titleVisibility: .visible) {
            Button("采用其他设备的版本") { if let i = adopting { Task { await adopt(i) } } }
            Button("取消", role: .cancel) {}
        } message: { Text("本机的这一项将改成其他设备的版本，本机现在的内容不再保留。") }
    }
    func place(_ i: SyncHeldItem) -> String? {
        if let t = i.title, !t.isEmpty { return "《\(t)》" }
        if let n = i.name, !n.isEmpty { return "清单「\(n)」" }
        return nil
    }
    func load() async {
        do { items = try await API.get(SyncHeldList.self, "sync/held").items }
        catch { items = []; message = "读取失败：\(error.localizedDescription)" }
    }
    func adopt(_ i: SyncHeldItem) async {
        if await SyncCenter.shared.act("sync/held", ["c": i.c, "k": i.k, "f": i.f]) { message = nil; await load() }
        else { message = "未能采用：\(SyncCenter.shared.failure ?? "")"; SyncCenter.shared.failure = nil }
    }
}
