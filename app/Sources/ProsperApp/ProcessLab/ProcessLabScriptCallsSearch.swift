import Foundation
import LuaRuntime
import ProcessMemoryCore

/// #3593: the calls that search. What they are asked for is read here, on the script's thread; the rest is `ProcessLabScriptSearch`.
/// The results are the run's own: those of the window are neither seen nor changed. A script that searches only reads, so nobody is asked.
extension ProcessLabScriptCall {
    typealias Kind = ProcessLabScriptSearch.Kind
    private typealias Asked = ProcessLabScriptSearch.Asked

    /// The rules by the names that a script gives them.
    private static let rules: [(name: String, rule: RuleKind)] = RuleKind.allCases.map { ($0.rawValue.lowercased(), $0) }
    private static let places = ["library", "from", "to", "memory", "writable", "executable", "copied", "changedonly"]
    private static let values = ["type", "rule", "value", "value2", "text", "form", "bytes", "formula", "isnot", "ignorecase"]
    private static let pattern = "bytes in hex, such as \"48 8B ?? 05\", 256 at most"

    static func searching(_ world: any ProcessLabScriptWorld) -> [ProcessLabScriptCall] {
        [
            waiting(world, "search.first", "search.first(options) searches the memory of the program and gives how many it found, or nil and why not. The results belong to this run alone: those of the window stay as they are. What to look for: type, one of \(Number.names.joined(separator: ", ")), int32 if left out; rule, which is exact, more, less, between, unknown or formula, exact if left out; value, and value2 for between. Or a text, with form = \"utf8\" or \"utf16\", both if left out, and ignorecase = true. Or bytes, such as \"48 8B ?? 05\". Or formula, such as \"value > 5\". isnot = true looks for the opposite. Where: library, by its name; or from and to, two addresses; memory is \"usual\" or \"all\"; writable, executable and copied are true, false or \"either\"; changedonly = true. everybyte = true looks at each address and not only at multiples of the size. A decimal is found as far as its digits go: 12.5 finds 12.45 up to 12.55.",
                    "print(search.first({type = \"int32\", value = 100}))") { given, _, entries in
                try asked(given, try given.options(1, of: values + places + ["everybyte"]), nil, entries)
            } then: { found, _, _ in [.whole(Int64(found))] },
            waiting(world, "search.next", "search.next(options) searches in what was found and gives how many are left, or nil and why not. It takes what to look for as search.first does, of the same type, and more rules: same, changed, up, down, upby and downby compare with the search before. percent = true makes the values of upby, downby and between percent of the value before.",
                    "search.first({rule = \"unknown\", library = target.name()})\nwait(1000)\nprint(search.next({rule = \"changed\"}))") { given, there, entries in
                guard let there else { return .not(ProcessLabScriptWords.noResults) }
                return try asked(given, try given.options(1, of: values + ["percent"]), there, entries)
            } then: { found, _, _ in [.whole(Int64(found))] },
            call("search.undo", "search.undo() goes back to the results before the last search.next, one step, and gives how many they are.",
                 "search.first({value = 100})\nsearch.next({value = 100})\nprint(search.undo())") { _, run in
                try know(world, run) { turn, search in
                    guard search.there != nil else { return miss(ProcessLabScriptWords.noResults) }
                    guard search.there?.before != nil else { return miss(ProcessLabScriptWords.noStepBack) }
                    return switch try await turn.sought({ await search.stepBack() }) {
                    case .found(let found): [.whole(Int64(found))]
                    case .not(let why): miss(why)
                    }
                }
            },
            call("search.new", "search.new() forgets what this run has found and gives true. The next one is search.first again, which does the same by itself.", "print(search.new())") { _, run in
                try know(world, run) { _, search in
                    search.forget()
                    return [.flag(true)]
                }
            },
            call("search.count", "search.count() gives how many results there are, or nil before search.first.", "search.first({value = 100})\nprint(search.count())") { _, run in
                try know(world, run) { _, search in search.there.map { [.whole(Int64($0.found))] } ?? miss(ProcessLabScriptWords.noResults) }
            },
            call("search.results", "search.results(from, count) gives a table of results, each with address and its value of now; no value means that it cannot be read any more. It begins with the first, or with the one of this number, and has 1,000 at most; past the last one it is empty.",
                 "search.first({value = 100})\nfor _, one in ipairs(search.results(1, 10)) do print(hex(one.address), one.value) end") { given, run in
                let from = given.isMissing(1) ? 1 : try given.whole(1, resultsFrom), count = given.isMissing(2) ? Int64(mostRows) : try given.whole(2, resultsCount)
                guard from >= 1 else { throw given.fail(resultsFrom) }
                guard (1...Int64(mostRows)).contains(count) else { throw given.fail(resultsCount) }
                return try know(world, run) { turn, search in
                    guard let there = search.there else { return miss(ProcessLabScriptWords.noResults) }
                    guard from <= there.found else { return [.list([])] }
                    return switch try await turn.sought({ await search.rows(from: Int(clamping: from) - 1, most: Int(clamping: count)) }) {
                    case .found(let rows): [.later { .list(rows.map { result($0, there.kind) }) }]
                    case .not(let why): miss(why)
                    }
                }
            },
            waiting(world, "findbytes", "findbytes(pattern, options) looks for bytes such as \"48 8B ?? 05\", where ? is any half of a byte, and gives a table of the first 1,000 addresses, and a sentence if there are more. It looks at code too. The options say where, as those of search.first. It is a search.first of its own: what was found before goes, and search.count, search.results and search.next go on with what it found.",
                    "local all, more = findbytes(\"48 8B ?? 05\", {library = target.name()})\nfor _, at in ipairs(all or {}) do print(hex(at)) end") { given, _, entries in
                guard case .text(let typed) = given.word(1) else { throw given.fail(pattern + ", as its first value") }
                var options = try given.options(2, of: places)
                options.words["bytes"] = .text(typed)
                return try asked(given, options, nil, entries, isCode: true)
            } then: { found, run, world in
                try know(world, run) { turn, search in
                    switch try await turn.sought({ await search.rows(from: 0, most: mostRows) }) {
                    case .not(let why): return miss(why)
                    case .found(let rows):
                        let list = Value.list(rows.map { .whole(Int64(bitPattern: $0.address)) })
                        return found > rows.count ? [list, .text("There are more: these are the first \(number(rows.count)) of \(number(found)). search.results gives the others.")] : [list]
                    }
                }
            },
        ]
    }

    private static let resultsFrom = "the number of a result, 1 for the first, as its first value", resultsCount = "a number of results from 1 to 1,000 as its second value"
    private static func number(_ value: Int) -> String { ProcessLabScriptSearchNot.number(value) }

    // MARK: waiting

    /// What a search of this run may know before it begins.
    private struct Known: Sendable { let there: ProcessLabScriptSearch.There?, entries: [PlaceEntry]? }

    /// `ask`: what is looked for; `then`: what the script gets for so many results.
    private static func waiting(_ world: any ProcessLabScriptWorld, _ name: String, _ help: String, _ example: String,
                                _ ask: @escaping @Sendable (Given, ProcessLabScriptSearch.There?, [PlaceEntry]?) throws -> ProcessLabScriptFound<ProcessLabScriptSearch.Asked>,
                                then give: @escaping @Sendable (Int, ProcessLabScriptRun, any ProcessLabScriptWorld) throws -> [Value]) -> ProcessLabScriptCall {
        ProcessLabScriptCall(name: name, help: help, example: example, work: .waiting { lua, run in
            do {
                // A wrong option is an error also while nobody can search: so it is read first.
                let known = try learn(world, run) { Known(there: $0.run.search?.there, entries: $0.world.libraries()) }
                let asked: ProcessLabScriptSearch.Asked
                switch try ask(Given(name: name, lua: lua), known.there, known.entries) {
                case .found(let found): asked = found
                case .not(let why):
                    let why = try know(world, run) { _, _ in miss(why) }
                    return .later(Later(isThere: { true }, finish: { lua, _ in answer(lua) { why } }))
                }
                let wait = ProcessLabScriptWait<ProcessLabScriptSought<Int>>()
                Task { @MainActor in
                    let give: @MainActor (ProcessLabScriptSought<Int>) -> Void = {
                        wait.give($0)
                        run.wake()
                    }
                    guard ProcessLabScriptTurn(run: run, world: world).isMine else { return give(.gone) }
                    guard let search = run.search else { return give(.not(.nobody)) }
                    search.begin(asked, give)
                }
                return .later(Later(isThere: { wait.isThere }, finish: { lua, run in
                    answer(lua) {
                        switch wait.take() {
                        case .done(let found)?: try give(found, run, world)
                        case .not(let why)?: miss(why.sentence)
                        case .gone?, nil: throw ProcessLabScriptFail(sentence: ProcessLabScriptWords.gone)
                        }
                    }
                }))
            } catch { return .fault((error as? ProcessLabScriptFail)?.sentence ?? ProcessLabScriptWords.gone) }
        })
    }

    private static func answer(_ lua: LuaRuntime, _ body: () throws -> [Value]) -> Answer {
        do {
            let values = try body()
            for value in values { value.push(lua) }
            return .values(Int32(clamping: values.count))
        } catch { return .fault((error as? ProcessLabScriptFail)?.sentence ?? ProcessLabScriptWords.gone) }
    }

    /// Learns of this run's results, while it does not search.
    private static func know(_ world: any ProcessLabScriptWorld, _ run: ProcessLabScriptRun,
                             _ body: @escaping @MainActor @Sendable (ProcessLabScriptTurn, ProcessLabScriptSearch) async throws -> [Value]) throws -> [Value] {
        try learn(world, run) { turn in
            guard let search = turn.run.search else { return miss(ProcessLabScriptSearchNot.nobody.sentence) }
            guard !search.isRunning else { return miss(ProcessLabScriptSearchNot.busy(.own).sentence) }
            return try await body(turn, search)
        }
    }

    private static func result(_ row: MemoryRow, _ kind: Kind) -> Value {
        var all: [String: Value] = ["address": .whole(Int64(bitPattern: row.address))]
        if let now = row.now {
            switch kind {
            case .number(let number): if now.count == number.size { all["value"] = number.value(now) }
            case .text(let form): all["value"] = .text(text(now, form ?? row.form ?? .utf8))
            case .bytes: all["value"] = .text(hex(now))
            }
        }
        return .row(all)
    }
    private static func hex(_ bytes: [UInt8]) -> String {
        let signs = Array("0123456789ABCDEF".utf8)
        return String(decoding: Array(bytes.map { [signs[Int($0 >> 4)], signs[Int($0 & 15)]] }.joined(separator: [32])), as: UTF8.self)
    }

    // MARK: what is asked for

    /// `there`: of a next search. `isCode`: also where the program does not write.
    private static func asked(_ given: Given, _ options: Options, _ there: ProcessLabScriptSearch.There?, _ entries: [PlaceEntry]?, isCode: Bool = false) throws -> ProcessLabScriptFound<ProcessLabScriptSearch.Asked> {
        let isNext = there != nil, kind = try kind(options, there), (rule, first, second) = try rule(options, kind, isNext: isNext)
        let isIgnoring = try options.flag("ignorecase") ?? false
        func asked(_ area: ScanArea, _ step: Int) -> ProcessLabScriptSearch.Asked {
            ProcessLabScriptSearch.Asked(search: MemorySearch(rule, step: step, area: area, first: first, second: second, ignoresCase: isIgnoring), kind: kind, isFirst: !isNext)
        }
        if let there { return .found(asked(there.area, there.step)) }
        var step = 1
        let isEveryByte = try options.flag("everybyte")
        if case .number(let number) = kind { step = isEveryByte == true ? 1 : number.size } else if isEveryByte != nil { throw options.refuse("everybyte only beside a number: a text and bytes are looked for at each address") }
        let pages = try pages(options, isCode: isCode)
        return switch try range(options, entries) {
        case .found(let range): .found(asked(ScanArea(range: range, pages: pages), step))
        case .not(let why): .not(why)
        }
    }

    private static func kind(_ options: Options, _ there: ProcessLabScriptSearch.There?) throws -> Kind {
        let named: Number? = try options.text("type").map {
            guard let number = Number($0) else { throw options.fail("a type that there is: \(Number.names.joined(separator: ", "))") }
            return number
        }
        let form: TextForm? = try options.text("form").map {
            guard let form = TextForm(rawValue: $0) else { throw options.fail("\"utf8\" or \"utf16\" as its form") }
            return form
        }
        let what = ["value", "text", "bytes", "formula"].filter(options.has)
        guard what.count <= 1 else { throw options.fail("one of value, text, bytes and formula, and not two of them") }
        let isText = options.has("text"), isBytes = options.has("bytes")
        if named != nil, isText || isBytes { throw options.refuse("no type beside a text or bytes") }
        guard let there else {
            if form != nil || options.has("ignorecase"), !isText { throw options.fail("a text beside form and ignorecase") }
            return isText ? .text(form) : isBytes ? .bytes : .number(named ?? .type(.int32))
        }
        switch there.kind {
        case .number(let number):
            guard !isText, !isBytes, form == nil, !options.has("ignorecase"), named == nil || named == number else { throw options.fail("what the first search looked for: a number of the type \(name(number))") }
        case .text(let first):
            guard named == nil, what.isEmpty || isText, form == nil || form == first else { throw options.fail("what the first search looked for: a text" + (first.map { " in \($0.rawValue)" } ?? " in both forms")) }
        case .bytes:
            guard named == nil, form == nil, !options.has("ignorecase"), what.isEmpty || isBytes else { throw options.fail("what the first search looked for: bytes") }
        }
        return there.kind
    }
    private static func name(_ number: Number) -> String { if case .type(let type) = number { type.rawValue } else { "address" } }

    /// The rule, and its texts as the tool reads them.
    private static func rule(_ options: Options, _ kind: Kind, isNext: Bool) throws -> (ScanRule, String, String) {
        let isNumber = if case .number = kind { true } else { false }
        let allowed = rules.filter { one in
            if !isNumber { return one.rule == .exact || isNext && (one.rule == .same || one.rule == .changed) }
            return isNext ? one.rule != .unknown : one.rule == .unknown || !one.rule.needsOldBytes
        }
        var rule = options.has("formula") ? RuleKind.formula : .exact
        if let typed = try options.text("rule") {
            guard let one = allowed.first(where: { $0.name == typed }) else {
                throw options.fail("one of these as its rule\(isNumber ? "" : " beside a text or bytes"): \(allowed.map(\.name).joined(separator: ", "))")
            }
            rule = one.rule
        }
        let word = rule.rawValue.lowercased()
        let isNot = try options.flag("isnot") ?? false, isPercent = try options.flag("percent") ?? false
        if isNot, !rule.takesNot || !isNumber && !isNext { throw options.refuse("no isnot beside \(isNumber ? "the rule \(word)" : "a text or bytes in a first search")") }
        if isPercent, !rule.takesPercent { throw options.refuse("percent only beside the rules upby, downby and between") }
        if options.has("ignorecase"), rule != .exact { throw options.refuse("ignorecase only beside a text") }
        for (name, isTaken) in [("value", isNumber && rule.typedValues > 0), ("value2", rule.typedValues > 1), ("text", rule == .exact), ("bytes", rule == .exact), ("formula", rule == .formula)] where options.has(name) && !isTaken {
            throw options.refuse("no \(name) beside the rule \(word)")
        }
        let locale = Locale(identifier: MemorySearch.locale)
        switch kind {
        case .text(let form):
            guard rule == .exact else { return (try made(options) { try ScanRule(rule, searchText: "", isNot: isNot) }, "", "") }
            let text = try options.needed("text", "a text of 1 to 256 characters"), ignores = try options.flag("ignorecase") ?? false
            let both = try made(options) { try ScanRule(rule, searchText: text, ignoresCase: ignores, isNot: isNot) }
            guard let form else { return (both, text, "") }
            // One form alone is looked for by its bytes: the tool looks for both forms of a text at once.
            if ignores { throw options.refuse("no form beside ignorecase = true") }
            let bytes = form == .utf8 ? Array(text.utf8) : text.utf16.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8(truncatingIfNeeded: $0 >> 8)] }
            guard bytes.count <= 256 else { throw options.fail("a text of 256 bytes at most beside form") }
            return (try made(options) { try ScanRule(rule, searchBytes: hex(bytes), isNot: isNot) }, hex(bytes), "")
        case .bytes:
            guard rule == .exact else { return (try made(options) { try ScanRule(rule, searchBytes: "", isNot: isNot) }, "", "") }
            let text = try options.needed("bytes", pattern)
            return (try made(options) { try ScanRule(rule, searchBytes: text, isNot: isNot) }, text, "")
        case .number(let number):
            let type = if case .type(let type) = number { type } else { ValueType.uint64 }
            if rule == .formula {
                let text = try options.needed("formula", "a formula, such as \"value > 5\"")
                return (try made(options) { try ScanRule(formula: text, for: .number(type), isFirst: !isNext) }, text, "")
            }
            func typed(_ name: String, _ place: Int) throws -> String {
                guard rule.typedValues > place else { return "" }
                return try options.number(name, number, isPercent: isPercent, rule: word)
            }
            let first = try typed("value", 0), second = try typed("value2", 1)
            return (try made(options) { try ScanRule(rule, type: type, text: first, secondText: second, isNot: isNot, isPercent: isPercent, locale: locale) }, first, second)
        }
    }

    /// What the rule itself refuses, in words.
    private static func made(_ options: Options, _ make: () throws -> ScanRule) throws -> ScanRule {
        do { return try make() } catch let why as PatternRefusal {
            switch why {
            case .empty: throw options.fail("a text of 1 to 256 characters, or \(pattern)")
            case .tooLong(let limit): throw options.fail("a shorter text or fewer bytes: \(number(limit)) is the most")
            case .notHex(_, let at), .notBit(_, let at): throw options.fail("\(pattern): character \(number(at)) is no part of a byte")
            case .halfByte(let at): throw options.fail("\(pattern): character \(number(at)) is only half a byte")
            case .onlyGaps: throw options.fail("\(pattern), and not only gaps")
            }
        } catch let why as FormulaMistake {
            throw options.fail("a formula that can be read. Character \(number(why.range.lowerBound + 1)): \(ScanWords.formula(why.reason, locale: Locale(identifier: "en_US")).dropLast())")
        } catch let why as RuleRefusal {
            let name = why.field == .first ? "value" : "value2"
            throw options.fail(why.reason == .negative ? "a \(name) that is not below zero" : "a \(name) that is neither too large nor too close to zero")
        }
    }

    private static func pages(_ options: Options, isCode: Bool) throws -> RegionFilter {
        var pages = RegionFilter.usual
        if isCode { pages.writable = .either }
        switch try options.text("memory") {
        case nil: break
        case "usual": pages = .usual
        case "all": pages = .all
        default: throw options.fail("\"usual\" or \"all\" as its memory")
        }
        if let need = try options.need("writable") { pages.writable = need }
        if let need = try options.need("executable") { pages.executable = need }
        if let need = try options.need("copied") { pages.copied = need }
        pages.changedOnly = try options.flag("changedonly") ?? false
        return pages
    }

    private static func range(_ options: Options, _ entries: [PlaceEntry]?) throws -> ProcessLabScriptFound<ScanRange> {
        let from = try options.address("from"), to = try options.address("to")
        guard let library = try options.text("library") else {
            let range = ScanRange(start: from ?? 0, end: to ?? .max)
            guard range.start < range.end else { throw options.fail("an address in to that comes after the one in from") }
            return .found(range)
        }
        guard from == nil, to == nil else { throw options.fail("library, or from and to, and not both") }
        guard let entries else { return .not(ProcessLabScriptWords.librariesComing) }
        do throws(LibraryRangeFault) { return .found(try ScanRange(library: library, in: PlaceLibraries(entries, number: 1))) } catch {
            if error == .empty { throw options.fail("the name of a library, such as target.libraries gives") }
            return .not(ScanWords.library(error))
        }
    }

    // MARK: the options

    /// One value as our own lines write it: see `options` there.
    enum Word: Sendable { case whole(Int64), decimal(Double), text(String), flag(Bool), wrong }

    struct Options: Sendable {
        let name: String
        var words: [String: Word]

        func has(_ option: String) -> Bool { words[option] != nil }
        func fail(_ needs: String) -> ProcessLabScriptFail { ProcessLabScriptFail(sentence: "\(name) needs \(needs).") }
        func refuse(_ what: String) -> ProcessLabScriptFail { ProcessLabScriptFail(sentence: "\(name) takes \(what).") }

        func text(_ option: String) throws -> String? {
            guard let word = words[option] else { return nil }
            guard case .text(let text) = word else { throw fail("a text as its \(option)") }
            return text
        }
        func needed(_ option: String, _ needs: String) throws -> String {
            guard case .text(let text)? = words[option] else { throw fail("\(needs) as its \(option)") }
            return text
        }
        func flag(_ option: String) throws -> Bool? {
            guard let word = words[option] else { return nil }
            guard case .flag(let isOn) = word else { throw fail("true or false as its \(option)") }
            return isOn
        }
        func need(_ option: String) throws -> PageNeed? {
            switch words[option] {
            case nil: nil
            case .flag(let isOn): isOn ? .must : .mustNot
            case .text("either"): .either
            default: throw fail("true, false or \"either\" as its \(option)")
            }
        }
        func address(_ option: String) throws -> UInt64? {
            guard let word = words[option] else { return nil }
            guard case .whole(let bits) = word.settled else { throw fail("an address as a whole number in \(option); address(\"...\") makes one of a text") }
            return UInt64(bitPattern: bits)
        }
        /// With all its digits: a whole number never goes through a decimal one, and an uint64 goes by its bits, as `read` gives it.
        func number(_ option: String, _ kind: Number, isPercent: Bool, rule: String) throws -> String {
            let needs = isPercent ? "a percentage, such as 10," : kind.needs
            guard let word = words[option] else { throw fail("\(needs) as its \(option) beside the rule \(rule)") }
            let typed: Typed
            switch word {
            case .whole(let whole): typed = .whole(whole)
            case .decimal(let decimal) where decimal.isFinite: typed = .decimal(decimal)
            case .decimal, .text, .flag, .wrong: throw fail("\(needs) as its \(option)")
            }
            if isPercent {
                switch typed {
                case .whole(let whole): return "\(whole)"
                case .decimal(let decimal): return "\(decimal)"
                case .text: throw fail("\(needs) as its \(option)")
                }
            }
            var type: ValueType?
            if case .type(let its) = kind { type = its }
            if type?.isDecimal == true {
                guard kind.bytes(typed) != nil else { throw fail("\(needs) as its \(option)") }
                if case .whole(let whole) = typed { return "\(whole)" }
                guard case .decimal(let decimal) = typed else { throw fail("\(needs) as its \(option)") }
                // What `read` gave for a float has more digits than it is known by.
                let short = Float(decimal)
                return type == .float && Double(short) == decimal ? "\(short)" : "\(decimal)"
            }
            guard case .whole(let whole) = word.settled, kind.bytes(.whole(whole)) != nil else { throw fail("\(needs) as its \(option)") }
            return type == nil || type == .uint64 ? "\(UInt64(bitPattern: whole))" : "\(whole)"
        }
    }
}

extension ProcessLabScriptCall.Word {
    /// 3.0 is a whole number too, as everywhere in the language.
    var settled: ProcessLabScriptCall.Word {
        if case .decimal(let decimal) = self, let whole = Int64(exactly: decimal) { return .whole(whole) }
        return self
    }
}

extension ProcessLabScriptCall.Given {
    private typealias Word = ProcessLabScriptCall.Word

    /// A text, as our own lines write it for these calls.
    func word(_ at: Int32) -> ProcessLabScriptCall.Word {
        guard let text = lua.stringArgument(at), text.hasPrefix("\u{1}") else { return .wrong }
        return word(text.dropFirst())
    }
    private func word(_ text: Substring) -> ProcessLabScriptCall.Word {
        let rest = text.dropFirst()
        return switch text.first {
        case "i": Int64(rest).map(Word.whole) ?? .wrong
        case "f": Double(rest).map(Word.decimal) ?? .wrong
        case "b": .flag(rest == "1")
        case "s": read(rest).map(Word.text) ?? .wrong
        default: .wrong
        }
    }
    /// The digits of a text; nil: it is none that can be looked for.
    private func read(_ digits: Substring) -> String? {
        let signs = Array(digits.utf8)
        var bytes: [UInt8] = []
        for at in stride(from: 0, to: signs.count - 1, by: 2) {
            guard let byte = UInt8(String(decoding: signs[at...at + 1], as: UTF8.self), radix: 16), byte != 0 else { return nil }
            bytes.append(byte)
        }
        return String(validating: bytes, as: UTF8.self)
    }

    /// The table in this place. Each name is one of `known`.
    func options(_ at: Int32, of known: [String]) throws -> ProcessLabScriptCall.Options {
        var words: [String: ProcessLabScriptCall.Word] = [:]
        if isMissing(at) { return ProcessLabScriptCall.Options(name: name, words: words) }
        guard let text = lua.stringArgument(at), text.hasPrefix("\u{1}t") else { throw fail("its options as a table, such as {\(known.contains("value") ? "value = 100" : "library = target.name()")}") }
        for part in text.dropFirst(2).split(separator: ";").sorted() {
            let halves = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard halves.count == 2, let option = halves.first.flatMap({ read($0) }), known.contains(option) else {
                let typed = halves.first.flatMap { $0.isEmpty ? nil : read($0) }.map { " \u{201C}\(KeptTableWords.clean($0))\u{201D}" } ?? " of this name"
                throw ProcessLabScriptFail(sentence: "\(name) has no option\(typed). It has \(known.joined(separator: ", ")).")
            }
            words[option] = halves.last.map(word) ?? .wrong
        }
        return ProcessLabScriptCall.Options(name: name, words: words)
    }
}

extension ProcessLabScriptCall.Word: SizesOnly {
    var sizes: String { if case .text(let text) = self { "\(text.utf8.count) bytes" } else { "a value" } }
}
extension ProcessLabScriptCall.Options: SizesOnly { var sizes: String { "\(words.count) options" } }
