import AppKit
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3430: a made-up Mac for the log: its kernel queue, its programs and its clock. Rounds come when the row lets them.
final class LogMac: @unchecked Sendable {
    struct One { var start: Int, parent: Int32, path: String?, name: String }
    private let lock = NSRecursiveLock()
    private var all: [Int32: One] = [:], watched = Set<Int32>(), waiting: [ProcessStartEvent] = [], hidden = Set<Int32>(), _now = 1_000.0, uptime: UInt64 = 5_000_000_000
    private var timers: [(queue: DispatchQueue, work: @Sendable () -> Void)] = [], source: Source?, _opened = 0, _closed = 0
    var cannotOpen: Int32?

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    var opened: Int { locked { _opened } }
    var closed: Int { locked { _closed } }
    var planned: Int { locked { timers.count } }
    var now: Double { get { locked { _now } } set { locked { _now = newValue } } }
    static func id(_ pid: Int32, _ start: Int) -> ProcessIdentity { ProcessIdentity(pid: pid, startSeconds: start, startMicroseconds: 0) }

    /// `isRead` false: it is gone before anybody can ask who it is, but the kernel still told of it.
    func run(_ pids: some Sequence<Int32>, _ path: String?, parent: Int32 = 1, start: Int, isRead: Bool = true) {
        locked {
            for pid in pids {
                all[pid] = One(start: start, parent: parent, path: path, name: path.map { ($0 as NSString).lastPathComponent } ?? "p\(pid)")
                if !isRead { hidden.insert(pid) }
            }
            if watched.contains(parent) { waiting.append(.init(parent, hasForked: true)) }
        }
        source?.kick()
    }
    func run(_ pid: Int32, _ path: String?, parent: Int32 = 1, start: Int, isRead: Bool = true) { run([pid], path, parent: parent, start: start, isRead: isRead) }
    func exec(_ pid: Int32, _ path: String, isRead: Bool = true) {
        locked {
            all[pid]?.path = path
            all[pid]?.name = (path as NSString).lastPathComponent
            if !isRead { hidden.insert(pid) }
            if watched.contains(pid) { waiting.append(.init(pid, isReplaced: true)) }
        }
        source?.kick()
    }
    func end(_ pid: Int32, _ status: Int32? = 0) {
        locked {
            all[pid] = nil
            hidden.remove(pid)
            if watched.contains(pid) { waiting.append(.init(pid, hasEnded: true, status: status)) }
        }
        source?.kick()
    }
    /// Another second goes by: the planned round comes. Is none planned, the next event is heard at once.
    func pass() {
        let due = locked { uptime += 2_000_000_000; defer { timers = [] }; return timers }
        for one in due { one.queue.async(execute: one.work) }
    }

    private final class Source: ProcessStartSource, @unchecked Sendable {
        weak var mac: LogMac?
        let queue: DispatchQueue, ready: @Sendable () -> Void, close: @Sendable () -> Void
        private var isHeld = false, isCancelled = false
        init(_ mac: LogMac, _ queue: DispatchQueue, _ ready: @escaping @Sendable () -> Void, _ close: @escaping @Sendable () -> Void) {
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

    var tools: ProcessLogBook.Tools {
        let watch = ProcessStartCalls(
            open: { [self] in
                if let code = cannotOpen { return .failure(POSIXError(POSIXErrorCode(rawValue: code) ?? .EMFILE)) }
                locked { _opened += 1 }
                return .success(77)
            },
            listen: { [self] _, queue, ready, close in
                let new = Source(self, queue, ready, close)
                source = new
                return new
            },
            close: { [self] _ in locked { _closed += 1; watched = []; waiting = [] } },
            attach: { [self] _, pid, _ in locked { guard pid == 1 || all[pid] != nil else { return false }; watched.insert(pid); return true } },
            events: { [self] _ in
                locked {
                    for one in waiting where one.hasEnded { watched.remove(one.pid) }
                    defer { waiting = [] }
                    return waiting
                }
            },
            list: { [self] in locked { all.keys.sorted() } },
            now: { [self] in locked { uptime } },
            after: { [self] _, queue, work in locked { timers.append((queue, work)) } })
        return .init(watch: watch, facts: { [self] pid in
            locked { hidden.contains(pid) ? nil : all[pid].map { ProcessLogFacts(id: Self.id(pid, $0.start), parent: $0.parent, name: $0.name, path: $0.path) } }
        }, now: { [self] in Date(timeIntervalSince1970: now) }, user: 501, userName: "example")
    }
}

/// #3430: the log itself: what comes in, what falls out, and when it is on. No real program is watched here but one own child.
@MainActor
final class ProcessLogTests: XCTestCase {
    /// A log that is on, with what it told.
    @MainActor private final class Rig {
        let mac = LogMac(), book: ProcessLogBook
        var changes = 0
        init() {
            let mac = mac
            book = ProcessLogBook { mac.tools }
            book.onChange = { [unowned self] in changes += 1 }
        }
        var entries: [ProcessLogEntry] { book.ring.entries }
        var kinds: [ProcessLogEntry.Kind] { entries.map(\.kind) }
        var names: [String] { entries.map { $0.name ?? "?" } }
        func on() async {
            book.extLive = true
            book.isMainOpen = true
            await rest()
        }
        /// Until the work beside the main thread is done and its words are here.
        func rest() async {
            for _ in 0..<4 {
                if let queue = book.queue { await withCheckedContinuation { next in queue.async { next.resume() } } }
                await withCheckedContinuation { next in DispatchQueue.main.async { next.resume() } }
            }
        }
        func pass() async {
            // A round that found a new program plans one more.
            for _ in 0..<10 where mac.planned > 0 {
                mac.pass()
                await rest()
            }
            mac.pass()
            await rest()
        }
    }
    private func rig() -> Rig {
        let r = Rig()
        addTeardownBlock { @MainActor in r.book.extLive = false }
        return r
    }
    private func started(_ pid: Int32) -> ProcessLogEntry { ProcessLogEntry(.started, at: Date(timeIntervalSince1970: 1_000), pid: pid) }

    // MARK: the ring

    func testTheRingsEdge() {
        var ring = ProcessLogRing()
        for pid in 1...4_096 { ring.add([started(Int32(pid))]) }
        XCTAssertEqual([ring.entries.count, ring.dropped], [4_096, 0], "full, nothing is lost")
        ring.add([started(5_000)])
        XCTAssertEqual([ring.entries.count, ring.dropped], [4_096, 1])
        XCTAssertEqual(ring.entries.first?.pid, 2)
        XCTAssertEqual(ring.entries.last?.number, 4_096)
        XCTAssertTrue(ring.entry(0) == nil)
        XCTAssertEqual(ring.entry(4_096)?.pid, 5_000)
        XCTAssertTrue(ring.entry(4_097) == nil)
        ring.clear()
        XCTAssertEqual([ring.entries.count, ring.dropped], [0, 0])
        ring.add((1...5_000).map { started(Int32($0)) })
        XCTAssertEqual([ring.entries.count, ring.dropped], [4_096, 904], "more at once than there is room for")
        XCTAssertEqual(ring.entries.first?.pid, 905)
        XCTAssertEqual(ring.entries.map(\.number), Array(4_097 + 904..<4_097 + 5_000), "numbers go on over a Clear, without a gap")
    }

    // MARK: the person's own programs

    func testAStartAnExecAndAnEnd() async {
        let r = rig()
        r.mac.run(10, "/bin/zsh", start: 500)
        await r.on()
        XCTAssertEqual(r.entries.count, 0, "what was there is no start")
        await r.pass()
        r.mac.now = 1_002
        r.mac.run(20, "/opt/a/shop", parent: 10, start: 1_001)
        await r.rest()
        XCTAssertEqual(r.kinds, [.started])
        XCTAssertEqual(r.entries.last?.time, Date(timeIntervalSince1970: 1_001), "when it started, not when it was noticed")
        XCTAssertEqual(r.entries.last?.parent, .init(pid: 10, name: "zsh"))
        XCTAssertEqual(r.entries.last?.user, "example")
        await r.pass()
        r.mac.now = 1_005
        r.mac.exec(20, "/opt/a/worker")
        await r.rest()
        XCTAssertEqual(r.kinds, [.started, .replaced], "the same process, no new program")
        XCTAssertEqual(r.names, ["shop", "worker"])
        XCTAssertEqual(r.entries.last?.before, "shop")
        XCTAssertEqual(r.entries.last?.id, LogMac.id(20, 1_001))
        await r.pass()
        r.mac.now = 1_011
        r.mac.end(20, 9)
        await r.rest()
        XCTAssertEqual(r.kinds, [.started, .replaced, .ended])
        XCTAssertEqual(r.entries.last?.name, "worker")
        XCTAssertEqual(r.entries.last?.lived, 10)
        XCTAssertEqual(r.entries.last?.ending, .signal(9))
        XCTAssertEqual(ProcessEnding(status: 0x500), .code(5))
        await r.pass()
        r.mac.exec(10, "/bin/zsh")
        await r.rest()
        XCTAssertEqual(r.entries.count, 3, "it was read as this program already")
    }

    func testAnEndWithoutAStart() async {
        let r = rig()
        r.mac.run(10, "/bin/zsh", start: 500)
        await r.on()
        await r.pass()
        r.mac.end(10, nil)
        await r.rest()
        XCTAssertEqual(r.kinds, [.ended], "it was there before the log")
        XCTAssertEqual(r.entries.last?.lived, 500)
        XCTAssertTrue(r.entries.last?.ending == nil)
        await r.pass()
        r.mac.run(11, "/opt/short", start: 1_001, isRead: false)
        await r.rest()
        XCTAssertEqual(r.entries.count, 1, "nobody knows yet who it is")
        await r.pass()
        r.mac.end(11, 0x100)
        await r.rest()
        XCTAssertEqual(r.kinds, [.ended, .ended])
        XCTAssertEqual(r.entries.last?.pid, 11)
        XCTAssertTrue(r.entries.last.map { $0.id == nil && $0.name == nil && $0.lived == nil } == true, "nothing is made up")
        XCTAssertEqual(r.entries.last?.ending, .code(1))
        await r.pass()
        r.mac.run(12, "/opt/one", start: 1_001)
        await r.rest()
        await r.pass()
        r.mac.exec(12, "/opt/two", isRead: false)
        r.mac.end(12)
        await r.rest()
        await r.pass()
        XCTAssertEqual(r.entries.last?.isNameOld, true, "the second program was never seen")
        r.mac.now = 400
        XCTAssertTrue(r.entries.last?.name == "one")
    }

    func testABurstOfTenThousand() async {
        let r = rig()
        await r.on()
        await r.pass()
        let before = r.changes
        // Above every number macOS gives: the watch leaves out the number of the test program itself.
        r.mac.run(100_100..<110_100, "/opt/a/shop", start: 1_000)
        await r.rest()
        XCTAssertEqual(r.changes - before, 1, "all of a round come at once")
        XCTAssertEqual([r.entries.count, r.book.ring.dropped], [4_096, 5_904])
        XCTAssertEqual(r.entries.last?.pid, 110_099)
        for pid in Int32(100_100)..<110_100 { r.mac.end(pid) }
        await r.rest()
        XCTAssertLessThanOrEqual(r.changes - before, 3, "10,000 events within a second")
        await r.pass()
        XCTAssertLessThanOrEqual(r.changes - before, 4)
        XCTAssertEqual([r.entries.count, r.book.ring.dropped], [4_096, 15_904])
        XCTAssertTrue(r.entries.allSatisfy { $0.kind == .ended })
    }

    func testANumberUsedAgain() async {
        let r = rig()
        await r.on()
        await r.pass()
        r.mac.run(20, "/opt/one", start: 1_001)
        await r.rest()
        await r.pass()
        r.mac.now = 1_004
        r.mac.end(20)
        r.mac.run(20, "/opt/two", start: 1_004)
        await r.rest()
        await r.pass()
        XCTAssertEqual(r.kinds, [.started, .ended, .started])
        XCTAssertEqual(r.names, ["one", "one", "two"])
        XCTAssertEqual(r.book.end(of: LogMac.id(20, 1_001))?.lived, 3)
        XCTAssertTrue(r.book.end(of: LogMac.id(20, 1_004)) == nil, "the second one runs")
    }

    // MARK: those of others

    private func other(_ pid: Int32, _ start: Int, _ path: String? = "/usr/libexec/helper", state: ProcessState = .running, user: UInt32 = 0) -> ProcessRow {
        ProcessRow(id: LogMac.id(pid, start), parentPID: 1, userID: user, user: user == 0 ? "root" : "example", state: state, nice: 0,
                   name: path.map { ($0 as NSString).lastPathComponent } ?? "p\(pid)", path: path, numbers: nil, rates: nil)
    }

    func testProgramsOfOthersComeFromTwoReadings() async {
        let r = rig()
        await r.on()
        r.book.take([other(1, 1, "/sbin/launchd"), other(50, 900), other(60, 1_000, user: 501)])
        XCTAssertEqual(r.entries.count, 0, "one was there, one is the person's: the kernel tells of it")
        r.mac.now = 1_002
        r.book.take([other(1, 1, "/sbin/launchd"), other(50, 900), other(51, 1_001)])
        XCTAssertEqual(r.kinds, [.started])
        XCTAssertEqual(r.entries.last?.user, "root")
        XCTAssertEqual(r.entries.last?.parent, .init(pid: 1, name: "launchd"))
        r.mac.now = 1_004
        r.book.take([other(1, 1, "/sbin/launchd"), other(50, 900, "/usr/libexec/second"), other(51, 1_001, state: .zombie)])
        XCTAssertEqual(r.kinds, [.started, .replaced, .ended])
        XCTAssertEqual(r.entries.last?.since, Date(timeIntervalSince1970: 1_002))
        XCTAssertEqual(r.entries.last?.lived, 3)
        XCTAssertTrue(r.entries.last.map { ProcessLogWords.whyNoLife($0) == nil } == true)
        r.book.take([other(1, 1, "/sbin/launchd"), other(50, 900, "/usr/libexec/second"), other(51, 1_001, state: .zombie)])
        XCTAssertEqual(r.entries.count, 3, "it ends once")
        r.mac.now = 1_100
        r.book.take([other(1, 1, "/sbin/launchd")])
        XCTAssertEqual(r.entries.count, 4)
        XCTAssertTrue(r.entries.last.flatMap(ProcessLogWords.whyNoLife)?.hasPrefix("It ended at some time after") == true, "96 seconds between two readings")
    }

    func testWithoutTheKernelsWordsTheReadingsTellOfAll() async {
        let r = rig()
        r.mac.cannotOpen = EMFILE
        await r.on()
        XCTAssertTrue(r.book.isOn && r.book.trouble != nil)
        r.book.take([other(60, 900, user: 501)])
        r.mac.now = 1_002
        r.book.take([other(61, 1_001, user: 501)])
        XCTAssertEqual(Set(r.entries.map(\.pid)), [60, 61])
        XCTAssertEqual(r.entries.count, 2)
    }

    // MARK: on and off

    func testItIsOffWithoutAWindowUnlessThePersonKeepsIt() async {
        let r = rig()
        r.book.isMainOpen = true
        XCTAssertFalse(r.book.isOn, "the extension is off")
        await r.on()
        XCTAssertTrue(r.book.isOn)
        await r.pass()
        r.mac.run(20, "/opt/one", start: 1_001)
        await r.rest()
        XCTAssertEqual(r.entries.count, 1)
        r.book.isWindowOpen = true
        r.book.isMainOpen = false
        XCTAssertEqual([r.book.isOn, r.entries.count == 1], [true, true], "the log's own window is open")
        r.mac.run(21, "/opt/late", start: 1_002)
        let queue = r.book.queue
        r.book.isWindowOpen = false
        XCTAssertFalse(r.book.isOn)
        XCTAssertEqual(r.entries.count, 0, "nothing stays in memory")
        queue?.sync {}
        await r.rest()
        await r.pass()
        XCTAssertEqual([r.mac.opened, r.mac.closed, r.entries.count], [1, 1, 0], "the kernel queue is closed, late words are not heard")

        r.book.isKept = true
        XCTAssertTrue(r.book.isOn, "wanted without a window")
        r.book.isMainOpen = true
        r.book.isMainOpen = false
        XCTAssertTrue(r.book.isOn)
        r.book.isKept = false
        XCTAssertFalse(r.book.isOn)
        await r.rest()
        r.book.isKept = true
        r.book.extLive = false
        XCTAssertFalse(r.book.isOn, "nothing without the extension")
    }

    func testItDoesNothingUntilItIsLive() {
        let book = ProcessLogBook()
        (book.extLive, book.isMainOpen) = (true, true)
        XCTAssertFalse(book.isOn)
        book.take([other(1, 1)])
        XCTAssertEqual(book.ring.entries.count, 0)
    }

    // MARK: privacy

    func testNothingPrintsANameOrAPath() async throws {
        let r = rig()
        await r.on()
        await r.pass()
        r.mac.run(20, "/Users/example/secret-project/shop", start: 1_001)
        await r.rest()
        let entry = try XCTUnwrap(r.entries.last)
        var dumped = ""
        dump(entry, to: &dumped)
        for text in ["\(entry)", String(reflecting: entry), "\([entry])", dumped] {
            XCTAssertFalse(text.contains("secret") || text.contains("shop"), text)
        }
        // Nor does any of these files write to Prosper's log, a setting, a pipe or a file by itself.
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        for file in ["StatsCore/ProcessLog.swift", "ProsperApp/ProcessWindow/ProcessLogBook.swift", "ProsperApp/ProcessWindow/ProcessLogList.swift",
                     "ProsperApp/ProcessWindow/ProcessLogWindow.swift", "ProsperApp/ProcessWindow/ProcessEndedWindow.swift"] {
            let text = try String(contentsOf: app.appendingPathComponent(file), encoding: .utf8)
            for word in ["NSLog(", "Logger(", "os_log", "print(", "Log.", "DebugLog", "UserDefaults", "FileHandle", ".write(", "FileManager.default.create", "privacy:"] {
                XCTAssertFalse(text.contains(word), "\(file) has \(word)")
            }
        }
    }

    // MARK: the kernel's own words, about one child of this row

    func testHowAChildEndedComesWithItsEnd() async throws {
        let child = Process(), hold = Pipe()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = ["-c", "read word; exit 3"]
        child.standardInput = hold
        try child.run()
        defer { try? hold.fileHandleForWriting.close() }
        let pid = child.processIdentifier, calls = ProcessStartCalls.live, facts = ProcessLogFacts.live(pid)
        XCTAssertEqual(facts?.id.pid, pid)
        XCTAssertEqual(facts?.parent, getpid())
        XCTAssertTrue(facts?.path != nil)
        let kernel = try calls.open().get()
        defer { calls.close(kernel) }
        XCTAssertTrue(calls.attach(kernel, pid, false))
        try hold.fileHandleForWriting.close()
        var end: ProcessStartEvent?
        await eventually("its end") {
            end = calls.events(kernel).last { $0.hasEnded } ?? end
            return end != nil
        }
        XCTAssertEqual(end?.status.map(ProcessEnding.init), .code(3))
        while child.isRunning { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(ProcessLogFacts.live(pid) == nil)
    }

    /// Printed for the report: the memory of a full log and the price of one program.
    func testWhatAFullLogTakes() async {
        let before = mstats().bytes_used
        var ring = ProcessLogRing()
        ring.add((0..<4_096).map { place in
            var one = ProcessLogEntry(.ended, at: Date(timeIntervalSince1970: 2_000), pid: Int32(place))
            (one.id, one.name, one.user) = (LogMac.id(Int32(place), 1_000), "A program with a name \(place)", "example")
            one.path = "/Applications/A program with a name.app/Contents/Frameworks/Helper.framework/Versions/A/Helpers/helper \(place)"
            one.parent = .init(pid: 1, name: "launchd")
            return one
        })
        let entries = mstats().bytes_used - min(before, mstats().bytes_used)
        let rows = ProcessLogList.rows(ring.entries, [], 0), all = mstats().bytes_used - min(before, mstats().bytes_used)
        let start = ContinuousClock.now
        for _ in 0..<1_000 { _ = ProcessLogFacts.live(getpid()) }
        print("MEASURED 3430: 4,096 entries \(entries / 1_024) KB, with their lines \(all / 1_024) KB; one program is read in \((ContinuousClock.now - start) / 1_000)")
        XCTAssertEqual(rows.count, 4_096)
        XCTAssertLessThan(all, 64 << 20)
    }
}
