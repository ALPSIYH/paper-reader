// Native viewport: measure mounted rows and preserve the reading character.
import AppKit
import SwiftUI

struct ReaderBlockRow: Identifiable {
    let id: String
    var revision: UInt64 = 0
    var estimatedHeight: CGFloat = 160
    var render: (CGFloat) -> AnyView
}

struct ReaderBlockJump: Equatable {
    enum Target: Equatable { case id(String), progress(Double) }
    var token: UInt64
    var target: Target
}

struct ReaderBlockMetrics {
    var width: CGFloat
    var mounted: Int
    var measuredIDs: [String]
    var rootUpdates: Int
    var viewport: CGRect
    var documentHeight: CGFloat
    var userEpoch: UInt64
}

// Owned by the reader, so switching Text/PDF/Digest does not lose a position.
// No publishing: scrolling must not invalidate the enclosing SwiftUI graph.
final class ReaderBlockPosition {
    fileprivate var documentID = ""
    fileprivate var anchor: ReaderBlockAnchor?
    func contains(_ documentID: String) -> Bool { self.documentID == documentID && anchor != nil }
}

fileprivate struct ReaderBlockAnchor {
    var rowID: String
    var textID: String?
    var text: String = ""
    var character: Int = 0
    var viewportY: CGFloat = 0
    var rowFraction: CGFloat = 0
    var epoch: UInt64
}

// Explicit environment injection belongs in each row's render closure. A new
// NSHostingView does not inherit the enclosing SwiftUI EnvironmentObjects.
// Keep a permanent gutter for page numbers, flags and the speech marker.
// The outer margin can contract when both the library and inspector are open.
enum ReadingLayout {
    static let gutter: CGFloat = 48
    static func trailing(_ viewport: CGFloat) -> CGFloat {
        min(56, max(12, (viewport - 304) * 0.18 + 12)).rounded()
    }
    static func textWidth(in viewport: CGFloat, maximum: CGFloat) -> CGFloat {
        max(200, min(maximum, viewport - gutter - trailing(viewport))).rounded()
    }
    static func titleSize(_ width: CGFloat) -> Double {
        min(27, max(20, (width / 11.5).rounded()))
    }
    static func floatsInspector(_ available: CGFloat) -> Bool {
        available < 304 + 220 + 1
    }
}

struct ReaderBlockViewport: NSViewRepresentable {
    var documentID: String
    var snapshotVersion: UInt64
    var layoutVersion: UInt64
    var renderVersion: UInt64
    var rows: [ReaderBlockRow]
    var maximumWidth: CGFloat = 660
    var position: ReaderBlockPosition? = nil
    var jump: ReaderBlockJump? = nil
    var anchorSuccessors: [String: String] = [:] // removed body row -> surviving folded heading
    var textIdentity: (NSTextView) -> String? = { $0.identifier?.rawValue }
    var onVisible: ([String]) -> Void = { _ in }
    var onMetrics: (ReaderBlockMetrics) -> Void = { _ in }

    func makeNSView(context: Context) -> ReaderBlockScrollView { ReaderBlockScrollView(frame: .zero) }
    func updateNSView(_ view: ReaderBlockScrollView, context: Context) {
        view.textIdentity = textIdentity
        view.onVisible = onVisible
        view.onMetrics = onMetrics
        view.position = position
        view.apply(documentID: documentID, snapshotVersion: snapshotVersion,
                   layoutVersion: layoutVersion, renderVersion: renderVersion,
                   rows: rows, maximumWidth: maximumWidth, successors: anchorSuccessors)
        if let jump { view.navigate(jump) }
    }
    static func dismantleNSView(_ view: ReaderBlockScrollView, coordinator: ()) { view.detach() }
}

final class ReaderBlockDocumentView: NSView {
    override var isFlipped: Bool { true }
}

private final class ReaderBlockHost: NSHostingView<AnyView> {
    var changed: (() -> Void)?
    var measuring = false
    required init(rootView: AnyView) {
        super.init(rootView: rootView)
        // SDK: NSHostingView has NO public sizeThatFits(in:). Constrain the
        // SwiftUI root to one exact width, then ask the public fittingSize.
        sizingOptions = [.intrinsicContentSize]
        if #available(macOS 13.3, *) { safeAreaRegions = [] }
        autoresizingMask = []
    }
    required init?(coder: NSCoder) { return nil }
    override func invalidateIntrinsicContentSize() {
        super.invalidateIntrinsicContentSize()
        if !measuring { changed?() }
    }
}

final class ReaderBlockScrollView: NSScrollView {
    var position: ReaderBlockPosition?
    var textIdentity: (NSTextView) -> String? = { $0.identifier?.rawValue }
    var onVisible: ([String]) -> Void = { _ in }
    var onMetrics: (ReaderBlockMetrics) -> Void = { _ in }
    let blockDocument = ReaderBlockDocumentView(frame: .zero)
    private let leading = ReadingLayout.gutter, top: CGFloat = 36, bottom: CGFloat = 110
    private var trailing: CGFloat { ReadingLayout.trailing(contentView.bounds.width) }
    private var maximumWidth: CGFloat = 660
    private var documentID = ""
    private var snapshotVersion: UInt64 = .max, layoutVersion: UInt64 = .max, renderVersion: UInt64 = .max
    private var rows: [ReaderBlockRow] = []
    private var index: [String: Int] = [:]
    private var heights: [CGFloat] = []
    private var prefix: [CGFloat] = [0]
    private var lastJump: ReaderBlockJump?
    private var width: CGFloat = 0
    private var userEpoch: UInt64 = 0
    private var scheduled = false, inPass = false, movingClip = false, detached = false
    private var pointerRow: String?
    private var monitor: Any?
    private var observers: [NSObjectProtocol] = []
    private var held: Anchor?
    private var lastVisible: [String] = []
    private var observedClipBounds: CGRect = .zero

    private struct Height {
        var width: CGFloat, height: CGFloat
        var rowRevision: UInt64, layoutVersion: UInt64
    }
    private final class Cell {
        let host: ReaderBlockHost
        var width: CGFloat = -1
        var rowRevision: UInt64 = .max, layoutVersion: UInt64 = .max, renderVersion: UInt64 = .max
        var dirty = true
        init(_ host: ReaderBlockHost) { self.host = host }
    }
    private typealias Anchor = ReaderBlockAnchor
    private var cache: [String: Height] = [:]
    private var cells: [String: Cell] = [:]

    @objc var readerProbeAnchorState: [String: Any] {
        guard let anchor = held else { return ["held": false, "epoch": userEpoch] }
        return ["held": true, "row": anchor.rowID, "text_id": anchor.textID ?? "", "character": anchor.character,
                "viewport_y": Double(anchor.viewportY), "row_fraction": Double(anchor.rowFraction), "epoch": anchor.epoch]
    }

    // Opt-in regression probe reads actual mounted hosts, including images/tables.
    @objc var readerProbeVisibleRows: [[String: Any]] {
        cells.compactMap { id, cell in
            guard let i = index[id], cell.host.frame.intersects(contentView.bounds), !cell.host.isHiddenOrHasHiddenAncestor else { return nil }
            let frame = cell.host.frame
            return ["id": id, "frame": [Double(frame.minX), Double(frame.minY), Double(frame.width), Double(frame.height)],
                    "content_applied": cell.rowRevision == rows[i].revision && cell.layoutVersion == layoutVersion && cell.renderVersion == renderVersion && !cell.host.subviews.isEmpty]
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        documentView = blockDocument
        drawsBackground = false
        hasVerticalScroller = false // retain the app's JumpScroller; no trackKnob loop
        hasHorizontalScroller = false
        contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        automaticallyAdjustsContentInsets = false
        contentView.postsBoundsChangedNotifications = true
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSView.boundsDidChangeNotification, object: contentView, queue: .main) { [weak self] _ in
            guard let self else { return }
            let before = self.observedClipBounds, after = self.contentView.bounds
            self.observedClipBounds = after
            if !self.movingClip && !self.inPass {
                if before.size == after.size && before.origin != after.origin { self.userNavigation() }
                else { self.schedule() }
            }
        })
        observers.append(center.addObserver(forName: NSScrollView.willStartLiveScrollNotification, object: self, queue: .main) { [weak self] _ in
            self?.userNavigation()
        })
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            let point = self.convert(event.locationInWindow, from: nil)
            if event.type == .keyDown {
                // App commands (sidebar toggles, copy, font changes) keep the
                // reading character. Only actual text/scroll navigation resets it.
                let navigationKeys: Set<UInt16> = [115, 116, 119, 121, 123, 124, 125, 126]
                guard navigationKeys.contains(event.keyCode),
                      (self.window?.firstResponder as? NSView)?.isDescendant(of: self) == true else { return event }
            } else {
                guard self.bounds.contains(point) else { return event }
            }
            self.userNavigation()
            if event.type == .leftMouseDown || event.type == .rightMouseDown {
                let docPoint = self.blockDocument.convert(event.locationInWindow, from: nil)
                self.pointerRow = self.rowIndex(at: docPoint.y).map { self.rows[$0].id }
            } else if event.type == .leftMouseUp || (event.type == .scrollWheel && NSEvent.pressedMouseButtons == 0) {
                self.pointerRow = nil
            }
            return event
        }
    }
    required init?(coder: NSCoder) { return nil }

    func detach() {
        savePosition()
        detached = true
        observers.forEach { NotificationCenter.default.removeObserver($0) }; observers.removeAll()
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        cells.values.forEach { $0.host.changed = nil; $0.host.removeFromSuperview() }; cells.removeAll()
    }

    func apply(documentID: String, snapshotVersion: UInt64, layoutVersion: UInt64,
               renderVersion: UInt64, rows newRows: [ReaderBlockRow], maximumWidth: CGFloat,
               successors: [String: String] = [:]) {
        if ReaderPhaseTrace.enabled { ReaderPhaseTrace.mark("native.apply.begin", value: contentView.bounds.width, count: newRows.count) }
        defer { if ReaderPhaseTrace.enabled { ReaderPhaseTrace.mark("native.apply.end", value: contentView.bounds.width, count: cells.count) } }
        let changedDocument = self.documentID != documentID
        let changedSnapshot = changedDocument || self.snapshotVersion != snapshotVersion
        let changedLayout = self.layoutVersion != layoutVersion || self.maximumWidth != maximumWidth
        let changedRender = self.renderVersion != renderVersion
        guard !detached else { return }
        if !changedDocument && (changedSnapshot || changedLayout) { hold() }
        if changedDocument {
            userNavigation()
            cells.values.forEach { $0.host.changed = nil; $0.host.removeFromSuperview() }
            cells.removeAll(); cache.removeAll(); lastVisible = []; lastJump = nil
        }
        let oldRows = rows
        let oldAnchorIndex = held.flatMap { index[$0.rowID] }
        self.documentID = documentID
        self.snapshotVersion = snapshotVersion; self.layoutVersion = layoutVersion; self.renderVersion = renderVersion
        self.maximumWidth = maximumWidth; rows = newRows
        if changedSnapshot {
            // Numeric O(N) prefix rebuild only; never create/measure offscreen hosts.
            index = Dictionary(uniqueKeysWithValues: rows.enumerated().map { ($0.element.id, $0.offset) })
            heights = rows.map { row in
                if let h = cache[row.id], h.rowRevision == row.revision { return max(1, h.height) }
                return max(1, row.estimatedHeight)
            }
            if var anchor = held, index[anchor.rowID] == nil {
                let fallback = successors[anchor.rowID].flatMap { index[$0] != nil ? $0 : nil }
                    ?? oldAnchorIndex.flatMap { i in oldRows.dropFirst(i).first(where: { index[$0.id] != nil })?.id }
                    ?? oldAnchorIndex.flatMap { i in oldRows.prefix(i).reversed().first(where: { index[$0.id] != nil })?.id }
                if let fallback { anchor.rowID = fallback; anchor.textID = nil; anchor.rowFraction = 0; held = anchor }
                else { held = nil }
            }
            rebuildPrefix()
            for id in Array(cells.keys) where index[id] == nil {
                cells[id]?.host.changed = nil; cells[id]?.host.removeFromSuperview(); cells.removeValue(forKey: id)
            }
            updateDocumentFrame()
            if rows.isEmpty {
                held = nil; lastVisible = []
                let doc = documentID
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.detached, self.documentID == doc, self.rows.isEmpty else { return }
                    self.onVisible([])
                }
            }
        }
        if changedDocument {
            if let saved = position, saved.documentID == documentID,
               var anchor = saved.anchor {
                if index[anchor.rowID] == nil, let successor = successors[anchor.rowID], index[successor] != nil {
                    anchor.rowID = successor; anchor.textID = nil; anchor.text = ""; anchor.rowFraction = 0; anchor.viewportY = 0
                }
                if let i = index[anchor.rowID] {
                    anchor.epoch = userEpoch; held = anchor
                    moveClip(to: top + prefix[i] + heights[i] * anchor.rowFraction - anchor.viewportY)
                } else { moveClip(to: 0) }
            } else { moveClip(to: 0) }
        }
        if changedSnapshot || changedLayout || changedRender { schedule() }
    }

    // This hook captures old text geometry BEFORE AppKit changes the viewport.
    override func setFrameSize(_ newSize: NSSize) {
        if ReaderPhaseTrace.enabled { ReaderPhaseTrace.mark("native.frame.begin", value: newSize.width) }
        defer { if ReaderPhaseTrace.enabled { ReaderPhaseTrace.mark("native.frame.end", value: contentView.bounds.width) } }
        if frame.size != newSize { hold() }
        super.setFrameSize(newSize)
        schedule()
    }
    override func layout() {
        if ReaderPhaseTrace.enabled { ReaderPhaseTrace.mark("native.layout.begin", value: contentView.bounds.width) }
        super.layout()
        if ReaderPhaseTrace.enabled { ReaderPhaseTrace.mark("native.layout.super.end", value: contentView.bounds.width) }
        renderVisible()
        if ReaderPhaseTrace.enabled { ReaderPhaseTrace.mark("native.layout.end", value: contentView.bounds.width) }
    }

    func navigate(_ command: ReaderBlockJump) {
        guard lastJump != command, !rows.isEmpty else { return }
        let target: String
        switch command.target {
        case .id(let id): target = id
        case .progress(let value):
            let p = min(1, max(0, value))
            target = rows[min(rows.count - 1, Int((Double(rows.count - 1) * p).rounded()))].id
        }
        guard let i = index[target] else { return }
        lastJump = command
        userNavigation()
        held = Anchor(rowID: target, textID: nil, epoch: userEpoch)
        updateDocumentFrame()
        moveClip(to: top + prefix[i])
        // A requested jump must mount its destination before the next display.
        renderVisible()
    }

    private func userNavigation() {
        userEpoch &+= 1; held = nil
        schedule()
    }
    private func hold() {
        if held == nil { held = capture() }
    }
    private func schedule() {
        guard !scheduled, !detached else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scheduled = false
            self.renderVisible()
        }
    }
    private func rebuildPrefix() {
        prefix = [0]; prefix.reserveCapacity(heights.count + 1)
        for h in heights { prefix.append(prefix.last! + max(1, h)) }
    }
    private func rowIndex(at y: CGFloat) -> Int? {
        guard !rows.isEmpty else { return nil }
        let y = max(0, y - top)
        var lo = 0, hi = rows.count
        while lo < hi { let mid = (lo + hi) / 2; if prefix[mid + 1] <= y { lo = mid + 1 } else { hi = mid } }
        return min(rows.count - 1, lo)
    }
    private func desiredRows(overscan: CGFloat) -> Set<Int> {
        guard let first = rowIndex(at: contentView.bounds.minY - overscan) else { return [] }
        let end = contentView.bounds.maxY + overscan
        var wanted = Set<Int>(), i = first
        while i < rows.count && top + prefix[i] < end { wanted.insert(i); i += 1 }
        return wanted
    }
    private func updateDocumentFrame() {
        movingClip = true
        blockDocument.setFrameSize(NSSize(width: max(1, contentView.bounds.width),
                                         height: max(contentView.bounds.height, top + (prefix.last ?? 0) + bottom)))
        movingClip = false
    }
    private var rowX: CGFloat { max(leading, (contentView.bounds.width - width - leading - trailing) / 2 + leading) }

    private func renderVisible() {
        guard !detached, !inPass, !rows.isEmpty, contentView.bounds.width > 1, contentView.bounds.height > 1 else { return }
        if ReaderPhaseTrace.enabled { ReaderPhaseTrace.mark("native.render.begin", value: contentView.bounds.width, count: cells.count) }
        inPass = true
        defer {
            inPass = false
            if ReaderPhaseTrace.enabled { ReaderPhaseTrace.mark("native.render.end", value: contentView.bounds.width, count: cells.count) }
        }
        hold()
        // Match RichText's existing whole-point width convention; hosts and their
        // text roots get exactly this width, never a 0/infinity sizing probe.
        let nextWidth = ReadingLayout.textWidth(in: contentView.bounds.width, maximum: maximumWidth)
        width = nextWidth
        let overscan = max(100, contentView.bounds.height * 0.5)
        var measured: [String] = [], rootUpdates = 0
        var wanted = desiredRows(overscan: overscan)
        // Fill to real viewport coverage. An estimate shrinking may reveal more
        // rows; each newly relevant row is measured at most once in this pass.
        // The loop never walks/measures the prefix leading up to this viewport.
        var seen = Set<Int>()
        while !wanted.subtracting(seen).isEmpty {
            let pending = wanted.subtracting(seen).sorted { a, b in
                let ay = top + prefix[a], by = top + prefix[b], v = contentView.bounds
                let av = ay + heights[a] > v.minY && ay < v.maxY
                let bv = by + heights[b] > v.minY && by < v.maxY
                return av == bv ? a < b : av
            }
            for i in pending {
                seen.insert(i)
                let row = rows[i]
                let cell: Cell
                if let existing = cells[row.id] { cell = existing }
                else {
                    let host = ReaderBlockHost(rootView: AnyView(EmptyView()))
                    cell = Cell(host); cells[row.id] = cell
                    host.changed = { [weak self, weak cell] in
                        guard let self, let cell, !self.detached else { return }
                        // Another host can invalidate during a SwiftUI layout
                        // transaction. Keep the invalidation for the next pass.
                        cell.dirty = true; self.schedule()
                    }
                    blockDocument.addSubview(host)
                }
                let updateRoot = cell.width != width || cell.rowRevision != row.revision
                    || cell.layoutVersion != layoutVersion || cell.renderVersion != renderVersion
                if updateRoot {
                    if ReaderPhaseTrace.enabled { ReaderPhaseTrace.mark("native.row.root.begin", value: width, detail: row.id) }
                    cell.host.measuring = true
                    cell.host.rootView = AnyView(row.render(width).frame(width: width, alignment: .leading)
                        .padding(.leading, leading).fixedSize(horizontal: false, vertical: true).id(row.id))
                    cell.host.measuring = false
                    cell.width = width; cell.rowRevision = row.revision
                    cell.layoutVersion = layoutVersion; cell.renderVersion = renderVersion
                    cell.dirty = true; rootUpdates += 1
                    if ReaderPhaseTrace.enabled { ReaderPhaseTrace.mark("native.row.root.end", value: width, detail: row.id) }
                }
                let cached = cache[row.id]
                let exact = cached?.width == width && cached?.rowRevision == row.revision && cached?.layoutVersion == layoutVersion
                if cell.dirty || !exact {
                    if ReaderPhaseTrace.enabled { ReaderPhaseTrace.mark("native.row.measure.begin", value: width, detail: row.id) }
                    cell.host.measuring = true
                    cell.host.frame = NSRect(x: rowX - leading, y: top + prefix[i], width: width + leading, height: max(1, heights[i]))
                    cell.host.layoutSubtreeIfNeeded()
                    let fitted = cell.host.fittingSize.height
                    if fitted.isFinite && fitted > 0 {
                        heights[i] = ceil(fitted)
                        cache[row.id] = Height(width: width, height: heights[i], rowRevision: row.revision, layoutVersion: layoutVersion)
                    }
                    cell.host.measuring = false; cell.dirty = false
                    measured.append(row.id)
                    if ReaderPhaseTrace.enabled { ReaderPhaseTrace.mark("native.row.measure.end", value: width, detail: row.id) }
                }
            }
            rebuildPrefix(); updateDocumentFrame(); placeCells(); restore()
            wanted = desiredRows(overscan: overscan)
        }
        var keep = Set(wanted.map { rows[$0].id })
        if let pointerRow { keep.insert(pointerRow) }
        if let responder = window?.firstResponder as? NSView {
            for (id, cell) in cells where responder.isDescendant(of: cell.host) { keep.insert(id) }
        }
        for id in Array(cells.keys) where !keep.contains(id) {
            cells[id]?.host.changed = nil; cells[id]?.host.removeFromSuperview(); cells.removeValue(forKey: id)
        }
        placeCells(); restore()
        // A jump starts with a row estimate. Upgrade it once real glyphs exist;
        // also rebase once if editing/hiding a language removed the old text.
        // Ordinary wrapping must retain the original character, never rebase.
        if let anchor = held, let host = cells[anchor.rowID]?.host {
            let actual = texts(in: host)
            if let identity = anchor.textID {
                if !actual.contains(where: { textIdentity($0) == identity && $0.string == anchor.text }) { held = capture() }
            } else if !actual.isEmpty { held = capture() }
        }
        let visible = desiredRows(overscan: 0).sorted().map { rows[$0].id }
        if visible != lastVisible {
            lastVisible = visible
            let doc = documentID
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.detached, self.documentID == doc, self.lastVisible == visible else { return }
                self.onVisible(visible)
            }
        }
        onMetrics(ReaderBlockMetrics(width: width, mounted: cells.count, measuredIDs: measured, rootUpdates: rootUpdates,
                                     viewport: contentView.bounds, documentHeight: blockDocument.frame.height, userEpoch: userEpoch))
        savePosition()
        // Keep the same character through consecutive width changes. Re-capturing
        // the newly wrapped line's first character would accumulate a line drift.
        // Actual user navigation and explicit jumps invalidate this anchor.

    }

    private func savePosition() {
        guard let position, !rows.isEmpty, let anchor = held ?? capture() else { return }
        position.documentID = documentID
        position.anchor = anchor
    }

    private func placeCells() {
        for (id, cell) in cells {
            guard let i = index[id] else { continue }
            // Offscreen interaction-pinned cells keep their old measured width;
            // entering the viewport will update them, never measure them here.
            let frame = NSRect(x: rowX - leading, y: top + prefix[i], width: max(1, cell.width) + leading, height: heights[i])
            if cell.host.frame != frame {
                cell.host.measuring = true
                cell.host.frame = frame
                // Glyph coordinates must reflect the fitted height before an
                // anchor is restored or upgraded from a row estimate.
                cell.host.layoutSubtreeIfNeeded()
                cell.host.measuring = false
            }
        }
    }
    private func texts(in view: NSView) -> [NSTextView] {
        if let text = view as? NSTextView, textIdentity(text) != nil { return [text] }
        return view.subviews.filter { !$0.isHidden }.flatMap { texts(in: $0) }
    }
    private func capture() -> Anchor? {
        let viewport = contentView.bounds
        guard let i = rowIndex(at: viewport.minY) else { return nil }
        let row = rows[i], rowY = top + prefix[i]
        let pointY = min(rowY + heights[i], max(rowY, viewport.minY))
        var fallback = Anchor(rowID: row.id, textID: nil, viewportY: pointY - viewport.minY,
                              rowFraction: min(1, max(0, (pointY - rowY) / max(1, heights[i]))), epoch: userEpoch)
        // Search mounted rows only. The first text intersecting the top reading
        // line may belong to a pair's second language, not the row's first text.
        let candidates = cells.flatMap { id, cell in texts(in: cell.host).map { (id, $0, $0.convert($0.bounds, to: blockDocument)) } }
            .filter { $0.2.maxY > viewport.minY && $0.2.minY < viewport.maxY }.sorted { $0.2.minY < $1.2.minY }
        guard let (id, text, rect) = candidates.first, let identity = textIdentity(text),
              let lm = text.layoutManager, let tc = text.textContainer, lm.numberOfGlyphs > 0 else { return fallback }
        let readingY = max(viewport.minY, rect.minY)
        var point = text.convert(NSPoint(x: rect.minX, y: readingY), from: blockDocument)
        point.x -= text.textContainerOrigin.x; point.y -= text.textContainerOrigin.y
        let glyph = min(lm.numberOfGlyphs - 1, lm.glyphIndex(for: point, in: tc))
        let line = lm.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        let linePoint = text.convert(NSPoint(x: line.minX + text.textContainerOrigin.x, y: line.minY + text.textContainerOrigin.y), to: blockDocument)
        fallback.rowID = id; fallback.textID = identity; fallback.text = text.string
        fallback.character = lm.characterIndexForGlyph(at: glyph); fallback.viewportY = linePoint.y - viewport.minY
        if let j = index[id] { fallback.rowFraction = min(1, max(0, (linePoint.y - top - prefix[j]) / max(1, heights[j]))) }
        return fallback
    }
    private func restore() {
        guard let anchor = held, anchor.epoch == userEpoch, let i = index[anchor.rowID] else { return }
        var y = top + prefix[i] + heights[i] * anchor.rowFraction - anchor.viewportY
        if let identity = anchor.textID, let host = cells[anchor.rowID]?.host,
           let text = texts(in: host).first(where: { textIdentity($0) == identity }), text.string == anchor.text,
           anchor.character < (text.string as NSString).length, let lm = text.layoutManager, let tc = text.textContainer {
            lm.ensureLayout(for: tc) // only the mounted visible anchor's TextKit
            let glyph = lm.glyphIndexForCharacter(at: anchor.character)
            if glyph < lm.numberOfGlyphs {
                let line = lm.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                let point = text.convert(NSPoint(x: line.minX + text.textContainerOrigin.x, y: line.minY + text.textContainerOrigin.y), to: blockDocument)
                y = point.y - anchor.viewportY
            }
        }
        moveClip(to: y)
    }
    private func moveClip(to y: CGFloat) {
        let b = contentView.bounds
        guard abs(y - b.minY) > 0.25 else { return }
        let target = contentView.constrainBoundsRect(NSRect(x: b.minX, y: y, width: b.width, height: b.height)).origin
        guard abs(target.y - b.minY) > 0.25 else { return }
        movingClip = true
        contentView.scroll(to: target); reflectScrolledClipView(contentView)
        movingClip = false
    }
}
