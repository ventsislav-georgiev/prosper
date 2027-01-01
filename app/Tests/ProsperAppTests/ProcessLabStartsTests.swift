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
    private func beginCheck(_ s: Stage, _ address: UInt64 = 0x3000, takes: Bool = true) async {
        type(s, address)
        let before = s.tool.asked.count
        s.starts.press(.check)
        if takes {
            await until("the list is handed in") { s.tool.startsAsked.last == .list(5000) && !s.tool.tellers.isEmpty }
            s.tool.tell(.success(.pathsTaken(count: 37, depth: 5)))
        }
        await until("the check") { s.tool.asked.count > before && s.tool.asked.last == .checkPaths(address) }
    }
    private func check(_ s: Stage, kept: UInt64, takes: Bool = true) async {
        await beginCheck(s, takes: takes)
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

    /// Each start counts once, also when it is checked in twice.
    func testHowManyStartsAWayHeldIn() async {
        let s = await third()
        await check(s, kept: 31)
        XCTAssertEqual(s.starts.heldWords, "each held in 3 starts")
        s.starts.press(.keep)
        XCTAssertEqual(s.starts.list?.count, 31)
        XCTAssertTrue(s.starts.checked == nil)
        await check(s, kept: 30, takes: false)
        XCTAssertEqual(s.line.sentence, "30 of 31 ways still hold. They have held in 3 starts.")
        // A check after a check keeps what the one before left.
        await check(s, kept: 1, takes: false)
        XCTAssertEqual(s.line.sentence, "1 of 30 ways still holds. It has held in 3 starts.")
        await open(s, Self.run(4))
        XCTAssertEqual(s.starts.starts.count, 2)
        XCTAssertEqual(s.starts.heldWords, "each held in 3 starts", "what waits for the person stays")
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
            opening.letGoStarts { if case .failure(let no) = $0 { refused.all.append(no) } }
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
