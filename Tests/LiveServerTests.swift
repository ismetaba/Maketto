import CoreImage
import XCTest
@testable import Maketto

/// The app's own upload, plan and positioning code against a running server.
/// Skipped unless a recording is supplied; see server/README.md.
final class LiveServerTests: XCTestCase {
    private struct Setup: Decodable { var address: String; var code: String; var scan: UUID; var x: Double; var z: Double }

    @MainActor
    func testScanToPlanToPosition() async throws {
        guard let path = ProcessInfo.processInfo.environment["MAKETTO_LIVE"] else { throw XCTSkip("no live server") }
        let root = URL(filePath: path, directoryHint: .isDirectory)
        let setup = try JSONDecoder().decode(Setup.self, from: Data(contentsOf: root.appending(path: "setup.json")))
        let client = ServerClient(settings: .init(address: try XCTUnwrap(ServerSettings.parse(setup.address)), code: setup.code))
        let folder = ScanLibrary.folder(for: setup.scan)
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.copyItem(at: root.appending(path: "scan"), to: folder)
        defer { try? FileManager.default.removeItem(at: folder) }

        let plan = try await MapJob().run(setup.scan, client: client)
        XCTAssertEqual(plan.rooms.count, 2)
        XCTAssertEqual(plan.rooms.reduce(0) { $0 + PlanGeometry.area(of: $1) }, 34, accuracy: 0.5)
        try await client.send(plan: plan.rooms, for: setup.scan)

        // Rebuild ARKit-style buffers, so the phone's encoder is part of the trip.
        let info = try JSONDecoder().decode(FrameInfo.self, from: Data(contentsOf: root.appending(path: "photo.json")))
        let picture = try XCTUnwrap(CIImage(contentsOf: root.appending(path: "photo.jpg")))
        let image = try buffer(info.size, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        CIContext().render(picture, to: image)
        let metres = try Data(contentsOf: root.appending(path: "photo.f32"))
        let depth = try buffer(info.depthSize, kCVPixelFormatType_DepthFloat32)
        CVPixelBufferLockBaseAddress(depth, [])
        for y in 0..<info.depthSize[1] {
            let row = info.depthSize[0] * 4
            metres.copyBytes(to: (CVPixelBufferGetBaseAddress(depth)! + y * CVPixelBufferGetBytesPerRow(depth))
                .assumingMemoryBound(to: UInt8.self), from: y * row..<(y + 1) * row)
        }
        CVPixelBufferUnlockBaseAddress(depth, [])
        let k = info.K.map(Float.init)
        let raw = RawShot(image: image, depth: depth, confidence: nil, pose: try XCTUnwrap(matrix(info.pose)),
                          intrinsics: .init(SIMD3(k[0], 0, 0), SIMD3(0, k[1], 0), SIMD3(k[2], k[3], 1)), time: 0)
        let shot = try XCTUnwrap(EncodedShot(raw, index: 0, scale: 1))
        let place = try await client.locate(shot, in: setup.scan)
        XCTAssertTrue(place.reliable)
        let at = try XCTUnwrap(place.position).point
        XCTAssertLessThan(at.distance(to: Point2D(x: setup.x, z: setup.z)), 0.05)
        let area = try XCTUnwrap(place.area)
        XCTAssertTrue(plan.rooms.contains { $0.id == area.roomID && $0.wall(area.wallID) != nil })
        XCTAssertTrue(area.suggestions.contains(where: \.fits))
        let marker = try XCTUnwrap(place.pose.flatMap { matrix($0) }.flatMap(PlanMarker.init(pose:)))
        XCTAssertGreaterThan(marker.direction.dot(try XCTUnwrap(place.direction).point), 0.999)
    }

    private func buffer(_ size: [Int], _ format: OSType) throws -> CVPixelBuffer {
        var b: CVPixelBuffer?
        CVPixelBufferCreate(nil, size[0], size[1], format, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &b)
        return try XCTUnwrap(b)
    }
}
