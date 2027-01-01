import AppKit
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp

/// #3567: the kind of object beside a pointer in the window of structures, over a made-up tool and made-up memory.
@MainActor
final class ProcessLabStructuresKindsTests: XCTestCase {
    private typealias Rig = LabStructuresRig
    private static let a = Rig.first

    private struct Stage {
        let rig: Rig
        final class Memory { var all: ObjectRig; init(_ all: ObjectRig) { self.all = all } }
        let memory: Memory, files: ProcessLabKinds.Files
        let player: ObjectRig.Class, one: UInt64
    }

    /// A pointer for each of these, one behind the other, in one object. `isLoaded` false: what is loaded is not known yet.
    private func stage(isLoaded: Bool = true, _ make: (inout ObjectRig, _ root: UInt64, _ player: UInt64, _ one: UInt64) -> [UInt64] = { [$3] }) async throws -> Stage {
        var memory = ObjectRig()
        let root = memory.type("NSObject", size: 8).own.type, player = memory.type("Player", above: root), one = memory.object(player.own.type)
        let pointers = make(&memory, root, player.own.type, one), rig = Rig(), held = Stage.Memory(memory)
        let (modules, names) = try memory.program(), files = ProcessLabKinds.Files(modules: modules, names: names)
        for (number, pointer) in pointers.enumerated() { rig.put(pointer, at: Self.a + UInt64(number) * 8) }
        rig.other = { held.all.read($0) }
        if isLoaded { rig.files = files }
        try await rig.start(pointers.indices.map { StructureField(offset: Int64($0) * 8, name: "p\($0)", type: .pointer(nil)) }, [Self.a])
        await feed(rig)
        return Stage(rig: rig, memory: held, files: files, player: player, one: one)
    }

    /// Until no search runs. It works beside the main thread, so this waits for its word.
    private func feed(_ rig: Rig, file: StaticString = #filePath, line: UInt = #line) async {
        let end = Date().addingTimeInterval(120)
        repeat {
            await rig.feed()
            await Task.yield()
            if Date() > end { return XCTFail("the search never ends", file: file, line: line) }
        } while rig.model.kinds.isBusy
        await rig.feed()
    }
    /// So many rounds in front; the fourth looks at the known ones again.
    private func rounds(_ count: Int, _ rig: Rig) async {
        for _ in 0..<count {
            await rig.beat()
            await feed(rig)
        }
    }
    /// A round, up to the first question of the search, which stays without an answer.
    private func hold(_ rig: Rig, file: StaticString = #filePath, line: UInt = #line) async {
        rig.beats.forEach { $0.body() }
        let end = Date().addingTimeInterval(120)
        while Date() < end {
            await rig.lab.settle()
            if case .values(let spots)? = rig.lab.tool.open.first?.ask, spots.first?.count == Int(ObjectKindSearch.block) { return }
            _ = rig.answerOne()
            await Task.yield()
        }
        XCTFail("it never looks", file: file, line: line)
    }
    private func kinds(_ rig: Rig, file: StaticString = #filePath, line: UInt = #line) throws -> [String] {
        try (0..<rig.model.fieldRows).map { try rig.cell($0, file: file, line: line).kind }
    }
    /// What the first row showed, each time something was new.
    private final class Seen { var all: [String] = [] }
    private func seen(_ rig: Rig) -> Seen {
        let seen = Seen()
        rig.model.onValues = { [weak seen, weak rig] in
            guard let cell = try? rig?.cell(0) else { return }
            seen?.all.append(cell.text + " " + cell.kind)
        }
        return seen
    }
    private func shown(_ pointer: UInt64, _ kind: String) -> String { "\u{2192} \(PlaceText.hex(pointer)) \(kind)" }

    // MARK: B1 and B4, what is shown and said

    func testEachLanguageStandsBehindItsValue() async throws {
        let s = try await stage { memory, root, player, one in
            let enemy = memory.type("_TtC4game5Enemy", above: player, size: 1_048, isSwift: true).own.type
            let observed = memory.type("NSKVONotifying_Player", above: player, size: 24, inHeap: true).own.type
            let record = memory.record("5Chest", .several), whole = memory.table(record), part = memory.table(record, top: -24)
            let chest = memory.words([whole, 1, 2, part, 0], inHeap: true)
            return [one, memory.counted(enemy), memory.object(observed), chest, chest + 24, 0x8000_0000_0000_0391, memory.words([5, 5], inHeap: true), 0, memory.object(root)]
        }
        XCTAssertEqual(try kinds(s.rig), ["Player", "game.Enemy", "Player", "Chest (C++)", "inside Chest (C++)", "small object", "", "", "NSObject"])
        XCTAssertEqual(try (0..<9).map { try s.rig.cell($0).hint }, [
            "Player, Objective-C\nSize: 24 bytes\nClass above: NSObject", "game.Enemy, Swift\nSize: 1,048 bytes\nClass above: Player",
            "Player, Objective-C\nSize: 24 bytes\nSomething observes this object", "Chest, C++", "Chest, C++\nInside: 24 bytes behind the start of the object",
            "Small object: its value stands in the pointer itself", "", "", "NSObject, Objective-C\nSize: 8 bytes",
        ])
        XCTAssertEqual(try s.rig.cell(0).text, "\u{2192} \(PlaceText.hex(s.one))", "the value stays as it was")
        XCTAssertTrue(s.rig.model.spoken(0).hasSuffix("\u{2192} \(PlaceText.hex(s.one)), Player"), s.rig.model.spoken(0))
        XCTAssertTrue(s.rig.model.spoken(7).hasSuffix("0, leads nowhere"), s.rig.model.spoken(7))
        // The program ended: as the values, so the kinds stay to look at.
        await s.rig.lab.say(.over(MemoryOver(.ended, "Why.")))
        XCTAssertEqual(try s.rig.cell(0).kind, "Player")
    }

    /// The name is last, quieter than the value, and is what is cut; the tip has it whole.
    func testALongNameIsCutAndWholeInTheTip() async throws {
        _ = ThemeStore.shared
        let long = "Player" + String(repeating: "OfTheGame", count: 40)
        let s = try await stage { memory, root, _, _ in [memory.object(memory.type(long, above: root).own.type)] }
        let look = ProcessTableLook(generation: 1), cell = ProcessLabStructureCell(), content = ProcessLabStructuresPane(s.rig.model).content(0, 1)
        cell.frame = NSRect(x: 0, y: 0, width: 180, height: look.rowHeight)
        cell.show(content, look)
        cell.layout()
        let text = cell.label.attributedStringValue, at = (text.string as NSString).range(of: long)
        XCTAssertEqual(at.location + at.length, text.length, "nothing stands behind it")
        XCTAssertGreaterThan(at.location, 2)
        XCTAssertEqual(text.attribute(.foregroundColor, at: at.location, effectiveRange: nil) as? NSColor, look.dim)
        XCTAssertEqual(text.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, look.text)
        XCTAssertEqual(cell.label.lineBreakMode, .byTruncatingTail)
        XCTAssertLessThan(cell.label.frame.maxX, 180)
        XCTAssertLessThan(cell.label.frame.minX, 20, "a value begins at the left")
        XCTAssertTrue(cell.toolTip?.contains(long + ", Objective-C") == true)

        cell.frame.size.width = sz(ProcessLabStructuresPane.valueWidth.usual)
        cell.show(.init(text: "\u{2192} 600000001148", kind: "NSMutableArray"), look)
        cell.layout()
        XCTAssertLessThanOrEqual(cell.label.intrinsicContentSize.width + 1, cell.label.frame.width, "a usual name is not cut in a new column")
    }

    // MARK: B2, when it reads

    func testWithoutAPointerNothingIsAsked() async throws {
        let rig = Rig()
        rig.put([UInt8](repeating: 1, count: 64), at: Self.a)
        try await rig.start([StructureField(offset: 0, name: "n", type: .value(.uint64))], [Self.a])
        await rounds(5, rig)
        XCTAssertEqual(rig.filesAsked, 0)
        XCTAssertEqual(rig.questions.flatMap { $0 }.map(\.count).max(), 8)
    }

    func testARoundIsOneReadingForEachObjectAndEveryFourthOnly() async throws {
        let s = try await stage(), rig = s.rig
        let asked = rig.filesAsked
        rig.forgetQuestions()
        await rounds(3, rig)
        XCTAssertEqual(rig.questions.map { $0.map(\.count) }, [[8], [8], [8]])
        XCTAssertEqual(rig.filesAsked, asked)
        await rounds(1, rig)
        XCTAssertEqual(rig.questions.dropFirst(3).map { $0.map(\.count) }, [[8], [256]], "its class is known")
        XCTAssertEqual(rig.filesAsked, asked + 1)
        rig.model.isFront = false
        rig.forgetQuestions()
        await rounds(1, rig)
        XCTAssertEqual(rig.questions.count, 2, "behind, a round is a second")
    }

    func testAnotherObjectAtTheSameAddress() async throws {
        let s = try await stage(), rig = s.rig, seen = seen(rig)
        await rounds(8, rig)
        XCTAssertEqual(Set(seen.all), [shown(s.one, "Player")], "it stays while it is looked at again")
        let other = s.memory.all.type("Enemy", above: s.player.own.type).own.type
        s.memory.all.put(other | 1, s.one)
        await rounds(4, rig)
        XCTAssertEqual(try rig.cell(0).kind, "Enemy")
        s.memory.all.put(UInt64(0), s.one)
        await rounds(4, rig)
        XCTAssertEqual(try rig.cell(0).kind, "", "it is gone")
    }

    func testOtherLoadedFilesEmptyWhatIsKnown() async throws {
        let s = try await stage(), rig = s.rig
        let name = s.memory.all.text("Hero")
        for part in [s.player.own.part, s.player.meta.part] { s.memory.all.put(name, part + 24) }
        await rounds(4, rig)
        XCTAssertEqual(try rig.cell(0).kind, "Player", "the class is read once")
        rig.files = .init(modules: ProgramModules(s.files.modules.all, number: s.files.modules.number + 1), names: s.files.names)
        await rounds(4, rig)
        XCTAssertEqual(try rig.cell(0).kind, "Hero")
    }

    func testAnotherProgramWhileItLooks() async throws {
        let s = try await stage(isLoaded: false), rig = s.rig
        XCTAssertEqual(try rig.cell(0).kind, "", "what is loaded is not known yet")
        rig.files = s.files
        await hold(rig)
        let old = rig.lab.tool
        await rig.lab.open(LabSessionRig.program(9))
        XCTAssertFalse(rig.model.kinds.isBusy)
        while case .values(let spots)? = old.open.first?.ask { await rig.lab.answer(.success(.values(spots.map(rig.read))), old) }
        await feed(rig)
        XCTAssertEqual(rig.model.kinds.sizes, "0 answers, 0 classes")
        XCTAssertTrue(rig.lab.tool.open.isEmpty, "nothing of it is asked in the new program")

        let known = try await stage()
        XCTAssertNotEqual(known.rig.model.kinds.sizes, "0 answers, 0 classes")
        await known.rig.lab.open(LabSessionRig.program(9))
        XCTAssertEqual(known.rig.model.kinds.sizes, "0 answers, 0 classes")
    }

    func testACoveredWindowStopsIt() async throws {
        let s = try await stage(isLoaded: false), rig = s.rig
        rig.files = s.files
        await hold(rig)
        rig.model.isVisible = false
        XCTAssertTrue(rig.answerOne())
        rig.forgetQuestions()
        await feed(rig)
        XCTAssertEqual(rig.questions.count, 0)
        XCTAssertEqual(try rig.cell(0).kind, "")
        rig.model.isVisible = true
        await rounds(1, rig)
        XCTAssertEqual(try rig.cell(0).kind, "Player")
    }

    func testALateAnswerIsNeverShownBesideAnotherValue() async throws {
        let s = try await stage(isLoaded: false), rig = s.rig, seen = seen(rig)
        let enemy = s.memory.all.type("Enemy", above: s.player.own.type).own.type, other = s.memory.all.object(enemy)
        rig.files = s.files
        await hold(rig)
        rig.put(other, at: Self.a)
        rig.beats.forEach { $0.body() }
        await feed(rig)
        await rounds(1, rig)
        XCTAssertEqual(try rig.cell(0).kind, "Enemy")
        XCTAssertTrue(Set(seen.all).isSubset(of: [shown(s.one, ""), shown(s.one, "Player"), shown(other, ""), shown(other, "Enemy")]), "\(seen.all)")
    }

    func testAnAnswerForAnotherStructureIsDropped() async throws {
        let s = try await stage(isLoaded: false), rig = s.rig
        var id: StructureID?
        rig.model.act { list throws(StructureRefusal) in id = try list.addStructure(named: "Other", [StructureField(offset: 0, type: .value(.int32))]) }
        await feed(rig)
        rig.files = s.files
        await hold(rig)
        rig.model.choose(try XCTUnwrap(id))
        await feed(rig)
        XCTAssertEqual(rig.model.kinds.answers.count, 0)
        XCTAssertGreaterThan(rig.model.kinds.store.count, 0, "its classes are still right")
    }

    func testSixHundredPointersTakeTwoSearches() async throws {
        XCTAssertEqual(ProcessLabKinds.most, ObjectKindLimit.addresses)
        var kinds = ProcessLabKinds()
        let all = (1...600).map { UInt64($0) * 16 }, first = kinds.next(all, again: false)
        XCTAssertEqual(first, Array(all.prefix(512)))
        XCTAssertFalse(kinds.take(first, first.map { _ in nil }, modules: 1))
        let second = kinds.next(all, again: false)
        XCTAssertEqual(second, Array(all.suffix(88) + all.prefix(424)), "the new ones first")
        _ = kinds.take(second, second.map { _ in nil }, modules: 1)
        XCTAssertEqual(kinds.next(all, again: false), [])
        XCTAssertEqual(kinds.next(all, again: true).prefix(88), all[424..<512], "then those that waited longest")

        let s = try await stage { memory, _, player, _ in (0..<600).map { _ in memory.object(player) } }
        s.rig.model.show(0..<600)
        await feed(s.rig)
        await rounds(2, s.rig)
        XCTAssertEqual(try self.kinds(s.rig).filter { $0 == "Player" }.count, 600)
    }

    /// By the way of the session, off the main thread, with nothing in between.
    func testItLooksAtTheLoadedFilesOfTheSession() async throws {
        var memory = ObjectRig()
        let root = memory.type("NSObject", size: 8).own.type, one = memory.object(memory.type("Player", above: root).own.type), all = memory
        let page = ProgramModulePage(stamp: 1, count: 1, cache: nil, files: [ProgramModuleFound(path: "/a", header: 0x4000)])
        let tool = LabServingTool { ask in
            switch ask {
            case .modulesStamp: .success(.modulesStamp(1))
            case .modules: .success(.modules(page))
            case .values(let spots): .success(.values(spots.map { $0.address == Self.place ? withUnsafeBytes(of: one.littleEndian) { Array($0) } : all.read($0) }))
            default: .failure(.unreadable)
            }
        }
        let told = Shared<(@Sendable (MemoryNews) -> Void)?>(nil)
        let session = ProcessLabSession(locale: Locale(identifier: "en_US")) { _, news in
            told.value = news
            return tool
        }
        session.open(LabSessionRig.program(7))
        try XCTUnwrap(told.value)(.opened)
        await LabSessionRig().settle()
        let model = ProcessLabStructures(session: session, clock: ProcessLabClock(every: { _, _ in NSObject() }, once: { _, _ in NSObject() }))
        defer {
            model.close()
            session.close()
        }
        model.isVisible = true
        var id: StructureID?
        model.act { list throws(StructureRefusal) in id = try list.addStructure(named: "S", [StructureField(offset: 0, type: .pointer(nil))]) }
        model.objects = [model.newObject(Self.place)]
        model.choose(try XCTUnwrap(id))
        model.show(0..<1)
        let row = try XCTUnwrap(model.row(0)), object = try XCTUnwrap(model.objects.first), end = Date().addingTimeInterval(120)
        while model.cell(row, object).kind.isEmpty, Date() < end { await LabSessionRig().settle() }
        XCTAssertEqual(model.cell(row, object).kind, "Player")
    }
    private nonisolated static let place: UInt64 = 0x5000

    // MARK: B3, the size of what is opened

    func testAnOpenedPointerIsAsLongAsItsObject() async throws {
        let s = try await stage { memory, _, _, one in [one, memory.words([5, 5], inHeap: true)] }, model = s.rig.model
        let bare = try XCTUnwrap(s.rig.read(MemorySpot(address: Self.a + 8, count: 8)).flatMap { ProcessLabKinds.number($0) })
        XCTAssertEqual(model.length(behind: [s.one]), 24)
        XCTAssertEqual(model.length(behind: [s.one, bare]), ProcessLabStructures.length, "one is not known")
        XCTAssertEqual(model.length(behind: []), ProcessLabStructures.length)
        s.rig.forgetQuestions()
        model.toggle(0)
        await feed(s.rig)
        XCTAssertTrue(s.rig.questions.contains((0..<3).map { MemorySpot(address: s.one + $0 * 8, count: 8) }), "three numbers, and no more")
    }

    /// A signed pointer into a loaded file has the mark of a small object too.
    func testASignedPointerIntoAFileIsNoSmallObject() async throws {
        let s = try await stage { _, _, player, _ in [player | 0x8035 << 48] }
        XCTAssertEqual(try s.rig.cell(0).kind, "")
    }
}
