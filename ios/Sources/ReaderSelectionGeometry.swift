import Foundation
import CoreGraphics

/// Only the origin movement of an unchanged-width native text surface is
/// compensated. Character reflow is handled by the DOM's semantic anchor.
struct ReaderSelectionGeometry {
    private var previousFrame: CGRect?

    mutating func compensation(frame: CGRect, hasSelection: Bool, dragging: Bool, suppressOrigin: Bool = false) -> CGFloat {
        defer { previousFrame = frame }
        guard hasSelection, !suppressOrigin, !dragging, let previousFrame,
              frame.width > 0, abs(frame.width-previousFrame.width) < 0.5 else { return 0 }
        return frame.minY-previousFrame.minY
    }
}
