import AppKit
@testable import InstructionLines
import SwiftUI
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp

/// #3504: notes of a person beside the lines of code, over a made-up program. No window is on screen.
@MainActor
final class ProcessLabCodeNotesTests: XCTestCase {
    private final class Hands {
        var copied: [String] = [], spoken: [String] = [], widths: [[String: Double]] = [], asked: [UInt64] = []
    }
    private struct Stage {
        let rig: LabSessionRig, names: NamesRig, program: BytesProgram, own: ProcessLabOwnNames, held: ProcessLabCodeWindow, window: NSWindow, hands: Hands
        @MainActor var model: ProcessLabCode { held.model }
        /// What stands beside the line at this address.
        @MainActor func note(_ address: UInt64) -> String? {
            guard let at = model.lines.firstIndex(where: { $0.address == address }), model.notes.indices.contains(at) else { return nil }
            return model.notes[at]
        }
    }
    private nonisolated static let base = ImageMaker.base, start = base + 0x400, heap: UInt64 = 0x6000_0000_0000
    private static let build = UUID(uuid: (1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1)), otherBuild = UUID(uuid: (9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9))

    private func stage(widths: [String: Double] = [:], size: NSSize? = nil) async throws -> Stage {
        _ = ThemeStore.shared
        let rig = LabSessionRig(), hands = Hands()
        let names = NamesRig([NamesRig.Module(path: "/Applications/Shop.app/Contents/MacOS/Shop", slide: 0, isMain: true, id: 1)])
        // At the start: a loop, a call, a value, a jump far away, a return; the rest does nothing.
        let words: [UInt32] = [LineRig.nop, LineRig.nop, 0x54FF_FFE1, 0x9400_001D, 0x5800_0080, 0x1400_0BFB, 0xD65F_03C0]
        let nops = LineRig.arm([UInt32](repeating: LineRig.nop, count: 0x1000)), code = Array(nops.prefix(0x400)) + LineRig.arm(words)
        let program = BytesProgram([Self.base: code + nops.dropFirst(code.count), Self.heap: nops], bad: [])
        let own = ProcessLabOwnNames(session: rig.session, now: { 100 }, run: { $0() }, names: { _ in names.names() })
        let model = ProcessLabCode(session: rig.session, own: own, clock: ProcessLabClock(every: { LabSessionRig.Beat($0, true, $1) }, once: { LabSessionRig.Beat($0, false, $1) }),
                                   widths: widths, keepWidths: { hands.widths.append($0) }, run: { $0() }, source: { _ in program }, names: { _ in names.names() })
        model.put = { hands.copied.append($0) }
        model.clipboardTurn = { 0 }
        model.speak = { hands.spoken.append($0) }
        model.popUp = { _, _ in }
        model.noteSheet = { hands.asked.append($0) }
        let held = ProcessLabCodeWindow(model)
        (held.present, held.rememberFrame, held.isCovered) = ({ _ in }, { _ in }, { _ in false })
        held.show()
        let window = try XCTUnwrap(held.window)
        window.setContentSize(size ?? ProcessLabCodeView.usualSize(scale: ThemeRuntime.scale))
        own.set(.lab, isVisible: true)
        own.set(.names, isVisible: true)
        addTeardownBlock { @MainActor in
            program.go()
            held.close()
            own.close()
        }
        let s = Stage(rig: rig, names: names, program: program, own: own, held: held, window: window, hands: hands)
        await rig.open()
        await eventually(s, "the lines are there, and the place of a name can be told") {
            if case .title? = model.rows.first { model.lines.contains { $0.address == Self.start } && model.isIdle && own.names.mark(at: Self.start) == .fixed } else { false }
        }
        return s
    }
    private func eventually(_ s: Stage, _ what: String, line: UInt = #line, _ isSo: () -> Bool) async {
        let end = ContinuousClock.now + .seconds(30)
        repeat {
            s.window.contentView?.layoutSubtreeIfNeeded()
            if s.names.waiting > 0 {
                s.names.all()
                s.model.namesCame()
                s.own.come()
            }
            await s.rig.settle()
            if isSo() { return }
            try? await Task.sleep(for: .milliseconds(2))
        } while ContinuousClock.now < end
        XCTFail(what, line: line)
    }
    private func write(_ s: Stage, _ note: String, at address: UInt64, name: String = "", line: UInt = #line) async {
        let why = await s.own.add(name, at: address, note: note)
        XCTAssertNil(why, line: line)
        await eventually(s, "the note is there", line: line) { s.own.names.noteID(at: address) != nil && s.model.isIdle }
    }
    private static func find<V: NSView>(_ type: V.Type, in view: NSView?) -> V? {
        guard let view else { return nil }
        return (view as? V) ?? view.subviews.lazy.compactMap { find(type, in: $0) }.first
    }
    private func pane(_ s: Stage) throws -> ProcessLabCodePane { try XCTUnwrap(Self.find(ProcessLabCodePane.self, in: s.window.contentView)) }
    private func choose(_ s: Stage, _ address: UInt64) throws { s.model.select(try XCTUnwrap(s.model.lines.first { $0.address == address })) }
    private func key(_ text: String, _ held: NSEvent.ModifierFlags = .command) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: held, timestamp: 0, windowNumber: 0, context: nil, characters: text,
                                       charactersIgnoringModifiers: text, isARepeat: false, keyCode: 41))
    }
    /// The names of a list that came from somewhere.
    private func book(_ s: Stage, _ names: String) throws -> ProcessLabOwnNames.Book {
        let file = try KeptFile(reading: Array(#"{"format": "Process Lab list", "version": 1, "rows": [], "names": [\#(names)]}"#.utf8))
        return ProcessLabOwnNames.Book(file, first: s.own.reserve())
    }
    private func picture(_ view: NSView) throws -> NSBitmapImageRep {
        let picture = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: picture)
        return picture
    }

    // MARK: the column

    func testANoteStandsBesideItsLineWithAndWithoutAName() async throws {
        let s = try await stage(), pane = try pane(s), label = s.model.labels.dropFirst(3).first
        await write(s, "counts the coins\nsecond line", at: Self.base + 0x40C)
        await write(s, "where it is paid", at: Self.base + 0x410, name: "pay")
        await eventually(s, "both are seen") { s.note(Self.base + 0x410) != nil }
        XCTAssertEqual(s.model.notes.count, s.model.shownLines)
        XCTAssertEqual(s.note(Self.base + 0x40C), "counts the coins", "the first line alone")
        XCTAssertEqual(s.note(Self.base + 0x410), "where it is paid")
        XCTAssertEqual(s.model.notes.compactMap { $0 }.count, 2, "no other line has one")
        XCTAssertEqual(s.model.labels.dropFirst(3).first, label, "a note is no name")
        XCTAssertEqual(s.model.labels.dropFirst(4).first, "pay", "the name stays where it stood")
        XCTAssertFalse(s.model.rows.contains { if case .note = $0 { true } else { false } }, "above a line only at the start of a function")
        // The whole note is in the tip.
        XCTAssertEqual(Set(pane.tips.values), [Self.base + 0x40C, Self.base + 0x410])
        let tag = try XCTUnwrap(pane.tips.first { $0.value == Self.base + 0x40C }?.key)
        XCTAssertEqual(pane.view(pane, stringForToolTip: tag, point: .zero, userData: nil), "counts the coins\nsecond line")
    }

    func testLinesOfANoteStandAboveAFunction() async throws {
        let s = try await stage(), function = Self.base + 0x440
        await write(s, "one", at: Self.start)
        await eventually(s, "seen") { s.note(Self.start) == "one" }
        XCTAssertEqual(s.model.rows.dropFirst().first, .line(0), "one line needs no row of its own")
        await write(s, "a\n\nb\nc\nd", at: function)
        await eventually(s, "seen") { s.note(function) == "a" }
        let line = try XCTUnwrap(s.model.lines.firstIndex { $0.address == function }), row = try XCTUnwrap(s.model.rows.firstIndex(of: .line(line)))
        XCTAssertEqual(Array(s.model.rows.prefix(row).suffix(3)), [.note("a"), .note("b"), .note("c \u{2026}")], "three at most")
        XCTAssertEqual(s.model.spoken(row - 1), "Note: c \u{2026}")
        // The end of the function is still on screen, though the note takes rows.
        try choose(s, function)
        s.model.functionEnd()
        await eventually(s, "its end is on screen") { s.model.isIdle && s.model.lines.prefix(s.model.shownLines).contains { $0.address == Self.base + 0x47C } }
        s.model.showsNotes = false
        XCTAssertFalse(s.model.rows.contains { if case .note = $0 { true } else { false } })
    }

    func testItSpeaksTheNote() async throws {
        let s = try await stage(), pane = try pane(s), plain = try XCTUnwrap(s.model.lines.dropFirst().first).spoken
        await write(s, "the loop\nbegins", at: Self.base + 0x404)
        await eventually(s, "seen") { s.note(Self.base + 0x404) != nil }
        try choose(s, Self.base + 0x404)
        XCTAssertEqual(s.hands.spoken, [plain + ", note: the loop begins"])
        let said = (pane.accessibilityChildren() ?? []).compactMap { ($0 as? NSAccessibilityElement)?.accessibilityLabel() }
        XCTAssertEqual(said.filter { $0.contains("note: ") }, [plain + ", note: the loop begins"])
        s.model.showsNotes = false
        try choose(s, Self.base + 0x404)
        XCTAssertEqual(s.hands.spoken.last, plain, "hidden, it is not told")
    }

    func testAForeignNoteIsCleanAndStaysInItsPlace() async throws {
        let s = try await stage(), pane = try pane(s), address = Self.base + 0x40C
        await eventually(s, "quiet") { s.model.isIdle && s.own.isSettled }
        let before = try picture(pane), cell = pane.frame(of: .note), row = pane.room.minY + 4 * pane.look.rowHeight
        let marks = String(repeating: "\\u0301\\u0323", count: 200), long = String(repeating: "word ", count: 300)
        s.own.take(try book(s, #"{"note": "\u202Eevil\u0007 e\#(marks) \#(long)\nmore", "place": "program+40C", "build": "\#(Self.build.uuidString)"}"#))
        await eventually(s, "seen") { s.note(address) != nil && s.model.isIdle && s.own.isSettled }
        let shown = try XCTUnwrap(s.note(address))
        XCTAssertTrue(shown.hasPrefix("\\u{202E}evil\\u{7} "), "signs that are not seen are written out")
        XCTAssertFalse(shown.contains("\n"))
        XCTAssertLessThanOrEqual(shown.unicodeScalars.count, ProcessLabCode.mostOfANote + 1)
        let after = try picture(pane), scale = CGFloat(after.pixelsWide) / pane.bounds.width
        XCTAssertEqual(after.pixelsWide, before.pixelsWide)
        let inside = NSRect(x: cell.minX * scale, y: row * scale, width: cell.width * scale, height: pane.look.rowHeight * scale)
        var outside = 0, changed = 0
        for y in stride(from: Int(pane.room.minY * scale), to: after.pixelsHigh, by: 2) {
            for x in stride(from: 0, to: Int(pane.room.maxX * scale), by: 2) where after.colorAt(x: x, y: y) != before.colorAt(x: x, y: y) {
                if inside.contains(NSPoint(x: x, y: y)) { changed += 1 } else { outside += 1 }
            }
        }
        XCTAssertGreaterThan(changed, 10, "it is drawn")
        XCTAssertEqual(outside, 0, "and nowhere but in its cell")
    }

    func testWidthAndHidingAreKept() async throws {
        let s = try await stage(), pane = try pane(s)
        await write(s, "here", at: Self.base + 0x404)
        await eventually(s, "seen") { s.note(Self.base + 0x404) != nil }
        let before = pane.frame(of: .note), code = pane.frame(of: .code)
        XCTAssertEqual(before.maxX, pane.room.maxX, accuracy: 0.5)
        XCTAssertEqual(before.minX, pane.frame(of: .hint).maxX, accuracy: 0.5)
        pane.press(NSPoint(x: before.minX, y: 4))
        pane.pull(to: NSPoint(x: before.minX + 30, y: 4))
        pane.letGo()
        XCTAssertEqual(pane.frame(of: .note).width, before.width - 30, accuracy: 0.5, "its edge is at its left")
        XCTAssertEqual(pane.frame(of: .code), code)
        XCTAssertEqual(s.hands.widths.last?.keys.sorted(), ["Note"])
        pane.press(NSPoint(x: pane.frame(of: .note).minX, y: 4))
        pane.pull(to: NSPoint(x: 0, y: 4))
        pane.letGo()
        XCTAssertGreaterThan(pane.frame(of: .hint).width, 50, "the hint keeps its room")
        let item = try XCTUnwrap(pane.menu(at: NSPoint(x: before.midX, y: 4)).items.first as? ProcessMenuItem)
        XCTAssertEqual([item.title, item.state == .on ? "on" : "off"], ["Show Notes", "on"])
        item.press()
        XCTAssertFalse(s.model.showsNotes)
        XCTAssertEqual(pane.frame(of: .note).width, 0)
        XCTAssertEqual(pane.frame(of: .hint).maxX, pane.room.maxX, accuracy: 0.5)
        XCTAssertTrue(s.model.notes.isEmpty && pane.tips.isEmpty)
        let kept = try XCTUnwrap(s.hands.widths.last)
        XCTAssertTrue(kept.values.allSatisfy { $0.isFinite && $0 > 0 }, "the setting drops others")
        let again = try await stage(widths: kept)
        XCTAssertFalse(again.model.showsNotes, "the next window has it so")
        again.model.showsNotes = true
        XCTAssertEqual(again.hands.widths.last?[ProcessLabCode.hidesNotes], nil)
    }

    func testAtTheSmallestSizeBothHaveRoom() async throws {
        let s = try await stage(size: ProcessLabCodeView.smallestSize(scale: ThemeRuntime.scale)), pane = try pane(s)
        XCTAssertGreaterThanOrEqual(pane.frame(of: .note).width, sz(60))
        XCTAssertGreaterThanOrEqual(pane.frame(of: .hint).width, sz(60) - 0.5)
        XCTAssertGreaterThanOrEqual(pane.frame(of: .hint).minX, pane.gutter.maxX)
    }

    // MARK: writing

    func testDoubleClickKeyAndMenuOpenTheSheet() async throws {
        let s = try await stage(), pane = try pane(s), at = Self.base + 0x404, y = pane.look.rowHeight * 3.5
        XCTAssertTrue(s.model.key(try key(";")))
        XCTAssertEqual(s.model.message, ProcessLabCode.noLine)
        pane.press(NSPoint(x: pane.frame(of: .note).midX, y: y), clicks: 2)
        XCTAssertEqual(s.hands.asked, [at])
        XCTAssertEqual(s.model.chosen?.address, at, "and it is no way to another line")
        XCTAssertTrue(s.model.key(try key(";")))
        XCTAssertEqual(s.hands.asked, [at, at])
        XCTAssertFalse(s.model.key(try key(";", [.command, .shift])))
        func item(_ title: String) -> ProcessMenuItem? { ProcessLabCodeMenu.menu(s.model).items.first { $0.title == title } as? ProcessMenuItem }
        let item1 = try XCTUnwrap(item("Write a Note\u{2026}"))
        XCTAssertEqual(item1.keyEquivalent, ";")
        XCTAssertTrue(item1.isEnabled)
        item1.press()
        XCTAssertEqual(s.hands.asked, [at, at, at])
        await write(s, "here", at: at)
        await eventually(s, "seen") { s.note(at) != nil }
        XCTAssertNotNil(item("Edit Note\u{2026}"))
        XCTAssertNil(item("Write a Note\u{2026}"))
        XCTAssertEqual(ProcessLabKeyOwners.ofLab.filter { $0.keys == "cmd+;" }.map(\.name), ["Write a Note"])
        // Over: nothing can be written any more.
        s.program.end()
        s.model.show(Self.heap)
        await eventually(s, "over") { s.model.isOld }
        s.model.writeNote()
        XCTAssertEqual(s.hands.asked.count, 3)
        XCTAssertEqual(s.model.message, ProcessLabCode.ended)
    }

    func testTheSheetWritesChangesAndDeletes() async throws {
        let s = try await stage(), at = Self.base + 0x404
        let sheet = try XCTUnwrap(s.own.noteSheet(for: at) as? ProcessLabNameWindow), form = sheet.form
        XCTAssertEqual([form.title, form.name, form.note], ["Write a Note", "", ""], "no name is proposed")
        XCTAssertNil(form.about)
        sheet.contentView?.layoutSubtreeIfNeeded()
        let text = try XCTUnwrap(Self.find(NSTextView.self, in: sheet.contentView))
        await eventually(s, "the cursor is in the note") { sheet.firstResponder === text }
        text.insertText("one", replacementRange: text.selectedRange())
        text.doCommand(by: #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)))
        text.insertText("two", replacementRange: text.selectedRange())
        XCTAssertEqual(form.note, "one\ntwo", "Option-Return begins a line")
        text.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        await eventually(s, "Return keeps") { s.note(at) == "one" }
        XCTAssertEqual(form.note, "one\ntwo")
        XCTAssertEqual(s.own.names.noteID(at: at).flatMap { s.own.names[$0]?.name }, "")

        let second = ProcessLabNameForm(s.own, at: at, isForNote: true)
        XCTAssertEqual([second.title, second.note], ["Edit Note", "one\ntwo"])
        (second.name, second.note) = ("loop", "three")
        await second.keep()
        await eventually(s, "changed") { s.note(at) == "three" && s.model.labels.contains("loop") }
        XCTAssertEqual(s.own.names.count, 1, "changed, not a second one")

        let third = ProcessLabNameForm(s.own, at: at, isForNote: true)
        third.note = " \n"
        await third.keep()
        await eventually(s, "the note goes") { s.note(at) == nil }
        XCTAssertEqual(s.own.names.ids.compactMap { s.own.names[$0]?.name }, ["loop"], "the name stays")

        let fourth = ProcessLabNameForm(s.own, at: at, isForNote: true)
        fourth.note = "again"
        await fourth.keep()
        let fifth = ProcessLabNameForm(s.own, at: at, isForNote: true)
        (fifth.name, fifth.note) = ("", "")
        await fifth.keep()
        XCTAssertEqual(s.own.names.count, 0, "nothing is left of it")
        await s.own.step(back: true)
        await eventually(s, "undone") { s.note(at) == "again" }
        await s.own.step(back: false)
        await eventually(s, "done again") { s.note(at) == nil }

        var closed = 0
        let empty = ProcessLabNameForm(s.own, at: at, isForNote: true)
        empty.onClose = { closed += 1 }
        await empty.keep()
        XCTAssertEqual([closed, s.own.names.count], [1, 0], "nothing typed, nothing kept")
        let name = ProcessLabNameForm(s.own, at: at)
        name.name = ""
        await name.keep()
        XCTAssertEqual(name.refusal, OwnNamesWords.refusal(.empty, locale: s.own.locale), "the sheet of the names still wants one")
    }

    /// The window of the code can cover all others of the lab, and then nobody else asks for the files of the program.
    func testAnOpenSheetAsksForThePlaceUntilItCloses() async throws {
        let s = try await stage()
        s.own.set(.lab, isVisible: false)
        s.own.set(.names, isVisible: false)
        XCTAssertFalse(s.own.isVisible)
        let sheet = s.own.noteSheet(for: Self.start)
        XCTAssertTrue(s.own.isVisible)
        sheet.cancelOperation(nil)
        XCTAssertFalse(s.own.isVisible)
        XCTAssertEqual(s.own.names.count, 0, "Escape keeps nothing")
    }

    func testANoteIsInEachWindowAtOnce() async throws {
        let s = try await stage(), at = Self.base + 0x404, list = ProcessLabOwnNamesList(s.own, run: { $0() })
        let other = ProcessLabCodeNames(view: nil, own: s.own.names)
        await write(s, "here", at: at)
        await eventually(s, "in the code") { s.note(at) == "here" }
        XCTAssertNil(other.note(at: at), "names of a moment do not change")
        let id = try XCTUnwrap(s.own.names.noteID(at: at))
        XCTAssertEqual(list.content(id, .note).text, "here")
        XCTAssertEqual(list.content(id, .name).text, "")
        XCTAssertTrue(list.spoken(id).hasPrefix("Note: here, "), list.spoken(id))
        XCTAssertNil(s.own.shown(at: at), "no table takes it for a name")
        await list.change(id, .note, to: "there")
        await eventually(s, "typed in the window of the names") { s.note(at) == "there" }
        await s.own.step(back: true)
        await eventually(s, "undone") { s.note(at) == "here" }
        await s.own.step(back: true)
        await eventually(s, "and the first") { s.note(at) == nil && s.own.names.count == 0 }
    }

    func testTheNoteOfAnotherBuildStandsNowhere() async throws {
        let s = try await stage(), at = Self.base + 0x404
        s.own.take(try book(s, """
            {"note": "old", "place": "program+404", "build": "\(Self.otherBuild.uuidString)"}, {"note": "now", "place": "program+40C", "build": "\(Self.build.uuidString)"}
            """))
        await eventually(s, "that of this build") { s.note(Self.base + 0x40C) == "now" && s.own.isSettled }
        XCTAssertEqual(s.model.notes.compactMap { $0 }, ["now"], "the other one is not shown at a made-up address")
        let list = ProcessLabOwnNamesList(s.own, run: { $0() }), id = try XCTUnwrap(s.own.names.ids.first)
        XCTAssertEqual(list.content(id, .state).text, "Other version")
        XCTAssertTrue(list.content(id, .note).isDim)
        let why = await s.own.confirm([id])
        XCTAssertNil(why)
        await eventually(s, "confirmed, it is here") { s.note(at) == "old" }
    }

    func testANoteOfThisRunIsSaidSo() async throws {
        let s = try await stage()
        XCTAssertNil(ProcessLabNameForm(s.own, at: Self.start, isForNote: true).about)
        let form = ProcessLabNameForm(s.own, at: Self.heap + 8, isForNote: true)
        XCTAssertEqual(form.about, ProcessLabNameForm.onlyThisRun)
        form.note = "a list"
        await form.keep()
        XCTAssertEqual(ProcessLabNameForm(s.own, at: Self.heap + 8, isForNote: true).about, ProcessLabNameForm.onlyThisRun)
        s.model.show(Self.heap + 8)
        XCTAssertEqual(s.own.names.noteID(at: Self.heap + 8).flatMap { s.own.names[$0]?.place.mark }, .thisRun)
    }

    func testCopyTakesTheNoteAlongWhileItIsSeen() async throws {
        let s = try await stage()
        await write(s, "one\ntwo", at: Self.base + 0x404)
        await eventually(s, "seen") { s.note(Self.base + 0x404) != nil }
        try choose(s, Self.base + 0x404)
        s.model.select(try XCTUnwrap(s.model.lines.first { $0.address == Self.base + 0x408 }), extending: true)
        func copy(_ form: CodeCopy.Form) async -> [String] {
            let count = s.hands.copied.count
            s.model.copy(form)
            await eventually(s, "copied") { s.hands.copied.count == count + 1 }
            return s.hands.copied.last?.components(separatedBy: "\n") ?? []
        }
        let seen = await copy(.instructions), both = await copy(.bytesAndInstructions), bytes = await copy(.bytes), addresses = await copy(.addresses)
        XCTAssertEqual(seen.map { $0.hasSuffix("; one two") }, [true, false], "a line stays a line")
        XCTAssertEqual(both.map { $0.hasSuffix("; one two") }, [true, false])
        XCTAssertFalse((bytes + addresses).contains { $0.contains(";") })
        s.model.showsNotes = false
        let hidden = await copy(.instructions)
        XCTAssertEqual(hidden.count, 2)
        XCTAssertFalse(hidden.contains { $0.contains("one") })
    }

    // MARK: pictures

    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        try await pictures { try $1.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\($0).png")) }
    }
    private func pictures(_ keep: (String, Data) throws -> Void) async throws {
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        func take(_ name: String, _ view: NSView?) throws {
            let png = try XCTUnwrap(picture(try XCTUnwrap(view)).representation(using: .png, properties: [:]))
            try keep(name, png)
        }
        for isDark in [true, false] {
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            let look = NSAppearance(named: isDark ? .darkAqua : .aqua), word = isDark ? "dark" : "light"
            NSApp?.appearance = look
            for size in [ProcessLabCodeView.usualSize(scale: ThemeRuntime.scale), ProcessLabCodeView.smallestSize(scale: ThemeRuntime.scale)] {
                let s = try await stage(size: size)
                s.window.appearance = look
                await write(s, "begins the day\nopens the till\ncounts what is there\nand more", at: Self.start)
                await write(s, "goes round once for each coin in the till", at: Self.base + 0x408)
                await write(s, "where it is paid", at: Self.base + 0x410, name: "pay")
                await write(s, "a line far below", at: Self.base + 0x440)
                await eventually(s, "seen") { s.note(Self.base + 0x410) != nil && s.model.isIdle }
                try choose(s, Self.base + 0x408)
                try take("notes-\(word)-\(Int(size.width))", s.window.contentView)
                let sheet = s.own.noteSheet(for: size.width > 800 ? Self.start : Self.heap)
                sheet.appearance = look
                sheet.contentView?.layoutSubtreeIfNeeded()
                await s.rig.settle()
                try take("sheet-\(word)-\(size.width > 800 ? "edit" : "run")", sheet.contentView)
            }
        }
    }
}
