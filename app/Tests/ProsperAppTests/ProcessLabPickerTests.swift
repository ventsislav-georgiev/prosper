import AppKit
import XCTest
@testable import ProsperApp
@testable import ProtectedPrograms
@testable import StatsCore

/// #3372: the list as it lives, on a made-up Mac.
@MainActor
final class ProcessLabPickerTests: XCTestCase {
    private func rig(_ programs: [ProcessLabSeen], apps: [Int32: String] = [:], recents: [ProcessLabRecent] = []) -> LabRig {
        let r = LabRig(programs, apps: apps, recents: recents)
        addTeardownBlock { @MainActor in
            r.mac.release()
            r.picker.stop()
        }
        return r
    }
    private let three = [labSeen(20, "Alpha", path: "/opt/alpha"), labSeen(30, "Beta", path: "/opt/beta"), labSeen(40, "Gamma", path: "/opt/gamma")]

    // MARK: live

    func testStartsAndEndsComeInByThemselvesAndNothingIsReadBetween() async throws {
        let r = rig(three)
        XCTAssertEqual(r.mac.lists, 0, "nothing before it is seen")
        await r.open()
        XCTAssertEqual(r.names, ["Alpha", "Beta", "Gamma"])
        XCTAssertFalse(r.picker.rows.contains(where: \.isNew))
        let lists = r.mac.lists
        await r.mac.quiet()
        XCTAssertEqual(r.mac.lists, lists)
        r.mac.start(labSeen(50, "Aaa", path: "/opt/aaa", start: 200))
        await eventually("it comes") { r.row(50) != nil }
        await r.settle()
        XCTAssertEqual(r.row(50)?.marks, ["New"])
        r.mac.end(20)
        await eventually("it ends") { r.row(20)?.hasEnded == true }
        XCTAssertEqual(r.row(20)?.refusal, .ended)
        XCTAssertTrue(r.row(20)?.choice == nil)
        XCTAssertEqual(r.names, ["Aaa", "Alpha", "Beta", "Gamma"], "in its place")
        r.mac.start(labSeen(60, "Zeta", path: "/opt/zeta", start: 201))
        await eventually("the next change") { r.row(60) != nil }
        XCTAssertTrue(r.row(20) == nil)
        XCTAssertEqual(r.row(50)?.isNew, true, "for as long as the picker is open")
        XCTAssertEqual(r.mac.onMain, 0)
    }

    func testAnEndedProgramThatMacOSStillListsIsEnded() async {
        let r = rig(three)
        await r.open()
        r.mac.end(30, lingers: true)
        await eventually("it ends") { r.row(30)?.hasEnded == true }
        await r.settle()
        XCTAssertEqual(r.row(30)?.hasEnded, true)
    }

    func testHiddenOrClosedItReadsAndWatchesNothing() async {
        let r = rig(three)
        await r.open()
        XCTAssertEqual(r.mac.watches, 1)
        r.picker.isSeen = false
        await r.mac.quiet()
        XCTAssertEqual(r.mac.watches, 0)
        let lists = r.mac.lists
        r.mac.end(20)
        r.mac.start(labSeen(50, "Aaa", start: 200))
        r.picker.show(onlyMine: false)
        await r.mac.quiet()
        XCTAssertEqual(r.mac.lists, lists)
        XCTAssertEqual(r.names, ["Alpha", "Beta", "Gamma"], "the rows stay")
        r.picker.isSeen = true
        await eventually("read again") { r.row(50) != nil }
        XCTAssertTrue(r.row(20) == nil, "what ended while nobody looked is only not there")
        XCTAssertEqual(r.row(50)?.isNew, true)
        r.picker.stop()
        r.picker.isSeen = false
        r.picker.isSeen = true
        await r.mac.quiet()
        XCTAssertEqual(r.mac.watches, 0, "closed is for good")
    }

    func testTheSelectionStaysByPidAndStart() async {
        let r = rig(three)
        await r.open()
        r.picker.select(labID(30))
        r.mac.start(labSeen(50, "Aaa", path: "/opt/aaa", start: 200))
        await eventually("it comes") { r.row(50) != nil }
        XCTAssertEqual(r.picker.selected, labID(30))
        r.picker.search = "gamma"
        XCTAssertTrue(r.picker.chosen == nil && r.picker.whyNot != nil)
        r.picker.search = ""
        XCTAssertEqual(r.picker.chosen?.name, "Beta")
        r.mac.end(30)
        await eventually("it ends") { r.picker.chosen?.hasEnded == true }
        XCTAssertEqual(r.picker.whyNot, "Ended")
        r.mac.start(labSeen(30, "Beta", path: "/opt/beta", start: 300))
        await eventually("another one with its pid") { r.row(30)?.id == labID(30, start: 300) }
        XCTAssertTrue(r.picker.selected == nil)
    }

    func testOnlyMineAndAll() async {
        let r = rig(three + [labSeen(70, "daemon", path: "/opt/daemon", user: 0)])
        await r.open()
        XCTAssertTrue(r.row(70) == nil && r.picker.isOnlyMine)
        r.picker.select(labID(30))
        r.picker.show(onlyMine: false)
        await eventually("all") { r.row(70) != nil }
        XCTAssertEqual(r.row(70)?.refusal, .otherUser)
        XCTAssertEqual(r.names.last, "daemon")
        XCTAssertEqual(r.row(70)?.isNew, false)
        XCTAssertEqual(r.picker.selected, labID(30))
        r.picker.show(onlyMine: true)
        await eventually("mine") { r.row(70) == nil }
        XCTAssertEqual(r.names, ["Alpha", "Beta", "Gamma"], "none of them has ended")
        await r.mac.quiet()
        XCTAssertEqual(r.mac.wide, [false, true, false])
        XCTAssertEqual(r.mac.watches, 1)
    }

    func testAListThatCannotBeReadOrWatchedSaysSo() async {
        let r = rig(three)
        r.mac.fails = true
        r.picker.isSeen = true
        await eventually("told") { r.picker.state == .failed }
        r.mac.fails = false
        r.mac.start(labSeen(50, "Aaa", start: 200))
        await eventually("read") { r.row(50) != nil }
        r.mac.fails = true
        r.mac.end(20)
        await r.mac.quiet()
        XCTAssertEqual(r.picker.state, .there)
        XCTAssertEqual(r.picker.rows.count, 4, "the rows stay")

        let blind = rig(three)
        blind.mac.cannotOpen = true
        blind.picker.isSeen = true
        await eventually("once") { blind.picker.rows.count == 3 }
        XCTAssertTrue(blind.picker.watchProblem?.hasPrefix("The list does not change by itself: ") == true)
    }

    // MARK: the reason before a press

    func testTheReasonIsThereBeforeAPress() async {
        let r = rig(three + [labSeen(50, "Hard", path: "/opt/hard"), labSeen(60, "Vault", path: "/opt/vault")], apps: [50: "Hard"])
        r.mac.set(50, flags: LabMac.hardened)
        r.mac.set(60, .never(.listed(.passwords)))
        await r.open()
        await eventually("judged") { r.row(60)?.refusal == .protected }
        XCTAssertEqual(r.names, ["Alpha", "Beta", "Gamma", "Hard", "Vault"])
        XCTAssertEqual(r.mac.judged, 4, "a hardened one is not looked at further, and each only once")
        for (pid, reason) in [(Int32(50), ProcessLabRefusal.hardened), (60, .protected)] {
            r.picker.select(labID(pid))
            XCTAssertEqual(r.picker.whyNot, reason.words)
            r.picker.open()
            r.picker.submit()
            r.picker.open(labID(pid))
        }
        XCTAssertEqual(r.hands.picked, [])
        r.picker.copy()
        XCTAssertEqual(r.hands.copied, ["Vault\t60\t\t/opt/vault\t\(ProcessLabRefusal.protected.words)"])
    }

    func testUntilItsSignatureIsLookedAtAProgramIsNotOpened() async {
        let r = rig([labSeen(20, "Alpha")])
        r.mac.holds = true
        r.picker.isSeen = true
        await eventually("the list does not wait") { r.row(20) != nil }
        r.picker.select(labID(20))
        XCTAssertEqual(r.picker.whyNot, ProcessLabRefusal.looking.words)
        r.picker.open()
        XCTAssertEqual(r.hands.picked, [])
        r.mac.release()
        await eventually("known") { r.picker.whyNot == nil }
    }

    func testTheFlagsOfTheNextProgramWithThatPidDoNotCount() async {
        let r = rig([labSeen(20, "Alpha")])
        r.mac.swaps = [20]
        r.picker.isSeen = true
        await eventually("read") { r.row(20) != nil }
        await r.mac.quiet()
        XCTAssertEqual(r.picker.rows.first { $0.id == labID(20) }?.refusal, .ended)
    }

    /// A program that becomes another one keeps its pid and its start time.
    func testAnotherProgramInItsPlaceIsLookedAtAnew() async {
        let r = rig([labSeen(20, "Alpha", path: "/opt/alpha")])
        r.mac.holds = true
        r.mac.set(20, .never(.listed(.passwords)))
        r.picker.isSeen = true
        await eventually("asked") { r.mac.judged == 1 }
        r.mac.holds = false
        r.mac.set(20, .ask(lines: [], ownBuildBox: false))
        r.mac.replace(labSeen(20, "Shop", path: "/opt/Shop"))
        await eventually("asked again") { r.row(20)?.name == "Shop" && r.picker.rows.allSatisfy { $0.refusal == nil } }
        r.mac.release()
        await eventually("the first answer comes last") { r.mac.answered == 2 }
        await r.settle()
        XCTAssertTrue(r.row(20)?.refusal == nil, "the answer about the one before does not count")
        XCTAssertEqual(r.row(20)?.bundleID, "com.example.shop")
        r.mac.set(20, flags: LabMac.hardened)
        r.mac.replace(labSeen(20, "Shop", path: "/opt/Shop"))
        await eventually("hardened now") { r.row(20)?.refusal == .hardened }
    }

    // MARK: open

    func testOpenHandsTheProgramOverAndKeepsIt() async throws {
        let r = rig(three + [labSeen(50, "Shop", path: "/opt/Shop")], apps: [40: "Gamma"], recents: [ProcessLabRecent(path: "/opt/beta", bundleID: nil)])
        await r.open()
        XCTAssertEqual(r.names, ["Beta", "Gamma", "Alpha", "Shop"])
        r.picker.open()
        XCTAssertEqual(r.hands.picked, [], "none is selected")
        r.picker.select(labID(50))
        r.picker.open()
        XCTAssertEqual(r.hands.picked, [ProcessLabChoice(id: labID(50), path: "/opt/Shop", bundleID: "com.example.shop", name: "Shop")])
        XCTAssertEqual(r.hands.kept, [ProcessLabRecent(path: "/opt/Shop", bundleID: "com.example.shop"), ProcessLabRecent(path: "/opt/beta", bundleID: nil)])
        XCTAssertEqual(r.names, ["Shop", "Beta", "Gamma", "Alpha"])
    }

    func testReturnInTheSearchFieldFirstChooses() async {
        let r = rig(three)
        await r.open()
        r.picker.search = "beta"
        r.picker.submit()
        XCTAssertEqual(r.picker.selected, labID(30))
        XCTAssertEqual(r.hands.picked, [])
        r.picker.submit()
        XCTAssertEqual(r.hands.picked.map(\.path), ["/opt/beta"])
        r.picker.escape()
        XCTAssertTrue(r.picker.search.isEmpty && r.hands.left == 0)
        r.picker.escape()
        XCTAssertEqual(r.hands.left, 1)
    }

    func testAnAppThatComesIntoTheDockLaterGoesUp() async {
        let r = rig(three)
        await r.open()
        r.hands.apps = [40: "Gamma Studio"]
        r.hands.appsChanged?()
        XCTAssertEqual(r.names, ["Gamma Studio", "Alpha", "Beta"])
    }

    // MARK: Start a Program…

    func testAStartedProgramIsSelected() async {
        let r = rig(three)
        await r.open()
        r.picker.search = "alpha"
        let mac = r.mac
        r.hands.launch = { _ in mac.start(labSeen(80, "Shop", path: "/opt/Shop", start: 200)); return 80 }
        await r.picker.start()
        await eventually("selected") { r.picker.selected == labID(80, start: 200) }
        XCTAssertEqual(r.hands.launched, [URL(fileURLWithPath: "/Applications/Shop.app")])
        XCTAssertTrue(r.picker.search.isEmpty && r.picker.startProblem == nil && !r.picker.isStarting)
        XCTAssertEqual(r.picker.sought, labID(80, start: 200))
        // One that ran already, and nothing starts: the list is read for it.
        r.hands.launch = { _ in 20 }
        await r.picker.start()
        await eventually("the one that ran") { r.picker.selected == labID(20) }
    }

    func testAStartThatGoesWrongSaysSo() async {
        let r = rig(three)
        await r.open()
        r.hands.launch = { _ in throw NSError(domain: "x", code: 1, userInfo: [NSLocalizedDescriptionKey: "It is\ndamaged."]) }
        await r.picker.start()
        XCTAssertEqual(r.picker.startProblem, "Not started: It is damaged.")
        r.hands.launch = { _ in 81 }
        await r.picker.start()
        await eventually("never seen") { r.picker.startProblem == ProcessLabPicker.endedAtOnce }
        r.hands.launch = { _ in -1 }
        await r.picker.start()
        XCTAssertEqual(r.picker.startProblem, ProcessLabPicker.endedAtOnce)
        r.hands.chosen = nil
        await r.picker.start()
        XCTAssertTrue(r.picker.startProblem == nil && r.picker.selected == nil)
        XCTAssertEqual(r.hands.launched.count, 3)
    }

    func testOneStartAtATimeAndNoneAfterTheEnd() async {
        let r = rig(three)
        await r.open()
        var waiting: CheckedContinuation<Int32, Never>?
        r.hands.launch = { _ in await withCheckedContinuation { waiting = $0 } }
        let first = Task { await r.picker.start() }
        await eventually("it starts") { waiting != nil }
        await r.picker.start()
        XCTAssertEqual(r.hands.asked, 1)
        r.picker.stop()
        waiting?.resume(returning: 20)
        await first.value
        await r.mac.quiet()
        XCTAssertTrue(r.picker.selected == nil && r.picker.startProblem == nil)
        await r.picker.start()
        XCTAssertEqual(r.hands.asked, 1)
    }

    /// Hidden while the program starts: it is selected when the list is seen again.
    func testAStartWhileHidden() async {
        let r = rig(three)
        await r.open()
        let mac = r.mac, picker = r.picker
        r.hands.launch = { _ in picker.isSeen = false; mac.start(labSeen(80, "Shop", start: 200)); return 80 }
        await r.picker.start()
        XCTAssertTrue(r.picker.selected == nil)
        r.picker.isSeen = true
        await eventually("selected") { r.picker.selected == labID(80, start: 200) }
    }

    /// The real calls, about this test program alone: its start time, its flags, and the watch's list.
    func testTheRealCallsAboutThisProgram() async throws {
        let calls = ProcessLabCalls.live(), me = getpid()
        let one = try XCTUnwrap(calls.list()?.first { $0.id.pid == me })
        XCTAssertEqual(one.user, geteuid())
        XCTAssertTrue(one.path != nil)
        XCTAssertEqual(calls.start(me), one.id.startedMicroseconds)
        XCTAssertTrue(calls.signing(me).value != nil)
        let verdict = await calls.verdict(one.id)
        XCTAssertTrue(verdict != nil)
        let other = await calls.verdict(ProcessIdentity(pid: me, startSeconds: 1, startMicroseconds: 0))
        XCTAssertTrue(other == nil, "another start of that pid")
        XCTAssertTrue(calls.watch(true).list()?.contains(me) == true && calls.watch(false).list()?.contains(me) == true)
    }
}
