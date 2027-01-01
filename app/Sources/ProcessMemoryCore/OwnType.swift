import Foundation

/// Why a type of one's own cannot be made or kept.
public enum OwnTypeFault: Error, Equatable, Sendable, PointerMapPrivate {
    case name(OwnNameRefusal)
    /// In the formula from the number in memory to the shown one, and in the one back.
    case formula(FormulaMistake)
    case back(FormulaMistake)
    /// Another one is called so, large and small letters being the same.
    case taken
    case tooMany(limit: Int)
}

/// Why a value cannot be shown or typed. Never carries the value.
public enum OwnTypeMiss: Error, Equatable, Sendable {
    /// The typed text is no value, or there is nothing to calculate with.
    case value(KeptMiss)
    /// The formula has no answer there: a division by zero, a result that is too large, "not a number".
    case noAnswer
    case notFinite
    /// What the formula back gives does not fit the number in memory.
    case outside
    /// No number in memory is shown as what was typed; the nearest one is never taken without a word.
    case neverShown
    case noWayBack
}

/// #3539: a type of one's own: a number in memory and what a person wants to see of it, such as health that is kept times 8.
/// Described by these few fields and never by code. Both formulas are read by `ScanFormula` and have its limits; `value` is the number
/// in memory in the first one, and the shown one in the one back.
///
/// What is shown is a whole number of 8 bytes where the formula gives a whole one (`value / 8` is cut toward zero), else a decimal: as
/// exact as a `float` for that type, as a `double` for all others. It reads and is typed like a value of that type.
public struct OwnType: Equatable, Sendable, Identifiable, PointerMapPrivate {
    /// Lasting, in the settings and in a file.
    public let id: UUID
    public let name: String
    public let type: ValueType
    /// The bytes stand the other way round than this Mac keeps them.
    public let isTurned: Bool
    public let formula: String
    /// Nil: it can be shown and searched, never written.
    public let back: String?
    /// The way back follows from the formula, and nobody is asked for it.
    public let isBackWorkedOut: Bool
    let there: ScanFormula
    let home: ScanFormula?
    /// What the value goes through, where each step can be followed.
    let links: [OwnTypeLink]?

    /// A `back` is read only where none can be worked out.
    public init(id: UUID = UUID(), name: String, type: ValueType, isTurned: Bool = false, formula: String, back: String? = nil) throws(OwnTypeFault) {
        do { self.name = try OwnNameRule(name).name } catch { throw .name(error) }
        do { there = try ScanFormula(number: formula, type: type) } catch { throw .formula(error) }
        (self.id, self.type, self.isTurned, self.formula) = (id, type, isTurned, formula)
        links = there.links
        let shown = Self.shown(there)
        if let text = links.flatMap({ OwnTypeLink.back($0, type) }), let home = try? ScanFormula(number: text, type: shown) {
            (self.back, self.home, isBackWorkedOut) = (text, home, true)
        } else if let back, !OwnName.isBlank(back) {
            do { home = try ScanFormula(number: back, type: shown) } catch { throw .back(error) }
            (self.back, isBackWorkedOut) = (back, false)
        } else {
            (self.back, home, isBackWorkedOut) = (nil, nil, false)
        }
    }

    private static func shown(_ formula: ScanFormula) -> ValueType {
        switch formula.gives?.how {
        case .signed: .int64
        case .unsigned: .uint64
        default: formula.type == .float ? .float : .double
        }
    }

    /// What the shown number is: how it is written out and typed.
    public var shown: ValueType { Self.shown(there) }
    public var canBeWritten: Bool { home != nil }

    /// The bytes in the order of this Mac, and back: turned twice they are as before.
    func turned(_ bytes: [UInt8]) -> [UInt8] { isTurned ? bytes.reversed() : bytes }

    // MARK: Shown

    /// The bytes as they lie in memory, as the text of the shown number.
    public func text(_ bytes: [UInt8], locale: Locale) throws(OwnTypeMiss) -> String {
        guard let text = KeptValue.text(try seen(bytes), kind: shown, hex: false, locale: locale) else { throw .value(.cannotBeRead) }
        return text
    }

    /// The shown number, as bytes of `shown`.
    func seen(_ bytes: [UInt8]) throws(OwnTypeMiss) -> [UInt8] {
        guard bytes.count == type.size else { throw .value(.cannotBeRead) }
        guard let number = there.number(of: turned(bytes)) else { throw .noAnswer }
        switch number {
        case .whole: return KeptValue.bytes(of: number, shown)
        case .decimal(let value):
            guard shown == .float ? Float(value).isFinite : value.isFinite else { throw .notFinite }
            return KeptValue.bytes(of: number, shown)
        }
    }

    // MARK: Typed

    /// The bytes to write, as they have to lie in memory.
    public func bytes(_ text: String, locale: Locale) throws(OwnTypeMiss) -> [UInt8] {
        guard canBeWritten else { throw .noWayBack }
        do { return try memory(try KeptValue.bytes(text, kind: shown, hex: false, locale: locale)) } catch { throw Self.miss(error) }
    }

    /// As `KeptValue.change`: "+5", "*2" and "/2" calculate with the shown number. `own`: the bytes in memory.
    public func change(_ text: String, own: [UInt8]?, locale: Locale) throws(OwnTypeMiss) -> [UInt8] {
        guard canBeWritten else { throw .noWayBack }
        // A new value needs no old one that can be shown.
        let old = own.flatMap { try? seen($0) }
        do { return try memory(try KeptValue.change(text, own: old, kind: shown, hex: false, locale: locale)) } catch { throw Self.miss(error) }
    }

    private static func miss(_ error: any Error) -> OwnTypeMiss { (error as? OwnTypeMiss) ?? .value((error as? KeptMiss) ?? .cannotBeRead) }

    /// From the bytes of a shown number to those in memory.
    func memory(_ seen: [UInt8]) throws(OwnTypeMiss) -> [UInt8] {
        guard let home else { throw .noWayBack }
        guard let wanted = KeptValue.number(seen, shown) else { throw .value(.cannotBeRead) }
        if case .decimal(let value) = wanted, !value.isFinite { throw .notFinite }
        guard let number = home.number(of: seen) else { throw .noAnswer }
        let made = turned(try fitted(number))
        // Between two whole numbers there are shown ones that none of them gives.
        if !type.isDecimal {
            guard let again = try? self.seen(made), let got = KeptValue.number(again, shown), Self.isSame(got, wanted) else { throw .neverShown }
        }
        return made
    }

    /// The result of the formula back as the number in memory, in the order of this Mac.
    private func fitted(_ number: KeptValue.Number) throws(OwnTypeMiss) -> [UInt8] {
        switch (number, type.wholeLimits) {
        case (.whole(let value), let limits?):
            guard limits.contains(value) else { throw .outside }
            return KeptValue.bytes(of: number, type)
        case (.decimal(let value), let limits?):
            guard value.isFinite else { throw .notFinite }
            // The nearest, since 0.3 / 0.1 is a little less than 3; whether it is shown as what was typed is looked at after.
            guard let whole = Int128(exactly: value.rounded()), limits.contains(whole) else { throw .outside }
            return KeptValue.bytes(of: .whole(whole), type)
        case (.decimal(let value), nil):
            let kept = type == .float ? Double(Float(value)) : value
            guard value.isFinite else { throw .notFinite }
            guard kept.isFinite, kept != 0 || value == 0 else { throw .outside }
            return KeptValue.bytes(of: .decimal(kept), type)
        // A formula for a decimal type gives decimals only.
        case (.whole, nil): throw .outside
        }
    }

    /// Decimals are the same up to what reckoning there and back loses.
    static func isSame(_ a: KeptValue.Number, _ b: KeptValue.Number, loss: Double = 1e-9) -> Bool {
        switch (a, b) {
        case (.whole(let a), .whole(let b)): a == b
        case (.decimal(let a), .decimal(let b)): a == b || abs(a - b) <= loss * max(abs(a), abs(b))
        default: false
        }
    }
}

extension ScanFormula {
    /// What a formula that gives a number makes of one value, lowest byte first and as many as the type has.
    func number(of bytes: [UInt8]) -> KeptValue.Number? {
        guard let gives, bytes.count == type.size else { return nil }
        let bits: UInt64? = bytes.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return nil }
            var run = FormulaRun(self, now: base, before: base, step: type.size)
            return run.number(in: gives.row)
        }
        return bits.map { Self.number($0, gives.how) }
    }

    static func number(_ bits: UInt64, _ how: Reckoning) -> KeptValue.Number {
        switch how {
        case .signed: .whole(Int128(Int64(bitPattern: bits)))
        case .unsigned: .whole(Int128(bits))
        case .decimal: .decimal(Double(bitPattern: bits))
        }
    }
}
