import ProcessHelperAppSide
import ProsperEngineKernel
import StatsCore

/// #3670: the programs of root and of other users that one question is about, with the numbers the root helper gets. Read once, for the question.
struct OthersAsked: Equatable {
    struct One: Equatable {
        let target: EndTarget, program: HelperActProgram
        var isOfMacOS = false
        /// #3671: the person's own, here only because macOS lets nobody else raise its priority.
        var isOwn = false
        /// #3671: it gets a higher priority than it has.
        var raises = false
    }
    /// In the order of the rows: what the card lists is what is sent.
    var ones: [One] = []
    /// More than one run takes. Nothing is done to these.
    var rest: [String] = []

    var ids: [ProcessIdentity] { ones.map(\.target.id) }
    var labels: [String] { ones.map(\.program.label) }
    var tooMany: String? {
        guard !rest.isEmpty else { return nil }
        return "Left out, because one password is for \(HelperActRun.mostPrograms) programs at most: " + EndQuestion.cut(rest, EndQuestion.mostNames).joined(separator: ", ")
    }
}

extension EndQuestion {
    var count: Int { targets.count + others.ones.count }
    var othersLine: String? {
        guard !others.ones.isEmpty else { return nil }
        let own = others.ones.filter(\.isOwn).count
        if own == others.ones.count { return "macOS lets only an administrator raise it, and asks for the password." }
        if own > 0 { return "Some of these belong to macOS or another user, and only an administrator may raise the priority of the rest. macOS asks for the password." }
        let whose = count == 1 ? "It belongs" : others.ones.count == 1 ? "This one belongs" : "These belong"
        return "\(whose) to macOS or another user. macOS asks for an administrator's password."
    }
    /// Empty for one program: the title has its name.
    var othersNames: [String] { count == 1 ? [] : others.labels }
    var tooMany: String? { others.tooMany }
    var risk: String? {
        guard action.ends, !others.ones.isEmpty, force || others.ones.contains(where: \.isOfMacOS) else { return nil }
        return "This Mac may lose work, start a service again by itself, or log you out."
    }

    // MARK: a priority (#3671)

    private var up: Int { others.ones.filter(\.raises).count }
    /// The button and the title: what happens to all of them, or "Set" where some go up and some down.
    private var level: String { up == 0 ? "Lower" : up == count ? "Raise" : "Set" }
    private func whose(_ programs: String = "programs") -> String { count == 1 ? targets.first?.label ?? others.labels.first ?? "" : "\(count) \(programs)" }
    /// nil: the name of the action and of the program say it.
    var ownTitle: String? {
        switch action {
        case .lower(let nice): "\(level) the priority of \(whose()) to \(ProcessLevel.name(nice))?"
        case .background(true): "Put \(whose()) in the background?"
        case .background(false): "Take \(whose()) out of the background?"
        default: nil
        }
    }
    var ownVerb: String? {
        switch action {
        case .lower: "\(level) Priority"
        case .background(let on): on ? "Put in Background" : "Take Out"
        default: nil
        }
    }
    var priorityWarning: String {
        let one = count == 1
        if up == count { return "\(one ? "It gets" : "They get") more of the processor again." }
        if up > 0 { return "Some get more of the processor again, the others give way." }
        let way = "\(one ? "It gives" : "They give") way to other programs. "
        if canRaise { return way + "Only an administrator can raise it again." }
        return way + "macOS allows only an administrator to raise it again, so it stays until \(one ? "the program is" : "the programs are") started again."
    }
}

/// What stands in the place of the question while macOS asks for the password, or when it cannot ask now.
struct OthersCard: Equatable, ProcessAsking {
    let names: [String]
    /// Why macOS did not ask; nil: it is being asked.
    var busy: String?

    var title: String { busy == nil ? "Waiting for macOS" : "macOS cannot ask now" }
    var warning: String { busy ?? "macOS asks for an administrator's password in a window of its own." }
    var verb: String { busy == nil ? "" : "Ask Again" }
    var spoken: String { ([title] + names + [warning]).joined(separator: " ") }
    var hidden: String? { nil }
    var leftOut: [String] { [] }
    var also: String? { nil }
}

/// #3670: End and Force End for programs of root and of other users; #3671: their priority and background, and a higher priority for any. THE one place in the app that starts a run of the root helper:
/// after a yes in the question of a window, one run and one administrator's password for all its programs. `ProcessActions` has one only
/// in the main window and in the windows of single programs; no ctl command, extension, notification, menu-bar panel or agent gets it.
@MainActor
final class ProcessOthersEnd {
    /// So long after its start a run that macOS could not ask about is given up: until then no other one can begin.
    static let longest = Duration.seconds(120)

    private struct One: Sendable {
        let run: HelperActRun, asked: EndQuestion
        var isBusy = false, isLate = false
        var wait: Task<Void, Never>?
    }
    private let client: ProcessHelperClient
    /// Where the switch is, while it is off. nil: this build has none.
    private let whereOff: () -> String?
    // Seams: a row reads no real program and waits for no clock.
    var program: (Int32) -> ProcessHelperProgram? = ProcessHelperProgram.live
    /// When it started. macOS tells `KillProcessSupport.startTime` nothing about programs of others.
    var start: (Int32) -> UInt64? = ProcessHelperProgram.started
    var pause: ProcessInspectorModel.Pause = { try await Task.sleep(for: $0) }
    weak var actions: ProcessActions?

    private var runs: [Int: One] = [:], number = 0
    /// The run whose card is shown. One that was given up may still be on its way out without it.
    private var shown: Int?
    private var wasOn: Bool
    /// How many have not ended.
    var count: Int { runs.count }

    init(_ client: ProcessHelperClient, whereOff: @escaping () -> String?) {
        (self.client, self.whereOff) = (client, whereOff)
        wasOn = client.isOn
    }

    deinit {
        for one in runs.values {
            one.wait?.cancel()
            one.run.giveUp()
        }
    }

    // MARK: before the question

    /// What the helper can do. It knows no priority above normal.
    private static func knows(_ action: ProcessAction) -> Bool {
        switch action {
        case .end, .forceEnd, .background: true
        case .lower(let nice): (0...20).contains(nice)
        case .suspend, .resume, .restart: false
        }
    }

    /// The switch is on, and this macOS lets the helper act.
    private var canAsk: Bool { client.isOn && client.whyNoActs == nil }
    /// Refused only because of the user, and the helper may be asked.
    func takes(_ why: String, _ action: ProcessAction = .end) -> Bool { canAsk && Self.knows(action) && KillProcessSupport.othersReasons.contains(why) }
    /// #3671: a program may get this priority also when it is higher than the one it has.
    func raises(to nice: Int32) -> Bool { canAsk && Self.knows(.lower(nice)) }

    /// The reason, and what it takes when that is all there is in the way: another macOS, or the switch.
    func words(_ why: String, _ action: ProcessAction = .end) -> String {
        guard !canAsk, Self.knows(action), KillProcessSupport.othersReasons.contains(why) || why == KillProcessSupport.cannotRaise,
              let off = whereOff() else { return why }
        return "\(why); \(client.whyNoActs ?? off)"
    }

    /// The switch, since the buttons were looked at last.
    var hasTurned: Bool { wasOn != client.isOn }
    func looked() { wasOn = client.isOn }

    /// `own`: those of `rows` that are the person's. `raised`: those that get a higher priority.
    func asked(_ rows: [ProcessRow], own: Set<ProcessIdentity> = [], raised: Set<ProcessIdentity> = []) -> (OthersAsked, [(EndTarget, String)]) {
        var asked = OthersAsked(), not: [(EndTarget, String)] = []
        for row in rows {
            let target = EndTarget(id: row.id, name: row.shownName)
            if asked.ones.count == HelperActRun.mostPrograms {
                asked.rest.append(target.label)
                continue
            }
            // The start time after the numbers: if it is still that of the row, so were they.
            let numbers = program(row.id.pid)
            guard let started = row.id.startedMicroseconds, start(row.id.pid) == started else { not.append((target, "it has ended")); continue }
            guard let numbers, numbers.pid == row.id.pid else { not.append((target, "macOS does not tell its numbers")); continue }
            let program = HelperActProgram(pid: numbers.pid, uniqueID: numbers.uniqueID, pidVersion: numbers.pidVersion, name: row.name)
            asked.ones.append(.init(target: target, program: program, isOfMacOS: ProcessRowTraits.isOfMacOS(row),
                                   isOwn: own.contains(row.id), raises: raised.contains(row.id)))
        }
        return (asked, not)
    }

    // MARK: after the yes

    func start(_ asked: EndQuestion) {
        guard !asked.others.ones.isEmpty, let run = makeRun(asked) else { return }
        number += 1
        let number = number, pause = pause
        var one = One(run: run, asked: asked)
        one.wait = Task { [weak self] in
            do { try await pause(Self.longest) } catch { return }
            if !Task.isCancelled { self?.isOver(number) }
        }
        runs[number] = one
        show(number)
        follow(number, one) { await $0.start() }
    }

    /// nil: the helper cannot do it.
    private func makeRun(_ asked: EndQuestion) -> HelperActRun? {
        let make = { [client] in HelperActRun(client, $0, asked.others.ones.map(\.program)) }
        guard Self.knows(asked.action) else { return nil }
        switch asked.action {
        case .end: return make(.end)
        case .forceEnd: return make(.forceEnd)
        case .lower(let nice): return make(.priority(nice))
        case .background(let on): return make(.background(on))
        case .suspend, .resume, .restart: return nil
        }
    }

    /// The button of the card, after `busy`.
    func askAgain() {
        guard let number = shown, let one = runs[number], one.isBusy else { return }
        runs[number]?.isBusy = false
        show(number)
        follow(number, one) { await $0.askAgain() }
    }

    /// Cancel. Once the yes of macOS is used it is too late, so what comes out is told all the same.
    func giveUp() {
        guard let number = shown, let one = runs[number] else { return }
        actions?.trying = []        // as a no to the question
        one.run.giveUp()
        if one.isBusy { return drop(number) }
        runs[number]?.isLate = true     // a `busy` that is on its way brings no card back
        hide()
    }

    /// The window closed or the extension was turned off. Nothing is told any more.
    func stop() {
        let all = runs.values
        (runs, shown) = ([:], nil)
        for one in all {
            one.wait?.cancel()
            one.run.giveUp()
        }
        actions?.othersCard = nil
    }

    private func follow(_ number: Int, _ one: One, _ step: @escaping @Sendable (HelperActRun) async -> HelperActOutcome) {
        let run = one.run, asked = one.asked
        Task { [weak self] in
            let outcome = await step(run)
            self?.came(outcome, number, asked)
        }
    }

    /// 120 seconds after the start. While macOS asks, its own question and the helper have their limits.
    private func isOver(_ number: Int) {
        runs[number]?.isLate = true
        guard let one = runs[number], one.isBusy else { return }
        one.run.giveUp()
        drop(number)
        actions?.goOn()
    }

    private func came(_ outcome: HelperActOutcome, _ number: Int, _ asked: EndQuestion) {
        guard let one = runs[number] else { return }        // stopped
        if case .busy = outcome, !one.isLate {
            runs[number]?.isBusy = true
            return show(number, busy: outcome.sentence)
        }
        if case .busy = outcome { one.run.giveUp() } else { tell(outcome, asked, one.run) }
        drop(number)
        actions?.goOn()
    }

    private func drop(_ number: Int) {
        runs.removeValue(forKey: number)?.wait?.cancel()
        if shown == number { hide() }
    }

    private func show(_ number: Int, busy: String? = nil) {
        guard let one = runs[number] else { return }
        let card = OthersCard(names: one.asked.others.labels, busy: busy)
        shown = number
        actions?.othersCard = card
        actions?.announce(card.spoken)
    }

    private func hide() {
        shown = nil
        actions?.othersCard = nil
        actions?.giveKeys?()
    }

    // MARK: what came out

    /// A line for each program that was not done. None of them has "Try Again" (#3639): nothing is ever sent a second time without a new question.
    private func tell(_ outcome: HelperActOutcome, _ asked: EndQuestion, _ run: HelperActRun) {
        guard let actions, let first = asked.others.ones.first else { return }
        let ones = asked.others.ones, whose = ones.contains(where: \.isOwn) ? "" : " of macOS or another user"
        let heading = ones.count == 1 ? "" : "\(ones.count) programs\(whose): "
        switch outcome {
        case .busy, .alone, .job: break      // the last two are answers to kinds that no question of this file asks for
        case .nothing(.program(let program, _)):
            guard let why = outcome.sentence else { return }
            let rest = ones.filter { $0.program != program }.map(\.target.id), id = ones.first { $0.program == program }?.target.id ?? first.target.id
            actions.say([EndNote(id: id, text: rest.isEmpty ? String(why.dropLast(HelperActRefusal.withoutIt.count)) : heading + why,
                                 more: rest.isEmpty ? nil : .init(action: asked.action, ids: rest, isWithout: true))])
        case .nothing, .notKnown:
            guard let why = outcome.sentence else { return }       // a no, or given up
            actions.say([EndNote(id: first.target.id, text: (ones.count == 1 ? "\(first.program.label): " : heading) + why)])
            if outcome == .notKnown { actions.onWaited?() }
        case .results(let results):
            let all = zip(ones, results), done = all.filter { $1.what == .done }.map(\.0)
            // #3671: asked to end is not ended, so that is looked at after 5 seconds; a priority is set when the helper says so.
            if asked.action.ends { actions.wasSent(asked.action, to: done.map(\.target)) }
            actions.say(all.filter { $1.what != .done }.map { EndNote(id: $0.target.id, text: $1.sentence(run.action)) }, first: Self.said(asked.action, done))
            actions.onWaited?()
        }
    }

    /// What VoiceOver hears of those that were done. nil for End: each has its own look.
    private static func said(_ action: ProcessAction, _ done: [OthersAsked.One]) -> String? {
        let many = done.count == 1 ? "1 program" : "\(done.count) programs", up = done.filter(\.raises).count
        return switch action {
        case _ where done.isEmpty: nil
        case .lower: "\(up == 0 ? "Lowered" : up == done.count ? "Raised" : "Changed") the priority of \(many)"
        case .background(let on): on ? "Put \(many) in the background" : "Took \(many) out of the background"
        case .end, .forceEnd, .suspend, .resume, .restart: nil
        }
    }
}
