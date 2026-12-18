import SwiftUI

/// Each observation is one document's last opening on a local calendar day.
/// Keep temporary inspection local; only clicking changes the list filter.
struct DeskHourDial: View {
    let counts: [Int]
    @Binding var selected: Int?
    @State private var hovered: Int?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    private func count(_ hour: Int) -> Int {
        counts.indices.contains(hour) ? max(0, counts[hour]) : 0
    }

    private func tint(_ hour: Int) -> Color {
        switch hour {
        case 5...7, 17...18:
            return scheme == .dark ? Color(red: 0.98, green: 0.75, blue: 0.43)
                                   : Color(red: 0.74, green: 0.46, blue: 0.14)
        case 8...16: return LibraryStyle.accent
        default:
            return scheme == .dark ? Color(red: 0.64, green: 0.78, blue: 0.84)
                                   : Color(red: 0.32, green: 0.46, blue: 0.53)
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            let scale = side / 184
            let peak = counts.prefix(24).max() ?? 0
            ZStack {
                Circle().stroke(LibraryStyle.rule, lineWidth: scale)
                    .frame(width: 80 * scale, height: 80 * scale)
                    .accessibilityHidden(true)
                readout(peak, scale: scale)
                ForEach(0..<24, id: \.self) { hour in
                    spoke(hour, peak: peak, scale: scale)
                        .offset(y: -59 * scale)
                        .rotationEffect(.degrees(Double(hour * 15)))
                }
                ForEach([0, 6, 12, 18], id: \.self) { hour in
                    Text(verbatim: String(format: "%02d", hour))
                        .font(.system(size: 11 * scale, weight: .medium).monospacedDigit())
                        .foregroundStyle(contrast == .increased ? Color.primary : LibraryStyle.ink)
                        .offset(x: hour == 6 ? 84 * scale : hour == 18 ? -84 * scale : 0,
                                y: hour == 12 ? 84 * scale : hour == 0 ? -84 * scale : 0)
                        .accessibilityHidden(true)
                }
            }
            .frame(width: side, height: side)
            .onContinuousHover { phase in
                let hour = inspectedHour(phase, side: side)
                if hovered != hour { hovered = hour }
            }
            .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityElement(children: .contain)
    }

    // Rotated tracking rectangles overlap. Use the clock angle for hover.
    private func inspectedHour(_ phase: HoverPhase, side: CGFloat) -> Int? {
        guard case let .active(point) = phase, side > 0 else { return nil }
        let dx = point.x - side / 2
        let dy = point.y - side / 2
        let hour = (Int((atan2(dx, -dy) * 12 / .pi).rounded()) + 24) % 24
        let radius = hypot(dx, dy) * 184 / side
        return (42...76).contains(radius) && count(hour) > 0 ? hour : nil
    }

    @ViewBuilder private func spoke(_ hour: Int, peak: Int, scale s: CGFloat) -> some View {
        let n = count(hour)
        let active = selected == hour || hovered == hour
        let color = tint(hour)
        // Fixed-width bars all start at radius 44. The detached index marks
        // remain visible even when a small count encodes less than one point.
        let mark = ZStack {
            ZStack(alignment: .bottom) {
                Capsule().fill(color.opacity(contrast == .increased ? 0.22 : 0.10))
                if n > 0 {
                    UnevenRoundedRectangle(topLeadingRadius: 3.5 * s, topTrailingRadius: 3.5 * s)
                        .fill(color).frame(height: 25 * s * CGFloat(n) / CGFloat(peak))
                }
            }
            .frame(width: 7 * s, height: 25 * s)
            .offset(y: 2.5 * s)
            if active && n > 0 {
                Circle().fill(selected == hour ? LibraryStyle.ink : color).frame(width: 5 * s, height: 5 * s)
                    .offset(y: -15 * s)
            } else {
                Capsule().fill(n > 0 ? color : LibraryStyle.ink.opacity(0.24))
                    .frame(width: (n > 0 ? 2 : 1) * s, height: (hour % 3 == 0 ? 5 : 3) * s)
                    .offset(y: -15 * s)
            }
        }
        .frame(width: 20 * s, height: 34 * s)
        .contentShape(HourTarget())

        if n > 0 {
            Button {
                selected = selected == hour ? nil : hour
            } label: {
                mark
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(hour) 点至 \(hour + 1) 点，\(n) 条打开记录")
            .accessibilityHint(selected == hour ? "取消时段筛选" : "筛选这个时段的文献")
            .accessibilityAddTraits(selected == hour ? .isSelected : [])
        } else {
            mark.allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    private func readout(_ peak: Int, scale s: CGFloat) -> some View {
        let peaks = (0..<24).filter { peak > 0 && count($0) == peak }
        let focus = [hovered, selected].compactMap { $0 }.first { count($0) > 0 }
        return VStack(spacing: 2 * s) {
            if let hour = focus ?? (peaks.count == 1 ? peaks.first : nil) {
                Image(systemName: (5...18).contains(hour) ? "sun.max.fill" : "moon.stars.fill")
                    .foregroundStyle(tint(hour)).accessibilityHidden(true)
                Text(verbatim: String(format: "%02d–%02d", hour, hour + 1))
                    .font(.system(size: 20 * s, weight: .medium, design: .serif).monospacedDigit())
                    .accessibilityLabel("\(hour) 点至 \(hour + 1) 点")
                Text(focus == nil ? "最多 \(peak) 条" : "\(count(hour)) 条")
            } else if peaks.isEmpty {
                Image(systemName: "clock").foregroundStyle(.secondary).accessibilityHidden(true)
                Text("暂无记录")
            } else {
                Text("并列最多").foregroundStyle(.secondary)
                Text("\(peaks.count) 个时段").font(.system(size: 14 * s, weight: .semibold))
                Text("各 \(peak) 条")
            }
        }
        .font(.system(size: 12 * s, weight: .medium))
        .foregroundStyle(LibraryStyle.ink)
        .lineLimit(1).minimumScaleFactor(0.7)
        .frame(width: 72 * s)
        .accessibilityElement(children: .combine)
    }

    /// Give each button the entire 15° sector, without covering its neighbors.
    private struct HourTarget: Shape {
        func path(in rect: CGRect) -> Path {
            let inset = rect.width * 17 / 76
            var path = Path()
            path.addLines([CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                           CGPoint(x: rect.maxX - inset, y: rect.maxY), CGPoint(x: rect.minX + inset, y: rect.maxY)])
            path.closeSubpath()
            return path
        }
    }
}
