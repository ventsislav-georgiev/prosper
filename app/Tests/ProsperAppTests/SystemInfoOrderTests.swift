import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3147: the sections moved up and down: the kept names, the keys, the menu, VoiceOver and a drag. No window is shown, no
/// menu opened, and the real settings are never written.
@MainActor
final class SystemInfoOrderTests: XCTestCase {
    private let usual = ["CPU", "Memory", "Disk", "Network"]

    func testTheKeptNames() {
        func names(_ kept: [String]) -> [String] { SystemOrder.names(kept, usual: usual) }
        XCTAssertEqual(names([]), usual)
        XCTAssertEqual(names(["Network", "Disk", "Memory", "CPU"]), ["Network", "Disk", "Memory", "CPU"])
        XCTAssertEqual(names(["Disk", "from-the-future", "", "CPU", "Memory", "Network"]), ["Disk", "CPU", "Memory", "Network"])
        XCTAssertEqual(names(["Disk", "CPU", "Disk", "Memory", "CPU", "Network"]), ["Disk", "CPU", "Memory", "Network"], "twice")
        XCTAssertEqual(names(["Network", "Memory", "CPU"]), ["Network", "Memory", "Disk", "CPU"], "a new one behind the one it follows")
        XCTAssertEqual(names(["Network", "Memory"]), ["CPU", "Network", "Memory", "Disk"], "the first one at the top")
        XCTAssertEqual(names(["nothing"]), usual)
    }

    func testAPlaceAmongThoseThatAreShown() {
        func moved(_ name: String, _ place: Int, shown: [String]? = nil) -> [String]? { SystemOrder.moved(name, to: place, shown: shown ?? usual, all: usual) }
        XCTAssertEqual(moved("Disk", 0), ["Disk", "CPU", "Memory", "Network"])
        XCTAssertEqual(moved("CPU", 2), ["Memory", "Disk", "CPU", "Network"])
        XCTAssertEqual(moved("CPU", 3), ["Memory", "Disk", "Network", "CPU"])
        for (name, place) in [("CPU", -1), ("Network", 4), ("Disk", 2), ("none", 0)] { XCTAssertTrue(moved(name, place) == nil, name) }
        let less = ["CPU", "Memory", "Network"]
        XCTAssertEqual(moved("Memory", 2, shown: less), ["CPU", "Disk", "Network", "Memory"], "past the one this Mac does not have")
        XCTAssertEqual(moved("Network", 1, shown: less), ["CPU", "Network", "Memory", "Disk"])
    }

    func testTheLineStandsWhereItWouldCome() {
        func line(_ from: Int, _ place: Int) -> CGFloat { SystemMoving.line(from: from, to: place, height: 50, gap: 4) }
        XCTAssertEqual([line(2, 0), line(2, 1), line(2, 3), line(0, 1)], [-110, -56, 106, 106], "in the middle of the gap")
    }

    func testADamagedValueIsTheUsualOrder() {
        let key = "processInspectorSystemOrder", before = Preferences.defaults.object(forKey: key)
        defer { Preferences.defaults.set(before, forKey: key) }
        let all = SystemSection.all.map(\.name)
        for damaged in [nil, 5, "Disk", ["Disk", 5], Data([1])] as [Any?] {
            Preferences.defaults.set(damaged, forKey: key)
            XCTAssertEqual(SystemInfoWindow().makeModel().sections.map(\.name), all)
        }
        let model = SystemInfoWindow().makeModel()       // never started: it reads nothing
        model.announce = { _ in }
        XCTAssertTrue(model.move("Disk", to: 0))
        XCTAssertEqual(Preferences.processInspectorSystemOrder, ["Disk"] + all.filter { $0 != "Disk" })
        XCTAssertEqual(SystemInfoWindow().makeModel().sections.first?.name, "Disk")
        model.takeUsualOrder()
        XCTAssertEqual(Preferences.processInspectorSystemOrder, [])
    }

    // MARK: in the window

    @MainActor private final class Rig {
        let mac = FakeMac(), model: SystemInfoModel, window: SystemInfoNSWindow, host: NSView
        var kept: [[String]] = [], said: [String] = []

        init(page: String = "", still: Bool = true) {
            var keep: ([String]) -> Void = { _ in }
            model = SystemInfoModel(history: mac.history(), machine: FakeMac.machine, read: { _ in SystemDetail() }, page: page, keepOrder: { keep($0) })
            window = SystemInfoNSWindow(contentRect: NSRect(origin: .zero, size: SystemInfoWindow.contentMinSize(scale: ThemeRuntime.scale)), styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            host = NSHostingView(rootView: SystemInfoView(model: model).environment(\._accessibilityReduceMotion, still))
            (window.contentView, window.model) = (host, model)
            keep = { [weak self] in self?.kept.append($0) }
            model.announce = { [weak self] in self?.said.append($0) }
        }
        func start() async {
            model.start()
            mac.tick()
            await eventually("told") { model.reading.taken == 1 }
            await settle()
        }
        func settle() async { for _ in 0..<6 { host.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(5)) } }
        func end() { model.stop(); window.contentView = nil }
        var names: [String] { model.shown.map(\.name) }
        /// From top to bottom, as they stand on screen.
        var views: [any SystemMovable] {
            func all(_ view: NSView) -> [any SystemMovable] { (view as? any SystemMovable).map { [$0] } ?? view.subviews.flatMap(all) }
            return all(host).filter { $0.name != "Back" }.sorted { middle($0).y > middle($1).y }
        }
        func view(_ name: String) -> (any SystemMovable)? { views.first { $0.name == name } }
        func middle(_ view: NSView) -> NSPoint {
            let frame = view.convert(view.bounds, to: nil)
            return NSPoint(x: frame.midX, y: frame.midY)
        }
        func mouse(_ type: NSEvent.EventType, _ point: NSPoint, _ view: NSView?) {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return }
            switch type {
            case .leftMouseDown: view?.mouseDown(with: event)
            case .leftMouseDragged: view?.mouseDragged(with: event)
            default: view?.mouseUp(with: event)
            }
        }
        func key(_ code: UInt16, _ text: String = "", _ flags: NSEvent.ModifierFlags = []) -> NSEvent? {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: text,
                             charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)
        }
        func press(_ code: UInt16, _ text: String = "") { key(code, text).map(window.sendEvent) }
        func move(_ code: UInt16) -> Bool { key(code, "", [.command, .option, .function, .numericPad]).map(window.performKeyEquivalent) ?? false }
    }

    func testTheKeysMoveTheChosenOneAndTheDigitsFollow() async {
        let r = Rig()
        await r.start()
        XCTAssertFalse(r.move(125), "nothing is chosen in the summary")
        r.press(125)
        XCTAssertTrue(r.move(126))
        XCTAssertEqual(r.names, ["CPU", "Memory", "Disk", "Network", "GPU"], "the first one up")
        XCTAssertEqual(r.kept.count, 0)
        XCTAssertTrue(r.move(125))
        await r.settle()
        XCTAssertEqual(r.names, ["Memory", "CPU", "Disk", "Network", "GPU"])
        XCTAssertEqual(r.views.map(\.name), r.names, "on screen")
        XCTAssertEqual((r.window.firstResponder as? any SystemStop)?.name, "CPU", "the keys stay on it")
        XCTAssertEqual(r.said, ["CPU, 2 of 5"])
        r.press(18, "1")
        XCTAssertEqual(r.model.page, "Memory")
        r.press(19, "2")
        XCTAssertEqual(r.model.page, "CPU")
        await r.settle()
        for _ in 0..<5 { XCTAssertTrue(r.move(125)); await r.settle() }
        XCTAssertEqual(r.names.last, "CPU", "the last one down")
        XCTAssertEqual(r.kept.count, 4)
        XCTAssertEqual(r.views.map(\.name), r.names, "in the left column")
        XCTAssertEqual(r.model.page, "CPU")
        r.press(23, "5")
        XCTAssertEqual(r.model.page, "CPU")
        r.end()
        XCTAssertFalse(r.model.move("CPU", to: 0), "closed")
        XCTAssertEqual(r.kept.count, 4)
    }

    func testThePageIsMovedWhereNoSectionHasTheKeys() async {
        let r = Rig(page: "Disk")
        await r.start()
        XCTAssertTrue(r.move(126))
        XCTAssertEqual(r.names, ["CPU", "Disk", "Memory", "Network", "GPU"])
        r.end()
    }

    func testTheMenuAndVoiceOver() async throws {
        let r = Rig()
        await r.start()
        func lines(_ name: String) -> [SystemMoveMenu.Line] { SystemMoveMenu.lines(name, r.model) }
        XCTAssertEqual(lines("CPU").map(\.title), ["Move Up", "Move Down", "Usual Order"])
        XCTAssertEqual(lines("CPU").map(\.isEnabled), [false, true, false])
        XCTAssertEqual(lines("GPU").map(\.isEnabled), [true, false, false])
        lines("CPU").dropFirst().first?.run()
        XCTAssertEqual(r.names.prefix(2), ["Memory", "CPU"])
        XCTAssertEqual(lines("CPU").map(\.isEnabled), [true, true, true])
        lines("CPU").last?.run()
        XCTAssertEqual(r.names.prefix(2), ["CPU", "Memory"])
        XCTAssertEqual(r.kept.last, [])
        await r.settle()
        let actions = try XCTUnwrap(r.view("Disk")?.accessibilityCustomActions())
        XCTAssertEqual(actions.map(\.name), ["Move Up", "Move Down"])
        XCTAssertEqual(actions.first?.handler?(), true)
        XCTAssertEqual(r.said.last, "Disk, 2 of 5")
        XCTAssertEqual(actions.first?.handler?(), true)
        XCTAssertEqual(actions.first?.handler?(), false, "it is the first")
        r.model.turn(to: "Disk")
        await r.settle()
        XCTAssertEqual(r.view("Memory")?.accessibilityCustomActions()?.count, 2)
        XCTAssertTrue(r.view("Memory")?.toolTip?.contains("drag it") == true)
        r.end()
    }

    func testADragMovesAndAClickOpens() async throws {
        for (page, still) in [("", true), ("Network", false)] {
            let r = Rig(page: page, still: still)
            await r.start()
            let before = r.model.page, disk = try XCTUnwrap(r.view("Disk")), start = r.middle(disk), cpu = r.middle(try XCTUnwrap(r.view("CPU")))
            r.mouse(.leftMouseDown, start, disk)
            r.mouse(.leftMouseDragged, NSPoint(x: start.x + 1, y: start.y + 2), disk)
            XCTAssertTrue(r.model.drag.now == nil, "a hand that trembles")
            r.mouse(.leftMouseDragged, NSPoint(x: start.x, y: cpu.y + 3), disk)
            XCTAssertEqual(r.model.drag.now?.place, 0)
            XCTAssertEqual(r.model.drag.now?.down ?? 0, start.y - cpu.y - 3, accuracy: 0.01)
            await r.settle()
            XCTAssertEqual(r.middle(disk).y, cpu.y + 3, accuracy: 1, "it goes with the pointer")
            XCTAssertEqual(r.names, ["CPU", "Memory", "Disk", "Network", "GPU"], "not before it is let go")
            r.mouse(.leftMouseUp, NSPoint(x: start.x, y: cpu.y + 3), disk)
            XCTAssertEqual(r.names, ["Disk", "CPU", "Memory", "Network", "GPU"])
            XCTAssertTrue(r.model.drag.now == nil)
            XCTAssertEqual(r.model.page, before, "a drag opens nothing")
            XCTAssertEqual(r.kept.count, 1)
            await r.settle()
            XCTAssertEqual(r.views.map(\.name), r.names)
            let first = try XCTUnwrap(r.view("Disk")), last = try XCTUnwrap(r.view("GPU"))
            let from = r.middle(first), to = NSPoint(x: from.x, y: r.middle(last).y - 3)
            r.mouse(.leftMouseDown, from, first)
            r.mouse(.leftMouseDragged, to, first)
            r.mouse(.leftMouseUp, to, first)
            XCTAssertEqual(r.names, ["CPU", "Memory", "Network", "GPU", "Disk"], "to the end")
            await r.settle()
            let row = try XCTUnwrap(r.view("Memory"))
            r.mouse(.leftMouseDown, r.middle(row), row)
            r.mouse(.leftMouseUp, r.middle(row), row)
            XCTAssertEqual(r.model.page, "Memory", "a click")
            r.end()
        }
    }

    func testADragThatEndsOutsideOrIsGivenUpChangesNothing() async throws {
        let r = Rig(page: "Network")
        await r.start()
        let disk = try XCTUnwrap(r.view("Disk")), start = r.middle(disk), up = NSPoint(x: start.x, y: r.middle(try XCTUnwrap(r.view("CPU"))).y)
        for outside in [NSPoint(x: start.x + 400, y: up.y), NSPoint(x: start.x, y: up.y + 900), NSPoint(x: start.x, y: -900)] {
            r.mouse(.leftMouseDown, start, disk)
            r.mouse(.leftMouseDragged, up, disk)
            r.mouse(.leftMouseDragged, outside, disk)
            XCTAssertTrue(r.model.drag.now != nil && r.model.drag.now?.place == nil, "no line")
            r.mouse(.leftMouseUp, outside, disk)
            XCTAssertTrue(r.model.drag.now == nil && r.model.page == "Network")
        }
        r.mouse(.leftMouseDown, start, disk)
        r.mouse(.leftMouseDragged, up, disk)
        r.press(53, "\u{1B}")
        XCTAssertTrue(r.model.drag.now == nil, "Escape ends the drag and not the window")
        XCTAssertTrue(r.model.page == "Network")
        r.mouse(.leftMouseDragged, up, disk)
        r.mouse(.leftMouseUp, up, disk)
        XCTAssertTrue(r.model.drag.now == nil && r.model.page == "Network")
        for end in [{ r.model.turn(to: "CPU") }, { r.model.isCovered = true }] as [() -> Void] {
            r.mouse(.leftMouseDown, start, disk)
            r.mouse(.leftMouseDragged, up, disk)
            XCTAssertTrue(r.model.drag.now != nil)
            end()
            XCTAssertTrue(r.model.drag.now == nil)
            r.mouse(.leftMouseUp, up, disk)
        }
        XCTAssertEqual(r.kept.count, 0)
        XCTAssertEqual(r.names, ["CPU", "Memory", "Disk", "Network", "GPU"])
        r.end()
    }
}
