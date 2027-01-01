import CoreGraphics
import Foundation

/// Tracks the visible Dock wave independently of the live AX frame used for hit testing.
struct PopupTileFollower {
    private(set) var frame: CGRect?
    private var originVelocity = CGPoint.zero
    private var sizeVelocity = CGSize.zero

    mutating func reset(to frame: CGRect? = nil) {
        self.frame = frame.flatMap { Self.valid($0) ? $0 : nil }
        originVelocity = .zero
        sizeVelocity = .zero
    }

    private static func valid(_ rect: CGRect) -> Bool {
        !rect.isInfinite && rect.origin.x.isFinite && rect.origin.y.isFinite
            && rect.size.width.isFinite && rect.size.height.isFinite
            && rect.size.width > 0 && rect.size.height > 0
            && rect.maxX.isFinite && rect.maxY.isFinite
    }

    /// Use the source panel's displayed elevation, not the demagnified target's.
    /// Preserve the actual destination center along the Dock for arrow alignment.
    static func transferAnchor(destination: CGRect, source: CGRect?,
                               orientation: CoreDock.Orientation) -> CGRect {
        guard let source, valid(source), valid(destination) else { return destination }
        switch orientation {
        case .bottom: return destination.offsetBy(dx: 0, dy: source.minY - destination.minY)
        case .left: return destination.offsetBy(dx: source.maxX - destination.maxX, dy: 0)
        case .right: return destination.offsetBy(dx: source.minX - destination.minX, dy: 0)
        }
    }

    /// A merge follows the wave over the bar, then holds as the pointer
    /// crosses into its popup. Existing folder transfers keep their anchor.
    static func holdDrop(merging: Bool, onDock: Bool, selecting: Bool) -> Bool {
        !merging || !onDock || selecting
    }

    /// Keep the highest displayed edge for this presentation, including the exit grace.
    /// The tile can still move along the strip as the magnification wave passes.
    mutating func update(live: CGRect, elapsed: TimeInterval, hold: Bool,
                         orientation: CoreDock.Orientation = .bottom, selecting: Bool = false,
                         reduceMotion: Bool = false) {
        guard Self.valid(live) else { return }
        guard let current = frame else { reset(to: live); return }
        // A display change or wake is a new placement, not a long trip across the screen.
        if abs(live.midX - current.midX) > 320 || abs(live.midY - current.midY) > 320
            || (elapsed.isFinite && elapsed > 1) {
            reset(to: live)
            return
        }
        if hold {
            originVelocity = .zero
            sizeVelocity = .zero
            return
        }
        guard elapsed.isFinite, elapsed > 0, current != live else {
            if current == live { reset(to: live) }
            return
        }

        // Exact critically damped response to each AX sample. Carry velocity between
        // samples, but don't let a missed display tick replay a whole collapse at once.
        let dt = CGFloat(min(elapsed, 1.0 / 50))
        // AX uses a top-left origin. Track the edge facing the popup, particularly
        // on the left where magnification can change width without changing minX.
        let bottom = orientation == .bottom
        let left = orientation == .left
        let edge = bottom ? current.minY : (left ? current.maxX : current.minX)
        let targetEdge = bottom ? live.minY : (left ? live.maxX : live.minX)
        let lockEdge = selecting || (left ? targetEdge <= edge : targetEdge >= edge)
        func advance(_ value: CGFloat, toward target: CGFloat, velocity: inout CGFloat,
                     alongDock: Bool) -> CGFloat {
            if lockEdge && !alongDock {
                velocity = 0
                return value
            }
            if reduceMotion { velocity = 0; return target }
            // Catch up to lateral sweeps promptly, while easing the height change.
            let omega: CGFloat = alongDock ? 60 : 37
            let decay = exp(-omega * dt)
            let offset = value - target
            let slope = velocity + omega * offset
            let remaining = (offset + slope * dt) * decay
            // A reversing target can cross the moving spring. Land exactly rather
            // than bouncing past it or alternating around a pixel boundary.
            if abs(remaining) < 0.025 || remaining * offset <= 0 {
                velocity = 0
                return target
            }
            velocity = (velocity - omega * slope * dt) * decay
            return target + remaining
        }

        // Follow the center directly so changes in width cannot pull the
        // arrow off-center when the direction reverses.
        let width = advance(current.width, toward: live.width, velocity: &sizeVelocity.width, alongDock: bottom)
        let height = advance(current.height, toward: live.height, velocity: &sizeVelocity.height, alongDock: !bottom)
        let x = advance(bottom ? current.midX : edge, toward: bottom ? live.midX : targetEdge,
                        velocity: &originVelocity.x, alongDock: bottom)
        let y = advance(bottom ? current.minY : current.midY, toward: bottom ? live.minY : live.midY,
                        velocity: &originVelocity.y, alongDock: !bottom)
        frame = CGRect(x: bottom ? x - width / 2 : (left ? x - width : x), y: bottom ? y : y - height / 2,
                       width: width, height: height)
    }
}
