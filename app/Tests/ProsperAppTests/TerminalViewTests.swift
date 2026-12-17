import AppKit
import GhosttyTerminal
import XCTest
import ProsperDCH
import ProsperEngineKernel
import ProsperTerminal

/// GhosttyTerminal names its AppKit view `TerminalView` too (a typealias of AppTerminalView): this file means ours.
fileprivate typealias TerminalView = ProsperTerminal.TerminalView

/// #2705 (docs/prosper-as-library.md section 2.2, "Terminal"; step 9c): the Terminal component's public API. The look and
/// its provider, TerminalKeep's limit and order, and an attach that runs a BackendSpawn's path, argv and env (a fake
/// script in a temp dir, never dch) on a real pty into a real libghostty surface in a window that is never shown or key.
/// The one static a row moves (TerminalLook.backing, set by the surface's show) is saved and restored.
final class TerminalViewTests: XCTestCase {
    @MainActor final class Provider: TerminalLookProvider {
        var look: TerminalLook
        var onChange: (@MainActor (TerminalLook) -> Void)?
        init(_ look: TerminalLook) { self.look = look }
    }

    /// An offscreen window that reports itself visible (the surface draws and reports its grid), never ordered front.
    final class OffscreenWindow: NSWindow {
        override var occlusionState: NSWindow.OcclusionState { .visible }
    }

    @MainActor private func spin(until deadline: TimeInterval, _ done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(deadline)
        while !done(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        return done()
    }

    private static let spawn = BackendSpawn(path: "/Users/example/bin/attach", args: ["attach", "api"],
                                            env: ["DCH_SOCKET_DIR": "/Users/example/.dch", "PATH": "/usr/bin:/bin"])

    // MARK: The look and its provider

    /// The look's host fields and init are the public ones; a view follows its provider now and on every change, and a
    /// handler the provider had before keeps running.
    @MainActor func testTheViewFollowsItsLookProvider() {
        let p = Provider(TerminalLook(background: "#101010", foreground: "#e0e0e0", fontFamily: "Menlo", cursorStyle: "bar"))
        var earlier: [String?] = []
        p.onChange = { earlier.append($0.fontFamily) }
        let v = TerminalView(lookProvider: p)
        XCTAssertEqual(v.look.fontFamily, "Menlo")
        XCTAssertEqual(v.look.background, "#101010")
        XCTAssertEqual(v.look.cursorStyle, "bar")
        p.onChange?(TerminalLook(fontFamily: "Courier", cursorStyle: "block"))
        XCTAssertEqual(v.look.fontFamily, "Courier", "the change reached the view")
        XCTAssertEqual(v.look.cursorStyle, "block")
        XCTAssertEqual(earlier, ["Courier"], "the provider's own handler still runs")
        let w = TerminalView(look: TerminalLook(fontFamily: "Monaco"))
        XCTAssertEqual(w.look.fontFamily, "Monaco", "a plain look, no provider")
        w.follow(p)
        XCTAssertEqual(w.look.fontFamily, "Menlo", "follow takes the provider's look at once")
        p.onChange?(TerminalLook(fontFamily: "Iosevka"))
        XCTAssertEqual([v.look.fontFamily, w.look.fontFamily], ["Iosevka", "Iosevka"], "both views follow it")
    }

    // MARK: TerminalKeep

    /// A view attached (key set; no window, so no client ever starts and no spawn runs).
    @MainActor private func attachedView() -> TerminalView {
        let v = TerminalView(look: TerminalLook())
        v.attach(Self.spawn)
        return v
    }

    /// Up to `limit` views by key, the most recent kept; past the limit the oldest is detached and dropped; a key kept
    /// again moves to the end; `take` hands one back out of the keep; a second view under a kept key replaces it.
    @MainActor func testTheKeepHoldsTheMostRecentUpToItsLimit() {
        let keep = TerminalKeep(limit: 2)
        let a = attachedView(), b = attachedView(), c = attachedView()
        XCTAssertTrue(a.core.key != nil && b.core.key != nil && c.core.key != nil, "attached")
        keep.keep(a, for: "api")
        keep.keep(b, for: "api-qa")
        XCTAssertEqual(keep.keys, ["api", "api-qa"])
        keep.keep(c, for: "web")
        XCTAssertEqual(keep.keys, ["api-qa", "web"], "the oldest went past the limit")
        XCTAssertTrue(a.core.key == nil, "the dropped view detached")
        XCTAssertTrue(b.core.key != nil && c.core.key != nil, "the kept ones stay attached")
        keep.keep(b, for: "api-qa")
        XCTAssertEqual(keep.keys, ["web", "api-qa"], "kept again: the most recent")
        keep.keep(attachedView(), for: "docs")
        XCTAssertEqual(keep.keys, ["api-qa", "docs"])
        XCTAssertTrue(c.core.key == nil, "the oldest (web) went")
        XCTAssertTrue(keep.take("api-qa") === b)
        XCTAssertEqual(keep.keys, ["docs"])
        XCTAssertTrue(b.core.key != nil, "a taken view stays attached")
        XCTAssertTrue(keep.take("api-qa") == nil, "taken once")
        let d = attachedView(), e = attachedView()
        keep.keep(d, for: "api")
        keep.keep(e, for: "api")
        XCTAssertEqual(keep.keys, ["docs", "api"])
        XCTAssertTrue(d.core.key == nil && e.core.key != nil, "one view per key: the replaced one detached")
        keep.keep(e, for: "web")
        XCTAssertEqual(keep.keys, ["docs", "web"], "one key per view: kept again under another key, the old key goes")
        XCTAssertTrue(e.core.key != nil, "moved, not detached")
        keep.removeAll()
        XCTAssertEqual(keep.keys, [])
        XCTAssertTrue(e.core.key == nil, "removeAll detaches")
        XCTAssertEqual(TerminalKeep(limit: -3).limit, 0, "a negative limit keeps none")
        let none = TerminalKeep(limit: 0), f = attachedView()
        none.keep(f, for: "api")
        XCTAssertEqual(none.keys, [])
        XCTAssertTrue(f.core.key == nil, "limit 0 keeps nothing")
        b.detach()
    }

    // MARK: The attach

    /// The spawn's path, argv and env go to the pty unchanged at the view's grid: no dch version probe, no
    /// `--scrollback` appended, no env of the engine's added.
    @MainActor func testTheAttachHandsTheSpawnOverUnchanged() {
        let r = TerminalView.request(Self.spawn)(AgentSessionKey(dir: "", name: "x"), 101, 26)
        XCTAssertEqual(r, AgentTerminalSpawn(exe: "/Users/example/bin/attach", args: ["attach", "api"],
                                             env: ["DCH_SOCKET_DIR": "/Users/example/.dch", "PATH": "/usr/bin:/bin"],
                                             cols: 101, rows: 26))
        let v = TerminalView(look: TerminalLook())
        v.attach(Self.spawn)
        XCTAssertEqual(v.core.request(AgentSessionKey(dir: "", name: "y"), 80, 24),
                       AgentTerminalSpawn(exe: Self.spawn.path, args: Self.spawn.args, env: Self.spawn.env, cols: 80, rows: 24))
        v.detach()
        XCTAssertTrue(v.core.key == nil)
    }

    /// A view in an offscreen window (never shown or key) whose spawns run on a real pty and are recorded.
    @MainActor private final class Rig {
        let view = TerminalView(look: TerminalLook())
        let window = OffscreenWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400), styleMask: [.titled],
                                     backing: .buffered, defer: false)
        var spawned: [AgentTerminalSpawn] = []
        var exits: [String?] = []

        init() {
            _ = NSApplication.shared
            view.core.drainFrame = 0
            view.core.spawn = { [unowned self] r, io in
                spawned.append(r)
                return try PtyChild(exe: r.exe, args: r.args, env: r.env, cols: r.cols, rows: r.rows,
                                    onOutput: io.output, onExit: io.exit)
            }
            view.onExit = { [unowned self] in exits.append($0) }
            window.isReleasedWhenClosed = false
            window.contentView = view
        }

        func tearDown() {
            view.detach()
            window.contentView = nil
        }
    }

    /// An executable fake attach in a temp dir: prints `hello-<arg>-<$MARK>`, then runs `then`.
    private func fakeAttach(then: String = "") throws -> URL {
        let script = tempDir().appendingPathComponent("fake-attach")
        try "#!/bin/sh\nprintf 'hello-%s-%s\\r\\n' \"$1\" \"$MARK\"\n\(then)\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script
    }

    /// A fake script in a temp dir prints its argument and an env value; the view runs it on a real pty through the
    /// spawn's path, args and env, the surface draws it and screenText() reads it back; its exit 0 is an end (onExit nil).
    @MainActor func testAttachRunsTheSpawnAndTheScreenShowsItsOutput() throws {
        let backing = TerminalLook.backing   // the show sets the one static (the window's scale): restored below
        defer { TerminalLook.backing = backing }
        let script = try fakeAttach()
        let rig = Rig()
        defer { rig.tearDown() }
        rig.view.attach(BackendSpawn(path: script.path, args: ["one"], env: ["MARK": "known-env", "PATH": "/usr/bin:/bin"]))
        XCTAssertTrue(spin(until: 10) { rig.view.screenText().contains("hello-one-known-env") }, "the script's line is on screen")
        XCTAssertEqual(rig.spawned.count, 1)
        XCTAssertEqual(rig.spawned.last?.exe, script.path)
        XCTAssertEqual(rig.spawned.last?.args, ["one"])
        XCTAssertEqual(rig.spawned.last?.env, ["MARK": "known-env", "PATH": "/usr/bin:/bin"])
        XCTAssertTrue(spin(until: 10) { !rig.exits.isEmpty }, "the script's exit reached onExit")
        XCTAssertEqual(rig.exits.count, 1)
        XCTAssertTrue(rig.exits.last == .some(nil), "exit 0 with no live session: the session ended")
        XCTAssertFalse(rig.window.isVisible, "never shown")
        XCTAssertFalse(rig.window.isKeyWindow)
    }

    /// One attach at a time: a second attach ends the first client (none kept, no onExit for the switch), and a look
    /// change on the open surface reconfigures the view's ghostty app.
    @MainActor func testASecondAttachEndsTheFirstAndALookChangeReconfigures() throws {
        let backing = TerminalLook.backing
        defer { TerminalLook.backing = backing }
        let script = try fakeAttach(then: "exec /bin/cat")
        let rig = Rig()
        defer { rig.tearDown() }
        let env = ["MARK": "live", "PATH": "/usr/bin:/bin"]
        rig.view.attach(BackendSpawn(path: script.path, args: ["a"], env: env))
        XCTAssertTrue(spin(until: 10) { rig.view.screenText().contains("hello-a-live") }, "the first client is live")
        let before = rig.view.controller.terminalConfiguration
        rig.view.look = TerminalLook(fontFamily: "Menlo")
        XCTAssertNotEqual(rig.view.controller.terminalConfiguration, before, "the open surface took the new look")
        rig.view.attach(BackendSpawn(path: script.path, args: ["b"], env: env))
        XCTAssertTrue(spin(until: 10) { rig.view.screenText().contains("hello-b-live") }, "the second client is live")
        XCTAssertEqual(rig.spawned.map(\.args), [["a"], ["b"]])
        XCTAssertTrue(rig.view.core.keptKeys.isEmpty, "the first client ended, not kept")
        _ = spin(until: 0.3) { false }
        XCTAssertEqual(rig.exits.count, 0, "a switch of ours is no exit")
    }

    /// What a dropped view leaves behind: its client (held weakly, so the test keeps nothing alive) and its onExit calls.
    @MainActor private final class DropBox {
        weak var child: PtyChild?
        var exits: [String?] = []
    }

    /// QA q1793 r1: a view ARC drops while attached (taken out of its window, the last reference gone) ends its client
    /// as detach() does: the fake client traps SIGHUP and writes a file, and the client is reaped; onExit stays silent.
    @MainActor func testDroppingAnAttachedViewEndsItsClient() throws {
        let backing = TerminalLook.backing
        defer { TerminalLook.backing = backing }
        let hup = tempDir().appendingPathComponent("hup")
        // Bounded (60 s at most), so a client nothing ends still goes on its own.
        let script = try fakeAttach(then: #"""
            trap 'echo hup > "$HUPFILE"; exit 0' HUP
            i=0; while [ $i -lt 600 ]; do /bin/sleep 0.1; i=$((i+1)); done
            """#)
        let box = DropBox()
        let window = OffscreenWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400), styleMask: [.titled],
                                     backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        _ = NSApplication.shared
        weak var gone: TerminalView?
        var pid: pid_t?
        defer {
            // Only if the row failed: the pid this row recorded, while its PtyChild has not reaped it.
            if let pid, box.child?.clientPid == pid { _ = Darwin.kill(pid, SIGKILL) }
        }
        autoreleasepool {
            let v = TerminalView(look: TerminalLook())
            v.core.drainFrame = 0
            v.core.spawn = { [box] r, io in
                let c = try PtyChild(exe: r.exe, args: r.args, env: r.env, cols: r.cols, rows: r.rows,
                                     onOutput: io.output, onExit: io.exit)
                box.child = c
                return c
            }
            v.onExit = { [box] in box.exits.append($0) }
            window.contentView = v
            v.attach(BackendSpawn(path: script.path, args: ["drop"],
                                  env: ["MARK": "live", "HUPFILE": hup.path, "PATH": "/usr/bin:/bin"]))
            XCTAssertTrue(spin(until: 10) { v.screenText().contains("hello-drop-live") }, "the client is live")
            pid = box.child?.clientPid
            gone = v
            window.contentView = nil
        }
        XCTAssertTrue(pid != nil, "the client ran")
        XCTAssertTrue(spin(until: 2) { gone == nil }, "nothing keeps a dropped view alive")
        let ended = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: hup.path)
        }, object: nil)
        wait(for: [ended], timeout: 10)
        XCTAssertTrue(spin(until: 5) { box.child?.clientPid == nil }, "the client was reaped")
        _ = spin(until: 0.3) { false }
        XCTAssertEqual(box.exits.count, 0, "a dropped view's detach is no exit")
    }

    /// The program's window title reaches onTitle (libghostty's set_title through the host view).
    @MainActor func testTheTitleReachesOnTitle() {
        let v = TerminalView(look: TerminalLook())
        var titles: [String] = []
        v.onTitle = { titles.append($0) }
        v.host.terminalDidChangeTitle("api: build")
        XCTAssertEqual(titles, ["api: build"])
    }
}
