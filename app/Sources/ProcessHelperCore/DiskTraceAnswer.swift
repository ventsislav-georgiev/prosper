import Foundation

/// #3666: why a run of the disk trace ended. The name goes into the log, the number of the first three to the app.
package enum DiskTraceWhy: UInt32, Sendable, CaseIterable {
    /// The tool ended by itself.
    case ended = 1
    /// It ended, and somebody else has the trace now.
    case busy = 2
    /// No question came for too long.
    case silent = 3
    case asked, left, switchedOff, otherPerson
}

/// #3666: one answer to `diskTrace`, as a HelperFrame of exactly two entries: the end (8 bytes, 0: it goes on) with the count of
/// lines that were left out since the last answer (8 bytes), and the text. The text is whole lines of Apple's tool and NOT TO BE
/// TRUSTED: whoever names a file writes a part of it. Nobody here looks into it.
package struct DiskTraceAnswer: Sendable, Equatable {
    /// Bytes of text that wait for a question, and of one line.
    package static let most = 4 << 20, longest = 64 << 10
    static let head = 16

    package let end: DiskTraceWhy?
    package let lost: UInt64
    package let text: Data

    /// For the helper. `text` is never more than `most`.
    package static func data(end: DiskTraceWhy?, lost: UInt64, text: [UInt8]) -> Data {
        var frame = HelperFrame.Writer(HelperCall.Name.diskTrace.limits)
        _ = [UInt64(end?.rawValue ?? 0).littleEndian, lost.littleEndian].withUnsafeBytes { frame.add($0) }
        _ = text.withUnsafeBytes { frame.add($0) }
        return frame.data
    }

    /// Every byte may be wrong. nil: no such answer, also when it is cut anywhere.
    init?(_ answer: HelperFrame.Answer) {
        guard !answer.isCut, answer.entries.count == 2, answer.entries[0].count == Self.head, answer.entries[1].count <= Self.most else { return nil }
        let (end, lost) = answer.entries[0].withUnsafeBytes {
            (UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)), UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self)))
        }
        let why = UInt32(exactly: end).flatMap(DiskTraceWhy.init)
        guard end == 0 || why != nil, answer.entries[1].last.map({ $0 == 10 }) ?? true else { return nil }
        (self.end, self.lost, text) = (why, lost, answer.entries[1])
    }
}

extension HelperFrame.Answer {
    /// As an answer to `diskTrace`.
    package var disk: DiskTraceAnswer? { DiskTraceAnswer(self) }
}
