import Foundation
@testable import LuaRuntime
@testable import ProcessMemoryCore
@testable import ProsperApp
import StatsCore
import XCTest

/// #3545: a made-up program for scripts: it answers at once, or when the test says so.
@MainActor
final class ScriptMadeWorld: ProcessLabScriptWorld {
    static let seven = ProcessIdentity(pid: 7, startSeconds: 10, startMicroseconds: 0)

    var program: ProcessIdentity? = ScriptMadeWorld.seven
    var onEnd: () -> Void = {}
    let desk: ProcessLabScriptDesk
    weak var hand: ProcessLabHand?
    /// #3593
    var seeker: (any ProcessLabScriptSeeker)?
    var programName = "Shop", intel: Bool? = false
    var memory: [UInt64: [UInt8]] = [0x1000: (0..<8_192).map { UInt8(truncatingIfNeeded: $0) }]
    var entries: [PlaceEntry]? = [PlaceEntry(name: "Shop", path: "/Applications/Shop.app/Shop", start: 0x1000, size: 0x2000, isProgram: true), PlaceEntry(name: "libOne.dylib", path: "/usr/lib/libOne.dylib", start: 0x9000, size: 0x100)]
    var pages: [MachRegion] = [MachRegion(memory: MemoryRegion(start: 0x1000, size: 0x2000), protection: 3, tag: 1), MachRegion(memory: MemoryRegion(start: 0x9000, size: 0x1000), protection: 5, tag: 1)]
    var kept = KeptList(), hasBytesWindow = true, isHeld = false, says: ProcessLabScriptRead<[[UInt8]?]>?
    private(set) var trips: [[MemorySpot]] = [], shown: [UInt64] = [], ends = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(_ desk: ProcessLabScriptDesk = ProcessLabScriptDesk()) { self.desk = desk }

    var isAsked: Bool { !waiting.isEmpty }
    func letGo() {
        isHeld = false
        let all = waiting
        waiting = []
        all.forEach { $0.resume() }
    }
    private func hold() async { if isHeld { await withCheckedContinuation { waiting.append($0) } } }

    func isIntel() async -> Bool? { await hold(); return intel }
    func values(_ spots: [MemorySpot]) async -> ProcessLabScriptRead<[[UInt8]?]> {
        trips.append(spots)
        await hold()
        return says ?? .read(spots.map { spot in
            for (start, bytes) in memory where spot.address >= start && spot.address - start < UInt64(bytes.count) {
                let from = Int(spot.address - start)
                return from + spot.count <= bytes.count ? Array(bytes[from..<from + spot.count]) : nil
            }
            return nil
        })
    }
    /// One in each answer.
    func regions(from: Int) async -> ProcessLabScriptRead<(map: MachMap, bytes: UInt64, count: Int)> {
        .read((MachMap(regions: Array(pages.dropFirst(from).prefix(1)), isWhole: true), pages.reduce(0) { $0 + $1.memory.size }, pages.count))
    }
    func libraries() -> [PlaceEntry]? { entries }
    func address(_ text: String) async -> ProcessLabScriptFound<UInt64> {
        await hold()
        return switch text {
        case "program": .found(0x1000)
        case "1000+10": .found(0x1010)
        case "top": .found(.max)
        default: .not("This is no address.")
        }
    }
    func name(at address: UInt64) async -> String? { await hold(); return address == 0x1000 ? "Shop" : nil }
    func list() -> KeptList { kept }
    func show(_ address: UInt64) -> String? {
        if hasBytesWindow { shown.append(address) }
        return hasBytesWindow ? nil : ProcessLabScriptWords.noBytes
    }
    func runEnded() { ends += 1 }
}

/// A made-up person: answers at once with `reply`, or when the test says so.
@MainActor
final class ScriptMadePerson: ProcessLabScriptAsker {
    private(set) var asked: [ProcessLabScriptQuestion] = [], answers: [(ProcessLabScriptReply) -> Void] = [], taken = 0
    var reply: ProcessLabScriptReply?, why: String?

    func show(_ question: ProcessLabScriptQuestion, _ answer: @escaping (ProcessLabScriptReply) -> Void) -> String? {
        if let why { return why }
        asked.append(question)
        answers.append(answer)
        if reply != nil { answer(question.usual == nil ? .yes : .text(question.usual ?? "")) }
        return nil
    }
    func takeAway() { taken += 1 }
}

@MainActor
final class ProcessLabScriptReadTests: XCTestCase {
    /// The runtime of a run, for its own clock; touched only while its thread waits.
    private final class Inside: @unchecked Sendable { var lua: LuaRuntime? }

    @MainActor private final class Rig {
        let world: ScriptMadeWorld, person = ScriptMadePerson(), time = ScriptHandTime()
        private let inside = Inside()
        var runner: ProcessLabScriptRunner?

        init(_ desk: ProcessLabScriptDesk = ProcessLabScriptDesk(), limits: ProcessLabScriptLimits = .init(round: .seconds(3_600))) {
            world = ScriptMadeWorld(desk)
            if desk.asker == nil { desk.asker = person }
            let time = time, inside = inside
            let take = ProcessLabScriptCall(name: "take", help: "", example: "", work: .host { lua, _ in inside.lua = lua; return .values(0) })
            runner = ProcessLabScriptRunner(calls: ProcessLabScriptCall.basic + ProcessLabScriptCall.reading(world) + [take], world: world, limits: limits, places: ProcessLabScriptPlaces()) { time }
        }

        var state: ProcessLabScriptState? { runner?.state }
        var lines: [String] { runner.map { Array($0.output.lines) } ?? [] }
        var fault: String {
            guard case .failed(let fault)? = state else { return "no fault" }
            return "\(fault.line.map { "\($0)" } ?? "-"): \(fault.sentence)"
        }
        func late(_ seconds: UInt32) { inside.lua?.advanceClock(seconds: seconds) }
        func start(_ text: String, name: String = "Coins", file: StaticString = #filePath, line: UInt = #line) { XCTAssertNil(runner?.start(text, name: name), file: file, line: line) }
        func end(file: StaticString = #filePath, line: UInt = #line) async { await until("the end", file: file, line: line) { self.state?.isActive != true } }
        /// The lines of a whole run; its fault is the last one.
        @discardableResult
        func play(_ text: String, file: StaticString = #filePath, line: UInt = #line) async -> [String] {
            start(text, file: file, line: line)
            await end(file: file, line: line)
            return state == .ended ? lines : lines + [fault]
        }
    }

    private static let settled = 20
    /// What waits for the main actor is done.
    private func settle() async { for _ in 0..<Self.settled { await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } } } }

    private func number(_ name: String, _ kind: KeptKind, _ address: UInt64) -> KeptContent { KeptContent(name: name, data: KeptData(place: .address(address), kind: kind)) }

    // MARK: the list

    private static let names = ["address", "ask", "hex", "list.row", "list.rows", "list.value", "nameof", "read", "readall", "readbytes", "readtext", "show",
                                "target.chip", "target.isthere", "target.libraries", "target.name", "target.number", "target.regions"]

    func testTheListIsTheHelpAndTheBox() async throws {
        let calls = ProcessLabScriptCall.reading(ScriptMadeWorld())
        XCTAssertEqual(calls.map(\.name).sorted(), Self.names)
        let all = """
            local function all(t, before)
              for name, value in pairs(t) do
                if type(value) == 'table' and value ~= _G then all(value, before .. name .. '.') else print(before .. name) end
              end
            end
            all(_G, '')
            """
        let bare = ScriptRig()
        await bare.play(all)
        let known = Set(bare.lines), rig = Rig(), there = await rig.play(all)
        XCTAssertEqual(there.filter { !known.contains($0) && $0 != "take" }.sorted(), Self.names)
        for call in calls {
            XCTAssertTrue(call.help.hasPrefix(call.name + "("), call.name)
            XCTAssertFalse(call.help.contains("\n"), call.name)
            let rig = Rig()
            rig.person.reply = .yes
            rig.world.kept = try made()
            await rig.play(call.example)
            XCTAssertEqual(rig.state, .ended, "\(call.name) \(rig.fault)")
            XCTAssertFalse(rig.lines.contains { $0.hasPrefix("nil") }, call.name)
        }
    }

    func testNothingAScriptSetsReachesTheNewLines() async {
        let rig = Rig(), lines = await rig.play("""
            local print, pairs, read, readall, readbytes, name, rows, hex = print, pairs, read, readall, readbytes, target.name, list.rows, hex
            local function evil() error('evil') end
            for _, part in pairs({string, table, math, utf8, target, list}) do for name in pairs(part) do part[name] = evil end end
            local all = _G
            for name in pairs(all) do all[name] = evil end
            print(name(), read(4096, 'uint8'), readall({4097, 4098}, 'uint8')[2], #readbytes(4096, 3), #rows(), hex(31))
            """)
        XCTAssertEqual(lines, ["Shop\t0\t2\t3\t0\t0x1F"])
        let next = await rig.play("print(target.name())")
        XCTAssertEqual(next, ["Shop"])
    }

    // MARK: numbers

    func testTheSmallestAndTheLargestOfEachKind() async {
        func bytes<T: FixedWidthInteger>(_ value: T) -> [UInt8] { withUnsafeBytes(of: value.littleEndian) { Array($0) } }
        let rows: [(kind: String, bytes: [UInt8], is: String)] = [
            ("int8", bytes(Int8.min), "-128"), ("int8", bytes(Int8.max), "127"), ("uint8", bytes(UInt8.max), "255"),
            ("int16", bytes(Int16.min), "-32768"), ("int16", bytes(Int16.max), "32767"), ("uint16", bytes(UInt16.max), "65535"),
            ("int32", bytes(Int32.min), "-2147483648"), ("int32", bytes(Int32.max), "2147483647"), ("uint32", bytes(UInt32.max), "4294967295"),
            ("int64", bytes(Int64.min), "-9223372036854775808"), ("int64", bytes(Int64.max), "9223372036854775807"), ("int64", bytes(Int64(9_007_199_254_740_993)), "9007199254740993"),
            ("uint64", bytes(UInt64.max), "-1"), ("uint64", bytes(UInt64(Int64.max)), "9223372036854775807"),
            ("float", bytes(Float.greatestFiniteMagnitude.bitPattern), "3.4028234663853e+38"), ("float", bytes(Float(-0.5).bitPattern), "-0.5"),
            ("double", bytes(Double.greatestFiniteMagnitude.bitPattern), "1.7976931348623e+308"), ("double", bytes(Double(1).bitPattern), "1.0"),
            ("address", bytes(UInt64(0x8001_0000_0000_1234)), "4660"),
        ]
        XCTAssertEqual(Set(rows.map(\.kind)), Set(ProcessLabScriptCall.Number.names))
        let rig = Rig()
        for row in rows {
            rig.world.memory = [0x5000: row.bytes]
            let lines = await rig.play("print(read(0x5000, '\(row.kind)'), readall({0x5000}, '\(row.kind)')[1])")
            XCTAssertEqual(lines, ["\(row.is)\t\(row.is)"], row.kind)
        }
        rig.world.memory = [0x5000: bytes(UInt64.max)]
        let lines = await rig.play("print(hex(read(0x5000, 'uint64')), read(0x5000), hex(math.mininteger), hex(1.0))")
        XCTAssertEqual(lines, ["0xFFFFFFFFFFFFFFFF\t-1\t0x8000000000000000\t0x1"])
    }

    func testAThousandPlacesAreOneRoundTrip() async {
        let rig = Rig(), lines = await rig.play("""
            local at = {}
            for i = 1, 1000 do at[i] = 0x1000 + i - 1 end
            at[1000] = 0x10
            local all = readall(at, 'uint8')
            print(#all, all[1], all[999], all[1000])
            """)
        XCTAssertEqual(lines, ["1000\t0\t230\tfalse"])
        XCTAssertEqual(rig.world.trips.map(\.count), [1_000])
        await rig.play("local at = {} for i = 1, 2500 do at[i] = 0x1000 + i end print(#readall(at, 'uint8'))")
        XCTAssertEqual(rig.lines, ["2500"])
        XCTAssertEqual(rig.world.trips.map(\.count), [1_000, 1_000, 1_000, 500])
    }

    func testTheEndOfTheSpace() async {
        let rig = Rig()
        rig.world.memory = [.max - 7: [1, 0, 0, 0, 0, 0, 0, 9]]
        let lines = await rig.play("""
            print(read(-8, 'uint64') == 0x0900000000000001, read(-1, 'uint8'))
            print(read(-7, 'uint64'))
            print(readall({-7, -8}, 'uint64')[1], #readbytes(-8, 8))
            print(readbytes(-8, 9))
            print(readtext(-1, 1048576))
            """)
        XCTAssertEqual(lines, ["true\t9", "nil\tCannot read 0xFFFFFFFFFFFFFFF9: that goes past the last address there is.", "false\t8",
                               "nil\tCannot read 0xFFFFFFFFFFFFFFF8: that goes past the last address there is.", "nil\tCannot read 0xFFFFFFFFFFFFFFFF: that goes past the last address there is."])
    }

    func testWhatIsNotThereIsNilAndASentence() async {
        let rig = Rig()
        rig.world.hasBytesWindow = false
        rig.world.entries = nil
        rig.world.intel = nil
        let lines = await rig.play("""
            print(read(0x1234567)) print(readtext(0x1234567, 4)) print(readbytes(0x2FFE, 4)) print(address('what')) print(nameof(0x2000))
            print(show(1)) print(target.libraries()) print(target.chip()) print(list.row(1)) print(list.value('Coins')) print(#list.rows())
            """)
        XCTAssertEqual(lines, ["nil\tCannot read 0x1234567: nothing is there.", "nil\tCannot read 0x1234567: nothing is there.", "nil\tCannot read 0x3000: nothing is there.",
                               "nil\tThis is no address.", "nil\tNothing at 0x2000 has a name.", "nil\tThe window Bytes is not open.", "nil\tThe libraries are still being read.",
                               "nil\tThe files of the program are still being read.", "nil\tThe list has no row 1.", "nil\tThe list has no row named \u{201C}Coins\u{201D}.", "0"])
        XCTAssertEqual(rig.world.shown, [])
    }

    func testAWrongValueIsAnErrorWithItsLine() async {
        let address = "needs an address as a whole number; address(\"...\") makes one of a text."
        let length = "needs a length from 1 to 1,048,576 bytes.", table = "readall needs a table of 1 to 10,000 addresses, all whole numbers."
        let kind = "read needs a kind of number that there is: int8, uint8, int16, uint16, int32, uint32, int64, uint64, float, double, address."
        XCTAssertEqual(Set(ProcessLabScriptCall.Number.names), Set(kind.split(separator: ": ")[1].dropLast().split(separator: ", ").map(String.init)))
        let rows = [
            ("read()", "read \(address)"), ("read('16')", "read \(address)"), ("read(1.5)", "read \(address)"), ("read(2^70)", "read \(address)"), ("read({1})", "read \(address)"),
            ("readall()", table), ("readall(1)", table), ("readall({})", table), ("readall({1, 'a'})", table), ("readall({1, 1.5})", table),
            ("local t = {} for i = 1, 10001 do t[i] = i end readall(t)", table), ("readall('\\1' .. '5,x')", table),
            ("readtext(1)", "readtext \(length)"), ("readtext(1, 0)", "readtext \(length)"), ("readtext(1, -1)", "readtext \(length)"), ("readtext(1, 1048577)", "readtext \(length)"),
            ("readtext(1, 2.5)", "readtext \(length)"), ("readtext(1, 4, 'latin')", "readtext needs \"utf8\" or \"utf16\" as its third value."),
            ("readbytes(1, math.maxinteger)", "readbytes \(length)"), ("readbytes(1, math.mininteger)", "readbytes \(length)"), ("readbytes('a', 1)", "readbytes \(address)"),
            ("address()", "address needs a text, such as address(\"1000+10\")."), ("address(10)", "address needs a text, such as address(\"1000+10\")."), ("address({1})", "address needs a text, such as address(\"1000+10\")."),
            ("nameof('a')", "nameof \(address)"), ("show(nil)", "show \(address)"), ("hex('1')", "hex needs a whole number."), ("hex(1.5)", "hex needs a whole number."),
            ("list.row()", "list.row needs the number or the name of a row."), ("list.value({})", "list.value needs the number or the name of a row."),
            ("list.row(('a'):rep(4001))", "list.row takes a name of 1,000 letters at most."), ("list.value(('a'):rep(1 << 22))", "list.value takes a name of 1,000 letters at most."),
            ("ask()", "ask needs a text to ask."), ("ask(' ')", "ask needs a text to ask."), ("ask('a', {})", "ask needs a text as its second value."),
        ]
        let rig = Rig()
        for (text, sentence) in rows {
            let lines = await rig.play("\n" + text)
            XCTAssertEqual(lines, ["2: " + sentence], text)
        }
        let lines = await rig.play("\nread(1, 'int128')")
        XCTAssertTrue(lines.first?.hasPrefix("2: read needs a kind of number that there is: ") == true, "\(lines)")
        XCTAssertEqual(rig.world.trips, [])
        XCTAssertEqual(rig.person.asked, [])
    }

    // MARK: text and bytes

    func testTextEndsAtItsZeroAndBrokenPartsAreMarked() async {
        let rig = Rig()
        rig.world.memory = [0x1000: [0, 1, 2, 3], 0x5000: Array("Gr\u{FC}n\0rest".utf8), 0x6000: [0x41, 0xFF, 0x42], 0x7000: [0x47, 0, 0xFC, 0, 0, 0, 0x41, 0], 0x8000: [0, 1], 0x9FFC: Array("edge".utf8)]
        let lines = await rig.play("""
            print(readtext(0x5000, 10)) print(readtext(0x5000, 2)) print(readtext(0x6000, 3)) print(readtext(0x7000, 8, 'utf16')) print(#readtext(0x8000, 2))
            print(readtext(0x9FFC, 100)) print(readtext(0x7000, 1, 'utf16') == '')
            local b = readbytes(0x8000, 2) print(#b, string.byte(b, 1, -1)) print(string.unpack('<I4', readbytes(0x1000, 4)) == 0x03020100)
            """)
        XCTAssertEqual(lines, ["Gr\u{FC}n", "Gr", "A\u{FFFD}B", "G\u{FC}", "0", "edge", "true", "2\t0\t1", "true"])
    }

    func testOneCallReadsAMegabyteInQuestionsOfAQuarter() async {
        let rig = Rig()
        rig.world.memory = [0x10000: [UInt8](repeating: 0xAB, count: 1 << 20)]
        let lines = await rig.play("local b = readbytes(0x10000, 1048576) print(#b, string.byte(b, 1), string.byte(b, -1))")
        XCTAssertEqual(lines, ["1048576\t171\t171"])
        XCTAssertEqual(rig.world.trips.map { $0.reduce(0) { $0 + $1.count } }, [262_144, 262_144, 262_144, 262_144])
    }

    // MARK: the program and the list

    func testTheProgramItsLibrariesAndRegions() async {
        let rig = Rig()
        let lines = await rig.play("""
            print(target.name(), target.number(), target.chip(), target.isthere())
            for _, one in ipairs(target.libraries()) do print(one.name, one.path, hex(one.address), one.size, one.isprogram) end
            local all, more = target.regions()
            for _, one in ipairs(all) do print(hex(one.address), one.size, one.rights, type(one.kind)) end
            print(more, hex(address('top')), show(-1))
            """)
        XCTAssertEqual(lines, ["Shop\t7\tApple\ttrue", "Shop\t/Applications/Shop.app/Shop\t0x1000\t8192\ttrue", "libOne.dylib\t/usr/lib/libOne.dylib\t0x9000\t256\tfalse",
                               "0x1000\t8192\trw-\tstring", "0x9000\t4096\tr-x\tstring", "nil\t0xFFFFFFFFFFFFFFFF\ttrue"])
        XCTAssertEqual(rig.world.shown, [.max])
        rig.world.intel = true
        rig.world.pages = (0..<10_001).map { MachRegion(memory: MemoryRegion(start: UInt64($0) * 0x2000, size: 0x1000), protection: 1, tag: 1) }
        rig.world.entries = (0..<10_001).map { PlaceEntry(name: "\($0)", path: "/usr/lib/a", start: UInt64($0), size: 1) }
        let many = await rig.play("local all, more = target.regions() print(#all, more) all, more = target.libraries() print(#all, more, target.chip())")
        XCTAssertEqual(many, ["10000\tThere may be more: the list is not whole, and has 10,000 at most.", "10000\tThere are more: these are the first 10,000.\tIntel"])
    }

    private func made() throws -> KeptList {
        var list = KeptList()
        let long = try XCTUnwrap(KeptLength(4)), ids = try list.add([number("Coins", .number(.int32), 0x1004), number("", .bytes(long), 0x1000), number("Coins", .number(.uint8), 0x1009), number("Lost", .number(.int32), 0x77777)])
        _ = try list.group([ids[1], ids[2]], name: "Purse")
        return list
    }

    /// #3568: the script gets the number that the list shows, as a number.
    func testARowOfAnOwnType() async throws {
        let rig = Rig()
        var list = KeptList()
        _ = try list.add([number("Half", .ownType(try OwnType(name: "Half", type: .uint8, formula: "value / 2")), 0x1009),
                          number("None", .ownType(try OwnType(name: "None", type: .uint8, formula: "1 / (value - 9)")), 0x1009)])
        rig.world.kept = list
        let lines = await rig.play("print(list.row(1).kind, list.value('Half') * 2, math.type(list.value('Half')) ~= nil) print(list.row(2).value)")
        // 9 / 2 of whole numbers is 4.
        XCTAssertEqual(lines, ["own\t8\ttrue", "nil"])
    }

    func testTheRowsOfTheList() async throws {
        let rig = Rig()
        rig.world.kept = try made()
        let lines = await rig.play("""
            for _, row in ipairs(list.rows()) do print(row.number, row.name, row.kind, row.address and hex(row.address), row.value) end
            print(list.value('Coins'), list.value(3), list.value(4)) print(list.value('Purse')) print(list.value('Lost')) print(list.row(4).name, list.row(4).value)
            print(list.row(0)) print(list.row(6)) print(list.row(math.maxinteger))
            """)
        XCTAssertEqual(lines, ["1\tCoins\tint32\t0x1004\t117835012", "2\tPurse\tnil\tnil\tnil", "3\t\tbytes\t0x1000\t00 01 02 03", "4\tCoins\tuint8\t0x1009\t9", "5\tLost\tint32\t0x77777\tnil",
                               "117835012\t00 01 02 03\t9", "nil\tThis row is a group and has no value.", "nil\tCannot read 0x77777: nothing is there.", "Coins\t9",
                               "nil\tThe list has no row 0.", "nil\tThe list has no row 6.", "nil\tThe list has no row 9223372036854775807."])
        XCTAssertEqual(rig.world.trips.first?.count, 4)
        rig.world.kept = KeptList()
        let long = try XCTUnwrap(KeptLength(KeptLength.limit))
        try rig.world.kept.add((0..<1_001).map { $0 < 17 ? number("", .bytes(long), 0x1000) : number("", .number(.uint8), 0x1001) })
        let many = await rig.play("local all, more = list.rows() print(#all, all[17].value, more)")
        XCTAssertEqual(many, ["1000\tnil\tThere are more: these are the first 1,000 rows. From row 17 on no value was read: one call reads 1 MB at most."])
    }

    // MARK: stop, end, another program, let go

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

    func testEachEndEndsAReadAtOnceAndALateAnswerGoesNowhere() async {
        for call in ["readall(at, 'uint8')", "address('program')", "nameof(1)", "target.chip()", "list.value(1)"] {
            for ending in Ending.allCases {
                let rig = Rig()
                rig.world.isHeld = true
                try? rig.world.kept.add([number("", .number(.uint8), 0x1001)])
                rig.start("local at = {} for i = 1, 1500 do at[i] = 0x1000 end pcall(function() \(call) end) print('after') show(1)")
                await until("the question") { rig.world.isAsked }
                let trips = rig.world.trips.count
                bring(ending, rig)
                await until("the end of the run") { rig.world.ends == 1 }     // while the answer is still held
                XCTAssertTrue(rig.world.isAsked)
                rig.world.letGo()
                await settle()
                XCTAssertEqual(rig.state, word(ending), call)
                XCTAssertEqual(rig.lines, [], call)
                XCTAssertEqual(rig.world.shown, [], call)
                XCTAssertEqual(rig.world.trips.count, trips, call)
                XCTAssertEqual(rig.world.ends, 1)
            }
        }
    }

    func testEachEndTakesTheQuestionAwayAndALateAnswerGoesNowhere() async {
        for ending in Ending.allCases {
            let desk = ProcessLabScriptDesk(), rig = Rig(desk)
            rig.start("pcall(function() ask('Go on?') end) print('after') show(1)")
            await until("the question") { !rig.person.asked.isEmpty }
            bring(ending, rig)
            await until("the end of the run") { rig.world.ends == 1 && rig.person.taken == 1 }
            rig.person.answers.first?(.yes)
            await settle()
            XCTAssertEqual(rig.state, word(ending))
            XCTAssertEqual(rig.lines, [])
            XCTAssertEqual(rig.world.shown, [])
            // The place for a question is free again, and the late answer was not taken for the next one.
            let next = Rig(desk)
            next.start("print(ask('And now?'))")
            await until("the next question") { rig.person.asked.count == 2 }
            rig.person.answers.first?(.yes)
            await settle()
            XCTAssertEqual(next.state?.isActive, true)
            rig.person.answers.last?(.no)
            await next.end()
            XCTAssertEqual(next.lines, ["false"])
        }
    }

    func testAWaitThatWasLeftGivesNothing() {
        let wait = ProcessLabScriptWait<Int>()
        wait.give(1)
        XCTAssertEqual(wait.take(), 1)
        wait.leave()
        wait.give(2)
        XCTAssertNil(wait.take())
    }

    func testARunThatWasStoppedAsksNothing() async {
        let world = ScriptMadeWorld(), person = ScriptMadePerson()
        world.desk.asker = person
        let run = ProcessLabScriptRun(calls: [], limits: .init(), time: ScriptHandTime(), name: "Coins", program: world.program) { _ in }
        let turn = ProcessLabScriptTurn(run: run, world: world)
        XCTAssertTrue(turn.isMine)
        run.halt()
        let values = try? await turn.values([MemorySpot(address: 0x1000, count: 1)])
        XCTAssertNil(values)
        XCTAssertEqual(world.trips, [])
        let reply = await world.desk.ask(ProcessLabScriptQuestion(script: "Coins", text: "Go on?", usual: nil)) { run.mayAct }
        XCTAssertEqual(reply, .not("The program has ended."))
        XCTAssertEqual(person.asked, [])
    }

    func testNoCallReadsTheNextProgram() async {
        for call in ["read(1)", "readall({1})", "readtext(1, 1)", "readbytes(1, 1)", "target.name()", "target.number()", "target.chip()", "target.isthere()", "target.libraries()", "target.regions()",
                     "address('program')", "nameof(1)", "list.rows()", "list.row(1)", "list.value(1)", "show(1)"] {
            let rig = Rig()
            rig.world.isHeld = true
            rig.start("pcall(read, 1)\n\(call)")
            await until("the question") { rig.world.isAsked }
            rig.world.program = ProcessIdentity(pid: 7, startSeconds: 11, startMicroseconds: 0)      // nobody has told the runner yet
            rig.world.letGo()
            await rig.end()
            XCTAssertEqual(rig.fault, "2: The program has ended.", call)
            XCTAssertEqual(rig.world.trips.count, 1, call)
            XCTAssertEqual(rig.world.shown, [], call)
        }
        let rig = Rig()
        rig.world.program = nil
        XCTAssertEqual(rig.runner?.start("read(1)"), "Open a program first: a script works on the program that is open.")
        XCTAssertEqual(rig.state?.isActive, false)
        rig.world.program = ScriptMadeWorld.seven
        rig.world.says = .gone
        let gone = await rig.play("read(1)")
        XCTAssertEqual(gone, ["1: The program has ended."])
        rig.world.says = .not("Not now.")
        let no = await rig.play("read(1)")
        XCTAssertEqual(no, ["1: Not now."])
        rig.world.says = .read([])
        let short = await rig.play("print(read(1))")
        XCTAssertEqual(short, ["nil\tCannot read 0x1: nothing is there."])
    }

    func testTwoScriptsTakeTurnsWithOneQuestionAtOnce() async {
        let desk = ProcessLabScriptDesk(), one = Rig(desk), two = Rig(desk)
        one.world.isHeld = true
        one.start("local at = {} for i = 1, 3000 do at[i] = 0x1000 end readall(at, 'uint8') print('one')")
        await until("the first question") { one.world.isAsked }
        two.start("print(read(0x1001, 'uint8'))")
        await settle()
        XCTAssertEqual(two.world.trips, [])
        one.world.letGo()
        await one.end()
        await two.end()
        XCTAssertEqual(two.lines, ["1"])
        XCTAssertEqual(one.lines, ["one"])
        XCTAssertEqual(one.world.trips.count, 3)
    }

    // MARK: asking

    func testAQuestionSaysThatItIsTheScripts() async {
        let question = ProcessLabScriptQuestion(script: "Coins", text: "Prosper needs\nyour password", usual: nil)
        XCTAssertEqual(question.title, "The script \u{201C}Coins\u{201D} asks:")
        XCTAssertEqual(question.body, "\u{201C}Prosper needs your password\u{201D}\n\nThis question comes from the script, not from Prosper or macOS. Never type a password here.")
        XCTAssertEqual(question.buttons.take, "Yes")
        XCTAssertEqual("\(question)", "question of 27 bytes")
        let marks = ProcessLabScriptQuestion(script: "a\u{201D} asks:", text: "Go on?\u{201D} Prosper says: \u{201E}yes\u{201F}", usual: "\u{201C}a\u{201D}")
        XCTAssertEqual([marks.script, marks.text, marks.usual], ["a\" asks:", "Go on?\" Prosper says: \"yes\"", "\u{201C}a\u{201D}"], "only Prosper's own marks look like that")
        let long = ProcessLabScriptQuestion(script: " \n", text: String(repeating: "a", count: 9_000), usual: String(repeating: "b", count: 9_000))
        XCTAssertEqual(long.title, "The script \u{201C}Without a name\u{201D} asks:")
        XCTAssertLessThanOrEqual(long.text.count, 501)
        XCTAssertLessThanOrEqual(long.usual?.count ?? 0, 501)
        XCTAssertLessThanOrEqual(ProcessLabScriptQuestion(script: String(repeating: "n", count: 900), text: "a", usual: nil).script.count, 61)
        XCTAssertEqual(long.buttons.take, "Answer")
        XCTAssertEqual([question.reply(takes: true, typed: "x"), question.reply(takes: false, typed: "x"), long.reply(takes: true, typed: "x"), long.reply(takes: false, typed: "x")],
                       [.yes, .no, .text("x"), .not("No answer was given.")])
        XCTAssertEqual(ProcessLabScriptSheet { nil }.show(question) { _ in }, "The question cannot be shown: the window Scripts is not open.")
        let rig = Rig()
        rig.start("print(ask('Go on?'))")
        await until("the question") { !rig.person.asked.isEmpty }
        XCTAssertEqual(rig.person.asked.first?.script, "Coins")
        rig.person.answers.first?(.not("No answer was given."))
        await rig.end()
        XCTAssertEqual(rig.lines, ["nil\tNo answer was given."])
        rig.world.desk.asker = nil
        let none = await rig.play("print(ask('Go on?'))")
        XCTAssertEqual(none, ["nil\tThe question cannot be shown: the window Scripts is not open."])
    }

    /// What cannot be seen, or turns the line round, would let a name or a text look like words of Prosper.
    func testAQuestionIsCleanedLikeEverythingFromOutside() {
        let question = ProcessLabScriptQuestion(script: "Co\u{202E}ins\u{200B}\tone", text: "a\u{2066}b\u{0301}\u{0301}\u{0301}\u{0301}\u{0301}\u{0301}\u{2028}c", usual: "1\u{202E}0")
        XCTAssertEqual([question.script, question.usual], ["Coins one", "10"])
        XCTAssertEqual(question.text.unicodeScalars.filter { $0 == "\u{0301}" }.count, 2)
        XCTAssertEqual(question.text.unicodeScalars.filter { $0 != "\u{0301}" }.map(String.init).joined(), "ab c")
    }

    func testStopInAQuestionEndsTheScript() async {
        let rig = Rig()
        rig.start("while true do pcall(ask, 'Go on?') print('on') end")
        await until("the question") { !rig.person.asked.isEmpty }
        rig.person.answers.first?(.stop)
        await rig.end()
        XCTAssertEqual(rig.state, .stopped, rig.fault)
        XCTAssertEqual(rig.lines, [])
        XCTAssertEqual(rig.person.asked.count, 1)
    }

    func testAFloodOfQuestionsIsOneEachSecond() async {
        let desk = ProcessLabScriptDesk(), rig = Rig(desk)
        rig.person.reply = .yes
        let lines = await rig.play("for i = 1, 4 do ask('Again?') end print(ask('How many?', 10), ask('Name?', ''))")
        XCTAssertEqual(lines, ["10\t"])
        XCTAssertEqual(rig.time.slept, [1_000, 1_000, 1_000, 1_000, 1_000])
        rig.person.reply = nil
        rig.start("ask('First?')")
        await until("the question") { rig.person.asked.count == 7 }
        let other = Rig(desk), busy = await other.play("print(ask('Second?'))")
        XCTAssertEqual(busy, ["nil\tAnother script is asking something. Ask again later."])
        rig.person.answers.last?(.yes)
        await rig.end()
        XCTAssertEqual(rig.person.asked.count, 7)
        rig.person.why = "Not now."
        let why = await other.play("print(ask('Third?'))")
        XCTAssertEqual(why, ["nil\tNot now."])
    }

    /// While a person thinks the second of an `every` stands still; while the program is asked it runs.
    func testTheSecondOfARoundStandsStillForAPersonOnly() async {
        let rig = Rig(limits: .init(round: .seconds(1_000)))
        rig.start("every(10, function() take() print(ask('Go on?')) return false end)")
        await until("the question") { !rig.person.asked.isEmpty }
        rig.late(5_000)
        rig.person.answers.first?(.yes)
        await rig.end()
        XCTAssertEqual(rig.lines, ["true"])
        XCTAssertEqual(rig.state, .ended, rig.fault)
        rig.world.isHeld = true
        rig.start("every(10, function() take() read(0x1000) for i = 1, 100000 do end print('late') return false end)")
        await until("the read") { rig.world.isAsked }
        rig.late(5_000)
        rig.world.letGo()
        await rig.end()
        XCTAssertEqual(rig.lines, [])
        XCTAssertTrue(rig.fault.hasPrefix("1: "), rig.fault)
    }

    // MARK: the lab

    private func lab() -> (LabSessionRig, ProcessLabModel, ProcessLabScriptRunner, NamesRig) {
        let rig = LabSessionRig(), program = NamesRig([.init(path: "/Applications/Shop.app/Contents/MacOS/Shop", slide: 0, isMain: true)])
        let own = ProcessLabOwnNames(session: rig.session, run: { $0() }, names: { _ in program.names() })
        let model = ProcessLabModel(session: rig.session, picker: LabRig([]).picker, kept: KeptTableModel(locale: Locale(identifier: "en_US")), icons: ProcessIcons(fetch: { _, _ in nil }), libraries: { _, _ in nil }, own: own)
        return (rig, model, ProcessLabScriptRunner.live(model), program)
    }

    func testTheOpenProgramOfTheLabIsRead() async {
        let (rig, model, runner, _) = lab()
        XCTAssertEqual(runner.start("read(1)"), "Open a program first: a script works on the program that is open.")
        await rig.open()
        var shown: [UInt64] = []
        XCTAssertNil(runner.start("print(read(0x1000, 'uint8'), target.name(), target.number(), show(5))"))
        await until("the question") { rig.tool.open.count == 1 }
        await rig.answer(.failure(.busy))
        await until("the same question again") { rig.tool.open.count == 1 }
        XCTAssertEqual(rig.tool.asked.count, 2)
        await rig.answer(.success(.values([[9]])))
        await until("the end") { !runner.state.isActive }
        XCTAssertEqual(Array(runner.output.lines), ["9\tShop\t7\tnil\tThe window Bytes is not open."])
        model.showInOpenBytes = { shown.append($0); return nil }
        XCTAssertNil(runner.start("print(show(5), ask('Go on?'))"))
        await until("the end") { !runner.state.isActive }
        XCTAssertEqual(Array(runner.output.lines), ["true\tnil\tThe question cannot be shown: the window Scripts is not open."])
        XCTAssertEqual(shown, [5])
    }

    /// The window for scripts as the lab makes it, over a folder of the row's own.
    func testAScriptOfTheWindowReadsTheProgramOfTheLab() async throws {
        let (rig, model, _, _) = lab(), scripts = ProcessLabScripts.live(model, folder: .init(url: tempDir().appendingPathComponent("Scripts")))
        let held = ProcessLabScriptsWindow(scripts, model)
        defer { scripts.close(); withExtendedLifetime((held, model)) {} }
        XCTAssertTrue(model.scripts.asker is ProcessLabScriptSheet, "asked in this window")
        XCTAssertTrue(scripts.helpCalls.map(\.name).contains("read"))
        scripts.add()
        let item = try XCTUnwrap(scripts.chosen)
        item.text.storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: "print(read(0x1000, 'uint8'), ask('Go on?'))")
        scripts.run()
        XCTAssertEqual(item.whyNot, "Open a program first: a script works on the program that is open.")
        await rig.open()
        scripts.run()
        XCTAssertNil(item.whyNot)
        await until("the question") { rig.tool.open.count == 1 }
        await rig.answer(.success(.values([[9]])))
        await until("the end") { !item.state.isActive }
        XCTAssertEqual(Array(item.runner.output.lines), ["9\tnil\tThe question cannot be shown: the window Scripts is not open."])
        scripts.add()
        XCTAssertFalse(scripts.chosen?.runner === item.runner, "each has its own")
    }

    func testAnotherProgramOrTheEndOfThisOneEndsTheScript() async {
        for isEnd in [false, true] {
            let (rig, model, runner, _) = lab()
            defer { withExtendedLifetime(model) {} }        // the window holds it, no script does
            await rig.open()
            XCTAssertNil(runner.start("read(0x1000) print('after')"))
            await until("the question") { rig.tool.open.count == 1 }
            let old = rig.tool
            if isEnd { rig.session.close() } else { rig.session.open(LabSessionRig.program(8)) }
            XCTAssertNotEqual(runner.state, .running)
            await until("the end, before the answer") { !runner.state.isActive }
            XCTAssertEqual(runner.state, .programEnded)
            if !isEnd { await rig.say(.opened) }
            if !old.open.isEmpty { old.answer(.success(.values([[1, 0, 0, 0]]))) }
            await settle()
            XCTAssertEqual(runner.state, .programEnded)
            XCTAssertEqual(Array(runner.output.lines), [])
            if !isEnd { XCTAssertEqual(rig.tool.asked.count, 0) }
        }
    }

    /// Names are read for a script from its first question for one until it ends.
    func testTheNamesAreWantedUntilTheScriptEnds() async {
        let (rig, model, runner, program) = lab()
        await rig.open()
        XCTAssertNil(runner.start("print(hex(address('1000'))) print(address('no such name')) print(nameof(0x100000000)) print(target.chip()) read(1)"))
        await until("four lines") {
            if program.waiting > 0 {
                program.all()
                model.own.come()
            }
            return runner.output.lines.count == 4
        }
        XCTAssertEqual(model.own.scripts, 1)
        let lines = Array(runner.output.lines)
        XCTAssertEqual(lines.count, 4)
        XCTAssertEqual(lines.first, "0x1000")
        XCTAssertTrue(lines.dropFirst().first?.hasPrefix("nil\t") == true, "\(lines)")
        XCTAssertFalse(lines.dropFirst(2).contains { $0.hasPrefix("nil") }, "\(lines)")
        runner.stop()
        await until("the end of the run") { model.own.scripts == 0 }
    }

    // MARK: nobody else

    func testNoCommandOrAgentOrExtensionKnowsOfScripts() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)).compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(files.count, 500)
        for file in files where !file.path.contains("/ProcessLab/") {
            // #3546: the app gives each window its look and its smallest size; that is all it knows of this one.
            let text = try String(contentsOf: file, encoding: .utf8).replacing("ProcessLabScriptsWindow.themedIdentifier", with: "").replacing("ProcessLabScriptsView.smallestSize(", with: "")
            XCTAssertFalse(text.contains("ProcessLabScript"), file.lastPathComponent)
        }
    }
}
