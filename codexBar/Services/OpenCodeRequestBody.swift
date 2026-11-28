import Foundation
import ImageIO
import UniformTypeIdentifiers

enum OpenCodeRequestBody {
    static let limit = 16_000_000
    struct TooLarge: Error {}

    static func prepare(_ body: Data, limit: Int = limit) throws -> Data {
        guard body.count > limit else { return body }
        guard var object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { throw TooLarge() }
        let options: JSONSerialization.WritingOptions = [.withoutEscapingSlashes]
        let compact = try JSONSerialization.data(withJSONObject: object, options: options)
        if compact.count <= limit { return compact }

        guard var input = object["input"] as? [Any] else { throw TooLarge() }
        var images: [(item: Int, field: String, part: Int, url: String, prefix: String)] = []
        let prefixes = ["data:image/png;base64,", "data:image/jpeg;base64,", "data:image/webp;base64,"]
        for (index, value) in input.enumerated() {
            guard let item = value as? [String: Any] else { continue }
            let type = item["type"] as? String
            let field = type == "function_call_output" || type == "custom_tool_call_output" ? "output" : "content"
            guard let parts = item[field] as? [[String: Any]] else { continue }
            for (part, content) in parts.enumerated() where content["type"] as? String == "input_image" {
                guard let url = content["image_url"] as? String,
                      let prefix = prefixes.first(where: { url.hasPrefix($0) }) else { continue }
                images.append((index, field, part, url, prefix))
            }
        }
        let imageBytes = images.reduce(0) { $0 + $1.url.utf8.count }
        let available = min(limit / 2, limit - (compact.count - imageBytes))
        guard available > 0, imageBytes > 0 else { throw TooLarge() }
        for image in images {
            // Reserve the data URL header and base64 padding before allocating binary bytes.
            let share = Int(Double(image.url.utf8.count) / Double(imageBytes) * Double(available))
            let budget = (share - 32) / 4 * 3
            guard budget > 0, let data = Data(base64Encoded: String(image.url.dropFirst(image.prefix.count))),
                  let url = autoreleasepool(invoking: { encodedImage(data, budget: budget) }),
                  var item = input[image.item] as? [String: Any],
                  var parts = item[image.field] as? [[String: Any]] else { continue }
            parts[image.part]["image_url"] = url
            item[image.field] = parts
            input[image.item] = item
        }
        object["input"] = input
        let result = try JSONSerialization.data(withJSONObject: object, options: options)
        guard result.count <= limit else { throw TooLarge() }
        return result
    }

    /// Some OpenCode backends require tool outputs to be strings. Use this representation
    /// only after that validation failure, keeping image attachments with their tool group.
    static func repairingToolOutputs(_ body: Data) throws -> Data? {
        guard var object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let input = object["input"] as? [Any] else { return nil }
        var history: [Any] = []
        var attachments: [[String: Any]] = []
        var pendingCalls: Set<String> = []
        var changed = false
        func flushAttachments() {
            guard !attachments.isEmpty else { return }
            history.append(["type": "message", "role": "user", "content": attachments] as [String: Any])
            attachments.removeAll()
        }
        for value in input {
            let item = value as? [String: Any]
            let type = item?["type"] as? String
            guard type == "function_call_output" || type == "custom_tool_call_output" else {
                if type == "function_call" || type == "custom_tool_call" {
                    if let id = item?["call_id"] as? String { pendingCalls.insert(id) }
                } else if type != "reasoning" {
                    flushAttachments()
                }
                history.append(value)
                continue
            }
            guard var item, let callID = item["call_id"] as? String else {
                history.append(value)
                continue
            }
            defer {
                if pendingCalls.remove(callID) != nil && pendingCalls.isEmpty { flushAttachments() }
            }
            guard let parts = item["output"] as? [[String: Any]],
                  parts.allSatisfy({ part in
                      switch part["type"] as? String {
                      case "input_text": return part["text"] is String
                      case "input_image": return part["image_url"] is String
                      default: return false
                      }
                  }) else { history.append(value); continue }
            var lines: [String] = []
            for part in parts {
                if let text = part["text"] as? String {
                    lines.append(text)
                } else {
                    let label = "Image from tool result " + callID
                    lines.append("[" + label + "]")
                    attachments.append(["type": "input_text", "text": label])
                    attachments.append(part)
                }
            }
            item["output"] = lines.joined(separator: "\n")
            history.append(item)
            changed = true
        }
        guard changed else { return nil }
        flushAttachments()
        object["input"] = history
        return try prepare(JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]))
    }

    private static func encodedImage(_ data: Data, budget: Int) -> String? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let alpha = properties[kCGImagePropertyHasAlpha] as? Bool == true
        let type: UTType = alpha ? .png : .jpeg
        var dimension = max(width, height)
        while dimension > 0 {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: dimension,
                kCGImageSourceCreateThumbnailWithTransform: true,
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            let result = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(result, type.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { return nil }
            if result.length <= budget {
                return "data:image/\(alpha ? "png" : "jpeg");base64," + (result as Data).base64EncodedString()
            }
            dimension = Int(Double(dimension) * min(0.8, sqrt(Double(budget) / Double(result.length))))
        }
        return nil
    }
}
