import Foundation

/// One start of one program. The system uses process numbers again, but never the same number with the same version.
public struct TargetIdentity: Equatable, Sendable {
    public let pid: pid_t
    public let version: UInt32

    public init(pid: pid_t, version: UInt32) {
        self.pid = pid
        self.version = version
    }

    public init(_ token: audit_token_t) {
        self.init(pid: pid_t(bitPattern: token.val.5), version: token.val.7)
    }
}

/// Why a port was not taken. It has been given back.
public enum TargetRefusal: Error, Equatable, Sendable {
    case gone
    /// The port belongs to another program than the one the person picked.
    case anotherProgram
}

/// The port of one program and what both kinds need of it. Owns one right to the port and gives it back when dropped;
/// a call that runs keeps it until it returns.
package final class MachTask: Sendable {
    package let port: mach_port_t
    package let calls: MachCalls
    private let identity: TargetIdentity

    package static func take(_ port: mach_port_t, expecting identity: TargetIdentity,
                     calls: MachCalls) throws(TargetRefusal) -> MachTask {
        // Asked of the port in hand, so the number cannot have gone to another program in between.
        let found = calls.identity(port)
        guard found == identity else {
            MachCalls.giveBack(port)
            throw found == nil ? .gone : .anotherProgram
        }
        return MachTask(port, identity, calls)
    }

    private init(_ port: mach_port_t, _ identity: TargetIdentity, _ calls: MachCalls) {
        (self.port, self.identity, self.calls) = (port, identity, calls)
    }

    deinit { MachCalls.giveBack(port) }

    /// Asked after a call failed: the kernel answers a call on an ended program as it answers a wrong address. MachWriter asks
    /// before each write too.
    package var isGone: Bool { calls.identity(port) != identity }

    func read(_ address: UInt64, into buffer: UnsafeMutableRawBufferPointer) throws(ReadFault) -> Int {
        guard !buffer.isEmpty else { return 0 }
        let (rc, count) = calls.read(port, address, buffer)
        guard rc == KERN_SUCCESS else { throw isGone ? .targetGone : .unreadable }
        return Int(min(count, UInt64(buffer.count)))
    }

    func loader() throws(ReadFault) -> UInt64? {
        let (rc, place) = calls.loader(port)
        if rc != KERN_SUCCESS { throw isGone ? .targetGone : .unreadable }
        return place
    }

    /// The entry at the address, or the next one above it, inside the shared libraries too.
    package func entry(at address: UInt64) -> (kern_return_t, MapEntry) {
        var answer = calls.region(port, address, 0)
        // Counted here, not by the depth the kernel gives back: MachWriter asks while it holds the program.
        for depth in 1...Self.deepest {
            guard answer.0 == KERN_SUCCESS, answer.1.isSubmap else { break }
            answer = calls.region(port, address, depth)
        }
        return answer
    }

    /// Maps inside maps. The system uses one or two.
    static let deepest: UInt32 = 8
}

/// What a page has to be to be looked at.
public enum PageNeed: UInt8, CaseIterable, Sendable {
    case either = 0, must, mustNot

    func takes(_ isSo: Bool) -> Bool { self == .either || (self == .must) == isSo }
}

/// Which regions a scan looks through. The default leaves out what a program does not change by itself.
public struct RegionFilter: Equatable, Sendable {
    public var writable = PageNeed.must
    public var executable = PageNeed.either
    /// Copy on write: a page of a library or a file that is the program's own once it changes it. The kernel says it of a
    /// whole region, also of one with pages not changed yet.
    public var copied = PageNeed.either
    /// Without memory shared with other programs.
    public var privateOnly = true
    /// The system's libraries, one copy for all programs: some gigabytes.
    public var sharedCache = false
    /// #3570: of these regions only the pages that the program has changed (ChangedPages).
    public var changedOnly = false

    public init() {}

    public static let usual = RegionFilter()
    /// All that can be read.
    public static let all = {
        var all = RegionFilter()
        (all.writable, all.privateOnly, all.sharedCache) = (.either, false, true)
        return all
    }()

    /// The same kinds of pages, changed or not.
    public var withUnchanged: RegionFilter {
        var all = self
        all.changedOnly = false
        return all
    }

    func takes(_ entry: MapEntry) -> Bool {
        guard entry.protection & VM_PROT_READ != 0 else { return false }
        guard writable.takes(entry.protection & VM_PROT_WRITE != 0), executable.takes(entry.protection & VM_PROT_EXECUTE != 0),
              copied.takes(entry.share == SM_COW) else { return false }
        if privateOnly, entry.isShared { return false }
        return sharedCache || !entry.isOfSharedCache
    }
}

public struct MachRegion: Equatable, Sendable {
    public let memory: MemoryRegion
    /// VM_PROT_READ, VM_PROT_WRITE and VM_PROT_EXECUTE.
    public let protection: vm_prot_t
    /// What the memory is for: a VM_MEMORY_ number, or the program's own.
    public let tag: UInt32
    /// #3463: a mapped file, a library's too, or shared with other programs. The memory tool does not send it.
    public let isOutside: Bool

    public init(memory: MemoryRegion, protection: vm_prot_t, tag: UInt32, isOutside: Bool = false) {
        (self.memory, self.protection, self.tag, self.isOutside) = (memory, protection, tag, isOutside)
    }
}

public struct MachMap: Equatable, Sendable {
    /// In order of address; none overlap.
    public let regions: [MachRegion]
    /// False when the walk ended early, at its limit or at an answer that led nowhere.
    public let isWhole: Bool

    public init(regions: [MachRegion], isWhole: Bool) { (self.regions, self.isWhole) = (regions, isWhole) }
}

/// #3052: a program that can only be read. It has no call that writes; a port that can only read is enough for it.
///
/// Safe from any thread. No call has a time limit, since Mach offers none: a read may wait for the disk when the memory
/// is swapped out or backed by a file, and for the network when that file lies there.
public final class MachReader: TargetMemory {
    public let pageSize: Int
    public let filter: RegionFilter
    private let task: MachTask

    /// Takes over one right to `port` and gives it back when refused or dropped. The caller opened the program.
    public convenience init(port: mach_port_t, expecting identity: TargetIdentity,
                            filter: RegionFilter = RegionFilter()) throws(TargetRefusal) {
        try self.init(port: port, expecting: identity, filter: filter, calls: MachCalls())
    }

    init(port: mach_port_t, expecting identity: TargetIdentity, filter: RegionFilter = RegionFilter(),
         calls: MachCalls) throws(TargetRefusal) {
        let task = try MachTask.take(port, expecting: identity, calls: calls)
        self.task = task
        self.filter = filter
        pageSize = calls.pageSize(port) ?? Int(getpagesize())
    }

    public func read(_ address: UInt64, into buffer: UnsafeMutableRawBufferPointer) throws(ReadFault) -> Int {
        try task.read(address, into: buffer)
    }

    /// #3422: reads the list of loaded files with nothing but this port.
    package var modules: ProgramModuleReader { ProgramModuleReader(self) { [task] () throws(ReadFault) in try task.loader() } }

    public func regions() throws(ReadFault) -> [MemoryRegion] { try map().regions.map(\.memory) }

    /// The regions the filter takes.
    public func map() throws(ReadFault) -> MachMap { try map(filter) }

    /// The regions another filter takes.
    public func map(_ filter: RegionFilter) throws(ReadFault) -> MachMap { try map(steps: 1_000_000, filter) }

    /// #3564: of those only the regions of these kinds.
    package func map(_ filter: RegionFilter, _ memory: MemoryKinds) throws(ReadFault) -> MachMap { try map(steps: 1_000_000, filter, memory) }

    /// Each step but those into an inner map goes on above the last one, so the walk ends and gives no address twice,
    /// also while the program changes its map.
    func map(steps: Int, _ other: RegionFilter? = nil, _ memory: MemoryKinds = .all) throws(ReadFault) -> MachMap {
        let filter = other ?? filter
        var found: [MachRegion] = [], kinds = MemoryKindWalk()
        var changed = filter.changedOnly ? ChangedPages(pageSize: pageSize) { [task, pageSize] in task.calls.pages(task.port, $0, $1, pageSize) } : nil
        func map(isWhole: Bool) -> MachMap { MachMap(regions: changed?.found ?? found, isWhole: isWhole) }
        var at: UInt64 = 0, depth: UInt32 = 0
        for _ in 0..<steps {
            let (rc, entry) = task.calls.region(task.port, at, depth)
            guard rc == KERN_SUCCESS else {
                if task.isGone { throw .targetGone }
                // Nothing at this address or above it.
                guard rc == KERN_INVALID_ADDRESS else { throw .unreadable }
                return map(isWhole: true)
            }
            if entry.isSubmap, filter.sharedCache, memory.contains(.libraries), entry.depth < MachTask.deepest {
                depth = entry.depth + 1
                continue
            }
            // The entry may have grown downwards since the last step.
            let start = max(entry.start, at)
            let (sum, over) = entry.start.addingReportingOverflow(entry.size)
            let end = over ? .max : sum
            guard end > start else { return map(isWhole: false) }
            let kind = kinds.take(entry, start..<end)
            if !entry.isSubmap, memory.contains(kind), filter.takes(entry) {
                let region = MachRegion(memory: MemoryRegion(start: start, size: end - start), protection: entry.protection, tag: entry.tag,
                                        isOutside: entry.isBacked || entry.isShared)
                if changed == nil { found.append(region) } else { changed?.take(region, canTell: !entry.isBacked || entry.share == SM_COW) }
            }
            if end == .max { return map(isWhole: true) }
            at = end
        }
        return map(isWhole: false)
    }
}
