import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3181: the Traceroute window over the real `NetTrace`, with the clock, the sockets and the resolver of `ProcessPingStage`. Nothing
/// is sent, nothing is looked up, no window is shown.
@MainActor
final class ProcessTraceWindowTests: XCTestCase {
    private typealias Stage = ProcessPingStage
    private func stage() async throws -> Stage { try await pingStage(self, tempDir("3181")) }
    private func texts(_ model: ProcessTraceModel, _ row: Int) -> [String] { model.list.visible.dropFirst(row).first?.cells.map(\.text) ?? [] }
    private func hops(_ model: ProcessTraceModel) -> [String] { model.list.visible.map(\.id) }
    private nonisolated static func router(_ hop: Int) -> String { "198.51.100.\(hop)" }
    /// Three hops, 10 ms each.
    private nonisolated static func short(_ hop: Int, _ nth: Int) -> Stage.HopReply? { hop < 3 ? .router(router(hop), 10) : .target(10) }
    /// Five hops: a near one, two routers, a silent one, a filter for its last ping, the target.
    private nonisolated static func mixed(_ hop: Int, _ nth: Int) -> Stage.HopReply? {
        switch hop {
        case 1: .router(router(1), 0.4)
        case 2: .router(nth % 2 == 0 ? router(2) : "198.51.100.12", 10)
        case 3: nil
        case 4: nth == 3 ? .forbidden(router(4), 12) : .router(router(4), 12)
        default: .target(15)
        }
    }
    private func controller(_ window: NSWindow) async throws -> PlainListController {
        await ServiceStage.settle(window)
        return try XCTUnwrap(ProcessFilesPageTests.views(PlainListTable.self, in: window.contentView).first?.delegate as? PlainListController)
    }

    // MARK: the table

    func testTheRowsComeAsTheyAreKnown() async throws {
        let r = try await stage(), (model, _, way) = try r.trace(name: "example.com")
        XCTAssertEqual(model.found.whom, "example.com (192.0.2.10)")
        XCTAssertEqual(model.status, "Tracing the route\u{2026}")
        XCTAssertEqual(hops(model), ["1", "2", "3", "4"])
        XCTAssertEqual(texts(model, 0), ["1", "", "", "", "", "", ""])
        XCTAssertEqual(model.list.visible.first?.cell(5)?.hint, "Nobody has answered here yet.")
        r.play(way, Self.mixed)
        XCTAssertEqual(model.state, .tracing, "it still waits for the silent hop")
        XCTAssertEqual(texts(model, 0).first, "1")
        XCTAssertEqual(texts(model, 0).last { !$0.isEmpty }, Self.router(1), "the others are there already")
        r.advance(1)
        XCTAssertEqual(model.state, .complete)
        XCTAssertEqual(model.status, "Complete. The target answered at hop 5.")
        XCTAssertEqual(hops(model), ["1", "2", "3", "4", "5"])
        XCTAssertEqual(texts(model, 0), ["1", "<1 ms", "<1 ms", "<1 ms", "<1 ms", "198.51.100.1", ""])
        XCTAssertEqual(texts(model, 1).last { !$0.isEmpty }, "198.51.100.2, 198.51.100.12")
        XCTAssertEqual(texts(model, 2), ["3", "*", "*", "*", "*", "", ""])
        XCTAssertEqual(model.list.visible.dropFirst(2).first?.cell(5)?.hint, "Nobody answered here.")
        XCTAssertEqual(texts(model, 3).dropFirst(4).first, "A filter forbids it.")
        XCTAssertEqual(model.list.visible.first?.cell(1)?.hint, "0.40 ms", "the hint has it")
        XCTAssertEqual(model.list.visible.last?.cell(5)?.hint, "192.0.2.10\nThis is the target.")
        XCTAssertTrue(way.isClosed && way.sockets.count > 5)
        XCTAssertTrue(way.named.isEmpty && r.net.asked.isEmpty, "no name was asked for")
    }

    func testTheTextOfATime() {
        for (ms, text) in [(0, "<1 ms"), (0.994, "<1 ms"), (0.996, "1.00 ms"), (1, "1.00 ms"), (12.346, "12.35 ms"), (999.99, "999.99 ms")] as [(Double, String)] {
            XCTAssertEqual(ProcessTraceModel.text(ms), text, "\(ms)")
        }
    }

    func testARowIsSpokenInOneSentence() {
        var hop = NetTraceHop(number: 2)
        func spoken(_ showsNames: Bool = true) -> String { ProcessTraceModel.row(hop, showsNames: showsNames).spoken }
        XCTAssertEqual(spoken(), "Hop 2, no time yet")
        hop.times = [.none, .none, .none, .none]
        XCTAssertEqual(spoken(), "Hop 2, no answer")
        (hop.addresses, hop.times) = ([Stage.ip("198.51.100.2")], [.answered(ms: 11.2), .none, .answered(ms: 0.2), .unreachable(.forbidden)])
        hop.names = [Stage.ip("198.51.100.2"): "router2.example.net"]
        XCTAssertEqual(spoken(), "Hop 2, 198.51.100.2, router2.example.net, 11.20 ms, no answer, less than 1 ms, A filter forbids it")
        hop.isTarget = true
        XCTAssertEqual(spoken(false), "Hop 2, the target, 198.51.100.2, 11.20 ms, no answer, less than 1 ms, A filter forbids it")
    }

    func testTheOrder() async throws {
        let r = try await stage(), (model, _, way) = try r.trace()
        r.play(way) { hop, _ in hop == 1 ? .router("198.51.100.90", 30) : hop == 2 ? nil : hop == 3 ? .router("198.51.100.9", 20) : .target(40) }
        r.advance(1)
        XCTAssertEqual(hops(model), ["1", "2", "3", "4"])
        model.list.set(sort: .init(column: "time1", ascending: true))
        XCTAssertEqual(hops(model).last, "2", "no time is last")
        model.list.set(sort: .init(column: "time1", ascending: false))
        XCTAssertEqual(hops(model).last, "2", "both ways")
        model.list.click("address")
        XCTAssertEqual(hops(model), ["4", "3", "1", "2"], "by the numbers, not by the letters")
        model.list.set(sort: nil)
        XCTAssertEqual(hops(model), ["1", "2", "3", "4"])
    }

    // MARK: what the header says

    func testNotReachedAndNobodyHeard() async throws {
        let r = try await stage(), (model, _, way) = try r.trace()
        for _ in 0..<8 where model.state == .tracing {
            r.play(way) { hop, _ in hop == 1 ? .router(Self.router(1), 10) : nil }
            r.advance(1)
        }
        XCTAssertEqual(model.status, "Not reached. The target did not answer within 20 hops.")
        XCTAssertEqual(hops(model).count, 20)
        let (deaf, _, silent) = try r.trace("192.0.2.20")
        for _ in 0..<8 { r.advance(1) }
        XCTAssertEqual(deaf.status, "It has ended. \(NetProbeError.noRouterHeard.sentence)")
        XCTAssertTrue(deaf.canRefresh && silent.isClosed && way.isClosed)
    }

    /// A start that fails.
    func testNoSocketIsToldAndTriedAgain() async throws {
        let r = try await stage()
        r.net.refuses = EPERM
        let (model, window, way) = try r.trace()
        XCTAssertEqual(model.status, "It has ended. macOS does not allow it: Operation not permitted.")
        XCTAssertEqual(model.instead, "There is no route to show.")
        XCTAssertTrue(window === r.traces.window(Stage.ip("192.0.2.10")) && way.sockets.isEmpty)
        r.net.refuses = nil
        model.refresh()
        XCTAssertTrue(model.instead == nil && model.state == .tracing)
        r.play(way, Self.short)
        XCTAssertEqual(model.status, "Complete. The target answered at hop 3.")
    }

    func testPingContinuously() async throws {
        let r = try await stage(), (model, _, way) = try r.trace()
        XCTAssertFalse(model.isContinuous)
        r.play(way, Self.short)
        XCTAssertEqual(model.state, .complete)
        r.advance(10)
        XCTAssertEqual(way.starts, 1, "off: nothing more leaves")

        model.setContinuous(true)
        r.advance()
        XCTAssertEqual(model.status, "Pinging every hop again and again. The target answered at hop 3.")
        XCTAssertEqual(hops(model), ["1", "2", "3"], "no hop stands there twice")
        r.play(way) { hop, _ in hop < 3 ? .router(Self.router(hop), 20) : .target(20) }
        XCTAssertEqual(Array(texts(model, 0).dropFirst().prefix(4)), ["20.00 ms", "10.00 ms", "10.00 ms", "10.00 ms"], "over the oldest")
        r.advance(1)
        r.play(way) { hop, _ in hop < 3 ? .router(Self.router(hop), 30) : .target(30) }
        XCTAssertEqual(Array(texts(model, 2).dropFirst().prefix(4)), ["20.00 ms", "30.00 ms", "10.00 ms", "10.00 ms"])
        XCTAssertFalse(way.isClosed)

        model.setContinuous(false)
        r.advance()
        XCTAssertEqual(model.status, "Stopped. The target answered at hop 3.")
        XCTAssertTrue(way.isClosed)
        let sent = way.sent.count
        r.advance(10)
        XCTAssertEqual(way.sent.count, sent)
        XCTAssertEqual(texts(model, 0).dropFirst().first, "20.00 ms", "the times stay")
        model.refresh()
        r.play(way, Self.short)
        XCTAssertEqual(model.status, "Complete. The target answered at hop 3.")
    }

    func testTickedWhileItTraces() async throws {
        let r = try await stage(), (model, _, way) = try r.trace()
        model.setContinuous(true)
        XCTAssertEqual(model.status, "Tracing the route\u{2026}")
        r.play(way, Self.short)
        XCTAssertEqual(model.state, .continuous)
        XCTAssertTrue(model.canRefresh, "the way can be looked for again")
        XCTAssertEqual(hops(model), ["1", "2", "3"])
        model.setContinuous(false)
        model.setContinuous(true)
        model.setContinuous(false)
        r.advance(3)
        XCTAssertTrue(way.isClosed)
        XCTAssertEqual(model.status, "Stopped. The target answered at hop 3.")
    }

    func testRefresh() async throws {
        let r = try await stage(), (model, window, way) = try r.trace()
        XCTAssertFalse(model.canRefresh, "while it traces")
        model.refresh()
        r.advance()
        XCTAssertEqual(way.starts, 1)
        r.play(way, Self.short)
        model.list.selection = ["2"]
        XCTAssertTrue(model.canRefresh)
        model.refresh()
        XCTAssertTrue(model.list.visible.isEmpty && model.list.selection.isEmpty, "at once")
        model.refresh()
        r.advance()
        XCTAssertEqual(way.starts, 2, "twice fast is once")
        r.play(way) { hop, _ in hop < 2 ? .router("198.51.100.7", 5) : .target(5) }
        XCTAssertEqual(hops(model), ["1", "2"])
        XCTAssertEqual(model.status, "Complete. The target answered at hop 2.")
        window.onRefresh?()
        r.advance()
        XCTAssertEqual(way.starts, 3, "Command-R")
        XCTAssertTrue(way.sockets.dropLast(5).allSatisfy { $0.closes == 1 })
    }

    // MARK: names

    func testTheNamesAreAskedForOnlyWithTheTick() async throws {
        let r = try await stage(), (model, _, way) = try r.trace()
        XCTAssertFalse(model.showsNames)
        r.play(way, Self.short)
        XCTAssertTrue(way.named.isEmpty)
        XCTAssertEqual(model.list.visible.first?.cell(6)?.hint, "The names are not asked for.")
        model.setNames(true)
        r.advance()
        XCTAssertEqual(way.named.map(\.text), ["198.51.100.1", "198.51.100.2", "192.0.2.10"], "each once")
        way.names.first?("router1.example.net")
        way.names.last?(nil)
        r.advance()
        XCTAssertEqual((0..<3).map { texts(model, $0).last }, ["router1.example.net", "", ""])
        XCTAssertEqual(model.list.visible.last?.cell(6)?.hint, "There is no name for it.")
        model.setNames(false)
        way.names.dropFirst().first?("router2.example.net")
        r.advance()
        XCTAssertEqual((0..<3).map { texts(model, $0).last }, ["", "", ""], "not shown any more")
        model.refresh()
        r.play(way, Self.short)
        XCTAssertEqual(way.named.count, 3, "nor asked for")
        model.setNames(true)
        r.advance()
        XCTAssertEqual(way.named.count, 6)
        let (other, _, _) = try r.trace("192.0.2.20")
        XCTAssertTrue(!other.showsNames && !other.isContinuous, "off at each opening")
    }

    func testTheNamesOfTwoRoutersAtOneHop() {
        var hop = NetTraceHop(number: 2)
        (hop.addresses, hop.names) = ([Stage.ip("198.51.100.2"), Stage.ip("198.51.100.12")], [Stage.ip("198.51.100.12"): "b.example.net"])
        XCTAssertEqual(ProcessTraceModel.row(hop, showsNames: true).cells.last?.hint, "198.51.100.2: no name\n198.51.100.12: b.example.net")
        hop.names[Stage.ip("198.51.100.2")] = "a.example.net"
        XCTAssertEqual(ProcessTraceModel.row(hop, showsNames: true).cells.last?.text, "a.example.net, b.example.net")
    }

    // MARK: the menu of a hop

    func testTheMenuOfAHop() async throws {
        let r = try await stage(), (model, window, way) = try r.trace()
        r.play(way, Self.mixed)
        r.advance(1)
        let controller = try await controller(window)
        func items(_ row: Int) -> [ProcessMenuItem] { controller.menu(row: row, column: 5).items.filter { ["Ping", "Traceroute"].contains($0.title) }.compactMap { $0 as? ProcessMenuItem } }
        XCTAssertEqual(controller.menu(row: 0, column: 5).items.prefix(6).map(\.title), ["Ping", "Traceroute", "Whois", "", "Copy", "Copy \"IP Address\""])
        XCTAssertEqual(items(2).map(\.isEnabled), [false, false])
        XCTAssertEqual(items(2).last?.toolTip, "Traceroute is not possible: nobody answered at this hop")
        XCTAssertEqual(items(1).first?.toolTip, "Open a window that pings 198.51.100.2 every second, the first router of this hop")
        // #3184
        func whois(_ row: Int) -> ProcessMenuItem? { controller.menu(row: row, column: 5).items.first { $0.title == "Whois" } as? ProcessMenuItem }
        XCTAssertEqual([1, 2].map { whois($0)?.toolTip }, ["Open a window that asks public whois servers, unencrypted, about 198.51.100.2, the first router of this hop", "Whois is not possible: nobody answered at this hop"])
        let open = items(1), ask = whois(1)
        model.refresh()
        r.advance()   // the first packets leave, and the hops are listed
        await ServiceStage.settle(window)
        XCTAssertEqual(items(0).first?.toolTip, "Ping is not possible: nobody has answered at this hop yet")
        r.play(way) { hop, _ in hop < 3 ? .router("198.51.100.7\(hop)", 5) : .target(5) }
        open.forEach { $0.press() }
        r.advance()
        XCTAssertEqual(r.presented.dropFirst().map(\.title), ["Ping 198.51.100.2", "Traceroute 198.51.100.2"], "the address the menu opened on")
        XCTAssertEqual([r.pings.count, r.traces.count], [1, 2])
        XCTAssertTrue(r.net.servers.isEmpty)
        ask?.press()
        r.advance()
        XCTAssertEqual(r.presented.last?.title, "Whois 198.51.100.2")
        XCTAssertEqual(r.net.servers, ["whois.iana.org"])
        for n in 2...ProcessTraceWindows.most { _ = r.traces.open(Stage.found("192.0.2.\(100 + n)")) }
        XCTAssertEqual(r.traces.count, ProcessTraceWindows.most)
        await ServiceStage.settle(window)
        items(0).last?.press()
        XCTAssertEqual(model.list.notSaved, ProcessTraceWindows.full, "told under the table")
        XCTAssertEqual(r.traces.count, ProcessTraceWindows.most)
        controller.table.selectAll(nil)
        let several = controller.menu(row: -1, column: 5).items.first
        XCTAssertEqual(several?.isEnabled, false)
        XCTAssertEqual(several?.toolTip, "Ping is not possible: select one hop")
    }

    func testAnAddressOfThisMac() {
        for text in ["127.0.0.1", "127.9.9.9", "::1", "::ffff:127.0.0.1"] { XCTAssertTrue(Stage.ip(text).isLoopback, text) }
        for text in ["128.0.0.1", "0.0.0.0", "::", "192.0.2.1", "2001:db8::1", "7f00::1", "fe80::1"] { XCTAssertFalse(Stage.ip(text).isLoopback, text) }
    }

    // MARK: the window's life

    func testClosedDuringTheStart() async throws {
        let r = try await stage()
        XCTAssertTrue(r.traces.open(Stage.found("192.0.2.10")) == nil)
        r.traces.window(Stage.ip("192.0.2.10"))?.close()
        r.advance(30)
        XCTAssertTrue(r.net.ways.count == 1 && r.net.ways.allSatisfy { $0.sockets.isEmpty })
        XCTAssertEqual(r.traces.count, 0)
    }

    /// #3238: Escape belongs to an open panel of the sets; else it would close the window and the trace with it.
    func testEscapeWithAPanelOpenLeavesTheWindow() async throws {
        let r = try await stage(), (model, window, _) = try r.trace()
        func escape() throws {
            window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                           characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)))
        }
        model.list.sets.open(.sets)
        XCTAssertTrue(model.list.sets.panel == .sets)
        try escape()
        XCTAssertEqual(r.traces.count, 1, "the trace stays")
        model.list.sets.close()
        try escape()
        XCTAssertEqual(r.traces.count, 0, "as ever")
    }

    /// The end of the trace is on its way to the window when that closes.
    func testClosedWhileItEndsAndAfter() async throws {
        let r = try await stage(), (model, window, way) = try r.trace()
        model.setNames(true)
        model.setContinuous(true)
        let listener = try XCTUnwrap(way.sockets.first?.received), target = Stage.ip("192.0.2.10")
        r.play(way) { hop, nth in hop == 3 && nth == 3 ? nil : Self.short(hop, nth) }
        let status = model.status, asked = way.named.count
        listener(Packet.reply(try XCTUnwrap(way.sent.last { $0.hop == 3 }).packet, from: target))
        window.close()
        XCTAssertTrue(way.isClosed)
        way.names.forEach { $0("late.example.net") }
        r.advance(30)
        XCTAssertEqual(model.status, status)
        XCTAssertEqual(way.starts, 1)
        XCTAssertEqual(way.named.count, asked)
        XCTAssertFalse(model.list.visible.contains { $0.words.contains("late") })
        // Nothing starts a closed one again.
        model.setContinuous(false)
        model.setContinuous(true)
        model.refresh()
        model.start()
        r.advance(5)
        XCTAssertTrue(way.starts == 1 && !model.canRefresh)

        let (ended, after, done) = try r.trace()
        r.play(done, Self.short)
        XCTAssertEqual(ended.state, .complete)
        after.close()
        r.advance(5)
        XCTAssertTrue(done.isClosed && done.starts == 1)
    }

    func testTheOwnerIsLetGo() async throws {
        let r = try await stage()
        weak var gone: ProcessTraceModel?
        autoreleasepool {
            let model = ProcessTraceModel(Stage.found("192.0.2.10"), tracer: r.traces.tools.trace())
            model.start()
            r.advance()
            gone = model
            XCTAssertFalse(r.net.ways.last?.isClosed ?? true)
        }
        XCTAssertTrue(gone == nil)
        XCTAssertEqual(r.net.ways.last?.isClosed, true)
        // With the extension; the main window closes without them.
        let (_, _, way) = try r.trace()
        r.s.w.window?.close()
        XCTAssertFalse(way.isClosed)
        r.s.w.extLive = false
        XCTAssertTrue(way.isClosed && r.traces.count == 0)
        XCTAssertTrue(r.traces.open(Stage.found("192.0.2.10")) != nil, "off")
    }

    func testTwoAtOnceAndTheSameTwice() async throws {
        let r = try await stage(), (one, window, first) = try r.trace(), (two, _, second) = try r.trace("192.0.2.20")
        XCTAssertTrue(one !== two && first !== second)
        XCTAssertTrue(r.traces.open(Stage.found("192.0.2.10", name: "example.com")) == nil)
        XCTAssertTrue(r.presented.last === window && r.traces.count == 2 && r.net.ways.count == 2)
        r.play(first, Self.short)
        XCTAssertEqual([one.state, two.state], [.complete, .tracing])
        window.close()
        r.play(second) { _, _ in .target(5) }
        XCTAssertEqual(two.status, "Complete. The target answered at hop 1.")
        // A Ping window of the same address is another one.
        _ = try r.open("192.0.2.20")
        XCTAssertEqual([r.pings.count, r.traces.count], [1, 1])
    }

    func testTheWindow() async throws {
        let r = try await stage()
        r.onTop = true
        let (_, window, way) = try r.trace(name: "example.com")
        XCTAssertEqual(window.level, .floating)
        XCTAssertEqual(window.title, "Traceroute example.com")
        XCTAssertFalse(window.isRestorable, "macOS would write the title into a file")
        XCTAssertEqual(window.frameAutosaveName, "")
        AppDelegate.applyThemedWindowSizing([window], scale: 1.5)
        XCTAssertEqual(window.contentMinSize, ProcessTraceWindows.contentMinSize(scale: 1.5))
        window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                        characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53)))
        XCTAssertTrue(r.traces.count == 0 && way.isClosed)
    }

    // MARK: the panel

    func testThePanelSaysWhichTool() async throws {
        let r = try await stage()
        for (command, tool) in [(ProcessCommand.trace, "Traceroute"), (.ping, "Ping")] {
            command.run(in: r.s.model)
            await r.s.settle()
            XCTAssertEqual(r.s.views(ProcessPanelButtonView.self).compactMap { $0.accessibilityLabel() }.filter { $0 != "Cancel" }, [tool])
            r.question.type("192.0.2.10")
            r.question.press()
            r.advance()
            XCTAssertEqual(r.presented.last?.title, "\(tool) 192.0.2.10")
            XCTAssertTrue(r.s.model.choice.panel == nil)
            await r.s.settle()
        }
        XCTAssertEqual([r.pings.count, r.traces.count], [1, 1])
        ProcessCommand.trace.run(in: r.s.model)
        r.s.model.choice.openAddress(.ping)
        XCTAssertEqual(r.question.tool, .trace, "an open panel keeps its tool")
    }

    // MARK: look

    func testItFitsAtEachSize() async throws {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        let model = ProcessTraceModel(Stage.found("192.0.2.10"), tracer: ProcessTracer())
        for size in [0.85, 1, 1.45] as [CGFloat] {
            ThemeRuntime.scale = size
            let room = ProcessTraceWindows.contentMinSize(scale: size).width, look = PlainListLook(generation: Int(size * 100))
            let bar = NSHostingView(rootView: ProcessTraceBar(model: model).environment(\._accessibilityReduceMotion, true)).fittingSize.width
            XCTAssertLessThan(bar + 1, room)
            func width(_ text: String) -> CGFloat { NSAttributedString(string: text, attributes: [.font: look.digits]).size().width.rounded(.up) }
            for isV6 in [false, true] {
                let columns = ProcessTraceColumn.all(isV6: isV6)
                func cell(_ id: ProcessTraceColumn) -> CGFloat { CGFloat(columns.first { $0.id == id.rawValue }?.width ?? 0) * size - 2 * look.gap - 5 }
                XCTAssertLessThan(width("999.99 ms"), cell(.time1))
                XCTAssertLessThan(width(isV6 ? "2001:db8:dddd:dddd:dddd:dddd:dddd:dddd" : "255.255.255.255"), cell(.address))
                // Beside a permanent scroll bar; a window for IPv6 at its usual size.
                let all = columns.map { ($0.width * size).rounded() }.reduce(0, +) + 16
                XCTAssertLessThan(all, isV6 ? ProcessTraceWindows.usualSize(scale: size).width : room, "\(size)")
            }
        }
    }

    /// Pictures for a person, only with PROSPER_RENDER_DIR.
    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map({ URL(fileURLWithPath: $0) }) else { throw XCTSkip("no folder") }
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance, ThemeRuntime.scale)
        defer { (ThemeRuntime.palette, ThemeRuntime.scale) = (saved.0, saved.2); NSApp?.appearance = saved.1 }
        for isDark in [true, false] {
            NSApplication.shared.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            func take(_ view: NSView?, _ name: String) throws {
                view?.appearance = NSApp?.appearance
                try ProcessToolbarTests.picture(try XCTUnwrap(view), to: dir.appendingPathComponent("look-\(isDark ? "dark" : "light")-trace-\(name).png"))
            }
            /// A menu cannot be drawn: its entries as text, grey as they are.
            func menu(_ menus: [(String, NSMenu)], _ name: String) throws {
                let drawn = NSHostingView(rootView: VStack(alignment: .leading, spacing: 4) {
                    ForEach(menus, id: \.0) { title, menu in
                        Text(title).bold().padding(.top, 6)
                        ForEach(Array(menu.items.enumerated()), id: \.offset) { _, item in
                            if item.isSeparatorItem { Divider() } else {
                                Text(item.title + (item.toolTip.map { "    [\($0)]" } ?? "")).foregroundStyle(item.isEnabled ? Neon.textPrimary : Neon.textSecondary.opacity(0.6))
                            }
                        }
                    }
                }.font(Neon.font(12)).foregroundStyle(Neon.textPrimary).padding(12).frame(width: 640, alignment: .leading).background(Neon.card))
                drawn.frame.size = drawn.fittingSize
                try take(drawn, name)
            }
            let names = ["router.example.net", "a.isp.example.net, b.isp.example.net", "core1.isp.example.net", "edge.example.org", "example.com"]
            func route(_ hop: Int, _ nth: Int) -> Stage.HopReply? {
                let ms = 4.0 * Double(hop) + Double((hop * 7 + nth * 5) % 6) * 0.61
                switch hop {
                case 1: return .router(Self.router(1), 0.4 + Double(nth) * 0.5)
                case 2: return .router(nth % 2 == 0 ? Self.router(2) : "198.51.100.12", ms)
                case 3: return nil
                case 4: return nth == 3 ? .forbidden(Self.router(4), ms) : .router(Self.router(4), ms)
                case 5: return nth == 1 ? nil : .router(Self.router(5), ms)
                default: return .target(ms)
                }
            }
            for name in ["tracing", "complete", "continuous", "narrow", "narrow-large", "names", "failed", "v6"] {
                ThemeRuntime.scale = name == "narrow-large" ? 1.45 : saved.2
                let r = try await stage(), isV6 = name == "v6"
                if name == "failed" { r.net.refuses = EPERM }
                let (model, window, way) = try r.trace(isV6 ? "2001:db8:1111:2222:3333:4444:5555:6666" : "192.0.2.10", name: isV6 ? nil : "example.com")
                if name.hasPrefix("narrow") { window.setContentSize(window.contentMinSize) }
                if name == "names" { model.setNames(true) }
                if isV6 {
                    r.play(way) { hop, _ in hop < 4 ? .router("2001:db8:aaaa:bbbb:cccc:dddd:eeee:\(hop)", 9) : .target(12) }
                } else if name == "tracing" {
                    r.play(way) { hop, nth in hop < 4 ? route(hop, nth) : nil }
                } else {
                    r.play(way) { route($0, $1) }
                }
                if name != "tracing" { r.advance(1) }
                for (place, one) in way.named.enumerated() { way.names.dropFirst(place).first?(one.text.hasSuffix(".10") ? names.last : "r\(place + 1).isp.example.net") }
                if name == "continuous" {
                    model.setContinuous(true)
                    for _ in 0..<3 { r.play(way) { route($0, $1) }; r.advance(1) }
                }
                r.advance()
                await ServiceStage.settle(window)
                try take(window.contentView, name)
                if name == "complete" {
                    let controller = try await controller(window)
                    controller.table.deselectAll(nil)
                    try menu([("Hop 1", controller.menu(row: 0, column: 5)), ("Hop 2, two routers", controller.menu(row: 1, column: 1)), ("Hop 3, no answer", controller.menu(row: 2, column: 5))], "menu-hop")
                }
                r.done()
            }
            ThemeRuntime.scale = saved.2
            let files = ProcessFilesPageTests.Rig()
            files.page = .connections
            func socket(_ number: Int32, _ remote: String?) -> ProcessOpenFile {
                var socket = ProcessSocket(family: .ipv4, kind: .tcp, local: .init(host: "198.51.100.5", port: UInt16(3_000 + number)), remote: remote.map { .init(host: $0, port: 443) })
                socket.tcp = remote == nil ? .listen : .established
                return ProcessOpenFile(number, .socket, socket: socket, canRead: true, canWrite: true, object: UInt64(number))
            }
            files.sockets.answer = .given(ProcessFileReading([socket(3, "192.0.2.4"), socket(4, nil), socket(5, "127.0.0.1")]))
            let (_, window) = try await ProcessFilesPageTests.opened(files), one = try await controller(window)
            try menu([("192.0.2.4", one.menu(row: 0, column: 2)), ("Listening", one.menu(row: 1, column: 2)), ("This Mac", one.menu(row: 2, column: 2))], "menu-connections")
            files.done()
            let r = try await stage()
            ProcessCommand.trace.run(in: r.s.model)
            await r.s.settle()
            try take(r.s.window.contentView, "panel")
            r.done()
        }
    }
}
