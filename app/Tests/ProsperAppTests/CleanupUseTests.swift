import Darwin
import Foundation
@testable import ProsperApp
import ProsperDCH
import XCTest

/// #2908. No row runs a real dch or reads a session: dch is a function or a script of the row's own. Repositories are made
/// in the row's folder by the real git with none of the person's settings. The rows of "foreign signer" do not exist:
/// this piece loads no code.
private struct Repo {
    let root: String
    let tool: String
    static let quiet = ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]

    init(_ dir: URL) throws {
        root = try XCTUnwrap(CleanupFinder.realPath(dir.path))
        tool = try CleanupGit.find() ?? { throw XCTSkip("no developer tools here") }()
        try FileManager.default.createDirectory(atPath: root + "/home", withIntermediateDirectories: true)
        try put("repo/.gitignore", ".build/\n")
        try put("repo/file")
        try put("repo/Package.swift")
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

    func copy(_ name: String) throws { try git(["worktree", "add", "-q", "-b", name, path(name)], in: "repo") }

    /// Twenty days on: what the row just made has been quiet for long enough.
    func proof(_ dch: CleanupDch, open: any CleanupOpenFolders = Opened(), days: Double = 20) -> CleanupProof {
        let ahead = days * 86_400
        return CleanupProof(finder: CleanupFinder(git: CleanupGit(tool: tool, extra: Self.quiet), home: path("home"), own: [],
                                                  disk: CleanupDisk(place: { _ in nil }, mounts: { [] })),
                            dch: dch, open: open, now: { Date().addingTimeInterval(ahead) })
    }

    /// A script under /bin/sh that stands in for dch. `$PIDS` is where it says its pid.
    func script(_ text: String) throws -> String {
        let name = "bin/dch-\(UUID().uuidString.prefix(8))"
        try put(name, "#!/bin/sh\nPIDS='\(path("pids"))'\n\(text)\n")
        XCTAssertEqual(chmod(path(name), 0o755), 0)
        return path(name)
    }

    var pids: [pid_t] {
        ((try? String(contentsOfFile: path("pids"), encoding: .utf8)) ?? "").split(separator: "\n").compactMap { pid_t($0) }
    }
}

private struct Opened: CleanupOpenFolders {
    var answers: [String: CleanupOpen] = [:]
    var other: CleanupOpen? = .free
    var passedOver = 0
    func look(for folders: [String]) async -> CleanupOpened {
        CleanupOpened(answers: Dictionary(uniqueKeysWithValues: Set(folders).compactMap { f in (answers[f] ?? other).map { (f, $0) } }),
                      passedOver: passedOver)
    }
}

/// What the fake dch was asked, and what it answers; a row can change it between two questions.
private final class Fake: @unchecked Sendable {
    typealias By = [String: Any]
    private let lock = NSLock()
    private var by: [String: [By]] = [:]
    private var calls: [(args: [String], dir: String)] = []
    private var running = 0, together = 0

    func say(_ folder: String, _ rows: [By]) { lock.withLock { by[folder] = rows } }
    var asked: [(args: [String], dir: String)] { lock.withLock { calls } }
    var mostTogether: Int { lock.withLock { together } }

    static func json(_ folders: [String], _ by: [String: [By]] = [:]) -> Data {
        let rows: [By] = folders.map { f in
            let own = by[f] ?? [], users = own.filter { $0["how"] as? String != "listed" }
            let use = users.contains { $0["session"] as? String == "live" } ? "live" : !users.isEmpty ? "revivable" : own.isEmpty ? "none_seen" : "listed"
            return ["path": f, "use": use, "by": own, "complete": true]
        }
        return try! JSONSerialization.data(withJSONObject: rows)
    }

    func dch(sockets: [String] = ["/sockets"], version: [Int] = [1, 301, 0],
             _ instead: (@Sendable ([String]) async -> CleanupDch.Ran)? = nil) -> CleanupDch {
        CleanupDch(binary: { DchCommand.Binary(path: "/nowhere/dch", version: version) }, sockets: { sockets }, run: { _, args, env, _ in
            self.lock.withLock {
                self.calls.append((args, env["DCH_SOCKET_DIR"] ?? ""))
                self.running += 1
                self.together = max(self.together, self.running)
            }
            defer { self.lock.withLock { self.running -= 1 } }
            let folders = Array(args.dropFirst(4))
            if let instead { return await instead(folders) }
            await Task.yield()
            return .ended(0, Self.json(folders, self.lock.withLock { self.by }))
        })
    }
}

private func row(_ session: String, _ how: String, _ last: Int? = nil) -> [String: Any] {
    var r: [String: Any] = ["name": "api", "id": "id-1", "session": session, "how": how]
    if let last { r["last"] = last }
    return r
}

private func gone(_ pids: [pid_t]) async -> Bool {
    for _ in 0..<150 {
        if pids.allSatisfy({ kill($0, 0) != 0 }) { return true }   // signal 0: a question, nothing is sent
        try? await Task.sleep(for: .milliseconds(20))
    }
    return false
}

final class CleanupUseTests: XCTestCase {
    private let day = 86_400
    private let now = Date(timeIntervalSince1970: 2_000_000_000)
    private var today: Int { 2_000_000_000 }

    private func read(_ by: [[String: Any]]) -> CleanupUse.Answer? { CleanupUse.read(Fake.json(["/a"], ["/a": by]), for: ["/a"], now: now)["/a"] }

    // MARK: One finding per row

    func testWhatCountsAsInUse() throws {
        for (session, how, last, blocks) in [
            ("live", "cwd", nil, true), ("live", "shell", nil, true), ("live", "process", nil, true),
            ("live", "named", nil, true), ("live", "named", today - day, true), ("live", "named", today - 15 * day, false),
            ("live", "listed", today, false), ("live", "listed", nil, false),
            ("revivable", "cwd", nil, true), ("revivable", "named", today, false), ("revivable", "named", nil, false),
            ("revivable", "listed", today, false),
        ] as [(String, String, Int?, Bool)] {
            let a = try XCTUnwrap(read([row(session, how, last)]))
            XCTAssertEqual(a.blocks, blocks, "\(session) \(how) \(last ?? -1)")
            XCTAssertEqual(a.unclear, [], "\(session) \(how)")
            XCTAssertEqual(a.findings, [CleanupUse.Finding(folder: "/a", name: "api", id: "id-1", agent: nil, live: session == "live",
                                                           how: try XCTUnwrap(CleanupUse.How(rawValue: how)),
                                                           last: last.map { Date(timeIntervalSince1970: Double($0)) }, blocks: blocks)], "told with name and date")
        }
        let none = try XCTUnwrap(read([]))
        XCTAssertFalse(none.blocks)
        let two = try XCTUnwrap(read([row("live", "listed", today), row("revivable", "cwd")]))
        XCTAssertEqual(two.findings.map(\.blocks), [false, true], "each row by itself")
    }

    func testFourteenDaysToTheSecond() throws {
        XCTAssertEqual(read([row("live", "named", today - 14 * day)])?.blocks, true)
        XCTAssertEqual(read([row("live", "named", today - 14 * day - 1)])?.blocks, false)
        func quiet(_ back: Int, atLeast: Bool = false) -> CleanupQuiet {
            CleanupQuiet.of(CleanupFinder.Measure(lastChange: Date(timeIntervalSince1970: Double(today - back)), atLeast: atLeast), now: now)
        }
        XCTAssertFalse(quiet(14 * day).isQuiet)
        XCTAssertTrue(quiet(14 * day + 1).isQuiet)
        XCTAssertFalse(quiet(-day).isQuiet, "changed in the future")
        XCTAssertEqual(quiet(90 * day, atLeast: true), .cannotTell)
        XCTAssertEqual(CleanupQuiet.of(nil, now: now), .cannotTell)
        XCTAssertEqual(CleanupQuiet.of(CleanupFinder.Measure(), now: now), .cannotTell)
    }

    func testAnAnswerThatIsNotUnderstoodBlocks() {
        func why(_ text: String) -> [CleanupUse.Unclear]? { CleanupUse.read(Data(text.utf8), for: ["/a"], now: now)["/a"]?.unclear }
        func one(_ use: String, _ by: String = "", complete: String = "true") -> String {
            #"{"path":"/a","use":"\#(use)","by":[\#(by)],"complete":\#(complete)}"#
        }
        func by(_ session: String, _ how: String, _ more: String = "") -> String { #"{"name":"api","session":"\#(session)","how":"\#(how)"\#(more)}"# }
        XCTAssertEqual(why("[\(one("none_seen"))]"), [])
        XCTAssertEqual(why("[\(one("unknown", complete: "false"))]"), [.incomplete])
        XCTAssertEqual(why("[\(one("unknown"))]"), [.incomplete])
        XCTAssertEqual(why("[\(one("listed", by("live", "listed"), complete: "false"))]"), [.incomplete])
        XCTAssertEqual(why("[\(one("perhaps"))]"), [.word("perhaps")])
        XCTAssertEqual(why("[\(one("live", by("live", "mentioned", ",\"last\":5")))]"), [.word("mentioned")], "the word of dch 1.300")
        XCTAssertEqual(why("[\(one("live", by("asleep", "cwd")))]"), [.word("asleep"), .contradiction])
        XCTAssertEqual(why("[\(one("listed", by("live", "listed", ",\"last\":2000000001")))]"), [.future])
        XCTAssertEqual(why("[\(one("listed", by("live", "listed", ",\"last\":2000000000")))]"), [])
        for (use, rows) in [("live", ""), ("live", by("revivable", "cwd")), ("revivable", by("live", "named", ",\"last\":5")), ("revivable", ""),
                            ("listed", ""), ("listed", by("revivable", "named")), ("none_seen", by("live", "listed"))] {
            XCTAssertEqual(why("[\(one(use, rows))]"), [.contradiction], use + rows)
        }
        XCTAssertEqual(why("[]"), [.missing])
        XCTAssertEqual(why("[\(one("none_seen").replacingOccurrences(of: "/a", with: "/a/b"))]"), [.missing])
        XCTAssertEqual(why("[\(one("none_seen")),\(one("none_seen"))]"), [.twice])
        for bad in ["", "dch: usage", "{}", "[1]", "[\(one("none_seen"))", one("none_seen"), "[\(one("none_seen", complete: "1"))]",
                    #"[{"path":"/a","use":"none_seen","complete":true}]"#, "[\(one("live", by("live", "named", ",\"last\":\"5\"")))]",
                    "[\(one("live", by("live", "named", ",\"last\":1e40")))]"] {
            XCTAssertEqual(why(bad), [.unreadable], bad)
        }
    }

    // MARK: The question

    func testAnOldOrMissingDchCannotTell() async {
        let fake = Fake(), now = self.now
        for version in [[1, 300, 9], [0, 999, 0]] {
            let a = await fake.dch(version: version).ask(["/a", "/b"]) { now }
            XCTAssertEqual(a["/a"], .no(.needsDch("1.301.0")))
            XCTAssertEqual(a["/b"]?.blocks, true)
        }
        var none = fake.dch()
        none.binary = { nil }
        let a = await none.ask(["/a"]) { now }
        XCTAssertEqual(a["/a"], .no(.needsDch("1.301.0")))
        XCTAssertEqual(fake.asked.count, 0)
        XCTAssertTrue(CleanupUse.Unclear.needsDch("1.301.0").words.contains("1.301.0"))
        XCTAssertNil(CleanupDch().binary(), "no test reaches the real one")
    }

    func testSixtyFiveFoldersAreTwoCallsPerSocketFolder() async {
        let fake = Fake(), now = self.now, all = (0..<65).map { "/f/\($0)" }
        fake.say("/f/64", [row("live", "cwd")])
        let a = await fake.dch(sockets: ["/s1", "/s2"]).ask(all + ["/f/0"]) { now }
        XCTAssertEqual(a.count, 65)
        XCTAssertEqual(a.values.filter(\.blocks).count, 1)
        XCTAssertEqual(a["/f/64"]?.findings.count, 2, "both socket folders count")
        XCTAssertEqual(fake.asked.map(\.dir), ["/s1", "/s1", "/s2", "/s2"])
        XCTAssertEqual(fake.asked.map { $0.args.count - 4 }, [64, 1, 64, 1])
        XCTAssertEqual(fake.asked.first.map { Array($0.args.prefix(5)) }, ["--path-use", "--json", "--timeout", "60000", "/f/0"])
        XCTAssertEqual(fake.mostTogether, 1)
        let nowhere = await fake.dch(sockets: []).ask(["/a"]) { now }
        XCTAssertEqual(nowhere["/a"], .no(.notAsked))
    }

    func testFoldersThatCannotBeAskedAbout() async {
        let fake = Fake(), now = self.now
        let a = await fake.dch().ask(["/caf\u{E9}", "/", "a", "/ok"]) { now }
        XCTAssertEqual(a["/caf\u{E9}"], .no(.nameForm))
        XCTAssertEqual(a["/"]?.blocks, true)
        XCTAssertEqual(a["a"]?.blocks, true)
        XCTAssertEqual(a["/ok"]?.blocks, false)
        XCTAssertEqual(fake.asked.map { Array($0.args.dropFirst(4)) }, [["/ok"]])
    }

    /// Not asked under the shorter name either: which one a session used is not known.
    func testAFolderBelowTheDataVolumeIsNotAskedAboutAndNotOffered() async throws {
        let fake = Fake(), now = self.now, data = "/System/Volumes/Data"
        let a = await fake.dch().ask([data + "/Users/example/w", "/system/volumes/data/w", data, data + "base/w"]) { now }
        for f in [data + "/Users/example/w", "/system/volumes/data/w", data] { XCTAssertEqual(a[f], .no(.dataPlace), f) }
        XCTAssertEqual(a[data + "base/w"]?.blocks, false)
        XCTAssertEqual(fake.asked.map { Array($0.args.dropFirst(4)) }, [[data + "base/w"]])

        // git itself answers with the short name; here one that does not.
        let s = try Repo(tempDir()), long = data + s.path("repo")
        try s.put("repo/.build/workspace-state.json", "{}")
        guard CleanupFinder.realPath(long) == long else { throw XCTSkip("no second name here") }
        let tool = try s.script("case \"$*\" in *--show-toplevel) printf \(data); esac; exec \(s.tool) \"$@\""), silent = Fake()
        var proof = s.proof(silent.dch())
        proof.finder.git = CleanupGit(tool: tool, extra: Repo.quiet)
        let all = await proof.look([s.path("repo")]).verdicts
        let v = try XCTUnwrap(all.first { $0.item.path == long + "/.build" })
        XCTAssertEqual(v.why, [.sessions(.dataPlace)])
        XCTAssertFalse(v.offered)
        XCTAssertEqual(silent.asked.count, 0)
    }

    func testAFailureIsForItsOwnFoldersAndALateDchIsNotAskedAgain() async {
        let now = self.now, all = (0..<130).map { "/f/\($0)" }
        let failing = Fake()
        let a = await failing.dch { $0.contains("/f/64") ? .ended(2, Fake.json($0)) : .ended(0, Fake.json($0)) }.ask(all) { now }
        XCTAssertEqual(a["/f/64"], .no(.failed))
        XCTAssertEqual(a.values.filter(\.blocks).count, 64)
        let slow = Fake()
        let b = await slow.dch { $0.contains("/f/64") ? .late : .ended(0, Fake.json($0)) }.ask(all) { now }
        XCTAssertEqual(b["/f/0"]?.blocks, false)
        XCTAssertEqual(b["/f/64"], .no(.late))
        XCTAssertEqual(b["/f/129"], .no(.late))
        XCTAssertEqual(slow.asked.count, 2)
    }

    /// The clock is read when the answer is here, so what was said during the question is not "in the future".
    func testTheClockIsReadAfterTheAnswer() async {
        final class Clock: @unchecked Sendable {
            private let lock = NSLock()
            private var t = 1000
            func set(_ n: Int) { lock.withLock { t = n } }
            var date: Date { Date(timeIntervalSince1970: Double(lock.withLock { t })) }
        }
        let clock = Clock()
        let a = await Fake().dch { clock.set(2000); return .ended(0, Fake.json($0, ["/a": [row("live", "listed", 1500)]])) }.ask(["/a"]) { clock.date }
        XCTAssertEqual(a["/a"]?.unclear, [])
    }

    func testCancelledDuringTheQuestion() async {
        let now = self.now, fake = Fake(), all = (0..<65).map { "/f/\($0)" }
        let a = await Task {
            await fake.dch { folders in
                withUnsafeCurrentTask { $0?.cancel() }
                return .ended(0, Fake.json(folders))   // an answer all the same: nobody wants it any more
            }.ask(all) { now }
        }.value
        XCTAssertEqual(a.count, 65)
        XCTAssertTrue(a.values.allSatisfy { $0 == .no(.stopped) })
        XCTAssertEqual(fake.asked.count, 1)
    }

    /// The runner itself, with scripts: an answer, a failure, too slow (its answer comes after), stopped before and during.
    func testTheRunner() async throws {
        let s = try Repo(tempDir())
        let env = ["PATH": "/usr/bin:/bin"], start = CleanupDch.start
        let said = await start(try s.script("printf '%s ' \"$@\""), ["--path-use", "/a b"], env, 60)
        XCTAssertEqual(said, .ended(0, Data("--path-use /a b ".utf8)))
        let failed = await start(try s.script("echo '[]'; exit 2"), [], env, 60)
        XCTAssertEqual(failed, .ended(2, Data("[]\n".utf8)))
        let missing = await start(s.path("none"), [], env, 60)
        XCTAssertEqual(missing, .ended(-1, Data()))

        let long = try s.script("trap '' TERM; echo $$ >> \"$PIDS\"; exec sleep 60")
        let late = await start(long, [], env, 5)
        XCTAssertEqual(late, .late)
        let lateGone = await gone(s.pids)
        XCTAssertTrue(lateGone)
        let before = s.pids.count
        let never = await Task { () -> CleanupDch.Ran in
            withUnsafeCurrentTask { $0?.cancel() }
            return await start(long, [], env, 60)
        }.value
        XCTAssertEqual(never, .stopped)
        XCTAssertEqual(s.pids.count, before, "cancelled first, so it was never started")
        let during = Task.detached { await start(long, [], env, 60) }
        for _ in 0..<500 where s.pids.count == before { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(s.pids.count, before + 1)
        during.cancel()
        let stopped = await during.value
        XCTAssertEqual(stopped, .stopped)
        let allGone = await gone(s.pids)
        XCTAssertTrue(allGone)
    }

    // MARK: The verdict

    private func verdict(_ proof: CleanupProof, _ s: Repo, _ path: String) async -> CleanupVerdict? {
        await proof.look([s.path("repo")]).verdicts.first { $0.item.path == s.path(path) }
    }

    func testEachSourceAloneBlocks() async throws {
        let s = try Repo(tempDir())
        try s.copy("one")
        try s.copy("dirty")
        try s.put("dirty/new")
        let path = s.path("one"), fake = Fake()
        func why(_ p: CleanupProof) async -> [CleanupVerdict.Reason]? {
            let v = await verdict(p, s, "one")
            XCTAssertEqual(v?.offered, v?.why.isEmpty, "the two say the same")
            return v?.why
        }
        let free = await verdict(s.proof(fake.dch()), s, "one")
        XCTAssertEqual(free?.offered, true)
        XCTAssertEqual(free?.why, [])
        XCTAssertEqual(free?.lost, .workCopy(branch: "one", commit: free?.item.commit, unsent: 1), "no server has it")
        XCTAssertEqual(fake.asked.count, 1)
        XCTAssertEqual(fake.asked.last.map { Array($0.args.dropFirst(4)) }, [path], "what is kept anyway is not asked about")
        let dirty = await verdict(s.proof(fake.dch()), s, "dirty")
        XCTAssertEqual(dirty?.offered, false)
        XCTAssertEqual(dirty?.why.count, 1)

        for answer in [CleanupOpen.used([.init(pid: 1, program: "cat", how: "file")], count: 1), .used([], count: 0), .cannotTell("late")] {
            let open = await why(s.proof(fake.dch(), open: Opened(answers: [path: answer])))
            XCTAssertEqual(open, [.open(answer)])
        }
        let silent = await why(s.proof(fake.dch(), open: Opened(other: nil)))
        XCTAssertEqual(silent, [.open(.cannotTell("no answer about open files"))])
        let fresh = await verdict(s.proof(fake.dch(), days: 13), s, "one")
        XCTAssertEqual(fresh?.offered, false)
        XCTAssertEqual(fresh?.why.count, 1)
        if case .changed = fresh?.quiet {} else { XCTFail("changed 13 days ago") }
        for ran in [CleanupDch.Ran.late, .stopped, .ended(1, Data()), .ended(0, Data())] {
            let failed = await why(s.proof(fake.dch { _ in ran }))
            XCTAssertEqual(failed?.count, 1, "\(ran)")
        }
        fake.say(path, [row("revivable", "named", 5), row("live", "cwd")])
        let used = await verdict(s.proof(fake.dch()), s, "one")
        XCTAssertEqual(used?.why, (used?.use.findings.last).map { [.session($0)] })
        XCTAssertEqual(used?.use.findings.count, 2, "the other one is told")
    }

    func testABuildFolderIsAskedAboutWithItsRepository() async throws {
        let s = try Repo(tempDir())
        try s.put("repo/.build/workspace-state.json", "{}")
        let fake = Fake(), path = s.path("repo/.build")
        let free = await verdict(s.proof(fake.dch()), s, "repo/.build")
        XCTAssertEqual(free?.offered, true)
        XCTAssertEqual(free?.lost, .built(.swiftPM))
        XCTAssertEqual(fake.asked.last.map { Set($0.args.dropFirst(4)) }, [path, s.path("repo")])
        fake.say(s.path("repo"), [row("live", "cwd")])
        let used = await verdict(s.proof(fake.dch()), s, "repo/.build")
        XCTAssertEqual(used?.offered, false)
        XCTAssertEqual(used?.use.findings.map(\.folder), [s.path("repo")], "it says which folder")
    }

    /// #2960: an ended session needs its folder to come back, not what was built there.
    func testAnEndedSessionAroundABuildFolderIsToldAndDoesNotBlock() async throws {
        let s = try Repo(tempDir())
        try s.put("repo/.build/workspace-state.json", "{}")
        try s.copy("one")
        let repo = s.path("repo"), build = s.path("repo/.build"), copy = s.path("one")
        func look(_ rows: [String: [[String: Any]]], _ item: String) async -> CleanupVerdict? {
            let fake = Fake()
            for (folder, by) in rows { fake.say(folder, by) }
            let v = await verdict(s.proof(fake.dch()), s, item)
            XCTAssertEqual(v?.offered, v?.why.isEmpty, "the two say the same")
            return v
        }
        let ended = await look([repo: [row("revivable", "cwd")]], "repo/.build")
        XCTAssertEqual(ended?.offered, true)
        XCTAssertEqual(ended?.use.findings.map(\.folder), [repo], "told")
        XCTAssertEqual(ended?.use.findings.map(\.live), [false])

        // Its folder is the build folder: dch says so for both.
        let inside = await look([repo: [row("revivable", "cwd")], build: [row("revivable", "cwd")]], "repo/.build")
        XCTAssertEqual(inside?.offered, false)
        XCTAssertEqual(inside?.why.count, 1)
        for by in [[row("live", "cwd")], [row("revivable", "cwd"), row("live", "cwd")], [row("revivable", "shell")], [row("revivable", "process")],
                   [row("revivable", "cwd", 4_000_000_000)], [row("revivable", "elsewhere")]] {
            let blocked = await look([repo: by], "repo/.build")
            XCTAssertEqual(blocked?.offered, false, "\(by)")
        }
        let workCopy = await look([copy: [row("revivable", "cwd")]], "one")
        XCTAssertEqual(workCopy?.offered, false, "a work copy is the folder it needs")
    }

    /// The whole proof with the real look at programs, over a list of the row's own: /bin/sleep in the work copy.
    func testAProgramInAWorkCopyKeepsItUntilItEnds() async throws {
        let s = try Repo(tempDir())
        try s.copy("one")
        func sleeper(_ folder: String) throws -> Sleeper {
            let p = try Sleeper(in: folder)
            addTeardownBlock { p.end() }
            return p
        }
        let there = try sleeper(s.path("one")), elsewhere = try sleeper("/").processIdentifier, pid = there.processIdentifier
        func proof(_ pids: [pid_t]) -> CleanupProof {
            var calls = ProcessFolders.Calls.live
            calls.pids = { b in
                guard b.baseAddress != nil else { return (Int32(4 * pids.count), 0) }
                let n = min(pids.count, b.count / 4)
                for i in 0..<n { b.storeBytes(of: pids[i], toByteOffset: 4 * i, as: pid_t.self) }
                return (Int32(4 * n), 0)
            }
            return s.proof(Fake().dch(), open: CleanupPrograms(calls: calls))
        }
        let kept = await verdict(proof([pid, elsewhere]), s, "one")
        XCTAssertEqual(kept?.offered, false)
        XCTAssertEqual(kept?.why, [.open(.used([.init(pid: pid, program: "sleep", how: "runs in it")], count: 1))])
        there.end()
        let looked = await verdict(proof([elsewhere]), s, "one")
        let free = try XCTUnwrap(looked)
        XCTAssertEqual(free.why, [])
        XCTAssertTrue(free.offered)

        let back = try sleeper(s.path("one")).processIdentifier
        let again = await proof([back, elsewhere]).again(free, starts: [s.path("repo")])
        XCTAssertEqual(again, .kept([.open(.used([.init(pid: back, program: "sleep", how: "runs in it")], count: 1))]))
    }

    // MARK: Again

    func testAgainForOneItem() async throws {
        let s = try Repo(tempDir())
        for n in ["same", "file", "commit", "lock", "swap", "back", "listed", "gone", "two"] { try s.copy(n) }
        let fake = Fake(), proof = s.proof(fake.dch()), starts = [s.path("repo")]
        let looked = await proof.look(starts).verdicts
        func shown(_ n: String) throws -> CleanupVerdict { try XCTUnwrap(looked.first { $0.item.path == s.path(n) }) }
        XCTAssertEqual(looked.filter(\.offered).count, 9)
        let before = fake.asked.count

        let same = await proof.again(try shown("same"), starts: starts)
        XCTAssertEqual(same, .offered(try shown("same")))
        XCTAssertEqual(fake.asked.count, before + 1)
        XCTAssertEqual(fake.asked.last.map { Array($0.args.dropFirst(4)) }, [s.path("same")], "for that item only")

        try s.put("file/new")
        let file = await proof.again(try shown("file"), starts: starts)
        XCTAssertEqual(file, .kept([.found(.untracked(try XCTUnwrap(CleanupNames(["new"]))))]))

        try s.put("commit/more")
        try s.git(["add", "."], in: "commit")
        try s.git(["commit", "-qm", "two"], in: "commit")
        guard case .changed(let what, let v) = await proof.again(try shown("commit"), starts: starts) else { return XCTFail("a new commit is a change") }
        XCTAssertTrue(what.contains(.commit) && what.contains(.lost), "\(what)")
        XCTAssertEqual(v.lost, .workCopy(branch: "commit", commit: v.item.commit, unsent: 2))

        try s.git(["worktree", "lock", s.path("lock")], in: "repo")
        let lock = await proof.again(try shown("lock"), starts: starts)
        XCTAssertEqual(lock, .kept([.found(.locked(""))]))

        try FileManager.default.moveItem(atPath: s.path("swap"), toPath: s.path("away"))
        try FileManager.default.copyItem(atPath: s.path("away"), toPath: s.path("swap"))
        guard case .changed(let other, _) = await proof.again(try shown("swap"), starts: starts) else { return XCTFail("another folder stands there") }
        XCTAssertTrue(other.contains(.folder), "\(other)")

        fake.say(s.path("back"), [row("live", "process")])
        guard case .kept(let back) = await proof.again(try shown("back"), starts: starts) else { return XCTFail("a session came back") }
        XCTAssertEqual(back.count, 1)
        let started = await proof.again(try shown("two"), starts: starts + [s.path("two")])
        XCTAssertEqual(started, .kept([.found(.startFolder)]))

        fake.say(s.path("listed"), [row("revivable", "listed", 5)])
        guard case .changed(let listed, _) = await proof.again(try shown("listed"), starts: starts) else { return XCTFail("a new fact") }
        XCTAssertEqual(listed, [.sessions])

        let nowhere = await proof.again(try shown("gone"), starts: [])
        XCTAssertEqual(nowhere, .kept([.notFound]))
        let early = await s.proof(fake.dch(), days: 1).look(starts).verdicts.first { $0.item.path == s.path("same") }
        guard case .changed(let answer, _) = await proof.again(try XCTUnwrap(early), starts: starts) else { return XCTFail("it was not offered then") }
        XCTAssertTrue(answer.contains(.answer))

        let old = try shown("same")
        let stopped = await Task { () -> CleanupAgain in
            withUnsafeCurrentTask { $0?.cancel() }
            return await proof.again(old, starts: starts)
        }.value
        XCTAssertEqual(stopped, .kept([.stopped]))
    }

    /// #2960: a tool that prints the same list again changes a date and nothing else.
    func testAnotherDateOfAListedSessionIsNoChange() async throws {
        let s = try Repo(tempDir())
        try s.copy("one")
        let fake = Fake(), path = s.path("one"), starts = [s.path("repo")]
        func named(_ name: String, _ r: [String: Any]) -> [String: Any] { r.merging(["name": name]) { $1 } }
        let shownRows = [row("live", "listed", 5), row("revivable", "named", 5)]
        fake.say(path, shownRows)
        let looked = await verdict(s.proof(fake.dch()), s, "one")
        let shown = try XCTUnwrap(looked)
        XCTAssertTrue(shown.offered)
        func changes(_ rows: [[String: Any]]) async -> [CleanupVerdict.Change]? {
            fake.say(path, rows)
            switch await s.proof(fake.dch(), open: Opened(passedOver: 7)).again(shown, starts: starts) {
            case .offered(let v):
                XCTAssertEqual(v.passedOver, 7, "told, and no change")
                return []
            case .changed(let what, _): return what
            case .kept: return nil
            }
        }
        for date in [6, nil] {
            let later = await changes([row("live", "listed", date), row("revivable", "named", 5)])
            XCTAssertEqual(later, [])
        }
        for (rows, what) in [
            (shownRows + [named("api-qa", row("live", "listed", 5))], "a second session"),
            (shownRows + [row("live", "listed", 6)], "a second one that reads the same"),
            ([row("revivable", "named", 5)], "one is missing"),
            ([row("revivable", "listed", 5), row("revivable", "named", 5)], "it ended"),
            ([row("live", "listed", 5), row("revivable", "named", 6)], "the date of another kind"),
        ] as [([[String: Any]], String)] {
            let other = await changes(rows)
            XCTAssertEqual(other, [.sessions], what)
        }
    }

    /// The caller goes away while dch is asked: dch is ended, and nothing waits for it.
    func testADroppedOwnerEndsTheQuestion() async throws {
        let s = try Repo(tempDir())
        try s.copy("one")
        let tool = try s.script("echo $$ >> \"$PIDS\"; exec sleep 60")
        let dch = CleanupDch(binary: { DchCommand.Binary(path: tool, version: [1, 301, 0]) }, sockets: { ["/nowhere"] })
        let proof = s.proof(dch), start = s.path("repo")
        var look: CleanupLook<CleanupLooked>? = CleanupLook { await proof.look([start]) }
        for _ in 0..<1000 where s.pids.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(s.pids.count, 1)
        XCTAssertNotNil(look)
        look = nil
        let dropped = await gone(s.pids)
        XCTAssertTrue(dropped)

        let second = CleanupLook { await proof.look([start]) }
        for _ in 0..<1000 where s.pids.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        second.cancel()
        let answer = await second.value
        XCTAssertTrue(answer.stopped)
        XCTAssertFalse(answer.verdicts.contains(where: \.offered))
    }
}
