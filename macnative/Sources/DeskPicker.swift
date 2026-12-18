import SwiftUI

/// An independent sheet. Browsing does not change the main list, open a paper
/// or create a document. Only the confirmation button commits the ordered rows.
struct DeskPicker: View {
    @EnvironmentObject private var store: Store
    @Environment(\.dismiss) private var dismiss
    @State private var scope: Scope = .library
    @State private var query = ""
    @State private var recentQuery = ""
    @State private var chosen: [Row] = []
    @State private var page = Page()
    @State private var request = 0

    private enum Scope { case library, recent, selected }

    private struct Page {
        var query: String?
        var rows: [Row] = []
        var offset = 0
        var total = 0
        var loading = true
        var failed = false
    }

    private struct Search: Equatable {
        let text: String
        let request: Int
    }

    private var recentRows: [Row] {
        let term = recentQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return store.recentIds.compactMap { id -> Row? in
            guard let doc = store.docs[id] else { return nil }
            let row = Store.row(doc)
            if term.isEmpty || row.titleHelp.localizedStandardContains(term)
                || doc.paper?.biblio?.authors?.localizedStandardContains(term) == true
                || doc.meta?.authors?.contains(where: { $0.localizedStandardContains(term) }) == true {
                return row
            }
            return nil
        }
    }

    private func unavailable(_ row: Row) -> String? {
        if store.archived.contains(where: { id in
            id == row.docId || (row.paperId != nil && store.docs[id]?.paper?.id == row.paperId)
        }) { return "已归档" }
        if row.state == "done" || row.docId.flatMap({ store.docs[$0]?.read_state }) == "done" { return "已读" }
        if store.isPlanned(row) { return "已在待读" }
        return nil
    }

    var body: some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let eligible = chosen.filter { unavailable($0) == nil }
        VStack(spacing: 0) {
            HStack(spacing: 20) {
                Text("挑选文献").font(.reading(21, weight: .bold)).foregroundStyle(LibraryStyle.ink)
                Spacer()
                Picker("文献来源", selection: $scope) {
                    Text("书库").tag(Scope.library)
                    Text("最近阅读").tag(Scope.recent)
                    Text("已选 \(eligible.count)").tag(Scope.selected)
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 270)
            }
            .padding(.bottom, 16)
            if scope != .selected {
                searchField(scope == .recent ? $recentQuery : $query)
                    .padding(.bottom, 12)
            }
            LibraryStyle.rule.frame(height: 1)
            Group {
                switch scope {
                case .library:
                    libraryResults(term)
                case .recent:
                    if store.sidebarLoading && store.recentIds.isEmpty {
                        ProgressView().controlSize(.small)
                    } else {
                        rows(recentRows, empty: recentQuery.isEmpty ? "还没有最近阅读的文献" : "没有匹配的文献")
                    }
                case .selected:
                    rows(eligible, empty: "还没有选中文献")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            LibraryStyle.rule.frame(height: 1)
            HStack(spacing: 12) {
                if !eligible.isEmpty {
                    Button("清空选择") { chosen.removeAll() }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("加入待读") {
                    if store.addToPlan(eligible) > 0 { dismiss() }
                }
                .buttonStyle(.borderedProminent).disabled(eligible.isEmpty)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 16)
        }
        .padding(24).frame(width: 620, height: 530)
        .background(LibraryStyle.paper).tint(LibraryStyle.accent)
        .task(id: Search(text: term, request: request)) { await load(term) }
    }

    private func searchField(_ text: Binding<String>) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("搜索题名或作者", text: text).textFieldStyle(.plain)
            if !text.wrappedValue.isEmpty {
                Button { text.wrappedValue = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, 11).frame(height: 34)
        .background(LibraryStyle.sheet, in: RoundedRectangle(cornerRadius: 9))
        .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(LibraryStyle.rule) }
    }

    @ViewBuilder private func libraryResults(_ term: String) -> some View {
        if page.query != term || (page.loading && page.rows.isEmpty) {
            ProgressView().controlSize(.small)
        } else if page.failed && page.rows.isEmpty {
            retry
        } else {
            rows(page.rows, empty: term.isEmpty ? "书库中还没有文献" : "没有匹配的文献")
                .id(term)
        }
    }

    private var retry: some View {
        HStack {
            Text("未能载入书库").foregroundStyle(.secondary)
            Button("重试") { request += 1 }
        }
    }

    @ViewBuilder private func rows(_ items: [Row], empty: String) -> some View {
        if items.isEmpty {
            Text(empty).font(.system(size: 14)).foregroundStyle(.secondary)
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(items) { row in
                        choice(row)
                    }
                    if scope == .library {
                        if page.loading {
                            ProgressView().controlSize(.small).padding()
                        } else if page.failed {
                            retry.padding()
                        } else if page.offset < page.total {
                            Button("显示更多") { request += 1 }
                                .buttonStyle(.plain).foregroundStyle(LibraryStyle.accent).padding()
                        }
                    }
                }
                .padding(.trailing, 8)
            }
        }
    }

    private func choice(_ row: Row) -> some View {
        let reason = unavailable(row)
        let index = chosen.firstIndex { $0.sameWork(as: row) }
        return Button {
            if let current = chosen.firstIndex(where: { $0.sameWork(as: row) }) {
                chosen.remove(at: current)
            } else if unavailable(row) == nil {
                chosen.append(row)
            }
        } label: {
            HStack(spacing: 13) {
                if let index, reason == nil {
                    Text("\(index + 1)").monospacedDigit().font(.system(size: 12, weight: .semibold))
                        .minimumScaleFactor(0.65).frame(width: 22, height: 22)
                        .foregroundStyle(LibraryStyle.paper).background(LibraryStyle.accent, in: Circle())
                } else {
                    Circle().strokeBorder(.secondary.opacity(0.4)).frame(width: 22, height: 22)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(row.displayChinese ?? row.title)
                        .font(.system(size: 14, weight: .medium)).lineLimit(2).lineSpacing(2)
                        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    if !row.byline.isEmpty {
                        Text(row.byline).lineLimit(1).font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                if let reason { Text(reason).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize() }
            }
            .padding(.horizontal, 8).padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            .background(LibraryStyle.accent.opacity(index != nil && reason == nil ? 0.08 : 0))
            .overlay(alignment: .bottom) { LibraryStyle.rule.frame(height: 1).padding(.leading, 43) }
        }
        .buttonStyle(.plain).disabled(reason != nil).help(row.titleHelp)
        .accessibilityLabel(row.displayChinese ?? row.title)
        .accessibilityValue(reason ?? index.map { "已选，第 \($0 + 1) 篇" } ?? "未选")
    }

    private func load(_ term: String) async {
        let fresh = page.query != term
        if fresh { page = Page(query: term) }
        page.loading = true
        page.failed = false
        do {
            if fresh && !term.isEmpty { try await Task.sleep(for: .milliseconds(240)) }
            let query = ["q": term, "offset": String(page.offset), "limit": "50"]
            let result = try await API.get(PaperPage.self, "paperlib/papers", query)
            try Task.checkCancellation()
            var seen = Set(page.rows.map(\.id))
            page.rows += result.items.filter { seen.insert($0.id).inserted }.map { Store.row($0) }
            page.offset += result.items.count
            page.total = result.items.isEmpty ? page.offset : result.total
        } catch {
            guard !Task.isCancelled else { return }
            page.failed = true
        }
        page.loading = false
    }
}
