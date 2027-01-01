import Foundation
import ProsperControl
import ProsperEngineKernel
import StatsCore

// #3632: procs.end, procs.suspend, procs.resume and procs.background. An agent asks, the person answers, and what is done goes the
// way of the window's own End (ProcessActions): there is no other way to a signal here. Each yes is for one program, known by its
// number and its start, and for one act. What is refused is refused before anybody is asked, and looked at again after the yes (`consent`, which #3633 uses too).

@MainActor
enum ControlProcessActs {
    /// The question, and what an act reaches. Rows give their own.
    static var desk = PersonAskDesk.shared
    static var signals: () -> ProcessSignals = { ProcessSignals(apps: .live) }
    static var isAllowed: () -> Bool = { EngineSettings.current.agentControlEnabled }
    static var pause: ProcessInspectorModel.Pause = { try await Task.sleep(for: $0) }
    /// How often a program is looked at until the act is seen or its time is over.
    nonisolated static let step = Duration.milliseconds(100)

    static func run(_ action: ProcessAction, _ registry: ControlRegistry, _ args: [String: ControlJSON]) async throws -> ControlJSON {
        let signals = signals()
        switch try await consent(registry, args, action, signals, { question(action, $0, isApp: $1, session: $2) }) {
        case .none(let answer): return answer
        case .given(let now, let all):
            // No step between the last look and the act lets go of the main thread.
            let (outcome, seen) = await act(action, now, all, signals)
            return answer(now.id, outcome, seen ?? gone(now))
        }
    }

    enum Outcome: String, CaseIterable { case done, unchanged, refused, gone, denied, unanswered }

    /// What a question came to: the program and all others as they are after the yes, or the answer for the agent.
    enum Consent { case given(ProcessRow, [ProcessRow]), none(ControlJSON) }

    /// #3633: the one way to a yes, also for what only reads: refused before the question, asked, and looked at again.
    /// `action`: whose refusals hold. `question`: of the program, whether it is an app, and the sentence about its session.
    static func consent(_ registry: ControlRegistry, _ args: [String: ControlJSON], _ action: ProcessAction, _ signals: ProcessSignals,
                        _ question: (ProcessRow, Bool, String?) -> PersonAsk) async throws -> Consent {
        let asked = try ProcessTarget(args)
        guard asked.started != nil else { throw ControlError("argument 'started' is missing") }
        let caller = PersonAsk.Caller(registry, desk.person)
        // Nothing of the person's programs is looked at for one who is refused anyway.
        if caller == .elsewhere { throw PersonAsk.Why.elsewhere.error }
        let (row, _, session) = try await look(asked, action, signals, registry.sessionFolders)
        switch await desk.ask(question(row, signals.apps.isApp(row.id.pid), session), from: caller) {
        case .yes: break
        case .no: return .none(answer(row.id, .denied, "the question was denied: nothing was done"))
        case .unanswered: return .none(answer(row.id, .unanswered, "nobody answered within \(Int(PersonAskDesk.time)) seconds: nothing was done"))
        case .notAsked(let why): throw why.error
        }

        guard signals.start(row.id.pid) == row.id.startedMicroseconds else { return .none(answer(row.id, .gone, gone(row))) }
        let (now, all, _) = try await look(asked, action, signals, registry.sessionFolders)
        guard now.id == row.id else { return .none(answer(row.id, .gone, gone(row))) }
        guard !Task.isCancelled else { return .none(answer(row.id, .denied, "the caller has gone: nothing was done")) }
        return .given(now, all)
    }

    static func answer(_ id: ProcessIdentity, _ outcome: Outcome, _ seen: String, _ more: [String: ControlJSON] = [:]) -> ControlJSON {
        .object(["pid": .number(Double(id.pid)), "started": .string(ProcessTarget.text(id)), "done": .bool(outcome == .done),
                 "outcome": .string(outcome.rawValue), "seen": .string(OutsideText.shown(seen, max: 600))].merging(more) { first, _ in first })
    }

    private static func gone(_ row: ProcessRow) -> String { "\(EndTarget(id: row.id, name: row.shownName).label) had ended before anything was done" }

    // MARK: what is refused before the question, and again after the yes

    /// The program, all others of one reading, and the sentence about its session; what is refused is thrown with the window's own sentence.
    private static func look(_ asked: ProcessTarget, _ action: ProcessAction, _ signals: ProcessSignals,
                             _ folders: @escaping @Sendable () -> [String]) async throws -> (ProcessRow, [ProcessRow], session: String?) {
        guard isAllowed() else { throw ControlError(ControlChanges.offError) }
        let reader = ControlProcesses.reader
        let (found, rows, session) = try await ControlProcesses.one {
            Result {
                let found = try asked.find(reader.sessions.calls)
                var table = reader.table()
                guard let rows = table.read() else { throw ControlError(ControlProcesses.noList) }
                return (found, rows, rows.first { $0.id == found.id }.flatMap { inSession($0, rows, reader.sessions, folders) })
            }
        }.get()
        guard isAllowed() else { throw ControlError(ControlChanges.offError) }
        guard let row = rows.first(where: { $0.id == found.id }) else { throw ControlError("the program with the number \(asked.pid) ended while it was read") }
        let why = refusal(action, row, rows, signals) ?? (found.isOurs ? nil : "belongs to another user")
        if let why { throw ControlError(EndNote.refused(EndTarget(id: row.id, name: row.shownName), why).text) }
        return (row, rows, session)
    }

    /// Whose work it is, when it runs in a session: its name alone does not say so.
    private nonisolated static func inSession(_ row: ProcessRow, _ rows: [ProcessRow], _ sessions: ProcessSessions, _ folders: () -> [String]) -> String? {
        let byPID = Dictionary(rows.map { ($0.id.pid, $0) }, uniquingKeysWith: { first, _ in first })
        var line = [row], seen: Set<Int32> = [row.id.pid]
        while let above = line.last.flatMap({ byPID[$0.parentPID] }), seen.insert(above.id.pid).inserted { line.append(above) }
        guard line.contains(where: ProcessSessions.isDch) else { return nil }
        let found = sessions.find(line, folders: folders(), known: [])
        guard let place = found.masterOf[row.id] else { return nil }
        return found.masters[place].name.map { "It runs in the session “\(PersonAskWords.name($0))”." } ?? "It runs in an agent session."
    }

    static func refusal(_ action: ProcessAction, _ row: ProcessRow, _ rows: [ProcessRow], _ signals: ProcessSignals) -> String? {
        let pid = row.id.pid, actions = ProcessActions(signals: signals, pause: pause)
        actions.take(rows, [])
        if let why = actions.obstacle(action, [row.id]) { return why }
        // The window lets the person end these after a question. An agent is not to ask for them.
        // The path of a dch gives the sentence that the rest of Prosper has for it.
        if holdsSessions(row, rows) { return KillProcessSupport.ruleRefusal(path: "/dch", isOfMacOS: { _ in false }, isOfProsper: { _ in false }) }
        if let why = KillProcessSupport.ruleRefusal(path: row.path, isOfMacOS: { _ in false }, isOfProsper: ProcessBackgroundCalls.isOfProsper) { return why }
        if let why = signals.suspendRefusal(pid) {
            let base = row.name.split(separator: "/").last.map(String.init) ?? row.name
            return KillProcessSupport.neededToResume[base] == nil ? why : "protected: \(ProcessText.shown(base))"
        }
        if case .background(let on) = action, signals.isInBackground(pid) == on { return on ? "it is in the background already" : "it is not in the background" }
        return nil
    }

    /// dch, what runs directly in it (the agent of a session), and all above it.
    private static func holdsSessions(_ row: ProcessRow, _ rows: [ProcessRow]) -> Bool {
        rows.contains { $0.id.pid == row.parentPID && ProcessSessions.isDch($0) } || ([row] + FlatTree.branch(of: [row.id], in: rows)).contains(where: ProcessSessions.isDch)
    }

    // MARK: the words

    static func question(_ action: ProcessAction, _ row: ProcessRow, isApp: Bool, session: String? = nil) -> PersonAsk {
        let since = row.id.started.formatted(date: .abbreviated, time: .shortened)
        var after = ""
        let words: (wants: String, yes: String)
        switch action {
        case .forceEnd: (words, after) = (("wants to force", "Force End"), " to end")
        case .suspend: words = ("wants to pause", "Pause")
        case .resume: words = ("wants to resume", "Resume")
        case .background(true): words = ("wants to slow down", "Slow Down")
        case .background(false): (words, after) = (("wants to run", "Full Speed"), " at full speed again")
        case .end, .restart, .lower: words = ("wants to end", "End")
        }
        let asked = EndQuestion(action: action, targets: [EndTarget(id: row.id, name: row.shownName)], refused: [], apps: isApp ? 1 : 0)
        return PersonAsk(wants: words.wants, subject: row.name, after: after, facts: facts(row, session),
                         place: row.path, warning: asked.warning, yes: words.yes)
    }

    static func facts(_ row: ProcessRow, _ session: String?) -> [String] {
        let since = row.id.started.formatted(date: .abbreviated, time: .shortened)
        return ["Process \(row.id.pid), running since \(since)."] + [session].compactMap { $0 }
    }

    // MARK: the act

    /// The window's own way, without its question: that was the person's yes. nil: it had ended.
    private static func act(_ action: ProcessAction, _ row: ProcessRow, _ all: [ProcessRow], _ signals: ProcessSignals) async -> (Outcome, String?) {
        let target = EndTarget(id: row.id, name: row.shownName), pid = row.id.pid, pause = pause
        func isThere() -> Bool { signals.start(pid) == row.id.startedMicroseconds }
        func isSeen() -> Bool { action.suspends.map { signals.isSuspended(pid) == $0 } ?? false || !isThere() }
        let look: @MainActor @Sendable () -> Bool = { isSeen() }
        let actions = ProcessActions(signals: signals, pause: { time in
            var left = time
            while left > .zero, await !look() {
                try await pause(step)
                left -= step
            }
        })
        actions.take(all, [])
        let (waited, over) = AsyncStream.makeStream(of: Void.self)
        actions.onWaited = { over.finish() }
        if case .background(let on) = action {
            actions.toggleBackground([row.id])
            guard isThere() else { return (.gone, nil) }
            if signals.isInBackground(pid) == on { return (.done, "\(target.label) was \(action.done)") }
            return (.refused, actions.notes.first?.text ?? "\(target.label) was left alone: macOS did not change it")
        }
        actions.ask(action, [row.id])
        actions.answer(true)
        if actions.waits.isEmpty {      // nothing was sent
            return isThere() ? (.refused, actions.notes.first?.text ?? "\(target.label) was left alone") : (.gone, nil)
        }
        for await _ in waited {}
        defer { actions.stop() }
        if !isThere() { return (action.ends ? .done : .gone, "\(target.label) has ended") }
        if let suspends = action.suspends, signals.isSuspended(pid) == suspends { return (.done, "\(target.label) was \(action.done)") }
        return (.unchanged, actions.notes.first?.text ?? "the caller went before the end was seen")
    }
}

extension ControlRegistry {
    static func registerProcessActs(_ r: inout ControlRegistry) {
        func add(_ name: String, _ summary: String, _ more: [String: ControlArg] = [:], _ action: @escaping @Sendable ([String: ControlJSON]) -> ProcessAction) {
            let args = [
                "pid": ControlArg(type: "number", required: true, summary: "the program's number, from procs.list"),
                "started": ControlArg(type: "string", required: true, summary: "its started from procs.list: another program that has the number by now is refused"),
            ].merging(more) { first, _ in first }
            let rules = " The person is asked each time and has 60 seconds; your session and the program stand in the question. Answers {pid, started, done, outcome (done, unchanged, refused (by macOS), gone, denied, unanswered), seen (what was seen, in words)}. If the answer does not come in time, look with procs.list before you ask again. An error means that nothing was done: a program that is protected, another user's, Prosper's or holds agent sessions; a locked screen; a call from another device; another question that is open; or two denials within ten minutes. After a denial do not ask again: tell the person why you need it. Only the person's own programs, while Process Inspector is on."
            var command = ControlCommand(name: name, summary: summary + rules, args: args, mutates: true,
                                         run: { _, _ in throw ControlError("\(name) waits for the person: send it through the control channel") },
                                         runAsync: { try await ControlProcessActs.run(action($1), $0, $1) })
            command.endsWithCaller = true
            command.namesCaller = true
            r.register(command)
        }
        add("procs.end", "Ask the person to end one program: it is asked to quit, and up to 5 seconds later you are told whether it has ended.",
            ["force": ControlArg(type: "boolean", summary: "true: it ends at once and cannot save anything; the question says so. First try without it")]) {
            $0["force"] == .bool(true) ? .forceEnd : .end
        }
        add("procs.suspend", "Ask the person to pause one program: it stands still until it is resumed.") { _ in .suspend }
        add("procs.resume", "Ask the person to let a paused program go on.") { _ in .resume }
        add("procs.background", "Ask the person to slow one program down, so that other programs go first, or to let it run at full speed again.",
            ["on": ControlArg(type: "boolean", required: true, summary: "true: slow it down; false: full speed again")]) {
            .background($0["on"] == .bool(true))
        }
    }
}
