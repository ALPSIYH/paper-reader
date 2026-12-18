import Foundation
import CoreGraphics

/// Both rectangles must use the same window coordinates. Only a bottom sheet
/// covering the bottom edge can be represented by a bottom content inset.
enum ReaderOcclusionGeometry {
    static func bottomOverlap(content: CGRect, panel: CGRect?) -> CGFloat {
        guard content.width > 0, content.height > 0, let panel,
              !panel.isNull, !panel.isInfinite,
              panel.intersects(content), panel.maxY >= content.maxY else { return 0 }
        return max(0, content.maxY - max(content.minY, panel.minY))
    }
}
