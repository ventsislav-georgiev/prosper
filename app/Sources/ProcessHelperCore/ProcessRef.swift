import Darwin

/// #3199: one start of one program, as the app names it to the root helper: three numbers, nothing else. The kernel gives a
/// unique id once and keeps it over an exec; the pid version changes at each start and at each exec, so after an exec this is
/// another program.
package struct ProcessRef: Sendable, Hashable {
    package let pid: Int32
    package let uniqueID: UInt64
    package let pidVersion: Int32

    package init(pid: Int32, uniqueID: UInt64, pidVersion: Int32) {
        (self.pid, self.uniqueID, self.pidVersion) = (pid, uniqueID, pidVersion)
    }

    /// What the kernel says of a pid now.
    package enum Look: Sendable, Equatable {
        case found(ProcessRef)
        case none
        case unreadable
    }

    /// Whether this is still that program: `.done`, or why not. What cannot be read is refused.
    package func check(ours: Int32, _ look: (_ pid: Int32) -> Look) -> HelperResult {
        guard pid > 1, pid != ours else { return .notAllowed }
        switch look(pid) {
        case .found(let now): return now == self ? .done : .gone
        case .none: return .gone
        case .unreadable: return .unreadable
        }
    }

    /// The kernel's calls take a pid alone, and that pid can be another program's from one moment to the next. So the check
    /// stands before and after `work`; what was read of another program is dropped. `work` gives nil when it could not read.
    package func read<Value>(ours: Int32, _ look: (_ pid: Int32) -> Look, _ work: () -> Value?) -> (HelperResult, Value?) {
        let before = check(ours: ours, look)
        guard before == .done else { return (before, nil) }
        let value = work()
        let after = check(ours: ours, look)
        guard after == .done else { return (after, nil) }
        return value == nil ? (.unreadable, nil) : (.done, value)
    }

    /// PROC_PIDUNIQIDENTIFIERINFO, 17: not in the public SDK. `struct proc_uniqidentifierinfo` of xnu's
    /// bsd/sys/proc_info_private.h: 56 bytes, the unique id at 16, the pid version at 32. Both come from one call, so from
    /// the same moment. Any other size, or a zero in either: unreadable.
    package static func live(_ pid: Int32) -> Look {
        var info = [UInt8](repeating: 0, count: 128)   // more than the 56, so that a longer answer shows
        errno = 0
        let size = proc_pidinfo(pid, 17, 0, &info, Int32(info.count))
        let why = errno
        guard size > 0 else { return why == ESRCH ? .none : .unreadable }
        return found(pid, Array(info.prefix(Int(size))))
    }

    static func found(_ pid: Int32, _ info: [UInt8]) -> Look {
        guard info.count == 56 else { return .unreadable }
        let (uniqueID, version) = info.withUnsafeBytes {
            ($0.loadUnaligned(fromByteOffset: 16, as: UInt64.self), $0.loadUnaligned(fromByteOffset: 32, as: Int32.self))
        }
        guard uniqueID != 0, version != 0 else { return .unreadable }
        return .found(ProcessRef(pid: pid, uniqueID: uniqueID, pidVersion: version))
    }
}
