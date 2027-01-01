import Darwin

/// #3648: a connection that may ask for an action now, and its user. Made by HelperGate alone.
package struct HelperCaller: Sendable, Hashable {
    package let id: UInt64
    package let user: uid_t
    fileprivate init(_ id: UInt64, _ user: uid_t) { (self.id, self.user) = (id, user) }
}

/// #3199: what stands before each call. `decide` is the whole rule and changes nothing; the other functions keep the books.
/// Times are nanoseconds of a clock nobody can set (CLOCK_MONOTONIC_RAW), handed in. Not thread-safe: the daemon asks it on
/// one queue.
package struct HelperGate: Sendable {
    package static let mostConnections = 4

    package enum Decision: Sendable, Equatable {
        case run
        /// It runs when the connection's running call has ended, if `finish` says so then.
        case wait
        case refuse(HelperResult)
    }

    private struct Connection: Sendable {
        /// Who asks, as the kernel says.
        let user: uid_t
        var running: HelperCall?
        var waiting: HelperCall?
        /// The caller has gone and its running call has not ended.
        var isClosed = false
    }

    package var reads = HelperSwitch.off
    /// nil: nobody, or not known.
    package var userAtScreen: uid_t?
    private let ours: Int32
    private var connections: [UInt64: Connection] = [:]
    private var lastStart: [HelperCall.Name: UInt64] = [:]

    /// - Parameter ours: the helper's own pid.
    package init(ours: Int32) { self.ours = ours }

    package func decide(_ call: HelperCall, from id: UInt64, now: UInt64, look: (_ pid: Int32) -> ProcessRef.Look) -> Decision {
        guard let connection = connections[id], !connection.isClosed else { return .refuse(.notConnected) }
        if let why = refusal(of: connection.user) { return .refuse(why) }
        guard connection.waiting == nil else { return .refuse(.busy) }
        if call.name == .memoryMap, connections.values.contains(where: { $0.running?.name == .memoryMap }) { return .refuse(.mapRunning) }
        if let last = lastStart[call.name], now < last || now - last < call.name.limits.gap { return .refuse(.tooEarly) }
        if let ref = call.ref {
            let answer = ref.check(ours: ours, look)
            guard answer == .done else { return .refuse(answer) }
        }
        return connection.running == nil ? .run : .wait
    }

    /// nil: this user may ask, and may have the answer. #3310: looked at again before an answer leaves.
    package func refusal(of asking: uid_t) -> HelperResult? {
        guard case .on(let user) = reads else { return .switchedOff }
        return asking == user && userAtScreen == user ? nil : .wrongUser
    }

    /// #3648: for everything about an action, each time. The switch of the reads is no condition: each action has a yes of its own.
    /// nil: why not.
    package func caller(_ id: UInt64) -> (HelperResult, HelperCaller?) {
        guard let connection = connections[id], !connection.isClosed else { return (.notConnected, nil) }
        guard userAtScreen == connection.user else { return (.wrongUser, nil) }
        return (.done, HelperCaller(id, connection.user))
    }

    /// `.done`, or why not. A closed connection counts until its call has ended: a kernel call cannot be stopped, and closing
    /// and connecting again must not give a caller more of them.
    package mutating func connect(_ id: UInt64, user: uid_t) -> HelperResult {
        guard connections[id] == nil, connections.count < Self.mostConnections else { return .tooManyConnections }
        connections[id] = Connection(user: user)
        return .done
    }

    package mutating func disconnect(_ id: UInt64) {
        guard connections[id]?.running != nil else { connections[id] = nil; return }
        connections[id]?.isClosed = true
        connections[id]?.waiting = nil
    }

    /// Decides and notes the outcome. For `.run` the caller starts the call now and tells `finish` when it has ended, however.
    package mutating func begin(_ call: HelperCall, from id: UInt64, now: UInt64, look: (_ pid: Int32) -> ProcessRef.Look) -> Decision {
        let decision = decide(call, from: id, now: now, look: look)
        switch decision {
        case .run:
            connections[id]?.running = call
            lastStart[call.name] = now
        case .wait: connections[id]?.waiting = call
        case .refuse: break
        }
        return decision
    }

    /// The running call has ended. The one that waited is decided anew, as if asked now: the switch, the user or the program
    /// may be others by then. It gets `.run` or a refusal, never `.wait`.
    package mutating func finish(_ id: UInt64, now: UInt64, look: (_ pid: Int32) -> ProcessRef.Look) -> (HelperCall, Decision)? {
        guard let connection = connections[id], connection.running != nil else { return nil }
        guard !connection.isClosed else { connections[id] = nil; return nil }
        connections[id]?.running = nil
        connections[id]?.waiting = nil
        guard let next = connection.waiting else { return nil }
        return (next, begin(next, from: id, now: now, look: look))
    }
}
