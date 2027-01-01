import Foundation
@testable import ProcessMemoryCore
@testable import ProcessMemoryToolCore
import XCTest

/// #3620: saved starts with real memory: the suite's own practice program is ended and started anew, and the tool's work (LabWork) searches in it and
/// checks. Only these children are read, each by the port it handed over itself (PracticeRig).
final class ProcessMemoryToolRestartTests: XCTestCase {
    private typealias Trouble = MemoryPracticeTests.Trouble

    /// From the start of the program's own file, so it is the same in each start.
    private struct Way: Hashable { let distance: UInt64, offsets: [Int64] }

    /// One start of the practice program, and the work of a tool that has it open.
    private final class Start: @unchecked Sendable {   // used by one test, on its own thread
        let rig: PracticeRig, work: LabWork
        /// Of "chain": `base`, a fixed place, leads to it over two pointers.
        let value: UInt64
        let base: UInt64, number: UInt64
        private let told = Shared<[LabNews?]>([]), isTold = DispatchSemaphore(value: 0)
        private var isOver = false

        init(_ folder: URL) throws {
            let rig = try PracticeRig()
            self.rig = rig
            do {
                let places = try rig.addresses(), reader = try rig.reader()
                (value, base, number) = (try XCTUnwrap(places["chain"]), try XCTUnwrap(places["base"]), try XCTUnwrap(places["i64"]))
                let middle = try reader.bytes(base, 8).withUnsafeBytes { try XCTUnwrap($0.count == 8 ? $0.loadUnaligned(as: UInt64.self) : nil) }
                let known = [value, base, number, middle]
                var source = PointerMapJob.Source(reader)
                let all = source.map
                // Without the large empty rooms the system sets aside for small pieces: this build is slow.
                source.map = { filter throws(ReadFault) in
                    let map = try all(filter)
                    return MachMap(regions: map.regions.filter { one in one.memory.size < 32 << 20 || known.contains { $0 >= one.memory.start && $0 - one.memory.start < one.memory.size } }, isWhole: map.isWhole)
                }
                work = LabWork(reader, settings: ScanSettings(folder: folder, workers: 1, freeSpace: { 1 << 50 }), mapSource: source) { [told, isTold] news in
                    told.change { $0.append(news) }
                    isTold.signal()
                }
            } catch {
                rig.end()
                throw error
            }
        }

        /// The program ends, and then the tool lets go of all it has of it.
        func end() {
            guard !isOver else { return }
            isOver = true
            rig.end()
            work.clear()
        }

        func next() throws -> LabNews {
            guard isTold.wait(timeout: .now() + 60) == .success, let news = told.change({ $0.isEmpty ? nil : $0.removeFirst() }) else { throw Trouble(description: "no word") }
            return news
        }

        /// The fixed number holds this address now, as a pointer would.
        func plant(_ address: UInt64) throws { XCTAssertEqual(try rig.child.ask("set i64 \(address)"), "ok i64 \(address)") }

        func makeMap() throws {
            XCTAssertEqual(try work.answer(.mapStart(MemoryMapWish())), .started)
            guard case .mapMade = try next() else { throw Trouble(description: "no map") }
        }

        func search(_ starts: [UInt32] = []) throws -> Set<Way> {
            var settings = PointerSearchSettings()
            (settings.depth, settings.largestOffset) = (2, 0x20)
            XCTAssertEqual(try work.answer(.pathsStart(MemoryPathsWish(target: value, settings: settings), starts: starts)), .started)
            guard case .pathsFound(let found) = try next(), found.end == .done else { throw Trouble(description: "no paths") }
            return try ways()
        }

        func check() throws -> LabNews {
            XCTAssertEqual(try work.answer(.checkPaths(value)), .started)
            return try next()
        }

        func rows() throws -> [MemoryPath] {
            guard case .paths(let page) = try work.answer(.paths(from: 0, count: 1000, bytes: 4)) else { throw Trouble(description: "no page") }
            return page.rows
        }
        func ways() throws -> Set<Way> { Set(try rows().map { Way(distance: $0.distance, offsets: $0.offsets) }) }

        /// The open file, as Prosper gets it.
        func handed(_ call: LabCall) throws -> LabHanded {
            guard case .handed(let handed) = try work.answer(call) else { throw Trouble(description: "not handed over") }
            return handed
        }
    }

    /// Anew until the value lies elsewhere than before, for macOS may give the same place. Each ends with the row, also with one that fails.
    private func start(awayFrom before: UInt64? = nil) throws -> Start {
        for _ in 0..<5 {
            let start = try Start(tempDir())
            addTeardownBlock { start.end() }
            if start.value != before { return start }
            start.end()
        }
        throw XCTSkip("the value lay at the same address in five starts")
    }

    func testAfterARestartTheKnownWayIsFoundAndOneByChanceIsNot() throws {
        let first = try start()
        // By chance: a fixed number that is the value's address in this start, and in the next one an address beside the new one.
        try first.plant(first.value)
        try first.makeMap()
        let program = try XCTUnwrap(first.work.map.made?.libraries.first { $0.entry.isProgram }?.entry.start)
        let known = Way(distance: first.base - program, offsets: [0x10, 0x18]), place = first.number - program
        XCTAssertEqual(try first.search(), [known, Way(distance: place, offsets: [0])])
        let saved = try first.handed(.handMap(first.value))
        first.end()
        XCTAssertFalse(first.rig.child.process.isRunning)

        let second = try start(awayFrom: first.value)
        XCTAssertNotEqual(second.value, first.value, "it moved")
        try second.plant(second.value - 0x10)
        try second.makeMap()
        let chance = Way(distance: place, offsets: [0x10])
        XCTAssertEqual(try second.search(), [known, chance], "without the saved start")
        let both = try second.handed(.handPaths)
        XCTAssertEqual(try second.work.answer(.takeStart(1, address: first.value, saved)), .startTaken(isOtherBuild: false))
        XCTAssertEqual(try second.search([1]), [known])
        let one = try second.handed(.handPaths)
        second.end()

        let third = try start(awayFrom: second.value)
        XCTAssertNotEqual(third.value, second.value, "it moved")
        for (list, count) in [(one, UInt64(1)), (both, 2)] {
            XCTAssertEqual(try third.work.answer(.takePaths(list)), .pathsTaken(count: count, depth: 2))
            XCTAssertEqual(try third.check(), .pathsChecked(MemoryPathsChecked(before: count, kept: 1)))
            XCTAssertEqual(try third.ways(), [known])
            XCTAssertEqual(try third.rows().map(\.now), [.at(third.value, littleEndian(Int32(777)))], "read in the program as it runs")
        }
    }
}
