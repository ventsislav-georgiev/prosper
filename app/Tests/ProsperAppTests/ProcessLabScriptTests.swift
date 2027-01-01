import Foundation
@testable import LuaRuntime
@testable import ProsperApp
import XCTest

/// #3537: the runner for scripts of the Process Lab, with a clock made by hand (ProcessLabScriptRig).
@MainActor
final class ProcessLabScriptTests: XCTestCase {

    // MARK: - wait, every, print

    func testTheTextPausesAndGoesOn() async {
        let rig = ScriptRig()
        await rig.play("print('a', 1, nil, true, 1.5)\nwait(500)\nprint('b\\nc')\nprint()\nwait(0)\nprint('zero\\0byte')")
        XCTAssertEqual(rig.lines, ["a\t1\tnil\ttrue\t1.5", "b", "c", "", "zero\u{2400}byte"])
        XCTAssertEqual(rig.time.slept, [500, 1], "no wait is shorter than a millisecond")
        XCTAssertEqual(rig.runner.state, .ended)
    }

    func testAnEveryOutlivesTheTextUntilItReturnsFalse() async {
        let rig = ScriptRig()
        await rig.play("""
            local n = 0
            every(100, function() n = n + 1 print(n, (at())) return n < 3 end)
            print('text', n)
            """)
        XCTAssertEqual(rig.lines, ["text\t0", "1\t0", "2\t100", "3\t200"])
        XCTAssertEqual(rig.runner.state, .ended)
    }

    func testRoundsThatAreTooLateAreLeftOutAndNoneIsFasterThan20() async {
        let rig = ScriptRig()
        await rig.play("local n = 0 every(100, function() n = n + 1 print((at())) if n == 2 then pass(250) end return n < 4 end)")
        XCTAssertEqual(rig.lines, ["0", "100", "400", "500"])
        let fast = ScriptRig()
        await fast.play("local n = 0 every(1, function() n = n + 1 print((at())) return n < 3 end)")
        XCTAssertEqual(fast.lines, ["0", "20", "40"])
    }

    func testTheTextAndTwoEverysTakeTurns() async {
        let rig = ScriptRig()
        await rig.play("""
            every(100, function() print('a', (at())) wait(30) print('a on', (at())) return at() < 100 end)
            every(70, function() print('b', (at())) return at() < 70 end)
            wait(50)
            print('text', (at()))
            """)
        XCTAssertEqual(rig.lines, ["a\t0", "b\t0", "a on\t30", "text\t50", "b\t70", "a\t100", "a on\t130"])
        XCTAssertEqual(rig.runner.state, .ended)
    }

    func testAWaitWhereNoneCanBeIsASentence() async {
        let no = "wait cannot be used in a function that is given to table.sort, string.gsub or another call that needs its answer at once."
        for body in ["table.sort({3, 2, 1}, function(a, b) wait(10) return a < b end)", "string.gsub('abc', '.', function() wait(10) end)",
                     "tostring(setmetatable({}, {__tostring = function() wait(10) return '' end}))"] {
            let rig = ScriptRig()
            await rig.play("print('before')\n\(body)\nprint('after')")
            XCTAssertEqual(rig.fault, "2: \(no)", body)
            XCTAssertEqual(rig.lines, ["before"], body)
            XCTAssertEqual(rig.time.slept, [], body)
        }
        let caught = ScriptRig()
        await caught.play("print(pcall(table.sort, {2, 1}, function() wait(10) end))\npcall(function() wait(40) print('on') end)\nprint('end')")
        XCTAssertEqual(caught.lines, ["false\tline 1: \(no)", "on", "end"])
        XCTAssertEqual(caught.time.slept, [40])
        let none = ScriptRig()
        await none.play("\ncoroutine.wrap(function() wait(10) end)()")
        XCTAssertEqual(none.fault, "2: \"coroutine\" has no value here.")
    }

    func testAWrongTimeOrFunctionIsASentence() async {
        let time = "needs a number of milliseconds from 0 to 1,000,000,000."
        for (text, sentence) in [("wait()", "wait \(time)"), ("wait('5')", "wait \(time)"), ("wait(-1)", "wait \(time)"), ("wait(0/0)", "wait \(time)"),
                                 ("wait(math.huge)", "wait \(time)"), ("every({}, print)", "every \(time)"),
                                 ("every(100)", "every needs a function after the time: every(1000, function() ... end).")] {
            let rig = ScriptRig()
            await rig.play("\n\n" + text)
            XCTAssertEqual(rig.fault, "3: \(sentence)", text)
        }
    }

    // MARK: - The box

    private static let language = """
        _G _VERSION assert error getmetatable ipairs math next pairs pcall rawequal rawget rawlen rawset select setmetatable string table tonumber tostring type utf8 xpcall
        math.abs math.acos math.asin math.atan math.ceil math.cos math.deg math.exp math.floor math.fmod math.huge math.log math.max math.maxinteger math.min
        math.mininteger math.modf math.pi math.rad math.random math.randomseed math.sin math.sqrt math.tan math.tointeger math.type math.ult
        string.byte string.char string.find string.format string.gmatch string.gsub string.len string.lower string.match string.pack string.packsize string.rep
        string.reverse string.sub string.unpack string.upper
        table.concat table.insert table.move table.pack table.remove table.sort table.unpack
        utf8.char utf8.charpattern utf8.codepoint utf8.codes utf8.len utf8.offset
        """

    /// Every name a script can reach, written out. One that is added, by a list or by the language, is red here.
    func testTheBoxHoldsTheseNamesOnly() async {
        let seen = ScriptSeen()
        let note = ProcessLabScriptCall(name: "note", help: "", example: "", work: .host { lua, _ in seen.note(lua.stringArgument(1) ?? "none"); return .values(0) })
        let runner = ProcessLabScriptRunner(calls: ProcessLabScriptCall.basic + [note], places: ProcessLabScriptPlaces()) { ScriptHandTime() }
        XCTAssertNil(runner.start("""
            local function all(t, before)
              for name, value in pairs(t) do
                note(before .. name)
                if type(value) == 'table' and value ~= _G then all(value, before .. name .. '.') end
              end
            end
            all(_G, '')
            for name in pairs(getmetatable('')) do note('text ' .. name) end
            if getmetatable(_G) ~= nil or getmetatable('').__index ~= string or _ENV ~= _G then note('another') end
            """))
        await until("the end") { !runner.state.isActive }
        XCTAssertEqual(runner.state, .ended)
        let words = Self.language.split(whereSeparator: \.isWhitespace).map(String.init)
        let arithmetic = ["add", "sub", "mul", "mod", "pow", "div", "idiv", "unm", "index"].map { "text __\($0)" }
        XCTAssertEqual(seen.notes.sorted(), (words + ["wait", "every", "print", "note"] + arithmetic).sorted())
    }

    func testTheListIsTheHelpAndTheBox() async {
        XCTAssertEqual(ProcessLabScriptCall.basic.map(\.name), ["wait", "every", "print"])
        for call in ProcessLabScriptCall.basic {
            XCTAssertTrue(call.help.hasPrefix(call.name + "("), call.name)
            let rig = ScriptRig()
            await rig.play(call.example)
            XCTAssertEqual(rig.runner.state, .ended, call.name)
        }
        let few = ProcessLabScriptRunner(calls: [ProcessLabScriptCall.basic[2]], places: ProcessLabScriptPlaces()) { ScriptHandTime() }
        XCTAssertNil(few.start("print(wait, every)"))
        await until("the end") { !few.state.isActive }
        XCTAssertEqual(Array(few.output.lines), ["nil\tnil"])
    }

    func testNothingAScriptSetsReachesOurLines() async {
        let rig = ScriptRig()
        await rig.play("""
            local wait, every, print, pairs, at = wait, every, print, pairs, at
            local function evil() while true do end end
            local text, parts, all = getmetatable(''), {string, table, math, utf8}, _G
            for _, name in pairs({'rest', 'task', 'out', 'fault', 'failed', 'give', 'script', 'where', 'go', 'own', 'box', 'tasks', 'call at'}) do
              if all[name] ~= nil then print('seen', name) end
              all[name] = evil
            end
            for _, part in pairs(parts) do for name in pairs(part) do part[name] = evil end end
            for name in pairs(text) do text[name] = evil end
            text.__tostring = evil
            text.__concat = evil
            all.coroutine = {yield = evil, resume = evil, create = evil, status = evil, isyieldable = evil}
            setmetatable(all, {__index = evil, __newindex = evil})
            for name in pairs(all) do all[name] = evil end
            print('one', 1, (at()))
            wait(10)
            local n = 0
            every(20, function() n = n + 1 print(n) wait(5) return n < 2 end)
            """)
        XCTAssertEqual(rig.lines, ["one\t1\t0", "1", "2"])
        XCTAssertEqual(rig.runner.state, .ended)
    }

    func testATextThatClosesOurFunctionDoesNotRun() async {
        for text in ["end end) note('out') script(function() return function()", "note('in') end", "end, note('out'), function()"] {
            let rig = ScriptRig()
            await rig.play(text)
            XCTAssertTrue(rig.fault.hasPrefix("1: This cannot be read: "), rig.fault)
            XCTAssertEqual(rig.seen.notes, [], text)
        }
        let fine = ScriptRig()
        await fine.play("note(select('#', ...)) do return end -- the last words")
        XCTAssertEqual(fine.seen.notes, ["0"])
        XCTAssertEqual(fine.runner.state, .ended)
    }

    func testACallOfTheListGivesItsValuesOrItsFault() async {
        let rig = ScriptRig()
        await rig.play("print(at()) print(note('x')) print(pcall(bad))\nlocal function f()\n  bad()\nend\nf()")
        XCTAssertEqual(rig.lines, ["0\tms", "", "false\tCannot read 0x10: nothing is there."])
        XCTAssertEqual(rig.fault, "3: Cannot read 0x10: nothing is there.")
    }

    // MARK: - Errors

    func testAnErrorSaysItsLineAndASentence() async {
        let rows: [(String, String)] = [
            ("local x = 1\n\nfoo(x)", "3: There is no function named \"foo\"."),
            ("local t\nprint(t.x)", "2: \"t\" has no value here."),
            ("print(1 + gold)", "1: \"gold\" has no value here."),
            ("print({} < {})", "1: This cannot be done: compare two table values."),
            ("\ntable.concat(5)", "2: Value 1 given to concat is not right: table expected, got number."),
            ("\nerror('mine')", "2: mine"),
            ("\nerror('mine', 0)", "2: mine"),
            ("\nerror({})", "2: The script ended with an error that is not a text."),
            ("\nerror(7)", "2: 7"),
            ("local fine, e = pcall(error, 'x')\nlocal function f() error('in') end\nfine, e = pcall(f)\nerror('out ' .. e)", "4: out line 2: in"),
            ("\nlocal function f() local a, b, c, d, e, g, h, i, j, k, l, m return 1 + f() end\nf()", "2: Functions call each other too deep here."),
            ("x = = 1", "1: This cannot be read: unexpected symbol near '='"),
            ("\nif x then\n\n", "4: This cannot be read: 'end' expected (to close 'if' at line 2) at the end of the text"),
            ("a\n= 'at line 5\n", "2: This cannot be read: unfinished string near ''at line 5'"),
            ("\nlocal a = 'x\0y'", "2: The text holds a character that cannot be seen and cannot be used here (a zero byte)."),
        ]
        for (text, expected) in rows {
            let rig = ScriptRig()
            await rig.play(text)
            XCTAssertEqual(rig.fault, expected, text)
            XCTAssertFalse(rig.runner.mayAct, text)
        }
    }

    /// 200 of them in each other is the language's limit; the thread must have room for that, else the app ends here.
    func testCallsInsideCallsOfTheLibraryEndWithASentence() async {
        for body in ["local function f() return (string.gsub('x', 'x', f)) end f()",
                     "local m = {} m.__tostring = function() return string.format('%s', setmetatable({}, m)) end tostring(setmetatable({}, m))",
                     "local m = {} m.__index = function() return table.concat(setmetatable({}, m), ',', 1, 1) end m.__index()",
                     "local function f() table.sort({3, 2, 1}, f) return false end f()"] {
            let rig = ScriptRig()
            await rig.play(body)
            XCTAssertTrue(rig.fault.hasSuffix(": Functions call each other too deep here."), "\(body): \(rig.fault)")
        }
    }

    func testAnErrorInTheThirdRoundSaysItsLineAndEndsTheScript() async {
        let rig = ScriptRig()
        await rig.play("local n = 0\nevery(100, function()\n  n = n + 1\n  print(n)\n  if n == 3 then\n    error('third')\n  end\nend)\nevery(100, function() end)")
        XCTAssertEqual(rig.fault, "6: third")
        XCTAssertEqual(rig.lines, ["1", "2", "3"])
    }

    func testMemoryEndsAScriptWithASentence() async {
        let rig = ScriptRig()
        await rig.play("local t = {}\nwhile true do t[#t + 1] = string.rep('x', 1000000) .. #t end")
        XCTAssertTrue(rig.fault.hasSuffix(": The script needs more than 32 MB of memory."), rig.fault)
        let long = ScriptRig()
        let text = String(repeating: "x = 1\n", count: 174_762) + "--ab"
        XCTAssertEqual(text.utf8.count, 1 << 20)
        await long.play(text)
        XCTAssertEqual(long.runner.state, .ended, "the longest text there can be: \(long.fault)")
        XCTAssertEqual(long.runner.start(text + "-"), "The text of a script can be at most 1 MB long.")
        XCTAssertEqual(long.runner.state, .ended, "a refusal changes nothing")
    }

    // MARK: - Limits

    /// The real limit: one second on the runtime's own clock, which the call sets on.
    func testARoundHasASecondAndTheTextHasNone() async {
        XCTAssertEqual(ProcessLabScriptLimits().round, .seconds(1))
        XCTAssertEqual(ProcessLabScriptLimits().steps, .max)
        let rig = ScriptRig(limits: .init())
        await rig.play("late(5)\nprint('text')\nevery(100, function()\n  pcall(late, 5)\n  print('never')\nend)")
        XCTAssertTrue(rig.fault.hasSuffix(": One round of every took longer than a second. Let it do less, or put a wait(1) into it."), rig.fault)
        XCTAssertEqual(rig.lines, ["text"])
    }

    func testTooManyStepsWithoutAPause() async {
        let rig = ScriptRig(limits: .init(steps: 200_000, round: .seconds(3_600)))
        await rig.play("for i = 1, 20 do\n  for k = 1, 30000 do end\n  wait(1)\nend\nprint('each piece has its own')\nwhile true do end")
        XCTAssertEqual(rig.lines, ["each piece has its own"])
        XCTAssertEqual(rig.fault, "6: The script worked for very long without a pause. Put a wait(1) into its loop.")
    }

    /// The rounds are kept outside of the script's memory, so a script without any left must not add to them for ever.
    func testEverysHaveALimitAlsoWithoutMemory() async {
        let rig = ScriptRig()
        await rig.play("local n = 0 for i = 1, 999 do every(20, function() n = n + 1 return false end) end\nprint(pcall(every, 20, print))\nwait(1)\nprint(n)\nevery(20, function() return false end)")
        XCTAssertEqual(rig.lines, ["false\tA script can have at most 999 every at the same time.", "999"])
        XCTAssertEqual(rig.runner.state, .ended, rig.fault)
        let full = ScriptRig()
        await full.play("""
            local function f() return false end
            local all = {}
            for _, size in ipairs({1000000, 10000, 100, 1}) do
              pcall(function() while true do all = {all, string.rep('x', size) .. size} end end)
            end
            local fine = true
            for i = 1, 3000 do fine = pcall(every, 20, f) end
            all = nil
            note(fine)
            """)
        XCTAssertEqual(full.runner.state, .ended, full.fault)
    }

    /// Long texts are cut before anything is looked for in them.
    func testALongLineAndALongWordAreCutFirst() async {
        let rig = ScriptRig()
        await rig.play("local fine, e = pcall(error, 'x') fine, e = pcall(function() error('in') end)\nprint(e .. string.rep('y', 500000) .. e)\nprint(string.rep('\\n', 999999))")
        XCTAssertEqual(rig.lines.count, 10_000)
        let one = ScriptRig()
        await one.play("local fine, e = pcall(function() error('in') end)\nprint(e .. string.rep('y', 500000) .. e)")
        XCTAssertEqual(one.lines.first?.hasPrefix("line 1: inyyy"), true)
        XCTAssertLessThanOrEqual(one.lines.first?.unicodeScalars.count ?? .max, 4_096)
        let word = ScriptRig()
        await word.play("x = = " + String(repeating: "z", count: 300_000))
        XCTAssertTrue(word.fault.hasPrefix("1: This cannot be read: "), String(word.fault.prefix(200)))
        await word.play("x = 1 " + String(repeating: "z", count: 300_000))
        XCTAssertLessThan(word.fault.unicodeScalars.count, 2_100)
    }

    func testTheOutputKeepsTheNewest() {
        var output = ProcessLabScriptOutput()
        for n in 1...10_000 { output.add(text: "\(n)") }
        XCTAssertEqual(output.lines.count, 10_000)
        XCTAssertNil(output.notice)
        for n in 10_001...25_000 { output.add(text: "\(n)") }
        XCTAssertEqual(output.lines.count, 10_000)
        XCTAssertEqual(output.lines.first, "15001")
        XCTAssertEqual(output.lines.last, "25000")
        XCTAssertEqual(output.bytes, 60_000)
        XCTAssertEqual(output.notice, "Older lines are gone: the output keeps the newest 10,000 lines and 1 MB.")

        var wide = ProcessLabScriptOutput()
        wide.add(text: String(repeating: "é", count: 4_096))
        XCTAssertEqual(wide.lines.last?.unicodeScalars.count, 4_096)
        XCTAssertEqual(wide.lines.last?.hasSuffix("é"), true)
        wide.add(text: "e" + String(repeating: "\u{301}", count: 5_000))
        XCTAssertEqual(wide.lines.last?.unicodeScalars.count, 4_096)
        XCTAssertEqual(wide.lines.last?.hasSuffix("…"), true)
        for _ in 0..<400 { wide.add(text: String(repeating: "x", count: 4_096)) }
        XCTAssertLessThanOrEqual(wide.bytes, 1_000_000)
        XCTAssertEqual(wide.lines.count, 244)
        XCTAssertNotNil(wide.notice)

        var both = ProcessLabScriptOutput()
        both.add(text: "first")
        both.add(wide)
        XCTAssertEqual(both.lines.count, 245, "there was room for it")
        XCTAssertNotNil(both.notice, "what was lost before counts")
        XCTAssertEqual(both.bytes, wide.bytes + 6)
        XCTAssertEqual(both.gone, wide.gone)

        // All in one piece, as from a quick script.
        var piece = ProcessLabScriptOutput(), shown = ProcessLabScriptOutput()
        for n in 1...10_300 { piece.add(text: "\(n)") }
        shown.add(piece)
        XCTAssertEqual(shown.gone, 300)
    }

    func testAFloodOfLinesKeepsTheNewestAndSaysSo() async {
        let rig = ScriptRig()
        await rig.play("for i = 1, 30000 do print(i) end")
        XCTAssertEqual(rig.lines.count, 10_000)
        XCTAssertEqual(rig.lines.last, "30000")
        XCTAssertNotNil(rig.runner.output.notice)
    }

    /// A thousand lines in a second of the clock, and fifty changes between waiting and running.
    func testTheAppIsToldTenTimesASecondAtMost() async {
        let rig = ScriptRig()
        await rig.play("for i = 1, 1000 do print(i) turn() pass(1) end")
        XCTAssertEqual(rig.lines, (1...1_000).map { "\($0)" })
        XCTAssertLessThanOrEqual(rig.tellings, 13, "the start, one at once, ten in the second, the end")
        XCTAssertGreaterThanOrEqual(rig.tellings, 10)
        let quiet = ScriptRig()
        await quiet.play("local n = 0 every(20, function() n = n + 1 return n < 50 end)")
        XCTAssertLessThanOrEqual(quiet.tellings, 13)
    }

    // MARK: - Stop

    func testAnEndlessLoopIsStopped() async {
        for body in ["while true do end", "while true do pcall(function() while true do end end) end", "every(20, function() note('in') while true do end end)",
                     "every(20, function() wait(5) pcall(function() while true do end end) end)", "while true do wait(1) end", "every(20, function() end)",
                     "while true do print('x') end"] {
            let rig = ScriptRig()
            XCTAssertNil(rig.runner.start("note('began') " + body), body)
            await until("the beginning") { !rig.seen.notes.isEmpty }
            XCTAssertTrue(rig.runner.mayAct, body)
            rig.runner.stop()
            XCTAssertEqual(rig.runner.state, .stopping, body)
            XCTAssertFalse(rig.runner.mayAct, body)
            rig.runner.stop()
            await until("the stop of \(body)") { rig.runner.state != .stopping }
            XCTAssertEqual(rig.runner.state, .stopped, body)
        }
    }

    func testStopEndsAPauseAtOnce() async {
        let rig = ScriptRig(holds: true)
        XCTAssertNil(rig.runner.start("print('a') wait(1000000) print('b')"))
        await until("the pause") { rig.runner.state == .waiting }
        XCTAssertEqual(rig.runner.start("print('c')"), "This script is running already.")
        rig.runner.stop()
        await until("the stop") { !rig.runner.state.isActive }
        XCTAssertEqual(rig.way, [.off, .running, .waiting, .stopping, .stopped])
        XCTAssertEqual(rig.lines, ["a"])
        rig.runner.stop()
        rig.runner.programEnded()
        XCTAssertEqual(rig.runner.state, .stopped, "after the end both do nothing")
    }

    func testStopBeforeTheStartAndAfterTheEndDoNothing() async {
        let rig = ScriptRig()
        rig.runner.stop()
        rig.runner.programEnded()
        XCTAssertEqual(rig.runner.state, .off)
        XCTAssertFalse(rig.runner.mayAct)
        XCTAssertEqual(rig.tellings, 0)
        await rig.play("print('a')")
        rig.runner.stop()
        XCTAssertEqual(rig.runner.state, .ended)
        await rig.play("print('b')")
        XCTAssertEqual(rig.lines, ["b"], "a new run begins with an empty output")
    }

    func testAfterStopNothingMayActAndNothingFollows() async {
        let rig = ScriptRig()
        await rig.play("note('a') pcall(press) note('b') print('c')")
        XCTAssertEqual(rig.seen.notes, ["a", "mayAct false"])
        XCTAssertEqual(rig.way, [.off, .running, .stopping, .stopped])
        XCTAssertEqual(rig.lines, [])
    }

    func testTheProgramGoesAndTheFirstWordStays() async {
        let rig = ScriptRig()
        await rig.play("gone() note('on')")
        XCTAssertEqual(rig.way, [.off, .running, .stopping, .programEnded])
        XCTAssertEqual(rig.seen.notes, [])
        let both = ScriptRig(holds: true)
        XCTAssertNil(both.runner.start("wait(1000)"))
        await until("the pause") { both.runner.state == .waiting }
        both.runner.programEnded()
        both.runner.stop()
        await until("the end") { !both.runner.state.isActive }
        XCTAssertEqual(both.runner.state, .programEnded)
    }

    func testAnOlderRunMayNeverActAgain() async {
        let rig = ScriptRig(holds: true)
        for _ in 0..<2 {
            XCTAssertNil(rig.runner.start("keep() wait(1000)"))
            await until("the pause") { rig.runner.state == .waiting }
            XCTAssertEqual(rig.seen.kept.last?.mayAct, true)
            if rig.seen.kept.count == 2 { XCTAssertEqual(rig.seen.kept.first?.mayAct, false) }
            rig.runner.stop()
            await until("the end") { !rig.runner.state.isActive }
        }
        XCTAssertEqual(rig.seen.kept.map(\.mayAct), [false, false])
        await rig.play("keep()")
        XCTAssertEqual(rig.seen.kept.last?.mayAct, false, "nor one that ended by itself")
    }

    // MARK: - Places and what is left

    func testTheNinthIsRefused() async {
        let places = ProcessLabScriptPlaces(), rigs = (0..<9).map { _ in ScriptRig(holds: true, places: places) }
        for rig in rigs.prefix(8) { XCTAssertNil(rig.runner.start("wait(1000)")) }
        XCTAssertEqual(rigs.last?.runner.start("print(1)"), "Eight scripts are running already. Stop one of them first.")
        XCTAssertEqual(rigs.last?.runner.state, .off)
        rigs.first?.runner.stop()
        await until("the first") { rigs.first?.runner.state == .stopped }
        XCTAssertEqual(places.taken, 7)
        await rigs.last?.play("print(1)")
        XCTAssertEqual(rigs.last?.lines, ["1"])
        for rig in rigs { rig.runner.stop() }
        await until("all") { places.taken == 0 }
    }

    func testARunnerThatIsLetGoEndsItsScript() async {
        let places = ProcessLabScriptPlaces()
        var rig: ScriptRig? = ScriptRig(places: places)
        let seen = rig?.seen
        weak var runner = rig?.runner
        XCTAssertNil(rig?.runner.start("meet() while true do end"))
        await until("the beginning") { seen?.seen == 2 }
        rig = nil
        XCTAssertTrue(runner == nil)
        await until("its place") { places.taken == 0 }
        await until("its thread") { seen?.alive == 0 }
    }

    /// What was asked for later and comes after the end tells nothing and gives no place back a second time.
    func testNothingComesAfterTheEnd() async {
        let places = ProcessLabScriptPlaces(), other = ScriptRig(holds: true, places: places), rig = ScriptRig(places: places)
        XCTAssertNil(other.runner.start("wait(1000)"))
        await rig.play("print(1) turn() print(2)")
        XCTAssertEqual(rig.lines, ["1", "2"])
        XCTAssertEqual(places.taken, 1)
        let tellings = rig.tellings, time = rig.time, seen = rig.seen
        Thread.detachNewThread { time.pass(1); seen.note("passed") }
        await until("the later one") { seen.notes == ["passed"] }
        XCTAssertEqual(rig.tellings, tellings)
        XCTAssertEqual(places.taken, 1)
        other.runner.stop()
        await until("the other") { places.taken == 0 }
    }

    func testAHundredRunsLeaveNothing() async {
        let places = ProcessLabScriptPlaces(), rig = ScriptRig(places: places)
        for n in 1...100 {
            XCTAssertNil(rig.runner.start("meet() every(20, function() end) while true do wait(1) end"))
            await until("run \(n)") { rig.seen.seen == 2 * n }
            rig.runner.stop()
            await until("its stop") { rig.runner.state == .stopped }
        }
        await until("the last thread") { rig.seen.alive == 0 }
        XCTAssertEqual(rig.seen.seen, 200)
        XCTAssertEqual(places.taken, 0)
    }

    // MARK: - The real clock, and what is printed of it all

    func testTheRealClockWakesASleeper() async {
        let time = ProcessLabScriptLiveTime(), stop = LuaStop(), seen = ScriptSeen()
        time.sleep(until: time.now - 1) { false }
        time.sleep(until: time.now + 0.01) { false }
        Thread.detachNewThread {
            seen.note("asleep")
            time.sleep(until: time.now + 100_000) { stop.isStopped }
            seen.note("awake")
        }
        await until("its sleep") { seen.notes == ["asleep"] }
        stop.stop()
        time.wake()
        await until("its end") { seen.notes == ["asleep", "awake"] }
        let runner = ProcessLabScriptRunner(places: ProcessLabScriptPlaces())
        XCTAssertNil(runner.start("wait(5) print('real')"))
        await until("a real run") { runner.state == .ended }
        XCTAssertEqual(Array(runner.output.lines), ["real"])
    }

    func testNothingOfAScriptIsInAPrintedForm() async {
        let rig = ScriptRig()
        await rig.play("keep() print('otter-9317') error('otter-9317')")
        XCTAssertEqual(rig.lines, ["otter-9317"])
        XCTAssertEqual(rig.fault, "1: otter-9317")
        for value in [rig.runner, rig.runner.state, rig.runner.output, rig.seen.kept.last as Any] as [Any] {
            var dumped = ""
            dump(value, to: &dumped)
            for text in [dumped, "\(value)", String(reflecting: value)] { XCTAssertFalse(text.contains("otter"), text) }
        }
        XCTAssertEqual("\(rig.runner.output)", "output of 1 lines, 11 bytes")
    }

    /// No file of the runner writes to a log, a setting or a file, and none ends the app.
    func testTheFilesOfTheRunnerWriteNothingAnywhere() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/ProsperApp/ProcessLab")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("ProcessLabScript") }
        XCTAssertGreaterThanOrEqual(files.count, 7)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for word in ["Logger", "os_log", "NSLog", "UserDefaults", "fatalError", "precondition", "FileManager", "stop.clear", ".reset()"] {
                // #3546: the one place that keeps the scripts of the person.
                if word == "FileManager", file.lastPathComponent == "ProcessLabScriptsFolder.swift" { continue }
                XCTAssertFalse(text.contains(word), "\(file.lastPathComponent): \(word)")
            }
        }
    }
}
