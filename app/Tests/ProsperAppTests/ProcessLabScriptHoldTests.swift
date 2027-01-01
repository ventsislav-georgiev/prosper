import AppKit
@testable import ProcessMemoryCore
@testable import ProsperApp
import XCTest

/// #3597: what a script holds goes with its run. Over the made-up tool and person of ProcessLabScriptWriteTests.
@MainActor
final class ProcessLabScriptHoldTests: XCTestCase {
    private static let stays = "\nprint('there')\nwhile true do wait(1) end"

    private func rig(allowed: Bool = true) async -> ScriptWriteRig {
        let rig = ScriptWriteRig()
        rig.put((0..<64).map { UInt8($0) }, at: 0x1000)
        await rig.open(allowed: allowed)
        addTeardownBlock { @MainActor in rig.runner.stop() }
        return rig
    }
    /// Rows of int32 at these addresses, which the script sees too.
    private func rows(_ rig: ScriptWriteRig, _ places: [UInt64]) async -> [KeptID] {
        let ids = rig.kept.add(places.map { KeptTableRig.row("n\($0 - 0x1000)", $0, .int32) })
        await rig.serve()
        rig.world.kept = rig.kept.list
        return ids
    }
    /// What the tool holds by all that it was asked.
    private func held(_ rig: ScriptWriteRig) -> [UInt64: [UInt8]] {
        var all: [UInt32: MemoryHold] = [:]
        for ask in rig.lab.tool.asked {
            switch ask {
            case .hold(let rows): for row in rows { all[row.id] = row }
            case .letGo(let ids): for id in ids { all[id] = nil }
            case .takeBack: all = [:]
            default: break
            }
        }
        return Dictionary(all.values.map { ($0.address, $0.bytes) }) { first, _ in first }
    }
    private func isFree(_ rig: ScriptWriteRig, _ what: String = "", line: UInt = #line) {
        XCTAssertTrue(rig.hand.holds.isEmpty, what, line: line)
        XCTAssertEqual(held(rig), [:], what, line: line)
    }
    /// The script has done its first lines and goes on.
    private func begin(_ rig: ScriptWriteRig, _ text: String, _ first: [String] = ["true"], line: UInt = #line) async {
        rig.start(text + Self.stays)
        await rig.go("there", line: line) { rig.lines.last == "there" || !rig.runner.state.isActive }
        XCTAssertEqual(rig.lines, first + ["there"], line: line)
    }
    private func end(_ rig: ScriptWriteRig) async {
        await rig.go("the end") { !rig.runner.state.isActive }
        await rig.serve()
    }
    private func second(_ rig: ScriptWriteRig, more: [ProcessLabScriptCall] = []) -> ProcessLabScriptRunner { runner(rig.hand, rig.kept.list, rig.world.desk, more: more) }
    private func runner(_ hand: ProcessLabHand, _ list: KeptList, _ desk: ProcessLabScriptDesk, memory: [UInt64: [UInt8]] = [:], more: [ProcessLabScriptCall] = []) -> ProcessLabScriptRunner {
        let world = ScriptMadeWorld(desk), time = ScriptHandTime()
        (world.hand, world.program, world.kept, world.memory) = (hand, labID(7), list, memory)
        let runner = ProcessLabScriptRunner(calls: ProcessLabScriptCall.basic + ProcessLabScriptCall.writing(world) + more, world: world, limits: .init(round: .seconds(3_600)), places: ProcessLabScriptPlaces()) { time }
        addTeardownBlock { @MainActor in runner.stop() }
        return runner
    }

    // MARK: the calls

    func testEachCallHoldsAndLetsGo() async {
        let rig = await rig(), ids = await rows(rig, [0x1000, 0x1008])
        await begin(rig, "print(list.hold('n0', 7))\nprint(list.hold(2))\nprint(hold(0x1010, 1.5, 'double'))", ["true", "true", "true"])
        XCTAssertEqual(held(rig), [0x1000: [7, 0, 0, 0], 0x1008: [8, 9, 10, 11], 0x1010: [0, 0, 0, 0, 0, 0, 0xF8, 0x3F]])
        XCTAssertEqual(rig.number(0x1000), 7)
        XCTAssertEqual(ids.map { rig.hand.isHeld($0) }, [true, true])
        XCTAssertEqual(rig.count, 3, "each has its old bytes")
        rig.runner.stop()
        await end(rig)
        isFree(rig)

        await begin(rig, "print(list.hold(1, 7))\nprint(list.hold(1, 8))\nprint(hold(0x1010, 1))\nprint(hold(0x1010, 2))\nprint(list.letgo(1))\nprint(letgo(0x1010))", [String](repeating: "true", count: 6))
        isFree(rig, "let go by the script while it runs")
        XCTAssertEqual([rig.number(0x1000), rig.number(0x1010)], [8, 2])
        XCTAssertNil(rig.kept.problem)
    }

    func testWhatIsNotThereAndWhatIsWrong() async {
        let rig = await rig()
        _ = await rows(rig, [0x1000])
        let lines = await rig.play("print(list.hold(9, 1))\nprint(hold(0x5000, 1))\nprint(hold(-2, 1))\nprint(list.letgo(1))\nprint(letgo(0x1000))\nprint(list.letgo('x'))")
        XCTAssertEqual(lines.count, 6)
        XCTAssertTrue(lines.allSatisfy { $0.hasPrefix("nil\t") }, "\(lines)")
        XCTAssertEqual(lines.dropFirst(3).first, "nil\t" + ProcessLabScriptWords.holdsNothing)
        isFree(rig)
        for (call, why) in [("list.hold()", "the number or the name"), ("list.hold(1, 1.5)", "list.hold needs a whole number"), ("hold('x', 1)", "an address"), ("hold(0x1000)", "a whole number"), ("hold(0x1000, 1, 'word')", "a kind of number"),
                            ("hold(0x1000, 300, 'int8')", "a whole number from -128"), ("list.letgo()", "the number or the name"), ("letgo('x')", "an address")] {
            let lines = await rig.play("\n" + call)
            XCTAssertTrue(lines.first?.hasPrefix("2: ") == true && lines.first?.contains(why) == true, "\(call): \(lines)")
        }
        XCTAssertTrue(rig.changes.isEmpty)
    }

    /// A look at whether a value is there must not change it: read as a text, a number becomes a text in the language itself.
    func testANumberIsStillANumberAfterTheLookWhetherItIsThere() async {
        let probe = ProcessLabScriptCall.call("probe", "", "") { given, _ in
            let isMissing = given.isMissing(1)
            let kind = switch try? given.value(1) {
            case .whole?: "whole"
            case .decimal?: "decimal"
            case .text?: "text"
            case nil: "none"
            }
            return [.flag(isMissing), .text(kind)]
        }
        let rig = await rig(), runner = second(rig, more: [probe])
        XCTAssertNil(runner.start("print(probe(7))\nprint(probe(1.5))\nprint(probe())\nprint(probe(nil))\nprint(probe(false))\nprint(probe(print))", name: "Probe"))
        await rig.go("the end") { !runner.state.isActive }
        XCTAssertEqual(Array(runner.output.lines), ["false\twhole", "false\tdecimal", "true\tnone", "true\tnone", "false\tnone", "false\tnone"])
    }

    func testListHoldTakesItsValueOrTheOneOfNowAndNothingElse() async {
        let rig = await rig()
        _ = rig.kept.add([KeptTableRig.row("whole", 0x1000, .int32), KeptTableRig.row("decimal", 0x1010, .float)])
        await rig.serve()
        rig.world.kept = rig.kept.list
        for (call, bytes) in [("list.hold(1, 7)", [0x1000: [7, 0, 0, 0]]), ("list.hold(2, 7)", [0x1010: [0, 0, 0xE0, 0x40]]), ("list.hold(2, 1.5)", [0x1010: [0, 0, 0xC0, 0x3F]]),
                              ("list.hold(1)", [0x1000: [7, 0, 0, 0]]), ("list.hold(1, nil)", [0x1000: [7, 0, 0, 0]])] as [(String, [UInt64: [UInt8]])] {
            await begin(rig, "print(\(call))")
            XCTAssertEqual(held(rig), bytes, call)
            rig.runner.stop()
            await end(rig)
            isFree(rig, call)
        }
        let writes = rig.changes.count
        for value in ["{}", "false", "true", "print"] {
            let lines = await rig.play("\nlist.hold(1, \(value))")
            XCTAssertEqual(lines, ["2: list.hold needs a number or a text as its second value."], value)
        }
        XCTAssertEqual(rig.changes.count, writes)
    }

    func testOneYesIsForWritingAndHoldingAndANoHoldsNothing() async {
        let rig = await rig()
        var lines = await rig.play("print(write(0x1000, 1))\nprint(hold(0x1008, 1))")
        XCTAssertEqual(lines, ["true", "true"])
        XCTAssertEqual(rig.person.asked.count, 1)
        let question = rig.person.asked.first
        XCTAssertTrue(question?.title.contains("change and hold") == true && question?.body.contains("change and hold any value") == true)
        rig.person.says = .no
        let writes = rig.changes.count
        lines = await rig.play("print(hold(0x1008, 2))")
        XCTAssertEqual(lines, ["nil\t" + ProcessLabScriptWords.saidNo])
        XCTAssertEqual(rig.changes.count, writes)
        isFree(rig)
    }

    // MARK: the ends

    /// At once: the thread has not heard of it, and neither a job nor a question is waited for.
    func testStopLetsGoAtOnce() async {
        let rig = await rig(), ids = await rows(rig, [0x1000, 0x1020])
        await begin(rig, "print(list.hold(1, 7))\nprint(hold(0x1010, 1))", ["true", "true"])
        rig.holdWaits = true
        rig.kept.hold([ids[1]], .still)
        await rig.go("a job that waits") { rig.isHoldOpen }
        rig.runner.stop()
        XCTAssertFalse(rig.hand.holds.values.contains { $0.run != nil }, "in the same moment")
        await rig.lab.settle()
        XCTAssertEqual(held(rig), [0x1020: [0x20, 0x21, 0x22, 0x23]], "the tool was asked while the job still waits")
        rig.holdWaits = false
        await end(rig)
        XCTAssertEqual(held(rig), [0x1020: [0x20, 0x21, 0x22, 0x23]], "the person goes on holding")
    }

    func testStopWhileAHoldIsOnItsWay() async {
        let rig = await rig()
        rig.holdWaits = true
        rig.start("hold(0x1000, 7)\nprint('not here')")
        await rig.go("it is asked for") { rig.isHoldOpen }
        XCTAssertEqual(held(rig).count, 1)
        rig.runner.stop()
        await rig.lab.settle()
        isFree(rig, "before its answer")
        rig.holdWaits = false
        await end(rig)
        isFree(rig, "after it")
        XCTAssertEqual(rig.lines, [])
        XCTAssertEqual(rig.number(0x1000), 0x0302_0100, "a call that did not end is put back")
        XCTAssertEqual(rig.count, 0)
    }

    func testAHoldEndsWithEachEnd() async {
        for (name, text) in [("done", ""), ("error", "\nnope()"), ("steps", "\nwhile true do end")] {
            let rig = await rig()
            await rig.play("print(hold(0x1000, 7))" + text)
            XCTAssertEqual(rig.lines, ["true"], name)
            XCTAssertEqual(rig.lab.tool.asked.filter { if case .hold = $0 { true } else { false } }.count, 1, name)
            isFree(rig, name)
            XCTAssertEqual(rig.number(0x1000), 7, name)
        }
        for name in ["window", "program", "take back"] {
            let rig = await rig()
            await begin(rig, "print(hold(0x1000, 7))")
            switch name {
            case "window": rig.runner.stop()
            case "program": rig.runner.programEnded()
            default:
                let words = await rig.takeBack()
                XCTAssertEqual(words, "1 value put back.")
                XCTAssertEqual(rig.number(0x1000), 0x0302_0100)
            }
            await end(rig)
            isFree(rig, name)
        }
    }

    /// First let go, then put back: else the tool writes the held value over the old one.
    func testTakingBackLetsGoBeforeItWrites() async {
        let rig = await rig()
        await begin(rig, "print(hold(0x1000, 7))")
        let from = rig.lab.tool.asked.count
        _ = await rig.takeBack()
        let after = Array(rig.lab.tool.asked.dropFirst(from))
        let goes = after.firstIndex { if case .letGo = $0 { true } else { false } }, writes = after.firstIndex { if case .change = $0 { true } else { false } }
        XCTAssertNotNil(goes)
        XCTAssertLessThan(goes ?? .max, writes ?? -1)
        await end(rig)
        isFree(rig)
    }

    func testAYesThatIsTakenBackEndsAllThatIsHeldAndIsNotAskedForAgain() async {
        let rig = await rig()
        rig.start("print(hold(0x1000, 7))\nprint('there')\nlocal why\nrepeat wait(1); _, why = hold(0x1008, 1) until why\nprint(why)")
        await rig.go("there") { rig.lines.last == "there" }
        rig.session.pressChanging()
        await end(rig)
        // Between the write and the hold its sentence says more.
        XCTAssertTrue(rig.lines.last?.hasPrefix(ProcessLabScriptWords.mayNotChange) == true, rig.lines.last ?? "nothing")
        XCTAssertEqual(rig.programAsked, 1)
        isFree(rig)
    }

    /// As the window of the lab does it. The tool is ended in the same moment, and nothing of it writes after that.
    func testAHoldEndsWithTheLabAndWithProsper() async throws {
        _ = ThemeStore.shared
        for way in ["close", "quit"] {
            let rig = ScriptWriteRig(), runner = rig.runner, center = NotificationCenter()
            rig.put((0..<64).map { UInt8($0) }, at: 0x1000)
            let scripts = ProcessLabScripts(folder: ProcessLabScriptsFolder(url: tempDir().appendingPathComponent("Scripts")), calls: runner.calls, makeRunner: { _ in runner }, later: { _, _ in {} }, copyText: { _ in })
            let model = ProcessLabModel(session: rig.session, picker: LabRig([]).picker, kept: KeptTableModel(locale: Locale(identifier: "en_US")), icons: ProcessIcons(fetch: { _, _ in nil }), libraries: { _, _ in nil })
            rig.world.hand = model.hand
            let lab = ProcessLabWindow { model }
            (lab.present, lab.rememberFrame, lab.isCovered, lab.quitting) = ({ _ in }, { _ in }, { _ in false }, center)
            lab.makeScripts = { model in
                let made = ProcessLabScriptsWindow(scripts, model.session)
                (made.present, made.rememberFrame, made.isCovered, made.isKey) = ({ _ in }, { _ in }, { _ in false }, { _ in true })
                return made
            }
            lab.show()
            addTeardownBlock { @MainActor in lab.close() }
            await rig.open()
            model.run(.scripts)
            scripts.add()
            try XCTUnwrap(scripts.chosen).text.put("print(hold(0x1000, 7))" + Self.stays)
            scripts.run()
            await rig.go("there") { rig.lines.last == "there" || !runner.state.isActive }
            XCTAssertEqual(rig.lines, ["true", "there"], way)
            XCTAssertEqual(model.hand.holds.count, 1, way)
            XCTAssertFalse(rig.lab.tool.said.contains("stop"), way)
            let tool = rig.lab.tool, asked = tool.asked.count
            if way == "close" { lab.close() } else { center.post(name: NSApplication.willTerminateNotification, object: nil) }
            XCTAssertTrue(model.hand.holds.isEmpty, "\(way): in the same moment")
            XCTAssertTrue(tool.said.contains("stop"), "\(way): and its tool")
            await rig.go("the end") { !runner.state.isActive }
            await rig.lab.settle()
            XCTAssertFalse(tool.asked.dropFirst(asked).contains { if case .hold = $0 { true } else { false } }, "\(way): not held again")
            XCTAssertTrue(model.hand.holds.isEmpty, way)
        }
    }

    /// Its pointers lead elsewhere while a script holds it: it goes on there, as the script's; with a Stop in between it does not.
    func testARowWhosePointersLeadElsewhereGoesOnOnlyWithItsRun() async {
        for goesOn in [true, false] {
            let s = LabFollowRig(), id = s.row(), desk = ProcessLabScriptDesk()
            await s.open()
            desk.asker = ScriptWriteRig.Person()
            let runner = self.runner(s.hand, s.kept.list, desk, memory: s.rig.memory)
            addTeardownBlock { @MainActor in s.kept.setTarget(nil) }
            XCTAssertNil(runner.start("print(list.hold(1, 7))" + Self.stays, name: "Coins"))
            await s.until("there") { runner.output.lines.last == "there" || !runner.state.isActive }
            XCTAssertEqual(Array(runner.output.lines), ["true", "there"])
            XCTAssertEqual(s.order, ["hold 2010"])
            s.lead(to: 0x3000)
            s.clock.tick()
            await s.until("let go at the old place") { s.order.last == "let go" }
            if goesOn { await s.until("held at the new one") { s.hand.holds[id]?.isOnItsWay == false } } else { runner.stop() }
            await s.rig.serve()
            XCTAssertEqual(s.order.filter { $0 != "let go" }, goesOn ? ["hold 2010", "hold 3010"] : ["hold 2010"])
            XCTAssertEqual(s.rig.held.values.map(\.bytes), goesOn ? [[7, 0, 0, 0]] : [])
            XCTAssertEqual(s.hand.holds[id]?.run === runner.way, goesOn)
            runner.stop()
            await s.until("the end") { !runner.state.isActive }
            await s.rig.serve()
            XCTAssertTrue(s.hand.holds.isEmpty && s.rig.held.isEmpty)
            s.kept.setTarget(nil)
        }
    }

    /// A row with a pointer that this script holds with 7 at 2010, and 70 lies at 3010.
    private func led() async -> (s: LabFollowRig, id: KeptID, runner: ProcessLabScriptRunner) {
        let s = LabFollowRig(), id = s.row(), desk = ProcessLabScriptDesk()
        await s.open()
        desk.asker = ScriptWriteRig.Person()
        let runner = self.runner(s.hand, s.kept.list, desk, memory: s.rig.memory)
        addTeardownBlock { @MainActor in s.kept.setTarget(nil) }
        XCTAssertNil(runner.start("print(list.hold(1, 7))" + Self.stays, name: "Coins"))
        await s.until("there") { runner.output.lines.last == "there" || !runner.state.isActive }
        XCTAssertEqual(Array(runner.output.lines), ["true", "there"])
        XCTAssertEqual(s.rig.memory[0x2010], LabSessionRig.bytes(7))
        return (s, id, runner)
    }
    private func takeBack(_ s: LabFollowRig, _ runner: ProcessLabScriptRunner) async {
        var words: String?
        runner.takeBack { words = $0 ?? "" }
        await s.until("taken back") { words != nil }
        await s.rig.serve()
    }

    /// #3625: at the new place it is written as at the first one, so both have their way back.
    func testAHeldRowThatMovesWithItsPointersIsTakenBackAtBothPlaces() async {
        let (s, id, runner) = await led()
        s.lead(to: 0x3000)
        s.clock.tick()
        await s.until("held at the new one") { s.hand.holds[id].map { $0.address == 0x3010 && !$0.isOnItsWay } == true }
        await s.rig.serve()
        XCTAssertEqual(s.rig.memory[0x3010], LabSessionRig.bytes(7))
        XCTAssertEqual(runner.way?.count, 2, "its line counts both")
        XCTAssertEqual(s.rig.held.values.map(\.address), [0x3010])
        await takeBack(s, runner)
        XCTAssertEqual(s.rig.memory[0x2010], LabSessionRig.bytes(5))
        XCTAssertEqual(s.rig.memory[0x3010], LabSessionRig.bytes(70))
        XCTAssertTrue(s.hand.holds.isEmpty && s.rig.held.isEmpty)
        XCTAssertEqual(runner.way?.count, 0)
    }

    /// #3625: what could not be taken back is not written, and the row says that it is not held any more.
    func testAHeldRowDoesNotMovePastTheLimitOfItsRun() async throws {
        let (s, id, runner) = await led(), way = try XCTUnwrap(runner.way)
        for number in 1..<ProcessLabScriptOld.mostPlaces { way.wrote(0x10_0000 + UInt64(number), [0], [1], .number(.uint8), .none) }
        XCTAssertEqual(way.count, ProcessLabScriptOld.mostPlaces)
        s.lead(to: 0x3000)
        s.clock.tick()
        await s.until("it is lost") { s.hand.lost[id] != nil }
        await s.rig.serve()
        XCTAssertEqual(s.hand.lost[id], .notWrittenThere)
        XCTAssertEqual(s.rig.memory[0x3010], LabSessionRig.bytes(70))
        XCTAssertEqual(way.count, ProcessLabScriptOld.mostPlaces)
        XCTAssertTrue(s.hand.holds.isEmpty && s.rig.held.isEmpty)
        XCTAssertTrue(s.kept.holdContent(id)?.hint.contains(KeptWords.miss(.notWrittenThere)) == true)
    }

    /// #3625: Stop while it is being written at the new place: the old bytes lie there again, and nothing holds.
    func testStopWhileAHeldRowMovesLeavesNothingAtTheNewPlace() async {
        let (s, id, runner) = await led()
        s.lead(to: 0x3000)
        s.clock.tick()
        await s.until("it is about to be written") { if case .change(let list)? = s.rig.lab.tool.open.first?.ask { list.first?.address == 0x3010 } else { false } }
        runner.stop()
        await s.until("the end") { !runner.state.isActive }
        await s.rig.serve()
        XCTAssertEqual(s.rig.memory[0x3010], LabSessionRig.bytes(70))
        XCTAssertEqual(s.rig.memory[0x2010], LabSessionRig.bytes(7), "what it did before stays until it is taken back")
        XCTAssertTrue(s.hand.holds.isEmpty && s.rig.held.isEmpty)
        XCTAssertNil(s.hand.lost[id], "it ended, and was not lost")
        XCTAssertEqual(runner.way?.count, 1)
        await takeBack(s, runner)
        XCTAssertEqual(s.rig.memory[0x2010], LabSessionRig.bytes(5))
        XCTAssertEqual(s.rig.memory[0x3010], LabSessionRig.bytes(70))
    }

    /// #3625: by the hand of the person: held there with what lies there, which goes into the way back before the tool writes over it.
    func testAHeldRowThatThePersonMovesHasItsWayBackThere() async {
        let rig = await rig(), ids = await rows(rig, [0x1000])
        await begin(rig, "print(list.hold(1, 7))")
        XCTAssertTrue(rig.hand.rowsMove { rig.kept.setPlace([ids[0]], .address(0x1020), path: nil) })
        await rig.serve()
        XCTAssertEqual(held(rig), [0x1020: [0x20, 0x21, 0x22, 0x23]])
        XCTAssertEqual(rig.count, 2)
        _ = await rig.takeBack()
        XCTAssertEqual(rig.there(0x1000, 4), [0, 1, 2, 3])
        XCTAssertEqual(rig.there(0x1020, 4), [0x20, 0x21, 0x22, 0x23])
        isFree(rig)
    }

    // MARK: held anew

    /// A typed value and a row that moves let go for a moment; `goesOn`: the run does, as the control.
    func testARunThatIsOverHoldsNothingAgain() async {
        for goesOn in [true, false] {
            let rig = await rig(), ids = await rows(rig, [0x1000])
            await begin(rig, "print(list.hold(1, 7))")
            let writes = rig.changes.count
            rig.before = { if $0 == writes + 1, !goesOn { rig.runner.stop() } }
            rig.kept.change([ids[0]], to: "9")
            await rig.serve()
            XCTAssertEqual(rig.number(0x1000), 9)
            XCTAssertEqual(held(rig), goesOn ? [0x1000: [9, 0, 0, 0]] : [:], "typed")
            XCTAssertEqual(rig.hand.holds[ids[0]]?.run === rig.runner.way, goesOn)
        }
        for goesOn in [true, false] {
            let rig = await rig(), ids = await rows(rig, [0x1000])
            await begin(rig, "print(list.hold(1, 7))")
            XCTAssertTrue(rig.hand.rowsMove { rig.kept.setPlace([ids[0]], .address(0x1020), path: nil) })
            if !goesOn { rig.runner.stop() }
            await rig.serve()
            XCTAssertEqual(held(rig), goesOn ? [0x1020: [0x20, 0x21, 0x22, 0x23]] : [:], "moved")
        }
    }

    // MARK: whose

    func testWhatThePersonHoldsIsNotHeldOrLetGoByAScript() async {
        let rig = await rig(), ids = await rows(rig, [0x1004])
        rig.kept.hold([ids[0]], .still)
        await rig.serve()
        let lines = await rig.play("print(list.hold(1, 9))\nprint(hold(0x1004, 9))\nprint(hold(0x1006, 9))\nprint(hold(0x1001, 9))\nprint(list.letgo(1))\nprint(letgo(0x1004))\nprint(hold(0x1008, 9))")
        XCTAssertEqual(lines.map { $0.hasPrefix("nil\t") }, [true, true, true, true, true, true, false], "\(lines)")
        XCTAssertEqual(lines.first, "nil\t" + ProcessLabScriptWords.held(0x1004))
        XCTAssertEqual(held(rig), [0x1004: [4, 5, 6, 7]], "its own went with its end")
        XCTAssertEqual(rig.number(0x1004), 0x0706_0504)
        XCTAssertNil(rig.hand.holds[ids[0]]?.run)
    }

    func testWhatThePersonLetGoIsNotHeldAgainInThisRun() async {
        let rig = await rig(), ids = await rows(rig, [0x1000, 0x1010])
        rig.start("print(list.hold(1, 7))\nprint('there')\nlocal fine, why\nrepeat wait(1); fine, why = list.hold(1, 7) until not fine\nprint(why)\nprint(hold(0x1002, 1))\nprint(list.hold(2, 1))")
        await rig.go("there") { rig.lines.last == "there" }
        // Its own new hold stands for a moment in between: until the press is done.
        while rig.runner.state.isActive, rig.lines.count < 3 {
            if rig.hand.isHeld(ids[0]) == true { rig.kept.switchHold([ids[0]]) }
            await rig.serve()
        }
        await end(rig)
        XCTAssertEqual(Array(rig.lines.dropFirst(2)), [ProcessLabScriptWords.personLetGo(0x1000), "nil\t" + ProcessLabScriptWords.personLetGo(0x1002), "true"])
        let lines = await rig.play("print(list.hold(1, 7))")
        XCTAssertEqual(lines, ["true"], "the next run may")
    }

    func testThePersonMayAlwaysHoldAndWriteThere() async {
        let rig = await rig(), ids = await rows(rig, [0x1002, 0x1012])
        await begin(rig, "print(hold(0x1000, 7))\nprint(hold(0x1010, 7))\nprint(hold(0x1020, 7))", ["true", "true", "true"])
        rig.kept.hold([ids[0]], .still)
        await rig.serve()
        XCTAssertEqual(Set(held(rig).keys), [0x1002, 0x1010, 0x1020])
        XCTAssertNil(rig.hand.holds[ids[0]]?.run)
        rig.kept.change([ids[1]], to: "5")
        await rig.serve()
        XCTAssertEqual(rig.number(0x1012), 5)
        XCTAssertEqual(Set(held(rig).keys), [0x1002, 0x1020])
        rig.runner.stop()
        await end(rig)
        XCTAssertEqual(Set(held(rig).keys), [0x1002])
    }

    func testTwoScriptsLeaveEachOtherAlone() async {
        let rig = await rig(), other = second(rig)
        await begin(rig, "print(hold(0x1000, 7))")
        XCTAssertNil(other.start("print(hold(0x1000, 1))\nprint(hold(0x1002, 1))\nprint(write(0x1003, 1))\nprint(letgo(0x1000))\nprint(hold(0x1008, 1))", name: "Silver"))
        await rig.go("the second ends") { !other.state.isActive }
        await rig.serve()
        let lines = Array(other.output.lines)
        XCTAssertEqual(lines, ["nil\t" + ProcessLabScriptWords.heldByOther(0x1000), "nil\t" + ProcessLabScriptWords.heldByOther(0x1002), "nil\t" + ProcessLabScriptWords.heldByOther(0x1003), "nil\t" + ProcessLabScriptWords.holdsNothing, "true"])
        XCTAssertEqual(held(rig), [0x1000: [7, 0, 0, 0]], "the end of one is not the end of the other")
        rig.runner.stop()
        await end(rig)
        isFree(rig)
    }

    func testOneMoreThanTheToolTakesIsRefusedAndNotWritten() async {
        let rig = await rig()
        rig.put([UInt8](repeating: 9, count: 1_000), at: 0x2000)
        let lines = await rig.play("for i = 1, 100 do assert(hold(0x2000 + 4 * i, i)) end\nprint(hold(0x2000, 1))\nprint(hold(0x2004, 2))")
        XCTAssertEqual(lines, ["nil\t" + (MemoryNo.tooManyHolds.words ?? ""), "true"])
        XCTAssertEqual(rig.number(0x2000), 0x0909_0909)
        isFree(rig)
    }

    func testTheListShowsWhoseValueItIs() async {
        let rig = await rig(), ids = await rows(rig, [0x1000])
        await begin(rig, "print(list.hold(1, 7))")
        var shown = rig.kept.holdContent(ids[0])
        XCTAssertEqual(shown?.way, .still)
        XCTAssertTrue(shown?.hint.contains("Held by the script \u{201C}Coins\u{201D}") == true && shown?.hint.contains("Lets go") == true, shown?.hint ?? "nothing")
        rig.kept.switchHold([ids[0]])
        await rig.serve()
        isFree(rig, "a click of the person")
        shown = rig.kept.holdContent(ids[0])
        XCTAssertNil(shown?.way)
        XCTAssertFalse(shown?.hint.contains("Coins") == true)
    }

    func testAHoldFromBeforeTheFirstLookIsWatchedFromThenOn() async {
        let rig = await rig()
        func library(_ build: UInt8) -> ProcessLabGround { .library(.build(UUID(uuid: (build, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))), start: 0x1000) }
        let one = library(1), two = library(2)
        rig.session.groundOf = { _ in { _ in .unknown } }
        await begin(rig, "print(hold(0x1000, 7))")
        rig.session.groundOf = { _ in { _ in one } }
        rig.hand.lookAtGround()
        await rig.serve()
        XCTAssertEqual(held(rig).count, 1)
        rig.session.groundOf = { _ in { _ in two } }
        rig.hand.lookAtGround()
        await rig.serve()
        isFree(rig, "another library")
        XCTAssertNil(rig.kept.problem, "the line of the list is not a script's")
    }

    // MARK: the way back (N1, N2)

    func testWhatIsBackByAnotherWayIsNotCountedAndOtherBytesAre() {
        var old = ProcessLabScriptOld()
        old.wrote(0x1000, [1, 2, 3, 4], [9, 9, 9, 9], .number(.int32), .none)
        func back(_ before: [UInt8]) -> ProcessLabBack {
            var one = ProcessLabScriptOld()
            one.wrote(0x1000, before, [5, 5, 5, 5], .number(.int32), .none)
            return one.backs[0]
        }
        old.areBack([back([7, 7, 7, 7])])
        XCTAssertEqual([old.count, old.bytes], [1, 4], "these are not the bytes from before the script")
        old.areBack([back([1, 2, 7, 7])])
        XCTAssertEqual([old.count, old.bytes], [1, 2])
        old.areBack([back([1, 2, 3, 4])])
        XCTAssertEqual([old.count, old.bytes], [0, 0])
    }

    /// The button of the window, over what the program wrote since: the script's line has nothing left either.
    func testWhatTheChangesWindowPutsBackAnywayLeavesTheLineOfTheScript() async throws {
        let rig = await rig()
        await rig.play("write(0x1000, 1)\nwrite(0x1008, 1)")
        rig.put([9, 9, 9, 9], at: 0x1000)
        let list = ProcessLabChangesList(rig.session, rig.hand, clock: ProcessLabClock(every: { _, _ in NSObject() }, once: { _, _ in NSObject() }), place: { "\($0)" }, name: { _ in nil })
        list.isVisible = true
        defer { list.close() }
        await rig.serve()
        list.chosen = Set(list.rows.map(\.id))
        list.putBack()
        await rig.serve()
        XCTAssertEqual(list.left.map(\.address), [0x1000])
        XCTAssertEqual(rig.session.changes.acts.first?.script?.count, 1, "the other one is back")
        XCTAssertEqual(rig.number(0x1000), 0x0909_0909)
        list.putBackAnyway()
        await rig.serve()
        XCTAssertEqual(rig.number(0x1000), 0x0302_0100)
        XCTAssertEqual(list.left.count, 0)
        XCTAssertEqual(rig.session.changes.acts.compactMap { $0.script?.count }, [0])
        let words = await rig.takeBack()
        XCTAssertNotEqual(words, "1 value put back.")
        XCTAssertEqual(rig.number(0x1000), 0x0302_0100)
    }

    /// N3: with 2,000 libraries each write has one short question, and the list itself is read once.
    func testTheListOfLibrariesIsReadOnceForManyWrites() async throws {
        final class Times: @unchecked Sendable {
            private let lock = NSLock()
            private var all = 0
            var count: Int { lock.withLock { all } }
            func add() { lock.withLock { all += 1 } }
        }
        let libraries = NamesRig((0..<2_000).map { .init(path: "/usr/lib/made\($0).dylib", slide: UInt64($0) << 32, isMain: $0 == 0) })
        let names = libraries.names(), lists = Times(), asked = Times(), header = ImageMaker.base + UInt64(1_999) << 32, place = ImageMaker.data + UInt64(1_999) << 32 + 8
        libraries.onList = { lists.add() }
        let rig = await rig()
        rig.put([0, 0, 0, 0], at: place)
        /// Of the main thread alone, for one write, with the work of the made-up tool in it.
        func cost() async -> Double {
            let from = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            let lines = await rig.play("for i = 1, 300 do assert(write(\(place), i)) end")
            XCTAssertEqual(lines, [])
            return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - from) / 300 / 1_000_000
        }
        _ = await cost()
        let without = await cost()
        rig.session.groundOf = { _ in
            asked.add()
            return await ProcessLabGround.live(names)
        }
        await rig.play("write(\(place), 0)")
        XCTAssertEqual(names.modules?.all.count, 2_000)
        XCTAssertEqual([asked.count, lists.count], [1, 1])
        let with = await cost()
        // The look alone: what a write costs more, without the noise of the rest.
        let from = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        for _ in 0..<1_000 { _ = await ProcessLabGround.live(names)(place) }
        let look = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - from) / 1_000 / 1_000_000
        print("N3 of the main thread: a write \(without) ms without the list, \(with) ms with 2,000 libraries; the look alone \(look) ms")
        XCTAssertLessThanOrEqual(asked.count, 301)
        XCTAssertEqual(lists.count, 1, "no write reads the list anew")
        guard case .library(_, start: header)? = rig.runner.way?.old.backs.first?.ground else { return XCTFail("not the library that lies there") }
    }

    func testAWholeWayBackTakesLessThanFortyMegabytes() throws {
        func used() -> Int {
            var all = malloc_statistics_t()
            malloc_zone_statistics(nil, &all)
            return Int(all.size_in_use)
        }
        let size = 1 << 16, length = try XCTUnwrap(KeptLength(size)), bytes = [UInt8](repeating: 1, count: size), before = used()
        var old = ProcessLabScriptOld()
        for n in 0..<64 {
            old.begin()
            old.wrote(0x10_0000 + UInt64(n * size), bytes, bytes, .bytes(length), .none)
        }
        let taken = used() - before
        print("N2 a way back of \(old.bytes) bytes takes \(taken)")
        XCTAssertEqual(old.bytes, 4 << 20)
        XCTAssertLessThan(taken, 40 << 20)
        XCTAssertEqual(old.backs.count, 64)
    }
}
