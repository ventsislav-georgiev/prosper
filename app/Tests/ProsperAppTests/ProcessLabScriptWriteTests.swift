import AppKit
@testable import ProcessMemoryCore
@testable import ProsperApp
import XCTest

/// #3592: a script that writes, over the made-up tool with memory byte by byte, and a made-up person.
@MainActor
final class ScriptWriteRig {
    @MainActor final class Person: ProcessLabScriptAsker {
        /// nil: the row answers by hand.
        var says: ProcessLabScriptReply? = .yes, why: String?
        private(set) var asked: [ProcessLabScriptQuestion] = [], answers: [(ProcessLabScriptReply) -> Void] = []
        func show(_ question: ProcessLabScriptQuestion, _ answer: @escaping (ProcessLabScriptReply) -> Void) -> String? {
            if let why { return why }
            asked.append(question)
            if let says { answer(says) } else { answers.append(answer) }
            return nil
        }
        func takeAway() {}
    }

    let lab = LabSessionRig(), kept = KeptTableModel(locale: Locale(identifier: "en_US")), hand: ProcessLabHand, undo = UndoManager()
    let world = ScriptMadeWorld(), person = Person(), runner: ProcessLabScriptRunner
    var bytes: [UInt64: UInt8] = [:], obstacles: Set<UInt64> = []
    private(set) var changes: [[MemoryChange]] = [], reads = 0, programAsked = 0
    /// What the person says to the question of the program; nil: nothing yet.
    var programSays: MemoryMayChange? = .yes
    /// Before the tool does its n-th change, and after it.
    var before: (Int) -> Void = { _ in }, after: (Int) -> Void = { _ in }
    /// The tool takes none of its n-th change.
    var refuses: (Int) -> MemoryNo? = { _ in nil }
    /// A hold gets no answer until the row gives it.
    var holdWaits = false
    var isHoldOpen: Bool { if case .hold? = lab.tool.open.first?.ask { true } else { false } }
    private var ask: MemoryAsk? { holdWaits && isHoldOpen ? nil : lab.tool.open.first?.ask }

    init() {
        let time = ScriptHandTime()
        hand = ProcessLabHand(lab.session, kept)
        kept.hand = hand
        // Without it the list takes no press that changes or holds.
        kept.onChoose = { [hand] in hand.change($0, to: $1.value) }
        kept.undoManager = { [undo] in undo }
        // The one that the made-up session opens.
        world.program = labID(7)
        world.desk.asker = person
        world.hand = hand
        runner = ProcessLabScriptRunner(calls: ProcessLabScriptCall.basic + ProcessLabScriptCall.reading(world) + ProcessLabScriptCall.writing(world), world: world,
                                        limits: .init(round: .seconds(3_600)), places: ProcessLabScriptPlaces()) { time }
    }

    var session: ProcessLabSession { lab.session }
    var lines: [String] { Array(runner.output.lines) }
    var count: Int { runner.way?.count ?? 0 }

    func open(allowed: Bool = true) async {
        await lab.open()
        if allowed {
            session.pressChanging()
            await serve()
        }
    }
    func put(_ new: [UInt8], at address: UInt64) { for (n, byte) in new.enumerated() { bytes[address + UInt64(n)] = byte } }
    func there(_ address: UInt64, _ count: Int) -> [UInt8] { (0..<count).map { bytes[address + UInt64($0)] ?? 0xEE } }
    func number(_ address: UInt64) -> Int32 { there(address, 4).withUnsafeBytes { $0.loadUnaligned(as: Int32.self) } }
    private func read(_ address: UInt64, _ count: Int) -> [UInt8]? {
        let all = (0..<count).compactMap { bytes[address + UInt64($0)] }
        return all.count == count ? all : nil
    }

    /// Answers all that is asked until nothing is.
    func serve() async {
        var idle = 0
        while idle < 4 {
            await lab.settle()
            guard let ask else { idle += 1; continue }
            idle = 0
            await answer(ask)
        }
        end()
    }
    private func end() { if undo.groupingLevel > 0 { RunLoop.main.run(mode: .default, before: Date()) } }
    private func answer(_ ask: MemoryAsk) async {
        switch ask {
        case .values(let spots):
            reads += 1
            await lab.answer(.success(.values(spots.map { read($0.address, $0.count) })))
        case .change(let list):
            changes.append(list)
            before(changes.count)
            if let no = refuses(changes.count) { return await lab.answer(.failure(no)) }
            let all: [MemoryChanged] = list.map { change in
                guard !obstacles.contains(change.address), let now = read(change.address, change.new.count) else { return .notWritable(.nothingThere) }
                guard now == change.expected else { return .otherBytes(now) }
                put(change.new, at: change.address)
                return .written(old: now)
            }
            after(changes.count)
            await lab.answer(.success(.changed(all)))
        case .askToChange:
            programAsked += 1
            await lab.answer(.success(.asking))
            if let programSays { await lab.say(.mayChange(programSays)) }
        case .takeBack: await lab.answer(.success(.takenBack))
        case .hold(let rows): await lab.answer(.success(.holding(rows.count)))
        case .letGo: await lab.answer(.success(.holding(0)))
        default: await lab.answer(.failure(.unreadable))
        }
    }

    func start(_ text: String, file: StaticString = #filePath, line: UInt = #line) { XCTAssertNil(runner.start(text, name: "Coins"), file: file, line: line) }
    /// Serves until `isThere`.
    func go(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ isThere: () -> Bool) async {
        let end = ContinuousClock.now + .seconds(60)
        while !isThere() {
            guard ContinuousClock.now < end else { return XCTFail("never: \(what)", file: file, line: line) }
            if let ask { await answer(ask) } else { try? await Task.sleep(for: .milliseconds(1)) }
        }
    }
    /// What it printed, and its fault last.
    @discardableResult
    func play(_ text: String, file: StaticString = #filePath, line: UInt = #line) async -> [String] {
        start(text, file: file, line: line)
        await go("the end", file: file, line: line) { !self.runner.state.isActive }
        await serve()
        guard case .failed(let fault) = runner.state else { return lines }
        return lines + ["\(fault.line.map { "\($0)" } ?? "-"): \(fault.sentence)"]
    }
    func takeBack() async -> String? {
        var words: String?
        runner.takeBack { words = $0 }
        await serve()
        return words
    }
}

@MainActor
final class ProcessLabScriptWriteTests: XCTestCase {
    private func rig(allowed: Bool = true) async -> ScriptWriteRig {
        let rig = ScriptWriteRig()
        rig.put((0..<64).map { UInt8($0) }, at: 0x1000)
        await rig.open(allowed: allowed)
        addTeardownBlock { @MainActor in rig.runner.stop() }
        return rig
    }
    private static func library(_ build: UInt8) -> ProcessLabGround { .library(.build(UUID(uuid: (build, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))), start: 0x1000) }
    private static func bytes(_ number: Int32) -> [UInt8] { withUnsafeBytes(of: number) { Array($0) } }

    // MARK: the calls

    func testEachKindOfNumberIsWrittenWithAllItsDigits() async {
        let rig = await rig()
        let cases: [(String, [UInt8])] = [
            ("-128, 'int8'", [0x80]), ("255, 'uint8'", [0xFF]), ("-2, 'int16'", [0xFE, 0xFF]), ("65535, 'uint16'", [0xFF, 0xFF]), ("-2", [0xFE, 0xFF, 0xFF, 0xFF]),
            ("4294967295, 'uint32'", [0xFF, 0xFF, 0xFF, 0xFF]), ("9007199254740993, 'int64'", [1, 0, 0, 0, 0, 0, 0x20, 0]), ("-1, 'uint64'", [UInt8](repeating: 0xFF, count: 8)),
            ("1.5, 'float'", [0, 0, 0xC0, 0x3F]), ("2, 'double'", [0, 0, 0, 0, 0, 0, 0, 0x40]), ("3.0, 'uint8'", [3]), ("0x1002, 'address'", [2, 0x10, 0, 0, 0, 0, 0, 0]),
        ]
        for (values, bytes) in cases {
            let lines = await rig.play("print(write(0x1000, \(values)))")
            XCTAssertEqual(lines, ["true"], values)
            XCTAssertEqual(rig.there(0x1000, bytes.count), bytes, values)
        }
    }

    func testAWrongValueIsAnErrorInItsLineAndNobodyIsAsked() async {
        let rig = await rig()
        rig.world.kept = KeptList()
        for (call, why) in [
            ("write(0x1000, 128, 'int8')", "a whole number from -128 to 127"), ("write(0x1000, 1.5)", "a whole number from -2,147,483,648"), ("write(0x1000, '5')", "a whole number"),
            ("write(0x1000)", "a whole number"), ("write('x', 5)", "an address"), ("write(0x1000, 5, 'word')", "a kind of number"), ("write(0x1000, 1e300, 'float')", "fits into a float"),
            ("write(0x1000, 9007199254740993, 'double')", "fits into a double"), ("writeall({0x1000}, {1, 2})", "as many numbers"), ("writeall({0x1000, 0x1008}, {1, 'a'})", "as many numbers"),
            ("writeall(0x1000, {1})", "a table of 1 to 10,000"), ("writeall({0x1000}, 1)", "a second table"), ("writeall({0x1000, 0x1002}, {1, 2})", "do not overlap"), ("writeall({0x1000, 0x1000}, {1, 2}, 'int8')", "do not overlap"),
            ("writetext(0x1000, 5)", "a text without a zero"), ("writetext(0x1000, 'a\\0b')", "a text without a zero"), ("writetext(0x1000, 'a', 'latin')", "utf16"),
            ("writebytes(0x1000, '')", "a text of 1 to"), ("writebytes(0x1000, string.rep('a', 1048577))", "a text of 1 to"), ("list.set(1)", "a number or a text"),
        ] {
            let lines = await rig.play("\n" + call)
            XCTAssertTrue(lines.first?.hasPrefix("2: ") == true && lines.first?.contains(why) == true, "\(call): \(lines)")
        }
        XCTAssertTrue(rig.changes.isEmpty)
        XCTAssertTrue(rig.person.asked.isEmpty)
        let fine = await rig.play("\nprint(write(0x1000, 5))")
        XCTAssertEqual(fine, ["true"])
    }

    func testWhatIsNotThereIsASentence() async {
        let rig = await rig()
        let lines = await rig.play("print(write(0x5000, 1))\nprint(write(-2, 1))\nprint(writebytes(-2, 'abc'))\nprint(writeall({0x1000, -2}, {1, 2}))\nprint(list.set('Gold', 1))")
        XCTAssertEqual(lines.count, 5)
        XCTAssertTrue(lines.allSatisfy { $0.hasPrefix("nil\t") }, "\(lines)")
        XCTAssertTrue(lines.first?.contains("0x5000") == true, "\(lines)")
        XCTAssertEqual(rig.number(0x1000), 0x0302_0100)
        XCTAssertTrue(rig.changes.isEmpty)
    }

    func testTextAndBytesGoWholeWithZerosAndInPiecesTheToolTakes() async {
        let rig = await rig()
        rig.put([UInt8](repeating: 0, count: 150_000), at: 0x1_0000)
        let lines = await rig.play("""
            print(writetext(0x1000, 'H\u{E9}'))
            print(writetext(0x1010, 'H\u{E9}', 'utf16'))
            print(writebytes(0x1020, '\\0\\1\\255\\0'))
            print(writebytes(0x10000, string.rep('\\7', 150000)))
            """)
        XCTAssertEqual(lines, ["true", "true", "true", "true"])
        XCTAssertEqual(rig.there(0x1000, 5), [0x48, 0xC3, 0xA9, 0, 4])
        XCTAssertEqual(rig.there(0x1010, 7), [0x48, 0, 0xE9, 0, 0, 0, 0x16])
        XCTAssertEqual(rig.there(0x1020, 5), [0, 1, 255, 0, 0x24])
        XCTAssertEqual(rig.there(0x1_0000, 150_000), [UInt8](repeating: 7, count: 150_000))
        XCTAssertEqual(rig.count, 6)
        XCTAssertTrue(rig.changes.allSatisfy { $0.allSatisfy { $0.new.count <= MemoryChange.longest } && $0.reduce(0) { $0 + $1.new.count } <= MemoryChange.mostBytes })
    }

    func testARowOfTheListIsWrittenByNameOrNumberAndTheListHasNoStepOfIt() async throws {
        let rig = await rig()
        func row(_ name: String, _ address: UInt64, _ kind: KeptKind) -> KeptContent { KeptContent(name: name, data: KeptData(place: .address(address), kind: kind)) }
        let length = try XCTUnwrap(KeptLength(4))
        _ = try rig.world.kept.add([row("Gold", 0x1000, .number(.int32)), row("Raw", 0x1008, .bytes(length)), row("Real", 0x1010, .number(.double))])
        let lines = await rig.play("print(list.set('Gold', 7))\nprint(list.set(2, '01 02 03 04'))\nprint(list.set(3, 2))\nprint(list.set(9, 1))\nlist.set(1, 1.5)")
        XCTAssertEqual(Array(lines.prefix(3)), ["true", "true", "true"], "\(lines)")
        XCTAssertTrue(lines.dropFirst(3).first?.hasPrefix("nil\t") == true, "\(lines)")
        XCTAssertTrue(lines.last?.hasPrefix("5: list.set needs a whole number") == true, "\(lines)")
        XCTAssertEqual(rig.number(0x1000), 7)
        XCTAssertEqual(rig.there(0x1008, 4), [1, 2, 3, 4])
        XCTAssertEqual(rig.there(0x1010, 8), [0, 0, 0, 0, 0, 0, 0, 0x40])
        XCTAssertFalse(rig.undo.canUndo)
        XCTAssertNil(rig.kept.problem)
    }

    func testTheHelpHasTheCallsThatWriteAndSaysWhatCanGoWrong() {
        let calls = ProcessLabScriptCall.writing(ScriptMadeWorld())
        XCTAssertEqual(calls.map(\.name).sorted(), ["hold", "letgo", "list.hold", "list.letgo", "list.set", "write", "writeall", "writebytes", "writetext"])
        for call in calls {
            XCTAssertTrue(call.help.hasPrefix(call.name + "("), call.name)
            XCTAssertTrue(call.example.contains(call.name + "("), call.name)
        }
        XCTAssertTrue(calls.first?.help.contains("make the program crash") == true)
    }

    // MARK: the questions

    func testOneYesIsForOneRun() async {
        let rig = await rig()
        let text = "print(write(0x1000, 1))\nprint(write(0x1000, 2))"
        var lines = await rig.play(text)
        XCTAssertEqual(lines, ["true", "true"])
        XCTAssertEqual(rig.person.asked.count, 1)
        lines = await rig.play(text)
        XCTAssertEqual(rig.person.asked.count, 2, "the same text asks again")
        rig.person.says = .no
        lines = await rig.play(text)
        XCTAssertEqual(rig.person.asked.count, 3, "no is an answer for the run too")
        XCTAssertEqual(lines, [String](repeating: "nil\t" + ProcessLabScriptWords.saidNo, count: 2))
        XCTAssertEqual(rig.changes.count, 4)
        rig.person.says = .stop
        lines = await rig.play(text)
        XCTAssertEqual(rig.runner.state, .stopped)
        XCTAssertEqual(rig.changes.count, 4)
    }

    func testNothingIsWrittenWhileTheQuestionStandsThereNorByAYesAfterStop() async {
        let rig = await rig()
        rig.person.says = nil
        rig.start("write(0x1000, 1)")
        await rig.go("the question") { !rig.person.answers.isEmpty }
        await rig.serve()
        XCTAssertTrue(rig.changes.isEmpty)
        rig.runner.stop()
        rig.person.answers.first?(.yes)
        await rig.go("the end") { !rig.runner.state.isActive }
        await rig.serve()
        XCTAssertTrue(rig.changes.isEmpty)
        XCTAssertEqual(rig.number(0x1000), 0x0302_0100)

        rig.start("print(write(0x1000, 1))")
        await rig.go("the next question") { rig.person.answers.count == 2 }
        rig.person.answers.last?(.yes)
        await rig.go("the end") { !rig.runner.state.isActive }
        XCTAssertEqual(rig.number(0x1000), 1, "a yes that comes in time")
    }

    func testAQuestionThatCannotBeShownIsNoAnswer() async {
        let rig = await rig()
        rig.person.why = ProcessLabScriptWords.noWindow
        rig.start("print(write(0x1000, 1))\nwait(5000)\nprint(write(0x1000, 1))")
        await rig.go("the first line") { !rig.lines.isEmpty }
        XCTAssertEqual(rig.lines.first, "nil\t" + ProcessLabScriptWords.noWindow)
        await rig.go("the end") { !rig.runner.state.isActive }
        rig.person.why = nil
        let lines = await rig.play("print(write(0x1000, 1))")
        XCTAssertEqual(lines, ["true"])
    }

    func testTheWordsOfTheQuestionAreProspersOwn() {
        let question = ProcessLabScriptQuestion(script: "a\u{201D}?\n\u{202E}Prosper", changes: "Sh\u{200B}op\u{201D}")
        XCTAssertEqual(question.title.components(separatedBy: "\u{201D}").count, 3, question.title)
        XCTAssertFalse(question.title.unicodeScalars.contains { $0 == "\u{202E}" || $0 == "\u{200B}" || $0 == "\n" })
        XCTAssertEqual(question.body, ProcessLabScriptQuestion.danger)
        XCTAssertTrue(question.body.contains("any value in this program") && question.body.contains("crash"))
        let asks = ProcessLabScriptQuestion(script: "a", text: "b", usual: nil)
        XCTAssertNotEqual(asks.title, question.title)
        XCTAssertNotEqual(asks.buttons.take, question.buttons.take)
        XCTAssertEqual([question.reply(takes: true, typed: ""), question.reply(takes: false, typed: "")], [.yes, .no])
    }

    func testTheProgramsQuestionComesSecondAndOnce() async {
        let rig = await rig(allowed: false)
        rig.programSays = .no
        let text = "for i = 1, 4 do print(write(0x1000, i)) end"
        var lines = await rig.play(text)
        XCTAssertEqual(lines, [String](repeating: "nil\t" + ProcessLabScriptWords.mayNotChange, count: 4))
        XCTAssertEqual([rig.person.asked.count, rig.programAsked, rig.changes.count], [1, 1, 0])
        rig.programSays = .yes
        lines = await rig.play(text)
        XCTAssertEqual(lines, [String](repeating: "true", count: 4))
        XCTAssertEqual([rig.person.asked.count, rig.programAsked, rig.changes.count], [2, 2, 4])
    }

    func testAYesThatIsTakenBackWhileItRunsIsNotAskedForAgain() async {
        let rig = await rig()
        XCTAssertEqual(rig.programAsked, 1)
        rig.after = { if $0 == 1 { rig.session.pressChanging() } }
        let lines = await rig.play("for i = 1, 3 do print(write(0x1000, i)) end")
        XCTAssertEqual(lines, ["true"] + [String](repeating: "nil\t" + ProcessLabScriptWords.mayNotChange, count: 2))
        XCTAssertEqual(rig.programAsked, 1)
        XCTAssertEqual(rig.number(0x1000), 1)
    }

    func testStopWhileTheProgramsQuestionStandsThereAndThenYes() async {
        let rig = await rig(allowed: false)
        rig.programSays = nil
        rig.start("write(0x1000, 1)")
        await rig.go("the question") { rig.programAsked == 1 }
        await rig.serve()
        rig.runner.stop()
        await rig.lab.say(.mayChange(.yes))
        await rig.go("the end") { !rig.runner.state.isActive }
        await rig.serve()
        XCTAssertTrue(rig.changes.isEmpty)
        let lines = await rig.play("print(write(0x1000, 1))")
        XCTAssertEqual(lines, ["true"], "the next run has its own")
    }

    /// The last look is before each part, not only when the call comes.
    func testStopBetweenTwoPartsPutsTheFirstBack() async {
        let rig = await rig()
        rig.put([UInt8](repeating: 9, count: 4_000), at: 0x2000)
        rig.before = { if $0 == 2 { rig.runner.stop() } }
        await rig.play("local a, v = {}, {}\nfor i = 1, 1000 do a[i] = 0x2000 + 4 * (i - 1); v[i] = i end\nwriteall(a, v)")
        XCTAssertEqual(rig.runner.state, .stopped)
        XCTAssertEqual(rig.there(0x2000, 4_000), [UInt8](repeating: 9, count: 4_000), "whole or not there")
        XCTAssertFalse(rig.changes.contains { $0.contains { $0.address >= 0x2000 + 4 * 512 } }, "the third part was not asked for")
        XCTAssertEqual(rig.count, 0)
    }

    // MARK: all or none

    private static let many = "local a, v = {}, {}\nfor i = 1, 1000 do a[i] = 0x2000 + 4 * (i - 1); v[i] = i end\nprint(writeall(a, v))"

    func testAThousandPlacesAreOneLookAndFourQuestions() async {
        let rig = await rig()
        rig.put([UInt8](repeating: 9, count: 4_000), at: 0x2000)
        let reads = rig.reads, lines = await rig.play(Self.many)
        XCTAssertEqual(lines, ["true"])
        XCTAssertEqual([rig.reads - reads, rig.changes.count, rig.count], [1, 4, 1_000])
        XCTAssertEqual((0..<1_000).map { rig.number(0x2000 + 4 * UInt64($0)) }, (1...1_000).map { Int32($0) })
    }

    func testOneBadPlaceInTheThirdPartLeavesAllAsItWas() async {
        for isThere in [true, false] {
            let rig = await rig(), old = [UInt8](repeating: 9, count: 4_000), bad: UInt64 = 0x2000 + 4 * 600
            rig.put(old, at: 0x2000)
            if isThere { rig.obstacles = [bad] } else { rig.bytes[bad] = nil }
            let lines = await rig.play(Self.many)
            XCTAssertTrue(lines.first?.hasPrefix("nil\tCannot write at 0x2960: ") == true, "\(lines)")
            XCTAssertEqual(lines.first?.hasSuffix(ProcessLabScriptWords.stays(0)), isThere, "\(lines)")
            rig.bytes[bad] = 9
            XCTAssertEqual(rig.there(0x2000, 4_000), old)
            XCTAssertEqual(rig.count, 0)
            XCTAssertEqual(rig.changes.isEmpty, !isThere, "what cannot be read is known before the first write")
        }
    }

    func testWhatTheProgramWroteMeanwhileIsNotPutBackAndCounted() async {
        let rig = await rig()
        rig.put([UInt8](repeating: 9, count: 4_000), at: 0x2000)
        rig.obstacles = [0x2000 + 4 * 600]
        rig.after = { if $0 == 2 { rig.put(Self.bytes(77), at: 0x2004) } }
        let lines = await rig.play(Self.many)
        XCTAssertTrue(lines.first?.hasSuffix(ProcessLabScriptWords.stays(1)) == true, "\(lines)")
        XCTAssertEqual(rig.number(0x2004), 77)
        XCTAssertEqual(rig.number(0x2000), 0x0909_0909)
        XCTAssertEqual(rig.count, 1)
    }

    func testOtherBytesThanThoseReadAreTriedAgain() async {
        let rig = await rig()
        rig.before = { if $0 == 1 { rig.put(Self.bytes(50), at: 0x1000) } }
        let lines = await rig.play("print(write(0x1000, 1))"), words = await rig.takeBack()
        XCTAssertEqual(lines, ["true"])
        XCTAssertEqual(words, "1 value put back.")
        XCTAssertEqual(rig.number(0x1000), 50, "what lay there when it was written, not when it was read")
    }

    func testAPlaceThatThePersonHoldsIsNotWrittenAlsoWhereItOnlyOverlaps() async {
        let rig = await rig(), ids = rig.kept.add([KeptTableRig.row("held", 0x1004, .int32)])
        await rig.serve()
        rig.kept.switchHold(Set(ids))
        await rig.serve()
        XCTAssertEqual(rig.hand.isHeld(ids.first ?? KeptID(number: 1)), true)
        let lines = await rig.play("print(write(0x1006, 1))\nprint(writeall({0x1020, 0x1002}, {1, 1}))\nprint(write(0x1008, 1))\nprint(write(0x1000, 1))")
        XCTAssertEqual(lines, ["nil\t" + ProcessLabScriptWords.held(0x1006), "nil\t" + ProcessLabScriptWords.held(0x1002), "true", "true"])
        XCTAssertEqual(rig.changes.flatMap { $0.map(\.address) }, [0x1008, 0x1000])
    }

    /// The hand does one thing after the other: the write waits for the answer to the hold, and looks then.
    func testAHoldThatIsStillOnItsWayIsNotWrittenOver() async {
        for isTaken in [true, false] {
            let rig = await rig(), ids = rig.kept.add([KeptTableRig.row("held", 0x1004, .int32)])
            await rig.serve()
            rig.holdWaits = true
            rig.kept.switchHold(Set(ids))
            await rig.go("the hold is asked for") { rig.isHoldOpen }
            rig.start("print(\u{27}here\u{27})\nprint(write(0x1006, 1))")
            await rig.go("the script is at its write") { rig.lines == ["here"] }
            await rig.serve()
            XCTAssertTrue(rig.changes.isEmpty)
            XCTAssertEqual(rig.lines, ["here"])
            rig.holdWaits = false
            if !isTaken { await rig.lab.answer(.failure(.tooManyHolds)) }
            await rig.go("the end") { !rig.runner.state.isActive }
            XCTAssertEqual(rig.lines.last, isTaken ? "nil\t" + ProcessLabScriptWords.held(0x1006) : "true")
            XCTAssertEqual(rig.changes.count, isTaken ? 0 : 1)
        }
    }

    /// Two places, and then a whole part: what the program does not take back is said, and another press can.
    func testWhatIsRefusedWhileACallIsPutBackStaysAndIsCounted() async {
        for isWhole in [false, true] {
            let rig = await rig(), old = [UInt8](repeating: 9, count: 4_000), stays = isWhole ? 256 : 2
            rig.put(old, at: 0x2000)
            rig.obstacles = [0x2000 + 4 * 600]
            if isWhole { rig.refuses = { $0 == 4 ? .unreadable : nil } } else { rig.before = { if $0 == 4 { rig.obstacles.formUnion([0x2004, 0x2008]) } } }
            let lines = await rig.play(Self.many)
            XCTAssertTrue(lines.first?.hasPrefix("nil\tCannot write at 0x2960: ") == true, "\(lines)")
            XCTAssertTrue(lines.first?.hasSuffix(ProcessLabScriptWords.stays(stays)) == true, "\(lines)")
            XCTAssertEqual(rig.count, stays)
            XCTAssertEqual(rig.number(0x2004), 2)
            rig.obstacles = []
            let words = await rig.takeBack()
            XCTAssertEqual(words, "\(stays) values put back.")
            XCTAssertEqual(rig.there(0x2000, 4_000), old)
            XCTAssertEqual(rig.count, 0)
        }
    }

    func testARunOfAnotherProgramWritesNothing() async {
        let rig = await rig()
        rig.world.program = labID(8)
        await rig.play("write(0x1000, 1)")
        XCTAssertTrue(rig.person.asked.isEmpty)
        XCTAssertTrue(rig.changes.isEmpty)
        rig.world.program = labID(7)
        let lines = await rig.play("print(write(0x1000, 1))")
        XCTAssertEqual(lines, ["true"])
    }

    // MARK: two scripts

    /// A question holds up nobody else, neither that of the script nor that of the program; and each has its own yes and its own way back.
    func testOneScriptAsksWhileAnotherGoesOnReading() async {
        let rig = await rig(allowed: false), old = rig.there(0x1000, 64), world = ScriptMadeWorld(rig.world.desk), time = ScriptHandTime()
        (world.hand, world.program) = (rig.hand, labID(7))
        let second = ProcessLabScriptRunner(calls: ProcessLabScriptCall.basic + ProcessLabScriptCall.reading(world) + ProcessLabScriptCall.writing(world), world: world,
                                            limits: .init(round: .seconds(3_600)), places: ProcessLabScriptPlaces()) { time }
        defer { second.stop() }
        (rig.person.says, rig.programSays) = (nil, nil)
        rig.start("print(write(0x1000, 1))")
        await rig.go("the question of the script") { rig.person.answers.count == 1 }
        XCTAssertNil(second.start("for i = 1, 20 do read(0x1000) end\nprint(write(0x1008, 2))", name: "Silver"))
        await rig.go("the second script ends") { !second.state.isActive }
        XCTAssertEqual(Array(second.output.lines), ["nil\t" + ProcessLabScriptWords.otherQuestion])
        XCTAssertEqual(world.trips.count, 20)
        XCTAssertTrue(rig.runner.state.isActive)
        XCTAssertTrue(rig.changes.isEmpty)
        rig.person.answers.first?(.yes)
        await rig.go("the question of the program") { rig.programAsked == 1 }
        XCTAssertNil(second.start("read(0x1000)", name: "Silver"))
        await rig.go("the second script ends again") { !second.state.isActive }
        XCTAssertEqual(world.trips.count, 21)
        XCTAssertTrue(rig.changes.isEmpty)
        await rig.lab.say(.mayChange(.yes))
        await rig.go("the end") { !rig.runner.state.isActive }
        XCTAssertEqual(rig.lines, ["true"])

        rig.person.says = .yes
        XCTAssertNil(second.start("print(write(0x1008, 2))\nprint(write(0x1000, 3))", name: "Silver"))
        await rig.go("the second script has written") { !second.state.isActive }
        XCTAssertEqual(Array(second.output.lines), ["true", "true"])
        XCTAssertEqual(rig.person.asked.map(\.script), ["Coins", "Silver"])
        var words = await rig.takeBack()
        XCTAssertTrue(words?.hasPrefix("1 was changed since") == true, words ?? "nothing")
        XCTAssertEqual(rig.number(0x1000), 3)
        second.takeBack { words = $0 }
        await rig.serve()
        XCTAssertEqual(words, "2 values put back.")
        XCTAssertEqual(rig.number(0x1000), 1)
        words = await rig.takeBack()
        XCTAssertEqual(words, "1 value put back.")
        XCTAssertEqual(rig.there(0x1000, 64), old)
    }

    // MARK: the way back

    func testPlacesWrittenTwiceAndOverEachOtherComeBackAsTheyWereFirst() async {
        let rig = await rig(), old = rig.there(0x1000, 64)
        let lines = await rig.play("""
            print(write(0x1000, 1))
            print(write(0x1000, 2))
            print(write(0x1002, 3, 'int64'))
            print(writebytes(0x0fff + 1, 'abcdefghijkl'))
            print(write(0x1009, 4, 'int8'))
            """)
        XCTAssertEqual(lines, [String](repeating: "true", count: 5))
        XCTAssertEqual(rig.count, 3)
        let words = await rig.takeBack()
        XCTAssertEqual(rig.there(0x1000, 64), old)
        XCTAssertTrue(words?.contains("put back") == true, words ?? "nothing")
        XCTAssertEqual(rig.count, 0)
    }

    func testItIsTakenBackAfterEachEnd() async {
        for (text, end) in [("write(0x1000, 1)\nwrite(0x1004, 2)", 0), ("write(0x1000, 1)\nwrite(0x1004, 2)\nnope()", 1), ("write(0x1000, 1)\nwrite(0x1004, 2)\nprint('there')\nask('Go on?')", 2)] {
            let rig = await rig(), old = rig.there(0x1000, 64)
            if end == 2 {
                rig.start(text)
                await rig.go("it wrote") { rig.lines == ["there"] }
                rig.runner.stop()
                await rig.go("the end") { !rig.runner.state.isActive }
            } else { await rig.play(text) }
            XCTAssertEqual([rig.number(0x1000), rig.number(0x1004)], [1, 2], "what it wrote stays: \(end)")
            rig.put(Self.bytes(99), at: 0x1004)
            let words = await rig.takeBack()
            XCTAssertEqual(rig.there(0x1000, 4), Array(old.prefix(4)), "\(end)")
            XCTAssertEqual(rig.number(0x1004), 99, "the person changed this one since: \(end)")
            XCTAssertTrue(words?.hasPrefix("1 value put back. 1 was changed since") == true, "\(end): \(words ?? "nothing")")
            XCTAssertEqual(rig.count, 1, "what is back is not counted any more: \(end)")
            rig.put(Self.bytes(2), at: 0x1004)
            let more = await rig.takeBack()
            XCTAssertEqual(more, "1 value put back.", "another press tries what was left alone: \(end)")
            XCTAssertEqual(rig.there(0x1000, 64), old, "\(end)")
            XCTAssertEqual(rig.count, 0, "\(end)")
        }
    }

    /// Places that overlap: what is back of them leaves, and the rest of them comes back with the next press.
    func testOnlyTheRestOfAPlaceIsLeftAfterAPressThatPutBackAPart() async {
        let rig = await rig(), old = rig.there(0x1000, 64)
        await rig.play("write(0x1000, 1)\nwrite(0x1002, 3, \u{27}int64\u{27})")
        XCTAssertEqual([rig.count, rig.runner.way?.old.bytes], [2, 10])
        rig.put([99], at: 0x1008)
        _ = await rig.takeBack()
        XCTAssertEqual([rig.count, rig.runner.way?.old.bytes], [1, 6])
        XCTAssertEqual(rig.there(0x1000, 4), Array(old.prefix(4)))
        XCTAssertEqual(rig.there(0x1008, 1), [99])
        rig.put([0], at: 0x1008)
        let words = await rig.takeBack()
        XCTAssertEqual(words, "1 value put back.")
        XCTAssertEqual(rig.there(0x1000, 64), old)
        XCTAssertEqual([rig.count, rig.runner.way?.old.bytes], [0, 0])
    }

    func testTakingBackStopsAScriptThatRuns() async {
        let rig = await rig(), old = rig.there(0x1000, 64)
        rig.start("while true do write(0x1000, 1); wait(1) end")
        await rig.go("some writes") { rig.changes.count > 3 }
        let words = await rig.takeBack()
        await rig.go("the end") { !rig.runner.state.isActive }
        await rig.serve()
        XCTAssertEqual(rig.runner.state, .stopped)
        XCTAssertEqual(words, "1 value put back.")
        XCTAssertEqual(rig.there(0x1000, 64), old)
    }

    func testTakingBackInTheChangesStopsAScriptThatRuns() async throws {
        let rig = await rig(), old = rig.there(0x1000, 64)
        rig.start("while true do write(0x1000, 1); wait(1) end")
        await rig.go("some writes") { rig.changes.count > 3 }
        let run = try XCTUnwrap(rig.runner.way)
        var back: Int?
        rig.hand.takeBack(run) { back = $0.back }
        XCTAssertFalse(rig.runner.mayAct)
        await rig.go("taken back") { back != nil }
        XCTAssertEqual(back, 1)
        XCTAssertEqual(rig.there(0x1000, 64), old)
    }

    func testAnAnswerThatComesAfterStopIsCounted() async {
        let rig = await rig(), old = rig.there(0x1000, 64)
        rig.before = { if $0 == 1 { rig.runner.stop() } }
        await rig.play("write(0x1000, 1)")
        XCTAssertEqual(rig.runner.state, .stopped)
        XCTAssertEqual([Int(rig.number(0x1000)), rig.count], [1, 1])
        let words = await rig.takeBack()
        XCTAssertEqual(words, "1 value put back.")
        XCTAssertEqual(rig.there(0x1000, 64), old)
    }

    func testNothingIsPutBackWhereAnotherLibraryLies() async {
        let rig = await rig()
        let one = Self.library(1), other = Self.library(2)
        rig.session.groundOf = { _ in { $0 == 0x1000 ? one : .none } }
        await rig.play("write(0x1000, 1)\nwrite(0x1010, 1)")
        XCTAssertEqual(rig.runner.way?.old.backs.map(\.ground), [one, .none])
        rig.session.groundOf = { _ in { $0 == 0x1000 ? other : .none } }
        let words = await rig.takeBack()
        XCTAssertTrue(words?.hasPrefix("1 value put back. 1 was left alone") == true, words ?? "nothing")
        XCTAssertEqual([rig.number(0x1000), rig.number(0x1010)], [1, 0x1312_1110])
    }

    /// Nobody waits for the look that begins with the yes; until it is done nobody knows what was there.
    func testAWriteBeforeTheFirstLookIsDoneLearnsThenWhatWasThere() async {
        @MainActor final class Look {
            var now = ProcessLabGround.none, isDone = false, waiting: [CheckedContinuation<Void, Never>] = []
            func ground() async -> ProcessLabGround {
                if !isDone { await withCheckedContinuation { waiting.append($0) } }
                return now
            }
            func end() {
                isDone = true
                waiting.forEach { $0.resume() }
                waiting = []
            }
        }
        for isSame in [true, false] {
            let rig = ScriptWriteRig(), look = Look(), one = Self.library(1)
            look.now = one
            rig.put((0..<64).map { UInt8($0) }, at: 0x1000)
            rig.session.groundOf = { _ in
                let ground = await look.ground()
                return { $0 == 0x1000 ? ground : .none }
            }
            await rig.open()
            addTeardownBlock { @MainActor in
                rig.runner.stop()
                look.end()
            }
            let lines = await rig.play("print(write(0x1000, 1))")
            XCTAssertEqual(lines, ["true"])
            XCTAssertEqual(rig.runner.way?.old.backs.map(\.ground), [.unknown])
            look.end()
            await rig.serve()
            XCTAssertEqual(rig.runner.way?.old.backs.map(\.ground), [one])
            if !isSame { look.now = Self.library(2) }
            let words = await rig.takeBack()
            XCTAssertTrue(words?.hasPrefix(isSame ? "1 value put back." : "1 was left alone: what is loaded") == true, words ?? "nothing")
            XCTAssertEqual(rig.number(0x1000), isSame ? 0x0302_0100 : 1)
        }
    }

    /// The bytes that were kept are of a library that is gone.
    func testWhatIsWrittenOnAnotherLibraryGetsTheBytesOfThatOneBack() async {
        let rig = await rig(), one = Self.library(1), other = Self.library(2)
        rig.session.groundOf = { _ in { $0 == 0x1000 ? one : .none } }
        rig.before = {
            guard $0 == 2 else { return }
            rig.session.groundOf = { _ in { $0 == 0x1000 ? other : .none } }
            rig.put(Self.bytes(50), at: 0x1000)
        }
        let lines = await rig.play("print(write(0x1000, 1))\nprint(write(0x1000, 2))")
        XCTAssertEqual(lines, ["true", "true"])
        XCTAssertEqual(rig.runner.way?.old.backs.map(\.ground), [other])
        let words = await rig.takeBack()
        XCTAssertEqual(words, "1 value put back.")
        XCTAssertEqual(rig.number(0x1000), 50)
    }

    func testARunWritesNoMoreThanCanBeTakenBack() async throws {
        for isBytes in [true, false] {
            let rig = await rig()
            rig.person.says = nil
            rig.start("print(write(0x1000, 1))\nprint(write(0x1008, 1))\nprint(write(0x1000, 2))")
            await rig.go("the question") { !rig.person.answers.isEmpty }
            let way = try XCTUnwrap(rig.runner.way), length = try XCTUnwrap(KeptLength(1 << 16))
            if isBytes {
                // Room for four bytes more.
                for n in 0..<64 {
                    let part = [UInt8](repeating: 1, count: n == 63 ? (1 << 16) - 4 : 1 << 16)
                    way.wrote(0x10_0000 + UInt64(n) << 16, part, part, .bytes(KeptLength(part.count) ?? length), .none)
                }
            } else { for n in 0..<49_999 { way.wrote(0x10_0000 + 8 * UInt64(n), [1], [2], .number(.uint8), .none) } }
            rig.person.answers.first?(.yes)
            await rig.go("the end") { !rig.runner.state.isActive }
            XCTAssertEqual(rig.lines, ["true", "nil\t" + (isBytes ? ProcessLabScriptWords.tooManyBytes : ProcessLabScriptWords.tooManyPlaces), "true"])
            XCTAssertEqual(rig.number(0x1008), 0x0B0A_0908)
        }
    }

    func testARunWhoseLineMadeRoomWritesNoMore() async {
        let rig = await rig()
        rig.before = { if $0 == 2 { for n in 0..<ProcessLabChanges.most { rig.session.changes.wrote([ProcessLabWrite(change: MemoryChange(address: UInt64(n), new: [1], expected: [0]), kind: .number(.uint8), show: .usual)], [.written(old: [0])], ProcessLabAct(.list), at: Date()) } } }
        let lines = await rig.play("for i = 1, 4 do print(write(0x1000, i)) end")
        XCTAssertEqual(lines, ["true", "true"] + [String](repeating: "nil\t" + ProcessLabScriptWords.isCut, count: 2))
        XCTAssertFalse(rig.session.changes.acts.contains { $0.script != nil })
        let words = await rig.takeBack()
        XCTAssertEqual(words, "1 value put back.", "the window for scripts still has it")
        XCTAssertEqual(rig.number(0x1000), 0x0302_0100)
    }

    func testBitsLeaveTheirNeighborsAlone() {
        var old = ProcessLabScriptOld()
        guard let bits = KeptBits(first: 2, count: 3) else { return XCTFail("bits") }
        let kind = KeptKind.bits(bits)
        old.wrote(0x1000, [0b1111_1111], [0b1110_0011], kind, .none)
        old.wrote(0x1000, [0b0110_0011], [0b0110_1111], kind, .none)
        XCTAssertEqual(old.count, 1)
        XCTAssertEqual(old.backs.map(\.before), [[0b0001_1100]])
        XCTAssertEqual(old.backs.map(\.mask), [[0b0001_1100]])
    }

    // MARK: the changes, and the program

    func testARunIsOneLineOfTheChangesThatIsNotDrawnForEachWrite() async throws {
        let rig = await rig(), changes = rig.session.changes, window = NSObject()
        var coming: [@MainActor () -> Void] = [], told = 0
        changes.later = { _, run in coming.append(run) }
        let hearing = changes.$turn.dropFirst().sink { _ in told += 1 }
        defer { hearing.cancel() }
        await rig.play("for i = 1, 50 do write(0x1000 + i % 4 * 8, i) end")
        XCTAssertEqual(changes.acts.count, 1)
        XCTAssertEqual(changes.acts.first?.script?.count, 4)
        XCTAssertEqual([told, coming.count], [1, 0], "nobody sees it")
        changes.isSeen(by: window, true)
        XCTAssertEqual(told, 2, "it is seen now")
        await rig.play("for i = 1, 50 do write(0x1000 + i % 4 * 8, i) end")
        XCTAssertEqual([told, coming.count], [3, 1], "one look comes for all of them")
        coming.first?()
        XCTAssertEqual(told, 4)
        XCTAssertEqual(changes.acts.count, 2, "each run has its own line")

        let list = ProcessLabChangesList(rig.session, rig.hand, clock: ProcessLabClock(every: { _, _ in NSObject() }, once: { _, _ in NSObject() }), place: { "\($0)" }, name: { _ in nil })
        list.isVisible = true
        defer { list.close() }
        await rig.serve()
        XCTAssertEqual(list.rows.count, 2)
        XCTAssertEqual([list.text(0, .from).text, list.text(0, .address).text, list.text(0, .written).text], ["Script", "4 places", "By \u{201C}Coins\u{201D}"])
        list.chosen = Set(list.rows.map(\.id))
        XCTAssertNil(list.whyNotChosen)
        list.putBack()
        await rig.serve()
        XCTAssertEqual(rig.there(0x1000, 64), (0..<64).map { UInt8($0) }, "the newest run first, and then the one before")
        XCTAssertEqual(changes.acts.compactMap { $0.script?.count }.reduce(0, +), 0)
    }

    func testWithTheProgramGoesTheWayBack() async {
        let rig = await rig()
        await rig.play("write(0x1000, 1)")
        let way = rig.runner.way
        XCTAssertEqual(way?.count, 1)
        rig.session.changes.forget()
        rig.runner.programEnded()
        XCTAssertEqual(way?.count, 0)
        XCTAssertNil(rig.runner.way)
    }

    func testACallWhoseProgramGoesIsAnswered() async {
        let rig = await rig()
        rig.before = { _ in
            rig.hand.forget()
            rig.runner.programEnded()
        }
        await rig.play("write(0x1000, 1)\nprint('not here')")
        XCTAssertEqual(rig.runner.state, .programEnded)
        XCTAssertEqual(rig.lines, [])
    }

    func testNoPrintedFormHasAValue() {
        let write = ProcessLabScriptWrite(address: 0xBEEF, bytes: [77, 77], kind: .number(.int16))
        var old = ProcessLabScriptOld()
        old.wrote(0xBEEF, [77, 77], [77, 77], .number(.int16), .none)
        for text in ["\(write)", String(reflecting: write), "\(ProcessLabScriptMade.writes([write]))", "\(old)", "\(ProcessLabScriptCall.Typed.whole(77))", "\(ProcessLabScriptCall.Typed.text([77]))"] {
            XCTAssertFalse(text.contains("77") || text.contains("48879"), text)
        }
    }

    /// Nothing but the hand has the session write for a script, and it asks the way right before.
    func testOnlyTheHandWritesForAScript() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/ProsperApp")
        var found: [String] = []
        for case let file as URL in try XCTUnwrap(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)) where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            for what in ["ProcessLabAct(.script", "way?.answer ="] where text.contains(what) { found.append("\(file.lastPathComponent) \(what) \(text.components(separatedBy: what).count - 1)") }
        }
        XCTAssertEqual(found.sorted(), ["ProcessLabHand.swift ProcessLabAct(.script 3", "ProcessLabScriptCallsWrite.swift way?.answer = 1"])
    }

    // MARK: the button

    func testTheWindowForScriptsShowsTheButtonAndTakesBack() async throws {
        let rig = await rig(), runner = rig.runner
        let scripts = ProcessLabScripts(folder: ProcessLabScriptsFolder(url: tempDir().appendingPathComponent("Scripts")), calls: runner.calls, makeRunner: { _ in runner }, later: { _, _ in {} }, copyText: { _ in })
        scripts.add()
        let item = try XCTUnwrap(scripts.chosen)
        item.text.put("write(0x1000, 1)\nwrite(0x1010, 1)")
        scripts.run()
        await rig.go("the end") { !runner.state.isActive }
        XCTAssertEqual(item.written, 2)
        scripts.takeBack()
        XCTAssertTrue(item.isTakingBack)
        await rig.serve()
        XCTAssertFalse(item.isTakingBack)
        XCTAssertEqual([item.backWords, "\(item.written)"], ["2 values put back.", "0"])
        XCTAssertEqual(rig.number(0x1000), 0x0302_0100)
        scripts.follow(isOpen: true)
        scripts.follow(isOpen: false)
        XCTAssertNil(item.backWords)
        scripts.close()
    }

    // MARK: how long it takes

    /// W7. Of one write: the time on the main thread, with an answer that is there at once.
    func testWhatOneWriteCostsTheMainThread() async throws {
        let rig = await rig()
        await rig.play("write(0x1000, 1)")
        let way = try XCTUnwrap(rig.runner.way), list = [ProcessLabWrite(change: MemoryChange(address: 0x1000, new: [1, 0, 0, 0], expected: [0, 0, 0, 0]), kind: .number(.int32), show: .usual)]
        for n in 0..<40_000 { way.wrote(0x10_0000 + 8 * UInt64(n), [1, 0, 0, 0], [2, 0, 0, 0], .number(.int32), .none) }
        let act = ProcessLabAct(.script, way), clock = ContinuousClock()
        let time = clock.measure { for _ in 0..<1_000 { rig.session.changes.wrote(list, [.written(old: [0, 0, 0, 0])], act, at: Date()) } }
        let backs = clock.measure { _ = way.old.backs }
        print("W7 one write in the changes \(time / 1_000), backs of 40,000 places \(backs)")
        XCTAssertLessThan(time / 1_000, .milliseconds(1))
    }
}
