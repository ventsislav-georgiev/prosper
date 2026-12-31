import Foundation

// #3408: what Process Lab's clean-up process knows of a change in another program: where it is, what was there before, what
// was put there, and whose it is now. Pure code: ports and threads are plain numbers here, and nothing calls the system.

/// Named numbers of the design (#3211, sections 2 to 5). Times are in milliseconds awake.
package enum MarkLimits {
    package static let mostLines = 4096, mostBytes = 16 << 20, mostThreads = 4096
    /// Apple Silicon only: a line of code lies in one page.
    package static let page: UInt64 = 16_384
    package static let mostCode = 16_384
    /// Notes without an answer yet.
    package static let mostOpen = 4
    /// Until "noted" is there. Later, the tool treats the clean-up process as dead.
    package static let noteTime: UInt64 = 1000
    /// The clean-up process's own hold for one write of code.
    package static let writeHold: UInt64 = 1000
    /// From the end of the pipe until a tool that still lives is ended.
    package static let exitTime: UInt64 = 100
    /// From the first sign until the hold is let go without an exit event.
    package static let exitHold: UInt64 = 1000
    package static let mostHold: UInt64 = 2000
    package static let listenTime: UInt64 = 500
    package static let questionTime: UInt64 = 1000
    /// So many in a row without an answer are a hang.
    package static let mostUnanswered = 5
    package static let tries = 3
    /// What could not be put back: each second for a minute, then each minute.
    package static let soon: UInt64 = 1000, soonFor: UInt64 = 60_000, later: UInt64 = 60_000
}

/// The bits of a page's protection, as the kernel counts them.
package enum MarkProtection {
    package static let read: Int32 = 1, write: Int32 = 2, run: Int32 = 4
    /// What a page of code has while it is written. No thread can run in it then.
    package static let writing: Int32 = 3
}

/// One debug register pair.
package struct MarkSlot: Equatable, Sendable {
    package var address: UInt64, control: UInt64
    package init(address: UInt64, control: UInt64) { (self.address, self.control) = (address, control) }
    package static let off = MarkSlot(address: 0, control: 0)
    package var isOn: Bool { control & 1 != 0 }
}

package struct MarkSlotPlace: Hashable, Sendable {
    package enum Kind: Hashable, Sendable { case stop, watch }
    package var kind: Kind, index: Int
    package init(_ kind: Kind, _ index: Int) { (self.kind, self.index) = (kind, index) }
}

/// The debug state of a thread, or the one new threads are born with. Always read and written whole.
package struct MarkRegisters: Equatable, Sendable {
    package var stops: [MarkSlot], watches: [MarkSlot], isStepping: Bool
    package init(stops: [MarkSlot], watches: [MarkSlot], isStepping: Bool = false) {
        (self.stops, self.watches, self.isStepping) = (stops, watches, isStepping)
    }

    /// nil: this Mac has no such slot. Setting it does nothing then.
    package subscript(_ place: MarkSlotPlace) -> MarkSlot? {
        get {
            let all = place.kind == .stop ? stops : watches
            return all.indices.contains(place.index) ? all[place.index] : nil
        }
        set {
            guard let newValue, self[place] != nil else { return }
            if place.kind == .stop { stops[place.index] = newValue } else { watches[place.index] = newValue }
        }
    }
}

/// Who is asked when a breakpoint is hit.
package struct MarkHandler: Equatable, Sendable {
    package var port: UInt32, kinds: UInt32, behaviour: Int32, flavour: Int32
    package init(port: UInt32, kinds: UInt32 = 0, behaviour: Int32 = 0, flavour: Int32 = 0) {
        (self.port, self.kinds, self.behaviour, self.flavour) = (port, kinds, behaviour, flavour)
    }
    package static let none = MarkHandler(port: 0)
    /// The owner of the port that was here has ended.
    package var isDead: Bool { port == .max }
}

/// What the tool wants to put into the target.
package enum Mark: Equatable, Sendable {
    case code(at: UInt64, ours: [UInt8])
    case protection(page: UInt64, ours: Int32)
    case register(thread: UInt64, slot: MarkSlotPlace, ours: MarkSlot)
    case newThreads(slot: MarkSlotPlace, ours: MarkSlot)
    case step(thread: UInt64)
    /// nil: a port has another number in each program, so the clean-up process looks at `done` what lies there.
    case threadHandler(thread: UInt64, ours: MarkHandler?)
}

package enum MarkPlace: Hashable, Sendable {
    case code(at: UInt64, count: Int)
    case protection(page: UInt64)
    case register(thread: UInt64, slot: MarkSlotPlace)
    case newThreads(slot: MarkSlotPlace)
    case step(thread: UInt64)
    case taskHandler
    case threadHandler(thread: UInt64)

    package var thread: UInt64? {
        switch self {
        case .register(let thread, _), .step(let thread), .threadHandler(let thread): thread
        case .code, .protection, .newThreads, .taskHandler: nil
        }
    }

    /// Code and the protection of its page are one place: a write of code changes both.
    func overlaps(_ other: MarkPlace) -> Bool {
        switch (self, other) {
        case (.code(let a, let m), .code(let b, let n)): a < b + UInt64(n) && b < a + UInt64(m)
        case (.code(let at, _), .protection(let page)), (.protection(let page), .code(let at, _)): at / MarkLimits.page == page / MarkLimits.page
        default: self == other
        }
    }
}

package enum MarkState: Equatable, Sendable {
    case bytes([UInt8])
    case protection(Int32)
    case slot(MarkSlot)
    case step(Bool)
    case handler(MarkHandler)
}

package enum MarkOwner: Equatable, Sendable {
    /// Already as before.
    case old
    case ours
    /// Some pieces are ours: a write that was cut, or one that somebody wrote over in part. Those are put back, the others
    /// stay as they are.
    case partly
    /// Somebody else's, or the program's own by now. It is never written over.
    case foreign

    /// The old state is asked for first: where nothing is to do, nothing is done.
    package static func of(_ now: MarkState, old: MarkState, ours: MarkState?) -> MarkOwner {
        if now == old { return .old }
        // The port of a tool that has ended helps nobody, and no other mark is told by it.
        if case .handler(let handler) = now, handler.isDead { return .ours }
        guard let ours else { return .foreign }
        if now == ours { return .ours }
        switch (now, old, ours) {
        case (.bytes(let now), .bytes(let old), .bytes(let ours)): return pieces(now, old, ours).isEmpty ? .foreign : .partly
        case (.slot(let now), .slot(let old), .slot(let ours)):
            let isMixed = [old.address, ours.address].contains(now.address) && [old.control, ours.control].contains(now.control)
            return isMixed ? .partly : .foreign
        // Only we can hand out our port.
        case (.handler(let now), .handler, .handler(let ours)): return now.port == ours.port ? .partly : .foreign
        default: return .foreign
        }
    }

    /// Where ours lies and not the old one. Instructions are four bytes each, and one is ours or not.
    static func pieces(_ now: [UInt8], _ old: [UInt8], _ ours: [UInt8]) -> [Range<Int>] {
        guard now.count == old.count, now.count == ours.count, now.count % 4 == 0 else { return [] }
        return stride(from: 0, to: now.count, by: 4).map { $0..<$0 + 4 }.filter { now[$0] == ours[$0] && now[$0] != old[$0] }
    }
}

/// One place of a change.
package struct MarkPart: Equatable, Sendable {
    package let place: MarkPlace
    package private(set) var old: MarkState
    package internal(set) var ours: MarkState?
    /// Of the page of a code place, when nobody of us writes there.
    var protection: Int32 = 0
    /// One of us may be writing code here now: a page that can be written but not run is then ours.
    var isOpen = false
    var isBack = false
    /// macOS let us open the page only as a copy, so its second address keeps what was there: this place is never fully back.
    var isCutApart = false

    var size: Int {
        guard case .bytes(let bytes) = old else { return 0 }
        return 2 * bytes.count
    }
}

enum MarkOutcome: Equatable { case wasOld, back, foreign, vanished }

extension MarkPart {
    func owner(on target: any MarkTarget) throws(MarkFault) -> MarkOwner {
        switch place {
        case .code(let at, let count):
            let region = try target.region(at: at)
            let owner = MarkOwner.of(.bytes(try target.read(at: at, count: count)), old: old, ours: ours)
            return owner == .old && isLeftOpen(region) ? .partly : owner
        case .protection(let page): return MarkOwner.of(.protection(try target.region(at: page).protection), old: old, ours: ours)
        case .register(let thread, let slot): return try owner(slot, try target.registers(of: .thread(thread)))
        case .newThreads(let slot): return try owner(slot, try target.registers(of: .unborn))
        case .step(let thread): return MarkOwner.of(.step(try target.registers(of: .thread(thread)).isStepping), old: old, ours: ours)
        case .taskHandler: return MarkOwner.of(.handler(try target.handler(of: .task)), old: old, ours: ours)
        case .threadHandler(let thread): return MarkOwner.of(.handler(try target.handler(of: .thread(thread))), old: old, ours: ours)
        }
    }

    private func owner(_ slot: MarkSlotPlace, _ registers: MarkRegisters) throws(MarkFault) -> MarkOwner {
        guard let now = registers[slot] else { throw .notConfirmed }
        return MarkOwner.of(.slot(now), old: old, ours: ours)
    }

    private func isLeftOpen(_ region: MarkRegion) -> Bool {
        isOpen && region.protection == MarkProtection.writing && protection != MarkProtection.writing
    }

    /// Writes what was read here when the place was noted, over what is ours and nothing else, and reads it back. The
    /// target is held. After an error the part can be tried again.
    mutating func putBack(on target: any MarkTarget) throws(MarkFault) -> MarkOutcome {
        do throws(MarkFault) {
            switch place {
            case .code(let at, let count): return try putCodeBack(at, count, target)
            case .protection(let page):
                var isCut = isCutApart
                defer { isCutApart = isCut }
                let outcome = try putBack(target) { () throws(MarkFault) in
                    guard case .protection(let old) = old else { return }
                    if try !setBack(old, page, try target.region(at: page), target) { isCut = true }
                }
                return isCut ? .foreign : outcome
            case .register(let thread, let slot): return try putSlotBack(slot, .thread(thread), target)
            case .newThreads(let slot): return try putSlotBack(slot, .unborn, target)
            case .step(let thread):
                return try putBack(target) { () throws(MarkFault) in
                    guard case .step(let old) = old else { return }
                    var registers = try target.registers(of: .thread(thread))
                    registers.isStepping = old
                    try target.setRegisters(registers, of: .thread(thread))
                }
            case .taskHandler: return try putHandlerBack(.task, target)
            case .threadHandler(let thread): return try putHandlerBack(.thread(thread), target)
            }
        } catch {
            if try hasVanished(error, target) { return .vanished }
            throw error
        }
    }

    /// The thread has ended, or the program gave the memory away: nothing of ours is there any more. Asked twice.
    func hasVanished(_ fault: MarkFault, _ target: any MarkTarget) throws(MarkFault) -> Bool {
        switch (fault, place) {
        case (.noThread, _):
            guard let thread = place.thread else { return false }
            return try !target.threads().contains(thread)
        case (.nothingThere, .code(let at, _)), (.nothingThere, .protection(let at)):
            do throws(MarkFault) { _ = try target.region(at: at) } catch { return error == .nothingThere }
            return false
        default: return false
        }
    }

    private func putBack(_ target: any MarkTarget, _ write: () throws(MarkFault) -> Void) throws(MarkFault) -> MarkOutcome {
        switch try owner(on: target) {
        case .old: return .wasOld
        case .foreign: return .foreign
        case .ours, .partly: break
        }
        try write()
        guard try owner(on: target) == .old else { throw .notConfirmed }
        return .back
    }

    private func putSlotBack(_ slot: MarkSlotPlace, _ whose: MarkThreads, _ target: any MarkTarget) throws(MarkFault) -> MarkOutcome {
        try putBack(target) { () throws(MarkFault) in
            guard case .slot(let old) = old else { return }
            // The other slots as they are now.
            var registers = try target.registers(of: whose)
            registers[slot] = old
            try target.setRegisters(registers, of: whose)
        }
    }

    private mutating func putHandlerBack(_ whose: MarkHandlers, _ target: any MarkTarget) throws(MarkFault) -> MarkOutcome {
        guard case .handler(let old) = old else { return .foreign }
        switch try owner(on: target) {
        case .old: return .wasOld
        case .foreign: return .foreign
        case .ours, .partly: break
        }
        let removed = try target.swapHandler(old, of: whose)
        switch MarkOwner.of(.handler(removed), old: self.old, ours: ours) {
        case .old, .ours, .partly: return .back
        // Somebody came between the look and the swap: theirs goes back at once.
        case .foreign:
            do throws(MarkFault) { try Self.giveBack(removed, instead: old, whose, target) } catch {
                // For the next try: what we just put there is to make room for theirs.
                (self.old, ours) = (.handler(removed), .handler(old))
                throw error
            }
            return .foreign
        }
    }

    /// Puts `theirs` where `mine` was just put. Should yet another one have come meanwhile, that one stays.
    static func giveBack(_ theirs: MarkHandler, instead mine: MarkHandler, _ whose: MarkHandlers, _ target: any MarkTarget) throws(MarkFault) {
        var theirs = theirs, mine = mine
        for _ in 0..<MarkLimits.tries {
            let removed = try target.swapHandler(theirs, of: whose)
            if removed == mine { return }
            (mine, theirs) = (theirs, removed)
        }
    }

    private mutating func putCodeBack(_ at: UInt64, _ count: Int, _ target: any MarkTarget) throws(MarkFault) -> MarkOutcome {
        guard case .bytes(let old) = old, case .bytes(let ours)? = ours else { return .foreign }
        let page = at - at % MarkLimits.page
        let region = try target.region(at: at)
        let now = try target.read(at: at, count: count)
        let owner = MarkOwner.of(.bytes(now), old: self.old, ours: self.ours)
        let wasLeftOpen = isLeftOpen(region)
        // Changed by the program since: that one is kept.
        if !wasLeftOpen { protection = region.protection }
        switch owner {
        case .ours, .partly:
            // From here on the page is ours, also for the next try.
            isOpen = true
            var after = now
            do throws(MarkFault) {
                if region.protection & MarkProtection.write == 0, try !setBack(MarkProtection.writing, page, region, target) { isCutApart = true }
                for piece in MarkOwner.pieces(now, old, ours) {
                    try target.write(Array(old[piece]), at: at + UInt64(piece.lowerBound))
                    after.replaceSubrange(piece, with: old[piece])
                }
                try target.flush(at: at, count: count)
            } catch {
                // The target will be let go: its code must be able to run, whatever the bytes are.
                try close(page, target)
                throw error
            }
            try close(page, target)
            guard try target.read(at: at, count: count) == after else { throw .notConfirmed }
            isOpen = false
            return after == old && !isCutApart ? .back : .foreign
        case .old, .foreign:
            // A write that was cut may have left the page open or the old instructions out of the cache.
            if isOpen, owner == .old { try target.flush(at: at, count: count) }
            if wasLeftOpen { try close(page, target) }
            isOpen = false
            if owner == .foreign || isCutApart { return .foreign }
            return wasLeftOpen ? .back : .wasOld
        }
    }

    /// A page that got a second address since our mark is opened there too, or that one would keep our bytes. False: macOS
    /// refused, and the page is a copy now, cut off from its second address.
    private func setBack(_ protection: Int32, _ page: UInt64, _ region: MarkRegion, _ target: any MarkTarget) throws(MarkFault) -> Bool {
        do throws(MarkFault) {
            try target.setProtection(protection, page: page, atEachAddress: region.hasSecondAddress)
            return true
        } catch {
            guard region.hasSecondAddress, case .refused = error else { throw error }
        }
        try target.setProtection(protection, page: page)
        return false
    }

    private func close(_ page: UInt64, _ target: any MarkTarget) throws(MarkFault) {
        if try target.region(at: page).protection != protection { try target.setProtection(protection, page: page) }
        guard try target.region(at: page).protection == protection else { throw .notConfirmed }
    }
}
