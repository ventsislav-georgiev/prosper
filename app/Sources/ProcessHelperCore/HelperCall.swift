/// #3199: every answer the helper has. The number goes to the app and, by its name here, into the log.
package enum HelperResult: Int32, Sendable, CaseIterable {
    case done = 0
    case unknownCall = 1
    /// More than 4 connections, or a number that is taken.
    case tooManyConnections = 2
    case notConnected = 3
    case switchedOff = 4
    case wrongUser = 5
    /// One call of this connection runs and one waits.
    case busy = 6
    /// A memory map is being read, for whichever connection.
    case mapRunning = 7
    case tooEarly = 8
    /// The program ended, or it is another one by now.
    case gone = 9
    case unreadable = 10
    /// The helper itself, or a pid below 2. #3310: a form that was here before. #3662: a request without a program, or one that is in it already.
    case notAllowed = 11
    /// Its arguments are never shown.
    case protectedProgram = 12
    /// #3310: macOS asked for an administrator and got none.
    case declined = 13
    /// Nobody answered macOS in time.
    case timeout = 14
    /// The switch file could not be made; the old state stays.
    case notStored = 15
    /// #3648: a ninth program.
    case tooMany = 16
    /// There is no yes to use: none yet, used, older than 30 s, of another connection, or the request has ended.
    case needsApproval = 17
    /// The kernel refuses even root.
    case protectedByMacOS = 18
    /// #3662: before 15.4 macOS does not note what started a program, so no action can be judged there.
    case needsNewerMacOS = 19
    /// #3677: Apple's own tool was started and did not end well, or not in time; or it could not be started.
    case failed = 20
    /// #3678: a reset was sent, and the connection is in the kernel's list all the same.
    case stillThere = 21
    /// The connection is no IPv4.
    case notThisWay = 22
    /// #3679: nobody is asked about this job. The answer carries why, as a HelperJobRefusal.
    case jobRefused = 23
    /// #3688: the program of the request is not the last one that used the connection.
    case usedByAnother = 24
}

/// How much one call may answer, and how soon it may be asked again.
package struct HelperLimits: Sendable, Equatable {
    package let entries: Int
    /// With the 4 bytes before each entry, without the head of the frame.
    package let bytes: Int
    /// Nanoseconds between two starts, over all connections.
    package let gap: UInt64
}

/// #3199: the calls of the group "reads": all there are. Each reads the kernel; none takes a path or a text. #3666: but `diskTrace`,
/// which starts Apple's own tool for it when this connection has no run, and gives what it has said since the last question.
package enum HelperCall: Sendable, Equatable {
    case processNumbers
    case processDetails(ProcessRef)
    case processArguments(ProcessRef)
    case openFiles(ProcessRef)
    case sockets(ProcessRef)
    case threads(ProcessRef)
    case memoryMap(ProcessRef, filesOnly: Bool)
    case whoHasFile(device: Int32, inode: UInt64)
    case connections
    case diskTrace
    case endDiskTrace
    /// #3676: whose each thread is, of all programs: the lines of `diskTrace` name a thread by its number alone.
    case threadOwners

    package enum Name: UInt32, Sendable, CaseIterable {
        case processNumbers = 1, processDetails, processArguments, openFiles, sockets, threads, memoryMap, whoHasFile, connections, diskTrace, endDiskTrace, threadOwners

        package var limits: HelperLimits {
            switch self {
            case .processNumbers: HelperLimits(entries: 8_192, bytes: 2 << 20, gap: 500_000_000)
            case .processDetails: HelperLimits(entries: 1, bytes: 16 << 10, gap: 0)
            case .processArguments: HelperLimits(entries: 65_536, bytes: 256 << 10, gap: 0)
            case .openFiles, .sockets: HelperLimits(entries: 10_000, bytes: 4 << 20, gap: 0)
            case .threads: HelperLimits(entries: 4_096, bytes: 1 << 20, gap: 0)
            case .memoryMap: HelperLimits(entries: 50_000, bytes: 8 << 20, gap: 0)
            case .whoHasFile: HelperLimits(entries: 1_024, bytes: 32 << 10, gap: 0)
            case .connections: HelperLimits(entries: 50_000, bytes: 4 << 20, gap: 1_000_000_000)
            // The head and the text, each with its length.
            case .diskTrace: HelperLimits(entries: 2, bytes: DiskTraceAnswer.most + DiskTraceAnswer.head + 8, gap: 500_000_000)
            case .endDiskTrace: HelperLimits(entries: 0, bytes: 0, gap: 0)
            case .threadOwners: HelperLimits(entries: 8_192, bytes: 2 << 20, gap: 500_000_000)
            }
        }
    }

    /// The one group there is. A caller names the groups it wants as bits.
    package static let reads: UInt32 = 1

    /// From the numbers a caller sent. nil: refused as `unknownCall`: another group beside or instead of "reads", a number
    /// that is no call, too few or too many values, or a value that does not fit.
    package init?(groups: UInt32, number: UInt32, values: [UInt64]) {
        guard groups == Self.reads, let name = Name(rawValue: number) else { return nil }
        switch name {
        case .processNumbers, .connections, .diskTrace, .endDiskTrace, .threadOwners:
            guard values.isEmpty else { return nil }
            self = switch name {
            case .connections: .connections
            case .diskTrace: .diskTrace
            case .endDiskTrace: .endDiskTrace
            case .threadOwners: .threadOwners
            default: .processNumbers
            }
        case .whoHasFile:
            guard values.count == 2, let device = UInt32(exactly: values[0]) else { return nil }
            self = .whoHasFile(device: Int32(bitPattern: device), inode: values[1])
        case .processDetails, .processArguments, .openFiles, .sockets, .threads, .memoryMap:
            guard values.count == (name == .memoryMap ? 4 : 3), let pid = Int32(exactly: values[0]),
                  let version = UInt32(exactly: values[2]) else { return nil }
            let ref = ProcessRef(pid: pid, uniqueID: values[1], pidVersion: Int32(bitPattern: version))
            switch name {
            case .processDetails: self = .processDetails(ref)
            case .processArguments: self = .processArguments(ref)
            case .openFiles: self = .openFiles(ref)
            case .sockets: self = .sockets(ref)
            case .threads: self = .threads(ref)
            default:
                guard values[3] <= 1 else { return nil }
                self = .memoryMap(ref, filesOnly: values[3] == 1)
            }
        }
    }

    /// What the app sends for this call. A negative pid has no form: it goes as 0, which the helper refuses.
    package var values: [UInt64] {
        switch self {
        case .processNumbers, .connections, .diskTrace, .endDiskTrace, .threadOwners: []
        case .whoHasFile(let device, let inode): [UInt64(UInt32(bitPattern: device)), inode]
        case .processDetails(let ref), .processArguments(let ref), .openFiles(let ref), .sockets(let ref), .threads(let ref):
            Self.values(ref)
        case .memoryMap(let ref, let filesOnly): Self.values(ref) + [filesOnly ? 1 : 0]
        }
    }

    private static func values(_ ref: ProcessRef) -> [UInt64] {
        [UInt64(max(ref.pid, 0)), ref.uniqueID, UInt64(UInt32(bitPattern: ref.pidVersion))]
    }

    package var name: Name {
        switch self {
        case .processNumbers: .processNumbers
        case .processDetails: .processDetails
        case .processArguments: .processArguments
        case .openFiles: .openFiles
        case .sockets: .sockets
        case .threads: .threads
        case .memoryMap: .memoryMap
        case .whoHasFile: .whoHasFile
        case .connections: .connections
        case .diskTrace: .diskTrace
        case .endDiskTrace: .endDiskTrace
        case .threadOwners: .threadOwners
        }
    }

    /// The program it asks about; nil for a call about all of them.
    package var ref: ProcessRef? {
        switch self {
        case .processNumbers, .whoHasFile, .connections, .diskTrace, .endDiskTrace, .threadOwners: nil
        case .processDetails(let ref), .processArguments(let ref), .openFiles(let ref), .sockets(let ref), .threads(let ref),
             .memoryMap(let ref, _): ref
        }
    }
}
