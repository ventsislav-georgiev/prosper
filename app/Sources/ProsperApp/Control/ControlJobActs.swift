import Foundation
import ProsperControl
import ProsperEngineKernel
import StatsCore

// #3647: jobs.control. An agent asks to start, stop, restart, enable or disable one of the person's own background jobs, the person
// answers, and what is done goes the way of the tab Services (ServiceActions, LaunchDoer): there is no other way to launchd here.
// The question and its rules are those of ControlProcessActs, and its denials count with these. Nothing is done that the agent's
// own shell could not do as the same user: only jobs that are known already, no file is written, and no path comes from the agent.

@MainActor
enum ControlJobActs {
    /// Rows give their own.
    static var rules = ServiceGuard.live
    static var doer: (LaunchJobReader) -> LaunchDoer = { LaunchDoer.live($0) }
    static var pause: ProcessInspectorModel.Pause = { try await Task.sleep(for: $0) }

    enum Outcome: String, CaseIterable { case done, unchanged, refused, changed, gone, denied, unanswered }

    nonisolated static func word(_ action: LaunchAction) -> String { action.verb.lowercased() }

    static func run(_ registry: ControlRegistry, _ args: [String: ControlJSON]) async throws -> ControlJSON {
        let label = try ControlSessions.required(args, "label"), asked = try ControlSessions.required(args, "action")
        guard let action = LaunchAction.allCases.first(where: { word($0) == asked }) else {
            throw ControlError("argument 'action' must be one of \(LaunchAction.allCases.map(word).joined(separator: ", "))")
        }
        let desk = ControlProcessActs.desk, caller = PersonAsk.Caller(registry, desk.person)
        // Nothing of the person's jobs is looked at for one who is refused anyway.
        if caller == .elsewhere { throw PersonAsk.Why.elsewhere.error }
        try mayGoOn()
        let reader = ControlProcesses.macTools.jobs(), (reading, began) = try await ControlProcesses.jobs(reader)
        let job = try find(label, reading)
        try await check(action, job, reader)
        let question = question(action, job, try await program(job, began))
        try mayGoOn()
        func answer(_ outcome: Outcome, _ seen: String) -> ControlJSON {
            .object(["label": .string(OutsideText.shown(job.label, max: 255)), "done": .bool(outcome == .done),
                     "outcome": .string(outcome.rawValue), "seen": .string(OutsideText.shown(seen, max: 600))])
        }
        switch await desk.ask(question, from: caller) {
        case .yes: break
        case .no: return answer(.denied, "the question was denied: nothing was done")
        case .unanswered: return answer(.unanswered, "nobody answered within \(Int(PersonAskDesk.time)) seconds: nothing was done")
        case .notAsked(let why): throw why.error
        }

        let again = own(job.label, try await ControlProcesses.jobs(reader).reading)
        guard let now = again.first else { return answer(.gone, "\(job.shownLabel) was not there any more: nothing was done") }
        guard again.count == 1, isSame(now, job) else {
            return answer(.changed, "the file or the program of \(job.shownLabel) changed while the question stood: nothing was done")
        }
        try await check(action, now, reader)
        // No step between these and the act lets go of the main thread; LaunchDoer looks at the job once more.
        try mayGoOn()
        guard !Task.isCancelled else { return answer(.denied, "the caller has gone: nothing was done") }
        let (outcome, seen) = await act(action, now, reader)
        return answer(outcome, seen)
    }

    private static func mayGoOn() throws {
        guard ControlProcessActs.isAllowed() else { throw ControlError(ControlChanges.offError) }
        guard ControlProcesses.isOn() else { throw ControlError(ControlProcesses.off) }
    }

    // MARK: which job

    private static func own(_ label: String, _ reading: LaunchReading) -> [LaunchJob] { reading.jobs.filter { $0.domain == .user && $0.label == label } }

    /// The label as it is, or as the answers write it. One that two files have is nobody's: launchd knows only one of them.
    private static func find(_ label: String, _ reading: LaunchReading) throws -> LaunchJob {
        var found = own(label, reading)
        if found.isEmpty { found = reading.jobs.filter { $0.domain == .user && OutsideText.shown($0.label, max: 255) == label } }
        if found.count > 1 {
            let files = found.prefix(5).map { $0.plist.map { OutsideText.shown($0.path, max: 300) } ?? "one without a file" }
            throw ControlError("\(found.count) jobs have this label, so it is not known which one is meant, and nothing was done: \(files.joined(separator: ", "))")
        }
        if let job = found.first { return job }
        if let job = reading.jobs.first(where: { $0.label == label }), let why = LaunchDoer.outside(job) { throw leftAlone(job, why) }
        throw ControlError(reading.unread.isEmpty && reading.untold.isEmpty ? "no job has this label: ask jobs.list" : "no job has this label, but not all jobs could be read: try again")
    }

    /// The file, the program and its arguments, as the person was asked about them.
    private static func isSame(_ now: LaunchJob, _ asked: LaunchJob) -> Bool {
        now.plist == asked.plist && now.program == asked.program && now.signedPath == asked.signedPath && now.arguments == asked.arguments
    }

    // MARK: what is refused before the question, and again after the yes

    private static func leftAlone(_ job: LaunchJob, _ why: String) -> ControlError { ControlError("\(job.shownLabel) was left alone: \(why)") }

    private static func check(_ action: LaunchAction, _ job: LaunchJob, _ reader: LaunchJobReader) async throws {
        // The window lets the person change a job of macOS after a question. An agent is not to ask for it.
        if isOfMacOS(job) { throw leftAlone(job, "it is part of macOS") }
        if let why = actions(reader).obstacle(action, job) { throw leftAlone(job, why) }
        // The window knows a job of the sessions by its command; here also by what runs below it.
        guard let pid = job.pid else { return }
        let programs = ControlProcesses.reader
        let rows = try await ControlProcesses.one { () -> [ProcessRow]? in
            var table = programs.table()
            return table.read()
        }
        guard let rows else { throw ControlError(ControlProcesses.noList) }
        guard let row = rows.first(where: { $0.id.pid == pid }) else { return }
        if ([row] + FlatTree.branch(of: [row.id], in: rows)).contains(where: ProcessSessions.isDch),
           let why = KillProcessSupport.ruleRefusal(path: "/dch", isOfMacOS: { _ in false }, isOfProsper: { _ in false }) { throw leftAlone(job, why) }
    }

    /// Wider than the window's: also one that only calls itself so.
    private static func isOfMacOS(_ job: LaunchJob) -> Bool {
        job.isApple || job.label.lowercased().hasPrefix("com.apple.") || job.plist?.path.hasPrefix("/System/") == true
    }

    private static func actions(_ reader: LaunchJobReader) -> ServiceActions {
        let actions = ServiceActions()
        (actions.rules, actions.doer, actions.pause) = (rules, doer(reader), pause)
        return actions
    }

    // MARK: the words

    enum Program: Equatable { case known(String), notTold(String) }

    /// By the rules of jobs.get: a broken file can have a whole command line with its secrets where the path belongs.
    private static func program(_ job: LaunchJob, _ began: Date) async throws -> Program {
        guard case .object(let row)? = try await ControlProcesses.rows([job], began).first else { return .notTold("it was not read") }
        if row["program"] != nil, let path = job.signedPath { return .known(path) }
        guard case .array(let unknown)? = row["unknown"] else { return .notTold("it was not read") }
        for case .object(let one) in unknown where one["what"] == .string("program") { if case .string(let why)? = one["why"] { return .notTold(why) } }
        return .notTold("it was not read")
    }

    static func question(_ action: LaunchAction, _ job: LaunchJob, _ program: Program) -> PersonAsk {
        var facts: [String]
        switch program {
        case .known(let path):
            let short = path.count > 300 ? path.prefix(140) + "…" + path.suffix(140) : path
            facts = ["It runs “\(PersonAskWords.name(short, most: 300))”."]
        case .notTold(let why): facts = ["What it runs is not known: \(why)."]
        }
        // That there are some, never which: with a shell or an interpreter they are what counts.
        if job.arguments.count > 1 { facts.append("It gets arguments, which are not shown here because they can hold secrets.") }
        if action == .start, job.state == .notLoaded {
            facts.append("macOS has not loaded it. Start loads its file, and from then on it also runs by the rules in it.")
        }
        facts.append(job.plist == nil ? "It has no file in the usual folders: an app or macOS has registered it." : "Its file is here:")
        let asked = ServiceQuestion(action: action, jobs: [job]).warning
        return PersonAsk(wants: "wants to \(word(action))", subject: job.label, facts: facts, place: job.plist?.path,
                         warning: asked.isEmpty ? action.hint + "." : asked, yes: action.verb)
    }

    // MARK: the act

    /// The window's own way, without its question: that was the person's yes.
    private static func act(_ action: LaunchAction, _ job: LaunchJob, _ reader: LaunchJobReader) async -> (Outcome, String) {
        let actions = actions(reader), (waited, over) = AsyncStream.makeStream(of: Void.self)
        defer { actions.stop() }
        actions.onChange = { [weak actions] in if actions?.work == nil { over.finish() } }
        actions.ask(action, [job])
        actions.answer(true)        // Start and Enable have no question
        if actions.work != nil { for await _ in waited {} }
        // Only a caller that went ends the wait before the work.
        if actions.work != nil { return (.unchanged, "the caller went before the outcome was seen: what macOS was asked goes on") }
        guard let note = actions.notes.first?.text else { return (.done, "\(job.shownLabel) was \(action.done)") }
        let before = "\(job.shownLabel) was left alone: "
        return (note == before + LaunchDoer.changed ? .changed : note.hasPrefix(before) ? .refused : .unchanged, note)
    }
}

extension ControlRegistry {
    static func registerJobActs(_ r: inout ControlRegistry) {
        let name = "jobs.control"
        var command = ControlCommand(
            name: name,
            summary: "Ask the person to start, stop, restart, enable or disable one of their own background jobs. The person is asked each time and has 60 seconds; your session, the job, its program and its file stand in the question. Answers {label, done, outcome (done, unchanged (macOS was asked, but the job is not as you wanted), refused, changed (its file or program, while the question stood), gone, denied, unanswered), seen (what was seen, in words)}, up to half a minute after the yes. If the answer does not come in time, look with jobs.get before you ask again. An error means that nothing was done: a job of the whole Mac, of macOS, of Prosper or one that holds agent sessions; a label that two files have; an action that makes no sense for it now; a locked screen; a call from another device; another question that is open; or two denials within ten minutes, those of procs.end and its like counted too. After a denial do not ask again: tell the person why you need it. Only while Process Inspector is on.",
            args: [
                "label": ControlArg(type: "string", required: true, summary: "its label, from jobs.list with domain user"),
                "action": ControlArg(type: "string", required: true, allowed: LaunchAction.allCases.map(ControlJobActs.word),
                                     summary: "start: run it now; stop: end it, macOS may start it again; restart: end it and run it again; enable: macOS may start it again at login or when it is needed; disable: macOS does not start it any more, what runs goes on"),
            ], mutates: true,
            run: { _, _ in throw ControlError("\(name) waits for the person: send it through the control channel") },
            runAsync: { try await ControlJobActs.run($0, $1) })
        command.endsWithCaller = true
        command.namesCaller = true
        r.register(command)
    }
}
