import XCTest
import SwiftData
@testable import Maketto

@MainActor
final class StoreTests: XCTestCase {
    private var container: ModelContainer!
    private var store: RoomStore!
    private var roomID: UUID!

    override func setUp() async throws {
        let schema = Schema(versionedSchema: SchemaV2.self)
        container = try ModelContainer(for: schema, configurations: [
            ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        store = RoomStore(modelContext: container.mainContext)
        // A skewed home, so the raw <-> straightened conversion is exercised.
        let skewed = HomeGeometry.transform(.mockLShaped, by: Pose2D(rotation: 0.3, translation: .init(x: 2, z: 1)))
        let homeID = try XCTUnwrap(store.saveScannedHome([skewed], homeName: "Test"))
        roomID = try XCTUnwrap(store.homeModel(for: homeID)?.rooms.first?.id)
    }

    /// A tap on the plan answers with the id the room's card, chip and stored row go by.
    func testPlanNamesRoomsByTheirStoredID() throws {
        let homeID = try XCTUnwrap(store.addSampleHome())
        let home = try XCTUnwrap(store.homeModel(for: homeID))
        XCTAssertEqual(home.roomsInHomeFrame.map(\.id), home.orderedRooms.map(\.id))
        XCTAssertEqual(home.roomsInHomeFrame.map(\.id), store.storedRooms(homeID: homeID).map(\.id))
    }

    private func edit(_ change: (EditableRoom) -> Void) throws {
        let layout = try XCTUnwrap(store.layout(for: roomID))
        let e = EditableRoom(layout.room, furniture: layout.furniture)
        change(e)
        XCTAssertTrue(store.saveEditedRoom(id: roomID, editedDisplayRoom: e.flattened(), furniture: e.furniture))
    }

    private func assertSame(_ a: VersionSnapshot, _ b: VersionSnapshot, line: UInt = #line) {
        XCTAssertEqual(a.room.walls.count, b.room.walls.count, line: line)
        for (x, y) in zip(a.room.walls, b.room.walls) {
            XCTAssertLessThan(x.start.distance(to: y.start), 1e-6, line: line)
            XCTAssertLessThan(x.end.distance(to: y.end), 1e-6, line: line)
        }
        XCTAssertEqual(a.furniture.map(\.id), b.furniture.map(\.id), line: line)
        for (x, y) in zip(a.furniture, b.furniture) {
            XCTAssertLessThan(x.center.distance(to: y.center), 1e-6, line: line)
            XCTAssertEqual(x.rotation, y.rotation, accuracy: 1e-6, line: line)
        }
    }

    // F8: v1 → change → v2 → back to v1 gives v1 exactly.
    func testVersionRoundTrip() throws {
        let v1 = try XCTUnwrap(store.layout(for: roomID))
        try edit {
            $0.setWallLength($0.materializedWalls()[0].id, to: 6)
            $0.addFurniture(PlacedFurniture(name: "Koltuk", kind: .lSofa, center: .init(x: 3, z: 2),
                                            width: 2.6, depth: 2, rotation: 0.5))
        }
        let v2 = try XCTUnwrap(store.layout(for: roomID))
        XCTAssertEqual(v2.furniture.count, 1)
        XCTAssertEqual(v2.room.walls[0].length, 6, accuracy: 1e-6)
        XCTAssertEqual(store.currentVersionBadge(for: roomID), "v2")

        let ids = store.versions(for: roomID)
        XCTAssertEqual(ids.map(\.label), ["Versiyon 2", "Versiyon 1"])
        XCTAssertTrue(store.activateVersion(roomID: roomID, versionID: ids[1].id))
        assertSame(try XCTUnwrap(store.layout(for: roomID)), v1)
        XCTAssertTrue(store.activateVersion(roomID: roomID, versionID: ids[0].id))
        assertSame(try XCTUnwrap(store.layout(for: roomID)), v2)
    }

    /// An open versions sheet must redraw when the current version changes.
    func testActivatingVersionNotifiesObservers() throws {
        let v1 = try XCTUnwrap(store.currentVersionID(for: roomID))
        XCTAssertTrue(store.createVersion(roomID: roomID, keepingFurniture: true))
        let changed = expectation(description: "observers notified")
        changed.assertForOverFulfill = false
        withObservationTracking { _ = store.versions(for: roomID) } onChange: { changed.fulfill() }
        XCTAssertTrue(store.activateVersion(roomID: roomID, versionID: v1))
        wait(for: [changed], timeout: 1)
    }

    func testNewVersionCopyOrEmpty() throws {
        try edit { $0.addFurniture(PlacedFurniture(name: "Sehpa", kind: .coffeeTable, center: .init(x: 3, z: 1), width: 1, depth: 0.6)) }
        XCTAssertTrue(store.createVersion(roomID: roomID, keepingFurniture: true))
        XCTAssertEqual(store.layout(for: roomID)?.furniture.count, 1)
        XCTAssertTrue(store.createVersion(roomID: roomID, keepingFurniture: false))
        XCTAssertEqual(store.layout(for: roomID)?.furniture.count, 0)
        XCTAssertEqual(store.layout(for: roomID)?.room.walls.count, 6)
        XCTAssertEqual(store.versions(for: roomID).count, 4)
    }

    func testDeleteVersion() throws {
        let only = store.versions(for: roomID)[0].id
        XCTAssertFalse(store.deleteVersion(roomID: roomID, versionID: only))
        XCTAssertTrue(store.createVersion(roomID: roomID, keepingFurniture: true))
        let current = try XCTUnwrap(store.currentVersionID(for: roomID))
        XCTAssertTrue(store.deleteVersion(roomID: roomID, versionID: current))
        XCTAssertEqual(store.currentVersionID(for: roomID), only)
        XCTAssertNotNil(store.layout(for: roomID))
    }

    func testRendersBelongToTheirVersion() throws {
        let v1 = try XCTUnwrap(store.currentVersionID(for: roomID))
        XCTAssertTrue(store.createVersion(roomID: roomID, keepingFurniture: true))
        // Arrives after the user moved on to v2.
        XCTAssertTrue(store.addRender(roomID: roomID, versionID: v1, image: Data([1, 2, 3]), fileExtension: "png"))
        XCTAssertTrue(store.renders(for: roomID).isEmpty)
        store.activateVersion(roomID: roomID, versionID: v1)
        let render = try XCTUnwrap(store.renders(for: roomID).first)
        XCTAssertEqual(try Data(contentsOf: render.url), Data([1, 2, 3]))
        store.deleteRender(roomID: roomID, renderID: render.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: render.url.path(percentEncoded: false)))
    }

    // F5: catalog items persist with their photo.
    func testCatalog() throws {
        var entry = CatalogEntry(id: UUID(), name: " Gri Koltuk ", kind: .sofa,
                                 size: .init(width: 2.1, depth: 0.9, height: 0.8), photo: Data([9]))
        XCTAssertTrue(store.saveCatalogEntry(entry))
        XCTAssertEqual(store.catalog.first?.name, "Gri Koltuk")
        XCTAssertEqual(store.catalog.first?.photo, Data([9]))
        entry.size.width = 2.3
        XCTAssertTrue(store.saveCatalogEntry(entry))
        XCTAssertEqual(store.catalog.map(\.size.width), [2.3])
        store.deleteCatalogEntry(id: entry.id)
        XCTAssertTrue(store.catalog.isEmpty)
        entry.name = "  "
        XCTAssertFalse(store.saveCatalogEntry(entry))
    }

    // F1: exported JSON reads back.
    func testJSONExportRoundTrips() throws {
        let layout = try XCTUnwrap(store.layout(for: roomID))
        let data = try RoomExport(room: layout.room, furniture: layout.furniture).json()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        assertSame(try decoder.decode(VersionSnapshot.self, from: data), layout)
    }

    /// Homes saved by the previous build (schema V1) must open in this one.
    func testMigrationFromV1KeepsHomes() throws {
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "maketto.store")
        try autoreleasepool {
            let schema = Schema(versionedSchema: SchemaV1.self)
            let old = try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, url: url)])
            // The old build's own insert path, minus the catalog it didn't have.
            let context = ModelContext(old)
            let home = Home(name: "Eski Ev"), room = Room(name: "Salon")
            room.home = home
            let version = Version(label: "Version 1", payload: try JSONEncoder().encode(VersionSnapshot(room: .mock)))
            version.room = room
            context.insert(home); context.insert(room); context.insert(version)
            room.currentVersion = version
            try context.save()
        }
        let schema = Schema(versionedSchema: SchemaV2.self)
        let new = try ModelContainer(for: schema, migrationPlan: MakettoMigrationPlan.self,
                                     configurations: [ModelConfiguration(schema: schema, url: url)])
        let migrated = RoomStore(modelContext: new.mainContext)
        XCTAssertEqual(migrated.homes.map(\.name), ["Eski Ev"])
        XCTAssertEqual(migrated.homes.first?.totalArea ?? 0, 12, accuracy: 1e-9)
        XCTAssertTrue(migrated.saveCatalogEntry(CatalogEntry(
            id: UUID(), name: "Masa", kind: .desk, size: FurnitureKind.desk.defaultSize, photo: nil)))
    }
}
