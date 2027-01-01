import Foundation
import ProtectedPrograms
import StatsCore

/// #3210: where one program stands in the sessions, for one who decides by it (Process Lab). Unlike the column it says when it does
/// not know. #3654: the rule is SessionProgram's, which the root helper asks too.
typealias ProcessSessionPlace = ProgramFacts.Session

extension ProcessSessions {
    /// `found`: of these rows.
    func place(of id: ProcessIdentity, in rows: [ProcessRow], _ found: Found) -> ProcessSessionPlace {
        SessionProgram.place(of: .init(id), in: rows.map(SessionProgram.init), masters: Set(found.masters.map { .init($0.id) }), startInfo: startInfo) { pid in
            calls.entry(pid).map { .init(pid: pid, seconds: $0.seconds, microseconds: $0.microseconds) }
        }
    }
}

extension SessionProgram {
    init(_ row: ProcessRow) {
        self.init(id: .init(row.id), parentPID: row.parentPID, userID: row.userID, hasEnded: row.state == .zombie, name: row.name, path: row.path)
    }
}

extension SessionProgram.ID {
    init(_ id: ProcessIdentity) { self.init(pid: id.pid, seconds: id.startSeconds, microseconds: id.startMicroseconds) }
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
