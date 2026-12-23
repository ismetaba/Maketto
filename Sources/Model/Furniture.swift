import Foundation

/// What a piece of furniture IS — drives its default size, its 2D footprint
/// shape and how the native 3D view builds it.
public enum FurnitureKind: String, Codable, Sendable, CaseIterable {
    case sofa, lSofa, armchair, coffeeTable, tvUnit, bookshelf
    case diningTable, chair, desk
    case bed, wardrobe
    case fridge, washer
    case rug, plant, lamp
    case other

    var displayName: String {
        switch self {
        case .sofa: return "Koltuk"
        case .lSofa: return "L Koltuk"
        case .armchair: return "Berjer"
        case .coffeeTable: return "Sehpa"
        case .tvUnit: return "TV Ünitesi"
        case .bookshelf: return "Kitaplık"
        case .diningTable: return "Yemek Masası"
        case .chair: return "Sandalye"
        case .desk: return "Çalışma Masası"
        case .bed: return "Yatak"
        case .wardrobe: return "Gardırop"
        case .fridge: return "Buzdolabı"
        case .washer: return "Çamaşır Makinesi"
        case .rug: return "Halı"
        case .plant: return "Bitki"
        case .lamp: return "Lambader"
        case .other: return "Diğer"
        }
    }

    var icon: String {
        switch self {
        case .sofa, .lSofa: return "sofa"
        case .armchair: return "chair.lounge"
        case .coffeeTable, .diningTable: return "table.furniture"
        case .tvUnit: return "tv"
        case .bookshelf: return "books.vertical"
        case .chair: return "chair"
        case .desk: return "desktopcomputer"
        case .bed: return "bed.double"
        case .wardrobe: return "cabinet"
        case .fridge: return "refrigerator"
        case .washer: return "washer"
        case .rug: return "square.dashed"
        case .plant: return "leaf"
        case .lamp: return "lamp.floor"
        case .other: return "shippingbox"
        }
    }

    /// Typical size in meters.
    var defaultSize: FurnitureSize {
        switch self {
        case .sofa: return .init(width: 2.20, depth: 0.95, height: 0.85)
        case .lSofa: return .init(width: 2.60, depth: 2.00, height: 0.85)
        case .armchair: return .init(width: 0.80, depth: 0.85, height: 0.90)
        case .coffeeTable: return .init(width: 1.10, depth: 0.60, height: 0.42)
        case .tvUnit: return .init(width: 1.80, depth: 0.40, height: 0.50)
        case .bookshelf: return .init(width: 0.80, depth: 0.30, height: 2.00)
        case .diningTable: return .init(width: 1.60, depth: 0.90, height: 0.75)
        case .chair: return .init(width: 0.45, depth: 0.50, height: 0.90)
        case .desk: return .init(width: 1.40, depth: 0.70, height: 0.75)
        case .bed: return .init(width: 1.60, depth: 2.00, height: 1.00)
        case .wardrobe: return .init(width: 1.80, depth: 0.60, height: 2.10)
        case .fridge: return .init(width: 0.70, depth: 0.70, height: 1.85)
        case .washer: return .init(width: 0.60, depth: 0.60, height: 0.85)
        case .rug: return .init(width: 2.00, depth: 3.00, height: 0.01)
        case .plant: return .init(width: 0.45, depth: 0.45, height: 1.20)
        case .lamp: return .init(width: 0.40, depth: 0.40, height: 1.60)
        case .other: return .init(width: 1.00, depth: 0.50, height: 0.80)
        }
    }
}

/// Width (local X) × depth (local Z) × height, meters.
public struct FurnitureSize: Codable, Hashable, Sendable {
    public var width: Double
    public var depth: Double
    public var height: Double
}

/// A piece of furniture the user placed in a room layout. Local -Z is the BACK
/// (the side that goes against a wall), +Z the front.
public struct PlacedFurniture: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public var kind: FurnitureKind
    /// Footprint center on the floor plane, meters.
    public var center: Point2D
    public var width: Double
    public var depth: Double
    public var height: Double
    /// Yaw in radians, from world +X toward +Z (same as DetectedObject).
    public var rotation: Double
    /// L sofas only: chaise on the left (-X) instead of the right.
    public var mirrored: Bool
    /// The user-made catalog item this came from (for its photo), if any.
    public var catalogItemID: UUID?

    public init(
        id: UUID = UUID(), name: String, kind: FurnitureKind = .other,
        center: Point2D, width: Double, depth: Double, height: Double = 0.8,
        rotation: Double = 0, mirrored: Bool = false, catalogItemID: UUID? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.center = center
        self.width = width
        self.depth = depth
        self.height = height
        self.rotation = rotation
        self.mirrored = mirrored
        self.catalogItemID = catalogItemID
    }
}

extension PlacedFurniture {
    /// Seat depth of an L sofa's long run / width of its chaise.
    var lSeatDepth: Double { min(0.95, depth * 0.55) }
    var lChaiseWidth: Double { min(0.95, width * 0.5) }

    func toWorld(_ lx: Double, _ lz: Double) -> Point2D {
        let c = cos(rotation), s = sin(rotation)
        return Point2D(x: center.x + lx * c - lz * s, z: center.z + lx * s + lz * c)
    }

    /// Real footprint outline (6 corners for an L sofa, else 4), world meters.
    var footprint: [Point2D] {
        let hw = width / 2, hd = depth / 2
        var local: [(Double, Double)]
        if kind == .lSofa {
            local = [(-hw, -hd), (hw, -hd), (hw, hd), (hw - lChaiseWidth, hd),
                     (hw - lChaiseWidth, -hd + lSeatDepth), (-hw, -hd + lSeatDepth)]
            if mirrored { local = local.map { (-$0.0, $0.1) } }
        } else {
            local = [(-hw, -hd), (hw, -hd), (hw, hd), (-hw, hd)]
        }
        return local.map { toWorld($0.0, $0.1) }
    }

    /// "260 × 200 × 85 cm"
    var sizeText: String {
        [width, depth, height].map { String(Int(($0 * 100).rounded())) }
            .joined(separator: " × ") + " cm"
    }

    func transformed(by pose: Pose2D) -> PlacedFurniture {
        var f = self
        f.center = pose.apply(to: center)
        f.rotation += pose.rotation
        return f
    }
}

/// Magnetic placement: pulls a side of the furniture flush against a wall.
enum FurnitureSnap {
    static let reach = 0.15                  // m between the side and the wall face
    static let angleReach = 12 * Double.pi / 180

    /// Snaps against up to two walls (so furniture settles into corners).
    static func snapped(_ item: PlacedFurniture, to walls: [Wall]) -> PlacedFurniture {
        var out = item
        var used: Point2D?
        for _ in 0..<2 {
            guard let (next, normal) = snapOnce(out, walls: walls, excluding: used) else { break }
            out = next
            used = normal
        }
        return out
    }

    private static func snapOnce(_ item: PlacedFurniture, walls: [Wall],
                                 excluding used: Point2D?) -> (PlacedFurniture, Point2D)? {
        var best: (item: PlacedFurniture, normal: Point2D, gap: Double)?
        for wall in walls where wall.length > 0.05 {
            // Normal pointing from the wall toward the furniture.
            var n = FloorGeometry.wallNormal(wall)
            let rel = item.center - wall.start
            if rel.dot(n) < 0 { n = n * -1 }
            if let used, abs(used.dot(n)) > 0.5 { continue }

            // The centre must sit alongside the wall, not past its ends.
            let along = rel.dot(wall.direction)
            guard along > -0.05, along < wall.length + 0.05 else { continue }

            // Smallest turn that makes a side parallel to the wall.
            let wallAngle = atan2(wall.direction.z, wall.direction.x)
            let quarter = Double.pi / 2
            let k = ((item.rotation - wallAngle) / quarter).rounded()
            let turn = wallAngle + k * quarter - item.rotation
            guard abs(turn) <= (used == nil ? angleReach : 1e-6) else { continue }

            let half = Int(k) % 2 == 0 ? item.depth / 2 : item.width / 2
            let gap = rel.dot(n) - half - wall.thickness / 2
            guard abs(gap) <= reach, best == nil || abs(gap) < abs(best!.gap) else { continue }

            var moved = item
            moved.rotation += turn
            moved.center = item.center - n * gap
            best = (moved, n, gap)
        }
        return best.map { ($0.item, $0.normal) }
    }
}
