import AppKit
import SwiftUI
import XCTest
@testable import ImageUsesCore
@testable import ProcessMemoryCore
@testable import ProsperApp

/// #3485: the texts of a library and who uses what, over made-up libraries, in windows that are never on screen.
@MainActor
final class ProcessLabTextsTests: XCTestCase {
    private typealias A = ArmWord
    private typealias M = ImageUsesMaker

    /// A program with libraries of `ImageUsesMaker`, one every 16 MB. All of it is made up.
    private final class Program: ProgramModuleSource, ImageSource, @unchecked Sendable {
        let paths: [String]
        private let memory: FakeTarget
        private let lock = NSLock()
        private var isGone = false, count = 0, blocks: [@Sendable () -> Void] = []

        init(_ libraries: [(path: String, maker: ImageUsesMaker)]) {
            paths = libraries.map(\.path)
            memory = FakeTarget(libraries.enumerated().flatMap { place, one -> [(UInt64, [UInt8])] in
                let file = one.maker.build(), start = Program.start(place)
                return [(start, Array(file.prefix(Int(M.tablesAt))) + [UInt8](repeating: 0, count: 0x8000)), (start + 0x10_0000, Array(file.dropFirst(Int(M.tablesAt))))]
            })
        }
        static func start(_ place: Int) -> UInt64 { M.base + UInt64(place + 1) << 24 }
        var reads: Int { lock.withLock { count } }
        func end() { lock.withLock { isGone = true } }
        func stamp() throws(ReadFault) -> UInt64 { 1 }
        func modules() throws(ReadFault) -> [ProgramModuleFound]? {
            paths.enumerated().map { ProgramModuleFound(path: $1, header: Program.start($0), isMain: $0 == 0) }
        }
        func sharedCache() -> ProgramSharedCache? { nil }
        func read(_ offset: UInt64, into buffer: UnsafeMutableRawBufferPointer) throws(ReadFault) -> Int {
            if lock.withLock({ count += 1; return isGone }) { throw .targetGone }
            return try memory.read(offset, into: buffer)
        }
        func add(_ block: @escaping @Sendable () -> Void) { lock.withLock { blocks.append(block) } }
        func all() { for _ in 0..<200 { guard let block = lock.withLock({ blocks.isEmpty ? nil : blocks.removeFirst() }) else { return }; block() } }
    }

    /// The file on the disk, and how often it was opened.
    private final class Disk: @unchecked Sendable {
        private let lock = NSLock()
        private var files: [String: [UInt8]] = [:], asked: [String] = []
        var opened: [String] { lock.withLock { asked } }
        func put(_ path: String, _ bytes: [UInt8]) { lock.withLock { files[path] = bytes } }
        func open(_ path: String) -> (any ImageSource)? {
            lock.withLock {
                asked.append(path)
                return files[path].map { ImageFile(Data($0)) }
            }
        }
    }
    private final class Hands {
        var isHeld = false, blocks: [@Sendable () -> Void] = [], went: [UInt64] = [], bytes: [UInt64] = []
        func step() { if !blocks.isEmpty { blocks.removeFirst()() } }
    }
    private final class Box: @unchecked Sendable { @MainActor weak var files: ProcessLabFiles? }

    /// Functions: 1000 uses both texts and calls 1040; 1040 calls 1000; 1080 uses the first text, jumps to 1040 and stands alone.
    private static func maker(_ id: UInt8 = 1, first: String = "Hello there", crypt: UInt32 = 0, more: Int = 0) -> ImageUsesMaker {
        let texts = Array(first.utf8) + [0], second = 0x2000 + UInt64(texts.count)
        var code: [UInt32] = [A.adr(0, 0x1000, 0x2000), A.adr(1, 0x1004, second), A.bl(0x1008, 0x1040), A.ret]
        code += [UInt32](repeating: A.nop, count: 12)
        code += [A.bl(0x1040, 0x1000), A.ret] + [UInt32](repeating: A.nop, count: 14)
        code += [A.adr(0, 0x1080, 0x2000), A.b(0x1084, 0x1040)]
        for one in 0..<more { code.append(A.bl(0x1088 + UInt64(one) * 4, 0x1040)) }
        var maker = ImageUsesMaker(sections: [.init(name: "__text", at: 0x1000, bytes: M.words(code), flags: M.code),
                                              .init(name: "__cstring", at: 0x2000, bytes: texts + Array("zebra crossing".utf8) + [0] + Array("Apples".utf8) + [0], flags: M.texts)],
                                   starts: [0x1000, 0x1040, 0x1080])
        maker.uuid = [UInt8](repeating: id, count: 16)
        maker.cryptID = crypt
        return maker
    }
    private static let one = "/opt/lib/libone.dylib", two = "/opt/lib/libtwo.dylib"

    private struct Stage {
        let rig: LabSessionRig, program: Program, names: ProgramNames, files: ProcessLabFiles, uses: ProcessLabUses, held: ProcessLabFilesWindow, window: NSWindow, hands: Hands, disk: Disk
        @MainActor var texts: ProcessLabTextList { files.texts }
    }

    private func stage(_ libraries: [(path: String, maker: ImageUsesMaker)]? = nil, size: NSSize? = nil, mostKept: Int = ProcessLabUses.mostKept,
                       disk: Disk = Disk()) async throws -> Stage {
        _ = ThemeStore.shared
        let rig = LabSessionRig(), hands = Hands(), box = Box()
        let program = Program(libraries ?? [(Self.one, Self.maker(1)), (Self.two, Self.maker(2, first: "Another one"))])
        let names = ProgramNames(modules: program, memory: program, run: { program.add($0) }, onChange: { DispatchQueue.main.async { MainActor.assumeIsolated { box.files?.comeSoon() } } })
        await rig.open()
        let files = ProcessLabFiles(session: rig.session, clock: ProcessLabClock(every: { LabSessionRig.Beat($0, true, $1) }, once: { LabSessionRig.Beat($0, false, $1) }),
                                    now: { 100 }, run: { $0() }, names: { _ in names })
        box.files = files
        let uses = ProcessLabUses(session: rig.session, mostKept: mostKept, run: { hands.isHeld ? hands.blocks.append($0) : $0() }, open: { disk.open($0) }, names: { _ in names })
        uses.onGo = { hands.went.append($0) }
        uses.onShowBytes = { hands.bytes.append($0) }
        files.texts.uses = uses
        let held = ProcessLabFilesWindow(files)
        (held.present, held.rememberFrame, held.isCovered) = ({ _ in }, { _ in }, { _ in false })
        held.show()
        let window = try XCTUnwrap(held.window)
        window.setContentSize(size ?? ProcessLabFilesView.usualSize(scale: ThemeRuntime.scale))
        addTeardownBlock { @MainActor in held.close(); uses.close() }
        let s = Stage(rig: rig, program: program, names: names, files: files, uses: uses, held: held, window: window, hands: hands, disk: disk)
        for _ in 0..<3 { program.all(); await draw(s) }
        files.page = .texts
        await draw(s)
        return s
    }
    private func draw(_ s: Stage) async {
        for _ in 0..<4 {
            s.window.contentView?.layoutSubtreeIfNeeded()
            await s.rig.settle()
        }
    }
    private func choose(_ s: Stage, _ path: String) async throws {
        let module = try module(s, path)
        s.files.list.selection = [ProcessLabFiles.key(module.id)]
        await draw(s)
        XCTAssertEqual(s.files.chosen?.path, path)
    }
    private func module(_ s: Stage, _ path: String) throws -> ProgramModule { try XCTUnwrap(s.names.modules?.all.first { $0.path == path }) }
    private func column(_ s: Stage, _ id: String) -> [String] { (0..<s.texts.rowCount).map { s.texts.rowText($0, id).text } }
    private func item(_ items: [NSMenuItem], _ title: String) throws -> ProcessMenuItem { try XCTUnwrap(items.first { $0.title == title } as? ProcessMenuItem, title) }
    private func sheet(_ s: Stage, _ offset: UInt64, _ way: ProcessLabUsesList.Way, library: Int = 0) async throws -> ProcessLabUsesWindow {
        let sheet = try XCTUnwrap(s.uses.sheet(for: Program.start(library) + offset, way))
        addTeardownBlock { @MainActor in sheet.close() }
        await s.rig.settle()
        return sheet
    }
    private func lines(_ list: ProcessLabUsesList) -> [String] { (0..<list.rowCount).compactMap { list.row($0) }.map { "\($0.what) | \($0.kind) | \(String($0.address - Program.start(0), radix: 16))" } }

    // MARK: the texts

    func testTheTextsWithTheirUsers() async throws {
        let s = try await stage()
        XCTAssertEqual(s.uses.state(of: try module(s, Self.one)), .never, "nobody asked for it")
        XCTAssertTrue(s.texts.found == nil)
        XCTAssertEqual(s.disk.opened, [])
        s.texts.begin()
        await draw(s)
        XCTAssertEqual(column(s, "text"), ["Hello there", "zebra crossing", "Apples"])
        XCTAssertEqual(column(s, "uses"), ["2", "1", "0"])
        XCTAssertEqual(column(s, "first"), ["sub_1000", "sub_1000", "\u{2013}"])
        XCTAssertEqual(s.texts.rowText(0, "address").hint, ProcessLabFiles.hex(Program.start(0) + 0x2000), "where it lies in the program, not in the file")
        XCTAssertEqual(s.texts.rowSpoken(0), "Hello there, used by 2 places")
        XCTAssertEqual(s.texts.rowSpoken(1), "zebra crossing, used by 1 place")
        XCTAssertEqual(s.texts.countWords, "3 texts")
        XCTAssertTrue(s.texts.openRow(0))
        XCTAssertEqual(s.hands.went, [Program.start(0) + 0x2000])
        XCTAssertNil(s.texts.under, "nothing is missing")
        let pane = try XCTUnwrap(s.texts.pane)
        XCTAssertEqual(pane.table.numberOfRows, 3)
        let items = pane.menu(row: 0).items
        XCTAssertEqual(items.map(\.title), ["Copy", "Copy Text", "Copy Address", "Used By\u{2026}", "Show Bytes"])
        try item(items, "Show Bytes").press()
        XCTAssertEqual(s.hands.bytes, [Program.start(0) + 0x2000])
        var sheets: [NSWindow] = []
        pane.present = { sheet, _ in sheets.append(sheet) }
        try item(pane.menu(row: 0).items, "Used By\u{2026}").press()
        let sheet = try XCTUnwrap(sheets.first as? ProcessLabUsesWindow)
        XCTAssertEqual(lines(sheet.list), ["sub_1000 | Address | 1000", "sub_1080 | Address | 1080"])
        sheet.close()
    }

    func testTheFilterAndBothWaysOfSorting() async throws {
        let s = try await stage()
        s.texts.begin()
        await draw(s)
        s.texts.typed = "HE"
        await draw(s)
        XCTAssertEqual(column(s, "text"), ["Hello there"])
        s.texts.typed = "nothing like it"
        await draw(s)
        XCTAssertEqual(s.texts.instead, "No text fits this filter.")
        s.texts.typed = ""
        for (id, wanted) in [("text", ["Apples", "Hello there", "zebra crossing"]), ("text", ["zebra crossing", "Hello there", "Apples"]),
                             ("uses", ["Hello there", "zebra crossing", "Apples"]), ("uses", ["Apples", "zebra crossing", "Hello there"]),
                             ("address", ["Hello there", "zebra crossing", "Apples"]), ("address", ["Apples", "zebra crossing", "Hello there"])] {
            s.texts.clickRowColumn(id)
            await draw(s)
            XCTAssertEqual(column(s, "text"), wanted, id)
        }
        let library = try XCTUnwrap(s.uses.library(try module(s, Self.one)))
        let many = try XCTUnwrap(ProcessLabTextRows(1, library, 0, typed: "", sort: .init(column: .text, isUp: true), most: 2, isWanted: { true }))
        XCTAssertTrue(many.isTooMany)
        XCTAssertEqual((0..<many.count).compactMap { many.number($0) }, [0, 1, 2], "by address")
        XCTAssertNil(ProcessLabTextRows(1, library, 0, typed: "e", sort: .init(), isWanted: { false }))
    }

    func testAStrangersTextIsCleaned() async throws {
        let s = try await stage([(Self.one, Self.maker(first: "a\u{202E}b\ncd"))])
        s.texts.begin()
        await draw(s)
        let text = try XCTUnwrap(column(s, "text").first)
        XCTAssertFalse(text.unicodeScalars.contains { $0 == "\u{202E}" || $0 == "\n" }, text)
        XCTAssertEqual(text, ImageReadable.shown("a\u{202E}b\ncd"))
    }

    // MARK: where the bytes come from

    func testOnlyTheSameBuildIsReadFromTheDisk() async throws {
        let disk = Disk(), s = try await stage(disk: disk)
        disk.put(Self.one, Self.maker(9, first: "Other words").build())
        s.texts.begin()
        await draw(s)
        XCTAssertEqual(disk.opened, [Self.one])
        XCTAssertEqual(column(s, "text").first, "Hello there", "another version stands at its path")
        XCTAssertEqual(s.uses.library(try module(s, Self.one))?.isFromDisk, false)
        disk.put(Self.two, Self.maker(2, first: "Another one").build())
        try await choose(s, Self.two)
        s.texts.begin()
        await draw(s)
        XCTAssertEqual(s.uses.library(try module(s, Self.two))?.isFromDisk, true)
        XCTAssertEqual(column(s, "text").first, "Another one")
        XCTAssertEqual(s.texts.rowText(0, "address").hint, ProcessLabFiles.hex(Program.start(1) + 0x2000))
    }

    func testAnEncryptedFileIsReadInTheProgram() async throws {
        let disk = Disk(), s = try await stage([(Self.one, Self.maker(1))], disk: disk)
        disk.put(Self.one, Self.maker(1, crypt: 1).build())
        s.texts.begin()
        await draw(s)
        XCTAssertEqual(s.uses.library(try module(s, Self.one))?.isFromDisk, false)
        XCTAssertEqual(s.texts.rowCount, 3)
    }

    func testTheDiskFile() throws {
        let dir = tempDir(), file = dir.appendingPathComponent("lib.bin")
        try Data([1, 2, 3, 4, 5]).write(to: file)
        let disk = try XCTUnwrap(ProcessLabDiskFile(file.path))
        var room = [UInt8](repeating: 0, count: 4)
        XCTAssertEqual(try room.withUnsafeMutableBytes { try disk.read(3, into: $0) }, 2)
        XCTAssertEqual(room, [4, 5, 0, 0])
        XCTAssertEqual(try room.withUnsafeMutableBytes { try disk.read(.max, into: $0) }, 0)
        XCTAssertTrue(ProcessLabDiskFile(dir.path) == nil, "a folder")
        XCTAssertTrue(ProcessLabDiskFile("lib.bin") == nil, "no whole path")
        let link = dir.appendingPathComponent("link").path
        XCTAssertEqual(symlink(file.path, link), 0)
        var asked: [String] = []
        XCTAssertNotNil(ProcessLabDiskFile(link) { asked.append($0); return false }, "the link itself is fine")
        XCTAssertEqual(asked.count, 2)
        XCTAssertEqual(asked.first, link)
        let real = try XCTUnwrap(asked.last)
        XCTAssertNotEqual(real, link)
        XCTAssertTrue(ProcessLabDiskFile(file.path) { $0 == file.path } == nil, "where macOS would ask")
        XCTAssertTrue(ProcessLabDiskFile(link) { $0 == link } == nil, "a link that stands there")
        XCTAssertTrue(ProcessLabDiskFile(link) { $0 == real } == nil, "a link that leads there")
        let pipe = dir.appendingPathComponent("pipe").path
        XCTAssertEqual(mkfifo(pipe, 0o600), 0)
        XCTAssertTrue(ProcessLabDiskFile(pipe) == nil, "a pipe is not waited for")
    }

    // MARK: once, and stopping

    func testAskedTwiceGivesOneReading() async throws {
        let s = try await stage()
        s.hands.isHeld = true
        s.texts.begin()
        s.texts.begin()
        let sheet = try await sheet(s, 0x1040, .users)
        sheet.list.begin()
        XCTAssertEqual(s.hands.blocks.count, 1)
        s.hands.isHeld = false
        s.hands.step()
        await draw(s)
        XCTAssertEqual(s.disk.opened.count, 1)
        XCTAssertEqual(s.texts.rowCount, 3)
        let reads = s.program.reads
        s.texts.begin()
        sheet.list.begin()
        try await choose(s, Self.two)
        try await choose(s, Self.one)
        XCTAssertEqual(s.texts.rowCount, 3, "it is still there")
        XCTAssertEqual(s.disk.opened.count, 1)
        XCTAssertEqual(s.program.reads, reads)
    }

    func testClosingTheWindowEndsTheReading() async throws {
        let s = try await stage()
        s.hands.isHeld = true
        s.texts.begin()
        guard case .reading = s.texts.state else { return XCTFail("\(s.texts.state)") }
        XCTAssertEqual(s.texts.statusWords, "Looking through the code: 0%")
        let one = try module(s, Self.one)
        s.held.close()
        XCTAssertEqual(s.uses.state(of: one), .stopped)
        let reads = s.program.reads
        s.hands.step()
        await s.rig.settle()
        XCTAssertLessThan(s.program.reads - reads, 3, "it noticed at once")
        XCTAssertTrue(s.uses.library(one) == nil)
    }

    func testALateAnswerOfTheLibraryBeforeCountsForNothing() async throws {
        let s = try await stage()
        s.hands.isHeld = true
        s.texts.begin()
        // It is done, and its answer is on the way, when another library is chosen.
        s.hands.step()
        let one = try module(s, Self.one), two = try module(s, Self.two)
        s.texts.follow(two, s.names)
        s.texts.begin()
        await s.rig.settle()
        XCTAssertTrue(s.uses.library(one) == nil)
        XCTAssertEqual(s.uses.state(of: one), .stopped)
        guard case .reading = s.uses.state(of: two) else { return XCTFail("\(s.uses.state(of: two))") }
        XCTAssertTrue(s.texts.found == nil)
        s.hands.isHeld = false
        s.hands.step()
        await s.rig.settle()
        XCTAssertEqual(column(s, "text").first, "Another one")
    }

    func testTheEndOfTheProgramEndsTheReadingAndKeepsWhatIsThere() async throws {
        let s = try await stage(), one = try module(s, Self.one), two = try module(s, Self.two)
        s.texts.begin()
        await draw(s)
        try await choose(s, Self.two)
        s.hands.isHeld = true
        s.texts.begin()
        await s.rig.say(.over(MemoryOver(.ended, "The program has ended.")))
        XCTAssertEqual(s.uses.state(of: two), .stopped)
        XCTAssertTrue(s.texts.isOver, "there is no button any more")
        s.hands.isHeld = false
        s.hands.step()
        await draw(s)
        XCTAssertTrue(s.uses.library(two) == nil)
        s.texts.begin()
        XCTAssertEqual(s.uses.state(of: two), .stopped, "there is nothing to read any more")
        try await choose(s, Self.one)
        XCTAssertEqual(s.texts.rowCount, 3)
        XCTAssertFalse(s.texts.openRow(0), "there is no program to go to")
        XCTAssertEqual(s.uses.state(of: one), .there)
        await s.rig.open(LabSessionRig.program(8, name: "Other"))
        XCTAssertEqual(s.uses.state(of: one), .never, "nothing of the program before")
    }

    func testTheProgramGoesWhileItIsRead() async throws {
        let s = try await stage(), one = try module(s, Self.one)
        s.program.end()
        s.texts.begin()
        await draw(s)
        XCTAssertEqual(s.uses.state(of: one), .failed(ImageWords.fault(.targetGone)))
        XCTAssertTrue(s.texts.found == nil)
    }

    func testItWaitsWhileNobodySeesIt() async throws {
        let gate = ProcessLabUses.Gate(isShut: true), went = expectation(description: "went on"), ended = expectation(description: "ended")
        DispatchQueue.global().async { XCTAssertTrue(gate.isWanted); went.fulfill() }
        gate.shut(false)
        await fulfillment(of: [went], timeout: 60)
        gate.shut(true)
        DispatchQueue.global().async { XCTAssertFalse(gate.isWanted); ended.fulfill() }
        gate.end()
        await fulfillment(of: [ended], timeout: 60)
        XCTAssertTrue(gate.isNews(ProcessLabUsesProgress(.code, 50, of: 100)))
        XCTAssertFalse(gate.isNews(ProcessLabUsesProgress(.code, 40, of: 100)), "a late one of another thread")
        XCTAssertTrue(gate.isNews(ProcessLabUsesProgress(.letters, 0, of: 100)))
    }

    func testTheLastFewStayUpToALimit() async throws {
        let s = try await stage(mostKept: 1), one = try module(s, Self.one), two = try module(s, Self.two)
        s.texts.begin()
        await draw(s)
        XCTAssertEqual(s.uses.state(of: one), .there, "the last one stays whatever it takes")
        try await choose(s, Self.two)
        s.texts.begin()
        await draw(s)
        XCTAssertEqual([s.uses.state(of: one), s.uses.state(of: two)], [.never, .there])
    }

    // MARK: who uses it, and what it uses

    func testTheUsersOfAFunction() async throws {
        let s = try await stage(), sheet = try await sheet(s, 0x1040, .users), list = sheet.list
        XCTAssertTrue(list.isOffered)
        XCTAssertEqual(list.size, s.uses.size(try module(s, Self.one)))
        XCTAssertEqual(list.rowCount, 0)
        list.begin()
        await s.rig.settle()
        XCTAssertFalse(list.isOffered)
        XCTAssertEqual(lines(list), ["sub_1000+8 | Call | 1008", "sub_1080+4 | Jump | 1084"])
        XCTAssertEqual(list.title, "Used By: sub_1040")
        XCTAssertEqual(list.countWords, "2 places")
        XCTAssertEqual(list.rowSpoken(0), "sub_1000+8, Call, at \(ProcessLabFiles.hex(Program.start(0) + 0x1008))")
        try item(list.rowMenu([1], present: { _ in }), "Show Bytes").press()
        XCTAssertEqual(s.hands.bytes, [Program.start(0) + 0x1084])
        XCTAssertTrue(list.openRow(0))
        XCTAssertEqual(s.hands.went, [Program.start(0) + 0x1008])
        let none = try await self.sheet(s, 0x1080, .users)
        XCTAssertEqual(none.list.instead, "Nothing in this file uses it.")
        let nowhere = try await self.sheet(s, 0x80_0000, .users)
        XCTAssertEqual(nowhere.list.instead, "This address lies in no loaded file.")
    }

    /// #3529: the sheet stays open while another program is opened.
    func testTheSheetGoesNowhereInAnotherProgram() async throws {
        let s = try await stage(), list = try await sheet(s, 0x1040, .users).list
        list.begin()
        await s.rig.settle()
        XCTAssertEqual(list.rowCount, 2)
        XCTAssertFalse(try XCTUnwrap(list.under).contains(ProcessLabUsesList.other))
        await s.rig.open(LabSessionRig.program(8, start: 30))
        XCTAssertFalse(s.uses.isOver)
        XCTAssertFalse(list.openRow(0))
        XCTAssertFalse(try item(list.rowMenu([1], present: { _ in }), "Show Bytes").isEnabled)
        XCTAssertEqual(s.hands.went + s.hands.bytes, [])
        XCTAssertTrue(try XCTUnwrap(list.under).contains(ProcessLabUsesList.other), "and it says why")
    }

    func testMorePagesComeAsAPersonScrolls() async throws {
        let s = try await stage([(Self.one, Self.maker(more: 450))]), list = try await sheet(s, 0x1040, .users).list
        list.begin()
        await s.rig.settle()
        XCTAssertEqual(list.rowCount, 452)
        XCTAssertEqual(list.row(0)?.kind, "Call")
        XCTAssertEqual(list.pagesMade, 1)
        XCTAssertEqual(list.row(451)?.address, Program.start(0) + 0x1088 + 449 * 4)
        XCTAssertEqual(list.pagesMade, 2)
        XCTAssertNil(list.row(452))
    }

    func testWhatAFunctionUses() async throws {
        let s = try await stage(), list = try await sheet(s, 0x1000, .uses).list
        list.begin()
        await s.rig.settle()
        XCTAssertEqual(lines(list), ["Hello there | Text | 2000", "zebra crossing | Text | 200c", "sub_1040 | Call | 1040"])
        XCTAssertEqual(list.countWords, "3 things")
        XCTAssertEqual(list.title, "What It Uses: sub_1000")
    }

    /// A text in a constant string, and a function of another library behind a stub.
    func testConstantStringsAndImports() async throws {
        let text = Program.start(0) + 0x2000, slot: UInt64 = 0x4100
        var maker = M(sections: [
            .init(name: "__text", at: 0x1000, bytes: M.words([A.adrp(0, 0x1000, 0x4000), A.add(0, 0, 0x4000), A.bl(0x1008, 0x1800), A.ret]), flags: M.code),
            .init(name: "__stubs", at: 0x1800, bytes: M.words([A.adrp(16, 0x1800, slot), A.ldr(16, 16, slot), 0xD61F_0200]), flags: M.stubs, step: 12),
            .init(name: "__cstring", at: 0x2000, bytes: Array("Constant".utf8) + [0], flags: M.texts),
            .init(name: "__cfstring", at: 0x4000, bytes: M.bytes(UInt64(0)) + M.bytes(UInt64(0x7C8)) + M.bytes(text) + M.bytes(UInt64(8))),
        ], starts: [0x1000])
        maker.stubNames = ["_puts"]
        let s = try await stage([(Self.one, maker)]), uses = try await sheet(s, 0x1000, .uses).list
        uses.begin()
        await s.rig.settle()
        XCTAssertEqual(lines(uses).map { $0.split(separator: "|").prefix(2).joined(separator: "|") }, ["Constant | Text ", "\(ImageReadable.shown(ImageReadable.text("_puts"))) | Import "])
        let users = try await sheet(s, 0x2000, .users).list
        XCTAssertEqual((0..<users.rowCount).compactMap { users.row($0)?.kind }, ["Pointer", "Address"], "the constant string, and the function that uses that")
    }

    // MARK: honest words

    func testWhatWasNotLookedAtIsSaid() async throws {
        var maker = Self.maker()
        maker.starts = []
        let s = try await stage([(Self.one, maker)])
        s.texts.begin()
        await draw(s)
        let wanted = try XCTUnwrap(ImageUsesGaps.starts.words.first)
        XCTAssertEqual(s.texts.under, wanted)
        let list = try await sheet(s, 0x1040, .users).list
        XCTAssertEqual(list.under, "Only this file was looked through. Others may use it too. " + wanted)
        var other = Self.maker()
        other.cpu = 0x0100_0012
        let t = try await stage([(Self.one, other)])
        t.texts.begin()
        await draw(t)
        XCTAssertEqual(t.texts.state, .failed(ImageWords.fault(ImageFault.otherProcessor)))
        XCTAssertEqual(ProcessLabUsesOffer.words(t.texts.state, isOver: false), ImageWords.fault(ImageFault.otherProcessor))
    }

    // MARK: the menus

    func testTheMenuOfTheNames() async throws {
        let s = try await stage()
        s.files.page = .names
        await draw(s)
        func pane(_ view: NSView?) -> ProcessLabNamesPane? { view.flatMap { ($0 as? ProcessLabNamesPane) ?? $0.subviews.lazy.compactMap { pane($0) }.first } }
        let names = try XCTUnwrap(pane(s.window.contentView))
        var sheets: [ProcessLabUsesWindow] = []
        names.present = { sheet, _ in if let sheet = sheet as? ProcessLabUsesWindow { sheets.append(sheet) } }
        let place = try XCTUnwrap((0..<names.table.numberOfRows).first { names.text($0, .name).text == "sub_1040" })
        for title in ["Used By\u{2026}", "Texts It Uses\u{2026}"] {
            let one = try item(names.menu(row: place).items, title)
            XCTAssertTrue(one.isEnabled, title)
            one.press()
        }
        XCTAssertEqual(sheets.map(\.list.way), [.users, .uses])
        XCTAssertEqual(Set(sheets.map(\.list.address)), [Program.start(0) + 0x1040])
        sheets.forEach { $0.close() }
        await s.rig.say(.over(MemoryOver(.ended, "The program has ended.")))
        XCTAssertFalse(try item(names.menu(row: place).items, "Used By\u{2026}").isEnabled)
    }

    func testTheItemIsForAddressesOfLoadedFiles() async throws {
        let s = try await stage()
        func isOn(_ address: UInt64?) -> Bool { processLabUsesItem(address, .users, s.uses) { _ in }.isEnabled }
        XCTAssertTrue(isOn(Program.start(0) + 0x1040))
        XCTAssertFalse(isOn(0x80_0000))
        XCTAssertFalse(isOn(nil))
        XCTAssertFalse(processLabUsesItem(Program.start(0), .users, nil) { _ in }.isEnabled)
    }

    func testCommandFGoesToTheFilterOfTheTexts() async throws {
        let s = try await stage()
        s.texts.begin()
        await draw(s)
        s.window.makeFirstResponder(try XCTUnwrap(s.texts.pane?.table))
        s.files.find(from: s.window.firstResponder)
        XCTAssertEqual(((s.window.firstResponder as? NSTextView)?.delegate as? NSTextField)?.accessibilityLabel(), ProcessLabFilesView.textsVoice)
    }

    // MARK: pictures

    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        for isDark in [true, false] {
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            let look = NSAppearance(named: isDark ? .darkAqua : .aqua)
            NSApp?.appearance = look
            for width in [900.0, 620] {
                let s = try await stage(size: NSSize(width: width, height: 520))
                s.window.appearance = look
                func take(_ name: String, _ window: NSWindow) async throws {
                    for _ in 0..<4 { window.contentView?.layoutSubtreeIfNeeded(); await s.rig.settle() }
                    let page = try XCTUnwrap(window.contentView), picture = try XCTUnwrap(page.bitmapImageRepForCachingDisplay(in: page.bounds))
                    page.cacheDisplay(in: page.bounds, to: picture)
                    let png = try XCTUnwrap(picture.representation(using: .png, properties: [:]))
                    try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("3485-\(name)-\(Int(width))-\(isDark ? "dark" : "light").png"))
                }
                try await take("1-offer", s.window)
                s.texts.begin()
                try await take("2-texts", s.window)
                let sheet = try await sheet(s, 0x1040, .users)
                sheet.appearance = look
                sheet.setContentSize(NSSize(width: width, height: 360))
                try await take("3-users", sheet)
                sheet.close()
                s.held.close()
            }
        }
    }
}
