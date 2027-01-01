import ProcessHelperAppSide
import StatsCore

/// #3679: Start, Stop, Restart, Enable and Disable for a job of the whole Mac: one run of the root helper for each press, for one job, with an
/// administrator's password of its own. Only the Process Inspector's own window gets one: no ctl command, extension, notification or agent.
@MainActor
struct ServiceRoot {
    enum Told: Equatable {
        /// It is as it was asked to be.
        case done
        /// No password was given, or it was given up: there is nothing to say.
        case nothing
        /// To stand behind the job's name.
        case line(String)
    }

    /// nil: the helper can be asked.
    var whyNot: () -> String?
    /// Cancelling the task gives it up. Once the password was used that is too late.
    var run: (LaunchAction, LaunchJob) async -> Told

    static let wholeMac = "it is a job of the whole Mac, which only an administrator may change"

    static func live(_ helper: ProcessHelperSwitch) -> ServiceRoot {
        let client = helper.client
        return ServiceRoot(whyNot: { [weak helper] in
            let old = client.whyNoActs
            if client.isOn, old == nil { return nil }
            if helper.map({ $0.state == .absent }) ?? true { return wholeMac }
            return old.map { "\(wholeMac); \($0)" } ?? "\(wholeMac). Turn on \u{201C}\(ProcessHelperSwitch.title)\u{201D} in the menu Tools first"
        }, run: { await ask(client, $0, $1) })
    }

    static func ask(_ client: ProcessHelperClient, _ action: LaunchAction, _ job: LaunchJob) async -> Told {
        let what = step(action, job), run = HelperActRun(client, HelperActJob(label: job.label, what: what)), outcome = await run.start()
        switch outcome {
        case .job(let done): return done.sentence(what).map(Told.line) ?? .done
        case .busy: run.giveUp()        // Try Again is a new question
        case .nothing, .notKnown, .results, .alone: break
        }
        return outcome.sentence.map(Told.line) ?? .nothing
    }

    /// As LaunchDoer does it for a person's own jobs: one that launchd keeps running only stays away when it is unloaded.
    static func step(_ action: LaunchAction, _ job: LaunchJob) -> HelperActJob.What {
        switch action {
        case .start: job.state == .notLoaded ? .load : .start
        case .stop: job.isKept ? .unload : .stop
        case .restart: .restart
        case .enable: .switchOn
        case .disable: .switchOff
        }
    }

    /// Why it makes no sense to ask. The helper looks again, and closer.
    static func obstacle(_ action: LaunchAction, _ job: LaunchJob, _ rules: ServiceGuard) -> String? {
        if job.isApple || job.label.lowercased().hasPrefix("com.apple.") { return "it is a part of macOS" }
        guard LaunchDoer.isPlain(job.label) else { return "its label has signs that Prosper does not pass on" }
        return rules.own(job) ?? LaunchDoer.inTheWay(action, job)
    }
}
