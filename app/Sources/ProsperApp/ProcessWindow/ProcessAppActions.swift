import AppKit
import ProsperEngineKernel
import StatsCore

/// #3136: what macOS knows of running apps. Empty, it knows none; only `.live` reaches real ones.
struct ProcessApps {
    /// Has windows, or can have them: macOS lists it as a running app and not as one without any.
    var isApp: (pid_t) -> Bool = { _ in false }
    /// The .app a running app was opened from.
    var bundle: (pid_t) -> URL? = { _ in nil }
    /// #3156: macOS still has it in its list of running apps, for a moment also after it has ended.
    var isListed: (pid_t) -> Bool = { _ in false }
    var exists: (URL) -> Bool = { _ in false }
    /// nil: it was opened, else why not.
    var open: @MainActor (_ bundle: URL) async -> String? = { _ in "no apps here" }

    static var live: ProcessApps {
        ProcessApps(isApp: { app($0) != nil },
                    bundle: { app($0)?.bundleURL.flatMap { $0.pathExtension == "app" ? $0 : nil } },
                    isListed: { pid in NSWorkspace.shared.runningApplications.contains { $0.processIdentifier == pid } },
                    exists: { FileManager.default.fileExists(atPath: $0.path) },
                    open: { bundle in
            let how = NSWorkspace.OpenConfiguration()
            how.activates = false            // the person is in this window
            how.addsToRecentItems = false
            return await withCheckedContinuation { done in
                NSWorkspace.shared.openApplication(at: bundle, configuration: how) { @Sendable _, error in
                    done.resume(returning: error?.localizedDescription)
                }
            }
        })
    }

    private static func app(_ pid: pid_t) -> NSRunningApplication? {
        NSRunningApplication(processIdentifier: pid).flatMap { $0.activationPolicy == .prohibited ? nil : $0 }
    }
}

/// The steps of the original that macOS has for a person: only downwards. Up again is for the helper (#3671), and never above normal.
struct ProcessLevel {
    let name: String, nice: Int32

    static let all = [ProcessLevel(name: "Normal", nice: 0), ProcessLevel(name: "Below Normal", nice: 10), ProcessLevel(name: "Low", nice: 20)]
    static func name(_ nice: Int32) -> String { all.first { $0.nice == nice }?.name ?? "\(nice)" }
}

extension EndNote {
    /// The end signal is not sent in its place: the person decides.
    static func notTaken(_ target: EndTarget) -> EndNote {
        EndNote(id: target.id, text: "\(target.label) is still running: \(KillProcessSupport.quitNotTaken)", isRunning: true, offersForce: true)
    }
    static func notBack(_ target: EndTarget, _ why: String) -> EndNote {
        EndNote(id: target.id, text: "\(target.label) ended, but was not opened again: \(why)")
    }
}

/// #3136: Restart, Priority and Background.
extension ProcessActions {
    /// How often a restarted app is looked at, and how many times: 60 seconds.
    static let restartStep = Duration.milliseconds(500), restartLooks = 120
    /// #3156: how long macOS may still list it after it has ended: 5 seconds. Then it is opened all the same.
    static let listedStep = Duration.milliseconds(100), listedLooks = 50
    static let noFile = "its file is no longer there"

    // MARK: restart

    func restartRefusal(_ row: ProcessRow) -> String? {
        if restarting.contains(row.id) { return "it is being restarted" }
        if let why = signals.refusal(row.id.pid) { return why }
        guard let bundle = signals.apps.bundle(row.id.pid) else { return "only an app can be opened again" }
        if !signals.apps.exists(bundle) { return Self.noFile }
        return row.state == .stopped ? "resume it first" : nil
    }

    /// All that can be checked is checked before it is asked to quit.
    func restart(_ target: EndTarget) {
        let pid = target.id.pid, apps = signals.apps
        notes.removeAll { $0.id == target.id }
        guard isThere(target) else { return say([.refused(target, "it has ended")], .restart) }
        guard let bundle = apps.bundle(pid) else { return say([.refused(target, "only an app can be opened again")], .restart) }
        guard apps.exists(bundle) else { return say([.refused(target, Self.noFile)], .restart) }
        Self.forced.remove(target.id)
        if let why = signals.quit(pid, target.id.startedMicroseconds ?? 0) {
            return say([why == KillProcessSupport.quitNotTaken ? .notTaken(target) : .refused(target, why)], .restart)
        }
        self.round += 1
        let round = round, pause = pause
        newest[target.id] = round           // an End before it says nothing more
        restarting.insert(target.id)
        waits[round] = Task { [weak self] in
            for _ in 0..<Self.restartLooks {
                do { try await pause(Self.restartStep) } catch { return }
                if Task.isCancelled { return }          // the window closed: nothing is opened
                guard let self else { return }
                if !self.isThere(target) { return await self.openAgain(target, bundle, round) }
            }
            self?.finish(target, round, .init(id: target.id, text: "\(target.label) is still running 60 seconds after Restart, so it was not opened "
                                              + "again. It may be asking you something.", isRunning: true))
        }
    }

    private func openAgain(_ target: EndTarget, _ bundle: URL, _ round: Int) async {
        // #3156: opened while macOS lists the old one, nothing may open.
        for _ in 0..<Self.listedLooks {
            guard signals.apps.isListed(target.id.pid) else { break }
            do { try await pause(Self.listedStep) } catch { return }
            if Task.isCancelled { return }
        }
        if Self.forced.contains(target.id) { return over(target, round) }
        guard signals.apps.exists(bundle) else { return finish(target, round, .notBack(target, Self.noFile)) }
        let why = await signals.apps.open(bundle)
        if isStopped { return }
        finish(target, round, why.map { .notBack(target, ProcessText.shown($0)) })
    }

    private func over(_ target: EndTarget, _ round: Int) {
        waits[round] = nil
        restarting.remove(target.id)
        if newest[target.id] == round { newest[target.id] = nil }
    }

    private func finish(_ target: EndTarget, _ round: Int, _ line: EndNote?) {
        over(target, round)
        if line == nil { notes.removeAll { $0.id == target.id } }
        say([line].compactMap { $0 }, .restart, first: line == nil ? "\(target.name) was opened again" : nil)
        onWaited?()
    }

    // MARK: priority

    /// Now, not as the last reading had it: a second look at the menu may come before the next one.
    func nice(_ row: ProcessRow) -> Int32 { signals.nice(row.id.pid) ?? row.nice }

    /// The nice value they all have; nil: they differ, or none is left.
    func commonNice(_ ids: [ProcessIdentity]) -> Int32? {
        let all = Set(known(ids).map(nice))
        return all.count == 1 ? all.first : nil
    }

    /// Why no priority can be set at all; nil: the entries say it for themselves.
    func priorityObstacle(_ ids: [ProcessIdentity]) -> String? {
        let rows = known(ids).filter { $0.state != .zombie }
        guard let first = rows.first else { return "it has ended" }
        if rows.contains(where: { refusal(.lower(0), $0) == nil || isForHelper(.lower(0), $0) }) { return nil }
        return refusal(.lower(0), first).map { others?.words($0, .lower(0)) ?? $0 }
    }

    func lower(_ asked: EndQuestion, to nice: Int32) {
        var refused: [EndNote] = [], done = 0
        let ids = Set(asked.targets.map(\.id))
        notes.removeAll { ids.contains($0.id) }
        for target in asked.targets {
            if let why = signals.setNice(nice, target.id.pid, target.id.startedMicroseconds ?? 0) { refused.append(.refused(target, why)) } else { done += 1 }
        }
        say(refused, asked.action, first: done == 0 ? nil : "Lowered the priority of \(done == 1 ? "1 program" : "\(done) programs")")
        if done > 0 { onWaited?() }         // the Nice column
    }

    // MARK: background

    struct Background: Equatable {
        /// nil: some of them.
        var isOn: Bool? = false
        var why: String?
        /// #3671: one of them needs the helper, so there is a question first.
        var isAsked = false
    }

    /// About those that can be changed: one that is refused would keep the mark from ever being whole.
    private func changeable(_ ids: [ProcessIdentity]) -> [(row: ProcessRow, isOn: Bool)] {
        known(ids).compactMap { row in
            guard row.state != .zombie, let isOn = signals.isInBackground(row.id.pid),
                  refusal(.background(!isOn), row) == nil || isForHelper(.background(!isOn), row) else { return nil }
            return (row, isOn)
        }
    }

    /// #3671: whether that turn of `rows` is also about a program the helper has to do it for.
    private func needsHelper(_ rows: [(row: ProcessRow, isOn: Bool)], toBe on: Bool) -> Bool { rows.contains { $0.isOn != on && isForHelper(.background(on), $0.row) } }

    func background(_ ids: [ProcessIdentity]) -> Background {
        let rows = changeable(ids), on = rows.filter(\.isOn).count
        guard rows.isEmpty else { return Background(isOn: on == 0 ? false : on == rows.count ? true : nil, isAsked: needsHelper(rows, toBe: on < rows.count)) }
        guard let left = known(ids).first(where: { $0.state != .zombie }), let why = refusal(.background(true), left) else { return Background(why: "it has ended") }
        // Nothing else is in its way, so its state could not be read.
        if isForHelper(.background(true), left) { return Background(why: "macOS does not tell whether it is in the background") }
        return Background(why: others?.words(why, .background(true)) ?? why)
    }

    /// #3168: makes the change and, where rules are kept, remembers that the person chose it for this one process.
    static var changeByHand: (_ id: ProcessIdentity, _ isOn: Bool, _ set: () -> String?) -> String? = { _, _, set in set() }

    /// Asks nothing: it can be undone. On for all, unless all have it. #3671: with one of another user among them there is one question for all.
    func toggleBackground(_ ids: [ProcessIdentity]) {
        guard question == nil, !isStopped else { return }
        let rows = changeable(ids), on = rows.contains { !$0.isOn }
        if needsHelper(rows, toBe: on) { ask(.background(on), ids) } else { setBackground(on, ids) }
    }

    func setBackground(_ on: Bool, _ ids: [ProcessIdentity]) {
        let action = ProcessAction.background(on)
        var refused: [EndNote] = [], done = 0
        notes.removeAll { ids.contains($0.id) }
        // Also those that were refused; one that has ended is left out, as it has no row of its own any more.
        for row in known(ids) where row.state != .zombie && signals.isInBackground(row.id.pid) == !on {
            let target = EndTarget(id: row.id, name: row.shownName)
            if let why = Self.changeByHand(row.id, on, { signals.setBackground(on, row.id.pid, row.id.startedMicroseconds ?? 0) }) {
                refused.append(.refused(target, others?.words(why, action) ?? why))
            } else if signals.isInBackground(row.id.pid) == !on {
                refused.append(.refused(target, "macOS did not change it"))
            } else {
                done += 1
            }
        }
        let many = done == 1 ? "1 program" : "\(done) programs"
        say(refused, action, first: done == 0 ? nil : on ? "Put \(many) in the background" : "Took \(many) out of the background")
    }
}
