import Foundation

/// Cuts ONE room into two along a user-drawn divider line (robot-vacuum style).
///
/// A whole-home capture is a wall *soup* (exterior + interior partitions) with no
/// single closed outline, so we cannot clip a polygon. Instead we partition the
/// walls/openings/objects by which SIDE of the line each falls on — mirroring the
/// proven section-assignment split, but driven by the stroke:
///
///  - The stroke SNAPS to the nearest roughly-parallel wall (the real partition
///    the user is tracing); that wall's own line becomes the cut, so crossing
///    walls split exactly at the shared corners and each half re-closes cleanly.
///  - Walls lying ALONG the line are the divider — handed to BOTH halves (same
///    id → drawn once by the de-duped whole-home render) so both rooms close.
///  - Walls the line crosses are split at the intersection; openings follow their
///    wall piece; objects go to the side their centre lands on.
///  - With no wall to snap to (open-plan cut) the raw stroke becomes a synthetic
///    divider wall so the two halves still enclose.
///
/// Pure & platform-free (Foundation only): unit-testable with `RoomModel.mock`.
enum RoomSplitter {
    /// Perpendicular half-width of the "on the divider line" band, meters.
    private static let dividerBand = 0.30
    /// How close (m) and parallel a wall must be to the stroke to snap onto it.
    private static let snapDistance = 0.60
    private static let snapParallel = 0.70   // |cos∠| — within ~45°

    /// Split `room` by the world-space stroke `a → b`. Returns the two child
    /// rooms (negative side first) with fresh ids and inferred-later names, or
    /// nil when the line fails to separate the room into two real halves.
    static func split(_ room: RoomModel, from a: Point2D, to b: Point2D) -> [RoomModel]? {
        guard b.distance(to: a) > 0.15 else { return nil }   // ignore a stray tap

        // 1) Choose the cutting line: snap to the nearest parallel wall so the
        //    cut lands on real corners; else use the raw stroke.
        let (linePoint, lineDir, snappedToWall) = cuttingLine(room, a: a, b: b)
        let lineLen = lineDir.length
        guard lineLen > 1e-6 else { return nil }

        /// Signed side of the infinite line: sign splits the two halves,
        /// |side| / lineLen is the perpendicular distance in meters.
        func side(_ p: Point2D) -> Double {
            lineDir.x * (p.z - linePoint.z) - lineDir.z * (p.x - linePoint.x)
        }
        let band = dividerBand * lineLen   // |side| ≤ band  ⇔  within dividerBand meters

        // 2) Partition the walls.
        struct Piece { let id: UUID; let toNeg: Bool; let toPos: Bool; let lo: Double; let hi: Double }
        var negWalls: [Wall] = [], posWalls: [Wall] = []
        var routes: [UUID: [Piece]] = [:]
        var foundDivider = false
        var crossings: [Point2D] = []   // where the line enters/exits the walls

        for w in room.walls {
            let sS = side(w.start), sE = side(w.end)

            if abs(sS) <= band && abs(sE) <= band {
                // Lies along the line → the shared divider: both halves get it.
                negWalls.append(w); posWalls.append(w)
                routes[w.id] = [Piece(id: w.id, toNeg: true, toPos: true, lo: 0, hi: w.length)]
                foundDivider = true
            } else if sS <= -band && sE >= band || sS >= band && sE <= -band {
                // Clearly straddles → split at the line crossing (a real corner
                // when snapped to a wall, so the pieces meet the divider ends).
                let t = sS / (sS - sE)
                let x = w.start + (w.end - w.start) * t
                crossings.append(x)
                let splitOff = w.length * t
                let startPiece = Wall(id: w.id, start: w.start, end: x,
                                      thickness: w.thickness, height: w.height)
                let endPiece = Wall(start: x, end: w.end,
                                    thickness: w.thickness, height: w.height)
                let startNeg = sS < 0
                if startNeg { negWalls.append(startPiece); posWalls.append(endPiece) }
                else        { posWalls.append(startPiece); negWalls.append(endPiece) }
                routes[w.id] = [
                    Piece(id: startPiece.id, toNeg: startNeg,  toPos: !startNeg, lo: 0,        hi: splitOff),
                    Piece(id: endPiece.id,   toNeg: !startNeg, toPos: startNeg,  lo: splitOff, hi: w.length),
                ]
            } else {
                // Wholly on one side (midpoint decides ties near a T-junction).
                let neg = side(w.start.midpoint(to: w.end)) < 0
                if neg { negWalls.append(w) } else { posWalls.append(w) }
                routes[w.id] = [Piece(id: w.id, toNeg: neg, toPos: !neg, lo: 0, hi: w.length)]
            }
        }

        // 3) No traced partition (open-plan cut) → synthesise a divider wall. Span
        //    it between where the line actually enters and exits the room's walls
        //    (so it welds to the split pieces and both halves enclose); fall back
        //    to the raw stroke when the line grazed nothing.
        if !foundDivider && !snappedToWall {
            let ends: (Point2D, Point2D)
            if crossings.count >= 2 {
                func proj(_ p: Point2D) -> Double { (p - linePoint).dot(lineDir) }
                let sorted = crossings.sorted { proj($0) < proj($1) }
                ends = (sorted.first!, sorted.last!)
            } else {
                ends = (a, b)
            }
            let divider = Wall(start: ends.0, end: ends.1,
                               thickness: medianThickness(room.walls), height: medianHeight(room.walls))
            negWalls.append(divider); posWalls.append(divider)
        }

        // 4) Re-attach openings to their wall piece; drop any orphaned by a
        //    dropped wall.
        var negOpenings: [Opening] = [], posOpenings: [Opening] = []
        for op in room.openings {
            guard let pieces = routes[op.onWallId] else { continue }
            let piece = pieces.first { op.offset + 1e-6 >= $0.lo && op.offset - 1e-6 <= $0.hi } ?? pieces[0]
            var nOp = op
            nOp.onWallId = piece.id
            nOp.offset = max(0, op.offset - piece.lo)
            if piece.toNeg { negOpenings.append(nOp) }
            if piece.toPos { posOpenings.append(nOp) }
        }

        // 5) Objects follow the side their centre lands on.
        var negObjects: [DetectedObject] = [], posObjects: [DetectedObject] = []
        for o in room.detectedObjects {
            if side(o.center) < 0 { negObjects.append(o) } else { posObjects.append(o) }
        }

        // A real cut leaves each half with enough walls to bound a room.
        guard negWalls.count >= 3, posWalls.count >= 3 else { return nil }

        return [
            build(room, walls: negWalls, openings: negOpenings, objects: negObjects),
            build(room, walls: posWalls, openings: posOpenings, objects: posObjects),
        ]
    }

    // MARK: - Helpers

    /// The line to cut along: the nearest roughly-parallel wall's own line when
    /// the stroke traces one, else the raw stroke. Returns (point, direction,
    /// snappedToWall).
    private static func cuttingLine(_ room: RoomModel, a: Point2D, b: Point2D)
        -> (Point2D, Point2D, Bool) {
        let strokeMid = a.midpoint(to: b)
        let sd = b - a
        let sdLen = sd.length
        let strokeDir = sdLen > 1e-6 ? sd * (1 / sdLen) : Point2D(x: 1, z: 0)

        var best: (wall: Wall, d: Double)?
        for w in room.walls {
            let wd = w.direction
            guard abs(wd.x * strokeDir.x + wd.z * strokeDir.z) > snapParallel else { continue }
            let d = FloorGeometry.distance(from: strokeMid, to: w)
            if d <= snapDistance, best == nil || d < best!.d { best = (w, d) }
        }
        if let best { return (best.wall.start, best.wall.end - best.wall.start, true) }
        return (a, b - a, false)
    }

    /// Build a child room from a wall subset: keep only openings whose wall
    /// survived, reconstruct the outline (fill when it closes), leave name/kind
    /// for the review screen to assign.
    private static func build(_ src: RoomModel, walls: [Wall],
                              openings: [Opening], objects: [DetectedObject]) -> RoomModel {
        let ids = Set(walls.map(\.id))
        let keptOpenings = openings.filter { ids.contains($0.onWallId) }
        return RoomModel(
            name: "", createdAt: src.createdAt, unit: src.unit,
            walls: walls, openings: keptOpenings, detectedObjects: objects,
            floorOutline: FloorGeometry.outline(fromWalls: walls),
            source: src.source, kind: nil
        )
    }

    private static func medianThickness(_ walls: [Wall]) -> Double {
        median(walls.map(\.thickness)) ?? 0.1
    }
    private static func medianHeight(_ walls: [Wall]) -> Double {
        median(walls.map(\.height)) ?? 2.4
    }
    private static func median(_ xs: [Double]) -> Double? {
        guard !xs.isEmpty else { return nil }
        let s = xs.sorted()
        return s[s.count / 2]
    }
}
