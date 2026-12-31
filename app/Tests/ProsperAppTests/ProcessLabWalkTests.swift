import Darwin
import Foundation
@testable import ProcessMemoryCore
@testable import ProcessMemoryToolAppSide
@testable import ProcessMemoryToolCore
@testable import ProsperApp
import XCTest

/// The real work of the memory tool behind the questions of the app, over a made-up kernel. Before it answers for a later page of the
/// regions, another walk may begin.
private final class LabWorkTool: MemoryTool, @unchecked Sendable {   // `work` on `queue` only
    /// How often another walk begins, and with which filter.
    let others: Shared<Int>, other: RegionFilter
    private let work: LabWork, news: @Sendable (MemoryNews) -> Void, queue = DispatchQueue(label: "lab-work-tool"), asks = Shared<[Int]>([])

    init(_ work: LabWork, other: RegionFilter, times: Int, _ news: @escaping @Sendable (MemoryNews) -> Void = { _ in }) {
        (self.work, self.other, others, self.news) = (work, other, Shared(times), news)
    }
    /// Where the pages began that were asked for.
    var pages: [Int] { asks.value }
    func start() { news(.opened) }
    /// All that was asked for is answered.
    func rest() async { await withCheckedContinuation { done in queue.async { done.resume() } } }
    func stop() {}
    func cancel() {}
    func ask(_ question: MemoryAsk, _ answer: @escaping @Sendable (Result<MemoryAnswer, MemoryNo>) -> Void) {
        queue.async { [self] in
            if case .regions(_, let from) = question {
                asks.change { $0.append(from) }
                if from > 0, others.change({ $0 -= 1; return $0 >= 0 }) { _ = try? work.answer(.regions(other, from: 0)) }
            }
            do { answer(MemoryAnswer.of(.success(try work.answer(try LabCall.of(question))))) } catch { answer(.failure(.over)) }
        }
    }
}

/// #3462: walks through the regions that are under way at the same time do not disturb each other.
@MainActor
final class ProcessLabWalkTests: XCTestCase {
    private nonisolated static let size: UInt64 = 0x4000, count = 2500, writable = 1500
    private nonisolated static func start(_ number: Int) -> UInt64 { 0x1_0000_0000 + UInt64(number) * 2 * size }

    /// 2,500 regions with room between them; 1,500 of them can be written.
    private func work() throws -> LabWork {
        var calls = MachCalls()
        let one = TargetIdentity(pid: 4711, version: 1)
        calls.identity = { _ in one }
        calls.pageSize = { _ in Int(Self.size) }
        calls.region = { _, address, _ in
            let base = Self.start(0), number = address < base ? 0 : Int((address - base + Self.size) / (2 * Self.size))
            guard number < Self.count else { return (KERN_INVALID_ADDRESS, MapEntry(start: 0, size: 0)) }
            // Two of five can only be read.
            return (KERN_SUCCESS, MapEntry(start: Self.start(number), size: Self.size, protection: number % 5 < 3 ? VM_PROT_READ | VM_PROT_WRITE : VM_PROT_READ))
        }
        calls.read = { _, _, buffer in
            for index in buffer.indices { buffer[index] = 5 }
            return (KERN_SUCCESS, UInt64(buffer.count))
        }
        return LabWork(try MachReader(port: 0, expecting: one, calls: calls), settings: ScanSettings(folder: tempDir(), workers: 1, freeSpace: { 1 << 50 })) { _ in }
    }
    private func opened(other: RegionFilter, times: Int) async throws -> (session: ProcessLabSession, tool: LabWorkTool) {
        let work = try work(), made = Shared<LabWorkTool?>(nil)
        let session = ProcessLabSession(locale: Locale(identifier: "en_US"), clock: Self.clock) { _, news in
            let tool = LabWorkTool(work, other: other, times: times, news)
            made.value = tool
            return tool
        }
        addTeardownBlock { @MainActor in session.close() }
        session.open(LabSessionRig.program(7))
        await eventually("open") { session.state == .open }
        return (session, try XCTUnwrap(made.value))
    }
    /// It never beats.
    private static let clock = ProcessLabClock(every: { LabSessionRig.Beat($0, true, $1) }, once: { LabSessionRig.Beat($0, false, $1) })

    // MARK: each of the three, with another filter in turn between its pages

    /// The range leaves out the first region and the last 100, so the pages have to be walked through.
    private func amount(times: Int) async throws -> (bytes: UInt64?, pages: [Int]) {
        let (session, tool) = try await opened(other: .all, times: times), amount = ProcessLabAmount(session)
        session.send(.start(PlaceText.hex(Self.start(1))))
        session.send(.end(PlaceText.hex(Self.start(Self.count - 100))))
        await settle()
        let known = tool.pages.count
        amount.isSeen = true
        await eventually("counted") { amount.bytes != nil || tool.pages.dropFirst(known).count == 8 }
        await tool.rest()
        await settle()
        return (amount.bytes, Array(tool.pages.dropFirst(known)))
    }

    func testTheAmountIsThatOfItsOwnFilter() async throws {
        let want = UInt64(Self.writable - 60 - 1) * Self.size
        let calm = try await amount(times: 0)
        XCTAssertEqual(calm.bytes, want)
        XCTAssertEqual(calm.pages, [0, 1000])
        let (bytes, pages) = try await amount(times: 2)
        XCTAssertEqual(bytes, want)
        XCTAssertEqual(pages, [0, 1000, 0, 1000, 0, 1000], "anew after each other walk")
    }

    func testTheAmountIsNotKnownAfterTooManyOthers() async throws {
        let (bytes, pages) = try await amount(times: .max)
        XCTAssertTrue(bytes == nil)
        XCTAssertEqual(pages, [0, 1000, 0, 1000, 0, 1000, 0, 1000])
    }

    private func window(times: Int) async throws -> (shown: ProcessLabRegionsShown, words: String, pages: [Int]) {
        let (session, tool) = try await opened(other: .usual, times: times)
        let model = ProcessLabRegions(session: session, clock: Self.clock, now: { 100 }, run: { $0() }, map: { _, _ in nil })
        addTeardownBlock { @MainActor in model.close() }
        model.isVisible = true
        await eventually("read") { model.shown != nil }
        let shown = try XCTUnwrap(model.shown)
        return (shown, model.words.sum(shown), tool.pages)
    }

    func testTheWindowOfTheRegionsShowsAllOfThem() async throws {
        let (shown, words, pages) = try await window(times: 1)
        XCTAssertEqual(shown.rows.map(\.start), (0..<Self.count).map(Self.start))
        XCTAssertFalse(words.contains("not whole"), words)
        XCTAssertEqual(pages, [0, 1000, 0, 1000, 2000])
    }

    func testTheWindowOfTheRegionsSaysThatSomeAreMissing() async throws {
        let (shown, words, pages) = try await window(times: .max)
        XCTAssertEqual(shown.rows.count, 1000)
        XCTAssertTrue(words.contains("There may be more: the list is not whole"), words)
        XCTAssertEqual(pages.count, 8)
    }

    func testTheWindowOfTheBytesHasAllRegions() async throws {
        let (session, tool) = try await opened(other: .usual, times: 1), source = ProcessLabBytesSource(try XCTUnwrap(session.byteSource))
        let found = await source.regions()
        XCTAssertEqual(found?.all.map(\.memory.start), (0..<Self.count).map(Self.start))
        XCTAssertEqual(found?.isWhole, true)
        XCTAssertEqual(tool.pages, [0, 1000, 0, 1000, 2000])
    }

    func testTheWindowOfTheBytesDoesNotSayThatNothingLiesThere() async throws {
        let (session, tool) = try await opened(other: .usual, times: .max)
        let model = ProcessLabBytes(session: session, libraries: { nil }, clock: Self.clock, now: { 100 }, names: { _ in nil })
        addTeardownBlock { @MainActor in model.close() }
        model.isVisible = true
        await eventually("there") { model.view != nil }
        // The last region is there, and its page of the list never came.
        let last = Self.start(Self.count - 1)
        model.show(last)
        await eventually("said") { model.message != nil }
        XCTAssertEqual(model.message, "It is not known whether anything lies at \(PlaceText.hex(last)): the list of regions is not whole. The view stays where it was.")
        XCTAssertEqual(tool.pages.count, 16, "two walks, each given up after its fourth beginning")
        model.view?.go(to: ByteViewModel.Place(top: last, selection: nil))
        model.look()
        XCTAssertEqual(model.info, "It is not known whether anything lies at \(PlaceText.hex(last))")
        (model.find.kind, model.find.text) = (.bytes, "07 07")
        model.look(for: .next)
        await eventually("looked") { model.find.phase == .idle && model.find.words != nil }
        XCTAssertEqual(model.find.words, "Not found. The list of regions is not whole: there may be more to look through.")
        tool.others.value = 0
        model.show(last)
        await eventually("gone there") { model.message == nil }
        model.look()
        XCTAssertTrue(model.info.hasPrefix("Region "), "read again, all of them are there")
    }

    // MARK: the walk

    private static func region(_ start: UInt64, _ size: UInt64 = 0x1000) -> MachRegion {
        MachRegion(memory: MemoryRegion(start: start, size: size), protection: 3, tag: 0)
    }
    private static func page(_ starts: UInt64..., size: UInt64 = 0x1000, isWhole: Bool = true) -> MachMap { MachMap(regions: starts.map { region($0, size) }, isWhole: isWhole) }

    /// The first page is of a list of three regions of 4 KB; each second page has one thing that such a list cannot have.
    func testAPageOfAnotherListBeginsTheWalkAnew() {
        let first = Self.page(0x1000, 0x3000), bytes: UInt64 = 0x3000
        let others: [(String, MachMap, UInt64, Int)] = [
            ("another count", Self.page(0x5000), bytes, 4), ("other bytes", Self.page(0x5000), bytes + 0x1000, 3), ("not whole", Self.page(0x5000, isWhole: false), bytes, 3),
            ("nothing", Self.page(), bytes, 3), ("more than is missing", Self.page(0x5000, 0x7000), bytes, 3),
            ("before the end of the last one", Self.page(0x3FFF), bytes, 3), ("another sum", Self.page(0x5000, size: 0x2000), bytes, 3),
        ]
        for (what, page, sum, count) in others {
            var walk = RegionWalk(most: 100)
            walk.take(first, bytes: bytes, count: 3)
            XCTAssertEqual(walk.from, 2, what)
            walk.take(page, bytes: sum, count: count)
            XCTAssertEqual(walk.from, 0, what)
            XCTAssertFalse(walk.isOver || walk.isWhole, what)
            // And nothing of the lists before counts.
            walk.take(Self.page(0x1000), bytes: 0x2000, count: 2)
            walk.take(Self.page(0x2000), bytes: 0x2000, count: 2)
            XCTAssertTrue(walk.isOver && walk.isWhole, what)
            XCTAssertEqual(walk.regions, [Self.region(0x1000), Self.region(0x2000)], what)
        }
    }

    func testAWalkGivesUpAfterThreeNewBeginnings() {
        var walk = RegionWalk(most: 100), begun = 0
        for _ in 0..<50 where !walk.isOver {
            if walk.from == 0 { begun += 1 }
            walk.take(Self.page(walk.from == 0 ? 0x1000 : 0x5000), bytes: 0x2000, count: walk.from == 0 ? 2 : 3)
        }
        XCTAssertTrue(walk.isOver)
        XCTAssertEqual(begun, 4)
        XCTAssertFalse(walk.isOneList || walk.isWhole)
        XCTAssertEqual(walk.regions, [Self.region(0x1000)], "what it has")
    }

    func testTheEndsOfAWalk() {
        var none = RegionWalk(most: 100), cut = RegionWalk(most: 100), full = RegionWalk(most: 2)
        none.take(Self.page(), bytes: 0, count: 0)
        XCTAssertTrue(none.isOver && none.isWhole, "a program with no regions")
        cut.take(Self.page(0x1000, isWhole: false), bytes: 0x1000, count: 1)
        XCTAssertTrue(cut.isOver && cut.isOneList && !cut.isWhole, "the tool itself did not come to the end")
        full.take(Self.page(0x1000, 0x2000), bytes: 0x3000, count: 3)
        XCTAssertTrue(full.isOver && !full.isOneList && !full.isWhole, "more than are taken")
        var high = RegionWalk(most: 100)
        high.take(MachMap(regions: [Self.region(.max - 0xFFF, 0x2000)], isWhole: true), bytes: 0x3000, count: 2)
        high.take(Self.page(0x1000), bytes: 0x3000, count: 2)
        XCTAssertEqual(high.from, 0, "nothing comes after the end of all addresses")
    }

    // MARK: waiting

    private func settle() async { for _ in 0..<6 { await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } } } }
    private func eventually(_ what: String, _ isSo: () -> Bool) async {
        let end = ContinuousClock.now + .seconds(60)
        while !isSo(), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(isSo(), what)
    }
}
