import Combine
import Darwin
import Foundation
@testable import ProsperApp
import ProsperDCH
import ProsperEngineKernel
import XCTest

/// #2909. No row reads a session, History, a list of programs or a real dch: each brings its own. Repositories are made in
/// the row's folder by the real git with none of the person's settings. The rows of "foreign signer" do not exist: this
/// piece loads no code.
private struct Repo {
    let root: String
    let tool: String
    static let quiet = ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]
    /// Twenty days on: what the row just made has been quiet for long enough.
    static let later: @Sendable () -> Date = { Date().addingTimeInterval(20 * 86_400) }

    init(_ dir: URL, files: [String] = []) throws {
        root = try XCTUnwrap(CleanupFinder.realPath(dir.path))
        tool = try CleanupGit.find() ?? { throw XCTSkip("no developer tools here") }()
        try FileManager.default.createDirectory(atPath: root + "/home", withIntermediateDirectories: true)
        for f in [".gitignore", "Package.swift"] + files { try put("repo/" + f, f == ".gitignore" ? ".build/\n" : "x\n") }
        try git(["init", "-q", "-b", "main"], in: "repo")
        try git(["add", "."], in: "repo")
        try git(["commit", "-qm", "one"], in: "repo")
    }

    func path(_ p: String) -> String { root + "/" + p }

    func put(_ p: String, _ text: String = "x\n") throws {
        try FileManager.default.createDirectory(atPath: path((p as NSString).deletingLastPathComponent), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: URL(fileURLWithPath: path(p)))
    }

    func git(_ args: [String], in folder: String) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.currentDirectoryURL = URL(fileURLWithPath: path(folder))
        p.environment = ["PATH": "/usr/bin:/bin", "HOME": path("home"), "GIT_AUTHOR_NAME": "a", "GIT_AUTHOR_EMAIL": "a@example.com",
                         "GIT_COMMITTER_NAME": "a", "GIT_COMMITTER_EMAIL": "a@example.com", "GIT_ALLOW_PROTOCOL": "file"]
            .merging(Self.quiet) { $1 }
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, "git \(args)")
    }

    func copy(_ name: String, branch: String? = nil) throws {
        try git(["worktree", "add", "-q", "-b", branch ?? name, path(name)], in: "repo")
    }

    func proof(_ dch: CleanupDch) -> CleanupProof {
        CleanupProof(finder: CleanupFinder(git: CleanupGit(tool: tool, extra: Self.quiet), home: path("home"), own: [],
                                           disk: CleanupDisk(place: { _ in nil }, mounts: { [] })),
                     dch: dch, open: NothingOpen(), now: Self.later)
    }

    /// A dch that says its pid and then nothing for a minute.
    func silentDch() throws -> CleanupDch {
        try put("bin/dch", "#!/bin/sh\necho $$ >> '\(path("pids"))'\nexec sleep 60\n")
        let tool = path("bin/dch")
        XCTAssertEqual(chmod(tool, 0o755), 0)
        return CleanupDch(binary: { DchCommand.Binary(path: tool, version: [1, 303, 1]) }, sockets: { ["/nowhere"] })
    }

    var pids: [pid_t] {
        ((try? String(contentsOfFile: path("pids"), encoding: .utf8)) ?? "").split(separator: "\n").compactMap { pid_t($0) }
    }
}

private struct NothingOpen: CleanupOpenFolders {
    func look(for folders: [String]) async -> CleanupOpened {
        CleanupOpened(answers: Dictionary(folders.map { ($0, .free) }, uniquingKeysWith: { a, _ in a }), passedOver: 2)
    }
}

private struct By: Sendable {
    var name = "api", session = "live", how = "cwd", last: Int?
}

/// dch as a function: `by` says who is tied to a folder.
/// `talks`: the times of the conversations of Claude outside dch.
private func fakeDch(_ by: [String: [By]] = [:], talks: [String: [Int]] = [:], version: [Int]? = [1, 303, 1]) -> CleanupDch {
    CleanupDch(binary: { version.map { DchCommand.Binary(path: "/nowhere/dch", version: $0) } }, sockets: { ["/sockets"] }, run: { _, args, _, _ in
        let rows: [[String: Any]] = args.dropFirst(4).map { f in
            let own = by[f] ?? [], users = own.filter { $0.how != "listed" }
            let said = (talks[f] ?? []).map { ["agent": "claude", "id": "c-1", "cwd": f, "last": $0] as [String: Any] }
            let use = users.contains { $0.session == "live" } ? "live" : !users.isEmpty ? "revivable"
                : !said.isEmpty ? "resumable" : own.isEmpty ? "none_seen" : "listed"
            return ["path": f, "use": use, "complete": true, "by": own.map { b in
                var r: [String: Any] = ["name": b.name, "id": "id-1", "session": b.session, "how": b.how]
                if let last = b.last { r["last"] = last }
                return r
            }, "conversations": said, "conversations_total": said.count]
        }
        return .ended(0, (try? JSONSerialization.data(withJSONObject: rows)) ?? Data())
    })
}

/// What the model asked for, in order, and the answers it waits for.
private final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var said: [String] = [], folders: [[String]] = []
    let gates = [DispatchSemaphore(value: 0), DispatchSemaphore(value: 0)]

    func say(_ s: String) { lock.withLock { said.append(s) } }
    var all: [String] { lock.withLock { said } }
    var asked: [[String]] { lock.withLock { folders } }

    /// Answers when its gate opens, cancelled or not.
    func find(_ starts: [String]) async -> CleanupLooked {
        let n = lock.withLock { folders.append(starts); return folders.count - 1 }
        await withCheckedContinuation { c in
            DispatchQueue.global().async {
                if n < self.gates.count { _ = self.gates[n].wait(timeout: .now() + 30) }
                c.resume()
            }
        }
        say("answered")
        return CleanupLooked(verdicts: [], skipped: ["/look/\(n)": .gone], stopped: false)
    }
}

@MainActor
final class CleanupModelTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 2_000_000_000)
    private let day: TimeInterval = 86_400

    private func session(_ cwd: String, dir: String = "/d") -> AgentSession {
        var s = AgentSession(key: AgentSessionKey(dir: dir, name: "api"), alias: "", activity: 0, state: AgentState(dch: "working"), agents: 0)
        s.cwd = cwd
        return s
    }

    private func record(_ cwd: String, agent: String? = nil, dir: String = "/d") -> DchHistoryRecord {
        var r = DchHistoryRecord(key: AgentSessionKey(dir: dir, name: "api-qa"), cwd: cwd)
        r.agent = agent.map { DchHistoryRecord.Agent(cwd: $0) }
        return r
    }

    private func wait(_ what: String, line: UInt = #line, _ done: () -> Bool) async {
        for _ in 0..<3000 {
            if done() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("never came: \(what)", line: line)
    }

    private func gone(_ pid: pid_t?) async {
        await wait("the end of dch") { pid.map { kill($0, 0) != 0 } ?? false }   // signal 0: a question, nothing is sent
    }

    private func list(_ m: CleanupModel) -> CleanupList? {
        if case .looked(_, let l) = m.state { l } else { nil }
    }

    private func looked(_ s: Repo, _ dch: CleanupDch) async -> CleanupList? {
        let proof = s.proof(dch), start = session(s.path("repo"))
        let m = CleanupModel(sessions: { [start] }, history: { [] }, find: { starts, _ in await proof.look(starts) }, now: Repo.later)
        m.look()
        await wait("the answer") { m.state != .notLooked && self.list(m) != nil }
        return list(m)
    }

    // MARK: Where it looks

    func testTheFoldersOfThisMacEachOnce() {
        XCTAssertEqual(CleanupStarts.folders(
            sessions: [session("/a"), session(""), session("/far", dir: "@studio"), session("/a"), session("/b")],
            history: [record("/b", agent: "/c"), record("/far2", agent: "/far3", dir: "@studio"), record("", agent: ""), record("/d")]),
            ["/a", "/b", "/c", "/d"])
    }

    // MARK: The states

    func testALookRunsOnlyWhenAskedAndOneAtATime() async {
        let calls = Calls(), start = session("/a"), old = record("/b", agent: "/c"), now = self.now
        let m = CleanupModel(sessions: { calls.say("sessions"); return [start] },
                             history: { calls.say(Thread.isMainThread ? "history on main" : "history"); return [old] },
                             find: { starts, _ in await calls.find(starts) }, now: { now })
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(m.state, .notLooked)
        XCTAssertEqual(calls.all, [], "nothing is read before the person asks")
        m.stop()
        XCTAssertEqual(m.state, .notLooked, "nothing to stop")

        m.look()
        XCTAssertEqual(m.state, .looking(since: now))
        await wait("the question") { calls.asked.count == 1 }
        m.look()
        XCTAssertEqual(calls.all, ["sessions", "history"], "the second press starts nothing")
        XCTAssertEqual(calls.asked, [["/a", "/b", "/c"]])
        calls.gates[0].signal()
        await wait("the answer") { self.list(m) != nil }
        let first = CleanupModel.State.looked(at: now, CleanupList(rows: [], skipped: ["/look/0": .gone]))
        XCTAssertEqual(m.state, first)
        m.stop()
        XCTAssertEqual(m.state, first, "an answer that is there stays")

        calls.gates[1].signal()
        m.look()
        XCTAssertEqual(m.state, .looking(since: now))
        await wait("the second answer") { self.list(m) != nil }
        XCTAssertEqual(list(m)?.skipped, ["/look/1: The folder is no longer there."])
    }

    func testStopAndALateAnswer() async {
        let calls = Calls(), now = self.now
        let m = CleanupModel(sessions: { [] }, history: { nil }, find: { starts, _ in await calls.find(starts) }, now: { now })
        m.look()
        await wait("the question") { calls.asked.count == 1 }
        m.stop()
        XCTAssertEqual(m.state, .stopped)
        m.look()
        await wait("the second question") { calls.asked.count == 2 }
        calls.gates[0].signal()
        await wait("the late answer") { calls.all.count == 1 }
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(m.state, .looking(since: now), "the first look's answer changes nothing")
        calls.gates[1].signal()
        await wait("the answer") { self.list(m) != nil }
        XCTAssertEqual(list(m)?.skipped, ["/look/1: The folder is no longer there."])
        XCTAssertEqual(list(m)?.notes, [CleanupWords.noHistory])
    }

    func testStopWhileHistoryIsRead() async {
        let calls = Calls(), read = DispatchSemaphore(value: 0)
        let m = CleanupModel(sessions: { [] }, history: {
            calls.say("reading")
            _ = read.wait(timeout: .now() + 30)
            calls.say("read")
            return []
        }, find: { starts, _ in await calls.find(starts) })
        m.look()
        await wait("the read") { calls.all == ["reading"] }
        m.stop()
        XCTAssertEqual(m.state, .stopped)
        read.signal()
        await wait("the end of the read") { calls.all.count == 2 }
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(calls.asked, [], "nothing is looked for any more")
        XCTAssertEqual(m.state, .stopped)
    }

    /// Stop ends dch; so does letting go of the model.
    func testStopAndLettingGoEndDch() async throws {
        let s = try Repo(tempDir())
        try s.copy("one")
        let proof = s.proof(try s.silentDch()), start = session(s.path("repo"))
        func model() -> CleanupModel { CleanupModel(sessions: { [start] }, history: { [] }, find: { starts, _ in await proof.look(starts) }) }
        let stopped = model()
        stopped.look()
        await wait("dch") { s.pids.count == 1 }
        stopped.stop()
        XCTAssertEqual(stopped.state, .stopped)
        await gone(s.pids.first)

        var dropped: CleanupModel? = model()
        weak let held = dropped
        dropped?.look()
        await wait("the second dch") { s.pids.count == 2 }
        dropped = nil
        XCTAssertTrue(held == nil, "the look does not hold the model")
        await gone(s.pids.last)
    }

    // MARK: What it is doing (#3081)

    /// Stop in every phase: what ran is gone, and nothing more is told.
    func testStopInEachPhaseLeavesNothingRunningAndNothingTold() async throws {
        struct Hangs: CleanupOpenFolders {
            let calls: Calls
            func look(for folders: [String]) async -> CleanupOpened {
                calls.say("asked")
                try? await Task.sleep(for: .seconds(60))
                calls.say(Task.isCancelled ? "ended" : "not ended")
                return CleanupOpened()
            }
        }
        // What of git hangs, and the words of the phase. dch hangs in the last one, the programs in the one before.
        for (hangs, phase) in [("worktree\\ *", "Finding work copies"), ("ls-files\\ *Package.swift*", "Looking for build folders"),
                               ("status\\ *", "Asking git about each work copy"), ("*--remotes", "Measuring what may be unused"),
                               ("", "Looking at the running programs"), ("", "Asking which sessions use them")] {
            let s = try Repo(tempDir()), calls = Calls(), start = session(s.path("repo"))
            for n in ["a", "b", "c", "d", "e"] { try s.copy(n) }
            try s.put("bin/git", "#!/bin/sh\ncase \"$*\" in \(hangs.isEmpty ? "none" : hangs)) echo $$ >> '\(s.path("pids"))'; exec sleep 60;; esac\nexec '\(s.tool)' \"$@\"\n")
            XCTAssertEqual(chmod(s.path("bin/git"), 0o755), 0)
            var proof = s.proof(phase.contains("sessions") ? try s.silentDch() : fakeDch())
            proof.finder.git = CleanupGit(tool: s.path("bin/git"), limit: 60, extra: Repo.quiet)
            if phase.contains("programs") { proof.open = Hangs(calls: calls) }
            let m = CleanupModel(sessions: { [start] }, history: { [] }, find: { [proof] in
                let looked = await proof.look($0, tell: $1)
                calls.say("look ended")
                return looked
            })
            m.look()
            XCTAssertEqual(m.progress, .history)
            await wait("what hangs in: " + phase) { calls.all == ["asked"] || !s.pids.isEmpty }
            await wait(phase) { m.progress.map(CleanupWords.phase) == phase }
            m.stop()
            XCTAssertTrue(m.progress == nil, phase)
            XCTAssertEqual(m.state, .stopped, phase)
            await wait("the end of the look in: " + phase) { calls.all.contains("look ended") }
            for pid in s.pids { await gone(pid) }
            if phase.contains("programs") { XCTAssertEqual(calls.all, ["asked", "ended", "look ended"]) }
            try? await Task.sleep(for: .milliseconds(300))
            XCTAssertTrue(m.progress == nil, "late: " + phase)
            XCTAssertEqual(m.state, .stopped, phase)
        }
    }

    /// The page changes a few times a second however often the look tells, shows the newest, and hears nothing of an old look.
    func testTheProgressIsShownInTimeAndEndsWithItsLook() async {
        final class Tells: @unchecked Sendable {
            private let lock = NSLock()
            private var kept: [CleanupProgress.Tell] = []
            func keep(_ t: @escaping CleanupProgress.Tell) { lock.withLock { kept.append(t) } }
            var all: [CleanupProgress.Tell] { lock.withLock { kept } }
        }
        let calls = Calls(), tells = Tells(), now = self.now
        let m = CleanupModel(sessions: { [] }, history: { [] }, find: { tells.keep($1); return await calls.find($0) }, now: { now })
        XCTAssertTrue(m.progress == nil)
        var shown: [CleanupProgress] = []
        let watch = m.$progress.sink { if let p = $0 { shown.append(p) } }
        defer { watch.cancel() }
        m.look()
        await wait("the look") { tells.all.count == 1 }
        let clock = ContinuousClock(), begun = clock.now
        for i in 0...200 {
            tells.all.first?(.copies(i, of: 200))
            try? await Task.sleep(for: .milliseconds(2))
        }
        await wait("the newest") { m.progress == .copies(200, of: 200) }
        let most = Int((clock.now - begun) / CleanupModel.between) + 3   // the first of all, the first told, and a part of a time
        XCTAssertLessThanOrEqual(shown.count, most)
        XCTAssertGreaterThan(shown.count, 2)
        XCTAssertEqual(shown.first, .history)

        m.stop()
        XCTAssertTrue(m.progress == nil)
        m.look()
        await wait("the second look") { tells.all.count == 2 }
        tells.all.first?(.copies(1, of: 200))
        try? await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(m.progress, .history, "the first look tells nothing any more")
        tells.all.last?(.sessions)
        await wait("the step of the second") { m.progress == .sessions }
        calls.gates[1].signal()
        await wait("the answer") { self.list(m) != nil }
        XCTAssertTrue(m.progress == nil, "gone at the end")
        tells.all.last?(.programs)
        try? await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(m.progress == nil)
        calls.gates[0].signal()
    }

    func testTheWordsOfTheProgress() {
        let steps: [CleanupProgress] = [.history, .starts, .builds(0, of: 43), .copies(14, of: 43), .programs, .measuring(9, of: 9), .sessions]
        XCTAssertEqual(steps.map(CleanupWords.progress), [
            "Reading History", "Finding work copies", "Looking for build folders: 0 of 43 done", "Asking git about each work copy: 14 of 43 done",
            "Looking at the running programs", "Measuring what may be unused: 9 of 9 done", "Asking which sessions use them"])
    }

    // MARK: The rows

    func testTheRowsOfALook() async throws {
        let s = try Repo(tempDir())
        try s.copy("one", branch: "fix-login")
        try s.copy("used")
        try s.copy("odd\u{202E}name", branch: "odd")
        try s.put("repo/.build/workspace-state.json", String(repeating: "x", count: 300_000))
        let last = Int(Date().timeIntervalSince1970) + 17 * 86_400 - 60   // three days before the look's clock
        let l = await looked(s, fakeDch([s.path("one"): [By(how: "listed", last: last)], s.path("used"): [By()],
                                         s.path("repo"): [By(session: "revivable")]]))
        let rows = try XCTUnwrap(l).rows
        XCTAssertEqual(rows.map(\.path), [s.path("repo/.build"), s.path("one"), s.path("oddname"), s.path("used"), s.path("repo")],
                       "unused first, the largest first; two kept ones of one size by path; the main folder last")
        XCTAssertEqual(rows.map(\.group), [.unused, .unused, .kept, .kept, .mainFolder])
        XCTAssertEqual(rows.last.map { [$0.size, $0.lastChange] }, ["", ""], "it was not measured, and nothing is said of that")
        XCTAssertTrue(rows.last.map { $0.bytes == nil } ?? false)
        XCTAssertEqual(rows.dropLast().filter { $0.size.isEmpty || !$0.lastChange.hasPrefix("last change ") || $0.bytes == nil }, [], "the others were")
        XCTAssertEqual(rows.map(\.lost), ["Only built files. The next build takes longer.",
                                          "Nothing that is not in git. Branch fix-login stays, with 1 commit not on any server.", nil, nil, nil])
        XCTAssertEqual(rows.first?.kind, "Build folder (Swift)")
        XCTAssertEqual(rows.first?.size.hasPrefix("about "), true)
        XCTAssertEqual(rows.first?.lastChange, "last change 20 days ago")
        XCTAssertEqual(rows.first?.facts.contains("The ended session “api” needs the folder around it to come back, but not what was built in it."), true)
        XCTAssertEqual(rows.dropFirst().first?.facts, [
            "No running session was seen at work in it, or naming it in the last 14 days. No ended session that dch knows needs it to come back, and no conversation outside dch was seen that worked in it.",
            "The session “api” only listed it, 3 days ago.",
            "No running program was seen with something open in it. 2 open files of Apple's own programs could not be seen.",
            "The last change in it was 20 days ago.",
            "Git has everything in it, and nothing it began there is left half done."])
        XCTAssertEqual(rows.dropLast().last?.facts, ["The session “api” works in it."])
        XCTAssertEqual(rows.last?.facts, ["It is the main folder of its repository."])
        XCTAssertEqual(l?.notes, [])
        XCTAssertEqual(l?.skippedCount, 0)
        let again = await looked(s, fakeDch())
        XCTAssertEqual(Set(again?.rows.map(\.id) ?? []), Set(rows.map(\.id)), "the same ids in the next look")
        XCTAssertEqual(Set(rows.map(\.id)).count, rows.count)
    }

    func testConversationsOutsideDchAreTold() async throws {
        let s = try Repo(tempDir())
        for n in ["one", "used"] { try s.copy(n) }
        try s.put("repo/.build/workspace-state.json", "{}")
        let last = Int(Date().timeIntervalSince1970) + 15 * 86_400 - 60   // five days before the look's clock
        let l = await looked(s, fakeDch([s.path("used"): [By()]],
                                        talks: [s.path("one"): [last, 6, 5], s.path("used"): [last], s.path("repo"): [last, 5]]))
        let rows = try XCTUnwrap(l).rows
        func row(_ p: String) -> CleanupRow? { rows.first { $0.path == s.path(p) } }
        XCTAssertEqual(row("one")?.group, .kept)
        XCTAssertEqual(row("one")?.facts, ["3 conversations outside dch worked in it, the last one 5 days ago (Claude). Without this folder they cannot go on."])
        XCTAssertEqual(row("used")?.facts, ["The session “api” works in it.",
                                            "1 conversation outside dch worked in it, 5 days ago (Claude). Without this folder it cannot go on."])
        XCTAssertEqual(row("repo/.build")?.group, .unused)
        XCTAssertEqual(row("repo/.build")?.facts.dropFirst().first,
                       "2 conversations outside dch worked in the folder around it, the last one 5 days ago (Claude). They can go on without this build folder.")
    }

    func testWithoutAGoodDchAllIsKeptAndItIsSaidOnce() async throws {
        let s = try Repo(tempDir())
        try s.copy("one")
        try s.copy("two")
        for version in [nil, [1, 303, 0]] as [[Int]?] {
            let l = await looked(s, fakeDch(version: version))
            XCTAssertEqual(l?.rows.map(\.group), [.kept, .kept, .mainFolder])
            XCTAssertEqual(l?.notes, ["dch 1.303.1 or newer is needed to tell what is unused. Until then everything found is kept."])
            XCTAssertEqual(l?.rows.first?.facts, ["The sessions could not be asked: dch is missing or too old."])
        }
    }

    /// A small real look, its five answers forty times over: git would take most of a minute for 200 folders of their own.
    func testTwoHundredItems() async throws {
        let s = try Repo(tempDir(), files: (1..<4).map { "p\($0)/Package.swift" })
        for folder in ["", "p1/", "p2/", "p3/"] { try s.put("repo/" + folder + ".build/workspace-state.json", "{}") }
        let five = await s.proof(fakeDch()).look([s.path("repo")]).verdicts
        XCTAssertEqual(five.count, 5)
        let many = CleanupLooked(verdicts: (0..<40).flatMap { _ in five }, skipped: [:], stopped: false)
        let m = CleanupModel(sessions: { [] }, history: { [] }, find: { _, _ in many }, now: Repo.later)
        m.look()
        await wait("the answer") { self.list(m) != nil }
        let rows = try XCTUnwrap(list(m)).rows
        XCTAssertEqual(rows.map(\.group), Array(repeating: .unused, count: 160) + Array(repeating: .mainFolder, count: 40))
        XCTAssertEqual(Set(rows.map(\.id)).count, 200)
        XCTAssertEqual(Set(rows.map(\.path)).count, 5)
        m.look()
        await wait("the second answer") { self.list(m) != nil }
        XCTAssertTrue(list(m)?.rows == rows, "the same rows and ids again")
    }

    func testTheOrderAndTheSkippedFolders() {
        func row(_ path: String, _ group: CleanupRow.Group, _ bytes: Int64? = nil) -> CleanupRow {
            CleanupRow(id: path, path: path, kind: "", size: "", lastChange: "", group: group, facts: [], lost: nil, bytes: bytes)
        }
        let l = CleanupList(rows: [row("/k2", .kept, 900), row("/b", .unused, 5), row("/k1", .kept), row("/c", .unused, 70), row("/a", .unused, 5),
                                   row("/k1", .kept)],
                            skipped: Dictionary(uniqueKeysWithValues: (100..<300).map { ("/s/\($0)", .gone) }))
        XCTAssertEqual(l.rows.map(\.path), ["/c", "/a", "/b", "/k2", "/k1", "/k1"])
        XCTAssertEqual(Set(l.rows.map(\.id)).count, 6, "a path that is there twice has two ids")
        XCTAssertEqual(l.skipped.count, 20)
        XCTAssertEqual(l.skipped.first, "/s/100: The folder is no longer there.")
        XCTAssertEqual(l.skippedCount, 200)
        XCTAssertEqual(CleanupWords.capped((0..<25).map { "\($0)" } + ["0"]).last, "And 5 more.")
    }

    /// #3079: a copy that went away between the search and the measuring: tried and failed, which is told.
    func testWhatCouldNotBeMeasuredSaysSo() async throws {
        struct Takes: CleanupOpenFolders {
            let path: String
            func look(for folders: [String]) async -> CleanupOpened {
                try? FileManager.default.removeItem(atPath: path)
                return await NothingOpen().look(for: folders)
            }
        }
        let s = try Repo(tempDir())
        try s.copy("one")
        var proof = s.proof(fakeDch())
        proof.open = Takes(path: s.path("one"))
        let verdicts = await proof.look([s.path("repo")]).verdicts
        let row = try XCTUnwrap(verdicts.first { $0.item.path == s.path("one") }.map { CleanupRow($0, now: Repo.later()) })
        XCTAssertEqual([row.size, row.lastChange], ["size not known", "last change not known"])
        XCTAssertEqual(row.group, .kept)
        XCTAssertTrue(row.facts.contains("When it last changed is not known."), "\(row.facts)")
    }

    /// #3079: what could give back the most stands first; a size that is only "at least" counts with what is known of it.
    func testTheOrderOfTheKeptOnes() {
        func row(_ path: String, _ m: CleanupFinder.Measure?, _ group: CleanupRow.Group = .kept) -> CleanupRow {
            CleanupRow(id: path, path: path, kind: "Work copy", size: m.map { CleanupWords.size($0) } ?? "", lastChange: "", group: group,
                       facts: [], lost: nil, bytes: m?.bytes)
        }
        let rows = [row("/a-main", nil, .mainFolder), row("/a-open", nil), row("/b-none", .init(bytes: 0)), row("/c-same", .init(bytes: 5000)),
                    row("/b-same", .init(bytes: 5000)), row("/a-unknown", .init(bytes: 0, atLeast: true)), row("/z-least", .init(bytes: 9000, atLeast: true)),
                    row("/y-most", .init(bytes: .max)), row("/b-main", .init(bytes: .max), .mainFolder), row("/0-open", nil), row("/x", .init(bytes: 1), .unused)]
        let want = ["/x", "/y-most", "/z-least", "/b-same", "/c-same", "/a-unknown", "/b-none", "/0-open", "/a-open", "/a-main", "/b-main"]
        let list = CleanupList(rows: rows)
        XCTAssertEqual(list.rows.map(\.path), want)
        XCTAssertEqual(CleanupList(rows: rows.reversed()).rows.map(\.path), want, "however they came")
        XCTAssertEqual(list.with(list.rows, notes: []), list, "the same again after a removal")
        XCTAssertEqual(list.rows.first { $0.path == "/a-unknown" }?.size, "size not known", "tried and failed is an answer")
    }

    func testAMainFolderIsOneWhateverElseIsSaidOfIt() {
        let three: [CleanupVerdict.Reason] = [.found(.startFolder), .found(.mainCopy), .found(.locked(""))]
        XCTAssertEqual(CleanupRow.group(offered: false, three), .mainFolder)
        XCTAssertEqual(CleanupRow.group(offered: false, [.found(.mainCopy)]), .mainFolder)
        XCTAssertEqual(CleanupRow.group(offered: false, [.found(.startFolder)]), .kept)
        XCTAssertEqual(CleanupRow.group(offered: true, []), .unused)
    }

    // MARK: The words

    /// Every reason, each text from outside being `x`.
    private func reasons(_ x: String) throws -> [CleanupVerdict.Reason] {
        let n = try XCTUnwrap(CleanupNames([x]))
        let kept: [CleanupKept] = [
            .gitMissing, .notARepository, .gone, .unreadableName, .cannotTell(x), .homeOrAbove, .privateFolder(x), .cloud, .networkDisk,
            .removableDisk, .link, .mountPoint, .otherDisk, .diskInside(x), .mainCopy, .startFolder, .prosper, .locked(""), .locked(x),
            .notMutual, .noCommit, .commitsOnNoBranch, .commitsInLogOnly(1), .commitsInLogOnly(2), .ownRefs(n), .answersFor(x),
            .holdsRepository(x), .holdsItem(x), .submodules(n), .changed(n), .untracked(n), .ignored(n), .hidden(n), .marksMissing([x]),
            .notIgnored, .trackedInside, .insideBuildFolder, .tooManyManifests(300)] + (CleanupFinder.halfDone + [x]).map(CleanupKept.halfDone)
        let unclear: [CleanupUse.Unclear] = [.needsDch("1.303.1"), .notAsked, .stopped, .late, .failed, .unreadable, .missing, .twice,
                                             .incomplete, .future, .contradiction, .word(x), .nameForm, .dataPlace]
        let hows: [CleanupUse.How] = [.cwd, .shell, .process, .named, .listed]
        var findings: [CleanupUse.Finding] = []
        for how in hows { for live in [true, false] { for folder in ["/item", "/around"] { for agent in [nil, x] {
            findings.append(.init(folder: folder, name: x, id: "id-1", agent: agent, live: live, how: how, last: nil, blocks: true))
        } } } }
        var outside: [CleanupUse.Outside] = []
        for folder in ["/item", "/around"] { for n in [1, 2] { for agent in [CleanupUse.Outside.Agent.claude, .codex] {
            outside.append(.init(folder: folder, count: n, agent: agent, last: now - 5 * day))
        } } }
        let open: [CleanupOpen] = [.free, .used([], count: 1), .used([.init(pid: 7, program: x, how: "runs in it")], count: 1),
                                   .used([.init(pid: 7, program: "", how: "runs in it")], count: 5), .cannotTell(x)]
        let quiet: [CleanupQuiet] = [.since(now - 20 * day), .changed(now - 3 * day), .changed(now + 5), .cannotTell]
        var all = kept.map(CleanupVerdict.Reason.found)
        all += unclear.map(CleanupVerdict.Reason.sessions)
        all += findings.map(CleanupVerdict.Reason.session)
        all += outside.map(CleanupVerdict.Reason.outside)
        all += open.map(CleanupVerdict.Reason.open)
        all += quiet.map(CleanupVerdict.Reason.quiet)
        return all + [.notFound, .stopped]
    }

    func testEveryReasonHasItsOwnWords() throws {
        let all = try reasons("api").map { CleanupWords.reason($0, item: "/item", now: now) }
        XCTAssertEqual(all.count, 47 + 14 + 40 + 8 + 5 + 4 + 2)
        for (text, n) in Dictionary(all.map { ($0, 1) }, uniquingKeysWith: +) where n > 1 { XCTFail("\(n) reasons read: \(text)") }
        let words = all + [CleanupWords.unseen, CleanupWords.noHistory, CleanupWords.needsDch("1.303.1")]
        for text in words {
            XCTAssertTrue(text.hasSuffix("."), text)
            let way = text == CleanupWords.kept(.holdsItem("api"))   // #2985: this one says what to do, and names the place
            for no in ["safe", "worktree", "remove", "delete"] + (way ? [] : ["trash"]) { XCTAssertFalse(text.lowercased().contains(no), text) }
        }
        XCTAssertEqual(CleanupWords.kept(.holdsItem("/a/.build")), "A build folder is still inside it: /a/.build. When Prosper has moved that to the Trash, look again: as a rule that move does not count as a change.")
    }

    func testNoTextHoldsAnUnseenCharacter() throws {
        let bad = "a\u{202E}\u{07}\n\u{200B}\u{2028}b"
        let n = try XCTUnwrap(CleanupNames([bad, bad, bad, bad]))
        let all = try reasons(bad).map { CleanupWords.reason($0, item: "/item", now: now) }
            + [CleanupWords.path("/" + bad), CleanupWords.skipped("/" + bad, .changed(n)), CleanupWords.needsDch(bad),
               CleanupWords.lost(.workCopy(branch: bad, commit: nil, unsent: 1)), CleanupWords.lost(.workCopy(branch: nil, commit: bad, unsent: 1))]
        for text in all { XCTAssertFalse(text.unicodeScalars.contains(where: OutsideText.isUnseen), text.debugDescription) }
        XCTAssertEqual(CleanupWords.kept(.changed(n)), "It has changes that are not committed: “ab”, “ab”, “ab” and 1 more.")
    }

    func testSessionsAndPrograms() {
        func say(_ how: CleanupUse.How, live: Bool = true, agent: String? = nil, name: String = "api", days: Double? = nil) -> String {
            CleanupWords.finding(.init(folder: "/a", name: name, id: nil, agent: agent, live: live, how: how, last: days.map { now - $0 * day },
                                       blocks: true), item: "/a", now: now)
        }
        XCTAssertEqual(say(.cwd, live: false), "The ended session “api” needs this folder to come back.")
        XCTAssertEqual(say(.cwd, agent: "x1"), "The helper “x1” of the session “api” works in it.")
        XCTAssertEqual(say(.shell, name: "\u{202E}"), "A command that the session without a name left running works in it.")
        XCTAssertEqual(say(.named, days: 3), "The session “api” used or named it, 3 days ago.")
        XCTAssertEqual(say(.named), "The session “api” used or named it, nobody knows when.")
        let users = [("node", 1), ("node", 2), ("zsh", 3)].map { CleanupOpen.User(pid: $1, program: $0, how: "runs in it") }
        XCTAssertEqual(CleanupWords.open(.used(users, count: 5)), "A running program uses it: “node” runs in it, “zsh” runs in it and 2 more.")
        XCTAssertEqual(CleanupWords.open(.used(users, count: 3)), "A running program uses it: “node” runs in it, “zsh” runs in it.")
    }

    func testTheWordsForConversationsOutsideDch() {
        func say(_ n: Int, _ agent: CleanupUse.Outside.Agent, _ days: Double, in folder: String = "/a") -> String {
            CleanupWords.outside(.init(folder: folder, count: n, agent: agent, last: now - days * day), item: "/a", now: now)
        }
        XCTAssertEqual(say(1, .codex, 1), "1 conversation outside dch worked in it, 1 day ago (Codex). Without this folder it cannot go on.")
        XCTAssertEqual(say(57, .claude, 400), "57 conversations outside dch worked in it, the last one 400 days ago (Claude). Without this folder they cannot go on.")
        XCTAssertEqual(say(1, .claude, 0, in: "/"), "1 conversation outside dch worked in the folder around it, less than a day ago (Claude). It can go on without this build folder.")
        XCTAssertEqual(say(2, .codex, 5, in: "/"), "2 conversations outside dch worked in the folder around it, the last one 5 days ago (Codex). They can go on without this build folder.")
    }

    func testWhatWouldBeLost() {
        func say(_ branch: String?, _ unsent: Int?) -> String {
            CleanupWords.lost(.workCopy(branch: branch, commit: "0123456789abcdef", unsent: unsent))
        }
        XCTAssertEqual(say("fix-login", 2), "Nothing that is not in git. Branch fix-login stays, with 2 commits not on any server.")
        XCTAssertEqual(say("a", 0), "Nothing that is not in git. Branch a stays, and all its commits are on a server, as far as this Mac knows.")
        for unsent in [nil, -1] {
            XCTAssertEqual(say("a", unsent), "Nothing that is not in git. Branch a stays. Git did not say how many of its commits are not on any server.")
        }
        XCTAssertEqual(say(nil, 1), "Nothing that is not in git. It is on no branch of its own. Its commit 01234567 stays on another branch or tag,"
            + " with 1 commit not on any server.")
    }

    func testSizesAndDatesAtTheirBorders() {
        for (bytes, about, least) in [
            (0, "less than 1 KB", "size not known"), (999, "less than 1 KB", "size not known"), (1000, "about 1 KB", "at least 1 KB"),
            (1500, "about 2 KB", "at least 1 KB"), (999_499, "about 999 KB", "at least 999 KB"), (999_500, "about 1 MB", "at least 999 KB"),
            (999_500_000, "about 1 GB", "at least 999 MB"), (1_249_999_999, "about 1.2 GB", "at least 1.2 GB"),
            (1_250_000_000, "about 1.3 GB", "at least 1.2 GB"), (999_950_000_000, "about 1 TB", "at least 999.9 GB"),
            (Int64.max, "about 9223372 TB", "at least 9223372 TB")] as [(Int64, String, String)] {
            XCTAssertEqual(CleanupWords.size(.init(bytes: bytes)), about)
            XCTAssertEqual(CleanupWords.size(.init(bytes: bytes, atLeast: true)), least)
        }
        XCTAssertEqual(CleanupWords.size(nil), "size not measured")
        for (back, text) in [(-1, "at a time that lies ahead"), (0, "less than a day ago"), (day - 1, "less than a day ago"), (day, "1 day ago"),
                             (2 * day - 1, "1 day ago"), (2 * day, "2 days ago"), (1e30, "1000000 days ago")] {
            XCTAssertEqual(CleanupWords.ago(now.addingTimeInterval(-back), now), text)
        }
        XCTAssertEqual(CleanupWords.lastChange(nil, now), "last change not known")
        XCTAssertEqual(CleanupWords.quiet(.changed(now - 14 * day), now), "Something in it changed 14 days ago. It has to be quiet for more than 14 days.")
    }
}
