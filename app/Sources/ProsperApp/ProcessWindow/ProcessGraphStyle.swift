import AppKit
import StatsCore

/// #3361: how all graphs of the Process Inspector look. The usual one takes the colours of the theme; the classic one has the
/// bright colours known from older tools of this kind, on a dark ground in a dark theme and a light one in a light theme.
@MainActor
enum ProcessGraphStyle {
    /// Set by `ProcessFrame`, which keeps the choice.
    private(set) static var isClassic = false
    /// #3569: likewise: what stands in all graphs, and whether they go to the whole.
    private(set) static var shown = Shown()
    struct Shown: Equatable { var hasText = true, hasPeak = true, isFixed = false }

    /// Everything the person chose for the graphs. The generation of the theme is what every graph, cell and small graph goes
    /// by when it draws anew: once, and only for another choice.
    static func take(_ settings: ProcessFrame.Settings) {
        let new = Shown(hasText: settings.graphsHaveText, hasPeak: settings.graphsHavePeak, isFixed: settings.graphsAreFixed)
        guard new != shown || settings.hasClassicGraphs != isClassic else { return }
        (shown, isClassic) = (new, settings.hasClassicGraphs)
        ThemeStore.shared.redraw()
    }

    /// #3569: turns one switch for every window; a row has its own.
    static var turn: (ProcessGraphSwitch) -> Void = usualTurn
    static let usualTurn: (ProcessGraphSwitch) -> Void = { ProcessInspectorWindow.shared.turn($0) }

    // MARK: the classic colours, 0xRRGGBB, all in one place

    static func classic(_ color: ProcessGraphColor) -> Int? {
        switch color {
        case .cpuSystem, .graphics, .charge: 0x00FF00       // the kernel's part
        case .cpuUser: 0xFF0000
        case .memory: 0xFF7700                              // private bytes
        case .swap, .gpu: 0x0080FF                          // physical memory
        case .read: 0xFFFF00                                // reads and others
        case .write, .neural: 0x7700FF
        case .whole, .lost: nil                             // it has none: ours
        }
    }
    static let darkGround = 0x000000, darkLine = 0x005700, lightGround = 0xEFEFEF, lightLine = 0xC7C7C7

    static var isDark: Bool { ProcessRowPaint.luminance(NSColor(Neon.textPrimary)) > ProcessRowPaint.luminance(NSColor(Neon.card)) }
    static var ground: NSColor { isClassic ? color(isDark ? darkGround : lightGround) : NSColor(Neon.card) }
    static var line: NSColor { isClassic ? color(isDark ? darkLine : lightLine) : NSColor(Neon.stroke) }
    /// Of an area at its top and its bottom. The classic one is even.
    static var fill: [CGFloat] { isClassic ? [0.5, 0.5] : [0.6, 0.25] }

    static func color(_ rgb: Int) -> NSColor {
        NSColor(srgbRed: CGFloat(rgb >> 16 & 0xFF) / 255, green: CGFloat(rgb >> 8 & 0xFF) / 255, blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
    }
}
