import AppKit
import ProsperDCH
import Combine
import CoreText
import SwiftUI

/// #2150 (operator 2026-11-29: "play with the working icon ... no need to indicate that via separate icon"): a live
/// session's state mark names its agent. Claude working: Claude Code's own spinner; Claude at rest: its asterisk;
/// Codex: its mark; needs input keeps "!" and a shell or History row keeps today's glyphs. The state's ink as before.
enum AgentGlyph {
    /// Claude Code's darwin spinner frames (2.1.322: `pr.darwin`), played there and back (`[...n, ...n.toReversed()]`).
    static let frames = ["·", "✢", "✳", "✶", "✻", "✽"]
    static let spinner = frames + frames.reversed()
    /// Claude Code's REPL spinner steps one frame per 120 ms (`Math.floor(o/120)%C.length`).
    static let interval: CFTimeInterval = 0.12
    /// Claude at rest, and the spinner's still frame (Reduce Motion, hidden, occluded): the asterisk Claude Code prints by a
    /// finished turn (its darwin frame 4).
    static let rest = "✻"

    enum Mark: Equatable { case text(String), symbol(String), spinner }

    /// #2790: `block`, a block's row under its agent: its symbol where the agent's marker stands, by the same rule.
    static func mark(_ state: AgentState?, kind: AgentSidebar.AgentKind?, block: Bool = false) -> Mark {
        guard let state else { return .text("\u{25CB}") }   // a History row's hollow dot
        if block, state != .blocked { return .symbol(AgentSidebar.BlockChild.symbol) }
        guard let kind, state != .blocked else { return .text(state.glyph) }
        switch kind {
        case .claude: return state == .working ? .spinner : .text(rest)
        case .codex: return .symbol(kind.symbol)   // shortcut: static in every state, Codex's own motion if one is wanted
        }
    }
}

/// #2150: the mark in its ink at `size` points (unscaled; Neon.font scales it). The spinner lays out as the still "✻"
/// (same width and baseline, so no row moves) and draws over it from a layer that Core Animation steps.
struct AgentStateGlyph: View {
    let mark: AgentGlyph.Mark
    let size: CGFloat
    let ink: Color

    var body: some View {
        Group {
            switch mark {
            case .text(let s): Text(s).font(Neon.font(size, weight: .bold))
            // the symbol is wider than a text glyph: smaller, so it keeps the mark's slot
            case .symbol(let name): Image(systemName: name).font(Neon.font(size * 0.72, weight: .bold))
            case .spinner:
                Text(AgentGlyph.rest).font(Neon.font(size, weight: .bold)).hidden()
                    .overlay(AgentSpinnerGlyph(ink: ink, size: sz(size)).accessibilityHidden(true))
            }
        }
        .foregroundStyle(ink)
    }
}

/// #2150: the spinner's frames, rendered once per (ink, size, scale) for every row that shows them.
@MainActor
enum AgentSpinnerFrames {
    struct Key: Hashable { let ink: [CGFloat], size: CGFloat, scale: CGFloat }
    private static var cache: [Key: [CGImage]] = [:]
    /// Counting seam: frame sets rendered (one per key, whatever the number of rows).
    static var renders = 0

    /// The 12 spinner steps (six images, shared there and back); [] when the glyphs could not be drawn.
    static func images(ink: CGColor, size: CGFloat, scale: CGFloat) -> [CGImage] {
        let srgb = ink.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil) ?? ink
        let key = Key(ink: srgb.components ?? [], size: size, scale: scale)
        if let hit = cache[key] { return hit }
        renders += 1
        let drawn = AgentGlyph.frames.compactMap { draw($0, ink: srgb, size: size, scale: scale) }
        guard drawn.count == AgentGlyph.frames.count else { return [] }
        let steps = AgentGlyph.spinner.compactMap { f in AgentGlyph.frames.firstIndex(of: f).map { drawn[$0] } }
        cache[key] = steps
        return steps
    }

    /// One glyph in a square of the font's line height, centred by its advance, on the line's baseline.
    static func draw(_ glyph: String, ink: CGColor, size: CGFloat, scale: CGFloat) -> CGImage? {
        let font = NSFont.systemFont(ofSize: size, weight: .bold)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: glyph, attributes: [
            .font: font, .foregroundColor: NSColor(cgColor: ink) ?? .white]))
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        let side = ceil(max(ascent + descent, width))
        let px = Int(ceil(side * max(1, scale)))
        guard px > 0, let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.scaleBy(x: max(1, scale), y: max(1, scale))
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: (side - width) / 2, y: descent + (side - ascent - descent) / 2)
        CTLineDraw(line, ctx)
        return ctx.makeImage()
    }
}

/// #2150: the spinner. One layer whose `contents` a discrete CAKeyframeAnimation steps through the shared frames, so the
/// render server runs it: no timer, no SwiftUI body and no main-thread work per frame. It runs only in a window, not
/// hidden, while the window is visible (not occluded) and Reduce Motion is off; otherwise the still "✻" shows.
final class AgentSpinnerView: NSView {
    static let animationKey = "spinner"
    let glyphLayer = CALayer()
    /// nil until SwiftUI's first update: nothing is rendered before the ink is known.
    private(set) var ink: CGColor?
    private(set) var size: CGFloat = 11
    private let reduceMotion: () -> Bool
    private let visible: @MainActor (NSWindow) -> Bool
    private var sinks: [AnyCancellable] = []
    private var occlusion: AnyCancellable?

    /// Seams for tests: `reduceMotion` and `center` (the workspace's), `visible` (the window's occlusion state).
    init(frame: NSRect = .zero,
         reduceMotion: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion },
         center: NotificationCenter = NSWorkspace.shared.notificationCenter,
         visible: @escaping @MainActor (NSWindow) -> Bool = { $0.occlusionState.contains(.visible) }) {
        self.reduceMotion = reduceMotion
        self.visible = visible
        super.init(frame: frame)
        wantsLayer = true
        glyphLayer.contentsGravity = .center
        layer?.addSublayer(glyphLayer)
        // inline when posted on main (a test's main-queue block never drains a hop to main), else hop to main
        sinks.append(center.publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
            .sink { [weak self] _ in
                guard Thread.isMainThread else { DispatchQueue.main.async { self?.restart() }; return }
                MainActor.assumeIsolated { self?.restart() }
            })
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// From SwiftUI's update (a theme, appearance or scale change), never per frame: re-renders only for a new key.
    func set(ink: CGColor, size: CGFloat) {
        guard ink != self.ink || size != self.size else { return }
        self.ink = ink; self.size = size
        restart()
    }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        glyphLayer.frame = bounds
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {   // CA drops animations on removal; follow the new window's occlusion
        super.viewDidMoveToWindow()
        occlusion = window.map { w in
            NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification, object: w)
                .sink { [weak self] _ in MainActor.assumeIsolated { self?.restart() } }
        }
        restart()
    }
    override func viewDidHide() { super.viewDidHide(); restart() }
    override func viewDidUnhide() { super.viewDidUnhide(); restart() }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); restart() }

    var animating: Bool {
        guard let w = window, !isHiddenOrHasHiddenAncestor, !reduceMotion() else { return false }
        return visible(w)
    }

    /// Stops the steps, shows the still frame, then starts the steps again when `animating`.
    func restart() {
        glyphLayer.removeAnimation(forKey: Self.animationKey)
        guard let ink else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let steps = AgentSpinnerFrames.images(ink: ink, size: size, scale: scale)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        glyphLayer.contentsScale = scale
        glyphLayer.contents = AgentGlyph.spinner.firstIndex(of: AgentGlyph.rest).flatMap { steps.indices.contains($0) ? steps[$0] : nil }
        glyphLayer.frame = bounds
        CATransaction.commit()
        guard animating, !steps.isEmpty else { return }
        let a = CAKeyframeAnimation(keyPath: "contents")
        a.values = steps
        a.keyTimes = (0...steps.count).map { NSNumber(value: Double($0) / Double(steps.count)) }   // discrete: n + 1 times
        a.calculationMode = .discrete
        a.duration = AgentGlyph.interval * Double(steps.count)
        a.repeatCount = .infinity
        glyphLayer.add(a, forKey: Self.animationKey)
    }
}

/// SwiftUI wrapper; the ink resolves in the view's appearance (a dynamic theme colour follows it).
struct AgentSpinnerGlyph: NSViewRepresentable {
    let ink: Color
    let size: CGFloat
    func makeNSView(context: Context) -> AgentSpinnerView { AgentSpinnerView() }
    func updateNSView(_ v: AgentSpinnerView, context: Context) {
        var cg = CGColor.white
        v.effectiveAppearance.performAsCurrentDrawingAppearance { cg = NSColor(ink).cgColor }
        v.set(ink: cg, size: size)
    }
}
