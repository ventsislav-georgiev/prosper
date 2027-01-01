import Foundation
import ProcessHelperCore

/// #3667: a program to act on, as the caller sees it. Only the three numbers go to the helper; the name is for the words here.
package struct HelperActProgram: Sendable, Equatable {
    package let pid: Int32, uniqueID: UInt64, pidVersion: Int32
    package let name: String
    /// The app's own sentence on why it leaves this one alone, if it has one. The helper tells only that it does.
    package let whyNot: String?

    package init(pid: Int32, uniqueID: UInt64, pidVersion: Int32, name: String, whyNot: String? = nil) {
        (self.pid, self.uniqueID, self.pidVersion, self.name, self.whyNot) = (pid, uniqueID, pidVersion, name, whyNot)
    }

    /// #3678: as it runs now. nil: it does not, or macOS does not tell.
    package static func live(_ pid: Int32, name: String) -> HelperActProgram? {
        guard case .found(let ref) = ProcessRef.live(pid) else { return nil }
        return HelperActProgram(pid: ref.pid, uniqueID: ref.uniqueID, pidVersion: ref.pidVersion, name: name)
    }

    var ref: ProcessRef { ProcessRef(pid: pid, uniqueID: uniqueID, pidVersion: pidVersion) }
}

/// Why nothing was done, to any program.
package enum HelperActRefusal: Sendable, Equatable {
    /// The helper is off, or it gave no answer before the yes was used.
    case noHelper
    /// The helper that runs does not know actions.
    case tooOld
    case noProgram
    case tooMany(Int)
    /// Another run of this app has not ended yet.
    case anotherRun
    /// By the caller: the sheet was closed or the task cancelled.
    case givenUp
    /// One program was refused, and nobody was asked. The caller may start a new run without it.
    case program(HelperActProgram, HelperResult)
    /// #3679: nobody is asked about this job. nil: the helper did not say why.
    case job(HelperJobRefusal?)
    case helper(HelperResult)
}

package struct HelperActDone: Sendable, Equatable {
    package enum What: Sendable, Equatable {
        /// Of `end`: it was asked to end. Whether it has, the list shows.
        case done
        case gone, protectedByMacOS, notAllowed, unreadable
        /// Its turn did not come: the person, the connection or the yes was gone by then.
        case leftOut
        /// #3678: of `close`: it was tried, and the connection is still in the list.
        case stillThere
        case notKnown
    }
    package let program: HelperActProgram, what: What
}

package enum HelperActOutcome: Sendable, Equatable {
    case nothing(HelperActRefusal)
    /// The request still stands: `askAgain` or `giveUp`.
    case busy
    /// There was no answer after the yes was used. Some of it may have happened: read the list anew, and never send it again by itself.
    case notKnown
    /// One for each program, in the order given.
    case results([HelperActDone])
    /// #3677: of the kind without a program.
    case alone(HelperResult)
    /// #3679
    case job(HelperActJobDone)
}

/// #3667: one action on up to eight programs, with one administrator's password for all of them, from the first number to the
/// result. The only place in the app that asks the helper for it. Used once; letting go of it gives it up.
///
/// info -> begin -> add, once for each program -> approve -> perform; each only after the last one said `done`.
package final class HelperActRun: @unchecked Sendable {     // `state` only under the lock
    package static let mostPrograms = HelperGrants.mostPrograms

    package let action: HelperAction, programs: [HelperActProgram]
    /// #3679: then there are no programs.
    package let job: HelperActJob?
    private let client: ProcessHelperClient

    private enum Phase { case new, running, waiting, over }
    private struct State {
        var phase = Phase.new, isGivenUp = false
        /// The client keeps the place for this run.
        var hasPlace = false
        /// Of the request in the helper that is to be withdrawn. nil: none, or its yes is used.
        var request: UInt64?
    }
    private let lock = NSLock()
    private var state = State()

    package init(_ client: ProcessHelperClient, _ action: HelperAction, _ programs: [HelperActProgram]) {
        (self.client, self.action, self.programs, job) = (client, action, programs, nil)
    }

    /// #3679: one job of the whole Mac, with a password of its own.
    package init(_ client: ProcessHelperClient, _ job: HelperActJob) {
        (self.client, action, programs, self.job) = (client, .job(job.what.act), [], job)
    }

    deinit { giveUp() }

    /// Cancelling the task gives it up, as `giveUp` does.
    package func start() async -> HelperActOutcome {
        let isFirst = lock.withLock { () -> Bool in
            guard state.phase == .new else { return false }
            state.phase = .running
            return true
        }
        guard isFirst else { return .nothing(.anotherRun) }
        return await withTaskCancellationHandler { await fromTheStart() } onCancel: { giveUp() }
    }

    /// After `busy`: asks the person for the same request, with a new form.
    package func askAgain() async -> HelperActOutcome {
        let request = lock.withLock { () -> UInt64? in
            guard state.phase == .waiting, let request = state.request else { return nil }
            state.phase = .running
            return request
        }
        guard let request else { return .nothing(.helper(.needsApproval)) }
        return await withTaskCancellationHandler { await askAndPerform(request) } onCancel: { giveUp() }
    }

    /// The person closed the sheet. What the helper has is withdrawn at once, macOS' dialog counts for nothing from then on, and no
    /// further step is sent. Once the yes is used it is too late: the run then tells what was done. May be called at any time.
    package func giveUp() {
        let (request, leaves) = lock.withLock { () -> (UInt64?, Bool) in
            state.isGivenUp = true
            defer { state.request = nil }
            guard state.phase == .waiting else { return (state.request, false) }
            state.phase = .over
            return (state.request, true)
        }
        if let request { client.withdraw(request) }
        if leaves { client.leaveActing() }
    }

    private var isGivenUp: Bool { lock.withLock { state.isGivenUp } }

    private func fromTheStart() async -> HelperActOutcome {
        guard job != nil || !programs.isEmpty || !action.takesPrograms else { return end(.nothing(.noProgram)) }
        guard programs.count <= action.mostPrograms else { return end(.nothing(.tooMany(programs.count))) }
        // A value is never brought into its limits, not on the way to the wire either.
        guard HelperAction(kind: action.kind.rawValue, value: action.value) == action else { return end(.nothing(.helper(.unknownCall))) }
        guard !isGivenUp else { return end(.nothing(.givenUp)) }
        guard await client.takeActing() else { return end(.nothing(.anotherRun)) }
        lock.withLock { state.hasPlace = true }

        guard !isGivenUp else { return end(.nothing(.givenUp)) }
        guard case .info(let info) = await client.actInfo() else { return end(.nothing(.noHelper)) }
        guard info.groups & HelperAction.group != 0 else { return end(.nothing(.tooOld)) }

        guard !isGivenUp else { return end(.nothing(.givenUp)) }
        let begun = await client.act(.begin(action))
        guard case .said(.done, let data) = begun, let request = data.flatMap(HelperActAnswer.request) else { return end(.nothing(Self.why(begun))) }
        // Given up meanwhile: nobody knew the number yet, so `end` withdraws it.
        lock.withLock { state.request = request }

        if let job {
            guard !isGivenUp else { return end(.nothing(.givenUp)) }
            let added = await client.act(.addJob(request, job.key), within: ProcessHelperClient.addJobLimit)
            if case .said(.jobRefused, let data) = added { return end(.nothing(.job(data.flatMap(HelperActAnswer.refusal)))) }
            guard case .said(.done, _) = added else { return end(.nothing(Self.why(added))) }
        }
        for program in programs {
            guard !isGivenUp else { return end(.nothing(.givenUp)) }
            let added = await client.act(.add(request, program.ref))
            if case .said(.done, _) = added { continue }
            return end(.nothing(Self.why(added, program)))
        }
        return await askAndPerform(request)
    }

    private func askAndPerform(_ request: UInt64) async -> HelperActOutcome {
        guard !isGivenUp else { return end(.nothing(.givenUp)) }
        let said = await client.approve(request)
        if case .said(.busy, _) = said {
            let waits = lock.withLock { () -> Bool in
                guard !state.isGivenUp else { return false }
                state.phase = .waiting
                return true
            }
            return waits ? .busy : end(.nothing(.givenUp))
        }
        guard case .said(.done, _) = said else { return end(.nothing(Self.why(said))) }

        // From here on it cannot be taken back: the number is gone, so nobody withdraws it, and nobody sends it twice.
        let used = lock.withLock { () -> UInt64? in
            guard !state.isGivenUp else { return nil }
            defer { state.request = nil }
            return state.request
        }
        guard let used else { return end(.nothing(.givenUp)) }
        switch await client.act(.perform(used), within: job == nil ? nil : ProcessHelperClient.jobLimit) {
        case .said(.done, let data) where job != nil:
            guard let (result, outcome) = data.flatMap(HelperActAnswer.job) else { return end(.notKnown) }
            return end(.job(HelperActJobDone(result: result, outcome: outcome)))
        case .said(.done, let data):
            guard let results = data.flatMap(HelperActAnswer.results) else { return end(.notKnown) }
            if !action.takesPrograms { return end(results.count == 1 ? results.first.map(HelperActOutcome.alone) ?? .notKnown : .notKnown) }
            guard results.count == programs.count else { return end(.notKnown) }
            return end(.results(zip(programs, results).map { HelperActDone(program: $0, what: Self.what($1)) }))
        case .noAnswer, .info: return end(.notKnown)
        case .notSent:
            client.withdraw(used)
            return end(.nothing(.noHelper))
        case .said(let why, _):     // the helper refuses before it touches the first program
            client.withdraw(used)
            return end(.nothing(.helper(why)))
        }
    }

    /// Every way out. What the helper may still have of this run is withdrawn, and another run may begin.
    private func end(_ outcome: HelperActOutcome) -> HelperActOutcome {
        let (request, leaves, isGivenUp) = lock.withLock { () -> (UInt64?, Bool, Bool) in
            defer { (state.phase, state.request, state.hasPlace) = (.over, nil, false) }
            return (state.request, state.hasPlace, state.isGivenUp)
        }
        if let request { client.withdraw(request) }
        if leaves { client.leaveActing() }
        // The answer to a step that was given up says nothing new: the caller wanted it to end.
        if isGivenUp, case .nothing = outcome { return .nothing(.givenUp) }
        return outcome
    }

    private static func why(_ told: HelperActTold, _ program: HelperActProgram? = nil) -> HelperActRefusal {
        guard case .said(let result, _) = told, result != .done else { return .noHelper }
        if let program, [.gone, .unreadable, .notAllowed, .protectedProgram, .protectedByMacOS, .usedByAnother].contains(result) { return .program(program, result) }
        return .helper(result)
    }

    private static func what(_ result: HelperResult) -> HelperActDone.What {
        switch result {
        case .done: .done
        case .gone: .gone
        case .protectedByMacOS: .protectedByMacOS
        case .notAllowed, .protectedProgram: .notAllowed
        case .unreadable: .unreadable
        case .switchedOff, .notConnected, .wrongUser, .needsApproval: .leftOut
        case .stillThere: .stillThere
        case .unknownCall, .tooManyConnections, .busy, .mapRunning, .tooEarly, .declined, .timeout, .notStored, .tooMany, .needsNewerMacOS, .notThisWay, .failed, .jobRefused, .usedByAnother: .notKnown
        }
    }
}

// MARK: the words

extension HelperActProgram {
    /// A program chose its own name: no sign in it may turn or hide the rest of the line, and it has an end.
    package var label: String {
        let shown = HelperPrompt.shown(name)
        // A name that runs from right to left would move the number and the words behind it.
        return shown.isEmpty ? "process \(pid)" : "\u{2068}\(shown)\u{2069} (\(pid))"
    }
    fileprivate var leftAlone: String {
        whyNot ?? "Prosper leaves it alone: it belongs to macOS or protects this Mac, or a running agent session needs it."
    }
}

extension HelperActOutcome {
    /// One line on the run as a whole. nil: nothing is to be said, as after a no, or each program has a line of its own.
    package var sentence: String? {
        switch self {
        case .nothing(let why): why.sentence
        case .busy: HelperActRefusal.busy
        case .notKnown: "The helper gave no answer, so it is not known what was done. Look at the list again."
        case .results, .job, .alone(.done): nil
        case .alone(.failed): "macOS' own tool could not do it, or not in time. Try again later."
        case .alone(let result): HelperActRefusal.helper(result).sentence
        }
    }
}

extension HelperActRefusal {
    /// The end of the sentence on one program; of no use where it was the only one.
    package static let withoutIt = " Try again without it."
    fileprivate static let busy = "Another question is open, or three were declined in a row. Nothing was done. Try again in a minute."

    package var sentence: String? {
        switch self {
        case .noHelper: "The helper is off or did not answer, so nothing was done. Look at its switch and try again."
        case .tooOld: "The helper that runs is of an older Prosper, so nothing was done. Turn it on again, then try again."
        case .noProgram: "No program was chosen, so nothing was done."
        case .tooMany(let count): "\(count) programs are too many at once, so nothing was done. Choose \(HelperActRun.mostPrograms) at most."
        case .anotherRun: Self.busy
        case .givenUp: nil
        case .program(let program, let result): Self.sentence(program, result)
        case .job(let why): (why?.sentence ?? "The helper leaves this job alone.") + " Nothing was done."
        case .helper(let result): Self.sentence(result)
        }
    }

    private static func sentence(_ program: HelperActProgram, _ result: HelperResult) -> String {
        let why = switch result {
        case .gone: "\(program.label) has ended or is another program now."
        case .protectedByMacOS: "macOS does not allow it for \(program.label)."
        case .notAllowed, .protectedProgram: "\(program.label): \(program.leftAlone)"
        case .usedByAnother: "\(program.label) was not the last program to use this connection."
        default: "\(program.label) could not be checked."
        }
        return why + " Nothing was done." + withoutIt
    }

    private static func sentence(_ result: HelperResult) -> String? {
        switch result {
        case .declined: nil
        case .needsNewerMacOS: "This needs macOS 15.4 or later. Nothing was done."
        case .notThisWay: "macOS lets Prosper close IPv4 connections only. Nothing was done."
        case .busy, .tooManyConnections: busy
        case .timeout: "Nobody answered macOS in time, so nothing was done. Try again."
        case .switchedOff, .notConnected, .wrongUser, .needsApproval: "The request ended before it was used, so nothing was done. Ask again."
        case .tooMany: "These are too many programs at once, so nothing was done. Choose \(HelperActRun.mostPrograms) at most."
        case .unreadable: "macOS could not ask for a password, so nothing was done. Try again."
        case .tooEarly: "This was done a moment ago, so nothing was done now. Try again in half a minute."
        case .done, .failed, .unknownCall, .mapRunning, .gone, .notAllowed, .protectedProgram, .notStored, .protectedByMacOS, .stillThere, .jobRefused, .usedByAnother:
            "The helper refused this, so nothing was done. Try again."
        }
    }
}

extension HelperActDone {
    package func sentence(_ action: HelperAction) -> String {
        switch what {
        case .done:
            switch action {
            case .end: "\(program.label) was asked to end."
            case .forceEnd: "\(program.label) was told to end at once."
            case .priority(let value): "\(program.label) was set to priority \(value)."
            case .background(true): "\(program.label) was set to run slower, in the background."
            case .background(false): "\(program.label) was set to run at normal speed again."
            case .purge: "The caches were cleared."
            case .close: "The connection of \(program.label) was closed."
            case .job: "\(program.label) was left alone."       // a job has no programs: HelperActJobDone has its words
            }
        case .gone where action.kind == .close: "Nothing was done: this connection of \(program.label) is not there any more, or it is not as it was."
        case .gone: "\(program.label) was left alone: it has ended or is another program now."
        case .protectedByMacOS: "\(program.label) was left alone: macOS does not allow it."
        case .notAllowed: "\(program.label) was left alone. \(program.leftAlone)"
        case .unreadable: "\(program.label) was left alone: it could not be checked. Try again."
        case .leftOut: "\(program.label) was left alone: the request ended before its turn. Ask again."
        case .stillThere: "The connection of \(program.label) is still there: macOS did not close it."
        case .notKnown: "It is not known what was done to \(program.label). Look at the list again."
        }
    }
}
