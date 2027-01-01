import CCPoolKeeperCore
import Darwin
import Foundation

/// #3068: who is at the other end of a socket pair. The signature rule is the port keeper's own (PortKeeper, so that it
/// exists once), and the process must be the one expected there, so nobody can hand us a pipe that leads to the right program.
///
/// macOS has no name for who made the pipe or who holds it: LOCAL_PEERTOKEN gives the process that LAST USED the other end,
/// found by its pid, with the token that pid has NOW. A program can write first and then become the right one by exec, with
/// the same pid. So the order counts, for each side:
/// 0. The helper only, in `check`: its parent is still the program that started it (`starter`).
/// 1. `check`: the process, its user and signature; then nothing may lie in the pipe, for it may be from before an exec.
/// 2. Only then ask the other side for its first word (the helper's `ask`; Prosper's answer to it is `hello`).
/// 3. After every read that brings bytes, before they are decoded, `look`: the same token, byte for byte. Its last value
///    is raised by each exec.
///
/// Steps 1 to 3 alone are not enough for the helper. A foreign program can start it with the pipe as its own standard
/// output, leave a copy of that end with another child and become a program with the right signature that prints something
/// (`ProsperApp ctl`). The child writes `hello` and then lets it print: the last user is the proven process again, with the
/// same token, and that hello would count. Step 0 refuses such a parent. Prosper needs no such step: it made the pipe
/// itself and gave the other end to nobody but the helper.
package struct StagePeer: Sendable {
    /// The process that must be there.
    package var pid: @Sendable () -> pid_t
    /// Its signing identifier.
    package let identifier: String
    package var user: @Sendable (Int32) -> uid_t? = PortKeeper.systemPeerUID
    package var token: @Sendable (Int32) -> Data? = PortKeeper.systemPeerToken
    package var signed: @Sendable (_ token: Data, _ team: String, _ identifier: String) -> Bool = PortKeeper.systemSigned
    package var team: @Sendable () -> String? = { PortKeeper.systemOwnTeam }
    /// What the kernel keeps about our own start (`systemStarter`). No closure: the other side is not our parent.
    package var starter: (@Sendable () -> Data?)?
    #if DEBUG
    /// For tests, which have no signature to show. Everything else holds.
    package var skipsSignature = false
    #endif

    package init(identifier: String, pid: @escaping @Sendable () -> pid_t) { (self.identifier, self.pid) = (identifier, pid) }

    /// For a helper: Prosper, which must be our parent. #3416: for the clean-up process that is the memory tool.
    package static func parent(identifier: String = PortKeeper.appIdentifier) -> StagePeer {
        var peer = StagePeer(identifier: identifier) { getppid() }
        peer.starter = systemStarter
        return peer
    }
    /// For Prosper: the helper it started as `pid`. codesign names a bare program after its file (scripts/bundle.sh).
    package static func child(_ pid: pid_t, identifier: String = "ProsperAppStage") -> StagePeer { StagePeer(identifier: identifier) { pid } }

    package enum Proof: Sendable {
        case proven(StageProven)
        /// Not proven, or something lies in the pipe already.
        case foreign
        /// All else is right, but this macOS does not keep which version of our parent started us.
        case oldMacOS
    }

    package func check(_ pipe: Int32) -> Proof {
        guard user(pipe) == getuid(), let token = token(pipe), let who = Self.names(token), who.pid == pid(), who.user == getuid(),
              isSigned(token), !StagePipe.holdsBytes(pipe) else { return .foreign }
        if let starter {
            guard let version = starter().flatMap(Self.starterVersion) else { return .foreign }
            if version == 0 { return .oldMacOS }
            guard version == who.version else { return .foreign }
        }
        return .proven(StageProven(token: token, read: self.token))
    }

    /// nil: not proven, for whatever reason.
    package func prove(_ pipe: Int32) -> StageProven? {
        if case .proven(let who) = check(pipe) { who } else { nil }
    }

    /// PROC_PIDUNIQIDENTIFIERINFO, 17, about this process; nil: an error. It is not in the public SDK. The numbers here are
    /// from `struct proc_uniqidentifierinfo` in bsd/sys/proc_info_private.h of xnu-11417.101.15 (macOS 15.4): 56 bytes, at
    /// byte 36 `p_orig_ppidversion`, the pid version our parent had when it started us. It stays when our parent changes or
    /// ends. In the kernel of macOS 15.0 (xnu-11215.1.10) that place is reserved and always 0.
    @Sendable package static func systemStarter() -> Data? {
        var info = [UInt8](repeating: 0, count: 128)   // more than the 56, so that a longer answer shows
        let size = proc_pidinfo(getpid(), 17, 0, &info, Int32(info.count))
        return size > 0 ? Data(info.prefix(Int(size))) : nil
    }

    private static func starterVersion(_ info: Data) -> UInt32? {
        guard info.count == 56 else { return nil }
        return info.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 36, as: UInt32.self) }
    }

    private func isSigned(_ token: Data) -> Bool {
        #if DEBUG
        if skipsSignature { return true }
        #endif
        guard let team = team() else { return false }   // a build without a team trusts nobody
        return signed(token, team, identifier)
    }

    /// The second, the sixth and the eighth value of an audit token (audit_token_to_euid, _pid, _pidversion). The user is read here too:
    /// for a socket pair the socket's own user is the one who made the pair, at both ends.
    private static func names(_ token: Data) -> (user: uid_t, pid: pid_t, version: UInt32)? {
        guard token.count == MemoryLayout<audit_token_t>.size else { return nil }
        return token.withUnsafeBytes {
            ($0.loadUnaligned(fromByteOffset: 4, as: uid_t.self), $0.loadUnaligned(fromByteOffset: 20, as: pid_t.self),
             $0.loadUnaligned(fromByteOffset: 28, as: UInt32.self))
        }
    }
}

/// The other end as it was proven.
package struct StageProven: Sendable {
    package enum Look: Equatable, Sendable {
        case same
        /// The pipe has ended: what was read were its last words, and so is the rest that still lay there. Between a read and
        /// this look it can have said more.
        case gone(rest: [UInt8])
        case other
    }
    /// The whole audit token, 32 bytes.
    fileprivate let token: Data
    fileprivate let read: @Sendable (Int32) -> Data?

    /// #3416: whether a token that came another way, with a Mach message, names the same start of the same process.
    package func isToken(_ other: Data) -> Bool { other == token }

    /// Not for other modules: who gets `.gone` must take last words only, and `hand` sees to that.
    func look(_ pipe: Int32) -> Look {
        if let now = read(pipe) { return now == token ? .same : .other }
        return StagePipe.rest(pipe).map(Look.gone) ?? .other
    }

    /// #3614: as the other `hand`, for a pipe on which files travel. false: whoever has `load` lets go of it, which closes its file, and nobody
    /// has looked at it.
    package func hand(_ load: StageLoad, from pipe: Int32, to decoder: inout some StageTakingFiles) -> Bool {
        if let now = read(pipe) {
            guard now == token else { return false }
            decoder.push(load)
        } else {
            guard let rest = StagePipe.restOfLoads(pipe) else { return false }
            decoder.onlyLastWords = true
            for one in [load] + rest { decoder.push(one) }
        }
        return true
    }

    /// Hands bytes that were just read from `pipe` to the decoder. false: they are somebody else's, and none was handed on.
    /// Of a process that is gone the decoder gives only its last words from here on (StageMessage.isLastWord).
    package func hand(_ bytes: [UInt8], from pipe: Int32, to decoder: inout some StageTaking) -> Bool {
        switch look(pipe) {
        case .other: return false
        case .gone(let rest):
            decoder.onlyLastWords = true
            decoder.push(bytes + rest)
        case .same: decoder.push(bytes)
        }
        return true
    }
}

/// Calls `end` once `after` seconds have passed since the parent ended, on a queue of its own: the pipe's end is how the
/// helper leaves in order, and this is for the case that a call into macOS keeps the server's queue busy then.
package enum StageLifeline {
    package static func hold(parent: pid_t, after: Double, end: @escaping @Sendable () -> Void) -> DispatchSourceProcess {
        let queue = DispatchQueue(label: "eu.illegible.prosper.stage-lifeline")
        let source = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: queue)
        source.setEventHandler { queue.asyncAfter(deadline: .now() + after, execute: end) }
        source.resume()
        return source
    }
}
