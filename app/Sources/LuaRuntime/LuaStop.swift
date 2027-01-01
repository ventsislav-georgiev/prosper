import CLua

/// #3523: stops a runtime's script from any thread. The host makes one and gives it to `LuaRuntime(stop:)`.
///
/// Which call a stop belongs to: it is a switch, not a message to one call. From `stop()` until `clear()` the running
/// call ends and every later one is refused before it starts, each with `LuaRuntime.LuaError.stopped`. So a stop given
/// before a call starts ends that call at once, one given after the end meets the next call, and nothing runs again until
/// the host has called `clear()`. Clear it between calls, where the next one is started: a `clear()` while a call
/// still runs may come before that call has heard the stop, and it then goes on.
///
/// Every method may be called from any thread, any number of times, also when the runtime is gone. One handle may be
/// given to several runtimes; it then stops them all. A script that is inside a host function or one long library
/// call ends when that returns.
public final class LuaStop: @unchecked Sendable {   // unchecked: the pointer never changes and leads to one C atomic
    /// Freed with the last owner; a runtime is one, so the flag outlives the state that reads it.
    let flag: OpaquePointer

    public init() {
        guard let flag = clua_stop_new() else { fatalError("out of memory") }
        self.flag = flag
    }

    deinit { clua_stop_free(flag) }

    public func stop() { clua_stop_set(flag, 1) }
    public func clear() { clua_stop_set(flag, 0) }
    public var isStopped: Bool { clua_stop_get(flag) != 0 }
}
