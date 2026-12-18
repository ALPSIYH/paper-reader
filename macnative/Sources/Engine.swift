import SwiftUI

// 内核在进程内启动。窗口共用一个事件流，睡眠唤醒后重新订阅。
@MainActor
final class Engine: ObservableObject {
    static let shared = Engine()
    static let booted = Notification.Name("readerBooted")      // 重试后服务起来了：左栏、列表、工作、旗标都重读
    @Published var starting = false          // 正在启动服务（约几十秒到一分钟）
    @Published var failed: String?
    let client = UUID().uuidString           // 这个窗口在事件流里的名字
    @Published var active = false            // 事件流连着，且没有被别的窗口取代
    var onSuperseded: (() -> Void)?
    private var stream: Task<Void, Never>?

    @Published var ready = false             // 服务起来了、连上了：界面可以开始读东西
    private var booting: Task<Void, Never>?

    func boot() async {
        if let t = booting { await t.value; return }
        let t = Task { await self.bootOnce() }
        booting = t; await t.value; booting = nil
    }
    private func bootOnce() async {
        guard !ready else { return }
        starting = true
        let ok = await Task.detached(priority: .userInitiated) { Core.ready }.value
        starting = false
        guard ok else { failed = Core.failure ?? "内核启动失败"; return }
        failed = nil
        connect()
        ready = true
    }
    func waitReady() async {
        if !ready && failed == nil { await boot() }
    }

    private var streamGen = 0
    private var reclaim = false
    func connect(force: Bool = false) {
        if force { stream?.cancel(); stream = nil }
        guard stream == nil else { return }
        streamGen += 1
        let gen = streamGen
        stream = Task { [weak self] in await self?.run(gen) }
    }
    // 回到这个应用：被取代过就接回来；流断着就重连
    func reclaimIfNeeded() { if ready, !active { connect(force: reclaim) } }
    private func run(_ gen: Int) async {
        var delay = 1.0
        while !Task.isCancelled {
            var superseded = false
            do {
                var req = URLRequest(url: API.url("events", ["client": client, "takeover": "1"]))
                req.timeoutInterval = 45
                let lines = try await API.lines(req)
                guard gen == streamGen, !Task.isCancelled else { return }
                active = true; delay = 1; reclaim = false
                var event = ""
                for try await line in lines {
                    if line.hasPrefix("event: ") { event = String(line.dropFirst(7)); if EvLog.on { EvLog.count(event) } }
                    if line.hasPrefix("event: superseded") { superseded = true; break }
                    if line.hasPrefix("event: segment") { Player.shared?.nudge() }      // 有一段合成好了：等着它的播放器马上去看
                    // 别的设备的改动落进了本机：数据在紧跟着的 data 行里
                    if event == "sync", line.hasPrefix("data: ") { SyncCenter.shared.received(String(line.dropFirst(6))); event = "" }
                }
            } catch { NSLog("文献阅读器：事件流断开：%@", error.localizedDescription) }
            guard gen == streamGen, !Task.isCancelled else { return }
            active = false
            if superseded { reclaim = true; onSuperseded?(); break }
            try? await Task.sleep(for: .seconds(delay))
            delay = min(delay * 2, 30)
        }
        if gen == streamGen { stream = nil }
    }

    nonisolated static func shutdownIfIdle() { Core.shutdown() }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillTerminate(_ notification: Notification) { Engine.shutdownIfIdle() }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Theme.apply()
        // 连服务不等窗口；睡醒强制重连；回到应用时把被取代的连接接回来
        Task { @MainActor in
            await Engine.shared.boot(); Core.keepAwakeWhileBusy()
            await SyncCenter.shared.refresh()          // 知道同步开没开：没开时下面几处触发都不发请求
            // 开发用：READER_ADDPDF=路径，启动后把这个 PDF 走一遍「加入 PDF」（不经选文件的对话框）
            if let p = ProcessInfo.processInfo.environment["READER_ADDPDF"] {
                try? await Task.sleep(for: .seconds(3))
                await Jobs.shared?.addPDFs([URL(fileURLWithPath: p)], playlist: nil)
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in if Engine.shared.ready { Engine.shared.connect(force: true) }; SyncCenter.shared.readNow() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in SyncCenter.shared.flush() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in Engine.shared.reclaimIfNeeded(); SyncCenter.shared.readNow() }
        }
        // 窗口失去焦点（切到别的应用、关窗、打开设置）：马上写出，别的设备尽快看到
        NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { n in
            guard !(n.object is NSPanel) else { return }
            Task { @MainActor in SyncCenter.shared.flush() }
        }
        // 空格：正在朗读时是暂停／继续（正在打字的地方除外）；没在朗读时照旧（PDF 翻页等）
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            guard e.keyCode == 49, e.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else { return e }
            if let t = NSApp.keyWindow?.firstResponder as? NSTextView, t.isEditable { return e }
            guard let p = Player.shared, p.on else { return e }
            p.toggle()
            return nil
        }
    }

    // 只有一个窗口：关掉窗口就是退出（照样先过下面那一问）
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    // 有工作在做时退出：问一句
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let jobs = Jobs.shared, jobs.activeCount > 0 || !jobs.waiting.isEmpty else { return MainActor.assumeIsolated { saveDraftThenQuit(sender) } }
        let a = NSAlert()
        a.messageText = "仍有任务在进行，确定退出吗？"
        var lines: [String] = []
        if jobs.activeCount > 0 { lines.append("正在处理的 \(jobs.activeCount) 篇将中断，下次打开后可重试。") }
        if !jobs.waiting.isEmpty { lines.append("排队中的 \(jobs.waiting.count) 篇将在下次打开时继续。") }
        a.informativeText = lines.joined(separator: "\n")
        a.addButton(withTitle: "退出"); a.addButton(withTitle: "取消")
        return a.runModal() == .alertFirstButtonReturn ? MainActor.assumeIsolated { saveDraftThenQuit(sender) } : .terminateCancel
    }
    // 主题或项目的说明正编着、还没保存：先存再退；没存成就问一句
    @MainActor private func saveDraftThenQuit(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let drafts = PDFAnnotationDrafts.pending.values
        if !drafts.isEmpty {
            let alert = NSAlert()
            alert.messageText = "\(drafts.count) 份 PDF 的批注尚未保存"
            let titles = drafts.prefix(3).map { "「" + String($0.title.prefix(60)) + "」" }.joined(separator: "\n")
            alert.informativeText = titles + "\n\n现在退出可能丢失本次修改。取消退出后，可等保存完成，或重新打开相应 PDF 另存批注副本。"
            alert.addButton(withTitle: "取消退出")
            alert.addButton(withTitle: "仍然退出")
            guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        }
        guard let store = Store.shared, let d = store.liveDraft else { return .terminateNow }
        Task { @MainActor in
            store.liveDraft = nil
            if await store.patchCollection(d.id, [d.key: d.text]) { sender.reply(toApplicationShouldTerminate: true); return }
            store.lostDraft = d
            let a = NSAlert()
            a.messageText = "修改未能保存，仍要退出吗？"
            a.informativeText = "退出后这些修改将丢失。选择「取消」可回到应用，重新保存或先复制文字。"
            a.addButton(withTitle: "退出"); a.addButton(withTitle: "取消")
            sender.reply(toApplicationShouldTerminate: a.runModal() == .alertFirstButtonReturn)
        }
        return .terminateLater
    }
}

// 开发用（READER_EVLOG=1）：每 5 秒把这段时间收到的各类事件数、播放器查 segments 的次数写到标准错误
enum EvLog {
    static let on = ProcessInfo.processInfo.environment["READER_EVLOG"] == "1"
    nonisolated(unsafe) private static var counts: [String: Int] = [:]
    nonisolated(unsafe) private static var timer: Timer?
    @MainActor static func count(_ k: String) {
        counts[k, default: 0] += 1
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
                FileHandle.standardError.write(Data(("EVLOG " + counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ") + "\n").utf8)); counts = [:]
            }
        }
    }
}

// 朗读稿：把阅读稿切成一句一句、合成一段一段并登记，都由内核做（G9）；这里只是调接口。
// 接口说明见内核 SpeechBuild.swift 与 AskBuild.swift 开头的注释。
@MainActor
enum Scripter {
    // 登记这篇的朗读稿（已经登记过且没变就什么都不做）。回：这次有没有新登记
    @discardableResult
    static func register(_ docId: String) async throws -> Bool {
        (try await API.post(Raw.self, "docs/\(docId)/scripts/register").value["registered"] as? Bool) ?? false
    }
    // 换朗读语言或阅读范围（全文／跳过实证）；还没标过章节时内核自己先标
    static func applyScope(_ docId: String, lang: String? = nil, mode: String? = nil) async throws {
        var body: [String: Any] = [:]
        if let lang { body["lang"] = lang }
        if let mode { body["mode"] = mode }
        _ = try await API.post(Raw.self, "docs/\(docId)/scripts/scope", body: body)
    }
    // 朗读规则：只换规则；各篇的朗读稿等到朗读那一篇时再重新登记
    static func applyRules(_ rules: [String: Any]) async throws {
        _ = try await API.post(Raw.self, "scripts/apply", body: ["prefs": ["rules": rules], "scripts": [Any]()])
    }
    // 这篇的各句（序号、所在区块、原文）：逐句跟读用。不属于任何区块的句子跳过
    static func sentences(_ docId: String) async -> [(i: Int, b: Int, text: String)] {
        guard let rows = (try? await API.get(Raw.self, "docs/\(docId)/sentences"))?.value["sentences"] as? [[Any]] else { return [] }
        return rows.compactMap { r in
            guard r.count == 3, let i = (r[0] as? NSNumber)?.intValue, let b = (r[1] as? NSNumber)?.intValue, let t = r[2] as? String else { return nil }
            return (i, b, t)
        }
    }
    // 问 AI 要发的内容（全文、位置、进度），可直接交给 POST ask
    static func askPayload(_ docId: String, question: String, b: Int?, selection: String?) async throws -> [String: Any] {
        var body: [String: Any] = ["question": question]
        if let b { body["b"] = b }
        if let selection { body["selection"] = selection }
        return try await API.post(Raw.self, "docs/\(docId)/ask/payload", body: body).value
    }
}

// 启动服务时盖在窗口上的一层
struct BootOverlay: View {
    @ObservedObject var engine = Engine.shared
    var body: some View {
        if engine.starting || engine.failed != nil {
            VStack(spacing: 12) {
                if engine.starting { ProgressView() }
                Text(engine.failed ?? "启动中…").font(.system(size: 14, weight: .medium))
                if !engine.starting { Button("重试") { Task { await engine.boot(); if engine.ready { NotificationCenter.default.post(name: Engine.booted, object: nil) } } } }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.regularMaterial)
        }
    }
}
