import Darwin
import Foundation
@testable import ProcessMemoryCore
@testable import ProcessMemoryToolCore
import XCTest

/// #3397: how a decimal is rounded, and where a first search looks: the last digits of an address, kinds of pages, one
/// library. The core, the panel, and the tool's side of the wire with a made-up kernel; no program is opened.
final class ProcessMemoryScanAreaTests: XCTestCase {
    private static let us = Locale(identifier: "en_US")

    private func run(_ rule: ScanRule, _ now: [UInt8], _ old: [UInt8]) throws -> [Int] {
        var hits = PieceHits()
        try now.withUnsafeBytes { now in
            try old.withUnsafeBytes { try PieceCompare.run(rule, piece: now, old: $0, into: &hits) }
        }
        return hits.offsets().map { $0 / rule.type.size }
    }

    // MARK: Rounding

    private struct Ends {
        let text: String, way: DecimalRounding
        let low: String, hasLow: Bool, high: String, hasHigh: Bool
        init(_ text: String, _ way: DecimalRounding, _ low: String, _ hasLow: Bool, _ high: String, _ hasHigh: Bool) {
            (self.text, self.way, self.low, self.hasLow, self.high, self.hasHigh) = (text, way, low, hasLow, high, hasHigh)
        }
    }

    /// The last number on each side that fits and the first that does not, for each rule that rounds.
    private func check<T: BinaryFloatingPoint & LosslessStringConvertible & BitwiseCopyable>(_ type: ValueType, _ ends: Ends, _: T.Type) throws {
        let what = "\(type) \(ends.text) \(ends.way)"
        let low = try XCTUnwrap(T(ends.low)), high = try XCTUnwrap(T(ends.high)), typed = try XCTUnwrap(T(ends.text))
        let values: [T] = [ends.hasLow ? low.nextDown : low, ends.hasLow ? low : low.nextUp, typed, ends.hasHigh ? high : high.nextDown,
                           ends.hasHigh ? high.nextUp : high, .nan, .infinity, -.infinity]
        let zeros = [T](repeating: 0, count: values.count)
        func bytes(_ values: [T]) -> [UInt8] { values.withUnsafeBytes(Array.init) }
        func rule(_ kind: RuleKind, isNot: Bool = false) throws -> ScanRule {
            try ScanRule(kind, type: type, text: ends.text, isNot: isNot, rounding: ends.way, locale: Self.us)
        }
        XCTAssertEqual(try run(rule(.exact), bytes(values), bytes(zeros)), [1, 2, 3], what)
        XCTAssertEqual(try run(rule(.exact, isNot: true), bytes(values), bytes(zeros)), [0, 4, 6, 7], what)
        XCTAssertEqual(try run(rule(.upBy), bytes(values), bytes(zeros)), [1, 2, 3], what)
        XCTAssertEqual(try run(rule(.downBy), bytes(zeros), bytes(values)), [1, 2, 3], what)
    }

    func testEachRoundingAtItsEnds() throws {
        let rows = [
            Ends("12.5", .rounded, "12.45", true, "12.55", false), Ends("12.5", .near, "12.4", true, "12.6", true), Ends("12.5", .cut, "12.5", true, "12.6", false),
            Ends("-12.5", .rounded, "-12.55", true, "-12.45", false), Ends("-12.5", .near, "-12.6", true, "-12.4", true),
            Ends("-12.5", .cut, "-12.6", false, "-12.5", true),
            Ends("12", .rounded, "11.5", true, "12.5", false), Ends("12", .near, "11", true, "13", true), Ends("12", .cut, "12", true, "13", false),
            Ends("-12", .cut, "-13", false, "-12", true),
            Ends("0", .near, "-1", true, "1", true), Ends("0", .cut, "-1", false, "1", false), Ends("0.0", .cut, "-0.1", false, "0.1", false),
        ]
        for row in rows {
            try check(.float, row, Float.self)
            try check(.double, row, Double.self)
        }
        // 15 digits behind the mark: a double tells them apart, a float holds the nearest number alone.
        for row in [Ends("0.123456789012345", .rounded, "0.1234567890123445", true, "0.1234567890123455", false),
                    Ends("0.123456789012345", .near, "0.123456789012344", true, "0.123456789012346", true),
                    Ends("0.123456789012345", .cut, "0.123456789012345", true, "0.123456789012346", false),
                    Ends("-0.123456789012345", .cut, "-0.123456789012346", false, "-0.123456789012345", true)] {
            try check(.double, row, Double.self)
            try check(.float, Ends(row.text, row.way, row.text, true, row.text, true), Float.self)
        }
        let top = "\(Double.greatestFiniteMagnitude)"
        for way in DecimalRounding.allCases {
            for text in [top, "-" + top] {
                let rule = try ScanRule(.exact, type: .double, text: text, rounding: way, locale: Self.us)
                let values = [Double.infinity, -.infinity, .nan, try XCTUnwrap(Double(text))]
                XCTAssertEqual(try run(rule, values.withUnsafeBytes(Array.init), [UInt8](repeating: 0, count: 32)), [3], "\(way) \(text)")
            }
        }
    }

    func testTheEndsAsAPersonReadsThem() throws {
        for (text, way, low, high) in [("12.50", DecimalRounding.near, "12.49", "12.51"), ("12.5", .cut, "12.5", "12.6"), ("-12.5", .cut, "-12.6", "-12.5"), ("0.0", .cut, "-0.1", "0.1")] {
            guard case .decimal(_, let finds) = try TypedValue(text, as: .double, rounding: way, locale: Self.us).number else { return XCTFail(text) }
            XCTAssertEqual([finds.lowText, finds.highText], [low, high], text)
        }
        let texts = DecimalRounding.allCases.map { ScanWords.example($0, locale: Locale(identifier: "de_DE")) }
        XCTAssertEqual(texts, ["12,5 finds 12,45 up to 12,55.", "12,5 finds 12,4 to 12,6.", "12,5 finds 12,5 up to just below 12,6."])
    }

    func testRoundingBesideARuleThatDoesNotRoundIsRefused() throws {
        let session = ScanSession(memory: FakeTarget(pages: 1), settings: scanSettings(tempDir()))
        for type in [ValueType.int32, .float, .double] {
            for kind in RuleKind.allCases where kind != .formula {
                for isPercent in [false, true] where !isPercent || kind.takesPercent {
                    let rounds = type.isDecimal && !isPercent && [.exact, .upBy, .downBy].contains(kind)
                    for way in DecimalRounding.allCases {
                        let rule = try ScanRule(kind, type: type, text: "1", secondText: "2", isPercent: isPercent, rounding: way, locale: Self.us)
                        XCTAssertEqual(rule.makesSense, rounds || way == .rounded, "\(type) \(kind) \(way)")
                        guard !rule.makesSense else { continue }
                        XCTAssertThrowsError(try session.first(rule) { _ in }) { XCTAssertEqual($0 as? ScanRefusal, .badRule) }
                    }
                }
            }
        }
    }

    // MARK: Endings

    func testWhatIsAnEnding() {
        let rows: [(String, UInt16, Int)] = [("8", 8, 1), ("10", 0x10, 2), ("4a0", 0x4A0, 3), ("0x4A0", 0x4A0, 3), ("08", 8, 2), ("0", 0, 1), ("FFFF", .max, 4)]
        for (text, value, digits) in rows {
            let ending = try? ScanEnding(text)
            XCTAssertTrue(ending != nil && ending == ScanEnding(value, digits: digits), text)
            XCTAssertEqual(ending?.step, [16, 256, 4096, 65536][digits - 1], text)
        }
        for (text, fault) in [("", EndingFault.notHex), ("g", .notHex), ("-1", .notHex), ("1.5", .notHex), ("\u{FF11}", .notHex), ("12345", .tooLong), ("00000", .tooLong), ("0x", .unfinished)] {
            XCTAssertThrowsError(try ScanEnding(text), text) { XCTAssertEqual($0 as? EndingFault, fault, text) }
        }
        for (value, digits) in [(UInt16(0), 0), (16, 1), (256, 2), (4096, 3), (0, 5), (0, -1)] { XCTAssertTrue(ScanEnding(value, digits: digits) == nil, "\(value) \(digits)") }
        let end = ScanEnding(8, digits: 1)
        XCTAssertEqual([0, 8, 9, .max - 7, .max - 6].map { end?.first(from: $0) }, [8, 8, 0x18, .max - 7, nil])
    }

    /// Against every address asked one by one. The regions begin and end in the middle, and the first is longer than a piece.
    func testOnlyAddressesWithTheEndingAreVisited() throws {
        let segments: [(start: UInt64, bytes: [UInt8])] = [(0x10007, [UInt8](repeating: 5, count: 9 * FakeTarget.page + 11)), (0x8_0011, [UInt8](repeating: 5, count: 0x4A3)),
                                                           (0x9_0009, [5, 5, 5])]
        let rows: [(ValueType, String)] = [(.uint8, "5"), (.int32, "\(0x0505_0505)"), (.uint64, "\(0x0505_0505_0505_0505)")]
        for text in ["8", "7", "F", "10", "11", "4A0", "4B1", "0011", "FFFE"] {
            let ending = try ScanEnding(text)
            for (type, value) in rows {
                let wanted = segments.flatMap { segment in
                    (segment.start..<segment.start + UInt64(segment.bytes.count)).filter {
                        $0 % UInt64(ending.step) == UInt64(ending.value) && $0 + UInt64(type.size) <= segment.start + UInt64(segment.bytes.count)
                    }
                }
                let session = ScanSession(memory: FakeTarget(segments), settings: scanSettings(tempDir(), workers: 2))
                XCTAssertEqual(try firstScan(session, scanRule(.exact, value, type: type), ending), .done, text)
                XCTAssertEqual(try addresses(session), wanted, "\(text) \(type)")
                XCTAssertEqual(session.result?.step, ending.step)
                XCTAssertEqual(try next(session, scanRule(.same, type: type)), .done)
                XCTAssertEqual(try addresses(session), wanted, "\(text) \(type), looked at again")
                XCTAssertEqual(try firstScan(session, scanRule(.unknown, type: type), ending), .done)
                XCTAssertEqual(try addresses(session), wanted, "\(text) \(type), not known yet")
            }
        }
    }

    private func firstScan(_ session: ScanSession, _ rule: ScanRule, _ ending: ScanEnding?, step: Int? = nil) throws -> ScanEnd? {
        try self.ending { try session.first(rule, step: step, ending: ending, done: $0) }
    }

    func testAnEndingAndAPageThatCannotBeRead() throws {
        let target = FakeTarget(pages: 3), page = UInt64(FakeTarget.page), start: UInt64 = 0x10000
        for number in 0..<3 { target.put(Int32(77), at: start + UInt64(number) * page + 0x4A2) }
        target.spoil(page: start + page)
        let session = ScanSession(memory: target, settings: scanSettings(tempDir()))
        XCTAssertEqual(try firstScan(session, scanRule(.exact, "77"), ScanEnding("4A2")), .done)
        XCTAssertEqual(try addresses(session), [start + 0x4A2, start + 2 * page + 0x4A2])
        XCTAssertEqual(session.result?.notReadBytes, page)
    }

    func testAnEndingBesideAStepOrATextIsRefused() throws {
        let session = ScanSession(memory: FakeTarget(pages: 1), settings: scanSettings(tempDir())), eight = try ScanEnding("8")
        for (rule, step) in [(try scanRule(.exact, "5"), Int?.some(4)), (try ScanRule(.exact, searchText: "a"), nil), (try ScanRule(.exact, searchBytes: "05"), nil)] {
            XCTAssertThrowsError(try session.first(rule, step: step, ending: eight) { _ in }) { XCTAssertEqual($0 as? ScanRefusal, .badStep) }
        }
    }

    // MARK: Pages

    func testAllStatesOfThePages() {
        var seen = Set<[Bool]>()
        for writable in PageNeed.allCases {
            for executable in PageNeed.allCases {
                for copied in PageNeed.allCases {
                    var filter = RegionFilter()
                    (filter.writable, filter.executable, filter.copied) = (writable, executable, copied)
                    var takes: [Bool] = []
                    for bits in 0..<8 {
                        let has = [bits & 1 != 0, bits & 2 != 0, bits & 4 != 0]
                        let entry = MapEntry(start: 0, size: 1, protection: VM_PROT_READ | (has[0] ? VM_PROT_WRITE : 0) | (has[1] ? VM_PROT_EXECUTE : 0), share: has[2] ? SM_COW : SM_PRIVATE)
                        let wanted = zip([writable, executable, copied], has).allSatisfy { need, isSo in
                            switch need {
                            case .either: true
                            case .must: isSo
                            case .mustNot: !isSo
                            }
                        }
                        takes.append(filter.takes(entry))
                        XCTAssertEqual(takes.last, wanted, "\(writable) \(executable) \(copied) \(has)")
                    }
                    seen.insert(takes)
                }
            }
        }
        XCTAssertEqual(seen.count, 27, "each state is another choice")
    }

    /// What the search took before there was a choice, written out once more.
    func testTheUsualPagesAreThoseOfBefore() {
        var taken = 0, all = 0
        for protection in vm_prot_t(0)..<8 {
            for share in [SM_COW, SM_PRIVATE, SM_EMPTY, SM_SHARED, SM_TRUESHARED, SM_PRIVATE_ALIASED, SM_SHARED_ALIASED, SM_LARGE_PAGE] {
                for tag in [0, VM_MEMORY_STACK, VM_MEMORY_SHARED_PMAP, VM_MEMORY_UNSHARED_PMAP] {
                    let entry = MapEntry(start: 0, size: 1, protection: protection, tag: UInt32(tag), share: Int32(share))
                    let isReadable = protection & VM_PROT_READ != 0
                    let before = isReadable && protection & VM_PROT_WRITE != 0 && ![SM_SHARED, SM_TRUESHARED, SM_SHARED_ALIASED].contains(share)
                        && ![VM_MEMORY_SHARED_PMAP, VM_MEMORY_UNSHARED_PMAP].contains(tag)
                    XCTAssertEqual(RegionFilter().takes(entry), before, "\(protection) \(share) \(tag)")
                    XCTAssertEqual(RegionFilter.all.takes(entry), isReadable, "\(protection) \(share) \(tag)")
                    taken += before ? 1 : 0
                    all += 1
                }
            }
        }
        XCTAssertEqual(RegionFilter.usual, RegionFilter())
        XCTAssertTrue(taken > 0 && taken < all)
    }

    // MARK: A library

    func testALibraryIsARangeOrARefusalInWords() {
        let libraries = PlaceLibraries([
            PlaceEntry(name: "Game", path: "/Users/example/Game", start: 0x1000, size: 0x2000, isProgram: true),
            PlaceEntry(name: "libone.dylib", path: "/Users/example/a/libone.dylib", start: 0x8000, size: 0x4001),
            PlaceEntry(name: "libtwo.dylib", path: "/Users/example/a/libtwo.dylib", start: 0x20000, size: 0x1000),
            PlaceEntry(name: "libtwo.dylib", path: "/Users/example/b/libtwo.dylib", start: 0x30000, size: 0x1000),
            PlaceEntry(name: "libbare.dylib", path: "/Users/example/libbare.dylib", start: 0x40000, size: 0),
            PlaceEntry(name: "liblast.dylib", path: "/Users/example/liblast.dylib", start: .max - 5, size: 100),
        ], number: 1)
        func range(_ text: String, _ list: PlaceLibraries) -> Result<ScanRange, LibraryRangeFault> {
            do throws(LibraryRangeFault) { return .success(try ScanRange(library: text, in: list)) } catch { return .failure(error) }
        }
        let rows: [(String, Result<ScanRange, LibraryRangeFault>)] = [
            ("libone.dylib", .success(ScanRange(start: 0x8000, end: 0xC001))), (" libone.dylib\n", .success(ScanRange(start: 0x8000, end: 0xC001))),
            ("b/libtwo.dylib", .success(ScanRange(start: 0x30000, end: 0x31000))), ("Game", .success(ScanRange(start: 0x1000, end: 0x3000))),
            ("program", .success(ScanRange(start: 0x1000, end: 0x3000))), ("liblast.dylib", .success(ScanRange(start: .max - 5, end: .max))),
            ("", .failure(.empty)), ("  ", .failure(.empty)), ("libthree.dylib", .failure(.notLoaded)), ("libtwo.dylib", .failure(.severalLibraries)), ("libbare.dylib", .failure(.noSize)),
        ]
        for (text, wanted) in rows { XCTAssertEqual(range(text, libraries), wanted, text) }
        XCTAssertEqual(range("program", PlaceLibraries([], number: 2)), .failure(.notLoaded))
        let words = LibraryRangeFault.allCases.map(ScanWords.library) + EndingFault.allCases.map(ScanWords.ending)
        XCTAssertEqual(Set(words).count, words.count)
        XCTAssertTrue(words.allSatisfy { $0.hasSuffix(".") && !$0.lowercased().contains("scan") })
    }

    // MARK: The tool, with a made-up kernel

    private static let page: UInt64 = 0x4000

    /// Three regions of one page, all bytes 5: writable, code that was copied, writable.
    private func work(_ ended: Shared<XCTestExpectation?>) throws -> LabWork {
        var calls = MachCalls()
        let one = TargetIdentity(pid: 4711, version: 1), page = Self.page
        let entries = [MapEntry(start: 0x10000, size: page), MapEntry(start: 0x20000, size: page, protection: VM_PROT_READ | VM_PROT_EXECUTE, share: SM_COW), MapEntry(start: 0x30000, size: page)]
        calls.identity = { _ in one }
        calls.pageSize = { _ in Int(page) }
        calls.region = { _, address, _ in
            entries.first { address < $0.start + $0.size }.map { (KERN_SUCCESS, $0) } ?? (KERN_INVALID_ADDRESS, MapEntry(start: 0, size: 0))
        }
        calls.read = { _, address, buffer in
            guard entries.contains(where: { address >= $0.start && address + UInt64(buffer.count) <= $0.start + $0.size }) else { return (KERN_INVALID_ADDRESS, 0) }
            for index in buffer.indices { buffer[index] = 5 }
            return (KERN_SUCCESS, UInt64(buffer.count))
        }
        let settings = ScanSettings(folder: tempDir(), workers: 1, freeSpace: { 1 << 50 })
        return LabWork(try MachReader(port: 0, expecting: one, calls: calls), settings: settings) { _ in ended.value?.fulfill() }
    }

    private static let fives = LabRule(.exact, .int32, first: "\(0x0505_0505)", locale: "en_US")

    /// How many hits, and the first and the last.
    private func hits(_ work: LabWork, _ ended: Shared<XCTestExpectation?>, _ call: LabCall, line: UInt = #line) throws -> [UInt64] {
        let done = expectation(description: "done")
        ended.value = done
        XCTAssertEqual(try work.answer(call), .started, line: line)
        wait(for: [done], timeout: 60)
        var found: [UInt64] = []
        while case .results(let rows) = try work.answer(.results(from: UInt64(found.count), count: 1000)), !rows.isEmpty { found += rows.map(\.address) }
        return found.isEmpty ? [] : [UInt64(found.count), found.first ?? 0, found.last ?? 0]
    }

    func testRangeEndingAndPagesReachTheSearchOfTheTool() throws {
        let ended = Shared<XCTestExpectation?>(nil), work = try work(ended), page = Self.page, a: UInt64 = 0x10000, b: UInt64 = 0x20000, c: UInt64 = 0x30000
        let all = page / 4
        func scan(_ filter: RegionFilter = .usual, _ start: UInt64 = 0, _ end: UInt64 = .max, _ ending: ScanEnding? = nil, line: UInt = #line) throws -> [UInt64] {
            try hits(work, ended, .scanStart(Self.fives, step: 0, filter, range: ScanRange(start: start, end: end), ending: ending), line: line)
        }
        XCTAssertEqual(try scan(), [2 * all, a, c + page - 4])
        // The range at the ends of a region.
        XCTAssertEqual(try scan(.usual, a, a + page), [all, a, a + page - 4])
        XCTAssertEqual(try scan(.usual, a, a + page - 1), [all - 1, a, a + page - 8], "the last value ends beyond it")
        XCTAssertEqual(try scan(.usual, a + 4, a + 8), [1, a + 4, a + 4])
        XCTAssertEqual(try scan(.usual, a + page - 4, c + 4), [2, a + page - 4, c], "from one region into another")
        XCTAssertEqual(try scan(.usual, a + page, c), [], "between them")
        XCTAssertEqual(try scan(.usual, a + page - 3, .max), [all, c, c + page - 4])
        // The range before is forgotten.
        XCTAssertEqual(try scan(), [2 * all, a, c + page - 4])
        var code = RegionFilter()
        (code.writable, code.executable) = (.either, .must)
        XCTAssertEqual(try scan(code), [all, b, b + page - 4])
        code.copied = .mustNot
        XCTAssertEqual(try scan(code), [])
        XCTAssertEqual(try scan(.all), [3 * all, a, c + page - 4])
        XCTAssertEqual(try scan(.usual, 0, .max, ScanEnding("4A0")), [8, a + 0x4A0, c + 0x34A0])
        XCTAssertEqual(try scan(.usual, a + 0x4A1, .max, ScanEnding("4A0")), [7, a + 0x14A0, c + 0x34A0])
        // A next search stays where the first one looked.
        XCTAssertEqual(try hits(work, ended, .scanNext(Self.fives)), [7, a + 0x14A0, c + 0x34A0])
    }

    func testRoundingReachesTheSearchOfTheToolAndContradictionsDoNot() throws {
        let ended = Shared<XCTestExpectation?>(nil), work = try work(ended)
        // Eight fives as a double, cut after some digits, and with a last digit that is one too high.
        let text = "\(Double(bitPattern: 0x0505_0505_0505_0505))", power = String(text[try XCTUnwrap(text.firstIndex(of: "e"))...])
        let short = String(text.prefix(7)), last = try XCTUnwrap(short.last?.wholeNumberValue), high = String(short.dropLast()) + "\(last + 1)"
        XCTAssertLessThan(last, 9, "other digits")
        func rule(_ digits: String, _ way: DecimalRounding) -> LabRule { LabRule(.exact, .double, first: digits + power, rounding: way, locale: "en_US") }
        func count(_ rule: LabRule) throws -> UInt64 { try hits(work, ended, .scanStart(rule, step: 0, .usual)).first ?? 0 }
        let all = 2 * Self.page / 8
        XCTAssertEqual(try count(rule(short, .cut)), all)
        XCTAssertEqual(try count(rule(high, .cut)), 0)
        XCTAssertEqual(try count(rule(short, .near)), all)
        XCTAssertEqual(try count(rule(high, .near)), all)
        XCTAssertEqual(try [count(rule(short, .rounded)), count(rule(high, .rounded))].filter { $0 == all }.count, 1)

        let eight = try ScanEnding("8"), empty = ScanRange(start: 8, end: 8)
        for call in [LabCall.scanStart(Self.fives, step: 0, .usual, range: empty), .scanStart(Self.fives, step: 0, .usual, range: ScanRange(start: 9, end: 8)),
                     .scanStart(Self.fives, step: 4, .usual, ending: eight), .scanStart(LabRule(.exact, searchText: "a"), step: 0, .usual, ending: eight),
                     .scanStart(LabRule(.exact, .int32, first: "5", rounding: .cut, locale: ""), step: 0, .usual), .scanNext(LabRule(.more, .double, first: "5", rounding: .near, locale: ""))] {
            XCTAssertFalse(call.makesSense, call.told)
            XCTAssertEqual(try work.answer(call), .refused(.badRule), call.told)
        }
    }

    // MARK: The panel

    private static let places: Set<ScanControl> = [.ending, .writable, .executable, .copied, .changedOnly, .usualPages, .allPages]

    private func opened(_ events: ScanEvent...) -> ScanPanel {
        var panel = ScanPanel(locale: Self.us)
        for event in [.program(.opened)] + events { XCTAssertNil(panel.handle(event)) }
        return panel
    }

    private func new(_ panel: ScanPanel, _ fits: (ScanLook) -> Bool) -> Set<ScanControl> {
        Self.places.union([.rounding]).filter { fits(panel.look($0)) }
    }

    func testTheNewControlsInEachPhase() {
        let all = Self.places.union([.rounding])
        for shape in ValueShape.allCases {
            let isDecimal = shape == .float || shape == .double
            let there = all.filter { ($0 != .rounding || isDecimal || shape == .allNumbers) && ($0 != .ending || shape != .text && shape != .bytes) }
            var panel = opened(.shape(shape), .value(shape == .together ? "4:41" : shape == .bits ? "101001" : "41"))
            XCTAssertEqual(new(panel, \.isThere), there, "\(shape)")
            XCTAssertEqual(new(panel, \.isOn), shape.isNumber ? there : there.subtracting([.ending]), "\(shape), before")
            guard case .first(let number, _, _, _)? = panel.handle(.search) else { return XCTFail("no search") }
            XCTAssertEqual(new(panel, \.isThere), there, "\(shape)")
            XCTAssertEqual(new(panel, \.isOn), [], "\(shape), searching")
            XCTAssertNil(panel.handle(.finished(number, .done(found: 5))))
            XCTAssertEqual(new(panel, \.isOn), isDecimal || shape == .allNumbers ? [.rounding] : [], "\(shape), between")
            let fields = panel.fields
            for event in [ScanEvent.ending("8"), .writable(.mustNot), .executable(.must), .copied(.must), .changedOnly(true), .allPages] { XCTAssertNil(panel.handle(event)) }
            XCTAssertEqual(panel.fields, fields, "fixed between searches")
            for event in [ScanProgramEvent.ended, .refused, .closed] {
                _ = panel.handle(.program(event))
                XCTAssertEqual(new(panel, \.isThere), there, "\(shape), \(event)")
                XCTAssertEqual(new(panel, \.isOn), [], "\(shape), \(event)")
            }
        }
    }

    func testRoundingInThePanel() throws {
        var panel = opened(.rounding(.cut))
        XCTAssertEqual(panel.fields.rounding, .rounded, "not there beside a whole number")
        for event in [ScanEvent.shape(.double), .value("12.5"), .rounding(.cut)] { XCTAssertNil(panel.handle(event)) }
        XCTAssertEqual(panel.fields.rounding, .cut)
        // A rule that compares plainly: grey, not sent, and back with the rule that rounds.
        XCTAssertNil(panel.handle(.rule(.more)))
        XCTAssertEqual(panel.look(.rounding).reason, "\u{201C}More than\u{201D} does not round.")
        XCTAssertNil(panel.handle(.rounding(.near)))
        var more = panel
        XCTAssertEqual(more.handle(.search), .first(number: 1, rule: try ScanRule(.more, type: .double, text: "12.5", locale: Self.us), step: 8, area: ScanArea()))
        XCTAssertNil(panel.handle(.rule(.exact)))
        let cut = try ScanRule(.exact, type: .double, text: "12.5", rounding: .cut, locale: Self.us)
        XCTAssertEqual(panel.handle(.search), .first(number: 1, rule: cut, step: 8, area: ScanArea()))
        XCTAssertNil(panel.handle(.finished(1, .done(found: 5))))
        for event in [ScanEvent.rule(.upBy), .rounding(.near)] { XCTAssertNil(panel.handle(event)) }
        var percent = panel
        XCTAssertNil(percent.handle(.percent(true)))
        XCTAssertEqual(percent.look(.rounding).reason, "Percent is not rounded.")
        XCTAssertTrue(try percent.fields.scanRule(isFirst: false, locale: Self.us).makesSense)
        XCTAssertEqual(panel.handle(.next), .next(number: 2, rule: try ScanRule(.upBy, type: .double, text: "12.5", rounding: .near, locale: Self.us), step: 8, area: ScanArea()))
        // Gone with the decimal.
        panel = opened(.shape(.float), .rounding(.near), .shape(.whole4), .shape(.float))
        XCTAssertEqual(panel.fields.rounding, .rounded)
    }

    func testAnEndingInThePanel() throws {
        var panel = opened(.value("5"), .everyByte(true), .ending(" 0x4A0 "), .start("11"))
        XCTAssertEqual(panel.look(.step).reason, "The last digits of the address say which places to look at.")
        let area = ScanArea(range: ScanRange(start: 0x11, end: .max), ending: try ScanEnding("4A0"))
        let five = try scanRule(.exact, "5")
        XCTAssertEqual(panel.handle(.search), .first(number: 1, rule: five, step: nil, area: area), "no step beside it, and the start as typed")
        XCTAssertNil(panel.handle(.finished(1, .done(found: 5))))
        XCTAssertEqual(panel.handle(.next), .next(number: 2, rule: five, step: nil, area: area))
        for (text, words) in [("g", "These are not the last digits of an address: use 0 to 9 and A to F."), ("12345", "Type 4 digits at most."), ("0x", "The digits after 0x are missing.")] {
            let panel = opened(.value("5"), .ending(text))
            XCTAssertEqual(panel.note(.ending), ScanNote(text: words, offer: nil))
            XCTAssertEqual(panel.look(.search).reason, words)
            XCTAssertTrue(panel.note(.start) == nil && panel.note(.end) == nil, "said at its field only")
        }
        for (start, end, fits) in [("10", "1C", true), ("10", "1B", false), ("19", "28", false), ("19", "2C", true), ("FFFFFFFFFFFFFFF9", "", false)] {
            let panel = opened(.value("5"), .ending("8"), .start(start), .end(end))
            XCTAssertEqual(panel.note(.end)?.text, fits ? nil : "There is no room for a value between start and end.", "\(start) \(end)")
        }
        panel = opened(.ending("8"))
        XCTAssertTrue(panel.isAllMemory)
        XCTAssertNil(panel.handle(.ending(" ")))
        XCTAssertTrue(panel.look(.step).isOn)
        panel = opened(.ending("8"), .shape(.text), .shape(.whole4))
        XCTAssertEqual(panel.fields.ending, "", "never there beside a text")
    }

    /// #3570: off for every first search, also of values not known: a page that changes first after it would be missed.
    func testOnlyChangedMemoryInThePanel() throws {
        for rule in opened().rules { XCTAssertFalse(opened(.rule(rule)).fields.pages.changedOnly, "\(rule)") }
        var panel = opened(.value("5"))
        let words = ScanWords.amount(1 << 20, locale: Self.us), ofAll = "Looks through \(ScanWords.bytes(1 << 20, .memory, Self.us)) of \(ScanWords.bytes(1 << 30, .memory, Self.us)) of memory."
        XCTAssertEqual(panel.amount(1 << 20, of: 1 << 30), words)
        XCTAssertNil(panel.leftOut)
        XCTAssertNil(panel.handle(.changedOnly(true)))
        XCTAssertEqual(panel.leftOut, ScanWords.changedOnly)
        XCTAssertEqual(panel.amount(1 << 20, of: 1 << 30), ofAll)
        XCTAssertEqual(panel.amount(1 << 20), words, "all of it is not known")
        XCTAssertTrue(panel.isUsualPages && !panel.isAllPages, "the preset is the same one")
        for (event, kinds) in [(ScanEvent.allPages, RegionFilter.all), (.usualPages, .usual)] {
            XCTAssertNil(panel.handle(event))
            XCTAssertTrue(panel.fields.pages.changedOnly, "a preset does not turn it off")
            XCTAssertEqual(panel.fields.pages.withUnchanged, kinds)
        }
        XCTAssertTrue(panel.isUsualPages)
        var pages = RegionFilter.usual
        pages.changedOnly = true
        XCTAssertEqual(panel.handle(.search), .first(number: 1, rule: try scanRule(.exact, "5"), step: 4, area: ScanArea(pages: pages)))
        XCTAssertNil(panel.handle(.finished(1, .done(found: 5))))
        XCTAssertNil(panel.handle(.changedOnly(false)))
        XCTAssertEqual(panel.look(.changedOnly).reason, "Start a new search to change this.")
        // It stays as the other choices do: over a new search, another program and its end.
        for event in [ScanEvent.search, .program(.ended), .program(.opened)] {
            _ = panel.handle(event)
            XCTAssertTrue(panel.fields.pages.changedOnly, "\(event)")
        }
        XCTAssertNil(panel.handle(.changedOnly(false)))
        XCTAssertEqual(panel.fields.pages, .usual)
    }

    func testKindsOfPagesInThePanel() throws {
        var panel = opened(.value("5"))
        XCTAssertTrue(panel.isUsualPages && !panel.isAllPages)
        for event in [ScanEvent.writable(.mustNot), .executable(.must), .copied(.either)] { XCTAssertNil(panel.handle(event)) }
        XCTAssertFalse(panel.isUsualPages || panel.isAllPages)
        var pages = RegionFilter()
        (pages.writable, pages.executable) = (.mustNot, .must)
        var search = panel
        XCTAssertEqual(search.handle(.search), .first(number: 1, rule: try scanRule(.exact, "5"), step: 4, area: ScanArea(pages: pages)))
        XCTAssertNil(panel.handle(.copied(.mustNot)))
        XCTAssertEqual(panel.fields.pages.copied, .mustNot)
        XCTAssertNil(panel.handle(.allPages))
        XCTAssertTrue(panel.isAllPages && panel.fields.pages == .all)
        XCTAssertNil(panel.handle(.usualPages))
        XCTAssertTrue(panel.isUsualPages)
        XCTAssertEqual(Set(PageNeed.allCases.map(ScanWords.name)).count, 3)
        XCTAssertEqual(Set(DecimalRounding.allCases.map(ScanWords.name)).count, 3)
    }
}
