import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3541: which kind of object lies at an address. Over made-up memory, and at the end over the test program's own.
final class ObjectKindTests: XCTestCase {
    private typealias Rig = ObjectRig
    private static let rigs = [Rig(), Rig(sign: 0x0035_8000_0000_0000), Rig(isIntel: true)]

    // MARK: K2, Objective-C and Swift

    func testAClassIsToldWithItsSizeAndTheOneAboveIt() throws {
        for start in Self.rigs {
            for use in ClassMaker.Use.allCases {
                var rig = start
                let root = rig.type("NSObject", size: 8, use: use).own.type
                let player = rig.type("Player", above: root, size: 21, use: use).own.type
                let enemy = rig.type("_TtC4game5Enemy", above: player, size: 48, isSwift: true, use: use).own.type
                let made = rig.type("NSKVONotifying_Player", above: player, size: 24, use: use, inHeap: true).own.type
                let plain = rig.object(root), one = rig.object(player), two = rig.object(enemy), three = rig.object(made), four = rig.counted(enemy)
                XCTAssertEqual(try rig.lines(plain, one, two, three, four), [
                    "NSObject 8", "Player 24 < NSObject", "game.Enemy (Swift) 48 < Player", "NSKVONotifying_Player 24 < Player", "game.Enemy (Swift) 48 < Player",
                ], "\(use), Intel \(rig.isIntel), \(rig.sign)")
            }
        }
    }

    /// Each step of a record is changed for itself; without a change all of it fits.
    func testARecordHasToFitInEveryStep() throws {
        let changes: [(String, (inout Rig, Rig.Class, Rig.Class) -> Void)] = [
            ("the meta class has no mark", { rig, own, _ in rig.put(UInt32(0), own.meta.part) }),
            ("the class has the mark of a meta class", { rig, own, _ in rig.put(UInt32(1), own.own.part) }),
            ("no meta class", { rig, own, _ in rig.put(UInt64(0), own.own.type) }),
            ("it is its own meta class", { rig, own, _ in rig.put(own.own.type, own.own.type) }),
            ("too small", { rig, own, _ in rig.put(UInt32(7), own.own.part + 8) }),
            ("too large", { rig, own, _ in rig.put(UInt32(1 << 28 + 1), own.own.part + 8) }),
            ("its own part begins behind its end", { rig, own, _ in rig.put(UInt32(25), own.own.part + 4) }),
            ("none above it, and no root", { rig, own, _ in rig.put(UInt64(0), own.own.type + 8) }),
            ("a root with one above it", { rig, own, _ in rig.put(UInt32(2), own.own.part) }),
            ("above it is no class", { rig, own, _ in rig.put(own.own.part, own.own.type + 8) }),
            ("above it is a meta class", { rig, own, root in rig.put(root.meta.type, own.own.type + 8) }),
            ("it is above itself", { rig, own, _ in rig.put(own.own.type, own.own.type + 8) }),
            ("they are above each other", { rig, own, root in
                rig.put(own.own.type, root.own.type + 8)
                rig.put(UInt32(0), root.own.part)
                rig.put(UInt32(24), root.own.part + 8)
            }),
            ("the one above it is larger", { rig, _, root in rig.put(UInt32(32), root.own.part + 8) }),
            ("no name", { rig, own, _ in rig.put(UInt64(0), own.own.part + 24) }),
            ("an empty name", { rig, own, _ in rig.put(own.own.part + 12, own.own.part + 24) }),
            ("the meta class has another name", { rig, own, _ in
                let other = rig.text("Other")
                rig.put(other, own.meta.part + 24)
            }),
            ("a name with a line end", { rig, own, _ in
                let other = rig.text("Pla\nyer")
                rig.put(other, own.own.part + 24)
                rig.put(other, own.meta.part + 24)
            }),
            ("a name that is no text", { rig, own, _ in
                let other = rig.text("abc")
                rig.put(UInt8(0xFF), other + 1)
                rig.put(other, own.own.part + 24)
                rig.put(other, own.meta.part + 24)
            }),
        ]
        for (what, change) in [("nothing", { _, _, _ in })] + changes {
            var rig = Rig()
            let root = rig.type("NSObject", size: 8), own = rig.type("Player", above: root.own.type), object = rig.object(own.own.type)
            change(&rig, own, root)
            XCTAssertEqual(try rig.lines(object), [what == "nothing" ? "Player 24 < NSObject" : "-"], what)
        }
    }

    func testTheSameNameAtTwoPlacesIsOneName() throws {
        var rig = Rig()
        let own = rig.type("Player"), twin = rig.text("Player"), object = rig.object(own.own.type)
        rig.put(twin, own.meta.part + 24)
        XCTAssertEqual(try rig.lines(object), ["Player 24"])
    }

    func testChainsAndNamesHaveALimit() throws {
        for (count, isTold) in [(64, true), (65, false)] {
            var rig = Rig(), last = rig.type("Root").own.type
            for number in 1..<count { last = rig.type("C\(number)", above: last).own.type }
            let object = rig.object(rig.type("Last", above: last).own.type)
            XCTAssertEqual(try rig.lines(object), [isTold ? "Last 24 < C\(count - 1)" : "-"], "\(count) above it")
        }
        for (count, isTold) in [(1_024, true), (1_025, false)] {
            var rig = Rig()
            let name = String(repeating: "a", count: count), object = rig.object(rig.type(name).own.type)
            XCTAssertEqual(try rig.lines(object), [isTold ? "\(name) 24" : "-"], "\(count) letters")
        }
    }

    func testAStrangersNameIsShownWithoutTricks() throws {
        var rig = Rig()
        let object = rig.object(rig.type("Pla\u{202E}yer").own.type)
        XCTAssertEqual(try rig.lines(object), ["Pla\\u{202E}yer 24"])
    }

    /// Its name is made when somebody asks the system for it; until then the file's own record of the type is read.
    func testAGenericClassWithoutANameYet() throws {
        for start in Self.rigs {
            for isHidden in [false, true] {
                var rig = start
                func far(_ to: UInt64, _ from: UInt64) -> UInt32 { UInt32(truncatingIfNeeded: to &- from) }
                let names = (rig.text("game"), rig.text("Level"), rig.text("Box")), module = rig.place(16), level = rig.place(16), hidden = rig.place(16), box = rig.place(16)
                rig.put(far(names.0, module + 8), module + 8)
                rig.put(UInt32(17), level)
                rig.put(far(module, level + 4), level + 4)
                rig.put(far(names.1, level + 8), level + 8)
                // One that is only told by the place of its address.
                let slot = rig.words([rig.signed(level)])
                rig.put(UInt32(2), hidden)
                rig.put(far(slot, hidden + 4) | 1, hidden + 4)
                rig.put(UInt32(0x90), box)
                rig.put(far(isHidden ? hidden : level, box + 4), box + 4)
                rig.put(far(names.2, box + 8), box + 8)
                let type = rig.type(nil, isSwift: true, inHeap: true).own.type, object = rig.counted(type)
                XCTAssertEqual(try rig.lines(object), ["-"], "without the record there is no name")
                rig.put(rig.signed(box), type + 64)
                XCTAssertEqual(try rig.lines(object), ["game.Level.Box<\u{2026}> (Swift) 24"])
                rig.put(UInt32(0x10), box)
                XCTAssertEqual(try rig.lines(object), ["-"], "one that is not generic always has its name")
                rig.put(UInt32(0x90), box)
                rig.put(far(box, level + 4), level + 4)
                XCTAssertEqual(try rig.lines(object), ["-"], "they are around each other")
            }
        }
    }

    // MARK: K3, C++

    func testAnObjectOfCxxByItsTypeRecord() throws {
        for start in Self.rigs {
            var rig = start
            let being = rig.record("N4game5BeingE"), enemy = rig.record("5Enemy", .one(being)), box = rig.record("3BoxIiE", .several)
            var objects: [UInt64] = []
            for record in [being, enemy, box] {
                let table = rig.table(record)
                objects.append(rig.words([rig.signed(table), 0], inHeap: true))
            }
            XCTAssertEqual(try rig.lines(objects[0], objects[1], objects[2]), ["game::Being (C++)", "Enemy (C++) < game::Being", "Box<int> (C++)"])
        }
    }

    func testAnInnerPartSaysThatItIsOne() throws {
        for start in Self.rigs {
            var rig = start
            let enemy = rig.record("5Enemy", .several), other = rig.record("5Other")
            let whole = rig.table(enemy), part = rig.table(enemy, top: -24), strange = rig.table(other)
            let object = rig.words([rig.signed(whole), 1, 2, rig.signed(part), 0], inHeap: true)
            XCTAssertEqual(try rig.lines(object, object + 24), ["Enemy (C++)", "inside Enemy (C++) +24"])
            rig.put(rig.signed(strange), object)
            XCTAssertEqual(try rig.lines(object + 24), ["-"], "at its start is another one")
            for far: Int64 in [24, -20, .min, -(1 << 28) - 8] {
                rig.put(rig.signed(whole), object)
                rig.put(far, part - 16)
                XCTAssertEqual(try rig.lines(object + 24), ["-"], "\(far)")
            }
        }
    }

    func testATableHasToFitInEveryStep() throws {
        let changes: [(String, (inout Rig, _ record: UInt64, _ table: UInt64, _ object: UInt64) -> Void)] = [
            ("the table is code", { rig, _, _, object in rig.put(Rig.code, object) }),
            ("the table is in no file", { rig, _, table, object in
                let copy = rig.words([0, rig.signed(rig.record("5Enemy")), Rig.code], inHeap: true)
                rig.put(copy + 16, object)
            }),
            ("no function", { rig, _, table, _ in rig.put(table, table) }),
            ("the record is in no file", { rig, record, table, _ in
                let copy = rig.words([0, 0], inHeap: true)
                rig.put(copy, table - 8)
            }),
            ("the name is in no file", { rig, record, _, _ in
                let copy = rig.text("5Enemy", inHeap: true)
                rig.put(copy, record + 8)
            }),
            ("the name is no type", { rig, record, _, _ in
                let other = rig.text("hello")
                rig.put(other, record + 8)
            }),
            ("the record is of something else", { rig, record, _, _ in
                let other = rig.table(rig.record("5Other"))
                rig.put(other, record)
            }),
            ("no record", { rig, _, table, _ in rig.put(UInt64(0), table - 8) }),
        ]
        for (what, change) in [("nothing", { _, _, _, _ in })] + changes {
            var rig = Rig()
            let record = rig.record("5Enemy"), table = rig.table(record), object = rig.words([table, 0], inHeap: true)
            change(&rig, record, table, object)
            XCTAssertEqual(try rig.lines(object), [what == "nothing" ? "Enemy (C++)" : "-"], what)
        }
    }

    // MARK: K4, by a name of the file

    func testANameOfExactlyTheFirstWord() throws {
        for start in Self.rigs {
            var rig = start
            let old = rig.place(64), swift = rig.place(64), table = rig.words([0, 0, rig.signed(Rig.code), rig.signed(Rig.code)]) + 16
            func symbol(_ name: String, _ at: UInt64) -> ImageMaker.Symbol { .init(name: name, type: 0x0F, section: 4, value: at) }
            rig.symbols = [symbol("_OBJC_CLASS_$_Player", old), symbol("_$s4game5EnemyCN", swift), symbol("__ZTV5Enemy", table - 16), symbol("_something", table + 0x100)]
            let one = rig.object(old), two = rig.counted(swift), three = rig.words([rig.signed(table), 0], inHeap: true)
            XCTAssertEqual(try rig.lines(one, two, three, names: true), ["Player by name", "game.Enemy (Swift) by name", "Enemy (C++) by name"])
            XCTAssertEqual(try rig.lines(one, two, three), ["-", "-", "-"], "no names are loaded")
            // Eight bytes further the name is only near; a list of classes is no object; and a name of something else says nothing.
            let near = rig.object(old + 8), behind = rig.words([rig.signed(table + 8), 0], inHeap: true)
            let list = rig.words([old, 0], inHeap: true), strange = rig.object(table + 0x100), counted = rig.counted(old)
            XCTAssertEqual(try rig.lines(near, behind, list, strange, counted, names: true), ["-", "-", "-", "-", "-"])
            rig.put(Int64(-16), table - 16)
            XCTAssertEqual(try rig.lines(three, names: true), ["-"], "an inner part of something")
        }
    }

    // MARK: K5, small objects

    func testASmallObjectIsToldAndNeverFollowed() throws {
        let arm = Rig(), intel = Rig(isIntel: true)
        for (rig, word) in [(arm, 0xB6A4_91C2_5D3E_7F17 as UInt64), (arm, 0x8000_0000_0000_0391), (intel, 0xB6A4_91C2_5D3E_7F17), (intel, 0x36A4_91C2_5D3E_7F17)] {
            var search = try XCTUnwrap(ObjectKindSearch(addresses: [word], modules: rig.program().modules))
            XCTAssertEqual(search.question(), [], "\(word)")
            XCTAssertEqual(search.answers, [.small], "\(word)")
        }
        // On Intel an odd address is an address. Numbers below zero and decimals have the highest bit too.
        XCTAssertEqual(try intel.lines(0x7FF8_1234_5671, 0xB6A4_91C2_5D3E_7F18), ["-", "-"])
        XCTAssertEqual(try arm.lines(0x36A4_91C2_5D3E_7F17, .max, UInt64(bitPattern: -5_000_000_000), (-0.1).bitPattern, (-1234.5).bitPattern, 0xBF80_0000_3F80_0000),
                       ["-", "-", "-", "-", "-", "-"])
    }

    // MARK: K6, rather nothing than wrong

    func testWhatIsNoObjectHasNoAnswer() throws {
        for start in Self.rigs {
            var rig = start
            let root = rig.type("NSObject", size: 8).own.type, swift = rig.type("_TtC4game5Enemy", above: root, isSwift: true), type = swift.own.type
            func block(_ words: UInt64...) -> UInt64 { rig.words(words.map { $0 }, inHeap: true) }
            let blocks = [
                block(root, type), block(type, root), block(type, type), block(type, 0), block(type, Rig.heap), block(root, 3), block(rig.signed(root), rig.signed(type)),   // pointers to classes
                block(Rig.heap + 0x40, 0), block(0, 0),                                                     // as a block that was freed
                block(type, 3 | 1 << 32),                                                                   // an object that is just going
                block(7, 9), block(.max, .max), block(0x6F6C_6C65_4820_2C6F, 0x21), block(1.5.bitPattern, 2.5.bitPattern),
            ]
            for (number, one) in blocks.enumerated() { XCTAssertEqual(try rig.lines(one, names: true), ["-"], "\(number)") }
            XCTAssertEqual(try rig.lines(type, swift.meta.type, swift.own.part), ["-", "-", "-"], "a class is no object of itself")
            let object = rig.object(type)
            XCTAssertEqual(try rig.lines(object, object + 4, object + 8, 0, 7, .max - 7, ImageClassReader.places - 7), ["game.Enemy (Swift) 24 < NSObject"] + [String](repeating: "-", count: 6))
        }
    }

    func testHowOftenAnObjectOfSwiftIsHeld() {
        for word: UInt64 in [3, 5, 3 | 5 << 33, 0x8000_0000_FFFF_FFFF, 0x8000_0004_0000_0003, 3 << 62 | 0x6000_0000_1000 >> 3] { XCTAssertTrue(ObjectKindReader.isCount(word), "\(word)") }
        for word: UInt64 in [0, 1, 2, 3 | 1 << 32, 0x1_0010_0000, 0x6000_0000_1000, 0x7FF8_1234_5670, .max, 3 << 62 | 3, 2 << 62] { XCTAssertFalse(ObjectKindReader.isCount(word), "\(word)") }
    }

    private func many() -> (rig: Rig, objects: [UInt64]) {
        var rig = Rig(sign: 0x0035_8000_0000_0000)
        let root = rig.type("NSObject", size: 8).own.type, player = rig.type("Player", above: root, use: .further).own.type
        let enemy = rig.type("_TtC4game5Enemy", above: player, isSwift: true).own.type
        let record = rig.record("5Thing", .one(rig.record("5Being"))), whole = rig.table(record), part = rig.table(record, top: -8)
        let objects = [rig.object(player), rig.counted(enemy), rig.words([whole, part], inHeap: true)]
        return (rig, objects + [objects[2] + 8])
    }

    private static let all: Set<String> = ["Player 24 < NSObject", "game.Enemy (Swift) 24 < Player", "Thing (C++) < Being", "inside Thing (C++) < Being +8", "-"]

    func testMemoryThatEndsAtEachLength() throws {
        var (rig, objects) = many()
        let modules = try rig.program().modules, ends = (rig.fileEnd, rig.heapEnd)
        XCTAssertGreaterThan(ends.0, 500)
        for (ofFile, ofHeap) in (0...ends.0).map({ ($0, ends.1) }) + (0...ends.1).map({ (ends.0, $0) }) {
            (rig.fileCut, rig.heapCut) = (ofFile, ofHeap)
            var search = try XCTUnwrap(ObjectKindSearch(addresses: objects, modules: modules))
            Rig.run(&search, rig.read)
            let lines = search.answers.map(Rig.line)
            XCTAssertTrue(Self.all.isSuperset(of: lines), "\(ofFile), \(ofHeap): \(lines)")
            if (ofFile, ofHeap) == ends { XCTAssertFalse(lines.contains("-"), "\(lines)") }
        }
    }

    func testOneChangedByteNeverTraps() throws {
        let (rig, objects) = many(), modules = try rig.program().modules
        var dice = SplitMix(state: 3541)
        for _ in 0..<5_000 {
            var changed = rig
            let inFile = dice.next() % 2 == 0
            let at = inFile ? Rig.data + dice.next() % UInt64(rig.fileEnd) : Rig.heap + dice.next() % UInt64(rig.heapEnd)
            let byte = UInt8(truncatingIfNeeded: dice.next())
            changed.change(at) { $0 = byte }
            var search = try XCTUnwrap(ObjectKindSearch(addresses: objects, modules: modules))
            Rig.run(&search, limit: 400, changed.read)
            XCTAssertEqual(search.answers.count, objects.count)
        }
    }

    private struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    // MARK: K1, the search and what is kept

    func testOneClassOfManyObjectsIsReadOnce() throws {
        var rig = Rig()
        let type = rig.type("Player", above: rig.type("NSObject", size: 8).own.type).own.type
        let objects = (0..<500).map { _ in rig.object(type) }, modules = try rig.program().modules
        var reads: [UInt64: Int] = [:]
        func run(_ addresses: [UInt64], _ modules: ProgramModules, _ store: ObjectKindStore) throws -> ObjectKindSearch {
            reads = [:]
            var search = try XCTUnwrap(ObjectKindSearch(addresses: addresses, modules: modules, store: store))
            Rig.run(&search) { reads[$0.address, default: 0] += 1; return rig.read($0) }
            return search
        }
        let first = try run(objects, modules, ObjectKindStore())
        XCTAssertEqual(Set(first.answers.map(Rig.line)), ["Player 24 < NSObject"])
        XCTAssertEqual(Set(reads.values), [1], "no block twice")
        XCTAssertEqual(first.store.count, 2)
        // Only the objects themselves, 16 in each block and one more at each end.
        let again = try run(objects, modules, first.store)
        XCTAssertEqual(again.answers, first.answers)
        XCTAssertLessThanOrEqual(again.readings, 33)
        XCTAssertLessThan(again.readings, first.readings)
        // Another list of modules: all is read again.
        let newer = ProgramModules(modules.all, number: modules.number + 1), third = try run(objects, newer, again.store)
        XCTAssertEqual(third.readings, first.readings)
        XCTAssertEqual(third.store.modules, newer.number)
    }

    /// One that was made while the program runs can go, and another one come to its place.
    func testAClassOutsideOfAFileIsNotKept() throws {
        var rig = Rig()
        let root = rig.type("NSObject", size: 8).own.type, made = rig.type("Player", above: root, inHeap: true), object = rig.object(made.own.type)
        let modules = try rig.program().modules
        var search = try XCTUnwrap(ObjectKindSearch(addresses: [object], modules: modules))
        Rig.run(&search, rig.read)
        XCTAssertEqual(search.answers.map(Rig.line), ["Player 24 < NSObject"])
        XCTAssertEqual(search.store.classes.keys.map { $0 }, [root])
        let other = rig.text("Enemy")
        rig.put(other, made.own.part + 24)
        rig.put(other, made.meta.part + 24)
        var next = try XCTUnwrap(ObjectKindSearch(addresses: [object], modules: modules, store: search.store))
        Rig.run(&next, rig.read)
        XCTAssertEqual(next.answers.map(Rig.line), ["Enemy 24 < NSObject"])
    }

    func testTheStoreHasALimit() {
        var store = ObjectKindStore()
        store.fit(1)
        for number in 0..<UInt64(ObjectKindStore.most) { store.keep(ObjectClass(name: "A", isSwift: false, size: 8, above: 0), at: number) }
        XCTAssertEqual(store.count, ObjectKindStore.most)
        store.keep(ObjectType(name: "B", above: nil), at: 1)
        XCTAssertEqual(store.count, 1)
        let long = String(repeating: "a", count: ObjectKindStore.mostLetters / 2)
        store.keep(ObjectType(name: long, above: nil), at: 2)
        XCTAssertEqual(store.count, 2)
        store.keep(ObjectType(name: long, above: nil), at: 3)
        XCTAssertEqual(store.count, 1, "letters count too")
    }

    func testTheReadingsHaveALimit() throws {
        let (rig, objects) = many(), modules = try rig.program().modules
        var whole = try XCTUnwrap(ObjectKindSearch(addresses: objects, modules: modules))
        Rig.run(&whole, rig.read)
        XCTAssertFalse(whole.isCut)
        for limit in 0..<whole.readings {
            var search = try XCTUnwrap(ObjectKindSearch(addresses: objects, modules: modules, limit: limit))
            Rig.run(&search, limit: limit, rig.read)
            XCTAssertTrue(search.isCut && search.isDone, "\(limit)")
            XCTAssertTrue(zip(search.answers, whole.answers).allSatisfy { $0 == nil || $0 == $1 }, "\(limit)")
        }
        XCTAssertNil(ObjectKindSearch(addresses: [UInt64](repeating: 8, count: 513), modules: modules).map(\.readings))
        XCTAssertEqual(ObjectKindSearch(addresses: [UInt64](repeating: 8, count: 512), modules: modules)?.answers.count, 512)
    }

    func testStoppedInTheMiddleAndWrongAnswers() throws {
        let (rig, objects) = many(), modules = try rig.program().modules
        var whole = try XCTUnwrap(ObjectKindSearch(addresses: objects, modules: modules))
        Rig.run(&whole, rig.read)
        // After each number of questions it is left: what is kept is right, and a next search comes to the same end.
        var rounds = 0
        while true {
            var search = try XCTUnwrap(ObjectKindSearch(addresses: objects, modules: modules))
            for _ in 0..<rounds { search.take(search.question().map(rig.read)) }
            XCTAssertTrue(zip(search.answers, whole.answers).allSatisfy { $0 == nil || $0 == $1 })
            var next = try XCTUnwrap(ObjectKindSearch(addresses: objects, modules: modules, store: search.store))
            Rig.run(&next, rig.read)
            XCTAssertEqual(next.answers, whole.answers, "left after \(rounds)")
            if search.question().isEmpty { break }
            rounds += 1
            guard rounds < 200 else { return XCTFail("it never ends") }
        }
        XCTAssertGreaterThanOrEqual(rounds, 4)
        // Asked twice it is the same question; answers nobody asked for, or too few or too long ones, are none.
        var search = try XCTUnwrap(ObjectKindSearch(addresses: objects, modules: modules))
        search.take([[1, 2, 3]])
        let first = search.question()
        XCTAssertFalse(first.isEmpty)
        XCTAssertEqual(search.question(), first)
        search.take([])
        XCTAssertEqual(search.question(), [])
        XCTAssertEqual(search.answers, [nil, nil, nil, nil])
        search.take([[1]])
        XCTAssertTrue(search.isDone && !search.isCut)
        var long = try XCTUnwrap(ObjectKindSearch(addresses: objects, modules: modules))
        Rig.run(&long) { [UInt8](repeating: 1, count: $0.count + 1) }
        XCTAssertEqual(long.answers, [nil, nil, nil, nil])
    }

    func testTheWordsAndWhatIsNotPrinted() {
        func kind(_ language: ObjectLanguage, inside: Int? = nil) -> ObjectAnswer { .object(ObjectKind(name: "Enemy", language: language, source: .record, inside: inside)) }
        XCTAssertEqual([kind(.objectiveC), kind(.swift), kind(.cxx), kind(.cxx, inside: 16), .small].map(ObjectKindWords.text),
                       ["Enemy", "Enemy", "Enemy (C++)", "inside Enemy (C++)", "small object"])
        XCTAssertFalse("\(kind(.cxx))".contains("Enemy"))
    }

    // MARK: The trial: this program's own objects

    private struct Ours {
        let modules: ProgramModules, names: ProgramNames
        init() throws {
            names = ProgramNames(modules: NamesOwnList(cache: nil), memory: ImageMemory(ImageOwnMemory()), run: { _ in })
            XCTAssertEqual(names.look(), .known)
            modules = try XCTUnwrap(names.modules)
        }

        static func read(_ spot: MemorySpot) -> [UInt8]? {
            var bytes = [UInt8](repeating: 0, count: spot.count)
            let got = bytes.withUnsafeMutableBytes { try? ProgramOwnCache.OwnMemory().read(spot.address, into: $0) }
            return got == spot.count ? bytes : nil
        }

        func search(_ addresses: [UInt64]) throws -> ObjectKindSearch {
            var search = try XCTUnwrap(ObjectKindSearch(addresses: addresses, modules: modules))
            ObjectRig.run(&search, Self.read)
            return search
        }

        func kind(_ address: UInt64) throws -> ObjectKind? {
            let search = try search([address])
            guard case .object(let kind) = search.answers[0] else { return nil }
            return kind
        }
    }

    private static func address(_ object: AnyObject) -> UInt64 { UInt64(UInt(bitPattern: Unmanaged.passUnretained(object).toOpaque())) }

    /// What the running system says of the same object.
    private func check(_ object: AnyObject, _ ours: Ours, _ language: ObjectLanguage?, line: UInt = #line) throws {
        let type: AnyClass = try XCTUnwrap(object_getClass(object))
        let kind = try XCTUnwrap(ours.kind(Self.address(object)), "\(NSStringFromClass(type))", line: line)
        XCTAssertEqual(kind.name, ImageReadable.shown(ImageReadable.text(String(cString: class_getName(type)))), line: line)
        XCTAssertEqual(kind.size, class_getInstanceSize(type), line: line)
        if let language { XCTAssertEqual(kind.language, language, line: line) }
        XCTAssertEqual(kind.above, class_getSuperclass(type).map { ImageReadable.shown(ImageReadable.text(String(cString: class_getName($0)))) }, line: line)
        XCTAssertEqual(kind.source, .record, line: line)
    }

    func testOurOwnObjectsAsTheSystemTellsThem() throws {
        let ours = try Ours()
        try check(NSObject(), ours, .objectiveC)
        try check(NSMutableArray(array: [1, 2, 3]), ours, .objectiveC)
        try check(NSMutableDictionary(), ours, .objectiveC)
        let old = ObjectTrialOld()
        try check(old, ours, .swift)
        let change = old.observe(\.count) { _, _ in }
        XCTAssertTrue(String(cString: object_getClassName(old)).contains("NSKVONotifying_"), "the system changed its class")
        // Whether such a class has the mark of Swift is up to the system.
        try withExtendedLifetime(change) { try check(old, ours, nil) }
        let own = ObjectTrialOwn()
        try check(own, ours, .swift)
        weak var held: ObjectTrialOwn?
        held = own
        try check(own, ours, .swift)                    // how often it is held now stands elsewhere
        XCTAssertNotNil(held)
        // A text that the compiler laid into a library.
        try check(kCFBundleNameKey as AnyObject, ours, .objectiveC)
    }

    func testAGenericClassOfOurOwnBeforeAndAfterItHasAName() throws {
        let ours = try Ours(), box = ObjectTrialBox<Int32>()
        XCTAssertEqual(try ours.kind(Self.address(box))?.name, "ProsperAppTests.ObjectTrialBox<\u{2026}>")
        XCTAssertEqual(String(cString: object_getClassName(box)).isEmpty, false)
        try check(box, ours, .swift)
        XCTAssertEqual(try ours.kind(Self.address(box))?.name, "ProsperAppTests.ObjectTrialBox<Swift.Int32>")
    }

    func testOurOwnSmallObjects() throws {
        let ours = try Ours(), objects: [AnyObject] = [NSNumber(value: 7), NSNumber(value: 7_000)]
        for object in objects {
            let word = Self.address(object)
            guard word >> 63 == 1 else { continue }     // Intel has another bit for it
            // Every program has its own marks; a few of them look like a decimal or a number below zero, and then nothing is said.
            let looksLikeOne = StructurePlausible.isDouble(word) || word >> 48 == 0xFFFF
                || StructurePlausible.isFloat(UInt32(truncatingIfNeeded: word)) && StructurePlausible.isFloat(UInt32(truncatingIfNeeded: word >> 32))
            XCTAssertEqual(try ours.search([word]).answers, [looksLikeOne ? nil : .small])
        }
    }

    /// The standard output of C++ is an object of a class with a base that lies further behind.
    func testAnObjectOfCxxOfOurOwn() throws {
        let ours = try Ours(), all = UnsafeMutableRawPointer(bitPattern: -2)
        let at = UInt64(UInt(bitPattern: try XCTUnwrap(dlsym(all, "_ZNSt3__14coutE"))))
        let whole = try XCTUnwrap(ours.kind(at)), part = try XCTUnwrap(ours.kind(at + 8))
        XCTAssertTrue(whole.name.hasPrefix("std::__1::basic_ostream<char"), whole.name)
        XCTAssertEqual([whole.language, part.language], [.cxx, .cxx])
        XCTAssertEqual([whole.inside, part.inside], [nil, 8])
        XCTAssertEqual(part.name, whole.name)
    }

    /// Many classes of a library, each with the first word an object of it has: none is told wrongly.
    func testManyClassesOfALibrary() throws {
        let ours = try Ours()
        let path = try XCTUnwrap(class_getImageName(NSUndoManagerClass()))
        var count: UInt32 = 0
        let list = try XCTUnwrap(objc_copyClassNamesForImage(path, &count))
        defer { free(list) }
        let types = (0..<Int(count)).prefix(500).compactMap { objc_getClass(list[$0]) as? AnyClass }
        XCTAssertGreaterThan(types.count, 100)
        let words = UnsafeMutablePointer<UInt64>.allocate(capacity: types.count * 2)
        defer { words.deallocate() }
        for (number, type): (Int, AnyClass) in types.enumerated() {
            words[number * 2] = Self.address(type) | 1
            words[number * 2 + 1] = 0
        }
        let start = UInt64(UInt(bitPattern: words)), search = try ours.search(types.indices.map { start + UInt64($0) * 16 })
        XCTAssertFalse(search.isCut)
        var told = 0
        for (type, answer): (AnyClass, ObjectAnswer?) in zip(types, search.answers) {
            guard case .object(let kind) = answer else { continue }
            told += 1
            XCTAssertEqual(kind.name, ImageReadable.shown(ImageReadable.text(String(cString: class_getName(type)))))
            XCTAssertEqual(kind.size, class_getInstanceSize(type))
        }
        XCTAssertGreaterThan(told * 20, types.count * 19)
    }

    private func NSUndoManagerClass() -> AnyClass { UndoManager.self }

    /// What is said of these differs by system: no name at all, or the right one.
    func testWhatMayHaveNoAnswerIsNeverWrong() throws {
        let ours = try Ours(), block: @convention(block) () -> Void = { [ours] in _ = ours }
        let objects: [AnyObject] = [DispatchQueue(label: "trial"), unsafeBitCast([Int](), to: AnyObject.self), block as AnyObject, NSObject.self, ObjectTrialOwn.self]
        for object in objects {
            guard let kind = try ours.kind(Self.address(object)) else { continue }
            XCTAssertEqual(kind.name, ImageReadable.shown(ImageReadable.text(String(cString: object_getClassName(object)))))
        }
    }
}

final class ObjectTrialOld: NSObject { @objc dynamic var count = 0 }
final class ObjectTrialOwn { var name = "", number = 0 }
final class ObjectTrialBox<Value> { var value: Value? }
