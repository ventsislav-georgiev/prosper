import ProcessHelperAppSide
import ProsperEngineKernel
import StatsCore

/// #3670: the programs of root and of other users that one question is about, with the numbers the root helper gets. Read once, for the question.
struct OthersAsked: Equatable {
    struct One: Equatable {
        let target: EndTarget, program: HelperActProgram
        var isOfMacOS = false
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
        let whose = count == 1 ? "It belongs" : others.ones.count == 1 ? "This one belongs" : "These belong"
        return "\(whose) to macOS or another user. macOS asks for an administrator's password."
    }
    /// Empty for one program: the title has its name.
    var othersNames: [String] { count == 1 ? [] : others.labels }
    var tooMany: String? { others.tooMany }
    var risk: String? {
        guard !others.ones.isEmpty, force || others.ones.contains(where: \.isOfMacOS) else { return nil }
        return "This Mac may lose work, start a service again by itself, or log you out."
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

/// #3670: End and Force End for programs of root and of other users. THE one place in the app that starts a run of the root helper:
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

    /// Refused only because of the user, and the helper may be asked.
    func takes(_ why: String) -> Bool { client.isOn && KillProcessSupport.othersReasons.contains(why) }

    /// The reason, and where the switch is when that is all there is in the way.
    func words(_ why: String) -> String {
        guard !client.isOn, KillProcessSupport.othersReasons.contains(why), let off = whereOff() else { return why }
        return "\(why); \(off)"
    }

    /// The switch, since the buttons were looked at last.
    var hasTurned: Bool { wasOn != client.isOn }
    func looked() { wasOn = client.isOn }

    func asked(_ rows: [ProcessRow]) -> (OthersAsked, [(EndTarget, String)]) {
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
            asked.ones.append(.init(target: target, program: program, isOfMacOS: ProcessRowTraits.isOfMacOS(row)))
        }
        return (asked, not)
    }

    // MARK: after the yes

    func start(_ asked: EndQuestion) {
        guard asked.action.ends, !asked.others.ones.isEmpty else { return }
        number += 1
        let number = number, pause = pause
        var one = One(run: HelperActRun(client, asked.force ? .forceEnd : .end, asked.others.ones.map(\.program)), asked: asked)
        one.wait = Task { [weak self] in
            do { try await pause(Self.longest) } catch { return }
            if !Task.isCancelled { self?.isOver(number) }
        }
        runs[number] = one
        show(number)
        follow(number, one) { await $0.start() }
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
        if case .busy = outcome { one.run.giveUp() } else { tell(outcome, asked) }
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
    private func tell(_ outcome: HelperActOutcome, _ asked: EndQuestion) {
        guard let actions, let first = asked.others.ones.first else { return }
        let ones = asked.others.ones, heading = ones.count == 1 ? "" : "\(ones.count) programs of macOS or another user: "
        switch outcome {
        case .busy: break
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
            let all = zip(ones, results)
            actions.wasSent(asked.action, to: all.filter { $1.what == .done }.map(\.0.target))
            actions.say(all.filter { $1.what != .done }.map { EndNote(id: $0.target.id, text: $1.sentence(asked.force ? .forceEnd : .end)) })
            actions.onWaited?()
        }
    }
}
