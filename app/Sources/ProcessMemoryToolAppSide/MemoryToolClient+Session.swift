import Foundation
import ProcessMemoryCore
import ProcessMemoryToolCore

/// #3396: the client as the session of Process Lab asks it (MemoryTool): its questions as calls, and the answers back.
extension MemoryToolClient: MemoryTool {
    package func ask(_ question: MemoryAsk, _ answer: @escaping @Sendable (Result<MemoryAnswer, MemoryNo>) -> Void) {
        let call: LabCall
        do throws(MemoryNo) { call = try LabCall.of(question) } catch { return answer(.failure(error)) }
        self.call(call) { answer(MemoryAnswer.of($0)) }
    }

    /// #3615: a saved start for the next search for ways. No MemoryAsk, so that only who holds such a file can hand one over. `number`: 1 to
    /// LabWire.mostStarts; `address`: of the value in that start.
    package func takeStart(_ number: Int, address: UInt64, _ handed: LabHanded, _ answer: @escaping @Sendable (Result<MemoryAnswer, MemoryNo>) -> Void) {
        guard (1...LabWire.mostStarts).contains(number), let number = UInt32(exactly: number) else { return answer(.failure(.noStart)) }
        call(.takeStart(number, address: address, handed)) { answer(MemoryAnswer.of($0)) }
    }

    /// #3616: a list of paths from an earlier start, in place of the one that is there. No MemoryAsk, for the same reason.
    package func takePaths(_ handed: LabHanded, _ answer: @escaping @Sendable (Result<MemoryAnswer, MemoryNo>) -> Void) {
        call(.takePaths(handed)) { answer(MemoryAnswer.of($0)) }
    }
}

extension LabCall {
    /// The one place where an order of the panel becomes a call. A next search looks where the first one looked.
    package static func of(_ question: MemoryAsk) throws(MemoryNo) -> LabCall {
        // 0 is no set (LabCall.fits).
        func number(_ set: Int) throws(MemoryNo) -> UInt32 {
            guard let number = UInt32(exactly: set), number != 0 else { throw .setGone }
            return number
        }
        switch question {
        case .first(let search, let set, let isSmall):
            guard let step = UInt16(exactly: search.step ?? 0) else { throw .scan(.badStep) }
            return .scanStart(LabRule(search), step: step, search.area.pages, range: search.area.range, ending: search.area.ending, set: try number(set), isSmall: isSmall)
        case .next(let search, let set):
            guard let base = UInt32(exactly: search.base) else { throw .scan(.baseGone) }
            return .scanNext(LabRule(search), base: base, repeats: search.repeats, set: try number(set))
        case .undo(let set): return .scanUndo(set: try number(set))
        case .forget(let set): return .forget(set: try number(set))
        case .drop(let set): return .dropSet(try number(set))
        case .rows(let from, let count, let base, let set):
            guard let from = UInt64(exactly: from), let count = UInt16(exactly: count) else { throw .tooLong }
            guard let base = UInt32(exactly: base) else { throw .scan(.baseGone) }
            return .results(from: from, count: count, base: base, set: try number(set))
        case .values(let spots):
            var pieces: [LabPiece] = []
            for spot in spots {
                guard let count = UInt32(exactly: spot.count) else { throw .tooLong }
                pieces.append(LabPiece(address: spot.address, count: count))
            }
            return .readMany(pieces)
        case .askToChange: return .askToChange
        case .takeBack: return .takeBack
        case .change(let list): return .change(list)
        case .hold(let rows): return .hold(rows)
        case .letGo(let ids): return .letGo(ids)
        case .modulesStamp: return .modulesStamp
        case .modules(let from):
            guard let from = UInt32(exactly: from) else { throw .tooLong }
            return .modules(from: from)
        case .regions(let filter, let from):
            guard let from = UInt32(exactly: from) else { throw .tooLong }
            return .regions(filter, from: from)
        case .pause: return .pause
        case .goOn: return .goOn
        case .makeMap(let wish):
            guard wish.makesSense else { throw .scan(.badStep) }
            return .mapStart(wish)
        case .findPaths(let wish, let starts):
            guard wish.makesSense else { throw .badPaths }
            return .pathsStart(wish, starts: try numbers(starts))
        case .goOnPaths(let starts): return .pathsGoOn(starts: try numbers(starts))
        case .checkPaths(let address): return .checkPaths(address)
        case .answerPaths(let number, let goOn): return .pathsAnswer(number, goOn: goOn)
        case .paths(let from, let count, let bytes):
            guard let from = UInt64(exactly: from), let count = UInt16(exactly: count), let bytes = UInt8(exactly: bytes) else { throw .tooLong }
            return .paths(from: from, count: count, bytes: bytes)
        case .findTexts(let wish):
            guard wish.makesSense else { throw .badTexts }
            return .textsStart(wish)
        case .stopTexts(let keeps): return .textsStop(keeps: keeps)
        case .texts(let number, let from, let count):
            guard let from = UInt64(exactly: from), let count = UInt16(exactly: count) else { throw .tooLong }
            return .texts(number: number, from: from, count: count)
        }
    }
    /// None twice: so 16 at most.
    private static func numbers(_ starts: [Int]) throws(MemoryNo) -> [UInt32] {
        let numbers = starts.compactMap { (1...LabWire.mostStarts).contains($0) ? UInt32($0) : nil }
        guard numbers.count == starts.count, Set(numbers).count == numbers.count else { throw .noStart }
        return numbers
    }
}

extension LabRule {
    init(_ search: MemorySearch) {
        let rule = search.rule
        switch rule.subject {
        case .number(let type):
            self.init(rule.kind, type, first: search.first, second: search.second, isNot: rule.isNot, isPercent: rule.isPercent,
                      rounding: rule.rounding, locale: MemorySearch.locale)
        case .text: self.init(rule.kind, searchText: search.first, ignoresCase: search.ignoresCase, isNot: rule.isNot)
        case .bytes: self.init(rule.kind, searchBytes: search.first, isNot: rule.isNot)
        case .allNumbers:
            self.init(rule.kind, allNumbers: search.first, second: search.second, isNot: rule.isNot, isPercent: rule.isPercent, rounding: rule.rounding,
                      locale: MemorySearch.locale)
        case .bits: self.init(rule.kind, searchBits: search.first, isNot: rule.isNot)
        case .together: self.init(rule.kind, searchLine: search.first, isNot: rule.isNot)
        }
    }
}

extension MemoryAnswer {
    package static func of(_ reply: MemoryToolClient.Reply) -> Result<MemoryAnswer, MemoryNo> {
        switch reply {
        case .success(.started): .success(.started)
        case .success(.undone(let hits)): .success(.undone(found: Int(clamping: hits.count)))
        case .success(.forgotten): .success(.forgotten)
        case .success(.results(let rows)): .success(.rows(rows.map { MemoryRow(address: $0.address, old: $0.old, now: $0.now, form: $0.form, detail: $0.detail) }))
        case .success(.pieces(let pieces)): .success(.values(pieces))
        case .success(.asking): .success(.asking)
        case .success(.takenBack): .success(.takenBack)
        case .success(.changed(let list)): .success(.changed(list))
        case .success(.holding(let count)): .success(.holding(Int(count)))
        case .success(.modulesStamp(let stamp)): .success(.modulesStamp(stamp))
        case .success(.modules(let page)): .success(.modules(page))
        case .success(.changing): .success(.changing)
        case .success(.regions(let page)): .success(.regions(MachMap(regions: page.regions, isWhole: page.isWhole), bytes: page.bytes, count: Int(clamping: page.count)))
        case .success(.paused(let isPaused)): .success(.paused(isPaused))
        case .success(.heard): .success(.heard)
        case .success(.paths(let page)): .success(.paths(page))
        case .success(.texts(let page)): .success(.texts(page))
        case .success(.handed): .failure(.cannotHand)   // #3614: no MemoryAsk asks for a file, so none comes here
        case .success(.startTaken(let isOtherBuild)): .success(.startTaken(isOtherBuild: isOtherBuild))
        case .success(.pathsTaken(let count, let depth, let isOtherBuild)): .success(.pathsTaken(count: Int(clamping: count), depth: Int(depth), isOtherBuild: isOtherBuild))
        case .success(.refused(let no)): .failure(MemoryNo(no))
        case .failure(.tooMuch): .failure(.tooLong)
        case .failure(.badRule): .failure(.scan(.badRule))
        case .failure(.tooManyCalls): .failure(.busy)
        case .failure(.notOpen): .failure(.notOpen)
        case .failure(.ended): .failure(.over)
        }
    }
}

extension MemoryNo {
    package init(_ no: LabNo) {
        self = switch no {
        case .badRule: .scan(.badRule)
        case .badStep: .scan(.badStep)
        case .needsEarlierScan: .scan(.needsEarlierScan)
        case .firstScanOnly: .scan(.firstScanOnly)
        case .alreadyScanning: .scan(.alreadyScanning)
        case .otherType, .otherSubject: .otherKind
        case .nothingToUndo: .nothingToUndo
        case .unreadable: .unreadable
        case .file: .file
        case .onlyReading: .onlyReading
        case .changeNotAllowed: .changeNotAllowed
        case .alreadyAsking: .alreadyAsking
        case .mayChangeAlready: .mayChangeAlready
        case .noQuestion: .noQuestion
        case .tooManyHolds: .tooManyHolds
        case .noModuleList: .noModuleList
        case .tooManyModules: .tooManyModules
        case .neverPaused: .neverPaused
        case .mapRuns: .mapRuns
        case .baseGone: .scan(.baseGone)
        case .pathsRun: .pathsRun
        case .noMap: .noMap
        case .noLimit: .noLimit
        case .badPaths: .badPaths
        case .textsRun: .textsRun
        case .textsGone: .textsGone
        case .badTexts: .badTexts
        case .setGone: .setGone
        case .tooManySets: .tooManySets
        case .notInMap: .notInMap
        case .noPaths: .noPaths
        case .cannotHand: .cannotHand
        case .otherProgram: .otherProgram
        case .cannotTake: .cannotTake
        case .startsTooLarge: .startsTooLarge
        case .noFreeSpace: .noFreeSpace
        case .noStart: .noStart
        case .checkRuns: .checkRuns
        case .notInMemory: .notInMemory
        case .restGone: .restGone
        }
    }
}

extension MemoryNews {
    package init(_ event: MemoryToolEvent) {
        self = switch event {
        case .opened: .opened
        case .news(.progress(let done, let all, let set)): .progress(done: done, all: all, set: Int(set))
        case .news(.scanDone(let hits, let set)): .done(found: Int(clamping: hits.count), set: Int(set))
        case .news(.scanStopped(let why, let limit, let set)):
            switch why {
            case .cancelled: .stopped(.cancelled, set: Int(set))
            case .noRegions: .stopped(.noRegions, set: Int(set))
            case .results: .stopped(.results(limit: Int(clamping: limit)), set: Int(set))
            case .memory: .stopped(.memory(limit: Int(clamping: limit)), set: Int(set))
            case .disk: .stopped(.disk(limit: limit), set: Int(set))
            case .freeSpace: .stopped(.freeSpace(mustStay: limit), set: Int(set))
            case .baseGone: .stopped(.baseGone, set: Int(set))
            case .file: .stopped(.someFile, words: "The search stopped: its values could not be kept on the disk.", set: Int(set))
            }
        case .news(.mayChange(let how)): .mayChange(how)
        case .news(.letGo(let id, let why)): .letGo(id: id, why)
        case .news(.mapProgress(let now)): .mapProgress(now)
        case .news(.mapMade(let made)): .mapMade(made)
        case .news(.mapStopped(let why, let limit)): .mapStopped(words: why.words(limit: limit), isFull: why == .freeSpace)
        case .news(.repeated(let hits, let set)): .repeated(found: Int(clamping: hits.count), set: Int(set))
        case .news(.forgot(let numbers, let set)): .forgot(numbers.map(Int.init), set: Int(set))
        case .news(.pathsProgress(let now)): .pathsProgress(now)
        case .news(.pathsAsk(let ask)): .pathsAsk(ask)
        case .news(.pathsFound(let found)): .pathsFound(found)
        case .news(.pathsStopped(let why, let limit)): .pathsStopped(words: why.words(limit: limit), start: why.isOfStart ? Int(exactly: limit) : nil)
        case .news(.checkProgress(let now)): .checkProgress(now)
        case .news(.pathsChecked(let checked)): .pathsChecked(checked)
        case .news(.checkStopped(let why, let limit)): .checkStopped(why, limit: limit)
        case .news(.textsProgress(let now)): .textsProgress(now)
        case .news(.textsFound(let found)): .textsFound(found)
        case .news(.textsStopped(let number, let why)): .textsStopped(number: number, why)
        case .ended(let end): .over(end.over)
        }
    }
}

extension MemoryToolEnd {
    /// In words for a person. They name no program, no address and no value.
    package var over: MemoryOver {
        switch self {
        case .failed(let why):
            switch why {
            case .gone, .targetEnded: MemoryOver(.ended, why.words)
            case .cancelled: MemoryOver(.cancelled, why.words)
            case .unused: MemoryOver(.stopped, why.words)
            case .system, .itself, .parent, .anotherProgram, .otherUser, .apple, .hardened, .prosper, .protected, .unreadable, .no, .notAllowed:
                MemoryOver(.refused, why.words)
            }
        case .stopped: MemoryOver(.stopped, "The program was closed here.")
        case .lost: MemoryOver(.lost, "The part of Prosper that reads the program ended unexpectedly. Open the program again to go on.")
        case .notStarted: MemoryOver(.refused, "The part of Prosper that reads programs did not start.")
        case .foreign: MemoryOver(.broken, "The part that answered is not Prosper\u{2019}s own, so nothing was opened.")
        case .broken: MemoryOver(.broken, "The part of Prosper that reads the program gave an answer that makes no sense, so it was ended and its results are gone.")
        case .oldMacOS: MemoryOver(.refused, "Process Lab needs macOS 15.4 or later.")
        }
    }
}
