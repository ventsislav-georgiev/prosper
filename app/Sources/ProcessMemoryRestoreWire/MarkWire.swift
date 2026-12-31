import Foundation
import ProcessMemoryRestore
import ProsperAppStageCore

/// #3416: what the memory tool and the clean-up process say to each other, in the frames of StageFrame over one socket pair.
/// Numbers of a fixed length and nothing else, no text. Bytes go one way only, to the clean-up process, and are what the tool
/// will put into the target. The answers are a word, the number of a change or a question, a reason, or the id of a thread.
package enum MarkWire {
    package static let version: UInt8 = 1
    /// A page of code and what is around it: version, word, number, count of marks, kind, address, count of bytes.
    package static let longestToCleaner = 1 + 1 + 4 + 2 + 1 + 8 + 4 + MarkLimits.mostCode
    /// Version, word and the id of a thread.
    package static let longestToTool = 1 + 1 + 8
    /// The smallest mark: its kind and a thread.
    static let smallestMark = 1 + 8
    /// The clean-up process's first bytes, once it has proven the tool. The one thing the tool reads of an unproven pipe.
    package static let ask = StageFrame.wrap([version, 32])

    /// From the start of the clean-up process until it asks, and from there until the tool's first word.
    package static let startTime: UInt64 = 5000
    /// For the rest of a frame of which a part is there.
    package static let frameTime = MarkLimits.noteTime
    /// The longest wait for room in the pipe. The clean-up process may hold the target meanwhile, and its words are short.
    package static let toolWrites = MarkLimits.noteTime, cleanerWrites = MarkLimits.exitTime

    /// Whether these marks can go as one note.
    package static func fits(_ marks: [Mark]) -> Bool { MarkToolWord.note(1, marks).frame != nil }

    static func bytes(_ number: some FixedWidthInteger) -> [UInt8] { withUnsafeBytes(of: number.bigEndian) { Array($0) } }
}

/// The words of one direction. No kind stands for a word in both, so nobody can be sent his own words back.
package protocol MarkSpoken: Equatable, Sendable {
    /// Of a frame without its four bytes of length.
    static var longest: Int { get }
    /// Still counts from a process that is gone.
    var isLastWord: Bool { get }
    /// nil: it does not fit. It is not sent then.
    var frame: [UInt8]? { get }
    static func read(_ kind: UInt8, _ rest: inout MarkBytes) throws(StageDecoder.Problem) -> Self
}

/// The rest of a frame. Every number is there whole before it is made.
package struct MarkBytes {
    private var rest: ArraySlice<UInt8>
    package init(_ bytes: ArraySlice<UInt8>) { rest = bytes }
    package var count: Int { rest.count }

    mutating func take(_ count: Int) throws(StageDecoder.Problem) -> [UInt8] {
        guard count >= 0, count <= rest.count else { throw .payload }
        defer { rest = rest.dropFirst(count) }
        return Array(rest.prefix(count))
    }
    mutating func number<N: FixedWidthInteger>(_: N.Type = N.self) throws(StageDecoder.Problem) -> N {
        try take(N.bitWidth / 8).reduce(0) { $0 << 8 | N(truncatingIfNeeded: $1) }
    }
}

extension MarkToolWord: MarkSpoken {
    package static var longest: Int { MarkWire.longestToCleaner }
    /// The clean-up process looks for itself at what a tool that is gone has left.
    package var isLastWord: Bool { false }

    package var frame: [UInt8]? {
        let (kind, rest): (UInt8, [UInt8])
        switch self {
        case .take(let who): (kind, rest) = (1, MarkWire.bytes(who.pid) + MarkWire.bytes(who.version))
        case .note(let number, let marks):
            guard let count = UInt16(exactly: marks.count) else { return nil }
            var all = MarkWire.bytes(number) + MarkWire.bytes(count)
            for mark in marks {
                guard let bytes = Self.bytes(mark), all.count + bytes.count + 2 <= Self.longest else { return nil }
                all += bytes
            }
            (kind, rest) = (2, all)
        case .done(let number): (kind, rest) = (3, MarkWire.bytes(number))
        case .reopen(let number): (kind, rest) = (4, MarkWire.bytes(number))
        case .gone(let number): (kind, rest) = (5, MarkWire.bytes(number))
        case .yours(let thread): (kind, rest) = (6, MarkWire.bytes(thread))
        case .alive(let number): (kind, rest) = (7, MarkWire.bytes(number))
        case .takingBack: (kind, rest) = (8, [])
        case .leave: (kind, rest) = (9, [])
        }
        return StageFrame.wrap([MarkWire.version, kind] + rest)
    }

    package static func read(_ kind: UInt8, _ rest: inout MarkBytes) throws(StageDecoder.Problem) -> MarkToolWord {
        switch kind {
        case 1: return .take(MarkIdentity(pid: try rest.number(), version: try rest.number()))
        case 2:
            let number = try rest.number(UInt32.self), count = Int(try rest.number(UInt16.self))
            // Before room is made for so many.
            guard count * MarkWire.smallestMark <= rest.count else { throw .payload }
            var marks: [Mark] = []
            for _ in 0..<count { marks.append(try mark(&rest)) }
            return .note(number, marks)
        case 3: return .done(try rest.number())
        case 4: return .reopen(try rest.number())
        case 5: return .gone(try rest.number())
        case 6: return .yours(thread: try rest.number())
        case 7: return .alive(try rest.number())
        case 8: return .takingBack
        case 9: return .leave
        default: throw .kind
        }
    }

    private static func bytes(_ mark: Mark) -> [UInt8]? {
        switch mark {
        case .code(let at, let ours):
            guard ours.count <= MarkLimits.mostCode else { return nil }
            return [1] + MarkWire.bytes(at) + MarkWire.bytes(UInt32(ours.count)) + ours
        case .protection(let page, let ours): return [2] + MarkWire.bytes(page) + MarkWire.bytes(ours)
        case .register(let thread, let slot, let ours): return bytes(slot, ours).map { [3] + MarkWire.bytes(thread) + $0 }
        case .newThreads(let slot, let ours): return bytes(slot, ours).map { [4] + $0 }
        case .step(let thread): return [5] + MarkWire.bytes(thread)
        // The tool's port means nothing to the other side, which looks at `done` what lies there.
        case .threadHandler(let thread, _): return [6] + MarkWire.bytes(thread)
        }
    }

    private static func bytes(_ slot: MarkSlotPlace, _ ours: MarkSlot) -> [UInt8]? {
        guard let index = UInt8(exactly: slot.index) else { return nil }
        return [slot.kind == .stop ? 0 : 1, index] + MarkWire.bytes(ours.address) + MarkWire.bytes(ours.control)
    }

    private static func mark(_ rest: inout MarkBytes) throws(StageDecoder.Problem) -> Mark {
        switch try rest.number(UInt8.self) {
        case 1:
            let at = try rest.number(UInt64.self), count = try rest.number(UInt32.self)
            guard count <= UInt32(MarkLimits.mostCode) else { throw .payload }
            return .code(at: at, ours: try rest.take(Int(count)))
        case 2: return .protection(page: try rest.number(), ours: try rest.number())
        case 3: return .register(thread: try rest.number(), slot: try slot(&rest), ours: MarkSlot(address: try rest.number(), control: try rest.number()))
        case 4: return .newThreads(slot: try slot(&rest), ours: MarkSlot(address: try rest.number(), control: try rest.number()))
        case 5: return .step(thread: try rest.number())
        case 6: return .threadHandler(thread: try rest.number(), ours: nil)
        default: throw .payload
        }
    }

    /// Whether this Mac has such a slot is the journal's question.
    private static func slot(_ rest: inout MarkBytes) throws(StageDecoder.Problem) -> MarkSlotPlace {
        let kind = try rest.number(UInt8.self), index = Int(try rest.number(UInt8.self))
        guard kind <= 1 else { throw .payload }
        return MarkSlotPlace(kind == 0 ? .stop : .watch, index)
    }
}

extension MarkCleanerWord: MarkSpoken {
    package static var longest: Int { MarkWire.longestToTool }
    /// It ends right after it.
    package var isLastWord: Bool { if case .left = self { true } else { false } }

    package var frame: [UInt8]? {
        let (kind, rest): (UInt8, [UInt8]) = switch self {
        case .ready: (33, [])
        case .refused(let number, let why): (34, MarkWire.bytes(number) + [why.wireByte])
        case .noted(let number): (35, MarkWire.bytes(number))
        case .reopened(let number): (36, MarkWire.bytes(number))
        case .dropped(let number): (37, MarkWire.bytes(number))
        case .stillThere(let number): (38, MarkWire.bytes(number))
        case .areYouThere(let number): (39, MarkWire.bytes(number))
        case .newThread(let thread): (40, MarkWire.bytes(thread))
        case .goAhead: (41, [])
        case .left(let code): (42, [code.rawValue])
        }
        return StageFrame.wrap([MarkWire.version, kind] + rest)
    }

    package static func read(_ kind: UInt8, _ rest: inout MarkBytes) throws(StageDecoder.Problem) -> MarkCleanerWord {
        switch kind {
        case 33: return .ready
        case 34:
            let number = try rest.number(UInt32.self), byte = try rest.number(UInt8.self)
            guard let why = MarkRefusal.onWire.first(where: { $0.wireByte == byte }) else { throw .payload }
            return .refused(number, why)
        case 35: return .noted(try rest.number())
        case 36: return .reopened(try rest.number())
        case 37: return .dropped(try rest.number())
        case 38: return .stillThere(try rest.number())
        case 39: return .areYouThere(try rest.number())
        case 40: return .newThread(try rest.number())
        case 41: return .goAhead
        case 42:
            guard let code = MarkReport.Code(rawValue: try rest.number()) else { throw .payload }
            return .left(code)
        default: throw .kind
        }
    }
}

extension MarkRefusal {
    /// The kernel's own number stays in the clean-up process: nobody needs it, and a number nobody looks at could carry anything.
    var wireByte: UInt8 {
        switch self {
        case .notReady: 1
        case .takenAlready: 2
        case .wrongTarget: 3
        case .badNumber: 4
        case .nothingToChange: 5
        case .notAligned: 6
        case .tooLong: 7
        case .crossesPage: 8
        case .notRunnable: 9
        case .sharedLibrary: 10
        case .badProtection: 11
        case .noSuchSlot: 12
        case .slotInUse: 13
        case .overlaps: 14
        case .breakpointThere: 15
        case .noThread: 16
        case .tooManyLines: 17
        case .tooManyBytes: 18
        case .tooManyThreads: 19
        case .tooManyOpen: 20
        case .takingBack: 21
        case .noCleaner: 22
        case .failed(.gone): 23
        case .failed(.noThread): 24
        case .failed(.nothingThere): 25
        case .failed(.refused): 26
        case .failed(.notConfirmed): 27
        case .addsWriting: 28
        case .twoAddresses: 29
        }
    }

    /// One for each byte above.
    static let onWire: [MarkRefusal] = [
        .notReady, .takenAlready, .wrongTarget, .badNumber, .nothingToChange, .notAligned, .tooLong, .crossesPage, .notRunnable, .sharedLibrary,
        .badProtection, .noSuchSlot, .slotInUse, .overlaps, .breakpointThere, .noThread, .tooManyLines, .tooManyBytes, .tooManyThreads, .tooManyOpen,
        .takingBack, .noCleaner, .failed(.gone), .failed(.noThread), .failed(.nothingThere), .failed(.refused(0)), .failed(.notConfirmed),
        .addsWriting, .twoAddresses,
    ]
}

/// Takes any bytes in any pieces. After the first problem it stays broken: there is no way to find the next frame.
package struct MarkDecoder<Word: MarkSpoken>: StageTaking {
    private var kept: [UInt8] = []
    private var problem: StageDecoder.Problem?
    package var onlyLastWords = false
    package init() {}

    /// Not even a part of a frame is kept.
    package var isEmpty: Bool { kept.isEmpty }

    package mutating func push(_ bytes: [UInt8]) { if problem == nil { kept += bytes } }

    /// The next whole word, nil while its bytes are not all there.
    package mutating func next() throws(StageDecoder.Problem) -> Word? {
        if let problem { throw problem }
        do throws(StageDecoder.Problem) {
            while let length = try StageFrame.length(kept, longest: Word.longest),
                  let body = try StageFrame.cut(&kept, length: length, version: MarkWire.version) {
                var rest = MarkBytes(body[2...])
                let word = try Word.read(body[1], &rest)
                guard rest.count == 0 else { throw .payload }
                if !onlyLastWords || word.isLastWord { return word }
            }
            return nil
        } catch {
            (problem, kept) = (error, [])
            throw error
        }
    }
}
