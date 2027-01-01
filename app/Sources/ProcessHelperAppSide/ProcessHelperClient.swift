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

/// #3667: what came of one call about an action.
enum HelperActTold: Sendable, Equatable {
    /// The helper never got it.
    case notSent
    /// It may have got it, and may have done it: too late, the connection is gone, or the answer is none.
    case noAnswer
    /// The data only with `.done` and `.jobRefused`, unchecked.
    case said(HelperResult, Data?)
    case info(HelperInfo)
}

/// One connection. A test gives its own.
struct HelperLine: Sendable {
    typealias Reply = @Sendable (Int32, Data?) -> Void
    typealias InfoReply = @Sendable (Int32, UInt32) -> Void
    typealias SwitchReply = @Sendable (Int32) -> Void
    /// `lost`: may come at any time and more than once.
    typealias Connect = @Sendable (_ lost: @escaping @Sendable () -> Void) -> HelperLine

    var send: @Sendable (HelperCall, @escaping Reply) -> Void
    var info: @Sendable (@escaping InfoReply) -> Void
    var setReads: @Sendable (_ on: Bool, HelperForm, @escaping SwitchReply) -> Void
    /// #3667: nobody answers where it is not given.
    var act: @Sendable (HelperActCall, @escaping Reply) -> Void = { _, _ in }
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
        }, setReads: { on, form, reply in
            guard let helper = helper() else { return lost() }
            helper.setReads(on: on, first: form.first, second: form.second, third: form.third, fourth: form.fourth, reply: reply)
        }, act: { call, reply in
            guard let helper = helper() else { return lost() }
            let given = call.values, values = given + [0, 0, 0, 0, 0]
            helper.act(groups: HelperAction.group, number: call.name.rawValue, count: UInt32(given.count),
                       first: values[0], second: values[1], third: values[2], fourth: values[3], fifth: values[4], reply: reply)
        }, close: { connection.invalidate() })
    }
}

/// #3201: holds at most one connection and asks one call at a time; the next ones wait their turn. `setReads` and
/// the calls about an action do not wait, and nothing waits for them. Each call is answered exactly once. Everything mutable only on `queue`.
package final class ProcessHelperClient: @unchecked Sendable {
    /// Seconds. A later answer is dropped.
    package static let usualLimit = 5.0
    /// Seconds between two connections, for a helper that fails.
    package static let usualPause = 3.0
    /// #3305: seconds after the last call; then the connection is closed, and the helper can end.
    package static let usualIdle = 60.0
    /// #3310: seconds a person has for "on": the helper's own 120 and a little more.
    package static let usualPersonLimit = 130.0
    /// #3667: seconds for eight programs, each of which the helper looks at anew for up to 3.
    package static let usualPerformLimit = 30.0
    /// #3679: a job is looked at anew, its tool has 15 s, and what came of it shows after a minute at most: HelperJobAsk.patience.
    static let jobLimit = 100.0
    /// Up to three programs are looked at, for 3 s each.
    static let addJobLimit = 15.0
    /// #3202: for the switch in the app: the name of the job, and the version of the helper that came with this app.
    package static let label = ProcessHelper.label, helperVersion = ProcessHelper.version
    /// What the helper must be signed as; the switch looks at its file before it registers it.
    package static let signature = ProcessHelperSignature.helper

    private enum Question { case call(HelperCall), info }
    private enum Told { case reply(HelperReply), info(HelperInfo) }
    private typealias Waiting = CheckedContinuation<Told?, Never>
    private let queue = DispatchQueue(label: "eu.illegible.prosper.processhelper.client")
    private let flag: ProcessHelperFlag
    private let connect: HelperLine.Connect
    private let limit: Double, pause: Double, idle: Double, personLimit: Double, performLimit: Double
    private let permit: @Sendable () -> HelperPermit?
    private let system: OperatingSystemVersion

    private var line: HelperLine?
    /// Of the connection and of the call: what belongs to an older one is not listened to.
    private var lineNumber: UInt64 = 0, callNumber: UInt64 = 0
    private var connectedAt: DispatchTime?
    private var running: Waiting?
    private var calls: [(Question, Waiting)] = []

    /// #3310: a `setReads` that has no answer yet, all of them over `line`.
    private struct Change {
        let permit: HelperPermit?
        let waiting: CheckedContinuation<HelperResult?, Never>
    }
    private var changes: [UInt64: Change] = [:]
    private var changeNumber: UInt64 = 0

    /// #3667: a call about an action that has no answer yet, all of them over `line`.
    private struct Act {
        let permit: HelperPermit?
        let tell: @Sendable (HelperActTold) -> Void
    }
    private var acts: [UInt64: Act] = [:]
    private var actNumber: UInt64 = 0
    /// A run of an action has the place. Its request lives as long as the connection, so neither a read without an answer nor an
    /// idle minute closes that one.
    private var isActing = false

    /// `flag`: looked at before every call. Setting it to off ends the connection.
    package convenience init(_ flag: ProcessHelperFlag) { self.init(flag, connect: HelperLine.toHelper) }

    init(_ flag: ProcessHelperFlag, limit: Double = usualLimit, pause: Double = usualPause, idle: Double = usualIdle,
         personLimit: Double = usualPersonLimit, performLimit: Double = usualPerformLimit,
         system: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion, permit: @escaping @Sendable () -> HelperPermit? = HelperPermit.make,
         connect: @escaping HelperLine.Connect) {
        (self.flag, self.limit, self.pause, self.idle, self.connect) = (flag, limit, pause, idle, connect)
        (self.personLimit, self.performLimit, self.system, self.permit) = (personLimit, performLimit, system, permit)
        flag.whenOff { [weak self] in self?.end() }
    }

    deinit { stop() }

    package var isOn: Bool { flag.isOn }

    /// #3688: for the end of a sentence: why this macOS lets the helper do nothing to a program, a connection or a job. nil: it does. THE one
    /// place in the app that knows it; whoever offers such an act asks here before the question. Clearing the caches works on every macOS. The
    /// helper has its own check all the same (ProcessHelperActing.knowsParents).
    package var whyNoActs: String? { (system.majorVersion, system.minorVersion) < (15, 4) ? "this needs macOS 15.4 or later" : nil }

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

    /// #3310: turns the helper's reads on, for which macOS asks for an administrator, or off, for which nobody is asked. nil: no
    /// answer, which is not `.declined`; then `info` or a read tells more. Never sent again by itself. Off may be asked for
    /// while on still waits for the person.
    package func setReads(_ on: Bool) async -> HelperResult? {
        await withCheckedContinuation { waiting in
            queue.async { [self] in change(on, waiting) }
        }
    }

    private func change(_ on: Bool, _ waiting: CheckedContinuation<HelperResult?, Never>) {
        let permit = on && flag.isOn ? self.permit() : nil
        guard flag.isOn, !on || permit != nil, let line = line ?? connected() else {
            permit?.free()
            return waiting.resume(returning: nil)
        }
        changeNumber += 1
        let number = changeNumber
        changes[number] = Change(permit: permit, waiting: waiting)
        line.setReads(on, permit?.form ?? HelperForm(0, 0, 0, 0)) { [weak self] result in
            self?.queue.async { [weak self] in self?.changed(number, HelperResult(rawValue: result)) }
        }
        // Closing the connection tells the helper that a later yes is not wanted.
        queue.asyncAfter(deadline: .now() + (on ? personLimit : limit)) { [weak self] in
            if let self, changes[number] != nil { lost(lineNumber) }
        }
    }

    private func changed(_ number: UInt64, _ result: HelperResult?) {
        guard let change = changes.removeValue(forKey: number) else { return }
        change.permit?.free()
        change.waiting.resume(returning: result)
        closeWhenUnused()
    }

    // MARK: an action (#3667). For HelperActRun alone.

    /// false: another run has the place. One that gets it gives it back with `leaveActing`.
    func takeActing() async -> Bool {
        await withCheckedContinuation { waiting in
            queue.async { [self] in
                let isFree = !isActing
                isActing = true
                waiting.resume(returning: isFree)
            }
        }
    }

    func leaveActing() {
        queue.async { [self] in
            isActing = false
            closeWhenUnused()
        }
    }

    /// As `info`, without waiting for the reads. The first call of a run: only this one makes a connection, as a request ends with its own.
    func actInfo() async -> HelperActTold {
        await withCheckedContinuation { waiting in
            queue.async { [self] in
                guard flag.isOn, let line = line ?? connected() else { return waiting.resume(returning: .notSent) }
                let take = expect(limit, nil) { waiting.resume(returning: $0) }
                line.info { take(.info(HelperInfo(version: $0, groups: $1))) }
            }
        }
    }

    /// - Parameter time: seconds; nil: the usual ones.
    func act(_ call: HelperActCall, within time: Double? = nil) async -> HelperActTold {
        await withCheckedContinuation { waiting in
            queue.async { [self] in send(call, nil, time ?? (call.name == .perform ? performLimit : limit)) { waiting.resume(returning: $0) } }
        }
    }

    /// The reference is made here, just before, and given back with the answer, whatever comes.
    func approve(_ request: UInt64) async -> HelperActTold {
        await withCheckedContinuation { waiting in
            queue.async { [self] in
                guard flag.isOn, line != nil, let permit = permit() else { return waiting.resume(returning: .notSent) }
                send(.approve(request, permit.form), permit, personLimit) { waiting.resume(returning: $0) }
            }
        }
    }

    /// Nobody waits for it. Without an answer the connection is closed, which ends the request too.
    func withdraw(_ request: UInt64) {
        queue.async { [self] in send(.withdraw(request), nil, limit) { _ in } }
    }

    private func send(_ call: HelperActCall, _ permit: HelperPermit?, _ limit: Double, _ tell: @escaping @Sendable (HelperActTold) -> Void) {
        guard flag.isOn, let line else {
            permit?.free()
            return tell(.notSent)
        }
        let take = expect(limit, permit, tell)
        line.act(call) { result, data in
            take(HelperResult(rawValue: result).map { .said($0, $0 == .done || $0 == .jobRefused ? data : nil) } ?? .noAnswer)
        }
    }

    /// The first answer counts, and there is always one: after `limit` the connection is closed, so that the helper drops what it has not begun.
    private func expect(_ limit: Double, _ permit: HelperPermit?, _ tell: @escaping @Sendable (HelperActTold) -> Void) -> @Sendable (HelperActTold) -> Void {
        actNumber += 1
        let number = actNumber
        acts[number] = Act(permit: permit, tell: tell)
        queue.asyncAfter(deadline: .now() + limit) { [weak self] in
            if let self, acts[number] != nil { lost(lineNumber) }
        }
        return { [weak self] told in
            self?.queue.async { [weak self] in self?.acted(number, told) }
        }
    }

    private func acted(_ number: UInt64, _ told: HelperActTold) {
        guard let act = acts.removeValue(forKey: number) else { return }
        act.permit?.free()
        act.tell(told)
        closeWhenUnused()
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
        for number in changes.keys.sorted() { changed(number, nil) }
        for number in acts.keys.sorted() { acted(number, .noAnswer) }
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
        closeWhenUnused()
    }

    private func closeWhenUnused() {
        guard running == nil, line != nil else { return }
        let number = callNumber
        queue.asyncAfter(deadline: .now() + idle) { [weak self] in self?.unused(since: number) }
    }

    /// Nobody asked since that call. This one did not fail, so the next call may connect at once.
    private func unused(since number: UInt64) {
        guard changes.isEmpty, acts.isEmpty else { return }     // a person is being asked, or a withdraw is on its way
        guard !isActing else { return }
        guard number == callNumber, let line else { return }
        line.close()
        (self.line, connectedAt) = (nil, nil)
    }

    private func late(_ number: UInt64) {
        guard number == callNumber, running != nil else { return }
        guard !isActing else { return finish(number, nil) }
        lost(lineNumber)
    }

    /// Interrupted, invalid or too slow: forgotten.
    private func lost(_ number: UInt64) {
        guard number == lineNumber, let line else { return }
        line.close()
        self.line = nil
        for number in changes.keys.sorted() { changed(number, nil) }
        for number in acts.keys.sorted() { acted(number, .noAnswer) }
        finish(callNumber, nil)
    }
}
