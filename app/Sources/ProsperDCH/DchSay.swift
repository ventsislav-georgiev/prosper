import Foundation

/// #3669: a message goes to dch on its stdin, so its text stands in no argv, here or on another Mac:
/// `[--host H] --say NAME... --say-stdin --json`. An older dch gets today's `... --json -- TEXT`.
package enum DchSay {
    /// The first dch whose --say takes --say-stdin. Another Mac whose dch or Prosper is older: exit 6, no request is sent.
    package static let minimumDch = [1, 320, 0]
    /// dch's SAY_IN_MAX.
    package static let maxBytes = 262_144

    package struct Piped: Equatable, Sendable {
        package let args: [String], stdin: Data

        /// With the count, so dch refuses a text cut short (this app gone while it writes) instead of typing half of it.
        package func env(_ env: [String: String]) -> [String: String] {
            env.merging(["DCH_STDIN_LEN": String(stdin.count)]) { $1 }
        }
    }

    /// The new form of today's whole `--say` argv, alone or after `--host H`; nil: any other argv, a text over the limit, or a
    /// dch here that is older or not known. `version` is asked only for such an argv.
    package static func piped(_ args: [String], version: () -> [Int]?) -> Piped? {
        let head = args.first == "--host" ? 2 : 0, end = args.count - 3
        guard end >= head + 2, args[head] == "--say", args[end] == "--json", args[end + 1] == "--" else { return nil }
        let names = args[(head + 1)..<end], text = Data(args[end + 2].utf8)
        guard names.allSatisfy({ !$0.isEmpty && $0.utf8.first != 0x2d }), (1...maxBytes).contains(text.count),
              let v = version(), DchCommand.isAtLeast(v, minimumDch) else { return nil }
        return Piped(args: args[..<head] + ["--say"] + names + ["--say-stdin", "--json"], stdin: text)
    }

    /// The other Mac does not know the new form and was sent nothing (README "Control verbs", exit 6). Nothing else says so:
    /// after any other end the message may have arrived. That holds for an honest Mac:
    /// one that takes the text and then says this gets the same text twice, and nobody else does.
    package static func unsupported(_ status: Int32, _ out: Data) -> Bool {
        status == 6 && String(decoding: out, as: UTF8.self).contains("does not support --say --say-stdin")
    }

    /// One `--say` of this Mac, its stdout; nil when it did not end in `timeout`. Blocks; the version is asked before the time runs.
    package static func run(_ args: [String], env: [String: String], path: String, timeout: TimeInterval,
                            version: (String) -> [Int]? = { NSClassFromString("XCTestCase") == nil ? DchCommand.probedVersion($0) : nil }) -> Data? {
        let piped = piped(args) { version(path) }
        return DchCommand.bounded(timeout) { onPid, onExit in
            DchCommand.runCapturingBoth(args: piped?.args ?? args, env: piped?.env(env) ?? env, path: path, onPid: onPid, onExit: onExit,
                                        stdin: piped?.stdin, stdinLimit: maxBytes).out
        }
    }
}
