// #3375: what the window "Find Open Files" asks of the kernel: which programs run, and of each one its working folder, what
// it has open and which files it has in its memory. The readers are those of a program's own window, without their limit.

import Darwin
import Foundation

public struct ProcessFileSearchSource: Sendable {
    public struct Program: Sendable, Equatable {
        public let id: ProcessIdentity, name: String, path: String?
        /// false: another user's. macOS tells nothing of its files.
        public let isOwn: Bool
        public init(id: ProcessIdentity, name: String, path: String? = nil, isOwn: Bool = true) {
            (self.id, self.name, self.path, self.isOwn) = (id, name, path, isOwn)
        }
    }

    /// nil: macOS did not give the list. One that has ended and only waits for its parent has nothing open and is not in it.
    public var programs: @Sendable () -> [Program]?
    public var folder: @Sendable (ProcessIdentity) -> ProcessDetailAnswer<String>
    public var files: @Sendable (ProcessIdentity) -> ProcessDetailAnswer<ProcessFileReading>
    public var libraries: @Sendable (ProcessIdentity, _ isWanted: () -> Bool) -> ProcessDetailAnswer<ProcessLibraryReading>

    public init(programs: @escaping @Sendable () -> [Program]?,
                folder: @escaping @Sendable (ProcessIdentity) -> ProcessDetailAnswer<String> = { _ in .not(.refused) },
                files: @escaping @Sendable (ProcessIdentity) -> ProcessDetailAnswer<ProcessFileReading> = { _ in .given(ProcessFileReading()) },
                libraries: @escaping @Sendable (ProcessIdentity, _ isWanted: () -> Bool) -> ProcessDetailAnswer<ProcessLibraryReading> = { _, _ in .given(ProcessLibraryReading()) }) {
        (self.programs, self.folder, self.files, self.libraries) = (programs, folder, files, libraries)
    }

    public static let live = ProcessFileSearchSource(
        programs: { ProcessSource.liveList().map { programs($0, user: geteuid(), path: ProcessSource.livePath) } },
        folder: { id in ProcessDetailSource.ask(id, ProcessDetailSource.record) { ProcessDetailSource.liveFolder(id.pid) } },
        files: { id in ProcessDetailSource.ask(id, ProcessDetailSource.record) { ProcessFileReading.read(id.pid, most: .max) } },
        libraries: { id, isWanted in
            ProcessDetailSource.ask(id, ProcessDetailSource.record) {
                MemoryMapReading.read(id.pid, onlyFiles: true, isWanted: isWanted).map { ProcessLibraryReading($0, program: ProcessSource.livePath(id.pid), most: .max) }
            }
        })

    /// The kernel itself, pid 0, is no program.
    static func programs(_ records: [ProcessRecord], user: UInt32, path: (Int32) -> String?) -> [Program] {
        records.filter { $0.id.pid > 0 && $0.state != .zombie }.map { one in
            let isOwn = one.userID == user, path = isOwn ? path(one.id.pid) : nil
            return Program(id: one.id, name: ProcessTable.name(short: one.shortName, path: path), path: path, isOwn: isOwn)
        }
    }
}
