import Foundation

/// Looks offered in the render sheet.
enum RenderStyle: String, CaseIterable, Identifiable, Sendable {
    case modern, scandinavian, japandi, industrial, classic, bohemian
    var id: String { rawValue }

    var title: String {
        switch self {
        case .modern: return "Modern"
        case .scandinavian: return "İskandinav"
        case .japandi: return "Japandi"
        case .industrial: return "Endüstriyel"
        case .classic: return "Klasik"
        case .bohemian: return "Bohem"
        }
    }
}

enum RenderPrompt {
    static func text(room: RoomModel, furniture: [PlacedFurniture], style: RenderStyle, note: String) -> String {
        let kind: String
        switch room.kind ?? .unidentified {
        case .livingRoom: kind = "living room"
        case .bedroom: kind = "bedroom"
        case .bathroom: kind = "bathroom"
        case .kitchen: kind = "kitchen"
        case .diningRoom: kind = "dining room"
        case .hallway: kind = "hallway"
        case .balcony: kind = "balcony"
        case .unidentified: kind = "room"
        }
        let area = String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), PlanGeometry.area(of: room))
        var lines = [
            "Turn this simple 3D model of a \(kind) (\(area) square meters) into a photorealistic interior photograph.",
            "Keep the camera angle, walls, doors, windows, and the position, size and orientation of every piece of furniture exactly as shown. Do not add or remove large furniture.",
            "Style: \(style.rawValue). Use realistic materials, soft natural daylight and small tasteful decor. No text or watermarks.",
        ]
        if !furniture.isEmpty {
            lines.append("Furniture in the model: " + furniture.map { "\($0.name) (\($0.sizeText))" }
                .joined(separator: ", ") + ".")
        }
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500)
        if !note.isEmpty { lines.append("Extra wishes from the owner: \(note)") }
        return lines.joined(separator: "\n")
    }
}
