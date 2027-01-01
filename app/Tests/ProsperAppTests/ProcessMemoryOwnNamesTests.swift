import Foundation
@testable import ProcessMemoryCore
import XCTest

/// Made-up libraries for the rows of #3427, and the same ones as whoever answers for modules, symbols and memory.
struct OwnNamesRig: AddressNames, Sendable {
    static let program: UInt64 = 0x1_0000_0000, foo: UInt64 = 0x2_0000_0000, bar: UInt64 = 0x3_0000_0000
    static let build = UUID(uuid: (1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))
    static let fooBuild = UUID(uuid: (2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2))
    static let newBuild = UUID(uuid: (3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3))
    static let run = OwnNameRun(pid: 40, start: 1_000), nextRun = OwnNameRun(pid: 40, start: 2_000)

    var libraries: [OwnNameLibrary] = [
        library("/Apps/Game", program, build, isProgram: true), library("/Libs/libfoo.dylib", foo, fooBuild), library("/Libs/libbar.dylib", bar, nil),
    ]
    var run = Self.run
    var memory: [UInt64: AddressPointer] = [:]
    var symbols: [String: UInt64] = ["main": program + 0x100]

    /// Code at the start, data further on, a hole between.
    static func library(_ path: String, _ start: UInt64, _ build: UUID?, isProgram: Bool = false) -> OwnNameLibrary {
        OwnNameLibrary(path: path, start: start, build: build, isProgram: isProgram, parts: [(start, 0x4000), (start + 0x8000, 0x4000)])
    }

    var ground: OwnNameGround { OwnNameGround(run: run, libraries: libraries) }

    func own(_ name: String) -> AddressFound { .none }
    func modules(_ library: PlaceLibrary) -> AddressFound {
        AddressFound(libraries.filter {
            if case .named(let name) = library { $0.path == name || $0.path.hasSuffix("/" + name) } else { $0.isProgram }
        }.map { AddressMatch(kind: .module, name: PlaceLibraries.lastPart($0.path), library: library, value: $0.start) })
    }
    func symbols(_ name: String, in library: PlaceLibrary?) -> AddressFound {
        AddressFound(symbols[name].map { [AddressMatch(kind: .symbol, name: name, library: .program, value: $0)] } ?? [])
    }
    func segments(_ name: String, of library: PlaceLibrary) -> AddressFound { .none }
    func pointer(at address: UInt64) -> AddressPointer { memory[address] ?? .unreadable }
    func similar(to word: String, in library: PlaceLibrary?) -> [AddressMatch] { [] }
    func candidates(for typed: String, in library: PlaceLibrary?) -> [AddressMatch] { [] }

    func names(_ limits: OwnNamesLimits = OwnNamesLimits()) -> OwnNames {
        var names = OwnNames(limits: limits)
        names.setGround(ground)
        return names
    }
}

/// #3427: own names for addresses. Made-up libraries only.
final class ProcessMemoryOwnNamesTests: XCTestCase {
    private let english = Locale(identifier: "en_US")
    private typealias Rig = OwnNamesRig

    private func refusal(_ body: () throws -> Void) -> OwnNameRefusal? {
        do { try body(); return nil } catch { return error as? OwnNameRefusal }
    }

    private func rule(_ text: String) -> OwnNameRefusal? { refusal { _ = try OwnNameRule(text) } }

    /// All that can be seen of the names, to compare before and after.
    private func picture(_ names: OwnNames) -> [String] {
        names.ids.map { id in
            guard let one = names[id] else { return "" }
            let place = switch one.place {
            case .fixed(let library, let build, let offset): "\(library) \(build) \(offset.value)"
            case .workedOut(let text, let builds, let run): "\(text) \(builds.map(\.uuidString).sorted()) \(run?.start ?? 0)"
            case .thisRun(let address, let run): "\(address) \(run.start)"
            }
            return "\(id.number) \(one.name)|\(one.note)|\(one.color?.rawValue ?? "")|\(place)"
        }
    }

    // MARK: What a name may be

    func testWhatANameMayBe() throws {
        XCTAssertEqual(rule(""), .empty)
        XCTAssertEqual(rule(" \t\n "), .empty)
        XCTAssertEqual(rule("\u{2800}\u{2800}"), .empty)
        XCTAssertNil(rule(String(repeating: "n", count: 200)))
        XCTAssertEqual(rule(String(repeating: "n", count: 201)), .tooLong(limit: 200))
        for hidden in ["evil\u{202E}eman", "a\u{200B}b", "a\u{0007}b", "a\nb", "a\u{3164}b", "a\u{2066}b", "a\u{AD}b"] {
            XCTAssertEqual(rule(hidden), .hiddenSign, hidden.debugDescription)
        }
        for register in ["x5", "X31", "sp", "PC", "lr", "fp"] { XCTAssertEqual(rule(register), .register, register) }
        for plain in ["playerHealth", "x32", "xy", "player_2", "größe", "x+5"] { XCTAssertNil(rule(plain), plain) }
        XCTAssertNil(rule("👨\u{200D}👩\u{200D}👧"))
        XCTAssertEqual(try OwnNameRule("  my health ").name, "my health")
        XCTAssertEqual(try OwnNameRule("my health").written, "\"my health\"")
        XCTAssertEqual(try OwnNameRule("a\"b").written, "\"a\"\"b\"")
        XCTAssertFalse(try OwnNameRule("playerHealth").needsQuotes)
        let number = try OwnNameRule("cafe")
        XCTAssertTrue(number.readsAsNumber && number.needsQuotes)
        XCTAssertEqual(OwnNamesWords.hint(number), "Without quotes this is read as a number. In an address, type \"cafe\".")
        XCTAssertTrue(try OwnNameRule("program").needsQuotes)
        XCTAssertFalse(try OwnNameRule("program").readsAsNumber)
    }

    func testCapitalAndSmallLettersAreOneName() throws {
        let rig = Rig()
        var names = rig.names()
        let id = try names.add("Größe", at: Rig.program + 0x10)
        XCTAssertEqual(refusal { try names.add("gRÖSSE".replacingOccurrences(of: "SS", with: "ß"), at: Rig.program) }, .taken)
        // A letter and its mark apart are the same letter.
        XCTAssertEqual(refusal { try names.add("Gro\u{308}ße", at: Rig.program) }, .taken)
        XCTAssertEqual(names.id(of: "GRÖßE"), id)
        XCTAssertEqual(AddressText("[größe]").workedOut(with: OwnNamesAnswers(names, others: rig)).outcome,
                       .unreadable(0..<7, bracket: 1, at: Rig.program + 0x10))
        try names.rename(id, to: "GRÖßE")
        XCTAssertEqual(names[id]?.name, "GRÖßE")
        XCTAssertEqual(names.count, 1)
    }

    // MARK: Marks

    func testANewPlaceGetsItsMarkByItself() throws {
        var rig = Rig()
        rig.memory = [Rig.program + 0x8000: .value(0x5000), 0x7000: .value(0x7100)]
        var names = rig.names()
        func place(_ text: String) throws -> OwnNamePlace? {
            let id = try names.add("n\(names.count)", at: text, with: rig)
            return names[id]?.place
        }
        let health = try names.add("health", at: "program+8010", with: rig)
        XCTAssertEqual(names[health]?.place, .fixed(.program, build: Rig.build, offset: PlaceDistance(0x8010)))
        XCTAssertEqual(try place("200000020"), .fixed(.named("libfoo.dylib"), build: Rig.fooBuild, offset: PlaceDistance(0x20)))
        XCTAssertEqual(try place("main+8"), .fixed(.program, build: Rig.build, offset: PlaceDistance(0x108)))
        XCTAssertEqual(try place("[program+8000]+8"), .workedOut("[program+8000]+8", builds: [Rig.build], run: nil))
        XCTAssertEqual(try place(" health + 4 "), .workedOut("health + 4", builds: [], run: nil))
        XCTAssertEqual(try place("5000"), .thisRun(0x5000, Rig.run))
        // Between two parts of a library, and in one that has no build id.
        XCTAssertEqual(try place("program+5000"), .thisRun(Rig.program + 0x5000, Rig.run))
        XCTAssertEqual(try place("libbar.dylib+10"), .thisRun(Rig.bar + 0x10, Rig.run))
        // Only numbers lead there: they mean something for this run only.
        XCTAssertEqual(try place("[7000]"), .workedOut("[7000]", builds: [], run: Rig.run))
        XCTAssertEqual(refusal { _ = try place("[health+") }.map { if case .address(.mistake) = $0 { true } else { false } }, true)
        XCTAssertEqual(refusal { _ = try place("") }, .address(.empty))
        names.setGround(nil)
        XCTAssertEqual(refusal { _ = try place("5000") }, .noProgram)
        XCTAssertEqual(refusal { try names.add("late", at: 0x5000) }, .noProgram)
    }

    // MARK: Changes

    func testARefusedChangeLeavesEverythingAsItWas() throws {
        var rig = Rig()
        rig.memory = [Rig.program + 0x8000: .value(0x5000)]
        var names = rig.names()
        let health = try names.add("health", at: "program+8000", note: "mine", color: .red, with: rig)
        let ammo = try names.add("ammo", at: "[health]+8", with: rig)
        names.workOut(with: rig)
        let before = picture(names), act = names.undoAct
        let long = String(repeating: "n", count: 10_001)
        let refused: [(OwnNameRefusal?, () throws -> Void)] = [
            (.taken, { try names.add("HEALTH", at: "program+10", with: rig) }),
            (nil, { try names.add("health", at: "nowhere at all", with: rig) }),
            (nil, { try names.setPlace(health, to: "missing+10", with: rig) }),
            (.circle, { try names.setPlace(health, to: "[ammo]", with: rig) }),
            (.taken, { try names.rename(health, to: "Ammo") }),
            (.register, { try names.rename(health, to: "x0") }),
            (.noteTooLong(limit: 10_000), { try names.setNote([health], long) }),
            (.nothingChosen, { try names.delete([]) }),
            (.nothingChosen, { try names.setColor([OwnNameID(number: 99)], .blue) }),
            (.noSuchName, { try names.rename(OwnNameID(number: 99), to: "other") }),
            (.nothingToConfirm, { try names.confirm([health, ammo], with: rig) }),
        ]
        for (at, (reason, body)) in refused.enumerated() {
            let found = refusal(body)
            XCTAssertTrue(found != nil, "\(at)")
            if let reason { XCTAssertTrue(found == reason, "\(at)") }
            XCTAssertEqual(picture(names), before, "\(at)")
            XCTAssertEqual(names.undoAct, act)
        }
        XCTAssertEqual(names.mayBeWritten(health), Rig.program + 0x8000)
        XCTAssertEqual(names.mayBeWritten(ammo), 0x5008)
    }

    func testARenameGoesThroughTheTextsOfOthers() throws {
        var rig = Rig()
        rig.memory = [Rig.program + 0x8000: .value(0x5000)]
        var names = rig.names()
        let base = try names.add("base", at: "program+8000", with: rig)
        let ammo = try names.add("ammo", at: "[Base]+base-\"base\"", with: rig)
        names.workOut(with: rig)
        XCTAssertEqual(names.mayBeWritten(ammo), 0x5000)
        try names.rename(base, to: "my base")
        XCTAssertEqual(names[ammo]?.place, .workedOut("[\"my base\"]+\"my base\"-\"my base\"", builds: [], run: nil))
        // Not written to before it is worked out again.
        XCTAssertEqual(names.state(of: ammo), .loading)
        XCTAssertNil(names.mayBeWritten(ammo))
        names.workOut(with: rig)
        XCTAssertEqual(names.mayBeWritten(ammo), 0x5000)
        XCTAssertEqual(names.undoAct, OwnNameAct(kind: .name, names: 1))
        XCTAssertTrue(names.undo())
        XCTAssertEqual(names[ammo]?.place, .workedOut("[Base]+base-\"base\"", builds: [], run: nil))
        try names.setPlace(ammo, to: "base" + String(repeating: "+1", count: 60) + String(repeating: " ", count: 850) + "+1", with: rig)
        let before = picture(names)
        XCTAssertEqual(refusal { try names.rename(base, to: String(repeating: "n", count: 200)) }, .textTooLong(limit: 1_024))
        XCTAssertEqual(picture(names), before)
    }

    func testDeletingAllCanBeUndone() throws {
        let rig = Rig()
        var names = rig.names()
        for at in 0..<200 { try names.add("name \(at)", at: Rig.program + UInt64(at)) }
        let before = picture(names)
        try names.deleteAll()
        XCTAssertEqual(names.count, 0)
        XCTAssertEqual(names.names(at: Rig.program), [])
        XCTAssertEqual(OwnNamesWords.act(try XCTUnwrap(names.undoAct), locale: english), "Delete 200 Names")
        XCTAssertTrue(names.undo())
        XCTAssertEqual(picture(names), before)
        XCTAssertEqual(names.names(at: Rig.program + 7).first, names.id(of: "name 7"))
        XCTAssertTrue(names.redo())
        XCTAssertEqual(names.count, 0)
        XCTAssertFalse(names.redo())
    }

    func testLimits() throws {
        let rig = Rig()
        var limits = OwnNamesLimits()
        XCTAssertEqual(limits.names, 100_000)
        XCTAssertEqual(limits.steps, 100)
        (limits.names, limits.steps) = (3, 2)
        var names = rig.names(limits)
        for at in 0..<3 { try names.add("n\(at)", at: UInt64(at)) }
        XCTAssertEqual(refusal { try names.add("n3", at: 3) }, .tooMany(limit: 3))
        XCTAssertEqual(names.count, 3)
        XCTAssertTrue(names.undo())
        XCTAssertTrue(names.undo())
        XCTAssertFalse(names.undo())
        XCTAssertEqual(names.count, 1)
    }

    // MARK: Answers

    func testAnswersForAnAddressField() throws {
        let rig = Rig()
        var names = rig.names()
        try names.add("playerHealth", at: Rig.program + 0x8000)
        try names.add("my place", at: Rig.program + 0x8100)
        try names.add("cafe", at: Rig.program + 0x8200)
        try names.add("Main", at: Rig.program + 0x8300)
        let answers = OwnNamesAnswers(names, others: rig)
        func outcome(_ text: String) -> AddressOutcome { AddressText(text).workedOut(with: answers).outcome }
        XCTAssertEqual(outcome("PLAYERHEALTH+8"), .value(Rig.program + 0x8008))
        XCTAssertEqual(outcome("\"my place\""), .value(Rig.program + 0x8100))
        XCTAssertEqual(outcome("\"cafe\""), .value(Rig.program + 0x8200))
        // An own name comes before a function.
        XCTAssertEqual(outcome("main"), .value(Rig.program + 0x8300))
        let number = AddressText("cafe").workedOut(with: answers)
        XCTAssertEqual(number.outcome, .value(0xCAFE))
        XCTAssertEqual(number.taken.map(\.text), ["\"cafe\""])
        guard case .unknown(_, _, let near) = outcome("playerHaelth") else { return XCTFail("not unknown") }
        XCTAssertEqual(near.map(\.text), ["playerHealth"])
        guard case .mistake(_, let fix) = outcome("my place+4") else { return XCTFail("no mistake") }
        XCTAssertEqual(fix?.text, "\"my place\"")
        let rows = AddressText("pla").suggestions(at: 3, with: answers)?.rows.map(\.text)
        XCTAssertEqual(rows, ["playerHealth", "\"my place\""])
    }

    func testFromAnAddressToItsName() throws {
        let rig = Rig()
        var names = rig.names()
        let first = try names.add("first", at: Rig.program + 0x8000), second = try names.add("second", at: Rig.program + 0x8000)
        let last = try names.add("last", at: Rig.program + 0xBFF8)
        let heap = try names.add("heap", at: 0x5000)
        XCTAssertEqual(names.names(at: Rig.program + 0x8000), [first, second])
        XCTAssertEqual(names.names(at: Rig.program + 0x8001), [])
        XCTAssertEqual(names.near(Rig.program + 0x8000, atMost: 0), OwnNameNear(id: first, name: "first", distance: 0))
        XCTAssertEqual(names.near(Rig.program + 0x8010, atMost: 0x10), OwnNameNear(id: first, name: "first", distance: 0x10))
        XCTAssertTrue(names.near(Rig.program + 0x8011, atMost: 0x10) == nil)
        // Not over the end of its library, nor into another one.
        XCTAssertTrue(names.near(Rig.program + 0xC000, atMost: .max) == nil)
        XCTAssertTrue(names.near(Rig.foo + 0x10, atMost: .max) == nil)
        XCTAssertEqual(names.near(Rig.program + 0xBFFF, atMost: .max)?.id, last)
        XCTAssertEqual(names.near(0x5000, atMost: .max)?.id, heap)
        XCTAssertTrue(names.near(0x5001, atMost: .max) == nil)
        XCTAssertTrue(names.near(0, atMost: .max) == nil)
        try names.delete([first])
        XCTAssertEqual(names.near(Rig.program + 0x8010, atMost: 0x10)?.id, second)
        names.undo()
        XCTAssertEqual(names.names(at: Rig.program + 0x8000), [first, second])
    }

    func testACircleIsRefusedAndNeverGoneRound() throws {
        var rig = Rig()
        rig.memory = [Rig.program + 0x8000: .value(0x5000)]
        var names = rig.names()
        XCTAssertEqual(refusal { try names.add("self", at: "[self]", with: rig) }, .circle)
        var ids = [try names.add("a0", at: "program+8000", with: rig)]
        for at in 1...16 {
            names.workOut(with: rig)
            ids.append(try names.add("n\(at)", at: at == 1 ? "\"a0\"+1" : "n\(at - 1)+1", with: rig))
        }
        names.workOut(with: rig)
        XCTAssertEqual(names.mayBeWritten(ids[16]), Rig.program + 0x8010)
        XCTAssertEqual(refusal { try names.add("n17", at: "n16+1", with: rig) }, .tooDeep(limit: 16))
        XCTAssertEqual(refusal { try names.setPlace(ids[1], to: "n5", with: rig) }, .circle)

        // A file can have what is refused by hand.
        let entries: [(String, String)] = [("a", "[b]"), ("b", "[c]"), ("c", "[a]"), ("d", "a+1"), ("e", "d+1"), ("fine", "program+1"), ("one", "one")]
        var own = rig.names()
        try own.open(OwnNamesPart(reading: entries.map { .object(["name": .text($0.0 + "_"), "text": .text($0.1.replacing(/\b[a-e]\b|one/.wordBoundaryKind(.simple)) { $0.0 + "_" })]) }))
        own.workOut(with: rig)
        for name in ["a_", "b_", "c_", "one_"] { XCTAssertEqual(own.state(of: name), .nowhere(.circle), name) }
        XCTAssertEqual(own.state(of: "d_"), .nowhere(.needs("a_")))
        XCTAssertEqual(own.state(of: "e_"), .nowhere(.needs("d_")))
        XCTAssertFalse(own.needsWork)
        // A long chain, each with the one before in it many times: once each.
        var chain = rig.names()
        try chain.open(OwnNamesPart(reading: (0..<40).map { at in
            .object(["name": .text("m\(at)_"), "text": .text(at == 0 ? "program" : Array(repeating: "m\(at - 1)_", count: 60).joined(separator: "-"))])
        }))
        chain.workOut(with: rig)
        XCTAssertEqual(chain.state(of: "m16_"), .nowhere(.tooDeep(limit: 16)))
        XCTAssertEqual(chain.state(of: "m17_").map { if case .nowhere(.tooDeep) = $0 { true } else { false } }, true)
    }

    // MARK: States

    func testStatesAgainstTheLibrariesAndWhereMayBeWritten() throws {
        var rig = Rig()
        rig.memory = [Rig.foo + 0x8000: .value(0x5000)]
        var names = rig.names()
        let fixed = try names.add("fixed", at: "libfoo.dylib+8010", with: rig)
        let worked = try names.add("worked", at: "[libfoo.dylib+8000]+8", with: rig)
        let over = try names.add("over", at: "fixed+4", with: rig)
        let far = try names.add("far", at: "program+10", with: rig)
        func states(_ rig: Rig) -> [OwnNameState?] {
            names.setGround(rig.ground)
            names.workOut(with: rig)
            return [fixed, worked, over].map { names.state(of: $0) }
        }
        XCTAssertEqual(states(rig), [.here(Rig.foo + 0x8010), .here(0x5008), .here(Rig.foo + 0x8014)])

        var gone = rig
        gone.libraries.remove(at: 1)
        XCTAssertEqual(states(gone).first, .notLoaded)
        XCTAssertEqual(names.state(of: over), .nowhere(.needs("fixed")))
        XCTAssertEqual(names.state(of: worked).map { if case .nowhere(.address(.unknown)) = $0 { true } else { false } }, true)
        XCTAssertEqual(names.mayBeWritten(far), Rig.program + 0x10)

        var other = rig
        other.libraries[1] = Rig.library("/Libs/libfoo.dylib", Rig.foo, Rig.newBuild)
        XCTAssertEqual(states(other), [.otherVersion(probably: Rig.foo + 0x8010), .otherVersion(probably: 0x5008), .nowhere(.needs("fixed"))])
        for id in [fixed, worked, over] { XCTAssertNil(names.mayBeWritten(id)) }
        // Nor does a line show it or a field take it.
        XCTAssertEqual(names.names(at: Rig.foo + 0x8010), [])
        XCTAssertEqual(OwnNamesAnswers(names, others: other).own("fixed"), .none)
        XCTAssertEqual(names.state(of: "FIXED"), .otherVersion(probably: Rig.foo + 0x8010))

        // Chosen anew: right for the version that is there now, and undone, no longer.
        try names.confirm([fixed, worked, far], with: other)
        names.workOut(with: other)
        XCTAssertEqual([fixed, worked, over].map { names.mayBeWritten($0) }, [Rig.foo + 0x8010, 0x5008, Rig.foo + 0x8014])
        XCTAssertEqual(names.undoAct, OwnNameAct(kind: .confirm, names: 2))
        names.undo()
        names.workOut(with: other)
        XCTAssertNil(names.mayBeWritten(fixed))
        XCTAssertNil(names.mayBeWritten(worked))

        // The same file under another name and at another place is the same file.
        var moved = rig
        moved.libraries[1] = Rig.library("/Else/new.dylib", Rig.foo + 0x100_0000, Rig.fooBuild)
        XCTAssertEqual(states(moved).first, .here(Rig.foo + 0x100_8010))
        // Two of that name and none of that build: no guess.
        var twins = other
        twins.libraries.append(Rig.library("/Other/libfoo.dylib", 0x9_0000_0000, nil))
        XCTAssertEqual(states(twins).first, .nowhere(.severalLibraries))
        // Not as long as it was.
        var short = rig
        short.libraries[1] = OwnNameLibrary(path: "/Libs/libfoo.dylib", start: Rig.foo, build: Rig.newBuild, parts: [(Rig.foo, 0x4000)])
        XCTAssertEqual(states(short).first, .nowhere(.outsideOfLibrary))
        names.setGround(nil)
        XCTAssertEqual(names.state(of: fixed), .noProgram)
        XCTAssertEqual(states(rig), [.here(Rig.foo + 0x8010), .here(0x5008), .here(Rig.foo + 0x8014)])
    }

    func testWhatIsStillLoadingIsAskedAgain() throws {
        var rig = Rig()
        rig.memory = [Rig.program + 0x8000: .value(0x5000)]
        var names = rig.names()
        let id = try names.add("path", at: "[program+8000]", with: rig), over = try names.add("over", at: "[program+8000]+1", with: rig)
        rig.memory = [Rig.program + 0x8000: .loading]
        XCTAssertEqual(refusal { try names.add("more", at: "[program+8000]+2", with: rig) }, .address(.loading(0..<14)))
        names.workOut(with: rig, again: true)
        XCTAssertEqual(names.state(of: id), .loading)
        XCTAssertTrue(names.needsWork)
        XCTAssertEqual(names.names(at: 0x5000), [])
        rig.memory = [Rig.program + 0x8000: .value(0x6000)]
        names.workOut(with: rig)
        XCTAssertFalse(names.needsWork)
        XCTAssertEqual(names.names(at: 0x6000), [id])
        // Without `again` nothing that is worked out is read anew.
        rig.memory = [:]
        names.workOut(with: rig)
        XCTAssertEqual(names.mayBeWritten(over), 0x6001)
        names.workOut(with: rig, again: true)
        XCTAssertNil(names.mayBeWritten(over))
    }

    func testAnotherRun() throws {
        var rig = Rig()
        rig.memory = [0x7000: .value(0x7100), Rig.program + 0x8000: .value(0x5000)]
        var names = rig.names()
        let heap = try names.add("heap", at: "5000", note: "look here", with: rig), fixed = try names.add("fixed", at: "program+10", with: rig)
        let numbers = try names.add("numbers", at: "[7000]", with: rig), path = try names.add("path", at: "[program+8000]", with: rig)
        let over = try names.add("over", at: "heap+4", with: rig)
        names.workOut(with: rig)
        XCTAssertEqual(names.mayBeWritten(numbers), 0x7100)
        // Another list of the same run changes nothing of it.
        names.setGround(rig.ground)
        XCTAssertEqual(names.count, 5)
        names.setGround(nil)
        XCTAssertEqual(names.count, 5)
        rig.run = Rig.nextRun
        names.setGround(rig.ground)
        names.workOut(with: rig)
        XCTAssertTrue(names[heap] == nil)
        XCTAssertEqual(names.mayBeWritten(fixed), Rig.program + 0x10)
        XCTAssertEqual(names.mayBeWritten(path), 0x5000)
        XCTAssertEqual(names.state(of: numbers), .otherRun)
        XCTAssertNil(names.mayBeWritten(numbers))
        XCTAssertNil(names.mayBeWritten(over))
        XCTAssertEqual(names.undoAct, OwnNameAct(kind: .lastRun, names: 1))
        // Undone it is there to look at, and stays so, but is never written to.
        XCTAssertTrue(names.undo())
        names.setGround(rig.ground)
        names.workOut(with: rig)
        XCTAssertEqual(names[heap]?.note, "look here")
        XCTAssertEqual(names.state(of: heap), .otherRun)
        XCTAssertNil(names.mayBeWritten(heap))
        XCTAssertEqual(names.state(of: over), .nowhere(.needs("heap")))
        try names.setPlace(heap, to: "6000", with: rig)
        try names.setPlace(numbers, to: "[7000]", with: rig)
        names.workOut(with: rig)
        XCTAssertEqual([heap, over, numbers].map { names.mayBeWritten($0) }, [0x6000, 0x6004, 0x7100])
    }

    // MARK: Against a slow plain model

    private struct Model {
        struct One: Equatable {
            var id: OwnNameID, name: String, note = "", color: KeptColor? = nil, address: UInt64
            /// The name it counts from.
            var from: String?
        }

        var all: [One] = []

        func address(_ one: One, _ depth: Int = 0) -> UInt64? {
            guard let from = one.from else { return one.address }
            guard depth < 16, let base = all.first(where: { $0.name.lowercased() == from.lowercased() }) else { return nil }
            return address(base, depth + 1).map { $0 + one.address }
        }

        /// Whether `name` is reached from this one.
        func leads(_ from: String?, to name: String) -> Bool {
            var next = from
            while let one = next {
                if one.lowercased() == name.lowercased() { return true }
                next = all.first { $0.name.lowercased() == one.lowercased() }?.from
            }
            return false
        }

        func depth(_ from: String?) -> Int { from.map { one in 1 + depth(all.first { $0.name.lowercased() == one.lowercased() }?.from) } ?? 0 }
    }

    func testRandomStepsAgainstAPlainModel() throws {
        let rig = Rig()
        var limits = OwnNamesLimits()
        limits.steps = 10_000
        var names = rig.names(limits), dice = AddressTextDice(state: 3_427), model = Model()
        var past: [Model] = [], future: [Model] = [], added = 0
        func check(_ step: Int) {
            names.workOut(with: rig)
            XCTAssertEqual(names.ids, model.all.map(\.id), "\(step)")
            for one in model.all {
                guard let own = names[one.id] else { continue }
                XCTAssertTrue(own.name == one.name && own.note == one.note && own.color == one.color, "\(step)")
                XCTAssertEqual(names.mayBeWritten(one.id), model.address(one), "\(step)")
                XCTAssertEqual(names.id(of: one.name.uppercased()), one.id, "\(step)")
            }
        }
        for step in 0..<5_000 {
            let known = model.all.randomElement(using: &dice), before = model
            // Few enough to meet again and again.
            let name = ["Hp", "hp", "Ammo", "GOLD", "gold", "my key", "lives", "Speed"].randomElement(using: &dice)! + "\(Int.random(in: 0..<5, using: &dice))"
            let isFree = !model.all.contains { $0.name.lowercased() == name.lowercased() }
            let address = Rig.program + 0x8000 + UInt64.random(in: 0..<64, using: &dice)
            switch Int.random(in: 0..<20, using: &dice) {
            case 0..<5:
                let id = try? names.add(name, at: address)
                XCTAssertEqual(id != nil, isFree, "\(step)")
                if let id { model.all.append(.init(id: id, name: name, address: address)); added += 1 }
            case 5..<8:
                guard let known else { continue }
                let id = try? names.add(name, at: "\"\(known.name)\"+2", with: rig)
                let isRight = isFree && model.address(known) != nil && !model.leads(known.name, to: name) && model.depth(known.name) <= 16
                XCTAssertEqual(id != nil, isRight, "\(step)")
                if let id { model.all.append(.init(id: id, name: name, address: 2, from: known.name)); added += 1 }
            case 8..<10:
                guard let known, let at = model.all.firstIndex(of: known) else { continue }
                let isMine = known.name.lowercased() == name.lowercased()
                let isDone = (try? names.rename(known.id, to: name)) != nil
                XCTAssertEqual(isDone, isMine || isFree && !model.leads(known.from, to: name), "\(step)")
                guard isDone else { continue }
                model.all[at].name = name
                for other in model.all.indices where !isMine && model.all[other].from?.lowercased() == known.name.lowercased() { model.all[other].from = name }
            case 10:
                guard let known, let at = model.all.firstIndex(of: known) else { continue }
                try names.setNote([known.id], "note \(step % 3)")
                model.all[at].note = "note \(step % 3)"
            case 11:
                try? names.setColor(Set(model.all.map(\.id)), step % 2 == 0 ? .red : nil)
                for at in model.all.indices { model.all[at].color = step % 2 == 0 ? .red : nil }
            case 12:
                guard let known, let at = model.all.firstIndex(of: known) else { continue }
                try names.setPlace(known.id, to: PlaceText.hex(address), with: rig)
                (model.all[at].address, model.all[at].from) = (address, nil)
            case 13, 14:
                guard let known else { continue }
                try names.delete([known.id])
                model.all.removeAll { $0.id == known.id }
            case 15 where step % 7 == 0:
                try? names.deleteAll()
                model.all = []
            case 16, 17:
                XCTAssertEqual(names.undo(), !past.isEmpty, "\(step)")
                if let last = past.popLast() { future.append(model); model = last }
                check(step)
                continue
            case 18:
                XCTAssertEqual(names.redo(), !future.isEmpty, "\(step)")
                if let next = future.popLast() { past.append(model); model = next }
                check(step)
                continue
            default:
                let found = names.near(address, atMost: 8)
                let near = model.all.compactMap { one in model.address(one).map { (one.id, $0) } }
                    .filter { $0.1 <= address && address - $0.1 <= 8 }.max { ($0.1, $1.0) < ($1.1, $0.0) }
                XCTAssertEqual(found?.id, near?.0, "\(step)")
                XCTAssertEqual(found?.distance, near.map { address - $0.1 }, "\(step)")
                continue
            }
            if model.all != before.all { past.append(before); future = [] }
            check(step)
        }
        XCTAssertGreaterThan(added, 500)
        let end = model, endPicture = picture(names)
        while let last = past.popLast() {
            XCTAssertTrue(names.undo())
            future.append(model)
            model = last
        }
        check(-1)
        XCTAssertFalse(names.undo())
        XCTAssertEqual(names.count, 0)
        while let next = future.popLast() {
            XCTAssertTrue(names.redo())
            model = next
        }
        check(-2)
        XCTAssertFalse(names.redo())
        if model.all == end.all { XCTAssertEqual(picture(names), endPicture) }
    }

    /// The numbers are for the report; the bound only tells quick from quadratic.
    func testAHundredThousandNamesStayQuick() throws {
        let rig = Rig(), clock = ContinuousClock()
        var part = OwnNamesPart()
        part.names = (0..<99_000).map { OwnName("name\($0)_", .fixed(.program, build: Rig.build, offset: PlaceDistance(0x8000 + Int64($0 % 0x4000)))) }
        part.names += (0..<900).map { OwnName("path\($0)_", .workedOut("name\($0)_+4", builds: [], run: nil)) }
        var names = rig.names(), found = 0
        var lines: [String] = []
        func measure(_ what: String, _ times: Int, _ body: () throws -> Void) rethrows {
            let time = try clock.measure { try body() }
            lines.append("\(what): \(time / times) each of \(times)")
        }
        try measure("open", 1) { try names.open(part) }
        measure("work out", 1) { names.workOut(with: rig) }
        XCTAssertEqual(names.count, 99_900)
        try measure("add", 100) { for at in 0..<100 { try names.add("new\(at)_", at: Rig.program + 0x8000 + UInt64(at)) } }
        XCTAssertEqual(refusal { try names.add("over", at: Rig.program) }, .tooMany(limit: 100_000))
        measure("by name", 10_000) { for at in 0..<10_000 where names.id(of: "NAME\(at)_") != nil { found += 1 } }
        measure("by address", 10_000) { for at in 0..<10_000 where names.near(Rig.program + 0x8000 + UInt64(at), atMost: 16) != nil { found += 1 } }
        XCTAssertEqual(found, 20_000)
        measure("similar", 5) { for _ in 0..<5 { XCTAssertFalse(names.similar(to: "nmae17_", limit: 250).isEmpty) } }
        measure("candidates", 5) { for _ in 0..<5 { XCTAssertEqual(names.candidates(for: "me17", limit: 1_000).count, 1_000) } }
        try measure("delete all", 1) { try names.deleteAll() }
        measure("undo", 1) { names.undo() }
        XCTAssertEqual(names.count, 100_000)
        for line in lines { print("OWNNAMES \(line)") }
    }

    // MARK: Words and logs

    func testEverySentenceIsItsOwn() throws {
        let refusals: [OwnNameRefusal] = [
            .empty, .tooLong(limit: 200), .hiddenSign, .register, .taken, .noteTooLong(limit: 5), .tooMany(limit: 100_000), .nothingChosen, .noSuchName,
            .nothingToConfirm, .noProgram, .needs("hp"), .circle, .tooDeep(limit: 16), .textTooLong(limit: 1_024), .outdated, .address(.empty),
        ]
        let states: [OwnNameState] = [
            .noProgram, .notLoaded, .otherVersion(probably: 0x10), .otherRun, .loading, .nowhere(.severalLibraries), .nowhere(.outsideOfLibrary),
            .nowhere(.circle), .nowhere(.tooDeep(limit: 16)), .nowhere(.needs("hp")),
        ]
        for texts in [refusals.map { OwnNamesWords.refusal($0, locale: english) }, states.compactMap { OwnNamesWords.state($0, locale: english) }] {
            XCTAssertEqual(Set(texts).count, texts.count)
            for text in texts { XCTAssertTrue(text.hasSuffix(".") && text.count < 150, text) }
        }
        XCTAssertEqual(states.compactMap { OwnNamesWords.state($0, locale: english) }.count, states.count)
        XCTAssertNil(OwnNamesWords.state(.here(1), locale: english))
        XCTAssertEqual(OwnNamesWords.refusal(.tooMany(limit: 100_000), locale: english), "There can be 100,000 names at most.")
        XCTAssertEqual(Set(OwnNameAct.Kind.allCases.map { OwnNamesWords.act(OwnNameAct(kind: $0, names: 2), locale: english) }).count, 10)
        XCTAssertEqual(Set(OwnNamePlace.Mark.allCases.map(OwnNamesWords.mark)).count, 3)
        XCTAssertEqual(Set(OwnNamesMerge.Choice.allCases.map(OwnNamesWords.choice)).count, 3)
        XCTAssertEqual(OwnNamesWords.note("one\ntwo\u{202E}"), "one\ntwo\\u{202E}")
    }

    /// #3504
    func testANoteStandsAloneAndNoAddressTextLeadsToIt() throws {
        let rig = Rig(), at = Rig.program + 0x8000
        var names = rig.names()
        XCTAssertThrowsError(try names.add("", at: at, note: " \n")) { XCTAssertEqual($0 as? OwnNameRefusal, .empty) }
        let note = try names.add("", at: at, note: "pays"), other = try names.add(" ", at: at + 8, note: "pays too")
        XCTAssertEqual(names.count, 2, "two without a name are not the same")
        XCTAssertEqual(names.undoAct, OwnNameAct(kind: .note, names: 1))
        XCTAssertTrue(names.id(of: "") == nil && names.near(at + 4, atMost: 0x100) == nil && names.similar(to: "a", limit: 9).isEmpty && names.candidates(for: "p", limit: 9).isEmpty)
        // A name at the same address is shown before it; its note is still that of the first that has one.
        let named = try names.add("till", at: at)
        XCTAssertEqual(names.names(at: at), [named, note])
        XCTAssertEqual(names.noteID(at: at), note)
        XCTAssertEqual(names.near(at + 12, atMost: 0x100)?.name, "till", "the one between has no name")
        try names.setNote([named], "where")
        XCTAssertEqual(names.noteID(at: at), named)
        // A name can go from its note, and come to one.
        try names.add("more", at: "till+8", with: rig)
        try names.rename(named, to: " ")
        XCTAssertEqual(names[named]?.name, "")
        XCTAssertTrue(names.id(of: "till") == nil)
        names.workOut(with: rig)
        XCTAssertNil(names.state(of: "more")?.writable, "as when the name was deleted")
        try names.rename(other, to: "drawer")
        XCTAssertEqual(names.state(of: "drawer"), .here(at + 8))
        XCTAssertThrowsError(try names.rename(try XCTUnwrap(names.id(of: "more")), to: "")) { XCTAssertEqual($0 as? OwnNameRefusal, .empty) }
        // An empty note: the one alone goes, the name stays. One undo brings both back.
        try names.setNote([note, other], "")
        XCTAssertTrue(names[note] == nil)
        XCTAssertEqual(names[other]?.note, "")
        XCTAssertEqual(names[other]?.name, "drawer")
        names.undo()
        XCTAssertEqual([note, other].map { names[$0]?.note }, ["pays", "pays too"])
    }

    func testNothingOfANameReachesALog() throws {
        let rig = Rig(), secret = "secretname"
        var names = rig.names()
        let id = try names.add(secret, at: "program+8000", note: secret, with: rig)
        let own = try XCTUnwrap(names[id]), near = try XCTUnwrap(names.near(Rig.program + 0x8000, atMost: 0))
        let all: [Any] = [names, own, own.place, near, try XCTUnwrap(names.state(of: id)), OwnNameRefusal.needs(secret), OwnNameFault.needs(secret),
                          try OwnNameRule(secret), OwnNamesPart(names), try names.merged(with: OwnNamesPart(names)), rig.ground, rig.libraries[0],
                          OwnNameLeft(number: 1, name: secret, reason: .missing(.text))]
        for one in all {
            for text in ["\(one)", String(reflecting: one)] {
                XCTAssertFalse(text.contains("secret") || text.contains("8000") || text.contains("Game") || text.contains("4295000064"), text)
            }
        }
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/ProcessMemoryCore", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("OwnNames") }
        XCTAssertEqual(files.count, 6)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertEqual(ImportScan.modules(in: text), ["Foundation"], file.lastPathComponent)
            for word in ["print(", "dump(", "Log", "os_log", "fatalError", "precondition", "assert", "FileManager", "FileHandle", "UserDefaults", "URL",
                         "mach_", "Timer", "Date("] {
                XCTAssertFalse(text.contains(word), "\(file.lastPathComponent): \(word)")
            }
        }
    }
}
