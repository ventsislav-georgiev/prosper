import AppKit
import Combine
import ProsperDCH
import SwiftUI
import XCTest
@testable import ProsperApp

// #3225: the plan limits at a vessel of the agents map, and a tile's help. The pool and the clock are the row's own; no window
// is shown, no key or click is posted (a key is handed to the window, a press goes by the accessibility action). Of the life
// cycle rows, "failed rollback" and "foreign signer" do not apply: nothing is written and no code is loaded.

/// A pool with made-up limits, whose pace comes when the row says.
@MainActor private final class LimitsRig {
    var time = 1_000_000.0
    var isOn = true
    /// Used part of the week, per kind of agent; no entry: no account.
    var used = ["claude": 0.5, "codex": 0.2]
    var levels = [AgentMapLevel(harness: "claude", title: "Claude", free: 0.5, known: 1, accounts: 1, age: 60),
                  AgentMapLevel(harness: "codex", title: "Codex", free: nil, known: 0, accounts: 1, age: nil)]
    private(set) var limitReads: [String] = [], paceReads = 0, useReads = 0
    private var gates: [AsyncStream<[String: [String: [AgentPlanLimits.PaceSample]]]>.Continuation] = []
    private(set) var fire: (@MainActor @Sendable () -> Void)?
    var answer: AgentMapUseAnswer?

    static let reset = 1_000_000 + 4 * 3600
    /// A tenth more in half an hour: all of it is used before the reset.
    let samples = ["claude": ["seven_day": [AgentPlanLimits.PaceSample(t: 1_000_000 - 1800, u: 0.4, r: Double(LimitsRig.reset)),
                                            AgentPlanLimits.PaceSample(t: 1_000_000 - 60, u: 0.5, r: Double(LimitsRig.reset))]]]

    func value(_ harness: String) -> AgentPlanLimits? {
        used[harness].map { u in
            AgentPlanLimits(groups: [.init(harness: harness, title: harness.capitalized, pool: nil, accounts: [
                .init(label: harness, isCurrent: true, util: ["seven_day": u], at: time, reset: ["seven_day": Self.reset], cooldown: [:],
                      claims: [("seven_day", "week")], now: time, harness: harness)])])
        }
    }

    private var pool: AgentMapPool {
        AgentMapPool(open: {
            AgentMapReader(read: { _, _ in self.useReads += 1; let a = self.answer; return Task { a } }, close: {})
        }, levels: { _ in self.levels }, limits: { h, _ in self.limitReads.append(h); return self.value(h) }, pace: { _ in
            self.paceReads += 1
            let (stream, gate) = AsyncStream<[String: [String: [AgentPlanLimits.PaceSample]]]>.makeStream()
            self.gates.append(gate)
            for await s in stream { return s }
            return [:]
        })
    }

    func model(_ power: AgentMapPower = MapPowerFake().power) -> AgentMapModel {
        AgentMapModel(pool: { self.isOn ? self.pool : nil }, power: power, now: { self.time }, after: { _, fire in
            self.fire = fire
            return AnyCancellable {}
        })
    }

    /// Waits for a word, not for a time: the ceiling is only there for a row that is red.
    func until(_ done: () -> Bool) async {
        for _ in 0..<5000 where !done() { await Task.yield(); try? await Task.sleep(nanoseconds: 1_000_000) }
    }

    func landPace(_ i: Int) async {
        await until { gates.count > i }
        guard gates.indices.contains(i) else { return XCTFail("no pace read \(i)") }
        gates[i].yield(samples)
        gates[i].finish()
    }

    /// The next read of the map, at its time.
    func next() async {
        await until { fire != nil }
        guard let f = fire else { return XCTFail("no timer") }
        fire = nil
        time += 10
        f()
    }
}

@MainActor
final class AgentMapLimitsTests: XCTestCase {
    private let w = AgentWindowD1Tests()

    private func opened(_ rig: LimitsRig, _ rows: [AgentMapRow] = []) -> AgentMapModel {
        let m = rig.model()
        m.open(rows)
        addTeardownBlock { @MainActor in m.close() }
        return m
    }

    // MARK: a tile's help

    func testTheHelpSaysThatItStartsAgainOnlyWhereThePoolCounted() async {
        let rig = LimitsRig()
        func row(_ id: String) -> AgentMapRow {
            AgentMapRow(key: AgentSessionKey(dir: "/d", name: id), sessionID: id, harness: "claude", title: id, state: .idle)
        }
        rig.answer = AgentMapUseAnswer(use: ["api": .share(0.38), "web": .noUseToday, "docs": .share(0.62), "cli": .notKnown], at: rig.time,
                                       isOld: false, byConversation: ["api", "web", "cli"])
        let m = opened(rig, ["api", "web", "docs", "cli"].map(row))
        await rig.until { m.shown.tiles.contains { $0.use != .notKnown } }
        let more = "\nCounts the current conversation and starts again after /clear."
        XCTAssertEqual(m.shown.tiles.map(AgentMapWords.help), [
            "api\n38% of the use seen today" + more, "web\nNo use today" + more,
            "docs\n62% of the use seen today", "cli\nUse not known",
        ], "dch's own count goes on over /clear")
        XCTAssertEqual(m.shown.tiles.first.map(AgentMapWords.spoken), "api, Idle, 38 percent of the use seen today", "VoiceOver's stays short")
        // Off: what is known is dch's alone.
        rig.isOn = false
        await rig.next()
        XCTAssertFalse(m.shown.tiles.contains { $0.byConversation })
    }

    func testATileIsDrawnAgainOnlyWhenItsUseChanged() {
        func button(_ use: AgentMapUse) -> AgentMapTileButton {
            let t = AgentMapTile(key: AgentSessionKey(dir: "/d", name: "api"), slot: 0, title: "api", state: .idle, fresh: true, questions: 0,
                                 use: use, area: 1, byConversation: true)
            return AgentMapTileButton(tile: t, slot: CGSize(width: 200, height: 200), selected: false, still: true, contrast: false, theme: 0) {}
        }
        XCTAssertTrue(button(.share(0.3)) == button(.share(0.3)))
        XCTAssertFalse(button(.share(0.3)) == button(.noUseToday))
    }

    // MARK: the limits' life

    func testAPressOpensOneLevelsLimitsAndAnotherPressClosesThem() async {
        let rig = LimitsRig(), m = opened(rig)
        XCTAssertEqual([rig.limitReads.count, rig.paceReads], [0, 0], "nothing is read before a press")
        m.toggleLimits("claude")
        XCTAssertEqual(m.limits, .init(harness: "claude", value: rig.value("claude")!))
        m.toggleLimits("codex")
        XCTAssertEqual(m.limits?.harness, "codex", "one is open at a time, also of a level that is not known yet")
        m.closeLimits("claude")
        XCTAssertEqual(m.limits?.harness, "codex", "the first one's popover says late that it closed")
        m.closeLimits("codex")
        XCTAssertTrue(m.limits == nil)
        m.toggleLimits("codex")
        m.toggleLimits("codex")
        XCTAssertTrue(m.limits == nil, "pressed again")
        m.toggleLimits("shell")
        XCTAssertTrue(m.limits == nil, "no account")
    }

    func testOpenTheyFollowTheMapsOwnReadsAndThePaceIsReadOnce() async throws {
        let rig = LimitsRig(), m = opened(rig)
        m.toggleLimits("claude")
        let plain = try XCTUnwrap(rig.value("claude")), paced = plain.withPace(rig.samples, now: rig.time)
        XCTAssertNotEqual(paced, plain)
        await rig.landPace(0)
        await rig.until { m.limits?.value == paced }
        XCTAssertEqual(m.limits?.value, paced, "the pace came")
        rig.used["claude"] = 0.7
        await rig.next()
        let moved = try XCTUnwrap(rig.value("claude")).withPace(rig.samples, now: rig.time)
        XCTAssertEqual(m.limits?.value, moved, "with the map's next read")
        XCTAssertEqual(rig.paceReads, 1)
        m.closeLimits()
        let before = rig.limitReads.count
        await rig.next()
        XCTAssertEqual(rig.limitReads.count, before, "closed: nothing more is read of them")
    }

    func testAPaceThatComesAfterTheCloseIsDropped() async {
        let rig = LimitsRig(), m = opened(rig)
        m.toggleLimits("claude")
        await rig.until { rig.paceReads == 1 }
        m.closeLimits()
        m.toggleLimits("claude")
        await rig.until { rig.paceReads == 2 }
        let plain = rig.value("claude")
        await rig.landPace(0)
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(m.limits?.value, plain, "the first opening's")
        await rig.landPace(1)
        await rig.until { m.limits?.value != plain }
        XCTAssertNotEqual(m.limits?.value, plain, "its own")
    }

    func testTheyCloseWithWhatTheyStandOn() async {
        for (why, end) in [("hidden", { (_: LimitsRig, m: AgentMapModel) in m.setShown(false) }), ("closed", { _, m in m.close() })] {
            let rig = LimitsRig(), m = opened(rig)
            m.toggleLimits("claude")
            XCTAssertTrue(m.limits != nil, why)
            end(rig, m)
            XCTAssertTrue(m.limits == nil, why)
            m.toggleLimits("claude")
            XCTAssertTrue(m.limits == nil, "\(why): none opens")
        }
        for (why, end) in [("the pool is off", { (r: LimitsRig) in r.isOn = false }), ("its last account is gone", { $0.used["claude"] = nil })] {
            let rig = LimitsRig(), m = opened(rig)
            m.toggleLimits("claude")
            end(rig)
            await rig.next()
            XCTAssertTrue(m.limits == nil, why)
        }
    }

    // MARK: keys

    /// An Agents window that is never shown, its map the rig's, and a key handed to it.
    private func window(_ rig: LimitsRig) -> (AgentWindowModel, AgentsNSWindow, (UInt16, String, Bool?) -> Void) {
        let m = w.windowModel(w.store([w.session("api", .idle)]))
        m.makeMap = { rig.model() }
        m.statsBins = { [] }
        m.statsAXPost = { _, _ in }
        m.setVisible(true)
        m.setMapOn(true)
        let win = AgentsNSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: true)
        win.isReleasedWhenClosed = false
        win.model = m
        win.contentView = NSView()
        m.statsKeysWindow = { [weak win] in win }
        return (m, win, { [weak win] code, chars, again in
            win?.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                            characters: chars, charactersIgnoringModifiers: chars, isARepeat: again ?? false, keyCode: code)!)
        })
    }

    func testEscapeClosesTheLimitsFirstAndReturnOpensThoseOfTheLevelInFocus() {
        let rig = LimitsRig(), (m, win, send) = window(rig)
        defer { m.close(); win.contentView = nil; win.close() }
        func press(_ code: UInt16, _ chars: String = "", again: Bool = false) { send(code, chars, again) }
        m.openMap()
        m.map?.size = CGSize(width: 900, height: 600)
        m.map?.focusLevel("claude", true)
        press(36, "\r")
        XCTAssertEqual(m.map?.limits?.harness, "claude", "Return on a level")
        press(36, "\r", again: true)
        XCTAssertEqual(m.map?.limits?.harness, "claude", "held on it does nothing more")
        press(53, "\u{1b}")
        XCTAssertTrue(m.map != nil && m.map?.limits == nil, "Escape closes the limits and not the map")
        press(53, "\u{1b}", again: true)
        XCTAssertTrue(m.map != nil, "held on too")
        press(124)
        XCTAssertTrue(m.map?.selected != nil)
        press(36, "\r")
        XCTAssertTrue(m.map == nil, "after an arrow Return is the tile's")
        m.openMap()
        press(53, "\u{1b}")
        XCTAssertTrue(m.map == nil, "with no limits open Escape closes the map")
    }

    func testALevelThatGoesTakesTheFocusAlongAndReturnOpensTheSelectedSession() async {
        let rig = LimitsRig(), (m, win, press) = window(rig)
        defer { m.close(); win.contentView = nil; win.close() }
        m.openMap()
        m.map?.size = CGSize(width: 900, height: 600)
        press(124, "", nil)
        XCTAssertTrue(m.map?.selected != nil)
        m.map?.focusLevel("codex", true)
        await rig.next()
        XCTAssertEqual(m.map?.levelInFocus, "codex", "its level is still there")
        rig.levels.removeAll { $0.harness == "codex" }
        await rig.next()
        XCTAssertTrue(m.map != nil && m.map?.levelInFocus == nil)
        press(36, "\r", nil)
        XCTAssertTrue(m.map == nil, "Return is the tile's again")
        XCTAssertEqual(m.selection, .live(AgentSessionKey(dir: "/tmp/dch-test", name: "api")))
    }

    func testTheSettingsLinkClosesTheLimitsAndOpensThePage() {
        let rig = LimitsRig(), (m, win, _) = window(rig)
        defer { m.close(); win.contentView = nil; win.close() }
        let island = AgentIslandController()
        var opened = 0
        island.openPoolSettings = { [weak m] in
            opened += 1
            XCTAssertTrue(m?.map != nil && m?.map?.limits == nil, "closed before the page opens; the map stays")
        }
        m.island = { island }
        m.openMap()
        m.map?.toggleLimits("claude")
        XCTAssertTrue(m.map?.limits != nil)
        m.map?.openSettings()
        XCTAssertEqual(opened, 1)
    }

    /// The popover closes as the mouse goes down outside it, then the button gets the same click.
    func testTheClickThatClosedTheLimitsDoesNotOpenThemAgain() {
        let rig = LimitsRig(), m = opened(rig)
        var event: NSEvent?
        m.limitsClick.event = { event }
        func mouse(_ type: NSEvent.EventType, _ number: Int) {
            event = NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                       eventNumber: number, clickCount: 1, pressure: 1)
        }
        m.toggleLimits("claude")
        mouse(.leftMouseDown, 7)
        m.closeLimits("claude")
        mouse(.leftMouseUp, 7)
        m.toggleLimits("claude")
        XCTAssertTrue(m.limits == nil, "closed by its own click")
        mouse(.leftMouseUp, 8)
        m.toggleLimits("claude")
        XCTAssertEqual(m.limits?.harness, "claude", "the next click opens")
        mouse(.leftMouseDown, 9)
        m.closeLimits("claude")
        mouse(.leftMouseUp, 9)
        m.toggleLimits("codex")
        XCTAssertEqual(m.limits?.harness, "codex", "a click on the other level closes the one and opens the other")
        mouse(.leftMouseDown, 10)
        m.closeLimits("codex")
        mouse(.leftMouseUp, 11)
        m.toggleLimits("codex")
        XCTAssertEqual(m.limits?.harness, "codex", "closed by a click elsewhere")
        mouse(.leftMouseDown, 0)
        m.closeLimits("codex")
        mouse(.leftMouseUp, 0)
        m.toggleLimits("codex")
        XCTAssertEqual(m.limits?.harness, "codex", "a made click has no number: it opens")
        event = nil
        m.closeLimits("codex")
        m.toggleLimits("codex")
        XCTAssertEqual(m.limits?.harness, "codex", "by a key or VoiceOver")
    }

    // MARK: the button

    private func pressable(_ e: Any, _ label: String, depth: Int = 0) -> NSObject? {
        guard depth < 60, let o = e as? NSObject else { return nil }
        if o.responds(to: Selector(("accessibilityLabel"))), (o.value(forKey: "accessibilityLabel") as? String) == label,
           o.responds(to: NSSelectorFromString("accessibilityPerformPress")) { return o }
        for k in o.value(forKey: "accessibilityChildren") as? [Any] ?? [] { if let f = pressable(k, label, depth: depth + 1) { return f } }
        return nil
    }

    func testEachVesselIsAButtonThatSaysWhatItOpens() throws {
        let rig = LimitsRig(), fake = MapPowerFake(), m = rig.model(fake.power)
        m.open([])
        let (win, host) = AXTreeSupport.hosted(AgentMapView(map: m, pick: { _ in }, close: {}).environment(\._accessibilityReduceMotion, false),
                                               CGSize(width: 900, height: 600))
        let restore = AXTreeSupport.axOn()
        defer { restore(); m.close(); win.contentView = nil; win.close() }
        let seen = NSApplication.shared.windows.filter(\.isVisible).count
        for l in rig.levels {
            let words = AgentMapWords.spoken(l)
            let tree = AXTreeSupport.poll(host) { $0.contains { $0.reads(words) } }
            let hit = try XCTUnwrap(tree.first { $0.reads(words) && $0.role == NSAccessibility.Role.button.rawValue }, words)
            XCTAssertEqual(hit.help, "Opens the plan limits of each account.")
            let moves = m.motion?.isOn
            _ = try XCTUnwrap(pressable(host, words)).perform(NSSelectorFromString("accessibilityPerformPress"))
            XCTAssertEqual(rig.limitReads.last, l.harness, "it opens its own")
            XCTAssertEqual(m.motion?.isOn, moves, "the wave is as it was")
            m.closeLimits()
        }
        XCTAssertFalse(win.isVisible)
        XCTAssertEqual(NSApplication.shared.windows.filter(\.isVisible).count, seen, "nothing came on the screen")
    }

    // MARK: pictures

    private func picture<V: View>(_ v: V, _ size: CGSize, _ look: NSAppearance.Name) throws -> Data {
        let (win, host) = AXTreeSupport.hosted(v.environment(\._accessibilityReduceMotion, true), size)
        defer { win.contentView = nil; win.close() }
        win.appearance = NSAppearance(named: look)
        for _ in 0..<4 { host.layoutSubtreeIfNeeded(); RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    func testAtRestTheButtonLooksAsTheVesselAlone() throws {
        let saved = ThemeRuntime.palette
        defer { ThemeRuntime.palette = saved }
        let daylight = try XCTUnwrap(ThemeVariantTests.phaseB.first { $0.title == "Daylight" })
        for (palette, look) in [(ThemePalette.default, NSAppearance.Name.darkAqua), (ThemePalette.load(for: daylight), .aqua)] {
            ThemeRuntime.palette = palette
            for l in LimitsRig().levels {
                let v = AgentMapVessel(level: l, still: true), size = CGSize(width: 132, height: 300)
                XCTAssertEqual(try picture(v, size, look), try picture(v.face, size, look), "\(l.title) \(look.rawValue)")
            }
        }
    }
}
