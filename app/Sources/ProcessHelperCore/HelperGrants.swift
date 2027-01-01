import Darwin
import Foundation
import ProtectedPrograms

/// What the helper finds out about programs itself. A test gives its own; the service fills it.
package struct HelperEyes {
    /// The helper's own pid.
    package var ours: Int32
    package var look: (_ pid: Int32) -> ProcessRef.Look
    /// Of this very start, so read by the audit token with the ref's pid version, and with the session truly looked up. nil: not
    /// to be had. May take seconds.
    package var facts: (ProcessRef) -> ProgramFacts?
    /// ExtensionTeams.read(), anew each time.
    package var teams: () -> Set<String>?
    /// #3678: the one with this id of the kernel's.
    package var connection: (UInt64) -> HelperConnection.Look

    package init(ours: Int32, look: @escaping (_ pid: Int32) -> ProcessRef.Look, facts: @escaping (ProcessRef) -> ProgramFacts?,
                 teams: @escaping () -> Set<String>?, connection: @escaping (UInt64) -> HelperConnection.Look = { _ in .unreadable(0) }) {
        (self.ours, self.look, self.facts, self.teams, self.connection) = (ours, look, facts, teams, connection)
    }

    /// Whether this is still that program and may be acted on. It is looked up before and after the facts are read.
    func judge(_ ref: ProcessRef, _ action: HelperAction, _ teams: Set<String>?) -> (HelperResult, ProgramFacts?, ActionVerdict?) {
        let (result, facts) = ref.read(ours: ours, look) { facts(ref) }
        guard result == .done, let facts else { return (result, nil, nil) }
        return (.done, facts, .of(facts, pid: ref.pid, ours: ours, action: action.asked, extensionTeams: teams))
    }
}

/// #3648: a yes that was used up: what was added, in that order, for that one action. Made by HelperGrants.perform alone. To be run
/// right away. #3654: a class, so that whoever has it has the same one, and it runs once.
package final class HelperGrant: @unchecked Sendable {   // `isUsed` only under the lock
    package let action: HelperAction
    package let programs: [ProcessRef]
    /// #3678: of a request to close it.
    package let connection: HelperHeldConnection?
    /// #3679: then there are no programs.
    private let job: HelperJobAsk?
    private let lock = NSLock()
    private var isUsed = false

    fileprivate init(_ action: HelperAction, _ programs: [ProcessRef], _ connection: HelperHeldConnection?, _ job: HelperJobAsk?) {
        (self.action, self.programs, self.connection, self.job) = (action, programs, connection, job)
    }

    private func isFirst() -> Bool { lock.withLock { defer { isUsed = true }; return !isUsed } }

    /// #3679: the job that was said yes to, once. nil: it was given already, or the yes was to programs.
    package func takeJob() -> HelperJobAsk? { isFirst() ? job : nil }

    /// One result for each program. Each is looked up and judged anew, just before its turn; what is not as it was when the person
    /// was asked is `gone`, and only that one is left out. A second run does nothing: `needsApproval` for each.
    /// - Parameters:
    ///   - stop: asked before each program: why the rest is left out (the caller, the switch or the person at the screen is gone).
    ///   - act: does it, by the audit token.
    package func run(_ eyes: HelperEyes, stop: () -> HelperResult?, act: (HelperAction, ProcessRef) -> HelperResult) -> [HelperResult] {
        guard isFirst() else { return programs.map { _ in .needsApproval } }
        let teams = eyes.teams()
        var why: HelperResult?
        return programs.map { ref in
            let (result, _, verdict) = eyes.judge(ref, action, teams), mayStill = eyes.mayStill(connection, action, teams)
            why = why ?? stop()   // after the judging, which may take seconds
            if let why { return why }
            guard result == .done else { return result }
            return verdict == .may && mayStill ? act(action, ref) : .gone
        }
    }

    /// #3677: the same for the kind without a program: one result, and only once.
    package func runAlone(stop: () -> HelperResult?, act: () -> HelperResult) -> HelperResult {
        guard isFirst(), !action.takesPrograms else { return .needsApproval }
        return stop() ?? act()
    }
}

/// #3648: the requests for an action, from the first number to the one use of an administrator's yes. Pure: times are those of
/// HelperGate, handed in, and macOS' dialog is the service's. One request for each connection. Not thread-safe, as HelperGate.
///
/// begin -> add (1 to 8 times) -> approve -> the dialog -> answered -> perform. Everything else ends the request, and a request that
/// is not there any more gives `needsApproval`, whoever asks.
package struct HelperGrants {
    /// Each name has to stand in the dialog.
    package static let mostPrograms = 8
    /// Nanoseconds from begin to the yes, and from there to perform.
    package static let patience = HelperQuestions.patience, life: UInt64 = 30_000_000_000

    private enum State: Equatable { case open, asking, approved(at: UInt64) }

    private struct Request {
        let number: UInt64, caller: HelperCaller, action: HelperAction, since: UInt64
        let teams: Set<String>?
        var refs: [ProcessRef] = []
        var names: [HelperPrompt.Named] = []
        var connection: HelperHeldConnection?
        var job: HelperJobAsk?
        var state = State.open
    }

    /// By connection.
    private var requests: [UInt64: Request] = [:]
    private var last: UInt64 = 0

    package init() {}

    /// An older request of this connection is given up, but for one whose dialog is there: `busy`.
    /// - Returns: `done` and the request's number, or why not and 0.
    package mutating func begin(kind: UInt32, value: UInt64, from caller: HelperCaller, now: UInt64, eyes: HelperEyes) -> (HelperResult, UInt64) {
        begin(kind: kind, value: value, from: caller, now: now, teams: eyes.teams())
    }

    /// - Parameter teams: read before, as it takes a while.
    package mutating func begin(kind: UInt32, value: UInt64, from caller: HelperCaller, now: UInt64, teams: Set<String>?) -> (HelperResult, UInt64) {
        guard let action = HelperAction(kind: kind, value: value) else { return (.unknownCall, 0) }
        guard requests[caller.id]?.state != .asking else { return (.busy, 0) }
        last += 1
        requests[caller.id] = Request(number: last, caller: caller, action: action, since: now, teams: teams)
        return (.done, last)
    }

    /// Before the dialog one refused program refuses the whole request, the ninth and one that is there twice too.
    package mutating func add(_ number: UInt64, _ ref: ProcessRef, from caller: HelperCaller, now: UInt64, eyes: HelperEyes) -> HelperResult {
        let (refused, candidate) = consider(number, ref, from: caller, now: now)
        guard let candidate else { return refused }
        return add(candidate, candidate.judged(eyes), now: now)
    }

    /// #3662: `add` in three steps, as the middle one may take seconds and needs none of the books: consider, judged, add. One
    /// program at a time.
    package struct Candidate: Sendable {
        fileprivate let number: UInt64, caller: HelperCaller, ref: ProcessRef, action: HelperAction, teams: Set<String>?

        package func judged(_ eyes: HelperEyes) -> Judged {
            let (result, facts, verdict) = eyes.judge(ref, action, teams)
            guard let facts, let verdict else { return Judged(result: result, named: nil) }
            if let why = HelperResult(verdict) { return Judged(result: why, named: nil) }
            let (why, held) = eyes.held(action, of: ref, teams)     // #3678
            guard why == .done else { return Judged(result: why, named: nil) }
            return Judged(result: .done, named: HelperPrompt.Named(pid: ref.pid, path: facts.path, user: facts.user), connection: held)
        }
    }
    package struct Judged: Sendable { fileprivate let result: HelperResult, named: HelperPrompt.Named?; fileprivate var connection: HelperHeldConnection? }

    /// nil: why not, and the request has ended.
    package mutating func consider(_ number: UInt64, _ ref: ProcessRef, from caller: HelperCaller, now: UInt64) -> (HelperResult, Candidate?) {
        let request: Request
        switch stillOpen(number, caller, now) {
        case .success(let found): request = found
        case .failure(let refused): return (refused.why, nil)
        }
        if case .job = request.action {
            requests[caller.id] = nil
            return (.notAllowed, nil)
        }
        let hasRoom = request.refs.count < request.action.mostPrograms
        guard request.action.takesPrograms, hasRoom, !request.refs.contains(ref) else {
            requests[caller.id] = nil
            return (hasRoom ? .notAllowed : .tooMany, nil)
        }
        return (.done, Candidate(number: number, caller: caller, ref: ref, action: request.action, teams: request.teams))
    }

    /// The request may have ended meanwhile.
    package mutating func add(_ candidate: Candidate, _ judged: Judged, now: UInt64) -> HelperResult {
        let (ref, caller, result) = (candidate.ref, candidate.caller, judged.result)
        if case .failure(let refused) = stillOpen(candidate.number, caller, now) { return refused.why }
        guard let named = judged.named else {
            requests[caller.id] = nil
            return result
        }
        requests[caller.id]?.refs.append(ref)
        requests[caller.id]?.names.append(named)
        requests[caller.id]?.connection = judged.connection
        return .done
    }

    /// #3679: a job in two steps, as HelperJobAsk.find between them may take seconds. nil: why not, and the request has ended.
    package mutating func considerJob(_ number: UInt64, from caller: HelperCaller, now: UInt64) -> (HelperResult, HelperJobAct?) {
        let request: Request
        switch stillOpen(number, caller, now) {
        case .success(let found): request = found
        case .failure(let refused): return (refused.why, nil)
        }
        guard case .job(let act) = request.action, request.job == nil else {
            requests[caller.id] = nil
            return (request.job == nil ? .notAllowed : .tooMany, nil)
        }
        return (.done, act)
    }

    /// The request may have ended meanwhile. A job that is refused ends it: `jobRefused`.
    package mutating func addJob(_ number: UInt64, _ found: Result<HelperJobAsk, HelperJobRefusal>, from caller: HelperCaller, now: UInt64) -> HelperResult {
        let request: Request
        switch stillOpen(number, caller, now) {
        case .success(let open): request = open
        case .failure(let refused): return refused.why
        }
        guard case .success(let job) = found else {
            requests[caller.id] = nil
            return .jobRefused
        }
        guard request.action == .job(job.act), request.job == nil else {
            requests[caller.id] = nil
            return .notAllowed
        }
        requests[caller.id]?.job = job
        return .done
    }

    package enum Asking: Equatable {
        /// Show macOS' dialog with this text, and tell `answered` what came of it, however late. The rest is for the log.
        case ask(String, HelperAction, pids: [Int32])
        case refuse(HelperResult)
    }

    /// - Parameter questions: the one of the whole helper, which the switch uses too. After `busy` the request is still there.
    package mutating func approve(_ number: UInt64, _ form: HelperForm, from caller: HelperCaller, now: UInt64,
                                  questions: inout HelperQuestions) -> Asking {
        let request: Request
        switch stillOpen(number, caller, now) {
        case .success(let found): request = found
        case .failure(let refused): return .refuse(refused.why)
        }
        guard !request.refs.isEmpty || !request.action.takesPrograms || request.job != nil else { return .refuse(.notAllowed) }
        if let why = questions.begin(form, now: now) { return .refuse(why) }
        requests[caller.id]?.state = .asking
        if let job = request.job { return .ask(job.text, request.action, pids: [job.pid]) }
        return .ask(HelperPrompt.text(request.action, request.names, person: caller.user, connection: request.connection?.connection), request.action, pids: request.refs.map(\.pid))
    }

    /// - Parameter said: as HelperQuestions.ended has it.
    /// - Returns: for the caller who waits; nil when nobody does any more, and then the yes counts for nothing.
    package mutating func answered(_ number: UInt64, _ said: HelperSaid?, now: UInt64, questions: inout HelperQuestions) -> HelperResult? {
        questions.ended(said, now: now)
        guard let request = requests.values.first(where: { $0.number == number }), request.state == .asking else { return nil }
        let result: HelperResult = switch said {
        case .yes: HelperQuestions.isInTime(since: request.since, now: now, patience: Self.patience) ? .done : .timeout
        case .no: .declined
        case .notOurRule, .failed, nil: .unreadable
        }
        if result == .done { requests[request.caller.id]?.state = .approved(at: now) } else { requests[request.caller.id] = nil }
        return result
    }

    /// Takes no program: what was added is what happens. The yes is used up here, before the first one is touched.
    /// - Returns: nil: why not.
    package mutating func perform(_ number: UInt64, from caller: HelperCaller, now: UInt64) -> (HelperResult, HelperGrant?) {
        guard let request = requests[caller.id], request.number == number, request.caller == caller,
              case .approved(let at) = request.state else { return (.needsApproval, nil) }
        requests[caller.id] = nil
        guard HelperQuestions.isInTime(since: at, now: now, patience: Self.life) else { return (.needsApproval, nil) }
        return (.done, HelperGrant(request.action, request.refs, request.connection, request.job))
    }

    // MARK: the end of a request. Each gives the request whose caller still waits for the dialog, so that it gets an answer.

    package func has(_ number: UInt64, from caller: HelperCaller) -> Bool { requests[caller.id].map { $0.number == number && $0.caller == caller } ?? false }

    package mutating func withdraw(_ number: UInt64, from caller: HelperCaller) -> UInt64? {
        guard let request = requests[caller.id], request.number == number, request.caller == caller else { return nil }
        return end(caller.id)
    }

    package mutating func disconnect(_ id: UInt64) -> UInt64? { end(id) }

    /// The switch went off, or another person sits at the screen.
    package mutating func endAll() -> [UInt64] { requests.keys.sorted().compactMap { end($0) } }

    /// To be called `patience` after a begin; an early call does nothing.
    package mutating func expire(now: UInt64) -> [UInt64] {
        requests.values.filter { request in
            switch request.state {
            case .open, .asking: !HelperQuestions.isInTime(since: request.since, now: now, patience: Self.patience)
            case .approved(let at): !HelperQuestions.isInTime(since: at, now: now, patience: Self.life)
            }
        }.map(\.caller.id).sorted().compactMap { end($0) }
    }

    private mutating func end(_ id: UInt64) -> UInt64? {
        guard let request = requests.removeValue(forKey: id) else { return nil }
        return request.state == .asking ? request.number : nil
    }

    // MARK: looking a request up

    private struct Refused: Error { let why: HelperResult }

    /// The request while programs can still be added. One that waited too long ends here.
    private mutating func stillOpen(_ number: UInt64, _ caller: HelperCaller, _ now: UInt64) -> Result<Request, Refused> {
        guard let request = requests[caller.id], request.number == number, request.caller == caller else { return .failure(Refused(why: .needsApproval)) }
        switch request.state {
        case .asking: return .failure(Refused(why: .busy))
        case .approved: return .failure(Refused(why: .needsApproval))
        case .open: break
        }
        guard HelperQuestions.isInTime(since: request.since, now: now, patience: Self.patience) else {
            requests[caller.id] = nil
            return .failure(Refused(why: .timeout))
        }
        return .success(request)
    }
}
