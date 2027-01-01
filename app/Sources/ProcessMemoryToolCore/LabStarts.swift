import Foundation
import ProcessMemoryCore

/// #3615: the maps of earlier starts of the program, which Prosper handed over for the next search for paths. Each is a clone of this tool's
/// own, open and without a name, and goes with the end of that search, however it ends. Nothing of them is read here but their tables. All
/// here is for any thread.
final class LabStarts: @unchecked Sendable {   // all that changes under `lock`
    /// Bytes of all of them together. For tests.
    var mostBytes = LabHanded.mostBytes

    private let room: PointerMapRoom, freeSpace: @Sendable () -> UInt64
    private let lock = NSLock()
    private var held: [UInt32: PointerCompareMap] = [:]
    private var isClosed = false

    init(_ settings: ScanSettings) { (room, freeSpace) = (LabMap.room(settings), settings.freeSpace) }

    /// One after the other only. `handed` was looked at (LabHanded.isRight). One that is there with this number goes when the new one is taken,
    /// and stays when that is refused. `program`: the one that is open.
    func take(_ handed: LabHanded, as number: UInt32, address: UInt64, for program: PointerMapProgram) -> LabReply {
        // The sizes of the files themselves. Each is at most `mostBytes`, and there are few, so the sum fits.
        let others = lock.withLock { held.filter { $0.key != number }.reduce(UInt64(0)) { $0 + UInt64($1.value.map.size) } }
        guard others <= mostBytes, handed.size <= mostBytes - others else { return .refused(.startsTooLarge) }
        // A clone takes no room, but what is written beside it does.
        guard freeSpace() >= ScanLimits().mustStayFree else { return .refused(.noFreeSpace) }
        guard let descriptor = handed.file.copyForTheTool() else { return .refused(.cannotTake) }
        let map: PointerMap
        do throws(PointerHandFault) { map = try room.takeMap(descriptor, size: handed.size, limit: mostBytes - others) } catch { return .refused(.cannotTake) }
        // What a person typed leaves no tool, so a file with names is none of ours.
        guard map.names.isEmpty else { return .refused(.cannotTake) }
        let own = map.libraries.first { $0.entry.isProgram }
        guard let own, own.entry.path == program.path else { return .refused(.otherProgram) }
        guard map.region(of: address) != nil else { return .refused(.notInMap) }
        let isTaken = lock.withLock {
            guard !isClosed else { return false }
            held[number] = PointerCompareMap(map, address: address)
            return true
        }
        return isTaken ? .startTaken(isOtherBuild: own.uuid != program.uuid) : .refused(.cannotTake)
    }

    /// In this order. nil: one of them is not there.
    func chosen(_ numbers: [UInt32]) -> [LabStart]? {
        lock.withLock {
            let found = numbers.compactMap { number in held[number].map { LabStart(number: number, map: $0) } }
            return found.count == numbers.count ? found : nil
        }
    }

    /// Those that were not chosen too.
    func letGo() { lock.withLock { held = [:] } }

    /// The program is closed: none is held from here on.
    func clear() { lock.withLock { (isClosed, held) = (true, [:]) } }
}

/// One of them, as a search has it.
struct LabStart: Sendable, PointerMapPrivate {
    let number: UInt32, map: PointerCompareMap
}
