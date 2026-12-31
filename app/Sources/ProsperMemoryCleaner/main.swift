import Darwin
import ProcessMemoryRestoreMach
import ProcessMemoryRestoreWire
import ProsperAppStageCore

// #3433: the clean-up process of Process Lab (design #3211). The memory tool starts it for one program before the first change
// there, and it puts everything back when the tool ends in whatever way. It has no entitlement, opens no program, shows
// nothing and is told nothing by its arguments, its environment or a file: MachMarkProgram.
// For tests and development builds: scripts/bundle.sh does not know it yet, and neither does the tool.

signal(SIGPIPE, SIG_IGN)
// A log-out or a signal to all must not end it before the tool: it ends by itself soon after.
for number in [SIGHUP, SIGINT, SIGTERM] { signal(number, SIG_IGN) }
MachMarkProgram.closeOthers()

var peer = StagePeer.parent(identifier: MarkProgram.tool)
var words = Array(CommandLine.arguments.dropFirst())
#if DEBUG
// For the tests, whose stand-in for the tool has no signature to show. All else of the proof holds. A long word, so that a
// check can find a debug build by it.
if words == ["--any-memory-tool-signature"] { (peer.skipsSignature, words) = (true, []) }
#endif
guard words.isEmpty else { _exit(MarkProgram.Exit.usage.rawValue) }
guard let program = MachMarkProgram(peer: peer) else { _exit(MarkProgram.Exit.notStarted.rawValue) }
_exit(program.run())
