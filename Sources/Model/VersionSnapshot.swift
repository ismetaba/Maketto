import Foundation

/// Immutable snapshot persisted (JSON-encoded) into `Version.payload`.
/// Editing the layout always produces a NEW snapshot/version. The one thing added
/// in place is `renders`: images made FROM a layout belong to that same version.
struct VersionSnapshot: Codable, Hashable, Sendable {
    /// Bumped when the Codable shape changes; lets us migrate inside the
    /// Codable layer without a SwiftData schema migration.
    var schemaVersion: Int
    var room: RoomModel
    /// Furniture the user placed, in the same frame as `room`.
    var furniture: [PlacedFurniture]
    /// AI renders made from this layout.
    var renders: [RenderImageRef]
    /// Filename of the exported RoomPlan USDZ model in the app's models
    /// directory (nil if export failed or none captured).
    var usdzPath: String?

    init(
        schemaVersion: Int = VersionSnapshot.currentSchemaVersion,
        room: RoomModel,
        furniture: [PlacedFurniture] = [],
        renders: [RenderImageRef] = [],
        usdzPath: String? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.room = room
        self.furniture = furniture
        self.renders = renders
        self.usdzPath = usdzPath
    }

    static let currentSchemaVersion = 1

    /// Same walls, openings and furniture, give or take a millimeter of rounding.
    func hasSameLayout(as other: VersionSnapshot) -> Bool {
        room.walls.count == other.room.walls.count
            && room.openings.count == other.room.openings.count
            && furniture == other.furniture
            && zip(room.walls, other.room.walls).allSatisfy {
                $0.id == $1.id && $0.start.distance(to: $1.start) < 1e-3 && $0.end.distance(to: $1.end) < 1e-3
            }
            && zip(room.openings, other.room.openings).allSatisfy {
                $0.id == $1.id && abs($0.offset - $1.offset) < 1e-3
            }
    }
}

/// Reference to a generated render image stored on disk (Gemini milestone).
/// Only the relative path lives in the snapshot; the bytes live in the app's
/// render directory so multi-MB images stay out of the store.
struct RenderImageRef: Codable, Hashable, Identifiable, Sendable {
    let id: UUID
    /// Path relative to the app's render directory.
    var relativePath: String
    var createdAt: Date

    init(id: UUID = UUID(), relativePath: String, createdAt: Date = .now) {
        self.id = id
        self.relativePath = relativePath
        self.createdAt = createdAt
    }
}
