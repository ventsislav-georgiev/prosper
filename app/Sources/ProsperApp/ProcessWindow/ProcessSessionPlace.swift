import Foundation
import StatsCore

/// #3210: where one program stands in the sessions, for one who decides by it (Process Lab). Unlike the column it says when it does
/// not know.
enum ProcessSessionPlace: Equatable, Sendable {
    /// Every program above it is known, up to one that the kernel says launchd itself started, and none is of a session. What an
    /// agent has launchd start (`open`, launchctl) is this too: sec-1 accepted it.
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
                // Launchd started it, or its parent has ended: what that one was, a session's program too, nobody can say any more.
                return isLaunchds(row.id) ? .none : .unknown
            }
            // A parent that started later is another program with that pid.
            guard let parent = programs[row.parentPID], parent.id.started <= row.id.started else { return .unknown }
            row = parent
        }
        return .unknown
    }

    /// #3426, sec-1: whether launchd itself started this program, which has the parent 1. The kernel notes in a program which pid
    /// version its parent had at the start, and keeps that when the parent ends and over an exec; launchd's own is asked for beside
    /// it. Programs of macOS are asked like all others. Not by getsid: many apps have a session of their own. Never by byte 24, the
    /// unique id of the parent: an orphan that does an exec gets launchd's there.
    private func isLaunchds(_ id: ProcessIdentity) -> Bool {
        guard let starter = Self.version(startInfo(id.pid), at: 36), let launchd = Self.version(startInfo(1), at: 32) else { return false }
        // 0: this macOS, before 15.4, does not note it.
        guard starter != 0, starter == launchd else { return false }
        // Read by the pid alone, which another program can have by now. The owner does not matter: one of root can be at the top.
        guard let now = calls.entry(id.pid) else { return false }
        return now.seconds == id.startSeconds && now.microseconds == id.startMicroseconds
    }

    /// nil: an error, or not the struct of `LiveProcessFacts.startInfo`.
    private static func version(_ info: [UInt8]?, at place: Int) -> UInt32? {
        guard let info, info.count == 56 else { return nil }
        return info.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: place, as: UInt32.self) }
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
