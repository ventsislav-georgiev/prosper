import Darwin
import Foundation
@testable import ProcessMemoryCore
@testable import ProcessMemoryToolCore
import ProsperAppStageCore
import XCTest

extension MemoryTextsWish {
    /// The lab's look: both forms, all kinds of memory, and the lab's usual values. The type itself has none.
    init(number: UInt32, filter: RegionFilter = .usual, least: Int = usualLeast, typed: String = "") {
        self.init(number: number, forms: .all, memory: .all, filter: filter, least: least, typed: typed)
    }
}

/// #3564: a look for texts of one form, and in some kinds of memory. Made-up memory and maps, and the practice program.
final class ProcessMemoryTextKindsTests: XCTestCase {
    private typealias Place = MemoryTextFinder.Place
    private static let everyMemory = (1...7 as ClosedRange<UInt8>).map { MemoryKinds(rawValue: $0) }
    private static let page: UInt64 = 0x4000

    private func wide(_ text: String) -> [UInt8] { text.utf16.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8(truncatingIfNeeded: $0 >> 8)] } }

    // MARK: forms

    private func places(_ bytes: [UInt8], _ forms: TextForms, least: Int = 5, typed: String = "", limits: MemoryTextsLimits = .init(), cut: Int = .max) -> [Place] {
        finder(bytes, forms, least: least, typed: typed, limits: limits, cut: cut).places
    }
    private func finder(_ bytes: [UInt8], _ forms: TextForms, least: Int = 5, typed: String = "", limits: MemoryTextsLimits = .init(), cut: Int = .max) -> MemoryTextFinder {
        var finder = MemoryTextFinder(least: least, typed: typed, forms: forms, limits: limits)
        bytes.withUnsafeBytes { all in
            var at = 0
            while at < all.count {
                let count = min(cut, all.count - at)
                if !finder.take(UnsafeRawBufferPointer(rebasing: all[at..<at + count]), at: 0x10000 + UInt64(at), isWanted: { true }) { break }
                at += count
            }
        }
        finder.end()
        return finder
    }

    func testAFormThatIsOffMakesNoTextOfTheOther() {
        // Each pair of these is a letter of UTF-16 with a zero behind them: texts of one byte each, also when nobody wants those.
        XCTAssertEqual(places(Array("Hello worlds".utf8) + [0, 0], .utf16), [])
        let cyrillic = Array("Здравей, свят".utf8)
        XCTAssertEqual(places(cyrillic + [0, 0, 0], .utf16), [])
        // And Chinese in UTF-16 has stretches that look like ASCII.
        let chinese = wide(String(repeating: "中文信息处理系统", count: 4) + "乎久也习乡" + String(repeating: "中文信息处理系统", count: 2))
        XCTAssertEqual(places([0, 0] + chinese + [0, 0], .utf8), [])
        let both = Array("plain".utf8) + [0, 0, 0] + wide("other") + [0, 0]
        XCTAssertEqual(places(both, .utf8).map(\.form), [.utf8])
        XCTAssertEqual(places(both, .utf16).map(\.form), [.utf16])
        XCTAssertEqual(places(both, .all).map(\.form), [.utf8, .utf16])
    }

    /// A fixed seed: the same bytes each time.
    private struct Dice: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ z >> 30) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ z >> 27) &* 0x94D0_49BB_1331_11EB
            return z ^ z >> 31
        }
    }

    func testBothFormsAreTheTwoSingleLooksTogether() {
        var dice = Dice(state: 3564), count = (one: 0, other: 0)
        let signs = Array("abcXYZ 019.-éЖщ中文字")
        for round in 0..<400 {
            var bytes: [UInt8] = []
            while bytes.count < 1500 {
                let text = String((0..<Int.random(in: 1...40, using: &dice)).map { _ in signs.randomElement(using: &dice)! })
                switch Int.random(in: 0..<6, using: &dice) {
                case 0, 1: bytes += Array(text.utf8)
                case 2, 3: bytes += wide(text)
                case 4: bytes += (0..<Int.random(in: 1...60, using: &dice)).map { _ in UInt8.random(in: 0...255, using: &dice) }
                default: bytes += [UInt8](repeating: 0, count: Int.random(in: 1...9, using: &dice))
                }
            }
            let typed = round % 4 == 3 ? "a" : "", cut = Int.random(in: 1...700, using: &dice)
            let all = places(bytes, .all, typed: typed, cut: cut), one = places(bytes, .utf8, typed: typed, cut: cut), other = places(bytes, .utf16, typed: typed, cut: cut)
            XCTAssertEqual(all.filter { $0.form == .utf8 }, one, "round \(round)")
            XCTAssertEqual(all.filter { $0.form == .utf16 }, other, "round \(round)")
            count = (count.one + one.count, count.other + other.count)
        }
        XCTAssertGreaterThan(count.one, 1000)
        XCTAssertGreaterThan(count.other, 1000)
    }

    func testTheSmallestLengthAndTheLimitsCountKeptTextsOnly() {
        let short = wide("five5") + [0, 0] + Array("five5".utf8) + [0, 0, 0] + wide("sixsix") + [0, 0] + Array("sixsix".utf8) + [0, 0]
        XCTAssertEqual(places(short, .utf16, least: 6).map(\.length), [12])
        XCTAssertEqual(places(short, .utf8, least: 6).map(\.length), [6])
        // Seven texts of UTF-8 before each one of UTF-16.
        let one = (0..<7).flatMap { _ in Array("letters".utf8) + [0] } + wide("other") + [0, 0, 0, 0, 0, 0], many = (0..<5).flatMap { _ in one }
        for limits in [MemoryTextsLimits(texts: 3), MemoryTextsLimits(bytes: 3 * MemoryLayout<Place>.stride)] {
            let found = finder(many, .utf16, limits: limits)
            XCTAssertEqual(found.places.map(\.form), [.utf16, .utf16, .utf16])
            XCTAssertEqual(found.places.last?.address, 0x10000 + UInt64(2 * one.count + 56))
            XCTAssertTrue(found.full != nil)
        }
        XCTAssertTrue(finder(many, .utf16, limits: MemoryTextsLimits(texts: 5)).full == nil, "exactly five, and nothing is missing")
    }

    // MARK: kinds of memory

    private struct Part { let name: String, entry: MapEntry, kind: MemoryKinds }
    private static let r = VM_PROT_READ, rw = VM_PROT_READ | VM_PROT_WRITE, rx = VM_PROT_READ | VM_PROT_EXECUTE

    /// As the trial saw them on macOS 27.3, one behind the other without a gap but where it says so.
    private static let parts: [Part] = {
        var at: UInt64 = 0x1_0000_0000, all: [Part] = []
        func add(_ name: String, _ kind: MemoryKinds, _ protection: vm_prot_t, _ share: Int32, file: Bool = false, offset: UInt64 = 0, tag: Int32 = 0, depth: UInt32 = 0, gap: Bool = false) {
            if gap { at += page }
            all.append(Part(name: name, entry: MapEntry(start: at, size: page, protection: protection, tag: UInt32(tag), share: share, isBacked: file, depth: depth, offset: offset), kind: kind))
            at += page
        }
        add("program, code", .libraries, rx, SM_COW, file: true)
        add("program, constants", .libraries, r, SM_COW, file: true, offset: 0xC000)
        add("program, data", .libraries, rw, SM_COW, file: true)
        add("program, zeros", .own, rw, SM_PRIVATE)
        add("program, names", .libraries, r, SM_COW, file: true, offset: 0x1C000)
        add("loader", .own, rw, SM_PRIVATE, tag: VM_MEMORY_DYLD)
        add("of the system, shared", .mapped, r, SM_SHARED_ALIASED)
        add("own memory", .own, rw, SM_PRIVATE)
        add("own memory, not used yet", .own, rw, SM_EMPTY)
        add("own memory, read only", .own, r, SM_PRIVATE)
        add("made code", .own, rx, SM_PRIVATE)
        add("file, private", .mapped, r, SM_COW, file: true)
        add("file, private, only this program has it", .mapped, r, SM_PRIVATE, file: true)
        add("file, private, can be written", .mapped, rw, SM_COW, file: true)
        add("file, private, further on", .mapped, r, SM_COW, file: true, offset: 0x8000)
        add("file, shared", .mapped, rw, SM_SHARED, file: true)
        add("file, shared, code", .mapped, rx, SM_SHARED, file: true)
        add("shared memory", .mapped, rw, SM_SHARED_ALIASED)
        add("shared with another program", .mapped, rw, SM_TRUESHARED)
        add("a copy", .own, rw, SM_COW)
        add("library, code", .libraries, rx, SM_COW, file: true, offset: 0x4000, gap: true)
        add("library, constants the loader has changed", .libraries, r, SM_COW, file: true)
        add("library, data", .libraries, rw, SM_COW, file: true)
        add("library, names", .libraries, r, SM_COW, file: true, offset: 0x2C000)
        add("file right behind it", .mapped, r, SM_COW, file: true)
        add("another library, code", .libraries, rx, SM_COW, file: true)
        add("another library, data", .libraries, rw, SM_COW, file: true)
        add("heap behind it", .own, rw, SM_PRIVATE, tag: VM_MEMORY_MALLOC_TINY)
        add("heap after a fork", .own, rw, SM_COW, tag: VM_MEMORY_MALLOC_SMALL)
        add("file behind the heap", .mapped, r, SM_COW, file: true, offset: 0x4000)
        add("file with a gap before it", .mapped, rw, SM_COW, file: true, gap: true)
        add("stack", .own, rw, SM_PRIVATE, tag: VM_MEMORY_STACK)
        add("libraries of the system, code", .libraries, rx, SM_COW, file: true, depth: 1, gap: true)
        add("libraries of the system, no file", .libraries, r, SM_COW, depth: 1)
        add("libraries of the system, constants in the own map", .libraries, r, SM_COW, file: true)
        add("libraries of the system, data in the own map", .libraries, rw, SM_COW, file: true)
        add("libraries of the system, data by its tag", .libraries, rw, SM_COW, file: true, tag: VM_MEMORY_UNSHARED_PMAP, gap: true)
        return all
    }()

    /// The entries at depth 1 lie in one inner map, as the kernel gives it. `steps`: how often it was asked at depth 1.
    private func reader(_ steps: Shared<Int> = Shared(0), bytes: [UInt64: UInt8] = [:]) throws -> MachReader {
        var calls = MachCalls()
        let one = TargetIdentity(pid: 4711, version: 1), entries = Self.parts.map(\.entry), inner = entries.filter { $0.depth == 1 }
        let start = try XCTUnwrap(inner.first).start
        let nested = MapEntry(start: start, size: UInt64(inner.count) * Self.page, protection: VM_PROT_READ, tag: UInt32(VM_MEMORY_SHARED_PMAP), share: SM_SHARED_ALIASED, isSubmap: true)
        calls.identity = { _ in one }
        calls.pageSize = { _ in Int(Self.page) }
        calls.region = { _, address, depth in
            guard let entry = entries.first(where: { address < $0.start + $0.size }) else { return (KERN_INVALID_ADDRESS, MapEntry(start: 0, size: 0)) }
            guard entry.depth == 1 else { return (KERN_SUCCESS, entry) }
            if depth > 0 { steps.change { $0 += 1 } }
            return (KERN_SUCCESS, depth > 0 ? entry : nested)
        }
        calls.read = { _, address, buffer in
            for index in buffer.indices { buffer[index] = bytes[address + UInt64(index)] ?? 0 }
            return (KERN_SUCCESS, UInt64(buffer.count))
        }
        return try MachReader(port: 0, expecting: one, calls: calls)
    }

    func testEveryRegionIsOfExactlyOneKind() throws {
        let reader = try reader()
        for memory in Self.everyMemory {
            let found = Set(try reader.map(.all, memory).regions.map(\.memory.start))
            for part in Self.parts { XCTAssertEqual(found.contains(part.entry.start), memory.contains(part.kind), "\(part.name), \(memory)") }
        }
        XCTAssertEqual(try reader.map(.all, .all), try reader.map(.all))
        XCTAssertEqual(try reader.map(.all).regions.count, Self.parts.count)
    }

    /// The system's libraries are a walk of their own of thousands of regions: not for a look that leaves them out.
    func testTheInnerMapIsNotWalkedForNothing() throws {
        let steps = Shared(0), reader = try reader(steps)
        _ = try reader.map(.all, [.own, .mapped])
        XCTAssertEqual(steps.value, 0)
        _ = try reader.map(.all, .libraries)
        XCTAssertGreaterThan(steps.value, 0)
        // Without them the parts in the own map still count as theirs.
        var filter = RegionFilter.all
        filter.sharedCache = false
        let wanted = Self.parts.filter { $0.kind == .libraries && $0.entry.depth == 0 && $0.entry.tag != UInt32(VM_MEMORY_UNSHARED_PMAP) }.map(\.entry.start)
        XCTAssertEqual(try reader.map(filter, .libraries).regions.map(\.memory.start), wanted)
    }

    /// What the lab looks through is what its filter takes, whatever the kind.
    func testTheLabLooksThroughWhatItDid() throws {
        let reader = try reader()
        func starts(_ readOnlyToo: Bool) throws -> [UInt64] { try reader.map(MemoryTextsWish.pages(readOnlyToo: readOnlyToo), .all).regions.map(\.memory.start) }
        func wanted(_ takes: (MapEntry) -> Bool) -> [UInt64] {
            let shared: [Int32] = [SM_SHARED, SM_TRUESHARED, SM_SHARED_ALIASED], ofTheSystem = UInt32(VM_MEMORY_UNSHARED_PMAP)
            let all = Self.parts.map(\.entry).filter { $0.depth == 0 && !shared.contains($0.share) && $0.tag != ofTheSystem }
            return all.filter(takes).map(\.start)
        }
        XCTAssertEqual(try starts(false), wanted { $0.protection & VM_PROT_WRITE != 0 })
        XCTAssertEqual(try starts(true), wanted { _ in true })
    }

    private func look(_ wish: MemoryTextsWish, _ source: MemoryTextsJob.Source) throws -> [Place] {
        guard case .found(let held, let news) = MemoryTextsJob(source, wish).run() else { throw MemoryPracticeTests.Trouble(description: "no list") }
        XCTAssertEqual(Int(news.count), held.places.count)
        return held.places
    }

    func testATextOverTheBorderOfTwoKindsIsWholeWhenBothAreOn() throws {
        let parts = Self.parts, second = try XCTUnwrap(parts.firstIndex { $0.name == "file, private" }), border = parts[second].entry.start
        XCTAssertEqual([parts[second - 1].kind, parts[second].kind], [.own, .mapped])
        for (form, text, width) in [(TextForms.utf8, Array("seven and eight".utf8), 1), (.utf16, wide("seven and eight"), 2)] as [(TextForms, [UInt8], Int)] {
            let start = border - UInt64(6 * width), whole = UInt64(text.count)
            var bytes: [UInt64: UInt8] = [:]
            for (offset, byte) in text.enumerated() { bytes[start + UInt64(offset)] = byte }
            let source = MemoryTextsJob.Source(try reader(bytes: bytes))
            for memory in Self.everyMemory {
                let found = try look(MemoryTextsWish(number: 1, forms: form, memory: memory, filter: .all, least: 5, typed: ""), source).map { [$0.address, UInt64($0.length)] }
                let wanted: [[UInt64]] = switch (memory.contains(.own), memory.contains(.mapped)) {
                case (true, true): [[start, whole]]
                case (true, false): [[start, border - start]]
                case (false, true): [[border, start + whole - border]]
                case (false, false): []
                }
                XCTAssertEqual(found, wanted, "\(form) \(memory)")
            }
        }
    }

    func testATextOverTheBorderOfAPieceInEachFormAlone() throws {
        let piece = UInt64(MemoryTextsJob.piece), target = FakeTarget([(0x10000, [UInt8](repeating: 0, count: 2 * Int(piece)))])
        let first = 0x10000 + piece - 6, second = 0x10000 + piece + 0x100
        func put(_ bytes: [UInt8], _ at: UInt64) { for (offset, byte) in bytes.enumerated() { target.put(byte, at: at + UInt64(offset)) } }
        let source = MemoryTextsJob.Source(memory: target) { _, _ throws(ReadFault) in
            MachMap(regions: try target.regions().map { MachRegion(memory: $0, protection: 3, tag: 1) }, isWhole: true)
        }
        for (form, other, text, rest) in [(TextForms.utf8, TextForms.utf16, Array("over the border".utf8), wide("the other")), (.utf16, .utf8, wide("over the border"), Array("the other".utf8))] as [(TextForms, TextForms, [UInt8], [UInt8])] {
            put([UInt8](repeating: 0, count: 0x200), first)
            put(text, first)
            put(rest, second)
            func found(_ forms: TextForms) throws -> [UInt64] { try look(MemoryTextsWish(number: 1, forms: forms, memory: .all, filter: .usual, least: 5, typed: ""), source).flatMap { [$0.address, UInt64($0.length)] } }
            XCTAssertEqual(try found(form), [first, UInt64(text.count)])
            XCTAssertEqual(try found(other), [second, UInt64(rest.count)])
        }
    }

    func testWhatWasLeftOutIsSaid() {
        XCTAssertTrue(MemoryKinds.all.leftOut == nil)
        XCTAssertEqual(MemoryKinds.own.leftOut, "Libraries were left out. Mapped files and shared memory were left out.")
        XCTAssertEqual(MemoryKinds([.libraries, .mapped]).leftOut, "Memory of its own was left out.")
        XCTAssertEqual(Set(Self.everyMemory.map { $0.leftOut ?? "" }).count, 7)
    }

    // MARK: the wire

    private func heard(_ frame: [UInt8]) throws -> LabMessage? {
        var decoder = LabDecoder(longest: LabWire.longestCall)
        decoder.push(frame)
        return try decoder.next()
    }

    func testEveryChoiceGoesOverTheWireAndNothingElse() throws {
        func frame(_ forms: TextForms, _ memory: MemoryKinds) -> [UInt8] {
            LabWire.frame(.call(1, .textsStart(MemoryTextsWish(number: 9, forms: forms, memory: memory, filter: .all, least: 7, typed: "ab"))))
        }
        for forms in [TextForms.utf8, .utf16, .all] {
            for memory in Self.everyMemory {
                let call = LabCall.textsStart(MemoryTextsWish(number: 9, forms: forms, memory: memory, filter: .all, least: 7, typed: "ab"))
                XCTAssertTrue(call.makesSense)
                XCTAssertEqual(try heard(LabWire.frame(.call(1, call))), .call(1, call))
            }
        }
        // Length, version, message, number of the call, call, number of the look.
        let place = 4 + 1 + 1 + 4 + 1 + 4, right = frame(.utf16, .mapped)
        XCTAssertEqual(Array(right[place...place + 1]), [2, 4])
        for (at, value) in [(0, 4), (0, 7), (0, 128), (1, 8), (1, 15), (1, 128)] as [(Int, UInt8)] {
            var wrong = right
            wrong[place + at] = value
            XCTAssertThrowsError(try heard(wrong), "\(at) \(value)") { XCTAssertEqual($0 as? StageDecoder.Problem, .payload) }
        }
        // Nothing at all comes over, as a wrong length does, and is refused by who would begin it.
        for (forms, memory) in [([], .all), (.all, [])] as [(TextForms, MemoryKinds)] {
            guard case .call(1, let call)? = try heard(frame(forms, memory)) else { return XCTFail("not heard") }
            XCTAssertFalse(call.makesSense)
        }
    }

    // MARK: the practice program

    func testTheKindsOfThePracticeProgram() throws {
        let practice = try PracticeRig()
        defer { practice.end() }
        let heap = try practice.made("region 2"), code = try practice.made("answer"), reader = try practice.reader(.all)
        let whole = try reader.map(.all).regions, kinds = try [MemoryKinds.own, .libraries, .mapped].map { try reader.map(.all, $0).regions }
        func has(_ regions: [MachRegion], _ address: UInt64) -> Bool { regions.contains { address >= $0.memory.start && address - $0.memory.start < $0.memory.size } }
        XCTAssertEqual(kinds.map { has($0, heap) }, [true, false, false])
        XCTAssertEqual(kinds.map { has($0, code) }, [false, true, false])
        let library = UInt64(UInt(bitPattern: try XCTUnwrap(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "getpid"))))
        XCTAssertEqual(kinds.map { has($0, library) }, [false, true, false])
        let starts = kinds.map { Set($0.map(\.memory.start)) }
        XCTAssertEqual(starts.map(\.count).reduce(0, +), starts.reduce(Set()) { $0.union($1) }.count, "none is in two")
        // It stands still between the walks, as it waits for its next word.
        XCTAssertEqual(starts.reduce(Set()) { $0.union($1) }, Set(whole.map(\.memory.start)))
        // Each file the program has loaded.
        for file in try XCTUnwrap(try reader.modules.list()).files { XCTAssertEqual(kinds.map { has($0, file.header) }, [false, true, false], "a loaded file") }
        var small = RegionFilter.all
        small.sharedCache = false
        func size(_ regions: [MachRegion]) -> UInt64 { regions.reduce(0) { $0 + $1.memory.size } >> 20 }
        print("#3564 MB: own \(size(kinds[0])), libraries \(size(kinds[1])), without the shared cache \(size(try reader.map(small, .libraries).regions)), mapped \(size(kinds[2])); regions \(kinds.map(\.count))")
    }
}
