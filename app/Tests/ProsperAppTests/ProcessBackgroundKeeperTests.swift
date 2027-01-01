import Darwin
import ProsperControl
@testable import ProsperEngineKernel
@testable import StatsCore
import XCTest
@testable import ProsperApp

/// #3168: a Mac of the rows' own. It hands the background state on as macOS does, keeps events until they are read, and lets an
/// entry of an ended process hide a new one with its number until the end was read (the kernel does).
private final class RulesMac: @unchecked Sendable {
    struct One {
        var start: UInt64, parent: pid_t, path: String?, arguments: [String]?
        var owner: UInt32? = geteuid(), isInBackground = false
    }
    private let lock = NSRecursiveLock()
    private var all: [pid_t: One] = [:], watched = Set<pid_t>(), waiting: [ProcessStartEvent] = [], time: UInt64 = 5_000_000_000, starts: UInt64 = 100
    private var log: [String] = [], sentAll: [String] = [], timers: [(at: UInt64, wait: UInt64, queue: DispatchQueue, work: @Sendable () -> Void)] = []
    private var hooks: [String: @Sendable () -> Void] = [:]
    private var source: Source?
    var cannotOpen: Int32?, cannotList = false
    var failing = Set<pid_t>()
    /// Of `responsibility_get_pid_responsible_for_pid`.
    var responsible: [pid_t: pid_t] = [:]

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    /// Counts the call; what a row wants to happen just before it happens once, outside the lock.
    private func asked(_ name: String, _ pid: pid_t? = nil) {
        let key = pid.map { "\(name) \($0)" } ?? name
        let hook = locked { log.append(key); return hooks.removeValue(forKey: key) }
        hook?()
    }

    // MARK: what a row does

    /// Just before the next call of this name (and number).
    func before(_ call: String, _ body: @escaping @Sendable () -> Void) { locked { hooks[call] = body } }
    func count(_ prefix: String = "") -> Int { locked { log.count { $0.hasPrefix(prefix) } } }
    var sent: [String] { locked { sentAll } }
    var waits: [UInt64] { locked { timers.map(\.wait) } }
    func isInBackground(_ pid: pid_t) -> Bool { locked { all[pid]?.isInBackground == true } }
    func byHand(_ pid: pid_t, _ on: Bool) { locked { all[pid]?.isInBackground = on } }
    func id(_ pid: pid_t) -> ProcessIdentity { ProcessIdentity(pid: pid, startSeconds: Int(locked { all[pid]?.start ?? 0 } / 1_000_000), startMicroseconds: 0) }

    /// A program that `parent` started. `isSeen` false: by a process that nobody watches.
    func run(_ pid: pid_t, _ path: String?, _ arguments: [String]? = [], parent: pid_t = 1, owner: UInt32? = geteuid(), isSeen: Bool = true) {
        locked {
            starts += 1
            all[pid] = One(start: starts * 1_000_000, parent: parent, path: path, arguments: arguments, owner: owner, isInBackground: all[parent]?.isInBackground == true)
            if isSeen, watched.contains(parent) { waiting.append(.init(parent, hasForked: true)) }
        }
        source?.kick()
    }
    func exec(_ pid: pid_t, _ path: String) {
        locked {
            all[pid]?.path = path
            if watched.contains(pid) { waiting.append(.init(pid, isReplaced: true)) }
        }
        source?.kick()
    }
    func end(_ pid: pid_t) {
        locked {
            all[pid] = nil
            for child in all.keys where all[child]?.parent == pid { all[child]?.parent = 1 }
            if watched.contains(pid) { waiting.append(.init(pid, hasEnded: true)) }
        }
        source?.kick()
    }
    /// Another one starts each time the numbers are listed.
    func breed(_ pid: pid_t) {
        run(pid, other)
        before("list") { [weak self] in self?.breed(pid + 1) }
    }
    func wait(_ nanoseconds: UInt64) { locked { time += nanoseconds } }
    /// The next planned round comes.
    func pass() {
        guard let next = locked({ timers.isEmpty ? nil : timers.removeFirst() }) else { return XCTFail("nothing is planned") }
        locked { time = max(time, next.at) }
        next.queue.async(execute: next.work)
    }

    // MARK: what it answers

    private final class Source: ProcessStartSource, @unchecked Sendable {
        weak var mac: RulesMac?
        let queue: DispatchQueue, ready: @Sendable () -> Void, close: @Sendable () -> Void
        private var isHeld = false, isCancelled = false
        init(_ mac: RulesMac, _ queue: DispatchQueue, _ ready: @escaping @Sendable () -> Void, _ close: @escaping @Sendable () -> Void) {
            (self.mac, self.queue, self.ready, self.close) = (mac, queue, ready, close)
        }
        func hold() { mac?.locked { isHeld = true } }
        func go() { mac?.locked { isHeld = false }; kick() }
        func cancel() {
            let isFirst = mac?.locked { defer { isCancelled = true }; return !isCancelled } ?? false
            if isFirst { queue.async(execute: close) }
        }
        func kick() {
            queue.async { [self] in
                if mac?.locked({ !isHeld && !isCancelled && mac?.waiting.isEmpty == false }) == true { ready() }
            }
        }
    }

    var calls: ProcessBackgroundCalls {
        let watch = ProcessStartCalls(
            open: { [self] in
                asked("open")
                if let code = cannotOpen { return .failure(POSIXError(POSIXErrorCode(rawValue: code) ?? .EMFILE)) }
                return .success(77)
            },
            listen: { [self] _, queue, ready, close in
                let new = Source(self, queue, ready, close)
                source = new
                return new
            },
            close: { [self] _ in asked("close"); locked { watched = []; waiting = [] } },
            attach: { [self] _, pid, _ in
                asked("attach", pid)
                return locked {
                    guard pid == 1 || all[pid] != nil else { return false }
                    watched.insert(pid)
                    return true
                }
            },
            events: { [self] _ in
                asked("events")
                return locked {
                    for one in waiting where one.hasEnded { watched.remove(one.pid) }
                    defer { waiting = [] }
                    return waiting
                }
            },
            list: { [self] in
                let list = locked { cannotList ? nil : all.filter { $0.value.owner == geteuid() }.keys.sorted() }
                asked("list")               // what happens before the answer is used
                return list
            },
            now: { [self] in locked { time } },
            after: { [self] wait, queue, work in locked { timers.append((time + wait, wait, queue, work)) } })
        return ProcessBackgroundCalls(
            watch: watch,
            start: { [self] pid in asked("start", pid); return locked { all[pid]?.start } },
            owner: { [self] pid in asked("owner", pid); return locked { all[pid]?.owner } },
            path: { [self] pid in asked("path", pid); return locked { all[pid]?.path } },
            arguments: { [self] pid in asked("arguments", pid); return locked { all[pid]?.arguments } },
            table: { [self] in
                asked("table")
                return locked { all.map { ProcessStanding(pid: $0, start: $1.start, parent: $1.parent, user: $1.owner ?? 0) } }
            },
            isInBackground: { [self] pid in asked("state", pid); return locked { all[pid]?.isInBackground } },
            refusal: { [self] pid, path in asked("refusal", pid); return refusal(pid, path) },
            set: { [self] on, pid, start in
                asked("set", pid)
                return KillProcessSupport.setBackground(on, pid: pid, expectedStart: start, responsible: { [self] in responsible[$0] }, parent: parent, name: name,
                                                        owner: { [self] pid in locked { all[pid]?.owner } }, own: 4242,
                                                        start: { [self] pid in locked { all[pid]?.start } },
                                                        set: { [self] _, pid, value in
                    locked {
                        if failing.contains(pid) { return -1 }
                        all[pid]?.isInBackground = value != 0
                        sentAll.append("\(pid) \(value != 0 ? "on" : "off")")
                        return 0
                    }
                })
            })
    }
    private var parent: (pid_t) -> pid_t? { { [self] pid in locked { all[pid]?.parent } } }
    private var name: (pid_t) -> String? { { [self] pid in locked { all[pid].map { $0.path ?? "tool" } } } }
    func refusal(_ pid: pid_t, _ path: String?) -> String? {
        KillProcessSupport.ruleRefusal(pid: pid, path: path, responsible: { self.responsible[$0] }, isOfMacOS: ProcessRowTraits.isOfMacOS,
                                       isOfProsper: ProcessBackgroundCalls.isOfProsper, parent: parent, name: name,
                                       owner: { pid in self.locked { self.all[pid]?.owner } }, own: 4242)
    }
}

@MainActor
private final class Rig {
    let mac = RulesMac(), store: ProcessNoteStore
    var keeper: ProcessBackgroundKeeper?
    init(_ file: URL?) {
        store = ProcessNoteStore(file: file)
        keeper = ProcessBackgroundKeeper { [mac, store] in (store, mac.calls) }
    }
    func rule(_ path: String, _ arguments: [String]? = nil, _ isOn: Bool = true) {
        let why = store.change { all in
            var note = all.note(.init(path: path, arguments: arguments)) ?? ProcessNote(.init(path: path, arguments: arguments))
            note.isAlwaysInBackground = isOn
            all.set(note)
            return nil
        }
        XCTAssertEqual(why, nil)
    }
    func comment(_ path: String, _ arguments: [String]? = nil) {
        store.change { all in
            var note = all.note(.init(path: path, arguments: arguments)) ?? ProcessNote(.init(path: path, arguments: arguments))
            note.comment += "x"
            all.set(note)
            return nil
        }
    }
    /// All that is on the queue, and what that puts there.
    func settle(_ queue: DispatchQueue? = nil) { for _ in 0..<20 { (queue ?? keeper?.queue)?.sync {} } }
    /// On at launch, and through the first round and the one after it.
    func launch() {
        keeper?.extLive = true
        next(2)
    }
    func next(_ rounds: Int = 1) {
        for _ in 0..<rounds {
            settle()
            mac.pass()
            settle()
        }
    }
    func hand(_ pid: pid_t, _ on: Bool) {
        let why = keeper?.byHand(mac.id(pid), on) { mac.byHand(pid, on); return nil }
        XCTAssertEqual(why, nil)
    }
}

private let tool = "/opt/tool", other = "/opt/other"

@MainActor
final class ProcessBackgroundKeeperTests: XCTestCase {
    private func rig(_ rules: String...) -> Rig {
        let r = Rig(tempDir().appendingPathComponent("notes.json"))
        rules.forEach { r.rule($0) }
        addTeardownBlock { @MainActor in r.keeper?.extLive = false }
        return r
    }
    /// `body` runs while the round stands still just before `call`.
    private func during(_ call: String, _ r: Rig, start: () -> Void, _ body: () -> Void) {
        let reached = DispatchSemaphore(value: 0), goOn = DispatchSemaphore(value: 0), queue = r.keeper?.queue
        r.mac.before(call) { reached.signal(); _ = goOn.wait(timeout: .now() + 10) }
        start()
        XCTAssertEqual(reached.wait(timeout: .now() + 10), .success, "the round came to \(call)")
        body()
        goOn.signal()
        r.settle(queue ?? r.keeper?.queue)
    }

    // 1
    func testWithoutARuleNothingIsAskedOfMacOS() {
        let r = rig()
        r.mac.run(10, tool)
        r.comment(tool)
        r.keeper?.extLive = true
        r.comment(tool)
        r.comment(other, ["a"])
        XCTAssertEqual(r.mac.count(), 0)
        XCTAssertTrue(r.keeper?.queue == nil && r.keeper?.watch == nil && r.mac.waits.isEmpty)

        r.rule(tool)
        r.settle()
        XCTAssertEqual(r.mac.sent, ["10 on"], "a click is answered at once")
        r.rule(tool, nil, false)
        r.settle()
        XCTAssertEqual(r.mac.count("close"), 1)
        XCTAssertTrue(r.keeper?.watch == nil)
        let count = r.mac.count()
        r.mac.run(11, tool)
        r.next()                                        // the round that was planned finds itself stopped
        r.comment(tool)
        XCTAssertEqual(r.mac.count(), count, "the last rule went, and with it every call")

        let off = rig(tool)
        off.mac.run(10, tool)
        XCTAssertEqual(off.mac.count(), 0, "off: also with a rule")
        off.launch()
        off.keeper?.extLive = false
        off.settle()
        XCTAssertEqual(off.mac.count("close"), 1)
        let before = off.mac.count()
        off.mac.run(11, tool)
        off.rule(other)
        off.settle()
        XCTAssertEqual(off.mac.count(), before)
        XCTAssertEqual(off.mac.sent, ["10 on"], "nothing is taken back: as when Prosper quits")
        off.launch()
        XCTAssertEqual(off.mac.sent, ["10 on", "11 on"], "on again")
    }

    // 2
    func testNothingIsSetAfterStop() {
        let r = rig(tool)
        r.mac.run(10, tool)
        r.mac.run(11, tool)
        r.keeper?.extLive = true
        during("path 10", r, start: { r.mac.pass() }) { r.keeper?.extLive = false }
        XCTAssertEqual(r.mac.sent, [])
        XCTAssertEqual(r.mac.count("start 11"), 0, "the round ends at the next process")
        XCTAssertEqual(r.mac.count("close"), 1)

        // Stopped while it attaches: nothing is even looked at.
        let early = rig(tool)
        early.mac.run(10, tool)
        early.mac.run(11, tool)
        early.keeper?.extLive = true
        during("attach 10", early, start: { early.mac.pass() }) { early.keeper?.extLive = false }
        XCTAssertEqual(early.mac.count("attach 11") + early.mac.count("start"), 0)
    }

    // 3
    func testAProgramThatEndsOnTheWay() {
        for call in ["attach 10", "start 10", "path 10", "state 10", "set 10"] {
            let r = rig(tool)
            r.mac.run(10, tool)
            r.mac.run(11, tool)
            r.mac.before(call) { [mac = r.mac] in mac.end(10) }
            r.launch()
            XCTAssertEqual(r.mac.sent, ["11 on"], call)
            XCTAssertTrue(r.keeper?.trouble == nil, call)
        }
    }

    // 4
    func testASetThatFailsStopsNoOtherAndIsNotTriedAgain() {
        let r = rig(tool)
        for pid in 10...12 as ClosedRange<pid_t> { r.mac.run(pid, tool) }
        r.mac.failing = [11]
        r.launch()
        XCTAssertEqual(r.mac.sent, ["10 on", "12 on"])
        r.mac.run(20, other)
        r.settle()
        r.next(2)
        XCTAssertEqual(r.mac.count("set 11"), 1)
        XCTAssertTrue(r.keeper?.trouble == nil)
    }

    // 5
    func testTheKeeperIsLetGoWhileARoundRuns() throws {
        let r = rig(tool)
        r.mac.run(10, tool)
        r.keeper?.extLive = true
        let queue = try XCTUnwrap(r.keeper?.queue)
        weak var gone = r.keeper
        during("path 10", r, start: { r.mac.pass() }) { r.keeper = nil }
        r.settle(queue)
        XCTAssertTrue(gone == nil)
        XCTAssertEqual(r.mac.sent, [])
        XCTAssertEqual(r.mac.count("close"), 1)
    }

    // 6
    func testAProcessOfAnotherUserIsNeverSet() {
        let r = rig(tool)
        r.mac.run(10, tool, owner: 0)
        r.mac.run(11, tool, owner: geteuid() + 1)
        r.mac.run(12, tool)
        r.mac.before("owner 12") { [mac = r.mac] in mac.run(12, tool, owner: nil) }
        r.launch()
        r.rule(other)
        r.settle()
        XCTAssertEqual(r.mac.sent, [])
        XCTAssertEqual(r.mac.count("path 10") + r.mac.count("path 11"), 0, "their files are not even asked for")
    }

    // 7
    func testANumberThatIsUsedAgain() {
        let r = rig(tool)
        r.mac.run(10, tool)
        r.mac.before("state 10") { [mac = r.mac] in mac.run(10, other, isSeen: false) }
        r.keeper?.extLive = true
        r.next()
        XCTAssertEqual(r.mac.sent, [], "another process has the number: its start time is another one")
        XCTAssertFalse(r.mac.isInBackground(10))
    }
    func testANewProcessWithTheNumberOfOneThatEndedIsFound() {
        let r = rig(tool)
        r.mac.run(9, other)
        r.mac.run(10, other)
        r.launch()
        r.mac.wait(ProcessStartWatch.span)
        // It ends while the numbers are listed, and its number is given away at once.
        r.mac.before("list") { [mac = r.mac] in
            mac.end(10)
            mac.run(10, tool, isSeen: false)
        }
        r.mac.run(30, other, parent: 9)
        r.settle()
        XCTAssertEqual(r.mac.sent, ["10 on"], "in the same round")
    }

    // 8
    func testADamagedFileHasNoRules() throws {
        for text in ["{", #"{"notes": [{"path": "/opt/tool", "background": "yes"}]}"#] {
            let file = tempDir().appendingPathComponent("notes.json")
            try Data(text.utf8).write(to: file)
            let r = Rig(file)
            r.mac.run(10, tool)
            r.keeper?.extLive = true
            XCTAssertTrue(r.store.problem?.contains("is damaged") == true)
            XCTAssertEqual(r.mac.count(), 0)
            r.keeper?.extLive = false
        }
    }

    // 9
    func testAnotherProgramInTheSameProcess() {
        let r = rig(tool)
        r.mac.run(9, other)
        r.launch()
        r.mac.run(10, other, parent: 9)
        r.settle()
        r.next()
        XCTAssertEqual(r.mac.sent, [])
        r.mac.exec(10, tool)
        r.settle()
        r.next()
        XCTAssertEqual(r.mac.sent, ["10 on"], "right only after exec")
        r.mac.run(11, tool, parent: 9)
        r.mac.before("path 11") { [mac = r.mac] in mac.exec(11, other) }
        r.next()
        r.next()
        XCTAssertEqual(r.mac.sent, ["10 on"], "it is another program by now")
        // It replaces itself between being listed and being watched: no event tells of it.
        r.mac.run(12, other, parent: 9)
        r.mac.before("attach 12") { [mac = r.mac] in mac.exec(12, tool) }
        r.next()
        XCTAssertEqual(r.mac.sent, ["10 on", "12 on"], "its path is read after it is watched")
    }

    // 10
    func testAChildOfOneThatIsNotWatchedYet() {
        let r = rig(tool)
        r.mac.run(9, other)
        r.launch()
        r.mac.wait(ProcessStartWatch.span)
        r.mac.before("attach 10") { [mac = r.mac] in mac.run(11, tool, parent: 10) }
        r.mac.run(10, other, parent: 9)
        r.settle()
        XCTAssertEqual(r.mac.sent, ["11 on"], "in the same round")
        for pid in 20..<29 as Range<pid_t> { r.mac.run(pid, tool, parent: 9) }
        r.settle()
        r.next()
        XCTAssertEqual(r.mac.sent.count, 10, "nine forks, one round")
    }

    // 11
    func testAtMostOneRoundASecond() {
        let r = rig(tool)
        r.mac.run(9, other)
        r.launch()
        XCTAssertEqual(r.mac.waits, [], "the round after the first found nothing new: quiet")
        r.mac.wait(ProcessStartWatch.span)
        r.mac.run(10, tool, parent: 9)
        r.settle()
        XCTAssertEqual(r.mac.sent, ["10 on"], "the first at once")
        XCTAssertEqual(r.mac.waits, [ProcessStartWatch.span])
        let events = r.mac.count("events")
        for pid in 20..<40 as Range<pid_t> { r.mac.run(pid, tool, parent: 9); r.settle() }
        XCTAssertEqual(r.mac.count("events"), events, "twenty more in that second wait")
        XCTAssertEqual(r.mac.waits.count, 1)
        r.next()
        XCTAssertEqual(r.mac.sent.count, 21)
        // Started by a process nobody watches, just after the round.
        r.mac.run(50, tool, isSeen: false)
        r.next()
        XCTAssertEqual(r.mac.sent.last, "50 on", "one more round after something new")
        r.next()
        XCTAssertEqual(r.mac.waits, [])

        // An event that is no fork, half a second after a round: the other half is waited for, and nothing is listed.
        let lists = r.mac.count("list")
        r.mac.wait(ProcessStartWatch.span / 2)
        r.mac.end(50)
        r.settle()
        XCTAssertEqual(r.mac.waits, [ProcessStartWatch.span / 2])
        r.next()
        XCTAssertEqual(r.mac.count("list"), lists)
        XCTAssertEqual(r.mac.waits, [])
    }
    func testOneRoundEndsAndAListThatFailsIsAskedForOnceMore() {
        let r = rig(tool)
        r.mac.run(10, tool)
        r.mac.breed(1_000)
        r.keeper?.extLive = true
        r.next()
        XCTAssertEqual(r.mac.count("list"), ProcessStartWatch.mostLists)
        r.mac.before("list") {}
        r.next(2)
        XCTAssertEqual(r.mac.waits, [])

        let blind = rig(tool)
        blind.mac.run(10, tool)
        blind.mac.cannotList = true
        blind.keeper?.extLive = true
        blind.next(2)
        XCTAssertEqual(blind.mac.waits, [], "not for ever")
        blind.mac.cannotList = false
        blind.mac.wait(ProcessStartWatch.span)
        blind.mac.run(11, tool)
        blind.settle()
        XCTAssertEqual(blind.mac.sent, ["10 on", "11 on"], "the next start brings it back")
    }

    // 12
    func testARuleForTheseArgumentsOnly() {
        let r = rig()
        r.rule(tool, ["tool", "-a"])
        r.rule(other)
        r.comment(other, ["other", "-b"])
        r.mac.run(10, tool, ["tool", "-a"])
        r.mac.run(11, tool, ["tool", "-A"])
        r.mac.run(12, tool, nil)                        // refused, or cut
        r.mac.run(13, other, ["other", "-b"])
        r.mac.run(14, "/opt/third", ["tool", "-a"])
        r.launch()
        XCTAssertEqual(r.mac.sent, ["10 on", "13 on"], "a comment on the exact entry does not switch the general rule off")
        XCTAssertEqual(r.mac.count("arguments"), 3)
        for pid in [13, 14] { XCTAssertEqual(r.mac.count("arguments \(pid)"), 0, "\(pid)") }
        XCTAssertEqual(r.mac.count("arguments 10"), 1)
    }
    func testWhichEntryARowHasItsRuleFrom() {
        let r = rig()
        r.rule(tool)
        r.rule(tool, ["tool", "-a"])
        r.rule(other, ["other"])
        let notes = r.store.notes
        XCTAssertEqual([notes.backgroundRule(tool, ["tool", "-a"]), notes.backgroundRule(tool, ["tool"]), notes.backgroundRule(tool, nil)], [.exact, .general, .general])
        XCTAssertEqual([notes.backgroundRule(other, ["other"]), notes.backgroundRule(other, nil), notes.backgroundRule("/opt/third", nil)], [.exact, .none, .none])
        let row = fakeProcess(10, path: other)
        var look = ProcessNoteLook()
        look.notes = notes
        XCTAssertEqual(look.backgroundRule(of: row), .none, "its arguments are not known yet")
        look.programs[row.id] = .init(path: other, isLate: false, arguments: ["other"])
        XCTAssertEqual(look.backgroundRule(of: row), .exact)
        XCTAssertEqual(look.backgroundRule(of: fakeProcess(10)), .none)
    }

    // 13
    func testWhatThePersonDoesByHandGoesBeforeTheRule() {
        let r = rig(tool)
        r.mac.run(9, other)
        r.mac.run(10, tool)
        r.mac.run(11, tool)
        r.launch()
        r.hand(10, false)
        r.rule("/opt/third")                            // the other rules change
        r.settle()
        r.mac.exec(10, tool)                            // and it is looked at again
        r.settle()
        r.next()
        XCTAssertFalse(r.mac.isInBackground(10), "off stays off")
        r.mac.run(12, tool, parent: 1)
        r.settle()
        r.next()
        XCTAssertTrue(r.mac.isInBackground(12), "a new one follows the rule")

        r.hand(11, true)
        r.rule(tool, nil, false)
        r.settle()
        XCTAssertTrue(r.mac.isInBackground(11), "on stays on when the rule goes")
        XCTAssertFalse(r.mac.isInBackground(12))
        r.rule(tool)
        r.settle()
        XCTAssertTrue(r.mac.isInBackground(10), "a new rule is the newer wish")
        r.keeper?.extLive = false
        r.hand(10, false)
        r.launch()
        XCTAssertFalse(r.mac.isInBackground(10), "remembered while the extension was off")
    }
    func testAHandThatFailedIsNotRemembered() {
        let r = rig(tool)
        r.mac.run(10, tool)
        r.keeper?.extLive = true
        XCTAssertTrue(r.keeper?.byHand(r.mac.id(10), false) { "it has ended" } == "it has ended")
        r.next()
        XCTAssertEqual(r.mac.sent, ["10 on"])
        for n in 0..<pid_t(ProcessBackgroundWork.mostHands) { _ = r.keeper?.byHand(ProcessIdentity(pid: 5_000 + n, startSeconds: 0, startMicroseconds: 1), true) { nil } }
        r.hand(10, false)
        let asked = r.mac.count("start 5")
        XCTAssertEqual(asked, ProcessBackgroundWork.mostHands, "only when there are many, those that ended are forgotten")
        r.hand(10, false)
        XCTAssertEqual(r.mac.count("start 5"), asked)
    }
    func testTheMenusBackgroundTellsTheKeeper() {
        let r = rig(tool), usual = ProcessActions.changeByHand
        defer { ProcessActions.changeByHand = usual }
        r.mac.run(10, tool)
        r.launch()
        ProcessActions.changeByHand = { [weak keeper = r.keeper] id, on, set in
            guard let keeper else { return "no keeper" }
            return keeper.byHand(id, on, set)
        }
        var signals = ProcessSignals()
        signals.refusal = { _ in nil }
        signals.suspendRefusal = { _ in nil }
        signals.isInBackground = { [mac = r.mac] in mac.isInBackground($0) }
        signals.setBackground = { [mac = r.mac] on, pid, _ in mac.byHand(pid, on); return nil }
        let actions = ProcessActions(signals: signals, pause: { _ in })
        let id = r.mac.id(10)
        actions.take([fakeProcess(10, start: id.startSeconds, name: "tool")], [])
        actions.toggleBackground([id])
        actions.stop()
        XCTAssertFalse(r.mac.isInBackground(10))
        r.mac.exec(10, tool)
        r.settle()
        r.next()
        XCTAssertFalse(r.mac.isInBackground(10), "the rule does not put it back")
    }

    // 14
    func testATakenBackRuleTakesWhatItsProgramsStartedWithIt() {
        let r = rig(tool, other)
        r.mac.run(8, "/opt/shell")
        r.mac.run(10, tool, parent: 8)
        r.launch()
        r.mac.wait(ProcessStartWatch.span)
        r.mac.run(11, "/opt/child", parent: 10)
        r.mac.run(12, "/opt/child", parent: 11)
        r.mac.run(13, other, parent: 10)                // another rule's
        r.mac.run(14, "/opt/child", parent: 13)
        r.mac.run(15, "/opt/child", parent: 10)         // the person's
        r.mac.run(16, "/opt/child", parent: 15)
        r.mac.run(17, "/opt/child", parent: 8)
        r.mac.run(20, other)
        r.mac.run(21, tool, parent: 20)                 // below another rule's
        r.settle()
        r.next()
        r.mac.byHand(17, true)                          // by another tool of the person
        r.hand(15, true)
        r.rule(tool, nil, false)
        r.settle()
        XCTAssertEqual(r.mac.sent.filter { $0.hasSuffix("off") }.sorted(), ["10 off", "11 off", "12 off"])
        for pid in [13, 14, 15, 16, 17, 20, 21] as [pid_t] { XCTAssertTrue(r.mac.isInBackground(pid), "\(pid)") }
        XCTAssertEqual(r.mac.count("table"), 1, "the full table once")
    }
    func testARuleTakenBackWhileARoundRuns() {
        let r = rig(tool, other)
        r.mac.run(10, tool)
        r.mac.run(11, other)
        r.keeper?.extLive = true
        during("refusal 10", r, start: { r.mac.pass() }) { r.rule(tool, nil, false) }
        XCTAssertEqual(r.mac.sent, ["11 on"])
        // Changed while one is looked at that still has a rule: it is not lost.
        let still = rig(tool, other)
        still.mac.run(10, tool)
        still.keeper?.extLive = true
        during("refusal 10", still, start: { still.mac.pass() }) { still.rule(other, nil, false) }
        XCTAssertEqual(still.mac.sent, ["10 on"])
        // Taken back and set again at once: it ends as the last click says.
        still.rule(tool, nil, false)
        still.rule(tool)
        still.settle()
        XCTAssertTrue(still.mac.isInBackground(10))
        // Stopped while it takes back: as when Prosper quits.
        during("refusal 10", still, start: { still.rule(tool, nil, false) }) { still.keeper?.extLive = false }
        XCTAssertTrue(still.mac.isInBackground(10))
    }

    // 15
    func testEachRefusalAtTheRuleAndAtTheProcess() {
        let part = "/Applications/Prosper.app/Contents/Helpers/part"
        let r = rig(tool, "/bin/zsh", part, "/opt/dch", "/opt/Dock", "/opt/loginwindow")
        r.mac.run(4242, "/opt/host", parent: 4241)
        r.mac.run(4241, tool)
        r.mac.run(10, tool, owner: 0)
        r.mac.run(11, tool, owner: geteuid() + 1)
        r.mac.run(12, tool, parent: 4242)
        r.mac.run(13, tool)
        r.mac.responsible = [13: 4242]
        r.mac.run(14, "/opt/loginwindow")
        r.mac.run(15, "/opt/Dock")
        r.mac.run(16, "/bin/zsh")
        r.mac.run(17, part)
        r.mac.run(18, "/opt/dch")                       // outlived a Prosper: neither its child nor its responsibility
        r.mac.run(19, "/opt/shell", parent: 18)
        r.mac.run(20, tool, parent: 19)
        r.mac.run(21, nil)
        r.mac.run(22, tool)
        r.launch()
        XCTAssertEqual(r.mac.sent, ["22 on"])
        let sentences: [(pid_t, String?)] = [
            (10, "belongs to root"), (11, "belongs to another user"), (4242, "that's Prosper"), (4241, "Prosper was started by it"),
            (12, "Prosper runs it"), (13, "Prosper runs it"), (14, "protected: loginwindow"), (15, "this Mac needs it at full speed"),
            (16, "it is part of macOS"), (17, "it is a part of Prosper"), (18, "Prosper's sessions run in it"),
            (20, "it runs in one of Prosper's sessions"), (21, "macOS does not tell the program's file"), (99, "it has ended"), (22, nil),
        ]
        for (pid, sentence) in sentences {
            XCTAssertEqual(r.keeper?.refusal(fakeProcess(pid, path: r.mac.calls.path(pid))), sentence, "\(pid)")
        }
        XCTAssertTrue(ProcessBackgroundCalls.isOfProsper(Bundle.main.bundlePath + "/x"))
        XCTAssertFalse(ProcessBackgroundCalls.isOfProsper("/opt/Prosper.application/x"))
        // A refused one was never set by the rule, so it is not taken out either.
        r.mac.byHand(20, true)
        r.rule(tool, nil, false)
        r.settle()
        XCTAssertEqual(r.mac.sent, ["22 on", "22 off"])
    }

    // 16
    func testTheFileAndTheWayBack() throws {
        let file = tempDir().appendingPathComponent("notes.json")
        try Data(#"{"version": 1, "notes": [{"path": "/opt/tool", "comment": "old", "icon": 5}, {"path": "/opt/off", "background": false}]}"#.utf8).write(to: file)
        let r = Rig(file)
        XCTAssertEqual(r.store.notes.all.map(\.isAlwaysInBackground), [false], "one that only says no says nothing")
        r.mac.run(10, tool)
        r.keeper?.extLive = true
        let before = r.store.notes
        r.rule(tool)
        r.settle()
        let list = try XCTUnwrap((JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])?["notes"] as? [[String: Any]])
        XCTAssertEqual(list.first?["background"] as? Bool, true)
        XCTAssertEqual(list.first?["icon"] as? Int, 5, "what a newer version wrote stays")
        XCTAssertEqual(ProcessNoteStore(file: file).notes, r.store.notes)
        let ruled = r.store.notes
        r.store.change { $0 = before; return nil }
        r.settle()
        r.store.change { $0 = ruled; return nil }
        r.settle()
        XCTAssertEqual(r.mac.sent, ["10 on", "10 off", "10 on"], "the store's way back and forth moves the processes")
        var alone = ProcessNote(.init(path: other))
        alone.isAlwaysInBackground = true
        XCTAssertFalse(alone.isEmpty)
        r.keeper?.extLive = false
    }

    // 17
    func testNoAgentAndNoExtensionReachesIt() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources").standardizedFileURL
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)).compactMap { $0 as? URL }
            .filter { ["swift", "lua", "toml"].contains($0.pathExtension) }
        XCTAssertGreaterThan(files.count, 100)
        var texts: [String: String] = [:]
        for file in files { texts[file.lastPathComponent, default: ""] += try String(contentsOf: file, encoding: .utf8) }
        func users(_ word: String) -> Set<String> { Set(texts.filter { $0.value.contains(word) }.keys) }
        XCTAssertEqual(users("ProcessBackgroundKeeper("), ["ProcessInspectorWindow.swift"])
        XCTAssertEqual(users("isAlwaysInBackground"), ["ProcessNotes.swift", "ProcessBackgroundKeeper.swift", "ProcessNoteEditor.swift", "ProcessNoteList.swift", "ProcessNoteMenu.swift", "ProcessNotePanel.swift"])
        // The two for agents take only its refusals (#3632, #3647).
        XCTAssertEqual(users("ruleRefusal"), ["KillProcessSupport.swift", "ProcessBackgroundKeeper.swift", "ControlProcessActs.swift", "ControlJobActs.swift"])
        XCTAssertEqual(users("ProcessStartWatch("), ["ProcessBackgroundKeeper.swift", "ProcessLabReader.swift", "ProcessLogBook.swift"])
        let described = String(describing: ControlRegistry.standard().describe).lowercased()
        XCTAssertGreaterThan(described.count, 1_000)
        for word in ["always in background", "alwaysinbackground", "process-notes", "process log", "processlog"] { XCTAssertFalse(described.contains(word), word) }
        XCTAssertFalse(nativeSettingsIndex.contains { String(describing: $0).lowercased().contains("always in background") })
        // No path, name or argument in a log.
        for name in ["ProcessBackgroundKeeper.swift", "ProcessStartWatch.swift", "ProcessNoteEditor.swift", "ProcessNoteList.swift", "ProcessNoteMenu.swift", "ProcessNotePanel.swift"] {
            let text = try XCTUnwrap(texts[name])
            for word in ["print(", "NSLog", "os_log", "Logger", "Log.", ".log("] { XCTAssertFalse(text.contains(word), "\(name): \(word)") }
        }
    }

    func testTheWindowsOwnerTurnsItOnAndOff() throws {
        let owner = ProcessInspectorWindow()
        owner.extLive = true
        XCTAssertTrue(owner.background.extLive)
        XCTAssertTrue(owner.background.queue == nil && owner.background.watch == nil, "a row's own never goes live")
        owner.extLive = false
        XCTAssertFalse(owner.background.extLive)
        XCTAssertEqual(owner.background.refusal(fakeProcess(10)), "the Process Inspector is off")
        let text = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/ProsperApp/ProcessWindow/ProcessInspectorWindow.swift").standardizedFileURL, encoding: .utf8)
        XCTAssertTrue(text.contains("shared.background.goLive()"))
    }

    func testItSaysWhyNewProgramsAreNotNoticed() {
        let r = rig(tool)
        r.mac.cannotOpen = EMFILE
        r.mac.run(10, tool)
        r.keeper?.extLive = true
        XCTAssertEqual(r.keeper?.trouble, "New programs cannot be noticed now, so Always in Background does not work: Too many open files.")
        XCTAssertEqual(r.mac.waits, [])
        r.mac.cannotOpen = nil
        r.comment(other)
        XCTAssertEqual(r.mac.count("open"), 1, "a comment is no rule")
        r.rule(other)
        r.settle()
        XCTAssertTrue(r.keeper?.trouble == nil && r.keeper?.watch != nil, "tried again when a rule changes")
        XCTAssertEqual(r.mac.sent, ["10 on"])
        r.keeper?.extLive = false
        r.mac.cannotOpen = EMFILE
        r.keeper?.extLive = true
        XCTAssertTrue(r.keeper?.trouble != nil)
        r.keeper?.extLive = false
        XCTAssertTrue(r.keeper?.trouble == nil)
    }

    // MARK: from the window and from the page General (#3183)

    func testRemoveAndUndoInTheWindowTakeTheProcessesAlong() throws {
        let r = rig(tool), model = ProcessNoteList(store: r.store)
        defer { model.stop() }
        r.mac.run(10, tool)
        r.launch()
        model.remove(model.list.visible)
        r.settle()
        XCTAssertEqual(r.mac.sent, ["10 on", "10 off"])
        XCTAssertTrue(model.undo())
        r.settle()
        XCTAssertEqual(r.mac.sent, ["10 on", "10 off", "10 on"])
        model.toggleBackground(model.list.visible)
        r.settle()
        XCTAssertFalse(r.mac.isInBackground(10))
    }
    func testOnlyWithTheseArgumentsLeavesTheOneWithThemInTheBackground() async {
        let r = rig(tool), editor = ProcessNoteEditor(store: r.store, path: tool, quitting: NotificationCenter()) { .given(ProcessArguments(["tool", "-a"])) }
        defer { editor.stop() }
        r.mac.run(10, tool, ["tool", "-a"])
        r.mac.run(11, tool, ["tool", "-b"])
        r.launch()
        XCTAssertEqual(r.mac.sent, ["10 on", "11 on"], "control")
        editor.tick(true)
        await eventually("read") { editor.isOnly }
        XCTAssertTrue(editor.save())
        r.settle()
        XCTAssertEqual(r.mac.sent, ["10 on", "11 on", "11 off"], "the one with them is not touched")
        editor.tick(false)
        XCTAssertTrue(editor.save())
        r.settle()
        XCTAssertTrue(r.mac.isInBackground(10) && r.mac.isInBackground(11))
        XCTAssertFalse(r.mac.sent.contains("10 off"))
    }

    // MARK: real

    /// The real kqueue, and ten starts of a program built here. Only children of this program are listed, watched, read and set;
    /// in the place of launchd it watches this program for forks.
    func testTenStartsOfARealProgram() async throws {
        let folder = tempDir(), source = folder.appendingPathComponent("nap.c")
        try Data("#include <unistd.h>\nint main(void) { sleep(30); return 0; }\n".utf8).write(to: source)
        let built = folder.appendingPathComponent("nap"), copy = folder.appendingPathComponent("nap copy")
        let cc = Process()
        cc.executableURL = URL(fileURLWithPath: "/usr/bin/cc")
        cc.arguments = ["-o", built.path, source.path]
        try cc.run()
        while cc.isRunning { try await Task.sleep(for: .milliseconds(5)) }
        guard cc.terminationStatus == 0 else { throw XCTSkip("no C compiler here") }
        try FileManager.default.copyItem(at: built, to: copy)
        var room = [CChar](repeating: 0, count: Int(PATH_MAX))
        let path = try XCTUnwrap(realpath(copy.path, &room).map { String(cString: $0) })

        let closed = Counter(), live = ProcessBackgroundCalls.live
        var calls = live
        calls.watch.list = { ProcessStartCalls.liveList(PROC_PPID_ONLY, UInt32(getpid())) ?? [] }
        calls.watch.attach = { queue, pid, onlyForks in ProcessStartCalls.live.attach(queue, pid == 1 ? getpid() : pid, onlyForks) }
        calls.watch.close = { ProcessStartCalls.live.close($0); closed.add() }
        calls.table = { [] }
        calls.refusal = { _, found in found == path ? nil : "not ours" }
        calls.set = { on, pid, start in
            KillProcessSupport.setBackground(on, pid: pid, expectedStart: start, responsible: { _ in nil }, parent: { _ in nil })
        }
        let store = ProcessNoteStore(file: nil), keeper = ProcessBackgroundKeeper { (store, calls) }
        keeper.extLive = true
        store.change { all in
            var note = ProcessNote(.init(path: path))
            note.isAlwaysInBackground = true
            all.set(note)
            return nil
        }
        var children: [Process] = []
        func endAll() async throws {
            for child in children where child.isRunning { child.terminate() }
            for child in children { while child.isRunning { try await Task.sleep(for: .milliseconds(5)) } }
        }
        do {
            for file in Array(repeating: copy, count: 10) + [built] {
                let child = Process()
                child.executableURL = file
                try child.run()
                children.append(child)
                try await Task.sleep(for: .milliseconds(50))
            }
            await eventually("all ten are in the background") {
                children.prefix(10).allSatisfy { KillProcessSupport.isInBackground($0.processIdentifier) == true }
            }
            XCTAssertEqual(children.last.flatMap { KillProcessSupport.isInBackground($0.processIdentifier) }, false, "another file")
        } catch {
            keeper.extLive = false
            try await endAll()
            throw error
        }
        keeper.extLive = false
        try await endAll()
        await eventually("the kqueue is closed") { closed.value == 1 }
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}
