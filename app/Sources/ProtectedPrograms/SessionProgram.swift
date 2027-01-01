/// #3654: where a program stands in the agent sessions, for one who decides by it: Process Lab and the root helper. The rule is here
/// once; who asks hands in one reading of all programs. What it does not know it says, and then nothing may be done.
package struct SessionProgram: Sendable, Equatable {
    /// One start of a program, as the kernel keeps its time. A pid alone is given out again.
    package struct ID: Sendable, Hashable {
        package let pid: Int32, seconds: Int, microseconds: Int32
        package init(pid: Int32, seconds: Int, microseconds: Int32) { (self.pid, self.seconds, self.microseconds) = (pid, seconds, microseconds) }
        fileprivate func isLater(than other: ID) -> Bool { (seconds, microseconds) > (other.seconds, other.microseconds) }
    }

    package let id: ID, parentPID: Int32, userID: UInt32
    /// Ended, and its parent has not asked for it yet.
    package let hasEnded: Bool
    package let name: String, path: String?

    package init(id: ID, parentPID: Int32, userID: UInt32, hasEnded: Bool, name: String, path: String?) {
        (self.id, self.parentPID, self.userID, self.hasEnded, self.name, self.path) = (id, parentPID, userID, hasEnded, name, path)
    }

    package var isDch: Bool { name == "dch" || path?.split(separator: "/").last == "dch" }

    /// The masters of `user` as far as nobody asks them: a dch without children is most often a short command, no master.
    package static func mastersWithoutAnswer(_ programs: [SessionProgram], user: UInt32) -> Set<ID> {
        let parents = Set(programs.map(\.parentPID))
        return Set(programs.filter { $0.userID == user && !$0.hasEnded && $0.isDch && parents.contains($0.id.pid) }.map(\.id))
    }

    /// `none`: every program above it is known, up to one that the kernel says launchd itself started, and none is of a session. What
    /// an agent has launchd start (`open`, launchctl) is this too: sec-1 accepted it. `agent`: below a master, however far.
    /// - Parameters:
    ///   - masters: of these programs.
    ///   - startInfo: the 56 bytes of PROC_PIDUNIQIDENTIFIERINFO; asked of the one program at the top and of launchd.
    ///   - now: which start has this pid now.
    ///   - orphans: #3662: one whose parent has ended, and what is below it, is `none` too, as long as no dch is in between. For the root
    ///     helper alone: there a person reads the name and gives a password. What is not known stays `unknown`.
    package static func place(of id: ID, in all: [SessionProgram], masters: Set<ID>, startInfo: (Int32) -> [UInt8]?,
                              now: (Int32) -> ID?, orphans: Bool = false) -> ProgramFacts.Session {
        let programs = Dictionary(all.map { ($0.id.pid, $0) }, uniquingKeysWith: { first, _ in first })
        // The same start: a pid alone is given out again.
        guard var row = programs[id.pid], row.id == id, !row.hasEnded else { return .unknown }
        if masters.contains(id) { return .master }
        var seen: Set<Int32> = [], isUnclear = false
        while seen.insert(row.id.pid).inserted {
            if masters.contains(row.id) { return .agent }
            // It did not say that it is a master, or was not asked: another person's is not. A master can still be above it.
            if row.isDch { isUnclear = true }
            guard row.parentPID != 1 else {
                // Launchd started it, or its parent has ended: what that one was, a session's program too, nobody can say any more.
                if orphans, !isUnclear, isLaunchds(row.id, startInfo, now, orphans: true) { return .none }
                return !isUnclear && isLaunchds(row.id, startInfo, now) ? .none : .unknown
            }
            // A parent that started later is another program with that pid.
            guard let parent = programs[row.parentPID], !parent.id.isLater(than: row.id) else { return .unknown }
            row = parent
        }
        return .unknown
    }

    /// #3426, sec-1: whether launchd itself started this program, which has the parent 1. The kernel notes in a program which pid
    /// version its parent had at the start, and keeps that when the parent ends and over an exec; launchd's own is asked for beside
    /// it. Programs of macOS are asked like all others. Not by getsid: many apps have a session of their own. Never by byte 24, the
    /// unique id of the parent: an orphan that does an exec gets launchd's there.
    private static func isLaunchds(_ id: ID, _ startInfo: (Int32) -> [UInt8]?, _ now: (Int32) -> ID?, orphans: Bool = false) -> Bool {
        guard let starter = Self.version(startInfo(id.pid), at: 36), let launchd = Self.version(startInfo(1), at: 32) else { return false }
        // 0: this macOS, before 15.4, does not note it.
        guard starter != 0, starter == launchd else { return orphans && starter != 0 && now(id.pid) == id }
        // Read by the pid alone, which another program can have by now. The owner does not matter: one of root can be at the top.
        return now(id.pid) == id
    }

    /// nil: an error, or not the struct of `startInfo`.
    private static func version(_ info: [UInt8]?, at place: Int) -> UInt32? {
        guard let info, info.count == 56 else { return nil }
        return info.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: place, as: UInt32.self) }
    }
}
