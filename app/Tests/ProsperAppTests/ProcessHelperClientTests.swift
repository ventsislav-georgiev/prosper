import Foundation
import ProcessHelperCore
@testable import ProcessHelperAppSide
import Security
import XCTest

/// What this test program is signed as.
func ownCodeRequirement() throws -> String {
    var code: SecCode?, still: SecStaticCode?, requirement: SecRequirement?, text: CFString?
    XCTAssertEqual(SecCodeCopySelf([], &code), errSecSuccess)
    XCTAssertEqual(SecCodeCopyStaticCode(try XCTUnwrap(code), [], &still), errSecSuccess)
    XCTAssertEqual(SecCodeCopyDesignatedRequirement(try XCTUnwrap(still), [], &requirement), errSecSuccess)
    XCTAssertEqual(SecRequirementCopyString(try XCTUnwrap(requirement), [], &text), errSecSuccess)
    return try XCTUnwrap(text) as String
}

/// #3305: there is a helper to ask.
@MainActor func raisedHelperFlag() -> ProcessHelperFlag {
    let flag = ProcessHelperFlag()
    flag.set(true)
    return flag
}

/// #3201, #3305: the app's end of the wire. The helper is a fake, or an anonymous listener in this process; nothing is started.
@MainActor
final class ProcessHelperClientTests: XCTestCase {
    /// The other end of every connection the client makes.
    private final class Wire: @unchecked Sendable {
        let flag: ProcessHelperFlag
        private let lock = NSLock()
        private var _made = 0, _closed = 0, _always: Data?, _connecting: (@Sendable (_ lost: @Sendable () -> Void) -> Void)?
        private var _sent: [(call: HelperCall, reply: HelperLine.Reply)] = [], _lost: [@Sendable () -> Void] = [], _infos: [HelperLine.InfoReply] = []

        @MainActor init() { flag = raisedHelperFlag() }

        /// Every call is answered with this at once.
        var always: Data? { get { lock.withLock { _always } } set { lock.withLock { _always = newValue } } }
        /// Runs while a connection is made.
        var connecting: (@Sendable (_ lost: @Sendable () -> Void) -> Void)? {
            get { lock.withLock { _connecting } }
            set { lock.withLock { _connecting = newValue } }
        }
        var infos: Int { lock.withLock { _infos.count } }
        func tell(_ info: Int, _ version: Int32, _ groups: UInt32) {
            let reply = lock.withLock { info < _infos.count ? _infos[info] : nil }
            XCTAssertTrue(reply != nil, "question \(info) was sent")
            reply?(version, groups)
        }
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

        func client(limit: Double = 60, pause: Double = 0, idle: Double = 60) -> ProcessHelperClient {
            ProcessHelperClient(flag, limit: limit, pause: pause, idle: idle) { lost in
                self.lock.withLock { self._made += 1; self._lost.append(lost) }
                self.connecting?(lost)
                return HelperLine(send: { call, reply in
                    self.lock.withLock { self._sent.append((call, reply)) }
                    if let always = self.always { reply(HelperResult.done.rawValue, always) }
                }, info: { reply in self.lock.withLock { self._infos.append(reply) } }, setReads: { _, _, _ in }, close: { self.lock.withLock { self._closed += 1 } })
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
        wire.flag.set(false)
        let answer = await client.ask(.processNumbers), info = await client.info()
        XCTAssertTrue(answer == nil)
        XCTAssertTrue(info == nil)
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
        XCTAssertEqual(ProcessHelperClient.usualIdle, 60)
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
        client.end()
        XCTAssertEqual(wire.closed, 1, "closed when `end` comes back")
        client.end()
        wire.reply(0, frame([1]))
        let answers = [await running.value, await waiting.value]
        XCTAssertTrue(answers.allSatisfy { $0 == nil })
        XCTAssertEqual(wire.sent.count, 1)
        XCTAssertEqual(wire.closed, 1)
        // The same client asks again.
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

    // MARK: #3305: off, idle, version

    func testOffEndsTheConnectionAndAnswersThoseWhoWait() async {
        let wire = Wire(), client = wire.client()
        let running = await ask(client, wire, sent: 1), waiting = Task { await client.ask(.processNumbers) }
        try? await Task.sleep(for: .milliseconds(60))
        wire.flag.set(false)
        XCTAssertEqual(wire.closed, 1, "closed when `set` comes back")
        XCTAssertFalse(client.isOn)
        wire.flag.set(false)
        wire.reply(0, frame([1]))
        client.end()                                // both answered now, also where the flag did not do it
        let answers = [await running.value, await waiting.value]
        XCTAssertTrue(answers.allSatisfy { $0 == nil })
        XCTAssertEqual(wire.sent.count, 1)
        XCTAssertEqual(wire.closed, 1)
        wire.flag.set(true)
        XCTAssertEqual(wire.made, 1, "only a call connects")
        let next = await ask(client, wire, sent: 2)
        wire.reply(1, frame([2]))
        let answer = await next.value
        XCTAssertEqual(answer?.result, .done)
    }

    func testOffWhileItConnects() async {
        let wire = Wire(), client = wire.client(), go = DispatchSemaphore(value: 0)
        wire.connecting = { _ in _ = go.wait(timeout: .now() + 10) }
        let asked = Task { await client.ask(.processNumbers) }
        await eventually("it connects") { wire.made == 1 }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { go.signal() }
        wire.flag.set(false)
        XCTAssertEqual(wire.closed, 1)
        client.end()
        let answer = await asked.value
        XCTAssertTrue(answer == nil)
    }

    /// The helper goes away as soon as there is a connection: no answer, none within the pause, one after it.
    func testTheHelperGoesAwayAtOnce() async {
        let wire = Wire(), client = wire.client(pause: 4)
        wire.connecting = { lost in lost() }
        let first = await client.ask(.processNumbers)
        XCTAssertTrue(first == nil)
        XCTAssertEqual(wire.closed, 1)
        wire.connecting = nil
        wire.always = frame([1])
        let within = await client.ask(.processNumbers)
        XCTAssertTrue(within == nil)
        XCTAssertEqual(wire.made, 1)
        try? await Task.sleep(for: .seconds(4))
        let after = await client.ask(.processNumbers)
        XCTAssertEqual(after?.result, .done)
        XCTAssertEqual(wire.made, 2)
    }

    /// Closed without a call for a while; the pause is not for this one, so whoever asks next is answered.
    func testAnUnusedConnectionIsClosedAndTheNextCallsAreAnswered() async {
        let wire = Wire(), client = wire.client(pause: 3_600, idle: 0.1)
        wire.always = frame([1])
        for round in 1...2 {
            let first = await client.ask(.processNumbers), second = await client.ask(.processNumbers)
            XCTAssertEqual([first?.result, second?.result], [.done, .done], "round \(round)")
            await eventually("closed, round \(round)") { wire.closed >= round && wire.closed == wire.made }
        }
        XCTAssertGreaterThanOrEqual(wire.made, 2)
    }

    /// The time runs from the last call: that of an earlier one does nothing to a call that runs, or to its connection.
    func testAnOldIdleTimeLeavesARunningCallAlone() async {
        let wire = Wire(), client = wire.client(idle: 0.3)
        let first = await ask(client, wire, sent: 1)
        wire.reply(0, frame([1]))
        _ = await first.value
        let second = await ask(client, wire, sent: 2)
        try? await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(wire.closed, wire.made - 1, "the connection of the running call is open")
        wire.reply(1, frame([2]))
        let answer = await second.value
        XCTAssertEqual(answer?.answer?.entries, [Data([2])])
    }

    /// Calls that come just before, just after and as the time ends.
    func testACallAsTheIdleTimeEnds() async {
        let wire = Wire(), client = wire.client(pause: 3_600, idle: 0.01)
        wire.always = frame([1])
        var missed = 0
        for round in 0..<150 {
            if await client.ask(.processNumbers) == nil { missed += 1 }
            try? await Task.sleep(for: .microseconds(8_000 + round * 30))
        }
        XCTAssertEqual(missed, 0)
        XCTAssertGreaterThan(wire.made, 1, "control: it was closed in between")
    }

    func testTheEndDuringTheIdleTime() async {
        let wire = Wire(), client = wire.client(idle: 0.2)
        wire.always = frame([1])
        _ = await client.ask(.processNumbers)
        client.end()
        XCTAssertEqual(wire.closed, 1)
        try? await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(wire.closed, 1, "nothing left to close")
        let next = await client.ask(.processNumbers)
        XCTAssertEqual(next?.result, .done)
        XCTAssertEqual(wire.made, 2)
    }

    /// The idle time and the limit are both out; neither keeps the client.
    func testNoTimeKeepsTheClient() async {
        let wire = Wire()
        wire.always = frame([1])
        var client: ProcessHelperClient? = wire.client(limit: 3_600, idle: 3_600)
        weak var left = client
        let asked = Task { [client] in await client?.ask(.processNumbers) }
        _ = await asked.value
        client = nil
        await eventually("the client is gone") { left == nil }
        XCTAssertEqual(wire.closed, 1)
        wire.flag.set(false)
        XCTAssertEqual(wire.closed, 1)
    }

    func testTheVersionWaitsItsTurn() async {
        let wire = Wire(), client = wire.client()
        let call = await ask(client, wire, sent: 1), asked = Task { await client.info() }
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(wire.infos, 0, "a call is running")
        wire.reply(0, frame([1]))
        await eventually("its turn") { wire.infos == 1 }
        let last = Task { await client.ask(.processNumbers) }
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(wire.sent.count, 1, "the version is asked")
        wire.tell(0, 3, 5)
        let info = await asked.value, first = await call.value
        XCTAssertEqual(info, HelperInfo(version: 3, groups: 5))
        XCTAssertEqual(first?.answer?.entries, [Data([1])])
        await eventually("the next call") { wire.sent.count == 2 }
        wire.tell(0, 3, 5)                          // once more: that is not the call's answer
        wire.reply(1, frame([2]))
        let answer = await last.value
        XCTAssertEqual(answer?.answer?.entries, [Data([2])])
        XCTAssertEqual(wire.made, 1)
    }

    func testAVersionThatIsNeverTold() async {
        let wire = Wire(), client = wire.client(limit: 0.3)
        let info = await client.info()
        XCTAssertTrue(info == nil)
        XCTAssertEqual([wire.infos, wire.closed], [1, 1])
        wire.always = frame([1])
        wire.tell(0, 1, 1)
        let next = await client.ask(.processNumbers)
        XCTAssertEqual(next?.result, .done)
        XCTAssertEqual(wire.made, 2)
    }

    /// The number and the values of a call, as the windows give them; none that is no call is sent.
    func testNumbersThatAreNoCall() async {
        let wire = Wire(), client = wire.client()
        wire.always = frame([1])
        let ref = ProcessRef(pid: 70, uniqueID: 9, pidVersion: 3)
        for (number, values) in [(99, []), (6, [70, 9]), (1, [1])] as [(UInt32, [UInt64])] {
            let answer = await client.ask(number: number, values: values)
            XCTAssertTrue(answer == nil)
        }
        XCTAssertEqual(wire.made, 0)
        let answer = await client.ask(number: 6, values: [70, 9, 3])
        XCTAssertEqual(answer?.result, .done)
        XCTAssertEqual(wire.sent, [.threads(ref)])
    }

    // MARK: whose signature

    func testTheHelpersSignature() {
        var compiled: SecRequirement?
        for text in [ProcessHelperSignature.helper, ProcessHelperSignature.app] {
            XCTAssertEqual(SecRequirementCreateWithString(text as CFString, [], &compiled), errSecSuccess)
        }
        XCTAssertEqual(ProcessHelperSignature.helper, #"identifier "eu.illegible.prosper.processhelper" and anchor apple generic"#
            + " and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
            + #" and certificate leaf[subject.OU] = "V5XV3994L8""#)
    }

    /// A helper that is not ours tells what it likes; nothing of it arrives. testThroughXPC has the same with the right one.
    func testAStrangersAnswerIsNotTaken() async {
        let far = Far([frame([7, 8]), frame([7, 8])]), listener = NSXPCListener.anonymous()
        listener.delegate = far
        listener.resume()
        defer { listener.invalidate() }
        let door = listener.endpoint
        let client = ProcessHelperClient(raisedHelperFlag(), limit: 20, pause: 0) {
            HelperLine.over(NSXPCConnection(listenerEndpoint: door), ProcessHelperSignature.helper, $0)
        }
        let begun = Date(), answer = await client.ask(.processNumbers), info = await client.info()
        XCTAssertTrue(answer == nil)
        XCTAssertTrue(info == nil)
        XCTAssertLessThan(Date().timeIntervalSince(begun), 10, "told by macOS, not by the time limit")
        client.end()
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
        func act(groups: UInt32, number: UInt32, count: UInt32, first: UInt64, second: UInt64, third: UInt64, fourth: UInt64, fifth: UInt64,
                 reply: @escaping @Sendable (Int32, Data?) -> Void) {}
        func setReads(on: Bool, first: UInt64, second: UInt64, third: UInt64, fourth: UInt64, reply: @escaping @Sendable (Int32) -> Void) {}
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

    func testThroughXPC() async throws {
        let far = Far([frame([7, 8])]), listener = NSXPCListener.anonymous()
        listener.delegate = far
        listener.resume()
        defer { listener.invalidate() }
        let door = listener.endpoint
        let requirement = try ownCodeRequirement()
        let client = ProcessHelperClient(raisedHelperFlag(), limit: 20, pause: 0) { HelperLine.over(NSXPCConnection(listenerEndpoint: door), requirement, $0) }
        let answer = await client.ask(.processNumbers)
        XCTAssertEqual(answer?.answer?.entries, [Data([7, 8])])
        let info = await client.info()
        XCTAssertEqual(info, HelperInfo(version: 1, groups: 1))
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
