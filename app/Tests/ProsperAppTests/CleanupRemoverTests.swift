import Darwin
import Foundation
import os
@testable import ProsperApp
import ProsperDCH
import ProsperEngineKernel
import XCTest

/// #2910. Everything is made in the row's own folder. A row about a refusal hands in a counter in place of the act, so a
/// broken guard counts one and takes nothing away. The real git takes a copy away in few rows only, through `realGit`,
/// which first looks that the path is in the row's folder. The Trash is always a closure. No row runs a real dch. The rows
/// of "foreign signer" do not exist: this piece loads no code.
private struct Scene {
    let root: String
    let tool: String
    static let quiet = ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]
    static let packages = ["p1", "p2", "p3", "p4", "p5", "p6", "p7"]

    init(_ dir: URL) throws {
        root = try XCTUnwrap(CleanupFinder.realPath(dir.path))
        tool = try CleanupGit.find() ?? { throw XCTSkip("no developer tools here") }()
        try FileManager.default.createDirectory(atPath: root + "/home", withIntermediateDirectories: true)
        try put("repo/.gitignore", ".build/\n")
        try put("repo/file", "a line of text\n")
        for p in Self.packages { try put("repo/\(p)/Package.swift") }
        try git(["init", "-q", "-b", "main"], in: "repo")
        try git(["add", "."], in: "repo")
        try git(["commit", "-qm", "one"], in: "repo")
    }

    func path(_ p: String) -> String { root + "/" + p }
    func has(_ p: String) -> Bool { var st = stat(); return lstat(path(p), &st) == 0 }
    func text(_ p: String) -> String { (try? String(contentsOfFile: path(p), encoding: .utf8)) ?? "" }

    func put(_ p: String, _ text: String = "x\n") throws {
        try FileManager.default.createDirectory(atPath: path((p as NSString).deletingLastPathComponent), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: URL(fileURLWithPath: path(p)))
    }

    func move(_ from: String, _ to: String) throws { try FileManager.default.moveItem(atPath: path(from), toPath: path(to)) }

    /// Another folder with the same files where `p` was.
    func swap(_ p: String) throws {
        let away = "away-\(UUID().uuidString.prefix(8))"
        try move(p, away)
        try FileManager.default.copyItem(atPath: path(away), toPath: path(p))
    }

    /// A link to the same folder where `p` was.
    func link(_ p: String) throws {
        let away = "away-\(UUID().uuidString.prefix(8))"
        try move(p, away)
        try FileManager.default.createSymbolicLink(atPath: path(p), withDestinationPath: path(away))
    }

    @discardableResult
    func run(_ program: String, _ args: [String], in folder: String) throws -> String {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: program)
        p.arguments = args
        p.currentDirectoryURL = URL(fileURLWithPath: path(folder))
        p.environment = ["PATH": (tool as NSString).deletingLastPathComponent + ":/usr/bin:/bin", "HOME": path("home"),
                         "GIT_AUTHOR_NAME": "a", "GIT_AUTHOR_EMAIL": "a@example.com",
                         "GIT_COMMITTER_NAME": "a", "GIT_COMMITTER_EMAIL": "a@example.com", "GIT_ALLOW_PROTOCOL": "file"]
            .merging(Self.quiet) { $1 }
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try p.run()
        let d = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, "\(args)")
        return String(decoding: d, as: UTF8.self).trimmingCharacters(in: .newlines)
    }

    @discardableResult
    func git(_ args: [String], in folder: String) throws -> String { try run(tool, args, in: folder) }

    func copy(_ name: String, branch: String? = nil) throws {
        try git(["worktree", "add", "-q", "-b", branch ?? name, path(name)], in: "repo")
    }

    func build(_ package: String) throws { try put("repo/\(package)/.build/workspace-state.json", "{\"version\":1}\n") }

    func reader(_ other: String? = nil) -> CleanupGit { CleanupGit(tool: other ?? tool, extra: Self.quiet) }

    /// Twenty days on: what the row just made has been quiet for long enough.
    func proof(_ sessions: Sessions = Sessions(), open: CleanupOpen = .free, days: Double = 20, tool: String? = nil) -> CleanupProof {
        let ahead = days * 86_400
        return CleanupProof(finder: CleanupFinder(git: reader(tool), home: path("home"), own: [],
                                                  disk: CleanupDisk(place: { _ in nil }, mounts: { [] })),
                            dch: sessions.dch, open: Opened(answer: open), now: { Date().addingTimeInterval(ahead) })
    }

    /// As the app has it: the clock of this Mac, and this row's log. `read`: how often the log was asked for.
    func today(_ sessions: Sessions = Sessions(), open: CleanupOpen = .free, read: Acts? = nil) -> CleanupProof {
        var p = proof(sessions, open: open, days: 0)
        let log = log
        p.ours = { read?.add(); return log.read().ours(now: $0) }
        return p
    }

    /// Gives `p` itself that date.
    func set(_ p: String, _ date: [Int]) throws {
        let (s, ns) = (try XCTUnwrap(date.first), try XCTUnwrap(date.last))
        XCTAssertEqual(utimensat(AT_FDCWD, path(p), [timespec(tv_sec: s, tv_nsec: ns), timespec(tv_sec: s, tv_nsec: ns)], AT_SYMLINK_NOFOLLOW), 0, p)
    }

    static func ago(_ days: Int) -> [Int] { [Int(Date().timeIntervalSince1970) - days * 86_400, 7] }

    /// `p` and everything in it is twenty days old.
    func age(_ p: String) throws {
        for one in try FileManager.default.subpathsOfDirectory(atPath: path(p)) { try set(p + "/" + one, Self.ago(20)) }
        try set(p, Self.ago(20))
    }

    /// A name that comes and goes: only the date of the folder tells.
    func comeAndGo(_ folder: String) throws {
        try put(folder + "/passing")
        try put("bin/there")
        try move(folder + "/passing", "bin/" + UUID().uuidString)
    }

    /// A script under /bin/sh that stands in for git. `$REAL` is the real one, `$ROOT` the row's folder.
    func script(_ text: String) throws -> String {
        let name = "bin/git-\(UUID().uuidString.prefix(8))"
        try put(name, "#!/bin/sh\nREAL='\(tool)'\nROOT='\(root)'\n\(text)\n")
        XCTAssertEqual(chmod(path(name), 0o755), 0)
        return path(name)
    }

    var log: CleanupRecord { CleanupRecord(file: URL(fileURLWithPath: path("log/cleanup.jsonl"))) }

    /// Counts and takes nothing away.
    func remover(_ proof: CleanupProof, _ acts: Acts, log: CleanupRecord? = nil, said: String? = nil) -> CleanupRemover {
        CleanupRemover(proof: proof, record: log ?? self.log, trash: { _ in acts.add(); return nil }, gitRemove: { _, _ in acts.add(); return said })
    }

    /// The real git, for a path in this row's folder and for no other.
    var realGit: @Sendable (CleanupWrite, CleanupGit) async -> String? {
        { [root] write, git in
            guard let path = write.arguments.last, path.hasPrefix(root + "/"), root.contains("/prosper-tests/") else { return "not in this row's folder" }
            return await write.run(git)
        }
    }
}

private struct Opened: CleanupOpenFolders {
    let answer: CleanupOpen
    func look(for folders: [String]) async -> CleanupOpened {
        CleanupOpened(answers: Dictionary(uniqueKeysWithValues: Set(folders).map { ($0, answer) }))
    }
}

/// Another answer at each look; nil: none. `looked`: how often it was asked.
private struct Turns: CleanupOpenFolders {
    let looked = Acts()
    let says: @Sendable (Int) async -> CleanupOpen?
    func look(for folders: [String]) async -> CleanupOpened {
        looked.add()
        guard let answer = await says(looked.count) else { return CleanupOpened() }
        return CleanupOpened(answers: Dictionary(uniqueKeysWithValues: Set(folders).map { ($0, answer) }))
    }
}

/// What the fake dch answers: a live session or a conversation outside dch for the folders named, none for the rest.
private final class Sessions: Sendable {
    private let live = OSAllocatedUnfairLock(initialState: Set<String>())
    private let talks = OSAllocatedUnfairLock(initialState: Set<String>())
    private let hangs = OSAllocatedUnfairLock(initialState: false)
    let asked = Acts()

    func work(in folder: String) { live.withLock { _ = $0.insert(folder) } }
    func talk(in folder: String) { talks.withLock { _ = $0.insert(folder) } }
    func hang(_ on: Bool) { hangs.withLock { $0 = on } }

    var dch: CleanupDch {
        CleanupDch(binary: { DchCommand.Binary(path: "/nowhere/dch", version: [1, 303, 1]) }, sockets: { ["/sockets"] }, run: { _, args, _, _ in
            self.asked.add()
            if self.hangs.withLock({ $0 }) {
                while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
                return .stopped
            }
            let live = self.live.withLock { $0 }, talks = self.talks.withLock { $0 }
            let rows: [[String: Any]] = args.dropFirst(4).map { f in
                let by: [[String: Any]] = live.contains(f) ? [["name": "api", "id": "id-1", "session": "live", "how": "cwd"]] : []
                let said: [[String: Any]] = talks.contains(f) ? [["agent": "codex", "id": "c-1", "cwd": f, "last": 5]] : []
                return ["path": f, "use": !by.isEmpty ? "live" : said.isEmpty ? "none_seen" : "resumable", "by": by,
                        "conversations": said, "conversations_total": said.count, "complete": true]
            }
            return .ended(0, try! JSONSerialization.data(withJSONObject: rows))
        })
    }
}

private final class Acts: Sendable {
    private let n = OSAllocatedUnfairLock(initialState: 0)
    func add() { n.withLock { $0 += 1 } }
    var count: Int { n.withLock { $0 } }
}

/// Up to ten seconds.
private func until(_ done: () -> Bool) async -> Bool {
    for _ in 0..<1000 {
        if done() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return done()
}

/// Of the rows about the rules for the dates: the start of a removal, and a date long before it.
private let began = 1_800_000_000, longAgo = 1_798_000_000

final class CleanupRemoverTests: XCTestCase {
    private func shown(_ s: Scene, _ p: String, _ proof: CleanupProof? = nil, starts: [String] = ["repo"]) async throws -> CleanupVerdict {
        let all = await (proof ?? s.proof()).look(starts.map(s.path)).verdicts
        return try XCTUnwrap(all.first { $0.item.path == s.path(p) }, p)
    }

    // MARK: Between the yes and the act

    func testWhatIsNotTheShownOneAnyMoreStays() async throws {
        let s = try Scene(tempDir())
        let names = ["file", "commit", "branch", "lock", "swap", "link", "gone", "session", "open", "days", "start"]
        for n in names { try s.copy(n) }
        try s.build("p1")
        let starts = [s.path("repo")], sessions = Sessions(), acts = Acts()
        let looked = await s.proof(sessions).look(starts).verdicts
        func remove(_ p: String, _ proof: CleanupProof? = nil, starts more: [String] = []) async throws -> CleanupOutcome {
            let v = try XCTUnwrap(looked.first { $0.item.path == s.path(p) }, p)
            XCTAssertTrue(v.offered, p)
            return await s.remover(proof ?? s.proof(sessions), acts).remove(shown: v, starts: starts + more)
        }

        try s.put("file/new")
        let file = try await remove("file")
        XCTAssertEqual(file, .kept([.found(.untracked(try XCTUnwrap(CleanupNames(["new"]))))]))

        try s.put("commit/more")
        try s.git(["add", "."], in: "commit")
        try s.git(["commit", "-qm", "two"], in: "commit")
        guard case .changed(let commit, let new) = try await remove("commit") else { return XCTFail("a new commit") }
        XCTAssertTrue(commit.contains(.commit), "\(commit)")
        XCTAssertTrue(new.offered, "it may be shown again")

        try s.git(["checkout", "-q", "-b", "other"], in: "branch")
        guard case .changed(let branch, _) = try await remove("branch") else { return XCTFail("another branch") }
        XCTAssertTrue(branch.contains(.branch), "\(branch)")

        try s.git(["worktree", "lock", s.path("lock")], in: "repo")
        let lock = try await remove("lock")
        XCTAssertEqual(lock, .kept([.found(.locked(""))]))

        for p in ["swap", "repo/p1/.build"] {
            try s.swap(p)
            guard case .changed(let swap, _) = try await remove(p) else { return XCTFail("another folder: \(p)") }
            XCTAssertTrue(swap.contains(.folder), "\(swap)")
        }

        try s.link("link")
        let link = try await remove("link")
        XCTAssertEqual(link, .kept([.found(.link)]))

        try s.move("gone", "elsewhere")
        let gone = try await remove("gone")
        XCTAssertEqual(gone, .kept([.found(.gone)]))

        sessions.work(in: s.path("session"))
        guard case .kept(let session) = try await remove("session") else { return XCTFail("a session works there") }
        guard case .session? = session.last else { return XCTFail("\(session)") }

        let program = CleanupOpen.used([.init(pid: 1, program: "cat", how: "file")], count: 1)
        let open = try await remove("open", s.proof(sessions, open: program))
        XCTAssertEqual(open, .kept([.open(program)]))

        guard case .kept(let days) = try await remove("days", s.proof(sessions, days: 13)) else { return XCTFail("changed 13 days ago") }
        guard case .quiet(.changed)? = days.last else { return XCTFail("\(days)") }

        let start = try await remove("start", starts: [s.path("start")])
        XCTAssertEqual(start, .kept([.found(.startFolder)]))

        XCTAssertEqual(acts.count, 0)
        XCTAssertFalse(s.has("log"), "nothing was begun, so nothing is written")
    }

    func testWhatWasNoOfferIsNotEvenAskedAbout() async throws {
        let s = try Scene(tempDir()), sessions = Sessions(), acts = Acts()
        try s.copy("one")
        try s.put("one/new")
        let v = try await shown(s, "one")
        XCTAssertFalse(v.offered)
        let outcome = await s.remover(s.proof(sessions), acts).remove(shown: v, starts: [s.path("repo")])
        XCTAssertEqual(outcome, .refused(.notOffered))
        XCTAssertEqual(sessions.asked.count + acts.count, 0)
    }

    /// The folder changes after the log's first line, in the moment before the act.
    func testTheLastLookRightBeforeTheAct() async throws {
        let s = try Scene(tempDir()), acts = Acts()
        for n in ["swap", "link", "gone", "file"] { try s.copy(n) }
        let says = ["swap": "another folder is in its place", "link": "there is something else in its place, not a folder",
                    "gone": "it is no longer there", "file": "there is something else in its place, not a folder"]
        for (n, why) in says {
            let v = try await shown(s, n), lines = Acts()
            var log = s.log
            log.sync = { _ in
                lines.add()
                guard lines.count == 1 else { return true }
                switch n {
                case "swap": return (try? s.swap(n)) != nil
                case "link": return (try? s.link(n)) != nil
                default: return (try? s.move(n, n + "-away")) != nil && (n == "gone" || (try? s.put(n)) != nil)
                }
            }
            let outcome = await s.remover(s.proof(), acts, log: log).remove(shown: v, starts: [s.path("repo")])
            XCTAssertEqual(outcome, .ended(.left(why), noEnd: nil), n)
            XCTAssertEqual(s.log.read().entries.first?.end?.note, why)
        }
        // A folder above it was moved and a link stands there: the folder itself is still the same one.
        try s.put("in/none")
        try s.git(["worktree", "add", "-q", "-b", "deep", s.path("in/deep")], in: "repo")
        let v = try await shown(s, "in/deep"), lines = Acts()
        var log = s.log
        log.sync = { _ in
            lines.add()
            return lines.count > 1 || (try? s.link("in")) != nil
        }
        let outcome = await s.remover(s.proof(), acts, log: log).remove(shown: v, starts: [s.path("repo")])
        XCTAssertEqual(outcome, .ended(.left("a link leads to it"), noEnd: nil))
        XCTAssertEqual(acts.count, 0)
    }

    /// The look at the programs comes before the walk; one that opens the folder during the walk is seen by the second look.
    func testAProgramThatComesDuringTheWalkKeepsIt() async throws {
        let s = try Scene(tempDir()), acts = Acts(), starts = [s.path("repo")]
        try s.copy("one")
        try s.build("p1")
        let used = CleanupOpen.used([.init(pid: 1, program: "cat", how: "has a file open")], count: 1)
        for p in ["one", "repo/p1/.build"] {
            let v = try await shown(s, p)
            for second in [used, .cannotTell("too slow"), nil] {
                let turns = Turns { $0 == 1 ? .free : second }
                var proof = s.proof()
                proof.open = turns
                let outcome = await s.remover(proof, acts).remove(shown: v, starts: starts)
                XCTAssertEqual(outcome, .kept([.open(second ?? .cannotTell("no answer about open files"))]), p)
                XCTAssertEqual(turns.looked.count, 2, p)
            }
        }
        XCTAssertEqual(acts.count, 0)
        XCTAssertFalse(s.has("log"))
        let turns = Turns { _ in .free }
        var proof = s.proof()
        proof.open = turns
        let free = await s.remover(proof, acts, said: "no").remove(shown: try await shown(s, "one"), starts: starts)
        XCTAssertEqual(free, .ended(.left("no"), noEnd: nil))
        XCTAssertEqual([turns.looked.count, acts.count], [2, 1])
    }

    /// The second look at the programs takes seconds. git says nothing of an ignored file written meanwhile, so only the
    /// walk after that look sees it.
    func testAFileWrittenDuringTheSecondLookKeepsIt() async throws {
        let s = try Scene(tempDir()), acts = Acts(), starts = [s.path("repo")]
        // The row's clock is twenty days ahead, and so is what is written "now".
        let now = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 + 20 * 86_400).rounded(.down))
        for n in ["one", "less"] { try s.copy(n) }
        for p in ["p1", "p2"] { try s.build(p) }
        func remove(_ p: String, _ meanwhile: @escaping @Sendable () throws -> Void) async throws -> CleanupOutcome {
            let v = try await shown(s, p), failed = Acts()
            XCTAssertTrue(v.offered, p)
            let turns = Turns { n in
                if n == 2 { do { try meanwhile() } catch { failed.add() } }
                return .free
            }
            var proof = s.proof()
            proof.open = turns
            let outcome = await s.remover(proof, acts, said: "no").remove(shown: v, starts: starts)
            XCTAssertEqual([turns.looked.count, failed.count], [2, 0], p)
            return outcome
        }
        for (p, new) in [("one", "one/.build/new"), ("repo/p1/.build", "repo/p1/.build/new")] {
            let outcome = try await remove(p) {
                try s.put(new)
                try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: s.path(new))
            }
            XCTAssertEqual(outcome, .kept([.quiet(.changed(now))]), p)
            XCTAssertTrue(s.has(new))
        }
        // One taken out, and the date of the folder put back: the last change reads old, the size is another one.
        for (p, file) in [("less", "file"), ("repo/p2/.build", "workspace-state.json")] {
            let outcome = try await remove(p) {
                let date = try FileManager.default.attributesOfItem(atPath: s.path(p))[.modificationDate] as? Date
                try s.move(p + "/" + file, "taken-" + file)
                try FileManager.default.setAttributes([.modificationDate: date ?? now], ofItemAtPath: s.path(p))
            }
            XCTAssertEqual(outcome, .kept([.quiet(.cannotTell)]), p)
        }
        XCTAssertEqual(acts.count, 0)
        XCTAssertFalse(s.has("log"))
        try s.copy("still")
        let still = try await remove("still") {}
        XCTAssertEqual(still, .ended(.left("no"), noEnd: nil))
        XCTAssertEqual(acts.count, 1, "an untouched one goes on")
    }

    // MARK: One at a time, cancelled, let go

    func testASecondOneIsRefusedWhileTheFirstRuns() async throws {
        let s = try Scene(tempDir()), sessions = Sessions(), acts = Acts(), go = Acts()
        try s.copy("one")
        try s.copy("two")
        let one = try await shown(s, "one"), two = try await shown(s, "two"), starts = [s.path("repo")]
        var slow = s.remover(s.proof(), acts)
        slow.gitRemove = { _, _ in acts.add(); _ = await until { go.count > 0 }; return "no" }
        let first = CleanupLook { [slow] in await slow.remove(shown: one, starts: starts) }
        let began = await until { acts.count == 1 }
        XCTAssertTrue(began)
        for v in [two, one] {
            let second = await s.remover(s.proof(sessions), acts).remove(shown: v, starts: starts)
            XCTAssertEqual(second, .refused(.busy))
        }
        XCTAssertEqual(sessions.asked.count, 0, "at once, before any question")
        go.add()
        let ended = await first.value
        XCTAssertEqual(ended, .ended(.left("no"), noEnd: nil))
        XCTAssertEqual(acts.count, 1, "the second was not kept for later")
        XCTAssertEqual(s.log.read().entries.count, 1)
        let third = await s.remover(s.proof(), acts, said: "no").remove(shown: two, starts: starts)
        XCTAssertEqual(third, .ended(.left("no"), noEnd: nil), "the way is free again")
    }

    func testACancelBeforeTheLogEndsIt() async throws {
        let s = try Scene(tempDir()), sessions = Sessions(), acts = Acts(), starts = [s.path("repo")]
        try s.copy("one")
        let v = try await shown(s, "one")
        sessions.hang(true)
        let early = s.remover(s.proof(sessions), acts)
        let asking = CleanupLook { await early.remove(shown: v, starts: starts) }
        let asked = await until { sessions.asked.count == 1 }
        XCTAssertTrue(asked)
        asking.cancel()
        let stopped = await asking.value
        XCTAssertEqual(stopped, .kept([.stopped]))

        // The second question about filters is the one after the look.
        let tool = try s.script("""
        case "$*" in *get-regexp*) echo x >> "$ROOT/filters"
          if [ $(wc -l < "$ROOT/filters") -gt 1 ]; then exec sleep 60; fi;; esac
        exec "$REAL" "$@"
        """)
        let late = s.remover(s.proof(tool: tool), acts)
        let last = CleanupLook { await late.remove(shown: v, starts: starts) }
        let there = await until { s.text("filters") == "x\nx\n" }
        XCTAssertTrue(there)
        last.cancel()
        let end = await last.value
        XCTAssertEqual(end, .refused(.stopped))

        // The second look at the programs.
        let turns = Turns { n in
            guard n > 1 else { return .free }
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
            return .free
        }
        var proof = s.proof()
        proof.open = turns
        let looking = s.remover(proof, acts)
        let look = CleanupLook { await looking.remove(shown: v, starts: starts) }
        let second = await until { turns.looked.count == 2 }
        XCTAssertTrue(second)
        look.cancel()
        let left = await look.value
        XCTAssertEqual(left, .refused(.stopped))

        // Right after the walk that follows it: the clock is read there, and the first reading after that look cancels.
        let passed = Turns { _ in .free }
        proof.open = passed
        proof.now = {
            if passed.looked.count == 2 { withUnsafeCurrentTask { $0?.cancel() } }
            return Date().addingTimeInterval(20 * 86_400)
        }
        let walking = s.remover(proof, acts)
        let walked = await CleanupLook { await walking.remove(shown: v, starts: starts) }.value
        XCTAssertEqual(walked, .refused(.stopped))
        XCTAssertEqual(passed.looked.count, 2)
        XCTAssertEqual(acts.count, 0)
        XCTAssertFalse(s.has("log"))
    }

    /// #2978: the signal that stopping is over, from the engine itself. The Trash is the row's own folder.
    func testItSaysOnceThatItBeginsBeforeTheFirstLineAndNeverAfterANo() async throws {
        let s = try Scene(tempDir()), acts = Acts(), starts = [s.path("repo")]
        for p in ["p1", "p2", "p3", "p4", "p5"] { try s.build(p) }
        func remove(_ p: String, _ proof: CleanupProof, _ begins: Acts) async throws -> CleanupOutcome {
            let v = try await shown(s, "repo/\(p)/.build"), remover = s.remover(proof, acts)
            if p == "p2" { try s.swap("repo/p2/.build") }
            return await CleanupLook { await remover.remove(shown: v, starts: starts, begins: { begins.add() }) }.value
        }
        let none = Acts()
        guard case .changed = try await remove("p2", s.proof(), none) else { return XCTFail("another folder") }
        var busy = s.proof()
        busy.open = Turns { n in n > 1 ? .keepsStarting : .free }
        let kept = try await remove("p3", busy, none)
        XCTAssertEqual(kept, .kept([.open(.keepsStarting)]))
        let passed = Turns { _ in .free }
        var last = s.proof()
        last.open = passed
        last.now = {   // a cancel at the very last question
            if passed.looked.count == 2 { withUnsafeCurrentTask { $0?.cancel() } }
            return Date().addingTimeInterval(20 * 86_400)
        }
        let stopped = try await remove("p4", last, none)
        XCTAssertEqual(stopped, .refused(.stopped))
        XCTAssertEqual(none.count, 0, "a check said no")
        XCTAssertEqual(acts.count, 0)
        XCTAssertFalse(s.has("log"))

        let v = try await shown(s, "repo/p1/.build"), begins = Acts(), early = Acts(), root = s.root
        var remover = s.remover(s.proof(), acts)
        remover.trash = { url in
            guard url.path.hasPrefix(root + "/") else { throw CocoaError(.fileNoSuchFile) }
            if begins.count == 1 { acts.add() }
            let to = URL(fileURLWithPath: root + "/taken")
            try FileManager.default.moveItem(at: url, to: to)
            return to
        }
        let end = await remover.remove(shown: v, starts: starts, begins: {
            begins.add()
            if !s.has("log") { early.add() }
        })
        XCTAssertEqual(end, .ended(.trashed(at: s.path("taken")), noEnd: nil))
        XCTAssertEqual(begins.count, 1, "once")
        XCTAssertEqual(early.count, 1, "before the first line")
        XCTAssertEqual(acts.count, 1, "and before the act")
        XCTAssertEqual(s.log.read().entries.first?.finished, true)
    }

    /// The caller lets go during the act: it ends all the same, and the log has both lines.
    func testNothingStopsItOnceItHasBegun() async throws {
        let s = try Scene(tempDir()), acts = Acts(), go = Acts(), cancelled = Acts(), starts = [s.path("repo")]
        try s.copy("one")
        let v = try await shown(s, "one")
        var slow = s.remover(s.proof(), acts)
        slow.gitRemove = { _, _ in
            acts.add()
            _ = await until { go.count > 0 }
            if Task.isCancelled { cancelled.add() }
            return "no"
        }
        var owner: CleanupLook<CleanupOutcome>? = CleanupLook { [slow] in await slow.remove(shown: v, starts: starts) }
        let began = await until { acts.count == 1 }
        XCTAssertTrue(began)
        XCTAssertEqual(s.log.read().entries.first?.finished, false, "the first line is there during the act")
        XCTAssertNotNil(owner)
        owner = nil
        go.add()
        let finished = await until { s.log.read().entries.first?.finished == true }
        XCTAssertTrue(finished)
        XCTAssertEqual(s.log.read().entries.first?.end?.result, "left")
        XCTAssertEqual(cancelled.count, 0)
    }

    // MARK: The log

    func testWithoutALogNothingIsTaken() async throws {
        let s = try Scene(tempDir()), acts = Acts(), starts = [s.path("repo")]
        try s.copy("one")
        try s.build("p1")
        let v = try await shown(s, "one"), built = try await shown(s, "repo/p1/.build")
        func log(_ p: String) -> CleanupRecord { CleanupRecord(file: URL(fileURLWithPath: s.path(p))) }
        try s.put("other", "theirs")
        try FileManager.default.createSymbolicLink(atPath: s.path("link"), withDestinationPath: s.path("other"))
        try s.put("closed/none")
        XCTAssertEqual(chmod(s.path("closed"), 0o555), 0)
        defer { chmod(s.path("closed"), 0o755) }
        XCTAssertEqual(mkfifo(s.path("pipe"), 0o600), 0)
        for (name, record) in [("a link", log("link")), ("a folder", log("home")), ("in a closed folder", log("closed/log")),
                               ("a pipe", log("pipe")), ("none", CleanupRecord(file: nil))] {
            for item in [v, built] {
                guard case .refused(.noLog) = await s.remover(s.proof(), acts, log: record).remove(shown: item, starts: starts)
                else { XCTFail(name); continue }
            }
        }
        XCTAssertEqual(s.text("other"), "theirs", "the link is not followed")
        var unsure = s.log
        unsure.sync = { _ in false }
        let outcome = await s.remover(s.proof(), acts, log: unsure).remove(shown: v, starts: starts)
        XCTAssertEqual(outcome, .refused(.noLog("the log could not be put on the disk")))
        XCTAssertEqual(s.log.read().entries.first?.end?.result, "left", "it does not read as begun")
        XCTAssertEqual(acts.count, 0)
    }

    func testWhenTheLastLineCannotBeWrittenItIsSaid() async throws {
        let s = try Scene(tempDir())
        try s.copy("one")
        let v = try await shown(s, "one")
        let remover = CleanupRemover(proof: s.proof(), record: s.log, trash: { _ in nil }, gitRemove: { _, _ in
            XCTAssertEqual(chmod(s.path("log/cleanup.jsonl"), 0o400), 0)
            return (try? s.move("one", "taken")) == nil ? "no" : nil
        })
        guard case .ended(.removed(note: nil), noEnd: _?) = await remover.remove(shown: v, starts: [s.path("repo")]) else { return XCTFail("both are told") }
        let read = s.log.read()
        XCTAssertEqual(read.entries.count, 1)
        XCTAssertEqual(read.entries.first?.finished, false)
    }

    /// #2971: one that worked in it since the yes keeps it; one around a build folder is written down with what was shown.
    func testConversationsOutsideDch() async throws {
        let s = try Scene(tempDir()), sessions = Sessions(), acts = Acts(), proof = s.proof(sessions), starts = [s.path("repo")]
        try s.copy("one")
        try s.build("p1")
        sessions.talk(in: s.path("repo"))
        let one = try await shown(s, "one", proof), built = try await shown(s, "repo/p1/.build", proof)
        XCTAssertTrue(one.offered && built.offered)
        sessions.talk(in: s.path("one"))
        guard case .kept(let why) = await s.remover(proof, acts).remove(shown: one, starts: starts) else { return XCTFail("a conversation needs it") }
        XCTAssertEqual(why, [.outside(.init(folder: s.path("one"), count: 1, agent: .codex, last: Date(timeIntervalSince1970: 5)))])
        XCTAssertEqual(acts.count, 0)

        _ = await s.remover(proof, acts).remove(shown: built, starts: starts)
        XCTAssertEqual(acts.count, 1)
        let reasons = s.log.read().entries.last?.start.reasons ?? []
        XCTAssertEqual(reasons.filter { $0.contains("1 conversation outside dch worked in the folder around it") }.count, 1, "\(reasons)")
    }

    func testWhatIsWrittenAndReadBack() async throws {
        let s = try Scene(tempDir()), acts = Acts(), log = s.log
        XCTAssertEqual(log.read(), CleanupRecord.Read(), "none")
        try s.copy("one")
        let v = try await shown(s, "one")
        _ = await s.remover(s.proof(), acts, said: "no\nand more").remove(shown: v, starts: [s.path("repo")])
        var st = stat()
        XCTAssertEqual(lstat(s.path("log/cleanup.jsonl"), &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)
        XCTAssertEqual(s.text("log/cleanup.jsonl").split(separator: "\n").count, 2, "one line per step")
        let entry = try XCTUnwrap(log.read().entries.first)
        XCTAssertEqual(entry.start.path, s.path("one"))
        XCTAssertEqual(entry.start.kind, "work copy")
        XCTAssertEqual(entry.start.repository, s.path("repo/.git"))
        XCTAssertEqual(entry.start.bytes, v.judged.measure?.bytes)
        XCTAssertEqual(entry.start.branch, "one")
        XCTAssertEqual(entry.start.commit, v.item.commit)
        XCTAssertEqual(entry.start.reasons?.last, CleanupWords.lost(v.lost))
        XCTAssertEqual(entry.start.back, "git -C '\(s.path("repo/.git"))' worktree add -- '\(s.path("one"))' 'one'")
        XCTAssertEqual(entry.end?.id, entry.start.id)
        XCTAssertEqual(entry.end?.note, "no\nand more")

        // Cut short by a power cut, then foreign lines, then a new entry.
        let file = try XCTUnwrap(log.file), old = try Data(contentsOf: file)
        func line(_ step: CleanupRecord.Step, _ id: String, path: String? = "/a") -> CleanupRecord.Line {
            .init(step: step, id: id, time: Date(timeIntervalSince1970: 1_800_000_000), path: path)
        }
        try (old + Data("{\"step\":\"start\",\"id\":\"cut".utf8)).write(to: file)
        XCTAssertEqual(chmod(file.path, 0o644), 0)
        XCTAssertNil(log.add(line(.start, "two")))
        XCTAssertEqual(lstat(file.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600, "private again")
        var read = log.read()
        XCTAssertEqual(read.entries.map(\.start.id), ["two", entry.start.id], "newest first")
        XCTAssertEqual(read.entries.map(\.finished), [false, true])
        XCTAssertEqual(read.passedOver, 1)
        for bad in [line(.start, "two"), line(.end, "nobody"), line(.end, entry.start.id), line(.start, "no path", path: nil)] { XCTAssertNil(log.add(bad)) }
        XCTAssertNil(log.add(line(.end, "two")))
        read = log.read()
        XCTAssertEqual(read.entries.map(\.finished), [true, true])
        XCTAssertEqual(read.passedOver, 5)
        XCTAssertEqual(read.entries.last, entry)
        try (Data([0xFF, 10]) + Data("[]\n7\n\n{\"other\":1}\n".utf8) + old).write(to: file)
        read = log.read()
        XCTAssertEqual(read.entries, [entry])
        XCTAssertEqual(read.passedOver, 4)
        try Data().write(to: file)
        XCTAssertEqual(log.read(), CleanupRecord.Read(), "empty")
        try s.link("log/cleanup.jsonl")
        XCTAssertNotNil(log.read().failed)
        XCTAssertNotNil(CleanupRecord(file: URL(fileURLWithPath: s.path("home"))).read().failed)
    }

    func testTheWayBackIsOneSafeLineOrNone() {
        let id = String(repeating: "a", count: 40)
        func back(_ path: String = "/w/one", _ branch: String? = nil, commit: String? = nil, in repo: String = "/r/.git") -> String? {
            CleanupRecord.wayBack(repository: repo, path: path, branch: branch, commit: commit)
        }
        XCTAssertEqual(back("/w/it's $(x) `y`", "a;b"), "git -C '/r/.git' worktree add -- '/w/it'\\''s $(x) `y`' 'a;b'")
        XCTAssertEqual(back("/w/-one", commit: id), "git -C '/r/.git' worktree add --detach -- '/w/-one' \(id)")
        XCTAssertEqual(back("/w/é", "ключ"), "git -C '/r/.git' worktree add -- '/w/é' 'ключ'")
        for branch in ["", "-", "-x", "--orphan", "refs/other/x", "a\nb", "a\u{2028}b", "a\u{202E}b", "a\u{FFFD}", "a\u{1B}[0m"] {
            XCTAssertNil(back("/w/one", branch, commit: id), branch.debugDescription)
        }
        for path in ["one", "-one", "", "/w/a\nb", "/w/a\rb"] { XCTAssertNil(back(path, "one"), path.debugDescription) }
        XCTAssertNil(back("/w/one", "one", in: "/r\n/.git"))
        XCTAssertNil(back("/w/one", "one", in: "-r"))
        for commit in [nil, "", "--x", String(repeating: "0", count: 40)] { XCTAssertNil(back(commit: commit)) }
    }

    // MARK: The Trash

    func testABuildFolderAndWhatTheTrashSays() async throws {
        let s = try Scene(tempDir()), starts = [s.path("repo")]
        for p in Scene.packages { try s.build(p) }
        try FileManager.default.createDirectory(atPath: s.path("bin"), withIntermediateDirectories: true)
        struct Full: LocalizedError { var errorDescription: String? { "the disk is full" } }
        func remove(_ p: String, _ trash: @escaping @Sendable (URL) throws -> URL?) async throws -> CleanupOutcome {
            let v = try await shown(s, "repo/\(p)/.build")
            XCTAssertTrue(v.offered, p)
            return await CleanupRemover(proof: s.proof(), record: s.log, trash: trash, gitRemove: { _, _ in "not for this" }).remove(shown: v, starts: starts)
        }
        /// Into the row's own folder, and only from there.
        @Sendable func take(_ url: URL, _ name: String) throws -> URL {
            guard url.path.hasPrefix(s.root + "/") else { throw Full() }
            let to = URL(fileURLWithPath: s.path("bin/" + name))
            try FileManager.default.moveItem(at: url, to: to)
            return to
        }
        let went = try await remove("p1") { try take($0, "p1") }
        XCTAssertEqual(went, .ended(.trashed(at: s.path("bin/p1")), noEnd: nil))
        XCTAssertFalse(s.has("repo/p1/.build"))
        XCTAssertTrue(s.has("bin/p1/workspace-state.json"))
        let entry = s.log.read().entries.first
        XCTAssertEqual(entry?.end?.trash, s.path("bin/p1"))
        XCTAssertEqual(entry?.end?.result, "trashed")
        XCTAssertEqual(entry?.start.kind, ".build")
        XCTAssertNil(entry?.start.back)

        let full = try await remove("p2") { _ in throw Full() }
        XCTAssertEqual(full, .ended(.left("the disk is full"), noEnd: nil))
        let still = try await remove("p3") { URL(fileURLWithPath: $0.path) }
        XCTAssertEqual(still, .ended(.left("the Trash said it was done, but the folder is still there"), noEnd: nil))
        let nowhere = try await remove("p4") { _ = try take($0, "p4"); return nil }
        XCTAssertEqual(nowhere, .ended(.cannotTell("it is not where the Trash said it put it", at: nil), noEnd: nil))
        let other = try await remove("p5") { _ = try take($0, "p5"); return URL(fileURLWithPath: s.path("home")) }
        XCTAssertEqual(other, .ended(.cannotTell("it is not where the Trash said it put it", at: s.path("home")), noEnd: nil))
        let part = try await remove("p6") { url in
            _ = try take(url.appendingPathComponent("workspace-state.json"), "part")
            throw Full()
        }
        XCTAssertEqual(part, .ended(.half("the disk is full"), noEnd: nil))
        let replaced = try await remove("p7") { url in
            let to = try take(url, "p7")
            try s.put("repo/p7/.build/new")
            return to
        }
        XCTAssertEqual(replaced, .ended(.cannotTell("another folder is in its place", at: s.path("bin/p7")), noEnd: nil))
    }

    // MARK: The two dates in the log (#2977)

    /// The build folder goes, and the last line of the log comes back. `then` runs inside the act, after the move.
    private func trashed(_ s: Scene, _ p: String, disk: (@Sendable (String) -> String?)? = nil, log: CleanupRecord? = nil,
                         proof: CleanupProof? = nil, then: @escaping @Sendable () throws -> Void = {}) async throws -> CleanupRecord.Line {
        let v = try await shown(s, p, proof)
        XCTAssertTrue(v.offered, p)
        var remover = CleanupRemover(proof: proof ?? s.proof(), record: log ?? s.log, trash: { url in
            let to = "bin/" + UUID().uuidString
            guard url.path == s.path(p) else { throw CocoaError(.fileNoSuchFile) }
            try s.put("bin/there")
            try s.move(p, to)
            try then()
            return URL(fileURLWithPath: s.path(to))
        }, gitRemove: { _, _ in "not for this" })
        if let disk { remover.diskType = disk }
        _ = await remover.remove(shown: v, starts: [s.path("repo")])
        let end = try XCTUnwrap(s.log.read().entries.first?.end, p)
        XCTAssertEqual(end.result, "trashed", "the removal itself goes on: \(end.note ?? "")")
        return end
    }

    /// As lstat says: the inode, the date, and the date of the last change of any kind.
    private func date(_ s: Scene, _ p: String) throws -> (file: UInt64, m: [Int], c: [Int]) {
        var st = stat()
        XCTAssertEqual(lstat(s.path(p), &st), 0, p)
        return (st.st_ino, [st.st_mtimespec.tv_sec, st.st_mtimespec.tv_nsec], [st.st_ctimespec.tv_sec, st.st_ctimespec.tv_nsec])
    }

    func testTheLogHasTheDatesOfTheFolderAroundABuildFolder() async throws {
        let s = try Scene(tempDir())
        try s.put("repo/.gitignore", ".build/\ntarget/\n")
        try s.put("repo/p1/Cargo.toml")
        try s.git(["add", "."], in: "repo")
        try s.git(["commit", "-qm", "two"], in: "repo")
        try s.build("p1")
        for m in ["CACHEDIR.TAG", ".rustc_info.json"] { try s.put("repo/p1/target/\(m)") }

        let one = try date(s, "repo/p1")
        let first = try await trashed(s, "repo/p1/.build")
        let two = try date(s, "repo/p1")
        XCTAssertEqual(first.around, .init(file: one.file, before: one.m, after: two.m))
        XCTAssertEqual(two.m, two.c)
        // The second one goes on from there.
        let second = try await trashed(s, "repo/p1/target")
        let three = try date(s, "repo/p1")
        XCTAssertEqual(second.around, .init(file: one.file, before: two.m, after: three.m))
        XCTAssertEqual(second.around?.before, first.around?.after)
        XCTAssertNotEqual(second.around?.before, second.around?.after)
    }

    /// Each of these leaves another date or another name than our move alone would.
    func testAnyDoubtLeavesTheDatesOut() async throws {
        let s = try Scene(tempDir()), p = "repo/p1", item = "repo/p1/.build"
        func none(_ what: String, disk: (@Sendable (String) -> String?)? = nil, log: CleanupRecord? = nil,
                  then: @escaping @Sendable () throws -> Void = {}) async throws {
            if !s.has(p + "/Package.swift") { try s.put(p + "/Package.swift") }
            try s.build("p1")
            let end = try await trashed(s, item, disk: disk, log: log, then: then)
            XCTAssertNil(end.around, what)
        }
        try await none("a new name stays", then: { try s.put(p + "/new") })
        try FileManager.default.createDirectory(atPath: s.path("old"), withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: s.path("old"))
        try await none("an old empty folder comes in", then: { try s.move("old", p + "/old") })
        try await none("a file is deleted", then: { try FileManager.default.removeItem(atPath: s.path(p + "/new")) })
        try await none("another folder with the same names", then: {
            try s.move(p, "away")
            try FileManager.default.createDirectory(atPath: s.path(p), withIntermediateDirectories: true)
            for n in try FileManager.default.contentsOfDirectory(atPath: s.path("away")) { try s.move("away/" + n, p + "/" + n) }
        })
        try await none("a change of the folder itself", then: {
            guard chmod(s.path(p), 0o700) == 0, chmod(s.path(p), 0o755) == 0 else { throw CocoaError(.fileWriteUnknown) }
        })
        try await none("another disk type", disk: { _ in "hfs" })
        try await none("no answer about the disk", disk: { _ in nil })
        XCTAssertFalse(s.text("log/cleanup.jsonl").contains("\"around\""), "no key at all")

        // The names cannot be read before; the dates can.
        let lines = Acts()
        var log = s.log
        log.sync = { _ in
            lines.add()
            return lines.count > 1 || chmod(s.path(p), 0o300) == 0
        }
        try await none("names that cannot be read", log: log)
        XCTAssertEqual(chmod(s.path(p), 0o755), 0)

        // A date ahead of the clock, set before: the new one is the older one.
        try s.build("p1")
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(86_400)], ofItemAtPath: s.path(p))
        let ahead = try await trashed(s, item)
        XCTAssertNil(ahead.around)

        // The same folder without any of it has them.
        try s.build("p1")
        let end = try await trashed(s, item)
        XCTAssertNotNil(end.around)
    }

    func testOnlyABuildFolderInTheTrashHasTheDates() async throws {
        let s = try Scene(tempDir()), starts = [s.path("repo")], asked = Acts()
        for p in ["p1", "p2", "p3"] { try s.build(p) }
        try s.copy("one")
        try s.put("bin/there")
        func end(_ p: String, _ trash: @escaping @Sendable () throws -> Void) async throws -> CleanupRecord.Line? {
            let v = try await shown(s, p)
            XCTAssertTrue(v.offered, p)
            let remover = CleanupRemover(proof: s.proof(), record: s.log, trash: { _ in try trash(); return nil },
                                         gitRemove: { _, _ in (try? trash()) == nil ? "the row failed" : nil },
                                         diskType: { asked.add(); return CleanupRemover.typeOfDisk($0) })
            _ = await remover.remove(shown: v, starts: starts)
            return s.log.read().entries.first?.end
        }
        let failed = try await end("repo/p1/.build") { throw CocoaError(.fileWriteNoPermission) }
        XCTAssertEqual(failed?.result, "left")
        XCTAssertNil(failed?.around)
        let half = try await end("repo/p2/.build") {
            try s.move("repo/p2/.build/workspace-state.json", "bin/part")
            throw CocoaError(.fileWriteNoPermission)
        }
        XCTAssertEqual(half?.result, "half")
        XCTAssertNil(half?.around)
        let nowhere = try await end("repo/p3/.build") { try s.move("repo/p3/.build", "bin/p3") }
        XCTAssertEqual(nowhere?.result, "cannotTell")
        XCTAssertNil(nowhere?.around)
        XCTAssertEqual(asked.count, 3)
        let copy = try await end("one") { try s.move("one", "bin/one") }
        XCTAssertEqual(copy?.result, "removed")
        XCTAssertNil(copy?.around)
        XCTAssertEqual(asked.count, 3, "nothing is read for a work copy")
    }

    /// An older Prosper reads the new line, and this one reads the old line.
    func testLinesWithAndWithoutTheDates() throws {
        /// A line as it was before it had the dates.
        struct Before: Decodable {
            let step: CleanupRecord.Step, id: String, time: Date
            var path, kind, repository: String?, bytes: Int64?, branch, commit: String?, reasons: [String]?
            var back, noBack, result, note, trash: String?
        }
        let log = CleanupRecord(file: tempDir().appendingPathComponent("cleanup.jsonl")), file = try XCTUnwrap(log.file)
        let old = """
            {"id":"a","kind":".build","path":"/Users/example/repo/.build","step":"start","time":"2027-01-15T08:00:00Z"}
            {"id":"a","result":"trashed","step":"end","time":"2027-01-15T08:00:01Z","trash":"/Users/example/.Trash/.build"}

            """
        try Data(old.utf8).write(to: file)
        var read = log.read()
        XCTAssertEqual([read.entries.count, read.passedOver], [1, 0])
        XCTAssertEqual(read.entries.last?.end?.trash, "/Users/example/.Trash/.build")
        XCTAssertNil(read.entries.last?.end?.around)

        let dates = CleanupRecord.Dates(file: .max, before: [1_800_000_000, 1], after: [1_800_000_000, 999_999_999])
        let time = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertNil(log.add(.init(step: .start, id: "b", time: time, path: "/Users/example/repo/target")))
        XCTAssertNil(log.add(.init(step: .end, id: "b", time: time, result: "trashed", trash: "/Users/example/.Trash/target", around: dates)))
        read = log.read()
        XCTAssertEqual([read.entries.count, read.passedOver], [2, 0])
        XCTAssertEqual(read.entries.first?.end?.around, dates)
        let raw = try XCTUnwrap(try Data(contentsOf: file).split(separator: 10).last)
        XCTAssertTrue(String(decoding: raw, as: UTF8.self)
            .contains("\"around\":{\"after\":[1800000000,999999999],\"before\":[1800000000,1],\"file\":18446744073709551615}"))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let before = try decoder.decode(Before.self, from: raw)
        XCTAssertEqual([before.id, before.result, before.trash], ["b", "trashed", "/Users/example/.Trash/target"])
    }

    // MARK: A look with the dates of the log (#2985)

    private static let bothKinds = [".build/workspace-state.json", "target/CACHEDIR.TAG", "target/.rustc_info.json"]

    /// A work copy with build folders in p1, all of it twenty days old.
    private func old(_ s: Scene, _ name: String, _ files: [String] = [".build/workspace-state.json"]) throws {
        try s.copy(name)
        for f in files { try s.put("\(name)/p1/\(f)") }
        try s.age(name)
    }

    /// When it changed, if that alone keeps it.
    private func changed(_ v: CleanupVerdict) -> Date? {
        guard v.why.count == 1, case .quiet(.changed(let date))? = v.why.first else { return nil }
        return date
    }

    func testOurOwnMoveDoesNotStartTheDaysAnew() async throws {
        let s = try Scene(tempDir()), read = Acts(), again = Acts(), fact = "Prosper moving a build folder out of it is not counted."
        try old(s, "one")
        let first = try await shown(s, "one", s.today())
        XCTAssertEqual(first.why, [.found(.holdsItem(s.path("one/p1/.build")))])
        let end = try await trashed(s, "one/p1/.build", proof: s.today())
        XCTAssertNotNil(end.around)

        let without = try await shown(s, "one", s.proof(days: 0))
        XCTAssertNotNil(changed(without), "as before #2985: \(without.why)")
        XCTAssertEqual(without.judged.measure?.passedOurs, false)
        XCTAssertFalse(CleanupWords.facts(without, now: Date()).contains(fact))

        XCTAssertEqual(chmod(s.path("log/cleanup.jsonl"), 0), 0)
        XCTAssertNotNil(s.log.read().failed)
        let unread = try await shown(s, "one", s.today())
        XCTAssertNotNil(changed(unread), "a log that cannot be read: \(unread.why)")
        XCTAssertEqual(chmod(s.path("log/cleanup.jsonl"), 0o600), 0)

        let v = try await shown(s, "one", s.today(read: read))
        XCTAssertTrue(v.offered, "\(v.why)")
        XCTAssertEqual(read.count, 1, "once for a look")
        XCTAssertEqual(v.judged.measure?.passedOurs, true)
        let facts = CleanupWords.facts(v, now: Date())
        XCTAssertEqual(facts.filter { $0 == fact }.count, 1)
        XCTAssertTrue(facts.contains("The last change in it was 20 days ago."), "\(facts)")

        let outcome = await CleanupRemover(proof: s.today(read: again), record: s.log, trash: { _ in nil }, gitRemove: s.realGit)
            .remove(shown: v, starts: [s.path("repo")])
        XCTAssertEqual(outcome, .ended(.removed(note: nil), noEnd: nil))
        XCTAssertEqual(again.count, 1, "once more before the act")
        XCTAssertFalse(s.has("one"))
    }

    /// The usual place of a build folder: the date that our move changes is the one of the work copy's own folder.
    func testOurOwnMoveRightInTheTopFolderOfACopy() async throws {
        let s = try Scene(tempDir())
        try s.put("repo/Package.swift")
        try s.git(["add", "."], in: "repo")
        try s.git(["commit", "-qm", "two"], in: "repo")
        try s.copy("one")
        try s.put("one/.build/workspace-state.json")
        try s.age("one")
        let first = try await shown(s, "one", s.today()), top = try date(s, "one")
        XCTAssertEqual(first.why, [.found(.holdsItem(s.path("one/.build")))])
        let end = try await trashed(s, "one/.build", proof: s.today())
        XCTAssertEqual(end.around?.before, top.m)
        XCTAssertEqual(end.around?.after, try date(s, "one").m)

        let without = try await shown(s, "one", s.proof(days: 0))
        XCTAssertNotNil(changed(without), "as before #2985: \(without.why)")
        let v = try await shown(s, "one", s.today())
        XCTAssertTrue(v.offered, "\(v.why)")
        XCTAssertEqual(v.judged.measure?.passedOurs, true)
    }

    /// Whatever else happened to the folder counts as before.
    func testAChangeBySomebodyElseStillCounts() async throws {
        let s = try Scene(tempDir()), three = Scene.ago(3)
        for n in ["passing", "earlier", "copied", "back"] { try old(s, n) }
        try s.set("earlier/p1", three)
        var ends: [String: CleanupRecord.Line] = [:]
        for n in ["passing", "earlier", "copied", "back"] { ends[n] = try await trashed(s, n + "/p1/.build", proof: s.today()) }

        try s.comeAndGo("passing/p1")
        try s.move("copied/p1", "bin/p1")
        try s.run("/bin/cp", ["-Rp", s.path("bin/p1"), s.path("copied/p1")], in: "repo")
        try s.set("copied", Scene.ago(20))
        XCTAssertEqual(try date(s, "copied/p1").m, ends["copied"]?.around?.after, "the same date, another folder")
        try s.comeAndGo("back/p1")
        try s.set("back/p1", try XCTUnwrap(ends["back"]?.around?.after))
        XCTAssertEqual(try date(s, "back/p1").file, ends["back"]?.around?.file, "the same folder with the same date, put back by hand")

        let all = await s.today().look([s.path("repo")]).verdicts
        for n in ["passing", "earlier", "copied", "back"] {
            let v = try XCTUnwrap(all.first { $0.item.path == s.path(n) }, n)
            XCTAssertNotNil(changed(v), "\(n): \(v.why)")
            XCTAssertEqual(v.judged.measure?.passedOurs, n == "earlier", n)
            if n == "earlier" { XCTAssertEqual(changed(v).map { Int($0.timeIntervalSince1970) }, three.first, "the date before our move") }
        }
    }

    func testTwoBuildFoldersAreFollowedBack() async throws {
        let s = try Scene(tempDir())
        try s.put("repo/.gitignore", ".build/\ntarget/\n")
        try s.put("repo/p1/Cargo.toml")
        try s.git(["add", "."], in: "repo")
        try s.git(["commit", "-qm", "two"], in: "repo")
        for n in ["both", "between"] {
            try old(s, n, Self.bothKinds)
            _ = try await trashed(s, n + "/p1/.build", proof: s.today())
            if n == "between" { try s.comeAndGo(n + "/p1") }
            _ = try await trashed(s, n + "/p1/target", proof: s.today())
        }
        let both = try await shown(s, "both", s.today()), between = try await shown(s, "between", s.today())
        XCTAssertTrue(both.offered, "\(both.why)")
        XCTAssertEqual(both.judged.measure?.lastChange.map { CleanupWords.ago($0, Date()) }, "20 days ago")
        XCTAssertNotNil(changed(between), "somebody was there between the two: \(between.why)")
    }

    /// The dates reach the last change and nothing else.
    func testEachOtherSourceKeepsItAsBefore() async throws {
        let s = try Scene(tempDir()), sessions = Sessions()
        try old(s, "one")
        _ = try await trashed(s, "one/p1/.build", proof: s.today())
        let free = try await shown(s, "one", s.today(sessions))
        XCTAssertTrue(free.offered, "\(free.why)")

        let program = CleanupOpen.used([.init(pid: 1, program: "cat", how: "file")], count: 1)
        let open = try await shown(s, "one", s.today(sessions, open: program))
        XCTAssertEqual(open.why, [.open(program)])
        XCTAssertEqual(open.judged.measure?.passedOurs, true)

        try s.put("one/new")
        for p in ["one/new", "one"] { try s.set(p, Scene.ago(20)) }
        let new = try await shown(s, "one", s.today(sessions))
        XCTAssertEqual(new.why, [.found(.untracked(try XCTUnwrap(CleanupNames(["new"]))))])
        try s.move("one/new", "bin/new")
        try s.set("one", Scene.ago(20))

        try s.set("one/file", Scene.ago(0))
        let file = try await shown(s, "one", s.today(sessions))
        XCTAssertNotNil(changed(file), "a newer file elsewhere: \(file.why)")
        XCTAssertEqual(file.judged.measure?.passedOurs, false, "the date is not older because of ours")
        try s.set("one/file", Scene.ago(20))

        sessions.work(in: s.path("one"))
        let session = try await shown(s, "one", s.today(sessions))
        guard session.why.count == 1, case .session? = session.why.first else { return XCTFail("\(session.why)") }
        XCTAssertEqual(session.judged.measure?.passedOurs, true)
    }

    func testARefusalOfGitWithTheDatesInUse() async throws {
        let s = try Scene(tempDir())
        try old(s, "one")
        _ = try await trashed(s, "one/p1/.build", proof: s.today())
        for (takes, want) in [(false, CleanupEnd.left("git ended with 128")), (true, .half("git ended with 128"))] {
            let v = try await shown(s, "one", s.today())
            XCTAssertTrue(v.offered, "\(v.why)")
            let outcome = await CleanupRemover(proof: s.today(), record: s.log, trash: { _ in nil }, gitRemove: { _, _ in
                if takes, (try? s.move("one/p1/Package.swift", "bin/taken")) == nil { return "the row failed" }
                return "git ended with 128"
            }).remove(shown: v, starts: [s.path("repo")])
            XCTAssertEqual(outcome, .ended(want, noEnd: nil), "a file was taken: \(takes)")
        }
    }

    // The rules, without a disk: a build folder went out of /Users/example/repo/p1, inode 7, one second after the start.
    private func entry(_ around: CleanupRecord.Dates? = .init(file: 7, before: [longAgo, 5], after: [began + 1, 500]),
                       path: String? = "/Users/example/repo/p1/.build", kind: String? = ".build", result: String? = "trashed") -> CleanupRecord.Entry {
        let start = Date(timeIntervalSince1970: Double(began))
        return .init(start: .init(step: .start, id: "a", time: start, path: path, kind: kind),
                     end: .init(step: .end, id: "a", time: start.addingTimeInterval(2), result: result, around: around))
    }

    /// The seconds that folder counts with when lstat says `m` and `c`.
    private func counted(_ all: [CleanupRecord.Entry], _ m: [Int] = [began + 1, 500], c: [Int]? = nil, file: UInt64 = 7,
                         path: String = "/Users/example/repo/p1", now: Int = began + 100) -> Int {
        var st = stat()
        let c = c ?? m
        guard m.count == 2, c.count == 2 else { XCTFail("no date"); return 0 }
        st.st_ino = file
        st.st_mtimespec = timespec(tv_sec: m[0], tv_nsec: m[1])
        st.st_ctimespec = timespec(tv_sec: c[0], tv_nsec: c[1])
        return CleanupRecord.Read(entries: all).ours(now: Date(timeIntervalSince1970: Double(now))).date(path, st)
    }

    func testOnlyAFolderThatFitsExactlyCountsWithTheOlderDate() {
        let t = began, long = longAgo, e = [entry()]
        XCTAssertEqual(counted(e), long)
        XCTAssertEqual(counted([]), t + 1)
        XCTAssertEqual(counted(e, [t + 1, 501]), t + 1, "somebody else, in the same second")
        XCTAssertEqual(counted(e, c: [t + 1, 501]), t + 1, "the date was put back, in the same second")
        XCTAssertEqual(counted(e, c: [t + 9, 500]), t + 1)
        XCTAssertEqual(counted(e, file: 8), t + 1, "another folder")
        XCTAssertEqual(counted(e, path: "/Users/example/repo/p2"), t + 1)
        XCTAssertEqual(counted(e, path: "/Users/example/repo"), t + 1)
        XCTAssertEqual(counted(e, path: "/Users/example/repo/p1/.build"), t + 1)
        let one = "/Users/example/caf\u{E9}", two = "/Users/example/cafe\u{301}"
        XCTAssertTrue(one == two, "the same text for String")
        XCTAssertEqual(counted([entry(path: one + "/.build")], path: one), long)
        XCTAssertEqual(counted([entry(path: one + "/.build")], path: two), t + 1, "other bytes")

        let next = entry(.init(file: 7, before: [t + 1, 500], after: [t + 2, 0]))
        for all in [[next] + e, e + [next]] { XCTAssertEqual(counted(all, [t + 2, 0]), long, "both are followed") }
        let apart = entry(.init(file: 7, before: [t + 1, 501], after: [t + 2, 0]))
        XCTAssertEqual(counted([apart] + e, [t + 2, 0]), t + 1, "somebody between the two")
        let newer = entry(.init(file: 7, before: [long + 50, 0], after: [t + 1, 500]))
        for all in [[newer] + e, e + [newer]] { XCTAssertEqual(counted(all), long + 50, "of two that say the same, the newer date") }
    }

    func testALineThatBreaksOneRuleChangesNothing() throws {
        let t = began, long = longAgo, build = "/Users/example/repo/p1/.build"
        var noEnd = entry()
        noEnd.end = nil
        for (what, e) in [("no end", noEnd), ("left", entry(result: "left")), ("no result", entry(result: nil)), ("no dates", entry(nil)),
                          ("a work copy", entry(kind: "work copy")), ("no kind", entry(kind: nil)), ("no path", entry(path: nil)),
                          ("no whole path", entry(path: String(build.dropFirst())))] {
            XCTAssertEqual(counted([e]), t + 1, what)
        }
        func dates(_ before: [Int], _ after: [Int], _ m: [Int]? = nil, now: Int = t + 100) -> Int {
            counted([entry(.init(file: 7, before: before, after: after))], m ?? after, now: now)
        }
        for bad in [[], [long], [long, 5, 5], [long, -1], [long, 1_000_000_000], [long, .max], [long, .min]] {
            XCTAssertEqual(dates(bad, [t + 1, 500]), t + 1, "before \(bad)")
        }
        for bad in [[], [t + 1], [t + 1, 500, 500], [t + 1, -1], [t + 1, 1_000_000_000]] {
            XCTAssertEqual(dates([long, 5], bad, bad.count == 2 ? bad : [t + 1, 500]), t + 1, "after \(bad)")
        }
        XCTAssertEqual(dates([t + 1, 500], [t + 1, 500]), t + 1, "not older")
        XCTAssertEqual(dates([t + 2, 0], [t + 1, 500]), t + 1, "newer")
        XCTAssertEqual(dates([long, 5], [.max, 0], now: .max), .max)
        XCTAssertEqual(dates([.min, 0], [.min, 1]), .min)
        // Within the start and the end, with a second to spare: the log has whole seconds.
        XCTAssertEqual([dates([long, 5], [t - 1, 0]), dates([long, 5], [t + 3, 0])], [long, long])
        XCTAssertEqual(dates([long, 5], [t - 2, 999_000_000]), t - 2, "before the start")
        XCTAssertEqual(dates([long, 5], [t + 3, 1_000_000]), t + 3, "after the end")
        XCTAssertEqual(dates([long, 5], [t + 1, 500], now: t + 1), t + 1, "ahead of the clock")

        // As it stands in the file: numbers of any size, a second end, a line that was cut.
        func line(_ id: String, _ around: String) -> String {
            "{\"id\":\"\(id)\",\"kind\":\".build\",\"path\":\"\(build)\",\"step\":\"start\",\"time\":\"2027-01-15T08:00:00Z\"}\n"
                + "{\"around\":\(around),\"id\":\"\(id)\",\"result\":\"trashed\",\"step\":\"end\",\"time\":\"2027-01-15T08:00:02Z\"}\n"
        }
        let good = "{\"after\":[\(t + 1),500],\"before\":[\(long),5],\"file\":7}"
        XCTAssertEqual(counted(CleanupRecord.parse(Data(line("a", good).utf8)).entries), long)
        let doubled = line("a", good) + (line("a", good.replacingOccurrences(of: "\(long)", with: "\(long + 9)")).split(separator: "\n").last ?? "")
        XCTAssertEqual(counted(CleanupRecord.parse(Data(doubled.utf8)).entries), long, "the first end counts")
        XCTAssertEqual(counted(CleanupRecord.parse(Data(line("a", good).dropLast(20).utf8)).entries), t + 1, "cut")
        for odd in ["9223372036854775807", "-9223372036854775808", "99999999999999999999", "1e400", "0.5", "null", "\"7\"", "[]"] {
            for whole in ["{\"after\":[\(odd),500],\"before\":[\(long),5],\"file\":7}", "{\"after\":[\(t + 1),\(odd)],\"before\":[\(long),5],\"file\":7}",
                          "{\"after\":[\(t + 1),500],\"before\":[\(long),\(odd)],\"file\":7}", "{\"after\":[\(t + 1),500],\"before\":[\(long),5],\"file\":\(odd)}", odd] {
                XCTAssertEqual(counted(CleanupRecord.parse(Data(line("a", whole).utf8)).entries), t + 1, whole)
            }
        }
    }

    func testOnlyFoldersCountWithTheOlderDate() async throws {
        let s = try Scene(tempDir()), long = Scene.ago(20)
        try s.put("m/file")
        try s.put("m/sub/plain")
        for p in ["m/file", "m/sub/plain", "m"] { try s.set(p, long) }
        func measured(_ p: String) async throws -> CleanupFinder.Measure {
            let d = try date(s, p), now = Date()
            XCTAssertEqual(d.m, d.c, "nothing but the making of it")
            let e = CleanupRecord.Entry(start: .init(step: .start, id: "a", time: now.addingTimeInterval(-60), path: s.path(p + "/.build"), kind: ".build"),
                                        end: .init(step: .end, id: "a", time: now, result: "trashed", around: .init(file: d.file, before: long, after: d.m)))
            return await CleanupFinder.measure(s.path("m"), ours: CleanupRecord.Read(entries: [e]).ours(now: now))
        }
        let folder = try await measured("m/sub")
        XCTAssertEqual(folder.lastChange, long.first.map { Date(timeIntervalSince1970: Double($0)) })
        XCTAssertTrue(folder.passedOurs)
        // The other way about: the folder is old and the file is the newest.
        try s.set("m/sub", long)
        try s.put("m/new")
        try s.set("m", long)
        let new = try await measured("m/new"), own = try date(s, "m/new").m
        XCTAssertEqual(new.lastChange, own.first.map { Date(timeIntervalSince1970: Double($0)) }, "a file has the date it has")
        XCTAssertFalse(new.passedOurs)
    }

    // MARK: git's word and the disk

    func testWhatGitSaysIsNotBelieved() async throws {
        let s = try Scene(tempDir()), starts = [s.path("repo")]
        for n in ["yes", "no", "went", "moan", "part", "forgot", "dated"] { try s.copy(n) }
        func remove(_ p: String, _ act: @escaping @Sendable () -> String?) async throws -> CleanupOutcome {
            let v = try await shown(s, p)
            XCTAssertTrue(v.offered, p)
            return await CleanupRemover(proof: s.proof(), record: s.log, trash: { _ in nil }, gitRemove: { _, _ in act() }).remove(shown: v, starts: starts)
        }
        let yes = try await remove("yes") { nil }
        XCTAssertEqual(yes, .ended(.left("git said it was done, but the folder is still there"), noEnd: nil))
        let no = try await remove("no") { "git ended with 128" }
        XCTAssertEqual(no, .ended(.left("git ended with 128"), noEnd: nil))
        let went = try await remove("went") { (try? s.move("went", "a1")) == nil ? "the row failed" : nil }
        XCTAssertEqual(went, .ended(.removed(note: nil), noEnd: nil))
        let moan = try await remove("moan") { (try? s.move("moan", "a2")) == nil ? "the row failed" : "git ended with 255" }
        XCTAssertEqual(moan, .ended(.removed(note: "git ended with 255"), noEnd: nil))
        let part = try await remove("part") { (try? s.move("part/file", "a3")) == nil ? "the row failed" : "git ended with 255" }
        XCTAssertEqual(part, .ended(.half("git ended with 255"), noEnd: nil))
        let forgot = try await remove("forgot") { (try? s.move("repo/.git/worktrees/forgot", "a4")) == nil ? "the row failed" : "git ended with 255" }
        XCTAssertEqual(forgot, .ended(.half("git ended with 255"), noEnd: nil), "every file is there, but git knows it no more")
        let ahead = timeval(tv_sec: 2_000_000_000, tv_usec: 0)
        let dated = try await remove("dated") { utimes(s.path("dated/file"), [ahead, ahead]) == 0 ? "git ended with 255" : "the row failed" }
        XCTAssertEqual(dated, .ended(.half("git ended with 255"), noEnd: nil), "something was done, and git names no new file")
    }

    /// A new file makes git refuse before it takes anything, and makes the measure differ. "Left" only when git itself says
    /// that no file is missing.
    func testANewFileAloneIsNotHalf() async throws {
        let s = try Scene(tempDir()), starts = [s.path("repo")]
        for n in ["new", "less", "forgot", "mute", "repo/inside"] { try s.copy(n, branch: (n as NSString).lastPathComponent) }
        let tool = try s.script("case \"$*\" in status*) [ -e \"$ROOT/quiet\" ] && exit 1;; esac\nexec \"$REAL\" \"$@\"")
        let ahead = timeval(tv_sec: 2_000_000_000, tv_usec: 0)
        func remove(_ p: String, tool: String? = nil, _ before: @escaping @Sendable () throws -> Void) async throws -> CleanupEnd {
            let v = try await shown(s, p), failed = Acts()
            XCTAssertTrue(v.offered, "\(p): \(v.why)")
            let outcome = await CleanupRemover(proof: s.proof(tool: tool), record: s.log, trash: { _ in nil }, gitRemove: { write, git in
                do { try before(); try s.put(p + "/plain") } catch { failed.add() }
                // The measure counts whole seconds: all of this in one second would look like no change.
                if utimes(s.path(p + "/plain"), [ahead, ahead]) != 0 { failed.add() }
                return await s.realGit(write, git)
            }).remove(shown: v, starts: starts)
            XCTAssertEqual(failed.count, 0, p)
            XCTAssertTrue(s.has(p + "/plain"), p)
            guard case .ended(let end, noEnd: nil) = outcome else { XCTFail("\(p): \(outcome)"); return .cannotTell("", at: nil) }
            return end
        }
        let new = try await remove("new") {}
        guard case .left(let why) = new else { return XCTFail("\(new)") }
        XCTAssertTrue(why.hasPrefix("git ended with 128: "), why)
        for f in ["file", ".gitignore", ".git"] + Scene.packages.map({ $0 + "/Package.swift" }) { XCTAssertTrue(s.has("new/" + f), f) }

        let less = try await remove("less") { try s.move("less/file", "a1") }
        guard case .half = less else { return XCTFail("\(less)") }
        let forgot = try await remove("forgot") { try s.move("repo/.git/worktrees/forgot", "a2") }
        guard case .half = forgot else { return XCTFail("\(forgot)") }
        let mute = try await remove("mute", tool: tool) { try s.put("quiet") }
        guard case .half = mute else { return XCTFail("no answer: \(mute)") }
        // Without its .git the repository around it answers, and there every file of the copy is only a new one.
        let inside = try await remove("repo/inside") { try s.move("repo/inside/.git", "a3") }
        guard case .half = inside else { return XCTFail("\(inside)") }
    }

    /// Status says nothing of a missing file git was told not to look at. Such a copy is never offered, so none of that
    /// kind can read as "left".
    func testACopyWithFilesGitDoesNotLookAtIsNoOffer() async throws {
        let s = try Scene(tempDir())
        for (n, mark) in [("assume", "--assume-unchanged"), ("skip", "--skip-worktree")] {
            try s.copy(n)
            try s.git(["update-index", mark, "file"], in: n)
            let v = try await shown(s, n)
            XCTAssertEqual(v.why, [.found(.hidden(try XCTUnwrap(CleanupNames(["file"]))))], n)
            try s.move(n + "/file", "taken-" + n)
            let said = await s.reader().ask(.status, in: s.path(n))
            XCTAssertEqual(said, .ok(Data()), n)
        }
    }

    /// "Not there" is "gone" only while the folder around it is the one it was in.
    func testWhenTheFolderAroundItWentTooItIsNotCalledRemoved() async throws {
        let s = try Scene(tempDir()), starts = [s.path("repo")]
        let why = "the folder around it is gone or another one, so it may still exist somewhere else"
        try FileManager.default.createDirectory(atPath: s.path("bin"), withIntermediateDirectories: true)
        for n in ["moved", "replaced", "only"] { try s.copy(n + "/copy", branch: n) }
        for p in ["p1", "p2"] { try s.build(p) }
        func remove(_ p: String, _ act: @escaping @Sendable () throws -> (at: String?, said: String?)) async throws -> CleanupOutcome {
            let v = try await shown(s, p)
            XCTAssertTrue(v.offered, p)
            return await CleanupRemover(proof: s.proof(), record: s.log, trash: { _ in try act().at.map { URL(fileURLWithPath: $0) } },
                                        gitRemove: { _, _ in (try? act()).map { $0.said } ?? "the row failed" }).remove(shown: v, starts: starts)
        }
        let moved = try await remove("moved/copy") { try s.move("moved", "a1"); return (nil, nil) }
        XCTAssertEqual(moved, .ended(.cannotTell(why, at: nil), noEnd: nil))
        XCTAssertTrue(s.has("a1/copy/file"), "it still exists")
        XCTAssertEqual(s.log.read().entries.first?.end?.result, "cannotTell")
        let replaced = try await remove("replaced/copy") {
            try s.move("replaced", "a2")
            try s.put("replaced/other")
            return (nil, "git ended with 255")
        }
        XCTAssertEqual(replaced, .ended(.cannotTell(why + "; git ended with 255", at: nil), noEnd: nil))
        let only = try await remove("only/copy") { try s.move("only/copy", "a3"); return (nil, nil) }
        XCTAssertEqual(only, .ended(.removed(note: nil), noEnd: nil), "the folder around it stayed")

        let built = try await remove("repo/p1/.build") { try s.move("repo/p1", "a4"); return (nil, nil) }
        XCTAssertEqual(built, .ended(.cannotTell(why, at: nil), noEnd: nil))
        let trashed = try await remove("repo/p2/.build") {
            try s.move("repo/p2/.build", "bin/p2")
            try s.move("repo/p2", "a5")
            return (s.path("bin/p2"), nil)
        }
        XCTAssertEqual(trashed, .ended(.trashed(at: s.path("bin/p2")), noEnd: nil), "it was found where the Trash said")
    }

    /// No limit, no signal and no place among the groups Prosper ends when it quits.
    func testTheRunIsLeftAlone() async throws {
        let s = try Scene(tempDir())
        try s.copy("one")
        let v = try await shown(s, "one"), write = try XCTUnwrap(CleanupWrite(v.item))
        XCTAssertEqual(write.arguments, ["worktree", "remove", "--", s.path("one")])
        let tool = try s.script("""
        echo $$ > "$ROOT/pid"; pwd -P > "$ROOT/where"
        i=0; while [ ! -e "$ROOT/go" ] && [ $i -lt 1500 ]; do i=$((i+1)); /bin/sleep 0.02; done
        /usr/bin/head -c 200000 /dev/zero | /usr/bin/tr '\\0' 'w'; exit 3
        """)
        let run = CleanupLook { await write.run(s.reader(tool)) }
        let began = await until { s.text("where").hasSuffix("\n") }
        XCTAssertTrue(began)
        let pid = try XCTUnwrap(pid_t(s.text("pid").trimmingCharacters(in: .newlines)))
        XCTAssertEqual(s.text("where"), s.path("repo/.git") + "\n", "never in the folder that goes")
        XCTAssertNil(ProcessGroups.livePGIDs.withLock { $0[pid] })
        run.cancel()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(kill(pid, 0), 0, "signal 0 is a question: a cancel ended nothing")
        try s.put("go")
        let said = await run.value
        XCTAssertEqual(said, "git ended with 3: " + String(repeating: "w", count: CleanupWrite.mostSaid))
        let ended = await write.run(s.reader(try s.script("kill -9 $$")))
        XCTAssertEqual(ended, "git was ended by signal 9")
        let none = await write.run(s.reader(s.path("bin/none")))
        XCTAssertEqual(none, "git did not start")
        XCTAssertTrue(s.has("one/file"))
    }

    func testWhichWorkCopiesGitMayBeToldAbout() {
        func item(_ path: String, _ kind: CleanupItem.Kind = .workCopy, in repo: String = "/r/.git") -> CleanupItem { CleanupItem(kind: kind, path: path, repository: repo) }
        XCTAssertNotNil(CleanupWrite(item("/w/one")))
        XCTAssertNil(CleanupWrite(item("/w/.build", .build(.swiftPM))))
        for path in ["/w/é", "/w/e\u{301}", "w/one", "--all", "", "/w/a\0b"] { XCTAssertNil(CleanupWrite(item(path)), path.debugDescription) }
        XCTAssertNil(CleanupWrite(item("/w", in: "/w/.bare")), "its own repository would go with it")
        XCTAssertNil(CleanupWrite(item("/w/one", in: "")))
    }

    func testACopyWithAnotherFormOfNameStays() async throws {
        let s = try Scene(tempDir()), acts = Acts()
        try s.git(["worktree", "add", "-q", "-b", "accent", s.path("é")], in: "repo")
        let all = await s.proof().look([s.path("repo")]).verdicts
        let v = try XCTUnwrap(all.first { $0.item.branch == "accent" })
        XCTAssertEqual(v.why, [.sessions(.nameForm)], "no offer to begin with; testWhichWorkCopiesGitMayBeToldAbout has the guard behind it")
        let outcome = await s.remover(s.proof(), acts).remove(shown: v, starts: [s.path("repo")])
        XCTAssertEqual(outcome, .refused(.notOffered))
        XCTAssertEqual(acts.count, 0)
    }

    // MARK: The real git, in the row's own folder

    func testACleanCopyGoesAndTheLogBringsItBack() async throws {
        let s = try Scene(tempDir()), starts = [s.path("repo")]
        let copies: [(String, String?)] = [("one", "one"), ("a b", "ab"), ("it's", "it's"), ("c$HOME", "c$HOME")]
        for (name, branch) in copies { try s.copy(name, branch: branch) }
        try s.git(["worktree", "add", "-q", "--detach", s.path("free")], in: "repo")
        let remover = CleanupRemover(proof: s.proof(), record: s.log, trash: { _ in nil }, gitRemove: s.realGit)
        for (name, branch) in copies + [("free", nil)] {
            let v = try await shown(s, name)
            XCTAssertTrue(v.offered, name)
            let outcome = await remover.remove(shown: v, starts: starts)
            XCTAssertEqual(outcome, .ended(.removed(note: nil), noEnd: nil), name)
            XCTAssertFalse(s.has(name))
            let commit = try XCTUnwrap(v.item.commit)
            if let branch { XCTAssertEqual(try s.git(["rev-parse", "refs/heads/" + branch], in: "repo"), commit, "branch and commits stay") }
            let back = try XCTUnwrap(s.log.read().entries.first?.start.back)
            try s.run("/bin/sh", ["-c", back], in: "home")
            XCTAssertTrue(s.has(name + "/file"), back)
            XCTAssertEqual(try s.git(["rev-parse", "HEAD"], in: name), commit)
            XCTAssertEqual(try s.git(["rev-parse", "--abbrev-ref", "HEAD"], in: name), branch ?? "HEAD")
        }
    }

    func testACopyOfABareRepository() async throws {
        let s = try Scene(tempDir())
        try s.git(["clone", "-q", "--bare", s.path("repo"), s.path("store.git")], in: "home")
        for n in ["stay", "leave"] { try s.git(["worktree", "add", "-q", "-b", n, s.path(n)], in: "store.git") }
        let v = try await shown(s, "leave", starts: ["stay"])
        XCTAssertEqual(v.item.repository, s.path("store.git"))
        let remover = CleanupRemover(proof: s.proof(), record: s.log, trash: { _ in nil }, gitRemove: s.realGit)
        let outcome = await remover.remove(shown: v, starts: [s.path("stay")])
        XCTAssertEqual(outcome, .ended(.removed(note: nil), noEnd: nil))
        XCTAssertTrue(s.has("stay/file"))
    }

    /// The repository says that untracked files are not to be shown: the look sees them, and git, asked alone, does too.
    func testAHiddenNewFileKeepsTheCopyTwice() async throws {
        let s = try Scene(tempDir()), acts = Acts()
        try s.git(["config", "status.showUntrackedFiles", "no"], in: "repo")
        try s.copy("one")
        let v = try await shown(s, "one"), write = try XCTUnwrap(CleanupWrite(v.item))
        try s.put("one/new")
        let ours = await s.remover(s.proof(), acts).remove(shown: v, starts: [s.path("repo")])
        XCTAssertEqual(ours, .kept([.found(.untracked(try XCTUnwrap(CleanupNames(["new"]))))]))
        XCTAssertEqual(acts.count, 0)
        let asked = await write.git(s.reader()), ready = try XCTUnwrap(asked)
        let said = await s.realGit(write, ready)
        XCTAssertEqual(said?.hasPrefix("git ended with 128: "), true, said ?? "it took it")
        XCTAssertTrue(s.has("one/new"))
    }

    func testNoProgramOfTheRepositoryRuns() async throws {
        let s = try Scene(tempDir())
        try s.copy("one")
        let program = try s.script("echo \"$0\" >> \"$ROOT/ran\"; cat")
        try s.put("repo/hooks/none")
        for hook in ["post-checkout", "post-index-change", "reference-transaction"] {
            try FileManager.default.copyItem(atPath: program, toPath: s.path("repo/hooks/" + hook))
        }
        try s.git(["config", "core.hooksPath", s.path("repo/hooks")], in: "repo")
        try s.git(["config", "core.fsmonitor", program], in: "repo")
        try s.git(["config", "filter.z.clean", program], in: "repo")
        try s.put("repo/.git/info/attributes", "* filter=z\n")
        let v = try await shown(s, "one")
        XCTAssertTrue(v.offered, "\(v.why)")
        // An index that has to be read against the files again.
        XCTAssertEqual(utimes(s.path("one/file"), [timeval(tv_sec: 1_700_000_000, tv_usec: 0), timeval(tv_sec: 1_700_000_000, tv_usec: 0)]), 0)
        let again = try await shown(s, "one")
        let outcome = await CleanupRemover(proof: s.proof(), record: s.log, trash: { _ in nil }, gitRemove: s.realGit).remove(shown: again, starts: [s.path("repo")])
        XCTAssertEqual(outcome, .ended(.removed(note: nil), noEnd: nil))
        XCTAssertFalse(s.has("ran"), s.text("ran"))
        try s.git(["status"], in: "repo")
        XCTAssertTrue(s.has("ran"), "asked without our settings it does run")
    }

    // MARK: What a test process has, and the text

    func testATestProcessHasNoneOfTheRealOnes() async throws {
        XCTAssertNil(CleanupRecord.standard.file)
        XCTAssertNotNil(CleanupRecord.standard.add(.init(step: .start, id: "a", time: Date())))
        XCTAssertThrowsError(try CleanupRemover.toTheTrash(URL(fileURLWithPath: "/nowhere/prosper-none")))
        let write = try XCTUnwrap(CleanupWrite(CleanupItem(kind: .workCopy, path: "/nowhere/prosper-none", repository: "/nowhere/none.git")))
        let said = await CleanupRemover.byGit(write, CleanupGit(tool: "/nowhere/git"))
        XCTAssertEqual(said, "a test process has no git that removes")
        XCTAssertNil(CleanupRemover().proof.finder.git)
    }

    func testTheTextHasOneWayEach() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperApp/AgentCleanup")
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".swift") }
        var all = "", new = ""
        for f in files {
            let text = try String(contentsOf: folder.appendingPathComponent(f), encoding: .utf8)
            all += text
            if ["CleanupWrite.swift", "CleanupRecord.swift", "CleanupRemover.swift"].contains(f) { new += text }
        }
        XCTAssertFalse(new.isEmpty)
        for word in ["--force", "\"-f\"", "prune", "removeItem", "unlink", "rmdir", "\"rm\"", "/bin/rm", "killGroup", "terminate()", "SIGTERM"] {
            XCTAssertFalse(new.contains(word), word)
        }
        for once in ["trashItem", "[\"worktree\", \"remove\"", "\"remove\""] {
            XCTAssertEqual(all.components(separatedBy: once).count, 2, once)
        }
        XCTAssertEqual(new.components(separatedBy: "Process()").count, 2)
        XCTAssertFalse(new.contains("waitUntilExit"), "it does not always come back; isRunning is asked instead")
        for f in files where f != "CleanupRemover.swift" {
            let calls = try String(contentsOf: folder.appendingPathComponent(f), encoding: .utf8).components(separatedBy: "CleanupRemover(").count - 1
            XCTAssertEqual(calls, f == "CleanupModel.swift" ? 1 : 0, "the model alone calls it, in one place: \(f)")
        }
    }
}
