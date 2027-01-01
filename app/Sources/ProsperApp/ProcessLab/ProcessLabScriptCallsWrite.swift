import Foundation
import LuaRuntime
import ProcessMemoryCore

/// #3592: the calls that write. Each checks its values on the script's thread, and everything else is the hand's (ProcessLabHand.write).
extension ProcessLabScriptCall {
    /// One number of a script, with all its digits.
    enum Typed: Equatable, Sendable { case whole(Int64), decimal(Double), text([UInt8]) }

    static func writing(_ world: any ProcessLabScriptWorld) -> [ProcessLabScriptCall] {
        [
            call("write", "write(address, value, kind) writes a number there and gives true, or nil and why not; the kind is one of \(Number.names.joined(separator: ", ")), int32 if left out. You are asked once for each run. A wrong value can make the program crash or lose what it has not saved.",
                 "local row = list.rows()[1]\nif row and row.address then print(write(row.address, 100, \"int32\")) end") { given, run in
                let at = try given.address(), kind = try given.number(3), bytes = try given.bytes(try given.typed(2, kind), kind)
                guard last(at, kind.size) != nil else { return miss(ProcessLabScriptWords.pastEndToWrite(at)) }
                return try write(world, given, run, [ProcessLabScriptWrite(address: at, bytes: bytes, kind: kind.kept)])
            },
            call("writeall", "writeall(addresses, values, kind) writes up to 10,000 numbers, each at the address in the same place of the first table: all or none. If one fails on the way, those before it are put back, and the sentence says how many could not be.",
                 "local row = list.rows()[1]\nif row and row.address then print(writeall({row.address, row.address + 4}, {1, 2}, \"int32\")) end") { given, run in
                let places = try given.places(), kind = try given.number(3), values = try given.numbers(places.count)
                let writes = try zip(places, values).map { ProcessLabScriptWrite(address: $0, bytes: try given.bytes($1, kind), kind: kind.kept) }
                if let far = places.first(where: { last($0, kind.size) == nil }) { return miss(ProcessLabScriptWords.pastEndToWrite(far)) }
                let sorted = places.sorted()
                if zip(sorted, sorted.dropFirst()).contains(where: { $1 - $0 < UInt64(kind.size) }) { throw ProcessLabScriptFail(sentence: "writeall needs places that do not overlap, each of them once.") }
                return try write(world, given, run, writes)
            },
            call("writetext", "writetext(address, text, form) writes a text and a zero behind it; the form is utf8, or utf16 if you say so. It looks at no length: what stands behind the old text is written over.",
                 "local row = list.rows()[1]\nif row and row.address then print(writetext(row.address, \"Hi\")) end") { given, run in
                let at = try given.address(), typed = try given.encoded(2, "a text without a zero in it, of 1,048,576 bytes at most, as its second value"), form = try given.form(3)
                guard !typed.contains(0), let text = String(validating: typed, as: UTF8.self) else { throw given.fail("a text without a zero in it as its second value") }
                let bytes: [UInt8] = switch form {
                case .utf8: typed + [0]
                case .utf16: text.utf16.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8(truncatingIfNeeded: $0 >> 8)] } + [0, 0]
                }
                return try write(world, given, run, at, bytes)
            },
            call("writebytes", "writebytes(address, bytes) writes a text of bytes, 1,048,576 at most, such as string.pack or readbytes gives.",
                 "local row = list.rows()[1]\nif row and row.address then print(writebytes(row.address, \"\\1\\2\\3\\4\")) end") { given, run in
                let at = try given.address(), needs = "a text of 1 to 1,048,576 bytes as its second value", bytes = try given.encoded(2, needs)
                guard !bytes.isEmpty else { throw given.fail(needs) }
                return try write(world, given, run, at, bytes)
            },
            call("list.set", "list.set(which, value) writes the value of a row of your list, by its number from the top or by its name: a number, or for texts, bytes and bits a text as you would type it there. It is no step of the list's Undo.",
                 "print(list.set(1, 100))") { given, run in
                let key = try key(given), value = try given.value(2)
                return try write(world, given, run) { turn in
                    switch try await find(key, turn) {
                    case .not(let why): .not(why)
                    case .found(let row): made(row.id, in: row.list, value)
                    }
                }
            },
            call("list.hold", "list.hold(which, value) holds a row of your list at this value, or at the one it has now if you leave it out, and gives true, or nil and why not. The value is written again whenever the program changes it. All that is held is let go when the run ends or you press Stop. What you hold yourself, and what you let go, it does not hold.",
                 "print(list.hold(1, 100))\nwait(5000)\nprint(list.letgo(1))") { given, run in
                let key = try key(given), value = given.isMissing(2) ? nil : try given.value(2)
                return try act(world, given, run) { turn in
                    try await turn.hold { await wish { try await held(key, value, turn) } }
                }
            },
            call("list.letgo", "list.letgo(which) lets go of a row of your list that this run holds, and of no other.",
                 "print(list.hold(1))\nprint(list.letgo(1))") { given, run in
                let key = try key(given)
                return try act(world, given, run) { turn in
                    try await turn.letGo {
                        await wish {
                            switch try await find(key, turn) {
                            case .not(let why): .not(why)
                            // By its row alone: it may have no address now.
                            case .found(let row): .value(row: row.id, at: 0, .number(.uint8), bytes: nil)
                            }
                        }
                    }
                }
            },
            call("hold", "hold(address, value, kind) holds a number at a place without a row, as list.hold does; the kind is int32 if left out.",
                 "local row = list.rows()[1]\nif row and row.address then print(hold(row.address, 100, \"int32\")) end\nwait(5000)") { given, run in
                let at = try given.address(), kind = try given.number(3), bytes = try given.bytes(try given.typed(2, kind), kind)
                guard last(at, kind.size) != nil else { return miss(ProcessLabScriptWords.pastEndToWrite(at)) }
                return try act(world, given, run) { turn in try await turn.hold { .value(row: nil, at: at, kind.kept, bytes: bytes) } }
            },
            call("letgo", "letgo(address) lets go of what this run holds at this address, and of no other.",
                 "local row = list.rows()[1]\nif row and row.address then\n  print(hold(row.address, 100))\n  print(letgo(row.address))\nend") { given, run in
                let at = try given.address()
                return try act(world, given, run) { turn in try await turn.letGo { .value(row: nil, at: at, .number(.uint8), bytes: nil) } }
            },
        ]
    }

    // MARK: on the script's thread

    private static func write(_ world: any ProcessLabScriptWorld, _ given: Given, _ run: ProcessLabScriptRun, _ writes: [ProcessLabScriptWrite]) throws -> [Value] {
        try write(world, given, run) { _ in .writes(writes) }
    }
    /// As many places as the tool takes the bytes in.
    private static func write(_ world: any ProcessLabScriptWorld, _ given: Given, _ run: ProcessLabScriptRun, _ at: UInt64, _ bytes: [UInt8]) throws -> [Value] {
        guard last(at, bytes.count) != nil else { return miss(ProcessLabScriptWords.pastEndToWrite(at)) }
        return try write(world, given, run, stride(from: 0, to: bytes.count, by: MemoryChange.longest).compactMap { from in
            let part = Array(bytes[from..<min(from + MemoryChange.longest, bytes.count)])
            return KeptLength(part.count).map { ProcessLabScriptWrite(address: at + UInt64(from), bytes: part, kind: .bytes($0)) }
        })
    }

    /// Writes, and asks the person what has to be asked: this script's question and then that of the program, each once in a run. While it
    /// stands there the second of an every does not run, and nothing of this script waits at the tool or in the hand.
    private static func write(_ world: any ProcessLabScriptWorld, _ given: Given, _ run: ProcessLabScriptRun,
                              _ make: @escaping @MainActor @Sendable (ProcessLabScriptTurn) async throws -> ProcessLabScriptMade) throws -> [Value] {
        try act(world, given, run) { turn in
            try await turn.write { do { return try await make(turn) } catch { return .wrong((error as? ProcessLabScriptFail)?.sentence ?? ProcessLabScriptWords.gone) } }
        }
    }
    /// #3597: the same for one that holds.
    private static func act(_ world: any ProcessLabScriptWorld, _ given: Given, _ run: ProcessLabScriptRun,
                            _ body: @escaping @MainActor @Sendable (ProcessLabScriptTurn) async throws -> ProcessLabScriptWrote) throws -> [Value] {
        while true {
            let wrote = try learn(world, run, body)
            switch wrote {
            case .done: return [.flag(true)]
            case .not(let why): return miss(why)
            case .wrong(let why): throw ProcessLabScriptFail(sentence: why)
            case .gone: throw ProcessLabScriptFail(sentence: ProcessLabScriptWords.gone)
            case .asksScript: if let why = try ask(world, given, run) { return miss(why) }
            case .asksProgram:
                given.lua.beginWait()
                defer { given.lua.endWait() }
                guard run.wait(for: { await ProcessLabScriptTurn(run: run, world: world).askProgram() }) != nil else { throw ProcessLabScriptFail(sentence: ProcessLabScriptWords.gone) }
            }
        }
    }

    /// nil: the person has answered, and the run knows it. Else why there was no answer.
    private static func ask(_ world: any ProcessLabScriptWorld, _ given: Given, _ run: ProcessLabScriptRun) throws -> String? {
        given.lua.beginWait()
        defer { given.lua.endWait() }
        let reply = run.waitForPerson { () -> ProcessLabScriptReply in
            let turn = ProcessLabScriptTurn(run: run, world: world)
            guard turn.isMine else { return .not(ProcessLabScriptWords.gone) }
            let reply = await world.desk.ask(ProcessLabScriptQuestion(script: run.name, changes: world.programName)) { turn.isMine }
            // What comes after Stop is no answer.
            if turn.isMine, reply == .yes || reply == .no { run.way?.answer = reply == .yes }
            return reply
        }
        switch reply {
        case .yes?, .no?: return nil
        case .not(let why)?: return why
        case .stop?, .text?: run.halt()
        case nil: break
        }
        throw ProcessLabScriptFail(sentence: ProcessLabScriptWords.gone)
    }

    // MARK: a row of the list

    @MainActor private static func wish(_ make: () async throws -> ProcessLabScriptWish) async -> ProcessLabScriptWish {
        do { return try await make() } catch { return .wrong((error as? ProcessLabScriptFail)?.sentence ?? ProcessLabScriptWords.gone) }
    }
    /// #3597: what is held for this row: the value, or the one that it has now.
    @MainActor private static func held(_ key: Key, _ value: Typed?, _ turn: ProcessLabScriptTurn) async throws -> ProcessLabScriptWish {
        let row: (id: KeptID, number: Int, list: KeptList)
        switch try await find(key, turn) {
        case .not(let why): return .not(why)
        case .found(let found): row = found
        }
        if let value {
            switch made(row.id, in: row.list, value, for: "list.hold") {
            case .not(let why): return .not(why)
            case .wrong(let why): return .wrong(why)
            case .writes(let all): return all.first.map { .value(row: row.id, at: $0.address, $0.kind, bytes: $0.bytes) } ?? .not(KeptWords.miss(.cannotBeRead))
            }
        }
        guard let kind = row.list[row.id]?.data?.kind else { return .not(KeptWords.miss(.group)) }
        guard let at = address(row.id, in: row.list) else {
            if case .nowhere(let fault)? = row.list.address(of: row.id) { return .not(PlaceWords.fault(fault)) }
            return .not(ProcessLabScriptWords.noAddress)
        }
        return .value(row: row.id, at: at, kind, bytes: nil)
    }

    /// What is written for a value of this row, as it is now.
    @MainActor private static func made(_ id: KeptID, in list: KeptList, _ value: Typed, for call: String = "list.set") -> ProcessLabScriptMade {
        guard let data = list[id]?.data else { return .not(KeptWords.miss(.group)) }
        guard let at = address(id, in: list) else {
            if case .nowhere(let fault)? = list.address(of: id) { return .not(PlaceWords.fault(fault)) }
            return .not(ProcessLabScriptWords.noAddress)
        }
        guard last(at, data.kind.size) != nil else { return .not(ProcessLabScriptWords.pastEndToWrite(at)) }
        if case .number(let type) = data.kind {
            guard let bytes = Number.type(type).bytes(value) else { return .wrong("\(call) needs \(Number.type(type).needs) for this row.") }
            return .writes([ProcessLabScriptWrite(address: at, bytes: bytes, kind: data.kind)])
        }
        let typed: String
        switch value {
        case .whole(let number): typed = String(number)
        case .decimal(let number): typed = "\(number)"
        case .text(let bytes):
            guard let text = String(validating: bytes, as: UTF8.self) else { return .wrong("\(call) needs a text that can be read.") }
            typed = text
        }
        if case .text = data.kind, case .text = value {} else if case .text = data.kind { return .wrong("\(call) needs a text for this row.") }
        var copy = list
        let locale = Locale(identifier: MemorySearch.locale)
        do throws(KeptRefusal) {
            let plan = try copy.plan(typed, for: [id], locale: locale)
            guard let write = plan.writes.first else { return .not(KeptWords.miss(plan.missed.first?.reason ?? .cannotBeRead)) }
            return .writes([ProcessLabScriptWrite(address: write.address, bytes: write.bytes, kind: write.kind)])
        } catch { return .wrong(KeptWords.refusal(error, locale: locale)) }
    }
}

extension ProcessLabScriptCall.Number {
    var kept: KeptKind { if case .type(let type) = self { .number(type) } else { .number(.uint64) } }
    /// For the sentences.
    var needs: String {
        switch self {
        case .address: "a whole number"
        case .type(let type):
            switch type {
            case .int8: "a whole number from -128 to 127"
            case .int16: "a whole number from -32,768 to 32,767"
            case .int32: "a whole number from -2,147,483,648 to 2,147,483,647"
            case .uint8: "a whole number from 0 to 255"
            case .uint16: "a whole number from 0 to 65,535"
            case .uint32: "a whole number from 0 to 4,294,967,295"
            case .int64, .uint64: "a whole number"
            case .float, .double: "a number that fits into a \(type.rawValue)"
            }
        }
    }

    /// nil: it does not fit. A whole number never goes through a decimal one, and an uint64 goes by its bits, as `read` gives it.
    func bytes(_ value: ProcessLabScriptCall.Typed) -> [UInt8]? {
        func little<Whole: FixedWidthInteger>(_ number: Whole) -> [UInt8] { withUnsafeBytes(of: number.littleEndian) { Array($0) } }
        if case .type(let type) = self, type == .float || type == .double {
            let number: Double
            switch value {
            case .decimal(let given): number = given
            case .whole(let given):
                guard let exact = Double(exactly: given) else { return nil }
                number = exact
            case .text: return nil
            }
            if type == .double { return little(number.bitPattern) }
            let short = Float(number)
            return short.isInfinite && !number.isInfinite ? nil : little(short.bitPattern)
        }
        guard case .whole(let number) = value else { return nil }
        guard case .type(let type) = self else { return little(number) }
        return switch type {
        case .int8: Int8(exactly: number).map(little)
        case .int16: Int16(exactly: number).map(little)
        case .int32: Int32(exactly: number).map(little)
        case .uint8: UInt8(exactly: number).map(little)
        case .uint16: UInt16(exactly: number).map(little)
        case .uint32: UInt32(exactly: number).map(little)
        case .int64, .uint64: little(number)
        case .float, .double: nil
        }
    }
}

extension ProcessLabScriptCall.Given {
    private typealias Typed = ProcessLabScriptCall.Typed

    func bytes(_ value: ProcessLabScriptCall.Typed, _ kind: ProcessLabScriptCall.Number) throws -> [UInt8] {
        guard let bytes = kind.bytes(value) else { throw fail("\(kind.needs) as its value") }
        return bytes
    }
    private func number(at: Int32) -> Typed? {
        if let whole = lua.integerArgument(at) { return .whole(whole) }
        // A text is none, although the language would read it as one: our own lines put a sign before it that no number has.
        return lua.numberArgument(at).map(Typed.decimal)
    }
    func typed(_ at: Int32, _ kind: ProcessLabScriptCall.Number) throws -> ProcessLabScriptCall.Typed {
        guard let number = number(at: at) else { throw fail("\(kind.needs) as its value") }
        return number
    }
    /// The digits that our own lines make of a text: see `value` there.
    func encoded(_ at: Int32, _ needs: String) throws -> [UInt8] {
        guard let text = lua.stringArgument(at), text.hasPrefix("\u{1}") else { throw fail(needs) }
        let signs = Array(text.utf8.dropFirst())
        guard signs.count.isMultiple(of: 2), signs.count <= 2 * ProcessLabScriptCall.mostBytes else { throw fail(needs) }
        func half(_ sign: UInt8) -> UInt8? {
            switch sign {
            case 48...57: sign - 48
            case 97...102: sign - 87
            default: nil
            }
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(signs.count / 2)
        for at in stride(from: 0, to: signs.count, by: 2) {
            guard let high = half(signs[at]), let low = half(signs[at + 1]) else { throw fail(needs) }
            bytes.append(high << 4 | low)
        }
        return bytes
    }
    func value(_ at: Int32) throws -> ProcessLabScriptCall.Typed {
        if let number = number(at: at) { return number }
        return .text(try encoded(at, "a number or a text as its second value"))
    }
    /// As our own lines write a table of numbers.
    func numbers(_ count: Int) throws -> [ProcessLabScriptCall.Typed] {
        let needs = "a second table with as many numbers as there are addresses"
        guard let text = lua.stringArgument(2), text.hasPrefix("\u{1}") else { throw fail(needs) }
        let parts = text.dropFirst().split(separator: ",", omittingEmptySubsequences: false)
        let all = parts.compactMap { part in Int64(part).map(Typed.whole) ?? Double(part).map(Typed.decimal) }
        guard all.count == parts.count, all.count == count else { throw fail(needs) }
        return all
    }
}

extension ProcessLabScriptCall.Typed: SizesOnly {
    var sizes: String { if case .text(let bytes) = self { "\(bytes.count) bytes" } else { "a number" } }
}

extension ProcessLabScriptWords {
    static let noAddress = "This row has no address now."
}
