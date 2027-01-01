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

/// #3559: what a tool may do with its program, said once, before the question. No default value anywhere: whoever makes a tool says which.
package enum LabReach: UInt8, Sendable, CaseIterable {
    /// Process Lab: all calls; for changing, with a yes that says so.
    case lab = 1
    /// The question has no yes for changing, no LabHand is made, and only LabCall.isOnlyReading is answered.
    case onlyReading
}

package struct LabOpen: Equatable, Sendable {
    package let target: LabTarget
    /// Who asks, for the question. The tool cannot check it, so it cleans it and shows it as plain text (LabText).
    package let asker: String
    package let session: LabSession
    package let reach: LabReach
    /// A longer name is cut here, after a whole character: the tool takes none over LabWire.longestAsker.
    package init(target: LabTarget, asker: String, session: LabSession, reach: LabReach) {
        var kept = "", room = LabWire.longestAsker
        for character in asker {
            room -= character.utf8.count
            guard room >= 0 else { break }
            kept.append(character)
        }
        (self.target, self.asker, self.session, self.reach) = (target, kept, session, reach)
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
    /// #3560: started as only reading, and no call came for ten minutes (LabServerLimits.unused).
    case unused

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
        case .unused: "Access ended after ten minutes without use."
        }
    }
}

package struct LabPiece: Equatable, Sendable {
    package let address: UInt64, count: UInt32
    package init(address: UInt64, count: UInt32) { (self.address, self.count) = (address, count) }
}

/// What a rule looks for.
package enum LabSubject: UInt8, Sendable, CaseIterable { case number = 1, text, bytes, allNumbers, bits, together }

/// A rule as typed. The texts travel, never a Double or a pattern: ScanRule reads them in the tool, digit by digit.
package struct LabRule: Equatable, Sendable {
    package let kind: RuleKind, subject: LabSubject
    /// Beside all but a number of one type always `patternType`.
    package let type: ValueType
    /// The number, the text, the bytes in hex, the bits, the line of several values (ScanTogether.line), or the formula (#3496).
    package let first: String
    package let second: String
    package let ignoresCase: Bool, isNot: Bool, isPercent: Bool
    /// Whose decimal mark counts, for a number. The tool has no environment and does not know the person's.
    package let locale: String
    /// `rounded` beside all but a decimal.
    package let rounding: DecimalRounding

    /// What ScanRule says for all but a number of one type.
    package static let patternType = ValueType.uint8

    /// Any parts, also ones that contradict each other (`makesSense`).
    package init(_ kind: RuleKind, _ type: ValueType, subject: LabSubject = .number, first: String = "", second: String = "", ignoresCase: Bool = false,
                 isNot: Bool = false, isPercent: Bool = false, rounding: DecimalRounding = .rounded, locale: String) {
        (self.kind, self.type, self.subject, self.first, self.second) = (kind, type, subject, first, second)
        (self.ignoresCase, self.isNot, self.isPercent, self.rounding, self.locale) = (ignoresCase, isNot, isPercent, rounding, locale)
    }
    package init(_ kind: RuleKind, searchText: String, ignoresCase: Bool = false, isNot: Bool = false) {
        self.init(kind, Self.patternType, subject: .text, first: searchText, ignoresCase: ignoresCase, isNot: isNot, locale: "")
    }
    package init(_ kind: RuleKind, searchBytes: String, isNot: Bool = false) {
        self.init(kind, Self.patternType, subject: .bytes, first: searchBytes, isNot: isNot, locale: "")
    }

    package init(_ kind: RuleKind, allNumbers first: String, second: String = "", isNot: Bool = false, isPercent: Bool = false,
                 rounding: DecimalRounding = .rounded, locale: String) {
        self.init(kind, Self.patternType, subject: .allNumbers, first: first, second: second, isNot: isNot, isPercent: isPercent, rounding: rounding, locale: locale)
    }
    package init(_ kind: RuleKind, searchBits: String, isNot: Bool = false) {
        self.init(kind, Self.patternType, subject: .bits, first: searchBits, isNot: isNot, locale: "")
    }
    package init(_ kind: RuleKind, searchLine: String, isNot: Bool = false) {
        self.init(kind, Self.patternType, subject: .together, first: searchLine, isNot: isNot, locale: "")
    }

    /// No text is longer than the wire takes.
    var fits: Bool {
        first.utf8.count <= LabWire.longestFirst(kind, subject) && second.utf8.count <= LabWire.longestTyped && locale.utf8.count <= LabWire.longestTyped
    }

    /// False when its parts contradict each other: as ScanRule.makesSense, and what ScanRule cannot even be told. Prosper
    /// does not send such a rule, and the tool answers it with badRule.
    package var makesSense: Bool {
        // #3496: a formula alone, for one type of number. With a switch or a rounding the guard refuses it: it takes none of them.
        // Whether it can be read says ScanRule in the tool.
        if kind == .formula, subject != .number || first.isEmpty || first.unicodeScalars.count > ScanFormula.lengthLimit || !second.isEmpty { return false }
        guard !isNot || kind.takesNot, !isPercent || kind.takesPercent, !ignoresCase || subject == .text,
              rounding == .rounded || (subject == .number && type.isDecimal || subject == .allNumbers) && kind.takesRounding && !isPercent else { return false }
        if subject == .allNumbers { return type == Self.patternType }
        return subject == .number || type == Self.patternType && kind.takesPattern && !isPercent
    }
}

package enum LabCall: Equatable, Sendable {
    /// `from`: the number of the first region wanted. 0 looks anew, a higher one goes on in the same list.
    case regions(RegionFilter, from: UInt32)
    case readMany([LabPiece])
    /// `step` 0: the size of the type, or what the ending says: with one there is no step.
    /// #3600. `set`, here and below: whose results, by the number that Prosper gives, from 1 on. One above all before makes the set; one that is
    /// not there any more is refused (setGone), so a late call wakes none. `isSmall` counts when the set is made: a script's share of the limits.
    /// Prosper names the set in every call; the 1 here is for what has one only.
    case scanStart(LabRule, step: UInt16, RegionFilter, range: ScanRange = .all, ending: ScanEnding? = nil, set: UInt32 = 1, isSmall: Bool = false)
    /// #3458. `base`: the number of the finished search of this tool to compare with, from 1 on; 0: the last one. `repeats`: again and
    /// again until it is cancelled or nothing is left, as one step back.
    case scanNext(LabRule, base: UInt32 = 0, repeats: Bool = false, set: UInt32 = 1)
    case scanUndo(set: UInt32 = 1)
    /// Frees all hits with their files, the step back too. While a scan runs it is refused (alreadyScanning): cancel that first.
    /// The set and its counting stay.
    case forget(set: UInt32 = 1)
    /// #3600: the set is of no more use: its search ends and all of it is freed. A set that is not there is forgotten too.
    case dropSet(UInt32)
    /// The answer may have fewer rows than asked for, when they are long: go on at `from` and the rows that came. Without a
    /// row it is the end, always.
    /// #3458. `base`: as in scanNext: of which search the old values are.
    case results(from: UInt64, count: UInt16, base: UInt32 = 0, set: UInt32 = 1)
    /// #3411: the person is asked whether the program may be changed too. Reading goes on; the end comes as LabNews.mayChange.
    case askToChange
    /// The question goes away, or the yes that was given: then nothing is changed or held any more.
    case takeBack
    /// One after the other, each only while the expected bytes lie there. Nothing makes a page writable.
    case change([MemoryChange])
    /// These rows beside those held already.
    case hold([MemoryHold])
    case letGo([UInt32])
    /// #3422: one short read, to see whether `modules` would say something else.
    case modulesStamp
    /// The loaded files from this place in the list on. 0 reads the list anew, a higher one goes on in the same list.
    case modules(from: UInt32)
    /// #3451: the program stands still until `goOn`, the end of the yes or the end of the tool. Needs the yes for changing. While it is
    /// paused a second one is the same one.
    case pause
    /// Always allowed, also when nothing is paused.
    case goOn
    /// #3467: the end comes as LabNews.mapMade or mapStopped. The map before it goes; `cancel` ends it as it ends a scan.
    case mapStart(MemoryMapWish)
    /// #3478: on the map that is there. The end comes as LabNews.pathsFound or pathsStopped; the paths before it go. `cancel` ends it, and
    /// what was found stays. At a limit LabNews.pathsAsk comes and it waits for `pathsAnswer` with that number.
    /// #3615: only the ways that lead to the value in each of these starts too (`takeStart`); none twice. After this search, however it ends, no
    /// start is held any more; a refusal leaves them.
    case pathsStart(MemoryPathsWish, starts: [UInt32] = [])
    case pathsAnswer(UInt32, goOn: Bool)
    /// #3628: the search that was stopped goes on, when the last `pathsFound` said that something is left. On the map it was begun on, and with the
    /// same starts in the same order, which are taken anew before. The new list begins with the paths of the old one. Ends as `pathsStart`, but
    /// after a `pathsStopped` the old list and what is left are as they were. What is left goes with the map, with the next `pathsStart` and with
    /// every other list, and is never written.
    case pathsGoOn(starts: [UInt32] = [])
    /// As `results`: the answer may have fewer rows, and none is the end. Each path is followed now, and `bytes` read where it leads.
    case paths(from: UInt64, count: UInt16, bytes: UInt8)
    /// #3514: looks for the texts in the memory, never beside a search, a map or a search for paths. The end comes as LabNews.textsFound or
    /// textsStopped with its number. Another one while it runs takes its place. The hits of a search stay as they are.
    case textsStart(MemoryTextsWish)
    /// Ends the one that runs, and nothing else. `keeps`: what was found stays; else no place of a text is kept any more.
    case textsStop(keeps: Bool)
    /// As `results`: the texts of the start with this number, each read now.
    case texts(number: UInt32, from: UInt64, count: UInt16)
    /// #3614: the open file of the map that is there, when this address lies in it, or of the list of paths that is there. Nothing is made for
    /// it, and both stay as they are. Only the window of the paths asks (#3617), and no MemoryAsk does: no script, no agent and no ctl has a way here.
    case handMap(UInt64), handPaths
    /// #3615: the open file of a map that an earlier tool made of an earlier start of this program, and the address the value had then, for the next
    /// search for paths. Its number is from 1 to LabWire.mostStarts; the one that has it already goes. The file goes with the first byte of the
    /// frame. No MemoryAsk does this.
    case takeStart(UInt32, address: UInt64, LabHanded)
    /// #3616: the open file of a list of paths of an earlier start of this program. It takes the place of the list that is there, each path followed
    /// in the program as it runs now. As with `takeStart`, no MemoryAsk does this. A `cancel` that comes after it ends it (#3617).
    case takePaths(LabHanded)
    /// Keeps the paths of the list that lead to this address now, as a new list. The end comes as LabNews.pathsChecked or checkStopped; `cancel` ends
    /// it, and then, as after any other stop, the list is as it was. It never asks at a limit.
    case checkPaths(UInt64)
    /// #3617: the person forgets the saved starts: those that are held here go, and the list of paths when it was taken from one or a check made it of
    /// such a list. What works on them ends and says so. The answer is `forgotten`, also when there was nothing.
    /// #3682: `restToo`: what a stopped search with starts has left goes as well. false: the app takes back what it handed in for a search that came
    /// to nothing, and nobody forgot anything.
    case letGoStarts(restToo: Bool)

    /// #3559: what a tool that was started as only reading answers; any other call is refused. A list of what is allowed, without a default: a
    /// new call does not compile until somebody decides.
    package var isOnlyReading: Bool {
        switch self {
        case .regions, .readMany, .textsStart, .textsStop, .texts: true
        case .scanStart, .scanNext, .scanUndo, .forget, .dropSet, .results, .askToChange, .takeBack, .change, .hold, .letGo, .modulesStamp, .modules, .pause, .goOn,
             .mapStart, .pathsStart, .pathsGoOn, .pathsAnswer, .paths, .handMap, .handPaths, .takeStart, .takePaths, .checkPaths, .letGoStarts: false
        }
    }

    /// Both ends ask it: Prosper before it sends, the tool of whatever came.
    package var fits: Bool {
        switch self {
        case .scanUndo(let set), .forget(let set), .dropSet(let set): set != 0
        case .regions, .askToChange, .takeBack, .modulesStamp, .pause, .goOn, .mapStart, .pathsAnswer, .textsStop, .handMap, .handPaths, .takePaths, .checkPaths, .letGoStarts: true
        case .textsStart(let wish): wish.typed.utf8.count <= LabWire.longestFilter
        case .texts(_, _, let count): (1...MemoryTextsPage.most).contains(Int(count))
        case .pathsStart(let wish, let starts):
            wish.settings.lastOffsets.count <= PointerSearchSettings.depths.upperBound && starts.count <= LabWire.mostStarts && Set(starts).count == starts.count
        case .pathsGoOn(let starts): starts.count <= LabWire.mostStarts && Set(starts).count == starts.count
        case .takeStart(let number, _, _): (1...UInt32(LabWire.mostStarts)).contains(number)
        case .paths(_, let count, let bytes): (1...MemoryPathsPage.most).contains(Int(count)) && (1...MemoryPathsPage.mostBytes).contains(Int(bytes))
        case .modules(let from): from <= UInt32(ProgramModulePage.mostFiles)
        case .change(let list): MemoryChange.fits(list)
        case .hold(let rows): MemoryHold.fits(rows)
        case .letGo(let ids): (1...MemoryHold.most).contains(ids.count)
        case .readMany(let pieces):
            (1...LabWire.mostPieces).contains(pieces.count) && pieces.allSatisfy { $0.count > 0 }
                && pieces.reduce(UInt64(0)) { $0 + UInt64($1.count) } <= UInt64(LabWire.mostBytes)   // 1,000 times 4 GB at most
        case .scanStart(let rule, _, _, _, _, let set, _), .scanNext(let rule, _, _, let set): set != 0 && rule.fits
        case .results(_, let count, _, let set): set != 0 && (1...LabWire.mostRows).contains(Int(count))
        }
    }

    /// Prosper asks it before it sends. The tool does not end over it: it answers badRule.
    package var makesSense: Bool {
        switch self {
        case .scanStart(let rule, let step, _, let range, let ending, _, _):
            rule.makesSense && range.start < range.end && (ending == nil || step == 0 && rule.subject == .number)
        case .scanNext(let rule, _, _, _): rule.makesSense
        case .mapStart(let wish): wish.makesSense
        case .pathsStart(let wish, _): wish.makesSense
        case .textsStart(let wish): wish.makesSense
        case .regions, .readMany, .scanUndo, .forget, .dropSet, .results, .askToChange, .takeBack, .change, .hold, .letGo, .modulesStamp, .modules, .pause, .goOn, .pathsGoOn, .pathsAnswer, .paths, .textsStop, .texts, .handMap, .handPaths, .takeStart, .takePaths, .checkPaths, .letGoStarts: true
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
    /// How a text lies there; nil for all else.
    package let form: TextForm?
    /// Of all number types, single bits and several values. Never beside a form.
    package let detail: ScanDetail?
    package init(address: UInt64, old: [UInt8], now: [UInt8]?, form: TextForm? = nil, detail: ScanDetail? = nil) {
        (self.address, self.old, self.now, self.form, self.detail) = (address, old, now, form, detail)
    }
}

package struct LabHits: Equatable, Sendable {
    package let count: UInt64, notReadBytes: UInt64, dropped: UInt64
}

/// Why a call was not done. Nothing has changed.
package enum LabNo: UInt8, Sendable, CaseIterable {
    case badRule = 1, badStep, needsEarlierScan, firstScanOnly, otherType, alreadyScanning, nothingToUndo, unreadable
    /// The file of old values failed.
    case file
    /// The results are not those of a number of one type, and the rule looks for something else.
    case otherSubject
    /// The person allowed reading only. #3559: or the tool was started as only reading.
    case onlyReading
    /// macOS did not give the port that can change. The next change asks it anew.
    case changeNotAllowed
    /// One question at a time.
    case alreadyAsking
    case mayChangeAlready
    /// No question stands, and there is no yes to take back.
    case noQuestion
    /// Over MemoryHold.most, with those that are held. None was taken.
    case tooManyHolds
    /// The system knows of no list of loaded files that can be read here.
    case noModuleList
    /// The list is over a limit of ProgramModulePage. None of it is given.
    case tooManyModules
    /// #3451: LabBrakes.
    case neverPaused
    /// #3467: a map is being made: no search meanwhile, and no second one.
    case mapRuns
    /// #3458: the search to compare with is not kept any more, or never was.
    case baseGone
    /// #3478: the same of a search for paths.
    case pathsRun
    /// There is none to search.
    case noMap
    /// The search does not wait, or not for the answer to this question.
    case noLimit
    /// PointerSearchSettings.faults, or more paths than any search keeps.
    case badPaths
    /// #3514: texts are being looked for; the texts asked for are not kept any more; a wish that contradicts itself.
    case textsRun, textsGone, badTexts
    /// #3600: no set has this number any more, or none had it yet; over LabWire.mostSets.
    case setGone, tooManySets
    /// #3614: the address is not in the map; there is no list of paths; the file cannot be handed on, as names a person gave are in it or it
    /// is no clone.
    case notInMap, noPaths, cannotHand
    /// #3615: the saved start is of another program; its file is not as it should be; all of them together would be too large; too little room on
    /// the disk; the search names a start that is not here.
    case otherProgram, cannotTake, startsTooLarge, noFreeSpace, noStart
    /// #3616: the list of paths is being checked; nothing can be read at the address it would be checked for. Of `takePaths` also some above.
    case checkRuns, notInMemory
    /// #3628: nothing is left of a stopped search: it was done, or its map or its list is gone.
    case restGone
}

package enum LabReply: Equatable, Sendable {
    case regions(LabRegions)
    /// In the order asked for; nil: gone.
    case pieces([[UInt8]?])
    case started
    /// The result that counts again.
    case undone(LabHits)
    /// Nothing is held any more, and the disk is free.
    case forgotten
    case results([LabRow])
    /// The question stands.
    case asking
    case takenBack
    /// In the order asked for.
    case changed([MemoryChanged])
    /// How many rows are held now.
    case holding(UInt32)
    case modulesStamp(UInt64)
    case modules(ProgramModulePage)
    /// The program is just changing its list of loaded files. No fault: ask again later.
    case changing
    /// #3451: whether this tool holds the program now.
    case paused(Bool)
    /// #3478: of `pathsAnswer`, and of `textsStop`.
    case heard
    case paths(MemoryPathsPage)
    case texts(MemoryTextsPage)
    /// #3614: its file goes with the first byte of the frame.
    case handed(LabHanded)
    /// #3615: the program was another version then, so fewer paths may be left.
    case startTaken(isOtherBuild: Bool)
    /// #3616: how many paths, and the most steps one may have. #3628: as in startTaken.
    case pathsTaken(count: UInt64, depth: UInt8, isOtherBuild: Bool = false)
    case refused(LabNo)
}

/// Why a scan ended early. The result before it stands.
package enum LabStop: UInt8, Sendable, CaseIterable {
    case cancelled = 1, noRegions, results, memory, disk, freeSpace, file
    /// #3496: of a repeated search: the one it compares with is not kept any more.
    case baseGone
}

package enum LabNews: Equatable, Sendable {
    /// #3600: `set`, in the five of a search: whose it is.
    case progress(done: UInt64, all: UInt64, set: UInt32 = 1)
    case scanDone(LabHits, set: UInt32 = 1)
    /// `limit`: of what it ran into; 0 without one.
    case scanStopped(LabStop, limit: UInt64, set: UInt32 = 1)
    /// Also right after the opening, when the person allowed both at once.
    case mayChange(MemoryMayChange)
    /// This row is not held any more; the others are.
    case letGo(id: UInt32, MemoryObstacle)
    /// #3467: ten a second at most.
    case mapProgress(MemoryMapProgress), mapMade(MemoryMapMade)
    /// `limit` as in scanStopped.
    case mapStopped(MemoryMapStop, limit: UInt64)
    /// #3458: one run of a repeated search is over, and it goes on.
    case repeated(LabHits, set: UInt32 = 1)
    /// The numbers of earlier searches that made room. Said before the end of the search that needed it.
    case forgot([UInt32], set: UInt32 = 1)
    /// #3478: as often as mapProgress; none while it waits for an answer.
    case pathsProgress(MemoryPathsProgress), pathsAsk(MemoryPathsAsk), pathsFound(MemoryPathsFound)
    /// #3615: `limit` is the number of the start, when it is about one (MemoryPathsStop.isOfStart).
    case pathsStopped(MemoryPathsStop, limit: UInt64)
    /// #3616: the first as often as mapProgress. `limit`: of what it ran into; 0 without one.
    case checkProgress(MemoryPathsCheckProgress), pathsChecked(MemoryPathsChecked), checkStopped(MemoryPathsCheckStop, limit: UInt64)
    /// #3514: as often as mapProgress.
    case textsProgress(MemoryTextsProgress), textsFound(MemoryTextsFound), textsStopped(number: UInt32, MemoryTextsStop)

    /// Of a scan, a map, a search for paths or for texts. false: it goes on after a question and after each run of a repeated search (#3458), or
    /// its end comes next.
    var isEnd: Bool { switch self { case .pathsAsk, .repeated, .forgot: false; default: true } }
}
