import XCTest
@testable import Maketto

final class GeminiTests: XCTestCase {
    private func client(_ status: Int, _ body: String) -> GeminiClient {
        GeminiClient { request in
            (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    func testRequestFormat() throws {
        let r = try GeminiClient.request(prompt: "hi", layoutPNG: Data([1]), apiKey: "test-key")
        XCTAssertEqual(r.value(forHTTPHeaderField: "x-goog-api-key"), "test-key")
        XCTAssertFalse(r.url!.absoluteString.contains("test-key"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: r.httpBody!) as? [String: Any])
        let input = try XCTUnwrap(json["input"] as? [[String: Any]])
        XCTAssertEqual(input[0] as? [String: String], ["type": "text", "text": "hi"])
        XCTAssertEqual(input[1] as? [String: String], ["type": "image", "mime_type": "image/png", "data": "AQ=="])
        XCTAssertEqual((json["response_format"] as? [String: String])?["type"], "image")
    }

    func testTakesLastOutputImageNotDrafts() async throws {
        let body = """
        {"steps":[{"type":"thought","summary":[{"type":"image","data":"AA=="}]},
        {"type":"model_output","content":[{"type":"text","text":"ok"},{"type":"image","mime_type":"image/jpeg","data":"AQI="}]}]}
        """
        let image = try await client(200, body).render(prompt: "", layoutPNG: Data(), apiKey: "k")
        XCTAssertEqual(image, .init(data: Data([1, 2]), mimeType: "image/jpeg"))
        XCTAssertEqual(image.fileExtension, "jpg")
    }

    func testFailures() async {
        let cases: [(Int, String, GeminiClient.Failure)] = [
            (200, #"{"steps":[]}"#, .noImage),
            (400, #"{"error":{"message":"API key not valid."}}"#, .badKey),
            (400, #"{"error":{"message":"bad size"}}"#, .server(400, "bad size")),
            (429, "", .quota), (503, "oops", .server(503, nil)),
        ]
        for (status, body, expected) in cases {
            do {
                _ = try await client(status, body).render(prompt: "", layoutPNG: Data(), apiKey: "k")
                XCTFail("expected \(expected)")
            } catch { XCTAssertEqual(error as? GeminiClient.Failure, expected) }
        }
    }
}
