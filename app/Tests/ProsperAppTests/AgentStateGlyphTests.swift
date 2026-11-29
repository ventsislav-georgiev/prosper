import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp

/// #2150 (operator 2026-11-29: "for the agent session identification, you can play with the working icon ... no need to
/// indicate that via separate icon"): the state mark names the agent; Claude working steps Claude Code's spinner on the
/// render server. Offscreen only: never-shown borderless windows, bare views, private notification centres.
@MainActor
final class AgentStateGlyphTests: XCTestCase {
    static let key = AgentSessionKey(dir: "/tmp/dch-test", name: "api")

    func session(_ agent: String?, _ state: AgentState) -> AgentSession {
        var s = AgentSession(key: Self.key, alias: "", activity: 1, state: state, agents: 0)
        s.agent = agent
        return s
    }

    /// Never ordered front, never key: only gives a view a window.
    func offscreenWindow(_ size: CGSize = CGSize(width: 80, height: 40)) -> NSWindow {
        let w = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: true)
        w.isReleasedWhenClosed = false
        return w
    }

    final class Flag { var on: Bool; init(_ on: Bool) { self.on = on } }

    func spinner(reduce: Flag = Flag(false), visible: Flag = Flag(true), center: NotificationCenter = NotificationCenter())
        -> AgentSpinnerView {
        AgentSpinnerView(frame: CGRect(x: 0, y: 0, width: 14, height: 14), reduceMotion: { reduce.on }, center: center,
                         visible: { _ in visible.on })
    }

    var ink: CGColor { CGColor(srgbRed: 0.85, green: 0.47, blue: 0.34, alpha: 1) }

    /// Red at base: no AgentGlyph.
    func testFramesAreClaudeCodesDarwinSpinnerThereAndBack() {
        XCTAssertEqual(AgentGlyph.frames, ["·", "✢", "✳", "✶", "✻", "✽"])
        XCTAssertEqual(AgentGlyph.spinner, ["·", "✢", "✳", "✶", "✻", "✽", "✽", "✻", "✶", "✳", "✢", "·"])
        XCTAssertEqual(AgentGlyph.interval, 0.12, accuracy: 1e-9, "Claude Code's REPL: Math.floor(o/120)")
        XCTAssertEqual(AgentGlyph.rest, "✻")
    }

    /// Every agent x state: Claude works with the spinner and rests on "✻", Codex draws its mark, needs input keeps "!",
    /// a shell keeps the state's glyph, a History row the hollow dot.
    func testMarkByAgentAndState() {
        typealias M = AgentGlyph.Mark
        let codex = M.symbol(AgentSidebar.AgentKind.codex.symbol)
        let want: [(AgentSidebar.AgentKind?, AgentState, M)] = [
            (.claude, .working, .spinner), (.claude, .idle, .text("✻")), (.claude, .done, .text("✻")), (.claude, .blocked, .text("!")),
            (.codex, .working, codex), (.codex, .idle, codex), (.codex, .done, codex), (.codex, .blocked, .text("!")),
            (nil, .working, .text("✳")), (nil, .idle, .text("●")), (nil, .done, .text("●")), (nil, .blocked, .text("!")),
        ]
        for (k, s, m) in want { XCTAssertEqual(AgentGlyph.mark(s, kind: k), m, "\(String(describing: k)) \(s)") }
        XCTAssertEqual(AgentGlyph.mark(nil, kind: .claude), .text("\u{25CB}"))
        XCTAssertNotEqual(AgentGlyph.mark(.idle, kind: .codex), AgentGlyph.mark(.idle, kind: .claude))
    }

    /// In a (never-shown) window: one discrete, endless keyframe animation of the layer's contents through the 12 steps at
    /// 120 ms each; the steps there and back are the same images.
    func testWorkingSpinnerCarriesTheDiscreteKeyframes() throws {
        let win = offscreenWindow(); defer { win.close() }
        let v = spinner()
        v.set(ink: ink, size: 11)
        XCTAssertTrue(v.glyphLayer.animation(forKey: AgentSpinnerView.animationKey) == nil, "no window: no animation")
        win.contentView?.addSubview(v)
        let a = try XCTUnwrap(v.glyphLayer.animation(forKey: AgentSpinnerView.animationKey) as? CAKeyframeAnimation)
        XCTAssertEqual(a.keyPath, "contents")
        XCTAssertEqual(a.calculationMode, .discrete)
        XCTAssertEqual(a.repeatCount, .infinity)
        XCTAssertEqual(a.duration, 12 * 0.12, accuracy: 1e-9)
        let values = try XCTUnwrap(a.values)
        XCTAssertEqual(values.count, 12)
        XCTAssertEqual(a.keyTimes?.count, 13)
        let images = values.map { $0 as AnyObject }
        for i in 0..<6 { XCTAssertTrue(images[i] === images[11 - i], "step \(i) and \(11 - i) share an image") }
        XCTAssertFalse(win.isVisible, "never on screen")
    }

    /// Reduce Motion: no animation, the still "✻"; turning it off (the workspace notification) starts it.
    func testReduceMotionShowsTheStillAsterisk() throws {
        let win = offscreenWindow(); defer { win.close() }
        let reduce = Flag(true), center = NotificationCenter()
        let v = spinner(reduce: reduce, center: center)
        v.set(ink: ink, size: 11)
        win.contentView?.addSubview(v)
        XCTAssertTrue(v.glyphLayer.animation(forKey: AgentSpinnerView.animationKey) == nil)
        let steps = AgentSpinnerFrames.images(ink: ink, size: 11, scale: win.backingScaleFactor)
        XCTAssertEqual(steps.count, 12)
        let still = try XCTUnwrap(v.glyphLayer.contents as AnyObject?)
        XCTAssertTrue(steps.count == 12 && still === steps[4], "the still frame is ✻ (frame 4)")
        reduce.on = false
        center.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        let deadline = Date().addingTimeInterval(5)   // the change is delivered through DispatchQueue.main
        while v.glyphLayer.animation(forKey: AgentSpinnerView.animationKey) == nil, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertTrue(v.glyphLayer.animation(forKey: AgentSpinnerView.animationKey) != nil)
    }

    /// Hidden, removed or occluded: the animation is gone; back on show, re-add or visibility it returns.
    func testHiddenRemovedOrOccludedStopsAndReturns() {
        let win = offscreenWindow(); defer { win.close() }
        let visible = Flag(true)
        let v = spinner(visible: visible)
        v.set(ink: ink, size: 11)
        let host = win.contentView!
        host.addSubview(v)
        func running() -> Bool { v.glyphLayer.animation(forKey: AgentSpinnerView.animationKey) != nil }
        XCTAssertTrue(running())
        v.isHidden = true
        XCTAssertFalse(running(), "hidden")
        v.isHidden = false
        XCTAssertTrue(running(), "shown again")
        v.removeFromSuperview()
        XCTAssertFalse(running(), "off the window")
        host.addSubview(v)
        XCTAssertTrue(running(), "back in the window")
        visible.on = false
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: win)
        XCTAssertFalse(running(), "occluded")
        visible.on = true
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: win)
        XCTAssertTrue(running(), "visible again")
    }

    /// Many rows, one render: the frame set is drawn once per (ink, size, scale), not per view or per restart.
    func testFrameCacheRendersOncePerInkSizeAndScale() {
        let win = offscreenWindow(); defer { win.close() }
        let odd = CGColor(srgbRed: 0.123, green: 0.456, blue: 0.789, alpha: 1)   // a key no other row uses
        let before = AgentSpinnerFrames.renders
        let views = (0..<40).map { _ in spinner() }
        for v in views { v.set(ink: odd, size: 11); win.contentView?.addSubview(v) }
        for v in views { v.isHidden = true; v.isHidden = false }
        XCTAssertEqual(AgentSpinnerFrames.renders - before, 1, "40 rows, one frame set")
        views.first?.set(ink: odd, size: 13)
        XCTAssertEqual(AgentSpinnerFrames.renders - before, 2, "a new size renders once more")
        XCTAssertEqual(AgentSpinnerFrames.images(ink: odd, size: 11, scale: 3).count, 12)
        XCTAssertEqual(AgentSpinnerFrames.renders - before, 3, "a new scale renders once more")
    }

    /// The spinner views a hosted SwiftUI view holds, depth first.
    func spinners<V: View>(_ view: V, _ size: CGSize = CGSize(width: 320, height: 80)) -> [AgentSpinnerView] {
        let (win, host) = AXTreeSupport.hosted(view, size)
        defer { win.close() }
        for _ in 0..<3 { host.layoutSubtreeIfNeeded(); RunLoop.current.run(until: Date().addingTimeInterval(0.03)) }
        var out: [AgentSpinnerView] = []
        func walk(_ v: NSView) { if let s = v as? AgentSpinnerView { out.append(s) }; v.subviews.forEach(walk) }
        walk(host)
        XCTAssertFalse(win.isVisible, "never on screen")
        return out
    }

    func row(_ agent: String?, _ state: AgentState) -> AgentSidebarRowView {
        AgentSidebarRowView(row: AgentSidebar.row(session(agent, state), details: .all, now: 2), selected: false)
    }

    /// The sidebar row, the island's row and the pane header draw the same glyph: a spinner only for Claude working.
    func testSidebarIslandAndHeaderDrawTheSpinnerOnlyForClaudeWorking() {
        XCTAssertEqual(spinners(row("claude", .working)).count, 1, "sidebar, Claude working")
        XCTAssertEqual(spinners(row("claude", .idle)).count, 0, "sidebar, Claude idle")
        XCTAssertEqual(spinners(row("codex", .working)).count, 0, "sidebar, Codex working")
        XCTAssertEqual(spinners(row("claude", .blocked)).count, 0, "sidebar, Claude blocked")
        XCTAssertEqual(spinners(row("", .working)).count, 0, "sidebar, a shell")
        XCTAssertEqual(spinners(AgentIslandRow(session: session("claude", .working), now: 2, notice: nil, show: .all) {}).count, 1,
                       "island row, Claude working")
        XCTAssertEqual(spinners(AgentIslandRow(session: session("codex", .working), now: 2, notice: nil, show: .all) {}).count, 0,
                       "island row, Codex working")
        XCTAssertEqual(spinners(AgentStateChip(state: .working, kind: .claude)).count, 1, "header, Claude working")
        XCTAssertEqual(spinners(AgentStateChip(state: .working, kind: .claude, ended: true)).count, 0, "header, ended")
        XCTAssertEqual(spinners(AgentStateChip(state: .idle, kind: .claude)).count, 0, "header, Claude idle")
    }

    /// QA n1: the chip's width-reserving hidden chips draw the still glyph, so a working Claude header holds one spinner (the
    /// shown chip), not one per state. Red at base-before-fix: the reserve chip for .working is a second AgentSpinnerView.
    func testHeaderChipReservesItsWidthWithoutHiddenSpinners() {
        XCTAssertEqual(spinners(AgentStateChip(state: .working, kind: .claude)).count, 1, "one spinner, the shown chip")
        XCTAssertEqual(spinners(AgentStateChip(state: .idle, kind: .claude)).count, 0, "none: the reserve is still")
    }

    /// The #2002 marker is gone (no "agent.<kind>" part on line two); the row's one label still names agent and state.
    /// Red at base: the row probes "agent.claude".
    func testSeparateAgentMarkerIsGoneAndTheLabelNamesTheAgent() {
        final class Box { var kinds: Set<String> = [] }
        let box = Box()
        AgentSidebarRowView.probe = { kind, _, _ in box.kinds.insert(kind) }
        defer { AgentSidebarRowView.probe = nil }
        _ = spinners(row("claude", .working))
        _ = spinners(row("codex", .idle))
        XCTAssertFalse(box.kinds.contains { $0.hasPrefix("agent.") }, "\(box.kinds)")
        let claude = row("claude", .working).accessibilityWords, codex = row("codex", .idle).accessibilityWords
        XCTAssertTrue(claude.contains("Claude Code") && claude.contains("Working"), claude)
        XCTAssertTrue(codex.contains("Codex") && codex.contains("Idle"), codex)
    }

    /// For the operator (only with PROSPER_2150_RENDER set to a folder): the sidebar row, scale 1 drawn 4x, as PNGs:
    /// Claude working at three spinner frames, Claude idle, Codex working and idle, Claude needs input.
    func testRenderRowsForTheOperator() throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_2150_RENDER"], !dir.isEmpty else {
            throw XCTSkip("PROSPER_2150_RENDER not set")
        }
        let shots: [(String, String, AgentState, Int?)] = [
            ("claude-working-f0", "claude", .working, 0), ("claude-working-f2", "claude", .working, 2),
            ("claude-working-f5", "claude", .working, 5), ("claude-idle", "claude", .idle, nil),
            ("codex-working", "codex", .working, nil), ("codex-idle", "codex", .idle, nil), ("claude-blocked", "claude", .blocked, nil),
        ]
        let size = CGSize(width: 300, height: 52)
        for (name, agent, state, frame) in shots {
            let (win, host) = AXTreeSupport.hosted(row(agent, state).frame(width: size.width, height: size.height)
                .background(Neon.sidebar), size)
            defer { win.close() }
            host.wantsLayer = true
            for _ in 0..<3 { host.layoutSubtreeIfNeeded(); RunLoop.current.run(until: Date().addingTimeInterval(0.03)) }
            var found: [AgentSpinnerView] = []
            func walk(_ v: NSView) { if let s = v as? AgentSpinnerView { found.append(s) }; v.subviews.forEach(walk) }
            walk(host)
            if let f = frame, let s = found.first, let ink = s.ink {
                let steps = AgentSpinnerFrames.images(ink: ink, size: s.size, scale: 4)
                s.glyphLayer.removeAllAnimations()
                s.glyphLayer.contentsScale = 4
                if steps.indices.contains(f) { s.glyphLayer.contents = steps[f] }
            }
            let px = (w: Int(size.width * 4), h: Int(size.height * 4))
            let ctx = try XCTUnwrap(CGContext(data: nil, width: px.w, height: px.h, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            ctx.translateBy(x: 0, y: CGFloat(px.h)); ctx.scaleBy(x: 4, y: -4)   // the hosting layers are flipped
            try XCTUnwrap(host.layer).render(in: ctx)
            let image = try XCTUnwrap(ctx.makeImage())
            let rep = NSBitmapImageRep(cgImage: image)
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: dir).appendingPathComponent("row-\(name).png"))
        }
    }
}
