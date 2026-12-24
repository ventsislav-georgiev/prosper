import AppKit
import Combine
import SwiftUI
import XCTest
@testable import ProsperApp

// #2906: the wave on the agents map's levels, and each reason it stands still. The power, the key window and their notices
// are the row's own; every window here is never shown. Of the life cycle rows, "failed rollback" and "foreign signer" do not
// apply: nothing is written and no code is loaded.

/// The Mac's power and key window as a row says; its notices go through a center of its own.
@MainActor final class MapPowerFake {
    var battery = false, low = false, key = true
    /// False: the system gives no battery notice.
    var canWatch = true
    let center = NotificationCenter()
    private(set) var tells: [Int: @MainActor () -> Void] = [:]
    /// Every one ever given, also those let go of.
    private(set) var all: [@MainActor () -> Void] = []

    var power: AgentMapPower {
        AgentMapPower(onBattery: { self.battery }, lowPower: { self.low }, isKey: { _ in self.key }, watchBattery: { tell in
            guard self.canWatch else { return nil }
            let id = self.all.count
            self.all.append(tell)
            self.tells[id] = tell
            return AnyCancellable { MainActor.assumeIsolated { self.tells[id] = nil } }
        }, center: center)
    }

    func setBattery(_ on: Bool) { battery = on; tells.values.forEach { $0() } }
    func setLow(_ on: Bool) { low = on; center.post(name: .NSProcessInfoPowerStateDidChange, object: nil) }
    func setKey(_ on: Bool, _ window: NSWindow) {
        key = on
        center.post(name: on ? NSWindow.didBecomeKeyNotification : NSWindow.didResignKeyNotification, object: window)
    }
}

@MainActor
final class AgentMapMotionTests: XCTestCase {
    private func level(_ free: Double?, age: Double = 60, harness: String = "claude") -> AgentMapLevel {
        AgentMapLevel(harness: harness, title: "Claude", free: free, known: 1, accounts: 1, age: age)
    }

    private func waves(_ v: NSView) -> [AgentMapWaveView] { (v as? AgentMapWaveView).map { [$0] } ?? v.subviews.flatMap { waves($0) } }

    private func settle(_ host: NSView) {
        for _ in 0..<4 { host.layoutSubtreeIfNeeded(); RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    }

    /// One vessel with an owner of its own, moving unless `fake` or `level` says otherwise.
    @MainActor private final class Rig {
        let fake: MapPowerFake, motion = AgentMapMotion(), win: NSWindow, host: NSHostingView<AgentMapVessel>
        init(_ level: AgentMapLevel, fake: MapPowerFake, still: Bool) {
            self.fake = fake
            motion.start(shown: true, power: fake.power)
            (win, host) = AXTreeSupport.hosted(AgentMapVessel(level: level, still: still, motion: motion), CGSize(width: 140, height: 300))
        }
        func show(_ level: AgentMapLevel, still: Bool = false) { host.rootView = AgentMapVessel(level: level, still: still, motion: motion) }
    }

    private func rig(_ level: AgentMapLevel? = nil, _ fake: MapPowerFake = MapPowerFake(), still: Bool = false) -> Rig {
        let r = Rig(level ?? self.level(0.5), fake: fake, still: still)
        settle(r.host)
        addTeardownBlock { @MainActor in
            XCTAssertFalse(r.win.isVisible, "never shown")
            r.motion.stop()
            r.win.contentView = nil
            r.win.close()
        }
        return r
    }

    private func assertMoves(_ host: NSView, _ why: String = "", line: UInt = #line) {
        let all = waves(host)
        XCTAssertFalse(all.isEmpty, "no wave view \(why)", line: line)
        for v in all {
            XCTAssertEqual(v.wave.animationKeys() ?? [], [AgentMapWaveView.animationKey], "one animation \(why)", line: line)
            XCTAssertFalse(v.wave.isHidden, why, line: line)
            XCTAssertGreaterThan(v.wave.path?.boundingBoxOfPath.height ?? 0, 0, why, line: line)
        }
    }

    /// `drawn` false: SwiftUI has not drawn yet, so the wave's view must be flat by itself.
    private func assertStill(_ host: NSView, drawn: Bool = true, _ why: String = "", line: UInt = #line) {
        for v in waves(host) {
            XCTAssertEqual(v.wave.animationKeys() ?? [], [], "no animation \(why)", line: line)
            if drawn { XCTAssertTrue(v.wave.isHidden, "drawn without it \(why)", line: line) }
            let tops = Set(points(v.wave.path).map { ($0.y * 1000).rounded() })
            XCTAssertLessThanOrEqual(tops.count, 2, "flat: only a bottom and a surface \(why)", line: line)
        }
    }

    private func points(_ path: CGPath?) -> [CGPoint] {
        var out: [CGPoint] = []
        path?.applyWithBlock { e in if e.pointee.type != .closeSubpath { out.append(e.pointee.points[0]) } }
        return out
    }

    /// Moves; after `stop` flat at once, before SwiftUI draws; after `go` it moves again.
    private func check(_ stop: (Rig) -> Void, _ go: (Rig) -> Void, line: UInt = #line) {
        let r = rig()
        assertMoves(r.host, "at first", line: line)
        stop(r)
        assertStill(r.host, drawn: false, "at once", line: line)
        settle(r.host)
        assertStill(r.host, "stopped", line: line)
        XCTAssertEqual(waves(r.host).count, 1, line: line)
        go(r)
        settle(r.host)
        assertMoves(r.host, "again", line: line)
    }

    // MARK: Each reason alone

    func testHiddenItStands() { check({ $0.motion.setShown(false) }, { $0.motion.setShown(true) }) }
    func testInAWindowThatIsNotKeyItStands() { check({ $0.fake.setKey(false, $0.win) }, { $0.fake.setKey(true, $0.win) }) }
    func testOnBatteryItStands() { check({ $0.fake.setBattery(true) }, { $0.fake.setBattery(false) }) }
    func testInLowPowerModeItStands() { check({ $0.fake.setLow(true) }, { $0.fake.setLow(false) }) }

    func testTheLowPowerNoticeComesOnAnotherQueue() {
        let r = rig(), center = r.fake.center
        r.fake.low = true
        let sent = expectation(description: "sent")
        DispatchQueue.global().async { center.post(name: .NSProcessInfoPowerStateDidChange, object: nil); sent.fulfill() }
        wait(for: [sent], timeout: 5)
        let end = Date().addingTimeInterval(5)
        while r.motion.isOn, Date() < end { settle(r.host) }
        XCTAssertFalse(r.motion.isOn)
        settle(r.host)
        assertStill(r.host)
    }

    func testAnotherWindowsKeyNoticeChangesNothing() {
        let r = rig(), other = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true)
        other.isReleasedWhenClosed = false
        r.fake.center.post(name: NSWindow.didResignKeyNotification, object: other)
        assertMoves(r.host)
        r.fake.setKey(false, r.win)
        r.fake.center.post(name: NSWindow.didBecomeKeyNotification, object: other)
        settle(r.host)
        assertStill(r.host)
    }

    func testUnderReduceMotionItStands() {
        let r = rig()
        r.show(level(0.5), still: true)
        settle(r.host)
        assertStill(r.host)
        r.show(level(0.5))
        settle(r.host)
        assertMoves(r.host)
    }

    func testUnderIncreaseContrastItStands() {
        let saved = ThemeRuntime.increaseContrast
        defer { ThemeRuntime.increaseContrast = saved; ThemeStore.shared.objectWillChange.send() }
        ThemeRuntime.increaseContrast = false
        let r = rig()
        assertMoves(r.host)
        ThemeRuntime.increaseContrast = true
        ThemeStore.shared.objectWillChange.send()   // as ThemeStore tells it after the system's notice
        settle(r.host)
        assertStill(r.host)
        ThemeRuntime.increaseContrast = false
        ThemeStore.shared.objectWillChange.send()
        settle(r.host)
        assertMoves(r.host)
    }

    func testAnOldReadingStands() {
        let r = rig()
        r.show(level(0.5, age: 3601))
        settle(r.host)
        assertStill(r.host)
        r.show(level(0.5, age: 3600))
        settle(r.host)
        assertMoves(r.host)
    }

    func testALevelNotKnownEmptyOrFullStands() {
        let r = rig()
        for free in [nil, 0, 1, .nan, -1, 2] as [Double?] {
            r.show(level(free))
            settle(r.host)
            assertStill(r.host, "\(String(describing: free))")
            r.show(level(0.5))
            settle(r.host)
            assertMoves(r.host, "after \(String(describing: free))")
        }
    }

    func testWhenNothingTellsOfTheBatteryItStands() {
        let fake = MapPowerFake()
        fake.canWatch = false
        let r = rig(nil, fake)
        assertStill(r.host)
        XCTAssertFalse(r.motion.isOn)
    }

    func testTwoReasonsAndOneGoes() {
        let r = rig()
        r.fake.setBattery(true)
        r.fake.setKey(false, r.win)
        settle(r.host)
        r.fake.setBattery(false)
        settle(r.host)
        assertStill(r.host, "still not key")
        r.fake.setKey(true, r.win)
        settle(r.host)
        assertMoves(r.host)
    }

    // MARK: The map's life

    private func map(_ fake: MapPowerFake) -> AgentMapModel {
        let levels = [level(0.5), level(0.7, harness: "codex")]
        return AgentMapModel(pool: { AgentMapPool(open: { AgentMapReader(read: { _, _ in Task { nil } }, close: {}) }, levels: { _ in levels }) },
                             power: fake.power, now: { 1_000_000 }, after: { _, _ in AnyCancellable {} })
    }

    private func hosted(_ m: AgentMapModel, reduceMotion: Bool = false) -> (NSWindow, NSView) {
        let (win, host) = AXTreeSupport.hosted(AgentMapView(map: m, pick: { _ in }, close: {})
            .environment(\._accessibilityReduceMotion, reduceMotion), CGSize(width: 700, height: 600))   // not this Mac's: a test runner can have it on
        addTeardownBlock { @MainActor in m.close(); win.contentView = nil; win.close() }
        return (win, host)
    }

    func testClosedWhileMovingNothingIsLeft() throws {
        let fake = MapPowerFake(), m = map(fake)
        XCTAssertTrue(m.motion == nil && fake.all.isEmpty, "nothing before it opens")
        m.open([])
        let (win, host) = hosted(m)
        settle(host)
        XCTAssertEqual(waves(host).count, 2)
        assertMoves(host)
        let motion = try XCTUnwrap(m.motion)
        XCTAssertEqual(motion.notices, 4)
        XCTAssertEqual(fake.tells.count, 1)
        m.setShown(false)
        assertStill(host, drawn: false, "the map is hidden")
        m.setShown(true)
        settle(host)
        assertMoves(host)
        let held = waves(host)
        m.close()
        for v in held { XCTAssertEqual(v.wave.animationKeys() ?? [], [], "gone at once") }
        XCTAssertTrue(m.motion == nil)
        XCTAssertEqual([motion.notices, fake.tells.count], [0, 0])
        // Notices that were under way change nothing.
        fake.all.forEach { $0() }
        fake.setLow(false)
        fake.setKey(true, win)
        motion.setShown(true)
        XCTAssertFalse(motion.isOn)
        settle(host)
        XCTAssertEqual(waves(host).count, 0, "no vessel")
        // And it opens again.
        m.open([])
        settle(host)
        XCTAssertEqual(waves(host).count, 2)
        assertMoves(host, "opened again")
        XCTAssertEqual(fake.tells.count, 1)
    }

    func testUnderReduceMotionTheWholeMapStands() {
        let m = map(MapPowerFake())
        m.open([])
        let (_, host) = hosted(m, reduceMotion: true)
        settle(host)
        XCTAssertEqual(m.motion?.isOn, true, "nothing else holds it")
        XCTAssertEqual(waves(host).count, 2)
        assertStill(host)
    }

    func testOpenedWhileAReasonHoldsItNeverStarts() {
        for reason in 0..<4 {
            let fake = MapPowerFake(), m = map(fake)
            fake.battery = reason == 0
            fake.low = reason == 1
            fake.key = reason != 2
            m.open([], shown: reason != 3)
            var started = false
            let told = m.motion?.$isOn.sink { if $0 { started = true } }
            let (_, host) = hosted(m)
            settle(host)
            assertStill(host, "reason \(reason)")
            XCTAssertFalse(started, "reason \(reason)")
            told?.cancel()
        }
    }

    func testClosedDuringTheStart() {
        let fake = MapPowerFake(), m = map(fake)
        m.open([])
        let (_, host) = hosted(m)
        host.layoutSubtreeIfNeeded()   // the vessels are there; their window is told on the next turn
        let held = waves(host), motion = m.motion
        m.close()
        settle(host)
        for v in held { XCTAssertEqual(v.wave.animationKeys() ?? [], []) }
        XCTAssertFalse(motion?.isOn ?? true)
        XCTAssertEqual([motion?.notices, fake.tells.count], [0, 0])
    }

    func testTheOwnerDropped() {
        let fake = MapPowerFake()
        var motion: AgentMapMotion? = AgentMapMotion()
        weak let gone = motion
        let win = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true)
        win.isReleasedWhenClosed = false
        motion?.start(shown: true, power: fake.power)
        motion?.take(win)
        XCTAssertEqual(motion?.isOn, true)
        motion = nil
        XCTAssertTrue(gone == nil, "its notices do not hold it")
        XCTAssertEqual(fake.tells.count, 0)
        fake.all.forEach { $0() }
        fake.setKey(false, win)
        fake.setLow(true)
    }

    // MARK: Changes while it moves

    func testAThemeASizeAndALevelChangeKeepOneAnimation() throws {
        let palette = ThemeRuntime.palette, scale = ThemeRuntime.scale
        defer { ThemeRuntime.palette = palette; ThemeStore.shared.setScale(scale) }
        ThemeRuntime.palette = .default
        ThemeStore.shared.setScale(1)
        let r = rig(), v = try XCTUnwrap(waves(r.host).first)
        func to() -> CGFloat? { (v.wave.animation(forKey: AgentMapWaveView.animationKey) as? CABasicAnimation)?.toValue as? CGFloat }
        XCTAssertEqual(to(), -84, "one period is the vessel's width")
        XCTAssertEqual(v.wave.path?.boundingBoxOfPath.width, 168, "one period wider than the vessel")

        let ink = v.wave.fillColor
        ThemeRuntime.palette = ThemePalette.load(for: try XCTUnwrap(ThemeVariantTests.phaseB.first { $0.title == "Daylight" }))
        ThemeStore.shared.objectWillChange.send()
        settle(r.host)
        assertMoves(r.host, "theme")
        XCTAssertNotEqual(v.wave.fillColor, ink, "the new colour")
        XCTAssertEqual(v.wave.fillColor, NSColor(Neon.blue).cgColor)

        let high = v.wave.path?.boundingBoxOfPath.height ?? 0
        r.show(level(0.02))
        assertMoves(r.host, "during a level's glide")
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        settle(r.host)
        assertMoves(r.host, "level")
        XCTAssertLessThan(v.wave.path?.boundingBoxOfPath.height ?? 99, high, "flatter near the bottom")
        XCTAssertLessThan(v.convert(v.bounds, to: r.host).height, 7)

        ThemeStore.shared.setScale(1.5)
        settle(r.host)
        assertMoves(r.host, "size")
        XCTAssertEqual(to(), -v.bounds.width, "a period of the new width")
        XCTAssertEqual(v.bounds.width, sz(84), accuracy: 1, "the view is on whole points")
        XCTAssertGreaterThan(v.bounds.width, 100)
        XCTAssertTrue(waves(r.host).first === v, "the same view through all of it")
    }

    func testALiftStaysInTheVesselAndHidesNoLevel() {
        for whole in [48, 101.3, 190] as [CGFloat] {
            for i in 0...1000 {
                let h = AgentMapLiquid.height(Double(i) / 1000, in: whole), lift = AgentMapLiquid.lift(h, in: whole)
                XCTAssertTrue(lift >= 0 && lift <= sz(3) && h + lift <= whole && h - lift >= 0, "\(i) in \(whole): \(lift)")
                XCTAssertEqual(lift > 0, i > 0 && i < 1000, "\(i) in \(whole)")
            }
        }
    }

    func testItTakesNoClickAndIsNotInTheAccessibilityTree() throws {
        let r = rig(), v = try XCTUnwrap(waves(r.host).first)
        XCTAssertTrue(v.hitTest(NSPoint(x: v.frame.midX, y: v.frame.midY)) == nil)
        XCTAssertFalse(v.isAccessibilityElement())
        XCTAssertTrue(v.isAccessibilityHidden())
    }

    // MARK: The picture

    /// The liquid as it was drawn before #2906.
    private struct FlatLiquid: View {
        let part: Double, ink: Color
        var body: some View {
            GeometryReader { geo in
                Rectangle().fill(ink)
                    .frame(height: AgentMapLiquid.height(part, in: geo.size.height))
                    .frame(maxHeight: .infinity, alignment: .bottom)
            }
        }
    }

    private func glass<V: View>(_ v: V, _ height: CGFloat) -> some View {
        v.clipShape(RoundedRectangle(cornerRadius: 18)).frame(width: 84, height: height)
    }

    private func liquid(_ part: Double, _ ink: Color, _ height: CGFloat, _ motion: AgentMapMotion, opacity: Double = 1) -> some View {
        AgentMapLiquid(part: part, ink: ink, still: false, opacity: opacity, glass: RoundedRectangle(cornerRadius: 18), waves: true, motion: motion)
            .frame(width: 84, height: height)
    }

    /// The layers as they are, animations left out: sRGB, 2 pixels a point.
    private func picture(_ host: NSView) throws -> (px: [UInt8], image: CGImage) {
        let w = Int(host.bounds.width * 2), h = Int(host.bounds.height * 2)
        let ctx = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 2, y: -2)   // a hosting view's layer is flipped
        try XCTUnwrap(host.layer).render(in: ctx)
        let data = try XCTUnwrap(ctx.data)
        return (Array(UnsafeRawBufferPointer(start: data, count: w * h * 4)), try XCTUnwrap(ctx.makeImage()))
    }

    private func shown(_ host: NSView) throws -> Data {
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        return try XCTUnwrap(rep.tiffRepresentation)
    }

    /// Stops the wave in the middle of a period, as no picture off screen shows an animation.
    private func freeze(_ host: NSView) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for v in waves(host) { v.wave.removeAllAnimations(); v.wave.position.x = -0.3 * v.bounds.width }
        CATransaction.commit()
    }

    private func looks() throws -> [(String, ThemePalette, NSAppearance.Name)] {
        let daylight = try XCTUnwrap(ThemeVariantTests.phaseB.first { $0.title == "Daylight" })
        return [("dark", .default, .darkAqua), ("light", ThemePalette.load(for: daylight), .aqua)]
    }

    func testStillItIsTodaysPictureToThePixel() throws {
        let palette = ThemeRuntime.palette
        defer { ThemeRuntime.palette = palette }
        for (look, p, appearance) in try looks() {
            ThemeRuntime.palette = p
            for height in [48, 101.3, 190] as [CGFloat] {
                var seen = Set<Data>()
                for (part, opacity) in [(0, 1), (0.05, 1), (0.333, 1), (0.5, 1), (0.5, 0.5), (0.97, 1), (1, 1), (1, 0.5)] as [(Double, Double)] {
                    let fake = MapPowerFake(), motion = AgentMapMotion(), size = CGSize(width: 84, height: height.rounded(.up))
                    motion.start(shown: true, power: fake.power)
                    let (old, oldHost) = AXTreeSupport.hosted(glass(FlatLiquid(part: part, ink: Neon.blue).opacity(opacity), height), size)
                    let (new, newHost) = AXTreeSupport.hosted(liquid(part, Neon.blue, height, motion, opacity: opacity), size)
                    defer { for w in [old, new] { w.contentView = nil; w.close() } }
                    for w in [old, new] { w.appearance = NSAppearance(named: appearance) }
                    settle(oldHost)
                    settle(newHost)
                    XCTAssertTrue(motion.isOn)   // it moved before it stands
                    motion.stop()
                    settle(newHost)
                    let name = "\(look) \(height) \(part) \(opacity)", a = try shown(oldHost)
                    XCTAssertTrue(try a == shown(newHost), "\(name): drawn")
                    XCTAssertTrue(try picture(oldHost).px == picture(newHost).px, "\(name): layers")
                    seen.insert(a)
                }
                XCTAssertGreaterThanOrEqual(seen.count, 7, "the levels are in the pictures")
            }
        }
    }

    func testMovingItStaysInTheGlass() throws {
        let size = CGSize(width: 84, height: 190), motion = AgentMapMotion()
        motion.start(shown: true, power: MapPowerFake().power)
        defer { motion.stop() }
        let (full, fullHost) = AXTreeSupport.hosted(glass(Rectangle().fill(.black), 190), size)
        defer { full.contentView = nil; full.close() }
        settle(fullHost)
        let inside = try picture(fullHost).px
        for part in [0.02, 0.05, 0.5, 0.97, 0.99] {
            let (win, host) = AXTreeSupport.hosted(liquid(part, .black, 190, motion), size)
            defer { win.contentView = nil; win.close() }
            settle(host)
            let flat = AgentMapLiquid.height(part, in: 190) * 84 * 4
            freeze(host)
            let px = try picture(host).px
            XCTAssertEqual(px.count, inside.count)
            let alphas = stride(from: 3, to: min(px.count, inside.count), by: 4)
            XCTAssertFalse(alphas.contains { inside[$0] == 0 && px[$0] > 0 }, "\(part): nothing outside")
            XCTAssertTrue(alphas.contains { inside[$0] == 255 && px[$0] == 0 }, "\(part): not full")
            let wet = CGFloat(alphas.filter { px[$0] > 127 }.count)
            XCTAssertGreaterThan(wet, flat * 0.5, "\(part): not empty")
            XCTAssertLessThan(wet, flat * 1.1 + 200, "\(part): as much as the level")
        }
    }

    /// PROSPER_RENDER_DIR: one sheet, 0, 5, 50, 97 and 100 percent from left to right; dark still, dark moving, light still, light moving.
    func testThePictures() throws {
        let palette = ThemeRuntime.palette
        defer { ThemeRuntime.palette = palette }
        let cell = CGSize(width: 140, height: 270), parts = [0, 0.05, 0.5, 0.97, 1]
        let sheet = try XCTUnwrap(CGContext(data: nil, width: 5 * 280, height: 4 * 540, bitsPerComponent: 8, bytesPerRow: 0,
                                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        for (l, (look, p, appearance)) in try looks().enumerated() {
            ThemeRuntime.palette = p
            for (x, part) in parts.enumerated() {
                var both: [[UInt8]] = []
                for moves in [false, true] {
                    let motion = AgentMapMotion()
                    motion.start(shown: moves, power: MapPowerFake().power)
                    defer { motion.stop() }
                    let view = AgentMapVessel(level: level(part), still: false, motion: motion).padding(10)
                        .frame(width: cell.width, height: cell.height).background(Neon.sidebar)
                    let (win, host) = AXTreeSupport.hosted(view, cell)
                    defer { win.contentView = nil; win.close() }
                    win.appearance = NSAppearance(named: appearance)
                    settle(host)
                    freeze(host)
                    let (px, image) = try picture(host)
                    both.append(px)
                    sheet.draw(image, in: CGRect(x: x * 280, y: (3 - 2 * l - (moves ? 1 : 0)) * 540, width: 280, height: 540))
                }
                XCTAssertEqual(both.first == both.last, part == 0 || part == 1, "\(look) \(part): only a level between has a wave")
            }
        }
        if let folder = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map({ URL(fileURLWithPath: $0) }) {
            let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(sheet.makeImage()))
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent("vessels.png"))
        }
    }

    /// Only with PROSPER_MAP_MEASURE: this process's CPU time over 30 s with two vessels still, then moving. Asserts no number;
    /// the window is off screen, so the window server's part is not in it.
    func testMeasureTheCPUTimeStillAndMoving() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["PROSPER_MAP_MEASURE"] == nil, "PROSPER_MAP_MEASURE is not set")
        for moves in [false, true] {
            let m = map(MapPowerFake())
            m.open([], shown: moves)
            let (_, host) = hosted(m)
            settle(host)
            if moves { assertMoves(host) } else { assertStill(host) }
            RunLoop.current.run(until: Date().addingTimeInterval(2))
            let a = try XCTUnwrap(AgentWindowD1Tests.paneProcessSample()), from = Date()
            while Date().timeIntervalSince(from) < 30 { RunLoop.current.run(until: from.addingTimeInterval(30)) }
            let b = try XCTUnwrap(AgentWindowD1Tests.paneProcessSample())
            print("#2906 \(moves ? "moving" : "still"): \(AgentWindowD1Tests.up(a.cpuMicros, b.cpuMicros)) us CPU in 30 s")
            if moves { assertMoves(host) }
            m.close()
        }
    }
}
