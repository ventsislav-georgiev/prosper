import Foundation
@testable import ProcessMemoryCore
import ProcessMemoryToolAppSide
@testable import ProsperApp
import XCTest

/// #3555: each of the nine steps of the practice program solved as a person solves it: with the panel, the list and the structures of
/// Process Lab, over the real memory tool, in the sample host. That one is a child of the row, and its control port comes from the row
/// itself (LabRealTool), so nobody is asked. There is no window.
///
/// The addresses that `lesson N` says are for checking what was found, never for finding it. Steps 4 and 8 wait for the word of the
/// program. Each wait has an end, with a sentence.
@MainActor
final class PracticeStepsSolvedTests: XCTestCase {
    private typealias Trouble = MemoryPracticeTests.Trouble

    /// The sample host in one step, and the lab that has it open.
    @MainActor
    private final class Stage {
        let step: Int, practice: PracticeRig, tool = LabRealTool(), model: ProcessLabModel
        /// For checking only.
        private(set) var places: [UInt64] = []
        var session: ProcessLabSession { model.session }
        var kept: KeptTableModel { model.kept }

        init(_ step: Int, folder: URL) throws {
            let practice = try PracticeRig(), tool = tool
            (self.step, self.practice) = (step, practice)
            // Nothing of this Mac is asked: not which program is in front, nor who gets its keys.
            let front = ProcessLabFront(pid: { nil }, watch: { _ in NSObject() }, now: { 0 }, taps: { [] })
            let session = ProcessLabSession(locale: Locale(identifier: "en_US"), front: front) { _, news in
                try? tool.client("change", on: practice, folder: folder, ports: 2, also: { news(MemoryNews($0)) })
            }
            model = ProcessLabModel(session: session, picker: LabRig([]).picker, icons: ProcessIcons(fetch: { _, _ in nil }),
                                    libraries: { _, _ in PlaceLibraries([], number: 1) })
        }

        func open() async throws {
            let (said, places) = try order("lesson \(step)")
            guard said == "ok lesson \(step)" else { throw Trouble(description: said) }
            self.places = places
            session.open(LabSessionRig.program(practice.child.pid, MemoryPracticeTests.Practice.program.path, name: "MemoryPractice"))
            try await until("the program is open and may be changed") { session.state == .open && session.changing == .yes }
        }

        /// The tool first: it lets go of the program. Then the program, by the pid of its start.
        func end() async {
            model.close()
            if tool.pid.value != 0 { await eventually("the tool has ended") { tool.exit.value != nil } }
            practice.child.kill()
            await eventually("the sample host has ended") { !practice.child.process.isRunning }
            mach_port_deallocate(mach_task_self_, practice.task)
        }

        // MARK: waiting

        func until(_ what: String, seconds: Double = 20, _ isSo: () async throws -> Bool) async throws {
            let end = ContinuousClock.now + .seconds(seconds)
            while try await !isSo() {
                guard ContinuousClock.now < end else {
                    throw Trouble(description: "step \(step), not within \(Int(seconds)) s: \(what). The lab says: \(session.status ?? "nothing"), the list: \(kept.problem ?? "nothing"), its rows: \(kept.list.children(of: nil).map { kept.list.text(of: $0, locale: kept.locale) ?? "-" })")
                }
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        // MARK: the program

        private func order(_ text: String) throws -> (String, [UInt64]) {
            let words = try practice.child.ask(text).split(separator: " ")
            return (words.filter { !$0.hasPrefix("0x") }.joined(separator: " "), words.compactMap(PracticeRig.hex))
        }
        func press(_ button: String) throws {
            let (said, now) = try order("press \(step) \(button)")
            guard said == "ok press \(step) \(button)" else { throw Trouble(description: "\(button): \(said)") }
            places = now
        }
        /// "yes right": one look of the program, as its window takes one four times a second.
        func look() throws -> String {
            let (said, now) = try order("done \(step)"), start = "ok done \(step) "
            guard said.hasPrefix(start) else { throw Trouble(description: said) }
            places = now
            return String(said.dropFirst(start.count))
        }

        // MARK: the panel

        private func search(_ button: ScanEvent, _ what: String) async throws -> [ProcessLabHit] {
            session.send(button)
            guard case .searching = session.panel.phase else { throw Trouble(description: "step \(step): \(what) did not begin: \(session.status ?? "no word")") }
            try await until("the end of the search for \(what)") { if case .searching = session.panel.phase { false } else { true } }
            guard session.panel.phase == .between, let found = session.panel.found else {
                throw Trouble(description: "step \(step): the search for \(what) came to nothing: \(session.status ?? "no word")")
            }
            return found == 0 ? [] : try await hits()
        }
        /// The first of them, with their values of now.
        func hits() async throws -> [ProcessLabHit] {
            guard let hits = await session.take(IndexSet(integersIn: 0..<min(session.count, 2000)), in: session.shown) else { throw Trouble(description: "step \(step): the results are others by now") }
            return hits
        }
        func first(_ shape: ValueShape, _ rule: RuleKind = .exact, _ value: String = "", _ second: String = "", hex: Bool = false) async throws -> [ProcessLabHit] {
            if session.panel.phase == .between { session.send(.search) }        // New Search
            session.send(.shape(shape))
            if !shape.isNumber || shape == .float || shape == .double {} else { session.send(.hex(hex)) }
            session.send(.rule(rule))
            if !value.isEmpty { session.send(.value(value)) }
            if !second.isEmpty { session.send(.secondValue(second)) }
            return try await search(.search, "\(value) \(rule)")
        }
        func next(_ rule: RuleKind, _ value: String = "") async throws -> [ProcessLabHit] {
            session.send(.rule(rule))
            if !value.isEmpty { session.send(.value(value)) }
            return try await search(.next, "\(value) \(rule)")
        }

        /// The end of a search: no more than `most`, and those of these places among them.
        func expect(_ hits: [ProcessLabHit], most: Int, _ right: [UInt64], line: UInt = #line) {
            let found = hits.map(\.at)
            XCTAssertLessThanOrEqual(session.count, most, "step \(step): \(session.count) results, others than the planned ones at \(Self.hex(found.filter { !places.contains($0) }))", line: line)
            XCTAssertTrue(Set(right).isSubset(of: found), "step \(step): \(Self.hex(right)) is not among \(Self.hex(found))", line: line)
        }
        static func hex(_ all: [UInt64]) -> String { all.prefix(12).map { "0x" + PlaceText.hex($0) }.joined(separator: " ") }

        // MARK: the list

        /// The row of the list that it became; of several values the group.
        func keep(_ hit: ProcessLabHit) async throws -> KeptID {
            let before = Set(kept.list.children(of: nil))
            await model.keep(IndexSet(integer: hit.id))?.value
            guard let new = kept.list.children(of: nil).last, !before.contains(new) else { throw Trouble(description: "step \(step): not kept: \(model.note ?? "no word")") }
            return new
        }
        func change(_ rows: KeptID..., to text: String) async throws {
            kept.change(Set(rows), to: text)
            try await written()
        }
        func hold(_ row: KeptID) async throws {
            kept.hold([row], .still)
            try await written()
            guard model.hand.holds[row]?.isOnItsWay == false else { throw Trouble(description: "step \(step): not held: \(kept.problem ?? "no word")") }
        }
        /// What was asked for so far has been carried out, and nothing of it was refused.
        private func written() async throws {
            var isDone = false
            model.hand.after { isDone = true }
            try await until("the answer to a change") { isDone }
            if let why = kept.problem { throw Trouble(description: "step \(step): \(why)") }
        }
    }

    /// One start of both programs for one step. They end before the row does, also when it stops midway.
    private func solve(_ step: Int, _ body: (Stage) async throws -> Void) async throws {
        let stage = try Stage(step, folder: tempDir())
        do {
            try await stage.open()
            try await body(stage)
        } catch {
            await stage.end()
            throw error
        }
        await stage.end()
    }

    private func one(_ hits: [ProcessLabHit], _ what: String) throws -> ProcessLabHit {
        guard let hit = hits.first, hits.count == 1 else { throw Trouble(description: "\(what): \(hits.count) results, at \(Stage.hex(hits.map(\.at)))") }
        return hit
    }

    // MARK: the steps

    /// The points, and the copy that is only shown: two at most. The person takes the wrong one first.
    func testStep1ANumberYouCanSee() async throws {
        try await solve(1) { s in
            _ = try await s.first(.whole4, .exact, "100")
            try s.press("spend")
            let hits = try await s.next(.exact, "93")
            s.expect(hits, most: 2, s.places)
            guard hits.count == 2 else { throw Trouble(description: "no two results") }
            let points = try await s.keep(hits[0]), shown = try await s.keep(hits[1])
            try await s.change(shown, to: "1000")
            XCTAssertEqual(try s.look(), "no only-copy")
            try await s.change(points, to: "1000")
            XCTAssertEqual(try s.look(), "yes right")
        }
    }

    /// One: nothing else goes down, up and stays with the bar.
    func testStep2ANumberYouCannotSee() async throws {
        try await solve(2) { s in
            var hits = try await s.first(.whole4, .unknown), rounds = 0
            while s.session.count > 1, rounds < 5 {
                rounds += 1
                for (button, rule) in [("hit", RuleKind.down), ("rest", .up), ("nothing", .same)] {
                    try s.press(button)
                    hits = try await s.next(rule)
                }
            }
            s.expect(hits, most: 1, s.places)
            let bar = try await s.keep(one(hits, "the bar after \(rounds) rounds"))
            try await s.change(bar, to: "5000")
            XCTAssertEqual(try s.look(), "yes right")
        }
    }

    /// One each: 74.25 and 43.5 stand nowhere else as decimals. A decimal is searched for as it is shown, rounded.
    func testStep3Decimals() async throws {
        try await solve(3) { s in
            _ = try await s.first(.float, .exact, "72.5")
            try s.press("heat")
            var hits = try await s.next(.exact, "74.25")
            s.expect(hits, most: 1, [s.places[0]])
            let heat = try await s.keep(one(hits, "heat"))
            try await s.change(heat, to: "500")
            XCTAssertEqual(try s.look(), "no one-of-two")

            _ = try await s.first(.double, .exact, "41.25")
            // The button of the heat is not pressed again: it would take the change back.
            try s.press("fuel")
            hits = try await s.next(.exact, "43.5")
            s.expect(hits, most: 1, [s.places[1]])
            let fuel = try await s.keep(one(hits, "fuel"))
            try await s.change(heat, fuel, to: "500")
            XCTAssertEqual(try s.look(), "yes right")
        }
    }

    /// One: it is the only 60 that becomes 59. Held by the tool itself, ten times a second.
    func testStep4KeepItStill() async throws {
        try await solve(4) { s in
            _ = try await s.first(.whole4, .exact, "60")
            try await s.until("one of the results falls to 59") {
                _ = try s.look()
                return try await s.hits().contains { $0.now == "59" }
            }
            let hits = try await s.next(.exact, "59")
            s.expect(hits, most: 1, s.places)
            let air = try await s.keep(one(hits, "the air"))
            try await s.change(air, to: "60")
            try await s.hold(air)
            // Ten seconds of the program at least; when it was held up once, it counts anew.
            try await s.until("the program says done", seconds: 60) { try s.look().hasPrefix("yes") }
        }
    }

    /// One: the three stand together in one place only. One of the many others first.
    func testStep5ValuesThatStandTogether() async throws {
        try await solve(5) { s in
            let many = try await s.first(.whole4, .exact, "30"), at = Set(many.map(\.at)), apart = UInt64(16)
            // In the middle of a row of them: that is none of the three.
            guard let other = many.first(where: { at.contains($0.at - apart) && at.contains($0.at + apart) }) else { throw Trouble(description: "no row of 30s among \(many.count)") }
            let copy = try await s.keep(other)
            try await s.change(copy, to: "99")
            XCTAssertEqual(try s.look(), "no only-copy")

            let hits = try await s.first(.together, .exact, "4:12 4:30 4:7")
            s.expect(hits, most: 1, [s.places[0]])
            let group = try await s.keep(one(hits, "the three")), three = s.kept.list.children(of: group)
            guard three.count == 3 else { throw Trouble(description: "\(three.count) rows of the three") }
            try await s.change(three[1], to: "99")
            XCTAssertEqual(try s.look(), "yes right")
        }
    }

    /// Two: the sign, and its copy in the other form. #3590: each is kept from the results, as long as it was typed.
    func testStep6AText() async throws {
        try await solve(6) { s in
            let hits = try await s.first(.text, .exact, "closed")
            s.expect(hits, most: 2, s.places)
            for hit in hits { try await s.change(try await s.keep(hit), to: "opened") }
            XCTAssertEqual(try s.look(), "yes right")
        }
        // The long way: the copy first, then a longer word, for which the row has to be made longer.
        try await solve(6) { s in
            let hits = try await s.first(.text, .exact, "closed"), length = try XCTUnwrap(KeptLength(8))
            s.expect(hits, most: 2, s.places)
            guard hits.count == 2 else { throw Trouble(description: "no two results") }
            let copy = try await s.keep(hits[1])
            try await s.change(copy, to: "opened")
            XCTAssertEqual(try s.look(), "no only-copy")
            let sign = try await s.keep(hits[0])
            s.kept.change([sign], to: "opened!")
            XCTAssertEqual(s.kept.problem, KeptWords.miss(.longerThanRow))
            s.kept.setKind([sign], .text(.utf8, length, isEnded: true))
            try await s.change(sign, to: "opened!")
            XCTAssertEqual(try s.look(), "no wrong-end")
            try await s.change(sign, to: "opened")
            XCTAssertEqual(try s.look(), "yes right")
        }
    }

    /// Two: the coins and the second copy. Only one of them first, and the old number comes back.
    func testStep7AValueWithAGuard() async throws {
        try await solve(7) { s in
            let hits = try await s.first(.whole4, .exact, "184250")
            s.expect(hits, most: 2, s.places)
            guard hits.count == 2 else { throw Trouble(description: "no two results") }
            let coins = try await s.keep(hits[0]), second = try await s.keep(hits[1])
            try await s.change(coins, to: "9000")
            try s.press("check")
            XCTAssertEqual(try s.look(), "no one-of-two")
            let now = try await s.hits().map(\.now)
            XCTAssertEqual(now, ["184250", "184250"])
            try await s.change(coins, second, to: "9000")
            XCTAssertEqual(try s.look(), "no one-of-two", "only Check compares")
            try s.press("check")
            XCTAssertEqual(try s.look(), "yes right")
        }
    }

    /// The key is the only one of its number, and after Move it is found anew. Pointers: four at most each time, the planned one and old
    /// places on a stack, which lie higher than the values of the program. The row that follows both is held by the list, which looks
    /// where they lead, and by the tool, which writes.
    func testStep8AValueThatMoves() async throws {
        try await solve(8) { s in
            try s.press("move")
            let keys = try await s.first(.whole4, .exact, "731900")
            s.expect(keys, most: 1, [s.places[2]])
            func pointers(to address: UInt64) async throws -> [ProcessLabHit] { try await s.first(.whole8, .exact, PlaceText.hex(address), hex: true) }
            var hits = try await pointers(to: one(keys, "the key").at)
            s.expect(hits, most: 4, [s.places[1]])
            // An old place on a stack may hold the address too. Nothing points to that one: the person goes on to the next.
            let all = hits
            hits = []
            for hit in all where hits.isEmpty { hits = try await pointers(to: hit.at) }
            s.expect(hits, most: 4, [s.places[0]])
            guard let fixed = hits.min(by: { $0.at < $1.at }) else { throw Trouble(description: "nothing points to any of \(all.count) pointers") }

            let key = try await s.keep(fixed)
            guard let place = s.kept.list[key]?.data?.place, let way = KeptPath(words: ["+0", "+0"]), s.kept.setPlace([key], place, path: way) else {
                throw Trouble(description: "no row that follows pointers: \(s.kept.problem ?? "no word")")
            }
            s.kept.setKind([key], .number(.int32))
            s.kept.setShow([key], .usual)   // found by a search in hex, and kept so
            s.kept.onScreen = { [key] }     // no table here that says which rows are seen; only those are read
            s.kept.setOnScreen(true)        // the person sees where it leads before it is changed
            try await s.until("the row shows the key") { s.kept.list.text(of: key, locale: s.kept.locale) == "731900" }
            try await s.change(key, to: "777")
            try await s.hold(key)
            // One move that was missed ends the five: a Mac that stood still for two seconds. Then the person presses again.
            var presses = 0, said = "no not-held"
            while !said.hasPrefix("yes"), presses < 3 {
                presses += 1
                try s.press("move-five")
                try await s.until("the program says done or not held", seconds: 40) {
                    said = try s.look()
                    return said.hasPrefix("yes") || said == "no not-held" || said == "no broken"
                }
            }
            XCTAssertEqual(said, "yes right", "after \(presses) presses")
        }
    }

    /// Four: the energies, which go down in each round. Side by side in two groups one row tells the groups apart: the group number.
    func testStep9TwoGroups() async throws {
        try await solve(9) { s in
            var hits = try await s.first(.float, .between, "50", "100"), rounds = 0
            while rounds < 1 || s.session.count > 4, rounds < 6 {
                rounds += 1
                try s.press("round")
                hits = try await s.next(.down)
            }
            s.expect(hits, most: 4, s.places.map { $0 + 8 })
            guard hits.count == 4 else { throw Trouble(description: "\(hits.count) energies after \(rounds) rounds") }

            let figures = ProcessLabStructures(session: s.session)
            defer { figures.close() }
            figures.keep = { !s.kept.add($0).isEmpty }
            (figures.isVisible, figures.isFront) = (true, true)
            await figures.open(hits.map(\.at))?.value
            guard figures.root != nil, figures.objects.count == 4 else { throw Trouble(description: "no structure: \(figures.note ?? "no word")") }
            // Yours are the first two.
            figures.ask(.newGroup(figures.objects[2].id))
            figures.enterForm()
            guard let other = figures.groups.last?.id, figures.groups.count == 2 else { throw Trouble(description: "no second group") }
            figures.move(figures.objects[3].id, to: other)
            figures.show(0..<200)
            figures.switchDifferences()
            try await s.until("only the rows that differ") { figures.filtered != nil }
            let rows = (0..<figures.fieldRows).compactMap { n in figures.row(n).map { (n, $0) } }
            let apart = rows.filter { row in figures.objects.allSatisfy { figures.cell(row.1, $0).mark == .between } }
            XCTAssertGreaterThan(rows.count, 1, "there is something to think about")
            guard let number = apart.first, apart.count == 1 else { throw Trouble(description: "\(apart.count) of \(rows.count) rows tell the groups apart") }
            XCTAssertEqual(figures.objects.map { figures.cell(number.1, $0).text }, ["1", "1", "2", "2"])

            let before = s.kept.list.children(of: nil).count
            await figures.keepIt(number.0, figures.objects[2].id)?.value
            guard let third = s.kept.list.children(of: nil).last, s.kept.list.children(of: nil).count == before + 1 else { throw Trouble(description: "not kept: \(figures.note ?? "no word")") }
            try await s.change(third, to: "1")
            XCTAssertEqual(try s.look(), "yes right")
        }
    }
}
