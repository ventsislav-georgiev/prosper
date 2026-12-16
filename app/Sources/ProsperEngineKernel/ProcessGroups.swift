import Foundation
import os

/// #2693 (docs/prosper-as-library.md section 3 step 5): the process-group kill and the live-group registry, out of
/// CodexHarness so ProcessRun can live in the kernel. The bodies are CodexHarness's, unchanged: they signal a group by
/// the pgid a caller passes (a child it spawned), never by a name or a pattern. CodexHarness keeps its names as
/// forwarders, so its callers (BunHarness, DchCtl, the quit drain) and ProcessGroupKillTests reach these same statics.
package enum ProcessGroups {
    /// Every codex group started and not yet torn down, readable off the actor so the
    /// quit path can reach it synchronously (#361), with its leader's start time for the
    /// drain's probe (#387). Internal for ProcessGroupKillTests.
    package static let livePGIDs = OSAllocatedUnfairLock(initialState: [pid_t: UInt64]())

    /// A process's start time in microseconds (proc_pidinfo PROC_PIDTBSDINFO), nil once
    /// the pid is gone: a pid alone can be reused, pid plus start time cannot.
    package nonisolated static func startTime(_ pid: pid_t) -> UInt64? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
    }

    /// Every signal killGroup/escalate send, liveness probes included, goes through
    /// here so ProcessGroupKillTests can record them without signalling anything.
    package nonisolated(unsafe) static var sendSignal: @Sendable (pid_t, Int32) -> Int32 = { kill($0, $1) }

    /// codex runs as the leader of its own process group: Foundation's `Process`
    /// spawns with POSIX_SPAWN_SETPGROUP, so pgid == pid (the E2E tests assert it).
    /// Signal the group, not the pid, so the MCP servers and tools codex started go
    /// with it instead of being reparented to launchd. SIGTERM now; SIGKILL whatever
    /// is still in the group after `grace`. Detached by default so a slow exit can't
    /// block the caller; `blocking` runs the same wait inline for the two quit-path
    /// callers, BunHarness.stopHost and `killLiveGroupsBlocking` (from
    /// applicationWillTerminate), where `atexit { _exit(0) }` would end us before a
    /// detached SIGKILL fires (#327, #361). A healthy group exits in milliseconds and
    /// the wait returns early. The detached wait gets its own thread, not a GCD global
    /// queue: the kernel stops admitting global-queue work while ncpu cooperative threads
    /// are blocked, and the SIGKILL must not depend on that (#446).
    /// ponytail: a child that moves to its own group or session (`setsid` for a PTY)
    /// is out of reach; codex itself has to end those on SIGTERM.
    package nonisolated static func killGroup(_ pgid: pid_t, grace: TimeInterval = 3, blocking: Bool = false) {
        guard mayKillGroup(pgid) else { return }
        _ = sendSignal(-pgid, SIGTERM)
        if blocking { escalate(pgid, grace: grace) }
        else { Thread.detachNewThread { escalate(pgid, grace: grace) } }
    }

    /// kill(-0)/kill(-1) would hit us / everything. QA #105: every caller (codex here, DchCtl, PidGuards)
    /// passes a child's pid, never a looked-up pgid, so `!= getpgrp()` does not fire for them (our group's
    /// id is our leader's pid, alive while we are); it stays as the belt for a caller that passes a pgid.
    /// A codex that does not lead its group is not signalled here at all (ESRCH): shutdown signals its pid.
    /// A pure predicate so ProcessGroupKillTests pins it without sending a signal (#327).
    package nonisolated static func mayKillGroup(_ pgid: pid_t) -> Bool { pgid > 1 && pgid != getpgrp() }

    /// Wait up to `grace` for the group to empty, then SIGKILL it and wait (≤1 s) for
    /// the kill to land, so a blocking caller returns with the group gone. The group
    /// leaves `livePGIDs` only here, at the end: a quit during the grace still finds it
    /// and kills it inline instead of leaving a TERM-ignoring member behind (#377).
    /// A group SIGKILL did not empty stays registered for a later quit, behind the
    /// drain's probe (#387). A no-op for groups the quit drain already took, and for
    /// BunHarness's groups.
    private nonisolated static func escalate(_ pgid: pid_t, grace: TimeInterval) {
        var survived = false
        defer { if !survived { livePGIDs.withLock { _ = $0.removeValue(forKey: pgid) } } }
        var deadline = Date().addingTimeInterval(grace)
        while sendSignal(-pgid, 0) == 0, Date() < deadline { usleep(50_000) }
        guard sendSignal(-pgid, 0) == 0 else { return }
        _ = sendSignal(-pgid, SIGKILL)
        deadline = Date().addingTimeInterval(1)
        while sendSignal(-pgid, 0) == 0, Date() < deadline { usleep(20_000) }
        if sendSignal(-pgid, 0) == 0 {
            survived = true
            NSLog("prosper: codex group %d outlived SIGKILL by 1 s; left registered for the quit drain", pgid)
        }
    }
}
