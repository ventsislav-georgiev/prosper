import Foundation

/// One step of a formula that takes the value once, and a typed number.
struct OwnTypeLink: Equatable, Sendable {
    let act: ScanFormula.Act
    /// None for a sign and for a whole number that becomes decimal.
    var number: KeptValue.Number?
    /// The typed number stands first: "100 - value".
    var isNumberFirst = false

    /// For a multiplication or a division: whether the number is below zero. Nil at nought, which has no way back.
    fileprivate var isBelowZero: Bool? {
        switch number {
        case .whole(let value): value == 0 ? nil : value < 0
        case .decimal(let value): value == 0 ? nil : value < 0
        case nil: nil
        }
    }

    /// The formula back, from the last step to the first; nil when there is none.
    static func back(_ links: [OwnTypeLink], _ type: ValueType) -> String? {
        var text = "value"
        for link in links.reversed() {
            // The result back is brought to a whole number at the end.
            if link.act == .widen { continue }
            let inner = text == "value" ? text : "(\(text))"
            guard let number = link.number else {
                guard link.act == .negate else { return nil }
                text = "-\(inner)"
                continue
            }
            let typed = literal(number, isFloat: type == .float)
            switch link.act {
            case .add: text = "\(inner) - \(typed)"
            case .subtract: text = link.isNumberFirst ? "\(typed) - \(inner)" : "\(inner) + \(typed)"
            case .multiply:
                guard link.isBelowZero != nil else { return nil }
                text = "\(inner) / \(typed)"
            case .divide:
                guard link.isBelowZero != nil else { return nil }
                text = link.isNumberFirst ? "\(typed) / \(inner)" : "\(inner) * \(typed)"
            case .bitXor: text = "bitxor(\(text), \(typed))"
            default: return nil
            }
        }
        return text
    }

    /// True: a larger value gives a larger number, or the same one. False: a smaller one. Nil: neither is sure.
    static func rises(_ links: [OwnTypeLink]) -> Bool? {
        var rises = true
        for link in links {
            switch link.act {
            case .widen, .add: break
            case .negate: rises.toggle()
            case .subtract: if link.isNumberFirst { rises.toggle() }
            case .multiply, .divide:
                // 100 / value jumps at nought.
                guard let isBelow = link.isBelowZero, link.act == .multiply || !link.isNumberFirst else { return nil }
                if isBelow { rises.toggle() }
            default: return nil
            }
        }
        return rises
    }

    /// A number as a formula has it: no exponent, and a point in each decimal one, so that it is read as such.
    static func literal(_ number: KeptValue.Number, isFloat: Bool) -> String {
        switch number {
        case .whole(let value): return "\(value)"
        case .decimal(let value):
            let text = isFloat ? Float(value).description : value.description
            guard let mark = text.firstIndex(of: "e"), let power = Int(text[text.index(after: mark)...]) else { return text }
            let isMinus = text.hasPrefix("-")
            let parts = text[..<mark].drop { $0 == "-" }.split(separator: ".")
            let whole = parts.first ?? "0", digits = String(whole) + (parts.count > 1 ? String(parts[1]) : "")
            // No more than 324 to either side, see `Double`.
            let point = whole.count + power
            let plain = if point <= 0 {
                "0." + String(repeating: "0", count: -point) + digits
            } else if point >= digits.count {
                digits + String(repeating: "0", count: point - digits.count) + ".0"
            } else {
                "\(digits.prefix(point)).\(digits.dropFirst(point))"
            }
            return (isMinus ? "-" : "") + plain
        }
    }
}

extension ScanFormula {
    /// The steps one behind the other, when each goes on with the result of the last one. Nil when the value stands in two places, or for a
    /// step that has no opposite. Two typed numbers in brackets of their own are not followed either.
    var links: [OwnTypeLink]? {
        guard let gives else { return nil }
        let typed = Self.firstTyped..<(Self.firstTyped + numbers.count)
        var row = Self.valueRow, links: [OwnTypeLink] = []
        for step in steps {
            switch step.act {
            case .widen, .negate:
                guard step.a == row else { return nil }
                links.append(OwnTypeLink(act: step.act))
            case .add, .subtract, .multiply, .divide, .bitXor:
                let isNumberFirst = step.b == row, other = isNumberFirst ? step.a : step.b
                guard step.a == row || isNumberFirst, typed.contains(other) else { return nil }
                let number = Self.number(numbers[other - Self.firstTyped], step.how)
                links.append(OwnTypeLink(act: step.act, number: number, isNumberFirst: isNumberFirst))
            default: return nil
            }
            row = step.to
        }
        return row == gives.row ? links : nil
    }
}

/// A number in memory that does not come back as it was.
public struct OwnTypeDoubt: Equatable, Sendable, PointerMapPrivate {
    public enum Reason: Equatable, Sendable, PointerMapPrivate {
        case notShown(OwnTypeMiss)
        case notBack(shown: String, OwnTypeMiss)
        case other(shown: String, back: String)
    }

    public let number: String
    public let reason: Reason
}

extension OwnType {
    /// The numbers that are tried: nought, one, the ends of the type and some between.
    static func tried(_ type: ValueType) -> [KeptValue.Number] {
        guard let limits = type.wholeLimits else {
            let most = type == .float ? Double(Float.greatestFiniteMagnitude) : .greatestFiniteMagnitude
            return [0, 1, -1, 0.5, 7, 100, -100, 12_345.75, most, -most].map { .decimal($0) }
        }
        var all: [Int128] = [0, 1, 2, 7, 100, limits.upperBound / 2, limits.upperBound - 1, limits.upperBound]
        if limits.lowerBound < 0 { all += [-1, -2, -7, -100, limits.lowerBound / 2, limits.lowerBound + 1, limits.lowerBound] }
        return all.map { .whole($0) }
    }

    /// For which of a few numbers the way there and back does not end where it began. Only told: a person may want it so. Empty without a
    /// way back, for which `OwnTypeWords.noWayBack` stands.
    public func doubts(locale: Locale) -> [OwnTypeDoubt] {
        guard canBeWritten else { return [] }
        return Self.tried(type).compactMap { number in
            let own = KeptValue.bytes(of: number, type)
            func words(_ bytes: [UInt8], _ kind: ValueType) -> String { KeptValue.text(bytes, kind: kind, hex: false, locale: locale) ?? "" }
            func doubt(_ reason: OwnTypeDoubt.Reason) -> OwnTypeDoubt { OwnTypeDoubt(number: words(own, type), reason: reason) }
            let seen: [UInt8]
            do throws(OwnTypeMiss) { seen = try self.seen(turned(own)) } catch { return doubt(.notShown(error)) }
            do throws(OwnTypeMiss) {
                let made = turned(try memory(seen))
                if let got = KeptValue.number(made, type), Self.isSame(got, number, loss: type == .float ? 1e-6 : 1e-12) { return nil }
                return doubt(.other(shown: words(seen, shown), back: words(made, type)))
            } catch { return doubt(.notBack(shown: words(seen, shown), error)) }
        }
    }
}
