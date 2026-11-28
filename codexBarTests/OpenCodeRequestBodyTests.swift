import ImageIO
import UniformTypeIdentifiers
import XCTest

final class OpenCodeRequestBodyTests: XCTestCase {
    func testLargeInlineImagesShareBudgetAcrossMessageAndToolOutput() throws {
        let width = 256
        var state = UInt32(42)
        let pixels = Data((0..<(width * width * 3)).map { _ in
            state = state &* 1_664_525 &+ 1_013_904_223
            return UInt8(state >> 24)
        })
        let provider = try XCTUnwrap(CGDataProvider(data: pixels as CFData))
        let image = try XCTUnwrap(CGImage(width: width, height: width, bitsPerComponent: 8, bitsPerPixel: 24,
            bytesPerRow: width * 3, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: [],
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let png = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        let url = "data:image/png;base64," + (png as Data).base64EncodedString()
        let part = ["type": "input_image", "image_url": url, "detail": "original"]
        let caption = ["type": "input_text", "text": "tool screenshot"]
        let input: [[String: Any]] = [
            ["role": "user", "content": [part]],
            ["type": "function_call_output", "call_id": "call_1", "output": [caption, part]],
        ]
        // Non-image fields consume most of the available wire budget.
        let instructions = String(repeating: "页", count: 40_000)
        let raw = try JSONSerialization.data(withJSONObject: ["instructions": instructions, "input": input])
        XCTAssertEqual(try OpenCodeRequestBody.prepare(raw), raw)
        let body = try OpenCodeRequestBody.prepare(raw, limit: 200_000)
        XCTAssertLessThanOrEqual(body.count, 200_000)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(object["instructions"] as? String, instructions)
        let result = try XCTUnwrap(object["input"] as? [[String: Any]])
        XCTAssertEqual(result[1]["call_id"] as? String, "call_1")
        let output = try XCTUnwrap(result[1]["output"] as? [[String: String]])
        XCTAssertEqual(output.first, caption)
        let content = try XCTUnwrap(result[0]["content"] as? [[String: String]])
        for item in [content[0], output[1]] {
            XCTAssertEqual(item["detail"], "original")
            let encoded = try XCTUnwrap(item["image_url"]?.split(separator: ",").last)
            XCTAssertLessThanOrEqual(encoded.count, 50_000)
            let data = try XCTUnwrap(Data(base64Encoded: String(encoded)))
            let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
            XCTAssertNotNil(CGImageSourceCreateImageAtIndex(source, 0, nil))
        }
    }

    func testImageFollowsItsParallelResultsBeforeNextToolCall() throws {
        let call: (String) -> [String: Any] = { ["type": "function_call", "name": "lookup", "call_id": $0, "arguments": "{}"] }
        let input: [[String: Any]] = [
            call("a"), call("b"),
            ["type": "function_call_output", "call_id": "a", "output": [["type": "input_image", "image_url": "https://example.invalid/image.png"]]],
            ["type": "function_call_output", "call_id": "b", "output": "ok"],
            call("c"),
        ]
        let body = try JSONSerialization.data(withJSONObject: ["input": input])
        let repaired = try XCTUnwrap(OpenCodeRequestBody.repairingToolOutputs(body))
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: repaired) as? [String: Any])
        let result = try XCTUnwrap(object["input"] as? [[String: Any]])
        XCTAssertEqual(result.map { $0["type"] as? String },
                       ["function_call", "function_call", "function_call_output", "function_call_output", "message", "function_call"])
        XCTAssertNil(try OpenCodeRequestBody.repairingToolOutputs(repaired))
    }

    func testExactLimitPreservesBytesAndOversizedTextIsRejected() throws {
        let raw = Data(#"{"input":"问题"}"#.utf8)
        XCTAssertEqual(try OpenCodeRequestBody.prepare(raw, limit: raw.count), raw)
        XCTAssertThrowsError(try OpenCodeRequestBody.prepare(raw, limit: raw.count - 1)) {
            XCTAssertTrue($0 is OpenCodeRequestBody.TooLarge)
        }
    }

}
