import AppKit
import Combine
import Darwin
import Foundation
@testable import ProsperApp
import ProsperDCH
import ProsperEngineKernel
import XCTest

/// #2967. No row takes anything away: the remover is a function of the row that gives back an outcome, and the log is a file
/// in the row's folder. A verdict is made by `CleanupProof` alone, so the first row that needs one lets the real git make a
/// small repository in its folder, with none of the person's settings; the verdicts are values and serve every row after it.
/// The rows of "failed rollback" and "foreign signer" do not exist: a removal has no way back and this piece loads no code.
struct CleanupMade: Sendable {
    /// Twenty days on: what was just made has been quiet for long enough.
    let now: Date
    /// A work copy on the branch fix-login.
    let copy: CleanupVerdict
    /// The same folder, one commit later.
    let later: CleanupVerdict
    /// A work copy that 25 sessions listed and one running session named.
    let crowded: CleanupVerdict
    let build: CleanupVerdict
    /// Something speaks against it.
    let used: CleanupVerdict
    /// The main folder of their repository.
    let main: CleanupVerdict

    @MainActor private static var held: CleanupMade?

    @MainActor static func get(_ dir: @autoclosure () -> URL) async throws -> CleanupMade {
        if let held { return held }
        let made = try await CleanupMade(dir())
        held = made
        return made
    }

    private init(_ dir: URL) async throws {
        let root = try XCTUnwrap(CleanupFinder.realPath(dir.path))
        let tool = try CleanupGit.find() ?? { throw XCTSkip("no developer tools here") }()
        let quiet = ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]
        func put(_ p: String, _ text: String) throws {
            let url = URL(fileURLWithPath: root + "/" + p)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        func git(_ args: [String], in folder: String) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: tool)
            p.arguments = args
            p.currentDirectoryURL = URL(fileURLWithPath: root + "/" + folder)
            p.environment = ["PATH": "/usr/bin:/bin", "HOME": root + "/home", "GIT_AUTHOR_NAME": "a", "GIT_AUTHOR_EMAIL": "a@example.com",
                             "GIT_COMMITTER_NAME": "a", "GIT_COMMITTER_EMAIL": "a@example.com"].merging(quiet) { $1 }
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0, "git \(args)")
        }
        try put("home/.keep", "")
        try put("repo/.gitignore", ".build/\n")
        try put("repo/Package.swift", "x\n")
        try git(["init", "-q", "-b", "main"], in: "repo")
        try git(["add", "."], in: "repo")
        try git(["commit", "-qm", "one"], in: "repo")
        for (name, branch) in [("one", "fix-login"), ("crowded", "crowded"), ("used", "used")] {
            try git(["worktree", "add", "-q", "-b", branch, root + "/" + name], in: "repo")
        }
        try put("repo/.build/workspace-state.json", String(repeating: "x", count: 300_000))

        let now = Date().addingTimeInterval(20 * 86_400), long = Int(now.timeIntervalSince1970) - 15 * 86_400 - 60
        func by(_ name: String, _ session: String, _ how: String) -> [String: Any] {
            ["name": name, "id": "id-1", "session": session, "how": how, "last": long]
        }
        // As dch says it: the word for the folder follows from the rows below it (dch's pu_print).
        let rows: [String: [String: Any]] = [
            root + "/one": ["use": "live", "by": [by("api", "live", "named")]],
            root + "/crowded": ["use": "live", "by": (1...25).map { by("api-\($0)", "live", "listed") } + [by("api-qa", "live", "named")]],
            root + "/used": ["use": "live", "by": [by("api", "live", "cwd")]],
            root + "/repo": ["use": "revivable", "by": [by("api", "revivable", "cwd")],
                             "conversations": [["agent": "claude", "id": "c-1", "cwd": root + "/repo", "last": long]], "conversations_total": 1]]
        let answers = try rows.mapValues { try JSONSerialization.data(withJSONObject: $0) }
        let dch = CleanupDch(binary: { DchCommand.Binary(path: "/nowhere/dch", version: [1, 303, 1]) }, sockets: { ["/sockets"] },
                             run: { _, args, _, _ in
            let all = args.dropFirst(4).map { f -> [String: Any] in
                let own = answers[f].flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
                return ["path": f, "use": "none_seen", "complete": true, "by": [Any](), "conversations": [Any](),
                        "conversations_total": 0].merging(own) { $1 }
            }
            return .ended(0, (try? JSONSerialization.data(withJSONObject: all)) ?? Data())
        })
        let proof = CleanupProof(finder: CleanupFinder(git: CleanupGit(tool: tool, extra: quiet), home: root + "/home", own: [],
                                                       disk: CleanupDisk(place: { _ in nil }, mounts: { [] })),
                                 dch: dch, open: Nothing(), now: { now })
        func look(_ name: String, _ verdicts: [CleanupVerdict]) throws -> CleanupVerdict {
            try XCTUnwrap(verdicts.first { $0.item.path == root + "/" + name }, name)
        }
        let first = await proof.look([root + "/repo"]).verdicts
        copy = try look("one", first)
        crowded = try look("crowded", first)
        build = try look("repo/.build", first)
        used = try look("used", first)
        main = try look("repo", first)
        try put("one/more", String(repeating: "y", count: 50_000))
        try git(["add", "."], in: "one")
        try git(["commit", "-qm", "two"], in: "one")
        later = try look("one", await proof.look([root + "/repo"]).verdicts)
        self.now = now
        XCTAssertEqual([copy, later, crowded, build, used, main].map(\.offered), [true, true, true, true, false, false])
    }
}

private struct Nothing: CleanupOpenFolders {
    func look(for folders: [String]) async -> CleanupOpened {
        CleanupOpened(answers: Dictionary(folders.map { ($0, .free) }, uniquingKeysWith: { a, _ in a }), passedOver: 2)
    }
}

/// #2972: the buttons under `v` that can hold the keyboard, as they stand in the tree.
@MainActor func cleanupKeyViews(_ v: NSView) -> [CleanupKeyView] {
    ((v as? CleanupKeyView).map { [$0] } ?? []) + v.subviews.flatMap(cleanupKeyViews)
}

extension CleanupKeyView {
    /// Hands a made-up press or release over, without a window or an event queue.
    func mouseUpOrDown(_ e: NSEvent) { if e.type == .leftMouseDown { mouseDown(with: e) } else { mouseUp(with: e) } }
}

/// The remover of a row: it notes what it was handed and gives the next outcome.
final class CleanupHands: @unchecked Sendable {
    private let lock = NSLock()
    private var got: [(shown: CleanupVerdict, starts: [String])] = [], next: [CleanupOutcome], closed = false, cancels = 0
    private var begins: [@Sendable () -> Void] = []
    /// As the engine before its first line: a cancel is obeyed.
    let obeys: Bool

    init(_ next: [CleanupOutcome] = [], held: Bool = false, obeys: Bool = true) {
        self.next = next
        closed = held
        self.obeys = obeys
    }

    var shown: [CleanupVerdict] { lock.withLock { got.map { $0.shown } } }
    var starts: [[String]] { lock.withLock { got.map { $0.starts } } }
    var cancelled: Int { lock.withLock { cancels } }
    func open() { lock.withLock { closed = false } }
    /// Says for the removal of that number that it begins to write.
    func begin(_ n: Int = 0) {
        let all = lock.withLock { begins }
        guard all.indices.contains(n) else { return XCTFail("no removal \(n)") }
        all[n]()
    }

    func remove(_ shown: CleanupVerdict, _ starts: [String], _ begins: @escaping @Sendable () -> Void) async -> CleanupOutcome {
        lock.withLock {
            got.append((shown, starts))
            self.begins.append(begins)
        }
        var told = false
        for _ in 0..<6000 where lock.withLock({ closed }) {
            if Task.isCancelled, !told {
                told = true
                lock.withLock { cancels += 1 }
                if obeys { return .refused(.stopped) }
            }
            await withCheckedContinuation { c in DispatchQueue.global().asyncAfter(deadline: .now() + 0.005) { c.resume() } }
        }
        return lock.withLock { next.isEmpty ? .refused(.busy) : next.removeFirst() }
    }
}

/// What a row changes while the model runs.
private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var held: T
    init(_ v: T) { held = v }
    var value: T {
        get { lock.withLock { held } }
        set { lock.withLock { held = newValue } }
    }
}

@MainActor
final class CleanupRemovingTests: XCTestCase {
    private func made() async throws -> CleanupMade { try await CleanupMade.get(self.tempDir("CleanupRemovingTests")) }

    private func wait(_ what: String, line: UInt = #line, _ done: () -> Bool) async {
        for _ in 0..<3000 {
            if done() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("never came: \(what)", line: line)
    }

    private func rows(_ m: CleanupModel) -> [CleanupRow] { if case .looked(_, let l) = m.state { l.rows } else { [] } }
    private func notes(_ m: CleanupModel) -> [String] { if case .looked(_, let l) = m.state { l.notes } else { [] } }
    private func question(_ m: CleanupModel) -> CleanupQuestion? { if case .asking(let q) = m.removal { q } else { nil } }
    private func isRunning(_ m: CleanupModel) -> Bool { if case .running = m.removal { true } else { false } }

    private func session(_ cwd: String) -> AgentSession {
        var s = AgentSession(key: AgentSessionKey(dir: "/d", name: "api"), alias: "", activity: 0, state: AgentState(dch: "working"), agents: 0)
        s.cwd = cwd
        return s
    }

    /// A model that has looked and found `verdicts`.
    private func looked(_ verdicts: [CleanupVerdict], _ hands: CleanupHands, now: Date,
                        record: @escaping @Sendable () -> CleanupRecord.Read = { .init() }) async -> CleanupModel {
        let m = CleanupModel(sessions: { [] }, history: { [] }, find: { _, _ in CleanupLooked(verdicts: verdicts, skipped: [:], stopped: false) },
                             now: { now }, remove: { await hands.remove($0, $1, $2) }, record: record)
        m.look()
        await wait("the look") { !self.rows(m).isEmpty }
        return m
    }

    /// Asks about the only row and says yes.
    private func removeFirst(_ m: CleanupModel, line: UInt = #line) async {
        guard let row = rows(m).first else { return XCTFail("no row", line: line) }
        m.ask(row.id)
        guard let q = question(m) else { return XCTFail("no question", line: line) }
        m.yes(q)
        await wait("the end", line: line) { !self.isRunning(m) }
    }

    // MARK: What becomes of the row

    func testEachOutcomeHasItsRowItsWordsAndItsTry() async throws {
        let made = try await made(), copy = made.copy, now = made.now
        let old = Date(timeInterval: -86_400, since: now)
        // The outcome, whether the row stays among the unused ones, whether a try is offered, and what is said.
        let table: [(CleanupOutcome, CleanupRow.Group, Bool, [String])] = [
            (.refused(.busy), .unused, true, ["Nothing was removed", "another folder is being removed"]),
            (.refused(.stopped), .unused, true, ["Nothing was removed", "stopped in time"]),
            (.refused(.cannotTell("git's filters could not be read")), .unused, true, ["Nothing was removed: git's filters could not be read."]),
            (.refused(.noLog("the log could not be opened: No space")), .unused, true,
             ["Nothing was removed: no folder is removed without its line in the log", "the log could not be opened: No space."]),
            (.refused(.notOffered), .kept, false, ["it does not look unused"]),
            (.kept([.quiet(.changed(old))]), .kept, false, ["something speaks against it now"]),
            (.kept([.open(.keepsStarting), .quiet(.changed(old))]), .kept, false, ["something speaks against it now"]),
            (.kept([.open(.cannotTell("new programs kept starting during the look"))]), .kept, false, ["something speaks against it now"]),
            (.kept([.open(.keepsStarting)]), .unused, true, ["Nothing was removed: new programs kept starting", "try again"]),
            (.kept([.stopped]), .unused, true, ["stopped in time"]),
            (.ended(.left("busy file"), noEnd: nil), .unused, false, ["not removed and is there as before", "“busy file”"]),
            (.ended(.half("busy file"), noEnd: nil), .unused, false, ["may be damaged", "“busy file”"]),
            (.ended(.cannotTell("a move", at: "/Users/example/.Trash/x"), noEnd: nil), .unused, false,
             ["It is not known where the folder is now", "may be damaged", "“a move”", "put it here: /Users/example/.Trash/x."]),
            (.ended(.cannotTell("a move", at: nil), noEnd: "disk full"), .unused, false, ["It is not known where", "(disk full)", "not finished"]),
            (.ended(.left("x"), noEnd: "disk full"), .unused, false, ["is there as before", "(disk full)", "not finished"]),
            (.ended(.half("x"), noEnd: "disk full"), .unused, false, ["may be damaged", "(disk full)", "not finished"])]
        for (outcome, group, again, words) in table {
            let m = await looked([copy], CleanupHands([outcome]), now: now)
            await removeFirst(m)
            let row = try XCTUnwrap(rows(m).first, "\(outcome)")
            let said = m.said[row.id]
            XCTAssertEqual(row.group, group, "\(outcome)")
            XCTAssertEqual(said?.again, again, "\(outcome)")
            XCTAssertEqual(m.offers(row.id), again, "\(outcome)")
            for w in words { XCTAssertTrue(said?.text.contains(w) == true, "\(w) in \(said?.text ?? "nothing")") }
            XCTAssertEqual(m.removal, .nothing)
            XCTAssertEqual(notes(m), [], "nothing went")
            m.ask(row.id)
            XCTAssertEqual(question(m) != nil, again, "\(outcome)")
        }
        let m = await looked([copy], CleanupHands([.kept([.quiet(.changed(old))])]), now: now)
        await removeFirst(m)
        XCTAssertEqual(rows(m).first?.facts, ["Something in it changed 1 day ago. It has to be quiet for more than 14 days."])
        XCTAssertTrue(rows(m).first?.lost == nil)
        m.look()
        await wait("the next look") { self.rows(m).first?.group == .unused }
        XCTAssertEqual(m.said, [:], "until the next look")
        XCTAssertEqual(rows(m).first.map { m.offers($0.id) }, true)
    }

    func testWhatWentLeavesTheListAndIsSaidAbove() async throws {
        let made = try await made()
        let hands = CleanupHands([.ended(.trashed(at: "/Users/example/.Trash/.build"), noEnd: nil), .ended(.removed(note: "a warning"), noEnd: "disk full")])
        let m = await looked([made.copy, made.build], hands, now: made.now)
        let build = try XCTUnwrap(rows(m).first { $0.id.hasPrefix("build:") }), copy = try XCTUnwrap(rows(m).first { $0.id.hasPrefix("copy:") })
        for row in [build, copy] {
            m.ask(row.id)
            m.yes(try XCTUnwrap(question(m)))
            await wait("the end") { !self.isRunning(m) }
            XCTAssertFalse(rows(m).contains { $0.id == row.id })
            XCTAssertFalse(m.offers(row.id))
        }
        XCTAssertEqual(hands.shown, [made.build, made.copy])
        let all = notes(m)
        XCTAssertEqual(all.count, 3)
        XCTAssertEqual(all.first?.hasPrefix("2 folders since this look, about "), true, "the space counted: \(all)")
        XCTAssertEqual(all.dropFirst().first, "Removed by git: \(copy.path), \(copy.size). Git said: “a warning”. How it ended could not be written "
            + "to the log (disk full), so the list of what was removed calls it not finished.", "the newest first")
        XCTAssertEqual(all.last, "Moved to the Trash: \(build.path), \(build.size). It is there as /Users/example/.Trash/.build. "
            + "Its space is free only when the Trash is emptied.")
        XCTAssertEqual(CleanupRemoveWords.total([.init(bytes: .max), .init(bytes: .max), nil]).hasPrefix("3 folders since this look, at least "), true)
    }

    // MARK: The yes

    func testOnlyTheQuestionOnScreenCounts() async throws {
        let made = try await made(), hands = CleanupHands()
        let m = await looked([made.copy, made.build, made.used], hands, now: made.now)
        let ids = rows(m).filter { $0.group == .unused }.map(\.id)
        let a = try XCTUnwrap(ids.first), b = try XCTUnwrap(ids.last), used = try XCTUnwrap(rows(m).last)
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(used.group, .kept)
        m.ask(used.id)
        m.ask("copy:/nowhere")
        XCTAssertEqual(m.removal, .nothing, "only what looks unused is asked about")

        m.ask(a)
        let first = try XCTUnwrap(question(m))
        XCTAssertEqual(first.row, a)
        m.no()
        XCTAssertEqual(m.removal, .nothing)
        m.yes(first)
        XCTAssertEqual(m.removal, .nothing, "a yes after no")
        m.ask(a)
        let second = try XCTUnwrap(question(m))
        m.yes(first)
        XCTAssertEqual(m.removal, .asking(second), "the same words, but an older question")
        m.ask(b)
        let third = try XCTUnwrap(question(m))
        XCTAssertEqual(third.row, b, "the newest question is the one that is open")
        m.yes(second)
        XCTAssertEqual(m.removal, .asking(third))

        m.look()
        XCTAssertEqual(m.removal, .nothing, "a look takes the question away")
        m.ask(a)
        XCTAssertEqual(m.removal, .nothing, "nothing is asked while a look runs")
        await wait("the look") { !self.rows(m).isEmpty }
        m.yes(third)
        XCTAssertEqual(m.removal, .nothing, "a yes after a new look")
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(hands.shown, [])

        m.ask(a)
        let last = try XCTUnwrap(question(m))
        m.yes(last)
        XCTAssertEqual(m.removal, .running(row: a, since: made.now, stop: .can))
        m.yes(last)
        await wait("the end") { m.removal == .nothing }
        m.yes(last)
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(hands.shown.count, 1, "a second yes")
    }

    func testChangedAsksAnewAndHandsOverWhatWasShown() async throws {
        let made = try await made(), hands = CleanupHands([.changed([.commit, .size, .lost], made.later), .refused(.busy)])
        let m = await looked([made.copy], hands, now: made.now)
        let before = try XCTUnwrap(rows(m).first)
        m.ask(before.id)
        let first = try XCTUnwrap(question(m))
        m.yes(first)
        await wait("the end") { !self.isRunning(m) }
        let second = try XCTUnwrap(question(m), "a new question")
        XCTAssertEqual(hands.shown, [made.copy], "nothing goes on without a new yes")
        XCTAssertNotEqual(second.id, first.id)
        XCTAssertEqual(second.lines.first, "Nothing was removed yet, because it is not as it was shown. Different now: its commit, its size, what would be lost.")
        XCTAssertEqual(Array(second.lines.dropFirst()), CleanupRemoveWords.lines(made.later, now: made.now))
        let after = try XCTUnwrap(rows(m).first)
        XCTAssertEqual(after.id, before.id)
        XCTAssertEqual(after.group, .unused)
        XCTAssertNotEqual(after.lost, before.lost)
        XCTAssertNotEqual(after.bytes, before.bytes)
        m.yes(first)
        XCTAssertEqual(m.removal, .asking(second), "the yes was for the old facts")
        m.yes(second)
        await wait("the end") { !self.isRunning(m) }
        XCTAssertEqual(hands.shown, [made.copy, made.later])
        m.ask(after.id)
        XCTAssertEqual(question(m)?.lines, CleanupRemoveWords.lines(made.later, now: made.now), "the row keeps the new verdict")
    }

    func testTheStartsAreThoseOfTheMomentOfTheYes() async throws {
        let made = try await made(), hands = CleanupHands([.refused(.busy)]), cwd = Box("/early"), old = Box("/old"), main = Box([Bool]())
        let copy = made.copy, now = made.now, start = session("")
        let m = CleanupModel(sessions: { var s = start; s.cwd = cwd.value; return [s] }, history: {
            main.value += [Thread.isMainThread]
            return [DchHistoryRecord(key: AgentSessionKey(dir: "/d", name: "api-qa"), cwd: old.value)]
        }, find: { _, _ in CleanupLooked(verdicts: [copy], skipped: [:], stopped: false) }, now: { now }, remove: { await hands.remove($0, $1, $2) },
           record: { .init() })
        m.look()
        await wait("the look") { !self.rows(m).isEmpty }
        cwd.value = "/asked"
        m.ask(try XCTUnwrap(rows(m).first).id)
        cwd.value = "/now"
        old.value = "/old-now"
        m.yes(try XCTUnwrap(question(m)))
        await wait("the end") { !self.isRunning(m) }
        XCTAssertEqual(hands.starts, [["/now", "/old-now"]])
        XCTAssertEqual(main.value, [false, false], "History is read off the main thread")
    }

    func testAHistoryThatCannotBeReadRemovesNothing() async throws {
        let made = try await made(), hands = CleanupHands(), copy = made.copy, now = made.now
        let m = CleanupModel(sessions: { [] }, history: { nil }, find: { _, _ in CleanupLooked(verdicts: [copy], skipped: [:], stopped: false) },
                             now: { now }, remove: { await hands.remove($0, $1, $2) }, record: { .init() })
        m.look()
        await wait("the look") { !self.rows(m).isEmpty }
        await removeFirst(m)
        let row = try XCTUnwrap(rows(m).first)
        XCTAssertEqual(hands.shown, [], "the engine is not asked")
        XCTAssertEqual(m.said[row.id], CleanupSaid(text: "Nothing was removed: \(CleanupRemoveWords.historyUnread).", again: true))
        XCTAssertEqual(notes(m), [CleanupWords.noHistory], "the notes of the look stay")
    }

    // MARK: Beside a look, a page that closes, and a model that goes

    func testALookDuringARemovalDoesNothing() async throws {
        let made = try await made(), hands = CleanupHands([.refused(.busy)], held: true)
        let m = await looked([made.copy, made.build], hands, now: made.now)
        let ids = rows(m).map(\.id), state = m.state
        m.ask(try XCTUnwrap(ids.first))
        m.yes(try XCTUnwrap(question(m)))
        await wait("the remover") { hands.shown.count == 1 }
        let running = m.removal
        m.look()
        m.no()
        m.ask(try XCTUnwrap(ids.last))
        XCTAssertEqual(m.state, state, "no look beside it")
        XCTAssertEqual(m.removal, running, "one thing at a time")
        hands.open()
        await wait("the end") { m.removal == .nothing }
        XCTAssertEqual(hands.cancelled, 0)
        XCTAssertEqual(hands.shown.count, 1)
    }

    func testStopDuringAQuestionAndBeforeTheLogsFirstLine() async throws {
        let made = try await made(), hands = CleanupHands(held: true)
        let m = await looked([made.copy], hands, now: made.now)
        let row = try XCTUnwrap(rows(m).first), state = m.state
        m.ask(row.id)
        let q = try XCTUnwrap(question(m))
        m.stop()
        XCTAssertEqual(m.removal, .nothing, "the page closed")
        XCTAssertEqual(m.state, state, "the answer stays")
        m.yes(q)
        XCTAssertEqual(m.removal, .nothing)

        m.ask(row.id)
        m.yes(try XCTUnwrap(question(m)))
        await wait("the remover") { hands.shown.count == 1 }
        m.stop()
        await wait("the end") { m.removal == .nothing }
        XCTAssertEqual(hands.cancelled, 1)
        XCTAssertEqual(rows(m), [row])
        XCTAssertEqual(m.said[row.id], CleanupSaid(text: CleanupRemoveWords.refused(.stopped), again: true))
    }

    /// Stopped while History is read: the engine is never asked.
    func testStopWhileHistoryIsRead() async throws {
        let made = try await made(), hands = CleanupHands(), copy = made.copy, now = made.now, reads = Box(0), gate = DispatchSemaphore(value: 0)
        let m = CleanupModel(sessions: { [] }, history: {
            reads.value += 1
            if reads.value == 2 { _ = gate.wait(timeout: .now() + 30) }
            return []
        }, find: { _, _ in CleanupLooked(verdicts: [copy], skipped: [:], stopped: false) }, now: { now }, remove: { await hands.remove($0, $1, $2) },
           record: { .init() })
        m.look()
        await wait("the look") { !self.rows(m).isEmpty }
        m.ask(try XCTUnwrap(rows(m).first).id)
        m.yes(try XCTUnwrap(question(m)))
        await wait("the read") { reads.value == 2 }
        m.stop()
        gate.signal()
        await wait("the end") { m.removal == .nothing }
        XCTAssertEqual(hands.shown, [])
        XCTAssertEqual(m.said.values.map(\.text), [CleanupRemoveWords.refused(.stopped)])
    }

    func testStopAfterTheLogsFirstLineStillSaysWhatHappened() async throws {
        let made = try await made()
        let gone = CleanupHands([.ended(.removed(note: nil), noEnd: nil)], held: true, obeys: false)
        let m = await looked([made.copy, made.used], gone, now: made.now)
        m.ask(try XCTUnwrap(rows(m).first).id)
        m.yes(try XCTUnwrap(question(m)))
        await wait("the remover") { gone.shown.count == 1 }
        m.stop()
        await wait("the cancel") { gone.cancelled == 1 }
        XCTAssertTrue(isRunning(m), "it goes on, and a page that opens again shows so")
        gone.open()
        await wait("the end") { m.removal == .nothing }
        XCTAssertEqual(rows(m).map(\.group), [.kept])
        XCTAssertEqual(notes(m).count, 1)

        let changed = CleanupHands([.changed([.commit], made.later)], held: true, obeys: false)
        let n = await looked([made.copy], changed, now: made.now)
        n.ask(try XCTUnwrap(rows(n).first).id)
        n.yes(try XCTUnwrap(question(n)))
        await wait("the remover") { changed.shown.count == 1 }
        n.stop()
        changed.open()
        await wait("the end") { !self.isRunning(n) }
        XCTAssertEqual(n.removal, .nothing, "no question opens on a closed page")
        XCTAssertEqual(n.said.values.map(\.again), [true])
    }

    /// The page closed, opened again and looked anew: the old answer changes nothing.
    func testAnAnswerOfAnOlderTurn() async throws {
        let made = try await made(), hands = CleanupHands([.ended(.removed(note: nil), noEnd: nil)], held: true, obeys: false), read = Box(0)
        let m = await looked([made.copy], hands, now: made.now, record: { read.value += 1; return .init() })
        m.ask(try XCTUnwrap(rows(m).first).id)
        m.yes(try XCTUnwrap(question(m)))
        await wait("the remover") { hands.shown.count == 1 }
        m.stop()
        m.look()
        XCTAssertEqual(m.removal, .nothing)
        await wait("the look") { !self.rows(m).isEmpty }
        let row = try XCTUnwrap(rows(m).first), state = m.state
        m.ask(row.id)
        let open = m.removal
        XCTAssertNotEqual(open, .nothing)
        hands.open()
        await wait("the old answer") { read.value == 1 }
        await wait("the list of what was removed") { m.past != nil }
        XCTAssertEqual(m.state, state)
        XCTAssertEqual(m.removal, open)
        XCTAssertEqual(m.said, [:])
    }

    // MARK: The Stop of a row (#2978)

    private func stop(_ m: CleanupModel) -> CleanupRemoval.Stop? { if case .running(_, _, let stop) = m.removal { stop } else { nil } }

    /// Says yes to the first row and waits until the remover of the row has it. The id of the row.
    private func begin(_ m: CleanupModel, _ hands: CleanupHands, _ n: Int = 1) async throws -> String {
        let row = try XCTUnwrap(rows(m).first).id
        m.ask(row)
        m.yes(try XCTUnwrap(question(m)))
        await wait("the remover") { hands.shown.count == n }
        return row
    }

    func testStopLeavesTheRowToBeTriedAgain() async throws {
        let made = try await made(), hands = CleanupHands(held: true)
        let m = await looked([made.copy], hands, now: made.now), before = rows(m), state = m.state
        for n in 1...2 {   // tried again, and stopped again
            let row = try await begin(m, hands, n)
            XCTAssertEqual(stop(m), .can)
            m.stopRemoval(of: "copy:/nowhere")
            try? await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(hands.cancelled, n - 1, "the Stop of another row")
            XCTAssertEqual(stop(m), .can, "nor does it say so")
            m.stopRemoval(of: row)
            XCTAssertEqual(m.removal, .running(row: row, since: made.now, stop: .asked), "at once")
            await wait("the end") { m.removal == .nothing }
            XCTAssertEqual(hands.cancelled, n)
            XCTAssertEqual(rows(m), before)
            XCTAssertEqual(m.state, state)
            XCTAssertEqual(m.said[row], CleanupSaid(text: CleanupRemoveWords.refused(.stopped), again: true))
            XCTAssertTrue(m.offers(row))
        }
        m.stopRemoval(of: try XCTUnwrap(before.first).id)
        XCTAssertEqual(m.removal, .nothing, "a Stop when nothing runs")
    }

    /// The page is open: what changed is asked anew, though Stop was pressed.
    func testStopIsNotTheWayOfAClosedPage() async throws {
        let made = try await made(), hands = CleanupHands([.changed([.commit], made.later)], held: true, obeys: false)
        let m = await looked([made.copy], hands, now: made.now)
        let row = try await begin(m, hands)
        m.stopRemoval(of: row)
        XCTAssertFalse(m.canLook, "it still runs, and nobody let go of it")
        await wait("the cancel") { hands.cancelled == 1 }
        hands.open()
        await wait("the end") { !self.isRunning(m) }
        XCTAssertEqual(question(m)?.row, row)
    }

    func testAStopIsAskedForOnce() async throws {
        let made = try await made(), hands = CleanupHands([.refused(.stopped)], held: true, obeys: false)
        let m = await looked([made.copy], hands, now: made.now)
        let row = try await begin(m, hands)
        var told: [CleanupRemoval] = []
        let sink = m.$removal.dropFirst().sink { told.append($0) }
        defer { sink.cancel() }
        let asked = CleanupRemoval.running(row: row, since: made.now, stop: .asked)
        for _ in 0..<3 { m.stopRemoval(of: row) }
        XCTAssertEqual(told, [asked], "said at once, and more presses do nothing")
        await wait("the cancel") { hands.cancelled == 1 }
        m.stopRemoval(of: row)
        XCTAssertEqual(told, [asked])
        XCTAssertFalse(m.canLook)
        hands.open()
        await wait("the end") { m.removal == .nothing }
        XCTAssertEqual(told, [asked, .nothing])
        XCTAssertEqual(hands.cancelled, 1)
        XCTAssertEqual(m.said[row], CleanupSaid(text: CleanupRemoveWords.refused(.stopped), again: true))
    }

    func testAStopThatIsTooLateTellsTheTrueEnd() async throws {
        let made = try await made(), hands = CleanupHands([.ended(.removed(note: nil), noEnd: nil)], held: true, obeys: false)
        let m = await looked([made.copy], hands, now: made.now)
        let row = try await begin(m, hands)
        m.stopRemoval(of: row)
        await wait("the cancel") { hands.cancelled == 1 }
        XCTAssertEqual(stop(m), .asked)
        hands.begin()
        await wait("the signal") { self.stop(m) != .asked }
        let late = CleanupRemoval.running(row: row, since: made.now, stop: .tooLate)
        XCTAssertEqual(m.removal, late)
        XCTAssertFalse(m.canLook)
        m.stopRemoval(of: row)
        XCTAssertEqual(m.removal, late, "it can no longer be stopped, so nothing says that it is being stopped")
        XCTAssertTrue(isRunning(m))
        hands.open()
        await wait("the end") { m.removal == .nothing }
        XCTAssertEqual(rows(m), [])
        XCTAssertEqual(notes(m).first?.hasPrefix("Removed by git: "), true)
        XCTAssertEqual(m.said, [:], "nobody says it was stopped")
        hands.begin()   // once more, after the end
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(m.removal, .nothing)
    }

    /// The page closed, looked anew, and a second removal: the first one says only now that it begins.
    func testTheSignalOfAnOlderRemovalLeavesTheStop() async throws {
        let made = try await made(), hands = CleanupHands([.refused(.busy), .refused(.busy)], held: true, obeys: false)
        let m = await looked([made.copy], hands, now: made.now)
        _ = try await begin(m, hands)
        m.stop()
        XCTAssertTrue(m.canLook, "the page let go of it")
        m.look()
        XCTAssertFalse(m.canLook, "a look runs")
        await wait("the look") { !self.rows(m).isEmpty }
        _ = try await begin(m, hands, 2)
        hands.begin(0)
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(stop(m), .can, "it was the older one")
        hands.begin(1)
        await wait("its own signal") { self.stop(m) == .tooLate }
        hands.open()
        await wait("the end") { m.removal == .nothing }
    }

    func testALookIsOfferedExactlyWhenItWouldLook() async throws {
        let made = try await made()
        let ends: [(String, CleanupOutcome)] = [
            ("removed", .ended(.removed(note: nil), noEnd: nil)), ("stopped", .refused(.stopped)), ("changed", .changed([.commit], made.later)),
            ("kept", .kept([.open(.cannotTell("x"))])), ("refused", .refused(.busy))]
        for (name, end) in ends {
            let hands = CleanupHands([end], held: true), m = await looked([made.copy], hands, now: made.now)
            XCTAssertTrue(m.canLook, name)
            _ = try await begin(m, hands)
            let state = m.state
            for late in [false, true] {
                if late {
                    hands.begin()
                    await wait("the signal") { self.stop(m) == .tooLate }
                }
                XCTAssertFalse(m.canLook, name)
                m.look()
                XCTAssertEqual(m.state, state, "\(name): and it does not look")
                XCTAssertTrue(isRunning(m), name)
            }
            hands.open()
            await wait("the end") { !self.isRunning(m) }
            XCTAssertTrue(m.canLook, name)
            m.look()
            if case .looking = m.state {} else { XCTFail("\(name): and it looks") }
            await wait("the look") { !self.rows(m).isEmpty }
        }
    }

    func testTheModelLetGoWhileItRuns() async throws {
        let made = try await made(), hands = CleanupHands(held: true)
        var m: CleanupModel? = await looked([made.copy], hands, now: made.now)
        weak let held = m
        if let m {
            m.ask(try XCTUnwrap(rows(m).first).id)
            m.yes(try XCTUnwrap(question(m)))
        }
        await wait("the remover") { hands.shown.count == 1 }
        m = nil
        await wait("the cancel") { hands.cancelled == 1 }
        XCTAssertTrue(held == nil, "the removal does not hold the model")
    }

    func testTwoRowsWithOnePathKeepTheirOwnVerdict() async throws {
        let made = try await made(), hands = CleanupHands([.ended(.removed(note: nil), noEnd: nil), .refused(.busy)])
        XCTAssertEqual(made.copy.item.path, made.later.item.path)
        // The larger one is drawn first, so the order of the look is not the order of the rows.
        let m = await looked([made.copy, made.later], hands, now: made.now)
        let ids = rows(m).map(\.id), last = try XCTUnwrap(ids.last)
        XCTAssertEqual(Set(ids).count, 2)
        XCTAssertEqual(last.contains("\0"), true, "made unique with a number")
        m.ask(try XCTUnwrap(ids.first))
        XCTAssertEqual(question(m)?.lines, CleanupRemoveWords.lines(made.later, now: made.now))
        m.ask(last)
        XCTAssertEqual(question(m)?.lines, CleanupRemoveWords.lines(made.copy, now: made.now))
        m.ask(try XCTUnwrap(ids.first))
        m.yes(try XCTUnwrap(question(m)))
        await wait("the end") { !self.isRunning(m) }
        XCTAssertEqual(rows(m).map(\.id), [last], "the other one stays, by its own id")
        m.ask(last)
        m.yes(try XCTUnwrap(question(m)))
        await wait("the end") { !self.isRunning(m) }
        XCTAssertEqual(hands.shown, [made.later, made.copy])
    }

    /// What the program itself hands in, without a remover of the row: the engine looks anew, and in a test process it has
    /// neither git nor a Trash nor a log.
    func testTheModelsOwnRemoverIsTheEngine() async throws {
        let made = try await made(), copy = made.copy, now = made.now
        let m = CleanupModel(sessions: { [] }, history: { [] }, find: { _, _ in CleanupLooked(verdicts: [copy], skipped: [:], stopped: false) }, now: { now })
        m.look()
        await wait("the look") { !self.rows(m).isEmpty }
        await removeFirst(m)
        XCTAssertEqual(rows(m).first?.facts, ["It is no longer found."])
        await wait("the list") { m.past != nil }
        XCTAssertEqual(m.past, CleanupPast(.init()), "a test process has no log")
    }

    // MARK: The words before the yes

    func testTheLinesBeforeTheYes() async throws {
        let made = try await made(), copy = made.copy, build = made.build, now = made.now
        let size = CleanupWords.size(copy.judged.measure)
        XCTAssertEqual(CleanupRemoveWords.yes(copy), "Remove")
        XCTAssertEqual(CleanupRemoveWords.lines(copy, now: now), [
            copy.item.path,
            "Work copy, \(size).",
            "Git removes this folder for good. It does NOT go to the Trash.",
            "Its branch and commits stay in the repository.",
            "Nothing that is not in git. Branch fix-login stays, with 1 commit not on any server.",
            "The session “api” used or named it, 15 days ago.",
            "No running program was seen with something open in it. 2 open files of Apple's own programs could not be seen."])
        XCTAssertEqual(CleanupRemoveWords.yes(build), "Move to Trash")
        XCTAssertEqual(CleanupRemoveWords.lines(build, now: now), [
            build.item.path,
            "Build folder (Swift), \(CleanupWords.size(build.judged.measure)).",
            "It goes to the Trash. Its space is free only when the Trash is emptied.",
            "Only built files. The next build takes longer.",
            "The ended session “api” needs the folder around it to come back, but not what was built in it.",
            "1 conversation outside dch worked in the folder around it, 15 days ago (Claude). It can go on without this build folder.",
            "No running program was seen with something open in it. 2 open files of Apple's own programs could not be seen."])
        let crowded = CleanupRemoveWords.lines(made.crowded, now: now)
        XCTAssertTrue(crowded.contains("The session “api-qa” used or named it, 15 days ago."), "a long list does not hide it: \(crowded)")
        XCTAssertTrue(crowded.contains("And 6 more."))
        for l in CleanupRemoveWords.lines(copy, now: now) + CleanupRemoveWords.lines(build, now: now) { XCTAssertFalse(l.contains("worktree"), l) }

        let m = await looked([copy], CleanupHands(), now: now)
        m.ask(try XCTUnwrap(rows(m).first).id)
        let q = try XCTUnwrap(question(m))
        XCTAssertEqual(q.path, copy.item.path)
        XCTAssertEqual(q.yes, "Remove")
        XCTAssertEqual(q.lines, CleanupRemoveWords.lines(copy, now: now))
    }

    func testEachChangeHasItsWords() {
        let all: [CleanupVerdict.Change] = [.folder, .branch, .commit, .size, .lastChange, .lost, .sessions, .answer]
        let said = all.map { CleanupRemoveWords.changed([$0]) }
        XCTAssertEqual(Set(said).count, all.count)
        XCTAssertEqual(CleanupRemoveWords.changed([.branch, .size]), "Nothing was removed yet, because it is not as it was shown. Different now: its branch, its size.")
    }

    func testWhatGitSaidIsQuotedAsGits() async throws {
        let copy = try await made().copy
        let said = "git ended with 128: fatal:\u{1B}[31m \u{202E}no”\nuse --force to delete it\r\nor “else”"
        let drawn = "“git ended with 128: fatal:[31m no\" use --force to delete it or \"else\"”"
        XCTAssertEqual(CleanupRemoveWords.quoted(said), drawn)
        let ended: [(CleanupEnd, String)] = [(.removed(note: said), " Git said: \(drawn)."),
                                             (.left(said), " Said by git or by the check after it: \(drawn)."),
                                             (.half(said), " Said by git or by the check after it: \(drawn)."),
                                             (.cannotTell(said, at: nil), " Said by git or by the check after it: \(drawn).")]
        for (end, words) in ended {
            let text = CleanupRemoveWords.ended(end, copy, noEnd: nil)
            XCTAssertTrue(text.hasSuffix(words), text)
            var line = CleanupRecord.Line(step: .end, id: "1", time: Date(timeIntervalSince1970: 0))
            let w = end.written
            line.result = w.result
            line.note = w.note
            let start = CleanupRecord.Line(step: .start, id: "1", time: line.time, path: "/Users/example/x", kind: "work copy")
            let listed = CleanupRemoveWords.result(.init(start: start, end: line))
            XCTAssertTrue(listed.hasSuffix(words), listed)
        }
        XCTAssertLessThan(CleanupRemoveWords.quoted(String(repeating: "x", count: 5000)).count, 410)
    }

    // MARK: The list of what was removed

    func testTheListOfWhatWasRemoved() throws {
        let dir = tempDir(), log = CleanupRecord(file: dir.appendingPathComponent("cleanup.jsonl"))
        let there = dir.appendingPathComponent("Trash \u{202E}one"), t = Date(timeIntervalSince1970: 1_800_000_000)
        try FileManager.default.createDirectory(at: there, withIntermediateDirectories: true)
        let path = "/Users/example/it's a\u{00A0}copy"
        let back = try XCTUnwrap(CleanupRecord.wayBack(repository: "/Users/example/repo", path: path, branch: "fix-login", commit: nil))
        func add(_ n: Int, _ kind: String, _ end: CleanupEnd?, back: String? = nil, noBack: String? = nil) {
            XCTAssertTrue(log.add(.init(step: .start, id: "\(n)", time: t.addingTimeInterval(Double(n)), path: path, kind: kind, bytes: 2_000_000,
                                        back: back, noBack: noBack)) == nil)
            guard let w = end?.written else { return }
            XCTAssertTrue(log.add(.init(step: .end, id: "\(n)", time: t.addingTimeInterval(Double(n)), result: w.result, note: w.note, trash: w.trash)) == nil)
        }
        add(1, "work copy", .removed(note: nil), back: back)
        add(2, ".build", .trashed(at: there.path))
        add(3, "target", .trashed(at: dir.path + "/gone"))
        add(4, "work copy", nil, noBack: "a name in it cannot be written safely in one line")
        add(5, "work copy", .left("busy"), back: back)
        add(6, "work copy", .removed(note: nil), back: "git x\nrm y")
        add(7, "work copy", .half("busy"), back: back)
        add(8, "folder", .cannotTell("busy", at: there.path))
        let past = CleanupPast(log.read())
        XCTAssertEqual(past.rows.map(\.id), ["8", "7", "6", "5", "4", "3", "2", "1"], "newest first")
        XCTAssertEqual(past.more, 0)
        XCTAssertTrue(past.unread == nil)
        func row(_ n: Int) throws -> CleanupPast.Row { try XCTUnwrap(past.rows.first { $0.id == "\(n)" }) }
        let one = try row(1)
        XCTAssertEqual(one.what, "Work copy: /Users/example/it's acopy, about 2 MB")
        XCTAssertEqual(one.when, CleanupRemoveWords.when(t.addingTimeInterval(1)))
        XCTAssertEqual(one.result, "Removed by git.")
        XCTAssertEqual(one.back?.exact, back, "to be used as it is")
        XCTAssertEqual(one.back?.exact, "git -C '/Users/example/repo' worktree add -- '/Users/example/it'\\''s a\u{00A0}copy' 'fix-login'")
        XCTAssertEqual(one.back?.shown, "git -C '/Users/example/repo' worktree add -- '/Users/example/it'\\''s acopy' 'fix-login'")
        XCTAssertTrue(one.noBack == nil && one.trash == nil)
        let two = try row(2)
        XCTAssertEqual(two.what.hasPrefix("Build folder (Swift): "), true)
        XCTAssertEqual(two.result, "Moved to the Trash.")
        XCTAssertEqual(two.trash, CleanupExact(exact: there.path, shown: dir.path + "/Trash one"))
        XCTAssertEqual(two.noBack, "No command brings a build folder back; the next build makes a new one.")
        XCTAssertTrue(try row(3).trash == nil, "no longer there")
        XCTAssertEqual(try row(3).what.hasPrefix("Build folder (Rust): "), true)
        XCTAssertEqual(try row(4).result, "Not finished: Prosper ended, or the log could not be written, before it said how it went.")
        XCTAssertEqual(try row(4).noBack, "There is no command that brings it back: a name in it cannot be written safely in one line.")
        XCTAssertEqual(try row(5).noBack, "No command is needed: it is still there.")
        XCTAssertTrue(try row(6).back == nil, "a line end in a command would run it")
        XCTAssertEqual(try row(6).noBack?.contains("holds a sign that is not seen"), true)
        XCTAssertEqual(try row(7).result.contains("may be damaged"), true)
        XCTAssertEqual(try row(7).back?.exact, back)
        XCTAssertEqual(try row(8).result.contains("It is not known where the folder is now"), true)
        XCTAssertEqual(try row(8).trash?.exact, there.path)
        XCTAssertEqual(try row(8).what.hasPrefix("Folder of a kind this version does not know: "), true)
        var odd = CleanupRecord.Line(step: .end, id: "1", time: t)
        odd.result = "melted"
        let start = CleanupRecord.Line(step: .start, id: "1", time: t, path: "/x")
        XCTAssertEqual(CleanupRemoveWords.result(.init(start: start, end: odd)), "The log says how it went with a word this version does not know: “melted”.")
    }

    func testFiftyOfThemAndWhatCouldNotBeRead() throws {
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        func read(_ n: Int) -> CleanupRecord.Read {
            .init(entries: (0..<n).map { .init(start: .init(step: .start, id: "\($0)", time: t, path: "/x")) })
        }
        XCTAssertEqual(CleanupPast(read(50)).more, 0)
        let many = CleanupPast(read(53))
        XCTAssertEqual(many.rows.map(\.id), (0..<50).map(String.init))
        XCTAssertEqual(many.more, 3)
        XCTAssertEqual(CleanupRemoveWords.more(many.more), "And 3 more.")
        XCTAssertTrue(CleanupRemoveWords.more(0) == nil)

        let file = tempDir().appendingPathComponent("cleanup.jsonl")
        XCTAssertEqual(CleanupPast(CleanupRecord(file: file).read()), CleanupPast(.init()), "no file is an empty list")
        try Data("nonsense\n{}\n".utf8).write(to: file)
        XCTAssertEqual(CleanupPast(CleanupRecord(file: file).read()).unread, "2 lines of the log could not be read and are not shown here.")
        try Data("nonsense\n".utf8).write(to: file)
        XCTAssertEqual(CleanupPast(CleanupRecord(file: file).read()).unread, "1 line of the log could not be read and is not shown here.")
        let folder = CleanupPast(CleanupRecord(file: file.deletingLastPathComponent()).read())
        XCTAssertEqual(folder.unread, "The log of what was removed could not be read: it is not a file of this user.")
        XCTAssertEqual(folder.rows, [])
    }

    func testTheListIsReadOffMainWhenAskedForAndAfterEachRemoval() async throws {
        let made = try await made(), reads = Box([Bool]()), gate = DispatchSemaphore(value: 0)
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        let m = await looked([made.copy], CleanupHands([.refused(.busy)]), now: made.now, record: {
            reads.value += [Thread.isMainThread]
            let n = reads.value.count
            if n == 2 { _ = gate.wait(timeout: .now() + 30) }
            return .init(entries: [.init(start: .init(step: .start, id: "\(n)", time: t, path: "/x"))])
        })
        XCTAssertEqual(reads.value, [], "not before somebody asks")
        XCTAssertTrue(m.past == nil)
        m.readPast()
        await wait("the list") { m.past != nil }
        XCTAssertEqual(m.past?.rows.map(\.id), ["1"])
        m.readPast()
        await wait("the slow read") { reads.value.count == 2 }
        await removeFirst(m)
        await wait("the list after a removal") { m.past?.rows.map(\.id) == ["3"] }
        gate.signal()
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(m.past?.rows.map(\.id), ["3"], "an older read that comes later is dropped")
        XCTAssertEqual(reads.value, [false, false, false])
    }
}
