#if DEBUG
import UIKit
import PDFKit

/// Opt-in observation of existing recognizers. This never creates a recognizer,
/// assigns a delegate, changes enabled/state/dependencies, or writes scale/offset.
@MainActor final class ReaderPDFGestureAudit: NSObject {
    private weak var pdf: PDFView?
    private let session = UUID().uuidString
    private var sequence = 0
    private var observed: [ObjectIdentifier: WeakGesture] = [:]
    private var scaleObserver: NSObjectProtocol?
    private var selectionObserver: NSObjectProtocol?
    private var pending: [[String: Any]] = []
    private var flushScheduled = false
    private var lastLayout: [CGFloat] = []
    private var stopped = false
    private final class WeakGesture {
        weak var value: UIGestureRecognizer?
        init(_ value: UIGestureRecognizer) { self.value = value }
    }

    init(_ pdf: PDFView) {
        self.pdf = pdf
        super.init()
        scaleObserver = NotificationCenter.default.addObserver(forName: .PDFViewScaleChanged,
            object: pdf, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.capture("pdf-scale") }
            }
        selectionObserver = NotificationCenter.default.addObserver(forName: .PDFViewSelectionChanged,
            object: pdf, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // Snapshot primitive values now, before PDFKit changes the
                    // selection again. The writer never retains PDFSelection.
                    self.capture("pdf-selection", selection: self.selectionSnapshot())
                }
            }
        refresh()
    }
    private func allViews(_ root: UIView) -> [UIView] {
        [root] + root.subviews.flatMap(allViews)
    }
    private var ancestors: [UIView] {
        var values: [UIView] = [], node = pdf?.superview
        while let current = node {
            values.append(current)
            if current is UIWindow { break }
            node = current.superview
        }
        return values
    }
    private var scrolls: [UIScrollView] { pdf.map { allViews($0).compactMap { $0 as? UIScrollView } } ?? [] }
    func refresh() {
        guard !stopped, let pdf, pdf.window != nil else { return }
        let views = allViews(pdf) + ancestors
        let recognizers = views.flatMap { $0.gestureRecognizers ?? [] }
            .filter { $0 is UIPanGestureRecognizer || $0 is UIPinchGestureRecognizer }
        let current = Set(recognizers.map(ObjectIdentifier.init))
        var changed = false
        for key in Array(observed.keys) where !current.contains(key) {
            observed.removeValue(forKey: key)?.value?.removeTarget(self, action: #selector(recognized(_:)))
            changed = true
        }
        for gesture in recognizers where observed[ObjectIdentifier(gesture)]?.value == nil {
            observed[ObjectIdentifier(gesture)] = WeakGesture(gesture)
            gesture.addTarget(self, action: #selector(recognized(_:)))
            changed = true
        }
        let frame = pdf.convert(pdf.bounds, to: nil)
        let layout = [frame.minX, frame.minY, frame.width, frame.height, pdf.scaleFactor] +
            scrolls.flatMap { [$0.contentOffset.x, $0.contentOffset.y, $0.bounds.width, $0.bounds.height] }
        if changed || layout != lastLayout {
            lastLayout = layout
            capture(changed ? "observers-refreshed" : "layout")
        }
    }
    @objc private func recognized(_ gesture: UIGestureRecognizer) {
        capture("existing-recognizer-target", trigger: gesture)
    }
    func stop() {
        guard !stopped else { return }
        capture("stop")
        stopped = true
        for entry in observed.values { entry.value?.removeTarget(self, action: #selector(recognized(_:))) }
        observed.removeAll()
        if let scaleObserver { NotificationCenter.default.removeObserver(scaleObserver) }
        scaleObserver = nil
        if let selectionObserver { NotificationCenter.default.removeObserver(selectionObserver) }
        selectionObserver = nil
    }
    private func selectionSnapshot() -> Any {
        guard let pdf, let document = pdf.document, let selection = pdf.currentSelection else { return NSNull() }
        let pages = selection.pages
        var complete = pages.count <= 64
        let values: [[String: Any]] = pages.prefix(64).map { page in
            let count = selection.numberOfTextRanges(on: page)
            if count > 256 { complete = false }
            let ranges = (0..<min(count, 256)).map { index -> [String: Int] in
                let range = selection.range(at: index, on: page)
                return ["location": range.location, "length": range.length]
            }
            return ["page": document.index(for: page), "rangeCount": count,
                    "ranges": ranges, "bounds": rect(selection.bounds(for: page))]
        }
        return ["selectionID": identity(selection), "documentID": identity(document),
                "documentURL": document.documentURL?.standardizedFileURL.path as Any? ?? NSNull(),
                "pageCount": document.pageCount, "selectedPageCount": pages.count,
                "complete": complete, "text": selection.string as Any? ?? NSNull(), "pages": values]
    }
    private func identity(_ value: AnyObject) -> String { String(describing: ObjectIdentifier(value)) }
    private func finite(_ value: CGFloat) -> Any { value.isFinite ? value as Any : NSNull() }
    private func point(_ value: CGPoint) -> [String: Any] { ["x": finite(value.x), "y": finite(value.y)] }
    private func rect(_ value: CGRect) -> [String: Any] {
        ["x": finite(value.minX), "y": finite(value.minY), "width": finite(value.width), "height": finite(value.height)]
    }
    private func view(_ value: UIView?) -> Any {
        guard let value else { return NSNull() }
        return ["id": identity(value), "class": String(describing: type(of: value)),
                "frame": rect(value.convert(value.bounds, to: nil)), "bounds": rect(value.bounds),
                "hidden": value.isHidden, "alpha": finite(value.alpha), "interactionEnabled": value.isUserInteractionEnabled]
    }
    private func gesture(_ value: UIGestureRecognizer) -> [String: Any] {
        var row: [String: Any] = ["id": identity(value), "class": String(describing: type(of: value)),
            "owner": view(value.view), "state": value.state.rawValue, "enabled": value.isEnabled,
            "touches": value.numberOfTouches, "cancelsTouches": value.cancelsTouchesInView,
            "delaysBegan": value.delaysTouchesBegan, "delaysEnded": value.delaysTouchesEnded,
            "requiresExclusiveTouchType": value.requiresExclusiveTouchType,
            "allowedTouchTypes": value.allowedTouchTypes,
            "locations": (0..<value.numberOfTouches).map { point(value.location(ofTouch: $0, in: nil)) }]
        if let delegate = value.delegate { row["delegateClass"] = String(describing: type(of: delegate)) }
        if let pinch = value as? UIPinchGestureRecognizer {
            row["pinchScale"] = finite(pinch.scale); row["pinchVelocity"] = finite(pinch.velocity)
        }
        if let pan = value as? UIPanGestureRecognizer {
            row["translation"] = point(pan.translation(in: nil)); row["velocity"] = point(pan.velocity(in: nil))
        }
        return row
    }
    private func capture(_ reason: String, trigger: UIGestureRecognizer? = nil, selection: Any? = nil) {
        guard !stopped, let pdf else { return }
        sequence += 1
        var row: [String: Any] = ["session": session, "sequence": sequence,
            "epoch": Date().timeIntervalSince1970, "uptime": ProcessInfo.processInfo.systemUptime,
            "pid": ProcessInfo.processInfo.processIdentifier, "reason": reason,
            "pdf": view(pdf), "pdfFrame": rect(pdf.convert(pdf.bounds, to: nil)),
            "pdfScale": finite(pdf.scaleFactor), "pdfAutoScale": finite(pdf.scaleFactorForSizeToFit),
            "minScale": finite(pdf.minScaleFactor), "maxScale": finite(pdf.maxScaleFactor),
            "accessibilityHidden": pdf.accessibilityElementsHidden,
            "recognizers": observed.values.compactMap(\.value).map(gesture),
            "ancestors": ancestors.map { ["view": view($0), "recognizers": ($0.gestureRecognizers ?? []).map(gesture)] },
            "scrolls": scrolls.map { value in
                ["view": view(value), "offset": point(value.contentOffset),
                 "contentWidth": finite(value.contentSize.width), "contentHeight": finite(value.contentSize.height),
                 "zoomScale": finite(value.zoomScale), "isZooming": value.isZooming,
                 "isDragging": value.isDragging, "isDecelerating": value.isDecelerating] as [String: Any]
            }]
        if let trigger { row["trigger"] = identity(trigger) }
        if let selection { row["selection"] = selection }
        if let document = pdf.document {
            row["documentID"] = identity(document)
            if let current = pdf.currentPage { row["page"] = document.index(for: current) }
            if let first = document.page(at: 0) {
                row["firstPageFrame"] = rect(pdf.convert(pdf.convert(first.bounds(for: .cropBox), from: first), to: nil))
            }
        }
        pending.append(row)
        guard !flushScheduled else { return }
        flushScheduled = true
        // No serialization or disk IO in a recognizer callback. Retain this
        // audit until the pending batch drains, including a final stop record.
        Task { @MainActor in
            await Task.yield()
            let rows = self.pending
            self.pending.removeAll(); self.flushScheduled = false
            do {
                var data = Data()
                for row in rows {
                    data.append(try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]))
                    data.append(10)
                }
                try await ReaderPDFGestureAuditWriter.shared.append(data)
            } catch { NSLog("PDFGestureAudit write failed: %@", error.localizedDescription) }
        }
    }
}

private actor ReaderPDFGestureAuditWriter {
    static let shared = ReaderPDFGestureAuditWriter()
    func append(_ data: Data) throws {
        let file = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PDFGestureAudit.jsonl")
        if !FileManager.default.fileExists(atPath: file.path) {
            try data.write(to: file, options: .atomic)
        } else {
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.seekToEnd(); try handle.write(contentsOf: data)
        }
    }
}
#endif
