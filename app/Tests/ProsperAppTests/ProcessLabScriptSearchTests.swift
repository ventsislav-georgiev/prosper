import Foundation
@testable import LuaRuntime
@testable import ProcessMemoryCore
@testable import ProsperApp
import StatsCore
import XCTest

/// #3593: a made-up search for scripts. It finds what the row puts in, at once or when the row says so.
@MainActor
final class ScriptMadeSeeker: ProcessLabScriptSeeker {
    /// What the whole lab does now; two scripts share it.
    final class Lab { var work: ProcessLabScriptSearchNot.Work? }

    let lab: Lab
    /// What each search finds in turn; the last one again and again.
    var finds: [[MemoryRow]] = [ScriptMadeSeeker.hundreds(3)]
    /// A search waits for `finish`, a question for `letGo`.
    var isHeld = false, holdsQuestions = false
    /// In place of the end that it would have.
    var says: ProcessLabScriptSought<Int>?, saysRows: ProcessLabScriptSought<[MemoryRow]>?, saysBack: ProcessLabScriptSought<Int>?
    private(set) var asked: [MemorySearch] = [], firsts: [Bool] = [], pages: [[Int]] = [], backs = 0, cancels = 0, drops = 0
    private(set) var steps: [[MemoryRow]] = []
    private var ended: (@MainActor (ProcessLabScriptSought<Int>) -> Void)?, waiting: [CheckedContinuation<Void, Never>] = []

    init(_ lab: Lab = Lab()) { self.lab = lab }

    static func row(_ address: UInt64, _ bytes: [UInt8]?, _ form: TextForm? = nil) -> MemoryRow { MemoryRow(address: address, old: bytes ?? [0], now: bytes, form: form) }
    static func hundreds(_ count: Int) -> [MemoryRow] { (0..<count).map { row(0x1000 + UInt64($0) * 4, [100, 0, 0, 0]) } }

    var isSearching: Bool { ended != nil }
    var isAsked: Bool { !waiting.isEmpty }

    func begin(_ search: MemorySearch, isFirst: Bool, _ ended: @escaping @MainActor (ProcessLabScriptSought<Int>) -> Void) {
        asked.append(search)
        firsts.append(isFirst)
        if let work = lab.work { return ended(.not(.busy(work))) }
        lab.work = .search
        self.ended = ended
        if !isHeld { finish() }
    }
    /// The end of the search that runs. It can come long after the script's.
    func finish(_ end: ProcessLabScriptSought<Int>? = nil) {
        guard let ended else { return }
        (self.ended, lab.work) = (nil, nil)
        if let end = end ?? says { return ended(end) }
        let found = finds.count > 1 ? finds.removeFirst() : finds.first ?? []
        steps = firsts.last == true ? [found] : steps + [found]
        ended(.done(found.count))
    }
    func letGo() {
        let all = waiting
        (waiting, holdsQuestions) = ([], false)
        all.forEach { $0.resume() }
    }
    private func hold() async { if holdsQuestions { await withCheckedContinuation { waiting.append($0) } } }

    /// More than it was asked for, as no tool should answer.
    func rows(from: Int, most: Int) async -> ProcessLabScriptSought<[MemoryRow]> {
        pages.append([from, most])
        await hold()
        return saysRows ?? .done(Array((steps.last ?? []).dropFirst(from).prefix(most + 5)))
    }
    func stepBack() async -> ProcessLabScriptSought<Int> {
        backs += 1
        await hold()
        if let saysBack { return saysBack }
        _ = steps.popLast()
        return .done(steps.last?.count ?? 0)
    }
    func cancel() { cancels += 1 }
    func drop() { drops += 1 }
}

@MainActor
final class ProcessLabScriptSearchTests: XCTestCase {
    @MainActor private final class Rig {
        let world = ScriptMadeWorld(), seeker: ScriptMadeSeeker, seen = ScriptSeen()
        var runner: ProcessLabScriptRunner?

        init(_ lab: ScriptMadeSeeker.Lab = .init(), isThere: Bool = true, time: @escaping @MainActor () -> any ProcessLabScriptTime = { ScriptHandTime() }) {
            seeker = ScriptMadeSeeker(lab)
            if isThere { world.seeker = seeker }
            let seen = seen, note = ProcessLabScriptCall(name: "note", help: "", example: "", work: .host { lua, _ in seen.note(lua.stringArgument(1) ?? "none"); return .values(0) })
            runner = ProcessLabScriptRunner(calls: ProcessLabScriptCall.basic + ProcessLabScriptCall.reading(world) + ProcessLabScriptCall.searching(world) + [note], world: world,
                                            limits: .init(round: .seconds(3_600)), places: ProcessLabScriptPlaces(), time: time)
        }
        var state: ProcessLabScriptState? { runner?.state }
        var lines: [String] { runner.map { Array($0.output.lines) } ?? [] }
        func start(_ text: String, file: StaticString = #filePath, line: UInt = #line) { XCTAssertNil(runner?.start(text, name: "Coins"), file: file, line: line) }
        func end(file: StaticString = #filePath, line: UInt = #line) async { await until("the end", file: file, line: line) { self.state?.isActive != true } }
        /// The lines of a whole run; its fault is the last one.
        @discardableResult
        func play(_ text: String, file: StaticString = #filePath, line: UInt = #line) async -> [String] {
            start(text, file: file, line: line)
            await end(file: file, line: line)
            guard case .failed(let fault)? = state else { return lines }
            return lines + ["\(fault.line.map { "\($0)" } ?? "-"): \(fault.sentence)"]
        }
    }

    private func settle() async { for _ in 0..<20 { await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } } } }
    private static let busy = "A search is running in Process Lab."
    private static let none = "There are no results: search.first comes first."

    // MARK: the calls

    func testTheHelpHasTheCallsAndItsExamplesRun() async {
        let calls = ProcessLabScriptCall.searching(ScriptMadeWorld())
        XCTAssertEqual(calls.map(\.name), ["search.first", "search.next", "search.undo", "search.new", "search.count", "search.results", "findbytes"])
        for call in calls {
            XCTAssertTrue(call.help.hasPrefix(call.name + "("), call.name)
            XCTAssertFalse(call.help.contains("\n"), call.name)
            XCTAssertTrue(call.example.contains(call.name + "("), call.name)
            let rig = Rig(), lines = await rig.play(call.example)
            XCTAssertEqual(rig.state, .ended, "\(call.name) \(lines)")
            XCTAssertFalse(lines.isEmpty, call.name)
            XCTAssertFalse(lines.contains { $0.hasPrefix("nil") }, "\(call.name) \(lines)")
        }
    }

    /// Kind, rule, texts and marks of one search, as the tool gets them.
    private func words(_ search: MemorySearch) -> String {
        let rule = search.rule, kind = if case .number(let type) = rule.subject { type.rawValue } else { "\(rule.subject)" }
        return [kind, rule.kind.rawValue, search.first, search.second, "\(search.step ?? 0)"].joined(separator: "|") + (rule.isNot ? "|not" : "") + (rule.isPercent ? "|percent" : "") + (search.ignoresCase ? "|case" : "")
    }

    func testWhatAFirstSearchLooksFor() async {
        let rows: [(options: String, is: String)] = [
            ("{value = 100}", "int32|exact|100||4"), ("{value = 3.0}", "int32|exact|3||4"), ("{type = 'uint8', rule = 'more', value = 200}", "uint8|more|200||1"),
            ("{rule = 'less', value = -5, isnot = true}", "int32|less|-5||4|not"), ("{rule = 'between', value = 1, value2 = 9, everybyte = true}", "int32|between|1|9|1"),
            ("{rule = 'unknown'}", "int32|unknown|||4"), ("{formula = 'value > 5'}", "int32|formula|value > 5||4"), ("{type = 'address', value = 4096}", "uint64|exact|4096||8"),
            ("{type = 'float', value = 12.5}", "float|exact|12.5||4"), ("{type = 'float', value = 0.10000000149011612}", "float|exact|0.1||4"), ("{type = 'double', value = 12}", "double|exact|12||8"),
            ("{text = 'Gold'}", "text|exact|Gold||1"), ("{text = 'Gold', ignorecase = true}", "text|exact|Gold||1|case"), ("{text = 'Hi', form = 'utf16'}", "bytes|exact|48 00 69 00||1"),
            ("{text = '\u{e9}', form = 'utf8'}", "bytes|exact|C3 A9||1"), ("{bytes = '48 8B ?? 05'}", "bytes|exact|48 8B ?? 05||1"),
            // Every digit, at both ends.
            ("{type = 'int64', value = math.mininteger}", "int64|exact|-9223372036854775808||8"), ("{type = 'int64', value = math.maxinteger}", "int64|exact|9223372036854775807||8"),
            ("{type = 'int64', value = 9007199254740993}", "int64|exact|9007199254740993||8"), ("{type = 'uint64', value = -1}", "uint64|exact|18446744073709551615||8"),
            ("{type = 'uint64', value = math.mininteger}", "uint64|exact|9223372036854775808||8"),
        ]
        for row in rows {
            let rig = Rig(), lines = await rig.play("print(search.first(\(row.options)))")
            XCTAssertEqual(lines, ["3"], row.options)
            XCTAssertEqual(rig.seeker.asked.map(words), [row.is], row.options)
            XCTAssertEqual(rig.seeker.firsts, [true], row.options)
        }
    }

    func testANextSearchKeepsTheKindAndComparesWithTheOneBefore() async {
        let rows: [(first: String, next: String, is: String)] = [
            ("{rule = 'unknown'}", "{rule = 'changed'}", "int32|changed|||4"), ("{value = 1}", "{rule = 'same'}", "int32|same|||4"), ("{value = 1}", "{rule = 'up'}", "int32|up|||4"),
            ("{value = 1}", "{rule = 'down', isnot = true}", "int32|down|||4|not"), ("{type = 'uint64', value = 1}", "{type = 'uint64', rule = 'upby', value = -1}", "uint64|upBy|18446744073709551615||8"),
            ("{value = 1}", "{rule = 'downby', value = 12.5, percent = true}", "int32|downBy|12.5||4|percent"), ("{value = 1}", "{rule = 'between', value = 5, value2 = 10, percent = true}", "int32|between|5|10|4|percent"),
            ("{value = 1}", "{formula = 'value > before'}", "int32|formula|value > before||4"), ("{text = 'Gold'}", "{rule = 'changed'}", "text|changed|||1"), ("{text = 'Gold'}", "{text = 'Iron', isnot = true}", "text|exact|Iron||1|not"),
            ("{text = 'Hi', form = 'utf16'}", "{text = 'Ho'}", "bytes|exact|48 00 6F 00||1"), ("{bytes = '4?'}", "{rule = 'same'}", "bytes|same|||1"),
        ]
        for row in rows {
            let rig = Rig()
            rig.seeker.finds = [ScriptMadeSeeker.hundreds(3), ScriptMadeSeeker.hundreds(2)]
            let lines = await rig.play("print(search.first(\(row.first)), search.next(\(row.next)), search.count())")
            XCTAssertEqual(lines, ["3\t2\t2"], row.next)
            XCTAssertEqual(rig.seeker.asked.last.map(words), row.is, row.next)
            XCTAssertEqual(rig.seeker.firsts, [true, false], row.next)
        }
    }

    func testWhereASearchLooks() async {
        func pages(_ body: (inout RegionFilter) -> Void = { _ in }, of base: RegionFilter = .usual) -> RegionFilter { var all = base; body(&all); return all }
        let rows: [(call: String, range: ScanRange, pages: RegionFilter)] = [
            ("search.first({value = 1})", .all, .usual), ("search.first({value = 1, library = 'libOne.dylib'})", ScanRange(start: 0x9000, end: 0x9100), .usual),
            ("search.first({value = 1, library = 'program', memory = 'all'})", ScanRange(start: 0x1000, end: 0x3000), .all),
            ("search.first({value = 1, from = 0x2000, to = -1})", ScanRange(start: 0x2000, end: .max), .usual), ("search.first({value = 1, to = 0x2000})", ScanRange(start: 0, end: 0x2000), .usual),
            ("search.first({value = 1, writable = false, executable = true, copied = 'either', changedonly = true})", .all, pages { ($0.writable, $0.executable, $0.changedOnly) = (.mustNot, .must, true) }),
            ("search.first({value = 1, memory = 'all', copied = false})", .all, pages({ $0.copied = .mustNot }, of: .all)),
            ("findbytes('48')", .all, pages { $0.writable = .either }), ("findbytes('48', {memory = 'usual'})", .all, .usual),
        ]
        for row in rows {
            let rig = Rig()
            await rig.play(row.call)
            XCTAssertEqual(rig.state, .ended, row.call)
            XCTAssertEqual(rig.seeker.asked.map(\.area), [ScanArea(range: row.range, pages: row.pages)], row.call)
        }
        let rig = Rig()
        await rig.play("search.first({value = 1, to = 0x2000, everybyte = true}) search.next({value = 2})")
        XCTAssertEqual(rig.seeker.asked.map(\.area.range.end), [0x2000, 0x2000])
        XCTAssertEqual(rig.seeker.asked.map(\.step), [1, 1])
        let lines = await rig.play("print(search.first({value = 1, library = 'none'}))\nprint(search.first({value = 1, library = 'lib'}))")
        XCTAssertEqual(lines, ["nil\tNo library with this name is loaded.", "nil\tNo library with this name is loaded."])
        rig.world.entries = nil
        let coming = await rig.play("print(search.first({value = 1, library = 'lib'}))")
        XCTAssertEqual(coming, ["nil\tThe libraries are still being read."])
    }

    func testAWrongOptionIsAnErrorInItsLineAndNothingIsSearched() async {
        let rows: [(call: String, needs: String)] = [
            ("search.first(5)", "needs its options as a table"), ("search.first('x')", "needs its options as a table"), ("search.first({})", "a whole number from -2,147,483,648 to 2,147,483,647 as its value beside the rule exact"),
            ("search.first({1})", "has no option of this name"), ("search.first({vallue = 1})", "has no option \u{201C}vallue\u{201D}. It has type, rule, value"), ("search.first({value = 1, percent = true})", "has no option \u{201C}percent\u{201D}"),
            ("search.first({type = 'int', value = 1})", "needs a type that there is: int8"), ("search.first({type = 5, value = 1})", "needs a text as its type"), ("search.first({value = '5'})", "needs a whole number from"),
            ("search.first({value = 1.5})", "needs a whole number from"), ("search.first({type = 'uint8', value = 256})", "needs a whole number from 0 to 255 as its value"), ("search.first({type = 'uint8', value = -1})", "needs a whole number from 0 to 255"),
            ("search.first({value = 2147483648})", "needs a whole number from"), ("search.first({type = 'float', value = 1e300})", "needs a number that fits into a float"), ("search.first({type = 'double', value = 0/0})", "needs a number that fits into a double"),
            ("search.first({type = 'double', value = 9007199254740993})", "needs a number that fits into a double"), ("search.first({type = 'float', value = 1e-300})", "neither too large nor too close to zero"),
            ("search.first({rule = 'same'})", "needs one of these as its rule: exact, more, less, between, unknown, formula"), ("search.first({rule = 'between', value = 1})", "as its value2 beside the rule between"),
            ("search.first({value = 1, value2 = 2})", "takes no value2 beside the rule exact"), ("search.first({rule = 'unknown', value = 1})", "takes no value beside the rule unknown"), ("search.first({rule = 'unknown', isnot = true})", "takes no isnot beside the rule unknown"),
            ("search.first({value = 1, isnot = 1})", "needs true or false as its isnot"), ("search.first({value = 1, text = 'a'})", "one of value, text, bytes and formula"), ("search.first({text = 'a', type = 'int8'})", "no type beside a text"),
            ("search.first({text = ''})", "a text of 1 to 256 characters"), ("search.first({text = ('a'):rep(257)})", "256 is the most"), ("search.first({text = ('a'):rep(129), form = 'utf16'})", "a text of 256 bytes at most beside form"),
            ("search.first({text = 'a\\0b'})", "needs a text of 1 to 256 characters as its text"), ("search.first({text = 'a', form = 'utf8', ignorecase = true})", "takes no form beside ignorecase"), ("search.first({text = 'a', form = 'x'})", "\"utf8\" or \"utf16\" as its form"),
            ("search.first({value = 1, ignorecase = true})", "needs a text beside form and ignorecase"), ("search.first({text = 'a', everybyte = true})", "takes everybyte only beside a number"), ("search.first({text = 'a', rule = 'more'})", "needs one of these as its rule beside a text or bytes: exact"),
            ("search.first({bytes = ''})", "bytes in hex"), ("search.first({bytes = '4G'})", "character 2 is no part of a byte"), ("search.first({bytes = '4'})", "character 1 is only half a byte"), ("search.first({bytes = '??'})", "and not only gaps"),
            ("search.first({bytes = ('00 '):rep(257)})", "256 is the most"), ("search.first({formula = 'value >'})", "needs a formula that can be read. Character"), ("search.first({formula = 'value > before'})", "has nothing before it"), ("search.first({rule = 'formula'})", "needs a formula, such as"),
            ("search.first({value = 1, memory = 'some'})", "\"usual\" or \"all\" as its memory"), ("search.first({value = 1, writable = 'yes'})", "true, false or \"either\" as its writable"), ("search.first({value = 1, from = '10'})", "needs an address as a whole number in from"),
            ("search.first({value = 1, from = 9, to = 9})", "an address in to that comes after"), ("search.first({value = 1, library = 'libOne.dylib', to = 9})", "library, or from and to, and not both"), ("search.first({value = 1, library = ' '})", "the name of a library"),
            ("findbytes()", "bytes in hex"), ("findbytes(48)", "bytes in hex"), ("findbytes('zz')", "character 1 is no part of a byte"), ("findbytes('48\\0')", "bytes in hex"), ("findbytes('48', 5)", "needs its options as a table, such as {library"), ("findbytes('48', {value = 1})", "has no option \u{201C}value\u{201D}"),
            ("search.results(0)", "needs the number of a result, 1 for the first"), ("search.results('a')", "needs the number of a result"), ("search.results(1, 1001)", "needs a number of results from 1 to 1,000"), ("search.results(1, 0)", "needs a number of results from 1 to 1,000"),
        ]
        for row in rows {
            let rig = Rig(), lines = await rig.play("print('a')\n\(row.call)\nprint('b')")
            XCTAssertEqual(lines.count, 2, "\(row.call) \(lines)")
            XCTAssertTrue(lines.last?.hasPrefix("2: " + (row.call.prefix { $0 != "(" })) == true && lines.last?.contains(row.needs) == true, "\(row.call) \(lines)")
            XCTAssertEqual(rig.seeker.asked.count, 0, row.call)
            XCTAssertEqual(rig.seeker.drops, 0, row.call)
        }
        let next: [(first: String, next: String, needs: String)] = [
            ("{value = 1}", "{rule = 'unknown'}", "needs one of these as its rule: exact, more, less, between, same, changed, up, down, upby, downby, formula"), ("{value = 1}", "{type = 'int8', value = 1}", "a number of the type int32"), ("{value = 1}", "{text = 'a'}", "a number of the type int32"),
            ("{value = 1}", "{library = 'x', value = 1}", "has no option \u{201C}library\u{201D}"), ("{value = 1}", "{rule = 'same', value = 1}", "takes no value beside the rule same"), ("{value = 1}", "{value = 1, percent = true}", "takes percent only beside"),
            ("{value = 1}", "{rule = 'upby', value = -5, percent = true}", "a value that is not below zero"), ("{text = 'a'}", "{value = 1}", "a text in both forms"), ("{text = 'a', form = 'utf8'}", "{text = 'a', form = 'utf16'}", "a text in utf8"), ("{text = 'a'}", "{rule = 'up'}", "exact, same, changed"),
            ("{bytes = '48'}", "{text = 'a'}", "looked for: bytes"), ("{bytes = '48'}", "{rule = 'same', isnot = true}", "takes no isnot beside"),
        ]
        for row in next {
            let rig = Rig(), lines = await rig.play("search.first(\(row.first))\nsearch.next(\(row.next))")
            XCTAssertTrue(lines.last?.hasPrefix("2: search.next ") == true && lines.last?.contains(row.needs) == true, "\(row.next) \(lines)")
            XCTAssertEqual(rig.seeker.asked.count, 1, row.next)
        }
    }

    func testAnErrorCanBeCaughtAndACallThatNeedsItsAnswerAtOnceIsRefused() async {
        let rig = Rig(), lines = await rig.play("""
            print(pcall(search.first, {value = 'x'}))
            print(pcall(search.first, {value = 1}))
            table.sort({1, 2}, function() search.first({value = 1}) end)
            """)
        XCTAssertEqual(lines.count, 3, "\(lines)")
        XCTAssertTrue(lines.first?.hasPrefix("false\t") == true, "\(lines)")
        XCTAssertEqual(lines.dropFirst().first, "true\t3")
        XCTAssertEqual(lines.last, "3: search.first cannot be used in a function that is given to table.sort, string.gsub or another call that needs its answer at once.")
    }

    // MARK: the results

    func testResultsComeInPagesOfAThousandAtMost() async {
        let rig = Rig()
        rig.seeker.finds = [ScriptMadeSeeker.hundreds(2_500)]
        let lines = await rig.play("""
            print(search.first({value = 100}))
            print(#search.results(), #search.results(2001), #search.results(3, 2), #search.results(2501), #search.results(math.maxinteger))
            local one = search.results(3, 2)[1]
            print(hex(one.address), one.value)
            """)
        XCTAssertEqual(lines, ["2500", "1000\t500\t2\t0\t0", "0x1008\t100"])
        XCTAssertEqual(rig.seeker.pages, [[0, 1_000], [2_000, 1_000], [2, 2], [2, 2]])
    }

    func testTheValueOfNowOfEachKindWithAllItsDigits() async {
        typealias Made = ScriptMadeSeeker
        let rows: [(first: String, row: MemoryRow, is: String)] = [
            ("{type = 'int64', value = 1}", Made.row(.max, [1, 0, 0, 0, 0, 0, 32, 0]), "0xFFFFFFFFFFFFFFFF\t9007199254740993"), ("{type = 'int64', value = 1}", Made.row(1, [0, 0, 0, 0, 0, 0, 0, 128]), "0x1\t-9223372036854775808"),
            ("{type = 'uint64', value = 1}", Made.row(1, [UInt8](repeating: 255, count: 8)), "0x1\t-1"), ("{value = 1}", Made.row(1, nil), "0x1\tnil"), ("{value = 1}", Made.row(1, [1]), "0x1\tnil"),
            ("{text = 'Hi'}", Made.row(1, [72, 0, 105, 0], .utf16), "0x1\tHi"), ("{text = 'Hi'}", Made.row(1, [72, 105], .utf8), "0x1\tHi"), ("{text = 'Hi', form = 'utf16'}", Made.row(1, [72, 0, 105, 0]), "0x1\tHi"), ("{bytes = '4?'}", Made.row(1, [0x4A, 0]), "0x1\t4A 00"),
        ]
        for row in rows {
            let rig = Rig()
            rig.seeker.finds = [[row.row]]
            let lines = await rig.play("search.first(\(row.first)) local one = search.results()[1] print(hex(one.address), one.value)")
            XCTAssertEqual(lines, [row.is], row.first)
        }
    }

    func testUndoNewAndCount() async {
        let rig = Rig()
        rig.seeker.finds = [ScriptMadeSeeker.hundreds(3), ScriptMadeSeeker.hundreds(2), ScriptMadeSeeker.hundreds(1)]
        let lines = await rig.play("""
            print(search.count())
            print(search.undo())
            print(search.results())
            print(search.next({value = 1}))
            print(search.first({value = 1}))
            print(search.undo())
            print(search.next({value = 1}), search.undo(), search.count(), #search.results())
            print(search.undo())
            print(search.new(), search.new())
            print(search.count())
            print(search.first({value = 1}))
            """)
        let back = "nil\tThere is no search to go back to: one step is kept, after search.next."
        XCTAssertEqual(lines, ["nil\t\(Self.none)", "nil\t\(Self.none)", "nil\t\(Self.none)", "nil\t\(Self.none)", "3", back, "2\t3\t3\t3", back, "true\ttrue", "nil\t\(Self.none)", "1"])
        XCTAssertEqual(rig.seeker.backs, 1)
        XCTAssertEqual(rig.seeker.drops, 2, "once by new and once by the end")
    }

    func testFindBytesGivesThePlacesAndSaysThatThereAreMore() async {
        let rig = Rig()
        rig.seeker.finds = [ScriptMadeSeeker.hundreds(2), ScriptMadeSeeker.hundreds(1_200), []]
        let lines = await rig.play("""
            local all, more = findbytes('4? 8b * 05')
            print(#all, hex(all[2]), more)
            all, more = findbytes('48')
            print(#all, more, search.count(), #search.results(1001))
            print(#findbytes('48'))
            """)
        XCTAssertEqual(lines, ["2\t0x1004\tnil", "1000\tThere are more: these are the first 1,000 of 1,200. search.results gives the others.\t1200\t200", "0"])
        XCTAssertEqual(rig.seeker.asked.first.map(words), "bytes|exact|4? 8b * 05||1")
    }

    // MARK: waiting

    func testAScriptWaitsAtItsLineAndItsEveryGoesOn() async {
        let rig = Rig()
        rig.seeker.isHeld = true
        rig.start("""
            every(20, function() note('round') return not done end)
            note('before')
            local found = search.first({value = 1})
            done = true
            print('found', found)
            """)
        await until("three rounds while it searches") { rig.seeker.isSearching && rig.seen.notes.filter { $0 == "round" }.count >= 3 }
        XCTAssertEqual(rig.lines, [])
        rig.seeker.finish()
        await rig.end()
        XCTAssertEqual(rig.lines, ["found\t3"])
        XCTAssertEqual(rig.state, .ended)
    }

    func testTheEndOfASearchWakesAScriptOnTheRealClock() async {
        let rig = Rig(time: { ProcessLabScriptLiveTime() })
        rig.seeker.isHeld = true
        rig.start("print(search.first({value = 1}))")
        await until("it waits") { rig.seeker.isSearching && rig.state == .waiting }
        rig.seeker.finish()
        await rig.end()
        XCTAssertEqual(rig.lines, ["3"])
        rig.start("search.first({value = 1}) print('after')")
        await until("it searches") { rig.seeker.isSearching }
        rig.runner?.stop()
        await rig.end()
        XCTAssertTrue(rig.seeker.isSearching, "the script did not wait for the search")
        XCTAssertEqual(rig.lines, [])
    }

    func testOneScriptSearchesOnceAtATime() async {
        let two = Rig()
        two.seeker.isHeld = true
        two.start("""
            every(20, function()
              wait(1)
              print(search.first({value = 2}))
              print(search.next({value = 2}))
              print(search.count())
              print(search.new())
              print(search.results())
              print(search.undo())
              note('asked')
              return false
            end)
            print(search.first({value = 1}))
            """)
        await until("the others were asked") { two.seen.notes == ["asked"] }
        two.seeker.finish()
        await two.end()
        let own = "nil\tThis script is searching already: wait until that search ends."
        XCTAssertEqual(two.lines, [own, own, own, own, own, own, "3"])
        XCTAssertEqual(two.seeker.asked.count, 1)
        XCTAssertEqual(two.seeker.drops, 1)
    }

    // MARK: refusals

    func testWhileSomethingElseRunsItIsRefusedAtOnceAndNoTabIsNamed() async {
        let lab = ScriptMadeSeeker.Lab()
        for (work, sentence) in [(ProcessLabScriptSearchNot.Work.search, Self.busy), (.map, "A map of the pointers is being made in Process Lab."), (.paths, "Process Lab is looking for the ways to an address."), (.texts, "Process Lab is looking for texts.")] {
            let rig = Rig(lab)
            lab.work = work
            let lines = await rig.play("print(search.first({value = 1}))\nprint(findbytes('48'))\nprint(search.count())")
            XCTAssertEqual(lines, ["nil\t\(sentence)", "nil\t\(sentence)", "nil\t\(Self.none)"])
            XCTAssertEqual(rig.seeker.drops, 0, "nothing was made")
        }
    }

    func testEachReasonIsASentenceWithoutANumberOfASet() async {
        let rows: [(why: ProcessLabScriptSearchNot, is: String)] = [
            (.full(.disk, found: 12_345), "The results need more room on the disk than scripts may use. There were 12,345 by then. Look for something rarer, or in a smaller part of memory."),
            (.full(.memory, found: nil), "The results need more memory than scripts may use. Look for something rarer, or in a smaller part of memory."),
            (.full(.freeSpace, found: nil), "There is not enough free space on the disk for the results. Look for something rarer, or in a smaller part of memory."),
            (.tooMany(limit: 1_000), "There are more than 1,000 results. Look for something rarer."), (.unreadable, "The memory of the program could not be read."), (.noFile, "The results could not be kept on the disk."),
            (.cancelled, "The search was cancelled."), (.crowded, "Process Lab has too much to do now. Try it again later."), (.cannotPause, "The program could not be paused for the search."), (.refused, "This search cannot be made."),
        ]
        for row in rows {
            let rig = Rig()
            rig.seeker.says = .not(row.why)
            let lines = await rig.play("print(search.first({value = 1}))")
            XCTAssertEqual(lines, ["nil\t\(row.is)"])
        }
    }

    func testWhatWasThereStaysAfterARefusalAndAfterANextSearchThatStopped() async {
        for (why, call, stays) in [(ProcessLabScriptSearchNot.busy(.search), "first", true), (.full(.disk, found: nil), "first", false), (.full(.disk, found: nil), "next", true), (.busy(.map), "next", true)] {
            let rig = Rig()
            rig.seeker.isHeld = true
            rig.start("search.first({value = 1}) search.\(call)({value = 1}) print((search.count()))")
            await until("the first") { rig.seeker.isSearching }
            rig.seeker.finish()
            await until("the second") { rig.seeker.isSearching }
            rig.seeker.finish(.not(why))
            await rig.end()
            XCTAssertEqual(rig.lines, [stays ? "3" : "nil"], "\(call) \(why)")
            XCTAssertEqual(rig.seeker.drops, 1, "\(call) \(why)")
        }
    }

    func testAQuestionAboutTheResultsCanBeRefusedToo() async {
        let rig = Rig()
        (rig.seeker.saysRows, rig.seeker.saysBack) = (.not(.crowded), .not(.busy(.search)))
        let lines = await rig.play("search.first({value = 1}) search.next({value = 1})\nprint(search.results())\nprint(search.undo())\nprint(search.count())\nprint(findbytes('48'))")
        XCTAssertEqual(lines, ["nil\tProcess Lab has too much to do now. Try it again later.", "nil\t\(Self.busy)", "3", "nil\tProcess Lab has too much to do now. Try it again later."])
        rig.seeker.saysRows = .gone
        let gone = await rig.play("search.first({value = 1})\nsearch.results()")
        XCTAssertEqual(gone, ["2: \(ProcessLabScriptWords.gone)"])
    }

    func testAsLongAsNobodySearchesEachCallSaysSo() async {
        let rig = Rig(isThere: false)
        for call in ["search.first({value = 1})", "search.next({value = 1})", "search.undo()", "search.new()", "search.count()", "search.results()", "findbytes('48')"] {
            let lines = await rig.play("print(\(call))")
            XCTAssertEqual(lines, ["nil\tScripts cannot search yet."], call)
        }
    }

    // MARK: the end

    private enum Ending: CaseIterable { case stop, end, other, drop }
    private func bring(_ ending: Ending, _ rig: Rig) {
        switch ending {
        case .stop: rig.runner?.stop()
        case .end:
            rig.world.program = nil
            rig.world.onEnd()
        case .other:
            rig.world.program = ProcessIdentity(pid: 7, startSeconds: 11, startMicroseconds: 0)
            rig.world.onEnd()
        case .drop: rig.runner = nil
        }
    }
    private func word(_ ending: Ending) -> ProcessLabScriptState? { ending == .drop ? nil : ending == .stop ? .stopped : .programEnded }

    func testEachEndCancelsTheSearchAndALateAnswerGoesNowhere() async {
        for (before, call) in [("", "search.first({value = 1})"), ("search.first({value = 1}) ", "search.next({value = 1})"), ("", "findbytes('48')")] {
            for ending in Ending.allCases {
                let rig = Rig()
                rig.seeker.isHeld = true
                rig.start("\(before)pcall(function() \(call) end) print('after') show(1)")
                await until("the search") { rig.seeker.isSearching }
                if !before.isEmpty {
                    rig.seeker.finish()
                    await until("the next search") { rig.seeker.isSearching }
                }
                bring(ending, rig)
                XCTAssertEqual(rig.seeker.drops, ending == .drop ? rig.seeker.drops : 1, "\(call) \(ending): in the same call")
                await until("the end of the run") { rig.world.ends == 1 }
                XCTAssertTrue(rig.seeker.isSearching, "the run did not wait for it")
                XCTAssertEqual(rig.seeker.cancels, 1, "\(call) \(ending)")
                rig.seeker.finish(ending == .stop ? .not(.cancelled) : nil)
                await settle()
                XCTAssertEqual(rig.state, word(ending), call)
                XCTAssertEqual(rig.lines, [], call)
                XCTAssertEqual(rig.world.shown, [], call)
                XCTAssertEqual(rig.seeker.pages.count, 0, call)
                XCTAssertEqual(rig.seeker.drops, 1, "\(call) \(ending)")
            }
        }
    }

    func testEachEndWhileResultsAreReadOrNothingIsAsked() async {
        for call in ["search.results()", "search.undo()", "wait(1000000000)"] {
            for ending in Ending.allCases {
                let rig = Rig(time: { ScriptHandTime(holds: true) })
                rig.seeker.holdsQuestions = true
                rig.start("search.first({value = 1}) search.next({value = 1}) note('there') pcall(function() \(call) end) print('after') show(1)")
                await until("it stands there") { rig.seen.notes == ["there"] && (call.hasPrefix("wait") || rig.seeker.isAsked) }
                bring(ending, rig)
                await until("the end of the run") { rig.world.ends == 1 }
                rig.seeker.letGo()
                await settle()
                XCTAssertEqual(rig.state, word(ending), call)
                XCTAssertEqual(rig.lines, [], call)
                XCTAssertEqual(rig.world.shown, [], call)
                XCTAssertEqual(rig.seeker.cancels, 0, call)
                XCTAssertEqual(rig.seeker.drops, 1, call)
            }
        }
    }

    func testARunThatIsOverBeginsNothingAndHearsNothing() async {
        let seeker = ScriptMadeSeeker(), search = ProcessLabScriptSearch(seeker)
        seeker.isHeld = true
        let asked = ProcessLabScriptSearch.Asked(search: MemorySearch(try! ScanRule(.exact, type: .int32, text: "1"), step: 4, area: ScanArea(), first: "1"), kind: .number(.type(.int32)), isFirst: true)
        var ends = 0
        search.begin(asked) { _ in ends += 1 }
        search.end()
        search.end()
        seeker.finish()
        XCTAssertEqual(ends, 0)
        XCTAssertTrue(search.there == nil)
        search.begin(asked) { if case .gone = $0 { ends += 10 } }
        XCTAssertEqual(ends, 10)
        XCTAssertEqual([seeker.asked.count, seeker.cancels, seeker.drops], [1, 1, 1])
    }

    func testTwoScriptsHaveTheirOwnResultsAndDoNotWaitForEachOther() async {
        let lab = ScriptMadeSeeker.Lab(), one = Rig(lab), two = Rig(lab)
        one.seeker.isHeld = true
        two.seeker.finds = [ScriptMadeSeeker.hundreds(1)]
        one.start("print(search.first({value = 1}), search.count())")
        await until("one searches") { one.seeker.isSearching }
        let refused = await two.play("print(search.first({value = 1}))")
        XCTAssertEqual(refused, ["nil\t\(Self.busy)"])
        XCTAssertTrue(one.seeker.isSearching)
        one.seeker.finish()
        await one.end()
        XCTAssertEqual(one.lines, ["3\t3"])
        let found = await two.play("print(search.count())\nprint(search.first({value = 1}), search.count())")
        XCTAssertEqual(found, ["nil\t\(Self.none)", "1\t1"])
        XCTAssertEqual([one.seeker.drops, two.seeker.drops], [1, 1])
        let again = await two.play("print(search.count())")
        XCTAssertEqual(again, ["nil\t\(Self.none)"], "the next run begins with nothing")
    }

    func testNoPrintedFormHasWhatIsLookedForOrFound() throws {
        let search = MemorySearch(try ScanRule(.exact, type: .int32, text: "7777"), step: 4, area: ScanArea(), first: "7777")
        let options = ProcessLabScriptCall.Options(name: "search.first", words: ["value": .whole(7_777), "text": .text("7777")])
        let asked = ProcessLabScriptSearch.Asked(search: search, kind: .number(.type(.int32)), isFirst: true)
        let rows = ProcessLabScriptSought.done([ScriptMadeSeeker.row(7_777, [77, 77])])
        for text in ["\(search)", "\(options)", String(reflecting: options), "\(ProcessLabScriptCall.Word.whole(7_777))", String(reflecting: ProcessLabScriptCall.Word.text("7777")), "\(asked)", String(reflecting: asked), "\(rows)"] {
            XCTAssertFalse(text.contains("77"), text)
        }
    }
}
