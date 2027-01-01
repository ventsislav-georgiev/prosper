import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp

/// #3547: a held value, and what is loaded at its address while it is held. Made-up libraries, a made-up tool and a clock that the row turns.
@MainActor
final class ProcessLabHoldGroundTests: XCTestCase {
    /// What is loaded where.
    @MainActor private final class Loaded {
        var at: [UInt64: ProcessLabGround] = [:], asked = 0
        /// These answers come first, one each.
        var first: [[UInt64: ProcessLabGround]] = []
        /// false: an answer waits for `release`.
        var isOpen = true
        private var waiting: [CheckedContinuation<Void, Never>] = []
        func look() async -> ProcessLabGround.Map {
            asked += 1
            let now = first.isEmpty ? at : first.removeFirst()
            if !isOpen { await withCheckedContinuation { waiting.append($0) } }
            return { now[$0] ?? .none }
        }
        func releaseFirst() { if !waiting.isEmpty { waiting.removeFirst().resume() } }
        func release() { let all = waiting; waiting = []; for one in all { one.resume() } }
    }
    private static func library(_ build: UInt8, _ start: UInt64 = 0x1000) -> ProcessLabGround { .library(.build(UUID(uuid: (build, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))), start: start) }
    private static let one = library(1), two = library(2)
    private static let elsewhere = "What is loaded at its address now is not what was there when you wrote it."
    private static let untold = "Prosper cannot tell whether the same is loaded there now."

    private func rig(_ at: [UInt64: ProcessLabGround] = [0x1000: one]) -> (LabFollowRig, Loaded) {
        let s = LabFollowRig(), loaded = Loaded()
        loaded.at = at
        addTeardownBlock { @MainActor in
            loaded.release()
            s.kept.setTarget(nil)
        }
        return (s, loaded)
    }
    /// Nobody sees the list, which is the harder case.
    private func open(_ s: LabFollowRig, _ loaded: Loaded, isOnScreen: Bool = false) async {
        await s.open(isOnScreen: isOnScreen)
        s.rig.session.groundOf = { _ in await loaded.look() }
    }
    private func hold(_ s: LabFollowRig, _ ids: Set<KeptID>, _ way: KeptHoldWay = .still) async {
        s.kept.hold(ids, way)
        await s.rig.serve()
        await s.until("held, and the clock runs") { s.clock.waits > 0 && !s.hand.holds.isEmpty && s.hand.holds.values.allSatisfy { !$0.isOnItsWay } }
        await s.rig.serve()
    }
    /// Once around. The clock stands when nothing is held any more.
    private func turn(_ s: LabFollowRig) async {
        let waits = s.clock.waits
        s.clock.tick()
        await s.until("once around") { s.clock.waits > waits || !s.kept.isReading }
        await s.rig.serve()
    }
    private func held(_ s: LabFollowRig) -> [UInt64] { s.rig.held.values.map(\.address).sorted() }

    // MARK: another library

    func testAHeldValueIsLetGoWhereAnotherLibraryLiesNowAndNothingHoldsItAgain() async {
        let cases: [(ProcessLabGround, KeptMiss, String)] = [
            (Self.two, .otherLibrary, Self.elsewhere), (.none, .otherLibrary, Self.elsewhere), (Self.library(1, 0x800), .otherLibrary, Self.elsewhere), (.unknown, .libraryUnknown, Self.untold)]
        for (n, (now, why, words)) in cases.enumerated() {
            for way in KeptHoldWay.allCases {
                let (s, loaded) = rig(), ids = s.rig.rows([5, 6, 7]), what = "\(n) \(way)"
                await open(s, loaded)
                await hold(s, Set(ids), way)
                XCTAssertEqual(held(s), [0x1000, 0x1004, 0x1008], what)
                let number = s.hand.holds[ids[0]]?.number
                loaded.at = [0x1000: now]
                await turn(s)
                await s.until("let go") { s.rig.held.count == 2 }
                XCTAssertEqual(held(s), [0x1004, 0x1008], what + ": the others are held on")
                XCTAssertEqual(s.rig.letGo, [[number ?? 0]], what)
                XCTAssertNil(s.hand.holds[ids[0]], what)
                XCTAssertEqual(s.hand.lost, [ids[0]: why], what)
                XCTAssertEqual(s.kept.problem, "1 value is not held any more. " + words, what)
                XCTAssertTrue(s.kept.holdContent(ids[0])?.hint.hasPrefix("Not held any more. " + words) == true, what)
                XCTAssertEqual(s.rig.session.changing, .yes, what + ": no error of the tool")
                loaded.at = [0x1000: Self.one]
                await turn(s)
                await turn(s)
                XCTAssertEqual(s.rig.holds.count, 1, what + ": it came back, and nothing begins by itself")
                XCTAssertEqual(s.hand.lost[ids[0]], why, what)
            }
        }
    }

    func testTheSameLibraryThatWentAndCameBackBetweenTwoLooksIsHeldOn() async {
        let (s, loaded) = rig(), ids = s.rig.rows([5])
        await open(s, loaded)
        await hold(s, Set(ids))
        loaded.at = [0x1000: Self.two]
        loaded.at = [0x1000: Self.library(1)]
        await turn(s)
        XCTAssertEqual(held(s), [0x1000])
        XCTAssertTrue(s.rig.letGo.isEmpty)
        XCTAssertNil(s.kept.problem)
    }

    func testAListReadWhileItChangedIsReadOnceMore() async {
        let (s, loaded) = rig(), ids = s.rig.rows([5])
        await open(s, loaded)
        await hold(s, Set(ids))
        let asked = loaded.asked
        loaded.first = [[0x1000: .unknown]]
        await turn(s)
        await s.until("read once more") { loaded.asked == asked + 2 }
        await s.rig.serve()
        XCTAssertEqual(held(s), [0x1000])
        XCTAssertTrue(s.hand.lost.isEmpty)
    }

    func testLettingGoIsSaidAgainUntilTheToolHasHeardIt() async {
        let (s, loaded) = rig(), ids = s.rig.rows([5])
        await open(s, loaded)
        await hold(s, Set(ids))
        (s.rig.busy, loaded.at) = (2, [0x1000: Self.two])
        await turn(s)
        await s.until("let go") { s.rig.held.isEmpty }
        XCTAssertEqual(s.rig.letGo.count, 3)
        XCTAssertEqual(s.hand.lost, [ids[0]: .otherLibrary])
    }

    func testAPlaceCountedFromALibraryIsLetGoToo() async {
        let (s, loaded) = rig([0x4010: Self.library(1, 0x4000)])
        await open(s, loaded)
        s.kept.setLibraries(PlaceLibraries([PlaceEntry(name: "libshop.dylib", path: "/Users/example/libshop.dylib", start: 0x4000, size: 0x1000, isProgram: false)], number: 1))
        s.rig.memory[0x4010] = LabSessionRig.bytes(5)
        let ids = s.kept.add([KeptContent(name: "counted", data: KeptData(place: .library(.named("libshop.dylib"), PlaceDistance(0x10)), kind: .number(.int32)))])
        s.rig.end()
        await hold(s, Set(ids))
        XCTAssertEqual(held(s), [0x4010])
        loaded.at = [0x4010: Self.library(2, 0x4000)]
        await turn(s)
        await s.until("let go") { s.rig.held.isEmpty }
        XCTAssertEqual(s.hand.lost, [ids[0]: .otherLibrary], "the list knows the libraries of the moment it was opened, so the row still stands there")
    }

    func testWhatAGroupHoldsIsLetGoWhileTheProgramIsPaused() async {
        let (s, loaded) = rig(), ids = s.rig.rows([5, 6])
        let group = s.kept.newGroup(Set(ids))
        s.rig.end()
        guard let group else { return XCTFail("no group") }
        s.kept.setBelow([group], .holds, true)
        s.rig.end()
        await open(s, loaded)
        await hold(s, [group])
        XCTAssertEqual(held(s), [0x1000, 0x1004])
        s.rig.session.pressPause()
        await s.rig.lab.settle()
        await s.rig.lab.answer(.success(.paused(true)))
        XCTAssertTrue(s.rig.session.pause.isPaused)
        loaded.at = [0x1000: Self.two]
        await turn(s)
        await s.until("let go") { s.rig.held.count == 1 }
        XCTAssertEqual(held(s), [0x1004])
        XCTAssertEqual(s.hand.lost, [ids[0]: .otherLibrary])
    }

    // MARK: how often it is asked

    func testNothingHeldAsksNothingAndAHeldValueAsksOnceATurn() async {
        for isOnScreen in [true, false] {
            let (s, loaded) = rig(), ids = s.rig.rows([5])
            s.kept.onScreen = { ids }
            await open(s, loaded, isOnScreen: isOnScreen)
            if isOnScreen {
                await turn(s)
                await turn(s)
            }
            XCTAssertEqual(loaded.asked, 0, "nothing is held")
            XCTAssertEqual(s.kept.isReading, isOnScreen)
            await hold(s, Set(ids))
            let asked = loaded.asked, tool = s.asked.count
            XCTAssertLessThanOrEqual(asked, 2)
            for n in 1...3 {
                await turn(s)
                XCTAssertEqual(loaded.asked, asked + n)
            }
            XCTAssertEqual(s.asked.count, tool + (isOnScreen ? 3 : 0), "no value is read while nobody sees it")
            s.kept.hold(Set(ids), nil)
            await s.rig.serve()
            XCTAssertTrue(s.rig.held.isEmpty)
            if isOnScreen { await turn(s) } else {
                s.clock.tick()
                await s.until("the clock stands") { !s.kept.isReading }
            }
            XCTAssertEqual(loaded.asked, asked + 3)
        }
    }

    func testASlowListIsNotAskedForASecondTimeMeanwhile() async {
        let (s, loaded) = rig(), ids = s.rig.rows([5])
        await open(s, loaded)
        await hold(s, Set(ids))
        loaded.isOpen = false
        loaded.at = [0x1000: Self.two]
        let asked = loaded.asked
        for _ in 0..<3 { await turn(s) }
        XCTAssertEqual(loaded.asked, asked + 1)
        XCTAssertEqual(held(s), [0x1000])
        loaded.isOpen = true
        loaded.release()
        await s.until("let go") { s.rig.held.isEmpty }
        XCTAssertEqual(s.hand.lost, [ids[0]: .otherLibrary])
    }

    // MARK: not known when it began

    func testAValueHeldBeforeTheLibrariesAreKnownWaitsForNothingAndIsWatchedFromThenOn() async {
        for isSlow in [true, false] {
            let (s, loaded) = rig(), ids = s.rig.rows([5])
            await s.open(allowed: false, isOnScreen: false)
            loaded.isOpen = !isSlow
            if !isSlow { loaded.at = [0x1000: .unknown] }
            s.rig.session.groundOf = { _ in await loaded.look() }
            await s.rig.allow()
            XCTAssertEqual(loaded.asked, 1)
            await hold(s, Set(ids))
            XCTAssertEqual(held(s), [0x1000], "slow \(isSlow)")
            loaded.isOpen = true
            loaded.at = [0x1000: Self.one]
            loaded.release()
            await turn(s)
            await turn(s)
            XCTAssertEqual(held(s), [0x1000], "slow \(isSlow)")
            loaded.at = [0x1000: Self.two]
            await turn(s)
            await s.until("let go") { s.rig.held.isEmpty }
            XCTAssertEqual(s.hand.lost, [ids[0]: .otherLibrary], "slow \(isSlow)")
        }
    }

    func testAnAnswerAboutTheProgramBeforeLetsGoOfNothing() async {
        let (s, loaded) = rig(), ids = s.rig.rows([5])
        await open(s, loaded)
        await hold(s, Set(ids))
        (loaded.isOpen, loaded.at) = (false, [0x1000: Self.two])
        await turn(s)
        s.rig.gone()
        (loaded.isOpen, loaded.at) = (true, [0x1000: Self.one])
        await s.rig.open(8)
        s.kept.setTarget(ProcessLabKeptSource(s.rig.session))
        await hold(s, Set(ids))
        let number = s.hand.holds[ids[0]]?.number
        loaded.release()
        await turn(s)
        XCTAssertEqual(s.hand.holds[ids[0]]?.number, number)
        XCTAssertTrue(s.rig.letGo.isEmpty)
        XCTAssertTrue(s.hand.lost.isEmpty)
    }

    func testTheEndOfALookAtTheProgramBeforeBeginsNoSecondLook() async {
        let (s, loaded) = rig(), ids = s.rig.rows([5])
        await open(s, loaded)
        await hold(s, Set(ids))
        loaded.isOpen = false
        await turn(s)
        s.rig.gone()
        loaded.isOpen = true
        await s.rig.open(8)
        s.kept.setTarget(ProcessLabKeptSource(s.rig.session))
        await hold(s, Set(ids))
        loaded.isOpen = false
        await turn(s)
        let asked = loaded.asked
        loaded.releaseFirst()
        await s.rig.serve()
        for _ in 0..<3 { await turn(s) }
        XCTAssertEqual(loaded.asked, asked, "the look at this program is still under way")
        XCTAssertEqual(s.hand.held, 1)
        loaded.isOpen = true
        loaded.release()
        await s.rig.serve()
        await turn(s)
        XCTAssertEqual(loaded.asked, asked + 1, "and then the next one")
    }

    // MARK: #3594: macOS is told while something is held

    /// Counts; nothing real begins.
    @MainActor private final class Work {
        var begun = 0, ended = 0
        init(_ hand: ProcessLabHand) {
            hand.beginWork = { [self] in
                begun += 1
                return { [self] in ended += 1 }
            }
        }
        var all: [Int] { [begun, ended] }
    }

    func testTheWorkBeginsWithTheFirstHeldValueAndEndsWithTheLast() async {
        let (s, loaded) = rig(), ids = s.rig.rows([5, 6]), work = Work(s.hand)
        s.kept.onScreen = { ids }
        await open(s, loaded, isOnScreen: true)
        await turn(s)
        await turn(s)
        XCTAssertTrue(s.kept.isReading)
        XCTAssertEqual(work.all, [0, 0], "the clock of a list on screen needs none")
        await hold(s, [ids[0]])
        XCTAssertEqual(work.all, [1, 0])
        await hold(s, [ids[1]])
        XCTAssertEqual(held(s).count, 2)
        XCTAssertEqual(work.all, [1, 0], "one for all")
        s.kept.hold([ids[0]], nil)
        await s.rig.serve()
        XCTAssertEqual(held(s).count, 1)
        XCTAssertEqual(work.all, [1, 0])
        s.kept.hold([ids[1]], nil)
        await s.rig.serve()
        XCTAssertEqual(work.all, [1, 1])
        await turn(s)
        XCTAssertEqual(work.all, [1, 1])
        await hold(s, Set(ids))
        XCTAssertEqual(work.all, [2, 1])
        loaded.at = [0x1000: Self.two, 0x1004: Self.two]
        await turn(s)
        await s.until("let go") { s.rig.held.isEmpty }
        XCTAssertEqual(work.all, [2, 2], "let go by the look at the libraries")
    }

    func testTheWorkEndsWithTheYesTheProgramAndTheLabAlsoInTheMiddleOfAnAct() async {
        enum End: CaseIterable { case takenBack, over, closed }
        for end in End.allCases {
            for isInTheMiddle in [false, true] {
                let (s, loaded) = rig(), ids = s.rig.rows([5]), work = Work(s.hand), what = "\(end) \(isInTheMiddle)"
                await open(s, loaded)
                await hold(s, Set(ids))
                if isInTheMiddle {
                    s.kept.change(Set(ids), to: "9")
                    await s.until("let go for the write") { s.hand.holds.isEmpty }
                }
                XCTAssertEqual(work.all, [1, 0], what)
                let tool = s.rig.lab.tool
                switch end {
                case .takenBack:
                    s.rig.session.pressChanging()
                    await s.rig.lab.say(.mayChange(.takenBack))
                case .over: await s.rig.lab.say(.over(MemoryOver(.ended, "The program has ended.")))
                case .closed: s.rig.session.close()
                }
                XCTAssertEqual(work.all, [1, 1], what + ": at once")
                if end != .takenBack { s.rig.gone() }
                for _ in 0..<20 where !tool.open.isEmpty { await s.rig.lab.answer(.failure(.over), tool) }
                await s.rig.lab.settle()
                XCTAssertEqual(work.all, [1, 1], what)
            }
        }
    }

    func testWhatIsLetGoOnlyToBeHeldAgainDoesNotEndTheWork() async {
        enum Act: CaseIterable { case typed, undone, otherWay, key, moved }
        for act in Act.allCases {
            let (s, loaded) = rig([0x1000: Self.one, 0x2010: Self.library(3, 0x2000)]), id = act == .moved ? s.row() : s.rig.rows([5])[0], what = "\(act)"
            await open(s, loaded)
            if act == .undone {
                s.kept.change([id], to: "9")
                await s.rig.serve()
            }
            let work = Work(s.hand)
            await hold(s, [id])
            XCTAssertEqual(work.all, [1, 0], what)
            switch act {
            case .typed: s.kept.change([id], to: "9")
            case .undone: s.rig.undo.undo()
            case .otherWay: s.kept.hold([id], .up)
            case .key:
                let press = ProcessLabPress(id, isHold: false) { _ in }
                s.hand.press(press, "9")
                await s.rig.serve()
                XCTAssertEqual(work.all, [1, 0], what + ": pressed")
                s.hand.release(press)
            case .moved:
                s.lead(to: 0x3000)
                await turn(s)
                await turn(s)
            }
            await s.rig.serve()
            XCTAssertEqual(s.rig.letGo.count, act == .key ? 2 : 1, what + ": it was let go")
            XCTAssertEqual(held(s), [act == .moved ? 0x3010 : 0x1000], what + ": and is held again")
            XCTAssertEqual(work.all, [1, 0], what)
            s.kept.hold([id], nil)
            await s.rig.serve()
            XCTAssertEqual(work.all, [1, 1], what + ": nothing keeps it")
        }
    }

    /// No row begins a real one.
    func testTheLabTellsMacOSAndLetsTheMacSleep() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/ProsperApp/ProcessLab/ProcessLabWindow.swift")
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(text.contains("model.hand.beginWork = {"))
        XCTAssertTrue(text.contains("beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason:"))
        XCTAssertTrue(text.contains("return { ProcessInfo.processInfo.endActivity(work) }"))
    }

    // MARK: #3594: what nobody knew when it began

    private enum Way: CaseIterable { case typed, refused, moved }

    func testWhatWasUnknownGoesOnAndWhatWasKnownDoesNot() async {
        let cases: [(then: ProcessLabGround, now: ProcessLabGround, why: KeptMiss?)] = [
            (.unknown, .unknown, nil), (.unknown, Self.one, nil), (Self.one, .unknown, .libraryUnknown), (Self.one, Self.two, .otherLibrary), (Self.one, Self.one, nil)]
        for way in Way.allCases {
            for (then, now, why) in cases {
                let (s, loaded) = rig([0x1000: then]), id = way == .moved ? s.row() : s.rig.rows([5])[0], what = "\(way) \(then) \(now)"
                await open(s, loaded)
                await hold(s, [id])
                XCTAssertEqual(held(s), [way == .moved ? 0x2010 : 0x1000], what)
                loaded.at = [0x1000: now]
                switch way {
                case .typed: s.kept.change([id], to: "9")
                case .refused:
                    s.rig.obstacles = [0x1000: .refused]
                    s.kept.change([id], to: "9")
                case .moved:
                    s.lead(to: 0x3000)
                    await turn(s)
                    await turn(s)
                }
                await s.rig.serve()
                XCTAssertEqual(s.rig.letGo.count, 1, what + ": let go at the old one")
                XCTAssertEqual(held(s), why != nil ? [] : [way == .moved ? 0x3010 : 0x1000], what)
                XCTAssertEqual(s.hand.lost[id], why, what)
                guard why == nil else {
                    // After a refused write the line above the list is about the write, and the row says this.
                    if way != .refused { XCTAssertEqual(s.kept.problem, why.map { "1 value is not held any more. " + KeptWords.lost($0) }, what + ": and said") }
                    continue
                }
                if way != .refused { XCTAssertNil(s.kept.problem, what) }
                XCTAssertEqual(s.hand.holds[id]?.isGrounded, now != .unknown, what + ": what is known now is its ground")
                // From the first look that knows it is watched.
                loaded.at = [0x1000: Self.one]
                await turn(s)
                await turn(s)
                XCTAssertEqual(held(s).count, 1, what)
                loaded.at = [0x1000: Self.two]
                await turn(s)
                await s.until("let go") { s.rig.held.isEmpty }
                XCTAssertEqual(s.hand.lost[id], .otherLibrary, what)
            }
        }
    }

    /// The first pointer and the address are asked each for itself.
    func testAnUnknownPlaceDoesNotSpeakForTheOther() async {
        for isSame in [true, false] {
            let three = Self.library(3, 0x2000), (s, loaded) = rig([0x1000: .unknown, 0x2010: three]), id = s.row()
            await open(s, loaded)
            await hold(s, [id])
            if !isSame { loaded.at[0x2010] = Self.two }
            s.kept.change([id], to: "9")
            await s.rig.serve()
            XCTAssertEqual(held(s), isSame ? [0x2010] : [])
            XCTAssertEqual(s.hand.lost[id], isSame ? nil : .otherLibrary)
        }
    }

    /// The rule of #3547 stays for these: nothing begins again on unknown ground.
    func testAnUndoAndTheEndOfAKeyHoldNothingAgainWhereNobodyKnows() async {
        for isKey in [true, false] {
            for (then, now) in [(.unknown, .unknown), (.unknown, Self.one), (Self.one, Self.one)] as [(ProcessLabGround, ProcessLabGround)] {
                let (s, loaded) = rig([0x1000: then]), id = s.rig.rows([5])[0], what = "\(isKey) \(then) \(now)", press = ProcessLabPress(id, isHold: false) { _ in }
                await open(s, loaded)
                await hold(s, [id])
                if isKey { s.hand.press(press, "9") } else { s.kept.change([id], to: "9") }
                await s.rig.serve()
                XCTAssertEqual(s.rig.value(id), 9, what)
                XCTAssertEqual(held(s), [0x1000], what + ": a typed value goes on")
                loaded.at = [0x1000: now]
                if isKey { s.hand.release(press) } else { s.rig.undo.undo() }
                await s.rig.serve()
                XCTAssertEqual(s.rig.value(id), 5, what)
                XCTAssertEqual(held(s), then == .unknown ? [] : [0x1000], what)
                XCTAssertEqual(s.hand.lost[id], then == .unknown ? .libraryUnknown : nil, what)
            }
        }
    }

    // MARK: let go for a moment

    /// The typed value itself asks nothing, as before. What was held is not held again in another library.
    func testAHeldRowThatTakesATypedValueIsHeldAgainOnlyInTheSameLibrary() async {
        for (now, why) in [(Self.one, nil), (Self.two, .otherLibrary), (.unknown, .libraryUnknown)] as [(ProcessLabGround, KeptMiss?)] {
            let (s, loaded) = rig(), ids = s.rig.rows([5]), what = "\(now)"
            await open(s, loaded)
            await hold(s, Set(ids))
            loaded.at = [0x1000: now]
            s.kept.change(Set(ids), to: "9")
            await s.until("let go for the write") { s.rig.held.isEmpty }
            s.hand.lookAtGround()
            await s.rig.serve()
            XCTAssertEqual(s.rig.value(ids[0]), 9, what)
            XCTAssertEqual(held(s), why == nil ? [0x1000] : [], what)
            XCTAssertEqual(s.hand.lost[ids[0]], why, what)
            XCTAssertEqual(s.kept.problem, why.map { "1 value is not held any more. " + KeptWords.lost($0) }, what)
        }
    }

    // MARK: rows that follow pointers

    func testAPointerRowIsLetGoWhenItsFirstPointerOrItsValueLiesInAnotherLibrary() async {
        for place in [0x1000, 0x2010] as [UInt64] {
            let (s, loaded) = rig([0x1000: Self.one, 0x2010: Self.library(3, 0x2000)]), id = s.row()
            await open(s, loaded)
            await hold(s, [id])
            XCTAssertEqual(held(s), [0x2010])
            loaded.at[place] = Self.two
            await turn(s)
            await s.until("let go") { s.rig.held.isEmpty }
            XCTAssertEqual(s.hand.lost, [id: .otherLibrary], "the same number lies there as before")
        }
    }

    func testAPointerRowMovesOnOnlyWhileItsFirstPointerIsOfTheSameLibrary() async {
        for isSame in [true, false] {
            let (s, loaded) = rig([0x1000: Self.one, 0x2010: Self.library(3, 0x2000)]), id = s.row()
            await open(s, loaded)
            await hold(s, [id])
            s.lead(to: 0x3000)
            if !isSame { loaded.at[0x1000] = Self.two }
            await turn(s)
            await turn(s)
            XCTAssertEqual(s.order, isSame ? ["hold 2010", "let go", "hold 3010"] : ["hold 2010", "let go"])
            XCTAssertEqual(held(s), isSame ? [0x3010] : [], "other memory than before, which its pointers chose")
            XCTAssertEqual(s.hand.lost[id], isSame ? nil : .otherLibrary)
        }
    }
}
