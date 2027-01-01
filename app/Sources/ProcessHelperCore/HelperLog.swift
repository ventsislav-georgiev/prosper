import Darwin

/// #3199: every line the helper can log. Only numbers and values of closed lists go in, so a name, a path or an argument
/// cannot be logged, not even by mistake. The daemon hands `text` to the unified log as it is.
package enum HelperLogLine: Sendable, Equatable {
    package enum End: Sendable { case idle, term }
    package enum Setting: Sendable { case on, off }
    /// `declined`: no yes that counts. `failed`: the errno, or macOS' number, of what went wrong.
    package enum Outcome: Sendable, Equatable { case done, declined, failed(Int32) }

    case start(version: Int)
    case end(End)
    case clientRefused(user: uid_t)
    case reads(Setting, user: uid_t, Outcome)
    case asked(HelperCall.Name, pid: Int32, HelperResult)
    /// pid 0: a call about all programs.
    case failed(HelperCall.Name, pid: Int32, errno: Int32)
    /// #3648: what came of asking for an administrator, or why nobody was asked.
    case approval(HelperAction, pids: [Int32], HelperResult)
    /// What happened to one program of a request that got a yes. `errno`: what macOS said, or 0.
    case action(HelperAction, pid: Int32, HelperResult, errno: Int32)
    /// #3677: how the tool ended, as waitpid has it.
    case purgeEnded(status: Int32)
    /// #3666: of its text only how much there was. `isHeld`: macOS still named our ended program as the one that has the trace.
    case diskStarted(user: uid_t)
    case diskEnded(DiskTraceWhy, lines: UInt64, bytes: UInt64, lost: UInt64, isHeld: Bool)

    /// Arguments, open files and sockets are what a caller gains by the helper: that they were asked for is logged each time.
    package static func line(for call: HelperCall, _ result: HelperResult) -> HelperLogLine? {
        switch call {
        case .processArguments(let ref), .openFiles(let ref), .sockets(let ref): .asked(call.name, pid: ref.pid, result)
        case .processNumbers, .processDetails, .threads, .memoryMap, .whoHasFile, .connections, .diskTrace, .endDiskTrace, .threadOwners: nil
        }
    }

    package var text: String {
        switch self {
        case .start(let version): "start v=\(version)"
        case .end(let why): "end \(why)"
        case .clientRefused(let user): "client refused uid=\(user)"
        case .reads(let setting, let user, let outcome): "reads \(setting) uid=\(user) \(outcome)"
        case .asked(.processArguments, let pid, let result): "arguments pid=\(pid) \(result)"
        case .asked(let call, let pid, let result): "\(call) pid=\(pid) \(result)"
        case .failed(let call, let pid, let errno): "read call=\(call) pid=\(pid) errno=\(errno)"
        case .approval(let action, let pids, let result):
            "approval kind=\(action.kind) value=\(action.value) pids=\(pids.map { "\($0)" }.joined(separator: ",")) \(result)"
        case .action(let action, let pid, let result, let errno):
            "action kind=\(action.kind) value=\(action.value) pid=\(pid) \(result) errno=\(errno)"
        case .purgeEnded(let status): "purge end status=\(status)"
        case .diskStarted(let user): "disk trace start uid=\(user)"
        case .diskEnded(let why, let lines, let bytes, let lost, let isHeld):
            "disk trace end \(why) lines=\(lines) bytes=\(bytes) lost=\(lost) held=\(isHeld ? 1 : 0)"
        }
    }
}
