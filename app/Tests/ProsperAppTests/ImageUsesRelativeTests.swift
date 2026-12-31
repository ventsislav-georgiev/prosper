import Foundation
@testable import ImageUsesCore
@testable import ProcessMemoryCore
import XCTest

/// #3423: pointers of 32 bits, counted from where they stand.
final class ImageUsesRelativeTests: XCTestCase {
    private typealias M = ImageUsesMaker
    private typealias R = ImageUsesRig
    private typealias U = ImageUsesRelative
    private let base = ImageUsesMaker.base

    /// Words from `at` on; a place is written as its distance from there.
    private enum Word { case number(UInt32), to(UInt64), slot(UInt64) }

    private func bytes(_ at: UInt64, _ words: [Word]) -> [UInt8] {
        M.words(words.enumerated().map { index, word in
            let here = at + UInt64(index) * 4
            switch word {
            case .number(let number): return number
            case .to(let place): return UInt32(truncatingIfNeeded: place &- here)
            case .slot(let place): return UInt32(truncatingIfNeeded: place &- here) | 1
            }
        })
    }

    private func read(_ name: String, _ words: [Word], at: UInt64 = 0x2000) throws -> ImageUses {
        try R.read(M(sections: [.init(name: name, at: at, bytes: bytes(at, words))], starts: [0x1000]))
    }

    private func check(_ name: String, _ words: [Word], _ wanted: [String], _ gaps: ImageUsesGaps = [], _ why: String = "", line: UInt = #line) throws {
        let uses = try read(name, words)
        XCTAssertEqual(R.lines(uses), wanted.map { $0 + " pointer" }, "\(name) \(why)", line: line)
        XCTAssertEqual(uses.gaps, gaps, "\(name) \(why)", line: line)
    }

    func testListsOfPointers() throws {
        for name in ["__swift5_types", "__swift5_types2", "__swift5_protos"] {
            try check(name, [.to(0x3000), .slot(0x4010), .number(0), .number(1), .to(0x3012), .to(0x1000)], ["2000 3000", "2004 4010", "2010 3010", "2014 1000"], [], "through a slot: the slot")
        }
        for name in ["__swift5_proto", "__swift_as_entry", "__swift_as_ret", "__swift_as_cont"] {
            try check(name, [.to(0x3000), .number(0), .to(0x1000)], ["2000 3000", "2008 1000"])
        }
        try check("__swift5_types", [.to(0x40_0000), .number(.max), .number(0x8000_0000), .number(0x7FFF_FFFC)], ["2004 2000"], [], "out of the library")
        try check("__swift5_builtin", [.to(0x3000), .number(8), .number(8), .number(8), .number(1), .to(0x3010), .number(0), .number(1), .number(1), .number(0)], ["2000 3000", "2014 3010"])
    }

    func testTablesWithAHead() throws {
        let size: Word = .number(12 << 16)
        try check("__swift5_fieldmd", [.to(0x3000), .number(0), size, .number(2), .number(2), .to(0x3004), .to(0x3100), .number(0), .number(0), .to(0x3108),
                                       .to(0x3020), .to(0x3030), size, .number(0)],
                  ["2000 3000", "2014 3004", "2018 3100", "2024 3108", "2028 3020", "202c 3030"])
        try check("__swift5_assocty", [.to(0x3000), .to(0x3010), .number(1), .number(8), .to(0x3100), .to(0x3020), .to(0x3000), .to(0x3010), .number(0), .number(8)],
                  ["2000 3000", "2004 3010", "2010 3100", "2014 3020", "2018 3000", "201c 3010"])
        try check("__swift5_capture", [.number(2), .number(1), .number(7), .to(0x3000), .to(0x3008), .to(0x3010), .to(0x3018), .number(0), .number(0), .number(0),
                                       .number(1), .number(0), .number(0), .to(0x3020)],
                  ["200c 3000", "2010 3008", "2014 3010", "2018 3018", "2034 3020"])
        try check("__swift5_mpenum", [.to(0x3000), .number(3 << 16 | 1), .number(0x20), .number(0x30), .to(0x3008), .number(1 << 16)], ["2000 3000", "2010 3008"])
    }

    /// What does not fit the layout ends the reading, and is said.
    func testATableThatIsNotAsItShouldBe() throws {
        let right: [Word] = [.to(0x3000), .number(0), .number(12 << 16), .number(0)]
        for head in [[.to(0x3000), .number(0), .number(16 << 16), .number(0)], [.to(0x3000), .number(0), .number(12 << 16), .number(5), .number(0), .to(0x3000)],
                     [.to(0x3000), .number(0), .number(12 << 16), .number(.max)], [.to(0x3000), .to(0x3000), .number(12 << 16)]] as [[Word]] {
            try check("__swift5_fieldmd", right + head, ["2000 3000"], .relativePointers)
        }
        try check("__swift5_assocty", [.to(0x3000), .to(0x3000), .number(1), .number(12), .number(0), .number(0)], [], .relativePointers)
        try check("__swift5_assocty", [.to(0x3000), .to(0x3000), .number(1), .number(8), .to(0x3000)], [], .relativePointers)
        try check("__swift5_capture", [.number(.max), .number(.max), .number(0), .to(0x3000)], [], .relativePointers)
        try check("__swift5_mpenum", [.to(0x3000), .number(1), .to(0x3000)], [], .relativePointers, "a table without words")
        try check("__swift5_builtin", [.to(0x3000), .number(0), .number(0), .number(0), .number(0), .to(0x3000)], ["2000 3000"], .relativePointers)
        try check("__objc_methlist", [.number(24), .number(1), .to(0x3000), .to(0x3000), .to(0x3000)], [], .relativePointers, "a list with whole pointers")
        try check("__objc_methlist", [.number(0x8000_000C), .number(2), .to(0x3000), .to(0x3000), .to(0x3000)], [], .relativePointers)
    }

    private func methods(slide: UInt64 = 0) -> M {
        let head: Word = .number(0x8000_000C)
        return M(sections: [
            .init(name: "__text", at: 0x1000, bytes: M.words([ArmWord.ret, ArmWord.ret]), flags: M.code),
            .init(name: "__objc_methlist", at: 0x2000, bytes: bytes(0x2000, [head, .number(1), .to(0x4100), .to(0x3000), .to(0x1000), .number(0),
                                                                             head, .number(2), .to(0x4100), .to(0x3000), .number(0), .to(0x4108), .to(0x3000), .to(0x1004)])),
            .init(name: "__objc_methtype", at: 0x3000, bytes: Array("v16@0:8\0".utf8), flags: M.texts),
            .init(name: "__objc_methname", at: 0x3100, bytes: Array("jumpHigh\0sitDown\0".utf8), flags: M.texts),
            .init(name: "__objc_selrefs", at: 0x4100, bytes: M.bytes(base + slide + 0x3100) + M.bytes(base + slide + 0x3109), flags: 5),
        ], starts: [0x1000, 0x1004])
    }

    /// From the text of a selector over its slot to the method, and from the code back to the list.
    func testSmallMethodLists() throws {
        let uses = try R.read(methods()), wanted = ["2008 4100 pointer", "200c 3000 pointer", "2010 1000 pointer", "2020 4100 pointer", "2024 3000 pointer",
                                                    "202c 4108 pointer", "2030 3000 pointer", "2034 1004 pointer", "4100 3100 pointer", "4108 3109 pointer"]
        XCTAssertEqual(R.lines(uses), wanted)
        XCTAssertEqual(uses.gaps, [])
        let slot = try XCTUnwrap(uses.users(of: base + 0x3109).rows.first?.holder)
        XCTAssertEqual(R.lines(uses.users(of: slot)), ["202c 4108 pointer"])
        XCTAssertEqual(uses.unusedFunctions().rows, [], "each is a method")
        let slide: UInt64 = 0x1234_4000, (memory, table) = try R.memory(methods(slide: slide), slide: slide)
        XCTAssertEqual(R.lines(try ImageUses(memory: memory, table: table), base: base + slide), wanted)
        let (_, own) = try R.table(methods().build())
        XCTAssertTrue(R.all(try ImageUses(kept: uses.kept(), for: own.head)) == R.all(uses))
    }

    /// In the shared cache the names are counted from a place that the library does not tell.
    func testMethodListsOfTheSharedCache() throws {
        try check("__objc_methlist", [.number(0xC000_000C), .number(1), .to(0x4100), .to(0x3000), .to(0x1000)], ["200c 3000", "2010 1000"], .relativePointers)
        try check("__objc_methlist", [.number(0xC000_000F), .number(0)], [])
    }

    func testSectionsThatAreNotKnownAreSaid() throws {
        for name in ["__swift5_typeref", "__swift5_entry", "__swift5_acfuncs", "__swift5_replace", "__swift5_later", "__swift_as_later", "__constg_swiftt"] {
            try check(name, [.to(0x3000)], [], .relativePointers)
        }
        for name in ["__swift5_reflstr", "__const", "__data", "__swift_ast"] { try check(name, [.to(0x3000)], []) }
        let data = try R.read(M(sections: [.init(name: "__swift5_later", at: 0x4000, bytes: M.bytes(base + 0x2000))]))
        XCTAssertEqual(R.lines(data), ["4000 2000 pointer"], "whole pointers in it are read as before")
        let kept = try R.read(M(sections: [.init(name: "__swift5_typeref", at: 0x2000, bytes: [1])])), (_, table) = try R.table(M().build())
        XCTAssertEqual(try ImageUses(kept: kept.kept(), for: table.head).gaps, [.relativePointers, .starts])
    }

    /// Longer than the piece that is read at once, with rows over the border.
    func testALongTable() throws {
        let rows = 30_000, at: UInt64 = 0x4000
        var words: [Word] = [.to(0x2000), .number(0), .number(12 << 16), .number(UInt32(rows))]
        for _ in 0..<rows { words += [.number(0), .to(0x2004), .to(0x2008)] }
        words += [.to(0x2000), .number(0), .number(12 << 16), .number(0)]
        let table = bytes(at, words)
        XCTAssertGreaterThan(table.count, Int(ImageUsesLimit.piece))
        var maker = M(sections: [.init(name: "__swift5_fieldmd", at: at, bytes: [], size: UInt64(table.count))], starts: [0x1000])
        maker.dataSize = 0xF_0000
        let memory = ImageMemory(FakeTarget([(base, Array(maker.build().prefix(0x4000)) + table)])), names = try ImageTable(ImageHead(memory: memory, at: base), from: memory)
        let uses = try ImageUses(memory: memory, table: names)
        var users = [0]
        for row in 0..<rows { users += [20 + row * 12, 24 + row * 12] }
        users.append(16 + rows * 12)
        XCTAssertTrue(uses.rows.map { Int($0.user) - Int(at) } == users)
        XCTAssertEqual([0x2000, 0x2004, 0x2008].map { uses.count(of: base + $0..<base + $0 + 1) }, [2, rows, rows])
        XCTAssertFalse(uses.gaps.contains(.relativePointers))
        // Asked before the section and at each piece of it.
        let asked = Asked(), stopped = try ImageUses(memory: memory, table: names, isWanted: { asked.next() < 3 })
        XCTAssertEqual([stopped.count, asked.count], [0, 3])
        XCTAssertTrue(stopped.gaps.contains(.stopped))
    }

    func testAnyBytes() throws {
        let names = ["__swift5_types", "__swift5_proto", "__swift5_builtin", "__swift5_fieldmd", "__swift5_assocty", "__swift5_capture", "__swift5_mpenum", "__objc_methlist"]
        XCTAssertEqual(Set(names.compactMap { U.form(of: $0).map { "\($0)" } }).count, 8, "one of each layout")
        var random = PointerMapSeed(state: 5)
        for name in names + ["__unwind_info"] {
            for number in 0..<60 {
                let count = Int.random(in: 1...200, using: &random), at = 0x2000 + UInt64(number % 5)
                var bytes = (0..<count).map { _ in UInt8.random(in: 0...255, using: &random) }
                // Small numbers, so that some of it looks right; and all ones, and nothing.
                if number % 3 == 0 { bytes = bytes.enumerated().map { $0 % 4 == 0 ? $1 & 15 : 0 } }
                if number % 3 == 1, count > 16 { bytes.replaceSubrange(0..<16, with: M.words([0x8000_000C, 2, 12 << 16, 8])) }
                if number == 7 { bytes = bytes.map { _ in 255 } }
                if number == 8 { bytes = bytes.map { _ in 0 } }
                for base in [M.base, 0] {
                    let maker = M(base: base, sections: [.init(name: "__text", at: 0x1000, bytes: M.words([ArmWord.ret]), flags: M.code), .init(name: name, at: at, bytes: bytes)], starts: [0x1000])
                    for row in try R.read(maker).rows { XCTAssertTrue(row.user >= at && UInt64(row.user) + 4 <= at + UInt64(count), "\(name) \(number)") }
                }
            }
        }
    }

    /// A Swift program of our own: each pointer leads to where the layout says, and none is left out.
    func testARealProgram() throws {
        let path = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("ProsperMemoryTool").path
        let file = ImageFile(try Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped))
        for part in try ImagePart.all(file) {
            let table = try ImageTable(ImageHead(file: file, part: part), from: file), sections = table.head.segments.flatMap(\.sections)
            let uses = try ImageUses(file: file, part: part, table: table, settings: .init(threads: 4))
            XCTAssertEqual(uses.gaps, .relativePointers, "its names of types are not read")
            func section(_ address: UInt64) -> ImageSection? { sections.first { $0.address <= address && address - $0.address < $0.size } }
            func check(_ name: String, _ size: Int?, _ wanted: Set<String>, line: UInt = #line) {
                guard let own = sections.first(where: { $0.name == name && $0.size > 0 }) else { return XCTFail("no \(name)", line: line) }
                var from: Int? = 0, count = 0, ends = Set<String>()
                while let at = from {
                    let page = uses.uses(in: own.address..<own.address + own.size, from: at, limit: 1_000)
                    for row in page.rows { ends.insert(section(row.target).map { $0.isCode ? "code" : $0.name } ?? "none") }
                    (count, from) = (count + page.rows.count, page.next)
                }
                XCTAssertTrue(ends.isSubset(of: wanted), "\(name): \(ends)", line: line)
                XCTAssertGreaterThan(count, 0, name, line: line)
                if let size { XCTAssertEqual(count, Int(own.size) / size, name, line: line) }
            }
            check("__swift5_types", 4, ["__constg_swiftt", "__const"])
            check("__swift5_protos", 4, ["__constg_swiftt", "__const"])
            check("__swift5_proto", 4, ["__const", "__constg_swiftt"])
            check("__swift5_builtin", 20, ["__swift5_typeref"])
            check("__swift5_fieldmd", nil, ["__swift5_typeref", "__swift5_reflstr"])
            check("__swift5_assocty", nil, ["__swift5_typeref", "__swift5_reflstr"])
            check("__swift5_capture", nil, ["__swift5_typeref"])
            check("__swift5_mpenum", nil, ["__swift5_typeref"])
            check("__objc_methlist", nil, ["__objc_selrefs", "__objc_methtype", "code"])
        }
    }
}

private final class Asked: @unchecked Sendable {
    private let lock = NSLock()
    private var number = 0
    var count: Int { lock.withLock { number } }
    func next() -> Int { lock.withLock { number += 1; return number } }
}
