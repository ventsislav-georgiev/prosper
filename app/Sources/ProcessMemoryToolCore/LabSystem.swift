import CCPoolKeeperCore
import Darwin
import Foundation
import ProcessMemoryCore
import ProtectedPrograms

/// What the kernel says of one process now.
package struct LabFacts: Equatable, Sendable {
    package var pid: pid_t
    package var unique: UInt64
    package var version: UInt32
    /// Effective, real and saved.
    package var users: [uid_t]
    /// nil: not told.
    package var path: String?
    /// The signing flags (CS_...); nil: not told.
    package var flags: UInt32?
    package init(pid: pid_t, unique: UInt64, version: UInt32, users: [uid_t], path: String?, flags: UInt32?) {
        (self.pid, self.unique, self.version, self.users, self.path, self.flags) = (pid, unique, version, users, path, flags)
    }

    /// One of Apple's own programs, by the kernel's mark.
    package var isApples: Bool { flags.map { $0 & LabSystem.platform != 0 } ?? false }

    package func isStill(_ target: LabTarget) -> Bool { pid == target.pid && unique == target.unique && version == target.version && path == target.path }
}

/// What may be asked about a program whose facts passed `LabSystem.refusal`.
package enum LabVerdict: Sendable, Equatable {
    case never(LabFailure)
    case ask(maker: String?, lines: [ProgramVerdict.Line], ownBuildBox: Bool)
}

/// macOS, as the memory tool needs it. A seam: a test replaces single calls.
package struct LabSystem: Sendable {
    package var me: pid_t = getpid()
    package var parent: pid_t = getppid()
    package var user: uid_t = getuid()
    /// The app this tool lies in, with a slash at the end; nil outside of one. Nothing in it is ever opened.
    package var home: String? = LabSystem.home(of: Bundle.main.executablePath)
    package var look: @Sendable (pid_t) -> LabFacts? = LabSystem.systemLook
    package var judge: @Sendable (LabFacts, LabSession) async -> LabVerdict = LabSystem.systemJudge
    /// Tells of the end of a process and of an exec in it, until the answer is dropped.
    package var watch: @Sendable (pid_t, @escaping @Sendable () -> Void) -> LabWatch = LabSystem.systemWatch
    /// The one call that may make macOS ask the person, and wait for the answer. Never on the tool's queue, only after a yes.
    package var readPort: @Sendable (LabYes) -> (kern_return_t, mach_port_t)

    /// The same for the port that can change the program, when the first change comes.
    package var controlPort: @Sendable (LabYes) -> (kern_return_t, mach_port_t)
    /// Takes over the port and gives it back when it is another program's.
    package var writer: @Sendable (mach_port_t, TargetIdentity) throws(TargetRefusal) -> any LabWriting = { port, target throws(TargetRefusal) in
        try MachWriter(port: port, expecting: target)
    }

    /// #3560: nanoseconds of the clock for the ten minutes. CLOCK_MONOTONIC_RAW: nobody can set it, and it goes on while the Mac sleeps
    /// (CLOCK_UPTIME_RAW and DispatchTime stand still then).
    package var clock: @Sendable () -> UInt64 = { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) }
    /// Calls once on the queue, after so many nanoseconds of that clock; nil: macOS gave none.
    package var alarm: @Sendable (UInt64, DispatchQueue, @escaping @Sendable () -> Void) -> LabAlarm? = LabAlarm.system

    /// #3467: how old a left-over file is.
    package var date: @Sendable () -> Date = { Date() }
    /// What a map is made from.
    package var mapSource: @Sendable (MachReader) -> PointerMapJob.Source = { PointerMapJob.Source($0) }
    /// What texts are looked for in.
    package var textSource: @Sendable (MachReader) -> MemoryTextsJob.Source = { MemoryTextsJob.Source($0) }

    package init(readPort: @escaping @Sendable (LabYes) -> (kern_return_t, mach_port_t) = LabPort.system,
                 controlPort: @escaping @Sendable (LabYes) -> (kern_return_t, mach_port_t) = LabPort.control) {
        (self.readPort, self.controlPort) = (readPort, controlPort)
    }

    /// Before any question; nil: nothing against it so far.
    package func refusal(_ target: LabTarget) -> LabFailure? {
        if target.pid <= 1 { return .system }
        if target.pid == me { return .itself }
        if target.pid == parent { return .parent }
        guard let now = look(target.pid) else { return .gone }
        guard now.unique == target.unique, now.version == target.version else { return .anotherProgram }
        guard now.users.allSatisfy({ $0 == user }) else { return .otherUser }
        guard now.isStill(target), let path = now.path else { return .anotherProgram }
        if let home, path.hasPrefix(home) { return .prosper }
        guard let flags = now.flags else { return .unreadable }
        if flags & Self.platform != 0 { return .apple }
        // A build that lets itself be debugged (out of Xcode) is given by macOS, hardened or not.
        if flags & Self.hardened != 0, flags & Self.debuggable == 0 { return .hardened }
        return nil
    }

    /// CS_PLATFORM_BINARY, CS_RUNTIME and CS_GET_TASK_ALLOW, from osfmk/kern/cs_blobs.h of xnu; not in the public SDK.
    static let platform: UInt32 = 0x0400_0000, hardened: UInt32 = 0x0001_0000, debuggable: UInt32 = 0x0000_0004

    static func home(of program: String?) -> String? {
        guard let program, let end = program.range(of: ".app/Contents/", options: .backwards) else { return nil }
        return String(program[..<end.lowerBound]) + ".app/"
    }

    // MARK: the real calls

    /// PROC_PIDUNIQIDENTIFIERINFO (StagePeer.systemStarter says where it is from): at byte 16 the unique id, at 32 the version.
    /// Asked before and after the rest, so that all of it is about one start.
    @Sendable static func systemLook(_ pid: pid_t) -> LabFacts? {
        func who() -> (UInt64, UInt32)? {
            var info = [UInt8](repeating: 0, count: 128)
            guard proc_pidinfo(pid, 17, 0, &info, Int32(info.count)) == 56 else { return nil }
            return info.withUnsafeBytes { ($0.loadUnaligned(fromByteOffset: 16, as: UInt64.self), $0.loadUnaligned(fromByteOffset: 32, as: UInt32.self)) }
        }
        var short = proc_bsdshortinfo(), path = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN)), flags: UInt32 = 0
        let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
        guard let (unique, version) = who(), proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &short, size) == size else { return nil }
        let length = proc_pidpath(pid, &path, UInt32(path.count))
        let isTold = csops.map { $0(pid, 0 /* CS_OPS_STATUS */, &flags, MemoryLayout<UInt32>.size) == 0 } ?? false
        guard let again = who(), again == (unique, version) else { return nil }
        return LabFacts(pid: pid, unique: unique, version: version, users: [short.pbsi_uid, short.pbsi_ruid, short.pbsi_svuid],
                        path: length > 0 ? String(bytes: path.prefix(Int(length)), encoding: .utf8) : nil, flags: isTold ? flags : nil)
    }

    private typealias CSOps = @convention(c) @Sendable (pid_t, UInt32, UnsafeMutableRawPointer?, Int) -> Int32
    private static let csops = LabPort.find("csops", CSOps.self)

    @Sendable static func systemJudge(_ facts: LabFacts, _ session: LabSession) async -> LabVerdict {
        guard let token = LabPort.token(facts) else { return .never(.gone) }
        let known: ProgramFacts.Session = switch session {
        case .none: .none
        case .agent: .agent
        case .master: .master
        case .unknown: .unknown
        }
        let reader = ProgramReader(ourTeam: PortKeeper.systemOwnTeam, person: getuid(), limit: 10) { _ in [] }
        var found = await reader.facts(running: token, session: known)
        // Nobody was asked for installed copies: that is "not known", not "there is none".
        found.makersCopyInstalled = nil
        return verdict(ProgramVerdict.of(found), maker: found.maker)
    }

    static func verdict(_ verdict: ProgramVerdict, maker: String?) -> LabVerdict {
        switch verdict {
        case .ask(let lines, let box): .ask(maker: maker, lines: lines, ownBuildBox: box)
        case .never(.listed(.prosper)): .never(.prosper)
        case .never(.listed(.system)): .never(.apple)
        case .never(.otherUser): .never(.otherUser)
        case .never(.unreadable), .never(.tookTooLong): .never(.unreadable)
        case .never(.listed), .never(.liveSession), .never(.changedCopy): .never(.protected)
        }
    }

    @Sendable static func systemWatch(_ pid: pid_t, _ onEnd: @escaping @Sendable () -> Void) -> LabWatch {
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: [.exit, .exec], queue: .global(qos: .userInitiated))
        source.setEventHandler(handler: onEnd)
        source.resume()
        return LabWatch(source)
    }
}

/// Ends its watch when dropped.
package final class LabWatch: @unchecked Sendable {   // the source is only cancelled
    private let source: DispatchSourceProcess?
    package init(_ source: DispatchSourceProcess?) { self.source = source }
    deinit { source?.cancel() }
}
