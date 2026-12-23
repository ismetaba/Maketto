import SwiftUI
import UniformTypeIdentifiers

/// The current layout as readable JSON (meters), for the share sheet.
struct RoomExport: Transferable, Sendable {
    let room: RoomModel
    let furniture: [PlacedFurniture]

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .json) { try $0.json() }
            .suggestedFileName { "\($0.room.name).json" }
    }

    func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(VersionSnapshot(room: room, furniture: furniture))
    }
}
