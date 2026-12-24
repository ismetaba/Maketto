import XCTest
@testable import Maketto

@MainActor
final class AddWallTests: XCTestCase {
    /// 4 x 3 m room with a door 3 m along its first wall.
    private func room() -> EditableRoom {
        let p = [Point2D(x: 0, z: 0), Point2D(x: 4, z: 0), Point2D(x: 4, z: 3), Point2D(x: 0, z: 3)]
        let walls = (0..<4).map { Wall(start: p[$0], end: p[($0 + 1) % 4], height: 2.7) }
        return EditableRoom(RoomModel(name: "Oda", walls: walls, openings: [
            Opening(type: .door, onWallId: walls[0].id, offset: 3, width: 0.8, height: 2)], source: .manual))
    }

    func testPartitionSplitsTheWallsItMeets() throws {
        let e = room()
        XCTAssertTrue(e.addWall(from: Point2D(x: 1.5, z: 0), to: Point2D(x: 1.5, z: 3)))
        let walls = e.materializedWalls()
        XCTAssertEqual(walls.count, 7)
        XCTAssertEqual(e.corners.count, 6)
        XCTAssertEqual(e.selectedWall?.height, 2.7)
        // The door stays where it is in the room.
        let door = e.openings[0], host = try XCTUnwrap(walls.first { $0.id == door.onWallId })
        XCTAssertLessThan(host.point(atOffset: door.offset).distance(to: Point2D(x: 3, z: 0)), 1e-9)
        XCTAssertEqual(host.length, 2.5, accuracy: 1e-9)
        e.undo()
        XCTAssertEqual(e.materializedWalls().count, 4)
        XCTAssertEqual(e.openings[0].offset, 3)
    }

    func testRefusesTinyAndDuplicateWalls() {
        let e = room()
        XCTAssertFalse(e.addWall(from: Point2D(x: 1, z: 1), to: Point2D(x: 1.1, z: 1)))
        XCTAssertFalse(e.addWall(from: Point2D(x: 0, z: 0), to: Point2D(x: 4, z: 0)))
        XCTAssertFalse(e.isDirty)
        XCTAssertFalse(e.canUndo)
    }

    func testStrokesStraightenAndStick() {
        let e = room()
        XCTAssertEqual(e.wallAnchor(Point2D(x: 0.1, z: 0.1), reach: 0.2), Point2D(x: 0, z: 0))
        let end = e.wallAnchor(Point2D(x: 1.62, z: 2.9), from: Point2D(x: 1.5, z: 0), reach: 0.2)
        XCTAssertLessThan(end.distance(to: Point2D(x: 1.5, z: 3)), 1e-9)
        let free = e.wallAnchor(Point2D(x: 2.02, z: 1.49), reach: 0.2)
        XCTAssertLessThan(free.distance(to: Point2D(x: 2, z: 1.5)), 1e-9)
    }

    func testPartitionKeepsFloorAndArea() throws {
        // An L-shaped room: its bounding box is much bigger than its floor.
        let e = EditableRoom(.mockLShaped)
        let area = PlanGeometry.area(of: e.flattened())
        XCTAssertEqual(area, 19, accuracy: 1e-9)
        let b = try XCTUnwrap(PlanGeometry.worldBounds(e.flattened(), includeObjects: false))
        let x = Double(b.midX) + 1
        XCTAssertTrue(e.addWall(from: Point2D(x: x, z: Double(b.minY)), to: Point2D(x: x, z: Double(b.maxY))))
        XCTAssertEqual(PlanGeometry.area(of: e.flattened()), area, accuracy: 1e-9)
        // A wall that stops in mid-room changes nothing either.
        XCTAssertTrue(e.addWall(from: Point2D(x: x, z: Double(b.midY)), to: Point2D(x: x + 0.7, z: Double(b.midY))))
        XCTAssertEqual(PlanGeometry.area(of: e.flattened()), area, accuracy: 1e-9)
        XCTAssertEqual(e.flattened().floorOutline?.count, 6)
    }

    func testOpenWallsHaveNoFloor() {
        let e = room()
        e.deleteWall(e.materializedWalls()[2].id)
        XCTAssertNil(e.flattened().floorOutline)
        // A closed corner of a half-scanned room is not the room.
        XCTAssertTrue(e.addWall(from: Point2D(x: 1, z: 0), to: Point2D(x: 0, z: 1)))
        XCTAssertNil(e.flattened().floorOutline)
    }

    func testPlanPicture() throws {
        let png = try PlanImage(title: "Oda", rooms: [.mockLShaped], furniture: []).png()
        XCTAssertGreaterThan(try XCTUnwrap(UIImage(data: png)).size.width, 900)
        try png.write(to: URL.temporaryDirectory.appending(path: "plan.png"))
        print("PLAN_PNG", URL.temporaryDirectory.appending(path: "plan.png").path())
    }
}
