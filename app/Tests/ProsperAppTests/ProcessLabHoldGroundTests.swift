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
