import CCPoolKeeperCore
import Darwin
import Foundation

/// #3061: whether the other end of the pipe is Prosper. The rule is the port keeper's own (same user; by the audit token,
/// signed as Prosper with this program's team; a program without a team of its own trusts nobody), read from PortKeeper so
/// that it exists once. On top: that process must be our parent, so nobody can hand us a pipe that leads to Prosper.
package struct StageParent: Sendable {
    package var user: @Sendable (Int32) -> uid_t? = PortKeeper.systemPeerUID
    package var token: @Sendable (Int32) -> Data? = PortKeeper.systemPeerToken
    package var signedLikeProsper: @Sendable (_ token: Data, _ team: String) -> Bool = PortKeeper.systemSignedLikeApp
    package var team: @Sendable () -> String? = { PortKeeper.systemOwnTeam }
    package var parent: @Sendable () -> pid_t = { getppid() }

    package init() {}

    package func isProven(_ pipe: Int32) -> Bool {
        guard user(pipe) == getuid(), let team = team(), let token = token(pipe) else { return false }
        guard let pid = Self.pid(token), pid == parent() else { return false }
        return signedLikeProsper(token, team)
    }

    /// The process number in an audit token: its sixth value (audit_token_to_pid).
    package static func pid(_ token: Data) -> pid_t? {
        guard token.count == MemoryLayout<audit_token_t>.size else { return nil }
        return token.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 5 * MemoryLayout<UInt32>.size, as: pid_t.self) }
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
