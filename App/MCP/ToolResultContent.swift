// ABOUTME: Turns the JSON value a tool returns into MCP result content: text, image or audio.
// ABOUTME: Images and audio travel inside a Value as base64 data: URLs, because a Value holds only JSON.

import Foundation
import MCP

extension Value {
    /// Wraps binary tool output as a base64 `data:` URL string.
    static func dataURL(mimeType: String, _ data: Data) -> Value {
        .string("data:\(mimeType);base64,\(data.base64EncodedString())")
    }
}

extension CallTool.Result {
    /// The result for a tool's return value. `data:` URLs of images and audio become typed
    /// content; everything else is JSON text.
    init(toolValue value: Value) throws {
        if let (mimeType, data) = Self.parseDataURL(value) {
            if mimeType.hasPrefix("image/") {
                self.init(content: [.image(data, mimeType: mimeType)])
                return
            }
            if mimeType.hasPrefix("audio/") {
                self.init(content: [.audio(data, mimeType: mimeType)])
                return
            }
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let text = String(decoding: try encoder.encode(value), as: UTF8.self)
        self.init(content: [.text(text)])
    }

    static func toolError(_ message: String) -> CallTool.Result {
        CallTool.Result(content: [.text(message)], isError: true)
    }

    private static func parseDataURL(_ value: Value) -> (mimeType: String, data: Data)? {
        let scheme = "data:"
        let marker = ";base64,"
        guard case .string(let string) = value, string.hasPrefix(scheme),
            let markerRange = string.range(of: marker),
            let data = Data(base64Encoded: String(string[markerRange.upperBound...]))
        else { return nil }
        let mimeType = string[string.index(string.startIndex, offsetBy: scheme.count)..<markerRange.lowerBound]
        return (String(mimeType), data)
    }
}
