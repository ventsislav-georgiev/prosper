import Darwin
import Foundation
import ProsperAppStageCore

// #3061: the helper that owns the invisible display of app blocks. Prosper starts it (StageProcess in ProsperAppBlock:
// setsid, every other file closed, stdio on /dev/null, an empty environment) with its end of the pipe on file 3; see
// StageServer. It opens no socket and reads no file; the programs it starts are those Prosper asks
// for (StageApps, StageRealRunner). Anybody else who starts it gets exit code 3.

signal(SIGPIPE, SIG_IGN)
signal(SIGHUP, SIG_IGN)

/// What this start is for; nil: refused.
private func setUp() -> (maker: any StageDisplayMaking, runner: any StageRunning, peer: StagePeer)? {
    switch StageProgram.from(Array(CommandLine.arguments.dropFirst())) {
    case nil: return nil
    case .serve: return (VirtualDisplayMaker(), StageRealRunner(), StagePeer.parent())
    #if DEBUG
    case .fake(let anyParent):
        var parent = StagePeer.parent()
        parent.skipsSignature = anyParent
        return (StageFakeDisplay(), StageFakeRunner(), parent)
    case .tryDisplay(let seconds): StageTry.run(seconds: seconds, maker: VirtualDisplayMaker())
    case .tryApp(let bundle, let seconds, let types):
        StageTry.run(seconds: seconds, maker: VirtualDisplayMaker(), runner: StageRealRunner(), bundle: bundle, types: types)
    #endif
    }
}

guard let parts = setUp() else { exit(StageExit.usage.rawValue) }
let lifeline = StageLifeline.hold(parent: getppid(), after: 1.5) { _exit(StageExit.held.rawValue) }
let server = StageServer(pipe: StagePipe.helperEnd, queue: .main, maker: parts.maker, runner: parts.runner, peer: parts.peer, onEnd: { exit($0.rawValue) })
server.start()
StageLoop.run()
