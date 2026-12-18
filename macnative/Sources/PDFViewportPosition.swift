import AppKit
import PDFKit

// Owned by ReaderView, outside the conditional PDFReader subtree. The box is
// deliberately not ObservableObject: scrolling must not rebuild the reader.
@MainActor final class PDFViewportPosition {
    private struct Position {
        var pageIndex: Int
        var point: NSPoint                 // PDF page coordinates at viewport top-centre
        var autoScales: Bool
        var scale: CGFloat
        var requestNonce: Int
    }

    private weak var attached: PDFView?
    private weak var savedDocument: PDFDocument?
    private weak var observedClip: NSClipView?
    private var saved: Position?
    private var pending: Position?
    private var requestNonce = 0
    private var generation: UInt64 = 0
    private var restoring = false
    private var scheduled = false
    private var restorePasses = 0
    private var observers: [NSObjectProtocol] = []
    private var clipObserver: NSObjectProtocol?
    private var inputMonitor: Any?

    // True means this attachment has a saved precise position. The caller must
    // skip its fallback go(to: page) and must not replay previous zoomStep deltas.
    @discardableResult
    func attach(to view: PDFView, requestNonce: Int) -> Bool {
        if let old = attached { detach(from: old) }
        attached = view
        self.requestNonce = requestNonce
        generation &+= 1
        restorePasses = 0
        if savedDocument === view.document, let saved, saved.requestNonce == requestNonce {
            pending = saved
        } else {
            saved = nil
            savedDocument = view.document
            pending = nil
        }
        let center = NotificationCenter.default
        let names: [NSNotification.Name] = [.PDFViewPageChanged, .PDFViewScaleChanged, .PDFViewVisiblePagesChanged]
        for name in names {
            observers.append(center.addObserver(forName: name, object: view, queue: .main) { [weak self, weak view] _ in
                MainActor.assumeIsolated {
                    guard let self, let view, self.attached === view, !self.restoring else { return }
                    self.connectClip(in: view)
                    if self.pending != nil { self.scheduleRestore(in: view) }
                    else { self.capture(in: view) }
                }
            })
        }
        inputMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .leftMouseDown, .rightMouseDown, .keyDown]) { [weak self, weak view] event in
            guard let self, let view, event.window === view.window, self.pending != nil else { return event }
            if event.type == .keyDown {
                let keys: Set<UInt16> = [49, 115, 116, 119, 121, 123, 124, 125, 126]
                guard keys.contains(event.keyCode),
                      (view.window?.firstResponder as? NSView)?.isDescendant(of: view) == true else { return event }
            } else {
                guard view.bounds.contains(view.convert(event.locationInWindow, from: nil)) else { return event }
            }
            self.cancelPendingRestore(in: view, requestNonce: self.requestNonce)
            return event
        }
        connectClip(in: view)
        if pending != nil { scheduleRestore(in: view) }
        return pending != nil
    }

    // Call immediately before an explicit page/search/zoom command. A new page
    // nonce wins over a remembered position, including a second click on one page.
    func cancelPendingRestore(in view: PDFView, requestNonce: Int) {
        guard attached === view else { return }
        self.requestNonce = requestNonce
        generation &+= 1
        pending = nil
        scheduled = false
    }

    // MarkPDFView invokes this after super.layout(). Observers capture scrolling
    // within one page too; PDFViewPageChanged alone cannot preserve that position.
    func layoutCompleted(in view: PDFView) {
        guard attached === view, !restoring else { return }
        connectClip(in: view)
        if pending != nil { scheduleRestore(in: view) }
        else { capture(in: view) }
    }

    func detach(from view: PDFView) {
        guard attached === view else { return }
        // Never overwrite a valid saved position with a not-yet-restored view.
        if pending == nil { capture(in: view) }
        generation &+= 1
        pending = nil
        scheduled = false
        let center = NotificationCenter.default
        observers.forEach { center.removeObserver($0) }
        observers.removeAll()
        if let clipObserver { center.removeObserver(clipObserver) }
        clipObserver = nil
        observedClip = nil
        if let inputMonitor { NSEvent.removeMonitor(inputMonitor) }
        inputMonitor = nil
        attached = nil
    }

    deinit {
        let center = NotificationCenter.default
        observers.forEach { center.removeObserver($0) }
        if let clipObserver { center.removeObserver(clipObserver) }
        if let inputMonitor { NSEvent.removeMonitor(inputMonitor) }
    }

    private func scrollView(in view: PDFView) -> NSScrollView? {
        view.documentView?.enclosingScrollView
    }

    private func connectClip(in view: PDFView) {
        guard let clip = scrollView(in: view)?.contentView, clip !== observedClip else { return }
        if let clipObserver { NotificationCenter.default.removeObserver(clipObserver) }
        observedClip = clip
        clip.postsBoundsChangedNotifications = true
        clipObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self, weak view] _ in
            MainActor.assumeIsolated {
                guard let self, let view, self.attached === view, !self.restoring else { return }
                if self.pending != nil { self.scheduleRestore(in: view) }
                else { self.capture(in: view) }
            }
        }
    }

    private func topPoint(in scroll: NSScrollView) -> NSPoint {
        let clip = scroll.contentView, b = clip.bounds
        let y = clip.isFlipped ? b.minY + scroll.contentInsets.top + 1 : b.maxY - scroll.contentInsets.top - 1
        return NSPoint(x: b.midX, y: y)
    }

    private func capture(in view: PDFView) {
        guard !restoring, pending == nil, let document = view.document,
              let scroll = scrollView(in: view), scroll.contentView.bounds.width > 1,
              scroll.contentView.bounds.height > 1, view.scaleFactor.isFinite, view.scaleFactor > 0 else { return }
        let point = scroll.contentView.convert(topPoint(in: scroll), to: view)
        guard let page = view.page(for: point, nearest: true) else { return }
        let index = document.index(for: page), location = view.convert(point, to: page)
        guard index >= 0, index < document.pageCount, location.x.isFinite, location.y.isFinite else { return }
        savedDocument = document
        saved = Position(pageIndex: index, point: location, autoScales: view.autoScales,
                         scale: view.scaleFactor, requestNonce: requestNonce)
    }

    private func scheduleRestore(in view: PDFView) {
        guard pending != nil, !scheduled, !restoring else { return }
        scheduled = true
        let token = generation
        DispatchQueue.main.async { [weak self, weak view] in
            guard let self, let view, self.attached === view, self.generation == token else { return }
            self.scheduled = false
            self.restore(in: view)
        }
    }

    private func restore(in view: PDFView) {
        guard !restoring, let position = pending, savedDocument === view.document,
              view.window != nil, view.bounds.width > 1, view.bounds.height > 1,
              let document = view.document, let page = document.page(at: position.pageIndex),
              let scroll = scrollView(in: view), scroll.contentView.bounds.width > 1,
              scroll.contentView.bounds.height > 1 else { return }
        restoring = true
        if restorePasses == 0 {
            view.autoScales = position.autoScales
            if !position.autoScales { view.scaleFactor = position.scale }
            view.layoutDocumentView()
            // Coarse placement ensures the target page is laid out; destination
            // semantics alone do not specify our exact top-centre viewport anchor.
            let destination = PDFDestination(page: page, at: position.point)
            destination.zoom = kPDFDestinationUnspecifiedValue
            view.go(to: destination)
        }
        view.layoutSubtreeIfNeeded()
        let clip = scroll.contentView
        let actual = clip.convert(view.convert(position.point, from: page), from: view)
        let expected = topPoint(in: scroll), b = clip.bounds
        if actual.x.isFinite, actual.y.isFinite {
            let target = clip.constrainBoundsRect(NSRect(x: b.minX + actual.x - expected.x,
                                                        y: b.minY + actual.y - expected.y,
                                                        width: b.width, height: b.height)).origin
            clip.scroll(to: target)
            scroll.reflectScrolledClipView(clip)
        }
        restorePasses += 1
        restoring = false
        // PDFKit may finish autoScale/layout on the next main-loop turn. Bound
        // corrections to three turns and cancel them immediately on user input.
        if restorePasses < 3 { scheduleRestore(in: view) }
        else { pending = nil; capture(in: view) }
    }
}
