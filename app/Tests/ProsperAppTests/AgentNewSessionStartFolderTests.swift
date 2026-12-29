import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2526: where a new session or shell starts. The picker (AgentNewSession.startFolder) is pure: folders are fakes under
/// /Users/example with an injected `exists`, and one row uses a temp dir with the real folder check. The Settings rows
/// write only the XCTest in-memory store (Preferences.defaults), saved and put back per test.
@MainActor
final class AgentNewSessionStartFolderTests: XCTestCase {
    static let home = "/Users/example"
    static let present: Set<String> = ["/Users/example", "/Users/example/live", "/Users/example/start", "/Users/example/last",
                                       "/Users/example/fixed"]
    static func exists(_ p: String) -> Bool { present.contains(p) }

    func pick(_ mode: AgentNewSession.StartFolder, _ focused: AgentNewSession.FocusedFolder?, last: String? = nil,
              fixed: String? = nil) -> AgentNewSession.StartPick {
        AgentNewSession.startFolder(mode: mode, focused: focused, last: last, fixed: fixed, home: Self.home, exists: Self.exists)
    }

    func folder(_ mode: AgentNewSession.StartFolder, _ focused: AgentNewSession.FocusedFolder?, last: String? = nil,
                fixed: String? = nil) -> String {
        pick(mode, focused, last: last, fixed: fixed).folder
    }

    static let both = AgentNewSession.FocusedFolder(live: "/Users/example/live", start: "/Users/example/start")

    // MARK: Focused session's folder (the default)

    /// The live folder (the transcript's cwd) wins over the start folder, and both over the last used one.
    func testFocusedTakesTheLiveFolderOverTheStartFolder() {
        XCTAssertEqual(pick(.focused, Self.both, last: "/Users/example/last"),
                       AgentNewSession.StartPick(folder: "/Users/example/live", note: nil))
    }

    /// No live folder known (a shell, no transcript), an empty one, or one that went: the start folder.
    func testFocusedTakesTheStartFolderWithoutALiveOne() {
        let last = "/Users/example/last"
        XCTAssertEqual(folder(.focused, .init(live: nil, start: "/Users/example/start"), last: last), "/Users/example/start")
        XCTAssertEqual(folder(.focused, .init(live: "", start: "/Users/example/start"), last: last), "/Users/example/start")
        XCTAssertEqual(folder(.focused, .init(live: "/Users/example/gone", start: "/Users/example/start"), last: last),
                       "/Users/example/start", "a live folder that went")
    }

    /// A remote focused session: its folders are another Mac's, so the last used folder, else home.
    func testFocusedRemoteSessionFallsBack() {
        var remote = Self.both
        remote.remote = true
        XCTAssertEqual(folder(.focused, remote, last: "/Users/example/last"), "/Users/example/last")
        XCTAssertEqual(folder(.focused, remote), Self.home)
    }

    /// No focused session: the last used folder, else home.
    func testNoFocusedSessionFallsBack() {
        XCTAssertEqual(folder(.focused, nil, last: "/Users/example/last"), "/Users/example/last")
        XCTAssertEqual(folder(.focused, nil), Self.home)
        XCTAssertEqual(folder(.focused, .init(live: nil, start: nil)), Self.home, "a session that says no folder")
    }

    /// The session's folders and the last used one all missing: home, and nothing to say.
    func testFocusedMissingFoldersFallBackToHome() {
        let gone = AgentNewSession.FocusedFolder(live: "/Users/example/gone", start: "/Users/example/gone2")
        XCTAssertEqual(folder(.focused, gone, last: "/Users/example/last"), "/Users/example/last")
        XCTAssertEqual(pick(.focused, gone, last: "/Users/example/gone3"), AgentNewSession.StartPick(folder: Self.home, note: nil))
    }

    // MARK: Last used folder (#847's order)

    func testLastUsedWinsOverTheFocusedSession() {
        XCTAssertEqual(folder(.last, Self.both, last: "/Users/example/last"), "/Users/example/last")
    }

    /// A last folder that went (or none): the focused session's folder, else home; a remote one never.
    func testLastUsedMissingFallsBackToTheSessionThenHome() {
        XCTAssertEqual(folder(.last, Self.both, last: "/Users/example/gone"), "/Users/example/live")
        XCTAssertEqual(folder(.last, .init(live: nil, start: "/Users/example/start")), "/Users/example/start")
        XCTAssertEqual(folder(.last, nil, last: "/Users/example/gone"), Self.home)
        var remote = Self.both
        remote.remote = true
        XCTAssertEqual(folder(.last, remote), Self.home)
    }

    // MARK: This folder

    /// The fixed folder wins over every other, "~/" expanded.
    func testFixedFolderWinsOverEverything() {
        XCTAssertEqual(pick(.fixed, Self.both, last: "/Users/example/last", fixed: "/Users/example/fixed"),
                       AgentNewSession.StartPick(folder: "/Users/example/fixed", note: nil))
        XCTAssertEqual(folder(.fixed, nil, fixed: "~/fixed"), "/Users/example/fixed")
        XCTAssertEqual(folder(.fixed, nil, fixed: "~"), Self.home)
    }

    /// A fixed folder that went: home, with the line that says so (never the session's or the last one).
    func testFixedFolderMissingFallsBackToHomeAndSaysSo() {
        XCTAssertEqual(pick(.fixed, Self.both, last: "/Users/example/last", fixed: "/Users/example/gone"),
                       AgentNewSession.StartPick(folder: Self.home, note: "~/gone is missing: starting in ~"))
    }

    /// None chosen yet (unset, empty or blank): home, and nothing to say.
    func testFixedFolderNotChosenIsHome() {
        for f in [nil, "", "  "] as [String?] {
            XCTAssertEqual(pick(.fixed, Self.both, last: "/Users/example/last", fixed: f),
                           AgentNewSession.StartPick(folder: Self.home, note: nil), "\(String(describing: f))")
        }
    }

    /// The real folder check on a temp dir as home: a made folder is taken, a missing one is not.
    func testRealFolderCheckOnATempHome() throws {
        let home = tempDir().path, made = home + "/work"
        try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: true)
        func run(_ live: String) -> String {
            AgentNewSession.startFolder(mode: .focused, focused: .init(live: live, start: nil), last: nil, fixed: nil,
                                        home: home, exists: { AgentIsland.isFolder($0) }).folder
        }
        XCTAssertEqual(run(made), made)
        XCTAssertEqual(run("~/work"), made, "~ is the given home")
        XCTAssertEqual(run(home + "/missing"), home)
    }

    // MARK: Settings

    static let keys = ["agentWindowNewSessionStart", "agentWindowNewSessionFixedFolder"]

    func withKeys(_ body: () throws -> Void) rethrows {
        let saved = Self.keys.map { Preferences.defaults.object(forKey: $0) }
        defer { for (k, v) in zip(Self.keys, saved) { Preferences.defaults.set(v, forKey: k) } }
        for k in Self.keys { Preferences.defaults.removeObject(forKey: k) }
        try body()
    }

    /// The choice round-trips under its key; unset or unknown reads as the focused session's folder; per Mac.
    func testStartChoiceRoundTrips() {
        withKeys {
            XCTAssertEqual(Preferences.agentWindowNewSessionStart, .focused, "the default")
            for c in AgentNewSession.StartFolder.allCases {
                Preferences.agentWindowNewSessionStart = c
                XCTAssertEqual(Preferences.defaults.string(forKey: "agentWindowNewSessionStart"), c.rawValue)
                XCTAssertEqual(Preferences.agentWindowNewSessionStart, c)
            }
            Preferences.defaults.set("elsewhere", forKey: "agentWindowNewSessionStart")
            XCTAssertEqual(Preferences.agentWindowNewSessionStart, .focused, "unknown: the default")
            XCTAssertEqual(AgentNewSession.StartFolder.allCases.map(\.label),
                           ["Focused session's folder", "Last used folder", "This folder"])
            for k in Self.keys { XCTAssertFalse(SyncedKeys.isSynced(k), "\(k) is per Mac") }
        }
    }

    /// This folder's path round-trips under its key; unset reads nil.
    func testFixedFolderRoundTrips() {
        withKeys {
            XCTAssertTrue(Preferences.agentWindowNewSessionFixedFolder == nil)
            Preferences.agentWindowNewSessionFixedFolder = "/Users/example/fixed"
            XCTAssertEqual(Preferences.defaults.string(forKey: "agentWindowNewSessionFixedFolder"), "/Users/example/fixed")
            XCTAssertEqual(Preferences.agentWindowNewSessionFixedFolder, "/Users/example/fixed")
            Preferences.agentWindowNewSessionFixedFolder = nil
            XCTAssertTrue(Preferences.agentWindowNewSessionFixedFolder == nil)
        }
    }

    /// The row's line per choice, This folder's path abbreviated; the chooser's answer (never shown here) as stored.
    @MainActor
    func testSettingsRowLineAndChooserAnswer() {
        XCTAssertEqual(AgentSessionsSection.startLabel, "New sessions start in")
        XCTAssertEqual(AgentSessionsSection.startHint(.fixed, fixed: "/Users/example/fixed", home: Self.home), "~/fixed")
        XCTAssertEqual(AgentSessionsSection.startHint(.fixed, fixed: "", home: Self.home), "No folder chosen yet: your home folder.")
        XCTAssertNotEqual(AgentSessionsSection.startHint(.focused, fixed: "", home: Self.home),
                          AgentSessionsSection.startHint(.last, fixed: "", home: Self.home))
        XCTAssertTrue(AgentSessionsSection.chosen(nil) == nil, "cancelled: the folder stays")
        XCTAssertEqual(AgentSessionsSection.chosen(URL(fileURLWithPath: "/Users/example/fixed", isDirectory: true)), "/Users/example/fixed")
    }
}

/// #2526 on the model: ⌘N's form, ⇧⌘N and an empty pane's New shell go through newSessionStart. Fakes only: the spawn is
/// the recorder, folders exist by the newSessionModel rule (under /Users/example, not ending "missing").
extension AgentWindowD1Tests {
    /// A live session with a start folder (dch's cwd) and, with `live`, a transcript that says it is in `live` now.
    /// `dir`: a caller that is not the running test gives its own tempDir(); a teardown block of this instance never runs then.
    func startFolderSession(_ name: String, start: String, live: String? = nil, dir: URL? = nil) throws -> AgentSession {
        var path: String?
        if let live {
            let url = (dir ?? tempDir()).appendingPathComponent("0b7c2f3e-1111-2222-3333-444455556666.jsonl")
            try write(url, [entry("user", ["cwd": live, "message": ["role": "user", "content": "hi"]])])
            path = url.path
        }
        var s = session(name, .idle, path: path)
        s.cwd = start
        return s
    }

    /// Default (focused): the form and ⇧⌘N start in the focused session's live folder, else its start folder, over the
    /// last used one; every start still records the last used folder.
    @MainActor
    func testAgentWindowNewSessionStartFolderFollowsTheFocusedSession() throws {
        try withNewSessionPrefs {
            Preferences.agentWindowNewSessionFolder = "/Users/example/last"
            let api = try startFolderSession("api", start: "/Users/example/api-start", live: "/Users/example/api-now")
            let web = try startFolderSession("web", start: "/Users/example/web-start")
            let spawns = SpawnCalls(), m = newSessionModel(store([api, web]), spawns)
            defer { m.close() }
            m.select(.live(api.key))
            XCTAssertEqual(m.transcript.cwd, "/Users/example/api-now")
            m.openNewSession()
            XCTAssertEqual(m.newSession?.folder, "~/api-now", "the live folder")
            XCTAssertTrue(m.newSession?.status == nil)
            m.cancelNewSession()
            m.select(.live(web.key))
            m.openNewSession()
            XCTAssertEqual(m.newSession?.folder, "~/web-start", "no transcript: the start folder")
            m.cancelNewSession()
            XCTAssertTrue(m.startShell())
            XCTAssertEqual(spawns.calls.last?.folder, "/Users/example/web-start", "⇧⌘N: the same folder")
            spawns.done.last?(AgentSessionKey(dir: "/tmp/dch-test", name: spawns.calls.last?.name ?? "?"), nil)
            XCTAssertEqual(Preferences.agentWindowNewSessionFolder, "/Users/example/web-start", "the last used folder is still kept")
            // Nothing focused: the last used folder.
            m.select(nil)
            m.openNewSession()
            XCTAssertEqual(m.newSession?.folder, "~/web-start")
            m.cancelNewSession()
        }
    }

    /// Last used folder (Settings): #847's order, the last folder over the focused session's.
    @MainActor
    func testAgentWindowNewSessionStartFolderLastUsedSetting() throws {
        try withNewSessionPrefs {
            Preferences.agentWindowNewSessionStart = .last
            Preferences.agentWindowNewSessionFolder = "/Users/example/last"
            let web = try startFolderSession("web", start: "/Users/example/web-start")
            let spawns = SpawnCalls(), m = newSessionModel(store([web]), spawns)
            defer { m.close() }
            m.select(.live(web.key))
            m.openNewSession()
            XCTAssertEqual(m.newSession?.folder, "~/last")
            m.cancelNewSession()
            XCTAssertTrue(m.startShell())
            XCTAssertEqual(spawns.calls.last?.folder, "/Users/example/last")
        }
    }

    /// This folder (Settings): every new session and shell; missing, home, said on the form's line and the dir line.
    @MainActor
    func testAgentWindowNewSessionStartFolderFixedSettingAndMissingNote() throws {
        try withNewSessionPrefs {
            Preferences.agentWindowNewSessionStart = .fixed
            Preferences.agentWindowNewSessionFixedFolder = "/Users/example/fixed"
            Preferences.agentWindowNewSessionFolder = "/Users/example/last"
            let web = try startFolderSession("web", start: "/Users/example/web-start")
            let spawns = SpawnCalls(), m = newSessionModel(store([web]), spawns)
            defer { m.close() }
            m.select(.live(web.key))
            m.openNewSession()
            XCTAssertEqual(m.newSession?.folder, "~/fixed")
            XCTAssertTrue(m.newSession?.status == nil)
            m.cancelNewSession()
            XCTAssertTrue(m.startShell())
            XCTAssertEqual(spawns.calls.last?.folder, "/Users/example/fixed")
            XCTAssertTrue(m.dirLine == nil, "nothing to say")
            // Gone: home, and both places say so.
            Preferences.agentWindowNewSessionFixedFolder = "/Users/example/fixed-missing"
            let note = "~/fixed-missing is missing: starting in ~"
            XCTAssertTrue(m.startShell())
            XCTAssertEqual(spawns.calls.last?.folder, "/Users/example")
            XCTAssertEqual(m.dirLine?.text, note, "the dir line says why")
            m.openNewSession()
            XCTAssertEqual(m.newSession?.folder, "~")
            XCTAssertEqual(m.newSessionStatus, note, "the form says why")
            m.cancelNewSession()
            // A folder given by the caller (an agent's sessions.new, a group's New session here) is never overridden.
            m.openNewSession(folder: "/Users/example/given")
            XCTAssertEqual(m.newSession?.folder, "~/given")
            XCTAssertTrue(m.newSession?.status == nil)
            m.cancelNewSession()
        }
    }

    /// #2536: the host picker back to this Mac says the fixed folder is missing, as openNewSession does; a remote host
    /// keeps no line; an existing fixed folder has none to say.
    @MainActor
    func testAgentWindowNewSessionHostBackToThisMacKeepsTheMissingFolderNote() throws {
        try withNewSessionPrefs {
            Preferences.agentWindowNewSessionStart = .fixed
            Preferences.agentWindowNewSessionFixedFolder = "/Users/example/fixed-missing"
            let note = "~/fixed-missing is missing: starting in ~"
            let m = newSessionModel(store([]), SpawnCalls())
            defer { m.close() }
            m.openNewSession()
            XCTAssertEqual(m.newSessionStatus, note, "the form opens with the note")
            m.setNewSessionHost("example-host")
            XCTAssertEqual(m.newSession?.host, "example-host")
            XCTAssertTrue(m.newSession?.status == nil, "a remote host: no note")
            m.setNewSessionHost(nil)
            XCTAssertTrue(m.newSession?.host == nil)
            XCTAssertEqual(m.newSession?.folder, "~")
            XCTAssertEqual(m.newSessionStatus, note, "back on this Mac: the same note")
            m.cancelNewSession()
            // An existing fixed folder: no note, before or after.
            Preferences.agentWindowNewSessionFixedFolder = "/Users/example/fixed"
            m.openNewSession()
            m.setNewSessionHost("example-host")
            m.setNewSessionHost(nil)
            XCTAssertEqual(m.newSession?.folder, "~/fixed")
            XCTAssertTrue(m.newSession?.status == nil, "the folder exists: nothing to say")
            m.cancelNewSession()
        }
    }

    /// A new pane (Split, then its card's New shell): the empty focused pane takes the folder of the pane the focus left.
    /// That pane's session gone, or no pane before it: the fallback (the last used folder).
    @MainActor
    func testAgentWindowNewSessionStartFolderNewPaneTakesThePaneFocusedBefore() throws {
        try withPaneMenu(true) { try withNewSessionPrefs {
            Preferences.agentWindowNewSessionFolder = "/Users/example/last"
            let api = try startFolderSession("api", start: "/Users/example/api-start", live: "/Users/example/api-now")
            let st = store([api]), spawns = SpawnCalls(), m = newSessionModel(st, spawns, layouts: layoutSuite())
            defer { m.close() }
            m.paneArea = CGRect(x: 0, y: 0, width: 3000, height: 1000)
            let three = paneLayout([paneTarget("api"), nil, nil])
            let order = three.order
            guard order.count == 3, let a = order.first, let c = order.last else { return XCTFail("three panes") }
            let b = order[order.index(after: order.startIndex)]
            m.adopt(three)
            XCTAssertEqual(m.layout.focused, a)
            XCTAssertEqual(m.transcript.cwd, "/Users/example/api-now")
            XCTAssertEqual(m.newSessionDefaultFolder, "/Users/example/api-now", "the focused pane's session")
            m.focusPane(b)
            XCTAssertEqual(m.layout.focused, b)
            XCTAssertTrue(m.layout.panes.first { $0.id == b }?.target == nil, "the new pane is empty")
            XCTAssertTrue(m.startShell())
            XCTAssertEqual(spawns.calls.last?.folder, "/Users/example/api-now", "the live folder of the pane the focus left")
            // From one empty pane to another: still the last pane that showed a session.
            m.focusPane(c)
            XCTAssertEqual(m.newSessionDefaultFolder, "/Users/example/api-now", "an empty pane is never the one remembered")
            // That session gone: the fallback.
            st.sessions = []
            XCTAssertEqual(m.newSessionDefaultFolder, "/Users/example/last")
        } }
    }
}
