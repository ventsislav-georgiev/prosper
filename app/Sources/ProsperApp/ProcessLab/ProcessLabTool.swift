import Foundation
import ProcessMemoryCore
import ProcessMemoryToolAppSide
import ProsperEngineKernel
import StatsCore

/// #3400: the one place in Prosper that makes the memory tool (ProcessMemoryToolTargetTests).
struct ProcessLabToolCalls: Sendable {
    var numbers: @Sendable (Int32) -> MemoryToolStart.Numbers? = MemoryToolStart.numbers
    /// As `ProcessIdentity.startedMicroseconds`.
    var start: @Sendable (Int32) -> UInt64? = { KillProcessSupport.startTime($0) }
    var path: @Sendable (Int32) -> String? = { ProcessStanding.path($0) }

    /// Whether the program runs in one of Prosper's sessions. Until #3210 joins it nothing is known, and the tool then opens nothing.
    var session: @MainActor @Sendable (ProcessIdentity) -> MemoryToolStart.Session = { _ in .unknown }

    /// sec-1, W1: the numbers FIRST, then start and path of the same pid, and both must be those of the program that was chosen.
    /// Whoever takes the pid, or starts another file under it, after the first look has other numbers, and the tool finds that out.
    /// nil: it is not the program that was chosen any more.
    func check(_ choice: ProcessLabChoice) -> MemoryToolStart.Numbers? {
        let pid = choice.id.pid
        guard let numbers = numbers(pid), let chosen = choice.id.startedMicroseconds else { return nil }
        guard start(pid) == chosen else { return nil }
        guard path(pid) == choice.path else { return nil }
        return numbers
    }

    @MainActor static func maker(_ calls: ProcessLabToolCalls = ProcessLabToolCalls(), program: String = ProcessLabToolCalls.program) -> ProcessLabSession.Maker {
        { choice, news in
            guard let numbers = calls.check(choice) else { return nil }
            return MemoryToolStart.make(pid: choice.id.pid, numbers, path: choice.path, asker: "Prosper", session: calls.session(choice.id), program: program, news)
        }
    }

    static var program: String { Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/ProsperMemoryTool").path }
}

/// The files that a program has loaded, for the library as a range and for the addresses of the hits.
enum ProcessLabLibraries {
    /// From the first to the last region of each file.
    static func of(_ regions: [StatsCore.MemoryRegion], program: String?, number: UInt64) -> PlaceLibraries {
        var places: [String: Int] = [:], all: [(path: String, start: UInt64, end: UInt64)] = []
        for region in regions {
            guard let path = region.file?.path, !path.isEmpty else { continue }
            let (sum, isOver) = region.address.addingReportingOverflow(region.size), end = isOver ? .max : sum
            guard let place = places[path] else {
                places[path] = all.count
                all.append((path, region.address, end))
                continue
            }
            (all[place].start, all[place].end) = (min(all[place].start, region.address), max(all[place].end, end))
        }
        return PlaceLibraries(all.map { one in
            PlaceEntry(name: (one.path as NSString).lastPathComponent, path: one.path, start: one.start, size: one.end - one.start, isProgram: one.path == program)
        }, number: number)
    }

    /// nil: they could not be read.
    @Sendable static func live(_ choice: ProcessLabChoice, _ number: UInt64) async -> PlaceLibraries? {
        await Task.detached(priority: .userInitiated) {
            let source = ProcessDetailSource.live { try? BoundedFileRead.data(URL(fileURLWithPath: $0), maxBytes: $1) }
            guard case .given(let map) = source.memory(choice.id, { true }) else { return nil }
            return of(map.regions, program: choice.path, number: number)
        }.value
    }
}
