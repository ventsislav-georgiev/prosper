import Foundation
import ProcessHelperCore
@testable import ProcessHelperService
import XCTest

/// #3201: the app's end of the wire. The helper is a fake, or an anonymous listener in this process; nothing is started.
@MainActor
final class ProcessHelperClientTests: XCTestCase {
    /// The other end of every connection the client makes.
    private final class Wire: @unchecked Sendable {
        private let lock = NSLock()
        private var _isOn = true, _made = 0, _closed = 0
        private var _sent: [(call: HelperCall, reply: HelperLine.Reply)] = [], _lost: [@Sendable () -> Void] = []

        var isOn: Bool { get { lock.withLock { _isOn } } set { lock.withLock { _isOn = newValue } } }
        var made: Int { lock.withLock { _made } }
        var closed: Int { lock.withLock { _closed } }
        var sent: [HelperCall] { lock.withLock { _sent.map(\.call) } }

        func reply(_ call: Int, _ data: Data?) {
            let reply = lock.withLock { call < _sent.count ? _sent[call].reply : nil }
            XCTAssertTrue(reply != nil, "call \(call) was sent")
            reply?(HelperResult.done.rawValue, data)
        }
        func lose(_ line: Int) {
            let lost = lock.withLock { line < _lost.count ? _lost[line] : nil }
            XCTAssertTrue(lost != nil, "connection \(line) was made")
            lost?()
        }

        func client(limit: Double = 60, pause: Double = 0) -> ProcessHelperClient {
            ProcessHelperClient(isOn: { self.isOn }, limit: limit, pause: pause) { lost in
                self.lock.withLock { self._made += 1; self._lost.append(lost) }
                return HelperLine(send: { call, reply in self.lock.withLock { self._sent.append((call, reply)) } },
                                  close: { self.lock.withLock { self._closed += 1 } })
            }
        }
    }

    private func frame(_ entries: [UInt8]...) -> Data {
        var frame = HelperFrame.Writer(HelperCall.Name.processNumbers.limits)
        for entry in entries { XCTAssertTrue(entry.withUnsafeBytes { frame.add($0) }) }
        return frame.data
    }

    /// Asks and waits until the call is on the wire.
    private func ask(_ client: ProcessHelperClient, _ wire: Wire, sent: Int) async -> Task<HelperReply?, Never> {
        let asked = Task { await client.ask(.processNumbers) }
        await eventually("call \(sent) is sent") { wire.sent.count >= sent }
        return asked
    }

    func testWhatAnAnswerIs() {
        let limits = HelperCall.Name.processNumbers.limits, good = frame([1, 2])
        func reply(_ result: Int32, _ data: Data?) -> HelperReply? { HelperReply(result, data, limits) }
        XCTAssertEqual(reply(HelperResult.done.rawValue, good)?.answer?.entries, [Data([1, 2])])
        XCTAssertEqual(reply(HelperResult.tooEarly.rawValue, nil)?.result, .tooEarly)
        XCTAssertTrue(reply(HelperResult.switchedOff.rawValue, good)?.answer == nil, "numbers only with done")
        XCTAssertTrue(reply(HelperResult.done.rawValue, nil) == nil)
        XCTAssertTrue(reply(HelperResult.done.rawValue, Data([1, 2, 3])) == nil)
        XCTAssertTrue(reply(HelperResult.done.rawValue, good.dropLast()) == nil)
        XCTAssertTrue(reply(.max, good) == nil)
        XCTAssertTrue(reply(-1, good) == nil)
    }

    func testWithoutAHelperNoConnectionIsMade() async {
        let wire = Wire(), client = wire.client()
        wire.isOn = false
        let answer = await client.ask(.processNumbers)
        XCTAssertTrue(answer == nil)
        XCTAssertEqual(wire.made, 0)
        client.end()
        XCTAssertEqual(wire.closed, 0)
    }

    func testOneCallAtATimeOverOneConnection() async {
        let wire = Wire(), client = wire.client()
        let first = await ask(client, wire, sent: 1), second = Task { await client.ask(.processNumbers) }
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(wire.sent.count, 1, "the second one waits its turn")
        wire.reply(0, frame([1]))
        await eventually("the second one's turn") { wire.sent.count == 2 }
        // The first call answers again: that is not the second one's answer.
        wire.reply(0, frame([1]))
        wire.reply(1, frame([2]))
        let answers = [await first.value, await second.value]
        XCTAssertEqual(answers.map { $0?.answer?.entries }, [[Data([1])], [Data([2])]])
        XCTAssertEqual(wire.made, 1)
        XCTAssertEqual(wire.closed, 0)
    }

    func testABadFrameIsNoAnswerAndTheNextCallWorks() async {
        let wire = Wire(), client = wire.client()
        let first = await ask(client, wire, sent: 1)
        wire.reply(0, Data(repeating: 0xFF, count: 40))
        let none = await first.value
        XCTAssertTrue(none == nil)
        let second = await ask(client, wire, sent: 2)
        wire.reply(1, frame([2]))
        let answer = await second.value
        XCTAssertEqual(answer?.result, .done)
    }

    func testALateReplyIsDroppedAndTheNextCallWorks() async {
        let wire = Wire(), client = wire.client(limit: 0.3)
        let first = await ask(client, wire, sent: 1)
        let none = await first.value
        XCTAssertTrue(none == nil)
        XCTAssertEqual(wire.closed, 1, "a connection that is too slow ends")

        let patient = Wire(), other = patient.client()
        let early = await ask(other, patient, sent: 1)
        patient.lose(0)
        let given = await early.value
        XCTAssertTrue(given == nil)
        let next = await ask(other, patient, sent: 2)
        patient.reply(0, frame([1]))                // the call that was given up
        try? await Task.sleep(for: .milliseconds(60))
        patient.reply(1, frame([2]))
        let answer = await next.value
        XCTAssertEqual(answer?.answer?.entries, [Data([2])])
        XCTAssertEqual(patient.made, 2)
    }

    func testTheUsualTimes() {
        XCTAssertEqual(ProcessHelperClient.usualLimit, 5)
        XCTAssertEqual(ProcessHelperClient.usualPause, 3)
    }

    /// The helper ends during a call: no answer at once, and no second connection before its time.
    func testALostConnectionIsNotMadeAgainAtOnce() async {
        let wire = Wire(), client = wire.client(pause: 3_600)
        let first = await ask(client, wire, sent: 1)
        wire.lose(0)
        wire.lose(0)
        let none = await first.value
        XCTAssertTrue(none == nil)
        for _ in 0..<3 {
            let next = await client.ask(.processNumbers)
            XCTAssertTrue(next == nil)
        }
        XCTAssertEqual(wire.made, 1)
        XCTAssertEqual(wire.closed, 1)
    }

    /// An old connection that says again that it is gone does not end the new one.
    func testANewConnectionAfterALostOne() async {
        let wire = Wire(), client = wire.client()
        let first = await ask(client, wire, sent: 1)
        wire.lose(0)
        _ = await first.value
        let second = await ask(client, wire, sent: 2)
        wire.lose(0)
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(wire.closed, 1)
        wire.reply(1, frame([2]))
        let answer = await second.value
        XCTAssertEqual(answer?.result, .done)
        XCTAssertEqual(wire.made, 2)
    }

    func testTheEndDuringACall() async {
        let wire = Wire(), client = wire.client()
        let running = await ask(client, wire, sent: 1), waiting = Task { await client.ask(.processNumbers) }
        try? await Task.sleep(for: .milliseconds(60))
        wire.isOn = false
        client.end()
        XCTAssertEqual(wire.closed, 1, "closed when `end` comes back")
        client.end()
        wire.reply(0, frame([1]))
        let answers = [await running.value, await waiting.value]
        XCTAssertTrue(answers.allSatisfy { $0 == nil })
        XCTAssertEqual(wire.sent.count, 1)
        XCTAssertEqual(wire.closed, 1)
        // On again: the same client asks again.
        wire.isOn = true
        let next = await ask(client, wire, sent: 2)
        wire.reply(1, frame([2]))
        let answer = await next.value
        XCTAssertEqual(answer?.result, .done)
    }

    func testItsOwnerIsGoneDuringACall() async {
        let wire = Wire()
        var client: ProcessHelperClient? = wire.client(limit: 0.3)
        weak var left = client
        let asked = Task { [client] in await client?.ask(.processNumbers) }
        await eventually("sent") { wire.sent.count == 1 }
        client = nil
        let answer = await asked.value
        XCTAssertTrue(answer == nil)
        await eventually("the client is gone") { left == nil }
        XCTAssertEqual(wire.closed, 1)
        wire.reply(0, frame([1]))
    }

    /// Nobody calls; the client is dropped with its connection open.
    func testItsOwnerIsGoneBetweenCalls() async {
        let wire = Wire()
        var client: ProcessHelperClient? = wire.client()
        let asked = Task { [client] in await client?.ask(.processNumbers) }
        await eventually("sent") { wire.sent.count == 1 }
        wire.reply(0, frame([1]))
        _ = await asked.value
        XCTAssertEqual(wire.closed, 0)
        client = nil
        await eventually("closed") { wire.closed == 1 }
    }

    // MARK: through XPC, in this process

    private final class Far: NSObject, ProcessHelperProtocol, NSXPCListenerDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [Data], asked: [[UInt64]] = [], connections: [NSXPCConnection] = []
        init(_ answers: [Data]) { self.answers = answers }

        var calls: [[UInt64]] { lock.withLock { asked } }
        func hangUp() { lock.withLock { connections }.forEach { $0.invalidate() } }

        func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
            connection.exportedInterface = NSXPCInterface(with: ProcessHelperProtocol.self)
            connection.exportedObject = self
            lock.withLock { connections.append(connection) }
            connection.resume()
            return true
        }
        func helperInfo(reply: @escaping @Sendable (Int32, UInt32) -> Void) { reply(1, 1) }
        /// Without an answer left it keeps silent.
        func ask(groups: UInt32, number: UInt32, count: UInt32, first: UInt64, second: UInt64, third: UInt64, fourth: UInt64,
                 reply: @escaping @Sendable (Int32, Data?) -> Void) {
            let answer = lock.withLock {
                asked.append([UInt64(groups), UInt64(number), UInt64(count), first, second, third, fourth])
                return answers.isEmpty ? nil : answers.removeFirst()
            }
            if let answer { reply(HelperResult.done.rawValue, answer) }
        }
    }

    func testThroughXPC() async {
        let far = Far([frame([7, 8])]), listener = NSXPCListener.anonymous()
        listener.delegate = far
        listener.resume()
        defer { listener.invalidate() }
        let door = listener.endpoint
        let client = ProcessHelperClient(isOn: { true }, limit: 20, pause: 0) { HelperLine.over(NSXPCConnection(listenerEndpoint: door), $0) }
        let answer = await client.ask(.processNumbers)
        XCTAssertEqual(answer?.answer?.entries, [Data([7, 8])])
        let ref = ProcessRef(pid: 70, uniqueID: 9, pidVersion: 3)
        let silent = Task { await client.ask(.threads(ref)) }
        await eventually("the second call is there") { far.calls.count == 2 }
        XCTAssertEqual(far.calls, [[1, 1, 0, 0, 0, 0, 0], [1, UInt64(HelperCall.Name.threads.rawValue), 3] + HelperCall.threads(ref).values + [0]])
        let begun = Date()
        far.hangUp()
        let none = await silent.value
        XCTAssertTrue(none == nil)
        XCTAssertLessThan(Date().timeIntervalSince(begun), 10, "told by XPC, not by the time limit")
        client.end()
    }
}
