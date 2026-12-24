import Foundation
import SwiftData
import Observation

/// Lightweight value summary for the home library — views never touch @Model rows.
struct HomeSummary: Identifiable, Hashable, Sendable {
    let id: UUID
    let name: String
    let createdAt: Date
    let roomCount: Int
    let totalArea: Double
    /// Rooms in the shared home frame, for the whole-home thumbnail.
    let rooms: [RoomModel]
}

/// One saved layout of a room, for the versions sheet.
struct VersionSummary: Identifiable, Hashable, Sendable {
    let id: UUID
    let label: String
    let createdAt: Date
    let isCurrent: Bool
    let furnitureCount: Int
    let renderCount: Int
}

/// A user-made catalog entry as a value.
struct CatalogEntry: Identifiable, Hashable, Sendable {
    let id: UUID
    var name: String
    var kind: FurnitureKind
    var size: FurnitureSize
    var photo: Data?
}

/// A render image on disk plus the version it depicts.
struct RenderImage: Identifiable, Hashable, Sendable {
    let id: UUID
    let url: URL
    let createdAt: Date
}

/// What a room's change did to the rooms it shares walls with.
struct NeighbourNotice: Identifiable, Hashable, Sendable {
    let id = UUID()
    /// The room the user changed.
    let roomID: UUID
    var updated: [String]
    /// Rooms that could not follow because there was no space left for them.
    var blocked: [String]
}

/// Hides SwiftData behind a small observable API. `homes` is a stored, observable
/// property refreshed after every mutation so SwiftUI updates.
@MainActor
@Observable
final class RoomStore {
    private let modelContext: ModelContext
    private(set) var homes: [HomeSummary] = []
    private(set) var catalog: [CatalogEntry] = []
    /// Set when the last save or version change reached into other rooms.
    private(set) var neighbourNotice: NeighbourNotice?
    /// Bumped on every refresh. Reads that go straight to SwiftData touch it, so
    /// open screens update even when `homes` itself comes out unchanged.
    private var revision = 0

    init(modelContext: ModelContext) {
        self.modelContext = modelContext
        refresh()
    }

    // MARK: - Reads

    func refresh() {
        revision += 1
        let descriptor = FetchDescriptor<Home>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        let fetched = (try? modelContext.fetch(descriptor)) ?? []
        refreshCatalog()
        homes = fetched.map { home in
            let raw = home.rooms
                .sorted { $0.sortIndex < $1.sortIndex }
                .compactMap { room -> RoomModel? in
                    guard var rm = room.currentVersion?.snapshot?.room else { return nil }
                    rm.name = room.name
                    return rm
                }
            let models = HomeGeometry.straightened(raw)
            let area = models.reduce(0.0) { $0 + PlanGeometry.area(of: $1) }
            return HomeSummary(id: home.id, name: home.name, createdAt: home.createdAt,
                               roomCount: models.count, totalArea: area, rooms: models)
        }
    }

    func homeModel(for id: UUID) -> HomeModel? {
        guard let home = home(with: id) else { return nil }
        let entries = home.rooms
            .sorted { $0.sortIndex < $1.sortIndex }
            .compactMap { room -> (Room, VersionSnapshot)? in
                guard var snap = room.currentVersion?.snapshot else { return nil }
                snap.room.name = room.name             // Room.name is the source of truth
                return (room, snap)
            }
        let pose = HomeGeometry.straighteningPose(of: entries.map { $0.1.room })
        let placed = entries.map { room, snap in
            let geom = HomeGeometry.transform(snap.room, by: pose)
            return PlacedRoom(id: room.id, name: room.name, kind: geom.kind,
                              sortIndex: room.sortIndex, room: geom, placement: .identity,
                              versionId: room.currentVersion?.id,
                              furniture: snap.furniture.map { $0.transformed(by: pose) })
        }
        return HomeModel(id: home.id, name: home.name, createdAt: home.createdAt, rooms: placed)
    }

    func roomModel(for id: UUID) -> RoomModel? { layout(for: id)?.room }

    /// The current version's room + furniture in the STRAIGHTENED display frame.
    func layout(for id: UUID) -> VersionSnapshot? {
        guard let room = room(with: id), var snap = room.currentVersion?.snapshot else { return nil }
        let pose = displayPose(for: room)
        snap.room.name = room.name
        snap.room = HomeGeometry.transform(snap.room, by: pose)
        snap.furniture = snap.furniture.map { $0.transformed(by: pose) }
        return snap
    }

    /// Raw home frame -> straightened display frame.
    private func displayPose(for room: Room) -> Pose2D {
        guard let home = room.home else { return .identity }
        return HomeGeometry.straighteningPose(
            of: home.rooms.compactMap { $0.currentVersion?.snapshot?.room })
    }

    /// Current rooms in the home's STORED frame, each under its Room id, so an
    /// answer from the server names rooms the app knows.
    func storedRooms(homeID: UUID) -> [RoomModel] {
        (home(with: homeID)?.rooms ?? []).sorted { $0.sortIndex < $1.sortIndex }.compactMap { room in
            guard let rm = room.currentVersion?.snapshot?.room else { return nil }
            return RoomModel(id: room.id, name: room.name, createdAt: rm.createdAt, unit: rm.unit, walls: rm.walls,
                             openings: rm.openings, detectedObjects: [], floorOutline: rm.floorOutline,
                             source: rm.source, kind: rm.kind)
        }
    }

    /// Stored frame -> the straightened frame `homeModel(for:)` draws in.
    func displayPose(homeID: UUID) -> Pose2D {
        HomeGeometry.straighteningPose(of: storedRooms(homeID: homeID))
    }

    /// Saved layouts, newest first.
    func versions(for id: UUID) -> [VersionSummary] {
        guard let room = room(with: id) else { return [] }
        let current = room.currentVersion?.id
        return room.versionsNewestFirst.map { v in
            let snap = v.snapshot
            return VersionSummary(id: v.id, label: Self.displayLabel(v.label), createdAt: v.createdAt,
                                  isCurrent: v.id == current,
                                  furnitureCount: snap?.furniture.count ?? 0,
                                  renderCount: snap?.renders.count ?? 0)
        }
    }

    /// Early builds saved English default labels ("Version 2").
    private static func displayLabel(_ label: String) -> String {
        guard label.hasPrefix("Version "), Int(label.dropFirst(8)) != nil else { return label }
        return "Versiyon " + label.dropFirst(8)
    }

    /// "v3" for default labels, the label itself when the user named it.
    func currentVersionBadge(for id: UUID) -> String {
        guard let raw = room(with: id)?.currentVersion?.label else { return "v1" }
        let label = Self.displayLabel(raw)
        if label.hasPrefix("Versiyon "), let n = Int(label.dropFirst(9)) { return "v\(n)" }
        return label
    }

    /// One past the highest default number, so deleting never reuses a name.
    private func nextVersionLabel(in room: Room) -> String {
        let numbers = room.versions.compactMap { v -> Int? in
            let label = Self.displayLabel(v.label)
            return label.hasPrefix("Versiyon ") ? Int(label.dropFirst(9)) : nil
        }
        return "Versiyon \(max(numbers.max() ?? 0, room.versions.count) + 1)"
    }

    func currentVersionID(for id: UUID) -> UUID? { room(with: id)?.currentVersion?.id }

    /// Renders of the current version, newest first.
    func renders(for id: UUID) -> [RenderImage] {
        let refs = room(with: id)?.currentVersion?.snapshot?.renders ?? []
        return refs.reversed().map {
            RenderImage(id: $0.id, url: Self.rendersDirectory.appending(path: $0.relativePath),
                        createdAt: $0.createdAt)
        }
    }

    private func home(with id: UUID) -> Home? {
        _ = revision
        let d = FetchDescriptor<Home>(predicate: #Predicate { $0.id == id })
        return try? modelContext.fetch(d).first
    }

    private func room(with id: UUID) -> Room? {
        _ = revision
        let d = FetchDescriptor<Room>(predicate: #Predicate { $0.id == id })
        return try? modelContext.fetch(d).first
    }

    // MARK: - Writes

    /// Persist a whole-home scan: ONE Home + N Rooms, each with an initial Version.
    /// All-or-nothing — returns nil and persists nothing on any failure.
    @discardableResult
    func saveScannedHome(_ rooms: [RoomModel], homeName: String,
                         modelURLs: [UUID: URL] = [:]) -> UUID? {
        guard !rooms.isEmpty else { return nil }
        let trimmed = homeName.trimmingCharacters(in: .whitespacesAndNewlines)
        let home = Home(name: trimmed.isEmpty ? "Evim" : trimmed)
        var copied: [String] = []

        for (i, rm) in rooms.enumerated() {
            let room = Room(name: rm.name.isEmpty ? "Oda \(i + 1)" : rm.name, sortIndex: i)
            room.home = home
            home.rooms.append(room)

            var usdz: String?
            if let url = modelURLs[rm.id],
               FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
                let dest = Self.modelsDirectory.appending(path: "\(room.id.uuidString).usdz")
                try? FileManager.default.removeItem(at: dest)
                if (try? FileManager.default.copyItem(at: url, to: dest)) != nil {
                    usdz = dest.lastPathComponent
                    copied.append(usdz!)
                }
            }

            let snapshot = VersionSnapshot(room: rm, usdzPath: usdz)
            guard let payload = try? JSONEncoder().encode(snapshot), !payload.isEmpty else {
                modelContext.rollback()
                copied.forEach { removeModelFile($0) }
                return nil
            }
            let version = Version(label: "Versiyon 1", payload: payload)
            version.room = room
            room.versions.append(version)
            room.currentVersion = version
            modelContext.insert(room)
            modelContext.insert(version)
        }

        modelContext.insert(home)
        do {
            try modelContext.save()
        } catch {
            modelContext.rollback()
            copied.forEach { removeModelFile($0) }
            return nil
        }
        refresh()
        return home.id
    }

    /// Persist an edited layout as a NEW Version and make it current. Geometry
    /// comes from the editor in the STRAIGHTENED display frame (matching
    /// `layout(for:)`) and is converted back to the raw home frame so the stored
    /// snapshot stays consistent with every other room. Rooms sharing a wall that
    /// moved follow it, each in a new version of its own.
    @discardableResult
    func saveEditedRoom(id: UUID, editedDisplayRoom: RoomModel,
                        furniture: [PlacedFurniture] = [], label: String? = nil) -> Bool {
        guard let room = room(with: id) else { return false }
        let toRaw = displayPose(for: room).inverse
        let snapshot = VersionSnapshot(
            room: HomeGeometry.transform(editedDisplayRoom, by: toRaw),
            furniture: furniture.map { $0.transformed(by: toRaw) },
            usdzPath: room.currentVersion?.snapshot?.usdzPath)
        return addVersion(snapshot, to: room, label: label)
    }

    /// Start a new version from the current one: a copy, or the same room emptied
    /// of furniture. The version it came from is untouched.
    @discardableResult
    func createVersion(roomID: UUID, keepingFurniture: Bool) -> Bool {
        guard let room = room(with: roomID), var snapshot = room.currentVersion?.snapshot else { return false }
        snapshot.renders = []            // renders depict the layout they were made from
        if !keepingFurniture { snapshot.furniture = [] }
        return addVersion(snapshot, to: room, label: nil)
    }

    private func addVersion(_ snapshot: VersionSnapshot, to room: Room, label: String?) -> Bool {
        guard let payload = try? JSONEncoder().encode(snapshot), !payload.isEmpty else { return false }
        let trimmed = (label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let version = Version(label: trimmed.isEmpty ? nextVersionLabel(in: room) : trimmed,
                              payload: payload)
        version.room = room
        modelContext.insert(version)
        return makeCurrent(version, in: room)
    }

    /// Switch `room` to `version`, bring the rooms around it along, and save it
    /// all in one go. On failure every room is back on the version it had.
    private func makeCurrent(_ version: Version, in room: Room, alongside extra: () -> Void = {}) -> Bool {
        let before = (room.home?.rooms ?? [room]).map { ($0, $0.currentVersion, $0.versions) }
        let old = room.currentVersion?.snapshot?.room
        if !room.versions.contains(where: { $0.id == version.id }) { room.versions.append(version) }
        room.currentVersion = version
        var notice: NeighbourNotice?
        if let old, let new = version.snapshot?.room {
            notice = moveSharedWalls(around: room, from: old, to: new)
        }
        extra()
        guard commit() else {
            for (room, current, versions) in before {
                room.versions = versions
                room.currentVersion = current
            }
            modelContext.rollback()
            refresh()
            return false
        }
        neighbourNotice = notice
        return true
    }

    /// Give each room whose shared wall moved a layout that fits. Going back to
    /// an earlier position reuses the version saved there instead of piling up copies.
    private func moveSharedWalls(around room: Room, from old: RoomModel, to new: RoomModel) -> NeighbourNotice? {
        let others = (room.home?.rooms ?? []).filter { $0.id != room.id }.sorted { $0.sortIndex < $1.sortIndex }
        let outcome = SharedWalls.follow(from: old, to: new, neighbours: others.compactMap { other in
            other.currentVersion?.snapshot.map { (other.id, $0.room) }
        })
        var notice = NeighbourNotice(roomID: room.id, updated: [], blocked: [])
        for other in others {
            if outcome.blocked.contains(other.id) { notice.blocked.append(other.name) }
            guard let moved = outcome.updated[other.id], var snapshot = other.currentVersion?.snapshot else { continue }
            snapshot.room = moved
            snapshot.renders = []        // they show the wall where it used to be
            if let same = other.versionsNewestFirst.first(where: { $0.snapshot?.hasSameLayout(as: snapshot) ?? false }) {
                other.currentVersion = same
            } else {
                guard let payload = try? JSONEncoder().encode(snapshot) else {
                    notice.blocked.append(other.name)
                    continue
                }
                let version = Version(label: nextVersionLabel(in: other), payload: payload)
                version.room = other
                modelContext.insert(version)
                other.versions.append(version)
                other.currentVersion = version
            }
            notice.updated.append(other.name)
        }
        return notice.updated.isEmpty && notice.blocked.isEmpty ? nil : notice
    }

    func clearNeighbourNotice() { neighbourNotice = nil }

    @discardableResult
    func activateVersion(roomID: UUID, versionID: UUID) -> Bool {
        guard let room = room(with: roomID),
              let version = room.versions.first(where: { $0.id == versionID }) else { return false }
        return makeCurrent(version, in: room)
    }

    func renameVersion(roomID: UUID, versionID: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let version = room(with: roomID)?.versions.first(where: { $0.id == versionID }) else { return }
        version.label = trimmed
        commit()
    }

    /// Delete one version and its renders. A room always keeps at least one;
    /// deleting the current one falls back to the newest that remains.
    @discardableResult
    func deleteVersion(roomID: UUID, versionID: UUID) -> Bool {
        guard let room = room(with: roomID), room.versions.count > 1,
              let version = room.versions.first(where: { $0.id == versionID }) else { return false }
        let renderFiles = version.snapshot?.renders.map(\.relativePath) ?? []
        let remove = {
            room.versions.removeAll { $0.id == versionID }
            self.modelContext.delete(version)
        }
        if room.currentVersion?.id == versionID,
           let fallback = room.versionsNewestFirst.first(where: { $0.id != versionID }) {
            guard makeCurrent(fallback, in: room, alongside: remove) else { return false }
        } else {
            remove()
            guard commit() else { return false }
        }
        renderFiles.forEach(removeRenderFile)
        return true
    }

    // MARK: - Renders

    /// Attach a finished render to the version it was made from (which may no
    /// longer be the current one by the time the image arrives).
    @discardableResult
    func addRender(roomID: UUID, versionID: UUID, image: Data, fileExtension: String) -> Bool {
        guard let version = room(with: roomID)?.versions.first(where: { $0.id == versionID }),
              var snapshot = version.snapshot else { return false }
        let ref = RenderImageRef(relativePath: "\(UUID().uuidString).\(fileExtension)")
        let url = Self.rendersDirectory.appending(path: ref.relativePath)
        guard (try? image.write(to: url, options: .atomic)) != nil else { return false }
        snapshot.renders.append(ref)
        guard let payload = try? JSONEncoder().encode(snapshot) else {
            removeRenderFile(ref.relativePath)
            return false
        }
        version.payload = payload
        guard commit() else {
            removeRenderFile(ref.relativePath)
            return false
        }
        return true
    }

    func deleteRender(roomID: UUID, renderID: UUID) {
        guard let version = room(with: roomID)?.currentVersion, var snapshot = version.snapshot,
              let ref = snapshot.renders.first(where: { $0.id == renderID }) else { return }
        snapshot.renders.removeAll { $0.id == renderID }
        guard let payload = try? JSONEncoder().encode(snapshot) else { return }
        version.payload = payload
        if commit() { removeRenderFile(ref.relativePath) }
    }

    // MARK: - Furniture catalog

    private func refreshCatalog() {
        let d = FetchDescriptor<CatalogItem>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        catalog = ((try? modelContext.fetch(d)) ?? []).map {
            CatalogEntry(id: $0.id, name: $0.name, kind: FurnitureKind(rawValue: $0.kindRaw) ?? .other,
                         size: FurnitureSize(width: $0.width, depth: $0.depth, height: $0.height),
                         photo: $0.photo)
        }
    }

    /// Insert, or update when an item with this id exists. Furniture already
    /// placed in rooms keeps the size it was placed with.
    @discardableResult
    func saveCatalogEntry(_ entry: CatalogEntry) -> Bool {
        let name = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return false }
        if let item = catalogItem(with: entry.id) {
            item.name = name
            item.kindRaw = entry.kind.rawValue
            item.width = entry.size.width
            item.depth = entry.size.depth
            item.height = entry.size.height
            item.photo = entry.photo
        } else {
            modelContext.insert(CatalogItem(id: entry.id, name: name, kind: entry.kind,
                                            size: entry.size, photo: entry.photo))
        }
        return commit()
    }

    func deleteCatalogEntry(id: UUID) {
        guard let item = catalogItem(with: id) else { return }
        modelContext.delete(item)
        commit()
    }

    private func catalogItem(with id: UUID) -> CatalogItem? {
        let d = FetchDescriptor<CatalogItem>(predicate: #Predicate { $0.id == id })
        return try? modelContext.fetch(d).first
    }

    // MARK: - Rename / delete

    /// Save, or roll everything back. Refreshes the published values either way.
    @discardableResult
    private func commit() -> Bool {
        defer { refresh() }
        do { try modelContext.save(); return true } catch { modelContext.rollback(); return false }
    }

    func renameRoom(id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let room = room(with: id) else { return }
        room.name = trimmed
        do { try modelContext.save() } catch { modelContext.rollback(); return }
        refresh()
    }

    func renameHome(id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let home = home(with: id) else { return }
        home.name = trimmed
        do { try modelContext.save() } catch { modelContext.rollback(); return }
        refresh()
    }

    func deleteHome(id: UUID) {
        guard let home = home(with: id) else { return }
        let snapshots = home.rooms.flatMap(\.versions).compactMap(\.snapshot)
        let paths = Set(snapshots.compactMap(\.usdzPath))
        let renderFiles = snapshots.flatMap(\.renders).map(\.relativePath)
        modelContext.delete(home)
        do { try modelContext.save() } catch { modelContext.rollback(); return }
        paths.forEach { removeModelFile($0) }   // remove files only after the delete commits
        renderFiles.forEach(removeRenderFile)
        if let link = ScanLibrary.remove(for: id), let client = ServerClient.current() {
            Task { try? await client.delete(link.scanID) }      // the pictures on the server too
        }
        refresh()
    }

    // MARK: - Model file storage

    private static var modelsDirectory: URL {
        let dir = URL.applicationSupportDirectory.appending(path: "RoomModels", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func removeModelFile(_ relativePath: String?) {
        guard let relativePath else { return }
        try? FileManager.default.removeItem(at: Self.modelsDirectory.appending(path: relativePath))
    }

    private static var rendersDirectory: URL {
        let dir = URL.applicationSupportDirectory.appending(path: "Renders", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func removeRenderFile(_ relativePath: String) {
        try? FileManager.default.removeItem(at: Self.rendersDirectory.appending(path: relativePath))
    }

    // MARK: - Sample / preview / tests

    /// A two-room home with shared walls, so the app can be explored without LiDAR.
    @discardableResult
    func addSampleHome() -> UUID? {
        var living = RoomModel.mockLShaped
        living.kind = .livingRoom
        living.name = "Salon"
        living.detectedObjects = []
        // Window on the outer wall; a gap where the bedroom's door stands.
        living.openings[1].onWallId = living.walls[2].id
        living.openings[1].offset = 1.5
        living.openings.append(Opening(type: .opening, onWallId: living.walls[1].id,
                                       offset: 2.2, width: 0.9, height: 2.05))
        var bedroom = RoomModel.mock
        for i in bedroom.walls.indices { bedroom.walls[i].thickness = 0.12; bedroom.walls[i].height = 2.5 }
        bedroom.openings = [
            Opening(type: .door, onWallId: bedroom.walls[3].id, offset: 0.8, width: 0.9, height: 2.05),
            Opening(type: .window, onWallId: bedroom.walls[1].id, offset: 1.5, width: 1.4, height: 1.3, sillHeight: 0.9),
        ]
        bedroom = HomeGeometry.transform(bedroom, by: Pose2D(translation: Point2D(x: 5.0, z: 0)))
        bedroom.kind = .bedroom
        bedroom.name = "Yatak Odası"
        return saveScannedHome([living, bedroom], homeName: "Örnek Ev")
    }

    static var preview: RoomStore {
        let schema = Schema(versionedSchema: SchemaV2.self)
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try! ModelContainer(for: schema, configurations: [config])
        let store = RoomStore(modelContext: container.mainContext)
        store.addSampleHome()
        return store
    }
}
