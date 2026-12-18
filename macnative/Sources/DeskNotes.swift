import SwiftUI

/// Keep the filters when opening a document and returning to the desk. Neither
/// the search terms nor the user's excerpts belong in persistent preferences.
@MainActor
final class DeskNotesState: ObservableObject {
    static let pageSize = 24
    static let maxResults = 500      // notes/search returns a prefix, without an offset
    @Published var query = "" { didSet { limit = Self.pageSize } }
    @Published var kind = "" { didSet { limit = Self.pageSize } }
    @Published private(set) var limit = pageSize

    func showMore() { limit = min(limit + Self.pageSize, Self.maxResults) }
}

struct DeskNotes: View {
    @EnvironmentObject private var store: Store

    var body: some View {
        DeskNotesList(state: store.deskNotesState) { hit in
            // A lost anchor can still carry a stale numeric block. Never jump
            // to it, or let an old resume / PDF request override this choice.
            store.deskOpening = nil
            store.pageJump = nil
            store.noteJump = hit.deskBlock.map { (doc: hit.doc_id, b: $0) }
            if let doc = store.docs[hit.doc_id] {
                store.selection = Store.row(doc)
            } else {
                store.selection = Row(id: hit.doc_id, title: hit.doc_title ?? hit.doc_id,
                                      titleZh: nil, byline: "", journal: nil, hasPDF: false,
                                      hasDraft: true, hasSummary: false, state: nil, progress: 0,
                                      paperId: nil, docId: hit.doc_id)
            }
        }
    }
}

private extension NoteHit {
    var deskBlock: Int? {
        guard anchor?.moved != "lost", let b = anchor?.b, b >= 0 else { return nil }
        return b
    }
}

private struct DeskNotesList: View {
    @ObservedObject var state: DeskNotesState
    let open: (NoteHit) -> Void

    private struct Filter: Equatable {
        let query: String
        let kind: String
        var active: Bool { !query.isEmpty || !kind.isEmpty }
    }
    private struct Request: Equatable {
        let filter: Filter
        let limit: Int
        let revision: Int
    }
    @State private var revision = 0
    @State private var displayed: Request?
    @State private var failed: Request?
    @State private var results: NoteHits?

    var body: some View {
        let filter = Filter(query: state.query.trimmingCharacters(in: .whitespacesAndNewlines), kind: state.kind)
        let request = Request(filter: filter, limit: state.limit, revision: revision)
        VStack(alignment: .leading, spacing: 0) {
            controls.padding(.bottom, 8)
            if displayed?.filter == filter, let results {
                LazyVStack(spacing: 0) {
                    ForEach(results.items) { hit in
                        DeskNoteRow(hit: hit) { open(hit) }
                    }
                }
            }
            if failed == request {
                VStack(spacing: 10) {
                    Text("暂时无法读取摘记").foregroundStyle(.secondary)
                    Button("重试") { revision += 1 }
                }
                .frame(maxWidth: .infinity).padding(.vertical, 32)
            } else if displayed != request {
                ProgressView().controlSize(.small).accessibilityLabel("正在查找摘记")
                    .frame(maxWidth: .infinity).padding(.vertical, 24)
            } else if let results {
                if results.items.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: filter.active ? "magnifyingglass" : "highlighter").font(.title)
                        Text(filter.active ? "没有找到匹配的摘记" : "你的高亮和笔记会显示在这里")
                        if filter.active {
                            Button("显示全部") { state.query = ""; state.kind = "" }
                                .buttonStyle(.plain).foregroundStyle(LibraryStyle.accent)
                        }
                    }
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 54)
                } else if results.total > results.items.count {
                    Group {
                        if state.limit < DeskNotesState.maxResults {
                            Button("查看更多") { state.showMore() }
                                .buttonStyle(.plain).foregroundStyle(LibraryStyle.accent)
                        } else {
                            Text("已显示最近 \(results.items.count) 条，可用关键词查找更早的摘记。")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 18)
                }
            }
        }
        .task(id: request) {
            failed = nil
            do {
                if !filter.query.isEmpty, filter.query != displayed?.filter.query {
                    try await Task.sleep(for: .milliseconds(240))
                }
                let hits = try await API.get(NoteHits.self, "notes/search", [
                    "q": filter.query, "kind": filter.kind, "limit": String(request.limit)
                ])
                try Task.checkCancellation()
                results = hits
                displayed = request
            } catch {
                if !Task.isCancelled { failed = request }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: SyncCenter.landed)) { notice in
            if let change = notice.object as? SyncLanding, !change.docs.isEmpty { revision += 1 }
        }
    }

    private var controls: some View {
        HStack(spacing: 12) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索摘记", text: $state.query).textFieldStyle(.plain)
                    .help("在笔记、高亮、文献题名和章节名中查找")
                if !state.query.isEmpty {
                    Button { state.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("清除关键词")
                }
            }
            .padding(.horizontal, 10).frame(minWidth: 122).frame(height: 30)
            .background(LibraryStyle.rule.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
            ViewThatFits(in: .horizontal) {
                kinds.pickerStyle(.segmented).frame(width: 160)
                kinds.pickerStyle(.menu).fixedSize()
            }
        }
    }

    private var kinds: some View {
        Picker("摘记类型", selection: $state.kind) {
            Text("全部").tag("")
            Text("笔记").tag("note")
            Text("高亮").tag("highlight")
        }.labelsHidden()
    }
}

private struct DeskNoteRow: View {
    let hit: NoteHit
    let open: () -> Void
    @State private var hovered = false
    @State private var expanded = false

    private var title: String {
        let name = Row.displayTitle(hit.doc_title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "未命名文献" : name
    }
    private var action: String { hit.deskBlock == nil ? "打开文献" : "回到原文" }
    private var kind: String { hit.isHighlight ? "高亮" : hit.kind == "ai" ? "AI 笔记" : "笔记" }

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 7) {
                    Image(systemName: hit.isHighlight ? "highlighter" : hit.kind == "ai" ? "bubble.left" : "note.text")
                        .foregroundStyle(hit.isHighlight ? Color.orange : LibraryStyle.accent)
                        .accessibilityLabel(kind).help(kind)
                    Text(title).fontWeight(.medium).foregroundStyle(LibraryStyle.accent)
                        .lineLimit(expanded ? nil : 2).fixedSize(horizontal: false, vertical: true)
                        .help([title, hit.sec ?? ""].filter { !$0.isEmpty }.joined(separator: "\n"))
                    Spacer(minLength: 0)
                    Text(Inbox.when(hit.created_at)).foregroundStyle(.secondary).fixedSize()
                }
                .font(.system(size: 12))
                if !hit.isHighlight, let quote = hit.anchor?.t, !quote.isEmpty, quote != hit.text {
                    ReadingQuote(text: quote)
                }
                Text(verbatim: hit.text).font(.reading(15)).foregroundStyle(LibraryStyle.ink)
                    .lineSpacing(4).lineLimit(expanded ? nil : 4).fixedSize(horizontal: false, vertical: true)
                if let moved = hit.anchor?.moved {
                    Text(moved == "lost" ? "原段落已无法定位" : "原文有修改，保留原摘录")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.leading)
            .padding(.vertical, 17).frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background { RoundedRectangle(cornerRadius: 9).fill(LibraryStyle.accent.opacity(hovered ? 0.055 : 0)).padding(.horizontal, -9) }
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityHint(action)
        .contextMenu {
            Button(action, action: open)
            Button(expanded ? "收起摘记" : "展开摘记") { expanded.toggle() }
            Divider()
            Button("复制摘记") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(hit.text, forType: .string)
            }
        }
        .overlay(alignment: .bottom) { LibraryStyle.rule.frame(height: 1) }
    }
}
