import SwiftUI

enum LibraryFilterPage: String, CaseIterable, Identifiable {
    case tags = "标签", methods = "研究方法", projects = "所属项目"
    case types = "类型", years = "年份", content = "已有内容", basic = "阅读与显示"

    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .tags: "tag"
        case .methods: "point.3.connected.trianglepath.dotted"
        case .projects: "briefcase"
        case .types: "doc.on.doc"
        case .years: "calendar"
        case .content: "doc.text.magnifyingglass"
        case .basic: "slider.horizontal.3"
        }
    }
    var mode: String? {
        switch self {
        case .tags: "tags"
        case .methods: "methods"
        case .projects: "projects"
        default: nil
        }
    }
    @MainActor var key: ReferenceWritableKeyPath<Store, [String]>? {
        switch self {
        case .tags: \.libTags
        case .methods: \.libMethods
        case .projects: \.libProjects
        case .types: \.libTypes
        case .years: \.libYears
        case .content: \.libHas
        case .basic: nil
        }
    }
    @MainActor func count(in store: Store) -> Int {
        if let key { return store[keyPath: key].count }
        return [!store.libRead.isEmpty, !store.flagFilter.isEmpty, store.rateFilter != 0].filter { $0 }.count
    }
    @MainActor func options(_ store: Store, search: String) -> [Facets.Item] {
        let items: [Facets.Item]
        switch self {
        case .types: items = store.types
        case .years: items = store.years
        case .tags: items = store.tagFacets
        case .methods: items = store.methodFacets
        case .projects: items = store.projectFacets
        case .content:
            items = Store.hasNames.map { .init(value: $0.key, count: store.hasCounts[$0.key] ?? 0, label: $0.name) }
        case .basic: return []
        }
        // Preserve row order while checking adjacent values. A saved value absent
        // from a refreshed catalog must still be visible and removable.
        let chosen = key.map { store[keyPath: $0] } ?? []
        let known = Set(items.map(\.value))
        let absent = chosen.filter { !known.contains($0) }.map { Facets.Item(value: $0, count: nil, label: nil) }
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return items + absent }
        return (items + absent).filter {
            $0.value.localizedCaseInsensitiveContains(term) || $0.label?.localizedCaseInsensitiveContains(term) == true
        }
    }
}

struct LibraryFilterPanel: View {
    @EnvironmentObject private var store: Store
    let source: Source
    let countLabel: String
    @Binding var page: LibraryFilterPage
    @Binding var rowMode: String
    let close: () -> Void
    @State private var search = ""

    private var library: Bool { source == .library }
    private var canReset: Bool { store.filtered(for: source) || (library && (store.libAny || !store.libAll.isEmpty)) }
    private var loading: Bool { store.loading || countLabel.hasSuffix("…") }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("筛选").font(.title3.weight(.semibold))
                if loading {
                    ProgressView().controlSize(.small)
                    Text("更新中").foregroundStyle(.secondary)
                } else {
                    Text("\(countLabel) 篇").font(.headline).monospacedDigit().foregroundStyle(LibraryStyle.accent)
                        .accessibilityIdentifier("library.filters.matches")
                }
                Spacer()
                Button("重置") { store.clearAllFilters(keepCollection: true); search = "" }
                    .buttonStyle(.link).disabled(!canReset)
                    .help("清除筛选条件，保留搜索、当前清单和显示方式")
                Button("完成", action: close).buttonStyle(.borderedProminent)
            }.padding(.horizontal, 16).frame(height: 50)
            Divider()
            if library {
                HStack(spacing: 0) {
                    sidebar
                    Divider()
                    if let key = page.key {
                        choices(key).id(page)
                    } else { preferences }
                }
            } else { preferences }
            Divider()
            HStack(spacing: 8) {
                if store.filtered(for: source) {
                    Text(library ? "已选 \(store.selectedFilterCount)" : "已选")
                        .font(.callout.weight(.medium)).foregroundStyle(.secondary).monospacedDigit()
                    FilterChips(source: source)
                } else {
                    Text("未选择筛选条件").foregroundStyle(.secondary)
                    Spacer()
                }
            }.frame(height: 42).padding(.horizontal, 16)
        }
        .frame(width: library ? 550 : 390, height: library ? 480 : 405)
        .background(LibraryStyle.sheet)
        .tint(LibraryStyle.accent)
        .onExitCommand(perform: close)
    }

    private var sidebar: some View {
        VStack(spacing: 4) {
            ForEach(LibraryFilterPage.allCases) { section in
                if section == .basic { Divider().padding(.vertical, 5) }
                let selected = page == section
                let count = section.count(in: store)
                Button {
                    if !selected { search = ""; page = section }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: section.symbol).frame(width: 17)
                        Text(section.rawValue)
                        Spacer(minLength: 2)
                        if count > 0 { Text("\(count)").font(.caption.weight(.semibold)).monospacedDigit() }
                    }
                    .font(.system(size: 13, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? LibraryStyle.accent : LibraryStyle.ink)
                    .padding(.horizontal, 9).frame(height: 34)
                    .background(selected ? LibraryStyle.accent.opacity(0.13) : .clear, in: RoundedRectangle(cornerRadius: 8))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("library.filters." + section.rawValue)
            }
            Spacer(minLength: 0)
        }.padding(10).frame(width: 151).background(LibraryStyle.sidebar)
    }

    private func logic(_ label: String, all: Binding<Bool>) -> some View {
        HStack {
            Text(label).font(.headline).foregroundStyle(LibraryStyle.ink)
            Spacer()
            Picker(label, selection: all) {
                Text("全部 (AND)").tag(true)
                Text("任一 (OR)").tag(false)
            }
            .labelsHidden().pickerStyle(.segmented).frame(width: 194)
            .accessibilityLabel(label)
        }
    }

    private func choices(_ key: ReferenceWritableKeyPath<Store, [String]>) -> some View {
        let options = page.options(store, search: search)
        let chosen = Set(store[keyPath: key])
        return VStack(alignment: .leading, spacing: 10) {
            logic("不同条件组", all: Binding(get: { !store.libAny }, set: { store.libAny = !$0 }))
                .help("组合标签、研究方法、所属项目、类型、年份和已有内容。搜索、当前范围、阅读状态、旗标与等级始终生效。")
            Divider()
            if let mode = page.mode {
                logic(page.rawValue + "组内", all: Binding(
                    get: { store.libAll.contains(mode) }, set: { store.matchAll(mode, $0) }))
            } else {
                HStack {
                    Text(page.rawValue).font(.headline)
                    Spacer()
                    Text(page == .content ? "同时满足" : "匹配任一项").foregroundStyle(.secondary)
                }.frame(height: 24)
            }
            if !store.libRole.isEmpty && page == .projects {
                Text("角色限定为「\(store.libRole)」。更改项目将清除角色限定。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if page != .content {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("查找" + page.rawValue, text: $search).textFieldStyle(.plain)
                        .accessibilityIdentifier("library.filters.search")
                    if !search.isEmpty {
                        Button("清除查找", systemImage: "xmark.circle.fill") { search = "" }
                            .buttonStyle(.plain).labelStyle(.iconOnly).foregroundStyle(.secondary)
                    }
                }.padding(.horizontal, 9).frame(height: 29)
                    .background(Color.secondary.opacity(0.09), in: RoundedRectangle(cornerRadius: 7))
            }
            HStack {
                Text(page == .content ? "当前检索结果" : "全库篇数").foregroundStyle(.secondary)
                Spacer()
                if !chosen.isEmpty {
                    Button("清除本组 · \(chosen.count)") {
                        if page == .projects { store.libRole = "" }
                        store[keyPath: key] = []
                    }.buttonStyle(.link)
                }
            }.font(.caption)
            ScrollView {
                LazyVStack(spacing: 2) {
                    if options.isEmpty {
                        Text(search.isEmpty ? "暂无可选项" : "没有匹配的选项")
                            .foregroundStyle(.secondary).padding(.top, 24)
                    }
                    ForEach(options, id: \.value) { item in
                        option(item, key: key, checked: chosen.contains(item.value))
                    }
                }
            }.id(search).frame(maxWidth: .infinity, maxHeight: .infinity)
        }.padding(16)
    }

    private func option(_ item: Facets.Item, key: ReferenceWritableKeyPath<Store, [String]>, checked: Bool) -> some View {
        let label = item.label ?? item.value
        return Button { store.toggle(key, item.value) } label: {
            HStack(spacing: 9) {
                Image(systemName: checked ? "checkmark.square.fill" : "square")
                    .foregroundStyle(checked ? LibraryStyle.accent : Color.secondary)
                Text(label).lineLimit(2).multilineTextAlignment(.leading)
                Spacer(minLength: 6)
                if let count = item.count {
                    Text(count.formatted()).font(.callout).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
            .background(checked ? LibraryStyle.accent.opacity(0.09) : .clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(label)
        .accessibilityLabel(label).accessibilityValue(checked ? "已选" : "未选")
        .accessibilityAddTraits(checked ? .isSelected : [])
    }

    private var preferences: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("阅读状态").font(.headline)
                if library {
                    Picker("阅读状态", selection: $store.libRead) {
                        Text("全部").tag(""); Text("未读").tag("unread"); Text("在读").tag("reading"); Text("已读").tag("done")
                    }.labelsHidden().pickerStyle(.segmented)
                } else {
                    Picker("阅读状态", selection: $store.listRead) {
                        Text("全部").tag(0); Text("未读").tag(1); Text("在读").tag(2); Text("已读").tag(3)
                    }.labelsHidden().pickerStyle(.segmented)
                }
                Text("等级").font(.headline)
                Picker("等级", selection: $store.rateFilter) {
                    Text("全部").tag(0); Text("已定级").tag(1); Text("重要及以上").tag(2); Text("仅核心").tag(3)
                }.labelsHidden().pickerStyle(.segmented)
                Picker("旗标", selection: $store.flagFilter) {
                    Text("全部").tag("")
                    ForEach(Flags.all, id: \.key) { f in Label { Text(f.name) } icon: { Flags.dot(f.color) }.tag(f.key) }
                }
                Divider()
                if library {
                    Picker("排序", selection: $store.libSort) {
                        if store.query.isEmpty { Text("年份（新→旧）").tag("") }
                        else { Text("相关度").tag(""); Text("年份（新→旧）").tag("year_desc") }
                        Text("年份（旧→新）").tag("year_asc"); Text("题名").tag("title")
                        Text("入库时间（新→旧）").tag("added"); Text("等级（高→低）").tag("rating")
                    }
                } else {
                    Picker("排序", selection: Binding(get: { store.listByRate ? 1 : store.listByRead ? 2 : 0 },
                                                   set: { store.listByRate = $0 == 1; store.listByRead = $0 == 2 })) {
                        Text(source == .recent ? "最近阅读" : "清单顺序").tag(0); Text("等级（高→低）").tag(1)
                        if source != .recent { Text("最近阅读").tag(2) }
                    }
                }
                Picker("列表显示", selection: $rowMode) {
                    Text("原文题名").tag("original"); Text("中文题名优先").tag("chinese"); Text("完整信息").tag("full")
                }
            }.padding(18)
        }
    }
}
