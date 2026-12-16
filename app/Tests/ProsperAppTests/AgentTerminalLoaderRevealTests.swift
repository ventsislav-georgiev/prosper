import AppKit
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2142: a quick shell's terminal under the loader: the cover (and the loader on it) stays until the shell's first
/// bytes, not the 300 ms reveal, capped at loadingRevealAfter for a quiet one; then the loader goes and the terminal
/// fades in over fadeFor (Reduce Motion: at once). Fakes only (the Rig's spawn, screen and clock), no window shown.
extension AgentTerminalTests {
    /// Old line that makes it red: `after(Self.revealAfter)` for the loader too (revealed at 0.3 s, before any byte), or
    /// the revealed didSet missing (the loader stays, no fade).
    @MainActor
    func testLoaderStaysUntilTheFirstBytesThenTheTerminalFadesIn() {
        let rig = Rig()
        let c = rig.c
        c.loading = Self.key
        c.attach(Self.key)
        rig.grid(80, 24)
        XCTAssertEqual(c.loading, Self.key, "its own shell: the loader stays through the attach")
        rig.clock.advance(0.31)
        XCTAssertFalse(c.revealed, "no 300 ms reveal under the loader")
        XCTAssertEqual(c.fadeIns, 0)
        let io = rig.ios.last
        io?.output(Array("$ ".utf8))
        wait("fed") { c.revealed }
        XCTAssertTrue(c.loading == nil, "the first bytes take the loader away")
        XCTAssertEqual(c.fadeIns, 1, "one fade")
        io?.output(Array("ls\r\n".utf8))
        wait("fed again") { rig.screen?.fed.count == 6 }
        XCTAssertEqual(c.fadeIns, 1, "one fade per reveal, never per chunk")
        c.detach()
    }

    /// A shell that prints nothing still reveals at the cap; a loader for another session goes at this attach (it never
    /// holds a cover it does not own). Old line that makes it red: `loadingRevealAfter` never armed (blank forever), or
    /// no `if loading != key { loading = nil }` in begin().
    @MainActor
    func testLoaderRevealsAQuietShellAtTheCapAndIsDroppedForAnotherSession() {
        let rig = Rig()
        let c = rig.c
        c.loading = Self.key
        c.attach(Self.key)
        rig.clock.advance(AgentTerminalController.loadingRevealAfter - 0.01)
        XCTAssertFalse(c.revealed)
        rig.clock.advance(0.02)
        XCTAssertTrue(c.revealed, "the cap")
        XCTAssertTrue(c.loading == nil)
        XCTAssertEqual(c.fadeIns, 1)
        let rig2 = Rig()
        rig2.c.loading = AgentSessionKey(dir: Self.key.dir, name: "other")
        rig2.c.attach(Self.key)
        XCTAssertTrue(rig2.c.loading == nil, "another session's loader never covers this one")
        rig2.clock.advance(0.31)
        XCTAssertTrue(rig2.c.revealed, "the 300 ms reveal as before")
        XCTAssertEqual(rig2.c.fadeIns, 0, "no loader, no fade")
        c.detach()
        rig2.c.detach()
    }

    /// The fade itself on a layer: alpha 1 as the model value, animated from 0 over fadeFor; Reduce Motion: alpha 1 at
    /// once, no animation. Old line that makes it red: the guard on reduceMotion dropped (an animation under Reduce
    /// Motion), or `layer.opacity = 1` missing (the layer left at its old alpha).
    @MainActor
    func testRevealFadeIsAnOpacityRampOrNoneUnderReduceMotion() throws {
        let layer = CALayer()
        layer.opacity = 0
        AgentTerminalController.fade(layer, reduceMotion: false)
        XCTAssertEqual(layer.opacity, 1)
        let a = try XCTUnwrap(layer.animation(forKey: AgentTerminalController.fadeKey) as? CABasicAnimation)
        XCTAssertEqual(a.keyPath, "opacity")
        XCTAssertEqual(a.fromValue as? Int, 0)
        XCTAssertEqual(a.duration, 0.15, accuracy: 0.001)
        let still = CALayer()
        still.opacity = 0
        AgentTerminalController.fade(still, reduceMotion: true)
        XCTAssertEqual(still.opacity, 1)
        XCTAssertTrue(still.animation(forKey: AgentTerminalController.fadeKey) == nil, "Reduce Motion: no fade")
    }
}
