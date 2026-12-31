import AppKit
import ProsperClipboard
import ProsperCore
import SwiftUI
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp

/// #3428: the window of the loaded files over made-up programs, in a window that is never on screen.
@MainActor
final class ProcessLabFilesTests: XCTestCase {
    private typealias Module = NamesRig.Module
    /// Each file has 2 GB for itself: its last segment stands 1 GB after its first.
    private static let app = Module(path: "/Applications/Game.app/Contents/MacOS/Game", slide: 0, isMain: true, id: 1)
    private static let inner = Module(path: "/Applications/Game.app/Contents/Frameworks/libinner.dylib", slide: 0x1_8000_0000, id: 2)
    private static let one = Module(path: "/opt/lib/libone.dylib", slide: 0x8000_0000, id: 3)
    private static let two = Module(path: "/opt/lib/libtwo.dylib", slide: 0x1_0000_0000, id: 4)
    private static let system = Module(path: "/usr/lib/libmade.dylib", slide: 0x2_0000_0000, id: 5)
    private static let all = [app, inner, one, two, system]

    /// Work beside the main thread: done at once, or by hand while `isHeld`.
    private final class Hands {
        var isCovered = false, isHeld = false, now = 100.0, blocks: [@Sendable () -> Void] = []
        var beats: [() -> LabSessionRig.Beat?] = [], shown: [URL] = [], disk: Set<String> = [], went: [UInt64] = [], presented = 0
        var next: NamesRig?, made: [ProgramNames] = []
        var ticks: [LabSessionRig.Beat] { beats.compactMap { $0() } }
        func step() { if !blocks.isEmpty { blocks.removeFirst()() } }
    }
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func add() { lock.withLock { value += 1 } }
    }
    private final class Box: @unchecked Sendable { @MainActor weak var files: ProcessLabFiles? }
    private struct Stage {
        let rig: LabSessionRig, program: NamesRig, files: ProcessLabFiles, held: ProcessLabFilesWindow, window: NSWindow, hands: Hands
        @MainActor var list: PlainList { files.list }
    }

    private static func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }

    private func make(_ rig: LabSessionRig, _ hands: Hands) -> ProcessLabFilesWindow {
        let box = Box()
        let clock = ProcessLabClock(every: { seconds, body in
            let beat = LabSessionRig.Beat(seconds, true, body)
            hands.beats.append { [weak beat] in beat }
            return beat
        }, once: { seconds, body in LabSessionRig.Beat(seconds, false, body) })
        let files = ProcessLabFiles(session: rig.session, clock: clock, now: { hands.now }, run: { hands.isHeld ? hands.blocks.append($0) : $0() }, names: { _ in
            guard let program = hands.next else { return nil }
            let names = ProgramNames(modules: program, memory: program, run: { program.add($0) },
                                     onChange: { DispatchQueue.main.async { MainActor.assumeIsolated { box.files?.comeSoon() } } })
            hands.made.append(names)
            return names
        })
        box.files = files
        files.isOnDisk = { hands.disk.contains($0) }
        files.reveal = { hands.shown.append($0) }
        let held = ProcessLabFilesWindow(files)
        held.present = { _ in hands.presented += 1 }
        held.rememberFrame = { _ in }
        held.isCovered = { _ in hands.isCovered }
        return held
    }

    /// `reads`: all names are read before it comes back.
    private func stage(_ modules: [Module] = ProcessLabFilesTests.all, size: NSSize? = nil, reads: Bool = true) async throws -> Stage {
        _ = ThemeStore.shared
        let rig = LabSessionRig(), hands = Hands(), program = NamesRig(modules)
        hands.next = program
        await rig.open()
        let held = make(rig, hands)
        held.show()
        let window = try XCTUnwrap(held.window)
        window.setContentSize(size ?? ProcessLabFilesView.usualSize(scale: ThemeRuntime.scale))
        addTeardownBlock { @MainActor in held.close() }
        let s = Stage(rig: rig, program: program, files: held.model, held: held, window: window, hands: hands)
        await draw(s)
        if reads { await read(s) }
        return s
    }
    private func draw(_ s: Stage) async {
        for _ in 0..<4 {
            s.window.contentView?.layoutSubtreeIfNeeded()
            await s.rig.settle()
        }
    }
    private func read(_ s: Stage) async {
        for _ in 0..<4 {
            s.program.all()
            await draw(s)
        }
    }
    private func cover(_ s: Stage, _ isCovered: Bool) async {
        s.hands.isCovered = isCovered
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: s.window)
        await s.rig.settle()
    }
    private func beat(_ s: Stage) async {
        s.hands.now += 1
        s.hands.ticks.forEach { $0.body() }
        await draw(s)
    }
    private func pane(_ s: Stage) throws -> ProcessLabNamesPane { try XCTUnwrap(Self.views(ProcessLabNamesPane.self, in: s.window.contentView).first) }
    private func table(_ s: Stage) throws -> PlainListTable { try XCTUnwrap(Self.views(PlainListTable.self, in: s.window.contentView).first { $0.delegate is PlainListController }) }
    private func names(_ s: Stage) -> [String] { s.list.visible.compactMap { $0.cell(0)?.text } }
    private func key(_ s: Stage, _ name: String) throws -> String {
        try XCTUnwrap(s.list.rows.first { $0.cell(0)?.text == name || $0.path == name }?.id, name)
    }
    private func text(_ s: Stage, _ name: String, _ column: ProcessLabFiles.Column) -> String? {
        s.list.places[column.rawValue].flatMap { place in s.list.rows.first { $0.cell(0)?.text == name }?.cell(place)?.text }
    }
    private func event(_ letters: String, _ flags: NSEvent.ModifierFlags, _ code: UInt16 = 0) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil, characters: letters,
                                       charactersIgnoringModifiers: letters, isARepeat: false, keyCode: code))
    }

    // MARK: the files

    func testTheFilesStandInGroupsAndThoseOfMacOSAreClosedAtFirst() async throws {
        let s = try await stage()
        XCTAssertEqual(names(s), ["Program (2)", "Game", "libinner.dylib", "Others (2)", "libone.dylib", "libtwo.dylib", "System (1)"])
        XCTAssertEqual(s.files.chosen?.path, Self.app.path, "the program's own file at first")
        XCTAssertEqual(text(s, "Game", .start), "0x100000000")
        XCTAssertEqual(text(s, "Game", .processor), "arm64")
        XCTAssertEqual(text(s, "libone.dylib", .path), "/opt/lib/libone.dylib")
        XCTAssertFalse(s.list.shownColumns.contains { $0.id == "build" })
        s.list.setOpen(ProcessLabFiles.key(.system), true)
        XCTAssertEqual(names(s).suffix(2), ["System (1)", "libmade.dylib"])
        // A column sorts inside the groups.
        s.list.click("name")
        s.list.click("name")
        XCTAssertEqual(names(s), ["Program (2)", "libinner.dylib", "Game", "Others (2)", "libtwo.dylib", "libone.dylib", "System (1)", "libmade.dylib"])
    }

    func testAnOpenRowShowsItsSegmentsAndSections() async throws {
        let s = try await stage()
        XCTAssertFalse(names(s).contains("__TEXT"))
        s.list.setOpen(try key(s, "libone.dylib"), true)
        await draw(s)
        let at = try XCTUnwrap(names(s).firstIndex(of: "libone.dylib"))
        XCTAssertEqual(names(s).dropFirst(at + 1).prefix(9), ["__PAGEZERO", "__TEXT", "__text", "__stubs", "__const", "__DATA", "__data", "__LINKEDIT", "libtwo.dylib"])
        XCTAssertEqual(text(s, "__TEXT", .names), "read, run")
        XCTAssertEqual(text(s, "__data", .names), "read, write")
        XCTAssertEqual(text(s, "__PAGEZERO", .names), "no access")
        XCTAssertEqual(text(s, "__text", .size), "512 bytes")
        // A section belongs to its file.
        s.list.selection = [try key(s, "__stubs")]
        await draw(s)
        XCTAssertEqual(s.files.chosen?.path, Self.one.path)
        s.list.setOpen(try key(s, "libone.dylib"), false)
        XCTAssertFalse(names(s).contains("__TEXT"))
    }

    func testEachStateHasItsWords() async throws {
        var broken = Self.two
        broken.damage = { [UInt8](repeating: 0, count: $0.count) }
        let s = try await stage([Self.app, Self.one, broken, Self.system], reads: false)
        XCTAssertEqual(text(s, "Game", .names), "Loading\u{2026}")
        XCTAssertEqual(text(s, "libmade.dylib", .names) ?? "Not loaded", "Not loaded")
        XCTAssertEqual(text(s, "libtwo.dylib", .names), ImageWords.fault(.notAnImage))
        XCTAssertEqual(text(s, "libtwo.dylib", .size), ProcessCellContent.dash)
        XCTAssertTrue(s.files.status.hasPrefix("Loading names"), s.files.status)
        await read(s)
        let count = try XCTUnwrap(s.files.found?.count)
        XCTAssertGreaterThan(count, 5)
        XCTAssertEqual(text(s, "Game", .names), "\(count)")
        XCTAssertEqual(s.files.status, "")
        s.list.selection = [try key(s, "libtwo.dylib")]
        await draw(s)
        XCTAssertEqual(s.files.insteadOfNames, ImageWords.fault(.notAnImage))
        s.list.setOpen(ProcessLabFiles.key(.system), true)
        await draw(s)
        await read(s)
        XCTAssertEqual(text(s, "libmade.dylib", .names), "\(count)", "it is on screen now")
    }

    func testTheFilterOfTheFilesOpensTheGroupsAndClosesThemAgain() async throws {
        let s = try await stage()
        s.files.filter = "usr made"
        XCTAssertEqual(names(s), ["System (1)", "libmade.dylib"])
        XCTAssertEqual(s.files.counts.fits, 1)
        s.files.filter = "one"
        XCTAssertEqual(names(s), ["Others (1 of 2)", "libone.dylib"])
        s.files.filter = "nothing like it"
        XCTAssertEqual(s.files.insteadOfFiles, "No file fits this filter.")
        s.files.filter = ""
        XCTAssertEqual(names(s).last, "System (1)")
        XCTAssertEqual(names(s).count, 7)
    }

    // MARK: when it reads

    func testNothingIsReadWhileCoveredAndItLooksOnceASecond() async throws {
        let s = try await stage(), looks = Counter()
        s.program.onList = { looks.add() }
        XCTAssertEqual(s.hands.ticks.map(\.seconds), [1])
        s.program.touch()
        await beat(s)
        XCTAssertEqual(looks.count, 1)
        await cover(s, true)
        XCTAssertEqual(s.hands.ticks.count, 0, "no timer while nobody can see it")
        s.program.load(Self.all + [Module(path: "/opt/lib/libnew.dylib", slide: 0x2_8000_0000, id: 9)])
        s.program.forgetReads()
        await beat(s)
        s.program.all()
        XCTAssertEqual(looks.count, 1)
        XCTAssertEqual(s.program.reads.count, 0)
        s.hands.now -= 1
        await cover(s, false)
        XCTAssertEqual(looks.count, 1, "at most once a second")
        await beat(s)
        XCTAssertEqual(looks.count, 2)
        XCTAssertTrue(names(s).contains("libnew.dylib"))
        s.program.touch()
        await cover(s, true)
        s.hands.now += 5
        await cover(s, false)
        XCTAssertEqual(looks.count, 3, "at once when the last look is long ago")
        s.held.close()
        XCTAssertEqual(s.hands.ticks.count, 0)
    }

    func testALookThatHangsIsNotAskedTwice() async throws {
        let s = try await stage()
        s.hands.isHeld = true
        await beat(s)
        await beat(s)
        XCTAssertEqual(s.hands.blocks.count, 1)
        s.hands.step()
        await draw(s)
        await beat(s)
        XCTAssertEqual(s.hands.blocks.count, 1)
    }

    func testTheSameFilesKeepSelectionOpenRowsAndPlace() async throws {
        let many = [Self.app] + (0..<60).map { Module(path: "/opt/lib/lib\(100 + $0).dylib", slide: 0x8000_0000 * UInt64($0 + 1), id: UInt8($0 + 10)) }
        let s = try await stage(many, reads: false), table = try table(s)
        s.list.setOpen(try key(s, "lib120.dylib"), true)
        s.list.selection = [try key(s, "lib121.dylib"), try key(s, "lib122.dylib")]
        s.files.objectWillChange.send()
        await draw(s)
        table.scrollRowToVisible(50)
        await draw(s)
        let rows = names(s), selected = s.list.selection, place = table.enclosingScrollView?.contentView.bounds.minY ?? 0
        XCTAssertGreaterThan(place, 100)
        s.program.load(many + [Module(path: "/opt/lib/lib999.dylib", slide: 0x100_0000_0000, id: 99)])
        await beat(s)
        XCTAssertEqual(names(s).count, rows.count + 1)
        XCTAssertTrue(names(s).contains("__LINKEDIT"), "the open row is still open")
        XCTAssertEqual(s.list.selection, selected)
        XCTAssertEqual(table.selectedRowIndexes.count, 2)
        XCTAssertEqual(table.enclosingScrollView?.contentView.bounds.minY ?? 0, place, accuracy: 0.5)
        XCTAssertLessThan(s.program.waiting, 2)
    }

    // MARK: the names

    func testTheNewestFilterWinsAndAnOldOneIsGivenUp() async throws {
        let s = try await stage()
        let every = try XCTUnwrap(s.files.found?.count)
        s.hands.isHeld = true
        s.files.typed = "main"
        s.hands.step()                  // its answer is on the way
        s.files.typed = "value"
        await draw(s)
        XCTAssertEqual(s.files.found?.count, every, "the late one is thrown away")
        XCTAssertTrue(s.files.isAsking)
        s.hands.step()
        await draw(s)
        XCTAssertEqual(s.files.found?.filter.text, "value")
        XCTAssertFalse(s.files.isAsking)
        XCTAssertEqual(try pane(s).table.numberOfRows, s.files.found?.count)
        s.files.typed = "nothing like it"
        s.hands.step()
        await draw(s)
        XCTAssertEqual(s.files.insteadOfNames, "No name fits this filter.")
    }

    func testTheKindsAreSwitched() async throws {
        let s = try await stage()
        func kinds() -> Set<String> { Set((s.files.found?.rows(0..<100) ?? []).map(\.kind)) }
        XCTAssertEqual(kinds(), ["Function", "Data", "Import", "Nameless", "Passed on"])
        for (kind, gone) in [(ProcessLabFiles.Switch.imports, ["Import", "Passed on"]), (.nameless, ["Nameless"]), (.data, ["Data"])] {
            s.files.turn(kind)
            await draw(s)
            XCTAssertTrue(kinds().isDisjoint(with: gone), kind.rawValue)
        }
        XCTAssertEqual(kinds(), ["Function"])
        s.files.turn(.functions)
        await draw(s)
        XCTAssertEqual(s.files.found?.count, 0)
    }

    /// The names of a later layer are drawn too, and what was chosen among the first ones stays chosen.
    func testEachLayerIsDrawnAnew() async throws {
        let s = try await stage([Self.app], reads: false), pane = try pane(s)
        s.program.step()
        await draw(s)
        let first = pane.table.numberOfRows
        XCTAssertGreaterThan(first, 3)
        func all() -> [String] { (0..<pane.table.numberOfRows).map { pane.text($0, .name).text } }
        XCTAssertFalse(all().contains { $0.hasSuffix("helper") })
        let value = try XCTUnwrap(all().firstIndex { $0.hasSuffix("value") }), name = all()[value]
        pane.table.selectRowIndexes([value], byExtendingSelection: false)
        await read(s)
        XCTAssertGreaterThan(pane.table.numberOfRows, first)
        XCTAssertTrue(all().contains { $0.hasSuffix("helper") })
        XCTAssertEqual(pane.table.selectedRowIndexes.map { all()[$0] }, [name])
    }

    func testManyNamesMakeOnlyTheRowsOnScreen() async throws {
        var big = Self.app
        big.maker.symbols = (0..<20_000).map { .init(name: "_n\($0)", type: 0x0E, section: 1, value: ImageMaker.base + 0x400 + UInt64($0 % 0x200)) }
        let s = try await stage([big]), pane = try pane(s)
        XCTAssertGreaterThanOrEqual(pane.table.numberOfRows, 20_000)
        pane.table.scrollRowToVisible(15_000)
        await draw(s)
        XCTAssertLessThan(pane.made, 300)
        XCTAssertNotEqual(pane.text(15_000, .name).text, KeptTableWords.unknown)
        let copy = s.files.copy(IndexSet(integersIn: 0..<20_000), .name)
        addTeardownBlock { @MainActor in _ = Pasteboard.general.clearContents() }
        await copy?.value
        XCTAssertEqual(s.files.note, "Copied 10,000 of 20,000.")
    }

    /// The largest library of macOS, as this process has it: a filter over all its names, and a page of them.
    func testTheNamesOfTheBiggestLibrary() async throws {
        let queue = NamesRig([]), clock = ContinuousClock()
        let names = ProgramNames(modules: NamesOwnList(cache: nil), memory: ImageMemory(ImageOwnMemory()), run: { queue.add($0) })
        names.look()
        let path = "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit"
        guard let id = names.modules?.all.first(where: { $0.path == path })?.id else { throw XCTSkip("not in this process") }
        names.ask(for: [id])
        queue.all()
        let view = names.view
        var every: ProgramAnswer<ProgramNameHits>?, some: ProgramAnswer<ProgramNameHits>?
        let whole = clock.measure { every = view.names(ProgramNameFilter(module: id)) }
        let filtered = clock.measure { some = view.names(ProgramNameFilter("window", kinds: [.function], module: id)) }
        let hits = try XCTUnwrap(every?.value), found = ProcessLabNames(turn: 1, filter: ProgramNameFilter(module: id), hits: hits, view: view, locale: Locale(identifier: "en_US"))
        XCTAssertGreaterThan(found.count, 10_000)
        XCTAssertGreaterThan(some?.value.count ?? 0, 100)
        var rows: [ProcessLabNames.Row] = []
        let page = clock.measure { rows = found.rows(found.count / 2..<found.count / 2 + 50) }
        XCTAssertEqual(rows.count, 50)
        print("#3428 measured: AppKit \(found.count) names, all of them \(whole), a filter \(filtered) with \(some?.value.count ?? 0), 50 rows \(page)")
    }

    func testANameIsOpenedOnlyWhenSomebodyTakesIt() async throws {
        let s = try await stage([Self.app]), pane = try pane(s)
        pane.table.selectRowIndexes([0], byExtendingSelection: false)
        XCTAssertEqual(pane.table.onOpen?(nil), false)
        s.files.onGo = { s.hands.went.append($0) }
        XCTAssertEqual(pane.table.onOpen?(nil), true)
        XCTAssertEqual(s.hands.went, [s.files.found?.rows(0..<1).first?.address])
        let last = pane.table.numberOfRows - 1
        s.files.go(last)
        s.files.go(last + 1)
        XCTAssertEqual(s.hands.went.count, 1, "it has no address: \(pane.text(last, .address).text)")
    }

    // MARK: the program

    func testWhatWasReadStaysWhenTheProgramEndsAndAnotherOneBeginsEmpty() async throws {
        let s = try await stage()
        await s.rig.say(.over(MemoryOver(.ended, "The program has ended.")))
        await draw(s)
        XCTAssertEqual(s.files.stand, .ended)
        XCTAssertEqual(s.files.status, "The program has ended. This is what was read before.")
        XCTAssertEqual(names(s).count, 7)
        XCTAssertGreaterThan(s.files.found?.count ?? 0, 5)
        XCTAssertEqual(s.hands.ticks.count, 0)
        s.files.typed = "main"
        await draw(s)
        XCTAssertGreaterThan(s.files.found?.count ?? 0, 0, "its names can still be looked through")
        s.hands.next = NamesRig([Module(path: "/Applications/Other.app/Contents/MacOS/Other", slide: 0, isMain: true, id: 7)])
        s.rig.session.open(LabSessionRig.program(8, name: "Other"))
        await draw(s)
        XCTAssertEqual(s.list.visible.count, 0, "nothing of the old one under the new one")
        XCTAssertTrue(s.files.found == nil)
        XCTAssertEqual([s.files.program, s.files.typed, s.files.insteadOfFiles], ["", "", "No program is open."])
        await s.rig.say(.opened)
        await draw(s)
        XCTAssertEqual(names(s), ["Program (1)", "Other"])
        XCTAssertEqual(s.files.program, "Other")
        s.rig.session.close()
        await draw(s)
        XCTAssertEqual(s.files.status, "The program was closed. This is what was read before.")
        XCTAssertEqual(names(s), ["Program (1)", "Other"])
    }

    func testALookAndAFilterOfTheProgramBeforeDoNotCount() async throws {
        let s = try await stage()
        s.hands.isHeld = true
        await beat(s)
        s.files.typed = "main"
        XCTAssertEqual(s.hands.blocks.count, 2)
        s.hands.next = NamesRig([Module(path: "/Applications/Other.app/Contents/MacOS/Other", slide: 0, isMain: true, id: 7)])
        await s.rig.open(LabSessionRig.program(8, name: "Other"))
        await draw(s)
        s.hands.step()
        s.hands.step()
        await draw(s)
        XCTAssertTrue(s.files.found == nil)
        XCTAssertEqual(s.list.visible.count, 0)
        while !s.hands.blocks.isEmpty { s.hands.step(); await draw(s) }
        XCTAssertEqual(names(s), ["Program (1)", "Other"])
    }

    /// Without seams: what the session's own names say reaches the window.
    func testTheNamesOfTheSessionAreHeard() async throws {
        let rig = LabSessionRig()
        await rig.open()
        let files = ProcessLabFiles(session: rig.session, clock: ProcessLabClock(every: { LabSessionRig.Beat($0, true, $1) }, once: { LabSessionRig.Beat($0, false, $1) }))
        await rig.settle()
        XCTAssertEqual(files.stand, .open)
        files.isVisible = true
        let tool = rig.tool
        while tool.open.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        tool.answer(.failure(.over))
        for _ in 0..<2_000 where files.status != ImageWords.fault(.targetGone) { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(files.status, ImageWords.fault(.targetGone))
        files.close()
    }

    // MARK: a stranger's texts, and the clipboard

    func testTheTextsOfAStrangerAreCleanedAndCut() async throws {
        let sign = "\u{202E}", long = String(repeating: "x", count: 10_000)
        var app = Self.app
        app.maker.symbols += [.init(name: "_turned\(sign)name", type: 0x0F, section: 4, value: ImageMaker.data + 9), .init(name: "_" + long, type: 0x0F, section: 4, value: ImageMaker.data + 10)]
        let s = try await stage([app, Module(path: "/opt/\(sign)lib/lib\(sign)\u{7}\none.dylib", slide: 0x1_0000_0000, id: 3), Module(path: "/opt/\(long)/\(long).dylib", slide: 0x8000_0000, id: 4)])
        let pane = try pane(s)
        var texts = s.list.rows.flatMap { row in row.cells.flatMap { [$0.text, $0.hint ?? ""] } + [row.spoken] }
        for row in 0..<pane.table.numberOfRows { texts += ProcessLabNamesPane.Column.allCases.map { pane.text(row, $0).text } + [pane.spoken(row)] }
        s.list.selection = Set(s.list.rows.filter { $0.cell(0)?.text.contains("one.dylib") == true }.map(\.id))
        await draw(s)
        XCTAssertTrue(s.files.chosen?.name.contains(sign) == true)
        texts += Self.views(NSTextField.self, in: s.window.contentView).flatMap { [$0.stringValue, $0.toolTip ?? ""] } + [s.window.title]
        for text in texts {
            XCTAssertFalse(text.unicodeScalars.contains { $0.value == 0x202E || $0.value < 0x20 }, String(text.prefix(80)))
            XCTAssertLessThan(text.unicodeScalars.count, 1_200, String(text.prefix(40)))
        }
        XCTAssertTrue(texts.contains { $0.contains("lib\\u{202E}\\u{7}\\u{A}one.dylib") })
        XCTAssertTrue(texts.contains { $0.contains("turned\\u{202E}name") })
        XCTAssertEqual(s.window.title, "Loaded Files")
        XCTAssertEqual("\(try XCTUnwrap(s.files.found))", "ProcessLabNames", "nothing of it can be written out")
    }

    /// The test process's own clipboard, never that of the person.
    private var clipboard: String? { Pasteboard.general.string(forType: .string) }
    private var isConcealed: Bool { Pasteboard.general.types?.contains(NSPasteboard.PasteboardType(ClipboardCapture.concealedMarker)) == true }

    func testEveryCopyIsConcealed() async throws {
        let s = try await stage(), table = try table(s), pane = try pane(s)
        let controller = try XCTUnwrap(table.delegate as? PlainListController)
        addTeardownBlock { @MainActor in _ = Pasteboard.general.clearContents() }
        func press(_ menu: NSMenu, _ title: String) -> String? {
            Pasteboard.general.clearContents()
            (menu.items.first { $0.title == title } as? ProcessMenuItem)?.press()
            return clipboard
        }
        let row = try XCTUnwrap(names(s).firstIndex(of: "libone.dylib")), menu = controller.menu(row: row, column: 0)
        for (title, text) in [("Copy Name", "libone.dylib"), ("Copy Address", "0x180000000"), ("Copy Path", "/opt/lib/libone.dylib")] {
            XCTAssertEqual(press(menu, title), text)
            XCTAssertTrue(isConcealed, title)
        }
        XCTAssertTrue(press(menu, "Copy")?.hasPrefix("libone.dylib\t0x180000000\t") == true)
        XCTAssertTrue(isConcealed)
        XCTAssertTrue(press(menu, "Copy All")?.contains("libtwo.dylib") == true)
        XCTAssertTrue(isConcealed)
        XCTAssertFalse(clipboard?.contains("Others (2)") == true, "a group is no file")
        XCTAssertFalse(menu.items.contains { $0.title.hasPrefix("Save") })
        XCTAssertTrue(table.onSave == nil)
        // Several rows, by the key.
        table.selectRowIndexes([row, row + 1], byExtendingSelection: false)
        Pasteboard.general.clearContents()
        table.onCopy?()
        XCTAssertEqual(clipboard?.split(separator: "\n").count, 2)
        XCTAssertTrue(isConcealed)
        await read(s)           // another file was chosen: its names come first
        for (what, isThere) in [(ProcessLabNames.Part.line, "\t"), (.name, ""), (.address, "0x")] {
            Pasteboard.general.clearContents()
            await s.files.copy([0, 1], what)?.value
            XCTAssertEqual(clipboard?.split(separator: "\n").count, 2)
            XCTAssertTrue(clipboard?.contains(isThere) == true || isThere.isEmpty)
            XCTAssertTrue(isConcealed)
        }
        XCTAssertEqual(pane.menu(row: 0).items.map(\.title), ["Copy", "Copy Name", "Copy Address", "Name This Address\u{2026}", "Used By\u{2026}", "Texts It Uses\u{2026}"])
    }

    /// #3445
    func testAFileShowsItsBytes() async throws {
        let s = try await stage(), controller = try XCTUnwrap(try table(s).delegate as? PlainListController)
        func item() throws -> NSMenuItem {
            try XCTUnwrap(controller.menu(row: try XCTUnwrap(names(s).firstIndex(of: "libtwo.dylib")), column: 0).items.first { $0.title == "Show Bytes" })
        }
        XCTAssertFalse(try item().isEnabled, "nobody can show them")
        s.files.onShowBytes = { s.hands.went.append($0) }
        XCTAssertTrue(try item().isEnabled)
        controller.menu(row: try XCTUnwrap(names(s).firstIndex(of: "libtwo.dylib")), column: 0).items.compactMap { $0 as? ProcessMenuItem }.first { $0.title == "Show Bytes" }?.press()
        XCTAssertEqual(s.hands.went.count, 1)
    }

    func testOnlyAFileThatStandsOnTheDiskIsShownInFinder() async throws {
        let s = try await stage(), controller = try XCTUnwrap(try table(s).delegate as? PlainListController)
        s.hands.disk = [Self.one.path]
        func item(_ name: String) throws -> NSMenuItem {
            let menu = controller.menu(row: try XCTUnwrap(names(s).firstIndex(of: name)), column: 0)
            return try XCTUnwrap(menu.items.first { $0.title == "Show in Finder" })
        }
        XCTAssertFalse(try item("libtwo.dylib").isEnabled)
        let there = try item("libone.dylib")
        XCTAssertTrue(there.isEnabled)
        (there as? ProcessMenuItem)?.press()
        XCTAssertEqual(s.hands.shown.map(\.path), [Self.one.path])
    }

    // MARK: the window

    func testTheWindowOpensFromTheLabOnceAndClosesWithIt() async throws {
        _ = ThemeStore.shared
        let rig = LabSessionRig(), hands = Hands()
        hands.next = NamesRig(Self.all)
        let model = ProcessLabModel(session: rig.session, picker: LabRig([]).picker, icons: ProcessIcons(fetch: { _, _ in nil }), libraries: { _, _ in nil })
        let lab = ProcessLabWindow { model }
        lab.present = { _ in }
        lab.rememberFrame = { _ in }
        lab.isCovered = { _ in false }
        lab.quitting = NotificationCenter()
        lab.makeFiles = { _ in self.make(rig, hands) }
        lab.show()
        addTeardownBlock { @MainActor in lab.close() }
        let press = try event("l", [.command, .option])
        XCTAssertFalse(model.key(press), "no program is open")
        XCTAssertTrue(lab.files == nil)
        await rig.open()
        XCTAssertTrue(model.key(press))
        let first = try XCTUnwrap(lab.files), window = try XCTUnwrap(first.window)
        XCTAssertFalse(window.isRestorable)
        XCTAssertFalse(window.isExcludedFromWindowsMenu)
        XCTAssertEqual(window.title, "Loaded Files")
        model.showFiles()
        XCTAssertTrue(lab.files === first)
        XCTAssertEqual(hands.presented, 2)
        window.contentMinSize = .zero
        AppDelegate.applyThemedWindowSizing([window], scale: 1)
        XCTAssertEqual(window.contentMinSize, NSSize(width: 760, height: 440))
        first.close()
        XCTAssertTrue(lab.files == nil)
        model.showFiles()
        let second = try XCTUnwrap(lab.files)
        XCTAssertFalse(second === first)
        lab.close()
        XCTAssertTrue(lab.files == nil && second.window == nil)
        XCTAssertEqual(hands.ticks.count, 0)
    }

    func testCommandFGoesToTheFilterOfTheTableWithTheKeys() async throws {
        let s = try await stage(), press = try event("f", .command), pane = try pane(s)
        func focused() -> String? { ((s.window.firstResponder as? NSTextView)?.delegate as? NSTextField)?.accessibilityLabel() }
        XCTAssertTrue(s.window.performKeyEquivalent(with: press))
        XCTAssertEqual(focused(), ProcessLabFilesView.filesVoice)
        s.window.makeFirstResponder(pane.table)
        XCTAssertTrue(s.window.performKeyEquivalent(with: press))
        XCTAssertEqual(focused(), ProcessLabFilesView.namesVoice)
    }

    func testAllFitsIntoTheSmallestWindowInEachTextSize() async throws {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for size in [0.85, 1, 1.15] {
            ThemeRuntime.scale = size
            let smallest = ProcessLabFilesView.smallestSize(scale: size), s = try await stage(size: smallest)
            let page = try XCTUnwrap(s.window.contentView), fields = [s.files.filesField?.view, s.files.namesField?.view].compactMap { $0 }
            XCTAssertEqual(page.bounds.width, smallest.width, accuracy: 0.5)
            XCTAssertEqual(page.bounds.height, smallest.height, accuracy: 0.5)
            XCTAssertEqual(fields.count, 2)
            for field in fields { XCTAssertGreaterThan(field.frame.width, 120 * size, "there is room to type") }
            for table in Self.views(PlainListTable.self, in: page) {
                let scroll = try XCTUnwrap(table.enclosingScrollView), frame = scroll.convert(scroll.bounds, to: page)
                XCTAssertGreaterThan(frame.height, 100 * size)
                XCTAssertTrue(page.bounds.insetBy(dx: -0.5, dy: -0.5).contains(frame), "\(frame)")
            }
            s.held.close()
        }
    }

    private var folder: String? {
        ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"]
    }

    func testPictures() async throws {
        guard let dir = folder else { throw XCTSkip("no folder") }
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        for isDark in [true, false] {
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            let look = NSAppearance(named: isDark ? .darkAqua : .aqua)
            NSApp?.appearance = look
            let s = try await stage(size: isDark ? nil : ProcessLabFilesView.smallestSize(scale: ThemeRuntime.scale))
            s.window.appearance = look
            func take(_ name: String) async throws {
                await draw(s)
                let page = try XCTUnwrap(s.window.contentView)
                for view in Self.views(NSView.self, in: page) { view.clipsToBounds = true }
                let picture = try XCTUnwrap(page.bitmapImageRepForCachingDisplay(in: page.bounds))
                page.cacheDisplay(in: page.bounds, to: picture)
                let png = try XCTUnwrap(picture.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(isDark ? "dark" : "light-small").png"))
            }
            try await take("1-files")
            s.list.setOpen(try key(s, "libone.dylib"), true)
            s.files.objectWillChange.send()
            try await take("2-open-row")
            s.files.typed = "e"
            s.files.turn(.imports)
            try await take("3-names-filtered")
            await s.rig.say(.over(MemoryOver(.ended, "The program has ended.")))
            try await take("4-ended")
            s.held.close()
        }
    }
}
