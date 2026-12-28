import CoreGraphics
import Foundation

/// Global top-left coordinates, matching Dock accessibility frames.
enum DockDropGeometry {
    static func accepts(_ point: CGPoint, frame: CGRect, vertical: Bool, tracking: Bool) -> Bool {
        guard frame.width > 0, frame.height > 0 else { return false }
        // Acquire in the center. Keep a little slack while the Dock shifts,
        // without ever accepting a gap or the outer edges of a tile.
        let edge: CGFloat = tracking ? 0.12 : 0.20
        let center = vertical ? frame.insetBy(dx: -5, dy: frame.height * edge)
                              : frame.insetBy(dx: frame.width * edge, dy: -5)
        return center.contains(point)
    }

    static func nearby(_ point: CGPoint, frame: CGRect) -> Bool {
        // Include neighbours that could have moved under a stationary pointer.
        let reach = max(96, max(frame.width, frame.height) * 1.6)
        return frame.insetBy(dx: -reach, dy: -reach).contains(point)
    }
}
