import AppKit
import ProsperEngineKernel
import StatsCore
import SwiftUI

// #3149: Start, Stop, Restart, Enable, Disable and Go to Program of the tab Services. LaunchDoer does them and checks each one
// again; here are the words, the questions and the lines.

extension LaunchAction {
    var verb: String {
        switch self {
        case .start: "Start"
        case .stop: "Stop"
        case .restart: "Restart"
        case .enable: "Enable"
        case .disable: "Disable"
        }
    }
    var now: String {
        switch self {
        case .start: "Starting"
        case .stop: "Stopping"
        case .restart: "Restarting"
        case .enable: "Enabling"
        case .disable: "Disabling"
        }
    }
    var done: String {
        switch self {
        case .start: "started"
        case .stop: "stopped"
        case .restart: "restarted"
        case .enable: "enabled"
        case .disable: "disabled"
        }
    }
    /// Start and Enable take nothing away.
    var asks: Bool { self != .start && self != .enable }
    var hint: String {
        switch self {
        case .start: "Run it now"
        case .stop: "End it, after a question"
        case .restart: "End it and run it again, after a question"
        case .enable: "Let macOS start it again, at login or when it is needed"
        case .disable: "Keep macOS from starting it, after a question. What runs goes on"
        }
    }
}

/// Which jobs Prosper leaves alone: those that End leaves alone, and its own, running or not.
struct ServiceGuard: Sendable {
    /// End's rules, and the wider ones of Suspend, which know what Prosper runs.
    var end: @Sendable (pid_t) -> String?, suspend: @Sendable (pid_t) -> String?

    static let live = ServiceGuard(end: { KillProcessSupport.refusal(pid: $0) },
                                   suspend: { KillProcessSupport.suspendRefusal(pid: $0, responsible: { LiveProcessFacts.responsiblePID(of: $0) }) })
    /// What Suspend says of Prosper's own; the rest of its reasons is about programs that stand still.
    static let ownReasons: Set<String> = ["that's Prosper", "Prosper runs it", "Prosper was started by it"]
    static let ownLabel = "eu.illegible.prosper", ownPrograms: Set<String> = ["Prosper", "ProsperApp", "ProsperHelper", "ProsperExtensionBroker"]
    /// Holds the terminals of the sessions.
    static let sessions = "dch"

    func refusal(_ action: LaunchAction, _ job: LaunchJob) -> String? {
        if let why = own(job) { return why }
        guard action == .stop || action == .restart || action == .disable else { return nil }
        if let pid = job.pid, let why = end(pid) { return why }
        return (job.program ?? job.arguments.first).map { ($0 as NSString).lastPathComponent }.flatMap { KillProcessSupport.protectedNames.contains($0) ? "protected: \($0)" : nil }
    }

    /// Whatever is asked for: what Prosper itself is or needs.
    func own(_ job: LaunchJob) -> String? {
        let names = ([job.program].compactMap { $0 } + job.arguments).map { ($0 as NSString).lastPathComponent }
        let app = job.program.flatMap { ProcessBundle.app(around: $0) }.map { ($0 as NSString).lastPathComponent }
        let label = job.label.lowercased()
        if label == Self.ownLabel || label.hasPrefix(Self.ownLabel + ".") || app == "Prosper.app" || names.first.map(Self.ownPrograms.contains) == true { return "it is a part of Prosper" }
        if names.contains(Self.sessions) { return "Prosper's sessions run in it" }
        return job.pid.flatMap(suspend).flatMap { Self.ownReasons.contains($0) ? $0 : nil }
    }
}

extension LaunchDoer {
    /// The one that reaches launchd. ProcessRun starts it by its path, without a shell.
    static func live(_ reader: LaunchJobReader) -> LaunchDoer {
        LaunchDoer(reader: reader, refusal: { ServiceGuard.live.refusal($0, $1) }, run: { argv in
            let answer = await ProcessRun.run(argv: argv, cwd: URL(fileURLWithPath: "/"), timeout: 8, maxBytes: 1 << 16)
            if answer.error != nil { return LaunchAnswer(status: nil, text: "Prosper runs too many programs at once now. Try again in a moment.") }
            return LaunchAnswer(status: answer.status, text: answer.stderr.isEmpty ? answer.stdout : answer.stderr, isLate: answer.timedOut)
        })
    }
}

struct ServiceQuestion: Equatable, ProcessAsking {
    static let mostNames = 5
    let action: LaunchAction
    /// As they were when the question was made: only these are acted on.
    let jobs: [LaunchJob]
    /// Chosen too, and left alone.
    var refused: [String] = []
    /// Some that Disable is about run, and Stop would be let through.
    var canStop = false

    private var isOne: Bool { jobs.count == 1 }
    /// #3679: then it is the only one.
    private var isOfMac: Bool { jobs.first?.domain == .system }
    var verb: String { action.verb }
    var also: String? { action == .disable && canStop ? "Stop \(isOne ? "It" : "Them") Too" : nil }
    var title: String { isOne ? "\(verb) \(jobs.first?.shownLabel ?? "")?" : "\(verb) \(jobs.count) services?" }
    var names: [String] { isOne ? [] : EndQuestion.cut(jobs.map(\.shownLabel), Self.mostNames) }
    var hidden: String? { nil }
    var leftOut: [String] { EndQuestion.cut(refused, EndQuestion.mostRefused) }
    var spoken: String { ([title] + names + [warning] + leftOut).joined(separator: " ") }
    /// The helper starts and enables only what nobody but root can change, and much in /Applications others can.
    private static func maybeNot(_ what: String) -> String { "Prosper may not be able to \(what) it again; then an administrator can, with launchctl in Terminal." }
    var warning: String {
        var all: [String] = []
        switch action {
        case .start, .enable: break
        case .stop:
            let until = isOfMac ? "until this Mac starts again" : "until you log in again"
            let kept = jobs.filter(\.isKept).count, back = jobs.contains { $0.isKept && $0.plist == nil } ? until : until + (isOfMac ? " or you choose Start" : " or choose Start")
            if kept == jobs.count {
                all.append("macOS keeps \(isOne ? "it" : "them") running, so \(isOne ? "it stays" : "they stay") away only \(back). Disable keeps \(isOne ? "it" : "them") away for longer.")
            } else if kept > 0 {
                all.append("macOS keeps \(kept) of them running: \(kept == 1 ? "that one stays" : "those stay") away only \(back). Disable keeps them away for longer. The others are asked to end.")
            } else {
                all.append("\(isOne ? "It is" : "They are") asked to end. macOS may start \(isOne ? "it" : "them") again when something needs \(isOne ? "it" : "them").")
            }
            if isOfMac, jobs.contains(where: { $0.isKept && $0.plist != nil }) { all.append(Self.maybeNot("start")) }
        case .restart: all.append("\(isOne ? "It ends at once and is" : "They end at once and are") started again. What \(isOne ? "it is" : "they are") doing now is lost.")
        case .disable:
            all.append("macOS does not start \(isOne ? "it" : "them") \(isOfMac ? "by itself" : "at login") any more, until you enable \(isOne ? "it" : "them").")
            if isOfMac { all.append(Self.maybeNot("enable")) }
            if jobs.contains(where: { $0.pid != nil }) { all.append("What runs now goes on running.") }
        }
        if jobs.contains(where: \.isApple) { all.append("\(isOne ? "It is" : "Some are") part of macOS: something in macOS may stop working until \(action == .disable ? "you enable it and log in again" : "the next login").") }
        if isOfMac { all.append("It works for the whole Mac. macOS asks for an administrator's password.") }
        return all.joined(separator: " ")
    }
}

/// A line under the list: a service that is not as it was asked to be, and why.
struct ServiceNote: Equatable, Identifiable {
    /// The job's.
    let id: String
    let text: String
    /// What Try Again does; nil: it would be the same again.
    var again: LaunchAction?
}

/// One per window. It publishes a question, what it is at work on, and the lines.
@MainActor
final class ServiceActions: ObservableObject {
    struct Work: Equatable {
        let action: LaunchAction, job: LaunchJob
        var left = 0
        /// #3679
        var isOfMac: Bool { job.domain == .system }

        var text: String { "\(action.now) \(job.shownLabel)\u{2026}" + (left > 0 ? " \(left.formatted()) more to go." : "") + (isOfMac ? " macOS asks for an administrator's password." : "") }
    }
    /// How long the outcome is waited for, and how often it is looked at.
    static let patience = Duration.seconds(10), step = Duration.milliseconds(500)
    static let looks = 20
    /// After an error of launchctl: mostly nothing has changed.
    static let looksAfterError = 3

    @Published private(set) var question: ServiceQuestion?
    @Published private(set) var work: Work?
    @Published private(set) var notes: [ServiceNote] = []

    /// nil: nothing can be done. Only `goLive` gives one.
    var doer: LaunchDoer?
    /// #3679: for the jobs of the whole Mac. nil: they are left alone. Only the window gives one.
    var root: ServiceRoot?
    var rules = ServiceGuard.live
    var pause: ProcessInspectorModel.Pause = { try await Task.sleep(for: $0) }
    var announce: (String) -> Void = { _ in }, giveKeys: () -> Void = {}
    /// Shows the program with this number in the tab Processes, or says why not.
    var goTo: (Int32) -> String? = { _ in nil }
    /// The list has to be read again.
    var onChange: () -> Void = {}

    private var waiting: Task<Void, Never>?
    /// Goes up with each batch, and when one is given up: an older batch then does nothing more.
    private var turn = 0
    /// What the batch has not begun yet.
    private var rest: [LaunchJob] = []
    private var isStopped = false

    /// The window closed. What launchctl was already asked goes on; nothing new begins.
    func stop() {
        (isStopped, turn) = (true, turn + 1)
        waiting?.cancel()
        (waiting, question, work, notes, rest, doer, root) = (nil, nil, nil, [], [], nil, nil)
        (announce, giveKeys, goTo, onChange) = ({ _ in }, {}, { _ in nil }, {})
    }

    // MARK: what can be done

    /// nil: it can be done.
    /// - Parameter count: how many are chosen.
    func obstacle(_ action: LaunchAction, _ job: LaunchJob, of count: Int = 1) -> String? {
        if let root, job.domain == .system {
            if let why = root.whyNot() ?? ServiceRoot.obstacle(action, job, rules) { return why }
            if let work { return "Prosper waits for \(work.job.shownLabel)" }
            return count > 1 ? "it is a job of the whole Mac and needs a password of its own. Choose it alone" : nil
        }
        if let why = LaunchDoer.outside(job) { return why }
        if let work { return "Prosper waits for \(work.job.shownLabel)" }
        if doer == nil { return "macOS cannot be asked now" }
        return rules.refusal(action, job) ?? LaunchDoer.obstacle(action, job).map { why in
            // #3155: with Stop, only a job that does not run gets here in this state.
            action == .stop && job.isKept && job.state == .stopped ? why + ". macOS keeps it running, so only Disable keeps it away" : why
        }
    }

    /// The row menu's first part, for the chosen rows. The menu keeps its jobs, whatever is read while it is open.
    func entries(_ jobs: [LaunchJob]) -> [PlainList.Main.Entry?] {
        func entry(_ action: LaunchAction) -> PlainList.Main.Entry {
            let why = jobs.map { obstacle(action, $0, of: jobs.count) }, can = why.filter { $0 == nil }.count, first = why.compactMap { $0 }.first
            let count = jobs.count > 1 ? " \(can.formatted()) of \(jobs.count.formatted())" : ""
            let hint = can == 0 ? "\(action.verb) is not possible: \(first ?? "choose a service")" : action.hint + (first.map { ". Not all of them: \($0)" } ?? "")
                + (jobs.count == 1 && jobs.first?.domain == .system ? ". macOS asks for an administrator's password" : "")
            return .init(title: action.verb + count + (action.asks ? "\u{2026}" : ""), hint: hint, isEnabled: can > 0) { [weak self] in self?.ask(action, jobs) }
        }
        let states = Set(jobs.map(\.isDisabled)), untold = states.isEmpty || states.contains(nil)
        var all: [PlainList.Main.Entry?] = [entry(.start), entry(.stop), entry(.restart), nil]
        if untold || states.contains(true) { all.append(entry(.enable)) }
        if untold || states.contains(false) { all.append(entry(.disable)) }
        let one = jobs.count == 1 ? jobs.first : nil, isRunning = one?.pid != nil
        let hint = one == nil ? "Go to Program: choose one service" : isRunning ? "Show its program in the tab Processes" : "Go to Program is not possible: it does not run"
        return all + [nil, .init(title: "Go to Program", hint: hint, isEnabled: isRunning) { [weak self] in if let one { self?.go(one) } }]
    }

    func go(_ job: LaunchJob) {
        guard let pid = job.pid, question == nil, !isStopped, let why = goTo(pid) else { return }
        say([ServiceNote(id: job.id, text: "\(job.shownLabel): \(why)")])
    }

    // MARK: asking

    func ask(_ action: LaunchAction, _ jobs: [LaunchJob]) {
        guard question == nil, work == nil, !isStopped else { return }
        var able: [LaunchJob] = [], left: [(LaunchJob, String)] = []
        for job in jobs { if let why = obstacle(action, job, of: jobs.count) { left.append((job, why)) } else { able.append(job) } }
        let lines = left.map { ServiceNote(id: $0.id, text: "\($0.shownLabel) was left alone: \($1)") }
        guard !able.isEmpty else { return say(lines) }
        guard action.asks else {
            say(lines)
            return begin(action, able)
        }
        let new = ServiceQuestion(action: action, jobs: able, refused: left.map { "\($0.shownLabel) is left alone: \($1)" },
                                  canStop: action == .disable && able.contains { $0.domain == .user && obstacle(.stop, $0) == nil })
        question = new
        announce(new.spoken)
    }

    func answer(_ yes: Bool, stopsToo: Bool = false) {
        guard let asked = question else { return }
        question = nil
        giveKeys()
        guard yes, !isStopped else { return }
        begin(asked.action, asked.jobs, stopsToo: stopsToo && asked.canStop)
    }

    // MARK: doing

    private func begin(_ action: LaunchAction, _ jobs: [LaunchJob], stopsToo: Bool = false) {
        if let root, let job = jobs.first, job.domain == .system { return begin(action, job, root) }
        guard let doer, work == nil, let head = jobs.first else { return }
        let ids = Set(jobs.map(\.id))
        notes.removeAll { ids.contains($0.id) }
        turn += 1
        let turn = turn
        rest = Array(jobs.dropFirst())
        work = Work(action: action, job: head, left: rest.count)        // at once: no second batch gets in before the task begins
        waiting = Task { [weak self] in
            var done: [LaunchAction: [LaunchJob]] = [:], lines: [ServiceNote] = []
            for job in jobs {
                guard self?.next(turn, action, job) == true else { return }
                for step in stopsToo && self?.obstacleIgnoringWork(.stop, job) == nil ? [action, .stop] : [action] {
                    if step != action { self?.show(turn, step, job) }
                    // On its own: neither Cancel nor a closed window ends launchctl halfway.
                    let sending = Task { await doer.send(step, job) }
                    let sent = await sending.value
                    guard self?.isMine(turn) == true else { self?.onChange(); return }
                    let line = await self?.outcome(step, job, sent, doer)
                    guard self?.isMine(turn) == true else { return }
                    guard let line else { done[step, default: []].append(job); continue }
                    let before = step == action ? "" : "\(job.shownLabel) is disabled now. "
                    let after = step == action && stopsToo ? " It was not stopped either." : ""
                    lines.append(ServiceNote(id: job.id, text: before + line + after, again: step))
                    break
                }
            }
            self?.finish(turn, done, lines)
        }
    }

    /// #3679: one job of the whole Mac. What came of it the helper read from the list; the list here is read again all the same.
    private func begin(_ action: LaunchAction, _ job: LaunchJob, _ root: ServiceRoot) {
        guard work == nil else { return }
        notes.removeAll { $0.id == job.id }
        turn += 1
        let turn = turn, now = Work(action: action, job: job)
        (rest, work) = ([], now)
        announce(now.text)
        onChange()
        waiting = Task { [weak self] in
            let told = await root.run(action, job)
            guard let self, isMine(turn) else { self?.onChange(); return }
            switch told {
            case .done: finish(turn, [action: [job]], [])
            case .nothing: finish(turn, [:], [])
            case .line(let text): finish(turn, [:], [ServiceNote(id: job.id, text: "\(job.shownLabel): \(text)", again: action)])
            }
        }
    }

    private func isMine(_ turn: Int) -> Bool { turn == self.turn && !isStopped }

    private func obstacleIgnoringWork(_ action: LaunchAction, _ job: LaunchJob) -> String? {
        LaunchDoer.outside(job) ?? rules.refusal(action, job) ?? LaunchDoer.obstacle(action, job)
    }

    private func next(_ turn: Int, _ action: LaunchAction, _ job: LaunchJob) -> Bool {
        guard isMine(turn) else { return false }
        rest.removeAll { $0.id == job.id }
        show(turn, action, job)
        return true
    }

    private func show(_ turn: Int, _ action: LaunchAction, _ job: LaunchJob) {
        guard isMine(turn) else { return }
        work = Work(action: action, job: job, left: rest.count)
        onChange()
    }

    /// nil: it is as it was asked to be, by what was read. Else the line.
    private func outcome(_ action: LaunchAction, _ job: LaunchJob, _ sent: LaunchSent, _ doer: LaunchDoer) async -> String? {
        let name = job.shownLabel
        if case .refused(let why) = sent { return "\(name) was left alone: \(ProcessText.shown(why))" }
        let looks = sent == .accepted || sent == .late ? Self.looks : Self.looksAfterError, end = SuspendingClock.now + Self.patience
        var now: LaunchJob?
        for look in 0..<looks {
            if look > 0 {
                do { try await pause(Self.step) } catch { return nil }
            }
            now = await doer.look(action, job)
            if Task.isCancelled { return nil }
            if let now, LaunchDoer.isReached(action, job, now) { return nil }
            if SuspendingClock.now > end { break }
        }
        switch sent {
        case .forbidden: return "\(name) was not \(action.done): macOS does not allow it"
        case .failed(let words): return "\(name) was not \(action.done). macOS said: \(ProcessEnvironmentLine.cut(ProcessText.shown(words), 200))"
        case .late: return "\(name): macOS did not answer in time, and \(Self.state(action, job, now))"
        case .accepted, .refused: return "\(name): macOS said yes, but \(Self.state(action, job, now))"
        }
    }

    private static func state(_ action: LaunchAction, _ asked: LaunchJob, _ now: LaunchJob?) -> String {
        guard let now else { return "did not tell what became of it" }
        switch action {
        case .enable, .disable: return now.isDisabled == nil ? "did not tell whether it is \(action.done)" : "it is not \(action.done)"
        case .start, .stop, .restart: break
        }
        switch now.state {
        case .notTold: return "did not tell whether it runs"
        case .stopped, .notLoaded: return action == .restart ? "it ended and does not run again" : "it does not run. A short job may have ended already"
        case .running(let pid): return action == .stop && pid != asked.pid ? "it was started again" : action == .restart ? "it still runs as before" : "it still runs"
        }
    }

    private func finish(_ turn: Int, _ done: [LaunchAction: [LaunchJob]], _ lines: [ServiceNote]) {
        guard isMine(turn) else { return }
        (work, waiting) = (nil, nil)
        let words = LaunchAction.allCases.compactMap { action in
            done[action].map { "\($0.count == 1 ? $0.first?.shownLabel ?? "" : "\($0.count) services") \($0.count == 1 ? "was" : "were") \(action.done)" }
        }
        say(lines, first: words)
        onChange()
    }

    /// Escape in the list, or the button of the line. false: nothing is at work.
    @discardableResult
    func cancel() -> Bool {
        guard let work else { return false }
        turn += 1
        waiting?.cancel()
        let left = rest.map { ServiceNote(id: $0.id, text: "\($0.shownLabel) was left alone: you pressed Cancel") }
        (self.work, waiting, rest) = (nil, nil, [])
        let what = work.isOfMac ? "Without a password nothing was done; if you gave it, \(work.action.verb) goes on" : "What macOS was asked, \(work.action.verb), goes on"
        say([ServiceNote(id: work.job.id, text: "\(work.job.shownLabel): Prosper waits no longer. \(what)")] + left)
        onChange()
        return true
    }

    // MARK: the lines

    /// The job as the list has it now is what the new question is about.
    func again(_ note: ServiceNote, _ job: LaunchJob?) {
        guard let action = note.again, question == nil, work == nil else { return }
        guard let job else { return say([ServiceNote(id: note.id, text: "This service is not in the list any more")]) }
        ask(action, [job])
    }

    private func say(_ new: [ServiceNote], first: [String] = []) {
        if !new.isEmpty {
            let ids = Set(new.map(\.id))
            notes = notes.filter { !ids.contains($0.id) } + new
        }
        let words = first + (new.count <= 3 ? new.map(\.text) : ["\(new.count) services were not changed"])
        if !words.isEmpty { announce(words.joined(separator: ". ")) }
    }

    func clearNotes() { notes = [] }
    /// #3150
    func forget(_ id: String) { if notes.contains(where: { $0.id == id }) { notes.removeAll { $0.id == id } } }
    /// #3155: about something else than an action.
    func tell(_ id: String, _ text: String) { if !isStopped { say([ServiceNote(id: id, text: text)]) } }
}

// MARK: - Views

struct ServiceQuestionLayer: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var actions: ServiceActions

    var body: some View {
        if let question = actions.question {
            ProcessQuestionCard(question: question, answer: { actions.answer($0) }, answerAlso: { actions.answer(true, stopsToo: true) })
        }
    }
}

/// Where the tab Processes has the programs that were not ended.
struct ServiceResults: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var actions: ServiceActions
    let job: (String) -> LaunchJob?

    var body: some View {
        if let work = actions.work {
            ProcessResultBar(count: 1, clear: nil) {
                line(work.text)
                ProcessButton(title: "Cancel") { actions.cancel() }.help(work.isOfMac ? "Wait no longer. Without a password nothing is done" : "Wait no longer. What macOS was asked goes on")
            }
        }
        if !actions.notes.isEmpty {
            ProcessResultBar(count: actions.notes.count, clear: { actions.clearNotes() }) {
                LazyVStack(alignment: .leading, spacing: sz(4)) {
                    ForEach(actions.notes) { note in
                        HStack(spacing: sz(8)) {
                            line(note.text)
                            if let again = note.again {
                                ProcessButton(title: "Try Again", isOn: actions.work == nil) { actions.again(note, job(note.id)) }.help("\(again.verb) it once more")
                            }
                        }
                    }
                }
            }
        }
    }

    private func line(_ text: String) -> some View {
        Text(text).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).lineLimit(2).help(text)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
