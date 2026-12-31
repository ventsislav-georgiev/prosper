import Foundation

// #3411: what changes and holds values of the other program. The same types go over the wire of the memory tool (LabCall,
// LabReply, LabNews) and to the session of Process Lab (MemoryAsk, MemoryAnswer, MemoryNews).

/// One value to write.
package struct MemoryChange: Equatable, Sendable {
    /// Changes of one question; bytes of one of them; and new bytes of all of them, the expected ones are as many again.
    package static let most = 256, longest = 65_536, mostBytes = 1 << 18

    package let address: UInt64
    package let new: [UInt8]
    /// Written only while these still lie there. As many as `new`.
    package let expected: [UInt8]
    package init(address: UInt64, new: [UInt8], expected: [UInt8]) { (self.address, self.new, self.expected) = (address, new, expected) }

    package static func fits(_ list: [MemoryChange]) -> Bool {
        (1...most).contains(list.count) && list.allSatisfy { (1...longest).contains($0.new.count) && $0.expected.count == $0.new.count }
            && list.reduce(0) { $0 + $1.new.count } <= mostBytes   // 256 times 64 KB at most
    }
}

/// What became of one change.
package enum MemoryChanged: Equatable, Sendable {
    /// Read back. `old` is what lay there before.
    case written(old: [UInt8])
    /// Other bytes lie there than expected. Nothing was written.
    case otherBytes([UInt8])
    /// Nothing was written.
    case notWritable(MemoryObstacle)
    /// Written, and afterwards not all of the new bytes lie there: a part of a long value was not taken, or something outside the
    /// program writes there too. What lies there now; nil: it cannot be read any more.
    case notConfirmed(now: [UInt8]?)

    package init?(_ answer: WriteAnswer) {
        switch answer {
        case .written(let old): self = .written(old: old)
        case .changed(let now, false): self = .otherBytes(now)
        case .changed(let now, true): self = .notConfirmed(now: now)
        case .notWritable(let why): self = .notWritable(MemoryObstacle(why))
        case .notConfirmed: self = .notConfirmed(now: nil)
        case .gone: return nil
        }
    }

    /// Whether it can be the answer to this change at all.
    package func fits(_ change: MemoryChange) -> Bool {
        switch self {
        case .written(let old): old == change.expected
        case .otherBytes(let now): now.count == change.new.count && now != change.expected
        case .notWritable(let why): why != .notConfirmed
        case .notConfirmed(let now): now.map { $0.count == change.new.count } ?? true
        }
    }
}

/// Why a value could not be written, or is not held any more.
package enum MemoryObstacle: UInt8, Sendable, CaseIterable {
    case nothingThere = 1
    /// The page is not writable, and stays so.
    case protected
    case cannotBeRead
    /// macOS declined this write.
    case refused
    /// Of a held value: written, but other bytes lay there at once.
    case notConfirmed
    /// Its turn had not come when the person stopped changing.
    case stopped

    package init(_ obstacle: WriteObstacle) {
        self = switch obstacle {
        case .nothingThere: .nothingThere
        case .protected: .protected
        case .cannotBeRead: .cannotBeRead
        case .badLength, .refused: .refused
        }
    }
}

/// A value that is held: looked at ten times a second and put back. In between the program sees its own, so it is held near,
/// not locked.
package struct MemoryHold: Equatable, Sendable {
    package enum Way: Equatable, Sendable {
        case exactly
        /// Of a number: one that grew is the new one to hold, one that fell is put back.
        case onlyGrows(ValueType)
        /// The other way round.
        case onlyFalls(ValueType)
        /// #3457: only the bits that are on here, one byte of it for each byte held. The others are the program's own.
        case onlyBits([UInt8])
    }
    package static let most = 100, longest = 1024

    /// Prosper's own number of the row. The same one again takes the place of the row before.
    package let id: UInt32, address: UInt64
    package private(set) var bytes: [UInt8]
    package let way: Way
    package init(id: UInt32, address: UInt64, bytes: [UInt8], way: Way = .exactly) { (self.id, self.address, self.bytes, self.way) = (id, address, bytes, way) }

    package static func fits(_ rows: [MemoryHold]) -> Bool {
        (1...most).contains(rows.count) && Set(rows.map(\.id)).count == rows.count && rows.allSatisfy(\.fits)
    }
    private var fits: Bool {
        switch way {
        case .exactly: (1...Self.longest).contains(bytes.count)
        case .onlyGrows(let type), .onlyFalls(let type): bytes.count == type.size
        case .onlyBits(let mask): (1...Self.longest).contains(bytes.count) && mask.count == bytes.count && mask.contains { $0 != 0 }
        }
    }

    /// What has to be written over `now`; nil: nothing. Keeps a number that went the way it may.
    package mutating func wanted(over now: [UInt8]) -> [UInt8]? {
        guard now != bytes, now.count == bytes.count else { return nil }
        if case .onlyBits(let mask) = way {
            guard mask.count == now.count else { return nil }
            let new = now.indices.map { now[$0] & ~mask[$0] | bytes[$0] & mask[$0] }
            return new == now ? nil : new
        }
        let isKept = switch way {
        case .exactly, .onlyBits: false
        case .onlyGrows(let type): Self.isAbove(now, bytes, type)
        case .onlyFalls(let type): Self.isAbove(bytes, now, type)
        }
        if isKept { bytes = now }
        return isKept ? nil : bytes
    }

    /// Both as long as the type. What is not a number is above nothing.
    private static func isAbove(_ one: [UInt8], _ other: [UInt8], _ type: ValueType) -> Bool {
        func compare<T: BitwiseCopyable & Comparable>(_: T.Type) -> Bool {
            one.withUnsafeBytes { $0.loadUnaligned(as: T.self) } > other.withUnsafeBytes { $0.loadUnaligned(as: T.self) }
        }
        return switch type {
        case .int8: compare(Int8.self)
        case .uint8: compare(UInt8.self)
        case .int16: compare(Int16.self)
        case .uint16: compare(UInt16.self)
        case .int32: compare(Int32.self)
        case .uint32: compare(UInt32.self)
        case .int64: compare(Int64.self)
        case .uint64: compare(UInt64.self)
        case .float: compare(Float.self)
        case .double: compare(Double.self)
        }
    }
}

/// How the question whether the opened program may be changed too ended.
package enum MemoryMayChange: UInt8, Sendable, CaseIterable { case yes = 1, no, takenBack }

extension MemoryChange: SizesOnly { package var sizes: String { "\(new.count) bytes, expected \(expected.count)" } }
extension MemoryChanged: SizesOnly {
    package var sizes: String {
        switch self {
        case .written(let old): "written, old \(old.count) bytes"
        case .otherBytes(let now): "other bytes, \(now.count)"
        case .notWritable(let why): "not writable, \(why)"
        case .notConfirmed(let now): "not confirmed, " + (now.map { "now \($0.count) bytes" } ?? "gone")
        }
    }
}
extension MemoryHold: SizesOnly { package var sizes: String { "\(bytes.count) bytes, \(way)" } }
