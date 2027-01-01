import Foundation

// #3564: which kinds of texts a look keeps, and which kinds of memory it goes through.

/// The forms a text can have. One that is off is only not kept (MemoryTextFinder).
package struct TextForms: OptionSet, Sendable {
    package let rawValue: UInt8
    package init(rawValue: UInt8) { self.rawValue = rawValue }
    /// ASCII is part of it.
    package static let utf8 = TextForms(rawValue: 1), utf16 = TextForms(rawValue: 2)
    package static let all: TextForms = [.utf8, .utf16]

    func has(_ form: TextForm) -> Bool {
        switch form {
        case .utf8: contains(.utf8)
        case .utf16: contains(.utf16)
        }
    }
}

/// Whose memory it is. Every region is of exactly one kind (MemoryKindWalk).
package struct MemoryKinds: OptionSet, Sendable {
    package let rawValue: UInt8
    package init(rawValue: UInt8) { self.rawValue = rawValue }
    /// What the program made itself: heap, stacks, all without a file behind it that no other program shares.
    package static let own = MemoryKinds(rawValue: 1)
    /// Code and data of the program, of its libraries and of the system's.
    package static let libraries = MemoryKinds(rawValue: 2)
    /// The rest: mapped files and memory shared with other programs.
    package static let mapped = MemoryKinds(rawValue: 4)
    package static let all: MemoryKinds = [.own, .libraries, .mapped]

    /// For a person: a sentence for each kind that is off. nil: none is.
    package var leftOut: String? {
        let rows: [(MemoryKinds, String)] = [(.own, "Memory of its own was left out."), (.libraries, "Libraries were left out."), (.mapped, "Mapped files and shared memory were left out.")]
        let off = rows.filter { !contains($0.0) }.map(\.1)
        return off.isEmpty ? nil : off.joined(separator: " ")
    }
}

/// Says of each entry of a map, given lowest first and none left out, of which kind it is.
///
/// The kernel says whether a file is behind it, whether others share it and where in the file it begins. It does not say which file. So
/// a library is known by its code, which can be executed, and by what follows: the loader lays all parts of a library one behind the
/// other. Between them may lie one region without a file, the variables that begin as zero: they are the program's own.
///
/// Two things it cannot know. A private mapping of a file right behind a library counts as part of it, unless it is read only and begins
/// at the start of its file behind a part that does not. And a changed page of a private mapping counts as its file, as the whole region does.
struct MemoryKindWalk {
    /// Where the last part of a library ends. 0: no library is open.
    private var end: UInt64 = 0
    /// It can be written, so zeros may follow.
    private var isData = false
    /// It can only be read and begins further on in its file, as the last part of a library does.
    private var isInside = false

    mutating func take(_ entry: MapEntry, _ range: Range<UInt64>) -> MemoryKinds {
        let follows = end > 0 && range.lowerBound == end
        let canWrite = entry.protection & VM_PROT_WRITE != 0, canRun = entry.protection & VM_PROT_EXECUTE != 0
        func library() -> MemoryKinds {
            (end, isData, isInside) = (range.upperBound, canWrite, entry.isBacked && !canWrite && !canRun && entry.offset > 0)
            return .libraries
        }
        // The libraries of the system, also their parts in the program's own map.
        if entry.isSubmap || entry.depth > 0 || entry.isOfSharedCache { return library() }
        if entry.isShared {
            end = 0
            return .mapped
        }
        guard entry.isBacked else {
            end = follows && isData ? range.upperBound : 0
            (isData, isInside) = (false, true)
            return .own
        }
        if canRun || follows && (canWrite || entry.offset > 0 || !isInside) { return library() }
        end = 0
        return .mapped
    }
}
