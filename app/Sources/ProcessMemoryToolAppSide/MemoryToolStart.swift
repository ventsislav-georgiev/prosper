import Darwin
import Foundation
import ProcessMemoryCore
import ProcessMemoryToolCore
import ProsperAppBlock
import ProsperAppStageCore

/// #3400: the one door through which the app makes a tool. The app itself names nothing of the wire.
package enum MemoryToolStart {
    /// What Prosper knows of the program's place in its sessions. The tool refuses all but `none`.
    package typealias Session = LabSession
    /// #3559: what the tool may do with the program. Whoever makes one says it.
    package typealias Reach = LabReach

    /// The kernel's numbers of whatever has this pid now, both from one look: never used twice, and raised by each exec.
    package struct Numbers: Equatable, Sendable {
        package let unique: UInt64, version: UInt32
        package init(unique: UInt64, version: UInt32) { (self.unique, self.version) = (unique, version) }
    }

    /// #3690: the folder of the tool by the tool's own function. NSTemporaryDirectory could name another one here: Prosper has an environment.
    @Sendable package static func folder() -> URL { LabProgram.folder }
    /// Takes away what a crash of the tool left there.
    package static func sweep(_ folder: URL, now: Date) { LabProgram.sweep(folder, now: now) }

    @Sendable package static func numbers(_ pid: Int32) -> Numbers? {
        LabSystem().look(pid).map { Numbers(unique: $0.unique, version: $0.version) }
    }

    /// Not started. The tool looks at the program once more by itself, with these numbers and this path.
    package static func make(pid: Int32, _ numbers: Numbers, path: String, asker: String, session: Session, reach: Reach, program: String,
                             pair: @escaping @Sendable () -> (prosper: Int32, helper: Int32)? = StagePipe.pair,
                             _ news: @escaping @Sendable (MemoryNews) -> Void, gone: @escaping @Sendable () -> Void) -> any MemoryTool {
        let target = LabTarget(pid: pid, unique: numbers.unique, version: numbers.version, path: path)
        return MemoryToolClient(LabOpen(target: target, asker: asker, session: session, reach: reach), spawner: telling(gone, StageProcess.spawner(executable: program)),
                                pair: pair, neverStarted: gone) { event in
            news(said(event, session))
        }
    }

    /// #3363: `gone` once the process has ended, or when none was started. The tool's last word comes before that, and its question can
    /// still be on the screen then.
    static func telling(_ gone: @escaping @Sendable () -> Void, _ spawner: @escaping StageSpawner) -> StageSpawner {
        { pipe, onExit in
            let child = spawner(pipe) { code in
                onExit(code)
                gone()
            }
            if child == nil { gone() }
            return child
        }
    }

    /// #3426: the tool has one word for all that it could not find out. With this session it is the session, and there the person can
    /// do something about it.
    static func said(_ event: MemoryToolEvent, _ session: Session) -> MemoryNews {
        guard session == .unknown, event == .ended(.failed(.unreadable)) else { return MemoryNews(event) }
        return .over(MemoryOver(.refused, sessionUnknown))
    }
    static let sessionUnknown = "Prosper cannot tell whether this program was started from an agent session. Choose it again. If that does not help, quit it and open it from the Dock, Finder or Launchpad first."
}
