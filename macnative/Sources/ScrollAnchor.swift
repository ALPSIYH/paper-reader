import SwiftUI
import AppKit

// SwiftUI's ID-based scroll position owns coarse positioning. This bridge only
// preserves the character at the reading edge when an actual text width changes.
// Work is coalesced per run-loop turn; it never asks ScrollViewReader to relayout.
struct ScrollAnchor: NSViewRepresentable {
    var docID: String? = nil
    var layoutWidth: CGFloat? = nil
    func makeNSView(context: Context) -> AnchorView {
        let v = AnchorView(); v.docID = docID; return v
    }
    func updateNSView(_ v: AnchorView, context: Context) {
        v.docID = docID
        if let layoutWidth { v.textWidthChanged(layoutWidth) }
    }
}

final class AnchorView: NSView {
    private static let off = ProcessInfo.processInfo.environment["READER_NOANCHOR"] != nil
    static var log: [String] = []
    static let logging = ProcessInfo.processInfo.environment["READER_ANCHORTEST"] != nil
    static func say(_ s: @autoclosure () -> String) {
        if logging { log.append(String(format: "  %.2f ", CACurrentMediaTime().truncatingRemainder(dividingBy: 100)) + s()) }
    }
    static weak var current: AnchorView?
    var docID: String?
    private weak var scroll: NSScrollView?
    private var inputMonitor: Any?
    private var width: CGFloat = 0, textWidth: CGFloat = 0
    private struct Mark {
        let identity: String
        let text: String
        let character: Int
        let lineOffset: CGFloat
    }
    private var mark: Mark?
    private var held: Mark?
    private(set) var generation = 0
    private var pending = false, correcting = false
    private var finish: DispatchWorkItem?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        if let inputMonitor { NSEvent.removeMonitor(inputMonitor); self.inputMonitor = nil }
        finish?.cancel(); finish = nil; scroll = nil
        guard window != nil else { return }
        DispatchQueue.main.async { [weak self] in self?.attach() }
    }
    private func attach() {
        guard scroll == nil, window != nil, let s = enclosingScrollView else { return }
        scroll = s; width = s.contentView.bounds.width; Self.current = self
        s.contentView.postsBoundsChangedNotifications = true
        s.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(moved), name: NSView.boundsDidChangeNotification, object: s.contentView)
        NotificationCenter.default.addObserver(self, selector: #selector(moved), name: NSView.frameDidChangeNotification, object: s.contentView)
        if let doc = s.documentView {
            doc.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(contentChanged), name: NSView.frameDidChangeNotification, object: doc)
        }
        inputMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .leftMouseDown, .keyDown]) { [weak self] event in
            guard let self, event.window === self.window, let s = self.scroll else { return event }
            let isNavigationKey = event.type == .keyDown && [49, 115, 116, 119, 121, 125, 126].contains(Int(event.keyCode))
            if isNavigationKey || (event.type != .keyDown && s.contentView.bounds.contains(s.contentView.convert(event.locationInWindow, from: nil))) {
                self.userNavigation()
            }
            return event
        }
        DispatchQueue.main.async { [weak self] in self?.note() }
        AnchorProbe.startIfAsked(s)
        KnobProbe.startIfAsked(s)
    }

    func textWidthChanged(_ proposed: CGFloat) {
        let next = proposed.rounded()
        guard abs(next - textWidth) > 0.5 else { return }
        let previous = textWidth; textWidth = next
        if previous > 0 { rehold() }
    }
    @objc private func moved() {
        guard !correcting, let s = scroll else { return }
        let next = s.contentView.bounds.width
        if abs(next - width) > 0.5 {
            width = next
            // The clip can move/resize while the capped text column stays fixed.
            // Only the actual text-width update requests a character correction.
            return
        }
        if held == nil { note() }
    }
    @objc private func contentChanged() {
        if held != nil { scheduleCorrection() }
    }

    func userNavigation() {
        generation += 1; pending = false; held = nil; mark = nil
        finish?.cancel(); finish = nil
        DispatchQueue.main.async { [weak self] in self?.note() }
    }
    func rehold() {
        guard !Self.off, scroll != nil else { return }
        if held == nil { held = mark }
        guard held != nil else { return }
        scheduleCorrection()
        finish?.cancel()
        let token = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == token else { return }
            self.correct()
            self.held = nil
            self.note()
        }
        finish = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }
    private func scheduleCorrection() {
        guard !pending, !correcting, held != nil else { return }
        pending = true
        let token = generation
        DispatchQueue.main.async { [weak self] in
            guard let self, self.generation == token else { return }
            self.pending = false
            self.correct()
        }
    }

    static func texts(in doc: NSView) -> [(NSTextView, CGRect)] {
        var all: [(NSTextView, CGRect)] = []
        func walk(_ v: NSView) {
            if let t = v as? SelTextView {
                let f = t.convert(t.bounds, to: doc)
                if f.height > 1 { all.append((t, f)) }
                return
            }
            for c in v.subviews where !c.isHidden { walk(c) }
        }
        walk(doc)
        return all
    }
    static func textAt(_ y: CGFloat, in doc: NSView, visible: CGRect) -> (NSTextView, CGRect)? {
        texts(in: doc).filter { $0.1.maxY > y && $0.1.minY < visible.maxY }.min { $0.1.minY < $1.1.minY }
    }
    private func note() {
        guard held == nil, let s = scroll, let doc = s.documentView, doc.isFlipped else { return }
        let y = s.contentView.bounds.minY + s.contentInsets.top
        guard let (raw, f) = Self.textAt(y, in: doc, visible: s.contentView.bounds),
              let v = raw as? SelTextView, !v.anchorID.isEmpty,
              let lm = v.layoutManager, let c = v.textContainer, lm.numberOfGlyphs > 0 else { return }
        let point = NSPoint(x: 0, y: max(0, y - f.minY))
        let glyph = min(lm.numberOfGlyphs - 1, lm.glyphIndex(for: point, in: c))
        let line = lm.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        let character = lm.characterIndexForGlyph(at: glyph)
        mark = Mark(identity: v.anchorID, text: v.string, character: character, lineOffset: y - f.minY - line.minY)
    }
    private func correct() {
        guard !correcting, let m = held, let s = scroll, let doc = s.documentView else { return }
        guard let (raw, f) = Self.texts(in: doc).first(where: { ($0.0 as? SelTextView)?.anchorID == m.identity }),
              let v = raw as? SelTextView, v.string == m.text,
              let lm = v.layoutManager, let c = v.textContainer,
              m.character < (v.string as NSString).length else { return }
        // A real container layout is required for selection/glyph geometry too.
        // RichText has already measured this visible paragraph at the new width.
        lm.ensureLayout(for: c)
        let glyph = lm.glyphIndexForCharacter(at: m.character)
        guard glyph < lm.numberOfGlyphs else { return }
        let line = lm.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        let clip = s.contentView, b = clip.bounds
        let y = f.minY + line.minY + m.lineOffset - s.contentInsets.top
        let point = clip.constrainBoundsRect(NSRect(x: b.minX, y: y, width: b.width, height: b.height)).origin
        guard abs(point.y - b.minY) > 0.5 else { return }
        correcting = true
        clip.scroll(to: point); s.reflectScrolledClipView(clip)
        correcting = false
        Self.say("character hold \(m.identity):\(m.character) delta=\(Int(point.y - b.minY))")
    }
    deinit {
        NotificationCenter.default.removeObserver(self)
        if let inputMonitor { NSEvent.removeMonitor(inputMonitor) }
        finish?.cancel()
    }
}

// 开发用，平时不运行：READER_ANCHORTEST=结果写到哪个文件。打开文献（READER_OPEN）后卷到全文四成处，
// 收放右栏四次，每次之后记下画面顶上是哪一段、在这一段的几分之几。
enum AnchorProbe {
    private static var started = false
    @MainActor static func startIfAsked(_ s: NSScrollView) {
        guard !started, let out = ProcessInfo.processInfo.environment["READER_ANCHORTEST"] else { return }
        started = true
        Task { @MainActor in
            var lines: [String] = []
            @MainActor func state(_ name: String) {
                guard let doc = s.documentView else { return }
                let b = s.contentView.bounds, y = b.minY + s.contentInsets.top
                var what = "（画面上没有文字）"
                if let (t, f) = AnchorView.textAt(y, in: doc, visible: b) {
                    what = String(format: "%.3f", (y - f.minY) / f.height) + "\t" + String(t.string.prefix(24)).replacingOccurrences(of: "\n", with: " ")
                }
                what += "\t段数 \(AnchorView.texts(in: doc).count)"
lines += AnchorView.log; AnchorView.log = []
                lines.append("\(name)\tw=\(Int(b.width))\ty=\(Int(b.minY))\tdoc=\(Int(doc.frame.height))\t\(what)")
                try? lines.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8)
            }
            NSApp.activate(ignoringOtherApps: true); s.window?.makeKeyAndOrderFront(nil)      // 在后台时懒加载的段落不画，量不到
            try? await Task.sleep(for: .seconds(6))
            let clip = s.contentView
            // 像手卷那样一小步一小步卷下去（一步跳到很远，懒加载的段落来不及画，画面是空的）
            for _ in 0..<300 {
                clip.scroll(to: NSPoint(x: clip.bounds.minX, y: clip.bounds.minY + 40)); s.reflectScrolledClipView(clip)
                try? await Task.sleep(for: .milliseconds(16))
            }
            try? await Task.sleep(for: .seconds(1)); state("start")
            for k in 0..<4 {
                let d = UserDefaults.standard
                d.set(!(d.object(forKey: "showSide") as? Bool ?? true), forKey: "showSide")
                try? await Task.sleep(for: .milliseconds(1500)); state("toggle \(k) side=\(d.bool(forKey: "showSide"))")
            }
            lines.append("done"); try? lines.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8)
        }
    }
}

// 开发用，平时不运行：READER_KNOBTEST=结果写到哪个文件。打开文献（READER_OPEN）后，像按住滚动条滑块拖动那样一步跳很远，
// 从头拖到底再拖回来，记下每一步主线程被占住多久（拖滑块卡死的问题用它复现和复测）。
enum KnobProbe {
    private static var started = false
    // 从启动起盯着主线程：每 10 毫秒该轮到一次，隔得久了就是被占住了
    nonisolated(unsafe) static var gaps: [Double] = []
    nonisolated(unsafe) static var note = ""
    nonisolated(unsafe) static var seen = 0, top = -1      // 「画面上有哪些块」的通知来了几次、最近一次最上面是哪一块
    nonisolated(unsafe) private static var lastTick = 0.0
    static func watchIfAsked() {
        guard ProcessInfo.processInfo.environment["READER_KNOBTEST"] != nil else { return }
        lastTick = CACurrentMediaTime()
        let t = Timer(timeInterval: 0.01, repeats: true) { _ in
            let now = CACurrentMediaTime(); if now - lastTick > 0.05 { gaps.append(now - lastTick) }; lastTick = now
        }
        RunLoop.main.add(t, forMode: .common)
    }
    static func memMB() -> Int {
        var info = task_vm_info_data_t(), count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let r = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
        return r == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : -1
    }
    @MainActor static func startIfAsked(_ s: NSScrollView) {
        guard !started, let out = ProcessInfo.processInfo.environment["READER_KNOBTEST"] else { return }
        started = true
        Task { @MainActor in
            var lines: [String] = []
            func flush() { try? lines.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8) }
            NSApp.activate(ignoringOtherApps: true); s.window?.makeKeyAndOrderFront(nil)      // 在后台时懒加载的段落不画，量不到
            try? await Task.sleep(for: .seconds(6))
            let g = gaps; gaps = []
            lines.append(String(format: "open: stalls=%d worst=%.2f sum=%.2f doc=%d texts=%d mem=%dMB", g.count, g.max() ?? 0, g.reduce(0, +), Int(s.documentView?.frame.height ?? 0),
                                s.documentView.map { AnchorView.texts(in: $0).count } ?? 0, Self.memMB())); flush()
            let clip = s.contentView
            let steps = Int(ProcessInfo.processInfo.environment["READER_KNOBSTEPS"] ?? "") ?? 40
            // READER_RESIZEONLY：只量改窗口宽度（系统滚动条隐藏之后，下面拖滑块那一段跑不了）。先卷到四成处，再一步步变窄、变宽
            if ProcessInfo.processInfo.environment["READER_RESIZEONLY"] != nil, let w = s.window {
                if let doc = s.documentView { clip.scroll(to: NSPoint(x: clip.bounds.minX, y: max(0, (doc.frame.height - clip.bounds.height) * 0.4))); s.reflectScrolledClipView(clip) }
                try? await Task.sleep(for: .seconds(2)); gaps = []
                let t1 = CACurrentMediaTime()
                for (i, d) in (Array(repeating: -12.0, count: 20) + Array(repeating: 12.0, count: 20)).enumerated() {
                    var f = w.frame; f.size.width += d; w.setFrame(f, display: true)
                    try? await Task.sleep(for: .milliseconds(30))
                    if i == 19 { try? await Task.sleep(for: .seconds(2)) }
                }
                try? await Task.sleep(for: .seconds(2))
                let g = gaps
                lines.append(String(format: "resize: wall=%.2f stalls=%d worst=%.2f sum=%.2f doc=%d texts=%d mem=%dMB", CACurrentMediaTime() - t1, g.count, g.max() ?? 0, g.reduce(0, +),
                                    Int(s.documentView?.frame.height ?? 0), s.documentView.map { AnchorView.texts(in: $0).count } ?? 0, memMB())); flush()
                // 拖分栏线：分栏线就是在改这两个存着的宽度，每挪一点改一次
                for key in ["listWidth", "inspWidth"] {
                    let d0 = UserDefaults.standard.double(forKey: key); let base = d0 > 0 ? d0 : (key == "listWidth" ? 320 : 300)
                    gaps = []
                    let t2 = CACurrentMediaTime()
                    for i in 0..<40 {
                        UserDefaults.standard.set(base + Double(i < 20 ? -(i + 1) * 5 : -(40 - i - 1) * 5), forKey: key)
                        try? await Task.sleep(for: .milliseconds(30))
                    }
                    try? await Task.sleep(for: .seconds(2))
                    let g2 = gaps
                    lines.append(String(format: "grip %@: wall=%.2f stalls=%d worst=%.2f sum=%.2f", key, CACurrentMediaTime() - t2, g2.count, g2.max() ?? 0, g2.reduce(0, +))); flush()
                    if d0 > 0 { UserDefaults.standard.set(d0, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
                }
                // 收放右栏四次：量滑动的那几帧
                if let sc = w.screen { var f = w.frame; f.size.width = min(sc.visibleFrame.width, 1800); f.origin.x = sc.visibleFrame.minX; w.setFrame(f, display: true) }
                try? await Task.sleep(for: .seconds(2)); gaps = []
                for _ in 0..<4 {
                    withAnimation(.snappy(duration: 0.34)) { ReaderHub.shared.act?.side.wrappedValue.toggle() }
                    try? await Task.sleep(for: .milliseconds(900))
                }
                let g3 = gaps
                lines.append(String(format: "side x4: stalls=%d worst=%.2f sum=%.2f slack=%d full=%d", g3.count, g3.max() ?? 0, g3.reduce(0, +), Int(ColumnSlack.slack), ColumnSlack.full ? 1 : 0)); flush()
                lines.append("done"); flush()
                return
            }
            // READER_KNOBREAL：走系统自己的拖滑块流程（NSScroller.trackKnob）。先把「拖动、松开」事件排进应用自己的事件队列，再把「按下」交给滚动条
            if ProcessInfo.processInfo.environment["READER_KNOBREAL"] != nil, let sc = s.verticalScroller, let win = s.window {
                if ProcessInfo.processInfo.environment["READER_KNOBLEGACY"] != nil { s.scrollerStyle = .legacy; try? await Task.sleep(for: .milliseconds(500)) }
                s.flashScrollers()
                try? await Task.sleep(for: .milliseconds(300))
                let knob = sc.convert(sc.rect(for: .knob), to: nil), slot = sc.convert(sc.rect(for: .knobSlot), to: nil)
                lines.append("knob \(knob) slot \(slot) style \(sc.scrollerStyle.rawValue)"); flush()
                let windowNumber = win.windowNumber
                func ev(_ t: NSEvent.EventType, _ p: NSPoint) -> NSEvent {
                    NSEvent.mouseEvent(with: t, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
                }
                let x = knob.midX, y0 = knob.midY, span = slot.height - knob.height
                // 窗口坐标 y 朝上：往下拖是 y 变小。拖到底，再拖回一半
                // 从滑块现在的位置拖到底，再拖到顶，再来回乱跳几次
                let bottom = slot.minY + knob.height / 2, topY = slot.maxY - knob.height / 2
                var pts: [CGFloat] = (1...steps).map { y0 + (bottom - y0) * CGFloat($0) / CGFloat(steps) }
                pts += (1...steps).map { bottom + (topY - bottom) * CGFloat($0) / CGFloat(steps) }
                for j in 0..<steps { pts.append(bottom + span * CGFloat((j * 37) % 100) / 100) }
                // 事件像真的鼠标那样隔 16 毫秒来一个（定时器挂在拖动时也会跑的模式上）；两次之间隔了多久就是主线程被占了多久
                var k = 0, last = CACurrentMediaTime(), worst = 0.0
                let timer = Timer(timeInterval: 0.016, repeats: true) { t in
                    let now = CACurrentMediaTime(); worst = max(worst, now - last - 0.016)
                    if now - last > 0.2 { lines.append(String(format: "  stall %.2f at step %d y=%d doc=%d", now - last, k, Int(clip.bounds.minY), Int(s.documentView?.frame.height ?? 0))); flush() }
                    last = now
                    if k % 20 == 0 { lines.append("  step \(k) y=\(Int(clip.bounds.minY)) doc=\(Int(s.documentView?.frame.height ?? 0))") }
                    if k < pts.count { NSApp.postEvent(ev(.leftMouseDragged, NSPoint(x: x, y: pts[k])), atStart: false); k += 1 }
                    else { NSApp.postEvent(ev(.leftMouseUp, NSPoint(x: x, y: pts.last ?? y0)), atStart: false); t.invalidate() }
                }
                RunLoop.main.add(timer, forMode: .common)
                defer {
                    lines.append("visible callbacks=\(seen) top=\(top) \(note) texts=\(s.documentView.map { AnchorView.texts(in: $0).count } ?? -1)")
                    let g = gaps
                    lines.append(String(format: "drag: stalls=%d worst=%.2f sum=%.2f", g.count, g.max() ?? 0, g.reduce(0, +)))
                    lines.append(String(format: "worst gap=%.3f steps=%d", worst, k)); flush()
                }
                let t0 = CACurrentMediaTime()
                lines.append("drag begin y=\(Int(clip.bounds.minY)) doc=\(Int(s.documentView?.frame.height ?? 0))"); flush()
                sc.mouseDown(with: ev(.leftMouseDown, NSPoint(x: x, y: y0)))
                lines.append(String(format: "done real wall=%.2f y=%d doc=%d", CACurrentMediaTime() - t0, Int(clip.bounds.minY), Int(s.documentView?.frame.height ?? 0))); flush()
                if ProcessInfo.processInfo.environment["READER_KNOBRESIZE"] != nil, let w = s.window {      // 改窗口宽度：每一步都要重排
                    try? await Task.sleep(for: .seconds(1)); gaps = []
                    let t1 = CACurrentMediaTime()
                    for (i, d) in (Array(repeating: -12.0, count: 20) + Array(repeating: 12.0, count: 20)).enumerated() {
                        var f = w.frame; f.size.width += d; w.setFrame(f, display: true)
                        try? await Task.sleep(for: .milliseconds(30))
                        if i == 19 {      // 变窄之后停一下：这时正文重排一次
                            try? await Task.sleep(for: .milliseconds(800))
                            lines.append(String(format: "  narrow: stalls=%d worst=%.2f doc=%d win=%d clip=%d text=%d", gaps.count, gaps.max() ?? 0, Int(s.documentView?.frame.height ?? 0), Int(w.frame.width), Int(clip.bounds.width),
                                                Int(s.documentView.flatMap { AnchorView.texts(in: $0).first?.0.frame.width } ?? 0))); flush()
                            try? await Task.sleep(for: .seconds(3))
                            lines.append("  narrow later doc=\(Int(s.documentView?.frame.height ?? 0))"); flush()
                        }
                    }
                    try? await Task.sleep(for: .seconds(2))
                    let g = gaps
                    lines.append(String(format: "resize: wall=%.2f stalls=%d worst=%.2f sum=%.2f doc=%d mem=%dMB", CACurrentMediaTime() - t1, g.count, g.max() ?? 0, g.reduce(0, +), Int(s.documentView?.frame.height ?? 0), memMB())); flush()
                }
                return
            }
            var worst = 0.0, total = 0.0
            let began = CACurrentMediaTime()
            for pass in 0..<2 {
                for i in 1...steps {
                    guard let doc = s.documentView else { break }
                    let f = pass == 0 ? Double(i) / Double(steps) : 1 - Double(i) / Double(steps)
                    let y = max(0, (doc.frame.height - clip.bounds.height) * f)
                    let t0 = CACurrentMediaTime()
                    clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y)); s.reflectScrolledClipView(clip)
                    try? await Task.sleep(for: .milliseconds(16))
                    let dt = CACurrentMediaTime() - t0 - 0.016
                    worst = max(worst, dt); total += max(0, dt)
                    lines.append(String(format: "pass %d step %d\ty=%d\tdoc=%d\tstall=%.3f", pass, i, Int(clip.bounds.minY), Int(doc.frame.height), dt))
                    flush()
                }
            }
            lines.append(String(format: "done worst=%.3f total=%.3f wall=%.1f", worst, total, CACurrentMediaTime() - began)); flush()
        }
    }
}

// Diagnostic geometry counters; they do not alter animations or visibility.
@MainActor enum ColumnSlack {
    static var slack: CGFloat = -1, full = false
}
