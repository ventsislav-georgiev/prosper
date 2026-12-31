import Foundation

/// Addresses of a stranger: a number, a library and a number, or a distance from the row above. Everything else is nil, and what it
/// was is not said: it is neither worked out nor looked up.
enum ForeignAddress {
    /// "1A20", "0x1A20", "game.exe+1A20", "\"my game.exe\"+1A20", "+8", "-8".
    static func place(_ text: String) -> KeptPlace? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let number = number(text) { return .address(number) }
        if text.hasPrefix("+") || text.hasPrefix("-") {
            let distance = number(trimmed(text.dropFirst())).map { text.hasPrefix("-") ? -Int128($0) : Int128($0) }
            return distance.flatMap { PlaceDistance(exactly: $0) }.map { .afterParent($0) }
        }
        // The last one: a name in quotes can have a plus.
        guard let plus = text.unicodeScalars.lastIndex(of: "+"),
              let offset = number(trimmed(text[text.unicodeScalars.index(after: plus)...])),
              let distance = PlaceDistance(exactly: Int128(offset)),
              let name = library(trimmed(text[..<plus])) else { return nil }
        return .library(.named(name), distance)
    }

    /// "1A20", "-8".
    static func step(_ text: String) -> PlaceDistance? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let isBack = text.hasPrefix("-")
        return number(isBack ? String(text.dropFirst()) : text).flatMap { PlaceDistance(exactly: isBack ? -Int128($0) : Int128($0)) }
    }

    /// Hexadecimal digits only, no sign.
    private static func number(_ text: String) -> UInt64? {
        let digits = text.hasPrefix("0x") || text.hasPrefix("0X") ? text.dropFirst(2) : text[...]
        guard (1...16).contains(digits.utf8.count), digits.unicodeScalars.allSatisfy({ PlaceWord.isDigit($0, 16) }) else { return nil }
        return UInt64(digits, radix: 16)
    }

    /// Only signs that a file's name usually has. Blanks and the like need the quotes, or "return x" would be a name.
    private static func library(_ text: String) -> String? {
        let isQuoted = text.utf8.count > 2 && text.hasPrefix("\"") && text.hasSuffix("\"")
        let name = isQuoted ? String(text.dropFirst().dropLast()) : text
        let signs = isQuoted ? "._- ()+" : "._"
        guard (1...255).contains(name.utf8.count), isQuoted || number(name) == nil,
              name.unicodeScalars.contains(where: { $0.properties.isAlphabetic || PlaceWord.isDigit($0, 10) }),
              name.unicodeScalars.allSatisfy({
                  $0.properties.isAlphabetic || PlaceWord.isDigit($0, 10) || signs.unicodeScalars.contains($0)
              }) else { return nil }
        return name
    }

    private static func trimmed(_ text: Substring) -> String { text.trimmingCharacters(in: .whitespaces) }
}

enum ForeignColor {
    /// The file has blue first and red last. NOT PROVEN with a file of that program: it is the usual order on Windows.
    /// Nil for what stands for a colour of the system, and for black, the usual one.
    static func rgb(_ text: String) -> UInt32? {
        guard (1...8).contains(text.utf8.count), text.unicodeScalars.allSatisfy({ PlaceWord.isDigit($0, 16) }),
              let value = UInt32(text, radix: 16), (1...0xFF_FFFF).contains(value) else { return nil }
        return (value & 0xFF) << 16 | value & 0xFF00 | value >> 16
    }

    /// Our list has seven. Nil: too dark to tell.
    static func nearest(_ rgb: UInt32) -> KeptColor? {
        let red = Int(rgb >> 16 & 0xFF), green = Int(rgb >> 8 & 0xFF), blue = Int(rgb & 0xFF)
        let high = max(red, green, blue), spread = high - min(red, green, blue)
        guard high >= 48 else { return nil }
        guard spread > high / 4 else { return .gray }
        let turn = if high == red { ((green - blue) * 60 / spread + 360) % 360 } else if high == green {
            (blue - red) * 60 / spread + 120
        } else {
            (red - green) * 60 / spread + 240
        }
        return switch turn {
        case ..<15: .red
        case ..<45: .orange
        case ..<70: .yellow
        case ..<170: .green
        case ..<260: .blue
        case ..<330: .purple
        default: .red
        }
    }
}

enum ForeignKey {
    /// The numbers are those of Windows. A word to look at, nothing that a key press is compared with.
    static func word(_ text: String) -> String {
        guard text.utf8.count <= 5, text.utf8.allSatisfy({ 0x30...0x39 ~= $0 }), let number = Int(text) else { return "Unknown key" }
        switch number {
        case 48...57, 65...90: return Unicode.Scalar(UInt8(number)).description
        case 96...105: return "Keypad \(number - 96)"
        case 112...135: return "F\(number - 111)"
        default: return words[number] ?? "Key \(number)"
        }
    }

    private static let words = [
        8: "Backspace", 9: "Tab", 13: "Return", 16: "Shift", 17: "Control", 18: "Alt", 19: "Pause", 20: "Caps Lock", 27: "Escape",
        32: "Space", 33: "Page Up", 34: "Page Down", 35: "End", 36: "Home", 37: "Left Arrow", 38: "Up Arrow", 39: "Right Arrow",
        40: "Down Arrow", 45: "Insert", 46: "Delete", 91: "Left Windows", 92: "Right Windows", 106: "Keypad *", 107: "Keypad +",
        109: "Keypad -", 110: "Keypad .", 111: "Keypad /", 160: "Left Shift", 161: "Right Shift", 162: "Left Control",
        163: "Right Control", 164: "Left Alt", 165: "Right Alt",
    ]
}
