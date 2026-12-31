import Foundation

package enum MarkRefusal: Error, Equatable, Sendable {
    /// Before `take`.
    case notReady
    case takenAlready
    /// The port belongs to another program than the tool says.
    case wrongTarget
    /// 0, or not above every one before.
    case badNumber
    case nothingToChange
    case notAligned
    case tooLong
    case crossesPage
    case notRunnable
    case sharedLibrary
    case badProtection
    /// Writing, where the page had none: it may belong to a file that others read.
    case addsWriting
    /// Code that lies at two addresses, one to write and one to run it. Opened, it would be cut off from the other one.
    case twoAddresses
    case noSuchSlot
    case slotInUse
    case overlaps
    case breakpointThere
    case noThread
    case tooManyLines
    case tooManyBytes
    case tooManyThreads
    case tooManyOpen
    case takingBack
    /// The clean-up process is dead: nothing is armed any more.
    case noCleaner
    /// The old state could not be read, or the target not be held.
    case failed(MarkFault)

    /// One sentence for the person, for a refusal that needs a reason.
    package var words: String? {
        switch self {
        case .addsWriting: "This page cannot be written to, and opening it could change a file that other programs use."
        case .twoAddresses: "This code lies at two addresses, and a change here would cut them apart. Use a hardware stop instead."
        default: nil
        }
    }
}

/// One change of the tool, at one place or at several.
package struct MarkChange: Equatable, Sendable {
    package let number: UInt32
    package internal(set) var parts: [MarkPart]
    var hasCode: Bool { parts.contains { if case .code = $0.place { true } else { false } } }
}

/// What was changed in the target and how it was before. In memory only.
package struct MarkJournal {
    /// The handler of the task, which nobody notes: `takeTaskHandler`.
    package static let taskNumber: UInt32 = 0

    package internal(set) var changes: [MarkChange] = []
    /// Code that is back in the target, but not in a copy of it (fork) that still lives.
    var past: [MarkChange] = []
    /// How the task's handler was before us; also for a copy, after the line is gone.
    package internal(set) var oldTaskHandler: MarkHandler?
    var ourTaskHandler: MarkHandler?
    private var last: UInt32 = 0
    /// Where a trap may still be under way from.
    private(set) var lately = MarkLately()

    package init() {}

    /// Without the task's handler.
    package var marks: [MarkChange] { changes.filter { $0.number != Self.taskNumber } }
    var parts: [MarkPart] { changes.flatMap(\.parts) }

    /// Reads the old state itself. All marks are noted, or none and an error.
    package mutating func note(_ number: UInt32, _ marks: [Mark], on target: any MarkTarget) throws(MarkRefusal) {
        guard number > last else { throw .badNumber }
        guard !marks.isEmpty else { throw .nothingToChange }
        let kept = (changes + past).flatMap(\.parts)
        guard kept.count <= MarkLimits.mostLines, marks.count <= MarkLimits.mostLines - kept.count else { throw .tooManyLines }
        var size = kept.reduce(0) { $0 + $1.size }
        var threads: [UInt64] = []
        if marks.contains(where: \.isOfThreads) {
            do throws(MarkFault) { threads = try target.threads() } catch { throw .failed(error) }
            guard threads.count <= MarkLimits.mostThreads else { throw .tooManyThreads }
        }
        var new: [MarkPart] = []
        for mark in marks {
            let part = try part(of: mark, beside: new, threads, target)
            size += part.size
            guard size <= MarkLimits.mostBytes else { throw .tooManyBytes }
            new.append(part)
        }
        last = number
        changes.append(MarkChange(number: number, parts: new))
    }

    private func part(of mark: Mark, beside new: [MarkPart], _ threads: [UInt64], _ target: any MarkTarget) throws(MarkRefusal) -> MarkPart {
        let place = try mark.place()
        guard !(parts + new).contains(where: { $0.place.overlaps(place) }) else { throw .overlaps }
        if let thread = place.thread, !threads.contains(thread) { throw .noThread }
        switch mark {
        case .code(let at, let ours):
            let region = try asked { () throws(MarkFault) in try target.region(at: at) }
            guard !region.isShared else { throw .sharedLibrary }
            guard region.protection & MarkProtection.run != 0 else { throw .notRunnable }
            guard !region.hasSecondAddress else { throw .twoAddresses }
            let old = try asked { () throws(MarkFault) in try target.read(at: at, count: ours.count) }
            guard old.count == ours.count else { throw .failed(.notConfirmed) }
            guard !Self.hasBreakpoint(old) else { throw .breakpointThere }
            guard old != ours else { throw .nothingToChange }
            return MarkPart(place: place, old: .bytes(old), ours: .bytes(ours), protection: region.protection, isOpen: true)
        case .protection(let page, let ours):
            let region = try asked { () throws(MarkFault) in try target.region(at: page) }
            guard !region.isShared else { throw .sharedLibrary }
            guard region.protection != ours else { throw .nothingToChange }
            guard ours & ~region.protection & MarkProtection.write == 0 else { throw .addsWriting }
            // The limit: old 3 or 7 with ours 5 is given back as a copy, cut off from its file (7 only under Rosetta, not known here).
            return MarkPart(place: place, old: .protection(region.protection), ours: .protection(ours))
        case .register(let thread, let slot, let ours):
            return try slotPart(place, slot, ours, now: .thread(thread), others: threads, new, target)
        case .newThreads(let slot, let ours):
            return try slotPart(place, slot, ours, now: .unborn, others: threads, new, target)
        case .step(let thread):
            let registers = try asked { () throws(MarkFault) in try target.registers(of: .thread(thread)) }
            // Somebody else steps this thread.
            guard !registers.isStepping else { throw .slotInUse }
            return MarkPart(place: place, old: .step(false), ours: .step(true))
        case .threadHandler(let thread, let ours):
            let old = try asked { () throws(MarkFault) in try target.handler(of: .thread(thread)) }
            guard old != ours else { throw .nothingToChange }
            return MarkPart(place: place, old: .handler(old), ours: ours.map { .handler($0) })
        }
    }

    /// A slot that is switched on in any thread, or for new ones, is somebody's, unless a line of ours says that it is ours.
    private func slotPart(_ place: MarkPlace, _ slot: MarkSlotPlace, _ ours: MarkSlot, now whose: MarkThreads, others threads: [UInt64],
                          _ new: [MarkPart], _ target: any MarkTarget) throws(MarkRefusal) -> MarkPart {
        let known = parts + new
        let born = known.first { $0.place == .newThreads(slot: slot) }
        var old: MarkSlot?
        for owner in threads.map({ MarkThreads.thread($0) }) + [.unborn] {
            let registers = try asked { () throws(MarkFault) in try target.registers(of: owner) }
            guard let now = registers[slot] else { throw .noSuchSlot }
            let line: MarkPart? = switch owner {
            case .thread(let thread): known.first { $0.place == .register(thread: thread, slot: slot) }
            case .unborn: born
            }
            let isOurs = line?.ours == .slot(now) || born?.ours == .slot(now)
            guard !now.isOn || isOurs else { throw .slotInUse }
            guard owner == whose else { continue }
            // Born with our mark in it: how it was before stands in the line for new threads.
            if now.isOn, case .slot(let before)? = born?.old { old = before } else { old = now }
        }
        guard let old else { throw .noThread }
        guard old != ours else { throw .nothingToChange }
        return MarkPart(place: place, old: .slot(old), ours: .slot(ours))
    }

    /// Takes the task's handler and keeps the old one, which the same call gives back.
    package mutating func takeTaskHandler(_ ours: MarkHandler, on target: any MarkTarget) throws(MarkFault) {
        let old = try target.swapHandler(ours, of: .task)
        keepTaskHandler(old: old, ours: ours)
    }

    /// The tool's way when the clean-up process is dead: `old` was read before that one came. The dead one's port counts as
    /// ours. A handler that is none of these came later and is put back; then nothing here is ours.
    package mutating func takeTaskHandler(_ ours: MarkHandler, after dead: MarkHandler?, old: MarkHandler, on target: any MarkTarget) {
        keepTaskHandler(old: old, ours: ours)
        guard let removed = try? target.swapHandler(ours, of: .task), removed != old, !removed.isDead, removed != dead else { return }
        // A line is there first, should the way back fail.
        keepTaskHandler(old: removed, ours: ours)
        do throws(MarkFault) { try MarkPart.giveBack(removed, instead: ours, .task, target) } catch { return }
        changes.removeAll { $0.number == Self.taskNumber }
    }

    private mutating func keepTaskHandler(old: MarkHandler, ours: MarkHandler) {
        (oldTaskHandler, ourTaskHandler) = (old, ours)
        changes.removeAll { $0.number == Self.taskNumber }
        changes.insert(MarkChange(number: Self.taskNumber, parts: [MarkPart(place: .taskHandler, old: .handler(old), ours: .handler(ours))]), at: 0)
    }

    /// The tool has changed all places of the change. False: there is no such change.
    package mutating func done(_ number: UInt32, on target: any MarkTarget) -> Bool {
        guard number != Self.taskNumber, let index = changes.firstIndex(where: { $0.number == number }) else { return false }
        for at in changes[index].parts.indices {
            changes[index].parts[at].isOpen = false
            let part = changes[index].parts[at]
            guard case .threadHandler(let thread) = part.place, part.ours == nil else { continue }
            if let now = try? target.handler(of: .thread(thread)), .handler(now) != part.old { changes[index].parts[at].ours = .handler(now) }
        }
        return true
    }

    package mutating func reopen(_ number: UInt32) -> Bool {
        guard number != Self.taskNumber, let index = changes.firstIndex(where: { $0.number == number }) else { return false }
        for at in changes[index].parts.indices { changes[index].parts[at].isOpen = true }
        return true
    }

    package mutating func reopenAll() { for change in marks { _ = reopen(change.number) } }

    package enum Look: Equatable, Sendable { case dropped, stillThere, unknown }

    /// Looks itself, and drops the change only when each place is as it was.
    package mutating func gone(_ number: UInt32, on target: any MarkTarget) -> Look {
        guard let change = marks.first(where: { $0.number == number }) else { return .unknown }
        for part in change.parts {
            guard owner(of: part, on: target) == .old, !hasBorn(with: part, on: target) else { return .stillThere }
        }
        drop(change)
        prunePast(on: target, besides: [])
        return .dropped
    }

    /// nil: it cannot be told now. What has ended with its thread or its memory is as before.
    func owner(of part: MarkPart, on target: any MarkTarget) -> MarkOwner? {
        do throws(MarkFault) { return try part.owner(on: target) } catch {
            return (try? part.hasVanished(error, target)) == true ? .old : nil
        }
    }

    /// Does a thread without a line of its own have our mark from birth? Yes, when it cannot be told.
    func hasBorn(with part: MarkPart, on target: any MarkTarget) -> Bool {
        guard case .newThreads(let slot) = part.place else { return false }
        guard let threads = try? target.threads() else { return true }
        for thread in threads where !hasLine(thread, slot) {
            do throws(MarkFault) {
                if let now = try target.registers(of: .thread(thread))[slot], .slot(now) == part.ours { return true }
            } catch {
                if error != .noThread { return true }
            }
        }
        return false
    }

    func hasLine(_ thread: UInt64, _ slot: MarkSlotPlace) -> Bool {
        parts.contains { $0.place == .register(thread: thread, slot: slot) }
    }

    /// The change is out of the target.
    mutating func drop(_ change: MarkChange) {
        changes.removeAll { $0.number == change.number }
        change.parts.forEach { lately.add($0) }
        if change.hasCode { past.append(change) }
    }

    mutating func wasPutBack(_ part: MarkPart) { lately.add(part) }

    mutating func takesLate(_ trap: MarkTrap, codeOnly: Bool = false) -> Bool { lately.takes(trap, codeOnly: codeOnly) }

    /// Asked after the bytes are back: a copy made later has none of ours.
    mutating func prunePast(on target: any MarkTarget, besides repaired: Set<UInt64>) {
        guard !past.isEmpty, (try? target.hasLivingCopies(besides: repaired)) == false else { return }
        past = []
    }

    private static func hasBreakpoint(_ bytes: [UInt8]) -> Bool { stride(from: 0, to: bytes.count, by: 4).contains { isBreakpoint(bytes, at: $0) } }

    /// `brk` with any number (Arm: 1101 0100 001, 16 bits of number, 00000; the lowest byte lies first).
    static func isBreakpoint(_ bytes: [UInt8], at: Int = 0) -> Bool {
        guard at + 4 <= bytes.count else { return false }
        return bytes[at + 3] == 0xD4 && bytes[at + 2] & 0xE0 == 0x20 && bytes[at] & 0x1F == 0
    }

    private func asked<T>(_ call: () throws(MarkFault) -> T) throws(MarkRefusal) -> T {
        do throws(MarkFault) { return try call() } catch { throw .failed(error) }
    }
}

private extension Mark {
    var isOfThreads: Bool {
        switch self {
        case .code, .protection: false
        case .register, .newThreads, .step, .threadHandler: true
        }
    }

    /// What can be refused without a look at the target.
    func place() throws(MarkRefusal) -> MarkPlace {
        switch self {
        case .code(let at, let ours):
            guard !ours.isEmpty else { throw .nothingToChange }
            guard at % 4 == 0, ours.count % 4 == 0 else { throw .notAligned }
            guard ours.count <= MarkLimits.mostCode else { throw .tooLong }
            // The last page of all is no program's.
            guard at < .max - MarkLimits.page, at % MarkLimits.page + UInt64(ours.count) <= MarkLimits.page else { throw .crossesPage }
            return .code(at: at, count: ours.count)
        case .protection(let page, let ours):
            guard page % MarkLimits.page == 0 else { throw .notAligned }
            guard (0...7).contains(ours) else { throw .badProtection }
            return .protection(page: page)
        case .register(let thread, let slot, _): return .register(thread: thread, slot: slot)
        case .newThreads(let slot, _): return .newThreads(slot: slot)
        case .step(let thread): return .step(thread: thread)
        case .threadHandler(let thread, _): return .threadHandler(thread: thread)
        }
    }
}

/// Places that are back, as a trap may have been under way from one. Without this it would count as the program's own.
struct MarkLately {
    private struct Spot: Hashable { var thread: UInt64, at: UInt64 }
    private var code: [Range<UInt64>] = []
    private var threads: Set<UInt64> = []
    private var hasUnborn = false
    private var seen: [Spot: Int] = [:]

    mutating func add(_ part: MarkPart) {
        seen = [:]
        switch part.place {
        case .code(let at, let count): code.append(at..<at + UInt64(count))
        case .register(let thread, _), .step(let thread): threads.insert(thread)
        case .newThreads: hasUnborn = true
        case .protection, .taskHandler, .threadHandler: break
        }
        if code.count > MarkLimits.mostLines { code.removeFirst(code.count - MarkLimits.mostLines) }
        if threads.count > MarkLimits.mostThreads { threads = [] }
    }

    /// "Go on" a few times for one spot only: a mark that is not ours would come back for ever.
    mutating func takes(_ trap: MarkTrap, codeOnly: Bool) -> Bool {
        let isOfThread = !codeOnly && (hasUnborn || threads.contains(trap.thread))
        guard isOfThread || code.contains(where: { $0.contains(trap.at) }) else { return false }
        if seen.count > MarkLimits.mostThreads { seen = [:] }
        let count = seen[Spot(thread: trap.thread, at: trap.at), default: 0]
        guard count < MarkLimits.tries else { return false }
        seen[Spot(thread: trap.thread, at: trap.at)] = count + 1
        return true
    }
}
