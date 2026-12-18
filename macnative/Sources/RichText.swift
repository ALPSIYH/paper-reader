import SwiftUI
import AppKit

// 正文的一段：系统的文本控件（能取到划选的文字、能两端对齐），右键菜单由外面给。
struct MenuEntry { let title: String; let run: () -> Void }

struct RichText: NSViewRepresentable {
    let text: NSAttributedString
    var saying: String? = nil                    // 正在朗读的那一句（浅蓝底）
    var query: String = ""                       // 查找的字（蓝底）
    var anchorID: String = ""                    // 稳定段落标识；定位不依赖文字内容
    let menu: (String?) -> [MenuEntry?]          // 参数是划选的文字（没有划选是 nil）；nil 的项画成分隔线

    func makeNSView(context: Context) -> SelTextView {
        let v: SelTextView
        // 这一段在后台已经排好版：整套（文字、排版、容器）直接交给新的文字控件，这一帧不用再排
        if let l = Typo.availableLayout(for: text) {
            v = SelTextView(frame: NSRect(x: 0, y: 0, width: l.width, height: l.height), textContainer: l.container)
            v.laid = l; v.measured = (l.width, l.height)
        } else {
            v = SelTextView(usingTextLayoutManager: false)
            // 先把宽度定好再放文字：不然会先按宽度 0 整段排一遍
            if Typo.warmWidth > 0 { v.setFrameSize(NSSize(width: Typo.warmWidth, height: 10)) }
            v.textContainer?.lineFragmentPadding = 0
            v.textContainer?.widthTracksTextView = true
            v.textStorage?.setAttributedString(text)
        }
        v.isEditable = false; v.isSelectable = true; v.drawsBackground = false; v.isRichText = true
        v.usesFontPanel = false; v.usesFindBar = false
        v.textContainerInset = .zero
        v.isVerticallyResizable = false; v.isHorizontallyResizable = false
        v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        v.source = text
        v.anchorID = anchorID
        v.entries = menu
        v.mark(saying: saying, query: query)
        return v
    }
    func updateNSView(_ v: SelTextView, context: Context) {
        // 排好的文字是记下来的同一个对象：比一下是不是同一个就够了，不用逐字比
        if v.source !== text {
            // 这一套排版要改成别的文字了：不能再留在「排好的」里给原来那段用
            if let l = v.laid { Typo.discard(l); l.text = text }    // 保留当前 TextKit 对象的所有权，只更新其文字身份
            v.textStorage?.setAttributedString(text); v.source = text
            v.measured = nil; v.marked = nil
        }
        v.entries = menu
        v.anchorID = anchorID
        v.mark(saying: saying, query: query)
    }
    // 控件卷出画面被收走：排好的那一套留着，卷回来直接再用
    static func dismantleNSView(_ v: SelTextView, coordinator: ()) {
        guard let l = v.laid, l.text === v.source else { return }
        if v.marked != nil, let lm = v.layoutManager {
            lm.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: (v.string as NSString).length))
        }
        v.laid = nil
        l.container.textView = nil
    }
    // 量高度：同一份文字、同一个宽度量过就直接用（卷动时系统会反复来问）
    func sizeThatFits(_ proposal: ProposedViewSize, nsView v: SelTextView, context: Context) -> CGSize? {
        var width = proposal.width ?? v.measured?.width ?? 600
        if !width.isFinite || width <= 0 { width = v.measured?.width ?? 600 }
        width = max(40, width.rounded())
        Typo.noteWidth(width, anchorID: anchorID)
        return v.fittingSize(text: text, width: width)
    }
}

final class SelTextView: NSTextView {
    var anchorID: String = ""
    var entries: (String?) -> [MenuEntry?] = { _ in [] }
    private var actions: [() -> Void] = []
    var source: NSAttributedString?                       // 现在显示的是哪一份排好的文字
    var measured: (width: CGFloat, height: CGFloat)?
    var marked: (saying: String?, query: String)?
    var laid: Typo.Laid?                                  // 用的是后台排好的那一套（文字不归控件管，这里拿着）

    // 独立于 SwiftUI 的实际测量入口，便于在真实 NSTextView 上核对高度、字形与选区。
    func fittingSize(text: NSAttributedString, width: CGFloat) -> CGSize? {
        if EvLog.on { EvLog.count("STF-call") }
        if TextLayoutMetrics.enabled { TextLayoutMetrics.recordMeasure(view: self, width: width) }
        guard let c = textContainer, let lm = layoutManager else { return nil }
        let sameContainerWidth = c.containerSize.width == width
        if let m = measured, m.width == width, sameContainerWidth {
            if TextLayoutMetrics.enabled { TextLayoutMetrics.recordHit(anchorID: anchorID, width: width, local: true) }
            return CGSize(width: width, height: m.height)
        }
        let key = Typo.HeightKey(text: ObjectIdentifier(text), width: width)
        // 缓存高度也必须配上相同的实际容器宽度；否则字形、选区命中会用旧宽度。
        if !sameContainerWidth { c.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude) }
        if laid == nil, let e = Typo.heights[key], e.text === text {
            measured = (width, e.height)
            if TextLayoutMetrics.enabled { TextLayoutMetrics.recordHit(anchorID: anchorID, width: width, local: false) }
            return CGSize(width: width, height: e.height)
        }
        if EvLog.on { EvLog.count("STF-layout"); EvLog.count("STF-w\(Int(width)) len\(text.length / 500 * 500)") }
        let began = TextLayoutMetrics.enabled ? CACurrentMediaTime() : 0
        lm.ensureLayout(for: c)
        let h = ceil(lm.usedRect(for: c).height)
        if TextLayoutMetrics.enabled { TextLayoutMetrics.recordLayout(CACurrentMediaTime() - began, anchorID: anchorID, width: width, sameMeasuredWidth: measured?.width == width) }
        measured = (width, h)
        if let l = laid { l.width = width; l.height = h }
        if Typo.heights.count > 8000 { Typo.heights.removeAll() }
        Typo.heights[key] = Typo.Height(text: text, height: h)
        return CGSize(width: width, height: h)
    }

    // 正在读的句子、查找命中：画在排好的文字上面的一层底色，只重画，不重新排版
    func mark(saying: String?, query: String) {
        if let m = marked, m.saying == saying, m.query == query { return }
        marked = (saying, query)
        guard let lm = layoutManager else { return }
        let ns = string as NSString, all = NSRange(location: 0, length: ns.length)
        lm.removeTemporaryAttribute(.backgroundColor, forCharacterRange: all)
        if let s = saying.map({ Typo.clean($0) }), !s.isEmpty {
            let r = ns.range(of: s)
            if r.location != NSNotFound { lm.addTemporaryAttribute(.backgroundColor, value: NSColor.controlAccentColor.withAlphaComponent(0.16), forCharacterRange: r) }
        }
        if !query.isEmpty {
            var from = 0
            while from < ns.length {
                let r = ns.range(of: query, options: [.caseInsensitive], range: NSRange(location: from, length: ns.length - from))
                if r.location == NSNotFound { break }
                lm.addTemporaryAttribute(.backgroundColor, value: NSColor.controlAccentColor.withAlphaComponent(0.28), forCharacterRange: r)
                from = r.location + max(1, r.length)
            }
        }
    }

    static var clickedSentence: String?                   // 右键点在哪一句上（菜单里「从这一句开始朗读」用）
    private func sentence(at event: NSEvent) -> String? {
        let ns = string as NSString
        guard ns.length > 0, let lm = layoutManager, let c = textContainer else { return nil }
        let pt = convert(event.locationInWindow, from: nil)
        let g = lm.glyphIndex(for: pt, in: c)
        guard lm.boundingRect(forGlyphRange: NSRange(location: g, length: 1), in: c).insetBy(dx: -2, dy: -2).contains(pt) else { return nil }
        let at = min(max(0, lm.characterIndexForGlyph(at: g)), ns.length - 1)
        let ends = CharacterSet(charactersIn: "。！？!?；;")
        var a = at, b = at
        while a > 0, let u = Unicode.Scalar(ns.character(at: a - 1)), !ends.contains(u), !(u == "." && a < ns.length && ns.character(at: a) == 32) { a -= 1 }
        while b < ns.length, let u = Unicode.Scalar(ns.character(at: b)), !ends.contains(u), !(u == "." && (b + 1 == ns.length || ns.character(at: b + 1) == 32)) { b += 1 }
        let s = ns.substring(with: NSRange(location: a, length: min(ns.length, b + 1) - a)).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.count >= 2 ? s : nil
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        Self.clickedSentence = sentence(at: event)
        let r = selectedRange()
        let sel = r.length > 0 ? (string as NSString).substring(with: r).trimmingCharacters(in: .whitespacesAndNewlines) : nil
        let m = NSMenu(); actions = []
        for e in entries(sel?.isEmpty == false ? sel : nil) {
            guard let e else { m.addItem(.separator()); continue }
            let item = NSMenuItem(title: e.title, action: #selector(fire(_:)), keyEquivalent: "")
            item.target = self; item.tag = actions.count; actions.append(e.run)
            m.addItem(item)
        }
        return m
    }
    @objc private func fire(_ sender: NSMenuItem) { if actions.indices.contains(sender.tag) { actions[sender.tag]() } }
}

// 仅开发验证时开启：READER_TEXTMETRICS=绝对路径，每两秒追加 JSONL；=1 时写标准错误。
// 正常运行没有计时器、计时调用或日志；仅保留一个静态布尔判断。
@MainActor enum TextLayoutMetrics {
    nonisolated static let destination = ProcessInfo.processInfo.environment["READER_TEXTMETRICS"]
    nonisolated static let enabled = destination?.isEmpty == false
    static var calls = 0, localHits = 0, sharedHits = 0, layouts = 0
    static var layoutSeconds = 0.0, maxLayoutSeconds = 0.0
    static var prefetchLookups = 0, prefetchLayouts = 0, generations = 0
    static var prefetchSeconds = 0.0
    private static var timer: Timer?
    private static var stageObserver: NSObjectProtocol?
    private static var stage = "unmeasured", sequence = 0
    private static var intervalStart = CACurrentMediaTime()
    private static var lastWidth: CGFloat?
    private static var widthTransitions = 0
    private struct Key: Hashable { let anchorID: String; let width: CGFloat }
    private struct Counts {
        var calls = 0, local = 0, shared = 0, layouts = 0
        var containerMismatch = 0, frameMismatch = 0, fractionalFrame = 0, fractionalContainer = 0
        var sameMeasuredContainerMismatch = 0, sameWidthRecomputes = 0
        var layoutSeconds = 0.0, first = 0.0, last = 0.0
        var firstFrame = 0.0, firstContainer = 0.0, lastFrame = 0.0, lastContainer = 0.0
    }
    // 每个输出区间保留全部段落/宽度，不用 top-N 截断；阶段切换先 flush 再清空区间。
    private static var interval: [Key: Counts] = [:]
    static func start() {
        guard enabled, timer == nil else { return }
        intervalStart = CACurrentMediaTime()
        stageObserver = NotificationCenter.default.addObserver(forName: Notification.Name("ReaderRegressionStage"), object: nil, queue: .main) { notice in
            MainActor.assumeIsolated {
                flush(reason: "stage_boundary")
                stage = notice.object as? String ?? "unmeasured"
                intervalStart = CACurrentMediaTime()
                lastWidth = nil
            }
        }
        let t = Timer(timeInterval: 2, repeats: true) { _ in MainActor.assumeIsolated { flush(reason: "timer") } }
        RunLoop.main.add(t, forMode: .common); timer = t
    }
    static func recordMeasure(view: SelTextView, width: CGFloat) {
        start(); calls += 1
        let now = CACurrentMediaTime(), key = Key(anchorID: view.anchorID, width: width)
        var c = interval[key, default: Counts()]
        let container = view.textContainer?.containerSize.width ?? 0, frame = view.frame.width
        if c.calls == 0 { c.first = now; c.firstFrame = Double(frame); c.firstContainer = Double(container) }
        c.calls += 1; c.last = now; c.lastFrame = Double(frame); c.lastContainer = Double(container)
        if container != width { c.containerMismatch += 1 }
        if frame != width { c.frameMismatch += 1 }
        if abs(frame - frame.rounded()) > 0.0001 { c.fractionalFrame += 1 }
        if abs(container - container.rounded()) > 0.0001 { c.fractionalContainer += 1 }
        if view.measured?.width == width && container != width { c.sameMeasuredContainerMismatch += 1 }
        if let lastWidth, lastWidth != width { widthTransitions += 1 }
        lastWidth = width
        interval[key] = c
    }
    static func recordHit(anchorID: String, width: CGFloat, local: Bool) {
        let key = Key(anchorID: anchorID, width: width)
        if local { localHits += 1; interval[key, default: Counts()].local += 1 }
        else { sharedHits += 1; interval[key, default: Counts()].shared += 1 }
    }
    static func recordLayout(_ seconds: Double, anchorID: String, width: CGFloat, sameMeasuredWidth: Bool) {
        layouts += 1; layoutSeconds += seconds; maxLayoutSeconds = max(maxLayoutSeconds, seconds)
        let key = Key(anchorID: anchorID, width: width)
        interval[key, default: Counts()].layouts += 1
        interval[key, default: Counts()].layoutSeconds += seconds
        if sameMeasuredWidth { interval[key, default: Counts()].sameWidthRecomputes += 1 }
    }
    static func recordPrefetch(_ seconds: Double) { prefetchLayouts += 1; prefetchSeconds += seconds }
    static func snapshot() -> [String: Any] {
        ["measure_calls": calls, "local_cache_hits": localHits, "shared_height_hits": sharedHits,
         "sync_layouts": layouts, "sync_layout_ms": layoutSeconds * 1000, "max_sync_layout_ms": maxLayoutSeconds * 1000,
         "prefetch_lookups": prefetchLookups, "prefetch_layouts": prefetchLayouts,
         "prefetch_layout_ms": prefetchSeconds * 1000, "document_generations": generations,
         "cached_layouts": Typo.laid.count, "cached_characters": Typo.laid.values.reduce(0) { $0 + $1.text.length }]
    }
    static func flush(reason: String = "explicit") {
        guard enabled, let destination else { return }
        let now = CACurrentMediaTime()
        var row = snapshot()
        row["schema"] = 2; row["monotonic"] = now; row["interval_start_monotonic"] = intervalStart
        row["stage"] = stage; row["reason"] = reason; row["sequence"] = sequence
        row["interval_width_transitions"] = widthTransitions
        row["interval_unique_anchor_ids"] = Set(interval.keys.map(\.anchorID)).count
        row["interval_unique_widths"] = Set(interval.keys.map(\.width)).count
        row["interval_anchor_widths"] = interval.keys.sorted {
            $0.anchorID == $1.anchorID ? $0.width < $1.width : $0.anchorID < $1.anchorID
        }.map { key -> [String: Any] in
            let c = interval[key]!
            return ["anchor_id": key.anchorID, "width": Double(key.width), "calls": c.calls,
                    "local_hits": c.local, "shared_hits": c.shared, "sync_layouts": c.layouts,
                    "sync_layout_ms": c.layoutSeconds * 1000, "same_width_recomputes": c.sameWidthRecomputes,
                    "container_width_mismatch": c.containerMismatch, "frame_width_mismatch": c.frameMismatch,
                    "same_measured_width_container_mismatch": c.sameMeasuredContainerMismatch,
                    "fractional_frame_width": c.fractionalFrame, "fractional_container_width": c.fractionalContainer,
                    "first_monotonic": c.first, "last_monotonic": c.last,
                    "first_frame_width": c.firstFrame, "last_frame_width": c.lastFrame,
                    "first_container_width": c.firstContainer, "last_container_width": c.lastContainer]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) else { return }
        if destination == "1" { FileHandle.standardError.write(data + Data([10])) }
        else {
            if !FileManager.default.fileExists(atPath: destination) {
                guard FileManager.default.createFile(atPath: destination, contents: nil) else { return }
            }
            guard let file = FileHandle(forWritingAtPath: destination) else { return }
            do { try file.seekToEnd(); try file.write(contentsOf: data + Data([10])); try file.close() }
            catch { try? file.close(); return }
        }
        sequence += 1; interval.removeAll(keepingCapacity: true); widthTransitions = 0; intervalStart = now
    }
}

extension Typo {
    // Dynamic to preserve the appearance when cached strings are reused.
    static let enColor = NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let highContrast = appearance.name == .accessibilityHighContrastAqua ||
            appearance.name == .accessibilityHighContrastDarkAqua
        return NSColor(white: dark ? 1 : 0, alpha: highContrast ? 0.86 : 0.67)
    }
    struct HeightKey: Hashable { let text: ObjectIdentifier; let width: CGFloat }
    // 量过的段落高度（文字对象 + 宽度）。带着那个对象的弱引用：对象没了、地址被别的对象占了，就不认
    struct Height { weak var text: NSAttributedString?; let height: CGFloat }
    @MainActor static var heights: [HeightKey: Height] = [:]
    private static let fontCache = NSCache<NSString, NSFont>()
    static func nsFont(_ size: Double, _ weight: NSFont.Weight, cjk: Bool) -> NSFont {
        let key = "\(size)|\(weight.rawValue)|\(cjk)|\(serifCJK)" as NSString
        if let f = fontCache.object(forKey: key) { return f }
        let f = makeFont(size, weight, cjk: cjk)
        fontCache.setObject(f, forKey: key)
        return f
    }
    private static func makeFont(_ size: Double, _ weight: NSFont.Weight, cjk: Bool) -> NSFont {
        if cjk, serifCJK, hasHan, let f = NSFont(name: han + (heavy(weight) ? "-Bold" : weight.rawValue < NSFont.Weight.regular.rawValue ? "-Regular" : "-Medium"), size: size) { return f }
        return NSFont.systemFont(ofSize: size, weight: weight)
    }

    // 正文一段的排好的文字：字体、行距、两端对齐（中文）、汉字与西文之间的空、连着的全角标点挤压、脚注上标、
    // 高亮（黄）、正在朗读的那一句（浅蓝）、查找到的字（蓝）
    // 排一段要逐字看一遍（字距、标点挤压），卷动时同一段会被要很多次：排过的记下来
    private static let nsCache: NSCache<NSString, NSAttributedString> = { let c = NSCache<NSString, NSAttributedString>(); c.countLimit = 3000; return c }()
    static func ns(_ raw: String, size: Double, color: NSColor = .labelColor, lineSpacing: Double, marks: [String] = [], saying: String? = nil, query: String = "") -> NSAttributedString {
        let key = [serifCJK ? "s" : "p", String(size), String(lineSpacing), color === enColor ? "E" : color == .labelColor ? "L" : color.description, marks.joined(separator: "\u{1}"), saying ?? "", query, raw].joined(separator: "\u{2}") as NSString
        if let hit = nsCache.object(forKey: key) { return hit }
        let out = nsBuild(raw, size: size, color: color, lineSpacing: lineSpacing, marks: marks, saying: saying, query: query)
        nsCache.setObject(out, forKey: key)
        return out
    }
    // 后台排好的一段：文字、排版、容器一整套。新的文字控件拿去就能用，不用在卷动的那一帧里排版
    // 后台独占构造，交给 MainActor 后后台不再访问内部的 TextKit 对象。
    final class Laid: @unchecked Sendable {
        var text: NSAttributedString
        let storage: NSTextStorage, container: NSTextContainer
        var width: CGFloat, height: CGFloat
        init(_ a: NSAttributedString, width w: CGFloat) {
            text = a; storage = NSTextStorage(attributedString: a)
            let lm = NSLayoutManager()
            container = NSTextContainer(size: NSSize(width: w, height: .greatestFiniteMagnitude))
            container.lineFragmentPadding = 0; container.widthTracksTextView = true
            lm.addTextContainer(container); storage.addLayoutManager(lm); lm.ensureLayout(for: container)
            width = w; height = ceil(lm.usedRect(for: container).height)
        }
    }
    @MainActor static var laid: [ObjectIdentifier: Laid] = [:]
    @MainActor static var warmWidth: CGFloat = 0                      // 正文现在的行宽（第一次量的时候记下）
    private struct WarmSource: Sendable {
        let anchorID: String, raw: String
        let size: Double, lineSpacing: Double
        let english: Bool
    }
    // 仅保存轻量的段落描述；按最近请求的段落预排附近内容，不在每次缩放后重排全文。
    @MainActor private static var warmSources: [WarmSource] = []
    @MainActor private static var warmIndices: [String: Int] = [:]
    @MainActor private static var warmFocus = 0
    @MainActor private static var plannedRange = 0..<0
    @MainActor private static var warmGen = 0
    @MainActor private static var planGen = 0
    @MainActor private static var layTask: Task<Void, Never>?
    @MainActor private static var cacheOrder: [ObjectIdentifier] = []
    static let layoutCacheLimit = 96
    static let layoutCharacterLimit = 120_000
    private static let warmWindow = 64

    @MainActor static func availableLayout(for text: NSAttributedString) -> Laid? {
        let key = ObjectIdentifier(text)
        guard let l = laid[key], l.text === text, l.container.textView == nil else { return nil }
        cacheOrder.removeAll { $0 == key }; cacheOrder.append(key)
        return l
    }
    @MainActor static func discard(_ l: Laid) {
        let key = ObjectIdentifier(l.text)
        if laid[key] === l { laid[key] = nil; cacheOrder.removeAll { $0 == key } }
    }
    @MainActor private static func keep(_ l: Laid) {
        let key = ObjectIdentifier(l.text)
        laid[key] = l
        cacheOrder.removeAll { $0 == key }; cacheOrder.append(key)
        var characters = laid.values.reduce(0) { $0 + $1.text.length }
        while laid.count > layoutCacheLimit || characters > layoutCharacterLimit {
            guard let oldest = cacheOrder.first else { break }
            cacheOrder.removeFirst()
            if let removed = laid.removeValue(forKey: oldest) { characters -= removed.text.length }
            // 可见控件自己持有它的布局；移出预排缓存不会改动控件、选区或字形。
        }
    }

    @MainActor static func noteWidth(_ w: CGFloat, anchorID: String = "") {
        if let i = warmIndices[anchorID] { warmFocus = i }
        if w != warmWidth {
            warmWidth = w
            warmNearby(after: 0.25)       // 只延后后台的预取；可见正文始终按当前宽度实时排版
        } else if !warmSources.isEmpty,
                  !plannedRange.contains(warmFocus) || warmFocus >= plannedRange.upperBound - 12 && plannedRange.upperBound < warmSources.count {
            warmNearby(after: 0.02)
        }
    }
    @MainActor private static func warmNearby(after delay: Double) {
        layTask?.cancel()
        planGen += 1
        let width = warmWidth, generation = warmGen, plan = planGen
        guard width > 0, !warmSources.isEmpty else { return }
        let start = max(0, min(warmFocus - 16, warmSources.count - min(warmWindow, warmSources.count)))
        plannedRange = start..<min(start + warmWindow, warmSources.count)
        let sources = Array(warmSources[plannedRange])
        layTask = Task.detached(priority: .utility) {
            do { if delay > 0 { try await Task.sleep(for: .seconds(delay)) } }
            catch { return }
            for s in sources {
                if Task.isCancelled { return }
                // 超长单段保留按需布局，不让后台预取占满缓存或长时间占用 CPU。
                if s.raw.utf16.count > 20_000 { continue }
                let text = ns(s.raw, size: s.size, color: s.english ? enColor : .labelColor, lineSpacing: s.lineSpacing)
                if Task.isCancelled { return }
                let key = ObjectIdentifier(text)       // text 在 await 两侧均强持有，地址不会在检查期间被复用
                let needed = await MainActor.run {
                    guard generation == warmGen, plan == planGen else { return false }
                    let old = laid[key]
                    if TextLayoutMetrics.enabled { TextLayoutMetrics.prefetchLookups += 1 }
                    return old?.width != width
                }
                if !needed { continue }       // 在造 NSTextStorage/NSLayoutManager 之前查缓存
                if Task.isCancelled { return }
                let began = TextLayoutMetrics.enabled ? CACurrentMediaTime() : 0
                let ready = Laid(text, width: width)
                if Task.isCancelled { return }
                let duration = TextLayoutMetrics.enabled ? CACurrentMediaTime() - began : 0
                await MainActor.run {
                    guard generation == warmGen, plan == planGen else { return }
                    let old = laid[ObjectIdentifier(ready.text)]
                    if !(old?.text === ready.text && old?.width == width) { keep(ready) }
                    if TextLayoutMetrics.enabled { TextLayoutMetrics.recordPrefetch(duration) }
                }
            }
        }
    }
    @MainActor static func prewarm(_ blocks: [Block], size: Double, english: Bool) {
        warmGen += 1
        layTask?.cancel()
        laid.removeAll(); cacheOrder.removeAll(); warmSources = []; warmIndices = [:]; warmFocus = 0
        for b in blocks {
            switch b.kind {
            case .pair:
                if english { warmSources.append(WarmSource(anchorID: "\(b.id).en", raw: BlockView.lead(b.text).text, size: size - 2, lineSpacing: 6.5, english: true)) }
                warmSources.append(WarmSource(anchorID: "\(b.id).zh", raw: BlockView.lead(b.other ?? "").text, size: size, lineSpacing: size * 0.36, english: false))
            case .para:
                let t = BlockView.lead(b.text).text
                warmSources.append(WarmSource(anchorID: "\(b.id).para", raw: t, size: size, lineSpacing: Draft.isCJK(t) ? size * 0.36 : 6.5, english: false))
            default: break
            }
        }
        for (i, s) in warmSources.enumerated() { warmIndices[s.anchorID] = i }
        if TextLayoutMetrics.enabled { TextLayoutMetrics.generations += 1 }
        warmNearby(after: 0)
    }
    private static func nsBuild(_ raw: String, size: Double, color: NSColor, lineSpacing: Double, marks: [String], saying: String?, query: String) -> NSAttributedString {
        var t = clean(raw)
        // 脚注编号 [^3] → 上标
        var sups: [(NSRange, String)] = []
        while let m = t.firstMatch(of: #/\[\^([^\]]+)\]/#) {
            let label = String(m.1), start = NSRange(m.range, in: t).location
            t.replaceSubrange(m.range, with: label)
            sups.append((NSRange(location: start, length: (label as NSString).length), label))
        }
        let cjk = Draft.isCJK(t)
        let ps = NSMutableParagraphStyle()
        ps.lineSpacing = lineSpacing
        ps.alignment = cjk ? .justified : .natural
        ps.lineBreakStrategy = []
        let out = NSMutableAttributedString(string: t, attributes: [.font: nsFont(size, .regular, cjk: cjk), .foregroundColor: color, .paragraphStyle: ps])
        let ns = t as NSString
        if cjk {
            var prev: Character? = nil, prevRange = NSRange(location: 0, length: 0)
            t.enumerateSubstrings(in: t.startIndex..., options: .byComposedCharacterSequences) { sub, range, _, _ in
                guard let c = sub?.first else { return }
                let r = NSRange(range, in: t)
                if let p = prev {
                    if (isHan(p) && isWord(c)) || (isWord(p) && isHan(c)) { out.addAttribute(.kern, value: size * 0.14, range: prevRange) }
                    else if closers.contains(p) && (closers.contains(c) || openers.contains(c)) { out.addAttribute(.kern, value: -size * 0.42, range: prevRange) }
                }
                prev = c; prevRange = r
            }
        }
        for (r, _) in sups where r.location + r.length <= ns.length {
            out.addAttributes([.font: NSFont.systemFont(ofSize: size * 0.62), .baselineOffset: size * 0.36, .foregroundColor: NSColor.controlAccentColor], range: r)
        }
        func paint(_ q: String, _ c: NSColor, all: Bool = false, insensitive: Bool = false) {
            guard !q.isEmpty else { return }
            var from = 0
            while from < ns.length {
                let r = ns.range(of: q, options: insensitive ? [.caseInsensitive] : [], range: NSRange(location: from, length: ns.length - from))
                if r.location == NSNotFound { break }
                out.addAttribute(.backgroundColor, value: c, range: r)
                if !all { break }
                from = r.location + max(1, r.length)
            }
        }
        if let s = saying { paint(clean(s), NSColor.controlAccentColor.withAlphaComponent(0.16)) }
        let yellow = NSColor.systemYellow.withAlphaComponent(0.38)
        for q in marks {
            // 存下的高亮文字里脚注还是 [^3] 的样子，这里的正文已经换成上标的 3：先换成一样的再比
            let c = clean(q).replacing(#/\[\^([^\]]+)\]/#) { String($0.1) }
            if ns.range(of: c).location != NSNotFound { paint(c, yellow) }
            else {
                // 网页版划的高亮可能跨了空白或跨段：去掉空白后对得上，就整段标出
                let x = t.filter { !$0.isWhitespace }, y = c.filter { !$0.isWhitespace }
                if !y.isEmpty, x.contains(y) || y.contains(x) { out.addAttribute(.backgroundColor, value: yellow, range: NSRange(location: 0, length: ns.length)) }
            }
        }
        paint(query, NSColor.controlAccentColor.withAlphaComponent(0.28), all: true, insensitive: true)
        return out
    }
}

// 划词翻译的结果：浮在阅读区右下角的一张小卡片
struct TranslationCard: View {
    let source: String
    let result: String?
    let error: String?
    let close: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack { Text("翻译").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary); Spacer()
                Button { close() } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)) }.buttonStyle(.plain).foregroundStyle(.secondary) }
            Text(Typo.mix(String(source.prefix(160)) + (source.count > 160 ? "…" : ""), size: 12)).font(.reading(12)).foregroundStyle(.secondary).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            if let r = result { Text(Typo.mix(r, size: 14)).font(.reading(14)).lineSpacing(5).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
            else if let e = error { Text(e).font(.system(size: 12)).foregroundStyle(.red) }
            else { ProgressView().controlSize(.small) }
        }
        .padding(14).frame(width: 340, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(.quaternary))
        .shadow(color: .black.opacity(0.12), radius: 14, y: 4)
        .padding(18)
    }
}
