import XCTest
import SceneKit
@testable import Maketto

@MainActor
final class SceneTests: XCTestCase {
    func testWallSolidsCutDoorAndWindow() {
        let wall = Wall(start: .init(x: 0, z: 0), end: .init(x: 4, z: 0), thickness: 0.1, height: 2.5)
        let door = Opening(type: .door, onWallId: wall.id, offset: 1, width: 0.9, height: 2.0)
        let window = Opening(type: .window, onWallId: wall.id, offset: 3, width: 1, height: 1.2, sillHeight: 0.9)
        let boxes = WallSolids.boxes(for: wall, openings: [door, window])
        let area = boxes.reduce(0) { $0 + ($1.x1 - $1.x0) * ($1.y1 - $1.y0) }
        XCTAssertEqual(area, 4 * 2.5 - 0.9 * 2.0 - 1 * 1.2, accuracy: 1e-9)
        XCTAssertFalse(boxes.contains { $0.x0 < 1 && $0.x1 > 1 && $0.y0 < 1 })
    }

    /// World bounds of every vertex under a node.
    private func bounds(_ node: SCNNode, in root: SCNNode) -> (min: SIMD3<Float>, max: SIMD3<Float>) {
        var lo = SIMD3<Float>(repeating: .infinity), hi = -lo
        node.enumerateHierarchy { n, _ in
            guard let g = n.geometry else { return }
            let (a, b) = g.boundingBox
            for x in [a.x, b.x] { for y in [a.y, b.y] { for z in [a.z, b.z] {
                let p = SIMD3<Float>(n.convertPosition(SCNVector3(x, y, z), to: root))
                lo = simd_min(lo, p); hi = simd_max(hi, p)
            } } }
        }
        return (lo, hi)
    }

    // F6: the 3D model has exactly the plan's measurements.
    func testFurnitureIn3DMatches2D() {
        for kind in FurnitureKind.allCases {
            for turn in [0, Double.pi / 2] {
                let s = kind.defaultSize
                let f = PlacedFurniture(name: "x", kind: kind, center: .init(x: 1.5, z: -2),
                                        width: s.width, depth: s.depth, height: s.height, rotation: turn)
                let root = SCNNode()
                let node = SceneBuilder.furnitureNode(f)
                root.addChildNode(node)
                let b = bounds(node, in: root), plan = PlanGeometry.bounds(of: f.footprint)!
                XCTAssertEqual(b.min.x, Float(plan.minX), accuracy: 0.003, "\(kind)")
                XCTAssertEqual(b.max.x, Float(plan.maxX), accuracy: 0.003, "\(kind)")
                XCTAssertEqual(b.min.z, Float(plan.minY), accuracy: 0.003, "\(kind)")
                XCTAssertEqual(b.max.z, Float(plan.maxY), accuracy: 0.003, "\(kind)")
                XCTAssertEqual(b.max.y, Float(s.height), accuracy: 0.003, "\(kind)")
                XCTAssertEqual(b.min.y, 0, accuracy: 0.003, "\(kind)")
            }
        }
    }

    /// The chaise must land on the same side in 2D and 3D, turned or not.
    func testLSofaChaiseSideMatches2D() {
        for mirrored in [false, true] {
            let f = PlacedFurniture(name: "L", kind: .lSofa, center: .init(x: 0, z: 0), width: 2.6, depth: 2,
                                    height: 0.85, rotation: 0.7, mirrored: mirrored)
            let root = SCNNode(), node = SceneBuilder.furnitureNode(f)
            root.addChildNode(node)
            for part in node.childNodes {
                let p = part.worldPosition
                XCTAssertTrue(PlanGeometry.contains(f.footprint, Point2D(x: Double(p.x), z: Double(p.z))))
            }
        }
    }

    func testWallsIn3DMatchPlan() {
        let built = SceneBuilder.build(SceneContent(rooms: [.mockLShaped], furniture: []))
        XCTAssertEqual(built.walls.count, 6)
        for wall in built.walls {
            // Half a thickness of overrun at each end closes the corners.
            let b = bounds(wall.node, in: built.scene.rootNode)
            XCTAssertEqual(b.max.y, 2.5, accuracy: 0.001)
            let n = wall.outward
            XCTAssertNotNil(n)
            XCTAssertFalse(PlanGeometry.contains(RoomModel.mockLShaped.floorOutline!, wall.mid + n! * 0.3))
        }
    }

    func testInteriorCameraStandsInsideTheRoom() {
        for room in [RoomModel.mock, .mockLShaped] {
            let p = SceneCamera.interior(of: room)!.position
            XCTAssertTrue(PlanGeometry.contains(room.floorOutline!, Point2D(x: Double(p.x), z: Double(p.z))))
        }
    }

    func testInteriorCameraSeesTheSofaInAnLShapedRoom() {
        let sofa = PlacedFurniture(name: "L", kind: .lSofa, center: .init(x: 3.6, z: 3.9), width: 2.6, depth: 2)
        let room = RoomModel.mockLShaped
        let p = SceneCamera.interior(of: room, furniture: [sofa])!.position
        let eye = Point2D(x: Double(p.x), z: Double(p.z))
        XCTAssertFalse(PlanGeometry.contains(sofa.footprint, eye))
        for i in 1..<20 {
            let q = eye + (sofa.center - eye) * (Double(i) / 20)
            XCTAssertTrue(PlanGeometry.contains(room.floorOutline!, q))
        }
    }
}
