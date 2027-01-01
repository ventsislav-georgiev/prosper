import AppKit
import SwiftUI
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp

/// #3445: the window of the bytes over a made-up program, in a window that is never on screen.
@MainActor
final class ProcessLabBytesTests: XCTestCase {
    private final class Hands { var isCovered = false, now = 100.0, beats: [() -> LabSessionRig.Beat?] = [], program: BytesProgram?, menus: [NSMenu] = [], presented = 0, reduces = true, signs = false
        let names = NamesRig([NamesRig.Module(path: "/Applications/Shop.app/Contents/MacOS/Shop", slide: 0, isMain: true, id: 1),
                              NamesRig.Module(path: "/opt/a/libone.dylib", slide: 0x1_0000_0000, id: 2), NamesRig.Module(path: "/opt/b/libone.dylib", slide: 0x2_0000_0000, id: 3)])
        var own: ProcessLabOwnNames?
    }
    private struct Stage {
        let rig: LabSessionRig, program: BytesProgram, held: ProcessLabBytesWindow, window: NSWindow, hands: Hands
        @MainActor var model: ProcessLabBytes { held.model }
        @MainActor var top: UInt64? { model.view?.place.top }
        @MainActor var chosen: ClosedRange<UInt64>? { model.view?.selection?.range }
    }
    /// A file of 64 KB at 0x10000 0000, a heap, and one part of the file that cannot be read.
    private nonisolated static let code: UInt64 = 0x1_0000_0000, heap: UInt64 = 0x6000_0000_0000, broken: UInt64 = 0x1_0001_0000
    private nonisolated static let libraries = PlaceLibraries([PlaceEntry(name: "Shop", path: "/Applications/Shop.app/Contents/MacOS/Shop", start: code, size: 0x20000, isProgram: true),
                                                   PlaceEntry(name: "libone.dylib", path: "/opt/a/libone.dylib", start: 0x2_0000_0000, size: 0x1000),
                                                   PlaceEntry(name: "libone.dylib", path: "/opt/b/libone.dylib", start: 0x3_0000_0000, size: 0x1000)], number: 1)
    private static func memory() -> [UInt64: [UInt8]] {
        [code: (0..<0x10000).map { UInt8(truncatingIfNeeded: $0 % 200) }, broken: [UInt8](repeating: 1, count: 0x4000), heap: [UInt8](repeating: 0, count: 0x40000)]
    }
    private static func pointer(_ address: UInt64) -> [UInt8] { withUnsafeBytes(of: address.littleEndian) { Array($0) } }

    private func make(_ rig: LabSessionRig, _ hands: Hands, isReal: Bool = false) -> ProcessLabBytesWindow {
        let clock = ProcessLabClock(every: { seconds, body in
            let beat = LabSessionRig.Beat(seconds, true, body)
            hands.beats.append { [weak beat] in beat }
            return beat
        }, once: { LabSessionRig.Beat($0, false, $1) })
        let own = ProcessLabOwnNames(session: rig.session, now: { hands.now }, run: { $0() }, names: { _ in hands.names.names() })
        hands.own = own
        let model = ProcessLabBytes(session: rig.session, libraries: { Self.libraries }, clock: clock, now: { hands.now },
                                    source: { session in isReal ? session.byteSource.map(ProcessLabBytesSource.init) : hands.program }, own: own)
        model.popUp = { menu, _ in hands.menus.append(menu) }
        model.made = { $0.reduceMotion = { hands.reduces } }
        let held = ProcessLabBytesWindow(model)
        held.present = { _ in hands.presented += 1 }
        held.rememberFrame = { _ in }
        held.isCovered = { _ in hands.isCovered }
        return held
    }
    private static func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }
    private func stage(opens: Bool = true, size: NSSize? = nil, _ program: BytesProgram? = nil) async throws -> Stage {
        _ = ThemeStore.shared
        let rig = LabSessionRig(), hands = Hands(), program = program ?? BytesProgram(Self.memory(), bad: [Self.broken])
        hands.program = program
        let held = make(rig, hands)
        held.show()
        let window = try XCTUnwrap(held.window)
        window.setContentSize(size ?? ProcessLabBytesView.usualSize(scale: ThemeRuntime.scale))
        addTeardownBlock { @MainActor in program.go(); held.close() }
        let s = Stage(rig: rig, program: program, held: held, window: window, hands: hands)
        // The occlusion of a window that is nowhere on screen never changes by itself.
        s.model.isVisible = true
        if opens {
            await rig.open()
            await eventually("the bytes are there") { s.model.view != nil }
            await draw(s)
        }
        return s
    }
    private func draw(_ s: Stage) async {
        for _ in 0..<3 {
            s.window.contentView?.layoutSubtreeIfNeeded()
            for view in Self.views(ByteView.self, in: s.window.contentView) {
                view.isCovered = { [hands = s.hands] _ in hands.isCovered }
                view.differentiates = { [hands = s.hands] in hands.signs }
            }
            s.model.view?.ask()
            await s.rig.settle()
        }
        await eventually("read") { s.model.view?.isIdle != false }
    }
    private func eventually(_ what: String, _ isSo: () -> Bool) async {
        let end = ContinuousClock.now + .seconds(30)
        while !isSo(), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(isSo(), what)
    }
    /// The files are read, and what the names ask of the program is answered.
    private func serve(_ s: Stage) async {
        if s.hands.names.waiting > 0 {
            s.hands.names.all()
            s.hands.own?.come()
        }
        if case .values(let spots)? = s.rig.tool.open.first?.ask { await s.rig.answer(.success(.values(spots.map { s.program.peek($0.address, $0.count) }))) }
        await s.rig.settle()
    }
    private func type(_ s: Stage, _ text: String) async {
        s.model.goTo.type(text)
        for _ in 0..<8 { await serve(s) }
    }
    private func enter(_ s: Stage, _ what: String, till isSo: () -> Bool) async {
        s.model.goToTyped()
        let end = ContinuousClock.now + .seconds(30)
        while !isSo(), ContinuousClock.now < end { await serve(s) }
        XCTAssertTrue(isSo(), what)
    }
    /// #3545: what a person asked for is never taken over by a script.
    func testAScriptWaitsForAWayOfThePerson() async throws {
        let s = try await stage(), new: UInt64 = 0x5000_0000, far = Self.heap + 0x2000
        s.program.add(new, [UInt8](repeating: 3, count: 0x4000))
        s.model.show(new)
        XCTAssertEqual(s.model.showForScript(far), ProcessLabScriptWords.onTheWay, "the regions are read again for it")
        await eventually("there") { s.chosen == new...new }
        XCTAssertNil(s.model.showForScript(far), "it has arrived")
        XCTAssertEqual(s.chosen, far...far)

        await type(s, "50000010")
        s.model.goToTyped()
        XCTAssertEqual(s.model.showForScript(far), ProcessLabScriptWords.onTheWay, "the text is worked out")
        let end = ContinuousClock.now + .seconds(30)
        while s.chosen != new + 0x10...new + 0x10, ContinuousClock.now < end { await serve(s) }
        XCTAssertEqual(s.chosen, new + 0x10...new + 0x10)
        await eventually("it is over") { s.model.showForScript(far) == nil }

        await type(s, "no such name")
        s.model.goToTyped()
        XCTAssertEqual(s.model.showForScript(new), ProcessLabScriptWords.onTheWay)
        for _ in 0..<8 { await serve(s) }
        await eventually("a text that leads nowhere holds nothing up") { s.model.showForScript(new) == nil }
    }

    /// #3545: before the first bytes are there.
    func testAScriptDoesNotTakeThePlaceThatAnotherWindowAskedFor() async throws {
        let mine = Self.heap + 0x1000, its = Self.heap + 0x2000
        for isOwn in [true, false] {
            let s = try await stage(opens: false)
            s.rig.session.open(LabSessionRig.program(7))
            await s.rig.settle()
            if isOwn { s.model.show(mine) }
            XCTAssertEqual(s.model.showForScript(its), isOwn ? ProcessLabScriptWords.onTheWay : nil)
            await s.rig.say(.opened)
            await eventually("the bytes are there") { s.model.view != nil && s.chosen != nil }
            XCTAssertEqual(s.chosen, isOwn ? mine...mine : its...its)
        }
    }

    private func go(_ s: Stage, _ text: String, till isSo: () -> Bool) async {
        await type(s, text)
        await enter(s, text, till: isSo)
        await draw(s)
    }

    // MARK: the program

    func testItShowsTheOpenProgramAndSaysWhatItIsNot() async throws {
        let s = try await stage(opens: false)
        await s.rig.settle()
        XCTAssertTrue(s.model.view == nil)
        XCTAssertEqual(s.model.instead, ProcessLabView.none)
        s.rig.session.open(LabSessionRig.program(7))
        await s.rig.settle()
        XCTAssertEqual(s.model.stand, .opening)
        XCTAssertFalse(s.model.instead.isEmpty)
        s.model.show(Self.heap + 0x100)
        await s.rig.say(.opened)
        await eventually("open") { s.chosen != nil }
        XCTAssertEqual(s.chosen, Self.heap + 0x100...Self.heap + 0x100, "what was asked for before it was open")
        XCTAssertEqual(s.model.program, "Shop")
        XCTAssertEqual(s.model.back.map(\.top), [Self.code], "without that it is the start of the program")
        XCTAssertFalse(s.window.isRestorable)
    }

    func testTheBytesOfAnEndedProgramGoAway() async throws {
        let s = try await stage()
        await go(s, "0x600000000100") { s.chosen != nil }
        s.model.addBookmark()
        s.model.find.text = "zzz"
        await s.rig.say(.over(MemoryOver(.ended, "The program has ended.")))
        await draw(s)
        XCTAssertTrue(s.model.view == nil, "no byte is held")
        XCTAssertEqual(s.model.stand, .over)
        XCTAssertTrue(s.model.instead.hasPrefix("The program has ended."), s.model.instead)
        XCTAssertTrue(s.model.back.isEmpty && s.model.forward.isEmpty && s.model.info.isEmpty)
        XCTAssertEqual(Self.views(ByteView.self, in: s.window.contentView).count, 0)
        XCTAssertEqual(s.hands.beats.compactMap { $0() }.count, 0, "no timer")
    }

    func testAnEndThatAReadingFindsFirstIsSaidToo() async throws {
        let s = try await stage()
        s.program.end()
        for beat in s.hands.beats.compactMap({ $0() }) { beat.body() }
        await eventually("gone") { s.model.view == nil }
        XCTAssertEqual(s.model.stand, .over)
        XCTAssertTrue(s.model.instead.contains("ended"))
    }

    // MARK: go to

    func testGoToTakesAddressesSumsNamesAndPointers() async throws {
        let s = try await stage()
        await go(s, "0x600000000000 + 40") { s.chosen?.lowerBound == Self.heap + 0x40 }
        XCTAssertTrue(s.model.info.contains("Region 600000000000 to 60000003FFFF"), s.model.info)
        XCTAssertTrue(s.model.info.contains("read, write"), s.model.info)
        await go(s, "Shop+1234") { s.chosen?.lowerBound == Self.code + 0x1234 }
        XCTAssertTrue(s.model.info.contains("program+1234"), "file and place in it: \(s.model.info)")
        s.program.put(Self.pointer(Self.heap + 0x2000), at: Self.heap + 0x10)
        await go(s, "[0x600000000010]+8") { s.chosen?.lowerBound == Self.heap + 0x2008 }
        await type(s, "libone.dylib")
        XCTAssertEqual(s.model.goTo.rows.count, 2, "both files of this name")
        let place = s.top
        await enter(s, "which of them") { s.model.words?.isWrong == true }
        XCTAssertEqual(s.top, place)
        for text in ["0x12zz", "nofile.dylib+4", "[0x5]"] {
            let before = s.top
            s.model.say("old")
            await type(s, text)
            XCTAssertNil(s.model.message, "typing takes the old words away")
            await enter(s, text) { s.model.words?.isWrong == true }
            XCTAssertEqual(s.top, before)
        }
        s.model.help()
        XCTAssertEqual(s.model.message, AddressWords.hint)
        s.model.help()
        XCTAssertNil(s.model.message)
        XCTAssertEqual(s.program.readsOnMain, 0)
    }

    func testWhereNothingLiesTheViewStays() async throws {
        let s = try await stage()
        await go(s, "0x600000000100") { s.chosen != nil }
        let place = s.model.view?.place, walks = s.program.regionWalks
        await go(s, "0x5000") { s.model.message != nil }
        XCTAssertEqual(s.model.message, "Nothing that can be read lies at 5000. The view stays where it was.")
        XCTAssertEqual(s.model.view?.place, place)
        XCTAssertEqual(s.model.back.count, 1, "no place was remembered")
        XCTAssertEqual(s.program.regionWalks, walks + 1, "it looked anew before it said so")
        s.program.add(0x5000, [1, 2, 3, 4])
        await go(s, "0x5000") { s.chosen?.lowerBound == 0x5000 }
        XCTAssertNil(s.model.message, "memory the program took meanwhile")
    }

    /// A jump that a newer one has ended is answered like a program that is gone. It is not.
    func testASecondJumpDoesNotEndTheProgram() async throws {
        _ = ThemeStore.shared
        let rig = LabSessionRig(), hands = Hands(), held = make(rig, hands, isReal: true)
        held.show()
        let window = try XCTUnwrap(held.window), model = held.model
        addTeardownBlock { @MainActor in held.close() }
        model.isVisible = true
        func serve() async {
            window.contentView?.layoutSubtreeIfNeeded()
            for view in Self.views(ByteView.self, in: window.contentView) {
                view.isCovered = { _ in false }
                view.model.ask()
            }
            if case .values(let spots)? = rig.tool.open.first?.ask { await rig.answer(.success(.values(spots.map { [UInt8](repeating: 0, count: $0.count) }))) }
            await rig.settle()
        }
        await rig.open()
        var end = ContinuousClock.now + .seconds(30)
        while model.view == nil || model.view?.isIdle == false || rig.tool.asked.isEmpty, ContinuousClock.now < end { await serve() }
        let view = try XCTUnwrap(model.view)
        for beat in hands.beats.compactMap({ $0() }) { beat.body() }
        await eventually("the tool owes an answer") { !rig.tool.open.isEmpty }
        model.show(0x5000_0000)
        await rig.settle()
        model.show(0x6000_0000)
        await rig.settle()
        end = ContinuousClock.now + .seconds(30)
        while model.message == nil, model.view != nil, ContinuousClock.now < end { await serve() }
        XCTAssertTrue(model.view === view, "the program is still there")
        XCTAssertEqual(model.stand, .open)
        XCTAssertEqual(model.message, "Nothing that can be read lies at 60000000. The view stays where it was.")
    }

    // MARK: follow, back and forward

    func testFollowGoesOnlyWhereSomethingLies() async throws {
        let s = try await stage()
        s.program.put(Self.pointer(0xA92C_6000_0000_3000), at: Self.heap + 0x100)
        s.program.put(Self.pointer(0x4000), at: Self.heap + 0x108)
        await go(s, "0x600000000100") { s.chosen != nil }
        func item() throws -> NSMenuItem { try XCTUnwrap(ByteViewMenu.menu(try XCTUnwrap(s.model.view)).items.first { $0.title == "Follow Pointer" }) }
        XCTAssertEqual(s.model.target, Self.heap + 0x3000)
        XCTAssertTrue(try item().isEnabled)
        (try item() as? ProcessMenuItem)?.press()
        XCTAssertEqual(s.chosen?.lowerBound, Self.heap + 0x3000)
        XCTAssertTrue(s.model.message?.contains("signature") == true, "it says what it took off")
        s.model.goBack()
        await draw(s)
        s.model.view?.go(to: Self.heap + 0x108...Self.heap + 0x108)
        XCTAssertFalse(try item().isEnabled, "it points to nothing")
        let place = s.model.view?.place
        s.model.follow()
        await eventually("said") { s.model.message != nil }
        XCTAssertEqual(s.model.message, "The eight bytes at 600000000108 point to nothing that can be read.")
        XCTAssertEqual(s.model.view?.place, place)
        // Command-click anywhere in the eight bytes.
        let view = try XCTUnwrap(Self.views(ByteView.self, in: s.window.contentView).first), layout = try XCTUnwrap(s.model.view?.layout)
        let row = try XCTUnwrap(s.model.view.map { layout.row(of: Self.heap + 0x103) - $0.top })
        view.follow(NSPoint(x: view.look.pad + (CGFloat(layout.column(number: 3)) + 0.5) * view.look.advance - view.left, y: view.room.minY + (CGFloat(row) + 0.5) * view.look.rowHeight))
        XCTAssertEqual(s.chosen?.lowerBound, Self.heap + 0x3000)
        await go(s, "0x100010000") { s.chosen?.lowerBound == Self.broken }
        s.model.follow()
        XCTAssertTrue(s.model.message?.contains("no eight bytes") == true, s.model.message ?? "")
    }

    func testBackAndForwardBringThePlaceAndTheSelection() async throws {
        let s = try await stage()
        await go(s, "0x600000000100") { s.chosen != nil }
        s.model.view?.select(Self.heap + 0x100, extending: false)
        s.model.view?.select(Self.heap + 0x10F, extending: true)
        let old = s.model.view?.place
        XCTAssertEqual(s.chosen, Self.heap + 0x100...Self.heap + 0x10F)
        await go(s, "0x600000020000") { s.chosen?.lowerBound == Self.heap + 0x20000 }
        let new = s.model.view?.place
        s.model.goBack()
        XCTAssertEqual(s.chosen, Self.heap + 0x100...Self.heap + 0x10F, "with what was chosen")
        XCTAssertEqual(s.model.view?.place, old)
        s.model.goForward()
        XCTAssertEqual(s.model.view?.place, new)
        XCTAssertTrue(s.model.forward.isEmpty)
        s.model.goBack()
        await go(s, "0x600000030000") { s.chosen?.lowerBound == Self.heap + 0x30000 }
        XCTAssertTrue(s.model.forward.isEmpty, "a new way has no forward")
        for step in 0..<130 { s.model.show(Self.heap + UInt64(step) * 0x400) }
        XCTAssertEqual(s.model.back.count, 100)
        for _ in 0..<200 { s.model.goBack() }
        XCTAssertEqual(s.model.forward.count, 100)
    }

    /// The next step of the undo is one of its own, as with the next event of the app.
    private func end(_ s: Stage) { if s.window.undoManager?.groupingLevel ?? 0 > 0 { RunLoop.main.run(mode: .default, before: Date()) } }

    // MARK: bookmarks

    func testBookmarksKeepTheFileAndCanBeUndone() async throws {
        let s = try await stage(), marks = s.model.marks
        await go(s, "Shop+1234") { s.chosen != nil }
        s.model.addBookmark()
        XCTAssertEqual(marks.all.map(\.place.base), [.library(.program)], "file and place in it, not the address")
        XCTAssertEqual(marks.naming, marks.all.first?.id)
        marks.name = "  Start of all  "
        marks.endNaming(true)
        XCTAssertEqual(marks.all.map(\.name), ["Start of all"])
        await go(s, "0x600000000100") { s.chosen?.lowerBound == Self.heap + 0x100 }
        s.model.addBookmark()
        marks.endNaming(false)
        XCTAssertEqual(marks.all.last?.place, .address(Self.heap + 0x100))
        let menu = marks.menu(s.model)
        XCTAssertEqual(menu.items.map(\.title), ["Add Bookmark", "Undo", "", "Start of all", marks.all.last?.name ?? "?", "", "Rename", "Delete"])
        (menu.items.first { $0.title == "Start of all" } as? ProcessMenuItem)?.press()
        XCTAssertEqual(s.chosen?.lowerBound, Self.code + 0x1234)
        end(s)
        (menu.items.last?.submenu?.items.first as? ProcessMenuItem)?.press()
        XCTAssertEqual(marks.all.count, 1)
        end(s)
        XCTAssertTrue(s.model.key(try key("z", .command), isTyping: false))
        XCTAssertEqual(marks.all.map(\.name).first, "Start of all", "deleting is undone")
        XCTAssertFalse(s.model.key(try key("z", .command), isTyping: true), "the text has its own")
        s.held.close()
        XCTAssertTrue(marks.all.isEmpty && !marks.canUndo)
    }

    // MARK: find

    func testFindGoesFromHitToHitAndAround() async throws {
        let s = try await stage(), find = s.model.find
        s.program.put(Array("Needle".utf8), at: Self.heap + 0x100)
        s.program.put(Array("needle".utf8), at: Self.heap + 0x3FFFE - 0x10)
        await go(s, "0x600000000000") { s.chosen != nil }
        find.text = "needle"
        func look(_ way: ByteFind.Way) async {
            s.model.look(for: way)
            await eventually("found") { find.phase == .idle && find.words != nil }
        }
        await look(.next)
        XCTAssertEqual(s.chosen, Self.heap + 0x100...Self.heap + 0x105, "all of it is chosen")
        XCTAssertEqual(find.words, "Found at 600000000100.")
        await look(.next)
        XCTAssertEqual(s.chosen?.lowerBound, Self.heap + 0x3FFEE)
        await look(.next)
        XCTAssertEqual(s.chosen?.lowerBound, Self.heap + 0x100)
        XCTAssertTrue(find.words?.contains(ProcessLabBytesFind.around) == true, find.words ?? "")
        await look(.back)
        XCTAssertEqual(s.chosen?.lowerBound, Self.heap + 0x3FFEE)
        find.matchesCase = true
        await look(.back)
        XCTAssertEqual(s.chosen?.lowerBound, Self.heap + 0x3FFEE, "the only one with this case, around again")
        find.text = "nowhere"
        await look(.next)
        XCTAssertTrue(find.words?.hasPrefix("Not found.") == true)
        (find.kind, find.text) = (.bytes, "xx")
        s.model.look(for: .next)
        XCTAssertEqual(find.phase, .idle, "what cannot be looked for is said at once")
        XCTAssertFalse((find.words ?? "").isEmpty)
        XCTAssertEqual(s.program.readsOnMain, 0)
        XCTAssertTrue(s.rig.tool.asked.isEmpty, "nothing of the search of the lab")
    }

    func testFindRestsCoveredStopsAndEndsWithTheProgram() async throws {
        let s = try await stage(), find = s.model.find
        await go(s, "0x600000000000") { s.chosen != nil }
        s.program.put([9, 9, 9, 9], at: Self.heap + 0x3F000)
        (find.kind, find.text) = (.bytes, "09 09 09 09")
        s.hands.isCovered = true        // the view reads nothing now
        s.program.hold()
        s.model.look(for: .next)
        await eventually("reads") { s.program.waiting == 1 }
        s.model.isVisible = false
        s.program.go()
        await s.rig.settle()
        let reads = s.program.reads.count
        XCTAssertEqual(find.phase, .running)
        XCTAssertEqual(s.chosen?.lowerBound, Self.heap, "covered, it does not go on")
        s.model.isVisible = true
        await eventually("goes on") { find.phase == .idle }
        XCTAssertEqual(s.chosen?.lowerBound, Self.heap + 0x3F000, "the piece that was given up is read again")
        XCTAssertGreaterThan(s.program.reads.count, reads)
        s.program.hold()
        s.model.look(for: .next)
        await eventually("reads") { s.program.waiting == 1 }
        find.stop()
        XCTAssertEqual(find.words, "Stopped.")
        s.program.go()
        await s.rig.settle()
        XCTAssertEqual(find.words, "Stopped.", "the late answer changes nothing")
        s.program.hold()
        s.model.look(for: .next)
        await eventually("reads") { s.program.waiting == 1 }
        s.program.end()
        s.program.go()
        await eventually("ended") { s.model.view == nil }
        XCTAssertEqual(find.phase, .idle)
        XCTAssertEqual(s.model.stand, .over)
    }

    func testFindAsksAtItsLimit() async {
        let find = ProcessLabBytesFind(locale: ByteFindTests.en, now: { 1 }, limit: 0x20000), program = BytesProgram([Self.heap: [UInt8](repeating: 0, count: 0x40000)])
        program.put([7, 7], at: Self.heap + 0x30000)
        var hits: [ClosedRange<UInt64>] = []
        find.onHit = { hits.append($0) }
        find.begin(program)
        find.isVisible = true
        (find.kind, find.text) = (.bytes, "07 07")
        find.prepare(.next) { await program.regions().map { ($0, Self.heap) } }
        await eventually("asks") { find.phase == .asks }
        let looked = program.reads.flatMap { $0 }.map { $0.address + UInt64($0.count) }.max() ?? 0
        XCTAssertLessThanOrEqual(looked, Self.heap + 0x20002, "no further than its limit")
        XCTAssertEqual(hits, [])
        XCTAssertTrue(find.words?.contains("Go on?") == true)
        find.goOn()
        await eventually("found") { !hits.isEmpty }
        XCTAssertEqual(hits, [Self.heap + 0x30000...Self.heap + 0x30001])
        find.end()
    }

    // MARK: the way to the tool

    func testTheSourceReadsPagesAndRegionsAndKnowsTheEnd() async throws {
        let rig = LabSessionRig(keepsRegions: true)
        XCTAssertTrue(rig.session.byteSource == nil)
        await rig.open()
        let source = ProcessLabBytesSource(try XCTUnwrap(rig.session.byteSource))
        let read = Task { await source.read(0x1FF0...0x200F) }
        await eventually("asked") { !rig.tool.open.isEmpty }
        XCTAssertEqual(rig.tool.open.first?.ask, .values([MemorySpot(address: 0x1FF0, count: 16), MemorySpot(address: 0x2000, count: 16)]), "cut where a page ends")
        await rig.answer(.success(.values([nil, [UInt8](repeating: 0, count: 16)])))
        let seen = await read.value
        XCTAssertEqual(seen?[0x1FFF], .hole, "not 00")
        XCTAssertEqual(seen?[0x2000], .value(0))
        let walk = Task { await source.regions() }
        await eventually("asked") { !rig.tool.open.isEmpty }
        XCTAssertEqual(rig.tool.open.first?.ask, .regions(.all, from: 0))
        await rig.answer(.success(.regions(MachMap(regions: [ByteFindTests.region(0x1000, 0x1000)], isWhole: true), bytes: 0x2000, count: 2)))
        await eventually("asked") { !rig.tool.open.isEmpty }
        XCTAssertEqual(rig.tool.open.first?.ask, .regions(.all, from: 1))
        await rig.answer(.success(.regions(MachMap(regions: [ByteFindTests.region(0x4000, 0x1000)], isWhole: true), bytes: 0x2000, count: 2)))
        let regions = await walk.value
        XCTAssertEqual(regions?.all.map(\.memory.start), [0x1000, 0x4000])
        let broken = Task { await source.regions() }
        await eventually("asked") { !rig.tool.open.isEmpty }
        await rig.answer(.failure(.unreadable))
        let none = await broken.value
        XCTAssertEqual(none?.isWhole, false, "a walk that fails is no end")
        let last = Task { await source.read(0x2000...0x200F) }
        await eventually("asked") { !rig.tool.open.isEmpty }
        await rig.say(.over(MemoryOver(.ended, "The program has ended.")))
        let gone = await last.value
        XCTAssertTrue(gone == nil, "nobody waits for a program that has ended")
        XCTAssertTrue(rig.session.byteSource == nil)
        XCTAssertEqual(rig.tool.mostOpen, 1)
    }

    // MARK: ways in, keys, look

    private func key(_ letter: String, _ held: NSEvent.ModifierFlags) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: held, timestamp: 0, windowNumber: 0, context: nil, characters: letter,
                                       charactersIgnoringModifiers: letter, isARepeat: false, keyCode: 0))
    }

    func testTheKeys() async throws {
        let s = try await stage()
        await go(s, "0x600000000100") { s.chosen != nil }
        XCTAssertTrue(s.model.key(try key("[", .command), isTyping: true))
        XCTAssertEqual(s.top, Self.code)
        XCTAssertTrue(s.model.key(try key("]", .command), isTyping: false))
        XCTAssertEqual(s.chosen?.lowerBound, Self.heap + 0x100)
        for (letter, voice) in [("l", ProcessLabBytesView.goVoice), ("f", ProcessLabBytesView.findVoice)] {
            XCTAssertTrue(s.model.key(try key(letter, .command), isTyping: false))
            let editor = try XCTUnwrap(s.window.firstResponder as? NSTextView)
            XCTAssertEqual((editor.delegate as? NSTextField)?.accessibilityLabel(), voice)
        }
        XCTAssertTrue(s.model.key(try key("d", .command), isTyping: false))
        XCTAssertEqual(s.model.marks.all.count, 1)
        for other in ["c", "a", "w", "q"] { XCTAssertFalse(s.model.key(try key(other, .command), isTyping: false), other) }
        XCTAssertFalse(s.model.key(try key("[", [.command, .option]), isTyping: false))
    }

    func testTheLabOpensItAtAnAddress() async throws {
        _ = ThemeStore.shared
        let rig = LabSessionRig(), hands = Hands()
        hands.program = BytesProgram(Self.memory())
        let model = ProcessLabModel(session: rig.session, picker: LabRig([]).picker, libraries: { _, _ in Self.libraries }), lab = ProcessLabWindow { model }
        lab.present = { _ in }
        lab.rememberFrame = { _ in }
        lab.isCovered = { _ in false }
        lab.makeBytes = { _ in self.make(rig, hands) }
        lab.show()
        addTeardownBlock { @MainActor in lab.close() }
        XCTAssertFalse(model.key(try key("b", [.command, .option])), "no program is open")
        XCTAssertTrue(lab.bytes == nil)
        await rig.open()
        XCTAssertTrue(model.key(try key("b", [.command, .option])))
        let first = try XCTUnwrap(lab.bytes)
        await eventually("open") { first.model.view != nil }
        model.showBytes(Self.heap + 0x40)
        XCTAssertTrue(lab.bytes === first, "one window")
        XCTAssertEqual(hands.presented, 2)
        XCTAssertEqual(first.model.view?.selection?.range.lowerBound, Self.heap + 0x40)
        model.kept.onShowBytes?(Self.heap + 0x80)
        XCTAssertEqual(first.model.view?.selection?.range.lowerBound, Self.heap + 0x80)
        var structures: [UInt64] = []
        model.showStructures = { addresses, _ in structures += addresses }
        first.model.showStructure = { model.showStructures([$0], false) }
        first.model.view?.onStructure?(Self.heap + 0x80)
        XCTAssertEqual(structures, [Self.heap + 0x80], "#3453")
        first.close()
        XCTAssertTrue(lab.bytes == nil)
        XCTAssertTrue(first.model.view == nil, "closed, it lets the bytes go")
        model.showBytes(nil)
        let second = try XCTUnwrap(lab.bytes)
        lab.close()
        XCTAssertTrue(second.window == nil, "it closes with the lab")
    }

    func testAllFitsAndIsOnlyThereWhenItCanBeUsed() async throws {
        for scale in [1.0, 1.4] as [CGFloat] {
            let old = ThemeRuntime.scale
            _ = ThemeStore.shared
            ThemeRuntime.scale = scale
            defer { ThemeRuntime.scale = old }
            let s = try await stage(size: ProcessLabBytesView.smallestSize(scale: scale))
            s.model.find.text = "needle"
            s.model.look(for: .next)
            await eventually("told") { s.model.find.phase == .idle }
            s.model.addBookmark()
            s.model.help()
            s.model.showRegions = {}
            await draw(s)
            let page = try XCTUnwrap(s.window.contentView), fitting = page.fittingSize
            XCTAssertLessThanOrEqual(fitting.width, page.bounds.width + 0.5, "\(scale)")
            for field in Self.views(NSTextField.self, in: page) where field.isEditable {
                let frame = field.convert(field.bounds, to: page)
                XCTAssertTrue(page.bounds.insetBy(dx: -0.5, dy: -0.5).contains(frame), "\(frame)")
                XCTAssertGreaterThan(frame.width, 60 * scale, field.accessibilityLabel() ?? "")
            }
            XCTAssertGreaterThan(Self.views(ByteView.self, in: page).first?.bounds.height ?? 0, 100)
            s.held.close()
        }
    }

    /// What a second of the window costs: printed for the report, nothing is asked of the number.
    func testWhatASecondCosts() async throws {
        let s = try await stage(), reads = s.program.reads.count
        func time() -> Double { var now = timespec(); clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &now); return Double(now.tv_sec) + Double(now.tv_nsec) / 1e9 }
        let start = time()
        for beat in 0..<50 {
            s.program.put([UInt8(beat + 1)], at: Self.code + 0x20)
            s.hands.now += 0.1
            for one in s.hands.beats.compactMap({ $0() }) { one.body() }
            await eventually("read") { s.model.view?.isIdle != false }
            s.window.contentView?.displayIfNeeded()
        }
        let used = (time() - start) / 5
        print("COST live, a byte changes each time: \(Int(used * 1_000)) ms of one core a second, \((s.program.reads.count - reads) / 5) readings a second")
        XCTAssertEqual(s.program.reads.count, reads + 50)
        s.hands.isCovered = true
        for one in s.hands.beats.compactMap({ $0() }) { one.body() }
        XCTAssertEqual(s.hands.beats.compactMap { $0() }.count, 0, "at rest: no timer")
    }

    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"]
        else { throw XCTSkip("no folder") }
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        for isDark in [true, false] {
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            let look = NSAppearance(named: isDark ? .darkAqua : .aqua)
            NSApp?.appearance = look
            let s = try await stage(size: isDark ? nil : ProcessLabBytesView.smallestSize(scale: ThemeRuntime.scale))
            s.window.appearance = look
            func take(_ name: String) async throws {
                await draw(s)
                let page = try XCTUnwrap(s.window.contentView)
                for view in Self.views(NSView.self, in: page) { view.clipsToBounds = true }
                let picture = try XCTUnwrap(page.bitmapImageRepForCachingDisplay(in: page.bounds))
                page.cacheDisplay(in: page.bounds, to: picture)
                let png = try XCTUnwrap(picture.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("bytes-\(name)-\(isDark ? "dark" : "light-small").png"))
            }
            s.hands.reduces = false
            await go(s, "Shop+FF80") { s.chosen != nil }
            func change(_ start: Int) async {
                for place in stride(from: start, to: 0x60, by: 7) { s.program.put([UInt8(0xA0 + place % 16)], at: Self.code + 0xFF90 + UInt64(place)) }
                for beat in s.hands.beats.compactMap({ $0() }) { beat.body() }
                await draw(s)
            }
            await change(0)
            s.hands.now += 1
            await change(3)
            s.hands.signs = !isDark
            try await take("1-changed-and-unreadable")
            s.model.addBookmark()
            s.model.find.text = "nowhere"
            s.model.look(for: .next)
            await eventually("told") { s.model.find.phase == .idle }
            s.model.help()
            try await take("2-help-name-find")
            await s.rig.say(.over(MemoryOver(.ended, "The program has ended.")))
            try await take("3-ended")
            s.held.close()
        }
    }
}
