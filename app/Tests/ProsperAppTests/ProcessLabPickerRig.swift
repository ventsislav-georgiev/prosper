import AppKit
import XCTest
@testable import ProsperApp
@testable import ProtectedPrograms
@testable import StatsCore

/// #3372: made-up programs. Nothing of this Mac is read, watched, asked or started.
func labID(_ pid: Int32, start: Int = 10) -> ProcessIdentity { ProcessIdentity(pid: pid, startSeconds: start, startMicroseconds: 5) }
func labSeen(_ pid: Int32, _ name: String = "tool", path: String? = "/opt/example/tool", user: UInt32 = 501, start: Int = 10, intel: Bool = false) -> ProcessLabSeen {
    ProcessLabSeen(id: labID(pid, start: start), user: user, name: name, path: path, isTranslated: intel)
}
func labFound(_ pid: Int32, _ name: String = "tool", path: String? = "/opt/example/tool", bundleID: String? = nil, _ refusal: ProcessLabRefusal? = nil,
              start: Int = 10, intel: Bool = false) -> ProcessLabFound {
    ProcessLabFound(seen: labSeen(pid, name, path: path, start: start, intel: intel), bundleID: bundleID, refusal: refusal)
}

/// A Mac whose programs start and end by hand.
final class LabMac: @unchecked Sendable {       // everything under the lock
    static let plain: UInt32 = 0x2000_0001, hardened: UInt32 = 0x2001_0001, debuggable: UInt32 = 0x2001_0005, apple: UInt32 = 0x2400_0001
    private let lock = NSLock()
    private var programs: [ProcessLabSeen] = [], flags: [Int32: UInt32] = [:], verdicts: [Int32: ProgramVerdict] = [:]
    private var pending: [ProcessStartEvent] = [], clock: UInt64 = 0
    private var queue: DispatchQueue?, ready: (@Sendable () -> Void)?
    private var _lists = 0, _onMain = 0, _opens = 0, _closes = 0, _judged = 0, _swaps = Set<Int32>(), _cannotOpen = false, _fails = false, _holds = false, _released = false, _answered = 0, _keeps = Set<Int32>(), _wide: [Bool] = []
    private func locked<Value>(_ body: () -> Value) -> Value { lock.withLock(body) }

    init(_ programs: [ProcessLabSeen] = []) { self.programs = programs }

    var lists: Int { locked { _lists } }
    var onMain: Int { locked { _onMain } }
    var judged: Int { locked { _judged } }
    /// How many watches run now.
    var watches: Int { locked { _opens - _closes } }
    /// For whom each watch was: true, for everybody.
    var wide: [Bool] { locked { _wide } }
    var cannotOpen: Bool { get { locked { _cannotOpen } } set { locked { _cannotOpen = newValue } } }
    var fails: Bool { get { locked { _fails } } set { locked { _fails = newValue } } }
    /// Verdicts asked for while this is on wait for `release`.
    var holds: Bool { get { locked { _holds } } set { locked { _holds = newValue } } }
    /// While the flags of these are read, another program gets their pid.
    var swaps: Set<Int32> { get { locked { _swaps } } set { locked { _swaps = newValue } } }

    func release() { locked { (_holds, _released) = (false, true) } }
    var answered: Int { locked { _answered } }

    func set(_ pid: Int32, flags new: UInt32? = nil, _ verdict: ProgramVerdict? = nil) {
        locked {
            if let new { flags[pid] = new }
            if let verdict { verdicts[pid] = verdict }
        }
    }
    func start(_ one: ProcessLabSeen) { tell(ProcessStartEvent(1, hasForked: true)) { programs.append(one) } }
    /// `lingers`: the list of macOS still has it.
    func end(_ pid: Int32, lingers: Bool = false) { tell(ProcessStartEvent(pid, hasEnded: true)) { if !lingers { programs.removeAll { $0.id.pid == pid } } else { _keeps.insert(pid) } } }
    func replace(_ one: ProcessLabSeen) {
        tell(ProcessStartEvent(one.id.pid, isReplaced: true)) { programs = programs.map { $0.id == one.id ? one : $0 } }
    }
    private func tell(_ event: ProcessStartEvent, _ change: () -> Void) {
        let (queue, ready) = locked { () -> (DispatchQueue?, (@Sendable () -> Void)?) in
            change()
            pending.append(event)
            return (self.queue, self.ready)
        }
        if let queue, let ready { queue.async(execute: ready) }
    }

    /// All that waits on the reader's queue, and what it gave to the main thread, is done.
    @MainActor func quiet() async {
        for _ in 0..<12 {
            if let queue = locked({ self.queue }) { await withCheckedContinuation { done in queue.async { done.resume() } } }
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        }
    }

    private final class Source: ProcessStartSource {
        let close: @Sendable () -> Void
        init(_ close: @escaping @Sendable () -> Void) { self.close = close }
        func hold() {}
        func go() {}
        func cancel() { close() }
    }

    var calls: ProcessLabCalls {
        ProcessLabCalls(
            watch: { [self] all in
                locked { _wide.append(all) }
                return ProcessStartCalls(
                    open: { [self] in
                        guard !cannotOpen else { return .failure(POSIXError(.EMFILE)) }
                        return locked { _opens += 1; return .success(77) }
                    },
                    listen: { [self] _, queue, ready, close in
                        locked { (self.queue, self.ready) = (queue, ready) }
                        return Source(close)
                    },
                    close: { [self] _ in locked { (_closes, ready) = (_closes + 1, nil) } },
                    attach: { [self] _, pid, _ in locked { pid == 1 || programs.contains { $0.id.pid == pid } } },
                    events: { [self] _ in locked { defer { pending = [] }; return pending } },
                    list: { [self] in locked { programs.filter { (all || $0.user == 501) && !_keeps.contains($0.id.pid) }.map(\.id.pid) } },
                    now: { [self] in locked { clock += 2_000_000_000; return clock } },
                    after: { _, queue, work in queue.async(execute: work) })
            },
            list: { [self] in locked { (_lists, _onMain) = (_lists + 1, _onMain + (Thread.isMainThread ? 1 : 0)); return _fails ? nil : programs } },
            start: { [self] pid in locked { programs.first { $0.id.pid == pid }?.id.startedMicroseconds } },
            signing: { [self] pid in
                locked {
                    if _swaps.contains(pid) { programs = programs.map { $0.id.pid == pid ? labSeen(pid, "another", start: 99) : $0 } }
                    return flags[pid] == 0 ? .refused : .given(ProcessSigning(flags: flags[pid] ?? Self.plain, team: nil))
                }
            },
            bundleID: { $0.hasSuffix("/Shop") ? "com.example.shop" : nil },
            verdict: { [self] id in
                let (verdict, waits) = locked { () -> (ProgramVerdict, Bool) in _judged += 1; return (verdicts[id.pid] ?? .ask(lines: [], ownBuildBox: false), _holds) }
                defer { locked { _answered += 1 } }
                while waits, !(locked { _released }) { try? await Task.sleep(for: .milliseconds(1)) }
                return verdict
            },
            me: 9_999, user: 501, home: "/Applications/Example.app/")
    }
}

/// Runs its end when it is dropped.
private final class LabWatch {
    let end: () -> Void
    init(_ end: @escaping () -> Void) { self.end = end }
    deinit { end() }
}

/// The picker with a made-up Mac, Dock, open panel and store.
@MainActor
final class LabRig {
    let mac: LabMac, picker: ProcessLabPicker
    final class Hands {
        var apps: [Int32: String] = [:]
        /// #3511: who watches the Dock and the ends of programs now.
        fileprivate(set) var dock: [UUID: @MainActor () -> Void] = [:], ends: [UUID: (pid: Int32, run: @MainActor () -> Void)] = [:]
        var spoken: [String] = []
        @MainActor func appsChanged() { dock.values.forEach { $0() } }
        @MainActor func ended(_ pid: Int32) { ends.values.filter { $0.pid == pid }.forEach { $0.run() } }
        var chosen: URL? = URL(fileURLWithPath: "/Applications/Shop.app"), launch: @MainActor (URL) async throws -> Int32 = { _ in 0 }
        var asked = 0, launched: [URL] = [], picked: [ProcessLabChoice] = [], left = 0, copied: [String] = [], kept: [ProcessLabRecent] = []
    }
    let hands: Hands

    init(_ programs: [ProcessLabSeen] = [], apps: [Int32: String] = [:], recents: [ProcessLabRecent] = [], openedAt: Double = 100) {
        let mac = LabMac(programs), hands = Hands()
        (hands.apps, hands.kept) = (apps, recents)
        (self.mac, self.hands) = (mac, hands)
        picker = ProcessLabPicker(
            calls: { mac.calls },
            apps: ProcessLabApps(names: { hands.apps }, watch: { changed in
                let id = UUID()
                hands.dock[id] = changed
                return LabWatch { hands.dock[id] = nil }
            }, ends: { pid, ended in
                let id = UUID()
                hands.ends[id] = (pid, ended)
                return LabWatch { hands.ends[id] = nil }
            }),
            starter: ProcessLabStarter(choose: { hands.asked += 1; return hands.chosen }, launch: { hands.launched.append($0); return try await hands.launch($0) }),
            recents: ProcessLabRecents(load: { hands.kept }, save: { hands.kept = $0 }), now: { Date(timeIntervalSince1970: openedAt) })
        picker.offers.speak = { hands.spoken.append($0) }
        picker.onPick = { hands.picked.append($0) }
        picker.onLeave = { hands.left += 1 }
        picker.put = { hands.copied += $0 }
    }

    /// Seen, and every signature looked at.
    func open() async {
        picker.isSeen = true
        await eventually("the list is there") { self.picker.state == .there }
        await settle()
    }
    func settle() async {
        await mac.quiet()
        await eventually("all are known") { !self.picker.rows.contains { $0.found.refusal == .looking } }
        await mac.quiet()
    }
    var names: [String] { picker.rows.map(\.name) }
    func row(_ pid: Int32) -> ProcessLabRow? { picker.rows.first { $0.id.pid == pid } }
}
