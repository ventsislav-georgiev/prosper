import ProsperAppStageCore

/// #3433: who the two ends are and which file numbers the clean-up process is started with, once for both sides.
package enum MarkProgram {
    /// Signing identifiers. codesign names a bare program after its file.
    package static let tool = "ProsperMemoryTool", cleaner = "ProsperMemoryCleaner"
    /// Its end of the socket pair.
    package static let pipe = StagePipe.helperEnd
    /// The writing end of the one-way pipe to Prosper (`MarkFate`).
    package static let prosper: Int32 = 4

    /// How it ends when it never had a target. Else its exit code is `MarkReport.Code`, 0 to 3.
    package enum Exit: Int32, Sendable {
        case noTarget = 10
        /// The other end of the pipe is not proven to be the memory tool.
        case unproven = 11
        /// Its parent was gone already, or macOS gave it no port or queue.
        case notStarted = 12
        case usage = 13
    }
}
