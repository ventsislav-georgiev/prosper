import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3430: the window "Process Log" and the small window of an ended program, built and never shown.
@MainActor
final class ProcessLogWindowTests: XCTestCase {
    @MainActor private final class Rig {
        let mac = LogMac(), feed: ProcessFeed, main = ProcessInspectorWindow(), detail = DetailFake()
        var presented = 0, isCovered = false, isKept = false, look: ProcessLook = .ended, asked: [ProcessIdentity] = [], opened: [NSWindow] = [], shown: [URL] = [], spoken: [String] = []
        var log: ProcessLogWindow { main.log }
        var book: ProcessLogBook { main.log.book }
        init(_ rows: [ProcessRow] = [fakeProcess(7)]) {
            let mac = mac, detail = detail
            feed = ProcessFeed(rows)
            main.present = { _ in }
            main.rememberFrame = { _ in }
            main.isCovered = { _ in false }
            main.makeModel = { [unowned self] in feed.model(coloursOff: []) }
            main.look = { [unowned self] in asked.append($0); return look }
            main.details.present = { [unowned self] in opened.append($0) }
            (main.details.rememberFrame, main.details.keepFrame) = ({ _, _ in }, { _ in })
            main.details.isCovered = { _ in true }
            main.details.makeModel = { row, reading in
                ProcessDetailModel(row: row, reading: reading, source: detail.source, icon: { _, _ in nil },
                                   signals: ProcessSignals(refusal: { _ in nil }, kill: { _, _, _ in XCTFail("a signal"); return "a test" }, start: { _ in nil }),
                                   pause: { _ in try await Task.sleep(for: .seconds(3_600)) }, ending: { _ in try await Task.sleep(for: .seconds(3_600)) })
            }
            book.make = { mac.tools }
            log.present = { [unowned self] _ in presented += 1 }
            log.rememberFrame = { _ in }
            log.isOnTop = { false }
            log.isKept = { [unowned self] in isKept }
            log.isCovered = { [unowned self] _ in isCovered }
            log.makeModel = { [unowned self] in
                let model = ProcessLogList(book)
                model.announce = { [unowned self] in spoken.append($0) }
                return model
            }
            main.ended.isOnTop = { false }
            main.ended.ways.reveal = { [unowned self] in shown.append($0) }
            main.ended.ways.isThere = { $0.hasPrefix("/opt/") }
            main.extLive = true
        }
        /// The work beside the main thread is done, and the table has it.
        func rest() async {
            for _ in 0..<4 {
                if let queue = book.queue { await withCheckedContinuation { next in queue.async { next.resume() } } }
                await withCheckedContinuation { next in DispatchQueue.main.async { next.resume() } }
            }
            let last = book.ring.entries.last?.number, count = book.ring.entries.count
            if let model = log.model, !isCovered {
                await eventually("the lines") { model.isIdle && (!model.list.filter.isEmpty || (model.list.visible.count == count && model.list.visible.last?.id == last.map(String.init))) }
            }
            for _ in 0..<6 { log.window?.contentView?.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(5)) }
        }
        func pass() async {
            // A round that found a new program plans one more.
            for _ in 0..<10 where mac.planned > 0 {
                mac.pass()
                await rest()
            }
            mac.pass()
            await rest()
        }
        /// Many of them begin at 100,100, above every number macOS gives: the watch leaves out the number of the test program itself.
        func run(_ pids: some Sequence<Int32>, _ path: String = "/opt/a/shop", start: Int = 1_001) async {
            await pass()
            mac.run(pids, path, start: start)
            await rest()
        }
    }
    private func rig(_ rows: [ProcessRow] = [fakeProcess(7)]) -> Rig {
        let r = Rig(rows)
        addTeardownBlock { @MainActor in r.main.extLive = false }
        return r
    }
    private func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
    }
    private func opened(_ r: Rig) async throws -> (ProcessLogList, PlainListTable, NSScrollView) {
        XCTAssertTrue(r.log.open())
        await r.rest()
        let table = try XCTUnwrap(views(PlainListTable.self, in: r.log.window?.contentView).first)
        return (try XCTUnwrap(r.log.model), table, try XCTUnwrap(table.enclosingScrollView))
    }
    private func cell(_ row: PlainListRow?, _ column: String) -> PlainListCell? {
        guard let row, let place = ProcessLogList.columns.firstIndex(where: { $0.id == column }), row.cells.indices.contains(place) else { return nil }
        return row.cells[place]
    }
    private func isLastSeen(_ table: NSTableView) -> Bool { table.rows(in: table.visibleRect).contains(table.numberOfRows - 1) }

    // MARK: the window

    func testItOpensFromTheMenuOnceAndStaysWithoutTheMainWindow() async throws {
        let r = rig()
        XCTAssertTrue(r.main.show())
        let model = try XCTUnwrap(r.main.model)
        XCTAssertTrue(r.book.isOn, "the main window is open")
        ProcessCommand.log.run(in: model)
        let window = try XCTUnwrap(r.log.window)
        XCTAssertEqual([window.title, ProcessMenu.menu([.command(.log)], in: model).items.first?.title], ["Process Log", "Process Log\u{2026}"])
        XCTAssertFalse(window.isRestorable)
        ProcessCommand.log.run(in: model)
        XCTAssertTrue(r.log.window === window)
        XCTAssertEqual(r.presented, 2)
        await r.rest()
        XCTAssertEqual(r.log.model?.note, ProcessLogList.limits)
        r.main.window?.close()
        await eventually("the other line") { r.log.model?.note == ProcessLogList.closedLimits }
        XCTAssertTrue(r.log.window === window && r.book.isOn)
        window.close()
        XCTAssertTrue(r.log.window == nil && r.log.model == nil)
        XCTAssertFalse(r.book.isOn, "off when the window is closed")
        await eventually("the kernel queue is closed") { r.mac.closed == r.mac.opened }
        XCTAssertTrue(r.log.open())
        r.main.extLive = false
        XCTAssertTrue(r.log.window == nil)
        XCTAssertFalse(r.log.open() || r.book.isOn)
    }

    func testTheSwitchKeepsTheLogWithoutAWindow() async throws {
        let r = rig(), (model, _, _) = try await opened(r)
        XCTAssertFalse(model.list.isOn(ProcessLogList.keep), "off at first")
        model.list.turn(ProcessLogList.keep)
        r.log.window?.close()
        XCTAssertTrue(r.book.isOn)
        await r.run([20])
        XCTAssertEqual(r.book.ring.entries.count, 1, "it goes on")
        let (again, table, _) = try await opened(r)
        XCTAssertEqual(table.numberOfRows, 1)
        r.book.isKept = false
        again.clear()
        r.log.window?.close()
        XCTAssertFalse(r.book.isOn)

        r.main.extLive = false
        r.isKept = true
        r.main.extLive = true
        XCTAssertTrue(r.book.isOn, "as it was kept, from the start of Prosper on")
    }

    func testWhatALineSays() async throws {
        let r = rig(), (model, _, _) = try await opened(r)
        XCTAssertTrue(model.instead != nil && model.isEmpty)
        await r.run([20], "/opt/a/shop\u{202E}x")
        XCTAssertEqual(cell(model.list.visible.last, "kind")?.text, "Started")
        XCTAssertEqual(cell(model.list.visible.last, "name")?.text, ProcessText.shown("shop\u{202E}x"))
        XCTAssertFalse(cell(model.list.visible.last, "path")?.text.contains("\u{202E}") ?? true, "a stranger's text is cleaned")
        XCTAssertEqual(cell(model.list.visible.last, "parent")?.text, "launchd (1)")
        XCTAssertEqual(cell(model.list.visible.last, "user")?.text, "example")
        await r.pass()
        r.mac.exec(20, "/opt/a/worker")
        await r.rest()
        XCTAssertEqual(cell(model.list.visible.last, "kind")?.text, "Replaced Itself")
        XCTAssertTrue(cell(model.list.visible.last, "name")?.hint?.contains("was shop") == true)
        await r.pass()
        r.mac.now = 1_003.5
        r.mac.end(20, 9)
        await r.rest()
        XCTAssertEqual(cell(model.list.visible.last, "kind")?.text, "Ended, signal 9")
        XCTAssertEqual(cell(model.list.visible.last, "lived")?.text, "2.5 s")
        XCTAssertEqual(model.status, "3 entries")
        XCTAssertTrue(model.instead == nil)
        model.clear()
        await r.rest()
        XCTAssertEqual(model.list.visible.count, 0, "at once, no question")
        XCTAssertTrue(model.isEmpty && model.instead?.contains("began") == true)
    }

    func testABurstIsDrawnOnceAndWhatFellOutIsCounted() async throws {
        let r = rig(), (model, table, _) = try await opened(r)
        await r.pass()
        let before = model.draws
        r.mac.run(100_100..<105_400, "/opt/a/shop", start: 1_001)
        await r.rest()
        XCTAssertEqual(model.draws - before, 1)
        XCTAssertEqual(table.numberOfRows, 4_096)
        XCTAssertEqual(model.status, "\(4_096.formatted()) entries. \(1_204.formatted()) older entries were dropped")
        XCTAssertTrue(isLastSeen(table), "at the newest")
        let old = model.list.visible.last
        await r.run([90])
        XCTAssertEqual(model.list.visible.dropLast().last, old)
        XCTAssertEqual(model.list.visible.first?.id, "1205")
    }

    func testACoveredWindowDrawsNothing() async throws {
        let r = rig(), (model, table, _) = try await opened(r)
        r.isCovered = true
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: r.log.window)
        let before = model.draws
        await r.run([20, 21])
        XCTAssertEqual([model.draws, table.numberOfRows], [before, 0])
        XCTAssertEqual(r.book.ring.entries.count, 2, "the log goes on")
        r.isCovered = false
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: r.log.window)
        await r.rest()
        XCTAssertEqual([model.draws, table.numberOfRows], [before + 1, 2])
    }

    // MARK: follow

    func testItFollowsUntilThePersonScrollsUpAndAgainAtTheEnd() async throws {
        let r = rig(), (_, table, scroll) = try await opened(r)
        await r.run(100_100..<100_300)
        XCTAssertTrue(isLastSeen(table))
        await r.run(100_300..<100_350)
        XCTAssertTrue(isLastSeen(table), "still at the end")

        // The person scrolls up.
        table.scrollRowToVisible(60)
        await r.rest()
        let top = table.rows(in: table.visibleRect).location, y = table.rect(ofRow: top).minY - table.visibleRect.minY
        await r.run(100_350..<100_400)
        XCTAssertEqual(table.numberOfRows, 300)
        XCTAssertEqual(table.rows(in: table.visibleRect).location, top, "what is read stays")
        XCTAssertEqual(table.rect(ofRow: top).minY - table.visibleRect.minY, y, accuracy: 1)

        table.scrollRowToVisible(299)
        await r.rest()
        await r.run(100_400..<100_450)
        XCTAssertTrue(isLastSeen(table), "back at the end, it follows again")
        let window = try XCTUnwrap(r.log.window)
        window.setContentSize(NSSize(width: 900, height: 320))
        await r.rest()
        XCTAssertTrue(isLastSeen(table), "another height is no scrolling")
        _ = scroll
    }

    func testWhatIsReadStaysWhileOlderOnesFallOut() async throws {
        let r = rig(), (model, table, _) = try await opened(r)
        await r.run(100_100..<104_196)
        XCTAssertEqual(table.numberOfRows, 4_096)
        table.scrollRowToVisible(2_000)
        await r.rest()
        func read() -> String? {
            let place = table.rows(in: table.visibleRect).location
            return model.list.visible.indices.contains(place) ? model.list.visible[place].id : nil
        }
        let before = read()
        XCTAssertTrue(before != nil)
        await r.run(105_000..<105_100)
        XCTAssertEqual(read(), before, "100 rows went before it")
        XCTAssertFalse(isLastSeen(table))
    }

    func testAFilterWhileEntriesCome() async throws {
        let r = rig(), (model, table, _) = try await opened(r)
        await r.run([20, 21], "/opt/a/shop")
        model.list.filter = "worker"
        await eventually("none") { table.numberOfRows == 0 }
        await r.run([30], "/opt/a/worker")
        await r.run([22], "/opt/a/shop")
        await eventually("one") { table.numberOfRows == 1 }
        XCTAssertEqual(model.list.visible.map { cell($0, "pid")?.text }, ["30"])
        model.list.filter = ""
        await eventually("all") { table.numberOfRows == 4 }
    }

    // MARK: the saved text

    func testTheSavedTextIsWrittenOnlyByThePress() async throws {
        let r = rig(), (model, _, _) = try await opened(r), saver = ProcessListSaver(), dir = tempDir()
        var answer: ((ProcessListSaver.Answer?) -> Void)?, warning: String?
        saver.panel = { _, question, then in
            answer = then
            warning = "\(question)"
            return {}
        }
        (saver.kept, saver.keep, saver.announce) = ({ .csv }, { _ in }, { _ in })
        saver.now = { Date(timeIntervalSince1970: 1_798_482_660) }
        model.list.saver = saver
        await r.run([20])
        await r.pass()
        r.mac.now = 1_004
        r.mac.end(20, 0x100)
        await r.rest()
        XCTAssertTrue(answer == nil, "nothing is asked by itself")
        model.list.save(in: r.log.window)
        XCTAssertTrue(warning?.contains("private text") == true)
        let file = dir.appendingPathComponent("log.csv")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        answer?(.init(file: file, kind: .csv, onlyChosen: false))
        await eventually("the file") { (try? String(contentsOf: file, encoding: .utf8))?.isEmpty == false }
        let lines = try String(contentsOf: file, encoding: .utf8).split(whereSeparator: \.isNewline)
        XCTAssertTrue(lines.contains { $0.hasPrefix("Time,Kind,Name,PID,Path,Parent,User,Lived") }, "\(lines)")
        XCTAssertTrue(lines.last?.contains("\"Ended, code 1\",shop,20,/opt/a/shop,launchd (1),example,") == true, "\(lines)")
        XCTAssertTrue(lines.last?.hasPrefix(ProcessLogWords.stamp(Date(timeIntervalSince1970: 1_004))) == true, "the day too")
    }

    // MARK: from a line to a window

    func testALineOpensTheProgramsOwnWindowOrTheSmallOne() async throws {
        let r = rig(), (model, _, _) = try await opened(r), first = LogMac.id(20, 1_001)
        await r.run([20])
        let line = try XCTUnwrap(model.list.visible.last)
        r.look = .there(fakeProcess(20, start: 1_001, name: "shop"), parent: nil)
        model.list.opening?.run(line)
        XCTAssertEqual(r.asked, [first])
        XCTAssertTrue(r.main.details.window(first) != nil && r.main.ended.count == 0)

        // The number is another program's now.
        r.look = .there(fakeProcess(20, start: 1_050, name: "stranger"), parent: nil)
        model.list.opening?.run(line)
        XCTAssertEqual(r.opened.count, 1, "never the stranger")
        XCTAssertTrue(r.main.details.window(LogMac.id(20, 1_050)) == nil)
        XCTAssertEqual(r.main.ended.window(first)?.title, "shop (20), Ended")
        r.look = .failed
        model.list.opening?.run(line)
        XCTAssertEqual(model.said, "Properties: macOS did not answer")
        XCTAssertEqual(r.spoken.last, model.said)

        await r.pass()
        r.mac.run(21, nil, start: 1_002, isRead: false)
        await r.rest()
        await r.pass()
        r.mac.end(21)
        await r.rest()
        model.list.opening?.run(try XCTUnwrap(model.list.visible.last))
        XCTAssertTrue(model.said?.contains("before Prosper could ask") == true)
        XCTAssertEqual(r.main.ended.count, 1)
        model.clear()
        model.go(line)
        XCTAssertEqual(model.said, "This entry was dropped meanwhile")
    }

    func testTheSmallWindowSaysWhatIsKnown() async throws {
        let r = rig(), (model, _, _) = try await opened(r), id = LogMac.id(20, 1_001)
        await r.run([20])
        await r.pass()
        r.mac.now = 1_004
        r.mac.end(20, 9)
        await r.rest()
        model.list.opening?.run(try XCTUnwrap(model.list.visible.last))
        XCTAssertEqual(r.asked.count, 0, "an end needs no question")
        let window = try XCTUnwrap(r.main.ended.window(id)), small = try XCTUnwrap(r.main.ended.model(id))
        XCTAssertFalse(window.isRestorable)
        func text(_ model: ProcessEndedModel, _ title: String) -> String? { model.lines.first { $0.title == title }?.text }
        XCTAssertEqual(small.name, "shop")
        XCTAssertEqual(["Path", "PID", "User", "Parent", "Lived", "How It Ended"].map { text(small, $0) }, ["/opt/a/shop", "20", "example", "launchd (1)", "3.0 s", "By signal 9 (kill)"])
        XCTAssertEqual(text(small, "Started"), ProcessLogWords.stamp(id.started))
        XCTAssertEqual(text(small, "Ended"), ProcessLogWords.stamp(Date(timeIntervalSince1970: 1_004)))
        small.show()
        await eventually("Finder") { r.shown == [URL(fileURLWithPath: "/opt/a/shop")] }
        window.close()
        XCTAssertEqual(r.main.ended.count, 0)

        // One that the log never saw.
        XCTAssertTrue(r.main.open(ProcessLeader(id: LogMac.id(77, 900), name: "backup", value: 1, others: 0)) == nil)
        let bare = try XCTUnwrap(r.main.ended.model(LogMac.id(77, 900)))
        XCTAssertEqual(bare.name, "backup")
        XCTAssertFalse(bare.canShow)
        for title in ["Path", "Parent", "Ended", "Lived", "How It Ended", "User"] { XCTAssertTrue(text(bare, title)?.hasPrefix("Not known") == true, title) }

        let gone = ProcessEndedModel({ var one = ProcessEnded(id: id, name: "a"); one.path = "/gone/a"; return one }(), icons: ProcessIcons(), reveal: { _ in XCTFail("no file") }, isThere: { _ in false })
        gone.show()
        await eventually("said") { gone.said == ProcessEndedModel.gone }
        AppDelegate.applyThemedWindowSizing([try XCTUnwrap(r.log.window), try XCTUnwrap(r.main.ended.window(LogMac.id(77, 900)))], scale: 1.5)
        XCTAssertEqual(r.log.window?.contentMinSize, NSSize(width: 780, height: 450))
        XCTAssertEqual(r.main.ended.window(LogMac.id(77, 900))?.contentMinSize, NSSize(width: 600, height: 435))
    }

    func testAnEndedRowOfTheMainListOpensIt() async throws {
        let r = rig([fakeProcess(7), fakeProcess(8, name: "shop", path: "/opt/a/shop")])
        XCTAssertTrue(r.main.show())
        await eventually("first") { r.feed.waits.count == 1 }
        let model = try XCTUnwrap(r.main.model), id = fakeProcess(8).id
        r.feed.rows = [fakeProcess(7)]
        r.feed.go()
        await eventually("it is shown as ended") { model.isEnded(id) }
        model.actions.openProperties([id])
        XCTAssertEqual(r.main.ended.model(id)?.name, "shop")
        XCTAssertEqual(r.main.ended.model(id)?.ended.path, "/opt/a/shop")
        XCTAssertEqual(r.asked.count, 0)
    }

    /// Every fact of the small window is there whole, in the usual size and the smallest one.
    func testTheSmallWindowHasRoomForItsLines() async throws {
        let r = rig()
        XCTAssertTrue(r.main.open(ProcessLeader(id: LogMac.id(77, 900), name: "backup", value: 1, others: 0)) == nil)
        let window = try XCTUnwrap(r.main.ended.window(LogMac.id(77, 900)))
        let wanted = NSHostingView(rootView: ProcessEndedView(model: try XCTUnwrap(r.main.ended.model(LogMac.id(77, 900)))).frame(width: 400 * ThemeRuntime.scale)).fittingSize
        XCTAssertLessThanOrEqual(wanted.height + 1, window.contentMinSize.height)
    }
}
