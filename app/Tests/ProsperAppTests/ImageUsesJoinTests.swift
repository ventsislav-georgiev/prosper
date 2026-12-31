import Foundation
@testable import ImageUsesCore
import InstructionCore
@testable import ProcessMemoryCore
import XCTest

/// #3423: what is known of a page where ways through a function meet.
final class ImageUsesJoinTests: XCTestCase {
    private typealias A = ArmWord
    private typealias M = ImageUsesMaker
    private typealias R = ImageUsesRig

    private let page = A.adrp(8, 0x1000, 0x4000), use = A.add(0, 8, 0x10), ret = A.ret, nop = A.nop
    private func skip(_ from: UInt64, _ to: UInt64) -> UInt32 { A.cbz(1, from, to) }

    private func maker(_ words: [UInt32], _ starts: [UInt64], _ more: [M.Section] = []) -> M {
        M(sections: [.init(name: "__text", at: 0x1000, bytes: M.words(words), flags: M.code)] + more, starts: starts)
    }

    private func check(_ words: [UInt32], _ wanted: [String], _ why: String, starts: [UInt64] = [0x1000], more: [M.Section] = [], line: UInt = #line) throws {
        let found = R.lines(try R.read(maker(words, starts, more))).filter { $0.hasSuffix("data") }
        XCTAssertEqual(found, wanted.map { $0 + " data" }, why, line: line)
    }

    func testAPageStaysWhenEachWayBringsIt() throws {
        try check([page, skip(0x1004, 0x100C), nop, use], ["100c 4010"], "over a word")
        try check([page, skip(0x1004, 0x100C), ret, use], ["100c 4010"], "only by the jump")
        try check([page, skip(0x1004, 0x100C), 0xD420_0020, use], ["100c 4010"], "a trap does not go on")
        try check([page, skip(0x1004, 0x1010), A.adrp(8, 0x1008, 0x4000), nop, use], ["1010 4010"], "the same page once more")
        try check([page, skip(0x1004, 0x1014), A.b(0x1008, 0x1014), use, ret, use], ["1014 4010"], "two jumps; nobody is seen to come to what is between")
        try check([page, A.adrp(9, 0x1004, 0x5000), skip(0x1008, 0x1010), 0xAA01_03E8, A.add(0, 9, 0x20)], ["1010 5020"], "one of two registers")
        try check([page, skip(0x1004, 0x100C), nop, use, skip(0x1010, 0x1018), nop, A.ldr(1, 8, 0x20)], ["100c 4010", "1018 4020"], "one after another")
        try check([A.adrp(19, 0x1000, 0x4000), skip(0x1004, 0x100C), A.bl(0x1008, 0x1000), A.add(0, 19, 0x10)], ["100c 4010"], "a call on one way gives x19 back")
    }

    func testAPageIsForgottenWhenOneWayDoesNotBringIt() throws {
        try check([page, skip(0x1004, 0x100C), 0xAA01_03E8, use], [], "mov x8, x1 on one way")
        try check([page, skip(0x1004, 0x1010), A.adrp(8, 0x1008, 0x5000), nop, use], [], "another page on one way")
        try check([skip(0x1000, 0x1008), A.adrp(8, 0x1004, 0x4000), use], [], "no page on one way")
        try check([page, skip(0x1004, 0x1014), A.adrp(8, 0x1008, 0x5000), skip(0x100C, 0x1014), ret, use], [], "two jumps with two pages")
        try check([page, skip(0x1004, 0x1014), 0xAA01_03E8, skip(0x100C, 0x1014), ret, use], [], "the second jump brings none")
        try check([0xAA01_03E8, skip(0x1004, 0x1014), A.adrp(8, 0x1008, 0x4000), skip(0x100C, 0x1014), ret, use], [], "the first jump brings none")
        try check([page, skip(0x1004, 0x100C), A.bl(0x1008, 0x1000), use], [], "a call on one way")
        try check([page, skip(0x1004, 0x100C), 0xD43E_0000, use], [], "a program may go on behind any other brk")
        try check([page, skip(0x1004, 0x1010), A.b(0x1008, 0x1010), use, use], [], "one way comes from where nobody is seen to come")
    }

    func testAPlaceThatIsReachedUnseenForgets() throws {
        try check([page, skip(0x1004, 0x100C), nop, use, skip(0x1010, 0x100C)], [], "also from further on")
        try check([page, skip(0x1004, 0x100C), nop, use, 0xD61F_0040], [], "br x2: a table of jumps")
        try check([page, skip(0x1004, 0x100C), nop, use, 0xD71F_0843], [], "braa x2, x3")
        try check([page, skip(0x1004, 0x100C), nop, use, 0xD63F_0040], ["100c 4010"], "blr x2 comes back")
        try check([page, skip(0x1004, 0x100C), nop, use, ret, A.b(0x1014, 0x100C)], [], "from the next function", starts: [0x1000, 0x1014])
        try check([page, skip(0x1004, 0x100C), nop, use, ret, A.b(0x1014, 0x1000)], ["100c 4010"], "its start may be jumped to", starts: [0x1000, 0x1014])
        try check([A.b(0x1000, 0x1010), page, skip(0x1008, 0x1010), nop, use], [], "from the function before", starts: [0x1000, 0x1004])
        // Data in the middle: the other half may have a table of jumps.
        var cut = maker([page, skip(0x1004, 0x100C), nop, use, nop, 0xD61F_0040], [0x1000])
        cut.dataInCode = [(0x1010, 4)]
        XCTAssertEqual(R.lines(try R.read(cut)).filter { $0.hasSuffix("data") }, [])
    }

    /// Behind a call that never comes back may stand what is done when something is thrown; x19 is then as another call left it.
    func testWhereACallMayGoOnElsewhere() throws {
        let kept = A.adrp(19, 0x1000, 0x4000), last = A.add(0, 19, 0x10), call = A.bl(0x1004, 0x1000)
        let words = [kept, call, skip(0x1008, 0x1010), nop, last], found = ["1010 4010"]
        func list(_ function: UInt32, version: UInt32 = 1, to: UInt32 = 60) -> [M.Section] {
            [.init(name: "__unwind_info", at: 0x2000, bytes: M.words([version, 28, 0, 28, 0, 28, 2, 0x1000, 0, 52, 0x2000, 0, to, function, 0]))]
        }
        try check(words, found, "nothing is ever thrown")
        try check(words, [], "nobody knows", more: [.init(name: "__gcc_except_tab", at: 0x2000, bytes: [1])])
        try check(words, [], "it has such a place", more: list(0x1000))
        try check(words, found, "another function has", more: list(0x1400))
        for (version, to) in [(UInt32(2), UInt32(60)), (1, 61), (1, 0), (1, .max)] { try check(words, [], "a damaged list", more: list(0x1400, version: version, to: to)) }
        try check([kept, skip(0x1004, 0x100C), nop, last], ["100c 4010"], "no call before", more: list(0x1000))
        try check([kept, call, last], ["1008 4010"], "straight on it stays", more: list(0x1000))
        try check([kept, 0xD63F_0040, skip(0x1008, 0x1010), nop, last], [], "blr x2 is a call too", more: list(0x1000))
        try check([kept, call, A.adrp(19, 0x1008, 0x4000), skip(0x100C, 0x1014), nop, last], ["1014 4010"], "set again behind it", more: list(0x1000))
    }

    /// Room for 64 places ahead; it is given back.
    func testMorePlacesAheadThanThereIsRoomFor() throws {
        let most = UInt64(ImageUsesArm.states), size = (2 * (most + 1) + 2) * 4
        func block(_ at: UInt64) -> [UInt32] {
            let first = at + (most + 2) * 4
            return [A.adrp(8, at, 0x4000)] + (0...most).map { skip(at + 4 + $0 * 4, first + $0 * 4) } + (0...most).map { A.add(0, 8, $0) } + [ret]
        }
        let all = (0...most).map { most + 2 + $0 }
        let wanted = [UInt64(0x1000), 0x1000 + size].flatMap { at in all.dropLast().enumerated().map { "\(String(at + $1 * 4, radix: 16)) \(String(0x4000 + $0, radix: 16))" } }
        try check(block(0x1000) + block(0x1000 + size), wanted, "all but the last one")
    }

    // MARK: Against another way to find it

    /// The one page that each way to `use` brings in its register, looked for backwards; nil when there is none.
    private func page(_ list: [Instruction], _ from: [UInt64: [Int]], _ use: Int) -> UInt64? {
        func word(_ one: Instruction) -> UInt32 { one.bytes.reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) } }
        let base = word(list[use]) >> 5 & 31, names = ["x\(base)", "w\(base)"]
        var seen = Set<Int>(), next = [use], page: UInt64?
        while let at = next.popLast() {
            var before = from[list[at].address] ?? []
            if at > 0, list[at - 1].kind != .jump, list[at - 1].kind != .return, word(list[at - 1]) != 0xD420_0020 { before.append(at - 1) }
            guard at > 0, !before.isEmpty else { return nil }
            for one in before where seen.insert(one).inserted {
                if list[one].mnemonic == "adrp", list[one].registersWritten.contains(names[0]) {
                    guard page == nil || page == list[one].dataAddress else { return nil }
                    page = list[one].dataAddress
                } else {
                    guard !list[one].registersWritten.contains(where: names.contains), list[one].kind != .call || (19...28).contains(base) else { return nil }
                    next.append(one)
                }
            }
        }
        return page
    }

    private func jumps(_ list: [Instruction]) -> [UInt64: [Int]] {
        var from: [UInt64: [Int]] = [:]
        for (index, one) in list.enumerated() where one.kind == .jump || one.kind == .conditionalJump {
            if let target = one.target { from[target, default: []].append(index) }
        }
        return from
    }

    private func read(_ words: [UInt32], at address: UInt64, isPart: Bool = false, hasLandings: Bool = false) -> [(user: UInt64, target: UInt64)] {
        var marks = [UInt8](repeating: 0, count: words.count), pages = [UInt64](repeating: .max, count: ImageUsesArm.room), found: [(user: UInt64, target: UInt64)] = []
        words.withUnsafeBufferPointer { words in
            marks.withUnsafeMutableBufferPointer { marks in
                pages.withUnsafeMutableBufferPointer { pages in
                    guard let first = words.baseAddress, let marks = marks.baseAddress, let pages = pages.baseAddress else { return }
                    ImageUsesArm.mark(first, count: words.count, function: 0..<words.count, marks: marks)
                    ImageUsesArm.read(first, count: words.count, at: address, isPart: isPart, hasLandings: hasLandings, marks: marks, pages: pages) {
                        if $2 == .data { found.append(($0, $1)) }
                    }
                }
            }
        }
        return found
    }

    /// Made-up functions: without a jump back exactly what the other way finds, with some never more.
    func testAgainstEachWayLookedForBackwards() throws {
        var random = PointerMapSeed(state: 3_423), all = 0, joined = 0
        for number in 0..<600 {
            let start: UInt64 = 0x1000, count: UInt64 = 40, isForward = number % 3 != 0
            let words = (0..<count).map { index -> UInt32 in
                let at = start + index * 4, registers: [UInt32] = [8, 9, 19], register: UInt32 = registers.randomElement(using: &random) ?? 8
                let to = start + UInt64.random(in: (isForward ? index + 1 : 0)...count, using: &random) * 4
                switch Int.random(in: 0..<20, using: &random) {
                case 0..<4: return A.adrp(register, at, [UInt64(0x4000), 0x4000, 0x5000].randomElement(using: &random) ?? 0x4000)
                case 4..<9: return A.add(0, register, 0x10)
                case 9..<11: return A.ldr(1, register, 0x20)
                case 11..<15: return A.cbz(1, at, to)
                case 15: return A.b(at, to)
                case 16: return 0xAA01_03E0 | register
                case 17: return A.bl(at, start)
                case 18: return number % 2 == 0 ? 0xD420_0020 : A.ret
                default: return A.nop
                }
            }
            let list = try InstructionReader.read(M.words(words), at: start, as: .arm64e), from = jumps(list)
            XCTAssertEqual(list.count, words.count)
            var wanted: [String] = []
            for (index, word) in words.enumerated() where word & 0xFFC0_0000 == 0x9100_0000 || word & 0xFFC0_0000 == 0xF940_0000 {
                if let page = page(list, from, index) { wanted.append("\(index) \(page + (word >> 30 == 3 ? 0x20 : 0x10))") }
            }
            let found = read(words, at: start).map { "\(($0.user - start) / 4) \($0.target)" }
            if isForward { XCTAssertEqual(found, wanted, "\(number)") } else { XCTAssertEqual(Set(found).subtracting(wanted), [], "\(number)") }
            let straight = Set(read(words, at: start, isPart: true).map { "\(($0.user - start) / 4) \($0.target)" })
            XCTAssertTrue(straight.isSubset(of: found), "\(number)")
            (all, joined) = (all + found.count, joined + found.count - straight.count)
        }
        XCTAssertGreaterThan(joined, 200)
        XCTAssertGreaterThan(all, joined)
    }

    /// Each reference that only the joining finds in a big library of Xcode, against the instruction reader's list.
    func testNewOnesInABigLibrary() throws {
        guard ProcessInfo.processInfo.environment["PROSPER_HEAVY_TESTS"] == "1" else { throw XCTSkip("heavy only") }
        let chosen = ProcessInfo.processInfo.environment["DEVELOPER_DIR"] ?? "/Applications/Xcode.app/Contents/Developer"
        let url = URL(fileURLWithPath: chosen).deletingLastPathComponent().appendingPathComponent("SharedFrameworks/LLDB.framework/Versions/A/LLDB")
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("no such library: it comes with Xcode") }
        let file = ImageFile(try Data(contentsOf: url, options: .alwaysMapped))
        let part = try XCTUnwrap(ImagePart.all(file).first { $0.processor != .x86_64 }), table = try ImageTable(ImageHead(file: file, part: part), from: file)
        let source = ImageUsesBytes(source: file, head: table.head, part: part), landings = Set(try XCTUnwrap(source.landings()))
        let text = try XCTUnwrap(ImageUsesLayout(table.head).rooms.first { $0.use == .code })
        let starts = table.starts.filter { $0 >= text.start && $0 < text.end } + [text.end]
        var new = 0, straight = 0, checked = 0, wrong: [String] = []
        for (start, end) in zip(starts, starts.dropFirst()) where end - start <= InstructionReader.mostBytes {
            let bytes = try source.at(start, Int(end - start)).bytes, words = stride(from: 0, to: bytes.count - 3, by: 4).compactMap { bytes.number32($0) }
            let found = read(words, at: start, hasLandings: landings.contains(start)), before = Set(read(words, at: start, isPart: true).map(\.user))
            straight += before.count
            guard found.count > before.count else { continue }
            new += found.count - before.count
            guard checked < 2_000 else { continue }
            let list = try InstructionReader.read(bytes, at: start, as: .arm64e), from = jumps(list)
            for one in found where !before.contains(one.user) {
                checked += 1
                let index = Int(one.user - start) / 4, word = words[index]
                let distance = list[index].memory.map { UInt64(bitPattern: $0.distance) } ?? UInt64(word >> 10 & 0xFFF)
                if page(list, from, index).map({ $0 + distance }) != one.target { wrong.append("\(R.hex(one.user, 0)) \(list[index].mnemonic) \(list[index].operands)") }
            }
        }
        print("MEASURED \(starts.count - 1) functions, \(landings.count) with landings, \(straight) data references before, \(new) new, \(checked) of them checked")
        XCTAssertGreaterThan(checked, 200)
        XCTAssertEqual(wrong.prefix(20), [])
    }
}
