import Dispatch
import Foundation
import ProcessHelperCore

/// #3201: the app's end of the wire to the root helper, the only one. Nothing in the app makes one before #3202.
package struct HelperReply: Sendable, Equatable {
    package let result: HelperResult
    /// Only with `.done`.
    package let answer: HelperFrame.Answer?

    /// Every byte may be wrong. nil: a number that is no result, or `.done` without a whole frame: no answer.
    init?(_ number: Int32, _ data: Data?, _ limits: HelperLimits) {
        guard let result = HelperResult(rawValue: number) else { return nil }
        guard result == .done else {
            (self.result, answer) = (result, nil)
            return
        }
        guard let data, let frame = HelperFrame.read(data, limits) else { return nil }
        (self.result, answer) = (result, frame)
    }
}

/// #3305: what the helper says of itself, unchecked: any two numbers. `groups`: bits, as HelperCall.reads.
package struct HelperInfo: Sendable, Equatable {
    package let version: Int32, groups: UInt32
}

/// One connection. A test gives its own.
struct HelperLine: Sendable {
    typealias Reply = @Sendable (Int32, Data?) -> Void
    typealias InfoReply = @Sendable (Int32, UInt32) -> Void
    /// `lost`: may come at any time and more than once.
    typealias Connect = @Sendable (_ lost: @escaping @Sendable () -> Void) -> HelperLine

    var send: @Sendable (HelperCall, @escaping Reply) -> Void
    var info: @Sendable (@escaping InfoReply) -> Void
    var close: @Sendable () -> Void

    @Sendable static func toHelper(_ lost: @escaping @Sendable () -> Void) -> HelperLine {
        over(NSXPCConnection(machServiceName: ProcessHelper.label, options: .privileged), ProcessHelperSignature.helper, lost)
    }

    /// `requirement`: the signature the other side must have. macOS ends the connection at the first message of one that has
    /// not, so none of its answers arrives here.
    static func over(_ made: NSXPCConnection, _ requirement: String, _ lost: @escaping @Sendable () -> Void) -> HelperLine {
        nonisolated(unsafe) let connection = made       // its calls are thread-safe; it is set up here, before anyone else has it
        connection.remoteObjectInterface = NSXPCInterface(with: ProcessHelperProtocol.self)
        connection.interruptionHandler = lost
        connection.invalidationHandler = lost
        connection.setCodeSigningRequirement(requirement)
        connection.resume()
        let helper: @Sendable () -> ProcessHelperProtocol? = {
            connection.remoteObjectProxyWithErrorHandler({ _ in lost() }) as? ProcessHelperProtocol
        }
        return HelperLine(send: { call, reply in
            guard let helper = helper() else { return lost() }
            let given = call.values, values = given + [0, 0, 0, 0]
            helper.ask(groups: HelperCall.reads, number: call.name.rawValue, count: UInt32(given.count),
                       first: values[0], second: values[1], third: values[2], fourth: values[3], reply: reply)
        }, info: { reply in
            guard let helper = helper() else { return lost() }
            helper.helperInfo(reply: reply)
        }, close: { connection.invalidate() })
    }
}

/// #3201: holds at most one connection and asks one call at a time; the next ones wait their turn. Each call is answered exactly
/// once. Everything mutable only on `queue`.
package final class ProcessHelperClient: @unchecked Sendable {
    /// Seconds. A later answer is dropped.
    package static let usualLimit = 5.0
    /// Seconds between two connections, for a helper that fails.
    package static let usualPause = 3.0
    /// #3305: seconds after the last call; then the connection is closed, and the helper can end.
    package static let usualIdle = 60.0

    private enum Question { case call(HelperCall), info }
    private enum Told { case reply(HelperReply), info(HelperInfo) }
    private typealias Waiting = CheckedContinuation<Told?, Never>
    private let queue = DispatchQueue(label: "eu.illegible.prosper.processhelper.client")
    private let flag: ProcessHelperFlag
    private let connect: HelperLine.Connect
    private let limit: Double, pause: Double, idle: Double

    private var line: HelperLine?
    /// Of the connection and of the call: what belongs to an older one is not listened to.
    private var lineNumber: UInt64 = 0, callNumber: UInt64 = 0
    private var connectedAt: DispatchTime?
    private var running: Waiting?
    private var calls: [(Question, Waiting)] = []

    /// `flag`: looked at before every call. Setting it to off ends the connection.
    package convenience init(_ flag: ProcessHelperFlag) { self.init(flag, connect: HelperLine.toHelper) }

    init(_ flag: ProcessHelperFlag, limit: Double = usualLimit, pause: Double = usualPause, idle: Double = usualIdle,
         connect: @escaping HelperLine.Connect) {
        (self.flag, self.limit, self.pause, self.idle, self.connect) = (flag, limit, pause, idle, connect)
        flag.whenOff { [weak self] in self?.end() }
    }

    deinit { stop() }

    package var isOn: Bool { flag.isOn }

    /// nil: no helper, or no answer from it that can be used.
    package func ask(_ call: HelperCall) async -> HelperReply? {
        guard case .reply(let reply)? = await told(.call(call)) else { return nil }
        return reply
    }

    /// The same with the numbers of a call. nil also when they are none.
    package func ask(number: UInt32, values: [UInt64]) async -> HelperReply? {
        guard let call = HelperCall(groups: HelperCall.reads, number: number, values: values) else { return nil }
        return await ask(call)
    }

    /// #3305: the helper's version and groups; it tells them with its switch off too. nil as with `ask`.
    package func info() async -> HelperInfo? {
        guard case .info(let info)? = await told(.info) else { return nil }
        return info
    }

    private func told(_ question: Question) async -> Told? {
        await withCheckedContinuation { waiting in
            queue.async { [self] in
                calls.append((question, waiting))
                next()
            }
        }
    }

    /// Closes the connection now; whoever waits gets nil. A later call connects anew, if the flag is on then. Never on `queue`.
    package func end() { queue.sync { stop() } }

    private func stop() {
        line?.close()
        line = nil
        let waiting = [running].compactMap { $0 } + calls.map(\.1)
        (running, calls) = (nil, [])
        for one in waiting { one.resume(returning: nil) }
    }

    private func next() {
        guard running == nil, !calls.isEmpty else { return }
        guard flag.isOn, let line = line ?? connected() else { return stop() }
        let (question, waiting) = calls.removeFirst()
        running = waiting
        callNumber += 1
        let number = callNumber
        let take: @Sendable (Told?) -> Void = { [weak self] told in
            self?.queue.async { [weak self] in self?.finish(number, told) }
        }
        switch question {
        case .call(let call): line.send(call) { result, data in take(HelperReply(result, data, call.name.limits).map(Told.reply)) }
        case .info: line.info { version, groups in take(.info(HelperInfo(version: version, groups: groups))) }
        }
        queue.asyncAfter(deadline: .now() + limit) { [weak self] in self?.late(number) }
    }

    /// nil: the last one was made a moment ago.
    private func connected() -> HelperLine? {
        let now = DispatchTime.now()
        if let connectedAt, now < connectedAt + pause { return nil }
        connectedAt = now
        lineNumber += 1
        let number = lineNumber
        line = connect { [weak self] in self?.queue.async { [weak self] in self?.lost(number) } }
        return line
    }

    /// The first answer of the running call counts; one that was given up, or a second one, does not.
    private func finish(_ number: UInt64, _ told: Told?) {
        guard number == callNumber, let waiting = running else { return }
        running = nil
        waiting.resume(returning: told)
        next()
        guard running == nil, line != nil else { return }
        queue.asyncAfter(deadline: .now() + idle) { [weak self] in self?.unused(since: number) }
    }

    /// Nobody asked since that call. This one did not fail, so the next call may connect at once.
    private func unused(since number: UInt64) {
        guard number == callNumber, let line else { return }
        line.close()
        (self.line, connectedAt) = (nil, nil)
    }

    private func late(_ number: UInt64) {
        guard number == callNumber, running != nil else { return }
        lost(lineNumber)
    }

    /// Interrupted, invalid or too slow: forgotten.
    private func lost(_ number: UInt64) {
        guard number == lineNumber, let line else { return }
        line.close()
        self.line = nil
        finish(callNumber, nil)
    }
}
