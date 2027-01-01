import Foundation

/// #3537: our own lines around a script, and its errors in words for a person.
///
/// The script gets a table of its own as its globals (`box`). The real ones, with the host functions and the names below, stay
/// out of its reach: it has no `debug`, no `load` and no `coroutine`. What the lines use they took into locals before the script
/// began, and they call no method on a text, so nothing the script sets reaches them.
///
/// No `coroutine` in the box: the handle of a paused text, resumed by the script itself, would end a wait too early, and a wait
/// inside a coroutine of the script's own would pause the wrong one. `wait` and `every` do what it would be used for.
enum ProcessLabScriptLines {
    /// The names a script has besides the calls of the list.
    static let language = ["assert", "error", "getmetatable", "ipairs", "math", "next", "pairs", "pcall", "rawequal", "rawget", "rawlen", "rawset",
                           "select", "setmetatable", "string", "table", "tonumber", "tostring", "type", "utf8", "xpcall", "_VERSION"]

    /// Host functions of ours these lines use: rest(ms), task(ms), out(text), fault(), failed(text, line), came().
    static let own = """
        --own
        local rest, task, out, fault, failed, came = rest, task, out, fault, failed, came
        local G, type, tostring, tonumber, error = _G, type, tostring, tonumber, error
        local pack, concat, sub, gsub, match = table.pack, table.concat, string.sub, string.gsub, string.match
        local create, resume, yield, status, yieldable = coroutine.create, coroutine.resume, coroutine.yield, coroutine.status, coroutine.isyieldable
        local traceback = debug.traceback
        local rawget, rawlen, tointeger, select, format, char = rawget, rawlen, math.tointeger, select, string.format, string.char
        local next, numbertype = next, math.type
        local tasks, own, box, digits = {}, {}, {}, {}
        local codes, second = {}, { write = "text", writeall = "numbers", writetext = "text", writebytes = "text", ["list.set"] = "text", ["list.hold"] = "text", hold = "text" }
        for i = 0, 255 do
          digits[format("%02x", i)] = char(i)
          codes[char(i)] = format("%02x", i)
        end
        for _, name in ipairs({\(language.map { "\"\($0)\"" }.joined(separator: ", "))}) do box[name] = G[name] end
        box._G = box

        local function length(value, name, least)
          if type(value) ~= "number" or not (value >= 0 and value <= 1e9) then
            error(name .. " needs a number of milliseconds from 0 to 1,000,000,000.", 3)
          end
          return value < least and least or value
        end

        function own.wait(ms)
          local time = length(ms, "wait", 1)
          if not yieldable() then
            error("wait cannot be used in a function that is given to table.sort, string.gsub or another call that needs its answer at once.", 2)
          end
          rest(time)
          yield()
        end

        function own.every(ms, f)
          local time = length(ms, "every", 20)
          if type(f) ~= "function" then error("every needs a function after the time: every(1000, function() ... end).", 2) end
          local co = create(function() while f() ~= false do yield() end end)
          local id = task(time)
          if not id then error("\(tooManyRounds)", 2) end
          tasks[id] = co
        end

        function own.print(...)
          local all = pack(...)
          for i = 1, all.n do
            if type(all[i]) ~= "string" then all[i] = tostring(all[i]) end
          end
          out((gsub(sub(concat(all, "\\t", 1, all.n), 1, \(ProcessLabScriptOutput.mostBytes)), "\\0", "\u{2400}")))
        end

        -- #3545: a host function cannot look into a table: one in front goes to it as a text of its whole numbers.
        local function plain(...)
          local first = ...
          if type(first) ~= "table" then return ... end
          local all, count = {}, rawlen(first)
          if count > \(ProcessLabScriptCall.mostPlaces) then count = \(ProcessLabScriptCall.mostPlaces + 1) end
          for i = 1, count do
            local one = rawget(first, i)
            all[i] = type(one) == "number" and tointeger(one) or "no"
          end
          return "\\1" .. concat(all, ",", 1, count), select(2, ...)
        end

        -- #3592: the value of a call that writes: a text goes as the digits of its bytes, and a table of numbers as a text with every digit of them.
        local function value(kind, first, it, ...)
          if kind == "text" and type(it) == "string" then
            it = #it > \(ProcessLabScriptCall.mostBytes) and "\\1long" or "\\1" .. gsub(it, ".", codes)
          elseif kind == "numbers" and type(it) == "table" then
            local all, count = {}, rawlen(it)
            if count > \(ProcessLabScriptCall.mostPlaces) then count = \(ProcessLabScriptCall.mostPlaces + 1) end
            for i = 1, count do
              local one = rawget(it, i)
              all[i] = type(one) == "number" and (tointeger(one) or format("%a", one)) or "no"
            end
            it = "\\1" .. concat(all, ",", 1, count)
          end
          return first, it, ...
        end

        -- #3593: a table of options goes as a text too: the digits of each name, and its value with every digit of a number. A text as above.
        local function options(it)
          if type(it) == "string" then return #it > 4096 and "\\1long" or "\\1s" .. gsub(it, ".", codes) end
          if type(it) ~= "table" then return it end
          local all, count = {}, 0
          for key, one in next, it do
            count = count + 1
            if count > 40 then return "\\1long" end
            local kind, what = type(one), "x"
            if kind == "string" then
              what = #one > 4096 and "l" or "s" .. gsub(one, ".", codes)
            elseif kind == "boolean" then
              what = one and "b1" or "b0"
            elseif kind == "number" then
              what = numbertype(one) == "integer" and "i" .. format("%d", one) or "f" .. format("%a", one)
            end
            all[count] = (type(key) == "string" and #key <= 40 and gsub(key, ".", codes) or "") .. "=" .. what
          end
          return "\\1t" .. concat(all, ";")
        end

        -- Nor can it give a text with zero bytes: one of bytes comes as digits.
        local function bytes(first, ...)
          if type(first) == "string" then return (gsub(first, "..", digits)) end
          return first, ...
        end

        local function answer(isBytes, ...)
          local sentence = fault()
          if sentence then error(sentence, 2) end
          if isBytes then return bytes(...) end
          return ...
        end

        -- "target.name" stands in a table of its own, which the script may change as it likes: no line of ours looks into it.
        function give(name, kind)
          local group, short = match(name, "^(%a+)%.(%a+)$")
          local place = box
          if group then
            place = box[group] or {}
            box[group] = place
          end
          if kind == "own" then place[short or name] = own[name] return end
          local call, isBytes, waits, kind = G["call " .. name], name == "readbytes", kind == "waiting", second[name]
          if waits then
            place[short or name] = function(first, it)
              if not yieldable() then
                error(name .. " cannot be used in a function that is given to table.sort, string.gsub or another call that needs its answer at once.", 2)
              end
              call(options(first), options(it))
              local sentence = fault()
              if sentence then error(sentence, 2) end
              yield()
              return answer(false, came())
            end
            return
          end
          if kind then
            place[short or name] = function(...) return answer(false, call(value(kind, plain(...)))) end
            return
          end
          place[short or name] = function(...) return answer(isBytes, call(plain(...))) end
        end

        function script(make) tasks[0] = create(make(box)) end

        function where(id)
          return match(traceback(tasks[tonumber(id)]), '\\n\\t%[string "%-%-script%.%.%."%]:(%d+):')
        end

        function go(id)
          local co = tasks[tonumber(id)]
          if not co then return "over" end   -- there was no memory left to keep it
          local fine, what = resume(co)
          if not fine then
            if type(what) == "number" then what = tostring(what) end
            failed(type(what) == "string" and sub(what, 1, 2000) or nil, where(id))
            return "failed"
          end
          if status(co) ~= "dead" then return "waits" end
          tasks[tonumber(id)] = nil
          return "over"
        end
        """

    // Both begin with a line of ours, so that the name in an error is the same for every text: a line of the script is one less.

    /// Compiles the text alone and runs nothing of it. Only a text that is whole by itself may go into `script`: one that
    /// closes our function would else run outside of it.
    static func check(_ text: String) -> String { "--script\ndo return end " + text }
    static func script(_ text: String) -> String { "--script\nscript(function(_ENV) return function(...) " + text + "\nend end)" }

    // MARK: - Words

    static let tooLong = "The text of a script can be at most 1 MB long."
    static let isThere = "This script is running already."
    static let tooMany = "Eight scripts are running already. Stop one of them first."
    static let noMemory = "The script needs more than 32 MB of memory."
    static let tooManySteps = "The script worked for very long without a pause. Put a wait(1) into its loop."
    static let roundTooLong = "One round of every took longer than a second. Let it do less, or put a wait(1) into it."
    static let tooManyRounds = "A script can have at most 999 every at the same time."
    static let hasZero = "The text holds a character that cannot be seen and cannot be used here (a zero byte)."
    static let noText = "The script ended with an error that is not a text."
    static let tooDeep = "Functions call each other too deep here."

    /// `message` as the language gives it; `line`, one of the compiled text, when the message names none.
    static func fault(_ message: String?, line: String?) -> ProcessLabScriptFault {
        guard var text = message else { return ProcessLabScriptFault(line: own(line), sentence: noText) }
        var at = own(line)
        if let place = text.prefixMatch(of: #/\[string "--script\.\.\."\]:(\d+): /#) {
            at = own(String(place.1))
            text.removeSubrange(place.range)
        }
        return ProcessLabScriptFault(line: at, sentence: sentence(plain(text)))
    }

    /// With the places inside a message as a person counts them: a script may print or pass on an error it caught.
    static func plain(_ text: String) -> String {
        guard text.contains("[string \"--") else { return text }
        return text.replacing(#/\[string "--own\.\.\."\]:\d+: /#, with: "").replacing(#/\[string "--script\.\.\."\]:(\d+):/#) { "line \(own(String($0.1)) ?? 0):" }
    }

    /// An error of the compiler: it names more lines than the one in front.
    static func mistake(_ whole: String) -> ProcessLabScriptFault {
        let message = String(String.UnicodeScalarView(whole.unicodeScalars.prefix(2_000)))   // it can name a word as long as the text
        let near = message.range(of: " near ", options: .backwards)?.lowerBound ?? message.endIndex   // what follows is the person's text
        let head = message[..<near].replacing(/(at|on) line (\d+)/) { "\($0.1) line \(own(String($0.2)) ?? 0)" }
        let tail = message[near...] == " near <eof>" ? " at the end of the text" : String(message[near...])
        let found = fault(head + tail, line: nil)
        return ProcessLabScriptFault(line: found.line, sentence: "This cannot be read: \(found.sentence)")
    }

    private static func own(_ line: String?) -> Int? { line.flatMap { Int($0) }.map { max(1, $0 - 1) } }

    private static func sentence(_ text: String) -> String {
        if text == "not enough memory" { return noMemory }
        if text.contains("stack overflow") { return tooDeep }
        if let found = text.wholeMatch(of: /attempt to (.+) a nil value \(\w+ '(.+)'\)/) {
            return found.1 == "call" ? "There is no function named \"\(found.2)\"." : "\"\(found.2)\" has no value here."
        }
        if let found = text.wholeMatch(of: /bad argument #(\d+) to '(.+)' \((.+)\)/) {
            return "Value \(found.1) given to \(found.2) is not right: \(found.3)."
        }
        if text.hasPrefix("attempt to ") { return "This cannot be done: \(text.dropFirst("attempt to ".count))." }
        return text
    }
}
