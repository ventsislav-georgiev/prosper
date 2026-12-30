import Foundation
import ProsperEngineKernel

/// #3173: `dch --put-image <host> --json`: an image onto the clipboard of the Mac a remote session runs on, the bytes on
/// dch's stdin (never an argument or a file). Blocks until dch ends: called off main. No deadline of ours: dch gives up
/// by itself 30 s after nothing moves (README "An image onto a host's clipboard"); `child.cancel()` stops it at any time.
package enum DchPutImage {
    /// The first dch with the verb.
    package static let minimumDch = [1, 304, 0]
    /// dch's own limit, checked here before it starts.
    package static let maxBytes = 32 << 20
    /// Its answer is one short line; past this dch is ended.
    static let answerMax = 64 << 10

    package enum Outcome: Equatable, Sendable, Error {
        /// Exit 0: the host answered.
        case sent
        /// No dch here, or one below `minimumDch`: nothing ran.
        case needsDch
        /// The bytes are no image that could be read: nothing ran.
        case unreadable
        /// Over `maxBytes`: nothing was sent (ours, or exit 8).
        case tooLarge
        /// Exit 6.
        case unsupported
        /// Exit 4, with dch's message cleaned ("": none).
        case refused(String)
        /// Exit 7: the image may have arrived.
        case lost
        /// A signal ended dch: the image may have arrived.
        case interrupted
        /// Any other end, with dch's message cleaned ("": none).
        case failed(String)
    }

    package static func args(_ host: String) -> [String] { ["--put-image", host, "--json"] }

    package static func run(host: String, image: Data, dch: String, version: [Int]?, child: XrayChild,
                            env: [String: String] = DchCommand.listEnv(dir: DchCommand.defaultSocketDir)) -> Outcome {
        switch DchPut.run(args(host), host: host, stdin: image, max: maxBytes, minimum: minimumDch, dch: dch,
                          version: version, child: child, env: env) {
        case .needsDch: return .needsDch
        case .badHost: return .failed("")
        case .tooLarge: return .tooLarge
        case .stopped: return .interrupted
        case .ended(let status, let signalled, let out): return outcome(status: status, signalled: signalled, out: out)
        }
    }

    /// By the exit code alone (a usage error has no line); the line gives only the message. A signal's number is not an
    /// exit code (SIGABRT is 6).
    package static func outcome(status: Int32, signalled: Bool, out: Data) -> Outcome {
        if signalled { return .interrupted }
        switch status {
        case 0: return .sent
        case 4: return .refused(DchPut.message(out))
        case 6: return .unsupported
        case 7: return .lost
        case 8: return .tooLarge
        default: return .failed(DchPut.message(out))
        }
    }
}

/// What the two verbs that put something on another Mac share (#3309: DchPutFile too): the gate, the run, the message.
enum DchPut {
    enum End {
        case needsDch, badHost, tooLarge
        /// Cancelled before the start: nothing ran.
        case stopped
        case ended(status: Int32, signalled: Bool, out: Data)
    }

    /// `args` with `stdin` as the child's whole input; at most `max` bytes, else nothing runs.
    static func run(_ args: [String], host: String, stdin: Data, max: Int, minimum: [Int], dch: String, version: [Int]?,
                    child: XrayChild, env: [String: String]) -> End {
        guard DchCommand.gate(version.map { .init(path: dch, version: $0) }, masters: [], minimum: minimum).isOK else {
            return .needsDch
        }
        guard !host.isEmpty, !host.hasPrefix("-") else { return .badHost }   // never an option
        guard stdin.count <= max else { return .tooLarge }
        guard !child.isCancelled else { return .stopped }
        final class Signalled: @unchecked Sendable { let lock = NSLock(); var yes = false }
        let signalled = Signalled()
        let r = DchCommand.runCapturingBoth(args: args, env: env, path: dch, onPid: { child.started($0) },
                                            onExit: { child.reaped() },
                                            outputLimit: (DchPutImage.answerMax, { _ = Darwin.kill($0, SIGTERM) }),
                                            stdin: stdin, stdinLimit: max,
                                            onSignal: { signalled.lock.withLock { signalled.yes = true } })
        return .ended(status: r.status, signalled: signalled.lock.withLock { signalled.yes }, out: r.out)
    }

    /// `message` of the first line's object, cleaned as every outside text; "" for none or garbage.
    static func message(_ out: Data) -> String { OutsideText.shown(word("message", out)) }

    /// The text at `key` of the first line's object as it came; "" for none or garbage.
    static func word(_ key: String, _ out: Data) -> String {
        guard let line = out.split(separator: 0x0a).first,
              let o = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else { return "" }
        return o[key] as? String ?? ""
    }
}
