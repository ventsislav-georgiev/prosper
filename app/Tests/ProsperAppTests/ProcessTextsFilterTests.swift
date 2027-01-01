import AppKit
import ProsperClipboard
import ProsperCore
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp
@testable import StatsCore

private func made(_ place: Int, _ text: String, length: Int? = nil) -> MemoryText {
    MemoryText(address: 0x10000 + 0x40 * UInt64(place), length: UInt32(length ?? text.utf8.count), form: .utf8, now: .text(Array(text.utf8)))
}

/// #3566: a filter over the texts that were found, and its window. The tool and the texts are made up; no window is shown, no program is read.
@MainActor
final class ProcessTextsFilterTests: XCTestCase {
    private typealias Rig = ProcessTextsWindowTests.Rig
    /// An expression that looks at this text for ages.
    private static let ages = "(a+)+$", slow = String(repeating: "a", count: 1_000) + "!"

    /// A look with so many texts is done. `atOnce`: of one answer of the tool.
    private func found(_ count: Int, atOnce: Int = 1_000, _ put: (TextsTool) -> Void = { _ in }) async throws -> (Rig, ProcessTextsModel, TextsTool) {
        let r = Rig()
        addTeardownBlock { @MainActor in r.done() }
        XCTAssertTrue(r.open() == nil)
        await r.say(.opened)
        let model = try r.model(), tool = try r.tool()
        model.say = { _ in }
        (tool.hasMemory, tool.mostRows) = (true, atOnce)
        put(tool)
        model.find()
        try await r.found(count)
        await eventually("the first rows") { count == 0 || model.rowText(0, "text").text != ProcessTextsModel.notRead }
        return (r, model, tool)
    }
    private func begin(_ model: ProcessTextsRows, _ typed: String, isExpression: Bool = false, matchesCase: Bool = false) {
        model.askFilter()
        model.question = ProcessTextsQuestion(typed: typed, isExpression: isExpression, matchesCase: matchesCase)
        model.beginFilter()
    }
    /// The newest one.
    private func filter(_ r: Rig) throws -> ProcessTextsFilter { try XCTUnwrap(r.texts.filtered.last?.model) }
    private func filtered(_ r: Rig, _ model: ProcessTextsRows, _ typed: String, isExpression: Bool = false, matchesCase: Bool = false) async throws -> ProcessTextsFilter {
        begin(model, typed, isExpression: isExpression, matchesCase: matchesCase)
        let filter = try filter(r)
        await eventually("its end") { !filter.isFiltering }
        return filter
    }
    /// The first ten of many texts are looked at, and the tool is asked for the next ones.
    private func halfway(_ r: Rig, _ model: ProcessTextsRows, _ tool: TextsTool) async throws -> ProcessTextsFilter {
        tool.mostRows = 10
        tool.hold()
        begin(model, "text")
        let filter = try filter(r)
        await eventually("asked") { tool.waiting == 1 }
        tool.step()
        await eventually("ten of them") { filter.state == .filtering(10) && tool.waiting == 1 }
        return filter
    }
    private func places(_ filter: ProcessTextsFilter) async -> [Int] {
        filter.rowsSeen(0..<filter.rowCount)
        await eventually("read") { filter.rowCount == 0 || filter.row(filter.rowCount - 1) != nil }
        return (0..<filter.rowCount).compactMap { filter.row($0).map { Int(($0.address - 0x10000) / 0x40) } }
    }
    private func line(_ model: ProcessTextsRows, _ row: Int) -> String { model.rowText(row, "text").text }
    private func pane(_ window: NSWindow?) throws -> ProcessLabRowsPane { try XCTUnwrap(ProcessFilesPageTests.views(ProcessLabRowsPane.self, in: window?.contentView).first) }
    private func key(_ letter: String, _ code: UInt16) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil, characters: letter,
                                       charactersIgnoringModifiers: letter, isARepeat: false, keyCode: code))
    }
    private func isOfTexts(_ question: MemoryAsk) -> Bool { if case .texts = question { true } else { false } }

    // MARK: the question

    func testWhatFits() async throws {
        let (r, model, _) = try await found(7) { tool in
            for (place, text) in ["Alpha one", "alpha two", "\u{DC}ber alles", "beta 12", "gamma\nline"].enumerated() { tool.put(made(place, text), at: place) }
            tool.put(MemoryText(address: 0x10140, length: 9, form: .utf8, now: .noText), at: 5)
            tool.put(MemoryText(address: 0x10180, length: 9, form: .utf8, now: .unreadable), at: 6)
        }
        let rows: [(typed: String, isExpression: Bool, matchesCase: Bool, fits: [Int])] = [
            ("alpha", false, false, [0, 1]), ("alpha", false, true, [1]), ("uber", false, false, [2]), ("uber", false, true, []),
            ("^a.*(one|two)$", true, false, [0, 1]), ("^a", true, true, [1]), (#"\d+"#, true, false, [3]), (#"\d+"#, false, false, []), ("12", false, false, [3]),
            (".", true, false, [0, 1, 2, 3, 4]),
        ]
        for row in rows {
            let filter = try await filtered(r, model, row.typed, isExpression: row.isExpression, matchesCase: row.matchesCase)
            let places = await places(filter)
            XCTAssertEqual(places, row.fits, "\(row.fits.count) fit")
            XCTAssertEqual(filter.instead, row.fits.isEmpty ? "No text fits." : nil)
            XCTAssertTrue(filter.under == nil)
            try XCTUnwrap(r.texts.filtered.last).window.close()
        }
    }

    func testTheQuestion() async throws {
        let r = Rig()
        addTeardownBlock { @MainActor in r.done() }
        XCTAssertTrue(r.open() == nil)
        let model = try r.model()
        var said: [String] = []
        model.say = { said.append($0) }
        func isGrey(_ why: String, _ line: UInt = #line) {
            XCTAssertEqual(model.whyNoFilter, why, line: line)
            model.askFilter()
            XCTAssertTrue(model.question == nil, line: line)
        }
        isGrey(ProcessTextsModel.isOld)
        await r.say(.opened)
        isGrey(ProcessTextsModel.noTexts)
        model.find()
        isGrey(ProcessTextsModel.stillLooks)
        try await r.found(0)
        isGrey(ProcessTextsModel.noTexts)
        model.find()
        try await r.found(3, .cancelled)
        XCTAssertTrue(model.whyNoFilter == nil, "what a stopped look has found can be filtered")

        model.askFilter()
        await r.settle()
        let field = try XCTUnwrap(model.questionField)
        XCTAssertTrue(field.currentEditor() != nil, "the keys go into the field")
        func press(_ selector: Selector) { _ = field.delegate?.control?(field, textView: NSTextView(), doCommandBy: selector) == true || field.sendAction(field.action, to: field.target) }
        press(#selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(r.texts.filtered.count, 0, "nothing is typed")
        model.question?.typed = "(a"
        XCTAssertTrue(model.question?.mayBegin == true && model.question?.whyNot(model.locale) == nil, "control: as a text it is one")
        model.question?.isExpression = true
        XCTAssertEqual(model.question?.whyNot(model.locale), ProcessTextsQuestion.wrong)
        XCTAssertEqual(model.question?.mayBegin, false)
        press(#selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(r.texts.filtered.count, 0)
        XCTAssertEqual(said.last, ProcessTextsQuestion.wrong)
        model.question = ProcessTextsQuestion(typed: String(repeating: "x", count: 1_001))
        XCTAssertEqual(model.question?.mayBegin, false)
        XCTAssertEqual(model.question?.whyNot(Locale(identifier: "en_US")), "A filter takes 1,000 characters at most.")

        press(#selector(NSResponder.cancelOperation(_:)))
        XCTAssertTrue(model.question == nil, "Escape leaves")
        model.askFilter()
        XCTAssertEqual(model.question, ProcessTextsQuestion(), "what was typed is not offered again")
        model.question?.typed = "text"
        await r.settle()
        let again = try XCTUnwrap(model.questionField)
        XCTAssertTrue(again.delegate?.control?(again, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:))) == true || again.sendAction(again.action, to: again.target))
        XCTAssertEqual(r.texts.filtered.count, 1, "Return begins")
        XCTAssertTrue(model.question == nil)
        model.askFilter()
        model.question?.typed = "text"
        r.ends.last?()
        XCTAssertTrue(model.question == nil, "it goes with the access")
        isGrey(ProcessTextsModel.isOld)
    }

    // MARK: an expression that takes too long

    func testASlowExpressionLeavesTheTextOut() async throws {
        let matcher = ProcessTextsQuestion(typed: Self.ages, isExpression: true).matcher, began = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let part = ProcessTextsCheck.look([made(0, Self.slow)], matcher, room: 9, limit: ProcessTextsCheck.limit)
        XCTAssertEqual([part.fitting.count, part.looked, part.slow], [0, 1, 1])
        XCTAssertLessThan(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - began, 1_000_000_000, "processor time, so a busy Mac changes nothing")
        XCTAssertEqual(ProcessTextsCheck.limit, 50_000_000)

        let (r, model, _) = try await found(20) { tool in for place in 0..<12 { tool.put(made(place, Self.slow), at: place) }; for place in 12..<20 { tool.put(made(place, "aa"), at: place) } }
        let filter = try await filtered(r, model, Self.ages, isExpression: true)
        XCTAssertEqual(filter.state, .ended(.done))
        XCTAssertEqual(filter.under, "12 texts took too long to check.")
        let places = await places(filter)
        XCTAssertEqual(places, Array(12..<20))
    }

    /// Without a limit it would go on for years. That Stop arrives shows that the main thread is free.
    func testStopInTheMiddleOfOneText() async throws {
        let (r, model, tool) = try await found(3, atOnce: 1) { $0.put(made(0, "aa"), at: 0); $0.put(made(1, Self.slow), at: 1) }
        let source = try XCTUnwrap(model.source), matcher = ProcessTextsQuestion(typed: Self.ages, isExpression: true).matcher
        let filter = ProcessTextsFilter(model.program, line: r.bytes.line, source, matcher, limit: .max)
        filter.say = { _ in }
        filter.take(.open)
        let before = tool.pages.count
        filter.isVisible = true
        filter.begin()
        await eventually("in the second text") { tool.pages.count == before + 2 && filter.state == .filtering(1) }
        await r.settle()
        XCTAssertTrue(filter.isFiltering)
        filter.stopFiltering()
        XCTAssertEqual(filter.state, .ended(.stopped))
        XCTAssertEqual([filter.rowCount, tool.pages.count], [1, before + 2])
        XCTAssertEqual(filter.under, "Stopped. These are the texts found until then.")

        // And the work itself ends.
        let slow = made(0, Self.slow), work = Task.detached { ProcessTextsCheck.look([slow], matcher, room: 1, limit: .max) }
        work.cancel()
        let part = await work.value
        XCTAssertEqual([part.looked, part.slow], [0, 0])
    }

    // MARK: how it ends

    func testAHundredThousandResults() async throws {
        let (r, model, tool) = try await found(150_000)
        let before = tool.pages.count, filter = try await filtered(r, model, "text")
        XCTAssertEqual(filter.rowCount, 100_000)
        XCTAssertEqual(filter.under, "Stopped at \(100_000.formatted()) results.")
        XCTAssertEqual(tool.pages.count - before, 100)
        XCTAssertTrue(tool.pages.allSatisfy { $0.count <= 1_000 })
        await r.settle()
        let table = try pane(r.texts.filtered.last?.window).table
        XCTAssertEqual(table.numberOfRows, 100_000)
        table.scrollRowToVisible(99_999)
        await eventually("read where it came to rest") { self.line(filter, 99_999) == "text 99999" }
    }

    func testProgressAndStop() async throws {
        let (r, model, tool) = try await found(300), filter = try await halfway(r, model, tool)
        XCTAssertEqual(filter.countWords, "10 of 300 texts")
        XCTAssertEqual(filter.done ?? 0, 1 / 30, accuracy: 0.001)
        XCTAssertEqual(filter.instead, ProcessTextsFilter.filtering)
        XCTAssertEqual(filter.whyNoFilter, ProcessTextsFilter.stillFilters)
        filter.stopFiltering()
        XCTAssertEqual([filter.rowCount, filter.isFiltering ? 1 : 0], [10, 0])
        XCTAssertEqual(filter.under, "Stopped. These are the texts found until then.")
        tool.go()
        await eventually("its rows") { self.line(filter, 9) == "text 9" }
        XCTAssertEqual(filter.rowCount, 10, "the late answer is nobody's")
    }

    func testANewLookAndAClosedWindowEndIt() async throws {
        for isClosed in [false, true] {
            let (r, model, tool) = try await found(300), child = try await filtered(r, model, "1"), count = child.rowCount
            XCTAssertGreaterThan(count, 100)
            await eventually("its rows, so that the next question is the filter's") { self.line(child, 0) == "text 1" }
            let filter = try await halfway(r, model, tool), ofChild = try await { () async throws -> ProcessTextsFilter in
                self.begin(child, "2")
                return try self.filter(r)
            }()
            if isClosed { try r.window().close() } else { model.find() }
            XCTAssertEqual(filter.state, .ended(.gone(isClosed ? .closed : .again)))
            XCTAssertEqual(filter.under, isClosed ? "The filter ended early: the window with the texts was closed." : "The filter ended early: the texts were looked for again.")
            XCTAssertTrue(ofChild.isFiltering, "a list by address needs no look")
            tool.go()
            await eventually("the other one's end") { ofChild.state == .ended(.done) }
            XCTAssertEqual(ofChild.rowCount, (0..<300).filter { "\($0)".contains("1") && "\($0)".contains("2") }.count)
            XCTAssertEqual(filter.rowCount, 10, "the late answer is nobody's")
            await r.settle()
            await eventually("by address they live on") { self.line(filter, 0) == "text 0" }
            XCTAssertEqual(r.desk.state, .open)
            r.done()
        }
    }

    func testAFilterOfAFilter() async throws {
        let (r, model, tool) = try await found(3_000), first = try await filtered(r, model, "1")
        try r.window().close()
        let before = tool.questions.count, second = try await filtered(r, first, "2")
        XCTAssertEqual(second.state, .ended(.done))
        XCTAssertEqual(second.countWords, "\((0..<3_000).filter { "\($0)".contains("1") && "\($0)".contains("2") }.count) texts")
        XCTAssertFalse(tool.questions.dropFirst(before).contains(where: isOfTexts), "by address")
        XCTAssertEqual(r.tools.count, 1, "nobody is asked again")
        for case .values(let spots) in tool.questions { XCTAssertTrue(spots.count <= 1_000 && spots.reduce(0) { $0 + $1.count } <= 256 << 10) }
        let none = try await filtered(r, second, "nothing of it")
        XCTAssertEqual(none.instead, "No text fits.")
        XCTAssertEqual(none.whyNoFilter, ProcessTextsFilter.noTexts)
    }

    // MARK: the access

    func testEachEndOfTheAccessDuringAFilter() async throws {
        let ends: [(String, @MainActor @Sendable (Rig) async -> Void, String)] = [
            ("lock", { $0.ends.last?() }, ProcessMemoryDesk.Reason.locked.sentence), ("Process Lab", { $0.takers.last?() }, ProcessMemoryDesk.Reason.lab.sentence),
            ("the switch", { $0.desk.turn(on: false) }, ProcessMemoryDesk.Reason.off.sentence),
            ("the program", { await $0.say(.over(MemoryOver(.ended, "The program has ended."))) }, "The program has ended."),
            ("ten minutes", { await $0.say(.over(MemoryOver(.stopped, "Access ended after ten minutes without use."))) }, "Access ended after ten minutes without use."),
        ]
        XCTAssertGreaterThan(ends.count, 4)
        for (name, end, words) in ends {
            let (r, model, tool) = try await found(300), filter = try await halfway(r, model, tool)
            await end(r)
            XCTAssertEqual(filter.state, .ended(.cutOff), name)
            XCTAssertEqual(filter.phase, .over(words), name)
            XCTAssertEqual(filter.under, "The access ended before the filter was done.", name)
            let count = tool.questions.count
            tool.go()
            await r.settle()
            XCTAssertEqual([filter.rowCount, tool.questions.count], [10, count], name)
            XCTAssertEqual(filter.whyNoFilter, filter.oldWords, name)
            r.done()
        }
    }

    func testWhatIsThereStaysAsOldAndNothingBeginsByItself() async throws {
        let (r, model, tool) = try await found(300), filter = try await filtered(r, model, "text")
        await eventually("read") { self.line(filter, 0) == "text 0" }
        XCTAssertTrue(filter.access == nil)
        r.ends.last?()
        XCTAssertEqual(line(filter, 0), "text 0")
        XCTAssertTrue(filter.access?.hasPrefix("Old texts, read on ") == true)
        XCTAssertTrue(filter.access?.hasSuffix(ProcessMemoryDesk.Reason.locked.sentence) == true)
        XCTAssertTrue(filter.openRow(0))
        XCTAssertEqual(filter.note, filter.oldWords)
        let count = tool.questions.count
        filter.rowsSeen(200..<210)
        filter.askFilter()
        await r.settle()
        XCTAssertEqual([tool.questions.count, r.tools.count], [count, 1])
        // Asked again by the person: what is on screen is read, and nothing is filtered or looked for.
        filter.askAgain()
        XCTAssertEqual(filter.phase, .asking)
        let new = try r.tool()
        new.hasMemory = true
        new.put(made(3, "others"), at: 3)   // as long as what was found there
        filter.rowsSeen(0..<10)
        await r.say(.opened)
        await eventually("read once more") { self.line(filter, 3) == "others" }
        XCTAssertFalse(new.questions.contains { if case .values = $0 { false } else { true } })
        XCTAssertEqual(filter.state, .ended(.done))
        // It holds the access alone, and the last one that is closed ends it.
        try r.window().close()
        XCTAssertEqual(r.desk.state, .open)
        try XCTUnwrap(r.texts.filtered.first).window.close()
        XCTAssertEqual(r.desk.state, .closed)
    }

    /// Asked for again from another kind of window, after another program was open in between.
    func testAskedForAgainFromTheBytes() async throws {
        let (r, model, _) = try await found(3), filter = try await filtered(r, model, "text")
        try r.window().close()
        XCTAssertTrue(r.bytes.open(filter.program, ProcessTextsWindowTests.stack, in: r.map, readMap: { nil }) == nil)
        r.ends.last?()
        XCTAssertTrue(r.open(LabSessionRig.program(9)) == nil)
        await r.say(.opened)
        r.ends.last?()
        try XCTUnwrap(r.bytes.windows.first).model.askAgain()
        XCTAssertEqual(filter.phase, .asking)
        await r.say(.opened)
        try XCTUnwrap(r.bytes.windows.first).window.close()
        XCTAssertEqual(r.desk.state, .open, "the filtered texts hold it")
        XCTAssertEqual(filter.phase, .open)
        try XCTUnwrap(r.texts.filtered.first).window.close()
        XCTAssertEqual(r.desk.state, .closed)
    }

    func testCoveredItAsksForNoRowsAndTheFilterGoesOn() async throws {
        let (r, model, tool) = try await found(300), filter = try await halfway(r, model, tool)
        await r.cover(true)
        tool.step()
        await eventually("the next ten") { tool.waiting == 1 }
        XCTAssertEqual(filter.state, .filtering(10), "not drawn")
        await r.cover(false)
        XCTAssertEqual(filter.state, .filtering(20), "control: seen again")
        await r.cover(true)
        let before = tool.questions.count
        tool.go()
        await eventually("its end") { filter.state == .ended(.done) }
        await r.settle()
        XCTAssertTrue(tool.questions.dropFirst(before).allSatisfy(isOfTexts), "no row is read")
        await r.cover(false)
        await eventually("seen again") { self.line(filter, 0) == "text 0" }
    }

    // MARK: the rows

    func testATextThatChangedSince() async throws {
        let (r, model, tool) = try await found(4), filter = try await filtered(r, model, "text"), window = try XCTUnwrap(r.texts.filtered.first?.window)
        await eventually("read") { self.line(filter, 3) == "text 3" }
        tool.put(made(0, "other!"), at: 0)
        tool.put(MemoryText(address: 0x10040, length: 6, form: .utf8, now: .noText), at: 1)
        tool.put(MemoryText(address: 0x10080, length: 6, form: .utf8, now: .unreadable), at: 2)
        await r.settle()
        XCTAssertEqual(line(filter, 0), "text 0", "no beat")
        XCTAssertTrue(window.performKeyEquivalent(with: try key("r", 15)))
        await eventually("Command-R") { self.line(filter, 0) == "other!" }
        XCTAssertEqual((1..<4).map { line(filter, $0) }, [ProcessTextsModel.noText, ProcessTextsModel.unreadable, "text 3"])
        XCTAssertEqual(filter.rowCount, 4)
        let again = try await filtered(r, filter, "text")
        XCTAssertEqual(again.rowCount, 1, "as they are now")
    }

    func testMenuCopyAndKeys() async throws {
        addTeardownBlock { @MainActor in _ = Pasteboard.general.clearContents() }
        let (r, model, tool) = try await found(3_000) { $0.put(made(0, "text\nline"), at: 0) }, filter = try await filtered(r, model, "text")
        await eventually("read") { self.line(filter, 1) == "text 1" }
        let window = try XCTUnwrap(r.texts.filtered.first?.window), pane = try pane(window)
        XCTAssertEqual(pane.table.tableColumns.map(\.headerCell.stringValue), ["Address", "Text"])
        XCTAssertEqual(pane.menu(row: 1).items.filter { !$0.isSeparatorItem }.map(\.title), ["Show Bytes", "Copy Text", "Copy Address", "Copy"])
        pane.table.selectRowIndexes([0, 1], byExtendingSelection: false)
        pane.table.onCopy?()
        XCTAssertEqual(Pasteboard.general.string(forType: .string), "0x10000\ttext line\n0x10040\ttext 1")
        XCTAssertEqual(Pasteboard.general.types?.contains(NSPasteboard.PasteboardType(ClipboardCapture.concealedMarker)), true)
        filter.copy([2_500, 2_501], .text)
        await eventually("read for it") { Pasteboard.general.string(forType: .string) == "text 2500\ntext 2501" }
        XCTAssertFalse(tool.questions.isEmpty)
        filter.copy(IndexSet(0..<3_000), .address)
        await eventually("all") { Pasteboard.general.string(forType: .string)?.split(separator: "\n").count == 3_000 }

        pane.table.selectRowIndexes([1], byExtendingSelection: false)
        XCTAssertTrue(pane.table.onOpen?(1) ?? false, "Return")
        await eventually("its bytes") { r.bytes.windows.first?.model.view?.selection?.range == 0x10040...0x10045 }
        XCTAssertTrue(window.performKeyEquivalent(with: try key("f", 3)))
        XCTAssertTrue(filter.question != nil)
        XCTAssertFalse(filter.key(try key("x", 7)), "for somebody else")
        XCTAssertEqual(filter.rowSpoken(1), "text 1, UTF-8, 6 bytes, at 0x10040")
    }

    // MARK: the windows

    func testFiveWindowsAndNotASixth() async throws {
        let (r, model, _) = try await found(3)
        for _ in 0..<5 { _ = try await filtered(r, model, "text") }
        XCTAssertEqual(Set(r.texts.filtered.map(\.window.title)), ["Filtered Texts"])
        begin(model, "text")
        XCTAssertEqual(r.texts.filtered.count, 5)
        XCTAssertEqual(model.note, ProcessTextsWindows.filteredFull)
        XCTAssertEqual(model.question?.typed, "text", "it can be begun when one is closed")
        XCTAssertEqual(r.texts.windows.count, 1)
        r.texts.close(of: model.program.id)
        XCTAssertEqual([r.texts.filtered.count, r.texts.windows.count], [0, 0], "with the window of the program")
    }

    func testTheInspectorTurnedOffClosesThem() async throws {
        let (r, model, tool) = try await found(300), filter = try await halfway(r, model, tool)
        r.texts.extLive = false
        XCTAssertEqual([r.texts.filtered.count, filter.isFiltering ? 1 : 0], [0, 0])
        XCTAssertEqual(r.desk.state, .closed)
    }

    /// Nothing that was typed or found leaves the window.
    func testWhatWasTypedIsNowhere() async throws {
        let (r, model, _) = try await found(3), filter = try await filtered(r, model, "text"), window = try XCTUnwrap(r.texts.filtered.first?.window)
        XCTAssertTrue(!window.isRestorable && window.title == "Filtered Texts" && window.identifier == ProcessTextsWindows.filteredIdentifier && window.frameAutosaveName.isEmpty)
        XCTAssertEqual(Mirror(reflecting: filter).children.first { $0.label == "matcher" }.map { "\($0.value)" }, "nil", "forgotten when it began")
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/ProsperApp/ProcessWindow")
        for file in ["ProcessTextsRows", "ProcessTextsModel", "ProcessTextsFilter", "ProcessTextsFilterWindow"] {
            let text = try String(contentsOf: source.appendingPathComponent(file + ".swift"), encoding: .utf8)
            XCTAssertFalse(text.contains(#/\bLog\b|Logger|os_log|\bprint\(|NSLog|UserDefaults|Preferences|AppStorage|FileManager|\.write\(/#.wordBoundaryKind(.simple)), file)
        }
    }

    func testTheButtonInTheWindowOfTheBytes() async throws {
        let r = Rig(), program = LabSessionRig.program(7)
        addTeardownBlock { @MainActor in r.done() }
        XCTAssertTrue(r.bytes.open(program, ProcessTextsWindowTests.stack, in: r.map, readMap: { nil }) == nil)
        await r.say(.opened)
        let bytes = try XCTUnwrap(r.bytes.windows.first).model
        bytes.findTexts()
        XCTAssertEqual([r.texts.windows.count, r.tools.count], [1, 1], "on the same access")
        XCTAssertEqual(try r.model().phase, .open)
        XCTAssertFalse(try r.tool().wishes.contains { _ in true }, "the look waits for the person")
        bytes.findTexts()
        XCTAssertEqual(r.texts.windows.count, 1)
        XCTAssertTrue(bytes.note == nil)
        r.texts.extLive = false
        bytes.findTexts()
        XCTAssertEqual(bytes.note?.text, ProcessMemoryDesk.isOff, "why not stands in its window")
    }

    // MARK: how it feels

    /// The tool answers on a queue of its own, as the real one does. What the main thread does of the work is small, whatever else the Mac does.
    func testTheMainThreadIsFree() async throws {
        let (r, model, tool) = try await found(300_000)
        tool.queue = DispatchQueue(label: "made-up tool")
        func now(_ clock: clockid_t) -> UInt64 { clock_gettime_nsec_np(clock) }
        let clock = ContinuousClock.now, main = now(CLOCK_THREAD_CPUTIME_ID), whole = now(CLOCK_PROCESS_CPUTIME_ID)
        begin(model, "text 29", isExpression: true)
        let filter = try filter(r)
        var longest = Duration.zero
        while filter.isFiltering {
            let before = ContinuousClock.now
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
            longest = max(longest, ContinuousClock.now - before)
            try await Task.sleep(for: .milliseconds(1))
            if ContinuousClock.now - clock > .seconds(300) { break }
        }
        let onMain = now(CLOCK_THREAD_CPUTIME_ID) - main, all = now(CLOCK_PROCESS_CPUTIME_ID) - whole
        XCTAssertEqual(filter.state, .ended(.done))
        XCTAssertEqual(filter.rowCount, (0..<300_000).filter { "\($0)".hasPrefix("29") }.count)
        print("300,000 made-up texts: \(ContinuousClock.now - clock), the main thread waited \(longest) at most, \(onMain / 1_000_000) of \(all / 1_000_000) ms of processor time on it")
        XCTAssertLessThan(onMain, all / 2)
    }

    // MARK: the look

    func testNothingIsCutInTheSmallestWindow() async throws {
        _ = ThemeStore.shared
        let (r, model, _) = try await found(2_000), filter = try await filtered(r, model, "text"), window = try XCTUnwrap(r.texts.filtered.first?.window)
        filter.askFilter()
        filter.question = ProcessTextsQuestion(typed: "(a", isExpression: true)
        filter.tell(ProcessTextsWindows.filteredFull)
        window.setContentSize(ProcessTextsFilterView.smallestSize(scale: ThemeRuntime.scale))
        await r.settle()
        let content = try XCTUnwrap(window.contentView), pane = try pane(window), field = try XCTUnwrap(filter.questionField)
        XCTAssertEqual(content.bounds.width, ProcessTextsFilterView.smallestSize(scale: ThemeRuntime.scale).width, accuracy: 1)
        XCTAssertGreaterThan(pane.scroll.contentView.bounds.height, 60, "the rows have room under all sentences")
        XCTAssertGreaterThan(field.bounds.width, 60, "and the field beside its buttons")
        for view in [pane, field] { XCTAssertTrue(content.bounds.insetBy(dx: -1, dy: -1).contains(view.convert(view.bounds, to: content))) }
    }

    /// Pictures for a person, only with PROSPER_RENDER_DIR.
    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map({ URL(fileURLWithPath: $0) }) else { throw XCTSkip("no folder") }
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        for isDark in [true, false] {
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            let look = NSAppearance(named: isDark ? .darkAqua : .aqua)
            NSApp?.appearance = look
            let (r, model, tool) = try await found(300_000) { tool in
                for place in 0..<12 { tool.put(made(place, Self.slow), at: place) }
                tool.put(made(13, "aaa a longer text"), at: 13)
            }
            func take(_ window: NSWindow?, _ name: String) async throws {
                let window = try XCTUnwrap(window)
                window.appearance = look
                if !isDark { window.setContentSize(window.contentMinSize) }
                await r.settle()
                try ProcessToolbarTests.picture(XCTUnwrap(window.contentView), to: dir.appendingPathComponent("process-filter-\(name)-\(isDark ? "dark" : "light-narrow").png"))
            }
            model.askFilter()
            model.question = ProcessTextsQuestion(typed: "(a+", isExpression: true)
            try await take(r.window(), "1-question")
            model.leaveFilter()
            tool.hold()
            begin(model, "(a+)+$|text 1|longer", isExpression: true)
            let filter = try filter(r), window = r.texts.filtered.last?.window
            await eventually("asked") { tool.waiting == 1 }
            for _ in 0..<41 {
                let looked = filter.state
                tool.step()
                await eventually("the next") { tool.waiting == 1 && filter.state != looked }
            }
            try await take(window, "2-filtering")
            tool.go()
            await eventually("its end") { !filter.isFiltering }
            await r.settle()
            await eventually("read") { filter.row(0) != nil }
            try await take(window, "3-found")
            r.ends.last?()
            try await take(window, "4-over")
        }
    }
}
