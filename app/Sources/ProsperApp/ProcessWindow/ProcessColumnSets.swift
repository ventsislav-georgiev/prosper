import Foundation

/// #3090: the headings the columns stand under in the header's menu and in the chooser.
enum ProcessColumnGroup: String, CaseIterable, Sendable {
    case process = "Process", cpu = "CPU", gpu = "GPU", memory = "Memory", disk = "Disk", network = "Network", energy = "Energy", app = "App", signing = "Signing",
         details = "Details"

    var columns: [ProcessColumn] { ProcessColumn.allCases.filter { $0.group == self } }
}

extension ProcessColumn {
    /// No default: a new column must be given its place.
    var group: ProcessColumnGroup {
        switch self {
        case .name, .pid, .parentPID, .children, .user, .root, .state, .started, .age, .timeline, .path, .comment, .session, .service, .windowTitle, .arguments, .folder: .process
        case .cpu, .cpuHistory, .cpuOfMac, .cpuAverage, .cpuSystem, .cpuProgram, .cpuTime, .fastCores, .cycles, .nice, .background: .cpu
        case .gpu, .gpuTime, .gpuHistory: .gpu
        case .memory, .memoryHistory, .peakMemory, .memoryChange, .residentMemory, .virtualSize: .memory
        case .disk, .diskHistory, .diskRead, .diskWrite, .diskReadTotal, .diskWrittenTotal, .diskTotal: .disk
        case .networkReceive, .networkSend, .network, .networkReceived, .networkSent, .networkTotal: .network
        case .power, .energy, .wakeups: .energy
        case .appCPU, .appMemory, .appPower, .appName, .version, .bundleID, .responsible: .app
        case .signer, .team, .sandboxed, .hardened, .protected: .signing
        case .threads, .switches, .faults, .openFiles, .ports, .architecture: .details
        }
    }

    /// The name first, then the others in their own order, each once.
    static func arranged(_ columns: [ProcessColumn]) -> [ProcessColumn] {
        var seen: Set<ProcessColumn> = [.name]
        return [.name] + columns.filter { seen.insert($0).inserted }
    }

    /// Those of the stored names that this version knows.
    static func known(_ stored: [Any]) -> [ProcessColumn] {
        stored.compactMap { ($0 as? String).flatMap(Self.init(rawValue:)) }
    }
}

/// #3090: columns kept under a name. The columns are kept as they were stored, so one that only a newer version knows is
/// still there for it.
struct ProcessColumnSet: Equatable, Sendable {
    static let most = 50, longestName = 60
    let name: String
    let stored: [String]
    /// #3230
    var look: ProcessColumnSetLook?

    var columns: [ProcessColumn] { ProcessColumn.arranged(ProcessColumn.known(stored)) }
    var kept: [String: Any] { ["name": name, "columns": stored].merging(look?.kept ?? [:]) { mine, _ in mine } }

    /// One line, with nothing around it.
    static func clean(_ name: String) -> String { ProcessText.shown(name).trimmingCharacters(in: .whitespacesAndNewlines) }
    func isNamed(_ other: String) -> Bool { ProcessFormat.folded(name) == ProcessFormat.folded(other) }

    /// Whatever has not the shape of a set is passed over; of two with one name the first counts.
    static func sets(stored: Any?) -> [ProcessColumnSet] {
        var sets: [ProcessColumnSet] = []
        for case let one as [String: Any] in stored as? [Any] ?? [] {
            guard let text = one["name"] as? String, let columns = one["columns"] as? [Any] else { continue }
            let name = clean(String(clean(text).prefix(longestName)))
            guard !name.isEmpty, !sets.contains(where: { $0.isNamed(name) }) else { continue }
            sets.append(ProcessColumnSet(name: name, stored: columns.compactMap { $0 as? String }, look: ProcessColumnSetLook(stored: one)))
        }
        return sets
    }
}
