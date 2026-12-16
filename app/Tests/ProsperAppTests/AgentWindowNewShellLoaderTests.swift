import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2142: New shell on an empty pane answers in the click's own turn: the pills go and the loading hand shows in that
/// pane only; dch's answer lands the row and hands the loader to the pane's terminal (it goes at the first bytes); a
/// refused or failed spawn brings the pills back with the line saying why. Offscreen: the spawn is a recorder, the
/// pills are read from built view values and their actions called (no host, no click, no window shown).
extension AgentWindowD1Tests {
    @MainActor
    func newShellLoaderModel(_ layout: PaneLayout, _ spawns: SpawnCalls, _ st: AgentIslandStore) -> AgentWindowModel {
        let m = newSessionModel(st, spawns, layouts: layoutSuite())
        m.paneArea = CGRect(x: 0, y: 0, width: 3000, height: 1000)
        m.adopt(layout)
        m.select(nil)
        return m
    }

    /// The loader in the view pane `id` builds (nil: none).
    @MainActor
    func newShellLoader(_ m: AgentWindowModel, _ id: UUID) throws -> ProsperTraceLoader? {
        let view = AgentPaneArea(model: m, scrolls: false).pane(id, compact: m.layout.panes.count > 1)
        if let d = paneRiderFind(view, AgentDetailView.self) { return paneRiderFind(d.body, ProsperTraceLoader.self) }
        let u = try XCTUnwrap(paneRiderFind(view, AgentUnfocusedPane.self), "a pane view: \(type(of: view))")
        return paneRiderFind(u.body, ProsperTraceLoader.self)
    }

    /// The press, then in the same turn (no main drain): the pressed pane builds the loader and no pill; the other pane
    /// keeps its card as it was. Prosper's own main-thread time from the press to the loader built is under 16 ms.
    /// Old line that makes it red: no `shellLoading = (layout.focused, key)` in spawn (the pills stay, no loader), or
    /// emptyCard without its `shellLoading?.pane == pane` branch.
    @MainActor
    func testNewShellPressHidesThePillsAndShowsTheLoaderInTheSameTurn() throws {
        try withPaneMenu(true) { try withNewSessionPrefs {
            let two = paneLayout([nil, nil])
            let a = try XCTUnwrap(two.order.first), b = try XCTUnwrap(two.order.last)
            let st = store([]), s = SpawnCalls(), m = newShellLoaderModel(two, s, st)
            defer { m.close() }
            XCTAssertTrue(try newShellLoader(m, b) == nil, "no loader before the press")
            let pill = try XCTUnwrap(try emptyPanePills(m, b).first { $0.title == "New shell" })
            let start = DispatchTime.now().uptimeNanoseconds
            pill.action()
            _ = AgentPaneArea(model: m, scrolls: false).pane(b, compact: true)   // the pane's value, as a redraw builds it
            let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6   // the walk below is the test's, not Prosper's
            let loader = try newShellLoader(m, b)
            XCTAssertTrue(loader != nil, "the loader in the pressed pane, in the click's turn")
            XCTAssertEqual(try emptyPanePills(m, b).count, 0, "its pills hidden")
            XCTAssertEqual(s.calls.count, 1, "one spawn")
            XCTAssertTrue(m.shellLoading?.pane == b)
            XCTAssertTrue(try newShellLoader(m, a) == nil, "the other pane: no loader")
            XCTAssertEqual(try emptyPanePills(m, a).map(\.title), ["Close Pane", "New shell", "New session"], "its card as it was")
            XCTAssertLessThan(ms, 16, "Prosper's main-thread time from the press to the loader: \(ms) ms")
            // Focus moved away meanwhile: the unfocused pane still draws its loader (its Inputs carry it).
            m.focusPane(a)
            XCTAssertTrue(try newShellLoader(m, b) != nil, "unfocused: the loader stays")
            XCTAssertEqual(try emptyPanePills(m, b).count, 0)
        } }
    }

    /// For the operator, only with PROSPER_RENDER_DIR set: the empty pane before the press and just after it (the
    /// loader), at scale 1, never shown (a hosting view out of any window, cached into a 1x bitmap).
    @MainActor
    func testNewShellRenderBeforeAndAfterThePress() throws {
        guard let dir = Self.renderDir else { throw XCTSkip("PROSPER_RENDER_DIR not set") }
        try withPaneMenu(true) { try withNewSessionPrefs {
            let st = store([]), s = SpawnCalls(), m = newShellLoaderModel(paneLayout([nil]), s, st)
            defer { m.close() }
            let pane = m.layout.focused
            @MainActor func shot(_ name: String) throws {
                let view = AgentPanePlaceholder.emptyCard(m, pane: pane).background(Neon.bgBottom)
                    .frame(width: 640, height: 400).environment(\.colorScheme, .dark)
                let h = NSHostingView(rootView: view)
                h.frame = CGRect(x: 0, y: 0, width: 640, height: 400)
                h.layoutSubtreeIfNeeded()
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
                h.layoutSubtreeIfNeeded()
                let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 640, pixelsHigh: 400,
                                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                rep.size = h.bounds.size
                h.cacheDisplay(in: h.bounds, to: rep)
                try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: dir.appendingPathComponent("2142-\(name).png"))
            }
            try shot("before")
            try XCTUnwrap(try emptyPanePills(m, pane).first { $0.title == "New shell" }).action()
            try shot("after-press")
        } }
    }

    /// dch's answer, then the row: the shell lands in the pane, the card's loader goes and the pane's terminal holds it
    /// (keyed to the shell) until its first bytes. Old line that makes it red: no `terminal.loading = p.key` in landSpawn
    /// (nil), or the pendingSpawn didSet not clearing shellLoading (the card's loader stays).
    @MainActor
    func testNewShellAnswerLandsTheRowAndHandsTheLoaderToItsTerminal() throws {
        try withPaneMenu(true) { try withNewSessionPrefs {
            Preferences.agentWindowNewSessionFolder = "/Users/example/last"
            let st = store([]), s = SpawnCalls(), m = newShellLoaderModel(paneLayout([nil]), s, st)
            defer { m.close() }
            let pane = m.layout.focused
            try XCTUnwrap(try emptyPanePills(m, pane).first { $0.title == "New shell" }).action()
            let key = AgentSessionKey(dir: "/tmp/dch-test", name: "last")
            XCTAssertTrue(m.shellLoading?.key == key)
            s.done.last?(key, nil)
            XCTAssertTrue(m.shellLoading?.key == key, "answered, not listed yet: the loader stays")
            st.sessions = [mapped("last")]
            XCTAssertEqual(m.layout.panes.first { $0.id == pane }?.target, paneTarget("last"), "the shell landed")
            XCTAssertTrue(m.shellLoading == nil, "the card's loader gone with the card")
            XCTAssertEqual(m.terminal.loading, key, "the terminal shows it until its first bytes")
        } }
    }

    /// R1b F1: New shell, then the New session form opened before dch answers, then the answer (OK), then Cancel: the
    /// loader is gone (the form's open drops the pending start, and with it the card's loader) and the pane's pills are
    /// back, focused or not. Old line that makes it red: openNewSession without `pendingSpawn = nil` (the answer's
    /// "a quick shell's answer under a form opened since" return leaves shellLoading set for good).
    @MainActor
    func testNewShellAnswerUnderAFormOpenedSinceLeavesNoLoaderAfterCancel() throws {
        try withPaneMenu(true) { try withNewSessionPrefs {
            Preferences.agentIslandNewSessionCommand = "claude"   // typed: the island is asked nothing
            let two = paneLayout([nil, nil])
            let a = try XCTUnwrap(two.order.first), b = try XCTUnwrap(two.order.last)
            let st = store([]), s = SpawnCalls(), m = newShellLoaderModel(two, s, st)
            defer { m.close() }
            try XCTUnwrap(try emptyPanePills(m, b).first { $0.title == "New shell" }).action()
            XCTAssertTrue(m.shellLoading?.pane == b)
            m.openNewSession()
            XCTAssertTrue(m.newSession != nil, "the form is open")
            let key = AgentSessionKey(dir: "/tmp/dch-test", name: try XCTUnwrap(s.calls.last?.name ?? nil))
            s.done.last?(key, nil)
            m.cancelNewSession()
            XCTAssertTrue(m.newSession == nil, "the form is gone")
            XCTAssertTrue(m.shellLoading == nil, "no loader left behind")
            XCTAssertTrue(try newShellLoader(m, b) == nil)
            XCTAssertEqual(try emptyPanePills(m, b).map(\.title), ["Close Pane", "New shell", "New session"], "the pills back")
            m.focusPane(a)
            XCTAssertTrue(try newShellLoader(m, b) == nil, "unfocused: no loader either")
            XCTAssertEqual(try emptyPanePills(m, b).map(\.title), ["Close Pane", "New shell", "New session"])
        } }
    }

    /// A refused spawn (busy) never shows the loader; a failed one (dch's line) takes it away: the pills are back and the
    /// line shows where it shows today (the spawn dir's line). Old line that makes it red: no `shellLoading = nil` in
    /// spawned's failure branch (the loader stays over the pills).
    @MainActor
    func testNewShellRefusedOrFailedSpawnBringsThePillsBackWithTheLine() throws {
        try withPaneMenu(true) { try withNewSessionPrefs {
            let st = store([]), s = SpawnCalls(), m = newShellLoaderModel(paneLayout([nil]), s, st)
            defer { m.close() }
            let pane = m.layout.focused
            let dirLine = AgentSessionKey(dir: "/tmp/dch-test", name: "")
            s.accept = false
            try XCTUnwrap(try emptyPanePills(m, pane).first { $0.title == "New shell" }).action()
            XCTAssertTrue(m.shellLoading == nil, "refused: no loader")
            XCTAssertTrue(try newShellLoader(m, pane) == nil)
            XCTAssertTrue(try emptyPanePills(m, pane).contains { $0.title == "New shell" }, "the pills stay")
            XCTAssertNotNil(st.actions[dirLine], "the refusal says why")
            s.accept = true
            try XCTUnwrap(try emptyPanePills(m, pane).first { $0.title == "New shell" }).action()
            XCTAssertTrue(try newShellLoader(m, pane) != nil)
            let text = "New session failed: dch: example: exited 1"
            st.actions[dirLine] = text   // the island writes it before done, as its spawn does
            s.done.last?(nil, text)
            XCTAssertTrue(m.shellLoading == nil, "failed: the loader goes")
            XCTAssertTrue(try newShellLoader(m, pane) == nil)
            XCTAssertEqual(try emptyPanePills(m, pane).map(\.title), ["New shell", "New session"], "the pills back")
            XCTAssertEqual(st.actions[dirLine], text, "dch's line where it shows today")
        } }
    }
}
