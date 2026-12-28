import Foundation

/// One growing icon per page. Previous targets can only coast back to rest.
struct IconHoverMotion {
    private var scales: [CGFloat] = []
    private var velocities: [CGFloat] = []
    private var settled = true
    private var lastTarget: Int?
    private var lastLimit: CGFloat = 1

    mutating func reset() {
        self = IconHoverMotion()
    }

    mutating func update(target: Int?, count: Int, maximumScale: CGFloat,
                         elapsed: TimeInterval, reduceMotion: Bool) -> [CGFloat] {
        guard count > 0 else { reset(); return [] }
        if scales.count != count {
            reset()
            scales = Array(repeating: 1, count: count)
            velocities = Array(repeating: 0, count: count)
        }

        let limit = maximumScale.isFinite ? max(1, maximumScale) : 1
        let active = target.flatMap { limit > 1 && scales.indices.contains($0) ? $0 : nil }
        if settled && active == lastTarget && limit == lastLimit { return scales }
        lastTarget = active
        lastLimit = limit
        settled = true

        // Ignore a bad timestamp. Cap stalls so a newly hovered icon doesn't
        // consume an entire entrance on the first frame after a pause.
        let dt = elapsed.isFinite ? CGFloat(min(max(elapsed, 0), 1.0 / 30)) : 0
        for i in scales.indices {
            let goal: CGFloat = i == active ? limit : 1
            let current = min(scales[i], limit)
            let offset = current - goal
            if reduceMotion || abs(offset) < 0.0001 {
                if scales[i] != goal { scales[i] = goal }
                velocities[i] = 0
                continue
            }

            // Exact critical damping. The 95% settling time is 4.744 / omega.
            // Discard velocity pointing away from a newly reversed target.
            let omega: CGFloat = offset < 0 ? 35 : 47.5
            let velocity = offset * velocities[i] > 0 ? 0 : velocities[i]
            let slope = velocity + omega * offset
            let decay = exp(-omega * dt)
            let remaining = (offset + slope * dt) * decay
            if !remaining.isFinite || abs(remaining) < 0.0001 || remaining * offset <= 0 {
                scales[i] = goal
                velocities[i] = 0
            } else {
                scales[i] = min(max(goal + remaining, min(current, goal)), max(current, goal))
                velocities[i] = (velocity - omega * slope * dt) * decay
                settled = false
            }
        }
        return scales
    }
}
