import Foundation
import ProsperEngineKernel

/// #3309: `dch --put-file <host> <name> --json`: one file into a new private folder of the Mac a remote session runs on,
/// its bytes on dch's stdin. As DchPutImage: blocks until dch ends (off main), no deadline of ours, `child.cancel()`
/// stops it. The answer comes from another machine: `arrived(in:)` is the one place that reads its path.
package enum DchPutFile {
    /// The first dch with the verb, here (the gate) and there (exit 6).
    package static let minimumDch = [1, 310, 0]
    /// dch's own limits, checked here before it starts.
    package static let maxBytes = 32 << 20, maxName = 255
    static let maxPath = 4096

    package enum Outcome: Equatable, Sendable {
        /// Exit 0 and an answer that holds: where the file is on that Mac.
        case arrived(String)
        /// No dch here, or one below `minimumDch`: nothing ran.
        case needsDch
        /// Nothing to send, over `maxBytes`: ours (nothing ran), or that Mac's word.
        case empty, tooLarge
        /// Exit 1's codes: not all of it came, no room there (256 MiB, or its disk), too many at once, not allowed to write.
        case cut, full, busy, noPermission
        /// Exit 6.
        case unsupported
        /// Exit 4, with dch's message cleaned ("": none).
        case refused(String)
        /// Exit 7: the file may have arrived.
        case lost
        /// A signal ended dch: the file may have arrived.
        case interrupted
        /// Any other end, with dch's message cleaned ("": none).
        case failed(String)
    }

    package static func args(_ host: String, _ name: String) -> [String] { ["--put-file", host, name, "--json"] }

    /// A name dch takes and an argument that is no option: the caller cleans it (RemoteFiles.name).
    static func takes(_ name: String) -> Bool {
        (1...maxName).contains(name.utf8.count) && name != "." && name != ".." && name.utf8.first != UInt8(ascii: "-")
            && !name.unicodeScalars.contains { $0 == "/" || OutsideText.isUnseen($0) }
    }

    package static func run(host: String, name: String, bytes: Data, dch: String, version: [Int]?, child: XrayChild,
                            env: [String: String] = DchCommand.listEnv(dir: DchCommand.defaultSocketDir)) -> Outcome {
        guard takes(name) else { return .failed("") }
        guard !bytes.isEmpty else { return .empty }
        switch DchPut.run(args(host, name), host: host, stdin: bytes, max: maxBytes, minimum: minimumDch, dch: dch,
                          version: version, child: child, env: env) {
        case .needsDch: return .needsDch
        case .badHost: return .failed("")
        case .tooLarge: return .tooLarge
        case .stopped: return .interrupted
        case .ended(let status, let signalled, let out):
            return outcome(status: status, signalled: signalled, out: out, name: name, size: bytes.count)
        }
    }

    /// The exit code first: after 7 stdout may hold half an answer. A signal's number is not an exit code (SIGABRT is 6).
    package static func outcome(status: Int32, signalled: Bool, out: Data, name: String, size: Int) -> Outcome {
        if signalled { return .interrupted }
        switch status {
        case 0: return arrived(in: out, name: name, size: size).map(Outcome.arrived) ?? .failed("")
        case 1:
            switch DchPut.word("code", out) {
            case "empty": return .empty
            case "too_large": return .tooLarge
            case "cut": return .cut
            case "full": return .full
            case "busy": return .busy
            case "no_permission": return .noPermission
            default: return .failed(DchPut.message(out))
            }
        case 4: return .refused(DchPut.message(out))
        case 6: return .unsupported
        case 7: return .lost
        default: return .failed(DchPut.message(out))
        }
    }

    private struct Answer: Decodable { let ok: Bool, path: String, size: Int }

    /// The path in an exit 0's answer, which is typed into the session: one line, `ok`, our size, and a path that is
    /// absolute, at most `maxPath` bytes, without a control or unseen scalar, and ends in the name sent. Else nil.
    static func arrived(in out: Data, name: String, size: Int) -> String? {
        let line = out.last == 0x0a ? out.dropLast() : out
        guard !line.contains(0x0a), let a = try? JSONDecoder().decode(Answer.self, from: Data(line)), a.ok, a.size == size,
              a.path.utf8.first == UInt8(ascii: "/"), a.path.utf8.count <= maxPath,
              !a.path.unicodeScalars.contains(where: OutsideText.isUnseen),
              let last = a.path.unicodeScalars.split(separator: "/", omittingEmptySubsequences: false).last, String(last) == name
        else { return nil }
        return a.path
    }
}
