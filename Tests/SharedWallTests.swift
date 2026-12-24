import XCTest
import SwiftData
@testable import Maketto

@MainActor
final class SharedWallTests: XCTestCase {
    private var container: ModelContainer!
    private var store: RoomStore!

    override func setUp() async throws {
        let schema = Schema(versionedSchema: SchemaV2.self)
        container = try ModelContainer(for: schema, configurations: [
            ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        store = RoomStore(modelContext: container.mainContext)
    }

    private func rect(_ x0: Double, _ z0: Double, _ x1: Double, _ z1: Double, name: String = "") -> RoomModel {
        let c = [Point2D(x: x0, z: z0), Point2D(x: x1, z: z0), Point2D(x: x1, z: z1), Point2D(x: x0, z: z1)]
        return RoomModel(name: name, walls: (0..<4).map { Wall(start: c[$0], end: c[($0 + 1) % 4]) },
                         floorOutline: c, source: .manual)
    }

    private func save(_ rooms: [RoomModel]) throws -> [UUID] {
        let home = try XCTUnwrap(store.saveScannedHome(rooms, homeName: "Ev"))
        return try XCTUnwrap(store.homeModel(for: home)).orderedRooms.map(\.id)
    }

    private func layout(_ id: UUID) throws -> VersionSnapshot { try XCTUnwrap(store.layout(for: id)) }

    private func edit(_ id: UUID, _ change: (EditableRoom) -> Void) throws {
        let l = try layout(id)
        let e = EditableRoom(l.room, furniture: l.furniture)
        change(e)
        XCTAssertTrue(e.isDirty)
        XCTAssertTrue(store.saveEditedRoom(id: id, editedDisplayRoom: e.flattened(), furniture: e.furniture))
    }

    private func slide(_ e: EditableRoom, wall: Int, by d: Point2D) {
        let id = e.materializedWalls()[wall].id
        e.beginWallDrag()
        e.endWallDrag(id, by: d)
    }

    private func bounds(_ id: UUID) throws -> CGRect {
        try XCTUnwrap(PlanGeometry.worldBounds(try layout(id).room, includeObjects: false))
    }

    // The reported case: a longer Salon used to run into Yatak Odası.
    func testLongerRoomPushesTheSharedWallNextDoor() throws {
        let home = try XCTUnwrap(store.addSampleHome())
        let ids = try XCTUnwrap(store.homeModel(for: home)).orderedRooms.map(\.id)
        try edit(ids[0]) { XCTAssertTrue($0.setWallLength($0.materializedWalls()[0].id, to: 5.5)) }

        let bedroom = try layout(ids[1]).room
        XCTAssertEqual(try bounds(ids[1]).minX, 5.5, accuracy: 1e-9)
        XCTAssertEqual(try bounds(ids[1]).maxX, 9, accuracy: 1e-9)
        XCTAssertEqual(PlanGeometry.area(of: bedroom), 10.5, accuracy: 1e-9)
        // The door stays where it was along the shared wall; the window keeps its spot.
        let door = try XCTUnwrap(bedroom.openings.first { $0.type == .door })
        XCTAssertEqual(try XCTUnwrap(bedroom.wall(door.onWallId)).point(atOffset: door.offset).z, 2.2, accuracy: 1e-9)

        XCTAssertEqual(store.currentVersionBadge(for: ids[1]), "v2")
        XCTAssertEqual(store.neighbourNotice?.updated, ["Yatak Odası"])
        XCTAssertEqual(store.neighbourNotice?.roomID, ids[0])
    }

    func testSwitchingVersionsBringsTheNeighbourAlongWithoutPilingUp() throws {
        let ids = try save([rect(0, 0, 5, 3, name: "A"), rect(5, 0, 9, 3, name: "B")])
        try edit(ids[0]) { slide($0, wall: 1, by: .init(x: 0.5, z: 0)) }
        let versions = store.versions(for: ids[0])
        for _ in 0..<2 {
            XCTAssertTrue(store.activateVersion(roomID: ids[0], versionID: versions[1].id))
            XCTAssertEqual(store.currentVersionBadge(for: ids[1]), "v1")
            XCTAssertEqual(try bounds(ids[1]).minX, 5, accuracy: 1e-9)
            XCTAssertTrue(store.activateVersion(roomID: ids[0], versionID: versions[0].id))
            XCTAssertEqual(store.currentVersionBadge(for: ids[1]), "v2")
            XCTAssertEqual(try bounds(ids[1]).minX, 5.5, accuracy: 1e-9)
        }
        XCTAssertEqual(store.versions(for: ids[1]).count, 2)
        // Deleting the current version falls back, and the neighbour follows.
        XCTAssertTrue(store.deleteVersion(roomID: ids[0], versionID: versions[0].id))
        XCTAssertEqual(try bounds(ids[0]).maxX, 5, accuracy: 1e-9)
        XCTAssertEqual(try bounds(ids[1]).minX, 5, accuracy: 1e-9)
    }

    func testNeighbourKeepsFurnitureAddedMeanwhile() throws {
        let ids = try save([rect(0, 0, 5, 3), rect(5, 0, 9, 3)])
        try edit(ids[0]) { slide($0, wall: 1, by: .init(x: 0.5, z: 0)) }
        try edit(ids[1]) { $0.addFurniture(PlacedFurniture(name: "Yatak", kind: .bed, center: .init(x: 8, z: 1.5), width: 1.6, depth: 2)) }
        XCTAssertNil(store.neighbourNotice)
        let v1 = try XCTUnwrap(store.versions(for: ids[0]).last)
        XCTAssertTrue(store.activateVersion(roomID: ids[0], versionID: v1.id))
        XCTAssertEqual(try layout(ids[1]).furniture.count, 1)
        XCTAssertEqual(try bounds(ids[1]).minX, 5, accuracy: 1e-9)
    }

    func testNeighbourWithNoSpaceIsLeftAloneAndReported() throws {
        let ids = try save([rect(0, 0, 5, 3, name: "A"), rect(5, 0, 6, 3, name: "B")])
        try edit(ids[0]) { slide($0, wall: 1, by: .init(x: 1.5, z: 0)) }
        XCTAssertEqual(try bounds(ids[0]).maxX, 6.5, accuracy: 1e-9)
        XCTAssertEqual(try bounds(ids[1]), CGRect(x: 5, y: 0, width: 1, height: 3))
        XCTAssertEqual(store.versions(for: ids[1]).count, 1)
        XCTAssertEqual(store.neighbourNotice?.blocked, ["B"])
        XCTAssertEqual(store.neighbourNotice?.updated, [])
    }

    func testOuterWallsLeaveNeighboursAlone() throws {
        let ids = try save([rect(0, 0, 5, 3), rect(5, 0, 9, 3)])
        try edit(ids[0]) { slide($0, wall: 0, by: .init(x: 0, z: -1)) }   // in line with B's top wall
        try edit(ids[0]) { slide($0, wall: 3, by: .init(x: -1, z: 0)) }
        XCTAssertEqual(store.versions(for: ids[1]).count, 1)
        XCTAssertNil(store.neighbourNotice)
    }

    /// B's one long wall serves both A and C, so C moves although A never touches it.
    func testMotionTravelsThroughALongWall() throws {
        let ids = try save([rect(0, 0, 4, 3), rect(4, 0, 8, 6), rect(0, 3, 4, 6), rect(8, 0, 10, 6)])
        try edit(ids[0]) { slide($0, wall: 1, by: .init(x: 0.5, z: 0)) }
        XCTAssertEqual(try bounds(ids[1]).minX, 4.5, accuracy: 1e-9)
        XCTAssertEqual(try bounds(ids[2]).maxX, 4.5, accuracy: 1e-9)
        XCTAssertEqual(store.versions(for: ids[3]).count, 1)
    }

    func testSkewedHomeStaysAligned() throws {
        let pose = Pose2D(rotation: 0.3, translation: .init(x: 2, z: 1))
        let ids = try save([rect(0, 0, 5, 3), rect(5, 0, 9, 3)].map { HomeGeometry.transform($0, by: pose) })
        try edit(ids[0]) { XCTAssertTrue($0.setWallLength($0.materializedWalls()[0].id, to: 5.5)) }
        XCTAssertEqual(try bounds(ids[1]).minX, try bounds(ids[0]).maxX, accuracy: 1e-6)
        XCTAssertEqual(PlanGeometry.area(of: try layout(ids[1]).room), 10.5, accuracy: 1e-6)
    }

    func testDraggedCornerTiltsTheSharedWallInBothRooms() throws {
        let a = rect(0, 0, 5, 5), b = rect(5, 0, 9, 3)
        let e = EditableRoom(a)
        let corner = try XCTUnwrap(e.corner(near: .init(x: 5, z: 0), within: 0.01))
        e.beginCornerDrag()
        e.dragCorner(corner, to: .init(x: 5.5, z: -0.3))
        e.endCornerDrag(corner)
        let after = e.flattened()
        let id = UUID()
        let out = SharedWalls.follow(from: a, to: after, neighbours: [(id, b)])
        let moved = try XCTUnwrap(out.updated[id])
        for p in [moved.walls[3].start, moved.walls[3].end] {
            XCTAssertLessThan(FloorGeometry.distance(from: p, to: after.walls[1]), 1e-9)
        }
        XCTAssertEqual(moved.walls[1], b.walls[1])
    }

    /// Hand-split rooms hold the divider under one id.
    func testSplitDividerStaysOneWallUntilTheCopiesDiffer() throws {
        let halves = try XCTUnwrap(RoomSplitter.split(rect(0, 0, 9, 3), from: .init(x: 5, z: 0), to: .init(x: 5, z: 3)))
        XCTAssertEqual(PlanGeometry.structure(of: halves).walls.count, 7)
        let ids = try save(halves)
        let shared = try XCTUnwrap(Set(halves[0].walls.map(\.id)).intersection(halves[1].walls.map(\.id)).first)
        func rooms() throws -> [RoomModel] { try ids.map { try layout($0).room } }

        try edit(ids[0]) {
            $0.beginWallDrag()
            $0.endWallDrag(shared, by: .init(x: 0.5, z: 0))
        }
        XCTAssertEqual(try rooms().compactMap { $0.wall(shared)?.start.x }, [5.5, 5.5])
        XCTAssertEqual(PlanGeometry.structure(of: try rooms()).walls.count, 7)

        // Lengthened in one room only: both copies must be drawn.
        try edit(ids[0]) { XCTAssertTrue($0.setWallLength(shared, to: 4)) }
        let walls = PlanGeometry.structure(of: try rooms()).walls
        XCTAssertEqual(walls.count, 8)
        XCTAssertEqual(Set(walls.map(\.id)).count, 8)
    }
}
