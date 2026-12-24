import Foundation
import Observation

/// Editable working copy of a room as a shared-corner graph: walls are edges
/// between corner vertices, so dragging a corner moves EVERY incident wall (an
/// L-junction stays joined). Built from a RoomModel on enter, flattened back on
/// save. Transient — never persisted; the RoomModel stays the Codable truth.
@MainActor
@Observable
final class EditableRoom {
    struct Corner: Identifiable, Hashable { let id: UUID; var p: Point2D }
    struct Edge: Identifiable, Hashable {
        let id: UUID            // == original Wall.id, so openings stay attached
        var a: UUID
        var b: UUID
        var thickness: Double
        var height: Double
    }

    let roomId: UUID
    var name: String
    let createdAt: Date
    let unit: LengthUnit
    let source: RoomSource
    let kind: RoomKind?
    let weld: Double            // corner coincidence tolerance (== outline default)

    private(set) var corners: [UUID: Corner] = [:]
    private(set) var edges: [Edge] = []
    private(set) var openings: [Opening]
    private(set) var detectedObjects: [DetectedObject]
    private(set) var furniture: [PlacedFurniture]

    /// Editor selection (at most one of the two is set).
    private(set) var selectedWallID: UUID?
    private(set) var selectedFurnitureID: UUID?

    private struct Snapshot {
        var corners: [UUID: Corner]
        var edges: [Edge]
        var openings: [Opening]
        var furniture: [PlacedFurniture]
    }
    private let baseline: Snapshot
    private var undoStack: [Snapshot] = []
    private var redoStack: [Snapshot] = []
    private var dragBaseline: Snapshot?

    init(_ room: RoomModel, furniture: [PlacedFurniture] = [], weld: Double = 0.02) {
        roomId = room.id
        name = room.name
        createdAt = room.createdAt
        unit = room.unit
        source = room.source
        kind = room.kind
        self.weld = weld
        openings = room.openings
        detectedObjects = room.detectedObjects
        self.furniture = furniture

        // Build the corner graph with a LOCAL helper (no instance-method call
        // before all stored properties are initialized).
        var builtCorners: [UUID: Corner] = [:]
        var builtEdges: [Edge] = []
        func cid(_ p: Point2D) -> UUID {
            for (id, c) in builtCorners where c.p.distance(to: p) < weld { return id }
            let id = UUID()
            builtCorners[id] = Corner(id: id, p: p)
            return id
        }
        for wall in room.walls {
            let a = cid(wall.start)
            let b = cid(wall.end)
            guard a != b else { continue }
            builtEdges.append(Edge(id: wall.id, a: a, b: b, thickness: wall.thickness, height: wall.height))
        }
        corners = builtCorners
        edges = builtEdges
        baseline = Snapshot(corners: builtCorners, edges: builtEdges,
                            openings: room.openings, furniture: furniture)
    }

    // MARK: - Derived

    /// Live walls for rendering (cheap; safe to call every frame).
    func materializedWalls() -> [Wall] {
        edges.compactMap { e in
            guard let a = corners[e.a]?.p, let b = corners[e.b]?.p else { return nil }
            return Wall(id: e.id, start: a, end: b, thickness: e.thickness, height: e.height)
        }
    }

    /// Flatten the graph back to a RoomModel for persistence.
    func flattened() -> RoomModel {
        let walls = materializedWalls()
        return RoomModel(
            id: roomId, name: name, createdAt: createdAt, unit: unit,
            walls: walls, openings: openings, detectedObjects: detectedObjects,
            floorOutline: FloorGeometry.outline(fromWalls: walls, tolerance: weld)
                ?? FloorGeometry.outerOutline(fromWalls: walls, tolerance: weld),
            source: source, kind: kind
        )
    }

    var isDirty: Bool {
        edges != baseline.edges || corners != baseline.corners
            || openings != baseline.openings || furniture != baseline.furniture
    }
    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    // MARK: - Hit testing (world space)

    func corner(near p: Point2D, within radius: Double) -> UUID? {
        var best: (UUID, Double)?
        for (id, c) in corners {
            let d = c.p.distance(to: p)
            if d <= radius, best == nil || d < best!.1 { best = (id, d) }
        }
        return best?.0
    }

    func wall(near p: Point2D, within radius: Double) -> UUID? {
        var best: (UUID, Double)?
        for wall in materializedWalls() {
            let d = FloorGeometry.distance(from: p, to: wall)
            if d <= radius, best == nil || d < best!.1 { best = (wall.id, d) }
        }
        return best?.0
    }

    func cornerPosition(_ id: UUID) -> Point2D? { corners[id]?.p }

    // MARK: - Operations

    /// Begin a corner drag — captures the pre-drag state for one undo step.
    func beginCornerDrag() { dragBaseline = snapshot() }

    /// Live move (no undo/snap) — call on every drag change.
    func dragCorner(_ id: UUID, to p: Point2D) {
        corners[id]?.p = p
        if let dragBaseline { reprojectOpenings(from: dragBaseline) }
    }

    /// Commit a corner move: snap to grid + weld onto a nearby corner, push undo.
    func endCornerDrag(_ id: UUID, gridStep: Double = 0.05) {
        guard let baseline = dragBaseline else { return }
        dragBaseline = nil
        if var c = corners[id] {
            c.p = Point2D(x: (c.p.x / gridStep).rounded() * gridStep,
                          z: (c.p.z / gridStep).rounded() * gridStep)
            // Straighten: line up with a joined corner that is almost level.
            for e in edges where e.a == id || e.b == id {
                guard let n = corners[e.a == id ? e.b : e.a]?.p else { continue }
                if abs(n.x - c.p.x) < Self.alignReach { c.p.x = n.x }
                if abs(n.z - c.p.z) < Self.alignReach { c.p.z = n.z }
            }
            corners[id] = c
            if let other = corner(near: c.p, within: max(weld, gridStep) * 1.5) , other != id {
                mergeCorner(id, into: other)
            }
        }
        reprojectOpenings(from: baseline)
        commit(baseline)
    }

    // MARK: - Walls: drag & exact length

    /// Corners closer than this to level/plumb snap to it, meters.
    private static let alignReach = 0.08
    static let minWallLength = 0.2
    static let maxWallLength = 50.0

    func beginWallDrag() { dragBaseline = snapshot() }

    /// Slide a wall sideways by `delta` measured from the drag start. Adjoining
    /// walls stretch or shrink, so corners stay joined and square.
    func dragWall(_ id: UUID, by delta: Point2D, gridStep: Double = 0) {
        guard let base = dragBaseline, let e = base.edges.first(where: { $0.id == id }),
              let a = base.corners[e.a]?.p, let b = base.corners[e.b]?.p else { return }
        let n = FloorGeometry.wallNormal(Wall(start: a, end: b))
        var amount = delta.dot(n)
        if gridStep > 0 { amount = (amount / gridStep).rounded() * gridStep }
        corners = base.corners
        openings = base.openings
        move([e.a, e.b], by: n * amount)
        reprojectOpenings(from: base)
    }

    func endWallDrag(_ id: UUID, by delta: Point2D) {
        guard let base = dragBaseline else { return }
        dragWall(id, by: delta, gridStep: 0.05)
        dragBaseline = nil
        // A wall pushed through its neighbours would invert the room.
        if isBroken(comparedTo: base) {
            apply(base)
            return
        }
        if corners != base.corners { commit(base) }
    }

    /// Set a wall's exact length by moving its end corner along the wall; the
    /// walls standing on that corner move with it so the room stays square.
    /// Returns false (nothing changed) when the length is out of range.
    @discardableResult
    func setWallLength(_ id: UUID, to length: Double) -> Bool {
        guard (Self.minWallLength...Self.maxWallLength).contains(length),
              let e = edges.first(where: { $0.id == id }),
              let a = corners[e.a]?.p, let b = corners[e.b]?.p else { return false }
        let wall = Wall(start: a, end: b)
        let base = snapshot()
        let delta = wall.direction * (length - wall.length)
        guard delta.length > 1e-6 else { return true }
        var moving = carried([e.b], along: delta)
        if moving.contains(e.a) { moving = [e.b] }   // odd shapes: move just the corner
        shift(moving, by: delta)
        if isBroken(comparedTo: base) {
            apply(base)
            return false
        }
        reprojectOpenings(from: base)
        commit(base)
        return true
    }

    /// Move walls along with the shared walls they stand on (see `SharedWalls`),
    /// keeping any gap between the two. Not an undo step: used on rooms that are
    /// not on screen. Returns false, unchanged, when this would break the room.
    func realign(_ links: [SharedWalls.Link]) -> Bool {
        let base = snapshot()
        for link in links {
            guard let e = edges.first(where: { $0.id == link.wallID }) else { continue }
            let n = FloorGeometry.wallNormal(link.from)
            // Measured from where the corner is NOW, so a wall already carried
            // along by an earlier link is not moved twice.
            func delta(_ id: UUID) -> Point2D {
                guard let was = base.corners[id]?.p, let now = corners[id]?.p else { return n * 0 }
                let offset = (was - link.from.start).dot(n)
                let k = SharedWalls.correction(for: now, offset: offset, from: link.from, to: link.to)
                return n * (abs(k) > SharedWalls.stillness ? k : 0)
            }
            if link.from.direction.dot(link.to.direction) > 1 - 1e-9 {
                move([e.a, e.b], by: delta(e.a))
            } else {
                // Turned: only corners beside the wall follow. Past its ends the
                // line would swing far away from anything the user touched.
                for id in [e.a, e.b] {
                    guard let p = base.corners[id]?.p else { continue }
                    let along = (p - link.from.start).dot(link.from.direction)
                    if along > -0.05, along < link.from.length + 0.05 { shift([id], by: delta(id)) }
                }
            }
        }
        if isBroken(comparedTo: base) {
            apply(base)
            return false
        }
        reprojectOpenings(from: base)
        return true
    }

    /// True when an edit crushed a wall to nothing or turned it back to front.
    private func isBroken(comparedTo base: Snapshot) -> Bool {
        edges.contains { e in
            guard let a = corners[e.a]?.p, let b = corners[e.b]?.p,
                  let a0 = base.corners[e.a]?.p, let b0 = base.corners[e.b]?.p else { return false }
            let now = b - a, was = b0 - a0
            guard was.length >= Self.minWallLength else { return false }
            return now.length < Self.minWallLength / 2 || now.dot(was) <= 0
        }
    }

    private func move(_ seeds: Set<UUID>, by delta: Point2D) {
        guard delta.length > 1e-9 else { return }
        shift(carried(seeds, along: delta), by: delta)
    }

    /// Works on a copy: reading `corners` while writing it in one statement is an
    /// exclusivity violation on an @Observable property.
    private func shift(_ ids: Set<UUID>, by delta: Point2D) {
        var next = corners
        for id in ids {
            guard let p = next[id]?.p else { continue }
            next[id]?.p = p + delta
        }
        corners = next
    }

    /// Corners that travel with `seeds`: everything joined through walls lying
    /// ACROSS the motion. Walls lying along it absorb the change in length.
    private func carried(_ seeds: Set<UUID>, along delta: Point2D) -> Set<UUID> {
        let dir = delta * (1 / delta.length)
        var moving = seeds
        var queue = Array(seeds)
        while let c = queue.popLast() {
            for e in edges where e.a == c || e.b == c {
                let other = e.a == c ? e.b : e.a
                guard !moving.contains(other), let p = corners[c]?.p, let q = corners[other]?.p,
                      abs(Wall(start: p, end: q).direction.dot(dir)) < 0.5 else { continue }
                moving.insert(other)
                queue.append(other)
            }
        }
        return moving
    }

    /// Doors and windows keep their place in the room (not their distance from
    /// a corner that moved), clamped so they never hang off the wall.
    private func reprojectOpenings(from base: Snapshot) {
        func wall(_ id: UUID, _ edges: [Edge], _ corners: [UUID: Corner]) -> Wall? {
            guard let e = edges.first(where: { $0.id == id }),
                  let a = corners[e.a]?.p, let b = corners[e.b]?.p else { return nil }
            return Wall(start: a, end: b)
        }
        openings = base.openings.compactMap { op in
            guard let now = wall(op.onWallId, edges, corners) else { return nil }
            guard let was = wall(op.onWallId, base.edges, base.corners),
                  was.start != now.start || was.end != now.end else { return op }
            var out = op
            let along = (was.point(atOffset: op.offset) - now.start).dot(now.direction)
            let half = min(op.width, now.length) / 2
            out.offset = min(max(along, half), now.length - half)
            return out
        }
    }

    // MARK: - Selection

    func selectWall(_ id: UUID?) { selectedWallID = id; selectedFurnitureID = nil }
    func selectFurniture(_ id: UUID?) { selectedFurnitureID = id; selectedWallID = nil }

    var selectedWall: Wall? {
        selectedWallID.flatMap { id in materializedWalls().first { $0.id == id } }
    }
    var selectedFurniture: PlacedFurniture? {
        selectedFurnitureID.flatMap { id in furniture.first { $0.id == id } }
    }

    // MARK: - Furniture

    /// Topmost item under a point; rugs only when nothing stands on them.
    func furniture(at p: Point2D, slop: Double) -> UUID? {
        let hits = furniture.filter { item in
            if PlanGeometry.contains(item.footprint, p) { return true }
            return item.center.distance(to: p) <= slop
        }
        return (hits.last { $0.kind != .rug } ?? hits.last)?.id
    }

    /// Drop a new item near the room's middle and select it.
    func addFurniture(_ item: PlacedFurniture) {
        let base = snapshot()
        var item = item
        while furniture.contains(where: { $0.center.distance(to: item.center) < 0.1 }) {
            item.center = item.center + Point2D(x: 0.25, z: 0.25)
        }
        furniture.append(item)
        selectFurniture(item.id)
        commit(base)
    }

    func beginFurnitureDrag() { dragBaseline = snapshot() }

    func dragFurniture(_ id: UUID, to center: Point2D) {
        guard let i = furniture.firstIndex(where: { $0.id == id }),
              let original = dragBaseline?.furniture.first(where: { $0.id == id }) else { return }
        var item = original
        item.center = center
        // Rugs lie freely; everything else is magnetic to walls.
        furniture[i] = item.kind == .rug
            ? item : FurnitureSnap.snapped(item, to: materializedWalls())
    }

    func endFurnitureDrag() {
        guard let base = dragBaseline else { return }
        dragBaseline = nil
        if furniture != base.furniture { commit(base) }
    }

    /// One undoable change to a placed item.
    func updateFurniture(_ id: UUID, _ change: (inout PlacedFurniture) -> Void) {
        guard let i = furniture.firstIndex(where: { $0.id == id }) else { return }
        let base = snapshot()
        change(&furniture[i])
        if furniture != base.furniture { commit(base) }
    }

    func duplicateFurniture(_ id: UUID) {
        guard let f = furniture.first(where: { $0.id == id }) else { return }
        addFurniture(PlacedFurniture(
            name: f.name, kind: f.kind, center: f.center + Point2D(x: 0.25, z: 0.25),
            width: f.width, depth: f.depth, height: f.height,
            rotation: f.rotation, mirrored: f.mirrored, catalogItemID: f.catalogItemID))
    }

    func deleteFurniture(_ id: UUID) {
        let base = snapshot()
        furniture.removeAll { $0.id == id }
        if selectedFurnitureID == id { selectedFurnitureID = nil }
        commit(base)
    }

    /// Where a new wall's end lands: on a corner, on a wall, or on the grid;
    /// nearly level or plumb strokes are straightened towards `from`.
    func wallAnchor(_ p: Point2D, from: Point2D? = nil, reach: Double) -> Point2D {
        if let c = corner(near: p, within: reach), let at = corners[c]?.p, at != from { return at }
        var q = Point2D(x: (p.x / 0.05).rounded() * 0.05, z: (p.z / 0.05).rounded() * 0.05)
        if let from {
            let d = p - from
            if abs(d.x) < abs(d.z) * 0.15 { q.x = from.x } else if abs(d.z) < abs(d.x) * 0.15 { q.z = from.z }
        }
        guard let id = wall(near: q, within: reach), let w = materializedWalls().first(where: { $0.id == id }) else { return q }
        // Meet the wall where the stroke crosses it, so a straight stroke stays straight.
        if let from {
            let d = q - from, e = w.direction, cross = d.x * e.z - d.z * e.x
            if abs(cross) > 0.3 * d.length {
                let g = w.start - from
                let hit = from + d * ((g.x * e.z - g.z * e.x) / cross)
                if FloorGeometry.distance(from: hit, to: w) < 0.01, hit.distance(to: q) < reach * 1.5 { return hit }
            }
        }
        let along = min(max((q - w.start).dot(w.direction), 0), w.length)
        return w.point(atOffset: along)
    }

    /// Draw a wall. Ends on an existing wall split it there, so the pieces stay
    /// joined. Returns false when it is too short or already there.
    @discardableResult
    func addWall(from start: Point2D, to end: Point2D) -> Bool {
        guard start.distance(to: end) >= Self.minWallLength else { return false }
        let base = snapshot()
        let a = cornerForWallEnd(start), b = cornerForWallEnd(end)
        guard a != b, !edges.contains(where: { ($0.a == a && $0.b == b) || ($0.a == b && $0.b == a) }) else {
            apply(base)
            return false
        }
        let height = edges.map(\.height).max() ?? 2.5
        let edge = Edge(id: UUID(), a: a, b: b, thickness: 0.1, height: height)
        edges.append(edge)
        selectWall(edge.id)
        commit(base)
        return true
    }

    private func cornerForWallEnd(_ p: Point2D) -> UUID {
        if let c = corner(near: p, within: weld) { return c }
        let new = Corner(id: UUID(), p: p)
        let host = wall(near: p, within: weld)
        corners[new.id] = new
        if let host, let i = edges.firstIndex(where: { $0.id == host }) { split(i, at: new) }
        return new.id
    }

    /// Cut one wall in two at a corner lying on it; its doors and windows go to
    /// the piece they stand on.
    private func split(_ index: Int, at corner: Corner) {
        let old = edges[index]
        guard let a = corners[old.a]?.p else { return }
        let cut = a.distance(to: corner.p)
        let second = Edge(id: UUID(), a: corner.id, b: old.b, thickness: old.thickness, height: old.height)
        edges[index].b = corner.id
        edges.insert(second, at: index + 1)
        openings = openings.map { op in
            guard op.onWallId == old.id, op.offset > cut else { return op }
            var op = op
            op.onWallId = second.id
            op.offset -= cut
            return op
        }
    }

    func deleteWall(_ id: UUID) {
        guard let e = edges.first(where: { $0.id == id }) else { return }
        let baseline = snapshot()
        if selectedWallID == id { selectedWallID = nil }
        edges.removeAll { $0.id == id }
        openings.removeAll { $0.onWallId == id }
        for c in [e.a, e.b] where !edges.contains(where: { $0.a == c || $0.b == c }) {
            corners[c] = nil
        }
        commit(baseline)
    }

    /// Re-point every edge from `moving` onto `target` and drop the merged corner.
    private func mergeCorner(_ moving: UUID, into target: UUID) {
        guard moving != target else { return }
        for i in edges.indices {
            if edges[i].a == moving { edges[i].a = target }
            if edges[i].b == moving { edges[i].b = target }
        }
        edges.removeAll { $0.a == $0.b }
        corners[moving] = nil
    }

    // MARK: - Undo / redo

    func undo() {
        guard let s = undoStack.popLast() else { return }
        redoStack.append(snapshot())
        apply(s)
    }
    func redo() {
        guard let s = redoStack.popLast() else { return }
        undoStack.append(snapshot())
        apply(s)
    }

    private func snapshot() -> Snapshot {
        Snapshot(corners: corners, edges: edges, openings: openings, furniture: furniture)
    }
    private func commit(_ baseline: Snapshot) { undoStack.append(baseline); redoStack.removeAll() }
    private func apply(_ s: Snapshot) {
        corners = s.corners
        edges = s.edges
        openings = s.openings
        furniture = s.furniture
        // Never leave a panel open for something undo just removed.
        if selectedFurniture == nil { selectedFurnitureID = nil }
        if selectedWall == nil { selectedWallID = nil }
    }
}
