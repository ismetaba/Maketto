import Foundation

/// Where the Maketto server is and the code that pairs this phone with it.
struct ServerSettings: Equatable, Sendable {
    var address: URL
    var code: String

    private static let key = "server.address"

    static func load() -> ServerSettings? {
        guard let text = UserDefaults.standard.string(forKey: key), let url = parse(text),
              let code = KeychainStore.read(.serverCode), !code.isEmpty else { return nil }
        return ServerSettings(address: url, code: code)
    }

    @discardableResult
    func save() -> Bool {
        UserDefaults.standard.set(address.absoluteString, forKey: Self.key)
        return KeychainStore.save(code, as: .serverCode)
    }

    static var savedAddress: String { UserDefaults.standard.string(forKey: key) ?? "" }

    /// "192.168.1.5", "mac.local:8000" and full addresses all work.
    static func parse(_ text: String) -> URL? {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(" ") else { return nil }
        if !text.contains("://") { text = "http://" + text }
        guard var c = URLComponents(string: text), let host = c.host, !host.isEmpty,
              c.scheme == "http" || c.scheme == "https" else { return nil }
        if c.port == nil, c.scheme == "http" { c.port = 8000 }
        c.path = ""
        c.query = nil
        return c.url
    }
}

struct FloorPoint: Codable, Equatable, Sendable {
    var x: Double
    var z: Double
    var point: Point2D { Point2D(x: x, z: z) }
}

/// Talks to the Python server on the local network (server/maketto_server/app.py).
struct ServerClient: Sendable {
    var settings: ServerSettings
    /// Swappable in tests.
    var send: @Sendable (URLRequest) async throws -> (Data, URLResponse) = { try await URLSession.shared.data(for: $0) }

    static func current() -> ServerClient? { ServerSettings.load().map { ServerClient(settings: $0) } }

    enum Failure: Error, Equatable {
        case offline
        case refused(Int, String?)

        var message: String {
            switch self {
            case .offline:
                return "Sunucuya ulaşılamadı. Bilgisayarda sunucunun açık olduğunu ve ikisinin aynı Wi-Fi'da bulunduğunu kontrol edin. iPhone'da Ayarlar › Maketto › Yerel Ağ da açık olmalı."
            case .refused(401, _): return "Eşleştirme kodu yanlış."
            case .refused(let status, let detail): return detail ?? "Sunucu hata verdi (\(status))."
            }
        }
    }

    // MARK: - What the server answers

    struct Health: Decodable, Sendable { var gemini: Bool; var model: String }

    struct Status: Decodable, Equatable, Sendable {
        enum State: String, Decodable, Sendable { case empty, uploading, processing, ready, failed }
        var state: State
        var stage: String?
        var share: Double?
        var error: String?
    }

    struct Plan: Decodable, Sendable {
        struct Stats: Decodable, Sendable {
            var keyframes: Int
            var loops: Int
            var driftCorrectedCm: Double
            /// False when no ceiling was in view and its height is assumed.
            var ceilingMeasured: Bool?
        }
        var rooms: [RoomModel]
        var stats: Stats
    }

    struct Suggestion: Decodable, Identifiable, Equatable, Sendable {
        var id: String
        var name: String
        var width: Double
        var depth: Double
        var height: Double
        var on: String
        var fits: Bool
        var reason: String?
    }

    struct Area: Decodable, Equatable, Sendable {
        var photo: UUID
        var wallID: UUID
        var roomID: UUID
        var from: FloorPoint
        var to: FloorPoint
        var width: Double
        var depth: Double
        var height: Double
        var distance: Double
        var freeWidth: Double
        var suggestions: [Suggestion]
    }

    struct Location: Decodable, Equatable, Sendable {
        var confidence: Double
        var reliable: Bool
        var pose: [Double]?
        var position: FloorPoint?
        var direction: FloorPoint?
        var area: Area?
    }

    struct Design: Decodable, Sendable {
        var image: Data
        var paintedWidth: Double?
        var areaWidth: Double
        var outsideChange: Double
    }

    // MARK: - Calls

    func health() async throws -> Health { try await get("health") }

    func files(of scan: UUID) async throws -> [String] { try await get("scans/\(scan)/files") }

    func upload(_ data: Data, as name: String, to scan: UUID) async throws {
        _ = try await call("PUT", "scans/\(scan)/files/\(name)", body: data)
    }

    func process(_ scan: UUID) async throws { _ = try await call("POST", "scans/\(scan)/process") }

    func status(of scan: UUID) async throws -> Status { try await get("scans/\(scan)") }

    func plan(of scan: UUID) async throws -> Plan { try await get("scans/\(scan)/plan") }

    /// The user's corrections, in the scan's own frame.
    func send(plan rooms: [RoomModel], for scan: UUID) async throws {
        _ = try await call("PUT", "scans/\(scan)/plan", body: JSONEncoder().encode(rooms), type: "application/json")
    }

    func delete(_ scan: UUID) async throws { _ = try await call("DELETE", "scans/\(scan)") }

    func locate(_ shot: EncodedShot, in scan: UUID) async throws -> Location {
        let boundary = "maketto-\(UUID().uuidString)"
        var parts = [("info", nil as String?, try JSONEncoder().encode(shot.info)),
                     ("photo", "photo.jpg", shot.jpeg), ("depth", "photo.depth", shot.depth)]
        if let conf = shot.confidence { parts.append(("conf", "photo.conf", conf)) }
        var body = Data()
        for (name, file, data) in parts {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"".utf8))
            if let file { body.append(Data("; filename=\"\(file)\"\r\nContent-Type: application/octet-stream".utf8)) }
            body.append(Data("\r\n\r\n".utf8))
            body.append(data)
            body.append(Data("\r\n".utf8))
        }
        body.append(Data("--\(boundary)--\r\n".utf8))
        return try decode(await call("POST", "scans/\(scan)/localize", body: body,
                                     type: "multipart/form-data; boundary=\(boundary)"))
    }

    /// Only call with the user's go-ahead: the photo leaves for Google from here.
    func design(photo: UUID, items: [String], style: RenderStyle, note: String, in scan: UUID) async throws -> Design {
        struct Ask: Encodable { let photo: UUID, items: [String], style: String, note: String, consent = true }
        let ask = Ask(photo: photo, items: items, style: style.rawValue, note: note)
        return try decode(await call("POST", "scans/\(scan)/design", body: JSONEncoder().encode(ask),
                                     type: "application/json", timeout: 240))
    }

    /// Photorealistic picture from a 3D view. Same go-ahead rule as `design`.
    func render(prompt: String, layoutPNG: Data) async throws -> Data {
        struct Ask: Encodable { let prompt: String, image: Data, consent = true }
        struct Reply: Decodable { let image: Data }
        let reply: Reply = try decode(await call("POST", "render", body: JSONEncoder().encode(
            Ask(prompt: prompt, image: layoutPNG)), type: "application/json", timeout: 240))
        return reply.image
    }

    // MARK: - Plumbing

    private func get<T: Decodable>(_ path: String) async throws -> T { try decode(await call("GET", path)) }

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        do { return try JSONDecoder().decode(T.self, from: data) } catch {
            throw Failure.refused(200, "Sunucunun yanıtı anlaşılamadı. Uygulama ve sunucu sürümleri uyuşmuyor olabilir.")
        }
    }

    private func call(_ method: String, _ path: String, body: Data? = nil,
                      type: String = "application/octet-stream", timeout: TimeInterval = 60) async throws -> Data {
        var r = URLRequest(url: settings.address.appending(path: path), timeoutInterval: timeout)
        r.httpMethod = method
        r.setValue(settings.code, forHTTPHeaderField: "X-Maketto-Code")
        if let body {
            r.httpBody = body
            r.setValue(type, forHTTPHeaderField: "Content-Type")
        }
        let data: Data, response: URLResponse
        do { (data, response) = try await send(r) } catch let error as URLError where error.code != .cancelled {
            throw Failure.offline
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            struct Problem: Decodable { var detail: String }
            throw Failure.refused(status, (try? JSONDecoder().decode(Problem.self, from: data))?.detail)
        }
        return data
    }
}

/// Text for any error a server call can throw; nil when the user cancelled.
func serverMessage(_ error: any Error) -> String? {
    if error is CancellationError || (error as? URLError)?.code == .cancelled { return nil }
    return (error as? ServerClient.Failure)?.message ?? "Beklenmeyen bir hata oluştu."
}
