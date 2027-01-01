// #3666: which program has which thread, for the lines of the disk trace: they name a thread by its number, and a program by a name that
// anybody can have.

import Foundation

package enum ThreadOwners {
    /// Of this person's programs only: macOS tells an app no thread numbers of others; the root helper does, see
    /// `OtherThreads`. nil: the list could not be read. Takes some milliseconds: never on the main thread.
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

/// #3676: one answer of the root helper to `threadOwners`. Every byte of it may be wrong: an entry of another shape is left out. What is
/// not in it is not known. Only the tab Disk may use this: no ctl command, extension or agent gets any of it.
package struct OtherThreads: Sendable {
    private struct Owner: Sendable { let program: ProcessHelperProgram, id: ProcessIdentity }
    private let owners: [UInt64: Owner], live: @Sendable (Int32) -> ProcessHelperProgram?
    /// Programs are missing in it.
    package let isCut: Bool

    package init(_ entries: [Data], isCut: Bool) { self.init(entries, isCut: isCut, live: ProcessHelperProgram.live) }

    /// An entry: pid 4, pid version 4, unique id 8, start 8 and 8, then 8 for each thread (the top of ProcessHelperReads.swift). A thread
    /// that two programs have is nobody's.
    init(_ entries: [Data], isCut: Bool, live: @escaping @Sendable (Int32) -> ProcessHelperProgram?) {
        var owners: [UInt64: Owner] = [:], twice: Set<UInt64> = []
        for entry in entries {
            entry.withUnsafeBytes { bytes in
                guard let owner = Self.owner(bytes) else { return }
                for at in stride(from: 32, to: bytes.count, by: 8) {
                    let thread = bytes.loadUnaligned(fromByteOffset: at, as: UInt64.self)
                    if owners.updateValue(owner, forKey: thread) != nil { twice.insert(thread) }
                }
            }
        }
        for thread in twice { owners[thread] = nil }
        (self.owners, self.isCut, self.live) = (owners, isCut, live)
    }

    package func has(_ thread: UInt64) -> Bool { owners[thread] != nil }

    /// nil: not known, or its program has ended or is another one by now.
    package func owner(of thread: UInt64) -> ProcessIdentity? {
        guard let one = owners[thread], live(one.id.pid) == one.program else { return nil }
        return one.id
    }

    private static func owner(_ bytes: UnsafeRawBufferPointer) -> Owner? {
        guard bytes.count >= 32, bytes.count % 8 == 0 else { return nil }
        func number(_ at: Int) -> UInt64 { bytes.loadUnaligned(fromByteOffset: at, as: UInt64.self) }
        let pid = bytes.loadUnaligned(as: Int32.self), version = bytes.loadUnaligned(fromByteOffset: 4, as: Int32.self), uniqueID = number(8)
        guard pid > 1, uniqueID != 0, let seconds = Int(exactly: number(16)), let more = Int32(exactly: number(24)) else { return nil }
        return Owner(program: ProcessHelperProgram(pid: pid, uniqueID: uniqueID, pidVersion: version),
                     id: ProcessIdentity(pid: pid, startSeconds: seconds, startMicroseconds: more))
    }
}
