import CoreGraphics
import Foundation

@main
private enum PopupTileFollowerSelfCheck {
    static func main() {
        var checks = 0
        func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
            guard condition() else {
                fputs("FAIL: \(message)\n", stderr)
                exit(1)
            }
            checks += 1
        }

        let large = CGRect(x: 690, y: 905, width: 60, height: 72)
        let small = CGRect(x: 709, y: 923, width: 42, height: 54)
        let tick = 1.0 / 60
        var follower = PopupTileFollower()
        expect(follower.frame == nil, "A new follower has no stale anchor")
        follower.update(live: .zero, elapsed: tick, hold: false)
        expect(follower.frame == nil, "An empty AX sample cannot open a popup")
        follower.update(live: large, elapsed: 0, hold: false)
        expect(follower.frame == large, "The first valid sample sets the opening frame")

        var fast = follower
        var previous = large
        for _ in 1...20 {
            follower.update(live: small, elapsed: tick, hold: false)
            for _ in 0..<2 { fast.update(live: small, elapsed: tick / 2, hold: false) }
            let current = follower.frame!
            expect(current.minY == large.minY,
                   "The popup must stay at its opening height throughout collapse")
            expect(current.midX >= previous.midX && current.midX <= small.midX,
                   "The popup must also follow the horizontal wave")
            expect(abs(current.maxY - large.maxY) < 0.001,
                   "Sizing and movement must share one time base")
            expect(abs(current.minY - fast.frame!.minY) < 0.001 &&
                   abs(current.midX - fast.frame!.midX) < 0.001,
                   "60 Hz and 120 Hz must agree at the same time")
            previous = current
        }
        expect(follower.frame!.midX == small.midX, "Fractional residuals must settle exactly")
        follower.reset(to: small)

        // When a pointer turns around mid-wave, neither restarting the motion
        // nor jumping to the new destination is appropriate.
        let turn = small.offsetBy(dx: 22, dy: 0)
        for _ in 0..<4 { follower.update(live: turn, elapsed: tick, hold: false) }
        let beforeTurn = follower.frame!
        expect(beforeTurn.midX > small.midX && beforeTurn.midX < turn.midX,
               "A constant-size tile must still move the popup")
        follower.update(live: small, elapsed: tick, hold: false)
        expect(abs(follower.frame!.midX - beforeTurn.midX) < 5, "A reversal must be continuous")
        for _ in 0..<22 {
            follower.update(live: small, elapsed: tick, hold: false)
            expect((small.midX...turn.midX).contains(follower.frame!.midX), "A reversal cannot overshoot")
        }
        expect(follower.frame == small, "Returning to the starting point must settle exactly")

        // Keep the panel stationary during a click or drag, then resume from rest.
        follower.update(live: large, elapsed: tick, hold: false)
        let held = follower.frame!
        for _ in 0..<8 { follower.update(live: small, elapsed: tick, hold: true) }
        expect(follower.frame == held, "A press or drag must hold the frame")
        var stationary = PopupTileFollower()
        stationary.reset(to: held)
        stationary.update(live: large, elapsed: tick, hold: false)
        follower.update(live: large, elapsed: tick, hold: false)
        expect(follower.frame == stationary.frame, "Holding must clear old velocity")

        for direction: CGFloat in [-1, 1] {
            let side = CGRect(x: direction * 1100, y: 500, width: 72, height: 60)
            let shifted = side.offsetBy(dx: direction * 18, dy: -13)
            follower.reset(to: side)
            follower.update(live: shifted, elapsed: tick, hold: false,
                            orientation: direction < 0 ? .right : .left)
            let dx = (follower.frame!.minX - side.minX) * direction
            expect(dx > 0 && dx < 3 && follower.frame!.midY < side.midY,
                   "Both side Docks must follow horizontal and vertical changes")
        }

        // Reproduce a fast sweep from Apps to Office. The pointer enters the
        // popup when its arrow is still 25 points to the right of the live tile.
        let office = CGRect(x: 527, y: 987, width: 42, height: 54)
        let old = CGRect(x: 543, y: 969, width: 60, height: 72)
        for rate in [60, 90, 120] {
            let dt = 1.0 / Double(rate)
            follower.reset(to: old)
            for _ in 0..<(rate / 10) {
                follower.update(live: office, elapsed: dt, hold: false, selecting: true)
            }
            expect(abs(follower.frame!.midX - office.midX) < 0.5,
                   "A fast sweep must catch up within 100 ms even after entering the popup")
            expect(follower.frame!.minY == old.minY, "Centering must not lower the active grid")
            for _ in 0..<rate {
                follower.update(live: office, elapsed: dt, hold: false, selecting: true)
            }
            expect(follower.frame!.midX == office.midX, "The previous tile must never remain the anchor")
            for _ in 0..<rate { follower.update(live: office, elapsed: dt, hold: false) }
            expect(follower.frame!.minY == old.minY && follower.frame!.midX == office.midX,
                   "Leaving the grid must preserve height and horizontal alignment")
            follower.reset(to: office)
            for _ in 0..<rate { follower.update(live: old, elapsed: dt, hold: false, selecting: true) }
            expect(follower.frame!.minY == office.minY, "The grid must not rise under the pointer")
            for _ in 0..<rate { follower.update(live: old, elapsed: dt, hold: false) }
            expect(follower.frame!.minY == old.minY, "The popup should rise with new magnification")
            for i in 0..<rate {
                let sample = i % 2 == 0 ? office : old
                follower.update(live: sample, elapsed: dt, hold: false)
                expect(follower.frame!.minY == old.minY, "Repeated passes must not lower the popup")
            }
            for edge in [CoreDock.Orientation.left, .right] {
                let expanded = CGRect(x: edge == .left ? 0 : 900, y: 430, width: 72, height: 60)
                let collapsed = CGRect(x: edge == .left ? 0 : 918, y: 410, width: 54, height: 42)
                follower.reset(to: collapsed)
                for _ in 0..<rate { follower.update(live: expanded, elapsed: dt, hold: false, orientation: edge) }
                expect(follower.frame == expanded, "A side Dock can lift the popup away from the edge")
                for _ in 0..<rate { follower.update(live: collapsed, elapsed: dt, hold: false, orientation: edge) }
                expect(follower.frame!.midY == collapsed.midY &&
                       follower.frame!.minX == expanded.minX && follower.frame!.maxX == expanded.maxX,
                       "A shrinking side tile must hold distance and follow the center")
                follower.reset(to: old)
                for _ in 0..<rate {
                    follower.update(live: office, elapsed: dt, hold: false, orientation: edge, selecting: true)
                }
                expect(follower.frame!.midY == office.midY && follower.frame!.minX == old.minX &&
                       follower.frame!.maxX == old.maxX, "Side Docks must align vertically without sliding inward")
            }
        }

        follower.reset(to: large)
        for bad in [CGRect.zero, .null, .infinite, CGRect(x: CGFloat.nan, y: 1, width: 42, height: 42),
                    CGRect(x: 1, y: 1, width: -42, height: 42)] {
            follower.update(live: bad, elapsed: tick, hold: false)
            expect(follower.frame == large, "Invalid AX input cannot disturb the current frame")
        }
        for bad in [0.0, -0.02, .infinity, .nan] {
            follower.update(live: small, elapsed: bad, hold: false)
            expect(follower.frame == large, "Invalid intervals cannot advance the spring")
        }
        follower.reset(to: small)
        follower.update(live: large, elapsed: 0.3, hold: false)
        expect(small.minY - follower.frame!.minY < 3.5, "A missed tick must cap the integration interval")
        follower.update(live: small, elapsed: 5, hold: false)
        expect(follower.frame == small, "Wake must discard outdated motion")
        let external = small.offsetBy(dx: -1700, dy: 950)
        follower.update(live: external, elapsed: tick, hold: false)
        expect(follower.frame == external, "A screen switch must not fly in from the previous display")
        follower.reset(to: .zero)
        expect(follower.frame == nil, "Invalid seeds must not persist")
        follower.reset(to: small)
        follower.reset()
        expect(follower.frame == nil, "Closing must discard the anchor")
        for edge in [CoreDock.Orientation.bottom, .left, .right] {
            let wave = small.offsetBy(dx: edge == .left ? 16 : -16, dy: -14)
            follower.reset(to: small)
            let follow = PopupTileFollower.holdDrop(merging: true, onDock: true, selecting: false)
            for _ in 0..<24 {
                follower.update(live: wave, elapsed: tick, hold: follow, orientation: edge)
            }
            expect(follower.frame == wave, "Merge preview must follow the magnified destination")
            for (merging, onDock, selecting) in [(true, false, false), (true, true, true), (false, true, false)] {
                let hold = PopupTileFollower.holdDrop(merging: merging, onDock: onDock, selecting: selecting)
                follower.update(live: small, elapsed: tick, hold: hold, orientation: edge)
                expect(follower.frame == wave, "Keep the drop stable in the crossing, grid and transfer")
            }
        }
        // Moving from a magnified source into a resting neighbour must not
        // lower the destination panel, either during preview or on release.
        let sourcePanel = CGRect(x: 420, y: 905, width: 60, height: 72)
        for edge in [CoreDock.Orientation.bottom, .left, .right] {
            for target in [CGRect(x: 620, y: 923, width: 42, height: 54),
                           CGRect(x: 555.25, y: 899.5, width: 68, height: 79)] {
                let preview = PopupTileFollower.transferAnchor(destination: target, source: sourcePanel,
                                                               orientation: edge)
                let final = PopupTileFollower.transferAnchor(destination: target, source: preview,
                                                             orientation: edge)
                expect(final == preview, "Landing must use the preview frame")
                expect(PopupTileFollower.transferAnchor(destination: target, source: nil,
                                                        orientation: edge) == target,
                       "Ordinary Dock drops keep their native anchor")
                switch edge {
                case .bottom:
                    expect(preview.minY == sourcePanel.minY && preview.midX == target.midX,
                           "Bottom transfer must align height while tracking the target column")
                case .left:
                    expect(preview.maxX == sourcePanel.maxX && preview.midY == target.midY,
                           "Left transfer must align distance and row")
                case .right:
                    expect(preview.minX == sourcePanel.minX && preview.midY == target.midY,
                           "Right transfer must align distance and row")
                }
            }
        }

        print("Popup tile follower self-check passed for \(checks) cases.")
    }
}
