import SwiftUI

struct ReadingDesk: View {
    @EnvironmentObject private var store: Store
    var body: some View {
        DeskPage(browser: store.deskBrowser)
    }
}

private struct DeskPage: View {
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var jobs: Jobs
    @ObservedObject var browser: DeskBrowser
    @State private var choosing = false
    @State private var planCount = 0
    @FocusState private var fieldFocused: Bool
    @State private var confirmHide = false

    var body: some View {
        GeometryReader { geo in
            let margin: CGFloat = geo.size.width < 600 ? 24 : min(70, geo.size.width * 0.068)
            let width = min(982, max(240, geo.size.width - 2 * margin))
            let current = store.deskRows
            let hidden = store.hiddenDeskRows
            let plan = store.plannedRows
            let finished = store.finishedRows
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    header(width, showAdd: browser.tab != .planned || !plan.isEmpty || !browser.query.isEmpty)
                    tabs(plan: plan, finished: finished, width: width)
                        .padding(.top, width > 760 ? 20 : 14)
                    if browser.tab == .insights {
                        DeskInsights(width: width) { report, timed in
                            recentList(report, timed: timed, current: current, hidden: hidden)
                        }.padding(.top, 18)
                    } else if browser.tab == .notes {
                        DeskNotes().padding(.top, 22)
                    } else {
                        if browser.searching { search.padding(.top, 16) }
                        shelf(browser.filtered(browser.tab == .planned ? plan : finished), width: width)
                    }
                }
                .frame(width: width)
                .padding(.top, geo.size.height < 690 ? 22 : 34).padding(.bottom, 44)
                .frame(maxWidth: .infinity)
            }
            .overlay(alignment: .bottom) { undo }
            .sheet(isPresented: $choosing, onDismiss: {
                if store.deskPlan.entries.count > planCount { browser.select(.planned) }
            }) { DeskPicker() }
            .confirmationDialog("收起全部在读文献？", isPresented: $confirmHide) {
                Button("收起 \(current.count) 篇") { store.hideReading(current) }
                Button("取消", role: .cancel) {}
            } message: { Text("保留阅读进度，随时可在「已收起」中恢复。") }
        }
        .background(LibraryStyle.paper)
    }

    private func choose() {
        planCount = store.deskPlan.entries.count
        choosing = true
    }

    private func header(_ width: CGFloat, showAdd: Bool) -> some View {
        HStack(spacing: width < 510 ? 10 : 19) {
            Text("阅读桌").font(.reading(width < 510 ? 25 : 29, weight: .bold))
                .foregroundStyle(LibraryStyle.ink).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 4)
            if showAdd {
                Button(action: choose) {
                    HStack(spacing: 6) {
                        Image(systemName: "plus").font(.system(size: 12, weight: .semibold))
                        Text("添加待读")
                    }
                    .padding(.horizontal, 13).frame(height: 31)
                    .background(LibraryStyle.accent.opacity(0.10), in: Capsule())
                    .contentShape(Capsule())
                }
                .disabled(!store.deskPlan.available)
                .help("从书库或最近阅读中挑选")
            }
        }
        .buttonStyle(.plain).font(.system(size: 13, weight: .medium)).foregroundStyle(LibraryStyle.accent)
    }

    private func tabs(plan: [Row], finished: [Row], width: CGFloat) -> some View {
        HStack(spacing: width < 370 ? 10 : width < 540 ? 16 : 26) {
            ForEach(DeskTab.allCases, id: \.self) { item in
                let count = item == .planned ? plan.count : item == .finished ? finished.count : 0
                let selected = item == browser.tab
                Button { browser.select(item) } label: {
                    HStack(spacing: 5) {
                        if item == .insights && width >= 560 { Image(systemName: "chart.bar.fill").font(.system(size: 12)) }
                        Text(item.rawValue).font(.system(size: 14, weight: selected ? .semibold : .medium))
                        if count != 0 && width >= 460 {
                            Text("\(count)").font(.system(size: 12, weight: .regular)).monospacedDigit().opacity(0.8)
                        }
                    }
                    .fixedSize().foregroundStyle(selected ? LibraryStyle.accent : Color.secondary)
                    .frame(height: 39).contentShape(Rectangle())
                    .overlay(alignment: .bottom) { if selected { Capsule().fill(LibraryStyle.accent).frame(height: 2) } }
                }
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            Spacer(minLength: 0)
            if (browser.tab == .planned && !plan.isEmpty) || (browser.tab == .finished && !finished.isEmpty) || (browser.searching && browser.tab != .insights && browser.tab != .notes) {
                searchButton
            }
        }
        .buttonStyle(.plain)
        .background(alignment: .bottom) { LibraryStyle.rule.frame(height: 1) }
    }

    private var searchButton: some View {
        let name = browser.tab == .insights ? "搜索当前列表" : "搜索当前分页"
        return Button {
            browser.searching.toggle()
            if !browser.searching { browser.query = "" }
        } label: { Image(systemName: "magnifyingglass").frame(width: 20, height: 26) }
            .font(.system(size: 15)).foregroundStyle(LibraryStyle.accent)
            .buttonStyle(.plain).accessibilityLabel(name).help(name)
    }

    private func recentList(_ report: DeskReport, timed: Bool, current: [Row], hidden: [Row]) -> some View {
        let visits = report.detail()
        let shelf = DeskShelf(reading: current, hidden: hidden, visits: visits)
        let source = browser.hidden ? hidden : shelf.rows
        let matches = browser.sorted(browser.filtered(source))
        let limit = browser.limit
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                if browser.hidden {
                    Button { browser.select(.insights) } label: { Label("已收起", systemImage: "chevron.left") }
                        .accessibilityLabel("返回最近阅读")
                    Spacer()
                    Button("全部恢复") { store.unhideReading(hidden); browser.select(.insights) }.disabled(hidden.isEmpty)
                } else {
                    Text("最近阅读").font(.reading(16, weight: .semibold)).foregroundStyle(LibraryStyle.ink)
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                }
                searchButton
                Menu {
                    Picker("排序", selection: $browser.order) {
                        ForEach(DeskOrder.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.inline)
                    if !browser.hidden {
                        Divider()
                        Button("已收起（\(hidden.count)）") { browser.select(.insights, hidden: true) }.disabled(hidden.isEmpty)
                        if store.readingBase != nil {
                            Button("恢复本次收起的文献") { store.restoreReading() }
                        }
                        Button("收起全部在读…") { confirmHide = true }.disabled(current.isEmpty)
                    }
                } label: { Image(systemName: "ellipsis.circle").frame(width: 20, height: 26) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help("在读排序、收起与恢复").accessibilityLabel("在读排序、收起与恢复")
            }
            .buttonStyle(.plain).foregroundStyle(.secondary).padding(.bottom, 6)
            if browser.searching { search.padding(.bottom, 8) }
            if matches.isEmpty {
                if store.sidebarLoading {
                    ProgressView().controlSize(.small).padding(.vertical, 12)
                } else {
                    Text(!browser.query.isEmpty ? "没有找到匹配的文献" : browser.hidden ? "没有收起的文献" : "暂无最近阅读")
                        .foregroundStyle(.secondary).padding(.vertical, 14)
                }
            }
            ForEach(matches.prefix(limit)) { row in
                HStack(spacing: 8) {
                    DeskArticleLine(item: row, label: visitLabel(shelf.visit(for: row), report, timed: timed), showProgress: true) {
                        store.openFromDesk(row, resume: row.state == "reading")
                    }
                    if browser.hidden {
                        Button("恢复") { store.unhideReading([row]) }
                            .font(.system(size: 12)).foregroundStyle(LibraryStyle.accent).buttonStyle(.plain)
                    }
                }
                .contextMenu { actions(row, rows: matches) }
            }
            if matches.count > limit {
                Button("显示更多") { browser.limit = limit + 10 }
                    .buttonStyle(.plain).foregroundStyle(LibraryStyle.accent).padding(.vertical, 10)
            } else if limit > 5 {
                Button("收起列表") { browser.resetLimit() }
                    .buttonStyle(.plain).foregroundStyle(LibraryStyle.accent).padding(.vertical, 10)
            }
        }
    }

    private func visitLabel(_ visit: DeskVisit?, _ report: DeskReport, timed: Bool) -> String? {
        guard let visit else { return nil }
        if timed && visit.seconds > 0 { return DeskReport.duration(visit.seconds) }
        guard let date = visit.opened else { return nil }
        let c = report.calendar
        return String(format: "%d/%d  %02d:%02d", c.component(.month, from: date), c.component(.day, from: date),
                      c.component(.hour, from: date), c.component(.minute, from: date))
    }

    private var search: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
            TextField("搜索题名、作者或期刊", text: $browser.query)
                .textFieldStyle(.plain).focused($fieldFocused).onAppear { fieldFocused = true }
                .foregroundStyle(.primary).onChange(of: browser.query) { _,_ in browser.resetLimit() }
                .onExitCommand { browser.query = ""; browser.searching = false }
            Button { browser.query = ""; browser.searching = false } label: {
                Image(systemName: "xmark.circle.fill")
            }.accessibilityLabel("关闭搜索").buttonStyle(.plain)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12).frame(height: 34)
        .background(LibraryStyle.accent.opacity(0.065), in: RoundedRectangle(cornerRadius: 9))
    }

    @ViewBuilder private func shelf(_ rows: [Row], width: CGFloat) -> some View {
        if rows.isEmpty {
            if store.sidebarLoading {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 200)
            } else {
                empty(width)
            }
        } else {
            let columns = width > 820 ? 2 : 1
            let count = browser.limit
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 35), count: columns), spacing: 0) {
                ForEach(rows.prefix(browser.limit)) { row in
                    HStack(spacing: 8) {
                        DeskBook(row: row) { store.openFromDesk(row, resume: row.state == "reading") }
                        more(row, rows: rows)
                    }
                    .contextMenu { actions(row, rows: rows) }
                }
            }
            .padding(.top, 6)
            if rows.count > count {
                Button("显示更多（还有 \(rows.count - count) 篇）") { browser.limit += 20 }
                    .frame(maxWidth: .infinity).padding(.top, 22)
                    .buttonStyle(.plain).foregroundStyle(LibraryStyle.accent)
            } else if browser.limit > 12 {
                Button("收起列表") { browser.limit = 12 }.frame(maxWidth: .infinity).padding(.top, 22)
                    .buttonStyle(.plain).foregroundStyle(LibraryStyle.accent)
            }
        }
    }

    private func empty(_ width: CGFloat) -> some View {
        let noMatch = !browser.query.isEmpty
        let planned = browser.tab == .planned
        let title = noMatch ? "没有找到匹配的文献" : planned ? "下一篇想读什么？" : "读完的文献会留在这里"
        return VStack(alignment: .leading, spacing: 18) {
            Text(title).font(.reading(width < 500 ? 19 : 23, weight: .bold)).foregroundStyle(LibraryStyle.ink)
            if noMatch { Button("清除搜索") { browser.query = "" } }
            else if planned {
                if store.deskPlan.available { Button("从书库挑选", action: choose) }
                else {
                    Text("暂时无法读取本机待读列表").foregroundStyle(.secondary)
                    if !store.deskPlan.failed { Button("重试") { Task { await store.loadPlanIfNeeded() } } }
                }
            } else if store.libraryTotal > 0 { Button("浏览书库") { store.showDesk(wide: false) } }
            else { Button("导入 PDF…") { jobs.pickPDFs(playlist: nil) } }
        }
        .controlSize(.large).buttonStyle(.borderedProminent).tint(LibraryStyle.accent)
        .padding(32).frame(maxWidth: .infinity, minHeight: 210, alignment: .leading)
        .background(LibraryLandscape()).clipShape(RoundedRectangle(cornerRadius: 15))
        .padding(.top, 22)
    }

    private func more(_ row: Row, rows: [Row]) -> some View {
        Menu { actions(row, rows: rows) } label: {
            Image(systemName: "ellipsis").font(.system(size: 13, weight: .semibold))
                .frame(width: 24, height: 24).contentShape(Rectangle())
                .background(LibraryStyle.paper.opacity(0.68), in: Circle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .foregroundStyle(.secondary).help("更多操作").accessibilityLabel("更多操作，" + row.title)
    }

    @ViewBuilder private func actions(_ row: Row, rows: [Row]) -> some View {
        if browser.hidden {
            Button("恢复到最近阅读") { store.unhideReading([row]) }
        } else if browser.tab == .insights && row.state == "reading" {
            Button("从最近阅读中收起") { store.hideReading([row]) }
        } else if browser.tab == .planned, let i = rows.firstIndex(of: row), rows.count > 1 {
            if browser.query.isEmpty {
                Button("移到最前") { store.movePlanned(row, to: rows[0]) }.disabled(i == 0)
                Button("上移一位") { if i > 0 { store.movePlanned(row, to: rows[i-1]) } }.disabled(i == 0)
                Button("下移一位") { if i+1 < rows.count { store.movePlanned(row, to: rows[i+1]) } }.disabled(i+1 == rows.count)
            }
        }
        if row.state == "reading" {
            Button("从头打开") { store.openFromDesk(row, resume: false) }
        }
        Divider()
        PaperMenu(row: row, source: nil, make: { kind in
            if let id = row.paperId { store.batch = (kind, [id]) }
        })
    }

    @ViewBuilder private var undo: some View {
        if let text = store.readingToast {
            HStack(spacing: 15) {
                Text(text)
                Button("撤销") { store.undoReading() }.buttonStyle(.plain).foregroundStyle(LibraryStyle.accent).bold()
            }
            .padding(.horizontal, 18).padding(.vertical, 10)
            .background(.regularMaterial, in: Capsule()).shadow(color: .black.opacity(0.08), radius: 6)
            .padding(.bottom, 18)
            .task(id: store.readingHidden) {
                try? await Task.sleep(for: .seconds(8))
                if !Task.isCancelled { store.readingToast = nil }
            }
        }
    }
}

private struct DeskBook: View {
    let row: Row
    let open: () -> Void
    @State private var hot = false
    var body: some View {
        Button(action: open) {
            HStack(spacing: 16) {
                DeskCover(identity: row.paperId ?? row.id)
                VStack(alignment: .leading, spacing: 5) {
                    Text(row.displayChinese ?? row.title)
                        .font(.system(size: 14.5, weight: .medium)).foregroundStyle(LibraryStyle.ink)
                        .lineLimit(2).lineSpacing(2).multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    if !row.byline.isEmpty {
                        Text(row.byline).font(.system(size: 12.5)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if row.progress > 0 {
                    Text("\(row.progress)%").font(.system(size: 12)).monospacedDigit().foregroundStyle(.secondary)
                        .help("上次阅读位置为 \(row.progress)%").accessibilityLabel("上次阅读位置 \(row.progress)%")
                    ZStack {
                        Circle().stroke(LibraryStyle.rule, lineWidth: 2)
                        Circle().trim(from: 0, to: row.safeProgress)
                            .stroke(LibraryStyle.accent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }.frame(width: 15, height: 15).accessibilityHidden(true)
                }
            }
            .padding(.vertical, 15).padding(.trailing, 5)
            .contentShape(Rectangle())
            .background { RoundedRectangle(cornerRadius: 9).fill(LibraryStyle.accent.opacity(hot ? 0.06 : 0)).padding(.horizontal, -9) }
        }
        .buttonStyle(.plain).onHover { hot = $0 }.help(row.titleHelp)
        .overlay(alignment: .bottom) { LibraryStyle.rule.frame(height: 1).padding(.leading, 54) }
    }
}

/// Small cloth-bound volumes, generated locally from an identifier, not PDF covers.
struct DeskCover: View {
    let identity: String
    private static let tones = [0x8E6047, 0x53776F, 0x586A87, 0x7B625D, 0x927844, 0x526953, 0x71657F]
    var body: some View {
        let key = identity.utf8.reduce(0) { ($0 &* 31 &+ Int($1)) & 0xffff }
        let tone = Self.tones[key % Self.tones.count]
        let cloth = Color(red: Double(tone >> 16)/255, green: Double((tone >> 8) & 255)/255, blue: Double(tone & 255)/255)
        Canvas { context, size in
            let leaf = Color(red: 1, green: 0.92, blue: 0.74)
            let rect = CGRect(origin: .zero, size: size)
            context.fill(Path(rect), with: .color(cloth))
            for j in 0..<11 {
                let r = CGFloat(j)*2.6 + 6
                let x: CGFloat = key % 2 == 0 ? 32 : 16
                let y: CGFloat = key % 3 == 0 ? 28 : 51
                let ring = Path(ellipseIn: CGRect(x:x-r, y:y-r, width:2*r, height:2*r))
                context.stroke(ring,with:.color(leaf.opacity(0.55)),lineWidth:0.55)
            }
            context.fill(Path(CGRect(x:0,y:0,width:5,height:52)),with:.color(cloth))
            context.fill(Path(CGRect(x:3.5,y:0,width:1,height:52)),with:.color(.black.opacity(0.26)))
            context.fill(Path(CGRect(x:5,y:0,width:0.7,height:52)),with:.color(.white.opacity(0.3)))
            context.fill(Path(CGRect(x:10,y:8,width:17,height:1.5)),with:.color(leaf))
            context.fill(Path(CGRect(x:10,y:12,width:11,height:0.8)),with:.color(leaf.opacity(0.8)))
            context.fill(Path(CGRect(x:3,y:49,width:34,height:2)),with:.color(leaf))
        }
        .frame(width: 38, height: 52)
        .clipShape(RoundedRectangle(cornerRadius: 3))
        .shadow(color: .black.opacity(0.12),radius: 1.5,y: 1)
        .accessibilityHidden(true)
    }
}
