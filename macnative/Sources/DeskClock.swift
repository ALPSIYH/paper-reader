import AppKit
import Combine
import SwiftUI

/// A run only spans time in one eligible, visible document. An input event can
/// restart an expired run but must never fill the intervening idle time.
struct DeskClockRun {
    enum Event { case activity, checkpoint, stop }
    static let preview: TimeInterval = 5
    static let idle: TimeInterval = 90
    static let cadence: TimeInterval = 15

    private var pending: Date?
    private var lastActivity = Date.distantPast
    private var previous: (wall: Date, uptime: TimeInterval)?
    private var qualified = false
    var running: Bool { pending != nil }

    mutating func advance(_ event: Event, at now: Date, uptime: TimeInterval, calendar: Calendar = .current) -> [DateInterval] {
        if let previous {
            let elapsed = now.timeIntervalSince(previous.wall)
            let awake = uptime - previous.uptime
            // Never backfill a missed sleep notification, a long stall or a
            // discontinuity in the wall clock. Keep already recorded slices.
            if elapsed < 0 || awake < 0 || elapsed > 3 * Self.cadence || abs(awake - elapsed) > 2 {
                self = Self()
            }
        }

        var slices: [DateInterval] = []
        if let start = pending {
            let deadline = lastActivity.addingTimeInterval(Self.idle)
            let expired = now >= deadline
            if event != .activity || expired {
                let end = min(now, deadline)
                if end > start, qualified || end.timeIntervalSince(start) >= Self.preview {
                    var from = start
                    while from < end {
                        let boundary = calendar.dateInterval(of: .day, for: from)?.end ?? end
                        let to = boundary > from ? min(end, boundary) : end
                        slices.append(DateInterval(start: from, end: to))
                        from = to
                    }
                    qualified = true
                    pending = end
                }
            }
            if event == .stop || expired { self = Self() }
        }

        if event == .activity {
            if pending == nil { pending = now }
            lastActivity = now
        }
        if running { previous = (now, uptime) }
        return slices
    }
}

/// The transparent view follows the real reading surface. Its lifetime is
/// bounded by the reader and it never claims mouse events or keyboard focus.
struct DeskClock: NSViewRepresentable {
    let row: Row?
    func makeNSView(context: Context) -> Pane { Pane() }
    func updateNSView(_ view: Pane, context: Context) { view.display(row) }
    static func dismantleNSView(_ view: Pane, coordinator: ()) { view.detach() }

    @MainActor final class Pane: NSView {
        private var row: Row?
        private var run = DeskClockRun()
        private var opening = false
        private var observers = Set<AnyCancellable>()
        private var monitor: Any?
        private var timer: Timer?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func display(_ new: Row?) {
            if row?.id != new?.id {
                stop()
                opening = new != nil
            }
            row = new
            beginIfReady()
        }

        override func viewWillMove(toWindow next: NSWindow?) {
            if window != nil, window !== next { detach() }
            super.viewWillMove(toWindow: next)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, observers.isEmpty else { return }
            let center = NotificationCenter.default
            for name in [NSWindow.didResignKeyNotification, NSWindow.willMiniaturizeNotification,
                         NSWindow.willBeginSheetNotification, NSWindow.willCloseNotification] {
                watch(name, center, window)
            }
            for name in [NSApplication.willResignActiveNotification, NSApplication.willTerminateNotification] {
                watch(name, center)
            }
            for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                         NSWorkspace.sessionDidResignActiveNotification] {
                watch(name, NSWorkspace.shared.notificationCenter)
            }
            center.publisher(for: NSWindow.didChangeOcclusionStateNotification, object: window)
                .sink { [weak self] _ in
                    guard let self else { return }
                    if !self.visible { self.stop() } else { self.beginIfReady() }
                }.store(in: &observers)

            DeskLedger.shared.$enabled.removeDuplicates().sink { [weak self] enabled in
                guard let self else { return }
                if enabled { self.installInput() }
                else {
                    self.removeInput()
                    self.timer?.invalidate()
                    self.timer = nil
                    self.run = DeskClockRun()
                    self.opening = false
                }
            }.store(in: &observers)
            beginIfReady()
        }

        override func layout() {
            super.layout()
            beginIfReady()
        }

        private func watch(_ name: Notification.Name, _ center: NotificationCenter, _ object: NSWindow? = nil) {
            center.publisher(for: name, object: object).sink { [weak self] _ in
                self?.stop()
            }.store(in: &observers)
        }

        func detach() {
            stop()
            removeInput()
            observers.removeAll()
        }

        private var visible: Bool {
            guard let window, window.isKeyWindow, NSApp.isActive, window.isVisible,
                  window.attachedSheet == nil, !window.isMiniaturized,
                  window.occlusionState.contains(.visible) else { return false }
            return !isHiddenOrHasHiddenAncestor && !visibleRect.isEmpty
        }

        private func beginIfReady() {
            guard opening, window != nil, visible, DeskLedger.shared.enabled else { return }
            activity()
        }

        private func installInput() {
            guard monitor == nil else { return }
            // Process-local event types and geometry only. No key codes, typed
            // characters, selection contents or global event permissions.
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown,
                                                                  .scrollWheel, .magnify, .keyDown]) { [weak self] event in
                guard let self, self.row != nil, event.window === self.window else { return event }
                if self.visible && self.inside(event) { self.activity() }
                else { self.stop() }
                return event
            }
        }

        private func inside(_ event: NSEvent) -> Bool {
            if event.type == .keyDown {
                guard let focus = window?.firstResponder as? NSView, !focus.visibleRect.isEmpty,
                      (focus as? NSTextView)?.isFieldEditor != true else { return false }
                let frame = convert(focus.visibleRect, from: focus)
                return visibleRect.insetBy(dx: -1, dy: -1).contains(frame)
            }
            return visibleRect.contains(convert(event.locationInWindow, from: nil))
        }

        private func removeInput() {
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        }

        private func activity() {
            opening = false
            advance(.activity)
            guard timer == nil, run.running else { return }
            let timer = Timer(timeInterval: DeskClockRun.cadence, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if self.visible { self.advance(.checkpoint) } else { self.stop() }
                }
            }
            self.timer = timer
            RunLoop.main.add(timer, forMode: .common)
        }

        private func stop() {
            opening = false
            if run.running { advance(.stop) }
        }

        private func advance(_ event: DeskClockRun.Event) {
            guard let row, DeskLedger.shared.enabled else {
                timer?.invalidate()
                timer = nil
                run = DeskClockRun()
                return
            }
            let slices = run.advance(event, at: Date(), uptime: ProcessInfo.processInfo.systemUptime)
            if !run.running { timer?.invalidate(); timer = nil }
            for slice in slices {
                DeskLedger.shared.record(row: row, start: slice.start, end: slice.end)
            }
        }
    }
}
