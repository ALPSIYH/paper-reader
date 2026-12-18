import SwiftUI
import AppKit

// 收件箱（S4）：订阅的来源抓回来的新文献，在这里逐条处理。
// 左栏一项「收件箱」；中栏是候选列表（六种状态切换）；右边看一条的摘要并处理；来源在页头的「来源…」里增删。
// 接口见内核的 FeedsCore.swift 文件头。

// ----- 数据 -----
struct FeedSource: Decodable, Identifiable, Hashable {
    let id: String
    let kind: String
    let kind_label: String
    let value: String
    let label: String
    let last_fetch_at: String?
    let last_error: String?
    let last_new: Int?
}
struct FeedItem: Decodable, Identifiable, Hashable {
    struct From: Decodable, Hashable { let id: String; let label: String }
    let id: String
    let doi: String?
    let title: String
    let authors: String
    let journal: String
    let year: Int?
    let published: String
    let abstract: String
    let url: String
    let oa_url: String
    let sources: [From]
    let state: String
    let library_id: String?
}
struct FeedCounts: Decodable, Hashable {
    var new = 0, later = 0, wanted = 0, ignored = 0, fetched = 0, library = 0
    init() {}
    init(from d: Decoder) throws {
        let c = try d.singleValueContainer(), m = (try? c.decode([String: Int].self)) ?? [:]
        new = m["new"] ?? 0; later = m["later"] ?? 0; wanted = m["wanted"] ?? 0; ignored = m["ignored"] ?? 0; fetched = m["fetched"] ?? 0; library = m["library"] ?? 0
    }
    func of(_ state: String) -> Int { ["new": new, "later": later, "wanted": wanted, "ignored": ignored, "fetched": fetched, "library": library][state] ?? 0 }
}
private struct FeedSourcesOut: Decodable { let sources: [FeedSource] }
private struct FeedSourceOne: Decodable { let source: FeedSource }
private struct FeedItemsOut: Decodable { let items: [FeedItem]; let total: Int; let counts: FeedCounts }
private struct FeedStatus: Decodable { let running: Bool; let stage: String?; let last_refresh: String?; let counts: FeedCounts? }
private struct FeedExport: Decodable { let count: Int; let open_access: Int; let text: String }
private struct FeedAny: Decodable {}
// 取回的结果：进了转换（job）、同一份 PDF 以前加入过（duplicate），或都没有（替身引擎下只下载不转换）
private struct FeedFetched: Decodable {
    let converting: Bool, duplicate: Bool
    enum K: String, CodingKey { case job, duplicate }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: K.self)
        converting = c.contains(.job) && !((try? c.decodeNil(forKey: .job)) ?? true)
        duplicate = c.contains(.duplicate) && !((try? c.decodeNil(forKey: .duplicate)) ?? true)
    }
}

@MainActor final class Inbox: ObservableObject {
    static let shared = Inbox()
    // 六种状态：键、名称
    static let states: [(key: String, name: String)] = [("new", "候选"), ("later", "稍后处理"), ("wanted", "待取"), ("fetched", "已取回"), ("ignored", "已忽略"), ("library", "书库已有")]
    static func name(_ state: String) -> String { states.first { $0.key == state }?.name ?? state }

    @Published var sources: [FeedSource] = []
    @Published var items: [FeedItem] = []
    @Published var total = 0
    @Published var counts = FeedCounts()
    @Published var unread = 0                // 左栏的数字：全部候选的条数，不随搜索和「只看来源」变
    @Published var state = "new"
    @Published var from = ""                 // 只看这个来源；空＝全部
    @Published var query = ""
    @Published var loading = false
    @Published var loaded = false            // 读过一次了（没读过时不说「暂无」）
    @Published var running = false
    @Published var stage = ""
    @Published var lastRefresh: String?
    @Published var current: String?          // 右边正在看的那一条
    @Published var picked = Set<String>()
    @Published var showSources = false
    @Published var fetching = Set<String>()  // 正在取回的条目

    private var seq = 0
    private var watching: Task<Void, Never>?

    var item: FeedItem? { current.flatMap { id in items.first { $0.id == id } } }

    func loadAll() async { async let a: Void = loadSources(); async let b: Void = loadItems(); async let c: Void = loadStatus(); _ = await (a, b, c) }
    func loadSources() async {
        if let r = try? await API.get(FeedSourcesOut.self, "feeds/sources") { sources = r.sources; if !from.isEmpty, !sources.contains(where: { $0.id == from }) { from = "" } }
    }
    func loadItems() async {
        seq += 1; let me = seq
        loading = true
        defer { if me == seq { loading = false } }
        var q = ["state": state, "limit": "300"]
        if !from.isEmpty { q["source"] = from }
        let t = query.trimmingCharacters(in: .whitespaces)
        if !t.isEmpty { q["q"] = t }
        do {
            let r = try await API.get(FeedItemsOut.self, "feeds/items", q)
            guard me == seq else { return }
            items = r.items; total = r.total; counts = r.counts; loaded = true
            if from.isEmpty, t.isEmpty { unread = r.counts.new } else { Task { await loadStatus() } }
            let ids = Set(items.map { $0.id })
            picked = picked.intersection(ids)
            if let c = current, !ids.contains(c) { current = nil }
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled || me != seq { return }
            Toast.show(error.localizedDescription, error: true)
        }
    }
    func loadStatus() async {
        guard let s = try? await API.get(FeedStatus.self, "feeds/status") else { return }
        running = s.running; stage = s.stage ?? ""; lastRefresh = s.last_refresh
        if let c = s.counts { unread = c.new; if from.isEmpty, query.isEmpty { counts = c } }
        if running { watch() }
    }
    // 处理：想要、稍后、忽略、放回候选。处理完选中下一条，接着看
    func mark(_ ids: [String], _ to: String) async {
        let ids = ids.filter { !fetching.contains($0) }
        guard !ids.isEmpty else { return }
        let next: String? = {
            guard ids.count == 1, let i = items.firstIndex(where: { $0.id == ids[0] }) else { return nil }
            return items.indices.contains(i + 1) ? items[i + 1].id : (i > 0 ? items[i - 1].id : nil)
        }()
        do {
            _ = try await API.post(FeedAny.self, "feeds/items", body: ["ids": ids, "state": to])
            if ids.count == 1, current == ids[0] { current = next }
            picked.subtract(ids)
            await loadItems()
            if ids.count > 1 { Toast.show("已将 \(ids.count) 条移到「\(Self.name(to))」") }
        } catch { Toast.show(error.localizedDescription, error: true) }
    }
    // 能取回的：有开放获取地址、书库里还没有、也还没取回过
    func fetchable(_ ids: [String]) -> [String] {
        guard state != "fetched", state != "library" else { return [] }
        return items.filter { ids.contains($0.id) && !$0.oa_url.isEmpty && $0.library_id == nil && !fetching.contains($0.id) }.map { $0.id }
    }
    // 取回：下载开放获取的 PDF，作为「加入 PDF」的文献放进阅读器；逐条做，一条可能要十几秒到一分多钟
    func fetch(_ ids: [String]) async {
        let todo = fetchable(ids)
        guard !todo.isEmpty else { return }
        fetching.formUnion(todo)
        var done = 0, converting = 0, dup = 0, problems: [String] = []
        for id in todo {
            do {
                let r = try await API.post(FeedFetched.self, "feeds/items/\(id)/fetch")
                done += 1; if r.converting { converting += 1 }; if r.duplicate { dup += 1 }
            } catch { problems.append(error.localizedDescription) }
            fetching.remove(id)
            if current == id, problems.isEmpty { current = nil }
            picked.remove(id)
            await loadItems()
            if converting > 0 { await Jobs.shared?.refresh(); Jobs.shared?.watch() }
        }
        if todo.count == 1 {
            if let p = problems.first { Toast.show(p, error: true) }
            else { Toast.show(converting > 0 ? "已取回，正在转换" : dup > 0 ? "已取回；这份 PDF 此前已加入" : "已取回") }
        } else {
            let ok = done == 0 ? "" : "已取回 \(done) 条" + (converting > 0 ? "，正在转换" : "")
            let bad = problems.isEmpty ? "" : "\(problems.count) 条未能取回：" + problems[0]
            Toast.show([ok, bad].filter { !$0.isEmpty }.joined(separator: "；"), error: done == 0)
        }
    }
    @discardableResult func addSource(kind: String, value: String, label: String = "") async -> String? {
        var body: [String: Any] = ["kind": kind, "value": value]
        if !label.isEmpty { body["label"] = label }
        do {
            let s = try await API.post(FeedSourceOne.self, "feeds/sources", body: body).source
            await loadSources()
            await refresh(source: s.id)
            return nil
        } catch { return error.localizedDescription }
    }
    func deleteSource(_ s: FeedSource, purge: Bool) async {
        do {
            _ = try await API.send(FeedAny.self, "DELETE", "feeds/sources/\(s.id)" + (purge ? "?purge=1" : ""))
            await loadAll()
        } catch { Toast.show(error.localizedDescription, error: true) }
    }
    func refresh(source: String? = nil) async {
        guard !running else { return }
        do {
            _ = try await API.post(FeedAny.self, "feeds/refresh", body: source.map { ["source": $0] } ?? [:])
            running = true; stage = ""
            watch()
        } catch { Toast.show(error.localizedDescription, error: true) }
    }
    // 抓取在后台做：隔一秒问一次，做完重读列表和来源
    private func watch() {
        guard watching == nil else { return }
        watching = Task {
            defer { watching = nil }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let s = try? await API.get(FeedStatus.self, "feeds/status") else { continue }
                running = s.running; stage = s.stage ?? ""; lastRefresh = s.last_refresh
                if !s.running { break }
            }
            await loadSources(); await loadItems()
            let failed = sources.filter { $0.last_error != nil }.count
            if failed > 0 { Toast.show("\(failed) 个来源未能更新，详见「来源」", error: true) }
        }
    }
    func copyWanted() async {
        do {
            let r = try await API.get(FeedExport.self, "feeds/wanted/export")
            guard r.count > 0 else { Toast.show("待取清单为空"); return }
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(r.text, forType: .string)
            Toast.show("已复制 \(r.count) 条待取文献" + (r.open_access > 0 ? "（其中 \(r.open_access) 条可开放获取）" : ""))
        } catch { Toast.show(error.localizedDescription, error: true) }
    }
    // 「2026-12-10T08:30:00Z」→「12 月 10 日 16:30」
    static func when(_ iso: String?) -> String {
        guard let iso, let d = ISO8601DateFormatter().date(from: iso) ?? { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f.date(from: iso) }() else { return "" }
        let f = DateFormatter(); f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = Calendar.current.isDate(d, equalTo: Date(), toGranularity: .year) ? "M 月 d 日 HH:mm" : "yyyy 年 M 月 d 日"
        return f.string(from: d)
    }
}

// ----- 中栏：候选列表 -----
struct InboxListView: View {
    @EnvironmentObject var store: Store
    @ObservedObject var inbox = Inbox.shared

    var statusLine: String {
        if inbox.running { return inbox.stage.isEmpty ? "正在更新…" : "正在更新：" + inbox.stage }
        if inbox.sources.isEmpty { return "管理来源" }
        let t = Inbox.when(inbox.lastRefresh)
        return "\(inbox.sources.count) 个来源" + (t.isEmpty ? " · 尚未更新" : " · 上次更新 " + t)
    }
    var selection: Binding<Set<String>> {
        Binding(get: { inbox.picked.count > 1 ? inbox.picked : Set(inbox.current.map { [$0] } ?? []) },
                set: { new in
                    if new.count > 1 { inbox.picked = new } else { inbox.picked = []; inbox.current = new.first }
                })
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("收件箱").font(.reading(17, weight: .light)).fontWeight(.bold)
                    Spacer()
                    Button { Task { await inbox.refresh() } } label: { ListName.icon("arrow.clockwise").foregroundStyle(.secondary) }
                        .buttonStyle(.plain).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 4 }.disabled(inbox.running || inbox.sources.isEmpty).help("更新全部来源")
                    Menu {
                        Button("来源…") { inbox.showSources = true }
                        Divider()
                        Picker("只看来源", selection: $inbox.from) {
                            Text("全部来源").tag("")
                            ForEach(inbox.sources) { s in Text(s.label).tag(s.id) }
                        }
                        Divider()
                        Button("复制待取清单") { Task { await inbox.copyWanted() } }.disabled(inbox.counts.wanted == 0)
                    } label: { ListName.icon("ellipsis.circle").foregroundStyle(.secondary) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("更多操作")
                }
                // 状态行本身就是来源的入口：点开增删来源
                Button { inbox.showSources = true } label: {
                    HStack(spacing: 6) {
                        if inbox.running { ProgressView().controlSize(.mini) }
                        Text(statusLine).font(.system(size: 11.5)).foregroundStyle(.secondary).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("管理来源")
                // 六种状态：一排小标签，带各自的条数
                FlowRow(spacing: 5) {
                    ForEach(Inbox.states, id: \.key) { s in
                        let on = inbox.state == s.key
                        Button { inbox.state = s.key } label: {
                            HStack(spacing: 4) {
                                Text(s.name)
                                Text("\(inbox.counts.of(s.key))").monospacedDigit().foregroundStyle(on ? LibraryStyle.paper : Color.secondary)
                            }
                            .font(.system(size: 11.5, weight: on ? .semibold : .regular))
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Capsule().fill(on ? LibraryStyle.accent : Color.primary.opacity(0.06)))
                            .foregroundStyle(on ? LibraryStyle.paper : Color.primary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(on ? .isSelected : [])
                    }
                }
                if let s = inbox.sources.first(where: { $0.id == inbox.from }) {
                    Button { inbox.from = "" } label: {
                        HStack(spacing: 4) { Text("来源：" + s.label); Image(systemName: "xmark").font(.system(size: 8, weight: .semibold)) }
                            .font(.system(size: 11)).padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Capsule().fill(Color.accentColor.opacity(0.14))).foregroundStyle(.tint)
                    }
                    .buttonStyle(.plain).help("取消只看这个来源")
                }
            }
            .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 10)
            Divider()
            List(selection: selection) {
                ForEach(inbox.items) { it in
                    InboxRow(item: it, state: inbox.state, fetching: inbox.fetching.contains(it.id)).tag(it.id)
                        .contextMenu {
                            let ids = inbox.picked.count > 1 && inbox.picked.contains(it.id) ? inbox.items.filter { inbox.picked.contains($0.id) }.map { $0.id } : [it.id]
                            if ids.count > 1 { Text("已选 \(ids.count) 条") }
                            InboxActions(ids: ids, state: inbox.state)
                            if ids.count == 1 {
                                Divider()
                                if let u = URL(string: it.url), !it.url.isEmpty { Button("在浏览器中打开") { NSWorkspace.shared.open(u) } }
                                if let lid = it.library_id { Button("在书库中打开") { store.openPaper(lid, title: it.title) ; store.source = .library } }
                            }
                        }
                }
            }
            .listStyle(.inset).scrollContentBackground(.hidden)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                // 待取：底下一条，把清单复制出去交给下载工具
                if inbox.state == "wanted", inbox.picked.count <= 1, !inbox.items.isEmpty {
                    VStack(spacing: 0) {
                        Divider()
                        let oa = inbox.fetchable(inbox.items.map { $0.id })
                        HStack(spacing: 10) {
                            if !inbox.fetching.isEmpty { ProgressView().controlSize(.mini); Text("正在取回 \(inbox.fetching.count) 条…").font(.system(size: 11)).foregroundStyle(.secondary) }
                            Spacer(minLength: 4)
                            if !oa.isEmpty { Button("取回开放获取的 \(oa.count) 条") { Task { await inbox.fetch(oa) } }.fixedSize().help("下载开放获取的 PDF 并生成阅读稿，不写入书库") }
                            Button("复制待取清单") { Task { await inbox.copyWanted() } }.fixedSize().help("DOI 每行一个，可交给下载工具")
                        }
                        .controlSize(.small).padding(.horizontal, 14).padding(.vertical, 7)
                    }
                    .background(.bar)
                }
                if inbox.picked.count > 1 {
                    VStack(spacing: 0) {
                        Divider()
                        HStack(spacing: 10) {
                            Text("已选 \(inbox.picked.count) 条").font(.system(size: 12, weight: .medium)).lineLimit(1).fixedSize()
                            Spacer(minLength: 4)
                            Menu("操作") { InboxActions(ids: inbox.items.filter { inbox.picked.contains($0.id) }.map { $0.id }, state: inbox.state) }.menuStyle(.borderlessButton).fixedSize()
                            Button("取消选择") { inbox.picked = [] }.fixedSize()
                        }
                        .controlSize(.small).padding(.horizontal, 14).padding(.vertical, 7)
                    }
                    .background(.bar)
                }
            }
            .overlay {
                if inbox.loading && inbox.items.isEmpty { ProgressView() }
                else if inbox.loaded && inbox.items.isEmpty {
                    if inbox.sources.isEmpty {
                        Hint(title: "暂无候选文献")
                    } else if !store.query.isEmpty { Hint(title: "没有符合的条目") }
                    else { Hint(title: inbox.state == "new" ? "没有新的候选" : "暂无条目", text: inbox.state == "new" && inbox.lastRefresh == nil ? "点右上角的更新按钮获取新文献。" : "") }
                }
            }
        }
        .task { inbox.query = store.query; await inbox.loadAll() }
        .onChange(of: inbox.state) { _, _ in inbox.picked = []; inbox.current = nil; Task { await inbox.loadItems() } }
        .onChange(of: inbox.from) { _, _ in inbox.picked = []; Task { await inbox.loadItems() } }
        // 搜索用工具栏上同一个搜索框：停手 0.35 秒后找
        .task(id: store.query) {
            guard store.query != inbox.query else { return }
            try? await Task.sleep(for: .milliseconds(350))
            if Task.isCancelled { return }
            inbox.query = store.query; await inbox.loadItems()
        }
        .sheet(isPresented: $inbox.showSources) { InboxSourcesSheet() }
    }
}

// 能对候选做的处理：列表右键、多选条、详情页共用
struct InboxActions: View {
    let ids: [String]
    let state: String
    @ObservedObject var inbox = Inbox.shared
    var body: some View {
        let oa = inbox.fetchable(ids)
        if !oa.isEmpty { Button(ids.count > 1 ? "取回（\(oa.count) 条可开放获取）" : "取回") { Task { await inbox.fetch(oa) } } }
        if state != "wanted" && state != "library" && state != "fetched" { Button("想要") { Task { await inbox.mark(ids, "wanted") } } }
        if state != "later" && state != "library" && state != "fetched" { Button("稍后处理") { Task { await inbox.mark(ids, "later") } } }
        if state != "ignored" { Button("忽略") { Task { await inbox.mark(ids, "ignored") } } }
        if state != "new" && state != "library" { Button("放回候选") { Task { await inbox.mark(ids, "new") } } }
    }
}

struct InboxRow: View {
    let item: FeedItem
    let state: String
    var fetching = false
    var body: some View {
        let date = item.published.isEmpty ? (item.year.map { $0 > 0 ? String($0) : "" } ?? "") : item.published
        let byline = [item.authors, date].filter { !$0.isEmpty }.joined(separator: " · ")
        let sources = item.sources.map(\.label).filter { !$0.isEmpty }.joined(separator: "、")
        let available = !item.oa_url.isEmpty && state != "fetched" && state != "library"
        VStack(alignment: .leading, spacing: 6) {
            Text(item.title).font(.system(size: 13.5, weight: .medium)).lineSpacing(2)
                .lineLimit(3).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                if !byline.isEmpty { Text(byline).lineLimit(1) }
                Spacer(minLength: 0)
                if fetching {
                    ProgressView().controlSize(.mini).accessibilityLabel("正在取回")
                } else if available {
                    Image(systemName: "lock.open").accessibilityLabel("可开放获取")
                }
            }
            .font(.system(size: 12)).foregroundStyle(.secondary)
        }
        .help([item.title, byline, item.journal, sources, available ? "可开放获取" : ""].filter { !$0.isEmpty }.joined(separator: "\n"))
        .padding(.vertical, 6)
    }
}

// ----- 右边：一条候选的详情 -----
struct InboxDetailView: View {
    @EnvironmentObject var store: Store
    @ObservedObject var inbox = Inbox.shared
    var body: some View {
        if inbox.picked.count > 1 {
            Hint(title: "已选 \(inbox.picked.count) 条", text: "用列表下方的「操作」一起处理。")
        } else if let it = inbox.item {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Kicker(text: it.journal.isEmpty ? nil : it.journal, size: 11)
                    Text(Typo.mix(it.title, size: 24, weight: .bold)).font(.reading(24)).lineSpacing(4).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    VStack(alignment: .leading, spacing: 4) {
                        if !it.authors.isEmpty { Text(it.authors).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
                        Text([it.published.isEmpty ? (it.year.map { $0 > 0 ? String($0) : "" } ?? "") : it.published, (it.doi ?? "").isEmpty ? "" : "DOI " + (it.doi ?? "")].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.system(size: 12)).foregroundStyle(.secondary).textSelection(.enabled)
                        if !it.sources.isEmpty {
                            Text("来自 " + it.sources.map { $0.label }.filter { !$0.isEmpty }.joined(separator: "、")).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    // 处理：一排按钮，当前所在的状态不重复给
                    HStack(spacing: 8) {
                        if let lid = it.library_id {
                            Button("在书库中打开") { store.openPaper(lid, title: it.title); store.source = .library }.buttonStyle(.borderedProminent)
                            if inbox.state != "ignored" { Button("忽略") { Task { await inbox.mark([it.id], "ignored") } } }
                        } else {
                            let busy = inbox.fetching.contains(it.id)
                            if busy { ProgressView().controlSize(.small); Text("正在取回…").font(.system(size: 12)).foregroundStyle(.secondary) }
                            else if !inbox.fetchable([it.id]).isEmpty {
                                if inbox.state == "wanted" { Button("取回") { Task { await inbox.fetch([it.id]) } }.buttonStyle(.borderedProminent).help("下载开放获取的 PDF 并生成阅读稿，不写入书库") }
                                else { Button("取回") { Task { await inbox.fetch([it.id]) } }.help("下载开放获取的 PDF 并生成阅读稿，不写入书库") }
                            }
                            if inbox.state != "wanted" && inbox.state != "fetched" { Button("想要") { Task { await inbox.mark([it.id], "wanted") } }.buttonStyle(.borderedProminent).keyboardShortcut("d", modifiers: []).disabled(busy) }
                            if inbox.state != "later" && inbox.state != "fetched" { Button("稍后处理") { Task { await inbox.mark([it.id], "later") } }.disabled(busy) }
                            if inbox.state != "ignored" { Button("忽略") { Task { await inbox.mark([it.id], "ignored") } }.disabled(busy) }
                            if inbox.state != "new" { Button("放回候选") { Task { await inbox.mark([it.id], "new") } }.disabled(busy) }
                        }
                        Spacer(minLength: 8)
                        if let u = URL(string: it.oa_url), !it.oa_url.isEmpty { Button("开放获取全文") { NSWorkspace.shared.open(u) }.help(it.oa_url) }
                        if let u = URL(string: it.url), !it.url.isEmpty { Button("在浏览器中打开") { NSWorkspace.shared.open(u) }.help(it.url) }
                    }
                    Divider()
                    if it.abstract.isEmpty {
                        Text("该来源未提供摘要。").font(.system(size: 13)).foregroundStyle(.secondary)
                    } else {
                        Text("摘要").font(.system(size: 11, weight: .semibold)).kerning(0.5).foregroundStyle(.secondary)
                        Text(Typo.mix(it.abstract, size: 15)).font(.reading(15)).lineSpacing(6).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    }
                }
                .frame(maxWidth: 680, alignment: .leading)
                .padding(.horizontal, 44).padding(.top, 40).padding(.bottom, 60)
                .frame(maxWidth: .infinity)
            }
        } else if inbox.loaded && !inbox.loading && inbox.sources.isEmpty && inbox.items.isEmpty {
            ContentUnavailableView {
                Label("订阅文献", systemImage: "newspaper")
            } description: {
                Text("关注期刊、作者、关键词或文献引用，新文章会出现在收件箱。")
            } actions: {
                Button("添加来源…") { inbox.showSources = true }.buttonStyle(.borderedProminent)
            }
            .tint(LibraryStyle.accent)
        } else {
            Hint(title: inbox.items.isEmpty ? "收件箱" : "选一条候选", text: inbox.items.isEmpty ? "" : "在这里查看摘要，决定是否收录。")
        }
    }
}

// ----- 来源：增删 -----
struct InboxSourcesSheet: View {
    @ObservedObject var inbox = Inbox.shared
    @Environment(\.dismiss) var dismiss
    @State private var kind = "journal"
    @State private var value = ""
    @State private var label = ""
    @State private var adding = false
    @State private var problem: String?
    @State private var deleting: FeedSource?
    static let kinds: [(key: String, name: String, hint: String)] = [
        ("journal", "期刊", "期刊名或 ISSN"), ("keyword", "检索词", "按整个短语检索"), ("author", "作者", "作者姓名或 ORCID"), ("cites", "引用了某篇", "被引文献的 DOI")]
    var hint: String { Self.kinds.first { $0.key == kind }?.hint ?? "" }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("收件箱的来源").font(.system(size: 15, weight: .semibold))
            Text("每个来源定期检索新发表的文献（数据来自 OpenAlex，期刊在其不可用时改用 Crossref）。发出的只有检索词、期刊名、作者名和 DOI。")
                .font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if inbox.sources.isEmpty {
                Text("尚未添加来源。").font(.system(size: 12.5)).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 18)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(inbox.sources) { s in
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Text(s.kind_label).font(.system(size: 10.5, weight: .medium)).padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(Capsule().fill(Color.primary.opacity(0.07))).foregroundStyle(.secondary).fixedSize()
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(s.label).font(.system(size: 13, weight: .medium)).fixedSize(horizontal: false, vertical: true)
                                    if s.value != s.label { Text(s.value).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
                                    if let e = s.last_error {
                                        Label(e, systemImage: "exclamationmark.triangle").font(.system(size: 11)).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                                    } else {
                                        let t = Inbox.when(s.last_fetch_at)
                                        Text(t.isEmpty ? "尚未更新" : "上次更新 \(t)，新增 \(s.last_new ?? 0) 条").font(.system(size: 11)).foregroundStyle(.tertiary)
                                    }
                                }
                                Spacer(minLength: 8)
                                Button("更新") { Task { await inbox.refresh(source: s.id) } }.disabled(inbox.running)
                                Button("删除…") { deleting = s }
                            }
                            .controlSize(.small).padding(.vertical, 8)
                            Divider()
                        }
                    }
                }
                .frame(maxHeight: 380)
            }
            // 添加
            VStack(alignment: .leading, spacing: 8) {
                Text("添加来源").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Picker("种类", selection: $kind) { ForEach(Self.kinds, id: \.key) { k in Text(k.name).tag(k.key) } }.labelsHidden().fixedSize()
                    TextField(hint, text: $value).textFieldStyle(.roundedBorder).onSubmit { add() }
                }
                HStack(spacing: 8) {
                    TextField("显示名称（可不填）", text: $label).textFieldStyle(.roundedBorder).onSubmit { add() }
                    Button(adding ? "正在添加…" : "添加") { add() }.disabled(adding || value.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if kind == "cites" { Text("书库里的文献可在右键菜单中选「追踪引用这篇的新文献」直接添加。").font(.system(size: 11)).foregroundStyle(.tertiary) }
                if let p = problem { Label(p, systemImage: "exclamationmark.triangle").font(.system(size: 11.5)).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            }
            HStack {
                if inbox.running { ProgressView().controlSize(.small); Text(inbox.stage.isEmpty ? "正在更新…" : "正在更新：" + inbox.stage).font(.system(size: 11.5)).foregroundStyle(.secondary) }
                Spacer()
                Button("更新全部") { Task { await inbox.refresh() } }.disabled(inbox.running || inbox.sources.isEmpty)
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 520)
        .onChange(of: kind) { _, _ in problem = nil }
        .confirmationDialog("删除来源「\(deleting?.label ?? "")」？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
            Button("删除来源", role: .destructive) { if let s = deleting { Task { await inbox.deleteSource(s, purge: false) } } }
            Button("删除来源及其全部条目", role: .destructive) { if let s = deleting { Task { await inbox.deleteSource(s, purge: true) } } }
            Button("取消", role: .cancel) {}
        } message: { Text("只来自该来源、尚未处理的候选会一并删除。已处理的条目（待取、稍后处理、已忽略）默认保留；选第二项则一并删除。") }
    }
    func add() {
        let v = value.trimmingCharacters(in: .whitespaces), l = label.trimmingCharacters(in: .whitespaces)
        guard !v.isEmpty, !adding else { return }
        adding = true; problem = nil
        Task {
            problem = await inbox.addSource(kind: kind, value: v, label: l)
            adding = false
            if problem == nil { value = ""; label = "" }
        }
    }
}

// 一排放不下就折行的小标签
struct FlowRow: SwiftUI.Layout {
    var spacing: CGFloat = 6
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, widest: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > 0, x + s.width > w { x = 0; y += line + spacing; line = 0 }
            x += s.width + spacing; line = max(line, s.height); widest = max(widest, x - spacing)
        }
        return CGSize(width: min(w, widest), height: y + line)
    }
    func placeSubviews(in b: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = b.minX, y = b.minY, line: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > b.minX, x + s.width > b.maxX { x = b.minX; y += line + spacing; line = 0 }
            v.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
            x += s.width + spacing; line = max(line, s.height)
        }
    }
}
