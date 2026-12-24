import ARKit
import Observation

/// Finds the phone on a home's map: sends pictures until the server is sure,
/// then ARKit carries the position along between fixes.
@MainActor
@Observable
final class Locator {
    /// Live position in the map's frame; nil until found.
    private(set) var marker: PlanMarker?
    private(set) var attempts = 0
    private(set) var problem: String?
    private(set) var capturing = false
    var found: Bool { mapFromSession != nil }

    @ObservationIgnored let session = ARSession()
    @ObservationIgnored private var mapFromSession: simd_float4x4?
    @ObservationIgnored private var loop: Task<Void, Never>?
    /// Counts the stretches in which ARKit's positions hang together. A new run
    /// or a pause begins another, and an answer about an older one is dropped.
    @ObservationIgnored private var stretch = 0
    /// When the picture left over from before a pause was taken; it is never used.
    @ObservationIgnored private var stale: TimeInterval?
    @ObservationIgnored private let pauses = PauseWatch()
    private let scan: UUID
    private let client: ServerClient

    init(scan: UUID, client: ServerClient) {
        self.scan = scan
        self.client = client
        pauses.owner = self
        session.delegate = pauses
    }

    struct Capture: Identifiable {
        let id = UUID()
        /// The picture as taken, turned upright.
        let photo: UIImage?
        let area: ServerClient.Area
        let marker: PlanMarker
    }

    func start() {
        guard loop == nil else { return }
        stale = session.currentFrame?.timestamp
        LiDARCamera.run(session)
        forget()
        loop = Task { [weak self] in
            var tries = 0
            while !Task.isCancelled {
                guard let self else { return }
                if self.found {
                    self.follow()
                    try? await Task.sleep(for: .milliseconds(100))
                } else {
                    tries += 1
                    await self.tryToLocate(tries)
                    try? await Task.sleep(for: .milliseconds(500))
                }
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
        LiDARCamera.stop(session)
    }

    /// What was found no longer holds. A new run starts a new world, and after
    /// a call or a locked screen ARKit carries on as if the phone had not moved.
    fileprivate func forget() {
        stretch += 1
        mapFromSession = nil
        marker = nil
    }

    /// The newest picture of this run, never the one left over from before a pause.
    private var frame: ARFrame? {
        guard let frame = session.currentFrame, frame.timestamp > stale ?? -.infinity else { return nil }
        return frame
    }

    private func follow() {
        guard let m = mapFromSession, let frame, case .normal = frame.camera.trackingState else { return }
        if let now = PlanMarker(pose: m * frame.camera.transform) { marker = now }
    }

    private func tryToLocate(_ index: Int) async {
        guard let raw = frame.flatMap(RawShot.init) else { return }
        let asked = stretch
        do {
            guard let shot = await Self.encode(raw, index: index, scale: 0.5) else { return }
            let place = try await client.locate(shot, in: scan)
            guard asked == stretch else { return }
            problem = nil
            attempts += 1
            accept(place, raw: raw)
        } catch { problem = serverMessage(error) }
    }

    private func accept(_ place: ServerClient.Location, raw: RawShot) {
        guard place.reliable, let pose = place.pose.flatMap({ matrix($0) }) else { return }
        if mapFromSession == nil { Haptics.success() }
        mapFromSession = pose * raw.pose.inverse
        marker = PlanMarker(pose: pose) ?? marker
    }

    /// Take the picture to design on. Throws with a message for the user.
    func capture() async throws -> Capture {
        let steady = ServerClient.Failure.refused(0, "Telefonu sabit tutup tekrar deneyin.")
        guard let m = mapFromSession, let raw = frame.flatMap(RawShot.init) else { throw steady }
        let asked = stretch
        capturing = true
        defer { capturing = false }
        guard var shot = await Self.encode(raw, index: 0, scale: 1) else {
            throw ServerClient.Failure.refused(0, "Fotoğraf hazırlanamadı. Tekrar deneyin.")
        }
        shot.info.mapFromSession = numbers(m)
        let place = try await client.locate(shot, in: scan)
        guard asked == stretch else { throw steady }
        guard place.reliable, let pose = place.pose.flatMap({ matrix($0) }) else {
            throw ServerClient.Failure.refused(0, "Bu fotoğrafın yeri kesin bulunamadı. Biraz geri çekilip duvarın köşesini de alın.")
        }
        accept(place, raw: raw)
        guard let area = place.area, var marker = PlanMarker(pose: pose) else {
            throw ServerClient.Failure.refused(0, "Fotoğrafta tasarlanacak bir duvar bulunamadı. Bir duvara doğru çekin.")
        }
        marker.wall = (area.from.point, area.to.point)
        let photo = UIImage(data: shot.jpeg)?.cgImage.map {
            UIImage(cgImage: $0, scale: 1, orientation: Self.upright(raw.pose))
        }
        return Capture(photo: photo, area: area, marker: marker)
    }

    /// How to turn the sensor's picture so that up is up, from the way the phone
    /// was held. The server turns its answer by the same rule (design.upright_turns).
    nonisolated static func upright(_ pose: simd_float4x4) -> UIImage.Orientation {
        let right = pose.columns.0.y, top = pose.columns.1.y    // how far the picture's right and top point up
        if abs(right) > abs(top) { return right < 0 ? .right : .left }
        return top < 0 ? .down : .up
    }

    nonisolated private static func encode(_ raw: RawShot, index: Int, scale: Double) async -> EncodedShot? {
        await Task.detached(priority: .userInitiated) { EncodedShot(raw, index: index, scale: scale) }.value
    }
}

/// ARKit tells when the camera was taken away: a call, the lock button, another app.
private final class PauseWatch: NSObject, ARSessionDelegate {
    weak var owner: Locator?

    func sessionWasInterrupted(_ session: ARSession) {
        Task { @MainActor [weak owner] in owner?.forget() }
    }
}
