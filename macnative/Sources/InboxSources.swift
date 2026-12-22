import SwiftUI
import enum ReaderCore.ResearchCatalog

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
            Text("手动更新时，期刊刊号通过 Crossref 检索，其余来源通过 OpenAlex 检索。多个 ISSN 可用逗号分隔。")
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
                                    let preference = ResearchCatalog.abstractPreference(kind:s.kind,value:s.value)
                                    let detail = [s.value != s.label ? s.value : nil, preference].compactMap { $0 }.joined(separator:" · ")
                                    if !detail.isEmpty { Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
                                    if let e = s.last_error {
                                        Label(e, systemImage: "exclamationmark.triangle").font(.system(size: 11)).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                                    } else {
                                        let t = Inbox.when(s.last_fetch_at)
                                        Text(t.isEmpty ? "尚未更新" : "上次更新 \(t)，新增 \(s.last_new ?? 0) 条").font(.system(size: 11)).foregroundStyle(.tertiary)
                                    }
                                }
                                Spacer(minLength: 8)
                                Button("更新") { Task { await inbox.refresh(source: s.id) } }.disabled(inbox.running)
                                Button("删除…") { deleting = s }.disabled(inbox.running)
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
                    Button(adding ? "正在添加…" : "添加") { add() }.disabled(inbox.running || adding || value.trimmingCharacters(in: .whitespaces).isEmpty)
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
        .confirmationDialog("取消订阅「\(deleting?.label ?? "")」？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
            Button("取消订阅", role: .destructive) { if let s = deleting { Task { await inbox.deleteSource(s) } } }
            Button("取消", role: .cancel) {}
        } message: { Text("不再更新这个来源，保留已收录的题录。") }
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
