import Darwin
import Foundation
@testable import ProsperApp
import ProsperEngineKernel
import XCTest

/// #2907: every repository here is made in the row's own folder, by the real git with none of the person's settings.
/// The rows of "foreign signer" do not exist: this piece loads no code.
private struct Scratch {
    let root: String
    let tool: String
    static let quiet = ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]

    init(_ dir: URL) throws {
        root = try XCTUnwrap(CleanupFinder.realPath(dir.path))
        tool = try CleanupGit.find() ?? { throw XCTSkip("no developer tools here") }()
        try mkdir("home")
    }

    func path(_ p: String) -> String { root + "/" + p }
    func mkdir(_ p: String) throws { try FileManager.default.createDirectory(atPath: path(p), withIntermediateDirectories: true) }
    func put(_ p: String, _ text: String = "x\n") throws {
        try mkdir((p as NSString).deletingLastPathComponent)
        try Data(text.utf8).write(to: URL(fileURLWithPath: path(p)))
    }

    @discardableResult
    func git(_ args: [String], in folder: String, env: [String: String] = [:], fails: Bool = false) throws -> String {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.currentDirectoryURL = URL(fileURLWithPath: path(folder))
        p.environment = ["PATH": "/usr/bin:/bin", "HOME": path("home"), "GIT_AUTHOR_NAME": "a", "GIT_AUTHOR_EMAIL": "a@example.com",
                         "GIT_COMMITTER_NAME": "a", "GIT_COMMITTER_EMAIL": "a@example.com", "GIT_ALLOW_PROTOCOL": "file"]
            .merging(Self.quiet) { $1 }.merging(env) { $1 }
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try p.run()
        let d = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        if !fails { XCTAssertEqual(p.terminationStatus, 0, "git \(args)") }
        return String(decoding: d, as: UTF8.self).trimmingCharacters(in: .newlines)
    }

    func repository(_ name: String = "repo") throws {
        try mkdir(name)
        try git(["init", "-q", "-b", "main"], in: name)
        try put(name + "/.gitignore", ".env\n.build/\ntarget/\nkept/\n")
        try put(name + "/file")
        try put(name + "/Package.swift")
        try put(name + "/Cargo.toml")
        try git(["add", "."], in: name)
        try git(["commit", "-qm", "one"], in: name)
    }

    func copy(_ name: String, of repo: String = "repo") throws {
        try git(["worktree", "add", "-q", "-b", name.filter(\.isLetter), path(name)], in: repo)
    }

    func swiftBuild(_ folder: String) throws { try put(folder + "/.build/workspace-state.json", "{}") }

    func finder(tool other: String? = nil, limit: TimeInterval = 10, own: [String] = [], mounts: [String]? = [],
                place: @escaping @Sendable (String) -> CleanupKept? = { _ in nil }) -> CleanupFinder {
        CleanupFinder(git: CleanupGit(tool: other ?? tool, limit: limit, extra: Self.quiet), home: path("home"), own: own,
                      disk: CleanupDisk(place: place, mounts: { mounts }))
    }

    /// A program that stands in for git. Its text runs under /bin/sh; `$REAL` is the real one.
    func program(_ text: String) throws -> String {
        let name = "bin/git-\(UUID().uuidString.prefix(8))"
        try put(name, "#!/bin/sh\nREAL='\(tool)'\nPIDS='\(path("pids"))'\n\(text)\n")
        XCTAssertEqual(chmod(path(name), 0o755), 0)
        return path(name)
    }

    var pids: [pid_t] {
        ((try? String(contentsOfFile: path("pids"), encoding: .utf8)) ?? "").split(separator: "\n").compactMap { pid_t($0) }
    }

    /// Every file under the root with what a change would alter.
    func snapshot() -> [String: String] {
        var all: [String: String] = [:]
        for case let p as String in FileManager.default.enumerator(atPath: root) ?? .init() {
            var st = stat()
            lstat(path(p), &st)
            all[p] = "\(st.st_ino) \(st.st_size) \(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec) \(st.st_mode)"
        }
        return all
    }
}

private extension CleanupFound {
    func item(_ path: String) -> CleanupItem? { items.first { $0.path == path } }
    func kept(_ path: String) -> [CleanupKept]? { item(path)?.kept }
}

private func names(_ n: String...) -> CleanupNames { CleanupNames(n)! }

private func allGone(_ pids: [pid_t]) async -> Bool {
    for _ in 0..<150 {
        if pids.allSatisfy({ kill($0, 0) != 0 }) { return true }   // signal 0: a question, nothing is sent
        try? await Task.sleep(for: .milliseconds(20))
    }
    return false
}

final class CleanupFinderTests: XCTestCase {
    func testACleanCopyIsFoundWithNothingAgainstIt() async throws {
        let s = try Scratch(tempDir())
        try s.repository()
        try s.copy("one")
        let found = await s.finder().find([s.path("repo")])
        XCTAssertEqual(found.kept(s.path("repo")), [.mainCopy])
        let item = try XCTUnwrap(found.item(s.path("one")))
        XCTAssertEqual(item.kept, [])
        XCTAssertEqual(item.kind, .workCopy)
        XCTAssertEqual(item.branch, "one")
        XCTAssertEqual(item.commit, try s.git(["rev-parse", "HEAD"], in: "one"))
        XCTAssertEqual(item.repository, s.path("repo/.git"))
        var st = stat()
        XCTAssertEqual(lstat(s.path("one"), &st), 0)
        XCTAssertEqual(item.seen, CleanupSeen(real: s.path("one"), disk: st.st_dev, file: st.st_ino))
        XCTAssertFalse(found.stopped)
        XCTAssertEqual(found.skipped, [:])
    }

    func testWhatGitWouldNotRefuseKeepsACopy() async throws {
        let s = try Scratch(tempDir())
        try s.repository()
        for n in ["env", "new", "assume", "skip", "changed"] { try s.copy(n) }
        try s.git(["config", "status.showUntrackedFiles", "no"], in: "repo")
        try s.put("env/.env", "secret")
        try s.put("new/notes.txt")
        try s.git(["update-index", "--assume-unchanged", "file"], in: "assume")
        try s.put("assume/file", "other\n")
        try s.git(["update-index", "--skip-worktree", "file"], in: "skip")
        try s.put("skip/file", "other\n")
        try s.put("changed/file", "longer than before\n")
        let found = await s.finder().find([s.path("repo")])
        XCTAssertEqual(found.kept(s.path("env")), [.ignored(names(".env"))])
        XCTAssertEqual(found.kept(s.path("new")), [.untracked(names("notes.txt"))])
        XCTAssertEqual(found.kept(s.path("assume")), [.hidden(names("file"))])
        XCTAssertEqual(found.kept(s.path("skip")), [.hidden(names("file"))])
        XCTAssertEqual(found.kept(s.path("changed")), [.changed(names("file"))])
    }

    func testLockedDetachedAndHalfDoneCopies() async throws {
        let s = try Scratch(tempDir())
        try s.repository()
        for n in ["locked", "rebase", "index"] { try s.copy(n) }
        try s.git(["worktree", "lock", "--reason", "why\nnot", s.path("locked")], in: "repo")
        for n in ["detached", "own"] { try s.git(["worktree", "add", "-q", "--detach", s.path(n)], in: "repo") }
        try s.git(["commit", "-q", "--allow-empty", "-m", "own"], in: "own")
        // Stopped at "edit": the tree is clean, and git's own remove would not refuse it.
        try s.git(["commit", "-q", "--allow-empty", "-m", "two"], in: "rebase")
        try s.git(["rebase", "-q", "-i", "--keep-empty", "HEAD~1"], in: "rebase", env: ["GIT_SEQUENCE_EDITOR": "/usr/bin/sed -i '' 's/^pick/edit/'"])
        XCTAssertEqual(try s.git(["status", "--porcelain"], in: "rebase"), "")
        try s.put("repo/.git/worktrees/index/index.lock", "")
        let found = await s.finder().find([s.path("repo")])
        XCTAssertEqual(found.kept(s.path("locked")), [.locked("why\nnot")])
        XCTAssertEqual(found.kept(s.path("detached")), [])
        XCTAssertNil(found.item(s.path("detached"))?.branch)
        XCTAssertEqual(found.kept(s.path("own")), [.commitsOnNoBranch])
        XCTAssertEqual(found.kept(s.path("rebase")), [.halfDone("rebase-merge")])
        XCTAssertEqual(found.kept(s.path("index")), [.halfDone("index.lock")])
    }

    func testSubmodulesKeepACopy() async throws {
        let s = try Scratch(tempDir())
        try s.repository()
        try s.repository("part")
        try s.git(["-c", "protocol.file.allow=always", "submodule", "--quiet", "add", s.path("part"), "part"], in: "repo")
        try s.git(["commit", "-qm", "part"], in: "repo")
        try s.copy("filled")
        try s.copy("empty")
        try s.git(["-c", "protocol.file.allow=always", "submodule", "--quiet", "update", "--init"], in: "filled")
        let found = await s.finder().find([s.path("repo")])
        XCTAssertEqual(found.kept(s.path("filled")), [.submodules(names("part"))])
        XCTAssertEqual(found.kept(s.path("empty")), [])
    }

    func testBuildFoldersNeedEveryMark() async throws {
        let s = try Scratch(tempDir())
        try s.repository()
        for n in ["good", "bare", "seen", "tracked", "linked"] { try s.copy(n) }
        try s.swiftBuild("good")
        try s.put("good/target/CACHEDIR.TAG")
        try s.put("good/target/.rustc_info.json")
        try s.mkdir("bare/.build")
        try s.put("bare/target/CACHEDIR.TAG")
        try s.swiftBuild("seen")
        try s.put("seen/.gitignore", "target/\n")
        try s.swiftBuild("tracked")
        try s.git(["add", "-f", ".build/workspace-state.json"], in: "tracked")
        try s.swiftBuild("elsewhere")
        XCTAssertEqual(symlink(s.path("elsewhere/.build"), s.path("linked/.build")), 0)
        let found = await s.finder().find([s.path("repo")])
        XCTAssertEqual(found.kept(s.path("good/.build")), [])
        XCTAssertEqual(found.item(s.path("good/.build"))?.kind, .build(.swiftPM))
        XCTAssertEqual(found.kept(s.path("good/target")), [])
        XCTAssertEqual(found.item(s.path("good/target"))?.kind, .build(.cargo))
        // The copy waits for its build folders, and has nothing else against it.
        XCTAssertEqual(found.kept(s.path("good")), [.holdsItem(s.path("good/.build")), .holdsItem(s.path("good/target"))])
        XCTAssertEqual(found.kept(s.path("bare/.build")), [.marksMissing(["workspace-state.json"])])
        XCTAssertEqual(found.kept(s.path("bare/target")), [.marksMissing([".rustc_info.json"])])
        XCTAssertEqual(found.kept(s.path("bare")), [.ignored(names(".build/", "target/"))])
        XCTAssertEqual(found.kept(s.path("seen/.build")), [.notIgnored])
        XCTAssertTrue(found.kept(s.path("tracked/.build"))?.contains(.trackedInside) == true)
        XCTAssertEqual(found.kept(s.path("linked/.build")), [.link])
        XCTAssertNil(found.item(s.path("repo/.build")))
    }

    func testTheMainCopysBuildFolderIsFound() async throws {
        let s = try Scratch(tempDir())
        try s.repository()
        try s.swiftBuild("repo")
        let found = await s.finder().find([s.path("repo")])
        XCTAssertEqual(found.kept(s.path("repo/.build")), [])
        XCTAssertEqual(found.kept(s.path("repo")), [.mainCopy])
    }

    func testARepositoryOrACopyInsideKeepsWhatHoldsIt() async throws {
        let s = try Scratch(tempDir())
        try s.repository()
        for n in ["new", "ignored", "outer", "build"] { try s.copy(n) }
        try s.repository("new/inner")
        try s.repository("ignored/kept")
        try s.copy("outer/kept/copy")
        try s.swiftBuild("build")
        try s.git(["worktree", "add", "-q", "-b", "deep", s.path("build/.build/deep")], in: "repo")
        let found = await s.finder().find([s.path("repo")])
        XCTAssertTrue(found.kept(s.path("new"))?.contains(.holdsRepository(s.path("new/inner"))) == true)
        XCTAssertTrue(found.kept(s.path("ignored"))?.contains(.holdsRepository(s.path("ignored/kept"))) == true)
        XCTAssertTrue(found.kept(s.path("outer"))?.contains(.holdsRepository(s.path("outer/kept/copy"))) == true)
        XCTAssertEqual(found.kept(s.path("outer/kept/copy")), [])
        XCTAssertEqual(found.kept(s.path("build/.build")), [.holdsRepository(s.path("build/.build/deep"))])
    }

    func testLinksGoneFoldersAndBrokenPairs() async throws {
        let s = try Scratch(tempDir())
        try s.repository()
        for n in ["gone", "linked", "deep/under", "stranger"] { try s.copy(n) }
        let fm = FileManager.default
        try fm.moveItem(atPath: s.path("gone"), toPath: s.path("gone2"))
        try fm.moveItem(atPath: s.path("linked"), toPath: s.path("linked2"))
        XCTAssertEqual(symlink(s.path("linked2"), s.path("linked")), 0)
        try fm.moveItem(atPath: s.path("deep"), toPath: s.path("deep2"))
        XCTAssertEqual(symlink(s.path("deep2"), s.path("deep")), 0)
        try s.put("stranger/.git", "gitdir: \(s.path("repo/.git/worktrees/gone"))\n")
        let found = await s.finder().find([s.path("repo")])
        XCTAssertEqual(found.kept(s.path("gone")), [.gone])
        XCTAssertTrue(found.item(s.path("gone"))?.seen == nil)
        XCTAssertEqual(found.kept(s.path("linked")), [.link])
        XCTAssertEqual(found.kept(s.path("deep/under")), [.link])
        XCTAssertEqual(found.kept(s.path("stranger")), [.notMutual])
    }

    func testOddNamesAndTwoCopiesOfOneBranch() async throws {
        let s = try Scratch(tempDir())
        try s.repository("a repo\nof two lines")
        let repo = "a repo\nof two lines"
        try s.copy("with space", of: repo)
        try s.copy("new\nline", of: repo)
        try s.git(["worktree", "add", "-q", "--force", s.path("again"), "withspace"], in: repo)
        try s.copy("raw", of: repo)
        // APFS takes no such name, but git's own record can hold one.
        let record = Data((s.root + "/r").utf8) + Data([0xff]) + Data("w/.git\n".utf8)
        try record.write(to: URL(fileURLWithPath: s.path(repo + "/.git/worktrees/raw/gitdir")))
        let found = await s.finder().find([s.path(repo)])
        XCTAssertEqual(found.kept(s.path("with space")), [])
        XCTAssertEqual(found.kept(s.path("new\nline")), [])
        XCTAssertEqual(found.kept(s.path("again")), [])
        XCTAssertEqual(found.item(s.path("again"))?.branch, "withspace")
        XCTAssertEqual(found.item(s.path("with space"))?.branch, "withspace")
        XCTAssertEqual(found.items.filter { $0.kept == [.unreadableName] }.count, 1)
        XCTAssertEqual(found.items.count, 5)
    }

    func testStartFoldersDisksAndOwnFolder() async throws {
        let s = try Scratch(tempDir())
        try s.repository()
        for n in ["start", "mount", "holder", "own"] { try s.copy(n) }
        try s.mkdir("start/sub")
        let f = s.finder(own: [s.path("own/Prosper.app")], mounts: ["/", s.path("mount"), s.path("holder/disk")])
        let found = await f.find([s.path("start/sub"), s.path("start"), s.path("repo")])
        XCTAssertEqual(found.kept(s.path("start")), [.startFolder])
        XCTAssertEqual(found.kept(s.path("mount")), [.mountPoint])
        XCTAssertEqual(found.kept(s.path("holder")), [.diskInside(s.path("holder/disk"))])
        XCTAssertEqual(found.kept(s.path("own")), [.prosper])
        XCTAssertEqual(found.items.count, 5, "three starts of one repository list it once")
        let blind = await s.finder(mounts: nil).find([s.path("repo")])
        XCTAssertEqual(blind.kept(s.path("mount")), [.cannotTell("the list of disks could not be read")])
        let away = await s.finder(place: { $0.hasSuffix("/mount") ? .networkDisk : nil }).find([s.path("repo")])
        XCTAssertEqual(away.kept(s.path("mount")), [.networkDisk])
    }

    func testPlacesThatAreNeverSearched() async throws {
        let s = try Scratch(tempDir())
        let asked = Asked()
        let f = s.finder(place: { asked.add($0); return nil })
        let home = s.path("home")
        let found = await f.find([home, s.root, "/", home + "/Library/x", home + "/.claude", home + "/.CODEX/y", home + "/.config/z"])
        XCTAssertEqual(found.skipped, [home: .homeOrAbove, s.root: .homeOrAbove, "/": .homeOrAbove,
                                       home + "/Library/x": .privateFolder("Library"), home + "/.claude": .privateFolder(".claude"),
                                       home + "/.CODEX/y": .privateFolder(".codex"), home + "/.config/z": .privateFolder(".config")])
        XCTAssertEqual(asked.all, [], "known by name, so the folder is not touched")
        // A copy in such a place is an answer too, and so is a link that leads there.
        try s.repository()
        try s.git(["worktree", "add", "-q", "-b", "hid", home + "/.config/hid"], in: "repo")
        XCTAssertEqual(symlink(home + "/.config", s.path("way")), 0)
        let more = await s.finder().find([s.path("repo"), s.path("way"), s.path("nothing"), "relative"])
        XCTAssertEqual(more.kept(home + "/.config/hid"), [.privateFolder(".config")])
        XCTAssertEqual(more.skipped, [s.path("way"): .privateFolder(".config"), s.path("nothing"): .gone,
                                      "relative": .cannotTell("not a full path")])
    }

    func testAHomeThatIsARepositoryIsNotSearched() async throws {
        let s = try Scratch(tempDir())
        try s.repository("home")
        try s.mkdir("home/work")
        try s.mkdir("plain")
        let found = await s.finder().find([s.path("home/work"), s.path("plain")])
        XCTAssertEqual(found.skipped[s.path("home/work")], .homeOrAbove)
        XCTAssertEqual(found.items, [])
        // Only meaningful where the scratch folder itself is in no repository, which is what the row makes sure of.
        XCTAssertEqual(found.skipped[s.path("plain")], .notARepository)
    }

    func testTheRealDiskAnswers() throws {
        let mounts = try XCTUnwrap(CleanupDisk.real.mounts())
        XCTAssertTrue(mounts.contains("/"))
        XCTAssertEqual(CleanupDisk.real.place(tempDir().path + "/none"), .cannotTell("the disk did not answer"))
    }

    /// The whole look alters nothing and starts none of the programs the repository names.
    func testALookOnlyReads() async throws {
        let s = try Scratch(tempDir())
        try s.repository()
        try s.put("repo/.gitattributes", "file filter=mark\n")
        try s.git(["add", "."], in: "repo")
        try s.git(["commit", "-qm", "attributes"], in: "repo")
        try s.copy("one")
        try s.swiftBuild("one")
        let mark = try s.program("echo ran >> '\(s.path("ran"))'; cat")
        for hook in ["post-index-change", "post-checkout"] {
            try FileManager.default.copyItem(atPath: mark, toPath: s.path("repo/.git/hooks/" + hook))
        }
        try s.git(["config", "core.fsmonitor", mark], in: "repo")
        try s.git(["config", "filter.mark.clean", mark], in: "repo")
        try s.git(["config", "filter.mark.required", "true"], in: "repo")
        try s.put("one/file")   // the same text at a new time: git has to compare it
        let before = s.snapshot()
        let found = await s.finder().find([s.path("repo"), s.path("one")])
        XCTAssertEqual(found.kept(s.path("one")), [.startFolder, .holdsItem(s.path("one/.build"))])
        XCTAssertEqual(s.snapshot(), before)
        XCTAssertNil(before["ran"])
    }

    // MARK: Stopped, slow and failing

    func testNoGitIsSaid() async throws {
        let f = CleanupFinder(git: nil, home: "/Users/example")
        let found = await f.find(["/Users/example/api"])
        XCTAssertEqual(found, CleanupFound(skipped: ["/Users/example/api": .gitMissing]))
    }

    func testAFailureHalfWayKeepsTheCopy() async throws {
        let s = try Scratch(tempDir())
        try s.repository()
        try s.copy("one")
        try s.swiftBuild("one")
        let rows: [(String, [CleanupKept])] = [("status", []), ("ls-files", []), ("--literal-pathspecs", [.cannotTell("git ended with 3")]),
                                               ("check-ignore", [.cannotTell("git ended with 3")])]
        for (word, build) in rows {
            let tool = try s.program("[ \"$1\" = \(word) ] && exit 3\nexec \"$REAL\" \"$@\"")
            let found = await s.finder(tool: tool).find([s.path("repo")])
            XCTAssertEqual(found.kept(s.path("one/.build")), build, word)
            XCTAssertFalse(found.kept(s.path("one"))?.isEmpty ?? true, word)
            if word == "status" { XCTAssertEqual(found.kept(s.path("one")), [.cannotTell("git's status could not be read")]) }
        }
    }

    func testGitThatEndsEarlyIsNotAnEmptyAnswer() async throws {
        let s = try Scratch(tempDir())
        try s.repository()
        try s.copy("one")
        let silent = await s.finder(tool: try s.program("exit 0")).find([s.path("repo")])
        XCTAssertEqual(silent, CleanupFound(skipped: [s.path("repo"): .cannotTell("git gave no path")]))
        let cut = try s.program("[ \"$1\" = worktree ] && { \"$REAL\" \"$@\" | /usr/bin/head -c 90; exit 0; }\nexec \"$REAL\" \"$@\"")
        let half = await s.finder(tool: cut).find([s.path("repo")])
        XCTAssertEqual(half, CleanupFound(skipped: [s.path("repo"): .cannotTell("git's list of work copies could not be read")]))
    }

    func testALookThatIsStoppedSaysSoAndLeavesNoProcess() async throws {
        let s = try Scratch(tempDir())
        try s.repository()
        try s.copy("one")
        let tool = try s.program("[ \"$1\" = status ] || exec \"$REAL\" \"$@\"\necho $$ >> \"$PIDS\"; sleep 60 & echo $! >> \"$PIDS\"; wait")
        let f = s.finder(tool: tool, limit: 60), start = s.path("repo")
        let look = CleanupLook { await f.find([start]) }
        for _ in 0..<500 where s.pids.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(s.pids.count, 2)
        look.cancel()
        let found = await look.value
        XCTAssertTrue(found.stopped)
        XCTAssertNil(found.item(s.path("one")), "a copy looked at by half is not an answer")
        XCTAssertEqual(found.skipped, [:])
        let gone = await allGone(s.pids)
        XCTAssertTrue(gone)
    }

    func testADroppedOwnerEndsTheLook() async throws {
        let s = try Scratch(tempDir())
        try s.repository()
        let tool = try s.program("echo $$ >> \"$PIDS\"; exec sleep 60")
        let f = s.finder(tool: tool, limit: 60), start = s.path("repo")
        var look: CleanupLook<CleanupFound>? = CleanupLook { await f.find([start]) }
        for _ in 0..<500 where s.pids.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(s.pids.count, 1)
        XCTAssertNotNil(look)
        look = nil
        let gone = await allGone(s.pids)
        XCTAssertTrue(gone)
    }

    // MARK: Size and last change

    func testMeasure() async throws {
        let s = try Scratch(tempDir())
        try s.put("m/a", String(repeating: "a", count: 100_000))
        try s.put("out/big", String(repeating: "b", count: 900_000))
        let one = await CleanupFinder.measure(s.path("m"))
        XCTAssertGreaterThanOrEqual(one.bytes, 100_000)
        XCTAssertEqual(link(s.path("m/a"), s.path("m/again")), 0)
        XCTAssertEqual(symlink(s.path("out"), s.path("m/way")), 0)
        let two = await CleanupFinder.measure(s.path("m"))
        XCTAssertLessThan(two.bytes, one.bytes + 50_000, "a second name and a link add no file")
        XCTAssertFalse(two.atLeast)
        XCTAssertNil(two.repository)
        let day = Date(timeIntervalSince1970: 2_000_000_000)
        try FileManager.default.setAttributes([.modificationDate: day], ofItemAtPath: s.path("m/a"))
        let three = await CleanupFinder.measure(s.path("m"))
        XCTAssertEqual(three.lastChange, day)
        let none = await CleanupFinder.measure(s.path("none"))
        XCTAssertTrue(none.atLeast)
        XCTAssertNil(none.lastChange)
    }

    func testMeasureStopsWithAtLeast() async throws {
        let s = try Scratch(tempDir())
        for i in 0..<20 { try s.put("m/\(i)", String(repeating: "a", count: 10_000)) }
        let all = CleanupFinder.add(s.path("m")) { false }
        XCTAssertFalse(all.atLeast)
        var asked = 0
        let some = CleanupFinder.add(s.path("m")) { asked += 1; return asked > 10 }
        XCTAssertTrue(some.atLeast)
        XCTAssertGreaterThan(some.bytes, 0)
        XCTAssertLessThan(some.bytes, all.bytes)
        let path = s.path("m")
        let none = await Task { () -> CleanupFinder.Measure in
            withUnsafeCurrentTask { $0?.cancel() }
            return await CleanupFinder.measure(path)
        }.value
        XCTAssertEqual(none, CleanupFinder.Measure(atLeast: true))
    }

    func testMeasureNamesARepositoryInside() throws {
        let s = try Scratch(tempDir())
        try s.put("copy/.git", "gitdir: x")
        try s.put("copy/.build/checkouts/lib/.git/HEAD")
        XCTAssertNil(CleanupFinder.add(s.path("copy/.build")) { false }.repository)
        XCTAssertEqual(CleanupFinder.add(s.path("copy")) { false }.repository, s.path("copy/.build/checkouts/lib"))
        try s.put("copy/.build/mine/.git/HEAD")
        XCTAssertEqual(CleanupFinder.add(s.path("copy/.build")) { false }.repository, s.path("copy/.build/mine"))
    }

    private final class Asked: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [String] = []
        func add(_ s: String) { lock.withLock { seen.append(s) } }
        var all: [String] { lock.withLock { seen } }
    }
}

final class CleanupGitTests: XCTestCase {
    func testTheToolIsFoundWithoutTheStub() {
        var asked: [String] = []
        XCTAssertNil(CleanupGit.find(link: { _ in nil }, runs: { asked.append($0); return false }))
        XCTAssertEqual(asked, ["/Applications/Xcode.app/Contents/Developer/usr/bin/git", "/Library/Developer/CommandLineTools/usr/bin/git"])
        XCTAssertEqual(CleanupGit.find(link: { $0 == "/var/db/xcode_select_link" ? "/Applications/Other.app/Contents/Developer" : nil },
                                       runs: { _ in true }), "/Applications/Other.app/Contents/Developer/usr/bin/git")
        XCTAssertEqual(CleanupGit.find(link: { _ in "relative" }, runs: { $0.hasPrefix("/Library") }),
                       "/Library/Developer/CommandLineTools/usr/bin/git")
    }

    func testTooSlowTooMuchAndMissing() async throws {
        let s = try Scratch(tempDir())
        let slow = try s.program("trap '' TERM\necho $$ >> \"$PIDS\"; sleep 60 & echo $! >> \"$PIDS\"; wait; sleep 60")
        let began = Date()
        let late = await CleanupGit(tool: slow, limit: 5).ask(.status, in: s.root)   // a new program can take over 0.5 s to begin
        XCTAssertEqual(late, .failed("git was too slow"))
        XCTAssertLessThan(Date().timeIntervalSince(began), 20)
        XCTAssertEqual(s.pids.count, 2)
        let gone = await allGone(s.pids)
        XCTAssertTrue(gone)
        var small = CleanupGit(tool: try s.program("exec yes"))
        small.cap = 100_000
        let much = await small.ask(.status, in: s.root)
        XCTAssertEqual(much, .failed("git said too much"))
        let none = await CleanupGit(tool: s.path("none")).ask(.status, in: s.root)
        XCTAssertEqual(none, .failed("git did not start"))
        let ended = await CleanupGit(tool: try s.program("kill -9 $$")).ask(.status, in: s.root)
        XCTAssertEqual(ended, .failed("git was ended"))
    }

    /// Stopped before, while and after git starts: nothing is left, whichever came first.
    func testStopDuringTheStart() async throws {
        let s = try Scratch(tempDir())
        let git = CleanupGit(tool: try s.program("echo $$ >> \"$PIDS\"; exec sleep 60"), limit: 60), root = s.root
        let before = await Task { () -> CleanupGit.Answer in
            withUnsafeCurrentTask { $0?.cancel() }
            return await git.ask(.status, in: root)
        }.value
        XCTAssertEqual(before, .failed("stopped"))
        XCTAssertEqual(s.pids, [], "cancelled first, so git was never started")
        for wait in [0, 1, 2, 4, 8, 16, 32] {
            let t = Task.detached { await git.ask(.status, in: root) }
            try await Task.sleep(for: .milliseconds(wait))
            t.cancel()
            let answer = await t.value
            XCTAssertEqual(answer, .failed("stopped"))
        }
        let gone = await allGone(s.pids)
        XCTAssertTrue(gone)
    }

    func testExitOneIsAnAnswerForTwoReadsOnly() async throws {
        let s = try Scratch(tempDir())
        let git = CleanupGit(tool: try s.program("exit 1"))
        let build = try XCTUnwrap(CleanupInside(".build"))
        let ignored = await git.ask(.ignored(build), in: s.root), filters = await git.ask(.filters, in: s.root)
        XCTAssertEqual(ignored, .no)
        XCTAssertEqual(filters, .no)
        let status = await git.ask(.status, in: s.root)
        XCTAssertEqual(status, .failed("git ended with 1"))
    }

    func testTheEnvironmentIsFixedAndFiltersAreBlanked() {
        let git = CleanupGit(tool: "/x").withoutFilters(Data("filter.a=b.clean\0filter.a=b.required\0".utf8))
        let e = git.environment
        XCTAssertEqual(e["GIT_CONFIG_COUNT"], "4")
        XCTAssertEqual((0..<4).map { "\(e["GIT_CONFIG_KEY_\($0)"] ?? "")>\(e["GIT_CONFIG_VALUE_\($0)"] ?? "-")" },
                       ["core.hooksPath>/dev/null", "core.fsmonitor>false", "filter.a=b.clean>", "filter.a=b.required>false"])
        XCTAssertEqual(e["GIT_OPTIONAL_LOCKS"], "0")
        XCTAssertEqual(e["GIT_TERMINAL_PROMPT"], "0")
        XCTAssertEqual(e["GIT_NO_LAZY_FETCH"], "1")
        XCTAssertEqual(e["GIT_PAGER"], "cat")
        XCTAssertNil(e["GIT_DIR"])
    }

    func testTextThatIsNotWholeIsRefused() {
        XCTAssertNil(CleanupCopy.parse(Data()))
        XCTAssertNil(CleanupCopy.parse(Data("worktree /a\0HEAD 00\0".utf8)))
        XCTAssertNil(CleanupCopy.parse(Data("HEAD 00\0\0".utf8)))
        XCTAssertEqual(CleanupCopy.parse(Data("worktree /a\0bare\0\0".utf8)), [CleanupCopy(path: "/a", shown: "/a", bare: true)])
        XCTAssertNil(CleanupStatus.parse(Data("?? a".utf8)))
        XCTAssertNil(CleanupStatus.parse(Data("??\0".utf8)))
        XCTAssertEqual(CleanupStatus.parse(Data()), CleanupStatus())
        XCTAssertNil(CleanupFiles.parse(Data("H 100644 0 0 no tab\0".utf8)))
        XCTAssertNil(CleanupFiles.parse(Data("H 100644 0 0\ta".utf8)))
        XCTAssertNil(CleanupCommit("--output=x"))
        XCTAssertNil(CleanupCommit(String(repeating: "g", count: 40)))
        XCTAssertEqual(CleanupCommit(String(repeating: "0", count: 40))?.isZero, true)
    }

    /// The guard: the two files hold no word that alters a disk, and git can be asked nothing outside this table.
    func testTheTwoFilesOnlyRead() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperApp/AgentCleanup")
        var text = ""
        for name in ["CleanupGit.swift", "CleanupFinder.swift"] {
            let one = try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
            XCTAssertTrue(one.contains("IT ONLY\n/// READS") || one.contains("IT ONLY READS"), name)
            text += one
        }
        for word in ["remove", "trash", "move", "write", "prune", "unlink", "rmdir", "rename(", "renamex", "createfile", "createdirectory",
                     "copyitem", "replaceitem", "setattributes", "--force", "/bin/sh", "system(", "posix_spawn", "truncate", "fopen"] {
            XCTAssertFalse(text.lowercased().contains(word), word)
        }
        XCTAssertEqual(text.components(separatedBy: "Process()").count, 2, "one place starts a program")
        XCTAssertEqual(text.components(separatedBy: ".arguments = ").count, 2)
        XCTAssertTrue(text.contains("p.arguments = read.arguments\n"))
        let gitWords = "add am apply bisect checkout cherry-pick clean clone commit fetch gc init merge mv notes pull push rebase reflog repack replace reset restore revert rm stash submodule switch symbolic-ref tag update-index update-ref"
        // "branch" is missing here: it is a field of the list of copies, read in CleanupCopy.parse.
        for word in gitWords.split(separator: " ") { XCTAssertFalse(text.contains("\"\(word)\""), String(word)) }

        let commit = try XCTUnwrap(CleanupCommit(String(repeating: "a", count: 40)))
        let odd = try XCTUnwrap(CleanupInside(":(top)*/.build"))
        for bad in ["", "/a", "a/../b", "..", "a//b", "a/", "./a", "a\0b"] { XCTAssertTrue(CleanupInside(bad) == nil, bad) }
        let allowed: [CleanupRead: String] = [
            .topFolder: "rev-parse --show-toplevel",
            .commonFolder: "rev-parse --path-format=absolute --git-common-dir",
            .workCopies: "worktree list --porcelain -z",
            .filters: "config -z --name-only --get-regexp ^filter\\.",
            .status: "status --porcelain=v1 -z --untracked-files=all --ignored=matching --ignore-submodules=none --no-renames",
            .files: "ls-files -z -v -s",
            .manifests: "ls-files -z -- :(glob)**/Package.swift :(glob)**/Cargo.toml",
            .tracked(odd): "--literal-pathspecs ls-files -z -- :(top)*/.build",
            .ignored(odd): "check-ignore -q -- ./:(top)*/.build",
            .unheld([commit], held: [commit]): "rev-list --count --ignore-missing \(commit.hex) --not --branches --tags \(commit.hex)",
            .holding(commit): "for-each-ref --count=1 --format=%(refname) --contains \(commit.hex) refs/heads refs/tags",
        ]
        for (read, words) in allowed { XCTAssertEqual(read.arguments.joined(separator: " "), words) }
        let list = try XCTUnwrap(text.range(of: "enum CleanupRead"))
        let end = try XCTUnwrap(text.range(of: "var arguments", range: list.upperBound..<text.endIndex))
        XCTAssertEqual(text[list.upperBound..<end.lowerBound].components(separatedBy: "\n").filter { $0.contains(" case ") }.map {
            $0.trimmingCharacters(in: .whitespaces) }, ["case topFolder, commonFolder, workCopies, filters, status, files, manifests",
                                                        "case tracked(CleanupInside), ignored(CleanupInside)", "case holding(CleanupCommit)",
                                                        "case unheld([CleanupCommit], held: [CleanupCommit])"],
                       "a new read needs a line in the table above")
    }
}

// MARK: Packages below the top

extension CleanupFinderTests {
    func testBuildFoldersBelowTheTopAreFound() async throws {
        let s = try Scratch(tempDir())
        try s.repository()
        try s.copy("one")
        let folders = ["app", "tools/two", "a b", "-dash", ":colon", ":(top)x", "*", "[a]"]
        for f in folders + ["none"] { try s.put("one/\(f)/Package.swift") }
        try s.put("one/loose/Package.swift")
        try s.put("one/linked/real.swift")
        XCTAssertEqual(symlink("real.swift", s.path("one/linked/Package.swift")), 0)
        try s.put("one/held/Package.swift")
        try s.swiftBuild("one/held")
        try s.put("one/target/inner/Package.swift")
        try s.git(["add", "."], in: "one")
        try s.git(["add", "-f", "held/.build/workspace-state.json", "target/inner/Package.swift"], in: "one")
        try s.git(["rm", "-q", "--cached", "loose/Package.swift"], in: "one")
        try s.git(["commit", "-qm", "packages"], in: "one")
        for f in folders + ["linked", "loose", "target/inner"] { try s.swiftBuild("one/" + f) }
        let found = await s.finder().find([s.path("repo")])
        for f in folders {
            XCTAssertEqual(found.kept(s.path("one/\(f)/.build")), [], f)
            XCTAssertEqual(found.item(s.path("one/\(f)/.build"))?.kind, .build(.swiftPM), f)
        }
        XCTAssertNil(found.item(s.path("one/none/.build")))
        XCTAssertNil(found.item(s.path("one/loose/.build")), "no tracked manifest, below the top")
        XCTAssertEqual(found.kept(s.path("one/linked/.build")), [.marksMissing(["Package.swift"])])
        XCTAssertTrue(found.kept(s.path("one/held/.build"))?.contains(.trackedInside) == true)
        XCTAssertEqual(found.kept(s.path("one/target/inner/.build")), [.insideBuildFolder])
        let kept = found.kept(s.path("one")) ?? []
        XCTAssertEqual(Set(kept.filter { if case .holdsItem = $0 { true } else { false } }),
                       Set(folders.map { .holdsItem(s.path("one/\($0)/.build")) }))
        // What can go is not counted a second time; what cannot is named.
        XCTAssertTrue(kept.contains { if case .ignored(let n) = $0 { Set(n.first) == ["linked/.build/", "loose/.build/", "target/inner/.build/"] } else { false } }, "\(kept)")
    }

    func testTooManyPackagesAreSaid() async throws {
        let s = try Scratch(tempDir())
        try s.repository()
        try s.copy("one")
        for i in 100...300 { try s.put("one/p\(i)/Package.swift") }
        try s.git(["add", "."], in: "one")
        try s.git(["commit", "-qm", "packages"], in: "one")
        try s.swiftBuild("one/p100")
        try s.swiftBuild("one/p300")
        let found = await s.finder().find([s.path("repo")])
        XCTAssertEqual(found.kept(s.path("one/p100/.build")), [])
        XCTAssertNil(found.item(s.path("one/p300/.build")))
        XCTAssertEqual(found.kept(s.path("one")), [.holdsItem(s.path("one/p100/.build")), .ignored(names("p300/.build/")), .tooManyManifests(203)])
        XCTAssertEqual(found.kept(s.path("repo")), [.mainCopy])
    }

    func testAPackageWhoseNameIsNotTextIsAnAnswer() async throws {
        let s = try Scratch(tempDir())
        try s.repository()
        try s.copy("one")
        let tool = try s.program("case \"$*\" in *glob*) printf 'r\\377w/Package.swift\\0';; *) exec \"$REAL\" \"$@\";; esac")
        let found = await s.finder(tool: tool).find([s.path("one")])
        XCTAssertTrue(found.items.contains { $0.kind == .build(.swiftPM) && $0.kept == [.unreadableName] })
        XCTAssertTrue(CleanupPlace.parse(Data("a/Package.swift".utf8)) == nil)
        XCTAssertTrue(CleanupPlace.parse(Data("a/other\0".utf8)) == nil)
    }

    // MARK: Commits only the copy's own log names

    private func add(_ s: Scratch, _ copy: String, _ names: String...) throws {
        for n in names {
            try s.put("\(copy)/\(n)", n)
            try s.git(["add", n], in: copy)
            // The copy in the text: two commits alike in the same second would be one commit, held by the other copy.
            try s.git(["commit", "-qm", "\(copy) \(n)"], in: copy)
        }
    }

    func testCommitsOnlyTheCopysLogNames() async throws {
        let s = try Scratch(tempDir())
        try s.repository()
        for n in ["back", "amend", "rebase", "squash", "abort", "tagged", "other"] { try s.copy(n) }
        try s.git(["worktree", "add", "-q", "--detach", s.path("reset")], in: "repo")
        try add(s, "reset", "p")
        try s.git(["reset", "-q", "--hard", "HEAD~1"], in: "reset")
        try s.git(["checkout", "-q", "--detach"], in: "back")
        try add(s, "back", "p", "q")
        try s.git(["checkout", "-q", "back"], in: "back")
        try s.git(["checkout", "-q", "--detach"], in: "tagged")
        try add(s, "tagged", "p", "q")
        try s.git(["tag", "keep"], in: "tagged")
        try s.git(["checkout", "-q", "tagged"], in: "tagged")
        // An amend on a branch the copy has left since: that branch's log has it.
        try add(s, "other", "p")
        try s.git(["commit", "-q", "--amend", "-m", "again"], in: "other")
        try s.git(["checkout", "-q", "-b", "next"], in: "other")
        try add(s, "amend", "p")
        try s.git(["commit", "-q", "--amend", "-m", "again"], in: "amend")
        try add(s, "rebase", "p", "q")
        try add(s, "squash", "p", "q", "r")
        try add(s, "abort", "p", "file2")
        try s.put("repo/file2", "conflict")
        try s.git(["add", "."], in: "repo")
        try s.git(["commit", "-qm", "main"], in: "repo")
        try s.git(["rebase", "-q", "main"], in: "rebase")
        try s.git(["rebase", "-q", "-i", "main"], in: "squash",
                  env: ["GIT_EDITOR": "true", "GIT_SEQUENCE_EDITOR": "/usr/bin/sed -i '' '2,$s/^pick/squash/'"])
        try s.git(["rebase", "-q", "main"], in: "abort", fails: true)
        try s.git(["rebase", "--abort"], in: "abort")
        let found = await s.finder().find([s.path("repo")])
        XCTAssertEqual(found.kept(s.path("reset")), [.commitsInLogOnly(1)])
        XCTAssertEqual(found.kept(s.path("back")), [.commitsInLogOnly(2)])
        XCTAssertEqual(found.kept(s.path("tagged")), [])
        XCTAssertEqual(found.kept(s.path("amend")), [])
        XCTAssertEqual(found.kept(s.path("other")), [])
        XCTAssertEqual(found.kept(s.path("rebase")), [])
        XCTAssertEqual(found.kept(s.path("squash")), [])
        XCTAssertEqual(found.kept(s.path("abort")), [.commitsInLogOnly(1)], "a rebase given up may hold work")
        let tool = try s.program("[ \"$1\" = rev-list ] && exit 1\nexec \"$REAL\" \"$@\"")
        let failing = await s.finder(tool: tool).find([s.path("repo")])
        XCTAssertEqual(failing.kept(s.path("back")), [.cannotTell("git could not say which commits are held")])
    }

    func testALogThatIsMissingOrBroken() async throws {
        let s = try Scratch(tempDir())
        try s.repository()
        for n in ["line", "branch", "many"] { try s.copy(n) }
        try s.git(["-c", "core.logAllRefUpdates=false", "worktree", "add", "-q", "-b", "none", s.path("none")], in: "repo")
        XCTAssertNotEqual(access(s.path("repo/.git/worktrees/none/logs/HEAD"), F_OK), 0, "git keeps no log when told so")
        func append(_ log: String, _ text: String) throws {
            let h = try FileHandle(forWritingTo: URL(fileURLWithPath: s.path("repo/.git/" + log)))
            try h.seekToEnd()
            try h.write(contentsOf: Data(text.utf8))
            try h.close()
        }
        try append("worktrees/line/logs/HEAD", "garbage\n")
        try append("logs/refs/heads/branch", "garbage\n")
        let who = "a <a@example.com> 0 +0000\tcommit: x\n"
        try append("worktrees/many/logs/HEAD", (1...4001).map { i in
            let id = String(i, radix: 16)
            return String(repeating: "0", count: 40) + " " + String(repeating: "0", count: 40 - id.count) + id + " " + who
        }.joined())
        let found = await s.finder().find([s.path("repo")])
        XCTAssertEqual(found.kept(s.path("none")), [.cannotTell("the log of the work copy could not be read")])
        XCTAssertEqual(found.kept(s.path("line")), [.cannotTell("the log of the work copy could not be read")])
        XCTAssertEqual(found.kept(s.path("branch")), [.cannotTell("the log of a branch could not be read")])
        XCTAssertEqual(found.kept(s.path("many")), [.cannotTell("too many commits to ask about")])
        XCTAssertEqual(CleanupLog.parse(Data()), CleanupLog())
        XCTAssertTrue(CleanupLog.parse(Data("\n".utf8)) == nil)
        let a = String(repeating: "a", count: 40)
        XCTAssertTrue(CleanupLog.parse(Data("\(a) \(a) \(who.dropLast())".utf8)) == nil, "cut short")
        XCTAssertTrue(CleanupLog.parse(Data("\(a) --all \(who)".utf8)) == nil, "only ids pass")
    }
}
