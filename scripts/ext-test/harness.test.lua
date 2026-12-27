-- Self-test for the test harness itself (scripts/ext-test/harness.lua) — the
-- highest-risk new code is the hand-rolled JSON codec, so exercise it directly
-- instead of only transitively through the extension tests.
-- Run via scripts/test-extensions.sh (the runner scans this dir too).

local h = require("harness")

-- Recursive equality (h.eq only does ~=); treats h.NULL like any value.
local function deepeq(a, b)
    if a == b then return true end
    if type(a) ~= "table" or type(b) ~= "table" then return false end
    local seen = {}
    for k, v in pairs(a) do
        if not deepeq(v, b[k]) then return false end
        seen[k] = true
    end
    for k in pairs(b) do if not seen[k] then return false end end
    return true
end
local function rt(v, msg) -- round-trip: decode(encode(v)) deep-equals v
    h.eq(deepeq(h.decode(h.encode(v)), v), true, msg)
end

-- ── scalars ──────────────────────────────────────────────────────────────────
h.eq(h.encode(true), "true", "bool true")
h.eq(h.encode(false), "false", "bool false")
h.eq(h.encode(42), "42", "integer")
h.eq(h.encode(0.9), "0.9", "float keeps value")
h.eq(h.encode(150.0), "150", "whole float → integer form")
h.eq(h.encode(0/0), "null", "NaN → null")
h.eq(h.encode(1/0), "null", "inf → null")
h.eq(h.decode("42"), 42, "decode bare integer")
h.eq(h.decode("  -3.5 "), -3.5, "decode negative float w/ whitespace")
h.eq(h.decode(""), nil, "empty string → nil")

-- ── strings + escaping + unicode ─────────────────────────────────────────────
h.eq(h.encode('a"b\\c'), '"a\\"b\\\\c"', "quote + backslash escaped")
h.eq(h.encode("tab\there"), '"tab\\there"', "tab escaped")
rt("plain", "string round-trips")
rt("new\nline\ttab", "control chars round-trip")
h.eq(h.decode('"\\u00e9"'), "é", "unicode escape decodes to UTF-8")
rt("café ☕", "utf-8 literal round-trips")

-- ── nested objects / arrays ──────────────────────────────────────────────────
rt({ a = 1, b = "two", c = true }, "flat object")
rt({ 1, 2, 3 }, "number array")
rt({ { name = "a", tags = { "x", "y" } }, { name = "b", tags = {} } },
   "array of objects with nested array")
rt({ outer = { inner = { deep = { 1, 2 } } } }, "deeply nested")

-- ── JSON null → M.NULL sentinel (the critic's MAJOR): no index shift ─────────
local arr = h.decode("[1,null,3]")
h.eq(#arr, 3, "null occupies its array slot — length preserved")
h.eq(arr[1], 1, "index 1 intact")
h.eq(arr[2], h.NULL, "index 2 is the NULL sentinel, not a shifted value")
h.eq(arr[3], 3, "index 3 did NOT shift down")
h.eq(h.encode(h.NULL), "null", "sentinel re-encodes to null")
h.eq(h.encode({ 1, h.NULL, 3 }), "[1,null,3]", "null round-trips in an array")
local obj = h.decode('{"a":1,"b":null}')
h.eq(obj.b, h.NULL, "object null value kept as sentinel (key not dropped)")

-- ── documented round-trip limits (asserted so they don't silently change) ────
h.eq(h.encode(h.decode("[]")), "{}", "empty array → {} (documented Lua limit)")

-- ── http.get stub models the real host transform ────────────────────────────
do
    local wire = { status = 200, body = h.encode{ result = "ok", n = 7 } }
    local host, env = h.makeHost{ httpResponse = wire }
    local resp, err = host.http.get("https://x/y", { timeout = 1 })
    h.eq(resp.ok, true, "2xx → ok=true")
    h.eq(err, nil, "success has no error")
    h.eq(resp.json.result, "ok", "body decoded into resp.json")
    h.eq(resp.json.n, 7, "nested value decoded")
    h.eq(env.httpArgs.url, "https://x/y", "records the requested url")
    h.eq(env.calls.http, 1, "counts the bridge call")
    -- the caller's fixture must NOT be mutated (real host builds resp fresh)
    h.eq(wire.ok, nil, "fixture table left pristine — no ok leaked back")
    h.eq(wire.json, nil, "fixture table left pristine — no json leaked back")
end
do  -- non-2xx returns the resp plus an error, ok=false, no decode crash
    local host = h.makeHost{ httpResponse = { status = 503 } }
    local resp, err = host.http.get("https://x")
    h.eq(resp.ok, false, "5xx → ok=false")
    h.eq(resp.json, nil, "no body → json nil")
    h.eq(err, "http 503", "carries the status in the error")
end
do  -- nil fixture → total failure (nil, err), matching the real contract
    local host = h.makeHost{}
    local resp, err = host.http.get("https://x")
    h.eq(resp, nil, "no response → nil")
    h.eq(err, "request failed", "error string on total failure")
end

-- ── shell.run stub mirrors the real host.shell.run (ExtensionHostAPI bootstrap) ─
do  -- opts checks: the exact texts the real shim raises (ShellRunnerTests testBadOptsRaiseNamingTheKey)
    local host, env = h.makeHost{ shellOut = "out" }
    local function e(o)
        local ok, err = pcall(host.shell.run, "true", o)
        return ok and "ok" or tostring(err)
    end
    h.eq(table.concat({ e("yes"), e({ keep_runing = true }), e({ keep_running = 1 }),
                        e({ keep_running = false }), e(nil), e(false), e(true), e(1) }, "|"),
         "host.shell.run: opts must be a table, got string"
         .. "|host.shell.run: unknown option 'keep_runing'"
         .. "|host.shell.run: keep_running must be a boolean, got number|ok|ok|ok"
         .. "|host.shell.run: opts must be a table, got boolean"
         .. "|host.shell.run: opts must be a table, got number", "bad opts raise like the host")
    h.eq(env.calls.shell, 3, "a rejected call is not counted: nothing ran")
    h.eq(#env.shellCalls, 3, "a rejected call is not recorded")
    -- level 2: the error names the caller's line, as the real shim does
    local _, err = pcall(function() host.shell.run("x", { timeout = 5 }) end)
    h.eq(err:match("^[^:]*harness%.test%.lua:%d+: host%.shell%.run: unknown option 'timeout'$") ~= nil,
         true, "error blames the calling line: " .. tostring(err))
end
do  -- the record: per call, the command and whether keep_running was set
    local host, env = h.makeHost{ shellOut = "out" }
    host.shell.run("a")
    host.shell.run("b", { keep_running = true })
    host.shell.run("c", { keep_running = false })
    host.shell.run("d", false)
    h.eq(env.calls.shell, 4, "calls.shell still counts every call")
    h.eq(#env.shellCalls, 4, "one record per call")
    local got = {}
    for _, c in ipairs(env.shellCalls) do got[#got + 1] = c.cmd .. "=" .. tostring(c.keep_running) end
    h.eq(table.concat(got, ","), "a=false,b=true,c=false,d=false", "cmd and keep_running recorded")
    h.eq(env.shellCalls[1].timed_out, false, "a normal call did not time out")
    h.eq(env.shellCalls[1].killed, false, "a normal call was not killed")
end
-- "n:out:truncated:type:code" of one host.shell.run answer
local function shape(...)
    local r = table.pack(...)
    local st = r[3] or {}
    return r.n .. ":" .. tostring(r[1]) .. ":" .. tostring(r[2]) .. ":" .. tostring(st.type) .. ":" .. tostring(st.code)
end
do  -- return shape (#1055): a command that ran answers out, true | nil, state; never nil out
    local host = h.makeHost{ shellOut = "out" }
    h.eq(shape(host.shell.run("x")), "3:out:nil:exit:0", "canned output: three values, exit 0")
    host = h.makeHost{ shellOut = "big", shellTruncated = true }
    h.eq(shape(host.shell.run("x")), "3:big:true:exit:0", "canned truncated: true second")
    host = h.makeHost{ shellRouter = function(cmd) return cmd .. "!" end }
    h.eq(shape(host.shell.run("one")), "3:one!:nil:exit:0", "a one-value router keeps working: exit 0")
    host = h.makeHost{ shellRouter = function() return "cut", true end }
    h.eq(shape(host.shell.run("x")), "3:cut:true:exit:0", "router truncated")
    host = h.makeHost{ shellRouter = function() return "x", false, "junk" end }
    h.eq(shape(host.shell.run("x")), "3:x:nil:exit:0", "false truncated is nil; a non-table state is exit 0")
    host = h.makeHost{ shellRouter = function() return nil end }
    h.eq(shape(host.shell.run("x")), "3::nil:exit:0", "the host never answers nil: \"\"")
end
do  -- the state a router or shellExit gives: exit code, signal; a fresh table per call
    local host = h.makeHost{ shellRouter = function(cmd)
        if cmd == "fail" then return "boom", nil, { type = "exit", code = 3 } end
        if cmd == "killed" then return "", nil, { type = "signal", code = 9 } end
        return "ok"
    end }
    h.eq(shape(host.shell.run("fail")), "3:boom:nil:exit:3", "non-zero exit")
    h.eq(shape(host.shell.run("killed")), "3::nil:signal:9", "signal")
    h.eq(shape(host.shell.run("fine")), "3:ok:nil:exit:0", "default exit 0")
    host = h.makeHost{ shellOut = "x", shellExit = { type = "exit", code = 1 } }
    local _, _, a = host.shell.run("x")
    a.code = 99
    h.eq(shape(host.shell.run("x")), "3:x:nil:exit:1", "canned shellExit; a caller's edit does not leak")
end
do  -- h.TIMEOUT: "", nil, timeout | running like the host, recorded, killed unless keep_running
    local host, env = h.makeHost{ shellRouter = function() return h.TIMEOUT end }
    h.eq(shape(host.shell.run("slow")), "3::nil:timeout:nil", "timeout: empty, state timeout, no code")
    h.eq(shape(host.shell.run("slow", { keep_running = true })), "3::nil:running:nil",
         "keep_running timeout: state running, no code")
    local a, b = env.shellCalls[1], env.shellCalls[2]
    h.eq(tostring(a.timed_out) .. "," .. tostring(a.killed), "true,true", "timeout without keep_running kills")
    h.eq(tostring(b.timed_out) .. "," .. tostring(b.killed), "true,false", "keep_running timeout leaves it running")
    host, env = h.makeHost{ shellOut = h.TIMEOUT }
    h.eq(host.shell.run("x"), "", "canned shellOut can time out too")
    h.eq(env.shellCalls[1].timed_out, true, "canned timeout recorded")
end
-- ── the level: privileged = false is the real non-system answer (ExtensionHostAPI.swift:521-523) ─
local REFUSED = "error: host.shell is restricted to system extensions"
local function routed() -- a router that counts its calls
    local seen = { n = 0 }
    return seen, function(cmd) seen.n = seen.n + 1; seen.last = cmd; return "ran:" .. tostring(cmd) end
end
do  -- refused level, valid call: one value, the refusal, nothing ran
    local seen, router = routed()
    local host, env = h.makeHost{ privileged = false, shellRouter = router }
    h.eq(select("#", host.shell.run("echo hi")), 1, "refused: exactly one return value")
    h.eq(host.shell.run("echo hi", { keep_running = true }), REFUSED, "refused: the host's string")
    h.eq(select("#", host.shell.run(nil)), 1, "refused, nil cmd: still one value")
    h.eq(host.shell.run(42), REFUSED, "refused: cmd is never looked at")
    h.eq(seen.n, 0, "refused: the router was never called")
    h.eq(#env.shellCalls, 0, "refused: nothing recorded as run")
    h.eq(env.calls.shell, 4, "refused: each bridge hop still counted")
end
do  -- refused level, bad option: the shim's opts check wins over the gate
    local host, env = h.makeHost{ privileged = false }
    local ok, err = pcall(host.shell.run, "echo hi", { bogus = true })
    h.eq(ok, false, "refused + bad option raises")
    h.eq(err:match("host%.shell%.run: .*$"), "host.shell.run: unknown option 'bogus'", "the opts error, not the refusal")
    h.eq(env.calls.shell, 0, "a raised call is not counted")
end
do  -- system level (control) and the default when the option is absent
    local seen, router = routed()
    local host, env = h.makeHost{ privileged = true, shellRouter = router }
    h.eq(host.shell.run("echo hi"), "ran:echo hi", "privileged = true runs")
    host, env = h.makeHost{ shellRouter = router }
    h.eq(env.privileged, true, "default level is the system one")
    h.eq(select("#", host.shell.run("echo hi")), 3, "default: out, nil, state")
    h.eq(seen.n .. ":" .. #env.shellCalls, "2:1", "default: routed and recorded")
end
do  -- a cmd that is not a string, privileged: lua_tostring semantics (ExtensionHostAPI.swift:507)
    local seen, router = routed()
    local host, env = h.makeHost{ shellRouter = router }
    for _, c in ipairs({ { nil, "nil" }, { {}, "table" }, { true, "true" }, { false, "false" } }) do
        h.eq(select("#", host.shell.run(c[1])), 1, c[2] .. " cmd: one value")
        h.eq(host.shell.run(c[1]), "", c[2] .. " cmd answers \"\"")
    end
    h.eq(host.shell.run(""), "", "empty string cmd answers \"\"")
    h.eq(host.shell.run(" \n\t"), "", "blank string cmd answers \"\"")
    h.eq(host.shell.run(), "", "missing cmd answers \"\"")
    h.eq(seen.n .. ":" .. #env.shellCalls, "0:0", "none of them reached the router or the record")
    h.eq(env.calls.shell, 11, "each still a counted hop")
    h.eq(host.shell.run(42), "ran:42", "an integer runs as its string")
    h.eq(type(seen.last) .. ":" .. seen.last, "string:42", "the router gets a string, not a number")
    h.eq(host.shell.run(1.5), "ran:1.5", "a float runs as its string")
    h.eq(env.shellCalls[#env.shellCalls].cmd, "1.5", "recorded as the string")
    local ok, err = pcall(host.shell.run, nil, { keep_running = 1 })
    h.eq(ok, false, "opts still checked for a non-string cmd")
    h.eq(err:match("host%.shell%.run: .*$"), "host.shell.run: keep_running must be a boolean, got number", "opts error text")
end
do  -- the trim is Swift's .whitespacesAndNewlines (ShellRunner.run), not ASCII only
    local seen, router = routed()
    local host, env = h.makeHost{ shellRouter = router }
    h.eq(host.shell.run("\u{A0}"), "", "a no-break space alone is blank")
    h.eq(host.shell.run(" \u{2028}\u{3000}\u{85}\t"), "", "line separator, ideographic space, NEL: blank")
    h.eq(seen.n .. ":" .. #env.shellCalls, "0:0", "blank Unicode cmds reach nothing")
    h.eq(host.shell.run("\u{A0} echo hi\u{202F}\n"), "ran:echo hi", "the cmd that runs is trimmed")
    h.eq(env.shellCalls[1].cmd, "echo hi", "recorded trimmed")
    h.eq(host.shell.run("\u{200B}"), "ran:\u{200B}", "a zero-width space is not in the set: it runs")
end

-- ── the level for every other gated function (ExtensionHostAPI.swift install()) ─
local function n(...) return select("#", ...) end
local PROC_REFUSED = "host.process is restricted to system extensions"
local LAYOUTS = { { id = "com.apple.keylayout.US", name = "U.S." } }
local MENUS = { { id = "m1", path = { "File" }, title = "New" } }
do  -- system-only functions below the system tier (privileged = false, trusted by default)
    local host, env = h.makeHost{ privileged = false }
    h.eq(env.trusted, true, "privileged = false alone is the trusted tier")
    h.eq(n(host.process.refusal(501)), 1, "process.refusal refused: one value")
    h.eq(host.process.refusal(501), PROC_REFUSED, "process.refusal: the host's string")
    h.eq(n(host.process.kill(501, true)), 1, "process.kill refused: one value")
    h.eq(host.process.kill(501, false), PROC_REFUSED, "process.kill: the host's string")
    h.eq(host.process.kill(501, false, "1700000000000001"), PROC_REFUSED, "process.kill with a start time: the same string")
    h.eq(n(host.process.start_time(501)), 1, "process.start_time refused: one value")
    h.eq(host.process.start_time(501), nil, "process.start_time refused: nil")
    h.eq(#env.kills, 0, "process.kill refused: nothing killed")
    h.eq(n(host.files.act("trash", "/Users/example/a.txt")), 0, "files.act refused: no value")
    h.eq(env.fileAct, nil, "files.act refused: nothing recorded")
end
do  -- the trusted tier keeps the automation functions (the third answer)
    local host, env = h.makeHost{ privileged = false, layouts = LAYOUTS, menus = MENUS }
    host.caffeinate.set_disable_lid_sleep(true)
    h.eq(env.flags.lidDisabled, true, "trusted: caffeinate runs")
    host.alert.show("hi")
    h.eq(env.alerts[1], "hi", "trusted: alert runs")
    host.osascript.run("return 1")
    h.eq(env.osaCalls[1], "return 1", "trusted: osascript runs")
    h.eq(host.keyboard.set_source("com.apple.keylayout.US"), true, "trusted: set_source runs")
    host.keys.stroke("cmd+v")
    h.eq(env.strokes[1], "cmd+v", "trusted: keys run")
    h.eq(host.url.set_default_browser("com.example.browser"), true, "trusted: set_default_browser runs")
    h.eq(host.menus.list(), MENUS, "trusted: menus run")
end
do  -- neither level (privileged = trusted = false): every automation function refuses
    local host, env = h.makeHost{ privileged = false, trusted = false, layouts = LAYOUTS,
        menus = MENUS, keyboardSource = "com.example.old", defaultBrowser = "com.example.old" }
    env.dialogReply = "typed"
    -- caffeinate: six no-ops, no value, no flag moved
    h.eq(n(host.caffeinate.prevent_idle_sleep("display", true)), 0, "idle refused: no value")
    h.eq(n(host.caffeinate.prevent_idle_sleep("system", true)), 0, "idle system refused: no value")
    h.eq(n(host.caffeinate.set_disable_lid_sleep(true)), 0, "lid refused: no value")
    h.eq(n(host.caffeinate.set_remote_wake{ enabled = true }), 0, "remote wake refused: no value")
    h.eq(n(host.caffeinate.lock_screen()), 0, "lock refused: no value")
    h.eq(n(host.caffeinate.start_screensaver()), 0, "screensaver refused: no value")
    h.eq(n(host.caffeinate.sleep_now()), 0, "sleep_now refused: no value")
    local f = env.flags
    h.eq(tostring(f.idleDisplay) .. tostring(f.idleSystem) .. tostring(f.lidDisabled) .. tostring(f.locked),
        "falsefalsefalsefalse", "refused: no power flag set")
    h.eq(tostring(f.remoteWake) .. tostring(f.screensaver) .. tostring(f.sleepNow), "nilnilnil",
        "refused: no remote wake, screensaver or sleep")
    -- menubar / dialog / alert
    h.eq(n(host.menubar.set{ id = "x", title = "X" }), 0, "menubar.set refused: no value")
    h.eq(env.menu, nil, "menubar.set refused: nothing set")
    h.eq(env.calls.menubarSet, 1, "menubar.set refused: the hop is counted")
    env.menu = "kept"
    h.eq(n(host.menubar.remove("x")), 0, "menubar.remove refused: no value")
    h.eq(env.menu, "kept", "menubar.remove refused: nothing removed")
    h.eq(n(host.dialog.prompt{ title = "T" }), 1, "dialog.prompt refused: one value")
    h.eq(host.dialog.prompt{ title = "T" }, nil, "dialog.prompt refused: nil")
    h.eq(env.dialogPrompt, nil, "dialog.prompt refused: not shown")
    h.eq(n(host.dialog.confirm{ title = "T" }), 1, "dialog.confirm refused: one value")
    h.eq(host.dialog.confirm{ title = "T" }, false, "dialog.confirm refused: false")
    h.eq(env.dialogConfirm, nil, "dialog.confirm refused: not shown")
    h.eq(n(host.alert.show("hi")), 0, "alert.show refused: no value")
    h.eq(#env.alerts, 0, "alert.show refused: nothing shown")
    -- osascript
    h.eq(n(host.osascript.run("return 1")), 1, "osascript refused: one value")
    local r = host.osascript.run("return 1")
    local keys = 0
    for _ in pairs(r) do keys = keys + 1 end
    h.eq(tostring(r.ok) .. ":" .. tostring(r.error) .. ":" .. keys, "false:not permitted:2", "osascript refused: the host's table")
    h.eq(#env.osaCalls, 0, "osascript refused: nothing ran")
    h.eq(env.calls.osascript, 2, "osascript refused: the hops are counted")
    -- keyboard / keys
    h.eq(n(host.keyboard.set_source("com.apple.keylayout.US")), 1, "set_source refused: one value")
    h.eq(host.keyboard.set_source("com.apple.keylayout.US"), false, "set_source refused: false")
    h.eq(#env.keyboardSets .. ":" .. env.keyboardSource, "0:com.example.old", "set_source refused: nothing set")
    h.eq(n(host.keys.stroke("cmd+v")), 0, "keys.stroke refused: no value")
    h.eq(n(host.keys.set_rules{ { from = "f5", swallow = true } }), 0, "keys.set_rules refused: no value")
    h.eq(#env.strokes .. ":" .. #env.actions .. ":" .. tostring(env.keyRules), "0:0:nil", "keys refused: nothing sent or set")
    -- url
    h.eq(n(host.url.set_default_browser("com.example.browser")), 1, "set_default_browser refused: one value")
    h.eq(host.url.set_default_browser("com.example.browser"), false, "set_default_browser refused: false")
    h.eq(tostring(env.defaultBrowserSet) .. ":" .. env.defaultBrowser, "nil:com.example.old", "set_default_browser refused: nothing set")
    -- menus
    h.eq(n(host.menus.list()), 1, "menus.list refused: one value")
    local l = host.menus.list()
    h.eq(type(l) .. ":" .. tostring(next(l)), "table:nil", "menus.list refused: an empty table")
    h.eq(env.calls.menusList, 2, "menus.list refused: the hops are counted")
    h.eq(n(host.menus.press("m1")), 1, "menus.press refused: one value")
    h.eq(host.menus.press("m1"), false, "menus.press refused: false")
    h.eq(#env.menusPressed, 0, "menus.press refused: nothing pressed")
end
do  -- the default (no option) is the system level: every group answers as before
    local host, env = h.makeHost{ layouts = LAYOUTS, menus = MENUS }
    h.eq(tostring(env.privileged) .. tostring(env.trusted), "truetrue", "default: both levels")
    h.eq(host.process.kill(501, true), nil, "default: process.kill sends")
    h.eq(env.kills[1].pid .. ":" .. tostring(env.kills[1].force), "501:true", "default: the kill recorded")
    h.eq(host.process.refusal(501), nil, "default: nothing to refuse")
    -- #3030: the start time, as the host's __h_proc_start and __h_proc_kill answer
    h.eq(env.kills[1].start, nil, "no third argument: no check")
    local start = host.process.start_time(501)
    h.eq(type(start), "string", "start_time is text")
    h.eq(host.process.kill(501, false, start), nil, "the same process: sent")
    h.eq(env.kills[2].start, start, "the start time is recorded as it was given")
    env.processStarts["501"] = "1700000000000002"
    h.eq(host.process.kill(501, false, start), "it has ended", "the pid was reused: refused")
    env.processStarts["501"] = false
    h.eq(host.process.start_time(501), nil, "a process that is gone has no start time")
    h.eq(host.process.kill(501, false, start), "it has ended", "the process is gone: refused")
    for _, bad in ipairs({ "", "abc", "1.7e+15", true, {} }) do
        h.eq(host.process.kill(501, false, bad), "not a start time", "malformed: " .. tostring(bad))
    end
    h.eq(host.process.kill(501, false, nil), "not a start time", "a given nil is not a missing argument")
    h.eq(#env.kills, 2, "a refused kill sends nothing")
    host.files.act("reveal", "/Users/example/a.txt")
    h.eq(env.fileAct.id .. ":" .. env.fileAct.path, "reveal:/Users/example/a.txt", "default: files.act recorded")
    host.caffeinate.prevent_idle_sleep("system", true)
    h.eq(env.flags.idleSystem, true, "default: caffeinate runs")
    host.menubar.set{ id = "x" }
    h.eq(env.menu.id, "x", "default: menubar set")
    env.dialogReply = "typed"
    h.eq(host.dialog.prompt{}, "typed", "default: dialog answers")
    host.alert.show("hi")
    h.eq(env.alerts[1], "hi", "default: alert shown")
    local r = host.osascript.run("return 1")
    h.eq(tostring(r.ok) .. ":" .. env.osaCalls[1], "true:return 1", "default: osascript runs")
    h.eq(host.keyboard.set_source("com.apple.keylayout.US"), true, "default: set_source runs")
    host.keys.stroke("cmd+v")
    h.eq(env.actions[1], "keys.stroke:cmd+v", "default: keys run")
    h.eq(host.url.set_default_browser("com.example.browser"), true, "default: set_default_browser runs")
    h.eq(host.menus.press("m1"), true, "default: menus.press runs")
    h.eq(env.menusPressed[1], "m1", "default: press recorded")
end

-- ── bench/le helpers behave ──────────────────────────────────────────────────
local per = h.bench(1000, function() return 1 + 1 end)
h.eq(type(per) == "number" and per >= 0, true, "bench returns a per-call time")
h.le(0, 1, "le passes when within budget")
local ok = pcall(h.le, 2, 1, "should error")
h.eq(ok, false, "le raises when over budget")

print("ok harness")
