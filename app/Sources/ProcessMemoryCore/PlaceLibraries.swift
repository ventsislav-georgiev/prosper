import Foundation

/// #3165: a file a program has loaded, as the caller found it.
public struct PlaceEntry: Equatable, Sendable {
    public let name: String
    public let path: String
    public let start: UInt64
    public let size: UInt64
    /// The program itself, not one of its libraries.
    public let isProgram: Bool

    public init(name: String, path: String, start: UInt64, size: UInt64, isProgram: Bool = false) {
        (self.name, self.path, self.start, self.size, self.isProgram) = (name, path, start, size, isProgram)
    }

    /// The path with the name as its last part.
    var full: String {
        let scalars = path.unicodeScalars
        guard let slash = scalars.lastIndex(of: "/") else { return name }
        return String(scalars[...slash]) + name
    }
}

/// What a place holds of a library: nothing but what its text says, so the text alone gives the same place again.
public enum PlaceLibrary: Hashable, Sendable {
    /// Whatever its file is called now.
    case program
    /// The name, or as many folders before it as tell it apart: "libfoo.dylib", "Tools/libfoo.dylib".
    case named(String)
}

/// Why a row has no address now.
public enum PlaceFault: Error, Equatable, CaseIterable, Sendable {
    case notLoaded
    /// More than one loaded library fits what the row says. None is taken.
    case severalLibraries
    /// The row above is a group, has no address itself, or there is none.
    case noParentAddress
    /// Before the first or after the last address, the whole value counted.
    case pastEnd
    /// A pointer row, or one that counts from it, before the pointers were followed.
    case notFollowed
    /// The pointer of this step could not be read, or it leads nowhere. 1 for the first.
    case step(Int)

    /// One of each.
    public static let allCases: [PlaceFault] = [.notLoaded, .severalLibraries, .noParentAddress, .pastEnd, .notFollowed, .step(1)]
}

/// What a place was last worked out to.
public enum PlaceState: Equatable, Sendable {
    case at(UInt64)
    case nowhere(PlaceFault)
}

/// The libraries of one program at one moment.
///
/// Where entries overlap, the one that begins last is found, and of two with the same start the one named first; an
/// entry without a size is found by its name only, and one that runs over the last address ends there.
public struct PlaceLibraries: Sendable, CustomStringConvertible {
    private struct Stretch: Sendable {
        let start: UInt64
        let last: UInt64
        let entry: Int
    }

    public let entries: [PlaceEntry]
    /// Another number means another list.
    public let number: UInt64
    /// In order, none over another.
    private let stretches: [Stretch]
    private let byLastPart: [String: [Int]]
    private let fulls: [String]
    private let programs: [Int]

    public init(_ entries: [PlaceEntry], number: UInt64) {
        self.entries = entries
        self.number = number
        fulls = entries.map(\.full)
        byLastPart = Dictionary(grouping: entries.indices) { [fulls] in Self.lastPart(fulls[$0]) }
        programs = entries.indices.filter { entries[$0].isProgram }
        stretches = Self.stretches(entries)
    }

    /// Never the names or paths: this may end in a log.
    public var description: String { "\(entries.count) libraries" }

    // MARK: By address

    public func entry(at address: UInt64) -> PlaceEntry? { index(at: address).map { entries[$0] } }

    /// Library plus offset, or the number itself outside of all libraries and where no text could tell the library
    /// from another one. For the plain number take `.address(address)`.
    public func place(of address: UInt64) -> KeptPlace {
        guard let index = index(at: address), let library = library(index),
              let offset = PlaceDistance(exactly: Int128(address) - Int128(entries[index].start)) else {
            return .address(address)
        }
        return .library(library, offset)
    }

    func index(at address: UInt64) -> Int? {
        var low = 0, high = stretches.count
        while low < high {
            let middle = low + (high - low) / 2
            if stretches[middle].start <= address { low = middle + 1 } else { high = middle }
        }
        guard low > 0, stretches[low - 1].last >= address else { return nil }
        return stretches[low - 1].entry
    }

    private static func stretches(_ entries: [PlaceEntry]) -> [Stretch] {
        // Of equal starts the first in the list is laid on top, so it comes last.
        let order = entries.indices.filter { entries[$0].size > 0 }.sorted {
            (entries[$0].start, $1) < (entries[$1].start, $0)
        }
        var result: [Stretch] = [], open: [(entry: Int, last: UInt64)] = [], at: UInt64 = 0
        /// Up to, but without, `end`; nil: to the last address.
        func close(before end: UInt64?) {
            while let top = open.last, end.map({ at < $0 }) ?? true {
                if top.last >= at {
                    let last = end.map { min(top.last, $0 - 1) } ?? top.last
                    result.append(Stretch(start: at, last: last, entry: top.entry))
                    guard last < .max else { return open = [] }
                    at = last + 1
                }
                if top.last < at { open.removeLast() }
            }
        }
        for index in order {
            let entry = entries[index]
            close(before: entry.start)
            let (last, over) = entry.start.addingReportingOverflow(entry.size - 1)
            open.append((index, over ? .max : last))
            at = entry.start
        }
        close(before: nil)
        return result
    }

    // MARK: By name

    /// Where the library starts.
    public func start(of library: PlaceLibrary) throws(PlaceFault) -> UInt64 { entries[try index(of: library)].start }

    public func entry(of library: PlaceLibrary) throws(PlaceFault) -> PlaceEntry { entries[try index(of: library)] }

    /// The whole path, for where a person asked to see it. Private: it can hold the name of a person's folder.
    public func path(of library: PlaceLibrary) -> String? {
        do { return entries[try index(of: library)].path } catch { return nil }
    }

    /// A name never means the program itself: that is `.program`.
    private func index(of library: PlaceLibrary) throws(PlaceFault) -> Int {
        let found = switch library {
        case .program: programs
        case .named(let text): fitting(text).filter { !entries[$0].isProgram }
        }
        guard let first = found.first else { throw .notLoaded }
        guard found.count == 1 else { throw .severalLibraries }
        return first
    }

    /// The library that typed text means, the program under its file name too. Nil: none.
    func library(typed text: String) throws(PlaceFault) -> PlaceLibrary? {
        let found = fitting(text)
        guard let first = found.first else { return nil }
        guard found.count == 1 else { throw .severalLibraries }
        return entries[first].isProgram ? .program : .named(text)
    }

    func hasLibrary(typed text: String) -> Bool { !fitting(text).isEmpty }

    /// Every entry whose name, with as many folders as the text has, is the text.
    private func fitting(_ text: String) -> [Int] {
        (byLastPart[Self.lastPart(text)] ?? []).filter { fulls[$0] == text || fulls[$0].hasSuffix("/" + text) }
    }

    /// The shortest text that means this entry and no other.
    private func library(_ index: Int) -> PlaceLibrary? {
        if entries[index].isProgram { return programs.count == 1 ? .program : nil }
        let scalars = fulls[index].unicodeScalars
        var from = scalars.endIndex
        while true {
            let slash = scalars[..<from].lastIndex(of: "/")
            let text = slash.map { String(scalars[scalars.index(after: $0)...]) } ?? fulls[index]
            // Room for the offsets and for quotes.
            guard text.unicodeScalars.count < PlaceReader.lengthLimit / 2 - 40 else { return nil }
            if fitting(text) == [index] { return .named(text) }
            guard let slash else { return nil }
            from = slash
        }
    }

    static func lastPart(_ text: String) -> String {
        let scalars = text.unicodeScalars
        return scalars.lastIndex(of: "/").map { String(scalars[scalars.index(after: $0)...]) } ?? text
    }

    // MARK: Nearly right

    /// The one loaded name that is clearly nearest to a mistyped one, as it has to be typed. Nil when two are as near,
    /// or none is near.
    func nearest(to text: String) -> String? {
        let typed = Array(text.lowercased())
        guard (3...80).contains(typed.count) else { return nil }
        let allowed = min(3, max(1, typed.count / 4))
        var best = allowed + 1, found: String?, isAlone = false
        for (at, name) in ([PlaceText.program] + entries.map(\.name)).enumerated() where at > 0 || !programs.isEmpty {
            guard abs(name.count - typed.count) <= allowed else { continue }
            let distance = Self.distance(typed, Array(name.lowercased()))
            if distance < best { (best, found, isAlone) = (distance, at == 0 ? name : PlaceText.written(name), true) } else if distance == best { isAlone = false }
        }
        return isAlone ? found : nil
    }

    /// The longest loaded name with signs or blanks that the text begins with, a sign, a blank or nothing behind it.
    func beginning(of text: String) -> String? {
        entries.map(\.name).filter { name in
            guard !name.isEmpty, text.utf16.starts(with: name.utf16), !PlaceText.isPlain(name) else { return false }
            guard let next = text.unicodeScalars.dropFirst(name.unicodeScalars.count).first else { return true }
            return next.properties.isWhitespace || "+-*\u{2212}".unicodeScalars.contains(next)
        }
            .max { $0.count < $1.count }
    }

    /// Letters to add, drop or change to make one of the other.
    private static func distance(_ a: [Character], _ b: [Character]) -> Int {
        var row = Array(0...b.count)
        for (i, x) in a.enumerated() {
            var corner = row[0]
            row[0] = i + 1
            for (j, y) in b.enumerated() {
                let changed = corner + (x == y ? 0 : 1)
                corner = row[j + 1]
                row[j + 1] = min(changed, row[j] + 1, corner + 1)
            }
        }
        return row.last ?? 0
    }
}
