import AppKit
import os
import ProsperClipboard
import SwiftUI
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp

/// #3490: made-up files shown as memory is, in windows that are never on screen.
@MainActor
final class ProcessLabFileBytesTests: XCTestCase {
    /// What the readers do, and a place where one of them can be made to stand still.
    private final class Calls: Sendable {
        private struct Kept { var steps: [ProcessLabFileReader.Step] = [], onMain = 0, stopsAt: ProcessLabFileReader.Step?, isStopped = false }
        private let kept = OSAllocatedUnfairLock(initialState: Kept()), gate = DispatchSemaphore(value: 0)
        func will(_ step: ProcessLabFileReader.Step) {
            let isMain = Thread.isMainThread
            let stops = kept.withLock { kept in
                kept.steps.append(step)
                if isMain { kept.onMain += 1 }
                guard kept.stopsAt == step else { return false }
                (kept.stopsAt, kept.isStopped) = (nil, true)
                return true
            }
            if stops { gate.wait() }
        }
        func stop(at step: ProcessLabFileReader.Step) { kept.withLock { $0.stopsAt = step } }
        var isStopped: Bool { kept.withLock { $0.isStopped } }
        func goOn() {
            if kept.withLock({ kept in defer { (kept.stopsAt, kept.isStopped) = (nil, false) }; return kept.isStopped }) { gate.signal() }
        }
        func count(_ step: ProcessLabFileReader.Step) -> Int { kept.withLock { $0.steps.count { $0 == step } } }
        var onMain: Int { kept.withLock { $0.onMain } }
    }
    private final class Hands { var isCovered = false, now = 100.0, beats: [() -> LabSessionRig.Beat?] = [], menus: [NSMenu] = [], shown: [NSWindow] = [] }
    private struct Stage {
        let windows: ProcessLabFileBytesWindows, hands: Hands, calls: Calls
        @MainActor var held: ProcessLabFileBytesWindow? { windows.all.last }
    }
    private static let locale = Locale(identifier: "en_US")

    private func stage() -> Stage {
        _ = ThemeStore.shared
        let hands = Hands(), calls = Calls(), windows = ProcessLabFileBytesWindows()
        let clock = ProcessLabClock(every: { seconds, body in
            let beat = LabSessionRig.Beat(seconds, true, body)
            hands.beats.append { [weak beat] in beat }
            return beat
        }, once: { LabSessionRig.Beat($0, false, $1) })
        windows.make = { path, locale in
            let model = ProcessLabFileBytes(path: path, locale: locale, clock: clock, now: { hands.now }, will: { calls.will($0) })
            model.popUp = { menu, _ in hands.menus.append(menu) }
            model.made = { $0.reduceMotion = { true } }
            let held = ProcessLabFileBytesWindow(model)
            held.present = { hands.shown.append($0) }
            held.rememberFrame = { _ in }
            held.isCovered = { _ in hands.isCovered }
            return held
        }
        addTeardownBlock { @MainActor in calls.goOn(); windows.close() }
        return Stage(windows: windows, hands: hands, calls: calls)
    }
    private static func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }
    private func eventually(_ what: String, line: UInt = #line, _ isSo: () -> Bool) async {
        let end = ContinuousClock.now + .seconds(30)
        while !isSo(), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(isSo(), what, line: line)
    }
    private func draw(_ s: Stage) async {
        for _ in 0..<3 {
            for held in s.windows.all {
                held.window?.contentView?.layoutSubtreeIfNeeded()
                for view in Self.views(ByteView.self, in: held.window?.contentView) { view.isCovered = { [hands = s.hands] _ in hands.isCovered } }
                held.model.view?.ask()
            }
            await eventually("read") { s.windows.all.allSatisfy(\.model.isIdle) }
        }
    }
    /// One beat of all timers. The first round looks at the file, the second reads what is another one.
    private func beat(_ s: Stage) async {
        for _ in 0..<2 {
            for one in s.hands.beats.compactMap({ $0() }) { one.body() }
            await eventually("a beat") { s.windows.all.allSatisfy(\.model.isIdle) }
            await draw(s)
        }
    }
    @discardableResult
    private func open(_ s: Stage, _ file: URL) async throws -> ProcessLabFileBytes {
        s.windows.open(file, locale: Self.locale)
        let held = try XCTUnwrap(s.held)
        // The occlusion of a window that is nowhere on screen never changes by itself.
        held.model.isVisible = !s.hands.isCovered
        await draw(s)
        return held.model
    }
    private func file(_ bytes: [UInt8], _ name: String = "notes.bin", in folder: URL? = nil) throws -> URL {
        let url = (folder ?? tempDir()).appendingPathComponent(name)
        try Data(bytes).write(to: url)
        return url
    }
    /// Into the same file.
    private func put(_ bytes: [UInt8], at place: UInt64, in file: URL) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seek(toOffset: place)
        try handle.write(contentsOf: Data(bytes))
    }
    private func cut(_ file: URL, to size: UInt64) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.truncate(atOffset: size)
    }
    private func go(_ s: Stage, _ model: ProcessLabFileBytes, _ text: String) async {
        model.place = text
        model.goToTyped()
        await draw(s)
    }
    private func byte(_ model: ProcessLabFileBytes, _ at: UInt64) -> SeenBytes.Byte? { model.view?.seen[at] }

    // MARK: files of all sizes

    func testAnEmptyFileSaysSoAndShowsWhatIsWrittenIntoIt() async throws {
        let s = stage(), url = try file([]), model = try await open(s, url)
        XCTAssertTrue(model.view == nil)
        XCTAssertEqual(model.instead, "This file is empty.")
        XCTAssertEqual(model.line, "0 bytes. Prosper only reads this file.")
        try put([7], at: 0, in: url)
        await beat(s)
        XCTAssertEqual(model.view?.span, 0...0)
        XCTAssertEqual(byte(model, 0), .value(7))
        XCTAssertEqual(model.line, "1 byte. Prosper only reads this file.")
        model.view?.way = .hex4
        try cut(url, to: 0)
        await beat(s)
        XCTAssertTrue(model.view == nil)
        XCTAssertEqual(model.instead, "This file is empty.")
        try put([1, 2, 3, 4], at: 0, in: url)
        await beat(s)
        XCTAssertEqual(model.view?.way, .hex4, "shown as before")
        XCTAssertEqual(s.calls.onMain, 0)
    }

    func testAFileIsShownFromItsFirstByteWithItsName() async throws {
        let bytes = (0..<100_000).map { UInt8(truncatingIfNeeded: $0 % 251) }, s = stage(), model = try await open(s, try file(bytes)), view = try XCTUnwrap(model.view)
        XCTAssertEqual(s.held?.window?.title, "notes.bin")
        XCTAssertEqual(view.span, 0...99_999)
        XCTAssertEqual(view.top, 0)
        XCTAssertEqual(view.layout.text(address: 0), "00000000")
        XCTAssertEqual((0..<256).map { byte(model, $0) }, bytes[0..<256].map { SeenBytes.Byte.value($0) })
        XCTAssertEqual(model.line, "100,000 bytes. Prosper only reads this file.")
        XCTAssertEqual(s.held?.window?.isRestorable, false)
        XCTAssertEqual(s.held?.window?.identifier, ProcessLabFileBytesWindow.themedIdentifier)
        XCTAssertEqual(s.calls.onMain, 0, "no call on the main thread")
        view.select(0)
        view.select(3, extending: true)
        view.copy(.hex)
        XCTAssertEqual(Pasteboard.general.string(forType: .string), "00 01 02 03")
    }

    func testTheLastLineOfAVeryLongFile() async throws {
        let size: UInt64 = 8 << 30, url = try file([])
        try cut(url, to: size)
        try put(Array("the end.".utf8), at: size - 8, in: url)
        let s = stage(), model = try await open(s, url), view = try XCTUnwrap(model.view)
        view.move(.last, extending: false)
        await draw(s)
        XCTAssertEqual(view.selection?.range, size - 1...size - 1)
        XCTAssertEqual(view.layout.text(address: size - 1), "1FFFFFFFF")
        XCTAssertTrue(view.spoken(row: view.layout.lastRow).hasSuffix("the end."), view.spoken(row: view.layout.lastRow))
    }

    // MARK: places

    func testThePlacesThatCanBeTyped() {
        func at(_ text: String, _ here: UInt64 = 0x20, _ size: UInt64 = 0x100) -> ProcessLabFileBytes.Place { ProcessLabFileBytes.place(text, from: here, size: size) }
        for (text, place) in [("1f", 0x1F), ("0x1F", 0x1F), (" 1 F ", 0x1F), ("+10", 0x30), ("- 10", 0x10), ("\u{2212}20", 0), ("+0x10", 0x30), ("FF", 0xFF)] as [(String, UInt64)] {
            XCTAssertEqual(at(text), .at(place), text)
        }
        for text in ["", "+", "0x", "+-1", "--1", "xyz", "1.5", "\u{0661}"] { XCTAssertEqual(at(text), .wrong, text) }
        for text in ["100", "-21", "+E0", "FFFFFFFFFFFFFFFFF", "+FFFFFFFFFFFFFFFF"] { XCTAssertEqual(at(text), .outside, text) }
    }

    func testGoToTheLastByteAndPastIt() async throws {
        let s = stage(), model = try await open(s, try file([UInt8](repeating: 5, count: 0x2000)))
        await go(s, model, "1FFF")
        XCTAssertEqual(model.view?.selection?.range, 0x1FFF...0x1FFF)
        XCTAssertEqual(byte(model, 0x1FFF), .value(5))
        await go(s, model, "+1")
        XCTAssertEqual(model.message, "This is not in the file: its last byte is at 1FFF. The view stays where it was.")
        XCTAssertEqual(model.view?.selection?.range, 0x1FFF...0x1FFF)
        await go(s, model, "-FFF")
        XCTAssertEqual(model.view?.selection?.range, 0x1000...0x1000)
        XCTAssertNil(model.message)
        await go(s, model, "end")
        XCTAssertEqual(model.message, ProcessLabFileBytes.hint)
    }

    func testFindOverTheBorderOfTwoPieces() async throws {
        var bytes = [UInt8](repeating: 0, count: 300 << 10)
        let place = Int(ByteFind.size) - 3
        bytes.replaceSubrange(place..<place + 6, with: Array("Needle".utf8))
        let s = stage(), model = try await open(s, try file(bytes))
        model.find.text = "needle"
        model.look(for: .next)
        await eventually("found") { model.find.phase == .idle && model.view?.selection != nil }
        XCTAssertEqual(model.view?.selection?.range, UInt64(place)...UInt64(place + 5))
        model.find.kind = .bytes
        model.find.text = "4E 65 ?? 64"
        model.look(for: .back)
        await eventually("around") { model.find.words?.contains("Around again") == true }
        XCTAssertEqual(model.view?.selection?.range, UInt64(place)...UInt64(place + 3))
        XCTAssertEqual(s.calls.onMain, 0)
    }

    func testBookmarksLiveAsLongAsTheWindow() async throws {
        let s = stage(), url = try file([UInt8](repeating: 5, count: 0x2000)), model = try await open(s, url)
        await go(s, model, "1800")
        model.addBookmark()
        model.marks.endNaming(true)
        XCTAssertEqual(model.marks.all.map(\.name), ["1800"])
        await go(s, model, "0")
        let mark = try XCTUnwrap(model.marks.all.first)
        model.go(to: mark)
        XCTAssertEqual(model.view?.selection?.range, 0x1800...0x1800)
        XCTAssertTrue(model.marks.menu(model).items.contains { $0.title == "1800" && $0.isEnabled })
        try cut(url, to: 0x1000)
        await beat(s)
        model.go(to: mark)
        XCTAssertEqual(model.message, "The file ends before this bookmark: its last byte is at FFF.")
        s.windows.close()
        XCTAssertTrue(model.marks.all.isEmpty)
    }

    // MARK: the file changes

    func testChangedBytesAreMarkedAndTheEndMoves() async throws {
        let s = stage(), url = try file([UInt8](repeating: 1, count: 0x100)), model = try await open(s, url), view = try XCTUnwrap(model.view)
        await beat(s)
        try put([9], at: 0x10, in: url)
        await beat(s)
        XCTAssertEqual(byte(model, 0x10), .value(9))
        XCTAssertNotNil(view.mark(at: 0x10))
        XCTAssertNil(view.mark(at: 0x11))
        try put([2, 2], at: 0x100, in: url)
        await beat(s)
        XCTAssertTrue(model.view === view, "the same view")
        XCTAssertEqual(view.span, 0...0x101)
        XCTAssertEqual(byte(model, 0x101), .value(2))
        view.select(0x80)
        view.select(0x101, extending: true)
        try cut(url, to: 0x90)
        await beat(s)
        XCTAssertEqual(view.span, 0...0x8F)
        XCTAssertEqual(view.selection?.range, 0x80...0x8F, "the selection ends where the file does")
        XCTAssertEqual(view.layout.lastRow, view.layout.row(of: 0x8F))
        XCTAssertEqual(model.line, "144 bytes. Prosper only reads this file.")
        view.select(0x8F)
        try cut(url, to: 0x10)
        await beat(s)
        XCTAssertEqual(view.selection?.range, 0xF...0xF)
        XCTAssertEqual(byte(model, 0xF), .value(1))
    }

    func testAFileThatStaysTheSameIsNotReadAgain() async throws {
        let s = stage(), model = try await open(s, try file([UInt8](repeating: 1, count: 0x100)))
        await beat(s)
        let reads = s.calls.count(.read), looks = s.calls.count(.look)
        for _ in 0..<5 { await beat(s) }
        XCTAssertEqual(s.calls.count(.read), reads)
        XCTAssertGreaterThan(s.calls.count(.look), looks)
        XCTAssertEqual(byte(model, 0), .value(1))
    }

    func testAReplacedFileIsSaidAndTheNewOneReadOnlyWhenTold() async throws {
        let folder = tempDir(), url = try file([UInt8](repeating: 1, count: 0x100), in: folder), other = try file([UInt8](repeating: 2, count: 0x80), "other", in: folder)
        let s = stage(), model = try await open(s, url)
        model.view?.way = .hex2
        XCTAssertEqual(rename(other.path, url.path), 0)
        await beat(s)
        XCTAssertEqual(s.held?.window?.title, "notes.bin (replaced on disk)")
        XCTAssertEqual(byte(model, 0), .value(1), "the old one, until the button is pressed")
        model.open()
        await eventually("the new one") { model.fate == .there }
        await draw(s)
        XCTAssertEqual(s.held?.window?.title, "notes.bin")
        XCTAssertEqual(byte(model, 0), .value(2))
        XCTAssertEqual(model.view?.span, 0...0x7F)
        XCTAssertEqual(model.view?.way, .hex2)
        await eventually("the old one is let go") { s.calls.count(.close) == 1 }
        XCTAssertEqual(s.windows.all.count, 1)
    }

    func testADeletedFileCanStillBeRead() async throws {
        let s = stage(), url = try file([UInt8](repeating: 3, count: 0x9000)), model = try await open(s, url)
        try FileManager.default.removeItem(at: url)
        await beat(s)
        XCTAssertEqual(s.held?.window?.title, "notes.bin (deleted or moved, still open here)")
        await go(s, model, "8FFF")
        XCTAssertEqual(byte(model, 0x8FFF), .value(3))
    }

    // MARK: what is no file

    func testAFolderAMissingFileAndOneWithoutTheRight() async throws {
        let folder = tempDir(), locked = try file([1], "locked", in: folder)
        XCTAssertEqual(chmod(locked.path, 0), 0)
        for (url, words) in [(folder, "This is a folder. Choose one file."), (locked, "You do not have the right to read this file."),
                             (folder.appendingPathComponent("none"), "There is no file at this place."), (URL(fileURLWithPath: "/dev/null"), "This is a device or a connection, not a file with bytes to look at.")] {
            let s = stage(), model = try await open(s, url)
            XCTAssertEqual(model.instead, words)
            XCTAssertTrue(model.view == nil && model.reader == nil)
        }
        let s = stage(), model = try await open(s, locked)
        XCTAssertEqual(chmod(locked.path, 0o600), 0)
        try await open(s, locked)
        XCTAssertEqual(byte(model, 0), .value(1), "opened again it is tried again")
        XCTAssertEqual(s.windows.all.count, 1)
    }

    func testAPipeIsNeitherOpenedNorWaitedFor() async throws {
        let url = tempDir().appendingPathComponent("pipe"), s = stage()
        XCTAssertEqual(mkfifo(url.path, 0o600), 0)
        s.windows.open(url, locale: Self.locale)
        let model = try XCTUnwrap(s.held?.model)
        // Someone who reads, or waits to, lets a writer in; and the writer lets the one who waits go on.
        var writer: Int32 = -1
        await eventually("an answer") {
            writer = Darwin.open(url.path, O_WRONLY | O_NONBLOCK)
            return writer >= 0 || model.isRefused
        }
        XCTAssertEqual(writer, -1, "the pipe was opened")
        if writer >= 0 { Darwin.close(writer) }
        XCTAssertEqual(model.instead, "This is a pipe between programs, not a file with bytes to look at.")
    }

    // MARK: windows

    func testTheSameFileIsOneWindow() async throws {
        let folder = tempDir(), url = try file([1], in: folder), s = stage(), link = folder.appendingPathComponent("link")
        try await open(s, url)
        let first = try XCTUnwrap(s.held)
        try await open(s, url)
        XCTAssertEqual(s.windows.all.count, 1)
        XCTAssertTrue(s.hands.shown.last === first.window)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        s.windows.open(link, locale: Self.locale)
        await eventually("one window") { s.windows.all.count == 1 && s.hands.shown.last === first.window }
        XCTAssertTrue(s.held === first)
        try await open(s, try file([2], "other", in: folder))
        XCTAssertEqual(s.windows.all.count, 2, "a window for each file")
        s.windows.open(try XCTUnwrap(URL(string: "https://example.com/a")), locale: Self.locale)
        XCTAssertEqual(s.windows.all.count, 2)
    }

    func testALateAnswerCountsForNothingAfterClosing() async throws {
        let s = stage(), url = try file([UInt8](repeating: 1, count: 0x100))
        s.calls.stop(at: .open)
        s.windows.open(url, locale: Self.locale)
        let model = try XCTUnwrap(s.held?.model)
        await eventually("it stands still") { s.calls.isStopped }
        XCTAssertEqual(model.instead, ProcessLabFileBytes.opening)
        // A disk that does not answer holds up no other file.
        let other = try file([4], "other")
        s.windows.open(other, locale: Self.locale)
        let second = try XCTUnwrap(s.held?.model)
        await eventually("the other one is open") { second.view != nil }
        s.windows.close()
        XCTAssertTrue(s.windows.all.isEmpty)
        s.calls.goOn()
        await eventually("answered") { model.view != nil || s.calls.count(.close) == 2 }
        XCTAssertTrue(model.view == nil && model.reader == nil)
        XCTAssertEqual(s.calls.count(.close), 2, "both files are let go")
    }

    func testClosingEndsAReadingThatStandsStill() async throws {
        let s = stage(), url = try file([UInt8](repeating: 1, count: 0x9000)), model = try await open(s, url), view = try XCTUnwrap(model.view)
        s.calls.stop(at: .read)
        model.place = "8000"
        model.goToTyped()
        view.ask()
        await eventually("it stands still") { s.calls.isStopped }
        s.windows.close()
        s.calls.goOn()
        await eventually("let go") { s.calls.count(.close) == 1 }
        XCTAssertEqual(view.seen[0x8000], .late, "its answer is not shown")
        XCTAssertEqual(s.hands.beats.compactMap { $0() }.count, 0, "no timer")
    }

    func testNothingIsReadWhileCovered() async throws {
        let s = stage(), url = try file([UInt8](repeating: 1, count: 0x100)), model = try await open(s, url)
        await beat(s)
        s.hands.isCovered = true
        model.isVisible = false
        for one in s.hands.beats.compactMap({ $0() }) { one.body() }        // the view sees by itself that it is covered
        await draw(s)
        let reads = s.calls.count(.read), looks = s.calls.count(.look)
        try put([9], at: 0, in: url)
        for _ in 0..<3 { await beat(s) }
        XCTAssertEqual(s.calls.count(.read), reads)
        XCTAssertEqual(s.calls.count(.look), looks)
        XCTAssertEqual(s.hands.beats.compactMap { $0() }.count, 0, "no timer")
        s.hands.isCovered = false
        model.isVisible = true
        await draw(s)
        await beat(s)
        XCTAssertEqual(byte(model, 0), .value(9))
    }

    func testNothingInTheMenusWritesAndNoKeyDoes() async throws {
        let s = stage(), url = try file([UInt8](repeating: 1, count: 0x100)), model = try await open(s, url), view = try XCTUnwrap(model.view)
        view.select(0)
        func titles(_ menu: NSMenu) -> [String] { menu.items.flatMap { [$0.title] + ($0.submenu.map(titles) ?? []) } }
        let menu = titles(ByteViewMenu.menu(view))
        XCTAssertTrue(menu.contains("Add Bookmark") && menu.contains("Copy as Hex"), "\(menu)")
        for word in ["Paste", "Fill", "Type", "Hold", "Structure", "Pointer"] { XCTAssertFalse(menu.contains { $0.contains(word) }, "\(word) in \(menu)") }
        XCTAssertFalse(view.typeIn("F"))
        PlainListController.put(["FF"], isSecret: true)
        view.paste()
        await draw(s)
        XCTAssertTrue(view.typed == nil && view.isIdle)
        XCTAssertEqual(try Data(contentsOf: url), Data(repeating: 1, count: 0x100))
    }

    func testTheKeysOfTheWindow() async throws {
        let s = stage(), model = try await open(s, try file([UInt8](repeating: 1, count: 0x100)))
        func press(_ letter: String, _ flags: NSEvent.ModifierFlags = .command) throws -> Bool {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil, characters: letter,
                                                       charactersIgnoringModifiers: letter, isARepeat: false, keyCode: 0))
            return model.key(event, isTyping: false)
        }
        XCTAssertTrue(try press("d"))
        XCTAssertEqual(model.marks.all.count, 1)
        XCTAssertTrue(try press("z"))
        XCTAssertEqual(model.marks.all.count, 0)
        XCTAssertFalse(try press("v"))
        model.find.text = "zzz"
        XCTAssertTrue(try press("G", [.command, .shift]))
        await eventually("looked") { model.find.words == "Not found. All that can be read was looked through." || model.find.words == "Not found." }
        XCTAssertTrue(try press("l"))
        XCTAssertNotNil((s.held?.window?.firstResponder as? NSTextView)?.isFieldEditor)
    }

    // MARK: the way in

    func testTheLabAsksForAFileWithoutAProgramAndTakesItsWindowsAlong() async throws {
        let s = stage(), url = try file([1, 2, 3]), rig = LabSessionRig()
        let model = ProcessLabModel(session: rig.session, picker: LabRig([]).picker, kept: KeptTableModel(locale: Self.locale), icons: ProcessIcons(fetch: { _, _ in nil }),
                                    libraries: { _, _ in nil }, keepHeight: { _ in })
        let lab = ProcessLabWindow { model }
        lab.present = { _ in }
        lab.rememberFrame = { _ in }
        lab.quitting = NotificationCenter()
        lab.fileBytes.make = s.windows.make
        lab.makeBytes = { lab in
            let held = ProcessLabBytesWindow.live(lab)
            held.present = { _ in }
            held.rememberFrame = { _ in }
            return held
        }
        addTeardownBlock { @MainActor in lab.close() }
        lab.show()
        var answers: [URL?] = [nil, url], over: [NSWindow?] = []
        lab.askFile = { window, answer in over.append(window); answer(answers.isEmpty ? nil : answers.removeFirst()) }
        model.run(.openFile)
        XCTAssertTrue(lab.fileBytes.all.isEmpty, "Cancel")
        model.run(.openFile)
        let held = try XCTUnwrap(lab.fileBytes.all.first)
        XCTAssertEqual(held.model.path, url.path)
        XCTAssertTrue(over.count == 2 && over.allSatisfy { $0 === lab.window })
        await eventually("open") { held.model.view != nil }
        XCTAssertEqual(rig.session.state, .none, "no program was opened")
        // Dropped on the window of the bytes, and on that of a file.
        let second = try file([4], "second"), third = try file([5], "third")
        model.showBytes(nil)
        lab.bytes?.model.onOpenFile(second)
        held.model.onOpenFile(third)
        XCTAssertEqual(lab.fileBytes.all.map(\.model.name), ["notes.bin", "second", "third"])
        let window = try XCTUnwrap(held.window)
        window.contentMinSize = .zero
        AppDelegate.applyThemedWindowSizing([window], scale: 1)
        XCTAssertEqual(window.contentMinSize, ProcessLabBytesView.smallestSize(scale: 1))
        lab.close()
        XCTAssertTrue(lab.fileBytes.all.isEmpty)
        XCTAssertTrue(held.model.view == nil && held.window == nil)
    }

    func testOneDroppedFileIsTaken() throws {
        let one = URL(fileURLWithPath: "/Users/example/a"), web = try XCTUnwrap(URL(string: "https://example.com/a"))
        XCTAssertEqual(ProcessLabFileDrop.file([one]), one)
        XCTAssertNil(ProcessLabFileDrop.file([one, one]))
        XCTAssertNil(ProcessLabFileDrop.file([web]))
        XCTAssertNil(ProcessLabFileDrop.file([]))
    }

    /// The name is a stranger's.
    func testTheTitleHasNoSignsThatTurnTheText() {
        let model = ProcessLabFileBytes(path: "/Users/example/a\u{202E}\nb.bin", locale: Self.locale)
        XCTAssertFalse(model.title.unicodeScalars.contains { $0 == "\u{202E}" || $0 == "\n" })
        XCTAssertTrue(model.title.hasSuffix("b.bin"))
    }

    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        for isDark in [true, false] {
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            let look = NSAppearance(named: isDark ? .darkAqua : .aqua), folder = tempDir()
            NSApp?.appearance = look
            let s = stage(), url = try file(Array("A made-up file. ".utf8) + (0..<4_000).map { UInt8(truncatingIfNeeded: $0) }, in: folder), other = try file([1], "other", in: folder)
            let model = try await open(s, url), window = try XCTUnwrap(s.held?.window)
            window.appearance = look
            for (name, size) in [("usual", ProcessLabBytesView.usualSize(scale: ThemeRuntime.scale)), ("narrow", ProcessLabBytesView.smallestSize(scale: ThemeRuntime.scale))] {
                window.setContentSize(size)
                await go(s, model, "10")
                if name == "narrow" {
                    XCTAssertEqual(rename(other.path, url.path), 0)
                    await beat(s)
                    await go(s, model, "FFFF")
                    model.addBookmark()
                    await draw(s)
                }
                let page = try XCTUnwrap(window.contentView)
                for view in Self.views(NSView.self, in: page) { view.clipsToBounds = true }
                let picture = try XCTUnwrap(page.bitmapImageRepForCachingDisplay(in: page.bounds))
                page.cacheDisplay(in: page.bounds, to: picture)
                try XCTUnwrap(picture.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: dir).appendingPathComponent("file-\(name)-\(isDark ? "dark" : "light").png"))
            }
            s.windows.close()
        }
    }
}
