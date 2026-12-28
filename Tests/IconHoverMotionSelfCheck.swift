import Foundation

@main
private enum IconHoverMotionSelfCheck {
    static func main() {
        var checks = 0
        func expect(_ condition: Bool, _ message: String) {
            precondition(condition, message)
            checks += 1
        }
        let plain = Array(repeating: CGFloat(1), count: 9)
        let enlarged = plain.enumerated().map { $0.offset == 4 ? CGFloat(1.25) : 1 }
        var motion = IconHoverMotion()
        func step(_ target: Int?, _ dt: TimeInterval, count: Int = 9, limit: CGFloat = 1.25,
                  reduced: Bool = false) -> [CGFloat] {
            motion.update(target: target, count: count, maximumScale: limit,
                          elapsed: dt, reduceMotion: reduced)
        }

        for rate in [60, 90, 120] {
            motion.reset()
            let dt = 1 / Double(rate)
            var previous = plain
            for frame in 1...rate {
                let current = step(4, dt)
                expect(current[4] >= previous[4] && current[4] <= 1.25, "Growth must be bounded")
                expect(current.indices.allSatisfy { $0 == 4 || current[$0] == 1 }, "Neighbours moved")
                if frame == rate / 10 {
                    expect(abs(current[4] - 1.21602794) < 0.00001, "Entrance depends on refresh rate")
                }
                if frame == Int((0.135 * Double(rate)).rounded()) {
                    expect((1.235...1.241).contains(current[4]), "Entrance must be near 95% at 135 ms")
                }
                previous = current
            }
            expect(previous == enlarged, "Entrance never settled")
            for frame in 1...rate {
                let current = step(nil, dt)
                expect(current[4] <= previous[4] && current[4] >= 1, "Release must be monotone")
                if frame == rate / 10 {
                    expect(abs(current[4] - 1.0124369) < 0.00001, "Release must reach 95% at 100 ms")
                }
                previous = current
            }
            expect(previous == plain, "Release never settled")
            for target in [0, 1, 2, 1, 4, 8, 7, 6, 7, 6, 3] {
                let current = step(target, dt)
                expect(current[target] > previous[target], "Target did not grow on reversal")
                expect(current[target] - previous[target] < 0.04, "Growth jumped at a reversal")
                expect(current.indices.allSatisfy { $0 == target || current[$0] <= previous[$0] },
                       "Old targets must not keep growing during a sweep")
                previous = current
            }
        }

        expect(step(4, 0, reduced: true) == enlarged, "Reduce Motion must switch immediately")
        expect(step(nil, 0, reduced: true) == plain, "Reduced release must be immediate")
        let stalled = step(4, 5)
        expect(stalled[4] > 1 && stalled[4] < 1.1, "A stalled frame must not skip the entrance")
        for bad in [0.0, -0.1, .nan, .infinity] {
            expect(step(4, bad) == stalled, "An invalid interval cannot move the icon")
        }
        expect(step(4, 0.016, limit: 1) == plain, "Turning magnification off should clear all icons")
        _ = step(4, 0.016)
        motion.reset()
        expect(step(nil, 0.016) == plain, "A drag reset retained a previous target")
        _ = step(4, 0.016)
        expect(step(nil, 0.016, count: 3) == [1, 1, 1], "Page length changes must discard old state")
        expect(step(4, 0.016, count: 0).isEmpty, "An empty page has no scales")
        expect(step(4, 0.016, count: -1).isEmpty, "Negative count should return an empty layout")
        expect(step(-1, 0.016) == plain && step(9, 0.016) == plain, "Invalid targets were accepted")
        expect(step(4, 0.016, limit: .nan) == plain, "Invalid strength contaminated the grid")
        _ = step(4, 0.016, reduced: true)
        expect(step(4, 0.016, limit: 1.1)[4] == 1.1, "Lowering the maximum left an oversized icon")
        print("Icon hover motion self-check passed for \(checks) cases.")
    }
}
