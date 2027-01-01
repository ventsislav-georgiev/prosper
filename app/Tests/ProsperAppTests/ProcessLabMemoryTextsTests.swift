import AppKit
import ProsperClipboard
import ProsperCore
import SwiftUI
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp

/// #3530: the window of the texts in the memory over a made-up tool, in a window that is never on screen.
@MainActor
final class ProcessLabMemoryTextsTests: XCTestCase {
    private final class Hands {
        var isCovered = false, presented = 0, beats: [() -> LabSessionRig.Beat?] = [], bytes: [UInt64?] = []
        /// What the tool has of the newest look, as it is now.
        var texts: [MemoryText] = []
        var running: [LabSessionRig.Beat] { beats.compactMap { $0() } }
        var ticks: [LabSessionRig.Beat] { running.filter(\.repeats) }
        var alarms: [LabSessionRig.Beat] { running.filter { !$0.repeats } }
    }
    private struct Stage {
        let rig: LabSessionRig, lab: ProcessLabModel, model: ProcessLabMemoryTexts, held: ProcessLabMemoryTextsWindow, window: NSWindow, hands: Hands
        @MainActor var tool: LabMadeUpTool { rig.tool }
    }
    private static let base: UInt64 = 0x1_2000_0000

    private static func text(_ place: Int, _ text: String, _ form: TextForm = .utf8, length: Int? = nil) -> MemoryText {
        let bytes = form == .utf8 ? Array(text.utf8) : text.utf16.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8(truncatingIfNeeded: $0 >> 8)] }
        return MemoryText(address: base + UInt64(place) * 0x100, length: UInt32(length ?? bytes.count), form: form, now: .text(bytes))
    }
    private static func gone(_ place: Int, _ now: MemoryText.Now) -> MemoryText { MemoryText(address: base + UInt64(place) * 0x100, length: 9, form: .utf8, now: now) }
    private static func many(_ count: Int) -> [MemoryText] { (0..<count).map { text($0, "text \($0)") } }

    private static func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }
    private func lab(_ rig: LabSessionRig) -> ProcessLabModel {
        ProcessLabModel(session: rig.session, picker: LabRig([]).picker, libraries: { _, _ in PlaceLibraries([], number: 1) })
    }
    private func make(_ lab: ProcessLabModel, _ hands: Hands) -> ProcessLabMemoryTextsWindow {
        func beat(_ repeats: Bool) -> @MainActor (Double, @escaping @MainActor () -> Void) -> AnyObject {
            { seconds, body in
                let beat = LabSessionRig.Beat(seconds, repeats, body)
                hands.beats.append { [weak beat] in beat }
                return beat
            }
        }
        let held = ProcessLabMemoryTextsWindow(ProcessLabMemoryTexts(lab, clock: ProcessLabClock(every: beat(true), once: beat(false))))
        held.present = { _ in hands.presented += 1 }
        held.rememberFrame = { _ in }
        held.isCovered = { _ in hands.isCovered }
        return held
    }
    /// `texts` nil: the look has begun and is under way.
    private func stage(_ texts: [MemoryText]? = nil, size: NSSize? = nil, isCovered: Bool = false) async throws -> Stage {
        _ = ThemeStore.shared
        let rig = LabSessionRig(), hands = Hands(), lab = lab(rig)
        await rig.open()
        lab.showBytes = { hands.bytes.append($0) }
        lab.uses.onShowBytes = { hands.bytes.append($0) }
        hands.isCovered = isCovered
        let held = make(lab, hands)
        held.show()
        let window = try XCTUnwrap(held.window)
        window.setContentSize(size ?? ProcessLabMemoryTextsView.usualSize(scale: ThemeRuntime.scale))
        addTeardownBlock { @MainActor in
            held.close()
            lab.close()
        }
        let s = Stage(rig: rig, lab: lab, model: held.model, held: held, window: window, hands: hands)
        await draw(s)
        if let texts { await find(s, texts) }
        return s
    }
    private func draw(_ s: Stage) async {
        for _ in 0..<4 {
            s.window.contentView?.layoutSubtreeIfNeeded()
            await s.rig.settle()
        }
    }
    /// Answers all that is asked about texts, and draws, until nothing more is asked.
    private func serve(_ s: Stage) async {
        await draw(s)
        for _ in 0..<50 {
            guard let ask = s.tool.open.first?.ask else { return }
            s.tool.answer(answer(s, ask))
            await draw(s)
        }
        XCTFail("it asks without end")
    }
    private func answer(_ s: Stage, _ ask: MemoryAsk) -> LabMadeUpTool.Answer {
        switch ask {
        case .findTexts: .success(.started)
        case .stopTexts: .success(.heard)
        case .texts(let number, let from, let count): .success(.texts(MemoryTextsPage(number: number, count: s.hands.texts.count, rows: Array(s.hands.texts.dropFirst(from).prefix(count)))))
        default: .failure(.busy)
        }
    }
    private func wishes(_ s: Stage) -> [MemoryTextsWish] { s.tool.asked.compactMap { if case .findTexts(let wish) = $0 { wish } else { nil } } }
    private func pages(_ s: Stage) -> [Range<Int>] { s.tool.asked.compactMap { if case .texts(_, let from, let count) = $0 { from..<from + count } else { nil } } }
    private func number(_ s: Stage) -> UInt32 { wishes(s).last?.number ?? 0 }
    /// The newest look ends with these.
    private func find(_ s: Stage, _ texts: [MemoryText], end: MemoryTextsFound.End = .done, notRead: UInt64 = 0) async {
        s.hands.texts = texts
        await serve(s)
        await s.rig.say(.textsFound(MemoryTextsFound(number: number(s), count: UInt64(texts.count), end: end, notRead: notRead)))
        await serve(s)
    }
    private func beat(_ s: Stage) async {
        s.hands.ticks.forEach { $0.body() }
        await serve(s)
    }
    private func cover(_ s: Stage, _ isCovered: Bool) async {
        s.hands.isCovered = isCovered
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: s.window)
        await draw(s)
    }
    private func pane(_ s: Stage) throws -> ProcessLabRowsPane { try XCTUnwrap(Self.views(ProcessLabRowsPane.self, in: s.window.contentView).first) }
    private func cell(_ s: Stage, _ row: Int, _ column: Int) throws -> NSTextField {
        let table = try pane(s).table
        _ = try XCTUnwrap(row < table.numberOfRows ? row : nil, "no row \(row) of \(table.numberOfRows)")
        return try XCTUnwrap(table.view(atColumn: column, row: row, makeIfNecessary: true) as? ProcessLabHitCell).label
    }
    private func line(_ s: Stage, _ row: Int) throws -> [String] { try (0..<4).map { try cell(s, row, $0).stringValue } }
    private func item(_ s: Stage, _ row: Int, _ title: String) throws -> ProcessMenuItem {
        try XCTUnwrap(pane(s).menu(row: row).items.first { $0.title == title } as? ProcessMenuItem, title)
    }

    // MARK: the rows

    func testALookBeginsWithTheWindowAndOnlyRowsInSightAreRead() async throws {
        let s = try await stage()
        XCTAssertEqual(wishes(s), [MemoryTextsWish(number: number(s))], "the usual wish")
        XCTAssertTrue(s.model.isLooking)
        XCTAssertEqual(s.model.instead, "Looking for texts\u{2026}")
        XCTAssertTrue(s.hands.ticks.isEmpty, "nothing to read again yet")
        await serve(s)
        await s.rig.say(.textsProgress(MemoryTextsProgress(number: number(s), done: 459, all: 1000, texts: 1204)))
        XCTAssertEqual(s.model.countWords, "Looking for texts\u{2026} 45%, 1,204 texts")
        var texts = Self.many(5000)
        texts[1] = Self.text(1, "Здравей", .utf16)
        await find(s, texts)
        XCTAssertFalse(s.model.isLooking)
        XCTAssertEqual(s.model.countWords, "5,000 texts")
        XCTAssertTrue(s.model.instead == nil)
        XCTAssertTrue(s.model.under == nil)
        XCTAssertEqual(try pane(s).table.numberOfRows, 5000)
        XCTAssertEqual(try line(s, 0), ["0x120000000", "text 0", "6", "UTF-8"])
        XCTAssertEqual(try line(s, 1), ["0x120000100", "Здравей", "14", "UTF-16"])
        XCTAssertEqual(s.model.rowSpoken(1), "Здравей, UTF-16, 14 bytes, at 0x120000100")
        let first = try XCTUnwrap(pages(s).first)
        XCTAssertEqual(first.lowerBound, 0)
        XCTAssertLessThan(first.upperBound, 200, "not all of them")
        // Further down: those there, and a few above them.
        let table = try pane(s).table
        table.scrollRowToVisible(3000)
        await serve(s)
        let last = try XCTUnwrap(pages(s).last)
        XCTAssertTrue(last.contains(3000) && last.lowerBound > 2000, "\(last)")
        XCTAssertEqual(try line(s, 3000)[1], "text 3000")
        XCTAssertEqual(s.model.rowText(0, "text").text, KeptTableWords.unknown, "no longer held")
    }

    func testATextThatChangedOrWentIsShownAsItIsNow() async throws {
        let s = try await stage(Self.many(4)), label = try cell(s, 0, 1), still = try cell(s, 1, 1), before = pages(s).count
        XCTAssertEqual(s.hands.ticks.map(\.seconds), [1])
        s.hands.texts[0] = Self.text(0, "other")
        s.hands.texts[2] = Self.gone(2, .noText)
        s.hands.texts[3] = Self.gone(3, .unreadable)
        await beat(s)
        XCTAssertEqual(pages(s).count, before + 1)
        XCTAssertEqual(try (0..<4).map { try cell(s, $0, 1).stringValue }, ["other", "text 1", "No longer there", "Cannot be read"])
        XCTAssertTrue(try cell(s, 0, 1) === label && cell(s, 1, 1) === still, "the table is not made anew")
        XCTAssertEqual(s.model.countWords, "4 texts. Of the 4 read last: 1 no longer there, 1 cannot be read")
        XCTAssertEqual(s.model.rowSpoken(2), "No longer there, UTF-8, 9 bytes, at 0x120000200")
        // A long one is shown as far as it came.
        s.hands.texts[1] = Self.text(1, "a beginning", length: 5000)
        await beat(s)
        XCTAssertEqual(try cell(s, 1, 1).stringValue, "a beginning\u{2026}")
    }

    func testAnAnswerWithFewerRowsIsGoneOnWith() async throws {
        let s = try await stage()
        await serve(s)
        s.hands.texts = Self.many(30)
        await s.rig.say(.textsFound(MemoryTextsFound(number: number(s), count: 30, end: .done)))
        await draw(s)
        guard case .texts(let number, 0, let count)? = s.tool.open.first?.ask else { return XCTFail("not asked") }
        s.tool.answer(.success(.texts(MemoryTextsPage(number: number, count: 30, rows: Array(s.hands.texts.prefix(2))))))
        await draw(s)
        XCTAssertEqual(pages(s).last, 2..<count)
        await serve(s)
        XCTAssertEqual(try line(s, 5)[1], "text 5")
    }

    // MARK: the wish

    func testTheFilterWaitsAndTheOthersDoNot() async throws {
        let s = try await stage(Self.many(3))
        s.model.typed = "p"
        s.model.typed = "pa"
        s.model.typed = " pass "
        await draw(s)
        XCTAssertEqual(wishes(s).count, 1, "not with each letter")
        XCTAssertEqual(s.hands.alarms.map(\.seconds), [ProcessLabMemoryTexts.rest])
        s.hands.alarms.forEach { $0.body() }
        await serve(s)
        XCTAssertEqual(wishes(s).count, 2)
        XCTAssertEqual(wishes(s).last, MemoryTextsWish(number: number(s), typed: "pass"))
        XCTAssertTrue(s.hands.alarms.isEmpty)
        s.model.readOnlyToo = true
        XCTAssertEqual(wishes(s).last, MemoryTextsWish(number: number(s), filter: MemoryTextsWish.pages(readOnlyToo: true), typed: "pass"))
        s.model.least = 12
        XCTAssertEqual(wishes(s).last, MemoryTextsWish(number: number(s), filter: MemoryTextsWish.pages(readOnlyToo: true), least: 12, typed: "pass"))
        XCTAssertEqual(wishes(s).count, 4, "at once")
        // A tick while the filter waits takes the filter with it.
        s.model.typed = "word"
        s.model.readOnlyToo = false
        XCTAssertEqual(wishes(s).last?.typed, "word")
        XCTAssertTrue(s.hands.alarms.isEmpty)
        let asked = wishes(s).count
        s.model.typed = String(repeating: "a", count: 65)
        s.hands.alarms.forEach { $0.body() }
        await serve(s)
        XCTAssertEqual(wishes(s).count, asked)
        XCTAssertEqual(s.model.instead, "The filter takes 64 characters at most.")
        XCTAssertTrue(ProcessLabMemoryTexts.leasts.allSatisfy(MemoryTextsWish.leasts.contains))
    }

    func testWhatAnOlderLookAnsweredIsNeverShown() async throws {
        let s = try await stage(Self.many(3)), old = number(s)
        // News of an older look.
        s.model.least = 6
        await serve(s)
        await s.rig.say(.textsFound(MemoryTextsFound(number: old, count: 3, end: .done)))
        XCTAssertTrue(s.model.isLooking)
        XCTAssertEqual(s.model.rowCount, 0)
        await find(s, Self.many(3))
        // A page is under way when the next look is refused: the tool still has the texts, and nobody wants them.
        s.hands.ticks.forEach { $0.body() }
        await draw(s)
        guard case .texts? = s.tool.open.first?.ask else { return XCTFail("no page is asked for") }
        s.lab.session.send(.value("5"))
        s.lab.session.send(.search)
        s.model.lookAgain()
        XCTAssertEqual(s.model.instead, ProcessLabSession.searchRuns)
        await s.rig.answer(.success(.texts(MemoryTextsPage(number: number(s), count: 3, rows: s.hands.texts))))
        XCTAssertEqual(s.model.read, .init())
        XCTAssertEqual(s.model.rowText(0, "text").text, KeptTableWords.unknown)
        XCTAssertEqual(try pane(s).table.numberOfRows, 0)
        XCTAssertTrue(s.model.mayLookAgain)
    }

    // MARK: how it ends

    func testEveryEndSaysWhy() async throws {
        let s = try await stage(Self.many(2), size: nil)
        func again(_ texts: [MemoryText], _ end: MemoryTextsFound.End, notRead: UInt64 = 0) async {
            s.model.lookAgain()
            await find(s, texts, end: end, notRead: notRead)
        }
        await again(Self.many(2), .texts)
        XCTAssertEqual(s.model.under, "Stopped at the limit: these are the first 2 texts. Type something in the filter to see others.")
        XCTAssertTrue(s.model.instead == nil)
        await again(Self.many(2), .bytes)
        XCTAssertTrue(s.model.under?.hasPrefix("Stopped at the limit: the places") == true)
        await again(Self.many(2), .done, notRead: 4096)
        XCTAssertTrue(s.model.under?.hasSuffix("could not be read, so texts can be missing.") == true)
        var seen: [String] = []
        func empty(_ end: MemoryTextsFound.End = .done) async {
            await again([], end)
            XCTAssertTrue(s.model.under == nil)
            seen.append(s.model.instead ?? "")
        }
        await empty()
        await empty(.cancelled)
        s.model.readOnlyToo = true
        await empty()
        s.model.typed = "x"
        await empty()
        XCTAssertEqual(seen, ["No text of 5 or more characters was found. Memory that can only be read was left out.", "Stopped. No text was found until then.",
                              "No text of 5 or more characters was found.", "No text of 5 or more characters fits this filter."])
        for why in MemoryTextsStop.allCases {
            s.model.lookAgain()
            await serve(s)
            await s.rig.say(.textsStopped(number: number(s), why))
            XCTAssertEqual(s.model.instead, why.words)
        }
        s.model.lookAgain()
        await s.rig.answer(.failure(.busy))
        XCTAssertEqual(s.model.instead, MemoryNo.busy.words)
        await again(Self.many(2), .done)
        s.hands.ticks.forEach { $0.body() }
        await draw(s)
        await s.rig.answer(.failure(.textsGone))
        XCTAssertEqual(s.model.instead, MemoryNo.textsGone.words)
        XCTAssertTrue(s.hands.ticks.isEmpty)
    }

    func testStopAndASearchOfThePersonKeepWhatWasFound() async throws {
        let s = try await stage()
        await serve(s)
        s.model.stop()
        XCTAssertEqual(s.tool.asked.last, .stopTexts(keeps: true))
        await find(s, Self.many(2), end: .cancelled)
        XCTAssertEqual(s.model.under, "Stopped. These are the texts found until then.")
        XCTAssertEqual(try line(s, 1)[1], "text 1")
        // The look gives way.
        s.model.lookAgain()
        await serve(s)
        s.lab.session.send(.value("5"))
        s.lab.session.send(.search)
        XCTAssertEqual(s.tool.asked.last, .stopTexts(keeps: true))
        s.hands.texts = Self.many(2)
        await draw(s)
        await s.rig.answer(.success(.heard))
        await s.rig.say(.textsFound(MemoryTextsFound(number: number(s), count: 2, end: .cancelled)))
        XCTAssertEqual(s.model.under, "Stopped, so that your search can run. These are the texts found until then.")
        XCTAssertTrue(s.tool.asked.contains { if case .first = $0 { true } else { false } })
        await s.rig.answer(.success(.started))
        await serve(s)
        XCTAssertEqual(try line(s, 0)[1], "text 0", "they are read while the search runs")
        await s.rig.say(.done(found: 0))
        s.model.lookAgain()
        XCTAssertTrue(s.model.isLooking)
        XCTAssertFalse(s.model.gaveWay)
    }

    // MARK: when it asks

    func testACoveredWindowAsksNothing() async throws {
        let s = try await stage(isCovered: true)
        XCTAssertEqual(wishes(s), [], "not before it can be seen")
        await cover(s, false)
        await find(s, Self.many(3))
        XCTAssertEqual(s.hands.ticks.count, 1)
        let stale = s.hands.ticks, asked = s.tool.asked.count
        await cover(s, true)
        XCTAssertTrue(s.hands.running.count == stale.count, "only this row still holds the timer")
        stale.forEach { $0.body() }
        s.model.rowsSeen(1..<2)
        s.model.typed = "x"
        s.model.least = 8
        await draw(s)
        XCTAssertEqual(s.tool.asked.count, asked)
        XCTAssertTrue(s.hands.alarms.isEmpty)
        await cover(s, false)
        XCTAssertEqual(wishes(s).last, MemoryTextsWish(number: number(s), least: 8, typed: "x"))
        XCTAssertEqual(wishes(s).count, 2)
        // The filter still waits when the window is covered: the look begins when it is seen again.
        await find(s, Self.many(3))
        s.model.typed = "xy"
        await cover(s, true)
        XCTAssertTrue(s.hands.alarms.isEmpty)
        XCTAssertEqual(wishes(s).count, 2)
        await cover(s, false)
        XCTAssertEqual(wishes(s).last?.typed, "xy")
    }

    func testTheProgramEndsAndAnotherComes() async throws {
        let s = try await stage(Self.many(3))
        s.model.typed = "secret"
        await s.rig.say(.over(MemoryOver(.ended, "It ended.")))
        await draw(s)
        XCTAssertEqual(s.model.instead, "The program has ended.")
        XCTAssertEqual(try pane(s).table.numberOfRows, 0)
        XCTAssertTrue(s.hands.running.isEmpty)
        XCTAssertFalse(s.model.mayLookAgain)
        await s.rig.open(LabSessionRig.program(8, name: "Other\u{202E}"))
        await draw(s)
        XCTAssertEqual(s.model.program, "Other")
        XCTAssertEqual(s.model.typed, "", "typed for the one before")
        XCTAssertEqual(wishes(s).map(\.typed), [""])
        XCTAssertTrue(s.model.isLooking)
        s.lab.session.close()
        await draw(s)
        XCTAssertEqual(s.model.instead, "The program was closed.")
    }

    // MARK: what one can do

    private var clipboard: String? { Pasteboard.general.string(forType: .string) }

    func testTheMenuOfARow() async throws {
        let s = try await stage([Self.text(0, "first"), Self.text(1, "Здравей", .utf16), Self.text(2, "long", length: 100_000)])
        addTeardownBlock { @MainActor in _ = Pasteboard.general.clearContents() }
        Pasteboard.general.clearContents()
        XCTAssertEqual(try pane(s).menu(row: 1).items.filter { !$0.isSeparatorItem }.map(\.title),
                       ["Show Bytes", "Add to List", "Used By\u{2026}", "Copy Text", "Copy Address", "Name This Address\u{2026}"])
        try item(s, 1, "Show Bytes").press()
        XCTAssertTrue(s.model.openRow(0))
        XCTAssertEqual(s.hands.bytes, [Self.base + 0x100, Self.base])
        try item(s, 1, "Copy Text").press()
        XCTAssertEqual(clipboard, "Здравей")
        XCTAssertTrue(Pasteboard.general.types?.contains(NSPasteboard.PasteboardType(ClipboardCapture.concealedMarker)) == true)
        try item(s, 1, "Copy Address").press()
        XCTAssertEqual(clipboard, "0x120000100")
        try item(s, 1, "Add to List").press()
        let kept = s.lab.kept.list, id = try XCTUnwrap(kept.children(of: nil).first)
        XCTAssertEqual(kept[id]?.data?.kind, KeptLength(14).map { KeptKind.text(.utf16, $0, isEnded: false) })
        XCTAssertEqual(s.model.status, "Added 1 text to the list.")
        try item(s, 2, "Add to List").press()
        XCTAssertEqual(s.model.status, "Added 1 text to the list. A row of the list has 65,536 bytes at most.")
        var sheets: [NSWindow] = []
        try pane(s).present = { sheet, _ in sheets.append(sheet) }
        try item(s, 0, "Name This Address\u{2026}").press()
        XCTAssertEqual(sheets.count, 1)
        // Two rows: no address of one.
        let table = try pane(s).table
        table.selectRowIndexes([0, 1], byExtendingSelection: false)
        XCTAssertFalse(try item(s, 0, "Show Bytes").isEnabled)
        XCTAssertFalse(try item(s, 0, "Used By\u{2026}").isEnabled)
        XCTAssertFalse(try item(s, 0, "Name This Address\u{2026}").isEnabled)
        table.onCopy?()
        XCTAssertEqual(clipboard, "0x120000000\tfirst\n0x120000100\tЗдравей")
    }

    func testRowsThatAreNotHeldAreAskedForToCopyThem() async throws {
        let s = try await stage(Self.many(3000))
        addTeardownBlock { @MainActor in _ = Pasteboard.general.clearContents() }
        Pasteboard.general.clearContents()
        s.model.copyRows(IndexSet(0..<2500))
        await serve(s)
        let lines = (clipboard ?? "").split(separator: "\n")
        XCTAssertEqual(lines.count, 2500)
        XCTAssertTrue(lines.last?.hasSuffix("text 2499") == true)
        XCTAssertTrue(pages(s).allSatisfy { $0.count <= MemoryTextsPage.most })
        // Something else was copied while they were asked for.
        s.model.copyRows(IndexSet(0..<2500))
        await draw(s)
        Pasteboard.general.clearContents()
        Pasteboard.general.setString("other", forType: .string)
        await serve(s)
        XCTAssertEqual(clipboard, "other")
    }

    func testMeanTextIsCleanedEverywhere() async throws {
        let accents = "e" + String(repeating: "\u{301}", count: 400)
        let s = try await stage([Self.text(0, "ab\u{202E}cd\nef\u{200B}"), Self.text(1, accents)]), clean = "ab\\u{202E}cd\\u{A}ef\\u{200B}"
        addTeardownBlock { @MainActor in _ = Pasteboard.general.clearContents() }
        let label = try cell(s, 0, 1)
        XCTAssertEqual(label.stringValue, clean)
        XCTAssertEqual(label.toolTip, clean)
        XCTAssertTrue(s.model.rowSpoken(0).hasPrefix(clean + ", "))
        try item(s, 0, "Copy Text").press()
        XCTAssertEqual(clipboard, clean)
        XCTAssertEqual(try cell(s, 1, 1).stringValue, accents)
        let table = try pane(s).table
        XCTAssertEqual(table.rect(ofRow: 1).height, table.rect(ofRow: 0).height)
        // No way to write out what is held shows a text.
        XCTAssertFalse("\(s.hands.texts)".contains("cd"))
    }

    // MARK: the window

    func testTheLabOpensOneWindowAndClosesIt() async throws {
        _ = ThemeStore.shared
        let rig = LabSessionRig(), hands = Hands(), model = lab(rig), lab = ProcessLabWindow { model }
        (lab.present, lab.rememberFrame, lab.isCovered, lab.quitting) = ({ _ in }, { _ in }, { _ in false }, NotificationCenter())
        lab.makeTexts = { self.make($0, hands) }
        lab.makeRegions = { session in
            let held = ProcessLabRegionsWindow(ProcessLabRegions(session: session, map: { _, _ in nil }))
            (held.present, held.rememberFrame, held.isCovered) = ({ _ in }, { _ in }, { _ in true })
            return held
        }
        lab.show()
        addTeardownBlock { @MainActor in lab.close() }
        await rig.open()
        model.run(.texts)
        let first = try XCTUnwrap(lab.texts), window = try XCTUnwrap(first.window)
        XCTAssertEqual(window.title, "Texts in Memory")
        XCTAssertFalse(window.isExcludedFromWindowsMenu, "listed, as the windows of the files and the regions")
        XCTAssertFalse(window.isRestorable)
        window.contentMinSize = .zero
        AppDelegate.applyThemedWindowSizing([window], scale: 1)
        XCTAssertEqual(window.contentMinSize, NSSize(width: 640, height: 320))
        model.showRegions()
        try XCTUnwrap(lab.regions).model.showTexts?()
        XCTAssertTrue(lab.texts === first, "one window")
        XCTAssertEqual(hands.presented, 2)
        await rig.settle()
        XCTAssertTrue(first.model.isLooking)
        first.close()
        XCTAssertEqual(rig.tool.asked.last, .stopTexts(keeps: false), "the tool keeps no places")
        XCTAssertTrue(lab.texts == nil)
        XCTAssertTrue(hands.running.isEmpty)
        model.run(.texts)
        let second = try XCTUnwrap(lab.texts)
        await rig.settle()
        lab.close()
        XCTAssertTrue(second.window == nil, "it closes with the lab")
        XCTAssertEqual(rig.tool.asked.last, .stopTexts(keeps: false))
    }

    func testNothingIsCutAtTheSmallestSize() async throws {
        let s = try await stage(Self.many(40), size: ProcessLabMemoryTextsView.smallestSize(scale: ThemeRuntime.scale)), root = try XCTUnwrap(s.window.contentView)
        func least() -> CGFloat { NSHostingController(rootView: ProcessLabMemoryTextsView(model: s.model).environment(\._accessibilityReduceMotion, true)).sizeThatFits(in: NSSize(width: 10, height: 10)).width }
        s.model.least = 64
        XCTAssertLessThanOrEqual(least(), root.bounds.width, "every control has its room, and the field some")
        let fields = Self.views(NSTextField.self, in: root).filter(\.isEditable)
        XCTAssertEqual(fields.compactMap { $0.accessibilityLabel() }, [ProcessLabMemoryTextsView.voice])
        XCTAssertGreaterThan(fields.first?.bounds.width ?? 0, 100)
        XCTAssertEqual(try pane(s).table.accessibilityLabel(), "Texts in the memory")
    }

    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        try await pictures { try $1.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\($0).png")) }
    }

    private func pictures(_ put: (String, Data) throws -> Void) async throws {
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        for isDark in [true, false] {
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            let look = NSAppearance(named: isDark ? .darkAqua : .aqua)
            NSApp?.appearance = look
            let s = try await stage(size: isDark ? nil : ProcessLabMemoryTextsView.smallestSize(scale: ThemeRuntime.scale))
            s.window.appearance = look   // the tick and the menu go by ThemeStore, which stays dark here: in light they cannot be seen
            func take(_ name: String) async throws {
                await draw(s)
                let page = try XCTUnwrap(s.window.contentView)
                for view in Self.views(NSView.self, in: page) { view.clipsToBounds = true }
                let picture = try XCTUnwrap(page.bitmapImageRepForCachingDisplay(in: page.bounds))
                page.cacheDisplay(in: page.bounds, to: picture)
                try put("\(name)-\(isDark ? "dark" : "light-small")", try XCTUnwrap(picture.representation(using: .png, properties: [:])))
            }
            await serve(s)
            await s.rig.say(.textsProgress(MemoryTextsProgress(number: number(s), done: 459, all: 1000, texts: 1204)))
            try await take("1-working")
            var texts = (0..<60).map { Self.text($0, ["player name", "Score: 1,250", "C:\\save\\slot1.dat", "a line\nand one more", "https://example.com/a"][$0 % 5] + " \($0)", $0 % 4 == 3 ? .utf16 : .utf8) }
            texts[2] = Self.gone(2, .noText)
            texts[5] = Self.gone(5, .unreadable)
            await find(s, texts)
            try pane(s).table.selectRowIndexes([1], byExtendingSelection: false)
            try await take("2-full")
            s.model.lookAgain()
            await find(s, texts, end: .texts, notRead: 1 << 20)
            try await take("3-limit")
            s.model.typed = "nothing has this"
            s.model.lookAgain()
            await find(s, [])
            try await take("4-empty")
            s.held.close()
        }
    }
}
