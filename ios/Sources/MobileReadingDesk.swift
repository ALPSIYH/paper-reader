import SwiftUI

/// A checkpoint runs only while the reader is visible. A long gap between events
/// cannot become recorded time when the phone wakes up.
@MainActor final class MobileReadingClock {
    static let shared = MobileReadingClock()
    private var paper: String?
    private var start: Date?
    private var activeUntil = Date.distantPast
    func show(_ id: String, active: Bool) {
        hide()
        paper = id
        if active { resume() }
    }
    func resume() {
        guard let paper else { return }
        let now = Date()
        start = now
        activeUntil = now.addingTimeInterval(90)
        DeskLedger.shared.opened(paper, at: now)
    }
    func checkpoint(engaged: Bool = false) {
        guard let paper, let start else { return }
        let now = Date()
        DeskLedger.shared.record(id: paper, start: start, end: min(now, activeUntil))
        self.start = now
        if engaged { activeUntil = now.addingTimeInterval(90) }
    }
    func pause() { checkpoint(); start = nil }
    func hide() { pause(); paper = nil }
}

struct MobileReadingSession: ViewModifier {
    let paper: String
    @Environment(\.scenePhase) private var phase
    @EnvironmentObject private var speech: SpeechPlayer
    func body(content: Content) -> some View {
        content
            .onAppear { MobileReadingClock.shared.show(paper, active: phase == .active) }
            .onDisappear { MobileReadingClock.shared.hide() }
            .onChange(of: phase) { _, phase in
                if phase == .active { MobileReadingClock.shared.resume() }
                else { MobileReadingClock.shared.pause() }
            }
            .task {
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(15)) } catch { return }
                    MobileReadingClock.shared.checkpoint(engaged: speech.isPlaying && speech.paperID == paper)
                }
            }
    }
}

extension LibraryExperienceStore {
    var readingPlan: ReaderCollection? { collection(MobileIntelligence.deskPlanID) }
    func plan(_ id: String) throws {
        if let list = readingPlan {
            if list.items.contains(id) { remove(id, from: list.id) }
            else { add([id], to: list.id) }
        } else { _ = try create(group: "阅读桌", title: "待读", english: "", items: [id], desk: true) }
    }
}

private extension ReaderWorkspaceStore {
    func allExcerpts() throws -> [ReaderNote] {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        let urls = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        var result = [ReaderNote]()
        for url in urls where url.pathExtension == "json" {
            try Task.checkCancellation()
            let record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: url))
            result.append(contentsOf: record.notes.filter { $0.deletedAt == nil && (!$0.text.isEmpty || $0.anchor?.quote.isEmpty == false) })
        }
        return result.sorted { $0.createdAt > $1.createdAt }
    }
}

private enum Shelf: String, CaseIterable {
    case trail = "足迹", plan = "待读", notes = "摘记", finished = "已读"
}
private enum TrailMetric: String, CaseIterable {
    case count = "篇数", time = "时长", clock = "时段", journal = "期刊"
}
private enum DeskSort: String, CaseIterable {
    case recent = "最近阅读", advanced = "进度优先", title = "按题名"
}

struct MobileReadingDesk<RowContent: View>: View {
    @EnvironmentObject private var experience: LibraryExperienceStore
    @ObservedObject private var ledger = DeskLedger.shared
    let papers: [LibraryPaper]
    let map: [String: LibraryPaper]
    let row: (LibraryPaper) -> RowContent
    let open: (LibraryPaper) -> Void
    let browse: () -> Void
    @State private var shelf = Shelf.trail
    @State private var metric = TrailMetric.count
    @State private var sort = DeskSort.recent
    @State private var period = 7
    @State private var day: Date?
    @State private var hour: Int?
    @State private var journal: String?
    @State private var notes = [ReaderNote]()
    @State private var noteError: String?
    @State private var query = ""
    @State private var searching = false
    @FocusState private var searchFocused: Bool
    @State private var limit = 6
    @State private var adding = false
    @State private var hiddenOnly = false
    @AppStorage("desk.hidden") private var hiddenData = Data()
    private var hidden: Set<String> { (try? JSONDecoder().decode(Set<String>.self, from: hiddenData)) ?? [] }
    private var filtered: Bool { day != nil || hour != nil || journal != nil }
    private func reset() { day = nil; hour = nil; journal = nil; limit = 6 }
    private func matches(_ p: LibraryPaper) -> Bool {
        query.isEmpty || [p.title, p.titleZH, p.authors, p.journal, p.year].contains { $0.localizedStandardContains(query) }
    }
    var body: some View {
        let report = shelf == .trail ? ledger.window(docs: map, archived: [], days: period, today: .now) : nil
        Section {
            Picker("阅读桌", selection: $shelf) {
                ForEach(Shelf.allCases, id: \.self) { Text($0.rawValue) }
            }.pickerStyle(.segmented)
        }
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
        .onChange(of: shelf) { _, _ in reset(); closeSearch(); hiddenOnly = false }
        .onChange(of: period) { _, _ in reset() }
        .onChange(of: metric) { _, _ in reset() }
        .sheet(isPresented: $adding) {
            DeskPlanPicker(papers: papers)
        }
        if let report {
            Section {
                MobileTrailChart(report: report, period: $period, metric: $metric, day: $day, hour: $hour, journal: $journal)
            }
        }
        if shelf == .notes {
            Section {
                search
                let relevant = notes.filter { note in
                    guard let p = map[note.paperID] else { return false }
                    return matches(p) || note.text.localizedStandardContains(query) || note.anchor?.quote.localizedStandardContains(query) == true
                }
                if let noteError { Text(noteError).foregroundStyle(.secondary) }
                else if relevant.isEmpty { Text(query.isEmpty ? "笔记和高亮会收在这里" : "没有匹配的摘记").foregroundStyle(.secondary) }
                ForEach(relevant.prefix(limit), id: \.self) { n in
                    if let p = map[n.paperID] {
                        Button { open(p) } label: {
                            VStack(alignment: .leading, spacing: 7) {
                                HStack {
                                    Label(n.isHighlight ? "高亮" : n.kind == "ai" ? "问答" : "笔记", systemImage: n.isHighlight ? "highlighter" : "text.quote").foregroundStyle(.tint)
                                    Spacer()
                                    Text(n.createdAt, style: .date).foregroundStyle(.secondary)
                                }.font(.caption)
                                if let q = n.anchor?.quote, !q.isEmpty, q != n.text { Text(q).italic().lineLimit(4) }
                                if !n.text.isEmpty { Text(n.text).lineLimit(5) }
                                Text((p.titleZH.isEmpty ? p.title : p.titleZH).paperDisplayTitle).lineLimit(2).font(.footnote).foregroundStyle(.secondary)
                            }.padding(.vertical, 5).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
                more(relevant.count)
            }.task {
                do { notes = try await ReaderWorkspaceStore.shared.allExcerpts(); noteError = nil }
                catch is CancellationError {} catch { noteError = "部分摘记未能读取，请检查本机存储。" }
            }
        } else {
            let rows = shelfRows(report)
            Section {
                if searching || !query.isEmpty { search }
                if rows.isEmpty {
                    if filtered || hiddenOnly || !query.isEmpty { Text("没有符合条件的文献").foregroundStyle(.secondary) }
                    else if shelf == .plan { Button("从书库挑选", systemImage: "plus") { adding = true } }
                    else if shelf == .finished { Text("还没有读完的文献").foregroundStyle(.secondary) }
                    else { Button("浏览书库", systemImage: "books.vertical", action: browse) }
                }
                ForEach(rows.prefix(limit)) { paper in
                    row(paper)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if shelf == .trail {
                                Button(hiddenOnly ? "恢复" : "收起", systemImage: hiddenOnly ? "eye" : "eye.slash") {
                                    var next = hidden
                                    if hiddenOnly { next.remove(paper.id) } else { next.insert(paper.id) }
                                    if let data = try? JSONEncoder().encode(next) { hiddenData = data }
                                }.tint(.indigo)
                            }
                            if shelf == .plan, let list = experience.readingPlan {
                                Button("移出待读", systemImage: "minus.circle", role: .destructive) { experience.remove(paper.id, from: list.id) }
                            }
                        }
                }
                more(rows.count)
            } header: {
                HStack(spacing: 0) {
                    Text(header).font(.headline).foregroundStyle(Color.primary).lineLimit(2)
                    Spacer(minLength: 4)
                    if filtered { Button("全部") { reset() } }
                    if !rows.isEmpty || searching {
                        Button {
                            if searching { closeSearch() }
                            else { searching = true; searchFocused = true }
                        } label: {
                            Image(systemName: searching ? "xmark" : "magnifyingglass")
                                .font(.body.weight(.medium)).frame(width: 44, height: 44).contentShape(Rectangle())
                        }.accessibilityLabel(searching ? "关闭搜索" : "搜索当前列表")
                    }
                    if shelf == .plan {
                        Button { adding = true } label: { Image(systemName: "plus").font(.body).frame(width: 44, height: 44) }
                            .accessibilityLabel("添加待读")
                    } else {
                        Menu {
                            Picker("排序", selection: $sort) { ForEach(DeskSort.allCases, id: \.self) { Text($0.rawValue) } }
                            if shelf == .trail {
                                Toggle("查看已收起", isOn: $hiddenOnly)
                                Toggle("记录前台阅读时长", isOn: $ledger.enabled)
                            }
                        } label: { Image(systemName: "ellipsis.circle").font(.title3).frame(width: 44, height: 44) }
                        .accessibilityLabel("阅读桌选项")
                    }
                }.textCase(nil).padding(.trailing, -10)
            }
        }
    }
    private func closeSearch() {
        searchFocused = false
        query = ""
        searching = false
    }
    private var search: some View {
        HStack {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField(shelf == .notes ? "搜索摘记或文献" : "搜索文献", text: $query)
                .focused($searchFocused).autocorrectionDisabled().submitLabel(.search)
                .onAppear { if searching { searchFocused = true } }
            if !query.isEmpty {
                Button("清空", systemImage: "xmark.circle.fill") { query = ""; searchFocused = true }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
            }
        }.onChange(of: query) { _,_ in limit = 6 }
    }
    @ViewBuilder private func more(_ count: Int) -> some View {
        if count > limit { Button("显示更多 · 还有 \(count - limit) \(shelf == .notes ? "条" : "篇")") { limit += 24 } }
    }
    private var header: String {
        if shelf != .trail { return shelf.rawValue }
        if hiddenOnly { return "已收起" }
        if let day { return day.formatted(.dateTime.month().day()) }
        if let hour { return "\(hour) 时" }
        return journal ?? "最近阅读"
    }
    private func shelfRows(_ report: DeskReport?) -> [LibraryPaper] {
        if shelf == .plan { return (experience.readingPlan?.items ?? []).compactMap { map[$0] }.filter { experience.state(for: $0.id).readState != .done && matches($0) } }
        let omit = hidden
        var dates = [String:Date]()
        if let report {
            for visit in report.detail(day: day, hour: hour, timed: day != nil && metric == .time) {
                guard journal == nil || journal == MobileTrailChart.journalName(visit.row) else { continue }
                dates[visit.id] = visit.opened ?? .distantPast
            }
        }
        if !filtered {
            for (id, state) in experience.records where state.readState != .unread || state.progress > 0 {
                if shelf == .finished && state.readState != .done { continue }
                let date = state.progressAt == .distantPast ? state.updatedAt : state.progressAt
                dates[id] = max(dates[id] ?? .distantPast, date)
            }
        }
        return dates.keys.compactMap { map[$0] }.filter { (shelf != .trail || omit.contains($0.id) == hiddenOnly) && matches($0) }.sorted { a,b in
            switch sort {
            case .title: return a.title.localizedStandardCompare(b.title) == .orderedAscending
            case .advanced:
                let x = experience.state(for:a.id).progress, y = experience.state(for:b.id).progress
                if x != y { return x > y }
            case .recent: break
            }
            return dates[a.id] == dates[b.id] ? a.id < b.id : (dates[a.id] ?? .distantPast) > (dates[b.id] ?? .distantPast)
        }
    }
}

private struct DeskPlanPicker: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var experience: LibraryExperienceStore
    let papers: [LibraryPaper]
    @State private var query = ""
    @State private var searchPage: LibrarySearch.TitleQuery.Page?
    @State private var error: String?
    var body: some View {
        let request = LibrarySearch.TitleQuery(text: query, scope: .plan, papers: papers)
        let found = searchPage?.request == request ? searchPage?.matches : nil
        NavigationStack {
            List(query.isEmpty ? papers : (found ?? [])) { p in
                Button {
                    do { try experience.plan(p.id) } catch { self.error = error.localizedDescription }
                } label: {
                    HStack {
                        Text((p.titleZH.isEmpty ? p.title : p.titleZH).paperDisplayTitle).lineLimit(3).foregroundStyle(.primary)
                        Spacer()
                        Image(systemName: experience.readingPlan?.items.contains(p.id) == true ? "checkmark.circle.fill" : "plus.circle").font(.title2)
                    }.contentShape(Rectangle())
                }
            }
            .overlay { if !query.isEmpty && found == nil { ProgressView() } }
            .task(id: request) {
                guard !query.isEmpty else { searchPage = nil; return }
                guard searchPage?.request != request, let page = await request.search(), !Task.isCancelled else { return }
                searchPage = page
            }
            .searchable(text: $query, prompt: "题名或作者").navigationTitle("添加待读")
            .toolbar { Button("完成") { dismiss() } }
            .alert("未能更新待读", isPresented: .constant(error != nil)) { Button("好") { error = nil } } message: { Text(error ?? "") }
        }
    }
}

private struct MobileTrailChart: View {
    let report: DeskReport
    @Binding var period: Int
    @Binding var metric: TrailMetric
    @Binding var day: Date?
    @Binding var hour: Int?
    @Binding var journal: String?
    @Environment(\.dynamicTypeSize) private var type
    private var jade: Color { ReaderPalette.ink }
    private var bars: [Double] {
        if metric == .clock { return report.hours.map(Double.init) }
        return report.days.map { metric == .time ? $0.seconds : Double($0.count) }
    }
    static func journalName(_ p: LibraryPaper) -> String { p.journal.isEmpty ? "其他来源" : p.journal }
    private var sources: [(name: String, count: Int)] {
        Dictionary(grouping: report.detail(), by: { Self.journalName($0.row) }).map { ($0.key, $0.value.count) }
            .sorted { $0.1 == $1.1 ? $0.0 < $1.0 : $0.1 > $1.1 }
    }
    private func label(_ index: Int) -> String {
        if metric == .clock { return "\(index)时" }
        guard report.days.indices.contains(index) else { return "" }
        return report.days[index].date.formatted(period == 7 ? .dateTime.weekday(.short) : .dateTime.day())
    }
    private var activeIndex: Int? {
        if metric == .clock { return hour }
        return report.days.firstIndex { $0.date == day }
    }
    private var number: String {
        if let i = activeIndex, bars.indices.contains(i) {
            let amount = metric == .time ? DeskReport.duration(bars[i]) : "\(Int(bars[i])) 篇"
            return label(i) + " · " + amount
        }
        if metric == .time { return DeskReport.duration(report.seconds) }
        return "\(report.unique) 篇"
    }
    private func choose(_ i: Int) {
        if metric == .clock { hour = hour == i ? nil : i }
        else if report.days.indices.contains(i) { day = day == report.days[i].date ? nil : report.days[i].date }
    }
    private var metricTitle: String {
        switch metric {
        case .count: return "阅读篇数"
        case .clock: return "打开时段"
        case .time: return "阅读时长"
        case .journal: return "期刊分布"
        }
    }
    private var selectors: some View {
        let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) :
            AnyLayout(HStackLayout(spacing: 10))
        return layout {
            Menu {
                Picker("本机足迹", selection: $metric) {
                    ForEach(TrailMetric.allCases, id: \.self) { Text($0.rawValue) }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "sun.horizon.fill").symbolRenderingMode(.palette)
                        .foregroundStyle(ReaderPalette.ink, ReaderPalette.ochre)
                    Text(metricTitle)
                    Image(systemName: "chevron.down").font(.caption2.weight(.bold))
                }.font(.subheadline.weight(.semibold))
                    .foregroundStyle(jade).frame(minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("本机足迹，\(metricTitle)")
            .frame(maxWidth: .infinity, alignment: .leading)
            Picker("时间范围", selection: $period) {
                Text("7 天").tag(7)
                Text("30 天").tag(30)
            }.pickerStyle(.segmented).frame(maxWidth: type.isAccessibilitySize ? .infinity : 124)
        }
    }
    private var noReadings: Bool {
        metric == .time ? report.seconds == 0 : report.unique == 0
    }
    private var emptyMessage: String {
        if metric == .time { return "本机暂无计时记录" }
        return "本机暂无阅读足迹"
    }
    private var summary: some View {
        let days = report.days.filter { $0.count > 0 || $0.seconds > 0 }.count
        let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 5)) :
            AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 10))
        return layout {
            Text(number).font(.system(.title2, design: .rounded, weight: .bold))
                .monospacedDigit().foregroundStyle(jade).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if activeIndex == nil {
                let total = metric == .time ? "\(report.unique) 篇" : DeskReport.duration(report.seconds)
                Text(total == "—" ? "读了 \(days) 天" : "读了 \(days) 天 · \(total)")
                    .font(.footnote).foregroundStyle(ReaderPalette.secondary)
            }
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            selectors
            if noReadings {
                HStack(spacing: 4) {
                    Text(emptyMessage).font(.subheadline.weight(.medium)).foregroundStyle(ReaderPalette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if !type.isAccessibilitySize {
                        DeskSunrise().frame(width: 96, height: 53).accessibilityHidden(true)
                    }
                }.padding(.bottom, 3)
            } else if metric == .journal {
                summary
                ForEach(sources.prefix(5), id: \.name) { item in
                    Button { journal = journal == item.name ? nil : item.name } label: {
                        VStack(spacing: 5) {
                            HStack { Text(item.name).lineLimit(1); Spacer(); Text("\(item.count)") }.font(.footnote).foregroundStyle(.primary)
                            ProgressView(value: Double(item.count), total: Double(max(1,report.unique))).tint(journal == nil || journal == item.name ? jade : .gray)
                        }
                    }.buttonStyle(.plain)
                }
            } else {
                summary
                let data = bars
                let high = max(data.max() ?? 0, 1)
                HStack(alignment: .bottom, spacing: period == 7 && metric != .clock ? 6 : 2) {
                    ForEach(data.indices, id: \.self) { i in
                        Button { choose(i) } label: {
                            VStack(spacing: 7) {
                                ZStack(alignment: .bottom) {
                                    RoundedRectangle(cornerRadius: 5).fill(ReaderPalette.wash).frame(height: 58)
                                    RoundedRectangle(cornerRadius: 5).fill(jade.opacity(activeIndex == nil || activeIndex == i ? 1 : 0.28).gradient)
                                        .frame(height: data[i] == 0 ? 0 : max(4, 58 * data[i] / high))
                                }
                                if data.count == 7 && !type.isAccessibilitySize {
                                    Text(label(i)).font(.caption.weight(activeIndex == i ? .bold : .regular))
                                        .foregroundStyle(activeIndex == i ? ReaderPalette.ink : ReaderPalette.secondary)
                                        .lineLimit(1).minimumScaleFactor(0.72)
                                }
                            }.frame(maxWidth: .infinity).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        .accessibilityLabel(label(i))
                        .accessibilityValue(metric == .time ? DeskReport.duration(data[i]) : "\(Int(data[i])) 篇")
                    }
                }
                if data.count > 7 || type.isAccessibilitySize {
                    HStack { Text(label(0)); Spacer(); Text(label(data.count/2)); Spacer(); Text(label(data.count-1)) }.font(.caption).foregroundStyle(.secondary)
                }
            }
            if report.days.contains(where: \.damaged) { Text("部分日期的记录未能读取").font(.caption).foregroundStyle(.secondary) }
        }.padding(.bottom, 6)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("本机阅读足迹")
    }
}

/// Two open pages meet at the horizon. No chart marks until the first local visit.
private struct DeskSunrise: View {
    var body: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 100, y: size.height / 56)
            context.fill(Path(ellipseIn: CGRect(x: 37, y: 5, width: 26, height: 26)),
                         with: .color(Color(red: 0.96, green: 0.72, blue: 0.36)))
            for right in [false, true] {
                var half = context
                if right {
                    half.translateBy(x: 100, y: 0)
                    half.scaleBy(x: -1, y: 1)
                }
                for depth in [7.0, 3.5, 0.0] {
                    var page = Path()
                    page.move(to: CGPoint(x: 50, y: 30 + depth))
                    page.addQuadCurve(to: CGPoint(x: 10 - depth, y: 15 + depth),
                                      control: CGPoint(x: 32, y: 14 + depth))
                    page.addLine(to: CGPoint(x: 10 - depth, y: 37 + depth))
                    page.addQuadCurve(to: CGPoint(x: 50, y: 45 + depth),
                                      control: CGPoint(x: 29, y: 36 + depth))
                    page.closeSubpath()
                    half.fill(page, with: .color(depth > 0 ? ReaderPalette.ink : ReaderPalette.wash))
                    half.stroke(page, with: .color(depth > 0 ? ReaderPalette.wash : ReaderPalette.ink),
                                style: StrokeStyle(lineWidth: 1.6, lineJoin: .round))
                }
                for y in [22.0, 27.0] {
                    var rule = Path()
                    rule.move(to: CGPoint(x: 17, y: y))
                    rule.addQuadCurve(to: CGPoint(x: 41, y: y + 7), control: CGPoint(x: 31, y: y + 1))
                    half.stroke(rule, with: .color(ReaderPalette.ink.opacity(0.65)), lineWidth: 1.4)
                }
            }
        }
    }
}
