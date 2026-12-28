import CoreGraphics
import Foundation

@main
private enum DockDropGeometrySelfCheck {
    static func main() {
        var checks = 0
        func expect(_ condition: Bool, _ message: String) {
            precondition(condition, message)
            checks += 1
        }
        for vertical in [false, true] {
            for length: CGFloat in [24, 42, 65, 96] {
                let frame = CGRect(x: -760, y: 300, width: vertical ? 72 : length, height: vertical ? length : 72)
                func hit(_ fraction: CGFloat, tracking: Bool = false) -> Bool {
                    let point = CGPoint(x: vertical ? frame.midX : frame.minX + length * fraction,
                                        y: vertical ? frame.minY + length * fraction : frame.midY)
                    return DockDropGeometry.accepts(point, frame: frame, vertical: vertical, tracking: tracking)
                }
                expect(hit(0.50), "The center should acquire the target")
                for edge: CGFloat in [0.15, 0.85] {
                    expect(!hit(edge), "The tile edge must allow Dock reordering")
                    expect(hit(edge, tracking: true), "Small Dock movements should keep a pending hover")
                }
                for outside: CGFloat in [-0.1, 0.05, 0.95, 1.1] {
                    expect(!hit(outside, tracking: true), "An insertion gap cannot accept a drop")
                }
                expect(!DockDropGeometry.accepts(.zero, frame: .zero, vertical: vertical, tracking: true),
                       "An invalid AX frame must not accept a drop")
                expect(DockDropGeometry.nearby(CGPoint(x: frame.maxX + 50, y: frame.midY), frame: frame),
                       "A sliding neighbour must be considered")
                expect(!DockDropGeometry.nearby(.zero, frame: frame), "Distant tiles should not need AX reads")
            }
        }
        print("Dock drop geometry self-check passed for \(checks) cases.")
    }
}
