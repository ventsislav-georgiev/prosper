import Dispatch
import Foundation
import ProsperControl
import ProtectedPrograms

/// #3152: which app an agent may use. A rule for Prosper's own tools and no wall: an agent has a shell with the person's
/// rights. This is the agent's side: it asks, it checks, and nothing here can say yes. That is AppPerson's, and `make` gives
/// out the only one, for the dialog and Settings.
///
/// An allowance belongs to a session (its dch master) and an app (AppWho). Everything of a session goes with it.
@MainActor package final class AppAllowed {
    package struct Limits: Sendable {
        /// A question nobody answers.
        package var question: Duration = .seconds(300)
        /// ProgramReader has 15 seconds of its own.
        package var reading: Duration = .seconds(20)
        package var keychain: Duration = .seconds(5)
        package init() {}
    }

    package enum Ask: Sendable {
        /// The switch is off.
        case off
        case ended
        /// Another app's question is open, or this session has too many programs being looked at.
        case busy
        /// The person said Don't Allow in this session.
        case refused
        case never(AppNever)
        case question(AppQuestion)
        case allowed(AppUse)
    }

    package enum Check: Sendable, Equatable {
        case allowed, off, ended
        /// Never asked, refused or taken back.
        case notAllowed
        /// That start of the program is over.
        case gone
        case never(AppNever)
    }

    package enum Closed: Sendable, Equatable { case answered, dropped, late, changed, sessionEnded, off }

    package enum Event: Sendable, Equatable {
        case asked(AppQuestion)
        case closed(AppQuestion.ID, Closed)
        /// These are over now: a block with one of them stops.
        case stopped(CallerSession.Master, [AppWho])
    }

    package typealias Watch = @MainActor (CallerSession.Master, _ ended: @escaping @MainActor @Sendable () -> Void) -> AnyObject

    fileprivate enum Grant { case session, kept }
    private struct Open { let question: AppQuestion, use: AppUse, until: ContinuousClock.Instant, clock: Task<Void, Never> }
    @MainActor private final class Held {
        var watch: AnyObject?, open: Open?, reading = 0
        var allowed: [AppWho: Grant] = [:], refused: Set<String> = []
    }

    /// At most this many looks at a program at once for one session, those included that never come back.
    nonisolated static let mostReading = 4

    package private(set) var isOn: Bool
    private let reads: AppReads, kept: AppKeptList, limits: Limits, watch: Watch
    private var sessions: [CallerSession.Master: Held] = [:]
    private var lastID = 0
    fileprivate var tell: @MainActor (Event) -> Void = { _ in }

    private init(isOn: Bool, reads: AppReads, store: any AppKeptStore, limits: Limits, watch: @escaping Watch) {
        (self.isOn, self.reads, self.limits, self.watch) = (isOn, reads, limits, watch)
        kept = AppKeptList(store: store, limit: limits.keychain)
    }

    /// Called once, where Prosper starts. The rule goes to the commands; the person's side to the dialog and Settings only.
    package static func make(isOn: Bool, reads: AppReads, store: any AppKeptStore, limits: Limits = .init(),
                             watch: @escaping Watch = AppAllowed.masterWatch) -> (rule: AppAllowed, person: AppPerson) {
        let rule = AppAllowed(isOn: isOn, reads: reads, store: store, limits: limits, watch: watch)
        return (rule, AppPerson(rule))
    }

    package static let masterWatch: Watch = { session, ended in
        CallerSession.MasterWatch(session, on: .main) { MainActor.assumeIsolated { ended() } }
    }

    // MARK: the agent's side

    /// Reads the program each time: what it is may have changed. A question that comes back is open until the person answers
    /// it, its session ends or its time is over; to learn the answer, ask again.
    package func ask(_ target: AppTarget, for asker: AppAsker) async -> Ask {
        guard isOn else { return .off }
        guard let held = hold(asker.session) else { return .ended }
        guard held.reading < Self.mostReading else { return .busy }
        held.reading += 1
        let reads = reads
        let found = await appWithin(limits.reading) {
            let found = await reads.look(target)
            await MainActor.run { held.reading -= 1 }
            return found
        }
        guard isOn else { return .off }
        guard sessions[asker.session] === held else { return .ended }
        guard let (facts, stamp) = found else { return .never(.judged(.tookTooLong)) }
        let lines: [ProgramVerdict.Line], box: Bool
        switch verdict(facts) {
        case .never(let reason): return .never(facts.isReplaced && reason == .unreadable ? .replaced : .judged(reason))
        case .ask(let more, let ownBuildBox): (lines, box) = (more, ownBuildBox)
        }
        guard let file = stamp else { return .never(.changed) }
        guard let who = AppWho(facts, file: file) else { return .never(.judged(.unreadable)) }

        // Always Allow: only what somebody vouches for, and nothing that has a line of its own.
        var mayKeep = false, isKept = false, problem: AppKeptProblem?
        if case .made = who, lines.isEmpty {
            switch await kept.load() {
            case .success(let apps): (mayKeep, isKept) = (true, apps.contains { $0.who == who })
            case .failure(let failure): problem = failure
            }
            guard isOn else { return .off }
            guard sessions[asker.session] === held else { return .ended }
        }
        guard reads.isAlive(asker.session) else { end(asker.session, .sessionEnded); return .ended }

        // From here on nothing waits.
        let use = AppUse(session: asker.session, target: target, who: who, facts: facts, file: file)
        if held.refused.contains(who.refused) { return .refused }
        if let grant = held.allowed[who], grant == .session || isKept { return .allowed(use) }
        if isKept {
            held.allowed[who] = .kept
            return .allowed(use)
        }
        if let open = held.open { return open.use.who == who ? .question(open.question) : .busy }
        lastID += 1
        let id = lastID, session = asker.session
        let question = AppQuestion(id: id, asker: asker, who: who, facts: facts, lines: lines, ownBuildBox: box, mayKeep: mayKeep, problem: problem)
        let until = ContinuousClock.now + limits.question
        held.open = Open(question: question, use: use, until: until, clock: Task { [weak self] in
            try? await Task.sleep(until: until, clock: .continuous)
            if !Task.isCancelled { self?.close(id, of: session, .late) }
        })
        tell(.asked(question))
        return .question(question)
    }

    /// Before every use. It reads no signature: the same start of the program, the same file, and what is known of it judged
    /// again, so that a "never" of now counts more than any allowance.
    package func check(_ use: AppUse) -> Check {
        guard isOn else { return .off }
        guard let held = sessions[use.session] else { return .ended }
        guard reads.isAlive(use.session) else { end(use.session, .sessionEnded); return .ended }
        guard held.allowed[use.who] != nil else { return .notAllowed }
        guard runs(use) else { return .gone }
        if let never = never(use) { return .never(never) }
        return .allowed
    }

    /// Whether something may be dragged from one app to the other: both are allowed for this one session.
    package func checkDrag(from: AppUse, to: AppUse) -> Check {
        guard from.session == to.session else { return .notAllowed }
        let first = check(from)
        return first == .allowed ? check(to) : first
    }

    /// The agent asks no more. This only takes a question away.
    package func drop(_ id: AppQuestion.ID, of session: CallerSession.Master) { close(id, of: session, .dropped) }

    // MARK: what both sides use

    private func verdict(_ facts: ProgramFacts) -> ProgramVerdict { .of(facts, for: .using, notedCopies: reads.notedCopies()) }

    private func runs(_ use: AppUse) -> Bool {
        guard case .running(let token) = use.target else { return true }
        return reads.isRunning(token)
    }

    /// Why it is no longer what was looked at, or no longer to be used at all.
    private func never(_ use: AppUse) -> AppNever? {
        guard reads.stamp(use.file.path) == use.file else { return .changed }
        var facts = use.facts
        // Of a program that has ended nobody can say it; the next start is read from the beginning.
        if runs(use) { facts.session = reads.part(use.target) }
        if case .never(let reason) = verdict(facts) { return .judged(reason) }
        return nil
    }

    private func hold(_ session: CallerSession.Master) -> Held? {
        guard reads.isAlive(session) else { end(session, .sessionEnded); return nil }
        if let held = sessions[session] { return held }
        let held = Held()
        sessions[session] = held
        held.watch = watch(session) { [weak self] in self?.end(session, .sessionEnded) }
        return sessions[session] === held ? held : nil   // it may have ended at once
    }

    private func end(_ session: CallerSession.Master, _ why: Closed) {
        close(sessions[session]?.open?.question.id, of: session, why)
        guard let held = sessions.removeValue(forKey: session), !held.allowed.isEmpty else { return }
        tell(.stopped(session, Array(held.allowed.keys)))
    }

    private func close(_ id: AppQuestion.ID?, of session: CallerSession.Master, _ why: Closed) {
        guard let held = sessions[session], let open = held.open, open.question.id == id else { return }
        held.open = nil
        open.clock.cancel()
        tell(.closed(open.question.id, why))
    }

    /// For tests: what is there of all sessions.
    var remaining: (sessions: Int, questions: Int, allowances: Int, refusals: Int, reading: Int) {
        let all = sessions.values
        return (all.count, all.filter { $0.open != nil }.count, all.map(\.allowed.count).reduce(0, +), all.map(\.refused.count).reduce(0, +),
                all.map(\.reading).reduce(0, +))
    }

    // MARK: the person's side, through AppPerson only

    fileprivate func answer(_ id: AppQuestion.ID, _ answer: AppPerson.Answer, isOwnBuild: Bool) async -> AppPerson.Answered {
        guard let (session, held) = sessions.first(where: { $0.value.open?.question.id == id }), let open = held.open else { return .tooLate }
        guard reads.isAlive(session) else { end(session, .sessionEnded); return .tooLate }
        guard ContinuousClock.now < open.until else { close(id, of: session, .late); return .tooLate }
        let who = open.use.who
        if answer == .dontAllow {
            held.refused.insert(who.refused)
            let was = held.allowed.removeValue(forKey: who)   // allowed for always meanwhile, in another session
            close(id, of: session, .answered)
            if was != nil { tell(.stopped(session, [who])) }
            return .done
        }
        guard open.question.ownBuildBox == nil || isOwnBuild else { return .tickTheBox }
        guard answer == .thisSession || open.question.mayKeep else { return .notOffered }
        if let never = never(open.use) {
            close(id, of: session, .changed)
            return .never(never)
        }
        held.allowed[who] = answer == .always ? .kept : .session
        close(id, of: session, .answered)
        guard answer == .always, case .made(let bundleID, let team) = who else { return .done }
        guard let problem = await kept.add(AppKept(bundleID: bundleID, team: team, name: open.question.app, since: Date())) else { return .done }
        // The person did say yes for this session. Taken back meanwhile, there is nothing to change.
        if sessions[session] === held, held.allowed[who] == .kept { held.allowed[who] = .session }
        return .onlyThisSession(problem)
    }

    fileprivate func set(isOn new: Bool) {
        guard new != isOn else { return }
        isOn = new
        for session in Array(sessions.keys) { end(session, .off) }
        kept.forget()
    }

    fileprivate func keptApps() async -> Result<[AppKept], AppKeptProblem>? {
        guard isOn else { return nil }
        let apps = await kept.load()
        return isOn ? apps : nil
    }

    /// One app for one session. What is allowed for always stays so.
    fileprivate func takeBack(_ who: AppWho, of session: CallerSession.Master) {
        guard let held = sessions[session], held.allowed.removeValue(forKey: who) != nil else { return }
        tell(.stopped(session, [who]))
    }

    /// nil: every one, those for one session too.
    fileprivate func takeBack(_ who: AppWho?) async -> AppPerson.TakenBack {
        guard isOn else { return .off }
        // It counts no more before anything waits, and before a block is told.
        kept.mark(who)
        for (session, held) in sessions {
            let over = held.allowed.filter { who == nil || ($0.value == .kept && $0.key == who) }.map(\.key)
            guard !over.isEmpty else { continue }
            over.forEach { held.allowed[$0] = nil }
            tell(.stopped(session, over))
        }
        return await kept.remove(who).map(AppPerson.TakenBack.onlyUntilProsperEnds) ?? .done
    }
}

/// #3152: one app an agent was allowed to use, as it was looked at. Only the rule makes one, and holding one allows nothing:
/// `check` says whether it still counts.
package struct AppUse: Sendable {
    package let session: CallerSession.Master, target: AppTarget, who: AppWho
    fileprivate let facts: ProgramFacts, file: AppStamp

    fileprivate init(session: CallerSession.Master, target: AppTarget, who: AppWho, facts: ProgramFacts, file: AppStamp) {
        (self.session, self.target, self.who, self.facts, self.file) = (session, target, who, facts, file)
    }
}

/// #3152: the person's side: the dialog and Settings. Its init is this file's, so nobody can make a second one, and the rule
/// has no way to it. Never hand it to a command.
@MainActor package final class AppPerson {
    package enum Answer: Sendable, Equatable { case dontAllow, thisSession, always }

    package enum Answered: Sendable, Equatable {
        case done
        /// Allowed for this session; Always could not be kept.
        case onlyThisSession(AppKeptProblem)
        /// The question is over: answered, dropped, too old, or its session has ended. Nothing was allowed.
        case tooLate
        /// The question stays open for these two.
        case tickTheBox, notOffered
        /// The app is another one than the question showed. Nothing was allowed.
        case never(AppNever)
    }

    package enum TakenBack: Sendable, Equatable {
        case done, off
        /// It counts no more now, but the Keychain still holds it.
        case onlyUntilProsperEnds(AppKeptProblem)
    }

    private let rule: AppAllowed
    fileprivate init(_ rule: AppAllowed) { self.rule = rule }

    /// Told on the main thread, after the change.
    package func listen(_ tell: @escaping @MainActor (AppAllowed.Event) -> Void) { rule.tell = tell }

    package func answer(_ id: AppQuestion.ID, _ answer: Answer, isOwnBuild: Bool = false) async -> Answered {
        await rule.answer(id, answer, isOwnBuild: isOwnBuild)
    }

    /// Off ends every question and allowance; nothing is read until it is on again.
    package func set(isOn: Bool) { rule.set(isOn: isOn) }

    /// For Settings; nil: the switch is off.
    package func kept() async -> Result<[AppKept], AppKeptProblem>? { await rule.keptApps() }
    package func takeBack(_ app: AppKept) async -> TakenBack { await rule.takeBack(app.who) }
    /// Told as `.stopped`; a new use asks again.
    package func takeBack(_ who: AppWho, of session: CallerSession.Master) { rule.takeBack(who, of: session) }
    /// Those for one session too.
    package func takeBackAll() async -> TakenBack { await rule.takeBack(nil) }
}
