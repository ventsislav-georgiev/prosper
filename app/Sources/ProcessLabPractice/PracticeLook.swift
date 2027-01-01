import SwiftUI

/// #3556: the colours of the practice program, dark and light, after Prosper's usual theme. It links nothing of Prosper, and a theme
/// chosen there does not reach it. Which of the two is macOS' setting.
struct PracticeColors {
    struct Tone: Equatable {
        let hex: UInt32
        init(_ hex: UInt32) { self.hex = hex }
        var color: Color {
            func part(_ shift: UInt32) -> Double { Double(hex >> shift & 0xFF) / 255 }
            return Color(.sRGB, red: part(16), green: part(8), blue: part(0), opacity: 1)
        }
    }
    /// Behind all, behind the list, behind a value or a button, behind the chosen step and a button held down.
    let ground: Tone, side: Tone, card: Tone, chosen: Tone
    let text: Tone, quiet: Tone, accent: Tone, good: Tone
    /// The border of a button and of the bar.
    let line: Tone

    static let dark = PracticeColors(ground: Tone(0x0B1018), side: Tone(0x080C13), card: Tone(0x131923), chosen: Tone(0x1B232F),
                                     text: Tone(0xE8F2FC), quiet: Tone(0x9AACC4), accent: Tone(0x21CCFF), good: Tone(0x45FFB5), line: Tone(0x6B7C94))
    static let light = PracticeColors(ground: Tone(0xF5F8FC), side: Tone(0xEAF0F7), card: Tone(0xFFFFFF), chosen: Tone(0xD6E4F5),
                                      text: Tone(0x0E1B2A), quiet: Tone(0x44566B), accent: Tone(0x0A5CAD), good: Tone(0x0B6141), line: Tone(0x6A7A8E))
    static func of(_ scheme: ColorScheme) -> PracticeColors { scheme == .dark ? dark : light }

    /// Each pair that stands in the window, and what it needs: 4.5 for text, 3 for a shape.
    var pairs: [(name: String, front: Tone, back: Tone, least: Double)] {
        [("text, ground", text, ground, 4.5), ("text, side", text, side, 4.5), ("text, card", text, card, 4.5), ("text, chosen", text, chosen, 4.5),
         ("quiet, ground", quiet, ground, 4.5), ("quiet, card", quiet, card, 4.5), ("quiet, side", quiet, side, 3), ("quiet, chosen", quiet, chosen, 3),
         ("good, ground", good, ground, 4.5), ("good, side", good, side, 3), ("good, chosen", good, chosen, 3),
         ("accent, card", accent, card, 3), ("accent, chosen", accent, chosen, 3),
         ("line, ground", line, ground, 3), ("line, card", line, card, 3), ("line, side", line, side, 3), ("line, chosen", line, chosen, 3)]
    }
}

/// The text size of the window. It is not kept: this program writes nothing.
enum PracticeSize: Int, CaseIterable {
    case small, usual, large, larger, largest
    var title: String {
        switch self {
        case .small: "Small"
        case .usual: "Usual"
        case .large: "Large"
        case .larger: "Larger"
        case .largest: "Largest"
        }
    }
    var scale: CGFloat {
        switch self {
        case .small: 0.85
        case .usual: 1
        case .large: 1.2
        case .larger: 1.4
        case .largest: 1.65
        }
    }
    var bigger: PracticeSize { PracticeSize(rawValue: rawValue + 1) ?? self }
    var smaller: PracticeSize { PracticeSize(rawValue: rawValue - 1) ?? self }
    var usualWindow: NSSize { NSSize(width: (760 * scale).rounded(), height: (560 * scale).rounded()) }
    /// Here the step scrolls.
    var smallestWindow: NSSize { NSSize(width: (560 * scale).rounded(), height: (340 * scale).rounded()) }
}
