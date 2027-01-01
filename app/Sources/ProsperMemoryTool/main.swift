import AppKit
import Darwin
import Foundation
import ProcessMemoryToolCore
import ProcessMemoryToolQuestion
import ProsperAppStageCore

// #3053: the memory tool of Process Lab. Prosper starts it for one program (StageProcess: setsid, every other file closed,
// stdio on /dev/null, an empty environment) with its end of the pipe on file 3; see LabServer. It opens no socket and takes
// no target from its arguments. Anybody else who starts it gets exit code 3. It ends without tidying up (_exit): a thread may
// still wait in macOS, and its file of old values has no name.
// #3392: it asks the person itself, in a window that is made when a question stands (LabQuestionWindow). `.accessory`: not in
// the Dock, no menu bar, and nothing here ever makes it the active program.
// #3560: first of all it gives up core files, for they would hold what it read. Without that it does not start.

signal(SIGPIPE, SIG_IGN)
signal(SIGHUP, SIG_IGN)

guard let program = LabProgram.from(Array(CommandLine.arguments.dropFirst()), noCoreFile: LabProgram.noCoreFile, person: LabQuestionWindow()) else { _exit(StageExit.usage.rawValue) }
let lifeline = StageLifeline.hold(parent: getppid(), after: 1.5) { _exit(StageExit.held.rawValue) }
let server = LabServer(pipe: StagePipe.helperEnd, queue: .main, peer: program.peer, system: program.system, asker: program.asker,
                       settings: program.settings, onEnd: { _exit($0.rawValue) })
// Without it macOS slows down an app that has no window, and a long scan with it. Held until the end.
let awake = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Working for Process Lab")
server.start()
NSApplication.shared.setActivationPolicy(.accessory)
NSApplication.shared.run()
