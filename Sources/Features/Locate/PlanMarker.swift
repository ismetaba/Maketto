import simd
import SwiftUI

/// Where the phone is on the plan, and optionally the stretch of wall in view.
struct PlanMarker: Equatable, Sendable {
    var position: Point2D
    var direction: Point2D
    var wall: (from: Point2D, to: Point2D)?

    static func == (a: PlanMarker, b: PlanMarker) -> Bool {
        a.position == b.position && a.direction == b.direction && a.wall?.from == b.wall?.from && a.wall?.to == b.wall?.to
    }

    func transformed(by pose: Pose2D) -> PlanMarker {
        PlanMarker(position: pose.apply(to: position), direction: pose.rotate(direction),
                   wall: wall.map { (pose.apply(to: $0.from), pose.apply(to: $0.to)) })
    }

    /// From a camera-to-map matrix (column by column, ARKit axes).
    init?(pose m: simd_float4x4) {
        let forward = Point2D(x: Double(-m.columns.2.x), z: Double(-m.columns.2.z))
        guard forward.length > 0.15 else { return nil }          // looking straight up or down
        self.init(position: Point2D(x: Double(m.columns.3.x), z: Double(m.columns.3.z)),
                  direction: forward * (1 / forward.length))
    }

    init(position: Point2D, direction: Point2D, wall: (from: Point2D, to: Point2D)? = nil) {
        self.position = position
        self.direction = direction
        self.wall = wall
    }

    func draw(_ context: GraphicsContext, t: PlanGeometry.Transform) {
        let p = t.apply(position)
        let angle = Angle(radians: atan2(direction.z, direction.x))
        if let wall {
            var line = Path()
            line.move(to: t.apply(wall.from))
            line.addLine(to: t.apply(wall.to))
            context.stroke(line, with: .color(Brand.clay), style: StrokeStyle(lineWidth: 7, lineCap: .round))
        }
        var cone = Path()
        cone.move(to: p)
        cone.addArc(center: p, radius: 46, startAngle: angle - .degrees(30), endAngle: angle + .degrees(30), clockwise: false)
        cone.closeSubpath()
        context.fill(cone, with: .radialGradient(Gradient(colors: [Brand.clay.opacity(0.55), Brand.clay.opacity(0)]),
                                                 center: p, startRadius: 0, endRadius: 46))
        let dot = CGRect(x: p.x - 8, y: p.y - 8, width: 16, height: 16)
        context.fill(Circle().path(in: dot), with: .color(Brand.clay))
        context.stroke(Circle().path(in: dot), with: .color(.white), lineWidth: 2.5)
    }
}

func matrix(_ v: [Double]) -> simd_float4x4? {
    guard v.count == 16, v.allSatisfy(\.isFinite) else { return nil }
    let f = v.map(Float.init)
    return simd_float4x4(SIMD4(f[0], f[1], f[2], f[3]), SIMD4(f[4], f[5], f[6], f[7]),
                         SIMD4(f[8], f[9], f[10], f[11]), SIMD4(f[12], f[13], f[14], f[15]))
}

func numbers(_ m: simd_float4x4) -> [Double] {
    (0..<4).flatMap { c in (0..<4).map { r in Double(m[c][r]) } }
}
