import XCTest
import SwiftUI
import UIKit
@testable import Maketto

/// Where room names go on the whole-home plan, and where the plan itself is
/// fitted when controls float over it.
final class PlanLabelTests: XCTestCase {
    /// A rectangular room, optionally with a 0.9 m door centred `offset` metres
    /// along one of its walls (wall 0 runs along z = z0).
    private func rect(_ x0: Double, _ z0: Double, _ x1: Double, _ z1: Double, name: String = "Oda",
                      door: (wall: Int, offset: Double)? = nil) -> RoomModel {
        let c = [Point2D(x: x0, z: z0), Point2D(x: x1, z: z0), Point2D(x: x1, z: z1), Point2D(x: x0, z: z1)]
        let walls = (0..<4).map { Wall(start: c[$0], end: c[($0 + 1) % 4]) }
        let openings = door.map {
            [Opening(type: .door, onWallId: walls[$0.wall].id, offset: $0.offset, width: 0.9, height: 2.05)]
        } ?? []
        return RoomModel(name: name, walls: walls, openings: openings, floorOutline: c, source: .manual)
    }

    // MARK: - Labels

    func testEmptyRoomIsLabelledInTheMiddle() throws {
        let room = rect(0, 0, 4, 3)
        let spot = try XCTUnwrap(PlanGeometry.labelLayout(for: [room]).spots[room.id])
        XCTAssertEqual(spot.x, 2, accuracy: 1e-9)
        XCTAssertEqual(spot.z, 1.5, accuracy: 1e-9)
    }

    func testLabelKeepsOffFurniture() throws {
        let room = rect(0, 0, 4, 3)
        // A sofa over the middle of the room: x 1…3, z 1…2.
        let sofa = PlacedFurniture(name: "Koltuk", kind: .sofa, center: Point2D(x: 2, z: 1.5), width: 2, depth: 1)
        let layout = PlanGeometry.labelLayout(for: [room], furniture: [sofa])
        let spot = try XCTUnwrap(layout.spots[room.id])

        XCTAssertFalse(PlanGeometry.contains(sofa.footprint, spot))
        // The middle of the free strip above or below it, half a metre from
        // both the sofa and the wall.
        XCTAssertEqual(spot.x, 2, accuracy: 0.13)
        XCTAssertEqual(abs(spot.z - 1.5), 1, accuracy: 0.13)
        XCTAssertTrue(layout.isFree(around: spot, halfWidth: 0.8, halfHeight: 0.3))
    }

    func testARugDoesNotPushTheLabelAway() throws {
        let room = rect(0, 0, 4, 3)
        let rug = PlacedFurniture(name: "Halı", kind: .rug, center: Point2D(x: 2, z: 1.5), width: 3, depth: 2)
        let spot = try XCTUnwrap(PlanGeometry.labelLayout(for: [room], furniture: [rug]).spots[room.id])
        XCTAssertEqual(spot.x, 2, accuracy: 1e-9)
        XCTAssertEqual(spot.z, 1.5, accuracy: 1e-9)
    }

    func testLabelKeepsOutOfTheDoorSwing() throws {
        let plain = rect(0, 0, 3, 3)
        let middle = try XCTUnwrap(PlanGeometry.labelLayout(for: [plain]).spots[plain.id])
        XCTAssertEqual(middle.z, 1.5, accuracy: 1e-9)

        // A door in the z = 0 wall: its leaf sweeps the quarter circle of
        // radius 0.9 hinged at (1.05, 0), into the room.
        let room = rect(0, 0, 3, 3, door: (wall: 0, offset: 1.5))
        let layout = PlanGeometry.labelLayout(for: [room])
        let spot = try XCTUnwrap(layout.spots[room.id])
        XCTAssertGreaterThan(spot.z, 1.55)
        XCTAssertFalse(layout.isFree(around: Point2D(x: 1.4, z: 0.5), halfWidth: 0.05, halfHeight: 0.05))
        XCTAssertTrue(layout.isFree(around: Point2D(x: 2.5, z: 0.5), halfWidth: 0.05, halfHeight: 0.05))
    }

    func testLShapedRoomIsLabelledWhereThereIsRoom() throws {
        let room = RoomModel.mockLShaped
        let floor = try XCTUnwrap(PlanGeometry.floorPolygon(room))
        let layout = PlanGeometry.labelLayout(for: [room])
        let spot = try XCTUnwrap(layout.spots[room.id])
        XCTAssertTrue(PlanGeometry.contains(floor, spot))

        // The middle of an L sits beside its inner corner; the wide arm has
        // more room for a name.
        let middle = try XCTUnwrap(PlanGeometry.polygonCentroid(floor))
        let aspect = PlanGeometry.labelAspect
        XCTAssertGreaterThan(layout.reach(from: spot, halfWidth: aspect, halfHeight: 1),
                             layout.reach(from: middle, halfWidth: aspect, halfHeight: 1) + 0.1)
    }

    func testLabelBoxSeesWallsAndFurniture() {
        let room = rect(0, 0, 4, 3)
        let sofa = PlacedFurniture(name: "Koltuk", kind: .sofa, center: Point2D(x: 2, z: 1.5), width: 2, depth: 1)
        let layout = PlanGeometry.labelLayout(for: [room], furniture: [sofa])
        let above = Point2D(x: 2, z: 0.5)

        XCTAssertTrue(layout.isFree(around: above, halfWidth: 0.8, halfHeight: 0.3))
        XCTAssertFalse(layout.isFree(around: above, halfWidth: 0.8, halfHeight: 0.6))    // the wall and the sofa
        XCTAssertFalse(layout.isFree(around: Point2D(x: 2, z: 1.5), halfWidth: 0.1, halfHeight: 0.1))   // on the sofa
        XCTAssertFalse(layout.isFree(around: Point2D(x: 0.3, z: 0.5), halfWidth: 0.4, halfHeight: 0.2)) // across a wall
        // A wall passing through the box without an end inside it still counts.
        XCTAssertFalse(layout.isFree(around: Point2D(x: 2, z: 0.05), halfWidth: 0.2, halfHeight: 0.1))
    }

    func testLabelSitsInTheMiddleOfItsPocket() throws {
        let room = rect(0, 0, 4, 3)
        // A wardrobe along the whole left wall, 1.37 m deep: the free floor is
        // x 1.37…4, and its middle lies on no line of the search grid.
        let wardrobe = PlacedFurniture(name: "Gardırop", kind: .wardrobe,
                                       center: Point2D(x: 0.685, z: 1.5), width: 1.37, depth: 3)
        let spot = try XCTUnwrap(PlanGeometry.labelLayout(for: [room], furniture: [wardrobe]).spots[room.id])
        XCTAssertEqual(spot.x, 2.685, accuracy: 0.01)
        XCTAssertEqual(spot.z, 1.5, accuracy: 0.01)
    }

    func testAWallIsAsThickAsItIsDrawn() {
        // Walls are 0.1 m thick: 0.05 m to each side of their line.
        let layout = PlanGeometry.labelLayout(for: [rect(0, 0, 4, 3)])
        let p = Point2D(x: 2, z: 0.5)
        XCTAssertTrue(layout.isFree(around: p, halfWidth: 0.5, halfHeight: 0.44))
        XCTAssertFalse(layout.isFree(around: p, halfWidth: 0.5, halfHeight: 0.46))
    }

    func testANameMayLieOnAPieceOfFurnitureButNotAcrossItsOutline() throws {
        let room = rect(0, 0, 4, 3)
        // x 1…3, z 1…2.
        let sofa = PlacedFurniture(name: "Koltuk", kind: .sofa, center: Point2D(x: 2, z: 1.5), width: 2, depth: 1)
        let layout = PlanGeometry.labelLayout(for: [room], furniture: [sofa])
        let onSofa = Point2D(x: 2, z: 1.5)

        XCTAssertFalse(layout.isFree(around: onSofa, halfWidth: 0.5, halfHeight: 0.2))
        XCTAssertTrue(layout.isFree(around: onSofa, halfWidth: 0.5, halfHeight: 0.2, onFurniture: true))
        // Wider than the sofa, it would lie across the sofa's ends.
        XCTAssertFalse(layout.isFree(around: onSofa, halfWidth: 1.1, halfHeight: 0.2, onFurniture: true))
        // A wall is a wall either way.
        XCTAssertFalse(layout.isFree(around: Point2D(x: 0.3, z: 0.5), halfWidth: 0.4, halfHeight: 0.2,
                                     onFurniture: true))

        // The roomiest spot on the furniture is the middle of the sofa; the
        // spot on the bare floor is off it.
        let piece = try XCTUnwrap(layout.furnitureSpots[room.id])
        XCTAssertEqual(piece.x, 2, accuracy: 0.01)
        XCTAssertEqual(piece.z, 1.5, accuracy: 0.01)
        XCTAssertFalse(PlanGeometry.contains(sofa.footprint, try XCTUnwrap(layout.spots[room.id])))
        // No furniture, no such spot.
        XCTAssertNil(PlanGeometry.labelLayout(for: [room]).furnitureSpots[room.id])
    }

    func testANameWrittenUpwardsGoesWhereTheFreeRunIsLongest() throws {
        // A corridor 1.1 m wide and 4 m long. A door in its right wall is
        // hinged at z = 2.15 and its leaf sweeps z 2.15…3.05, nearly the whole
        // width — so the longest free run is above it, z 0…2.15.
        let corridor = rect(0, 0, 1.1, 4, door: (wall: 1, offset: 2.6))
        let layout = PlanGeometry.labelLayout(for: [corridor])
        let across = try XCTUnwrap(layout.spots[corridor.id])
        let upright = try XCTUnwrap(layout.uprightSpots[corridor.id])

        XCTAssertEqual(upright.x, 0.55, accuracy: 0.02)
        XCTAssertEqual(upright.z, 1.075, accuracy: 0.02)
        // A name 1.9 m long and 0.4 m wide stands clear there, but not at the
        // spot for a name written across, which lies nearer the door.
        XCTAssertTrue(layout.isFree(around: upright, halfWidth: 0.2, halfHeight: 0.95))
        XCTAssertFalse(layout.isFree(around: across, halfWidth: 0.2, halfHeight: 0.95))
    }

    func testARoomWithoutAClosedFloorHasNoSpot() {
        var room = rect(0, 0, 4, 3)
        room.walls.removeLast()
        room.floorOutline = nil
        XCTAssertNil(PlanGeometry.labelLayout(for: [room]).spots[room.id])
    }

    // MARK: - A picture for the eye

    /// Draws a made-up home at five zoom levels and saves the pictures, to
    /// look at how the names are set: a narrow corridor, a balcony, a small
    /// WC, and a bedroom whose furniture leaves no clear floor for a name.
    @MainActor
    func testLabelPictures() throws {
        let home = [
            rect(0, 0, 5, 4, name: "Salon", door: (wall: 1, offset: 3.2)),
            rect(5, 0, 6.1, 4, name: "Koridor"),
            rect(6.1, 0, 9.3, 3.2, name: "Yatak Odası", door: (wall: 3, offset: 0.6)),
            rect(6.1, 3.2, 7.9, 5.2, name: "Banyo", door: (wall: 3, offset: 1.4)),
            rect(7.9, 3.2, 9.3, 4.4, name: "WC"),
            rect(0, 4, 5, 5.2, name: "Balkon"),
        ]
        func piece(_ name: String, _ kind: FurnitureKind, _ x: Double, _ z: Double,
                   _ width: Double, _ depth: Double) -> PlacedFurniture {
            PlacedFurniture(name: name, kind: kind, center: Point2D(x: x, z: z), width: width, depth: depth)
        }
        let furniture = [
            piece("Koltuk", .sofa, 1.6, 0.6, 2.2, 0.9),
            piece("Sehpa", .coffeeTable, 1.6, 1.8, 1.0, 0.6),
            piece("TV Ünitesi", .tvUnit, 1.6, 3.7, 1.8, 0.4),
            piece("Yemek Masası", .diningTable, 3.9, 1.2, 0.9, 1.6),
            piece("Yatak", .bed, 7.7, 1.1, 1.6, 2.0),
            piece("Gardırop", .wardrobe, 8.95, 1.6, 0.6, 2.4),
            piece("Çalışma Masası", .desk, 6.85, 2.8, 1.2, 0.6),
            piece("Berjer", .armchair, 8.1, 2.7, 0.8, 0.8),
            piece("Çamaşır Makinesi", .washer, 7.5, 3.6, 0.6, 0.6),
        ]

        let zooms: [(String, CGFloat)] = [("1-out2", 1 / 1.96), ("2-out1", 1 / 1.4), ("3-fit", 1),
                                          ("4-in1", 1.4), ("5-in2", 1.96)]
        for (name, zoom) in zooms {
            let camera = PlanCamera()
            camera.zoom = zoom
            // Fitted into a phone-sized region in the middle of a larger sheet,
            // so the zoomed-in plans are not cut off.
            let view = WholeHomePlanView(rooms: home, furniture: furniture, camera: camera,
                                         fitRegion: CGRect(x: 205, y: 100, width: 390, height: 300))
                .frame(width: 800, height: 500)
                .environment(\.colorScheme, .light)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 3
            let image = try XCTUnwrap(renderer.uiImage)
            XCTAssertEqual(image.size.width, 800, accuracy: 0.5)
            let url = URL.temporaryDirectory.appending(path: "labels-\(name).png")
            try XCTUnwrap(image.pngData()).write(to: url)
            print("LABEL_PNG", url.path())
        }
    }

    // MARK: - Fitting around the controls

    func testFreeRegionLiesBetweenTheBarsAndLeftOfTheButtons() throws {
        let plan = CGRect(x: 0, y: 0, width: 402, height: 874)
        let top = CGRect(x: 0, y: 62, width: 402, height: 58)
        let chips = CGRect(x: 0, y: 788, width: 402, height: 40)
        let controls = CGRect(x: 346, y: 350, width: 44, height: 240)
        var fab = CGRect(x: 328, y: 720, width: 56, height: 56)

        let free = try XCTUnwrap(PlanChrome.freeRegion(plan: plan, top: top, bottom: chips,
                                                       trailing: [controls, fab]))
        XCTAssertEqual(free, CGRect(x: 0, y: 120, width: 328, height: 668))

        // A room card pushes the round button up; the plan must not jump for it.
        fab.origin.y -= 150
        XCTAssertEqual(PlanChrome.freeRegion(plan: plan, top: top, bottom: chips, trailing: [controls, fab]), free)

        // The answer is in the plan's own coordinates, wherever the plan sits.
        let raised = plan.offsetBy(dx: 0, dy: -62)
        XCTAssertEqual(PlanChrome.freeRegion(plan: raised, top: top, bottom: chips,
                                             trailing: [controls, fab])?.minY, 182)

        // Nothing measured yet, or no room left: the plan keeps its whole view.
        XCTAssertNil(PlanChrome.freeRegion(plan: plan, top: .zero, bottom: chips, trailing: [controls]))
        XCTAssertNil(PlanChrome.freeRegion(plan: plan, top: top, bottom: top.offsetBy(dx: 0, dy: 100),
                                           trailing: []))
    }

    func testPlanIsFittedIntoTheFreeRegion() throws {
        let home = [rect(0, 0, 8, 4)]
        let region = CGRect(x: 0, y: 120, width: 328, height: 668)
        let t = try XCTUnwrap(PlanGeometry.fit(home, in: region, padding: 20, maxScale: 120))

        XCTAssertEqual(t.scale, 36, accuracy: 1e-9)   // (328 − 2 · 20) points for 8 m
        for corner in [Point2D(x: 0, z: 0), Point2D(x: 8, z: 4)] {
            XCTAssertTrue(region.insetBy(dx: 19.99, dy: 19.99).contains(t.apply(corner)))
        }
        let middle = t.apply(Point2D(x: 4, z: 2))
        XCTAssertEqual(middle.x, region.midX, accuracy: 1e-9)
        XCTAssertEqual(middle.y, region.midY, accuracy: 1e-9)

        // Zooming keeps what is at the region's middle there, so the plan does
        // not slide under the buttons as it grows.
        let c = CGPoint(x: region.midX, y: region.midY)
        let zoomed = t.composed(about: c, zoom: 2.5, pan: .zero).apply(Point2D(x: 4, z: 2))
        XCTAssertEqual(zoomed.x, c.x, accuracy: 1e-9)
        XCTAssertEqual(zoomed.y, c.y, accuracy: 1e-9)
    }
}
