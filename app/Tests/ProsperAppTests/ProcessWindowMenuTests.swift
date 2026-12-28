import AppKit
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3150: the menu "Window" of a process, with made-up windows. No accessibility call is made and no menu is opened.
@MainActor
final class ProcessWindowMenuTests: XCTestCase {
    private final class Fake: @unchecked Sendable {
        private let lock = NSLock()
        private var _look = ProcessWindowLook.silent, _isHeld = false, _isLate = false, _acts: [String] = [], _outcome = ProcessWindowOutcome.done, _reads = 0
        var look: ProcessWindowLook { get { lock.withLock { _look } } set { lock.withLock { _look = newValue } } }
        /// The app does not answer yet.
        var isHeld: Bool { get { lock.withLock { _isHeld } } set { lock.withLock { _isHeld = newValue } } }
        /// The menu has waited long enough.
        var isLate: Bool { get { lock.withLock { _isLate } } set { lock.withLock { _isLate = newValue } } }
        var outcome: ProcessWindowOutcome { get { lock.withLock { _outcome } } set { lock.withLock { _outcome = newValue } } }
        var acts: [String] { lock.withLock { _acts } }
        var reads: Int { lock.withLock { _reads } }
        func read() -> ProcessWindowLook { lock.withLock { _reads += 1; return _look } }
        func act(_ text: String) -> ProcessWindowOutcome { lock.withLock { _acts.append(text); return _outcome } }
    }
    @MainActor private final class Rig {
        let fake = Fake(), feed = ProcessFeed([fakeProcess(8, name: "editor"), fakeProcess(9, name: "daemon"), fakeProcess(900, name: "Prosper")])
        var isTrusted = true, refusal: String?, start: UInt64? = fakeProcess(8).id.startedMicroseconds
        var model: ProcessInspectorModel!
        var actions: ProcessActions { model.actions }
        var notes: [String] { actions.notes.map(\.text) }
    }
    private let editor = fakeProcess(8).id

    private func rig() async -> Rig {
        let r = Rig(), fake = r.fake
        let signals = ProcessSignals(refusal: { [unowned r] _ in r.refusal }, kill: { _, _, _ in XCTFail("a signal"); return "a test" }, start: { [unowned r] _ in r.start },
                                     suspendRefusal: { _ in nil }, setSuspended: { _, _, _ in "a test" }, isSuspended: { _ in nil }, list: { nil })
        r.model = r.feed.model(signals: signals)
        r.model.actions.windows = ProcessWindowAccess(
            ownPID: 900, isTrusted: { [unowned r] in r.isTrusted }, isApp: { $0 != 9 },
            read: { _ in
                let look = fake.read()
                while fake.isHeld { try? await Task.sleep(for: .milliseconds(2)) }
                return look
            },
            act: { act, pid, window in fake.act("\(act) \(pid) \(window)") },
            wait: { while !fake.isLate, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) } })
        r.model.start()
        addTeardownBlock { @MainActor in
            (fake.isHeld, fake.isLate) = (false, true)
            r.model.stop()
        }
        await eventually("read") { r.model.rows.count == 3 }
        return r
    }
    private func item(_ r: Rig, _ ids: [ProcessIdentity]? = nil) throws -> NSMenuItem {
        try XCTUnwrap(ProcessTableController.rowMenu(ids ?? [editor], r.actions).items.first { $0.title == "Window" })
    }
    private func filled(_ item: NSMenuItem) async -> [NSMenuItem] {
        await eventually("filled") { item.submenu?.items.first?.title != "Reading\u{2026}" }
        return item.submenu?.items ?? []
    }
    private func lines(_ count: Int) -> ProcessWindowLook {
        .windows((1...count).prefix(10).map { ProcessWindowLine(id: UInt32($0), title: "text \($0)", isMinimized: $0 == 2) }, count: count)
    }
    private func press(_ items: [NSMenuItem], _ title: String) throws {
        try XCTUnwrap(items.first { $0.title == title } as? ProcessMenuItem).press()
    }

    func testWhyItIsGrey() async throws {
        let r = await rig()
        func why(_ ids: [ProcessIdentity]) throws -> String {
            let item = try item(r, ids)
            XCTAssertFalse(item.isEnabled)
            XCTAssertTrue(item.submenu == nil)
            return item.toolTip ?? ""
        }
        XCTAssertEqual(try why([editor, fakeProcess(9).id]), "Window is not possible: select one program")
        XCTAssertEqual(try why([fakeProcess(77).id]), "Window is not possible: it has ended")
        XCTAssertEqual(try why([fakeProcess(9).id]), "Window is not possible: it has no window")
        XCTAssertEqual(try why([fakeProcess(900).id]), "Window is not possible: these are Prosper's own windows")
        r.isTrusted = false
        XCTAssertEqual(try why([editor]), "Window is not possible: Prosper has no Accessibility permission. Allow Prosper in System Settings, Privacy & Security, Accessibility")
        XCTAssertEqual(r.fake.reads, 0, "no app was asked")
        r.actions.windows = nil
        XCTAssertFalse(ProcessTableController.rowMenu([editor], r.actions).items.contains { $0.title == "Window" })
    }

    func testNoneAndOne() async throws {
        let r = await rig()
        r.fake.look = .windows([], count: 0)
        let none = try item(r)
        let empty = await filled(none)
        XCTAssertEqual(empty.map(\.title), ["No window"])
        XCTAssertFalse(none.isEnabled)
        XCTAssertEqual(none.toolTip, "Window is not possible: it has no window")
        for (isMinimized, second) in [(false, "Minimize"), (true, "Restore")] {
            r.fake.look = .windows([ProcessWindowLine(id: 41, title: "text", isMinimized: isMinimized)], count: 1)
            let items = await filled(try item(r))
            XCTAssertEqual(items.map(\.title), ["Bring to Front", second, "Close"])
            XCTAssertTrue(items.allSatisfy(\.isEnabled))
            for title in items.map(\.title) { try press(items, title) }
        }
        await eventually("done") { r.fake.acts.count == 6 }
        XCTAssertEqual(Set(r.fake.acts), ["front 8 41", "minimize 8 41", "restore 8 41", "close 8 41"])
        XCTAssertEqual(r.notes, [])
    }

    func testTwelve() async throws {
        let r = await rig()
        r.fake.look = lines(12)
        let items = await filled(try item(r))
        XCTAssertEqual(items.map(\.title), (1...10).map { "text \($0)" } + ["and 2 more"])
        XCTAssertEqual(items.last?.isEnabled, false)
        XCTAssertEqual(items.dropFirst().first?.submenu?.items.map(\.title), ["Bring to Front", "Restore", "Close"])
        try press(try XCTUnwrap(items.dropFirst(2).first?.submenu?.items), "Close")
        await eventually("closed") { r.fake.acts == ["close 8 3"] }
        r.fake.look = lines(2)
        let two = await filled(try item(r))
        XCTAssertEqual(two.map(\.title), ["text 1", "text 2"])
    }

    func testTheTitle() {
        XCTAssertEqual(ProcessActions.title("", 1), "Window 1")
        XCTAssertEqual(ProcessActions.title(" \n ", 3), "Window 3")
        XCTAssertEqual(ProcessActions.title("two\nlines", 1), "two lines")
        XCTAssertEqual(ProcessActions.title(String(repeating: "a", count: 60), 1).count, 60)
        XCTAssertEqual(ProcessActions.title(String(repeating: "a", count: 5_000), 1), String(repeating: "a", count: 59) + "\u{2026}")
    }

    func testAnAppThatDoesNotAnswer() async throws {
        let r = await rig()
        (r.fake.isHeld, r.fake.look) = (true, lines(1))
        let item = try item(r)
        XCTAssertEqual(item.submenu?.items.map(\.title), ["Reading\u{2026}"], "the menu does not wait")
        r.fake.isLate = true
        var items = await filled(item)
        XCTAssertEqual(items.map(\.title), ["editor does not answer"])
        XCTAssertEqual(items.first?.isEnabled, false)
        r.fake.isHeld = false
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(item.submenu?.items.map(\.title), ["editor does not answer"], "a late answer changes nothing under the pointer")
        (r.fake.isLate, r.fake.look) = (false, .silent)
        items = await filled(try self.item(r))
        XCTAssertEqual(items.map(\.title), ["editor does not answer"])
    }

    func testGoneOrAnotherProgramAtTheClick() async throws {
        let r = await rig()
        r.fake.look = lines(1)
        let items = await filled(try item(r))
        for (outcome, text) in [(ProcessWindowOutcome.gone, "editor (8): the window is gone"), (.silent, "editor (8) does not answer"),
                                (.refused, "editor (8): Minimize is not possible for this window")] {
            r.fake.outcome = outcome
            try press(items, "Minimize")
            await eventually("told") { r.notes == [text] }
        }
        XCTAssertEqual(r.fake.acts.count, 3)
        r.start = 77
        try press(items, "Close")
        XCTAssertEqual(r.notes, ["editor (8) has ended"], "its number is another program's now")
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(r.fake.acts.count, 3, "and that one is left alone")
    }

    func testCloseIsNotOfferedWhereEndRefuses() async throws {
        let r = await rig()
        r.fake.look = lines(1)
        let before = await filled(try item(r))
        r.refusal = "a part of macOS"
        let items = await filled(try item(r))
        XCTAssertEqual(items.map(\.isEnabled), [true, true, false])
        XCTAssertEqual(items.last?.toolTip, "Close is not possible: a part of macOS")
        try press(before, "Close")
        XCTAssertEqual(r.notes, ["editor (8) was left alone: a part of macOS"], "refused since the menu opened")
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(r.fake.acts, [])
    }

    func testTheWindowClosedMeanwhile() async throws {
        let r = await rig()
        (r.fake.isHeld, r.fake.look) = (true, lines(1))
        let item = try item(r)
        r.model.stop()
        r.fake.isHeld = false
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(item.submenu?.items.map(\.title), ["Reading\u{2026}"])
    }

    /// Its text is in the menu and in nothing that could be printed, kept or told.
    func testATitleIsNowhereElse() async throws {
        let r = await rig(), secret = "letter to the bank", line = ProcessWindowLine(id: 5, title: secret, isMinimized: false)
        r.fake.look = .windows([line], count: 2)
        r.fake.outcome = .gone
        let items = await filled(try item(r))
        XCTAssertEqual(items.first?.title, secret)
        try press(try XCTUnwrap(items.first?.submenu?.items), "Close")
        await eventually("told") { !r.notes.isEmpty }
        var dumped = ""
        dump(line, to: &dumped)
        dump(ProcessWindowLook.windows([line], count: 1), to: &dumped)
        for text in r.notes + r.feed.said + ["\(line)", String(reflecting: line), "\([line])", "\(ProcessWindowLook.windows([line], count: 1))", dumped] {
            XCTAssertFalse(text.contains("bank"), text)
        }
    }
}
