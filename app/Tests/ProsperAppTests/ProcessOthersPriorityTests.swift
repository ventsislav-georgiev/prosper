import AppKit
import ProsperEngineKernel
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3671: a higher priority for any program, and priority and background for programs of root and other users, through the run of #3670. The
/// programs, the helper and the password are made up; a priority is written down and goes nowhere.
@MainActor
final class ProcessOthersPriorityTests: XCTestCase {
    private typealias Rig = ProcessOthersEndTests.Rig
    private static func named(_ name: String, _ pid: Int32) -> String { "\u{2068}\(name)\u{2069} (\(pid))" }
    private let rows = [fakeProcess(13, name: "app"), fakeProcess(15, name: "other"), fakeProcess(16, name: "rootd"), fakeProcess(17, name: "guestd"), fakeProcess(18, name: "same")]
    private static let raised = "macOS lets only an administrator raise it, and asks for the password."

    private func rig(_ nices: [Int32: Int32] = [:], roots: Set<pid_t> = [16, 17]) -> Rig {
        let r = Rig(rows, roots: roots)
        for (pid, nice) in nices { r.fake.nices[pid] = nice }
        addTeardownBlock { @MainActor in r.actions.stop() }
        return r
    }
    private func item(_ title: String, _ r: Rig, _ pids: [Int32]) -> NSMenuItem? {
        ProcessTableController.rowMenu(pids.map(r.id), r.actions).items.first { $0.title.replacingOccurrences(of: "\u{2026}", with: "") == title }
    }
    /// "Normal*" has the mark, "(Low)" is grey.
    private func levels(_ r: Rig, _ pids: [Int32]) -> [String] {
        (item("Priority", r, pids)?.submenu?.items ?? []).map { ($0.isEnabled ? $0.title : "(\($0.title))") + ($0.state == .on ? "*" : "") }
    }
    private func adds(_ r: Rig) -> [String] { r.wire.sent.filter { $0.hasPrefix("add") } }

    // MARK: priority

    func testOwnUp() async {
        let r = rig([13: 20])
        XCTAssertEqual(levels(r, [13]), ["Normal", "Below Normal", "(Low)*"])
        r.ask(.lower(0), [13])
        let question = r.actions.question
        XCTAssertEqual(question?.title, "Raise the priority of \(Self.named("app", 13)) to Normal?")
        XCTAssertEqual(question?.verb, "Raise Priority")
        XCTAssertEqual(question?.othersLine, Self.raised)
        XCTAssertEqual(question?.warning, "It gets more of the processor again.")
        XCTAssertEqual((question?.names ?? ["-"]) + (question?.othersNames ?? ["-"]), [], "the title has its name")
        XCTAssertEqual(r.wire.sent, [], "nothing before the yes")
        r.actions.answer(true)
        XCTAssertEqual(r.actions.othersCard?.title, "Waiting for macOS")
        await r.ends()
        XCTAssertEqual(r.wire.sent, ["info", "begin priority(0)", "add 7 13 1013 1", "approve 7 1", "perform 7"])
        XCTAssertEqual(r.fake.sent, [], "never by the app itself")
        XCTAssertEqual(r.said.last, "Raised the priority of 1 program")
        XCTAssertEqual(r.looks, 1, "the list is read anew")
        XCTAssertEqual(r.clock.waits, [], "the look after 5 seconds is for End")
        r.fake.nices[13] = 0
        XCTAssertEqual(levels(r, [13]), ["(Normal)*", "Below Normal", "Low"])
    }

    func testOwnUpIsAlwaysAskedAbout() async {
        func own(_ pid: Int32, _ name: String) -> ProcessRow {
            ProcessRow(id: ProcessIdentity(pid: pid, startSeconds: 10, startMicroseconds: 0), parentPID: 12, userID: getuid(), user: "example", state: .running, nice: 10,
                       name: name, path: "/Users/example/\(name)", numbers: nil, rates: nil)
        }
        let r = Rig([own(13, "app"), own(15, "other")], roots: [], isNeeded: false)
        r.actions.asks = { false }
        r.ask(.lower(20), [15])
        XCTAssertTrue(r.actions.question == nil)
        XCTAssertEqual(r.fake.sent, ["15 NICE 20"], "control: at once")
        r.ask(.lower(0), [13])
        XCTAssertEqual(r.actions.question?.othersLine, Self.raised, "no password window out of nowhere")
        XCTAssertEqual(r.wire.sent, [])
        r.actions.stop()
    }

    func testOwnDownNeedsNoHelper() async {
        let r = rig()
        r.ask(.lower(10), [13])
        XCTAssertEqual(r.actions.question?.title, "Lower the priority of app (13) to Below Normal?")
        XCTAssertEqual(r.actions.question?.warning, "It gives way to other programs. Only an administrator can raise it again.")
        XCTAssertTrue(r.actions.question?.othersLine == nil)
        r.actions.answer(true)
        XCTAssertEqual(r.fake.sent, ["13 NICE 10"])
        XCTAssertEqual(r.wire.sent, [])
        XCTAssertEqual(r.reads, 0)
        XCTAssertTrue(r.actions.othersCard == nil)
    }

    /// The helper raises none of these, so the question does not say that an administrator could.
    func testOwnDownOfAProgramOfMacOSStays() {
        let r = Rig([ProcessRow(id: ProcessIdentity(pid: 13, startSeconds: 10, startMicroseconds: 0), parentPID: 1, userID: getuid(), user: "example", state: .running, nice: 0,
                                name: "app", path: "/System/Applications/Example.app/Contents/MacOS/app", numbers: nil, rates: nil)], roots: [], isNeeded: false)
        r.ask(.lower(10), [13])
        XCTAssertEqual(r.actions.question?.warning,
                       "It gives way to other programs. macOS allows only an administrator to raise it again, so it stays until the program is started again.")
        r.actions.stop()
    }

    func testOthersUpAndDown() async {
        let r = rig([16: 20])
        r.ask(.lower(10), [16])
        XCTAssertEqual(r.actions.question?.title, "Raise the priority of \(Self.named("rootd", 16)) to Below Normal?")
        XCTAssertEqual(r.actions.question?.othersLine, "It belongs to macOS or another user. macOS asks for an administrator's password.")
        r.actions.answer(true)
        await r.ends()
        r.ask(.lower(10), [17])
        XCTAssertEqual(r.actions.question?.title, "Lower the priority of \(Self.named("guestd", 17)) to Below Normal?")
        XCTAssertEqual(r.actions.question?.verb, "Lower Priority")
        r.actions.answer(true)
        await r.ends()
        XCTAssertEqual(r.wire.sent.filter { $0.hasPrefix("begin") }, ["begin priority(10)", "begin priority(10)"])
        XCTAssertEqual(adds(r), ["add 7 16 1016 1", "add 7 17 1017 1"])
        XCTAssertEqual(r.said.last, "Lowered the priority of 1 program")
        XCTAssertEqual(r.fake.sent, [])
    }

    func testBothSortsInOnePress() async {
        let r = rig([13: 20, 15: 0, 16: 20, 17: 0, 18: 10])
        r.wire.set(results: [.done, .gone, .done])
        r.ask(.lower(10), [13, 15, 16, 17, 18])
        let question = r.actions.question
        XCTAssertEqual(question?.title, "Set the priority of 4 programs to Below Normal?", "one has it already")
        XCTAssertEqual(question?.names, ["other (15)"])
        XCTAssertEqual(question?.othersNames, [Self.named("app", 13), Self.named("rootd", 16), Self.named("guestd", 17)])
        XCTAssertEqual(question?.othersLine, "Some of these belong to macOS or another user, and only an administrator may raise the priority of the rest. macOS asks for the password.")
        XCTAssertEqual(question?.warning, "Some get more of the processor again, the others give way.")
        XCTAssertEqual(r.fake.sent, [])
        r.actions.answer(true)
        XCTAssertEqual(r.fake.sent, ["15 NICE 10"], "down at once")
        await r.ends()
        XCTAssertEqual(r.wire.times("begin"), 1, "one password")
        XCTAssertEqual(adds(r), ["add 7 13 1013 1", "add 7 16 1016 1", "add 7 17 1017 1"])
        XCTAssertEqual(r.notes, ["\(Self.named("rootd", 16)) was left alone: it has ended or is another program now."])
        XCTAssertEqual(r.said.last?.hasPrefix("Changed the priority of 2 programs"), true)
        XCTAssertEqual(r.actions.failed, [], "no Try Again")
    }

    func testTheSameLevelAndAboveNormal() {
        let r = rig([13: 10, 16: 10])
        XCTAssertEqual(item("Priority", r, [13, 16])?.submenu?.items.dropFirst().first?.toolTip, "Below Normal is not possible: they have this priority already")
        r.ask(.lower(10), [13, 16])
        XCTAssertTrue(r.actions.question == nil)
        r.ask(.lower(-5), [13, 16])
        XCTAssertTrue(r.actions.question == nil, "nobody gets more than normal")
        r.fake.nices[16] = -10
        r.ask(.lower(-5), [16])
        XCTAssertTrue(r.actions.question == nil, "the helper would take it for normal")
        XCTAssertEqual(r.reads, 0)
        r.ask(.lower(0), [16])
        XCTAssertEqual(r.actions.question?.title, "Lower the priority of \(Self.named("rootd", 16)) to Normal?")
    }

    func testTheSwitchIsOff() {
        let r = rig([13: 10])
        r.wire.flag.set(false)
        XCTAssertEqual(levels(r, [13]), ["(Normal)", "(Below Normal)*", "Low"])
        XCTAssertEqual(item("Priority", r, [13])?.submenu?.items.first?.toolTip,
                       "Normal is not possible: macOS allows only an administrator to raise it again; the switch is off")
        for title in ["Priority", "Background", "End"] {
            XCTAssertEqual(item(title, r, [16])?.isEnabled, false)
            XCTAssertEqual(item(title, r, [16])?.toolTip, "\(title) is not possible: belongs to root; the switch is off")
        }
        XCTAssertEqual(item("Suspend", r, [16])?.toolTip, "Suspend is not possible: belongs to root", "no switch helps")
        r.ask(.lower(0), [13, 16])
        r.actions.toggleBackground([r.id(13), r.id(16)])
        XCTAssertTrue(r.actions.question == nil)
        XCTAssertEqual(r.fake.sent, ["13 BACK on"])
        XCTAssertEqual(r.notes.last, "rootd (16) was left alone: belongs to root; the switch is off")
        r.ask(.lower(20), [13])
        XCTAssertEqual(r.actions.question?.warning.hasSuffix("so it stays until the program is started again."), true)
        XCTAssertEqual(r.wire.sent, [])
        r.actions.answer(false)
        r.wire.flag.set(true)
        XCTAssertEqual(item("End", r, [16])?.isEnabled, true)
        // ctl, the menu bar and the small windows have no starter.
        r.actions.others = nil
        XCTAssertEqual(item("Priority", r, [13])?.submenu?.items.first?.toolTip, "Normal is not possible: macOS allows only an administrator to raise it again")
        XCTAssertEqual(item("Background", r, [16])?.toolTip, "Background is not possible: belongs to root")
    }

    /// #3688: the switch is on, and the helper would refuse it.
    func testAMacOSThatIsTooOld() {
        let wire = HelperActingTests.Wire(), r = Rig(rows, roots: [16], wire: wire, client: wire.client(system: .init(majorVersion: 15, minorVersion: 0, patchVersion: 0)))
        r.fake.nices[13] = 10
        XCTAssertEqual(levels(r, [13]), ["(Normal)", "(Below Normal)*", "Low"])
        XCTAssertEqual(item("Priority", r, [13])?.submenu?.items.first?.toolTip,
                       "Normal is not possible: macOS allows only an administrator to raise it again; this needs macOS 15.4 or later")
        for title in ["Priority", "Background"] {
            XCTAssertEqual(item(title, r, [16])?.isEnabled, false)
            XCTAssertEqual(item(title, r, [16])?.toolTip, "\(title) is not possible: belongs to root; this needs macOS 15.4 or later")
        }
        r.ask(.lower(0), [13, 16])
        XCTAssertTrue(r.actions.question == nil)
        r.ask(.lower(20), [13])
        XCTAssertEqual(r.actions.question?.warning.hasSuffix("so it stays until the program is started again."), true, "nobody can raise it here")
        XCTAssertEqual(wire.sent, [])
        r.actions.stop()
    }

    func testCancelAndTooMany() async {
        let r = rig([13: 20, 15: 0])
        r.ask(.lower(10), [13, 15])
        r.actions.answer(false)
        XCTAssertEqual(r.fake.sent + r.wire.sent, [], "a no is for both sorts")
        r.wire.next("approve", .hold)
        r.ask(.lower(10), [13, 15])
        r.actions.answer(true)
        await eventually("macOS asks") { r.wire.times("approve") == 1 }
        r.others?.giveUp()
        r.wire.answer("approve")
        await r.ends()
        XCTAssertEqual([r.wire.times("withdraw"), r.wire.times("perform")], [1, 0])
        XCTAssertEqual(r.notes, [])

        let many = (0..<10).map { fakeProcess(Int32(20 + $0), name: "d\($0)") }, all = Rig(many, roots: Set(25..<30))
        for row in many { all.fake.nices[row.id.pid] = 20 }
        all.ask(.lower(0), Array(20..<30))
        XCTAssertEqual(all.actions.question?.title, "Raise the priority of 8 programs to Normal?")
        XCTAssertEqual(all.actions.question?.tooMany, "Left out, because one password is for 8 programs at most: d8 (28), d9 (29)")
        all.actions.answer(true)
        await all.ends()
        XCTAssertEqual(adds(all), (20..<28).map { "add 7 \($0) \(1_000 + $0) 1" })
        all.actions.stop()
    }

    func testGoOnWithoutItAndNotKnown() async throws {
        let r = rig([13: 20, 16: 20])
        r.wire.next("add", .twice)
        r.wire.next("add", .say(.protectedProgram))
        r.ask(.lower(0), [13, 16])
        r.actions.answer(true)
        await r.ends()
        let note = try XCTUnwrap(r.actions.notes.first)
        XCTAssertTrue(note.text.hasPrefix("2 programs: \(Self.named("rootd", 16)): Prosper leaves it alone"), note.text)
        r.actions.askMore(note)
        XCTAssertEqual(r.actions.question?.title, "Raise the priority of \(Self.named("app", 13)) to Normal?", "a new question first")
        r.wire.next("perform", .lose)
        r.actions.answer(true)
        await r.ends()
        XCTAssertEqual(r.notes, ["\(Self.named("app", 13)): The helper gave no answer, so it is not known what was done. Look at the list again."])
        r.actions.tryAgain()
        XCTAssertTrue(r.actions.question == nil)
        XCTAssertEqual([r.wire.times("begin"), r.wire.times("perform")], [2, 1])
    }

    // MARK: background

    func testBackgroundOfOthers() async {
        let r = rig()
        r.fake.background = [17]
        XCTAssertEqual(item("Background", r, [16])?.state, .off)
        XCTAssertEqual(item("Background", r, [17])?.state, .on)
        XCTAssertEqual(item("Background", r, [16])?.title, "Background\u{2026}", "it asks")
        XCTAssertEqual(item("Background", r, [13])?.title, "Background")
        (item("Background", r, [13, 16, 17]) as? ProcessMenuItem)?.press()
        XCTAssertEqual(r.fake.sent, [], "one question for all")
        XCTAssertEqual(r.actions.question?.title, "Put 2 programs in the background?")
        XCTAssertEqual(r.actions.question?.verb, "Put in Background")
        XCTAssertEqual(r.actions.question?.names, ["app (13)"])
        XCTAssertEqual(r.actions.question?.othersNames, [Self.named("rootd", 16)], "the one that has it is left as it is")
        r.actions.answer(true)
        XCTAssertEqual(r.fake.sent, ["13 BACK on"])
        await r.ends()
        XCTAssertEqual(r.wire.sent.filter { $0.hasPrefix("begin") || $0.hasPrefix("add") }, ["begin background(true)", "add 7 16 1016 1"])
        XCTAssertEqual(r.looks, 1)
        r.fake.background = [13, 16, 17]
        r.actions.toggleBackground([r.id(17)])
        XCTAssertEqual(r.actions.question?.title, "Take \(Self.named("guestd", 17)) out of the background?")
        XCTAssertEqual(r.actions.question?.warning, "At full speed again.")
        r.actions.answer(true)
        await r.ends()
        XCTAssertEqual(r.wire.sent.last { $0.hasPrefix("begin") }, "begin background(false)")
        XCTAssertEqual(r.said.last, "Took 1 program out of the background")
        r.actions.toggleBackground([r.id(13)])
        XCTAssertTrue(r.actions.question == nil, "own ones ask nothing")
        XCTAssertEqual(r.fake.sent, ["13 BACK on", "13 BACK off"])
    }

    func testAStateThatMacOSDoesNotTell() {
        let r = rig()
        r.fake.unread = [16]
        let entry = item("Background", r, [16])
        XCTAssertEqual(entry?.isEnabled, false)
        XCTAssertEqual(entry?.toolTip, "Background is not possible: macOS does not tell whether it is in the background")
    }

    // MARK: who never starts a run

    func testRestartAndTheRulesStartNone() async throws {
        let r = rig([13: 10])
        r.fake.background = [13]
        r.fake.bundles[13] = URL(fileURLWithPath: "/Applications/App.app")
        r.ask(.restart, [13])
        r.actions.answer(true)
        await eventually("it waits") { r.clock.waits.count == 1 }
        r.fake.end(13)
        r.clock.go()
        await eventually("opened") { r.fake.opened == ["App.app"] }
        XCTAssertTrue(r.actions.question == nil)
        XCTAssertEqual(r.wire.sent, [])
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/ProsperApp/ProcessWindow")
        for file in ["ProcessBackgroundKeeper", "ProcessNoteMenu", "ProcessNoteList", "ProcessTryAgain"] {
            let text = try String(contentsOf: dir.appendingPathComponent(file + ".swift"), encoding: .utf8)
            XCTAssertFalse(text.contains(/ProcessOthersEnd|\bothers[?!]?\./.wordBoundaryKind(.simple)), file)
        }
    }
}
