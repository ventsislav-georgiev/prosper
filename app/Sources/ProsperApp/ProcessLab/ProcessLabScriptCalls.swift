import LuaRuntime

/// #3537: one call a script can make. The box and the help are made from the same list, so they cannot differ.
struct ProcessLabScriptCall: Sendable {
    enum Work: Sendable {
        /// Written in the own lines (ProcessLabScriptLines), under the same name.
        case own
        /// Runs on the script's thread; its arguments and values go through the runtime's stack. One that writes, holds or
        /// asks looks at `run.mayAct` first, on the main actor, where Stop is pressed, and does nothing when it is false.
        /// It may hold the thread, but not past a stop.
        case host(@Sendable (LuaRuntime, ProcessLabScriptRun) -> Answer)
        /// #3593: begins something long. The line waits for its end as at a `wait`: each every goes on, and a stop ends the script at once.
        case waiting(@Sendable (LuaRuntime, ProcessLabScriptRun) -> Begun)
    }

    enum Begun {
        case later(Later)
        /// As that of `Answer`.
        case fault(String)
    }
    /// `isThere`: any thread; who makes it true calls `ProcessLabScriptRun.wake` then. `finish`: on the script's thread, once, and not after a stop.
    struct Later: Sendable {
        let isThere: @Sendable () -> Bool
        let finish: @Sendable (LuaRuntime, ProcessLabScriptRun) -> Answer
    }

    enum Answer {
        /// So many values were pushed.
        case values(Int32)
        /// The script fails at this call with this sentence, unless it catches it.
        case fault(String)
    }

    let name: String
    let help: String
    let example: String
    let work: Work

    /// Those every script has.
    static let basic = [
        ProcessLabScriptCall(name: "wait", help: "wait(ms) pauses here for so many milliseconds. Each every goes on meanwhile.",
                             example: "wait(500)", work: .own),
        ProcessLabScriptCall(name: "every", help: "every(ms, f) calls f now and then again every so many milliseconds, 20 at the least, until f returns false. A round may take one second between two waits; rounds that come too late are left out.",
                             example: "local n = 0\nevery(1000, function()\n  n = n + 1\n  print(n)\n  return n < 10\nend)", work: .own),
        ProcessLabScriptCall(name: "print", help: "print(...) writes its values into the output, with a tab between them.",
                             example: "print(\"Hello\", 42)", work: .own),
    ]
}
