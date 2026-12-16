import Darwin
import os

/// Latency signposts (#195). About 0.5 µs per begin/end pair when nothing records; read them
/// with Instruments or `log show --signpost --predicate 'subsystem == "eu.illegible.prosper"'`.
package enum Perf {
    package nonisolated static let subsystem = "eu.illegible.prosper"
    package nonisolated static let category = "perf"
    package nonisolated static let signposter = OSSignposter(subsystem: subsystem, category: category)

    /// Ends an optional interval and consumes it, so a second call is a no-op (#337):
    /// ending the same state twice traps in -Onone builds. Every optional-state end goes here.
    package nonisolated static func end(_ name: StaticString, _ state: inout OSSignpostIntervalState?) {
        guard let s = state else { return }
        state = nil
        signposter.endInterval(name, s)
    }

    /// #2643: where a timed op goes (op name, ns), while the host records. nil: nothing records, so `begin` reads no
    /// clock. ProsperApp sets it with PerfRecorder.sink (its didSet), so it is non-nil exactly while the sink is.
    package nonisolated(unsafe) static var opRecorder: (@Sendable (String, UInt64) -> Void)?

    /// The op clock, in ns (PerfRecorder.now's clock).
    package nonisolated static func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
}

/// #2079: one timed op. The signpost runs as before; `t0` is set only while the recorder is on, so off costs one load.
package struct PerfOp {
    package let state: OSSignpostIntervalState
    package let t0: UInt64
}

extension Perf {
    /// #2079: begins a signpost interval that `end(_:_:)` also records, with its op name, while diagnostics are on.
    package nonisolated static func begin(_ name: StaticString) -> PerfOp {
        PerfOp(state: signposter.beginInterval(name), t0: opRecorder == nil ? 0 : now())
    }

    package nonisolated static func end(_ name: StaticString, _ op: PerfOp) {
        signposter.endInterval(name, op.state)
        if op.t0 != 0, let record = opRecorder { record("\(name)", now() &- op.t0) }
    }

    /// The optional form, consumed like the OSSignpostIntervalState one (#337).
    package nonisolated static func end(_ name: StaticString, _ op: inout PerfOp?) {
        guard let o = op else { return }
        op = nil
        end(name, o)
    }
}
