import Darwin
import Foundation
import ProcessHelperCore

/// #3654: does what an administrator said yes to, to one program: the `act` of HelperGrant.run, which has
/// judged the program just before.
///
/// A signal goes by the audit token alone: macOS compares the pid version in it at the moment of the signal, so it can reach no
/// other program that has the number by now. There is no second way: without a token nothing is sent.
enum ProcessHelperActs {
    /// Each gives 0 or the errno. A test gives its own.
    struct Kernel {
        /// Of this very start; ESRCH: not that program any more; EPERM: it is there, and macOS refuses.
        var token: (ProcessRef) -> Result<Data, POSIXError> = ProcessHelperReads.token
        var signal: (_ token: Data, _ signal: Int32) -> Int32 = ProcessHelperActs.signal
        /// setpriority, which knows a pid only.
        var priority: (_ which: Int32, _ pid: Int32, _ value: Int32) -> Int32 = ProcessHelperActs.priority
    }

    /// - Returns: for the caller, and for the log the errno, or 0.
    static func act(_ action: HelperAction, _ ref: ProcessRef, _ kernel: Kernel = Kernel()) -> (result: HelperResult, errno: Int32) {
        let token: Data
        switch kernel.token(ref) {
        case .success(let read): token = read
        case .failure(let error): return answer(error.code.rawValue)
        }
        switch action {
        case .purge: return (.notAllowed, 0)        // #3677: PurgeRun does it, to no program
        case .end: return answer(kernel.signal(token, SIGTERM))
        case .forceEnd: return answer(kernel.signal(token, SIGKILL))
        case .priority(let value): return byNumber(ref, kernel) { kernel.priority(PRIO_PROCESS, ref.pid, value) }
        case .background(let isOn): return byNumber(ref, kernel) { kernel.priority(PRIO_DARWIN_PROCESS, ref.pid, isOn ? PRIO_DARWIN_BG : 0) }
        case .close: return answer(EINVAL)          // HelperReset does it
        case .job: return (.notAllowed, 0)      // no program is ever asked about for it: HelperJobRun does it
        }
    }

    /// The token was right just before. When it is not any more, whatever the call said was perhaps said of another program: `gone`.
    /// Then the program that has the number now may have the new priority: it did an exec, or it got the number of one that ended,
    /// between the two looks. It is not put back: that would be one more call by number.
    private static func byNumber(_ ref: ProcessRef, _ kernel: Kernel, _ call: () -> Int32) -> (result: HelperResult, errno: Int32) {
        let why = call()
        if case .failure(let error) = kernel.token(ref), error.code == .ESRCH { return answer(ESRCH) }
        return answer(why)
    }

    /// EPERM: root may do all but what macOS keeps for itself. Every other errno is `unreadable`, as a failure of macOS' dialog is:
    /// macOS gave no answer that helps, and nothing was done.
    private static func answer(_ errno: Int32) -> (result: HelperResult, errno: Int32) {
        switch errno {
        case 0: (.done, 0)
        case ESRCH: (.gone, errno)
        case EPERM: (.protectedByMacOS, errno)
        default: (.unreadable, errno)
        }
    }

    // MARK: the kernel

    private static func signal(_ token: Data, _ signal: Int32) -> Int32 {
        guard token.count == MemoryLayout<audit_token_t>.size else { return EINVAL }
        var who = token.withUnsafeBytes { $0.loadUnaligned(as: audit_token_t.self) }
        return proc_signal_with_audittoken(&who, signal)
    }

    private static func priority(_ which: Int32, _ pid: Int32, _ value: Int32) -> Int32 {
        errno = 0
        guard setpriority(which, id_t(pid), value) != 0 else { return 0 }
        return errno == 0 ? EIO : errno
    }
}

extension ProcessHelperActing {
    static let live = ProcessHelperActing(
        system: ProcessInfo.processInfo.operatingSystemVersion, eyes: { ProcessHelperEyes.live(person: $0) },
        act: { ProcessHelperActs.act($0, $1) },
        later: { time, work in DispatchQueue.global().asyncAfter(deadline: .now() + .nanoseconds(Int(clamping: time)), execute: work) },
        close: { HelperReset.close($0, $1) },
        jobs: .live)
}
