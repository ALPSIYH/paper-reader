import SwiftUI

private struct DeskSlice: Identifiable {
    let id: String
    let name: String
    let rows: [Row]
}

private enum DeskBreakdown: String, CaseIterable {
    case source = "来源", topic = "主题", project = "项目"

    func slices(_ rows: [Row], groups: [DeskGroup]) -> [DeskSlice] {
        var result: [DeskSlice] = []
        var rest = [Row]()
        if self == .source {
            for (key, works) in Dictionary(grouping: rows, by: { $0.journal?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }) {
                if key.isEmpty { rest = works }
                else { result.append(DeskSlice(id: key, name: key, rows: works)) }
            }
        } else {
            var assigned = Set<String>()
            for group in groups where group.kind == (self == .topic ? "topic" : "project") {
                let works = rows.filter { group.paperIDs.contains($0.paperId ?? "") }
                guard !works.isEmpty else { continue }
                assigned.formUnion(works.map(\.id))
                result.append(DeskSlice(id: group.id, name: group.name, rows: works))
            }
            rest = rows.filter { !assigned.contains($0.id) }
        }
        result.sort {
            if $0.rows.count != $1.rows.count { return $0.rows.count > $1.rows.count }
            if $0.name == $1.name { return $0.id < $1.id }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        if !rest.isEmpty {
            result.append(DeskSlice(id: "other:", name: self == .source ? "来源未标注" : "未归入\(rawValue)", rows: rest))
        }
        return result
    }
}

struct DeskInsights<Continuation: View>: View {
    let width: CGFloat
    @EnvironmentObject private var store: Store
    @ObservedObject private var ledger = DeskLedger.shared
    @StateObject private var categories = DeskCategories()
    @State private var period = 7
    @State private var today = Date()
    @State private var timed = false
    @State private var day: Date?
    @State private var hour: Int?
    @ViewBuilder var continuation: (DeskReport, Bool) -> Continuation
    @State private var breakdown = DeskBreakdown.source
    @State private var expanded = false
    @State private var selected: DeskSlice?
    @State private var chosen: Row?
    @State private var limit = 5

    private var works: [Row] {
        let gone = Set(store.archived)
        let eligible = store.docs.values.filter {
            !gone.contains($0.id) && ($0.read_state == "reading" || $0.read_state == "done")
        }
        var seen = Set<String>()
        return eligible.map(Store.row).sorted {
            if $0.state != $1.state { return $0.state == "done" }
            return $0.progress != $1.progress ? $0.progress > $1.progress : $0.id < $1.id
        }.filter { seen.insert($0.paperId.map { "p:" + $0 } ?? "d:" + $0.id).inserted }
    }

    var body: some View {
        let report = ledger.window(docs: store.docs, archived: store.archived, days: period, today: today)
        let rows = works
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(rangeLabel(report)).font(.reading(18, weight: .semibold)).foregroundStyle(LibraryStyle.ink)
                if width >= 444 && report.opens.contains(where: \.legacy) {
                    Text("含部分历史记录").font(.system(size: 12)).foregroundStyle(.secondary)
                        .help("旧版只记得每篇最后一次打开的时间，因此历史记录可能不完整。")
                }
                Spacer(minLength: 3)
                Picker("最近阅读范围", selection: $period) {
                    Text("7 天").tag(7)
                    Text("30 天").tag(30)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 116)
            }
            DeskRhythm(report: report, width: width, timed: $timed, day: $day, hour: $hour).padding(.top, 12)
            if report.days.contains(where: \.damaged) {
                Label("部分日期的足迹无法读取，统计不完整。", systemImage: "exclamationmark.triangle").padding(.top, 8)
            }
            if day != nil || hour != nil { detail(report).padding(.top, 16) }
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Text("阅读版图").font(.reading(18, weight: .semibold)).foregroundStyle(LibraryStyle.ink)
                Text("全部在读与已读 · \(rows.count) 篇").font(.system(size: 12)).foregroundStyle(.secondary)
                Spacer()
                if width >= 405 { surprise(rows) }
            }.padding(.top, 24).padding(.bottom, 12)
            if rows.isEmpty {
                Text("开始阅读后，这里会显示文献分类和进度。").foregroundStyle(.secondary).padding(.vertical, 30)
            } else {
                let wide = width >= 725
                let grid = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 14)) : AnyLayout(VStackLayout(spacing: 14))
                grid {
                    categoryCard(rows)
                    DeskProgressCard(rows: rows, selected: $selected)
                        .frame(width: wide ? min(398, width * 0.443) : nil)
                }
                if width < 405 { surprise(rows).padding(.top, 12) }
            }
            continuation(report, timed).padding(.top, 26)
        }
        .task(id: breakdown == .source || rows.isEmpty ? nil : store.collectionRevision) {
            await categories.load(breakdown == .source || rows.isEmpty ? nil : store.collectionRevision)
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in today = .now; clear() }
        .onChange(of: period) { clear() }
        .onChange(of: day) { limit = 5 }
        .onChange(of: hour) { limit = 5 }
        .onChange(of: timed) { limit = 5 }
        .onChange(of: breakdown) { expanded = false }
        .sheet(item: $selected) { group in
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(group.name).font(.reading(19, weight: .semibold)).lineLimit(2)
                    Text("\(group.rows.count) 篇").foregroundStyle(.secondary).fixedSize()
                    Spacer()
                    Button("完成") { selected = nil }.keyboardShortcut(.cancelAction)
                }
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(group.rows) { work in
                            entry(work, label: work.state == "done" ? "已读" : "\(work.progress)%")
                        }
                    }
                }
            }.padding(24).frame(width: min(620, max(420, width)), height: min(530, 106 + CGFloat(group.rows.count) * 70))
        }
    }

    private func clear() { day = nil; hour = nil; limit = 5 }

    private func rangeLabel(_ report: DeskReport) -> String {
        func label(_ date: Date) -> String {
            let c = report.calendar
            return "\(c.component(.month, from: date)) 月 \(c.component(.day, from: date)) 日"
        }
        return label(report.days.first?.date ?? today) + " – " + label(today)
    }

    private func surprise(_ rows: [Row]) -> some View {
        let choices = rows.filter { $0.state == "reading" }
        return Button {
            chosen = choices.randomElement()
        } label: {
            Label("抽一篇", systemImage: "dice").font(.system(size: 13, weight: .medium))
        }.buttonStyle(.plain).foregroundStyle(LibraryStyle.accent).disabled(choices.isEmpty)
            .help("从在读文献中随机挑一篇，点标题再打开")
            .popover(item: $chosen) { item in
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("下一篇读什么？").font(.reading(17, weight: .semibold))
                        Spacer()
                        if choices.count > 1 {
                            Button("换一篇") { chosen = choices.filter { $0.id != item.id }.randomElement() }
                        }
                    }
                    entry(item, label: "\(item.progress)%")
                }.padding(18).frame(width: min(420, max(310, width)))
                    .foregroundStyle(Color.primary).background(LibraryStyle.sheet)
            }
    }

    private func categoryCard(_ rows: [Row]) -> some View {
        let revision = store.collectionRevision
        let groups: [DeskGroup]? = {
            if breakdown == .source { return [] }
            if case let .ready(cached, groups) = categories.state, cached == revision { return groups }
            return nil
        }()
        let slices = groups.map { breakdown.slices(rows, groups: $0) } ?? []
        let peak = slices.map { $0.rows.count }.max() ?? 1
        return VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text("文献分类").font(.reading(16, weight: .semibold)).foregroundStyle(LibraryStyle.ink)
                    .help("各组内按篇去重，同一篇可归属多个主题或项目。项目只统计直接成员。")
                Spacer(minLength: 3)
                Picker("分类", selection: $breakdown) {
                    ForEach(DeskBreakdown.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).labelsHidden().frame(width: 157)
            }
            if groups == nil {
                if categories.state == .failed(revision) {
                    Button("分类暂不可用，重试") { Task { await categories.load(revision) } }
                } else { ProgressView().controlSize(.small).accessibilityLabel("正在读取文献分类") }
            } else {
                ForEach(slices.prefix(expanded ? slices.count : 4)) { item in
                    Button { selected = item } label: {
                        VStack(spacing: 5) {
                            HStack {
                                Text(item.name).lineLimit(1).truncationMode(.tail)
                                Spacer()
                                Text("\(item.rows.count) 篇").monospacedDigit().foregroundStyle(.secondary)
                            }
                            GeometryReader { proxy in
                                Capsule().fill(LibraryStyle.rule)
                                    .overlay(alignment: .leading) {
                                        Capsule().fill(item.id == "other:" ? Color.secondary : LibraryStyle.accent)
                                            .frame(width: proxy.size.width * CGFloat(item.rows.count) / CGFloat(peak))
                                    }
                            }.frame(height: 5)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).help("\(item.name) · \(item.rows.count) 篇")
                }
                if slices.count > 4 {
                    Button(expanded ? "收起" : "全部 \(slices.count) 组") { expanded.toggle() }
                        .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(LibraryStyle.accent)
                }
            }
        }.insightPanel()
    }

    private func detail(_ report: DeskReport) -> some View {
        // Show one line per clock observation, even when a paper was
        // opened in this hour on multiple days. Other lists are per work.
        let visits = hour.map { h in
            report.days.reversed().flatMap { report.detail(day: $0.date, hour: h) }
        } ?? report.detail(day: day, timed: timed)
        let title: String = {
            if let hour { return String(format: "%02d:00 – %02d:00 打开", hour, hour + 1) }
            guard let day else { return "" }
            return "\(report.calendar.component(.month, from: day)) 月 \(report.calendar.component(.day, from: day)) 日 · \(timed ? "阅读时长" : "打开")"
        }()
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(title).font(.reading(16, weight: .semibold)).foregroundStyle(LibraryStyle.ink)
                Text(hour == nil ? "\(visits.count) 篇" : "\(visits.count) 条").foregroundStyle(.secondary)
                Spacer()
                Button { clear() } label: { Label("清除筛选", systemImage: "xmark.circle") }
                    .buttonStyle(.plain).font(.callout).foregroundStyle(LibraryStyle.accent)
            }.padding(.bottom, 8)
            ForEach(Array(visits.prefix(limit).enumerated()), id: \.offset) { _, visit in
                entry(visit.row, label: timed ? DeskReport.duration(visit.seconds) : stamp(visit.opened, report.calendar))
            }
            if visits.count > limit {
                Button("显示更多") { limit += 10 }
                    .buttonStyle(.plain).foregroundStyle(LibraryStyle.accent).padding(.vertical, 10)
            }
        }
    }

    private func stamp(_ date: Date?, _ c: Calendar) -> String {
        guard let date else { return "—" }
        let clock = String(format: "%02d:%02d", c.component(.hour, from: date), c.component(.minute, from: date))
        return day == nil ? "\(c.component(.month, from: date))/\(c.component(.day, from: date))  \(clock)" : clock
    }

    private func entry(_ item: Row, label: String) -> some View {
        DeskArticleLine(item: item, label: label) {
            selected = nil
            chosen = nil
            store.openFromDesk(item, resume: item.state == "reading")
        }
    }
}

/// The history on the home page and chart detail lists share the same row.
struct DeskArticleLine: View {
    let item: Row
    let label: String?
    var showProgress = false
    let open: () -> Void
    @State private var hovered = false
    @FocusState private var focused: Bool

    var body: some View {
        Button(action: open) {
            HStack(spacing: 13) {
                DeskCover(identity: item.paperId ?? item.id).scaleEffect(0.78).frame(width: 31, height: 44)
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.displayChinese ?? item.title).font(.system(size: 14, weight: .medium))
                        .lineLimit(focused ? nil : 2).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 10) {
                        if !item.byline.isEmpty { Text(item.byline).lineLimit(1) }
                        if showProgress && item.state == "done" { Text("已读").fixedSize() }
                        else if showProgress && item.progress > 0 { Text("\(item.progress)%").monospacedDigit().fixedSize() }
                    }.foregroundStyle(.secondary)
                }
                Spacer(minLength: 2)
                if let label {
                    Text(label).font(.system(size: 12).monospacedDigit()).foregroundStyle(LibraryStyle.accent).fixedSize()
                }
            }
            .frame(minHeight: 64).contentShape(Rectangle())
            .background { RoundedRectangle(cornerRadius: 8).fill(LibraryStyle.accent.opacity(hovered ? 0.055 : 0)).padding(.horizontal, -8) }
        }.buttonStyle(.plain).focused($focused).help(item.titleHelp).onHover { hovered = $0 }
            .accessibilityHint(item.titleHelp)
            .overlay(alignment: .bottom) { LibraryStyle.rule.frame(height: 1).padding(.leading, 44) }
    }
}

private extension View {
    func insightPanel() -> some View {
        padding(19).frame(maxWidth: .infinity, minHeight: 250, alignment: .topLeading)
            .background(LibraryStyle.sheet, in: RoundedRectangle(cornerRadius: 17))
            .overlay { RoundedRectangle(cornerRadius: 17).strokeBorder(LibraryStyle.rule) }
    }
}

private struct DeskProgressCard: View {
    let rows: [Row]
    @Binding var selected: DeskSlice?
    @State private var hover: String?
    private var segments: [DeskSlice] {
        [DeskSlice(id: "begin", name: "起步", rows: rows.filter { $0.state == "reading" && $0.progress < 30 }),
         DeskSlice(id: "middle", name: "途中", rows: rows.filter { $0.state == "reading" && (30..<70).contains($0.progress) }),
         DeskSlice(id: "near", name: "快读完", rows: rows.filter { $0.state == "reading" && $0.progress >= 70 }),
         DeskSlice(id: "done", name: "已读", rows: rows.filter { $0.state == "done" })]
    }
    private let colors = [Color(red: 0.54, green: 0.66, blue: 0.72), Color(red: 0.38, green: 0.67, blue: 0.61),
                          Color(red: 0.89, green: 0.62, blue: 0.30), LibraryStyle.accent]
    private let tips = ["进度低于 30%", "进度 30% 至 69%", "进度至少 70%，尚未标为已读", "已标为已读"]

    var body: some View {
        let groups = segments
        let target = groups.first { $0.id == hover } ?? [groups[2], groups[3], groups[1]].first { !$0.rows.isEmpty } ?? groups[0]
        VStack(alignment: .leading, spacing: 12) {
            Text("阅读进度").font(.reading(16, weight: .semibold)).foregroundStyle(LibraryStyle.ink).frame(height: 24)
            HStack(spacing: 18) {
                ZStack {
                    ForEach(groups.indices, id: \.self) { i in
                        let part = groups[i]
                        let start = Double(groups.prefix(i).reduce(0) { $0 + $1.rows.count }) / Double(max(rows.count, 1))
                        let arc = Double(part.rows.count) / Double(max(rows.count, 1))
                        let gap = min(0.004, arc / 5)
                        if arc > 0 {
                            let shape = Circle().trim(from: start + gap, to: start + arc - gap)
                            shape.stroke(colors[i], lineWidth: hover == part.id ? 17 : 13)
                                .contentShape(shape.stroke(lineWidth: 21))
                                .rotationEffect(.degrees(-90))
                                .onHover { update(part.id, $0) }
                                .onTapGesture { selected = part }.help(tips[i])
                                .accessibilityHidden(true)
                        }
                    }
                    Button { selected = target } label: {
                        VStack(spacing: 2) {
                            Text("\(target.rows.count)").font(.system(size: 26, weight: .medium, design: .serif))
                            Text(target.name).font(.system(size: 12)).foregroundStyle(.secondary)
                        }
                    }.buttonStyle(.plain).disabled(target.rows.isEmpty)
                }
                .frame(width: 116, height: 116).padding(9)
                VStack(spacing: 15) {
                    ForEach(groups.indices, id: \.self) { i in
                        let part = groups[i]
                        Button { selected = part } label: {
                            HStack(spacing: 7) {
                                Circle().fill(colors[i]).frame(width: 9, height: 9)
                                Text(part.name).lineLimit(1)
                                Spacer(minLength: 0)
                                Text("\(part.rows.count) 篇").monospacedDigit().fixedSize()
                            }.contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).disabled(part.rows.isEmpty)
                        .onHover { update(part.id, $0) }.help(tips[i])
                    }
                }
            }.frame(maxWidth: .infinity, minHeight: 168).padding(.horizontal, 1)
        }.insightPanel()
    }

    private func update(_ id: String, _ inside: Bool) {
        if inside { hover = id } else if hover == id { hover = nil }
    }
}
