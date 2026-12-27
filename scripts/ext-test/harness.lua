-- Reusable test harness for Prosper Lua extensions.
--
-- Builds a stub `host` table that records side effects (prefs, alerts, timers,
-- power-assertion flags, rendered UI, window/url/agent calls…) so an extension's
-- init.lua can be exercised with a stock `lua` / `luajit` — no running app
-- required. Run all extension tests with scripts/test-extensions.sh; that script
-- puts this dir on LUA_PATH so a test can simply `require("harness")`.
--
-- A test typically does:
--   local h = require("harness")
--   local host, env = h.makeHost{ power = "AC Power" }
--   host.prefs.set("busy_cmd", "dch -ls")
--   local G = h.load(h.dir() .. "init.lua", host)   -- defines the ext globals
--   G.on_battery(host.json.encode{ powerSource = "Battery Power" })
--   h.eq(env.flags.lidDisabled, false, "lid override released")

local M = {}

function M.eq(a, b, msg)
    if a ~= b then
        error((msg or "eq") .. ": expected " .. tostring(b) .. ", got " .. tostring(a), 2)
    end
end

-- Assert a <= max (perf/cost budgets).
function M.le(a, max, msg)
    if not (a <= max) then
        error((msg or "le") .. ": expected <= " .. tostring(max) .. ", got " .. tostring(a), 2)
    end
end

-- Zero the host-bridge call counters so the next op's cost can be measured.
function M.resetCalls(env)
    for k in pairs(env.calls) do env.calls[k] = 0 end
end

-- Mean per-call CPU seconds over `iters` runs of fn(): one os.clock() span / iters.
-- Amortizing over many iters beats os.clock's coarse resolution; enough to catch
-- order-of-magnitude (algorithmic) regressions, not for absolute microbenchmarks.
function M.bench(iters, fn)
    local t0 = os.clock()
    for _ = 1, iters do fn() end
    return (os.clock() - t0) / iters
end

-- Directory of the running test file (so it can locate its own init.lua).
function M.dir()
    return (arg[0] or ""):gsub("[^/\\]+$", "")
end

-- ── JSON ─────────────────────────────────────────────────────────────────────
-- A real (compact, recursive) JSON codec. The extensions store nested objects
-- and arrays-of-objects (quickdirs/bookmarks), so the codec must handle them and
-- round-trip — not just flat string maps.
--
-- JSON null decodes to the M.NULL sentinel (a unique table), NOT Lua nil, so it
-- occupies an array slot and array indices never shift. encode(M.NULL) -> "null".
-- Known round-trip limits (no live extension hits them, so left as-is): an empty
-- array [] decodes to {} and re-encodes as {} (indistinguishable from an empty
-- object in Lua), and a mixed table (sequence + string keys) encodes as an object.

local NULL = setmetatable({}, { __tostring = function() return "null" end })
M.NULL = NULL

local function is_array(t)
    local len = #t
    local count = 0
    for k in pairs(t) do
        if type(k) ~= "number" or k % 1 ~= 0 or k < 1 or k > len then return false end
        count = count + 1
    end
    return len > 0 and count == len
end

local ESC = { ['"'] = '\\"', ['\\'] = '\\\\', ['\n'] = '\\n', ['\r'] = '\\r',
              ['\t'] = '\\t', ['\b'] = '\\b', ['\f'] = '\\f' }

local function encode(v)
    if v == NULL then return "null" end
    local t = type(v)
    if t == "nil" then
        return "null"
    elseif t == "boolean" then
        return v and "true" or "false"
    elseif t == "number" then
        if v ~= v or v == math.huge or v == -math.huge then return "null" end
        if math.type(v) == "integer" then return string.format("%d", v) end
        return string.format("%.14g", v)
    elseif t == "string" then
        return '"' .. v:gsub('[%z\1-\31\\"]', function(c)
            return ESC[c] or string.format("\\u%04x", string.byte(c))
        end) .. '"'
    elseif t == "table" then
        local parts = {}
        if is_array(v) then
            for _, e in ipairs(v) do parts[#parts + 1] = encode(e) end
            return "[" .. table.concat(parts, ",") .. "]"
        end
        for k, e in pairs(v) do
            parts[#parts + 1] = encode(tostring(k)) .. ":" .. encode(e)
        end
        return "{" .. table.concat(parts, ",") .. "}"
    end
    return "null"
end

local function decode(str)
    if type(str) ~= "string" or #str == 0 then return nil end
    local i, n = 1, #str
    local parse_value

    local function skip_ws()
        while i <= n do
            local c = str:sub(i, i)
            if c == " " or c == "\t" or c == "\n" or c == "\r" then i = i + 1 else break end
        end
    end

    local function parse_string()
        i = i + 1 -- opening quote
        local buf = {}
        while i <= n do
            local c = str:sub(i, i)
            if c == '"' then
                i = i + 1
                return table.concat(buf)
            elseif c == "\\" then
                local e = str:sub(i + 1, i + 1)
                if e == "u" then
                    local code = tonumber(str:sub(i + 2, i + 5), 16) or 0
                    if code < 0x80 then
                        buf[#buf + 1] = string.char(code)
                    elseif code < 0x800 then
                        buf[#buf + 1] = string.char(0xC0 | (code >> 6), 0x80 | (code & 0x3F))
                    else
                        buf[#buf + 1] = string.char(0xE0 | (code >> 12),
                            0x80 | ((code >> 6) & 0x3F), 0x80 | (code & 0x3F))
                    end
                    i = i + 6
                else
                    local m = { ['"'] = '"', ['\\'] = '\\', ['/'] = '/',
                                n = '\n', t = '\t', r = '\r', b = '\b', f = '\f' }
                    buf[#buf + 1] = m[e] or e
                    i = i + 2
                end
            else
                buf[#buf + 1] = c
                i = i + 1
            end
        end
        return table.concat(buf)
    end

    local function parse_number()
        local s = i
        while i <= n and str:sub(i, i):match("[%d%+%-%.eE]") do i = i + 1 end
        return tonumber(str:sub(s, i - 1))
    end

    local function parse_object()
        i = i + 1 -- {
        local t = {}
        skip_ws()
        if str:sub(i, i) == "}" then i = i + 1; return t end
        while i <= n do
            skip_ws()
            local key = parse_string()
            skip_ws()
            i = i + 1 -- :
            t[key] = parse_value()
            skip_ws()
            local c = str:sub(i, i)
            if c == "," then i = i + 1
            elseif c == "}" then i = i + 1; break
            else break end
        end
        return t
    end

    local function parse_array()
        i = i + 1 -- [
        local t = {}
        skip_ws()
        if str:sub(i, i) == "]" then i = i + 1; return t end
        while i <= n do
            t[#t + 1] = parse_value()
            skip_ws()
            local c = str:sub(i, i)
            if c == "," then i = i + 1
            elseif c == "]" then i = i + 1; break
            else break end
        end
        return t
    end

    parse_value = function()
        skip_ws()
        local c = str:sub(i, i)
        if c == '"' then return parse_string()
        elseif c == "{" then return parse_object()
        elseif c == "[" then return parse_array()
        elseif c == "t" then i = i + 4; return true
        elseif c == "f" then i = i + 5; return false
        elseif c == "n" then i = i + 4; return NULL
        else return parse_number() end
    end

    local ok, res = pcall(parse_value)
    if not ok then return nil end
    return res
end

M.encode, M.decode = encode, decode

-- Tag a UI node with its kind and return it as-is, so tests can inspect the
-- declarative tree the extension built.
local function uiNode(kind)
    return function(t)
        t = t or {}
        t.kind = kind
        return t
    end
end

-- A shellRouter (or shellOut) returns M.TIMEOUT for "this command hit the host
-- timeout": the call answers "", nil, { type = "timeout" } like the real host
-- ({ type = "running" } with keep_running), and env.shellCalls records it
-- (killed unless the call passed keep_running).
local TIMEOUT = setmetatable({}, { __tostring = function() return "TIMEOUT" end })
M.TIMEOUT = TIMEOUT

-- Swift's CharacterSet.whitespacesAndNewlines beyond ASCII, UTF-8 encoded: Zs, U+0085, U+2028, U+2029.
local UNICODE_BLANKS = { "\u{85}", "\u{A0}", "\u{1680}", "\u{2000}", "\u{2001}", "\u{2002}",
    "\u{2003}", "\u{2004}", "\u{2005}", "\u{2006}", "\u{2007}", "\u{2008}", "\u{2009}", "\u{200A}",
    "\u{2028}", "\u{2029}", "\u{202F}", "\u{205F}", "\u{3000}" }

-- s.trimmingCharacters(in: .whitespacesAndNewlines): ASCII space, \t \n \v \f \r and UNICODE_BLANKS.
local function swiftTrim(s)
    repeat
        local before = s
        s = s:gsub("^[ \t\n\v\f\r]+", ""):gsub("[ \t\n\v\f\r]+$", "")
        for _, b in ipairs(UNICODE_BLANKS) do
            if s:sub(1, #b) == b then s = s:sub(#b + 1) end
            if #s >= #b and s:sub(-#b) == b then s = s:sub(1, -#b - 1) end
        end
    until s == before
    return s
end

local PROCESS_REFUSED = "host.process is restricted to system extensions"
local PROCESS_START = "1700000000000001"

-- Build a stub host. opts: { power, pct, shellOut, shellTruncated, shellExit, screens, date, now, frame,
-- apps, files, fsDirs, fsExists, translateResult, agentResult, httpResponse,
-- setDefaultOK, perms, snippets, shellRouter, privileged, trusted }.
-- The level, named after the real host's words (ExtensionHost.privileged / .trusted):
--   absent (both true)          = the system tier, as every bundled extension;
--   privileged = false          = the trusted (automation) tier of a reviewed user extension:
--                                 the system-only functions answer their refusal;
--   privileged = trusted = false = neither: the automation functions answer their refusal too
--                                 (the real app never runs such an extension; the host still has the answers).
-- A refused call answers what the real host answers (same values, same count) and records
-- nothing as done; a bridge counter in env.calls still counts it (the hop is real).
-- Returns (host, env); inspect env.* and mutate env.* between steps.
function M.makeHost(opts)
    opts = opts or {}
    local env = {
        prefs = {}, alerts = {}, timers = {}, notifications = {},
        clipboard = opts.clipboard or "",     -- host.clipboard.read/write backing store
        strokes = {},                         -- every host.keys.stroke spec, in order
        actions = {},                         -- ordered side-effect log ("clip.write", "keys.stroke:cmd+v")
        flags = { idleSystem = false, idleDisplay = false, lidDisabled = false, locked = false },
        power = opts.power or "AC Power",
        lidClosed = opts.lidClosed,           -- nil = unknown, true/false = lid state
        pct = opts.pct or 90,
        shellOut = opts.shellOut or "",
        now = opts.now or 1000,
        frame = opts.frame,
        apps = opts.apps or {},
        files = opts.files or {},
        fsDirs = opts.fsDirs or {},
        fsExists = opts.fsExists or {},   -- { [absolute path] = true } for host.fs.exists
        translateResult = opts.translateResult,
        chatResult = opts.chatResult,
        agentResult = opts.agentResult,
        httpResponse = opts.httpResponse,
        setDefaultOK = (opts.setDefaultOK ~= false),
        defaultBrowser = opts.defaultBrowser, -- current system default (url.default_browser)
        keyboardSource = opts.keyboardSource, -- current input source id (host.keyboard)
        keyboardSets = {},                    -- full log of keyboard.set_source(id) calls
        urlOpens = {},                        -- full log of url.open(url, browser) calls
        perms = opts.perms or {},
        snippets = opts.snippets or {},
        snippetCollections = opts.snippetCollections or {},
        snippetIgnored = opts.snippetIgnored or {},
        quicklinks = opts.quicklinks or {},
        snippetConfig = opts.snippetConfig or { enabled = true, autoExpand = true,
            wordBoundary = true, restoreClipboard = false },
        windowClosed = 0,
        -- shellRouter(cmd) -> string [, truncated [, state]] lets a test return different
        -- output per command; return h.TIMEOUT to say the command hit the host timeout.
        -- shellTruncated = true makes the canned shellOut come back truncated.
        -- state / shellExit: how the command ended, { type = "exit"|"signal", code = n };
        -- absent = { type = "exit", code = 0 }.
        shellRouter = opts.shellRouter,
        shellTruncated = opts.shellTruncated,
        shellExit = opts.shellExit,
        shellCalls = {},                      -- every host.shell.run: { cmd, keep_running, timed_out, killed }
        privileged = (opts.privileged ~= false), -- false = the system-only functions refuse
        trusted = (opts.trusted ~= false),       -- false with privileged = false: automation refuses too
        -- host.process (native KillProcessSupport in production). The refusal rules
        -- are NOT reimplemented here — a test states the answers it wants as
        -- { [pid string] = "reason" }; anything absent is killable. env.kills is the
        -- ordered log of signals that got through: { { pid = "501", force = false } }.
        -- A kill given a third argument also records it as `start`.
        processRefusals = opts.processRefusals or {},
        -- host.process.start_time: { [pid string] = "digits" }, or false for a process that is gone; anything
        -- absent started at PROCESS_START. A test changes an entry to say that the pid was reused.
        processStarts = opts.processStarts or {},
        kills = {},
        -- Every AppleScript source passed to host.osascript.run, in order.
        -- osaRouter(src) -> { ok=, output=, error= } lets a test fail a specific
        -- script (e.g. an Automation grant denied); default is a silent success.
        osaCalls = {},
        osaRouter = opts.osaRouter,
        menus = opts.menus or {},             -- host.menus.list() rows (AX menu-bar walk)
        menusPressed = {},                    -- ordered log of host.menus.press(id) ids
        menusPressOK = (opts.menusPressOK ~= false),
        -- Host-bridge call counters. Each real call is a Lua→Swift hop (and often a
        -- UserDefaults / pmset / NSScreen syscall), so counting them is a stable,
        -- timing-free proxy for an extension's per-event cost. h.resetCalls(env)
        -- before an op, then assert env.calls.* budgets after.
        calls = { prefsGet = 0, prefsSet = 0, shell = 0, timerSchedule = 0,
                  timerCancel = 0, menubarSet = 0, screen = 0, battery = 0, http = 0,
                  kbdLayouts = 0, osascript = 0, menusList = 0 },
    }
    -- Mirrors the real host.shell.run (ExtensionHostAPI.swift bootstrap + __h_shell_run):
    -- - the same opts checks and error texts, raised before anything else (they live in
    --   the Lua shim, so even a refused extension sees them first);
    -- - env.privileged == false (makeHost{ privileged = false }): ONE value, the string
    --   "error: host.shell is restricted to system extensions", whatever cmd is;
    -- - cmd goes through lua_tostring: a number runs as its string ("42"), nil / table /
    --   boolean become ""; the cmd is trimmed of Swift's .whitespacesAndNewlines (ShellRunner.run)
    --   and "" (or all-blank) spawns nothing and answers one "";
    -- - a command that ran answers three values (#1055): output, true | nil (truncated), and
    --   its state, a fresh { type =, code = } table; a timeout answers "", nil, { type =
    --   "timeout" } ({ type = "running" } with keep_running).
    -- env.calls.shell counts every bridge hop that passed the opts checks (refused and
    -- empty calls included); env.shellCalls lists only commands that ran, as
    -- { cmd =, keep_running =, timed_out =, killed = }, so #env.shellCalls == 0 = nothing ran.
    -- The real host's `automation = privileged || trusted` (ExtensionHostAPI.swift install()).
    local function automation() return env.privileged or env.trusted end
    local function process_start(pid)
        local start = env.processStarts[tostring(pid)]
        if start == nil then return PROCESS_START end
        return start or nil
    end
    local function shell_run(cmd, opts)
        if opts == false then opts = nil end   -- `cond and { keep_running = true }`
        if opts ~= nil then
            if type(opts) ~= "table" then
                error("host.shell.run: opts must be a table, got " .. type(opts), 2)
            end
            for k, v in pairs(opts) do
                if k ~= "keep_running" then
                    error("host.shell.run: unknown option '" .. tostring(k) .. "'", 2)
                end
                if type(v) ~= "boolean" then
                    error("host.shell.run: keep_running must be a boolean, got " .. type(v), 2)
                end
            end
        end
        local keep = opts ~= nil and opts.keep_running == true
        env.calls.shell = env.calls.shell + 1
        if not env.privileged then return "error: host.shell is restricted to system extensions" end
        if type(cmd) == "number" then cmd = tostring(cmd)
        elseif type(cmd) ~= "string" then cmd = "" end
        cmd = swiftTrim(cmd)
        if cmd == "" then return "" end
        local out, truncated, state
        if env.shellRouter then out, truncated, state = env.shellRouter(cmd)
        else out, truncated, state = env.shellOut, env.shellTruncated, env.shellExit end
        local timedOut = out == TIMEOUT
        env.shellCalls[#env.shellCalls + 1] = { cmd = cmd, keep_running = keep,
            timed_out = timedOut, killed = timedOut and not keep }
        -- A timeout has no exit status: the host killed it, or keep_running left it going.
        if timedOut then return "", nil, { type = keep and "running" or "timeout" } end
        if type(state) ~= "table" then state = { type = "exit", code = 0 } end
        return out or "", truncated == true or nil, { type = state.type, code = state.code }
    end
    local settings = {
        ui = uiNode("settings.ui"),
        section = uiNode("settings.section"),
        row = uiNode("settings.row"),
        records = uiNode("settings.records"),
        render = function(node) env.settingsRendered = node; return node end,
    }
    local host = {
        prefs = {
            get = function(k) env.calls.prefsGet = env.calls.prefsGet + 1; return env.prefs[k] end,
            set = function(k, v) env.calls.prefsSet = env.calls.prefsSet + 1; env.prefs[k] = tostring(v) end,
        },
        json = { encode = encode, decode = decode },
        shell = { run = shell_run },
        -- Below the system tier (privileged = false) refusal and kill answer ONE string,
        -- "host.process is restricted to system extensions", start_time nil, and nothing is killed.
        process = {
            refusal = function(pid)
                if not env.privileged then return PROCESS_REFUSED end
                return env.processRefusals[tostring(pid)]
            end,
            start_time = function(pid)
                if not env.privileged then return nil end
                return process_start(pid)
            end,
            -- A third argument that is given, also a nil one, is checked as the real host does.
            kill = function(pid, force, ...)
                if not env.privileged then return PROCESS_REFUSED end
                local start = ...
                local given = select("#", ...) > 0
                if given and not (type(start) == "string" and start:match("^%d+$")) then return "not a start time" end
                local why = env.processRefusals[tostring(pid)]
                if why then return why end
                if given and start ~= process_start(pid) then return "it has ended" end
                env.kills[#env.kills + 1] = { pid = tostring(pid), force = force and true or false, start = start }
                return nil
            end,
        },
        timer = {
            schedule = function(o) env.calls.timerSchedule = env.calls.timerSchedule + 1; env.timers[o.id] = o end,
            cancel = function(id) env.calls.timerCancel = env.calls.timerCancel + 1; env.timers[id] = nil end,
        },
        -- Automation tier: refused = a no-op, nothing in env.alerts.
        alert = { show = function(m) if automation() then env.alerts[#env.alerts + 1] = m end end },
        notify = function(t, b) env.notifications[#env.notifications + 1] = { title = t, body = b } end,
        -- Automation tier: refused = a no-op with no return value; env.flags stay as they were.
        caffeinate = {
            prevent_idle_sleep = function(kind, on)
                if not automation() then return end
                if kind == "display" then env.flags.idleDisplay = on else env.flags.idleSystem = on end
            end,
            set_disable_lid_sleep = function(on) if automation() then env.flags.lidDisabled = on end end,
            lock_screen = function() if automation() then env.flags.locked = true end end,
            set_remote_wake = function(t)
                if automation() then env.flags.remoteWake = t and t.enabled or false end
            end,
            start_screensaver = function() if automation() then env.flags.screensaver = true end end,
            sleep_now = function()
                if automation() then env.flags.sleepNow = (env.flags.sleepNow or 0) + 1 end
            end,
        },
        battery = {
            power_source = function() env.calls.battery = env.calls.battery + 1; return env.power end,
            percentage = function() env.calls.battery = env.calls.battery + 1; return env.pct end,
        },
        screen = {
            count = function() env.calls.screen = env.calls.screen + 1; return opts.screens or 1 end,
            -- nil = unknown (real host returns -1 → nil), matching the live bridge.
            lid_closed = function() env.calls.screen = env.calls.screen + 1; return env.lidClosed end,
        },
        dch = { sessions = function() return opts.dchSessions or {} end },
        ccpool = { status = function() return opts.ccpoolStatus or {running=false, port=0, accounts={}} end },
        time = function() return env.now end,
        date = function() return opts.date or { hour = 12, min = 0, sec = 0 } end,
        -- menubar / dialog: automation tier. Refused: set and remove are no-ops (env.menu
        -- untouched), prompt answers ONE nil, confirm ONE false, nothing recorded.
        menubar = {
            set = function(t)
                env.calls.menubarSet = env.calls.menubarSet + 1
                if automation() then env.menu = t end
            end,
            remove = function() if automation() then env.menu = nil end end,
        },
        settings = { open = function(id) env.settingsOpened = id end },
        dialog = {
            prompt = function(o)
                if not automation() then return nil end
                env.dialogPrompt = o; return env.dialogReply
            end,
            -- Confirms unless the test sets env.confirmReply = false.
            confirm = function(o)
                if not automation() then return false end
                env.dialogConfirm = o; return env.confirmReply ~= false
            end,
        },
        -- AppleScript bridge. Mirrors the real wrapper's decoded shape. Automation tier:
        -- refused = ONE table { ok = false, error = "not permitted" }, nothing in env.osaCalls.
        osascript = {
            run = function(src)
                env.calls.osascript = env.calls.osascript + 1
                if not automation() then return { ok = false, error = "not permitted" } end
                env.osaCalls[#env.osaCalls + 1] = src
                return (env.osaRouter and env.osaRouter(src))
                    or { ok = true, output = "", error = "" }
            end,
        },
        network = {
            addresses = function() return opts.addresses or {} end,
            is_reachable = function() return env.reachable ~= false end,
        },

        -- Declarative UI surface: constructors tag-and-return the node; render
        -- records it and returns it so the extension's return value is inspectable.
        ui = {
            list = uiNode("list"),
            form = uiNode("form"),
            converter = uiNode("converter"),
            -- The host stamps `type` on a chart (ExtensionHostAPI tag()): `kind` is the chart's own "line"/"bar".
            chart = function(t) t = t or {}; t.type = "chart"; return t end,
            render = function(node) env.rendered = node; return node end,
            settings = settings,
            -- Native app chooser. Returns env.chosenApp ({ bundleID=, name= } or nil).
            chooseApp = function() env.chooseAppCalled = (env.chooseAppCalled or 0) + 1; return env.chosenApp end,
        },

        -- Keyboard input source (Carbon TIS). env.keyboardSource is the current id;
        -- set_source records every selection (last id + full log env.keyboardSets).
        keyboard = {
            current_source = function() return env.keyboardSource or "" end,
            layouts = function() env.calls.kbdLayouts = env.calls.kbdLayouts + 1; return opts.layouts or {} end,
            -- Mirrors real TIS: a source can only be selected if it is in the
            -- (already selectable-filtered) layouts list. An id not present —
            -- e.g. a source disabled in System Settings after being picked —
            -- fails, exactly like TISSelectInputSource returning paramErr.
            -- Automation tier: refused = ONE false, nothing in env.keyboardSets.
            set_source = function(id)
                if not automation() then return false end
                env.keyboardSets[#env.keyboardSets + 1] = id
                local settable = env.keyboardSetFails ~= true
                if settable then
                    settable = false
                    for _, l in ipairs(opts.layouts or {}) do
                        if l.id == id then settable = true; break end
                    end
                end
                if not settable then return false end
                env.keyboardSource = id
                return true
            end,
        },

        window = {
            open = function(node) env.window = node end,
            close = function() env.windowClosed = env.windowClosed + 1 end,
            frame = function() return env.frame end,
            set = function(x, y, w, h) env.windowSet = { x = x, y = y, w = w, h = h } end,
        },

        apps = { search = function(q) env.appQuery = q; return env.apps end },
        files = {
            search = function(o) env.fileQuery = o; return env.files end,
            -- System tier only: refused = a no-op with no return value, env.fileAct untouched.
            act = function(id, path) if env.privileged then env.fileAct = { id = id, path = path } end end,
        },
        fs = {
            list_dirs = function(path) return env.fsDirs[path] or {} end,
            -- host.fs.exists(path) -> boolean. Backed by env.fsExists (opts.fsExists),
            -- a { [path] = true } set; anything absent from it does not exist.
            exists = function(path) return env.fsExists[path] == true end,
        },
        llm = {
            translate = function(text, target, source)
                env.translateArgs = { text = text, target = target, source = source }
                return env.translateResult
            end,
            chat = function(prompt)
                env.chatArgs = { prompt = prompt }
                return env.chatResult
            end,
        },
        agent = {
            run = function(goal, o)
                env.agentArgs = { goal = goal, opts = o }
                return env.agentResult
            end,
        },
        http = {
            -- Mirrors the real host wrapper: env.httpResponse is the WIRE shape
            -- ({ status, body = <json string>, headers }); the stub synthesizes
            -- ok = status∈[200,300) and json = decode(body), so tests exercise
            -- the real status→ok / body→json transform instead of pre-baking it.
            -- Divergence (intentional): no retry/backoff (real wrapper retries
            -- 5xx/408/429) — the stub answers once. On a non-ok status it returns
            -- (resp, "http <status>"); currency reads only resp and gates on ok.
            get = function(url, o)
                env.calls.http = env.calls.http + 1
                env.httpArgs = { url = url, opts = o }
                local wire = env.httpResponse
                if wire == nil then return nil, "request failed" end
                -- Fresh resp per call (the real host decodes raw→resp anew each
                -- time), so the caller's fixture table is never mutated.
                local status = wire.status or 0
                local resp = { status = status, body = wire.body, headers = wire.headers,
                               ok = status >= 200 and status < 300,
                               json = wire.body and decode(wire.body) or nil }
                if resp.ok then return resp end
                return resp, "http " .. tostring(status)
            end,
        },
        url = {
            -- Every open is recorded (last in env.urlOpened, full log in env.urlOpens)
            -- so a router test can assert the browser each link went to.
            open = function(u, b)
                env.urlOpened = { url = u, browser = b }
                env.urlOpens[#env.urlOpens + 1] = env.urlOpened
            end,
            default_browser = function() return env.defaultBrowser end,
            -- Automation tier: refused = ONE false, defaultBrowserSet untouched.
            set_default_browser = function(id)
                if not automation() then return false end
                env.defaultBrowserSet = id
                if env.setDefaultOK then env.defaultBrowser = id end
                return env.setDefaultOK
            end,
        },
        perms = { has = function(name) return env.perms[name] == true end },
        -- Frontmost app's menu-bar commands (the AX walk, cached natively).
        -- `opts.menus` seeds the walked rows ({ id, path, title, shortcut });
        -- presses land in env.menusPressed and answer with env.menusPressOK
        -- (default true; set false to model a stale generation).
        -- Automation tier: refused list = ONE empty table, press = ONE false (not in menusPressed).
        menus = {
            list = function()
                env.calls.menusList = env.calls.menusList + 1
                if not automation() then return {} end
                return env.menus
            end,
            press = function(id)
                if not automation() then return false end
                env.menusPressed[#env.menusPressed + 1] = id
                return env.menusPressOK
            end,
        },
        -- Stub pasteboard + synthetic keystrokes. Never touches the real machine;
        -- `env.actions` records the interleaving so tests can assert call ORDER.
        clipboard = {
            read = function() return env.clipboard end,
            write = function(s)
                env.clipboard = s or ""
                env.actions[#env.actions + 1] = "clip.write"
            end,
        },
        -- Automation tier: refused stroke / set_rules are no-ops (nothing in strokes, actions, keyRules).
        keys = {
            stroke = function(spec)
                if not automation() then return end
                env.strokes[#env.strokes + 1] = spec
                env.actions[#env.actions + 1] = "keys.stroke:" .. tostring(spec)
            end,
            -- Declarative key rules. The real host replaces the extension's whole
            -- rule set on every call, so the stub keeps only the latest list.
            set_rules = function(rules)
                if not automation() then return end
                env.keyRules = rules or {}
                env.actions[#env.actions + 1] = "keys.set_rules:" .. tostring(#env.keyRules)
            end,
        },

        -- Snippet store, backed by env tables so management verbs can be tested.
        snippets = {
            all = function() return env.snippets end,
            save = function(s)
                for i, e in ipairs(env.snippets) do
                    if e.name == s.name then env.snippets[i] = s; return end
                end
                env.snippets[#env.snippets + 1] = s
            end,
            remove = function(name)
                for i, e in ipairs(env.snippets) do
                    if e.name == name then table.remove(env.snippets, i); return end
                end
            end,
            expand = function(name)
                for _, e in ipairs(env.snippets) do
                    if e.name == name then return e.expanded or e.text end
                end
                return nil
            end,
            config = function() return env.snippetConfig end,
            set_config = function(patch)
                for k, v in pairs(patch) do env.snippetConfig[k] = v end
            end,
            collections = function() return env.snippetCollections end,
            set_collections = function(list) env.snippetCollections = list end,
            ignored = function() return env.snippetIgnored end,
            set_ignored = function(list) env.snippetIgnored = list end,
            import_file = function() env.snippetImported = true end,
        },

        -- Quicklink store (host.quicklinks), backed by env.quicklinks. save
        -- upserts by name, mirroring the native QuicklinkStore.
        quicklinks = {
            all = function() return env.quicklinks end,
            save = function(q)
                for i, e in ipairs(env.quicklinks) do
                    if e.name == q.name then env.quicklinks[i] = q; return end
                end
                env.quicklinks[#env.quicklinks + 1] = q
            end,
        },
    }
    env.host = host
    return host, env
end

-- Load an extension's init.lua with `host` installed as a global. Returns the
-- global table so the test can call the handlers the extension defined.
function M.load(initPath, host)
    _G.host = host
    local chunk = assert(loadfile(initPath))
    chunk()
    return _G
end

-- Convenience: the last alert string shown (what the user would see in a toast).
function M.lastAlert(env) return env.alerts[#env.alerts] end

return M
