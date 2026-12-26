import Foundation
import CoreGraphics

/// Pure top-down floor-plan geometry: maps the portable `RoomModel`
/// (`Point2D` in world XZ meters) into screen-space `CGPoint`s for the F2
/// 2D plan `Canvas`. CoreGraphics/Foundation ONLY — no SwiftUI, no RoomPlan —
/// so it previews/unit-tests with `RoomModel.mock` on any platform.
///
/// ## Coordinate rule (SINGLE SOURCE OF TRUTH — do not deviate anywhere)
/// World floor plane is `Point2D(x, z)` in meters (Y-up dropped). Screen is
/// UIKit/Canvas: origin top-left, +x right, +y DOWN. The map is:
///
///     screen.x = (world.x - origin.x) * scale + offset.x
///     screen.y = (world.z - origin.y) * scale + offset.y     // z -> y, NOT negated
///
/// Neither axis is negated, so the map is a pure uniform scale + translation
/// (det = +scale^2 > 0): orientation-preserving, NOT a mirror. This is the
/// architect's top-down view: look straight down -Y; world +x is screen-right,
/// world +z is toward the BOTTOM of the page. Every swing/normal/rotation in
/// the renderer is derived under this one rule. Route EVERY world point through
/// `Transform.apply`; never hand-convert a point inline.
enum PlanGeometry {

    // MARK: - Transform

    /// Affine world(meters)->view(points) map: uniform scale + translation.
    /// Built by `fit(...)`. User pinch/pan are composed on top of this base in
    /// the SwiftUI layer (this struct holds only the base fit, keeping it pure).
    struct Transform: Equatable, Sendable {
        /// World-space min corner that anchors the mapping (bbox.min), meters.
        var origin: CGPoint        // NOTE: .x = world x, .y = world z
        /// Uniform meters->points scale (identical on both axes -> aspect kept).
        var scale: CGFloat         // points per meter
        /// View-space translation applied after scaling (handles centering+pan).
        var offset: CGPoint        // points

        /// World `Point2D` (meters) -> view `CGPoint` (points).
        func apply(_ p: Point2D) -> CGPoint {
            CGPoint(
                x: (CGFloat(p.x) - origin.x) * scale + offset.x,
                y: (CGFloat(p.z) - origin.y) * scale + offset.y   // z -> y
            )
        }

        /// Inverse: view `CGPoint` (points) -> world `Point2D` (meters).
        /// For hit-testing taps back onto walls/objects (used by later milestones).
        func unapply(_ q: CGPoint) -> Point2D {
            guard scale != 0 else { return Point2D(x: 0, z: 0) }
            return Point2D(
                x: Double((q.x - offset.x) / scale + origin.x),
                z: Double((q.y - offset.y) / scale + origin.y)
            )
        }

        /// Scale a world distance (meters) into view points (wall thickness,
        /// swing radius, grid spacing, footprint size...).
        func points(_ meters: Double) -> CGFloat { CGFloat(meters) * scale }
    }

    // MARK: - Bounding box

    /// Axis-aligned world bbox over ALL wall endpoints (start + end).
    /// Walls always exist (unlike `floorOutline`, nil on partial scans), and
    /// openings/objects live within the walls, so this bounds everything drawn.
    /// Returns nil when there are no walls.
    static func worldBounds(_ room: RoomModel, includeObjects: Bool = true) -> CGRect? {
        var pts: [Point2D] = []
        pts.reserveCapacity(room.walls.count * 2 + room.detectedObjects.count * 4)
        for w in room.walls { pts.append(w.start); pts.append(w.end) }
        // Fold in furniture footprint corners so overhanging objects never clip
        // (only when furniture is actually drawn).
        if includeObjects {
            for o in room.detectedObjects { pts.append(contentsOf: footprintCorners(o)) }
        }
        return bounds(of: pts)
    }

    /// AABB of an arbitrary point set, in world meters (rect.y = world z).
    static func bounds(of pts: [Point2D]) -> CGRect? {
        guard let first = pts.first else { return nil }
        var minX = first.x, maxX = first.x
        var minZ = first.z, maxZ = first.z
        for p in pts {
            minX = min(minX, p.x); maxX = max(maxX, p.x)
            minZ = min(minZ, p.z); maxZ = max(maxZ, p.z)
        }
        return CGRect(x: minX, y: minZ, width: maxX - minX, height: maxZ - minZ)
    }

    // MARK: - Fit

    /// Build the base fit `Transform` that centers the room in `size` with
    /// uniform scale and `padding` points of inset on every edge. `maxScale`
    /// clamps zoom for tiny/degenerate rooms. Returns nil for an empty room.
    static func fit(
        _ room: RoomModel,
        in size: CGSize,
        padding: CGFloat = 28,
        maxScale: CGFloat = 240,
        includeObjects: Bool = true
    ) -> Transform? {
        guard let bbox = worldBounds(room, includeObjects: includeObjects) else { return nil }
        return fit(bounds: bbox, in: size, padding: padding, maxScale: maxScale)
    }

    /// Fit an explicit world bbox — exposed so callers can union extra regions.
    static func fit(
        bounds bbox: CGRect,
        in size: CGSize,
        padding: CGFloat = 28,
        maxScale: CGFloat = 240
    ) -> Transform {
        let availW = max(size.width  - 2 * padding, 1)
        let availH = max(size.height - 2 * padding, 1)
        let worldW = bbox.width
        let worldH = bbox.height

        // Uniform scale: the smaller axis ratio wins so the room fits both ways.
        // A degenerate (zero) extent on an axis must not drive scale to 0/inf, so
        // it is ignored unless BOTH are zero.
        let sx: CGFloat = worldW > 1e-9 ? availW / CGFloat(worldW) : .greatestFiniteMagnitude
        let sy: CGFloat = worldH > 1e-9 ? availH / CGFloat(worldH) : .greatestFiniteMagnitude
        var scale = min(sx, sy)
        if !scale.isFinite { scale = 100 }            // empty/degenerate bbox
        scale = min(scale, maxScale)

        // Center the scaled content in the view.
        let scaledW = CGFloat(worldW) * scale
        let scaledH = CGFloat(worldH) * scale
        let offset = CGPoint(
            x: (size.width  - scaledW) / 2,
            y: (size.height - scaledH) / 2
        )
        return Transform(
            origin: CGPoint(x: bbox.minX, y: bbox.minY),
            scale: scale,
            offset: offset
        )
    }

    // MARK: - 1) Opening endpoints + normal

    /// The two world endpoints of an opening's gap on its wall, the wall's unit
    /// direction and normal, plus an INTERIOR-pointing normal (resolved against
    /// the room centroid) so doors swing inward and windows/openings cap cleanly.
    struct OpeningSegment {
        var start: Point2D        // gap endpoint nearer wall.start
        var end: Point2D          // gap endpoint nearer wall.end
        var center: Point2D
        var direction: Point2D    // unit, wall.start -> wall.end
        var normal: Point2D       // unit, = FloorGeometry.wallNormal (90 deg CCW of dir)
        var interiorNormal: Point2D   // unit, points INTO the room
        var thickness: Double
        var width: Double
    }

    /// `offset` is the distance from `wall.start` to the opening CENTER, so the
    /// gap spans `[offset - width/2, offset + width/2]`, clamped to the wall.
    static func openingSegment(
        _ opening: Opening,
        on wall: Wall,
        interiorReference centroid: Point2D
    ) -> OpeningSegment {
        let half = opening.width / 2
        let len = wall.length
        let a = min(max(opening.offset - half, 0), len)
        let b = min(max(opening.offset + half, 0), len)
        let p1 = wall.point(atOffset: a)
        let p2 = wall.point(atOffset: b)
        let n = FloorGeometry.wallNormal(wall)
        let mid = wall.start.midpoint(to: wall.end)
        // Interior normal points toward the room centroid.
        let toward = centroid - mid
        let interior = n.dot(toward) >= 0 ? n : (n * -1)
        return OpeningSegment(
            start: p1,
            end: p2,
            center: p1.midpoint(to: p2),
            direction: wall.direction,
            normal: n,
            interiorNormal: interior,
            thickness: wall.thickness,
            width: opening.width
        )
    }

    /// Convenience: resolve the wall from the room first.
    static func openingSegment(
        _ opening: Opening,
        in room: RoomModel,
        interiorReference centroid: Point2D
    ) -> OpeningSegment? {
        guard let wall = room.wall(opening.onWallId) else { return nil }
        return openingSegment(opening, on: wall, interiorReference: centroid)
    }

    /// Resolve the wall from an explicit wall list (used by the merged whole-home draw).
    static func openingSegment(
        _ opening: Opening,
        walls: [Wall],
        interiorReference centroid: Point2D
    ) -> OpeningSegment? {
        guard let wall = walls.first(where: { $0.id == opening.onWallId }) else { return nil }
        return openingSegment(opening, on: wall, interiorReference: centroid)
    }

    /// Every room's walls and openings, with those two rooms share (same id) listed
    /// once. When one room's copy has since become longer or shorter, both copies
    /// are kept, the later one under fresh ids so its openings stay with it.
    static func structure(of rooms: [RoomModel]) -> (walls: [Wall], openings: [Opening]) {
        var kept: [UUID: Wall] = [:]
        var walls: [Wall] = [], openings: [Opening] = []
        for room in rooms {
            var renamed: [UUID: UUID] = [:]
            for var wall in room.walls {
                if let first = kept[wall.id] {
                    if first.start.distance(to: wall.start) < 0.02,
                       first.end.distance(to: wall.end) < 0.02 { continue }
                    let fresh = UUID()
                    renamed[wall.id] = fresh
                    wall = Wall(id: fresh, start: wall.start, end: wall.end,
                                thickness: wall.thickness, height: wall.height)
                }
                kept[wall.id] = wall
                walls.append(wall)
            }
            for op in room.openings {
                if let fresh = renamed[op.onWallId] {
                    openings.append(Opening(type: op.type, onWallId: fresh, offset: op.offset,
                                            width: op.width, height: op.height, sillHeight: op.sillHeight))
                } else {
                    openings.append(op)
                }
            }
        }
        return (walls, deduped(openings))
    }

    /// De-duplicate identifiable items by id, keeping the first of each.
    static func deduped<T: Identifiable>(_ items: [T]) -> [T] where T.ID == UUID {
        var seen = Set<UUID>()
        var out: [T] = []
        out.reserveCapacity(items.count)
        for item in items where seen.insert(item.id).inserted { out.append(item) }
        return out
    }

    /// Angular distance of a wall from the nearest axis (0/90°), radians in [0, π/4].
    static func offAxis(_ wall: Wall) -> Double {
        let a = atan2(wall.direction.z, wall.direction.x)
        let m = abs(a.truncatingRemainder(dividingBy: .pi / 2))
        return min(m, .pi / 2 - m)
    }

    /// In a DOMINANTLY rectilinear home (≥80% of wall length near-axis), drop the
    /// stray off-axis walls (diagonal slivers from RoomPlan). Genuinely angled
    /// homes (lots of off-axis length) are left untouched.
    static func dropOffAxisOutliers(_ walls: [Wall], tolerance: Double = 18 * .pi / 180) -> [Wall] {
        guard walls.count > 4 else { return walls }
        var nearLen = 0.0, totalLen = 0.0
        for wall in walls {
            let l = wall.length
            totalLen += l
            if offAxis(wall) <= tolerance { nearLen += l }
        }
        guard totalLen > 0, nearLen / totalLen > 0.8 else { return walls }
        return walls.filter { offAxis($0) <= tolerance }
    }

    // MARK: - 2) Object footprint corners

    /// The 4 world-space corners of a detected object's footprint rectangle,
    /// ordered (back-left, back-right, front-right, front-left) as seen from
    /// local +z. `width` = local X extent, `depth` = local Z extent, `rotation`
    /// is yaw about +Y from world +X toward +Z (RoomModel convention).
    ///
    /// We rotate the LOCAL corner POINTS by the yaw and add the center; the
    /// renderer then runs each through `Transform.apply`. Rotating points (not
    /// the angle) makes the non-mirror property of the transform automatic.
    static func footprintCorners(_ obj: DetectedObject) -> [Point2D] {
        let hw = obj.width / 2
        let hd = obj.depth / 2
        let c = cos(obj.rotation)
        let s = sin(obj.rotation)
        let local: [(Double, Double)] = [
            (-hw, -hd),   // back-left
            ( hw, -hd),   // back-right
            ( hw,  hd),   // front-right
            (-hw,  hd),   // front-left
        ]
        // +x -> +z convention:  wx = lx*cos - lz*sin ;  wz = lx*sin + lz*cos
        return local.map { lx, lz in
            Point2D(x: obj.center.x + lx * c - lz * s,
                    z: obj.center.z + lx * s + lz * c)
        }
    }

    /// Object facing direction (local +z) in world space — for a "front" tick.
    static func facingDirection(_ obj: DetectedObject) -> Point2D {
        let c = cos(obj.rotation), s = sin(obj.rotation)
        return Point2D(x: -s, z: c)   // (0,1) rotated by yaw
    }

    // MARK: - 3) Dimension label placement

    /// Where to anchor a wall's dimension and how to orient it.
    struct DimensionLabel {
        var start: Point2D        // wall.start
        var end: Point2D          // wall.end
        var midpoint: Point2D     // wall midpoint
        var outwardNormal: Point2D // unit, points AWAY from the room interior
        var text: String
        /// Wall angle in WORLD radians (atan2(dz, dx)). The renderer recomputes
        /// the SCREEN angle from mapped endpoints (so it survives any future
        /// transform), then flips 180 deg if it would render upside down.
        var angle: Double
    }

    /// Build a dimension descriptor for `wall`. The renderer offsets the line
    /// OUTWARD by a constant POINT gap (so it never drifts with zoom); outward =
    /// the side of `outwardNormal`. `text` defaults to a "%.2f m" length string;
    /// pass `MeasurementFormat.meters(wall.length)` from the view for parity.
    static func dimensionLabel(
        for wall: Wall,
        interiorReference centroid: Point2D,
        text: String? = nil
    ) -> DimensionLabel {
        let mid = wall.start.midpoint(to: wall.end)
        var n = FloorGeometry.wallNormal(wall)
        let towardInterior = centroid - mid
        if n.dot(towardInterior) > 0 { n = n * -1 }   // make it OUTWARD
        let dir = wall.direction
        return DimensionLabel(
            start: wall.start,
            end: wall.end,
            midpoint: mid,
            outwardNormal: n,
            text: text ?? String(format: "%.2f m", wall.length),
            angle: atan2(dir.z, dir.x)
        )
    }

    // MARK: - Centroid / outline helpers

    /// Interior reference point for outward-normal resolution. Uses the
    /// area-weighted `floorOutline`/reconstructed outline when a closed polygon
    /// exists, else the mean of wall endpoints.
    static func centroid(_ room: RoomModel) -> Point2D {
        if let poly = room.floorOutline ?? FloorGeometry.outline(fromWalls: room.walls),
           poly.count >= 3,
           let c = polygonCentroid(poly) {
            return c
        }
        var sx = 0.0, sz = 0.0, n = 0.0
        for w in room.walls {
            sx += w.start.x + w.end.x
            sz += w.start.z + w.end.z
            n += 2
        }
        return n > 0 ? Point2D(x: sx / n, z: sz / n) : Point2D(x: 0, z: 0)
    }

    /// Shoelace area-weighted polygon centroid (world XZ). nil for degenerate area.
    static func polygonCentroid(_ poly: [Point2D]) -> Point2D? {
        guard poly.count >= 3 else { return nil }
        var area = 0.0, cx = 0.0, cz = 0.0
        for i in 0..<poly.count {
            let a = poly[i]
            let b = poly[(i + 1) % poly.count]
            let cross = a.x * b.z - b.x * a.z
            area += cross
            cx += (a.x + b.x) * cross
            cz += (a.z + b.z) * cross
        }
        area *= 0.5
        guard abs(area) > 1e-9 else { return nil }
        return Point2D(x: cx / (6 * area), z: cz / (6 * area))
    }

    /// Floor polygon in WORLD meters (outline if valid, else nil). The renderer
    /// maps it through `Transform.apply`. Returns nil if no closed polygon.
    static func floorPolygon(_ room: RoomModel) -> [Point2D]? {
        let poly = room.floorOutline ?? FloorGeometry.outline(fromWalls: room.walls)
        guard let poly, poly.count >= 3 else { return nil }
        return poly
    }

    // MARK: - Multi-room (whole home)

    /// Union bounding box over several rooms (all in one shared world frame).
    static func worldBounds(_ rooms: [RoomModel], includeObjects: Bool = false) -> CGRect? {
        var rect: CGRect?
        for room in rooms {
            guard let b = worldBounds(room, includeObjects: includeObjects) else { continue }
            rect = rect.map { $0.union(b) } ?? b
        }
        return rect
    }

    /// Fit a whole home (many rooms) into a view. Lower default maxScale so a
    /// one-room home doesn't render enormous.
    static func fit(_ rooms: [RoomModel], in size: CGSize,
                    padding: CGFloat = 28, maxScale: CGFloat = 120) -> Transform? {
        guard let bbox = worldBounds(rooms) else { return nil }
        return fit(bounds: bbox, in: size, padding: padding, maxScale: maxScale)
    }

    /// The same, into one part of the view: the region that controls floating
    /// over the plan leave free.
    static func fit(_ rooms: [RoomModel], in region: CGRect,
                    padding: CGFloat = 28, maxScale: CGFloat = 120) -> Transform? {
        guard var t = fit(rooms, in: region.size, padding: padding, maxScale: maxScale) else { return nil }
        t.offset.x += region.minX
        t.offset.y += region.minY
        return t
    }

    /// Floor area (m²) via shoelace over the room's floor polygon, falling back to
    /// the wall bounding-box area when the walls don't form a closed loop.
    static func area(of room: RoomModel) -> Double {
        if let poly = floorPolygon(room), poly.count >= 3 {
            var s = 0.0
            for i in 0..<poly.count {
                let a = poly[i], b = poly[(i + 1) % poly.count]
                s += a.x * b.z - b.x * a.z
            }
            return abs(s) * 0.5
        }
        if let b = worldBounds(room) { return Double(b.width) * Double(b.height) }
        return 0
    }

    /// A representative interior point: floor-polygon centroid, else wall-bbox centre.
    /// Used for labels and tap-fallback so every detected room stays usable even
    /// when its walls don't close into a polygon.
    static func roomCenter(_ room: RoomModel) -> Point2D? {
        if let poly = floorPolygon(room), let c = polygonCentroid(poly) { return c }
        if let b = worldBounds(room) { return Point2D(x: Double(b.midX), z: Double(b.midY)) }
        return nil
    }

    // MARK: - Room labels (whole home)

    /// A room's name over its area is about twice as wide as it is tall, so
    /// free room sideways counts for half: the search below looks for free
    /// space of this shape, width over height.
    static let labelAspect = 2.0
    /// A name alone, turned to read upwards in a narrow room, is about four
    /// times as tall as it is wide.
    static let uprightAspect = 4.0

    /// What a room label on the whole-home plan must keep off, and the best
    /// spots found for each room's label.
    struct LabelLayout: Sendable {
        /// The clearest point of each room's bare floor for a label written
        /// across: away from walls, door swings and furniture. Every room with
        /// a closed floor has one.
        var spots: [UUID: Point2D] = [:]
        /// The same for a name written upwards, which wants a long free run
        /// rather than a wide one.
        var uprightSpots: [UUID: Point2D] = [:]
        /// The roomiest point on a piece of the room's furniture — for a name
        /// that fits on no bare floor: on the bed, not across its outline.
        var furnitureSpots: [UUID: Point2D] = [:]
        /// Wall centre lines, each with half the wall's thickness.
        fileprivate var lines: [(a: Point2D, b: Point2D, half: Double)] = []
        /// Furniture outlines, then door swings.
        fileprivate var solids: [[Point2D]] = []
        /// How many of `solids` are furniture.
        fileprivate var pieces = 0

        /// Free space this deep (metres above and below a label's middle) is
        /// more than any label needs; past it, nearness to the middle of the
        /// room decides.
        private static let enough = 1.0
        /// How much free space a spot may give up for each metre it lies nearer
        /// the middle of the room.
        private static let pull = 0.05

        init() {}

        /// Whether a box centred on `p` — half sizes in metres — touches
        /// nothing drawn: no wall (as thick as it is drawn), door swing or
        /// piece of furniture. `onFurniture` lets it stand on a piece, so long
        /// as it crosses no outline.
        func isFree(around p: Point2D, halfWidth: Double, halfHeight: Double,
                    onFurniture: Bool = false) -> Bool {
            guard halfWidth > 0, halfHeight > 0 else { return false }
            return wallReach(from: p, halfWidth, halfHeight, drawn: true) > 1
                && solidReach(from: p, halfWidth, halfHeight, inside: onFurniture) > 1
        }

        /// How many times over a box of this shape, centred on `p`, could grow
        /// before it touched a wall's centre line or the outline of a door
        /// swing or a piece of furniture. Standing on one counts as 0, unless
        /// `onFurniture` allows it.
        func reach(from p: Point2D, halfWidth: Double, halfHeight: Double,
                   onFurniture: Bool = false) -> Double {
            guard halfWidth > 0, halfHeight > 0 else { return 0 }
            return min(wallReach(from: p, halfWidth, halfHeight, drawn: false),
                       solidReach(from: p, halfWidth, halfHeight, inside: onFurniture))
        }

        /// The same against the walls: their centre lines or, `drawn`, their
        /// whole thickness. A box clears a thick wall exactly when the box
        /// grown by half that thickness clears the wall's centre line.
        private func wallReach(from p: Point2D, _ halfWidth: Double, _ halfHeight: Double,
                               drawn: Bool) -> Double {
            var best = Double.greatestFiniteMagnitude
            for line in lines {
                let half = drawn ? line.half : 0
                best = min(best, Self.reach(from: p, to: line.a, line.b, halfWidth + half, halfHeight + half))
            }
            return best
        }

        /// The same against the outlines of door swings and furniture. A point
        /// on one of them has no reach at all, unless `inside` allows it.
        private func solidReach(from p: Point2D, _ halfWidth: Double, _ halfHeight: Double,
                                inside: Bool) -> Double {
            var best = Double.greatestFiniteMagnitude
            for solid in solids {
                if !inside, PlanGeometry.contains(solid, p) { return 0 }
                for i in solid.indices {
                    best = min(best, Self.reach(from: p, to: solid[i], solid[(i + 1) % solid.count],
                                                halfWidth, halfHeight))
                }
            }
            return best
        }

        private func isOnFurniture(_ p: Point2D) -> Bool {
            solids.prefix(pieces).contains { PlanGeometry.contains($0, p) }
        }

        /// The part of this layout that lies in or beside `box`.
        fileprivate func only(near box: CGRect) -> LabelLayout {
            func isNear(_ points: [Point2D]) -> Bool {
                PlanGeometry.bounds(of: points).map { $0.insetBy(dx: -0.01, dy: -0.01).intersects(box) } ?? false
            }
            var part = LabelLayout()
            part.solids = solids.prefix(pieces).filter(isNear)
            part.pieces = part.solids.count
            part.solids += solids.dropFirst(pieces).filter(isNear)
            part.lines = lines.filter { isNear([$0.a, $0.b]) }
            return part
        }

        /// The same for one segment a–b. Counted in box-widths sideways and
        /// box-heights up and down, the box is a unit square, and the answer is
        /// the larger coordinate of the segment's nearest point. That is convex
        /// along the segment, so its minimum sits at an end, or where one
        /// coordinate changes sign or the two swap rank.
        private static func reach(from p: Point2D, to a: Point2D, _ b: Point2D,
                                  _ halfWidth: Double, _ halfHeight: Double) -> Double {
            let ax = (a.x - p.x) / halfWidth, az = (a.z - p.z) / halfHeight
            let bx = (b.x - p.x) / halfWidth, bz = (b.z - p.z) / halfHeight
            let dx = bx - ax, dz = bz - az
            func at(_ num: Double, _ den: Double) -> Double {
                guard abs(den) > 1e-12 else { return .greatestFiniteMagnitude }
                let t = num / den
                guard t > 0, t < 1 else { return .greatestFiniteMagnitude }
                return max(abs(ax + dx * t), abs(az + dz * t))
            }
            let ends = min(max(abs(ax), abs(az)), max(abs(bx), abs(bz)))
            let signs = min(at(-ax, dx), at(-az, dz))
            let ranks = min(at(az - ax, dx - dz), at(-(ax + az), dx + dz))
            return min(ends, min(signs, ranks))
        }

        /// The point of `floor` with the most free space of this shape around
        /// it, preferring the middle of the room among spots that are as good.
        /// `onFurniture` looks on the room's furniture, not on its bare floor.
        fileprivate func clearestPoint(in floor: [Point2D], halfWidth: Double, halfHeight: Double,
                                       onFurniture: Bool = false) -> Point2D? {
            guard let box = PlanGeometry.bounds(of: floor), box.width > 0, box.height > 0 else { return nil }
            let centre = Point2D(x: Double(box.midX), z: Double(box.midY))
            let middle = PlanGeometry.polygonCentroid(floor) ?? centre
            // A grid through the centre: fine for small rooms, capped for large ones.
            let step = max(0.1, Double(max(box.width, box.height)) / 32)
            let nx = Int(Double(box.width) / 2 / step), nz = Int(Double(box.height) / 2 / step)

            var best: (point: Point2D, score: Double)?
            func consider(_ p: Point2D) {
                guard PlanGeometry.contains(floor, p), !onFurniture || isOnFurniture(p) else { return }
                // Room for a label of this shape first, and room all round as
                // well, so the label sits in the middle of its pocket, not at
                // its edge.
                let shaped = min(reach(from: p, halfWidth: halfWidth, halfHeight: halfHeight,
                                       onFurniture: onFurniture), Self.enough)
                let round = shaped > 0
                    ? min(reach(from: p, halfWidth: 1, halfHeight: 1, onFurniture: onFurniture), Self.enough)
                    : 0
                let score = shaped + 0.5 * round - Self.pull * p.distance(to: middle)
                if let b = best, score <= b.score + 1e-9 { return }
                best = (p, score)
            }
            consider(middle)
            for i in -nx...nx {
                for j in -nz...nz {
                    consider(Point2D(x: centre.x + Double(i) * step, z: centre.z + Double(j) * step))
                }
            }
            // Then closer in around the best of the grid, three times as fine
            // each round, so the spot is the middle of its pocket to about a
            // centimetre.
            var fine = step
            for _ in 0..<3 {
                guard let around = best?.point else { break }
                fine /= 3
                for i in -1...1 {
                    for j in -1...1 where i != 0 || j != 0 {
                        consider(Point2D(x: around.x + Double(i) * fine, z: around.z + Double(j) * fine))
                    }
                }
            }
            return best?.point
        }
    }

    /// Lays out the room labels of a whole-home plan: for each room, the point
    /// of its floor with the most free space around it — away from walls, door
    /// swings and furniture — so its name is not written across them; the same
    /// for a name written upwards; and the roomiest point on its furniture.
    /// Nothing here depends on zoom, so the spots stay put while the map is
    /// pinched.
    static func labelLayout(for rooms: [RoomModel], furniture: [PlacedFurniture] = []) -> LabelLayout {
        // The same walls and door swings the plan draws.
        let drawn = structure(of: rooms)
        let walls = dropOffAxisOutliers(drawn.walls)
        let home = HomeGeometry.bboxCenter(of: rooms)

        var layout = LabelLayout()
        layout.lines = walls.map { ($0.start, $0.end, $0.thickness / 2) }
        // A rug lies flat under everything; a name on one reads fine.
        layout.solids = furniture.filter { $0.kind != .rug }.map(\.footprint)
        layout.pieces = layout.solids.count
        for opening in drawn.openings where opening.type == .door {
            guard let seg = openingSegment(opening, walls: walls, interiorReference: home) else { continue }
            layout.solids.append(doorSwing(seg))
        }
        for room in rooms {
            guard let floor = floorPolygon(room), let box = bounds(of: floor) else { continue }
            // Only what stands in the room or right beside it can touch its
            // label; leaving the rest out keeps a large home quick.
            let near = layout.only(near: box.insetBy(dx: -1, dy: -1))
            layout.spots[room.id] = near.clearestPoint(in: floor, halfWidth: labelAspect, halfHeight: 1)
            layout.uprightSpots[room.id] = near.clearestPoint(in: floor, halfWidth: 1, halfHeight: uprightAspect)
            layout.furnitureSpots[room.id] = near.clearestPoint(in: floor, halfWidth: labelAspect, halfHeight: 1,
                                                                onFurniture: true)
        }
        return layout
    }

    /// The quarter circle a door leaf sweeps, as the plan draws it: hinged at
    /// the gap's first end and opening into the home.
    static func doorSwing(_ seg: OpeningSegment) -> [Point2D] {
        let along = seg.end - seg.start
        let into = seg.interiorNormal * along.length
        let steps = 6
        return [seg.start] + (0...steps).map { i -> Point2D in
            let a = Double(i) / Double(steps) * .pi / 2
            return seg.start + along * cos(a) + into * sin(a)
        }
    }

    /// Furniture with a corner outside the room (it doesn't fit where it is).
    /// Empty when the walls never closed, since "outside" is unknown then.
    static func outsideRoom(_ items: [PlacedFurniture], _ room: RoomModel) -> Set<UUID> {
        guard let poly = floorPolygon(room) else { return [] }
        return Set(items.filter { item in
            item.footprint.contains { p in
                // Pull corners in 1 cm so touching the wall line is not "outside".
                let toCenter = item.center - p
                let d = toCenter.length
                return !contains(poly, d > 0.01 ? p + toCenter * (0.01 / d) : p)
            }
        }.map(\.id))
    }

    /// Even-odd point-in-polygon test (floor plane) — for tap-a-room hit testing.
    static func contains(_ poly: [Point2D], _ p: Point2D) -> Bool {
        guard poly.count >= 3 else { return false }
        var inside = false
        var j = poly.count - 1
        for i in 0..<poly.count {
            let a = poly[i], b = poly[j]
            if (a.z > p.z) != (b.z > p.z) {
                let x = a.x + (p.z - a.z) / (b.z - a.z) * (b.x - a.x)
                if p.x < x { inside.toggle() }
            }
            j = i
        }
        return inside
    }
}
