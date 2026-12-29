import Darwin
import Dispatch
import Foundation
import ProcessHelperCore

/// What one call found. `errno` only beside `.unreadable`.
struct HelperReading: Sendable, Equatable {
    var result: HelperResult
    var data: Data?
    var errno: Int32 = 0
}

/// What the server needs of the Mac. A test gives its own.
struct ProcessHelperOutside: Sendable {
    /// CLOCK_MONOTONIC_RAW, nanoseconds.
    var now: @Sendable () -> UInt64
    /// nil: nobody, or not known.
    var userAtScreen: @Sendable () -> uid_t?
    var reads: @Sendable () -> HelperSwitch
    var look: @Sendable (_ pid: Int32) -> ProcessRef.Look
    /// May take long, or never come back.
    var read: @Sendable (_ call: HelperCall, _ person: uid_t) -> HelperReading
    var log: @Sendable (HelperLogLine) -> Void
    /// Ends the program.
    var end: @Sendable (HelperLogLine.End) -> Void
}

/// #3200: the one that keeps `HelperGate` and starts the calls. Everything mutable only on `queue`. A call works on the queue
/// of its connection, so one that hangs holds neither the gate nor another connection.
final class ProcessHelperServer: @unchecked Sendable {
    typealias Reply = @Sendable (Int32, Data?) -> Void

    static let idleTime: DispatchTimeInterval = .seconds(30), endTime: DispatchTimeInterval = .seconds(2)
    /// How old the switch may be, in nanoseconds.
    static let switchAge: UInt64 = 1_000_000_000

    private struct Caller {
        let user: uid_t
        let work = DispatchQueue(label: "eu.illegible.prosper.processhelper.call")
        /// Of the call that waits.
        var waiting: Reply?
    }

    let queue = DispatchQueue(label: "eu.illegible.prosper.processhelper.gate")
    private let outside: ProcessHelperOutside
    private let idleTime: DispatchTimeInterval, endTime: DispatchTimeInterval
    private var gate: HelperGate
    private var callers: [UInt64: Caller] = [:]
    private var lastID: UInt64 = 0
    /// Calls that work now, those of callers who left too.
    private var running = 0
    private var switchReadAt: UInt64
    private var idle: DispatchWorkItem?
    private var isEnding = false

    init(_ outside: ProcessHelperOutside, ours: Int32 = getpid(), idleTime: DispatchTimeInterval = ProcessHelperServer.idleTime,
         endTime: DispatchTimeInterval = ProcessHelperServer.endTime) {
        (self.outside, self.idleTime, self.endTime) = (outside, idleTime, endTime)
        gate = HelperGate(ours: ours)
        gate.reads = outside.reads()
        switchReadAt = outside.now()
        queue.async { [self] in settle() }
    }

    // MARK: callers

    /// Only after the signature was checked. The user is checked here, before the gate gives one of its places away.
    /// nil: refused, and logged.
    func connect(user: uid_t) -> UInt64? {
        queue.sync {
            guard !isEnding, ProcessHelperClientRule.isAtScreen(user, outside.userAtScreen()),
                  gate.connect(lastID + 1, user: user) == .done else {
                outside.log(.clientRefused(user: user))
                return nil
            }
            lastID += 1
            callers[lastID] = Caller(user: user)
            settle()
            return lastID
        }
    }

    func disconnect(_ id: UInt64) {
        queue.async { [self] in
            drop(id)
            settle()
        }
    }

    /// Its running call goes on, and the gate keeps the place until it has ended.
    private func drop(_ id: UInt64) {
        gate.disconnect(id)
        callers.removeValue(forKey: id)?.waiting?(HelperResult.notConnected.rawValue, nil)
    }

    // MARK: calls

    /// `call` nil: the numbers were none.
    func ask(_ call: HelperCall?, from id: UInt64, _ reply: @escaping Reply) {
        queue.async { [self] in
            guard let call else { return reply(HelperResult.unknownCall.rawValue, nil) }
            lookAgain()
            follow(gate.begin(call, from: id, now: outside.now(), look: outside.look), call, id, reply)
        }
    }

    /// Before every decision. The switch may be `switchAge` old, the user at the screen is asked for each time.
    private func lookAgain() {
        let now = outside.now()
        if now < switchReadAt || now - switchReadAt >= Self.switchAge {
            gate.reads = outside.reads()
            switchReadAt = now
        }
        gate.userAtScreen = outside.userAtScreen()
    }

    private func follow(_ decision: HelperGate.Decision, _ call: HelperCall, _ id: UInt64, _ reply: @escaping Reply) {
        switch decision {
        case .run: start(call, id, reply)
        case .wait: callers[id]?.waiting = reply
        case .refuse(let why): answer(call, HelperReading(result: why), reply)
        }
    }

    private func start(_ call: HelperCall, _ id: UInt64, _ reply: @escaping Reply) {
        guard let caller = callers[id] else { return }   // the gate runs no call of a caller who is not there
        running += 1
        caller.work.async { [self] in
            let reading = outside.read(call, caller.user)
            queue.async { [self] in
                ended(id)
                answer(call, reading, reply)
                settle()
            }
        }
    }

    /// After every call, whatever came of it. The one that waited is decided anew.
    private func ended(_ id: UInt64) {
        running -= 1
        lookAgain()
        guard let (next, decision) = gate.finish(id, now: outside.now(), look: outside.look),
              let reply = callers[id]?.waiting else { return }
        callers[id]?.waiting = nil
        follow(decision, next, id, reply)
    }

    private func answer(_ call: HelperCall, _ reading: HelperReading, _ reply: Reply) {
        if reading.result == .unreadable {
            outside.log(.failed(call.name, pid: call.ref?.pid ?? 0, errno: reading.errno))
        }
        if let line = HelperLogLine.line(for: call, reading.result) { outside.log(line) }
        reply(reading.result.rawValue, reading.result == .done ? reading.data : nil)
    }

    // MARK: the end

    /// SIGTERM: nobody new, what waits is refused, what runs may end, for `endTime` at most.
    func stop() {
        queue.async { [self] in
            guard !isEnding else { return }
            isEnding = true
            for id in Array(callers.keys) { drop(id) }
            queue.asyncAfter(deadline: .now() + endTime) { [self] in outside.end(.term) }
            settle()
        }
    }

    /// After every change of who is here and what runs.
    private func settle() {
        idle?.cancel()
        idle = nil
        guard running == 0 else { return }
        // The last answer needs a moment to leave the program.
        if isEnding { return queue.asyncAfter(deadline: .now() + .milliseconds(100)) { [self] in outside.end(.term) } }
        guard callers.isEmpty else { return }
        let item = DispatchWorkItem { [self] in outside.end(.idle) }
        idle = item
        queue.asyncAfter(deadline: .now() + idleTime, execute: item)
    }
}
