import Foundation
import os

/// #3046: which dch session the caller of a command runs in, found by Prosper itself: from the connected socket to the
/// caller's process, up its parents to the nearest dch master, and from the master's arguments to its socket, which that
/// very process has to answer on. What the caller says about itself (`from`) counts for nothing here.
///
/// It keeps sessions apart that mix up their names. It is no wall against a program of the same user, which can start
/// something in any session.
///
/// Off the main thread, once per command, with nothing kept. No program is started and nothing is sent to the master.
package struct CallerSession: Sendable {
    /// The socket's file name without ".sock", and the one of the given folders it lies in, spelled as it was given.
    package struct Session: Equatable, Sendable {
        package let name: String, folder: String, master: Master
        package init(name: String, folder: String, master: Master) { (self.name, self.folder, self.master) = (name, folder, master) }
    }

    /// #3070: who a session is: its dch master, never its name. A new session of the same name is another one. The same two
    /// values in the same units as `SessionToken` of ProcessMemoryCore, which this target does not link.
    package struct Master: Hashable, Sendable {
        package let pid: pid_t
        /// Microseconds since 1970, as the kernel gives the start of a process.
        package let start: UInt64
        package init(pid: pid_t, start: UInt64) { (self.pid, self.start) = (pid, start) }

        /// nil: a start that is no time.
        package init?(pid: pid_t, entry: Entry) {
            guard let seconds = UInt64(exactly: entry.seconds), let rest = UInt64(exactly: entry.microseconds) else { return nil }
            let (whole, tooLarge) = seconds.multipliedReportingOverflow(by: 1_000_000)
            let (start, tooLate) = whole.addingReportingOverflow(rest)
            guard !tooLarge, !tooLate else { return nil }
            self.init(pid: pid, start: start)
        }
    }

    package enum Refusal: Error, Equatable, CaseIterable {
        case outside, otherFolder, noAnswer, changed
        /// #3070: only for a command with `provesUnsharedSession`.
        case shared, noSocket

        package var error: ControlError {
            switch self {
            case .outside: ControlError("run this inside a live agent session: there is none above this command, or what started the command has ended", code: "invalid")
            case .otherFolder: ControlError("the agent session above this command keeps its socket in a folder that is not listed here", code: "invalid")
            case .noAnswer: ControlError("the agent session above this command does not answer on its socket, or another process has taken its place", code: "invalid")
            case .changed: ControlError("the processes above this command changed while its session was looked for: run it again", code: "invalid")
            case .shared: ControlError("this Codex is shared by several agent sessions, so nobody can tell which one runs the command: start Codex with --no-daemon", code: "invalid")
            case .noSocket: ControlError("run this over the control socket from inside a live agent session: this call came without one, so nobody can tell whose it is", code: "invalid")
            }
        }
    }

    /// The process at the other end of a socket. `token` tells it from a later one with the same number.
    package struct Caller: Equatable, Sendable {
        package let pid: pid_t, token: Data
        package init(pid: pid_t, token: Data) { (self.pid, self.token) = (pid, token) }
        /// #3632: the login session it belongs to (audit_token_to_asid): one for all that the person started at this Mac,
        /// another for who came in over the network. nil: no whole token.
        package var login: UInt32? {
            guard token.count == MemoryLayout<audit_token_t>.size else { return nil }
            return token.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 6 * MemoryLayout<UInt32>.size, as: UInt32.self) }
        }
    }

    /// One process. Its start tells it from a later one with the same number.
    package struct Entry: Equatable, Sendable {
        package let seconds: Int, microseconds: Int32, parent: pid_t, isOurs: Bool
        package init(seconds: Int, microseconds: Int32, parent: pid_t, isOurs: Bool) {
            (self.seconds, self.microseconds, self.parent, self.isOurs) = (seconds, microseconds, parent, isOurs)
        }
        func isSame(as other: Entry) -> Bool { seconds == other.seconds && microseconds == other.microseconds }
    }

    /// The peer of a connected socket; nil: it cannot be read.
    package var caller: @Sendable (Int32) -> Caller?
    /// Whether that very process still runs.
    package var isRunning: @Sendable (Caller) -> Bool
    /// nil: no such process.
    package var entry: @Sendable (pid_t) -> Entry?
    /// The first arguments of a process, the program's own name included; nil: they cannot be read.
    package var arguments: @Sendable (pid_t) -> [String]?
    /// #3070: all of them, since "app-server" may come after any number of Codex' options; nil: `arguments` gives all.
    package var allArguments: (@Sendable (pid_t) -> [String]?)?
    /// The process that listens on the socket at a path; nil: nobody answers.
    package var owner: @Sendable (String) -> pid_t?
    /// A folder without links in its path.
    package var plain: @Sendable (String) -> String

    package init(caller: @escaping @Sendable (Int32) -> Caller?, isRunning: @escaping @Sendable (Caller) -> Bool,
                 entry: @escaping @Sendable (pid_t) -> Entry?, arguments: @escaping @Sendable (pid_t) -> [String]?,
                 allArguments: (@Sendable (pid_t) -> [String]?)? = nil,
                 owner: @escaping @Sendable (String) -> pid_t?, plain: @escaping @Sendable (String) -> String) {
        (self.caller, self.isRunning, self.entry, self.arguments, self.owner, self.plain) = (caller, isRunning, entry, arguments, owner, plain)
        self.allArguments = allArguments
    }

    /// The session of the process at the other end of `socket`, whose own socket is in one of `folders`. `unshared`: refuse
    /// a caller below a Codex that several sessions share.
    package func session(of socket: Int32, in folders: [String], unshared: Bool = false) -> Result<Session, Refusal> {
        guard let caller = caller(socket) else { return .failure(.changed) }
        for _ in 0..<2 {
            switch walk(from: caller, unshared: unshared) {
            case .changed: continue
            case .none: return .failure(.outside)
            case .shared: return .failure(.shared)
            case .master(let pid, let entry, let path): return confirmed(pid, entry, path, folders)
            }
        }
        return .failure(.changed)
    }

    private enum Walk { case master(pid_t, Entry, path: String), none, shared, changed }

    /// Up to the nearest master. After each step the process below is read again: while it still has its start and its
    /// parent, what was read of that parent is of no other process.
    private func walk(from caller: Caller, unshared: Bool = false) -> Walk {
        guard var entry = entry(caller.pid), isRunning(caller) else { return .changed }
        var pid = caller.pid, seen: Set<pid_t> = []
        while true {
            guard seen.insert(pid).inserted else { return .changed }
            let arguments = unshared ? (allArguments ?? arguments)(pid) : arguments(pid), above = entry.parent > 1 ? self.entry(entry.parent) : nil
            guard let now = self.entry(pid), now.isSame(as: entry), now.parent == entry.parent else { return .changed }
            if let arguments {
                if let path = Self.masterPath(arguments) { return .master(pid, entry, path: path) }
                // shortcut: #3046: a codex process with the argument "app-server" is shared by several sessions, so the master
                // above it is only that of the session which started it. #3070: refused for the commands that ask for it; the
                // others (web.*) go on to that master, until this is tried on a real Codex.
                if unshared, arguments.contains("app-server"), arguments.first.map({ ($0 as NSString).lastPathComponent }) == "codex" { return .shared }
            } else if entry.isOurs {
                return .changed   // it may be the master, so not on to one further up
            }
            guard entry.parent > 1 else { return .none }
            guard let above else { return .changed }
            (pid, entry) = (entry.parent, above)
        }
    }

    /// The socket's path of `<dch> --master-of <path> -- <command...>`; nil: no master.
    package static func masterPath(_ arguments: [String]) -> String? {
        guard arguments.count >= 5, arguments[1] == "--master-of", arguments[3] == "--" else { return nil }
        let path = arguments[2], file = (path as NSString).lastPathComponent
        return path.hasPrefix("/") && file.hasSuffix(".sock") && file != ".sock" ? path : nil
    }

    /// Its socket is in one of `folders` and answered by that very process, which is still the one of `entry`.
    package func confirmed(_ pid: pid_t, _ entry: Entry, _ path: String, _ folders: [String]) -> Result<Session, Refusal> {
        let own = plain((path as NSString).deletingLastPathComponent)
        guard let folder = folders.first(where: { plain($0) == own }) else { return .failure(.otherFolder) }
        guard owner(path) == pid, self.entry(pid)?.isSame(as: entry) == true, let master = Master(pid: pid, entry: entry) else { return .failure(.noAnswer) }
        return .success(Session(name: String((path as NSString).lastPathComponent.dropLast(5)), folder: folder, master: master))
    }
}

// MARK: - The end of a session

extension CallerSession {
    /// #3070: tells once, on the queue it is given, that a master has ended: by the kernel's event, or because right after
    /// the registration for that event its number has no process or one with another start.
    ///
    /// It has to be kept: letting go of it stops it. After the end or `stop` it holds nothing. A `stop` on that queue, if it
    /// is a serial one, is final; from elsewhere an answer that has already begun still runs.
    package final class MasterWatch: Sendable {
        /// Asks the kernel for the end of a process. Both closures run on the queue: `registered` once the kernel has the
        /// question, `ended` at the end, also when there was no such process to begin with. The result withdraws it.
        package typealias Kernel = @Sendable (_ pid: pid_t, _ queue: DispatchQueue, _ registered: @escaping @Sendable () -> Void,
                                              _ ended: @escaping @Sendable () -> Void) -> @Sendable () -> Void

        private struct Parts: Sendable {
            var tell: (@Sendable () -> Void)?, withdraw: (@Sendable () -> Void)?
        }
        private let parts: OSAllocatedUnfairLock<Parts>

        package init(_ master: Master, on queue: DispatchQueue, entry: @escaping @Sendable (pid_t) -> Entry? = CallerSession.live.entry,
                     kernel: Kernel = MasterWatch.kernel, tell: @escaping @Sendable () -> Void) {
            parts = OSAllocatedUnfairLock(initialState: Parts(tell: tell))
            let withdraw = kernel(master.pid, queue, { [weak self] in
                let now = entry(master.pid).flatMap { Master(pid: master.pid, entry: $0) }
                if now != master { self?.end(telling: true) }
            }, { [weak self] in self?.end(telling: true) })
            // The answer may have come before there was anything to withdraw.
            let isOver = parts.withLock { parts in
                if parts.tell != nil { parts.withdraw = withdraw }
                return parts.tell == nil
            }
            if isOver { withdraw() }
        }

        deinit { end(telling: false) }

        /// No answer from here on. Any number of times, also from inside the answer.
        package func stop() { end(telling: false) }

        /// Whoever takes the parts out is the only one to use them.
        private func end(telling: Bool) {
            let taken = parts.withLock { parts in
                defer { parts = Parts() }
                return parts
            }
            taken.withdraw?()
            if telling { taken.tell?() }
        }

        package static let kernel: Kernel = { pid, queue, registered, ended in
            let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
            // The registration itself is not done when `resume` returns.
            source.setRegistrationHandler { registered() }
            source.setEventHandler { ended() }
            source.resume()
            return { source.cancel() }
        }
    }
}

// MARK: - The real reads

extension CallerSession {
    package static let live = CallerSession(
        caller: { fd in
            var token = audit_token_t()
            var size = socklen_t(MemoryLayout<audit_token_t>.size)
            guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0, Int(size) == MemoryLayout<audit_token_t>.size else { return nil }
            return Caller(pid: pid_t(bitPattern: token.val.5), token: withUnsafeBytes(of: &token) { Data($0) })   // audit_token_to_pid
        },
        isRunning: { caller in
            guard caller.token.count == MemoryLayout<audit_token_t>.size else { return false }
            var token = audit_token_t(), path = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
            _ = withUnsafeMutableBytes(of: &token) { caller.token.copyBytes(to: $0) }
            // ESRCH: no process has this token. Any other failure is about its path, such as a program that was replaced.
            return proc_pidpath_audittoken(&token, &path, UInt32(path.count)) > 0 || errno != ESRCH
        },
        entry: { pid in
            var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
            var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
            guard sysctl(&name, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
            let start = info.kp_proc.p_un.__p_starttime
            return Entry(seconds: start.tv_sec, microseconds: start.tv_usec, parent: info.kp_eproc.e_ppid, isOurs: info.kp_eproc.e_ucred.cr_uid == getuid())
        },
        arguments: { firstArguments($0, 5) },
        allArguments: { firstArguments($0, .max) },
        owner: { path in
            for _ in 0..<2 {   // a second connection: the first may meet a full queue or be closed before it was asked
                guard let fd = ControlServer.connect(path) else { continue }
                defer { Darwin.close(fd) }
                var pid: pid_t = 0, size = socklen_t(MemoryLayout<pid_t>.size)
                if getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0 { return pid }
            }
            return nil
        },
        plain: { path in
            guard let real = realpath(path, nil) else { return path }
            defer { free(real) }
            return String(cString: real)
        })

    /// The first `most` arguments, from KERN_PROCARGS2: their count, the program's path, zeros, then each with a zero at
    /// its end. The environment comes after them and is not read.
    private static func firstArguments(_ pid: pid_t, _ most: Int) -> [String]? {
        var name: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid], size = 0
        let head = MemoryLayout<Int32>.size
        guard sysctl(&name, 3, nil, &size, nil, 0) == 0, size > head, size <= 16 << 20 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&name, 3, &bytes, &size, nil, 0) == 0, size > head, size <= bytes.count else { return nil }
        return firstArguments(in: Array(bytes.prefix(size)), most)
    }

    static func firstArguments(in bytes: [UInt8], _ most: Int) -> [String]? {
        let head = MemoryLayout<Int32>.size, size = bytes.count
        guard size > head else { return nil }
        let count = min(most, Int(bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }))
        // #3126: not past all zeros (a first argument may be empty); the aligned start, as ProcessArguments.parse.
        let path = bytes[head...].prefix { $0 != 0 }.count
        var rest = bytes[min(head + (path + 8) / 8 * 8, size)...], all: [String] = []
        while all.count < count, !rest.isEmpty {
            let one = rest.prefix { $0 != 0 }
            all.append(String(decoding: one, as: UTF8.self))
            rest = rest[one.endIndex...].dropFirst()
        }
        return all
    }
}
