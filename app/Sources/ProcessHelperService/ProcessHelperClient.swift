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

/// One connection. A test gives its own.
struct HelperLine: Sendable {
    typealias Reply = @Sendable (Int32, Data?) -> Void
    /// `lost`: may come at any time and more than once.
    typealias Connect = @Sendable (_ lost: @escaping @Sendable () -> Void) -> HelperLine

    var send: @Sendable (HelperCall, @escaping Reply) -> Void
    var close: @Sendable () -> Void

    @Sendable static func toHelper(_ lost: @escaping @Sendable () -> Void) -> HelperLine {
        let connection = NSXPCConnection(machServiceName: ProcessHelper.label, options: .privileged)
        // #3202: the check of the helper's own signature is set here, before `resume`.
        return over(connection, lost)
    }

    static func over(_ made: NSXPCConnection, _ lost: @escaping @Sendable () -> Void) -> HelperLine {
        nonisolated(unsafe) let connection = made       // its calls are thread-safe; it is set up here, before anyone else has it
        connection.remoteObjectInterface = NSXPCInterface(with: ProcessHelperProtocol.self)
        connection.interruptionHandler = lost
        connection.invalidationHandler = lost
        connection.resume()
        return HelperLine(send: { call, reply in
            guard let helper = connection.remoteObjectProxyWithErrorHandler({ _ in lost() }) as? ProcessHelperProtocol else { return lost() }
            let given = call.values, values = given + [0, 0, 0, 0]
            helper.ask(groups: HelperCall.reads, number: call.name.rawValue, count: UInt32(given.count),
                       first: values[0], second: values[1], third: values[2], fourth: values[3], reply: reply)
        }, close: { connection.invalidate() })
    }
}

/// #3201: holds at most one connection and asks one call at a time; the next ones wait their turn. Each call is answered exactly
/// once. Everything mutable only on `queue`.
package final class ProcessHelperClient: @unchecked Sendable {
    /// Seconds. A later answer is dropped.
    package static let usualLimit = 5.0
    /// Seconds between two connections.
    package static let usualPause = 3.0

    private typealias Waiting = CheckedContinuation<HelperReply?, Never>
    private let queue = DispatchQueue(label: "eu.illegible.prosper.processhelper.client")
    private let isOn: @Sendable () -> Bool
    private let connect: HelperLine.Connect
    private let limit: Double, pause: Double

    private var line: HelperLine?
    /// Of the connection and of the call: what belongs to an older one is not listened to.
    private var lineNumber: UInt64 = 0, callNumber: UInt64 = 0
    private var connectedAt: DispatchTime?
    private var running: Waiting?
    private var calls: [(HelperCall, Waiting)] = []

    /// `isOn`: whether there is a helper to ask at all; looked at before every call, on `queue`: it must not call `end`.
    package convenience init(isOn: @escaping @Sendable () -> Bool) { self.init(isOn: isOn, connect: HelperLine.toHelper) }

    init(isOn: @escaping @Sendable () -> Bool, limit: Double = usualLimit, pause: Double = usualPause, connect: @escaping HelperLine.Connect) {
        (self.isOn, self.limit, self.pause, self.connect) = (isOn, limit, pause, connect)
    }

    deinit { stop() }

    /// nil: no helper, or no answer from it that can be used.
    package func ask(_ call: HelperCall) async -> HelperReply? {
        await withCheckedContinuation { waiting in
            queue.async { [self] in
                calls.append((call, waiting))
                next()
            }
        }
    }

    /// Closes the connection now; whoever waits gets nil. A later call connects anew, if `isOn` says yes then.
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
        guard isOn(), let line = line ?? connected() else { return stop() }
        let (call, waiting) = calls.removeFirst()
        running = waiting
        callNumber += 1
        let number = callNumber
        line.send(call) { [weak self] result, data in
            let reply = HelperReply(result, data, call.name.limits)
            self?.queue.async { [weak self] in self?.finish(number, reply) }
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
    private func finish(_ number: UInt64, _ reply: HelperReply?) {
        guard number == callNumber, let waiting = running else { return }
        running = nil
        waiting.resume(returning: reply)
        next()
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
