import Foundation

/// Image-to-image call to Google's Gemini Interactions API.
/// Docs: https://ai.google.dev/gemini-api/docs/image-generation
struct GeminiClient: Sendable {
    static let model = "gemini-nano-banana-3"
    static let endpoint = URL(string: "https://generativelanguage.googleapis.com/v1beta/interactions")!

    struct Image: Equatable, Sendable {
        var data: Data
        var mimeType: String
        var fileExtension: String { mimeType == "image/jpeg" ? "jpg" : "png" }
    }

    enum Failure: Error, Equatable {
        case badKey, quota, noImage, offline
        case server(Int, String?)

        var message: String {
            switch self {
            case .badKey: return "API anahtarı kabul edilmedi. Anahtarı kontrol edip tekrar deneyin."
            case .quota: return "Gemini kullanım sınırına ulaşıldı. Bir süre sonra deneyin ya da hesabınızın kotasını kontrol edin."
            case .noImage: return "Gemini bu istek için görsel üretmedi. Notu değiştirip tekrar deneyin."
            case .offline: return "Gemini'ye ulaşılamadı. İnternet bağlantınızı kontrol edin."
            case .server(let code, let detail): return "Gemini hata verdi (\(code)). \(detail ?? "")"
            }
        }
    }

    /// Swappable in tests.
    var send: @Sendable (URLRequest) async throws -> (Data, URLResponse) = {
        try await URLSession.shared.data(for: $0)
    }

    func render(prompt: String, layoutPNG: Data, apiKey: String) async throws -> Image {
        let request = try Self.request(prompt: prompt, layoutPNG: layoutPNG, apiKey: apiKey)
        let data: Data, response: URLResponse
        do {
            (data, response) = try await send(request)
        } catch let error as URLError where error.code != .cancelled {
            throw Failure.offline
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw Self.failure(status: status, body: data) }
        guard let image = Self.image(from: data) else { throw Failure.noImage }
        return image
    }

    // MARK: - Wire format

    static func request(prompt: String, layoutPNG: Data, apiKey: String) throws -> URLRequest {
        var r = URLRequest(url: endpoint, timeoutInterval: 180)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue("2026-05-20", forHTTPHeaderField: "Api-Revision")
        r.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")   // header, never the URL
        r.httpBody = try JSONEncoder().encode(Body(
            model: model,
            input: [.init(type: "text", text: prompt),
                    .init(type: "image", mime_type: "image/png", data: layoutPNG.base64EncodedString())],
            response_format: .init(type: "image", aspect_ratio: "4:3", image_size: "2K",
                                   mime_type: "image/png")))
        return r
    }

    private struct Body: Encodable {
        struct Part: Encodable {
            var type: String
            var text: String?
            var mime_type: String?
            var data: String?
        }
        struct Format: Encodable {
            var type: String
            var aspect_ratio: String
            var image_size: String
            var mime_type: String
        }
        var model: String
        var input: [Part]
        var response_format: Format
    }

    private struct Reply: Decodable {
        struct Block: Decodable { var type: String?; var data: String?; var mime_type: String? }
        struct Step: Decodable { var type: String?; var content: [Block]? }
        var steps: [Step]?
    }

    /// The last image in the model's output is the final one.
    static func image(from body: Data) -> Image? {
        guard let reply = try? JSONDecoder().decode(Reply.self, from: body) else { return nil }
        let blocks = (reply.steps ?? []).filter { $0.type == "model_output" }.flatMap { $0.content ?? [] }
        guard let block = blocks.last(where: { $0.type == "image" && $0.data != nil }),
              let data = Data(base64Encoded: block.data!), !data.isEmpty else { return nil }
        return Image(data: data, mimeType: block.mime_type ?? "image/png")
    }

    static func failure(status: Int, body: Data) -> Failure {
        struct Envelope: Decodable { struct E: Decodable { var message: String? }; var error: E? }
        let detail = (try? JSONDecoder().decode(Envelope.self, from: body))?.error?.message
        switch status {
        case 401, 403: return .badKey
        case 400 where detail?.localizedCaseInsensitiveContains("api key") == true: return .badKey
        case 429: return .quota
        default: return .server(status, detail)
        }
    }
}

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
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        if !note.isEmpty { lines.append("Extra wishes from the owner: \(note)") }
        return lines.joined(separator: "\n")
    }
}
