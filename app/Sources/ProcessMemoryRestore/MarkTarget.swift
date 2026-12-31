import Foundation

/// Why a call into the target did nothing.
package enum MarkFault: Error, Equatable, Sendable {
    /// The program has ended, or is another one since (exec).
    case gone
    case noThread
    /// No memory at this address.
    case nothingThere
    /// The kernel's own answer.
    case refused(Int32)
    /// The call said yes, but something else lies there.
    case notConfirmed
}

package struct MarkIdentity: Equatable, Sendable {
    package var pid: Int32, version: UInt32
    package init(pid: Int32, version: UInt32) { (self.pid, self.version) = (pid, version) }
}

package struct MarkRegion: Equatable, Sendable {
    package var protection: Int32
    /// Of the libraries all programs share.
    package var isShared: Bool
    /// The same memory lies at one more address, here or in another program, and a change at one is seen at the other.
    package var hasSecondAddress: Bool
    package init(protection: Int32, isShared: Bool = false, hasSecondAddress: Bool = false) {
        (self.protection, self.isShared, self.hasSecondAddress) = (protection, isShared, hasSecondAddress)
    }
}

package enum MarkThreads: Equatable, Sendable {
    case thread(UInt64)
    /// Those born from now on.
    case unborn
}

package enum MarkHandlers: Equatable, Sendable { case task, thread(UInt64) }

/// A thread stands at a breakpoint and waits for an answer.
package struct MarkTrap: Hashable, Sendable {
    package var number: UInt64, thread: UInt64
    /// Of the instruction it stands at.
    package var at: UInt64
    package init(number: UInt64, thread: UInt64, at: UInt64) { (self.number, self.thread, self.at) = (number, thread, at) }
}

/// Whose trap it is, told without using the port that came with it.
package struct MarkSender: Equatable, Sendable {
    /// A number no other program gets while this Mac runs.
    package var program: UInt64
    package var isTarget: Bool, hasExeced: Bool, hasTargetsFile: Bool
    package init(program: UInt64, isTarget: Bool, hasExeced: Bool, hasTargetsFile: Bool) {
        (self.program, self.isTarget, self.hasExeced, self.hasTargetsFile) = (program, isTarget, hasExeced, hasTargetsFile)
    }
}

package enum MarkAnswer: Equatable, Sendable {
    /// The instruction is run again.
    case goOn
    /// macOS asks the next one, as if we were not there.
    case notHandled
}

/// All that the clean-up process and the tool do with the target. The real one makes the system's calls; it decides nothing.
/// A copy of the target (fork) is one of these as well.
package protocol MarkTarget: AnyObject {
    /// Milliseconds awake.
    func now() -> UInt64
    func isGone() -> Bool
    func identity() throws(MarkFault) -> MarkIdentity

    /// One hold of the caller's own, which macOS lifts when the caller dies. Never asked for twice in a row.
    func hold() throws(MarkFault)
    func letGo() throws(MarkFault)
    func threads() throws(MarkFault) -> [UInt64]

    func region(at address: UInt64) throws(MarkFault) -> MarkRegion
    func read(at address: UInt64, count: Int) throws(MarkFault) -> [UInt8]
    func write(_ bytes: [UInt8], at address: UInt64) throws(MarkFault)
    /// Of this page only. Code that is opened for writing becomes the target's own copy; every other page stays what it is, so
    /// that a page of a shared file still reaches its file. `atEachAddress`, only for one that takes back: no copy, so that what
    /// is written then is also seen at the page's second address. macOS may refuse that.
    func setProtection(_ protection: Int32, page: UInt64, atEachAddress: Bool) throws(MarkFault)
    /// Empties the instruction cache there.
    func flush(at address: UInt64, count: Int) throws(MarkFault)

    func registers(of threads: MarkThreads) throws(MarkFault) -> MarkRegisters
    func setRegisters(_ registers: MarkRegisters, of threads: MarkThreads) throws(MarkFault)

    func handler(of whose: MarkHandlers) throws(MarkFault) -> MarkHandler
    /// In one call of the kernel. Gives back what it removed.
    func swapHandler(_ handler: MarkHandler, of whose: MarkHandlers) throws(MarkFault) -> MarkHandler

    func sender(of trap: MarkTrap) throws(MarkFault) -> MarkSender
    func answer(_ trap: MarkTrap, _ answer: MarkAnswer) throws(MarkFault)
    /// The program the trap came from, by the port in its message.
    func copy(of trap: MarkTrap) throws(MarkFault) -> any MarkTarget
    /// Gives that port back, used or not. A second time it does nothing. This, `sender`, `copy`, `answer` and
    /// `hasLivingCopies` also work when the target has ended.
    func dropPort(of trap: MarkTrap)
    /// Does a copy of the target (also a copy of a copy, also when the target has ended) still live that has not exec'd?
    /// Those in `repaired` do not count.
    func hasLivingCopies(besides repaired: Set<UInt64>) throws(MarkFault) -> Bool
}

extension MarkTarget {
    /// To put a mark in, or to close a page.
    package func setProtection(_ protection: Int32, page: UInt64) throws(MarkFault) { try setProtection(protection, page: page, atEachAddress: false) }
}

package enum MarkToolWord: Equatable, Sendable {
    case take(MarkIdentity)
    /// Several marks are one change: all are noted or none, and they are taken back together.
    case note(UInt32, [Mark])
    case done(UInt32)
    /// The tool will write at this change's places again, to take it off or to set it anew.
    case reopen(UInt32)
    case gone(UInt32)
    case yours(thread: UInt64)
    case alive(UInt32)
    /// The tool takes back everything itself now.
    case takingBack
    case leave
}

package enum MarkCleanerWord: Equatable, Sendable {
    case ready
    /// 0 for `take`.
    case refused(UInt32, MarkRefusal)
    case noted(UInt32)
    case reopened(UInt32)
    case dropped(UInt32)
    case stillThere(UInt32)
    case areYouThere(UInt32)
    case newThread(UInt64)
    case goAhead
    case left(MarkReport.Code)
}

/// The clean-up process's ways out. Each may fail, and that changes nothing: the other end may be dead.
package protocol MarkToolLink: AnyObject {
    @discardableResult func send(_ word: MarkCleanerWord) -> Bool
    /// Ends the tool. Its exit is told by `MarkCleaner.toolExited`, never by this.
    @discardableResult func endTool() -> Bool
    /// The one byte for Prosper.
    @discardableResult func tell(_ code: MarkReport.Code) -> Bool
}

package protocol MarkCleanerLink: AnyObject {
    @discardableResult func send(_ word: MarkToolWord) -> Bool
    @discardableResult func endCleaner() -> Bool
}

package struct MarkReport: Equatable, Sendable {
    package enum Code: UInt8, Sendable { case nothingToDo = 0, allBack = 1, someForeign = 2, notAllBack = 3 }
    /// Places. The handler of the task counts only when it is somebody else's or could not be put back.
    package internal(set) var back = 0, foreign = 0, left = 0
    package var code: Code {
        if left > 0 { return .notAllBack }
        if foreign > 0 { return .someForeign }
        return back > 0 ? .allBack : .nothingToDo
    }
}
