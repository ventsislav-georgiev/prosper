import AppKit
import ProsperClipboard
import ProsperCore
import SwiftUI
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp

/// #3505: a head made byte by byte.
struct HeadMaker: Sendable {
    static let base: UInt64 = 0x1_0000_0000
    var kind: UInt32 = 6, flags: UInt32 = 0x85, commands: [[UInt8]] = [], count: UInt32?

    static func bytes<T: FixedWidthInteger>(_ value: T) -> [UInt8] { withUnsafeBytes(of: value.littleEndian) { Array($0) } }
    static func words(_ words: [UInt32]) -> [UInt8] { words.flatMap { bytes($0) } }
    static func command(_ number: UInt32, _ rest: [UInt8], size: UInt32? = nil) -> [UInt8] {
        let room = rest + [UInt8](repeating: 0, count: (8 - (rest.count + 8) % 8) % 8)
        return words([number, size ?? UInt32(room.count + 8)]) + room
    }
    /// `place`: where the name is said to stand.
    static func library(_ number: UInt32, _ name: String, place: UInt32 = 24, mark: UInt32 = 2, wanted: UInt32 = 0x0102_0304, lowest: UInt32 = 0x1_0000, more: [UInt32] = [], ends: Bool = true) -> [UInt8] {
        let text = Array(name.utf8), filled = ends ? text + [0] : text + [UInt8](repeating: 120, count: (8 - (text.count + 24 + more.count * 4) % 8) % 8)
        return command(number, words([place, mark, wanted, lowest] + more) + filled)
    }
    static func path(_ name: String) -> [UInt8] { command(0x8000_001C, words([12]) + Array(name.utf8) + [0]) }
    static func build(_ id: UInt8) -> [UInt8] { command(0x1B, [UInt8](repeating: id, count: 16)) }
    typealias Section = (name: String, at: UInt64, size: UInt64, flags: UInt32)
    static func segment(_ name: String, _ at: UInt64, _ size: UInt64, from: UInt64, long: UInt64, most: UInt32, now: UInt32, _ sections: [Section] = []) -> [UInt8] {
        func field(_ text: String) -> [UInt8] { Array((Array(text.utf8) + [UInt8](repeating: 0, count: 16)).prefix(16)) }
        var all = field(name) + [at, size, from, long].flatMap { bytes($0) } + words([most, now, UInt32(sections.count), 0])
        for one in sections { all += field(one.name) + field(name) + bytes(one.at) + bytes(one.size) + words([UInt32(from + one.at - at), 0, 0, 0, one.flags, 0, 0, 0]) }
        return command(0x19, all)
    }
    static let text = segment("__TEXT", base, 0x8000, from: 0, long: 0x8000, most: 5, now: 5, [
        ("__text", base + 0x4000, 0x200, 0x8000_0400), ("__stubs", base + 0x4200, 0x24, 0x8000_0408), ("__cstring", base + 0x5000, 0x1234, 2), ("__odd", base + 0x7000, 0x10, 0)])
    static let data = segment("__DATA", base + 0x8000, 0x4000, from: 0x8000, long: 0x1000, most: 7, now: 3, [
        ("__got", base + 0x8000, 0x40, 6), ("__bss", base + 0x9000, 0x2000, 1)])

    /// One of each kind.
    static func usual(_ id: UInt8 = 1, _ more: [[UInt8]] = []) -> HeadMaker {
        HeadMaker(commands: [
            segment("__PAGEZERO", 0, base, from: 0, long: 0, most: 0, now: 0), text, data, build(id),
            command(0x32, words([1, 0x000E_0201, 0, 0])), command(0x32, words([6, 0x0011_0200, 0, 0])), library(0xD, "/opt/lib/libown.dylib"),
            library(0xC, "/usr/lib/libneeded.dylib"), library(0x8000_0018, "/usr/lib/liboptional.dylib"), library(0x8000_001F, "@rpath/libpassed.dylib"),
            library(0x8000_0023, "libmutual.dylib"), library(0x20, "liblate.dylib"), path("@loader_path/Frameworks"),
        ] + more)
    }

    func build() -> [UInt8] {
        let all = commands.flatMap { $0 }
        return Self.words([0xFEED_FACF, 0x0100_000C, 0, kind, count ?? UInt32(commands.count), UInt32(all.count), flags, 0]) + all
    }
    func file() throws -> ImageHead { try ImageHead(file: ImageFile(Data(build())), part: ImagePart(offset: 0, size: .max, processor: .arm64)) }
    func memory(_ slide: UInt64) throws -> ImageHead { try ImageHead(memory: ImageMemory(FakeTarget([(Self.base &+ slide, build())])), at: Self.base &+ slide) }
}

final class ImageLibrariesTests: XCTestCase {
    private typealias M = HeadMaker
    private func damage(_ more: [[UInt8]]) throws -> (head: ImageHead, reasons: [ImageDamage]) {
        let head = try M.usual(1, more).file()
        XCTAssertEqual(head.segments.count, 3, "the others are not touched by it")
        return (head, head.damage)
    }

    func testEachKindOfLibraryIsRead() throws {
        for head in [try M.usual().file(), try M.usual().memory(0x5000_0000)] {
            XCTAssertEqual(head.libraries.map(\.name), ["/usr/lib/libneeded.dylib", "/usr/lib/liboptional.dylib", "@rpath/libpassed.dylib", "libmutual.dylib", "liblate.dylib"])
            XCTAssertEqual(head.libraries.map(\.way), [[], .optional, .passedOn, .mutual, .late])
            XCTAssertEqual(head.libraries.first?.wanted.description, "258.3.4")
            XCTAssertEqual(head.libraries.first?.lowest.description, "1.0")
            XCTAssertEqual(head.searchPaths, ["@loader_path/Frameworks"])
            XCTAssertEqual(head.ownName?.name, "/opt/lib/libown.dylib")
            XCTAssertEqual(head.damage, [])
        }
        // The newer form says several at once.
        let (new, reasons) = try damage([M.library(0x8000_0018, "libnew.dylib", place: 28, mark: 0x1A74_1800, more: [0xA])])
        XCTAssertEqual(new.libraries.last, ImageLibrary(name: "libnew.dylib", wanted: ImageVersion(0x0102_0304), lowest: ImageVersion(0x1_0000), way: [.optional, .passedOn, .late]))
        XCTAssertEqual(reasons, [])
        XCTAssertNotEqual(try M.usual().file(), new, "without a build id the libraries tell two files apart")
    }

    func testANameOutsideOfItsCommandIsNotRead() throws {
        // The next command follows directly: its bytes would be read.
        for place: UInt32 in [0, 8, 23, 40, 48, .max] {
            let (head, reasons) = try damage([M.library(0xC, "libbad.dylib", place: place), M.library(0xC, "libnext.dylib")])
            XCTAssertEqual(head.libraries.suffix(2).map(\.name), ["", "libnext.dylib"], "\(place)")
            XCTAssertEqual(reasons, [ImageDamage(.libraries, .outside)])
        }
    }

    func testANameWithoutAnEndStopsWithItsCommand() throws {
        let (head, reasons) = try damage([M.library(0xC, "libopen1", ends: false), M.library(0xC, "libnext.dylib")])
        XCTAssertEqual(head.libraries.suffix(2).map(\.name), ["libopen1", "libnext.dylib"])
        XCTAssertEqual(reasons, [ImageDamage(.libraries, .cutOff)])
        let (long, limits) = try damage([M.library(0xC, String(repeating: "a", count: 5_000))])
        XCTAssertEqual(long.libraries.last?.name.utf8.count, 1_024)
        XCTAssertEqual(limits, [ImageDamage(.libraries, .overLimit)])
        XCTAssertEqual(try damage([M.library(0xC, String(repeating: "a", count: 1_024))]).reasons, [], "as long as it may be")
        XCTAssertEqual(try damage([M.command(0xC, M.words([24, 0]))]).reasons, [ImageDamage(.libraries, .contradiction)], "too short for its numbers")
    }

    func testThereIsALimitOfLibraries() throws {
        let some = [[UInt8]](repeating: M.library(0xC, "a"), count: 4_089), full = try damage(some + [M.path("b")])
        XCTAssertEqual(full.head.libraries.count + full.head.searchPaths.count, 4_096)
        XCTAssertEqual(full.reasons, [])
        let over = try damage(some + [M.path("b"), M.library(0xC, "c"), M.path("d")])
        XCTAssertEqual(over.head.libraries.count + over.head.searchPaths.count, 4_096)
        XCTAssertEqual(over.reasons, [ImageDamage(.libraries, .overLimit)])
    }

    func testADamagedListKeepsWhatStoodBefore() throws {
        let (empty, reasons) = try damage([M.command(0x99, [], size: 0), M.library(0xC, "libbehind.dylib")])
        XCTAssertEqual(empty.libraries.count, 5)
        XCTAssertEqual(reasons, [ImageDamage(.commands, .contradiction)])
        let (long, cut) = try damage([M.command(0xC, M.words([24, 0, 0, 0, 0, 0]), size: 4_000)])
        XCTAssertEqual(long.libraries.count, 5)
        XCTAssertEqual(cut, [ImageDamage(.commands, .cutOff)])
    }
}

/// #3505: the page "Head", over made-up programs, in a window that is never on screen.
@MainActor
final class ProcessLabHeadTests: XCTestCase {
    private typealias M = HeadMaker

    private final class Program: ProgramModuleSource, ImageSource, @unchecked Sendable {
        let paths: [String]
        private let memory: FakeTarget, lock = NSLock()
        private var blocks: [@Sendable () -> Void] = [], count = 0
        init(_ files: [(path: String, maker: HeadMaker)]) {
            paths = files.map(\.path)
            memory = FakeTarget(files.enumerated().map { place, one in
                let file = one.maker.build()
                return (Program.start(place), file + [UInt8](repeating: 0, count: max(0, 0x8000 - file.count)))
            })
        }
        static func slide(_ place: Int) -> UInt64 { UInt64(place + 1) << 32 }
        static func start(_ place: Int) -> UInt64 { M.base + slide(place) }
        var reads: Int { lock.withLock { count } }
        func stamp() throws(ReadFault) -> UInt64 { 1 }
        func modules() throws(ReadFault) -> [ProgramModuleFound]? { paths.enumerated().map { ProgramModuleFound(path: $1, header: Program.start($0), isMain: $0 == 0) } }
        func sharedCache() -> ProgramSharedCache? { nil }
        func read(_ offset: UInt64, into buffer: UnsafeMutableRawBufferPointer) throws(ReadFault) -> Int {
            lock.withLock { count += 1 }
            return try memory.read(offset, into: buffer)
        }
        func add(_ block: @escaping @Sendable () -> Void) { lock.withLock { blocks.append(block) } }
        func all() { for _ in 0..<200 { guard let block = lock.withLock({ blocks.isEmpty ? nil : blocks.removeFirst() }) else { return }; block() } }
    }
    private final class Hands {
        var isHeld = false, blocks: [@Sendable () -> Void] = [], bytes: [UInt64] = [], code: [UInt64] = []
        func step() { if !blocks.isEmpty { blocks.removeFirst()() } }
    }
    private final class Box: @unchecked Sendable { @MainActor weak var files: ProcessLabFiles? }
    private struct Stage {
        let rig: LabSessionRig, program: Program, names: ProgramNames, files: ProcessLabFiles, held: ProcessLabFilesWindow, window: NSWindow, hands: Hands
        @MainActor var head: ProcessLabHeadList { files.head }
        @MainActor var list: PlainList { files.head.list }
    }
    private static let one = "/opt/lib/libone.dylib", two = "/opt/lib/libtwo.dylib"

    private func stage(_ files: [(path: String, maker: HeadMaker)]? = nil, size: NSSize? = nil, page: ProcessLabFiles.Page = .head) async throws -> Stage {
        _ = ThemeStore.shared
        let rig = LabSessionRig(), hands = Hands(), box = Box()
        let program = Program(files ?? [(Self.one, .usual(1)), (Self.two, .usual(2, [M.library(0xC, "libsecond.dylib")]))])
        let names = ProgramNames(modules: program, memory: program, run: { program.add($0) }, onChange: { DispatchQueue.main.async { MainActor.assumeIsolated { box.files?.comeSoon() } } })
        await rig.open()
        let files = ProcessLabFiles(session: rig.session, clock: ProcessLabClock(every: { LabSessionRig.Beat($0, true, $1) }, once: { LabSessionRig.Beat($0, false, $1) }),
                                    now: { 100 }, run: { hands.isHeld ? hands.blocks.append($0) : $0() }, names: { _ in names })
        box.files = files
        files.onShowBytes = { hands.bytes.append($0) }
        files.onShowCode = { hands.code.append($0) }
        let held = ProcessLabFilesWindow(files)
        (held.present, held.rememberFrame, held.isCovered) = ({ _ in }, { _ in }, { _ in false })
        held.show()
        let window = try XCTUnwrap(held.window)
        window.setContentSize(size ?? ProcessLabFilesView.usualSize(scale: ThemeRuntime.scale))
        addTeardownBlock { @MainActor in held.close() }
        let s = Stage(rig: rig, program: program, names: names, files: files, held: held, window: window, hands: hands)
        for _ in 0..<3 { program.all(); await draw(s) }
        files.page = page
        await draw(s)
        return s
    }
    private func draw(_ s: Stage) async {
        for _ in 0..<4 {
            s.window.contentView?.layoutSubtreeIfNeeded()
            await s.rig.settle()
        }
    }
    /// At once: nothing that waits for the main thread runs before it comes back.
    private func choose(_ s: Stage, _ path: String) throws {
        let module = try XCTUnwrap(s.names.modules?.all.first { $0.path == path })
        s.files.list.selection = [ProcessLabFiles.key(module.id)]
        XCTAssertEqual(s.files.chosen?.path, path)
    }
    private static func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }
    private func controller(_ s: Stage) throws -> PlainListController {
        try XCTUnwrap(Self.views(PlainListTable.self, in: s.window.contentView).first { $0.accessibilityLabel() == "Head" }?.delegate as? PlainListController)
    }
    private func names(_ s: Stage) -> [String] { s.list.visible.compactMap { $0.cell(0)?.text } }
    private func place(_ s: Stage, _ name: String) throws -> Int { try XCTUnwrap(names(s).firstIndex(of: name), name) }
    private func cells(_ s: Stage, _ name: String) throws -> [String] { try XCTUnwrap(s.list.visible.first { $0.cell(0)?.text == name }, name).cells.map(\.text) }
    private func item(_ s: Stage, _ name: String, _ title: String) throws -> ProcessMenuItem {
        try XCTUnwrap(try controller(s).menu(row: try place(s, name), column: 0).items.first { $0.title == title } as? ProcessMenuItem, title)
    }
    private func end(_ s: Stage) async {
        await s.rig.say(.over(MemoryOver(.ended, "The program has ended.")))
        await draw(s)
    }

    // MARK: what it says

    func testThePartsAndTheLibrariesOfAFile() async throws {
        let s = try await stage()
        XCTAssertEqual(names(s), ["__PAGEZERO", "__TEXT", "__text", "__stubs", "__cstring", "__odd", "__DATA", "__got", "__bss", "Libraries (5)", "/usr/lib/libneeded.dylib",
                                  "/usr/lib/liboptional.dylib", "@rpath/libpassed.dylib", "libmutual.dylib", "liblate.dylib", "Search Paths (1)", "@loader_path/Frameworks"])
        // macOS writes "32 KB" or "32 kB", by its version.
        func size(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .memory).locale(Locale(identifier: "en_US"))) }
        XCTAssertEqual(try cells(s, "__TEXT"), ["__TEXT", "0x200000000", size(0x8000), "0x0, \(size(0x8000))", "r-x", ""])
        XCTAssertEqual(try cells(s, "__text"), ["__text", "0x200004000", "512 bytes", "0x4000, 512 bytes", "r-x", "Code"])
        XCTAssertEqual(try cells(s, "__DATA"), ["__DATA", "0x200008000", size(0x4000), "0x8000, \(size(0x1000))", "rw-, up to rwx", ""])
        XCTAssertEqual(try cells(s, "__bss").dropFirst(3), ["\u{2013}", "rw-, up to rwx", "Zeroes"])
        XCTAssertEqual(try cells(s, "__PAGEZERO").prefix(2), ["__PAGEZERO", "0x0"], "it is not moved")
        XCTAssertEqual(["__stubs", "__cstring", "__odd", "__got"].map { try? cells(s, $0).last }, ["Code: jumps to imports", "Texts", "", "Pointers to imports"])
        XCTAssertEqual(try cells(s, "/usr/lib/libneeded.dylib").last, "Version 258.3.4, lowest 1.0")
        XCTAssertEqual(try cells(s, "/usr/lib/liboptional.dylib").last, "Version 258.3.4, lowest 1.0, optional")
        XCTAssertEqual(try cells(s, "@rpath/libpassed.dylib").last, "Version 258.3.4, lowest 1.0, passed on to others")
        XCTAssertEqual(try cells(s, "liblate.dylib").last, "Version 258.3.4, lowest 1.0, loaded late")
        XCTAssertEqual(s.list.visible.first { $0.cell(0)?.text == "__text" }?.cell(1)?.hint, "The file wants it at 0x100004000.")
        XCTAssertEqual(s.list.visible.first { $0.cell(0)?.text == "__text" }?.spoken, "__text, section, at 0x200004000, 512 bytes, readable and executable, Code")
        XCTAssertEqual(s.list.visible.first { $0.cell(0)?.text == "liblate.dylib" }?.spoken, "liblate.dylib, library, Version 258.3.4, lowest 1.0, loaded late")
        let head = try XCTUnwrap(s.head.module?.head)
        XCTAssertEqual(ProcessLabHeadRows.facts(head), ["Library for arm64, macOS 14.2.1 or later, Mac Catalyst 17.2 or later.",
                                                        "Build ID 01010101-0101-0101-0101-010101010101. Moved up by 0x100000000.", "Asks for its libraries by name."])
        XCTAssertEqual(ProcessLabHeadRows.ownName(head), "Calls itself /opt/lib/libown.dylib, version 258.3.4.")
        XCTAssertTrue(ProcessLabHeadRows.damage(head) == nil)
        XCTAssertEqual(s.head.countWords, "3 segments, 5 libraries")
        XCTAssertEqual("\(try XCTUnwrap(s.head.found))", "ProcessLabHeadRows", "nothing of it can be written out")
    }

    func testWhatTheFlagsMean() throws {
        func facts(_ flags: UInt32, _ slide: UInt64 = 0) throws -> [String] {
            var maker = M.usual()
            maker.flags = flags
            return ProcessLabHeadRows.facts(try maker.memory(slide))
        }
        XCTAssertEqual(try facts(0).count, 2)
        XCTAssertEqual(try facts(0x120_0080).last, "May lie anywhere. Asks for its libraries by name. Stack and heap cannot run code.")
        XCTAssertEqual(try facts(0x122_0000).last, "May lie anywhere.")
        XCTAssertEqual(try facts(0x8000_0000).last, "In the system\u{2019}s shared cache.")
        XCTAssertTrue(try facts(0)[1].hasSuffix(" Not moved."))
        XCTAssertTrue(try facts(0, 0 &- 0x4000)[1].hasSuffix(" Moved down by 0x4000."))
    }

    func testAFileOfTheSharedCacheAndAnEncryptedOne() async throws {
        var cached = M.usual(1), locked = M.usual(2)
        cached.flags |= 0x8000_0000
        locked.commands.append(M.command(0x2C, M.words([0x4000, 0x1000, 1, 0])))
        let s = try await stage([(Self.one, cached), (Self.two, locked)])
        XCTAssertEqual(s.list.visible.first { $0.cell(0)?.text == "__text" }?.cell(3)?.hint, "512 bytes from 0x4000 on, in one of the files of the system\u{2019}s shared cache")
        XCTAssertEqual(try cells(s, "__TEXT").last, "")
        try choose(s, Self.two)
        await draw(s)
        XCTAssertEqual(try cells(s, "__TEXT").last, "Encrypted in the file")
        XCTAssertEqual(try cells(s, "__DATA").last, "")
        XCTAssertEqual(s.head.module?.head?.segments.contains(where: \.isEncrypted), false, "in the program it is plain")
    }

    func testDamageIsSaidAndWhatWasReadStays() async throws {
        let s = try await stage([(Self.one, .usual(1, [M.library(0xC, "libbad.dylib", place: 4_000), M.command(0x99, [], size: 0)]))])
        let head = try XCTUnwrap(s.head.module?.head)
        XCTAssertEqual(ProcessLabHeadRows.damage(head), "Part of the head could not be read: The list of its libraries points outside of the file. The list of its parts contradicts itself.")
        XCTAssertEqual(try cells(s, "Without a name").last, "Version 258.3.4, lowest 1.0")
        XCTAssertTrue(names(s).contains("__TEXT"))
    }

    func testNamesOfAStrangerAreCleanedAndOnOneLine() async throws {
        let bad = "lib\u{202E}\u{7}\n\tturned\u{301}\u{301}.dylib", long = String(repeating: "\u{202E}x", count: 400)
        let s = try await stage([(Self.one, .usual(1, [M.library(0xC, bad), M.library(0xC, long), M.path(bad), M.library(0xC, String(repeating: "y", count: 1_020)),
                                                       M.segment("__\u{202E}\n", M.base + 0x1_0000, 0x1000, from: 0, long: 0, most: 1, now: 1)]))])
        let texts = s.list.visible.flatMap { row in row.cells.flatMap { [$0.text, $0.hint ?? ""] } + [row.spoken] }
        for text in texts {
            XCTAssertFalse(text.unicodeScalars.contains { $0.value == 0x202E || $0.value < 0x20 }, String(text.prefix(80)))
            XCTAssertLessThan(text.unicodeScalars.count, 1_200)
        }
        for cell in s.list.visible.compactMap({ $0.cell(0) }) { XCTAssertLessThanOrEqual(cell.hint?.unicodeScalars.count ?? 0, 1_024) }
        XCTAssertTrue(texts.contains("lib\\u{202E}\\u{7}\\u{A}\\u{9}turned\u{301}\u{301}.dylib"))
        XCTAssertTrue(texts.contains("__\\u{202E}\\u{A}"))
        XCTAssertEqual(s.list.columns.first?.isCutInMiddle, true)
    }

    // MARK: when it is made

    func testNothingIsReadForItAndItIsMadeOnlyWhileItIsShown() async throws {
        let s = try await stage(page: .names), reads = s.program.reads
        XCTAssertGreaterThan(reads, 0)
        XCTAssertTrue(s.head.found == nil)
        s.files.page = .head
        await draw(s)
        XCTAssertTrue(s.head.found != nil)
        XCTAssertEqual(s.program.reads, reads, "the list of the files has read it")
        s.files.page = .names
        try choose(s, Self.two)
        await draw(s)
        XCTAssertTrue(s.head.found == nil)
    }

    func testALateAnswerOfTheFileBeforeCountsForNothing() async throws {
        let s = try await stage(page: .names)
        s.hands.isHeld = true
        s.hands.blocks = []
        s.files.page = .head
        XCTAssertEqual(s.hands.blocks.count, 1)
        s.hands.step()                          // it is done, and waits for the main thread
        try choose(s, Self.two)
        XCTAssertTrue(s.head.isAsking)
        await draw(s)
        XCTAssertTrue(s.head.found == nil, "the head of the file before")
        XCTAssertEqual(s.list.visible.count, 0)
        XCTAssertEqual(s.head.instead, "Reading\u{2026}")
        while !s.hands.blocks.isEmpty { s.hands.step() }
        await draw(s)
        XCTAssertTrue(names(s).contains("libsecond.dylib"))
        XCTAssertFalse(s.head.isAsking)
    }

    func testClosingTheWindowDropsIt() async throws {
        let s = try await stage(page: .names)
        s.hands.isHeld = true
        s.hands.blocks = []
        s.files.page = .head
        s.hands.step()
        s.held.close()
        await s.rig.settle()
        XCTAssertTrue(s.head.found == nil && s.head.module == nil)
        XCTAssertFalse(s.head.isAsking)
        XCTAssertEqual(s.list.rows.count, 0)
    }

    func testTheProgramGoesBeforeAndAfter() async throws {
        let s = try await stage(page: .names)
        s.hands.isHeld = true
        s.hands.blocks = []
        s.files.page = .head
        await end(s)
        while !s.hands.blocks.isEmpty { s.hands.step() }
        await draw(s)
        XCTAssertTrue(names(s).contains("__TEXT"), "its head was read before")
        XCTAssertFalse(try item(s, "__text", "Show Bytes").isEnabled)
        let after = try await stage()
        let count = names(after).count
        await end(after)
        XCTAssertEqual(names(after).count, count)
        XCTAssertFalse(try item(after, "__text", "Show Bytes").isEnabled)
        XCTAssertFalse(try item(after, "__text", ProcessLabCodeWindow.showTitle).isEnabled)
        XCTAssertTrue(try item(after, "__text", "Copy").isEnabled)
    }

    // MARK: what a person does

    func testTheFilterKeepsTheSegmentOfASection() async throws {
        let s = try await stage()
        s.list.setOpen("s1", false)
        XCTAssertFalse(names(s).contains("__text"))
        s.head.typed = "CSTR"
        await draw(s)
        XCTAssertEqual(names(s), ["__TEXT", "__cstring"])
        s.head.typed = "usr lib"
        await draw(s)
        XCTAssertEqual(names(s), ["Libraries (2 of 5)", "/usr/lib/libneeded.dylib", "/usr/lib/liboptional.dylib"])
        s.head.typed = "__data"
        await draw(s)
        XCTAssertEqual(names(s), ["__DATA", "__got", "__bss"])
        s.head.typed = "nothing has this"
        await draw(s)
        XCTAssertEqual(s.head.instead, "No part fits this filter.")
        s.head.typed = ""
        await draw(s)
        XCTAssertEqual(names(s).count, 13, "the closed segment is closed again")
        s.head.typed = "late"
        try choose(s, Self.two)
        await draw(s)
        XCTAssertEqual(s.head.typed, "")
        XCTAssertEqual(names(s).count, 18)
    }

    func testTheMenuAndADoubleClick() async throws {
        let s = try await stage(), start = Program.start(0), code = ProcessLabCodeWindow.showTitle
        for (name, bytes, runs) in [("__PAGEZERO", false, false), ("__TEXT", true, true), ("__text", true, true), ("__stubs", true, true), ("__cstring", true, false), ("__DATA", true, false),
                                    ("Libraries (5)", false, false), ("liblate.dylib", false, false)] {
            XCTAssertEqual(try item(s, name, "Show Bytes").isEnabled, bytes, name)
            XCTAssertEqual(try item(s, name, code).isEnabled, runs, name)
            XCTAssertEqual(try item(s, name, "Copy Address").isEnabled, bytes, name)
        }
        try item(s, "__cstring", "Show Bytes").press()
        try item(s, "__TEXT", code).press()
        XCTAssertEqual(s.hands.bytes, [start + 0x5000])
        XCTAssertEqual(s.hands.code, [start + 0x4000], "where its code begins")
        // Return and a double click are one way.
        let table = try controller(s).table
        XCTAssertEqual(table.onOpen?(try place(s, "__DATA")), true)
        XCTAssertEqual(table.onOpen?(try place(s, "liblate.dylib")), true)
        XCTAssertEqual(s.hands.bytes, [start + 0x5000, start + 0x8000])
        s.files.onShowCode = nil
        s.files.onShowBytes = nil
        await draw(s)
        XCTAssertFalse(try item(s, "__text", "Show Bytes").isEnabled)
        XCTAssertFalse(try item(s, "__text", code).isEnabled)
    }

    func testCopyTakesTheColumnsAsTheyAreShown() async throws {
        let s = try await stage(), table = try controller(s).table
        addTeardownBlock { @MainActor in _ = Pasteboard.general.clearContents() }
        func copied() -> String? { Pasteboard.general.string(forType: .string) }
        table.selectRowIndexes([try place(s, "__text"), try place(s, "Libraries (5)"), try place(s, "liblate.dylib")], byExtendingSelection: false)
        Pasteboard.general.clearContents()
        table.onCopy?()
        XCTAssertEqual(copied(), "__text\t0x200004000\t512 bytes\t0x4000, 512 bytes\tr-x\tCode\nliblate.dylib\t\t\t\t\tVersion 258.3.4, lowest 1.0, loaded late")
        XCTAssertTrue(Pasteboard.general.types?.contains(NSPasteboard.PasteboardType(ClipboardCapture.concealedMarker)) == true)
        table.selectRowIndexes([], byExtendingSelection: false)
        try item(s, "__got", "Copy Address").press()
        XCTAssertEqual(copied(), "0x200008000")
    }

    func testThePageStaysAndCommandFGoesToItsFilter() async throws {
        let s = try await stage()
        try choose(s, Self.two)
        await draw(s)
        XCTAssertEqual(s.files.page, .head)
        let press = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil, characters: "f",
                                                   charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3))
        func focused() -> String? { ((s.window.firstResponder as? NSTextView)?.delegate as? NSTextField)?.accessibilityLabel() }
        for (label, voice) in [("Head", ProcessLabFilesView.headVoice), ("Loaded files", ProcessLabFilesView.filesVoice)] {
            s.window.makeFirstResponder(try XCTUnwrap(Self.views(PlainListTable.self, in: s.window.contentView).first { $0.accessibilityLabel() == label }))
            XCTAssertTrue(s.window.performKeyEquivalent(with: press))
            XCTAssertEqual(focused(), voice)
        }
    }

    // MARK: how it looks

    func testNothingIsCutInTheSmallestWindow() async throws {
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for size in [0.85, 1, 1.15] {
            ThemeRuntime.scale = size
            let s = try await stage([(Self.one, .usual(1, [M.library(0xC, "libbad.dylib", place: 4_000)]))], size: ProcessLabFilesView.smallestSize(scale: size))
            let page = try XCTUnwrap(s.window.contentView), table = try controller(s).table, scroll = try XCTUnwrap(table.enclosingScrollView)
            let frame = scroll.convert(scroll.bounds, to: page)
            XCTAssertGreaterThan(frame.height, 70 * size)
            XCTAssertTrue(page.bounds.insetBy(dx: -0.5, dy: -0.5).contains(frame), "\(frame)")
            for column in s.list.columns.dropFirst() {
                let room = column.width * size - 14 * size, font = PlainListLook(generation: 0).digits
                for text in s.list.visible.compactMap({ $0.cell(s.list.places[column.id] ?? 0)?.text }) {
                    XCTAssertLessThan((text as NSString).size(withAttributes: [.font: font]).width.rounded(.up) + 1, room, "\(column.title): \(text)")
                }
            }
            let facts = ProcessLabHeadRows.facts(try XCTUnwrap(s.head.module?.head))
            for text in facts { XCTAssertLessThan((text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11 * size)]).width, 740 * size, text) }
            s.held.close()
        }
    }

    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        for isDark in [true, false] {
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            let look = NSAppearance(named: isDark ? .darkAqua : .aqua)
            NSApp?.appearance = look
            for isSmall in [true, false] {
                let size = isSmall ? ProcessLabFilesView.smallestSize(scale: ThemeRuntime.scale) : ProcessLabFilesView.usualSize(scale: ThemeRuntime.scale)
                let s = try await stage([(Self.one, .usual(1)), (Self.two, .usual(2, [M.library(0xC, "libbad.dylib", place: 4_000)]))], size: size)
                s.window.appearance = look
                for (name, path) in [("1-head", Self.one), ("2-damaged", Self.two)] {
                    try choose(s, path)
                    await draw(s)
                    let page = try XCTUnwrap(s.window.contentView)
                    for view in Self.views(NSView.self, in: page) { view.clipsToBounds = true }
                    let picture = try XCTUnwrap(page.bitmapImageRepForCachingDisplay(in: page.bounds))
                    page.cacheDisplay(in: page.bounds, to: picture)
                    try XCTUnwrap(picture.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: dir).appendingPathComponent("3505-\(name)-\(isSmall ? "small" : "usual")-\(isDark ? "dark" : "light").png"))
                }
                s.held.close()
            }
        }
    }
}
