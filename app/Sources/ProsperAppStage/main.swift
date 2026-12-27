import Darwin
import Foundation
import ProsperAppStageCore

// #3061: the helper that owns the invisible display of app blocks. Prosper starts it (StageProcess in ProsperAppBlock:
// setsid, every other file closed, stdio on /dev/null, an empty environment) with its end of the pipe on file 3; see
// StageServer. It opens no socket, reads no file and starts nothing. Anybody else who starts it gets exit code 3.

signal(SIGPIPE, SIG_IGN)
signal(SIGHUP, SIG_IGN)

/// What this start is for; nil: refused.
private func setUp() -> (maker: any StageDisplayMaking, isProven: @Sendable (Int32) -> Bool)? {
    let proof: @Sendable (Int32) -> Bool = { StageParent().isProven($0) }
    switch StageProgram.from(Array(CommandLine.arguments.dropFirst())) {
    case nil: return nil
    case .serve: return (VirtualDisplayMaker(), proof)
    #if DEBUG
    case .fake(let anyParent): return (StageFakeDisplay(), { anyParent || proof($0) })
    case .tryDisplay(let seconds): StageTry.run(seconds: seconds, maker: VirtualDisplayMaker())
    #endif
    }
}

guard let parts = setUp() else { exit(StageExit.usage.rawValue) }
let lifeline = StageLifeline.hold(parent: getppid(), after: 1.5) { _exit(StageExit.held.rawValue) }
let server = StageServer(pipe: StagePipe.helperEnd, queue: .main, maker: parts.maker, isProven: parts.isProven, onEnd: { exit($0.rawValue) })
server.start()
StageLoop.run()
