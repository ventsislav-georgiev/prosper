import ProsperExtensionsMac
@testable import ProsperExtensions
import ProsperLauncher
import XCTest
import LuaRuntime
@testable import ProsperApp
@testable import ProsperAgentPool
import ProsperCore

/// In-memory fake of the native host capabilities.
private final class FakeServices: ExtensionHostServices, @unchecked Sendable {
    var clip: String?
    var written: [String] = []
    var prefs: [String: String] = [:]
    var notifications: [(String, String)] = []
    var llmDelay: TimeInterval = 0
    /// Canned HTTP responses keyed by URL; absent key → transport failure (nil).
    var httpResponses: [String: HTTPResponse] = [:]
    /// If non-empty, responses are dequeued in order (for retry tests), taking
    /// precedence over `httpResponses`. A `nil` entry simulates a transport error.
    var httpSequence: [HTTPResponse?] = []
    /// Records every request the extension made (method, url, body).
    var httpRequests: [(method: String, url: String, body: String?)] = []
    var fixedEpoch: Double = 1_700_000_000
    /// Canned focused-window frame for window-management tests.
    var windowFrame: WindowFrame?
    /// Records every setFocusedWindowFrame call (x, y, w, h).
    var windowSets: [(x: Double, y: Double, w: Double, h: Double)] = []

    func clipboardRead() -> String? { clip }
    func clipboardWrite(_ text: String) { written.append(text); clip = text }
    func clipboardHistory(limit: Int) -> [String] { Array(["a", "b", "c", "d"].prefix(limit)) }
    func llmComplete(_ prompt: String) async -> String {
        if llmDelay > 0 { try? await Task.sleep(nanoseconds: UInt64(llmDelay * 1_000_000_000)) }
        return "completed:\(prompt)"
    }
    /// When set, llmTranslate returns this verbatim (staged-snapshot tests).
    var translateJSON: String?
    func llmTranslate(_ text: String, target: String, source: String?) async -> String {
        // Mirrors the live service: a JSON object the host.llm.translate Lua
        // wrapper decodes into { status, primary, detected, candidates }.
        translateJSON ?? "{\"primary\":\"[\(target)]\(text)\",\"detected\":\"\",\"candidates\":[]}"
    }
    /// When set, llmChat returns this verbatim (staged-snapshot tests).
    var chatJSON: String?
    func llmChat(_ prompt: String) async -> String {
        // Mirrors the live service: a JSON object the host.llm.chat Lua wrapper
        // decodes into { status, text }.
        chatJSON ?? "{\"status\":\"done\",\"text\":\"[chat]\(prompt)\"}"
    }
    func shellRun(_ command: String) async -> String { "ran:\(command)" }
    func httpRequest(method: String, url: String, headers: [String: String],
                     body: String?, timeout: TimeInterval) async -> HTTPResponse? {
        httpRequests.append((method, url, body))
        if !httpSequence.isEmpty { return httpSequence.removeFirst() }
        return httpResponses[url]
    }
    func currentEpochSeconds() -> Double { fixedEpoch }
    func focusedWindowFrame() -> WindowFrame? { windowFrame }
    func setFocusedWindowFrame(x: Double, y: Double, width: Double, height: Double) -> Bool {
        windowSets.append((x, y, width, height))
        return true
    }
    func prefGet(extensionID: String, key: String) -> String? { prefs[key] }
    func prefSet(extensionID: String, key: String, value: String) { prefs[key] = value }
    func notify(title: String, body: String) { notifications.append((title, body)) }
    /// Canned subdirectory listing keyed by tilde-expanded/raw path.
    var directories: [String: [String]] = [:]
    func listDirectories(_ path: String) -> [String] { directories[path] ?? [] }
    /// Canned JSON array string returned by the app-launcher search.
    var appsResult = "[]"
    func appsSearch(_ query: String) -> String { appsResult }
    /// Records the marshalled file-search options and returns canned JSON. When
    /// `filesSearchHandler` is set it backs the result (e.g. the real engine over a
    /// mock file index), so integration tests exercise the full search path.
    var fileSearches: [String] = []
    var filesResult = "[]"
    var filesSearchHandler: (@Sendable (String) async -> String)?
    func filesSearch(_ optsJSON: String) async -> String {
        fileSearches.append(optsJSON)
        if let h = filesSearchHandler { return await h(optsJSON) }
        return filesResult
    }
    /// Records every built-in file action the extension fired.
    var fileActs: [(id: String, path: String)] = []
    func filesAct(id: String, path: String) { fileActs.append((id, path)) }
    /// Records durable-timer schedule/cancel calls + log/env reads.
    var timerSchedules: [(id: String, every: Bool, seconds: Double, handler: String)] = []
    var timerCancels: [String] = []
    var logs: [(level: String, message: String)] = []
    var env: [String: String] = [:]
    func timerSchedule(extensionID: String, id: String, every: Bool, seconds: Double, handler: String) {
        timerSchedules.append((id, every, seconds, handler))
    }
    func timerCancel(extensionID: String, id: String) { timerCancels.append(id) }
    /// Ids timerIsScheduled answers true for, beyond what was scheduled (a persisted blob's ids).
    var timerPersisted: Set<String> = []
    var timerAsks: [String] = []
    func timerIsScheduled(extensionID: String, id: String) -> Bool {
        timerAsks.append(id)
        return timerPersisted.contains(id) || timerSchedules.contains { $0.id == id }
    }
    func log(level: String, message: String) { logs.append((level, message)) }
    func envGet(_ name: String) -> String? { env[name] }

    // --- Hammerspoon-parity surface (§G/§P/§F/§D/§E/§O/§Q) recording ---
    var appLaunches: [String] = []
    var appHides: [String] = []
    var frontmostJSON = #"{"name":"Safari","bundleID":"com.apple.Safari","pid":42}"#
    var windowCounts: [String: Int] = ["com.apple.Safari": 3]
    func appLaunchOrFocus(_ nameOrBundleID: String) { appLaunches.append(nameOrBundleID) }
    func appFrontmostJSON() -> String { frontmostJSON }
    func appWindowCount(bundleID: String) -> Int { windowCounts[bundleID] ?? 0 }
    func appHide(bundleID: String) { appHides.append(bundleID) }

    var menusJSON = #"[{"id":"7:0","path":["File"],"title":"Export…","shortcut":"⇧⌘E"}]"#
    var menuPresses: [String] = []
    func menusList() -> String { menusJSON }
    func menusPress(_ id: String) -> Bool { menuPresses.append(id); return id.hasPrefix("7:") }

    var scripts: [String] = []
    var scriptResult = #"{"ok":true,"output":"done","error":""}"#
    func runAppleScript(_ source: String) -> String { scripts.append(source); return scriptResult }

    var currentKbd = "com.apple.keylayout.US"
    var kbdSets: [String] = []
    func keyboardCurrentSource() -> String { currentKbd }
    func keyboardLayoutsJSON() -> String { #"[{"id":"com.apple.keylayout.US","name":"U.S."}]"# }
    func keyboardSetSource(_ id: String) -> Bool { kbdSets.append(id); return true }

    var keyRulesJSON: [String] = []
    var keyStrokes: [String] = []
    var keySystems: [String] = []
    func keysSetRules(extensionID: String, json: String) { keyRulesJSON.append(json) }
    func keysStroke(_ spec: String) { keyStrokes.append(spec) }
    func keysSystem(_ name: String) { keySystems.append(name) }

    var urlOpens: [(String, String?)] = []
    var defaultBrowser = "com.apple.Safari"
    var setDefaults: [String] = []
    func urlOpen(_ url: String, bundleID: String?) -> Bool { urlOpens.append((url, bundleID)); return true }
    func urlDefaultBrowser() -> String { defaultBrowser }
    func urlSetDefaultBrowser(_ bundleID: String) -> Bool { setDefaults.append(bundleID); return true }

    var existsPaths: Set<String> = ["/tmp"]
    var watches: [(path: String, handler: String)] = []
    var unwatches: [String] = []
    func fsExists(_ path: String) -> Bool { existsPaths.contains(path) }
    func fsAttributesJSON(_ path: String) -> String { #"{"exists":true,"isDir":true,"size":0,"mtime":1700000000}"# }
    func fsWatch(extensionID: String, path: String, handler: String, hideSecrets: Bool) { watches.append((path, handler)) }
    func fsUnwatch(extensionID: String, path: String) { unwatches.append(path) }

    let lock = NSLock()
    var remoteWakes: [(ac: Double, batt: Double, floor: Int)] = []
    func caffeinateSetRemoteWake(extensionID: String, enabled: Bool, deviceID: String, intervalAC: Double, intervalBatt: Double, batteryFloor: Int) async {
        // Mirror the live sink (reportWakeMeta): a non-finite interval raises an
        // uncatchable NSInvalidArgumentException here, aborting the test process.
        _ = try? JSONSerialization.data(withJSONObject: ["intervalAC": intervalAC, "intervalBatt": intervalBatt])
        lock.withLock { remoteWakes.append((intervalAC, intervalBatt, batteryFloor)) }
    }
    var killedPids: [Int32] = []
    func processKill(pid: Int32, force: Bool) -> String? { killedPids.append(pid); return nil }
    var refusalPids: [Int32] = []
    func processKillRefusal(pid: Int32) -> String? { refusalPids.append(pid); return pid <= 1 ? "system pid" : nil }
}

final class ExtensionHostAPITests: XCTestCase {

    private struct OffMainTimeout: Error {}

    /// Run a closure off the main thread (host async bridge blocks its thread).
    /// Throws when the body has not finished within `timeout`, so the test ends
    /// there instead of reading FakeServices state the late body still mutates.
    private func offMain(timeout: TimeInterval = 10, _ body: @escaping () throws -> Void) throws {
        let exp = XCTestExpectation(description: "offMain")
        var thrown: Error?
        DispatchQueue.global().async {
            do { try body() } catch { thrown = error }
            exp.fulfill()
        }
        guard XCTWaiter().wait(for: [exp], timeout: timeout) == .completed else {
            XCTFail("offMain body did not finish within \(timeout)s")
            throw OffMainTimeout()
        }
        if let thrown { XCTFail("threw: \(thrown)") }
    }

    func testHostNamespaceAssembledAndRawHidden() throws {
        let lua = try LuaRuntime()
        try ExtensionHost(extensionID: "com.test", services: FakeServices()).install(into: lua)
        try lua.run("""
        function probe()
            return tostring(type(host)) .. ',' .. tostring(__h_clip_read) .. ',' ..
                   tostring(type(host.clipboard.read)) .. ',' .. tostring(type(host.llm.complete))
        end
        """)
        XCTAssertEqual(try lua.callGlobal("probe"), "table,nil,function,function")
    }

    func testTimerLogEnvSurface() throws {
        let lua = try LuaRuntime()
        let svc = FakeServices()
        svc.env["EDITOR"] = "vim"
        try ExtensionHost(extensionID: "com.test", services: svc).install(into: lua)
        try lua.run("""
        function t_after()  host.timer.schedule{ id='expiry', after=120, handler='on_expiry' }; return 'ok' end
        function t_every()  host.timer.schedule{ id='tick',   every=5,   handler='on_tick'   }; return 'ok' end
        function t_cancel() host.timer.cancel('expiry'); return 'ok' end
        function t_log()    host.log.warn('careful'); return 'ok' end
        function t_env()    return host.env.get('EDITOR') or 'none' end
        """)
        XCTAssertEqual(try lua.callGlobal("t_after"), "ok")
        XCTAssertEqual(try lua.callGlobal("t_every"), "ok")
        XCTAssertEqual(try lua.callGlobal("t_cancel"), "ok")
        XCTAssertEqual(try lua.callGlobal("t_log"), "ok")
        XCTAssertEqual(try lua.callGlobal("t_env"), "vim")
        XCTAssertEqual(svc.timerSchedules.count, 2)
        let after = try XCTUnwrap(svc.timerSchedules.first)
        XCTAssertEqual(after.id, "expiry")
        XCTAssertFalse(after.every)
        XCTAssertEqual(after.seconds, 120)
        XCTAssertEqual(after.handler, "on_expiry")
        let every = try XCTUnwrap(svc.timerSchedules.dropFirst().first)
        XCTAssertTrue(every.every)
        XCTAssertEqual(every.seconds, 5)
        XCTAssertEqual(svc.timerCancels, ["expiry"])
        XCTAssertEqual(svc.logs.first?.level, "warn")
    }

    func testTimerSchedulerOneShotFiresAndIsDurable() {
        let defaults = scratchDefaults("timer-test")
        let scheduler = TimerScheduler(store: defaults)
        let fired = expectation(description: "timer fired")
        var got: (String, String, String)?
        scheduler.deliver = { extID, handler, payload in
            got = (extID, handler, payload)
            fired.fulfill()
        }
        scheduler.schedule(extID: "com.test", id: "expiry", every: false, seconds: 0.1, handler: "on_expiry")
        wait(for: [fired], timeout: 2)
        XCTAssertEqual(got?.0, "com.test")
        XCTAssertEqual(got?.1, "on_expiry")
        XCTAssertTrue(got?.2.contains("\"id\":\"expiry\"") == true)
    }

    /// #1165: TimerScheduler.isScheduled after a fire: a one-shot that fired is gone, a repeating timer
    /// stays, another extension's id reads false, a cancel reads false. A private scheduler over a scratch
    /// store; `deliver` is a recorder on the scheduler's queue (nothing runs), as in the row above.
    func testTimerSchedulerIsScheduledAfterAFireAndPerOwner() {
        let scheduler = TimerScheduler(store: scratchDefaults("timer-scheduled"))
        defer { scheduler.cancelAll(extID: "com.test") }
        let once = expectation(description: "one-shot fired")
        let tick = expectation(description: "repeating fired")
        tick.assertForOverFulfill = false
        scheduler.deliver = { _, handler, _ in (handler == "on_once" ? once : tick).fulfill() }
        scheduler.schedule(extID: "com.test", id: "once", every: false, seconds: 0.05, handler: "on_once")
        scheduler.schedule(extID: "com.test", id: "tick", every: true, seconds: 0.05, handler: "on_tick")
        wait(for: [once, tick], timeout: 10)
        XCTAssertFalse(scheduler.isScheduled(extID: "com.test", id: "once"), "a one-shot that fired is spent")
        XCTAssertTrue(scheduler.isScheduled(extID: "com.test", id: "tick"), "a repeating timer stays after a fire")
        XCTAssertFalse(scheduler.isScheduled(extID: "com.other", id: "tick"), "another extension's id")
        scheduler.cancel(extID: "com.test", id: "tick")
        XCTAssertFalse(scheduler.isScheduled(extID: "com.test", id: "tick"), "cancelled")
    }

    /// #1165: host.timer.scheduled through the live host and TimerScheduler.shared, run off main on a GCD
    /// queue (offMain), as AsyncExtensionRuntimes.invoke runs the extension's lane (q.async). It answers for
    /// the calling extension's own timer only, changes nothing in the scheduler, and a missing, non-string,
    /// empty, very long or never-scheduled id reads false. The one timer armed is a one-shot an hour out, cancelled before the row ends: nothing fires.
    func testTimerScheduledAnswersForTheCallersOwnTimerFromTheLane() throws {
        let owner = "com.example.hsrunning-\(UUID().uuidString)"
        let other = "com.example.hsrunning-other-\(UUID().uuidString)"
        defer { TimerScheduler.shared.cancelAll(extID: owner) }
        var answers = ""
        try offMain(timeout: 30) {
            dispatchPrecondition(condition: .notOnQueue(.main))
            answers = try Self.timerScheduledAnswers(owner: owner, other: other)
        }
        XCTAssertEqual(answers, "false|true|false|false,false,false,false,false,false,false|true|false",
                       "before arm | owner | other extension | odd ids | after the queries | after cancel")
    }

    /// The body of the row above, on the lane: two extensions' VMs over the live host.
    private static func timerScheduledAnswers(owner: String, other: String) throws -> String {
        let probe = """
        function q(id) return tostring(host.timer.scheduled(id)) end
        function odd()
            local out = {}
            for _, id in ipairs({ {}, true, "", string.rep("x", 1 << 20), "never", 1 }) do
                out[#out + 1] = tostring(host.timer.scheduled(id))
            end
            out[#out + 1] = tostring(host.timer.scheduled())
            return table.concat(out, ",")
        end
        function arm() host.timer.schedule{ id = "hst_1", after = 3600, handler = "h" }; return "ok" end
        function stop() host.timer.cancel("hst_1"); return "ok" end
        """
        let a = try LuaRuntime()
        try ExtensionHost(extensionID: owner, services: LiveExtensionHostServices.shared).install(into: a)
        try a.run(probe)
        let b = try LuaRuntime()
        try ExtensionHost(extensionID: other, services: LiveExtensionHostServices.shared).install(into: b)
        try b.run(probe)
        var out: [String] = []
        out.append(try a.callGlobal("q", ["hst_1"]) ?? "nil")
        try a.callGlobal("arm")
        out.append(try a.callGlobal("q", ["hst_1"]) ?? "nil")
        out.append(try b.callGlobal("q", ["hst_1"]) ?? "nil")
        out.append(try a.callGlobal("odd") ?? "nil")
        out.append(try a.callGlobal("q", ["hst_1"]) ?? "nil")
        try a.callGlobal("stop")
        out.append(try a.callGlobal("q", ["hst_1"]) ?? "nil")
        return out.joined(separator: "|")
    }

    /// #1175: a number id is stored and read through clua_tostring, so 7 and "7" name one timer;
    /// "" reads false even when the store holds a "" entry (a persisted blob), and services is never asked.
    func testTimerScheduledNumberIDAndEmptyID() throws {
        let lua = try LuaRuntime()
        let svc = FakeServices()
        svc.timerPersisted = [""]
        try ExtensionHost(extensionID: "com.test", services: svc).install(into: lua)
        try lua.run("""
        function t()
            host.timer.schedule{ id = 7, after = 3600, handler = 'h' }
            return table.concat({ tostring(host.timer.scheduled(7)), tostring(host.timer.scheduled("7")),
                                  tostring(host.timer.scheduled(8)), tostring(host.timer.scheduled("")) }, ",")
        end
        """)
        XCTAssertEqual(try lua.callGlobal("t"), "true,true,false,false")
        XCTAssertEqual(svc.timerSchedules.map(\.id), ["7"])
        XCTAssertEqual(svc.timerAsks, ["7", "7", "8"])
    }

    func testTimerFirePayloadEscapesID() throws {
        // A timer id is extension-controlled; a `"` / `\` in it must not corrupt the
        // JSON payload the handler decodes via host.json.
        let payload = TimerScheduler.firePayload(id: #"weird"id\with"#)
        let obj = try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
        XCTAssertEqual(obj?["id"] as? String, #"weird"id\with"#, "id must round-trip through valid JSON")
        // And the common case stays exactly as before.
        XCTAssertEqual(TimerScheduler.firePayload(id: "expiry"), #"{"id":"expiry"}"#)
    }

    @MainActor
    func testAppActivatedGateSkipsPayloadWhenNoSubscriber() {
        let w = SystemEventWatchers()
        var emitted: [(String, String)] = []
        w.emit = { emitted.append(($0, $1)) }

        // No subscriber → gate false → nothing emitted, no payload built.
        w.shouldEmit = { _ in false }
        w.emitAppActivated(bundleID: "com.apple.Safari", name: "Safari", pid: 42)
        XCTAssertTrue(emitted.isEmpty, "app.activated must not emit when nothing subscribes")

        // Subscriber present → emits valid JSON carrying the fields.
        w.shouldEmit = { $0 == "app.activated" }
        w.emitAppActivated(bundleID: "com.apple.Safari", name: "Safari", pid: 42)
        XCTAssertEqual(emitted.count, 1)
        XCTAssertEqual(emitted.first?.0, "app.activated")
        let obj = try? JSONSerialization.jsonObject(with: Data((emitted.first?.1 ?? "").utf8)) as? [String: Any]
        XCTAssertEqual(obj?["bundleID"] as? String, "com.apple.Safari")
        XCTAssertEqual(obj?["pid"] as? Int, 42)
    }

    /// #431: macOS clobbers our select right after an app switch, so setSource
    /// re-asserts; a re-assert must win the clobber back while focus stays put, and
    /// stand down once ANY app activates — even with no app.activated subscriber
    /// (HyperKey's cycle re-asserts too). Focus is read from the activation stream,
    /// never `frontmostApplication`, which lags the notification.
    @MainActor
    func testKeyboardReassertsUntilAnActivationSupersedesThem() {
        var current = "ABC"
        var selects: [String] = []
        let saved = (KeyboardSource.readCurrent, KeyboardSource.select)
        KeyboardSource.readCurrent = { current }
        KeyboardSource.select = { selects.append($0); current = $0; return true }
        defer { KeyboardSource.readCurrent = saved.0; KeyboardSource.select = saved.1 }

        // Clobbered after the set, nothing activates → the 0.25 s re-assert wins it back.
        _ = KeyboardSource.setSource("BG")
        current = "ABC"
        RunLoop.main.run(until: Date() + 0.4)
        XCTAssertEqual(selects, ["BG", "BG"])
        XCTAssertEqual(current, "BG")

        // Clobbered, then focus moves before the re-asserts fire → both stand down.
        _ = KeyboardSource.setSource("BG")
        current = "ABC"
        let w = SystemEventWatchers()
        w.shouldEmit = { _ in false }
        w.emitAppActivated(bundleID: "com.apple.Safari", name: "Safari", pid: 42)
        RunLoop.main.run(until: Date() + 0.8)
        XCTAssertEqual(selects, ["BG", "BG", "BG"], "a re-assert fired after the user switched apps")
        XCTAssertEqual(current, "ABC")
    }

    /// #431 (QA #237 QM2): a newer setSource cancels the previous one's re-asserts,
    /// so a stale re-assert never reverts e.g. a HyperKey cycle made within 0.6 s.
    @MainActor
    func testKeyboardNewerSetSourceCancelsStaleReasserts() {
        var current = "ABC"
        var selects: [String] = []
        let saved = (KeyboardSource.readCurrent, KeyboardSource.select)
        KeyboardSource.readCurrent = { current }
        KeyboardSource.select = { selects.append($0); current = $0; return true }
        defer { KeyboardSource.readCurrent = saved.0; KeyboardSource.select = saved.1 }

        _ = KeyboardSource.setSource("X")
        _ = KeyboardSource.setSource("Y")
        current = "X" // clobber, no activation
        RunLoop.main.run(until: Date() + 0.8)
        XCTAssertEqual(selects, ["X", "Y", "Y"], "a stale re-assert from the older setSource fired")
        XCTAssertEqual(current, "Y")
    }

    func testClipboardPrefsNotify() throws {
        let lua = try LuaRuntime()
        let svc = FakeServices()
        try ExtensionHost(extensionID: "com.test", services: svc).install(into: lua)
        try offMain {
            try lua.run("""
            function t_clip() host.clipboard.write('hello'); return host.clipboard.read() end
            function t_pref() host.prefs.set('k', 'v'); return host.prefs.get('k') end
            function t_notify() host.notify('Title', 'Body'); return 'ok' end
            function t_hist() return host.clipboard.history(2) end
            """)
            XCTAssertEqual(try lua.callGlobal("t_clip"), "hello")
            XCTAssertEqual(try lua.callGlobal("t_pref"), "v")
            XCTAssertEqual(try lua.callGlobal("t_notify"), "ok")
            XCTAssertEqual(try lua.callGlobal("t_hist"), "a\nb")
        }
        XCTAssertEqual(svc.written, ["hello"])
        XCTAssertEqual(svc.prefs["k"], "v")
        XCTAssertEqual(svc.notifications.first?.0, "Title")
    }

    func testAsyncLLMAndShellBridge() throws {
        let lua = try LuaRuntime()
        try ExtensionHost(extensionID: "com.test", services: FakeServices()).install(into: lua)
        try offMain {
            try lua.run("""
            function t_llm() return host.llm.complete('hi') end
            function t_tr() local r = host.llm.translate('x', 'French'); return r and r.primary or '' end
            function t_sh() return host.shell.run('date') end
            """)
            XCTAssertEqual(try lua.callGlobal("t_llm"), "completed:hi")
            XCTAssertEqual(try lua.callGlobal("t_tr"), "[French]x")
            XCTAssertEqual(try lua.callGlobal("t_sh"), "ran:date")
        }
    }

    func testTranslateWrapperPassesStagedSnapshotWithEmptyPrimary() throws {
        // A staged pipeline snapshot carries `status` before any translation
        // exists; the wrapper must hand it to the extension (which renders a
        // progress row) instead of nil-ing it — nil made the runner show its
        // generic "(done)" placeholder. A status-LESS empty result stays nil.
        let lua = try LuaRuntime()
        let svc = FakeServices()
        try ExtensionHost(extensionID: "com.test", services: svc).install(into: lua)
        try offMain {
            try lua.run("""
            function t_st()
                local r = host.llm.translate('x', 'French')
                if r == nil then return 'nil' end
                return (r.status or '?') .. '|' .. (r.primary or '')
            end
            """)
            svc.translateJSON = #"{"status":"translating","primary":"","detected":"","candidates":[]}"#
            XCTAssertEqual(try lua.callGlobal("t_st"), "translating|")
            svc.translateJSON = #"{"primary":"","detected":"","candidates":[]}"#
            XCTAssertEqual(try lua.callGlobal("t_st"), "nil")
        }
    }

    func testAsyncCallTimeoutReturnsEmpty() throws {
        let lua = try LuaRuntime()
        let svc = FakeServices()
        svc.llmDelay = 2.0  // longer than the 0.2s call timeout below
        try ExtensionHost(extensionID: "com.test", services: svc, callTimeout: 0.2).install(into: lua)
        try offMain {
            try lua.run("function t_slow() return host.llm.complete('hi') end")
            // bridge times out → empty string, never wedges the runtime
            XCTAssertEqual(try lua.callGlobal("t_slow"), "")
        }
    }

    func testAppsSearchDecodesIntoTable() throws {
        let lua = try LuaRuntime()
        let svc = FakeServices()
        svc.appsResult = "[{\"name\":\"Safari\",\"path\":\"/Applications/Safari.app\"}," +
                         "{\"name\":\"Mail\",\"path\":\"/Applications/Mail.app\"}]"
        try ExtensionHost(extensionID: "com.test", services: svc).install(into: lua)
        try offMain {
            try lua.run("""
            function t_apps()
                local a = host.apps.search('a')
                return tostring(#a) .. '|' .. a[1].name .. '|' .. a[1].path .. '|' .. a[2].name
            end
            """)
            XCTAssertEqual(try lua.callGlobal("t_apps"),
                           "2|Safari|/Applications/Safari.app|Mail")
        }
    }

    func testAppsSearchEmptyYieldsEmptyTable() throws {
        let lua = try LuaRuntime()
        try ExtensionHost(extensionID: "com.test", services: FakeServices()).install(into: lua)
        try offMain {
            try lua.run("""
            function t_empty()
                local a = host.apps.search('zzz')
                return tostring(type(a)) .. ',' .. tostring(#a)
            end
            """)
            XCTAssertEqual(try lua.callGlobal("t_empty"), "table,0")
        }
    }

    // MARK: - host.files (search options marshalling + decode, act)

    func testFilesSearchMarshalsOptionsAndDecodesHits() throws {
        let lua = try LuaRuntime()
        let svc = FakeServices()
        svc.filesResult = "[{\"name\":\"notes.txt\",\"path\":\"/Users/me/notes.txt\"," +
                          "\"display\":\"~/notes.txt\",\"isDir\":false,\"kind\":\"Plain Text\"}," +
                          "{\"name\":\"Projects\",\"path\":\"/Users/me/Projects\"," +
                          "\"display\":\"~/Projects\",\"isDir\":true,\"kind\":\"Folder\"}]"
        try ExtensionHost(extensionID: "com.test", services: svc).install(into: lua)
        try offMain {
            try lua.run("""
            function t_files()
                local f = host.files.search{ name = "note", kind = { "pdf" }, ["in"] = "~/Documents" }
                return tostring(#f) .. '|' .. f[1].name .. '|' .. f[1].display .. '|' ..
                       tostring(f[1].isDir) .. '|' .. f[2].name .. '|' .. tostring(f[2].isDir) ..
                       '|' .. f[2].kind
            end
            """)
            XCTAssertEqual(try lua.callGlobal("t_files"),
                           "2|notes.txt|~/notes.txt|false|Projects|true|Folder")
        }
        // The options table was marshalled to JSON the host can decode.
        XCTAssertEqual(svc.fileSearches.count, 1)
        let opts = try XCTUnwrap(svc.fileSearches.first)
        XCTAssertTrue(opts.contains("\"name\""))
        XCTAssertTrue(opts.contains("note"))
        XCTAssertTrue(opts.contains("pdf"))
        XCTAssertTrue(opts.contains("Documents"))
    }

    func testFilesSearchEmptyYieldsEmptyTable() throws {
        let lua = try LuaRuntime()
        try ExtensionHost(extensionID: "com.test", services: FakeServices()).install(into: lua)
        try offMain {
            try lua.run("""
            function t_empty()
                local f = host.files.search{ name = "zzz" }
                return tostring(type(f)) .. ',' .. tostring(#f)
            end
            """)
            XCTAssertEqual(try lua.callGlobal("t_empty"), "table,0")
        }
    }

    func testFilesActForwardsIdAndPath() throws {
        let lua = try LuaRuntime()
        let svc = FakeServices()
        try ExtensionHost(extensionID: "com.test", services: svc).install(into: lua)
        try offMain {
            try lua.run("""
            function t_act()
                host.files.act("file.reveal", "/Users/me/notes.txt")
                return "ok"
            end
            """)
            XCTAssertEqual(try lua.callGlobal("t_act"), "ok")
        }
        XCTAssertEqual(svc.fileActs.count, 1)
        let act = try XCTUnwrap(svc.fileActs.first)
        XCTAssertEqual(act.id, "file.reveal")
        XCTAssertEqual(act.path, "/Users/me/notes.txt")
    }

    // MARK: - host.http (retry, decode, convenience verbs)

    func testHttpSuccessDecodesBodyJSON() throws {
        let lua = try LuaRuntime()
        let svc = FakeServices()
        svc.httpResponses["https://x/api"] =
            HTTPResponse(status: 200, body: #"{"ok":true,"n":7}"#, headers: ["X-Test": "1"])
        try ExtensionHost(extensionID: "com.test", services: svc).install(into: lua)
        try offMain {
            try lua.run("""
            function t() local r = host.http.get('https://x/api')
              if r == nil then return 'nil' end
              return tostring(r.status)..','..tostring(r.ok)..','..tostring(r.json.n)..','..tostring(r.headers['X-Test'])
            end
            """)
            XCTAssertEqual(try lua.callGlobal("t"), "200,true,7,1")
        }
        XCTAssertEqual(svc.httpRequests.count, 1)
        XCTAssertEqual(svc.httpRequests.first?.method, "GET")
    }

    func testHttpRetriesTransientThenSucceeds() throws {
        let lua = try LuaRuntime()
        let svc = FakeServices()
        // First a 500 (retryable), then a transport failure (nil), then 200.
        svc.httpSequence = [
            HTTPResponse(status: 500, body: "", headers: [:]),
            nil,
            HTTPResponse(status: 200, body: #"{"ok":true}"#, headers: [:]),
        ]
        try ExtensionHost(extensionID: "com.test", services: svc).install(into: lua)
        try offMain {
            // retries=3 → up to 4 attempts; backoff tiny so the test is fast.
            try lua.run("""
            function t() local r = host.http.request{ url='https://x/api', retries=3, backoff=0.01 }
              if r == nil then return 'nil' end
              return tostring(r.status)..','..tostring(r.ok)
            end
            """)
            XCTAssertEqual(try lua.callGlobal("t"), "200,true")
        }
        XCTAssertEqual(svc.httpRequests.count, 3)  // 500, nil, 200
    }

    func testHttpExhaustsRetriesReturnsNilAndError() throws {
        let lua = try LuaRuntime()
        let svc = FakeServices()
        svc.httpResponses["https://x/api"] = HTTPResponse(status: 503, body: "", headers: [:])
        try ExtensionHost(extensionID: "com.test", services: svc).install(into: lua)
        try offMain {
            try lua.run("""
            function t() local r, err = host.http.request{ url='https://x/api', retries=1, backoff=0.01 }
              return tostring(r ~= nil)..','..tostring(err)
            end
            """)
            // 503 stays 503 every attempt → resp returned with error string.
            XCTAssertEqual(try lua.callGlobal("t"), "true,http 503")
        }
        XCTAssertEqual(svc.httpRequests.count, 2)  // retries=1 → 2 attempts
    }

    func testHttpRejectsMissingURL() throws {
        let lua = try LuaRuntime()
        try ExtensionHost(extensionID: "com.test", services: FakeServices()).install(into: lua)
        try offMain {
            try lua.run("function t() local r, e = host.http.request{} return tostring(r)..','..tostring(e) end")
            XCTAssertEqual(try lua.callGlobal("t"), "nil,missing url")
        }
    }

    // MARK: - currency system extension (async lane, host.http + host.prefs)

    /// In-repo system-extensions dir (…/app/Sources/ProsperApp/Resources/extensions).
    private func extensionsDir() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperApp/Resources/extensions", isDirectory: true)
    }

    @MainActor
    func testCurrencyExtensionConverts() async throws {
        let dir = extensionsDir()
        try XCTSkipIf(!FileManager.default.fileExists(atPath: dir.path), "extensions dir missing")

        let svc = FakeServices()
        svc.httpResponses["https://open.er-api.com/v6/latest/USD"] = HTTPResponse(
            status: 200,
            body: #"{"result":"success","rates":{"USD":1,"EUR":0.92,"GBP":0.8}}"#,
            headers: [:]
        )
        // Isolated defaults so the host.prefs cache doesn't leak across runs.
        let defaults = scratchDefaults("currency-test")

        let registry = ExtensionRegistry(
            systemDir: dir,
            userDir: tempDir("prosper-ext-test"),
            defaults: defaults,
            services: svc
        )
        registry.discover()
        try XCTSkipIf(registry.command(id: "currency.convert") == nil, "currency.convert not discovered")

        let raw = await registry.invokeAsync(commandID: "currency.convert", query: "32 usd to eur")
        XCTAssertEqual(raw, "29.44 EUR\t32 USD → EUR (rate 0.9200)")

        // Second conversion reuses the cached rates (one HTTP call total).
        let raw2 = await registry.invokeAsync(commandID: "currency.convert", query: "10 gbp to usd")
        XCTAssertEqual(raw2, "12.5 USD\t10 GBP → USD (rate 1.2500)")
        XCTAssertEqual(svc.httpRequests.count, 1, "rates must be fetched once and cached")

        // Declines: bad parse, unknown code.
        let bad = await registry.invokeAsync(commandID: "currency.convert", query: "hello world")
        XCTAssertNil(bad)
        let unknown = await registry.invokeAsync(commandID: "currency.convert", query: "5 xyz to eur")
        XCTAssertNil(unknown)
    }

    // MARK: - quicklinks system extension (async lane, host.shell + host.prefs)

    @MainActor
    func testQuicklinksAddListOpenRemove() async throws {
        let dir = extensionsDir()
        try XCTSkipIf(!FileManager.default.fileExists(atPath: dir.path), "extensions dir missing")

        let svc = FakeServices()
        let defaults = scratchDefaults("ql-test")

        let registry = ExtensionRegistry(
            systemDir: dir,
            userDir: tempDir("prosper-ext-test"),
            defaults: defaults,
            services: svc
        )
        registry.discover()
        try XCTSkipIf(registry.command(id: "quicklinks.run") == nil, "quicklinks.run not discovered")

        // Add a URL quicklink with a {query} placeholder.
        let added = await registry.invokeAsync(commandID: "quicklinks.run",
                                               query: "ql add gh https://github.com/{query}")
        XCTAssertEqual(added, "Saved 'gh' → https://github.com/{query}")

        // List reflects the stored link.
        let listed = await registry.invokeAsync(commandID: "quicklinks.run", query: "ql list")
        XCTAssertEqual(listed, "gh → https://github.com/{query}")

        // Open substitutes + percent-encodes the argument into the URL target.
        // '/' stays literal so path-style targets (owner/repo) keep working.
        let opened = await registry.invokeAsync(commandID: "quicklinks.run",
                                                query: "ql gh anthropics/claude")
        XCTAssertEqual(opened, "Opening gh\thttps://github.com/anthropics/claude")

        // Unknown name reports rather than silently opening.
        let missing = await registry.invokeAsync(commandID: "quicklinks.run", query: "ql nope")
        XCTAssertEqual(missing, "No quicklink 'nope'. Add it: ql add nope <target>")

        // Remove deletes it; list is empty afterwards.
        let removed = await registry.invokeAsync(commandID: "quicklinks.run", query: "ql rm gh")
        XCTAssertEqual(removed, "Removed 'gh'")
        let emptyList = await registry.invokeAsync(commandID: "quicklinks.run", query: "ql list")
        XCTAssertEqual(emptyList, "No quicklinks yet. Add one: ql add <name> <target>")
    }

    // MARK: - window management system extension (host.window)

    @MainActor
    func testWindowManagementSnapsLayouts() async throws {
        let dir = extensionsDir()
        try XCTSkipIf(!FileManager.default.fileExists(atPath: dir.path), "extensions dir missing")

        let svc = FakeServices()
        // Visible frame {0,25,1440,875}; current window {100,100,600,400}.
        svc.windowFrame = WindowFrame(x: 100, y: 100, w: 600, h: 400,
                                      visibleX: 0, visibleY: 25, visibleW: 1440, visibleH: 875)
        let defaults = scratchDefaults("win-test")
        let registry = ExtensionRegistry(
            systemDir: dir,
            userDir: tempDir("prosper-ext-test"),
            defaults: defaults,
            services: svc
        )
        registry.discover()
        try XCTSkipIf(registry.command(id: "window.move") == nil, "window.move not discovered")

        func snap(_ q: String) async -> (Double, Double, Double, Double)? {
            _ = await registry.invokeAsync(commandID: "window.move", query: q)
            guard let last = svc.windowSets.last else { return nil }
            return (last.x, last.y, last.w, last.h)
        }

        // Left half.
        var r = await snap("win left")
        XCTAssertEqual(r?.0, 0); XCTAssertEqual(r?.1, 25)
        XCTAssertEqual(r?.2, 720); XCTAssertEqual(r?.3, 875)

        // Top-right quarter (h/2 = 437.5 rounds to 438).
        r = await snap("win top-right")
        XCTAssertEqual(r?.0, 720); XCTAssertEqual(r?.1, 25)
        XCTAssertEqual(r?.2, 720); XCTAssertEqual(r?.3, 438)

        // Maximize fills the visible frame.
        r = await snap("win max")
        XCTAssertEqual(r?.0, 0); XCTAssertEqual(r?.1, 25)
        XCTAssertEqual(r?.2, 1440); XCTAssertEqual(r?.3, 875)

        // Center preserves the window size (600×400), centred in the visible frame.
        r = await snap("win center")
        XCTAssertEqual(r?.0, 420); XCTAssertEqual(r?.1, 263)
        XCTAssertEqual(r?.2, 600); XCTAssertEqual(r?.3, 400)

        // Unknown layout reports without calling set.
        let before = svc.windowSets.count
        let unknown = await registry.invokeAsync(commandID: "window.move", query: "win wat")
        XCTAssertEqual(svc.windowSets.count, before, "unknown layout must not move the window")
        XCTAssertTrue(unknown?.hasPrefix("Unknown layout 'wat'") ?? false)
    }

    // MARK: - files system extension (Spotlight finder, declarative actions)

    @MainActor
    func testFilesExtensionRendersRowsWithActions() async throws {
        let dir = extensionsDir()
        try XCTSkipIf(!FileManager.default.fileExists(atPath: dir.path), "extensions dir missing")

        let svc = FakeServices()
        svc.filesResult = "[{\"name\":\"budget.pdf\",\"path\":\"/Users/me/budget.pdf\"," +
                          "\"display\":\"~/budget.pdf\",\"isDir\":false,\"kind\":\"PDF document\"}]"
        let registry = ExtensionRegistry(
            systemDir: dir,
            userDir: tempDir("prosper-ext-test"),
            defaults: scratchDefaults("files-test"),
            services: svc
        )
        registry.discover()
        try XCTSkipIf(registry.command(id: "files.run") == nil, "files.run not discovered")

        // The runner restores the "f " prefix before invoking the handler.
        let raw = await registry.invokeAsync(commandID: "files.run", query: "f kind:pdf budget")
        let out = try XCTUnwrap(raw)

        // Rendered as a rows-style list with the hit + its file actions.
        XCTAssertTrue(out.contains("\"type\":\"list\""))
        XCTAssertTrue(out.contains("\"style\":\"rows\""))
        XCTAssertTrue(out.contains("budget.pdf"))
        // host.ui.render is the native (JSONSerialization) encoder, which escapes
        // forward slashes — `~/budget.pdf` serialises as `~\/budget.pdf`. Valid
        // JSON; the runner decodes it back. Assert the rendered (escaped) form.
        XCTAssertTrue(out.contains("~\\/budget.pdf"))
        XCTAssertTrue(out.contains("PDF document"))
        for id in ["file.open", "file.reveal", "file.quicklook", "file.copyPath",
                   "file.copyFile", "file.trash"] {
            XCTAssertTrue(out.contains(id), "missing action \(id)")
        }
        // The Lua layer parsed the kind: filter and forwarded it structured.
        XCTAssertEqual(svc.fileSearches.count, 1)
        let search = try XCTUnwrap(svc.fileSearches.first)
        XCTAssertTrue(search.contains("pdf"))
        XCTAssertTrue(search.contains("budget"))
    }

    @MainActor
    func testFilesExtensionEmptyResultShowsNoMatchRow() async throws {
        let dir = extensionsDir()
        try XCTSkipIf(!FileManager.default.fileExists(atPath: dir.path), "extensions dir missing")

        let svc = FakeServices()  // filesResult defaults to "[]"
        let registry = ExtensionRegistry(
            systemDir: dir,
            userDir: tempDir("prosper-ext-test"),
            defaults: scratchDefaults("files-test"),
            services: svc
        )
        registry.discover()
        try XCTSkipIf(registry.command(id: "files.run") == nil, "files.run not discovered")

        let raw = await registry.invokeAsync(commandID: "files.run", query: "f zzzznope")
        let out = try XCTUnwrap(raw)
        XCTAssertTrue(out.contains("No files matching"))
        XCTAssertFalse(out.contains("file.open"))  // no action rows when empty
    }

    /// End-to-end over a mocked file system AND mocked UI interaction: the real
    /// `files` Lua extension parses `kind:` filters → `host.files.search` → the real
    /// engine over a `MockFileIndex`, the rendered rows are decoded, and the row's
    /// declared actions are dispatched through `FileActionDispatcher` with a mock
    /// performer (simulating the user pressing ⏎ / ⌘⏎). No live Spotlight, no window.
    @MainActor
    func testFilesExtensionFiltersByFormatAndDispatchesActions() async throws {
        let dir = extensionsDir()
        try XCTSkipIf(!FileManager.default.fileExists(atPath: dir.path), "extensions dir missing")

        let home = NSHomeDirectory()
        let now: TimeInterval = 1_700_000_000
        let mockIndex = MockFileIndex([
            FileSearchEngine.IndexedFile(path: "\(home)/Documents/Q3 Report.pdf",
                contentTypeTree: ["com.adobe.pdf", "public.data"], kind: "PDF document", modified: 300),
            FileSearchEngine.IndexedFile(path: "\(home)/Documents/Q3 chart.png",
                contentTypeTree: ["public.png", "public.image"], kind: "PNG image", modified: 250),
            FileSearchEngine.IndexedFile(path: "\(home)/Projects",
                contentTypeTree: ["public.folder"], isDir: true, kind: "Folder", modified: 150),
        ])
        let frecencyDefaults = scratchDefaults("files-frecency")
        let frecency = FrecencyStore(defaults: frecencyDefaults, storageKey: "k")

        let svc = FakeServices()
        svc.filesSearchHandler = { json in
            await FileSearchEngine.searchJSON(.decode(json: json),
                                              index: mockIndex, frecency: frecency, now: now)
        }
        let registry = ExtensionRegistry(
            systemDir: dir,
            userDir: tempDir("prosper-ext-test"),
            defaults: scratchDefaults("files-test"),
            services: svc
        )
        registry.discover()
        try XCTSkipIf(registry.command(id: "files.run") == nil, "files.run not discovered")

        // Lua parses `kind:pdf` and forwards it; the engine filters to the PDF only.
        let raw = await registry.invokeAsync(commandID: "files.run", query: "f kind:pdf Q3")
        let out = try XCTUnwrap(raw)
        XCTAssertTrue(out.contains("Q3 Report.pdf"))
        XCTAssertFalse(out.contains("Q3 chart.png"), "png filtered out by kind:pdf")
        XCTAssertFalse(out.contains("Projects"), "folder filtered out by kind:pdf")
        XCTAssertTrue(svc.fileSearches.first?.contains("pdf") == true)

        // Decode the rendered list and inspect the first row's declared actions.
        guard case .list(let list) = try ExtensionViewNode.decode(json: out) else {
            return XCTFail("expected a list node")
        }
        let first = try XCTUnwrap(list.items.first)
        XCTAssertEqual(first.title, "Q3 Report.pdf")
        XCTAssertEqual(first.launch, "\(home)/Documents/Q3 Report.pdf")  // path payload for actions
        let actions = first.allActions
        XCTAssertEqual(actions.first?.id, FileActions.ID.open)
        XCTAssertTrue(actions.contains { $0.id == FileActions.ID.reveal })

        // Mocked UI interaction: user hits ⏎ (primary = Open), then ⌘⏎ (secondary
        // = Reveal). Dispatch through the shared dispatcher with a mock performer.
        let performer = MockFileActionPerformer()
        let dispatcher = FileActionDispatcher(performer: performer, frecency: frecency)
        let path = try XCTUnwrap(first.launch)
        guard actions.count >= 2 else { return XCTFail("expected Open + Reveal actions, got \(actions.count)") }
        dispatcher.run(id: actions[0].id, path: path, now: now)  // ⏎ Open
        dispatcher.run(id: actions[1].id, path: path, now: now)  // ⌘⏎ Reveal

        XCTAssertEqual(performer.calls.map(\.id), [FileActions.ID.open, FileActions.ID.reveal])
        XCTAssertEqual(performer.calls.first?.path, "\(home)/Documents/Q3 Report.pdf")
        XCTAssertGreaterThan(frecency.boost(path: path, now: now), 0)  // engagements recorded
    }

    // MARK: - Hammerspoon parity surface (§G app / §P osascript / §F keyboard /
    // §D-§E keys / §O url / §Q fs) — Lua wrappers reach the right service calls.

    func testAppControlSurface() throws {
        let svc = FakeServices()
        let lua = try LuaRuntime()
        try ExtensionHost(extensionID: "com.test", services: svc).install(into: lua)
        try lua.run("""
        function go()
            host.apps.launch_or_focus("Slack")
            host.apps.hide("com.apple.Safari")
            local f = host.apps.frontmost()
            local n = host.apps.windows("com.apple.Safari")
            return f.bundleID .. "|" .. tostring(math.floor(n))
        end
        """)
        XCTAssertEqual(try lua.callGlobal("go"), "com.apple.Safari|3")
        XCTAssertEqual(svc.appLaunches, ["Slack"])
        XCTAssertEqual(svc.appHides, ["com.apple.Safari"])
    }

    func testOsascriptSurface() throws {
        let svc = FakeServices()
        let lua = try LuaRuntime()
        try ExtensionHost(extensionID: "com.test", services: svc).install(into: lua)
        try lua.run("""
        function go()
            local r = host.osascript.run('tell app "Finder" to empty trash')
            return tostring(r.ok) .. "|" .. r.output
        end
        """)
        XCTAssertEqual(try lua.callGlobal("go"), "true|done")
        XCTAssertEqual(svc.scripts.count, 1)
    }

    func testKeyboardSourceSurface() throws {
        let svc = FakeServices()
        let lua = try LuaRuntime()
        try ExtensionHost(extensionID: "com.test", services: svc).install(into: lua)
        try lua.run("""
        function go()
            local cur = host.keyboard.current_source()
            local ls = host.keyboard.layouts()
            local ok = host.keyboard.set_source("com.apple.keylayout.US")
            return cur .. "|" .. ls[1].name .. "|" .. tostring(ok)
        end
        """)
        XCTAssertEqual(try lua.callGlobal("go"), "com.apple.keylayout.US|U.S.|true")
        XCTAssertEqual(svc.kbdSets, ["com.apple.keylayout.US"])
    }

    func testKeyRulesAndInjectionSurface() throws {
        let svc = FakeServices()
        let lua = try LuaRuntime()
        try ExtensionHost(extensionID: "com.test", services: svc).install(into: lua)
        try lua.run("""
        function go()
            host.keys.set_rules({
                { from = "cmd+shift+i", to = "cmd+alt+i", apps = { "com.apple.Safari" } },
                { from = "f8", system = "PLAY" },
            })
            host.keys.stroke("cmd+alt+i")
            host.keys.system("REWIND")
        end
        """)
        _ = try lua.callGlobal("go")
        XCTAssertEqual(svc.keyRulesJSON.count, 1)
        let rules = try XCTUnwrap(svc.keyRulesJSON.first)
        XCTAssertTrue(rules.contains("com.apple.Safari"))
        XCTAssertTrue(rules.contains("cmd+alt+i"))
        XCTAssertEqual(svc.keyStrokes, ["cmd+alt+i"])
        XCTAssertEqual(svc.keySystems, ["REWIND"])
    }

    func testURLSurface() throws {
        let svc = FakeServices()
        let lua = try LuaRuntime()
        try ExtensionHost(extensionID: "com.test", services: svc).install(into: lua)
        try lua.run("""
        function go()
            host.url.open("https://example.com", "com.google.Chrome")
            local def = host.url.default_browser()
            local ok = host.url.set_default_browser("eu.illegible.prosper")
            return def .. "|" .. tostring(ok)
        end
        """)
        XCTAssertEqual(try lua.callGlobal("go"), "com.apple.Safari|true")
        XCTAssertEqual(svc.urlOpens.first?.0, "https://example.com")
        XCTAssertEqual(svc.urlOpens.first?.1, "com.google.Chrome")
        XCTAssertEqual(svc.setDefaults, ["eu.illegible.prosper"])
    }

    func testFSSurface() throws {
        let svc = FakeServices()
        let lua = try LuaRuntime()
        try ExtensionHost(extensionID: "com.test", services: svc).install(into: lua)
        try lua.run("""
        function go()
            local e = host.fs.exists("/tmp")
            local a = host.fs.attributes("/tmp")
            host.fs.watch("/tmp", "on_change")
            host.fs.unwatch("/tmp")
            return tostring(e) .. "|" .. tostring(a.isDir)
        end
        """)
        XCTAssertEqual(try lua.callGlobal("go"), "true|true")
        XCTAssertEqual(svc.watches.first?.handler, "on_change")
        XCTAssertEqual(svc.unwatches, ["/tmp"])
    }

    /// `host.menus` on the automation tier: the JSON list decodes into a Lua array,
    /// and `press` forwards the row id and returns the host's verdict.
    func testMenusSurface() throws {
        let svc = FakeServices()
        let lua = try LuaRuntime()
        try ExtensionHost(extensionID: "com.test", services: svc).install(into: lua)
        try lua.run("""
        function go()
            local rows = host.menus.list()
            local ok = host.menus.press(rows[1].id)
            local stale = host.menus.press("6:0")
            return #rows .. "|" .. rows[1].title .. "|" .. rows[1].path[1] .. "|"
                .. rows[1].shortcut .. "|" .. tostring(ok) .. "|" .. tostring(stale)
        end
        """)
        XCTAssertEqual(try lua.callGlobal("go"), "1|Export…|File|⇧⌘E|true|false")
        // Both ids reach the service — staleness is the index's verdict, not the
        // bridge's; the bridge only has to carry the id and the boolean back.
        XCTAssertEqual(svc.menuPresses, ["7:0", "6:0"])
    }

    /// Untrusted hosts get the error stubs: an empty list, a false press, and the
    /// service is never reached.
    func testMenusGatedForUntrusted() throws {
        let svc = FakeServices()
        let lua = try LuaRuntime()
        try ExtensionHost(extensionID: "com.test", services: svc,
                          privileged: false, trusted: false).install(into: lua)
        try lua.run("""
        function go()
            local rows = host.menus.list()
            return #rows .. "|" .. tostring(host.menus.press("7:0"))
        end
        """)
        XCTAssertEqual(try lua.callGlobal("go"), "0|false")
        XCTAssertTrue(svc.menuPresses.isEmpty)
    }

    /// Non-privileged extensions must NOT reach control surfaces: rules/injection,
    /// osascript, default-browser, app launch/hide, fs.watch are gated; reads stay open.
    func testPrivilegedGating() throws {
        let svc = FakeServices()
        let lua = try LuaRuntime()
        // Automation surfaces (rules/osascript/browser/launch/watch) gate on the
        // automation tier = privileged || trusted, so neither may be granted here.
        try ExtensionHost(extensionID: "com.test", services: svc, privileged: false, trusted: false).install(into: lua)
        try lua.run("""
        function go()
            host.keys.set_rules({ { from = "f8", system = "PLAY" } })
            host.keys.stroke("cmd+a")
            host.apps.launch_or_focus("Slack")
            local s = host.osascript.run("x")
            local ok = host.url.set_default_browser("eu.illegible.prosper")
            host.fs.watch("/tmp", "h")
            -- reads still work:
            local f = host.apps.frontmost()
            return tostring(s.ok) .. "|" .. tostring(ok) .. "|" .. f.bundleID
        end
        """)
        XCTAssertEqual(try lua.callGlobal("go"), "false|false|com.apple.Safari")
        XCTAssertTrue(svc.keyRulesJSON.isEmpty)
        XCTAssertTrue(svc.keyStrokes.isEmpty)
        XCTAssertTrue(svc.appLaunches.isEmpty)
        XCTAssertTrue(svc.scripts.isEmpty)
        XCTAssertTrue(svc.setDefaults.isEmpty)
        XCTAssertTrue(svc.watches.isEmpty)
    }

    /// #295: a non-finite remote-wake interval must not reach JSONSerialization (an
    /// uncatchable NSException); it falls back to the default with a logged reason.
    func testRemoteWakeNonFiniteIntervalsFallBackToDefaults() throws {
        let svc = FakeServices()
        let lua = try LuaRuntime()
        try ExtensionHost(extensionID: "com.test", services: svc, privileged: true).install(into: lua)
        try lua.run("""
        function go()
            host.caffeinate.set_remote_wake{ enabled = true, interval_ac = math.huge,
                                             interval_batt = 0/0, battery_floor = 1e300 }
            host.caffeinate.set_remote_wake{ enabled = true, interval_ac = -math.huge,
                                             interval_batt = 60, battery_floor = 0/0 }
            host.caffeinate.set_remote_wake{ enabled = true }   -- #767: nil cadence → defaults
        end
        """)
        _ = try lua.callGlobal("go")
        let deadline = Date().addingTimeInterval(5)
        while svc.lock.withLock({ svc.remoteWakes.count }) < 3, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        let wakes = svc.lock.withLock { svc.remoteWakes }
        XCTAssertEqual(wakes.map(\.ac), [60, 60, 60])     // #767: the daemon's AC floor
        XCTAssertEqual(wakes.map(\.batt), [300, 60, 300])
        XCTAssertEqual(wakes.map(\.floor), [100, 20, 20])
        XCTAssertTrue(svc.logs.contains { $0.level == "warn" && $0.message.contains("non-finite") })
    }

    /// #297/#322: a NaN/inf AX frame encodes as nil (no JSONSerialization trap, no zero
    /// frame), and host.window.frame() hands Lua nil so the window extension stops.
    func testEncodeWindowFrameNonFiniteIsNil() throws {
        let bad = WindowFrame(x: .nan, y: 0, w: .infinity, h: 1,
                              visibleX: 0, visibleY: 0, visibleW: 0, visibleH: 0)
        XCTAssertNil(ExtensionHost.encodeWindowFrame(bad))
        let svc = FakeServices()
        svc.windowFrame = bad
        let lua = try LuaRuntime()
        try ExtensionHost(extensionID: "com.test", services: svc, privileged: true).install(into: lua)
        try lua.run("function go() return tostring(host.window.frame()) end")
        XCTAssertEqual(try lua.callGlobal("go"), "nil")
        let ok = try XCTUnwrap(ExtensionHost.encodeWindowFrame(WindowFrame(x: 1, y: 2, w: 3, h: 4,
                                                            visibleX: 5, visibleY: 6, visibleW: 7, visibleH: 8)))
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(ok.utf8)) as? [String: Any])
        XCTAssertEqual(obj["x"] as? Double, 1)
        XCTAssertEqual(obj["h"] as? Double, 4)
        XCTAssertEqual((obj["screen"] as? [String: Any])?["w"] as? Double, 7)
    }

    /// #297: host.window.set with a non-finite coordinate returns false and never reaches AX.
    func testWindowSetNonFiniteReturnsFalse() throws {
        let svc = FakeServices()
        let lua = try LuaRuntime()
        try ExtensionHost(extensionID: "com.test", services: svc, privileged: true).install(into: lua)
        try lua.run("""
        function go()
            if host.window.set(0/0, 0, 100, 100) ~= false then error("expected false") end
            if host.window.set(0, 0, math.huge, 100) ~= false then error("expected false") end
            if host.window.set(0, 0/0, 100, 100) ~= false then error("expected false: NaN y") end
            if host.window.set(0, 0, 100, -math.huge) ~= false then error("expected false: inf h") end
        end
        """)
        _ = try lua.callGlobal("go")
        XCTAssertTrue(svc.windowSets.isEmpty)
        // Missing → 0 (documented at __h_window_set): the call goes through with 0, not refused.
        try lua.run("function miss() return tostring(host.window.set(10, 20, 30)) end")
        XCTAssertEqual(try lua.callGlobal("miss"), "true")
        XCTAssertEqual(svc.windowSets.count, 1)
        XCTAssertEqual(svc.windowSets.first.map { [$0.x, $0.y, $0.w, $0.h] }, [10, 20, 30, 0])
        XCTAssertTrue(svc.logs.contains { $0.level == "warn" && $0.message.contains("non-finite") })
    }

    /// #295: non-finite / out-of-range Lua numbers must not trap Int()/Int32():
    /// non-finite → the default, finite → clamped to the target range.
    func testNonFiniteAndOutOfRangeIntArgumentsDoNotTrap() throws {
        let svc = FakeServices()
        let lua = try LuaRuntime()
        try ExtensionHost(extensionID: "com.test", services: svc, privileged: true).install(into: lua)
        try lua.run("""
        function go()
            host.process.kill(math.huge)
            host.process.kill(1e300)
            host.process.kill(-1e300)
            return host.clipboard.history(math.huge) .. "|" .. host.clipboard.history(1e300)
                   .. "|" .. host.clipboard.history(-5)
        end
        """)
        XCTAssertEqual(try lua.callGlobal("go"), "a\nb\nc\nd|a\nb\nc\nd|")
        XCTAssertEqual(svc.killedPids, [0, Int32.max, Int32.min])
    }

    /// #295 (QA #109): host.process.refusal shares kill's pid clamp. A non-finite pid
    /// falls back to 0 (refused as a system pid), an out-of-range one clamps to the
    /// Int32 bounds instead of trapping Int32(), and a normal pid passes through.
    func testProcessRefusalClampsNonFiniteAndOutOfRangePids() throws {
        let svc = FakeServices()
        let lua = try LuaRuntime()
        try ExtensionHost(extensionID: "com.test", services: svc, privileged: true).install(into: lua)
        try lua.run("""
        function go()
            local out = {}
            for _, p in ipairs({ 0/0, math.huge, 1e300, -1e300, 501 }) do
                out[#out + 1] = host.process.refusal(p) or "nil"
            end
            return table.concat(out, ",")
        end
        """)
        XCTAssertEqual(try lua.callGlobal("go"), "system pid,system pid,nil,system pid,nil")
        XCTAssertEqual(svc.refusalPids, [0, 0, Int32.max, Int32.min, 501])
    }

    /// #295 (QA #109): a non-finite timer interval never reaches the scheduler (NaN
    /// traps TimerScheduler's Int(leeway)); it falls back to 0 with a logged warning.
    /// The timer is still armed: the host substitutes the default, it does not reject.
    func testTimerScheduleNonFiniteSecondsFallsBackToZero() throws {
        let svc = FakeServices()
        let lua = try LuaRuntime()
        try ExtensionHost(extensionID: "com.test", services: svc).install(into: lua)
        try lua.run("""
        function go()
            host.timer.schedule{ id='nan', after=0/0,        handler='h' }
            host.timer.schedule{ id='inf', every=math.huge,  handler='h' }
            host.timer.schedule{ id='neg', after=-math.huge, handler='h' }
            host.timer.schedule{ id='big', after=1e300,      handler='h' }
        end
        """)
        _ = try lua.callGlobal("go")
        XCTAssertEqual(svc.timerSchedules.map(\.id), ["nan", "inf", "neg", "big"])
        XCTAssertEqual(svc.timerSchedules.map(\.seconds), [0, 0, 0, 1e300])
        XCTAssertEqual(svc.logs.filter { $0.level == "warn" && $0.message.contains("non-finite") }.count, 3)
    }

    /// QA #169: only a number makes a timer repeating; `every = false` is a one-shot on `after`.
    func testTimerScheduleEveryFalseIsOneShot() throws {
        let svc = FakeServices()
        let lua = try LuaRuntime()
        try ExtensionHost(extensionID: "com.test", services: svc).install(into: lua)
        try lua.run("function go() host.timer.schedule{ id='f', every=false, after=30, handler='h' } end")
        _ = try lua.callGlobal("go")
        XCTAssertEqual(svc.timerSchedules.map(\.every), [false])
        XCTAssertEqual(svc.timerSchedules.map(\.seconds), [30])
    }

    /// Cross-language contract: the Swift wake acctTag MUST equal the server's
    /// (wakeId.mjs `acctTag`) byte-for-byte, else every wake POST 403s against this
    /// device's URL silently. Golden value computed from the JS impl for the same
    /// email; the casing/whitespace variants prove the trim+lowercase normalization.
    func testWakeAcctTagMatchesServerGolden() {
        let golden = "ff8d9819fc0e12bf"  // node: acctTag("alice@example.com")
        XCTAssertEqual(LiveExtensionHostServices.wakeAcctTag("alice@example.com"), golden)
        XCTAssertEqual(LiveExtensionHostServices.wakeAcctTag("  Alice@Example.COM "), golden)
    }

    /// The acctTag is account-scoped: distinct accounts get distinct tags, and a
    /// signed-out config (email "") gets a tag no real account can match. This is the
    /// premise behind disarming remote-wake on signOut — a stale config armed for one
    /// account can never be woken by another, and a signed-out daemon polls a dead URL.
    func testWakeAcctTagIsAccountScoped() {
        let a = LiveExtensionHostServices.wakeAcctTag("alice@example.com")
        let b = LiveExtensionHostServices.wakeAcctTag("bob@example.com")
        let none = LiveExtensionHostServices.wakeAcctTag("")
        XCTAssertNotEqual(a, b)            // different accounts never collide
        XCTAssertNotEqual(a, none)         // a real account is never the signed-out tag
        XCTAssertEqual(none, LiveExtensionHostServices.wakeAcctTag("   "))  // empty == whitespace
        XCTAssertEqual(none.count, 16)     // still a well-formed tag, just unmatchable
    }

    /// #915 (spec 3.5): host.ccpool.status() through the host seam, for every tier (open read): the pool's
    /// label-level answer decoded into Lua, no key outside the literal set, and status is the table's only function
    /// (no token, add or remove). `until` is a Lua keyword: callers read it as a["until"].
    func testAgentPoolStatusIsReadOnlyAndLabelLevelForEveryTier() throws {
        let before = ExtensionPoolStatus.source
        defer { ExtensionPoolStatus.source = before }
        var st = AgentPoolState()
        st.order = ["alpha", "beta"]
        st.accounts = ["alpha": .init(id: "id-alpha"),
                       "beta": .init(id: "id-beta", cooldown: [AgentPoolCore.fiveHour: 1_700_003_600])]
        st.current = "alpha"
        let json = AgentPoolService.statusJSON(running: true, port: 4321, state: st, now: 1_700_000_000)
        let script = """
        function probe()
            local st = host.ccpool.status()
            local out = { tostring(st.running), string.format('%d', st.port), tostring(st.current) }
            for _, a in ipairs(st.accounts) do
                out[#out + 1] = a.label .. ':' .. a.state .. ':' .. (a['until'] and string.format('%d', a['until']) or '-')
            end
            local fns = 0
            for _ in pairs(host.ccpool) do fns = fns + 1 end
            out[#out + 1] = 'fns=' .. fns
            return table.concat(out, ',')
        end
        function keys()
            local seen, list = {}, {}
            local st = host.ccpool.status()
            for k in pairs(st) do seen[k] = true end
            for _, a in ipairs(st.accounts) do for k in pairs(a) do seen[k] = true end end
            for k in pairs(seen) do list[#list + 1] = k end
            table.sort(list)
            return table.concat(list, ' ')
        end
        """
        for (privileged, trusted) in [(true, true), (false, true), (false, false)] {
            let lua = try LuaRuntime()
            try ExtensionHost(extensionID: "com.test", services: FakeServices(), privileged: privileged, trusted: trusted)
                .install(into: lua)
            try lua.run(script)
            ExtensionPoolStatus.source = { json }
            XCTAssertEqual(try lua.callGlobal("probe"), "true,4321,alpha,alpha:active:-,beta:limited:1700003600,fns=1")
            XCTAssertEqual(try lua.callGlobal("keys"), "accounts current label port running state until")
            ExtensionPoolStatus.source = nil
            XCTAssertEqual(try lua.callGlobal("probe"), "false,0,nil,fns=1", "nothing registered: the off answer")
        }
        XCTAssertFalse(json.contains("id-alpha") || json.contains("id-beta"), "a Keychain id in the answer")
    }
}
