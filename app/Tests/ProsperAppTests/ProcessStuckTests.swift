import AppKit
import Darwin
import ProsperEngineKernel
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

private func report(_ name: String) throws -> Data {
    try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/sample-reports/\(name).txt"))
}
private let english = Locale(identifier: "en_US")
private let tool = fakeProcess(7, parent: 1, name: "waits", path: "/opt/example/waits")
private func state(_ state: ProcessState, start: Int = 10) -> ProcessLook {
    let row = fakeProcess(7, start: start, name: "waits")
    return .there(ProcessRow(id: row.id, parentPID: 1, userID: 501, user: "example", state: state, nice: 0, name: "waits", path: nil, numbers: nil, rates: nil), parent: nil)
}

/// Stands in for macOS and for `sample`: it writes a captured report where it is told to.
private final class FakeSample: @unchecked Sendable {
    private let lock = NSLock()
    private var _looks: [ProcessLook] = [], _bytes: Data?, _result = ProcessRun.Result(status: 0), _argv: [[String]] = [], _modes: [Int] = [], _held = false, _folders: [String] = []
    private var _isLong = false
    let parent: String
    init(_ parent: String, _ bytes: Data?) { (self.parent, _bytes) = (parent, bytes) }

    /// One after the other; the last one stays.
    var looks: [ProcessLook] { get { lock.withLock { _looks } } set { lock.withLock { _looks = newValue } } }
    var bytes: Data? { get { lock.withLock { _bytes } } set { lock.withLock { _bytes = newValue } } }
    var result: ProcessRun.Result { get { lock.withLock { _result } } set { lock.withLock { _result = newValue } } }
    var held: Bool { get { lock.withLock { _held } } set { lock.withLock { _held = newValue } } }
    /// A program of ours that would run for half a minute.
    var isLong: Bool { get { lock.withLock { _isLong } } set { lock.withLock { _isLong = newValue } } }
    var argv: [[String]] { lock.withLock { _argv } }
    var modes: [Int] { lock.withLock { _modes } }
    var folders: [String] { lock.withLock { _folders } }
    var left: [String] { (try? FileManager.default.contentsOfDirectory(atPath: parent)) ?? ["unreadable"] }

    private func look() -> ProcessLook { lock.withLock { _looks.count > 1 ? _looks.removeFirst() : _looks.first ?? state(.sleeping) } }
    private func ran(_ argv: [String]) {
        let file = argv.last ?? "", folder = (file as NSString).deletingLastPathComponent
        let mode = (try? FileManager.default.attributesOfItem(atPath: folder)[.posixPermissions] as? Int) ?? 0
        lock.withLock { _argv.append(argv); _modes.append(mode); _folders.append(folder) }
        if let bytes { try? bytes.write(to: URL(fileURLWithPath: file)) }
    }
    var sampler: ProcessStuckSampler {
        ProcessStuckSampler(look: { _ in self.look() }, run: { argv, _ in
            self.ran(argv)
            if self.isLong { return await ProcessRun.run(argv: ["/bin/sleep", "30"], cwd: URL(fileURLWithPath: "/"), isCounted: false) }
            while self.held, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
            return self.result
        }, parent: { self.parent }, now: { Date(timeIntervalSince1970: 1_000) })
    }
}

/// #3103: one look, without a window.
final class ProcessStuckSampleTests: XCTestCase {
    private func fake(_ name: String? = "waits") throws -> FakeSample { FakeSample(tempDir().path, try name.map(report)) }
    private func word(_ answer: ProcessStuckAnswer) -> String {
        switch answer {
        case .found: "found"
        case .ended: "ended"
        case .late(let longest): "late \(longest)"
        case .unsure: "unsure"
        case .refused(let words): "refused: \(words)"
        case .notStarted: "not started"
        case .noReport: "no report"
        case .stopped: "stopped"
        }
    }

    func testALookLeavesNothingBehind() async throws {
        let fake = try fake()
        guard case .found(let result) = await fake.sampler.take(tool.id, seconds: 3) else { return XCTFail("no report") }
        XCTAssertEqual(fake.argv.map { Array($0.dropLast()) }, [["/usr/bin/sample", "7", "3", "-file"]])
        XCTAssertEqual(fake.modes, [0o700])
        XCTAssertTrue(fake.folders.first?.hasPrefix(fake.parent + "/prosper-sample.") == true)
        XCTAssertEqual(fake.left, [])
        XCTAssertEqual(result.bytes, try report("waits"))
        XCTAssertEqual(result.report.pid, 90994)
        XCTAssertEqual([result.seconds, Int(result.at.timeIntervalSince1970)], [3, 1_000])
    }

    func testItIsGoneBeforeDuringOrAfterAndItsPidGivenAgain() async throws {
        let rows: [([ProcessLook], String, Int)] = [
            ([.ended], "ended", 0), ([state(.zombie)], "ended", 0), ([state(.running, start: 99)], "ended", 0), ([.failed], "unsure", 0),
            ([state(.running), .ended], "ended", 1), ([state(.running), state(.zombie)], "ended", 1),
            ([state(.running), state(.running, start: 99)], "ended", 1), ([state(.running), .failed], "unsure", 1), ([state(.running), state(.running)], "found", 1),
        ]
        for (looks, answer, runs) in rows {
            let fake = try fake()
            fake.looks = looks
            let got = await fake.sampler.take(tool.id, seconds: 1)
            XCTAssertEqual(word(got), answer, "\(looks.count) \(answer)")
            XCTAssertEqual(fake.argv.count, runs)
            XCTAssertEqual(fake.left, [])
        }
    }

    func testLateRefusedAndUnreadable() async throws {
        let refusal = "sample[12]: sample cannot examine process 7 (waits) because you do not have appropriate privileges to examine it; try running with `sudo`.\n"
        let rows: [(String?, ProcessRun.Result, String)] = [
            (nil, .init(status: 143, timedOut: true), "late 21"), (nil, .init(error: "argv[1] does not exist"), "not started"),
            (nil, .init(status: 1, stderr: "Sampling\n" + refusal), "refused: sample[12]: sample cannot examine process 7 (waits) because you do not have appropriate privileges to examine it."),
            (nil, .init(status: 0), "refused: "), ("no report at all\n", .init(status: 0), "no report"), ("no report at all\n", .init(status: 1, stdout: "why\n"), "refused: why"),
        ]
        for (text, result, answer) in rows {
            let fake = try fake(nil)
            (fake.bytes, fake.result) = (text.map { Data($0.utf8) }, result)
            let got = await fake.sampler.take(tool.id, seconds: 1)
            XCTAssertEqual(word(got), answer)
            XCTAssertEqual(fake.left, [])
        }
        XCTAssertEqual(ProcessStuckSampler.words("one\n a\u{202E}b\u{7}c \n \n"), " a b c ")
        XCTAssertEqual(ProcessStuckSampler.words(String(repeating: "x", count: 999)), String(repeating: "x", count: 300) + "\u{2026}")
        XCTAssertEqual(ProcessStuckSampler.words("Use SUDO for it"), "", "no hint at a password")
        let nowhere = ProcessStuckSampler(look: { _ in .ended }, run: { _, _ in XCTFail("started"); return .init() }, parent: { "/nowhere/at/all" })
        let got = await nowhere.take(tool.id, seconds: 1)
        XCTAssertEqual(word(got), "not started")
    }

    func testPausedOnlyWhenItWasAllTheTime() async throws {
        for (looks, isPaused) in [([state(.stopped), state(.stopped)], true), ([state(.stopped), state(.running)], false), ([state(.running), state(.stopped)], false)] {
            let fake = try fake()
            fake.looks = looks
            guard case .found(let result) = await fake.sampler.take(tool.id, seconds: 1) else { return XCTFail("no report") }
            XCTAssertEqual(result.found.sentence.hasPrefix("It is paused"), isPaused)
        }
    }

    func testStoppedMidwayItsProgramAndItsFolderGo() async throws {
        let fake = try fake()
        fake.isLong = true
        let sampler = fake.sampler, began = Date()
        let task = Task { await sampler.take(tool.id, seconds: 1) }
        await eventually("it runs") { fake.argv.count == 1 }
        XCTAssertEqual(fake.left.count, 1)
        task.cancel()
        let got = await task.value
        XCTAssertEqual(word(got), "stopped")
        XCTAssertLessThan(Date().timeIntervalSince(began), 8, "the program was ended, not waited for")
        XCTAssertEqual(fake.left, [])
    }

    func testTheMainThreadFirstThenThoseThatWorkOrWaitForALock() throws {
        let result = try XCTUnwrap(ProcessStuckResult(report("waits"), state: .sleeping, seconds: 1, at: Date(), locale: english))
        let rows = result.threadRows(locale: english)
        XCTAssertEqual(rows.count, 17)
        XCTAssertEqual(rows.first?.cells.map(\.text), ["894271070", "Main Thread", "Has nothing to do", "100%"])
        XCTAssertEqual(Set(rows.dropFirst().prefix(3).compactMap { $0.cells.dropFirst(2).first?.text }), ["Busy", "Waits for a lock"])
        XCTAssertFalse(rows.dropFirst(4).contains { ["Busy", "Waits for a lock"].contains($0.cells.dropFirst(2).first?.text) })
        let calls = result.callRows(try XCTUnwrap(result.order.first))
        XCTAssertEqual(calls.map(\.id), (0..<10).map(String.init))
        XCTAssertEqual(calls.first?.cells.map(\.text).prefix(3), ["0", "mach_msg2_trap", "libsystem_kernel.dylib"])
        let own = calls.filter { $0.option == ProcessStuckList.hideOwn }
        XCTAssertEqual(own.map { $0.cells.dropFirst().first?.text }, ["main"])
        XCTAssertTrue(own.first?.cells.dropFirst().first?.isBold == true && calls.first?.cells.first?.isDim == true)
    }

    func testNamesAreCleanedAndTwoThreadsWithOneNumberAreTwo() throws {
        let text = "Analysis of sampling api (pid 7) every 1 millisecond\nPath:  /Users/example/api\nCall graph:\n"
            + "    9 Thread_5: evil\u{202E}name\n      9 fun\u{2028}ction  (in a\u{2066}pi) + 8  [0x10]  so\u{200F}urce.c:3\n    9 Thread_5: other\n      9 work  (in api) + 8  [0x10]\n\nBinary Images:\n"
        let result = try XCTUnwrap(ProcessStuckResult(Data(text.utf8), state: .running, seconds: 1, at: Date()))
        XCTAssertEqual(result.keys, ["5", "5#1"])
        var shown: String = result.found.text(result.report)
        for row in result.threadRows() + result.callRows(0) { shown += row.cells.map(\.text).joined(separator: "\t") + row.spoken }
        for mark in ["\u{202E}", "\u{2028}", "\u{2066}", "\u{200F}"] { XCTAssertFalse(shown.unicodeScalars.contains(mark.unicodeScalars.first ?? " ")) }
        XCTAssertTrue(shown.contains("fun ction") && shown.contains("evil name"))
    }

    @MainActor func testTwoAtOnceAndTheOthersInTheirOrder() {
        let line = ProcessStuckLine(), ids = (0..<5).map { _ in UUID() }
        var begun: [Int] = []
        for (n, id) in ids.enumerated() { line.enter(id) { begun.append(n) } }
        XCTAssertEqual(begun, [0, 1])
        line.leave(ids[2])
        XCTAssertEqual(begun, [0, 1], "one that only waits has no place to give away")
        line.leave(ids[1])
        XCTAssertEqual(begun, [0, 1, 2])
        line.leave(ids[1])
        XCTAssertEqual(begun, [0, 1, 2], "twice")
        line.leave(ids[0])
        XCTAssertEqual(begun, [0, 1, 2, 3])
    }

    func testTheTimeOfOurOwnRunsAndThoseOfExtensions() async {
        XCTAssertEqual([ProcessRun.limit(20), ProcessRun.limit(20, longest: 20), ProcessRun.limit(.infinity, longest: 20), ProcessRun.limit(-1)], [10, 20, 5, 0])
        let root = URL(fileURLWithPath: "/")
        async let first = ProcessRun.run(argv: ["/bin/sleep", "0.5"], cwd: root, isCounted: false)
        async let second = ProcessRun.run(argv: ["/bin/sleep", "0.5"], cwd: root, isCounted: false)
        async let third = ProcessRun.run(argv: ["/bin/sleep", "0.5"], cwd: root)
        let all = await [first.ok, second.ok, third.ok]
        XCTAssertEqual(all, [true, true, true], "an extension's is not refused because of ours")
    }

    /// The real one, on a program of this row.
    func testTheRealSample() async throws {
        guard FileManager.default.isExecutableFile(atPath: ProcessStuckSampler.tool) else { throw XCTSkip("no sample here") }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["60"]
        try child.run()
        defer { if child.isRunning { kill(child.processIdentifier, SIGKILL) } }
        let start = try XCTUnwrap(KillProcessSupport.startTime(child.processIdentifier))
        let id = ProcessIdentity(pid: child.processIdentifier, startSeconds: Int(start / 1_000_000), startMicroseconds: Int32(start % 1_000_000)), parent = tempDir().path
        var sampler = ProcessStuckSampler.live()
        sampler.parent = { parent }
        // On a busy Mac it is still starting: a sample then shows that work, and its one thread twice.
        var still = 0, before = -1.0
        for _ in 0..<500 where still < 10 {
            let thread = ProcessThreadReading.read(child.processIdentifier)?.threads.first
            still = thread?.state == .waiting && thread?.cpuSeconds == before ? still + 1 : 0
            before = thread?.cpuSeconds ?? -1
            try await Task.sleep(for: .milliseconds(20))
        }
        let got = await sampler.take(id, seconds: 1)
        guard case .found(let result) = got else { return XCTFail(word(got)) }
        XCTAssertEqual(result.report.pid, child.processIdentifier)
        XCTAssertEqual(result.found.sentence, "It sleeps until a set time has passed.")
        let threads = try XCTUnwrap(ProcessThreadReading.read(child.processIdentifier)).threads
        XCTAssertEqual(result.report.threads.map(\.number).sorted(), threads.map(\.id).sorted(), "the page Threads finds its thread by this number")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: parent), [])
        XCTAssertTrue(child.isRunning, "it goes on")
    }
}

/// #3103: the window. None is shown, no panel is opened, no program of the person is looked at.
@MainActor
final class ProcessStuckWindowTests: XCTestCase {
    @MainActor private final class Rig {
        let pages: ProcessPagesTests.Rig, fake: FakeSample
        var stuck: ProcessStuckWindows { pages.windows.stuck }
        var presented: [NSWindow] = [], saved: [(String, Data)] = [], kept: [String: PlainListLayout] = [:]
        init(_ rows: [ProcessRow], _ fake: FakeSample) {
            self.fake = fake
            pages = ProcessPagesTests.Rig(rows)
            pages.page = .threads
            stuck.present = { [unowned self] in presented.append($0) }
            stuck.rememberFrame = { _, _ in }
            stuck.keepFrame = { _ in }
            stuck.sampler = fake.sampler
            stuck.save = { [unowned self] _, name, bytes, failed in saved.append((name, bytes)); failed("the disk is full") }
            stuck.makeModel = { [unowned self] row in
                ProcessStuckModel(id: row.id, name: row.shownName, sampler: stuck.sampler, line: stuck.line, list: { [unowned self] in kept[$0] ?? .init() }, keepList: { [weak self] in self?.kept[$0] = $1 })
            }
        }
        func done() {
            (fake.held, fake.isLong) = (false, false)
            pages.done()
        }
    }
    private func rig(_ name: String = "waits", rows: [ProcessRow] = [tool]) throws -> Rig {
        let r = Rig(rows, FakeSample(tempDir().path, try report(name)))
        r.pages.fake.look = .there(tool, parent: nil)
        addTeardownBlock { @MainActor in r.done() }
        return r
    }
    private func opened(_ r: Rig, thread: UInt64? = nil) async throws -> (ProcessStuckModel, ProcessStuckNSWindow) {
        XCTAssertTrue(r.stuck.open(tool, thread: thread) == nil)
        let model = try XCTUnwrap(r.stuck.model(tool.id)), window = try XCTUnwrap(r.stuck.window(tool.id))
        await eventually("looked") { model.phase == .still }
        return (model, window)
    }
    private func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
    }
    private func settle(_ window: NSWindow) async {
        for _ in 0..<6 { window.contentView?.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(5)) }
    }
    private func key(_ text: String, code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                       characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }

    func testEveryWayIn() async throws {
        let r = try rig()
        XCTAssertTrue(r.pages.main.show())
        await eventually("first") { r.pages.feed.waits.count >= 1 }
        let main = try XCTUnwrap(r.pages.main.model)
        XCTAssertFalse(ProcessCommand.stuck.look(in: main).isEnabled, "nothing is selected")
        main.actions.select([tool.id])
        XCTAssertTrue(ProcessCommand.stuck.look(in: main).isEnabled)
        ProcessCommand.stuck.run(in: main)
        let model = try XCTUnwrap(r.stuck.model(tool.id)), window = try XCTUnwrap(r.stuck.window(tool.id))
        await eventually("one") { r.fake.argv.count == 1 && model.phase == .still }
        XCTAssertEqual(window.title, "Why Is It Stuck: waits (7)")

        func item(_ menu: NSMenu) -> ProcessMenuItem? { menu.items.first { $0.title == "Why Is It Stuck\u{2026}" } as? ProcessMenuItem }
        item(ProcessTableController.rowMenu([tool.id], main.actions))?.press()
        await eventually("two") { r.fake.argv.count == 2 && model.phase == .still }
        XCTAssertTrue(r.presented.count == 2 && r.presented.last === window && r.stuck.count == 1, "the same window comes to the front, and looks again")
        XCTAssertFalse(item(ProcessTableController.rowMenu([tool.id, fakeProcess(8).id], main.actions))?.isEnabled ?? true, "two programs")

        XCTAssertTrue(r.pages.windows.open(tool) == nil)
        let detail = try XCTUnwrap(r.pages.windows.model(tool.id))
        item(detail.menu())?.press()
        await eventually("three") { r.fake.argv.count == 3 && model.phase == .still }

        // The page Threads, by its table.
        let other = try XCTUnwrap(model.result.map { $0.keys[$0.order[5]] }), number = try XCTUnwrap(UInt64(other))
        let reading = ProcessThreadReading([ProcessThread(id: number, name: "", state: .waiting, priority: 31, basePriority: 31, userSeconds: 0, systemSeconds: 0)], total: nil, time: 0)
        let row = try XCTUnwrap(ProcessThreadRows(reading, ProcessThreadRates(), isColoured: false).rows.first)
        let controller = PlainListController(detail.threads)
        detail.threads.show([row])
        controller.update()
        XCTAssertEqual(controller.menu(row: 0, column: 0).items.first?.title, "Stack\u{2026}")
        (controller.menu(row: 0, column: 0).items.first as? ProcessMenuItem)?.press()
        await eventually("four") { r.fake.argv.count == 4 && model.phase == .still }
        XCTAssertEqual(model.chosen, other)
        model.threads.select(model.result.map { $0.keys[$0.order[0]] } ?? "")
        XCTAssertNotEqual(model.chosen, other)
        controller.table.selectRowIndexes([0], byExtendingSelection: false)
        XCTAssertTrue(controller.table.onOpen?(nil) == true, "Return")
        await eventually("five") { r.fake.argv.count == 5 && model.phase == .still }
        XCTAssertEqual([model.chosen, model.threads.selection.first], [other, other])
        XCTAssertEqual(r.stuck.count, 1)
    }

    /// #3361: the page Threads takes the starts from the look the person asked for, and never looks by itself.
    func testThePageOfTheThreadsTakesTheStartsOfALook() async throws {
        let r = try rig()
        XCTAssertTrue(r.pages.windows.open(tool) == nil)
        let detail = try XCTUnwrap(r.pages.windows.model(tool.id)), starts = detail.threadStarts
        var changes = 0
        let change = starts.onChange
        starts.onChange = { changes += 1; change?() }
        starts.look()
        XCTAssertTrue(starts.known.isEmpty && r.fake.argv.isEmpty, "nobody pressed")
        r.fake.held = true
        detail.threads.opening?.run(PlainListRow(id: "894271070", cells: [], spoken: ""))
        await eventually("it looks") { r.fake.argv.count == 1 }
        XCTAssertTrue(starts.known.isEmpty)
        r.fake.held = false
        await eventually("taken") { starts.known.count > 10 }
        XCTAssertEqual(starts.known[894271070]?.function, "main")
        XCTAssertEqual(changes, 1)
        starts.look()
        XCTAssertEqual(changes, 1, "the same window is taken once")
        starts.forget()
        starts.look()
        XCTAssertTrue(starts.known.isEmpty, "those of the program before an exec do not come back")
        let model = try XCTUnwrap(r.stuck.model(tool.id))
        model.look()
        await eventually("again") { changes == 2 }
        XCTAssertFalse(starts.known.isEmpty)
        r.stuck.window(tool.id)?.close()
        XCTAssertFalse(starts.known.isEmpty, "they stay when that window closes")
        r.pages.fake.look = .there(fakeProcess(7, parent: 1, name: "other", path: "/opt/example/other"), parent: nil)
        detail.refreshNow()
        await eventually("an exec") { starts.known.isEmpty }
        detail.stop()
        XCTAssertTrue(starts.known.isEmpty && starts.onChange == nil)
    }

    func testProsperItselfAndAClosedExtension() throws {
        let r = try rig()
        r.stuck.ownPID = 7
        XCTAssertEqual(r.stuck.open(tool), "Prosper cannot look at itself.")
        XCTAssertEqual(r.stuck.count, 0)
        r.stuck.ownPID = 8
        XCTAssertTrue(r.stuck.open(tool) == nil)
        r.pages.main.extLive = false
        XCTAssertEqual(r.stuck.count, 0)
        XCTAssertEqual(r.stuck.open(tool), "The Process Inspector is off.")
    }

    func testAskedTwiceThreeAtOnceAndClosedMidway() async throws {
        let r = try rig()
        r.fake.isLong = true
        let programs = [tool, fakeProcess(7, start: 11, name: "b"), fakeProcess(7, start: 12, name: "c")]
        for program in programs { XCTAssertTrue(r.stuck.open(program) == nil) }
        XCTAssertEqual(r.stuck.count, 3, "one pid, three programs")
        let models = programs.compactMap { r.stuck.model($0.id) }
        XCTAssertEqual(models.map(\.phase), [.looking(seconds: 1), .looking(seconds: 1), .waiting])
        XCTAssertEqual(models.last?.said, "Waiting: Prosper looks at two other programs now\u{2026}")
        // The fake knows only the first of the three.
        await eventually("it runs") { r.fake.argv.count == 1 }
        models.first?.look()
        r.stuck.window(tool.id)?.onRefresh?()
        await eventually("the third had its turn") { models.last?.phase == .still }
        XCTAssertEqual(r.fake.argv.count, 1, "asked again while it runs")
        XCTAssertEqual(models.last?.problem?.text, "The program ended while it was looked at.")
        XCTAssertEqual(r.stuck.line.inside.count, 1)
        r.stuck.window(tool.id)?.close()
        XCTAssertEqual(r.stuck.line.inside.count, 1, "its place is free only when its program is gone")
        await eventually("gone") { r.stuck.line.inside.isEmpty }
        XCTAssertEqual(r.fake.left, [])
        XCTAssertTrue(models.first?.result == nil && models.first?.threads.rows.isEmpty == true)
    }

    func testAWindowClosedWhileItWaits() async throws {
        let r = try rig()
        let ids = [UUID(), UUID()]
        for id in ids { r.stuck.line.enter(id) {} }
        XCTAssertTrue(r.stuck.open(tool) == nil)
        r.stuck.window(tool.id)?.close()
        for id in ids { r.stuck.line.leave(id) }
        XCTAssertTrue(r.stuck.line.inside.isEmpty)
        XCTAssertEqual(r.fake.argv.count, 0)
    }

    func testTheChosenThreadStaysAndTheLastResultStaysReadable() async throws {
        let r = try rig(), (model, _) = try await opened(r)
        let result = try XCTUnwrap(model.result), main = result.keys[result.order[0]], other = result.keys[result.order[4]]
        XCTAssertEqual(model.chosen, main, "the main thread is chosen first")
        XCTAssertEqual(model.calls.rows.count, 10)
        model.threads.selection = [other]
        XCTAssertEqual(model.chosen, other)
        let calls = model.calls.rows
        XCTAssertNotEqual(calls.count, 0)
        r.fake.held = true
        model.seconds = 10
        model.look()
        XCTAssertEqual(model.said, "Looking at waits for 10 seconds\u{2026}")
        XCTAssertEqual(model.calls.rows, calls, "while it runs")
        r.fake.held = false
        await eventually("again") { model.phase == .still }
        XCTAssertEqual(r.fake.argv.last?.dropFirst(2).first, "10")
        XCTAssertEqual([model.chosen, model.threads.selection.first], [other, other])
        XCTAssertEqual(model.calls.rows, calls)

        r.fake.bytes = nil
        r.fake.result = .init(status: 1, stderr: "sample cannot examine process 7; try running with `sudo`.\n")
        model.look()
        await eventually("refused") { model.phase == .still }
        XCTAssertEqual(model.problem, .init(text: "macOS does not let Prosper look at waits.", detail: "sample cannot examine process 7."))
        XCTAssertEqual(model.calls.rows, calls, "the last one is still there")
        r.fake.result = .init(status: 1, stderr: "No space left on device\n")
        model.look()
        await eventually("no room") { model.phase == .still }
        XCTAssertEqual(model.problem, .init(text: "Prosper could not look at waits.", detail: "No space left on device"))

        (r.fake.bytes, r.fake.result) = (try report("swift"), .init(status: 0))
        model.look()
        await eventually("another report") { model.phase == .still }
        XCTAssertTrue(model.problem == nil)
        XCTAssertEqual(model.chosen, model.result.map { $0.keys[$0.order[0]] })
        XCTAssertEqual(model.callsStatus, "Thread \(other) is no longer there")
    }

    func testSearchGoesThroughAllStacks() async throws {
        let r = try rig(), (model, window) = try await opened(r)
        await settle(window)
        XCTAssertTrue(window.performKeyEquivalent(with: try key("f", code: 3, .command)))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.insertText("start", replacementRange: NSRange(location: NSNotFound, length: 0))
        await eventually("found") { model.at == 0 }
        let count = model.hits.count
        XCTAssertGreaterThan(count, 12)
        XCTAssertEqual(model.count, "1 of \(count)")
        XCTAssertEqual(model.hits.first?.thread, model.result?.order.first, "in the order of the list")
        window.sendEvent(try key("\r", code: 36))
        window.sendEvent(try key("\r", code: 36))
        XCTAssertEqual(model.count, "3 of \(count)")
        let hit = try XCTUnwrap(model.hits.dropFirst(2).first)
        XCTAssertEqual(model.chosen, model.result?.keys[hit.thread])
        XCTAssertEqual(model.calls.selection.first, hit.row.map(String.init))
        for _ in 0..<3 { window.sendEvent(try key("\r", code: 36, .shift)) }
        XCTAssertEqual(model.count, "\(count) of \(count)", "it goes round")

        model.search = "fcntl"
        await eventually("other hits") { model.at == 0 }
        XCTAssertEqual(model.count, "1 of 2")
        XCTAssertEqual(model.callsStatus, "\u{201C}fcntl\u{201D} is on another branch of this thread")
        let branch = try XCTUnwrap(model.hits.first)
        XCTAssertEqual(model.chosen, model.result?.keys[branch.thread])
        model.calls.turn(ProcessStuckList.hideMacOS)
        model.search = "mach_msg2_trap"
        await eventually("hidden") { model.at == 0 }
        XCTAssertTrue(model.callsStatus.hasSuffix("those are hidden"), model.callsStatus)
        model.search = "nobody has this"
        await eventually("none") { model.count == "Not found" }
        window.sendEvent(try key("\u{1B}", code: 53))
        XCTAssertEqual([model.search, "\(r.stuck.count)"], ["", "1"], "Escape empties the field first")
        window.sendEvent(try key("\u{1B}", code: 53))
        XCTAssertEqual(r.stuck.count, 0)
    }

    func testCopySaveAndTheMenus() async throws {
        let r = try rig(), (model, _) = try await opened(r)
        defer { Pasteboard.general.clearContents() }
        model.copyAll()
        XCTAssertEqual(Pasteboard.general.string(forType: .string), model.result.map { $0.found.text($0.report) })
        model.saveReport()
        XCTAssertEqual(r.saved.first?.1, try report("waits"), "as sample wrote it")
        XCTAssertEqual(model.problem, .init(text: "The report could not be saved.", detail: "the disk is full"))
        XCTAssertEqual(ProcessStuckModel.fileName("..a/b:c", Date(timeIntervalSince1970: 0), .gmt), "a-b-c 1970-01-01 00.00.00 sample.txt")
        let hide = model.viewMenu().items.first { $0.title == "Hide macOS" } as? ProcessMenuItem
        XCTAssertEqual(hide?.state, .off)
        hide?.press()
        XCTAssertEqual(model.calls.visible.map { $0.cells.dropFirst().first?.text }, ["main"])
        XCTAssertEqual(r.kept["stuck.stack"]?.turned, [ProcessStuckList.hideMacOS])
        XCTAssertEqual(model.viewMenu().items.first { $0.title == "Hide macOS" }?.state, .on)
        XCTAssertEqual(model.lengthMenu().items.map(\.title), ["For 1 second", "For 3 seconds", "For 10 seconds"])
        (model.lengthMenu().items.last as? ProcessMenuItem)?.press()
        XCTAssertEqual(model.seconds, 10)
        XCTAssertEqual(r.fake.argv.count, 1, "another time alone looks at nothing")
        model.move(border: 300, isDone: false)
        XCTAssertTrue(r.kept["stuck"] == nil)
        model.move(border: 310, isDone: true)
        XCTAssertEqual(PlainListLayout(stored: r.kept["stuck"]?.kept).widths, ["border": 310])
        XCTAssertEqual([ProcessStuckLists.width(900, in: 620), ProcessStuckLists.width(10, in: 620), ProcessStuckLists.width(300, in: 620)], [340, 240, 300])
    }

    func testTheSmallestWindow() async throws {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for (size, still) in [(0.85, true), (1, false), (1.5, true)] as [(CGFloat, Bool)] {
            ThemeRuntime.scale = size
            let r = try rig(), (model, window) = try await opened(r)
            let field = ProcessStuckField()
            window.contentView = NSHostingView(rootView: ProcessStuckView(model: model, field: field).environment(\._accessibilityReduceMotion, still))
            XCTAssertEqual(window.contentMinSize, NSSize(width: 620 * size, height: 360 * size))
            window.setContentSize(window.contentMinSize)
            await settle(window)
            let tables = views(PlainListTable.self, in: window.contentView)
            XCTAssertEqual(tables.map(\.numberOfRows), [17, 10])
            for (table, least) in zip(tables, [240, 270] as [CGFloat]) {
                let clip = try XCTUnwrap(table.enclosingScrollView)
                XCTAssertGreaterThanOrEqual(clip.frame.width, least * size)
                XCTAssertGreaterThan(clip.frame.height, 100 * size)
                let frame = clip.convert(clip.bounds, to: nil)
                XCTAssertTrue(frame.minX >= 0 && frame.maxX <= 620 * size + 1, "\(frame) at \(size)")
            }
            for (list, columns) in [(model.threads, ProcessStuckList.threads), (model.calls, ProcessStuckList.calls)] {
                for column in columns {
                    let title = ProcessHeaderCell.text(column.title + " \u{2193}", isOn: true).size().width
                    XCTAssertLessThanOrEqual(title.rounded(.up) + 1, sz(column.width) - sz(12), "\(column.title) at \(size)")
                    // What has a fixed form fits; names end with an ellipsis.
                    guard ["number", "share", "row", "address"].contains(column.id), let place = list.places[column.id] else { continue }
                    let look = PlainListLook(generation: 0)
                    for row in list.rows {
                        let width = (row.cells[place].text as NSString).size(withAttributes: [.font: look.digits]).width.rounded(.up)
                        XCTAssertLessThanOrEqual(width + 5, sz(column.width) - look.gap * 2, "\(row.cells[place].text) at \(size)")
                    }
                }
            }
            model.seconds = 10
            let bar = NSHostingView(rootView: ProcessStuckBar(model: model)).fittingSize.width
            XCTAssertLessThanOrEqual(bar, 620 * size, "the longest words of the bar")
            r.done()
        }
    }

    /// Nothing is cut at the usual size, with permanent bars too, and both headers stand on one line.
    func testTheUsualWindowShowsEveryColumn() async throws {
        _ = ThemeStore.shared
        let r = try rig(), (model, window) = try await opened(r)
        let field = ProcessStuckField()
        window.contentView = NSHostingView(rootView: ProcessStuckView(model: model, field: field))
        window.setContentSize(ProcessStuckWindows.usualSize(scale: ThemeRuntime.scale))
        await settle(window)
        let clips = views(PlainListTable.self, in: window.contentView).compactMap(\.enclosingScrollView)
        XCTAssertEqual(clips.count, 2)
        for (clip, columns) in zip(clips, [ProcessStuckList.threads, ProcessStuckList.calls]) {
            let whole = columns.reduce(0) { $0 + sz($1.width) }, bar = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
            XCTAssertLessThanOrEqual(whole + bar, clip.frame.width)
        }
        let tops = clips.map { $0.convert($0.bounds, to: nil).maxY }
        XCTAssertEqual(tops.first ?? 0, tops.last ?? 1, accuracy: 0.5)
        AppDelegate.applyThemedWindowSizing([window], scale: 1.5)
        XCTAssertEqual(window.contentMinSize, ProcessStuckWindows.contentMinSize(scale: 1.5), "a new text size reaches an open window")
        r.done()
    }

    /// For the eye.
    func testLooks() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        func picture(_ name: String, isDark: Bool, isRefused: Bool = false, _ prepare: (Rig, ProcessStuckModel, NSWindow) async throws -> Void = { _, _, _ in }) async throws {
            NSApplication.shared.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            let r = try rig()
            if isRefused {
                r.fake.bytes = nil
                r.fake.result = .init(status: 1, stderr: "sample[12]: sample cannot examine process 7 (waits) because you do not have appropriate privileges to examine it; try running with `sudo`.\n")
            }
            let (model, window) = try await opened(r)
            window.contentView?.appearance = NSApp?.appearance
            try await prepare(r, model, window)
            await settle(window)
            let page = try XCTUnwrap(window.contentView), picture = try XCTUnwrap(page.bitmapImageRepForCachingDisplay(in: page.bounds))
            page.cacheDisplay(in: page.bounds, to: picture)
            try picture.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
            r.done()
        }
        try await picture("look-dark-stuck", isDark: true)
        try await picture("look-light-stuck", isDark: false)
        try await picture("look-dark-stuck-small", isDark: true) { _, _, window in window.setContentSize(window.contentMinSize) }
        try await picture("look-light-stuck-looking", isDark: false) { r, model, _ in
            r.fake.held = true
            model.look()
        }
        try await picture("look-dark-stuck-refused", isDark: true, isRefused: true)
    }
}
