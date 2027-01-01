import Foundation

/// #3617: the open file of a saved start, or of the list of paths that goes with it, as Prosper holds it. It has no name on the disk, so it is gone
/// when nobody holds this any more. Nothing here can read it.
package protocol MemoryStartFile: AnyObject, Sendable {
    /// Bytes.
    var size: UInt64 { get }
}

/// #3617: a tool that gives such files and takes them back. Only the session of Process Lab asks for it, and only while the program is open
/// (ProcessLabStartsDoor): none of this is a MemoryAsk, so no script, no agent and no `ctl` can say it. All answers come as those of `ask`.
package protocol MemoryStartsTool: MemoryTool {
    /// The map that is there, when this address lies in it.
    func handMap(_ address: UInt64, _ answer: @escaping @Sendable (Result<any MemoryStartFile, MemoryNo>) -> Void)
    /// The list of paths that is there.
    func handPaths(_ answer: @escaping @Sendable (Result<any MemoryStartFile, MemoryNo>) -> Void)
    /// For the next search for paths. `address`: of the value in that start.
    func takeStart(_ number: Int, address: UInt64, _ file: any MemoryStartFile, _ answer: @escaping @Sendable (Result<MemoryAnswer, MemoryNo>) -> Void)
    /// In place of the list that is there. `cancel` ends it.
    func takePaths(_ file: any MemoryStartFile, _ answer: @escaping @Sendable (Result<MemoryAnswer, MemoryNo>) -> Void)
    /// All starts go, and the list when it came from one. The answer is `forgotten`. `restToo`: also what a stopped search with starts has left.
    func letGoStarts(restToo: Bool, _ answer: @escaping @Sendable (Result<MemoryAnswer, MemoryNo>) -> Void)
}
