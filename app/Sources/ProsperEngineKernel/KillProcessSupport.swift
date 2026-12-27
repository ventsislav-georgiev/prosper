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
}
