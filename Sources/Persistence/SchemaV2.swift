import Foundation
import SwiftData

/// Adds the user's own furniture catalog. Purely additive, so the migration is
/// lightweight and existing homes carry over untouched.
enum SchemaV2: VersionedSchema {
    static var versionIdentifier: Schema.Version { Schema.Version(2, 0, 0) }

    static var models: [any PersistentModel.Type] {
        [Home.self, Room.self, Version.self, CatalogItem.self]
    }
}

enum MakettoMigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] { [SchemaV1.self, SchemaV2.self] }
    static var stages: [MigrationStage] {
        [.lightweight(fromVersion: SchemaV1.self, toVersion: SchemaV2.self)]
    }
}

/// A piece of furniture the user measured (and optionally photographed).
@Model
final class CatalogItem {
    @Attribute(.unique) var id: UUID
    var name: String
    var kindRaw: String
    var width: Double
    var depth: Double
    var height: Double
    var createdAt: Date
    @Attribute(.externalStorage) var photo: Data?

    init(id: UUID = UUID(), name: String, kind: FurnitureKind, size: FurnitureSize,
         createdAt: Date = .now, photo: Data? = nil) {
        self.id = id
        self.name = name
        self.kindRaw = kind.rawValue
        self.width = size.width
        self.depth = size.depth
        self.height = size.height
        self.createdAt = createdAt
        self.photo = photo
    }
}
