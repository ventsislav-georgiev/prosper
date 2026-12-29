import Foundation

/// #3199: the one form of every answer that carries data. Four numbers of 4 bytes, little end first: format, count of
/// entries, cut (0 or 1), length of the rest. Then the entries, each with its length in 4 bytes before it. What an entry
/// holds is the call's matter.
package enum HelperFrame {
    package static let format: UInt32 = 1
    static let head = 16

    package struct Writer {
        private let limits: HelperLimits
        private var body: [UInt8] = []
        private var count = 0
        /// Something is missing at the end.
        package private(set) var isCut = false

        package init(_ limits: HelperLimits) { self.limits = limits }

        /// false: it does not fit any more, and from here on nothing does, so that no entry is missing in the middle.
        package mutating func add(_ entry: UnsafeRawBufferPointer) -> Bool {
            guard !isCut, count < limits.entries, entry.count <= limits.bytes - body.count - 4 else { isCut = true; return false }
            HelperFrame.put(UInt32(entry.count), &body)
            body.append(contentsOf: entry)
            count += 1
            return true
        }

        /// The source itself ended early.
        package mutating func cut() { isCut = true }

        package var data: Data {
            var all: [UInt8] = []
            all.reserveCapacity(HelperFrame.head + body.count)
            for number in [HelperFrame.format, UInt32(count), isCut ? 1 : 0, UInt32(body.count)] { HelperFrame.put(number, &all) }
            return Data(all + body)
        }
    }

    package struct Answer: Sendable, Equatable {
        package let entries: [Data]
        package let isCut: Bool
    }

    /// Every byte may be wrong. The count is believed only as far as the caps and the bytes that are there allow, before
    /// anything is made for it. nil: this is not such an answer, or more than the call may give.
    package static func read(_ data: Data, _ limits: HelperLimits) -> Answer? {
        data.withUnsafeBytes { bytes in
            guard bytes.count >= head, number(bytes, 0) == format else { return nil }
            let count = Int(number(bytes, 4)), cut = number(bytes, 8), length = Int(number(bytes, 12))
            guard cut <= 1, length == bytes.count - head, length <= limits.bytes,
                  count <= limits.entries, count <= length / 4 else { return nil }
            var entries: [Data] = []
            entries.reserveCapacity(count)
            var at = head
            for _ in 0..<count {
                guard bytes.count - at >= 4 else { return nil }
                let size = Int(number(bytes, at))
                at += 4
                guard size <= bytes.count - at else { return nil }
                entries.append(Data(bytes[at..<at + size]))
                at += size
            }
            guard at == bytes.count else { return nil }
            return Answer(entries: entries, isCut: cut == 1)
        }
    }

    /// The caller has checked that 4 bytes are there.
    private static func number(_ bytes: UnsafeRawBufferPointer, _ at: Int) -> UInt32 {
        UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: at, as: UInt32.self))
    }

    private static func put(_ number: UInt32, _ bytes: inout [UInt8]) {
        withUnsafeBytes(of: number.littleEndian) { bytes.append(contentsOf: $0) }
    }
}
