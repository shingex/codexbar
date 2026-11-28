import Foundation
import OSLog

/// Observes the upstream framing without delaying delivery of any network chunk.
nonisolated enum OpenCodeResponsesStream {
    private static let logger = Logger(subsystem: "lzl.codexbar", category: "OpenCodeSSE")

    static func forward(_ source: AsyncThrowingStream<Data, Error>) -> AsyncThrowingStream<Data, Error> {
        let reader = Reader(source)
        return AsyncThrowingStream(unfolding: { try await reader.next() })
    }

    nonisolated private final class Reader {
        var iterator: AsyncThrowingStream<Data, Error>.Iterator
        var frame = Data()
        var oversized = false
        var lineHasContent = false
        var ended = false
        var terminal: String?

        init(_ source: AsyncThrowingStream<Data, Error>) { iterator = source.makeAsyncIterator() }

        func next() async throws -> Data? {
            guard !ended else { return nil }
            do {
                if let chunk = try await iterator.next() {
                    observe(chunk)
                    return chunk
                }
            } catch {
                ended = true
                if !Task.isCancelled {
                    logger.info("OpenCode stream transport error: \((error as NSError).code, privacy: .public)")
                }
                throw error
            }
            ended = true
            try Task.checkCancellation()
            if !oversized, let kind = Self.terminalType(frame) {
                logger.info("Restored final SSE delimiter for \(kind, privacy: .public)")
                return Data("\n\n".utf8)
            }
            if terminal == nil {
                logger.notice("OpenCode SSE reached EOF without a recognized terminal event")
            }
            return nil
        }

        private func observe(_ chunk: Data) {
            var start = chunk.startIndex
            while start < chunk.endIndex {
                let newline = chunk[start...].firstIndex(of: 10)
                let end = newline ?? chunk.endIndex
                let fragment = chunk[start..<end]
                if !oversized {
                    if frame.count + fragment.count < 2 * 1024 * 1024 {
                        frame.append(contentsOf: fragment)
                        if newline != nil { frame.append(10) }
                    } else {
                        oversized = true
                        frame.removeAll(keepingCapacity: false)
                    }
                }
                if !lineHasContent { lineHasContent = fragment.contains { $0 != 13 } }
                guard let newline else { return }
                if !lineHasContent {
                    if !oversized, let kind = Self.terminalType(frame) { terminal = kind }
                    frame.removeAll(keepingCapacity: true)
                    oversized = false
                }
                lineHasContent = false
                start = chunk.index(after: newline)
            }
        }

        private static func terminalType(_ frame: Data) -> String? {
            guard frame.range(of: Data("response.completed".utf8)) != nil ||
                  frame.range(of: Data("response.failed".utf8)) != nil ||
                  frame.range(of: Data("response.incomplete".utf8)) != nil else { return nil }
            let payload = String(decoding: frame, as: UTF8.self).components(separatedBy: .newlines)
                .filter { $0.hasPrefix("data:") }.map { $0.dropFirst(5) }.joined(separator: "\n")
            guard let event = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any],
                  let type = event["type"] as? String,
                  ["response.completed", "response.failed", "response.incomplete"].contains(type),
                  event["response"] is [String: Any] else { return nil }
            return type
        }
    }
}
