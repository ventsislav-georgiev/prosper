import Foundation
import StatsCore

/// #3543: what is asked about before it is done. With "Ask before Ending a Program" switched off, one ordinary program of the
/// person is ended, suspended or given a lower priority at once; everything else is asked about all the same. What the guards
/// refuse is refused before this. Services have questions of their own, which no switch turns off.
enum ProcessEndRule {
    enum Why: CaseIterable {
        /// The switch is on.
        case always
        case force, restart, tree, several
        case prosper, system, otherUser
        /// Launchd keeps it: it may start it again, and others may wait for it.
        case job
        /// An Agent Session runs in it, or it runs in one.
        case session
        /// What `KillProcessSupport.suspendRefusal` names: the person needs it, or Prosper runs it or was started by it.
        case needed
        /// Not enough is known of it.
        case unknown
    }

    static let title = "Ask before Ending a Program"
    static let noteID = "ask-before-ending"
    static let stillAsked = "Prosper still asks before Force End, Restart, a whole tree or several programs, and before it ends a program of macOS, "
        + "of another user, of launchd, of Prosper or of one of your sessions."

    /// nil: it is done at once. `rows`: the chosen programs, `count` of them were chosen. `all`: every program of the last reading.
    static func why(_ action: ProcessAction, tree: Bool, rows: [ProcessRow], count: Int, in all: [ProcessRow], asks: Bool,
                    ownUser: uid_t = ProcessCellContent.ownUser, own: pid_t = getpid(), isNeeded: (pid_t) -> Bool) -> Why? {
        if asks { return .always }
        if action == .forceEnd { return .force }
        if action == .restart { return .restart }
        if tree { return .tree }
        guard count == 1, rows.count == 1, let row = rows.first else { return .several }
        if row.id.pid == own { return .prosper }
        if ProcessRowTraits.isOfMacOS(row) { return .system }
        if row.userID != ownUser { return .otherUser }
        guard let path = row.path, !path.isEmpty, all.contains(where: { $0.id == row.id }) else { return .unknown }
        if ProcessRowTraits(row, ownUser: ownUser).contains(ProcessRowTraits(.job)) { return .job }
        if row.session != nil || related(to: row, in: all).contains(where: isSession) { return .session }
        return isNeeded(row.id.pid) ? .needed : nil
    }

    /// The program that holds a session of Prosper.
    private static func isSession(_ row: ProcessRow) -> Bool { row.name.split(separator: "/").last == "dch" }

    /// The program, all below it and all above it.
    private static func related(to row: ProcessRow, in all: [ProcessRow]) -> [ProcessRow] {
        let byPID = Dictionary(all.map { ($0.id.pid, $0) }, uniquingKeysWith: { first, _ in first })
        var related = FlatTree.branch(of: [row.id], in: all) + [row], seen: Set = [row.id.pid], at = row
        while let up = byPID[at.parentPID], up.id.pid > 1, seen.insert(up.id.pid).inserted {
            related.append(up)
            at = up
        }
        return related
    }
}

extension ProcessActions {
    /// nil: it is done at once.
    func whyAsked(_ action: ProcessAction, tree: Bool = false, _ ids: [ProcessIdentity], in all: [ProcessRow]) -> ProcessEndRule.Why? {
        ProcessEndRule.why(action, tree: tree, rows: known(ids), count: ids.count, in: all, asks: asks(), isNeeded: { signals.suspendRefusal($0) != nil })
    }
}
