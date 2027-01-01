import Foundation
import ProcessHelperCore
@testable import ProcessHelperAppSide
import XCTest

/// #3310: the app's half of the switch. The helper and macOS' reference are fakes.
@MainActor
final class ProcessHelperSwitchClientTests: XCTestCase {
    private final class Wire: @unchecked Sendable {
        let flag: ProcessHelperFlag
        private let lock = NSLock()
        private var _made = 0, _closed = 0, _permits = 0, _freed: [UInt64] = [], _hasPermit = true
        private var _sent: [(on: Bool, form: HelperForm, reply: HelperLine.SwitchReply)] = [], _lost: [@Sendable () -> Void] = []
        @MainActor init() { flag = raisedHelperFlag() }

        var made: Int { lock.withLock { _made } }
        var closed: Int { lock.withLock { _closed } }
        var permits: Int { lock.withLock { _permits } }
        var freed: [UInt64] { lock.withLock { _freed } }
        var sent: [Bool] { lock.withLock { _sent.map(\.on) } }
        var forms: [HelperForm] { lock.withLock { _sent.map(\.form) } }
        func noPermits() { lock.withLock { _hasPermit = false } }
        func reply(_ at: Int, _ result: Int32) {
            let reply = lock.withLock { at < _sent.count ? _sent[at].reply : nil }
            XCTAssertTrue(reply != nil, "question \(at) was sent")
            reply?(result)
        }
        func reply(_ at: Int, _ result: HelperResult) { reply(at, result.rawValue) }
        func lose() {
            let lost = lock.withLock { _lost.last }
            lost?()
        }

        func client(limit: Double = 60, idle: Double = 60, personLimit: Double = 60) -> ProcessHelperClient {
            ProcessHelperClient(flag, limit: limit, pause: 0, idle: idle, personLimit: personLimit, permit: {
                self.lock.withLock { () -> HelperPermit? in
                    guard self._hasPermit else { return nil }
                    self._permits += 1
                    let number = UInt64(self._permits)
                    return HelperPermit(form: HelperForm(number, 0, 0, 0), free: { self.lock.withLock { self._freed.append(number) } })
                }
            }, connect: { lost in
                self.lock.withLock { self._made += 1; self._lost.append(lost) }
                return HelperLine(send: { _, reply in reply(HelperResult.switchedOff.rawValue, nil) }, info: { _ in },
                                  setReads: { on, form, reply in self.lock.withLock { self._sent.append((on, form, reply)) } },
                                  close: { self.lock.withLock { self._closed += 1 } })
            })
        }
    }

    /// Asks and waits until it is on the wire.
    private func turn(_ on: Bool, _ client: ProcessHelperClient, _ wire: Wire) async -> Task<HelperResult?, Never> {
        let before = wire.sent.count, asked = Task { await client.setReads(on) }
        await eventually("it is sent") { wire.sent.count == before + 1 }
        return asked
    }

    func testAnswers() async {
        let wire = Wire(), client = wire.client()
        for (at, result) in [HelperResult.done, .declined, .busy, .timeout, .notStored].enumerated() {
            let asked = await turn(true, client, wire)
            XCTAssertEqual(wire.freed.count, at, "not freed before the answer")
            wire.reply(at, result)
            wire.reply(at, .done)
            let answer = await asked.value
            XCTAssertEqual(answer, result)
        }
        XCTAssertEqual(wire.forms.map(\.first), [1, 2, 3, 4, 5], "a new one each time")
        XCTAssertEqual(wire.freed, [1, 2, 3, 4, 5])
        XCTAssertEqual(wire.made, 1)
    }

    func testANumberThatIsNoResult() async {
        let wire = Wire(), client = wire.client()
        for (at, number) in [Int32(-1), 1_000, .max].enumerated() {
            let asked = await turn(true, client, wire)
            wire.reply(at, number)
            let answer = await asked.value
            XCTAssertTrue(answer == nil, "\(number)")
        }
        XCTAssertEqual(wire.freed.count, 3)
    }

    func testOffNeedsNoReference() async {
        let wire = Wire(), client = wire.client()
        wire.noPermits()
        let asked = await turn(false, client, wire)
        wire.reply(0, .done)
        let answer = await asked.value
        XCTAssertEqual(answer, .done)
        XCTAssertEqual(wire.forms, [HelperForm(0, 0, 0, 0)])
        let none = await client.setReads(true)
        XCTAssertTrue(none == nil, "macOS made no reference")
        XCTAssertEqual(wire.sent, [false])
    }

    /// A person has longer than a read; what is given up is not sent again, and its late yes is not taken.
    func testItsOwnLimit() async {
        XCTAssertEqual(ProcessHelperClient.usualPersonLimit, 130)
        XCTAssertGreaterThan(ProcessHelperClient.usualPersonLimit * 1e9, Double(HelperQuestions.patience))
        let patient = Wire(), slow = patient.client(limit: 0.1), asked = await turn(true, slow, patient)
        try? await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(patient.closed, 0, "the limit of a read is not its own")
        patient.reply(0, .done)
        let answer = await asked.value
        XCTAssertEqual(answer, .done)

        let wire = Wire(), client = wire.client(personLimit: 0.2), late = await turn(true, client, wire)
        let none = await late.value
        XCTAssertTrue(none == nil)
        XCTAssertEqual(wire.closed, 1, "so the helper drops a later yes")
        wire.reply(0, .done)
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(wire.sent, [true])
        XCTAssertEqual(wire.freed, [1])
    }

    func testOffHasTheUsualLimit() async {
        let wire = Wire(), client = wire.client(limit: 0.2, personLimit: 60), asked = await turn(false, client, wire)
        let answer = await asked.value
        XCTAssertTrue(answer == nil)
        XCTAssertEqual(wire.closed, 1)
    }

    func testTheConnectionIsLost() async {
        let wire = Wire(), client = wire.client(), asked = await turn(true, client, wire)
        wire.lose()
        let answer = await asked.value
        XCTAssertTrue(answer == nil, "no answer is not a no")
        XCTAssertEqual(wire.freed, [1])
        XCTAssertEqual(wire.sent, [true], "not sent again")
    }

    func testTheFlagGoesOffMeanwhile() async {
        let wire = Wire(), client = wire.client(), asked = await turn(true, client, wire)
        wire.flag.set(false)
        let answer = await asked.value, next = await client.setReads(true), off = await client.setReads(false)
        XCTAssertTrue(answer == nil && next == nil && off == nil)
        XCTAssertEqual([wire.closed, wire.made, wire.permits], [1, 1, 1])
        XCTAssertEqual(wire.freed, [1])
    }

    /// Off and the reads do not wait for the person.
    func testOffWhileOnWaits() async {
        let wire = Wire(), client = wire.client(), on = await turn(true, client, wire)
        let read = await client.ask(.processNumbers)
        XCTAssertEqual(read?.result, .switchedOff)
        let off = await turn(false, client, wire)
        wire.reply(1, .done)
        wire.reply(0, .switchedOff)
        let answers = [await off.value, await on.value]
        XCTAssertEqual(answers, [.done, .switchedOff])
        XCTAssertEqual(wire.made, 1)
    }

    func testTheIdleTimeWaitsForThePerson() async {
        let wire = Wire(), client = wire.client(idle: 0.2), asked = await turn(true, client, wire)
        _ = await client.ask(.processNumbers)
        try? await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(wire.closed, 0)
        wire.reply(0, .done)
        let answer = await asked.value
        XCTAssertEqual(answer, .done)
        await eventually("closed after it") { wire.closed == 1 }
    }

    /// The window is gone, and with it the client.
    func testItsOwnerIsGone() async {
        let wire = Wire()
        var client: ProcessHelperClient? = wire.client(personLimit: 0.3)
        weak var left = client
        let asked = Task { [client] in await client?.setReads(true) }
        await eventually("sent") { wire.sent.count == 1 }
        client = nil
        let answer = await asked.value
        XCTAssertTrue(answer == nil)
        await eventually("the client is gone") { left == nil }
        XCTAssertEqual(wire.closed, 1)
        XCTAssertEqual(wire.freed, [1])
    }

    // MARK: through XPC, in this process

    private final class Far: NSObject, ProcessHelperProtocol, NSXPCListenerDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [(Bool, HelperForm)] = []
        var calls: [(Bool, HelperForm)] { lock.withLock { asked } }

        func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
            connection.exportedInterface = NSXPCInterface(with: ProcessHelperProtocol.self)
            connection.exportedObject = self
            connection.resume()
            return true
        }
        func helperInfo(reply: @escaping @Sendable (Int32, UInt32) -> Void) {}
        func ask(groups: UInt32, number: UInt32, count: UInt32, first: UInt64, second: UInt64, third: UInt64, fourth: UInt64,
                 reply: @escaping @Sendable (Int32, Data?) -> Void) {}
        func act(groups: UInt32, number: UInt32, count: UInt32, first: UInt64, second: UInt64, third: UInt64, fourth: UInt64, fifth: UInt64,
                 reply: @escaping @Sendable (Int32, Data?) -> Void) {}
        func setReads(on: Bool, first: UInt64, second: UInt64, third: UInt64, fourth: UInt64, reply: @escaping @Sendable (Int32) -> Void) {
            lock.withLock { asked.append((on, HelperForm(first, second, third, fourth))) }
            reply(HelperResult.declined.rawValue)
        }
    }

    func testTheBytesArriveInTheirOrder() async throws {
        let far = Far(), listener = NSXPCListener.anonymous(), form = try countingHelperForm(), requirement = try ownCodeRequirement()
        listener.delegate = far
        listener.resume()
        defer { listener.invalidate() }
        let door = listener.endpoint
        let client = ProcessHelperClient(raisedHelperFlag(), pause: 0, permit: { HelperPermit(form: form, free: {}) }, connect: {
            HelperLine.over(NSXPCConnection(listenerEndpoint: door), requirement, $0)
        })
        let answer = await client.setReads(true)
        XCTAssertEqual(answer, .declined)
        XCTAssertEqual(far.calls.map(\.0), [true])
        XCTAssertEqual(far.calls.map(\.1), [form])
        client.end()
    }
}
