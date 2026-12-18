import SwiftUI

/// The numbers over the graph switch which metric the bars represent.
/// The clock always shows opens, irrespective of that choice.
struct DeskRhythm: View {
    let report: DeskReport
    let width: CGFloat
    @Binding var timed: Bool
    @Binding var day: Date?
    @Binding var hour: Int?
    @ObservedObject private var ledger = DeskLedger.shared
    @State private var hover: Date?
    @State private var settings = false
    private let mint = Color(red: 0.66, green: 0.88, blue: 0.79)
    private let gold = Color(red: 1.0, green: 0.81, blue: 0.52)
    private var wide: Bool { width >= 604 }

    var body: some View {
        let right = min(310, max(222, width * 0.34))
        let layout = wide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
        layout {
            graph.frame(maxWidth: .infinity)
            dial.frame(width: wide ? right : nil).frame(maxWidth: wide ? right : .infinity)
        }
        .background(LibraryStyle.sheet)
        .clipShape(RoundedRectangle(cornerRadius: 19))
        .overlay { RoundedRectangle(cornerRadius: 19).strokeBorder(LibraryStyle.rule) }
    }

    private var dial: some View {
        VStack(spacing: 8) {
            Text("打开时段").font(.reading(16, weight: .semibold)).foregroundStyle(LibraryStyle.ink)
                .help("每篇每天保留最后一次打开的时段。点亮起的刻度查看文献。")
            DeskHourDial(counts: report.hours, selected: Binding(
                get: { hour }, set: { hour = $0; day = nil; timed = false }
            )).frame(width: 190, height: 190)
        }
        .frame(height: 254)
    }

    private var graph: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("阅读节奏").font(.reading(17, weight: .semibold)).foregroundStyle(.white)
                Spacer()
                Button { settings = true } label: {
                    Image(systemName: ledger.enabled ? "info.circle" : "pause.circle").font(.system(size: 15))
                        .frame(width: 24, height: 24).contentShape(Circle())
                }
                .buttonStyle(.plain).foregroundStyle(.white.opacity(0.83))
                .accessibilityLabel("统计说明与计时设置").help("统计说明与计时设置")
                .popover(isPresented: $settings) {
                    settingsView.foregroundStyle(Color.primary).background(LibraryStyle.sheet)
                }
            }
            HStack(spacing: 16) {
                metric("打开文献", report.unique > 0 ? "\(report.unique) 篇" : "暂无记录", time: false)
                metric("前台阅读", report.seconds > 0 ? DeskReport.duration(report.seconds) : ledger.enabled ? "待记录" : "已暂停", time: true)
            }.padding(.top, 12)
            Spacer(minLength: 8)
            chart.frame(height: 103).foregroundStyle(.white)
        }
        .padding(.horizontal, width < 680 ? 18 : 26).padding(.vertical, 19).frame(height: 254)
        .overlay(alignment: .topTrailing) {
            if width >= 835 {
                daybreak.frame(width: 108, height: 68).padding(.top, 39).padding(.trailing, 39)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .background(LinearGradient(colors: [Color(red: 0.09, green: 0.255, blue: 0.245),
                                           Color(red: 0.13, green: 0.37, blue: 0.33)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
    }

    // A small ex libris in the unused margin, clear of the plotted area.
    private var daybreak: some View {
        Canvas { ctx, _ in
            ctx.fill(Path(ellipseIn: CGRect(x: 47, y: 9, width: 14, height: 14)), with: .color(gold.opacity(0.94)))
            for i in -3...3 {
                let a = Double(i) * 0.47
                var ray = Path()
                ray.move(to: CGPoint(x: 54 + 11 * sin(a), y: 16 - 11 * cos(a)))
                ray.addLine(to: CGPoint(x: 54 + 15 * sin(a), y: 16 - 15 * cos(a)))
                ctx.stroke(ray, with: .color(gold.opacity(0.8)), lineWidth: 1)
            }
            for sign: CGFloat in [-1, 1] {
                for leaf in 0..<6 {
                    let t = CGFloat(leaf)
                    var line = Path()
                    line.move(to: CGPoint(x: 54, y: 51 + 1.7 * t))
                    line.addQuadCurve(to: CGPoint(x: 54 + sign * (32 + 3.5 * t), y: 17 + t * 6.4),
                                      control: CGPoint(x: 54 + sign * (5 + 3.4 * t), y: 27 + 4.7 * t))
                    ctx.stroke(line, with: .color(mint.opacity(0.68)), lineWidth: 1)
                }
            }
        }
    }

    private var settingsView: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("记录前台阅读时长", isOn: $ledger.enabled).toggleStyle(.switch)
                .font(.headline).tint(LibraryStyle.accent).foregroundStyle(Color.primary)
            Text("这台 Mac 从 \(String(report.calendar.component(.year, from: ledger.since))) 年 \(dateLabel(ledger.since))开始计时。阅读不足 5 秒不计，切到后台或闲置 90 秒后暂停。")
            Divider()
            Text("同一篇文献只计一次，每天保留最后一次打开的时段。旧版只保留最近一次打开的时间。")
            Text("关闭计时后仍记录打开时间。足迹只保存在本机，不含已归档文献。").foregroundStyle(Color(nsColor: .secondaryLabelColor))
        }.font(.system(size: 13)).lineSpacing(3).fixedSize(horizontal: false, vertical: true).padding(18).frame(width: 300)
    }

    private func metric(_ name: String, _ value: String, time: Bool) -> some View {
        let active = timed == time
        return Button {
            if timed != time { day = nil }
            timed = time
            hour = nil
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Circle().fill(active ? gold : Color.white.opacity(0.25)).frame(width: 6, height: 6)
                    Text(name).font(.system(size: 12, weight: .medium))
                }
                Text(value).font(.system(size: value.first?.isNumber == true ? 25 : 18, weight: .medium, design: .rounded))
                    .lineLimit(1).minimumScaleFactor(0.62).monospacedDigit().frame(height: 32, alignment: .leading)
            }
            .foregroundStyle(.white.opacity(active ? 1 : 0.76))
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain).help(time ? "按天看前台阅读时长" : "按天看打开篇数")
            .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func dateLabel(_ date: Date) -> String {
        let c = report.calendar
        return "\(c.component(.month, from: date)) 月 \(c.component(.day, from: date)) 日"
    }

    private var chart: some View {
        let peak = report.days.map { timed ? $0.seconds : Double($0.count) }.max() ?? 0
        let sparse = report.days.count > 7
        return VStack(spacing: 8) {
            GeometryReader { proxy in
                let step = proxy.size.width / CGFloat(max(report.days.count, 1))
                ZStack(alignment: .bottom) {
                    VStack(spacing: 0) {
                        ForEach(0..<3) { _ in
                            Spacer()
                            Rectangle().fill(.white.opacity(0.12)).frame(height: 1)
                        }
                    }
                    HStack(alignment: .bottom, spacing: 0) {
                        ForEach(report.days) { d in
                            bar(d, peak: peak, step: step, height: proxy.size.height, sparse: sparse)
                        }
                    }
                    if peak == 0 {
                        Text(timed ? (ledger.enabled ? "从 \(dateLabel(ledger.since)) 开始计时" : "计时已暂停") : "打开文献后，足迹会出现在这里")
                            .font(.system(size: 12)).foregroundStyle(.white.opacity(0.9))
                            .padding(.horizontal, 10).frame(height: proxy.size.height)
                    }
                }
            }
            GeometryReader { axis in
                let step = axis.size.width / CGFloat(max(report.days.count, 1))
                let labelWidth = min(sparse ? 44 : step, axis.size.width)
                ForEach(Array(report.days.enumerated()), id: \.element.date) { i, d in
                    let c = report.calendar
                    let label = i == report.days.count - 1 ? "今天" : "\(c.component(.month, from: d.date))/\(c.component(.day, from: d.date))"
                    if !sparse || [0, 7, 14, 21, 29].contains(i) {
                        let x = step * (CGFloat(i) + 0.5)
                        Text(label).font(.system(size: 11).monospacedDigit()).lineLimit(1).minimumScaleFactor(0.86)
                            .foregroundStyle(day == d.date || hover == d.date ? gold : .white.opacity(0.84))
                            .frame(width: labelWidth)
                            .position(x: min(max(x, labelWidth / 2), axis.size.width - labelWidth / 2), y: 7)
                    }
                }
            }.frame(height: 14)
        }
    }

    static func shortDuration(_ seconds: Double) -> String {
        if seconds < 60 { return seconds < 1 ? "<1秒" : "\(Int(seconds))秒" }
        if seconds < 3600 { return "\(Int(seconds / 60))分" }
        let minutes = Int(seconds / 60)
        return String(format: "%d:%02d", minutes / 60, minutes % 60)
    }

    private func bar(_ d: DeskDay, peak: Double, step: CGFloat, height: CGFloat, sparse: Bool) -> some View {
        let amount = timed ? d.seconds : Double(d.count)
        let focus = hover == d.date || day == d.date
        let available = d.date >= report.calendar.startOfDay(for: ledger.since)
        let value = timed ? DeskReport.duration(amount) : "\(d.count) 篇"
        let title = dateLabel(d.date) + " · " + (d.damaged ? "无法读取" : amount > 0 ? value : available ? "暂无记录" : "无历史记录")
        let w = max(2, min(26, step * (sparse ? 0.63 : 0.42)))
        return Button {
            day = day == d.date ? nil : d.date
            hour = nil
        } label: {
            VStack(spacing: 3) {
                Spacer(minLength: 0)
                if !sparse && amount > 0 {
                    ViewThatFits(in: .horizontal) {
                        Text(timed ? value : "\(d.count)").fixedSize()
                        Text(timed ? Self.shortDuration(amount) : "\(d.count)")
                    }
                    .font(.system(size: 11, weight: .medium)).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.88).foregroundStyle(focus ? gold : .white)
                }
                if amount > 0 {
                    RoundedRectangle(cornerRadius: min(5, w / 3)).fill(focus ? gold : mint)
                        .frame(width: w, height: max(3, (height - (sparse ? 3 : 20)) * amount / max(peak, 0.01)))
                } else if d.damaged {
                    Image(systemName: "exclamationmark.triangle").font(.caption).foregroundStyle(gold)
                } else {
                    Capsule().fill(.white.opacity(available ? 0.42 : 0.17)).frame(width: w, height: 2)
                }
            }.frame(width: step, height: height).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(amount <= 0)
        .onHover { inside in if inside { hover = d.date } else if hover == d.date { hover = nil } }
        .help(title).accessibilityLabel(title).accessibilityAddTraits(day == d.date ? .isSelected : [])
    }
}
