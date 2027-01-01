import Foundation

/// #3541: who has the words of a class record: the blocks of one image, or the answers to a question. Nil: nothing is there.
protocol ImageClassNumbers {
    func number64(_ base: UInt64, _ offset: UInt64) throws(ImageFault) -> UInt64?
    func number32(_ base: UInt64, _ offset: UInt64) throws(ImageFault) -> UInt32?
}

/// Goes from the lists of an image to its classes and categories, and from them to their methods.
///
/// The layouts are those the running system reads on every Mac: they stand in all programs and cannot change for old ones.
/// Where one is met that is not known, nothing is guessed: that class, or that list, is left out and it is said why.
struct ImageClassReader {
    /// How a list of methods says a name: by its address, by the distance to a place that holds the address, or by the
    /// distance from one place for the whole shared cache.
    private enum Form { case plain, near, shared(UInt64) }

    /// Of a class or its metaclass: where its name is, and what stands for its methods.
    struct Part {
        /// Where the part that never changes stands.
        let at: UInt64
        let name: UInt64, methods: UInt64
        let isInUse: Bool
    }

    /// Nobody's place on a Mac is higher; what stands above is a signature or marks.
    static let places: UInt64 = 0x7FFF_FFFF_FFFF

    private let head: ImageHead
    private let reader: ImageReader
    private let memory: ImageClassMemory
    private let rooms: ImageRooms
    private let selectors: UInt64?
    private(set) var entries: [ImageEntry] = []
    private(set) var block: [UInt8] = []
    private(set) var damage: [ImageDamage] = []
    private(set) var classes = 0, categories = 0, inUse = 0, elsewhere = 0
    private var looked = 0
    /// The lists of this image's own categories, to tell them from those of a class.
    private var foreign: Set<UInt64> = []
    /// All of them could be read.
    private var isForeignKnown = true

    init(_ head: ImageHead, _ reader: ImageReader, selectors: UInt64?) {
        (self.head, self.reader, self.selectors) = (head, reader, selectors)
        (memory, rooms) = (ImageClassMemory(reader), ImageRooms(head))
    }

    mutating func note(_ reason: ImageDamage.Reason) {
        let new = ImageDamage(.classes, reason)
        if !damage.contains(new) { damage.append(new) }
    }

    /// A limit for the whole image is reached; what was found until then stays.
    private var isFull: Bool {
        looked > ImageClassLimit.all || memory.letters > ImageClassLimit.letters || block.count > ImageLimit.names
    }

    /// An address without its signature. Intel has none: a number that is too high stays one, and leads nowhere.
    private func place(_ word: UInt64) -> UInt64 { head.processor == .x86_64 ? word : word & Self.places }

    mutating func readAll() throws(ImageFault) {
        let types = try list(ImageClasses.classLists), before = damage
        damage = []
        let added = try list([ImageClasses.categoryList])
        isForeignKnown = damage.isEmpty
        damage = before + damage.filter { !before.contains($0) }
        for category in added {
            for offset: UInt64 in [16, 24] {
                guard let word = try memory.number64(category, offset) else {
                    isForeignKnown = false
                    break
                }
                if word != 0 { foreign.insert(place(word)) }
            }
        }
        for type in types where !isFull { try readClass(type) }
        for category in added where !isFull { try readCategory(category) }
        if isFull { note(.overLimit) }
    }

    /// The addresses in all sections of these names, each once: some classes stand in two lists.
    private mutating func list(_ names: Set<String>) throws(ImageFault) -> [UInt64] {
        var result: [UInt64] = [], seen: Set<UInt64> = []
        for section in head.segments.lazy.flatMap(\.sections) where names.contains(section.name) {
            let count = min(section.size / 8, ImageClassLimit.classes)
            if count < section.size / 8 { note(.overLimit) }
            // The end of a section was checked when the segments were read.
            let bytes = try reader.bytes(section.address..<section.address + count * 8)
            if bytes.count / 8 < Int(count) { note(.cutOff) }
            for number in 0..<bytes.count / 8 {
                try reader.work.step()
                guard let word = bytes.image64(number * 8), word != 0 else {
                    note(.outside)
                    continue
                }
                if seen.insert(place(word)).inserted { result.append(place(word)) }
            }
        }
        return result
    }

    // MARK: Classes

    /// The part of a class that never changes. A class not in use points to it. Once it is used, it points to a record the
    /// running system made, and that one to the part, or to a further record that begins with it. Both begin with a word of
    /// marks, and the highest is set in each record of the system and in no part that a compiler wrote.
    ///
    /// #3541 reads the same records for a single object. Without a part it says why.
    static func part(of type: UInt64, isMeta: Bool, isIntel: Bool,
                     from memory: some ImageClassNumbers) throws(ImageFault) -> (part: Part?, why: ImageDamage.Reason?) {
        func place(_ word: UInt64) -> UInt64 { isIntel ? word : word & places }
        guard let bits = try memory.number64(type, 32), let marks = try memory.number32(bits & places & ~7, 0) else { return (nil, .outside) }
        let first = bits & places & ~7, isInUse = marks & 0x8000_0000 != 0
        var own = first, said = marks
        if isInUse {
            guard var word = try memory.number64(first, 8) else { return (nil, .outside) }
            if word & 1 != 0 {
                guard let next = try memory.number64(place(word) & ~7, 0) else { return (nil, .outside) }
                word = next
            }
            own = place(word) & ~7
            guard own != first else { return (nil, .circle) }
            guard let next = try memory.number32(own, 0) else { return (nil, .outside) }
            guard next & 0x8000_0000 == 0 else { return (nil, .notCertain) }
            said = next
        }
        guard (said & 1 != 0) == isMeta else { return (nil, .contradiction) }
        guard let name = try memory.number64(own, 24), let methods = try memory.number64(own, 32) else { return (nil, .outside) }
        return (Part(at: own, name: place(name), methods: methods, isInUse: isInUse), nil)
    }

    private mutating func part(of type: UInt64, isMeta: Bool) throws(ImageFault) -> Part? {
        let found = try Self.part(of: type, isMeta: isMeta, isIntel: head.processor == .x86_64, from: memory)
        if let why = found.why { note(why) }
        return found.part
    }

    /// Nil when there is no whole name.
    private mutating func text(_ at: UInt64) throws(ImageFault) -> [UInt8]? {
        var letters: [UInt8] = []
        if let reason = try memory.text(at, into: &letters, limit: ImageLimit.name) {
            note(reason)
            return nil
        }
        guard !letters.isEmpty else {
            note(.contradiction)
            return nil
        }
        return letters
    }

    private mutating func readClass(_ type: UInt64) throws(ImageFault) {
        guard let part = try part(of: type, isMeta: false), let name = try text(part.name) else { return }
        classes += 1
        if part.isInUse { inUse += 1 }
        try readMethods(part.methods, Array("-[".utf8) + name)
        // The first word leads to the metaclass, with marks above and below the address.
        guard let word = try memory.number64(type) else { return note(.outside) }
        let meta = word & Self.places & ~7
        guard meta != type else { return note(.circle) }
        guard let other = try self.part(of: meta, isMeta: true) else { return }
        // Both have the same name; if not, it is the metaclass of another one.
        if other.name != part.name {
            guard let second = try text(other.name) else { return }
            guard second == name else { return note(.contradiction) }
        }
        try readMethods(other.methods, Array("+[".utf8) + name)
    }

    /// Its class may be one of another library, so that is asked for its name wherever it lies.
    private mutating func readCategory(_ category: UInt64) throws(ImageFault) {
        guard let own = try memory.number64(category), let word = try memory.number64(category, 8),
              let methods = try memory.number64(category, 16), let others = try memory.number64(category, 24) else { return note(.outside) }
        let type = place(word)
        // A class that is not there on this system, or one that is only made while the program runs.
        guard type != 0 else { return note(.notCertain) }
        guard let first = try memory.number64(type) else { return note(.outside) }
        guard first > 15 else { return note(.notCertain) }
        guard let part = try part(of: type, isMeta: false), let name = try text(part.name), let added = try text(place(own)) else { return }
        categories += 1
        let whole = name + [40] + added + [41]
        try readMethods(methods, Array("-[".utf8) + whole)
        try readMethods(others, Array("+[".utf8) + whole)
    }

    // MARK: Methods

    /// Of a library in the shared cache the lists that others add to a class are joined with its own beforehand. Of those,
    /// the class's own is the only one that lies in this image and belongs to none of its categories.
    private mutating func readMethods(_ word: UInt64, _ owner: [UInt8]) throws(ImageFault) {
        guard word != 0 else { return }
        let at = place(word) & ~7
        guard place(word) & 6 == 0 else { return note(.notCertain) }
        guard word & 1 != 0 else { return try readList(at, owner) }
        guard let size = try memory.number32(at), let count = try memory.number32(at, 4) else { return note(.outside) }
        guard size == 8 else { return note(.contradiction) }
        guard count <= ImageClassLimit.methods else { return note(.overLimit) }
        looked += Int(count)
        var own: UInt64?
        for number in 0..<UInt64(count) {
            // 48 bits, counted from where they stand; the lowest 16 number the library.
            guard let word = try memory.number64(at, 8 + number * 8) else { return note(.cutOff) }
            let list = at &+ 8 &+ number * 8 &+ UInt64(bitPattern: Int64(bitPattern: word) >> 16)
            guard list != at else { return note(.circle) }
            guard !foreign.contains(list), let spot = head.spot(of: list), head.segments[spot.segment].name != "__LINKEDIT" else { continue }
            guard own == nil, isForeignKnown else { return note(.notCertain) }
            own = list
        }
        if let own { try readList(own, owner) }
    }

    private mutating func readList(_ at: UInt64, _ owner: [UInt8]) throws(ImageFault) {
        guard let word = try memory.number32(at), let count = try memory.number32(at, 4) else { return note(.outside) }
        let form: Form, size: Int
        // The two lowest bits are marks of the running system.
        switch word & ~3 {
        case 24: (form, size) = (.plain, 24)
        case 0x8000_000C: (form, size) = (.near, 12)
        case 0xC000_000C, 0xE000_000C:
            guard let selectors else { return note(.unknownBase) }
            (form, size) = (.shared(selectors), 12)
        case let other: return note([12, 24].contains(other & 0xFFFF) ? .notCertain : .contradiction)
        }
        guard count <= ImageClassLimit.methods else { return note(.overLimit) }
        looked += Int(count)
        guard !isFull else { return }
        let (start, isOver) = at.addingReportingOverflow(8)
        guard !isOver else { return note(.outside) }
        let bytes = try memory.bytes(start, Int(count) * size)
        if bytes.count < Int(count) * size { note(.cutOff) }
        for number in 0..<bytes.count / size where !isFull {
            try reader.work.step()
            let row = number * size, here = start &+ UInt64(row)
            func distance(_ offset: Int) -> UInt64 { UInt64(bitPattern: Int64(Int32(bitPattern: bytes.image32(row + offset) ?? 0))) }
            let name: UInt64, code: UInt64
            switch form {
            case .plain:
                name = place(bytes.image64(row) ?? 0)
                code = place(bytes.image64(row + 16) ?? 0)
            case .near:
                guard let word = try memory.number64(here &+ distance(0)) else {
                    note(.outside)
                    continue
                }
                (name, code) = (place(word), here &+ 8 &+ distance(8))
            case .shared(let base): (name, code) = (base &+ distance(0), here &+ 8 &+ distance(8))
            }
            // A program may put another function in the place of a method, also one of another library.
            guard rooms.isCode(code) else {
                elsewhere += 1
                continue
            }
            try add(name, code, owner)
        }
    }

    private mutating func add(_ name: UInt64, _ code: UInt64, _ owner: [UInt8]) throws(ImageFault) {
        let first = block.count
        var reason: ImageDamage.Reason? = .overLimit
        try memory.spend(owner.count)
        if owner.count + 2 <= ImageLimit.name {
            block.append(contentsOf: owner)
            block.append(32)
            let start = block.count
            reason = try memory.text(name, into: &block, limit: ImageLimit.name - owner.count - 2)
            if reason == nil, block.count == start { reason = .contradiction }
        }
        if let reason {
            block.removeLast(block.count - first)
            return note(reason)
        }
        block.append(93)
        // At most 256 MB and one name, and a name is no longer than its limit.
        entries.append(ImageEntry(address: code, start: UInt32(first), length: UInt16(block.count - first), marks: .method))
    }
}
