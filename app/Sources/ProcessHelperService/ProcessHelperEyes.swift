import Darwin
import Foundation
import ProcessHelperCore
import ProtectedPrograms

/// #3654: what the helper finds out about a program before it acts on it. Everything is read anew each time.
enum ProcessHelperEyes {
    /// What the look at the sessions asks the kernel. A test gives its own.
    struct Programs {
        /// Every program of this Mac; nil: not to be had.
        var all: () -> [SessionProgram]? = ProcessHelperEyes.all
        /// PROC_PIDUNIQIDENTIFIERINFO, as ProcessRef.live asks it; nil: an error.
        var startInfo: (_ pid: Int32) -> [UInt8]? = ProcessHelperEyes.startInfo
        var now: (_ pid: Int32) -> SessionProgram.ID? = ProcessHelperEyes.now
    }

    /// - Parameter person: who sits at the screen. The sessions are that person's.
    static func live(person: uid_t, ours: Int32 = getpid(), programs: Programs = Programs()) -> HelperEyes {
        HelperEyes(ours: ours, look: ProcessRef.live, facts: { facts($0, person, programs) },
                   teams: { ProcessHelperReads.waited { await ExtensionTeams().read() } }, connection: HelperReset.find)
    }

    /// The signature may take its 3 s, so the sessions are looked at after it: what is judged is the younger of the two.
    static func facts(_ ref: ProcessRef, _ person: uid_t, _ programs: Programs) -> ProgramFacts? {
        guard case .success(let token) = ProcessHelperReads.token(ref) else { return nil }
        var facts = ProcessHelperReads.facts(token, person, session: .unknown)
        facts.session = session(of: ref, person, programs)
        return facts
    }

    /// By the app's own rule. The helper asks no master on its socket, as the app does for the name: root connects to nothing that a
    /// person's program chose. So each dch with children is a master here, as one that does not answer is in the app.
    /// #3662: a program whose parent has ended is let through, unlike in the app. The caller checks `ref` before and after, so what has this pid in the list is that program.
    static func session(of ref: ProcessRef, _ person: uid_t, _ programs: Programs) -> ProgramFacts.Session {
        guard let all = programs.all(), let program = all.first(where: { $0.id.pid == ref.pid }) else { return .unknown }
        return SessionProgram.place(of: program.id, in: all, masters: SessionProgram.mastersWithoutAnswer(all, user: person),
                                    startInfo: programs.startInfo, now: programs.now, orphans: true)
    }

    // MARK: the kernel

    /// The list in one call, then each program's path, which can be missing.
    static func all() -> [SessionProgram]? {
        // It grows between asking for the size and reading; then the kernel says ENOMEM.
        for _ in 0..<4 {
            guard let records = records([CTL_KERN, KERN_PROC, KERN_PROC_ALL]) else {
                if errno == ENOMEM { continue }
                return nil
            }
            return records.isEmpty ? nil : records.map { program($0, path: path($0.kp_proc.p_pid)) }
        }
        return nil
    }

    static func now(_ pid: Int32) -> SessionProgram.ID? {
        // For a pid without a program the kernel answers with nothing and no error.
        guard let record = records([CTL_KERN, KERN_PROC, KERN_PROC_PID, pid])?.first, record.kp_proc.p_pid == pid else { return nil }
        return program(record, path: nil).id
    }

    static func startInfo(_ pid: Int32) -> [UInt8]? {
        var info = [UInt8](repeating: 0, count: 128)   // more than the 56, so that a longer answer shows
        let size = proc_pidinfo(pid, 17, 0, &info, Int32(info.count))
        return size > 0 ? Array(info.prefix(Int(size))) : nil
    }

    /// nil: `errno` says why.
    private static func records(_ name: [Int32]) -> [kinfo_proc]? {
        var name = name, size = 0
        let one = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&name, UInt32(name.count), nil, &size, nil, 0) == 0 else { return nil }
        guard size >= 0, size < 1 << 28 else { errno = EOVERFLOW; return nil }
        var records = [kinfo_proc](repeating: kinfo_proc(), count: size / one + 64)
        size = records.count * one
        guard sysctl(&name, UInt32(name.count), &records, &size, nil, 0) == 0 else { return nil }
        guard size >= 0, size % one == 0 else { errno = EIO; return nil }
        return Array(records.prefix(size / one))
    }

    private static func program(_ record: kinfo_proc, path: String?) -> SessionProgram {
        let start = record.kp_proc.p_un.__p_starttime
        let name = withUnsafeBytes(of: record.kp_proc.p_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return SessionProgram(id: .init(pid: record.kp_proc.p_pid, seconds: start.tv_sec, microseconds: start.tv_usec),
                              parentPID: record.kp_eproc.e_ppid, userID: record.kp_eproc.e_ucred.cr_uid,
                              hasEnded: Int32(record.kp_proc.p_stat) == SZOMB, name: name, path: path)
    }

    private static func path(_ pid: Int32) -> String? {
        var path = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let size = proc_pidpath(pid, &path, UInt32(path.count))
        return size > 0 ? String(decoding: path.prefix(Int(size)), as: UTF8.self) : nil
    }
}
