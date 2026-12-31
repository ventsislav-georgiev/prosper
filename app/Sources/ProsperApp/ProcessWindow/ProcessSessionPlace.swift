import Foundation
import StatsCore

/// #3210: where one program stands in the sessions, for one who decides by it (Process Lab). Unlike the column it says when it does
/// not know.
enum ProcessSessionPlace: Equatable, Sendable {
    /// Every program above it is known, up to the one that launchd started, and none is of a session.
    case none
    /// Below a master, however far.
    case agent
    case master, unknown
}

extension ProcessSessions {
    /// `found`: of these rows.
    func place(of id: ProcessIdentity, in rows: [ProcessRow], _ found: Found) -> ProcessSessionPlace {
        let programs = Dictionary(rows.map { ($0.id.pid, $0) }, uniquingKeysWith: { first, _ in first })
        // The same start: a pid alone is given out again.
        guard var row = programs[id.pid], row.id == id, row.state != .zombie else { return .unknown }
        if found.masters.contains(where: { $0.id == id }) { return .master }
        if found.masterOf[id] != nil { return .agent }
        var seen: Set<Int32> = []
        while seen.insert(row.id.pid).inserted {
            // It did not say that it is a master, or was not asked: another person's is not.
            if Self.isDch(row) { return .unknown }
            guard row.parentPID != 1 else {
                // Its parent has ended: what that one was, a session's program too, nobody can say any more.
                return Self.mayBeLeftOver(row) && leader(row.id.pid) != 1 ? .unknown : .none
            }
            // A parent that started later is another program with that pid.
            guard let parent = programs[row.parentPID], parent.id.started <= row.id.started else { return .unknown }
            row = parent
        }
        return .unknown
    }
}

extension ProcessSessionBook.Tools {
    /// Everything is read anew: nothing that was kept for the column counts here.
    @MainActor func place(of id: ProcessIdentity) async -> ProcessSessionPlace {
        let names = known()
        return await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                guard let rows = rows() else { return done.resume(returning: .unknown) }
                var fresh = sessions
                fresh.kept = nil
                done.resume(returning: fresh.place(of: id, in: rows, fresh.find(rows, folders: folders(), known: names)))
            }
        }
    }
}
