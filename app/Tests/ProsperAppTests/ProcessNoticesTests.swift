import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3442: what is told, when, and where a click leads. No notice is sent and macOS is asked for nothing: all of it is made up.
@MainActor
final class ProcessNoticesTests: XCTestCase {
    /// What lies in the launchd folders, for a reading beside the main thread.
    private final class Disk: @unchecked Sendable {
        private let lock = NSLock()
        private var _files: [String: String] = [:], _programs: [String: String] = [:], _reads = 0
        var files: [String: String] { get { lock.withLock { _files } } set { lock.withLock { _files = newValue } } }
        var programs: [String: String] { get { lock.withLock { _programs } } set { lock.withLock { _programs = newValue } } }
        var reads: Int { lock.withLock { _reads } }
        func read() -> LaunchFolderFiles { lock.withLock { _reads += 1; return LaunchFolderFiles(files: _files, programs: _programs) } }
    }

    @MainActor private final class Rig {
        let mac = LogMac(), disk = Disk(), main = ProcessInspectorWindow(), feed: ProcessFeed
        var look: ProcessLook = .ended
        var sent: [ProcessNotice] = [], answer = true, mayAsk = true, asked = 0, looked = 0, uptime = 100.0, now = Date(timeIntervalSince1970: 1_000_000)
        var kept: ProcessNoticeChoice?, known: ProcessNoticeServices.Known?, timers: [(wait: Double, run: () -> Void)] = [], cancelled = 0
        var changed: (() -> Void)?, watches = 0, stops = 0, opened: [NSWindow] = []
        var question: CheckedContinuation<Bool, Never>?, holdsQuestion = false
        /// #3492: where Prosper hears that it is in front.
        let centre = NotificationCenter()
        func toFront() { centre.post(name: NSApplication.didBecomeActiveNotification, object: nil) }
        var notices: ProcessNotices { main.notices }

        init(_ rows: [ProcessRow] = [fakeProcess(7)], known: ProcessNoticeServices.Known? = nil) {
            feed = ProcessFeed(rows)
            self.known = known
            let mac = mac, disk = disk
            main.present = { _ in }
            main.rememberFrame = { _ in }
            main.isCovered = { _ in false }
            // Those with the numbers 7 and 8 started at 10, as fakeProcess says, 9 later.
            let signals = ProcessSignals(refusal: { _ in nil }, kill: { _, _, _ in XCTFail("a signal"); return "a test" }, start: { $0 == 9 ? 1_001_000_000 : 10_000_000 })
            main.makeModel = { [unowned self] in feed.model(signals: signals, coloursOff: []) }
            main.look = { [unowned self] _ in self.look }
            main.log.book.make = { mac.tools }
            main.log.present = { [unowned self] in opened.append($0) }
            main.log.rememberFrame = { _ in }
            main.log.isOnTop = { false }
            main.log.isCovered = { _ in true }
            main.ended.isOnTop = { false }
            main.notices.use(.init(
                ask: { [unowned self] in
                    asked += 1
                    if holdsQuestion { return await withCheckedContinuation { self.question = $0 } }
                    return answer
                },
                isAllowed: { [unowned self] in looked += 1; return answer },
                send: { [unowned self] in
                    guard answer else { return false }
                    sent.append($0)
                    return true
                },
                centre: centre,
                load: { [unowned self] in kept ?? ProcessNoticeChoice() }, keep: { [unowned self] in kept = $0 },
                uptime: { [unowned self] in uptime }, now: { [unowned self] in now },
                after: { [unowned self] wait, run in timers.append((wait, run)); return { [weak self] in self?.cancelled += 1; self?.timers = [] } },
                maker: { $0 == "/opt/example/a" ? "Example Ltd" : nil },
                services: .init(folders: [], places: { _ in ["/made/up"] }, read: { _, _ in disk.read() },
                                watch: { [unowned self] _, run in watches += 1; changed = { run() }; return { [weak self] in self?.stops += 1; self?.changed = nil } },
                                load: { [unowned self] in self.known }, keep: { [unowned self] in self.known = $0 }, now: { [unowned self] in now })))
        }
        /// The work beside the main thread is done and its words are here.
        func rest() async {
            for _ in 0..<6 {
                if let queue = main.log.book.queue { await withCheckedContinuation { next in queue.async { next.resume() } } }
                await withCheckedContinuation { next in DispatchQueue.main.async { next.resume() } }
            }
        }
        func on(_ kinds: ProcessNoticeKind...) async {
            main.extLive = true
            for kind in kinds { notices.set(kind, true) }
            await eventually("macOS has answered") { self.notices.isAllowed != nil }
            await rest()
        }
        func run(_ pids: some Sequence<Int32>, _ path: String, parent: Int32 = 1, start: Int = 1_001) async {
            for _ in 0..<10 where mac.planned > 0 { mac.pass(); await rest() }
            mac.pass()
            await rest()
            mac.run(pids, path, parent: parent, start: start)
            await rest()
        }
        func fire() async {
            let due = timers
            timers = []
            for one in due { one.run() }
            await rest()
        }
        func put(_ files: [String: String]) async {
            let before = disk.reads
            disk.files = files
            changed?()
            await eventually("it was read") { self.disk.reads > before }
            await rest()
            await rest()
        }
    }
    /// A view can be let go later than its row, and still ask.
    private static var kept: [Rig] = []
    private func rig(_ rows: [ProcessRow] = [fakeProcess(7)], known: ProcessNoticeServices.Known? = nil) -> Rig {
        let r = Rig(rows, known: known)
        Self.kept.append(r)
        addTeardownBlock { @MainActor in r.main.extLive = false }
        return r
    }
    private func subject(_ name: String, _ pid: Int32 = 1, since: Date? = nil) -> ProcessNoticeSubject {
        ProcessNoticeSubject(name: name, line: "line", target: .program(LogMac.id(pid, 5), name: name), since: since)
    }

    // MARK: on and off

    func testOffAtFirstAndNothingIsReadOrAsked() async {
        let r = rig()
        XCTAssertEqual(r.notices.choice.on, [])
        r.main.extLive = true
        r.notices.look()
        await r.rest()
        XCTAssertEqual([r.asked, r.watches, r.disk.reads, r.mac.opened], [0, 0, 0, 0])
        XCTAssertTrue(r.notices.isIdle)
        XCTAssertFalse(r.main.log.book.isOn)
    }

    func testTheLogsOwnSwitchStaysOff() async {
        let r = rig()
        await r.on(.started, .ended)
        XCTAssertEqual([r.asked, r.mac.opened, r.watches], [1, 1, 0], "one question, one watch, no folder")
        XCTAssertTrue(r.main.log.book.isOn)
        XCTAssertFalse(r.main.log.book.isKept)
        r.notices.set(.started, false)
        XCTAssertTrue(r.main.log.book.isOn, "the ended ones need it")
        r.notices.set(.ended, false)
        XCTAssertFalse(r.main.log.book.isOn)
        XCTAssertTrue(r.notices.isIdle)
    }

    func testSwitchedOffItWatchesNoFolder() async {
        let r = rig()
        await r.on(.added)
        await eventually("the watch") { r.watches == 1 }
        XCTAssertFalse(r.main.log.book.isOn, "no program is watched for a service")
        await eventually("the first reading") { r.known != nil }
        r.notices.set(.added, false)
        XCTAssertEqual(r.stops, 1)
        XCTAssertTrue(r.changed == nil)
        XCTAssertTrue(r.known == nil, "nothing is kept for nobody")
        XCTAssertTrue(r.notices.isIdle)
    }

    func testTheExtensionTurnsAllOffAndOn() async {
        let r = rig()
        await r.on(.started, .removed)
        await eventually("the first reading") { r.known != nil }
        await r.run([20, 21], "/opt/a/tool")
        await r.run([22], "/opt/a/tool")
        XCTAssertEqual(r.timers.count, 1)
        r.main.extLive = false
        XCTAssertTrue(r.notices.isIdle)
        XCTAssertEqual([r.stops, r.cancelled], [1, 1])
        XCTAssertTrue(r.known != nil, "as when Prosper quits: told at the next start")
        r.notices.clicked(ProcessNoticeTarget.services.info)
        XCTAssertTrue(r.main.window == nil, "a click finds nothing on")
        r.main.extLive = true
        await eventually("both again") { r.watches == 2 && r.main.log.book.isOn }
    }

    func testANoOfMacOSIsSaidAndNothingRuns() async {
        let r = rig()
        r.answer = false
        await r.on(.started, .added)
        XCTAssertEqual(r.notices.isAllowed, false)
        XCTAssertTrue(r.notices.isIdle)
        XCTAssertEqual(ProcessNoticePane.subtitle(.started, isOn: true, isAllowed: false), ProcessNoticePane.refused)
        XCTAssertEqual(ProcessNoticePane.subtitle(.ended, isOn: false, isAllowed: false), ProcessNoticePane.words(.ended))
        r.answer = true         // in System Settings
        r.notices.look()
        await eventually("it runs") { r.main.log.book.isOn && r.watches == 1 }
        r.answer = false        // and taken back while it runs
        await r.run([20], "/opt/a/tool")
        await eventually("it stopped") { r.notices.isIdle }
        XCTAssertEqual(r.sent, [])
    }

    /// #3492: without the settings page.
    func testAllowedAgainItSpeaksAgain() async {
        let r = rig(known: .init(at: Date(timeIntervalSince1970: 900_000), files: [:]))
        r.disk.files = [a: "com.example.a"]
        r.answer = false
        await r.on(.added, .started)        // the services first: with none of theirs on, what is known of them goes at once
        XCTAssertNil(r.known, "refused: what comes from now on is not told later")
        XCTAssertEqual(r.looked, 0)
        for time in 1...2 {
            r.toFront()
            r.toFront()         // the page asks at the same moment
            await eventually("asked") { r.looked == time }
            await r.rest()
            XCTAssertEqual(r.looked, time, "still refused: once for each time")
            XCTAssertTrue(r.notices.isIdle)
        }
        r.mac.run([20], "/opt/a/early", start: 999)
        r.answer = true         // in System Settings
        r.toFront()
        await eventually("it runs") { r.main.log.book.isOn && r.known?.files.count == 1 }
        await r.rest()
        await r.run([21], "/opt/a/late")
        await eventually("the notice") { !r.sent.isEmpty }
        XCTAssertEqual(r.sent.map(\.title), ["Started: late"], "nothing of the time between")
        XCTAssertEqual([r.asked, r.looked], [1, 3])
        r.toFront()
        await r.rest()
        XCTAssertEqual(r.looked, 3, "allowed, nobody asks")
        // macOS says no to a notice.
        r.answer = false
        r.uptime += 5
        await r.run([22], "/opt/a/unheard")
        await eventually("it stopped") { r.notices.isIdle && r.mac.closed == 1 }
        r.mac.now = 1_002       // those of before are old then
        r.answer = true
        r.toFront()
        await eventually("it runs again") { r.main.log.book.isOn }
        await r.rest()
        r.uptime += 5
        await r.run([23], "/opt/a/heard", start: 1_003)
        await eventually("the next one") { r.sent.count == 2 }
        XCTAssertEqual(r.sent.last?.title, "Started: heard")
    }

    func testNothingIsAskedWhileNoKindIsOn() async {
        let r = rig()
        r.main.extLive = true
        r.toFront()
        r.answer = false
        await r.on(.started)
        r.notices.set(.started, false)
        r.toFront()
        r.notices.set(.started, true)
        await r.rest()
        r.main.extLive = false
        r.toFront()
        await r.rest()
        XCTAssertEqual(r.looked, 0)
    }

    func testTheAnswerComesLate() async {
        let r = rig()
        r.holdsQuestion = true
        r.main.extLive = true
        r.notices.set(.started, true)
        await eventually("the question") { r.question != nil }
        XCTAssertEqual(ProcessNoticePane.subtitle(.started, isOn: true, isAllowed: r.notices.isAllowed), ProcessNoticePane.waits)
        r.answer = false
        r.notices.look()
        await r.rest()
        XCTAssertTrue(r.notices.isAllowed == nil, "no answer yet is not a no")
        r.notices.set(.started, false)
        r.question?.resume(returning: true)
        await eventually("the answer") { r.notices.isAllowed == true }
        XCTAssertTrue(r.notices.isIdle, "switched off meanwhile")
    }

    // MARK: programs

    func testAStartAndAnEnd() async {
        let r = rig()
        await r.on(.started, .ended)
        await r.run([10], "/opt/a/Example")
        XCTAssertEqual(r.sent.last.map { [$0.title, $0.body] }, ["Started: Example", "by launchd (1)"])
        r.uptime += 5
        await r.run([20], "/opt/a/tool\n", parent: 10)
        XCTAssertEqual(r.sent.last.map { [$0.title, $0.body] }, ["Started: tool", "by Example (10)"], "a name is a stranger's")
        XCTAssertEqual(Set(r.sent.map(\.id)).count, 1, "one takes the place of the other")
        r.uptime += 5
        r.mac.now = 1_001 + 123
        r.mac.end(20, 9)
        await r.rest()
        await r.run([], "")
        XCTAssertEqual(r.sent.last.map { [$0.title, $0.body] }, ["Ended: tool", "after 2 min 3 s. By signal 9 (kill)"])
        XCTAssertEqual(r.sent.count, 3)
        XCTAssertFalse(r.sent.contains { $0.hasSound }, "no sound unless it is wanted")
        r.notices.set(hasSound: true)
        r.uptime += 5
        await r.run([30], "/opt/a/tool")
        XCTAssertEqual(r.sent.last?.hasSound, true)
    }

    func testOnlyWhatTheRulesLetThrough() async {
        let r = rig()
        await r.on(.started)
        var rules = r.notices.rules(false)
        rules.add(NoticeRule(false, "/opt/quiet/*"))
        r.notices.set(rules, false)
        XCTAssertEqual(r.kept?.programs.stored, ["-/opt/quiet/*", "+*"])
        await r.run([20], "/opt/quiet/tool")
        XCTAssertEqual(r.sent, [])
        XCTAssertEqual(r.timers.count, 0)
        await r.run([21], "/opt/loud/tool")
        XCTAssertEqual(r.sent.map(\.title), ["Started: tool"])
    }

    func testAShellThatBecameAToolIsOneStart() async {
        let r = rig()
        await r.on(.started)
        await r.run([20], "/opt/a/first")
        await r.run([21], "/opt/a/shell")
        r.mac.exec(21, "/opt/a/tool")
        await r.run([], "")
        r.uptime += 5
        await r.fire()
        XCTAssertEqual(r.sent.map(\.title), ["Started: first", "Started: tool"])
    }

    // MARK: floods

    func testOneNoticeInFiveSeconds() {
        var flood = ProcessNoticeFlood()
        XCTAssertTrue(flood.wait(at: 100) == nil)
        flood.add(.started, subject("a"))
        XCTAssertEqual(flood.next(at: 100)?.all.map(\.name), ["a"], "the first one at once")
        flood.add(.ended, subject("b"))
        flood.add(.started, subject("c", 2))
        flood.add(.ended, subject("d"))
        XCTAssertTrue(flood.next(at: 104.9) == nil, "of another kind neither")
        XCTAssertEqual(flood.wait(at: 101), 4)
        XCTAssertEqual(flood.next(at: 105)?.all.map(\.name), ["b", "d"], "who waits longest")
        XCTAssertTrue(flood.next(at: 109) == nil)
        flood.drop(.started, LogMac.id(2, 5))
        XCTAssertTrue(flood.wait(at: 200) == nil)
    }

    func testABurstIsOneNotice() async {
        let r = rig()
        await r.on(.started)
        await r.run([20], "/opt/a/first")
        await r.run(Int32(100_100)..<100_114, "/opt/a/tool")
        XCTAssertEqual(r.sent.count, 1)
        XCTAssertEqual(r.timers.map(\.wait), [5])
        r.uptime += 5
        await r.fire()
        XCTAssertEqual(r.sent.last.map { [$0.title, $0.body] }, ["14 programs started", "tool, tool, tool and 11 more"])
        XCTAssertEqual(r.sent.last?.target, .log)
        XCTAssertEqual([r.sent.count, r.timers.count], [2, 0], "no timer while nothing waits")
    }

    // MARK: services

    private let a = "/made/up/a.plist", b = "/made/up/b.plist", c = "/made/up/c.plist"

    func testTheFirstTimeNothingIsNew() async {
        let r = rig()
        r.disk.files = [a: "com.example.a", b: "com.example.b"]
        await r.on(.added, .removed)
        await eventually("the first reading") { r.known != nil }
        await r.rest()
        XCTAssertEqual(r.sent, [], "nobody hears of every service there is")
        XCTAssertEqual(r.known?.files.count, 2)
        r.disk.programs = [c: "/opt/example/a"]
        await r.put([a: "com.example.a", b: "com.example.b", c: "com.example.c"])
        await eventually("the notice") { r.sent.count == 1 }
        XCTAssertEqual(r.sent.last.map { [$0.title, $0.body] }, ["New service: com.example.c", "In /made/up, by Example Ltd"])
        XCTAssertEqual(r.sent.last?.target, .service(path: c, label: "com.example.c"))
        r.uptime += 5
        await r.put([a: "com.example.a", c: "com.example.c"])
        await eventually("the other") { r.sent.count == 2 }
        XCTAssertEqual(r.sent.last.map { [$0.title, $0.body] }, ["Service removed: com.example.b", "It was in /made/up"])
        XCTAssertEqual(r.sent.last?.target, .services)
    }

    func testWhatCameWhileProsperDidNotRunIsSaidOnce() async {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let r = rig(known: .init(at: now - 86_400, files: [:]))
        r.disk.files = [a: "com.example.a", b: "com.example.b", c: "com.example.c"]
        await r.on(.added)
        await eventually("the notice") { r.sent.count == 1 }
        XCTAssertEqual(r.sent.last.map { [$0.title, $0.body] }, ["3 services were added since yesterday", "com.example.a, com.example.b, com.example.c"])
        XCTAssertEqual(r.known, .init(at: now, files: r.disk.files))
        r.uptime += 5
        r.main.extLive = false
        r.main.extLive = true
        await eventually("read once more") { r.disk.reads == 2 }
        await r.rest()
        XCTAssertEqual(r.sent.count, 1)
    }

    func testTheRulesOfServicesAndSince() async {
        let r = rig()
        await r.on(.added)
        await eventually("the first reading") { r.known != nil }
        r.notices.set(NoticeRules(stored: ["-com.example.*", "+*"]), true)
        await r.put([a: "com.example.a"])
        XCTAssertEqual(r.sent, [])
        let then = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertEqual(ProcessNoticeWords.since(then, now: then + 60), "since \(ProcessLogWords.stamp(then).suffix(8).prefix(5))")
        XCTAssertEqual(ProcessNoticeWords.since(then, now: then + 40 * 86_400), "since \(ProcessLogWords.stamp(then).prefix(10))")
        XCTAssertTrue(ProcessNoticeWords.notice(.added, [subject("a", since: then), subject("b")], hasSound: false, now: then)?.title == "2 services were added", "not true of all")
    }

    /// The real watch, on a folder of the row's own that is not there at first.
    func testTheWatchOfAFolder() async throws {
        let home = tempDir().path, agents = home + "/agents", services = ProcessNoticeServices()
        var added: [String] = [], kept: ProcessNoticeServices.Known?
        services.tools = .init(folders: [LaunchFolder(agents, .own)], load: { nil }, keep: { kept = $0 })
        services.onNews = { added += $0.added.map(\.label) }
        services.isOn = true
        addTeardownBlock { @MainActor in services.isOn = false }
        await eventually("the start") { services.isWatching }
        try FileManager.default.createDirectory(atPath: agents, withIntermediateDirectories: true)
        let list = try PropertyListSerialization.data(fromPropertyList: ["Label": "com.example.late"], format: .xml, options: 0)
        try list.write(to: URL(fileURLWithPath: agents + "/late.plist"), options: .atomic)
        await eventually("the new file") { added == ["com.example.late"] }
        try list.write(to: URL(fileURLWithPath: agents + "/later.plist"), options: .atomic)
        await eventually("and one in the folder itself") { added.count == 2 }
    }

    // MARK: a click

    func testEachNoticeLeadsToItsOwnSubject() async {
        let r = rig()
        await r.on(.started, .ended, .added)
        var led: [ProcessNoticeTarget] = []
        r.notices.open = { led.append($0) }
        await eventually("the first reading") { r.known != nil }
        await r.run([20], "/opt/a/one")
        r.uptime += 5
        r.mac.end(20)
        await r.run([], "")
        r.uptime += 5
        await r.put([a: "com.example.a"])
        await eventually("three on the screen") { Set(r.sent.map(\.id)).count == 3 }
        for notice in r.sent { r.notices.clicked(notice.target.info) }
        XCTAssertEqual(led, [.program(LogMac.id(20, 1_001), name: "one"), .ended(LogMac.id(20, 1_001), name: "one"), .service(path: a, label: "com.example.a")])
    }

    func testWhatANoticeCarries() {
        let id = ProcessIdentity(pid: 7, startSeconds: 10, startMicroseconds: 3)
        for target in [ProcessNoticeTarget.program(id, name: "a"), .ended(id, name: "b"), .service(path: a, label: "c"), .log, .services] {
            XCTAssertEqual(ProcessNoticeTarget(target.info), target)
        }
        XCTAssertTrue(ProcessNoticeTarget([:]) == nil)
        XCTAssertTrue(ProcessNoticeTarget(["kind": "program", "pid": "99999999999", "seconds": "1", "rest": "0"]) == nil)
        XCTAssertTrue(ProcessNoticeTarget(["kind": "service"]) == nil)
    }

    func testAClickOnAProgramShowsItsRow() async throws {
        let one = fakeProcess(7), r = rig([one, fakeProcess(8)])
        await r.on(.started)
        r.look = .there(one, parent: nil)
        r.notices.clicked(ProcessNoticeTarget.program(one.id, name: "p7").info)
        let model = try XCTUnwrap(r.main.model)
        await eventually("its row") { model.actions.selected == [one.id] }
        // It started after the last reading of the open window.
        let new = fakeProcess(9, start: 1_001)
        r.feed.rows = [one, fakeProcess(8), new]
        r.look = .there(new, parent: nil)
        r.notices.clicked(ProcessNoticeTarget.program(new.id, name: "p9").info)
        await eventually("the new row") { model.actions.selected == [new.id] }
        XCTAssertEqual(r.main.ended.count, 0)
    }

    func testAClickNeverOpensAnotherProgramWithTheNumber() async {
        let other = fakeProcess(7, start: 99), asked = LogMac.id(7, 10), r = rig([other])
        await r.on(.started)
        r.main.ended.present = { _ in }
        r.look = .there(other, parent: nil)
        r.notices.clicked(ProcessNoticeTarget.program(asked, name: "old").info)
        XCTAssertTrue(r.main.ended.window(asked) != nil, "what is known of the ended one")
        XCTAssertTrue(r.main.model == nil)
        r.look = .ended
        r.notices.clicked(ProcessNoticeTarget.ended(LogMac.id(8, 10), name: "gone").info)
        XCTAssertEqual(r.main.ended.count, 2)
    }

    func testAClickOnSeveralAndOnServices() async throws {
        let r = rig()
        await r.on(.started)
        r.notices.clicked(ProcessNoticeTarget.log.info)
        XCTAssertTrue(r.main.log.window != nil)
        XCTAssertTrue(r.main.window == nil)
        r.notices.clicked(ProcessNoticeTarget.services.info)
        XCTAssertEqual(r.main.model?.frame.tab.name, ProcessServicesLive.name)
        r.main.model?.frame.change { $0.tab = "" }
        r.notices.clicked(ProcessNoticeTarget.service(path: a, label: "com.example.a").info)
        XCTAssertEqual(r.main.model?.frame.tab.name, ProcessServicesLive.name)
    }

    // MARK: kept, and the page

    func testWhatIsKept() {
        var choice = ProcessNoticeChoice()
        XCTAssertEqual(ProcessNoticeChoice(stored: nil), choice)
        XCTAssertEqual(ProcessNoticeChoice(stored: ["on": ["started", "later", 7], "sound": "yes"] as [String: Any]).on, [.started])
        (choice.on, choice.hasSound) = ([.ended, .added], true)
        choice.services.add(NoticeRule(false, "com.example.*"))
        XCTAssertEqual(ProcessNoticeChoice(stored: choice.stored), choice)
        let known = ProcessNoticeServices.Known(at: Date(timeIntervalSince1970: 5), files: [a: "a"])
        XCTAssertEqual(ProcessNoticeServices.Known(stored: known.stored), known)
        XCTAssertTrue(ProcessNoticeServices.Known(stored: ["files": 7]) == nil)
        XCTAssertTrue(PropertyListSerialization.propertyList(choice.stored, isValidFor: .binary))
        let titles = ["New programs", "Ended programs", "New services", "Removed services", "Sound with a notice"]
        XCTAssertTrue(titles.allSatisfy { ControlSettings.notSettings[$0] != nil })
        XCTAssertFalse(ControlSettings.all().contains { $0.key.hasPrefix("processInspectorNotice") || $0.key == "processInspectorKnownServices" }, "no agent turns them on")
    }

    func testTheTryOut() {
        let rules = NoticeRules(stored: ["-/usr/bin/*", "-git*", "+*"])
        func says(_ typed: String, _ isOfServices: Bool = false) -> String { ProcessNoticeRuleWords.verdict(rules, typed, isOfServices: isOfServices) }
        XCTAssertEqual(says("/usr/bin/git"), "Rule 1 decides, Leave out /usr/bin/*: no notice.")
        XCTAssertEqual(says("/opt/git"), "Rule 2 decides, Leave out git*: no notice.", "a path has a name too")
        XCTAssertEqual(says("tool"), "Rule 3 decides, Include *: a notice comes.")
        XCTAssertEqual(says("/made/up/git.plist", true), "Rule 2 decides, Leave out git*: no notice.")
        XCTAssertEqual(ProcessNoticeRuleWords.verdict(NoticeRules(stored: ["+/a/*"]), "b", isOfServices: false), "No rule fits, so there is no notice. Rules with a / need the whole path.")
        XCTAssertTrue(says(" ").hasPrefix("Type a name"))
    }

    func testADraggedRuleGoesOnlyIntoItsOwnList() {
        XCTAssertEqual(ProcessNoticeRuleList.place(ProcessNoticeRuleList.mark(3, isOfServices: true), isOfServices: true), 3)
        XCTAssertTrue(ProcessNoticeRuleList.place(ProcessNoticeRuleList.mark(3, isOfServices: true), isOfServices: false) == nil)
        XCTAssertTrue(ProcessNoticeRuleList.place("3", isOfServices: true) == nil)
    }

    func testThePageHasRoomForEverything() async {
        _ = ThemeStore.shared
        let r = rig()
        r.answer = false
        await r.on(.started, .ended, .added, .removed)
        r.notices.set(NoticeRules((0..<200).map { NoticeRule($0 % 2 == 0, "com.example.\($0)") }), true)
        for isStill in [true, false] {
            let host = NSHostingView(rootView: ProcessNoticePane(model: r.notices).environment(\._accessibilityReduceMotion, isStill).frame(width: 560))
            host.frame = NSRect(x: 0, y: 0, width: 560, height: 1_400)
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.fittingSize.width, 560, accuracy: 1)
            XCTAssertGreaterThan(host.fittingSize.height, 500)
            XCTAssertLessThan(host.fittingSize.height, 1_400, "200 rules scroll in their own place")
        }
    }

    func testNothingOfANoticeIsWrittenAnywhere() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/ProsperApp/ProcessWindow")
        for file in ["ProcessNotices", "ProcessNoticeServices", "ProcessNoticeCentre", "ProcessNoticeSettings"] {
            let text = try String(contentsOf: folder.appendingPathComponent(file + ".swift"), encoding: .utf8)
            for word in ["NSLog", "Logger(", "os_log", "print("] { XCTAssertFalse(text.contains(word), "\(file): \(word)") }
        }
    }
}
