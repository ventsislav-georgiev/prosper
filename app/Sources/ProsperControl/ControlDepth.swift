import Foundation
import ProsperEngineKernel

/// #1819: ControlJSON decodes recursively, one stack frame chain per nesting level, and requests decode on a small
/// cooperative-pool stack; a few KB of `[[[[...` overflowed it. Callers refuse anything deeper than `limit` before
/// any decoder sees it.
package enum ControlDepth {
    package static let limit = 32

    /// Whether `bytes` nest deeper than `limit`: JSONDepth's count (#3605: one count for ctl and dch's rows).
    package static func exceeds<C: Collection>(_ bytes: C, limit: Int = limit) -> Bool where C.Element == UInt8 {
        bytes.withContiguousStorageIfAvailable { JSONDepth.exceeds(UnsafeRawBufferPointer($0), limit: limit) }
            ?? Array(bytes).withUnsafeBytes { JSONDepth.exceeds($0, limit: limit) }
    }

    package static var message: String { "bad request: JSON nested deeper than \(limit) levels" }
}
