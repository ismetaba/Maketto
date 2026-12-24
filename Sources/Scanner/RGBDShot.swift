import ARKit
import CoreImage

/// How one recorded frame is described to the server (see server/maketto_server/frames.py).
struct FrameInfo: Codable, Equatable, Sendable {
    var i: Int
    var t: Double
    /// ARKit camera-to-world matrix, column by column.
    var pose: [Double]
    /// fx, fy, cx, cy in pixels of the JPEG.
    var K: [Double]
    var size: [Int]
    var depthSize: [Int]
    /// Where this AR session sits in the scan's map, once known.
    var mapFromSession: [Double]?
    /// ARKit lost its position just before this frame, so `pose` may have jumped.
    var gap: Bool?
}

/// Camera image, LiDAR depth and pose of one moment, still in ARKit's buffers.
/// Unchecked: the buffers are only ever read after capture.
struct RawShot: @unchecked Sendable {
    let image: CVPixelBuffer
    let depth: CVPixelBuffer
    let confidence: CVPixelBuffer?
    let pose: simd_float4x4
    let intrinsics: simd_float3x3
    let time: TimeInterval
}

extension RawShot {
    /// nil while tracking is unsure or the frame carries no LiDAR depth.
    init?(_ frame: ARFrame) {
        // Our own sessions ask for the plain depth. RoomPlan runs its session
        // its own way; if that brings only the smoothed depth, it will do.
        guard case .normal = frame.camera.trackingState,
              let depth = frame.sceneDepth ?? frame.smoothedSceneDepth else { return nil }
        image = frame.capturedImage
        self.depth = depth.depthMap
        confidence = depth.confidenceMap
        pose = frame.camera.transform
        intrinsics = frame.camera.intrinsics
        time = frame.timestamp
    }
}

/// The same moment as the bytes that go to the server.
struct EncodedShot: Sendable {
    var info: FrameInfo
    let jpeg: Data
    let depth: Data
    let confidence: Data?

    private static let context = CIContext(options: [.cacheIntermediates: false])

    init?(_ raw: RawShot, index: Int, scale: Double) {
        var picture = CIImage(cvPixelBuffer: raw.image)
        let width = Int((picture.extent.width * scale).rounded()), height = Int((picture.extent.height * scale).rounded())
        if scale != 1 {
            picture = picture.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let jpeg = Self.context.jpegRepresentation(
                of: picture, colorSpace: space,
                options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.88]),
              let depth = Self.millimetres(raw.depth) else { return nil }
        self.jpeg = jpeg
        self.depth = depth
        confidence = raw.confidence.flatMap(Self.bytes)
        let m = raw.pose, k = raw.intrinsics
        info = FrameInfo(
            i: index, t: raw.time,
            pose: numbers(m),
            K: Self.scaled(fx: Double(k[0][0]), fy: Double(k[1][1]), cx: Double(k[2][0]), cy: Double(k[2][1]), by: scale),
            size: [width, height],
            depthSize: [CVPixelBufferGetWidth(raw.depth), CVPixelBufferGetHeight(raw.depth)])
    }

    /// Pixel centres sit half a pixel in, so the principal point needs care.
    static func scaled(fx: Double, fy: Double, cx: Double, cy: Double, by s: Double) -> [Double] {
        [fx * s, fy * s, (cx + 0.5) * s - 0.5, (cy + 0.5) * s - 0.5]
    }

    /// Float metres -> UInt16 millimetres, raw DEFLATE.
    static func millimetres(_ buffer: CVPixelBuffer) -> Data? {
        rows(of: buffer) { base, width in
            let row = base.assumingMemoryBound(to: Float32.self)
            return (0..<width).map { x -> UInt16 in
                let mm = row[x] * 1000
                return mm.isFinite && mm > 0 && mm < 65_000 ? UInt16(mm.rounded()).littleEndian : 0
            }
        }
    }

    static func bytes(_ buffer: CVPixelBuffer) -> Data? {
        rows(of: buffer) { base, width in
            Array(UnsafeBufferPointer(start: base.assumingMemoryBound(to: UInt8.self), count: width))
        }
    }

    private static func rows<T>(of buffer: CVPixelBuffer, _ read: (UnsafeRawPointer, Int) -> [T]) -> Data? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let width = CVPixelBufferGetWidth(buffer), stride = CVPixelBufferGetBytesPerRow(buffer)
        var out = Data(capacity: width * CVPixelBufferGetHeight(buffer) * MemoryLayout<T>.size)
        for y in 0..<CVPixelBufferGetHeight(buffer) {
            read(UnsafeRawPointer(base) + y * stride, width).withUnsafeBytes { out.append(contentsOf: $0) }
        }
        return try? (out as NSData).compressed(using: .zlib) as Data
    }
}
