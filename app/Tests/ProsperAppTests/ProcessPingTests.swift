import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3180: a main window whose network tools are the real `NetLookup` and `NetPing` on a clock that stands still, a socket that keeps
/// what is sent and a resolver that only notes the name. Nothing is sent, nothing is looked up, no window is shown.
@MainActor
final class ProcessPingStage {
    private final class Clock: @unchecked Sendable {
        private var time = 100.0, next = 0
        private var timers: [(id: Int, at: Double, block: @Sendable () -> Void)] = []
        private var held: [@Sendable () -> Void] = []
        var clock: NetClock {
            NetClock(now: { self.time }, after: { seconds, block in
                self.next += 1
                let id = self.next
                self.timers.append((id, self.time + max(0, seconds), block))
                return { self.timers.removeAll { $0.id == id } }
            })
        }
        var deliver: NetDeliver { { self.held.append($0) } }
        func flush() { while !held.isEmpty { held.removeFirst()() } }
        func advance(_ seconds: Double) {
            let end = time + seconds
            flush()
            while let t = timers.min(by: { ($0.at, $0.id) < ($1.at, $1.id) }), t.at <= end + 1e-9 {
                timers.removeAll { $0.id == t.id }
                time = max(time, t.at)
                t.block()
                flush()
            }
            time = max(time, end)
        }
    }
    final class Socket: NetEchoSocket, @unchecked Sendable {
        let received: (@Sendable (NetDatagram) -> Void)?
        var sent: [(packet: [UInt8], to: NetAddress)] = [], closes = 0
        init(_ received: (@Sendable (NetDatagram) -> Void)?) { self.received = received }
        func setHopLimit(_ hops: Int) -> Bool { true }
        func send(_ packet: [UInt8], to: NetAddress) -> Int32 { sent.append((packet, to)); return 0 }
        func close() { closes += 1 }
    }
    final class Net: @unchecked Sendable {
        var sockets: [Socket] = [], refuses: Int32?
        var asked: [String] = [], answers: [@Sendable (NetResolved) -> Void] = []
        /// #3181: of each Traceroute window.
        var ways: [Way] = []
        /// #3184: the whois servers that were looked up, what they are, and what was dialled.
        var servers: [String] = [], serverAnswer: (String) -> NetResolved = { _ in .success([NetAddress("203.0.113.43")!]) }, talks: [Talk] = []
    }
    /// #3184: one connection to a whois server.
    final class Talk: NetWhoisConnection, @unchecked Sendable {
        var event: (@Sendable (NetWhoisEvent) -> Void)?, sent: [[UInt8]] = [], closes = 0
        func start(_ event: @escaping @Sendable (NetWhoisEvent) -> Void) { self.event = event }
        func send(_ bytes: [UInt8]) { sent.append(bytes) }
        func close() { closes += 1 }
    }
    enum Reply { case right, unreachable(by: String), other(String), wrong, none }
    /// #3181: what one trace has open and has sent since it last began to listen, and the names it asked for.
    final class Way: @unchecked Sendable {
        final class Hop: NetEchoSocket, @unchecked Sendable {
            let received: (@Sendable (NetDatagram) -> Void)?
            unowned let way: Way
            var limit = 0, closes = 0
            init(_ way: Way, _ received: (@Sendable (NetDatagram) -> Void)?) { (self.way, self.received) = (way, received) }
            func setHopLimit(_ hops: Int) -> Bool { limit = hops; return true }
            func send(_ packet: [UInt8], to: NetAddress) -> Int32 { way.sent.append((limit, packet, to)); return 0 }
            func close() { closes += 1 }
        }
        var sockets: [Hop] = [], sent: [(hop: Int, packet: [UInt8], to: NetAddress)] = [], answered = 0
        var named: [NetAddress] = [], names: [@Sendable (String?) -> Void] = []
        var starts: Int { sockets.count { $0.received != nil } }
        var isClosed: Bool { sockets.allSatisfy { $0.closes == 1 } }
    }
    enum HopReply { case router(String, Double), target(Double), forbidden(String, Double) }

    let s: ProcessServicesTabTests.Stage, net = Net()
    private let clock = Clock()
    var presented: [NSWindow] = [], onTop = false
    var pings: ProcessPingWindows { s.w.pings }
    var traces: ProcessTraceWindows { s.w.traces }
    var whoisWindows: ProcessWhoisWindows { s.w.whois }
    var question: ProcessAddressQuestion { s.model.choice.address }

    static func ip(_ text: String) -> NetAddress { NetAddress(text)! }
    static func found(_ text: String, name: String? = nil) -> NetFound { NetFound(name: name, addresses: [ip(text)], used: ip(text)) }

    init(_ dir: URL, size: NSSize = NSSize(width: 980, height: 420)) throws {
        let feed = ServiceFeed(dir)
        try feed.fill()
        s = try ProcessServicesTabTests.Stage(feed, [fakeProcess(11, name: "launcher"), fakeProcess(12, parent: 11, name: "shell")], size: size, tab: ProcessTab.processes.name, paused: false)
        let net = net, clock = clock, pings = s.w.pings
        pings.present = { [unowned self] in presented.append($0) }
        pings.isOnTop = { [unowned self] in onTop }
        (pings.rememberFrame, pings.keepFrame) = ({ _, _ in }, { _ in })
        let traces = s.w.traces
        traces.present = { [unowned self] in presented.append($0) }
        traces.isOnTop = { [unowned self] in onTop }
        (traces.rememberFrame, traces.keepFrame) = ({ _, _ in }, { _ in })
        pings.tools = ProcessNetTools(lookUp: { target, done in
            let lookup = NetLookup(clock: clock.clock, resolve: { net.asked.append($0); net.answers.append($1) }, deliver: clock.deliver)
            lookup.start(target) { result in MainActor.assumeIsolated { done(result) } }
            return { lookup.stop() }
        }, ping: { address, onEvent in
            let ping = NetPing(clock: clock.clock, open: { _, received in
                if let code = net.refuses { return .failure(NetSocketError(code: code)) }
                let socket = Socket(received)
                net.sockets.append(socket)
                return .success(socket)
            }, id: 0x1234, deliver: clock.deliver)
            ping.start(address) { event in MainActor.assumeIsolated { onEvent(event) } }
            return { ping.stop() }
        }, trace: {
            let way = Way()
            net.ways.append(way)
            return ProcessTracer(NetTrace(clock: clock.clock, open: { _, received in
                if let code = net.refuses { return .failure(NetSocketError(code: code)) }
                if received != nil { (way.sent, way.answered) = ([], 0) }
                let socket = Way.Hop(way, received)
                way.sockets.append(socket)
                return .success(socket)
            }, reverse: { way.named.append($0); way.names.append($2) }, id: 0x4321, deliver: clock.deliver))
        }, whois: { target, onStep in
            let whois = NetWhois(clock: clock.clock, resolve: { net.servers.append($0); $1(net.serverAnswer($0)) }, dial: { _, _ in
                let talk = Talk()
                net.talks.append(talk)
                return talk
            }, deliver: clock.deliver)
            whois.start(target) { step in MainActor.assumeIsolated { onStep(step) } }
            return { whois.stop() }
        })
        traces.tools = pings.tools
        let whois = s.w.whois
        whois.present = { [unowned self] in presented.append($0) }
        whois.isOnTop = { [unowned self] in onTop }
        (whois.rememberFrame, whois.keepFrame) = ({ _, _ in }, { _ in })
        whois.tools = pings.tools
    }

    func advance(_ seconds: Double = 0) { clock.advance(seconds) }

    /// #3184: opens the window of this address or name; the first server is being dialled.
    func whois(_ text: String = "example.com") throws -> (ProcessWhoisModel, ProcessDetailNSWindow) {
        let target = try NetTarget.parse(text).get()
        XCTAssertTrue(whoisWindows.open(target) == nil)
        advance()
        return (try XCTUnwrap(whoisWindows.model(target)), try XCTUnwrap(whoisWindows.window(target)))
    }
    /// The whole answer of the server that was dialled last, and what comes of it.
    func say(_ text: String, end: NetWhoisEvent = .ended) {
        let talk = net.talks.last
        for event in [.connected, .received(Array(text.utf8)), end] { talk?.event?(event) }
        advance()
    }

    /// #3181: opens the window of this address; the first pings are on their way.
    func trace(_ text: String = "192.0.2.10", name: String? = nil) throws -> (ProcessTraceModel, ProcessDetailNSWindow, Way) {
        let found = Self.found(text, name: name)
        XCTAssertTrue(traces.open(found) == nil)
        advance()
        return (try XCTUnwrap(traces.model(found.used)), try XCTUnwrap(traces.window(found.used)), try XCTUnwrap(net.ways.last))
    }
    /// Answers what has left, each after its time, and what leaves then, until nothing new leaves. nil: no answer. `nth`: of its hop, from 0.
    func play(_ way: Way, _ route: (_ hop: Int, _ nth: Int) -> HopReply?) {
        advance()
        while way.answered < way.sent.count {
            let before = way.answered, all = way.sent
            way.answered = all.count
            var answers: [(ms: Double, datagram: NetDatagram)] = []
            for (place, one) in all.enumerated().dropFirst(before) {
                let isV6 = one.to.isV6
                switch route(one.hop, all[..<place].count { $0.hop == one.hop }) {
                case .router(let who, let ms)?: answers.append((ms, Packet.error(isV6 ? 3 : 11, 0, one.packet, to: one.to, from: Self.ip(who))))
                case .forbidden(let who, let ms)?: answers.append((ms, Packet.error(isV6 ? 1 : 3, isV6 ? 1 : 13, one.packet, to: one.to, from: Self.ip(who))))
                case .target(let ms)?: answers.append((ms, Packet.reply(one.packet, from: one.to)))
                case nil: break
                }
            }
            var passed = 0.0
            for (_, one) in answers.enumerated().sorted(by: { ($0.element.ms, $0.offset) < ($1.element.ms, $1.offset) }) {
                advance((one.ms - passed) / 1000)
                passed = one.ms
                way.sockets.last { $0.received != nil }?.received?(one.datagram)
            }
            advance()
        }
    }
    func answer(_ result: NetResolved) {
        net.answers.last?(result)
        advance()
    }

    /// Opens the window of this address; its first ping is on its way.
    func open(_ text: String = "192.0.2.10", name: String? = nil) throws -> (ProcessPingModel, ProcessDetailNSWindow) {
        let found = Self.found(text, name: name)
        XCTAssertTrue(pings.open(found) == nil)
        advance()
        return (try XCTUnwrap(pings.model(found.used)), try XCTUnwrap(pings.window(found.used)))
    }

    /// The end of the ping on its way through the newest socket, and the start of the next one.
    func ping(_ reply: Reply = .right, after ms: Double = 10) throws {
        let socket = try XCTUnwrap(net.sockets.last), (packet, to) = try XCTUnwrap(socket.sent.last)
        func header(_ to: [UInt8]) -> [UInt8] { [0x45, 0, 0, 0, 0, 0, 0, 0, 1, 1, 0, 0, 192, 0, 2, 99] + to }
        let echo = header([192, 0, 2, 99]) + [0] + packet.dropFirst()
        advance(ms / 1000)
        switch reply {
        case .right: socket.received?(NetDatagram(from: to, bytes: echo))
        case .other(let who): socket.received?(NetDatagram(from: Self.ip(who), bytes: echo))
        case .wrong: socket.received?(NetDatagram(from: to, bytes: echo.dropLast() + [(echo.last ?? 0) ^ 1]))
        case .unreachable(let who): socket.received?(NetDatagram(from: Self.ip(who), bytes: header([192, 0, 2, 99]) + [3, 1, 0, 0, 0, 0, 0, 0] + header(to.bytes) + packet))
        case .none: break
        }
        advance(1 - ms / 1000)
    }
    func text(_ title: String, _ model: ProcessPingModel) -> String? { model.numbers.columns.joined().first { $0.title == title }?.text }
    func done() { s.w.extLive = false }
}

@MainActor
func pingStage(_ test: XCTestCase, _ dir: URL, size: NSSize = NSSize(width: 980, height: 420)) async throws -> ProcessPingStage {
    _ = ThemeStore.shared
    let r = try ProcessPingStage(dir, size: size)
    test.addTeardownBlock { @MainActor in r.done() }
    await eventually("first") { r.s.processes.reads == 1 }
    await r.s.settle()
    return r
}

@MainActor
final class ProcessAddressPanelTests: XCTestCase {
    private func opened(_ typed: String? = nil) async throws -> ProcessPingStage {
        let r = try await pingStage(self, tempDir("3180"))
        ProcessCommand.ping.run(in: r.s.model)
        await r.s.settle()
        XCTAssertTrue(r.s.model.choice.panel == .address)
        if let typed { r.question.type(typed) }
        return r
    }
    private func field(_ r: ProcessPingStage) -> NSTextField? {
        r.s.views(NSTextField.self).first { $0.isEditable && $0.accessibilityLabel() == ProcessAddressCard.field }
    }
    private func hasKeys(_ r: ProcessPingStage) -> Bool {
        field(r).map { (r.s.window.firstResponder as? NSTextView)?.delegate === $0 } ?? false
    }

    func testTheMenuEntryOpensAnEmptyPanel() async throws {
        let r = try await pingStage(self, tempDir("3180")), tools = try XCTUnwrap(ProcessMenu.all.first { $0.name == "Tools" })
        let item = try XCTUnwrap(ProcessMenu.menu(tools.entries, in: r.s.model).items.first { $0.title == "Ping Address\u{2026}" } as? ProcessMenuItem)
        XCTAssertTrue(item.isEnabled)
        item.press()
        XCTAssertTrue(r.s.model.choice.panel == .address && r.s.model.isAsking)
        await eventually("the field has the keys") { self.hasKeys(r) }
        XCTAssertEqual(field(r)?.stringValue, "")
        r.question.type("192.0.2.10")
        r.question.cancel()
        XCTAssertTrue(r.s.model.choice.panel == nil)
        await r.s.settle()
        XCTAssertEqual(r.question.text, "", "gone with the panel")
        item.press()
        XCTAssertEqual(r.question.text, "")
        r.advance(30)
        XCTAssertTrue(r.net.asked.isEmpty && r.net.sockets.isEmpty && r.presented.isEmpty)
    }

    func testAnEmptyAndAWrongTextAreToldAndNothingOpens() async throws {
        let r = try await opened()
        for (typed, why) in [("", NetTargetError.empty), ("  ", .empty), ("not a name", .notAnAddressOrName), ("192.0.2.300", .notAnAddressOrName)] {
            r.question.type(typed)
            r.question.press()
            r.advance(30)
            XCTAssertEqual(r.question.note, why.sentence, typed)
            XCTAssertEqual(r.s.processes.said.last, why.sentence)
            XCTAssertFalse(r.question.isLooking)
            XCTAssertTrue(r.s.model.choice.panel == .address)
        }
        XCTAssertTrue(r.net.asked.isEmpty && r.net.sockets.isEmpty && r.presented.isEmpty)
        r.question.type("192.0.2.3")
        XCTAssertTrue(r.question.note == nil, "another text")
    }

    func testAnAddressByKeysAlone() async throws {
        let r = try await opened()
        await eventually("the field has the keys") { self.hasKeys(r) }
        (r.s.window.firstResponder as? NSTextView)?.insertText("192.0.2.10", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(r.question.text, "192.0.2.10")
        try r.s.press(48, "\t")
        XCTAssertEqual((r.s.window.firstResponder as? NSView)?.accessibilityLabel(), "Cancel")
        try r.s.press(48, "\t")
        XCTAssertEqual((r.s.window.firstResponder as? NSView)?.accessibilityLabel(), "Ping")
        try r.s.press(48, "\t")
        try r.s.press(36, "\r")
        XCTAssertTrue(r.question.isLooking)
        r.advance()
        XCTAssertEqual(r.presented.map(\.title), ["Ping 192.0.2.10"])
        XCTAssertTrue(r.net.asked.isEmpty, "an address is not looked up")
        XCTAssertTrue(r.s.model.choice.panel == nil)
        await r.s.settle()
        ProcessCommand.ping.run(in: r.s.model)
        await eventually("the field has the keys") { self.hasKeys(r) }
        try r.s.press(53, "\u{1B}")
        XCTAssertTrue(r.s.model.choice.panel == nil, "Escape")
    }

    func testANameIsLookedUpOnlyAfterThePress() async throws {
        let r = try await opened("example.com")
        r.advance(30)
        XCTAssertTrue(r.net.asked.isEmpty)
        r.question.press()
        r.question.press()
        r.advance()
        XCTAssertEqual(r.net.asked, ["example.com"], "once")
        XCTAssertEqual(r.question.note, ProcessAddressQuestion.looking)
        await r.s.settle()
        XCTAssertEqual(r.s.views(ProcessPanelButtonView.self).first { $0.accessibilityLabel() == "Ping" }?.isAccessibilityEnabled(), false)
        XCTAssertTrue(r.presented.isEmpty)
        r.answer(.success([ProcessPingStage.ip("192.0.2.10"), ProcessPingStage.ip("192.0.2.11")]))
        XCTAssertEqual(r.presented.map(\.title), ["Ping example.com"])
        XCTAssertEqual(r.pings.model(ProcessPingStage.ip("192.0.2.10"))?.whom, "example.com (192.0.2.10)")
        XCTAssertTrue(r.s.model.choice.panel == nil)
        await r.s.settle()
        XCTAssertFalse(r.question.isLooking)
    }

    func testANameThatIsNotFoundAndOneThatTakesTooLong() async throws {
        let r = try await opened("nobody.example.com")
        r.question.press()
        r.advance()
        r.answer(.failure(.noSuchName))
        XCTAssertEqual(r.question.note, NetTargetError.noSuchName.sentence)
        XCTAssertEqual(r.question.text, "nobody.example.com", "to be corrected")
        r.question.press()
        r.advance(11)
        XCTAssertEqual(r.question.note, NetTargetError.tookTooLong.sentence)
        XCTAssertTrue(r.s.model.choice.panel == .address && !r.question.isLooking && r.presented.isEmpty)
    }

    func testALookupIsGivenUp() async throws {
        let r = try await opened("example.com")
        r.question.press()
        r.advance()
        r.question.cancel()
        XCTAssertTrue(r.s.model.choice.panel == .address && r.question.note == nil && !r.question.isLooking)
        XCTAssertEqual(r.question.text, "example.com")
        r.answer(.success([ProcessPingStage.ip("192.0.2.10")]))
        XCTAssertTrue(r.presented.isEmpty, "its answer comes too late")
        r.question.press()
        r.advance()
        r.question.type("example.org")
        r.answer(.success([ProcessPingStage.ip("192.0.2.10")]))
        XCTAssertTrue(r.presented.isEmpty, "the text is another one")
        r.question.cancel()
        XCTAssertTrue(r.s.model.choice.panel == nil)
        await r.s.settle()
    }

    func testTheMainWindowIsClosedMeanwhile() async throws {
        let r = try await opened("example.com"), question = r.question
        question.press()
        r.advance()
        r.s.w.window?.close()
        XCTAssertEqual(question.text, "")
        r.answer(.success([ProcessPingStage.ip("192.0.2.10")]))
        XCTAssertTrue(r.presented.isEmpty && !question.isLooking)
    }

    func testTooManyWindowsAreToldInThePanel() async throws {
        let r = try await opened()
        for n in 1...ProcessPingWindows.most { XCTAssertTrue(r.pings.open(ProcessPingStage.found("192.0.2.\(n)")) == nil) }
        r.question.type("192.0.2.99")
        r.question.press()
        r.advance()
        XCTAssertEqual(r.question.note, ProcessPingWindows.full)
        XCTAssertTrue(r.s.model.choice.panel == .address)
        XCTAssertEqual(r.pings.count, ProcessPingWindows.most)
    }

    /// The app's own lookup, with an address: that never asks the network.
    func testTheLiveLookupTakesAnAddress() async {
        var got: NetFound?
        let end = ProcessNetTools.live().lookUp(.address(ProcessPingStage.ip("192.0.2.10"))) { got = try? $0.get() }
        await eventually("answer") { got != nil }
        XCTAssertEqual(got, ProcessPingStage.found("192.0.2.10"))
        end()
    }
}

@MainActor
final class ProcessPingWindowTests: XCTestCase {
    private func stage() async throws -> ProcessPingStage { try await pingStage(self, tempDir("3180")) }

    func testNumbersPauseAndGoOn() async throws {
        let r = try await stage(), (model, _) = try r.open()
        XCTAssertEqual(model.status, "Waiting for the first answer.")
        XCTAssertEqual(model.numbers.columns.joined().map(\.text), ["\u{2013}", "\u{2013}", "\u{2013}", "0", "\u{2013}", "\u{2013}"])
        XCTAssertEqual(r.net.sockets.last?.sent.map(\.to.text), ["192.0.2.10"])
        try r.ping(after: 10)
        try r.ping(after: 20)
        XCTAssertEqual(model.graph.corner, "20.00 ms")
        XCTAssertFalse(model.graph.cornerSaysWhy)
        XCTAssertEqual(model.status, "It answers.")
        XCTAssertEqual(r.text("Pings lost", model), "0 (0%)")
        try r.ping(.none)
        XCTAssertEqual(model.graph.corner, "No answer")
        XCTAssertTrue(model.graph.cornerSaysWhy)        // #3575
        XCTAssertEqual(model.status, "No answer within a second.")
        func texts() -> [String] { model.numbers.columns.joined().map(\.text) }
        XCTAssertEqual(texts(), ["15.00 ms", "10.00 ms", "20.00 ms", "3", "1 (33.3%)", "5.00 ms"], "a lost one is in no time")

        model.turn()
        XCTAssertEqual(model.status, "Paused.")
        XCTAssertEqual(r.net.sockets.map(\.closes), [1])
        r.advance(5)
        XCTAssertEqual(r.net.sockets.map(\.sent.count), [4])
        XCTAssertEqual(r.text("Pings sent", model), "3", "the one on its way counts nowhere")
        model.turn()
        r.advance()
        try r.ping(after: 30)
        XCTAssertEqual(r.net.sockets.count, 2)
        XCTAssertFalse(model.graph.cornerSaysWhy, "a value again")
        XCTAssertEqual(texts(), ["20.00 ms", "10.00 ms", "30.00 ms", "4", "1 (25.0%)", "8.16 ms"])
        model.copy()
        defer { Pasteboard.general.clearContents() }
        XCTAssertEqual(Pasteboard.general.string(forType: .string),
                       "192.0.2.10\nAverage: 20.00 ms\nMinimum: 10.00 ms\nMaximum: 30.00 ms\nPings sent: 4\nPings lost: 1 (25.0%)\nDeviation: 8.16 ms")
    }

    func testWhoSaysUnreachableAndTheBadAnswers() async throws {
        let r = try await stage(), (model, _) = try r.open()
        try r.ping(after: 10)
        try r.ping(.unreachable(by: "192.0.2.1"))
        XCTAssertEqual(model.status, "192.0.2.1 says: The computer cannot be reached.")
        XCTAssertEqual(model.graph.corner, "Unreachable")
        XCTAssertTrue(model.graph.cornerSaysWhy)
        XCTAssertEqual(model.graph.samples.last?.lost, model.status)
        XCTAssertEqual(r.text("Pings lost", model), "1 (50.0%)")
        XCTAssertEqual(model.numbers.columns.count, 2)
        try r.ping(.other("192.0.2.7"), after: 50)
        XCTAssertEqual(model.status, "192.0.2.7 answered instead.")
        XCTAssertEqual(model.numbers.columns.last?.map(\.title), ["Other address"])
        try r.ping(.wrong, after: 60)
        XCTAssertEqual(model.graph.samples.last?.note, "The answer did not bring back what was sent.")
        XCTAssertTrue(model.graph.samples.last?.lost == nil)
        XCTAssertEqual(model.numbers.columns.last?.map(\.text), ["1", "1"])
        XCTAssertEqual(r.text("Average", model), "10.00 ms", "neither has a time that counts")
        // Without a pause they are the engine's own.
        let theirs = NetPingStatistics(model.numbers.kept)
        XCTAssertEqual(model.numbers.average, theirs.average)
        XCTAssertEqual(model.numbers.deviation, theirs.deviation)
        XCTAssertEqual([model.numbers.sent, model.numbers.lost], [theirs.sent, theirs.lost])
    }

    func testClosedWhileAPingIsOnItsWayAndBeforeTheFirst() async throws {
        let r = try await stage(), (model, window) = try r.open()
        window.close()
        XCTAssertEqual(r.net.sockets.map(\.closes), [1])
        XCTAssertEqual(r.pings.count, 0)
        try r.ping()
        r.advance(5)
        XCTAssertEqual(r.net.sockets.map(\.sent.count), [1])
        XCTAssertEqual(model.numbers.sent, 0)
        model.start()
        r.advance(1)
        XCTAssertEqual(r.net.sockets.count, 1, "a closed one never starts again")
        // Closed before the start had its turn.
        XCTAssertTrue(r.pings.open(ProcessPingStage.found("192.0.2.10")) == nil)
        r.pings.window(ProcessPingStage.ip("192.0.2.10"))?.close()
        r.advance(5)
        XCTAssertEqual(r.net.sockets.count, 1)
    }

    func testNoSocketIsToldAndTriedAgain() async throws {
        let r = try await stage()
        r.net.refuses = EPERM
        let (model, window) = try r.open()
        XCTAssertEqual(model.state, .failed(.noSocket(EPERM)))
        XCTAssertEqual(model.status, "It has ended. macOS does not allow it: Operation not permitted.")
        r.advance(5)
        XCTAssertTrue(window === r.pings.window(ProcessPingStage.ip("192.0.2.10")))
        model.turn()
        r.advance()
        XCTAssertEqual(model.state, .failed(.noSocket(EPERM)))
        r.net.refuses = nil
        model.turn()
        r.advance()
        try r.ping()
        XCTAssertEqual(model.state, .running)
        XCTAssertEqual(r.text("Pings sent", model), "1")
    }

    func testTheSameAddressTwiceAndTwoAddresses() async throws {
        let r = try await stage(), (first, window) = try r.open(), (again, same) = try r.open("192.0.2.10", name: "example.com")
        XCTAssertTrue(first === again && window === same)
        XCTAssertTrue(r.presented.count == 2 && r.presented.allSatisfy { $0 === window })
        XCTAssertEqual(r.net.sockets.count, 1)
        let (_, other) = try r.open("192.0.2.20")
        XCTAssertEqual(r.pings.count, 2)
        window.close()
        XCTAssertEqual(r.net.sockets.map(\.closes), [1, 0])
        try r.ping()
        XCTAssertEqual(r.pings.model(ProcessPingStage.ip("192.0.2.20"))?.numbers.sent, 1)
        other.close()
        XCTAssertEqual(r.net.sockets.map(\.closes), [1, 1])
    }

    /// As the other windows: it stays when the main window closes, and ends with the extension.
    func testTheOwnerGoes() async throws {
        let r = try await stage(), (model, _) = try r.open()
        r.s.w.window?.close()
        try r.ping()
        XCTAssertEqual(model.numbers.sent, 1)
        r.s.w.extLive = false
        XCTAssertEqual(r.net.sockets.map(\.closes), [1])
        XCTAssertEqual(r.pings.count, 0)
        XCTAssertTrue(r.pings.open(ProcessPingStage.found("192.0.2.10")) != nil, "off")
        r.advance(5)
        XCTAssertEqual(r.net.sockets.count, 1)
    }

    func testTheWindow() async throws {
        let r = try await stage()
        r.onTop = true
        let (_, window) = try r.open("192.0.2.10", name: "example.com")
        XCTAssertEqual(window.level, .floating)
        XCTAssertEqual(window.title, "Ping example.com")
        XCTAssertFalse(window.isRestorable, "macOS would write the title into a file")
        XCTAssertEqual(window.frameAutosaveName, "")
        AppDelegate.applyThemedWindowSizing([window], scale: 1.5)
        XCTAssertEqual(window.contentMinSize, ProcessPingWindows.contentMinSize(scale: 1.5))
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                    characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53))
        window.sendEvent(escape)
        XCTAssertEqual(r.pings.count, 0)
        XCTAssertEqual(r.net.sockets.map(\.closes), [1])
    }

    // MARK: the graph

    /// A model that is fed by hand.
    private func fed(_ outcomes: [NetPingOutcome]) -> ProcessPingModel {
        var feed: (@MainActor (NetPing.Event) -> Void)?
        let model = ProcessPingModel(ProcessPingStage.found("192.0.2.10"), ping: { _, on in feed = on; return {} }, now: { Date(timeIntervalSince1970: 1_000_000) })
        model.start()
        for (n, outcome) in outcomes.enumerated() { feed?(.ping(NetPingUpdate(number: n + 1, outcome: outcome, kept: .init(), whole: .init()))) }
        return model
    }
    private func view(_ model: ProcessPingModel) -> ProcessGraphView {
        let view = ProcessGraphView(model.graph, style: .large)
        view.look(at: 1)
        view.setFrameSize(NSSize(width: 200, height: 100))
        return view
    }

    func testTheGraphWithoutAnswersWithOneAndWithMany() throws {
        _ = ThemeStore.shared
        XCTAssertEqual(view(fed([])).accessibilityValue() as? String, "No reading yet")

        let none = fed([.lost, .unreachable(by: nil, .host), .lost]), empty = view(none).plot
        XCTAssertTrue(empty.runs.isEmpty, "never a point at 0")
        XCTAssertEqual(none.graph.edge(width: 200), "200 ms")
        let spoken = try XCTUnwrap(view(none).accessibilityValue() as? String)
        XCTAssertTrue(spoken.hasPrefix("No answer within a second., "), spoken)
        XCTAssertEqual(none.graph.samples.first?.time, Date(timeIntervalSince1970: 999_999), "when it was sent")

        let one = view(fed([.lost, .answered(ms: 10)])).plot
        XCTAssertEqual(one.runs.map(\.count), [1])
        XCTAssertGreaterThan(try XCTUnwrap(one.runs.first?.first).total, 90, "a low line")
        XCTAssertEqual(one.runs.first?.first?.x, 199, "the newest at the right")

        let many = fed((1...650).map { .answered(ms: Double($0)) })
        XCTAssertEqual(many.graph.samples.count, 600)
        XCTAssertEqual(many.graph.samples.first?.first, 51)
        XCTAssertEqual(many.graph.newest, 650)
        XCTAssertEqual(many.numbers.sent, 650)
        XCTAssertEqual(many.numbers.minimum, 51)
        XCTAssertEqual(many.graph.edge(width: 1_200), "1000 ms")
    }

    func testALossIsAMarkOfItsOwnColourOverTheFullHeight() throws {
        _ = ThemeStore.shared
        // The highest one stands to the left: its ring would lie over the foot of the mark.
        let view = view(fed([.answered(ms: 80), .answered(ms: 10), .lost, .answered(ms: 10)])), look = view.look
        XCTAssertNotEqual(look.color(.lost), look.color(.cpuUser))
        let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 200, pixelsHigh: 100, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        view.cacheDisplay(in: view.bounds, to: picture)
        func isRed(_ x: Int, _ y: Int) -> Bool { picture.colorAt(x: x, y: y).map { $0.redComponent > 0.5 && $0.redComponent > 1.5 * $0.blueComponent } ?? false }
        XCTAssertEqual([5, 50, 95].map { isRed(197, $0) }, [true, true, true])
        XCTAssertEqual([5, 50].map { isRed(194, $0) }, [false, false])
        view.set(.pointer(197))
        XCTAssertEqual(view.markView.shown?.lines.first, .init(text: "No answer within a second.", color: .lost))
        XCTAssertEqual(view.markView.shown?.lines.count, 2, "and the time")
    }

    // MARK: look

    func testItFitsAtEachSize() async throws {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        let model = fed([]), full = fed([.otherAddress(ProcessPingStage.ip("192.0.2.7"), ms: 1), .wrongContent(ms: 1), .answered(ms: 999.99), .lost])
        for size in [0.85, 1, 1.45] as [CGFloat] {
            ThemeRuntime.scale = size
            let room = ProcessPingWindows.contentMinSize(scale: size).width
            let bar = NSHostingView(rootView: ProcessPingBar(model: model).environment(\._accessibilityReduceMotion, true)).fittingSize.width
            XCTAssertLessThan(bar + 1, room)
            let font = NSFont.systemFont(ofSize: 11 * size)
            func width(_ text: String) -> CGFloat { NSAttributedString(string: text, attributes: [.font: font]).size().width.rounded(.up) }
            let column = (room - 40 * size - 24 * size) / 3
            XCTAssertEqual(full.numbers.columns.count, 3)
            for (n, lines) in full.numbers.columns.enumerated() {
                let title = (n == 2 ? 88 : 62) * size
                for line in lines { XCTAssertLessThan(width(line.title + ":") + 1, title, line.title) }
                // A field has two points free on each side.
                XCTAssertLessThan(width(n == 1 ? "9,999 (99.9%)" : n == 0 ? "999.99 ms" : "9,999") + 5, column - title - 6 * size)
            }
        }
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
            func take(_ window: NSWindow, _ name: String) async throws {
                window.contentView?.appearance = NSApp?.appearance
                await ServiceStage.settle(window)
                try ProcessToolbarTests.picture(try XCTUnwrap(window.contentView), to: dir.appendingPathComponent("look-\(isDark ? "dark" : "light")-\(name).png"))
            }
            for (name, isSmall) in [("even", false), ("losses", false), ("losses-small", true), ("unreachable", false), ("even-small", true)] {
                let r = try await stage(), (_, window) = try r.open("192.0.2.10", name: "example.com")
                if isSmall { window.setContentSize(window.contentMinSize) }
                for n in 0..<(isSmall ? 90 : 240) {
                    let ms = 11 + Double((n * 7) % 5) + (n % 37 == 0 ? 25 : 0)
                    switch name {
                    case "unreachable" where n > 150: try r.ping(.unreachable(by: "192.0.2.1"))
                    case "losses" where n % 29 == 4 || (100...106).contains(n), "losses-small" where n % 19 == 4: try r.ping(.none)
                    case "losses" where n == 60: try r.ping(.other("192.0.2.7"), after: 80)
                    default: try r.ping(after: ms)
                    }
                }
                try await take(window, name)
                r.done()
            }
            for (name, typed) in [("panel", nil), ("panel-wrong", "not a name")] as [(String, String?)] {
                let r = try await stage()
                ProcessCommand.ping.run(in: r.s.model)
                if let typed { r.question.type(typed); r.question.press() }
                await r.s.settle()
                try await take(r.s.window, name)
                r.done()
            }
        }
    }
}
