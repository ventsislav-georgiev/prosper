import Foundation

/// #3541: goes from the first word of an object to what its class says of itself. Every word is a stranger's.
struct ObjectKindReader: Sendable, PointerMapPrivate {
    private let modules: ProgramModules, names: ProgramNamesView?
    /// Its pointers can be signed, and its small objects have the highest bit; on Intel it is the lowest.
    private let isIntel: Bool
    private(set) var store: ObjectKindStore
    /// What this search alone knows: classes that lie in no file, and what is no class.
    private var passing: [UInt64: ObjectClass?] = [:], noTypes: Set<UInt64> = []

    init(modules: ProgramModules, names: ProgramNamesView?, store: ObjectKindStore) {
        (self.modules, self.names, self.store) = (modules, names, store)
        isIntel = (modules.main ?? modules.all.first)?.processor == .x86_64
        self.store.fit(modules.number)
    }

    mutating func forget() { (passing, noTypes) = ([:], []) }

    private func place(_ word: UInt64) -> UInt64 { isIntel ? word : word & ImageClassReader.places }

    private static func isPlace(_ at: UInt64) -> Bool { at & 7 == 0 && at >= 0x1_0000 && at <= ImageClassReader.places }

    private func section(_ at: UInt64) -> (segment: ImageSegment, section: ImageSection)? {
        guard let spot = modules.spot(of: at), let number = spot.spot.section else { return nil }
        let segment = modules.all[spot.module].segments[spot.spot.segment]
        return (segment, segment.sections[number])
    }

    /// In a part of a loaded file that is not code.
    private func isData(_ at: UInt64) -> Bool { section(at).map { !$0.section.isCode } ?? false }
    private func isCode(_ at: UInt64) -> Bool { section(at)?.section.isCode ?? false }

    /// Throws only while a block is missing.
    mutating func answer(_ address: UInt64, _ memory: ObjectKindMemory) throws(ImageFault) -> ObjectAnswer? {
        if isSmall(address) { return .small }
        guard Self.isPlace(address), let first = try memory.number64(address, 0) else { return nil }
        if let kind = try ofClass(address, first, memory) { return .object(kind) }
        return try ofTable(address, first, memory).map(ObjectAnswer.object)
    }

    // MARK: Small objects

    /// The system's marked numbers and short texts. Numbers below zero and decimals have the same bit: of those that could be
    /// one nothing is said, though a few of the marked ones look like that too.
    private func isSmall(_ word: UInt64) -> Bool {
        guard isIntel ? word & 1 != 0 && word > ImageClassReader.places : word >> 63 != 0, word >> 48 != 0xFFFF else { return false }
        let lower = UInt32(truncatingIfNeeded: word), upper = UInt32(truncatingIfNeeded: word >> 32)
        return !StructurePlausible.isDouble(word) && !(StructurePlausible.isFloat(lower) && StructurePlausible.isFloat(upper))
    }

    // MARK: Objective-C and Swift

    /// An object that the system made has the lowest bit of its first word set. Without it, the word could as well be one of a
    /// list of classes: then only what else is certain counts.
    private enum Bare { case marked, constant, counted }

    private func bare(_ address: UInt64, _ first: UInt64, _ memory: ObjectKindMemory) throws(ImageFault) -> Bare? {
        if first & 1 != 0 { return .marked }
        // Texts and numbers that the compiler laid into the file.
        if let name = section(address)?.section.name, name == "__cfstring" || name.hasPrefix("__objc_") && name.hasSuffix("obj") { return .constant }
        guard let second = try memory.number64(address, 8), Self.isCount(second) else { return nil }
        return .counted
    }

    /// The second word of an object of Swift: how often it is held. It is in use, and no address is such a number.
    static func isCount(_ word: UInt64) -> Bool {
        let lower = word & 0xFFFF_FFFF
        switch word >> 62 {
        case 3:                                         // it stands elsewhere
            let (at, isOver) = (word & (1 << 62 - 1)).multipliedReportingOverflow(by: 8)
            return !isOver && isPlace(at) && at >= StructurePlausible.firstAddress
        case 2: return lower == 0xFFFF_FFFF || lower == 3 // laid into the file: it never goes
        // The lowest bit: nothing but Swift has to clean it up. Addresses never have it, even those that look like a small count.
        default: return word & 1 != 0 && word & 1 << 32 == 0 && (1...0xFFFF).contains(lower >> 1)
        }
    }

    private mutating func ofClass(_ address: UInt64, _ first: UInt64, _ memory: ObjectKindMemory) throws(ImageFault) -> ObjectKind? {
        let at = first & ImageClassReader.places & ~7
        guard Self.isPlace(at), at != address,
              let bare = try bare(address, first, memory) else { return nil }
        if let type = try type(at, memory) {
            guard bare != .counted || type.isSwift else { return nil }
            if let above = try above(type, memory) {
                return ObjectKind(name: type.name, language: type.isSwift ? .swift : .objectiveC, size: Int((type.size + 7) & ~7),
                                  above: above.first?.name, source: .record)
            }
        }
        return named(at, isSwiftOnly: bare == .counted)
    }

    /// All classes above it, the nearest first; nil when one of them does not fit.
    private mutating func above(_ type: ObjectClass, _ memory: ObjectKindMemory) throws(ImageFault) -> [ObjectClass]? {
        var result: [ObjectClass] = [], last = type
        while last.above != 0 {
            guard result.count < ObjectKindLimit.above, let next = try self.type(last.above, memory), next.size <= last.size else { return nil }
            result.append(next)
            last = next
        }
        return result
    }

    private mutating func type(_ at: UInt64, _ memory: ObjectKindMemory) throws(ImageFault) -> ObjectClass? {
        if let known = store.classes[at] { return known }
        if let known = passing[at] { return known }
        let new = try readClass(at, memory)
        if let new, modules.spot(of: at) != nil { store.keep(new, at: at) } else { passing[at] = .some(new) }
        return new
    }

    private func part(_ at: UInt64, isMeta: Bool, _ memory: ObjectKindMemory) throws(ImageFault) -> ImageClassReader.Part? {
        try ImageClassReader.part(of: at, isMeta: isMeta, isIntel: isIntel, from: memory).part
    }

    private func readClass(_ at: UInt64, _ memory: ObjectKindMemory) throws(ImageFault) -> ObjectClass? {
        guard Self.isPlace(at), let first = try memory.number64(at, 0), let bits = try memory.number64(at, 32) else { return nil }
        let meta = first & ImageClassReader.places & ~7
        guard meta != at, Self.isPlace(meta), let part = try part(at, isMeta: false, memory),
              let marks = try memory.number32(part.at, 0), let start = try memory.number32(part.at, 4), let size = try memory.number32(part.at, 8),
              size >= 8, size <= ObjectKindLimit.size, start <= size,
              let word = try memory.number64(at, 8) else { return nil }
        let above = place(word), isRoot = marks & 2 != 0
        guard isRoot ? above == 0 : Self.isPlace(above) && above != at, let other = try self.part(meta, isMeta: true, memory) else { return nil }
        // The two lowest bits beside the address tell that the class was written in Swift.
        let isSwift = bits & 3 != 0, name: String
        if part.name == 0 {
            guard other.name == 0, isSwift, let made = try described(at, memory) else { return nil }
            name = made
        } else {
            guard let own = try memory.name(part.name) else { return nil }
            if other.name != part.name { guard try memory.name(other.name) == own else { return nil } }
            name = ImageReadable.text(own)
        }
        return ObjectClass(name: ImageReadable.shown(name), isSwift: isSwift, size: UInt64(size), above: above)
    }

    /// A generic class of Swift gets its name only when somebody asks for it. Until then the record of the type in the file has
    /// the names of the class and of what is around it; what it is made for is left open.
    private func described(_ at: UInt64, _ memory: ObjectKindMemory) throws(ImageFault) -> String? {
        guard let word = try memory.number64(at, 64) else { return nil }
        var record = place(word), names: [String] = []
        for number in 0..<ObjectKindLimit.around {
            guard record & 3 == 0, isData(record), let marks = try memory.number32(record, 0) else { return nil }
            let kind = marks & 0x1F
            if number == 0 { guard kind == 16, marks & 0x80 != 0 else { return nil } }
            switch kind {
            case 0, 16, 17, 18:                         // a module, a class, a struct, an enum
                guard let far = try memory.number32(record, 8) else { return nil }
                let at = Self.add(record, 8, far)
                guard far != 0, isData(at), let name = try memory.name(at) else { return nil }
                names.insert(name, at: 0)
                if kind == 0 { return names.joined(separator: ".") + "<\u{2026}>" }
            case 2: break                               // hidden in its file: no name of its own
            default: return nil
            }
            guard let far = try memory.number32(record, 4), far != 0 else { return nil }
            // The lowest bit: there stands only the address of it.
            let next = Self.add(record, 4, far & ~1)
            if far & 1 == 0 { record = next } else {
                guard isData(next), let word = try memory.number64(next, 0) else { return nil }
                record = place(word)
            }
        }
        return nil
    }

    /// A distance counts from where it stands. Over the end: an address that is nowhere.
    private static func add(_ base: UInt64, _ offset: UInt64, _ far: UInt32) -> UInt64 {
        base &+ offset &+ UInt64(bitPattern: Int64(Int32(bitPattern: far)))
    }

    // MARK: C++

    private static let typeKinds: [String: Bool] = [
        "N10__cxxabiv117__class_type_infoE": false, "N10__cxxabiv120__si_class_type_infoE": true, "N10__cxxabiv121__vmi_class_type_infoE": false,
    ]

    private mutating func ofTable(_ address: UInt64, _ first: UInt64, _ memory: ObjectKindMemory) throws(ImageFault) -> ObjectKind? {
        // What can never change in a file are lists of such tables, and no objects.
        if let own = section(address), own.segment.name.contains("CONST") || !own.segment.access.contains(.write) || ["__const", "__got"].contains(own.section.name) { return nil }
        guard let (top, type) = try table(first, memory) else { return nil }
        let start = place(first)
        if type == 0 { return top == 0 ? named(table: start) : nil }
        guard let found = try self.type(ofTable: type, memory) else { return nil }
        if top == 0 { return ObjectKind(name: found.name, language: .cxx, above: found.above, source: .record) }
        // An inner part: the word says how far it is back to the start, and there the same type has to be.
        let back = 0 &- top
        guard back & 7 == 0, back <= ObjectKindLimit.size, back < address, let whole = try memory.number64(address - back, 0),
              let other = try table(whole, memory), other.top == 0, other.type == type else { return nil }
        return ObjectKind(name: found.name, language: .cxx, above: found.above, source: .record, inside: Int(back))
    }

    /// The two words before a table of functions, which begins with one.
    private func table(_ word: UInt64, _ memory: ObjectKindMemory) throws(ImageFault) -> (top: UInt64, type: UInt64)? {
        let at = place(word)
        guard Self.isPlace(at), isData(at), isData(at - 16), let code = try memory.number64(at, 0), isCode(place(code)),
              let top = try memory.number64(at - 16, 0), let type = try memory.number64(at - 8, 0) else { return nil }
        return (top, place(type))
    }

    private mutating func type(ofTable at: UInt64, _ memory: ObjectKindMemory) throws(ImageFault) -> ObjectType? {
        if let known = store.types[at] { return known }
        if noTypes.contains(at) { return nil }
        let new = try readType(at, memory)
        // It lies in a file, or it is none.
        if let new { store.keep(new, at: at) } else { noTypes.insert(at) }
        return new
    }

    private func readType(_ at: UInt64, _ memory: ObjectKindMemory) throws(ImageFault) -> ObjectType? {
        guard let (name, hasOneAbove) = try typeName(at, memory) else { return nil }
        guard hasOneAbove else { return ObjectType(name: name, above: nil) }
        guard let word = try memory.number64(at, 16), place(word) != at, let above = try typeName(place(word), memory) else { return nil }
        return ObjectType(name: name, above: above.name)
    }

    /// A type record is an object too: the name of its own type tells that it is one of a class, and how many are above it.
    private func typeName(_ at: UInt64, _ memory: ObjectKindMemory) throws(ImageFault) -> (name: String, hasOneAbove: Bool)? {
        guard let (raw, own) = try rawName(at, memory), let (top, kind) = try table(own, memory), top == 0,
              let (kindName, _) = try rawName(kind, memory), let hasOneAbove = Self.typeKinds[kindName] else { return nil }
        let before = "typeinfo name for ", text = ImageReadable.text("__ZTS" + raw)
        guard text.hasPrefix(before), text.count > before.count else { return nil }
        return (ImageReadable.shown(String(text.dropFirst(before.count))), hasOneAbove)
    }

    /// The name in a type record as the compiler wrote it, and the record's first word. The name's address can have a mark.
    private func rawName(_ at: UInt64, _ memory: ObjectKindMemory) throws(ImageFault) -> (name: String, first: UInt64)? {
        guard Self.isPlace(at), isData(at), let first = try memory.number64(at, 0), let word = try memory.number64(at, 8), isData(place(word)),
              let name = try memory.name(place(word)) else { return nil }
        return (name, first)
    }

    // MARK: By a name of the file

    /// The name of exactly this address.
    private func name(at: UInt64) -> String? {
        guard let near = names?.names(of: [at]).value.first?.near, near.offset == 0, !near.name.isNameless, near.name.kind != .imported else { return nil }
        return near.name.name
    }

    private static func rest(_ text: String, behind start: String) -> String? {
        text.hasPrefix(start) && text.count > start.count ? String(text.dropFirst(start.count)) : nil
    }

    private func named(_ at: UInt64, isSwiftOnly: Bool) -> ObjectKind? {
        guard isData(at), let raw = name(at: at) else { return nil }
        if let own = Self.rest(raw, behind: "_OBJC_CLASS_$_") {
            let isSwift = own.hasPrefix("_Tt")
            guard isSwift || !isSwiftOnly else { return nil }
            return ObjectKind(name: ImageReadable.shown(ImageReadable.text(own)), language: isSwift ? .swift : .objectiveC, source: .name)
        }
        guard raw.hasPrefix("_$s"), raw.hasSuffix("CN"), let own = Self.rest(ImageReadable.text(raw), behind: "type metadata for ") else { return nil }
        return ObjectKind(name: ImageReadable.shown(own), language: .swift, source: .name)
    }

    /// A program built without type records. The name is that of the two words before the table.
    private func named(table at: UInt64) -> ObjectKind? {
        guard let raw = name(at: at - 16), raw.hasPrefix("__ZTV"), let own = Self.rest(ImageReadable.text(raw), behind: "vtable for ") else { return nil }
        return ObjectKind(name: ImageReadable.shown(own), language: .cxx, source: .name)
    }
}
