import Foundation
import ProcessMemoryRestore
import ProsperAppStageCore

// #3363: what lies in the pipe of the clean-up process holds bytes and places of another program. Written out it is a count, as
// with MarkSizesOnly of ProcessMemoryRestore, which only that target sees.

extension MarkBytes: CustomReflectable, CustomStringConvertible, CustomDebugStringConvertible {
    package var description: String { "MarkBytes(\(count) bytes)" }
    package var debugDescription: String { description }
    package var customMirror: Mirror { Mirror(self, children: ["sizes": "\(count) bytes"]) }
}

extension MarkDecoder: CustomReflectable, CustomStringConvertible, CustomDebugStringConvertible {
    package var description: String { "MarkDecoder(\(isEmpty ? "empty" : "a part of a word"))" }
    package var debugDescription: String { description }
    package var customMirror: Mirror { Mirror(self, children: ["sizes": isEmpty ? "empty" : "a part of a word"]) }
}
