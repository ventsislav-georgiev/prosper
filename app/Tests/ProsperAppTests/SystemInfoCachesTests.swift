import AppKit
import ProcessHelperCore
@testable import ProcessHelperAppSide
@testable import ProsperApp
import StatsCore
import SwiftUI
import XCTest

/// #3677: the button of the page Memory. The helper, its answers, the readings and the windows are made up: nothing is cleared, no
/// dialog appears, no window is shown.
@MainActor
final class SystemInfoCachesTests: XCTestCase {
    private final class Detail: @unchecked Sendable {
        private let lock = NSLock()
        private var _memory = Detail.memory(used: 9 << 30, cached: 3 << 30), _held = false
        /// A reading does not come back.
        var held: Bool { get { lock.withLock { _held } } set { lock.withLock { _held = newValue } } }
        func read() -> MemorySample {
            while held { usleep(1_000) }
            return memory
        }
        var memory: MemorySample { get { lock.withLock { _memory } } set { lock.withLock { _memory = newValue } } }
        static func memory(used: UInt64, cached: UInt64) -> MemorySample {
            MemorySample(total: 16 << 30, used: used, app: used / 9 * 5, wired: used / 9 * 2, compressed: used / 9 * 2, free: 16 << 30 - used, pressure: 0.5,
                         swapUsed: 0, cached: cached, swapTotal: 2 << 30, pressureLevel: 1)
        }
    }

    @MainActor private final class Rig {
        let mac = FakeMac(), detail = Detail(), history: MacHistory, system = SystemInfoWindow(), helper: ProcessHelperSwitch?
        var covered = false, said: [String] = [], starts = 0, givenUp = 0, page = "Memory"
        private var waiting: [CheckedContinuation<HelperActOutcome, Never>] = []
        var model: SystemInfoModel? { system.model }
        var window: SystemInfoNSWindow? { system.window }
        var caches: SystemCaches? { model?.caches }

        init(_ helper: ProcessHelperSwitch?) {
            self.helper = helper
            history = mac.history()
            system.present = { _ in }
            system.rememberFrame = { _ in }
            system.isOnTop = { false }
            system.isCovered = { [unowned self] _ in covered }
            system.makeModel = { [unowned self] in
                let detail = detail, model = SystemInfoModel(history: history, machine: FakeMac.machine, read: { need in
                    need == .memory ? SystemDetail(memory: detail.read()) : SystemDetail(load: [1, 1, 1])
                }, page: page)
                model.announce = { [weak self] in self?.said.append($0) }
                return model
            }
            system.caches = { [unowned self] in
                SystemCaches(helper, make: { [weak self] in
                    SystemCaches.Press(start: { await self?.start() ?? .notKnown }, giveUp: { self?.givenUp += 1 })
                })
            }
            system.extLive = true
        }
        private func start() async -> HelperActOutcome {
            starts += 1
            return await withCheckedContinuation { waiting.append($0) }
        }
        func answer(_ outcome: HelperActOutcome) async {
            await eventually("asked") { !waiting.isEmpty }
            guard let one = waiting.popLast() else { return }
            one.resume(returning: outcome)
            await eventually("heard") { caches?.isRunning != true }
            await settle()
        }
        /// Nobody may wait for ever.
        func end() {
            waiting.forEach { $0.resume(returning: .notKnown) }
            waiting = []
            detail.held = false
            system.extLive = false
        }
        func settle() async {
            for _ in 0..<6 {
                window?.contentView?.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        func tick() async {
            mac.tick()
            let taken = history.samples().taken
            await eventually("told") { model == nil || model?.isCovered == true || model?.reading.taken == taken }
            await settle()
        }
        func cover(_ isCovered: Bool) {
            covered = isCovered
            if let window { NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window) }
        }
        func views<V: NSView>(_ type: V.Type, in view: NSView? = nil) -> [V] {
            guard let view = view ?? window?.contentView else { return [] }
            return (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
        }
        var button: SystemCachesButton? { views(SystemCachesButton.self).first }
    }

    /// The window on its page Memory, read once, with the helper on.
    private func rig(line: UInt = #line) async -> Rig {
        let on = await SwitchRig.on(), r = Rig(on.model)
        addTeardownBlock { @MainActor in r.end() }
        r.system.open()
        await r.tick()
        await eventually("read", line: line) { r.model?.reading.detail.memory != nil }
        await r.settle()
        return r
    }
    private func key(_ code: UInt16, _ text: String) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                       characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }

    // MARK: the press

    func testAPressAndWhatItBrought() async throws {
        let r = await rig(), button = try XCTUnwrap(r.button)
        XCTAssertEqual([button.title, button.accessibilityLabel(), button.accessibilityHelp(), button.toolTip],
                       ["Clear Caches\u{2026}", "Clear Caches\u{2026}", SystemCaches.hint, SystemCaches.hint])
        XCTAssertTrue(SystemCaches.hint.contains("macOS does this by itself") && SystemCaches.hint.contains("rarely of use"))
        XCTAssertTrue(button.isEnabled)
        XCTAssertEqual(r.starts, 0, "nothing by itself")
        button.performClick(nil)
        await r.settle()
        XCTAssertEqual([button.title, button.accessibilityLabel()], ["Clearing\u{2026}", "Clearing\u{2026}"])
        XCTAssertFalse(button.isEnabled)
        XCTAssertFalse(button.accessibilityPerformPress())
        r.caches?.press()
        await r.settle()
        XCTAssertEqual(r.starts, 1, "pressed again while it runs")

        r.detail.memory = Detail.memory(used: 5 << 30, cached: 1 << 30)
        await r.answer(.alone(.done))
        XCTAssertTrue(r.button === button && button.isEnabled && button.title == SystemCaches.title)
        await r.tick()
        await eventually("read") { r.caches?.said != nil }
        XCTAssertEqual(r.caches?.said, "Cleared. \(SystemText.text(Double(4 << 30), .bytes)) less memory is used, and \(SystemText.text(Double(2 << 30), .bytes)) less is kept for cached files.")
        XCTAssertEqual(r.said, [r.caches?.said], "VoiceOver")
        r.detail.memory = Detail.memory(used: 1 << 30, cached: 0)
        await r.tick()
        XCTAssertEqual(r.said.count, 1, "the first reading counts, and no other")
        XCTAssertEqual(button.accessibilityPerformPress(), true)
        await r.settle()
        XCTAssertEqual(r.starts, 2)
        XCTAssertTrue(r.caches?.said == nil, "the old words go")
    }

    func testTheWordsOfTheNumbers() {
        let before = Detail.memory(used: 9 << 30, cached: 3 << 30)
        func said(_ used: UInt64, _ cached: UInt64) -> String { SystemCaches.words(before, Detail.memory(used: used, cached: cached)) }
        XCTAssertEqual(said(9 << 30, 1 << 30), "Cleared. \(SystemText.text(Double(2 << 30), .bytes)) less is kept for cached files.")
        XCTAssertEqual(said(10 << 30, 4 << 30), "Cleared, and the numbers are as before.", "more than before is no number below zero")
        XCTAssertEqual(said(8 << 30, 3 << 30), "Cleared. \(SystemText.text(Double(1 << 30), .bytes)) less memory is used.")
        XCTAssertEqual([SystemCaches.words(nil, before), SystemCaches.words(before, nil)], [SystemCaches.plain, SystemCaches.plain])
    }

    func testWhyNot() async {
        let r = await rig()
        for (outcome, want) in [
            (.alone(.failed), "macOS' own tool could not do it, or not in time. Try again later."),
            (.alone(.tooEarly), "This was done a moment ago, so nothing was done now. Try again in half a minute."),
            (.nothing(.helper(.tooEarly)), "This was done a moment ago, so nothing was done now. Try again in half a minute."),
            (.alone(.notConnected), "The request ended before it was used, so nothing was done. Ask again."),
            (.nothing(.tooOld), HelperActOutcome.nothing(.tooOld).sentence), (.nothing(.helper(.declined)), nil), (.nothing(.givenUp), nil),
            (.notKnown, SystemCaches.unknown), (.busy, HelperActOutcome.busy.sentence),
        ] as [(HelperActOutcome, String?)] {
            r.caches?.press()
            await r.answer(outcome)
            XCTAssertEqual(r.caches?.said, want, "\(outcome)")
            await r.tick()
            XCTAssertEqual(r.caches?.said, want, "\(outcome): no number comes after it")
            XCTAssertEqual(r.caches?.isRunning, false)
        }
        XCTAssertEqual(r.givenUp, 1, "busy: the request does not stay")
    }

    // MARK: who looks

    /// What came in between is not told as what the button brought.
    func testThePageIsLeftBeforeTheReading() async {
        let r = await rig()
        r.caches?.press()
        r.detail.held = true
        await r.answer(.alone(.done))
        XCTAssertTrue(r.caches?.said == nil, "not before the page was read anew")
        r.model?.turn(to: "CPU")
        XCTAssertEqual(r.caches?.said, SystemCaches.plain)
        r.detail.held = false
        r.model?.turn(to: "Memory")
        XCTAssertTrue(r.caches?.said == nil, "said once")
        await r.tick()
        XCTAssertTrue(r.caches?.said == nil)

        r.caches?.press()
        r.model?.turn(to: "CPU")
        await r.answer(.alone(.done))
        XCTAssertEqual(r.caches?.said, SystemCaches.plain, "it ended while another page was open")

        r.model?.turn(to: "Memory")
        r.caches?.press()
        r.detail.held = true
        await r.answer(.alone(.done))
        r.cover(true)
        XCTAssertEqual(r.caches?.said, SystemCaches.plain)
        XCTAssertEqual(r.starts, 3)
    }

    /// Paused the page is read once for it, and stays paused.
    func testWhilePaused() async {
        let r = await rig()
        r.model?.togglePause()
        r.caches?.press()
        r.detail.memory = Detail.memory(used: 8 << 30, cached: 3 << 30)
        await r.answer(.alone(.done))
        for _ in 0..<3 where r.caches?.said == nil {
            r.mac.tick(after: 0.5)
            await r.settle()
        }
        await eventually("read") { r.caches?.said != nil }
        XCTAssertEqual(r.caches?.said, "Cleared. \(SystemText.text(Double(1 << 30), .bytes)) less memory is used.")
        XCTAssertEqual(r.model?.refresh.isPaused, true)
        XCTAssertEqual(r.mac.starts, r.mac.stops, "nothing is read any more")
    }

    func testTheWindowClosesMeanwhile() async throws {
        let r = await rig(), caches = try XCTUnwrap(r.caches)
        caches.press()
        await r.settle()
        r.window?.close()
        XCTAssertEqual(r.givenUp, 1, "what is asked is withdrawn")
        await r.answer(.nothing(.givenUp))
        await eventually("over") { !caches.isRunning }
        XCTAssertEqual(r.said, [])
        caches.press()
        XCTAssertEqual(r.starts, 1, "no press after the end")
        XCTAssertEqual(r.mac.starts, r.mac.stops)
    }

    // MARK: the helper

    func testWithoutTheHelperItIsGreyAndSaysHow() async throws {
        let on = await SwitchRig.on(), r = Rig(on.model)
        addTeardownBlock { @MainActor in r.end() }
        r.system.open()
        await r.tick()
        let button = try XCTUnwrap(r.button)
        XCTAssertTrue(button.isEnabled, "control")
        on.model.turnOff()
        await on.reaches(.off(nil))
        await r.settle()
        XCTAssertFalse(button.isEnabled || button.acceptsFirstResponder)
        XCTAssertEqual(button.title, SystemCaches.title, "it stays there")
        let way = "This needs Prosper's helper: turn on Show Facts of All Programs in the menu Tools of Process Inspector."
        XCTAssertEqual([button.toolTip, button.accessibilityHelp()], [way, way])
        r.caches?.press()
        await r.settle()
        XCTAssertEqual(r.starts, 0)
        XCTAssertEqual(SystemCaches().way, "This needs Prosper's helper, which is not there.")
        for state in [.old, .gone, .asking, .turningOn, .turningOff, .needsApproval(wasOn: true), .off(.declined), .on(.silent), .on(.otherUser)] as [ProcessHelperSwitch.State] {
            let way = try XCTUnwrap(SystemCaches.way(state), state.name)
            XCTAssertTrue(way.hasPrefix(try XCTUnwrap(state.sentence)) && way.contains(ProcessHelperSwitch.title), way)
        }
        XCTAssertTrue(SystemCaches.way(.on(nil)) == nil)
        XCTAssertEqual(SystemCaches.way(.checking), "Prosper is asking its helper. One moment.")
    }

    /// After a launch the switch waits for a window to ask the helper. This one can be the only one.
    func testItAsksTheHelperWhenNobodyHas() async {
        let far = MadeUpHelper()
        (far.status, far.isOn) = (.enabled, true)
        let helper = SwitchRig(far, kept: .init(version: "7", mayBeOn: true))
        await helper.live()
        await helper.rest()
        XCTAssertEqual(helper.model.state, .checking, "control: nobody asked")
        let r = Rig(helper.model)
        addTeardownBlock { @MainActor in r.end() }
        r.system.open()
        await helper.reaches(.on(nil))
        XCTAssertFalse(far.log.contains("on") || far.log.contains("register"), "nobody is asked for a password: \(far.log)")
    }

    // MARK: who starts it

    /// One file makes the run and presses it, by its button: no command, no extension, no agent, no notification, no remote session.
    func testOnlyThePersonsPressStartsIt() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources").standardized
        var makes: Set<String> = [], presses: Set<String> = [], seen = 0
        for file in try FileManager.default.subpathsOfDirectory(atPath: dir.path) where file.hasSuffix(".swift") || file.hasSuffix(".lua") || file.hasSuffix(".js") {
            guard !file.hasPrefix("ProcessHelper") else { continue }
            seen += 1
            let text = try String(contentsOf: dir.appendingPathComponent(file), encoding: .utf8)
            if text.contains(/HelperActRun\([^)]*\.purge|usr\/sbin\/purge/) { makes.insert(file) }
            if text.contains(/[cC]aches\??\.press\(/) { presses.insert(file) }
        }
        XCTAssertGreaterThan(seen, 500)
        XCTAssertEqual(makes, ["ProsperApp/ProcessWindow/SystemCaches.swift"])
        XCTAssertEqual(presses, ["ProsperApp/ProcessWindow/SystemCaches.swift"])
        let own = try String(contentsOf: dir.appendingPathComponent("ProsperApp/ProcessWindow/SystemCaches.swift"), encoding: .utf8)
        XCTAssertEqual(own.components(separatedBy: "caches?.press()").count, 2, "the button alone")
        XCTAssertFalse(own.contains("Timer") || own.contains("asyncAfter") || own.contains("sleep"))
    }

    func testTheKeysFindIt() async throws {
        let r = await rig(), window = try XCTUnwrap(r.window), button = try XCTUnwrap(r.button)
        for _ in 0..<30 where window.firstResponder !== button { window.sendEvent(try key(48, "\t")) }
        XCTAssertTrue(window.firstResponder === button, "by Tab")
        button.keyDown(with: try key(49, " "))
        await r.settle()
        XCTAssertEqual(r.starts, 1)
    }

    // MARK: how it looks

    private static let longest = "Another question is open, or three were declined in a row. Nothing was done. Try again in a minute."

    /// The smallest window with the longest words, in each size of the text: nothing is cut, and the graphs keep their height.
    func testItFitsTheSmallestWindow() async throws {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for (size, still) in [(Preferences.uiScaleRange.lowerBound, true), (1, false), (Preferences.uiScaleRange.upperBound, true)] {
            ThemeRuntime.scale = CGFloat(size)
            let on = await SwitchRig.on(), mac = FakeMac(), least = SystemInfoWindow.contentMinSize(scale: CGFloat(size))
            (mac.hasPower, mac.hasBattery, mac.hasHeat) = (true, true, true)
            let model = SystemInfoModel(history: mac.history(), machine: FakeMac.machine, read: { _ in SystemDetail(memory: FakeMac.memory()) }, page: "Memory")
            model.announce = { _ in }
            model.caches = SystemCaches(on.model, make: { .init(start: { .busy }, giveUp: {}) })
            let host = NSHostingView(rootView: SystemInfoView(model: model).environment(\._accessibilityReduceMotion, still))
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: least), styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { model.stop(); window.contentView = nil }
            model.start()
            for _ in 0..<4 { mac.tick() }
            await eventually("read") { model.reading.detail.memory != nil }
            func settle() async throws { for _ in 0..<6 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) } }
            func all<V: NSView>(_ type: V.Type, _ view: NSView) -> [V] { (view as? V).map { [$0] } ?? view.subviews.flatMap { all(type, $0) } }
            func heights() -> [CGFloat] { all(ProcessGraphView.self, host).filter { $0.style == .large }.map(\.frame.height) }
            try await settle()
            let before = heights()
            XCTAssertEqual(before.count, 2)
            model.caches.press()
            await eventually("said") { model.caches.said == Self.longest }
            try await settle()
            XCTAssertEqual(heights(), before, "no graph jumps")
            for height in before { XCTAssertGreaterThanOrEqual(height, sz(60), "\(size)") }
            let button = try XCTUnwrap(all(SystemCachesButton.self, host).first), frame = button.convert(button.bounds, to: host)
            XCTAssertTrue(host.bounds.contains(frame), "\(frame) at \(size)")
            XCTAssertLessThanOrEqual(frame.height, SystemCachesRow.height)
            XCTAssertGreaterThanOrEqual(frame.width, button.attributedTitle.size().width + 2)
            // At the right of it, in two lines.
            let room = host.bounds.maxX - sz(7) - frame.maxX - sz(10)
            let words = (Self.longest as NSString).boundingRect(with: NSSize(width: room - 2, height: 1_000), options: .usesLineFragmentOrigin,
                                                                attributes: [.font: NSFont.systemFont(ofSize: sz(11))])
            XCTAssertLessThanOrEqual(words.height, SystemCachesRow.height + 1, "\(words) at \(size)")
        }
    }

    /// Pictures for a person, only with PROSPER_RENDER_DIR.
    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map({ URL(fileURLWithPath: $0) }) else { throw XCTSkip("no folder") }
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        let themes = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/ProsperApp/Resources/extensions").standardized
        let store = ThemeStore(defaults: scratchDefaults("3677"), cacheDir: tempDir("3677-themes"))
        store.setAvailable([("dark", "theme-default", ThemeAppearance.dark), ("light", "theme-daylight", .light)].map {
            ThemeDescriptor(id: $0.0, title: $0.0, appearance: $0.2, extensionID: "test", jsonPath: themes.appendingPathComponent("\($0.1)/theme.json"))
        })
        let on = await SwitchRig.on()
        for theme in ["dark", "light"] {
            store.select(id: theme)
            NSApplication.shared.appearance = NSAppearance(named: theme == "dark" ? .darkAqua : .aqua)
            for (name, isSmall) in [("usual", false), ("busy", true), ("grey", true), ("running", true)] {
                let mac = FakeMac(), scale = ThemeRuntime.scale
                let model = SystemInfoModel(history: mac.history(), machine: FakeMac.machine, read: { _ in SystemDetail(memory: FakeMac.memory()) }, page: "Memory")
                model.announce = { _ in }
                model.caches = SystemCaches(name == "grey" ? nil : on.model, make: {
                    .init(start: {
                        if name == "running" { try? await Task.sleep(for: .seconds(2)) }
                        return name == "usual" ? .alone(.done) : .busy
                    }, giveUp: {})
                })
                let size = isSmall ? SystemInfoWindow.contentMinSize(scale: scale) : NSSize(width: 900 * scale, height: 590 * scale)
                let host = NSHostingView(rootView: SystemInfoView(model: model))
                host.frame = NSRect(origin: .zero, size: size)
                host.appearance = NSApp?.appearance
                model.start()
                for n in 0..<200 {
                    mac.used = UInt64((8 + sin(Double(n) / 20)) * Double(1 << 30))
                    mac.tick()
                }
                await eventually("read") { model.reading.detail.memory != nil }
                model.caches.press()
                for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
                if name == "usual" { mac.tick(); await eventually("said") { model.caches.said != nil } }
                for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
                let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2,
                                                             bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                picture.size = size
                host.cacheDisplay(in: host.bounds, to: picture)
                try picture.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("look-caches-\(theme)-\(name).png"))
                model.stop()
            }
        }
    }
}
