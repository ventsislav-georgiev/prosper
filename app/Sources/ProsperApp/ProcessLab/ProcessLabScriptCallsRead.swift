import Foundation
import LuaRuntime
import ProcessMemoryCore

/// #3545: the calls that read and talk. Each takes its values from the script's stack, checks them, and waits there for the main actor
/// (ProcessLabScriptRun.wait). None writes into the program, pauses it, holds a value or opens anything. Those that write: #3592, ProcessLabScriptCallsWrite.
///
/// A whole number stays one all the way: an address and an unsigned 64-bit value go by their bits, since the language has signed ones only.
extension ProcessLabScriptCall {
    /// Places of one readall, things of one list, bytes of one call.
    static let mostPlaces = 10_000, mostThings = 10_000, mostRows = 1_000, mostBytes = 1 << 20

    /// The names of the kinds of numbers. An address is without the signature that can stand above it.
    enum Number: Equatable {
        case type(ValueType), address
        static let names = ValueType.allCases.map(\.rawValue) + ["address"]

        init?(_ name: String) {
            if name == "address" { self = .address } else if let type = ValueType(rawValue: name) { self = .type(type) } else { return nil }
        }
        var size: Int { if case .type(let type) = self { type.size } else { 8 } }

        func value(_ bytes: [UInt8]) -> Value {
            guard bytes.count == size else { return .nothing }
            let bits = bytes.reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            switch self {
            case .address: return .whole(Int64(bitPattern: bits & BytePointer.last))
            case .type(let type):
                switch type {
                case .int8: return .whole(Int64(Int8(truncatingIfNeeded: bits)))
                case .int16: return .whole(Int64(Int16(truncatingIfNeeded: bits)))
                case .int32: return .whole(Int64(Int32(truncatingIfNeeded: bits)))
                case .uint8, .uint16, .uint32, .int64, .uint64: return .whole(Int64(bitPattern: bits))
                case .float: return .decimal(Double(Float(bitPattern: UInt32(truncatingIfNeeded: bits))))
                case .double: return .decimal(Double(bitPattern: bits))
                }
            }
        }
    }

    /// What a call gives.
    enum Value: Sendable {
        case nothing, whole(Int64), decimal(Double), text(String), flag(Bool)
        indirect case list([Value]), row([String: Value])
        /// Made on the script's thread: long ones would hold up the windows.
        case later(@Sendable () -> Value)

        func push(_ lua: LuaRuntime) {
            switch self {
            case .nothing: lua.pushNil()
            case .whole(let number): lua.push(number)
            case .decimal(let number): lua.push(number)
            case .text(let text): lua.push(text)
            case .flag(let isOn): lua.push(isOn)
            case .later(let make): make().push(lua)
            case .list, .row: lua.pushJSON(plain)
            }
        }
        /// For the tables. In a list `nothing` would be left out, and the places behind it would move.
        private var plain: Any {
            switch self {
            case .nothing: NSNull()
            case .whole(let number): NSNumber(value: number)
            case .decimal(let number): NSNumber(value: number)
            case .text(let text): text
            case .flag(let isOn): NSNumber(value: isOn)
            case .later(let make): make().plain
            case .list(let all): all.map(\.plain)
            case .row(let all): all.mapValues(\.plain)
            }
        }
    }

    // MARK: - What stands in the brackets

    /// The values of one call, checked. `name`: for the sentences.
    struct Given {
        let name: String, lua: LuaRuntime

        /// Nothing was given, or nil. `false` or a table is a wrong value, and not a missing one.
        func isMissing(_ at: Int32) -> Bool { lua.isMissingArgument(at) }
        func fail(_ needs: String) -> ProcessLabScriptFail { ProcessLabScriptFail(sentence: "\(name) needs \(needs).") }

        func whole(_ at: Int32, _ needs: String) throws -> Int64 {
            guard let number = lua.integerArgument(at) else { throw fail(needs) }
            return number
        }
        func address(_ at: Int32 = 1) throws -> UInt64 {
            UInt64(bitPattern: try whole(at, "an address as a whole number; address(\"...\") makes one of a text"))
        }
        /// A number is no text here, although the language would take it for one: address(10) would be 0x10.
        func text(_ at: Int32, _ needs: String) throws -> String {
            guard lua.integerArgument(at) == nil, let text = lua.stringArgument(at), !text.hasPrefix("\u{1}"), !text.allSatisfy(\.isWhitespace) else { throw fail(needs) }
            return text
        }
        func usual(_ at: Int32) throws -> String? {
            if isMissing(at) { return nil }
            guard let text = lua.stringArgument(at) else { throw fail("a text as its second value") }
            return text
        }
        func number(_ at: Int32 = 2) throws -> Number {
            if isMissing(at) { return .type(.int32) }
            guard let kind = lua.stringArgument(at).flatMap(Number.init) else { throw fail("a kind of number that there is: \(Number.names.joined(separator: ", "))") }
            return kind
        }
        func length(_ at: Int32 = 2) throws -> Int {
            let needs = "a length from 1 to 1,048,576 bytes", length = try whole(at, needs)
            guard (1...Int64(ProcessLabScriptCall.mostBytes)).contains(length) else { throw fail(needs) }
            return Int(clamping: length)
        }
        func form(_ at: Int32) throws -> TextForm {
            if isMissing(at) { return .utf8 }
            guard let form = lua.stringArgument(at).flatMap(TextForm.init(rawValue:)) else { throw fail("\"utf8\" or \"utf16\" as its third value") }
            return form
        }
        /// As `plain` in our own lines writes a table.
        func places() throws -> [UInt64] {
            let needs = "a table of 1 to 10,000 addresses, all whole numbers"
            guard let text = lua.stringArgument(1), text.hasPrefix("\u{1}") else { throw fail(needs) }
            let parts = text.dropFirst().split(separator: ",", omittingEmptySubsequences: false), all = parts.compactMap { Int64($0) }
            guard all.count == parts.count, (1...ProcessLabScriptCall.mostPlaces).contains(all.count) else { throw fail(needs) }
            return all.map { UInt64(bitPattern: $0) }
        }
    }

    static func call(_ name: String, _ help: String, _ example: String, _ body: @escaping @Sendable (Given, ProcessLabScriptRun) throws -> [Value]) -> ProcessLabScriptCall {
        ProcessLabScriptCall(name: name, help: help, example: example, work: .host { lua, run in
            do {
                let values = try body(Given(name: name, lua: lua), run)
                for value in values { value.push(lua) }
                return .values(Int32(clamping: values.count))
            } catch let fail as ProcessLabScriptFail { return .fault(fail.sentence) } catch { return .fault(ProcessLabScriptWords.gone) }
        })
    }

    static func miss(_ why: String) -> [Value] { [.nothing, .text(why)] }

    /// The last address of so many bytes; nil: there is none.
    static func last(_ address: UInt64, _ count: Int) -> UInt64? {
        let (last, isOver) = address.addingReportingOverflow(UInt64(clamping: count &- 1))
        return isOver ? nil : last
    }

    /// Cut where pages end: one that is not there costs only itself.
    private static func pages(_ address: UInt64, _ last: UInt64) -> [MemorySpot] {
        var spots: [MemorySpot] = [], at = address
        while true {
            let end = min(last, at | 4_095)
            spots.append(MemorySpot(address: at, count: Int(clamping: end - at) + 1))
            guard end < last else { return spots }
            at = end + 1
        }
    }

    // MARK: - The calls

    /// All that work on `world`.
    static func reading(_ world: any ProcessLabScriptWorld) -> [ProcessLabScriptCall] {
        let learn: Learn = { run, body in try Self.learn(world, run, body) }
        return memory(learn) + target(learn) + places(learn) + kept(learn) + talk(world, learn)
    }

    /// Waits for what `body` learns on the main actor.
    static func learn<T: Sendable>(_ world: any ProcessLabScriptWorld, _ run: ProcessLabScriptRun, _ body: @escaping @MainActor @Sendable (ProcessLabScriptTurn) async throws -> T) throws -> T {
        let found: Result<T, ProcessLabScriptFail>? = run.wait {
            let turn = ProcessLabScriptTurn(run: run, world: world)
            do {
                try turn.check()
                return .success(try await body(turn))
            } catch { return .failure(error as? ProcessLabScriptFail ?? ProcessLabScriptFail(sentence: ProcessLabScriptWords.gone)) }
        }
        // nil: the script was stopped, and ends when this returns.
        guard let found else { throw ProcessLabScriptFail(sentence: ProcessLabScriptWords.gone) }
        return try found.get()
    }

    private typealias Learn = @Sendable (ProcessLabScriptRun, @escaping @MainActor @Sendable (ProcessLabScriptTurn) async throws -> [Value]) throws -> [Value]

    private static func memory(_ learn: @escaping Learn) -> [ProcessLabScriptCall] {
        [
            call("read", "read(address, kind) gives the number there; the kind is one of \(Number.names.joined(separator: ", ")), int32 if left out. An uint64 above 9,223,372,036,854,775,807 comes as a negative number; hex shows it right.",
                 "local at = target.libraries()[1].address\nprint(read(at, \"uint32\"))") { given, run in
                let at = try given.address(), kind = try given.number()
                guard last(at, kind.size) != nil else { return miss(ProcessLabScriptWords.pastEnd(at)) }
                return try learn(run) { turn in
                    guard let bytes = try await turn.values([MemorySpot(address: at, count: kind.size)]).first ?? nil else { return miss(ProcessLabScriptWords.cannotRead(at)) }
                    return [kind.value(bytes)]
                }
            },
            call("readall", "readall(addresses, kind) reads up to 10,000 places at once and gives a table of numbers in the same order, with false where nothing is there.",
                 "local at = target.libraries()[1].address\nfor i, n in ipairs(readall({at, at + 4, at + 8})) do print(i, n) end") { given, run in
                let places = try given.places(), kind = try given.number()
                return try learn(run) { (turn: ProcessLabScriptTurn) async throws -> [Value] in
                    let fitting = places.filter { last($0, kind.size) != nil }
                    var values = try await turn.values(fitting.map { MemorySpot(address: $0, count: kind.size) })[...]
                    let all: [Value] = places.map { place in
                        guard last(place, kind.size) != nil, let bytes = values.popFirst() ?? nil else { return .flag(false) }
                        return kind.value(bytes)
                    }
                    return [.list(all)]
                }
            },
            call("readtext", "readtext(address, length, form) gives the text there up to its zero, of so many bytes at most; the form is utf8, or utf16 if you say so. What is no text comes as \u{FFFD}.",
                 "print(readtext(target.libraries()[1].address, 16))") { given, run in
                let at = try given.address(), length = try given.length(), form = try given.form(3)
                guard let end = last(at, length) else { return miss(ProcessLabScriptWords.pastEnd(at)) }
                return try learn(run) { turn in
                    let values = try await turn.values(pages(at, end))
                    guard values.first ?? nil != nil else { return miss(ProcessLabScriptWords.cannotRead(at)) }
                    return [.later { .text(text(values.prefix { $0 != nil }.flatMap { $0 ?? [] }, form)) }]
                }
            },
            call("readbytes", "readbytes(address, length) gives so many bytes as a text of bytes, 1,048,576 at most, for string.byte and string.unpack.",
                 "local b = readbytes(target.libraries()[1].address, 4)\nprint(#b, string.byte(b, 1, -1))") { given, run in
                let at = try given.address(), length = try given.length()
                guard let end = last(at, length) else { return miss(ProcessLabScriptWords.pastEnd(at)) }
                return try learn(run) { turn in
                    let spots = pages(at, end), values = try await turn.values(spots)
                    if let hole = zip(spots, values).first(where: { $1 == nil })?.0 { return miss(ProcessLabScriptWords.cannotRead(hole.address)) }
                    return [.later { .text(digits(values.flatMap { $0 ?? [] })) }]
                }
            },
        ]
    }

    /// Two for each byte: see `bytes` in our own lines.
    private static func digits(_ bytes: [UInt8]) -> String {
        let signs = Array("0123456789abcdef".utf8)
        var out: [UInt8] = []
        out.reserveCapacity(2 * bytes.count)
        for byte in bytes {
            out.append(signs[Int(byte >> 4)])
            out.append(signs[Int(byte & 15)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Up to the first zero. Broken parts come as U+FFFD, as the lab shows them elsewhere.
    private static func text(_ bytes: [UInt8], _ form: TextForm) -> String {
        switch form {
        case .utf8: return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        case .utf16:
            let units = stride(from: 0, to: bytes.count - 1, by: 2).lazy.map { UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8 }
            return String(decoding: Array(units.prefix { $0 != 0 }), as: UTF16.self)
        }
    }

    private static func library(_ one: PlaceEntry) -> Value {
        let row: [String: Value] = ["name": .text(one.name), "path": .text(one.path), "address": .whole(Int64(bitPattern: one.start)), "size": .whole(Int64(bitPattern: one.size)), "isprogram": .flag(one.isProgram)]
        return .row(row)
    }
    private static func region(_ one: ProcessLabRegion) -> Value {
        let row: [String: Value] = ["address": .whole(Int64(bitPattern: one.start)), "size": .whole(Int64(bitPattern: one.size)), "rights": .text(ProcessMemoryLine.short(one.protection)), "kind": .text(one.kind)]
        return .row(row)
    }

    private static func target(_ learn: @escaping Learn) -> [ProcessLabScriptCall] {
        [
            call("target.name", "target.name() gives the name of the program.", "print(target.name())") { _, run in
                try learn(run) { [.text($0.world.programName)] }
            },
            call("target.number", "target.number() gives the number that macOS gave the program.", "print(target.number())") { _, run in
                try learn(run) { [$0.run.program.map { .whole(Int64($0.pid)) } ?? .nothing] }
            },
            call("target.chip", "target.chip() gives \"Apple\" or \"Intel\": what the program was built for.", "print(target.chip())") { _, run in
                try learn(run) { turn in
                    let isIntel = await turn.world.isIntel()
                    try turn.check()
                    return isIntel.map { [.text($0 ? "Intel" : "Apple")] } ?? miss(ProcessLabScriptWords.chipComing)
                }
            },
            call("target.isthere", "target.isthere() gives true. When the program ends, or you open another one, the script ends too.", "print(target.isthere())") { _, run in
                try learn(run) { [.flag($0.isMine)] }
            },
            call("target.libraries", "target.libraries() gives a table of the program and its libraries, each with name, path, address, size and isprogram, as they were when you opened it.",
                 "for _, one in ipairs(target.libraries() or {}) do print(hex(one.address), one.size, one.name) end") { _, run in
                try learn(run) { turn in
                    guard let all = turn.world.libraries() else { return miss(ProcessLabScriptWords.librariesComing) }
                    let list = Value.list(all.prefix(mostThings).map(library))
                    return all.count > mostThings ? [list, .text("There are more: these are the first 10,000.")] : [list]
                }
            },
            call("target.regions", "target.regions() gives a table of the memory that can be read, each with address, size, rights such as \"rw-\" and kind; 10,000 at most, and then a sentence that says so.",
                 "local all, more = target.regions()\nprint(#all, more)") { _, run in
                try learn(run) { turn in
                    let walk = try await turn.regions(most: mostThings), rows = ProcessLabRegionList.of(walk.regions, isWhole: walk.isWhole, nil).rows
                    let list = Value.list(rows.prefix(mostThings).map(region))
                    return walk.isWhole ? [list] : [list, .text("There may be more: the list is not whole, and has 10,000 at most.")]
                }
            },
        ]
    }

    private static func places(_ learn: @escaping Learn) -> [ProcessLabScriptCall] {
        [
            call("address", "address(text) gives the address that a text means, as in Go to Address: numbers are hexadecimal, and your names, functions, files, sums and [ ] work.",
                 "print(hex(address(\"1000+10\")))") { given, run in
                let typed = try given.text(1, "a text, such as address(\"1000+10\")")
                return try learn(run) { turn in
                    let found = await turn.world.address(typed)
                    try turn.check()
                    return switch found {
                    case .found(let address): [.whole(Int64(bitPattern: address))]
                    case .not(let why): miss(why)
                    }
                }
            },
            call("nameof", "nameof(address) gives the name there: yours, or the nearest before it with the distance, or the file.", "print(nameof(target.libraries()[1].address))") { given, run in
                let at = try given.address()
                return try learn(run) { turn in
                    let name = await turn.world.name(at: at)
                    try turn.check()
                    return name.map { [.text($0)] } ?? miss(ProcessLabScriptWords.noName(at))
                }
            },
            call("hex", "hex(n) gives a whole number as the lab writes an address: 0x1F.", "print(hex(31))") { given, _ in
                [.text(ProcessLabScriptWords.hex(UInt64(bitPattern: try given.whole(1, "a whole number"))))]
            },
        ]
    }

    // MARK: the list

    /// Every row, those that are closed or hidden too, from the top down.
    private static func order(_ list: KeptList) -> [KeptID] {
        var all: [KeptID] = [], open = Array(list.children(of: nil).reversed())
        while let id = open.popLast() {
            all.append(id)
            open += list.children(of: id).reversed()
        }
        return all
    }

    private static func value(_ id: KeptID, in list: KeptList) -> Value? {
        guard let data = list[id]?.data, case .bytes(let bytes)? = list.state(of: id) else { return nil }
        if case .number(let type) = data.kind { return Number.type(type).value(bytes) }
        // #3568: the number that the list shows.
        if let type = data.kind.asOwnType { return type.shownNumber(bytes).flatMap { Number.type($0.type).value($0.bytes) } }
        return list.text(of: id, locale: Locale(identifier: MemorySearch.locale)).map(Value.text)
    }

    static func address(_ id: KeptID, in list: KeptList) -> UInt64? { if case .at(let address)? = list.address(of: id) { address } else { nil } }

    private static func row(_ id: KeptID, _ number: Int, in list: KeptList) -> Value {
        var row: [String: Value] = ["number": .whole(Int64(number)), "name": .text(list[id]?.name ?? "")]
        if let kind = list[id]?.data?.kind {
            row["kind"] = .text(word(kind))
            row["address"] = address(id, in: list).map { .whole(Int64(bitPattern: $0)) }
            row["value"] = value(id, in: list)
        }
        return .row(row)
    }
    private static func word(_ kind: KeptKind) -> String {
        switch kind {
        case .number(let type): type.rawValue
        case .text(let form, _, _): form.rawValue
        case .bytes: "bytes"
        case .bits: "bits"
        case .ownType: "own"
        }
    }

    enum Key: Sendable { case number(Int64), name(String) }
    static func key(_ given: Given) throws -> Key {
        if let number = given.lua.integerArgument(1) { return .number(number) }
        let name = try given.text(1, "the number or the name of a row")
        // Here, on the script's thread: the main one would walk the whole of it.
        guard name.utf8.count <= 4_000 else { throw ProcessLabScriptFail(sentence: "\(given.name) takes a name of 1,000 letters at most.") }
        return .name(name)
    }
    /// The row with its value of now. Of several with one name the first.
    @MainActor static func find(_ key: Key, _ turn: ProcessLabScriptTurn) async throws -> ProcessLabScriptFound<(id: KeptID, number: Int, list: KeptList)> {
        let list = turn.world.list(), all = order(list), at: Int?
        switch key {
        case .number(let number): at = (1...Int64(max(all.count, 1))).contains(number) && !all.isEmpty ? Int(clamping: number) - 1 : nil
        case .name(let name): at = all.firstIndex { list[$0]?.name == name }
        }
        guard let at else {
            return switch key {
            case .number(let number): .not("The list has no row \(number).")
            case .name(let name): .not("The list has no row named \u{201C}\(KeptTableWords.clean(name))\u{201D}.")
            }
        }
        return .found((all[at], at + 1, try await turn.read([all[at]], of: list)))
    }

    private static func kept(_ learn: @escaping Learn) -> [ProcessLabScriptCall] {
        [
            call("list.rows", "list.rows() gives a table of the first 1,000 rows of your list, those that are hidden too, each with number, name, address, kind and value; a group has number and name.",
                 "for _, row in ipairs(list.rows()) do print(row.number, row.name, row.value) end") { _, run in
                try learn(run) { turn in
                    let list = turn.world.list(), all = order(list), some = Array(all.prefix(mostRows))
                    // Long texts can be more than one call may read: the values of the rows behind them are left out.
                    var room = mostBytes
                    let fitting = some.prefix { id in
                        room -= list[id]?.data?.kind.size ?? 0
                        return room >= 0
                    }
                    let now = try await turn.read(Array(fitting), of: list), rows = Value.list(some.enumerated().map { row($1, $0 + 1, in: now) })
                    var more: [String] = []
                    if all.count > some.count { more.append("There are more: these are the first 1,000 rows.") }
                    if fitting.count < some.count { more.append("From row \(fitting.count + 1) on no value was read: one call reads 1 MB at most.") }
                    return more.isEmpty ? [rows] : [rows, .text(more.joined(separator: " "))]
                }
            },
            call("list.row", "list.row(which) gives one row of your list, by its number from the top or by its name.",
                 "local row = list.row(1)\nif row then print(row.name, row.kind) end") { given, run in
                let key = try key(given)
                return try learn(run) { turn in
                    switch try await find(key, turn) {
                    case .found(let one): [row(one.id, one.number, in: one.list)]
                    case .not(let why): miss(why)
                    }
                }
            },
            call("list.value", "list.value(which) reads the value of a row now: a number, or for texts, bytes and bits a text as the list shows it.", "print(list.value(1))") { given, run in
                let key = try key(given)
                return try learn(run) { turn in
                    switch try await find(key, turn) {
                    case .not(let why): return miss(why)
                    case .found(let one):
                        if let value = value(one.id, in: one.list) { return [value] }
                        if case .nowhere(let fault)? = one.list.address(of: one.id) { return miss(PlaceWords.fault(fault)) }
                        return miss(address(one.id, in: one.list).map(ProcessLabScriptWords.cannotRead) ?? "This row is a group and has no value.")
                    }
                }
            },
        ]
    }

    // MARK: the person

    private static func talk(_ world: any ProcessLabScriptWorld, _ learn: @escaping Learn) -> [ProcessLabScriptCall] {
        [
            call("show", "show(address) brings an address up in the window Bytes, if that is open and nothing is being typed there; the window stays where it is on your screen.", "show(target.libraries()[1].address)") { given, run in
                let at = try given.address()
                return try learn(run) { turn in
                    turn.world.show(at).map(miss) ?? [.flag(true)]
                }
            },
            call("ask", "ask(text) asks you and gives true for Yes and false for No; ask(text, usual) gives the text you type, where usual stands at first. One question each second at most.",
                 "if ask(\"Go on?\") then print(ask(\"How many?\", \"10\")) end") { given, run in
                let text = try given.text(1, "a text to ask"), usual = try given.usual(2)
                let question = ProcessLabScriptQuestion(script: run.name, text: text, usual: usual)
                guard !question.text.isEmpty else { throw ProcessLabScriptFail(sentence: "ask needs a text that can be seen.") }
                // The second of an every does not run while a person thinks.
                given.lua.beginWait()
                defer { given.lua.endWait() }
                let reply = run.waitForPerson {
                    let turn = ProcessLabScriptTurn(run: run, world: world)
                    guard turn.isMine else { return ProcessLabScriptReply.not(ProcessLabScriptWords.gone) }
                    return await world.desk.ask(question) { turn.isMine }
                }
                switch reply ?? .not(ProcessLabScriptWords.gone) {
                case .stop:
                    run.halt()
                    throw ProcessLabScriptFail(sentence: ProcessLabScriptWords.gone)
                case .yes: return [.flag(true)]
                case .no: return [.flag(false)]
                case .text(let typed): return [.text(typed)]
                case .not(let why): return miss(why)
                }
            },
        ]
    }
}
