import Foundation

/// Splits a wall with doors/windows into the solid boxes that remain, in the
/// wall's own frame: `x` along the wall from `start`, `y` up from the floor.
/// Pure, so the 3D view's measurements can be unit-tested against the 2D plan.
enum WallSolids {
    struct Box: Hashable, Sendable {
        var x0: Double, x1: Double
        var y0: Double, y1: Double
    }

    static func boxes(for wall: Wall, openings: [Opening]) -> [Box] {
        let length = wall.length, height = wall.height
        guard length > 1e-6, height > 1e-6 else { return [] }

        let holes: [Box] = openings.filter { $0.onWallId == wall.id }.compactMap { op in
            let x0 = max(op.offset - op.width / 2, 0), x1 = min(op.offset + op.width / 2, length)
            let y0 = op.type == .window ? max(op.sillHeight ?? 0, 0) : 0
            let y1 = min(y0 + op.height, height)
            return x1 - x0 > 1e-3 && y1 - y0 > 1e-3 ? Box(x0: x0, x1: x1, y0: y0, y1: y1) : nil
        }
        guard !holes.isEmpty else { return [Box(x0: 0, x1: length, y0: 0, y1: height)] }

        // Vertical strips between every hole edge; each strip loses its holes.
        let cuts = Set([0, length] + holes.flatMap { [$0.x0, $0.x1] }).sorted()
        var out: [Box] = []
        for (a, b) in zip(cuts, cuts.dropFirst()) where b - a > 1e-3 {
            let mid = (a + b) / 2
            var y = 0.0
            for h in holes.filter({ $0.x0 < mid && mid < $0.x1 }).sorted(by: { $0.y0 < $1.y0 }) {
                if h.y0 - y > 1e-3 { out.append(Box(x0: a, x1: b, y0: y, y1: h.y0)) }
                y = max(y, h.y1)
            }
            if height - y > 1e-3 { out.append(Box(x0: a, x1: b, y0: y, y1: height)) }
        }
        return out
    }
}
