import Foundation

/// Pure floor-plane geometry on our portable types — NO RoomPlan dependency,
/// so it is unit-testable with mock data on any platform.
enum FloorGeometry {
    /// Floor-plane normal of a wall (perpendicular to its direction).
    static func wallNormal(_ wall: Wall) -> Point2D {
        let d = wall.direction
        return Point2D(x: -d.z, z: d.x)
    }

    /// Point-to-segment distance on the floor plane (meters).
    static func distance(from p: Point2D, to wall: Wall) -> Double {
        let ab = wall.end - wall.start
        let abLen2 = ab.dot(ab)
        guard abLen2 > 1e-9 else { return p.distance(to: wall.start) }
        var t = (p - wall.start).dot(ab) / abLen2
        t = min(max(t, 0), 1)
        let proj = wall.start + ab * t
        return p.distance(to: proj)
    }

    /// Order wall corners into a closed loop by WALKING wall adjacency (shared
    /// endpoints) — correct for non-convex (L/U) rooms, unlike an angular sort.
    /// Returns nil when the walls do not form a single simple closed loop
    /// (e.g. a partial scan), so consumers never trust a degenerate polygon.
    static func outline(fromWalls walls: [Wall], tolerance: Double = 0.02) -> [Point2D]? {
        guard walls.count >= 3 else { return nil }

        // Canonical corner list (merge endpoints within tolerance).
        var corners: [Point2D] = []
        func cornerIndex(_ p: Point2D) -> Int {
            if let i = corners.firstIndex(where: { $0.distance(to: p) < tolerance }) { return i }
            corners.append(p)
            return corners.count - 1
        }

        // Corner-adjacency graph from wall connectivity.
        var adjacency: [Int: [Int]] = [:]
        for wall in walls {
            let a = cornerIndex(wall.start)
            let b = cornerIndex(wall.end)
            guard a != b else { continue }
            adjacency[a, default: []].append(b)
            adjacency[b, default: []].append(a)
        }
        guard corners.count >= 3 else { return nil }
        // A simple closed loop requires every corner to have exactly two neighbors.
        guard adjacency.count == corners.count,
              adjacency.allSatisfy({ $0.value.count == 2 }) else { return nil }

        // Walk wall-to-wall through shared corners to order the loop.
        var order: [Int] = []
        var previous = -1
        var current = 0
        repeat {
            order.append(current)
            let neighbors = adjacency[current] ?? []
            guard let next = neighbors.first(where: { $0 != previous }) ?? neighbors.first
            else { return nil }
            previous = current
            current = next
            if order.count > corners.count { return nil }   // malformed-graph guard
        } while current != 0

        guard order.count == corners.count else { return nil }
        return order.map { corners[$0] }
    }

    /// The outer boundary of walls that close but also branch (a partition drawn
    /// inside a room), for which `outline` gives nil. nil when the walls don't
    /// enclose their whole extent, so half a scan never passes for a room.
    static func outerOutline(fromWalls walls: [Wall], tolerance: Double = 0.02) -> [Point2D]? {
        var corners: [Point2D] = []
        func cornerIndex(_ p: Point2D) -> Int {
            if let i = corners.firstIndex(where: { $0.distance(to: p) < tolerance }) { return i }
            corners.append(p)
            return corners.count - 1
        }
        var next: [Int: Set<Int>] = [:]
        for wall in walls {
            let a = cornerIndex(wall.start), b = cornerIndex(wall.end)
            guard a != b else { continue }
            next[a, default: []].insert(b)
            next[b, default: []].insert(a)
        }
        // Walls that lead nowhere enclose nothing.
        while let end = next.first(where: { $0.value.count < 2 }) {
            for other in end.value { next[other]?.remove(end.key) }
            next[end.key] = nil
        }
        // Start at an extreme corner and keep turning the same way: that walk
        // goes round the outside.
        guard let start = next.keys.min(by: { (corners[$0].x, corners[$0].z) < (corners[$1].x, corners[$1].z) })
        else { return nil }
        let steps = next.values.reduce(0) { $0 + $1.count }
        var loop: [Int] = [start]
        var heading = -Double.pi / 2        // nothing lies on this side of `start`
        var current = start, first: Int?
        for _ in 0...steps {
            let turn = { (n: Int) -> Double in
                let d = corners[n] - corners[current]
                let t = (atan2(d.z, d.x) - heading).truncatingRemainder(dividingBy: 2 * .pi)
                return t <= 1e-9 ? t + 2 * .pi : t
            }
            guard let step = next[current]?.min(by: { turn($0) < turn($1) }) else { return nil }
            if current == start, step == first { break }
            if first == nil { first = step }
            // Measured from the way back, so the next wall round is found first.
            let back = corners[current] - corners[step]
            heading = atan2(back.z, back.x)
            current = step
            loop.append(step)
        }
        guard loop.count > 3, loop.last == start else { return nil }
        loop.removeLast()
        // Corners in the middle of a straight run say nothing about the shape.
        let points = loop.indices.compactMap { i -> Point2D? in
            let p = corners[loop[i]]
            let a = p - corners[loop[(i + loop.count - 1) % loop.count]], b = corners[loop[(i + 1) % loop.count]] - p
            return abs(a.x * b.z - a.z * b.x) < 1e-6 * a.length * b.length && a.dot(b) > 0 ? nil : p
        }
        guard points.count >= 3,
              let all = PlanGeometry.bounds(of: walls.flatMap { [$0.start, $0.end] }),
              let own = PlanGeometry.bounds(of: points),
              own.insetBy(dx: -0.05, dy: -0.05).contains(all) else { return nil }
        return points
    }
}
