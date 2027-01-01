import AppKit
@testable import ProcessMemoryCore
@testable import ProcessMemoryToolAppSide
@testable import ProcessMemoryToolCore
@testable import ProsperApp
import XCTest

/// #3617: the saved starts of one window over a made-up tool. Nothing is on screen and no program is read.
@MainActor
final class ProcessLabStartsTests: XCTestCase {
    private final class Fake: MemoryStartFile {
        let size: UInt64
        init(_ size: UInt64) { self.size = size }
    }
    private typealias Ask = LabMadeUpTool.StartsAsk

    @MainActor private final class Stage {
        let rig = LabSessionRig(), own: ProcessLabOwnNames, model: ProcessLabPaths
        private var files: [() -> Fake?] = []
        init() {
            own = ProcessLabOwnNames(session: rig.session, now: { 100 }, run: { $0() }, names: { _ in nil })
            model = ProcessLabPaths(session: rig.session, own: own, clock: ProcessLabClock(every: { LabSessionRig.Beat($0, true, $1) }, once: { LabSessionRig.Beat($0, false, $1) }), memory: ProcessLabPathsMemory())
        }
        var starts: ProcessLabStarts { model.starts }
        var tool: LabMadeUpTool { rig.tool }
        var line: ProcessLabStarts.Line { starts.line }
        var acts: [ProcessLabStarts.Act] { line.buttons.map(\.act) }
        func whyNot(_ act: ProcessLabStarts.Act) -> String? { line.buttons.first { $0.act == act }?.whyNot }
        /// Files that somebody still holds: an open one each.
        var held: Int { files.compactMap { $0() }.count }
        func file(_ size: UInt64) -> Fake {
            let file = Fake(size)
            files.append { [weak file] in file }
            return file
        }
        func give(_ size: UInt64) async {
            tool.give(.success(file(size)))
            await rig.settle()
        }
    }

    private static let sample = "/Users/example/Sample App.app/Contents/MacOS/Sample"
    private static func run(_ number: Int32, _ path: String = sample, name: String = "Sample App") -> ProcessLabChoice {
        LabSessionRig.program(100 + number, path, bundleID: "com.example.sample", start: Int(number), name: name)
    }

    private func stage(_ run: ProcessLabChoice? = run(1)) async -> Stage {
        let s = Stage()
        addTeardownBlock { @MainActor in s.model.close() }
        if let run { await open(s, run) }
        return s
    }
    private func open(_ s: Stage, _ run: ProcessLabChoice) async {
        await s.rig.open(run)
        XCTAssertTrue(s.model.stand == .open)
    }
    private func until(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ isSo: () -> Bool) async {
        let end = ContinuousClock.now + .seconds(60)
        while !isSo(), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(isSo(), what, file: file, line: line)
    }
    private func type(_ s: Stage, _ address: UInt64) { s.model.goTo.type("0x" + PlaceText.hex(address)) }

    /// Up to the question for the map.
    private func beginSave(_ s: Stage, _ address: UInt64) async {
        type(s, address)
        XCTAssertTrue(s.starts.whyNotSave == nil, s.starts.whyNotSave ?? "")
        let before = s.tool.asked.count
        s.starts.press(.save)
        await until("a map is asked for") { s.tool.asked.count > before }
    }
    private func map(_ s: Stage, _ size: UInt64 = 1 << 20) async {
        await s.rig.answer(.success(.started))
        await s.rig.say(.mapMade(MemoryMapMade(pointers: 1200, size: size, hasGaps: false, hasLoaded: false)))
    }
    private func save(_ s: Stage, _ address: UInt64, _ size: UInt64 = 320_000_000) async {
        await beginSave(s, address)
        await map(s, size)
        await until("the map is asked for as a file") { s.tool.startsAsked.last == .map(address) && !s.tool.givers.isEmpty }
        await s.give(size)
        await until("saved") { !s.starts.isBusy }
    }
    /// Two starts, the second runs.
    private func two() async -> Stage {
        let s = await stage()
        await save(s, 0x1000)
        await open(s, Self.run(2))
        await save(s, 0x2000)
        XCTAssertEqual(s.starts.starts.map(\.address), [0x1000, 0x2000])
        return s
    }
    private func beginSearch(_ s: Stage, isOther: Bool = false) async {
        s.starts.press(.search)
        for _ in s.starts.starts.dropFirst() {
            await until("a start is handed in") { !s.tool.tellers.isEmpty }
            s.tool.tell(.success(.startTaken(isOtherBuild: isOther)))
            await s.rig.settle()
        }
        await until("the search") { if case .findPaths? = s.tool.asked.last { true } else { false } }
    }
    private func search(_ s: Stage, _ count: UInt64 = 37) async {
        await beginSearch(s)
        await s.rig.answer(.success(.started))
        await s.rig.say(.pathsFound(MemoryPathsFound(count: count, end: .done)))
        await until("the list is asked for") { s.tool.startsAsked.last == .paths && !s.tool.givers.isEmpty }
        await s.give(5000)
        await until("the list is kept") { s.starts.list != nil && !s.starts.isBusy }
    }
    /// A third start with the list of two before it.
    private func third() async -> Stage {
        let s = await two()
        await search(s)
        await open(s, Self.run(3))
        return s
    }
    private func beginCheck(_ s: Stage, _ address: UInt64 = 0x3000, takes: Bool = true, size: UInt64 = 5000) async {
        type(s, address)
        let before = s.tool.asked.count
        s.starts.press(.check)
        if takes {
            await until("the list is handed in") { s.tool.startsAsked.last == .list(size) && !s.tool.tellers.isEmpty }
            s.tool.tell(.success(.pathsTaken(count: 37, depth: 5)))
        }
        await until("the check") { s.tool.asked.count > before && s.tool.asked.last == .checkPaths(address) }
    }
    private func check(_ s: Stage, kept: UInt64, takes: Bool = true, size: UInt64 = 5000) async {
        await beginCheck(s, takes: takes, size: size)
        await s.rig.say(.pathsChecked(MemoryPathsChecked(before: 37, kept: kept)))
        if kept > 0 {
            await until("what is left is asked for") { s.tool.startsAsked.last == .paths && !s.tool.givers.isEmpty }
            await s.give(4000)
        }
        await until("checked") { !s.starts.isBusy && s.starts.checked != nil }
    }

    // MARK: the table of Q5

    func testWhatItSaysFromNothingToAListOfTwoStarts() async {
        let s = await stage()
        XCTAssertEqual(s.line, .init(state: .nothing, sentence: "Saves where everything lies now. After the program starts again, Prosper can tell which ways still hold.",
                                     buttons: [.init(act: .save, title: "Save This Start", whyNot: "Type the address first")], starts: [], note: nil))
        await beginSave(s, 0x1000)
        XCTAssertEqual(s.line.state, .saving)
        XCTAssertEqual(s.line.sentence, s.model.progress)
        XCTAssertEqual(s.line.buttons, [.init(act: .cancel, title: "Cancel", whyNot: nil)])
        XCTAssertEqual(s.model.whyNotSearch, "A search runs already")
        await map(s)
        await until("the file") { !s.tool.givers.isEmpty }
        await s.give(320_000_000)
        await until("saved") { !s.starts.isBusy }
        XCTAssertEqual(s.line.state, .waitsForRestart)
        XCTAssertEqual(s.line.sentence, "This start is saved. Quit the program and start it again, then open it here.")
        XCTAssertEqual(s.acts, [.forget])
        XCTAssertEqual(s.line.starts.map(\.address), ["0x1000"])
        XCTAssertFalse(s.line.starts.contains { $0.time.isEmpty })

        type(s, 0x1008)
        XCTAssertEqual(s.line.state, .sameStart)
        XCTAssertEqual(s.line.sentence, "This start is saved already. Saving again replaces it.")
        XCTAssertEqual(s.acts, [.save])

        await s.rig.say(.over(MemoryOver(.ended, "gone")))
        XCTAssertEqual(s.line.state, .ended)
        XCTAssertEqual(s.line.sentence, "The program has ended. 1 start is saved. Start it again and open it here; Prosper asks you as before.")
        XCTAssertEqual(s.acts, [.openAgain, .forget])
        XCTAssertEqual(s.whyNot(.openAgain), "Start the program first")
        s.rig.session.programs([Self.run(2)])
        XCTAssertTrue(s.whyNot(.openAgain) == nil)
        s.starts.press(.openAgain)
        await s.rig.settle()
        XCTAssertEqual(s.line.state, .opening)
        XCTAssertEqual(s.rig.session.program, Self.run(2))
        await s.rig.say(.opened)

        XCTAssertEqual(s.line.state, .needsAddress)
        XCTAssertEqual(s.line.sentence, "Find the value again, then choose Find Ways to This Address.")
        XCTAssertEqual(s.whyNot(.save), "Type the address first")
        type(s, 0x2000)
        XCTAssertEqual(s.line.state, .ready)
        XCTAssertEqual(s.line.sentence, "Save this start too, and Prosper can compare both.")
        XCTAssertTrue(s.whyNot(.save) == nil)
        await save(s, 0x2000)
        XCTAssertEqual(s.line.state, .several)
        XCTAssertEqual(s.line.sentence, "2 starts saved, 640 MB.")
        XCTAssertEqual(s.line.buttons.map(\.title), ["Search With 2 Starts", "Forget Starts"])
        XCTAssertEqual(s.line.starts.map(\.address), ["0x1000", "0x2000"])

        await beginSearch(s)
        XCTAssertEqual(s.line.state, .searching)
        XCTAssertEqual(s.acts, [.cancel])
        XCTAssertEqual(s.tool.startsAsked.last, .start(1, 0x1000, 320_000_000), "the start that runs is not compared with itself")
        XCTAssertEqual(s.tool.asked.last, .findPaths(MemoryPathsWish(target: 0x2000), starts: [1]))
    }

    func testWhatItSaysOfAListInTheNextStart() async {
        let s = await third()
        XCTAssertEqual(s.starts.heldWords, "each held in 2 starts")
        XCTAssertEqual(s.line.state, .mayCheck)
        XCTAssertEqual(s.line.sentence, "These ways held in 2 starts. Find the value again and check them.")
        XCTAssertEqual(s.acts, [.check])
        XCTAssertEqual(s.whyNot(.check), "Type the address first")
        XCTAssertTrue(s.tool.startsAsked.isEmpty, "nothing by itself while nothing is on screen")

        await beginCheck(s)
        XCTAssertEqual(s.line.state, .checking)
        await s.rig.say(.checkProgress(MemoryPathsCheckProgress(done: 20, all: 40, kept: 12)))
        XCTAssertEqual(s.line.sentence, "Checking the ways: 50%, 12 still hold")
        await s.rig.say(.pathsChecked(MemoryPathsChecked(before: 37, kept: 31)))
        await until("what is left") { !s.tool.givers.isEmpty }
        await s.give(4000)
        await until("checked") { !s.starts.isBusy }
        XCTAssertEqual(s.line.state, .checked)
        XCTAssertEqual(s.line.sentence, "31 of 37 ways still hold. They have held in 3 starts.")
        XCTAssertEqual(s.acts, [.keep, .showAll])
        XCTAssertEqual(s.model.found?.count, 31)

        s.starts.press(.showAll)
        XCTAssertEqual(s.line.state, .taking)
        XCTAssertEqual(s.acts, [.cancel])
        await until("the older list") { !s.tool.tellers.isEmpty }
        XCTAssertEqual(s.tool.startsAsked.last, .list(5000))
        s.tool.tell(.success(.pathsTaken(count: 37, depth: 5)))
        await until("taken") { !s.starts.isBusy }
        XCTAssertEqual(s.line.state, .mayCheck)
        XCTAssertEqual(s.model.found?.count, 37)
        XCTAssertEqual(s.starts.heldWords, "each held in 2 starts")

        await check(s, kept: 0, takes: false)
        XCTAssertEqual(s.line.state, .noneLeft)
        XCTAssertEqual(s.line.sentence, "None of the 37 ways leads to this address. Check that it is the right one.")
        XCTAssertEqual(s.acts, [.showAll])
    }

    /// Another program by what macOS gives, whatever it is called; and the same one under another name.
    func testAnotherProgramIsToldByItsPathAndNotByItsName() async {
        let s = await stage()
        await save(s, 0x1000)
        await open(s, Self.run(2, "/Users/example/Other.app/Contents/MacOS/Other"))
        type(s, 0x2000)
        XCTAssertEqual(s.line.state, .otherProgram)
        XCTAssertEqual(s.line.sentence, "The saved starts are of Sample App, not of this program.")
        XCTAssertEqual(s.acts, [.forget])
        s.starts.press(.save)
        await s.rig.settle()
        XCTAssertTrue(s.tool.asked.isEmpty)
        XCTAssertEqual(s.starts.starts.count, 1)

        await open(s, Self.run(3, name: "Another Name"))
        type(s, 0x2000)
        XCTAssertEqual(s.line.state, .ready)
    }

    func testAnotherVersionIsComparedAndSaid() async {
        let s = await two()
        await beginSearch(s, isOther: true)
        await s.rig.answer(.success(.started))
        await s.rig.say(.pathsFound(MemoryPathsFound(count: 2, end: .done)))
        await until("the list") { !s.tool.givers.isEmpty }
        await s.give(10)
        await until("done") { !s.starts.isBusy }
        XCTAssertEqual(s.line.state, .otherVersion)
        XCTAssertEqual(s.line.sentence, "The program was updated since. Fewer ways may be found.")
        XCTAssertEqual(s.acts, [.search, .forget])
        XCTAssertEqual(s.model.found?.count, 2)
    }

    func testAStartThatIsRefusedSaysSoAndNoneIsSearchedWith() async {
        let s = await two()
        s.starts.press(.search)
        await until("handed in") { !s.tool.tellers.isEmpty }
        s.tool.tell(.failure(.cannotTake))
        await until("over") { !s.starts.isBusy }
        XCTAssertEqual(s.line.state, .refused)
        XCTAssertEqual(s.line.sentence, "This saved start cannot be used any more. Forget it and save a new one.")
        XCTAssertEqual(s.acts, [.forget])
        XCTAssertEqual(s.tool.startsAsked.last, .letGo)
        XCTAssertFalse(s.tool.asked.contains { if case .findPaths = $0 { true } else { false } })
    }

    /// Also when the search did not even begin: the tool would hold them on.
    func testAfterASearchThatCameToNothingTheToolHoldsNoStart() async {
        let s = await two()
        await beginSearch(s)
        await s.rig.answer(.failure(.pathsRun))
        await until("over") { !s.starts.isBusy }
        XCTAssertEqual(s.tool.startsAsked.last, .letGo)
        XCTAssertEqual(s.line.state, .several)
        XCTAssertEqual(s.starts.starts.count, 2)
    }

    /// #3628: the tool let go of them at the stop, so they are handed over once more, and no other.
    func testAStoppedSearchGoesOnWithTheSameStarts() async {
        let s = await two()
        func stop(_ count: UInt64, _ end: MemoryPathsFound.End, restAt: UInt16?) async {
            await s.rig.answer(.success(.started))
            await s.rig.say(.pathsFound(MemoryPathsFound(count: count, end: end, restAt: restAt)))
            await until("the list is asked for") { s.tool.startsAsked.last == .paths && !s.tool.givers.isEmpty }
            await s.give(5000)
            await until("the list is kept") { s.starts.list?.count == count && !s.starts.isBusy }
        }
        await beginSearch(s)
        await stop(5, .cancelled, restAt: 400)
        XCTAssertTrue(s.model.canGoOn)
        for isRefused in [true, false] {
            let handed = s.tool.startsAsked.count
            s.model.goOn()
            XCTAssertEqual(s.line.state, .searching)
            await until("the start is handed in") { !s.tool.tellers.isEmpty }
            XCTAssertEqual(Array(s.tool.startsAsked.dropFirst(handed)), [.start(1, 0x1000, 320_000_000)])
            s.tool.tell(.success(.startTaken(isOtherBuild: false)))
            await until("it goes on") { s.tool.asked.last == .goOnPaths(starts: [1]) && !s.tool.open.isEmpty }
            guard isRefused else { continue }
            await s.rig.answer(.failure(.busy))
            await until("over") { !s.starts.isBusy }
            XCTAssertEqual(s.starts.list?.count, 5, "what was found is still there")
            XCTAssertEqual(s.model.countWords, "5 ways, each held in 2 starts, cancelled: there may be more")
            XCTAssertTrue(s.model.canGoOn)
            XCTAssertEqual(s.tool.letGoRests, [false], "the tool keeps what is left, for nobody forgot anything")
        }
        await stop(9, .done, restAt: nil)
        XCTAssertEqual(s.model.countWords, "9 ways, each held in 2 starts")
        XCTAssertFalse(s.model.canGoOn)

        await beginSearch(s)
        await stop(5, .cancelled, restAt: 400)
        s.starts.press(.forget)
        XCTAssertFalse(s.model.canGoOn, "its starts are gone")
        XCTAssertEqual(s.tool.letGoRests, [false, true])
    }

    /// #3682: the end of the search was on its way when the starts were forgotten, and says that there is a rest. In the tool that is gone by now.
    func testForgettingWhileItSearchesOffersNoGoOn() async {
        for isMore in [false, true] {
            let s = await two()
            await beginSearch(s)
            await s.rig.answer(.success(.started))
            if isMore {
                await s.rig.say(.pathsFound(MemoryPathsFound(count: 5, end: .cancelled, restAt: 400)))
                await until("the list is asked for") { s.tool.startsAsked.last == .paths && !s.tool.givers.isEmpty }
                await s.give(5000)
                await until("the list is kept") { s.starts.list?.count == 5 && !s.starts.isBusy }
                s.model.goOn()
                await until("the start is handed in") { !s.tool.tellers.isEmpty }
                s.tool.tell(.success(.startTaken(isOtherBuild: false)))
                await until("it goes on") { s.tool.asked.last == .goOnPaths(starts: [1]) && !s.tool.open.isEmpty }
                await s.rig.answer(.success(.started))
            }
            s.starts.press(.forget)
            XCTAssertEqual(s.tool.letGoRests, [true])
            await s.rig.say(.pathsFound(MemoryPathsFound(count: 7, end: .cancelled, restAt: 600)))
            XCTAssertEqual(s.model.restAt, 600, "it was said")
            XCTAssertFalse(s.model.isBusy || s.starts.isBusy)
            XCTAssertEqual(s.model.count, 7, "the list stays")
            XCTAssertFalse(s.model.canGoOn)
            let asked = s.tool.asked.count
            s.model.goOn()
            await s.rig.settle()
            XCTAssertEqual(s.tool.asked.count, asked)
        }
    }

    /// #3682: a search without starts has nothing of them, whether it runs or was stopped when they are forgotten.
    func testForgettingLeavesGoOnOfASearchWithoutStarts() async {
        for runs in [false, true] {
            let s = await two()
            s.model.search()
            await until("the search") { if case .findPaths(_, starts: [])? = s.tool.asked.last { true } else { false } }
            await s.rig.answer(.success(.started))
            if runs { s.starts.press(.forget) }
            await s.rig.say(.pathsFound(MemoryPathsFound(count: 5, end: .cancelled, restAt: 400)))
            if !runs { s.starts.press(.forget) }
            XCTAssertEqual(s.starts.starts.count, 0)
            XCTAssertTrue(s.model.canGoOn, "\(runs)")
            s.model.goOn()
            await until("it goes on") { s.tool.asked.last == .goOnPaths(starts: []) }
        }
    }

    /// #3617: the ways of an earlier start stay when a search did not even begin.
    func testARefusedSearchKeepsTheWaysOfTheEarlierStart() async {
        let s = await third()
        type(s, 0x3000)
        s.model.search()
        await until("a map") { if case .makeMap? = s.tool.asked.last { true } else { false } }
        await map(s)
        await until("the search") { if case .findPaths? = s.tool.asked.last { true } else { false } }
        await s.rig.answer(.failure(.busy))
        XCTAssertFalse(s.model.isBusy)
        XCTAssertEqual(s.starts.list?.count, 37)
        XCTAssertEqual(s.line.state, .mayCheck)
        // One that began and failed: those are gone in the tool too.
        s.model.search()
        await until("the search") { !s.tool.open.isEmpty }
        await s.rig.answer(.success(.started))
        await s.rig.say(.pathsStopped(words: "No room."))
        XCTAssertTrue(s.starts.list == nil)
    }

    /// #3616: said before the check, which then keeps fewer ways.
    func testAListOfAnotherVersionSaysSo() async {
        let s = await third()
        s.model.isVisible = true
        await until("the list is handed in") { !s.tool.tellers.isEmpty }
        s.tool.tell(.success(.pathsTaken(count: 37, depth: 5, isOtherBuild: true)))
        await until("taken") { !s.starts.isBusy }
        XCTAssertEqual(s.line.sentence, "These ways held in 2 starts. The program was updated since. Find the value again and check them.")
        await check(s, kept: 3, takes: false)
        XCTAssertEqual(s.line.sentence, "3 of 37 ways still hold. They have held in 3 starts. The program was updated since.")
        s.starts.press(.forget)
        XCTAssertFalse(s.line.sentence.contains("updated"))
    }

    /// A map that was refused for another reason than the one before it.
    func testAFullDiskIsNotSaidOfTheNextRefusal() async {
        let s = await stage(), session = s.rig.session
        await beginSave(s, 0x1000)
        await s.rig.answer(.success(.started))
        await s.rig.say(.mapStopped(words: "no room", isFull: true))
        XCTAssertTrue(session.mapWasFull)
        XCTAssertNotNil(session.findTexts(readOnlyToo: false, least: 4, typed: ""))
        session.makeMap()
        XCTAssertEqual(session.pointersMap, .failed(MemoryNo.textsRun.words ?? ""))
        XCTAssertFalse(session.mapWasFull)
    }

    func testNoRoomOnTheDiskKeepsTheOthers() async {
        let s = await stage()
        await save(s, 0x1000)
        await open(s, Self.run(2))
        await beginSave(s, 0x2000)
        await s.rig.answer(.success(.started))
        await s.rig.say(.mapStopped(words: "no room", isFull: true))
        await until("over") { !s.starts.isBusy }
        XCTAssertEqual(s.line.state, .noRoom)
        XCTAssertEqual(s.line.sentence, "There is not enough free space to save this start.")
        XCTAssertEqual(s.starts.starts.map(\.address), [0x1000])
        XCTAssertEqual(s.acts, [.save])
    }

    // MARK: how many, and how large

    func testAFifthStartIsRefusedAndTheSameOneIsReplaced() async {
        let s = await stage()
        for number in 1...4 {
            if number > 1 { await open(s, Self.run(Int32(number))) }
            await save(s, UInt64(number) * 0x1000, 1000)
        }
        XCTAssertEqual(s.line.state, .several)
        XCTAssertTrue(s.starts.whyNotSave == nil, "the one that runs can be saved again")
        await save(s, 0x4008, 1000)
        XCTAssertEqual(s.starts.starts.map(\.address), [0x1000, 0x2000, 0x3000, 0x4008])
        XCTAssertEqual(s.held, 4, "the older file is closed")

        await open(s, Self.run(5))
        type(s, 0x5000)
        XCTAssertEqual(s.line.state, .full)
        XCTAssertEqual(s.line.sentence, "4 starts are saved, which is the most.")
        XCTAssertEqual(s.acts, [.forget])
        s.starts.press(.save)
        await s.rig.settle()
        XCTAssertTrue(s.tool.asked.isEmpty)
        XCTAssertFalse(s.starts.isBusy)
    }

    func testAllTogetherAreAtMost20GB() async {
        let s = await stage(), half = ProcessLabStarts.mostBytes / 2
        await save(s, 0x1000, half)
        await open(s, Self.run(2))
        await beginSave(s, 0x2000)
        await map(s, half + 1)
        await until("over") { !s.starts.isBusy }
        XCTAssertEqual(s.line.note, ProcessLabStarts.tooLarge)
        XCTAssertTrue(s.tool.startsAsked.isEmpty, "the map is not even handed over")
        // What is handed over is what counts.
        await beginSave(s, 0x2000)
        await map(s, 10)
        await until("the file") { !s.tool.givers.isEmpty }
        await s.give(.max)
        await until("over") { !s.starts.isBusy }
        XCTAssertEqual(s.line.note, ProcessLabStarts.tooLarge)
        XCTAssertEqual(s.held, 1)
        await save(s, 0x2000, half)
        XCTAssertTrue(s.line.note == nil)
        XCTAssertEqual(s.starts.size, ProcessLabStarts.mostBytes)
        // The same start again counts once.
        await save(s, 0x2008, half)
        XCTAssertEqual(s.starts.starts.count, 2)
    }

    func testAProgramThatRunsFromATemporaryPlaceIsNotSaved() async {
        let s = await stage(Self.run(1, "/private/var/folders/x/AppTranslocation/1/d/Sample.app/Contents/MacOS/Sample"))
        type(s, 0x1000)
        XCTAssertEqual(s.whyNot(.save), ProcessLabStarts.moves)
    }

    /// Each start counts once. S3: one that the ways were found or checked in already has nothing to say about them.
    func testHowManyStartsAWayHeldIn() async {
        let s = await two()
        await search(s)
        type(s, 0x2000)
        XCTAssertEqual(s.starts.whyNotCheck, "Start the program again first", "found in this start")
        await open(s, Self.run(3))
        await check(s, kept: 31)
        XCTAssertEqual(s.starts.heldWords, "each held in 3 starts")
        s.starts.press(.keep)
        XCTAssertEqual(s.starts.list?.count, 31)
        XCTAssertTrue(s.starts.checked == nil)
        XCTAssertEqual(s.starts.whyNotCheck, "Start the program again first", "checked in this start")
        s.starts.press(.check)
        await s.rig.settle()
        XCTAssertFalse(s.starts.isBusy)
        await open(s, Self.run(4))
        XCTAssertEqual(s.line.state, .mayCheck)
        await check(s, kept: 30, size: 4000)
        XCTAssertEqual(s.line.sentence, "30 of 31 ways still hold. They have held in 4 starts.")
        // A check after a check keeps what the one before left.
        await open(s, Self.run(5))
        XCTAssertEqual(s.starts.heldWords, "each held in 4 starts", "what waits for the person stays")
        await check(s, kept: 1, size: 4000)
        XCTAssertEqual(s.line.sentence, "1 of 30 ways still holds. It has held in 5 starts.")
        XCTAssertEqual(s.model.countWords, "1 way, held in 5 starts")
        XCTAssertEqual(s.starts.starts.count, 2)
    }

    // MARK: what comes late, and closing

    private func assertNothing(_ s: Stage, _ what: String, file: StaticString = #filePath, line: UInt = #line) async {
        await until("\(what): no file is open", file: file, line: line) { s.held == 0 }
        XCTAssertTrue(s.starts.starts.isEmpty && s.starts.list == nil && s.starts.checked == nil && !s.starts.isBusy, what, file: file, line: line)
    }

    func testAFileThatComesLateIsClosedAndChangesNothing() async {
        for way in ["forget", "close", "another", "cancel"] {
            let s = await stage()
            await beginSave(s, 0x1000)
            await map(s)
            await until("the file") { !s.tool.givers.isEmpty }
            let tool = s.tool
            switch way {
            case "forget": s.starts.press(.forget)
            case "close": s.model.close()
            case "another": await open(s, Self.run(2))
            default: s.starts.press(.cancel)
            }
            tool.give(.success(s.file(9)))
            await s.rig.settle()
            await assertNothing(s, way)
        }
    }

    func testForgettingAndClosingInTheMiddleOfEachWork() async {
        for closes in [false, true] {
            func letGo(_ s: Stage, _ what: String) async {
                XCTAssertTrue(s.starts.isBusy, what)
                let tool = s.tool
                if closes { s.model.close() } else { s.starts.press(.forget) }
                XCTAssertEqual(tool.startsAsked.last, .letGo, what)
                XCTAssertEqual(tool.said.last, "cancel", what)
                await assertNothing(s, what)
            }
            var s = await two()
            await beginSave(s, 0x2008)
            await letGo(s, "saving")
            s = await two()
            await beginSearch(s)
            await s.rig.answer(.success(.started))
            await letGo(s, "searching")
            s = await third()
            await beginCheck(s)
            await letGo(s, "checking")
            await s.rig.say(.pathsChecked(MemoryPathsChecked(before: 37, kept: 31)))
            await assertNothing(s, "a check that ends late")
            XCTAssertTrue(s.model.found == nil)
        }
    }

    func testTheStartsStayWhenTheProgramEndsAndGoWithForget() async {
        let s = await third()
        XCTAssertEqual(s.held, 3)
        await check(s, kept: 31)
        XCTAssertEqual(s.held, 4)
        await s.rig.say(.over(MemoryOver(.ended, "gone")))
        XCTAssertEqual(s.line.state, .ended)
        XCTAssertEqual(s.starts.starts.count, 2)
        XCTAssertEqual(s.held, 4)
        s.starts.press(.forget)
        await assertNothing(s, "forgotten after the end")
        XCTAssertEqual(s.line.state, .nothing)
    }

    /// N2: the list on screen goes when it came from a start, and stays when a search found it in this one.
    func testForgettingTakesTheListOfAStartFromTheScreen() async {
        var s = await third()
        await check(s, kept: 31)
        XCTAssertEqual(s.model.found?.count, 31)
        s.starts.press(.forget)
        XCTAssertTrue(s.model.found == nil)
        XCTAssertEqual(s.tool.startsAsked.last, .letGo)
        s = await two()
        await search(s)
        s.starts.press(.forget)
        XCTAssertEqual(s.model.found?.count, 37)
        XCTAssertTrue(s.starts.heldWords == nil)
    }

    /// The tool had taken the list when the cancel or the forgetting came to it: what stood on screen is not there any more.
    func testAListThatWasTakenAllTheSameIsLetGo() async {
        for act in [ProcessLabStarts.Act.cancel, .forget] {
            let s = await third()
            await check(s, kept: 31)
            XCTAssertEqual(s.model.found?.count, 31)
            s.starts.press(.showAll)
            await until("handed in") { !s.tool.tellers.isEmpty }
            s.starts.press(act)
            let before = s.tool.startsAsked.filter { $0 == .letGo }.count
            s.tool.tell(.success(.pathsTaken(count: 37, depth: 5)))
            await until("let go") { s.tool.startsAsked.filter { $0 == .letGo }.count == before + 1 }
            XCTAssertTrue(s.model.found == nil, "\(act)")
            XCTAssertEqual(s.starts.checked?.count, act == .cancel ? 31 : nil)
        }
    }

    func testTheListIsHandedInOnceWhenSomethingCanBeSeen() async {
        let s = await third()
        s.model.isVisible = true
        await until("handed in") { !s.tool.tellers.isEmpty }
        XCTAssertEqual(s.line.state, .taking)
        s.starts.press(.cancel)
        s.tool.tell(.failure(.cannotTake))
        await s.rig.settle()
        XCTAssertEqual(s.line.state, .mayCheck)
        s.model.isVisible = false
        s.model.isVisible = true
        await s.rig.settle()
        XCTAssertEqual(s.tool.startsAsked.filter { $0 == .list(5000) }.count, 1)
    }

    func testAPlainSearchPutsTheListOfTheStartsAway() async {
        let s = await two()
        await search(s)
        type(s, 0x2000)
        s.model.search()
        await until("a search without starts") { s.tool.asked.last == .findPaths(MemoryPathsWish(target: 0x2000)) }
        await s.rig.answer(.success(.started))
        await s.rig.say(.pathsFound(MemoryPathsFound(count: 90, end: .done)))
        XCTAssertTrue(s.starts.list == nil && s.starts.heldWords == nil)
        XCTAssertEqual(s.starts.starts.count, 2)
    }

    // MARK: #3618: sec-1, S1 and S2

    /// S1: the starts are forgotten, or the program goes, after the tool said what it kept and before anything was done with that.
    func testACheckWhoseEndComesTogetherWithForgetLeavesNothing() async {
        let none = MemoryNews.pathsChecked(MemoryPathsChecked(before: 37, kept: 0))
        var s = await third()
        await beginCheck(s)
        s.tool.news(none)
        DispatchQueue.main.async { [starts = s.starts] in MainActor.assumeIsolated { starts.press(.forget) } }
        await s.rig.settle()
        await assertNothing(s, "forgotten")
        XCTAssertEqual(s.line.state, .nothing)
        XCTAssertTrue(s.model.found == nil)

        s = await third()
        await beginCheck(s)
        s.tool.news(none)
        s.tool.news(.over(MemoryOver(.ended, "gone")))
        await s.rig.settle()
        XCTAssertTrue(s.starts.checked == nil)
        await open(s, Self.run(4))
        s.model.isVisible = true
        await until("the next start gets its list") { s.tool.startsAsked == [.list(5000)] }
    }

    /// The check is over, and only the file is on its way: what has ended by itself stays.
    func testACancelAfterTheEndOfACheckTakesNothingBack() async {
        let s = await third()
        await beginCheck(s)
        await s.rig.say(.pathsChecked(MemoryPathsChecked(before: 37, kept: 31)))
        await until("the file") { !s.tool.givers.isEmpty }
        s.starts.press(.cancel)
        XCTAssertEqual(s.tool.cancels.count, 0)
        await s.give(4000)
        await until("checked") { !s.starts.isBusy }
        XCTAssertEqual(s.line.state, .checked)
        XCTAssertEqual(s.model.found?.count, 31)
    }

    private func beginValueSearch(_ s: Stage) async {
        let before = s.tool.asked.count
        s.rig.session.send(.value("5"))
        s.rig.session.send(.search)
        await until("a search for a value") { s.tool.asked.count > before }
    }

    /// S2: the taking begins by itself, also while the person searches for a value. The one cancel of the tool would end both.
    func testACancelOfATakingNeverReachesTheSearchForAValue() async {
        for act in [ProcessLabStarts.Act.cancel, .forget] {
            for searches in [true, false] {
                let s = await third(), what = "\(act), searches: \(searches)"
                if searches {
                    await beginValueSearch(s)
                    await s.rig.answer(.success(.started))
                }
                s.model.isVisible = true
                await until("handed in") { !s.tool.tellers.isEmpty }
                XCTAssertEqual(s.line.state, .taking, what)
                s.starts.press(act)
                await s.rig.settle()
                XCTAssertFalse(s.starts.isBusy, what)
                XCTAssertEqual(s.tool.cancels, searches ? [] : [nil], what)
                XCTAssertEqual(s.rig.session.isSearching, searches, what)
                let before = s.tool.startsAsked.filter { $0 == .letGo }.count
                s.tool.tell(.success(.pathsTaken(count: 37, depth: 5)))
                await until("what was taken all the same is let go") { s.tool.startsAsked.filter { $0 == .letGo }.count == before + 1 }
                XCTAssertTrue(s.model.found == nil, what)
            }
        }
    }

    /// The tool refuses a search for a value beside a check; until it has, a cancel would meet that search. The check hears of it right after.
    func testACancelOfACheckWaitsForASearchThatIsBeingRefused() async {
        let s = await third()
        await beginCheck(s)
        await beginValueSearch(s)
        s.starts.press(.cancel)
        XCTAssertEqual(s.tool.cancels, [])
        await s.rig.answer(.success(.started))
        XCTAssertEqual(s.tool.cancels, [])
        await s.rig.answer(.failure(.pathsRun))
        XCTAssertEqual(s.tool.cancels, [nil])
        await s.rig.say(.checkStopped(.cancelled, limit: 0))
        XCTAssertFalse(s.starts.isBusy)
        XCTAssertEqual(s.line.state, .mayCheck)
        XCTAssertEqual(s.starts.list?.count, 37)
    }

    // MARK: #3687: an answer that comes when something else is on screen

    private func letGos(_ s: Stage) -> Int { s.tool.startsAsked.filter { $0 == .letGo }.count }
    /// Search for paths, up to the question to the tool.
    private func beginPaths(_ s: Stage) async {
        type(s, 0x3000)
        XCTAssertTrue(s.model.whyNotSearch == nil, s.model.whyNotSearch ?? "")
        s.model.search()
        await reachPaths(s)
    }
    private func reachPaths(_ s: Stage) async {
        func asks(_ isIt: (MemoryAsk) -> Bool) -> Bool { s.tool.open.last.map { isIt($0.ask) } ?? false }
        func isMap(_ ask: MemoryAsk) -> Bool { if case .makeMap = ask { true } else { false } }
        func isPaths(_ ask: MemoryAsk) -> Bool { if case .findPaths = ask { true } else { false } }
        await until("a map or the search") { asks(isMap) || asks(isPaths) }
        if asks(isMap) {
            s.tool.answerNewest(.success(.started))
            await s.rig.settle()
            await s.rig.say(.mapMade(MemoryMapMade(pointers: 1200, size: 1 << 20, hasGaps: false, hasLoaded: false)))
        }
        await until("the search for paths") { asks(isPaths) }
    }
    private func endPaths(_ s: Stage) async { await s.rig.say(.pathsFound(MemoryPathsFound(count: 12, end: .done))) }
    private func assertSearchShown(_ s: Stage, _ what: String, line: UInt = #line) {
        XCTAssertEqual(s.model.found?.count, 12, what, line: line)
        XCTAssertFalse(s.model.isBusy || s.starts.isBusy, what, line: line)
        XCTAssertTrue(s.starts.list == nil && s.starts.checked == nil && s.starts.heldWords == nil, what, line: line)
    }

    func testALateAnswerToATakingDoesNotThrowAwayANewSearch() async {
        for act in [ProcessLabStarts.Act.cancel, .forget] {
            for isDone in [false, true] {
                let s = await third(), what = "\(act), the new search is done: \(isDone)"
                await beginValueSearch(s)
                await s.rig.answer(.success(.started))
                s.model.isVisible = true
                await until("handed in") { !s.tool.tellers.isEmpty }
                s.starts.press(act)
                await s.rig.say(.done(found: 3, set: 1))
                XCTAssertFalse(s.rig.session.isSearching, what)
                await beginPaths(s)
                s.tool.answerNewest(.success(.started))
                await s.rig.settle()
                if isDone { await endPaths(s) }
                let before = letGos(s)
                s.tool.tell(.success(.pathsTaken(count: 37, depth: 5)))
                await until("what was taken all the same is let go") { self.letGos(s) == before + 1 }
                await s.rig.settle()
                XCTAssertEqual(s.tool.letGoRests.last, false, what)
                XCTAssertEqual(s.model.isBusy, !isDone, what)
                if !isDone { await endPaths(s) }
                assertSearchShown(s, what)
                // What it found is in the tool, so it stands again when the next search is refused.
                await beginPaths(s)
                s.tool.answerNewest(.failure(.scan(.alreadyScanning)))
                await until("refused") { !s.model.isBusy }
                assertSearchShown(s, what)
            }
        }
    }

    func testATakingThatIsNotLateShowsItsList() async {
        let s = await third()
        await beginValueSearch(s)
        await s.rig.answer(.success(.started))
        s.model.isVisible = true
        await until("handed in") { !s.tool.tellers.isEmpty }
        let before = letGos(s)
        s.tool.tell(.success(.pathsTaken(count: 37, depth: 5)))
        await until("taken") { !s.starts.isBusy }
        await s.rig.settle()
        XCTAssertEqual(s.model.found?.count, 37)
        XCTAssertEqual(s.model.depth, 5)
        XCTAssertEqual(s.starts.heldWords, "each held in 2 starts")
        XCTAssertEqual(letGos(s), before)
        XCTAssertTrue(s.rig.session.isSearching)
    }

    /// The tool refuses the new search, so the list before it stands again; but not when the tool had put that one away for the late one.
    func testAListThatTheToolPutAwayDoesNotComeBackWithARefusal() async {
        for isTaken in [true, false] {
            let s = await third(), what = "taken: \(isTaken)"
            await check(s, kept: 31)
            s.starts.press(.showAll)
            await until("handed in") { !s.tool.tellers.isEmpty }
            s.starts.press(.cancel)
            await beginPaths(s)
            s.tool.tell(isTaken ? .success(.pathsTaken(count: 37, depth: 5)) : .failure(.cannotTake))
            await s.rig.settle()
            XCTAssertTrue(s.model.isBusy, what)
            s.tool.answerNewest(.failure(.scan(.alreadyScanning)))
            await until("refused") { !s.model.isBusy }
            await s.rig.settle()
            XCTAssertEqual(s.model.found?.count, isTaken ? nil : 31, what)
            XCTAssertTrue(s.model.note != nil, "why: \(what)")
            XCTAssertEqual(s.starts.checked?.count, 31, what)
        }
    }

    /// The program goes while that search runs: what was put away in its tool says nothing of the next one's.
    func testAListThatIsGoneWithItsProgramIsNotMissedInTheNext() async {
        let s = await third()
        await check(s, kept: 31)
        s.starts.press(.showAll)
        await until("handed in") { !s.tool.tellers.isEmpty }
        s.starts.press(.cancel)
        await beginPaths(s)
        s.tool.tell(.success(.pathsTaken(count: 37, depth: 5)))
        await s.rig.settle()
        XCTAssertTrue(s.model.isBusy)
        await open(s, Self.run(4))
        s.model.isVisible = true
        await until("handed in") { !s.tool.tellers.isEmpty }
        s.tool.tell(.success(.pathsTaken(count: 31, depth: 5)))
        await until("taken") { !s.starts.isBusy }
        await beginPaths(s)
        s.tool.answerNewest(.failure(.scan(.alreadyScanning)))
        await until("refused") { !s.model.isBusy }
        await s.rig.settle()
        XCTAssertEqual(s.model.found?.count, 31)
    }

    /// Search for paths was pressed first, and its address was still being worked out when the taking began.
    func testASearchThatBeginsDuringATakingStays() async {
        let s = await third()
        await check(s, kept: 31)
        s.model.search()
        s.starts.press(.showAll)
        await until("handed in") { !s.tool.tellers.isEmpty }
        await reachPaths(s)
        s.tool.answerNewest(.success(.started))
        await s.rig.settle()
        XCTAssertTrue(s.starts.isBusy)
        let before = letGos(s)
        s.tool.tell(.success(.pathsTaken(count: 37, depth: 5)))
        await until("the taking is over") { !s.starts.isBusy }
        await s.rig.settle()
        XCTAssertEqual(letGos(s), before + 1)
        XCTAssertTrue(s.model.isBusy)
        await endPaths(s)
        assertSearchShown(s, "the search")
    }

    /// The list of a start was on screen before the search: forgetting takes that one, also when it would stand again, and not what is found.
    func testForgettingDuringASearchTakesOnlyTheListOfTheStart() async {
        for isRefused in [false, true] {
            let s = await third(), what = "refused: \(isRefused)"
            s.model.isVisible = true
            await until("handed in") { !s.tool.tellers.isEmpty }
            s.tool.tell(.success(.pathsTaken(count: 37, depth: 5)))
            await until("taken") { !s.starts.isBusy }
            await beginPaths(s)
            s.starts.press(.forget)
            await s.rig.settle()
            XCTAssertTrue(s.model.isBusy, what)
            s.tool.answerNewest(isRefused ? .failure(.scan(.alreadyScanning)) : .success(.started))
            await s.rig.settle()
            if isRefused {
                XCTAssertTrue(s.model.found == nil && !s.model.isBusy, what)
            } else {
                await endPaths(s)
                assertSearchShown(s, what)
            }
        }
    }

    /// Cancelled before the tool was asked: it is not asked any more.
    func testACancelAtOnceHandsNothingIn() async {
        var s = await two()
        s.starts.press(.search)
        s.starts.press(.cancel)
        await s.rig.settle()
        XCTAssertTrue(s.tool.tellers.isEmpty, "a start")

        s = await third()
        await check(s, kept: 31)
        s.starts.press(.showAll)
        s.starts.press(.cancel)
        await s.rig.settle()
        XCTAssertTrue(s.tool.tellers.isEmpty, "a list")
        XCTAssertEqual(s.model.found?.count, 31)

        s = await third()
        s.model.isVisible = true
        await until("handed in") { !s.tool.tellers.isEmpty }
        s.tool.tell(.success(.pathsTaken(count: 37, depth: 5)))
        await until("taken") { !s.starts.isBusy }
        type(s, 0x3000)
        s.starts.press(.check)
        // Between the address and the question to the tool.
        let inner = s.model.goTo.onGo, told = Told()
        s.model.goTo.onGo = { [starts = s.starts] address in
            inner?(address)
            DispatchQueue.main.async { MainActor.assumeIsolated {
                starts.press(.cancel)
                told.all.append("cancelled")
            } }
        }
        await until("cancelled") { !told.all.isEmpty }
        await s.rig.settle()
        XCTAssertFalse(s.tool.asked.contains(.checkPaths(0x3000)), "a check")
        XCTAssertFalse(s.starts.isBusy)
        XCTAssertEqual(s.model.found?.count, 37)
    }

    /// The other answers that can come late: to a start that was handed in, to a file that was asked for, and the end of a check.
    func testNoOtherLateAnswerTouchesANewSearch() async {
        func search(_ s: Stage, _ what: String, _ late: () async -> Void) async {
            await beginPaths(s)
            s.tool.answerNewest(.success(.started))
            await s.rig.settle()
            await late()
            await s.rig.settle()
            XCTAssertTrue(s.model.isBusy, what)
            await endPaths(s)
            assertSearchShown(s, what)
        }
        var s = await two()
        s.starts.press(.search)
        await until("a start is handed in") { !s.tool.tellers.isEmpty }
        s.starts.press(.cancel)
        await search(s, "a start") { s.tool.tell(.success(.startTaken(isOtherBuild: true))) }
        XCTAssertFalse(s.starts.isOtherBuild)

        s = await two()
        await beginSearch(s)
        await s.rig.answer(.success(.started))
        await s.rig.say(.pathsFound(MemoryPathsFound(count: 37, end: .done)))
        await until("the list is asked for") { !s.tool.givers.isEmpty }
        s.starts.press(.cancel)
        await search(s, "the file of a list") { await s.give(5000) }

        s = await stage()
        await beginSave(s, 0x1000)
        await map(s)
        await until("the map is asked for") { !s.tool.givers.isEmpty }
        s.starts.press(.cancel)
        await search(s, "the file of a map") { await s.give(9) }
        XCTAssertTrue(s.starts.starts.isEmpty)

        s = await third()
        await beginCheck(s)
        await s.rig.say(.pathsChecked(MemoryPathsChecked(before: 37, kept: 31)))
        await until("what is left is asked for") { !s.tool.givers.isEmpty }
        s.starts.press(.forget)
        await search(s, "the file of a check") { await s.give(4000) }

        s = await third()
        await beginCheck(s)
        s.starts.press(.forget)
        await search(s, "the end of a check") { await s.rig.say(.pathsChecked(MemoryPathsChecked(before: 37, kept: 31))) }
    }

    // MARK: #3618: what VoiceOver is told

    func testTheEndOfEachWorkIsToldOnceAndNeverWhileHidden() async {
        let s = await stage(), told = Told()
        s.starts.speak = { told.all.append($0) }
        func assertTold(_ words: [String], _ what: String, line: UInt = #line) {
            XCTAssertEqual(told.all, words, what, line: line)
            told.all = []
        }
        s.model.isVisible = true
        await save(s, 0x1000)
        assertTold(["This start is saved. Quit the program and start it again, then open it here."], "saved")
        await beginSave(s, 0x1008)
        s.starts.press(.cancel)
        await s.rig.settle()
        assertTold([], "a cancel at once")

        await open(s, Self.run(2))
        s.model.isVisible = false
        await save(s, 0x2000)
        s.model.isVisible = true
        await s.rig.settle()
        assertTold([], "hidden, and not later either")
        await search(s)
        assertTold(["37 ways, each held in 2 starts. 2 starts saved, 640 MB."], "searched")

        await open(s, Self.run(3))
        await until("handed in") { !s.tool.tellers.isEmpty }
        s.tool.tell(.success(.pathsTaken(count: 37, depth: 5)))
        await until("taken") { !s.starts.isBusy }
        assertTold([], "nobody has asked for that one")
        await check(s, kept: 31, takes: false)
        assertTold(["31 of 37 ways still hold. They have held in 3 starts."], "checked")
        s.starts.press(.forget)
        assertTold([], "forgotten")
    }
    private final class Told { var all: [String] = [] }

    // MARK: #3618: Open Again

    /// The window of Process Lab is covered all the time. Its list of programs is read only while the line waits for the program and can be seen.
    func testTheListOfProgramsIsReadOnlyWhileTheLineWaitsOnScreen() async throws {
        _ = ThemeStore.shared
        let s = await stage(nil), path = "/Applications/Shop.app/Contents/MacOS/Shop", picker = LabRig([labSeen(102, "Shop", path: path, start: 20)])
        let lab = ProcessLabModel(session: s.rig.session, picker: picker.picker, icons: ProcessIcons(fetch: { _, _ in nil }), libraries: { _, _ in nil })
        let window = ProcessLabWindow { lab }, cover = Cover()
        window.present = { _ in }
        window.rememberFrame = { _ in }
        window.isCovered = { _ in true }
        window.quitting = NotificationCenter()
        window.makeWays = { _ in self.ways(s, cover) }
        window.show()
        addTeardownBlock { @MainActor in window.close() }
        lab.run(.ways)
        let ways = try XCTUnwrap(window.ways)
        func put(_ isCovered: Bool) async {
            cover.isOn = isCovered
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: ways.window)
            await s.rig.settle()
        }
        await put(false)
        await open(s, LabSessionRig.program(101))
        await s.rig.say(.over(MemoryOver(.ended, "gone")))
        XCTAssertFalse(picker.picker.isSeen, "nothing is saved")
        await open(s, LabSessionRig.program(101))
        await save(s, 0x1000)
        XCTAssertFalse(picker.picker.isSeen, "the program runs")
        await put(true)
        await s.rig.say(.over(MemoryOver(.ended, "gone")))
        XCTAssertEqual(s.line.state, .ended)
        XCTAssertFalse(picker.picker.isSeen, "nobody sees the line")
        XCTAssertEqual(s.whyNot(.openAgain), "Start the program first")
        XCTAssertEqual(picker.mac.lists, 0)
        await put(false)
        XCTAssertTrue(picker.picker.isSeen)
        await until("the new start") { s.line.buttons.first?.whyNot == nil }
        XCTAssertFalse(picker.picker.offers.isSeen)
        await put(true)
        XCTAssertFalse(picker.picker.isSeen, "covered again")
        await put(false)
        XCTAssertTrue(picker.picker.isSeen)
        s.starts.press(.openAgain)
        XCTAssertEqual(s.rig.session.program?.id.pid, 102)
        await s.rig.settle()
        XCTAssertFalse(picker.picker.isSeen, "it is being opened")
        await s.rig.say(.opened)
        await s.rig.say(.over(MemoryOver(.ended, "gone")))
        XCTAssertTrue(picker.picker.isSeen)
        s.starts.press(.forget)
        XCTAssertFalse(picker.picker.isSeen, "there is no line any more")
    }

    // MARK: #3618: the line

    private final class Cover { var isOn = true }
    /// Never on screen. Covered: then no row is read, and the list is not handed in by itself.
    private func ways(_ s: Stage, _ cover: Cover = Cover()) -> ProcessLabPathsWindow {
        let held = ProcessLabPathsWindow(s.model)
        held.present = { _ in }
        held.rememberFrame = { _ in }
        held.isCovered = { _ in cover.isOn }
        return held
    }
    private func host(_ s: Stage) throws -> NSView {
        _ = ThemeStore.shared
        let held = ways(s)
        held.show()
        addTeardownBlock { @MainActor in held.end() }
        let window = try XCTUnwrap(held.window)
        window.setContentSize(ProcessLabPathsView.smallestSize(scale: ThemeRuntime.scale))
        return try XCTUnwrap(window.contentView)
    }
    private static let titles = ["Save This Start", "Search With", "Forget Starts", "Check Again", "Keep These", "Show All Again", "Open Again\u{2026}"]

    /// What stands in `line` is drawn so, and nothing else of it: words, titles, grey, hints; nothing is cut or covered.
    @discardableResult
    private func drawn(_ s: Stage, _ page: NSView, _ state: ProcessLabStarts.State, line at: UInt = #line) async throws -> [AXTreeNode] {
        await s.rig.settle()
        let line = s.line
        XCTAssertEqual(line.state, state, line: at)
        func has(_ tree: [AXTreeNode], _ button: ProcessLabStarts.Button) -> AXTreeNode? {
            tree.first { !$0.ignored && $0.named(button.title) && $0.help == button.hint && $0.enabled == (button.whyNot == nil) }
        }
        func others(_ tree: [AXTreeNode]) -> [String] {
            tree.filter { !$0.ignored }.flatMap(\.names).filter { name in Self.titles.contains { name.hasPrefix($0) } && !line.buttons.contains { $0.title == name } }
        }
        func words(_ tree: [AXTreeNode]) -> AXTreeNode? { tree.first { !$0.ignored && $0.reads(line.isShown ? line.spoken : line.words) } }
        let tree = AXTreeSupport.poll(page) { tree in line.buttons.allSatisfy { has(tree, $0) != nil } && others(tree).isEmpty && (words(tree) != nil) == (state != .nothing) }
        XCTAssertEqual(others(tree), [], "\(state)", line: at)
        XCTAssertEqual(words(tree) != nil, state != .nothing, "\(state): \(line.words)", line: at)
        let window = try XCTUnwrap(page.window).convertToScreen(page.convert(page.bounds, to: nil)).insetBy(dx: -0.5, dy: -0.5)
        var frames: [CGRect] = []
        for button in line.buttons {
            guard let node = has(tree, button) else { XCTFail("\(state): \(button)", line: at); continue }
            XCTAssertFalse(node.help.isEmpty, button.title, line: at)
            frames.append(node.frame)
        }
        if line.isShown, let node = words(tree) {
            for one in line.starts { XCTAssertTrue(line.spoken.contains("Start of \(one.time), address \(one.address)."), "\(state)", line: at) }
            let font = NSFont.monospacedDigitSystemFont(ofSize: sz(11), weight: .regular)
            let high = (line.words as NSString).boundingRect(with: NSSize(width: node.frame.width - 1, height: 1000), options: [.usesLineFragmentOrigin], attributes: [.font: font]).height
            XCTAssertLessThan(high, 2.5 * ("X" as NSString).size(withAttributes: [.font: font]).height, "\(state): two lines at \(node.frame.width)", line: at)
            frames.append(node.frame)
        }
        for (index, frame) in frames.enumerated() {
            XCTAssertTrue(window.contains(frame) && frame.width > 20, "\(state): \(frame) in \(window)", line: at)
            for other in frames.dropFirst(index + 1) { XCTAssertFalse(frame.insetBy(dx: 0.5, dy: 0.5).intersects(other), "\(state): \(frame) over \(other)", line: at) }
        }
        seen.insert(state)
        return tree
    }
    private var seen = Set<ProcessLabStarts.State>()

    func testEachStateIsDrawnWithItsButtonsInTheSmallestWindow() async throws {
        let off = AXTreeSupport.axOn()
        defer { off() }
        var s = await stage(), page = try host(s)
        try await drawn(s, page, .nothing)
        await beginSave(s, 0x1000)
        try await drawn(s, page, .saving)
        await map(s)
        await until("the file") { !s.tool.givers.isEmpty }
        try await drawn(s, page, .saving)
        await s.give(320_000_000)
        await until("saved") { !s.starts.isBusy }
        try await drawn(s, page, .waitsForRestart)
        type(s, 0x1008)
        try await drawn(s, page, .sameStart)
        await s.rig.say(.over(MemoryOver(.ended, "gone")))
        try await drawn(s, page, .ended)
        s.rig.session.programs([Self.run(2)])
        try await drawn(s, page, .ended)
        XCTAssertTrue(press("Open Again\u{2026}", in: page))
        try await drawn(s, page, .opening)
        await s.rig.say(.opened)
        try await drawn(s, page, .needsAddress)
        type(s, 0x2000)
        try await drawn(s, page, .ready)
        await save(s, 0x2000)
        try await drawn(s, page, .several)
        await beginSearch(s)
        try await drawn(s, page, .searching)
        await s.rig.answer(.success(.started))
        await s.rig.say(.pathsFound(MemoryPathsFound(count: 37, end: .done)))
        await until("the list") { !s.tool.givers.isEmpty }
        await s.give(5000)
        await until("the list is kept") { !s.starts.isBusy }
        let tree = try await drawn(s, page, .several)
        XCTAssertTrue(tree.contains { $0.reads("37 ways, each held in 2 starts") })
        await open(s, Self.run(3))
        try await drawn(s, page, .mayCheck)
        await beginCheck(s)
        await s.rig.say(.checkProgress(MemoryPathsCheckProgress(done: 20, all: 40, kept: 12)))
        try await drawn(s, page, .checking)
        await s.rig.say(.pathsChecked(MemoryPathsChecked(before: 37, kept: 31)))
        await until("what is left") { !s.tool.givers.isEmpty }
        await s.give(4000)
        await until("checked") { !s.starts.isBusy }
        try await drawn(s, page, .checked)
        XCTAssertTrue(press("Show All Again", in: page))
        await until("handed in") { !s.tool.tellers.isEmpty }
        try await drawn(s, page, .taking)
        s.tool.tell(.success(.pathsTaken(count: 37, depth: 5)))
        await until("taken") { !s.starts.isBusy }
        await check(s, kept: 0, takes: false)
        try await drawn(s, page, .noneLeft)

        s = await stage()
        page = try host(s)
        await save(s, 0x1000)
        await open(s, Self.run(2))
        await beginSave(s, 0x2000)
        await s.rig.answer(.success(.started))
        await s.rig.say(.mapStopped(words: "no room", isFull: true))
        await until("over") { !s.starts.isBusy }
        try await drawn(s, page, .noRoom)
        await open(s, Self.run(3, "/Users/example/Other.app/Contents/MacOS/Other"))
        try await drawn(s, page, .otherProgram)
        XCTAssertTrue(press("Forget Starts", in: page))
        try await drawn(s, page, .nothing)

        s = await two()
        page = try host(s)
        await beginSearch(s, isOther: true)
        await s.rig.answer(.success(.started))
        await s.rig.say(.pathsFound(MemoryPathsFound(count: 2, end: .done)))
        await until("the list") { !s.tool.givers.isEmpty }
        await s.give(10)
        await until("done") { !s.starts.isBusy }
        try await drawn(s, page, .otherVersion)
        XCTAssertTrue(press("Search With 2 Starts", in: page))
        await until("handed in") { !s.tool.tellers.isEmpty }
        s.tool.tell(.failure(.cannotTake))
        await until("over") { !s.starts.isBusy }
        try await drawn(s, page, .refused)

        s = await stage()
        page = try host(s)
        for number in 1...4 {
            if number > 1 { await open(s, Self.run(Int32(number))) }
            await save(s, 0x7FFF_0000_0000 + UInt64(number), 5_000_000_000)
        }
        try await drawn(s, page, .several)
        await open(s, Self.run(5))
        try await drawn(s, page, .full)
        XCTAssertEqual(seen, Set(ProcessLabStarts.State.allCases))
    }
    private func press(_ name: String, in e: Any, depth: Int = 0) -> Bool {
        guard depth < 60, let o = e as? NSObject else { return false }
        let press = NSSelectorFromString("accessibilityPerformPress")
        if o.responds(to: Selector(("accessibilityLabel"))), o.value(forKey: "accessibilityLabel") as? String == name, o.responds(to: press) {
            if let button = o as? NSAccessibilityProtocol { return button.accessibilityPerformPress() }
            _ = o.perform(press)
            return true
        }
        guard o.responds(to: Selector(("accessibilityChildren"))) else { return false }     // a column of a table has none
        return (o.value(forKey: "accessibilityChildren") as? [Any] ?? []).contains { self.press(name, in: $0, depth: depth + 1) }
    }

    /// Until the first start is saved there is no line: the button stands at the right end beside the map, and what went wrong too.
    func testBeforeTheFirstStartTheButtonAloneStandsBesideTheMap() async throws {
        let off = AXTreeSupport.axOn()
        defer { off() }
        let s = await stage(), page = try host(s)
        await beginSave(s, 0x1000)
        await map(s, ProcessLabStarts.mostBytes + 1)
        await until("over") { !s.starts.isBusy }
        let tree = AXTreeSupport.poll(page) { $0.contains { $0.named("New Map") } && $0.contains { $0.named("Save This Start") } }
        let new = try XCTUnwrap(tree.first { !$0.ignored && $0.named("New Map") }), save = try XCTUnwrap(tree.first { !$0.ignored && $0.named("Save This Start") })
        XCTAssertEqual(new.frame.midY, save.frame.midY, accuracy: 1)
        XCTAssertGreaterThan(save.frame.minX, new.frame.maxX)
        XCTAssertEqual(save.help, ProcessLabStarts.whatSavingIsFor)
        XCTAssertFalse(tree.contains { $0.names.contains { $0.contains(ProcessLabStarts.whatSavingIsFor) } })
        XCTAssertTrue(tree.contains { $0.reads(ProcessLabStarts.tooLarge) })
    }

    /// The button beside the address, by a press in the window.
    func testCancelIsThereWhileSomethingRunsForTheStartsAndEndsOnlyThat() async throws {
        let off = AXTreeSupport.axOn()
        defer { off() }
        func cancel(_ s: Stage, _ page: NSView, _ what: String) async {
            await s.rig.settle()
            XCTAssertFalse(s.model.isBusy, "\(what): only the starts are at work")
            let tree = AXTreeSupport.poll(page) { $0.contains { $0.named("Cancel") } && !$0.contains { $0.named("Search") } }
            XCTAssertFalse(tree.contains { !$0.ignored && $0.named("Search") }, what)
            XCTAssertTrue(press("Cancel", in: page), what)
            await s.rig.settle()
        }
        var s = await stage(), page = try host(s)
        await beginSave(s, 0x1000)
        await map(s)
        await until("the file") { !s.tool.givers.isEmpty }
        await cancel(s, page, "saving")
        XCTAssertFalse(s.starts.isBusy)
        XCTAssertEqual(s.tool.cancels.count, 0, "the map is made")
        XCTAssertTrue(s.model.made != nil)
        await s.give(9)
        await assertNothing(s, "saving")

        s = await two()
        page = try host(s)
        s.starts.press(.search)
        await until("handed in") { !s.tool.tellers.isEmpty }
        await cancel(s, page, "searching")
        XCTAssertFalse(s.starts.isBusy)
        XCTAssertEqual(s.starts.starts.count, 2)
        XCTAssertEqual(s.tool.startsAsked.last, .letGo)

        s = await third()
        page = try host(s)
        await beginCheck(s)
        await cancel(s, page, "checking")
        XCTAssertEqual(s.tool.cancels, [nil])
        await s.rig.say(.checkStopped(.cancelled, limit: 0))
        XCTAssertFalse(s.starts.isBusy)
        XCTAssertEqual(s.starts.list?.count, 37)
        XCTAssertEqual(s.starts.starts.count, 2)
    }

    /// With permanent scroll bars, in each text size.
    func testFiveWaysCanBeSeenInTheSmallestWindow() async throws {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for size in [0.85, 1, 1.15] {
            ThemeRuntime.scale = size
            let s = await two(), page = try host(s)
            await search(s)
            func pane(_ view: NSView) -> ProcessLabPathsPane? { view as? ProcessLabPathsPane ?? view.subviews.lazy.compactMap { pane($0) }.first }
            for _ in 0..<3 {
                page.layoutSubtreeIfNeeded()
                await s.rig.settle()
            }
            XCTAssertEqual(page.bounds.height, ProcessLabPathsView.smallestSize(scale: size).height, accuracy: 0.5)
            let table = try XCTUnwrap(pane(page)).table, scroll = try XCTUnwrap(table.enclosingScrollView)
            scroll.scrollerStyle = .legacy
            scroll.tile()
            let room = scroll.contentView.bounds.height - (table.headerView?.frame.height ?? 0), row = table.rowHeight + table.intercellSpacing.height
            XCTAssertGreaterThanOrEqual(room / row, 5, "\(room) for rows of \(row) at \(size)")
            XCTAssertEqual(table.numberOfRows, 37)
            await show(s, page, "five-\(size)")
        }
    }

    /// What is looked at: one picture of each, when there is a folder for them.
    func testPictures() async throws {
        guard ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] != nil else { throw XCTSkip("no folder") }
        var s = await stage(), page = try host(s)
        await show(s, page, "1-nothing")
        await save(s, 0x6000_021C_4A10)
        await show(s, page, "2-one")
        await open(s, Self.run(2))
        await save(s, 0x6000_01A3_0040)
        await show(s, page, "3-two")
        await search(s)
        await show(s, page, "3b-two-and-ways")
        await open(s, Self.run(3))
        await show(s, page, "4-may-check")
        await check(s, kept: 31)
        await show(s, page, "5-checked")
        await s.rig.say(.over(MemoryOver(.ended, "The program ended.")))
        await show(s, page, "6-ended")
        s = await stage()
        page = try host(s)
        for number in 1...4 {
            if number > 1 { await open(s, Self.run(Int32(number))) }
            await save(s, 0x7FFF_0000_0000 + UInt64(number), 5_000_000_000)
        }
        await show(s, page, "7-four")
    }
    private func show(_ s: Stage, _ page: NSView, _ name: String) async {
        for _ in 0..<4 {
            page.layoutSubtreeIfNeeded()
            await s.rig.settle()
        }
        guard let picture = page.bitmapImageRepForCachingDisplay(in: page.bounds) else { return XCTFail(name) }
        page.cacheDisplay(in: page.bounds, to: picture)
        guard let png = picture.representation(using: .png, properties: [:]) else { return XCTFail(name) }
        if let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] { try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("starts-\(name).png")) }
    }

    // MARK: sec-1, H5 and H6

    /// Real files without a name, counted among those this process has open.
    func testNoFileIsOpenAfterForgettingClosingAndQuitting() async throws {
        func open(_ size: Int) -> Int {
            (0..<getdtablesize()).count { number in
                var info = stat()
                return fstat(number, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 0 && Int(info.st_size) == size
            }
        }
        for (index, way) in ["forget", "window", "off", "quit"].enumerated() {
            let s = await stage(), size = 70_001 + index, folder = try tempDir(), center = NotificationCenter(), gate = ProcessLabGate()
            let lab = ProcessLabModel(session: s.rig.session, picker: LabRig([]).picker, icons: ProcessIcons(fetch: { _, _ in nil }), libraries: { _, _ in nil })
            _ = ThemeStore.shared
            gate.make = {
                let window = ProcessLabWindow { lab }
                window.present = { _ in }
                window.rememberFrame = { _ in }
                window.isCovered = { _ in false }
                window.quitting = center
                window.makeWays = { _ in
                    let ways = ProcessLabPathsWindow(s.model)
                    ways.present = { _ in }
                    ways.rememberFrame = { _ in }
                    ways.isCovered = { _ in true }
                    return ways
                }
                return window
            }
            gate.isOn = true
            addTeardownBlock { @MainActor in gate.isOn = false }
            XCTAssertTrue(gate.show())
            lab.run(.ways)
            await self.open(s, Self.run(1))
            await beginSave(s, 0x1000)
            await map(s)
            await until("the file") { !s.tool.givers.isEmpty }
            s.tool.give(.success(MemoryHeldFile(try LabHanded.madeUp(folder, [UInt8](repeating: 7, count: size)))))
            await until("saved") { s.starts.starts.count == 1 }
            XCTAssertEqual(open(size), 1, way)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [], way)
            switch way {
            case "forget": s.starts.press(.forget)
            case "window": gate.lab?.close()
            case "off": gate.isOn = false
            default: center.post(name: NSApplication.willTerminateNotification, object: nil)
            }
            await until("\(way): closed") { open(size) == 0 }
        }
    }

    /// Of the two that open a program, only the lab's own gives a file away or takes one.
    func testAnAccessThatOnlyReadsHandsNothingOver() async {
        for owner in [ProcessLabTurns.Owner.lab, .inspector] {
            let clock = ProcessLabClock(every: { _, _ in NSObject() }, once: { _, _ in NSObject() }), made = Made()
            let opening = ProcessLabOpening(ask: { .none }, clock: clock, turns: ProcessLabTurns(), owner: owner, news: { _ in }) { _, _ in
                let tool = LabMadeUpTool { _ in }
                made.tool = tool
                return tool
            }
            opening.start()
            await until("the tool") { made.tool != nil }
            let tool = made.tool, file = Fake(5), refused = Heard()
            opening.handMap(1) { if case .failure(let no) = $0 { refused.all.append(no) } }
            opening.handPaths { if case .failure(let no) = $0 { refused.all.append(no) } }
            opening.takeStart(1, address: 2, file) { if case .failure(let no) = $0 { refused.all.append(no) } }
            opening.takePaths(file) { if case .failure(let no) = $0 { refused.all.append(no) } }
            opening.letGoStarts(restToo: true) { if case .failure(let no) = $0 { refused.all.append(no) } }
            if owner == .lab {
                XCTAssertEqual(tool?.startsAsked, [.map(1), .paths, .start(1, 2, 5), .list(5), .letGo])
                XCTAssertEqual(refused.all, [])
            } else {
                XCTAssertEqual(tool?.startsAsked, [])
                XCTAssertEqual(refused.all, Array(repeating: .onlyReading, count: 5))
            }
            tool?.give(.failure(.over))
            tool?.give(.failure(.over))
            opening.stop()
        }
    }
    private final class Made { var tool: LabMadeUpTool? }
    private final class Heard: @unchecked Sendable { var all: [MemoryNo] = [] }

    /// Before the person said yes, and after the end, nothing is asked of any tool.
    func testNothingIsHandedOverUnlessTheProgramIsOpen() async {
        let s = await stage(nil)
        s.rig.session.open(Self.run(1))
        await s.rig.settle()
        let door = s.rig.session.startsDoor
        func assertClosed(_ what: String) async {
            let map = await door.handMap(1), paths = await door.handPaths(), start = await door.takeStart(1, address: 1, Fake(1)), list = await door.takePaths(Fake(1))
            XCTAssertTrue(map == nil && paths == nil && start == nil && list == nil, what)
            door.letGo()
            XCTAssertEqual(s.tool.startsAsked, [], what)
        }
        await assertClosed("asks")
        await s.rig.say(.opened)
        await s.rig.say(.over(MemoryOver(.ended, "gone")))
        await assertClosed("over")
    }
}
