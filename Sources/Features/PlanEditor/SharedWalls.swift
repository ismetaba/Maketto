import Foundation

/// Keeps rooms that share a wall in step. Each room stores its own copy of its
/// walls, so when one room's edit moves a wall sideways, the wall standing on the
/// same line in the room next door has to move too, or the rooms overlap.
///
/// Walls are matched by POSITION, not id: a hand-split divider has the same id in
/// both rooms, but walls scanned or edited separately do not. Only sideways motion
/// carries over; a wall that merely gets longer leaves its neighbours alone.
@MainActor
enum SharedWalls {
    /// A neighbour's wall and the motion of the wall it stands on.
    struct Link { let wallID: UUID; let from: Wall; let to: Wall }

    struct Outcome {
        /// Rooms whose walls moved, by the id passed in.
        var updated: [UUID: RoomModel] = [:]
        /// Rooms left as they were: following would crush or invert them.
        var blocked: Set<UUID> = []
    }

    /// Two faces of one wall may be scanned this far apart, meters.
    private static let reach = 0.2
    private static let minOverlap = 0.1
    private static let parallel = 0.99      // |cos| — within ~8°
    static let stillness = 1e-4             // sideways motion below this is noise

    /// Carry the edit `before -> after` into `neighbours`, and on from each room
    /// that moved to the rooms beyond it. All rooms are in one common frame.
    static func follow(from before: RoomModel, to after: RoomModel,
                       neighbours: [(id: UUID, room: RoomModel)]) -> Outcome {
        var outcome = Outcome()
        var pending = neighbours
        var queue = [(before, after)]
        while !queue.isEmpty {
            let (old, new) = queue.removeFirst()
            let moves = sidewaysMoves(from: old, to: new)
            guard !moves.isEmpty else { continue }
            pending.removeAll { id, room in
                let links = links(in: room, to: moves)
                guard !links.isEmpty else { return false }
                let copy = EditableRoom(room)
                guard copy.realign(links) else {
                    outcome.blocked.insert(id)
                    return true
                }
                guard copy.isDirty else { return false }
                let moved = copy.flattened()
                outcome.updated[id] = moved
                queue.append((room, moved))
                return true
            }
        }
        return outcome
    }

    /// How far along `from`'s normal a point must go to sit `offset` off `to`'s line.
    static func correction(for p: Point2D, offset: Double, from: Wall, to: Wall) -> Double {
        let n = FloorGeometry.wallNormal(from), m = FloorGeometry.wallNormal(to)
        return (offset - (p - to.start).dot(m)) / n.dot(m)
    }

    private static func sidewaysMoves(from old: RoomModel, to new: RoomModel) -> [(from: Wall, to: Wall)] {
        old.walls.compactMap { was in
            guard let now = new.wall(was.id), was.length > minOverlap, now.length > minOverlap,
                  was.direction.dot(now.direction) > 0.5 else { return nil }
            let moved = [was.start, was.end].contains {
                abs(correction(for: $0, offset: 0, from: was, to: now)) > stillness
            }
            return moved ? (was, now) : nil
        }
    }

    /// Each wall of `room` standing on a moved wall, paired with the one it
    /// overlaps the most.
    private static func links(in room: RoomModel, to moves: [(from: Wall, to: Wall)]) -> [Link] {
        room.walls.compactMap { wall in
            var best: (link: Link, overlap: Double)?
            for (from, to) in moves {
                let dir = from.direction
                guard abs(wall.direction.dot(dir)) > parallel else { continue }
                let s = (wall.start - from.start).dot(dir), e = (wall.end - from.start).dot(dir)
                let lo = max(0, min(s, e)), hi = min(from.length, max(s, e))
                guard hi - lo >= minOverlap else { continue }
                let t = ((lo + hi) / 2 - s) / (e - s)
                let mid = wall.start + (wall.end - wall.start) * t
                guard abs((mid - from.start).dot(FloorGeometry.wallNormal(from))) <= reach else { continue }
                if best == nil || hi - lo > best!.overlap {
                    best = (Link(wallID: wall.id, from: from, to: to), hi - lo)
                }
            }
            return best?.link
        }
    }
}
