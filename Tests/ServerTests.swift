import CoreVideo
import ImageIO
import simd
import XCTest
@testable import Maketto

final class ServerTests: XCTestCase {
    private final class Log: @unchecked Sendable { var requests: [URLRequest] = [] }

    private func client(_ status: Int, _ body: String, log: Log = Log()) -> ServerClient {
        var c = ServerClient(settings: .init(address: URL(string: "http://mac.local:8000")!, code: "ABC"))
        c.send = { request in
            log.requests.append(request)
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        return c
    }

    func testAddresses() {
        XCTAssertEqual(ServerSettings.parse(" 192.168.1.5 ")?.absoluteString, "http://192.168.1.5:8000")
        XCTAssertEqual(ServerSettings.parse("mac.local:9000/x?y=1")?.absoluteString, "http://mac.local:9000")
        XCTAssertEqual(ServerSettings.parse("https://ev.example")?.absoluteString, "https://ev.example")
        XCTAssertNil(ServerSettings.parse(""))
        XCTAssertNil(ServerSettings.parse("ftp://x"))
        XCTAssertNil(ServerSettings.parse("iki kelime"))
    }

    func testCodeTravelsInAHeader() async throws {
        let log = Log()
        _ = try await client(200, #"{"ok":true,"gemini":false,"model":"m"}"#, log: log).health()
        XCTAssertEqual(log.requests[0].value(forHTTPHeaderField: "X-Maketto-Code"), "ABC")
        XCTAssertFalse(log.requests[0].url!.absoluteString.contains("ABC"))
    }

    func testFailures() async {
        for (status, body, said) in [(401, #"{"detail":"x"}"#, "Eşleştirme kodu yanlış."),
                                     (422, #"{"detail":"Sığmıyor"}"#, "Sığmıyor"),
                                     (500, "oops", "Sunucu hata verdi (500).")] {
            do { _ = try await client(status, body).health(); XCTFail("should fail") } catch {
                XCTAssertEqual(serverMessage(error), said)
            }
        }
        var c = client(200, "")
        c.send = { _ in throw URLError(.cannotConnectToHost) }
        do { _ = try await c.health(); XCTFail("should fail") } catch {
            XCTAssertEqual(error as? ServerClient.Failure, .offline)
        }
        XCTAssertNil(serverMessage(CancellationError()))
    }

    /// The exact shape server/maketto_server/plan.py writes.
    func testServerPlanIsARoomModel() async throws {
        let w = "11111111-1111-4111-8111-111111111111"
        let plan = """
        {"rooms":[{"id":"22222222-2222-4222-8222-222222222222","name":"Oda 1","createdAt":788000000.5,"unit":"meters",
        "walls":[{"id":"\(w)","start":{"x":0,"z":0},"end":{"x":5,"z":0},"thickness":0.1,"height":2.6}],
        "openings":[{"id":"33333333-3333-4333-8333-333333333333","type":"window","onWallId":"\(w)","offset":2,"width":1.5,"height":1.2,"sillHeight":0.9}],
        "detectedObjects":[],"floorOutline":[{"x":0,"z":0},{"x":5,"z":0},{"x":5,"z":4}],"source":"slam","kind":"unidentified"}],
        "stats":{"keyframes":10,"loops":2,"driftCorrectedCm":3.5,"rooms":1}}
        """
        let got = try await client(200, plan).plan(of: UUID())
        XCTAssertEqual(got.rooms[0].source, .slam)
        XCTAssertEqual(got.rooms[0].walls[0].length, 5)
        XCTAssertEqual(got.rooms[0].openings[0].sillHeight, 0.9)
    }

    func testDepthBecomesMillimetres() throws {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 3, 2, kCVPixelFormatType_DepthFloat32, nil, &buffer)
        let b = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(b, [])
        for (y, row) in [[1.5, 0.2504, .nan], [0, -1, 4]].enumerated() {
            let p = (CVPixelBufferGetBaseAddress(b)! + y * CVPixelBufferGetBytesPerRow(b)).assumingMemoryBound(to: Float32.self)
            for (x, v) in row.enumerated() { p[x] = Float32(v) }
        }
        CVPixelBufferUnlockBaseAddress(b, [])
        let raw = try (XCTUnwrap(EncodedShot.millimetres(b)) as NSData).decompressed(using: .zlib) as Data
        XCTAssertEqual(raw.withUnsafeBytes { Array($0.bindMemory(to: UInt16.self)) }, [1500, 250, 0, 0, 0, 4000])
    }

    /// The server pairs the JPEG's pixels with the depth map and the intrinsics, so
    /// the picture must keep the sensor's rows and columns and carry no rotation tag.
    func testPictureKeepsTheSensorsRowsAndColumns() throws {
        let w = 64, h = 48
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &made)
        let image = try XCTUnwrap(made)
        CVPixelBufferLockBaseAddress(image, [])
        let luma = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(image, 0))
        let chroma = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(image, 1))
        for y in 0..<h {                                 // bright top-left quarter, written byte by byte
            let row = (luma + y * CVPixelBufferGetBytesPerRowOfPlane(image, 0)).assumingMemoryBound(to: UInt8.self)
            for x in 0..<w { row[x] = x < w / 2 && y < h / 2 ? 235 : 20 }
        }
        for y in 0..<h / 2 { memset(chroma + y * CVPixelBufferGetBytesPerRowOfPlane(image, 1), 128, w) }
        CVPixelBufferUnlockBaseAddress(image, [])
        var far: CVPixelBuffer?
        CVPixelBufferCreate(nil, 4, 3, kCVPixelFormatType_DepthFloat32, nil, &far)
        let raw = RawShot(image: image, depth: try XCTUnwrap(far), confidence: nil, pose: matrix_identity_float4x4,
                          intrinsics: matrix_identity_float3x3, time: 0)
        for scale in [1.0, 0.5] {
            let shot = try XCTUnwrap(EncodedShot(raw, index: 1, scale: scale))
            XCTAssertEqual(shot.info.size, [Int(Double(w) * scale), Int(Double(h) * scale)])
            let source = try XCTUnwrap(CGImageSourceCreateWithData(shot.jpeg as CFData, nil))
            let facts = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            XCTAssertEqual(facts?[kCGImagePropertyOrientation] as? Int ?? 1, 1)
            let cg = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual([cg.width, cg.height], shot.info.size)
            // A CGImage's rows run from the top; byte 1 of a pixel is a colour in every layout.
            let bytes = try XCTUnwrap(cg.dataProvider?.data) as Data
            let step = cg.bitsPerPixel / 8
            func light(_ x: Int, _ y: Int) -> UInt8 { bytes[y * cg.bytesPerRow + x * step + min(1, step - 1)] }
            XCTAssertGreaterThan(light(cg.width / 4, cg.height / 4), 180, "top left")
            XCTAssertLessThan(light(3 * cg.width / 4, cg.height / 4), 80, "top right")
            XCTAssertLessThan(light(cg.width / 4, 3 * cg.height / 4), 80, "bottom left")
            XCTAssertLessThan(light(3 * cg.width / 4, 3 * cg.height / 4), 80, "bottom right")
        }
    }

    /// The four ways to hold the phone, and the turn the server makes for each.
    func testPhotoIsTurnedTheWayThePhoneWasHeld() {
        func held(right: SIMD3<Float>, top: SIMD3<Float>) -> simd_float4x4 {
            simd_float4x4(columns: (SIMD4(right, 0), SIMD4(top, 0), SIMD4(simd_cross(right, top), 0), SIMD4(0, 0, 0, 1)))
        }
        let up = SIMD3<Float>(0, 1, 0), side = SIMD3<Float>(1, 0, 0)
        XCTAssertEqual(Locator.upright(held(right: -up, top: side)), .right)      // upright in the hand
        XCTAssertEqual(Locator.upright(held(right: side, top: up)), .up)          // on its side, as the sensor lies
        XCTAssertEqual(Locator.upright(held(right: up, top: -side)), .left)       // upside down
        XCTAssertEqual(Locator.upright(held(right: -side, top: -up)), .down)
        // Looking down at the floor a little changes nothing.
        let tilted = simd_normalize(SIMD3<Float>(0, -0.8, -0.6))
        XCTAssertEqual(Locator.upright(held(right: tilted, top: side)), .right)
    }

    func testIntrinsicsKeepPixelCentres() {
        XCTAssertEqual(EncodedShot.scaled(fx: 1450, fy: 1450, cx: 959.5, cy: 719.5, by: 0.5), [725, 725, 479.5, 359.5])
    }

    func testLostPositionIsReported() throws {
        XCTAssertFalse(ScanRecorder.isTorn(tracking: true, now: 10, before: nil))
        XCTAssertFalse(ScanRecorder.isTorn(tracking: true, now: 10, before: 9.9))
        XCTAssertTrue(ScanRecorder.isTorn(tracking: false, now: 10, before: 9.9))
        XCTAssertTrue(ScanRecorder.isTorn(tracking: true, now: 40, before: 10))     // the camera was off
        var info = FrameInfo(i: 1, t: 0, pose: [], K: [], size: [], depthSize: [])
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(info), as: UTF8.self).contains("gap"))
        info.gap = true
        XCTAssertTrue(String(decoding: try JSONEncoder().encode(info), as: UTF8.self).contains(#""gap":true"#))
    }

    func testPosesCompose() {
        let a = Pose2D(rotation: 0.4, translation: Point2D(x: 1, z: 2)), b = Pose2D(rotation: -1, translation: Point2D(x: 3, z: -1))
        let p = Point2D(x: 0.7, z: -0.2)
        XCTAssertLessThan(b.after(a).apply(to: p).distance(to: b.apply(to: a.apply(to: p))), 1e-12)
    }

    func testMarkerLooksAlongTheCamera() throws {
        // ARKit cameras look along their own -z.
        let m = try XCTUnwrap(matrix([1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 2, 1.4, 3, 1]))
        let marker = try XCTUnwrap(PlanMarker(pose: m))
        XCTAssertEqual(marker.position, Point2D(x: 2, z: 3))
        XCTAssertEqual(marker.direction, Point2D(x: 0, z: -1))
        XCTAssertEqual(numbers(m)[12], 2)
        XCTAssertNil(matrix([1, 2]))
        let turned = marker.transformed(by: Pose2D(rotation: .pi / 2, translation: Point2D(x: 10, z: 0)))
        XCTAssertLessThan(turned.position.distance(to: Point2D(x: 7, z: 2)), 1e-9)
        XCTAssertLessThan(turned.direction.distance(to: Point2D(x: 1, z: 0)), 1e-9)
    }
}
