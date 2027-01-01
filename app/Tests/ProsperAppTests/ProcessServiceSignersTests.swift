import AppKit
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3236: the signers in the tab Services. The programs are made-up files, and nobody reads a real signature.
@MainActor
final class ProcessServiceSignersTests: XCTestCase {
    /// Answers by the name of the file. A reading can be held.
    private final class Signatures: @unchecked Sendable {
        private let lock = NSLock()
        private var _asked: [String] = [], _held = false, _answers: [String: ProcessSignature] = [:], _stop = "", _onMain = false
        var asked: [String] { lock.withLock { _asked } }
        var held: Bool { get { lock.withLock { _held } } set { lock.withLock { _held = newValue } } }
        /// Only the reading of this file is held.
        var stop: String { get { lock.withLock { _stop } } set { lock.withLock { _stop = newValue } } }
        var answers: [String: ProcessSignature] { get { lock.withLock { _answers } } set { lock.withLock { _answers = newValue } } }
        var wasOnMain: Bool { lock.withLock { _onMain } }
        lazy var store = LaunchSignerStore { path in
            let name = (path as NSString).lastPathComponent
            self.lock.withLock { self._asked.append(name); if Thread.isMainThread { self._onMain = true } }
            while self.held || self.stop == name { usleep(2_000) }
            return self.answers[name] ?? .apple
        }
    }
    private typealias Stage = ProcessServicesTabTests.Stage

    private func program(_ name: String, in dir: URL) throws -> String {
        let file = dir.appendingPathComponent(name)
        try Data(name.utf8).write(to: file)
        return file.path
    }

    /// Six services of others, and one of Apple's. `also`: more of others, in the folder for all users.
    private func stage(_ signatures: Signatures, tab: ProcessTab = .services, also: [String] = []) async throws -> Stage {
        let dir = tempDir("3236"), feed = ServiceFeed(dir.appendingPathComponent("lists"))
        for name in ["a-good", "b-bare", "c-broken", "d-nobody", "e-unread"] { try feed.put("com.example.\(name)", .own, ["Program": try program(name, in: dir)]) }
        try feed.put("com.example.f-gone", .own, ["Program": "/nowhere/to/be/found"])
        try feed.put("com.apple.made-up", .appleAgents, ["Program": try program("z-apple", in: dir)])
        for name in also { try feed.put("com.example.\(name)", .agents, ["Program": try program(name, in: dir)]) }
        feed.loaded = [.user: [], .system: []]
        signatures.answers = ["a-good": .developer(name: "Developer ID Application: Example (EXAMPLE123)", team: "EXAMPLE123"), "b-bare": .notSigned, "c-broken": .notValid("it was changed"),
                              "d-nobody": .adHoc, "e-unread": .notRead("busy")]
        let s = try Stage(feed, [fakeProcess(11, name: "launcher")], size: NSSize(width: 980, height: 420), tab: ProcessTab.processes.name, paused: false)
        addTeardownBlock { @MainActor in (feed.held, signatures.held, signatures.stop) = (false, false, ""); s.w.window?.close() }
        s.live.signers.store = signatures.store
        await eventually("processes") { s.processes.reads == 1 }
        if tab.name == ProcessTab.services.name {
            await s.open(.services)
            await eventually("services") { s.list.rows.count == 7 + also.count }
        }
        return s
    }
    private func row(_ s: Stage, _ name: String) -> PlainListRow? { s.list.rows.first { $0.cells.first?.text == "com.example.\(name)" } }
    private func signer(_ s: Stage, _ name: String) -> PlainListCell? { row(s, name)?.cells.last }
    /// All is read, and the rows show it: they are made again off the main thread, after the last reading.
    private func isDone(_ s: Stage) -> Bool {
        !s.live.signers.isChecking && signer(s, "d-nobody")?.order != .unknown && !s.list.visible.contains { $0.cells.last?.hint == "Not checked yet." }
    }

    func testTheColumnAndTheRedRows() async throws {
        let signatures = Signatures(), s = try await stage(signatures)
        await eventually("all") { self.isDone(s) }
        XCTAssertEqual(["a-good", "b-bare", "c-broken", "d-nobody", "e-unread", "f-gone"].map { signer(s, $0)?.text },
                       ["Developer: Example (EXAMPLE123)", "Not signed", "Not valid: it was changed", "Ad hoc: signed, but by nobody in particular", ProcessCellContent.dash, "Not there"])
        XCTAssertEqual(["a-good", "b-bare", "c-broken", "d-nobody", "e-unread", "f-gone"].map { row(s, $0)?.kind }, [nil, .unsigned, .unsigned, nil, nil, .unsigned], "what could not be read is not red")
        XCTAssertEqual(signer(s, "e-unread")?.hint, "Not known: busy")
        XCTAssertEqual(["b-bare", "c-broken"].map { row(s, $0)?.cells.first?.hint?.components(separatedBy: "\n").last }, ["Its program is not signed.", "The signature of its program is not valid: it was changed"])
        XCTAssertEqual(row(s, "f-gone")?.cells.first?.hint?.components(separatedBy: "not there").count, 2, "said once")
        XCTAssertTrue(row(s, "b-bare")?.spoken.hasSuffix(", its program is not signed") == true)
        XCTAssertTrue(row(s, "c-broken")?.spoken.hasSuffix(", the signature of its program is not valid") == true)
        XCTAssertFalse(signatures.wasOnMain)
        s.list.filter = "valid changed"
        XCTAssertEqual(s.labels, ["com.example.c-broken"], "the search finds it")
        s.list.filter = ""
        XCTAssertEqual(s.table?.tableColumns.last?.headerCell.stringValue, "Signed by")
        XCTAssertTrue(ServiceColumn.all.last?.hint.contains("red row") == true)
    }

    func testNotReadYetIsNotRed() async throws {
        let signatures = Signatures()
        signatures.held = true
        let s = try await stage(signatures)
        await eventually("asked") { signatures.asked.count == 1 }
        await s.settle()
        XCTAssertEqual(["a-good", "b-bare", "c-broken"].map { signer(s, $0)?.hint }, Array(repeating: "Not checked yet.", count: 3))
        XCTAssertEqual(s.list.visible.compactMap(\.kind), [.unsigned], "only the one whose program is known to be gone")
        let asked = s.feed.asked
        signatures.held = false
        await eventually("coloured") { self.isDone(s) && self.row(s, "b-bare")?.kind == .unsigned }
        XCTAssertEqual(s.feed.asked, asked, "launchd is not asked for it")
        XCTAssertEqual(s.feed.waits.count, 1, "and the time of the next reading stays")
    }

    func testOnlyTheRowsInTheListAreAskedFor() async throws {
        let signatures = Signatures()
        signatures.held = true
        let s = try await stage(signatures)
        await eventually("first") { signatures.asked == ["a-good"] }
        s.list.filter = "nobody"
        signatures.held = false
        await eventually("the one in sight") { self.isDone(s) }
        XCTAssertEqual(signatures.asked, ["a-good", "d-nobody"])
        s.list.filter = ""
        await eventually("the others") { !s.live.signers.isChecking && signatures.asked.count == 5 }
        XCTAssertFalse(signatures.asked.contains("z-apple"), "the View menu hides it")
        ProcessCommand.services(.hideApple).run(in: s.model)
        await eventually("and then not") { signatures.asked.contains("z-apple") }
    }

    /// #3489: two groups, and the one with the six is closed before more than its first signer is read.
    private func closed(_ signatures: Signatures) async throws -> (stage: Stage, head: String) {
        signatures.held = true
        let s = try await stage(signatures, also: ["x-open", "y-open"])
        await eventually("first") { signatures.asked == ["a-good"] }
        s.list.set(group: "type")
        let group = try XCTUnwrap(row(s, "a-good")?.cell(ServiceColumn.allCases.firstIndex(of: .type) ?? 0)?.text)
        let head = try XCTUnwrap(s.list.lines.first { $0.isHead && $0.cells.first?.text == group }?.id)
        s.list.setOpen(head, false)
        XCTAssertEqual(s.labels, ["com.example.x-open", "com.example.y-open"])
        return (s, head)
    }

    func testASearchFindsASignerInAClosedGroup() async throws {
        let signatures = Signatures(), (s, head) = try await closed(signatures)
        func count() -> String? { s.list.lines.first { $0.id == head }?.cells.last?.text }
        signatures.held = false
        await eventually("those in sight") { !s.live.signers.isChecking && signatures.asked.count >= 3 }
        await s.settle()
        XCTAssertEqual(signatures.asked, ["a-good", "x-open", "y-open"], "without a search nobody reads those in a closed group")
        XCTAssertEqual(count(), "6")
        for one in s.list.lines.filter(\.isHead) { s.list.setOpen(one.id, false) }       // also the one with the service that is hidden
        s.list.filter = "particular"
        await eventually("found") { count() == "1 of 6" }
        XCTAssertEqual(s.labels, [], "a closed group stays closed, as for every other column")
        XCTAssertEqual(s.list.count, "1 of 8")
        await eventually("all of the group") { !s.live.signers.isChecking }
        XCTAssertEqual(signatures.asked.sorted(), ["a-good", "b-bare", "c-broken", "d-nobody", "e-unread", "x-open", "y-open"], "and none that the View menu hides")
        s.list.setOpen(head, true)
        XCTAssertEqual(s.labels, ["com.example.d-nobody"])
    }

    func testClosedGroupsComeLastAndOnlyWhileTheTabIsSeen() async throws {
        let signatures = Signatures(), (s, _) = try await closed(signatures)
        s.list.filter = "example"
        await s.open(.processes)
        signatures.held = false
        await eventually("over") { !s.live.signers.isChecking }
        await s.settle()
        XCTAssertEqual(signatures.asked, ["a-good"], "nothing is read behind another tab")
        await s.open(.services)
        await eventually("the others") { !s.live.signers.isChecking && signatures.asked.count >= 7 }
        XCTAssertEqual(Array(signatures.asked.prefix(3)), ["a-good", "x-open", "y-open"], "first what is in sight")
        XCTAssertEqual(Set(signatures.asked), ["a-good", "b-bare", "c-broken", "d-nobody", "e-unread", "x-open", "y-open"], "and none that the View menu hides")
        XCTAssertEqual(signatures.asked.filter { $0 != "e-unread" }.count, 6, "\(signatures.asked): only what could not be read may be looked at again, when the full reading ends")

        // The search is over before its turn came.
        let other = Signatures(), (t, _) = try await closed(other)
        t.list.filter = "particular"
        t.list.filter = "  "
        other.held = false
        await eventually("those in sight") { !t.live.signers.isChecking && other.asked.count >= 3 }
        XCTAssertEqual(other.asked, ["a-good", "x-open", "y-open"])
    }

    func testItEndsWhenTheTabIsLeft() async throws {
        let signatures = Signatures()
        signatures.held = true
        let s = try await stage(signatures)
        await eventually("first") { signatures.asked.count == 1 }
        await s.open(.processes)
        signatures.held = false
        await eventually("over") { !s.live.signers.isChecking }
        await s.settle()
        XCTAssertEqual(signatures.asked, ["a-good"], "no other one is begun")
        await s.open(.services)
        await eventually("and goes on") { self.isDone(s) }
        XCTAssertEqual(Set(signatures.asked), ["a-good", "b-bare", "c-broken", "d-nobody", "e-unread"])
        XCTAssertEqual(signatures.asked.filter { $0 == "a-good" }.count, 1, "what was read when it was left is known")

        // Left and back while one stands still.
        signatures.held = true
        try Data("another".utf8).write(to: URL(fileURLWithPath: try XCTUnwrap(row(s, "a-good")?.program)))
        ProcessCommand.refresh.run(in: s.model)
        await eventually("again") { signatures.asked.filter { $0 == "a-good" }.count == 2 }
        await s.open(.processes)
        await s.open(.services)
        signatures.answers["a-good"] = .notSigned
        signatures.held = false
        await eventually("not lost") { self.row(s, "a-good")?.kind == .unsigned }

        let live = s.live
        s.w.window?.close()
        XCTAssertTrue(live.signers.store == nil && live.signers.known.isEmpty)
    }

    /// What was read just before the tab is left is shown when it is back, though nothing new comes after it.
    func testWhatCameBeforeLeavingIsShownLater() async throws {
        let signatures = Signatures(), s = try await stage(signatures)
        await eventually("all") { self.isDone(s) }
        for name in ["b-bare", "c-broken"] { try Data("another".utf8).write(to: URL(fileURLWithPath: try XCTUnwrap(row(s, name)?.program))) }
        signatures.answers["b-bare"] = .adHoc
        signatures.stop = "c-broken"
        ProcessCommand.refresh.run(in: s.model)
        await eventually("b is read") { signatures.asked.filter { $0 == "c-broken" }.count == 2 }
        await s.open(.processes)
        signatures.stop = ""
        await s.open(.services)
        await eventually("shown") { self.row(s, "b-bare").map { $0.kind == nil } == true }
        XCTAssertEqual(row(s, "c-broken")?.kind, .unsigned)
    }

    func testRefreshLooksAtTheFilesAgain() async throws {
        let signatures = Signatures(), s = try await stage(signatures)
        await eventually("all") { self.isDone(s) }
        let asked = signatures.asked.count
        try Data("another".utf8).write(to: URL(fileURLWithPath: try XCTUnwrap(row(s, "a-good")?.program)))
        signatures.answers["a-good"] = .notValid("it was changed")
        s.feed.go()
        await eventually("a usual reading") { s.feed.waits.count == 2 }
        await s.settle()
        XCTAssertEqual(signatures.asked.count, asked, "it does not look at the files")
        ProcessCommand.refresh.run(in: s.model)
        await eventually("red now") { self.row(s, "a-good")?.kind == .unsigned }
        XCTAssertEqual(signatures.asked.filter { $0 == "a-good" }.count, 2)
        XCTAssertEqual(signatures.asked.filter { $0 == "b-bare" }.count, 1, "the others are as they were")

        let gone = try XCTUnwrap(row(s, "d-nobody")?.program)
        XCTAssertTrue(s.live.signers.known[gone] != nil)
        try s.feed.put("com.example.d-nobody", .own, ["Program": try XCTUnwrap(row(s, "a-good")?.program), "RunAtLoad": true])
        ProcessCommand.refresh.run(in: s.model)
        await eventually("forgotten with its service") { s.live.signers.known[gone] == nil }
    }
}
