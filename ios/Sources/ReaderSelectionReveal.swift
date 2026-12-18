import UIKit
import WebKit

/// One real selection's one hidden-to-visible toolbar transition. This does
/// not own general selection, reflow, scrolling, or edit-menu presentation.
@MainActor final class ReaderSelectionRevealController {
    private weak var web: ReaderWebView?
    private var gate = ReaderSelectionRevealGate()
    private var restoreFrame: CGRect?
    private struct PendingChromeRestore {
        let generation: Int
        let selection: String
        weak var window: UIWindow?
        let action: () -> Void
    }
    private var pendingChromeRestore: PendingChromeRestore?
    private let observer = ReaderSelectionTouchObserver()
    var suppressesReleasedToolbarOrigin: Bool {
        restoreFrame != nil && web?.readerBridge?.selection != nil &&
            observer.activeCount == 0 && gate.suppressesOriginCompensation
    }

    init(web: ReaderWebView) { self.web = web }

    func install() {
        guard observer.view == nil, let web else { return }
        observer.onBegin = { [weak self] in
            guard let self else { return }
            self.restoreFrame = nil
            self.pendingChromeRestore = nil
            self.gate.begin(self.observer.generation)
        }
        observer.onCancel = { [weak self] in self?.cancel() }
        observer.onEnd = { [weak self] in
            guard let self else { return }
            self.gate.end(self.observer.generation)
            self.restoreChromeIfTouchEnded()
            self.requestReveal()
        }
        web.addGestureRecognizer(observer)
    }

    func selectionChanged(_ selection: ReaderSelection?) {
        if selection.flatMap(Self.identity) != pendingChromeRestore?.selection { pendingChromeRestore = nil }
        gate.selected(selection.flatMap(Self.identity), generation: observer.generation)
        requestReveal()
    }

    func restoreChromeAfterSelection(_ action: @escaping () -> Void) {
        guard let web, let window = web.window, web.readerBridge?.activeWeb === web,
              let identity = web.readerBridge?.selection.flatMap(Self.identity) else { return }
        pendingChromeRestore = PendingChromeRestore(generation: observer.generation, selection: identity, window: window, action: action)
        restoreChromeIfTouchEnded()
    }

    private func restoreChromeIfTouchEnded() {
        guard observer.activeCount == 0, let pending = pendingChromeRestore else { return }
        pendingChromeRestore = nil
        guard let web, let window = pending.window, web.window === window,
              web.readerBridge?.activeWeb === web, web.readerBridge?.activeView == web.viewKey,
              pending.generation == observer.generation,
              web.readerBridge?.selection.flatMap(Self.identity) == pending.selection else { return }
        // Keep the native selected word visible while UIKit finishes the long
        // press. Restoring bars earlier can hide that word before menu creation.
        beginChromeRestore()
        pending.action()
    }

    func beginChromeRestore() {
        guard let web, web.window != nil, web.readerBridge?.activeWeb === web, web.readerBridge?.activeView == web.viewKey,
              web.readerBridge?.selection != nil else { return }
        restoreFrame = web.convert(web.bounds, to: nil)
        gate.restoringBars(observer.generation)
        trace("begin")
    }

    func cancel() { gate.cancel(); restoreFrame = nil; pendingChromeRestore = nil }

    func didLayout(frame: CGRect) {
        guard let before = restoreFrame else { return }
        guard abs(frame.width-before.width) < 0.5 else { cancel(); return }
        guard gate.awaitsBarLayout,
              frame.minY > before.minY+0.5 || frame.height < before.height-0.5 else { return }
        // Invoked after the existing same-frame origin compensation.
        gate.laidOutBars(observer.generation)
        trace("layout-ready")
        requestReveal()
    }

    private static func identity(_ selection: ReaderSelection) -> String? {
        guard !selection.text.isEmpty else { return nil }
        return "\(selection.block)|\(selection.start)|\(selection.end)|\(selection.text)"
    }

    private func requestReveal() {
        guard let web, let window = web.window, web.readerBridge?.activeWeb === web, web.readerBridge?.activeView == web.viewKey,
              observer.activeCount == 0, let request = gate.takeRequest() else { return }
        trace("read:\(request.serial)")
        web.callAsyncJavaScript("""
            const s=getSelection();
            if(!s||s.isCollapsed||!s.rangeCount)return null;
            const r=s.getRangeAt(0).getBoundingClientRect();
            return {selection:window.readerSelection(),
                    rect:{x:r.x+scrollX,y:r.y+scrollY,width:r.width,height:r.height}};
            """, arguments: [:], in: nil, in: .page) { [weak self, weak web, weak window] result in
            guard let self, let web, self.gate.accepts(request),
                  self.observer.generation == request.generation, self.observer.activeCount == 0,
                  let window, web.window === window, web.readerBridge?.activeWeb === web,
                  web.readerBridge?.activeView == web.viewKey else { return }
            guard self.gate.finish(request) else { return }
            let before = self.restoreFrame
            self.restoreFrame = nil
            // Consume before scrolling: self-induced layouts, AI, and keyboard
            // changes can never start another reveal for this transaction.
            guard let before, abs(web.bounds.width-before.width) < 0.5,
                  !web.scrollView.isDragging, case .success(let value) = result,
                  let values = value as? [String: Any],
                  let selection = ReaderBridgeJSON.decodeObject(values["selection"], as: ReaderSelection.self),
                  Self.identity(selection) == request.selection,
                  web.readerBridge?.selection.flatMap(Self.identity) == request.selection,
                  let rect = values["rect"] as? [String: NSNumber],
                  let x=rect["x"], let y=rect["y"], let width=rect["width"], let height=rect["height"] else {
                self.trace("rejected:\(request.serial)"); return
            }
            let documentRect = CGRect(x:x.doubleValue,y:y.doubleValue,width:width.doubleValue,height:height.doubleValue)
            let scroll = web.scrollView
            let minimum = -scroll.adjustedContentInset.top
            let maximum = max(minimum,scroll.contentSize.height-scroll.bounds.height+scroll.adjustedContentInset.bottom)
            self.trace("geometry:\(request.serial):\(documentRect.minY-scroll.contentOffset.y):\(documentRect.maxY-scroll.contentOffset.y):\(web.safeAreaLayoutGuide.layoutFrame.minY):\(web.safeAreaLayoutGuide.layoutFrame.maxY)")
            let target = ReaderSelectionRevealGeometry.targetOffset(documentRect:documentRect,
                currentOffset:scroll.contentOffset.y, readable:web.safeAreaLayoutGuide.layoutFrame,
                minimumOffset:minimum, maximumOffset:maximum, displayScale:web.traitCollection.displayScale)
            if let target {
                self.trace("adjust:\(request.serial):\(target-scroll.contentOffset.y)")
                scroll.setContentOffset(CGPoint(x:scroll.contentOffset.x,y:target),animated:false)
            }
            self.trace("completed:\(request.serial)")
        }
    }

    private func trace(_ reason: String) {
        #if DEBUG
        guard let web else { return }
        web.readerBridge?.auditScrollState(reason:"selection-reveal:"+web.viewKey+":"+reason)
        #endif
    }


}

/// Observe real UIKit touch completion without competing with text selection.
/// The recognized target-action, not touchesEnded itself, is the delivery boundary.
@MainActor private final class ReaderSelectionTouchObserver: UIGestureRecognizer, UIGestureRecognizerDelegate {
    var onBegin:(()->Void)?, onCancel:(()->Void)?, onEnd:(()->Void)?
    private var active = Set<ObjectIdentifier>()
    private var completedGeneration:Int?
    private(set) var generation = 0
    var activeCount:Int { active.count }

    init() {
        super.init(target:nil,action:nil)
        cancelsTouchesInView=false; delaysTouchesBegan=false; delaysTouchesEnded=false
        requiresExclusiveTouchType=false; delegate=self
        addTarget(self,action:#selector(completed))
    }
    override func touchesBegan(_ touches:Set<UITouch>,with event:UIEvent) {
        super.touchesBegan(touches,with:event)
        generation += 1; completedGeneration=nil
        for touch in touches { active.insert(ObjectIdentifier(touch)) }
        onBegin?()
    }
    override func touchesEnded(_ touches:Set<UITouch>,with event:UIEvent) {
        super.touchesEnded(touches,with:event)
        for touch in touches { active.remove(ObjectIdentifier(touch)) }
        if active.isEmpty { completedGeneration=generation; state = .recognized }
    }
    override func touchesCancelled(_ touches:Set<UITouch>,with event:UIEvent) {
        super.touchesCancelled(touches,with:event)
        generation += 1; completedGeneration=nil; active.removeAll(); state = .failed
        onCancel?()
    }
    override func reset() { super.reset(); active.removeAll() }
    override func canPrevent(_ preventedGestureRecognizer:UIGestureRecognizer)->Bool { false }
    override func canBePrevented(by preventingGestureRecognizer:UIGestureRecognizer)->Bool { false }
    func gestureRecognizer(_ gestureRecognizer:UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer:UIGestureRecognizer)->Bool { true }
    @objc private func completed() {
        guard active.isEmpty, completedGeneration == generation else { return }
        onEnd?()
    }
}
