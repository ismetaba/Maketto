import XCTest
@testable import Maketto

@MainActor
final class EditorTests: XCTestCase {
    private func lengths(_ r: EditableRoom) -> [Double] { r.materializedWalls().map(\.length) }

    private func assertLengths(_ r: EditableRoom, _ expected: [Double], line: UInt = #line) {
        XCTAssertEqual(r.materializedWalls().count, expected.count, line: line)
        for (a, b) in zip(lengths(r), expected) { XCTAssertEqual(a, b, accuracy: 1e-9, line: line) }
    }

    // F3: typing a length keeps the neighbours joined and square.
    func testSetWallLengthKeepsRectangle() {
        let r = EditableRoom(.mock)
        let top = r.materializedWalls()[0].id
        XCTAssertTrue(r.setWallLength(top, to: 5))
        assertLengths(r, [5, 3, 5, 3])
        XCTAssertEqual(PlanGeometry.area(of: r.flattened()), 15, accuracy: 1e-9)
        r.undo()
        assertLengths(r, [4, 3, 4, 3])
        r.redo()
        assertLengths(r, [5, 3, 5, 3])
    }

    func testSetWallLengthOnLShape() {
        let r = EditableRoom(.mockLShaped)
        XCTAssertTrue(r.setWallLength(r.materializedWalls()[0].id, to: 6))
        assertLengths(r, [6, 5, 4, 3, 2, 2])
    }

    func testBadLengthsAreRejectedUnchanged() {
        let r = EditableRoom(.mockLShaped)
        let before = r.materializedWalls()
        for bad in [0, -1, 0.1, 51, .nan] { XCTAssertFalse(r.setWallLength(before[0].id, to: bad)) }
        // 1 m top wall would push the right side through the inner corner.
        XCTAssertFalse(r.setWallLength(before[0].id, to: 1))
        XCTAssertEqual(r.materializedWalls(), before)
        XCTAssertFalse(r.isDirty)
        XCTAssertFalse(r.canUndo)
    }

    func testDragWallSlidesSidewaysOnly() {
        let r = EditableRoom(.mock)
        let right = r.materializedWalls()[1].id
        r.beginWallDrag()
        r.dragWall(right, by: Point2D(x: 0.4, z: 2))
        r.endWallDrag(right, by: Point2D(x: 0.52, z: 2))      // snaps to 5 cm
        assertLengths(r, [4.5, 3, 4.5, 3])
        r.undo()
        XCTAssertFalse(r.isDirty)
    }

    func testDraggingWallThroughRoomIsReverted() {
        let r = EditableRoom(.mock)
        let right = r.materializedWalls()[1].id
        r.beginWallDrag()
        r.endWallDrag(right, by: Point2D(x: -6, z: 0))
        assertLengths(r, [4, 3, 4, 3])
        XCTAssertFalse(r.canUndo)
    }

    func testOpeningsStayPutWhenTheirWallMoves() {
        // Window is on wall BC (x = 5, z 0→5) centred at z = 2.5; move its start corner.
        let r = EditableRoom(.mockLShaped)
        let top = r.materializedWalls()[0].id
        r.beginWallDrag()
        r.endWallDrag(top, by: Point2D(x: 0, z: -1))
        let window = r.openings.first { $0.type == .window }!
        let wall = r.materializedWalls().first { $0.id == window.onWallId }!
        XCTAssertEqual(wall.length, 6, accuracy: 1e-9)
        XCTAssertEqual(wall.point(atOffset: window.offset).z, 2.5, accuracy: 1e-9)
    }

    func testCornerSnapsLevelWithNeighbours() {
        let r = EditableRoom(.mock)
        let id = r.corner(near: Point2D(x: 4, z: 3), within: 0.1)!
        r.beginCornerDrag()
        r.dragCorner(id, to: Point2D(x: 4.06, z: 2.95))
        r.endCornerDrag(id)
        XCTAssertEqual(r.cornerPosition(id), Point2D(x: 4, z: 3))
    }

    // F4: to-scale footprint, rotation, magnetic placement.
    private func sofa(_ kind: FurnitureKind = .lSofa, at c: Point2D, _ w: Double = 2.6, _ d: Double = 2) -> PlacedFurniture {
        PlacedFurniture(name: "Koltuk", kind: kind, center: c, width: w, depth: d)
    }

    func testLSofaFootprintIsToScale() {
        var f = sofa(at: Point2D(x: 1, z: 1))
        var b = PlanGeometry.bounds(of: f.footprint)!
        XCTAssertEqual(b.width, 2.6, accuracy: 1e-9)
        XCTAssertEqual(b.height, 2.0, accuracy: 1e-9)
        XCTAssertEqual(f.footprint.count, 6)
        f.rotation = .pi / 2
        b = PlanGeometry.bounds(of: f.footprint)!
        XCTAssertEqual(b.width, 2.0, accuracy: 1e-9)
        XCTAssertEqual(b.height, 2.6, accuracy: 1e-9)
    }

    func testFurnitureSnapsIntoCorner() {
        let r = EditableRoom(.mock)      // walls 10 cm thick
        r.addFurniture(sofa(.sofa, at: Point2D(x: 2, z: 1.5), 2, 0.9))
        let id = r.furniture[0].id
        r.updateFurniture(id) { $0.rotation = 0.1 }
        r.beginFurnitureDrag()
        r.dragFurniture(id, to: Point2D(x: 1.1, z: 0.58))
        r.endFurnitureDrag()
        let f = r.furniture[0]
        XCTAssertEqual(f.rotation, 0, accuracy: 1e-9)
        XCTAssertEqual(f.center.x, 1.05, accuracy: 1e-9)     // 1.0 half width + 0.05 wall
        XCTAssertEqual(f.center.z, 0.50, accuracy: 1e-9)     // 0.45 half depth + 0.05 wall
        XCTAssertTrue(PlanGeometry.outsideRoom([f], r.flattened()).isEmpty)
    }

    func testOutsideRoomIsFlagged() {
        let f = sofa(at: Point2D(x: 3.5, z: 1.5))
        XCTAssertEqual(PlanGeometry.outsideRoom([f], .mock), [f.id])
    }

    func testFurnitureUndoClearsSelection() {
        let r = EditableRoom(.mock)
        r.addFurniture(sofa(at: Point2D(x: 2, z: 1.5)))
        XCTAssertNotNil(r.selectedFurniture)
        XCTAssertTrue(r.isDirty)
        r.undo()
        XCTAssertNil(r.selectedFurnitureID)
        XCTAssertFalse(r.isDirty)
    }

    func testCentimeterParsing() {
        XCTAssertEqual(MeasurementFormat.parseCentimeters(" 72,5 ")!, 0.725, accuracy: 1e-9)
        XCTAssertNil(MeasurementFormat.parseCentimeters("abc"))
        XCTAssertNil(MeasurementFormat.parseCentimeters("-5"))
        XCTAssertEqual(MeasurementFormat.centimeterField(2.6), "260")
        XCTAssertEqual(MeasurementFormat.centimeterField(0.725), "72,5")
    }
}
