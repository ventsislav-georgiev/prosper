// The single seam for "may this process be killed — and kill it".
//
// TRUST BOUNDARY. Two consumers share it and neither owns a copy of the rules:
//   * the killproc extension, through `host.process.refusal` / `host.process.kill`
//   * the stats popups' process lists, natively (StatsPopupView)
//
// Refusals: pid <= 1 (kernel_task / launchd), Prosper's own pid, a process that
// no longer exists, a name blocklist, a process of another user (#3011), and, when the
// caller says when the process it means started, any other one with its pid (#3019). The
// name and the owner are resolved HERE from the pid via libproc — a caller never
// gets to say what a pid is called or whose it is, so a caller can never talk its
// way past the rules.
//
// #2747 (OQ-257, plan #2745 phase 2): moved unchanged from ProsperApp to the kernel, so the engine's
// EngineExtensionHostServices answers host.process with these rules and the stats popups import them from here.

import Darwin
import Foundation

package enum KillProcessSupport {
    /// Processes macOS (or the user) cannot survive losing. Matched on the
    /// executable's base name.
    package static let protectedNames: Set<String> = [
        "kernel_task", "launchd", "WindowServer", "loginwindow", "Prosper",
    ]

    /// Executable name for `pid` per libproc, or nil when the process is gone.
    package static func processName(_ pid: pid_t) -> String? {
        resolveName(pid, direct: directName, owner: processOwner, path: executablePath, short: shortName)
    }

    /// #3011: `proc_name` answers only for this user's processes (EPERM for the rest), so the others are named by
    /// their path, then by the short record. A process known to be this user's never takes the fallback: without a
    /// `proc_name` it stays "no such process", as before, and is not made killable by a second source.
    package static func resolveName(_ pid: pid_t,
                                    direct: (pid_t) -> String?,
                                    owner: (pid_t) -> uid_t?,
                                    path: (pid_t) -> String?,
                                    short: (pid_t) -> String?) -> String? {
        if let name = direct(pid) { return name }
        if owner(pid) == geteuid() { return nil }
        if let base = path(pid)?.split(separator: "/").last { return String(base) }
        return short(pid)
    }

    /// The user `pid` runs as (effective, as `proc_name` checks it), or nil when it cannot be read.
    package static func processOwner(_ pid: pid_t) -> uid_t? { shortRecord(pid)?.pbsi_uid }

    /// #3019: when `pid` started, in microseconds, or nil when it cannot be read (gone, or another user's). macOS gives
    /// the pid of an ended process to a new one; the pid and this together mean one process only.
    package static func startTime(_ pid: pid_t) -> UInt64? { ProcessGroups.startTime(pid) }

    private static func directName(_ pid: pid_t) -> String? {
        var buf = [UInt8](repeating: 0, count: 256)
        let n = buf.withUnsafeMutableBytes { proc_name(pid, $0.baseAddress, UInt32($0.count)) }
        return n > 0 ? text(buf) : nil
    }

    private static func executablePath(_ pid: pid_t) -> String? {
        var buf = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))   // PROC_PIDPATHINFO_MAXSIZE, a macro Swift does not import
        let n = buf.withUnsafeMutableBytes { proc_pidpath(pid, $0.baseAddress, UInt32($0.count)) }
        return n > 0 ? text(buf) : nil
    }

    /// Cut by the kernel to a field of 16 bytes (MAXCOMLEN); every protected name is shorter.
    private static func shortName(_ pid: pid_t) -> String? {
        guard let record = shortRecord(pid) else { return nil }
        return withUnsafeBytes(of: record.pbsi_comm) { text(Array($0)) }
    }

    /// PROC_PIDT_SHORTBSDINFO: the one record macOS gives about every user's processes.
    private static func shortRecord(_ pid: pid_t) -> proc_bsdshortinfo? {
        var record = proc_bsdshortinfo()
        let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
        return proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &record, size) == size ? record : nil
    }

    /// The text before the first NUL, or nil when there is none.
    private static func text(_ bytes: [UInt8]) -> String? {
        let name = String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        return name.isEmpty ? nil : name
    }

    /// Why killing `pid` is refused, or nil when it is allowed. The resolvers and
    /// own-pid are arguments purely so tests can drive the rules without real
    /// processes; production always takes the defaults.
    package static func refusal(pid: pid_t,
                        name: (pid_t) -> String? = processName,
                        owner: (pid_t) -> uid_t? = processOwner,
                        own: pid_t = getpid()) -> String? {
        if pid <= 1 { return "system pid" }
        if pid == own { return "that's Prosper" }
        guard let raw = name(pid)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return "no such process" }
        // `ps -o comm=` hands back a full path; libproc hands back a bare name.
        // Take the base name either way so both callers see the same rule.
        let base = String(raw.split(separator: "/").last ?? "")
        if protectedNames.contains(base) { return "protected: \(base)" }
        guard let uid = owner(pid) else { return "owner unknown" }
        if uid == geteuid() { return nil }
        return uid == 0 ? "belongs to root" : "belongs to another user"
    }

    /// #3670: what `refusal` says only because of the user. It comes last, so nothing else forbids it.
    package static let othersReasons: Set<String> = ["belongs to root", "belongs to another user"]

    /// Signals `pid` (SIGTERM, or SIGKILL when `force`). Returns nil when the
    /// signal was sent, or the refusal reason when the guards said no — the
    /// guards run here, so no caller can skip them.
    /// `expectedStart` (#3019): the `startTime` of the process the caller means. Another one, or none, is refused
    /// directly before the signal; nil asks for no such check.
    @discardableResult
    package static func kill(pid: pid_t, force: Bool, expectedStart: UInt64? = nil,
                     name: (pid_t) -> String? = processName,
                     owner: (pid_t) -> uid_t? = processOwner,
                     own: pid_t = getpid(),
                     start: (pid_t) -> UInt64? = startTime,
                     send: (pid_t, Int32) -> Int32 = { Darwin.kill($0, $1) }) -> String? {
        if let why = refusal(pid: pid, name: name, owner: owner, own: own) { return why }
        if let expectedStart, start(pid) != expectedStart { return "it has ended" }
        return send(pid, force ? SIGKILL : SIGTERM) == 0 ? nil : "kill failed"
    }

    // MARK: suspend and resume (#3093)

    /// What `refusal` and `kill` say of a process that is no longer the one the caller means.
    package static let goneReasons: Set<String> = ["no such process", "it has ended"]

    /// Programs the person needs to undo a suspend on this Mac, and why. Matched as `protectedNames` are.
    package static let neededToResume: [String: String] = {
        let windows = "without it you may not reach the window to resume it", keys = "without it the keyboard may not answer"
        let waits = "other programs wait for it, Prosper too"
        return ["Dock": windows, "Finder": windows, "SystemUIServer": windows, "ControlCenter": windows, "WindowManager": windows, "VoiceOver": windows,
                "TextInputMenuAgent": keys, "TextInputSwitcher": keys, "imklaunchagent": keys, "universalaccessd": keys,
                "cfprefsd": waits, "lsd": waits, "tccd": waits, "pboard": waits, "distnoted": waits, "fontd": waits]
    }()

    /// The parent of `pid` now, or nil when it cannot be read.
    package static func processParent(_ pid: pid_t) -> pid_t? { shortRecord(pid).flatMap { pid_t(exactly: $0.pbsi_ppid) } }

    /// Whether `pid` is stopped by a signal, or nil when it is gone.
    package static func isSuspended(_ pid: pid_t) -> Bool? { shortRecord(pid).map { $0.pbsi_status == UInt32(SSTOP) } }

    /// Why suspending `pid` is refused, or nil. All of `refusal`, then what would leave the person without a way back:
    /// the programs above, every program Prosper was started by, and every one it runs. `responsible` is macOS's own word
    /// on whose program a process is; it finds those that launchd starts for Prosper. No default: this target cannot ask.
    package static func suspendRefusal(pid: pid_t,
                                       responsible: (pid_t) -> pid_t?,
                                       parent: (pid_t) -> pid_t? = processParent,
                                       name: (pid_t) -> String? = processName,
                                       owner: (pid_t) -> uid_t? = processOwner,
                                       own: pid_t = getpid()) -> String? {
        if let why = refusal(pid: pid, name: name, owner: owner, own: own) { return why }
        let base = name(pid)?.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "/").last.map(String.init)
        if let base, let why = neededToResume[base] { return why }
        if isAbove(own, pid, parent) || responsible(pid) == own { return "Prosper runs it" }
        return isAbove(pid, own, parent) ? "Prosper was started by it" : nil
    }

    /// Whether `top` is a parent of `pid`, at any distance.
    private static func isAbove(_ top: pid_t, _ pid: pid_t, _ parent: (pid_t) -> pid_t?) -> Bool { isAbove(pid, parent) { $0 == top } }

    private static func isAbove(_ pid: pid_t, _ parent: (pid_t) -> pid_t?, _ isIt: (pid_t) -> Bool) -> Bool {
        var seen: Set<pid_t> = [pid], at = pid
        while let up = parent(at), up > 1, seen.insert(up).inserted {
            if isIt(up) { return true }
            at = up
        }
        return false
    }

    /// Stops `pid` (SIGSTOP) or lets it go on (SIGCONT). As `kill`: nil when the signal was sent, else why not, and the
    /// guards run here. Only a stop asks `suspendRefusal`. The start time is no option here.
    @discardableResult
    package static func setSuspended(_ suspended: Bool, pid: pid_t, expectedStart: UInt64,
                                     responsible: (pid_t) -> pid_t?,
                                     parent: (pid_t) -> pid_t? = processParent,
                                     name: (pid_t) -> String? = processName,
                                     owner: (pid_t) -> uid_t? = processOwner,
                                     own: pid_t = getpid(),
                                     start: (pid_t) -> UInt64? = startTime,
                                     send: (pid_t, Int32) -> Int32 = { Darwin.kill($0, $1) }) -> String? {
        let why = suspended ? suspendRefusal(pid: pid, responsible: responsible, parent: parent, name: name, owner: owner, own: own)
            : refusal(pid: pid, name: name, owner: owner, own: own)
        if let why { return why }
        guard start(pid) == expectedStart else { return "it has ended" }
        return send(pid, suspended ? SIGSTOP : SIGCONT) == 0 ? nil : "macOS did not allow it"
    }

    // MARK: quit, priority, background (#3136)

    /// `quit`: every rule let it through, and macOS said no.
    package static let quitNotTaken = "macOS did not take the request to quit"
    package static let cannotRaise = "macOS allows only an administrator to raise it again"

    /// Asks an app to quit through `ask`, behind the rules and the start time of `kill`. No signal is sent, also not when
    /// `ask` says no. No default for `ask`: this target knows no apps.
    package static func quit(pid: pid_t, expectedStart: UInt64,
                             ask: (pid_t) -> Bool,
                             name: (pid_t) -> String? = processName,
                             owner: (pid_t) -> uid_t? = processOwner,
                             own: pid_t = getpid(),
                             start: (pid_t) -> UInt64? = startTime) -> String? {
        if let why = refusal(pid: pid, name: name, owner: owner, own: own) { return why }
        guard start(pid) == expectedStart else { return "it has ended" }
        return ask(pid) ? nil : quitNotTaken
    }

    /// `suspendRefusal`'s reason, said of a program that would only become slower.
    package static func whyNotSlowed(_ why: String) -> String {
        neededToResume.values.contains(why) ? "this Mac needs it at full speed" : why
    }

    /// The nice value of `pid`, or nil when it is gone. -1 is a value too, so errno decides.
    package static func niceValue(_ pid: pid_t) -> Int32? {
        guard pid > 0 else { return nil }
        errno = 0
        let value = getpriority(PRIO_PROCESS, id_t(pid))
        return value == -1 && errno != 0 ? nil : value
    }

    /// Whether another process put `pid` in macOS's background state, or nil when it is gone. getpriority with
    /// PRIO_DARWIN_PROCESS answers 0 for such a process (tried on macOS 27.2), so it is read from the process's flags:
    /// PROC_FLAG_EXT_DARWINBG, which the SDK's header leaves out.
    package static func isInBackground(_ pid: pid_t) -> Bool? { shortRecord(pid).map { $0.pbsi_flags & 0x10000 != 0 } }

    /// Makes `pid` give way more. Behind the rules of a suspend. macOS lets a person only go up in nice.
    package static func setNice(_ nice: Int32, pid: pid_t, expectedStart: UInt64,
                                responsible: (pid_t) -> pid_t?,
                                parent: (pid_t) -> pid_t? = processParent,
                                name: (pid_t) -> String? = processName,
                                owner: (pid_t) -> uid_t? = processOwner,
                                own: pid_t = getpid(),
                                start: (pid_t) -> UInt64? = startTime,
                                now: (pid_t) -> Int32? = niceValue,
                                set: (Int32, pid_t, Int32) -> Int32 = { setpriority($0, id_t($1), $2) }) -> String? {
        if let why = suspendRefusal(pid: pid, responsible: responsible, parent: parent, name: name, owner: owner, own: own) { return whyNotSlowed(why) }
        guard let now = now(pid), start(pid) == expectedStart else { return "it has ended" }
        if nice < now { return cannotRaise }
        return set(PRIO_PROCESS, pid, nice) == 0 ? nil : "macOS did not allow it"
    }

    /// #3168: why no rule may put `pid` in the background each time its program starts, or nil. All that `setBackground` refuses,
    /// then the programs of macOS, those of Prosper, and all that runs in one of its sessions: a session that outlives Prosper
    /// is no child of the next one. `path`: as the kernel gives it. No default for the two that ask about a path.
    package static func ruleRefusal(pid: pid_t, path: String?,
                                    responsible: (pid_t) -> pid_t?,
                                    isOfMacOS: (String) -> Bool,
                                    isOfProsper: (String) -> Bool,
                                    parent: (pid_t) -> pid_t? = processParent,
                                    name: (pid_t) -> String? = processName,
                                    owner: (pid_t) -> uid_t? = processOwner,
                                    own: pid_t = getpid()) -> String? {
        if let why = suspendRefusal(pid: pid, responsible: responsible, parent: parent, name: name, owner: owner, own: own) {
            return goneReasons.contains(why) ? "it has ended" : whyNotSlowed(why)
        }
        if path?.isEmpty == false, isSession(name(pid)) { return isOfSessions }
        if let why = ruleRefusal(path: path, isOfMacOS: isOfMacOS, isOfProsper: isOfProsper) { return why }
        return isAbove(pid, parent) { isSession(name($0)) } ? "it runs in one of Prosper's sessions" : nil
    }

    /// #3183: what the path alone refuses, for a program that need not run.
    package static func ruleRefusal(path: String?, isOfMacOS: (String) -> Bool, isOfProsper: (String) -> Bool) -> String? {
        guard let path, !path.isEmpty else { return "macOS does not tell the program's file" }
        if isSession(path) { return isOfSessions }
        if isOfMacOS(path) { return "it is part of macOS" }
        return isOfProsper(path) ? "it is a part of Prosper" : nil
    }
    private static let isOfSessions = "Prosper's sessions run in it"
    private static func isSession(_ name: String?) -> Bool { name?.split(separator: "/").last == "dch" }

    /// macOS's background state on or off. On is behind the rules of a suspend; off, as a resume, only behind `refusal`.
    package static func setBackground(_ on: Bool, pid: pid_t, expectedStart: UInt64,
                                      responsible: (pid_t) -> pid_t?,
                                      parent: (pid_t) -> pid_t? = processParent,
                                      name: (pid_t) -> String? = processName,
                                      owner: (pid_t) -> uid_t? = processOwner,
                                      own: pid_t = getpid(),
                                      start: (pid_t) -> UInt64? = startTime,
                                      set: (Int32, pid_t, Int32) -> Int32 = { setpriority($0, id_t($1), $2) }) -> String? {
        let why = on ? suspendRefusal(pid: pid, responsible: responsible, parent: parent, name: name, owner: owner, own: own).map(whyNotSlowed)
            : refusal(pid: pid, name: name, owner: owner, own: own)
        if let why { return why }
        guard start(pid) == expectedStart else { return "it has ended" }
        return set(PRIO_DARWIN_PROCESS, pid, on ? PRIO_DARWIN_BG : 0) == 0 ? nil : "macOS did not allow it"
    }
}
