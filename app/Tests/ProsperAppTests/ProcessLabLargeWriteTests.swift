import AppKit
import SwiftUI
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp

/// #3532: loading saved memory and filling a range, over a made-up program that is read and written. The file lies in the row's own
/// folder; no panel, no window on screen.
@MainActor
final class ProcessLabLargeWriteTests: XCTestCase {
    /// Regions with their bytes, as the tool reads and writes them.
    private final class Program: ProcessLabBytesMemory, @unchecked Sendable {       // all under `lock`
        private let lock = NSLock()
        private var parts: [(start: UInt64, bytes: [UInt8], rights: Int32)], asked = 0, changes: [[MemoryChange]] = [], bad: Set<UInt64> = []
        var build: UUID? = ProcessLabLargeWriteTests.build
        init(_ parts: [(UInt64, [UInt8], Int32)]) { self.parts = parts.map { ($0.0, $0.1, $0.2) } }
        var reads: Int { lock.withLock { asked } }
        var written: [[MemoryChange]] { lock.withLock { changes } }
        func cannotRead(_ page: UInt64) { lock.withLock { _ = bad.insert(page) } }
        func build(at start: UInt64) async -> UUID? { build }
        func regions() async -> ByteRegions? { lock.withLock { ByteRegions(parts.map { ByteFindTests.region($0.start, UInt64($0.bytes.count), $0.rights) }) } }
        func values(_ spots: [MemorySpot]) async -> [[UInt8]?]? { lock.withLock { asked += 1 }; return spots.map { bytes($0.address, $0.count) } }
        private func at(_ address: UInt64, _ count: Int) -> (Int, Range<Int>)? {
            guard let part = parts.firstIndex(where: { address >= $0.start && address - $0.start < UInt64($0.bytes.count) }) else { return nil }
            let from = Int(address - parts[part].start)
            return from + count <= parts[part].bytes.count ? (part, from..<from + count) : nil
        }
        func bytes(_ address: UInt64, _ count: Int) -> [UInt8]? {
            lock.withLock { bad.contains(address & ~4_095) ? nil : at(address, count).map { Array(parts[$0.0].bytes[$0.1]) } }
        }
        func put(_ bytes: [UInt8], at address: UInt64) { lock.withLock { if let (part, range) = at(address, bytes.count) { parts[part].bytes.replaceSubrange(range, with: bytes) } } }
        /// As MachWriter answers.
        func change(_ list: [MemoryChange], unsure: UInt64?) -> [MemoryChanged] {
            lock.withLock {
                changes.append(list)
                return list.map { change in
                    guard let (part, range) = at(change.address, change.new.count) else { return .notWritable(.nothingThere) }
                    guard parts[part].rights & 2 != 0 else { return .notWritable(.protected) }
                    let now = Array(parts[part].bytes[range])
                    guard now == change.expected else { return .otherBytes(now) }
                    parts[part].bytes.replaceSubrange(range, with: change.new)
                    return change.address == unsure ? .notConfirmed(now: now) : .written(old: now)
                }
            }
        }
    }
    private final class Hands {
        var said: [String] = [], closed = 0
        /// Before the answer to this question for a change, counted from 1. true: it is not answered.
        var before: (Int) async -> Bool = { _ in false }
        var changes = 0, refusal: [Int: MemoryNo] = [:], unsure: UInt64?
    }
    private struct Stage { let rig: LabSessionRig, program: Program, hands: Hands, dir: URL; var url: URL { dir.appendingPathComponent("Memory.prospermemory") } }

    private nonisolated static let base: UInt64 = 0x1_0000_0000, heap: UInt64 = 0x2_0000_0000, solid: UInt64 = 0x3_0000_0000
    private nonisolated static let build = UUID(uuidString: "0F1E2D3C-0000-4000-8000-00000000000A")
    private nonisolated static func numbers(_ count: Int, _ add: Int = 0) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: ($0 &* 31 >> 3) &+ add) } }
    private nonisolated static let libraries = PlaceLibraries([PlaceEntry(name: "Shop", path: "/Applications/Shop.app/Contents/MacOS/Shop", start: base, size: 0x8000, isProgram: true),
                                                   PlaceEntry(name: "libone.dylib", path: "/usr/lib/libone.dylib", start: heap, size: 0x8000)], number: 1)
    private static func small() -> Program { Program([(base, numbers(0x8000), 3), (heap, numbers(0x8000), 3), (solid, numbers(0x4000), 1)]) }

    private func stage(_ program: Program? = nil, allowed: Bool = true, name: String = "Shop", label: String = #function) async -> Stage {
        _ = ThemeStore.shared
        let rig = LabSessionRig()
        await rig.open(LabSessionRig.program(7, name: name))
        if allowed { await rig.say(.mayChange(.yes)) }
        return Stage(rig: rig, program: program ?? Self.small(), hands: Hands(), dir: tempDir(label))
    }
    private struct Part { var start: UInt64, bytes: [[UInt8]?], library: String? = nil, region = "MALLOC_SMALL" }
    private func save(_ s: Stage, _ parts: [Part], program: String = "Shop", version: String? = "1.2", bundle: String? = "com.example.shop", build: UUID? = ProcessLabLargeWriteTests.build) throws {
        var head = SavedMemoryHead(made: Date(timeIntervalSince1970: 1_700_000_000), parts: parts.map { part in
            var one = SavedMemoryPart(start: part.start, count: UInt64(part.bytes.reduce(0) { $0 + ($1?.count ?? 0x1000) }))
            (one.library, one.region) = (part.library, part.region)
            return one
        })
        (head.program, head.programVersion, head.bundleID, head.build) = (program, version, bundle, build)
        let writer = try SavedMemoryWriter(head, to: s.url, isPlain: false)
        for bytes in parts.flatMap(\.bytes) { try writer.add(bytes, count: bytes?.count ?? 0x1000) }
        try writer.finish()
    }
    private func seams(_ model: ProcessLabLargeWrite, _ s: Stage) {
        let hands = s.hands
        (model.announce, model.close) = ({ hands.said.append($0) }, { hands.closed += 1 })
        addTeardownBlock { @MainActor in model.end() }
    }
    private func load(_ s: Stage, hand: ProcessLabHand? = nil, isVisible: Bool = true) async -> ProcessLabLoadMemory {
        let program = s.program, model = ProcessLabLoadMemory(s.rig.session, hand: hand, libraries: { Self.libraries }, source: { _ in program })
        seams(model, s)
        model.isVisible = isVisible
        model.version = { _ in "1.2" }
        model.begin(s.url)
        await eventually(s, "the file is known") { model.refused != nil || model.regions != nil && model.match != nil || !model.isOpen }
        if isVisible { await compared(s, model) }
        return model
    }
    private func fill(_ s: Stage, _ range: ClosedRange<UInt64>) async -> ProcessLabFill {
        let program = s.program, model = ProcessLabFill(s.rig.session, hand: nil, libraries: { Self.libraries }, source: { _ in program })
        seams(model, s)
        model.begin(range)
        await eventually(s, "the regions are known") { model.regions != nil }
        await compared(s, model)
        return model
    }
    private func compared(_ s: Stage, _ model: ProcessLabLargeWrite) async { await eventually(s, "it is compared") { model.isCompared || model.wrong != nil || model.fault != nil || (model as? ProcessLabLoadMemory)?.rows.allSatisfy { $0.range == nil } == true } }

    /// The tool answers meanwhile.
    private func eventually(_ s: Stage, _ what: String, file: StaticString = #filePath, line: UInt = #line, _ isSo: () -> Bool) async {
        let end = ContinuousClock.now + .seconds(60)
        repeat {
            await s.rig.settle()
            await serve(s)
            if isSo() { return }
            try? await Task.sleep(for: .milliseconds(1))
        } while ContinuousClock.now < end
        XCTFail(what, file: file, line: line)
    }
    private func serve(_ s: Stage) async {
        while let ask = s.rig.tool.open.first?.ask {
            switch ask {
            case .change(let list):
                s.hands.changes += 1
                let number = s.hands.changes
                if await s.hands.before(number) { return }
                if let no = s.hands.refusal[number] { await s.rig.answer(.failure(no)) } else { await s.rig.answer(.success(.changed(s.program.change(list, unsure: s.hands.unsure)))) }
            case .values(let spots): await s.rig.answer(.success(.values(spots.map { s.program.bytes($0.address, $0.count) })))
            case .pause: await s.rig.answer(.success(.paused(true)))
            case .letGo: await s.rig.answer(.success(.holding(0)))
            default: await s.rig.answer(.failure(.busy))
            }
        }
    }
    private func run(_ s: Stage, _ model: ProcessLabLargeWrite, file: StaticString = #filePath, line: UInt = #line) async {
        XCTAssertTrue(model.canWrite, "it can be written", file: file, line: line)
        model.enter()
        await eventually(s, "it is over", file: file, line: line) { model.phase == .done }
    }
    private func acts(_ s: Stage) -> [ProcessLabChangeFrom] { s.rig.session.changes.acts.map(\.from) }

    private func row(_ m: ProcessLabLoadMemory, _ number: Int) throws -> ProcessLabLoadMemory.Row { try XCTUnwrap(m.rows.dropFirst(number).first) }

    // MARK: loading

    func testWhatIsSavedIsLoadedAtTheSameAddressAndItsHoleStays() async throws {
        let settings = Preferences.defaults.dictionaryRepresentation().mapValues { "\($0)" }, s = await stage()
        var new = Self.numbers(0x1000)
        new.replaceSubrange(0x10..<0x14, with: [1, 1, 1, 1])
        let last = Self.numbers(0x3000).suffix(0x1000).map { $0 ^ 0xFF }
        try save(s, [Part(start: Self.heap, bytes: [new, nil, Array(last)])])
        let m = await load(s), row = try XCTUnwrap(m.rows.first), old = Self.numbers(0x8000)
        let differ = UInt64((0x10..<0x14).count { old[$0] != 1 } + 0x1000)
        XCTAssertEqual(m.match, .same)
        XCTAssertNil(m.warning)
        XCTAssertTrue(m.about.hasPrefix("Saved from \u{201C}Shop\u{201D}, version 1.2, on Nov 1"), m.about)
        XCTAssertEqual(row.was.components(separatedBy: " \u{B7} ").first, "0x200000000 to 0x200002FFF")
        XCTAssertEqual(row.to, "0x200000000")
        XCTAssertEqual(m.lines(row), ["The same address.", "\(m.number(differ)) bytes differ from what lies there now.", "4,096 bytes could not be read when it was saved: what lies there now stays."])
        XCTAssertEqual(m.sum, "Will be written: \(m.number(differ)) bytes in 1 range.")
        XCTAssertEqual(s.program.written.count, 0, "nothing is written before the press")
        await run(s, m)
        XCTAssertEqual(m.result, "Loaded from a file. \(m.number(differ)) bytes were different and were written.")
        XCTAssertEqual(s.hands.said, [m.result])
        XCTAssertTrue(s.program.bytes(Self.heap, 0x8000) == new + old[0x1000..<0x2000] + last + old[0x3000...], "other bytes")
        XCTAssertLessThanOrEqual(s.program.written.joined().reduce(0) { $0 + $1.new.count }, 0x1004, "equal bytes are not written")
        // One line, put back whole.
        XCTAssertEqual(acts(s), [.loaded])
        let kept = KeptTableModel(locale: Locale(identifier: "en_US")), hand = ProcessLabHand(s.rig.session, kept)
        var report: ProcessLabBackReport?
        hand.putBack(ProcessLabBack.places(try XCTUnwrap(s.rig.session.changes.acts.first).items), lettingGo: []) { report = $0 }
        await eventually(s, "it is put back") { report != nil }
        XCTAssertEqual(report?.others.count, 0)
        XCTAssertTrue(s.program.bytes(Self.heap, 0x8000) == old, "as before")
        XCTAssertEqual(Preferences.defaults.dictionaryRepresentation().mapValues { "\($0)" }, settings, "nothing of it is in the settings")
        m.enter()
        XCTAssertEqual(s.hands.closed, 1)
    }

    func testARangeOfALibraryGoesWithItAndOneIsMovedAlone() async throws {
        let s = await stage(), one = [UInt8](repeating: 0xEE, count: 16)
        // It lay elsewhere then.
        try save(s, [Part(start: 0x9_0000_1000, bytes: [one], library: "libone.dylib+1000"), Part(start: Self.base + 0x40, bytes: [one], library: "program+40"), Part(start: 0x9_9000_0000, bytes: [one], library: "libgone.dylib+8")])
        let m = await load(s)
        XCTAssertEqual(m.rows.map(\.to), ["0x200001000", "0x100000040", ""])
        XCTAssertTrue(try XCTUnwrap(m.rows.first).why.hasPrefix("The same distance from its library, which lies elsewhere now"))
        XCTAssertEqual(m.rows.map { m.isOn($0) }, [true, true, false])
        XCTAssertEqual(m.trouble(try row(m, 2))?.hasSuffix("Type an address."), true)
        m.move(1, to: "0x200001008")
        XCTAssertEqual(m.sum, "Two of these ranges would go to the same addresses.")
        XCTAssertFalse(m.canWrite)
        m.move(1, to: "program+100")
        await compared(s, m)
        XCTAssertEqual(m.rows.first?.to, "0x200001000", "the others stay")
        await run(s, m)
        XCTAssertEqual(s.program.bytes(Self.heap + 0x1000, 16), one)
        XCTAssertEqual(s.program.bytes(Self.base + 0x100, 16), one)
        XCTAssertEqual(s.program.bytes(Self.base + 0x40, 16), Array(Self.numbers(0x50).suffix(16)))
    }

    func testAnotherProgramIsSaidAndNothingOfItIsTicked() async throws {
        let s = await stage(), one = [UInt8](repeating: 0xEE, count: 8), other = UUID()
        let all: [(String, String?, String?, UUID?, ProcessLabLoadMemory.Match)] = [
            ("Shop", "1.2", "com.example.other", Self.build, .otherProgram), ("Else", "1.2", nil, Self.build, .otherProgram), ("Shop", "1.3", "com.example.shop", Self.build, .otherVersion),
            ("Shop", "1.2", "com.example.shop", other, .otherVersion), ("Shop", "1.2", "com.example.shop", nil, .unknown)]
        for (program, version, bundle, build, match) in all {
            try save(s, [Part(start: Self.heap, bytes: [one])], program: program, version: version, bundle: bundle, build: build)
            let m = await load(s), row = try XCTUnwrap(m.rows.first)
            XCTAssertEqual(m.match, match)
            XCTAssertNotNil(m.warning)
            XCTAssertFalse(m.isOn(row))
            XCTAssertFalse(m.canWrite)
            XCTAssertEqual(m.lines(row).last, "8 bytes differ from what lies there now.", "also of what is not ticked")
            m.enter()
            XCTAssertEqual(m.phase, .form)
            m.tick(0, true)
            await compared(s, m)
            XCTAssertTrue(m.canWrite, "it is allowed")
            m.end()
        }
        XCTAssertEqual(s.program.written.count, 0)
    }

    func testEqualBytesWriteNothing() async throws {
        let s = await stage()
        try save(s, [Part(start: Self.heap, bytes: [Self.numbers(0x1000)])])
        let m = await load(s)
        XCTAssertEqual(m.sum, ProcessLabLargeWrite.same)
        m.enter()
        XCTAssertEqual(m.phase, .form)
        XCTAssertEqual(s.hands.changes, 0)
    }

    func testEachRangeThatCannotBeWrittenSaysWhy() async throws {
        let s = await stage(), two: [[UInt8]?] = [[7, 7]]
        s.program.cannotRead(Self.heap + 0x4000)
        try save(s, [Part(start: 0x5000, bytes: two), Part(start: Self.solid, bytes: two), Part(start: Self.heap + 0x7FFF, bytes: two), Part(start: 0x9000, bytes: two), Part(start: Self.heap, bytes: [nil]), Part(start: Self.heap + 0x4000, bytes: two)])
        let m = await load(s)
        m.move(3, to: "0xFFFFFFFFFFFFFFFF")
        await eventually(s, "it is compared") { m.isCompared }
        XCTAssertEqual(m.rows.map { m.trouble($0) }, ["There is no memory at 0x5000.", "The memory at 0x300000000 cannot be written.", "It goes past the end of its region at 0x200007FFF.", "It would go past the last address there is.",
                                                  "None of it could be read when it was saved.", "The bytes at 0x200004000 cannot be read now, so they are not written."])
        XCTAssertFalse(m.rows.contains { m.isOn($0) })
        XCTAssertFalse(m.canWrite)
        m.tick(3, false)
        m.tick(3, true)
        XCTAssertEqual(try row(m, 3).isTicked, false, "it cannot be ticked")
        m.move(3, to: "")
        XCTAssertEqual(m.trouble(try row(m, 3)), "The address is empty.")
        m.move(3, to: "0xFFFFFFFFFFFFFFFE")
        await compared(s, m)
        XCTAssertEqual(m.trouble(try row(m, 3)), "There is no memory at 0xFFFFFFFFFFFFFFFE.")
        XCTAssertEqual(s.hands.changes, 0)
    }

    func testARangeMayGoOnInTheNextRegionOnlyWhereItLay() async throws {
        let s = await stage(Program([(Self.heap, Self.numbers(0x1000), 3), (Self.heap + 0x1000, Self.numbers(0x1000), 3)]))
        try save(s, [Part(start: Self.heap + 0xFFE, bytes: [[9, 9, 9, 9]])])
        let m = await load(s), row = try XCTUnwrap(m.rows.first)
        XCTAssertTrue(m.isOn(row))
        m.move(0, to: "0x200000FFD")
        XCTAssertEqual(m.trouble(try XCTUnwrap(m.rows.first)), "It goes past the end of its region at 0x200000FFF.")
    }

    func testAFileThatIsRefusedOrCannotBeReadWritesNothing() async throws {
        let s = await stage()
        try Data("PNG, or anything else that is long enough".utf8).write(to: s.url)
        let m = await load(s)
        XCTAssertEqual(m.sum, "This file is no saved memory.")
        XCTAssertFalse(m.canWrite)
    }

    func testAFileThatChangedWhileTheSheetIsOpenIsRefusedAtTheWrite() async throws {
        for way in ["written", "replaced", "gone"] {
            let s = await stage(label: way), part = [Part(start: Self.heap, bytes: [[UInt8](repeating: 0xEE, count: 64)])]
            try save(s, part)
            let m = await load(s)
            switch way {
            case "written":
                let file = try FileHandle(forWritingTo: s.url)
                try file.seekToEnd()
                try file.write(contentsOf: Data([1]))
                try file.close()
            case "replaced": try save(s, part)
            default: XCTAssertEqual(unlink(s.url.path), 0)
            }
            await run(s, m)
            XCTAssertEqual(m.result, ProcessLabLoadMemory.changed + " Nothing was written.", way)
            XCTAssertEqual(s.hands.changes, 0, way)
            XCTAssertTrue(s.program.bytes(Self.heap, 0x8000) == Self.numbers(0x8000), way)
        }
    }

    func testTextsOfAStrangersFileAreCleaned() async throws {
        let bad = "S\u{202E}ho\np" + String(repeating: "\u{301}", count: 900), s = await stage(name: bad)
        try save(s, [Part(start: Self.heap, bytes: [[1]], library: "\u{201C}lib\u{202E}x" + String(repeating: "W", count: 800) + "\u{201D}+1", region: bad)], program: bad, version: bad)
        let m = await load(s), row = try XCTUnwrap(m.rows.first)
        for text in [m.about, m.program, row.was, row.why, m.warning ?? "", m.sum] {
            XCTAssertFalse(text.unicodeScalars.contains { $0 == "\u{202E}" || $0 == "\n" })
            XCTAssertLessThan(text.unicodeScalars.count, 300)
        }
        XCTAssertEqual(ProcessLabWriteSheet.loading(m).title, "Load Saved Memory")
        XCTAssertEqual("\(row)", "Row")
    }

    // MARK: all or nothing

    /// Three questions long, and every byte is another one.
    private static let long = 3 * MemoryChange.most * ProcessLabLargeWrite.longest
    private static func large() -> Program { Program([(heap, numbers(long), 3)]) }
    private func longLoad(_ label: String = #function) async throws -> (Stage, ProcessLabLoadMemory) {
        let s = await stage(Self.large(), label: label)
        try save(s, [Part(start: Self.heap, bytes: [Self.numbers(Self.long).map { $0 ^ 0x80 }])])
        return (s, await load(s))
    }

    func testARefusedPartPutsTheEarlierOnesBackButNotOverWhatTheProgramWrote() async throws {
        let (s, m) = try await longLoad(), own: [UInt8] = [1, 2, 3, 4, 5, 6, 7, 8]
        // Before the third question the program writes: once where ours lies already, once where it is to come.
        s.hands.before = { if $0 == 3 { s.program.put(own, at: Self.heap + 0x100); s.program.put([99], at: Self.heap + 0x8_0000) }; return false }
        await run(s, m)
        var then = Self.numbers(Self.long)
        then.replaceSubrange(0x100..<0x108, with: own)
        then[0x8_0000] = 99
        XCTAssertTrue(s.program.bytes(Self.heap, Self.long) == then, "other bytes")
        XCTAssertTrue(m.result.hasPrefix("The program has changed the bytes at 0x200080000 meanwhile. Of the 785,408 bytes written by then 785,400 were put back. 8 bytes were left alone, since the program has written there: near 0x200000000."), m.result)
        XCTAssertEqual(acts(s), [.loaded, .undo])
        XCTAssertEqual(s.hands.said, [m.result])
    }

    func testARefusalOfTheToolPutsBackToo() async throws {
        let (s, m) = try await longLoad()
        s.hands.refusal = [2: .busy]
        await run(s, m)
        XCTAssertTrue(s.program.bytes(Self.heap, Self.long) == Self.numbers(Self.long), "as before")
        XCTAssertTrue(m.result.hasSuffix("The 262,144 bytes written by then were put back."), m.result)
    }

    func testANotConfirmedPartCountsAsWrittenAndIsSaid() async throws {
        let s = await stage()
        try save(s, [Part(start: Self.heap, bytes: [[UInt8](repeating: 0xEE, count: 8)])])
        s.hands.unsure = Self.heap
        let m = await load(s)
        await run(s, m)
        XCTAssertEqual(m.result, "Loaded from a file. 8 bytes were different and were written. 8 bytes of them are not confirmed: something else lay there when Prosper looked again.")
        XCTAssertEqual(acts(s), [.loaded])
    }

    func testEachWayItEndsInTheMiddle() async throws {
        enum Way: CaseIterable { case cancel, escape, sheet, stopped, ends, closed, other }
        for way in Way.allCases {
            let (s, m) = try await longLoad("\(way)"), before = Self.numbers(Self.long)
            s.hands.before = { number in
                guard number == 2 else { return false }
                let tool = s.rig.tool
                switch way {
                case .cancel: m.cancel()
                case .escape: m.escape()
                case .sheet: m.end()
                case .stopped: await s.rig.say(.mayChange(.takenBack))
                case .ends: await s.rig.say(.over(MemoryOver(.ended, "The program has ended.")))
                case .closed: s.rig.session.close()
                case .other: s.rig.session.open(LabSessionRig.program(8, name: "Other"))
                }
                guard [.ends, .closed].contains(way) else { return false }
                // As the tool answers all that is open when it ends.
                await s.rig.answer(.failure(.over), tool)
                return true
            }
            await run(s, m)
            let now = try XCTUnwrap(s.program.bytes(Self.heap, Self.long))
            switch way {
            case .cancel, .escape, .sheet:
                XCTAssertTrue(now == before, "\(way): all of it is back")
                XCTAssertEqual(m.result, "Cancelled. The 524,288 bytes written by then were put back.", "\(way)")
                XCTAssertEqual(acts(s), [.loaded, .undo], "\(way)")
                if way == .sheet { XCTAssertEqual(s.rig.session.status, m.result, "the lab says it, the sheet is gone") }
            case .stopped:
                XCTAssertTrue(m.result.contains("could not be put back. They stand in \(ProcessLabLargeWrite.list)."), m.result)
                XCTAssertFalse(now == before)
                XCTAssertEqual(acts(s), [.loaded])
            case .other:
                XCTAssertTrue(now == before, "all of it is back, then the other one is opened")
                XCTAssertEqual(m.result, "Cancelled. The 524,288 bytes written by then were put back.")
                XCTAssertEqual(s.rig.session.program?.name, "Other")
                XCTAssertEqual(s.rig.session.state, .opening)
                XCTAssertEqual(s.program.written.count, 4, "nothing goes into another program")
            case .ends, .closed:
                XCTAssertEqual(m.result, "The program is no longer open. 262,144 bytes had been written by then. Prosper does not know whether the next 262,144 bytes were written too. Nothing was put back.", "\(way)")
                XCTAssertEqual(s.program.written.count, 1, "\(way): nothing goes into another program")
                XCTAssertTrue(s.rig.session.changes.acts.isEmpty, "\(way)")
            }
            XCTAssertEqual(s.hands.closed, 0)
        }
    }

    func testTheProgramEndsBeforeThePress() async throws {
        let (s, m) = try await longLoad()
        await s.rig.open(LabSessionRig.program(8, name: "Other"))
        await s.rig.say(.mayChange(.yes))
        XCTAssertEqual(m.sum, ProcessLabLargeWrite.gone)
        m.enter()
        XCTAssertEqual(m.phase, .form)
        XCTAssertEqual(s.hands.changes, 0)
    }

    func testEightBytesGoBackTogether() throws {
        let change = MemoryChange(address: 0x1004, new: [1, 1, 1, 1, 2, 2, 2, 2, 2, 2, 2, 2, 3], expected: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        var now = change.new
        now[5] = 9
        XCTAssertEqual(ProcessLabLargeWrite.rest(change, over: now)?.new, [0, 0, 0, 0, 2, 9, 2, 2, 2, 2, 2, 2, 0])
        (now[0], now[12]) = (9, 9)
        XCTAssertNil(ProcessLabLargeWrite.rest(change, over: now))
        XCTAssertNil(ProcessLabLargeWrite.rest(change, over: [1]))
    }

    func testWhatLiesNearIsOnePlaceAndNoneIsLong() {
        var new = [UInt8](repeating: 0, count: 4_096)
        for at in [0, 64, 129, 4_095] { new[at] = 1 }
        XCTAssertEqual(ProcessLabLargeWrite.spans([UInt8](repeating: 0, count: 4_096), new), [0..<65, 129..<130, 4_095..<4_096])
        XCTAssertEqual(ProcessLabLargeWrite.spans([UInt8](repeating: 1, count: 2_500), [UInt8](repeating: 2, count: 2_500)), [0..<1_024, 1_024..<2_048, 2_048..<2_500])
        XCTAssertEqual(ProcessLabLargeWrite.spans([1], [1]), [])
    }

    // MARK: when it reads and writes

    func testWithoutTheYesNothingIsAskedOfTheTool() async throws {
        let s = await stage(allowed: false)
        try save(s, [Part(start: Self.heap, bytes: [[0xEE]])])
        let m = await load(s)
        XCTAssertTrue(m.isCompared)
        XCTAssertFalse(m.canWrite)
        m.enter()
        m.write(.loaded)
        await s.rig.settle()
        XCTAssertEqual(m.phase, .form)
        XCTAssertEqual(s.rig.tool.asked.count, 0)
        XCTAssertEqual(ProcessLabLargeWrite.whyNot(s.rig.session), ProcessLabLargeWrite.needsRight)
        await s.rig.say(.mayChange(.yes))
        XCTAssertTrue(m.canWrite, "allowed while it is open")
    }

    func testNothingIsReadWhileItIsCoveredOrASearchRuns() async throws {
        let s = await stage()
        try save(s, [Part(start: Self.heap, bytes: [[0xEE]])])
        let m = await load(s, isVisible: false)
        await eventually(s, "it waits") { m.isWaiting }
        XCTAssertEqual(s.program.reads, 0)
        s.rig.session.send(.value("5"))
        s.rig.session.send(.search)
        await s.rig.answer(.success(.started))
        m.isVisible = true
        for _ in 0..<5 { await s.rig.settle() }
        XCTAssertEqual(s.program.reads, 0)
        XCTAssertEqual(m.sum, ProcessLabLargeWrite.waits)
        await s.rig.say(.done(found: 0))
        await compared(s, m)
        XCTAssertEqual(s.program.reads, 1)
        XCTAssertTrue(m.canWrite)
    }

    /// #3601: also by a search that is not on screen.
    func testNothingIsReadWhileAnotherTabSearches() async throws {
        let s = await stage(), session = s.rig.session
        try save(s, [Part(start: Self.heap, bytes: [[0xEE]])])
        let m = await load(s, isVisible: false)
        await eventually(s, "it waits") { m.isWaiting }
        session.send(.value("5"))
        session.send(.search)
        await s.rig.answer(.success(.started))
        session.show(tab: session.newTab())
        m.isVisible = true
        for _ in 0..<5 { await s.rig.settle() }
        XCTAssertEqual(s.program.reads, 0)
        await s.rig.say(.done(found: 0))
        await compared(s, m)
        XCTAssertEqual(s.program.reads, 1)
    }

    func testAPauseComparesOnceMore() async throws {
        let s = await stage()
        try save(s, [Part(start: Self.heap, bytes: [[0xEE, 0xEE]])])
        let m = await load(s)
        XCTAssertEqual(m.moment, ProcessLabLargeWrite.goesOn)
        XCTAssertEqual(m.differs, 2)
        s.program.put([0xEE], at: Self.heap)
        s.rig.session.pressPause()
        await eventually(s, "it was compared with what lies there now") { m.isPaused && m.isCompared && m.differs == 1 }
        XCTAssertEqual(m.moment, ProcessLabLargeWrite.standsStill)
        await run(s, m)
        XCTAssertEqual(s.program.bytes(Self.heap, 2), [0xEE, 0xEE])
    }

    func testAHeldValueInsideIsSaidBeforeAndStaysHeld() async throws {
        let rig = LabHandRig(), ids = rig.rows([5], at: Self.heap)
        await rig.open()
        rig.hand.hold(Set(ids), .still)
        await rig.serve()
        let s = Stage(rig: rig.lab, program: Self.small(), hands: Hands(), dir: tempDir())
        try save(s, [Part(start: Self.heap + 2, bytes: [[0xEE, 0xEE]])])
        let m = await load(s, hand: rig.hand)
        XCTAssertEqual(m.lines(try XCTUnwrap(m.rows.first)).last, "The list holds a value there and puts it back.")
        await run(s, m)
        XCTAssertTrue(m.result.hasSuffix("The list holds a value there and puts it back."), m.result)
        XCTAssertEqual(rig.held.count, 1)
    }

    /// #3593: not before the first part alone: a script may hold a place of a later one while the first is written.
    func testWhatAScriptHoldsMeanwhileIsLetGoBeforeItsPartIsWritten() async throws {
        let s = await stage(Self.large()), kept = KeptTableModel(locale: Locale(identifier: "en_US")), hand = ProcessLabHand(s.rig.session, kept)
        kept.hand = hand
        try save(s, [Part(start: Self.heap, bytes: [Self.numbers(Self.long).map { $0 ^ 0x80 }])])
        let m = await load(s, hand: hand), place = Self.heap + UInt64(Self.long) - 64
        let run = ProcessLabScriptRun(calls: [], limits: .init(), time: ScriptHandTime(), name: "Coins", program: labID(7)) { _ in }
        let way = ProcessLabScriptWay(run, ProcessLabScriptDesk())
        (run.way, way.answer) = (way, true)
        var said: ProcessLabScriptWrote?, asked = 0
        s.hands.before = { number in
            guard number == 1 else { return false }
            hand.hold(by: way, { .value(row: nil, at: place, .number(.int32), bytes: nil) }) { said = $0 }
            let end = ContinuousClock.now + .seconds(60), tool = s.rig.tool
            // The question of the first part stays open meanwhile.
            while said == nil, ContinuousClock.now < end {
                await s.rig.settle()
                guard tool.open.count > 1, let ask = tool.open.last?.ask else { continue }
                switch ask {
                case .values(let spots): tool.answerNewest(.success(.values(spots.map { s.program.bytes($0.address, $0.count) })))
                case .change(let list): tool.answerNewest(.success(.changed(s.program.change(list, unsure: nil))))
                case .hold(let rows): tool.answerNewest(.success(.holding(rows.count)))
                default: tool.answerNewest(.failure(.unreadable))
                }
            }
            XCTAssertEqual(hand.holds.count, 1, "it holds while the first part is written")
            asked = tool.asked.count
            return false
        }
        await self.run(s, m)
        XCTAssertEqual(said, .done)
        let after = Array(s.rig.tool.asked.dropFirst(asked))
        let letGo = after.firstIndex { if case .letGo = $0 { true } else { false } }
        let written = after.firstIndex { if case .change(let list) = $0 { list.contains { place >= $0.address && place - $0.address < UInt64($0.new.count) } } else { false } }
        XCTAssertLessThan(try XCTUnwrap(letGo, "it is let go"), try XCTUnwrap(written, "its part is written"))
        XCTAssertTrue(hand.holds.isEmpty)
        XCTAssertTrue(s.program.bytes(Self.heap, Self.long) == Self.numbers(Self.long).map { $0 ^ 0x80 }, "all of it is written")
        XCTAssertTrue(run.mayAct)
    }

    // MARK: filling

    func testFillWithOneByteThreeOverTenAndAText() async throws {
        let s = await stage(), old = Self.numbers(0x8000), m = await fill(s, Self.heap + 1...Self.heap + 10)
        func around(_ new: [UInt8]) -> [UInt8] { [old[0]] + new + old[(1 + new.count)..<32] }
        XCTAssertEqual(m.with, "00")
        XCTAssertNil(m.cut)
        XCTAssertNil(m.large)
        await run(s, m)
        XCTAssertEqual(s.program.bytes(Self.heap, 32), around([UInt8](repeating: 0, count: 10)))
        XCTAssertEqual(acts(s), [.filled])
        let three = await fill(s, Self.heap + 1...Self.heap + 10)
        three.with = "DE AD 01"
        await compared(s, three)
        XCTAssertEqual(three.cut, "The last repeat is cut: 1 of its 3 bytes fits.")
        await run(s, three)
        XCTAssertEqual(s.program.bytes(Self.heap, 32), around([0xDE, 0xAD, 1, 0xDE, 0xAD, 1, 0xDE, 0xAD, 1, 0xDE]))
        let text = await fill(s, Self.heap + 1...Self.heap + 4)
        (text.isText, text.with) = (true, "h\u{E9}llo")
        await compared(s, text)
        XCTAssertEqual(text.cut, "Only the first 4 of these 6 bytes fit.")
        await run(s, text)
        XCTAssertEqual(s.program.bytes(Self.heap, 5), [old[0], 0x68, 0xC3, 0xA9, 0x6C])
        XCTAssertEqual(s.program.bytes(Self.heap + 5, 6), [0xAD, 1, 0xDE, 0xAD, 1, 0xDE], "nothing past To")
    }

    func testAFillThatCannotBeSaysWhy() async throws {
        let s = await stage(), m = await fill(s, Self.heap...Self.heap + 0x1FFF)
        m.page = 0x1000
        XCTAssertEqual(m.large?.hasPrefix("This fills 8,192 bytes ("), true)
        XCTAssertEqual(m.large?.hasSuffix(", 0x200000000 to 0x200007FFF."), true, m.large ?? "")
        m.page = 0x2000
        XCTAssertNil(m.large, "one page is not above one page")
        for (from, to, with, why) in [("0x200000001", "0x200000000", "00", "To is before From."), ("0x200000000", "0x200008000", "00", "It goes past the end of its region at 0x200007FFF."), ("0x0", "0xFFFFFFFFFFFFFFFF", "00", "There is no memory at 0x0."),
                                      ("0x300000000", "0x300000000", "00", "The memory at 0x300000000 cannot be written."), ("", "0x200000000", "00", "From is empty."), ("0x200000000", "0x200000001", "", "Type at least one byte to fill with."),
                                      ("0x200000000", "0x200000001", "0G", "Word 1 is no byte. A byte is two digits from 0 to 9 and A to F."), ("0x200000000", "0x200000001", "00 ??", "Each byte needs two digits from 0 to 9 and A to F.")] {
            (m.from, m.to, m.with) = (from, to, with)
            XCTAssertEqual(m.sum, why)
            XCTAssertFalse(m.canWrite)
            m.enter()
        }
        XCTAssertEqual(m.phase, .form)
        XCTAssertEqual(s.hands.changes, 0)
    }

    func testOneActKeepsToWhatCanBePutBackToTheByte() async throws {
        let most = ProcessLabChanges.mostOfAct, s = await stage(Program([(Self.heap, [UInt8](repeating: 0, count: most + 0x1000), 3)]))
        XCTAssertLessThanOrEqual(2 * most, ProcessLabChanges.mostBytes, "it and its way back")
        let m = await fill(s, Self.heap...Self.heap + UInt64(most))
        m.with = "01"
        await compared(s, m)
        XCTAssertTrue(m.isTooMuch)
        XCTAssertEqual(m.sum, m.tooMuch)
        XCTAssertTrue(m.sum.contains("put back"))
        XCTAssertFalse(m.canWrite)
        m.to = ProcessLabFiles.hex(Self.heap + UInt64(most) - 1)
        await compared(s, m)
        XCTAssertFalse(m.isTooMuch)
        XCTAssertEqual(m.differs, UInt64(most))
        s.hands.refusal = [32: .busy]
        await run(s, m)
        XCTAssertTrue(m.result.contains("were put back"), m.result)
        XCTAssertEqual(acts(s), [.filled, .undo], "both are still listed")
        XCTAssertEqual(s.program.bytes(Self.heap, most)?.allSatisfy { $0 == 0 }, true)
    }

    // MARK: the sheets and the windows

    private func window(_ s: Stage, _ asked: Shared<Int>, _ made: Shared<[String]>) -> (ProcessLabWindow, ProcessLabModel) {
        let model = ProcessLabModel(session: s.rig.session, picker: LabRig([]).picker, libraries: { _, _ in Self.libraries }), lab = ProcessLabWindow { model }, program = s.program, url = s.url
        (lab.present, lab.rememberFrame, lab.isCovered, lab.quitting, lab.begin) = ({ _ in }, { _ in }, { _ in false }, NotificationCenter(), { _, _ in })
        lab.makeRegions = { session in
            let held = ProcessLabRegionsWindow(ProcessLabRegions(session: session, map: { _, _ in nil }))
            (held.present, held.rememberFrame, held.isCovered) = ({ _ in }, { _ in }, { _ in true })
            return held
        }
        lab.makeBytes = { lab in
            let held = ProcessLabBytesWindow(ProcessLabBytes(session: lab.session, libraries: { nil }, source: { _ in program }, own: lab.own))
            (held.present, held.rememberFrame, held.isCovered) = ({ _ in }, { _ in }, { _ in true })
            return held
        }
        lab.askSavedMemory = { _, answer in asked.value += 1; answer(url) }
        lab.makeLoading = { url, lab in
            made.value.append("load")
            let model = ProcessLabLoadMemory(lab.session, hand: lab.hand, libraries: { Self.libraries }, source: { _ in program })
            model.begin(url)
            return .loading(model)
        }
        lab.makeFilling = { range, lab in
            made.value.append("fill \(ProcessLabFiles.hex(range.lowerBound)) \(ProcessLabFiles.hex(range.upperBound))")
            let model = ProcessLabFill(lab.session, hand: lab.hand, libraries: { Self.libraries }, source: { _ in program })
            model.begin(range)
            return .filling(model)
        }
        lab.show()
        addTeardownBlock { @MainActor in lab.close() }
        return (lab, model)
    }

    func testBothWindowsOpenTheSheetsOneAtATimeAndOnlyWithTheYes() async throws {
        let s = await stage(allowed: false), asked = Shared(0), made = Shared<[String]>([]), (lab, model) = window(s, asked, made)
        try save(s, [Part(start: Self.heap, bytes: [[1]])])
        model.showRegions()
        let regions = try XCTUnwrap(lab.regions)
        XCTAssertEqual(regions.model.whyNotWrite, ProcessLabLargeWrite.needsRight)
        regions.model.loadMemory?()
        regions.model.fillMemory?(Self.heap...Self.heap + 1)
        XCTAssertEqual(asked.value, 0)
        XCTAssertEqual(made.value, [])
        model.showBytes(Self.heap + 0x10)
        let bytes = try XCTUnwrap(lab.bytes)
        await eventually(s, "the bytes are there") { bytes.model.view?.selection != nil }
        func item(_ title: String) throws -> ProcessMenuItem { try XCTUnwrap(ByteViewMenu.menu(try XCTUnwrap(bytes.model.view)).items.first { $0.title == title } as? ProcessMenuItem) }
        for title in [ProcessLabLoadMemory.title, ProcessLabFill.title] {
            XCTAssertFalse(try item(title).isEnabled)
            XCTAssertEqual(try item(title).toolTip, ProcessLabLargeWrite.needsRight)
        }
        await s.rig.say(.mayChange(.yes))
        regions.model.loadMemory?()
        let sheet = try XCTUnwrap(lab.writing?.sheet)
        XCTAssertTrue(sheet.isExcludedFromWindowsMenu)
        XCTAssertFalse(sheet.isRestorable)
        regions.model.fillMemory?(Self.heap...Self.heap + 1)
        regions.model.loadMemory?()
        regions.model.saveMemory?([Self.heap...Self.heap])
        XCTAssertEqual(asked.value, 1)
        XCTAssertTrue(lab.writing?.sheet === sheet, "one at a time")
        XCTAssertTrue(lab.saving == nil)
        sheet.cancelOperation(nil)
        XCTAssertTrue(lab.writing == nil, "Escape closes it")
        try XCTUnwrap(bytes.model.view).go(to: Self.heap + 0x10...Self.heap + 0x1F)
        XCTAssertTrue(try item(ProcessLabFill.title).isEnabled)
        try item(ProcessLabFill.title).press()
        XCTAssertEqual(made.value.last, "fill 0x200000010 0x20000001F")
        regions.close()
        XCTAssertTrue(lab.writing != nil, "it stands over the other window")
        bytes.close()
        XCTAssertTrue(lab.writing == nil)
        model.showRegions()
        lab.regions?.model.loadMemory?()
        XCTAssertTrue(lab.writing != nil)
        lab.quitting.post(name: NSApplication.willTerminateNotification, object: nil)
        XCTAssertTrue(lab.writing == nil, "it ends with Prosper")
    }

    func testACoveredSheetReadsNothingMoreAndReturnWrites() async throws {
        let s = await stage()
        try save(s, [Part(start: Self.heap, bytes: [[0xEE]])])
        let m = await load(s), sheet = ProcessLabWriteSheet.loading(m)
        var isCovered = true
        sheet.isCovered = { _ in isCovered }
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: sheet)
        XCTAssertFalse(m.isVisible)
        isCovered = false
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: sheet)
        XCTAssertTrue(m.isVisible)
        sheet.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)))
        XCTAssertEqual(m.phase, .working)
        await eventually(s, "it is over") { m.phase == .done }
        XCTAssertEqual(s.program.bytes(Self.heap, 1), [0xEE])
    }

    func testEverythingFitsIntoBothSheets() async throws {
        _ = ThemeStore.shared
        let before = ThemeRuntime.scale
        defer { ThemeRuntime.scale = before }
        for scale in [1, 1.5] as [CGFloat] {
            ThemeRuntime.scale = scale
            let wide = String(repeating: "W", count: 300), s = await stage(name: wide)
            try save(s, [Part(start: Self.heap, bytes: [[1], nil], region: wide)], program: wide, version: wide, bundle: "com.example.other")
            mark(s.url, "0081;65000000;Example;")
            let m = await load(s)
            m.tick(0, true)
            await compared(s, m)
            XCTAssertTrue(m.isDownloaded)
            func needed<V: View>(_ view: V, _ size: NSSize) -> NSSize { NSHostingController(rootView: view).sizeThatFits(in: NSSize(width: size.width, height: 10)) }
            let size = ProcessLabLoadMemoryView.size(scale: scale), one = needed(ProcessLabLoadMemoryView(model: m), size)
            XCTAssertLessThanOrEqual(one.width, size.width, "\(scale)")
            XCTAssertLessThanOrEqual(one.height, size.height - 90 * scale, "\(scale): one range is always in sight")
            let f = await fill(s, Self.heap...Self.heap + 0x7FFF), room = ProcessLabFillView.size(scale: scale)
            f.with = "01 02 03"
            await compared(s, f)
            await s.rig.say(.mayChange(.takenBack))
            XCTAssertNotNil(f.large)
            XCTAssertNotNil(f.cut)
            let other = needed(ProcessLabFillView(model: f), room)
            XCTAssertLessThanOrEqual(other.width, room.width, "\(scale)")
            XCTAssertLessThanOrEqual(other.height, room.height, "\(scale)")
        }
    }

    // MARK: #3571

    private func mark(_ url: URL, _ value: String) { XCTAssertEqual(setxattr(url.path, "com.apple.quarantine", value, value.utf8.count, 0, 0), 0) }

    func testAFileThatWasDownloadedIsSaidAndStaysTicked() async throws {
        for (value, bundle) in [(nil, "com.example.shop"), ("0081;65000000;Example;", "com.example.shop"), ("", "com.example.shop"), ("0081;65000000;Example;", "com.example.other")] as [(String?, String)] {
            let s = await stage(label: "\(value?.count ?? -1)\(bundle)")
            try save(s, [Part(start: Self.heap, bytes: [[0xEE]])], bundle: bundle)
            if let value { mark(s.url, value) }
            let m = await load(s), row = try XCTUnwrap(m.rows.first), isSame = bundle == "com.example.shop"
            XCTAssertEqual(m.isDownloaded, value != nil, value ?? "none")
            XCTAssertEqual(m.isOn(row), isSame)
            XCTAssertEqual(m.canWrite, isSame, "no second question")
            XCTAssertEqual(s.hands.said, value == nil ? [] : [[m.about, ProcessLabLoadMemory.downloaded, m.warning].compactMap { $0 }.joined(separator: " ")], "VoiceOver hears it")
        }
        XCTAssertTrue(SavedMemoryFile.isMarked(0, 0))
        for error in [EPERM, ENOTSUP, EIO] { XCTAssertTrue(SavedMemoryFile.isMarked(-1, error), "one that cannot be read is one") }
        XCTAssertFalse(SavedMemoryFile.isMarked(-1, ENOATTR))
    }

    func testARangeThatProvesUnreadableDoesNotCountAsTooMuch() async throws {
        let large = ProcessLabChanges.mostOfAct + 0x20000, far = Self.heap + 0x1000_0000, one = [UInt8](repeating: 0xEE, count: 16)
        let s = await stage(Program([(Self.heap, Self.numbers(0x1000), 3), (far, [UInt8](repeating: 0, count: large), 3)]))
        s.program.cannotRead(far + UInt64(large) - 0x1000)
        try save(s, [Part(start: Self.heap, bytes: [one]), Part(start: far, bytes: [[UInt8](repeating: 1, count: large)])])
        let m = await load(s)
        XCTAssertEqual(m.trouble(try row(m, 1))?.hasSuffix("cannot be read now, so they are not written."), true)
        XCTAssertFalse(m.isTooMuch)
        XCTAssertTrue(m.isOn(try row(m, 0)))
        await run(s, m)
        XCTAssertEqual(s.program.bytes(Self.heap, 16), one, "the other one is loaded")
    }

    func testACancelWhileTheLastBytesAreWrittenPutsBackToo() async throws {
        let s = await stage()
        try save(s, [Part(start: Self.heap, bytes: [[0xEE, 0xEE]])])
        let m = await load(s)
        s.hands.before = { if $0 == 1 { m.cancel() }; return false }
        await run(s, m)
        XCTAssertEqual(m.result, "Cancelled. The 2 bytes written by then were put back.")
        XCTAssertTrue(s.program.bytes(Self.heap, 0x8000) == Self.numbers(0x8000), "as before")
    }

    /// The sheet over the window of the regions, and all that it needs to write.
    private func longWindow(_ label: String = #function) async throws -> (Stage, ProcessLabWindow, ProcessLabLargeWrite) {
        let s = await stage(Self.large(), label: label), (lab, model) = window(s, Shared(0), Shared<[String]>([]))
        try save(s, [Part(start: Self.heap, bytes: [Self.numbers(Self.long).map { $0 ^ 0x80 }])])
        model.showRegions()
        lab.regions?.model.loadMemory?()
        let m = try XCTUnwrap(lab.writing?.sheet.model)
        await compared(s, m)
        return (s, lab, m)
    }

    func testTheLabSaysNoToClosingWhileItWritesAndPutsBack() async throws {
        let (s, lab, m) = try await longWindow(), window = try XCTUnwrap(lab.window as? ProcessLabNSWindow), below = try XCTUnwrap(lab.regions?.window)
        let shown = Shared<[NSWindow]>([]), answers = Shared<[Bool]>([])
        lab.present = { shown.value.append($0) }
        XCTAssertTrue(window.windowShouldClose(window), "nothing is written yet")
        s.hands.before = { number in
            if number == 2 || number == 3 { answers.value.append(window.windowShouldClose(window)) }
            if number == 2 { m.cancel() }
            return false
        }
        await run(s, m)
        XCTAssertEqual(answers.value, [false, false], "while it writes, and while it puts back")
        XCTAssertEqual(shown.value.count, 2)
        XCTAssertTrue(shown.value.allSatisfy { $0 === below }, "the sheet comes forward")
        XCTAssertEqual(m.result, "Cancelled. The 524,288 bytes written by then were put back.")
        XCTAssertTrue(s.program.bytes(Self.heap, Self.long) == Self.numbers(Self.long), "as before")
        XCTAssertTrue(window.windowShouldClose(window))
    }

    func testEachWayTheLabEndsPutsBackFirstButForQuitting() async throws {
        enum Way: CaseIterable { case closed, switchedOff, otherProgram, quits }
        for way in Way.allCases {
            let (s, lab, m) = try await longWindow("\(way)"), gate = ProcessLabGate(), before = Self.numbers(Self.long), session = s.rig.session
            gate.make = { lab }
            gate.isOn = true
            gate.show()
            s.hands.before = { number in
                guard number == 2 else { return false }
                let tool = s.rig.tool
                switch way {
                case .closed: lab.close()
                case .switchedOff: gate.isOn = false
                case .otherProgram: session.open(LabSessionRig.program(8, name: "Other"))
                case .quits: lab.quitting.post(name: NSApplication.willTerminateNotification, object: nil)
                }
                guard way == .quits else {
                    XCTAssertEqual(session.state, .open, "\(way): it is still to be put back")
                    return false
                }
                XCTAssertEqual(session.state, .none, "nothing waits")
                await s.rig.answer(.failure(.over), tool)
                return true
            }
            await run(s, m)
            let now = try XCTUnwrap(s.program.bytes(Self.heap, Self.long))
            switch way {
            case .closed, .switchedOff:
                XCTAssertTrue(now == before, "\(way): as before")
                XCTAssertEqual(session.state, .none, "\(way): and then it is closed")
                XCTAssertTrue(lab.window == nil, "\(way)")
            case .otherProgram:
                XCTAssertTrue(now == before, "\(way): as before")
                XCTAssertEqual(session.program?.name, "Other")
                XCTAssertTrue(lab.writing?.sheet.model === m, "the sheet says how it went")
            case .quits:
                XCTAssertTrue(now == before.prefix(262_144).map { $0 ^ 0x80 } + before.dropFirst(262_144), "what was changed stays")
            }
            XCTAssertTrue(s.rig.alarms.allSatisfy { $0.seconds != ProcessLabSession.patience }, "\(way): nothing waits any more")
        }
    }

    func testAToolThatDoesNotAnswerHoldsNothingUp() async throws {
        let (s, m) = try await longLoad(), session = s.rig.session, other = await fill(s, Self.heap...Self.heap), first = Shared<LabSessionRig.Beat?>(nil)
        other.with = "77"
        await compared(s, other)
        s.hands.before = { number in
            @MainActor func alarm() -> LabSessionRig.Beat? { s.rig.alarms.last { $0.seconds == ProcessLabSession.patience } }
            if number == 2 {
                XCTAssertTrue(other.canWrite)
                session.open(LabSessionRig.program(8, name: "Other"))
                XCTAssertFalse(other.canWrite, "no other one begins")
                XCTAssertEqual(session.status, ProcessLabSession.putsBackFirst)
                first.value = alarm()
                XCTAssertTrue(first.value != nil)
            }
            guard number == 3 else { return false }
            let tool = s.rig.tool, next = alarm()
            XCTAssertFalse(next === first.value, "each answer begins it anew")
            next?.body()
            XCTAssertEqual(session.program?.name, "Other")
            await s.rig.answer(.failure(.over), tool)
            return true
        }
        await run(s, m)
        XCTAssertTrue(m.result.hasPrefix("The program is no longer open."), m.result)
        XCTAssertEqual(session.state, .opening, "the late end of the write does nothing to it")
        XCTAssertEqual(s.rig.tools.count, 2)
    }

    // MARK: #3575: the tool hangs

    /// What waits for the answer of the tool.
    private func alarm(_ s: Stage) -> LabSessionRig.Beat? { s.rig.alarms.last { $0.seconds == ProcessLabSession.patience } }
    /// As `longWindow`, its write begun: from this question on the tool answers none while `hangs`. `asked`: may the lab be closed, at each later one.
    private func hanging(from first: Int = 2, label: String = #function) async throws -> (s: Stage, lab: ProcessLabWindow, m: ProcessLabLargeWrite, window: ProcessLabNSWindow, hangs: Shared<Bool>, asked: Shared<[Bool]>) {
        let (s, lab, m) = try await longWindow(label), window = try XCTUnwrap(lab.window as? ProcessLabNSWindow), hangs = Shared(true), asked = Shared<[Bool]>([]), hands = s.hands
        m.announce = { hands.said.append($0) }
        hands.before = { number in
            guard number >= first else { return false }
            if !hangs.value { asked.value.append(window.windowShouldClose(window)) }
            return hangs.value
        }
        XCTAssertTrue(m.canWrite)
        m.enter()
        await eventually(s, "the tool is asked and hangs") { hands.changes >= first }
        return (s, lab, m, window, hangs, asked)
    }

    func testAToolThatHangsLetsTheLabCloseUntilItAnswers() async throws {
        let (s, _, m, window, hangs, asked) = try await hanging()
        func needed() -> CGFloat { NSHostingController(rootView: ProcessLabWriteFrame(model: m, title: "", press: "", sum: "", isWrong: false) { EmptyView() }).sizeThatFits(in: NSSize(width: 560, height: 10)).height }
        let usual = needed()
        XCTAssertTrue(alarm(s) == nil, "before Cancel nothing waits")
        m.cancel()
        weak let first = alarm(s)       // the sheet alone holds it
        XCTAssertTrue(first != nil)
        m.cancel()
        XCTAssertTrue(alarm(s) === first, "a second press does not begin it anew")
        XCTAssertFalse(m.isStuck)
        XCTAssertFalse(window.windowShouldClose(window), "the tool may still answer")
        XCTAssertEqual(s.hands.said, [])
        try XCTUnwrap(first).body()
        XCTAssertTrue(m.isStuck)
        XCTAssertEqual(s.hands.said, [ProcessLabLargeWrite.noAnswer], "VoiceOver hears it")
        XCTAssertGreaterThan(needed(), usual, "the sheet says it")
        XCTAssertTrue(window.windowShouldClose(window))
        hangs.value = false
        await eventually(s, "it is over") { m.phase == .done }
        XCTAssertEqual(asked.value.first, true, "until the answer comes")
        XCTAssertGreaterThan(asked.value.count, 1)
        XCTAssertTrue(asked.value.dropFirst().allSatisfy { !$0 }, "an answer sets it back: \(asked.value)")
        XCTAssertFalse(m.isStuck)
        XCTAssertEqual(m.result, "Cancelled. The 524,288 bytes written by then were put back.")
        XCTAssertTrue(s.program.bytes(Self.heap, Self.long) == Self.numbers(Self.long), "as before")
        XCTAssertTrue(alarm(s) == nil, "nothing waits any more")
    }

    func testAnswersInTimeNeverLetTheLabClose() async throws {
        let (s, _, m, _, hangs, asked) = try await hanging()
        m.cancel()
        weak let first = alarm(s)
        XCTAssertTrue(first != nil)
        hangs.value = false
        await eventually(s, "it is over") { m.phase == .done }
        XCTAssertFalse(asked.value.isEmpty)
        XCTAssertTrue(asked.value.allSatisfy { !$0 }, "\(asked.value)")
        XCTAssertTrue(first == nil, "the answer ends it")
        XCTAssertEqual(s.hands.said, [m.result])
    }

    /// No Cancel: it puts back by itself, and the button is grey then.
    func testAToolThatHangsWhileItPutsBackLetsTheLabCloseToo() async throws {
        let (s, lab, m) = try await longWindow(), window = try XCTUnwrap(lab.window as? ProcessLabNSWindow), hands = s.hands
        hands.refusal = [2: .busy]
        hands.before = { $0 >= 3 }
        m.enter()
        await eventually(s, "it puts back and the tool hangs") { m.phase == .puttingBack && hands.changes >= 3 }
        XCTAssertFalse(window.windowShouldClose(window))
        try XCTUnwrap(alarm(s)).body()
        XCTAssertTrue(window.windowShouldClose(window))
    }

    func testClosingTheLabEndsAToolThatHangsAtOnce() async throws {
        let (s, lab, m, window, _, _) = try await hanging(), tool = s.rig.tool
        m.cancel()
        try XCTUnwrap(alarm(s)).body()
        XCTAssertTrue(window.windowShouldClose(window))
        lab.close()
        XCTAssertEqual(s.rig.session.state, .none, "it does not wait once more")
        XCTAssertTrue(lab.window == nil)
        XCTAssertTrue(alarm(s) == nil)
        await s.rig.answer(.failure(.over), tool)
        await eventually(s, "the write is over") { m.isIdle }
        XCTAssertFalse(m.isStuck)
        XCTAssertTrue(s.program.bytes(Self.heap, Self.long) == Self.numbers(Self.long).prefix(262_144).map { $0 ^ 0x80 } + Self.numbers(Self.long).dropFirst(262_144), "some bytes stay changed")
    }

    // MARK: #3594: the disk with the file hangs

    /// `isEarly`: Cancel comes before the file is asked.
    func testAFileThatHangsLetsTheLabCloseOnceItIsCancelled() async throws {
        for isEarly in [false, true] {
            for closes in [false, true] {
                let what = "\(isEarly) \(closes)", (s, lab, m) = try await longWindow("\(#function) \(what)"), window = try XCTUnwrap(lab.window as? ProcessLabNSWindow), hands = s.hands
                let hangs = Shared(true), isAsked = Shared(false)
                addTeardownBlock { hangs.value = false }
                m.announce = { hands.said.append($0) }
                XCTAssertTrue(m.canWrite, what)
                m.write(.loaded, check: {
                    isAsked.value = true
                    while hangs.value { usleep(1_000) }
                    return nil
                })
                if isEarly { m.cancel() }
                await eventually(s, "the file is asked") { isAsked.value }
                if !isEarly {
                    XCTAssertTrue(alarm(s) == nil, what + ": before Cancel nothing waits")
                    m.cancel()
                }
                XCTAssertFalse(m.isStuck, what)
                XCTAssertFalse(window.windowShouldClose(window), what + ": it may still answer")
                try XCTUnwrap(alarm(s), what).body()
                XCTAssertTrue(m.isStuck, what)
                XCTAssertEqual(hands.said, [ProcessLabLargeWrite.noFile], what)
                XCTAssertTrue(window.windowShouldClose(window), what)
                if closes {
                    lab.close()
                    XCTAssertEqual(s.rig.session.state, .none, what + ": it waits for nothing")
                }
                hangs.value = false
                await eventually(s, "it is over") { m.isIdle }
                XCTAssertFalse(m.isStuck, what)
                XCTAssertEqual(m.noAnswerWords, ProcessLabLargeWrite.noAnswer, what + ": from now on it is the tool")
                XCTAssertEqual(hands.changes, 0, what + ": nothing was written")
                if !closes { XCTAssertEqual(m.result, "Cancelled. Nothing was written.", what) }
                XCTAssertTrue(alarm(s) == nil, what)
                if !closes { lab.close() }
            }
        }
    }

    func testAnOldQuestionForAFileIsOverWithItsWindow() async throws {
        let s = await stage(), made = Shared<[String]>([]), (lab, model) = window(s, Shared(0), made), session = s.rig.session
        try save(s, [Part(start: Self.heap, bytes: [[1]])])
        let answers = Shared<[(URL?) -> Void]>([])
        lab.askSavedMemory = { _, answer in answers.value.append(answer) }
        model.showRegions()
        lab.regions?.model.loadMemory?()
        lab.regions?.model.loadMemory?()
        XCTAssertEqual(answers.value.count, 1, "one at a time")
        lab.close()
        let next = ProcessLabModel(session: session, picker: LabRig([]).picker, libraries: { _, _ in Self.libraries })
        lab.makeModel = { next }
        lab.show()
        await s.rig.open()
        await s.rig.say(.mayChange(.yes))
        next.showRegions()
        lab.regions?.model.loadMemory?()
        XCTAssertEqual(answers.value.count, 2, "it asks again")
        answers.value.first?(s.url)
        XCTAssertEqual(made.value, [], "the late answer does nothing")
        answers.value.last?(s.url)
        XCTAssertEqual(made.value, ["load"])
    }

}
