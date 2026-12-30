import AppKit
import ProsperTerminal
import GhosttyTerminal
import os
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #1480: a file path in a terminal link opens in the Text Viewer, resolved against the session's folder.
/// Fake files in a scratch folder; the viewer is a recorder (never a window), openURL a recorder, the home a seam.
@MainActor
final class AgentTerminalFileLinkTests: XCTestCase {
    private struct Fixture {
        let rig: AgentTerminalTests.Rig
        let dir: URL
    }

    private func fixture() throws -> Fixture {
        let dir = tempDir()
        let fm = FileManager.default
        try fm.createDirectory(at: dir.appendingPathComponent("docs/sub"), withIntermediateDirectories: true)
        try fm.createDirectory(at: dir.appendingPathComponent("Example.app/Contents"), withIntermediateDirectories: true)
        try fm.createDirectory(at: dir.appendingPathComponent("home"), withIntermediateDirectories: true)
        for f in ["docs/draft.txt", "docs/my notes.md", "home/todo.md", "page.html"] {
            try "fake\n".write(to: dir.appendingPathComponent(f), atomically: true, encoding: .utf8)
        }
        let script = dir.appendingPathComponent("run.sh")
        try "echo fake\n".write(to: script, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let rig = AgentTerminalTests.Rig()
        rig.c.attach(AgentSessionKey(dir: "/Users/example/dch", name: "api"))
        rig.c.cwd = { _ in dir.path }
        rig.c.homeDirectory = { dir.appendingPathComponent("home").path }
        return Fixture(rig: rig, dir: dir)
    }

    private func shown(_ f: Fixture) -> [String] { f.rig.shown.map(\.path) }

    func testARelativePathOpensAgainstTheSessionFolder() throws {
        let f = try fixture()
        f.rig.c.open("docs/draft.txt")
        XCTAssertEqual(shown(f), [f.dir.path + "/docs/draft.txt"])
        XCTAssertTrue(f.rig.opened.isEmpty)
    }

    func testTrailingPunctuationIsStripped() throws {
        let f = try fixture()
        for t in ["docs/draft.txt.", "docs/draft.txt,", "docs/draft.txt;", "docs/draft.txt:", "docs/draft.txt)", "docs/draft.txt]",
                  "docs/draft.txt\"", "docs/draft.txt'", "docs/draft.txt\u{201D}", "docs/draft.txt.)"] {
            f.rig.c.open(t)
        }
        XCTAssertEqual(shown(f), Array(repeating: f.dir.path + "/docs/draft.txt", count: 10))
    }

    func testALineAndColumnSuffixIsRemoved() throws {
        let f = try fixture()
        for t in ["docs/draft.txt:12", "docs/draft.txt:12:3", "docs/draft.txt:12:3."] { f.rig.c.open(t) }
        XCTAssertEqual(shown(f), Array(repeating: f.dir.path + "/docs/draft.txt", count: 3))
    }

    func testAFileURLIsDecodedOnce() throws {
        let f = try fixture()
        f.rig.c.open("file://" + f.dir.path + "/docs/my%20notes.md")
        XCTAssertEqual(shown(f), [f.dir.path + "/docs/my notes.md"])
        f.rig.c.open("file://" + f.dir.path + "/docs/my%2520notes.md")   // decoded once: a name with a literal "%20" does not exist
        XCTAssertEqual(shown(f).count, 1)
    }

    func testAnAbsolutePathAndATildePath() throws {
        let f = try fixture()
        f.rig.c.open(f.dir.path + "/docs/draft.txt")
        f.rig.c.open("~/todo.md")
        XCTAssertEqual(shown(f), [f.dir.path + "/docs/draft.txt", f.dir.path + "/home/todo.md"])
    }

    func testDotDotIsResolvedBeforeTheChecks() throws {
        let f = try fixture()
        f.rig.c.open("docs/sub/../draft.txt")
        XCTAssertEqual(shown(f), [f.dir.path + "/docs/draft.txt"])
    }

    func testASymlinkToATextFileOpensAndOneToADirectoryDoesNot() throws {
        let f = try fixture()
        let fm = FileManager.default
        try fm.createSymbolicLink(at: f.dir.appendingPathComponent("link.txt"), withDestinationURL: f.dir.appendingPathComponent("docs/draft.txt"))
        try fm.createSymbolicLink(at: f.dir.appendingPathComponent("dirlink.txt"), withDestinationURL: f.dir.appendingPathComponent("docs"))
        f.rig.c.open("link.txt")
        f.rig.c.open("dirlink.txt")
        XCTAssertEqual(shown(f), [f.dir.path + "/link.txt"])
    }

    /// QA s1: the link's name never decides the type, its resolved target does.
    func testTheTargetOfASymlinkDecidesTheType() throws {
        let f = try fixture()
        let fm = FileManager.default
        try "fake\n".write(to: f.dir.appendingPathComponent("key"), atomically: true, encoding: .utf8)
        for (link, target) in [("to-html.md", "page.html"), ("to-key.md", "key"), ("ok.txt", "docs/draft.txt")] {
            try fm.createSymbolicLink(at: f.dir.appendingPathComponent(link), withDestinationURL: f.dir.appendingPathComponent(target))
        }
        for t in ["to-html.md", "to-key.md", "ok.txt"] { f.rig.c.open(t) }
        XCTAssertEqual(shown(f), [f.dir.path + "/ok.txt"])
    }

    func testNothingElseOpensOrRuns() throws {
        let f = try fixture()
        for t in ["docs", "docs/", "missing.txt", "page.html", "Example.app", "Example.app/Contents", "run.sh", "", ".", ":12", "~",
                  "file:///", "file://" + f.dir.path + "/page.html", "docs/draft\u{0}.txt"] {
            f.rig.c.open(t)
        }
        XCTAssertTrue(shown(f).isEmpty, "\(shown(f))")
        XCTAssertTrue(f.rig.opened.isEmpty, "a file never reaches openURL")
    }

    // MARK: #3340: what is no viewable file is shown in Finder

    private func paths(_ f: Fixture) -> [String] {
        f.rig.inFinder.map {
            switch $0 {
            case .folder(let u): "folder " + u.path
            case .selected(let u): "selected " + u.path
            }
        }
    }
    private func real(_ f: Fixture, _ name: String) -> String { "folder " + f.dir.resolvingSymlinksInPath().path + "/" + name }

    func testAFolderOpensInFinderHoweverItIsWritten() throws {
        let f = try fixture()
        try FileManager.default.createDirectory(at: f.dir.appendingPathComponent("home/my build"), withIntermediateDirectories: true)
        for t in ["docs", "docs/", "docs:12", f.dir.path + "/docs/", "file://" + f.dir.path + "/docs"] { f.rig.c.open(t) }
        XCTAssertEqual(paths(f), Array(repeating: real(f, "docs"), count: 5))
        f.rig.inFinder = []
        for t in ["~", "~/", "~/my build", "~/my build/"] { f.rig.c.open(t) }
        XCTAssertEqual(paths(f), [real(f, "home"), real(f, "home"), real(f, "home/my build"), real(f, "home/my build")])
        XCTAssertTrue(shown(f).isEmpty && f.rig.opened.isEmpty && f.rig.c.notice == nil)
    }

    /// By what it is, a link by what it leads to; never rooted at a package, never opened.
    func testAPackageAndAnyOtherFileAreOnlySelected() throws {
        let f = try fixture(), fm = FileManager.default
        for d in ["Pane.prefPane", "Kit.bundle"] { try fm.createDirectory(at: f.dir.appendingPathComponent(d), withIntermediateDirectories: true) }
        try Data([0x89, 0x50, 0x4e, 0x47]).write(to: f.dir.appendingPathComponent("shot.png"))
        for (link, target) in [("toapp", "Example.app"), ("topng.txt", "shot.png"), ("torun", "run.sh")] {
            try fm.createSymbolicLink(at: f.dir.appendingPathComponent(link), withDestinationURL: f.dir.appendingPathComponent(target))
        }
        let names = ["Example.app", "Pane.prefPane", "Kit.bundle", "shot.png", "page.html", "run.sh", "toapp", "topng.txt", "torun"]
        for n in names { f.rig.c.open(n) }
        f.rig.c.open("Example.app/")
        XCTAssertEqual(paths(f), (names + ["Example.app"]).map { "selected " + f.dir.path + "/" + $0 })
        f.rig.inFinder = []
        try fm.createSymbolicLink(at: f.dir.appendingPathComponent("Looks.app"), withDestinationURL: f.dir.appendingPathComponent("docs"))
        f.rig.c.open("Looks.app")
        f.rig.c.open("Example.app/Contents")
        XCTAssertEqual(paths(f), [real(f, "docs"), real(f, "Example.app/Contents")])
        XCTAssertTrue(shown(f).isEmpty && f.rig.opened.isEmpty && f.rig.c.notice == nil)
    }

    func testAPipeAndALinkToNothingShowNothing() throws {
        let f = try fixture(), fm = FileManager.default
        XCTAssertEqual(mkfifo(f.dir.appendingPathComponent("pipe").path, 0o600), 0)
        for (link, target) in [("topipe", "pipe"), ("dangling", "gone"), ("loop", "loop")] {
            try fm.createSymbolicLink(at: f.dir.appendingPathComponent(link), withDestinationURL: f.dir.appendingPathComponent(target))
        }
        for (t, line) in [("pipe", "Not a file or folder: pipe"), ("topipe", "Not a file or folder: topipe"),
                          ("dangling", "Not found: dangling"), ("loop", "Not found: loop"), ("gone/", "Not found: gone/")] {
            f.rig.c.open(t)
            XCTAssertEqual(f.rig.c.notice, line)
        }
        XCTAssertTrue(f.rig.inFinder.isEmpty && shown(f).isEmpty && f.rig.opened.isEmpty)
    }

    /// The session folder has a folder of that name, a ref the text file: the file. Else the first that Finder can show.
    func testAViewableFileOfAnyCandidateWinsThenTheFirstThere() throws {
        let f = try fixture(), fm = FileManager.default
        for d in ["a/out", "b", "c/out", "d"] { try fm.createDirectory(at: f.dir.appendingPathComponent(d), withIntermediateDirectories: true) }
        try "fake\n".write(to: f.dir.appendingPathComponent("b/out"), atomically: true, encoding: .utf8)
        XCTAssertEqual(mkfifo(f.dir.appendingPathComponent("d/out").path, 0o600), 0)
        func open(_ cwd: String, _ refs: [String]) {
            f.rig.inFinder = []
            f.rig.c.cwd = { _ in f.dir.path + "/" + cwd }
            f.rig.c.xrayRefs = { _ in Self.refs(refs.map { f.dir.path + "/" + $0 + "/out" }) }
            f.rig.c.open("out")
        }
        open("a", ["c", "b"])
        XCTAssertEqual(paths(f), [real(f, "a/out")], "the folder is first; no file is a text one by its name")
        open("b", ["c"])
        XCTAssertEqual(paths(f), ["selected " + f.dir.path + "/b/out"])
        open("d", ["c"])
        XCTAssertEqual(paths(f), [real(f, "c/out")], "a pipe gives way")
        XCTAssertTrue(shown(f).isEmpty && f.rig.c.notice == nil)
        try fm.createDirectory(at: f.dir.appendingPathComponent("a/n.txt"), withIntermediateDirectories: true)
        try "fake\n".write(to: f.dir.appendingPathComponent("b/n.txt"), atomically: true, encoding: .utf8)
        f.rig.inFinder = []
        f.rig.c.cwd = { _ in f.dir.path + "/a" }
        f.rig.c.xrayRefs = { _ in Self.refs([f.dir.path + "/b/n.txt"]) }
        f.rig.c.open("n.txt")
        XCTAssertEqual(shown(f), [f.dir.path + "/b/n.txt"])
        XCTAssertTrue(f.rig.inFinder.isEmpty)
    }

    /// Two checks out: the newest click's alone acts, in both orders. A session changed meanwhile: as for a file.
    func testOnlyTheNewestClickReachesFinder() throws {
        let f = try fixture()
        for reversed in [false, true] {
            var held: [@Sendable () -> Void] = []
            f.rig.inFinder = []
            f.rig.c.fileCheck = { held.append($0) }
            f.rig.c.open("home")
            f.rig.c.open("docs")
            XCTAssertTrue(f.rig.inFinder.isEmpty, "nothing on the click itself")
            for go in reversed ? held.reversed() : held { go() }
            XCTAssertEqual(paths(f), [real(f, "docs")])
        }
        var held: [@Sendable () -> Void] = []
        f.rig.c.fileCheck = { held.append($0) }
        for t in ["docs", "docs/draft.txt"] {
            f.rig.inFinder = []
            f.rig.c.open(t)
            f.rig.c.attach(AgentSessionKey(dir: "/Users/example/dch", name: "web"))
            held.last?()
            f.rig.c.attach(AgentSessionKey(dir: "/Users/example/dch", name: "api"))
        }
        XCTAssertEqual(shown(f), [f.dir.path + "/docs/draft.txt"], "a file")
        f.rig.c.open("docs")
        f.rig.c.attach(AgentSessionKey(dir: "/Users/example/dch", name: "web"))
        held.last?()
        XCTAssertEqual(paths(f), [real(f, "docs")], "and a folder")
    }

    /// Command alone over a program that takes the mouse, and Command-Shift, which libghostty answers.
    func testBothClicksOnAFolderDoTheSame() throws {
        let f = try fixture()
        let (v, passed) = try captureView(f, captured: true)
        let text = "  " + f.dir.path + "/docs\n  " + f.dir.path + "/docs/\n"
        v.viewportText = { text }
        try click(v, col: 10, row: 0, .command)
        try click(v, col: 10, row: 1, .command)
        XCTAssertTrue(passed().isEmpty)
        v.terminalDidRequestOpenURL(f.dir.path + "/docs/", kind: .text)
        XCTAssertEqual(paths(f), Array(repeating: real(f, "docs"), count: 3))
    }

    /// The real closure never runs under XCTest: its two calls by their text (selectFile(nil, …) opens the folder and
    /// selects nothing; NSWorkspace.h).
    func testTheRealFinderClosureOnlyShows() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperApp/AgentWindow/AgentTerminal.swift")
        let src = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(src.contains("case .folder(let url): NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: url.path)\n"))
        XCTAssertTrue(src.contains("case .selected(let url): NSWorkspace.shared.activateFileViewerSelecting([url])\n"))
    }

    func testARelativePathIsNeverResolvedAgainstTheProcessFolder() throws {
        let f = try fixture()
        let here = FileManager.default.currentDirectoryPath
        let name = try XCTUnwrap(try FileManager.default.contentsOfDirectory(atPath: here).sorted().first {
            AgentTerminalFileLink.isViewable(URL(fileURLWithPath: here + "/" + $0))
        })
        f.rig.c.open(name)   // the session's folder has no such file
        f.rig.c.cwd = { _ in nil }
        f.rig.c.open(name)   // and a session with no known folder resolves nothing relative
        XCTAssertTrue(shown(f).isEmpty, "\(shown(f))")
    }

    func testWebAndMailStillGoToOpenURL() throws {
        let f = try fixture()
        for t in ["https://example.com/a.md", "http://example.com/b.txt", "mailto:someone@example.com"] { f.rig.c.open(t) }
        XCTAssertEqual(f.rig.opened.map(\.absoluteString), ["https://example.com/a.md", "http://example.com/b.txt", "mailto:someone@example.com"])
        XCTAssertTrue(shown(f).isEmpty)
    }

    func testTheIntakeGateAppliesWithTheViewerExtensionOff() throws {
        let f = try fixture()
        let intake = TextViewerIntake()
        intake.ready()
        var shownByIntake: [URL] = [], notified = 0
        intake.show = { shownByIntake.append($0) }
        intake.notifyOff = { notified += 1 }
        f.rig.c.showFile = { intake.receive($0) }
        intake.isEnabled = { false }
        f.rig.c.open("docs/draft.txt")
        XCTAssertEqual(notified, 1)
        XCTAssertTrue(shownByIntake.isEmpty, "off: notified, never handed off")
        intake.isEnabled = { true }
        f.rig.c.open("docs/draft.txt")
        XCTAssertEqual(shownByIntake.map(\.path), [f.dir.path + "/docs/draft.txt"])
    }

    func testTheResolverIsPure() {
        XCTAssertEqual(AgentTerminalFileLink.resolve("a/b.md:3.", cwd: "/Users/example/p", home: "/Users/example")?.path, "/Users/example/p/a/b.md")
        XCTAssertEqual(AgentTerminalFileLink.resolve("~/n.md", cwd: nil, home: "/Users/example")?.path, "/Users/example/n.md")
        XCTAssertTrue(AgentTerminalFileLink.resolve("a/b.md", cwd: nil, home: "/Users/example") == nil)
        XCTAssertTrue(AgentTerminalFileLink.resolve("a/b.md", cwd: "relative", home: "/Users/example") == nil)
    }

    /// #1719 (incident 2026-11-20): the link the operator Cmd+Shift-clicked, trailing period included.
    static let incidentLink = "~/Documents/ai-reviewer-weekly-update-2026-11-20.txt."

    func testTheIncidentLinkResolvesUnderHomeWithoutItsPeriod() {
        XCTAssertEqual(AgentTerminalFileLink.resolve(Self.incidentLink, cwd: nil, home: "/Users/example")?.path,
                       "/Users/example/Documents/ai-reviewer-weekly-update-2026-11-20.txt")
    }

    /// #1719: a Cmd+Shift click on the link, then libghostty's open_url on the release (it calls back on main): the click
    /// returns having queued exactly one disk check and run none; the main thread never stats the path (a stat under a
    /// TCC-guarded or iCloud folder can block it; the file is made only after the click, so a check on the click would
    /// queue nothing). The held check, run, shows the file once.
    func testACommandShiftClickOnTheIncidentLinkReturnsBeforeAnyDiskCheck() throws {
        let f = try fixture()
        let docs = f.dir.appendingPathComponent("home/Documents")
        var held: [@Sendable () -> Void] = []
        f.rig.c.fileCheck = { held.append($0) }
        let v = AgentTerminalHostView.make(frame: NSRect(x: 0, y: 0, width: 648, height: 410))
        v.owner = f.rig.c
        var passed: [NSEvent.EventType] = []
        v.passedClick = { passed.append($0.type) }
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let e = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: 40, y: 380), modifierFlags: [.command, .shift],
                                                     timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            if type == .leftMouseDown { v.mouseDown(with: e) } else { v.mouseUp(with: e) }
        }
        v.terminalDidRequestOpenURL(Self.incidentLink, kind: .text)
        XCTAssertEqual(passed, [.leftMouseDown, .leftMouseUp], "the click goes on to libghostty, as before")
        XCTAssertEqual(held.count, 1, "one disk check queued")
        XCTAssertTrue(shown(f).isEmpty, "nothing shown, nothing checked, on the click")
        // The file appears only now: a check made during the click would have found nothing and queued nothing.
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        try "fake\n".write(to: docs.appendingPathComponent("ai-reviewer-weekly-update-2026-11-20.txt"), atomically: true, encoding: .utf8)
        held.first?()
        XCTAssertEqual(shown(f), [docs.path + "/ai-reviewer-weekly-update-2026-11-20.txt"])
        XCTAssertEqual(held.count, 1)
    }

    /// #1719: the product's check never runs on the calling (main) thread.
    func testTheLinkDiskCheckRunsOffMainByDefault() {
        let done = DispatchSemaphore(value: 0)
        let onMain = OSAllocatedUnfairLock(initialState: true)
        AgentTerminalController().fileCheck {
            onMain.withLock { $0 = Thread.isMainThread }
            done.signal()
        }
        XCTAssertEqual(done.wait(timeout: .now() + 30), .success)
        XCTAssertFalse(onMain.withLock { $0 })
    }

    /// #1730 (n53): open() through its own default fileCheck (a real global queue and the main hop) on a real temp file:
    /// the file shows once, on main, with the run loop spun (catches an isolation trap or a wrong hop).
    func testOpenThroughTheDefaultOffMainCheckShowsTheFileOnce() throws {
        let f = try fixture()
        let c = AgentTerminalController()
        c.attach(AgentSessionKey(dir: "/Users/example/dch", name: "api"))
        c.cwd = { _ in f.dir.path }
        var got: [(URL, Bool)] = []
        c.showFile = { got.append(($0, Thread.isMainThread)) }
        c.open("docs/draft.txt")
        XCTAssertTrue(got.isEmpty, "the check is off main: nothing shown before the run loop turns")
        let end = Date().addingTimeInterval(30)
        while got.isEmpty && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05)) }
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.2))   // a second show would land here
        XCTAssertEqual(got.map { $0.0.path }, [f.dir.path + "/docs/draft.txt"])
        XCTAssertEqual(got.map { $0.1 }, [true])
    }

    /// #1730 (n54): a slow link then a fast one, checks held and finished in reverse: only the newest click's file shows,
    /// whichever order the checks end in.
    func testASlowLinkFollowedByAFastOneShowsOnlyTheFastFile() throws {
        let f = try fixture()
        var held: [@Sendable () -> Void] = []
        f.rig.c.fileCheck = { held.append($0) }
        f.rig.c.open("docs/draft.txt")   // slow
        f.rig.c.open("home/todo.md")     // fast
        XCTAssertEqual(held.count, 2)
        held.last?()
        held.first?()   // the slow check ends last
        XCTAssertEqual(shown(f), [f.dir.path + "/home/todo.md"])
        // Same result when the slow one ends first, and a later click opens again.
        held = []
        f.rig.c.open("docs/draft.txt")
        f.rig.c.open("home/todo.md")
        held.first?()
        held.last?()
        XCTAssertEqual(shown(f), [f.dir.path + "/home/todo.md", f.dir.path + "/home/todo.md"])
        f.rig.c.fileCheck = { $0() }
        f.rig.c.open("docs/draft.txt")
        XCTAssertEqual(shown(f).last, f.dir.path + "/docs/draft.txt")
    }

    // MARK: #2484: a relative link the session folder misses: the session's file refs, then its transcript's cwd

    private static let ex = "/Users/example"

    private static func refs(_ paths: [String]) -> XrayRefs? {
        // dch's order is its own; last_offset makes the first path the newest mention.
        XrayRefs.parse(["schema": 1, "refs": paths.enumerated().map { i, p in
            ["key": "file:" + p, "shape": "file", "text": (p as NSString).lastPathComponent, "count": 1, "last_offset": 100 - i] as [String: Any]
        }])
    }

    func testCandidatesAreTheFolderThenTheRefsNewestFirstThenTheTranscriptCwd() {
        let ex = Self.ex
        let got = AgentTerminalFileLink.candidates("findings/r.txt:12:3", cwd: ex + "/solution", home: ex,
                                                   refs: [ex + "/old/findings/r.txt", ex + "/perf/findings/r.txt"],
                                                   transcriptCwd: ex + "/tc")
        XCTAssertEqual(got.map(\.path), [ex + "/solution/findings/r.txt", ex + "/old/findings/r.txt",
                                          ex + "/perf/findings/r.txt", ex + "/tc/findings/r.txt"])
        // No session folder: the refs and the transcript's cwd still answer.
        XCTAssertEqual(AgentTerminalFileLink.candidates("findings/r.txt", cwd: nil, home: ex, refs: [ex + "/perf/findings/r.txt"],
                                                        transcriptCwd: ex + "/tc").map(\.path),
                       [ex + "/perf/findings/r.txt", ex + "/tc/findings/r.txt"])
    }

    func testARefMatchesOnWholeTrailingComponentsOnly() {
        let ex = Self.ex
        let refs = [ex + "/xa/b.txt", ex + "/p/a/b.txt.bak", ex + "/q/xa/b.txt", ex + "/p/a/b.txt", "relative/a/b.txt", ex + "/r/./a/b.txt"]
        for t in ["a/b.txt", "./a/b.txt", "a/b.txt."] {
            XCTAssertEqual(AgentTerminalFileLink.candidates(t, cwd: nil, home: ex, refs: refs, transcriptCwd: nil).map(\.path),
                           [ex + "/p/a/b.txt", ex + "/r/a/b.txt"], t)
        }
        // "..": the folder's join only, never a ref.
        XCTAssertEqual(AgentTerminalFileLink.candidates("../a/b.txt", cwd: ex + "/s/t", home: ex, refs: refs, transcriptCwd: nil).map(\.path),
                       [ex + "/s/a/b.txt"])
        // The whole ref is never the match: the text's components are a proper suffix.
        XCTAssertTrue(AgentTerminalFileLink.candidates("b.txt", cwd: nil, home: ex, refs: ["/b.txt"], transcriptCwd: nil).map(\.path) == ["/b.txt"])
    }

    func testAbsoluteAndTildeLinksAreThemselvesAlone() {
        let ex = Self.ex, refs = [ex + "/p/a.txt", ex + "/q/n.md"]
        XCTAssertEqual(AgentTerminalFileLink.candidates(ex + "/a.txt", cwd: ex + "/s", home: ex, refs: refs, transcriptCwd: ex + "/t").map(\.path),
                       [ex + "/a.txt"])
        XCTAssertEqual(AgentTerminalFileLink.candidates("~/n.md:4", cwd: ex + "/s", home: ex, refs: refs, transcriptCwd: ex + "/t").map(\.path),
                       [ex + "/n.md"])
        for t in ["", ":12", ". ", "a\u{0}.txt"] {
            XCTAssertTrue(AgentTerminalFileLink.candidates(t, cwd: ex, home: ex, refs: refs, transcriptCwd: ex).isEmpty, t)
        }
    }

    func testTheTranscriptCwdIsSkippedWhenItIsTheSessionFolder() {
        let ex = Self.ex
        for tc in [ex + "/s", ex + "/s/", ex + "/s/sub/..", "relative"] {
            XCTAssertEqual(AgentTerminalFileLink.candidates("a.txt", cwd: ex + "/s", home: ex, refs: [], transcriptCwd: tc).map(\.path),
                           [ex + "/s/a.txt"], tc)
        }
        // A ref and the transcript's join on one file: once, at the ref's place.
        XCTAssertEqual(AgentTerminalFileLink.candidates("a.txt", cwd: ex + "/s", home: ex, refs: [ex + "/t/a.txt"], transcriptCwd: ex + "/t").map(\.path),
                       [ex + "/s/a.txt", ex + "/t/a.txt"])
    }

    func testFilePathsAreTheFileRefsNewestFirst() {
        let ex = Self.ex
        let r = XrayRefs.parse(["schema": 1, "refs": [
            ["key": "file:" + ex + "/old.txt", "shape": "file", "text": "old.txt", "count": 1, "last_offset": 1],
            ["key": "#12", "shape": "issue", "text": "#12", "count": 1, "last_offset": 9],
            ["key": "file:" + ex + "/new.txt", "shape": "file", "text": "new.txt", "count": 1, "last_offset": 5],
            ["key": "new.txt", "shape": "file", "text": "new.txt", "count": 1, "last_offset": 7],
        ] as [[String: Any]]])
        XCTAssertEqual(AgentTerminalFileLink.filePaths(r), [ex + "/new.txt", ex + "/old.txt"])
        XCTAssertTrue(AgentTerminalFileLink.filePaths(nil).isEmpty)
    }

    /// The operator's case (2026-12-08): the session folder is one project, the printed path is under another the
    /// agent worked in; the session's file ref opens it. The folder still wins when it has the file.
    func testAFolderMissWithAMatchingRefOpensTheRefsFile() throws {
        let f = try fixture()
        let fm = FileManager.default
        try fm.createDirectory(at: f.dir.appendingPathComponent("perf/findings"), withIntermediateDirectories: true)
        try "fake\n".write(to: f.dir.appendingPathComponent("perf/findings/r.txt"), atomically: true, encoding: .utf8)
        f.rig.c.cwd = { _ in f.dir.path + "/solution" }
        f.rig.c.xrayRefs = { _ in Self.refs([f.dir.path + "/gone/findings/r.txt", f.dir.path + "/perf/findings/r.txt"]) }
        f.rig.c.open("findings/r.txt.")
        XCTAssertEqual(shown(f), [f.dir.path + "/perf/findings/r.txt"], "the newest ref is gone: the next one opens")
        try fm.createDirectory(at: f.dir.appendingPathComponent("perf/docs"), withIntermediateDirectories: true)
        try "fake\n".write(to: f.dir.appendingPathComponent("perf/docs/draft.txt"), atomically: true, encoding: .utf8)
        f.rig.c.cwd = { _ in f.dir.path }
        f.rig.c.xrayRefs = { _ in Self.refs([f.dir.path + "/perf/docs/draft.txt"]) }
        f.rig.c.open("docs/draft.txt")
        XCTAssertEqual(shown(f).last, f.dir.path + "/docs/draft.txt", "the session folder first")
        XCTAssertTrue(f.rig.c.notice == nil)
    }

    func testAFolderAndRefMissOpensUnderTheTranscriptCwd() throws {
        let f = try fixture()
        f.rig.c.cwd = { _ in f.dir.path + "/solution" }
        var asked: [AgentSessionKey] = []
        f.rig.c.transcriptCwd = { asked.append($0); return f.dir.path + "/home" }
        f.rig.c.open("todo.md")
        XCTAssertEqual(shown(f), [f.dir.path + "/home/todo.md"])
        XCTAssertEqual(asked.map(\.name), ["api"], "its own session's transcript")
    }

    func testAFullMissShowsNotFoundInThePaneNotice() throws {
        let f = try fixture()
        f.rig.c.cwd = { _ in f.dir.path + "/solution" }
        f.rig.c.xrayRefs = { _ in Self.refs([f.dir.path + "/perf/findings/x.txt"]) }
        f.rig.c.transcriptCwd = { _ in f.dir.path + "/home" }
        f.rig.c.open("findings/x.txt:3")
        XCTAssertTrue(shown(f).isEmpty)
        XCTAssertEqual(f.rig.c.notice, "Not found: findings/x.txt")
        // An older click's miss that finishes after a newer click shows nothing (#1730).
        var held: [@Sendable () -> Void] = []
        f.rig.c.fileCheck = { held.append($0) }
        f.rig.c.cwd = { _ in f.dir.path }
        f.rig.c.open("nothing.txt")
        f.rig.c.open("docs/draft.txt")
        held.last?()
        held.first?()
        XCTAssertEqual(held.count, 2)
        XCTAssertEqual(f.rig.c.notice, "Not found: findings/x.txt", "the stale miss did not replace the notice")
        XCTAssertEqual(shown(f), [f.dir.path + "/docs/draft.txt"])
    }

    // MARK: #1724 (operator 2026-11-20): Cmd alone opens and underlines a link while the program reports the mouse

    /// The operator's screenshot shapes (a Claude Code session): bare relative paths, a path in prose, an absolute one.
    static func captureLines(_ dir: URL) -> String {
        "  Updated CHANGELOG.md and docs/ADR-001-mlx-engine.md (see `extensions.md`).\n"
            + "  the plain words and/or e.g. Node here\n"
            + "  " + dir.path + "/docs/draft.txt\n"
            + "  https://example.org/acme/7\n"
    }

    /// A pane over `captureLines` with mouse reporting `captured`, never in a window; cells 8 x 17 pt at (4, 2) (no
    /// window: scale 2); each left down and up handed on to libghostty recorded.
    private func captureView(_ f: Fixture, captured: Bool) throws -> (AgentTerminalHostView, () -> [NSEvent.EventType]) {
        for name in ["CHANGELOG.md", "docs/ADR-001-mlx-engine.md"] {
            try "fake\n".write(to: f.dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        let v = AgentTerminalHostView.make(frame: NSRect(x: 0, y: 0, width: 648, height: 410))
        v.owner = f.rig.c
        v.gridMetrics = TerminalGridMetrics(columns: 80, rows: 24, widthPixels: 1280, heightPixels: 816, cellWidthPixels: 16, cellHeightPixels: 34)
        let text = Self.captureLines(f.dir)
        v.viewportText = { text }
        v.mouseCaptured = { captured }
        v.marks.after = { _, _ in }   // output's settle never runs
        final class Box { var passed: [NSEvent.EventType] = [] }
        let box = Box()
        v.passedClick = { box.passed.append($0.type) }
        return (v, { box.passed })
    }

    /// A left down and up at a cell, built and handed straight to the view (never posted).
    private func click(_ v: AgentTerminalHostView, col: Int, row: Int, _ flags: NSEvent.ModifierFlags) throws {
        let at = NSPoint(x: 4 + 8 * CGFloat(col) + 1, y: v.bounds.height - (2 + 17 * CGFloat(row) + 1))
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let e = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: at, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                                                     context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            if type == .leftMouseDown { v.mouseDown(with: e) } else { v.mouseUp(with: e) }
        }
    }

    /// The pointer over a cell through the overlay's own mouseMoved (a built event, never posted).
    private func move(_ v: AgentTerminalHostView, col: Int, row: Int, _ flags: NSEvent.ModifierFlags = .command) throws {
        let p = CGPoint(x: 4 + 8 * CGFloat(col) + 1, y: 2 + 17 * CGFloat(row) + 1)
        let e = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: v.marks.convert(p, to: nil), modifierFlags: flags,
                                                 timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
        v.marks.mouseMoved(with: e)
    }

    /// Red at the parent: mouseDown had no link branch (old: `refClick(at: q)` then `passedClick?(event)` and
    /// `super.mouseDown`), so every Cmd-down went to the program and nothing opened.
    func testACommandDownOnAPathWithMouseReportingOpensItAndReachesNoProgram() throws {
        let f = try fixture()
        let (v, passed) = try captureView(f, captured: true)
        try click(v, col: 12, row: 0, .command)          // CHANGELOG.md
        try click(v, col: 35, row: 0, .command)          // docs/ADR-001-mlx-engine.md
        try click(v, col: 10, row: 2, .command)          // the absolute path
        XCTAssertEqual(shown(f), [f.dir.path + "/CHANGELOG.md", f.dir.path + "/docs/ADR-001-mlx-engine.md", f.dir.path + "/docs/draft.txt"])
        XCTAssertTrue(passed().isEmpty, "no down, no up reached libghostty or the program")
        XCTAssertFalse(v.pinnedDown, "the up ended the taken click")
        try click(v, col: 6, row: 3, .command)           // a URL goes to openURL
        XCTAssertEqual(f.rig.opened.map(\.absoluteString), ["https://example.org/acme/7"])
        try click(v, col: 66, row: 0, .command)          // extensions.md: no such file, taken, nothing shown
        XCTAssertEqual(shown(f).count, 3)
        XCTAssertTrue(passed().isEmpty)
    }

    /// #3360: a file in a session of another Mac: the click is taken and asked of that Mac, never looked for here.
    func testACommandClickOnAFarFileWithMouseReportingAsksThatMac() throws {
        let f = try fixture(), far = AgentSessionKey(dir: "@studio.local", name: "api")
        let (v, passed) = try captureView(f, captured: true)
        var asked: [AgentSessionKey] = []
        f.rig.c.macName = { _ in "studio" }
        f.rig.c.farFileCall = { asked.append($0); return .failure(.init(words: "that Mac does not answer")) }
        f.rig.c.attach(far)
        XCTAssertEqual(f.rig.c.remoteHost, "studio.local", "control")
        try click(v, col: 12, row: 0, .command)          // CHANGELOG.md
        XCTAssertEqual(asked, [far])
        XCTAssertTrue(passed().isEmpty && shown(f).isEmpty)
        XCTAssertEqual(f.rig.c.notice, "CHANGELOG.md on studio not opened: that Mac does not answer")
        try click(v, col: 12, row: 0, [])
        try click(v, col: 4, row: 1, .command)           // "the"
        XCTAssertEqual(passed().count, 4, "the program's, as before")
        XCTAssertEqual(asked.count, 1)
    }

    /// Red if a plain click, a Cmd+Shift click (libghostty's own link path, #1719) or a Cmd click on prose is taken, or
    /// a Cmd click with mouse reporting off is (libghostty links it itself then).
    func testOtherClicksStillReachTheProgram() throws {
        let f = try fixture()
        let (v, passed) = try captureView(f, captured: true)
        try click(v, col: 12, row: 0, [])
        try click(v, col: 12, row: 0, [.command, .shift])
        try click(v, col: 4, row: 1, .command)           // "the"
        try click(v, col: 18, row: 1, .command)          // "and/or"
        XCTAssertEqual(passed().count, 8)
        XCTAssertTrue(shown(f).isEmpty && f.rig.opened.isEmpty)
        let (off, offPassed) = try captureView(f, captured: false)
        try click(off, col: 12, row: 0, .command)
        XCTAssertEqual(offPassed(), [.leftMouseDown, .leftMouseUp])
        XCTAssertTrue(shown(f).isEmpty)
    }

    /// Red if the Command hover underlines nothing over a path (old: command() set only the ref hover), underlines prose
    /// or without Command, reads the viewport on a move inside the same cell or more than once per output, or checks the disk (extensions.md has no file
    /// and is underlined by shape).
    func testTheCommandHoverUnderlinesALinkByShapeOnly() throws {
        let f = try fixture()
        let (v, _) = try captureView(f, captured: true)
        try move(v, col: 12, row: 0, [])
        XCTAssertTrue(v.marks.link == nil, "no Command, no underline")
        XCTAssertEqual(v.linkReads, 0)
        try move(v, col: 12, row: 0)
        XCTAssertEqual(v.marks.link, XrayGridMarksView.Mark(row: 0, col: 10, cells: 12, key: "CHANGELOG.md"))
        try move(v, col: 13, row: 0)
        try move(v, col: 13, row: 0)
        XCTAssertEqual(v.linkReads, 2, "one read per cell entered, none for a move inside it")
        try move(v, col: 66, row: 0)
        XCTAssertEqual(v.marks.link?.key, "extensions.md")
        for col in [4, 18, 25, 30] {                     // the, and/or, e.g., Node
            try move(v, col: col, row: 1)
            XCTAssertTrue(v.marks.link == nil, "prose at column \(col)")
        }
        try move(v, col: 12, row: 0)
        let reads = v.linkReads
        v.marks.output()
        XCTAssertEqual(v.linkReads, reads + 1, "output under a Command hover: one re-read per drain")
        XCTAssertEqual(v.marks.link?.key, "CHANGELOG.md")
        // R1926 t1: through the host's flagsChanged (a built event, never posted), so an unwired host goes red
        v.flagsChanged(with: try XCTUnwrap(NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: [], timestamp: 0,
                                                            windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                                                            isARepeat: false, keyCode: 55)))
        XCTAssertTrue(v.marks.link == nil, "Command up drops it")
        v.mouseCaptured = { false }
        try move(v, col: 13, row: 0)
        XCTAssertTrue(v.marks.link == nil, "no capture: libghostty's own hover")
    }

    /// Red if a prose word, a quote or trailing punctuation is part of a link, or a link's cells are off.
    func testTheLinkTokenIsTight() {
        func t(_ line: String, _ col: Int) -> String? { AgentTerminalFileLink.token(atColumn: col, in: line)?.text }
        XCTAssertEqual(t("see `CHANGELOG.md`.", 6), "CHANGELOG.md")
        XCTAssertEqual(t("(docs/x.md:12).", 3), "docs/x.md:12")
        XCTAssertEqual(t("at ~/notes, then", 5), "~/notes")
        XCTAssertEqual(t("open https://example.org/a).", 8), "https://example.org/a")
        XCTAssertEqual(t("cd ~/x/build/ && ls", 5), "~/x/build/", "#3340: a folder as a shell writes it")
        XCTAssertEqual(AgentTerminalFileLink.token(atColumn: 5, in: "日本 a/b.md")?.col, 5, "a wide character takes two cells")
        for (line, col) in [("the plain words", 5), ("and/or", 1), ("e.g.", 1), ("Node", 1), ("v1.2", 1), ("1/2", 0), ("a  b", 1),
                            ("docs/", 1), ("x.md", 9), ("src/app", 2), ("http://", 2), ("~/", 0)] {
            XCTAssertTrue(AgentTerminalFileLink.token(atColumn: col, in: line) == nil, "\(line) at \(col)")
        }
    }
}
