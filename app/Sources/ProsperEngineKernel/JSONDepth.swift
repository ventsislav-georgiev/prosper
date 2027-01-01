import Foundation

/// How deep the arrays and objects of a JSON text stand in each other, looked at before a decoder goes one call deeper for
/// each. The one count for the targets that do not link Lua: ctl's requests (ControlDepth, #1819) and, #3605, dch's session
/// rows. LuaRuntime.depth(ofJSON:) is the same count for a script's text and an extension's. On raw bytes and not generic,
/// so it is as fast when another target calls it.
package enum JSONDepth {
    /// #3605: the levels of a list of session rows. Foundation takes up to 1,280 bytes of stack a level: these take 80 KB,
    /// its own 512 levels would not fit a thread of 512 KB. dch's own rows nest under 10. The extensions read the same rows
    /// with the same number (ScriptJSON.outside).
    package static let outside = 64

    /// Whether `bytes` nest `[` and `{` deeper than `limit`, counting only outside JSON strings (backslash escapes
    /// honoured). One pass, no allocation, no recursion. A stray closer never takes the count below zero, so it
    /// cannot buy extra depth for what follows.
    package static func exceeds(_ bytes: UnsafeRawBufferPointer, limit: Int) -> Bool {
        var depth = 0, inString = false, escaped = false
        for b in bytes {
            if inString {
                if escaped { escaped = false } else if b == UInt8(ascii: "\\") { escaped = true } else if b == UInt8(ascii: "\"") { inString = false }
            } else if b == UInt8(ascii: "\"") {
                inString = true
            } else if b == UInt8(ascii: "[") || b == UInt8(ascii: "{") {
                depth += 1
                if depth > limit { return true }
            } else if (b == UInt8(ascii: "]") || b == UInt8(ascii: "}")) && depth > 0 {
                depth -= 1
            }
        }
        return false
    }

    /// The value of a text another program wrote, looked at where it lies; nil when it nests deeper than `outside`, as for
    /// broken JSON, so each caller does for it what it does for that. nil for a NUL too: no JSON has one, and Foundation
    /// would take the bytes for UTF-16 or UTF-32, where the count says too little.
    package static func object(_ data: Data, options: JSONSerialization.ReadingOptions = []) -> Any? {
        fits(data) ? try? JSONSerialization.jsonObject(with: data, options: options) : nil
    }

    /// #3606: the same look, then the caller's decoder; a text that does not pass throws what broken JSON throws.
    package static func decode<T: Decodable>(_ type: T.Type, from data: Data, with decoder: JSONDecoder = JSONDecoder()) throws -> T {
        guard fits(data) else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "empty, a NUL, or nested too deep"))
        }
        return try decoder.decode(type, from: data)
    }

    private static func fits(_ data: Data) -> Bool {
        data.withUnsafeBytes { bytes in
            guard let start = bytes.baseAddress else { return false }
            return memchr(start, 0, bytes.count) == nil && !exceeds(bytes, limit: outside)
        }
    }
}
