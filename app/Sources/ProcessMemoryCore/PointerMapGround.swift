import Foundation

/// #3463: the memory a map is made of, and the question asked of each value: does it lie in there?
struct PointerMapGround: PointerMapPrivate {
    /// In order, none over another; neighbours with the same rights and purpose are one.
    let regions: [PointerMapRegion]
    /// The same without the borders between neighbours: a value can lie over such a border.
    let runs: [AddressRange]
    private let starts: [UInt64], lasts: [UInt64]

    init(_ found: [MachRegion], _ libraries: [PointerMapLibrary], _ settings: PointerMapSettings) {
        var entries: [PlaceEntry] = [], owners: [(isApple: Bool, isData: Bool)] = [], cuts: [UInt64] = []
        for library in libraries {
            for segment in library.segments where segment.length > 0 {
                entries.append(PlaceEntry(name: "", path: "", start: segment.start, size: segment.length))
                // What is locked after loading still says here that it can be written.
                owners.append((library.isApple, segment.access.contains(.write)))
                let (end, over) = segment.start.addingReportingOverflow(segment.length)
                cuts += over ? [segment.start] : [segment.start, end]
            }
        }
        cuts.sort()
        let segments = PlaceLibraries(entries, number: 0)
        func takes(_ region: MachRegion, at address: UInt64) -> Bool {
            if let owner = segments.index(at: address).map({ owners[$0] }) {
                if owner.isApple, !settings.systemLibraries { return false }
                if owner.isData { return true }
            }
            let isWritable = region.protection & VM_PROT_WRITE != 0, isCode = region.protection & VM_PROT_EXECUTE != 0
            return (isWritable || settings.readOnlyToo && !isCode) && (!region.isOutside || settings.mappedFiles)
        }
        var regions: [PointerMapRegion] = [], next = 0, at: UInt64 = 0
        for region in found.sorted(by: { $0.memory.start < $1.memory.start }) where region.protection & VM_PROT_READ != 0 {
            let (sum, over) = region.memory.start.addingReportingOverflow(region.memory.size)
            let end = over ? .max : sum
            at = max(at, region.memory.start)
            while at < end {
                while next < cuts.count, cuts[next] <= at { next += 1 }
                let to = next < cuts.count ? min(cuts[next], end) : end
                if takes(region, at: at) { Self.add(at, to, region, &regions) }
                at = to
            }
        }
        self.regions = regions
        runs = AddressRange.joined(regions.map { MemoryRegion(start: $0.start, size: $0.length) })
        (starts, lasts) = (runs.map(\.start), runs.map { $0.end - 1 })
    }

    private static func add(_ start: UInt64, _ end: UInt64, _ region: MachRegion, _ regions: inout [PointerMapRegion]) {
        let access = PointerMapAccess(rawValue: UInt32(bitPattern: region.protection) & 7)
        let tag: PointerMapRegion.Tag = switch Int32(bitPattern: region.tag) {
        case VM_MEMORY_MALLOC...VM_MEMORY_MALLOC_LARGE_REUSED, VM_MEMORY_MALLOC_NANO...VM_MEMORY_MALLOC_PROB_GUARD: .heap
        case VM_MEMORY_STACK: .stack
        default: .other
        }
        if let last = regions.last, last.start + last.length == start, last.access == access, last.tag == tag {
            regions[regions.count - 1] = PointerMapRegion(start: last.start, length: end - last.start, tag: tag, access: access)
        } else {
            regions.append(PointerMapRegion(start: start, length: end - start, tag: tag, access: access))
        }
    }

    /// Calls `found` for each place in `bytes` that holds an address of the ground. `bytes[0]` lies at `address`; a place
    /// begins before `end`, and all eight bytes of it are in `bytes`. Millions a second: nothing is set aside in here.
    @inline(__always)
    func pointers(in bytes: UnsafeRawBufferPointer, at address: UInt64, before end: Int, _ settings: PointerMapSettings,
                  _ found: (PointerPair) throws(PointerMapStop) -> Void) throws(PointerMapStop) {
        guard let lowest = starts.first, let highest = lasts.last else { return }
        let step = settings.step, mask = settings.mask, span = highest - lowest, past = Int(address % UInt64(step))
        let barred: UInt64 = settings.hasSignatures ? 0 : 1 << 63
        let last = min(end - 1, bytes.count - 8)
        var at = past == 0 ? 0 : step - past, near = 0
        while at <= last {
            defer { at += step }
            let held = UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: at, as: UInt64.self)), value = held & mask
            // Nearly every value ends here.
            guard value &- lowest <= span, held & barred == 0 else { continue }
            // Pointers beside one another mostly lead to the same run.
            if value < starts[near] || value > lasts[near] {
                var low = 0, high = starts.count
                while low < high {
                    let middle = (low + high) / 2
                    if starts[middle] <= value { low = middle + 1 } else { high = middle }
                }
                // The first run begins at `lowest`, so one is found.
                near = low - 1
                guard value <= lasts[near] else { continue }
            }
            try found(PointerPair(place: address + UInt64(at), value: value))
        }
    }
}

public extension PointerMapLibrary {
    /// The loaded files as a map keeps them, the main program first.
    ///
    /// The empty room before a program (__PAGEZERO) is left out: no path can start there. So are the tables that all
    /// libraries of the shared cache name together: an address there is nobody's.
    static func all(in modules: ProgramModules) -> [PointerMapLibrary] {
        let all = zip(modules.all, modules.libraries.entries).map { module, entry in
            let own = module.segments.filter { segment in
                !segment.isBarred && !(module.isInSharedCache && segment.name == "__LINKEDIT")
            }
            return PointerMapLibrary(entry: entry, uuid: module.buildID, isApple: module.group == .system, segments: own.map {
                PointerMapSegment(name: $0.name, start: $0.address, length: $0.size, access: $0.access)
            })
        }
        return all.filter(\.entry.isProgram) + all.filter { !$0.entry.isProgram }
    }
}
