import Foundation
import os

// #2694: moved whole from ProsperApp/AgentWindow (the island poller and the Agents window both start it).
// #1555: `dch --ls-json --remote --follow` (dch >= 1.62.0, README "Following the list" at v1.99.0): the whole remote
// list once, then again as one complete line per change, until SIGTERM or the reader closes the pipe. A pipe reader,
// never a pty. The window model holds one while it is shown; tests hand it a fake through AgentWindowModel's seam.

/// A running follow child; `stop` ends it (its own recorded pid only, never once it was reaped).
package protocol AgentRemoteFollowHandle: AnyObject {
    func stop()
}

/// Splits the follow stream into complete lines: a line cut across reads waits for its newline.
/// A line longer than `maxPending` bytes is dropped up to and including its newline (the remote list is outside data).
package struct AgentRemoteFollowLines {
    /// 1 MiB, the cap the other bounded readers use (TOMLGuard.maxBytes); no shared dch-reader constant exists.
    package static let maxPending = 1 << 20
    package private(set) var pending = Data()
    private var dropping = false

    package init() {}

    /// Every line `chunk` completes, in order, without its "\n"; the cut tail (at most `maxPending`) is kept for the next chunk.
    package mutating func append(_ chunk: Data) -> [Data] {
        var lines: [Data] = []
        var rest = chunk[...]
        while true {
            let nl = rest.firstIndex(of: UInt8(ascii: "\n"))
            let seg = nl.map { rest[..<$0] } ?? rest
            if dropping {
                if nl != nil { dropping = false }
            } else if pending.count + seg.count > Self.maxPending {
                pending = Data()
                dropping = nl == nil
            } else {
                pending.append(seg)
                if nl != nil {
                    if !pending.isEmpty { lines.append(pending) }
                    pending = Data()
                }
            }
            guard let nl else { return lines }
            rest = rest[rest.index(after: nl)...]
        }
    }
}

/// The real follow child: `dch <args>` with stdout on a pipe read on its own thread, stderr to /dev/null.
package final class AgentRemoteFollowChild: AgentRemoteFollowHandle, @unchecked Sendable {
    private let lock = NSLock()
    private var pid: pid_t?
    private var reaped = false
    private let process = Process()

    /// nil when it could not start. `onData` gets each stdout chunk and then `onExit` its status, both on main, in order.
    package static func start(path: String, args: [String], env: [String: String],
                      onData: @escaping @MainActor @Sendable (Data) -> Void,
                      onExit: @escaping @MainActor @Sendable (Int32) -> Void) -> AgentRemoteFollowChild? {
        start(path: path, args: args, env: env, queue: .main,
              onData: { c in MainActor.assumeIsolated { onData(c) } }, onExit: { s in MainActor.assumeIsolated { onExit(s) } })
    }

    /// #2163: the same, with each chunk and the exit on `queue` (serial: in order), so the reader parses off main.
    package static func start(path: String, args: [String], env: [String: String], queue: DispatchQueue,
                      onData: @escaping @Sendable (Data) -> Void,
                      onExit: @escaping @Sendable (Int32) -> Void) -> AgentRemoteFollowChild? {
        let child = AgentRemoteFollowChild(), p = child.process, pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.environment = env
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        p.terminationHandler = { _ in
            child.lock.withLock { child.reaped = true }
            running.withLock { $0[ObjectIdentifier(child)] = nil }
        }
        running.withLock { $0[ObjectIdentifier(child)] = child }   // before run: the termination handler removes it
        do { try p.run() } catch { running.withLock { $0[ObjectIdentifier(child)] = nil }; return nil }
        child.lock.withLock { child.pid = p.processIdentifier }
        let read = pipe.fileHandleForReading
        DispatchQueue.global(qos: .utility).async {
            while case let chunk = read.availableData, !chunk.isEmpty {
                queue.async { onData(chunk) }
            }
            // stdout closed: the child is exiting (shortcut: a grandchild holding the pipe would delay this; dch's
            // own children are captured, upgrade if one ever inherits stdout).
            child.process.waitUntilExit()
            let status = child.process.terminationStatus
            queue.async { onExit(status) }
        }
        return child
    }

    /// #2163: the children not yet reaped, so quit stops each by its own pid.
    private static let running = OSAllocatedUnfairLock<[ObjectIdentifier: AgentRemoteFollowChild]>(initialState: [:])

    /// #2163: quit (applicationWillTerminate): every live follow child gets its SIGTERM.
    package static func stopAll() {
        for child in running.withLock({ Array($0.values) }) { child.stop() }
    }

    /// SIGTERM to the recorded pid, once, and only while it was not reaped (a reaped pid may be reused).
    package func stop() {
        let target: pid_t? = lock.withLock {
            defer { pid = nil }
            return reaped ? nil : pid
        }
        if let target { _ = Darwin.kill(target, SIGTERM) }
    }
}
