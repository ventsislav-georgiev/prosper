import Foundation

// #3478: the words of Prosper and its memory tool about the search for paths. The map and the file of the paths stay in the tool; only
// the page that is asked for goes over.

/// What is searched for: the ways to this address, on the map that is there.
package struct MemoryPathsWish: Equatable, Sendable, PointerMapPrivate {
    package var target: UInt64
    package var settings: PointerSearchSettings
    package init(target: UInt64, settings: PointerSearchSettings = PointerSearchSettings()) { (self.target, self.settings) = (target, settings) }

    /// More paths than this no search keeps, however often one goes on: their order takes 16 bytes each while it is made.
    package static let mostPaths = 1 << 26

    /// Both ends ask it.
    package var makesSense: Bool { settings.faults.isEmpty && settings.mostPaths <= Self.mostPaths }
}

package struct MemoryPathsProgress: Equatable, Sendable {
    /// Whose pointers were looked up.
    package let addresses: UInt64
    package let paths: UInt64
    /// In thousandths. A guess: branches are not equally large.
    package let share: UInt16
    package init(addresses: UInt64, paths: UInt64, share: UInt16) { (self.addresses, self.paths, self.share) = (addresses, paths, share) }

    package var fits: Bool { share <= 1000 && paths <= UInt64(MemoryPathsWish.mostPaths) }
}

/// The search stands at a limit until it is told to go on or that this is enough.
package struct MemoryPathsAsk: Equatable, Sendable {
    package enum Why: UInt8, Sendable, CaseIterable {
        case paths = 1
        /// Of the file.
        case size
        /// Of the disk. Going on does not take of what must stay free: it looks again, as the person may have made room.
        case freeSpace
    }
    /// Each question has another one, so a late answer is never one to the next question.
    package let number: UInt32
    package let why: Why
    package let limit: UInt64
    /// Found and kept so far.
    package let paths: UInt64
    package init(number: UInt32, why: Why, limit: UInt64, paths: UInt64) { (self.number, self.why, self.limit, self.paths) = (number, why, limit, paths) }

    package var fits: Bool { number > 0 && paths <= UInt64(MemoryPathsWish.mostPaths) && (why != .paths || paths == limit) }

    /// For a person.
    package func words(locale: Locale = .current) -> String {
        let found = "\(Int(clamping: paths).formatted(.number.locale(locale))) paths found so far."
        return switch why {
        case .paths: "The search has reached its limit. \(found)"
        case .size: "The paths need more than \(ScanWords.bytes(limit, .file, locale)) on the disk. \(found)"
        case .freeSpace: "\(ScanWords.bytes(limit, .file, locale)) of the disk must stay free. Make some room to go on. \(found)"
        }
    }
}

/// The paths are there, open in the tool, also when there are none.
package struct MemoryPathsFound: Equatable, Sendable {
    package enum End: UInt8, Sendable, CaseIterable {
        case done = 1, cancelled
        /// At one of them the person had enough, or no search goes further.
        case paths, size, freeSpace
    }
    package let count: UInt64
    package let end: End
    /// #3615: libraries of the program that at least one of the starts does not have, and that at least one has in another version.
    package let missing: UInt32, changed: UInt32
    /// #3628: not nil: this search can go on from where it stopped. How much of it is done, in thousandths, a guess as in MemoryPathsProgress.
    package let restAt: UInt16?
    package init(count: UInt64, end: End, missing: UInt32 = 0, changed: UInt32 = 0, restAt: UInt16? = nil) {
        (self.count, self.end, self.missing, self.changed, self.restAt) = (count, end, missing, changed, restAt)
    }
    package var withoutRest: MemoryPathsFound { MemoryPathsFound(count: count, end: end, missing: missing, changed: changed) }

    /// There may be paths that were not found.
    package var mayHaveMore: Bool { end != .done }
    package var fits: Bool { count <= UInt64(MemoryPathsWish.mostPaths) && restAt.map { $0 <= 1000 && mayHaveMore } ?? true }
}

/// Why there are no paths. #3628: of a search that went on: why it did not. Then the list and the rest are as they were. The end of the program is the end of the tool and says so itself.
package enum MemoryPathsStop: UInt8, Sendable, CaseIterable {
    /// Not even a file without paths has room.
    case freeSpace = 1
    case file
    /// #3615: the search never began, as it cannot be compared with the starts it was given: PointerCompareFault.
    case tooManyStarts, sameStart, otherProgram, otherMask, startAddress, otherStep
    /// While that was looked at. Later what was found stays, as ever (MemoryPathsFound).
    case cancelled
    /// #3628: it was begun with other ones.
    case otherStarts

    /// Then `limit` is the number of that start.
    package var isOfStart: Bool {
        switch self {
        case .sameStart, .otherProgram, .otherMask, .startAddress, .otherStep: true
        case .freeSpace, .file, .tooManyStarts, .cancelled, .otherStarts: false
        }
    }

    /// For a person. `limit`: of what it ran into.
    package func words(limit: UInt64, locale: Locale = .current) -> String {
        switch self {
        case .freeSpace: "Stopped: \(ScanWords.bytes(limit, .file, locale)) of the disk must stay free. Make some room and try again."
        case .file: "The search stopped: the paths could not be written to the disk."
        case .tooManyStarts: PointerCompareWords.fault(.tooManyMaps)
        case .sameStart: PointerCompareWords.fault(.sameMap(0))
        case .otherProgram: PointerCompareWords.fault(.otherProgram(0))
        case .otherMask: PointerCompareWords.fault(.otherMask(0))
        case .startAddress: PointerCompareWords.fault(.address(0))
        case .otherStep: PointerCompareWords.fault(.otherStep(0))
        case .cancelled: PointerCompareWords.fault(.cancelled)
        case .otherStarts: "This search was begun with other saved starts, so it cannot go on."
        }
    }
}

/// Where a path starts.
package struct MemoryPathsLibrary: Hashable, Sendable, PointerMapPrivate {
    package let name: String
    package let isProgram: Bool
    package init(name: String, isProgram: Bool) { (self.name, self.isProgram) = (name, isProgram) }
}

package struct MemoryPath: Equatable, Sendable, PointerMapPrivate {
    package enum Now: Equatable, Sendable, PointerMapPrivate {
        /// Where it leads, and what is there; nil: that cannot be read.
        case at(UInt64, [UInt8]?)
        /// The pointer of this step, from 1, cannot be read or leads past the last address. 0: nobody can say where it starts.
        case broken(step: Int)
    }
    /// Its place in the page's list.
    package let library: Int
    /// From the start of the library.
    package let distance: UInt64
    /// Read at the start and add the first one, read there and add the next.
    package let offsets: [Int64]
    package let now: Now
    package init(library: Int, distance: UInt64, offsets: [Int64], now: Now) { (self.library, self.distance, self.offsets, self.now) = (library, distance, offsets, now) }

    /// Beside so many libraries.
    package func fits(_ libraries: Int) -> Bool {
        guard library >= 0, library < libraries, PointerSearchSettings.depths.contains(offsets.count) else { return false }
        return switch now {
        case .at(_, let bytes): (bytes?.count ?? 1) <= MemoryPathsPage.mostBytes
        case .broken(let step): (0...offsets.count).contains(step)
        }
    }
}

package struct MemoryPathsPage: Equatable, Sendable, PointerMapPrivate {
    /// Rows of one page, and bytes read where each leads.
    package static let most = 1000, mostBytes = 64, longestName = ProgramModulePage.longestPath
    /// Of all paths, not only of those in here.
    package let count: Int
    package let libraries: [MemoryPathsLibrary]
    /// May be fewer than asked for: go on behind them. None is the end.
    package let rows: [MemoryPath]
    package init(count: Int, libraries: [MemoryPathsLibrary], rows: [MemoryPath]) { (self.count, self.libraries, self.rows) = (count, libraries, rows) }

    /// Whether it can be the answer to this question.
    package func fits(from: Int, count asked: Int, bytes: Int) -> Bool {
        guard rows.count <= asked, rows.isEmpty || from <= count && rows.count <= count - from else { return false }
        return rows.allSatisfy { row in
            if case .at(_, let read?) = row.now { read.count == bytes } else { true }
        }
    }
}

// MARK: #3616: a list that is checked against an address of now

package struct MemoryPathsCheckProgress: Equatable, Sendable {
    /// Paths looked at, of all, and those among them that lead there.
    package let done: UInt64, all: UInt64, kept: UInt64
    package init(done: UInt64, all: UInt64, kept: UInt64) { (self.done, self.all, self.kept) = (done, all, kept) }

    package var fits: Bool { kept <= done && done <= all && all <= UInt64(MemoryPathsWish.mostPaths) }
}

/// The list that is there now has only the paths that lead to the address.
package struct MemoryPathsChecked: Equatable, Sendable {
    package let before: UInt64, kept: UInt64
    /// Libraries of the list before that are not loaded now, or twice, and that are there in another version.
    package let missing: UInt32, changed: UInt32
    package init(before: UInt64, kept: UInt64, missing: UInt32 = 0, changed: UInt32 = 0) { (self.before, self.kept, self.missing, self.changed) = (before, kept, missing, changed) }

    package var fits: Bool { kept <= before && before <= UInt64(MemoryPathsWish.mostPaths) }
}

/// Why there is no new list. The one before is there as it was.
package enum MemoryPathsCheckStop: UInt8, Sendable, CaseIterable {
    case cancelled = 1
    /// Then `limit` is what must stay free.
    case freeSpace
    case file
    /// The end of the tool comes by itself.
    case programEnded
    /// Nobody can say where the files of the program lie now.
    case unreadable

    /// For a person.
    package func words(limit: UInt64, locale: Locale = .current) -> String {
        switch self {
        case .cancelled: "Cancelled. The paths are as they were."
        case .freeSpace: "Stopped: \(ScanWords.bytes(limit, .file, locale)) of the disk must stay free. Make some room and try again. The paths are as they were."
        case .file: "The check stopped: the paths could not be read from the disk or written to it."
        case .programEnded: "The program ended before all paths were checked."
        case .unreadable: "Prosper could not find out where the files of this program lie now. Try again."
        }
    }
}
