import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3202: the switch in the window: the menu entry, the panel and the field of the status bar. No window is ordered in, no menu is
/// opened; macOS and the helper are made up.
@MainActor
final class ProcessHelperPanelTests: XCTestCase {
    private typealias State = ProcessHelperSwitch.State
    @MainActor private final class Stage {
        let feed = ProcessFeed([fakeProcess(11, name: "launcher"), fakeProcess(12, parent: 11, name: "shell")]), mac = FakeTotals()
        let w: ProcessInspectorWindow, rig: SwitchRig?, window: NSWindow, model: ProcessInspectorModel
        var said: [String] = []

        init(_ rig: SwitchRig?, size: NSSize) throws {
            self.rig = rig
            let feed = feed, mac = mac, w = ProcessInspectorWindow(details: rig.map { ProcessDetailWindows(allFacts: $0.model) } ?? ProcessDetailWindows())
            (mac.load, mac.used) = (0.0421, 9 << 30)
            self.w = w
            w.present = { _ in }
            w.rememberFrame = { $0.setContentSize(size) }
            w.isCovered = { _ in false }
            w.makeModel = {
                feed.model(signals: ProcessSignals(refusal: { _ in nil }, kill: { _, _, _ in "a test" }, start: { _ in nil }), columns: ProcessColumn.usual, totals: mac.book())
            }
            w.extLive = true
            w.show()
            window = try XCTUnwrap(w.window)
            model = try XCTUnwrap(w.model)
            model.announce = { [weak self] in self?.said.append($0) }
        }
        func settle() async {
            for _ in 0..<6 {
                window.contentView?.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        private func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
            guard let view else { return [] }
            return (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
        }
        var buttons: [ProcessPanelButtonView] { views(ProcessPanelButtonView.self, in: window.contentView) }
        /// From left to right.
        var titles: [String] { buttons.sorted { $0.convert(.zero, to: nil).x < $1.convert(.zero, to: nil).x }.compactMap { $0.accessibilityLabel() } }
        func press(_ title: String) {
            let button = buttons.first { $0.accessibilityLabel() == title }
            XCTAssertTrue(button?.accessibilityPerformPress() == true, title)
        }
        func items() throws -> [NSMenuItem] {
            ProcessMenu.menu(try XCTUnwrap(ProcessMenu.all.first { $0.name == "Tools" }).entries(in: model), in: model).items
        }
        func item() throws -> ProcessMenuItem? { try items().last { $0.title.hasPrefix(ProcessHelperSwitch.title) } as? ProcessMenuItem }
    }

    private func stage(_ rig: SwitchRig?, size: NSSize = NSSize(width: 980, height: 420)) async throws -> Stage {
        _ = ThemeStore.shared
        let s = try Stage(rig, size: size)
        addTeardownBlock { @MainActor in s.w.window?.close() }
        await eventually("first") { s.feed.waits.count == 1 && (rig == nil || s.model.frame.helper.state != .absent) }
        await s.settle()
        return s
    }

    func testWithoutTheHelperThereIsNothing() async throws {
        let s = try await stage(nil)
        XCTAssertTrue(try s.item() == nil)
        XCTAssertEqual(try s.items().last?.title, "Open Activity Monitor")
        XCTAssertTrue(ProcessStatusBar.helperText(s.model.frame.helper.state, less: 0) == nil)
        XCTAssertEqual(ProcessStatusBar.helperSteps(.absent), 0)
    }

    func testCancelAsksNobody() async throws {
        let rig = SwitchRig(), s = try await stage(rig), item = try XCTUnwrap(try s.item())
        XCTAssertEqual(item.title, "Show Facts of All Programs\u{2026}")
        XCTAssertEqual(item.state, .off)
        item.press()
        XCTAssertTrue(s.model.choice.panel == .helper && s.model.isAsking)
        await s.settle()
        XCTAssertEqual(s.titles, ["Cancel", "Turn On"])
        XCTAssertTrue(s.window.firstResponder is QuestionKeysView, "the shade has the keys: \(String(describing: s.window.firstResponder))")
        s.press("Cancel")
        XCTAssertTrue(s.model.choice.panel == nil)
        await s.settle()        // the panel is gone before it opens again
        item.press()
        await s.settle()
        let keys = try XCTUnwrap(s.window.firstResponder)
        XCTAssertTrue(keys is QuestionKeysView, "\(keys)")
        keys.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: s.window.windowNumber, context: nil,
                                                           characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53)))
        XCTAssertTrue(s.model.choice.panel == nil, "Escape")
        await rig.rest()
        XCTAssertEqual(rig.far.log, [])
        XCTAssertEqual(rig.far.looks, 0)
    }

    func testOnByThePanelAndOffByTheMenu() async throws {
        let rig = SwitchRig(), s = try await stage(rig)
        rig.far.holdsOn = true
        try s.item()?.press()
        await s.settle()
        s.press("Turn On")
        await rig.reaches(.asking)
        await s.settle()
        XCTAssertTrue(s.model.choice.panel == .helper, "it says that macOS is asking")
        XCTAssertEqual(s.titles, ["Close", "Turn Off"])
        await eventually("asked") { rig.far.log.last == "on" }
        rig.far.person(.done)
        await rig.reaches(.on(nil))
        await eventually("closed by itself") { s.model.choice.panel == nil }
        XCTAssertEqual(s.said.last, State.on(nil).sentence)
        let item = try XCTUnwrap(try s.item())
        XCTAssertEqual(item.title, "Show Facts of All Programs")
        XCTAssertEqual(item.state, .on)
        item.press()
        XCTAssertTrue(s.model.choice.panel == nil, "no question for off")
        XCTAssertFalse(try XCTUnwrap(try s.item()).isEnabled, "while it turns off")
        await rig.reaches(.off(nil))
        XCTAssertEqual(try s.item()?.state, .off)
    }

    func testARefusalStaysInThePanelUntilItIsClosed() async throws {
        let rig = SwitchRig(), s = try await stage(rig)
        rig.far.onAnswer = .declined
        try s.item()?.press()
        await s.settle()
        s.press("Turn On")
        await rig.reaches(.off(.declined))
        await s.settle()
        XCTAssertTrue(s.model.choice.panel == .helper)
        XCTAssertEqual(s.titles, ["Cancel", "Turn On"])
        XCTAssertEqual(rig.model.state.field, "All programs: not turned on")
        s.press("Cancel")
        XCTAssertEqual(rig.model.state, .off(nil))
        XCTAssertTrue(rig.model.state.field == nil)
    }

    func testApprovalInThePanel() async throws {
        let rig = SwitchRig(), s = try await stage(rig)
        rig.far.afterRegister = .needsApproval
        try s.item()?.press()
        await s.settle()
        s.press("Turn On")
        await rig.reaches(.needsApproval(wasOn: false))
        await s.settle()
        XCTAssertEqual(s.titles, ["Close", "Turn Off", "Open Login Items"])
        s.press("Open Login Items")
        XCTAssertEqual(rig.far.log.last, "login items")
    }

    /// The question is macOS' and goes on; the switch is the app's, not the window's.
    func testTheWindowClosesWhileThePersonIsAsked() async throws {
        let rig = SwitchRig(), s = try await stage(rig)
        rig.far.holdsOn = true
        try s.item()?.press()
        await s.settle()
        s.press("Turn On")
        await eventually("asked") { rig.far.log.last == "on" }
        s.w.window?.close()
        rig.far.person(.done)
        await rig.reaches(.on(nil))
        XCTAssertTrue(s.w.details.helper.source.isOn(), "one flag for the windows and the switch")
        s.w.extLive = false
        await rig.reaches(.off(nil))
        XCTAssertFalse(s.w.details.helper.source.isOn())
        XCTAssertEqual(rig.far.log.suffix(3), ["off", "close", "unregister"])
    }

    // MARK: words and look

    private static let all: [State] = [.absent, .off(nil), .turningOn, .needsApproval(wasOn: false), .needsApproval(wasOn: true), .asking, .checking, .on(nil), .turningOff, .old, .gone]
        + ProcessHelperSwitch.Trouble.allCases.map { .off($0) } + ProcessHelperSwitch.Doubt.allCases.map { .on($0) }

    func testTheWords() {
        let quiet: [State] = [.absent, .off(nil), .checking]
        for state in Self.all {
            XCTAssertEqual(state.field == nil, quiet.contains(state), state.name)
            if let field = state.field {
                XCTAssertTrue(field.hasPrefix("All programs"), state.name)
                XCTAssertTrue(state.sentence?.isEmpty == false, "VoiceOver says it in words: \(state.name)")
            }
            XCTAssertFalse(state.canTurnOn && state.canTurnOff && state != .old, state.name)
            XCTAssertEqual(state.isBusy, state == .turningOff, "the menu has an answer to a press: \(state.name)")
        }
        XCTAssertEqual(State.on(nil).field, "All programs")
        XCTAssertEqual(State.needsApproval(wasOn: false).field, "All programs: approve in System Settings")
        XCTAssertEqual(State.on(.silent).field, "All programs: no answer")
        XCTAssertEqual(Set(Self.all.map(\.name)).count, Self.all.count, "each has its own line in the log")
        let words = (ProcessHelperSwitch.about + Self.all.compactMap(\.sentence) + Self.all.map(\.tip)).joined(separator: " ").lowercased()
        for never in ["every program", "secret", "arguments of all"] { XCTAssertFalse(words.contains(never), never) }
        XCTAssertTrue(words.contains("runs as root") && words.contains("arguments only when you press"))
    }

    func testTheFieldGivesWayLast() {
        let long = State.needsApproval(wasOn: false), short = State.on(nil)
        XCTAssertEqual((-1...3).map { ProcessStatusBar.helperText(long, less: $0) }, [long.field, long.field, "All programs", nil, nil])
        XCTAssertEqual((-1...2).map { ProcessStatusBar.helperText(short, less: $0) }, ["All programs", "All programs", nil, nil])
        XCTAssertEqual([long, short, .off(nil)].map(ProcessStatusBar.helperSteps), [2, 1, 0])
    }

    /// The whole view with each word, at the usual and the smallest size: what is asked for fits, and the window keeps its size.
    func testTheBarWithEachWordInARealWindow() async throws {
        let numbers = ProcessStatusNumbers()
        for size in [0.85, 1, 1.45] as [CGFloat] {
            let font = NSFont.monospacedDigitSystemFont(ofSize: 11 * size, weight: .regular)
            func wide(_ text: String) -> CGFloat { NSAttributedString(string: text, attributes: [.font: font]).size().width.rounded(.up) + 14 * size + 1 }
            let shield = try XCTUnwrap(NSImage(systemSymbolName: ProcessHelperSwitch.symbol, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 11 * size, weight: .regular)))
            let least = ProcessStatusBar.going(ProcessStatusField.usual).count
            let others = ProcessStatusBar.fields(numbers, selected: 1_234, less: least).map(\.text) + [ProcessInterval.ten.short]
            XCTAssertLessThan((others + ["All programs"]).map(wide).reduce(shield.size.width.rounded(.up) + 4 * size, +), 560 * size, "the short word fits in the smallest window")
        }
        for still in [false, true] {
            for width in [560, 980] as [CGFloat] {
                let rig = SwitchRig(), s = try await stage(rig, size: NSSize(width: width, height: 360))
                rig.model.turnOn()
                await rig.reaches(.on(nil))
                await s.settle()
                XCTAssertEqual(s.window.contentView?.bounds.width, width)
                let bar = NSHostingView(rootView: ProcessStatusBar(model: s.model).environment(\._accessibilityReduceMotion, still).frame(width: width))
                bar.setFrameSize(bar.fittingSize)
                bar.layoutSubtreeIfNeeded()
                XCTAssertEqual(bar.fittingSize.width, width)
                s.w.window?.close()
            }
        }
    }

    // MARK: #3466, the shield

    func testTheMenuEntryHasTheShieldAndKeepsItsCheckMark() async throws {
        let rig = SwitchRig(), s = try await stage(rig)
        for isOn in [false, true] {
            if isOn {
                rig.model.turnOn()
                await rig.reaches(.on(nil))
            }
            let item = try XCTUnwrap(try s.item()), image = try XCTUnwrap(item.image, "it has a symbol")
            XCTAssertTrue(image.isTemplate, "macOS gives it the colour of the text")
            XCTAssertTrue(image.tiffRepresentation == NSImage(systemSymbolName: "shield", accessibilityDescription: nil)?.tiffRepresentation)
            XCTAssertFalse(image.tiffRepresentation == NSImage(systemSymbolName: "lock", accessibilityDescription: nil)?.tiffRepresentation, "control: another one is seen")
            XCTAssertEqual(item.state, isOn ? .on : .off)
            XCTAssertEqual(try s.items().filter { $0.image != nil }.count, 1, "the others have none, as before")
        }
    }

    /// One pixel per point, as on CI, drawn into memory: the first `size` points of a view.
    private func pixels(_ view: some View, width: CGFloat, of size: NSSize) throws -> Data {
        let host = NSHostingView(rootView: view.environment(\.colorScheme, .dark).environment(\._accessibilityReduceMotion, true).frame(width: width))
        host.appearance = NSAppearance(named: .darkAqua)
        host.setFrameSize(NSSize(width: width, height: host.fittingSize.height))
        host.layoutSubtreeIfNeeded()
        let part = NSRect(x: 0, y: host.isFlipped ? 0 : host.bounds.maxY - size.height, width: size.width, height: size.height)
        let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8, samplesPerPixel: 4,
                                                     hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        picture.size = size
        host.cacheDisplay(in: part, to: picture)
        return try XCTUnwrap(picture.tiffRepresentation)
    }

    /// What the field has to look like, written out: the symbol and the words in one colour and size, then the line.
    private func field(_ symbol: String, _ words: String) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: sz(4)) {
                Image(systemName: symbol)
                Text(words).monospacedDigit().fixedSize()
            }
            .font(Neon.font(11)).foregroundStyle(Neon.textPrimary).padding(.horizontal, sz(7))
            Rectangle().fill(Neon.stroke).frame(width: 1, height: sz(12))
            Spacer(minLength: 0)
        }
        .frame(height: sz(20)).background(Neon.card).overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
    }

    /// Without the other fields it stands first, so its pixels can be compared.
    func testTheFieldHasTheSameShieldInTheColourOfItsWords() async throws {
        let rig = SwitchRig(), s = try await stage(rig)
        s.model.frame.change { $0.fields = [] }
        func same(_ symbol: String, _ words: String, width: CGFloat, line: UInt = #line) throws -> Bool {
            let size = NSSize(width: 70, height: sz(20).rounded(.down))
            return try pixels(ProcessStatusBar(model: s.model), width: width, of: size) == pixels(field(symbol, words), width: width, of: size)
        }
        rig.model.turnOn()
        await rig.reaches(.on(nil))
        XCTAssertTrue(try same("shield", "All programs", width: 980))
        XCTAssertFalse(try same("lock", "All programs", width: 980), "control: another symbol is seen")
        rig.far.isSilent = true
        rig.model.look()
        await rig.reaches(.on(.silent))
        XCTAssertTrue(try same("shield", "All programs: no answer", width: 980), "something is wrong: the words say it, the symbol is the same")
        let short = NSHostingView(rootView: field("shield", "All programs").fixedSize()).fittingSize.width
        let rest = NSAttributedString(string: s.model.refresh.text, attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: sz(11), weight: .regular)]).size().width + sz(14)
        XCTAssertTrue(try same("shield", "All programs", width: (short + rest + 8).rounded(.up)), "in a narrow window the words give way, the symbol stays")
    }

    func testThePanelHasTheShieldBeforeItsTitle() async throws {
        let rig = SwitchRig(), s = try await stage(rig), size = NSSize(width: 464, height: 46)
        func panel(_ symbol: String?) -> some View {
            ProcessPanel(symbol: symbol, title: ProcessHelperCard.title, size: CGSize(width: sz(440), height: 0), close: {}, first: { nil }) { Color.clear.frame(height: 200) }
        }
        let card = try pixels(ProcessHelperCard(helper: rig.model, choice: s.model.choice), width: 464, of: size)
        XCTAssertTrue(try card == pixels(panel("shield"), width: 464, of: size))
        XCTAssertFalse(try card == pixels(panel(nil), width: 464, of: size), "control: without one it looks different")
    }

    func testThePanelFitsTheSmallestWindow() async throws {
        let rig = SwitchRig(), s = try await stage(rig, size: NSSize(width: 560, height: 360)), room = try XCTUnwrap(s.window.contentView)
        func look(_ titles: [String]) async {
            await s.settle()
            XCTAssertEqual(room.bounds.size, NSSize(width: 560, height: 360))
            XCTAssertEqual(s.titles, titles)
            for button in s.buttons { XCTAssertTrue(room.bounds.contains(button.convert(button.bounds, to: room)), button.accessibilityLabel() ?? "") }
        }
        s.model.choice.openHelper()
        await look(["Cancel", "Turn On"])
        rig.far.afterRegister = .needsApproval
        s.press("Turn On")
        await rig.reaches(.needsApproval(wasOn: false))
        await look(["Close", "Turn Off", "Open Login Items"])
        s.w.window?.close()
        // The longest words: it was on, and macOS does not let the helper run any more.
        let on = await SwitchRig.on(), other = try await stage(on, size: NSSize(width: 560, height: 360))
        on.far.status = .needsApproval
        on.model.look()
        await on.reaches(.needsApproval(wasOn: true))
        other.model.choice.openHelper()
        await other.settle()
        XCTAssertEqual(other.titles, ["Close", "Open Login Items"])
        let all = try XCTUnwrap(other.window.contentView)
        for button in other.buttons { XCTAssertTrue(all.bounds.contains(button.convert(button.bounds, to: all)), button.accessibilityLabel() ?? "") }
    }

    /// Pictures for a person, only with PROSPER_RENDER_DIR.
    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map({ URL(fileURLWithPath: $0) }) else { throw XCTSkip("no folder") }
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        for isDark in [true, false] {
            NSApplication.shared.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            func take(_ s: Stage, _ name: String) async throws {
                s.window.contentView?.appearance = NSApp?.appearance
                await s.settle()
                try ProcessToolbarTests.picture(try XCTUnwrap(s.window.contentView), to: dir.appendingPathComponent("\(isDark ? "dark" : "light")-\(name).png"))
            }
            for (name, width) in [("on", 980), ("on-small", 560)] as [(String, CGFloat)] {
                let rig = SwitchRig(), s = try await stage(rig, size: NSSize(width: width, height: 420))
                s.model.choice.openHelper()
                try await take(s, "panel-\(name)")
                s.model.choice.close()
                rig.model.turnOn()
                await rig.reaches(.on(nil))
                try await take(s, "bar-\(name)")
                rig.far.isSilent = true
                rig.model.look()
                await rig.reaches(.on(.silent))
                try await take(s, "bar-silent-\(name)")
                rig.far.status = .needsApproval
                rig.model.look()
                await rig.reaches(.needsApproval(wasOn: true))
                try await take(s, "bar-approve-\(name)")
                s.model.choice.openHelper()
                try await take(s, "panel-approve-\(name)")
                s.w.window?.close()
            }
        }
    }
}
