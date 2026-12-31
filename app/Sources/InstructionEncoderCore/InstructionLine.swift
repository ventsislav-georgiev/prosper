import Foundation

struct ArmRegister: Equatable {
    enum Bank: Character { case x = "x", w = "w", s = "s", d = "d" }

    var bank: Bank
    var number: UInt32
    /// 31 is the stack pointer in some places and zero in others. The text says which one is meant.
    var isStack = false

    var isGeneral: Bool { bank == .x || bank == .w }
    var isZero: Bool { isGeneral && number == 31 && !isStack }
    /// As InstructionReader writes it.
    var name: String {
        if isStack { return bank == .x ? "sp" : "wsp" }
        return isZero ? "\(bank.rawValue)zr" : "\(bank.rawValue)\(number)"
    }

    static func zero(_ bank: Bank) -> ArmRegister { .init(bank: bank, number: 31) }
}

struct ArmNumber: Equatable {
    var isNegative: Bool
    var size: UInt64

    init(isNegative: Bool, size: UInt64) {
        self.isNegative = isNegative && size != 0
        self.size = size
    }

    /// The same 64 bits. nil below the least signed number.
    var bits: UInt64? {
        guard isNegative else { return size }
        return size <= 1 << 63 ? 0 &- size : nil
    }
}

struct ArmShift: Equatable {
    enum Kind: String { case lsl, lsr, asr, ror, uxtb, uxth, uxtw, uxtx, sxtb, sxth, sxtw, sxtx }

    var kind: Kind
    var amount: UInt64
}

/// What stands between `[` and `]`, and the `!` behind it.
struct ArmPlace: Equatable {
    var base: ArmOperand
    var index: ArmOperand?
    var shift: ArmOperand?
    var distance: ArmOperand?
    var isWrittenBefore = false
}

struct ArmOperand: Equatable {
    indirect enum Kind: Equatable {
        case register(ArmRegister), number(ArmNumber), real(Double), shift(ArmShift), memory(ArmPlace)
        /// Worked out by the caller.
        case target(UInt64)
    }

    var kind: Kind
    var place: Range<Int>
}

/// A typed text cut into its name and its operands. Which of them belong together is not looked at here.
struct ArmLine {
    var name: String
    var namePlace: Range<Int>
    var operands: [ArmOperand]
    var end: Range<Int>

    /// `targetIndex` says, for the names that go to an address, which operand that is.
    init(_ text: String, target: UInt64?, targetIndex: (String, Range<Int>) throws(InstructionFault) -> Int?) throws(InstructionFault) {
        var words = ArmWords(text)
        end = words.count ..< words.count
        guard case let .word(name)? = words.next?.kind, let first = words.next else {
            throw .init(.notUnderstood, words.next?.place ?? 0 ..< words.count)
        }
        words.step()
        self.name = name
        namePlace = first.place
        operands = []
        let wanted = try targetIndex(name, first.place)
        if target != nil, wanted == nil { throw .init(.notUnderstood, first.place) }
        while true {
            if let target, operands.count == wanted {
                operands.append(try Self.handedOver(target, &words))
                return
            }
            guard words.next != nil else { break }
            operands.append(try words.operand())
            guard let comma = words.next else {
                if target != nil, operands.count == wanted { continue }
                break
            }
            guard words.take(",") else { throw .init(.notUnderstood, comma.place) }
            if words.next == nil, target == nil { throw .init(.notUnderstood, end) }
        }
    }

    /// The caller knows what the rest of the text means, so a name in it may hold anything. A number there is no name:
    /// it must be the same one.
    private static func handedOver(_ target: UInt64, _ words: inout ArmWords) throws(InstructionFault) -> ArmOperand {
        let place = (words.next?.place.lowerBound ?? words.count) ..< (words.lastPlace?.upperBound ?? words.count)
        guard words.next != nil else { return .init(kind: .target(target), place: words.count ..< words.count) }
        if words.isDigitNext {
            guard case let .number(number) = try words.operand().kind, number.bits == target, words.next == nil else {
                throw .init(.notUnderstood, place)
            }
        }
        return .init(kind: .target(target), place: place)
    }
}

struct ArmWord: Equatable {
    enum Kind: Equatable {
        /// Begins with a letter; in small letters.
        case word(String)
        /// Begins with a digit.
        case number(String)
        case mark(Character)
        /// Nothing an instruction can hold.
        case other
    }

    var kind: Kind
    var place: Range<Int>
}

struct ArmWords {
    private var words: [ArmWord] = []
    private var at = 0
    /// Units in the text without the blanks at its end.
    private(set) var count = 0

    var next: ArmWord? { words.indices.contains(at) ? words[at] : nil }
    var lastPlace: Range<Int>? { words.last?.place }
    mutating func step() { at += 1 }

    init(_ text: String) {
        let units = Array(text.utf16)
        func isDigit(_ unit: UInt16) -> Bool { (48 ... 57).contains(unit) }
        func isLetter(_ unit: UInt16) -> Bool { (65 ... 90).contains(unit) || (97 ... 122).contains(unit) || unit == 95 }
        var place = 0
        while place < units.count {
            let unit = units[place], start = place
            place += 1
            if [32, 9, 10, 13].contains(unit) { continue }
            var kind = ArmWord.Kind.other
            if isDigit(unit) || isLetter(unit) {
                while place < units.count, isDigit(units[place]) || isLetter(units[place]) || units[place] == 46 { place += 1 }
                var word = String(decoding: units[start ..< place], as: UTF16.self).lowercased()
                // `1.5e-3`
                if isDigit(unit), !word.hasPrefix("0x"), word.hasSuffix("e"), place + 1 < units.count,
                   units[place] == 45 || units[place] == 43, isDigit(units[place + 1]) {
                    place += 1
                    while place < units.count, isDigit(units[place]) { place += 1 }
                    word = String(decoding: units[start ..< place], as: UTF16.self).lowercased()
                }
                kind = isDigit(unit) ? .number(word) : .word(word)
            } else if unit < 128, let scalar = Unicode.Scalar(unit), "#-,[]!".unicodeScalars.contains(scalar) {
                kind = .mark(Character(scalar))
            }
            // A character of two units is one: no place ends inside it.
            if UTF16.isLeadSurrogate(unit), place < units.count, UTF16.isTrailSurrogate(units[place]) { place += 1 }
            words.append(.init(kind: kind, place: start ..< place))
        }
        count = words.last?.place.upperBound ?? 0
    }

    mutating func take(_ mark: Character) -> Bool {
        guard next?.kind == .mark(mark) else { return false }
        at += 1
        return true
    }

    var isNumberNext: Bool {
        switch next?.kind {
        case .number, .mark("#"), .mark("-"): true
        default: false
        }
    }

    /// `-[Name of:]` is a name, `-5` and `#5` are not.
    var isDigitNext: Bool {
        guard isNumberNext else { return false }
        for word in words[at...] where word.kind != .mark("#") && word.kind != .mark("-") {
            if case .number = word.kind { return true }
            return false
        }
        return false
    }

    private func fault() -> InstructionFault { .init(.notUnderstood, next?.place ?? count ..< count) }

    /// The place from `start` to the last word taken.
    private func since(_ start: Int) -> Range<Int> {
        guard words.indices.contains(start), at > start, words.indices.contains(at - 1) else { return count ..< count }
        return words[start].place.lowerBound ..< words[at - 1].place.upperBound
    }

    mutating func operand() throws(InstructionFault) -> ArmOperand {
        if isNumberNext { return try number() }
        if next?.kind == .mark("[") { return try memory() }
        guard case let .word(word)? = next?.kind else { throw fault() }
        if let kind = ArmShift.Kind(rawValue: word) { return try shift(kind) }
        return try register()
    }

    private mutating func number() throws(InstructionFault) -> ArmOperand {
        let start = at
        _ = take("#")
        let isNegative = take("-")
        guard case let .number(word)? = next?.kind else { throw fault() }
        let here = next?.place ?? count ..< count
        at += 1
        let isHex = word.hasPrefix("0x")
        let digits = isHex ? String(word.dropFirst(2)) : word
        if !digits.isEmpty, digits.allSatisfy({ isHex ? $0.isHexDigit : $0.isNumber }) {
            guard let size = UInt64(digits, radix: isHex ? 16 : 10) else {
                throw .init(.constantDoesNotFit(.whole(lowest: .min, highest: .max, step: 1)), since(start))
            }
            return .init(kind: .number(.init(isNegative: isNegative, size: size)), place: since(start))
        }
        // Digits, a point, a power of ten, and no other way to write a number.
        guard !isHex, word.allSatisfy({ $0.isNumber || ".e+-".contains($0) }), let real = Double(word) else {
            throw .init(.notUnderstood, here)
        }
        return .init(kind: .real(isNegative ? -real : real), place: since(start))
    }

    private mutating func shift(_ kind: ArmShift.Kind) throws(InstructionFault) -> ArmOperand {
        let start = at
        at += 1
        var amount: UInt64 = 0
        if isNumberNext {
            let operand = try number()
            guard case let .number(number) = operand.kind else { throw .init(.notUnderstood, operand.place) }
            guard !number.isNegative else {
                throw .init(.constantDoesNotFit(.whole(lowest: 0, highest: 63, step: 1)), operand.place)
            }
            amount = number.size
        } else if [.lsl, .lsr, .asr, .ror].contains(kind) {
            throw fault()   // by how much?
        }
        return .init(kind: .shift(.init(kind: kind, amount: amount)), place: since(start))
    }

    private mutating func register() throws(InstructionFault) -> ArmOperand {
        guard case let .word(word)? = next?.kind, let place = next?.place else { throw fault() }
        at += 1
        func found(_ register: ArmRegister) -> ArmOperand { .init(kind: .register(register), place: place) }
        switch word {
        case "sp": return found(.init(bank: .x, number: 31, isStack: true))
        case "wsp": return found(.init(bank: .w, number: 31, isStack: true))
        case "xzr": return found(.zero(.x))
        case "wzr": return found(.zero(.w))
        case "fp": return found(.init(bank: .x, number: 29))
        case "lr": return found(.init(bank: .x, number: 30))
        default: break
        }
        guard let letter = word.first else { throw .init(.notUnderstood, place) }
        let digits = String(word.dropFirst().prefix { $0 != "." })
        guard digits.count <= 2, let number = UInt32(digits), String(number) == digits else { throw .init(.notUnderstood, place) }
        if let bank = ArmRegister.Bank(rawValue: letter), digits.count == word.count - 1 {
            guard number <= (bank == .x || bank == .w ? 30 : 31) else { throw .init(.registerNotPossible, place) }
            return found(.init(bank: bank, number: number))
        }
        // The processor's other registers.
        throw .init("bhqvzp".contains(letter) && number < 32 ? .notOffered : .notUnderstood, place)
    }

    private mutating func memory() throws(InstructionFault) -> ArmOperand {
        let start = at
        at += 1
        var place = ArmPlace(base: try register())
        if take(",") {
            if isNumberNext {
                place.distance = try number()
            } else {
                place.index = try register()
                if take(",") {
                    guard case let .word(word)? = next?.kind, let kind = ArmShift.Kind(rawValue: word) else { throw fault() }
                    place.shift = try shift(kind)
                }
            }
        }
        guard take("]") else { throw fault() }
        if place.distance != nil { place.isWrittenBefore = take("!") }
        return .init(kind: .memory(place), place: since(start))
    }
}
