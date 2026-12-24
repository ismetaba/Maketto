import ARKit
import CoreMotion
import Observation

/// Records what SLAM needs while a scan runs: colour, LiDAR depth, ARKit poses
/// and IMU. It only reads the AR session, so it can ride along with RoomPlan.
@MainActor
@Observable
final class ScanRecorder {
    private(set) var frameCount = 0
    /// The camera moves too fast for sharp pictures.
    private(set) var tooFast = false
    /// ARKit does not know where the phone is; nothing is recorded meanwhile.
    private(set) var lost = false
    let scanID = UUID()

    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var last: (pose: simd_float4x4, time: TimeInterval)?
    @ObservationIgnored private var infos: [FrameInfo] = []
    @ObservationIgnored private var pending = 0
    @ObservationIgnored private var next = 1
    @ObservationIgnored private var gap = false
    @ObservationIgnored private var seen: TimeInterval?
    @ObservationIgnored private let motion = CMMotionManager()
    @ObservationIgnored private let imu = IMULog()
    @ObservationIgnored private let disk = DispatchQueue(label: "maketto.recorder", qos: .userInitiated)

    /// A picture every 10 cm or 7 degrees covers a room without piling up.
    nonisolated static let minMove: Float = 0.10
    nonisolated static let minTurn: Float = 7 * .pi / 180

    func start(_ session: ARSession) {
        guard loop == nil else { return }
        let folder = ScanLibrary.folder(for: scanID)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if motion.isDeviceMotionAvailable {
            motion.deviceMotionUpdateInterval = 0.01
            motion.startDeviceMotionUpdates(to: imu.queue) { [imu] data, _ in
                if let data { imu.add(data) }
            }
        }
        // A session that is run again still shows its last picture from before the pause.
        let stale = session.currentFrame?.timestamp ?? -.infinity
        loop = Task { [weak self, weak session] in
            while !Task.isCancelled {
                if let self, let session, let frame = session.currentFrame, frame.timestamp > stale { self.consider(frame) }
                try? await Task.sleep(for: .milliseconds(80))
            }
        }
    }

    /// A call or a locked screen stops the camera; ARKit may then come back with another origin.
    nonisolated static func isTorn(tracking: Bool, now: TimeInterval, before: TimeInterval?) -> Bool {
        !tracking || now - (before ?? now) > 1
    }

    private func consider(_ frame: ARFrame) {
        let pose = frame.camera.transform
        var tracking = false
        if case .normal = frame.camera.trackingState { tracking = true }
        if last != nil, Self.isTorn(tracking: tracking, now: frame.timestamp, before: seen) { gap = true }
        seen = frame.timestamp
        if lost != (last != nil && !tracking) { lost.toggle() }
        if let last {
            let dt = frame.timestamp - last.time
            guard dt > 0.15 else { return }
            guard gap || Self.moved(from: last.pose, to: pose) else {
                if tooFast { tooFast = false }
                return
            }
        }
        guard pending < 3, let raw = RawShot(frame) else { return }
        if let last, !gap {
            let speed = Self.turn(from: last.pose, to: pose) / Float(max(frame.timestamp - last.time, 0.01))
            tooFast = speed > 1.2
        }
        last = (pose, frame.timestamp)
        let index = next
        next += 1
        pending += 1
        let torn = gap
        gap = false
        let folder = ScanLibrary.folder(for: scanID)
        disk.async { [weak self] in
            var info = Self.write(raw, index: index, to: folder)
            if torn { info?.gap = true }
            let done = info
            Task { @MainActor in
                guard let self else { return }
                self.pending -= 1
                if let done { self.infos.append(done); self.frameCount += 1 } else if torn { self.gap = true }
            }
        }
    }

    nonisolated private static func write(_ raw: RawShot, index: Int, to folder: URL) -> FrameInfo? {
        guard let shot = EncodedShot(raw, index: index, scale: 0.5) else { return nil }
        let name = String(format: "%05d", index)
        do {
            try shot.jpeg.write(to: folder.appending(path: "\(name).jpg"))
            try shot.depth.write(to: folder.appending(path: "\(name).depth"))
            try shot.confidence?.write(to: folder.appending(path: "\(name).conf"))
            return shot.info
        } catch { return nil }
    }

    nonisolated static func turn(from a: simd_float4x4, to b: simd_float4x4) -> Float {
        let r = a.inverse * b
        return acos(min(max((r[0][0] + r[1][1] + r[2][2] - 1) / 2, -1), 1))
    }

    nonisolated static func moved(from a: simd_float4x4, to b: simd_float4x4) -> Bool {
        simd_distance(a.columns.3, b.columns.3) >= minMove || turn(from: a, to: b) >= minTurn
    }

    /// Stop and write the index. Returns the scan's id, or nil when nothing
    /// usable was recorded (for example a phone without LiDAR depth).
    func finish(roomPlan: [RoomModel]? = nil) async -> UUID? {
        stop()
        while pending > 0 { try? await Task.sleep(for: .milliseconds(30)) }
        guard infos.count >= 10 else { discard(); return nil }
        struct Meta: Encodable { let version = 1; let device: String; let frames: [FrameInfo] }
        let folder = ScanLibrary.folder(for: scanID)
        do {
            let meta = Meta(device: UIDevice.current.model, frames: infos.sorted { $0.i < $1.i })
            try imu.csv().write(to: folder.appending(path: "imu.csv"), atomically: true, encoding: .utf8)
            if let roomPlan { try JSONEncoder().encode(roomPlan).write(to: folder.appending(path: "roomplan.json")) }
            try JSONEncoder().encode(meta).write(to: folder.appending(path: "meta.json"), options: .atomic)
            return scanID
        } catch { discard(); return nil }
    }

    func stop() {
        loop?.cancel()
        loop = nil
        motion.stopDeviceMotionUpdates()
    }

    func discard() {
        stop()
        let folder = ScanLibrary.folder(for: scanID)
        disk.async { try? FileManager.default.removeItem(at: folder) }     // after pending writes
    }
}

/// IMU samples, gathered on CoreMotion's own queue.
private final class IMULog: @unchecked Sendable {
    let queue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        return q
    }()
    private let lock = NSLock()
    private var lines = ["t,ax,ay,az,gx,gy,gz"]

    func add(_ m: CMDeviceMotion) {
        let a = m.userAcceleration, g = m.gravity, w = m.rotationRate
        let line = String(format: "%.4f,%.5f,%.5f,%.5f,%.5f,%.5f,%.5f",
                          m.timestamp, a.x + g.x, a.y + g.y, a.z + g.z, w.x, w.y, w.z)
        lock.withLock { lines.append(line) }
    }

    func csv() -> String { lock.withLock { lines.joined(separator: "\n") } }
}
