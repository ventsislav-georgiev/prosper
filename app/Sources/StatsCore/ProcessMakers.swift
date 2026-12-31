// #3402: whose name stands behind a team. The kernel tells only the team id of a running program; the name is in the
// certificate, so in the program's file. One file for each team is enough.

import Foundation
import os

public struct ProcessMaker: Sendable, Equatable {
    /// A stranger's text, as the store's `clean` left it.
    public let name: String
    /// The file that said it.
    public let path: String
    public init(name: String, path: String) { (self.name, self.path) = (name, path) }
}

/// What a row knows of the name of its team. `untold`: no file that could be read says it.
public enum ProcessRowMaker: Sendable, Equatable { case awaited, untold, known(ProcessMaker) }

extension ProcessRow {
    /// The team that the kernel names for a developer's program. nil: it has none, or its signature is broken or not known yet.
    var makerTeam: String? {
        guard case .given(let signing)? = box?.facts.signing, signing.signer == .developer else { return nil }
        return signing.team
    }
}

/// Team id to name, for as long as the app runs. One for the app. Files are read one after another on a queue of its own, only
/// while somebody wants names (`begin`), and nobody waits for them: `onNew` is called once when all that was asked is read.
public final class ProcessMakerStore: @unchecked Sendable {        // everything mutable only under the lock
    /// Teams; so many files of a team in a row that do not say its name; files of one team that are remembered.
    public static let most = 512, tries = 3, mostFiles = 64
    public static let longestName = 256

    private struct Team {
        var maker: ProcessMaker?
        /// Every file that was ever given for it: none is tried twice.
        var seen: Set<String> = []
        /// The first one is being read, or is the next.
        var next: [String] = []
        var left = 0
    }
    private struct State {
        var teams: [String: Team] = [:]
        /// The teams with something in `next`, the first asked first.
        var turn: [String] = []
        var askers: [Int: @Sendable () -> Void] = [:], lastAsker = 0
        var isWorking = false, isNew = false, edition = 0
    }
    private enum Found { case name(String), no, passed }

    private let state = OSAllocatedUnfairLock<State>(uncheckedState: State())
    private let queue = DispatchQueue(label: "eu.illegible.prosper.process-makers", qos: .utility)
    private let most: Int
    private let isRemote: @Sendable (_ path: String) -> Bool, real: @Sendable (_ path: String) -> String?
    private let clean: @Sendable (_ name: String, _ team: String) -> String?
    private let read: @Sendable (_ path: String) -> LaunchSigner

    /// `isRemote` asks no disk. `real`: where the links of a path lead.
    public init(most: Int = ProcessMakerStore.most, isRemote: @escaping @Sendable (String) -> Bool,
                clean: @escaping @Sendable (_ name: String, _ team: String) -> String?,
                real: (@Sendable (String) -> String?)? = nil,
                read: @escaping @Sendable (String) -> LaunchSigner = { LaunchSignerStore.live.signer($0) }) {
        (self.most, self.isRemote, self.clean, self.real, self.read) = (most, isRemote, clean, real ?? { ProcessBundle.real($0) }, read)
    }

    /// Goes up when names have come, or when it is known that none will.
    public var edition: Int { state.withLock { $0.edition } }
    var count: Int { state.withLock { $0.teams.count } }

    /// Somebody sees names from now on, until `end`. Files that were left unread are read now.
    public func begin(_ onNew: @escaping @Sendable () -> Void) -> Int {
        let (asker, isToWork) = state.withLock { all in
            all.lastAsker += 1
            all.askers[all.lastAsker] = onNew
            return (all.lastAsker, Self.starts(&all))
        }
        if isToWork { work() }
        return asker
    }
    public func end(_ asker: Int) { state.withLock { $0.askers[asker] = nil } }

    /// Notes the files of the teams without a name. It reads none itself.
    public func ask(_ rows: [ProcessRow]) {
        let isToWork = state.withLock { all in
            for row in rows {
                guard let team = row.makerTeam else { continue }
                if let known = all.teams[team] { if known.maker != nil { continue } } else if all.teams.count >= most { continue }
                var one = all.teams[team] ?? Team()
                if let path = row.path, one.seen.count < Self.mostFiles, one.seen.insert(path).inserted {
                    if one.next.isEmpty {
                        one.left = Self.tries
                        all.turn.append(team)
                    }
                    one.next.append(path)
                }
                all.teams[team] = one
            }
            return Self.starts(&all)
        }
        if isToWork { work() }
    }

    /// Puts in what is known now. The answer: the edition of it.
    @discardableResult
    public func fill(_ rows: inout [ProcessRow]) -> Int {
        state.withLockUnchecked { all in
            for place in rows.indices {
                var now: ProcessRowMaker?
                if let team = rows[place].makerTeam {
                    if let one = all.teams[team] {
                        now = one.maker.map { .known($0) } ?? (one.next.isEmpty ? .untold : .awaited)
                    } else if all.teams.count >= most {
                        now = .untold
                    }
                }
                if rows[place].maker != now { rows[place].maker = now }
            }
            return all.edition
        }
    }

    private static func starts(_ all: inout State) -> Bool {
        guard !all.isWorking, !all.askers.isEmpty, !all.turn.isEmpty else { return false }
        all.isWorking = true
        return true
    }

    private func work() { queue.async { self.step() } }

    private func step() {
        let job = state.withLock { all -> (team: String, path: String)? in
            guard !all.askers.isEmpty, let team = all.turn.first, let path = all.teams[team]?.next.first else {
                all.isWorking = false
                return nil
            }
            return (team, path)
        }
        guard let job else { return }
        let found = look(job.path, job.team)
        let told = state.withLock { all -> [@Sendable () -> Void] in
            Self.take(found, job.team, job.path, &all)
            guard all.turn.isEmpty, all.isNew else { return [] }
            all.isNew = false
            all.edition += 1
            return Array(all.askers.values)
        }
        for tell in told { tell() }
        work()
    }

    private static func take(_ found: Found, _ team: String, _ path: String, _ all: inout State) {
        guard var one = all.teams[team] else { return }
        one.next.removeFirst()
        switch found {
        case .name(let name): (one.maker, one.next, one.seen) = (ProcessMaker(name: name, path: path), [], [])
        case .no:
            one.left -= 1
            if one.left <= 0 { one.next = [] }          // the others are in `seen`, so only a new one is tried
        case .passed: break
        }
        if one.next.isEmpty {
            all.turn.removeFirst()
            all.isNew = true
        }
        all.teams[team] = one
    }

    /// `passed`: nobody looked into the file, so it is no try: a guarded folder, a disk that may hang, or it is not there any more.
    private func look(_ path: String, _ team: String) -> Found {
        guard !ProcessBundle.isGuarded(path), !isRemote(path), let file = real(path) else { return .passed }
        guard !ProcessBundle.isGuarded(file), !isRemote(file) else { return .passed }
        switch read(file) {
        case .missing: return .passed
        case .signed(.developer(let name?, let own)) where own == team:
            return clean(String(name.prefix(Self.longestName)), team).map { .name($0) } ?? .no
        case .signed: return .no
        }
    }
}
