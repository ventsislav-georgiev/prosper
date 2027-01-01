import Darwin
import Foundation
@testable import ProcessMemoryCore
@testable import ProcessMemoryToolCore
import ProsperAppStageCore
import XCTest

/// #3514: the texts in the memory of a program, in the memory tool and over the wire.
final class ProcessMemoryToolTextsTests: XCTestCase {
    /// A made-up program with a few texts; its first read, or the one of a search, can be held.
    private final class Rig {
        let target = FakeTarget(pages: 2), work: LabWork, stop = ReadStop(), holds = Shared(false), scanHolds = Shared(false), filters = Shared<[RegionFilter]>([])
        private let ends = Shared<[LabNews?]>([]), ended = DispatchSemaphore(value: 0), heard = Shared(0)

        init(_ folder: URL, limits: MemoryTextsLimits = .init()) throws {
            var calls = MachCalls()
            let one = TargetIdentity(pid: 4711, version: 1), entry = MapEntry(start: 0x10000, size: 0x8000)
            calls.identity = { [target] _ in (try? target.regions()) == nil ? nil : one }
            calls.pageSize = { _ in 0x4000 }
            calls.region = { _, address, _ in address < entry.start + entry.size ? (KERN_SUCCESS, entry) : (KERN_INVALID_ADDRESS, MapEntry(start: 0, size: 0)) }
            calls.read = { [target, scanHolds, stop] _, address, buffer in
                if scanHolds.change({ defer { $0 = false }; return $0 }) { stop.hold() }
                guard let count = try? target.read(address, into: buffer), count == buffer.count else { return (KERN_INVALID_ADDRESS, 0) }
                return (KERN_SUCCESS, UInt64(count))
            }
            let source = MemoryTextsJob.Source(memory: target, map: { [target, filters, holds, stop] filter, _ throws(ReadFault) in
                filters.change { $0.append(filter) }
                if holds.change({ defer { $0 = false }; return $0 }) { stop.hold() }
                return MachMap(regions: try target.regions().map { MachRegion(memory: $0, protection: 3, tag: 1) }, isWhole: true)
            })
            work = LabWork(try MachReader(port: 0, expecting: one, calls: calls), settings: ScanSettings(folder: folder, workers: 1, freeSpace: { 1 << 50 }), textSource: source, textLimits: limits) { [ends, ended] news in
                ends.change { $0.append(news) }
                ended.signal()
            }
            put("Hello one", 0x10010)
            put("Hello two", 0x10040)
            put("another", 0x10080)
        }

        func put(_ text: String, _ at: UInt64) { for (offset, byte) in text.utf8.enumerated() { target.put(byte, at: at + UInt64(offset)) } }
        /// The next end, in their order.
        func end() -> LabNews? {
            XCTAssertEqual(ended.wait(timeout: .now() + 60), .success)
            let number = heard.change { defer { $0 += 1 }; return $0 }, all = ends.value
            return number < all.count ? all[number] : nil
        }
        func find(_ number: UInt32, typed: String = "") throws -> LabNews? {
            XCTAssertEqual(try work.answer(.textsStart(MemoryTextsWish(number: number, typed: typed))), .started)
            return end()
        }
        func texts(_ number: UInt32, from: UInt64 = 0, count: UInt16 = 10) throws -> MemoryTextsPage? {
            if case .texts(let page) = try work.answer(.texts(number: number, from: from, count: count)) { page } else { nil }
        }
    }

    private static let search = LabCall.scanStart(LabRule(.exact, searchText: "Hello"), step: 0, .usual)

    func testAPageHasTheBytesThatAreThereNow() throws {
        let rig = try Rig(tempDir())
        XCTAssertEqual(try rig.find(1), .textsFound(MemoryTextsFound(number: 1, count: 3, end: .done)))
        var page = try XCTUnwrap(try rig.texts(1))
        XCTAssertEqual(page.count, 3)
        XCTAssertEqual(page.rows.map(\.text), ["Hello one", "Hello two", "another"])
        XCTAssertEqual(page.rows.first, MemoryText(address: 0x10010, length: 9, form: .utf8, now: .text(Array("Hello one".utf8))))
        rig.put("Jelly", 0x10010)
        rig.target.put(UInt8(0), at: 0x10042)
        page = try XCTUnwrap(try rig.texts(1))
        XCTAssertEqual(page.rows.map(\.text), ["Jelly one", nil, "another"], "never what stood there before")
        XCTAssertEqual(page.rows.dropFirst().first?.now, .noText)
        rig.target.spoil(page: 0x10000)
        XCTAssertEqual(try rig.texts(1)?.rows.map(\.now), [.unreadable, .unreadable, .unreadable])
        XCTAssertEqual(try rig.texts(1, from: 2)?.rows.map(\.address), [0x10080])
        for from in [3, .max] as [UInt64] { XCTAssertEqual(try rig.texts(1, from: from), MemoryTextsPage(number: 1, count: 3, rows: [])) }
        rig.target.end()
        XCTAssertThrowsError(try rig.texts(1)) { XCTAssertEqual($0 as? ReadFault, .targetGone) }
    }

    func testAnotherStartTakesThePlaceOfTheOneBefore() throws {
        let rig = try Rig(tempDir())
        rig.holds.value = true
        XCTAssertEqual(try rig.work.answer(.textsStart(MemoryTextsWish(number: 1))), .started)
        XCTAssertTrue(rig.stop.waitUntilHeld())
        XCTAssertEqual(try rig.work.answer(.textsStart(MemoryTextsWish(number: 2, typed: "TWO"))), .started)
        XCTAssertEqual(rig.work.telling, .textsProgress(MemoryTextsProgress(number: 2, done: 0, all: 0, texts: 0)))
        rig.stop.letGo()
        XCTAssertEqual(rig.end(), .textsFound(MemoryTextsFound(number: 1, count: 0, end: .cancelled)))
        XCTAssertEqual(rig.end(), .textsFound(MemoryTextsFound(number: 2, count: 1, end: .done)))
        XCTAssertEqual(try rig.texts(2)?.rows.map(\.text), ["Hello two"])
        XCTAssertEqual(try rig.work.answer(.texts(number: 1, from: 0, count: 1)), .refused(.textsGone), "the number of an older start")
        XCTAssertFalse(rig.work.texts.isRunning)
    }

    func testStopEndsOnlyThisWorkAndKeepsOrDropsWhatItFound() throws {
        let rig = try Rig(tempDir())
        XCTAssertEqual(try rig.work.answer(.textsStop(keeps: true)), .heard, "nothing runs")
        for (number, keeps) in [(1, true), (2, false)] as [(UInt32, Bool)] {
            rig.holds.value = true
            XCTAssertEqual(try rig.work.answer(.textsStart(MemoryTextsWish(number: number))), .started)
            XCTAssertTrue(rig.stop.waitUntilHeld())
            XCTAssertEqual(try rig.work.answer(.textsStop(keeps: keeps)), .heard)
            rig.stop.letGo()
            XCTAssertEqual(rig.end(), .textsFound(MemoryTextsFound(number: number, count: 0, end: .cancelled)))
            XCTAssertEqual(try rig.texts(number), keeps ? MemoryTextsPage(number: number, count: 0, rows: []) : nil)
        }
        XCTAssertEqual(try rig.find(3), .textsFound(MemoryTextsFound(number: 3, count: 3, end: .done)))
        XCTAssertEqual(try rig.work.answer(.textsStop(keeps: true)), .heard)
        XCTAssertEqual(try rig.texts(3)?.rows.count, 3)
        // A search goes on.
        rig.scanHolds.value = true
        XCTAssertEqual(try rig.work.answer(Self.search), .started)
        XCTAssertTrue(rig.stop.waitUntilHeld())
        XCTAssertEqual(try rig.work.answer(.textsStop(keeps: false)), .heard)
        rig.stop.letGo()
        guard case .scanDone? = rig.end() else { return XCTFail("the search was ended") }
        XCTAssertTrue(rig.work.texts.found == nil)
    }

    func testOneLongWorkAtATimeAndTheHitsStay() throws {
        let rig = try Rig(tempDir())
        XCTAssertEqual(try rig.work.answer(Self.search), .started)
        guard case .scanDone(let hits, _)? = rig.end() else { return XCTFail("no search") }
        XCTAssertEqual(hits.count, 2)
        rig.holds.value = true
        XCTAssertEqual(try rig.work.answer(.textsStart(MemoryTextsWish(number: 1))), .started)
        XCTAssertTrue(rig.stop.waitUntilHeld())
        for call in [Self.search, .scanNext(LabRule(.exact, searchText: "Hello")), .mapStart(MemoryMapWish()), .pathsStart(MemoryPathsWish(target: 1))] {
            XCTAssertEqual(try rig.work.answer(call), .refused(.textsRun))
        }
        rig.work.cancel()
        rig.stop.letGo()
        guard case .textsFound(let found)? = rig.end() else { return XCTFail("no end") }
        XCTAssertEqual(found.end, .cancelled, "the one word that ends all")
        guard case .results(let rows) = try rig.work.answer(.results(from: 0, count: 10)) else { return XCTFail("no hits") }
        XCTAssertEqual(rows.map(\.address), [0x10010, 0x10040], "the hits are as they were")
        rig.scanHolds.value = true
        XCTAssertEqual(try rig.work.answer(Self.search), .started)
        XCTAssertTrue(rig.stop.waitUntilHeld())
        XCTAssertEqual(try rig.work.answer(.textsStart(MemoryTextsWish(number: 2))), .refused(.alreadyScanning))
        rig.stop.letGo()
        guard case .scanDone? = rig.end() else { return XCTFail("no search") }
    }

    func testWrongWishesLimitsAndTheEndOfTheProgram() throws {
        let rig = try Rig(tempDir(), limits: MemoryTextsLimits(texts: 2))
        for wish in [MemoryTextsWish(number: 1, forms: [], memory: .all, filter: .usual, least: 5, typed: ""), MemoryTextsWish(number: 1, forms: .all, memory: [], filter: .usual, least: 5, typed: ""),
                     MemoryTextsWish(number: 0), MemoryTextsWish(number: 1, least: 2), MemoryTextsWish(number: 1, least: 65), MemoryTextsWish(number: 1, typed: String(repeating: "a", count: 65))] {
            XCTAssertEqual(try rig.work.answer(.textsStart(wish)), .refused(.badTexts), "\(wish)")
        }
        XCTAssertEqual(rig.filters.value.count, 0, "nothing was looked at")
        XCTAssertEqual(try rig.find(1), .textsFound(MemoryTextsFound(number: 1, count: 2, end: .texts)))
        XCTAssertEqual(try rig.texts(1)?.count, 2)
        rig.target.end()
        XCTAssertEqual(try rig.find(2), nil, "gone")
        let closed = try Rig(tempDir())
        closed.holds.value = true
        XCTAssertEqual(try closed.work.answer(.textsStart(MemoryTextsWish(number: 1))), .started)
        XCTAssertTrue(closed.stop.waitUntilHeld())
        closed.work.clear()
        closed.stop.letGo()
        XCTAssertEqual(closed.end(), .textsFound(MemoryTextsFound(number: 1, count: 0, end: .cancelled)))
        XCTAssertTrue(closed.work.texts.found == nil, "nothing is held of a closed program")
        XCTAssertEqual(try closed.work.answer(.textsStart(MemoryTextsWish(number: 2))), .refused(.textsGone))
    }

    /// 1,000 of the longest fit, as the page counts its own room.
    func testAPageIsNeverLongerThanTheWireTakes() throws {
        let long = String(repeating: "ab", count: 600), target = FakeTarget(pages: 80), places = Shared<[MemoryTextFinder.Place]>([])
        for (offset, byte) in long.utf8.enumerated() { target.put(byte, at: 0x10000 + UInt64(offset)) }
        places.value = (0..<1100).map { _ in MemoryTextFinder.Place(0x10000, 1200, .utf8) }
        let page = try MemoryTextsHeld(number: 1, places: places.value).page(from: 0, count: 1100, room: LabWire.mostBytes) { address, count throws(ReadFault) in Array(long.utf8.prefix(count)) }
        XCTAssertEqual(page.rows.count, LabWire.mostBytes / (18 + 1024))
        let frame = LabWire.frame(.reply(1, .texts(page)))
        XCTAssertLessThanOrEqual(frame.count, LabWire.longestReply)
        XCTAssertEqual(frame.count, LabWire.frame(.reply(1, .texts(MemoryTextsPage(number: 1, count: 1100, rows: [])))).count + page.rows.count * (18 + 1024))
    }

    func testWhatContradictsItselfIsRefusedOnTheWire() {
        let right = MemoryText(address: 1, length: 4, form: .utf16, now: .text([1, 0]))
        func page(_ rows: [MemoryText], count: Int = 9) -> LabMessage { .reply(1, .texts(MemoryTextsPage(number: 1, count: count, rows: rows))) }
        let wrong: [LabMessage] = [
            page([right, right], count: 1), page([], count: MemoryTextsLimits.mostTexts + 1),
            page([MemoryText(address: 1, length: 0, form: .utf8, now: .noText)]), page([MemoryText(address: 1, length: 3, form: .utf16, now: .noText)]),
            page([MemoryText(address: .max, length: 4, form: .utf8, now: .unreadable)]), page([MemoryText(address: 1, length: 4, form: .utf8, now: .text([]))]),
            page([MemoryText(address: 1, length: 4, form: .utf8, now: .text([1, 2, 3, 4, 5]))]), page([MemoryText(address: 1, length: 4, form: .utf16, now: .text([1]))]),
            page([MemoryText(address: 1, length: 4000, form: .utf8, now: .text([UInt8](repeating: 65, count: 1025)))]),
            .news(.textsProgress(MemoryTextsProgress(number: 1, done: 2, all: 1, texts: 0))), .news(.textsProgress(MemoryTextsProgress(number: 0, done: 1, all: 1, texts: 0))),
            .news(.textsProgress(MemoryTextsProgress(number: 1, done: 1, all: 1, texts: 1_000_001))), .news(.textsFound(MemoryTextsFound(number: 1, count: 1_000_001, end: .done))),
            .news(.textsFound(MemoryTextsFound(number: 1, count: 0, end: .texts))), .news(.textsFound(MemoryTextsFound(number: 0, count: 1, end: .done))),
            .call(1, .textsStart(MemoryTextsWish(number: 1, typed: String(repeating: "a", count: LabWire.longestFilter + 1)))), .call(1, .texts(number: 1, from: 0, count: 0)), .call(1, .texts(number: 1, from: 0, count: 1001)),
        ]
        for message in wrong {
            var decoder = LabDecoder(longest: LabWire.longestReply)
            decoder.push(LabWire.frame(message))
            XCTAssertThrowsError(try decoder.next(), "\(message)") { XCTAssertEqual($0 as? StageDecoder.Problem, .payload) }
        }
        var decoder = LabDecoder(longest: LabWire.longestReply)
        decoder.push(LabWire.frame(page([right])))
        XCTAssertEqual(try decoder.next(), page([right]))
    }

    func testTheTextsOfThePracticeProgramThroughTheRealTool() throws {
        let practice = try PracticeRig(), tool = LabRealTool(), events = tool.events
        defer { practice.end() }
        let page = try practice.made("region 1"), writer = try practice.writer(), typed = "Otter 3514", other = "Видра OTTer 3514"
        func put(_ bytes: [UInt8], at address: UInt64) throws { guard case .written = writer.write(bytes, at: address) else { throw MemoryPracticeTests.Trouble(description: "not written") } }
        try put([UInt8](repeating: 0, count: 200), at: page)
        try put(Array(typed.utf8), at: page + 7)
        try put(other.utf16.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8(truncatingIfNeeded: $0 >> 8)] }, at: page + 100)
        let client = try tool.client("yes", on: practice, folder: tempDir())
        client.start()
        try tool.opened()
        XCTAssertEqual(client.answer(.textsStart(MemoryTextsWish(number: 1, typed: "otter 3514"))), .success(.started))
        guard case .news(.textsFound(let found))? = events.first({ if case .news(.textsFound) = $0 { true } else { false } }) else { return XCTFail("no end") }
        XCTAssertEqual(found.end, .done)
        guard case .success(.texts(let texts)) = client.answer(.texts(number: 1, from: 0, count: 100)) else { return XCTFail("no page") }
        let mine = texts.rows.filter { $0.address >= page && $0.address < page + 0x4000 }
        XCTAssertEqual(mine.map(\.address), [page + 7, page + 100])
        XCTAssertEqual(mine.map(\.form), [.utf8, .utf16])
        XCTAssertEqual(mine.map(\.text), [typed, other])
        try put([0], at: page + 9)
        guard case .success(.texts(let later)) = client.answer(.texts(number: 1, from: 0, count: 100)) else { return XCTFail("no second page") }
        XCTAssertEqual(later.rows.first { $0.address == page + 7 }?.now, .noText)
        client.stop()
        XCTAssertEqual(events.end, .ended(.stopped))
    }
}
