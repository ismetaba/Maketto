import SceneKit
import UIKit

/// Everything the 3D view shows: one room or a whole home, in one shared frame.
struct SceneContent: Equatable, Sendable {
    var rooms: [RoomModel]
    var furniture: [PlacedFurniture]
}

/// Builds a SceneKit model straight from the plan's own numbers, so 2D and 3D
/// can never disagree. World meters map 1:1: plan (x, z) → scene (x, y-up, z).
enum SceneBuilder {
    static let furniturePrefix = "furniture-"

    /// A wall that turns see-through while the camera is behind it.
    struct FadingWall {
        let node: SCNNode
        let mid: Point2D
        /// Unit normal away from the interior; nil for walls between two rooms.
        let outward: Point2D?
    }

    struct Built {
        let scene: SCNScene
        let walls: [FadingWall]
        let center: SCNVector3
        /// Radius of a sphere that holds the whole model.
        let radius: Double
    }

    static func build(_ content: SceneContent) -> Built {
        let scene = SCNScene()
        let root = scene.rootNode
        let walls = PlanGeometry.deduped(content.rooms.flatMap(\.walls))
        let openings = PlanGeometry.deduped(content.rooms.flatMap(\.openings))
        let floors = content.rooms.compactMap(floorPolygon)

        for poly in floors { root.addChildNode(floorNode(poly)) }

        var fading: [FadingWall] = []
        for wall in walls {
            let node = wallNode(wall, openings: openings)
            root.addChildNode(node)
            fading.append(FadingWall(node: node, mid: wall.start.midpoint(to: wall.end),
                                     outward: outwardNormal(of: wall, floors: floors)))
        }
        for item in content.furniture { root.addChildNode(furnitureNode(item)) }
        addLights(to: root)

        let b = PlanGeometry.worldBounds(content.rooms) ?? .init(x: 0, y: 0, width: 1, height: 1)
        let h = walls.map(\.height).max() ?? 2.4
        let radius = (Double(b.width * b.width + b.height * b.height) + h * h).squareRoot() / 2
        return Built(scene: scene, walls: fading,
                     center: SCNVector3(Float(b.midX), Float(h / 2), Float(b.midY)),
                     radius: max(radius, 1))
    }

    /// Hide outer walls standing between the camera and the room.
    static func fade(_ walls: [FadingWall], camera: SIMD3<Float>) {
        for wall in walls {
            guard let n = wall.outward else { continue }
            let toCamera = Point2D(x: Double(camera.x), z: Double(camera.z)) - wall.mid
            let target: CGFloat = toCamera.dot(n) > 0 ? 0.1 : 1
            if abs(wall.node.opacity - target) > 0.01 { wall.node.opacity = target }
        }
    }

    // MARK: - Shell

    private static func floorPolygon(_ room: RoomModel) -> [Point2D]? {
        if let poly = PlanGeometry.floorPolygon(room) { return poly }
        // Walls that never closed still deserve a floor to stand on.
        guard let b = PlanGeometry.worldBounds(room, includeObjects: false) else { return nil }
        return [(b.minX, b.minY), (b.maxX, b.minY), (b.maxX, b.maxY), (b.minX, b.maxY)]
            .map { Point2D(x: Double($0.0), z: Double($0.1)) }
    }

    private static func floorNode(_ poly: [Point2D]) -> SCNNode {
        let path = UIBezierPath()
        for (i, p) in poly.enumerated() {
            let q = CGPoint(x: p.x, y: p.z)
            if i == 0 { path.move(to: q) } else { path.addLine(to: q) }
        }
        path.close()
        let shape = SCNShape(path: path, extrusionDepth: 0.06)
        shape.materials = [material(0xD9C3A0)]
        let node = SCNNode(geometry: shape)
        node.eulerAngles.x = .pi / 2          // path (x, y) → floor (x, z)
        node.position.y = -0.03               // top face at y = 0
        return node
    }

    /// Only for eye-level stills; the dollhouse view stays open on top.
    static func addCeilings(to root: SCNNode, _ rooms: [RoomModel]) {
        for room in rooms {
            guard let poly = floorPolygon(room), let h = room.walls.map(\.height).max() else { continue }
            let node = floorNode(poly)
            node.geometry?.materials = [material(0xFBF9F4)]
            node.position.y = Float(h) + 0.03
            node.castsShadow = false
            root.addChildNode(node)
        }
    }

    private static func wallNode(_ wall: Wall, openings: [Opening]) -> SCNNode {
        let node = SCNNode()
        node.position = SCNVector3(Float(wall.start.x), 0, Float(wall.start.z))
        node.eulerAngles.y = Float(-atan2(wall.direction.z, wall.direction.x))
        let t = max(wall.thickness, 0.04)
        let paint = material(0xF4EFE6)
        for b in WallSolids.boxes(for: wall, openings: openings) {
            // Run past the ends by half a thickness so corners close (as in 2D).
            let x0 = b.x0 <= 0 ? -t / 2 : b.x0
            let x1 = b.x1 >= wall.length ? wall.length + t / 2 : b.x1
            box(node, x: (x0 + x1) / 2, y: b.y0, z: 0, w: x1 - x0, h: b.y1 - b.y0, d: t, paint)
        }
        let glass = material(0xBFD9DF)
        glass.transparency = 0.35
        for op in openings where op.onWallId == wall.id && op.type == .window {
            box(node, x: op.offset, y: op.sillHeight ?? 0, z: 0,
                w: min(op.width, wall.length), h: op.height, d: 0.02, glass)
        }
        return node
    }

    private static func outwardNormal(of wall: Wall, floors: [[Point2D]]) -> Point2D? {
        let n = FloorGeometry.wallNormal(wall)
        let mid = wall.start.midpoint(to: wall.end)
        let reach = wall.thickness + 0.1
        let plus = floors.contains { PlanGeometry.contains($0, mid + n * reach) }
        let minus = floors.contains { PlanGeometry.contains($0, mid - n * reach) }
        if plus == minus { return nil }
        return plus ? n * -1 : n
    }

    private static func addLights(to root: SCNNode) {
        let ambient = SCNNode()
        ambient.light = SCNLight()
        ambient.light?.type = .ambient
        ambient.light?.intensity = 550
        ambient.light?.color = UIColor(red: 1, green: 0.97, blue: 0.93, alpha: 1)
        root.addChildNode(ambient)

        let sun = SCNNode()
        let light = SCNLight()
        light.type = .directional
        light.intensity = 700
        light.castsShadow = true
        light.shadowMode = .deferred
        light.shadowRadius = 6
        light.shadowSampleCount = 16
        light.shadowColor = UIColor(white: 0, alpha: 0.28)
        light.automaticallyAdjustsShadowProjection = true
        sun.light = light
        sun.eulerAngles = SCNVector3(-Float.pi / 2.9, Float.pi / 5, 0)
        root.addChildNode(sun)
    }

    // MARK: - Furniture

    /// Built inside exactly width × height × depth, so what fits here fits there.
    static func furnitureNode(_ f: PlacedFurniture) -> SCNNode {
        let node = SCNNode()
        node.name = furniturePrefix + f.id.uuidString
        node.position = SCNVector3(Float(f.center.x), 0, Float(f.center.z))
        node.eulerAngles.y = Float(-f.rotation)
        let w = f.width, d = f.depth, h = f.height

        switch f.kind {
        case .sofa, .armchair:
            let fabric = material(f.kind == .sofa ? 0x8C9A84 : 0xB5734E)
            let arm = min(0.18, w * 0.18), back = min(0.22, d * 0.3)
            box(node, x: 0, y: 0, z: 0, w: w, h: h * 0.48, d: d, fabric)
            box(node, x: 0, y: h * 0.48, z: -d / 2 + back / 2, w: w, h: h * 0.52, d: back, fabric)
            for s in [-1.0, 1] {
                box(node, x: s * (w / 2 - arm / 2), y: h * 0.48, z: back / 2,
                    w: arm, h: h * 0.2, d: d - back, fabric)
            }

        case .lSofa:
            let fabric = material(0x8C9A84)
            let side: Double = f.mirrored ? -1 : 1
            let seat = f.lSeatDepth, chaise = f.lChaiseWidth, back = min(0.22, seat * 0.3)
            box(node, x: 0, y: 0, z: -d / 2 + seat / 2, w: w, h: h * 0.48, d: seat, fabric)
            box(node, x: side * (w / 2 - chaise / 2), y: 0, z: seat / 2,
                w: chaise, h: h * 0.48, d: d - seat, fabric)
            box(node, x: 0, y: h * 0.48, z: -d / 2 + back / 2, w: w, h: h * 0.52, d: back, fabric)
            box(node, x: side * (w / 2 - back / 2), y: h * 0.48, z: back / 2,
                w: back, h: h * 0.3, d: d - back, fabric)

        case .coffeeTable, .diningTable, .desk:
            let wood = material(0xA9794F)
            let top = min(0.05, h * 0.2), leg = min(0.07, w * 0.1)
            box(node, x: 0, y: h - top, z: 0, w: w, h: top, d: d, wood)
            legs(node, w: w, d: d, h: h - top, leg: leg, wood)

        case .chair:
            let wood = material(0x9A6B45)
            let leg = min(0.04, w * 0.1), seat = h * 0.5
            box(node, x: 0, y: seat - 0.04, z: 0, w: w, h: 0.04, d: d, wood)
            box(node, x: 0, y: seat, z: -d / 2 + 0.02, w: w, h: h - seat, d: 0.04, wood)
            legs(node, w: w, d: d, h: seat - 0.04, leg: leg, wood)

        case .bed:
            let wood = material(0xA9794F), linen = material(0xF7F2EA)
            box(node, x: 0, y: 0, z: 0, w: w, h: h * 0.28, d: d, wood)
            box(node, x: 0, y: h * 0.28, z: 0.03, w: w * 0.96, h: h * 0.24, d: d - 0.1, linen)
            box(node, x: 0, y: 0, z: -d / 2 + 0.03, w: w, h: h, d: 0.06, wood)
            let count = w > 1.2 ? 2.0 : 1.0
            for i in 0..<Int(count) {
                box(node, x: (Double(i) - (count - 1) / 2) * w * 0.46, y: h * 0.52, z: -d / 2 + 0.32,
                    w: w * (count > 1 ? 0.4 : 0.6), h: h * 0.1, d: 0.36, material(0xE3D8C4))
            }

        case .wardrobe, .fridge, .washer, .tvUnit, .other:
            let body: Int, line: Int
            switch f.kind {
            case .wardrobe: (body, line) = (0xC9B08C, 0x8D7450)
            case .fridge, .washer: (body, line) = (0xE4E6E6, 0x9BA0A0)
            case .tvUnit: (body, line) = (0x6B5139, 0x46341F)
            default: (body, line) = (0xC4B49B, 0x94836A)
            }
            let groove = 0.012
            box(node, x: 0, y: 0, z: -groove / 2, w: w, h: h, d: d - groove, material(body))
            // Front panels over a dark sheet: the joints show which side opens.
            let doors = f.kind == .wardrobe || f.kind == .tvUnit ? max(2, Int((w / 0.6).rounded())) : 1
            let panel = w / Double(doors)
            box(node, x: 0, y: h * 0.01, z: d / 2 - groove * 0.75, w: w * 0.99, h: h * 0.98,
                d: groove / 2, material(line))
            for i in 0..<doors {
                box(node, x: -w / 2 + panel * (Double(i) + 0.5), y: h * 0.02, z: d / 2 - groove / 4,
                    w: panel - 0.02, h: h * 0.96, d: groove / 2, material(body))
            }

        case .bookshelf:
            let wood = material(0x8D6A46), t = 0.025
            for s in [-1.0, 1] { box(node, x: s * (w / 2 - t / 2), y: 0, z: 0, w: t, h: h, d: d, wood) }
            box(node, x: 0, y: 0, z: -d / 2 + t / 2, w: w, h: h, d: t, wood)
            let shelves = max(2, Int((h / 0.38).rounded()))
            for i in 0...shelves {
                box(node, x: 0, y: (h - t) * Double(i) / Double(shelves), z: 0, w: w, h: t, d: d, wood)
            }

        case .rug:
            box(node, x: 0, y: 0, z: 0, w: w, h: max(h, 0.005), d: d, material(0xB98F76))
            box(node, x: 0, y: max(h, 0.005), z: 0, w: w - 0.2, h: 0.001, d: d - 0.2, material(0xE4D3BE))

        case .plant:
            let r = min(w, d) / 2
            round(node, SCNCone(topRadius: r * 0.7, bottomRadius: r * 0.5, height: h * 0.3),
                  y: h * 0.15, material(0xB5734E))
            let leaves = SCNSphere(radius: 1)
            leaves.materials = [material(0x5E7E61)]
            let crown = SCNNode(geometry: leaves)
            crown.scale = SCNVector3(Float(w / 2), Float(h * 0.375), Float(d / 2))
            crown.position.y = Float(h * 0.625)
            node.addChildNode(crown)

        case .lamp:
            let metal = material(0xB8954C), r = min(w, d) / 2
            round(node, SCNCylinder(radius: r * 0.7, height: 0.03), y: 0.015, metal)
            round(node, SCNCylinder(radius: 0.015, height: h * 0.8), y: h * 0.4, metal)
            round(node, SCNCone(topRadius: r * 0.65, bottomRadius: r, height: h * 0.22),
                  y: h * 0.89, material(0xF7EBD0))
        }
        return node
    }

    private static func legs(_ node: SCNNode, w: Double, d: Double, h: Double, leg: Double,
                             _ m: SCNMaterial) {
        for sx in [-1.0, 1] {
            for sz in [-1.0, 1] {
                box(node, x: sx * (w - leg) / 2, y: 0, z: sz * (d - leg) / 2, w: leg, h: h, d: leg, m)
            }
        }
    }

    /// Box resting on height `y`, centred on (x, z) in the parent's frame.
    private static func box(_ parent: SCNNode, x: Double, y: Double, z: Double,
                            w: Double, h: Double, d: Double, _ m: SCNMaterial) {
        let g = SCNBox(width: w, height: h, length: d, chamferRadius: 0)
        g.materials = [m]
        let n = SCNNode(geometry: g)
        n.position = SCNVector3(Float(x), Float(y + h / 2), Float(z))
        parent.addChildNode(n)
    }

    private static func round(_ parent: SCNNode, _ g: SCNGeometry, y: Double, _ m: SCNMaterial) {
        g.materials = [m]
        let n = SCNNode(geometry: g)
        n.position.y = Float(y)
        parent.addChildNode(n)
    }

    private static func material(_ hex: Int) -> SCNMaterial {
        let m = SCNMaterial()
        m.lightingModel = .lambert
        m.diffuse.contents = UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255,
                                     green: CGFloat((hex >> 8) & 0xFF) / 255,
                                     blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        return m
    }
}
