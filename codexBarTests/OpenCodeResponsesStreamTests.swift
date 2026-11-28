import Foundation
import XCTest

final class OpenCodeResponsesStreamTests: XCTestCase {
    func testOnlyCompleteTerminalJSONReceivesMissingDelimiter() async throws {
        for type in ["response.completed", "response.incomplete", "response.failed"] {
            let frame = "event: \(type)\r\ndata: {\"type\":\"\(type)\",\"response\":{\"id\":\"resp_test\"}}"
            let chunks = [String(frame.prefix(9)), String(frame.dropFirst(9)), "\r", "\n"]
            let repaired = try await forward(chunks)
            XCTAssertEqual(repaired, chunks + ["\n\n"])
            let framed = chunks + ["\r", "\n"]
            let unchanged = try await forward(framed)
            XCTAssertEqual(unchanged, framed)
        }
        for tail in [#"data: {"type":"response.completed","response":"#, "data: [DONE]\n\n",
                     #"data: {"type":"response.output_text.delta","delta":"response.completed"}"#] {
            let output = try await forward([tail])
            XCTAssertEqual(output, [tail])
        }
    }

    private func forward(_ chunks: [String]) async throws -> [String] {
        let upstream = AsyncThrowingStream<Data, Error> { writer in
            for chunk in chunks { writer.yield(Data(chunk.utf8)) }
            writer.finish()
        }
        var output: [String] = []
        for try await chunk in OpenCodeResponsesStream.forward(upstream) {
            output.append(String(decoding: chunk, as: UTF8.self))
        }
        return output
    }
}
