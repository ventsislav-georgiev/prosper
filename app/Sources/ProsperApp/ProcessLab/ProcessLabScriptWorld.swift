import Foundation
import ProcessMemoryCore
import StatsCore

/// #3545: why a call fails: a wrong value, or the program is gone. The script stops with it at its line, unless it catches it.
struct ProcessLabScriptFail: Error { let sentence: String }

/// Something that is not there is no error: nil and a sentence.
enum ProcessLabScriptFound<Value: Sendable>: Sendable {
    case found(Value)
    case not(String)
}

/// What the program answered.
enum ProcessLabScriptRead<Value: Sendable>: Sendable {
    case read(Value)
    case gone
    /// It could not be asked, in words.
    case not(String)
}

/// #3545: all that a script can learn and about what, or a made-up one. Nothing here writes into the program, pauses it or opens anything,
/// but for `hand`.
@MainActor
protocol ProcessLabScriptWorld: AnyObject, Sendable {
    /// The program that is open now: its number and its start. nil: none.
    var program: ProcessIdentity? { get }
    /// Called when that program ends, is closed, or another one is opened.
    var onEnd: () -> Void { get set }
    /// Shared by all scripts of one window.
    var desk: ProcessLabScriptDesk { get }
    /// #3592: whoever writes. nil: nothing can be written.
    var hand: ProcessLabHand? { get }
    /// #3593: whoever searches, for one run: each run asks for it once. nil: scripts cannot search.
    var seeker: (any ProcessLabScriptSeeker)? { get }

    var programName: String { get }
    /// nil: not known yet.
    func isIntel() async -> Bool?
    /// One question to the program. In the order asked for; a nil inside: nothing can be read there.
    func values(_ spots: [MemorySpot]) async -> ProcessLabScriptRead<[[UInt8]?]>
    func regions(from: Int) async -> ProcessLabScriptRead<(map: MachMap, bytes: UInt64, count: Int)>
    /// nil: they are still being read.
    func libraries() -> [PlaceEntry]?
    func address(_ text: String) async -> ProcessLabScriptFound<UInt64>
    func name(at address: UInt64) async -> String?
    /// A copy.
    func list() -> KeptList
    /// nil: the window Bytes goes there, else why not.
    func show(_ address: UInt64) -> String?
    /// A run has told its end.
    func runEnded()
}

/// #3545: what all scripts of one window share. The tool takes seven questions at once (LabWire.mostOpen) and the windows ask there
/// too, so the scripts have one place together and use it in turn, for one small question each. And one question to the person.
@MainActor
final class ProcessLabScriptDesk {
    /// Bytes and places of one question: as much as a table of names reads in one piece.
    nonisolated static let mostBytes = ProgramToolSource.mostBytes, mostPlaces = MemorySearch.most

    private var isTaken = false, waiting: [CheckedContinuation<Void, Never>] = []

    func enter() async {
        guard isTaken else { return isTaken = true }
        await withCheckedContinuation { waiting.append($0) }
    }
    /// The place goes to the one that waits longest.
    func leave() { if waiting.isEmpty { isTaken = false } else { waiting.removeFirst().resume() } }

    // MARK: the person

    var asker: (any ProcessLabScriptAsker)?
    private var open: (number: Int, done: CheckedContinuation<ProcessLabScriptReply, Never>)?
    private var last = 0

    /// Ends with the answer, or when its task is cancelled; then the question goes away. `mayAct` is asked right before it is shown.
    func ask(_ question: ProcessLabScriptQuestion, mayAct: () -> Bool) async -> ProcessLabScriptReply {
        guard let asker else { return .not(ProcessLabScriptWords.noWindow) }
        guard open == nil else { return .not(ProcessLabScriptWords.otherQuestion) }
        last += 1
        let mine = last
        return await withTaskCancellationHandler {
            await withCheckedContinuation { done in
                guard mayAct() else { return done.resume(returning: .not(ProcessLabScriptWords.gone)) }
                open = (mine, done)
                if let why = asker.show(question, { [weak self] in self?.end(mine, $0) }) { end(mine, .not(why)) }
            }
        } onCancel: { Task { @MainActor [weak self] in self?.takeAway(mine) } }
    }

    private func takeAway(_ number: Int) {
        guard open?.number == number else { return }
        asker?.takeAway()
        end(number, .not(ProcessLabScriptWords.gone))
    }

    /// Once for each question: what comes later belongs to none.
    private func end(_ number: Int, _ reply: ProcessLabScriptReply) {
        guard let one = open, one.number == number else { return }
        open = nil
        one.done.resume(returning: reply)
    }
}

/// #3545: one call on the main actor. Before each thing that it asks it looks whether its script may still act, and whether the
/// program is the one that the script was started on.
@MainActor
struct ProcessLabScriptTurn {
    let run: ProcessLabScriptRun, world: any ProcessLabScriptWorld

    var isMine: Bool {
        guard run.mayAct else { return false }
        return world.program == run.program
    }
    func check() throws { if !isMine { throw ProcessLabScriptFail(sentence: ProcessLabScriptWords.gone) } }

    /// One question, when it is this script's turn.
    private func ask<Value: Sendable>(_ question: () async -> ProcessLabScriptRead<Value>) async throws -> Value {
        await world.desk.enter()
        defer { world.desk.leave() }
        try check()
        let answer = await question()
        try check()
        switch answer {
        case .read(let value): return value
        case .gone: throw ProcessLabScriptFail(sentence: ProcessLabScriptWords.gone)
        case .not(let why): throw ProcessLabScriptFail(sentence: why)
        }
    }

    /// #3593: one question about what was found.
    func sought<Value: Sendable>(_ question: () async -> ProcessLabScriptSought<Value>) async throws -> ProcessLabScriptFound<Value> {
        await world.desk.enter()
        defer { world.desk.leave() }
        try check()
        let answer = await question()
        try check()
        switch answer {
        case .done(let value): return .found(value)
        case .gone: throw ProcessLabScriptFail(sentence: ProcessLabScriptWords.gone)
        case .not(let why): return .not(why.sentence)
        }
    }

    /// #3592: one call that writes. The hand sees to it that it may, and asks for the place at the tool itself.
    func write(_ make: @escaping @MainActor () async -> ProcessLabScriptMade) async throws -> ProcessLabScriptWrote {
        try await answer { $0.write(by: $1, make, $2) }
    }
    /// #3597: the same for one that holds, or lets go.
    func hold(_ make: @escaping @MainActor () async -> ProcessLabScriptWish) async throws -> ProcessLabScriptWrote { try await answer { $0.hold(by: $1, make, $2) } }
    func letGo(_ make: @escaping @MainActor () async -> ProcessLabScriptWish) async throws -> ProcessLabScriptWrote { try await answer { $0.letGo(by: $1, make, $2) } }

    private func answer(_ ask: (ProcessLabHand, ProcessLabScriptWay, @escaping @MainActor (ProcessLabScriptWrote) -> Void) -> Void) async throws -> ProcessLabScriptWrote {
        guard let hand = world.hand, let way = run.way else { return .gone }
        let wrote = await withCheckedContinuation { next in
            let once = ProcessLabScriptOnce(next, lost: ProcessLabScriptWrote.gone)
            ask(hand, way) { once.give($0) }
        }
        try check()
        return wrote
    }

    /// The question of the program itself. Its answer stands in the session.
    func askProgram() async {
        guard isMine, let hand = world.hand, let way = run.way else { return }
        way.willAskProgram()
        _ = await withCheckedContinuation { next in
            let once = ProcessLabScriptOnce(next, lost: false)
            hand.mayChange { once.give($0) }
        }
    }

    /// As few questions as their size allows.
    func values(_ spots: [MemorySpot]) async throws -> [[UInt8]?] {
        var all: [[UInt8]?] = [], from = 0
        while from < spots.count {
            var to = from, room = ProcessLabScriptDesk.mostBytes
            while to < spots.count, to - from < ProcessLabScriptDesk.mostPlaces, to == from || spots[to].count <= room {
                room -= spots[to].count
                to += 1
            }
            let part = Array(spots[from..<to]), values = try await ask { await world.values(part) }
            all += values.count == part.count ? values : part.map { _ in nil }
            from = to
        }
        return all
    }

    func regions(most: Int) async throws -> RegionWalk {
        var walk = RegionWalk(most: most)
        while !walk.isOver {
            let from = walk.from, page = try await ask { await world.regions(from: from) }
            walk.take(page.map, bytes: page.bytes, count: page.count)
        }
        return walk
    }

    /// The list with the addresses and values of now in these rows. It is a copy: the one in the window does not change.
    func read(_ ids: [KeptID], of old: KeptList) async throws -> KeptList {
        func spots(_ pieces: [KeptReads.Piece]) -> [MemorySpot] { pieces.map { MemorySpot(address: $0.address, count: $0.size) } }
        var list = old, round = KeptFollowRound()
        while let paths = round.next(in: list, for: ids) {
            var following = KeptFollowing(paths)
            while !following.pieces.isEmpty { following.take(try await values(spots(following.pieces))) }
            list.take(following)
        }
        let reads = list.reads(for: ids)
        list.take(try await values(spots(reads.pieces)), for: reads)
        return list
    }
}

enum ProcessLabScriptWords {
    static let gone = KeptTableWords.gone
    static let noProgram = "Open a program first: a script works on the program that is open."
    static let noWindow = "The question cannot be shown: the window Scripts is not open."
    static let otherSheet = "The question cannot be shown: something else is asked in the window Scripts."
    static let otherQuestion = "Another script is asking something. Ask again later."
    static let noAnswer = "No answer was given."
    static let noBytes = "The window Bytes is not open."
    static let typing = "Something is being typed in the window Bytes, so it stays where it is."
    static let onTheWay = "The window Bytes is on its way to a place that you asked for."
    static let librariesComing = "The libraries are still being read."
    static let chipComing = "The files of the program are still being read."

    static func hex(_ address: UInt64) -> String { "0x" + PlaceText.hex(address) }
    static func cannotRead(_ address: UInt64) -> String { "Cannot read \(hex(address)): nothing is there." }
    static func pastEnd(_ address: UInt64) -> String { "Cannot read \(hex(address)): that goes past the last address there is." }
    static func noName(_ address: UInt64) -> String { "Nothing at \(hex(address)) has a name." }
}
