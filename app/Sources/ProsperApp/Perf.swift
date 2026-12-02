import os

/// Latency signposts (#195). About 0.5 µs per begin/end pair when nothing records; read them
/// with Instruments or `log show --signpost --predicate 'subsystem == "eu.illegible.prosper"'`.
enum Perf {
    nonisolated static let subsystem = "eu.illegible.prosper"
    nonisolated static let category = "perf"
    nonisolated static let signposter = OSSignposter(subsystem: subsystem, category: category)

    /// Ends an optional interval and consumes it, so a second call is a no-op (#337):
    /// ending the same state twice traps in -Onone builds. Every optional-state end goes here.
    nonisolated static func end(_ name: StaticString, _ state: inout OSSignpostIntervalState?) {
        guard let s = state else { return }
        state = nil
        signposter.endInterval(name, s)
    }
}

/// #2079: one timed op. The signpost runs as before; `t0` is set only while the recorder is on, so off costs one load.
struct PerfOp {
    let state: OSSignpostIntervalState
    let t0: UInt64
}

extension Perf {
    /// #2079: begins a signpost interval that `end(_:_:)` also records, with its op name, while diagnostics are on.
    nonisolated static func begin(_ name: StaticString) -> PerfOp {
        PerfOp(state: signposter.beginInterval(name), t0: PerfRecorder.sink == nil ? 0 : PerfRecorder.now())
    }

    nonisolated static func end(_ name: StaticString, _ op: PerfOp) {
        signposter.endInterval(name, op.state)
        if op.t0 != 0 { PerfRecorder.recordOp("\(name)", ns: PerfRecorder.now() &- op.t0) }
    }

    /// The optional form, consumed like the OSSignpostIntervalState one (#337).
    nonisolated static func end(_ name: StaticString, _ op: inout PerfOp?) {
        guard let o = op else { return }
        op = nil
        end(name, o)
    }
}
