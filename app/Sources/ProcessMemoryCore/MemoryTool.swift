import Foundation

// #3396: the memory tool as the session of Process Lab knows it. The session is in ProsperApp, which does not link the tool's
// own modules, so both sides meet in these words; ProcessMemoryToolAppSide turns them into calls of the wire.

/// One start of the tool for one program. Everything it says and answers comes from a thread of its own, in its order.
package protocol MemoryTool: AnyObject, Sendable {
    /// Once. The person is asked, then macOS may ask; `.opened` or `.over` follows.
    func start()
    /// `.over` follows.
    func stop()
    /// nil: ends the opening, or the search or map that is being made. What a search for paths has found stays. #3600: else the search of this
    /// set of results, and nothing else.
    func cancel(set: Int?)
    func ask(_ question: MemoryAsk, _ answer: @escaping @Sendable (Result<MemoryAnswer, MemoryNo>) -> Void)
}

extension MemoryTool {
    package func cancel() { cancel(set: nil) }
}

/// #3600: `set` is a set of results by the number that Prosper gives: from 1 on, going up, none twice in the life of a tool. The first search
/// with a new number makes it. A number is used once it was sent: after a first search that was refused and made no set, take a new one.
/// Prosper names it in every question; the 1 is for what has one set only.
package enum MemoryAsk: Equatable, Sendable {
    /// `rows`: `base` as in MemorySearch: of which search the old values are. `MemorySearch.most` at most. The answer may have fewer: go on behind them. None is the end.
    /// `isSmall`, when the set is made: it has a share of the limits only.
    case first(MemorySearch, set: Int = 1, isSmall: Bool = false), next(MemorySearch, set: Int = 1), undo(set: Int = 1)
    case rows(from: Int, count: Int, base: Int = 0, set: Int = 1), values([MemorySpot])
    /// All hits and the step back are of no more use. Not while a search runs: cancel it first.
    /// The set stays, and counts on.
    case forget(set: Int = 1)
    /// #3600: the set is of no more use, also while it searches. Always heard: with too many questions open it waits for a place and is not
    /// refused as busy, so the answer is `forgotten`, or the tool has ended. A set nobody drops would keep its memory and its disk.
    case drop(set: Int)
    /// #3411: whether the program may be changed too. The answer is `asking`; MemoryNews.mayChange says how it ended.
    /// `takeBack`: the question that stands, or the yes.
    case askToChange, takeBack
    /// `MemoryChange.most` at most. A change is taken back by the same one with new and expected bytes changed round.
    case change([MemoryChange])
    case hold([MemoryHold]), letGo([UInt32])
    /// #3422: whether the loaded files are still the same ones, and the files from this place in the list on. 0 looks anew.
    case modulesStamp, modules(from: Int)
    /// #3446, #3447: the regions the filter takes, which are also those of a first search with it, from this place in the list on. 0 looks anew.
    case regions(RegionFilter, from: Int)
    /// #3451: the program stands still until it goes on. Needs the yes for changing; the end of that yes or of the tool lets it go on too.
    case pause, goOn
    /// #3467: a map of the pointers, kept open in the tool. The one before it goes. Never beside a search.
    case makeMap(MemoryMapWish)
    /// #3478: the ways to an address, on the map that is there. The end comes as MemoryNews.pathsFound or pathsStopped; at a limit
    /// `pathsAsk` comes, and the search waits for `answerPaths` with its number.
    /// #3615: `starts`: only the ways that hold in these saved starts too, by the numbers they were handed over with. None is held after it.
    case findPaths(MemoryPathsWish, starts: [Int] = []), answerPaths(number: UInt32, goOn: Bool)
    /// #3628: goes on with the search that was stopped (MemoryPathsFound.restAt), on the same map and with the same starts in the same order. As
    /// `findPaths`, but after a pathsStopped the list and what is left are as they were.
    case goOnPaths(starts: [Int] = [])
    /// #3616: keeps only the paths that lead to this address now, never beside another long job. The end comes as MemoryNews.pathsChecked or
    /// checkStopped; until the first of them, and after the second, the list is as it was.
    case checkPaths(UInt64)
    /// `MemoryPathsPage.most` at most, each followed now, with so many bytes from where it leads.
    case paths(from: Int, count: Int, bytes: Int)
    /// #3514: the texts in the memory. The end comes as MemoryNews.textsFound or textsStopped. Another one while it runs takes its place.
    /// `stopTexts` ends the one that runs and no other work; not `keeps`: the places of the texts go too.
    case findTexts(MemoryTextsWish), stopTexts(keeps: Bool)
    /// `MemoryTextsPage.most` at most, of the start with this number, each read now. The answer may have fewer; none is the end.
    case texts(number: UInt32, from: Int, count: Int)
}

package struct MemorySpot: Equatable, Sendable {
    package let address: UInt64, count: Int
    package init(address: UInt64, count: Int) { (self.address, self.count) = (address, count) }
}

/// A search with its texts as typed: the tool reads them itself. They may be a password: they go to the tool and nowhere else.
package struct MemorySearch: Equatable, Sendable {
    /// Rows, or values, of one question; and bytes of all values of one.
    package static let most = 1000, mostBytes = 1 << 20
    /// For `first` and `second`, whatever the person's own decimal mark is.
    package static let locale = "en_US_POSIX"

    /// `step` is nil with an ending in `area`.
    package let rule: ScanRule, step: Int?, area: ScanArea
    package let first: String, second: String, ignoresCase: Bool
    /// #3458, for a next search: the number of the finished search to compare with; 0: the last one. And whether it goes on until it
    /// is cancelled.
    package var base = 0, repeats = false

    /// #3593: without a panel. The texts are those that `rule` was read from, in `locale`.
    package init(_ rule: ScanRule, step: Int, area: ScanArea, first: String, second: String = "", ignoresCase: Bool = false) {
        (self.rule, self.step, self.area, self.first, self.second, self.ignoresCase) = (rule, step, area, first, second, ignoresCase)
    }

    /// `fields`: those `rule` was read from.
    package init(_ rule: ScanRule, step: Int?, area: ScanArea, fields: ScanFields, locale: Locale) {
        (self.rule, self.step, self.area) = (rule, step, area)
        if let own = rule.own {
            // #3589: what the type makes of the typed numbers, a formula too.
            (first, second, ignoresCase) = (own.first, own.second, false)
            return
        }
        guard rule.kind != .formula else {
            // #3496: as it is: its decimal mark is a point everywhere, and a comma stands between two numbers.
            (first, second, ignoresCase) = (fields.formula, "", false)
            return
        }
        let marks = locale.decimalSeparator ?? "."
        func text(_ number: TypedValue?, _ typed: String, _ place: Int) -> String {
            guard rule.kind.typedValues > place else { return "" }
            if case .whole(let whole)? = number?.number { return "\(whole)" }   // typed in hex or as a sum
            return rule.subject.isNumber || rule.subject == .allNumbers ? String(typed.map { marks.contains($0) ? "." : $0 }) : typed
        }
        (first, second) = (text(rule.first, fields.searched(fields.value, locale: locale), 0), text(rule.second, fields.secondValue, 1))
        ignoresCase = rule.subject == .text && rule.kind.typedValues > 0 && fields.ignoresCase
    }
}

package enum MemoryAnswer: Equatable, Sendable {
    /// The end comes as `MemoryNews`.
    case started
    case undone(found: Int)
    /// Its disk is free again.
    case forgotten
    case rows([MemoryRow])
    /// In the order asked for; nil: cannot be read.
    case values([[UInt8]?])
    case asking, takenBack
    /// In the order asked for.
    case changed([MemoryChanged])
    /// How many rows are held now.
    case holding(Int)
    /// Another number whenever the program loaded or unloaded something.
    case modulesStamp(UInt64)
    case modules(ProgramModulePage)
    /// Of `modules`: the program is just changing its list. Ask again later.
    case changing
    /// As many as fit; `bytes` and `count`: of all of them. None is the end.
    case regions(MachMap, bytes: UInt64, count: Int)
    /// #3451: whether the tool holds the program now.
    case paused(Bool)
    /// #3478: the answer to the question was heard.
    case heard
    case paths(MemoryPathsPage)
    case texts(MemoryTextsPage)
    /// #3615: the saved start is there for the next search for ways. The program was another version then: fewer ways may be left.
    case startTaken(isOtherBuild: Bool)
    /// #3616: this list of paths is the one that is there now. `depth`: the most steps one may have.
    case pathsTaken(count: Int, depth: Int, isOtherBuild: Bool = false)
}

/// A hit.
package struct MemoryRow: Equatable, Sendable {
    package let address: UInt64
    /// At the search.
    package let old: [UInt8]
    /// nil: cannot be read.
    package var now: [UInt8]?
    package let form: TextForm?
    /// #3435: of all number types, single bits and several values.
    package let detail: ScanDetail?
    package init(address: UInt64, old: [UInt8], now: [UInt8]?, form: TextForm? = nil, detail: ScanDetail? = nil) {
        (self.address, self.old, self.now, self.form, self.detail) = (address, old, now, form, detail)
    }

    /// Bytes of it as text. Those of a text are the other program's: clean them before they are shown.
    package func text(_ bytes: [UInt8], _ subject: ScanSubject, hex: Bool, locale: Locale) -> String? {
        switch subject {
        case .number(let type): KeptValue.text(bytes, kind: type, hex: hex, locale: locale)
        // As the likeliest type. Bits and several values without what was searched for (ScanSought): their bytes.
        case .allNumbers:
            if case .types(let types)? = detail, let type = types.likeliest, bytes.count >= type.size {
                KeptValue.text(Array(bytes.prefix(type.size)), kind: type, hex: hex, locale: locale)
            } else { nil }
        case .text: ScanWords.text(ScanPlace(address: address, bytes: bytes, form: form))
        case .bytes, .bits, .together: bytes.compactMap { KeptValue.text([$0], kind: .uint8, hex: true, locale: locale)?.dropFirst(2) }.joined(separator: " ")
        }
    }
}

/// Why something was not done. Nothing has changed.
package enum MemoryNo: Error, Equatable, Sendable {
    case scan(ScanRefusal)
    /// The hits are of another kind than the rule.
    case otherKind
    case nothingToUndo, unreadable, file, tooLong, busy, notOpen
    case onlyReading, changeNotAllowed, alreadyAsking, mayChangeAlready, noQuestion, tooManyHolds
    case noModuleList, tooManyModules, neverPaused
    /// #3469: not paused, by the app itself; the tool never says these.
    case getsInputFirst, inputUnknown
    /// #3467: a map is being made.
    case mapRuns
    /// #3478: paths are being searched for; there is no map to search; the search stands at no such question; settings with a fault.
    case pathsRun, noMap, noLimit, badPaths
    /// #3514
    case textsRun, textsGone, badTexts
    /// #3600: no set has this number; there are too many.
    case setGone, tooManySets
    /// #3614: what cannot be saved as a start, or as its list of paths.
    case notInMap, noPaths, cannotHand
    /// #3615: why a saved start is not taken, and a search that names one that is not there.
    case otherProgram, cannotTake, startsTooLarge, noFreeSpace, noStart
    /// #3616: the list of paths is being checked; nothing can be read at the address it would be checked for.
    case checkRuns, notInMemory
    /// #3628: nothing is left of a stopped search, or its map is gone.
    case restGone
    /// `MemoryNews.over` says why.
    case over

    /// For a person, where ScanWords has none. Never what was searched for or found.
    package var words: String? {
        switch self {
        case .scan, .over: nil
        case .otherKind: "The results are of another kind than this search."
        case .nothingToUndo: "There is no step to go back to."
        case .unreadable: "The memory of this program could not be read."
        case .file: "The results could not be read from the disk."
        case .tooLong: "This is too long to search for."
        case .busy: "Prosper is still waiting for earlier answers. Try again in a moment."
        case .notOpen: "The program is not open yet."
        case .onlyReading: "You allowed Prosper to read this program, not to change it."
        case .changeNotAllowed: "macOS did not allow Prosper to change this program."
        case .alreadyAsking: "Prosper is asking you already."
        case .mayChangeAlready: "Prosper may change this program already."
        case .noQuestion: "Prosper is not asking you anything now."
        case .tooManyHolds: "Prosper holds \(MemoryHold.most) values at most."
        case .noModuleList: "This program does not say which files it has loaded."
        case .neverPaused: "Prosper never pauses this program: without it you could not go on."
        case .getsInputFirst: "This program gets your keys and clicks before other programs do. Paused, it would hold them up, so it is not paused."
        case .inputUnknown: "macOS does not say whether this program gets your keys and clicks before other programs do, so it is not paused."
        case .mapRuns: "Prosper is making a map of the pointers. Wait until it is done, or cancel it."
        case .pathsRun: "Prosper is searching for paths. Wait until it is done, or cancel it."
        case .noMap: "There is no map of the pointers to search. Make one first."
        case .noLimit: "The search is not waiting for an answer now."
        case .badPaths: "This search for paths cannot be done with these settings."
        case .textsRun: "Prosper is looking for texts. Wait until it is done, or stop it."
        case .textsGone: "These texts are not kept any more. Look for them again."
        case .badTexts: "Texts cannot be looked for with these settings."
        case .setGone: "The results of this search are not kept any more. Search again."
        case .tooManySets: "There are too many searches at a time. Close one first."
        case .notInMap: "This address is not in the map of the pointers."
        case .noPaths: "There are no paths to keep. Search for them first."
        case .cannotHand: "The map of the pointers could not be kept."
        case .otherProgram: "This saved start is of another program."
        case .cannotTake: "This saved start cannot be used any more. Forget it and save a new one."
        case .startsTooLarge: "The saved starts are too large together. Forget them and save fewer."
        case .noFreeSpace: "There is not enough free space on the disk to use this saved start."
        case .noStart: "One of the saved starts is not there any more. Try again."
        case .checkRuns: "Prosper is checking the paths. Wait until it is done, or cancel it."
        case .notInMemory: "This program has nothing at this address now."
        case .restGone: "This search cannot go on: the map it was begun on is gone. Search again."
        case .tooManyModules: "This program names more loaded files than Prosper can list."
        }
    }
}

package enum MemoryNews: Equatable, Sendable {
    case opened
    /// Of the one search that runs. #3600: `set`, in the five of a search: whose it is.
    case progress(done: UInt64, all: UInt64, set: Int = 1), done(found: Int, set: Int = 1)
    /// #3458: one run of a repeated search is over, and it goes on.
    case repeated(found: Int, set: Int = 1)
    /// Earlier searches that are not kept any more, by their numbers: there was no more room. Before the end of the search.
    case forgot([Int], set: Int = 1)
    /// `words`: said instead of those of ScanWords.
    case stopped(ScanStop, words: String? = nil, set: Int = 1)
    case mayChange(MemoryMayChange)
    /// This row is not held any more; the others are.
    case letGo(id: UInt32, MemoryObstacle)
    /// #3467: `words` nil: the person cancelled it. #3617: `isFull`: for want of free space.
    case mapProgress(MemoryMapProgress), mapMade(MemoryMapMade), mapStopped(words: String?, isFull: Bool = false)
    /// #3478
    case pathsProgress(MemoryPathsProgress), pathsAsk(MemoryPathsAsk), pathsFound(MemoryPathsFound), pathsStopped(words: String, start: Int? = nil)
    /// #3616: `limit` as in MemoryPathsCheckStop.words.
    case checkProgress(MemoryPathsCheckProgress), pathsChecked(MemoryPathsChecked), checkStopped(MemoryPathsCheckStop, limit: UInt64)
    /// #3514
    case textsProgress(MemoryTextsProgress), textsFound(MemoryTextsFound), textsStopped(number: UInt32, MemoryTextsStop)
    /// Once, and the last one.
    case over(MemoryOver)
}

package struct MemoryOver: Equatable, Sendable {
    package enum Kind: Sendable, CaseIterable {
        /// The program ended.
        case ended
        /// The tool went without a word.
        case lost
        case refused, cancelled, stopped
        /// What it says cannot be trusted, nor what it said.
        case broken
    }
    package let kind: Kind, words: String
    package init(_ kind: Kind, _ words: String) { (self.kind, self.words) = (kind, words) }
}

extension ScanProgress {
    package static func at(_ done: UInt64, of all: UInt64) -> ScanProgress { ScanProgress(done: done, all: all) }
}

extension ScanStop {
    /// The tool does not say which step failed.
    package static let someFile = ScanStop.file(OldValueFault(step: .write, code: 0))
}
