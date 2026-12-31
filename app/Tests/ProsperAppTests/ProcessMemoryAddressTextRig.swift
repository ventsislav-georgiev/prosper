import Foundation
@testable import ProcessMemoryCore

/// Made-up names, memory and registers for the rows of #3409, and a count of what was asked.
final class AddressTextNames: AddressNames {
    static let program: UInt64 = 0x1_0000_0000, foo: UInt64 = 0x2_0000_0000

    var own: [(String, UInt64)] = [("health", 0x5000), ("two words", 0x5100), ("start", 0x5200)]
    /// With folders where the last part alone would not tell them apart.
    var libraries: [(name: String, start: UInt64)] = [
        ("libfoo.dylib", foo), ("Tools/twin", 0x3_0000_0000), ("Other/twin", 0x4_0000_0000), ("cafe", 0x5_0000_0000),
        ("foo-bar.dylib", 0x6_0000_0000), ("My Other Game", 0x7_0000_0000), ("quo\"te", 0x8_0000_0000), ("10", 0x9_0000_0000),
    ]
    var symbols: [(name: String, library: PlaceLibrary, value: UInt64)] = [
        ("main", .program, program + 0x100), ("start", .program, program + 0x200), ("start", .named("libfoo.dylib"), foo + 0x200),
        ("add", .named("libfoo.dylib"), foo + 0x300), ("face", .named("libfoo.dylib"), foo + 0x310),
        ("Open", .named("libfoo.dylib"), foo + 0x400), ("open", .named("libfoo.dylib"), foo + 0x410),
        ("operator new", .named("libfoo.dylib"), foo + 0x500), ("a.cold.1", .named("libfoo.dylib"), foo + 0x600),
        ("x5", .named("libfoo.dylib"), foo + 0x700), ("openFile", .named("libfoo.dylib"), foo + 0x800),
        ("evil\u{202E}name", .named("libfoo.dylib"), foo + 0x900), ("alias", .program, 0x77), ("alias", .named("cafe"), 0x77),
    ]
    var segments: [(name: String, library: PlaceLibrary, value: UInt64)] = [
        ("__TEXT", .program, program), ("__DATA", .program, program + 0x4000), ("__DATA", .named("libfoo.dylib"), foo + 0x8000),
    ]
    var elements: [(structure: String, name: String, offset: UInt64)] = [("player", "health", 0x18)]
    /// Nil: the program runs.
    var registers: [String: UInt64]?
    var memory: [UInt64: AddressPointer] = [:]
    var loadingNames: Set<String> = []
    private(set) var asks = 0
    private(set) var pointersAsked: [UInt64] = []

    private static func same(_ a: String, _ b: String) -> Bool { a.lowercased() == b.lowercased() }

    private func found(_ matches: [AddressMatch], _ name: String) -> AddressFound {
        asks += 1
        return AddressFound(matches, isLoading: loadingNames.contains(name))
    }

    private var programMatch: AddressMatch { AddressMatch(kind: .module, name: "My Game", library: .program, value: Self.program) }

    private func match(_ library: (name: String, start: UInt64)) -> AddressMatch {
        AddressMatch(kind: .module, name: library.name, library: .named(library.name), value: library.start)
    }

    func own(_ name: String) -> AddressFound {
        found(own.filter { Self.same($0.0, name) }.map { AddressMatch(kind: .own, name: $0.0, value: $0.1) }, "")
    }

    func modules(_ library: PlaceLibrary) -> AddressFound { found(loaded(library), "") }

    private func loaded(_ library: PlaceLibrary) -> [AddressMatch] {
        guard case .named(let text) = library else { return [programMatch] }
        let fitting = libraries.filter { Self.same($0.name, text) || $0.name.lowercased().hasSuffix("/" + text.lowercased()) }
        return (Self.same(text, "My Game") ? [programMatch] : []) + fitting.map(match)
    }

    private func has(_ own: PlaceLibrary, _ asked: PlaceLibrary?) -> Bool {
        guard let asked else { return true }
        return loaded(asked).contains { $0.library == own }
    }

    func symbols(_ name: String, in library: PlaceLibrary?) -> AddressFound {
        found(symbols.filter { Self.same($0.name, name) && has($0.library, library) }
            .map { AddressMatch(kind: .symbol, name: $0.name, library: $0.library, value: $0.value) }, name)
    }

    func segments(_ name: String, of library: PlaceLibrary) -> AddressFound {
        found(segments.filter { Self.same($0.name, name) && has($0.library, library) }
            .map { AddressMatch(kind: .segment, name: $0.name, library: $0.library, value: $0.value) }, "")
    }

    func elements(_ name: String, of structure: String) -> AddressFound {
        found(elements.filter { Self.same($0.name, name) && Self.same($0.structure, structure) }
            .map { AddressMatch(kind: .element, name: $0.name, structure: $0.structure, value: $0.offset) }, "")
    }

    func register(_ name: String) -> AddressRegister {
        asks += 1
        guard let registers else { return ["x0", "x5", "sp", "pc"].contains(name) ? .notStopped : .none }
        return registers[name].map { .value($0) } ?? .none
    }

    func pointer(at address: UInt64) -> AddressPointer {
        asks += 1
        pointersAsked.append(address)
        return memory[address] ?? .unreadable
    }

    private func all(in library: PlaceLibrary?) -> [AddressMatch] {
        let inside = symbols.filter { has($0.library, library) }
            .map { AddressMatch(kind: .symbol, name: $0.name, library: $0.library, value: $0.value) }
            + segments.filter { has($0.library, library) }
            .map { AddressMatch(kind: .segment, name: $0.name, library: $0.library, value: $0.value) }
        guard library == nil else { return inside }
        return inside + own.map { AddressMatch(kind: .own, name: $0.0, value: $0.1) } + [programMatch] + libraries.map(match)
    }

    func similar(to word: String, in library: PlaceLibrary?) -> [AddressMatch] {
        asks += 1
        return all(in: library)
    }

    func candidates(for typed: String, in library: PlaceLibrary?) -> [AddressMatch] {
        asks += 1
        return all(in: library)
    }

    func beginning(of text: String) -> String? {
        asks += 1
        return ["foo-bar.dylib", "My Other Game", "My Game"].first { text.hasPrefix($0) }
    }
}

/// SplitMix64: the same numbers each time.
struct AddressTextDice: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
