import Foundation
import XCTest
@testable import LuaRuntime

/// #3523: the host can end a running call from any thread (`LuaStop`) and can give it a limit of real time. Both end a
/// call the way a spent budget does (no script catches it, every coroutine hears it), each with an error of its own.
/// Rows that need the stop at an exact place give it from a host function; the others from a second thread, which
/// waits for the script's word. Clock rows set the runtime's clock forward and wait for nothing.
final class LuaStopTests: XCTestCase {

    private typealias LuaError = LuaRuntime.LuaError

    /// What the host functions saw, in call order.
    private final class Seen { var lines: [String] = [] }

    /// Host functions: `halt()` gives the stop; `note(text)` records a text; `late(s)` sets the clock s seconds on;
    /// `asks(s)` does so inside a wait that does not count, `asksTwice(s)` after the inner of two such waits has ended,
    /// `leavesOpen(s)` in one it never ends; `reenter(name)` calls a global back and records what it got.
    private func runtime(_ stop: LuaStop?, _ seen: Seen, budget: Int32 = 100_000, _ script: String) throws -> LuaRuntime {
        let lua = try LuaRuntime(maxInstructions: budget, stop: stop)
        install(in: lua, stop, seen)
        try lua.run(script + "\nfunction count() return tostring(n) end\nfunction fine() return 'fine' end")
        return lua
    }

    private func install(in lua: LuaRuntime, _ stop: LuaStop?, _ seen: Seen) {
        func seconds(_ rt: LuaRuntime) -> UInt32 { UInt32(clamping: rt.integerArgument(1) ?? 0) }
        lua.register("halt") { _ in stop?.stop(); return 0 }
        lua.register("note") { rt in seen.lines.append(rt.stringArgument(1) ?? "none"); return 0 }
        lua.register("late") { rt in rt.advanceClock(seconds: seconds(rt)); return 0 }
        lua.register("asks") { rt in
            rt.beginWait()
            rt.advanceClock(seconds: seconds(rt))
            rt.endWait()
            return 0
        }
        lua.register("asksTwice") { rt in
            rt.beginWait()
            rt.beginWait()
            rt.endWait()
            rt.advanceClock(seconds: seconds(rt))
            rt.endWait()
            rt.endWait()   // one too many: does nothing
            return 0
        }
        lua.register("leavesOpen") { rt in rt.beginWait(); rt.advanceClock(seconds: seconds(rt)); return 0 }
        lua.register("reenter") { rt in
            let got: String
            do { got = try rt.callGlobal(rt.stringArgument(1) ?? "", limit: .zero) ?? "nil" } catch { got = "threw \(error)" }
            seen.lines.append(got)
            rt.push(got)
            return 1
        }
    }

    /// Calls `name`: its result, or "threw <error>". The main thread's stack is at rest before and after.
    private func call(_ lua: LuaRuntime, _ name: String, limit: Duration? = nil, _ note: String = "",
                      file: StaticString = #filePath, line: UInt = #line) -> String {
        XCTAssertEqual(lua.mainStackHeight, 0, "stack before \(name) \(note)", file: file, line: line)
        let got: String
        do { got = try lua.callGlobal(name, limit: limit) ?? "nil" } catch { got = "threw \(error)" }
        XCTAssertEqual(lua.mainStackHeight, 0, "stack after \(name) \(note)", file: file, line: line)
        return got
    }

    private static let stopped = "threw stopped", timeLimit = "threw timeLimit"
    private static let spent = "threw runtime(\"execution budget exceeded\")"

    // MARK: - Stop from another thread

    /// Scripts that never end by themselves: only the largest budget there is would end them, after a minute or so.
    private static let endless: [(String, String)] = [
        ("loop", "while true do end"),
        ("loop inside pcall", "pcall(function() while true do end end)"),
        ("a loop that catches", "while true do pcall(function() while true do end end) end"),
        ("loop inside xpcall", "xpcall(function() while true do end end, function() while true do end end)"),
        ("coroutine.wrap", "coroutine.wrap(function() while true do end end)()"),
        ("resumed again and again", "while true do coroutine.resume(coroutine.create(function() while true do end end)) end"),
        ("metamethod", "local t = setmetatable({}, {__index = function() while true do end end}) local _ = t.x"),
        ("sort with an order of its own", "table.sort({3, 2, 1}, function() while true do end end)"),
        ("one long search", "local _ = (('a'):rep(20000)):find('.-.-.-.-.-b')"),
    ]

    func testAnotherThreadStopsAScriptThatNeverEnds() throws {
        for (name, body) in Self.endless {
            let stop = LuaStop(), began = DispatchSemaphore(value: 0), given = DispatchSemaphore(value: 0)
            let lua = try LuaRuntime(maxInstructions: .max, stop: stop)
            lua.register("began") { _ in began.signal(); return 0 }
            try lua.run("function f() began() \(body) return 'returned' end function fine() return 'fine' end")
            Thread.detachNewThread { began.wait(); stop.stop(); given.signal() }
            XCTAssertEqual(call(lua, "f", name), Self.stopped, name)
            XCTAssertEqual(given.wait(timeout: .now() + 60), .success, name)
            stop.clear()
            XCTAssertEqual(call(lua, "fine", name), "fine", name)
        }
    }

    func testEightThreadsStopAtOnce() throws {
        let stop = LuaStop(), began = DispatchSemaphore(value: 0), all = DispatchGroup()
        let lua = try LuaRuntime(maxInstructions: .max, stop: stop)
        lua.register("began") { _ in for _ in 0..<8 { began.signal() }; return 0 }
        try lua.run("function f() began() while true do end end function fine() return 'fine' end")
        for _ in 0..<8 {
            all.enter()
            Thread.detachNewThread { began.wait(); for _ in 0..<1_000 { stop.stop() }; all.leave() }
        }
        XCTAssertEqual(call(lua, "f"), Self.stopped)
        XCTAssertEqual(all.wait(timeout: .now() + 60), .success)
        XCTAssertEqual(call(lua, "fine"), Self.stopped, "not cleared yet")
        stop.clear()
        XCTAssertEqual(call(lua, "fine"), "fine")
    }

    // MARK: - No script catches it

    /// Each body gives the stop from a host function and would then count `n` up: not one step of that may run.
    private static let catching: [(String, String)] = [
        ("nothing", "halt() for i = 1, 20000 do n = n + 1 end"),
        ("pcall", "pcall(halt) for i = 1, 20000 do n = n + 1 end"),
        ("pcall around a function", "pcall(function() halt() end) for i = 1, 20000 do n = n + 1 end"),
        ("a handler", "xpcall(halt, function() for i = 1, 20000 do n = n + 1 end end)"),
        ("a close handler", """
            pcall(function()
              local x <close> = setmetatable({}, {__close = function() for i = 1, 20000 do n = n + 1 end end})
              halt()
            end)
            """),
        ("coroutine.wrap", "pcall(coroutine.wrap(function() halt() end)) for i = 1, 20000 do n = n + 1 end"),
        ("coroutine.resume", "coroutine.resume(coroutine.create(halt)) for i = 1, 20000 do n = n + 1 end"),
        ("inside a coroutine", "coroutine.wrap(function() pcall(halt) for i = 1, 20000 do n = n + 1 end end)()"),
        ("another host function", "pcall(halt) note('ran') n = n + 1"),
    ]

    func testNoScriptCatchesAStop() throws {
        for (name, body) in Self.catching {
            let stop = LuaStop(), seen = Seen()
            let lua = try runtime(stop, seen, "function f() n = 0 \(body) return 'returned' end")
            XCTAssertEqual(call(lua, "f", name), Self.stopped, name)
            stop.clear()
            XCTAssertEqual(call(lua, "count", name), "0", name)
            XCTAssertEqual(seen.lines, [], name)
        }
    }

    func testAStopHasItsOwnWordsAndABudgetKeepsItsOwn() throws {
        let stop = LuaStop()
        let lua = try runtime(stop, Seen(), "function f() halt() end function spin() for i = 1, 3000000 do end end")
        XCTAssertThrowsError(try lua.callGlobal("f")) { XCTAssertEqual($0 as? LuaError, .stopped) }
        stop.clear()
        XCTAssertThrowsError(try lua.callGlobal("spin", limit: .seconds(3_600))) {
            XCTAssertEqual($0 as? LuaError, .runtime("execution budget exceeded"))
        }
    }

    // MARK: - Which call a stop belongs to

    func testAStopBeforeTheStartRefusesEveryCallUntilItIsCleared() throws {
        let stop = LuaStop(), seen = Seen()
        let lua = try runtime(stop, seen, "function f() note('ran') return 'ran' end")
        stop.stop()
        stop.stop()
        XCTAssertEqual(call(lua, "f"), Self.stopped)
        XCTAssertEqual(call(lua, "f"), Self.stopped)
        XCTAssertThrowsError(try lua.run("note('ran')")) { XCTAssertEqual($0 as? LuaError, .stopped) }
        XCTAssertEqual(seen.lines, [])
        XCTAssertEqual(lua.mainStackHeight, 0)
        stop.clear()
        XCTAssertEqual(call(lua, "f"), "ran")
        XCTAssertNoThrow(try lua.run("note('again')"))
        XCTAssertEqual(seen.lines, ["ran", "again"])
    }

    func testAStopAfterTheEndThenANewCall() throws {
        let stop = LuaStop()
        let lua = try runtime(stop, Seen(), "function f() halt() end")
        XCTAssertEqual(call(lua, "fine"), "fine")
        stop.stop()
        stop.clear()
        XCTAssertEqual(call(lua, "fine"), "fine")
        XCTAssertEqual(call(lua, "f"), Self.stopped)
        stop.stop()
        stop.clear()
        XCTAssertFalse(stop.isStopped)
        XCTAssertEqual(call(lua, "fine"), "fine")
    }

    func testTheHandleAndTheRuntimeMayGoInEitherOrder() throws {
        let stop = LuaStop(), given = DispatchSemaphore(value: 0)
        var lua: LuaRuntime? = try runtime(stop, Seen(), "")
        weak var gone = lua
        lua = nil
        XCTAssertTrue(gone == nil)
        Thread.detachNewThread { stop.stop(); given.signal() }
        XCTAssertEqual(given.wait(timeout: .now() + 60), .success)
        XCTAssertTrue(stop.isStopped)

        var handle: LuaStop? = LuaStop()
        weak var kept = handle
        var second: LuaRuntime? = try LuaRuntime(stop: handle)
        handle = nil
        XCTAssertFalse(kept == nil, "the runtime reads the flag, so it keeps the handle")
        XCTAssertNoThrow(try second?.run("for i = 1, 50000 do end"))
        second = nil
        XCTAssertTrue(kept == nil)
    }

    func testAStopReachesANestedCallAndTheCallAroundIt() throws {
        let stop = LuaStop(), seen = Seen()
        let lua = try runtime(stop, seen, """
            function inner() pcall(halt) n = n + 1 return 'inner' end
            function f() n = 0 reenter('inner') n = n + 1 return 'returned' end
            function late() halt() end
            function g() pcall(reenter, 'fine') return 'outer' end
            """)
        XCTAssertEqual(call(lua, "g"), "outer", "a nested call's own limit (zero here) is unused")
        XCTAssertEqual(call(lua, "f"), Self.stopped)
        XCTAssertEqual(seen.lines, ["fine", Self.stopped])
        stop.clear()
        XCTAssertEqual(call(lua, "count"), "0")
    }

    func testStopAndClockOutliveAReset() throws {
        let stop = LuaStop()
        let lua = try runtime(stop, Seen(), "function f() halt() end")
        XCTAssertEqual(call(lua, "f"), Self.stopped)
        try lua.reset()
        XCTAssertThrowsError(try lua.run("x = 1")) { XCTAssertEqual($0 as? LuaError, .stopped) }
        stop.clear()
        try lua.run("function f() halt() end function slow() late(61) end function fine() return 'fine' end")
        XCTAssertEqual(call(lua, "f"), Self.stopped)
        stop.clear()
        XCTAssertEqual(call(lua, "slow", limit: .seconds(60)), Self.timeLimit)
        XCTAssertEqual(call(lua, "fine", limit: .seconds(3_600)), "fine")
    }

    /// 400 stopped calls, each holding 64 KiB when it is ended, 25 MiB in all: what they held is collected as usual.
    func testStoppedCallsLeaveNoMemoryBehind() throws {
        let stop = LuaStop()
        let lua = try runtime(stop, Seen(), "function f() local s = ('x'):rep(65536) halt() return s end")
        let before = lua.memoryInUse
        for _ in 0..<400 {
            XCTAssertThrowsError(try lua.callGlobal("f")) { XCTAssertEqual($0 as? LuaError, .stopped) }
            stop.clear()
        }
        XCTAssertEqual(lua.mainStackHeight, 0)
        XCTAssertLessThan(lua.memoryInUse, before + (2 << 20))
        XCTAssertEqual(call(lua, "fine"), "fine")
    }

    // MARK: - The budget is the same while a call is watched

    func testAWatchedCallIsEndedByItsBudgetAtTheSameInstruction() throws {
        let script = """
            function main() n = 0 while true do n = n + 1 end end
            function inco() n = 0 coroutine.wrap(function() while true do n = n + 1 end end)() end
            """
        let plain = try runtime(nil, Seen(), budget: 123_457, script), watched = try runtime(LuaStop(), Seen(), budget: 123_457, script)
        for name in ["main", "inco"] {
            XCTAssertEqual(call(plain, name), Self.spent, name)
            XCTAssertEqual(call(watched, name, limit: .seconds(3_600)), Self.spent, name)
            let n = call(plain, "count")
            XCTAssertGreaterThan(Int(n) ?? 0, 30_000, name)
            XCTAssertEqual(call(watched, "count"), n, name)
        }
    }

    /// Library work is looked at in steps too; the whole of its limit stays.
    func testAWatchedCallKeepsItsLimitOfLibraryWork() throws {
        // Budget 100,000: 5,000,000 units; one entry of string.rep costs two.
        let script = "function under() string.rep('', 2400000) return 'ran' end function over() string.rep('', 2600000) return 'ran' end"
        for lua in [try runtime(nil, Seen(), script), try runtime(LuaStop(), Seen(), script)] {
            XCTAssertEqual(call(lua, "under"), "ran")
            XCTAssertEqual(call(lua, "over"), Self.spent)
        }
    }

    /// A coroutine keeps the hook of the call that made it: resumed in a call that is watched otherwise, it follows that one.
    func testACoroutineFollowsTheCallThatResumesIt() throws {
        let lua = try runtime(nil, Seen(), budget: 1_000_000, """
            function make() co = coroutine.create(function() while true do
              for i = 1, 50000 do end
              if slow then late(61) n = n + 1 end
              coroutine.yield('ok')
            end end) return 'made' end
            function step() local _, v = coroutine.resume(co) return tostring(v) end
            function stepLate() n = 0 slow = true return step() end
            """)
        XCTAssertEqual(call(lua, "make", limit: .seconds(60)), "made")
        XCTAssertEqual(call(lua, "step"), "ok", "made in a call with a limit, resumed without one")
        XCTAssertEqual(call(lua, "make"), "made")
        XCTAssertEqual(call(lua, "step", limit: .seconds(60)), "ok")
        XCTAssertEqual(call(lua, "stepLate", limit: .seconds(60)), Self.timeLimit, "made without a limit")
        XCTAssertEqual(call(lua, "count"), "0")
    }

    // MARK: - Clock

    /// Ten million turns take longer than 5 ms anywhere, and end by themselves when the limit is not heard.
    func testALoopEndsAtItsLimit() throws {
        let loop = "for i = 1, 10000000 do end"
        for body in [loop, "for k = 1, 3 do pcall(function() \(loop) end) end", "coroutine.wrap(function() \(loop) end)()"] {
            let lua = try runtime(nil, Seen(), budget: .max, "function f() \(body) return 'returned' end")
            XCTAssertEqual(call(lua, "f", limit: .milliseconds(5)), Self.timeLimit, body)
            XCTAssertEqual(call(lua, "fine"), "fine", body)
        }
    }

    func testTimeInAHostFunctionCounts() throws {
        let lua = try runtime(nil, Seen(), "function f() n = 0 pcall(late, 61) n = n + 1 return 'returned' end")
        XCTAssertEqual(call(lua, "f", limit: .seconds(60)), Self.timeLimit)
        XCTAssertEqual(call(lua, "count"), "0")
        XCTAssertEqual(call(lua, "f"), "returned", "no limit, as before")
        XCTAssertEqual(call(lua, "f", limit: .seconds(3_600)), "returned", "each call has its own clock")
    }

    func testWaitingDoesNotCount() throws {
        let lua = try runtime(nil, Seen(), """
            function once() asks(61) asks(61) return 'once' end
            function nested() asksTwice(61) return 'nested' end
            function open() leavesOpen(61) return 'open' end
            function openThenLate() leavesOpen(61) late(61) return 'returned' end
            function askThenLate() asks(61) late(61) return 'returned' end
            """)
        for name in ["once", "nested", "open"] { XCTAssertEqual(call(lua, name, limit: .seconds(60)), name) }
        for name in ["openThenLate", "askThenLate"] {
            XCTAssertEqual(call(lua, name, limit: .seconds(60)), Self.timeLimit, name)
        }
        XCTAssertEqual(call(lua, "once"), "once", "without a limit a wait does nothing")
    }

    func testTheClockOfTheOuterCallHoldsForANestedOne() throws {
        let seen = Seen()
        let lua = try runtime(nil, seen, """
            function inner() late(61) return 'inner' end
            function f() pcall(reenter, 'inner') return 'returned' end
            """)
        XCTAssertEqual(call(lua, "f", limit: .seconds(60)), Self.timeLimit)
        XCTAssertEqual(seen.lines, [Self.timeLimit])
    }

    func testLimitsAtTheEdges() throws {
        let seen = Seen()
        let lua = try runtime(nil, seen, "function f() note('ran') return 'ran' end")
        for limit in [Duration.zero, .seconds(-1), .nanoseconds(-1), Duration(secondsComponent: .min, attosecondsComponent: 0)] {
            XCTAssertEqual(call(lua, "f", limit: limit), Self.timeLimit, "\(limit)")
        }
        XCTAssertThrowsError(try lua.run("note('ran')", limit: .zero)) { XCTAssertEqual($0 as? LuaError, .timeLimit) }
        XCTAssertEqual(seen.lines, [])
        XCTAssertEqual(call(lua, "f", limit: .seconds(Int64.max)), "ran")
        XCTAssertEqual(call(lua, "f", limit: .seconds(18_446_744_073)), "ran", "just under 2^64 ns")
    }
}
