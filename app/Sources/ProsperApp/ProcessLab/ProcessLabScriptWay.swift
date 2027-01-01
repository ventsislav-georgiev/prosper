import Foundation
import ProcessMemoryCore
import StatsCore

/// #3592: one value of a script for the hand.
struct ProcessLabScriptWrite: Equatable, Sendable {
    let address: UInt64
    /// Of bits all bytes that they touch; the neighbors are taken from what lies there when it is written.
    let bytes: [UInt8]
    let kind: KeptKind
}

/// What a call wants to write, once it is its turn.
enum ProcessLabScriptMade: Sendable {
    case writes([ProcessLabScriptWrite])
    /// It is not there, or the value does not fit: a sentence for the script, or an error in its line.
    case not(String), wrong(String)
}

/// #3597: what a call wants to hold, or let go of.
enum ProcessLabScriptWish: Sendable {
    /// `row`: of the list. `bytes`: nil: those that lie there.
    case value(row: KeptID?, at: UInt64, KeptKind, bytes: [UInt8]?)
    case not(String), wrong(String)
}

/// What became of one call that writes.
enum ProcessLabScriptWrote: Equatable, Sendable {
    case done, not(String), wrong(String)
    /// The person has to be asked first: whether the script may, and then whether the program may be changed at all.
    case asksScript, asksProgram
    /// The script or its program has ended.
    case gone
}

/// Whoever waits gets an answer also when the work that had it is dropped with its program. On the main actor only.
final class ProcessLabScriptOnce<Value: Sendable>: @unchecked Sendable {
    private var next: CheckedContinuation<Value, Never>?
    private let lost: Value
    init(_ next: CheckedContinuation<Value, Never>, lost: Value) { (self.next, self.lost) = (next, lost) }
    func give(_ value: Value) {
        next?.resume(returning: value)
        next = nil
    }
    deinit { next?.resume(returning: lost) }
}

/// #3592: what lay there before the first write of one run, and what it wrote last, bit by bit: so places that overlap need no order.
struct ProcessLabScriptOld {
    static let mostPlaces = 50_000, mostBytes = ProcessLabChanges.mostBytes / 4

    /// Eight bytes, the one at the lowest address in the lowest bits.
    private struct Word { var before: UInt64 = 0, written: UInt64 = 0, mask: UInt64 = 0, ground: Int32 = 0 }
    /// #3597: sixteen neighbors are one piece: in a row they take about a third of what an entry for each would.
    private struct Words {
        private var pieces: [UInt64: [Word]] = [:]
        /// nil: nothing of it was written.
        subscript(_ key: UInt64) -> Word? {
            get { pieces[key >> 4].flatMap { $0[Int(key & 15)].mask == 0 ? nil : $0[Int(key & 15)] } }
            set {
                pieces[key >> 4, default: [Word](repeating: Word(), count: 16)][Int(key & 15)] = newValue ?? Word()
                if newValue == nil, pieces[key >> 4]?.allSatisfy({ $0.mask == 0 }) == true { pieces[key >> 4] = nil }
            }
        }
    }
    private var words = Words(), places: [UInt64: (count: Int, kind: KeptKind)] = [:]
    /// Each word has a number of these: the name of a library is there once.
    private var grounds: [ProcessLabGround] = [.unknown], numbers: [ProcessLabGround: Int32] = [.unknown: 0]
    private var bits = 0
    /// Of the call that writes now: what it was the first to write.
    private var fresh: [UInt64: UInt64] = [:], freshPlaces: Set<UInt64> = []

    /// Places that were written; the old bytes that are kept for them.
    var count: Int { places.count }
    var bytes: Int { bits / 8 }

    /// Why these cannot be taken in too; nil: there is room. What has no way back is not written.
    func whyNot(_ writes: [ProcessLabScriptWrite]) -> String? {
        var new = 0, more = 0
        for write in writes {
            let known = places[write.address]?.count
            if known == nil { new += 1 }
            if known ?? 0 < write.bytes.count { more += write.bytes.count }
        }
        if count + new > Self.mostPlaces { return ProcessLabScriptWords.tooManyPlaces }
        return bytes + more > Self.mostBytes ? ProcessLabScriptWords.tooManyBytes : nil
    }

    /// The pieces of a place, each in one word: the word, its first bit there, the first byte of the piece and how many.
    private static func pieces(_ address: UInt64, _ count: Int, _ body: (_ word: UInt64, _ shift: Int, _ from: Int, _ count: Int) -> Void) {
        var from = 0
        while from < count {
            let at = address &+ UInt64(from), inside = Int(at & 7), length = min(8 - inside, count - from)
            body(at >> 3, 8 * inside, from, length)
            from += length
        }
    }
    private static func number(_ bytes: [UInt8], _ from: Int, _ count: Int, _ shift: Int) -> UInt64 {
        (0..<count).reduce(UInt64(0)) { $0 | UInt64(bytes[from + $1]) << UInt64(shift + 8 * $1) }
    }
    private static func own(_ kind: KeptKind, _ count: Int) -> [UInt8] {
        guard case .bits(let bits) = kind, bits.mask.count == count else { return [UInt8](repeating: 0xFF, count: count) }
        return bits.mask
    }

    mutating func begin() { (fresh, freshPlaces) = ([:], []) }

    mutating func wrote(_ address: UInt64, _ old: [UInt8], _ new: [UInt8], _ kind: KeptKind, _ ground: ProcessLabGround) {
        guard old.count == new.count, !new.isEmpty else { return }
        let mask = Self.own(kind, new.count), ground = number(of: ground)
        Self.pieces(address, new.count) { key, shift, from, count in
            let mine = Self.number(mask, from, count, shift), was = Self.number(old, from, count, shift), now = Self.number(new, from, count, shift)
            var word = words[key] ?? Word()
            // Another library lies there by now: what was kept belongs to one that is gone.
            if word.ground != 0, ground != 0, word.ground != ground {
                bits -= word.mask.nonzeroBitCount
                word = Word()
            }
            let first = mine & ~word.mask
            word.before |= was & first
            word.written = word.written & ~mine | now & mine
            word.mask |= mine
            if ground != 0 { word.ground = ground }
            words[key] = word
            bits += first.nonzeroBitCount
            if first != 0 { fresh[key, default: 0] |= first }
        }
        if let known = places[address] {
            if known.count < new.count { places[address] = (new.count, kind) } else if known.count == new.count { places[address]?.kind = kind }
        } else {
            places[address] = (new.count, kind)
            freshPlaces.insert(address)
        }
    }

    /// What this call wrote there was put back: it is as if the call had never been.
    mutating func putBack(_ address: UInt64, _ count: Int, _ kind: KeptKind) {
        let mask = Self.own(kind, count)
        Self.pieces(address, count) { key, shift, from, count in
            let gone = (fresh[key] ?? 0) & Self.number(mask, from, count, shift)
            guard gone != 0, var word = words[key] else { return }
            (word.before, word.written, word.mask) = (word.before & ~gone, word.written & ~gone, word.mask & ~gone)
            bits -= gone.nonzeroBitCount
            fresh[key] = (fresh[key] ?? 0) & ~gone
            words[key] = word.mask == 0 ? nil : word
        }
        if freshPlaces.remove(address) != nil { places[address] = nil }
    }

    /// The bytes from before lie here again: nothing of it is left to take back. A place goes once all its bytes have.
    mutating func areBack(_ backs: [ProcessLabBack]) {
        guard !backs.isEmpty else { return }
        for back in backs {
            Self.pieces(back.address, back.mask.count) { key, shift, from, count in
                guard var word = words[key] else { return }
                // #3597: another way back can have other bytes from before: a byte that differs is not back.
                let mine = word.mask & Self.number(back.mask, from, count, shift), differs = (word.before ^ Self.number(back.before, from, count, shift)) & mine
                let gone = (0..<8).reduce(UInt64(0)) { all, byte in
                    let one = UInt64(0xFF) << UInt64(8 * byte)
                    return differs & one == 0 ? all | mine & one : all
                }
                (word.before, word.written, word.mask) = (word.before & ~gone, word.written & ~gone, word.mask & ~gone)
                bits -= gone.nonzeroBitCount
                words[key] = word.mask == 0 ? nil : word
            }
        }
        places = places.filter { address, place in
            var isLeft = false
            Self.pieces(address, place.count) { key, shift, _, count in
                let all = count == 8 ? UInt64.max : (1 << UInt64(8 * count) - 1) << UInt64(shift)
                if let word = words[key], word.mask & all != 0 { isLeft = true }
            }
            return isLeft
        }
    }

    private mutating func number(of ground: ProcessLabGround) -> Int32 {
        if let number = numbers[ground] { return number }
        let number = Int32(clamping: grounds.count)
        grounds.append(ground)
        numbers[ground] = number
        return number
    }

    /// What was loaded where these were written, when it is known only later.
    mutating func knows(_ places: [(address: UInt64, count: Int)], on ground: ProcessLabGround.Map) {
        for place in places {
            let ground = number(of: ground(place.address))
            Self.pieces(place.address, place.count) { key, _, _, _ in if words[key]?.ground == 0 { words[key]?.ground = ground } }
        }
    }

    /// By address, no byte twice.
    var backs: [ProcessLabBack] {
        var all: [ProcessLabBack] = [], last: UInt64?
        for (address, place) in places.sorted(by: { $0.key < $1.key }) {
            let end = address &+ UInt64(place.count - 1)
            var from = address
            if let last, last >= address {
                if last >= end { continue }
                from = last + 1
            }
            last = end
            add(from, Int(end - from) + 1, from == address ? place.kind : nil, &all)
        }
        return all
    }

    /// Cut where the ground is another one.
    private func add(_ start: UInt64, _ count: Int, _ kind: KeptKind?, _ all: inout [ProcessLabBack]) {
        var before: [UInt8] = [], written: [UInt8] = [], mask: [UInt8] = [], at = start, ground: Int32 = 0
        func end() {
            guard let length = KeptLength(before.count) else { return }
            let isWhole = before.count == count
            all.append(ProcessLabBack(address: at, before: before, written: written, mask: mask, kind: isWhole ? kind ?? .bytes(length) : .bytes(length), show: .usual, ground: grounds[Int(ground)]))
        }
        Self.pieces(start, count) { key, shift, from, count in
            let word = words[key] ?? Word()
            if word.ground != ground, !before.isEmpty {
                end()
                (before, written, mask) = ([], [], [])
            }
            if before.isEmpty { (at, ground) = (start &+ UInt64(from), word.ground) }
            for byte in 0..<count {
                let shift = UInt64(shift + 8 * byte)
                before.append(UInt8(truncatingIfNeeded: word.before >> shift))
                written.append(UInt8(truncatingIfNeeded: word.written >> shift))
                mask.append(UInt8(truncatingIfNeeded: word.mask >> shift))
            }
        }
        end()
    }
}

/// #3592: one run of a script as the hand knows it: whether it may write, and the way back of what it wrote. It lives in the run, in its line of
/// the changes and in its runner; no setting and no file has any of it.
@MainActor
final class ProcessLabScriptWay {
    /// As the person calls it, cleaned.
    let script: String
    let program: ProcessIdentity?
    private weak var run: ProcessLabScriptRun?
    /// The scripts' one place at the tool.
    let desk: ProcessLabScriptDesk
    /// What the person said. Once, and for this run only.
    var answer: Bool?
    /// The question of the program itself was brought up, or its yes was there: this run never brings it up again.
    private(set) var hasAskedProgram = false
    /// Its line went from the changes to make room.
    private(set) var isCut = false
    private(set) var old = ProcessLabScriptOld()
    /// Goes up with each write.
    private(set) var turn = 0

    init(_ run: ProcessLabScriptRun, _ desk: ProcessLabScriptDesk) {
        (self.run, self.desk, program) = (run, desk, run.program)
        script = ProcessLabScriptQuestion(script: run.name, text: "", usual: nil).script
    }

    var count: Int { old.count }
    /// What its line counts for in the changes.
    var size: Int { max(old.bytes, old.count * ProcessLabChanges.least) }

    /// What stands in the way of a write at this moment; nil: nothing. Asked again right before each question to the tool.
    func obstacle(_ changing: ProcessLabSession.Changing, _ open: ProcessIdentity?) -> ProcessLabScriptWrote? {
        guard run?.mayAct == true, open == program else { return .gone }
        guard let answer else { return .asksScript }
        if !answer { return .not(ProcessLabScriptWords.saidNo) }
        if isCut { return .not(ProcessLabScriptWords.isCut) }
        guard changing != .yes else {
            hasAskedProgram = true
            return nil
        }
        return hasAskedProgram ? .not(ProcessLabScriptWords.mayNotChange) : .asksProgram
    }
    func willAskProgram() { hasAskedProgram = true }
    var mayAct: Bool { run?.mayAct == true }

    // MARK: what it holds (#3597). The values are in the hand, each with this way

    /// Set by the hand: lets go of all. It comes when Stop is pressed, and with the end.
    var onEnd: () -> Void = {}
    /// Ends when the tool has heard that.
    var goes: Task<Void, Never>?
    private var taken: [(row: KeptID?, address: UInt64, count: Int)] = []

    /// The person let go of this. A row with pointers may lead elsewhere the next time.
    func personTook(_ row: KeptID, _ hasPointers: Bool, _ address: UInt64, _ count: Int) {
        let row = hasPointers ? row : nil
        if !taken.contains(where: { $0.row == row && $0.address == address && $0.count == count }) { taken.append((row, address, count)) }
    }
    func isTaken(_ row: KeptID, _ address: UInt64, _ count: Int) -> Bool {
        taken.contains { $0.row == row || ($0.address >= address ? $0.address - address < UInt64(count) : address - $0.address < UInt64($0.count)) }
    }

    /// Its thread ends by itself.
    func stop() { run?.halt() }

    // MARK: what the session and the hand tell

    func begin() { old.begin() }
    func wrote(_ address: UInt64, _ before: [UInt8], _ new: [UInt8], _ kind: KeptKind, _ ground: ProcessLabGround) {
        old.wrote(address, before, new, kind, ground)
        turn += 1
    }
    func putBack(_ write: ProcessLabScriptWrite) { old.putBack(write.address, write.bytes.count, write.kind) }
    func knows(_ writes: [ProcessLabScriptWrite], on ground: ProcessLabGround.Map) { old.knows(writes.map { ($0.address, $0.bytes.count) }, on: ground) }
    func cut() { isCut = true }
    /// These have their bytes from before again; the others stay, for another press.
    func areBack(_ places: [ProcessLabBack]) { old.areBack(places) }
    /// It went with the program.
    func forget() { old = ProcessLabScriptOld() }
}

extension ProcessLabScriptWrite: SizesOnly { var sizes: String { "\(bytes.count) bytes" } }
extension ProcessLabScriptOld: SizesOnly { var sizes: String { "\(count) places, \(bytes) bytes" } }
// So that a held value can be compared.
extension ProcessLabScriptWay: Equatable {
    nonisolated static func == (a: ProcessLabScriptWay, b: ProcessLabScriptWay) -> Bool { a === b }
}
extension ProcessLabScriptWish: SizesOnly {
    var sizes: String { if case .value(_, _, let kind, _) = self { "\(kind.size) bytes" } else { "a sentence" } }
}
extension ProcessLabScriptMade: SizesOnly {
    var sizes: String { if case .writes(let all) = self { "\(all.count) places" } else { "a sentence" } }
}

extension ProcessLabScriptWords {
    static let saidNo = "You did not allow this script to change and hold values. Run it again to be asked again."
    static let mayNotChange = "This program may not be changed now. Run the script again to be asked again."
    static let isCut = "This script wrote nothing more: its line went from the window Changes to make room, and what it wrote now could not be taken back."
    static let tooManyPlaces = "One run can write at 50,000 places at most, so that all of them can be taken back. Nothing was written."
    static let tooManyBytes = "One run can write over 4 MB at most, so that all of it can be taken back. Nothing was written."
    static let noAnswerFromTool = "Prosper is still waiting for earlier answers, so this was not written. Try again in a moment."
    static let tooFast = "The value there changes too fast."
    static func held(_ address: UInt64) -> String { "The list holds a value at \(hex(address)). Nothing was written." }
    static func heldByOther(_ address: UInt64) -> String { "Another script holds a value at \(hex(address)). Nothing was written." }
    static func heldItself(_ address: UInt64) -> String { "This script holds a value at \(hex(address)) itself. Let go of it first. Nothing was written." }
    static func personLetGo(_ address: UInt64) -> String { "You let go of the value at \(hex(address)), so this run does not hold it again." }
    static func cannotHold(_ address: UInt64) -> String { "The value at \(hex(address)) cannot be held." }
    static let holdsNothing = "This script does not hold this value."
    static let tooLongToHold = "A value of more than 1,024 bytes cannot be held."
    static let rowDiffers = "This row is another one by now, so nothing was held."
    static func cannotWrite(_ address: UInt64, _ why: String) -> String { "Cannot write at \(hex(address)): \(why)" }
    static func pastEndToWrite(_ address: UInt64) -> String { "Cannot write at \(hex(address)): that goes past the last address there is." }
    /// After a call that failed on the way.
    static func stays(_ count: Int) -> String {
        count == 0 ? "Nothing of this call stays written." : count == 1 ? "1 place of this call stays written, and can be taken back." : "\(count) places of this call stay written, and can be taken back."
    }
}
