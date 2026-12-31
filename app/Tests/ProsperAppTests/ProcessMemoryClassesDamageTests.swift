import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3424: all that a class says is a stranger's data: an answer each time, and one damaged class loses only itself.
final class ProcessMemoryClassesDamageTests: XCTestCase {
    private let good = ["500 -[Good go]"]

    /// The reasons for an image with one more class that is damaged, whose own row or rows are gone.
    private func damage(_ change: (inout ClassMaker) -> Void, line: UInt = #line) throws -> [ImageDamage.Reason] {
        var maker = ClassMaker()
        change(&maker)
        maker.type("Good", [("go", 0x500)])
        let found = try maker.read()
        XCTAssertEqual(maker.rows(found), good, line: line)
        XCTAssertEqual(Set(found.damage.map(\.part)), [.classes], line: line)
        return found.damage.map(\.reason)
    }

    func testEachDamageHasItsReason() throws {
        let nowhere: UInt64 = 0x10
        XCTAssertEqual(try damage { $0.classes.append(nowhere) }, [.outside])
        XCTAssertEqual(try damage { $0.classes.append(0) }, [.outside])
        XCTAssertEqual(try damage { $0.classes.append(.max) }, [.outside])
        XCTAssertEqual(try damage { let one = $0.type("Bad"); $0.put(nowhere, at: one + 32) }, [.outside], "no data")
        XCTAssertEqual(try damage { let one = $0.type("Bad"); $0.put(nowhere, at: one) }, [.outside], "no metaclass")
        XCTAssertEqual(try damage { let one = $0.type("Bad"); $0.put(one, at: one) }, [.circle], "its own metaclass")
        XCTAssertEqual(try damage { let one = $0.type(""); _ = one }, [.contradiction], "no name")
        XCTAssertEqual(try damage { maker in
            let one = maker.type("Bad"), two = maker.type("Other")
            maker.put(two, at: one)
            maker.classes.removeLast()
        }, [.contradiction], "a class in place of a metaclass")
        XCTAssertEqual(try damage { $0.type("Bad", list: nowhere) }, [.outside])
        XCTAssertEqual(try damage { let list = $0.place([UInt8](repeating: 7, count: 32)); $0.type("Bad", list: list) }, [.contradiction])
        XCTAssertEqual(try damage { let list = $0.list([("bad", 0x480)], .near); $0.put32(0x9000_000C, at: list); $0.type("Bad", list: list) }, [.notCertain])
        XCTAssertEqual(try damage { let list = $0.list([("bad", 0x480)], .near); $0.type("Bad", list: list | 2) }, [.notCertain])
        XCTAssertEqual(try damage { let list = $0.list([("", 0x480)], .plain); $0.type("Bad", list: list) }, [.contradiction])
        XCTAssertEqual(try damage { let one = $0.type("Bad"); $0.category("", of: one, [("bad", 0x480)]) }, [.contradiction])
        XCTAssertEqual(try damage { $0.category("Lost", of: 0, [("bad", 0x480)]) }, [.notCertain], "its class is not here")
        XCTAssertEqual(try damage { $0.category("Lost", of: nowhere, [("bad", 0x480)]) }, [.outside])
        XCTAssertEqual(try damage { let stub = $0.place([1] + [UInt8](repeating: 0, count: 47)); $0.category("Lost", of: stub, [("bad", 0x480)]) },
                       [.notCertain], "a class that is made later")
    }

    func testTheRecordOfAClassInUse() throws {
        /// The record is the last thing made before the class itself.
        func record(_ maker: ClassMaker, _ type: UInt64) -> UInt64 { type - 32 }
        XCTAssertEqual(try damage { let one = $0.type("Bad", [("bad", 0x480)], use: .once); $0.put(record($0, one), at: record($0, one) + 8) }, [.circle])
        XCTAssertEqual(try damage { let one = $0.type("Bad", [("bad", 0x480)], use: .once); $0.put(0x10, at: record($0, one) + 8) }, [.outside])
        XCTAssertEqual(try damage { let one = $0.type("Bad", [("bad", 0x480)], use: .further); $0.put(0x11, at: record($0, one) + 8) }, [.outside])
        XCTAssertEqual(try damage { maker in
            let one = maker.type("Bad", [("bad", 0x480)], use: .once), two = maker.type("Other", use: .once)
            maker.put(record(maker, two), at: record(maker, one) + 8)
            maker.classes.removeLast()
        }, [.notCertain], "a record that leads to a record")
    }

    func testListsThatNameEachOther() throws {
        XCTAssertEqual(try damage { let at = $0.joined([$0.start]) & ~1; $0.put((~8 + 1) << 16, at: at + 8); $0.type("Bad", list: at | 1) }, [.circle])
        // The first names the second as the class's own, which is no list of methods.
        XCTAssertEqual(try damage { maker in
            let one = maker.joined([maker.start]) & ~1, two = maker.joined([one]) & ~1
            maker.put((two &- (one + 8)) << 16, at: one + 8)
            maker.type("Bad", list: one | 1)
            maker.type("Worse", list: two | 1)
        }, [.contradiction])
    }

    func testLimits() throws {
        XCTAssertEqual(try damage { let list = $0.list([("bad", 0x480)], .plain); $0.put32(65_537, at: list + 4); $0.type("Bad", list: list) }, [.overLimit])
        XCTAssertEqual(try damage { let list = $0.joined([0]); $0.put32(.max, at: (list & ~1) + 4); $0.type("Bad", list: list) }, [.overLimit])
        XCTAssertEqual(try damage { $0.type(String(repeating: "b", count: 65_536), [("bad", 0x480)]) }, [.overLimit])
        XCTAssertEqual(try damage { $0.type("Bad", [(String(repeating: "b", count: 65_529), 0x480)]) }, [.overLimit], "with the class and the signs")
        var maker = ClassMaker()
        maker.type("Fits", [(String(repeating: "b", count: 65_535 - 8), 0x480)])
        let found = try maker.read()
        XCTAssertEqual(found.entries.map(\.length), [65_535])
        XCTAssertEqual(found.damage, [])

        // More classes than any program has: the first ones are looked at, as far as they are there.
        (maker.listed, maker.dataSize) = (ImageClassLimit.classes + 1, 0x100_0000)
        XCTAssertEqual(try maker.read().damage.map(\.reason), [.overLimit, .cutOff])
        XCTAssertEqual(try maker.read().entries.count, 1)
    }

    /// Many classes that all lead to one long list.
    func testTheWholeImageHasALimitToo() throws {
        var maker = ClassMaker()
        maker.type("First", [("go", 0x500)])
        let list = maker.list([("bad", 0x90_0000)], .plain)
        maker.put32(65_536, at: list + 4)
        for number in 0..<80 { maker.type("Many\(number)", list: list) }
        let work = ImageWork { true }
        let found = try ImageClasses(maker.head(), ImageReader(source: ImageMemory(maker.memory()), work: work), selectors: nil)
        XCTAssertEqual(maker.rows(found), good.map { $0.replacingOccurrences(of: "Good", with: "First") })
        XCTAssertTrue(found.damage.contains(ImageDamage(.classes, .overLimit)))
        XCTAssertEqual(found.classes, 65, "at the 65th the limit is passed")
        XCTAssertLessThan(work.steps, 2_000_000)
    }

    // MARK: Cut and turned

    private func sample() -> ClassMaker {
        var maker = ClassMaker()
        let shape = maker.type("Shape", [("area", 0x480), ("moveTo:with:", 0x500)], [("shape", 0x440)], form: .plain, use: .further)
        maker.type("Near", [("go", 0x484)], [("make", 0x444)], form: .near, use: .once)
        maker.type("Shared", [("run", 0x488)], form: .shared)
        let added = maker.category("Extra", of: shape, [("draw", 0x5C0)], [("extra", 0x5C4)], form: .near)
        maker.type("Joined", list: maker.joined([added, maker.list([("own", 0x48C)], .near)]))
        return maker
    }

    private func read(_ maker: ClassMaker, _ head: ImageHead, _ bytes: [UInt8]) throws -> (ImageClasses, steps: Int) {
        let work = ImageWork { true }
        return (try ImageClasses(head, ImageReader(source: ImageMemory(maker.memory(bytes)), work: work), selectors: maker.selectors), work.steps)
    }

    func testACutAtEveryLength() throws {
        let maker = sample(), whole = maker.inside, head = try maker.head(), all = Set(maker.rows(try maker.read()))
        XCTAssertEqual(all.count, 9)
        for length in 0...whole.count {
            let (found, steps) = try read(maker, head, Array(whole.prefix(length)))
            XCTAssertTrue(Set(maker.rows(found)).isSubset(of: all), "a whole name or none, at \(length)")
            XCTAssertEqual(found.damage.isEmpty, length == whole.count, "\(length)")
            XCTAssertLessThan(steps, 20_000)
        }
    }

    func testFiveThousandTurns() throws {
        let maker = sample(), whole = maker.whole, head = try maker.head()
        var state: UInt64 = 0x3424, most = 0, changed = 0
        func next(_ below: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(below))
        }
        let plain = maker.rows(try maker.read())
        for _ in 0..<5_000 {
            var bytes = whole
            for _ in 0...next(4) { bytes[next(bytes.count)] = [0, 1, 0x7F, 0x80, 0xFF, UInt8(next(256))][next(6)] }
            let (found, steps) = try read(maker, head, bytes)
            most = max(most, steps)
            if maker.rows(found) != plain { changed += 1 }
            XCTAssertEqual(found.entries.indices.compactMap(found.name).count, found.entries.count)
        }
        XCTAssertGreaterThan(changed, 1_000, "the turns do reach it")
        XCTAssertLessThan(most, 500_000)
        print("#3424 measured: \(changed) of 5000 turns changed the answer, \(most) steps at most")
    }

    func testItStopsAndSeesTheEnd() throws {
        let maker = sample(), head = try maker.head(), memory = maker.memory()
        XCTAssertEqual(ImageRig.fault { _ = try ImageClasses(head, from: ImageMemory(memory), isWanted: { false }) }, .stopped)
        memory.onRead = { [unowned memory] in if $0 == 3 { memory.end() } }
        XCTAssertEqual(ImageRig.fault { _ = try ImageClasses(head, from: ImageMemory(memory)) }, .targetGone)
    }
}
