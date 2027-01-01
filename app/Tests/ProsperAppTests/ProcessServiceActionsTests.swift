import AppKit
import ProsperEngineKernel
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3149: what the tab Services does to a job, with made-up jobs and a made-up launchctl.
@MainActor
final class ProcessServiceActionsTests: XCTestCase {
    @MainActor private final class Rig {
        let s: ProcessServicesTabTests.Stage, launchctl: FakeLaunchctl
        var said: [String] = []
        var acts: ServiceActions { s.live.actions }
        init(_ s: ProcessServicesTabTests.Stage, _ rules: ServiceGuard) {
            (self.s, launchctl) = (s, FakeLaunchctl(s.feed))
            let launchctl = launchctl
            acts.rules = rules
            acts.pause = { _ in try await Task.sleep(for: .milliseconds(1)) }
            acts.announce = { [unowned self] in said.append($0) }
            if let reader = s.live.reader {
                acts.doer = LaunchDoer(reader: reader, uid: 501, pause: { _ in }, refusal: { rules.refusal($0, $1) }, run: { await launchctl.run($0) })
            }
        }
        func job(_ label: String) throws -> LaunchJob { try XCTUnwrap(s.live.jobs.values.first { $0.label == label }, label) }
        func jobs(_ labels: String...) throws -> [LaunchJob] { try labels.map(job) }
        func status(_ label: String) -> String? { s.list.rows.first { $0.cells.first?.text == label }?.cells[4].text }
        func titles(_ jobs: [LaunchJob]) -> [String] { acts.entries(jobs).compactMap { $0.map { ($0.isEnabled ? "" : "(") + $0.title } } }
        func hint(_ title: String, _ jobs: [LaunchJob]) -> String? { acts.entries(jobs).compactMap { $0 }.first { $0.title.hasPrefix(title) }?.hint }
    }
    private static let open = ServiceGuard(end: { _ in nil }, suspend: { _ in nil })
    private let rows = [fakeProcess(11, name: "launcher"), fakeProcess(12, parent: 11, name: "shell"), fakeProcess(412, parent: 12, name: "syncer"), fakeProcess(15, name: "other")]

    private func rig(_ size: NSSize = NSSize(width: 980, height: 420), rules: ServiceGuard = open, paused: Bool = false) async throws -> Rig {
        let feed = ServiceFeed(tempDir("3149"))
        try feed.fill()
        let starts = Dictionary(uniqueKeysWithValues: rows.map { ($0.id.pid, $0.id.startedMicroseconds) })
        let signals = ProcessSignals(refusal: { _ in nil }, kill: { _, _, _ in XCTFail("a signal"); return "a test" }, start: { starts[$0] ?? nil }, suspendRefusal: { _ in nil },
                                     setSuspended: { _, _, _ in XCTFail("a signal"); return "a test" }, isSuspended: { _ in nil }, list: { nil })
        let s = try ProcessServicesTabTests.Stage(feed, rows, size: size, tab: ProcessTab.services.name, paused: paused, signals: signals)
        addTeardownBlock { @MainActor in feed.held = false; s.w.window?.close() }
        await eventually("processes") { s.processes.reads == 1 }
        if paused { ProcessCommand.refresh.run(in: s.model) }
        await eventually("services") { s.list.rows.count == 5 }
        await s.settle()
        return Rig(s, rules)
    }

    // MARK: who is left alone

    func testProspersOwnAndProtectedProgramsAreRefused() throws {
        func job(_ label: String, _ program: String, _ arguments: [String] = [], pid: Int32? = nil) -> LaunchJob {
            LaunchJobReader.joined([], [.user: [LaunchLoaded(label: label, pid: pid, program: program, arguments: arguments)], .system: []], [:]).jobs[0]
        }
        let rules = ServiceGuard(end: { $0 == 7 ? "protected: WindowServer" : nil }, suspend: { [8: "Prosper runs it", 9: "Prosper was started by it", 10: "without it the keyboard may not answer"][$0] })
        let own = [job("eu.illegible.prosper.extensions", "/x/y"), job("com.example.a", "/Applications/Prosper.app/Contents/MacOS/tool"), job("com.example.a", "/opt/ProsperHelper"),
                   job("com.example.a", "/opt/dch"), job("com.example.a", "/bin/sh", ["sh", "/opt/dch"]), job("com.example.a", "/bin/ls", pid: 8), job("com.example.a", "/bin/ls", pid: 9)]
        for job in own { for action in LaunchAction.allCases { XCTAssertTrue(rules.refusal(action, job) != nil, "\(job.label) \(action)") } }
        for guarded in [job("com.apple.a", "/usr/libexec/a", pid: 7), job("com.apple.a", "/System/Library/WindowServer")] {
            XCTAssertEqual(LaunchAction.allCases.filter { rules.refusal($0, guarded) != nil }, [.stop, .restart, .disable])
        }
        for free in [job("com.example.a", "/bin/ls", pid: 10), job("com.example.prosperous", "/opt/dchat")] { XCTAssertTrue(LaunchAction.allCases.allSatisfy { rules.refusal($0, free) == nil }) }
        // The words are those of the real rules.
        func real(_ pid: pid_t, _ parents: [pid_t: pid_t], responsible: pid_t? = nil) -> String? {
            KillProcessSupport.suspendRefusal(pid: pid, responsible: { _ in responsible }, parent: { parents[$0] }, name: { _ in "x" }, owner: { _ in geteuid() }, own: 100)
        }
        XCTAssertEqual(Set([real(100, [:]), real(200, [200: 100]), real(200, [:], responsible: 100), real(50, [100: 50])].compactMap { $0 }), ServiceGuard.ownReasons)
    }

    /// No row reaches launchd: only the app's window has a live caller, and nothing else in Prosper starts launchctl.
    func testNoTestHasALiveCaller() throws {
        let plain = ProcessFeed([]).model()
        XCTAssertTrue(plain.frame.services.actions.doer == nil)
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources").standardized
        var launchctl: [String] = [], live: [String] = []
        for case let file as URL in try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)) where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            if text.contains("\"/bin/launchctl\"") { launchctl.append(file.lastPathComponent) }
            if text.contains("doer = .live(") || text.contains("LaunchDoer.live(") { live.append(file.lastPathComponent) }
        }
        // #3655: HelperJobs has the words only; that nothing beside it can start a program is ProcessHelperTargetTests' row.
        XCTAssertEqual(launchctl.sorted(), ["HelperJobs.swift", "LaunchDoer.swift", "ProcessServicesTab.swift"])
        // #3647: that one acts only after the yes of PersonAskDesk, which asks nobody under XCTest.
        XCTAssertEqual(live.sorted(), ["ControlJobActs.swift", "ProcessServicesTab.swift"])
        let tab = try String(contentsOf: sources.appendingPathComponent("ProsperApp/ProcessWindow/ProcessServicesTab.swift"), encoding: .utf8)
        XCTAssertEqual(tab.components(separatedBy: "\"/bin/launchctl\", ").dropFirst().map { $0.prefix(16) }, ["\"print-disabled\""], "and that one only reads")
    }

    // MARK: the menu

    func testTheMenuByState() async throws {
        let r = try await rig(), tail = "Go to Program"
        XCTAssertEqual(try r.titles(r.jobs("com.example.sync")), ["(Start", "Stop\u{2026}", "Restart\u{2026}", "Disable\u{2026}", tail])
        XCTAssertEqual(try r.titles(r.jobs("com.example.backup")), ["Start", "(Stop\u{2026}", "(Restart\u{2026}", "Disable\u{2026}", "(" + tail])
        XCTAssertEqual(try r.titles(r.jobs("com.example.old")), ["(Start", "(Stop\u{2026}", "(Restart\u{2026}", "(Enable", "(" + tail])
        XCTAssertTrue(try r.hint("Enable", r.jobs("com.example.old"))?.contains("whole Mac") == true)
        XCTAssertEqual(try r.titles(r.jobs("com.example.sync", "com.example.backup", "com.example.old")),
                       ["Start 1 of 3", "Stop 1 of 3\u{2026}", "Restart 1 of 3\u{2026}", "(Enable 0 of 3", "Disable 2 of 3\u{2026}", "(" + tail])
        XCTAssertTrue(r.acts.entries([]).allSatisfy { $0?.isEnabled != true })
        XCTAssertTrue(try r.acts.entries(r.jobs("com.example.sync")).allSatisfy { $0.map { !$0.hint.isEmpty } ?? true })
        r.s.feed.disabled[.user] = ["com.example.backup": true]
        r.s.live.ask(isFull: true)
        await eventually("disabled") { (try? r.job("com.example.backup").isDisabled) == true }
        XCTAssertEqual(try r.titles(r.jobs("com.example.backup")), ["(Start", "(Stop\u{2026}", "(Restart\u{2026}", "Enable", "(" + tail])
        XCTAssertTrue(try r.hint("Start", r.jobs("com.example.backup"))?.contains("disabled") == true)
    }

    // MARK: jobs of the whole Mac (#3679)

    private final class Root {
        var asked: [String] = [], told = ServiceRoot.Told.done, off: String?, isHeld = false, cancelled = 0
        @MainActor var root: ServiceRoot {
            ServiceRoot(whyNot: { self.off }, run: { action, job in
                self.asked.append("\(ServiceRoot.step(action, job)) \(job.label)")
                while self.isHeld {
                    do { try await Task.sleep(for: .milliseconds(2)) } catch { self.cancelled += 1; return .nothing }
                }
                return self.told
            })
        }
    }
    private func whole() async throws -> (Rig, Root) {
        let r = try await rig(), root = Root()
        try r.s.feed.put("com.example.daemon", .daemons, ["KeepAlive": true])
        try r.s.feed.put("com.example.now-and-then", .daemons)
        r.s.feed.loaded[.system]? += [LaunchLoaded(label: "com.example.daemon", pid: 15, status: 0), LaunchLoaded(label: "com.example.now-and-then", status: 0)]
        r.s.live.ask(isFull: true)
        await eventually("the daemons") { r.s.list.rows.count == 7 }
        r.acts.root = root.root
        return (r, root)
    }

    func testTheMenuOfAJobOfTheWholeMac() async throws {
        let (r, root) = try await whole()
        XCTAssertEqual(try r.titles(r.jobs("com.example.daemon")), ["(Start", "Stop\u{2026}", "Restart\u{2026}", "Disable\u{2026}", "Go to Program"])
        XCTAssertEqual(try r.titles(r.jobs("com.example.now-and-then")), ["Start", "(Stop\u{2026}", "(Restart\u{2026}", "Disable\u{2026}", "(Go to Program"])
        XCTAssertEqual(try r.hint("Start", r.jobs("com.example.now-and-then")), "Run it now. macOS asks for an administrator's password")
        XCTAssertEqual(try r.titles(r.jobs("com.apple.other")).filter { !$0.hasPrefix("(") }, [], "macOS' own")
        XCTAssertTrue(try r.hint("Start", r.jobs("com.apple.other"))?.contains("part of macOS") == true)
        // One password for one job.
        let several = try r.jobs("com.example.sync", "com.example.daemon")
        XCTAssertEqual(r.titles(several).dropFirst().first, "Stop 1 of 2\u{2026}")
        XCTAssertTrue(r.hint("Stop", several)?.contains("Choose it alone") == true)
        root.off = "it is off"
        XCTAssertEqual(try r.hint("Stop", r.jobs("com.example.daemon")), "Stop is not possible: it is off")
        r.acts.root = nil
        XCTAssertTrue(try r.hint("Stop", r.jobs("com.example.daemon"))?.contains("whole Mac, which only an administrator") == true)
        r.acts.ask(.stop, try r.jobs("com.example.daemon"))
        XCTAssertTrue(r.acts.question == nil)
        XCTAssertEqual(root.asked, [])
    }

    func testAJobOfTheWholeMacGoesToTheHelperAlone() async throws {
        let (r, root) = try await whole(), daemon = try r.jobs("com.example.daemon")
        r.acts.ask(.stop, daemon)
        XCTAssertEqual(r.acts.question?.warning, "macOS keeps it running, so it stays away only until this Mac starts again or you choose Start. Disable keeps it away for longer. Prosper may not be able to start it again; then an administrator can, with launchctl in Terminal. It works for the whole Mac. macOS asks for an administrator's password.")
        XCTAssertEqual(root.asked, [], "not before the yes")
        root.isHeld = true
        r.acts.answer(true)
        await eventually("the word in the list") { r.status("com.example.daemon") == "Stopping" }
        XCTAssertEqual(r.acts.work?.text, "Stopping com.example.daemon\u{2026} macOS asks for an administrator's password.")
        XCTAssertTrue(try r.hint("Start", r.jobs("com.example.now-and-then"))?.contains("waits for com.example.daemon") == true, "one at a time")
        root.isHeld = false
        await eventually("over") { r.acts.work == nil }
        XCTAssertEqual(r.acts.notes, [])
        XCTAssertEqual(r.said.last, "com.example.daemon was stopped")
        XCTAssertEqual(root.asked, ["unload com.example.daemon"], "one that is kept only stays away unloaded")

        root.told = .line("it ended, and macOS starts it again by itself.")
        r.acts.ask(.restart, daemon)
        r.acts.answer(true)
        await eventually("a line") { r.acts.work == nil && r.acts.notes.map(\.text) == ["com.example.daemon: it ended, and macOS starts it again by itself."] }
        root.told = .nothing
        r.acts.ask(.start, try r.jobs("com.example.now-and-then"))
        XCTAssertTrue(r.acts.question == nil, "Start takes nothing away")
        await eventually("a no") { r.acts.work == nil && root.asked.last == "start com.example.now-and-then" }
        XCTAssertEqual(r.acts.notes.count, 1, "nothing is said of it")
        r.acts.ask(.disable, daemon)
        XCTAssertTrue(r.acts.question?.also == nil, "that would be a second password")
        XCTAssertTrue(r.acts.question?.warning.contains("until you enable it. Prosper may not be able to enable it again; then an administrator can") == true)
        r.acts.answer(true, stopsToo: true)
        await eventually("disabled") { r.acts.work == nil && root.asked.last == "switchOff com.example.daemon" }
        XCTAssertEqual(r.launchctl.calls, [], "never by this person's own way")
    }

    func testCancelAndAClosedWindowGiveItUp() async throws {
        let (r, root) = try await whole(), daemon = try r.jobs("com.example.daemon")
        root.isHeld = true
        r.acts.ask(.restart, daemon)
        r.acts.answer(true)
        await eventually("asked") { root.asked.count == 1 }
        r.acts.cancel()
        await eventually("given up") { root.cancelled == 1 }
        XCTAssertEqual(r.acts.notes.map(\.text), ["com.example.daemon: Prosper waits no longer. Without a password nothing was done; if you gave it, Restart goes on"])
        r.acts.ask(.restart, daemon)
        r.acts.answer(true)
        await eventually("asked again") { root.asked.count == 2 }
        r.acts.stop()
        await eventually("given up too") { root.cancelled == 2 }
        XCTAssertTrue(r.acts.root == nil)
    }

    /// The window of the Process Inspector alone: no ctl command, extension, notification, agent or remote session.
    func testOnlyTheWindowHasTheWayToTheHelper() throws {
        XCTAssertTrue(ServiceActions().root == nil)
        XCTAssertTrue(ProcessFeed([]).model().frame.services.actions.root == nil)
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources").standardized
        var gives: [String] = [], asks: [String] = []
        for case let file as URL in try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)) where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            if text.contains("actions.root = ") { gives.append(file.lastPathComponent) }
            if text.contains("ServiceRoot") { asks.append(file.lastPathComponent) }
        }
        XCTAssertEqual(gives, ["ProcessInspectorWindow.swift"])
        XCTAssertEqual(asks.sorted(), ["ProcessServiceActions.swift", "ProcessServicesRoot.swift"])
        let off = ServiceRoot.live(ProcessHelperSwitch())
        XCTAssertEqual(off.whyNot(), ServiceRoot.wholeMac, "a build without the helper says what it said before")
    }

    /// #3688: what the window says by the macOS and the switch, before the question.
    func testWhatThisMacOSCanDoIsToldBefore() async {
        let need = ServiceRoot.wholeMac + "; this needs macOS 15.4 or later"
        for (minor, off, on) in [(3, need, need), (4, ServiceRoot.wholeMac + ". Turn on \u{201C}Show Facts of All Programs\u{201D} in the menu Tools first", nil)] as [(Int, String, String?)] {
            let rig = SwitchRig(system: .init(majorVersion: 15, minorVersion: minor, patchVersion: 0)), root = ServiceRoot.live(rig.model)
            XCTAssertEqual(root.whyNot(), ServiceRoot.wholeMac, "a build without the helper")
            await rig.live()
            XCTAssertEqual(root.whyNot(), off, "15.\(minor), off")
            rig.model.turnOn()
            await rig.reaches(.on(nil))
            XCTAssertEqual(root.whyNot(), on, "15.\(minor), on")
        }
    }

    /// In the dark and the light theme: a window's appearance alone leaves both in one.
    func testLookOfTheWholeMac() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        for (theme, file, name) in [("dark", "default", NSAppearance.Name.darkAqua), ("light", "daylight", .aqua)] {
            ThemeRuntime.palette = try ProcessThreadsPageTests.theme(file)
            NSApplication.shared.appearance = NSAppearance(named: name)
            try await saveTheLook(URL(fileURLWithPath: dir), theme)
        }
        let both = try ["dark", "light"].map { try Data(contentsOf: URL(fileURLWithPath: dir).appendingPathComponent("3679-\($0)-question.png")) }
        XCTAssertNotEqual(both.first, both.last, "both in one theme")
    }
    private func saveTheLook(_ dir: URL, _ theme: String) async throws {
        let (r, root) = try await whole(), page = try XCTUnwrap(r.s.window.contentView), daemon = try r.jobs("com.example.daemon")
        page.appearance = NSApp?.appearance
        func save(_ name: String) async throws {
            await r.s.settle()
            let picture = try XCTUnwrap(page.bitmapImageRepForCachingDisplay(in: page.bounds))
            page.cacheDisplay(in: page.bounds, to: picture)
            try picture.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("3679-\(theme)-\(name).png"))
        }
        r.acts.ask(.stop, daemon)
        try await save("question")
        root.isHeld = true
        r.acts.answer(true)
        await eventually("waits") { r.status("com.example.daemon") == "Stopping" }
        try await save("waits")
        root.told = .line("it is not known yet what became of it. Look at the list again in a moment.")
        root.isHeld = false
        await eventually("over") { r.acts.work == nil }
        try await save("result")
    }

    // MARK: asking and doing

    func testStopAsksAndTellsWhatWasRead() async throws {
        let r = try await rig(), asked = try r.jobs("com.example.sync")
        r.acts.ask(.stop, asked)
        XCTAssertEqual(r.acts.question?.title, "Stop com.example.sync?")
        XCTAssertTrue(r.acts.question?.warning.contains("until you log in again or choose Start") == true && r.acts.question?.warning.contains("Disable") == true)
        XCTAssertTrue(r.s.model.isAsking)
        await r.s.settle()
        let keys = try XCTUnwrap(r.s.views(QuestionKeysView.self).first)
        XCTAssertTrue(r.s.window.firstResponder === keys)
        try r.s.press(53, "\u{1b}")
        XCTAssertTrue(r.acts.question == nil && r.acts.work == nil, "Escape is Cancel")
        XCTAssertEqual(r.launchctl.calls.count, 0)

        r.launchctl.held = true
        r.acts.ask(.stop, asked)
        r.acts.answer(true)
        await eventually("the word in the list") { r.status("com.example.sync") == "Stopping" }
        XCTAssertTrue(try r.hint("Disable", r.jobs("com.example.backup"))?.contains("waits for com.example.sync") == true, "one at a time")
        r.launchctl.held = false
        await eventually("over") { r.acts.work == nil && r.status("com.example.sync") == "Not loaded" }
        XCTAssertEqual(r.launchctl.lines, ["bootout gui/501/com.example.sync"])
        XCTAssertEqual(r.acts.notes, [])
        XCTAssertEqual(r.said.last, "com.example.sync was stopped")
        r.acts.ask(.start, try r.jobs("com.example.sync"))
        XCTAssertTrue(r.acts.question == nil, "Start asks nothing")
        await eventually("it runs again") { r.status("com.example.sync") == "Running" }
    }

    func testTheOutcomeIsWhatIsRead() async throws {
        let r = try await rig()
        r.launchctl.answer = { _ in LaunchAnswer(status: 0) }
        r.acts.ask(.stop, try r.jobs("com.example.sync"))
        r.acts.answer(true)
        await eventually("told") { r.acts.notes.count == 1 }
        XCTAssertEqual(r.acts.notes.first?.text, "com.example.sync: macOS said yes, but it still runs")
        await eventually("read") { r.status("com.example.sync") == "Running" }
        // An error, and it went all the same.
        let launchctl = r.launchctl
        launchctl.answer = { launchctl.obey($0); return LaunchAnswer(status: 5, text: "Input/output error") }
        let note = try XCTUnwrap(r.acts.notes.first)
        r.acts.again(note, r.s.live.jobs[note.id])
        XCTAssertTrue(r.acts.question != nil, "Try Again asks again")
        r.acts.answer(true)
        await eventually("gone") { r.status("com.example.sync") == "Not loaded" }
        await eventually("no line") { r.acts.notes.isEmpty && r.acts.work == nil }
        launchctl.answer = { _ in LaunchAnswer(status: 113, text: "Could not find\u{202e}service\nmore") }
        r.acts.ask(.start, try r.jobs("com.example.backup"))
        await eventually("an error") { r.acts.notes.first?.text == "com.example.backup was not started. macOS said: Could not find service" }
        launchctl.answer = { _ in LaunchAnswer(status: 150) }
        await eventually("free") { r.acts.work == nil }
        r.acts.ask(.start, try r.jobs("com.example.backup"))
        await eventually("protected") { r.acts.notes.first?.text == "com.example.backup was not started: macOS does not allow it" }
    }

    func testSeveralAndWhatIsLeftAlone() async throws {
        let r = try await rig(), all = try r.jobs("com.example.sync", "com.example.backup", "com.example.old", "com.apple.made-up")
        r.acts.ask(.disable, all)
        let question = try XCTUnwrap(r.acts.question)
        XCTAssertEqual(question.title, "Disable 3 services?")
        XCTAssertEqual(question.names, ["com.example.sync", "com.example.backup", "com.apple.made-up"])
        XCTAssertEqual(question.also, "Stop Them Too")
        XCTAssertTrue(question.leftOut.first?.hasPrefix("com.example.old is left alone") == true)
        XCTAssertTrue(question.warning.contains("goes on running") && question.warning.contains("part of macOS"))
        // One of them got another number while the question stood.
        r.s.feed.loaded[.user]?[1].pid = 1_412
        r.acts.answer(true)
        await eventually("over") { r.acts.work == nil && r.acts.notes.count == 1 }
        XCTAssertEqual(r.acts.notes.first?.text, "com.example.sync was left alone: changed meanwhile")
        XCTAssertEqual(r.launchctl.lines, ["disable gui/501/com.example.backup", "disable gui/501/com.apple.made-up"])
        let many = ServiceQuestion(action: .stop, jobs: Array(repeating: all[0], count: 8))
        XCTAssertEqual(many.names.count, 6)
        XCTAssertEqual(many.names.last, "and 3 more")
    }

    func testStopItTooTellsBoth() async throws {
        let r = try await rig(), launchctl = r.launchctl
        launchctl.answer = { $0.contains("disable") ? launchctl.obey($0) : LaunchAnswer(status: 1, text: "Not permitted") }
        r.acts.ask(.disable, try r.jobs("com.example.sync"))
        XCTAssertEqual(r.acts.question?.also, "Stop It Too")
        r.acts.answer(true, stopsToo: true)
        await eventually("told") { r.acts.notes.count == 1 && r.acts.work == nil }
        XCTAssertEqual(r.launchctl.lines, ["disable gui/501/com.example.sync", "bootout gui/501/com.example.sync"])
        XCTAssertEqual(r.acts.notes.first?.text, "com.example.sync is disabled now. com.example.sync was not stopped. macOS said: Not permitted")
        XCTAssertTrue(r.said.last?.contains("was disabled") == true && r.said.last?.contains("not stopped") == true)
        XCTAssertEqual(r.acts.notes.first?.again, .stop)
        // The first step fails: no second one.
        launchctl.answer = { _ in LaunchAnswer(status: 1, text: "Not permitted") }
        r.acts.ask(.disable, try r.jobs("com.apple.made-up"))
        r.acts.answer(true, stopsToo: true)
        await eventually("told too") { r.acts.notes.count == 2 && r.acts.work == nil }
        XCTAssertEqual(r.launchctl.calls.count, 3)
        XCTAssertTrue(r.acts.notes.last?.text.hasSuffix("It was not stopped either.") == true)
    }

    // MARK: Cancel, a closed window, another tab

    func testCancelEndsTheWaitAndNotTheAction() async throws {
        let r = try await rig()
        r.launchctl.held = true
        r.acts.ask(.disable, try r.jobs("com.example.sync", "com.example.backup"))
        r.acts.answer(true)
        await eventually("begun") { r.launchctl.calls.count == 1 }
        await r.s.settle()
        let table = try XCTUnwrap(r.s.table)
        r.s.window.makeFirstResponder(table)
        try r.s.press(53, "\u{1b}")
        XCTAssertTrue(r.acts.work == nil)
        XCTAssertEqual(r.acts.notes.map(\.text), ["com.example.sync: Prosper waits no longer. What macOS was asked, Disable, goes on", "com.example.backup was left alone: you pressed Cancel"])
        XCTAssertFalse(r.acts.cancel())
        r.launchctl.held = false
        await eventually("it was done all the same") { (try? r.job("com.example.sync").isDisabled) == true }
        XCTAssertEqual(r.launchctl.calls.count, 1, "the second one is not begun")
    }

    func testPausedCoveredAndOnTheOtherTab() async throws {
        let r = try await rig(paused: true)
        r.acts.ask(.stop, try r.jobs("com.example.sync"))
        r.acts.answer(true)
        await eventually("paused, and read") { r.acts.work == nil && r.status("com.example.sync") == "Not loaded" }
        XCTAssertTrue(r.s.model.refresh.isPaused)

        r.launchctl.held = true
        r.acts.ask(.start, try r.jobs("com.example.sync"))
        await eventually("begun") { r.status("com.example.sync") == "Starting" }
        await r.s.open(.processes)
        r.launchctl.held = false
        await eventually("over") { r.acts.work == nil }
        XCTAssertEqual(r.said.last, "com.example.sync was started")
        await r.s.open(.services)
        await eventually("read when it is seen again, paused or not") { r.status("com.example.sync") == "Running" }

        r.s.covered = true
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: r.s.window)
        r.acts.ask(.stop, try r.jobs("com.example.sync"))
        r.acts.answer(true)
        await eventually("covered") { r.acts.work == nil }
        XCTAssertEqual(r.said.last, "com.example.sync was stopped")
        r.s.covered = false
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: r.s.window)
        await eventually("uncovered") { r.status("com.example.sync") == "Not loaded" }
    }

    /// Paused, an action ends on the other tab, and a reading from before it is still on its way when this one is seen again.
    func testAnActionThatEndsDuringAnOlderReadingIsShown() async throws {
        let r = try await rig(paused: true), asked = r.s.feed.asked
        XCTAssertNotEqual(r.status("com.example.sync"), "Not loaded")
        (r.s.feed.isOld, r.s.feed.held) = (true, true)
        r.s.live.ask(isFull: true)
        await eventually("on its way") { r.s.feed.asked == asked + 1 }
        await r.s.open(.processes)
        r.s.feed.loaded[.user]?.removeAll { $0.label == "com.example.sync" }
        r.acts.onChange()
        await r.s.open(.services)
        XCTAssertTrue(r.s.live.isReading)
        r.s.feed.held = false
        await eventually("read once more") { r.status("com.example.sync") == "Not loaded" }
        XCTAssertEqual(r.s.feed.asked, asked + 2)
    }

    func testAClosedWindowBeginsNothingMore() async throws {
        let r = try await rig(), acts = r.acts
        r.launchctl.held = true
        acts.ask(.disable, try r.jobs("com.example.sync", "com.example.backup"))
        acts.answer(true)
        await eventually("begun") { r.launchctl.calls.count == 1 }
        r.s.window.close()
        r.launchctl.held = false
        await eventually("the first is done") { r.s.feed.disabled[.user]?["com.example.sync"] == true }
        for _ in 0..<10 { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(r.launchctl.calls.count, 1)
        XCTAssertTrue(acts.work == nil && acts.notes.isEmpty && acts.doer == nil)

        let q = try await rig()
        q.acts.ask(.stop, try q.jobs("com.example.sync"))
        q.s.window.close()
        q.acts.answer(true)
        for _ in 0..<5 { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(q.launchctl.calls.count, 0, "a question that was open does nothing")
    }

    // MARK: Go to Program

    func testGoToProgram() async throws {
        let r = try await rig(), model = r.s.model, id = rows[2].id
        model.setOpen(rows[0].id, false)
        XCTAssertFalse(model.rows.contains { $0.id == id })
        r.acts.go(try r.job("com.example.sync"))
        XCTAssertFalse(model.frame.isOnServices)
        await r.s.settle()
        let table = try XCTUnwrap(r.s.views(ProcessNSTableView.self).first), place = try XCTUnwrap(model.rows.firstIndex { $0.id == id })
        XCTAssertEqual(table.selectedRowIndexes, [place], "its branch is open and its row chosen")
        XCTAssertEqual(r.acts.notes.map(\.text), [], "it is shown: nothing to say")
        XCTAssertTrue(r.s.window.firstResponder === table)
        XCTAssertTrue(table.rows(in: table.visibleRect).contains(place))
        await r.s.open(.services)
        await r.s.open(.processes)
        XCTAssertEqual(r.s.views(ProcessNSTableView.self).first?.selectedRowIndexes, [place], "there and back")
        XCTAssertEqual(model.actions.selected, [id])

        await r.s.open(.services)
        model.type("other")
        await eventually("searched") { model.rows.count == 1 }
        r.acts.go(try r.job("com.example.sync"))
        XCTAssertTrue(!model.frame.isOnServices && model.search.text == "other", "the search stays")
        XCTAssertEqual(r.acts.notes.map(\.text), [])
        XCTAssertEqual(model.actions.notes.map(\.id), [id], "#3231: the line in the tab Processes has the button")
        await r.s.open(.services)
        r.acts.go(try r.job("com.apple.made-up"))
        XCTAssertTrue(r.acts.notes.last?.text.contains("is not in the list of Processes") == true)
        XCTAssertTrue(model.frame.isOnServices)
    }

    // MARK: look

    func testTheQuestionAndTheLinesFitTheSmallestWindow() async throws {
        for still in [false, true] {
            let r = try await rig(NSSize(width: 560, height: 360)), jobs = try r.jobs("com.example.sync", "com.example.backup", "com.apple.made-up")
            let host = NSHostingView(rootView: ProcessInspectorView(model: r.s.model).environment(\._accessibilityReduceMotion, still))
            r.s.window.contentView = host
            await r.s.settle()
            let tall = try XCTUnwrap(r.s.table?.enclosingScrollView).frame.height
            r.launchctl.answer = { _ in LaunchAnswer(status: 1, text: "Not permitted") }
            r.acts.ask(.disable, jobs)
            await r.s.settle()
            XCTAssertEqual(r.s.views(QuestionKeysView.self).count, 1)
            let card = NSHostingView(rootView: ProcessQuestionCard(question: try XCTUnwrap(r.acts.question), answer: { _ in }))
            XCTAssertLessThanOrEqual(card.fittingSize.width, 560)
            // Tab goes round all three buttons, and Space presses the third: Stop Them Too.
            let keys = try XCTUnwrap(r.s.views(QuestionKeysView.self).first)
            r.s.window.makeFirstResponder(keys)
            try r.s.press(48, "\t")
            await r.s.settle()
            try r.s.press(48, "\t")
            await r.s.settle()
            try r.s.press(49, " ")
            await eventually("told") { r.acts.notes.count == 3 && r.acts.work == nil }
            XCTAssertTrue(r.acts.notes.allSatisfy { $0.text.hasSuffix("either.") }, "the third button was pressed")
            await r.s.settle()
            let list = try XCTUnwrap(r.s.table?.enclosingScrollView).frame.height
            XCTAssertTrue(list < tall && list > 80, "\(list) of \(tall)")
        }
    }

    /// Pictures for a person, only with PROSPER_RENDER_DIR.
    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map({ URL(fileURLWithPath: $0) }) else { throw XCTSkip("no folder") }
        let saved = (ThemeRuntime.palette, ThemeRuntime.scale, NSApp?.appearance)
        defer { (ThemeRuntime.palette, ThemeRuntime.scale) = (saved.0, saved.1); NSApp?.appearance = saved.2 }
        let themes = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/ProsperApp/Resources/extensions").standardized
        let store = ThemeStore(defaults: scratchDefaults("3149"), cacheDir: tempDir("3149-themes"))
        store.setAvailable([("dark", "theme-default", ThemeAppearance.dark), ("light", "theme-daylight", .light)].map {
            ThemeDescriptor(id: $0.0, title: $0.0, appearance: $0.2, extensionID: "test", jsonPath: themes.appendingPathComponent("\($0.1)/theme.json"))
        })
        for theme in ["dark", "light"] {
            store.select(id: theme)
            NSApplication.shared.appearance = NSAppearance(named: theme == "dark" ? .darkAqua : .aqua)
            let r = try await rig(NSSize(width: 980, height: 480))
            func save(_ view: NSView, _ kind: String) async throws {
                view.appearance = NSApp?.appearance
                await r.s.settle()
                let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width) * 2, pixelsHigh: Int(view.bounds.height) * 2, bitsPerSample: 8,
                                                             samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                picture.size = view.bounds.size
                view.cacheDisplay(in: view.bounds, to: picture)
                try picture.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("look-\(theme)-\(kind).png"))
            }
            let page = try XCTUnwrap(r.s.window.contentView), all = try r.jobs("com.example.sync", "com.example.backup", "com.example.old")
            // A menu cannot be drawn: its entries as text, grey as they are.
            let menu = VStack(alignment: .leading, spacing: 4) {
                ForEach(Array([[all[0]], [all[2]], all].enumerated()), id: \.offset) { _, jobs in
                    Text(jobs.map(\.label).joined(separator: ", ")).bold()
                    ForEach(Array(r.acts.entries(jobs).enumerated()), id: \.offset) { _, entry in
                        if let entry { Text("\(entry.title)    [\(entry.hint)]").foregroundStyle(entry.isEnabled ? Neon.textPrimary : Neon.textSecondary.opacity(0.6)) } else { Divider() }
                    }
                }
            }.font(Neon.font(12)).foregroundStyle(Neon.textPrimary).padding(12).frame(width: 900, alignment: .leading).background(Neon.card)
            let drawn = NSHostingView(rootView: menu)
            drawn.frame.size = drawn.fittingSize
            try await save(drawn, "menu")
            r.acts.ask(.stop, [all[0]])
            try await save(page, "stop-question")
            r.acts.answer(false)
            r.s.model.actions.ask(.end, [rows[2].id])
            try await save(page, "end-question")
            r.s.model.actions.answer(false)
            r.launchctl.held = true
            r.acts.ask(.start, [all[1]])
            await eventually("starting") { r.status("com.example.backup") == "Starting" }
            try await save(page, "starting")
            r.launchctl.answer = { _ in LaunchAnswer(status: 1, text: "Operation not permitted") }
            r.launchctl.held = false
            await eventually("told") { r.acts.work == nil && r.acts.notes.count == 1 }
            r.launchctl.answer = { _ in LaunchAnswer(status: 0) }
            r.acts.ask(.stop, [all[0], all[2]])
            r.acts.answer(true)
            await eventually("results") { r.acts.work == nil && r.acts.notes.count == 2 }
            try await save(page, "results")
        }
    }
}
