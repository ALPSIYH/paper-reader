import Foundation
import CoreGraphics

/// One actual touch's one toolbar-restoration transaction. No timer and no
/// general selection/layout observer may start a second reveal after completion.
struct ReaderSelectionRevealGate {
    struct Request: Equatable {
        let generation: Int
        let selection: String
        let serial: Int
    }
    private var generation: Int?
    private var ended = false
    private var selection: String?
    private var restoreRequested = false
    private var layoutReady = false
    private var completed = false
    private var serial = 0
    private var inFlight: Request?
    var suppressesOriginCompensation: Bool { ended && restoreRequested && !completed }
    var awaitsBarLayout: Bool { restoreRequested && !layoutReady && !completed }

    mutating func begin(_ value: Int) {
        generation = value; ended = false; selection = nil
        restoreRequested = false; layoutReady = false; completed = false; inFlight = nil
    }
    mutating func cancel() {
        generation = nil; completed = true; inFlight = nil
    }
    mutating func end(_ value: Int) {
        guard generation == value else { return }; ended = true
    }
    mutating func selected(_ value: String?, generation valueGeneration: Int) {
        guard generation == valueGeneration, !completed else { return }
        if selection != value { selection = value; inFlight = nil }
    }
    mutating func restoringBars(_ value: Int) {
        guard generation == value, !completed else { return }; restoreRequested = true
    }
    mutating func laidOutBars(_ value: Int) {
        guard generation == value, restoreRequested, !completed else { return }; layoutReady = true
    }
    mutating func takeRequest() -> Request? {
        guard let generation, let selection, ended, restoreRequested, layoutReady,
              !completed, inFlight == nil else { return nil }
        serial += 1
        let request = Request(generation: generation, selection: selection, serial: serial)
        inFlight = request
        return request
    }
    func accepts(_ request: Request) -> Bool {
        !completed && ended && request == inFlight && generation == request.generation && selection == request.selection
    }
    mutating func finish(_ request: Request) -> Bool {
        guard accepts(request) else { return false }
        completed = true; inFlight = nil
        return true
    }
}

/// Calculates a single native scroll adjustment for a real selected range.
enum ReaderSelectionRevealGeometry {
    static func targetOffset(documentRect: CGRect, currentOffset: CGFloat,
                             readable: CGRect, minimumOffset: CGFloat,
                             maximumOffset: CGFloat, displayScale: CGFloat) -> CGFloat? {
        guard documentRect.width > 0, documentRect.height > 0,
              readable.width > 0, readable.height > 0,
              documentRect.minY.isFinite, documentRect.maxY.isFinite else { return nil }
        let visible = documentRect.offsetBy(dx: 0, dy: -currentOffset)
        let target: CGFloat
        let scale = displayScale.isFinite && displayScale > 0 ? displayScale : 1
        if visible.minY < readable.minY {
            // Snap inward on the current display's pixel grid, then on the
            // integral CSS scroll grid observed in WK. Rounding to the nearest
            // pixel alone can leave the original word 0.71875pt under the bar.
            target = floor(floor((documentRect.minY-readable.minY)*scale)/scale)
        } else if visible.maxY > readable.maxY {
            target = ceil(ceil((documentRect.maxY-readable.maxY)*scale)/scale)
        }
        else { return nil }
        let bounded = min(maximumOffset, max(minimumOffset, target))
        return bounded == currentOffset ? nil : bounded
    }
}
