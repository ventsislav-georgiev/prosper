import Darwin
import Foundation
import ProcessMemoryCore

/// #3053: one start of one program, as Prosper names it to the memory tool. The tool looks all of it up again by itself.
package struct LabTarget: Equatable, Sendable {
    package let pid: pid_t
    /// The kernel's number of this process, never used twice while the Mac runs.
    package let unique: UInt64
    /// Raised by each exec.
    package let version: UInt32
    package let path: String
    package init(pid: pid_t, unique: UInt64, version: UInt32, path: String) {
        (self.pid, self.unique, self.version, self.path) = (pid, unique, version, path)
    }
}

/// What Prosper knows of the target's place in its sessions; the tool cannot find that out. It can only add a no.
package enum LabSession: UInt8, Sendable, CaseIterable { case none = 1, agent, master, unknown }

package struct LabOpen: Equatable, Sendable {
    package let target: LabTarget
    /// Who asks, for the question. The tool cannot check it, so it cleans it and shows it as plain text (LabText).
    package let asker: String
    package let session: LabSession
    /// A longer name is cut here, after a whole character: the tool takes none over LabWire.longestAsker.
    package init(target: LabTarget, asker: String, session: LabSession) {
        var kept = "", room = LabWire.longestAsker
        for character in asker {
            room -= character.utf8.count
            guard room >= 0 else { break }
            kept.append(character)
        }
        (self.target, self.asker, self.session) = (target, kept, session)
    }
}

/// Why the tool ended without being asked to. Always its last word: it opens one program once, and nothing is tried again.
package enum LabFailure: UInt8, Sendable, CaseIterable {
    case system = 1, itself, parent, gone, anotherProgram, otherUser, apple, hardened, prosper, protected, unreadable
    /// The person said no, or nobody was there to ask.
    case no
    /// macOS declined.
    case notAllowed
    case cancelled
    /// The program ended, or became another one, after it was opened or while it was asked for.
    case targetEnded

    /// For a person. Names no program, no address and no value.
    package var words: String {
        switch self {
        case .system: "This belongs to macOS itself and cannot be opened."
        case .itself, .parent, .prosper: "Prosper does not open its own memory."
        case .gone: "The program is not running any more."
        case .anotherProgram: "This is not the program that was picked: it ended or was started again."
        case .otherUser: "The program runs for another user."
        case .apple, .hardened: "macOS does not give anyone the memory of this program."
        case .protected: "This program is protected: its memory is never opened."
        case .unreadable: "Prosper could not find out what this program is, so it is not opened."
        case .no: "You did not allow it."
        case .notAllowed: "macOS did not allow it."
        case .cancelled: "Cancelled."
        case .targetEnded: "The program ended."
        }
    }
}

package struct LabPiece: Equatable, Sendable {
    package let address: UInt64, count: UInt32
    package init(address: UInt64, count: UInt32) { (self.address, self.count) = (address, count) }
}

/// A rule as typed. The texts travel, never a Double: ScanRule reads them in the tool, digit by digit.
package struct LabRule: Equatable, Sendable {
    package let kind: RuleKind, type: ValueType
    package let first: String, second: String
    /// Whose decimal mark counts. The tool has no environment and does not know the person's.
    package let locale: String
    package init(_ kind: RuleKind, _ type: ValueType, first: String = "", second: String = "", locale: String) {
        (self.kind, self.type, self.first, self.second, self.locale) = (kind, type, first, second, locale)
    }
}

package enum LabCall: Equatable, Sendable {
    /// `from`: the number of the first region wanted. 0 looks anew, a higher one goes on in the same list.
    case regions(RegionFilter, from: UInt32)
    case readMany([LabPiece])
    /// `step` 0: the size of the type.
    case scanStart(LabRule, step: UInt16, RegionFilter)
    case scanNext(LabRule)
    case scanUndo
    case results(from: UInt64, count: UInt16)

    /// Both ends ask it: Prosper before it sends, the tool of whatever came.
    package var fits: Bool {
        switch self {
        case .regions, .scanUndo: true
        case .readMany(let pieces):
            (1...LabWire.mostPieces).contains(pieces.count) && pieces.allSatisfy { $0.count > 0 }
                && pieces.reduce(UInt64(0)) { $0 + UInt64($1.count) } <= UInt64(LabWire.mostBytes)   // 1,000 times 4 GB at most
        case .scanStart(let rule, _, _), .scanNext(let rule):
            [rule.first, rule.second, rule.locale].allSatisfy { $0.utf8.count <= LabWire.longestTyped }
        case .results(_, let count): (1...LabWire.mostRows).contains(Int(count))
        }
    }
}

package struct LabRegions: Equatable, Sendable {
    /// Of all regions the filter takes, not only of those sent.
    package let count: UInt32, bytes: UInt64
    /// false: the walk ended early.
    package let isWhole: Bool
    package let regions: [MachRegion]
}

package struct LabRow: Equatable, Sendable {
    package let address: UInt64
    /// At the last scan.
    package let old: [UInt8]
    /// nil: gone.
    package let now: [UInt8]?
}

package struct LabHits: Equatable, Sendable {
    package let count: UInt64, notReadBytes: UInt64, dropped: UInt64
}

/// Why a call was not done. Nothing has changed.
package enum LabNo: UInt8, Sendable, CaseIterable {
    case badRule = 1, badStep, needsEarlierScan, firstScanOnly, otherType, alreadyScanning, nothingToUndo, unreadable
    /// The file of old values failed.
    case file
}

package enum LabReply: Equatable, Sendable {
    case regions(LabRegions)
    /// In the order asked for; nil: gone.
    case pieces([[UInt8]?])
    case started
    /// The result that counts again.
    case undone(LabHits)
    case results([LabRow])
    case refused(LabNo)
}

/// Why a scan ended early. The result before it stands.
package enum LabStop: UInt8, Sendable, CaseIterable { case cancelled = 1, noRegions, results, memory, disk, freeSpace, file }

package enum LabNews: Equatable, Sendable {
    case progress(done: UInt64, all: UInt64)
    case scanDone(LabHits)
    /// `limit`: of what it ran into; 0 without one.
    case scanStopped(LabStop, limit: UInt64)
}
