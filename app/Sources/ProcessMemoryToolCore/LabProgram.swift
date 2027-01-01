import Darwin
import Foundation
import ProcessMemoryCore
import ProsperAppStageCore

/// #3053: what the program ProsperMemoryTool was asked to do. Prosper starts it without a word. No word names a target.
package struct LabProgram: Sendable {
    package let peer: StagePeer
    package let system: LabSystem
    package let asker: (any LabAsking)?
    package let settings: ScanSettings

    /// nil: refused. `person`: who asks the person (#3392: the window); no word takes its place in a release.
    /// #3560: `noCoreFile` comes first, whatever the words are. Without a yes of it there is no LabProgram, so no server and no port.
    package static func from(_ arguments: [String], noCoreFile: () -> Bool, person: (any LabAsking)?) -> LabProgram? {
        guard noCoreFile() else { return nil }
        if arguments.isEmpty { return LabProgram(peer: .parent(), system: LabSystem(), asker: person, settings: ScanSettings(folder: folder)) }
        #if DEBUG
        // For the tests: a made-up answer and a port the test hands over (LabPort.gift), never macOS's. The folder is the test's own.
        // `--any-parent`: without the parent's signature, which a test cannot give. A long first word, so that a check can find
        // a debug build by it (as StageProgram's).
        var arguments = arguments
        let isAnyParent = arguments.last == "--any-parent"
        if isAnyParent { arguments.removeLast() }
        if arguments.count == 3, arguments[0] == "--made-up-memory-asker", ["yes", "change", "no", "nobody"].contains(arguments[1]), StageWire.isPath(arguments[2]) {
            var parent = StagePeer.parent()
            parent.skipsSignature = isAnyParent
            let asker = arguments[1] == "nobody" ? nil : LabMadeUpAsker(right: arguments[1] == "yes" ? .read : arguments[1] == "change" ? .change : nil)
            let settings = ScanSettings(folder: URL(fileURLWithPath: arguments[2], isDirectory: true), freeSpace: { 1 << 50 })
            return LabProgram(peer: parent, system: LabSystem(readPort: LabPort.gift, controlPort: LabPort.controlGift), asker: asker, settings: settings)
        }
        #endif
        return nil
    }

    /// #3560 (sec-1, M5): a crash of this process leaves no core file, which would hold what was read; soft and hard, so nothing in it can
    /// raise that again. false: macOS refused. It never should, for a limit may always be lowered; the tool does not go on without it.
    package static func noCoreFile() -> Bool {
        limitCore { which, limit in
            var limit = limit
            return setrlimit(which, &limit)
        }
    }
    static func limitCore(_ set: (Int32, rlimit) -> Int32) -> Bool { set(RLIMIT_CORE, rlimit(rlim_cur: 0, rlim_max: 0)) == 0 }

    /// The tool's own, in this person's folder for what is short-lived. Asked of macOS: the tool has no environment.
    package static var folder: URL {
        var path = [CChar](repeating: 0, count: Int(PATH_MAX))
        let isTold = confstr(_CS_DARWIN_USER_TEMP_DIR, &path, path.count) > 0
        let above = isTold ? String(decoding: path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self) : NSTemporaryDirectory()
        return URL(fileURLWithPath: above, isDirectory: true).appendingPathComponent("eu.illegible.prosper.memory-tool", isDirectory: true)
    }

    /// #3690: what a crash left in `folder`, as the tool itself does at its start. Prosper does it too: the tool may never start again.
    package static func sweep(_ folder: URL, now: Date) {
        let settings = ScanSettings(folder: folder)
        for room in [LabMap.room(settings), LabPaths.room(settings)] { room.sweep(now: now) }
    }
}

#if DEBUG
/// Asks nobody. Only in a debug build, and only with a port a test handed over (LabProgram).
package struct LabMadeUpAsker: LabAsking {
    /// nil: a no.
    let right: LabYes.Right?
    package func ask(_ question: LabQuestion, answer: @escaping @Sendable (LabAnswer) -> Void) { answer(right.map { .yes(LabYes(question.about, $0)) } ?? .no) }
    package func withdraw() {}
}
#endif
