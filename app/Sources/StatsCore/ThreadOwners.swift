// #3666: which program has which thread, for the lines of the disk trace: they name a thread by its number, and a program by a name that
// anybody can have.

import Foundation

package enum ThreadOwners {
    /// Of this person's programs only: macOS tells an app no thread numbers of others, and the root helper tells them for one program
    /// at a time. nil: the list could not be read. Takes some milliseconds: never on the main thread.
    package static func read() -> (owners: [UInt64: ProcessIdentity], programs: [ProcessIdentity: FlowProgram])? {
        read(FlowFiles.pids(), threads: { ProcessThreadCalls.live.list($0, ProcessThreadReading.most) }, program: FlowFiles.program)
    }

    static func read(_ pids: [pid_t], threads: (pid_t) -> [UInt64]?, program: (pid_t) -> FlowProgram?) -> (owners: [UInt64: ProcessIdentity], programs: [ProcessIdentity: FlowProgram])? {
        guard !pids.isEmpty else { return nil }
        var owners: [UInt64: ProcessIdentity] = [:], programs: [ProcessIdentity: FlowProgram] = [:]
        for pid in pids {
            // The same program before and after: its number could have become another one's.
            guard let one = program(pid) else { continue }
            let numbers = threads(pid) ?? []
            guard program(pid)?.id == one.id else { continue }
            programs[one.id] = one
            for number in numbers { owners[number] = one.id }
        }
        return (owners, programs)
    }
}
