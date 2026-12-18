import SwiftUI

// 问 AI：对当前这一段（或选定的一段）提问，回答一边生成一边显示；同一篇的问答连着记在服务器上。
struct AskTurn: Decodable, Identifiable, Hashable {
    let id: String
    let role: String
    let content: String
    let prefix: String?
    let sent: Sent?                      // 提问那一则才有：这一轮实际发送的摘要，里面记着 AI 用过哪些工具
    struct Sent: Decodable, Hashable { let tools: [AskStep]? }
    let stopped: Bool?                   // 回答那一则：是按了「停止」留下的半截
    // 提问时专门针对的那段文字（记在这一轮的前缀里）
    var about: String? {
        for l in (prefix ?? "").components(separatedBy: "\n") where l.hasPrefix("【選取的文字】") {
            var t = String(l.dropFirst("【選取的文字】".count))
            if t.hasPrefix("「") { t.removeFirst() }
            if t.hasSuffix("」") { t.removeLast() }
            return t.isEmpty ? nil : t
        }
        return nil
    }
}
// AI 在这一轮里做的一件事（查书库、联网搜索、加笔记……）
struct AskStep: Decodable, Hashable {
    let label: String?, arg: String?, ok: Bool?, note: String?
    var running = false
    enum CodingKeys: String, CodingKey { case label, arg, ok, note }
    var head: String {
        let a = (arg ?? "").replacingOccurrences(of: "\n", with: " ")
        return (label ?? "工具") + (a.isEmpty ? "" : "：" + (a.count > 60 ? String(a.prefix(60)) + "…" : a))
    }
    var line: String {
        if running { return head + "…" }
        return head + ((note ?? "").isEmpty ? "" : " → " + (note ?? "")) + (ok == false ? "（失败）" : "")
    }
}
struct AskInfo: Decodable { let label: String?; let configured: Bool? }
struct AskState: Decodable { let turns: [AskTurn]; let info: AskInfo? }

@MainActor
final class Asker: ObservableObject {
    @Published var turns: [AskTurn] = []
    @Published var info: AskInfo?
    @Published var question = ""              // 正在问的这一句（还没存进对话）
    @Published var answer = ""                // 正在生成的回答
    @Published var busy = false
    @Published private(set) var ready = false
    @Published private(set) var loadingHistory = false
    @Published private(set) var historyFailed = false
    @Published private(set) var clearFailed = false
    private var historyRevision = 0
    private var awaitingCount: Int?
    @Published var error: String?
    @Published var steps: [AskStep] = []      // 这一次回答里 AI 做过、正在做的事
    @Published var tools = ["ask_tools": true, "ask_web": true, "ask_write": true]      // 偏好：用工具、联网、写笔记
    var onNote: (() -> Void)?                 // AI 加了笔记或高亮
    private var task: Task<Void, Never>?
    private var docId: String?
    private let readHistory: @MainActor (String) async throws -> AskState
    private let deleteHistory: @MainActor (String) async throws -> Void

    init(readHistory: @escaping @MainActor (String) async throws -> AskState = { id in
        try await API.get(AskState.self, "docs/\(id)/ask")
    }, deleteHistory: @escaping @MainActor (String) async throws -> Void = { id in
        _ = try await API.send(Ack.self, "DELETE", "docs/\(id)/ask")
    }) {
        self.readHistory = readHistory
        self.deleteHistory = deleteHistory
    }

    func load(_ id: String) async {
        if docId != id {
            task?.cancel()
            turns = []; info = nil; error = nil
            question = ""; answer = ""; steps = []
            awaitingCount = nil; clearFailed = false; busy = false
        }
        docId = id
        historyRevision += 1
        let revision = historyRevision
        ready = false; loadingHistory = true; historyFailed = false
        let state = try? await readHistory(id)
        guard revision == historyRevision else { return }
        loadingHistory = false
        guard let state else { historyFailed = true; return }
        turns = state.turns; info = state.info; ready = true
        if let count = awaitingCount, turns.count > count, error == nil {
            question = ""; answer = ""; steps = []; awaitingCount = nil
        }
    }

    func retryHistory() async {
        guard let id = docId, !busy, !loadingHistory else { return }
        await load(id)
    }
    func loadTools() async {
        let p = await Prefs.get()
        for k in tools.keys { if let v = p[k] as? Bool { tools[k] = v } }
    }
    func setTool(_ key: String, _ on: Bool) {
        tools[key] = on
        Task { if let e = await Prefs.set([key: on]) { error = "设置保存失败：\(e)"; await loadTools() } }
    }
    // 某一则回答用过的工具：记在它前面那一则提问上
    func steps(before answer: AskTurn) -> [AskStep] {
        guard let i = turns.firstIndex(of: answer), i > 0, turns[i - 1].role == "user" else { return [] }
        return turns[i - 1].sent?.tools ?? []
    }

    // b＝问的是哪一段；selection＝专门针对的那段文字（没有就只带位置）
    @discardableResult
    func ask(_ q: String, b: Int?, selection: String?) -> Bool {
        guard let id = docId, ready, !busy else { return false }
        busy = true; error = nil; question = q; answer = ""; steps = []
        clearFailed = false; awaitingCount = nil
        task = Task {
            do {
                var payload = try await Scripter.askPayload(id, question: q, b: b, selection: selection)
                payload["doc_id"] = id
                var req = URLRequest(url: API.url("ask")); req.httpMethod = "POST"; req.timeoutInterval = 600
                req.setValue("1", forHTTPHeaderField: "X-Reader"); req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try JSONSerialization.data(withJSONObject: payload)
                for try await line in try await API.lines(req) {
                    guard docId == id, !Task.isCancelled else { break }
                    guard let ev = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], let t = ev["t"] as? String else { continue }
                    switch t {
                    case "delta": answer += ev["text"] as? String ?? ""
                    case "error": error = ev["message"] as? String ?? "回答未完成"
                    case "tool":
                        var s = AskStep(label: ev["label"] as? String, arg: ev["arg"] as? String, ok: ev["ok"] as? Bool, note: ev["note"] as? String)
                        s.running = ev["state"] as? String == "start"
                        if s.running || steps.isEmpty { steps.append(s) } else { steps[steps.count - 1] = s }
                    case "note": onNote?()
                    default: break
                    }
                }
            } catch is CancellationError {
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
            // 存进对话的那一轮以服务器为准（停下来的半截回答服务器也会存）
            // 按了「停止」时这个任务已经被取消，直接在这里读会立刻失败：另起一个不受取消影响的任务去读
            guard docId == id else { return }
            let had = turns.count, stopped = Task.isCancelled
            awaitingCount = had
            await Task {
                guard self.docId == id else { return }
                await self.load(id)
                // 停止后，服务可能稍晚才把这轮问答存好。
                var n = 0
                while stopped, self.docId == id, self.ready, self.turns.count == had, n < 10 {
                    try? await Task.sleep(for: .milliseconds(200))
                    guard self.docId == id else { return }
                    await self.load(id)
                    n += 1
                }
            }.value
            guard docId == id else { return }
            if error == nil, ready { question = ""; answer = ""; steps = []; awaitingCount = nil }
            busy = false
        }
        return true
    }
    func stop() { task?.cancel() }

    struct Ack: Decodable { }
    func clear() async -> Bool {
        guard let id = docId, ready, !busy else { return false }
        ready = false; clearFailed = false
        do {
            try await deleteHistory(id)
        } catch {
            guard docId == id else { return false }
            ready = true; clearFailed = true
            return false
        }
        guard docId == id else { return false }
        turns = []; question = ""; answer = ""; error = nil; steps = []; awaitingCount = nil
        await load(id)
        return true
    }
}

struct AskPanel: View {
    @ObservedObject var asker: Asker
    let target: Block?                   // 现在问的是哪一段
    let pinned: Bool                     // 这一段是专门选定的（右键「问 AI」），不是随画面变的
    var selection: String? = nil         // 专门针对的那几个字（划选的）
    let unpin: () -> Void
    let save: (String, Block?) -> Void   // 把回答存成笔记
    var locate: (Block, String?) -> Int = { b, _ in b.b }     // 问的那几个字在这一块的哪个标准序号（界面的一块可能含几个）
    var savedTexts: Set<String> = []     // 这一篇已有的 AI 笔记的正文：回答已经存过的，按钮一直是「已存成笔记」（换页签、重开都认得）
    var canWrite = true                 // 文稿尚未绑定时保留输入草稿，只禁用需要文档的写动作。
    @State private var draft = ""
    @State private var showTools = false
    @State private var confirmClear = false
    @State private var atBottom = true           // 正看着最新的内容：只有这时新内容才把画面带下去
    @State private var following = true          // 这一次回答生成时一直跟在底部
    @State private var jump = 0                  // 加一＝无条件回到最新
    @State private var open: Set<String> = []    // 展开了工具过程的那几则回答
    @State private var copied: String?
    @State private var saved: Set<String> = []
    @State private var last: (b: Int?, sel: String?)?      // 最近一次提问带的位置：出错后「重试」用
    @State private var sent: (q: String, had: Int)?        // 最近发出的那一句，和发出时已有几则
    @FocusState private var focused: Bool
    static let live = "live"

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(asker.turns.enumerated()), id: \.element.id) { i, t in
                            if t.role == "user" { questionView(t.content, about: t.about).padding(.top, i == 0 ? 0 : 22) }
                            else { answerBlock(t.content, steps: asker.steps(before: t), key: t.id, stored: t).padding(.top, 8) }
                        }
                        if asker.busy || asker.error != nil || (asker.historyFailed && !asker.answer.isEmpty) {
                            if !asker.question.isEmpty { questionView(asker.question, about: last?.sel).padding(.top, asker.turns.isEmpty ? 0 : 22) }
                            answerBlock(asker.answer, steps: asker.steps, key: Self.live, stored: nil).padding(.top, 8)
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .frame(maxWidth: 660, alignment: .leading).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 8)
                }
                .defaultScrollAnchor(.bottom)      // 打开面板时停在最新的一则
                .onScrollGeometryChange(for: Bool.self) { g in g.contentOffset.y + g.containerSize.height >= g.contentSize.height - 60 } action: { _, v in atBottom = v }
                .onChange(of: asker.answer) { _, _ in following = atBottom; if atBottom { proxy.scrollTo("end", anchor: .bottom) } }
                .onChange(of: asker.steps) { _, _ in following = atBottom; if atBottom { proxy.scrollTo("end", anchor: .bottom) } }
                .onChange(of: asker.turns.count) { _, _ in if atBottom || following { proxy.scrollTo("end", anchor: .bottom) } }
                .onChange(of: jump) { _, _ in following = true; proxy.scrollTo("end", anchor: .bottom) }
                // 回答存进对话时版面要换一次（多出「复制」那一行）：一直跟着的话，换完再对一次底
                .onChange(of: asker.busy) { _, b in
                    guard !b, following else { return }
                    Task { for ms in [60, 250] { try? await Task.sleep(for: .milliseconds(ms)); proxy.scrollTo("end", anchor: .bottom) } }
                }
                // 打开面板、换了一篇：表格和图片的高度要晚一拍才定下来，定下来以后再对一次底
                .task(id: asker.turns.first?.id) {
                    for ms in [80, 300, 700] { try? await Task.sleep(for: .milliseconds(ms)); if !asker.busy { proxy.scrollTo("end", anchor: .bottom) } }
                }
                .overlay(alignment: .bottom) {
                    if asker.busy && !atBottom {
                        Button { jump += 1 } label: {
                            Label("最新消息", systemImage: "arrow.down").font(.system(size: 11)).foregroundStyle(.secondary).padding(.horizontal, 11).padding(.vertical, 3)
                                .background(.regularMaterial, in: Capsule()).overlay(Capsule().strokeBorder(Color.primary.opacity(0.12)))
                        }
                        .buttonStyle(.plain).padding(.bottom, 8)
                    }
                }
            }
            if !asker.busy {
                if asker.historyFailed {
                    HStack {
                        Text("对话记录读取失败").foregroundStyle(.secondary)
                        Button("重试") { Task { await asker.retryHistory() } }.buttonStyle(.link)
                    }.font(.callout).padding(.horizontal, 14)
                } else if asker.clearFailed {
                    HStack {
                        Text("未能清空对话").foregroundStyle(.secondary)
                        Button("重试") { confirmClear = true; showTools = true }.buttonStyle(.link).disabled(!canWrite)
                    }.font(.callout).padding(.horizontal, 14)
                } else if asker.loadingHistory {
                    ProgressView().controlSize(.small).padding(.horizontal, 14).accessibilityLabel("读取对话记录")
                }
            }
            inputArea
        }
        .onChange(of: asker.busy) { _, b in
            // 回答存进对话后换了编号：展开着的工具过程跟过去，不要自己合上
            // 还没等到回答就按了「停止」：服务器不存这一轮，把那句话放回输入框，免得白打
            if !b, asker.ready, asker.error == nil, let s = sent, asker.turns.count == s.had, draft.isEmpty { draft = s.q }
            if !b, open.contains(Self.live) { open.remove(Self.live); if asker.error == nil, let id = asker.turns.last?.id { open.insert(id) } }
        }
        .task { await asker.loadTools(); await AskProbe.runIfAsked(asker, b: target?.b) }
    }

    // ----- 提问 -----
    func questionView(_ text: String, about: String?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if let a = about, !a.isEmpty {
                ReadingQuote(text: a, lines: 1)
            }
            Text(text).font(.system(size: 13)).lineSpacing(3).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 11).padding(.vertical, 8)
        .background(LibraryStyle.accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
    }

    // ----- 回答：工具过程、正文、状态、下面的两个动作 -----
    @ViewBuilder func answerBlock(_ text: String, steps: [AskStep], key: String, stored: AskTurn?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            activity(steps, key: key)
            if !text.isEmpty { AnswerView(text: text) }      // 回答按 Markdown 显示：标题、列表、表格、代码、图片、链接
            if stored == nil {
                if asker.busy, text.isEmpty, steps.last?.running != true { ProgressView().controlSize(.small) }
                if let e = asker.error {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(e).font(.system(size: 12)).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                        if !asker.busy, !asker.question.isEmpty {
                            Button("重试") { if canWrite, asker.ask(asker.question, b: last?.b ?? target?.b, selection: last?.sel) { jump += 1 } }
                                .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(.tint)
                                .disabled(!canWrite || !asker.ready)
                        }
                    }
                }
            } else if let t = stored {
                if t.stopped == true { Text("已停止").font(.system(size: 11)).foregroundStyle(.tertiary) }
                if !text.isEmpty {
                    HStack(spacing: 14) {
                        Button(copied == t.id ? "已复制" : "复制") {
                            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
                            copied = t.id
                            Task { try? await Task.sleep(for: .seconds(1.5)); if copied == t.id { copied = nil } }
                        }
                        let isSaved = saved.contains(t.id) || savedTexts.contains(text.trimmingCharacters(in: .whitespacesAndNewlines))
                        Button(isSaved ? "已保存为笔记" : "保存为笔记") { guard canWrite else { return }; save(text, target); saved.insert(t.id) }.disabled(!canWrite || isSaved)
                    }
                    .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(.tertiary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // 工具过程：进行中只说正在做的那一件；做完收成一行，点开才看每一步
    @ViewBuilder func activity(_ steps: [AskStep], key: String) -> some View {
        if let run = steps.last, run.running {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                ProgressView().controlSize(.mini)
                Text((steps.count > 1 ? "已做 \(steps.count - 1) 步 · " : "") + "正在" + run.head).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
            }
        } else if !steps.isEmpty {
            let isOpen = open.contains(key)
            VStack(alignment: .leading, spacing: 6) {
                Button { if isOpen { open.remove(key) } else { open.insert(key) } } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Image(systemName: isOpen ? "chevron.down" : "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(.tertiary).frame(width: 9)
                        Text(Self.summary(steps)).font(.system(size: 11)).foregroundStyle(.secondary).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if isOpen {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(steps.enumerated()), id: \.offset) { _, s in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Image(systemName: s.ok == false ? "exclamationmark" : "checkmark").font(.system(size: 8, weight: .bold))
                                    .foregroundStyle(s.ok == false ? AnyShapeStyle(.orange) : AnyShapeStyle(.tertiary)).frame(width: 10)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(s.head).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                    let n = (s.note ?? "").isEmpty ? (s.ok == false ? "失败" : "") : (s.note ?? "")
                                    if !n.isEmpty { Text(n).font(.system(size: 11)).foregroundStyle(s.ok == false ? AnyShapeStyle(.orange) : AnyShapeStyle(.tertiary)).fixedSize(horizontal: false, vertical: true) }
                                }
                            }
                        }
                    }
                    .textSelection(.enabled)
                    .padding(.leading, 10).padding(.vertical, 2)
                    .overlay(alignment: .leading) { Rectangle().fill(.quaternary).frame(width: 2) }
                    .padding(.leading, 3)
                }
            }
        }
    }
    // 「查书库、读网页×2 · 1 步没成功」
    static func summary(_ steps: [AskStep]) -> AttributedString {
        var names: [String] = [], count: [String: Int] = [:]
        for s in steps { let l = s.label ?? "工具"; if count[l] == nil { names.append(l) }; count[l, default: 0] += 1 }
        var out = AttributedString(names.map { $0 + (count[$0]! > 1 ? "×\(count[$0]!)" : "") }.joined(separator: "、"))
        let fails = steps.filter { $0.ok == false }.count
        if fails > 0 {
            out.append(AttributedString("\u{00A0}·\u{00A0}"))
            var f = AttributedString("\(fails)\u{00A0}步失败"); f.foregroundColor = .orange; out.append(f)
        }
        return out
    }

    // ----- 输入 -----
    var toolsOff: Bool { asker.tools["ask_tools"] == false }
    var empty: Bool { draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var inputArea: some View {
        VStack(alignment: .leading, spacing: 6) {
            if pinned, let t = target {
                HStack(spacing: 6) {
                    ReadingQuote(text: selection ?? t.shown)
                    Button { unpin() } label: { Image(systemName: "xmark").font(.system(size: 8, weight: .semibold)).frame(width: 14, height: 14).contentShape(Rectangle()) }
                        .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("取消引用").help("取消引用")
                }
                .padding(.leading, 4).padding(.trailing, 4).padding(.vertical, 3)
            }
            VStack(alignment: .leading, spacing: 4) {
                // 输入框跟着字数长高，最多六行：底下垫一份看不见的同样文字来量高度
                Text(draft.isEmpty ? " " : draft + (draft.hasSuffix("\n") ? " " : "")).font(.system(size: 13)).lineLimit(1...6)
                    .padding(.horizontal, 5).frame(maxWidth: .infinity, minHeight: 18, alignment: .topLeading).opacity(0)
                    .overlay { TextEditor(text: $draft).font(.system(size: 13)).scrollContentBackground(.hidden).focused($focused).accessibilityLabel("问题") }
                    .overlay(alignment: .topLeading) {
                        if draft.isEmpty { Text(pinned ? "就选段提问…" : "就这篇文献提问…").font(.system(size: 13)).foregroundStyle(.tertiary).padding(.leading, 5).allowsHitTesting(false) }
                    }
                HStack(spacing: 8) {
                    Button { showTools.toggle() } label: {
                        HStack(spacing: 3) {
                            Text(toolsOff ? "工具已关" : "工具")
                            Image(systemName: "chevron.down").font(.system(size: 7, weight: .semibold))
                        }
                        .font(.system(size: 11)).foregroundStyle(.secondary).padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6)).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).disabled(asker.busy).padding(.leading, 5)
                    .popover(isPresented: $showTools, arrowEdge: .top) { toolsMenu }
                    Spacer(minLength: 0)
                    if asker.busy {
                        Button { asker.stop() } label: { roundIcon("stop.fill", size: 11, on: true) }.buttonStyle(.plain).accessibilityLabel("停止").help("停止")
                    } else {
                        Button { send() } label: { roundIcon("arrow.up", size: 12, on: canWrite && asker.ready && !empty) }.buttonStyle(.plain).accessibilityLabel("发送")
                            .disabled(!canWrite || !asker.ready || empty).keyboardShortcut(.return, modifiers: .command).help("发送（⌘↩）")
                    }
                }
            }
            .padding(EdgeInsets(top: 8, leading: 6, bottom: 6, trailing: 7))
            .background(LibraryStyle.sheet, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(focused ? LibraryStyle.accent.opacity(0.62) : LibraryStyle.rule))
        }
        .frame(maxWidth: 660, alignment: .leading).frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 12)
    }

    func roundIcon(_ name: String, size: Double, on: Bool) -> some View {
        Image(systemName: name).font(.system(size: size, weight: .bold))
            .foregroundStyle(on ? LibraryStyle.paper : Color.secondary)
            .frame(width: 26, height: 26)
            .background(Circle().fill(on ? LibraryStyle.accent : LibraryStyle.rule)).contentShape(Circle())
    }

    func toolBinding(_ key: String) -> Binding<Bool> { Binding(get: { asker.tools[key] ?? true }, set: { asker.setTool(key, $0) }) }
    var toolsMenu: some View {
        VStack(alignment: .leading, spacing: 9) {
            Toggle("检索书库、查看笔记", isOn: toolBinding("ask_tools"))
            Toggle("联网搜索、读取网页", isOn: toolBinding("ask_web")).disabled(toolsOff)
            Toggle("添加笔记与高亮", isOn: toolBinding("ask_write")).disabled(toolsOff)
            Divider()
            if confirmClear {
                Text("清空全部对话？")
                HStack(spacing: 8) {
                    Button("清空", role: .destructive) {
                        guard canWrite else { return }
                        showTools = false
                        Task { if await asker.clear() { open = []; saved = [] } }
                    }.disabled(!canWrite || !asker.ready)
                    Button("取消") { confirmClear = false }
                }
                .controlSize(.small)
            } else {
                Button("清空对话…") { if canWrite { confirmClear = true } }.buttonStyle(.plain).foregroundStyle(asker.turns.isEmpty ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.red)).disabled(!canWrite || !asker.ready || asker.turns.isEmpty)
            }
        }
        .toggleStyle(.checkbox).font(.system(size: 12)).padding(13).frame(width: 190, alignment: .leading)
        .onDisappear { confirmClear = false }
    }

    func send() {
        let q = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canWrite, !q.isEmpty else { return }
        let sel = pinned ? (selection ?? target?.shown) : nil
        let b = target.map { locate($0, sel) }
        guard asker.ask(q, b: b, selection: sel) else { return }
        last = (b, sel); sent = (q, asker.turns.count)
        draft = ""; jump += 1
    }

    // 回答里的粗体（**…**）与链接（[标题](网址) 和直接写出来的网址：联网查到的来源要点得开）
    private static let mdLink = try! NSRegularExpression(pattern: #"\[([^\]\n]+)\]\((https?://[^\s)]+)\)"#)
    private static let bareLink = try! NSRegularExpression(pattern: #"https?://[^\s<>\"）】」，。；、]+"#)
    static func rich(_ s: String) -> AttributedString {
        var out = AttributedString()
        for (k, part) in s.components(separatedBy: "**").enumerated() {
            var a = linked(part)
            if k % 2 == 1 { a.inlinePresentationIntent = .stronglyEmphasized }
            out.append(a)
        }
        return out
    }
    static func linked(_ s: String) -> AttributedString {
        guard s.contains("http") else { return AttributedString(s) }
        let ns = s as NSString
        var out = AttributedString(), at = 0
        func plain(_ r: NSRange) {
            // 没有包在 [ ]( ) 里的网址
            let t = ns.substring(with: r) as NSString
            var p = 0
            for m in bareLink.matches(in: t as String, range: NSRange(location: 0, length: t.length)) {
                var u = t.substring(with: m.range)
                while let c = u.last, ".,;:)".contains(c) { u.removeLast() }
                out.append(AttributedString(t.substring(with: NSRange(location: p, length: m.range.location - p))))
                var a = AttributedString(u); a.link = URL(string: u); out.append(a)
                p = m.range.location + (u as NSString).length
            }
            out.append(AttributedString(t.substring(from: p)))
        }
        for m in mdLink.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            plain(NSRange(location: at, length: m.range.location - at))
            var a = AttributedString(ns.substring(with: m.range(at: 1))); a.link = URL(string: ns.substring(with: m.range(at: 2))); out.append(a)
            at = m.range.location + m.range.length
        }
        plain(NSRange(location: at, length: ns.length - at))
        return out
    }
}

// 开发用，平时不运行：READER_ASKTEST=要问的话，READER_ASKTEST_OUT=结果的前缀。问 AI 面板出现后自动问这一句，
// 回答途中和结束后各把窗口画成一张图（不用屏幕录制权限），并把事件写成文字。
enum AskProbe {
    private static var started = false
    @MainActor static func runIfAsked(_ asker: Asker, b: Int?) async {
        let env = ProcessInfo.processInfo.environment
        guard !started, let q = env["READER_ASKTEST"], let out = env["READER_ASKTEST_OUT"] else { return }
        started = true
        func shot(_ name: String) {
            guard let w = NSApp.windows.max(by: { $0.frame.width < $1.frame.width }), let v = w.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
            v.cacheDisplay(in: v.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out + name + ".png"))
        }
        NSApp.activate(ignoringOtherApps: true)
        try? await Task.sleep(for: .seconds(3))
        asker.ask(q, b: b, selection: nil)
        var log: [String] = [], seen = 0, mid = false
        for _ in 0..<600 {
            try? await Task.sleep(for: .milliseconds(100))
            if asker.steps.count != seen || asker.steps.last?.running == false { seen = asker.steps.count; let l = asker.steps.map(\.line).joined(separator: " | "); if log.last != l { log.append(l) } }
            if !mid, !asker.answer.isEmpty, !asker.steps.isEmpty { mid = true; shot("mid") }
            if !asker.busy { break }
        }
        try? await Task.sleep(for: .seconds(4))
        shot("end")
        log.append("window=\(NSApp.windows.max(by: { $0.frame.width < $1.frame.width })?.windowNumber ?? 0)")
        try? log.joined(separator: "\n").write(toFile: out + "log.txt", atomically: true, encoding: .utf8)
        try? await Task.sleep(for: .seconds(20))
        log.append("error=\(asker.error ?? "nil") turns=\(asker.turns.count) lastSteps=\(asker.turns.last.map { asker.steps(before: $0).map(\.line) } ?? [])")
        try? log.joined(separator: "\n").write(toFile: out + "log.txt", atomically: true, encoding: .utf8)
    }
}
