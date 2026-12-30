import Darwin
import Foundation
import ProcessMemoryToolCore
import ProsperAppStageCore

// #3053: the memory tool of Process Lab. Prosper starts it for one program (StageProcess: setsid, every other file closed,
// stdio on /dev/null, an empty environment) with its end of the pipe on file 3; see LabServer. It opens no socket, reads no
// file and takes no target from its arguments. Anybody else who starts it gets exit code 3. It ends without tidying up
// (_exit): a thread may still wait in macOS, and its file of old values has no name.

signal(SIGPIPE, SIG_IGN)
signal(SIGHUP, SIG_IGN)

guard let program = LabProgram.from(Array(CommandLine.arguments.dropFirst())) else { _exit(StageExit.usage.rawValue) }
let lifeline = StageLifeline.hold(parent: getppid(), after: 1.5) { _exit(StageExit.held.rawValue) }
let server = LabServer(pipe: StagePipe.helperEnd, queue: .main, peer: program.peer, system: program.system, asker: program.asker,
                       settings: program.settings, onEnd: { _exit($0.rawValue) })
server.start()
dispatchMain()
